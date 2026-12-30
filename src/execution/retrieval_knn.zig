//! Only recognize a literal, one-node MATCH whose membership predicate
//! is supplied by KNN. Never submit the caller's text for execution.
// CANARY: REQ=REQ-SONNY-RETRIEVAL-READY-001; FEATURE="RetrievalReady"; ASPECT=KnnPlan; STATUS=TESTED; TEST=tests/test_retrieval_ready.zig; OWNER=execution; UPDATED=2026-12-30
const std = @import("std");
const ast = @import("../gql/ast.zig");
const eval = @import("../eval.zig");
const stats = @import("retrieval_coverage.zig");
const eq = std.mem.eql;

fn ident(e: ast.Expr, name: []const u8) bool {
    return e == .Ident and std.ascii.eqlIgnoreCase(e.Ident.orig, name);
}
fn args(e: ast.Expr, name: []const u8, n: usize) ?[]*ast.Expr {
    if (e != .Call or e.Call.distinct or !ident(e.Call.callee.*, name) or e.Call.args.len != n) return null;
    return e.Call.args;
}
fn literal(val: ast.Expr) ?f32 {
    var expr = val;
    var sign: f32 = 1;
    if (expr == .Unary) {
        switch (expr.Unary.op) {
            .Neg => sign = -1,
            .Pos => {},
            else => return null,
        }
        expr = expr.Unary.expr.*;
    }
    const x: f32 = switch (expr) {
        .Int => |v| @floatFromInt(v),
        .Decimal => |v| @floatCast(@as(f64, @floatFromInt(v.coeff)) / std.math.pow(f64, 10, @floatFromInt(v.scale))),
        .DoubleLit => |v| @floatCast(v),
        .RealLit => |v| v,
        else => return null,
    };
    if (!std.math.isFinite(x)) return null;
    return sign * x;
}

fn simple(q: ast.Query) bool {
    return !q.optional_match and q.match.chains.len == 1 and q.match_clauses.len <= 1 and
        q.let_bindings.len == 0 and q.inline_let_bindings.len == 0 and q.unwind_clause == null and
        q.create_pattern == null and q.filter_clause == null and q.with_clause == null and q.cte_list == null and
        q.set_clauses.len == 0 and q.remove_clauses.len == 0 and q.delete_items.len == 0 and q.merge_statement == null and
        q.group_by == null and q.having == null and q.order_by == null and q.limit == null and q.offset == null and
        q.limit_param == null and q.offset_param == null and q.path_variable == null and !q.has_recursive_cte and
        !q.is_initial_with and q.call_clause == null and q.next_query == null and q.for_statement == null and
        q.initial_call_subquery == null and q.initial_with == null and q.initial_where == null and q.with_where == null and
        !q.chained_write and !q.select_projection and !q.optional_where and q.ret.items.len == 1 and !q.ret.distinct;
}

pub fn check(arena: std.mem.Allocator, q: ast.Query, index: *stats.Index) !bool {
    if (!index.stable() or !simple(q)) return false;
    const chain = q.match.chains[0];
    if (chain.name != null or chain.hops.len != 0 or chain.is_optional or chain.is_shortest or chain.path_mode_explicit) return false;
    const node = chain.head orelse return false;
    const variable = node.name orelse return false;
    if (node.props != null or node.labels.len != 1 or !eq(u8, node.labels[0], index.selection.label)) return false;
    const ret = q.ret.items[0].expr;
    if (!ident(ret, variable)) {
        const ret_args = args(ret, "id", 1) orelse return false;
        if (!ident(ret_args[0].*, variable)) return false;
    }
    const condition = q.where_clause orelse return false;
    if (condition != .InListExpr) return false;
    const lhs = args(condition.InListExpr.value.*, "id", 1) orelse return false;
    if (!ident(lhs[0].*, variable)) return false;
    const call = args(condition.InListExpr.list_expr.*, "knn", 4) orelse return false;
    if (call[0].* != .String or !eq(u8, call[0].String, index.selection.property) or call[2].* != .Int or call[2].Int < 1 or call[2].Int > 100 or call[3].* != .String) return false;
    const vector = args(call[1].*, "vectorf32", 1) orelse return false;
    const parts = switch (vector[0].*) {
        .List => |items| items,
        .ArrayLit => |items| items,
        else => return false,
    };
    if (parts.len == 0 or parts.len > 4096) return false;
    const data = try arena.alloc(f32, parts.len);
    for (parts, data) |p, *value| value.* = literal(p.*) orelse return false;
    return search(arena, index, data, @intCast(call[2].Int), call[3].String);
}

/// A fixed nonzero query exercises the selected index at the approved
/// dimension. No source embeddings or query strings are needed. Use the
/// same read filters, storage generation and result checks as literal KNN.
pub const Sample = struct {
    label: []const u8,
    property: []const u8,
    dimension: usize,
    metric: []const u8,

    pub fn run(self: Sample, arena: std.mem.Allocator, index: *stats.Index) !bool {
        if (!index.stable() or !eq(u8, self.label, index.selection.label) or !eq(u8, self.property, index.selection.property)) return false;
        if (self.dimension == 0 or self.dimension > 4096) return false;
        const data = try arena.alloc(f32, self.dimension);
        @memset(data, 0);
        data[0] = 1;
        return search(arena, index, data, 1, self.metric);
    }
};

fn search(arena: std.mem.Allocator, index: *stats.Index, data: []f32, k: usize, metric: []const u8) !bool {
    return eval.probeKnnIndex(arena, index.key, index.selection.property, .{ .data = data, .dim = @intCast(data.len) }, k, metric) catch |err| switch (err) {
        error.OutOfMemory, error.ReadQueryCancelled, error.ReadQueryBudgetExceeded, error.TenantScopeRequired => return err,
        else => return false,
    };
}
