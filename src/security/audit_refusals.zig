//! Limits the audit records that a refused request leaves. A client that may
//! do nothing can still be refused as often as it likes; without a limit its
//! refusals fill a log, and one that is lost in the flood is hidden.
//!
//! The first refusals of a kind (user, address, graph, what was asked) in a
//! window are recorded in full. The next one writes a notice at once, and the
//! rest are counted: `sweep` writes their number when the window is over. The
//! windows of a client that goes on double, up to an hour.
//!
//! Each user has room for `kinds_per_user` kinds in each log, which nobody else
//! can use up. Past it a user's kinds differ by graph only, so a graph that is
//! attacked is always named. The callers bound the rest: `what` is one of the
//! server's words, a user is one that exists (or ""), and all the graphs that
//! do not exist are one, `no_such_graph`.

const std = @import("std");

/// The address of the client this thread serves, as the transports format it;
/// "" outside a request.
pub threadlocal var request_peer: []const u8 = "";

pub const Sink = enum {
    /// The log of the graph `__geode_security`.
    security_graph,
    /// The server's own log.
    process,
};

pub const Verdict = enum {
    record,
    /// The first one too many: record a notice of one suppressed refusal.
    notice,
    /// It has been counted.
    counted,
};

pub const Kind = struct {
    sink: Sink,
    /// "" for a client that has not logged in.
    user: []const u8,
    peer: []const u8,
    /// A graph that exists, `no_such_graph`, or "".
    graph: []const u8,
    /// What was asked: one of a few words of the server's, never the client's
    /// text or anything the client can make many of.
    what: []const u8,
};

pub const recorded_per_window = 10;
pub const first_window_ms: i64 = 60_000;
pub const longest_window_ms: i64 = 3_600_000;
pub const kinds_per_user = 64;
pub const no_such_graph = "(no such graph)";

/// The peer a refusal counts for: an IPv6 host has a /64 to choose from, except
/// in the networks whose /64 is not one host's (`peer_conn_limit.zig`).
pub fn peerOf(buf: *[48]u8, address: []const u8) []const u8 {
    if (address.len != 39 or address[4] != ':') return address[0..@min(address.len, buf.len)];
    for ([_][]const u8{ "fe80:0000:0000:0000:", "0064:ff9b:0000:0000:0000:0000:", "0000:0000:0000:0000:0000:ffff:" }) |net| {
        if (std.mem.startsWith(u8, address, net)) return address;
    }
    return std.fmt.bufPrint(buf, "{s}::/64", .{address[0..19]}) catch address;
}

pub const Limiter = struct {
    allocator: std.mem.Allocator,
    /// Leaf: nothing else is acquired while it is held.
    mutex: std.Io.Mutex = .init,
    kinds: std.StringHashMapUnmanaged(Entry) = .empty,
    next_sweep_ms: i64 = 0,

    const Entry = struct {
        kind: Kind,
        began_ms: i64,
        window_ms: i64 = first_window_ms,
        seen: u64 = 0,
        /// Counted, and not told in a record yet.
        untold: u64 = 0,

        fn quiet(e: *const Entry) bool {
            return e.seen <= recorded_per_window / 2;
        }

        fn next(e: *Entry, now_ms: i64) void {
            const window = if (e.quiet()) first_window_ms else @min(e.window_ms * 2, longest_window_ms);
            e.* = .{ .kind = e.kind, .began_ms = now_ms, .window_ms = window };
        }
    };

    /// The action of a kind past `kinds_per_user`.
    const several = "(several)";

    pub fn admit(self: *Limiter, kind: Kind, now_ms: i64) Verdict {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const e = self.entry(kind, now_ms) catch return .record; // Never hidden for want of memory.
        // Over with nothing to tell: a new one begins. The rest is `sweep`'s.
        if (e.untold == 0 and now_ms - e.began_ms >= e.window_ms) e.next(now_ms);
        e.seen += 1;
        if (e.seen <= recorded_per_window) return .record;
        if (e.seen == recorded_per_window + 1) return .notice;
        e.untold += 1;
        return .counted;
    }

    fn entry(self: *Limiter, wanted: Kind, now_ms: i64) !*Entry {
        var buf: [1024]u8 = undefined;
        var kind = wanted;
        kind.user = kind.user[0..@min(kind.user.len, 256)];
        kind.graph = kind.graph[0..@min(kind.graph.len, 256)];
        if (self.kinds.getPtr(try keyOf(&buf, kind))) |e| return e;
        var of_user: usize = 0;
        var it = self.kinds.valueIterator();
        while (it.next()) |e| {
            if (e.kind.sink == kind.sink and std.mem.eql(u8, e.kind.user, kind.user)) of_user += 1;
        }
        if (of_user >= kinds_per_user) {
            kind.peer = "";
            kind.what = several;
            if (self.kinds.getPtr(try keyOf(&buf, kind))) |e| return e;
        }
        const own = try cloneKind(self.allocator, kind);
        errdefer freeKind(self.allocator, own);
        const key = try self.allocator.dupe(u8, try keyOf(&buf, kind));
        errdefer self.allocator.free(key);
        try self.kinds.put(self.allocator, key, .{ .kind = own, .began_ms = now_ms });
        return self.kinds.getPtr(key).?;
    }

    fn keyOf(buf: []u8, k: Kind) ![]const u8 {
        return std.fmt.bufPrint(buf, "{t}\x00{s}\x00{s}\x00{s}\x00{s}", .{ k.sink, k.user, k.peer, k.graph, k.what });
    }

    /// Hand `tell(ctx, kind, n)` the number of refusals counted in each window
    /// that is over, or in all of them (`last`: the server stops). It returns
    /// false when it could not record it; the number is kept then. Called with
    /// no lock held that `tell` takes.
    pub fn sweep(self: *Limiter, now_ms: i64, last: bool, ctx: anytype, comptime tell: fn (@TypeOf(ctx), Kind, u64) bool) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const Due = struct { key: []const u8, kind: Kind, n: u64 };
        var due: std.ArrayList(Due) = .empty;
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (!last and now_ms < self.next_sweep_ms) return;
            self.next_sweep_ms = now_ms + 1000;
            var over: std.ArrayList([]const u8) = .empty;
            var it = self.kinds.iterator();
            while (it.next()) |kv| {
                const e = kv.value_ptr;
                if (!last and now_ms - e.began_ms < e.window_ms) continue;
                if (e.quiet()) {
                    over.append(arena.allocator(), kv.key_ptr.*) catch continue;
                    continue;
                }
                if (e.untold > 0) {
                    const a = arena.allocator();
                    const key = a.dupe(u8, kv.key_ptr.*) catch continue;
                    const kind = cloneKind(a, e.kind) catch continue;
                    due.append(a, .{ .key = key, .kind = kind, .n = e.untold }) catch continue;
                }
                e.next(now_ms);
            }
            for (over.items) |key| {
                const kv = self.kinds.fetchRemove(key) orelse continue;
                freeKind(self.allocator, kv.value.kind);
                self.allocator.free(kv.key);
            }
        }
        for (due.items) |d| {
            if (tell(ctx, d.kind, d.n)) continue;
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const e = self.kinds.getPtr(d.key) orelse continue;
            e.untold += d.n;
            e.seen = @max(e.seen, recorded_per_window + 1);
        }
    }

    pub fn deinit(self: *Limiter) void {
        var it = self.kinds.iterator();
        while (it.next()) |kv| {
            freeKind(self.allocator, kv.value_ptr.kind);
            self.allocator.free(kv.key_ptr.*);
        }
        self.kinds.deinit(self.allocator);
    }
};

fn cloneKind(a: std.mem.Allocator, k: Kind) !Kind {
    const user = try a.dupe(u8, k.user);
    errdefer a.free(user);
    const peer = try a.dupe(u8, k.peer);
    errdefer a.free(peer);
    const graph = try a.dupe(u8, k.graph);
    errdefer a.free(graph);
    return .{ .sink = k.sink, .user = user, .peer = peer, .graph = graph, .what = try a.dupe(u8, k.what) };
}

fn freeKind(a: std.mem.Allocator, k: Kind) void {
    a.free(k.user);
    a.free(k.peer);
    a.free(k.graph);
    a.free(k.what);
}

/// The server's.
pub var limiter: Limiter = .{ .allocator = std.heap.c_allocator };

pub fn monotonicMs() i64 {
    var ts: std.posix.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

const testing = std.testing;

const Tally = struct {
    told: u64 = 0,
    records: usize = 0,
    works: bool = true,

    fn tell(self: *Tally, _: Kind, n: u64) bool {
        if (!self.works) return false;
        self.told += n;
        self.records += 1;
        return true;
    }
};

test "a flood leaves few records and none is lost from the count" {
    var l = Limiter{ .allocator = testing.allocator };
    defer l.deinit();
    const kind = Kind{ .sink = .security_graph, .user = "eve", .peer = "10.0.0.1", .graph = "secret", .what = "UseGraph" };
    var tally = Tally{};
    var recorded: u64 = 0;
    var asked: u64 = 0;
    // Ten refusals a second for a day.
    var now: i64 = 0;
    while (now < 24 * 3_600_000) : (now += 100) {
        asked += 1;
        if (l.admit(kind, now) != .counted) recorded += 1;
        l.sweep(now, false, &tally, Tally.tell);
    }
    tally.works = false;
    l.sweep(now, true, &tally, Tally.tell);
    tally.works = true;
    l.sweep(now, true, &tally, Tally.tell);
    try testing.expectEqual(asked, recorded + tally.told);
    try testing.expect(recorded + tally.records < 400);
    // Another kind is recorded at once meanwhile.
    var other = kind;
    other.what = "DropGraph";
    try testing.expectEqual(.record, l.admit(other, now));
}

test "occasional refusals are all recorded, and their kinds forgotten" {
    var l = Limiter{ .allocator = testing.allocator };
    defer l.deinit();
    const kind = Kind{ .sink = .process, .user = "bob", .peer = "", .graph = "", .what = "x" };
    var tally = Tally{};
    var now: i64 = 0;
    for (0..100) |_| {
        try testing.expectEqual(.record, l.admit(kind, now));
        now += 15_000;
    }
    l.sweep(now + first_window_ms, false, &tally, Tally.tell);
    try testing.expectEqual(@as(usize, 0), tally.records);
    try testing.expectEqual(@as(u32, 0), l.kinds.count());
}

test "a user's kinds are bounded, and each graph is still named" {
    var l = Limiter{ .allocator = testing.allocator };
    defer l.deinit();
    var buf: [24]u8 = undefined;
    var recorded: usize = 0;
    const flood = 1000;
    for (0..flood) |i| {
        const peer = try std.fmt.bufPrint(&buf, "10.0.{d}.{d}", .{ i / 256, i % 256 });
        if (l.admit(.{ .sink = .security_graph, .user = "eve", .peer = peer, .graph = "secret", .what = "UseGraph" }, 0) == .record) recorded += 1;
    }
    try testing.expectEqual(@as(usize, kinds_per_user + recorded_per_window), recorded);
    try testing.expectEqual(@as(u32, kinds_per_user + 1), l.kinds.count());
    // Another graph is another kind, whatever came before.
    for (0..recorded_per_window) |_| {
        try testing.expectEqual(.record, l.admit(.{ .sink = .security_graph, .user = "eve", .peer = "10.0.0.1", .graph = "payroll", .what = "UseGraph" }, 0));
    }
    try testing.expectEqual(@as(u32, kinds_per_user + 2), l.kinds.count());
    var tally = Tally{};
    l.sweep(0, true, &tally, Tally.tell);
    try testing.expectEqual(@as(u64, flood), recorded + 1 + tally.told); // And the notice.
}

test "nobody uses up another user's room" {
    var l = Limiter{ .allocator = testing.allocator };
    defer l.deinit();
    var buf: [24]u8 = undefined;
    var user_buf: [24]u8 = undefined;
    for (0..40) |u| for (0..100) |i| {
        const user = try std.fmt.bufPrint(&user_buf, "eve{d}", .{u});
        const peer = try std.fmt.bufPrint(&buf, "10.0.0.{d}", .{i});
        _ = l.admit(.{ .sink = .process, .user = user, .peer = peer, .graph = "", .what = "x" }, 0);
    };
    for ([_][]const u8{ "geode.auth.user_drop", "geode.auth.user_create" }) |what| {
        try testing.expectEqual(.record, l.admit(.{ .sink = .process, .user = "bob", .peer = "10.0.0.1", .graph = "", .what = what }, 0));
    }
    try testing.expectEqual(@as(u32, 40 * (kinds_per_user + 1) + 2), l.kinds.count());
}

test "an IPv6 peer is its /64" {
    var buf: [48]u8 = undefined;
    try testing.expectEqualStrings("2001:0db8:0001:0002::/64", peerOf(&buf, "2001:0db8:0001:0002:aaaa:bbbb:cccc:dddd"));
    try testing.expectEqualStrings("192.168.100.200", peerOf(&buf, "192.168.100.200"));
}

test "a link-local, NAT64 or IPv4-mapped peer is its whole address" {
    var buf: [48]u8 = undefined;
    for ([_][]const u8{ "fe80:0000:0000:0000:aaaa:bbbb:cccc:dddd", "0064:ff9b:0000:0000:0000:0000:c000:0201", "0000:0000:0000:0000:0000:ffff:c000:0201" }) |peer| {
        try testing.expectEqualStrings(peer, peerOf(&buf, peer));
    }
    try testing.expectEqualStrings("0064:ff9b:0000:0000::/64", peerOf(&buf, "0064:ff9b:0000:0000:0001:0000:c000:0201"));
}
