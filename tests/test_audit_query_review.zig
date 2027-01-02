// Review of audit round 1: parenthesised operands (C1), streamed
// variable-length paths (I1), the walk limits (I2), per-pattern path modes
// (I3) and the read budget on CALL (I4).
//
// ISO/IEC 39075:2024 16.3: a <path pattern prefix> belongs to one path
// pattern, and follows its path variable declaration.
//
// CANARY: REQ=REQ-AUDIT-QUERY-REVIEW; FEATURE="QueryReview"; ASPECT=AuditRegression; STATUS=TESTED; TEST=tests/test_audit_query_review.zig; OWNER=execution; UPDATED=2026-12-22

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const harness = @import("read_semantics_batch_harness.zig");

const Case = harness.Case;
const named = @import("audit_column_names_table.zig").names;
const read_budget = geode.read_budget;

test "C1: ORDER BY and paging stay on a parenthesised query" {
    try harness.inEveryMode("C1", &[_]Case{
        .{ .q = "CREATE (:O {v: 3, w: 1})" },
        .{ .q = "CREATE (:O {v: 1, w: 3})" },
        .{ .q = "CREATE (:O {v: 2, w: 2})" },
        .{ .q = "(MATCH (n:O) RETURN n.v AS x ORDER BY n.v LIMIT 1) UNION ALL RETURN 9 AS x", .want = &.{ "1", "9" }, .ordered = true },
        .{ .q = "(MATCH (n:O) RETURN n.v AS x ORDER BY n.v DESC LIMIT 1) UNION ALL RETURN 9 AS x", .want = &.{ "3", "9" }, .ordered = true },
        .{ .q = "(MATCH (n:O) RETURN n.v AS x ORDER BY n.w LIMIT 1) UNION ALL RETURN 9 AS x", .want = &.{ "3", "9" }, .ordered = true },
        .{ .q = "(MATCH (n:O) RETURN n.v AS x ORDER BY n.v OFFSET 1 LIMIT 1) UNION ALL RETURN 9 AS x", .want = &.{ "2", "9" }, .ordered = true },
        .{ .q = "(MATCH (n:O) RETURN n.v AS x ORDER BY nosuch) UNION ALL RETURN 9 AS x", .err = error.VariableNotInScope },
        .{ .q = "(RETURN 1 AS x UNION ALL RETURN 2 AS x ORDER BY nosuch) UNION ALL RETURN 9 AS x", .err = error.VariableNotInScope },
    });
}

test "a parenthesised right operand" {
    try harness.inEveryMode("right operand", &[_]Case{
        .{ .q = "CREATE (:O {v: 3})" },
        .{ .q = "CREATE (:O {v: 1})" },
        .{ .q = "RETURN 9 AS x UNION ALL (RETURN 1 AS x)", .want = &.{ "9", "1" }, .ordered = true },
        .{ .q = "RETURN 9 AS x UNION ALL (MATCH (n:O) RETURN n.v AS x ORDER BY n.v LIMIT 1)", .want = &.{ "9", "1" }, .ordered = true },
        .{ .q = "RETURN 9 AS x UNION ALL (MATCH (n:O) RETURN n.v AS x ORDER BY n.v DESC LIMIT 1) UNION ALL RETURN 0 AS x", .want = &.{ "9", "3", "0" }, .ordered = true },
    });
}

// A complete digraph on 9 nodes: far more paths than the walk may queue.
const complete_graph = [_]Case{
    .{ .q = "FOR i IN range(1, 10) CREATE (:K {i: i})" },
    .{ .q = "MATCH (a:K), (b:K) WHERE a.i <> b.i CREATE (a)-[:T]->(b)", .want = &.{"0, 72"} },
};

const three_ones = [_][]const u8{ "1", "1", "1" };

test "I1: a LIMIT or EXISTS answers without walking every path" {
    // Far fewer expansions than the graph's paths: only a streamed walk
    // answers.
    read_budget.setWalkExpansionsForTest(10_000);
    defer read_budget.setWalkExpansionsForTest(0);
    try harness.inEveryMode("I1", &(complete_graph ++ [_]Case{
        .{ .q = "MATCH ACYCLIC (a:K {i: 1})-[:T*1..8]->(x) RETURN 1 AS c LIMIT 3", .want = &three_ones },
        .{ .q = "MATCH TRAIL (a:K {i: 1})-[:T*1..8]->(x) RETURN 1 AS c LIMIT 3", .want = &three_ones },
        .{ .q = "MATCH (a:K {i: 1})-[:T*1..8]->(x)-[:T]->(y) RETURN 1 AS c LIMIT 3", .want = &three_ones },
        .{ .q = "MATCH (a:K {i: 1}) MATCH (a)-[:T*1..8]->(x) RETURN 1 AS c LIMIT 3", .want = &three_ones },
        .{ .q = "MATCH (a:K {i: 1}) OPTIONAL MATCH (a)-[:T*1..8]->(x) RETURN 1 AS c LIMIT 3", .want = &three_ones },
        .{ .q = "MATCH (a:K {i: 1}) WHERE EXISTS { MATCH (a)-[:T*1..8]->(x) } RETURN a.i AS i", .want = &.{"1"} },
    }));
}

test "I2: a hub with many leaf neighbours is walked" {
    try harness.inEveryMode("I2", &[_]Case{
        .{ .q = "CREATE (:Hub)" },
        .{ .q = "FOR i IN range(1, 5200) CREATE (:Leaf {i: i})" },
        .{ .q = "MATCH (h:Hub), (l:Leaf) CREATE (h)-[:H]->(l)", .want = &.{"0, 5199"} },
        .{ .q = "MATCH (h:Hub)-[:H*1..2]->(x) RETURN count(*) AS c", .want = &.{"5199"} },
        .{ .q = "MATCH ACYCLIC (h:Hub)-[:H*1..2]->(x) RETURN count(*) AS c", .want = &.{"5199"} },
    });
}

test "I3: each path pattern has its own mode" {
    // A triangle 1->2->3->1.
    try harness.inEveryMode("I3", &[_]Case{
        .{ .q = "FOR i IN range(1, 4) CREATE (:Tri {i: i})" },
        .{ .q = "MATCH (a:Tri), (b:Tri) WHERE b.i = a.i + 1 CREATE (a)-[:TR]->(b)", .want = &.{"0, 2"} },
        .{ .q = "MATCH (a:Tri {i: 3}), (b:Tri {i: 1}) CREATE (a)-[:TR]->(b)", .want = &.{"0, 1"} },
        .{ .q = "MATCH TRAIL (a:Tri)-[:TR*1..3]->(b) RETURN count(*) AS c", .want = &.{"9"} },
        .{ .q = "MATCH (a:Tri) MATCH TRAIL (a)-[:TR*1..3]->(b) RETURN count(*) AS c", .want = &.{"9"} },
        .{ .q = "MATCH (a:Tri {i: 1}), TRAIL (a)-[:TR*1..3]->(b) RETURN count(*) AS c", .want = &.{"3"} },
        .{ .q = "MATCH TRAIL (a:Tri {i: 1})-[:TR]->(z) MATCH (a)-[:TR*1..3]->(b) RETURN count(*) AS c", .want = &.{"2"} },
        .{ .q = "MATCH ACYCLIC (a:Tri {i: 1})-[:TR]->(b), (c)-[:TR]->(d)-[:TR]->(e)-[:TR]->(c) RETURN count(*) AS c", .want = &.{"3"} },
        .{ .q = "MATCH (a:Tri {i: 1})-[:TR]->(b), ACYCLIC (a)-[:TR]->()-[:TR]->()-[:TR]->(f) RETURN count(*) AS c", .want = &.{"0"} },
        .{ .q = "MATCH p = ACYCLIC (a:Tri {i: 1})-[:TR*1..3]->(b) RETURN count(*) AS c", .want = &.{"2"} },
        .{ .q = "MATCH p = TRAIL (a:Tri {i: 1})-[:TR*1..3]->(b) RETURN count(*) AS c", .want = &.{"3"} },
    });
}

fn run(allocator: std.mem.Allocator, query: []const u8) !geode.execution.ExecutionResult {
    var parsed = try geode.parseGql(query, allocator);
    defer parsed.deinit();
    const catalog = try geode.execution.ensureCatalogInstance(testing.allocator);
    const ctx = geode.execution.ExecutionContext{ .catalog = catalog };
    return geode.execution.executeStatementWithContext(allocator, parsed.program.statements[0], ctx);
}

test "I4: a read-only procedure is charged to the read budget" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    defer geode.execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    _ = try run(arena.allocator(), "FOR i IN range(1, 50) CREATE (:Pg {i: i})");
    read_budget.setBudgetBytesForTest(64);
    defer read_budget.setBudgetBytesForTest(0);
    for ([_][]const u8{ "CALL db.labels()", "CALL algo.pagerank.stream()" }) |query| {
        testing.expectError(error.ReadQueryBudgetExceeded, run(arena.allocator(), query)) catch |err| {
            std.debug.print("not charged: {s}\n", .{query});
            return err;
        };
    }
}

test "a write statement that passes a walk limit leaves nothing written" {
    read_budget.setWalkExpansionsForTest(10_000);
    defer read_budget.setWalkExpansionsForTest(0);
    try harness.inEveryMode("rollback", &(complete_graph ++ [_]Case{
        // The first record is answered and written before the second passes
        // the limit.
        .{ .q = "CREATE (:Pw {i: 0})" },
        .{ .q = "MATCH (k:K {i: 1}) CREATE (:Pw {i: 1})-[:T]->(k)", .want = &.{"1, 1"} },
        .{ .q = "MATCH (p:Pw) SET p.c = COUNT { MATCH (p)-[:T*1..8]->(x) }", .err = error.ReadQueryBudgetExceeded },
        .{ .q = "MATCH (p:Pw) WHERE p.c IS NOT NULL RETURN count(p) AS c", .want = &.{"0"} },
        .{ .q = "MATCH (a:K {i: 1})-[:T*1..8]->(x) SET x.seen = 1", .err = error.ReadQueryBudgetExceeded },
        .{ .q = "MATCH (k:K) WHERE k.seen = 1 RETURN count(k) AS c", .want = &.{"0"} },
    }));
}

test "PS-6: a DELETE statement removes each element of a repeated binding once" {
    try harness.inEveryMode("PS-6 DELETE", &[_]Case{
        .{ .q = "FOR i IN range(1, 201) CREATE (:Dl {i: i})" },
        .{ .q = "FOR i IN range(1, 101) CREATE (:Dm {i: i})" },
        .{ .q = "MATCH (a:Dl), (b:Dm) CREATE (a)-[:DR]->(b)", .want = &.{"0, 20000"} },
        .{ .q = "MATCH (a:Dl)-[r:DR]->(b:Dm) DETACH DELETE a, r, b" },
        .{ .q = "MATCH (n:Dl) RETURN count(n) AS c", .want = &.{"0"} },
        .{ .q = "MATCH (n:Dm) RETURN count(n) AS c", .want = &.{"0"} },
    });
}

fn cancelAfter(flag: *std.atomic.Value(bool), ms: i64) void {
    std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(ms), .awake) catch {};
    flag.store(true, .release);
}

/// Fails an allocation past `limit`, so that a statement whose memory grows
/// with the combinations it reads fails instead of taking the machine's.
const Capped = struct {
    limit: usize,
    used: std.atomic.Value(usize) = .init(0),

    fn allocator(self: *Capped) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn take(self: *Capped, n: usize) bool {
        if (self.used.fetchAdd(n, .monotonic) + n <= self.limit) return true;
        _ = self.used.fetchSub(n, .monotonic);
        return false;
    }

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Capped = @ptrCast(@alignCast(ctx));
        if (!self.take(len)) return null;
        return testing.allocator.rawAlloc(len, a, ra) orelse {
            _ = self.used.fetchSub(len, .monotonic);
            return null;
        };
    }

    // No growth in place: every change of size is an alloc and a free.
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *Capped = @ptrCast(@alignCast(ctx));
        _ = self.used.fetchSub(m.len, .monotonic);
        testing.allocator.rawFree(m, a, ra);
    }
};

// A million combinations, none of which passes.
// The WHERE builds a string for each: kept, that is some 300 MB.
const product = "MATCH (a:Cx), (c:Cx), (d:Cx) WHERE a.s || c.s || d.s = 'z' RETURN a.i AS i";
const product_nodes = "FOR i IN range(1, 101) CREATE (:Cx {i: i, s: '" ++ ("x" ** 64) ++ "'})";

test "a comma pattern's WHERE holds nothing for the combinations it rejects" {
    var capped = Capped{ .limit = 64 * 1024 * 1024 };
    var arena = std.heap.ArenaAllocator.init(capped.allocator());
    defer arena.deinit();
    defer geode.execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    _ = try run(arena.allocator(), product_nodes);
    const result = try run(arena.allocator(), product);
    try testing.expectEqual(@as(usize, 0), result.rows.len);
}

test "a cancel raised while a set operation runs ends it" {
    var capped = Capped{ .limit = 512 * 1024 * 1024 };
    var arena = std.heap.ArenaAllocator.init(capped.allocator());
    defer arena.deinit();
    defer geode.execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    _ = try run(arena.allocator(), product_nodes);
    var flag = std.atomic.Value(bool).init(false);
    read_budget.setStreamCancelSource(&flag);
    defer read_budget.setStreamCancelSource(null);
    const thread = try std.Thread.spawn(.{}, cancelAfter, .{ &flag, 50 });
    defer thread.join();
    // Unless cancelled it ends by itself, with no error.
    try testing.expectError(error.ReadQueryCancelled, run(arena.allocator(), product ++ " UNION " ++ product));
}

test "set operators take operands without a pattern" {
    const one = "RETURN 1 AS x";
    const two = "RETURN 2 AS x";
    const none = "MATCH (n:NoSuch) RETURN n.x AS x";
    const nul = "RETURN NULL AS x";
    try harness.inEveryMode("literal operands", &[_]Case{
        .{ .q = one ++ " INTERSECT " ++ one, .want = &.{"1"} },
        .{ .q = one ++ " INTERSECT ALL " ++ one, .want = &.{"1"} },
        .{ .q = one ++ " INTERSECT DISTINCT " ++ two, .want = &.{} },
        .{ .q = one ++ " EXCEPT " ++ two, .want = &.{"1"} },
        .{ .q = one ++ " EXCEPT ALL " ++ one, .want = &.{} },
        .{ .q = one ++ " EXCEPT DISTINCT " ++ two, .want = &.{"1"} },
        .{ .q = one ++ " INTERSECT " ++ one ++ " INTERSECT " ++ one, .want = &.{"1"} },
        .{ .q = one ++ " EXCEPT " ++ two ++ " EXCEPT " ++ one, .want = &.{} },
        .{ .q = "(" ++ one ++ ") INTERSECT (" ++ one ++ ")", .want = &.{"1"} },
        .{ .q = "(" ++ one ++ " EXCEPT " ++ two ++ ") INTERSECT " ++ one, .want = &.{"1"} },
        .{ .q = none ++ " INTERSECT " ++ one, .want = &.{} },
        .{ .q = one ++ " EXCEPT " ++ none, .want = &.{"1"} },
        .{ .q = none ++ " EXCEPT " ++ one, .want = &.{} },
        .{ .q = nul ++ " INTERSECT " ++ nul, .want = &.{"null"} },
        .{ .q = nul ++ " EXCEPT " ++ nul, .want = &.{} },
    });
}

test "a LIMIT near the walk limit is answered and one past the graph's paths is not" {
    read_budget.setWalkExpansionsForTest(10_000);
    defer read_budget.setWalkExpansionsForTest(0);
    try harness.inEveryMode("LIMIT near the limit", &(complete_graph ++ [_]Case{
        .{ .q = "MATCH (a:K {i: 1})-[:T*1..8]->(x) RETURN 1 AS c LIMIT 9000", .want = &(.{"1"} ** 9000) },
        .{ .q = "MATCH (a:K {i: 1})-[:T*1..8]->(x) RETURN 1 AS c LIMIT 100000", .err = error.ReadQueryBudgetExceeded },
    }));
}

test "a column is named after its expression on every executor" {
    var cases: [named.len]Case = undefined;
    for (named, &cases) |n, *c| c.* = .{ .q = n.q, .columns = n.columns, .any_rows = true };
    try harness.inEveryMode("column names", &cases);
}

test "set operands combine by column name, whichever executor runs them" {
    try harness.inEveryMode("set operand names", &[_]Case{
        .{ .q = "FOR i IN range(1, 4) CREATE (:O {v: i})" },
        .{ .q = "MATCH (n:O {v: 1}), (m:O {v: 2}) CREATE (n)-[:E]->(m)", .any_rows = true },
        .{ .q = "MATCH (n:O) RETURN count(n) UNION ALL MATCH (n:O)-[:E]->(m) RETURN count(n)", .want = &.{ "3", "1" }, .columns = &.{"count(n)"}, .ordered = true },
        .{ .q = "MATCH (n:O) RETURN sum(n.v) UNION ALL MATCH (n:O) WHERE n.v > 1 RETURN sum(n.v)", .want = &.{ "6", "5" }, .ordered = true },
        .{ .q = "MATCH (n:O {v: 1}), (m:O {v: 2}) RETURN n.v, m.v UNION ALL MATCH (n:O)-[:E]->(m) RETURN n.v, m.v", .want = &.{ "1, 2", "1, 2" }, .columns = &.{ "n.v", "m.v" } },
        .{ .q = "RETURN 1 AS a, 2 AS b UNION ALL RETURN 3 AS b, 4 AS a", .want = &.{ "1, 2", "4, 3" }, .columns = &.{ "a", "b" }, .ordered = true },
        .{ .q = "MATCH (n:O) RETURN count(n) UNION ALL MATCH (m:O) RETURN count(m)", .err = error.UnionColumnNameMismatch },
        .{ .q = "RETURN upper('a') UNION ALL RETURN lower('a')", .err = error.UnionColumnNameMismatch },
    });
}

test "a cancelled statement ends every graph algorithm" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    defer geode.execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    _ = try run(arena.allocator(), "FOR i IN range(1, 6) CREATE (:Ga {i: i})");
    _ = try run(arena.allocator(), "MATCH (a:Ga), (b:Ga) WHERE a.i < b.i CREATE (a)-[:T]->(b)");
    var flag = std.atomic.Value(bool).init(true);
    read_budget.setStreamCancelSource(&flag);
    defer read_budget.setStreamCancelSource(null);
    var missed: usize = 0;
    for ([_][]const u8{
        "algo.degreecentrality.stream", "algo.betweennesscentrality.stream", "algo.closenesscentrality.stream",
        "biconnectedcomponents",        "algo.scc.stream",                   "algo.graphdensity",
        "algo.graphdiameter",           "algo.meandistance",                 "algo.globalclustering",
        "algo.katz.stream",             "algo.hits.stream",                  "algo.trianglecount",
        "algo.localclustering",         "algo.kcore.stream",                 "algo.kshell.stream",
        "algo.bfs.stream",              "algo.dfs.stream",                   "algo.dijkstra.stream",
    }) |name| {
        const args: []const u8 = if (std.mem.indexOf(u8, name, "dijkstra") != null) "1, 2" else if (std.mem.indexOf(u8, name, "bfs") != null or std.mem.indexOf(u8, name, "dfs") != null) "1" else "";
        const q = try std.fmt.allocPrint(arena.allocator(), "CALL {s}({s})", .{ name, args });
        if (run(arena.allocator(), q)) |_| {
            std.debug.print("ran to the end: {s}\n", .{q});
            missed += 1;
        } else |err| if (err != error.ReadQueryCancelled) {
            std.debug.print("{s}: {s}\n", .{ q, @errorName(err) });
            missed += 1;
        }
    }
    for ([_][]const u8{
        "RETURN COUNT { MATCH (a:Ga)-[:T]->() }",
        "RETURN EXISTS { MATCH (a:Ga)-[:T]->()-[:T]->(z) WHERE z.i < 0 }",
        "RETURN COUNT { MATCH (a:Ga)-[:T*1..3]->() }",
    }) |q| {
        if (run(arena.allocator(), q)) |_| {
            std.debug.print("ran to the end: {s}\n", .{q});
            missed += 1;
        } else |err| if (err != error.ReadQueryCancelled) {
            std.debug.print("{s}: {s}\n", .{ q, @errorName(err) });
            missed += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), missed);
}

test "each operand of a set operation has its own ORDER BY and page" {
    try harness.inEveryMode("operand windows", &[_]Case{
        .{ .q = "MATCH (n:Z) RETURN n.k AS x ORDER BY x DESC LIMIT 1 UNION ALL RETURN 100 AS x", .want = &.{ "7", "100" } },
        .{ .q = "MATCH (n:Z) RETURN n.k AS x ORDER BY x OFFSET 7 UNION ALL RETURN 100 AS x", .want = &.{ "7", "100" } },
        .{ .q = "RETURN 100 AS x UNION ALL MATCH (n:Z) RETURN n.k AS x ORDER BY x DESC LIMIT 2 UNION ALL RETURN 101 AS x", .want = &.{ "100", "7", "6", "101" } },
        // The clauses after the last operand order and page the result.
        .{ .q = "RETURN 2 AS x UNION RETURN 1 AS x ORDER BY x", .want = &.{ "1", "2" }, .ordered = true },
    });
}

test "RETURN * returns every variable of the MATCH" {
    try harness.inEveryMode("star", &[_]Case{
        .{ .q = "MATCH (n:Z {k: 1}) RETURN *", .want = &.{}, .columns = &.{"n"}, .any_rows = true },
        .{ .q = "MATCH (a:Q {k: 0})-[r:S]->(b) RETURN *", .want = &.{}, .columns = &.{ "a", "r", "b" }, .any_rows = true },
        .{ .q = "MATCH (n:Z {k: 1}) WITH n.g AS g RETURN *", .want = &.{"0"}, .columns = &.{"g"} },
    });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    defer geode.execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    _ = try run(arena.allocator(), "CREATE (:St {v: 1})");
    const result = try run(arena.allocator(), "MATCH (n:St {v: 1}) RETURN *");
    try testing.expectEqual(@as(usize, 1), result.rows.len);
    try testing.expectEqual(@as(usize, 1), result.rows[0].len);
    try testing.expect(result.rows[0][0] == .Node);
}

test "a path search that finds no path has no row, and null after OPTIONAL MATCH" {
    try harness.inEveryMode("no path", &[_]Case{
        .{ .q = "MATCH p = shortestPath((a:Q {k: 0})-[:S*]->(b:Q {k: 3})) RETURN p", .want = &.{} },
        .{ .q = "MATCH p = allShortestPaths((a:Q {k: 0})-[:S*]->(b:Q {k: 3})) RETURN p", .want = &.{} },
        .{ .q = "MATCH p = shortestPath((a:Q {k: 0})-[:S*]->(b:Q {k: 3})) RETURN count(*)", .want = &.{"0"} },
        .{ .q = "MATCH p = allShortestPaths((a:Q {k: 0})-[:S*]->(b:Q {k: 3})) RETURN count(p)", .want = &.{"0"} },
        .{ .q = "MATCH p = shortestPath((a:Q {k: 0})-[:S*]->(b:Q {k: 3})) WITH p RETURN count(*)", .want = &.{"0"} },
        .{ .q = "MATCH p = shortestPath((a:Q {k: 0})-[:S*]->(b:Q {k: 3})) WITH p RETURN p", .want = &.{} },
        .{ .q = "OPTIONAL MATCH p = shortestPath((a:Q {k: 0})-[:S*]->(b:Q {k: 3})) RETURN p", .want = &.{"null"} },
        .{ .q = "OPTIONAL MATCH p = allShortestPaths((a:Q {k: 0})-[:S*]->(b:Q {k: 3})) RETURN p", .want = &.{"null"} },
        .{ .q = "OPTIONAL MATCH p = shortestPath((a:Q {k: 0})-[:S*]->(b:Q {k: 3})) RETURN count(*), count(p)", .want = &.{"1, 0"} },
        .{ .q = "OPTIONAL MATCH p = shortestPath((a:Q {k: 0})-[:S*]->(b:Q {k: 1})) WHERE a.k < 0 RETURN p", .want = &.{"null"} },
        .{ .q = "OPTIONAL MATCH p = shortestPath((a:Q {k: 0})-[:S*]->(b:Q {k: 1})) WHERE a.k = 0 RETURN b.k", .want = &.{"1"} },
    });
}

test "a shortestPath's relationship map holds on the path, and reads parameters beside a path p" {
    const head = "MATCH p = shortestPath((a:Q {k: 1})-[:R*1..3 {w: ";
    const tail = "}]->(b:X)) RETURN b.k";
    try harness.inEveryMode("shortest map", &[_]Case{
        .{ .q = head ++ "1" ++ tail, .want = &.{"1"} },
        .{ .q = head ++ "2" ++ tail, .want = &.{} },
        .{ .q = head ++ "NULL" ++ tail, .want = &.{} },
        .{ .q = head ++ "a.k" ++ tail, .want = &.{"1"} },
        // `b` is the end the walk looks for.
        .{ .q = head ++ "b.k" ++ tail, .err = error.UnsupportedShortestPathMap },
        .{ .q = head ++ "$p" ++ tail, .want = &.{"1"}, .params = &.{.{ .name = "p", .value = .{ .Int = 1 } }} },
        .{ .q = head ++ "$p" ++ tail, .want = &.{}, .params = &.{.{ .name = "p", .value = .{ .Int = 2 } }} },
        .{ .q = "MATCH (a:Q {k: 1}), (b:X {k: 1}) WHERE shortestPath((a)-[:R*1..3 {w: 2}]->(b)) IS NULL RETURN a.k", .want = &.{"1"} },
        .{ .q = "MATCH (a:Q {k: 1}), (b:X {k: 1}) WHERE shortestPath((a)-[:R*1..3 {w: b.k}]->(b)) IS NULL RETURN a.k", .want = &.{} },
    });
}

test "a property map or WHERE that fails, fails the statement with a hop as without one" {
    try harness.inEveryMode("map errors", &[_]Case{
        .{ .q = "MATCH (m:Q {k: 1 / (m.k - m.k)}) RETURN m.k", .err = error.DivisionByZero },
        .{ .q = "MATCH (a:Q {k: 1})-[:R]->(m:X {k: 1 / (a.k - a.k)}) RETURN m.k", .err = error.DivisionByZero },
        .{ .q = "MATCH (a:Q {k: 1})-[:R]->(m:X) WHERE 1 / (a.k - a.k) = 0 RETURN m.k", .err = error.DivisionByZero },
        .{ .q = "MATCH (a:Q {k: 1})-[:R]->(m:X {k: a['k']}) RETURN m.k", .err = error.TypeMismatch },
        .{ .q = "MATCH (a:Y {k: 1})-[:R]->(:Q)-[:R]->(m:X {k: 1 / (a.k - a.k)}) RETURN m.k", .err = error.DivisionByZero },
    });
}

test "a shortestPath's WHERE filters the path" {
    try harness.inEveryMode("shortest where", &[_]Case{
        .{ .q = "MATCH p = shortestPath((a:Q {k: 0})-[:S*]->(b:Q {k: 1})) WHERE a.k < 0 RETURN a.k", .want = &.{} },
        .{ .q = "MATCH p = shortestPath((a:Q {k: 0})-[:S*]->(b:Q {k: 1})) WHERE a.k = 0 RETURN a.k, b.k", .want = &.{"0, 1"} },
    });
}

test "an undirected self-loop is one match under every path mode" {
    try harness.inEveryMode("self-loop", &[_]Case{
        .{ .q = "MATCH (a:Q {k: 3})-[:S]-(b) RETURN b.k", .want = &.{"3"} },
        // A bare quantified pattern is ACYCLIC: a self-loop repeats its node.
        .{ .q = "MATCH (a:Q {k: 3})-[:S*1..1]-(b) RETURN b.k", .want = &.{} },
        .{ .q = "MATCH WALK (a:Q {k: 3})-[:S]-(b) RETURN b.k", .want = &.{"3"} },
        .{ .q = "MATCH TRAIL (a:Q {k: 3})-[:S]-(b) RETURN b.k", .want = &.{"3"} },
        .{ .q = "MATCH WALK (a:Q {k: 3})-[:S*1..1]-(b) RETURN b.k", .want = &.{"3"} },
        .{ .q = "MATCH SIMPLE (a:Q {k: 3})-[:S*1..1]-(b) RETURN b.k", .want = &.{"3"} },
        .{ .q = "MATCH (a:Q {k: 3}) RETURN COUNT { MATCH WALK (a)-[:S]-() }", .want = &.{"1"} },
        // The joins that read a hop's two adjacency lists themselves.
        .{ .q = "MATCH TRAIL (a:Q {k: 3})-[:S]-(b), (c:Z {k: 1}) RETURN b.k", .want = &.{"3"} },
        .{ .q = "MATCH TRAIL (a)-[:S]-(b:Q {k: 3}) RETURN a.k", .want = &.{"3"} },
    });
}

test "the walk limits add up over the statement's start nodes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    defer geode.execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    _ = try run(arena.allocator(), "FOR i IN range(1, 7) CREATE (:Wk {i: i})");
    _ = try run(arena.allocator(), "MATCH (a:Wk), (b:Wk) WHERE a.i <> b.i CREATE (a)-[:T]->(b)");
    read_budget.setWalkExpansionsForTest(100);
    defer read_budget.setWalkExpansionsForTest(0);
    // 26 expansions from each of the six nodes.
    _ = try run(arena.allocator(), "MATCH (a:Wk {i: 1})-[:T*1..3]->(b) RETURN count(*)");
    try testing.expectError(error.ReadQueryBudgetExceeded, run(arena.allocator(), "MATCH (a:Wk)-[:T*1..3]->(b) RETURN count(*)"));
    // The next statement starts from nothing.
    _ = try run(arena.allocator(), "MATCH (a:Wk {i: 2})-[:T*1..3]->(b) RETURN count(*)");
}

// CANARY: REQ=REQ-AUDIT-QUERY-ENGINE; FEATURE="SubqueryErrors"; ASPECT=NeverSwallowed; STATUS=TESTED; TEST=tests/test_audit_query_review.zig; OWNER=eval; UPDATED=2026-12-22
/// Statements whose pattern predicate evaluates `bad`, which fails.
fn failingSubqueries(comptime bad: []const u8, comptime err: anyerror) [6]Case {
    return .{
        .{ .q = "MATCH (a:Z {k: 1}) WHERE EXISTS { MATCH (b:Q) WHERE " ++ bad ++ " } RETURN a.k", .want = &.{}, .err = err },
        .{ .q = "MATCH (a:Z {k: 1}) WHERE NOT EXISTS { MATCH (b:Q) WHERE " ++ bad ++ " } RETURN a.k", .want = &.{}, .err = err },
        .{ .q = "MATCH (a:Z {k: 1}) WHERE NOT EXISTS { MATCH (b:Q) WHERE EXISTS { MATCH (c:X) WHERE " ++ bad ++ " } } RETURN a.k", .want = &.{}, .err = err },
        .{ .q = "MATCH (a:Z {k: 1}) RETURN COUNT { MATCH (b:Q) WHERE " ++ bad ++ " }", .want = &.{}, .err = err },
        .{ .q = "MATCH (a:Z {k: 1}) RETURN EXISTS { MATCH (b:Q) WHERE " ++ bad ++ " }", .want = &.{}, .err = err },
        // One row: there is nothing to compare, and the key still fails.
        .{ .q = "MATCH (a:Z {k: 1}) RETURN a.k ORDER BY CASE WHEN " ++ bad ++ " THEN 1 ELSE 2 END", .want = &.{}, .err = err },
    };
}

test "a wrong argument in EXISTS, COUNT or ORDER BY fails the statement" {
    try harness.inEveryMode("wrong argument", &failingSubqueries("1 / 0 > 0", error.DivisionByZero));
    try harness.inEveryMode("bad cast", &failingSubqueries("CAST('x' AS INTEGER) > 0", error.InvalidCast));
}

test "a refused read or a storage failure in EXISTS, COUNT or ORDER BY fails the statement" {
    defer geode.eval.test_force_limit_error = null;
    const forced = "'__sonny3316_limit__' || 'a' = 'z'";
    geode.eval.test_force_limit_error = error.SearchNotPermitted;
    try harness.inEveryMode("refused", &failingSubqueries(forced, error.SearchNotPermitted));
    geode.eval.test_force_limit_error = error.StorageReadFailed;
    try harness.inEveryMode("storage", &failingSubqueries(forced, error.StorageReadFailed));
}

test "an aggregate argument or a member read that fails is not NULL" {
    try harness.inEveryMode("aggregate argument", &[_]Case{
        .{ .q = "MATCH (n:Z) RETURN sum(CAST('x' AS INTEGER))", .want = &.{}, .err = error.InvalidCast },
        .{ .q = "MATCH (n:Z) RETURN count(1 / 0)", .want = &.{}, .err = error.DivisionByZero },
        .{ .q = "MATCH (n:Z) RETURN n.g, max(1 / 0) GROUP BY n.g", .want = &.{}, .err = error.DivisionByZero },
    });
}

// The group aggregation itself: statements reach it only for some shapes,
// and it read an argument that failed as NULL.
test "a sum fails when its argument does" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var parsed = try geode.parseGql("RETURN sum(1 / 0 + n.k)", a);
    defer parsed.deinit();
    // The argument fails before anything reads the node.
    var node: geode.graph_store.Node = undefined;
    var nodes = [_]*geode.graph_store.Node{&node};
    for (parsed.program.statements[0].Query.ret.items) |item| {
        try testing.expectError(error.DivisionByZero, geode.execution.evaluateGroupAggregation(a, item.expr, &nodes));
    }
}

test "a literal that does not parse is an error, not NULL" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const env = geode.eval.Env{ .names = &.{}, .values = &.{}, .allocator = arena.allocator() };
    const bad = [_]geode.ast.Expr{
        .{ .UuidLit = "zz" },
    };
    for (bad) |expr| {
        if (geode.eval.evalExpr(arena.allocator(), expr, env)) |value| {
            std.debug.print("{s} read as {s}\n", .{ @tagName(expr), @tagName(value) });
            return error.TestExpectedError;
        } else |_| {}
    }
}

// ISO/IEC 39075:2024: a property the element does not have is the null value.
test "a property that is not there stays NULL" {
    try harness.inEveryMode("missing property", &[_]Case{
        .{ .q = "MATCH (n:Z {k: 1}) RETURN n.nope", .want = &.{"null"} },
        .{ .q = "MATCH (n:Z {k: 1}) RETURN nullif(n.nope, 1)", .want = &.{"null"} },
        .{ .q = "MATCH (n:Z) RETURN count(n.nope)", .want = &.{"0"} },
        .{ .q = "MATCH (n:Z {k: 1}) RETURN EXISTS { MATCH (b:Q) WHERE b.nope > 0 }", .want = &.{"false"} },
    });
}

// CANARY: REQ=REQ-AUDIT-QUERY-ENGINE; FEATURE="PathValues"; ASPECT=OneNodePath; STATUS=TESTED; TEST=tests/test_audit_query_review.zig; OWNER=engine; UPDATED=2026-12-22
test "a path of one node has length 0, one node and no relationships" {
    const shape = " RETURN length(p), size(nodes(p)), size(relationships(p))";
    try harness.inEveryMode("one-node path", &[_]Case{
        .{ .q = "MATCH p = (a:Z {k: 1})" ++ shape, .want = &.{"0, 1, 0"} },
        .{ .q = "MATCH p = (a:Z {k: 1})-[:S*0..3]->(b)" ++ shape, .want = &.{"0, 1, 0"} },
        .{ .q = "MATCH p = shortestPath((a:Q {k: 0})-[:S*0..]->(b:Q {k: 0}))" ++ shape, .want = &.{"0, 1, 0"} },
        .{ .q = "MATCH (a:Z {k: 1})-[:S*0..2]->(b) RETURN b.k", .want = &.{"1"} },
    });
}

test "an unaliased WITH item is read by its variable, property or function name" {
    try harness.inEveryMode("WITH names", &[_]Case{
        .{ .q = "CREATE (:W {k: 5})" },
        .{ .q = "MATCH (n:W) WITH count(n) RETURN count", .want = &.{"1"}, .columns = &.{"count"} },
        .{ .q = "MATCH (n:W) WITH count(n) RETURN *", .want = &.{"1"}, .columns = &.{"count"} },
        .{ .q = "MATCH (n:W) WITH n.k RETURN k", .want = &.{"5"}, .columns = &.{"k"} },
        .{ .q = "MATCH (n:W) WITH n.k, count(n) RETURN k, count", .want = &.{"5, 1"} },
        .{ .q = "MATCH (n:W) WITH n.k MATCH (m:W) RETURN k, m.k AS j", .want = &.{"5, 5"} },
        .{ .q = "CREATE (:W2 {k: 7})" },
        .{ .q = "WITH 2 AS x, 3 AS y RETURN x, y", .want = &.{"2, 3"} },
        // Two items of one name need AS.
        .{ .q = "MATCH (a:W), (b:W2) WITH a.k, b.k RETURN k", .err = error.UnexpectedToken },
        .{ .q = "MATCH (a:W) WITH count(a), count(a.k) RETURN count", .err = error.UnexpectedToken },
        .{ .q = "MATCH (a:W) WITH 1 AS x, a.k AS x RETURN x", .err = error.UnexpectedToken },
        .{ .q = "MATCH (a:W), (b:W2) WITH a.k AS i, b.k RETURN i, k", .want = &.{"5, 7"} },
    });
}

/// Run `q` to its end unless one of its polls after the first `checks` ends it.
fn expectPolls(seed: []const []const u8, q: []const u8, checks: u64) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    defer geode.execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    for (seed) |s| _ = try run(arena.allocator(), s);
    // A statement has polls only under a budget or a cancel source.
    var flag = std.atomic.Value(bool).init(false);
    read_budget.setStreamCancelSource(&flag);
    defer read_budget.setStreamCancelSource(null);
    read_budget.setCancelAfterChecksForTest(checks);
    defer read_budget.setCancelAfterChecksForTest(null);
    try testing.expectError(error.ReadQueryCancelled, run(arena.allocator(), q));
}

test "a FOR is cancelled while it expands" {
    try expectPolls(&.{}, "WITH 0 AS z FOR a IN range(0, 100) FOR b IN range(0, 100) RETURN count(*)", 500);
}

test "a list comprehension is cancelled while it runs" {
    try expectPolls(&.{}, "RETURN size([x IN range(0, 10000) | x + 1])", 500);
}

test "a core decomposition is cancelled among one node's relationships" {
    try expectPolls(&.{
        "CREATE (:Hub)",
        "CREATE (:Leaf)",
        "FOR i IN range(0, 40) CREATE (:Mult {i: i})",
        "MATCH (h:Hub), (l:Leaf), (m:Mult), (n:Mult) CREATE (h)-[:T]->(l)",
    }, "CALL algo.kcore.stream()", 1000);
}

/// Run `q` over `product_nodes` with 64 MiB: what it keeps for a match its
/// WHERE rejects would pass that many times over.
fn expectSmall(q: []const u8, want: []const u8) !void {
    var capped = Capped{ .limit = 64 * 1024 * 1024 };
    var arena = std.heap.ArenaAllocator.init(capped.allocator());
    defer arena.deinit();
    defer geode.execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    _ = try run(arena.allocator(), product_nodes);
    const result = try run(arena.allocator(), q);
    try testing.expectEqual(@as(usize, 1), result.rows.len);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings(want, try std.fmt.bufPrint(&buf, "{d}", .{result.rows[0][0].Int}));
}

const rejected = "MATCH (a:Cx), (c:Cx), (d:Cx) WHERE a.s || c.s || d.s = 'z'";

test "COUNT { } over a comma pattern holds nothing for the matches it rejects" {
    try expectSmall("RETURN COUNT { " ++ rejected ++ " }", "0");
}

test "EXISTS { } over a comma pattern holds nothing for the matches it rejects" {
    try expectSmall("RETURN CASE WHEN EXISTS { " ++ rejected ++ " } THEN 1 ELSE 0 END", "0");
}

test "a subquery's walk is charged for what it keeps, not for every path" {
    // Some 8,800 paths: charged each as a kept one, they pass this budget.
    read_budget.setBudgetBytesForTest(2 * 1024 * 1024);
    defer read_budget.setBudgetBytesForTest(0);
    try harness.inEveryMode("walk estimate", &(complete_graph ++ [_]Case{
        .{ .q = "MATCH (a:K {i: 1}) RETURN COUNT { MATCH (a)-[:T*1..5]->(x) WHERE x.i < 0 }", .want = &.{"0"} },
    }));
}

test "a path variable inside a subquery, or of a later MATCH, is bound" {
    try harness.inEveryMode("later path", &[_]Case{
        .{ .q = "CREATE (:Zp {k: 1})" },
        .{ .q = "CREATE (:Zp {k: 2})" },
        .{ .q = "CREATE (:Qp {k: 0})" },
        .{ .q = "CREATE (:Qp {k: 3})" },
        .{ .q = "MATCH (z:Zp {k: 1}) MATCH p = (n:Qp {k: 0}) RETURN length(p)", .want = &.{"0"} },
        .{ .q = "MATCH (z:Zp) MATCH p = (z) RETURN z.k, length(p)", .want = &.{ "1, 0", "2, 0" } },
        .{ .q = "MATCH (z:Zp {k: 1}) MATCH p = (z) RETURN z.k, size(nodes(p))", .want = &.{"1, 1"} },
        .{ .q = "RETURN COUNT { MATCH p = (n:Qp) WHERE length(p) = 0 }", .want = &.{"2"} },
        .{ .q = "RETURN EXISTS { MATCH p = (n:Qp) WHERE length(p) = 0 }", .want = &.{"true"} },
        .{ .q = "MATCH (z:Zp) RETURN z.k, COUNT { MATCH p = (z) WHERE size(nodes(p)) = 1 }", .want = &.{ "1, 1", "2, 1" } },
        .{ .q = "MATCH (z:Zp {k: 1}), (q:Qp {k: 0}) CREATE (z)-[:Sp]->(q)", .any_rows = true },
        .{ .q = "RETURN COUNT { MATCH p = (a:Zp)-[:Sp]->(b) WHERE length(p) = 1 }", .want = &.{"1"} },
        .{ .q = "RETURN COUNT { MATCH p = (a:Zp)-[:Sp*0..1]->(b) WHERE length(p) = 1 }", .want = &.{"1"} },
        .{ .q = "RETURN [p = (a:Zp {k: 1})-[:Sp]->(b) | length(p)]", .want = &.{"[1]"} },
    });
}

test "RETURN * after a LET or a CALL { } returns what they bound" {
    try harness.inEveryMode("star", &[_]Case{
        .{ .q = "CREATE (:St {k: 1})" },
        .{ .q = "MATCH (n:St) LET x = n.k + 1 RETURN *", .columns = &.{ "n", "x" }, .any_rows = true },
        .{ .q = "LET x = 1 RETURN *", .want = &.{"1"}, .columns = &.{"x"} },
        .{ .q = "CALL { RETURN 1 AS y } RETURN *", .want = &.{"1"}, .columns = &.{"y"} },
        .{ .q = "CALL { MATCH (n:St) RETURN n.k AS y } RETURN *", .want = &.{"1"}, .columns = &.{"y"} },
    });
}

test "different arguments never give two columns one name" {
    try harness.inEveryMode("brackets", &[_]Case{
        .{ .q = "RETURN abs((1 + 2) * 3), abs(1 + 2 * 3)", .columns = &.{ "abs((1 + 2) * 3)", "abs(1 + 2 * 3)" }, .any_rows = true },
        .{ .q = "RETURN abs(9 - (2 - 1)), abs(9 - 2 - 1)", .columns = &.{ "abs(9 - (2 - 1))", "abs(9 - 2 - 1)" }, .any_rows = true },
        .{ .q = "RETURN abs(-(1 + 2)), abs(-1 + 2)", .columns = &.{ "abs(-(1 + 2))", "abs(-1 + 2)" }, .any_rows = true },
        .{ .q = "RETURN size([1, 2]), size([3])", .columns = &.{ "size([1, 2])", "size([3])" }, .any_rows = true },
        .{ .q = "RETURN abs(1.5), abs(2.5)", .columns = &.{ "abs(1.5)", "abs(2.5)" }, .any_rows = true },
        .{ .q = "RETURN upper('a'', ''b'), upper('a')", .columns = &.{ "upper('a'', ''b')", "upper('a')" }, .any_rows = true },
    });
}

// Last: unfixed, it ends the test process.
test "a comprehension keeps the relationships, paths and nodes it returns" {
    const hop = "(a:Pc {k: 1})-[r:PT*1..2]->(b)";
    try harness.inEveryMode("kept values", &[_]Case{
        .{ .q = "CREATE (:Pc {k: 1})-[:PT {w: 1}]->(:Pc {k: 2})-[:PT {w: 2}]->(:Pc {k: 3})" },
        .{ .q = "RETURN [" ++ hop ++ " | r] AS x", .want = &.{"[[<Edge>], [<Edge>, <Edge>]]"} },
        .{ .q = "RETURN [" ++ hop ++ " | [b.k, r]] AS x", .want = &.{"[[2, [<Edge>]], [3, [<Edge>, <Edge>]]]"} },
        .{ .q = "RETURN [" ++ hop ++ " | 1] AS x", .want = &.{"[1, 1]"} },
        .{ .q = "RETURN [l IN [" ++ hop ++ " | r] | size(l)] AS x", .want = &.{"[1, 2]"} },
        .{ .q = "MATCH (s:Pc {k: 1}) RETURN [(s)-[:PT]->(m) | [(m)-[q:PT*1..2]->(t) | q]] AS x", .want = &.{"[[[<Edge>]]]"} },
        .{ .q = "MATCH (s:Pc {k: 1}) RETURN [p = (s)-[:PT*1..2]->(b) | p] AS x", .want = &.{"[<Path 1 2 PT>, <Path 1 2 3 PT PT>]"} },
        .{ .q = "WITH [" ++ hop ++ " | r] AS l RETURN size(l) AS n", .want = &.{"2"} },
    });
}

test "a comprehension is charged for the list it builds" {
    read_budget.setBudgetBytesForTest(2 * 1024 * 1024);
    defer read_budget.setBudgetBytesForTest(0);
    const text = "'" ++ ("x" ** 200) ++ "'";
    try harness.inEveryMode("list charge", &(complete_graph ++ [_]Case{
        .{ .q = "RETURN size([x IN range(0, 200000) | x])", .err = error.ReadQueryBudgetExceeded },
        .{ .q = "RETURN size([x IN range(0, 500) | [y IN range(0, 500) | y]])", .err = error.ReadQueryBudgetExceeded },
        .{ .q = "MATCH (a:K {i: 1}) RETURN size([(a)-[:T*1..5]->(b) | " ++ text ++ " || " ++ text ++ "])", .err = error.ReadQueryBudgetExceeded },
        // A quantifier builds no list.
        .{ .q = "RETURN all(x IN range(0, 200000) WHERE x >= 0) AS a", .want = &.{"true"} },
    }));
}

test "a CALL { } column is still read by the name its expression binds" {
    try harness.inEveryMode("call names", &[_]Case{
        .{ .q = "CALL { MATCH (n:Z) RETURN count(n) } RETURN count", .want = &.{"8"} },
        .{ .q = "CALL { MATCH (n:Z) RETURN avg(n.k) } WITH avg WHERE avg > 1 RETURN 1 AS c", .want = &.{"1"} },
        .{ .q = "CALL { MATCH (a:Q)-[:S]->(b) RETURN a.k, b.k } RETURN k", .want = &.{ "0", "3" } },
    });
}

test "a shortestPath WHERE that rejects the path leaves aggregates over no rows" {
    const sp = "MATCH p = shortestPath((a:Q {k: 0})-[:S*]->(b:Q {k: 1})) WHERE length(p) > ";
    try harness.inEveryMode("shortestPath count", &[_]Case{
        .{ .q = sp ++ "1 RETURN count(*)", .want = &.{"0"} },
        .{ .q = sp ++ "1 RETURN length(p)" },
        .{ .q = sp ++ "0 RETURN count(*)", .want = &.{"1"} },
    });
}

test "a quantifier is cancelled while it runs" {
    for ([_][]const u8{
        "RETURN all(x IN range(0, 10000) WHERE x >= 0) AS a",
        "RETURN any(x IN range(0, 10000) WHERE x < 0) AS a",
        "RETURN none(x IN range(0, 10000) WHERE x < 0) AS a",
        "RETURN single(x IN range(0, 10000) WHERE x < 0) AS a",
    }) |q| try expectPolls(&.{}, q, 500);
}

test "WITH items that no later name can mistake are not refused" {
    try harness.inEveryMode("with names", &[_]Case{
        .{ .q = "MATCH (n:Z {k: 1}) WITH n, n.k + 1, n.k + 2 RETURN n.k AS k", .want = &.{"1"} },
        .{ .q = "MATCH (n:Z {k: 1}) WITH n, n RETURN n.k AS k", .want = &.{"1"} },
        .{ .q = "MATCH (n:Z {k: 1}) WITH n.k, n.k RETURN k", .want = &.{"1"} },
    });
}

test "RETURN * after WITH and MATCH, and after CALL YIELD, returns what they bound" {
    try harness.inEveryMode("star", &[_]Case{
        .{ .q = "MATCH (n:Z {k: 1}) WITH n.k AS a MATCH (m:Z {k: 2}) RETURN *", .want = &.{"1, <Node>"}, .columns = &.{ "a", "m" } },
        .{ .q = "WITH 1 AS a MATCH (m:Z {k: 2}) RETURN *", .want = &.{"1, <Node>"}, .columns = &.{ "a", "m" } },
        .{ .q = "MATCH (n:Z {k: 1}) RETURN n.k AS a NEXT MATCH (m:Z {k: 2}) RETURN *", .want = &.{"1, <Node>"}, .columns = &.{ "a", "m" } },
        .{ .q = "CALL db.labels() YIELD label RETURN *", .any_rows = true, .columns = &.{"label"} },
    });
}

test "abs and upper take a CASE, and a comprehension's column name is one line" {
    try harness.inEveryMode("minor", &[_]Case{
        .{ .q = "MATCH (n:Z {k: 1}) RETURN abs(CASE WHEN n.k > 0 THEN 0 - n.k ELSE n.k END) AS v", .want = &.{"1"} },
        .{ .q = "MATCH (n:Z {k: 1}) RETURN upper(CASE WHEN n.k > 0 THEN 'a' ELSE 'b' END) AS v", .want = &.{"'A'"} },
        .{ .q = "RETURN size([(a:Q {k: 0})-[r:S]->(b) | r])", .want = &.{"1"}, .columns = &.{"size([(a:Q {k: 0})-[r:S]->(b) | r])"} },
    });
}

// CANARY: REQ=REQ-AUDIT-CHAIN-EMPTY-TABLE; FEATURE="LinearComposition"; ASPECT=NoIncomingRow; STATUS=TESTED; TEST=tests/test_audit_query_review.zig; OWNER=engine; UPDATED=2026-12-23
test "a NEXT or WITH part with no incoming row gives no row" {
    try harness.inEveryMode("empty part", &[_]Case{
        .{ .q = "MATCH (a:Nope) RETURN a.k NEXT MATCH (w:Q) RETURN w.k", .want = &.{} },
        .{ .q = "MATCH (a:Q) WHERE a.k = 99 RETURN a.k NEXT MATCH (w:Q) RETURN w.k", .want = &.{} },
        .{ .q = "MATCH (a:Q) WHERE a.k = 99 RETURN a.k AS x NEXT MATCH (w:Q) RETURN x, w.k", .want = &.{}, .columns = &.{ "x", "k" } },
        .{ .q = "MATCH (a:Nope) WITH a MATCH (w:Q) RETURN w.k", .want = &.{} },
    });
}

// ISO/IEC 39075:2024 16.4: a repeated element variable joins.
test "a repeated variable, LET after WITH MATCH and a shortestPath with no path" {
    try harness.inEveryMode("bindings", &[_]Case{
        .{ .q = "MATCH (a:Q), (a:Q) RETURN a.k", .want = &.{ "0", "1", "2", "3" } },
        .{ .q = "MATCH (a:Q), (a:Q) RETURN count(*)", .want = &.{"4"} },
        .{ .q = "MATCH (a:Q), (a) WHERE a.k < 2 RETURN a.k", .want = &.{ "0", "1" } },
        .{ .q = "MATCH (a:Q) WHERE a.k = 0 WITH a MATCH (c:X) WHERE c.k = a.k LET b = a RETURN b.k", .want = &.{"0"} },
        .{ .q = "MATCH (a:Q), (c:X) WHERE a.k = 1 AND c.k = 2 LET b = a.k + c.k RETURN b", .want = &.{"3"} },
        .{ .q = "MATCH (a:Q {k: 1}), (a:Q {k: 2}) RETURN count(*)", .want = &.{"0"} },
        .{ .q = "MATCH (a:Q), (a:X) RETURN count(*)", .want = &.{"0"} },
        .{ .q = "MATCH (a:Q) WHERE a.k = 0 WITH a MATCH (a)-[:R]->(c) LET b = a RETURN b.k, c.k", .want = &.{"0, 0"} },
        .{ .q = "MATCH (a:Q) WHERE a.k = 1 RETURN a.k AS n NEXT MATCH (m:Q) WHERE m.k = 2 LET b = m.k + n RETURN b", .want = &.{"3"} },
        .{ .q = "MATCH p = shortestPath((a:Q {k: 1})-[:S*]->(b:Q {k: 2})) RETURN count(*)", .want = &.{"0"} },
        .{ .q = "MATCH p = shortestPath((a:Q {k: 1})-[:S*]->(b:Q {k: 2})) RETURN a.k", .want = &.{} },
    });
}

test "CALL columns and WITH names do not depend on item order" {
    try harness.inEveryMode("names", &[_]Case{
        .{ .q = "CALL { MATCH (n:Q) RETURN count(n) } WITH count, 1 AS y RETURN *", .want = &.{"4, 1"} },
        .{ .q = "MATCH (k:Q {k: 0}) WITH k, k.k RETURN k", .err = error.UnexpectedToken },
        .{ .q = "MATCH (k:Q {k: 0}) WITH k.k, k RETURN k", .err = error.UnexpectedToken },
        .{ .q = "CALL { MATCH (n:Q) RETURN count(n) } RETURN nope", .err = error.VariableNotInScope },
        .{ .q = "CALL { MATCH (n:Q) RETURN count(n) AS y } WITH y WHERE nope > 1 RETURN y", .err = error.VariableNotInScope },
        .{ .q = "CALL db.labels() YIELD label RETURN nope", .err = error.VariableNotInScope },
    });
}

// CANARY: REQ=REQ-AUDIT-CANCEL-LEAK; FEATURE="PatternComprehension"; ASPECT=CancelFreesAll; STATUS=TESTED; TEST=tests/test_audit_query_review.zig; OWNER=engine; UPDATED=2026-12-23
test "a cancel at any poll of a pattern comprehension in a LET leaks nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    defer geode.execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    for ([_][]const u8{
        "FOR i IN range(0, 3) CREATE (:Q {k: i})",
        "MATCH (a:Q {k: 0}), (b:Q {k: 1}) CREATE (a)-[:S]->(b)",
        "MATCH (a:Q {k: 1}), (b:Q {k: 2}) CREATE (a)-[:S]->(b)",
    }) |s| _ = try run(arena.allocator(), s);
    var flag = std.atomic.Value(bool).init(false);
    read_budget.setStreamCancelSource(&flag);
    defer read_budget.setStreamCancelSource(null);
    defer read_budget.setCancelAfterChecksForTest(null);
    for (0..60) |checks| {
        read_budget.setCancelAfterChecksForTest(checks);
        // As a server does: what the statement lends is its scratch arena's.
        var scratch = std.heap.ArenaAllocator.init(testing.allocator);
        defer scratch.deinit();
        const previous = geode.query_arena.pushScratchAllocator(scratch.allocator());
        defer geode.query_arena.popScratchAllocator(previous);
        // Leak-checked: the result's allocator is the test's.
        var result = run(testing.allocator, "MATCH (n:Q) LET l = [(n)-[r:S*1..2]->(b) | r] RETURN l") catch |err| {
            try testing.expectEqual(error.ReadQueryCancelled, err);
            continue;
        };
        result.deinit(testing.allocator);
    }
}

// CANARY: REQ=REQ-AUDIT-WHERE-BEFORE-WITH; FEATURE="WhereBeforeWith"; ASPECT=LegacyRead; STATUS=TESTED; TEST=tests/test_audit_query_review.zig; OWNER=engine; UPDATED=2026-12-24
test "the WHERE before a WITH filters the match, the one after it the WITH's rows" {
    try harness.inEveryMode("where before with", &.{
        .{ .q = "MATCH (a:Q) WHERE a.missing IS NOT NULL RETURN a.k AS k NEXT RETURN k", .want = &.{} },
        .{ .q = "MATCH (a:Q) WHERE a.k = 1 RETURN a.k AS y NEXT RETURN y", .want = &.{"1"} },
        .{ .q = "MATCH (a:Q) WHERE a.k < 2 RETURN a.k AS y NEXT MATCH (w:Q) WHERE w.k = y RETURN y, w.k", .want = &.{ "0, 0", "1, 1" } },
        .{ .q = "MATCH (a:Q) WHERE a.f IS NULL WITH a.k AS y RETURN y", .want = &.{ "2", "3" } },
        .{ .q = "MATCH (a:Q) WHERE a.k = 1 WITH a.k AS y WHERE y > 0 RETURN y", .want = &.{"1"} },
        .{ .q = "MATCH (a:Q)-[r:R]->(x:X) WHERE a.k = 1 WITH x.k AS y RETURN y", .want = &.{"1"} },
        .{ .q = "MATCH (a:Q)-[:S*1..1]->(b) WHERE a.k = 0 WITH b.k AS y RETURN y", .want = &.{"1"} },
        // A property that reads a pattern variable filters the match too.
        .{ .q = "MATCH (a:Q), (b:Q {k: a.k}) WHERE a.k = 1 WITH b.k AS y RETURN y", .want = &.{"1"} },
        .{ .q = "MATCH (a:Q), (b:Q {k: a.k}) WITH a.k AS x, b.k AS y WHERE x < 2 RETURN x, y", .want = &.{ "0, 0", "1, 1" } },
        .{ .q = "MATCH (a:Q)-[:S*1..1]->(b:Q {f: a.f}) WITH b.k AS y RETURN y", .want = &.{"1"} },
        .{ .q = "MATCH (a:Q), (b:Q {k: a.k}) WHERE a.k < 2 LET y = b.k RETURN y", .want = &.{ "0", "1" } },
    });
}
