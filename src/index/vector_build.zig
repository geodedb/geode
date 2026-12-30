// CANARY: REQ=REQ-SONNY-779-INDEX-BUDGET; FEATURE="VectorIndex"; ASPECT=BoundedBuild; STATUS=TESTED; TEST=tests/test_sonny779_vector_budget.zig; OWNER=index; UPDATED=2026-12-30
//! One private build, one live-byte budget for ID snapshots, transient
//! vectors, the replacement index and construction scratch. No allocation
//! made during construction can consume the next build's allowance.
const std = @import("std");
const reads = @import("../read_budget.zig");
const Allocator = std.mem.Allocator;

pub const Limits = struct {
    bytes: usize = 2048 * 1024 * 1024,
    chunk: usize = 65536,

    pub fn configured() Limits {
        const mb = number("GEODE_VECTOR_BUILD_BUDGET_MB", 2048);
        return .{
            .bytes = if (mb == 0) std.math.maxInt(usize) else mb *| (1024 * 1024),
            .chunk = std.math.clamp(number("GEODE_VECTOR_BUILD_CHUNK", 65536), 1, 65536),
        };
    }

    fn number(comptime name: [:0]const u8, fallback: usize) usize {
        const value = std.c.getenv(name) orelse return fallback;
        return std.fmt.parseInt(usize, std.mem.span(value), 10) catch fallback;
    }
};

pub const Budget = struct {
    limit: usize,
    used: usize = 0,
    peak: usize = 0,
    refused: bool = false,

    pub fn check(self: *const Budget) !void {
        if (self.refused) return error.VectorBuildBudgetExceeded;
        if (reads.cancelled()) return error.VectorBuildCancelled;
        if (reads.streamCancelSource()) |f| if (f.load(.acquire)) return error.VectorBuildCancelled;
        if (reads.watchdogCancelSource()) |f| if (f.load(.acquire)) return error.VectorBuildCancelled;
    }

    fn fits(self: *Budget, n: usize) bool {
        if (n > self.limit -| self.used) {
            self.refused = true;
            return false;
        }
        return !self.refused;
    }

    fn account(self: *Budget, old: usize, new: usize) void {
        self.used = self.used - old + new;
        self.peak = @max(self.peak, self.used);
    }
};

// During construction the index has exactly one writer. Before any other
// thread can see it, detach the build's stack-local meter permanently. The
// index keeps its forwarding allocator until its last reader releases it.
pub const Port = struct {
    child: Allocator,
    budget: ?*Budget,

    pub fn allocator(self: *Port) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const p: *Port = @ptrCast(@alignCast(ctx));
        if (p.budget) |b| if (!b.fits(len)) return null;
        const ptr = p.child.rawAlloc(len, alignment, ra) orelse return null;
        if (p.budget) |b| b.account(0, len);
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) bool {
        const p: *Port = @ptrCast(@alignCast(ctx));
        if (p.budget) |b| if (n > memory.len and !b.fits(n - memory.len)) return false;
        if (!p.child.rawResize(memory, alignment, n, ra)) return false;
        if (p.budget) |b| b.account(memory.len, n);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const p: *Port = @ptrCast(@alignCast(ctx));
        if (p.budget) |b| if (n > memory.len and !b.fits(n - memory.len)) return null;
        const ptr = p.child.rawRemap(memory, alignment, n, ra) orelse return null;
        if (p.budget) |b| b.account(memory.len, n);
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const p: *Port = @ptrCast(@alignCast(ctx));
        p.child.rawFree(memory, alignment, ra);
        if (p.budget) |b| b.account(memory.len, 0);
    }
};
