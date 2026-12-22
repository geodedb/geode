//! Read a bounded prefix of an append-only server log while the child runs.
const std = @import("std");

/// A size-caching reader can read past the size it observed, then underflow
/// when computing its next read. Limit this poll to the size on one handle.
/// Later appended bytes are picked up on the next poll.
pub fn snapshot(io: std.Io, path: []const u8, allocator: std.mem.Allocator, limit: usize) ![]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const size = try file.length(io);
    if (size > limit) return error.FileTooBig;
    const text = try allocator.alloc(u8, @intCast(size));
    errdefer allocator.free(text);
    if (try file.readPositionalAll(io, text, 0) != text.len) return error.UnexpectedEndOfFile;
    return text;
}
