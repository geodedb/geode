//! Owned decoding for URI userinfo. Passphrases require percent-encoded spaces;
//! '+' remains a literal plus because URI userinfo is not form encoding.
const std = @import("std");

fn hexByte(raw: []const u8) !u8 {
    const high = std.fmt.charToDigit(raw[0], 16) catch return error.InvalidDsnCredential;
    const low = std.fmt.charToDigit(raw[1], 16) catch return error.InvalidDsnCredential;
    return high * 16 + low;
}

pub fn decode(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var length = raw.len;
    var index: usize = 0;
    while (index < raw.len) {
        if (raw[index] == 0) return error.InvalidDsnCredential;
        if (raw[index] == '%') {
            if (raw.len - index < 3) return error.InvalidDsnCredential;
            const byte = try hexByte(raw[index + 1 ..][0..2]);
            if (byte == 0) return error.InvalidDsnCredential;
            length -= 2;
            index += 3;
        } else index += 1;
    }
    const result = try allocator.alloc(u8, length);
    index = 0;
    var output: usize = 0;
    while (index < raw.len) : (output += 1) {
        if (raw[index] == '%') {
            result[output] = hexByte(raw[index + 1 ..][0..2]) catch unreachable;
            index += 3;
        } else {
            result[output] = raw[index];
            index += 1;
        }
    }
    return result;
}
