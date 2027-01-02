// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

// CANARY: REQ=REQ-AUDIT-LIVE-DANGLING-EDGES; FEATURE="Storage CLI"; ASPECT=DanglingRelationshipsNamed; STATUS=TESTED; TEST=tests/test_audit_live_dangling_edges.zig; OWNER=storage; UPDATED=2026-12-24
//! Relationships whose start or end node was deleted without them, as older
//! versions could do. A query that follows one fails with NodeNotFound.
//!
//! A node counts as deleted only when its own record says so: a delete keeps
//! the record and marks it, and the slot is not used again. A slot without a
//! record can also be a lost page, so it proves nothing.

const std = @import("std");
const gs = @import("graph_storage");
const graph_store = @import("../graph_store.zig");

const Allocator = std.mem.Allocator;

pub const End = enum { present, deleted, missing };

/// Errors mean that the record cannot be read.
pub fn endOf(engine: *gs.ShardedGraphEngine, slot: u64) !End {
    const rec = try engine.shards[gs.shard_count.shardOfNode(slot)].node_store.getRawSlot(slot) orelse return .missing;
    return if (gs.node.isDeleted(&rec)) .deleted else .present;
}

pub const Edge = struct {
    type: []const u8,
    /// The ids queries see; null when the store no longer has it.
    id: ?u64,
    start: ?u64,
    end: ?u64,
    start_deleted: bool,
    end_deleted: bool,
    slots: struct { edge: u64, start: u64, end: u64, prop_head: u64 },

    pub fn jsonStringify(self: Edge, js: anytype) !void {
        try js.beginObject();
        try self.writeFields(js);
        try js.endObject();
    }

    pub fn writeFields(self: Edge, js: anytype) !void {
        inline for (.{ "type", "id", "start", "end", "start_deleted", "end_deleted" }) |name| {
            try js.objectField(name);
            try js.write(@field(self, name));
        }
    }
};

/// Append the relationships that lead out of `rec`, the record in `slot`, and
/// have a deleted end. Returns how many have an end without any record.
pub fn ofNode(arena: Allocator, engine: *gs.ShardedGraphEngine, slot: u64, rec: gs.node.NodeRec, out: *std.ArrayList(Edge)) !u64 {
    if (rec.out_head == 0) return 0;
    const shard = engine.shards[gs.shard_count.shardOfNode(slot)];
    const start_deleted = gs.node.isDeleted(&rec);
    var missing: u64 = 0;
    var it = shard.adj_out.expand(rec.out_head, null);
    defer it.deinit();
    while (try it.next()) |e| {
        const end = try endOf(engine, e.neighbor);
        if (end == .missing) missing += 1;
        if (end == .missing or (end == .present and !start_deleted)) continue;
        try out.append(arena, .{
            .type = try arena.dupe(u8, shard.label_dict.getName(e.rel_type) orelse "(unknown type)"),
            .id = if (e.public_id != 0) e.public_id else try storedId(arena, shard, e.prop_head, graph_store.INTERNAL_EDGE_ID_PROPERTY_KEY),
            .start = try nodeId(arena, engine, slot),
            .end = try nodeId(arena, engine, e.neighbor),
            .start_deleted = start_deleted,
            .end_deleted = end == .deleted,
            .slots = .{ .edge = e.edge_id, .start = slot, .end = e.neighbor, .prop_head = e.prop_head },
        });
    }
    return missing;
}

/// Calls `visit(context, slot, rec)` for the record of every deleted node of
/// shard `index` that still has a list of relationships.
pub fn deletedNodes(engine: *gs.ShardedGraphEngine, index: usize, context: anytype, comptime visit: fn (@TypeOf(context), u64, gs.node.NodeRec) anyerror!void) !void {
    const shard = engine.shards[index];
    // Node ids are striped over the shards.
    var slot: u64 = index;
    while (slot < shard.manifest.next_node_id) : (slot += gs.shard_count.SHARD_COUNT) {
        const rec = try shard.node_store.getRawSlot(slot) orelse continue;
        if (gs.node.isDeleted(&rec) and rec.out_head != 0) try visit(context, slot, rec);
    }
}

fn nodeId(arena: Allocator, engine: *gs.ShardedGraphEngine, slot: u64) !?u64 {
    const shard = engine.shards[gs.shard_count.shardOfNode(slot)];
    const rec = try shard.node_store.getRawSlot(slot) orelse return null;
    return storedId(arena, shard, rec.prop_head, graph_store.INTERNAL_NODE_ID_PROPERTY_KEY) catch |err| switch (err) {
        error.OutOfMemory => err,
        // The properties of a deleted node can have been cleared.
        else => if (gs.node.isDeleted(&rec)) null else err,
    };
}

fn storedId(arena: Allocator, shard: *gs.GraphEngine, prop_head: u64, key: []const u8) !?u64 {
    const value = try shard.getPropertyNoDerived(prop_head, key, arena) orelse return null;
    return switch (value) {
        .string => |s| graph_store.parsePersistedPublicId(s),
        else => null,
    };
}
