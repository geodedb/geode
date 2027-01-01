// CANARY: REQ=REQ-SONNY-INDEX-BUILD-TELEMETRY-001; FEATURE="IndexBuild"; ASPECT=Status; STATUS=TESTED; TEST=tests/test_index_build_telemetry.zig; OWNER=execution; UPDATED=2026-12-30
const std = @import("std");
const geode = @import("geode");
const h = @import("sonny738_write_harness.zig");
const manager = geode.index_manager;
const a = std.testing.allocator;
const t = std.testing;
const status = "CALL geode.index.build_status()";
const graph = geode.graph_store.DEFAULT_GRAPH_NAME;

fn seed(s: *h.Session) !void {
    for (0..7) |id| {
        var buf: [176]u8 = undefined;
        const q = try std.fmt.bufPrint(&buf, "CREATE (:Doc {{i: {d}, body: 'taxi trees', emb: vectorf32([{d}.0, 2.0, 4.0, 1.0])}})", .{ id, id });
        try s.execAs(null, null, q);
    }
    try s.execAs(null, null, "CREATE INDEX vectors ON Doc (emb) USING vector WITH (metric = 'l2')");
}

fn check(row: []h.Value, name: []const u8, kind: []const u8) !void {
    try t.expectEqual(@as(usize, 7), row.len);
    try t.expectEqualStrings(name, row[0].Str);
    try t.expectEqualStrings(kind, row[1].Str);
    try t.expectEqualStrings("idle", row[2].Str);
    try t.expectEqual(@as(i64, 7), row[3].Int);
    try t.expectEqual(row[3].Int, row[4].Int);
    try t.expect(row[5].Int >= 0);
    try t.expect(row[6].Int > 0);
}

test "SONNY-779 list fulltext and vector build counts without opening missing indexes" {
    var s = try h.Session.init(.persisted);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try seed(&s);
    try s.execAs(null, null, "CREATE INDEX texts FOR (n:Doc) ON (n.body) USING fulltext");
    for (0..2) |round| {
        if (round > 0) {
            try s.execAs(null, null, "CALL geode.fts.rebuild('texts')");
            try s.execAs(null, null, "CALL geode.vector.rebuild('vectors')");
        }
        var result = try s.runWith(a, status);
        defer result.deinit(a);
        try t.expectEqual(@as(usize, 2), result.rows.len);
        try check(result.rows[0], "texts", "fulltext");
        try check(result.rows[1], "vectors", "vector");
    }
    try t.expectError(error.InvalidArgs, s.run("CALL geode.index.build_status('texts')"));
    try s.execAs(null, null, "DROP INDEX vectors");
    var result = try s.runWith(a, status ++ " YIELD kind, entities_done");
    defer result.deinit(a);
    try t.expectEqual(@as(usize, 1), result.rows.len);
    try t.expectEqualStrings("fulltext", result.rows[0][0].Str);
    try t.expectEqual(@as(i64, 7), result.rows[0][1].Int);
}

test "SONNY-779 report a failed build, retry, active phases and a reloaded but unobserved index" {
    var s = try h.Session.init(.in_memory);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try seed(&s);
    const m = manager.getGlobalIndexManager().?;
    const name = try m.findAdvancedVectorIndexForPropertyAlloc(a, "emb") orelse return error.IndexNotFound;
    defer a.free(name);
    const Barrier = struct {
        var observed: bool = false;
        var key: []const u8 = undefined;
        fn sample() void {
            const im = manager.getGlobalIndexManager().?;
            const x = im.build_progress.read(key) orelse return;
            if (x.state == .building and x.done > 0 and x.done <= x.expected and x.peak > 0) observed = true;
        }
    };
    Barrier.key = name;
    var stats = manager.VectorBuildStats{};
    {
        manager.test_vector_build_after_group = Barrier.sample;
        defer manager.test_vector_build_after_group = null;
        _ = try m.rebuildVectorWithLimits(a, graph, name, .{ .chunk = 3 }, &stats);
    }
    try t.expect(Barrier.observed);
    try t.expectEqual(stats.peak_bytes, m.build_progress.read(name).?.peak);
    try t.expectError(error.VectorBuildBudgetExceeded, m.rebuildVectorWithLimits(a, graph, name, .{ .bytes = 1 }, &stats));
    var failed = try s.runWith(a, status);
    defer failed.deinit(a);
    try t.expectEqual(@as(usize, 1), failed.rows.len);
    try t.expectEqualStrings("failed", failed.rows[0][2].Str);
    try s.execAs(null, null, "CALL geode.vector.rebuild('vectors')");
    var ok = try s.runWith(a, status);
    defer ok.deinit(a);
    try check(ok.rows[0], "vectors", "vector");
    manager.cleanupGlobalIndexManager();
    var cold = try s.runWith(a, status);
    defer cold.deinit(a);
    try t.expectEqualStrings("unobserved", cold.rows[0][2].Str);
    try t.expect(cold.rows[0][3] == .Null);
    try t.expect(manager.getGlobalIndexManager() == null);
}

const principal = @import("sonny779_index_harness.zig").principal;

test "SONNY-779 index names and build counts require schema access to the selected graph" {
    var s = try h.Session.init(.in_memory);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try seed(&s);
    const reader = principal("reader", &.{"ReadOnly"});
    const admin = principal("owner", &.{"Admin"});
    s.ctx.principal = &reader;
    try t.expectError(error.Unauthorized, s.run(status));
    s.ctx.principal = &admin;
    var home = try s.runWith(a, status ++ " YIELD index, state");
    defer home.deinit(a);
    try t.expectEqual(@as(usize, 1), home.rows.len);
    try t.expectEqualStrings("vectors", home.rows[0][0].Str);
    var state = geode.execution.SessionState.init(a);
    defer state.deinit();
    state.graph = try a.dupe(u8, "marketing");
    s.ctx.session_state = &state;
    var other = try s.runWith(a, status);
    defer other.deinit(a);
    try t.expectEqual(@as(usize, 0), other.rows.len);
    s.ctx.session_state = null;
}

test "SONNY-779 hold the swapping phase through the last captured write" {
    var s = try h.Session.init(.in_memory);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try seed(&s);
    const m = manager.getGlobalIndexManager().?;
    const name = try m.findAdvancedVectorIndexForPropertyAlloc(a, "emb") orelse return error.IndexNotFound;
    defer a.free(name);
    const Barrier = struct {
        var waiting: bool = false;
        fn watch(key: []const u8) void {
            const current = manager.getGlobalIndexManager().?.build_progress.read(key) orelse return;
            waiting = current.state == .swapping;
        }
    };
    manager.test_vector_rebuild_before_drain = Barrier.watch;
    defer manager.test_vector_rebuild_before_drain = null;
    _ = try m.rebuildAdvancedVectorIndexNonBlocking(a, graph, name);
    try t.expect(Barrier.waiting);
    try t.expect(m.build_progress.read(name).?.state == .idle);
}
