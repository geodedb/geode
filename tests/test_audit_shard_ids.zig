//! 2026-12-22 audit: each of a graph's 16 shards gives out node ids of its own
//! class (`id % 16`), and an id names its shard. An encrypted store of 0.8.23
//! has records that were never written: the page tag read as the node in slot
//! 169 of a page, whose id is of shard 9. Taking it for the greatest id moved
//! the shard into another one's class, and the nodes it made were not found.
const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const gs = @import("graph_storage");
const test_scratch = @import("test_scratch.zig");

const StorageAdapter = geode.graph_storage_adapter.StorageAdapter;
const shards: u64 = gs.sharded_engine.SHARD_COUNT;

fn open(dir: []const u8) !*StorageAdapter {
    return StorageAdapter.init(testing.allocator, dir, .{ .data_dir = dir, .sync_mode = .deferred });
}

fn close(adapter: *StorageAdapter) !void {
    try adapter.checkpointAll();
    adapter.deinit();
}

/// What a page tag looks like as a record: no heads, a live node.
fn putGhost(shard: *gs.GraphEngine, id: u64) !void {
    var rec = std.mem.zeroes(gs.node.NodeRec);
    rec.label_count = 0x5A;
    rec.txn_stamp = 0x1122334455667788;
    const txn = try shard.beginTxn();
    errdefer shard.abortTxn(txn) catch {};
    try shard.putNodeTxn(id, rec, txn);
    try shard.commitTxn(txn);
}

/// New nodes are of their shard, new, and found.
fn expectSoundIds(adapter: *StorageAdapter, graph: []const u8, known: []const u64) !void {
    const mg = try adapter.getOrCreateGraph(graph);
    var wrong: usize = 0;
    for (mg.engine.shards, 0..) |shard, i| {
        if (shard.manifest.next_node_id % shards != i or shard.manifest.next_edge_id % shards != i) {
            std.debug.print("{s}: shard {d} goes on with node id {d} and edge id {d}\n", .{ graph, i, shard.manifest.next_node_id, shard.manifest.next_edge_id });
            wrong += 1;
        }
    }
    for (0..3 * shards) |_| {
        const id = try adapter.createNode(graph, &.{});
        for (known) |k| try testing.expect(k != id);
        if (try mg.shardEngineForNode(id).getNode(id) == null) {
            std.debug.print("{s}: the new node {d} is not found\n", .{ graph, id });
            wrong += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

fn seed(adapter: *StorageAdapter, graph: []const u8, ids: *[48]u64) !void {
    for (ids) |*id| id.* = try adapter.createNode(graph, &.{});
}

test "1 a record that was never written does not move a shard into another one's ids" {
    var scratch = try test_scratch.ScratchDir.create("ghost");
    defer scratch.remove();
    var ids: [48]u64 = undefined;
    {
        const a = try open(scratch.path());
        try seed(a, "__geode_security", &ids);
        const mg = try a.getOrCreateGraph("__geode_security");
        try putGhost(mg.engine.shards[3], 169);
        try putGhost(mg.engine.shards[5], 339);
        try close(a);
    }
    const a = try open(scratch.path());
    defer a.deinit();
    try expectSoundIds(a, "__geode_security", &ids);
}

test "2 a shard that was moved goes back to its own ids" {
    for ([_][]const u8{ "__geode_security", "user" }) |graph| {
        var scratch = try test_scratch.ScratchDir.create("moved");
        defer scratch.remove();
        var ids: [48]u64 = undefined;
        {
            const a = try open(scratch.path());
            try seed(a, graph, &ids);
            const mg = try a.getOrCreateGraph(graph);
            mg.engine.shards[3].manifest.next_node_id = 185;
            mg.engine.shards[4].manifest.next_edge_id = 185;
            for ([_]usize{ 3, 4 }) |i| mg.engine.shards[i].markPersistenceDirty();
            try close(a);
        }
        const a = try open(scratch.path());
        defer a.deinit();
        try expectSoundIds(a, graph, &ids);
    }
}
