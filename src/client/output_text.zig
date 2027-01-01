// CANARY: REQ=REQ-APPSEC-OUTPUT-TEXT; FEATURE="AppSecFuzz"; ASPECT=TerminalOutput; STATUS=TESTED; TEST=tests/test_appsec_output.zig; OWNER=security; UPDATED=2026-12-29
//! Text from the server on its way to the user's terminal or a file.
//!
//! A stored value is whatever some other user wrote. Printed raw, its escape
//! sequences are the terminal's instructions (CWE-150): they retitle the
//! window, hide or repaint rows, and on some terminals set the clipboard. Its
//! line breaks add rows to a table, and its quotes and commas fields to a CSV
//! record.
const std = @import("std");

/// The length of the control character at `text[i]`, or 0 when it is not one:
/// C0, DEL, and C1 as UTF-8 (`C2 80` to `C2 9F`; U+009B is CSI). A byte that is
/// not part of well-formed UTF-8 counts too, since a terminal that is not in
/// UTF-8 mode reads a bare 0x9B the same way. `i` must be the start of a
/// character.
pub fn controlLen(text: []const u8, i: usize) usize {
    const c = text[i];
    if (c < 0x20 or c == 0x7f) return 1;
    if (c < 0x80) return 0;
    const n = std.unicode.utf8ByteSequenceLength(c) catch return 1;
    if (i + n > text.len or !std.unicode.utf8ValidateSlice(text[i..][0..n])) return 1;
    return if (c == 0xc2 and text[i + 1] < 0xa0) n else 0;
}

/// The bytes of the character at `text[i]`, 1 when it is not one.
pub fn sequenceLen(text: []const u8, i: usize) usize {
    const n = std.unicode.utf8ByteSequenceLength(text[i]) catch return 1;
    return if (i + n <= text.len) n else 1;
}

pub const Lines = enum {
    /// One table cell or message: a line break is shown as `\n`.
    single,
    /// A block of text the server laid out (EXPLAIN): its line breaks and tabs
    /// stay.
    block,
};

/// `text` with each control character written as an escape a reader can see
/// (`\n`, `\x1b`). Returns `text` itself when it holds none, so most values
/// cost a scan and no allocation; `allocator` should be an arena.
pub fn visible(allocator: std.mem.Allocator, text: []const u8, lines: Lines) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var clean_from: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const n = controlLen(text, i);
        if (n == 0 or (lines == .block and (text[i] == '\n' or text[i] == '\r' or text[i] == '\t'))) {
            i += if (n == 0) sequenceLen(text, i) else n;
            continue;
        }
        try out.appendSlice(allocator, text[clean_from..i]);
        switch (text[i]) {
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => try out.print(allocator, "\\x{x:0>2}", .{text[i + n - 1]}),
        }
        i += n;
        clean_from = i;
    }
    if (clean_from == 0) return text;
    try out.appendSlice(allocator, text[clean_from..]);
    return out.toOwnedSlice(allocator);
}

/// `json`, a serialized JSON text, with DEL and the C1 controls as `\u00XX`.
/// The serializer escapes C0 only. Both can stand only inside a string, where
/// the escape means the same character, so the document's value is unchanged.
pub fn jsonForTerminal(allocator: std.mem.Allocator, json: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var clean_from: usize = 0;
    var i: usize = 0;
    while (i < json.len) {
        const n = controlLen(json, i);
        const c1 = n == 2;
        if (!c1 and json[i] != 0x7f) {
            i += if (n == 0) sequenceLen(json, i) else n;
            continue;
        }
        try out.appendSlice(allocator, json[clean_from..i]);
        try out.print(allocator, "\\u{x:0>4}", .{json[i + n - 1]});
        i += n;
        clean_from = i;
    }
    if (clean_from == 0) return json;
    try out.appendSlice(allocator, json[clean_from..]);
    return out.toOwnedSlice(allocator);
}

/// One RFC 4180 field: quoted when it holds a separator, a quote or a line
/// break, with each quote doubled. A CSV is data for another program, so its
/// control characters are kept unless it is going to a terminal.
pub fn csvField(allocator: std.mem.Allocator, text: []const u8, to_terminal: bool) std.mem.Allocator.Error![]const u8 {
    const value = if (to_terminal) try visible(allocator, text, .single) else text;
    if (std.mem.indexOfAny(u8, value, ",\"\r\n") == null) return value;
    var out: std.ArrayList(u8) = .empty;
    try out.append(allocator, '"');
    for (value) |c| {
        if (c == '"') try out.append(allocator, '"');
        try out.append(allocator, c);
    }
    try out.append(allocator, '"');
    return out.toOwnedSlice(allocator);
}

/// `text` cut to at most `max` bytes, never inside a character.
pub fn truncated(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
    return text[0..end];
}

test "visible shows every control character and nothing else changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("\\x1b[31mred\\x9b2J\\x07", try visible(a, "\x1b[31mred\u{9b}2J\x07", .single));
    try std.testing.expectEqualStrings("\\x9b2J", try visible(a, "\x9b2J", .single));
    try std.testing.expectEqualStrings("a\\nb", try visible(a, "a\nb", .single));
    try std.testing.expectEqualStrings("a\nb\\x7f", try visible(a, "a\nb\x7f", .block));
    const plain = "Zoë 日本 🙂 \u{a0}";
    try std.testing.expectEqual(plain.ptr, (try visible(a, plain, .single)).ptr);
}

test "jsonForTerminal keeps the value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try jsonForTerminal(a, "{\"v\":\"\u{9b}2J\x7fé\"}");
    try std.testing.expectEqualStrings("{\"v\":\"\\u009b2J\\u007fé\"}", out);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, out, .{});
    try std.testing.expectEqualStrings("\u{9b}2J\x7fé", parsed.object.get("v").?.string);
}

test "csvField quotes what would end the field" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("\"a\"\"b,c\"", try csvField(a, "a\"b,c", false));
    try std.testing.expectEqualStrings("\"a\nb\"", try csvField(a, "a\nb", false));
    try std.testing.expectEqualStrings("a\\nb\\x1b", try csvField(a, "a\nb\x1b", true));
}
