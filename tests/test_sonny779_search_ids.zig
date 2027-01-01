const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const harness = @import("node_scan_stream_harness.zig");
const planned = geode.planned_read_runtime;

test "SONNY-779: id candidate filter preserves label, scope, order and duplicate semantics" {
    harness.silenceEngineLogs();
    var h = try harness.Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    try h.seed(&.{
        "CREATE (:Doc {owner: 'a', scope: 'r', n: 1})",
        "CREATE (:Doc {owner: 'a', scope: 's', n: 2})",
        "CREATE (:Doc {owner: 'a', scope: 'r', n: 3})",
        "CREATE (:Doc {owner: 'a', scope: 'r', n: 4})",
        "CREATE (:Other {owner: 'a', scope: 'r', n: 5})",
    });
    var ids = try h.run("MATCH (n) RETURN id(n), n.n ORDER BY n.n");
    defer ids.deinit(aa);
    try testing.expectEqual(@as(usize, 5), ids.rows.len);
    const set = try std.fmt.allocPrint(aa, "[{d},{d},{d},{d},{d}]", .{
        ids.rows[3][0].Int, ids.rows[0][0].Int, ids.rows[3][0].Int, ids.rows[1][0].Int, ids.rows[4][0].Int,
    });
    planned.resetPathRowsMaterialized();
    var matches = try h.run(try std.fmt.allocPrint(aa, "MATCH (p:Doc) WHERE p.owner = 'a' AND p.scope = 'r' AND id(p) IN {s} RETURN p.n ORDER BY p.n", .{set}));
    defer matches.deinit(aa);
    try testing.expectEqual(@as(usize, 2), matches.rows.len);
    try testing.expectEqual(@as(i64, 1), matches.rows[0][0].Int);
    try testing.expectEqual(@as(i64, 4), matches.rows[1][0].Int);
    try testing.expectEqual(@as(u64, 3), planned.getPathRowsMaterialized());
    var otherwise = try h.run(try std.fmt.allocPrint(aa, "MATCH (p:Doc) WHERE p.n = 3 OR id(p) IN {s} RETURN p.n", .{set}));
    defer otherwise.deinit(aa);
    try testing.expectEqual(@as(usize, 4), otherwise.rows.len);
}

test "SONNY-779: parameterized hit list checks the original scope and falls back for an unmapped id" {
    harness.silenceEngineLogs();
    var h = try harness.Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    try h.seed(&.{
        "CREATE (:Doc {tenant_id: 'a', scope_id: 'r', n: 1})",
        "CREATE (:Doc {tenant_id: 'a', scope_id: 's', n: 2})",
        "CREATE (:Doc {tenant_id: 'b', scope_id: 'r', n: 3})",
        "CREATE (:Doc {tenant_id: 'a', scope_id: 'r', n: 4})",
    });
    var ids = try h.run("MATCH (n:Doc) RETURN id(n), n.n ORDER BY n.n");
    defer ids.deinit(aa);
    try testing.expectEqual(@as(usize, 4), ids.rows.len);
    h.ctx.query_param_names = &.{ "tenant", "scope", "hit0", "hit1", "hit2" };
    var params = [_]geode.value_types.Value{
        .{ .Str = "a" }, .{ .Str = "r" }, ids.rows[0][0], ids.rows[1][0], ids.rows[2][0],
    };
    h.ctx.query_param_values = &params;
    const q = "MATCH (p:Doc) WHERE p.tenant_id=$tenant AND p.scope_id=$scope AND id(p) IN [$hit0,$hit1,$hit2] RETURN id(p),p.n";
    planned.resetPathRowsMaterialized();
    var scoped = try h.run(q);
    defer scoped.deinit(aa);
    try testing.expectEqual(@as(usize, 1), scoped.rows.len);
    try testing.expectEqual(@as(i64, 1), scoped.rows[0][1].Int);
    try testing.expectEqual(@as(u64, 3), planned.getPathRowsMaterialized());

    params[4] = .{ .Int = std.math.maxInt(i64) };
    planned.resetPathRowsMaterialized();
    var cold = try h.run(q);
    defer cold.deinit(aa);
    try testing.expectEqual(@as(usize, 1), cold.rows.len);
    try testing.expectEqual(@as(i64, 1), cold.rows[0][1].Int);
    try testing.expectEqual(@as(u64, 4), planned.getPathRowsMaterialized());
}

test "SONNY-779: a tenant reads only its own hits in the requested label" {
    harness.silenceEngineLogs();
    var h = try harness.Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    // CREATE takes the tenant tag from the handler's active context.
    const previous = geode.execution.pushActiveContext(&h.ctx);
    defer geode.execution.popActiveContext(previous);
    h.ctx.tenant_id = "first";
    try h.seed(&.{ "CREATE (:Doc {scope: 'a', n: 1})", "CREATE (:Doc {scope: 'a', n: 2})", "CREATE (:Other {scope: 'a', n: 3})" });
    var a = try h.run("MATCH (n) RETURN id(n), n.n ORDER BY n.n");
    defer a.deinit(aa);
    try testing.expectEqual(@as(usize, 3), a.rows.len);
    h.ctx.tenant_id = "second";
    try h.seed(&.{"CREATE (:Doc {scope: 'a', n: 4})"});
    var b = try h.run("MATCH (n:Doc) RETURN id(n)");
    defer b.deinit(aa);
    try testing.expectEqual(@as(usize, 1), b.rows.len);
    h.ctx.query_param_names = &.{ "scope", "hit0", "hit1", "hit2" };
    h.ctx.query_param_values = &.{ .{ .Str = "a" }, a.rows[0][0], a.rows[2][0], b.rows[0][0] };
    for ([_][]const u8{ "first", "second" }, [_]i64{ 1, 4 }) |tenant, want| {
        h.ctx.tenant_id = tenant;
        geode.graph_store.resetGetNodesByLabelsCount();
        var hits = try h.run("MATCH (p:Doc) WHERE p.scope=$scope AND id(p) IN [$hit0,$hit1,$hit2] RETURN p.n");
        defer hits.deinit(aa);
        try testing.expectEqual(@as(usize, 1), hits.rows.len);
        try testing.expectEqual(want, hits.rows[0][0].Int);
        try testing.expectEqual(@as(u64, 0), geode.graph_store.getNodesByLabelsCallCount());
    }
}

test "SONNY-779: a capped search reuses an installed read view and direct calls get a fresh snapshot" {
    harness.silenceEngineLogs();
    var h = try harness.Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    const store = geode.graph_store;
    const query = "CALL geode.fts.search('captured', 'fox', 10)";
    try h.seed(&.{
        "CREATE INDEX captured FOR (p:Doc) ON (p.body) USING fulltext",
        "CREATE (:Doc {body: 'fox'})",
    });
    var snapshot = try store.snapshotUnderReadLock(aa, "default");
    defer snapshot.deinit();
    try h.seed(&.{"CREATE (:Doc {body: 'fox'})"});
    store.resetQueryReadSessionInitCount();
    {
        const previous = store.pushActiveQueryReadStore(snapshot.store());
        defer store.popActiveQueryReadStore(previous);
        var inside = try h.run(query);
        defer inside.deinit(aa);
        try testing.expectEqual(@as(u64, 0), store.getQueryReadSessionInitCount());
        try testing.expectEqual(@as(usize, 1), inside.rows.len);
    }
    var fresh = try h.run(query);
    defer fresh.deinit(aa);
    try testing.expectEqual(@as(u64, 1), store.getQueryReadSessionInitCount());
    try testing.expectEqual(@as(usize, 2), fresh.rows.len);
}

// CANARY: REQ=REQ-SONNY-779-BOUND-KNN; FEATURE="VectorKnn"; ASPECT=ScopedCandidates; STATUS=TESTED; TEST=tests/test_sonny779_search_ids.zig; OWNER=execution; UPDATED=2026-12-31
test "SONNY-779: a parameterized KNN hit avoids materializing a cold label" {
    harness.silenceEngineLogs();
    var h = try harness.Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    try h.seed(&.{
        "CREATE (:Doc {n:1, v:vectorf32([1,1])})",
        "CREATE (:Doc {n:2, v:vectorf32([2,1])})",
        "CREATE (:Doc {n:3, v:vectorf32([3,1])})",
        "CREATE (:Doc {n:4, v:vectorf32([4,1])})",
        "CREATE (:Other {n:5, v:vectorf32([5,1])})",
    });
    var needle = [_]geode.value_types.Value{ .{ .Int = 4 }, .{ .Int = 1 } };
    h.ctx.query_param_names = &.{"needle"};
    h.ctx.query_param_values = &.{.{ .List = &needle }};
    const question = "MATCH (n:Doc) WHERE id(n) IN knn('v',vectorf32($needle),1,'l2') RETURN n.n";
    planned.resetPathRowsMaterialized();
    var hits = try h.run(question);
    defer hits.deinit(aa);
    try testing.expectEqual(@as(usize, 1), hits.rows.len);
    try testing.expectEqual(@as(i64, 4), hits.rows[0][0].Int);
    try testing.expectEqual(@as(u64, 1), planned.getPathRowsMaterialized());

    // The query asks for the closest row first, then intersects its label.
    needle[0] = .{ .Int = 5 };
    planned.resetPathRowsMaterialized();
    var outside = try h.run(question);
    defer outside.deinit(aa);
    try testing.expectEqual(@as(usize, 0), outside.rows.len);
    try testing.expectEqual(@as(u64, 0), planned.getPathRowsMaterialized());
}

test "SONNY-779: only the visible tenant can seed the KNN candidate list" {
    harness.silenceEngineLogs();
    var h = try harness.Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    const prev = geode.execution.pushActiveContext(&h.ctx);
    defer geode.execution.popActiveContext(prev);
    h.ctx.tenant_id = "first";
    try h.seed(&.{
        "CREATE (:Doc {n:1, v:vectorf32([1,1])})",
        "CREATE (:Doc {n:2, v:vectorf32([2,1])})",
        "CREATE (:Doc {n:3, v:vectorf32([3,1])})",
        "CREATE (:Doc {n:4, v:vectorf32([4,1])})",
    });
    h.ctx.tenant_id = "second";
    try h.seed(&.{"CREATE (:Doc {n:5, v:vectorf32([5,1])})"});
    const query = "MATCH (d:Doc) WHERE id(d) IN knn('v',vectorf32([5,1]),1,'l2') RETURN d.n";
    for ([_][]const u8{ "first", "second", "first" }, [_]i64{ 4, 5, 4 }) |tenant, want| {
        h.ctx.tenant_id = tenant;
        const before = geode.graph_store.testScanBoxes();
        var result = try h.run(query);
        defer result.deinit(aa);
        try testing.expectEqual(@as(usize, 1), result.rows.len);
        try testing.expectEqual(want, result.rows[0][0].Int);
        // At most the first visible row and the actual hit.
        try testing.expect(geode.graph_store.testScanBoxes() - before <= 2);
    }
    h.ctx.tenant_id = "empty";
    var missing = try h.run("MATCH (d:Doc) WHERE id(d) IN knn('absent',vectorf32([1,1]),1,'l2') RETURN d.n");
    defer missing.deinit(aa);
    try testing.expectEqual(@as(usize, 0), missing.rows.len);
}

test "SONNY-779: a per-row needle or disjunction retains the full scan" {
    harness.silenceEngineLogs();
    var h = try harness.Harness.init(testing.allocator);
    defer h.deinit();
    const aa = h.arena.allocator();
    try h.seed(&.{
        "CREATE (:Doc {n:1, v:vectorf32([1,1])})",
        "CREATE (:Doc {n:2, v:vectorf32([2,1])})",
        "CREATE (:Doc {n:3, v:vectorf32([3,1])})",
    });
    var row = try h.run("MATCH (d:Doc) WHERE id(d) IN knn('v',vectorf32([d.n,1]),1,'l2') RETURN d.n");
    defer row.deinit(aa);
    try testing.expectEqual(@as(usize, 3), row.rows.len);
    var either = try h.run("MATCH (d:Doc) WHERE id(d) IN knn('v',vectorf32([3,1]),1,'l2') OR d.n = 2 RETURN d.n ORDER BY d.n");
    defer either.deinit(aa);
    try testing.expectEqual(@as(usize, 2), either.rows.len);
    try testing.expectEqual(@as(i64, 2), either.rows[0][0].Int);
    try testing.expectEqual(@as(i64, 3), either.rows[1][0].Int);
}
