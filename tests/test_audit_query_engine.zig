// Audit round 1 query-engine defects: set operations (PR-1, PR-2, PR-11,
// PS-3), variable-length traversal limits (PS-2), DELETE target
// de-duplication (PS-6) and the read budget on CALL.
//
// Composite queries: ISO/IEC 39075:2024 14.2 (duplicate counts per operator).
// A parenthesised operand is a Geode extension; its ORDER BY and page clauses
// apply to what the parentheses group.
//
// CANARY: REQ=REQ-AUDIT-QUERY-ENGINE; FEATURE="SetOperations"; ASPECT=AuditRegression; STATUS=TESTED; TEST=tests/test_audit_query_engine.zig; OWNER=execution; UPDATED=2026-12-22

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const harness = @import("read_semantics_batch_harness.zig");

const Case = harness.Case;
const Value = geode.value_types.Value;
const read_budget = geode.read_budget;

fn nowMs() i64 {
    return std.Io.Clock.awake.now(testing.io).toMilliseconds();
}

test "PR-2: EXCEPT and INTERSECT between bare RETURNs execute" {
    try harness.inEveryMode("PR-2", &[_]Case{
        .{ .q = "RETURN 1 AS x EXCEPT RETURN 2 AS x", .want = &.{"1"} },
        .{ .q = "RETURN 1 AS x INTERSECT RETURN 1 AS x", .want = &.{"1"} },
        .{ .q = "RETURN 1 AS x INTERSECT ALL RETURN 2 AS x" },
        .{ .q = "RETURN 1 AS x UNION RETURN 2 AS x EXCEPT RETURN 1 AS x", .want = &.{"2"} },
    });
}

test "PR-11: paging inside a parenthesised operand applies to that operand" {
    try harness.inEveryMode("PR-11", &[_]Case{
        .{ .q = "(RETURN 1 AS x UNION ALL RETURN 2 AS x LIMIT 1) UNION ALL RETURN 3 AS x", .want = &.{ "1", "3" }, .ordered = true },
        .{ .q = "(RETURN 1 AS x UNION ALL RETURN 2 AS x ORDER BY x DESC LIMIT 1) UNION ALL RETURN 0 AS x", .want = &.{ "2", "0" }, .ordered = true },
        .{ .q = "CREATE (:O {v: 3})" },
        .{ .q = "CREATE (:O {v: 1})" },
        .{ .q = "CREATE (:O {v: 2})" },
        .{ .q = "(MATCH (n:O) RETURN n.v AS x ORDER BY x LIMIT 1) UNION ALL RETURN 9 AS x", .want = &.{ "1", "9" }, .ordered = true },
        .{ .q = "((RETURN 5 AS x UNION ALL RETURN 6 AS x LIMIT 1) UNION ALL RETURN 7 AS x LIMIT 2) UNION ALL RETURN 8 AS x", .want = &.{ "5", "7", "8" }, .ordered = true },
        // Clauses after the last operand order and page the whole result.
        .{ .q = "(RETURN 2 AS x UNION ALL RETURN 3 AS x) UNION ALL RETURN 1 AS x ORDER BY x LIMIT 2", .want = &.{ "1", "2" }, .ordered = true },
    });
}

test "PS-3: set operations keep their duplicate counts, order and equality" {
    try harness.inEveryMode("PS-3 equality", &[_]Case{
        .{ .q = "RETURN 1 AS x UNION RETURN 1.0 AS x", .want = &.{"1"} },
        .{ .q = "RETURN null AS x EXCEPT RETURN null AS x" },
        .{ .q = "RETURN null AS x UNION RETURN null AS x", .want = &.{"null"} },
        .{ .q = "CREATE (:R {v: 1})" },
        .{ .q = "CREATE (:R {v: 2})" },
        .{ .q = "CREATE (:S {v: 1})" },
        .{ .q = "CREATE (:S {v: 3})" },
        .{ .q = "CREATE (:S {v: 3})" },
        .{ .q = "RETURN 1 AS x UNION ALL RETURN 2 AS x UNION ALL RETURN 1 AS x UNION ALL RETURN 1 AS x UNION ALL RETURN 3 AS x UNION ALL RETURN 2 AS x EXCEPT ALL MATCH (r:R) RETURN r.v AS x", .want = &.{ "1", "2", "1", "3" }, .ordered = true },
        .{ .q = "RETURN 3 AS x UNION ALL RETURN 1 AS x UNION ALL RETURN 3 AS x UNION ALL RETURN 1 AS x UNION ALL RETURN 3 AS x UNION ALL RETURN 2 AS x INTERSECT ALL MATCH (s:S) RETURN s.v AS x", .want = &.{ "3", "1", "3" }, .ordered = true },
        .{ .q = "RETURN 2 AS x UNION ALL RETURN 1 AS x UNION ALL RETURN 2 AS x UNION ALL RETURN 3 AS x EXCEPT RETURN 3 AS x", .want = &.{ "2", "1" }, .ordered = true },
        .{ .q = "CREATE (:L {t: [1, 2]})" },
        .{ .q = "MATCH (n:L) RETURN n.t AS t EXCEPT RETURN [1, 2] AS t" },
        .{ .q = "MATCH (n:L) RETURN n.t AS t INTERSECT RETURN [1, 2] AS t", .want = &.{"[1, 2]"} },
    });
}

/// Runs `query` against the in-memory store; the caller's cancel flag and
/// budget apply.
fn run(allocator: std.mem.Allocator, query: []const u8) !geode.execution.ExecutionResult {
    var parsed = try geode.parseGql(query, allocator);
    defer parsed.deinit();
    const catalog = try geode.execution.ensureCatalogInstance(testing.allocator);
    const ctx = geode.execution.ExecutionContext{ .catalog = catalog };
    return geode.execution.executeStatementWithContext(allocator, parsed.program.statements[0], ctx);
}

fn expectCancelled(query: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    defer geode.execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    var flag = std.atomic.Value(bool).init(true);
    read_budget.setStreamCancelSource(&flag);
    defer read_budget.setStreamCancelSource(null);
    try testing.expectError(error.ReadQueryCancelled, run(arena.allocator(), query));
}

test "PS-3: a set operation polls cancellation" {
    try expectCancelled("RETURN 1 AS x EXCEPT RETURN 2 AS x");
    try expectCancelled("(RETURN 1 AS x UNION ALL RETURN 1 AS x) INTERSECT ALL RETURN 1 AS x");
}

test "CALL runs under the read cancel scope" {
    try expectCancelled("CALL db.labels()");
}

test "PS-3: a large UNION is not quadratic" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    defer geode.execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    _ = try run(arena.allocator(), "FOR i IN range(1, 40001) CREATE (:U {i: i})");
    const start = nowMs();
    const result = try run(arena.allocator(), "RETURN 0 AS x UNION FOR i IN range(1, 40000) RETURN i AS x UNION FOR i IN range(1, 40000) RETURN i AS x");
    try testing.expectEqual(@as(usize, 40000), result.rows.len);
    try testing.expect(nowMs() - start < 30_000);
}

test "PS-6: DELETE target de-duplication is not quadratic and keeps order" {
    const n = 400_000;
    const DeletedElements = geode.execution.match_operations.DeletedElements;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const nodes = try a.alloc(geode.graph_store.Node, n);
    const rows = try a.alloc([]Value, n + 2);
    const cells = try a.alloc(Value, n + 2);
    for (nodes, 0..) |*node, i| {
        node.id = n - i;
        cells[i] = .{ .Node = node };
    }
    cells[n] = cells[1];
    cells[n + 1] = cells[0];
    for (rows, 0..) |*row, i| row.* = cells[i .. i + 1];
    var columns = [_][]const u8{"n"};
    const bound = geode.execution.ExecutionResult{ .columns = &columns, .rows = rows, .flags = .empty };
    const items = [_]geode.ast.DeleteItem{.{ .Variable = "n" }};

    const start = nowMs();
    var deleted = try DeletedElements.fromBindings(testing.allocator, &items, bound, false);
    defer deleted.deinit(testing.allocator);
    try testing.expect(nowMs() - start < 10_000);
    try testing.expectEqual(@as(usize, n), deleted.node_ids.len);
    try testing.expectEqual(@as(u64, n), deleted.node_ids[0]);
    try testing.expectEqual(@as(u64, 1), deleted.node_ids[n - 1]);
}

test "PS-2: a variable-length traversal past its limit fails instead of truncating" {
    // A complete digraph on 9 nodes: far more than 10,000 acyclic paths.
    read_budget.setWalkExpansionsForTest(10_000);
    defer read_budget.setWalkExpansionsForTest(0);
    try harness.inEveryMode("PS-2", &[_]Case{
        .{ .q = "FOR i IN range(1, 10) CREATE (:K {i: i})" },
        .{ .q = "MATCH (a:K), (b:K) WHERE a.i <> b.i CREATE (a)-[:T]->(b)", .want = &.{"0, 72"} },
        .{ .q = "MATCH (a:K {i: 1})-[:T*1..8]->(x) RETURN count(*) AS c", .err = error.ReadQueryBudgetExceeded },
        .{ .q = "MATCH (a:K {i: 1})-[:T*1..8]->(x) RETURN x.i AS i", .err = error.ReadQueryBudgetExceeded },
        // A LIMIT reached before the traversal limit is not an error.
        .{ .q = "MATCH (a:K {i: 1})-[:T*1..1]->(x) RETURN x.i AS i ORDER BY i LIMIT 2", .want = &.{ "2", "3" }, .ordered = true },
        .{ .q = "MATCH (a:K {i: 1})-[:T*1..2]->(x) RETURN count(*) AS c", .want = &.{"64"} },
    });
}

test "GD-3: path modes restrict fixed, variable-length and mixed chains" {
    // Edges a->b, b->a, a->c, and a self-loop on its own node.
    try harness.inEveryMode("GD-3", &[_]Case{
        .{ .q = "CREATE (:PM {n: 'a'})" },
        .{ .q = "CREATE (:PM {n: 'b'})" },
        .{ .q = "CREATE (:PM {n: 'c'})" },
        .{ .q = "MATCH (a:PM {n: 'a'}), (b:PM {n: 'b'}) CREATE (a)-[:PR]->(b)", .want = &.{"0, 1"} },
        .{ .q = "MATCH (a:PM {n: 'b'}), (b:PM {n: 'a'}) CREATE (a)-[:PR]->(b)", .want = &.{"0, 1"} },
        .{ .q = "MATCH (a:PM {n: 'a'}), (b:PM {n: 'c'}) CREATE (a)-[:PR]->(b)", .want = &.{"0, 1"} },
        .{ .q = "CREATE (:SL)" },
        .{ .q = "MATCH (s:SL) CREATE (s)-[:SR]->(s)", .want = &.{"0, 1"} },
        .{ .q = "MATCH WALK (x:PM {n: 'a'})-[:PR]->(y)-[:PR]->(z) RETURN y.n AS y, z.n AS z", .want = &.{"'b', 'a'"} },
        .{ .q = "MATCH TRAIL (x:PM {n: 'a'})-[:PR]->(y)-[:PR]->(z) RETURN y.n AS y, z.n AS z", .want = &.{"'b', 'a'"} },
        .{ .q = "MATCH SIMPLE (x:PM {n: 'a'})-[:PR]->(y)-[:PR]->(z) RETURN y.n AS y, z.n AS z", .want = &.{"'b', 'a'"} },
        .{ .q = "MATCH ACYCLIC (x:PM {n: 'a'})-[:PR]->(y)-[:PR]->(z) RETURN y.n AS y, z.n AS z", .want = &.{} },
        .{ .q = "MATCH WALK (x:PM {n: 'a'})-[:PR]->(y)-[:PR]->(z)-[:PR]->(w) RETURN z.n AS z, w.n AS w", .want = &.{ "'a', 'b'", "'a', 'c'" } },
        .{ .q = "MATCH TRAIL (x:PM {n: 'a'})-[:PR]->(y)-[:PR]->(z)-[:PR]->(w) RETURN z.n AS z, w.n AS w", .want = &.{"'a', 'c'"} },
        .{ .q = "MATCH SIMPLE (x:PM {n: 'a'})-[:PR]->(y)-[:PR]->(z)-[:PR]->(w) RETURN z.n AS z, w.n AS w", .want = &.{} },
        .{ .q = "MATCH ACYCLIC (x:PM {n: 'a'})-[:PR]->(y)-[:PR]->(z)-[:PR]->(w) RETURN z.n AS z, w.n AS w", .want = &.{} },
        .{ .q = "MATCH WALK (x:PM {n: 'a'})-[:PR*1..3]->(w) RETURN w.n AS w", .want = &.{ "'a'", "'b'", "'b'", "'c'", "'c'" } },
        .{ .q = "MATCH TRAIL (x:PM {n: 'a'})-[:PR*1..3]->(w) RETURN w.n AS w", .want = &.{ "'a'", "'b'", "'c'", "'c'" } },
        .{ .q = "MATCH SIMPLE (x:PM {n: 'a'})-[:PR*1..3]->(w) RETURN w.n AS w", .want = &.{ "'a'", "'b'", "'c'" } },
        .{ .q = "MATCH ACYCLIC (x:PM {n: 'a'})-[:PR*1..3]->(w) RETURN w.n AS w", .want = &.{ "'b'", "'c'" } },
        .{ .q = "MATCH WALK (x:PM {n: 'a'})-[:PR]->(y)-[:PR*1..2]->(w) RETURN w.n AS w", .want = &.{ "'a'", "'b'", "'c'" } },
        .{ .q = "MATCH TRAIL (x:PM {n: 'a'})-[:PR]->(y)-[:PR*1..2]->(w) RETURN w.n AS w", .want = &.{ "'a'", "'c'" } },
        .{ .q = "MATCH SIMPLE (x:PM {n: 'a'})-[:PR]->(y)-[:PR*1..2]->(w) RETURN w.n AS w", .want = &.{"'a'"} },
        .{ .q = "MATCH ACYCLIC (x:PM {n: 'a'})-[:PR]->(y)-[:PR*1..2]->(w) RETURN w.n AS w", .want = &.{} },
        .{ .q = "MATCH WALK (x:PM {n: 'a'})-[:PR*1..2]->(m)-[:PR]->(w) RETURN w.n AS w", .want = &.{ "'a'", "'b'", "'c'" } },
        .{ .q = "MATCH TRAIL (x:PM {n: 'a'})-[:PR*1..2]->(m)-[:PR]->(w) RETURN w.n AS w", .want = &.{ "'a'", "'c'" } },
        .{ .q = "MATCH SIMPLE (x:PM {n: 'a'})-[:PR*1..2]->(m)-[:PR]->(w) RETURN w.n AS w", .want = &.{"'a'"} },
        .{ .q = "MATCH ACYCLIC (x:PM {n: 'a'})-[:PR*1..2]->(m)-[:PR]->(w) RETURN w.n AS w", .want = &.{} },
        .{ .q = "MATCH SIMPLE p = (x:PM {n: 'a'})-[:PR]->(y)-[:PR]->(z) RETURN length(p) AS l", .want = &.{"2"} },
        .{ .q = "MATCH ACYCLIC p = (x:PM {n: 'a'})-[:PR]->(y)-[:PR]->(z) RETURN count(*) AS c", .want = &.{"0"} },
        .{ .q = "MATCH TRAIL (x:PM {n: 'a'})-[:PR]->(y)-[:PR]->(z)-[:PR]->(w) RETURN count(*) AS c", .want = &.{"1"} },
        .{ .q = "MATCH ACYCLIC (s:SL)-[:SR]->(t) RETURN count(*) AS c", .want = &.{"0"} },
        .{ .q = "MATCH SIMPLE (s:SL)-[:SR]->(t) RETURN count(*) AS c", .want = &.{"1"} },
        .{ .q = "MATCH TRAIL (s:SL)-[:SR]->(t) RETURN count(*) AS c", .want = &.{"1"} },
        .{ .q = "MATCH (x:PM {n: 'a'}) RETURN COUNT { MATCH ACYCLIC (x)-[:PR]->()-[:PR]->() } AS c", .want = &.{"0"} },
        .{ .q = "MATCH (x:PM {n: 'a'}) RETURN COUNT { MATCH SIMPLE (x)-[:PR]->()-[:PR]->() } AS c", .want = &.{"1"} },
        .{ .q = "MATCH (x:PM {n: 'a'}) RETURN COUNT { MATCH SIMPLE (x)-[:PR]->()-[:PR]->()-[:PR]->() } AS c", .want = &.{"0"} },
        .{ .q = "MATCH (x:PM {n: 'a'}) RETURN COUNT { MATCH TRAIL (x)-[:PR]->()-[:PR*1..2]->() } AS c", .want = &.{"2"} },
    });
}

test "PR-1: EXCEPT ALL with more copies on the right does not underflow" {
    try harness.inEveryMode("PR-1", &[_]Case{
        .{ .q = "CREATE (:D {x: 1})" },
        .{ .q = "CREATE (:D {x: 1})" },
        .{ .q = "(RETURN 1 AS x UNION ALL RETURN 2 AS x) EXCEPT ALL MATCH (d:D) RETURN d.x AS x", .want = &.{"2"} },
    });
}
