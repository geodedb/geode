// CANARY: REQ=REQ-AUDIT-NODE-WITHOUT-ID; FEATURE="StorageIntegrity"; ASPECT=RecordsWithoutId; STATUS=TESTED; TEST=tests/test_audit_undo_kill_steps.zig; OWNER=storage; UPDATED=2026-12-23
//! Node records without an id. A node's public id is a property of its
//! record. Before 2026-12-23 it was written in an engine commit of its own
//! after the record and its labels, so a kill between the two left a record
//! that names no node. Now both are in one commit; what an earlier version
//! left (or a record whose id is damaged) is found when the graph is first
//! used:
//!
//!   * every read skips it, relationships to it included: counts, scans,
//!     ordered and index reads answer the same nodes;
//!   * it stays on disk, since it can be the last trace of a real node: an
//!     ERROR per graph and start names the slots, and `geode storage verify`
//!     lists them;
//!   * only a proven leftover of a killed undo is deleted, by the start that
//!     finishes that undo (`txn_durable_undo.recoverAtStartup`).

const std = @import("std");
const gs = @import("graph_storage");

/// The slots of one graph's records without an id, ascending. Written while
/// the graph is built and by the start's undo, before any other thread reads
/// the graph.
pub const Slots = struct {
    items: []u64 = &.{},

    pub fn deinit(self: *Slots, allocator: std.mem.Allocator) void {
        allocator.free(self.items);
        self.* = .{};
    }

    /// Takes `items`.
    pub fn set(self: *Slots, allocator: std.mem.Allocator, items: []u64) void {
        std.mem.sort(u64, items, {}, std.sort.asc(u64));
        self.deinit(allocator);
        self.items = items;
    }

    pub fn has(self: *const Slots, slot: u64) bool {
        if (self.items.len == 0) return false;
        return std.sort.binarySearch(u64, self.items, slot, struct {
            fn order(want: u64, item: u64) std.math.Order {
                return std.math.order(want, item);
            }
        }.order) != null;
    }

    pub fn remove(self: *Slots, allocator: std.mem.Allocator, slot: u64) !void {
        const left = try allocator.alloc(u64, self.items.len);
        var n: usize = 0;
        for (self.items) |s| if (s != slot) {
            left[n] = s;
            n += 1;
        };
        const items = allocator.realloc(left, n) catch |err| {
            allocator.free(left);
            return err;
        };
        self.deinit(allocator);
        self.items = items;
    }

    /// `slots[from..]` without these.
    pub fn dropFrom(self: *const Slots, slots: *std.ArrayList(u64), from: usize) void {
        if (self.items.len == 0) return;
        var n = from;
        for (slots.items[from..]) |s| if (!self.has(s)) {
            slots.items[n] = s;
            n += 1;
        };
        slots.shrinkRetainingCapacity(n);
    }

    /// `edges` without those to one of these. Takes `edges`.
    pub fn dropEdges(self: *const Slots, allocator: std.mem.Allocator, edges: []gs.edge.EdgeEntry) ![]gs.edge.EdgeEntry {
        if (self.items.len == 0) return edges;
        var n: usize = 0;
        for (edges) |e| if (!self.has(e.neighbor)) {
            edges[n] = e;
            n += 1;
        };
        if (n == edges.len) return edges;
        defer allocator.free(edges);
        return allocator.dupe(gs.edge.EdgeEntry, edges[0..n]);
    }
};

/// What a record without an id still holds.
pub const Found = struct {
    graph: []const u8,
    slot: u64,
    labels: []const []const u8,
    /// User-visible ones.
    properties: usize,
    relationships: bool,

    pub fn deinit(self: *const Found, allocator: std.mem.Allocator) void {
        allocator.free(self.graph);
        for (self.labels) |l| allocator.free(l);
        allocator.free(self.labels);
    }
};

test "slots without an id: sorted, found, removed and dropped" {
    const a = std.testing.allocator;
    var s: Slots = .{};
    defer s.deinit(a);
    try std.testing.expect(!s.has(3));
    s.set(a, try a.dupe(u64, &.{ 9, 3, 5 }));
    try std.testing.expect(s.has(3) and s.has(5) and s.has(9) and !s.has(4));
    var l: std.ArrayList(u64) = .empty;
    defer l.deinit(a);
    try l.appendSlice(a, &.{ 3, 1, 3, 4, 9, 2 });
    s.dropFrom(&l, 1);
    try std.testing.expectEqualSlices(u64, &.{ 3, 1, 4, 2 }, l.items);
    try s.remove(a, 5);
    try std.testing.expectEqualSlices(u64, &.{ 3, 9 }, s.items);
}
