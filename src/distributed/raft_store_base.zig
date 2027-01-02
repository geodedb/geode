// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros
//
// CANARY: REQ=REQ-AUDIT-R2-STORE-BASE; FEATURE="DistributedCluster"; ASPECT=LogBelongsToStore; STATUS=TESTED; TEST=tests/test_audit_raft_rebuild.zig; OWNER=distributed; UPDATED=2026-12-22
//! What this node's store held when its Raft log began. The log changes that
//! store, so it means nothing on another one: applied to an empty store, the
//! entries that touch what was there before are skipped as absent and the
//! node looks healthy without the data. Every frame carries the value
//! (`RaftEnvelope.store_base`), and a node whose own differs from the
//! leader's takes no entries (`RaftNode.refusesLogOf`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const raft_skip = @import("raft_skip.zig");
const graph_store = @import("../graph_store.zig");
const snapshot_catalogs = @import("../execution/snapshot_catalogs.zig");
const StorageAdapter = @import("../storage/graph_storage_adapter.zig").StorageAdapter;

/// Not said: an older build, or a node whose Raft storage is in memory.
pub const unsaid: u64 = 0;
/// The log began before this build could note what the store held.
pub const unknown: u64 = 1;
/// The store and its catalogs were empty. Anything above is a fingerprint.
pub const empty: u64 = 2;

/// Both copies: one with the log, one with the store.
pub const raft_file = "store_base";
pub const data_file = "raft_store.base";
const header = "geode-raft-store-base 1";

/// This process's value, for the frames and snapshots it makes.
var process_base: std.atomic.Value(u64) = .init(unsaid);

pub fn current() u64 {
    return process_base.load(.acquire);
}

pub fn setCurrent(value: u64) void {
    process_base.store(value, .release);
}

/// The base of the store in `data_dir`, saved. `last_index`: the last entry
/// of the log in `raft_dir`. `snapshot`: the base the local Raft snapshot
/// names, when there is one.
pub fn settle(allocator: Allocator, data_dir: []const u8, raft_dir: []const u8, adapter: *StorageAdapter, last_index: u64, snapshot: ?u64) !u64 {
    if (snapshot) |b| {
        try save(allocator, data_dir, raft_dir, b);
        return b;
    }
    if (last_index == 0) {
        const catalogs = snapshot_catalogs.fingerprint(allocator, adapter) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            std.log.err("cluster: the index, constraint or field encryption catalog in '{s}' cannot be read: {s}", .{ data_dir, @errorName(err) });
            return error.RaftStoreUnreadable;
        };
        const store = try fingerprint(allocator, adapter);
        // No log carries a definition made before it began.
        const b = if (catalogs == 0) store else @max(store +% catalogs, empty + 1);
        try save(allocator, data_dir, raft_dir, b);
        return b;
    }
    const with_log = (try read(allocator, raft_dir, raft_file)) orelse {
        try save(allocator, data_dir, raft_dir, unknown);
        return unknown;
    };
    const with_store = try read(allocator, data_dir, data_file);
    if (with_store == null or with_store.? != with_log) return error.RaftStoreNotThisLog;
    return with_log;
}

/// The store's copy first: a log that has one names a store that has it.
pub fn save(allocator: Allocator, data_dir: []const u8, raft_dir: []const u8, base: u64) !void {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    try text.print(allocator, header ++ "\n{x}\n", .{base});
    try text.print(allocator, "crc {x:0>8}\n", .{std.hash.Crc32.hash(text.items)});
    try raft_skip.writeDurable(data_dir, data_file, text.items);
    try raft_skip.writeDurable(raft_dir, raft_file, text.items);
}

pub fn read(allocator: Allocator, dir: []const u8, name: []const u8) !?u64 {
    const path = try std.fs.path.join(allocator, &.{ dir, name });
    defer allocator.free(path);
    const io = std.Io.Threaded.global_single_threaded.io();
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(4096)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(text);
    const crc_at = std.mem.lastIndexOf(u8, text, "crc ") orelse return error.RaftStoreBaseDamaged;
    const crc = std.fmt.parseInt(u32, std.mem.trimEnd(u8, text[crc_at + 4 ..], "\n"), 16) catch return error.RaftStoreBaseDamaged;
    if (crc != std.hash.Crc32.hash(text[0..crc_at])) return error.RaftStoreBaseDamaged;
    var lines = std.mem.tokenizeScalar(u8, text[0..crc_at], '\n');
    if (!std.mem.eql(u8, lines.next() orelse "", header)) return error.RaftStoreBaseDamaged;
    const value = std.fmt.parseInt(u64, lines.next() orelse "", 16) catch return error.RaftStoreBaseDamaged;
    return if (value == unsaid) error.RaftStoreBaseDamaged else value;
}

/// Of the graphs alone. Equal for stores with the same user graphs, node ids and edge counts; a
/// graph's uuid differs between nodes and does not count, nor does the
/// default graph while it is empty. Reads every node's id, once in the life
/// of a cluster.
pub fn fingerprint(allocator: Allocator, adapter: *StorageAdapter) !u64 {
    const graphs = try adapter.snapshotGraphs(allocator);
    defer StorageAdapter.freeRestoreSources(allocator, graphs);
    var sum: u64 = 0;
    var any = false;
    for (graphs) |g| {
        const nodes = adapter.scanAllNodes(g.name, allocator) catch |err| return unreadable(g.name, err);
        defer allocator.free(nodes);
        const edges = adapter.edgeCount(g.name) catch |err| return unreadable(g.name, err);
        if (nodes.len == 0 and edges == 0 and std.mem.eql(u8, g.name, graph_store.DEFAULT_GRAPH_NAME)) continue;
        any = true;
        var ids: u64 = 0;
        for (nodes) |n| ids +%= std.hash.Wyhash.hash(0, std.mem.asBytes(&n.slot_id));
        sum +%= std.hash.Wyhash.hash(ids, g.name) +% std.hash.Wyhash.hash(edges, g.name);
    }
    if (!any) return empty;
    return @max(sum, empty + 1);
}

fn unreadable(graph: []const u8, err: anyerror) error{ OutOfMemory, RaftStoreUnreadable } {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    std.log.err("cluster: graph '{s}' cannot be read: {s}", .{ graph, @errorName(err) });
    return error.RaftStoreUnreadable;
}
