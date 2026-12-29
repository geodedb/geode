//! An allocator that refuses to hold more than a limit of another's memory.
//! Memory it handed out may be freed through the other one directly.
//!
//! CANARY: REQ=REQ-AUDIT-PARSE-COST; FEATURE="ParseLimits"; ASPECT=MemoryRefusedWhenTaken; STATUS=TESTED; TEST=tests/test_audit_parse_cost.zig; OWNER=parser; UPDATED=2026-12-24

const std = @import("std");
const Alignment = std.mem.Alignment;

pub const LimitedAllocator = struct {
    child: std.mem.Allocator,
    left: usize,
    /// Whether something was refused.
    refused: bool = false,

    pub fn allocator(self: *LimitedAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn take(self: *LimitedAllocator, old: usize, new: usize) bool {
        if (new > old and new - old > self.left) {
            self.refused = true;
            return false;
        }
        return true;
    }

    fn count(self: *LimitedAllocator, old: usize, new: usize) void {
        self.left = self.left + old - new;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        if (!self.take(0, len)) return null;
        const out = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.count(0, len);
        return out;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        // Refused here, the caller allocates anew: `alloc` decides.
        if (new_len > memory.len and new_len - memory.len > self.left) return false;
        if (!self.child.rawResize(memory, alignment, new_len, ra)) return false;
        self.count(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and new_len - memory.len > self.left) return null;
        const out = self.child.rawRemap(memory, alignment, new_len, ra) orelse return null;
        self.count(memory.len, new_len);
        return out;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ra);
        self.count(memory.len, 0);
    }
};
