// CANARY: REQ=REQ-SONNY-RETRIEVAL-READY-001; FEATURE="RetrievalReady"; ASPECT=Procedure; STATUS=TESTED; TEST=tests/test_retrieval_ready.zig; OWNER=execution; UPDATED=2026-12-30
const std = @import("std");
const geode = @import("geode");
const t = std.testing;
const a = t.allocator;
const h = @import("sonny738_write_harness.zig");
const manager = geode.index_manager;
const Result = h.execution.ExecutionResult;
const full =
    \\{"graph":"default","labels":["Doc"],"fts_index":"texts","vector_index":"vectors",
    \\"min_node_count":2,"min_edge_count":1,"min_fts_coverage":1.0,"min_vector_coverage":1.0,
    \\"plan_probes":["CALL geode.fts.search('texts','kestrel',5)"]}
;
const pair = "CREATE (:Doc {i: 1, body: 'kestrel nest', emb: vectorf32([0.0,2.0])})-[:CITES]->(:Doc {i: 2, body:'kestrel flight', emb: vectorf32([1.0,2.0])})";
const add = "CREATE (:Doc {i: 3,body:'kestrel sky'})";
const fts = "CREATE INDEX texts FOR (n:Doc) ON (n.body) USING fulltext";
const vec = "CREATE INDEX vectors ON Doc (emb) USING vector WITH (metric = 'l2')";
const coverage = "CALL geode.retrieval.coverage('Doc','emb')";

fn ready(s: *h.Session, spec: []const u8) !Result {
    const aa = s.arena.allocator();
    const escaped = try std.mem.replaceOwned(u8, aa, spec, "'", "''");
    return s.runWith(a, try std.fmt.allocPrint(aa, "CALL geode.retrieval.ready('{s}')", .{escaped}));
}
fn fails(r: Result, reason: []const u8) !void {
    try t.expectEqual(@as(usize, 1), r.rows.len);
    try t.expect(!r.rows[0][0].Bool);
    try t.expect(std.mem.indexOf(u8, r.rows[0][1].Str, reason) != null);
}

test "SONNY-779 two indexes, counts, coverage, probes and stable identities are required together" {
    h.execution.initEvaluator();
    var s = try h.Session.init(.persisted);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try s.execAs(null, null, pair);
    var missing = try ready(&s, full);
    defer missing.deinit(a);
    try fails(missing, "fts");
    try fails(missing, "vector");
    try s.execAs(null, null, fts);
    try s.execAs(null, null, vec);
    var first = try ready(&s, full);
    defer first.deinit(a);
    const row = first.rows[0];
    try t.expectEqual(@as(usize, 10), first.columns.len);
    if (!row[0].Bool) std.debug.print("Unexpected negative verdict: {s}\n", .{row[1].Str});
    try t.expect(row[0].Bool);
    try t.expectEqual(@as(i64, 2), row[2].Int);
    try t.expectEqual(@as(i64, 1), row[3].Int);
    try t.expect(row[4].Str.len > 0 and row[5].Str.len > 0);
    try t.expectEqual(@as(f64, 1), row[6].Double);
    try t.expectEqual(@as(f64, 1), row[7].Double);
    try t.expect(row[8].Bool and row[9].Int > 0);
    var repeated = try ready(&s, full);
    defer repeated.deinit(a);
    try t.expectEqualStrings(row[4].Str, repeated.rows[0][4].Str);
    try t.expectEqualStrings(row[5].Str, repeated.rows[0][5].Str);
    try s.execAs(null, null, add);
    var incomplete = try ready(&s, full);
    defer incomplete.deinit(a);
    try fails(incomplete, "vector_coverage");
    try t.expect(!std.mem.eql(u8, row[4].Str, incomplete.rows[0][4].Str));
    try t.expectEqualStrings(row[5].Str, incomplete.rows[0][5].Str);
    var detail = try s.runWith(a, coverage);
    defer detail.deinit(a);
    try t.expectEqual(@as(usize, 7), detail.columns.len);
    try t.expectEqual(@as(i64, 2), detail.rows[0][0].Int);
    try t.expectEqual(@as(i64, 3), detail.rows[0][1].Int);
    try t.expectApproxEqAbs(@as(f64, 2.0 / 3.0), detail.rows[0][2].Double, 1e-9);
    try t.expectEqualStrings("vectors", detail.rows[0][3].Str);
    try t.expect(detail.rows[0][5].Int > 0);
    try t.expectEqualStrings("live", detail.rows[0][6].Str);
}

test "SONNY-779 strict tenants see only authorized rows, edges, probe results and coverage" {
    h.execution.initEvaluator();
    var s = try h.Session.init(.tenant_scoped);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try s.execAs(h.tenant_a, null, pair);
    try s.execAs(h.tenant_b, null, add);
    try s.execAs(null, null, fts);
    try s.execAs(null, null, vec);
    const before = geode.tenancy.isStrictTenancy();
    geode.tenancy.setStrictTenancy(true);
    defer geode.tenancy.setStrictTenancy(before);
    const aa = s.arena.allocator();
    const shaped = try with(aa, full, "\"plan_probes\"", try with(aa, shape, "4096", "2"));
    try t.expectError(error.TenantScopeRequired, ready(&s, shaped));
    try t.expectError(error.TenantScopeRequired, ready(&s, full));
    try t.expectError(error.TenantScopeRequired, s.run(coverage));
    s.ctx.tenant_id = h.tenant_a;
    try requireReady(&s, shaped);
    var one = try ready(&s, full);
    defer one.deinit(a);
    try t.expect(one.rows[0][0].Bool);
    try t.expectEqual(@as(i64, 2), one.rows[0][2].Int);
    try t.expectEqual(@as(i64, 1), one.rows[0][3].Int);
    s.ctx.tenant_id = h.tenant_b;
    // The text hit in this tenant cannot be paired with the other
    // tenant's vectors, even when both tenants use the same index.
    var no_neighbor = try ready(&s, shaped);
    defer no_neighbor.deinit(a);
    try fails(no_neighbor, "plan_probe");
    try t.expect(!no_neighbor.rows[0][8].Bool);
    var two = try ready(&s, full);
    defer two.deinit(a);
    try fails(two, "min_node_count");
    try fails(two, "min_edge_count");
    try fails(two, "vector_coverage");
    try t.expectEqual(@as(i64, 1), two.rows[0][2].Int);
    try t.expectEqual(@as(i64, 0), two.rows[0][3].Int);
    var detail = try s.runWith(a, coverage);
    defer detail.deinit(a);
    try t.expectEqual(@as(i64, 0), detail.rows[0][0].Int);
    try t.expectEqual(@as(i64, 1), detail.rows[0][1].Int);
}

const knn = "MATCH (n:Doc) WHERE id(n) IN knn('emb', vectorf32([-0.5, 1.0]), 1, 'l2') RETURN n";
const fquery = "CALL geode.fts.search('texts','kestrel',5)";

fn with(a2: std.mem.Allocator, original: []const u8, old: []const u8, new: []const u8) ![]const u8 {
    try t.expect(std.mem.indexOf(u8, original, old) != null);
    return try std.mem.replaceOwned(u8, a2, original, old, new);
}
fn requireReady(s: *h.Session, spec: []const u8) !void {
    var reply = try ready(s, spec);
    defer reply.deinit(a);
    if (!reply.rows[0][0].Bool) std.debug.print("Unexpected readiness failure: {s}\n", .{reply.rows[0][1].Str});
    try t.expect(reply.rows[0][0].Bool);
    try t.expectEqualStrings("", reply.rows[0][1].Str);
    try t.expect(reply.rows[0][8].Bool);
}
fn setup(s: *h.Session) !void {
    for ([_][]const u8{ pair, fts, vec }) |q| try s.execAs(null, null, q);
}

test "SONNY-779 only supported indexed plans with a live visible hit pass, with no scan or statement fallback" {
    h.execution.initEvaluator();
    var s = try h.Session.init(.persisted);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try setup(&s);
    const aa = s.arena.allocator();
    try requireReady(&s, try with(aa, full, fquery, fquery ++ "\",\"" ++ knn));
    try requireReady(&s, try with(aa, full, fquery, knn));
    for ([_][]const u8{
        "CALL geode.fts.search('texts','badger',1)",
        "CALL geode.fts.search('other','kestrel',1)",
        "CALL geode.fts.search('texts','kestrel',101)",
        "CALL geode.fts.search('texts','kestrel',1) YIELD node_id",
        "CALL geode.fts.search('texts','kestrel',1); RETURN 1",
        "RETURN 1",
        "MATCH (n:Doc) RETURN n",
        "this is not a plan",
        try with(aa, knn, "Doc", "Book"),
        try with(aa, knn, "emb", "other"),
        try with(aa, knn, "1.0", "1.0,1.0"),
        try with(aa, knn, "l2", "cosine"),
        try with(aa, knn, "1, 'l2'", "0, 'l2'"),
        try with(aa, knn, "-0.5", "id(n)"),
        try with(aa, knn, "RETURN n", "RETURN n LIMIT 0"),
        try with(aa, knn, "RETURN n", "WITH n RETURN n"),
    }) |q| {
        var negative = try ready(&s, try with(aa, full, fquery, q));
        defer negative.deinit(a);
        if (negative.rows[0][0].Bool) std.debug.print("Unexpected plan accepted: {s}\n", .{q});
        try fails(negative, "plan_probe");
        try t.expect(!negative.rows[0][8].Bool);
    }
    var absent = try ready(&s, try with(aa, full, "\"" ++ fquery ++ "\"", ""));
    defer absent.deinit(a);
    try fails(absent, "plan_probe");
    try requireReady(&s, full);
}

test "SONNY-779 invalid specs fail before scanning and expected digests and generation fail closed" {
    h.execution.initEvaluator();
    var s = try h.Session.init(.persisted);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try setup(&s);
    const aa = s.arena.allocator();
    for ([_][]const u8{
        "",                                              "{}",                                                                             "{\"graph\":",                                                                  try with(aa, full, "default", "other"),
        try with(aa, full, "[\"Doc\"]", "[]"),           try with(aa, full, "[\"Doc\"]", "[\"Doc\",\"Doc\"]"),                             try with(aa, full, "1.0", "1.01"),                                              try with(aa, full, "1.0", "-0.1"),
        try with(aa, full, "min_node_count", "unknown"), try with(aa, full, "\"min_edge_count\":1", "\"expected_edge_digest\":\"short\""), try with(aa, full, "\"min_edge_count\":1", "\"expected_vector_generation\":0"),
    }) |spec| try t.expectError(error.InvalidArgs, ready(&s, spec));

    var result = try ready(&s, full);
    defer result.deinit(a);
    var detail = try s.runWith(a, coverage);
    defer detail.deinit(a);
    const id = detail.rows[0][5].Int;
    const keys = "\"expected_node_digest\":\"{s}\",\"expected_edge_digest\":\"{s}\",\"expected_vector_generation\":{d},\"plan_probes\"";
    const pinned = try with(aa, full, "\"plan_probes\"", try std.fmt.allocPrint(aa, keys, .{ result.rows[0][4].Str, result.rows[0][5].Str, id }));
    try requireReady(&s, pinned);
    const wrong = try with(aa, full, "\"plan_probes\"", try std.fmt.allocPrint(aa, keys, .{ "0" ** 64, "0" ** 64, id + 1 }));
    var no = try ready(&s, wrong);
    defer no.deinit(a);
    try fails(no, "node_digest");
    try fails(no, "edge_digest");
    try fails(no, "vector generation changed");
    try requireReady(&s, pinned);
}

test "SONNY-779 cancellation and the read budget stop qualification without a retained index handle" {
    h.execution.initEvaluator();
    var s = try h.Session.init(.persisted);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try setup(&s);
    var stop = std.atomic.Value(bool).init(true);
    {
        geode.read_budget.setStreamCancelSource(&stop);
        defer geode.read_budget.setStreamCancelSource(null);
        try t.expectError(error.ReadQueryCancelled, ready(&s, full));
        try t.expectError(error.ReadQueryCancelled, s.run(coverage));
    }
    {
        geode.read_budget.setBudgetBytesForTest(1);
        defer geode.read_budget.setBudgetBytesForTest(0);
        try t.expectError(error.ReadQueryBudgetExceeded, ready(&s, full));
        try t.expectError(error.ReadQueryBudgetExceeded, s.run(coverage));
    }
    try requireReady(&s, full);
}

test "SONNY-779 RLS applies to node and edge counts, both indexes and the actual probe hits" {
    h.execution.initEvaluator();
    var s = try h.Session.init(.rls_policy);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try s.seed();
    try s.execAs(null, null, "CREATE (:Doc:Hidden {i: 44,body:'peregrine dive',emb:vectorf32([-0.5,1.0])})-[:CITES]->(:Doc:Hidden {i: 45,body:'peregrine rest',emb:vectorf32([0.0,1.0])})");
    try setup(&s);
    const aa = s.arena.allocator();
    var bob = try ready(&s, full);
    defer bob.deinit(a);
    try t.expect(bob.rows[0][0].Bool);
    try t.expectEqual(@as(i64, 2), bob.rows[0][2].Int);
    try t.expectEqual(@as(i64, 1), bob.rows[0][3].Int);
    const live = try s.run(knn);
    try t.expectEqual(@as(usize, 1), live.rows.len);
    try requireReady(&s, try with(aa, full, fquery, knn));
    try requireReady(&s, try with(aa, full, "\"plan_probes\"", try with(aa, shape, "4096", "2")));
    const limited = try with(aa, full, "kestrel", "peregrine");
    var denied = try ready(&s, limited);
    defer denied.deinit(a);
    try fails(denied, "plan_probe");
    var detail = try s.runWith(a, "CALL geode.retrieval.coverage('Doc','body') YIELD indexed, total, coverage");
    defer detail.deinit(a);
    try t.expectEqual(@as(i64, 2), detail.rows[0][0].Int);
    try t.expectEqual(@as(i64, 2), detail.rows[0][1].Int);
    try t.expectEqual(@as(f64, 1), detail.rows[0][2].Double);
    s.ctx.user = "ava";
    var ava = try ready(&s, limited);
    defer ava.deinit(a);
    try t.expect(ava.rows[0][0].Bool);
    try t.expectEqual(@as(i64, 4), ava.rows[0][2].Int);
    try t.expectEqual(@as(i64, 2), ava.rows[0][3].Int);
    try t.expect(!std.mem.eql(u8, bob.rows[0][4].Str, ava.rows[0][4].Str));
    try t.expect(!std.mem.eql(u8, bob.rows[0][5].Str, ava.rows[0][5].Str));
}

test "SONNY-779 a named vector rebuild needs a new generation pin and rollback restores the old verdict" {
    h.execution.initEvaluator();
    var s = try h.Session.init(.persisted);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try setup(&s);
    const aa = s.arena.allocator();
    var detail = try s.runWith(a, coverage);
    defer detail.deinit(a);
    const id = detail.rows[0][5].Int;
    const pin = try with(aa, full, "\"plan_probes\"", try std.fmt.allocPrint(aa, "\"expected_vector_generation\":{d},\"plan_probes\"", .{id}));
    try requireReady(&s, pin);
    try s.execAs(null, null, "CALL geode.vector.rebuild('vectors')");
    var stale = try ready(&s, pin);
    defer stale.deinit(a);
    try fails(stale, "vector generation changed");
    try requireReady(&s, full);
    try s.execAs(null, null, "CALL geode.vector.rollback('vectors')");
    try requireReady(&s, pin);
}

test "SONNY-779 coverage distinguishes missing and empty indexes and scopes tenant-only KNN queries" {
    h.execution.initEvaluator();
    var s = try h.Session.init(.tenant_scoped);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    const before = geode.tenancy.isStrictTenancy();
    defer geode.tenancy.setStrictTenancy(before);
    try s.execAs(h.tenant_a, null, pair);
    try s.execAs(h.tenant_b, null, add);
    s.ctx.tenant_id = h.tenant_a;
    var missing = try s.runWith(a, coverage);
    defer missing.deinit(a);
    try t.expectEqualStrings("missing", missing.rows[0][6].Str);
    try t.expectEqual(@as(i64, 2), missing.rows[0][1].Int);
    try t.expectEqual(@as(f64, 0), missing.rows[0][2].Double);
    try s.execAs(null, null, fts);
    try s.execAs(null, null, vec);
    geode.tenancy.setStrictTenancy(true);
    const aa = s.arena.allocator();
    const q = try with(aa, full, fquery, knn);
    try requireReady(&s, q);
    s.ctx.tenant_id = h.tenant_b;
    var other = try ready(&s, q);
    defer other.deinit(a);
    try fails(other, "plan_probe");
    s.ctx.tenant_id = "empty";
    var empty = try ready(&s, q);
    defer empty.deinit(a);
    try fails(empty, "min_node_count");
    try fails(empty, "plan_probe");
    try t.expectEqual(@as(f64, 0), empty.rows[0][6].Double);
    try t.expectEqual(@as(f64, 0), empty.rows[0][7].Double);
}

test "SONNY-808 named parameters bind exact strings for both retrieval procedures" {
    h.execution.initEvaluator();
    var s = try h.Session.init(.persisted);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try s.execAs(null, null, pair);
    try s.execAs(null, null, fts);
    try s.execAs(null, null, vec);

    const ready_call = "CALL geode.retrieval.ready($spec)";
    s.ctx.query_param_names = &.{"spec"};
    s.ctx.query_param_values = &.{.{ .Str = full }};
    var verdict = try s.runWith(a, ready_call);
    defer verdict.deinit(a);
    try t.expect(verdict.rows[0][0].Bool);
    s.ctx.query_param_values = &.{.{ .Int = 1 }};
    try t.expectError(error.TypeMismatch, s.run(ready_call));
    s.ctx.query_param_values = &.{.{ .Str = "{}" }};
    try t.expectError(error.InvalidArgs, s.run(ready_call));

    const detail_call = "CALL geode.retrieval.coverage($category,$field)";
    s.ctx.query_param_names = &.{ "field", "category" };
    s.ctx.query_param_values = &.{ .{ .Str = "emb" }, .{ .Str = "Doc" } };
    var report = try s.runWith(a, detail_call);
    defer report.deinit(a);
    try t.expectEqual(@as(usize, 1), report.rows.len);
    try t.expectEqualStrings("vectors", report.rows[0][3].Str);
    try t.expectEqual(@as(f64, 1), report.rows[0][2].Double);
    s.ctx.query_param_values = &.{ .{ .Bool = true }, .{ .Str = "Doc" } };
    try t.expectError(error.TypeMismatch, s.run(detail_call));
}

const shape = "\"knn_probe\":{\"label\":\"Doc\",\"property\":\"emb\",\"dimension\":4096,\"metric\":\"l2\"},\"plan_probes\"";
test "SONNY-779 run a 4096-dimensional live KNN check without uploading source embeddings" {
    h.execution.initEvaluator();
    var s = try h.Session.init(.persisted);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    const aa = s.arena.allocator();
    const basis = "1" ++ ",0" ** 4095;
    const docs = try with(aa, try with(aa, pair, "0.0,2.0", basis), "1.0,2.0", basis);
    for ([_][]const u8{ docs, fts, vec }) |stmt| try s.execAs(null, null, stmt);
    const spec = try with(aa, full, "\"plan_probes\"", shape);
    try requireReady(&s, spec);
    for ([_][]const u8{
        try with(aa, shape, "4096", "4095"),
        try with(aa, shape, "l2", "cosine"),
        try with(aa, shape, "Doc", "Other"),
        try with(aa, shape, "emb", "unrelated"),
    }) |wrong| {
        var rejected = try ready(&s, try with(aa, full, "\"plan_probes\"", wrong));
        defer rejected.deinit(a);
        try fails(rejected, "plan_probe");
    }
    const eight = ("\"" ++ fquery ++ "\",") ** 7 ++ "\"" ++ fquery ++ "\"";
    try t.expectError(error.InvalidArgs, ready(&s, try with(aa, spec, "\"" ++ fquery ++ "\"", eight)));
    var missing = try ready(&s, try with(aa, spec, "\"" ++ fquery ++ "\"", ""));
    defer missing.deinit(a);
    try fails(missing, "plan_probe");
    var no_text = try ready(&s, try with(aa, spec, "kestrel", "badger"));
    defer no_text.deinit(a);
    try fails(no_text, "plan_probe");
    for ([_][]const u8{
        try with(aa, shape, "4096", "4097"),
        try with(aa, shape, "4096", "0"),
        try with(aa, shape, "l2", "guess"),
        try with(aa, shape, "emb", ""),
    }) |invalid| try t.expectError(error.InvalidArgs, ready(&s, try with(aa, full, "\"plan_probes\"", invalid)));
    try requireReady(&s, spec);
}

test "SONNY-781 named full-text inputs preserve limits and result columns" {
    h.execution.initEvaluator();
    var s = try h.Session.init(.persisted);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try s.execAs(null, null, pair);
    try s.execAs(null, null, fts);
    const call = "CALL geode.fts.search($indexName,$words,$hitCount)";
    try t.expectError(error.MissingParameter, s.run(call));
    s.ctx.query_param_names = &.{ "words", "hitCount", "indexName" };
    s.ctx.query_param_values = &.{ .{ .Str = "kestrel" }, .{ .Int = 1 }, .{ .Str = "texts" } };
    var one = try s.runWith(a, call);
    defer one.deinit(a);
    try t.expectEqual(@as(usize, 1), one.rows.len);
    try t.expectEqualStrings("node", one.columns[0]);
    try t.expectEqualStrings("score", one.columns[1]);
    try t.expect(one.rows[0][1].Double > 0);
    var both = try s.runWith(a, "CALL geode.fts.search('texts',$words)");
    defer both.deinit(a);
    try t.expectEqual(@as(usize, 2), both.rows.len);
    s.ctx.query_param_values = &.{ .{ .Str = "kestrel's nest" }, .{ .Int = 2 }, .{ .Str = "texts" } };
    var quoted = try s.runWith(a, call);
    defer quoted.deinit(a);
    var literal = try s.runWith(a, "CALL geode.fts.search('texts','kestrel''s nest',2)");
    defer literal.deinit(a);
    try t.expect(quoted.rows.len != 0);
    try t.expectEqual(literal.rows.len, quoted.rows.len);
    for (literal.rows, quoted.rows) |expected, actual| {
        try t.expectEqual(expected[0].Int, actual[0].Int);
        try t.expectEqual(expected[1].Double, actual[1].Double);
    }
    s.ctx.query_param_values = &.{ .{ .Int = 1 }, .{ .Int = 2 }, .{ .Str = "texts" } };
    try t.expectError(error.TypeMismatch, s.run(call));
    s.ctx.query_param_values = &.{ .{ .Str = "nest" }, .{ .Int = -1 }, .{ .Str = "texts" } };
    try t.expectError(error.InvalidArgs, s.run(call));
    s.ctx.query_param_values = &.{ .{ .Str = "nest" }, .{ .Str = "2" }, .{ .Str = "texts" } };
    try t.expectError(error.TypeMismatch, s.run(call));
    s.ctx.query_param_values = &.{ .{ .Str = "nest" }, .{ .Int = 2 }, .{ .Bool = false } };
    try t.expectError(error.TypeMismatch, s.run(call));
}

// CANARY: REQ=REQ-SONNY-779-BOUND-BM25; FEATURE="RetrievalReady"; ASPECT=BoundedKeywordRead; STATUS=TESTED; TEST=tests/test_retrieval_ready.zig; OWNER=execution; UPDATED=2026-12-31
fn checkKeywordView(ctx: h.execution.ExecutionContext, query: []const u8, eligible: bool) !void {
    const traits = geode.query_traits;
    const graph = h.graph_store.DEFAULT_GRAPH_NAME;
    var parsed = try geode.parseGql(query, a);
    defer parsed.deinit();
    const program = &parsed.program;
    const analysis = traits.analyzeProgram(program);
    for ([_]traits.HandlerTransport{ .quic, .grpc }) |transport| {
        const plan = traits.statementPlan(program, &analysis, graph, graph, transport);
        // A plan without the current request's bindings may be reused.
        try t.expect(plan.needs_store_lock);
        try t.expect(!plan.point_read);
        try t.expectEqual(eligible, traits.pointReadWithBindings(plan, program, ctx));
    }
}

test "SONNY-779 bound keyword read checks the current words before sharing the index view" {
    var s = try h.Session.init(.in_memory);
    defer s.deinit();
    const lookup = "CALL geode.fts.search('bodies',$words,1)";
    try checkKeywordView(s.ctx, lookup, false);
    s.ctx.query_param_names = &.{ "other", "words" };
    s.ctx.query_param_values = &.{ .{ .Str = "k" }, .{ .Str = "kestrel" } };
    try checkKeywordView(s.ctx, lookup, true);
    for ([_][]const u8{
        "CALL geode.fts.search('bodies',$words)",
        "CALL geode.fts.search('bodies',$words,0)",
        "CALL geode.fts.search('bodies',$words,101)",
        "CALL geode.fts.search('bodies',$words,$other)",
        "CALL geode.fts.search($other,$words,1)",
        lookup ++ " YIELD node, score",
        "USE GRAPH other; " ++ lookup,
        lookup ++ "; MATCH (n) RETURN n",
        "CREATE (:Doc); " ++ lookup,
    }) |query| try checkKeywordView(s.ctx, query, false);
    s.ctx.query_param_values = &.{ .{ .Str = "k" }, .{ .Str = "z" ** 256 } };
    try checkKeywordView(s.ctx, lookup, true);
    s.ctx.query_param_values = &.{ .{ .Str = "k" }, .{ .Str = "z" ** 257 } };
    try checkKeywordView(s.ctx, lookup, false);
    s.ctx.query_param_values = &.{ .{ .Str = "k" }, .{ .Int = 1 } };
    try checkKeywordView(s.ctx, lookup, false);
    s.ctx.query_param_values = &.{.{ .Str = "k" }};
    try checkKeywordView(s.ctx, lookup, false);
}

// CANARY: REQ=REQ-SONNY-RETRIEVAL-READY-001; FEATURE="RetrievalReady"; ASPECT=TenantCoverageBatches; STATUS=TESTED; TEST=tests/test_retrieval_ready.zig; OWNER=execution; UPDATED=2026-12-31
test "SONNY-779 a tenant scan can stop between batches and start over with independent rows" {
    h.execution.initEvaluator();
    var s = try h.Session.init(.tenant_scoped);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try s.execAs(h.tenant_a, null, "UNWIND range(0, 260) AS i CREATE (:Doc {i:i, body:'gull shore', emb:vectorf32([1.0,2.0])})");
    try s.execAs(h.tenant_b, null, "UNWIND range(0, 258) AS i CREATE (:Doc {i:i, body:'loon lake'})");
    try s.execAs(null, null, fts);
    try s.execAs(null, null, vec);
    const before = geode.tenancy.isStrictTenancy();
    geode.tenancy.setStrictTenancy(true);
    defer geode.tenancy.setStrictTenancy(before);
    s.ctx.tenant_id = h.tenant_b;
    const text = "CALL geode.retrieval.coverage('Doc','body')";
    const Progress = struct {
        batches: usize = 0,
        stop: std.atomic.Value(bool) = .init(false),
        fn report(reader: *anyopaque) void {
            const p: *@This() = @ptrCast(@alignCast(reader));
            p.batches += 1;
            p.stop.store(true, .release);
        }
    };
    {
        var progress = Progress{};
        geode.read_budget.setProgressSink(.{ .reader = &progress, .notify = Progress.report });
        defer geode.read_budget.setProgressSink(null);
        geode.read_budget.setStreamCancelSource(&progress.stop);
        defer geode.read_budget.setStreamCancelSource(null);
        try t.expectError(error.ReadQueryCancelled, s.run(text));
        try t.expectEqual(@as(usize, 1), progress.batches);
    }
    for ([_]bool{ false, true, false }) |first| {
        s.ctx.tenant_id = if (first) h.tenant_a else h.tenant_b;
        const n: i64 = if (first) 260 else 258;
        var body = try s.runWith(a, text);
        defer body.deinit(a);
        try t.expectEqual(n, body.rows[0][0].Int);
        try t.expectEqual(n, body.rows[0][1].Int);
        var emb = try s.runWith(a, coverage);
        defer emb.deinit(a);
        try t.expectEqual(if (first) n else @as(i64, 0), emb.rows[0][0].Int);
        try t.expectEqual(n, emb.rows[0][1].Int);
    }
}

// CANARY: REQ=REQ-SONNY-RETRIEVAL-READY-001; FEATURE="RetrievalReady"; ASPECT=ScopedLabelCandidates; STATUS=TESTED; TEST=tests/test_retrieval_ready.zig; OWNER=execution; UPDATED=2026-12-31
test "SONNY-779 label coverage reads its own candidates and still checks every tenant and property" {
    h.execution.initEvaluator();
    var s = try h.Session.init(.tenant_scoped);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try s.execAs(h.tenant_a, null, "UNWIND range(0, 520) AS i CREATE (:File {i:i,body:'independent text'})");
    try s.execAs(h.tenant_a, null, pair);
    try s.execAs(h.tenant_b, null, add);
    try s.execAs(null, null, fts);
    try s.execAs(null, null, vec);
    const before = geode.tenancy.isStrictTenancy();
    geode.tenancy.setStrictTenancy(true);
    defer geode.tenancy.setStrictTenancy(before);

    const Count = struct {
        batches: usize = 0,
        fn report(reader: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(reader));
            self.batches += 1;
        }
    };
    var counter = Count{};
    geode.read_budget.setProgressSink(.{ .reader = &counter, .notify = Count.report });
    defer geode.read_budget.setProgressSink(null);
    for ([_]bool{ true, false }) |first| {
        s.ctx.tenant_id = if (first) h.tenant_a else h.tenant_b;
        const n: i64 = if (first) 2 else 1;
        var body = try s.runWith(a, "CALL geode.retrieval.coverage('Doc','body')");
        defer body.deinit(a);
        try t.expectEqual(n, body.rows[0][0].Int);
        try t.expectEqual(n, body.rows[0][1].Int);
        var emb = try s.runWith(a, coverage);
        defer emb.deinit(a);
        try t.expectEqual(if (first) n else @as(i64, 0), emb.rows[0][0].Int);
        try t.expectEqual(n, emb.rows[0][1].Int);
    }
    // Only three Doc candidates. The unrelated File rows would add two
    // completed batches to every probe if we hydrated the whole database.
    try t.expectEqual(@as(usize, 0), counter.batches);
}

test "SONNY-779 projected snapshots keep graph and tenant on a cache miss without publishing a partial row" {
    h.execution.initEvaluator();
    var s = try h.Session.init(.tenant_scoped);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try s.execAs(h.tenant_a, null, pair);
    const graph = h.graph_store.DEFAULT_GRAPH_NAME;
    const store = h.graph_store.getGlobalStore(a);
    const ids = (try store.snapshotNodesByLabel(a, graph, "Doc")) orelse return error.MissingLabels;
    defer a.free(ids);
    try t.expectEqual(@as(usize, 2), ids.len);
    const id = ids[0];
    for ([_]bool{ false, true }) |evicted| {
        if (evicted) store.nodes.remove(id);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const meta = (try store.snapshotProbeFields(&arena, id, .metadata)) orelse return error.MissingMetadata;
        try t.expectEqualStrings(graph, meta.graph_name);
        try t.expectEqualStrings(h.tenant_a, meta.tenant_id);
        try t.expectEqualStrings("Doc", meta.labels[0]);
        try t.expectEqual(@as(usize, 0), meta.properties.count());
        const limited = (try store.snapshotProbeFields(&arena, id, .{ .property = "emb" })) orelse return error.MissingVector;
        try t.expectEqualStrings(h.tenant_a, limited.tenant_id);
        try t.expectEqual(@as(usize, 1), limited.properties.count());
        try t.expect(limited.properties.get("emb") != null);
        const hidden = (try store.snapshotProbeFields(&arena, id, .{ .property = h.graph_store.INTERNAL_TENANT_ID_PROPERTY_KEY })) orelse return error.MissingMetadata;
        try t.expectEqualStrings(h.tenant_a, hidden.tenant_id);
        try t.expectEqual(@as(usize, 0), hidden.properties.count());
        const full_row = (try store.snapshotForProbe(&arena, id)) orelse return error.MissingRow;
        try t.expect(full_row.properties.get("emb") != null);
        try t.expect(full_row.properties.get("body") != null);
        try t.expect(full_row.properties.get("i") != null);
        try t.expectEqualStrings(h.tenant_a, full_row.tenant_id);
    }
}
