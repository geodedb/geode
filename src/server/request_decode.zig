//! Decoding of client messages (QUIC frames and gRPC requests) in bounded
//! memory.
//!
//! An empty list element is two bytes on the wire and a whole `schema.Value`
//! once decoded, so a message under the transport's size limit decodes to
//! gigabytes. The decoder also runs before anything has checked who sent the
//! message: six 16 MiB frames from a client that never logged in were enough
//! for the kernel to kill the server.
// CANARY: REQ=REQ-APPSEC-BOUNDED-DECODE; FEATURE="WireProtocol"; ASPECT=DecodeMemoryBound; STATUS=TESTED; TEST=tests/test_appsec_hostile_values.zig; OWNER=security; UPDATED=2026-12-22
const std = @import("std");
const protobuf = @import("protobuf");
const user_memory = @import("../user_memory.zig");

/// The largest message read from a client that has not logged in. A HELLO is
/// a few short strings.
pub const max_anonymous_bytes: u32 = 64 * 1024;

/// The most memory one decoded message may take.
pub const max_decoded_bytes: usize = 256 * 1024 * 1024;

/// Decode `bytes`. A message that takes more than `max_decoded_bytes` is
/// `error.MessageTooComplex`. The result is freed with `allocator`, as if
/// `protobuf.decode` had made it.
///
/// The encoded and the decoded message are charged to `charge`, which the
/// caller releases when it is done with them; `error.UserMemoryExceeded` when
/// its user may hold no more.
pub fn decode(comptime T: type, allocator: std.mem.Allocator, bytes: []const u8, charge: *user_memory.Charge) !T {
    return decodeWithin(T, allocator, bytes, max_decoded_bytes, charge);
}

fn decodeWithin(comptime T: type, allocator: std.mem.Allocator, bytes: []const u8, limit: usize, charge: *user_memory.Charge) !T {
    if (!charge.cover(bytes.len)) return error.UserMemoryExceeded;
    var bounded: Bounded = .{ .child = allocator, .left = limit, .limit = limit, .charge = charge, .encoded = bytes.len };
    var reader: std.Io.Reader = .fixed(bytes);
    return protobuf.decode(T, &reader, bounded.allocator()) catch |err|
        if (bounded.over_user) error.UserMemoryExceeded else if (bounded.exceeded) error.MessageTooComplex else err;
}

/// The bytes of top-level field `number` of an encoded message (the last one,
/// which is the one a decoder keeps), or null when there is none or the
/// message is malformed. Reads the wire form only and allocates nothing.
pub fn lengthDelimitedField(bytes: []const u8, number: u32) ?[]const u8 {
    var found: ?[]const u8 = null;
    var i: usize = 0;
    while (i < bytes.len) {
        const tag = varint(bytes, &i) orelse return null;
        switch (@as(u3, @truncate(tag))) {
            0 => _ = varint(bytes, &i) orelse return null,
            1 => i += 8,
            2 => {
                const len = varint(bytes, &i) orelse return null;
                if (len > bytes.len - i) return null;
                if (tag >> 3 == number) found = bytes[i..][0..@intCast(len)];
                i += @intCast(len);
            },
            5 => i += 4,
            else => return null,
        }
    }
    return if (i == bytes.len) found else null;
}

fn varint(bytes: []const u8, i: *usize) ?u64 {
    var value: u64 = 0;
    for (0..10) |n| {
        if (i.* >= bytes.len) return null;
        const byte = bytes[i.*];
        i.* += 1;
        if (n == 9 and byte > 1) return null;
        value |= @as(u64, byte & 0x7f) << @intCast(7 * n);
        if (byte < 0x80) return value;
    }
    return null;
}

/// Passes every request to `child` until `left` bytes are in use. The memory
/// is the child's: it may be freed there after this is gone.
const Bounded = struct {
    child: std.mem.Allocator,
    left: usize,
    limit: usize,
    charge: *user_memory.Charge,
    encoded: usize,
    exceeded: bool = false,
    over_user: bool = false,

    fn allocator(self: *Bounded) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn take(self: *Bounded, old: usize, new: usize) bool {
        if (new > old and new - old > self.left) {
            self.exceeded = true;
            return false;
        }
        if (new > old and !self.charge.cover(self.encoded + self.limit - self.left + (new - old))) {
            self.over_user = true;
            return false;
        }
        return true;
    }

    fn settle(self: *Bounded, old: usize, new: usize) void {
        self.left = self.left + old - new;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Bounded = @ptrCast(@alignCast(ctx));
        if (!self.take(0, len)) return null;
        const ptr = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.settle(0, len);
        return ptr;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *Bounded = @ptrCast(@alignCast(ctx));
        if (!self.take(memory.len, new_len)) return false;
        if (!self.child.rawResize(memory, alignment, new_len, ra)) return false;
        self.settle(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *Bounded = @ptrCast(@alignCast(ctx));
        if (!self.take(memory.len, new_len)) return null;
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

test "a small message that decodes to a large one is refused, and freed" {
    const schema = @import("schema");
    const a = std.testing.allocator;
    // ListValue.values: `n` empty elements.
    const n = 20_000;
    const bytes = try a.alloc(u8, 2 * n);
    defer a.free(bytes);
    for (0..n) |k| bytes[2 * k ..][0..2].* = .{ 0x0a, 0x00 };
    var charge: user_memory.Charge = .{};

    try std.testing.expectError(error.MessageTooComplex, decodeWithin(schema.ListValue, a, bytes, 64 * 1024, &charge));
    var list = try decode(schema.ListValue, a, bytes, &charge);
    defer list.deinit(a);
    try std.testing.expectEqual(@as(usize, n), list.values.items.len);
}

test "lengthDelimitedField" {
    const f = lengthDelimitedField;
    // 1: "ab", 2: varint 300, 1: "c", 3: fixed32
    const m = [_]u8{ 0x0a, 2, 'a', 'b', 0x10, 0xac, 0x02, 0x0a, 1, 'c', 0x1d, 0, 0, 0, 0 };
    try std.testing.expectEqualStrings("c", f(&m, 1).?);
    try std.testing.expectEqual(null, f(&m, 2));
    try std.testing.expectEqual(null, f(&m, 4));
    // Cut anywhere inside a field, it is malformed.
    for ([_]usize{ 1, 2, 3, 5, 6, 8, 9, 11, 14 }) |n| try std.testing.expectEqual(null, f(m[0..n], 1));
    try std.testing.expectEqual(null, f(&.{ 0x0a, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01 }, 1));
}
