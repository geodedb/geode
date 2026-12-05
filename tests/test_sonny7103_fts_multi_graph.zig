// SONNY-7103 (fts_multi_graph): a fulltext index is its graph's own.
//
// Lanning isolates tenants by graph. Until SONNY-7103 every fulltext index
// lived in the default graph (SONNY-2790): CREATE INDEX ... USING fulltext
// built it from the default graph's nodes whatever the session's graph,
// `CALL geode.fts.*` read the default graph's index from any session, and two
// graphs could not each have an index of one name (the second CREATE INDEX
// was a duplicate of the first). A session on a tenant's graph searched the
// default graph's rows.
//
// The contract pinned here:
//   1. CREATE INDEX ... USING fulltext builds the index in the session's
//      graph, from that graph's nodes; same-named indexes in two graphs are
//      two independent indexes (create, search, phrase, proximity, rebuild,
//      DROP).
//   2. `CALL geode.fts.search / phrase / proximity / rebuild` work on the
//      session's graph (after its USE GRAPH): a graph with no index of that
//      name refuses the call, whatever another graph holds.
//   3. No search ever answers a node of another graph, even when another
//      graph's node reached the searched graph's engine (the hit is dropped
//      where the rows leave the engine).
//   4. Writes after the index exists are maintained into the writer's
//      graph's index only.
//   5. All of it holds after a restart (the catalog, the per-graph engines
//      and the label registry are reopened from disk), for writes made
//      after the restart too.
//
// Real gRPC handlers in process, a persisted store, no mocks.
//
// CANARY: REQ=REQ-SONNY-7103-FTS-MULTI-GRAPH; FEATURE="FullText"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_sonny7103_fts_multi_graph.zig; OWNER=fts; UPDATED=2026-12-04

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const t7 = @import("sonny7103_fixture.zig");
const fx = t7.fx;

const graph_store = geode.graph_store;
const fts_index_ops = geode.execution.fts_index_ops;

const runs = t7.runs;
const expectRows = t7.expectRows;
const refused = t7.refused;

/// Sessions on g1, g2 and the default graph.
const Sessions = struct { a: []const u8, b: []const u8, d: []const u8 };

fn sessions(f: *fx.Fixture, tag: []const u8) !Sessions {
    const ga = f.ga();
    var nb: [32]u8 = undefined;
    const a = try f.session(try std.fmt.bufPrint(&nb, "{s}a", .{tag}));
    const b = try f.session(try std.fmt.bufPrint(&nb, "{s}b", .{tag}));
    const d = try f.session(try std.fmt.bufPrint(&nb, "{s}d", .{tag}));
    try runs(ga, a, "USE GRAPH g1");
    try runs(ga, b, "USE GRAPH g2");
    return .{ .a = a, .b = b, .d = d };
}

/// Two graphs, each with its own index named `docs` over (:Doc).body.
fn seed(ga: std.mem.Allocator, s: Sessions) !void {
    // Written BEFORE g2's index exists: the index is backfilled from g2.
    try runs(ga, s.b, "CREATE (:Doc {k: 20, body: 'apple beta banana'})");
    try runs(ga, s.a, "CREATE INDEX docs FOR (n:Doc) ON (n.body) USING fulltext");
    // Same name, other graph: an independent index, not a duplicate.
    try runs(ga, s.b, "CREATE INDEX docs FOR (n:Doc) ON (n.body) USING fulltext");
    // Written AFTER: live maintenance into the writer's graph's index.
    try runs(ga, s.a, "CREATE (:Doc {k: 10, body: 'apple alpha cherry'})");
    try runs(ga, s.b, "CREATE (:Doc {k: 21, body: 'apple beta cherry'})");
    // The default graph has Doc nodes but no index.
    try runs(ga, s.d, "CREATE (:Doc {k: 0, body: 'apple alpha beta'})");
}

/// Every search, phrase and proximity call answers its own graph's rows only.
fn expectIsolated(ga: std.mem.Allocator, s: Sessions, what: []const u8) !void {
    try expectRows(ga, s.a, what, "CALL geode.fts.search('docs', 'apple')", 1);
    try expectRows(ga, s.b, what, "CALL geode.fts.search('docs', 'apple')", 2);
    try expectRows(ga, s.a, what, "CALL geode.fts.search('docs', 'alpha')", 1);
    try expectRows(ga, s.a, what, "CALL geode.fts.search('docs', 'beta')", 0);
    try expectRows(ga, s.b, what, "CALL geode.fts.search('docs', 'alpha')", 0);
    try expectRows(ga, s.b, what, "CALL geode.fts.search('docs', 'beta')", 2);
    try expectRows(ga, s.a, what, "CALL geode.fts.phrase('docs', 'apple alpha')", 1);
    try expectRows(ga, s.b, what, "CALL geode.fts.phrase('docs', 'apple alpha')", 0);
    try expectRows(ga, s.b, what, "CALL geode.fts.phrase('docs', 'apple beta')", 2);
    try expectRows(ga, s.a, what, "CALL geode.fts.phrase('docs', 'apple beta')", 0);
    try expectRows(ga, s.a, what, "CALL geode.fts.proximity('docs', 'apple cherry', 3)", 1);
    try expectRows(ga, s.b, what, "CALL geode.fts.proximity('docs', 'apple cherry', 3)", 1);
    // The default graph has no index named docs: refused, never another
    // graph's answer.
    try refused(ga, s.d, "CALL geode.fts.search('docs', 'apple')", null);
    // A USE GRAPH in the request moves the search with it.
    try expectRows(ga, s.d, what, "USE GRAPH g2; CALL geode.fts.search('docs', 'beta')", 2);
    try expectRows(ga, s.d, what, "USE GRAPH g1; CALL geode.fts.search('docs', 'beta')", 0);
    try runs(ga, s.d, "USE GRAPH default");
    // Every hit is a node of the searched graph.
    const hits_a = try t7.ints(ga, s.a, "CALL geode.fts.search('docs', 'apple') YIELD node RETURN node");
    for (hits_a) |h| try testing.expect(nodeInGraph(@intCast(h.?), "g1"));
    const hits_b = try t7.ints(ga, s.b, "CALL geode.fts.search('docs', 'apple') YIELD node RETURN node");
    for (hits_b) |h| try testing.expect(nodeInGraph(@intCast(h.?), "g2"));
}

fn nodeInGraph(id: u64, graph: []const u8) bool {
    for (t7.nodesOf(graph, "Doc")) |n| if (n == id) return true;
    return false;
}

test "SONNY-7103: same-named fulltext indexes in two graphs are independent, and a search answers only its graph's rows" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    const s = try sessions(&f, "m");
    try seed(ga, s);

    // Each graph's engine is its own.
    const adapter = graph_store.getGlobalAdapter().?;
    try testing.expect(adapter.getFulltextIndexNamed("g1", "docs") != null);
    try testing.expect(adapter.getFulltextIndexNamed("g2", "docs") != null);
    try testing.expect(adapter.getFulltextIndexNamed(graph_store.DEFAULT_GRAPH_NAME, "docs") == null);
    try expectIsolated(ga, s, "seeded");

    // SET maintains the writer's graph's index only.
    try runs(ga, s.b, "MATCH (n:Doc) WHERE n.k = 21 SET n.body = 'apple beta damson'");
    try expectRows(ga, s.b, "SET in g2", "CALL geode.fts.search('docs', 'damson')", 1);
    try expectRows(ga, s.a, "SET in g2", "CALL geode.fts.search('docs', 'damson')", 0);

    // Rebuild rebuilds the session graph's index from its own nodes only.
    try expectRows(ga, s.a, "rebuild g1", "CALL geode.fts.rebuild('docs')", 1);
    const rebuilt = try t7.ints(ga, s.a, "CALL geode.fts.rebuild('docs') YIELD nodes_indexed RETURN nodes_indexed");
    try testing.expectEqual(@as(?i64, 1), rebuilt[0]);
    try expectRows(ga, s.a, "after rebuild g1", "CALL geode.fts.search('docs', 'apple')", 1);
    try expectRows(ga, s.b, "after rebuild g1", "CALL geode.fts.search('docs', 'apple')", 2);

    // DROP INDEX in g1 drops g1's; g2's answers on.
    try runs(ga, s.a, "DROP INDEX docs");
    try refused(ga, s.a, "CALL geode.fts.search('docs', 'apple')", null);
    try expectRows(ga, s.b, "after DROP in g1", "CALL geode.fts.search('docs', 'apple')", 2);
    try testing.expect(adapter.getFulltextIndexNamed("g2", "docs") != null);
    // A write to g1 after its index is gone does not reach g2's.
    try runs(ga, s.a, "CREATE (:Doc {k: 11, body: 'apple elder'})");
    try expectRows(ga, s.b, "write in g1 after DROP", "CALL geode.fts.search('docs', 'elder')", 0);
}

test "SONNY-7103: a node of another graph that reached a graph's engine is never a hit" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    const s = try sessions(&f, "x");
    try seed(ga, s);

    // Put a g2 node into g1's engine, as a defective write path would: the
    // maintenance call takes the graph it is told, not the node's.
    const g2_ids = t7.nodesOf("g2", "Doc");
    try testing.expect(g2_ids.len == 2);
    var labels = [_][]const u8{"Doc"};
    for (g2_ids) |id| try fts_index_ops.maintainFulltextOnWrite(ga, "g1", id, &labels, .upsert);
    const adapter = graph_store.getGlobalAdapter().?;
    const g1_engine = adapter.getFulltextIndexNamed("g1", "docs").?;
    const raw = try g1_engine.search("beta", 10);
    defer g1_engine.allocator.free(raw);
    try testing.expect(raw.len > 0); // the engine holds the foreign postings

    try expectRows(ga, s.a, "foreign postings", "CALL geode.fts.search('docs', 'beta')", 0);
    try expectRows(ga, s.a, "foreign postings", "CALL geode.fts.phrase('docs', 'apple beta')", 0);
    try expectRows(ga, s.a, "foreign postings", "CALL geode.fts.search('docs', 'apple')", 1);
}

test "SONNY-7103: graph-scoped fulltext indexes survive a restart, and writes after it reach their own graph's index" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    {
        const s = try sessions(&f, "r");
        try seed(ga, s);
        try expectIsolated(ga, s, "before the restart");
    }

    try t7.restart(&f);
    const s = try sessions(&f, "q");
    try expectIsolated(ga, s, "after the restart");

    // The first writes after the restart: each reaches its own graph's index
    // (the label registry is re-armed per graph from the catalog).
    try runs(ga, s.a, "CREATE (:Doc {k: 12, body: 'fig gamma'})");
    try runs(ga, s.b, "CREATE (:Doc {k: 22, body: 'fig delta'})");
    try expectRows(ga, s.a, "write after restart", "CALL geode.fts.search('docs', 'gamma')", 1);
    try expectRows(ga, s.b, "write after restart", "CALL geode.fts.search('docs', 'gamma')", 0);
    try expectRows(ga, s.b, "write after restart", "CALL geode.fts.search('docs', 'delta')", 1);
    try expectRows(ga, s.a, "write after restart", "CALL geode.fts.search('docs', 'delta')", 0);
    try expectRows(ga, s.a, "write after restart", "CALL geode.fts.search('docs', 'fig')", 1);
    try expectRows(ga, s.b, "write after restart", "CALL geode.fts.search('docs', 'fig')", 1);

    // DROP after the restart is still per graph.
    try runs(ga, s.b, "DROP INDEX docs");
    try expectRows(ga, s.a, "DROP in g2 after restart", "CALL geode.fts.search('docs', 'fig')", 1);
    try refused(ga, s.b, "CALL geode.fts.search('docs', 'fig')", null);

    // And once more across a restart: g2's drop holds, g1's index stays.
    try t7.restart(&f);
    const s2 = try sessions(&f, "p");
    try expectRows(ga, s2.a, "second restart", "CALL geode.fts.search('docs', 'apple')", 1);
    try refused(ga, s2.b, "CALL geode.fts.search('docs', 'apple')", null);
}

test "SONNY-7103: the fulltext statements lock and authorize the session's graph" {
    const query_traits = geode.query_traits;
    const Case = struct { query: []const u8, session: []const u8, lock: []const u8 };
    const cases = [_]Case{
        .{ .query = "CREATE INDEX i FOR (n:Doc) ON (n.body) USING fulltext", .session = "g1", .lock = "g1" },
        .{ .query = "CALL geode.fts.search('i', 'x')", .session = "g1", .lock = "g1" },
        .{ .query = "CALL geode.fts.phrase('i', 'x y')", .session = "g2", .lock = "g2" },
        .{ .query = "CALL geode.fts.proximity('i', 'x y', 2)", .session = "g2", .lock = "g2" },
        .{ .query = "CALL geode.fts.rebuild('i')", .session = "g1", .lock = "g1" },
        .{ .query = "USE GRAPH g2; CALL geode.fts.search('i', 'x')", .session = "g1", .lock = "g2" },
    };
    for (cases) |c| {
        var parsed = try geode.parseGql(c.query, testing.allocator);
        defer parsed.deinit();
        const analysis = query_traits.analyzeProgram(&parsed.program);
        const plan = query_traits.statementPlan(&parsed.program, &analysis, c.session, graph_store.DEFAULT_GRAPH_NAME, .grpc);
        if (!std.mem.eql(u8, plan.lock_graph, c.lock)) std.debug.print("{s} (session {s}): lock {s}; expected {s}\n", .{ c.query, c.session, plan.lock_graph, c.lock });
        try testing.expectEqualStrings(c.lock, plan.lock_graph);
        try testing.expect(!plan.spans_graphs);
    }
}
