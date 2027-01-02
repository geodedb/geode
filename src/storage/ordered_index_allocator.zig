// CANARY: REQ=REQ-AUDIT-LIVE-ORDERED-TREE-DOUBLE-FREE; FEATURE="OrderedIndex"; ASPECT=RefusedMemoryNoDoubleFree; STATUS=TESTED; TEST=tests/test_audit_live_ordered_tree_refusal.zig; OWNER=storage; UPDATED=2026-12-23
//! The allocator Geode gives graph-storage's ordered trees.
//!
//! When an allocation is refused, the library (up to 0.4.33) frees keys that
//! the tree still holds, or frees one twice (`insert` and `splitLeaf` in
//! ordered_btree.zig). From a refused allocation until the next one that
//! succeeds, or until `settle`, this one therefore frees nothing. The keys the
//! tree still holds stay valid and are freed once, with the tree; what the
//! failed call let go of is lost: at most half a leaf and the call's buffers, on
//! top of the subtree the library itself loses when an inner node cannot split.
//!
//! Memory comes from the parent unchanged, so blocks the parent gave out
//! before may be freed here, and the other way round.

const std = @import("std");

/// A larger block that is refused is a file buffer, not part of a tree: its
/// owner's frees are sound, and losing them would lose the whole buffer.
const tree_block_max = 1 << 20;

pub const Guard = struct {
    parent: std.mem.Allocator = undefined,
    refused: std.atomic.Value(bool) = .init(false),

    pub fn allocator(self: *Guard) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    /// The failed call has returned: free normally again.
    pub fn settle(self: *Guard) void {
        self.refused.store(false, .monotonic);
    }

    fn alloc(p: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Guard = @ptrCast(@alignCast(p));
        const block = self.parent.rawAlloc(len, alignment, ra);
        self.refused.store(block == null and len <= tree_block_max, .monotonic);
        return block;
    }
    fn resize(p: *anyopaque, m: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *Guard = @ptrCast(@alignCast(p));
        return self.parent.rawResize(m, alignment, new_len, ra);
    }
    fn remap(p: *anyopaque, m: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *Guard = @ptrCast(@alignCast(p));
        return self.parent.rawRemap(m, alignment, new_len, ra);
    }
    fn free(p: *anyopaque, m: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Guard = @ptrCast(@alignCast(p));
        if (!self.refused.load(.monotonic)) self.parent.rawFree(m, alignment, ra);
    }
};

/// One guard for each shard of `engine`; free them after the engine.
pub fn install(gpa: std.mem.Allocator, engine: anytype) ![]Guard {
    const guards = try gpa.alloc(Guard, engine.shards.len);
    for (guards, engine.shards) |*guard, shard| guardIndex(guard, &shard.ordered_property_index);
    return guards;
}

pub fn guardIndex(guard: *Guard, index: anytype) void {
    guard.* = .{ .parent = index.allocator };
    index.allocator = guard.allocator();
    for (index.entries.items) |*e| e.tree.allocator = guard.allocator();
}
