// CANARY: REQ=REQ-SONNY-VECTOR-GENERATION-001; FEATURE="VectorIndex"; ASPECT=GenerationPromotion; STATUS=TESTED; TEST=tests/test_vector_generation_promotion.zig; OWNER=index; UPDATED=2026-12-30
const std = @import("std");
const geode = @import("geode");
const testing = std.testing;
const h = @import("sonny738_write_harness.zig");
const manager = geode.index_manager;

fn seed(s: *h.Session) !void {
    for (0..9) |id| {
        var buf: [150]u8 = undefined;
        const q = try std.fmt.bufPrint(&buf, "CREATE (:V {{i: {d}, emb: vectorf32([{d}.0, 2.0, 4.0, 1.0])}})", .{ id, id });
        try s.execAs(null, null, q);
    }
    try s.execAs(null, null, "CREATE INDEX vectors ON V (emb) USING vector WITH (metric = 'l2')");
}

const Versions = struct { live: i64, retired: ?i64, digest: []const u8 };

fn versions(s: *h.Session, count: i64) !Versions {
    var result = try s.run("CALL geode.vector.generations('vectors')");
    const aa = s.arena.allocator();
    defer result.deinit(aa);
    try testing.expectEqual(@as(usize, 6), result.columns.len);
    try testing.expect(result.rows.len == 1 or result.rows.len == 2);
    const row = result.rows[0];
    try testing.expectEqualStrings("live", row[1].Str);
    try testing.expect(row[0].Int > 0 and row[5].Int > 0);
    try testing.expectEqual(count, row[2].Int);
    try testing.expectEqual(count, row[3].Int);
    if (result.rows.len == 2) try testing.expectEqualStrings("retired", result.rows[1][1].Str);
    return .{ .live = row[0].Int, .retired = if (result.rows.len == 2) result.rows[1][0].Int else null, .digest = try aa.dupe(u8, row[4].Str) };
}

fn promote(s: *h.Session, id: i64) !void {
    var query: [100]u8 = undefined;
    const q = try std.fmt.bufPrint(&query, "CALL geode.vector.promote('vectors', {d})", .{id});
    try s.execAs(null, null, q);
}

test "SONNY-779 generations: validated rebuild, rollback and re-promotion keep one prior version" {
    var s = try h.Session.init(.in_memory);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try seed(&s);
    const a = try versions(&s, 9);
    try testing.expect(a.retired == null);
    try s.execAs(null, null, "CALL geode.vector.rebuild('vectors')");
    const b = try versions(&s, 9);
    try testing.expect(b.live > a.live);
    try testing.expectEqual(a.live, b.retired.?);
    try testing.expectEqualStrings(a.digest, b.digest);
    try s.execAs(null, null, "CALL geode.vector.rollback('vectors')");
    const original = try versions(&s, 9);
    try testing.expectEqual(a.live, original.live);
    try testing.expectEqual(b.live, original.retired.?);
    try promote(&s, b.live);
    try promote(&s, b.live);
    try testing.expectEqual(b.live, (try versions(&s, 9)).live);
    try s.execAs(null, null, "CALL geode.vector.rebuild('vectors')");
    const c = try versions(&s, 9);
    try testing.expect(c.live > b.live);
    try testing.expectEqual(b.live, c.retired.?);
    try testing.expectError(error.IndexGenerationNotFound, promote(&s, a.live));
    try testing.expectEqual(c.live, (try versions(&s, 9)).live);
}

const principal_mod = geode.security.principal;

fn principal(username: []const u8, roles: []const []const u8) principal_mod.Principal {
    return .{
        .user_id = 1,
        .username = username,
        .session_id = null,
        .tenant_id = null,
        .active_graph = null,
        .roles = roles,
        .custom_roles = &.{},
        .auth_method = .password,
        .auth_version = 0,
        .mfa_state = .none,
        .elevation_until = null,
        .api_key_id = null,
        .certificate_subject = null,
        .risk_context = principal_mod.RiskContext.unknown,
        .attributes = principal_mod.AttributeMap.emptySentinel(),
        .source = .test_harness,
    };
}

const list = "CALL geode.vector.generations('vectors')";
const refresh = "CALL geode.vector.rebuild('vectors')";
const undo = "CALL geode.vector.rollback('vectors')";

test "SONNY-779 rollback is refused after a write and promotion of an unchanged index is retryable" {
    var s = try h.Session.init(.in_memory);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try seed(&s);
    try s.execAs(null, null, refresh);
    const old = try versions(&s, 9);
    try s.execAs(null, null, "CREATE (:V {i: 10, emb: vectorf32([10.0, 2.0, 4.0, 1.0])})");
    const updated = try versions(&s, 10);
    try testing.expect(!std.mem.eql(u8, updated.digest, old.digest));
    try testing.expectError(error.StaleIndexGeneration, s.run(undo));
    try testing.expectError(error.StaleIndexGeneration, promote(&s, old.retired.?));
    try testing.expectEqual(updated.live, (try versions(&s, 10)).live);
    try s.execAs(null, null, refresh);
    try s.execAs(null, null, undo);
    try testing.expectEqual(updated.live, (try versions(&s, 10)).live);
    try s.execAs(null, null, "MATCH (n:V {i: 10}) SET n.emb = vectorf32([9.0, 3.0, 4.0, 1.0])");
    const changed = try versions(&s, 10);
    try testing.expect(!std.mem.eql(u8, changed.digest, updated.digest));
    try testing.expectError(error.StaleIndexGeneration, s.run(undo));
    try testing.expectEqual(changed.live, (try versions(&s, 10)).live);
    try s.execAs(null, null, "DROP INDEX vectors");
    try testing.expectError(error.IndexNotFound, s.run(list));
    try testing.expectError(error.IndexNotFound, promote(&s, changed.live));
}

test "SONNY-779 wrong dimension in storage rejects an incomplete build, preserves the last two complete generations and permits repair" {
    var s = try h.Session.init(.in_memory);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try seed(&s);
    try s.execAs(null, null, refresh);
    const ok = try versions(&s, 9);
    // A legacy import can predate the dimensional write guard.
    const aa = s.arena.allocator();
    const store = geode.graph_store.getGlobalStore(aa);
    const ids = try store.getAllNodes(aa);
    try testing.expectEqual(@as(usize, 9), ids.len);
    var two = [_]f32{ 0.0, 1.0 };
    try store.setNodeProperty(ids[0], "emb", .{ .ExtValue = .{ .VectorF32 = .{ .dim = 2, .data = &two } } });
    try testing.expectError(error.IncompleteIndexGeneration, s.run(refresh));
    var status = try s.runWith(testing.allocator, list);
    defer status.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), status.rows.len);
    try testing.expectEqual(ok.live, status.rows[0][0].Int);
    try testing.expectEqual(ok.retired.?, status.rows[1][0].Int);
    try testing.expectEqualStrings("rejected", status.rows[2][1].Str);
    try testing.expectEqual(@as(i64, 8), status.rows[2][2].Int);
    try testing.expectEqual(@as(i64, 9), status.rows[2][3].Int);
    try testing.expectError(error.IndexGenerationNotFound, promote(&s, status.rows[2][0].Int));
    var repaired = [_]f32{ 1, 2, 4, 1 };
    try store.setNodeProperty(ids[0], "emb", .{ .ExtValue = .{ .VectorF32 = .{ .dim = 4, .data = &repaired } } });
    try s.execAs(null, null, refresh);
    const recovered = try versions(&s, 9);
    try testing.expect(recovered.live > status.rows[2][0].Int);
    try testing.expectEqual(ok.live, recovered.retired.?);
}

test "SONNY-779 authorization, argument and transaction checks precede changes and projected generations survive runtime reload" {
    var s = try h.Session.init(.persisted);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try seed(&s);
    const before = try versions(&s, 9);
    const reader = principal("reader", &.{"ReadOnly"});
    s.ctx.principal = &reader;
    try testing.expectError(error.Unauthorized, s.run(list));
    try testing.expectError(error.Unauthorized, s.run(refresh));
    try testing.expectError(error.Unauthorized, s.run(undo));
    try testing.expectError(error.Unauthorized, promote(&s, before.live));
    const admin = principal("owner", &.{"Admin"});
    s.ctx.principal = &admin;
    try testing.expectError(error.InvalidArgs, s.run("CALL geode.vector.rollback()"));
    try testing.expectError(error.TypeMismatch, s.run("CALL geode.vector.promote('vectors', 'none')"));
    try testing.expectError(error.InvalidArgs, s.run("CALL geode.vector.promote('vectors', 0)"));
    try testing.expectError(error.InvalidArgs, s.run(refresh ++ " YIELD missing_field"));
    try testing.expectError(error.IndexNotFound, s.run("CALL geode.vector.rebuild('missing')"));
    s.ctx.transaction_state = .Active;
    try testing.expectError(error.VectorGenerationInTransaction, s.run(refresh));
    s.ctx.transaction_state = .None;
    try testing.expectEqual(before.live, (try versions(&s, 9)).live);
    var status = try s.runWith(testing.allocator, refresh ++ " YIELD state, generation");
    defer status.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), status.columns.len);
    try testing.expectEqualStrings("live", status.rows[0][0].Str);
    manager.cleanupGlobalIndexManager();
    const rebuilt = try versions(&s, 9);
    try testing.expect(rebuilt.live != before.live);
    try testing.expectEqualStrings(before.digest, rebuilt.digest);
    try testing.expectEqual(null, rebuilt.retired);
    try testing.expectError(error.IndexGenerationNotFound, promote(&s, before.live));
}

// No mutation or generation inspection races a rebuild's publication
// window. Normal KNN readers continue to pin the current index.
test "SONNY-779 pending replacement cannot be reported as complete or exchanged" {
    var s = try h.Session.init(.in_memory);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try seed(&s);
    try s.execAs(null, null, refresh);
    const original = try versions(&s, 9);
    const m = manager.getGlobalIndexManager().?;
    const aa = testing.allocator;
    const key = try m.findAdvancedVectorIndexForPropertyAlloc(aa, "emb") orelse return error.MissingIndex;
    defer aa.free(key);
    {
        try m.beginRebuild(key);
        defer aa.free(m.endRebuild(key, aa) catch unreachable);
        try testing.expectError(error.RebuildInProgress, s.run(undo));
        try testing.expectError(error.RebuildInProgress, promote(&s, original.retired.?));
        try testing.expectError(error.RebuildInProgress, s.run(refresh));
        try testing.expectError(error.RebuildInProgress, s.run(list));
        var result = try s.run("UNWIND knn('emb', vectorf32([1.0, 2.0, 4.0, 1.0]), 100, 'l2') AS rid RETURN rid");
        defer result.deinit(s.arena.allocator());
        try testing.expectEqual(@as(usize, 9), result.rows.len);
    }
    try testing.expectEqual(original.live, (try versions(&s, 9)).live);
}

test "SONNY-779 version management returns actionable error codes" {
    const message = geode.proto_util.mapError;
    try testing.expectEqualStrings("42002", message(error.IndexGenerationNotFound).code);
    try testing.expectEqualStrings("55000", message(error.StaleIndexGeneration).code);
    try testing.expectEqualStrings("55000", message(error.IncompleteIndexGeneration).code);
    try testing.expectEqualStrings("25000", message(error.VectorGenerationInTransaction).code);
    try testing.expectEqualStrings("55P03", message(error.RebuildInProgress).code);
}

// At this barrier the old window has closed to new writes, but the
// observed set is still being applied. No partial version may be reported.
test "SONNY-779 generation state waits for the captured write drain after publication" {
    var s = try h.Session.init(.in_memory);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try seed(&s);
    const m = manager.getGlobalIndexManager().?;
    const aa = testing.allocator;
    const key = try m.findAdvancedVectorIndexForPropertyAlloc(aa, "emb") orelse return error.MissingIndex;
    defer aa.free(key);
    const Barrier = struct {
        var checked: bool = false;
        var failure: ?anyerror = null;
        fn run(index: []const u8) void {
            check(index) catch |err| {
                failure = err;
            };
            checked = true;
        }
        fn check(index: []const u8) !void {
            const im = manager.getGlobalIndexManager().?;
            try testing.expect(!im.isRebuilding(index));
            try testing.expectError(error.RebuildInProgress, im.vectorGenerations(index));
            try testing.expectError(error.RebuildInProgress, im.promoteVectorGeneration(testing.allocator, index, null));
        }
    };
    manager.test_vector_rebuild_before_drain = Barrier.run;
    defer manager.test_vector_rebuild_before_drain = null;
    _ = try m.rebuildAdvancedVectorIndexNonBlocking(aa, geode.graph_store.DEFAULT_GRAPH_NAME, key);
    try testing.expect(Barrier.checked);
    if (Barrier.failure) |err| return err;
    _ = try versions(&s, 9);
}
