// SONNY-3031 regression: a failed commit of a session engine transaction
// fails the request and the transaction.
//
// SONNY-2823 commits a session's engine transaction when the program that
// opened it ends (and at the COMMIT statement or RPC). A commit that failed
// (a failed WAL append or fsync) was only logged: the request and the
// transaction's later COMMIT reported success for changes that were never
// committed to storage, and the engine transaction stayed in its shard's
// `active_txns` forever.
//
// Now the failed transaction is aborted (the engine forgets it), the request
// fails (40000), and the Geode transaction is rolled back, so its COMMIT
// reports the failure. The engine's failure is injected
// (`graph_storage_adapter.session_commit_fault_injections`).
//
// SONNY-6529: graph-storage 0.4.16's abort undoes the failed transaction's
// writes, which the server's in-memory copy of the graph still holds, so
// the graph is then quarantined (58000 CommitFailed) until a restart reopens
// it at its committed state; the rollback's compensating writes are still
// taken, so the transaction's earlier requests are undone.
//
// CANARY: REQ=REQ-SONNY-3031-SESSION-COMMIT-FAILURE; FEATURE="TransactionManagement"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_sonny3031_session_commit_failure.zig; OWNER=storage; UPDATED=2026-09-27

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const fx = @import("sonny738_r12_grpc_fixture.zig");
const schema = @import("schema");
const grpc = @import("grpc_impl").impl;

const graph_store = geode.graph_store;
const gsa = geode.graph_storage_adapter;

fn engineAborted(graph: []const u8) u64 {
    const ad = graph_store.getGlobalAdapter() orelse return 0;
    const mg = ad.engines.get(graph) orelse return 0;
    var n: u64 = 0;
    for (mg.engine.shards) |eng| n += eng.metrics.txn_aborted;
    return n;
}

test "SONNY-3031: over gRPC a session engine commit that fails at the end of a program fails the request (40000), aborts the engine transaction and rolls the transaction back; its COMMIT fails" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    defer gsa.session_commit_fault_injections.store(0, .monotonic);
    const ga = f.ga();
    const s = try f.session("fail");
    const entry = f.sessions.getEntry(s) orelse return error.SessionMissing;

    try fx.expectRuns(ga, s, "USE GRAPH g1");
    try fx.begin(ga, s);
    try fx.expectRuns(ga, s, "CREATE (:Kept {v: 0})");
    const aborted_before = engineAborted("g1");

    gsa.session_commit_fault_injections.store(1, .monotonic);
    _ = try fx.expectRefused(ga, s, "CREATE (:Lost {v: 1})", "40000");
    try testing.expectEqual(@as(u32, 0), gsa.session_commit_fault_injections.load(.monotonic));

    // The engine forgot the transaction (it aborted it, which graph-storage
    // 0.4.16 undoes); the Geode transaction is over, and the rollback undid
    // the earlier request's change.
    try testing.expectEqual(@as(usize, 0), fx.engineActive("g1"));
    try testing.expect(engineAborted("g1") > aborted_before);
    try testing.expect(!entry.state.in_txn);
    try testing.expectEqual(@as(usize, 0), fx.countLabel(f.st, "g1", "Kept"));
    try testing.expect(!try fx.commit(ga, s));

    // SONNY-6529: the server's in-memory copy of g1 still holds the failed
    // request's writes, which the engine no longer has, so g1 refuses reads
    // and writes (58000 CommitFailed) until a restart reopens it; the
    // session goes on on another graph.
    try expectQuarantined(ga, s, "g1");
    try fx.expectRuns(ga, s, "USE GRAPH g2");
    try fx.begin(ga, s);
    try fx.expectRuns(ga, s, "CREATE (:After {v: 2})");
    try testing.expect(try fx.commit(ga, s));
    try testing.expectEqual(@as(usize, 1), fx.countLabel(f.st, "g2", "After"));
}

/// SONNY-6529: `graph` refuses a read and a write with 58000 CommitFailed.
fn expectQuarantined(ga: std.mem.Allocator, s: []const u8, graph: []const u8) !void {
    var qb: [96]u8 = undefined;
    for ([_][]const u8{ "MATCH (n) RETURN count(n) AS c", "CREATE (:Refused {v: 9})" }) |q| {
        const e = try fx.expectRefused(ga, s, try std.fmt.bufPrint(&qb, "USE GRAPH {s}; {s}", .{ graph, q }), "58000");
        try testing.expect(std.mem.startsWith(u8, e.message, "CommitFailed"));
    }
}

test "SONNY-3031: over gRPC a COMMIT statement whose engine commit fails fails (40000) and rolls the transaction back" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    defer gsa.session_commit_fault_injections.store(0, .monotonic);
    const ga = f.ga();
    const s = try f.session("failcommit");
    const entry = f.sessions.getEntry(s) orelse return error.SessionMissing;

    try fx.expectRuns(ga, s, "USE GRAPH g1");
    try fx.begin(ga, s);
    try fx.expectRuns(ga, s, "CREATE (:X {v: 1})");
    gsa.session_commit_fault_injections.store(1, .monotonic);
    _ = try fx.expectRefused(ga, s, "CREATE (:Y {v: 2}); COMMIT", "40000");
    try testing.expectEqual(@as(usize, 0), fx.engineActive("g1"));
    try testing.expect(!entry.state.in_txn);
    try testing.expectEqual(@as(usize, 0), fx.countLabel(f.st, "g1", "X"));
    // SONNY-6529: quarantined (see the test above).
    try expectQuarantined(ga, s, "g1");

    // In one program: START TRANSACTION; CREATE; COMMIT (on g2).
    try fx.expectRuns(ga, s, "USE GRAPH g2");
    gsa.session_commit_fault_injections.store(1, .monotonic);
    _ = try fx.expectRefused(ga, s, "START TRANSACTION; CREATE (:Z {v: 3}); COMMIT", "40000");
    try testing.expectEqual(@as(usize, 0), fx.engineActive("g2"));
    try testing.expect(!entry.state.in_txn);
    try expectQuarantined(ga, s, "g2");
}

/// Whether an error answer says that a change of its request is stored.
fn saysStored(message: []const u8) bool {
    return std.mem.endsWith(u8, message, "A change of this request is stored: do not repeat it");
}

// CANARY: REQ=REQ-AUDIT-STORED-NOTE-EVERY-PATH; FEATURE="WireProtocol"; ASPECT=CommitFailureAndProfile; STATUS=TESTED; TEST=tests/test_sonny3031_session_commit_failure.zig; OWNER=transport; UPDATED=2026-12-24
test "audit: a failed session commit says what the program's earlier statements stored" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    defer gsa.session_commit_fault_injections.store(0, .monotonic);
    const ga = f.ga();
    const s = try f.session("stored");

    try fx.expectRuns(ga, s, "USE GRAPH g1");
    gsa.session_commit_fault_injections.store(1, .monotonic);
    const stored = try fx.expectRefused(ga, s, "CREATE (:Stored); START TRANSACTION; CREATE (:Lost)", "40000");
    try testing.expectEqual(@as(usize, 1), fx.countLabel(f.st, "g1", "Stored"));
    // The program began the transaction and did not end it.
    try testing.expect(try fx.rollback(ga, s));
    try expectQuarantined(ga, s, "g1"); // as above: its memory still holds `Lost`
    std.debug.print("after a stored statement: {s}\n", .{stored.message});

    try fx.expectRuns(ga, s, "USE GRAPH g2");
    gsa.session_commit_fault_injections.store(1, .monotonic);
    const nothing = try fx.expectRefused(ga, s, "START TRANSACTION; CREATE (:Lost)", "40000");
    try testing.expect(saysStored(stored.message));
    try testing.expect(!saysStored(nothing.message));
}

test "audit: a PROFILE that fails after its statement says whether the change is stored" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    defer gsa.session_commit_fault_injections.store(0, .monotonic);
    const ga = f.ga();
    const s = try f.session("profile");
    try fx.expectRuns(ga, s, "USE GRAPH g1");
    const profile = "PROFILE CREATE (p:P {v: 1}) RETURN p.v";
    try fx.expectRuns(ga, s, profile);

    // Memory ends at each of the request's last allocations in turn.
    const req = try fx.encodeProto(ga, schema.ExecuteRequest{ .session_id = s, .query = profile, .params = .empty });
    var counting = std.testing.FailingAllocator.init(ga, .{});
    _ = try grpc.handleExecute(req, counting.allocator(), null);
    const total = counting.alloc_index;
    var told: usize = 0;
    var wrong: usize = 0;
    for (0..@min(total, 120)) |back| {
        const before = fx.countLabel(f.st, "g1", "P");
        var failing = std.testing.FailingAllocator.init(ga, .{ .fail_index = total - 1 - back });
        // No memory for an answer: nothing is told here.
        const bytes = grpc.handleExecute(req, failing.allocator(), null) catch continue;
        const answer = try fx.decodeProto(schema.ExecutionResponse, ga, bytes);
        const e = switch (answer.payload orelse return error.MissingPayload) {
            .@"error" => |e| e,
            else => continue,
        };
        const stored = fx.countLabel(f.st, "g1", "P") > before;
        told += @intFromBool(stored);
        if (saysStored(e.message) != stored) {
            wrong += 1;
            std.debug.print("allocation {d} of {d}: stored {}, {s} {s}\n", .{ total - 1 - back, total, stored, e.code, e.message });
        }
    }
    std.debug.print("PROFILE: {d} error answers after a stored change\n", .{told});
    try testing.expectEqual(@as(usize, 0), wrong);

    // In a transaction nothing is stored yet.
    try fx.begin(ga, s);
    gsa.session_commit_fault_injections.store(1, .monotonic);
    const open = try fx.expectRefused(ga, s, "PROFILE CREATE (:Lost)", "40000");
    try testing.expect(!saysStored(open.message));
}
