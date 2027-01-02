//! The JSON line of one CLI audit event (`--audit-file`).

const std = @import("std");

/// The fields are escaped and never cut short. Caller frees.
pub fn line(allocator: std.mem.Allocator, timestamp: i64, category: []const u8, action: []const u8, outcome: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    std.json.Stringify.value(.{
        .timestamp = timestamp,
        .category = category,
        .action = action,
        .outcome = outcome,
        .actor = "geode-cli",
    }, .{}, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}
