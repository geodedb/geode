//! Decoding of client messages (QUIC frames and gRPC requests) in bounded
//! memory.
//!
//! An empty list element is two bytes on the wire and a whole `schema.Value`
//! once decoded, so a message under the transport's size limit decodes to
//! gigabytes.
// CANARY: REQ=REQ-APPSEC-BOUNDED-DECODE; FEATURE="WireProtocol"; ASPECT=DecodeMemoryBound; STATUS=TESTED; TEST=tests/test_appsec_hostile_values.zig; OWNER=security; UPDATED=2026-12-29
const std = @import("std");
const protobuf = @import("protobuf");

/// The most memory one decoded message may take.
pub const max_decoded_bytes: usize = 256 * 1024 * 1024;

pub const too_complex_message = std.fmt.comptimePrint("the request holds more values than the server decodes in one message ({d} MiB of memory); split it", .{max_decoded_bytes >> 20});

/// Decode `bytes`; `deinit(allocator)` frees the result. A message that takes
/// more than `max_decoded_bytes` is `error.MessageTooComplex`.
pub fn decode(comptime T: type, allocator: std.mem.Allocator, bytes: []const u8) !T {
    return decodeWithin(T, allocator, bytes, max_decoded_bytes);
}

fn decodeWithin(comptime T: type, allocator: std.mem.Allocator, bytes: []const u8, limit: usize) !T {
    // An arena: the library loses what it decoded before an error.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var bounded: Bounded = .{ .child = arena.allocator(), .left = limit };
    var reader: std.Io.Reader = .fixed(bytes);
    const message = protobuf.decode(T, &reader, bounded.allocator()) catch |err|
        return if (bounded.exceeded) error.MessageTooComplex else err;
    return protobuf.dupe(T, message, allocator);
}

/// Passes every request to `child` until `left` bytes are in use.
const Bounded = struct {
    child: std.mem.Allocator,
    left: usize,
    exceeded: bool = false,

    fn allocator(self: *Bounded) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn fits(self: *Bounded, old: usize, new: usize) bool {
        if (new > old and new - old > self.left) self.exceeded = true;
        return !self.exceeded;
    }

    fn settle(self: *Bounded, old: usize, new: usize) void {
        self.left = self.left + old - new;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Bounded = @ptrCast(@alignCast(ctx));
        if (!self.fits(0, len)) return null;
        const ptr = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.settle(0, len);
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *Bounded = @ptrCast(@alignCast(ctx));
        if (!self.fits(memory.len, new_len)) return false;
        if (!self.child.rawResize(memory, alignment, new_len, ra)) return false;
        self.settle(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *Bounded = @ptrCast(@alignCast(ctx));
        if (!self.fits(memory.len, new_len)) return null;
        const ptr = self.child.rawRemap(memory, alignment, new_len, ra) orelse return null;
        self.settle(memory.len, new_len);
        return ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Bounded = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ra);
        self.settle(memory.len, 0);
    }
};

test "request_decode: a small message that decodes to a large one is refused, and freed" {
    const schema = @import("schema");
    const a = std.testing.allocator;
    // ExecuteRequest: a query, then params (field 3) of `n` empty elements. The
    // query is what a decoder that stops midway leaves behind.
    const n = 20_000;
    const head = [_]u8{ 0x12, 3, 'a', 'b', 'c' };
    const bytes = try a.alloc(u8, head.len + 2 * n);
    defer a.free(bytes);
    bytes[0..head.len].* = head;
    for (0..n) |k| bytes[head.len + 2 * k ..][0..2].* = .{ 0x1a, 0x00 };

    try std.testing.expectError(error.MessageTooComplex, decodeWithin(schema.ExecuteRequest, a, bytes, 64 * 1024));
    var req = try decode(schema.ExecuteRequest, a, bytes);
    defer req.deinit(a);
    try std.testing.expectEqualStrings("abc", req.query);
    try std.testing.expectEqual(@as(usize, n), req.params.items.len);
}
