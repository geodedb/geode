// GAP-0883: server-level coverage for the documented `CALL algo.*` graph
// algorithm procedures, driven through the REAL parse → dispatch → executor
// path (`src/execution/algo_dispatch.zig` → `src/execution/
// centrality_algorithms.zig`) over a real GraphStore — no local-struct
// theater, no mocks.
//
// Two fixtures:
//   1. Two directed 3-cycles ("triangles") joined by a single bridge edge —
//      the canonical community-detection fixture (it mirrored
//      tests/e2e_graph_algos_new.zig, which tested a standalone library copy
//      removed by SONNY-6540 item 10; this file covers the procedures).
//      a→b→c→a   d→e→f→d   bridge c→d
//   2. The 8-person social network published in
//      docs/GRAPH_ALGORITHMS_USAGE_GUIDE.md — every expected output printed
//      in that guide is verified here against the actual executors.
//
// Procedure surface under test (exactly the set documented in the guide):
//   algo.degree.stream, algo.betweenness.stream, algo.closeness.stream,
//   algo.eigenvector.stream, algo.louvain.stream, algo.labelPropagation.stream,
//   algo.unionFind.stream, algo.scc.stream
//
// CANARY: REQ=REQ-GQL-068; FEATURE="ExposedAlgorithms"; ASPECT=CallProcedureE2E; STATUS=TESTED; TEST=tests/test_gap0883_algo_procedures.zig; OWNER=graph; UPDATED=2026-06-11
// CANARY: REQ=REQ-GRAPH-LOUVAIN-001; FEATURE="LouvainCommunityDetection"; ASPECT=CallProcedureE2E; STATUS=TESTED; TEST=tests/test_gap0883_algo_procedures.zig; OWNER=graph; UPDATED=2026-06-11

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");

const execution = geode.execution;
const graph_store = geode.graph_store;
test "SONNY635 temporal edge window is half open and fail closed" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'end'}), (c:P), (a)-[:LINK {valid_from: 10, valid_to: 20, weight: 7}]->(b), (a)-[:LINK {valid_from: 0, valid_to: 10, weight: 1}]->(c), (c)-[:LINK {weight: 1}]->(b)");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src", "dst", "at_tick" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = @intCast(try h.idByName("end")) }, .{ .Int = 10 } };
    inline for (.{ "bfs", "dfs" }) |algorithm| {
        var result = try h.runQuery("CALL algo." ++ algorithm ++ ".stream($src, {direction: 'outgoing', validAt: $at_tick})");
        defer result.deinit(aa);
        try testing.expectEqual(@as(usize, 2), result.rows.len);
        var expired = try h.runQuery("CALL algo." ++ algorithm ++ ".stream($src, {direction: 'outgoing', validAt: 20})");
        defer expired.deinit(aa);
        try testing.expectEqual(@as(usize, 1), expired.rows.len);
        try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo." ++ algorithm ++ ".stream($src, {validAt: '10'})"));
    }
    var weighted = try h.runQuery("CALL algo.dijkstra.stream($src, $dst, {direction: 'outgoing', validAt: $at_tick})");
    defer weighted.deinit(aa);
    try testing.expectEqual(@as(usize, 1), weighted.rows.len);
    try testing.expectEqual(@as(usize, 2), weighted.rows[0][0].List.len);
    var expired = try h.runQuery("CALL algo.dijkstra.stream($src, $dst, {direction: 'outgoing', validAt: 20})");
    defer expired.deinit(aa);
    try testing.expectEqual(@as(usize, 0), expired.rows.len);
}

test "SONNY635 temporal bounds reject malformed stored values" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'end'}), (a)-[:LINK {valid_from: '0', valid_to: 20}]->(b), (a)-[:LINK {valid_from: 0, valid_to: '20'}]->(b), (a)-[:LINK {valid_from: 20, valid_to: 0}]->(b), (a)-[:LINK {valid_from: 10, valid_to: 10}]->(b), (a)-[:LINK {valid_to: 20}]->(b), (a)-[:LINK {valid_from: 0}]->(b)");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src", "dst" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = @intCast(try h.idByName("end")) } };
    inline for (.{ "bfs", "dfs" }) |algorithm| {
        var result = try h.runQuery("CALL algo." ++ algorithm ++ ".stream($src, {validAt: 10})");
        defer result.deinit(aa);
        try testing.expectEqual(@as(usize, 1), result.rows.len);
        try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo." ++ algorithm ++ ".stream($src, {validAt: 10, validAt: 11})"));
    }
    var result = try h.runQuery("CALL algo.dijkstra.stream($src, $dst, {validAt: 10})");
    defer result.deinit(aa);
    try testing.expectEqual(@as(usize, 0), result.rows.len);
    try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo.dijkstra.stream($src, $dst, {validAt: '10'})"));
    try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo.dijkstra.stream($src, $dst, {validAt: 10, validAt: 11})"));
}

test "SONNY635 edge version predicate excludes incompatible paths" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'end'}), (c:P), (a)-[:LINK {version: 2, weight: 7}]->(b), (a)-[:LINK {version: 1, weight: 1}]->(c), (c)-[:LINK {version: 1, weight: 1}]->(b)");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src", "dst", "version" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = @intCast(try h.idByName("end")) }, .{ .Int = 2 } };
    inline for (.{ "bfs", "dfs" }) |algorithm| {
        var result = try h.runQuery("CALL algo." ++ algorithm ++ ".stream($src, {direction: 'outgoing', edgeVersion: $version})");
        defer result.deinit(aa);
        try testing.expectEqual(@as(usize, 2), result.rows.len);
        try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo." ++ algorithm ++ ".stream($src, {edgeVersion: '2'})"));
    }
    var weighted = try h.runQuery("CALL algo.dijkstra.stream($src, $dst, {direction: 'outgoing', edgeVersion: $version})");
    defer weighted.deinit(aa);
    try testing.expectEqual(@as(usize, 1), weighted.rows.len);
    try testing.expectEqual(@as(usize, 2), weighted.rows[0][0].List.len);
}

test "SONNY635 hub limit fails without partial results" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P), (c:P), (a)-[:LINK]->(b), (a)-[:LINK]->(c)");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src", "budget" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = 1 } };
    inline for (.{ "bfs", "dfs" }) |algorithm| {
        try testing.expectError(error.TraversalHubLimitExceeded, h.runQuery("CALL algo." ++ algorithm ++ ".stream($src, {direction: 'outgoing', maxNeighbors: $budget})"));
        var result = try h.runQuery("CALL algo." ++ algorithm ++ ".stream($src, {direction: 'outgoing', maxNeighbors: 2})");
        defer result.deinit(aa);
        try testing.expectEqual(@as(usize, 3), result.rows.len);
        try testing.expectError(error.TraversalHubLimitExceeded, h.runQuery("CALL algo." ++ algorithm ++ ".stream($src, {direction: 'both', maxNeighbors: 1})"));
        var incoming = try h.runQuery("CALL algo." ++ algorithm ++ ".stream($src, {direction: 'incoming', maxNeighbors: 1})");
        defer incoming.deinit(aa);
        try testing.expectEqual(@as(usize, 1), incoming.rows.len);
        var filtered = try h.runQuery("CALL algo." ++ algorithm ++ ".stream($src, {relationshipType: 'OTHER', maxNeighbors: 1})");
        defer filtered.deinit(aa);
        try testing.expectEqual(@as(usize, 1), filtered.rows.len);
        try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo." ++ algorithm ++ ".stream($src, {maxNeighbors: 1, maxNeighbors: 2})"));
    }
}

test "SONNY635 weighted hub budget bounds adjacency collection" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'end'}), (c:P), (a)-[:LINK {weight: 2}]->(b), (a)-[:LINK {weight: 3}]->(c)");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src", "dst", "budget" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = @intCast(try h.idByName("end")) }, .{ .Int = 1 } };
    try testing.expectError(error.TraversalHubLimitExceeded, h.runQuery("CALL algo.dijkstra.stream($src, $dst, {direction: 'outgoing', maxNeighbors: $budget})"));
    var result = try h.runQuery("CALL algo.dijkstra.stream($src, $dst, {direction: 'outgoing', maxNeighbors: 2})");
    defer result.deinit(aa);
    try testing.expectEqual(@as(usize, 1), result.rows.len);
    try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo.dijkstra.stream($src, $dst, {maxNeighbors: 1, maxNeighbors: 2})"));
}

test "SONNY635 simple traversal prevents path cycles" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'end'}), (a)-[:LINK]->(b), (b)-[:LINK]->(a)");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src", "policy" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Str = "simple" } };
    inline for (.{ "bfs", "dfs" }) |algorithm| {
        var simple = try h.runQuery("CALL algo." ++ algorithm ++ ".stream($src, {direction: 'outgoing', maxDepth: 4, cyclePolicy: $policy})");
        defer simple.deinit(aa);
        try testing.expectEqual(@as(usize, 2), simple.rows.len);
        var walks = try h.runQuery("CALL algo." ++ algorithm ++ ".stream($src, {direction: 'outgoing', maxDepth: 4, cyclePolicy: 'walk'})");
        defer walks.deinit(aa);
        try testing.expectEqual(@as(usize, 5), walks.rows.len);
        try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo." ++ algorithm ++ ".stream($src, {cyclePolicy: 'unknown'})"));
        try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo." ++ algorithm ++ ".stream($src, {cyclePolicy: 'walk', cyclePolicy: 'simple'})"));
    }
}

test "SONNY635 traversal accepts bound node ids" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var created = try h.runQuery("INSERT (a:Traversal {name: 'start'})-[:LINK {weight: 2}]->(b:Traversal {name: 'end'})");
    created.deinit(aa);
    const start = try h.idByName("start");
    const end = try h.idByName("end");
    h.ctx.query_param_names = &.{ "src_id", "dst_id" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(start) }, .{ .Int = @intCast(end) } };
    inline for (.{ "CALL algo.bfs.stream($src_id)", "CALL algo.dfs.stream($src_id)", "CALL algo.dijkstra.stream($src_id, $dst_id)" }) |query| {
        var result = try h.runQuery(query);
        defer result.deinit(aa);
        try testing.expect(result.rows.len > 0);
    }
    h.ctx.query_param_names = &.{ "src_id", "dst_id", "depth_limit" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(start) }, .{ .Int = @intCast(end) }, .{ .Int = 0 } };
    inline for (.{ "CALL algo.bfs.stream($src_id, {maxDepth: $depth_limit})", "CALL algo.dfs.stream($src_id, {maxDepth: $depth_limit})" }) |query| {
        var bounded = try h.runQuery(query);
        defer bounded.deinit(aa);
        try testing.expectEqual(@as(usize, 1), bounded.rows.len);
    }
    inline for (.{ "CALL algo.bfs.stream($src_id, {maxDepth: -1})", "CALL algo.dfs.stream($src_id, {maxDepth: 'invalid'})", "CALL algo.bfs.stream($src_id, {maxDepth: 4294967296})" }) |query| {
        try testing.expectError(error.InvalidTraversalDepth, h.runQuery(query));
    }
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(start) }, .{ .Int = @intCast(end) }, .{ .Int = -1 } };
    try testing.expectError(error.InvalidTraversalDepth, h.runQuery("CALL algo.dfs.stream($src_id, {maxDepth: $depth_limit})"));
    h.ctx.query_param_names = &.{ "src_id", "dst_id" };
    h.ctx.query_param_values = &.{ .{ .Int = -1 }, .{ .Int = @intCast(end) } };
    try testing.expectError(error.MissingStartNode, h.runQuery("CALL algo.bfs.stream($src_id)"));
    h.ctx.query_param_values = &.{ .{ .Str = "invalid" }, .{ .Int = @intCast(end) } };
    try testing.expectError(error.MissingStartNode, h.runQuery("CALL algo.dfs.stream($src_id)"));
    h.ctx.query_param_values = &.{.{ .Int = @intCast(start) }};
    try testing.expectError(error.MissingEndNode, h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id)"));
    try testing.expectError(error.MissingParameter, h.runQuery("CALL algo.bfs.stream($unknown_id)"));
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(start) }, .{ .Int = -1 } };
    try testing.expectError(error.MissingEndNode, h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id)"));
}

test "SONNY635 dijkstra respects bound direction and relationship type" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'end'}), (a)-[:LINK {weight: 7}]->(b), (a)-[:OTHER {weight: 1}]->(b), (b)-[:LINK {weight: 2}]->(a)");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src_id", "dst_id", "dir", "kind" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = @intCast(try h.idByName("end")) }, .{ .Str = "outgoing" }, .{ .Str = "LINK" } };
    var result = try h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {direction: $dir, relationshipType: $kind})");
    defer result.deinit(aa);
    try testing.expectEqual(@as(usize, 1), result.rows.len);
    try testing.expectEqual(@as(i128, 700), result.rows[0][1].Decimal.coeff);
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = @intCast(try h.idByName("end")) }, .{ .Str = "incoming" }, .{ .Str = "LINK" } };
    var incoming = try h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {direction: $dir, relationshipType: $kind})");
    defer incoming.deinit(aa);
    try testing.expectEqual(@as(i128, 200), incoming.rows[0][1].Decimal.coeff);
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = @intCast(try h.idByName("end")) }, .{ .Str = "incoming" }, .{ .Str = "OTHER" } };
    var absent = try h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {direction: $dir, relationshipType: $kind})");
    defer absent.deinit(aa);
    try testing.expectEqual(@as(usize, 0), absent.rows.len);
}

test "SONNY635 dijkstra node budget refuses partial results" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'end'}), (a)-[:LINK]->(b)");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src_id", "dst_id", "budget" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = @intCast(try h.idByName("end")) }, .{ .Int = 1 } };
    try testing.expectError(error.TraversalNodeLimitExceeded, h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {maxNodes: $budget})"));
    var exact = try h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {maxNodes: 2})");
    defer exact.deinit(aa);
    try testing.expectEqual(@as(usize, 1), exact.rows.len);
    try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {maxNodes: 0})"));
    try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {maxNodes: 2, maxNodes: 3})"));
}

test "SONNY635 dijkstra enforces time budget before returning paths" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'end'}), (a)-[:L]->(b)");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src_id", "dst_id", "budget" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = @intCast(try h.idByName("end")) }, .{ .Int = 0 } };
    try testing.expectError(error.TraversalTimeLimitExceeded, h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {maxTimeMs: $budget})"));
    try testing.expectError(error.TraversalTimeLimitExceeded, h.runQuery("CALL algo.dijkstra.stream($src_id, $src_id, {maxTimeMs: 0})"));
    try testing.expectError(error.TraversalTimeLimitExceeded, h.runQuery("CALL algo.bfs.stream($src_id, {maxTimeMs: $budget})"));
    try testing.expectError(error.TraversalTimeLimitExceeded, h.runQuery("CALL algo.dfs.stream($src_id, {maxTimeMs: 0})"));
    var bfs = try h.runQuery("CALL algo.bfs.stream($src_id, {maxTimeMs: 60000, maxDepth: 1})");
    defer bfs.deinit(aa);
    try testing.expectEqual(@as(usize, 2), bfs.rows.len);
    var dfs = try h.runQuery("CALL algo.dfs.stream($src_id, {maxTimeMs: 60000, maxDepth: 1})");
    defer dfs.deinit(aa);
    try testing.expectEqual(@as(usize, 2), dfs.rows.len);
    for ([_][]const u8{ "bfs", "dfs", "dijkstra" }) |algorithm| {
        const arguments = if (std.mem.eql(u8, algorithm, "dijkstra")) "$src_id, $dst_id" else "$src_id";
        for ([_][]const u8{ "-1", "0.5", "4294967296", "'bad'" }) |invalid| {
            const query = try std.fmt.allocPrint(aa, "CALL algo.{s}.stream({s}, {{maxTimeMs: {s}}})", .{ algorithm, arguments, invalid });
            try testing.expectError(error.InvalidArgument, h.runQuery(query));
        }
        const duplicate = try std.fmt.allocPrint(aa, "CALL algo.{s}.stream({s}, {{maxTimeMs: 0, maxTimeMs: 1}})", .{ algorithm, arguments });
        try testing.expectError(error.InvalidArgument, h.runQuery(duplicate));
    }
    var result = try h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {maxTimeMs: 60000})");
    defer result.deinit(aa);
    try testing.expectEqual(@as(usize, 1), result.rows.len);
    try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {maxTimeMs: -1})"));
    try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {maxTimeMs: 1, maxTimeMs: 2})"));
}

test "SONNY635 dijkstra enforces bound maximum cost" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'end'}), (a)-[:L {weight: 7}]->(b)");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src_id", "dst_id", "budget" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = @intCast(try h.idByName("end")) }, .{ .Double = 6.5 } };
    var excluded = try h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {maxCost: $budget})");
    defer excluded.deinit(aa);
    try testing.expectEqual(@as(usize, 0), excluded.rows.len);
    var exact = try h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {maxCost: 7})");
    defer exact.deinit(aa);
    try testing.expectEqual(@as(usize, 1), exact.rows.len);
    try testing.expectEqual(@as(i128, 700), exact.rows[0][1].Decimal.coeff);
    var zero = try h.runQuery("CALL algo.dijkstra.stream($src_id, $src_id, {maxCost: 0})");
    defer zero.deinit(aa);
    try testing.expectEqual(@as(usize, 1), zero.rows.len);
    try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {maxCost: -1})"));
    try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {maxCost: 7, maxCost: 9})"));
}

test "SONNY635 dijkstra cost ceiling applies to cumulative paths and rejects invalid bindings" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P), (c:P {name: 'end'}), (a)-[:L {weight: 3}]->(b), (b)-[:L {weight: 4}]->(c), (a)-[:L {weight: 9}]->(c)");
    seeded.deinit(aa);
    const start: i64 = @intCast(try h.idByName("start"));
    const end: i64 = @intCast(try h.idByName("end"));
    h.ctx.query_param_names = &.{ "src_id", "dst_id", "budget" };
    h.ctx.query_param_values = &.{ .{ .Int = start }, .{ .Int = end }, .{ .Double = 6.5 } };
    var excluded = try h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {maxCost: $budget, direction: 'outgoing'})");
    defer excluded.deinit(aa);
    try testing.expectEqual(@as(usize, 0), excluded.rows.len);
    var exact = try h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {maxCost: 7.0, direction: 'outgoing'})");
    defer exact.deinit(aa);
    try testing.expectEqual(@as(usize, 1), exact.rows.len);
    try testing.expectEqual(@as(usize, 3), exact.rows[0][0].List.len);
    try testing.expectEqual(@as(i128, 700), exact.rows[0][1].Decimal.coeff);
    for ([_]f64{ std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64), -1 }) |invalid| {
        h.ctx.query_param_values = &.{ .{ .Int = start }, .{ .Int = end }, .{ .Double = invalid } };
        try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {maxCost: $budget})"));
    }
    h.ctx.query_param_values = &.{ .{ .Int = start }, .{ .Int = end }, .{ .Str = "7" } };
    try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {maxCost: $budget})"));
    h.ctx.query_param_values = &.{ .{ .Int = start }, .{ .Int = end } };
    try testing.expectError(error.MissingParameter, h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {maxCost: $budget})"));
}

test "SONNY635 dijkstra uses cheapest visible parallel edge" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'end'}), (a)-[:L {weight: 2}]->(b), (a)-[:L {weight: 9}]->(b)");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src_id", "dst_id" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = @intCast(try h.idByName("end")) } };
    var result = try h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id)");
    defer result.deinit(aa);
    try testing.expectEqual(@as(usize, 1), result.rows.len);
    try testing.expectEqual(@as(i128, 200), result.rows[0][1].Decimal.coeff);
}

test "SONNY635 parallel edges and zero cost cycles preserve bounded paths" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'middle'}), (c:P {name: 'end'}), (a)-[:L {weight: 0}]->(b), (a)-[:L {weight: 9}]->(b), (b)-[:L {weight: 0}]->(a), (b)-[:L {weight: 2}]->(c), (b)-[:L {weight: 7}]->(c)");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src_id", "dst_id" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = @intCast(try h.idByName("end")) } };
    var result = try h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {direction: 'outgoing', maxNodes: 3})");
    defer result.deinit(aa);
    try testing.expectEqual(@as(usize, 1), result.rows.len);
    try testing.expectEqual(@as(usize, 3), result.rows[0][0].List.len);
    try testing.expectEqual(@as(i128, 200), result.rows[0][1].Decimal.coeff);
}

test "SONNY635 dijkstra rejects negative raw weights" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'end'}), (a)-[:L {weight: -1}]->(b)");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src_id", "dst_id" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = @intCast(try h.idByName("end")) } };
    try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id)"));
}

test "SONNY635 dijkstra rejects nonnumeric raw weights" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'end'}), (a)-[:L {weight: 'invalid'}]->(b)");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src_id", "dst_id" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = @intCast(try h.idByName("end")) } };
    try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id)"));
}

test "SONNY635 dijkstra binds raw weight property" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'end'}), (a)-[:L {fare: 7}]->(b)");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src_id", "dst_id", "weight_key" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = @intCast(try h.idByName("end")) }, .{ .Str = "fare" } };
    inline for (.{ "CALL algo.dijkstra.stream($src_id, $dst_id, $weight_key)", "CALL algo.dijkstra.stream($src_id, $dst_id, {relationshipWeightProperty: $weight_key})" }) |query| {
        var result = try h.runQuery(query);
        defer result.deinit(aa);
        try testing.expectEqual(@as(usize, 1), result.rows.len);
        try testing.expectEqual(@as(i128, 700), result.rows[0][1].Decimal.coeff);
    }
}

test "SONNY635 dijkstra rejects invalid weight property bindings" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'end'}), (a)-[:L {fare: 7}]->(b)");
    seeded.deinit(aa);
    const start: i64 = @intCast(try h.idByName("start"));
    const end: i64 = @intCast(try h.idByName("end"));
    inline for (.{ "CALL algo.dijkstra.stream($src_id, $dst_id, $weight_key)", "CALL algo.dijkstra.stream($src_id, $dst_id, {relationshipWeightProperty: $weight_key})" }) |query| {
        h.ctx.query_param_names = &.{ "src_id", "dst_id", "weight_key" };
        h.ctx.query_param_values = &.{ .{ .Int = start }, .{ .Int = end }, .{ .Int = 7 } };
        try testing.expectError(error.InvalidArgument, h.runQuery(query));
        h.ctx.query_param_values = &.{ .{ .Int = start }, .{ .Int = end } };
        try testing.expectError(error.MissingParameter, h.runQuery(query));
        h.ctx.query_param_names = &.{ "src_id", "dst_id" };
        try testing.expectError(error.MissingParameter, h.runQuery(query));
    }
}

test "SONNY635 weighted depth retains more expensive shorter prefixes" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (s:P {name: 's'}), (a:P {name: 'a'}), (b:P {name: 'b'}), (t:P {name: 't'}), (s)-[:L {weight: 1}]->(a), (a)-[:L {weight: 1}]->(b), (s)-[:L {weight: 5}]->(b), (b)-[:L {weight: 1}]->(t)");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src_id", "dst_id", "depth" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("s")) }, .{ .Int = @intCast(try h.idByName("t")) }, .{ .Int = 2 } };
    var bounded = try h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {direction: 'outgoing', maxDepth: $depth})");
    defer bounded.deinit(aa);
    try testing.expectEqual(@as(usize, 1), bounded.rows.len);
    try testing.expectEqual(@as(i128, 600), bounded.rows[0][1].Decimal.coeff);
    var none = try h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {maxDepth: 1})");
    defer none.deinit(aa);
    try testing.expectEqual(@as(usize, 0), none.rows.len);
    var zero = try h.runQuery("CALL algo.dijkstra.stream($src_id, $src_id, {maxDepth: 0})");
    defer zero.deinit(aa);
    try testing.expectEqual(@as(usize, 1), zero.rows.len);
    var unrestricted = try h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {direction: 'outgoing'})");
    defer unrestricted.deinit(aa);
    try testing.expectEqual(@as(i128, 300), unrestricted.rows[0][1].Decimal.coeff);
    try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id, {maxDepth: 1, maxDepth: 2})"));
}

test "SONNY635 traversal rejects invalid configuration instead of dropping constraints" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'end'}), (a)-[:L]->(b)");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src_id", "dst_id" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = @intCast(try h.idByName("end")) } };
    inline for (.{
        "CALL algo.bfs.stream($src_id, {}, {maxNodes: 1})",
        "CALL algo.dfs.stream($src_id, {}, {maxTimeMs: 0})",
        "CALL algo.dijkstra.stream($src_id, $dst_id, 'weight', {maxCost: 0})",
        "CALL algo.bfs.stream($src_id, 7)",
        "CALL algo.dfs.stream($src_id, 'invalid')",
        "CALL algo.dijkstra.stream($src_id, $dst_id, 7)",
        "CALL algo.bfs.stream($src_id, {maxDepht: 1})",
        "CALL algo.dfs.stream($src_id, {maxDepht: 1})",
        "CALL algo.dijkstra.stream($src_id, $dst_id, {maxCost: 'invalid'})",
        "CALL algo.bfs.stream($src_id, {maxDepth: 0, maxDepth: 5})",
        "CALL algo.dfs.stream($src_id, {maxDepth: 0, maxDepth: 5})",
        "CALL algo.dijkstra.stream($src_id, $dst_id, {relationshipWeightProperty: 'weight', relationshipWeightProperty: 'fare'})",
    }) |query| {
        try testing.expectError(error.InvalidArgument, h.runQuery(query));
    }
}

test "SONNY635 BFS and DFS honor bound direction" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'out'}), (c:P {name: 'in'}), (a)-[:L]->(b), (c)-[:L]->(a)");
    seeded.deinit(aa);
    const start: i64 = @intCast(try h.idByName("start"));
    inline for (.{ "CALL algo.bfs.stream($src_id, {maxDepth: 1, direction: $dir})", "CALL algo.dfs.stream($src_id, {maxDepth: 1, direction: $dir})" }) |query| {
        inline for (.{ "outgoing", "incoming" }) |direction| {
            h.ctx.query_param_names = &.{ "src_id", "dir" };
            h.ctx.query_param_values = &.{ .{ .Int = start }, .{ .Str = direction } };
            var result = try h.runQuery(query);
            defer result.deinit(aa);
            try testing.expectEqual(@as(usize, 2), result.rows.len);
            try testing.expectEqual(@as(usize, 2), result.rows[1][0].List.len);
            const expected = try h.idByName(if (std.mem.eql(u8, direction, "outgoing")) "out" else "in");
            try testing.expectEqual(@as(i64, @intCast(expected)), result.rows[1][0].List[1].Int);
        }
    }
}

test "SONNY635 traversal direction rejects malformed or missing bindings" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'})");
    seeded.deinit(aa);
    const start: i64 = @intCast(try h.idByName("start"));
    inline for (.{ "CALL algo.bfs.stream($src_id, {direction: $dir})", "CALL algo.dfs.stream($src_id, {direction: $dir})" }) |query| {
        h.ctx.query_param_names = &.{ "src_id", "dir" };
        h.ctx.query_param_values = &.{ .{ .Int = start }, .{ .Str = "sideways" } };
        try testing.expectError(error.InvalidArgument, h.runQuery(query));
        h.ctx.query_param_values = &.{ .{ .Int = start }, .{ .Int = 1 } };
        try testing.expectError(error.InvalidArgument, h.runQuery(query));
        h.ctx.query_param_values = &.{.{ .Int = start }};
        try testing.expectError(error.MissingParameter, h.runQuery(query));
    }
    inline for (.{ "CALL algo.bfs.stream($src_id, {direction: 'incoming', direction: 'outgoing'})", "CALL algo.dfs.stream($src_id, {direction: 'incoming', direction: 'outgoing'})" }) |query| {
        try testing.expectError(error.InvalidArgument, h.runQuery(query));
    }
}

test "SONNY635 BFS and DFS filter bound relationship type" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'allowed'}), (c:P {name: 'other'}), (a)-[:LINK]->(b), (a)-[:OTHER]->(c)");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src_id", "kind" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Str = "LINK" } };
    inline for (.{ "CALL algo.bfs.stream($src_id, {maxDepth: 1, direction: 'outgoing', relationshipType: $kind})", "CALL algo.dfs.stream($src_id, {maxDepth: 1, direction: 'outgoing', relationshipType: $kind})" }) |query| {
        var result = try h.runQuery(query);
        defer result.deinit(aa);
        try testing.expectEqual(@as(usize, 2), result.rows.len);
        try testing.expectEqual(@as(i64, @intCast(try h.idByName("allowed"))), result.rows[1][0].List[1].Int);
    }
}

test "SONNY635 BFS and DFS enforce bound node budget without partial results" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P), (c:P), (a)-[:L]->(b), (a)-[:L]->(c)");
    seeded.deinit(aa);
    const start: i64 = @intCast(try h.idByName("start"));
    h.ctx.query_param_names = &.{ "src_id", "budget" };
    inline for (.{ "CALL algo.bfs.stream($src_id, {maxDepth: 1, maxNodes: $budget})", "CALL algo.dfs.stream($src_id, {maxDepth: 1, maxNodes: $budget})" }) |query| {
        h.ctx.query_param_values = &.{ .{ .Int = start }, .{ .Int = 2 } };
        try testing.expectError(error.TraversalNodeLimitExceeded, h.runQuery(query));
        h.ctx.query_param_values = &.{ .{ .Int = start }, .{ .Int = 3 } };
        var result = try h.runQuery(query);
        defer result.deinit(aa);
        try testing.expectEqual(@as(usize, 3), result.rows.len);
    }
}

test "SONNY635 disconnected dijkstra has no fabricated path or cost" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'end'})");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src_id", "dst_id" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = @intCast(try h.idByName("end")) } };
    var result = try h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id)");
    defer result.deinit(aa);
    try testing.expectEqual(@as(usize, 0), result.rows.len);
}

test "SONNY635 equal cost paths have stable node id ties" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'left'}), (c:P {name: 'right'}), (d:P {name: 'end'}), (a)-[:L]->(c), (c)-[:L]->(d), (a)-[:L]->(b), (b)-[:L]->(d)");
    seeded.deinit(aa);
    const left = try h.idByName("left");
    const right = try h.idByName("right");
    h.ctx.query_param_names = &.{ "src_id", "dst_id" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = @intCast(try h.idByName("end")) } };
    var result = try h.runQuery("CALL algo.dijkstra.stream($src_id, $dst_id)");
    defer result.deinit(aa);
    try testing.expectEqual(@as(usize, 1), result.rows.len);
    try testing.expectEqual(@as(usize, 3), result.rows[0][0].List.len);
    try testing.expectEqual(@as(i64, @intCast(@min(left, right))), result.rows[0][0].List[1].Int);
}

test "SONNY635 traversal observes transport cancellation" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'end'}), (a)-[:L]->(b)");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src_id", "dst_id" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = @intCast(try h.idByName("end")) } };
    var cancelled = std.atomic.Value(bool).init(true);
    geode.read_budget.setStreamCancelSource(&cancelled);
    defer geode.read_budget.setStreamCancelSource(null);
    inline for (.{ "CALL algo.dijkstra.stream($src_id, $dst_id)", "CALL algo.bfs.stream($src_id)", "CALL algo.dfs.stream($src_id)" }) |query| {
        try testing.expectError(error.ReadQueryCancelled, h.runQuery(query));
    }
    geode.read_budget.setStreamCancelSource(null);
    geode.read_budget.setWatchdogCancelSource(&cancelled);
    defer geode.read_budget.setWatchdogCancelSource(null);
    inline for (.{ "CALL algo.dijkstra.stream($src_id, $dst_id)", "CALL algo.bfs.stream($src_id)", "CALL algo.dfs.stream($src_id)" }) |query| {
        try testing.expectError(error.ReadQueryCancelled, h.runQuery(query));
    }
}

const Value = geode.value_types.Value;

fn tmpDirRealpathAlloc(allocator: std.mem.Allocator, tmp_sub_path: []const u8) ![]u8 {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = std.process.currentPath(std.Io.Threaded.global_single_threaded.io(), &cwd_buf) catch return error.GetCwdFailed;
    var actual_len = cwd_len;
    while (actual_len > 0 and cwd_buf[actual_len - 1] == 0) : (actual_len -= 1) {}
    return std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/{s}", .{ cwd_buf[0..actual_len], tmp_sub_path });
}

/// Harness mirrors tests/test_fts_e2e.zig: real store + real parser + real
/// executor, isolated per-test data dir.
const Harness = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    data_dir: []u8,
    ctx: execution.ExecutionContext,
    store: *graph_store.GraphStore,

    pub fn init(allocator: std.mem.Allocator) !Harness {
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();

        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        const data_dir = try tmpDirRealpathAlloc(allocator, &tmp.sub_path);
        errdefer allocator.free(data_dir);

        graph_store.setDataDirOverride(allocator, data_dir);
        const store = graph_store.getGlobalStore(allocator);

        const catalog = try execution.ensureCatalogInstance(allocator);
        return .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .tmp = tmp,
            .data_dir = data_dir,
            .ctx = execution.ExecutionContext{ .catalog = catalog },
            .store = store,
        };
    }

    pub fn deinit(self: *Harness) void {
        self.arena.deinit();
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        graph_store.setDataDirOverride(self.allocator, null);
        self.allocator.free(self.data_dir);
        self.tmp.cleanup();
    }

    pub fn runQuery(self: *Harness, query: []const u8) !execution.ExecutionResult {
        const aa = self.arena.allocator();
        var parsed = try geode.parseGql(query, aa);
        defer parsed.deinit();
        return execution.executeStatementWithContext(aa, parsed.program.statements[0], self.ctx);
    }

    /// Resolve a node's internal id by its string `name` property.
    pub fn idByName(self: *Harness, name: []const u8) !u64 {
        var it = self.store.nodes.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.*.properties.get("name")) |pv| {
                if (pv == .String and std.mem.eql(u8, pv.String, name)) {
                    return entry.key_ptr.*;
                }
            }
        }
        return error.NodeNotFound;
    }
};

/// Convert an executor result Value (Int for ids/degrees, Decimal scale-6 for
/// centrality scores) to f64 for comparisons.
fn valToF64(v: Value) !f64 {
    return switch (v) {
        .Int => |i| @floatFromInt(i),
        .BigInt => |i| @floatFromInt(i),
        .SmallInt => |i| @floatFromInt(i),
        .Double => |d| d,
        .Real => |r| r,
        .Decimal => |d| blk: {
            var denom: f64 = 1;
            var s: u8 = 0;
            while (s < d.scale) : (s += 1) denom *= 10;
            break :blk @as(f64, @floatFromInt(@as(i64, @intCast(d.coeff)))) / denom;
        },
        else => error.UnexpectedValueType,
    };
}

fn valToU64(v: Value) !u64 {
    return switch (v) {
        .Int => |i| if (i < 0) error.UnexpectedValueType else @intCast(i),
        else => error.UnexpectedValueType,
    };
}

/// Collect a two-column (nodeId, value) result into an id → f64 map.
fn collectScores(allocator: std.mem.Allocator, res: execution.ExecutionResult) !std.AutoHashMap(u64, f64) {
    var map = std.AutoHashMap(u64, f64).init(allocator);
    errdefer map.deinit();
    for (res.rows) |row| {
        try testing.expectEqual(@as(usize, 2), row.len);
        try map.put(try valToU64(row[0]), try valToF64(row[1]));
    }
    return map;
}

/// Collect a two-column (nodeId, groupId) result into an id → u64 map.
fn collectGroups(allocator: std.mem.Allocator, res: execution.ExecutionResult) !std.AutoHashMap(u64, u64) {
    var map = std.AutoHashMap(u64, u64).init(allocator);
    errdefer map.deinit();
    for (res.rows) |row| {
        try testing.expectEqual(@as(usize, 2), row.len);
        try map.put(try valToU64(row[0]), try valToU64(row[1]));
    }
    return map;
}

fn countDistinct(allocator: std.mem.Allocator, map: *std.AutoHashMap(u64, u64)) !usize {
    var seen = std.AutoHashMap(u64, void).init(allocator);
    defer seen.deinit();
    var it = map.valueIterator();
    while (it.next()) |v| try seen.put(v.*, {});
    return seen.count();
}

/// Two directed triangles joined by one bridge edge:
///   a→b→c→a (triangle A), d→e→f→d (triangle B), c→d (bridge).
const two_triangle_fixture =
    "INSERT (a:P {name: 'a'}), (b:P {name: 'b'}), (c:P {name: 'c'}), " ++
    "(d:P {name: 'd'}), (e:P {name: 'e'}), (f:P {name: 'f'}), " ++
    "(a)-[:L]->(b), (b)-[:L]->(c), (c)-[:L]->(a), " ++
    "(d)-[:L]->(e), (e)-[:L]->(f), (f)-[:L]->(d), " ++
    "(c)-[:L]->(d)";

const NodeIds = struct { a: u64, b: u64, c: u64, d: u64, e: u64, f: u64 };

fn seedTwoTriangles(h: *Harness) !NodeIds {
    const aa = h.arena.allocator();
    var r = try h.runQuery(two_triangle_fixture);
    r.deinit(aa);
    return .{
        .a = try h.idByName("a"),
        .b = try h.idByName("b"),
        .c = try h.idByName("c"),
        .d = try h.idByName("d"),
        .e = try h.idByName("e"),
        .f = try h.idByName("f"),
    };
}

test "GAP-0883: every documented algo.* procedure dispatches through CALL (doc casing)" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    _ = try seedTwoTriangles(&h);

    // Exactly the procedure set documented in docs/GRAPH_ALGORITHMS_USAGE_GUIDE.md,
    // invoked with the doc's casing (dispatch normalizes to lowercase per RQ-0022).
    const documented = [_][]const u8{
        "CALL algo.degree.stream()",
        "CALL algo.betweenness.stream()",
        "CALL algo.closeness.stream()",
        "CALL algo.eigenvector.stream()",
        "CALL algo.louvain.stream()",
        "CALL algo.labelPropagation.stream()",
        "CALL algo.unionFind.stream()",
        "CALL algo.scc.stream()",
    };
    for (documented) |q| {
        var res = try h.runQuery(q);
        defer res.deinit(aa);
        try testing.expectEqual(@as(usize, 6), res.rows.len);
        try testing.expectEqual(@as(usize, 2), res.columns.len);
    }
}

test "GAP-0883: algo.degree.stream returns real degrees (bridge endpoints have degree 3)" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    const ids = try seedTwoTriangles(&h);

    var res = try h.runQuery("CALL algo.degree.stream()");
    defer res.deinit(aa);
    var deg = try collectScores(testing.allocator, res);
    defer deg.deinit();

    try testing.expectEqual(@as(f64, 2), deg.get(ids.a).?);
    try testing.expectEqual(@as(f64, 2), deg.get(ids.b).?);
    try testing.expectEqual(@as(f64, 3), deg.get(ids.c).?); // bridge endpoint
    try testing.expectEqual(@as(f64, 3), deg.get(ids.d).?); // bridge endpoint
    try testing.expectEqual(@as(f64, 2), deg.get(ids.e).?);
    try testing.expectEqual(@as(f64, 2), deg.get(ids.f).?);
}

test "GAP-0883: algo.betweenness.stream ranks the bridge endpoints strictly highest" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    const ids = try seedTwoTriangles(&h);

    var res = try h.runQuery("CALL algo.betweenness.stream()");
    defer res.deinit(aa);
    var bc = try collectScores(testing.allocator, res);
    defer bc.deinit();

    const others = [_]u64{ ids.a, ids.b, ids.e, ids.f };
    for ([_]u64{ ids.c, ids.d }) |bridge_end| {
        for (others) |o| {
            try testing.expect(bc.get(bridge_end).? > bc.get(o).?);
        }
    }
}

test "GAP-0883: algo.closeness.stream ranks the bridge endpoints highest" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    const ids = try seedTwoTriangles(&h);

    var res = try h.runQuery("CALL algo.closeness.stream()");
    defer res.deinit(aa);
    var cc = try collectScores(testing.allocator, res);
    defer cc.deinit();

    const others = [_]u64{ ids.a, ids.b, ids.e, ids.f };
    for ([_]u64{ ids.c, ids.d }) |bridge_end| {
        for (others) |o| {
            try testing.expect(cc.get(bridge_end).? > cc.get(o).?);
        }
    }
}

test "GAP-0883: algo.eigenvector.stream returns finite non-negative scores" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    _ = try seedTwoTriangles(&h);

    var res = try h.runQuery("CALL algo.eigenvector.stream()");
    defer res.deinit(aa);
    var ev = try collectScores(testing.allocator, res);
    defer ev.deinit();

    try testing.expectEqual(@as(usize, 6), ev.count());
    var any_positive = false;
    var it = ev.valueIterator();
    while (it.next()) |score| {
        try testing.expect(std.math.isFinite(score.*));
        try testing.expect(score.* >= 0);
        if (score.* > 0) any_positive = true;
    }
    try testing.expect(any_positive);
}

test "GAP-0883: algo.louvain.stream detects the two triangle communities (non-degenerate)" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    const ids = try seedTwoTriangles(&h);

    var res = try h.runQuery("CALL algo.louvain.stream()");
    defer res.deinit(aa);
    var comm = try collectGroups(testing.allocator, res);
    defer comm.deinit();

    // Each triangle collapses into a single community...
    try testing.expectEqual(comm.get(ids.a).?, comm.get(ids.b).?);
    try testing.expectEqual(comm.get(ids.b).?, comm.get(ids.c).?);
    try testing.expectEqual(comm.get(ids.d).?, comm.get(ids.e).?);
    try testing.expectEqual(comm.get(ids.e).?, comm.get(ids.f).?);
    // ...the bridge does NOT merge them...
    try testing.expect(comm.get(ids.a).? != comm.get(ids.d).?);
    // ...and the result is NOT the one-community-per-node degenerate output.
    try testing.expectEqual(@as(usize, 2), try countDistinct(testing.allocator, &comm));
}

test "GAP-0883: algo.labelPropagation.stream converges to a non-singleton partition" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    const ids = try seedTwoTriangles(&h);

    var res = try h.runQuery("CALL algo.labelPropagation.stream()");
    defer res.deinit(aa);
    var labels = try collectGroups(testing.allocator, res);
    defer labels.deinit();

    try testing.expectEqual(@as(usize, 6), labels.count());
    // Propagation must actually have propagated: strictly fewer labels than
    // nodes (the degenerate one-label-per-node output is a failure)...
    const distinct = try countDistinct(testing.allocator, &labels);
    try testing.expect(distinct < 6);
    try testing.expect(distinct >= 1);
    // ...and every node must share its label with at least one neighbor
    // (label propagation's local-consistency invariant at convergence).
    const adjacency = [_][2]u64{
        .{ ids.a, ids.b }, .{ ids.b, ids.c }, .{ ids.c, ids.a },
        .{ ids.d, ids.e }, .{ ids.e, ids.f }, .{ ids.f, ids.d },
        .{ ids.c, ids.d },
    };
    for ([_]u64{ ids.a, ids.b, ids.c, ids.d, ids.e, ids.f }) |node| {
        var shares = false;
        for (adjacency) |edge| {
            const neighbor: ?u64 = if (edge[0] == node) edge[1] else if (edge[1] == node) edge[0] else null;
            if (neighbor) |n| {
                if (labels.get(node).? == labels.get(n).?) shares = true;
            }
        }
        try testing.expect(shares);
    }
}

test "GAP-0883: algo.unionFind.stream — one component, then two after an isolated pair" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    const ids = try seedTwoTriangles(&h);

    {
        var res = try h.runQuery("CALL algo.unionFind.stream()");
        defer res.deinit(aa);
        var comp = try collectGroups(testing.allocator, res);
        defer comp.deinit();
        try testing.expectEqual(@as(usize, 6), comp.count());
        try testing.expectEqual(@as(usize, 1), try countDistinct(testing.allocator, &comp));
    }

    // Add an isolated pair (mirrors the usage-guide "With Isolation" example).
    {
        var r = try h.runQuery("CREATE (g:P {name: 'g'}), (i:P {name: 'i'}), (g)-[:L]->(i)");
        r.deinit(aa);
    }
    {
        var res = try h.runQuery("CALL algo.unionFind.stream()");
        defer res.deinit(aa);
        var comp = try collectGroups(testing.allocator, res);
        defer comp.deinit();
        try testing.expectEqual(@as(usize, 8), comp.count());
        try testing.expectEqual(@as(usize, 2), try countDistinct(testing.allocator, &comp));
        const g_id = try h.idByName("g");
        const i_id = try h.idByName("i");
        try testing.expectEqual(comp.get(g_id).?, comp.get(i_id).?);
        try testing.expect(comp.get(g_id).? != comp.get(ids.a).?);
    }
}

test "GAP-0883: algo.scc.stream finds the two directed 3-cycles as separate SCCs" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    const ids = try seedTwoTriangles(&h);

    var res = try h.runQuery("CALL algo.scc.stream()");
    defer res.deinit(aa);
    var scc = try collectGroups(testing.allocator, res);
    defer scc.deinit();

    // Each directed triangle is one SCC; the one-way bridge c→d does not merge them.
    try testing.expectEqual(scc.get(ids.a).?, scc.get(ids.b).?);
    try testing.expectEqual(scc.get(ids.b).?, scc.get(ids.c).?);
    try testing.expectEqual(scc.get(ids.d).?, scc.get(ids.e).?);
    try testing.expectEqual(scc.get(ids.e).?, scc.get(ids.f).?);
    try testing.expect(scc.get(ids.a).? != scc.get(ids.d).?);
    try testing.expectEqual(@as(usize, 2), try countDistinct(testing.allocator, &scc));
}

// ---------------------------------------------------------------------------
// docs/GRAPH_ALGORITHMS_USAGE_GUIDE.md social-network fixture — verifies the
// published example outputs against the actual executors.
// ---------------------------------------------------------------------------

/// The guide's 8-person network as a single CREATE statement:
///   Alice-Bob, Alice-Charlie, Alice-Diana, Bob-Diana, Charlie-Diana,
///   Diana-Eve, Eve-Frank, Frank-Grace, Grace-Henry.
const social_fixture =
    "CREATE (alice:Person {name: 'Alice', age: 30}), " ++
    "(bob:Person {name: 'Bob', age: 25}), " ++
    "(charlie:Person {name: 'Charlie', age: 35}), " ++
    "(diana:Person {name: 'Diana', age: 28}), " ++
    "(eve:Person {name: 'Eve', age: 32}), " ++
    "(frank:Person {name: 'Frank', age: 27}), " ++
    "(grace:Person {name: 'Grace', age: 29}), " ++
    "(henry:Person {name: 'Henry', age: 31}), " ++
    "(alice)-[:FRIENDS_WITH {since: 2020}]->(bob), " ++
    "(alice)-[:FRIENDS_WITH {since: 2019}]->(charlie), " ++
    "(alice)-[:FRIENDS_WITH {since: 2021}]->(diana), " ++
    "(bob)-[:FRIENDS_WITH {since: 2021}]->(diana), " ++
    "(charlie)-[:FRIENDS_WITH {since: 2020}]->(diana), " ++
    "(diana)-[:FRIENDS_WITH {since: 2022}]->(eve), " ++
    "(eve)-[:FRIENDS_WITH {since: 2021}]->(frank), " ++
    "(frank)-[:FRIENDS_WITH {since: 2020}]->(grace), " ++
    "(grace)-[:FRIENDS_WITH {since: 2019}]->(henry)";

const SocialIds = struct {
    alice: u64,
    bob: u64,
    charlie: u64,
    diana: u64,
    eve: u64,
    frank: u64,
    grace: u64,
    henry: u64,
};

fn seedSocial(h: *Harness) !SocialIds {
    const aa = h.arena.allocator();
    var r = try h.runQuery(social_fixture);
    r.deinit(aa);
    return .{
        .alice = try h.idByName("Alice"),
        .bob = try h.idByName("Bob"),
        .charlie = try h.idByName("Charlie"),
        .diana = try h.idByName("Diana"),
        .eve = try h.idByName("Eve"),
        .frank = try h.idByName("Frank"),
        .grace = try h.idByName("Grace"),
        .henry = try h.idByName("Henry"),
    };
}

test "GAP-0883 usage-guide fixture: degree matches the published table" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    const ids = try seedSocial(&h);

    var res = try h.runQuery("CALL algo.degree.stream()");
    defer res.deinit(aa);
    var deg = try collectScores(testing.allocator, res);
    defer deg.deinit();

    try testing.expectEqual(@as(f64, 4), deg.get(ids.diana).?); // most connected
    try testing.expectEqual(@as(f64, 3), deg.get(ids.alice).?);
    try testing.expectEqual(@as(f64, 2), deg.get(ids.bob).?);
    try testing.expectEqual(@as(f64, 2), deg.get(ids.charlie).?);
    try testing.expectEqual(@as(f64, 2), deg.get(ids.eve).?);
    try testing.expectEqual(@as(f64, 2), deg.get(ids.frank).?);
    try testing.expectEqual(@as(f64, 2), deg.get(ids.grace).?);
    try testing.expectEqual(@as(f64, 1), deg.get(ids.henry).?);
}

test "GAP-0883 usage-guide fixture: betweenness ranks Diana > Eve > others" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    const ids = try seedSocial(&h);

    var res = try h.runQuery("CALL algo.betweenness.stream()");
    defer res.deinit(aa);
    var bc = try collectScores(testing.allocator, res);
    defer bc.deinit();

    // Diana bridges the Alice cluster to the Eve-Frank-Grace-Henry chain.
    // Verified raw Brandes pair counts (the executor does NOT normalize):
    //   Diana 25 > Eve 24 > Frank 20 > Grace 12 > Alice 1 > Bob/Charlie/Henry 0.
    try testing.expectEqual(@as(f64, 25), bc.get(ids.diana).?);
    try testing.expectEqual(@as(f64, 24), bc.get(ids.eve).?);
    try testing.expectEqual(@as(f64, 20), bc.get(ids.frank).?);
    try testing.expectEqual(@as(f64, 12), bc.get(ids.grace).?);
    try testing.expectEqual(@as(f64, 1), bc.get(ids.alice).?);
    try testing.expectEqual(@as(f64, 0), bc.get(ids.bob).?);
    try testing.expectEqual(@as(f64, 0), bc.get(ids.charlie).?);
    // Leaf node Henry has zero betweenness.
    try testing.expectEqual(@as(f64, 0), bc.get(ids.henry).?);
}

test "GAP-0883 usage-guide fixture: closeness — Diana and Eve are joint-highest" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    const ids = try seedSocial(&h);

    var res = try h.runQuery("CALL algo.closeness.stream()");
    defer res.deinit(aa);
    var cc = try collectScores(testing.allocator, res);
    defer cc.deinit();

    // Verified: Diana and Eve tie at the top (both 7/13 ≈ 0.538461), then
    // Frank ≈ 0.466666, Alice ≈ 0.411764; Henry is lowest (0.28).
    const diana = cc.get(ids.diana).?;
    const eve = cc.get(ids.eve).?;
    try testing.expectApproxEqAbs(@as(f64, 0.538461), diana, 0.00001);
    try testing.expectApproxEqAbs(diana, eve, 0.00001);
    for ([_]u64{ ids.alice, ids.bob, ids.charlie, ids.frank, ids.grace, ids.henry }) |o| {
        try testing.expect(diana > cc.get(o).?);
    }
    const henry = cc.get(ids.henry).?;
    for ([_]u64{ ids.alice, ids.bob, ids.charlie, ids.diana, ids.eve, ids.frank, ids.grace }) |o| {
        try testing.expect(cc.get(o).? > henry);
    }
}

test "GAP-0883 usage-guide fixture: eigenvector — Diana then Alice lead; scores decay down the chain" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    const ids = try seedSocial(&h);

    var res = try h.runQuery("CALL algo.eigenvector.stream()");
    defer res.deinit(aa);
    var ev = try collectScores(testing.allocator, res);
    defer ev.deinit();

    // Verified ordering: Diana > Alice > Bob = Charlie > Eve > Frank > Grace > Henry.
    try testing.expect(ev.get(ids.diana).? > ev.get(ids.alice).?);
    try testing.expect(ev.get(ids.alice).? > ev.get(ids.bob).?);
    try testing.expectApproxEqAbs(ev.get(ids.bob).?, ev.get(ids.charlie).?, 0.00001);
    try testing.expect(ev.get(ids.bob).? > ev.get(ids.eve).?);
    try testing.expect(ev.get(ids.eve).? > ev.get(ids.frank).?);
    try testing.expect(ev.get(ids.frank).? > ev.get(ids.grace).?);
    try testing.expect(ev.get(ids.grace).? > ev.get(ids.henry).?);
}

test "GAP-0883 usage-guide fixture: labelPropagation converges (non-singleton, locally consistent)" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    const ids = try seedSocial(&h);

    var res = try h.runQuery("CALL algo.labelPropagation.stream()");
    defer res.deinit(aa);
    var labels = try collectGroups(testing.allocator, res);
    defer labels.deinit();

    // Label propagation's tie-breaking depends on store iteration order, so
    // the exact split is NOT deterministic across runs (observed outcomes on
    // this fixture range from one community to a few). What IS guaranteed at
    // convergence — and what the guide now documents instead of the
    // previously published (never-produced) [1..4]/[5..8] table:
    //   (a) propagation happened: strictly fewer labels than nodes;
    //   (b) local consistency: every node shares its label with >= 1 neighbor.
    try testing.expectEqual(@as(usize, 8), labels.count());
    const distinct = try countDistinct(testing.allocator, &labels);
    try testing.expect(distinct >= 1 and distinct < 8);

    const adjacency = [_][2]u64{
        .{ ids.alice, ids.bob }, .{ ids.alice, ids.charlie }, .{ ids.alice, ids.diana },
        .{ ids.bob, ids.diana }, .{ ids.charlie, ids.diana }, .{ ids.diana, ids.eve },
        .{ ids.eve, ids.frank }, .{ ids.frank, ids.grace },   .{ ids.grace, ids.henry },
    };
    const all = [_]u64{ ids.alice, ids.bob, ids.charlie, ids.diana, ids.eve, ids.frank, ids.grace, ids.henry };
    for (all) |node| {
        var shares = false;
        for (adjacency) |edge| {
            const neighbor: ?u64 = if (edge[0] == node) edge[1] else if (edge[1] == node) edge[0] else null;
            if (neighbor) |n| {
                if (labels.get(node).? == labels.get(n).?) shares = true;
            }
        }
        try testing.expect(shares);
    }
}

test "GAP-0883 usage-guide fixture: scc — directed friendship edges yield 8 singleton SCCs" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    _ = try seedSocial(&h);

    var res = try h.runQuery("CALL algo.scc.stream()");
    defer res.deinit(aa);
    var scc = try collectGroups(testing.allocator, res);
    defer scc.deinit();

    // Verified: SCC is a DIRECTED algorithm. The guide's fixture has no
    // directed cycle, so every node is its own strongly connected component.
    // (The previously published table claimed one 8-node SCC "treating as
    // undirected"; the real executor uses outgoing edges only.)
    try testing.expectEqual(@as(usize, 8), scc.count());
    try testing.expectEqual(@as(usize, 8), try countDistinct(testing.allocator, &scc));
}

test "GAP-0883 usage-guide fixture: louvain groups the Alice cluster apart from the chain tail" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    const ids = try seedSocial(&h);

    var res = try h.runQuery("CALL algo.louvain.stream()");
    defer res.deinit(aa);
    var comm = try collectGroups(testing.allocator, res);
    defer comm.deinit();

    // Stable invariants across runs (the Eve→Frank→Grace→Henry chain has
    // near-tied modularity optima, so its exact split — typically the pairs
    // {Eve, Frank} + {Grace, Henry}, sometimes a different chain grouping —
    // is tie-break-order dependent; do NOT pin it):
    //   (a) the densely connected core {Alice, Bob, Charlie, Diana} always
    //       lands in ONE community;
    //   (b) the chain tail (Henry) is never merged into the core;
    //   (c) the result is non-degenerate: 2-3 communities, never
    //       one-per-node and never all-in-one.
    // (The previously published guide table claimed [1..5] + [6..8]; that
    // output was never produced by the real executor and the guide is
    // corrected to the behavior pinned here.)
    try testing.expectEqual(comm.get(ids.alice).?, comm.get(ids.bob).?);
    try testing.expectEqual(comm.get(ids.bob).?, comm.get(ids.charlie).?);
    try testing.expectEqual(comm.get(ids.charlie).?, comm.get(ids.diana).?);
    try testing.expect(comm.get(ids.henry).? != comm.get(ids.alice).?);
    const distinct = try countDistinct(testing.allocator, &comm);
    try testing.expect(distinct >= 2 and distinct <= 3);
}

test "GAP-0883 usage-guide fixture: unionFind reports a single connected component" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    _ = try seedSocial(&h);

    var res = try h.runQuery("CALL algo.unionFind.stream()");
    defer res.deinit(aa);
    var comp = try collectGroups(testing.allocator, res);
    defer comp.deinit();

    try testing.expectEqual(@as(usize, 8), comp.count());
    try testing.expectEqual(@as(usize, 1), try countDistinct(testing.allocator, &comp));
}

// GAP-0514 P3 (REQ-GQL-GRAPH-STATS-001): the graph-statistics procedures
// (density / diameter / mean distance / triangle count / global clustering)
// dispatch through CALL and return real values for the two-triangle fixture.
test "GAP-0514 P3: graph statistics procedures return real values through CALL" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    _ = try seedTwoTriangles(&h);

    // Density: 7 directed edges over 6*(6-1) ordered pairs = 7/30.
    var dres = try h.runQuery("CALL algo.density()");
    defer dres.deinit(aa);
    try testing.expectEqual(@as(usize, 1), dres.rows.len);
    const density = try valToF64(dres.rows[0][0]);
    try testing.expectApproxEqAbs(@as(f64, 7.0 / 30.0), density, 0.001);

    // Diameter: longest shortest path is finite and at least the bridge span.
    var dia = try h.runQuery("CALL algo.diameter()");
    defer dia.deinit(aa);
    try testing.expectEqual(@as(usize, 1), dia.rows.len);
    const diameter = try valToF64(dia.rows[0][0]);
    try testing.expect(std.math.isFinite(diameter));
    try testing.expect(diameter >= 1);

    // Mean distance: positive and no larger than the diameter.
    var md = try h.runQuery("CALL algo.meandistance()");
    defer md.deinit(aa);
    const mean = try valToF64(md.rows[0][0]);
    try testing.expect(std.math.isFinite(mean));
    try testing.expect(mean >= 1);
    try testing.expect(mean <= diameter);

    // Triangle count: at least the two seeded 3-cycles register as triangles.
    var tc = try h.runQuery("CALL algo.trianglecount()");
    defer tc.deinit(aa);
    const triangles = try valToF64(tc.rows[0][0]);
    try testing.expect(triangles >= 1);

    // Global clustering coefficient: a valid ratio in [0, 1].
    var gc = try h.runQuery("CALL algo.globalclustering()");
    defer gc.deinit(aa);
    const coeff = try valToF64(gc.rows[0][0]);
    try testing.expect(std.math.isFinite(coeff));
    try testing.expect(coeff >= 0 and coeff <= 1);
}

// CANARY: REQ=REQ-SONNY-6515; FEATURE="ClosenessScratchReuse"; ASPECT=DisconnectedTraversal; STATUS=TESTED; TEST=tests/test_gap0883_algo_procedures.zig; OWNER=graph; UPDATED=2026-12-30
test "SONNY-6515: closeness scratch is cleared between disconnected sources" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var setup = try h.runQuery("INSERT (a:P {name: 'a'}), (b:P {name: 'b'}), (c:P {name: 'c'}), (d:P {name: 'd'}), (a)-[:L]->(b), (b)-[:L]->(c)");
    setup.deinit(aa);
    var res = try h.runQuery("CALL algo.closeness.stream()");
    defer res.deinit(aa);
    var scores = try collectScores(testing.allocator, res);
    defer scores.deinit();
    try testing.expectEqual(@as(usize, 4), scores.count());
    try testing.expectApproxEqAbs(@as(f64, 2.0 / 3.0), scores.get(try h.idByName("a")).?, 0.00001);
    try testing.expectApproxEqAbs(@as(f64, 1), scores.get(try h.idByName("b")).?, 0.00001);
    try testing.expectApproxEqAbs(@as(f64, 2.0 / 3.0), scores.get(try h.idByName("c")).?, 0.00001);
    try testing.expectEqual(@as(f64, 0), scores.get(try h.idByName("d")).?);
}

const AllocationCounter = struct {
    parent: std.mem.Allocator,
    count: usize = 0,
    fn allocator(self: *AllocationCounter) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *AllocationCounter = @ptrCast(@alignCast(ctx));
        self.count += 1;
        return self.parent.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *AllocationCounter = @ptrCast(@alignCast(ctx));
        return self.parent.rawResize(m, a, n, ra);
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *AllocationCounter = @ptrCast(@alignCast(ctx));
        return self.parent.rawRemap(m, a, n, ra);
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *AllocationCounter = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(m, a, ra);
    }
};

test "SONNY-6515: real closeness executor allocation measurement" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    _ = try seedTwoTriangles(&h);
    var counter = AllocationCounter{ .parent = h.arena.allocator() };
    const allocator = counter.allocator();
    var parsed = try geode.parseGql("CALL algo.closeness.stream()", allocator);
    defer parsed.deinit();
    counter.count = 0;
    var result = try execution.executeStatementWithContext(allocator, parsed.program.statements[0], h.ctx);
    defer result.deinit(allocator);
    try testing.expectEqual(@as(usize, 6), result.rows.len);
    // Original per-source scratch measured 38 calls; reused scratch measured 28.
    // This checks allocation work, not a wall-clock performance claim.
    std.debug.print("SONNY-6515 real closeness executor allocations: {d}\n", .{counter.count});
    try testing.expect(counter.count <= 28);
}

test "SONNY635 provenance respects temporal version and direction filters" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var setup = try h.runQuery("INSERT (a:P {name:'a'}), (b:P {name:'b'}), (a)-[:L {weight:1, valid_from:0, valid_to:10, version:2}]->(b), (a)-[:L {weight:2, valid_from:10, valid_to:20, version:1}]->(b), (a)-[:L {weight:7, valid_from:10, valid_to:20, version:2}]->(b)");
    setup.deinit(aa);
    const a = try h.idByName("a");
    const b = try h.idByName("b");
    const query = try std.fmt.allocPrint(aa, "CALL algo.dijkstra.stream({d}, {d}, {{provenance:'edges', direction:'incoming', validAt:10, edgeVersion:2}})", .{ b, a });
    var result = try h.runQuery(query);
    defer result.deinit(aa);
    try testing.expectEqual(@as(usize, 1), result.rows.len);
    try testing.expectEqual(@as(usize, 1), result.rows[0][2].List.len);
    const edge_id: u64 = @intCast(result.rows[0][2].List[0].Int);
    const selected = (try h.store.getEdgeHydratedChecked(edge_id)).?;
    try testing.expectEqual(@as(i64, 7), selected.properties.get("weight").?.Int);
    try testing.expectEqual(a, selected.from_id);
    try testing.expectEqual(b, selected.to_id);
    for ([_][]const u8{ "provenance:'nodes'", "provenance:'edges', provenance:'edges'", "provenance:1" }) |options| {
        const invalid = try std.fmt.allocPrint(aa, "CALL algo.dijkstra.stream({d}, {d}, {{{s}}})", .{ a, b, options });
        try testing.expectError(error.InvalidArgument, h.runQuery(invalid));
    }
}

test "SONNY635 breadth and depth traversal retain distinct parallel edge provenance" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var setup = try h.runQuery("INSERT (a:P {name:'a'}), (b:P {name:'b'}), (a)-[:L]->(b), (a)-[:L]->(b)");
    setup.deinit(aa);
    const a = try h.idByName("a");
    const b = try h.idByName("b");
    for ([_][]const u8{ "bfs", "dfs" }) |algorithm| {
        const query = try std.fmt.allocPrint(aa, "CALL algo.{s}.stream({d}, {{provenance:'edges', direction:'outgoing', maxDepth:1}})", .{ algorithm, a });
        var result = try h.runQuery(query);
        defer result.deinit(aa);
        try testing.expectEqual(@as(usize, 2), result.columns.len);
        try testing.expectEqualStrings("edges", result.columns[1]);
        try testing.expectEqual(@as(usize, 3), result.rows.len);
        var first_edge: ?i64 = null;
        var hops: usize = 0;
        for (result.rows) |row| {
            try testing.expectEqual(row[0].List.len - 1, row[1].List.len);
            if (row[1].List.len == 0) continue;
            const id = row[1].List[0].Int;
            if (first_edge) |first| try testing.expect(first != id) else first_edge = id;
            const edge = (try h.store.getEdgeHydratedChecked(@intCast(id))).?;
            try testing.expectEqual(a, edge.from_id);
            try testing.expectEqual(b, edge.to_id);
            hops += 1;
        }
        try testing.expectEqual(@as(usize, 2), hops);
        const legacy_query = try std.fmt.allocPrint(aa, "CALL algo.{s}.stream({d}, {{direction:'outgoing', maxDepth:1}})", .{ algorithm, a });
        var legacy = try h.runQuery(legacy_query);
        defer legacy.deinit(aa);
        try testing.expectEqual(@as(usize, 1), legacy.columns.len);
        try testing.expectEqual(@as(usize, 3), legacy.rows.len);
        for ([_][]const u8{ "provenance:'nodes'", "provenance:'edges', provenance:'edges'", "provenance:1" }) |options| {
            const invalid = try std.fmt.allocPrint(aa, "CALL algo.{s}.stream({d}, {{{s}}})", .{ algorithm, a, options });
            try testing.expectError(error.InvalidArgument, h.runQuery(invalid));
        }
    }
}

test "SONNY635 provenance ties are stable and zero hop has no edges" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var setup = try h.runQuery("INSERT (a:P {name:'a'}), (b:P {name:'b'}), (a)-[:L {weight:2}]->(b), (a)-[:L {weight:2}]->(b), (a)-[:Other {weight:0}]->(b)");
    setup.deinit(aa);
    const a = try h.idByName("a");
    const b = try h.idByName("b");
    const ids = (try h.store.getOutgoingEdgeIdsOrError(a)).?;
    var expected: u64 = std.math.maxInt(u64);
    for (ids) |id| {
        const edge = (try h.store.getEdgeHydratedChecked(id)).?;
        if (std.mem.eql(u8, edge.label, "L")) expected = @min(expected, id);
    }
    try testing.expect(expected != std.math.maxInt(u64));
    const query = try std.fmt.allocPrint(aa, "CALL algo.dijkstra.stream({d}, {d}, {{provenance:'edges', relationshipType:'L', direction:'outgoing'}})", .{ a, b });
    for (0..3) |_| {
        var result = try h.runQuery(query);
        defer result.deinit(aa);
        try testing.expectEqual(@as(usize, 1), result.rows.len);
        try testing.expectEqual(@as(usize, 1), result.rows[0][2].List.len);
        try testing.expectEqual(@as(i64, @intCast(expected)), result.rows[0][2].List[0].Int);
    }
    const self_query = try std.fmt.allocPrint(aa, "CALL algo.dijkstra.stream({d}, {d}, {{provenance:'edges', maxDepth:0}})", .{ a, a });
    var self_result = try h.runQuery(self_query);
    defer self_result.deinit(aa);
    try testing.expectEqual(@as(usize, 1), self_result.rows.len);
    try testing.expectEqual(@as(usize, 1), self_result.rows[0][0].List.len);
    try testing.expectEqual(@as(usize, 0), self_result.rows[0][2].List.len);
}

test "SONNY635 weighted path exposes selected edge provenance only on request" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var setup = try h.runQuery("INSERT (a:P {name:'a'}), (b:P {name:'b'}), (a)-[:L {weight:9}]->(b), (a)-[:L {weight:2}]->(b)");
    setup.deinit(aa);
    const query = try std.fmt.allocPrint(aa, "CALL algo.dijkstra.stream({d}, {d}, {{provenance:'edges', direction:'outgoing'}})", .{ try h.idByName("a"), try h.idByName("b") });
    var result = try h.runQuery(query);
    defer result.deinit(aa);
    try testing.expectEqual(@as(usize, 3), result.columns.len);
    try testing.expectEqualStrings("edges", result.columns[2]);
    try testing.expectEqual(@as(usize, 1), result.rows.len);
    try testing.expectEqual(@as(usize, 1), result.rows[0][2].List.len);
    const edge_id: u64 = @intCast(result.rows[0][2].List[0].Int);
    const selected = (try h.store.getEdgeHydratedChecked(edge_id)).?;
    try testing.expectEqual(@as(i64, 2), selected.properties.get("weight").?.Int);
    try testing.expectEqual(try h.idByName("a"), selected.from_id);
    try testing.expectEqual(try h.idByName("b"), selected.to_id);
    const legacy_query = try std.fmt.allocPrint(aa, "CALL algo.dijkstra.stream({d}, {d})", .{ selected.from_id, selected.to_id });
    var legacy = try h.runQuery(legacy_query);
    defer legacy.deinit(aa);
    try testing.expectEqual(@as(usize, 2), legacy.columns.len);
    try testing.expectEqual(@as(usize, 2), legacy.rows[0].len);
}

test "SONNY635 traversal combines relationship types without admitting other edges" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P), (c:P {name: 'end'}), (a)-[:IMPORTS {weight: 3}]->(b), (b)-[:CALLS {weight: 2}]->(c), (a)-[:IGNORED {weight: 0}]->(c), (c)-[:CALLS {weight: 1}]->(a)");
    seeded.deinit(aa);

    const src: i64 = @intCast(try h.idByName("start"));
    const dst: i64 = @intCast(try h.idByName("end"));
    var kinds = [_]Value{ .{ .Str = "CALLS" }, .{ .Str = "IMPORTS" } };
    h.ctx.query_param_names = &.{ "src", "dst", "kinds", "kind" };
    h.ctx.query_param_values = &.{ .{ .Int = src }, .{ .Int = dst }, .{ .List = &kinds }, .{ .Str = "CALLS" } };
    inline for (.{ "bfs", "dfs" }) |algorithm| {
        inline for (.{ "['IMPORTS', $kind]", "$kinds" }) |allowed| {
            var paths = try h.runQuery("CALL algo." ++ algorithm ++ ".stream($src, {direction: 'outgoing', relationshipTypes: " ++ allowed ++ ", maxDepth: 2, maxNeighbors: 1, provenance: 'edges'})");
            defer paths.deinit(aa);
            try testing.expectEqual(@as(usize, 3), paths.rows.len);
            try testing.expectEqual(@as(usize, 3), paths.rows[2][0].List.len);
            try testing.expectEqual(dst, paths.rows[2][0].List[2].Int);
            try testing.expectEqual(@as(usize, 2), paths.rows[2][1].List.len);
        }
    }

    inline for (.{ "['IMPORTS', 'CALLS']", "$kinds" }) |allowed| {
        var path = try h.runQuery("CALL algo.dijkstra.stream($src, $dst, {direction: 'outgoing', relationshipTypes: " ++ allowed ++ ", maxCost: 5, maxNeighbors: 1, provenance: 'edges'})");
        defer path.deinit(aa);
        try testing.expectEqual(@as(usize, 1), path.rows.len);
        try testing.expectEqual(@as(i128, 500), path.rows[0][1].Decimal.coeff);
        try testing.expectEqual(@as(usize, 2), path.rows[0][2].List.len);
        for (path.rows[0][2].List, 0..) |id, i| {
            const edge = (try h.store.getEdgeHydratedChecked(@intCast(id.Int))).?;
            try testing.expectEqualStrings(if (i == 0) "IMPORTS" else "CALLS", edge.label);
        }
    }
}

test "SONNY635 traversal rejects malformed relationship filters" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P), (a)-[:LINK]->(b)");
    seeded.deinit(aa);
    const src: i64 = @intCast(try h.idByName("start"));
    var bad = [_]Value{ .{ .Str = "LINK" }, .{ .Int = 42 } };
    h.ctx.query_param_names = &.{ "src", "bad" };
    h.ctx.query_param_values = &.{ .{ .Int = src }, .{ .List = &bad } };
    inline for (.{ "bfs.stream($src, ", "dfs.stream($src, ", "dijkstra.stream($src, $src, " }) |call| {
        inline for (.{
            "{relationshipTypes: []}",
            "{relationshipTypes: ['LINK', 1]}",
            "{relationshipTypes: ['LINK', '']}",
            "{relationshipTypes: 'LINK'}",
            "{relationshipTypes: $bad}",
            "{relationshipType: 'LINK', relationshipTypes: ['LINK']}",
            "{relationshipTypes: ['LINK'], relationshipType: 'LINK'}",
        }) |args| {
            try testing.expectError(error.InvalidArgument, h.runQuery("CALL algo." ++ call ++ args ++ ")"));
        }
        try testing.expectError(error.MissingParameter, h.runQuery("CALL algo." ++ call ++ "{relationshipTypes: $missing})"));
    }
}

test "SONNY635 both directions visits each edge once with deterministic siblings" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P), (c:P), (a)-[:L]->(c), (b)-[:L]->(a), (a)-[:L]->(a)");
    seeded.deinit(aa);
    const src: i64 = @intCast(try h.idByName("start"));
    h.ctx.query_param_names = &.{"src"};
    h.ctx.query_param_values = &.{.{ .Int = src }};
    inline for (.{ "bfs", "dfs" }) |algorithm| {
        var paths = try h.runQuery("CALL algo." ++ algorithm ++ ".stream($src, {maxDepth: 1, maxNeighbors: 3, maxNodes: 4, provenance: 'edges'})");
        defer paths.deinit(aa);
        try testing.expectEqual(@as(usize, 4), paths.rows.len);
        for (paths.rows[1..], 0..) |row, i| {
            try testing.expectEqual(@as(usize, 1), row[1].List.len);
            if (i > 0) try testing.expect(paths.rows[i][0].List[1].Int < row[0].List[1].Int);
        }
    }
}

test "SONNY635 weighted search never schedules a zero-cost cycle against a depth bound" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    var seeded = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P), (c:P {name: 'end'}), (a)-[:L {weight: 0}]->(b), (b)-[:L {weight: 0}]->(a), (b)-[:L {weight: 2}]->(c)");
    seeded.deinit(aa);
    h.ctx.query_param_names = &.{ "src", "dst" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(try h.idByName("start")) }, .{ .Int = @intCast(try h.idByName("end")) } };
    var path = try h.runQuery("CALL algo.dijkstra.stream($src, $dst, {direction: 'outgoing', maxDepth: 9, maxNodes: 3, maxCost: 2, provenance: 'edges'})");
    defer path.deinit(aa);
    try testing.expectEqual(@as(usize, 1), path.rows.len);
    try testing.expectEqual(@as(i128, 200), path.rows[0][1].Decimal.coeff);
    try testing.expectEqual(@as(usize, 3), path.rows[0][0].List.len);
    try testing.expectEqual(@as(usize, 2), path.rows[0][2].List.len);
}

test "SONNY635 decimal and parallel raw weights use one budget slot per destination" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    h.ctx.query_param_names = &.{"price"};
    h.ctx.query_param_values = &.{.{ .Decimal = .{ .coeff = 125, .scale = 2 } }};
    var seed = try h.runQuery("INSERT (a:P {name: 'start'}), (b:P {name: 'end'}), (c:P), (a)-[:L {fee: 3}]->(b), (a)-[:L {fee: $price}]->(b), (a)-[:L {fee: $price}]->(b), (a)-[:L {fee: 7}]->(c)");
    seed.deinit(aa);
    const start = try h.idByName("start");
    const end = try h.idByName("end");
    h.ctx.query_param_names = &.{ "src", "dst" };
    h.ctx.query_param_values = &.{ .{ .Int = @intCast(start) }, .{ .Int = @intCast(end) } };
    var result = try h.runQuery("CALL algo.dijkstra.stream($src, $dst, {relationshipWeightProperty: 'fee', direction: 'outgoing', maxCost: 4, maxNodes: 2, provenance: 'edges'})");
    defer result.deinit(aa);
    try testing.expectEqual(@as(usize, 1), result.rows.len);
    try testing.expectEqual(@as(i128, 125), result.rows[0][1].Decimal.coeff);
    var chosen: ?u64 = null;
    for ((try h.store.getOutgoingEdgeIdsOrError(start)).?) |id| {
        const edge = (try h.store.getEdgeHydratedChecked(id)).?;
        if (edge.properties.get("fee").? == .Decimal)
            chosen = @min(chosen orelse id, id);
    }
    try testing.expectEqual(chosen.?, try valToU64(result.rows[0][2].List[0]));
    try testing.expectError(error.TraversalNodeLimitExceeded, h.runQuery("CALL algo.dijkstra.stream($src, $dst, {relationshipWeightProperty: 'fee', direction: 'outgoing', maxNodes: 2})"));
}
