//! GAP-0959: keeps the statements of the bulk write paths out of a running
//! materialized read of the same graph, and the read out of theirs.
//!
//! Those paths hold the graph's `rwlock` SHARED and one shard lock, for one
//! node or relationship at a time, so a read holding `rwlock` SHARED does not
//! exclude them: it could show a later statement and miss an earlier one.
//!
//! Two groups, any number of either at once, never both. A group that waits
//! goes next: when the other group's last member leaves, the members that wait
//! by then are admitted, and later arrivals of the other group queue behind
//! them. Reads can be long, so a reader queues behind a waiting writer only
//! for as long as `ReaderQueue` says, and then joins the reads that run.
//!
//! Lock order: store lock -> this -> merge tuple locks -> graph `rwlock`.

const std = @import("std");
const read_budget = @import("../read_budget.zig");

pub const Side = enum(u1) {
    readers,
    writers,

    fn other(self: Side) Side {
        return if (self == .readers) .writers else .readers;
    }
};

pub const default_writer_timeout_ns: u64 = 120 * std.time.ns_per_s;
/// How long a bulk write waits for the reads of its graph
/// (GEODE_GRAPH_WRITE_LOCK_TIMEOUT_MS, as an executor write does).
pub var writer_timeout_ns: std.atomic.Value(u64) = .init(default_writer_timeout_ns);

// CANARY: REQ=REQ-GAP-0959-READ-WAITS; FEATURE="StatementIsolation"; ASPECT=ReaderQueueBound; STATUS=TESTED; TEST=tests/test_audit_read_holds.zig; OWNER=storage; UPDATED=2026-12-22
/// How long a reader queues behind the writers waiting for the reads that
/// run: `queue_ns` at most, so that one long read and one write do not hold up
/// every other read of the graph. Reads that keep overlapping would then shut
/// the writers out, so while none got in for `open_ns` the graph is closed to
/// new readers for `closed_ns`, and again after another `open_ns`.
///
/// A reader waits `queue_ns`, in a closed phase up to `queue_ns + closed_ns`.
/// A writer gets in when the reads that ran as it came have ended, if reads
/// take less than `queue_ns`; within `open_ns + closed_ns`, if they take less
/// than `closed_ns`; else when they leave a gap, or it times out.
pub const ReaderQueue = struct {
    pub const queue_ns: u64 = std.time.ns_per_s;
    pub const open_ns: u64 = 30 * std.time.ns_per_s;
    pub const closed_ns: u64 = 10 * std.time.ns_per_s;

    /// When the next closed phase begins; 0 while no writer had to wait since
    /// the last one got in.
    next_close_ns: std.atomic.Value(u64) = .init(0),

    pub fn writerWaits(self: *ReaderQueue, now: u64) void {
        _ = self.next_close_ns.cmpxchgStrong(0, now + open_ns, .acq_rel, .monotonic);
    }

    pub fn writerIn(self: *ReaderQueue) void {
        self.next_close_ns.store(0, .release);
    }

    /// Does a reader that came at `since` still queue, a writer waiting?
    pub fn queues(self: *ReaderQueue, since: u64, now: u64) bool {
        if (now -| since < queue_ns) return true;
        const close = self.next_close_ns.load(.acquire);
        if (close == 0 or now < close) return false;
        if (now < close + closed_ns) return true;
        // Over, or no writer waited while it was due: the next one.
        _ = self.next_close_ns.cmpxchgStrong(close, now + open_ns, .acq_rel, .monotonic);
        return false;
    }
};

pub const Gate = struct {
    mutex: std.Io.Mutex = .init,
    active: [2]u32 = .{ 0, 0 },
    waiting: [2]u32 = .{ 0, 0 },
    /// Waiters let in ahead of the other side's.
    admitted: [2]u32 = .{ 0, 0 },
    /// Bumped whenever a waiter may go on.
    turn: std.atomic.Value(u32) = .init(0),
    queue: ReaderQueue = .{},

    fn io() std.Io {
        return std.Io.Threaded.global_single_threaded.io();
    }

    /// Wait until no member of the other side is in, and enter. Ends with
    /// `ReadQueryCancelled` when `cancel` trips first. A reader came at
    /// `since`, which is now unless it queued for another graph before.
    pub fn enter(self: *Gate, side: Side, cancel: read_budget.CancelFlags, since: u64) error{ReadQueryCancelled}!void {
        const s = @intFromEnum(side);
        self.mutex.lockUncancelable(io());
        if (self.mayEnter(side, since)) {
            self.goIn(side);
            self.mutex.unlock(io());
            return;
        }
        self.waiting[s] += 1;
        if (side == .writers) self.queue.writerWaits(read_budget.monoNs());
        while (true) {
            const seen = self.turn.load(.acquire);
            self.mutex.unlock(io());
            // error-policy: A — the loop looks again, only sooner.
            io().futexWaitTimeout(u32, &self.turn.raw, seen, .{ .duration = .{ .raw = .fromMilliseconds(2), .clock = .awake } }) catch {};
            self.mutex.lockUncancelable(io());
            const enters = self.mayEnter(side, since);
            if (!enters and !cancel.tripped()) continue;
            self.waiting[s] -= 1;
            if (enters) self.goIn(side);
            self.admitted[s] = @min(self.admitted[s] -| @intFromBool(enters), self.waiting[s]);
            if (!enters) self.wake();
            self.mutex.unlock(io());
            return if (enters) {} else error.ReadQueryCancelled;
        }
    }

    /// Enter at once if a member of `side` is in, past those that wait: for a
    /// thread whose work the member waits for. False if none is in.
    pub fn join(self: *Gate, side: Side) bool {
        self.mutex.lockUncancelable(io());
        defer self.mutex.unlock(io());
        if (self.active[@intFromEnum(side)] == 0) return false;
        self.goIn(side);
        return true;
    }

    pub fn leave(self: *Gate, side: Side) void {
        const s = @intFromEnum(side);
        const o = @intFromEnum(side.other());
        self.mutex.lockUncancelable(io());
        defer self.mutex.unlock(io());
        self.active[s] -= 1;
        if (self.active[s] > 0) return;
        self.admitted[o] = self.waiting[o];
        self.wake();
    }

    fn goIn(self: *Gate, side: Side) void {
        self.active[@intFromEnum(side)] += 1;
        if (side == .writers) self.queue.writerIn();
    }

    fn mayEnter(self: *Gate, side: Side, since: u64) bool {
        const s = @intFromEnum(side);
        const o = @intFromEnum(side.other());
        if (self.active[o] > 0) return false;
        if (self.waiting[o] == 0 or self.admitted[s] > 0 or (self.active[s] == 0 and self.admitted[o] == 0)) return true;
        return side == .readers and self.active[s] > 0 and !self.queue.queues(since, read_budget.monoNs());
    }

    fn wake(self: *Gate) void {
        if (self.waiting[0] + self.waiting[1] == 0) return;
        _ = self.turn.fetchAdd(1, .release);
        io().futexWake(u32, &self.turn.raw, std.math.maxInt(u32));
    }
};
