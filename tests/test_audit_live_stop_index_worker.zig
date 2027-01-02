// A stop does not free the store while a background index worker uses it.
//
// The first read that needs a deferred exact index builds it, and a worker
// then saves it with a checkpoint, which frees retired nodes of the global
// store. The teardown freed that store first and joined the workers after, so
// a stop soon after such a read could crash.
//
// Real store, real worker, held back by the graph lock it waits for.
//
// CANARY: REQ=REQ-AUDIT-LIVE-STOP-INDEX-WORKER; FEATURE="Shutdown"; ASPECT=WorkersJoinedBeforeStoreFreed; STATUS=TESTED; TEST=tests/test_audit_live_stop_index_worker.zig; OWNER=storage; UPDATED=2026-12-23

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const gsa = geode.graph_storage_adapter;
const execution = geode.execution;
const graph_store = geode.graph_store;

const G = graph_store.DEFAULT_GRAPH_NAME;

fn sleepMs(ms: i64) void {
    testing.io.sleep(.fromMilliseconds(ms), .awake) catch {};
}

fn run(ctx: *execution.ExecutionContext, query: []const u8) !void {
    _ = try int(ctx, query);
}

/// The first value of the first row, when it is an integer.
fn int(ctx: *execution.ExecutionContext, query: []const u8) !?i64 {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var parsed = try geode.parseGql(query, arena.allocator());
    defer parsed.deinit();
    const prev = execution.pushActiveContext(ctx);
    defer execution.popActiveContext(prev);
    const r = try execution.executeStatementWithContext(arena.allocator(), parsed.program.statements[0], ctx.*);
    if (r.rows.len == 0 or r.rows[0].len == 0) return null;
    return switch (r.rows[0][0]) {
        .Int => |i| i,
        else => null,
    };
}

/// Under the graph lock, as the server runs a statement.
fn locked(ctx: *execution.ExecutionContext, query: []const u8) !?i64 {
    const adapter = graph_store.getGlobalAdapter().?;
    const mg = try adapter.acquireGraphWriteLock(G);
    defer adapter.releaseGraphWriteLock(mg);
    return int(ctx, query);
}

/// Holds the graph lock the worker waits for, and looks whether the store is
/// there meanwhile.
const Holder = struct {
    held: std.atomic.Value(bool) = .init(false),
    watch: std.atomic.Value(bool) = .init(false),
    gone: bool = false,

    fn hold(self: *Holder, adapter: *gsa.StorageAdapter) void {
        const mg = adapter.acquireGraphWriteLock(G) catch return;
        self.held.store(true, .release);
        while (!self.watch.load(.acquire)) sleepMs(1);
        for (0..100) |_| {
            sleepMs(10);
            if (graph_store.getCurrentGlobalStore() == null) {
                self.gone = true;
                break;
            }
        }
        adapter.releaseGraphWriteLock(mg);
    }
};

test "closing the store waits for the worker that saves a new index" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer testing.allocator.free(path);
    execution.cleanupCatalogInstance();
    graph_store.deinitGlobalStore();
    _ = try graph_store.initGlobalStore(testing.allocator, path);
    defer graph_store.setDataDirOverride(testing.allocator, null);
    defer graph_store.deinitGlobalStore();
    defer execution.cleanupCatalogInstance();
    var ctx: execution.ExecutionContext = .{ .catalog = try execution.ensureCatalogInstance(testing.allocator) };
    for (0..20) |i| {
        var buf: [64]u8 = undefined;
        try run(&ctx, try std.fmt.bufPrint(&buf, "CREATE (:T {{k: {d}}})", .{i}));
    }
    // As the server's stop: the flush first, then the teardown.
    graph_store.flushForCleanShutdown();
    const adapter = graph_store.getGlobalAdapter().?;
    const mg = try adapter.lookupManagedGraph(G);

    var holder: Holder = .{};
    const t = try std.Thread.spawn(.{}, Holder.hold, .{ &holder, adapter });
    while (!holder.held.load(.acquire)) sleepMs(1);
    gsa.resetExactIndexPersistCountersForTesting();
    mg.exact_index_built.store(false, .release); // as after a restart that defers it
    run(&ctx, "MATCH (n:T {k: 7}) RETURN n.k") catch |err| {
        holder.watch.store(true, .release);
        t.join();
        return err;
    };
    const workers = gsa.getExactIndexPersistAttemptsForTesting();
    const ended = gsa.getExactIndexPersistWorkerRunsForTesting();
    holder.watch.store(true, .release);
    graph_store.deinitGlobalStore();
    t.join();
    try testing.expectEqual(@as(u64, 1), workers);
    try testing.expectEqual(@as(u64, 0), ended); // it was waiting for the lock
    try testing.expect(!holder.gone);
    try testing.expectEqual(@as(u64, 1), gsa.getExactIndexPersistWorkerRunsForTesting());
}

test "a stop right after the read that built an index leaves a whole store" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer testing.allocator.free(path);
    execution.cleanupCatalogInstance();
    graph_store.deinitGlobalStore();
    defer graph_store.setDataDirOverride(testing.allocator, null);
    defer graph_store.deinitGlobalStore();
    defer execution.cleanupCatalogInstance();
    const per_round = 20;
    for (0..25) |round| {
        errdefer std.debug.print("round {d}\n", .{round});
        _ = try graph_store.initGlobalStore(testing.allocator, path);
        const mg = try graph_store.getGlobalAdapter().?.getOrCreateGraph(G);
        var ctx: execution.ExecutionContext = .{ .catalog = try execution.ensureCatalogInstance(testing.allocator) };
        const have: i64 = @intCast(round * per_round);
        var buf: [96]u8 = undefined;
        // What the last stop left: every node, once, by scan and by index.
        try testing.expectEqual(have, (try locked(&ctx, "MATCH (n:T) RETURN count(n)")).?);
        if (have > 0) {
            try testing.expectEqual(have, (try locked(&ctx, "MATCH (n:T) RETURN count(DISTINCT n.k)")).?);
            try testing.expectEqual(@divExact(have * (have - 1), 2), (try locked(&ctx, "MATCH (n:T) RETURN sum(n.k)")).?);
            for ([_]i64{ 0, @divTrunc(have, 2), have - 1 }) |k| {
                try testing.expectEqual(k, (try locked(&ctx, try std.fmt.bufPrint(&buf, "MATCH (n:T {{k: {d}}}) RETURN n.k", .{k}))).?);
                try testing.expectEqual(@as(i64, 1), (try locked(&ctx, try std.fmt.bufPrint(&buf, "MATCH (n:T {{k: {d}}}) RETURN count(n)", .{k}))).?);
            }
        }
        for (0..per_round) |i| _ = try locked(&ctx, try std.fmt.bufPrint(&buf, "CREATE (:T {{k: {d}}})", .{round * per_round + i}));
        graph_store.flushForCleanShutdown();
        mg.exact_index_built.store(false, .release);
        gsa.resetExactIndexPersistCountersForTesting();
        _ = try locked(&ctx, "MATCH (n:T {k: 7}) RETURN n.k"); // starts the worker
        try testing.expectEqual(@as(u64, 1), gsa.getExactIndexPersistAttemptsForTesting());
        sleepMs(@intCast(round % 5)); // stop at different points of its checkpoint
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
    }
}
