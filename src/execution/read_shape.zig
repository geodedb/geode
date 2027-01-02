// CANARY: REQ=REQ-AUDIT-READ-SHAPE; FEATURE="LinearComposition"; ASPECT=ClausesAnExecutorApplies; STATUS=TESTED; TEST=tests/test_audit_unwind_removed.zig; OWNER=engine; UPDATED=2026-12-23
//! Which clauses of a reading statement part each read executor applies.
//!
//! An executor that did not know a clause dropped it, and the statement
//! answered as if it had not been written. `covers` is asked before one of
//! them runs a part; a part it does not cover runs over its whole incoming
//! table (`query_execution.partOverTable`), and one that does not cover it
//! either is refused with 0A000. Every field of the clause structs is
//! classified here at compile time. Writes are `write_shape`'s.

const std = @import("std");
const ast = @import("../gql/ast.zig");
const return_and_sorting = @import("return_and_sorting.zig");
const write_shape = @import("write_shape.zig");

pub const Runner = enum {
    /// `executeQueryChainWithBindings`: a later part, once per incoming row.
    per_row,
    /// `partOverTable`.
    table,
    /// `planned_read_runtime`.
    planned,
    // The dispatcher's (`write_shape.queryExecutor`).
    match,
    match_call,
    call_subquery,
    with,
    return_only,
};

const Role = union(enum) {
    /// Applied by each of these; no other may run a part that has it.
    by: []const Runner,
    /// Applied by every runner, or by who calls it (a window).
    every,
    /// Says how another field was written.
    note,
    /// A write clause.
    write,
};

fn queryRole(comptime field: []const u8) Role {
    const table = .{
        .{ "match", Role{ .by = &.{ .per_row, .table, .planned, .match, .match_call } } },
        .{ "optional_match", Role{ .by = &.{ .table, .planned, .match, .match_call } } },
        .{ "path_variable", Role{ .by = &.{ .table, .match, .match_call } } },
        .{ "let_bindings", Role{ .by = &.{ .table, .planned, .match, .match_call, .call_subquery, .with, .return_only } } },
        .{ "cte_list", Role{ .by = &.{ .table, .planned, .match, .match_call, .call_subquery, .with, .return_only } } },
        .{ "inline_let_bindings", Role{ .by = &.{ .table, .planned, .match, .match_call } } },
        .{ "where_clause", Role{ .by = &.{ .per_row, .table, .planned, .match, .match_call, .call_subquery } } },
        .{ "filter_clause", Role{ .by = &.{ .table, .planned, .match, .match_call } } },
        .{ "with_clause", Role.every },
        .{ "initial_with", Role.every },
        .{ "initial_where", Role.every },
        .{ "pre_with_where", Role{ .by = &.{ .table, .planned, .match, .match_call } } },
        .{ "with_where", Role{ .by = &.{ .table, .planned, .match, .match_call, .call_subquery } } },
        .{ "group_by", Role{ .by = &.{ .per_row, .table, .planned, .match, .match_call, .call_subquery, .with, .return_only } } },
        .{ "having", Role{ .by = &.{ .per_row, .table, .planned, .match, .match_call, .call_subquery, .with, .return_only } } },
        .{ "call_clause", Role{ .by = &.{ .table, .match_call } } },
        .{ "initial_call_subquery", Role{ .by = &.{ .table, .call_subquery } } },
        // As a last part: `forAfterPart`.
        .{ "for_statement", Role{ .by = &.{.with} } },
        .{ "next_query", Role.every },
        .{ "ret", Role.every },
        .{ "order_by", Role.every },
        .{ "limit", Role.every },
        .{ "offset", Role.every },
        .{ "limit_param", Role.every },
        .{ "offset_param", Role.every },
        .{ "create_pattern", Role.write },
        .{ "merge_statement", Role.write },
        .{ "set_clauses", Role.write },
        .{ "remove_clauses", Role.write },
        .{ "delete_items", Role.write },
        .{ "detach_delete", Role.note },
        .{ "set_clause_ends", Role.note },
        .{ "chained_write", Role.note },
        .{ "split_create", Role.note },
        .{ "return_grouping", Role.note },
        .{ "has_recursive_cte", Role.note },
        .{ "is_initial_with", Role.note },
        .{ "select_projection", Role.note },
        .{ "optional_where", Role.note },
        .{ "match_clauses", Role.note },
    };
    inline for (table) |entry| if (comptime std.mem.eql(u8, entry[0], field)) return entry[1];
    @compileError("read_shape: say which read executors apply ast.Query." ++ field);
}

/// The clauses inside a clause: a new field fails to compile until `covers`
/// (and the executors) are checked for it.
fn known(comptime T: type, comptime names: []const []const u8) void {
    for (@typeInfo(T).@"struct".fields) |field| {
        for (names) |name| {
            if (std.mem.eql(u8, name, field.name)) break;
        } else @compileError("read_shape: check that every read executor applies " ++ @typeName(T) ++ "." ++ field.name);
    }
}

comptime {
    @setEvalBranchQuota(100_000);
    for (@typeInfo(ast.Query).@"struct".fields) |field| _ = queryRole(field.name);
    known(ast.ReturnClause, &.{ "items", "distinct" });
    known(ast.WithClause, &.{ "items", "distinct", "order_by", "limit", "offset", "limit_param", "offset_param" });
    known(ast.CallClause, &.{ "procedure", "yield_items", "filter" });
    known(ast.MatchClause, &.{ "optional", "end", "where" });
    known(ast.ForStatement, &.{ "variable", "collection", "ordinality_var", "offset_var", "steps", "return_clause", "body", "nested", "group_by", "order_by", "limit", "offset", "limit_param", "offset_param" });
    known(ast.ForLoop, &.{ "variable", "collection", "ordinality_var", "offset_var", "steps" });
}

fn present(value: anytype) bool {
    return switch (@typeInfo(@TypeOf(value))) {
        .optional => value != null,
        .pointer => value.len != 0,
        .bool => value,
        .@"struct" => value.chains.len != 0,
        else => @compileError("read_shape: how is a clause of this type absent?"),
    };
}

/// Whether `runner` applies every clause of the reading part `q`.
pub fn covers(comptime runner: Runner, q: ast.Query) bool {
    @setEvalBranchQuota(100_000);
    inline for (@typeInfo(ast.Query).@"struct".fields) |field| {
        const role = comptime queryRole(field.name);
        const applied = comptime switch (role) {
            .by => |runners| std.mem.indexOfScalar(Runner, runners, runner) != null,
            .every, .note, .write => true,
        };
        if (!applied and present(@field(q, field.name))) return false;
    }
    const has_match = q.match.chains.len != 0;
    // A MATCH after a SELECT is no GQL, and no runner binds its variables.
    if (q.select_projection and has_match) return false;
    const after_match = q.with_clause != null and !q.is_initial_with;
    return switch (runner) {
        .table => true,
        .per_row => {
            for (q.match.chains) |chain| if (chain.name != null or chain.is_optional) return false;
            // A grouping WITH is a stage of its own (`firstStagePart`).
            if (q.returnStageGroupBy() != null or q.returnStageHaving() != null) return false;
            return !(has_match and after_match) and !twoWiths(q);
        },
        // A WITH that starts the part is bound before it
        // (`write_shape.bindsInitialWithRead`), or not covered.
        .planned => if (has_match) q.initial_with == null else q.inline_let_bindings.len == 0 and !twoWiths(q),
        .match, .match_call => q.initial_with == null,
        // Its WITH is projected without a DISTINCT.
        .call_subquery => q.initial_with == null and (q.with_clause == null or !q.with_clause.?.distinct),
        // The RETURN is computed per row.
        .with => !twoWiths(q) and (q.for_statement != null or
            (!aggregates(q.ret.items) and q.returnStageGroupBy() == null and q.returnStageHaving() == null and !q.ret.distinct)),
        .return_only => aggregates(q.ret.items) or (q.group_by == null and q.having == null),
    };
}

/// A WITH that starts the part and another after its LET.
fn twoWiths(q: ast.Query) bool {
    return q.match.chains.len == 0 and q.initial_with != null and !q.is_initial_with and q.with_clause != null;
}

fn aggregates(items: []const ast.ReturnItem) bool {
    for (items) |item| if (return_and_sorting.isAggregationExpr(item.expr)) return true;
    return false;
}

/// Whether the dispatcher's executor for `q` (`write_shape.queryExecutor`)
/// applies all of it. True for a write and a chain: they are checked as such.
pub fn dispatcherCovers(q: ast.Query) bool {
    if (write_shape.partWrites(q)) return true;
    return switch (write_shape.queryExecutor(q)) {
        inline .match, .match_call, .call_subquery, .with, .return_only => |e| covers(@field(Runner, @tagName(e)), q),
        else => true,
    };
}
