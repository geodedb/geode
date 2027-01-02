// Formatting provider for the GQL/Geode LSP.
// Split out of features.zig (#806, QUALITY_GAP_ANALYSIS) — features.zig
// remains the public facade re-exporting `FormattingOptions`,
// `provideFormatting`, and `provideFormattingWithOptions`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Document = @import("../document.zig").Document;
const common = @import("common.zig");
const GQL_KEYWORDS = common.GQL_KEYWORDS;
const GQL_FUNCTIONS = common.GQL_FUNCTIONS;

/// Formatting options for the GQL formatter
pub const FormattingOptions = struct {
    /// Number of spaces for indentation (default: 4)
    indent_size: u32 = 4,
    /// Whether to fold property maps onto multiple lines (default: true)
    fold_property_maps: bool = true,
    /// Maximum line length before folding (default: 80)
    max_line_length: u32 = 80,
    /// Minimum number of properties to trigger folding (default: 2)
    min_properties_to_fold: u32 = 2,
};

/// Format a GQL document with proper keyword casing, indentation, and spacing.
/// If options is null, uses default options (which enables property map folding).
pub fn provideFormatting(allocator: Allocator, doc: *const Document) !?[]const u8 {
    return provideFormattingWithOptions(allocator, doc, .{});
}

/// Format a GQL document with custom formatting options.
pub fn provideFormattingWithOptions(allocator: Allocator, doc: *const Document, options: FormattingOptions) !?[]const u8 {
    const text = doc.text;
    if (text.len == 0) return null;

    // First pass: basic formatting (keyword casing, newlines before clauses, statement separation)
    const basic_formatted = try formatBasic(allocator, text) orelse return null;
    defer allocator.free(basic_formatted);

    // Second pass: fold property maps if enabled
    const folded = if (options.fold_property_maps)
        try foldPropertyMaps(allocator, basic_formatted, options) orelse return null
    else
        try allocator.dupe(u8, basic_formatted);
    defer allocator.free(folded);

    // Third pass: apply proper indentation (CASE/WHEN, multi-line RETURN, subqueries)
    return try applyIndentation(allocator, folded, options.indent_size);
}

// CANARY: REQ=REQ-AUDIT-LSP-FORMAT-BOUND; FEATURE="LspFormatting"; ASPECT=BoundedOutput; STATUS=TESTED; TEST=src/cli/lsp/one_pass_test.zig; OWNER=lsp; UPDATED=2026-12-24
/// The longest result for a text. Each line inside n braces gets n indents, so
/// 40 KB of nothing but `{` lines gave 800 MB; a text whose result would be
/// longer than this is left as it is.
fn maxFormatted(text_len: usize) usize {
    return 8 * text_len + 1024 * 1024;
}

/// Fold property maps onto multiple lines for better readability. Null when
/// the result would be longer than `maxFormatted`.
fn foldPropertyMaps(allocator: Allocator, text: []const u8, options: FormattingOptions) !?[]const u8 {
    var maps = try propertyMaps(allocator, text);
    defer maps.deinit(allocator);
    var result = try std.ArrayList(u8).initCapacity(allocator, text.len * 2);
    errdefer result.deinit(allocator);

    var i: usize = 0;
    var current_indent: usize = 0;
    var in_string = false;
    var string_char: u8 = 0;

    while (i < text.len) {
        const c = text[i];

        // Track indentation at start of lines
        if (i == 0 or (i > 0 and text[i - 1] == '\n')) {
            current_indent = 0;
            var j = i;
            while (j < text.len and text[j] == ' ') : (j += 1) {
                current_indent += 1;
            }
        }

        // Handle string literals
        if (!in_string and (c == '\'' or c == '"')) {
            in_string = true;
            string_char = c;
            try result.append(allocator, c);
            i += 1;
            continue;
        }

        if (in_string) {
            try result.append(allocator, c);
            if (c == string_char and (i == 0 or text[i - 1] != '\\')) {
                in_string = false;
            }
            i += 1;
            continue;
        }

        // Handle property maps
        if (c == '{') {
            if (maps.get(i)) |map| {
                const end = map.end;
                const property_map = text[i .. end + 1];
                const property_count = map.properties;

                // Check if we should fold this property map
                const should_fold = property_count > 0 and (property_count >= options.min_properties_to_fold or
                    (result.items.len > 0 and getLineLength(result.items) + property_map.len > options.max_line_length));

                if (should_fold) {
                    // Fold the property map
                    const longest = property_map.len + (property_count + 1) * (current_indent + options.indent_size + 2);
                    if (result.items.len + longest > maxFormatted(text.len)) {
                        result.deinit(allocator);
                        return null;
                    }
                    try foldPropertyMap(allocator, &result, property_map, current_indent, options);
                    i = end + 1;
                    continue;
                }
            }
        }

        try result.append(allocator, c);
        i += 1;
    }

    return try result.toOwnedSlice(allocator);
}

const PropertyMap = struct {
    /// Where the closing brace is.
    end: usize,
    properties: usize,
};

/// The pairs of braces outside strings, by where they open, with the number of
/// properties in each. One pass: a search from each brace to its partner cost
/// the square of the depth.
fn propertyMaps(allocator: Allocator, text: []const u8) !std.AutoHashMapUnmanaged(usize, PropertyMap) {
    const Open = struct { start: usize, commas: usize = 0, has_content: bool = false, brackets: usize = 0, unpaired: bool = false };
    var maps: std.AutoHashMapUnmanaged(usize, PropertyMap) = .empty;
    errdefer maps.deinit(allocator);
    var open: std.ArrayList(Open) = .empty;
    defer open.deinit(allocator);
    var string_char: ?u8 = null;

    for (text, 0..) |c, i| {
        if (string_char) |quote| {
            if (c == quote and text[i - 1] != '\\') string_char = null;
            continue;
        }
        if (c == '{') {
            try open.append(allocator, .{ .start = i });
            continue;
        }
        if (c == '\'' or c == '"') string_char = c;
        if (open.items.len == 0) continue;
        const map = &open.items[open.items.len - 1];
        switch (c) {
            '\'', '"' => map.has_content = true,
            '[', '(' => map.brackets += 1,
            ']', ')' => if (map.brackets == 0) {
                map.unpaired = true;
            } else {
                map.brackets -= 1;
            },
            ',' => if (map.brackets == 0) {
                map.commas += 1;
            },
            ':' => if (map.brackets == 0) {
                map.has_content = true;
            },
            '}' => {
                const done = open.pop().?;
                // Folding one with an unpaired bracket lost what follows it.
                if (done.unpaired or done.brackets > 0) {
                    if (open.items.len > 0) open.items[open.items.len - 1].unpaired = true;
                    continue;
                }
                const properties = if (done.commas > 0) done.commas + 1 else @intFromBool(done.has_content);
                try maps.put(allocator, done.start, .{ .end = i, .properties = properties });
            },
            else => {},
        }
    }
    return maps;
}

/// Get the length of the current line (from the last newline to end).
fn getLineLength(items: []const u8) usize {
    var len: usize = 0;
    var i = items.len;
    while (i > 0) {
        i -= 1;
        if (items[i] == '\n') break;
        len += 1;
    }
    return len;
}

/// Fold a property map onto multiple lines.
fn foldPropertyMap(allocator: Allocator, result: *std.ArrayList(u8), property_map: []const u8, base_indent: usize, options: FormattingOptions) !void {
    const indent_str = "    "; // 4 spaces per level
    const prop_indent = options.indent_size;

    // Opening brace
    try result.append(allocator, '{');
    try result.append(allocator, '\n');

    // Add base indent + one level for properties
    for (0..base_indent) |_| {
        try result.append(allocator, ' ');
    }
    for (0..prop_indent) |_| {
        try result.append(allocator, ' ');
    }
    _ = indent_str;

    // Parse and add each property on its own line
    var in_string = false;
    var string_char: u8 = 0;
    var depth: usize = 0;
    var i: usize = 1; // Skip opening brace
    var prop_start: usize = 1;

    while (i < property_map.len) {
        const c = property_map[i];

        if (!in_string and (c == '\'' or c == '"')) {
            in_string = true;
            string_char = c;
        } else if (in_string and c == string_char and (i == 0 or property_map[i - 1] != '\\')) {
            in_string = false;
        } else if (!in_string) {
            if (c == '{' or c == '[' or c == '(') depth += 1;
            if (c == '}' or c == ']' or c == ')') {
                if (depth > 0) {
                    depth -= 1;
                } else {
                    // End of property map - add last property
                    const prop = std.mem.trim(u8, property_map[prop_start..i], " \t\n\r");
                    if (prop.len > 0) {
                        try result.appendSlice(allocator, prop);
                        try result.append(allocator, '\n');
                    }
                    // Add closing brace with base indent
                    for (0..base_indent) |_| {
                        try result.append(allocator, ' ');
                    }
                    try result.append(allocator, '}');
                    return;
                }
            }
            if (c == ',' and depth == 0) {
                // Property separator - add this property
                const prop = std.mem.trim(u8, property_map[prop_start..i], " \t\n\r");
                if (prop.len > 0) {
                    try result.appendSlice(allocator, prop);
                    try result.append(allocator, ',');
                    try result.append(allocator, '\n');
                    // Add indent for next property
                    for (0..base_indent) |_| {
                        try result.append(allocator, ' ');
                    }
                    for (0..prop_indent) |_| {
                        try result.append(allocator, ' ');
                    }
                }
                prop_start = i + 1;
            }
        }
        i += 1;
    }
}

/// Apply proper indentation to formatted GQL code.
/// Handles CASE/WHEN/ELSE/END, multi-line RETURN items, and subqueries. Null
/// when the result would be longer than `maxFormatted`.
fn applyIndentation(allocator: Allocator, text: []const u8, indent_size: u32) !?[]const u8 {
    var result = try std.ArrayList(u8).initCapacity(allocator, text.len * 2);
    errdefer result.deinit(allocator);

    const indent_str = "    "; // 4 spaces per level
    _ = indent_size; // Use fixed 4 spaces for now

    const base_indent: usize = 0;
    var case_depth: usize = 0;
    var brace_depth: usize = 0;
    var paren_depth: usize = 0;
    var in_return_list = false;
    var in_string = false;
    var string_char: u8 = 0;

    // Process line by line
    var line_start: usize = 0;
    var pos: usize = 0;

    while (pos <= text.len) {
        // Find end of current line
        const is_end = pos == text.len;
        const is_newline = !is_end and text[pos] == '\n';

        if (is_newline or is_end) {
            const line = text[line_start..pos];
            const trimmed = std.mem.trim(u8, line, " \t");

            // Skip empty lines
            if (trimmed.len == 0) {
                try result.append(allocator, '\n');
                line_start = pos + 1;
                pos += 1;
                continue;
            }

            // Check for keywords that affect indentation
            var upper_buf: [64]u8 = undefined;
            const check_len = @min(trimmed.len, 10);
            var first_word_end: usize = 0;
            for (trimmed[0..check_len], 0..) |c, idx| {
                if (!std.ascii.isAlphabetic(c) and c != '_') {
                    first_word_end = idx;
                    break;
                }
                upper_buf[idx] = std.ascii.toUpper(c);
                first_word_end = idx + 1;
            }
            const first_word = upper_buf[0..first_word_end];

            // Adjust indent before writing the line
            var this_line_indent = base_indent;

            // WHEN/ELSE get extra indent inside CASE
            if (case_depth > 0 and (std.mem.eql(u8, first_word, "WHEN") or std.mem.eql(u8, first_word, "ELSE"))) {
                this_line_indent = base_indent + 1;
            }

            // Continuation lines (lines starting with comma-separated items after RETURN)
            if (in_return_list and !isClauseKeyword(first_word) and trimmed.len > 0 and trimmed[0] != '-') {
                this_line_indent = base_indent + 1;
            }

            // Lines inside braces (subqueries)
            if (brace_depth > 0 and trimmed[0] != '}') {
                this_line_indent = base_indent + brace_depth;
            }

            if (result.items.len + this_line_indent * indent_str.len + trimmed.len + 1 > maxFormatted(text.len)) {
                result.deinit(allocator);
                return null;
            }

            // Write indentation
            for (0..this_line_indent) |_| {
                try result.appendSlice(allocator, indent_str);
            }

            // Write the line content
            try result.appendSlice(allocator, trimmed);
            try result.append(allocator, '\n');

            // Update state for next line
            var i: usize = 0;
            in_string = false;
            while (i < trimmed.len) {
                const c = trimmed[i];

                // Handle strings
                if (!in_string and (c == '\'' or c == '"')) {
                    in_string = true;
                    string_char = c;
                    i += 1;
                    continue;
                }
                if (in_string) {
                    if (c == string_char and (i == 0 or trimmed[i - 1] != '\\')) {
                        in_string = false;
                    }
                    i += 1;
                    continue;
                }

                // Track braces and parens
                if (c == '{') brace_depth += 1;
                if (c == '}' and brace_depth > 0) brace_depth -= 1;
                if (c == '(') paren_depth += 1;
                if (c == ')' and paren_depth > 0) paren_depth -= 1;

                // Check for CASE keyword
                if (i + 4 <= trimmed.len and std.ascii.eqlIgnoreCase(trimmed[i .. i + 4], "CASE")) {
                    if (i + 4 >= trimmed.len or !std.ascii.isAlphanumeric(trimmed[i + 4])) {
                        case_depth += 1;
                    }
                }

                // Check for END keyword
                if (i + 3 <= trimmed.len and std.ascii.eqlIgnoreCase(trimmed[i .. i + 3], "END")) {
                    if ((i == 0 or !std.ascii.isAlphanumeric(trimmed[i - 1])) and
                        (i + 3 >= trimmed.len or !std.ascii.isAlphanumeric(trimmed[i + 3])))
                    {
                        if (case_depth > 0) case_depth -= 1;
                    }
                }

                i += 1;
            }

            // Track RETURN clause for multi-line items
            if (std.mem.eql(u8, first_word, "RETURN") or std.mem.eql(u8, first_word, "WITH")) {
                const last_char = if (trimmed.len > 0) trimmed[trimmed.len - 1] else ' ';
                in_return_list = (last_char == ',');
            } else if (isClauseKeyword(first_word)) {
                in_return_list = false;
            } else if (in_return_list) {
                const last_char = if (trimmed.len > 0) trimmed[trimmed.len - 1] else ' ';
                in_return_list = (last_char == ',');
            }

            line_start = pos + 1;
        }

        if (is_end) break;
        pos += 1;
    }

    // Trim trailing newlines except for one
    while (result.items.len > 1 and
        result.items[result.items.len - 1] == '\n' and
        result.items[result.items.len - 2] == '\n')
    {
        _ = result.pop();
    }

    return try result.toOwnedSlice(allocator);
}

fn isClauseKeyword(word: []const u8) bool {
    // GQL clause-starting keywords (ISO/IEC 39075:2024)
    const clause_keywords = [_][]const u8{
        "MATCH",    "CREATE",    "INSERT", "DELETE",
        "RETURN",   "WHERE",     "WITH",   "SET",
        "ORDER",    "GROUP",     "HAVING", "LIMIT",
        "OFFSET",   "UNION",     "EXCEPT", "CALL",
        "USE",      "DROP",      "SHOW",   "DETACH",
        "OPTIONAL", "INTERSECT", "LET",    "FOR",
        "FILTER",   "NEXT",
    };
    for (clause_keywords) |kw| {
        if (std.mem.eql(u8, word, kw)) return true;
    }
    return false;
}

/// Basic formatting: keyword casing and newlines before clause keywords.
fn formatBasic(allocator: Allocator, text: []const u8) !?[]const u8 {
    var result = try std.ArrayList(u8).initCapacity(allocator, text.len);
    errdefer result.deinit(allocator);

    // Keywords that should start on a new line (clause starters)
    const line_start_keywords = std.StaticStringMap(void).initComptime(.{
        .{ "MATCH", {} },
        .{ "CREATE", {} },
        .{ "MERGE", {} },
        .{ "DELETE", {} },
        .{ "INSERT", {} },
        .{ "RETURN", {} },
        .{ "WHERE", {} },
        .{ "WITH", {} },
        .{ "SET", {} },
        .{ "REMOVE", {} },
        .{ "ORDER", {} },
        .{ "GROUP", {} },
        .{ "HAVING", {} },
        .{ "LIMIT", {} },
        .{ "SKIP", {} },
        .{ "OFFSET", {} },
        .{ "UNION", {} },
        .{ "INTERSECT", {} },
        .{ "EXCEPT", {} },
        .{ "OPTIONAL", {} },
        .{ "CALL", {} },
        .{ "UNWIND", {} },
        .{ "USE", {} },
        .{ "DROP", {} },
        .{ "SHOW", {} },
        .{ "EXPLAIN", {} },
        .{ "PROFILE", {} },
        .{ "DETACH", {} },
    });

    var i: usize = 0;
    var line_start = true;
    var in_string = false;
    var string_char: u8 = 0;
    var last_was_newline = true;
    var last_was_space = false;
    var last_was_comment = false; // Track if previous line was a comment (for comment groups)

    while (i < text.len) {
        const c = text[i];

        // Handle string literals
        if (!in_string and (c == '\'' or c == '"')) {
            in_string = true;
            string_char = c;
            try result.append(allocator, c);
            last_was_space = false;
            last_was_newline = false;
            i += 1;
            continue;
        }

        if (in_string) {
            try result.append(allocator, c);
            if (c == string_char and (i == 0 or text[i - 1] != '\\')) {
                in_string = false;
            }
            if (c == '\n') {
                last_was_newline = true;
                last_was_space = false;
            } else {
                last_was_newline = false;
                last_was_space = false;
            }
            i += 1;
            continue;
        }

        // Handle comments
        if (i + 1 < text.len) {
            // Single-line comment
            if ((c == '-' and text[i + 1] == '-') or (c == '/' and text[i + 1] == '/')) {
                // Add blank line before comment if:
                // - Not at start of file
                // - Previous line was NOT a comment (keep comment groups together)
                // - Not already preceded by blank line
                if (result.items.len > 0 and !last_was_comment) {
                    if (!last_was_newline) {
                        // Trim trailing space before adding newlines
                        while (result.items.len > 0 and result.items[result.items.len - 1] == ' ') {
                            _ = result.pop();
                        }
                        try result.append(allocator, '\n');
                        try result.append(allocator, '\n');
                    } else {
                        // Check if we already have a blank line (double newline)
                        const has_blank_line = result.items.len >= 2 and
                            result.items[result.items.len - 1] == '\n' and
                            result.items[result.items.len - 2] == '\n';
                        if (!has_blank_line) {
                            try result.append(allocator, '\n');
                        }
                    }
                }
                // Copy until newline
                while (i < text.len and text[i] != '\n') {
                    try result.append(allocator, text[i]);
                    i += 1;
                }
                if (i < text.len) {
                    try result.append(allocator, '\n');
                    i += 1;
                    last_was_newline = true;
                    last_was_space = false;
                    last_was_comment = true; // Mark that we just processed a comment
                    line_start = true;
                }
                continue;
            }
            // Multi-line comment
            if (c == '/' and text[i + 1] == '*') {
                // Add blank line before comment if:
                // - Not at start of file
                // - Previous line was NOT a comment (keep comment groups together)
                // - Not already preceded by blank line
                if (result.items.len > 0 and !last_was_comment) {
                    if (!last_was_newline) {
                        while (result.items.len > 0 and result.items[result.items.len - 1] == ' ') {
                            _ = result.pop();
                        }
                        try result.append(allocator, '\n');
                        try result.append(allocator, '\n');
                    } else {
                        const has_blank_line = result.items.len >= 2 and
                            result.items[result.items.len - 1] == '\n' and
                            result.items[result.items.len - 2] == '\n';
                        if (!has_blank_line) {
                            try result.append(allocator, '\n');
                        }
                    }
                }
                try result.append(allocator, '/');
                try result.append(allocator, '*');
                i += 2;
                while (i + 1 < text.len) {
                    if (text[i] == '*' and text[i + 1] == '/') {
                        try result.append(allocator, '*');
                        try result.append(allocator, '/');
                        i += 2;
                        break;
                    }
                    try result.append(allocator, text[i]);
                    i += 1;
                }
                last_was_space = false;
                last_was_newline = false;
                last_was_comment = true; // Mark that we just processed a comment
                continue;
            }
        }

        // Handle newlines
        if (c == '\n') {
            // Avoid multiple consecutive blank lines
            if (!last_was_newline or result.items.len == 0) {
                try result.append(allocator, '\n');
            }
            last_was_newline = true;
            last_was_space = false;
            line_start = true;
            i += 1;
            continue;
        }

        // Handle whitespace
        if (std.ascii.isWhitespace(c)) {
            if (!last_was_space and !last_was_newline and result.items.len > 0) {
                try result.append(allocator, ' ');
                last_was_space = true;
            }
            i += 1;
            continue;
        }

        // Handle identifiers and keywords
        if (std.ascii.isAlphabetic(c) or c == '_') {
            const start = i;
            while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) {
                i += 1;
            }
            const word = text[start..i];

            // Check if it's a keyword
            var upper_buf: [64]u8 = undefined;
            const upper_len = @min(word.len, 64);
            for (word[0..upper_len], 0..) |ch, j| {
                upper_buf[j] = std.ascii.toUpper(ch);
            }
            const upper_word = upper_buf[0..upper_len];

            // Check if this word is a known function (case-sensitive check)
            const is_known_function = for (GQL_FUNCTIONS) |func| {
                if (std.mem.eql(u8, word, func)) break true;
            } else false;

            // Check if it's a keyword only if it's NOT a known function name
            // This ensures that functions like count(), all(), any() don't get uppercased
            // even when they match keyword patterns like "ALL" for "UNION ALL"
            const is_keyword = if (is_known_function)
                false
            else for (GQL_KEYWORDS) |kw| {
                if (std.mem.eql(u8, upper_word, kw)) break true;
            } else false;

            // Check if this is a clause-starting keyword that needs a newline before it
            var needs_newline = line_start_keywords.get(upper_word) != null;

            // Suppress newline if this is part of a compound keyword (e.g., OPTIONAL MATCH, DETACH DELETE)
            // Look back in result buffer to see if previous word was a compound prefix
            if (needs_newline and result.items.len > 0) {
                // Check for "OPTIONAL " before MATCH
                if (std.mem.eql(u8, upper_word, "MATCH") and result.items.len >= 9) {
                    const suffix = result.items[result.items.len - 9 ..];
                    if (std.mem.eql(u8, suffix, "OPTIONAL ")) {
                        needs_newline = false;
                    }
                }
                // Check for "DETACH " before DELETE
                if (std.mem.eql(u8, upper_word, "DELETE") and result.items.len >= 7) {
                    const suffix = result.items[result.items.len - 7 ..];
                    if (std.mem.eql(u8, suffix, "DETACH ")) {
                        needs_newline = false;
                    }
                }
            }

            if (needs_newline and !last_was_newline and result.items.len > 0) {
                // Trim trailing space before newline
                while (result.items.len > 0 and result.items[result.items.len - 1] == ' ') {
                    _ = result.pop();
                }
                try result.append(allocator, '\n');
                last_was_newline = true;
                last_was_space = false;
            }

            if (is_keyword) {
                // Output uppercase keyword
                try result.appendSlice(allocator, upper_word);
            } else {
                // Preserve original case for non-keywords
                try result.appendSlice(allocator, word);
            }

            last_was_space = false;
            last_was_newline = false;
            last_was_comment = false; // Reset comment flag when processing non-comment content
            line_start = false;
            continue;
        }

        // Handle other characters (punctuation, operators, etc.)
        try result.append(allocator, c);
        last_was_space = false;
        last_was_newline = (c == '\n');

        // Add blank line after semicolon to separate statements
        if (c == ';') {
            try result.append(allocator, '\n');
            // Skip whitespace and newlines to find next meaningful content
            var peek = i + 1;
            while (peek < text.len and (text[peek] == ' ' or text[peek] == '\t' or text[peek] == '\r' or text[peek] == '\n')) {
                peek += 1;
            }
            // Add blank line unless next thing is a comment (comments provide their own separation)
            // or we've reached end of file
            if (peek < text.len and
                !(peek + 1 < text.len and text[peek] == '-' and text[peek + 1] == '-') and
                !(peek + 1 < text.len and text[peek] == '/' and text[peek + 1] == '/'))
            {
                try result.append(allocator, '\n');
            }
            last_was_newline = true;
            line_start = true;
        }

        i += 1;
    }

    // Trim trailing whitespace
    while (result.items.len > 0 and std.ascii.isWhitespace(result.items[result.items.len - 1])) {
        _ = result.pop();
    }

    // Ensure file ends with newline
    if (result.items.len > 0) {
        try result.append(allocator, '\n');
    }

    return try result.toOwnedSlice(allocator);
}

// NOTE: Old documentation functions removed in favor of metadata-based formatXXXHover functions
// See formatKeywordHover, formatFunctionHover, formatTypeHover, formatProcedureHover above
// ============================================================================
// Unit Tests for Formatting
// ============================================================================

test "provideFormatting - keyword uppercasing" {
    const allocator = std.testing.allocator;
    const doc = try Document.init(allocator, "file:///test.gql", "match (n) return n", 1);
    defer doc.deinit();

    const result = try provideFormatting(allocator, doc);
    defer if (result) |r| allocator.free(r);

    try std.testing.expect(result != null);
    try std.testing.expectEqualStrings("MATCH (n)\nRETURN n\n", result.?);
}

test "provideFormatting - preserves string literals" {
    const allocator = std.testing.allocator;
    const doc = try Document.init(allocator, "file:///test.gql", "match (n {name: 'match me'}) return n", 1);
    defer doc.deinit();

    const result = try provideFormatting(allocator, doc);
    defer if (result) |r| allocator.free(r);

    try std.testing.expect(result != null);
    // Keywords should be uppercased but 'match me' inside string should be preserved
    try std.testing.expect(std.mem.indexOf(u8, result.?, "'match me'") != null);
}

test "provideFormatting - preserves comments" {
    const allocator = std.testing.allocator;
    const doc = try Document.init(allocator, "file:///test.gql", "-- comment here\nmatch (n) return n", 1);
    defer doc.deinit();

    const result = try provideFormatting(allocator, doc);
    defer if (result) |r| allocator.free(r);

    try std.testing.expect(result != null);
    try std.testing.expect(std.mem.indexOf(u8, result.?, "-- comment here") != null);
}

test "provideFormatting - multiline comment preserved" {
    const allocator = std.testing.allocator;
    const doc = try Document.init(allocator, "file:///test.gql", "/* block\ncomment */ match (n) return n", 1);
    defer doc.deinit();

    const result = try provideFormatting(allocator, doc);
    defer if (result) |r| allocator.free(r);

    try std.testing.expect(result != null);
    try std.testing.expect(std.mem.indexOf(u8, result.?, "/* block") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.?, "comment */") != null);
}

test "provideFormatting - newlines before clause keywords" {
    const allocator = std.testing.allocator;
    const doc = try Document.init(allocator, "file:///test.gql", "match (n) where n.x > 1 return n", 1);
    defer doc.deinit();

    const result = try provideFormatting(allocator, doc);
    defer if (result) |r| allocator.free(r);

    try std.testing.expect(result != null);
    // WHERE and RETURN should start on new lines
    try std.testing.expect(std.mem.indexOf(u8, result.?, "\nWHERE") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.?, "\nRETURN") != null);
}

test "provideFormatting - empty document" {
    const allocator = std.testing.allocator;
    const doc = try Document.init(allocator, "file:///test.gql", "", 1);
    defer doc.deinit();

    const result = try provideFormatting(allocator, doc);
    try std.testing.expect(result == null);
}

test "provideFormatting - variable names preserved" {
    const allocator = std.testing.allocator;
    const doc = try Document.init(allocator, "file:///test.gql", "match (myNode:Person) return myNode", 1);
    defer doc.deinit();

    const result = try provideFormatting(allocator, doc);
    defer if (result) |r| allocator.free(r);

    try std.testing.expect(result != null);
    // Variable names should preserve original case
    try std.testing.expect(std.mem.indexOf(u8, result.?, "myNode") != null);
}
