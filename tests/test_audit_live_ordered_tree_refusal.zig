//! graph-storage's ordered index when memory runs out: each allocation is
//! refused in turn while an index is filled, and every free of memory that is
//! not live is counted. Nothing is really freed, so a second free is counted
//! instead of damaging the heap.
//!
//! CANARY: REQ=REQ-AUDIT-LIVE-ORDERED-TREE-DOUBLE-FREE; FEATURE="OrderedIndex"; ASPECT=RefusedMemoryNoDoubleFree; STATUS=TESTED; TEST=tests/test_audit_live_ordered_tree_refusal.zig; OWNER=storage; UPDATED=2026-12-23

const std = @import("std");
const testing = std.testing;
const gs = @import("graph_storage");
const guard_mod = @import("ordered_index_allocator");
const Index = gs.ordered_property_index.OrderedPropertyIndex;

const Track = struct {
    arena: std.heap.ArenaAllocator,
    live: std.AutoHashMapUnmanaged(usize, void) = .empty,
    left: usize,
    refused: bool = false,
    bad: usize = 0,

    fn allocator(self: *Track) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(p: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Track = @ptrCast(@alignCast(p));
        if (self.left > 0) {
            self.left -= 1;
        } else if (!self.refused) {
            self.refused = true;
            return null;
        }
        const m = self.arena.allocator().rawAlloc(len, alignment, ra) orelse @panic("out of memory");
        self.live.put(std.heap.smp_allocator, @intFromPtr(m), {}) catch @panic("out of memory");
        return m;
    }
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn free(p: *anyopaque, m: []u8, _: std.mem.Alignment, _: usize) void {
        const self: *Track = @ptrCast(@alignCast(p));
        if (!self.live.remove(@intFromPtr(m.ptr))) self.bad += 1;
    }
};

const Outcome = struct { refused: bool, double_frees: usize, lost: usize };

/// Fills an index with `nodes` nodes and refuses allocation `after`, counted
/// from the insert of node `first`; then rebuilds and closes it.
fn refuseOnce(first: usize, nodes: usize, guarded: bool, after: usize) !Outcome {
    var track: Track = .{ .arena = .init(std.heap.smp_allocator), .left = std.math.maxInt(usize) };
    defer track.arena.deinit();
    defer track.live.deinit(std.heap.smp_allocator);
    var guard: guard_mod.Guard = .{};
    var index = Index.init(track.allocator());
    // Registered before the guard, as an index the open has loaded.
    try index.registerIndex(1, "k");
    if (guarded) guard_mod.guardIndex(&guard, &index);
    for (0..first) |i| try index.insert(1, "k", .{ .int = @intCast(i) }, i);
    track.left = after;
    var failed = false;
    for (first..nodes) |i| {
        index.insert(1, "k", .{ .int = @intCast(i) }, i) catch {
            failed = true;
            break;
        };
    }
    try testing.expectEqual(track.refused, failed);
    // Only the filling is refused, not what follows it.
    track.left = std.math.maxInt(usize);
    guard.settle();
    index.clearTrees();
    if (track.bad == 0) {
        for (0..nodes) |i| try index.insert(1, "k", .{ .int = @intCast(i) }, i);
        try testing.expectEqual(@as(?usize, nodes), index.treeLen(1, "k"));
    }
    index.deinit();
    return .{ .refused = track.refused, .double_frees = track.bad, .lost = track.live.count() };
}

/// The first leaf, its split, several leaves, and the split of an inner node
/// (more than 64 leaves of 32 keys).
const sizes = [_][2]usize{ .{ 0, 6 }, .{ 0, 66 }, .{ 0, 300 }, .{ 2000, 2200 } };

test "guarded: no refused allocation frees a key twice" {
    for (sizes) |s| {
        var after: usize = 0;
        while (true) : (after += 1) {
            const alone = try refuseOnce(s[0], s[1], false, after);
            const with = try refuseOnce(s[0], s[1], true, after);
            errdefer std.debug.print("{d} nodes, refusal {d}: {any}, library alone {any}\n", .{ s[1], after, with, alone });
            try testing.expectEqual(@as(usize, 0), with.double_frees);
            // The library alone can lose half of a split inner node; the guard
            // adds at most half a leaf and a few containers.
            try testing.expect(with.lost <= alone.lost + 80);
            if (!with.refused) {
                try testing.expectEqual(@as(usize, 0), with.lost);
                break;
            }
        }
        try testing.expect(after > s[1] - s[0]);
    }
}

test "library alone: no refused allocation frees a key twice" {
    var with_double: usize = 0;
    for (sizes) |s| {
        var after: usize = 0;
        while (true) : (after += 1) {
            const r = try refuseOnce(s[0], s[1], false, after);
            if (r.double_frees != 0) with_double += 1;
            if (!r.refused) break;
        }
        std.debug.print("up to {d} nodes: {d} refusals freed memory twice\n", .{ s[1], with_double });
    }
    try testing.expectEqual(@as(usize, 0), with_double);
}
