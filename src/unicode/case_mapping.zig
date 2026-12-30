//! Unicode 15.1 default full casing (not language-tailored case folding).
const std = @import("std");
const tables = @import("generated/case_mapping.zig");
pub const Direction = enum { upper, lower };

fn hasProperty(cp: u21, ranges: []const tables.Range) bool {
    var lo: usize = 0;
    var hi = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (cp < ranges[mid].first) hi = mid else if (cp > ranges[mid].last) lo = mid + 1 else return true;
    }
    return false;
}

fn lookup(cp: u21, mappings: []const tables.Mapping) ?[]const u21 {
    var lo: usize = 0;
    var hi = mappings.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (cp < mappings[mid].cp) hi = mid else if (cp > mappings[mid].cp) lo = mid + 1 else return mappings[mid].mapped;
    }
    return null;
}

fn append(allocator: std.mem.Allocator, out: *std.ArrayList(u8), cp: u21) !void {
    var bytes: [4]u8 = undefined;
    const n = try std.unicode.utf8Encode(cp, &bytes);
    try out.appendSlice(allocator, bytes[0..n]);
}

// strings 0.7.1 can normalize directly into caller-owned buffers. Keep
// ownership here through the final shrink, including on allocation failure.
// Grow the combining window only if an unusually long segment needs it.
fn normalizeNfc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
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

pub fn convert(allocator: std.mem.Allocator, input: []const u8, direction: Direction) ![]u8 {
    // NFC before casing keeps combining iota-subscript after its accents
    // (SpecialCasing.txt); normalize the result as well for Geode strings.
    const normalized = try normalizeNfc(allocator, input);
    defer allocator.free(normalized);
    const view = try std.unicode.Utf8View.init(normalized);
    var it = view.iterator();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var preceded_by_cased = false;
    while (it.nextCodepoint()) |cp| {
        var final_sigma = false;
        if (direction == .lower and cp == 0x3a3 and preceded_by_cased) {
            var lookahead = it;
            final_sigma = true;
            while (lookahead.nextCodepoint()) |next| {
                if (hasProperty(next, &tables.Case_Ignorable)) continue;
                final_sigma = !hasProperty(next, &tables.Cased);
                break;
            }
        }
        if (final_sigma) {
            try append(allocator, &out, 0x3c2);
        } else if (lookup(cp, if (direction == .upper) &tables.upper else &tables.lower)) |mapped| {
            for (mapped) |next| try append(allocator, &out, next);
        } else {
            try append(allocator, &out, cp);
        }
        if (!hasProperty(cp, &tables.Case_Ignorable)) preceded_by_cased = hasProperty(cp, &tables.Cased);
    }
    const result = try normalizeNfc(allocator, out.items);
    out.deinit(allocator);
    return result;
}

test "nfc_keeps_uncomposed_marks_with_their_starter" {
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "i\u{307} x", .expected = "i\u{307} x" },
        .{ .input = "\u{307}a", .expected = "\u{307}a" },
        .{ .input = "e\u{301} x", .expected = "é x" },
        .{ .input = "a\u{305}\u{301}", .expected = "a\u{305}\u{301}" },
        .{ .input = "\u{1100}\u{1161}\u{11a8}", .expected = "각" },
    };
    for (cases) |case| {
        const result = try normalizeNfc(std.testing.allocator, case.input);
        defer std.testing.allocator.free(result);
        try std.testing.expectEqualStrings(case.expected, result);
    }
}

fn checkConversionAllocationFailures(allocator: std.mem.Allocator) !void {
    const upper = try convert(allocator, "Straße ﬃ e\u{301}", .upper);
    defer allocator.free(upper);
    try std.testing.expectEqualStrings("STRASSE FFI É", upper);
    const lower = try convert(allocator, "İ ΟΣ 𐐀", .lower);
    defer allocator.free(lower);
    try std.testing.expectEqualStrings("i\u{307} ος 𐐨", lower);
}

test "conversion_allocation_failures_release_intermediate_buffers" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkConversionAllocationFailures, .{});
}

test "invalid_utf8_is_rejected_without_leaking" {
    const invalid = [_][]const u8{ "\xff", "\xc0\xaf", "\xed\xa0\x80", "\xf4\x90\x80\x80", "\xe2\x82" };
    for (invalid) |input| {
        for ([_]Direction{ .upper, .lower }) |direction| {
            try std.testing.expectError(error.InvalidUtf8, convert(std.testing.allocator, input, direction));
        }
    }
}

test "full_mapping_expansions_and_context" {
    const cases = [_]struct { input: []const u8, expected: []const u8, direction: Direction }{
        .{ .input = "Straße ﬃ", .expected = "STRASSE FFI", .direction = .upper },
        .{ .input = "İ ΟΣ ΟΣΑ Σ", .expected = "i\u{307} ος οσα σ", .direction = .lower },
        .{ .input = "Ο'Σ'", .expected = "ο'ς'", .direction = .lower },
        .{ .input = "ΟΣ'Α", .expected = "οσ'α", .direction = .lower },
        .{ .input = "ΟΣ\u{301}Α", .expected = "οσ\u{301}α", .direction = .lower },
        .{ .input = "�", .expected = "�", .direction = .lower },
        .{ .input = "𐐀", .expected = "𐐨", .direction = .lower },
    };
    for (cases) |case| {
        const result = try convert(std.testing.allocator, case.input, case.direction);
        defer std.testing.allocator.free(result);
        try std.testing.expectEqualStrings(case.expected, result);
    }
}

fn checkLongSegment(allocator: std.mem.Allocator) !void {
    const marks = "\u{305}" ** 513;
    const result = try convert(allocator, "a" ++ marks ++ "ß", .upper);
    defer allocator.free(result);
    try std.testing.expectEqualStrings("A" ++ marks ++ "SS", result);
}

test "long combining segments survive window growth and allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, checkLongSegment, .{});
}

test "NFC expansion and empty strings" {
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "", .expected = "" },
        .{ .input = "\u{344}", .expected = "\u{308}\u{301}" },
    };
    for (cases) |case| {
        const actual = try normalizeNfc(std.testing.allocator, case.input);
        defer std.testing.allocator.free(actual);
        try std.testing.expectEqualStrings(case.expected, actual);
    }
}
