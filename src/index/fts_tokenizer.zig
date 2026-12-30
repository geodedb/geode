const std = @import("std");
const fts = @import("fts_storage_lib");

/// Re-export the posting type the tokenizer produces so consumers (e.g. the
/// fulltext DDL backfill in execution/fts_index_ops.zig) can name it without
/// taking a second import of `fts_storage_lib`.
pub const TermPosting = fts.TermPosting;
// Relative path import of the sibling unicode helper, mirroring src/index/fulltext.zig
// (which path-imports `../unicode/geode_unicode.zig`). fts_tokenizer.zig lives inside
// the geode module (root src/lib.zig, root dir src/), so from src/index/ the path
// `../unicode/geode_unicode.zig` resolves to the SAME file instance lib.zig already
// uses — no named module, no module diamond. geode_unicode imports only std.
const geode_unicode = @import("../unicode/geode_unicode.zig");
const strings = @import("strings");
const normalizeNfc = @import("../unicode/normalization.zig").normalizeNfc;

/// Version-2 term normalization. Not used for unversioned persisted indexes:
/// changing their analyzer without rebuilding would silently miss old terms.
/// Reject invalid UTF-8 and normalization-limit errors instead of storing a
/// noncanonical fallback. The caller owns the returned bytes.
pub fn normalizeTermV2(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const nfc = try normalizeNfc(allocator, raw);
    defer allocator.free(nfc);
    const folded = try geode_unicode.foldCase(allocator, nfc);
    defer allocator.free(folded);
    return normalizeNfc(allocator, folded);
}

// CANARY: REQ=REQ-GQL-FTS-002; FEATURE="FTS Tokenizer"; ASPECT=Tokenize; STATUS=TESTED; TEST=test_fts_tokenizer; OWNER=index; UPDATED=2026-05-30
//
// Standalone full-text tokenizer producing fts_storage TermPostings.
//
// Behavior preserved EXACTLY from src/index/fulltext.zig:
//   - Token boundary: a token is a maximal run of characters c where
//     `std.ascii.isAlphanumeric(c) or c == '_'`. Any other byte is a separator.
//     (fulltext.zig `tokenize`, ~lines 177-202.)
//   - Position numbering: each token's ordinal is its index in the RAW token
//     stream (0,1,2,...) assigned BEFORE stopword removal, matching the
//     `Token.position = tokens.items.len` assignment in fulltext.zig. Phrase
//     alignment therefore survives stopword filtering.
//   - Stopwords: the same 24-word English set from fulltext.zig (init, ~lines
//     59-63). fulltext.zig's `search` (~line 117) tests the RAW token text
//     (`self.stopwords.contains(token.text)`) BEFORE normalization, so we do the
//     same: the stopword check runs on the raw token bytes. For the all-lowercase
//     ASCII stopword set this is equivalent to a post-normalize check, but we
//     mirror the actual source to avoid drift.
//   - Normalize: NFC then case fold, via geode_unicode.nfcNormalize +
//     geode_unicode.foldCase, identical to fulltext.zig `normalize`
//     (~lines 204-212). A token that normalizes to empty is dropped.
//   - Grouping: positions per unique normalized term are accumulated, then ONE
//     TermPosting{ term, positions, field } is emitted per term with positions
//     sorted strictly ascending (the fts_storage lib rejects non-monotonic
//     positions and one-posting-per-term).
//
// Memory: the result outlives all scratch state; every term, positions slice,
// and (non-null) field is duped with `allocator`. `field` is duped per posting
// so freeTermPostings can free each posting's field independently with no
// double-free. Free with freeTermPostings.

// The English stopword set. Copied verbatim from src/index/fulltext.zig init
// (the 24 words there). Compared against the RAW token bytes, matching
// fulltext.zig's search-time `self.stopwords.contains(token.text)`.
const stopwords = [_][]const u8{
    "a",    "an",  "and", "are", "as",   "at",   "be",  "by", "for",
    "from", "has", "he",  "in",  "is",   "it",   "its", "of", "on",
    "that", "the", "to",  "was", "will", "with",
};

fn isStopword(token: []const u8) bool {
    for (stopwords) |w| {
        if (std.mem.eql(u8, w, token)) return true;
    }
    return false;
}

/// Tokenize `text` into fts_storage TermPostings: split -> normalize (NFC +
/// case-fold) -> drop stopwords -> group by term with ascending ordinal
/// positions. `field` is copied into every emitted TermPosting (caller sets it
/// to the property name, or null). Caller owns the result; free with
/// freeTermPostings.
pub fn tokenize(allocator: std.mem.Allocator, text: []const u8, field: ?[]const u8) ![]fts.TermPosting {
    // Accumulate positions per unique normalized term. Insertion order is
    // preserved via `order` so output is deterministic (first-seen order).
    var groups = std.StringHashMap(std.ArrayListUnmanaged(u32)).init(allocator);
    defer {
        var it = groups.iterator();
        while (it.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(allocator);
        }
        groups.deinit();
    }

    var order: std.ArrayListUnmanaged([]const u8) = .empty;
    defer order.deinit(allocator);

    var raw_ordinal: u32 = 0;
    var i: usize = 0;
    while (i < text.len) {
        // Skip separators (anything not alphanumeric and not '_').
        while (i < text.len and !(std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) : (i += 1) {}
        if (i >= text.len) break;

        const start = i;
        while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) : (i += 1) {}
        if (i <= start) continue; // defensive; not reachable

        const raw = text[start..i];
        const position = raw_ordinal;
        raw_ordinal += 1;

        // Stopword check on the RAW token bytes (matches fulltext.zig search).
        if (isStopword(raw)) continue;

        // Normalize: NFC then case fold (matches fulltext.zig normalize).
        const nfc = try geode_unicode.nfcNormalize(allocator, raw);
        defer allocator.free(nfc);
        const folded = try geode_unicode.foldCase(allocator, nfc);
        var grouped = false;
        defer if (!grouped) allocator.free(folded);

        if (folded.len == 0) continue; // dropped: normalizes to empty

        const gop = try groups.getOrPut(folded);
        if (!gop.found_existing) {
            // The map now owns the normalized key. Initialize its list
            // before the next fallible operation so cleanup can always
            // visit every entry, including on allocation failure.
            grouped = true;
            gop.value_ptr.* = .empty;
            try order.append(allocator, folded);
        }
        try gop.value_ptr.append(allocator, position);
    }

    if (order.items.len == 0) return &[_]fts.TermPosting{};

    var result = try allocator.alloc(fts.TermPosting, order.items.len);
    var built: usize = 0;
    errdefer {
        for (result[0..built]) |p| {
            allocator.free(p.term);
            allocator.free(p.positions);
            if (p.field) |f| allocator.free(f);
        }
        allocator.free(result);
    }

    for (order.items) |key| {
        const positions_list = groups.getPtr(key).?;
        // Positions are appended in raw-stream order, hence already strictly
        // ascending; sort defensively to satisfy the fts_storage contract.
        const positions = try allocator.dupe(u32, positions_list.items);
        errdefer allocator.free(positions);
        std.mem.sort(u32, positions, {}, std.sort.asc(u32));

        const term_copy = try allocator.dupe(u8, key);
        errdefer allocator.free(term_copy);

        var field_copy: ?[]const u8 = null;
        if (field) |f| {
            field_copy = try allocator.dupe(u8, f);
        }

        result[built] = .{ .term = term_copy, .positions = positions, .field = field_copy };
        built += 1;
    }

    return result;
}

/// Free a slice returned by `tokenize`. Frees each term, each positions slice,
/// each non-null field, and the outer slice.
pub fn freeTermPostings(allocator: std.mem.Allocator, postings: []fts.TermPosting) void {
    for (postings) |p| {
        allocator.free(p.term);
        allocator.free(p.positions);
        if (p.field) |f| allocator.free(f);
    }
    if (postings.len > 0) allocator.free(postings);
}

/// One token in raw-stream order, with its normalized term, raw-stream ordinal
/// (the SAME position numbering `tokenize` emits, assigned before stopword
/// removal), and the byte range of the raw token in the original text.
///
/// This is the host-side half of the fts-storage highlight contract
/// (fts-storage search.zig `TermIterator.Match.positions` doc): the engine
/// yields token-positions, and the embedder maps token-position -> byte range
/// by re-tokenizing the authorized document content with the SAME tokenizer
/// used at index time. Phrase/proximity query planning also uses the ordinal
/// sequence (stopword gaps preserved) so query-side alignment matches the
/// indexed positions exactly.
// CANARY: REQ=REQ-GQL-FTS-ADV-001; FEATURE="Advanced FTS"; ASPECT=OrderedTokenize; STATUS=TESTED; TEST=tests/e2e_fts_advanced.zig; OWNER=index; UPDATED=2026-06-10
pub const OrderedToken = struct {
    /// Normalized (NFC + case-fold) term. Owned; freed by freeOrderedTokens.
    term: []const u8,
    /// Raw-stream ordinal — identical numbering to `tokenize` positions.
    ordinal: u32,
    /// Byte range [start, end) of the RAW token in the input text.
    byte_start: usize,
    byte_end: usize,
};

/// Version-2 Unicode token stream for indexes with an on-disk V2 marker.
/// Byte offsets always refer to the original UTF-8 input.
pub fn tokenizeOrderedV2(allocator: std.mem.Allocator, text: []const u8) ![]OrderedToken {
    const view = try std.unicode.Utf8View.init(text);
    var iter = view.iterator();
    var out: std.ArrayListUnmanaged(OrderedToken) = .empty;
    errdefer {
        for (out.items) |t| allocator.free(t.term);
        out.deinit(allocator);
    }
    var start: ?usize = null;
    var ordinal: u32 = 0;
    while (true) {
        const offset = iter.i;
        const cp = iter.nextCodepoint();
        const word = if (cp) |c| blk: {
            const category = strings.categories.getCategory(c);
            break :blk c == '_' or category.isLetter() or category.isNumber() or
                (start != null and category.isMark());
        } else false;
        if (word) {
            if (start == null) start = offset;
        } else if (start) |begin| {
            const term = try normalizeTermV2(allocator, text[begin..offset]);
            if (term.len == 0 or isStopword(term)) {
                allocator.free(term);
            } else {
                errdefer allocator.free(term);
                try out.append(allocator, .{ .term = term, .ordinal = ordinal, .byte_start = begin, .byte_end = offset });
            }
            ordinal = std.math.add(u32, ordinal, 1) catch return error.TooManyTokens;
            start = null;
        }
        if (cp == null) break;
    }
    return out.toOwnedSlice(allocator);
}

/// Group by first appearance, using exact-size position lists. Growing a
/// slice by one for every repeated word retained quadratic scratch space
/// in an arena. The map borrows token text until the result is built.
pub fn tokenizeV2(allocator: std.mem.Allocator, text: []const u8, field: ?[]const u8) ![]TermPosting {
    const tokens = try tokenizeOrderedV2(allocator, text);
    defer freeOrderedTokens(allocator, tokens);
    if (tokens.len == 0) return &.{};

    const Bucket = struct {
        count: usize = 0,
        filled: usize = 0,
        positions: []u32 = &.{},
    };
    var groups = std.StringHashMap(Bucket).init(allocator);
    defer groups.deinit();
    for (tokens) |token| {
        const entry = try groups.getOrPut(token.term);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        entry.value_ptr.count += 1;
    }
    const result = try allocator.alloc(TermPosting, groups.count());
    var built: usize = 0;
    errdefer {
        for (result[0..built]) |posting| {
            allocator.free(posting.term);
            allocator.free(posting.positions);
            if (posting.field) |f| allocator.free(f);
        }
        allocator.free(result);
    }
    for (tokens) |token| {
        const bucket = groups.getPtr(token.term).?;
        if (bucket.filled == 0) {
            const term = try allocator.dupe(u8, token.term);
            errdefer allocator.free(term);
            const positions = try allocator.alloc(u32, bucket.count);
            errdefer allocator.free(positions);
            const tag = if (field) |f| try allocator.dupe(u8, f) else null;
            result[built] = .{ .term = term, .positions = positions, .field = tag };
            built += 1;
            bucket.positions = positions;
        }
        bucket.positions[bucket.filled] = token.ordinal;
        bucket.filled += 1;
    }
    return result;
}

/// Tokenize `text` into the ordered, non-stopword token stream with byte
/// offsets. Same boundary, stopword, and normalization rules as `tokenize`,
/// but per-occurrence (no grouping) and ordered by appearance. Caller owns the
/// result; free with `freeOrderedTokens`.
pub fn tokenizeOrdered(allocator: std.mem.Allocator, text: []const u8) ![]OrderedToken {
    var out: std.ArrayListUnmanaged(OrderedToken) = .empty;
    errdefer {
        for (out.items) |t| allocator.free(t.term);
        out.deinit(allocator);
    }

    var raw_ordinal: u32 = 0;
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and !(std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) : (i += 1) {}
        if (i >= text.len) break;

        const start = i;
        while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) : (i += 1) {}

        const raw = text[start..i];
        const position = raw_ordinal;
        raw_ordinal += 1;

        if (isStopword(raw)) continue;

        const nfc = try geode_unicode.nfcNormalize(allocator, raw);
        defer allocator.free(nfc);
        const folded = try geode_unicode.foldCase(allocator, nfc);
        errdefer allocator.free(folded);

        if (folded.len == 0) {
            allocator.free(folded);
            continue;
        }

        try out.append(allocator, .{
            .term = folded,
            .ordinal = position,
            .byte_start = start,
            .byte_end = i,
        });
    }

    return try out.toOwnedSlice(allocator);
}

/// Free a slice returned by `tokenizeOrdered`.
pub fn freeOrderedTokens(allocator: std.mem.Allocator, tokens: []OrderedToken) void {
    for (tokens) |t| allocator.free(t.term);
    if (tokens.len > 0) allocator.free(tokens);
}
