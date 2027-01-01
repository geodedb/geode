// A full checkpoint kept the graphs it was to write in arrays of 64 and left
// out the rest without a word: a clean stop or a backup of a server with more
// graphs reported success, with the changes of those graphs in the log only.
//
// CANARY: REQ=REQ-AUDIT-M4-CHECKPOINT-EVERY-GRAPH; FEATURE="StorageAdapter"; ASPECT=NoGraphLimit; STATUS=TESTED; TEST=tests/test_audit_checkpoint_many_graphs.zig; OWNER=storage; UPDATED=2026-12-23

const std = @import("std");
const testing = std.testing;
const builtin = @import("builtin");
const geode = @import("geode");
const gs = @import("graph_storage");
const adapter_mod = geode.graph_storage_adapter;
const StorageAdapter = adapter_mod.StorageAdapter;

/// Past the old limit of 64, by more than a few.
const graph_count = 80;

fn epochOf(adapter: *StorageAdapter, name: []const u8) !u64 {
    const mg = adapter.pinGraph(name) orelse return error.GraphMissing;
    defer adapter.unpinGraph(mg);
    var epoch: u64 = 0;
    for (mg.engine.shards) |shard| epoch += shard.manifest.checkpoint_epoch;
    return epoch;
}

test "a full checkpoint writes every graph, however many there are" {
    const a = testing.allocator;
    // Some 180 descriptors a graph.
    const limit = try std.posix.getrlimit(.NOFILE);
    if (limit.max < graph_count * 200) return error.SkipZigTest;
    try std.posix.setrlimit(.NOFILE, .{ .cur = limit.max, .max = limit.max });
    // macOS may set less than it was asked for (kern.maxfilesperproc).
    if (builtin.os.tag == .macos) {
        var per_process: c_int = 0;
        var len: usize = @sizeOf(c_int);
        if (std.c.sysctlbyname("kern.maxfilesperproc", &per_process, &len, null, 0) != 0) return error.SysctlFailed;
        if (per_process < graph_count * 200) return error.SkipZigTest;
    }

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer a.free(path);
    const config: gs.GraphConfig = .{ .page_size = 4096, .buffer_pool_pages = 64 };
    var name_buf: [16]u8 = undefined;
    {
        const adapter = try StorageAdapter.init(a, path, config);
        defer adapter.deinit();
        var before: [graph_count]u64 = undefined;
        for (&before, 0..) |*epoch, i| {
            const name = try std.fmt.bufPrint(&name_buf, "g{d}", .{i});
            _ = try adapter.createNode(name, &.{"P"});
            epoch.* = try epochOf(adapter, name);
        }
        try adapter.checkpointAll();
        var left_out: usize = 0;
        for (before, 0..) |epoch, i| {
            const name = try std.fmt.bufPrint(&name_buf, "g{d}", .{i});
            if (try epochOf(adapter, name) == epoch) left_out += 1;
        }
        std.debug.print("M4: {d} of {d} open graphs were not checkpointed\n", .{ left_out, graph_count });
        try testing.expectEqual(@as(usize, 0), left_out);
    }
    // The graphs that are not open are loaded for it, all of them.
    const adapter = try StorageAdapter.init(a, path, config);
    defer adapter.deinit();
    adapter_mod.resetFullCheckpointForcedLoadsForTesting();
    try adapter.checkpointAll();
    try testing.expectEqual(@as(u64, graph_count), adapter_mod.getFullCheckpointForcedLoadsForTesting());
}
