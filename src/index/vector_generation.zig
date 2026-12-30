//! Metadata for an in-memory vector generation. The graph, its schema
//! and its dimension pins are durable. Reload builds a fresh generation.
// CANARY: REQ=REQ-SONNY-VECTOR-GENERATION-001; FEATURE="VectorIndex"; ASPECT=GenerationPromotion; STATUS=TESTED; TEST=tests/test_vector_generation_promotion.zig; OWNER=index; UPDATED=2026-12-30
const std = @import("std");
const builds = @import("vector_build.zig");

pub const State = enum { live, retired, rejected };

pub const Generation = struct {
    id: i64 = 0,
    state: State = .live,
    entity_count: usize = 0,
    expected_count: usize = 0,
    digest: u64 = 0,
    built_at: i64 = 0,

    pub fn add(self: *Generation, id: u64, vector: []const f32) void {
        self.digest ^= std.hash.Wyhash.hash(id, std.mem.sliceAsBytes(vector));
        self.entity_count += 1;
    }
};

pub const Snapshot = struct {
    live: Generation,
    previous: ?Generation = null,
    rejected: ?Generation = null,
};

// A digest is diagnostic. Confirm the stored vectors themselves before
// exchanging versions. A rollback must never reinstate an earlier write.
pub fn interchangeable(allocator: std.mem.Allocator, a: anytype, b: @TypeOf(a)) !bool {
    if (a.dimension != b.dimension or a.metric != b.metric or
        a.generation.digest != b.generation.digest or
        a.ids.count() != b.ids.count()) return false;
    const left = if (a.hnsw_index) |*index| index else return b.hnsw_index == null;
    const right = if (b.hnsw_index) |*index| index else return false;
    if (left.count() != a.ids.count() or right.count() != b.ids.count()) return false;
    // Same source order is the common case. Compare directly without
    // allocating. A different insertion order requires a bounded join.
    var budget = builds.Budget{ .limit = builds.Limits.configured().bytes };
    try budget.check();
    for (left.nodes.items, right.nodes.items) |x, y| {
        try budget.check();
        if (x.id != y.id) break;
        if (!std.mem.eql(u8, std.mem.sliceAsBytes(x.vector), std.mem.sliceAsBytes(y.vector))) return false;
    } else return true;
    var scratch = builds.Port{ .child = allocator, .budget = &budget };
    const bounded = scratch.allocator();
    var by_id: std.AutoHashMapUnmanaged(u64, []const f32) = .empty;
    defer by_id.deinit(bounded);
    by_id.ensureTotalCapacity(bounded, left.count()) catch |err| {
        if (budget.refused) return error.VectorBuildBudgetExceeded;
        return err;
    };
    for (left.nodes.items) |row| {
        try budget.check();
        by_id.putAssumeCapacity(row.id, row.vector);
    }
    if (by_id.count() != left.count()) return false;
    for (right.nodes.items) |row| {
        try budget.check();
        const expected = by_id.fetchRemove(row.id) orelse return false;
        if (!std.mem.eql(u8, std.mem.sliceAsBytes(expected.value), std.mem.sliceAsBytes(row.vector))) return false;
    }
    return by_id.count() == 0;
}
