//! Audit 2026-12-22, round 6 (items 3 and 4): what a cluster leader answers
//! when it does not apply a committed write in time. The applies are held as
//! a snapshot holds them (`applies_held`); the statements go through the real
//! gRPC handler. The write is stored in each case, and the answer says so: a
//! success with a note after 10 s, 40003 when the client cancels the wait or
//! the server stops. The next write to the graph is not evaluated meanwhile:
//! 40001 with nothing stored, or 57014 when it is cancelled.
//!
//! CANARY: REQ=REQ-AUDIT-R6-WRITE-ANSWER; FEATURE="DistributedCluster"; ASPECT=StoredNotAppliedAnswer; STATUS=TESTED; TEST=tests/test_audit_cluster_write_answer.zig; OWNER=distributed; UPDATED=2026-12-24

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const h3348 = @import("sonny3348_cluster_harness.zig");
const fx = h3348.fx;
const read_budget = geode.read_budget;

const Call = struct {
    ga: std.mem.Allocator,
    session: []const u8,
    query: []const u8,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    code: []const u8 = "",
    message: []const u8 = "",
    noted: bool = false,
    took_ms: i64 = 0,
    err: ?anyerror = null,

    fn go(self: *Call) void {
        defer self.done.store(true, .release);
        const prev = read_budget.streamCancelSource();
        read_budget.setStreamCancelSource(&self.cancel);
        defer read_budget.setStreamCancelSource(prev);
        const t0 = h3348.nowMs();
        defer self.took_ms = h3348.nowMs() - t0;
        const resp = fx.execute(self.ga, self.session, self.query) catch |err| {
            self.err = err;
            return;
        };
        if (resp.payload) |p| switch (p) {
            .@"error" => |e| {
                self.code = e.code;
                self.message = e.message;
            },
            else => {},
        };
        const status = resp.status orelse return;
        for ([_][]const []const u8{ status.additional_statuses.items, status.flagger_findings.items }) |list| {
            for (list) |s| if (std.mem.startsWith(u8, s, "ClusterApplyPending")) {
                self.noted = true;
            };
        }
    }

    const Stop = enum { no, cancel, shutdown, depose };

    fn run(h: *h3348.Harness, query: []const u8, stop: Stop) !Call {
        var c: Call = .{ .ga = h.ga(), .session = h.s, .query = query };
        const t = try std.Thread.spawn(.{ .stack_size = 16 * 1024 * 1024 }, go, .{&c});
        if (stop != .no) {
            fx.sleepMs(500);
            testing.expect(!c.done.load(.acquire)) catch |err| {
                t.join();
                std.debug.print("{s}: answered {s} without waiting\n", .{ query, c.code });
                return err;
            };
            switch (stop) {
                .no => {},
                .cancel => c.cancel.store(true, .release),
                .shutdown => h.cl.leader.shutdown.store(true, .release),
                .depose => {
                    try depose(h);
                    holdApplies(h, false);
                },
            }
        }
        t.join();
        if (stop == .shutdown) h.cl.leader.shutdown.store(false, .release);
        std.debug.print("{s}: code '{s}', noted {any}, {d} ms {s}\n", .{ query, c.code, c.noted, c.took_ms, c.message });
        if (c.err) |err| return err;
        return c;
    }
};

fn holdApplies(h: *h3348.Harness, held: bool) void {
    const raft = h.cl.leader.raft;
    const io = std.Io.Threaded.global_single_threaded.io();
    raft.inner_mutex.lockUncancelable(io);
    defer raft.inner_mutex.unlock(io);
    raft.applies_held = held;
}

/// The leader hears of a later term, as from a peer that calls an election.
fn depose(h: *h3348.Harness) !void {
    const l = h.cl.leader;
    const peer: u64 = if (l == h.cl.coords[0]) 2 else 1;
    try l.raft.stepInner(peer, .{ .request_vote = .{
        .term = l.raft.currentTerm() + 10,
        .candidate_id = peer,
        .last_log_index = 0,
        .last_log_term = 0,
        .pre_vote = false,
    } });
}

const add = "MATCH (n:Cnt {k: 1}) SET n.v = n.v + 1";

fn expectEarlierStored(c: Call, count: []const u8) !void {
    try testing.expectEqualStrings("40003", c.code);
    for ([_][]const u8{ "EarlierStatementStored", count, "ClusterNotLeader" }) |part| {
        if (std.mem.indexOf(u8, c.message, part) == null) return error.MessageLacksPart;
    }
}

// CANARY: REQ=REQ-AUDIT-R7-STORED-STATEMENTS; FEATURE="DistributedCluster"; ASPECT=LaterStatementAnswer; STATUS=TESTED; TEST=tests/test_audit_cluster_write_answer.zig; OWNER=distributed; UPDATED=2026-12-24
test "round 7, I1: a leader deposed after the first statement of a request does not say retry" {
    var h: h3348.Harness = .{};
    try h.init(&.{"CREATE (:Cnt {k: 1, v: 0})"});
    defer h.deinit();
    defer holdApplies(&h, false);
    // The second statement waits for the first one's apply when it happens.
    holdApplies(&h, true);
    const two = try Call.run(&h, add ++ "; " ++ add, .depose);
    try expectEarlierStored(two, "1 earlier statement");
    try testing.expectEqual(@as(usize, 1), try h3348.rowsOf(h.ga(), h.s, "MATCH (n:Cnt) WHERE n.v = 1 RETURN n.v AS v"));
}

test "round 7, I1: nor in a transaction of several requests" {
    var h: h3348.Harness = .{};
    try h.init(&.{"CREATE (:Cnt {k: 1, v: 0})"});
    defer h.deinit();
    for ([_][]const u8{ "START TRANSACTION", add, add }) |q| try testing.expectEqualStrings("", (try Call.run(&h, q, .no)).code);
    // The harness's three nodes apply into one store: the last to apply must
    // not be one that has only the first statement.
    _ = try h.cl.settle();
    try depose(&h);
    try expectEarlierStored(try Call.run(&h, add, .no), "2 earlier statement");
    const end = try Call.run(&h, "COMMIT", .no);
    try testing.expectEqualStrings("40003", end.code);
    try testing.expect(std.mem.indexOf(u8, end.message, "2 statement") != null);
    // The next request is on its own again.
    try testing.expectEqualStrings("40001", (try Call.run(&h, add, .no)).code);
    try testing.expectEqual(@as(usize, 1), try h3348.rowsOf(h.ga(), h.s, "MATCH (n:Cnt) WHERE n.v = 2 RETURN n.v AS v"));
}

test "round 7, M1: the time a write waits for the graph's lock is not its wait for the applies" {
    var h: h3348.Harness = .{};
    try h.init(&.{"CREATE (:Cnt {k: 1, v: 0})"});
    defer h.deinit();
    defer holdApplies(&h, false);
    holdApplies(&h, true);
    try testing.expect((try Call.run(&h, add, .no)).noted);

    var c: Call = .{ .ga = h.ga(), .session = h.s, .query = add };
    const lock = geode.graph_store.acquireGraphWriteLock("default");
    const t = std.Thread.spawn(.{ .stack_size = 16 * 1024 * 1024 }, Call.go, .{&c}) catch |err| {
        geode.graph_store.releaseGraphLock(lock);
        return err;
    };
    fx.sleepMs(31_000);
    geode.graph_store.releaseGraphLock(lock);
    fx.sleepMs(1_000);
    holdApplies(&h, false);
    t.join();
    std.debug.print("a write queued 31 s, then 1 s behind the applies: code '{s}' after {d} ms {s}\n", .{ c.code, c.took_ms, c.message });
    if (c.err) |err| return err;
    try testing.expectEqualStrings("", c.code);
}

test "a write stored and not applied is answered as what it is, and the next one is not evaluated" {
    var h: h3348.Harness = .{};
    try h.init(&.{"CREATE (:Cnt {k: 1, v: 0})"});
    defer h.deinit();
    defer holdApplies(&h, false);

    // Cancelled, then stopped, in the wait for the write's own apply.
    for ([_]Call.Stop{ .cancel, .shutdown }) |stop| {
        holdApplies(&h, true);
        const c = try Call.run(&h, add, stop);
        try testing.expectEqualStrings("40003", c.code);
        try testing.expect(c.took_ms < 3_000);
        holdApplies(&h, false);
        _ = try h.cl.settle();
    }
    try testing.expectEqual(@as(usize, 1), try h3348.rowsOf(h.ga(), h.s, "MATCH (n:Cnt) WHERE n.v = 2 RETURN n.v AS v"));

    // The later statement of a request, cancelled: the first one stays.
    holdApplies(&h, true);
    const two = try Call.run(&h, add ++ "; " ++ add, .cancel);
    try testing.expectEqualStrings("40003", two.code);
    holdApplies(&h, false);
    _ = try h.cl.settle();
    try testing.expectEqual(@as(usize, 1), try h3348.rowsOf(h.ga(), h.s, "MATCH (n:Cnt) WHERE n.v = 3 RETURN n.v AS v"));

    // Nobody cancels: a success with a note.
    holdApplies(&h, true);
    const late = try Call.run(&h, add, .no);
    try testing.expectEqualStrings("", late.code);
    try testing.expect(late.noted);

    // The store lacks that write: the next one is not evaluated on it.
    const cancelled = try Call.run(&h, add, .cancel);
    try testing.expectEqualStrings("57014", cancelled.code);
    const refused = try Call.run(&h, add, .no);
    try testing.expectEqualStrings("40001", refused.code);
    holdApplies(&h, false);
    _ = try h.cl.settle();
    try testing.expectEqual(@as(usize, 1), try h3348.rowsOf(h.ga(), h.s, "MATCH (n:Cnt) WHERE n.v = 4 RETURN n.v AS v"));

    // And all is well again.
    const after = try Call.run(&h, add, .no);
    try testing.expectEqualStrings("", after.code);
    try testing.expect(!after.noted);
    try testing.expectEqual(@as(usize, 1), try h3348.rowsOf(h.ga(), h.s, "MATCH (n:Cnt) WHERE n.v = 5 RETURN n.v AS v"));
}
