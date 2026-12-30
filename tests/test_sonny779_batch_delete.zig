// CANARY: REQ=REQ-SONNY-779-BATCH-DELETE; FEATURE="BatchDelete"; ASPECT=AtomicRetry; STATUS=TESTED; TEST=tests/test_sonny779_batch_delete.zig; OWNER=execution; UPDATED=2026-12-30
const std = @import("std");
const testing = std.testing;
const util = @import("proto_test_util.zig");
const wire = @import("counts_wire_fixture.zig");

const erase = "/*+BATCH*/ MATCH (a:Doc {ref: $one}) DELETE a; MATCH (b:Doc {ref: $two}) DELETE b";

fn ok(client: *wire.Client, a: std.mem.Allocator, q: []const u8, rows: usize) !void {
    var r = try client.exec(a, q);
    defer r.deinit(a);
    if (r.error_code) |code| {
        std.debug.print("refused {s} with {s}\n", .{ q, code });
        return error.UnexpectedRefusal;
    }
    try testing.expectEqual(rows, r.rows.len);
}

fn remove(client: *wire.Client, a: std.mem.Allocator, q: []const u8, one: []const u8, two: []const u8, want: ?u64) !void {
    const params = blk: {
        var p = util.emptyParams();
        errdefer {
            for (p.items) |*param| param.deinit(a);
            p.deinit(a);
        }
        try p.ensureTotalCapacity(a, 2);
        p.appendAssumeCapacity(try util.makeStringParam(a, "one", one));
        p.appendAssumeCapacity(try util.makeStringParam(a, "two", two));
        break :blk p;
    };
    var r = try client.execWith(a, q, params);
    defer r.deinit(a);
    if (want) |expected| {
        if (r.error_code) |code| {
            std.debug.print("delete refused with {s}\n", .{code});
            return error.DeleteFailed;
        }
        try testing.expectEqual(@as(usize, 0), r.rows.len);
        const counts = r.update_counts orelse return error.MissingCounts;
        try testing.expectEqual(expected, counts.nodes_deleted);
        try testing.expectEqual(@as(u64, 0), counts.relationships_deleted);
    } else {
        try testing.expect(r.error_code != null);
        try testing.expect(r.update_counts == null);
    }
}

fn matrix(t: wire.Transport) !void {
    const a = testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(path);
    const log = try std.fs.path.join(a, &.{ path, "test.log" });
    defer a.free(log);
    try beforeRestart(a, t, path, log);

    // The fixture stops the first live server with SIGKILL. Reopen the same
    // store and verify both the accepted batch and the rejected one.
    var server = try wire.Server.start(a, path, log);
    defer server.deinit(a);
    var client = try wire.Client.connect(a, &server, t);
    defer client.deinit();
    try remove(&client, a, erase, "morning", "night", 0);
    try ok(&client, a, "MATCH (n:Doc) RETURN n.ref", 2);
    try ok(&client, a, "CALL geode.fts.search('doc_body', 'tulip')", 0);
    try ok(&client, a, "CALL geode.fts.search('doc_body', 'orchid')", 1);
    try ok(&client, a, "CALL geode.fts.search('doc_body', 'lilac')", 1);
    try ok(&client, a, "UNWIND knn('embedding', vectorf32([0.0, 0.0, 0.0]), 20, 'l2') AS hit RETURN hit", 1);
}

fn beforeRestart(a: std.mem.Allocator, t: wire.Transport, path: []const u8, log: []const u8) !void {
    var server = try wire.Server.start(a, path, log);
    defer server.deinit(a);
    var client = try wire.Client.connect(a, &server, t);
    defer client.deinit();

    try ok(&client, a, "CREATE INDEX doc_body FOR (n:Doc) ON (n.body) USING fulltext", 0);
    try ok(&client, a, "CREATE (:Doc {ref: 'morning', body: 'tulip'}), (:Doc {ref: 'night', body: 'rose'}), (:Doc {ref: 'third', body: 'iris'}), (:Other {ref: 'morning'})", 0);
    try ok(&client, a, "CALL geode.fts.search('doc_body', 'tulip')", 1);
    try remove(&client, a, erase, "morning", "night", 2);
    try remove(&client, a, erase, "morning", "night", 0);
    try ok(&client, a, "CALL geode.fts.search('doc_body', 'tulip')", 0);
    try ok(&client, a, "CALL geode.fts.search('doc_body', 'rose')", 0);
    try ok(&client, a, "CALL geode.fts.search('doc_body', 'iris')", 1);
    try ok(&client, a, "MATCH (n:Other) RETURN n.ref", 1);
    try remove(&client, a, erase, "third", "third", 1);
    try ok(&client, a, "MATCH (n:Doc) RETURN n.ref", 0);

    // Preflight parameters, including those referenced by a later operation.
    try ok(&client, a, "CREATE (:Doc {ref: 'alpha', body: 'pear'}), (:Doc {ref: 'beta', body: 'cherry'})", 0);
    try remove(&client, a, "/*+BATCH*/ MATCH (n:Doc {ref: $one}) DELETE n; MATCH (n:Doc {ref: $absent}) DELETE n", "alpha", "beta", null);
    try ok(&client, a, "MATCH (n:Doc) RETURN n.ref", 2);

    // Explicit transaction control belongs to the normal program executor.
    try remove(&client, a, "/*+BATCH*/ START TRANSACTION; MATCH (n:Doc {ref: $one}) DELETE n; MATCH (n:Doc {ref: $two}) DELETE n; ROLLBACK", "alpha", "beta", 0);
    try ok(&client, a, "MATCH (n:Doc) RETURN n.ref", 2);
    try remove(&client, a, erase, "alpha", "beta", 2);

    // Verify live vector coverage including keys that match multiple nodes.
    const all = "UNWIND knn('embedding', vectorf32([0.0, 0.0, 0.0]), 20, 'l2') AS hit RETURN hit";
    try ok(&client, a, "CREATE (:Vec {k: 1, embedding: vectorf32([1.0, 2.0, 3.0])})", 0);
    try ok(&client, a, "CREATE (:Vec {k: 1, embedding: vectorf32([1.0, 1.0, 2.0])})", 0);
    try ok(&client, a, "CREATE (:Vec {k: 2, embedding: vectorf32([2.0, 2.0, 2.0])})", 0);
    try ok(&client, a, "CREATE INDEX vec_embedding ON Vec (embedding) USING vector WITH (metric = 'l2')", 0);
    try ok(&client, a, all, 3);
    try ok(&client, a, "/*+BATCH*/ MATCH (v:Vec {k: 1}) DELETE v; MATCH (v:Vec {k: 9}) DELETE v", 0);
    try ok(&client, a, all, 1);
    try ok(&client, a, "MATCH (v:Vec {k: 2}) RETURN v.k", 1);

    // A different statement shape retains every original predicate.
    const filtered = "/*+BATCH*/ MATCH (n:Doc {ref: $one}) DELETE n; MATCH (n:Doc {ref: $two}) WHERE n.body = 'other' DELETE n";
    try ok(&client, a, "CREATE (:Doc {ref: 'keep', body: 'orchid'})", 0);
    try remove(&client, a, filtered, "absent", "keep", 0);
    try ok(&client, a, "CALL geode.fts.search('doc_body', 'orchid')", 1);

    // The second target is ineligible. The first and its postings must survive.
    try ok(&client, a, "CREATE (:Doc {ref: 'linked', body: 'lilac'})-[:POINTS]->(:Other {ref: 'pinned'})", 0);
    try remove(&client, a, erase, "keep", "linked", null);
    try ok(&client, a, "MATCH (n:Doc) RETURN n.ref", 2);
    try ok(&client, a, "CALL geode.fts.search('doc_body', 'orchid')", 1);
    try ok(&client, a, "CALL geode.fts.search('doc_body', 'lilac')", 1);
}

test "SONNY-779 QUIC parameterized DELETE is atomic, retryable and maintains search" {
    try matrix(.quic);
}

test "SONNY-779 gRPC parameterized DELETE is atomic, retryable and maintains search" {
    if (!util.grpc_plaintext_served) return error.SkipZigTest;
    try matrix(.grpc);
}
