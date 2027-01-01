const std = @import("std");

// strings 0.7.1 can normalize directly into caller-owned buffers. Keep
// ownership here through the final shrink, including on allocation failure.
// Grow the combining window only if an unusually long segment needs it.
pub fn normalizeNfc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    const normalization = @import("strings").normalization;
    var initial: [normalization.nf_window]u21 = undefined;
    var spill: std.ArrayList(u21) = .empty;
    defer spill.deinit(allocator);
    var out: std.ArrayList(u8) = try .initCapacity(allocator, input.len);
    defer out.deinit(allocator);
    while (true) {
        const window = if (spill.capacity == 0) &initial else spill.allocatedSlice();
        const bytes = normalization.normalizeIntoWindow(input, .nfc, out.allocatedSlice(), window) catch |err| switch (err) {
            error.InvalidUtf8 => return error.InvalidUtf8,
            error.NoSpaceLeft => {
                try out.ensureTotalCapacity(allocator, std.math.add(usize, out.capacity, 1) catch return error.OutOfMemory);
                continue;
            },
            error.SegmentTooLong => {
                try spill.ensureTotalCapacity(allocator, std.math.add(usize, window.len, 1) catch return error.OutOfMemory);
                continue;
            },
        };
        out.items.len = bytes.len;
        return out.toOwnedSlice(allocator);
    }
}
