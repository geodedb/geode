// Module implementation
// Document state management for LSP server

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

// CANARY: REQ=REQ-AUDIT-LSP-ONE-PASS; FEATURE="LspDiagnostics"; ASPECT=LinearInTextSize; STATUS=TESTED; TEST=src/cli/lsp/one_pass_test.zig; OWNER=lsp; UPDATED=2026-12-23
/// Characters and entries the providers have looked at, for the tests that
/// hold their work to a multiple of the text's length.
pub threadlocal var scan_steps: u64 = 0;

pub fn countSteps(n: usize) void {
    if (builtin.is_test) scan_steps += n;
}

/// GAP-0817: LSP position encoding (LSP 3.17 `PositionEncodingKind`). An LSP
/// `Position.character` is an offset into a line measured in CODE UNITS of the
/// negotiated encoding. The protocol DEFAULT (when the client offers nothing)
/// is UTF-16 — so a line containing multi-byte characters (e.g. `é`, an emoji)
/// places later tokens at a `character` value that differs from the byte
/// offset. Geode's document internals are UTF-8 byte slices, so every incoming
/// `character` must be translated from the negotiated encoding's code units to
/// a UTF-8 byte column before it can index the text. Failing to do this is the
/// exact UTF-8/UTF-16 drift this gap closes.
pub const PositionEncoding = enum {
    utf8,
    utf16,
    utf32,

    /// The LSP wire string for this encoding (the value advertised in the
    /// `initialize` result's `capabilities.positionEncoding`).
    pub fn toWire(self: PositionEncoding) []const u8 {
        return switch (self) {
            .utf8 => "utf-8",
            .utf16 => "utf-16",
            .utf32 => "utf-32",
        };
    }

    /// Parse an LSP `PositionEncodingKind` wire string. Returns null for an
    /// unknown value so the negotiator can skip it.
    pub fn fromWire(s: []const u8) ?PositionEncoding {
        if (std.mem.eql(u8, s, "utf-8")) return .utf8;
        if (std.mem.eql(u8, s, "utf-16")) return .utf16;
        if (std.mem.eql(u8, s, "utf-32")) return .utf32;
        return null;
    }
};

/// GAP-0817: number of code units a single Unicode code point occupies in
/// `encoding`. `byte_len` is the code point's UTF-8 byte length (1–4).
///   - utf-8:  the byte length itself.
///   - utf-16: 1 for code points in the BMP (UTF-8 length 1–3), 2 for
///             supplementary code points (UTF-8 length 4 — a surrogate pair).
///   - utf-32: always 1 (one code unit == one code point).
fn codeUnitsForCodePoint(byte_len: u3, encoding: PositionEncoding) u32 {
    return switch (encoding) {
        .utf8 => byte_len,
        .utf16 => if (byte_len == 4) 2 else 1,
        .utf32 => 1,
    };
}

/// GAP-0817: translate a `character` offset expressed in `encoding`'s code
/// units into a UTF-8 BYTE column within `line_text`. Fail-safe on malformed
/// UTF-8: an invalid lead byte is treated as a single-byte code unit so the
/// walk always terminates and never panics (a degraded-but-bounded result is
/// preferable to a crash on hostile input). If `character` lands past the end
/// of the line, the line's full byte length is returned (clamped), matching
/// the lenient `getOffset` boundary behavior. The returned value is a byte
/// column suitable for the byte-based `getOffset`.
pub fn codeUnitsToByteColumn(line_text: []const u8, character: u32, encoding: PositionEncoding) u32 {
    if (character == 0) return 0;
    // UTF-8 fast path: code units ARE bytes, but we still clamp to the line
    // length and validate continuation so a multi-byte char isn't split.
    var byte_i: usize = 0;
    var units: u32 = 0;
    while (byte_i < line_text.len) {
        if (units >= character) break;
        const lead = line_text[byte_i];
        const seq_len: u3 = std.unicode.utf8ByteSequenceLength(lead) catch 1;
        // Guard against a truncated/invalid sequence at the tail.
        const safe_len: usize = blk: {
            if (seq_len == 1) break :blk 1;
            if (byte_i + seq_len > line_text.len) break :blk 1;
            break :blk seq_len;
        };
        units += codeUnitsForCodePoint(@intCast(safe_len), encoding);
        byte_i += safe_len;
    }
    return @intCast(byte_i);
}

/// GAP-0817 (outbound): the inverse of `codeUnitsToByteColumn`. Translate a
/// UTF-8 BYTE column within `line_text` into a `character` offset expressed in
/// `encoding`'s code units, suitable for placing into an outbound LSP
/// `Position.character`. Geode's feature providers compute byte columns
/// (`offset - line_start`); a utf-16/utf-32 client expects code-unit columns, so
/// every outbound position on a multi-byte line must be converted or the client
/// renders ranges/locations at the wrong column.
///
/// Fail-safe, mirroring `codeUnitsToByteColumn`: an invalid lead byte is treated
/// as a single-byte sequence so the walk always terminates; a `byte_col` past
/// the end of the line clamps to the line's total code-unit width. UTF-8
/// sessions are an identity passthrough (code units ARE bytes) but still clamp.
pub fn byteColumnToCodeUnits(line_text: []const u8, byte_col: u32, encoding: PositionEncoding) u32 {
    if (byte_col == 0) return 0;
    var byte_i: usize = 0;
    var units: u32 = 0;
    while (byte_i < line_text.len) {
        if (byte_i >= byte_col) break;
        const lead = line_text[byte_i];
        const seq_len: u3 = std.unicode.utf8ByteSequenceLength(lead) catch 1;
        const safe_len: usize = blk: {
            if (seq_len == 1) break :blk 1;
            if (byte_i + seq_len > line_text.len) break :blk 1;
            break :blk seq_len;
        };
        // If byte_col lands in the MIDDLE of a multi-byte sequence (malformed
        // input from a client), count the whole code point — a code-unit column
        // cannot point inside a code point. The walk still terminates because
        // byte_i advances past byte_col.
        units += codeUnitsForCodePoint(@intCast(safe_len), encoding);
        byte_i += safe_len;
    }
    return units;
}

/// Where the lines of a text begin and how many code units precede a byte,
/// made in one pass so that a position costs no scan from the start.
const TextIndex = struct {
    line_starts: []const u32,
    /// Code units before every `mark_bytes`-th byte; empty for ASCII and for
    /// text that is not valid UTF-8.
    marks: []const Units,
    kind: enum { ascii, utf8, invalid },

    const mark_bytes = 256;
    const Units = struct { utf16: u32 = 0, utf32: u32 = 0 };

    fn init(allocator: Allocator, text: []const u8) !TextIndex {
        if (text.len > std.math.maxInt(u32)) return error.DocumentTooLarge;
        countSteps(text.len);
        var starts: std.ArrayList(u32) = .empty;
        errdefer starts.deinit(allocator);
        try starts.append(allocator, 0);
        var ascii = true;
        for (text, 0..) |c, i| {
            if (c == '\n') try starts.append(allocator, @intCast(i + 1));
            if (c >= 0x80) ascii = false;
        }
        var marks: std.ArrayList(Units) = .empty;
        errdefer marks.deinit(allocator);
        const valid = ascii or std.unicode.utf8ValidateSlice(text);
        if (!ascii and valid) {
            var units: Units = .{};
            for (text, 0..) |c, i| {
                if (i % mark_bytes == 0) try marks.append(allocator, units);
                add(&units, c);
            }
        }
        const line_starts = try starts.toOwnedSlice(allocator);
        errdefer allocator.free(line_starts);
        return .{
            .line_starts = line_starts,
            .marks = try marks.toOwnedSlice(allocator),
            .kind = if (ascii) .ascii else if (valid) .utf8 else .invalid,
        };
    }

    fn deinit(self: TextIndex, allocator: Allocator) void {
        allocator.free(self.line_starts);
        allocator.free(self.marks);
    }

    /// A code point counts where it begins.
    fn add(units: *Units, c: u8) void {
        if (c & 0xC0 == 0x80) return;
        units.utf32 += 1;
        units.utf16 += if (c >= 0xF0) 2 else 1;
    }

    fn unitsBefore(self: TextIndex, text: []const u8, offset: usize) Units {
        // `offset` can be the end of the text, on a mark that was not made.
        const mark = @min(offset / mark_bytes, self.marks.len -| 1);
        var units: Units = if (self.marks.len == 0) .{} else self.marks[mark];
        countSteps(offset - mark * mark_bytes);
        for (text[mark * mark_bytes .. offset]) |c| add(&units, c);
        return units;
    }
};

/// A byte position: line, and byte column in it.
pub const TextPosition = struct { line: u32, character: u32 };

pub const Document = struct {
    uri: []const u8,
    text: []const u8,
    version: i32,
    allocator: Allocator,
    index: TextIndex,

    pub fn init(allocator: Allocator, uri: []const u8, text: []const u8, version: i32) !*Document {
        // SONNY-6511: nothing leaks when an allocation fails.
        const doc = try allocator.create(Document);
        errdefer allocator.destroy(doc);
        const owned_uri = try allocator.dupe(u8, uri);
        errdefer allocator.free(owned_uri);
        const copy = try allocator.dupe(u8, text);
        errdefer allocator.free(copy);
        doc.* = .{
            .uri = owned_uri,
            .text = copy,
            .version = version,
            .allocator = allocator,
            .index = try TextIndex.init(allocator, copy),
        };
        return doc;
    }

    pub fn deinit(self: *Document) void {
        self.allocator.free(self.uri);
        self.allocator.free(self.text);
        self.index.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn update(self: *Document, new_text: []const u8, new_version: i32) !void {
        // SONNY-6511: copy first, so a failed copy keeps the old text instead
        // of leaving `text` pointing at freed memory.
        const copy = try self.allocator.dupe(u8, new_text);
        errdefer self.allocator.free(copy);
        const index = try TextIndex.init(self.allocator, copy);
        self.allocator.free(self.text);
        self.index.deinit(self.allocator);
        self.text = copy;
        self.index = index;
        self.version = new_version;
    }

    /// The line's text, without its newline.
    pub fn getLineContent(self: *const Document, line: u32) ?[]const u8 {
        countSteps(1);
        const starts = self.index.line_starts;
        if (line >= starts.len) return null;
        const end = if (line + 1 < starts.len) starts[line + 1] - 1 else self.text.len;
        return self.text[starts[line]..end];
    }

    pub fn getOffset(self: *const Document, line: u32, character: u32) ?usize {
        const content = self.getLineContent(line) orelse return null;
        if (character > content.len) return null;
        return @as(usize, self.index.line_starts[line]) + character;
    }

    /// The line and byte column of a byte offset.
    pub fn positionAt(self: *const Document, offset: usize) TextPosition {
        const starts = self.index.line_starts;
        const at: u32 = @intCast(@min(offset, self.text.len));
        // The last line that begins at or before it.
        var low: usize = 0;
        var high: usize = starts.len;
        while (high - low > 1) {
            countSteps(1);
            const middle = low + (high - low) / 2;
            if (starts[middle] <= at) low = middle else high = middle;
        }
        return .{ .line = @intCast(low), .character = at - starts[low] };
    }

    /// As `byteColumnToCodeUnits` for one of the document's lines, but without
    /// a walk over the line. Null when there is no such line.
    pub fn codeUnitColumn(self: *const Document, line: u32, byte_col: u32, encoding: PositionEncoding) ?u32 {
        const content = self.getLineContent(line) orelse return null;
        const col: u32 = @intCast(@min(byte_col, content.len));
        switch (self.index.kind) {
            .ascii => return col,
            // Not reachable from a client: JSON strings are valid UTF-8.
            .invalid => return byteColumnToCodeUnits(content, byte_col, encoding),
            .utf8 => {
                if (encoding == .utf8) {
                    // A column inside a code point counts all of it.
                    var end = col;
                    while (end < content.len and content[end] & 0xC0 == 0x80) end += 1;
                    return end;
                }
                const start: usize = self.index.line_starts[line];
                const from = self.index.unitsBefore(self.text, start);
                const to = self.index.unitsBefore(self.text, start + col);
                return if (encoding == .utf16) to.utf16 - from.utf16 else to.utf32 - from.utf32;
            },
        }
    }

    pub fn getWordAt(self: *const Document, offset: usize) ?[]const u8 {
        if (offset >= self.text.len) return null;

        var start = offset;
        var end = offset;

        // Move start back to beginning of word
        while (start > 0 and isIdentifierChar(self.text[start - 1])) {
            start -= 1;
        }

        // Move end forward to end of word
        while (end < self.text.len and isIdentifierChar(self.text[end])) {
            end += 1;
        }

        if (start == end) return null;
        return self.text[start..end];
    }

    fn isIdentifierChar(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_';
    }

    /// Find the position (line, column) of an identifier in the document text.
    /// Searches case-insensitively and ensures the match is a whole word.
    /// Skips comments (-- and // single-line, /* */ multi-line) and string literals.
    /// Returns null if not found.
    pub fn findIdentifierPosition(self: *const Document, identifier: []const u8) ?struct { line: u32, character: u32 } {
        if (identifier.len == 0) return null;

        var line: u32 = 0;
        var line_start: usize = 0;
        var i: usize = 0;
        var in_multiline_comment = false;

        defer countSteps(i);
        while (i < self.text.len) {
            // Check for newline
            if (self.text[i] == '\n') {
                line += 1;
                line_start = i + 1;
                i += 1;
                continue;
            }

            // Skip multi-line comments /* ... */
            if (in_multiline_comment) {
                if (i + 1 < self.text.len and self.text[i] == '*' and self.text[i + 1] == '/') {
                    in_multiline_comment = false;
                    i += 2;
                } else {
                    i += 1;
                }
                continue;
            }

            // Check for start of multi-line comment
            if (i + 1 < self.text.len and self.text[i] == '/' and self.text[i + 1] == '*') {
                in_multiline_comment = true;
                i += 2;
                continue;
            }

            // Check for single-line comments: -- or //
            if (i + 1 < self.text.len) {
                const c0 = self.text[i];
                const c1 = self.text[i + 1];
                if ((c0 == '-' and c1 == '-') or (c0 == '/' and c1 == '/')) {
                    // Skip to end of line
                    while (i < self.text.len and self.text[i] != '\n') {
                        i += 1;
                    }
                    continue;
                }
            }

            // Skip string literals (single and double quoted)
            if (self.text[i] == '\'' or self.text[i] == '"') {
                const quote_char = self.text[i];
                i += 1;
                // Skip until closing quote (handle escape sequences)
                while (i < self.text.len) {
                    if (self.text[i] == '\n') {
                        // Count newlines inside strings for accurate line tracking
                        line += 1;
                        line_start = i + 1;
                        i += 1;
                    } else if (self.text[i] == '\\' and i + 1 < self.text.len) {
                        // Skip escaped character
                        if (self.text[i + 1] == '\n') {
                            line += 1;
                            line_start = i + 2;
                        }
                        i += 2;
                    } else if (self.text[i] == quote_char) {
                        i += 1;
                        break;
                    } else {
                        i += 1;
                    }
                }
                continue;
            }

            // Check if this could be the start of the identifier
            // Must be preceded by non-identifier character or be at start
            const at_word_boundary = i == 0 or !isIdentifierChar(self.text[i - 1]);
            if (!at_word_boundary) {
                i += 1;
                continue;
            }

            // Check if we have enough characters left
            if (i + identifier.len > self.text.len) {
                i += 1;
                continue;
            }

            // Case-insensitive comparison
            var match = true;
            for (identifier, 0..) |c, j| {
                const doc_char = self.text[i + j];
                if (std.ascii.toLower(c) != std.ascii.toLower(doc_char)) {
                    match = false;
                    break;
                }
            }

            if (match) {
                // Check that it's followed by non-identifier character or end
                const end_pos = i + identifier.len;
                const at_word_end = end_pos >= self.text.len or !isIdentifierChar(self.text[end_pos]);

                if (at_word_end) {
                    return .{
                        .line = line,
                        .character = @intCast(i - line_start),
                    };
                }
            }

            i += 1;
        }

        return null;
    }
};

/// Where each identifier of a document occurs first, for a caller that has
/// many names to place: `Document.findIdentifierPosition` scans once for each.
pub const IdentifierIndex = struct {
    arena: std.heap.ArenaAllocator,
    doc: *const Document,
    /// By the name in lower case.
    first: std.StringHashMapUnmanaged(TextPosition) = .empty,
    /// Searches left for names that are not plain identifiers.
    scans_left: u8 = 16,

    pub fn init(allocator: Allocator, doc: *const Document) !IdentifierIndex {
        var self: IdentifierIndex = .{ .arena = std.heap.ArenaAllocator.init(allocator), .doc = doc };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        const text = doc.text;
        countSteps(text.len);
        var i: usize = 0;
        while (i < text.len) {
            const c = text[i];
            const next: u8 = if (i + 1 < text.len) text[i + 1] else 0;
            if (c == '/' and next == '*') {
                i = if (std.mem.indexOfPos(u8, text, i + 2, "*/")) |end| end + 2 else text.len;
            } else if ((c == '-' and next == '-') or (c == '/' and next == '/')) {
                i = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
            } else if (c == '\'' or c == '"') {
                i += 1;
                while (i < text.len and text[i] != c) i += if (text[i] == '\\') 2 else 1;
                i += 1;
            } else if (Document.isIdentifierChar(c)) {
                const start = i;
                while (i < text.len and Document.isIdentifierChar(text[i])) i += 1;
                const name = try std.ascii.allocLowerString(a, text[start..i]);
                const entry = try self.first.getOrPut(a, name);
                if (!entry.found_existing) entry.value_ptr.* = doc.positionAt(start) else a.free(name);
            } else i += 1;
        }
        return self;
    }

    pub fn deinit(self: *IdentifierIndex) void {
        self.arena.deinit();
    }

    pub fn find(self: *IdentifierIndex, name: []const u8) !?TextPosition {
        for (name) |c| {
            if (Document.isIdentifierChar(c)) continue;
            if (self.scans_left == 0) return null;
            self.scans_left -= 1;
            const pos = self.doc.findIdentifierPosition(name) orelse return null;
            return .{ .line = pos.line, .character = pos.character };
        }
        const a = self.arena.allocator();
        const key = try std.ascii.allocLowerString(a, name);
        defer a.free(key);
        return self.first.get(key);
    }
};

pub const DocumentStore = struct {
    documents: std.StringHashMap(*Document),
    allocator: Allocator,

    pub fn init(allocator: Allocator) DocumentStore {
        return .{
            .documents = std.StringHashMap(*Document).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *DocumentStore) void {
        var it = self.documents.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.*.deinit();
        }
        self.documents.deinit();
    }

    pub fn open(self: *DocumentStore, uri: []const u8, text: []const u8, version: i32) !void {
        // If document already exists, close it first to prevent leaks
        if (self.documents.get(uri)) |existing_doc| {
            _ = self.documents.remove(uri);
            existing_doc.deinit();
        }

        const doc = try Document.init(self.allocator, uri, text, version);
        errdefer doc.deinit();
        try self.documents.put(doc.uri, doc);
    }

    pub fn close(self: *DocumentStore, uri: []const u8) void {
        if (self.documents.get(uri)) |doc| {
            _ = self.documents.remove(uri);
            doc.deinit();
        }
    }

    pub fn get(self: *const DocumentStore, uri: []const u8) ?*Document {
        return self.documents.get(uri);
    }

    pub fn update(self: *DocumentStore, uri: []const u8, text: []const u8, version: i32) !void {
        if (self.documents.get(uri)) |doc| {
            try doc.update(text, version);
        }
    }
};
