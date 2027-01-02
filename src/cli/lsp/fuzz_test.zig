// Audit 2026-12-22: every function of the LSP and of the recommendations that
// turns a text into positions, or positions into a text, with generated and
// cut-off texts. A panic in one of them ends `geode serve`, whose process the
// LSP sessions share. The texts mix queries that parse, delimited names with
// blanks, strings and comments over several lines, CRLF, characters of two to
// four bytes and, through cuts, invalid UTF-8. The seed is fixed.
//
// CANARY: REQ=REQ-AUDIT-LSP-NO-PANIC; FEATURE="Embedded LSP"; ASPECT=PositionFunctionsFuzz; STATUS=TESTED; TEST=src/cli/lsp/fuzz_test.zig; OWNER=lsp; UPDATED=2026-12-24

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const document = @import("document.zig");
const features = @import("features.zig");
const protocol = @import("protocol.zig");
const schema_provider = @import("schema_provider.zig");
const completion_context = @import("completion_context.zig");

const Document = document.Document;
const Random = std.Random;

/// Set to find the text of a panic: the last one printed.
const print_texts = false;

const names = [_][]const u8{ "n", "m", "a", "password", "email", "embedding", "name", "x1", "_y", "\"created at\"", "\"a\nb\"", "\"é b\"", "\"e\"\"q\"", "\"\"", "`k z`", "count" };
const labels = [_][]const u8{ "P", "Person", "Persn", "KNOWS", "\"My Label\"", "Lé", "L" ** 70 };
const pieces = [_][]const u8{
    "MATCH ", "RETURN ", "WHERE ",     "ORDER BY ", "LET ", " AS ",    "CASE WHEN ", " END",     "INSERT ",       "count(", "(",        ")",        "[",      "]",     "{",
    "}",      ":",       ".",          ",",         ";",    "'",       "\"",         "`",        "\\",            "\\'",    "\n",       " ",        "\r\n",   "\t",    "$p",
    "--",     "//",      "/*",         "*/",        "/",    "-",       "->",         "<-",       "*",             "*1..3",
    "é",
    "€",
    "😀",
    "=",      "1.5e-3",  "'one\ntwo'", "'a\\\nb'",  "''",   "'it''s'", "0",          " IS NULL", " CONTAINS 'x'", "\x00",   "\u{2028}", "\u{feff}", "UNION ", "NEXT ", "$",
    "%",
};
const queries = [_][]const u8{
    "MATCH (@:#) RETURN @ ORDER BY @.@ LIMIT 5",
    "MATCH (@:#) WHERE @.@ = 'two\nlines' RETURN @.@ AS @",
    "MATCH (@:# {@: 1, @: 'é'}) RETURN count(@)",
    "MATCH (@:#)-[@:#*1..3]->(@) RETURN @\r\n",
    "MATCH (@)-[r:#]->(@) RETURN count(r) /* é\n */",
    "INSERT (@:# {@: \"x\ny\"}); ",
    "MATCH (@:#) WHERE @.@ IS NULL -- 'open\nRETURN @.@",
    "RETURN 'a\nb\nc' AS @, '😀' AS @\n",
};

fn pick(r: Random, from: []const []const u8) []const u8 {
    return from[r.uintLessThan(usize, from.len)];
}

/// A text of queries and loose pieces, then perhaps cut or damaged.
fn makeText(a: std.mem.Allocator, r: Random) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    for (0..1 + r.uintLessThan(usize, 4)) |_| {
        if (r.boolean()) {
            // One name for most places, so that queries refer to themselves.
            const usual = pick(r, &names);
            for (pick(r, &queries)) |c| switch (c) {
                '@' => try text.appendSlice(a, if (r.uintLessThan(u8, 3) > 0) usual else pick(r, &names)),
                '#' => try text.appendSlice(a, pick(r, &labels)),
                else => try text.append(a, c),
            };
            if (r.boolean()) try text.appendSlice(a, "; ");
        } else for (0..r.uintLessThan(usize, 12)) |_| {
            try text.appendSlice(a, pick(r, switch (r.uintLessThan(u8, 6)) {
                0 => &names,
                1 => &labels,
                else => &pieces,
            }));
        }
    }
    if (text.items.len > 0) switch (r.uintLessThan(u8, 5)) {
        0 => text.items.len = r.uintLessThan(usize, text.items.len),
        1 => _ = text.orderedRemove(r.uintLessThan(usize, text.items.len)),
        2 => text.items[r.uintLessThan(usize, text.items.len)] = r.int(u8),
        else => {},
    };
    return text.items;
}

/// `at` is a place in the text: on one of its lines and not past its end.
fn expectInside(doc: *const Document, at: protocol.Position) !void {
    const line = std.math.cast(u32, at.line) orelse return error.NoSuchLine;
    const content = doc.getLineContent(line) orelse return error.NoSuchLine;
    if (at.character < 0 or at.character > content.len) return error.PastTheLine;
}

fn expectRange(doc: *const Document, range: protocol.Range) !void {
    try expectInside(doc, range.start);
    try expectInside(doc, range.end);
    if (range.end.line < range.start.line or (range.end.line == range.start.line and range.end.character < range.start.character)) return error.EndBeforeStart;
}

/// The symbols, tokens, layout and diagnostics of a text.
fn checkWhole(a: std.mem.Allocator, doc: *const Document, schema: *schema_provider.SchemaProvider) !void {
    for (try features.provideDocumentSymbols(a, doc)) |s| {
        try expectRange(doc, s.range);
        try expectRange(doc, s.selectionRange);
    }
    const tokens = try features.provideSemanticTokensFull(a, doc);
    try testing.expectEqual(0, tokens.data.len % 5);
    var line: u32 = 0;
    var char: u32 = 0;
    var i: usize = 0;
    while (i < tokens.data.len) : (i += 5) {
        char = if (tokens.data[i] == 0) char + tokens.data[i + 1] else tokens.data[i + 1];
        line += tokens.data[i];
        try expectInside(doc, .{ .line = line, .character = char });
        try expectInside(doc, .{ .line = line, .character = char + tokens.data[i + 2] });
    }
    // Formatting moves and folds text; it neither adds nor loses any.
    if (try features.provideFormatting(a, doc)) |formatted| try testing.expectEqualStrings(try bare(a, doc.text), try bare(a, formatted));
    for (try features.provideDiagnostics(a, doc, schema, features.LspContext.stdio)) |d| try expectRange(doc, d.range);
}

/// `text` in lower case and without blanks.
fn bare(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| if (!std.ascii.isWhitespace(c)) try out.append(a, std.ascii.toLower(c));
    return out.items;
}

/// Everything that is asked for at one place, which need not be in the text.
fn checkAt(a: std.mem.Allocator, doc: *const Document, line: u32, char: u32, schema: *schema_provider.SchemaProvider) !void {
    const caller = features.LspContext.stdio;
    _ = try features.provideHover(a, doc, line, char, schema, caller);
    _ = try features.provideCompletion(a, doc, line, char, schema, caller);
    _ = try features.provideSignatureHelp(a, doc, line, char);
    if (try features.provideDefinition(a, doc, line, char, caller)) |at| try expectRange(doc, at.range);
    for (try features.provideReferences(a, doc, line, char, true)) |at| try expectRange(doc, at.range);
    _ = completion_context.analyze(doc.text, .{ .line = line, .character = char });
}

fn checkPositions(doc: *const Document, r: Random) !void {
    const lines: u32 = @intCast(std.mem.count(u8, doc.text, "\n") + 1);
    for (0..doc.text.len + 3) |offset| {
        const at = doc.positionAt(offset);
        try testing.expectEqual(@min(offset, doc.text.len), doc.getOffset(at.line, at.character).?);
        if (doc.getWordAt(offset)) |word| try testing.expect(word.len > 0);
    }
    for (0..8) |_| {
        const line = r.uintAtMost(u32, lines + 1);
        const col = if (r.boolean()) r.uintAtMost(u32, 80) else r.int(u32);
        for ([_]document.PositionEncoding{ .utf8, .utf16, .utf32 }) |encoding| {
            const content = doc.getLineContent(line) orelse {
                try testing.expect(line >= lines);
                try testing.expectEqual(null, doc.codeUnitColumn(line, col, encoding));
                continue;
            };
            try testing.expect(document.codeUnitsToByteColumn(content, col, encoding) <= content.len);
            try testing.expectEqual(document.byteColumnToCodeUnits(content, col, encoding), doc.codeUnitColumn(line, col, encoding).?);
        }
    }
}

/// A search for a name finds that name, or nothing.
fn checkSearches(a: std.mem.Allocator, doc: *const Document, r: Random) !void {
    var index = try document.IdentifierIndex.init(a, doc);
    for (0..12) |_| {
        const cut = r.uintAtMost(usize, doc.text.len);
        const token = switch (r.uintLessThan(u8, 4)) {
            0 => pick(r, &names),
            1 => pick(r, &pieces),
            // A part of the text itself, most often of its end.
            2 => doc.text[cut..@min(doc.text.len, cut + r.uintAtMost(usize, 12))],
            else => "created at",
        };
        const want = doc.findIdentifierPosition(token);
        const got = try index.find(token);
        try testing.expectEqual(want == null, got == null);
        if (want) |w| {
            try testing.expectEqual(w.line, got.?.line);
            try testing.expectEqual(w.character, got.?.character);
            const start = doc.getOffset(w.line, w.character) orelse return error.PastTheLine;
            try testing.expect(std.ascii.startsWithIgnoreCase(doc.text[start..], token));
        }
        for (0..3) |nth| {
            const span = geode.recommendations.locate(doc.text, token, nth) orelse break;
            const start = doc.getOffset(span.line, span.column) orelse return error.PastTheLine;
            if (token.len > 0) try testing.expect(std.ascii.startsWithIgnoreCase(doc.text[start..], token));
        }
    }
}

test "audit: generated and cut-off texts give positions inside the text" {
    var store = try geode.graph_store.GraphStore.init(testing.allocator);
    defer store.deinit();
    var known = [_][]const u8{"Person"};
    _ = try store.createNodeWithGraph(&known, "default");
    var schema = schema_provider.SchemaProvider.init(testing.allocator, &store, .{
        .user = "u",
        .tenant_id = null,
        .role = geode.user_management.Role.ReadOnly,
        .graph_name = "default",
    });
    defer schema.deinit();

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var prng = Random.DefaultPrng.init(0x20261222);
    const r = prng.random();
    var parsed: usize = 0;
    for (0..4000) |round| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const text = try makeText(a, r);
        errdefer std.debug.print("round {d}: \"{f}\"\n", .{ round, std.zig.fmtString(text) });
        if (print_texts) std.debug.print("{d}: \"{f}\"\n", .{ round, std.zig.fmtString(text) });
        const doc = try Document.init(a, "file:///fuzz.gql", text, 1);
        try checkPositions(doc, r);
        try checkSearches(a, doc, r);
        try checkWhole(a, doc, &schema);
        for (0..4) |_| {
            const at = doc.positionAt(r.uintAtMost(usize, text.len));
            try checkAt(a, doc, at.line, at.character, &schema);
        }
        try checkAt(a, doc, r.uintAtMost(u32, 4), r.uintAtMost(u32, 90), &schema);
        try checkAt(a, doc, r.int(u32), r.int(u32), &schema);
        if ((try geode.parseGqlOutcome(text, a, .{})) == .Ok) parsed += 1;
    }
    std.debug.print("{d} of 4000 texts parse\n", .{parsed});
    try testing.expect(parsed > 400); // the recommendations need these
}
