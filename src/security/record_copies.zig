// CANARY: REQ=REQ-AUDIT-SECWC-RECORD-COPIES; FEATURE="PeriodicHmacVerification"; ASPECT=CopiesOfARecord; STATUS=TESTED; TEST=tests/test_audit_auth_record_copies.zig; OWNER=security; UPDATED=2026-12-24
//! Security records stored twice. A record's HMAC does not cover the node it
//! is on and the auth chain counts record ids, so a signed copy beside a
//! changed original let the chain verify on one node while a login read the
//! other. Two nodes that hold one record must be the same in every property
//! and role edge; anything else is no intact chain, also when both are signed
//! (an old signed copy brings back an old password).
const std = @import("std");
const geode = @import("geode");
const graph_store = geode.graph_store;
const user_storage = @import("user_storage");
const Backend = user_storage.UserStorageBackend;
const GRAPH = graph_store.SECURITY_GRAPH_NAME;

/// The nodes that hold one record, or the users that share one name.
pub const Group = struct {
    label: []const u8,
    /// The record's id; of users that share a name, the first one's.
    id: u64,
    same_name: bool = false,
    /// They do not all say the same.
    conflict: bool = false,
    nodes: std.ArrayList(u64) = .empty,
};

pub const Groups = struct {
    items: std.ArrayList(Group) = .empty,

    pub fn deinit(self: *Groups, allocator: std.mem.Allocator) void {
        for (self.items.items) |*g| g.nodes.deinit(allocator);
        self.items.deinit(allocator);
    }

    pub fn conflicts(self: *const Groups) usize {
        var n: usize = 0;
        for (self.items.items) |g| n += @intFromBool(g.conflict);
        return n;
    }

    /// One line per record that is there in versions that differ.
    pub fn write(self: *const Groups, w: *std.Io.Writer) !void {
        for (self.items.items) |g| {
            if (!g.conflict) continue;
            if (g.same_name) {
                try w.print("{d} user records share one name (record {d} and others): nodes", .{ g.nodes.items.len, g.id });
            } else try w.print("{s} record {d} is stored {d} times and the copies differ: nodes", .{ g.label, g.id, g.nodes.items.len });
            for (g.nodes.items) |n| try w.print(" {d}", .{n});
            try w.writeByte('\n');
        }
    }
};

/// Every record of `store` that more than one node holds. Under the locks
/// `verifyChain` needs.
pub fn find(allocator: std.mem.Allocator, store: *graph_store.GraphStore) !Groups {
    var groups: Groups = .{};
    errdefer groups.deinit(allocator);
    for (Backend.record_labels) |label| {
        var seen: std.AutoHashMap(u64, u64) = .init(allocator);
        defer seen.deinit();
        for (store.getNodesByLabel(GRAPH, label) orelse continue) |node_id| {
            const key = (try Backend.recordKey(store, label, node_id)) orelse continue;
            const first = try seen.getOrPut(key);
            if (!first.found_existing) {
                first.value_ptr.* = node_id;
                continue;
            }
            if (sameSlot(store, first.value_ptr.*, node_id)) continue;
            try add(allocator, &groups, label, key, false, first.value_ptr.*, node_id, !try identical(store, label, key, first.value_ptr.*, node_id));
        }
        if (std.mem.eql(u8, label, user_storage.USER_LABEL)) try findSharedNames(allocator, store, &seen, &groups);
    }
    return groups;
}

/// A login names a user, not a record id.
fn findSharedNames(allocator: std.mem.Allocator, store: *graph_store.GraphStore, users: *std.AutoHashMap(u64, u64), groups: *Groups) !void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var names: std.StringHashMap(struct { id: u64, node: u64 }) = .init(arena.allocator());
    var it = users.iterator();
    while (it.next()) |e| {
        const name = switch ((try store.getNodePropertyOrError(e.value_ptr.*, "username")) orelse continue) {
            .String => |s| try arena.allocator().dupe(u8, s),
            else => continue,
        };
        const first = try names.getOrPut(name);
        if (!first.found_existing) {
            first.value_ptr.* = .{ .id = e.key_ptr.*, .node = e.value_ptr.* };
        } else try add(allocator, groups, user_storage.USER_LABEL, first.value_ptr.id, true, first.value_ptr.node, e.value_ptr.*, true);
    }
}

fn add(allocator: std.mem.Allocator, groups: *Groups, label: []const u8, id: u64, same_name: bool, first: u64, node_id: u64, conflict: bool) !void {
    const g = for (groups.items.items) |*g| {
        if (g.id == id and g.same_name == same_name and std.mem.eql(u8, g.label, label)) break g;
    } else blk: {
        try groups.items.append(allocator, .{ .label = label, .id = id, .same_name = same_name });
        const g = &groups.items.items[groups.items.items.len - 1];
        try g.nodes.append(allocator, first);
        break :blk g;
    };
    try g.nodes.append(allocator, node_id);
    g.conflict = g.conflict or conflict;
}

/// Two public ids of one engine node: one record, stored once.
fn sameSlot(store: *graph_store.GraphStore, a: u64, b: u64) bool {
    if (a == b) return true;
    const slot = store.nodeSlotOf(GRAPH, a) orelse return false;
    return slot == (store.nodeSlotOf(GRAPH, b) orelse return false);
}

fn identical(store: *graph_store.GraphStore, label: []const u8, key: u64, a: u64, b: u64) !bool {
    // A grant is its id (user, graph and action, or user and role): a second
    // one gives nothing more. 0.8.23 stored such a grant again after a restart.
    if (std.mem.eql(u8, label, user_storage.GRAPH_GRANT_LABEL) or std.mem.eql(u8, label, user_storage.FLE_ROLE_GRANT_LABEL)) {
        for ([_]u64{ a, b }) |n| if (!try Backend.isWholeGrant(store, label, n, key)) return false;
        return true;
    }
    return std.mem.eql(u8, &(try fingerprint(store, label, a)), &(try fingerprint(store, label, b)));
}

/// Everything the node says: its properties and its role edges.
fn fingerprint(store: *graph_store.GraphStore, label: []const u8, node_id: u64) ![32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    {
        const node = (try store.getNodePtrHydratedChecked(node_id)) orelse return error.NodeNotFound;
        // The map is sorted by key.
        var it = node.properties.iterator();
        while (it.next()) |e| {
            addText(&h, e.key_ptr.*);
            h.update(@tagName(e.value_ptr.*));
            switch (e.value_ptr.*) {
                .String => |s| addText(&h, s),
                .Int => |i| h.update(std.mem.asBytes(&i)),
                .Bool => |b| h.update(&.{@intFromBool(b)}),
                // No record has one: equal to no other node.
                else => h.update(std.mem.asBytes(&node_id)),
            }
        }
    }
    if (std.mem.eql(u8, label, user_storage.ROLE_LABEL)) {
        // Users hold it: taking it away would take their role.
        if (try store.getIncomingEdgeIdsOrError(node_id)) |edges| if (edges.len > 0) h.update(std.mem.asBytes(&node_id));
    } else if (try store.getOutgoingEdgeIdsOrError(node_id)) |edges| {
        for (edges) |edge_id| {
            const edge = (try store.getEdgePtrHydratedChecked(edge_id)) orelse continue;
            addText(&h, edge.label);
            h.update(std.mem.asBytes(&edge.to_id));
        }
    }
    return h.finalResult();
}

fn addText(h: *std.crypto.hash.sha2.Sha256, text: []const u8) void {
    h.update(std.mem.asBytes(&text.len));
    h.update(text);
}

/// Take away the second nodes that say what the first one says, before a
/// change would make them differ. `Backend` maps one of them.
pub fn dropIdentical(allocator: std.mem.Allocator, storage: *Backend) !void {
    var groups = try find(allocator, storage.store);
    defer groups.deinit(allocator);
    for (groups.items.items) |g| {
        if (g.conflict) continue;
        const kept = storage.mappedNode(g.label, g.id) orelse continue;
        for (g.nodes.items) |n| if (n != kept) try storage.deleteNodeChecked(n);
    }
}

// Values that are secret, or a digest of one: only compared.
const hidden = [_][]const u8{ "password_hash", "salt", "mfa_secret", "hmac", "digests" };

/// What each node of a group says, for the operator who has to choose. No
/// hash or secret is shown, only whether it is the first node's.
pub fn describe(store: *graph_store.GraphStore, g: *const Group, w: *std.Io.Writer, signed: []const bool) !void {
    for (g.nodes.items, 0..) |node_id, i| {
        try w.print("  node {d}: {s}\n", .{ node_id, if (signed[i]) "signed with the HMAC key" else "NOT as it was signed" });
        {
            const node = (try store.getNodePtrHydratedChecked(node_id)) orelse return error.NodeNotFound;
            var it = node.properties.iterator();
            while (it.next()) |e| {
                if (isHidden(e.key_ptr.*)) continue;
                try w.print("    {s}: ", .{e.key_ptr.*});
                switch (e.value_ptr.*) {
                    .String => |s| for (s) |c| try w.writeByte(if (std.ascii.isPrint(c)) c else '?'),
                    .Int => |v| try w.print("{d}", .{v}),
                    .Bool => |v| try w.print("{}", .{v}),
                    else => try w.writeAll("(a value no record has)"),
                }
                try w.writeByte('\n');
            }
        }
        for (hidden) |key| {
            if (std.mem.eql(u8, key, "hmac")) continue;
            const here = try digestOf(store, node_id, key) orelse continue;
            const first = try digestOf(store, g.nodes.items[0], key);
            try w.print("    {s}: set{s}\n", .{ key, if (i == 0) "" else if (first != null and std.mem.eql(u8, &first.?, &here)) ", the same as on the first node" else ", another than on the first node" });
        }
        const edges = (try store.getOutgoingEdgeIdsOrError(node_id)) orelse continue;
        for (edges) |edge_id| {
            const edge = (try store.getEdgePtrHydratedChecked(edge_id)) orelse continue;
            const to = edge.to_id;
            const name = (try store.getNodePropertyOrError(to, "name")) orelse continue;
            if (name != .String) continue;
            try w.writeAll("    role: ");
            for (name.String) |c| try w.writeByte(if (std.ascii.isPrint(c)) c else '?');
            try w.writeByte('\n');
        }
    }
}

fn isHidden(key: []const u8) bool {
    for (hidden) |h| if (std.mem.eql(u8, h, key)) return true;
    return false;
}

fn digestOf(store: *graph_store.GraphStore, node_id: u64, key: []const u8) !?[32]u8 {
    const v = (try store.getNodePropertyOrError(node_id, key)) orelse return null;
    if (v != .String or v.String.len == 0) return null;
    var out: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(v.String, &out, .{});
    return out;
}
