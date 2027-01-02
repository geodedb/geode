//! SONNY-2811: an ORDER BY key that reads a variable the RETURN does not
//! project (`MATCH (n) RETURN n.k AS k ORDER BY n.x`).
//!
//! Every executor sorts the projected rows, so such a key was evaluated
//! against a row that does not bind `n`: it was NULL for every row and the
//! rows came back unsorted. (A key whose field happened to name a column,
//! `RETURN n.k AS x ORDER BY n.x`, sorted by that column instead.)
//!
//! ISO/IEC 39075 sorts the working table, where the pattern's variables are
//! still bound. For a RETURN that neither aggregates nor is DISTINCT, each
//! row of the working table is one output row, so the key can be computed
//! with the projection: `hide` appends each such key to the RETURN as a
//! hidden item and sorts by that item instead; after the sort and the window
//! the statement drops the hidden columns (`drop`).
//!
//! A key that reads only output columns (an alias, `k + 1`, an ordinal) or
//! that is a projected item's expression is left as it is. A DISTINCT or
//! aggregating RETURN is left as it is too: there a key must be projected,
//! and an extra item would change the rows. After a GROUP BY a key is made of
//! grouping keys and aggregates (`scope_check`), and an item that computes it
//! changes no group.

const std = @import("std");
const ast = @import("../gql/ast.zig");
const grouped_having = @import("grouped_having.zig");
const execution = @import("../execution.zig");
const query_execution = @import("query_execution.zig");
const value_utilities = @import("value_utilities.zig");

/// The hidden items' names start with a NUL byte: no identifier a query can
/// spell, and no binding can shadow one.
const hidden_prefix = "\x00order_key_";

pub const Hidden = struct {
    arena: std.heap.ArenaAllocator,
    /// The query, with the hidden items appended to its RETURN.
    query: ast.Query,
    /// How many trailing columns of the result are hidden.
    count: usize,

    pub fn deinit(self: *Hidden) void {
        self.arena.deinit();
    }
};

fn itemName(item: ast.ReturnItem) ?[]const u8 {
    if (item.alias) |alias| return alias;
    return if (item.expr == .Ident) item.expr.Ident.orig else null;
}

/// `q` with each ORDER BY key that reads an unprojected variable computed by
/// a hidden RETURN item, or null when no key does (or the RETURN is one this
/// does not apply to).
pub fn hide(gpa: std.mem.Allocator, q: ast.Query) !?Hidden {
    const order = q.order_by orelse return null;
    if (q.next_query != null or q.for_statement != null or q.initial_call_subquery != null) return null;
    if (q.ret.items.len == 0 or q.ret.distinct) return null;
    if (q.with_clause) |wc| {
        // A WITH-only part: its RETURN is the WITH's items.
        if (q.ret.items.ptr == wc.items.ptr) return null;
    }
    var names = std.heap.ArenaAllocator.init(gpa);
    defer names.deinit();
    const inputs = try query_execution.namesAtReturn(names.allocator(), q, &.{});
    const extended = try extend(gpa, inputs, q.ret.items, q.returnStageGroupBy(), q.returnStageHaving(), order) orelse return null;
    var out = q;
    out.ret = .{ .items = extended.items, .distinct = false };
    out.order_by = extended.order;
    return .{ .arena = extended.arena, .query = out, .count = extended.count };
}

/// A projection's items with the hidden ones appended, and the ORDER BY that
/// reads those.
pub const Extended = struct {
    arena: std.heap.ArenaAllocator,
    items: []ast.ReturnItem,
    order: ast.OrderBy,
    count: usize,

    pub fn deinit(self: *Extended) void {
        self.arena.deinit();
    }
};

// CANARY: REQ=REQ-AUDIT-LET-ORDER-KEYS; FEATURE="OrderBy"; ASPECT=UnreturnedVariable; STATUS=TESTED; TEST=tests/test_audit_let_scope.zig; OWNER=engine; UPDATED=2026-12-24
/// `items`, projected from rows that hold `inputs`, with each ORDER BY key
/// that reads an input the items do not pass on computed by a hidden item.
/// Null when no key does. The projection must not be DISTINCT: there, as after
/// an aggregate with no GROUP BY, a key reads the projected columns only
/// (`scope_check`).
pub fn extend(gpa: std.mem.Allocator, inputs: []const []const u8, items: []const ast.ReturnItem, group_by: ?ast.GroupBy, having: ?ast.Expr, order: ast.OrderBy) !?Extended {
    if (group_by == null) {
        if (having) |h| if (grouped_having.containsAggregate(h)) return null;
    }
    for (items) |item| {
        if (group_by == null and grouped_having.containsAggregate(item.expr)) return null;
        if (item.expr == .Ident and std.mem.eql(u8, item.expr.Ident.orig, "*")) return null;
    }

    var arena = std.heap.ArenaAllocator.init(gpa);
    var keep_arena = false;
    defer if (!keep_arena) arena.deinit();
    const a = arena.allocator();

    var unprojected: std.ArrayList([]const u8) = .empty;
    outer: for (inputs) |name| {
        for (items) |item| {
            if (itemName(item)) |out| if (std.mem.eql(u8, out, name)) continue :outer;
        }
        try unprojected.append(a, name);
    }
    if (unprojected.items.len == 0 and group_by == null) return null;
    // What a key reads by an alias, a hidden item reads as the expression the
    // alias stands for.
    var aliases: Aliases = .{ .inputs = inputs };
    for (items) |item| {
        const alias = item.alias orelse continue;
        if (item.expr == .Ident and std.mem.eql(u8, item.expr.Ident.orig, alias)) continue;
        try aliases.names.append(a, alias);
        try aliases.exprs.append(a, item.expr);
    }

    const keys = try a.dupe(ast.OrderBy.OrderKey, order.keys);
    var out: std.ArrayList(ast.ReturnItem) = .empty;
    try out.appendSlice(a, items);
    var hidden: usize = 0;
    for (keys) |*key| {
        if (key.expr == .Int) continue;
        const projected = for (items) |item| {
            if (grouped_having.exprEql(key.expr, item.expr)) break true;
        } else false;
        if (projected) continue;
        const aggregate = group_by != null and grouped_having.containsAggregate(key.expr);
        if (!aggregate and !grouped_having.mentionsAnyName(key.expr, unprojected.items)) continue;
        aliases.below_a_binding = false;
        const computed = try aliases.replaceIn(a, key.expr);
        if (aliases.below_a_binding) {
            // An alias inside a comprehension or a subquery: the key is
            // computed over the projected row, which hidden items give the
            // variables it lacks. After a GROUP BY that is a variable of the
            // group's first row: `scope_check` lets the key read it in a
            // grouping key only, which is the same on every row.
            if (aggregate) return error.UnsupportedQueryShape;
            for (unprojected.items) |name| {
                const have = for (out.items[items.len..]) |item| {
                    if (item.alias == null and std.mem.eql(u8, item.expr.Ident.orig, name)) break true;
                } else false;
                if (have) continue;
                try out.append(a, .{ .expr = .{ .Ident = .{ .orig = name, .cnf = name } }, .alias = null });
                hidden += 1;
            }
            continue;
        }
        const name = try std.fmt.allocPrint(a, hidden_prefix ++ "{d}", .{hidden});
        try out.append(a, .{ .expr = computed, .alias = name });
        key.expr = .{ .Ident = .{ .orig = name, .cnf = name } };
        hidden += 1;
    }
    if (hidden == 0) return null;
    const all = try out.toOwnedSlice(a);
    keep_arena = true;
    return .{ .arena = arena, .items = all, .order = .{ .keys = keys }, .count = hidden };
}

/// Whether an ORDER BY key of `q` may read a variable its RETURN does not
/// pass on: any key but an ordinal, a projected name or a projected
/// expression.
pub fn mayReadUnprojected(q: *const ast.Query) bool {
    const order = q.order_by orelse return false;
    if (q.ret.distinct) return false;
    keys: for (order.keys) |key| {
        if (key.expr == .Int) continue;
        for (q.ret.items) |item| {
            if (grouped_having.exprEql(key.expr, item.expr)) continue :keys;
            if (key.expr == .Ident) if (itemName(item)) |name| if (std.mem.eql(u8, name, key.expr.Ident.orig)) continue :keys;
        }
        return true;
    }
    return false;
}

/// The aliases of a projection and what they stand for.
const Aliases = struct {
    names: std.ArrayList([]const u8) = .empty,
    exprs: std.ArrayList(ast.Expr) = .empty,
    /// An aggregate's argument reads these names of the incoming rows, not
    /// the aliases.
    inputs: []const []const u8 = &.{},
    in_aggregate: bool = false,
    /// `replaceIn` left out an expression with names of its own.
    below_a_binding: bool = false,

    fn of(self: *const Aliases, name: []const u8) ?ast.Expr {
        if (self.in_aggregate) for (self.inputs) |n| if (std.mem.eql(u8, n, name)) return null;
        for (self.names.items, self.exprs.items) |n, e| if (std.mem.eql(u8, n, name)) return e;
        return null;
    }

    /// `root` with each alias replaced. The chain down its left operands, as
    /// long as the statement, is followed with a loop.
    fn replaceIn(self: *Aliases, a: std.mem.Allocator, root: ast.Expr) std.mem.Allocator.Error!ast.Expr {
        if (!grouped_having.mentionsAnyName(root, self.names.items)) return root;
        var links: std.ArrayList(ast.Expr) = .empty;
        var at = root;
        while (true) {
            const next = switch (at) {
                .Binary => |b| b.left,
                .Unary => |u| u.expr,
                inline .Member, .Index, .Slice => |l| l.target,
                else => break,
            };
            try links.append(a, at);
            at = next.*;
        }
        var out = try self.replaceBelow(a, at);
        while (links.pop()) |link| {
            const inner = try a.create(ast.Expr);
            inner.* = out;
            out = link;
            switch (out) {
                .Binary => |*b| {
                    b.left = inner;
                    b.right = try self.child(a, b.right);
                },
                .Unary => |*u| u.expr = inner,
                .Member => |*m| m.target = inner,
                .Index => |*x| {
                    x.target = inner;
                    x.index = try self.child(a, x.index);
                },
                .Slice => |*x| {
                    x.target = inner;
                    if (x.start) |c| x.start = try self.child(a, c);
                    if (x.end) |c| x.end = try self.child(a, c);
                },
                else => unreachable,
            }
        }
        return out;
    }

    fn child(self: *Aliases, a: std.mem.Allocator, e: *ast.Expr) std.mem.Allocator.Error!*ast.Expr {
        const out = try a.create(ast.Expr);
        out.* = try self.replaceIn(a, e.*);
        return out;
    }

    fn replaceBelow(self: *Aliases, a: std.mem.Allocator, e: ast.Expr) std.mem.Allocator.Error!ast.Expr {
        switch (e) {
            .Ident => |id| return self.of(id.orig) orelse e,
            .PropertyAccess => |pa| {
                const target = try a.create(ast.Expr);
                target.* = self.of(pa.object) orelse return e;
                return .{ .Member = .{ .target = target, .field = pa.property } };
            },
            // The callee is a function's name.
            .Call => |c| {
                const outside = self.in_aggregate;
                defer self.in_aggregate = outside;
                if (grouped_having.isAggregateCall(e)) self.in_aggregate = true;
                return .{ .Call = .{ .callee = c.callee, .args = try self.fields(a, []*ast.Expr, c.args), .distinct = c.distinct } };
            },
            // They bind names of their own.
            .ListComprehension, .InSubquery, .NotInSubquery, .PatternComp, .Exists, .ShortestPath, .PatternCount => {
                if (self.names.items.len != 0 and grouped_having.mentionsAnyName(e, self.names.items)) self.below_a_binding = true;
                return e;
            },
            inline else => |payload, tag| return @unionInit(ast.Expr, @tagName(tag), try self.fields(a, @TypeOf(payload), payload)),
        }
    }

    /// `v` with the expressions it holds replaced.
    fn fields(self: *Aliases, a: std.mem.Allocator, comptime T: type, v: T) std.mem.Allocator.Error!T {
        if (T == *ast.Expr) return self.child(a, v);
        if (T == ?*ast.Expr) return if (v) |e| try self.child(a, e) else null;
        switch (@typeInfo(T)) {
            .pointer => |p| {
                if (p.size != .slice or (p.child != *ast.Expr and @typeInfo(p.child) != .@"struct")) return v;
                const out = try a.alloc(p.child, v.len);
                for (v, out) |x, *o| o.* = try self.fields(a, p.child, x);
                return out;
            },
            .@"struct" => |st| {
                var out = v;
                inline for (st.fields) |f| @field(out, f.name) = try self.fields(a, f.type, @field(v, f.name));
                return out;
            },
            else => return v,
        }
    }
};

/// Drops the `count` trailing (hidden) columns of `result`, after its sort
/// and window.
pub fn drop(allocator: std.mem.Allocator, result: *execution.ExecutionResult, count: usize) !void {
    if (count == 0 or result.columns.len < count) return;
    const keep = result.columns.len - count;
    const free_value = result.free_value orelse &value_utilities.freeValue;
    for (result.rows) |*row| {
        if (row.len <= keep) continue;
        for (row.*[keep..]) |*v| {
            if (result.owns_value_memory) free_value(allocator, v.*);
            v.* = .Null;
        }
        row.* = try allocator.realloc(row.*, keep);
    }
    // The hidden names, each one the item's allocation (or the column
    // buffer's, freed with it).
    if (result.column_buffer == null) for (result.columns[keep..]) |*col| {
        allocator.free(col.*);
        col.* = &.{};
    };
    result.columns = try allocator.realloc(result.columns, keep);
}
