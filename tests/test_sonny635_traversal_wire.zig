// The real QUIC server executes the same parameterized procedures as the Go
// client. Each server owns a disposable graph and test identities.
// CANARY: REQ=REQ-SONNY-635; FEATURE="Bounded traversal"; ASPECT=Wire; STATUS=TESTED; TEST=tests/test_sonny635_traversal_wire.zig; OWNER=graph; UPDATED=2026-12-30

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const util = @import("proto_test_util.zig");
const schema = @import("schema");
const a = testing.allocator;

fn succeed(result: util.ExecResult) !void {
    if (result.error_code) |code| {
        if (!std.mem.eql(u8, code, "00000")) {
            std.debug.print("Unexpected traversal response {s}: {s}\n", .{ code, result.error_message orelse "" });
            return error.UnexpectedQueryFailure;
        }
    }
}

fn arguments(src: i64, dst: ?i64) !std.ArrayList(schema.Param) {
    var params = util.emptyParams();
    errdefer {
        for (params.items) |*param| param.deinit(a);
        params.deinit(a);
    }
    try params.ensureTotalCapacity(a, 5);
    params.appendAssumeCapacity(try util.makeIntParam(a, "src", src));
    if (dst) |id| params.appendAssumeCapacity(try util.makeIntParam(a, "dst", id));
    params.appendAssumeCapacity(try util.makeIntParam(a, "atTick", 12));
    params.appendAssumeCapacity(try util.makeStringParam(a, "kind", "CALLS"));
    return params;
}

const filters = "direction: 'outgoing', relationshipTypes: ['IMPORTS', $kind], maxDepth: 2, edgeVersion: 3, validAt: $atTick, provenance: 'edges'";
const weighted = "CALL algo.dijkstra.stream($src, $dst, {" ++ filters ++ ", relationshipWeightProperty: 'units', maxNodes: 3, maxNeighbors: 1, maxTimeMs: 5000, maxCost: ";

test "SONNY635 typed traversal and limits over QUIC" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var server = try util.spawnServerRandom(a, util.TestEnv.standard());
    defer server.deinit();
    var client = try util.QuicProtoClient.connect(a, server.getAddr());
    defer client.deinit();
    var hello = try client.hello(a, util.defaultUsername(), util.defaultPassword());
    defer hello.deinit(a);

    var seed = try client.executeAndCollect(a, "INSERT (x:Route635 {pos: 1}), (y:Route635 {pos: 2}), (z:Route635 {pos: 3}), " ++
        "(x)-[:IMPORTS {version: 3, valid_from: 10, valid_to: 20, units: 2}]->(y), " ++
        "(y)-[:CALLS {version: 3, valid_from: 12, valid_to: 20, units: 3}]->(z), " ++
        "(x)-[:IGNORED {version: 3, valid_from: 10, valid_to: 20, units: 0}]->(z), " ++
        "(x)-[:CALLS {version: 2, valid_from: 10, valid_to: 20, units: 0}]->(z), " ++
        "(x)-[:CALLS {version: 3, valid_from: 10, valid_to: 12, units: 0}]->(z)", util.emptyParams(), 100);
    defer seed.deinit(a);
    try succeed(seed);

    var ids = try client.executeAndCollect(a, "MATCH (n:Route635) RETURN n ORDER BY n.pos", util.emptyParams(), 100);
    defer ids.deinit(a);
    try succeed(ids);
    try testing.expectEqual(@as(usize, 3), ids.rows.len);
    try testing.expect(ids.rows[0][0] == .node and ids.rows[2][0] == .node);
    const src: i64 = @intCast(ids.rows[0][0].node.id);
    const dst: i64 = @intCast(ids.rows[2][0].node.id);

    inline for (.{ "bfs", "dfs" }) |algorithm| {
        var paths = try client.executeAndCollect(a, "CALL algo." ++ algorithm ++ ".stream($src, {" ++ filters ++ ", maxNodes: 3, maxNeighbors: 1, cyclePolicy: 'simple'})", try arguments(src, null), 2);
        defer paths.deinit(a);
        try succeed(paths);
        try testing.expectEqual(@as(usize, 3), paths.rows.len);
        try testing.expectEqual(@as(usize, 2), paths.columns.len);
        try testing.expectEqualStrings("edges", paths.columns[1]);
    }
    var outside = try client.executeAndCollect(a, weighted ++ "4})", try arguments(src, dst), 100);
    defer outside.deinit(a);
    try succeed(outside);
    try testing.expectEqual(@as(usize, 0), outside.rows.len);

    // Expiry and a node limit must return no partial rows. A separate read
    // on the same connection then gets a fresh budget and complete answer.
    inline for (.{ "maxTimeMs: 0", "maxNodes: 1" }) |limit| {
        var limited = try client.executeAndCollect(a, "CALL algo.bfs.stream($src, {" ++ filters ++ ", " ++ limit ++ "})", try arguments(src, null), 100);
        defer limited.deinit(a);
        try testing.expect(limited.error_code != null);
        try testing.expect(!std.mem.eql(u8, "00000", limited.error_code.?));
        try testing.expectEqual(@as(usize, 0), limited.rows.len);
    }
    var path = try client.executeAndCollect(a, weighted ++ "5})", try arguments(src, dst), 100);
    defer path.deinit(a);
    try succeed(path);
    try testing.expectEqual(@as(usize, 1), path.rows.len);
    try testing.expectEqual(@as(usize, 3), path.columns.len);
    try testing.expectEqualStrings("path", path.columns[0]);
    try testing.expectEqualStrings("cost", path.columns[1]);
    try testing.expectEqualStrings("edges", path.columns[2]);
}
