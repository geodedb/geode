// Audit 2026-12-22: the work for a document grows with its length, not with
// its length times the number of diagnostics or symbols. Each unknown label
// used to be placed by four scans from the start of the text, so one text of
// 2 MB with 50,000 of them held a session's thread for 49 s in ReleaseSafe,
// and four times as long with each doubling up to 16 MiB. These tests
// count the characters and entries looked at, not time.
//
// CANARY: REQ=REQ-AUDIT-LSP-ONE-PASS; FEATURE="LspDiagnostics"; ASPECT=LinearInTextSize; STATUS=TESTED; TEST=src/cli/lsp/one_pass_test.zig; OWNER=lsp; UPDATED=2026-12-23

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const document = @import("document.zig");
const features = @import("features.zig");
const protocol = @import("protocol.zig");
const schema_provider = @import("schema_provider.zig");
const server = @import("server.zig");
const transport = @import("transport.zig");

const uri = "file:///one-pass.gql";

fn freeDiagnostics(diags: []protocol.Diagnostic) void {
    for (diags) |d| testing.allocator.free(d.message);
    testing.allocator.free(diags);
}

/// `count` statements; `#` in `statement` is the statement's number.
fn repeated(statement: []const u8, count: usize) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(testing.allocator);
    for (0..count) |i| for (statement) |c| {
        if (c == '#') try text.print(testing.allocator, "{d}", .{i}) else try text.append(testing.allocator, c);
    };
    return text.toOwnedSlice(testing.allocator);
}

const Work = struct { steps: u64, diagnostics: usize, symbols: usize };

/// What the session does for a text: its diagnostics made and sent, and its
/// outline made and placed.
fn workFor(store: *geode.graph_store.GraphStore, statement: []const u8, count: usize) !Work {
    const a = testing.allocator;
    var srv = try server.Server.initWithTransport(a, transport.Transport.initNoop(a), null, false);
    defer srv.deinit();
    const sp = try a.create(schema_provider.SchemaProvider);
    sp.* = schema_provider.SchemaProvider.init(a, store, .{
        .user = "u",
        .tenant_id = null,
        .role = geode.user_management.Role.ReadOnly,
        .graph_name = "default",
    });
    srv.schema = sp; // the server's deinit frees it

    const text = try repeated(statement, count);
    defer a.free(text);
    document.scan_steps = 0;
    geode.recommendations.scan_steps = 0;
    try srv.documents.open(uri, text, 1);
    srv.markDocumentDirty(uri);
    srv.diagnostics_send_count_for_test = 0;
    try srv.flushPendingDiagnostics(srv.lastChangeNanos(uri).? + std.time.ns_per_s);
    try testing.expectEqual(1, srv.diagnostics_send_count_for_test);

    const doc = srv.documents.get(uri).?;
    const symbols = try features.provideDocumentSymbols(a, doc);
    defer a.free(symbols);
    for (symbols) |s| {
        _ = srv.outboundChar(uri, s.range.start.line, s.range.start.character);
        _ = srv.outboundChar(uri, s.range.end.line, s.range.end.character);
    }
    const steps = document.scan_steps + geode.recommendations.scan_steps;

    const diags = try features.provideDiagnostics(a, doc, sp, features.LspContext.stdio);
    defer freeDiagnostics(diags);
    return .{ .steps = steps, .diagnostics = diags.len, .symbols = symbols.len };
}

test "audit: the work for a text grows with its length only" {
    var store = try geode.graph_store.GraphStore.init(testing.allocator);
    defer store.deinit();
    var known = [_][]const u8{"Person"};
    _ = try store.createNodeWithGraph(&known, "default");

    const Case = struct { name: []const u8, statement: []const u8, diagnostics: usize = 1, symbols: usize = 0 };
    var failed: usize = 0;
    for ([_]Case{
        .{ .name = "unknown labels", .statement = "MATCH (n:Unknown#) RETURN n;\n" },
        .{ .name = "unknown labels in one line", .statement = "MATCH (n:Unknown#) RETURN n; " },
        .{ .name = "one line that is not ASCII", .statement = "MATCH (n:Unknown# {a: 'é€😀'}) RETURN n; " },
        .{ .name = "unknown edge types", .statement = "MATCH (a)-[r:UNKNOWN#]->(b) RETURN r;\n" },
        .{ .name = "undefined variables", .statement = "MATCH (n) RETURN missing#;\n" },
        .{ .name = "recommendations", .statement = "MATCH (n {password: 'x'}) RETURN n;\n" },
        .{ .name = "symbols", .statement = "MATCH (a#)-[r#]->(b#) RETURN a# AS x#;\n", .diagnostics = 0, .symbols = 3 },
        .{ .name = "a text that does not parse", .statement = "MATCH (n#:Unknown# RETURN;\n", .symbols = 1 },
    }) |case| {
        const count = 500; // the parser refuses more than 1024 statements
        const once = try workFor(&store, case.statement, count);
        const twice = try workFor(&store, case.statement, 2 * count);
        std.debug.print("{s}: {d} steps, {d} for twice the text\n", .{ case.name, once.steps, twice.steps });
        try testing.expect(once.steps > 0);
        try testing.expect(once.diagnostics >= case.diagnostics * count);
        try testing.expect(once.symbols >= case.symbols * count);
        if (twice.steps * 2 > once.steps * 5) failed += 1;
    }
    try testing.expectEqual(0, failed);
}

// CANARY: REQ=REQ-AUDIT-LSP-HINT-WORK; FEATURE="LspDiagnostics"; ASPECT=BoundedSpellingHints; STATUS=TESTED; TEST=src/cli/lsp/one_pass_test.zig; OWNER=lsp; UPDATED=2026-12-24
// The spelling hints compared labels pair by pair with a limit on the pairs,
// not on their length: 424 KB of labels of 100 characters took 59 s in Debug.
test "audit: the work for spelling hints is bounded, however long the labels are" {
    const a = testing.allocator;
    const count = 400;
    const bound = 80 << 20;
    var store = try geode.graph_store.GraphStore.init(a);
    defer store.deinit();
    for (0..count) |i| {
        var buf: [80]u8 = undefined;
        var known = [_][]const u8{try std.fmt.bufPrint(&buf, "{s}{d}", .{ "S" ** 56, i + 1000 })};
        _ = try store.createNodeWithGraph(&known, "default");
    }
    for ([_][]const u8{
        // Labels used once next to others of the same length used twice.
        "MATCH (a:" ++ "A" ** 100 ++ "#), (b:" ++ "B" ** 100 ++ "#), (c:" ++ "B" ** 100 ++ "#) RETURN a;\n",
        // Unknown labels next to a schema with labels of the same length.
        "MATCH (a:" ++ "U" ** 57 ++ "#) RETURN a;\n",
    }) |statement| {
        const work = try workFor(&store, statement, count);
        std.debug.print("{s}: {d} steps\n", .{ statement[0..20], work.steps });
        try testing.expect(work.diagnostics >= count);
        try testing.expect(work.steps < bound);
    }
}

test "audit: formatting neither multiplies a text nor loses a part of it" {
    const a = testing.allocator;
    var failed: usize = 0;
    for ([_]struct { text: []const u8, times: usize }{
        // n indents on the line inside n braces.
        .{ .text = "{\n", .times = 5000 },
        // The indentation of the last line of a string, before each property.
        .{ .text = "RETURN '\n" ++ " " ** 5000 ++ "' + {" ++ "a:1," ** 5000 ++ "b:1}", .times = 1 },
        .{ .text = "{", .times = 50_000 },
        .{ .text = "{}", .times = 50_000 },
        .{ .text = "MATCH (n {a: 1, b: (2 }) RETURN n;", .times = 3 },
        .{ .text = "MATCH (n {a: 1, b: 2], c: 3}) RETURN n;", .times = 3 },
        .{ .text = "MATCH (n {a: 1, b: {c: (2 }, d: 4}) RETURN n;", .times = 3 },
        .{ .text = "MATCH (n {a: 1, b: 2, c: {d: [1, 2], e: 'x,}'}}) RETURN n;", .times = 3 },
    }) |case| {
        const text = try a.alloc(u8, case.text.len * case.times);
        defer a.free(text);
        for (0..case.times) |i| @memcpy(text[i * case.text.len ..][0..case.text.len], case.text);
        const doc = try document.Document.init(a, uri, text, 1);
        defer doc.deinit();
        const formatted = try features.provideFormatting(a, doc) orelse continue;
        defer a.free(formatted);
        var kept: [2]usize = .{ 0, 0 };
        for ([_][]const u8{ text, formatted }, 0..) |t, k| for (t) |c| {
            if (!std.ascii.isWhitespace(c)) kept[k] += 1;
        };
        if (formatted.len <= 8 * text.len + (1 << 20) and kept[0] == kept[1]) continue;
        std.debug.print("{s} x {d}: {d} bytes became {d}, {d} characters {d}\n", .{ case.text[0..@min(50, case.text.len)], case.times, text.len, formatted.len, kept[0], kept[1] });
        failed += 1;
    }
    try testing.expectEqual(0, failed);
}

test "audit: positions and columns are those of a walk over the text" {
    const a = testing.allocator;
    for ([_][]const u8{
        "",
        "\n",
        "a\n\nbc\n",
        "RETURN 1",
        "x é€😀 y\n'é' ab\n€",
        "é" ** 300 ++ "\n" ++ "😀€a" ** 200 ++ "\nend",
    }) |text| {
        const doc = try document.Document.init(a, "test:///p.gql", text, 1);
        defer doc.deinit();
        var line: u32 = 0;
        var start: usize = 0;
        for (0..text.len + 1) |offset| {
            const pos = doc.positionAt(offset);
            try testing.expectEqual(line, pos.line);
            try testing.expectEqual(offset - start, pos.character);
            try testing.expectEqual(offset, doc.getOffset(pos.line, pos.character).?);
            const end = std.mem.indexOfScalarPos(u8, text, start, '\n') orelse text.len;
            const content = text[start..end];
            try testing.expectEqualStrings(content, doc.getLineContent(line).?);
            for ([_]document.PositionEncoding{ .utf8, .utf16, .utf32 }) |encoding| {
                try testing.expectEqual(document.byteColumnToCodeUnits(content, pos.character, encoding), doc.codeUnitColumn(line, pos.character, encoding).?);
                try testing.expectEqual(document.byteColumnToCodeUnits(content, 1 << 20, encoding), doc.codeUnitColumn(line, 1 << 20, encoding).?);
            }
            if (offset < text.len and text[offset] == '\n') {
                line += 1;
                start = offset + 1;
            }
        }
        try testing.expectEqual(null, doc.getLineContent(line + 1));
        try testing.expectEqual(null, doc.getOffset(line, @intCast(text.len - start + 1)));
    }
}

test "audit: the identifier index finds what a search from the start finds" {
    const a = testing.allocator;
    const text =
        \\/* skip me */ MATCH (n) -- not here
        \\WHERE n.Name = 'quoted \' name' AND "other" <> n.x // nor there
        \\RETURN nAme, _u1, é2, x /* open
        \\ last
    ;
    const doc = try document.Document.init(a, "test:///i.gql", text, 1);
    defer doc.deinit();
    var index = try document.IdentifierIndex.init(a, doc);
    defer index.deinit();
    for ([_][]const u8{ "n", "NAME", "skip", "here", "quoted", "other", "there", "_u1", "2", "x", "last", "u1", "", "a b", "RETURN" }) |name| {
        const want = doc.findIdentifierPosition(name);
        const got = try index.find(name);
        try testing.expectEqual(want == null, got == null);
        if (want) |w| {
            try testing.expectEqual(w.line, got.?.line);
            try testing.expectEqual(w.character, got.?.character);
        }
    }
}

const Request = enum { symbols, tokens, formatting, diagnostics, hover, completion, signature, definition, references };

fn ask(a: std.mem.Allocator, request: Request, doc: *const document.Document, sp: *schema_provider.SchemaProvider) !void {
    const caller = features.LspContext.stdio;
    const at = doc.positionAt(doc.text.len);
    const line: u32 = @intCast(at.line);
    const char: u32 = @intCast(at.character);
    switch (request) {
        .symbols => _ = try features.provideDocumentSymbols(a, doc),
        .tokens => _ = try features.provideSemanticTokensFull(a, doc),
        .formatting => _ = try features.provideFormatting(a, doc),
        .diagnostics => _ = try features.provideDiagnostics(a, doc, sp, caller),
        .hover => _ = try features.provideHover(a, doc, line, char, sp, caller),
        .completion => _ = try features.provideCompletion(a, doc, line, char, sp, caller),
        .signature => _ = try features.provideSignatureHelp(a, doc, line, char),
        .definition => _ = try features.provideDefinition(a, doc, line, char, caller),
        .references => _ = try features.provideReferences(a, doc, line, char, true),
    }
}

fn nowUs() i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds, std.time.ns_per_us));
}

// CANARY: REQ=REQ-AUDIT-LSP-ONE-PASS; FEATURE="LspRequests"; ASPECT=EveryRequestLinear; STATUS=TESTED; TEST=src/cli/lsp/one_pass_test.zig; OWNER=lsp; UPDATED=2026-12-24
test "audit: every request takes about twice as long for a text twice as long" {
    var store = try geode.graph_store.GraphStore.init(testing.allocator);
    defer store.deinit();
    var schema = schema_provider.SchemaProvider.init(testing.allocator, &store, .{
        .user = "u",
        .tenant_id = null,
        .role = geode.user_management.Role.ReadOnly,
        .graph_name = "default",
    });
    defer schema.deinit();
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();

    var wrong: usize = 0;
    for ([_][]const u8{
        "{",      "}",           "(",       ")",      "[",    "'",    "\"",     "`",      "\\",       "''\"",      "\n",          " ", "/*",
        "(a:b, ", "(a#:b#), ",   "a.b ",    "a#.b, ", "{a: ", "x'\n", "count(", "f(1, ",  "-- ",      "- ",
        "é",
        ":",      "MATCH (a#) ", "RETURN ", "// a\n", "->",   "a ",   "{a}, ",  "'a#', ", "\"a #\" ", "ORDER BY ", "LET a# = 1 ",
    }) |unit| for (std.enums.values(Request)) |request| {
        var last: i64 = 0;
        for ([_]usize{ 40_000, 80_000 }) |bytes| {
            _ = arena.reset(.retain_capacity);
            const text = try repeated(unit, bytes / unit.len);
            defer testing.allocator.free(text);
            const doc = try document.Document.init(testing.allocator, uri, text, 1);
            defer doc.deinit();
            // The fastest of up to four: another process may take the core.
            var best: i64 = std.math.maxInt(i64);
            for (0..4) |_| {
                const began = nowUs();
                try ask(arena.allocator(), request, doc, &schema);
                best = @min(best, nowUs() - began);
                if (last == 0 or best <= 3 * last or best < 50_000) break;
            }
            if (best > 5_000_000 or (last > 0 and best > 3 * last and best >= 50_000)) {
                std.debug.print("{t} \"{f}\": {d} bytes {d} us, half of it {d} us\n", .{ request, std.zig.fmtString(unit), text.len, best, last });
                wrong += 1;
            }
            last = best;
        }
    };
    try testing.expectEqual(0, wrong);
}
