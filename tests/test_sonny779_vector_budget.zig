// CANARY: REQ=REQ-SONNY-779-INDEX-BUDGET; FEATURE="VectorIndex"; ASPECT=BoundedBuild; STATUS=TESTED; TEST=tests/test_sonny779_vector_budget.zig; OWNER=index; UPDATED=2026-12-30
const std = @import("std");
const geode = @import("geode");
const testing = std.testing;
const h = @import("sonny738_write_harness.zig");
const manager = geode.index_manager;
const a = testing.allocator;
const g = geode.graph_store.DEFAULT_GRAPH_NAME;

fn seed(s: *h.Session) !void {
    for (0..20) |id| {
        var buf: [150]u8 = undefined;
        const q = try std.fmt.bufPrint(&buf, "CREATE (:V {{i: {d}, emb: vectorf32([{d}.0, 2.0, 4.0, 1.0])}})", .{ id, id });
        try s.execAs(null, null, q);
    }
    try s.execAs(null, null, "CREATE INDEX vectors ON V (emb) USING vector WITH (metric = 'l2')");
}

fn key(m: *manager.IndexManager) ![]u8 {
    return try m.findAdvancedVectorIndexForPropertyAlloc(a, "emb") orelse error.MissingIndex;
}

fn canRead(s: *h.Session, want: usize) !void {
    var result = try s.run("UNWIND knn('emb', vectorf32([1.0, 2.0, 4.0, 1.0]), 100, 'l2') AS rid RETURN rid");
    defer result.deinit(s.arena.allocator());
    try testing.expectEqual(want, result.rows.len);
}

test "SONNY-779 chunked build releases temporary state, remains writable and searchable" {
    var s = try h.Session.init(.in_memory);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try seed(&s);
    const m = manager.getGlobalIndexManager().?;
    const name = try key(m);
    defer a.free(name);
    var stats = manager.VectorBuildStats{};
    const n = try m.rebuildVectorWithLimits(a, g, name, .{ .bytes = 32 * 1024 * 1024, .chunk = 3 }, &stats);
    try testing.expectEqual(@as(usize, 20), n);
    try testing.expect(stats.chunks >= 7 and stats.largest_chunk <= 3);
    try testing.expect(stats.peak_bytes > 20 * 4 * @sizeOf(f32));
    try testing.expect(stats.peak_bytes <= 32 * 1024 * 1024);
    try testing.expect(!m.isRebuilding(name));
    try canRead(&s, 20);
    try s.execAs(null, null, "CREATE (:V {i: 21, emb: vectorf32([1.0, 1.0, 0.0, 1.0])})");
    try canRead(&s, 21);
}

test "SONNY-779 a refused build never exposes partial results or strands the rebuild window" {
    var s = try h.Session.init(.in_memory);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try seed(&s);
    const m = manager.getGlobalIndexManager().?;
    const name = try key(m);
    defer a.free(name);
    var stats = manager.VectorBuildStats{};
    try testing.expectError(error.VectorBuildBudgetExceeded, m.rebuildVectorWithLimits(a, g, name, .{ .bytes = 32, .chunk = 2 }, &stats));
    try testing.expect(stats.peak_bytes <= 32);
    try testing.expect(!m.isRebuilding(name));
    try testing.expect(!m.advanced_vector_indexes.contains(name));
    // The durable catalog still permits a fresh rebuild on demand.
    try canRead(&s, 20);
    try testing.expect(m.advanced_vector_indexes.contains(name));
}

test "SONNY-779 a cancelled build withdraws the stale runtime index and permits a retry" {
    var s = try h.Session.init(.in_memory);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try seed(&s);
    const m = manager.getGlobalIndexManager().?;
    const name = try key(m);
    defer a.free(name);
    {
        var stop = std.atomic.Value(bool).init(true);
        geode.read_budget.setStreamCancelSource(&stop);
        defer geode.read_budget.setStreamCancelSource(null);
        try testing.expectError(error.VectorBuildCancelled, m.rebuildAdvancedVectorIndexNonBlocking(a, g, name));
    }
    try testing.expect(!m.isRebuilding(name));
    try testing.expect(!m.advanced_vector_indexes.contains(name));
    try canRead(&s, 20);
}

test "SONNY-779 synchronous repair honors chunk, refusal and cancellation without a stale index" {
    var s = try h.Session.init(.in_memory);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try seed(&s);
    const m = manager.getGlobalIndexManager().?;
    const name = try key(m);
    defer a.free(name);
    var stats = manager.VectorBuildStats{};
    const store = geode.graph_store.getGlobalStore(a);
    const count = m.statistics.total_entries;
    const n = try m.rebuildAdvancedIndexWithLimits(store, name, .{ .chunk = 3 }, &stats);
    try testing.expectEqual(@as(usize, 20), n);
    try testing.expect(stats.chunks >= 7 and stats.largest_chunk <= 3);
    try testing.expectEqual(count, m.statistics.total_entries);
    try canRead(&s, 20);
    try testing.expectError(error.VectorBuildBudgetExceeded, m.rebuildAdvancedIndexWithLimits(store, name, .{ .bytes = 32 }, &stats));
    try testing.expect(!m.advanced_vector_indexes.contains(name));
    try canRead(&s, 20);
    {
        var stop = std.atomic.Value(bool).init(true);
        geode.read_budget.setStreamCancelSource(&stop);
        defer geode.read_budget.setStreamCancelSource(null);
        try testing.expectError(error.VectorBuildCancelled, m.rebuildAdvancedIndexCounted(store, name));
    }
    try testing.expect(!m.advanced_vector_indexes.contains(name));
    try canRead(&s, 20);
    try testing.expectEqualStrings("53200", geode.proto_util.mapError(error.VectorBuildBudgetExceeded).code);
    try testing.expectEqualStrings("57014", geode.proto_util.mapError(error.VectorBuildCancelled).code);
}

test "SONNY-779 a cancellation after private inserts discards all progress" {
    var s = try h.Session.init(.in_memory);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try seed(&s);
    const m = manager.getGlobalIndexManager().?;
    const name = try key(m);
    defer a.free(name);
    var stats = manager.VectorBuildStats{};
    {
        const Operator = struct {
            var stop = std.atomic.Value(bool).init(false);
            fn cancel() void {
                stop.store(true, .release);
            }
        };
        Operator.stop.store(false, .release);
        geode.read_budget.setStreamCancelSource(&Operator.stop);
        defer geode.read_budget.setStreamCancelSource(null);
        manager.test_vector_build_after_group = Operator.cancel;
        defer manager.test_vector_build_after_group = null;
        try testing.expectError(error.VectorBuildCancelled, m.rebuildVectorWithLimits(a, g, name, .{ .chunk = 3 }, &stats));
    }
    try testing.expectEqual(@as(usize, 3), stats.entities);
    try testing.expect(stats.setup_bytes > 0 and stats.peak_bytes > stats.setup_bytes);
    try testing.expect(!m.isRebuilding(name));
    try testing.expect(!m.advanced_vector_indexes.contains(name));
    try canRead(&s, 20);
    // Use the allowance that built a real, empty private index. This covers
    // the thread pool and excludes any space for the corpus or a snapshot.
    const empty = stats.setup_bytes;
    try testing.expectError(error.VectorBuildBudgetExceeded, m.rebuildVectorWithLimits(a, g, name, .{ .chunk = 3, .bytes = empty }, &stats));
    try testing.expectEqual(empty, stats.setup_bytes);
    try testing.expect(stats.peak_bytes <= empty);
    try testing.expect(!m.isRebuilding(name));
    try testing.expect(!m.advanced_vector_indexes.contains(name));
    // A read that starts a lazy rebuild must propagate cancellation to
    // its caller. Starting a full scan after the disconnect would defeat it.
    {
        const Client = struct {
            var gone = std.atomic.Value(bool).init(false);
            fn cancel() void {
                gone.store(true, .release);
            }
        };
        Client.gone.store(false, .release);
        geode.read_budget.setStreamCancelSource(&Client.gone);
        defer geode.read_budget.setStreamCancelSource(null);
        manager.test_vector_build_after_group = Client.cancel;
        defer manager.test_vector_build_after_group = null;
        try testing.expectError(error.ReadQueryCancelled, canRead(&s, 20));
        try testing.expect(Client.gone.load(.acquire));
        try testing.expect(!m.advanced_vector_indexes.contains(name));
    }
    try canRead(&s, 20);
}

test "SONNY-668 a real vector build reports completed groups on the calling thread" {
    var s = try h.Session.init(.in_memory);
    defer s.deinit();
    defer manager.cleanupGlobalIndexManager();
    try seed(&s);
    const m = manager.getGlobalIndexManager().?;
    const name = try key(m);
    defer a.free(name);
    var stats = manager.VectorBuildStats{};
    const Marker = struct {
        fn report(reader: *anyopaque) void {
            const count: *usize = @ptrCast(@alignCast(reader));
            count.* += 1;
        }
    };
    var count: usize = 0;
    geode.read_budget.setProgressSink(.{ .reader = &count, .notify = Marker.report });
    defer geode.read_budget.setProgressSink(null);
    const n = try m.rebuildVectorWithLimits(a, g, name, .{ .bytes = 32 * 1024 * 1024, .chunk = 3 }, &stats);
    try testing.expectEqual(@as(usize, 20), n);
    try testing.expect(count >= 7);
    try canRead(&s, 20);
}
