//! Decoding of client messages (QUIC frames and gRPC requests) in bounded
//! memory.
//!
//! An empty list element is two bytes on the wire and a whole `schema.Value`
//! once decoded, so a message under the transport's size limit decodes to
//! gigabytes.
// CANARY: REQ=REQ-APPSEC-BOUNDED-DECODE; FEATURE="WireProtocol"; ASPECT=DecodeMemoryBound; STATUS=TESTED; TEST=tests/test_appsec_hostile_values.zig; OWNER=security; UPDATED=2026-12-29
const std = @import("std");
const protobuf = @import("protobuf");
const user_memory = @import("../user_memory.zig");

/// The largest message read from a client that has not logged in. A HELLO is
/// a few short strings.
pub const max_anonymous_bytes: u32 = 64 * 1024;

/// The most memory one decoded message may take.
pub const max_decoded_bytes: usize = 256 * 1024 * 1024;

pub const too_complex_message = std.fmt.comptimePrint("the request holds more values than the server decodes in one message ({d} MiB of memory); split it", .{max_decoded_bytes >> 20});

/// Decode `bytes`; `deinit(allocator)` frees the result. A message that takes
/// more than `max_decoded_bytes` is `error.MessageTooComplex`.
///
/// The encoded and the decoded message are charged to `charge`, which the
/// caller releases when it is done with them; `error.UserMemoryExceeded` when
/// its user may hold no more.
pub fn decode(comptime T: type, allocator: std.mem.Allocator, bytes: []const u8, charge: *user_memory.Charge) !T {
    return decodeWithin(T, allocator, bytes, max_decoded_bytes, charge);
}

/// `decode` of a request charged to no user: only EXECUTE and the framed
/// client packets carry lists worth charging.
pub fn decodeUncharged(comptime T: type, allocator: std.mem.Allocator, bytes: []const u8) !T {
    var charge: user_memory.Charge = .{};
    return decodeWithin(T, allocator, bytes, max_decoded_bytes, &charge);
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

fn decodeWithin(comptime T: type, allocator: std.mem.Allocator, bytes: []const u8, limit: usize, charge: *user_memory.Charge) !T {
    if (!charge.cover(bytes.len)) return error.UserMemoryExceeded;
    // An arena: the library loses what it decoded before an error.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var bounded: Bounded = .{ .child = arena.allocator(), .left = limit, .limit = limit, .charge = charge, .encoded = bytes.len };
    var reader: std.Io.Reader = .fixed(bytes);
    const message = protobuf.decode(T, &reader, bounded.allocator()) catch |err|
        return if (bounded.over_user) error.UserMemoryExceeded else if (bounded.exceeded) error.MessageTooComplex else err;
    return protobuf.dupe(T, message, allocator);
}

/// Passes every request to `child` until `left` bytes are in use.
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

    fn fits(self: *Bounded, old: usize, new: usize) bool {
        if (new > old and new - old > self.left) self.exceeded = true;
        if (new > old and !self.exceeded and !self.charge.cover(self.encoded + self.limit - self.left + (new - old))) self.over_user = true;
        return !self.exceeded and !self.over_user;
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
    var charge: user_memory.Charge = .{};
    for (0..n) |k| bytes[head.len + 2 * k ..][0..2].* = .{ 0x1a, 0x00 };

    try std.testing.expectError(error.MessageTooComplex, decodeWithin(schema.ExecuteRequest, a, bytes, 64 * 1024, &charge));
    var req = try decode(schema.ExecuteRequest, a, bytes, &charge);
    defer req.deinit(a);
    try std.testing.expectEqualStrings("abc", req.query);
    try std.testing.expectEqual(@as(usize, n), req.params.items.len);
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
