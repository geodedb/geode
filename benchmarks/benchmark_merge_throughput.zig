const std = @import("std");
const graph_store = @import("graph_store");

// CANARY: REQ=REQ-PERF-MERGE-001; FEATURE="MergeThroughput"; ASPECT=BulkInsert; STATUS=BENCHED; BENCH=benchmark_merge_throughput; OWNER=perf; UPDATED=2026-04-09

// Zig 0.16 compat: std.time.Timer removed; use clock_gettime(MONOTONIC).
fn nowNs() u64 {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

/// Benchmark configuration
const BenchmarkConfig = struct {
    /// Number of nodes to MERGE (insert via index lookup + create)
    node_count: usize = 2000,
    /// Size of each measurement window
    window_size: usize = 200,
    /// Maximum acceptable ratio between the last and first window times.
    /// A ratio > this indicates O(n) degradation instead of O(1).
    max_degradation_ratio: f64 = 3.0,
};

const BenchmarkResult = struct {
    name: []const u8,
    total_ops: u64,
    total_time_ns: u64,
    window_times_ns: []const u64,
    degradation_ratio: f64,

    fn avgNsPerOp(self: BenchmarkResult) u64 {
        return if (self.total_ops == 0) 0 else self.total_time_ns / self.total_ops;
    }
};

/// Simulates the MERGE hot path: index lookup → create if not found → set properties → index update.
/// This mirrors what executeMerge does for `MERGE (n:Label {id: "..."}) SET n.prop = "..."`.
fn runBulkMergeBenchmark(allocator: std.mem.Allocator, config: BenchmarkConfig) !BenchmarkResult {
    // Reset global store to get a clean graph
    graph_store.deinitGlobalStore();
    const store = graph_store.getWritableGlobalStore(allocator);

    const graph_name = "bench";
    const label = "User";
    const labels: []const []const u8 = &.{label};
    const prop_key = "id";

    const num_windows = config.node_count / config.window_size;
    var window_times = try allocator.alloc(u64, num_windows);

    const total_start = nowNs();

    var window: usize = 0;
    while (window < num_windows) : (window += 1) {
        const window_start = nowNs();

        var i: usize = 0;
        while (i < config.window_size) : (i += 1) {
            const node_num = window * config.window_size + i;

            // Build a unique string ID for this node
            var id_buf: [32]u8 = undefined;
            const id_str = std.fmt.bufPrint(&id_buf, "user-{d:0>8}", .{node_num}) catch unreachable;
            const prop_value = graph_store.PropertyValue{ .String = id_str };

            // Step 1: Lookup via merge property index (mirrors findFirstMatchingNodeId fast path)
            var out_id: u64 = undefined;
            const lookup = store.lookupMergeCandidate(graph_name, label, prop_key, prop_value, &out_id);

            switch (lookup) {
                .found => {
                    // Node already exists — this shouldn't happen during initial insert
                    // but we handle it for correctness (ON MATCH path)
                },
                .not_found => {
                    // Index is authoritative — no fallback scan needed.
                    // Create the node and set properties.
                    const node_id = store.createNodeWithGraph(labels, graph_name) catch |err| {
                        std.debug.print("createNodeWithGraph failed: {s}\n", .{@errorName(err)});
                        return err;
                    };

                    // Set the MERGE pattern property (this adds to merge_prop_index).
                    // setNodeProperty calls copyPropertyValue internally (see
                    // src/graph_store.zig:1621), so we pass the stack buffer
                    // directly — pre-duping would leak one string per node
                    // (surfaced as 4000 DebugAllocator leaks in the M0.3b
                    // quarantine; see M0_3_CONCERNS.md).
                    store.setNodeProperty(node_id, prop_key, graph_store.PropertyValue{ .String = id_str }) catch |err| {
                        std.debug.print("setNodeProperty failed: {s}\n", .{@errorName(err)});
                        return err;
                    };
                },
                .not_indexable => {
                    // Would need fallback scan — shouldn't happen with string IDs
                    std.debug.print("unexpected not_indexable for string ID\n", .{});
                    return error.UnexpectedNotIndexable;
                },
            }
        }

        const window_end = nowNs();
        window_times[window] = window_end - window_start;
    }

    const total_end = nowNs();

    // Calculate degradation ratio: last window time / first window time
    const first_window = @as(f64, @floatFromInt(window_times[0]));
    const last_window = @as(f64, @floatFromInt(window_times[num_windows - 1]));
    const degradation = if (first_window > 0) last_window / first_window else 0.0;

    return .{
        .name = "bulk_merge_insert",
        .total_ops = config.node_count,
        .total_time_ns = total_end - total_start,
        .window_times_ns = window_times,
        .degradation_ratio = degradation,
    };
}

/// Benchmark: re-MERGE existing nodes (ON MATCH path) — should be O(1) per op.
fn runBulkMergeUpdateBenchmark(allocator: std.mem.Allocator, config: BenchmarkConfig) !BenchmarkResult {
    // First, populate the graph
    graph_store.deinitGlobalStore();
    const store = graph_store.getWritableGlobalStore(allocator);

    const graph_name = "bench";
    const label = "User";
    const labels: []const []const u8 = &.{label};
    const prop_key = "id";

    // Insert all nodes first. setNodeProperty dupes internally, so we pass
    // the stack buffer directly (no pre-dupe; would leak otherwise).
    for (0..config.node_count) |n| {
        var id_buf: [32]u8 = undefined;
        const id_str = std.fmt.bufPrint(&id_buf, "user-{d:0>8}", .{n}) catch unreachable;

        const node_id = try store.createNodeWithGraph(labels, graph_name);
        try store.setNodeProperty(node_id, prop_key, graph_store.PropertyValue{ .String = id_str });
    }

    // Now benchmark re-MERGE (lookup existing nodes)
    const num_windows = config.node_count / config.window_size;
    var window_times = try allocator.alloc(u64, num_windows);

    const total_start = nowNs();

    var window: usize = 0;
    while (window < num_windows) : (window += 1) {
        const window_start = nowNs();

        var i: usize = 0;
        while (i < config.window_size) : (i += 1) {
            const node_num = window * config.window_size + i;
            var id_buf: [32]u8 = undefined;
            const id_str = std.fmt.bufPrint(&id_buf, "user-{d:0>8}", .{node_num}) catch unreachable;
            const prop_value = graph_store.PropertyValue{ .String = id_str };

            var out_id: u64 = undefined;
            const lookup = store.lookupMergeCandidate(graph_name, label, prop_key, prop_value, &out_id);

            switch (lookup) {
                .found => {
                    // Expected: node exists, ON MATCH path
                },
                .not_found => {
                    // Unexpected during update benchmark
                    return error.ExpectedNodeNotFound;
                },
                .not_indexable => {
                    return error.UnexpectedNotIndexable;
                },
            }
        }

        const window_end = nowNs();
        window_times[window] = window_end - window_start;
    }

    const total_end = nowNs();

    const first_window = @as(f64, @floatFromInt(window_times[0]));
    const last_window = @as(f64, @floatFromInt(window_times[num_windows - 1]));
    const degradation = if (first_window > 0) last_window / first_window else 0.0;

    return .{
        .name = "bulk_merge_update",
        .total_ops = config.node_count,
        .total_time_ns = total_end - total_start,
        .window_times_ns = window_times,
        .degradation_ratio = degradation,
    };
}

fn printResult(result: BenchmarkResult) void {
    std.debug.print("\n=== Benchmark: {s} ===\n", .{result.name});
    std.debug.print("  Total ops:       {d}\n", .{result.total_ops});
    std.debug.print("  Total time:      {d}ms\n", .{result.total_time_ns / std.time.ns_per_ms});
    std.debug.print("  Avg per op:      {d}ns\n", .{result.avgNsPerOp()});
    std.debug.print("  Degradation:     {d:.2}x (last window / first window)\n", .{result.degradation_ratio});
    std.debug.print("  Window times:\n", .{});
    for (result.window_times_ns, 0..) |t, i| {
        std.debug.print("    [{d:>3}] {d}us\n", .{ i, t / std.time.ns_per_us });
    }
}

test "Benchmark: Bulk MERGE insert throughput (O(1) per op)" {
    const allocator = std.testing.allocator;
    // Ensure the global store is torn down on scope exit — otherwise node
    // properties (and the per-graph adapter state) leak across the 2000
    // inserts. Second test's `deinitGlobalStore()` at its head would have
    // masked it, but the last test in the binary needs the explicit defer.
    defer graph_store.deinitGlobalStore();
    const config = BenchmarkConfig{};

    const result = try runBulkMergeBenchmark(allocator, config);
    defer allocator.free(result.window_times_ns);
    printResult(result);

    // Assert no significant degradation: last window should not be more than
    // 3x slower than the first window. With the O(n) fallback scan bug, this
    // ratio would be 10x+ for 2000 nodes.
    try std.testing.expect(result.degradation_ratio < config.max_degradation_ratio);
}

test "Benchmark: Bulk MERGE update throughput (ON MATCH path)" {
    const allocator = std.testing.allocator;
    defer graph_store.deinitGlobalStore();
    const config = BenchmarkConfig{};

    const result = try runBulkMergeUpdateBenchmark(allocator, config);
    defer allocator.free(result.window_times_ns);
    printResult(result);

    // Update path should be even more stable since all lookups are O(1) hits
    try std.testing.expect(result.degradation_ratio < config.max_degradation_ratio);
}

// The bulk MATCH edge path resolves a holder and checks its uniqueness.
// Cover a hot endpoint and a working set larger than a reader's cache.
const LookupWorker = struct {
    store: *graph_store.GraphStore,
    ids: []const u64,
    failed: bool = false,

    fn run(w: *LookupWorker) void {
        for (0..50_000) |i| {
            const k = i % w.ids.len;
            const val: graph_store.PropertyValue = .{ .Int = @intCast(k) };
            var id: u64 = 0;
            if (w.store.lookupSettledOnlyMergeHolder("default", "Bench", "key_id", val, &id) != .found or id != w.ids[k]) {
                w.failed = true;
                return;
            }
        }
    }
};

test "Benchmark: repeated and rotating edge endpoint resolution" {
    var store = try graph_store.GraphStore.init(std.heap.c_allocator);
    defer store.deinit();
    var ids: [2048]u64 = undefined;
    for (&ids, 0..) |*id, k| {
        id.* = try store.createNode(&.{"Bench"});
        try store.setNodeProperty(id.*, "key_id", .{ .Int = @intCast(k) });
    }
    for ([_]usize{ 1, 2048 }) |size| {
        for ([_]usize{ 1, 4, 16 }) |count| {
            var ws: [16]LookupWorker = undefined;
            var threads: [16]std.Thread = undefined;
            const start = nowNs();
            var started: usize = 0;
            {
                defer for (threads[0..started]) |t| t.join();
                for (0..count) |j| {
                    ws[j] = .{ .store = &store, .ids = ids[0..size] };
                    threads[j] = try std.Thread.spawn(.{}, LookupWorker.run, .{&ws[j]});
                    started += 1;
                }
            }
            const elapsed = nowNs() - start;
            for (ws[0..count]) |w| try std.testing.expect(!w.failed);
            std.debug.print("endpoint keys={d} threads={d} ns/op={d}\n", .{ size, count, elapsed / (50000 * count) });
        }
    }
}
