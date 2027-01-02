//! Who serves the QUIC streams, and how many statements run at once.
//!
//! An open stream keeps a thread, also while its client says nothing. The
//! streams past the 64 workers of a shared pool were accepted and never
//! answered, so one account with 64 idle streams kept everybody else out.
//! Holding a stream and running a statement are therefore counted apart:
//!   - `Threads`: a thread for each held stream, started on demand and ended
//!     after `idle_ns` without one. How many streams may be held in all is
//!     `GlobalStreamThrottle`'s count, and `Shares` gives an account at most
//!     half of them.
//!   - `Slots`: how many of them run a statement at once.
//!
//! Lock order: a slot is waited for between two messages of a stream only,
//! with no graph or store lock held, and never by a stream with an open
//! transaction, which others can be waiting for: it is refused at once when
//! there is no room (`Slots.takeNow`). A statement that gave its slot back
//! while its client was slow goes on without one (`Slots.giveBack`). Those two
//! kinds are counted apart, each with the same limits, so they never use up the
//! slots of others, and at most three times `Slots.max` run. `Shares.mutex`, `Slots.mutex` and `Threads.mutex` are
//! leaves.
// CANARY: REQ=REQ-AUDIT-LIVE-STREAMS; FEATURE="StreamMultiplexing"; ASPECT=ThreadsSharesSlots; STATUS=TESTED; TEST=tests/test_audit_live_streams.zig; OWNER=server; UPDATED=2026-12-24

const std = @import("std");

fn threadIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn timeoutOf(ns: u64) std.Io.Timeout {
    return .{ .duration = .{ .raw = .fromNanoseconds(@intCast(ns)), .clock = .awake } };
}

fn nowNs() u64 {
    return @intCast(std.Io.Clock.awake.now(threadIo()).nanoseconds);
}

pub const Task = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque) void,
};

/// Threads that run one task after another and end when none comes.
pub const Threads = struct {
    mutex: std.Io.Mutex = .init,
    parked: ?*Parked = null,
    parked_count: u32 = 0,
    stopping: bool = false,
    /// Started and not ended; the futex `stop` waits on.
    alive: std.atomic.Value(u32) = .init(0),
    /// The parser's deepest legal query fits (`first_stream_owner_stack_size`).
    stack_size: usize = 16 * 1024 * 1024,
    idle_ns: u64 = 10 * std.time.ns_per_s,
    /// More than this many do not wait for a next stream.
    max_parked: u32 = 64,

    /// On the waiting thread's stack: it takes `mutex` once more before it
    /// goes on, so the waker is done with it by then.
    const Parked = struct {
        task: ?Task = null,
        woken: std.atomic.Value(u32) = .init(0),
        next: ?*Parked = null,
    };

    /// Run `task` on a thread of its own. An error means that it was not
    /// started: the system has no thread to give, or the server stops.
    pub fn start(self: *Threads, task: Task) error{NoThread}!void {
        {
            self.mutex.lockUncancelable(threadIo());
            defer self.mutex.unlock(threadIo());
            if (self.stopping) return error.NoThread;
            if (self.parked) |p| {
                self.parked = p.next;
                self.parked_count -= 1;
                p.task = task;
                wake(p);
                return;
            }
            _ = self.alive.fetchAdd(1, .acq_rel);
        }
        const thread = std.Thread.spawn(.{ .stack_size = self.stack_size }, main, .{ self, task }) catch {
            self.ended();
            return error.NoThread;
        };
        thread.detach();
    }

    /// From now on no thread is started, and those without a stream end.
    pub fn beginStop(self: *Threads) void {
        self.mutex.lockUncancelable(threadIo());
        defer self.mutex.unlock(threadIo());
        self.stopping = true;
        while (self.parked) |p| {
            self.parked = p.next;
            self.parked_count -= 1;
            wake(p);
        }
    }

    /// Wait for every thread to end, at most `timeout_ns`. Returns how many
    /// still run.
    pub fn stop(self: *Threads, timeout_ns: u64) u32 {
        self.beginStop();
        const until = nowNs() +| timeout_ns;
        while (true) {
            const left = self.alive.load(.acquire);
            const now = nowNs();
            if (left == 0 or now >= until) return left;
            threadIo().futexWaitTimeout(u32, &self.alive.raw, left, timeoutOf(until - now)) catch {};
        }
    }

    fn wake(p: *Parked) void {
        p.woken.store(1, .release);
        threadIo().futexWake(u32, &p.woken.raw, 1);
    }

    fn ended(self: *Threads) void {
        _ = self.alive.fetchSub(1, .acq_rel);
        threadIo().futexWake(u32, &self.alive.raw, 1);
    }

    fn main(self: *Threads, first: Task) void {
        defer self.ended();
        var task = first;
        while (true) {
            task.run(task.context);
            task = self.next() orelse return;
        }
    }

    fn next(self: *Threads) ?Task {
        var me: Parked = .{};
        {
            self.mutex.lockUncancelable(threadIo());
            defer self.mutex.unlock(threadIo());
            if (self.stopping or self.parked_count >= self.max_parked) return null;
            me.next = self.parked;
            self.parked = &me;
            self.parked_count += 1;
        }
        const until = nowNs() +| self.idle_ns;
        while (me.woken.load(.acquire) == 0) {
            const now = nowNs();
            if (now >= until) break;
            threadIo().futexWaitTimeout(u32, &me.woken.raw, 0, timeoutOf(until - now)) catch {};
        }
        self.mutex.lockUncancelable(threadIo());
        defer self.mutex.unlock(threadIo());
        if (me.woken.load(.acquire) != 0) return me.task;
        var at = &self.parked;
        while (at.*) |p| : (at = &p.next) if (p == &me) {
            at.* = me.next;
            self.parked_count -= 1;
            break;
        };
        return null;
    }
};

/// What a running statement counts as.
pub const Lane = enum(u2) {
    slot,
    /// Of an open transaction, while every slot was taken.
    transaction,
    /// Gave its slot back while its client was slow to read. It stays here
    /// when it goes on.
    slow_client,
};
const Counts = [3]u32;

/// One account's streams and statements. Kept while it holds a stream.
pub const Account = struct {
    name: []const u8,
    /// Under `Shares.mutex`.
    held: u32 = 0,
    /// Under `Slots.mutex`.
    executing: Counts = @splat(0),
};

pub const Shares = struct {
    mutex: std.Io.Mutex = .init,
    accounts: std.StringHashMapUnmanaged(*Account) = .empty,

    /// What one account may hold of `total` streams.
    pub fn accountLimit(total: u32) u32 {
        return @max(1, total / 2);
    }

    /// Count one more stream for `name`. Pair with `release`.
    pub fn hold(self: *Shares, gpa: std.mem.Allocator, name: []const u8, total: u32) error{ TooManyStreams, OutOfMemory }!*Account {
        self.mutex.lockUncancelable(threadIo());
        defer self.mutex.unlock(threadIo());
        if (self.accounts.get(name)) |a| {
            if (a.held >= accountLimit(total)) return error.TooManyStreams;
            a.held += 1;
            return a;
        }
        const a = try gpa.create(Account);
        errdefer gpa.destroy(a);
        a.* = .{ .name = try gpa.dupe(u8, name), .held = 1 };
        errdefer gpa.free(a.name);
        try self.accounts.put(gpa, a.name, a);
        return a;
    }

    pub fn release(self: *Shares, gpa: std.mem.Allocator, a: *Account) void {
        self.mutex.lockUncancelable(threadIo());
        defer self.mutex.unlock(threadIo());
        a.held -= 1;
        if (a.held > 0) return;
        _ = self.accounts.remove(a.name);
        if (self.accounts.count() == 0) self.accounts.clearAndFree(gpa);
        gpa.free(a.name);
        gpa.destroy(a);
    }
};

pub const Slots = struct {
    mutex: std.Io.Mutex = .init,
    /// The limit of each lane.
    max: u32 = 64,
    used: Counts = @splat(0),
    waiters: std.DoublyLinkedList = .{},

    const Waiter = struct {
        node: std.DoublyLinkedList.Node = .{},
        account: ?*Account,
        granted: std.atomic.Value(u32) = .init(0),
    };

    /// How long a statement waits for a slot before it is refused.
    pub const wait_ns: u64 = 30 * std.time.ns_per_s;
    /// How often a waiting statement looks whether it was cancelled.
    const look_ns: u64 = 50 * std.time.ns_per_ms;

    /// One account leaves an eighth of each lane, and at least one, to others.
    fn accountLimit(self: *const Slots) u32 {
        return @max(1, self.max -| @max(1, self.max / 8));
    }

    fn free(self: *const Slots, lane: Lane, account: ?*const Account) bool {
        const i = @intFromEnum(lane);
        if (self.used[i] >= self.max) return false;
        return if (account) |a| a.executing[i] < self.accountLimit() else true;
    }

    fn count(self: *Slots, lane: Lane, account: ?*Account) void {
        self.used[@intFromEnum(lane)] += 1;
        if (account) |a| a.executing[@intFromEnum(lane)] += 1;
    }

    fn uncount(self: *Slots, lane: Lane, account: ?*Account) void {
        self.used[@intFromEnum(lane)] -= 1;
        if (account) |a| a.executing[@intFromEnum(lane)] -= 1;
        if (lane == .slot) self.grant();
    }

    /// Wait for a slot, in order of arrival. The caller holds no lock.
    /// `gone` ends the wait: the client left or cancelled.
    pub fn take(self: *Slots, account: ?*Account, timeout_ns: u64, gone: anytype) error{ TooManyRunningStatements, Cancelled }!void {
        var me: Waiter = .{ .account = account };
        {
            self.mutex.lockUncancelable(threadIo());
            defer self.mutex.unlock(threadIo());
            if (self.free(.slot, account)) return self.count(.slot, account);
            self.waiters.append(&me.node);
        }
        const until = nowNs() +| timeout_ns;
        while (me.granted.load(.acquire) == 0) {
            const now = nowNs();
            const cancelled = gone.gone();
            if (now >= until or cancelled) {
                self.mutex.lockUncancelable(threadIo());
                defer self.mutex.unlock(threadIo());
                if (me.granted.load(.acquire) != 0) return;
                self.waiters.remove(&me.node);
                return if (cancelled) error.Cancelled else error.TooManyRunningStatements;
            }
            threadIo().futexWaitTimeout(u32, &me.granted.raw, 0, timeoutOf(@min(look_ns, until - now))) catch {};
        }
        // The one that granted it is done with `me`.
        self.mutex.lockUncancelable(threadIo());
        self.mutex.unlock(threadIo());
    }

    /// For a statement that must not wait: a slot, else a place among the
    /// open transactions' statements, else an error at once.
    pub fn takeNow(self: *Slots, account: ?*Account) error{TooManyRunningStatements}!Lane {
        self.mutex.lockUncancelable(threadIo());
        defer self.mutex.unlock(threadIo());
        for ([_]Lane{ .slot, .transaction }) |lane| if (self.free(lane, account)) {
            self.count(lane, account);
            return lane;
        };
        return error.TooManyRunningStatements;
    }

    /// The client is slow to read: let another statement have the slot. False
    /// when as many as may have done so; the statement then keeps it.
    fn giveBack(self: *Slots, account: ?*Account) bool {
        self.mutex.lockUncancelable(threadIo());
        defer self.mutex.unlock(threadIo());
        if (!self.free(.slow_client, account)) return false;
        self.count(.slow_client, account);
        self.uncount(.slot, account);
        return true;
    }

    /// The statement ended.
    pub fn end(self: *Slots, lane: Lane, account: ?*Account) void {
        self.mutex.lockUncancelable(threadIo());
        defer self.mutex.unlock(threadIo());
        self.uncount(lane, account);
    }

    /// Under `mutex`: hand free slots to those that wait.
    fn grant(self: *Slots) void {
        var at = self.waiters.first;
        while (at) |node| {
            if (self.used[0] >= self.max) return;
            at = node.next;
            const w: *Waiter = @fieldParentPtr("node", node);
            if (!self.free(.slot, w.account)) continue;
            self.waiters.remove(node);
            self.count(.slot, w.account);
            w.granted.store(1, .release);
            threadIo().futexWake(u32, &w.granted.raw, 1);
        }
    }

    fn running(self: *Slots, lane: Lane) u32 {
        self.mutex.lockUncancelable(threadIo());
        defer self.mutex.unlock(threadIo());
        return self.used[@intFromEnum(lane)];
    }
};

/// The slot of the statement this thread runs, for `writeWaits`.
threadlocal var t_held: ?*Held = null;

pub const Held = struct {
    slots: *Slots,
    account: ?*Account,
    lane: Lane,

    /// Call once the statement is counted in `lane`; `end` counts it out.
    pub fn begin(self: *Held) void {
        t_held = self;
    }

    pub fn end(self: *Held) void {
        t_held = null;
        self.slots.end(self.lane, self.account);
    }
};

/// The writer's hook (`transport/quic.zig` `on_write_wait`).
pub fn writeWaits() void {
    const h = t_held orelse return;
    if (h.lane == .slot and h.slots.giveBack(h.account)) h.lane = .slow_client;
}

const Never = struct {
    fn gone(_: Never) bool {
        return false;
    }
};

test "stream_workers: a thread takes the next task, ends when idle, and stop ends the parked ones" {
    const T = struct {
        var ran: std.atomic.Value(u32) = .init(0);
        fn run(_: *anyopaque) void {
            _ = ran.fetchAdd(1, .acq_rel);
        }
    };
    var threads: Threads = .{ .idle_ns = 3600 * std.time.ns_per_s };
    var ctx: u8 = 0;
    const task: Task = .{ .context = &ctx, .run = T.run };
    const parked = struct {
        fn wait(t: *Threads, n: u32) !void {
            for (0..1000) |_| {
                t.mutex.lockUncancelable(threadIo());
                const have = t.parked_count;
                t.mutex.unlock(threadIo());
                if (have == n) return;
                threadIo().sleep(.fromMilliseconds(5), .awake) catch {};
            }
            return error.NotReached;
        }
    };
    try threads.start(task);
    try parked.wait(&threads, 1);
    try threads.start(task);
    try std.testing.expectEqual(@as(u32, 1), threads.alive.load(.acquire));
    try parked.wait(&threads, 1);
    const begun = nowNs();
    try std.testing.expectEqual(@as(u32, 0), threads.stop(60 * std.time.ns_per_s));
    try std.testing.expect(nowNs() - begun < 30 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(u32, 2), T.ran.load(.acquire));
    try std.testing.expectError(error.NoThread, threads.start(task));

    // Ends by itself.
    var brief: Threads = .{ .idle_ns = std.time.ns_per_ms };
    try brief.start(task);
    for (0..6000) |_| {
        if (brief.alive.load(.acquire) == 0) break;
        threadIo().sleep(.fromMilliseconds(5), .awake) catch {};
    } else return error.NotEnded;
}

test "stream_workers: a thread that cannot be started is an error and is not counted" {
    var threads: Threads = .{ .stack_size = 1 << 60 };
    var ctx: u8 = 0;
    const T = struct {
        fn run(_: *anyopaque) void {}
    };
    try std.testing.expectError(error.NoThread, threads.start(.{ .context = &ctx, .run = T.run }));
    try std.testing.expectEqual(@as(u32, 0), threads.alive.load(.acquire));
}

test "stream_workers: an account holds at most half" {
    const gpa = std.testing.allocator;
    var shares: Shares = .{};
    const a = try shares.hold(gpa, "a", 4);
    _ = try shares.hold(gpa, "a", 4);
    try std.testing.expectError(error.TooManyStreams, shares.hold(gpa, "a", 4));
    const b = try shares.hold(gpa, "b", 4);
    shares.release(gpa, a);
    _ = try shares.hold(gpa, "a", 4);
    shares.release(gpa, a);
    shares.release(gpa, a);
    shares.release(gpa, b);
    try std.testing.expectEqual(@as(usize, 0), shares.accounts.count());
}

test "stream_workers: slots leave room for others and are handed on" {
    var slots: Slots = .{ .max = 2 };
    var a: Account = .{ .name = "a" };
    var b: Account = .{ .name = "b" };
    try slots.take(&a, 0, Never{});
    try std.testing.expectError(error.TooManyRunningStatements, slots.take(&a, std.time.ns_per_ms, Never{}));
    try slots.take(&b, 0, Never{});

    const W = struct {
        fn run(s: *Slots, account: *Account, got: *std.atomic.Value(bool)) void {
            s.take(account, 60 * std.time.ns_per_s, Never{}) catch return;
            got.store(true, .release);
        }
    };
    var got: std.atomic.Value(bool) = .init(false);
    const t = try std.Thread.spawn(.{}, W.run, .{ &slots, &b, &got });
    slots.end(.slot, &b);
    t.join();
    try std.testing.expect(got.load(.acquire));
    slots.end(.slot, &a);
    slots.end(.slot, &b);
    try std.testing.expectEqual(@as(Counts, @splat(0)), slots.used);
}

test "stream_workers: transactions and slow clients are bounded and leave the slots of others alone" {
    var slots: Slots = .{ .max = 8 };
    var a: Account = .{ .name = "a" };
    var b: Account = .{ .name = "b" };
    // Seven statements whose clients do not read, seven more in slots, seven
    // more of open transactions: all that `a` can have.
    var slow: [7]Held = undefined;
    for (&slow) |*h| {
        try slots.take(&a, 0, Never{});
        h.* = .{ .slots = &slots, .account = &a, .lane = .slot };
        h.begin();
        writeWaits();
        writeWaits();
        try std.testing.expectEqual(Lane.slow_client, h.lane);
    }
    for (0..7) |_| try std.testing.expectEqual(Lane.slot, try slots.takeNow(&a));
    for (0..7) |_| try std.testing.expectEqual(Lane.transaction, try slots.takeNow(&a));
    try std.testing.expectError(error.TooManyRunningStatements, slots.takeNow(&a));
    try std.testing.expectError(error.TooManyRunningStatements, slots.take(&a, 0, Never{}));
    // One more slow client of `a` keeps its slot.
    slots.end(.slot, &a);
    try slots.take(&a, 0, Never{});
    var kept: Held = .{ .slots = &slots, .account = &a, .lane = .slot };
    kept.begin();
    writeWaits();
    try std.testing.expectEqual(Lane.slot, kept.lane);

    // `b` runs a statement, one of a transaction, and has a slow client.
    try slots.take(&b, 0, Never{});
    try std.testing.expectEqual(Lane.transaction, try slots.takeNow(&b));
    var other: Held = .{ .slots = &slots, .account = &b, .lane = .slot };
    other.begin();
    writeWaits();
    try std.testing.expectEqual(Lane.slow_client, other.lane);
    for (std.enums.values(Lane)) |lane| try std.testing.expect(slots.running(lane) <= slots.max);

    other.end();
    slots.end(.transaction, &b);
    kept.end();
    for (0..6) |_| slots.end(.slot, &a);
    for (0..7) |_| slots.end(.transaction, &a);
    for (&slow) |*h| h.end();
    try std.testing.expectEqual(@as(Counts, @splat(0)), slots.used);
}
