// CANARY: REQ=REQ-REFACTOR-MATCH-009; FEATURE="MatchOperationsRefactor"; ASPECT=ResultUtils; STATUS=TESTED; OWNER=refactor; UPDATED=2026-01-30
/// Result processing utilities extracted from match_operations.zig
/// Contains column name generation and DISTINCT deduplication helpers
const std = @import("std");
const ast = @import("../gql/ast.zig");
const printer = @import("../gql/print.zig");
const decimal_text = @import("../types/decimal_text.zig");
const value_types = @import("../value_types.zig");
const Value = value_types.Value;

// Import ExecutionResult from execution module
const execution = @import("../execution.zig");
const ExecutionResult = execution.ExecutionResult;
const value_utilities = @import("value_utilities.zig");
const distinct_set = @import("distinct_set.zig");

// NOTE: This file uses `catch {}` for stdout/stderr I/O operations.
// Output write failures are non-critical — the query result is correct
// even if display fails.  See docs/FULL_AUDIT_2026_04_07.md.

// ============================================================================
// Column Name Generation
// ============================================================================

// CANARY: REQ=REQ-AUDIT-QUERY-ENGINE; FEATURE="SetOperations"; ASPECT=ExpressionNames; STATUS=TESTED; TEST=tests/test_audit_query_review.zig; OWNER=execution; UPDATED=2026-12-22
/// The name an unaliased item's column has, whichever executor answers it:
/// an identifier, or a call as written (`count(*)`, `sum(n.v)`); any other
/// expression is `column`. The result may borrow from `expr` or `arena`.
fn expressionName(arena: std.mem.Allocator, expr: ast.Expr) ![]const u8 {
    switch (expr) {
        .Ident => |ident| return ident.orig,
        .Call => |call| {
            if (call.callee.* != .Ident) return "column";
            var out: std.ArrayList(u8) = .empty;
            try writeExpr(arena, &out, expr);
            return out.items;
        },
        else => return "column",
    }
}

/// How tightly `expr` holds together when written: an operand that holds
/// less tightly than its place needs is written in brackets.
fn precedence(expr: ast.Expr) u8 {
    return switch (expr) {
        .Binary => |binary| switch (binary.op) {
            .Or => 1,
            .Xor => 2,
            .And => 3,
            .Eq, .Ne, .Lt, .Le, .Gt, .Ge, .RegexMatch, .RegexNotMatch => 5,
            .Add, .Sub, .Concat => 6,
            .Mul, .Div, .Mod => 7,
            .Power => 8,
        },
        .Unary => |unary| if (unary.op == .Not) 4 else 9,
        .In, .NotIn, .InListExpr, .NotInListExpr, .InSubquery, .NotInSubquery, .IsNull, .IsUnknown, .StartsWith, .EndsWith, .Contains => 5,
        else => 10,
    };
}

fn writeOperand(a: std.mem.Allocator, out: *std.ArrayList(u8), expr: ast.Expr, needs: u8) error{OutOfMemory}!void {
    const brackets = precedence(expr) < needs;
    if (brackets) try out.append(a, '(');
    try writeExpr(a, out, expr);
    if (brackets) try out.append(a, ')');
}

fn writeProperties(a: std.mem.Allocator, out: *std.ArrayList(u8), properties: []const ast.Property) error{OutOfMemory}!void {
    try out.append(a, '{');
    for (properties, 0..) |property, i| {
        if (i != 0) try out.appendSlice(a, ", ");
        try out.print(a, "{s}: ", .{property.key});
        try writeExpr(a, out, property.value.*);
    }
    try out.append(a, '}');
}

fn writeElement(a: std.mem.Allocator, out: *std.ArrayList(u8), name: ?[]const u8, labels: []const []const u8, joined: u8, props: ?[]const ast.Property) error{OutOfMemory}!void {
    if (name) |n| try out.appendSlice(a, n);
    for (labels, 0..) |label, i| {
        try out.append(a, if (i == 0) ':' else joined);
        try out.appendSlice(a, label);
    }
    if (props) |p| {
        if (name != null or labels.len != 0) try out.append(a, ' ');
        try writeProperties(a, out, p);
    }
}

fn writeNodePattern(a: std.mem.Allocator, out: *std.ArrayList(u8), node: ast.NodePattern) error{OutOfMemory}!void {
    try out.append(a, '(');
    try writeElement(a, out, node.name, node.labels, '&', node.props);
    try out.append(a, ')');
}

/// A subquery's or comprehension's pattern and WHERE, on one line.
fn writePattern(a: std.mem.Allocator, out: *std.ArrayList(u8), pattern: ast.GraphPattern, where: ?*ast.Expr) error{OutOfMemory}!void {
    for (pattern.chains, 0..) |chain, ci| {
        if (ci != 0) try out.appendSlice(a, ", ");
        if (chain.name) |n| try out.print(a, "{s} = ", .{n});
        if (chain.hops.len == 0) {
            if (chain.head) |head| try writeNodePattern(a, out, head);
            continue;
        }
        try writeNodePattern(a, out, chain.hops[0].left);
        for (chain.hops) |hop| {
            const rel = hop.rel;
            try out.appendSlice(a, if (rel.dir == .left) "<-[" else "-[");
            try writeElement(a, out, rel.name, rel.types, '|', rel.props);
            if (rel.min_len != null or rel.max_len != null) {
                try out.append(a, '*');
                if (rel.min_len) |min| try out.print(a, "{d}", .{min});
                try out.appendSlice(a, "..");
                if (rel.max_len) |max| try out.print(a, "{d}", .{max});
            }
            try out.appendSlice(a, if (rel.dir == .right) "]->" else "]-");
            try writeNodePattern(a, out, hop.right);
        }
    }
    if (where) |condition| {
        try out.appendSlice(a, " WHERE ");
        try writeExpr(a, out, condition.*);
    }
}

fn writeList(a: std.mem.Allocator, out: *std.ArrayList(u8), items: []const *ast.Expr) error{OutOfMemory}!void {
    for (items, 0..) |item, i| {
        if (i != 0) try out.appendSlice(a, ", ");
        try writeExpr(a, out, item.*);
    }
}

fn writeMembership(a: std.mem.Allocator, out: *std.ArrayList(u8), value: ast.Expr, op: []const u8, set: []const *ast.Expr) error{OutOfMemory}!void {
    try writeOperand(a, out, value, 6);
    try out.appendSlice(a, op);
    try writeList(a, out, set);
    try out.append(a, ']');
}

fn writeString(a: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) error{OutOfMemory}!void {
    try out.append(a, '\'');
    for (text) |byte| {
        if (byte == '\'') try out.append(a, '\'');
        try out.append(a, byte);
    }
    try out.append(a, '\'');
}

/// `expr` as a column name spells it. Brackets and literals are kept, so that
/// two different arguments never share a name.
fn writeExpr(a: std.mem.Allocator, out: *std.ArrayList(u8), expr: ast.Expr) error{OutOfMemory}!void {
    switch (expr) {
        .Ident => |ident| try out.appendSlice(a, ident.orig),
        .String => |s| try writeString(a, out, s),
        .Int => |n| try out.print(a, "{d}", .{n}),
        .Decimal => |d| {
            var aw: std.Io.Writer.Allocating = .init(a);
            decimal_text.write(&aw.writer, d.coeff, d.scale) catch return error.OutOfMemory;
            try out.appendSlice(a, aw.written());
        },
        .DoubleLit => |d| try out.print(a, "{e}", .{d}),
        .RealLit => |d| try out.print(a, "{e}f", .{d}),
        .SmallIntLit => |n| try out.print(a, "{d}", .{n}),
        .BigIntLit => |n| try out.print(a, "{d}", .{n}),
        .Date => |d| try out.print(a, "DATE '{s}'", .{d.raw}),
        .Time => |t| try out.print(a, "TIME '{s}'", .{t.raw}),
        .DateTime => |t| try out.print(a, "DATETIME '{s}'", .{t.raw}),
        .LocalDateTime => |t| try out.print(a, "LOCAL DATETIME '{s}'", .{t.raw}),
        .Bool => |b| try out.appendSlice(a, if (b) "true" else "false"),
        .Null => try out.appendSlice(a, "null"),
        .Param => |name| try out.print(a, "${s}", .{name}),
        .PropertyAccess => |prop| try out.print(a, "{s}.{s}", .{ prop.object, prop.property }),
        .Member => |mem| {
            try writeOperand(a, out, mem.target.*, 10);
            try out.print(a, ".{s}", .{mem.field});
        },
        .Index => |index| {
            try writeOperand(a, out, index.target.*, 10);
            try out.append(a, '[');
            try writeExpr(a, out, index.index.*);
            try out.append(a, ']');
        },
        .Slice => |slice| {
            try writeOperand(a, out, slice.target.*, 10);
            try out.append(a, '[');
            if (slice.start) |start| try writeExpr(a, out, start.*);
            try out.appendSlice(a, "..");
            if (slice.end) |end| try writeExpr(a, out, end.*);
            try out.append(a, ']');
        },
        .List => |items| {
            try out.append(a, '[');
            try writeList(a, out, items);
            try out.append(a, ']');
        },
        .Map => |properties| try writeProperties(a, out, properties),
        .Case => |case| {
            try out.appendSlice(a, "CASE");
            if (case.operand) |operand| {
                try out.append(a, ' ');
                try writeExpr(a, out, operand.*);
            }
            for (case.whens) |when| {
                try out.appendSlice(a, " WHEN ");
                try writeExpr(a, out, when.when.*);
                try out.appendSlice(a, " THEN ");
                try writeExpr(a, out, when.then_expr.*);
            }
            if (case.else_expr) |otherwise| {
                try out.appendSlice(a, " ELSE ");
                try writeExpr(a, out, otherwise.*);
            }
            try out.appendSlice(a, " END");
        },
        .In => |in| try writeMembership(a, out, in.value.*, " IN [", in.set),
        .NotIn => |in| try writeMembership(a, out, in.value.*, " NOT IN [", in.set),
        .InListExpr => |in| {
            try writeOperand(a, out, in.value.*, 6);
            try out.appendSlice(a, " IN ");
            try writeOperand(a, out, in.list_expr.*, 6);
        },
        .NotInListExpr => |in| {
            try writeOperand(a, out, in.value.*, 6);
            try out.appendSlice(a, " NOT IN ");
            try writeOperand(a, out, in.list_expr.*, 6);
        },
        .IsNull => |is| {
            try writeOperand(a, out, is.target.*, 6);
            try out.appendSlice(a, if (is.negated) " IS NOT NULL" else " IS NULL");
        },
        .IsUnknown => |is| {
            try writeOperand(a, out, is.target.*, 6);
            try out.appendSlice(a, if (is.negated) " IS NOT UNKNOWN" else " IS UNKNOWN");
        },
        .StartsWith => |m| {
            try writeOperand(a, out, m.value.*, 6);
            try out.appendSlice(a, " STARTS WITH ");
            try writeOperand(a, out, m.prefix.*, 6);
        },
        .EndsWith => |m| {
            try writeOperand(a, out, m.value.*, 6);
            try out.appendSlice(a, " ENDS WITH ");
            try writeOperand(a, out, m.suffix.*, 6);
        },
        .Contains => |m| {
            try writeOperand(a, out, m.value.*, 6);
            try out.appendSlice(a, " CONTAINS ");
            try writeOperand(a, out, m.needle.*, 6);
        },
        .Call => |call| {
            // The parser spells `count(DISTINCT x)` as `countDistinct(x)`.
            const distinct_name = call.callee.* == .Ident and std.mem.eql(u8, call.callee.Ident.orig, "countDistinct");
            if (distinct_name) try out.appendSlice(a, "count") else try writeExpr(a, out, call.callee.*);
            try out.append(a, '(');
            if (call.distinct or distinct_name) try out.appendSlice(a, "DISTINCT ");
            try writeList(a, out, call.args);
            try out.append(a, ')');
        },
        .Binary => |binary| {
            const op: []const u8 = switch (binary.op) {
                .And => "AND",
                .Or => "OR",
                .Xor => "XOR",
                .Eq => "=",
                .Ne => "<>",
                .Lt => "<",
                .Le => "<=",
                .Gt => ">",
                .Ge => ">=",
                .Add => "+",
                .Sub => "-",
                .Mul => "*",
                .Div => "/",
                .Mod => "%",
                .Power => "^",
                .Concat => "||",
                .RegexMatch => "=~",
                .RegexNotMatch => "!~",
            };
            const level = precedence(expr);
            // Operators group from the left; a comparison does not group.
            try writeOperand(a, out, binary.left.*, if (level == 5) level + 1 else level);
            try out.print(a, " {s} ", .{op});
            try writeOperand(a, out, binary.right.*, level + 1);
        },
        .Unary => |unary| {
            try out.appendSlice(a, switch (unary.op) {
                .Not => "NOT ",
                .Neg => "-",
                .Pos => "+",
            });
            try writeOperand(a, out, unary.expr.*, precedence(expr));
        },
        .PatternComp => |comp| {
            try out.append(a, '[');
            try writePattern(a, out, comp.pattern.*, comp.where);
            try out.appendSlice(a, " | ");
            try writeExpr(a, out, comp.map.*);
            try out.append(a, ']');
        },
        .PatternCount => |count| {
            try out.appendSlice(a, "COUNT { ");
            try writePattern(a, out, count.pattern.*, count.where);
            try out.appendSlice(a, " }");
        },
        .Exists => |exists| {
            try out.appendSlice(a, "EXISTS { ");
            try writePattern(a, out, exists.pattern.*, exists.where);
            try out.appendSlice(a, " }");
        },
        // Subqueries and the rest, as the planner writes them.
        else => {
            var aw: std.Io.Writer.Allocating = .init(a);
            printer.printExpr(&aw.writer, expr, 0) catch return error.OutOfMemory;
            try out.appendSlice(a, aw.written());
        },
    }
}

/// Give `result`, projected as a WITH is, the column names a RETURN of
/// `items` has.
pub fn nameReturnColumns(allocator: std.mem.Allocator, result: *ExecutionResult, items: []const ast.ReturnItem) !void {
    const columns = try generateUniqueColumnNames(allocator, items);
    for (result.columns) |c| allocator.free(c);
    allocator.free(result.columns);
    result.columns = columns;
}

// CANARY: REQ=REQ-GQL-COLNAME-001; FEATURE="UniqueColumnNames"; ASPECT=DEDUP; STATUS=TESTED; TEST=geodetestlab/specs/gql_query_comprehensive.yml; OWNER=execution; UPDATED=2025-12-22
/// Generate unique column names for RETURN items, using qualified names for duplicates
/// For example, if both p.name and c.name exist, they become "p.name" and "c.name"
pub fn generateUniqueColumnNames(allocator: std.mem.Allocator, items: []const ast.ReturnItem) ![][]const u8 {
    // SONNY-6483 (5): the names are worked out on a scratch arena, and on a
    // failed allocation the columns already copied are freed (the qualified
    // names and the columns leaked).
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const sa = scratch.allocator();

    // First pass: collect raw column names and their qualified forms
    const raw_names = try sa.alloc([]const u8, items.len);
    const qualified_names = try sa.alloc([]const u8, items.len);

    for (items, 0..) |item, i| {
        if (item.alias) |alias| {
            raw_names[i] = alias;
            qualified_names[i] = alias;
        } else {
            switch (item.expr) {
                .PropertyAccess => |prop| {
                    raw_names[i] = prop.property;
                    qualified_names[i] = try std.fmt.allocPrint(sa, "{s}.{s}", .{ prop.object, prop.property });
                },
                .Member => |mem| {
                    raw_names[i] = mem.field;
                    qualified_names[i] = if (mem.target.* == .Ident)
                        try std.fmt.allocPrint(sa, "{s}.{s}", .{ mem.target.Ident.orig, mem.field })
                    else
                        mem.field;
                },
                else => {
                    raw_names[i] = try expressionName(sa, item.expr);
                    qualified_names[i] = raw_names[i];
                },
            }
        }
    }

    const columns = try allocator.alloc([]const u8, items.len);
    var filled: usize = 0;
    errdefer {
        for (columns[0..filled]) |c| allocator.free(c);
        allocator.free(columns);
    }
    // Second pass: detect duplicates and use qualified names where needed
    for (items, 0..) |_, i| {
        var is_duplicate = false;
        for (0..items.len) |j| {
            if (i != j and std.mem.eql(u8, raw_names[i], raw_names[j])) {
                is_duplicate = true;
                break;
            }
        }
        // Use the qualified name for duplicates, the raw name otherwise.
        columns[i] = try allocator.dupe(u8, if (is_duplicate) qualified_names[i] else raw_names[i]);
        filled += 1;
    }

    return columns;
}

/// SONNY-6483: free what `generateUniqueColumnNames` returned.
pub fn freeColumnNames(allocator: std.mem.Allocator, columns: []const []const u8) void {
    for (columns) |c| allocator.free(c);
    allocator.free(columns);
}

// CANARY: REQ=REQ-SONNY-6498-ERROR-PATH-OWNERSHIP; FEATURE="ExecutionResultOwnership"; ASPECT=ResultBuilder; STATUS=TESTED; TEST=tests/test_sonny6297_allocation_failure_sweep.zig; OWNER=execution; UPDATED=2026-11-13
/// SONNY-6498: a result built row by row (EXPLAIN, PROFILE, a procedure's
/// rows), owning every column name, row and cell made so far: `deinit` frees
/// them when building fails, `finish` hands them to the result. A row is in
/// the result as soon as it is made (its cells NULL), so a cell that cannot
/// be made leaves nothing behind. The hand-built results leaked whatever
/// they had made when an allocation failed.
pub const ResultBuilder = struct {
    allocator: std.mem.Allocator,
    columns: std.ArrayList([]const u8) = .empty,
    rows: std.ArrayList([]Value) = .empty,

    pub fn init(allocator: std.mem.Allocator) ResultBuilder {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ResultBuilder) void {
        for (self.columns.items) |c| self.allocator.free(c);
        self.columns.deinit(self.allocator);
        for (self.rows.items) |r| {
            for (r) |cell| value_utilities.freeValue(self.allocator, cell);
            self.allocator.free(r);
        }
        self.rows.deinit(self.allocator);
    }

    /// A column named `name` (copied).
    pub fn column(self: *ResultBuilder, name: []const u8) !void {
        try self.columns.ensureUnusedCapacity(self.allocator, 1);
        self.columns.appendAssumeCapacity(try self.allocator.dupe(u8, name));
    }

    /// A new row of `width` NULL cells, already the result's.
    pub fn row(self: *ResultBuilder, width: usize) ![]Value {
        try self.rows.ensureUnusedCapacity(self.allocator, 1);
        const r = try self.allocator.alloc(Value, width);
        @memset(r, Value{ .Null = {} });
        self.rows.appendAssumeCapacity(r);
        return r;
    }

    /// A string cell (a copy of `text`).
    pub fn text(self: *ResultBuilder, s: []const u8) !Value {
        return .{ .Str = try self.allocator.dupe(u8, s) };
    }

    /// A row of string cells.
    pub fn textRow(self: *ResultBuilder, cells: []const []const u8) !void {
        const r = try self.row(cells.len);
        for (cells, r) |c, *cell| cell.* = try self.text(c);
    }

    /// The result: it owns its cells (`owns_value_memory`).
    pub fn finish(self: *ResultBuilder) !ExecutionResult {
        const rows = try self.rows.toOwnedSlice(self.allocator);
        const columns = self.columns.toOwnedSlice(self.allocator) catch |err| {
            self.rows = std.ArrayList([]Value).fromOwnedSlice(rows);
            return err;
        };
        return .{ .columns = columns, .rows = rows, .flags = .empty, .owns_value_memory = true };
    }
};

// ============================================================================
// DISTINCT Deduplication
// ============================================================================

// CANARY: REQ=REQ-GQL-DISTINCT-001; FEATURE="DISTINCT"; ASPECT=DEDUPLICATION; STATUS=TESTED; TEST=geodetestlab/specs/gql_query_comprehensive.yml; OWNER=execution; UPDATED=2025-12-22
/// Apply DISTINCT deduplication to result rows. A row repeats an earlier row
/// when every cell has the same typed key (`distinct_set.writeGroupKeyPart`),
/// the identity GROUP BY and count(DISTINCT) use: 5 and '5' differ, 1 and 1.0
/// do not, NULL equals NULL.
///
/// SONNY-2735: the row key was a lossy rendering. Every double, date, time,
/// text, UUID or other typed value was the word "Other", so DISTINCT over
/// them returned one row whenever the streaming DISTINCT fast path declined
/// (with ORDER BY, say, or on the planned read); 5 and '5' were one value;
/// and a `|` inside a string could move a cell boundary.
pub fn applyDistinct(allocator: std.mem.Allocator, result: *ExecutionResult) !void {
    if (result.rows.len <= 1) return;

    // Keys first, so that nothing is freed until nothing can fail.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var key: std.Io.Writer.Allocating = .init(allocator);
    defer key.deinit();
    const keep = try allocator.alloc(bool, result.rows.len);
    defer allocator.free(keep);
    var kept: usize = 0;
    for (result.rows, keep) |row, *k| {
        try execution.checkBudgets();
        key.clearRetainingCapacity();
        for (row) |val| try distinct_set.appendGroupKeyPart(&key, scratch, val);
        const gop = try seen.getOrPut(scratch, key.written());
        k.* = !gop.found_existing;
        if (k.*) {
            gop.key_ptr.* = try scratch.dupe(u8, key.written());
            kept += 1;
        }
    }
    if (kept == result.rows.len) return;

    const unique_rows = try allocator.alloc([]Value, kept);
    var i: usize = 0;
    for (result.rows, keep) |row, k| {
        if (k) {
            unique_rows[i] = row;
            i += 1;
            continue;
        }
        // GAP-0535: free the dropped row's values when the result owns them
        if (result.owns_value_memory) {
            for (row) |val| value_utilities.freeValue(allocator, val);
        }
        allocator.free(row);
    }
    allocator.free(result.rows);
    result.rows = unique_rows;
}

// ============================================================================
// Row Hashing Utilities
// ============================================================================

/// A row's DISTINCT key: every cell's typed key (`distinct_set.writeGroupKeyPart`),
/// as `applyDistinct` compares rows (SONNY-2735: it was the same lossy
/// rendering). The caller owns the returned bytes.
pub fn createRowHashKey(allocator: std.mem.Allocator, row: []const Value) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var key: std.Io.Writer.Allocating = .init(allocator);
    defer key.deinit();
    for (row) |val| try distinct_set.appendGroupKeyPart(&key, arena.allocator(), val);
    return allocator.dupe(u8, key.written());
}
