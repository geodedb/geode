// A thread that runs short of memory, for tests.

const std = @import("std");
/// What the global store and its adapter allocate from
/// (`graph_store.global_allocator`): `use` puts the fault in their place.
const base = std.heap.smp_allocator;

/// `base`, refusing the arming thread's allocation `at` (all
/// from there on when `rest`).
pub const Fault = struct {
    armed: bool = false,
    thread: std.Thread.Id = 0,
    at: usize = 0,
    seen: usize = 0,
    rest: bool = false,
    hit: bool = false,

    pub fn allocator(self: *Fault) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    pub fn arm(self: *Fault, at: usize, rest: bool) void {
        self.* = .{ .thread = std.Thread.getCurrentId(), .at = at, .rest = rest };
        self.armed = true;
    }
    /// Every allocation `store` and its storage adapter make themselves.
    pub fn use(self: *Fault, store: anytype, adapter: anytype) void {
        store.allocator = self.allocator();
        adapter.allocator = self.allocator();
    }
    fn alloc(ctx: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Fault = @ptrCast(@alignCast(ctx));
        if (@atomicLoad(bool, &self.armed, .acquire) and std.Thread.getCurrentId() == self.thread) {
            defer self.seen += 1;
            if (self.seen == self.at or (self.rest and self.seen > self.at)) {
                self.hit = true;
                return null;
            }
        }
        return base.rawAlloc(len, al, ra);
    }
    fn resize(_: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) bool {
        return base.rawResize(m, al, n, ra);
    }
    fn remap(_: *anyopaque, m: []u8, al: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        return base.rawRemap(m, al, n, ra);
    }
    fn free(_: *anyopaque, m: []u8, al: std.mem.Alignment, ra: usize) void {
        base.rawFree(m, al, ra);
    }
};
