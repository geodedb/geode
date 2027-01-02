// Document-symbols (outline) provider for the GQL/Geode LSP.
// Split out of features.zig (#806, QUALITY_GAP_ANALYSIS) — features.zig
// remains the public facade re-exporting `provideDocumentSymbols`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const protocol = @import("../protocol.zig");
const Document = @import("../document.zig").Document;
const countSteps = @import("../document.zig").countSteps;
const geode = @import("geode");
const ast_cache = @import("../ast_cache.zig");

// ============================================================================
// Document Symbols Provider
// CANARY: REQ=REQ-LSP-SYMBOLS-001; FEATURE="DocumentSymbols"; ASPECT=OutlineView; STATUS=IMPL; OWNER=lsp; UPDATED=2026-01-27
// ============================================================================

/// Provide document symbols for outline view
pub fn provideDocumentSymbols(allocator: Allocator, doc: *const Document) ![]protocol.DocumentSymbol {
    // Empty until the text has parsed: the fallback makes a list of its own.
    var symbols: std.ArrayList(protocol.DocumentSymbol) = .empty;
    errdefer symbols.deinit(allocator);

    // Try to parse the document.
    // LSP-F-02/#770: routed through the per-document AST cache; dp owns
    // (or borrows) the outcome — see ast_cache.DocParse.
    var dp = ast_cache.parseDocument(allocator, doc, .{}) catch {
        // Fall back to text-based symbol extraction on parse errors
        return try extractSymbolsFromText(allocator, doc);
    };
    defer dp.deinit();

    switch (dp.outcome().*) {
        .Ok => |result| {
            // Extract symbols from the AST
            var places = try SymbolIndex.init(allocator, doc.text);
            defer places.deinit();
            for (result.program.statements) |stmt| {
                try extractSymbolsFromStatement(allocator, &symbols, &places, stmt);
            }
        },
        .Err => {
            // Fall back to text-based extraction
            return try extractSymbolsFromText(allocator, doc);
        },
    }

    return symbols.toOwnedSlice(allocator);
}

fn extractSymbolsFromStatement(allocator: Allocator, symbols: *std.ArrayList(protocol.DocumentSymbol), places: *const SymbolIndex, stmt: anytype) !void {
    switch (stmt) {
        .Query => |query| {
            try extractSymbolsFromQuery(allocator, symbols, places, query);
        },
        .Union => |union_q| {
            try extractSymbolsFromQuery(allocator, symbols, places, union_q.first);
            for (union_q.tails) |part| {
                try extractSymbolsFromQuery(allocator, symbols, places, part.query);
            }
        },
        else => {},
    }
}

fn extractSymbolsFromQuery(allocator: Allocator, symbols: *std.ArrayList(protocol.DocumentSymbol), places: *const SymbolIndex, query: anytype) !void {
    // Extract from LET bindings
    for (query.let_bindings) |binding| {
        if (places.find(binding.variable, .let_binding)) |pos| {
            try symbols.append(allocator, .{
                .name = binding.variable,
                .detail = "LET binding",
                .kind = .Variable,
                .range = pos.range,
                .selectionRange = pos.selectionRange,
            });
        }
    }

    for (query.inline_let_bindings) |binding| {
        if (places.find(binding.variable, .let_binding)) |pos| {
            try symbols.append(allocator, .{
                .name = binding.variable,
                .detail = "LET binding",
                .kind = .Variable,
                .range = pos.range,
                .selectionRange = pos.selectionRange,
            });
        }
    }

    // Extract from MATCH patterns
    for (query.match.chains) |chain| {
        // Path variable
        if (chain.name) |name| {
            if (places.find(name, .path_pattern)) |pos| {
                try symbols.append(allocator, .{
                    .name = name,
                    .detail = "Path variable",
                    .kind = .Variable,
                    .range = pos.range,
                    .selectionRange = pos.selectionRange,
                });
            }
        }

        // Head node
        if (chain.head) |head| {
            if (head.name) |name| {
                const label_detail = if (head.labels.len > 0)
                    head.labels[0]
                else
                    "Node";
                if (places.find(name, .node_pattern)) |pos| {
                    try symbols.append(allocator, .{
                        .name = name,
                        .detail = label_detail,
                        .kind = .Variable,
                        .range = pos.range,
                        .selectionRange = pos.selectionRange,
                    });
                }
            }
        }

        // Hops (relationships and nodes)
        for (chain.hops) |hop| {
            // Left node
            if (hop.left.name) |name| {
                const label_detail = if (hop.left.labels.len > 0)
                    hop.left.labels[0]
                else
                    "Node";
                if (places.find(name, .node_pattern)) |pos| {
                    try symbols.append(allocator, .{
                        .name = name,
                        .detail = label_detail,
                        .kind = .Variable,
                        .range = pos.range,
                        .selectionRange = pos.selectionRange,
                    });
                }
            }

            // Relationship
            if (hop.rel.name) |name| {
                const type_detail = if (hop.rel.types.len > 0)
                    hop.rel.types[0]
                else
                    "Relationship";
                if (places.find(name, .rel_pattern)) |pos| {
                    try symbols.append(allocator, .{
                        .name = name,
                        .detail = type_detail,
                        .kind = .Property,
                        .range = pos.range,
                        .selectionRange = pos.selectionRange,
                    });
                }
            }

            // Right node
            if (hop.right.name) |name| {
                const label_detail = if (hop.right.labels.len > 0)
                    hop.right.labels[0]
                else
                    "Node";
                if (places.find(name, .node_pattern)) |pos| {
                    try symbols.append(allocator, .{
                        .name = name,
                        .detail = label_detail,
                        .kind = .Variable,
                        .range = pos.range,
                        .selectionRange = pos.selectionRange,
                    });
                }
            }
        }
    }

    // Extract from WITH clause aliases
    if (query.with_clause) |with| {
        for (with.items) |item| {
            if (item.alias) |alias| {
                if (places.find(alias, .with_alias)) |pos| {
                    try symbols.append(allocator, .{
                        .name = alias,
                        .detail = "WITH alias",
                        .kind = .Variable,
                        .range = pos.range,
                        .selectionRange = pos.selectionRange,
                    });
                }
            }
        }
    }

    // Extract from RETURN aliases
    for (query.ret.items) |item| {
        if (item.alias) |alias| {
            if (places.find(alias, .return_alias)) |pos| {
                try symbols.append(allocator, .{
                    .name = alias,
                    .detail = "RETURN alias",
                    .kind = .Variable,
                    .range = pos.range,
                    .selectionRange = pos.selectionRange,
                });
            }
        }
    }

    // Recurse into next query
    if (query.next_query) |next| {
        try extractSymbolsFromQuery(allocator, symbols, places, next.*);
    }
}

const SymbolSearchType = enum {
    node_pattern,
    rel_pattern,
    path_pattern,
    with_alias,
    return_alias,
    let_binding,
};

const SymbolPositionResult = struct {
    range: protocol.Range,
    selectionRange: protocol.Range,
};

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

fn skipBlanks(text: []const u8, from: usize) usize {
    var i = from;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
    return i;
}

/// Where each name stands first in each role, found in one pass: a search for
/// every symbol costs the text's length each time.
const SymbolIndex = struct {
    map: std.HashMapUnmanaged(Key, SymbolPositionResult, KeyContext, std.hash_map.default_max_load_percentage) = .empty,
    allocator: Allocator,

    const Key = struct { role: SymbolSearchType, name: []const u8 };
    const KeyContext = struct {
        pub fn hash(_: KeyContext, key: Key) u64 {
            return std.hash.Wyhash.hash(@intFromEnum(key.role), key.name);
        }
        pub fn eql(_: KeyContext, a: Key, b: Key) bool {
            return a.role == b.role and std.mem.eql(u8, a.name, b.name);
        }
    };

    fn init(allocator: Allocator, text: []const u8) !SymbolIndex {
        var self: SymbolIndex = .{ .allocator = allocator };
        errdefer self.deinit();
        var line: u32 = 0;
        var line_start: usize = 0;
        var i: usize = 0;
        while (i < text.len) {
            const c = text[i];
            if (c == '\n') {
                line += 1;
                i += 1;
                line_start = i;
            } else if (c == '\'' or c == '"') {
                i += 1;
                while (i < text.len and !(text[i] == c and text[i - 1] != '\\')) : (i += 1) {
                    if (text[i] == '\n') {
                        line += 1;
                        line_start = i + 1;
                    }
                }
                i += 1;
            } else if (c == '(' or c == '[') {
                const start = skipBlanks(text, i + 1);
                const end = nameEnd(text, start);
                const after: u8 = if (end < text.len) text[end] else 0;
                if (end > start and std.mem.indexOfScalar(u8, if (c == '(') "): \t{" else "]: \t{*", after) != null) {
                    try self.put(if (c == '(') .node_pattern else .rel_pattern, text, start, end, line, line_start);
                }
                i += 1;
            } else if (isNameChar(c)) {
                const end = nameEnd(text, i);
                const word = text[i..end];
                const equals = skipBlanks(text, end);
                if (equals < text.len and text[equals] == '=') {
                    const open = skipBlanks(text, equals + 1);
                    if (open < text.len and text[open] == '(') try self.put(.path_pattern, text, i, end, line, line_start);
                }
                const is_as = std.ascii.eqlIgnoreCase(word, "AS");
                if (is_as or std.ascii.eqlIgnoreCase(word, "LET")) {
                    var start = skipBlanks(text, end);
                    if (!is_as and start < text.len and text[start] == '$') start += 1;
                    const name_end = nameEnd(text, start);
                    if (name_end > start) for (if (is_as) &[_]SymbolSearchType{ .with_alias, .return_alias } else &[_]SymbolSearchType{.let_binding}) |role| {
                        try self.put(role, text, start, name_end, line, line_start);
                    };
                }
                i = end;
            } else i += 1;
        }
        countSteps(text.len);
        return self;
    }

    fn nameEnd(text: []const u8, start: usize) usize {
        var i = start;
        while (i < text.len and isNameChar(text[i])) i += 1;
        return i;
    }

    fn put(self: *SymbolIndex, role: SymbolSearchType, text: []const u8, start: usize, end: usize, line: u32, line_start: usize) !void {
        const entry = try self.map.getOrPut(self.allocator, .{ .role = role, .name = text[start..end] });
        if (entry.found_existing) return;
        const range: protocol.Range = .{
            .start = .{ .line = line, .character = @intCast(start - line_start) },
            .end = .{ .line = line, .character = @intCast(end - line_start) },
        };
        entry.value_ptr.* = .{ .range = range, .selectionRange = range };
    }

    fn find(self: *const SymbolIndex, name: []const u8, role: SymbolSearchType) ?SymbolPositionResult {
        return self.map.get(.{ .role = role, .name = name });
    }

    fn deinit(self: *SymbolIndex) void {
        self.map.deinit(self.allocator);
    }
};

/// Fallback text-based symbol extraction when parsing fails
fn extractSymbolsFromText(allocator: Allocator, doc: *const Document) ![]protocol.DocumentSymbol {
    var symbols = std.ArrayList(protocol.DocumentSymbol).initCapacity(allocator, 16) catch return error.OutOfMemory;
    errdefer symbols.deinit(allocator);

    var line: u32 = 0;
    var line_start: usize = 0;
    var i: usize = 0;
    var in_string = false;
    var string_char: u8 = 0;

    while (i < doc.text.len) {
        if (doc.text[i] == '\n') {
            line += 1;
            line_start = i + 1;
            i += 1;
            continue;
        }

        // Skip strings
        if (!in_string and (doc.text[i] == '\'' or doc.text[i] == '"')) {
            in_string = true;
            string_char = doc.text[i];
            i += 1;
            continue;
        }
        if (in_string) {
            if (doc.text[i] == string_char and (i == 0 or doc.text[i - 1] != '\\')) {
                in_string = false;
            }
            i += 1;
            continue;
        }

        // Look for (varname pattern
        if (doc.text[i] == '(' and i + 1 < doc.text.len) {
            var j = i + 1;
            while (j < doc.text.len and (doc.text[j] == ' ' or doc.text[j] == '\t')) j += 1;
            if (j < doc.text.len and (std.ascii.isAlphabetic(doc.text[j]) or doc.text[j] == '_')) {
                const name_start = j;
                while (j < doc.text.len and (std.ascii.isAlphanumeric(doc.text[j]) or doc.text[j] == '_')) j += 1;
                const name = doc.text[name_start..j];
                if (name.len > 0 and j < doc.text.len and (doc.text[j] == ')' or doc.text[j] == ':' or doc.text[j] == ' ' or doc.text[j] == '{')) {
                    const char_start: u32 = @intCast(name_start - line_start);
                    const char_end: u32 = char_start + @as(u32, @intCast(name.len));
                    try symbols.append(allocator, .{
                        .name = name,
                        .detail = "Node",
                        .kind = .Variable,
                        .range = .{
                            .start = .{ .line = line, .character = char_start },
                            .end = .{ .line = line, .character = char_end },
                        },
                        .selectionRange = .{
                            .start = .{ .line = line, .character = char_start },
                            .end = .{ .line = line, .character = char_end },
                        },
                    });
                }
            }
        }

        // Look for [varname pattern
        if (doc.text[i] == '[' and i + 1 < doc.text.len) {
            var j = i + 1;
            while (j < doc.text.len and (doc.text[j] == ' ' or doc.text[j] == '\t')) j += 1;
            if (j < doc.text.len and (std.ascii.isAlphabetic(doc.text[j]) or doc.text[j] == '_')) {
                const name_start = j;
                while (j < doc.text.len and (std.ascii.isAlphanumeric(doc.text[j]) or doc.text[j] == '_')) j += 1;
                const name = doc.text[name_start..j];
                if (name.len > 0 and j < doc.text.len and (doc.text[j] == ']' or doc.text[j] == ':' or doc.text[j] == ' ' or doc.text[j] == '{' or doc.text[j] == '*')) {
                    const char_start: u32 = @intCast(name_start - line_start);
                    const char_end: u32 = char_start + @as(u32, @intCast(name.len));
                    try symbols.append(allocator, .{
                        .name = name,
                        .detail = "Relationship",
                        .kind = .Property,
                        .range = .{
                            .start = .{ .line = line, .character = char_start },
                            .end = .{ .line = line, .character = char_end },
                        },
                        .selectionRange = .{
                            .start = .{ .line = line, .character = char_start },
                            .end = .{ .line = line, .character = char_end },
                        },
                    });
                }
            }
        }

        i += 1;
    }

    return symbols.toOwnedSlice(allocator);
}
// ============================================================================
// Unit Tests for Document Symbols
// ============================================================================

test "provideDocumentSymbols - extracts node variables" {
    const allocator = std.testing.allocator;
    const doc = try Document.init(allocator, "file:///test.gql", "MATCH (n:Person) RETURN n", 1);
    defer doc.deinit();

    const symbols = try provideDocumentSymbols(allocator, doc);
    defer allocator.free(symbols);

    try std.testing.expect(symbols.len >= 1);
    try std.testing.expectEqualStrings("n", symbols[0].name);
    try std.testing.expect(symbols[0].kind == .Variable);
}

test "provideDocumentSymbols - extracts relationship variables" {
    const allocator = std.testing.allocator;
    const doc = try Document.init(allocator, "file:///test.gql", "MATCH (a)-[r:KNOWS]->(b) RETURN r", 1);
    defer doc.deinit();

    const symbols = try provideDocumentSymbols(allocator, doc);
    defer allocator.free(symbols);

    // Should have at least a, r, b
    try std.testing.expect(symbols.len >= 2);
}

test "provideDocumentSymbols - multiple node patterns" {
    const allocator = std.testing.allocator;
    // Valid GQL with multiple nodes
    const doc = try Document.init(allocator, "file:///test.gql", "MATCH (a:Person)-[r]->(b:Company) RETURN a, b", 1);
    defer doc.deinit();

    const symbols = try provideDocumentSymbols(allocator, doc);
    defer allocator.free(symbols);

    // Should extract multiple symbols
    try std.testing.expect(symbols.len >= 2);
}
