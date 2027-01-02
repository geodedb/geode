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
const schema = @import("schema");
const fx = @import("sonny738_r12_grpc_fixture.zig");

const graph_store = geode.graph_store;
const gsa = geode.graph_storage_adapter;
const statement_undo = geode.statement_undo;
const grpc = @import("grpc_impl").impl;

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

/// The code a COMMIT message is refused with.
fn commitCode(ga: std.mem.Allocator, s: []const u8) ![]const u8 {
    const req = try fx.encodeProto(ga, schema.CommitRequest{ .session_id = s });
    const resp = try fx.decodeProto(schema.CommitResponse, ga, try grpc.handleCommit(req, ga));
    try testing.expect(!resp.success);
    return (resp.@"error" orelse return error.CommitErrorMissing).code;
}

// CANARY: REQ=REQ-AUDIT-COMMIT-OUTCOME; FEATURE="TransactionManagement"; ASPECT=FailedCommitAnswer; STATUS=TESTED; TEST=tests/test_sonny3031_session_commit_failure.zig; OWNER=storage; UPDATED=2026-12-24
// 40000 tells a client that nothing of its transaction is stored. A COMMIT
// answered it also when the rollback that followed could not undo a change:
// the COMMIT message only logged that, and the COMMIT statement answered
// before the rollback ran.
test "audit: a COMMIT that fails answers 40000 when all of the transaction was undone, and 40003 when not" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    defer statement_undo.test_fail_commit_record.store(false, .release);
    defer statement_undo.test_fail_undo_entries.store(0, .release);
    const ga = f.ga();
    const s = try f.session("outcome");
    const entry = f.sessions.getEntry(s) orelse return error.SessionMissing;

    // A graph each: one whose undo failed may refuse access afterwards.
    const Case = struct { graph: []const u8, message: bool, undo_fails: bool };
    for ([_]Case{
        .{ .graph = "o1", .message = true, .undo_fails = false },
        .{ .graph = "o2", .message = true, .undo_fails = true },
        .{ .graph = "o3", .message = false, .undo_fails = false },
        .{ .graph = "o4", .message = false, .undo_fails = true },
    }) |c| {
        errdefer std.debug.print("graph {s}\n", .{c.graph});
        const want = if (c.undo_fails) "40003" else "40000";
        try f.st.createGraph(c.graph);
        var qb: [32]u8 = undefined;
        try fx.expectRuns(ga, s, try std.fmt.bufPrint(&qb, "USE GRAPH {s}", .{c.graph}));
        try fx.begin(ga, s);
        try fx.expectRuns(ga, s, "CREATE (:X)"); // one undo entry
        statement_undo.test_fail_commit_record.store(true, .release);
        if (c.undo_fails) statement_undo.test_fail_undo_entries.store(1, .release);
        const code = if (c.message) try commitCode(ga, s) else (try fx.expectRefused(ga, s, "COMMIT", want)).code;
        try testing.expectEqualStrings(want, code);
        try testing.expectEqual(@as(u32, 0), statement_undo.test_fail_undo_entries.load(.acquire));
        try testing.expect(!entry.state.in_txn);
        try testing.expect(!entry.state.txn_aborted);
        try testing.expectEqual(@as(usize, if (c.undo_fails) 1 else 0), fx.countLabel(f.st, c.graph, "X"));
    }
}

test "audit: a program that fails before its COMMIT, and cannot be undone whole, leaves the session refusing until ROLLBACK says 40003" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    defer statement_undo.test_fail_undo_entries.store(0, .release);
    const ga = f.ga();
    const s = try f.session("program");
    try fx.expectRuns(ga, s, "USE GRAPH g1");

    // Undone whole: the session goes on.
    _ = try fx.expectRefused(ga, s, "START TRANSACTION; CREATE (:P); RETURN 1 / 0 AS x; COMMIT", "22012");
    try fx.expectRuns(ga, s, "RETURN 1 AS x");

    statement_undo.test_fail_undo_entries.store(1, .release);
    _ = try fx.expectRefused(ga, s, "START TRANSACTION; CREATE (:P); RETURN 1 / 0 AS x; COMMIT", "22012");
    try testing.expectEqual(@as(u32, 0), statement_undo.test_fail_undo_entries.load(.acquire));
    _ = try fx.expectRefused(ga, s, "RETURN 1 AS x", "25P02");
    _ = try fx.expectRefused(ga, s, "ROLLBACK", "40003");
    try fx.expectRuns(ga, s, "RETURN 1 AS x");
}
