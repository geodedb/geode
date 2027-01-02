const std = @import("std");
const ast = @import("../gql/ast.zig");
const eval = @import("../eval.zig");
const graph_store = @import("../graph_store.zig");
const value_types = @import("../value_types.zig");

const execution = @import("../execution.zig");
const ExecutionResult = execution.ExecutionResult;
const ExecutionContext = execution.ExecutionContext;

// Import helper functions used by return and sorting
const executeReturnClauseWithNodes = execution.executeReturnClauseWithNodes;

// GAP-0535: value ownership helpers for projection results
const value_utilities = @import("value_utilities.zig");
const value_order = @import("value_order.zig");
const canonical_string = @import("../unicode/canonical_string.zig");
// SONNY-2696: aggregate detection walks every expression kind.
const grouped_having = @import("grouped_having.zig");

// Import for unique column name generation
const match_operations = @import("match_operations.zig");
const generateUniqueColumnNames = match_operations.generateUniqueColumnNames;

// Local type aliases
const Value = value_types.Value;
const Env = value_types.Env;

// CANARY: REQ=REQ-GQL-ORDERBY-EXPR-001; FEATURE="OrderByExpressionEval"; ASPECT=MemberResolution; STATUS=TESTED; TEST=geodetestlab/specs/order_by_sorting_comprehensive.yml; OWNER=execution; UPDATED=2025-12-26
// Evaluates ORDER BY expressions with special handling for member expressions like `i.price`.
// When evaluating `i.price`, this function first tries to look up "price" as a column name,
// falling back to normal evaluation only if not found.
fn evalOrderByExpr(allocator: std.mem.Allocator, expr: ast.Expr, env: Env) !Value {
    switch (expr) {
        .Member => |member| {
            // For member expressions like i.price, try to look up by property name first
            const prop_name = member.field;

            // Check if property name matches a column
            for (env.names, 0..) |col_name, idx| {
                if (std.mem.eql(u8, col_name, prop_name)) {
                    return env.values[idx];
                }
            }

            // Try qualified name (e.g., "i.price") if target is an identifier
            if (member.target.* == .Ident) {
                const target_name = member.target.Ident.orig;
                for (env.names, 0..) |col_name, idx| {
                    // Check if column matches "target.property" pattern
                    if (col_name.len == target_name.len + 1 + prop_name.len) {
                        if (std.mem.startsWith(u8, col_name, target_name) and
                            col_name[target_name.len] == '.' and
                            std.mem.endsWith(u8, col_name, prop_name))
                        {
                            return env.values[idx];
                        }
                    }
                }
            }

            // Fall back to normal evaluation
            return eval.evalExpr(allocator, expr, env);
        },
        .Binary => |b| {
            // For binary expressions, evaluate both sides with member resolution.
            // SONNY-3189: the left-deep chain `((a op b) op c) ...` with a
            // loop (this runs in the sort comparator): down to `a`, then each
            // link on the way back up, left operand before right as before.
            const Link = struct { op: ast.BinOp, right: *const ast.Expr };
            var sfa = std.heap.stackFallback(64 * @sizeOf(Link), std.heap.smp_allocator);
            const la = sfa.get();
            var links: std.ArrayList(Link) = .empty;
            defer links.deinit(la);
            try links.append(la, .{ .op = b.op, .right = b.right });
            var leaf: *const ast.Expr = b.left;
            while (leaf.* == .Binary) : (leaf = leaf.Binary.left) {
                try links.append(la, .{ .op = leaf.Binary.op, .right = leaf.Binary.right });
            }
            var acc = try evalOrderByExpr(allocator, leaf.*, env);
            var i = links.items.len;
            while (i > 0) {
                i -= 1;
                const right_val = try evalOrderByExpr(allocator, links.items[i].right.*, env);
                // A new value, then `acc`: the result is not written over
                // the operand it is computed from.
                const next = try eval.evalBinary(allocator, links.items[i].op, acc, right_val);
                acc = next;
            }
            return acc;
        },
        .Unary => |u| {
            // SONNY-3189: a unary chain is bounded by the parser's nesting
            // limit (128); it recurses.
            const val = try evalOrderByExpr(allocator, u.expr.*, env);
            return switch (u.op) {
                .Not => .{ .Bool = !value_types.truthy(val) },
                .Neg => switch (val) {
                    .Int => |i| .{ .Int = -i },
                    .Decimal => |d| .{ .Decimal = .{ .coeff = -d.coeff, .scale = d.scale, .orig_scale = d.orig_scale } },
                    else => error.TypeMismatch,
                },
                .Pos => switch (val) {
                    .Int, .Decimal => val,
                    else => error.TypeMismatch,
                },
            };
        },
        else => {
            // For other expressions, use standard evaluation
            return eval.evalExpr(allocator, expr, env);
        },
    }
}

// CANARY: REQ=REQ-GQL-ORDERBY-EXPR-MATCH-001; FEATURE="OrderByExpressionMatch"; ASPECT=ExpressionEquality; STATUS=TESTED; TEST=geodetestlab/specs/order_by_sorting_comprehensive.yml; OWNER=execution; UPDATED=2025-12-28
// D05 Fix: Compare two AST expressions for semantic equivalence
// Used to match ORDER BY expressions against RETURN expressions when columns are aliased
fn exprsEqual(a_root: ast.Expr, b_root: ast.Expr) bool {
    // SONNY-3189: the left operand, the member target, the unary operand and
    // the callee are compared with a loop; right operands and arguments
    // recurse (nesting bounds them).
    var a: *const ast.Expr = &a_root;
    var b: *const ast.Expr = &b_root;
    while (true) {
        // Check if the active union tags match
        if (@intFromEnum(a.*) != @intFromEnum(b.*)) return false;

        switch (a.*) {
            .Ident => |a_id| {
                const b_id = b.Ident;
                return std.mem.eql(u8, a_id.orig, b_id.orig);
            },
            .Member => |a_mem| {
                const b_mem = b.Member;
                if (!std.mem.eql(u8, a_mem.field, b_mem.field)) return false;
                a = a_mem.target;
                b = b_mem.target;
            },
            .Int => |a_int| return a_int == b.Int,
            .String => |a_str| return std.mem.eql(u8, a_str, b.String),
            .Bool => |a_bool| return a_bool == b.Bool,
            .Binary => |a_bin| {
                const b_bin = b.Binary;
                if (a_bin.op != b_bin.op) return false;
                if (!exprsEqual(a_bin.right.*, b_bin.right.*)) return false;
                a = a_bin.left;
                b = b_bin.left;
            },
            .Unary => |a_un| {
                const b_un = b.Unary;
                if (a_un.op != b_un.op) return false;
                a = a_un.expr;
                b = b_un.expr;
            },
            .Call => |a_call| {
                const b_call = b.Call;
                // Compare callee expressions (typically Ident for function name)
                if (a_call.args.len != b_call.args.len) return false;
                for (a_call.args, b_call.args) |a_arg, b_arg| {
                    if (!exprsEqual(a_arg.*, b_arg.*)) return false;
                }
                a = a_call.callee;
                b = b_call.callee;
            },
            else => return false, // Complex expressions - conservative non-match
        }
    }
}

// CANARY: REQ=REQ-GQL-ORDERBY-RETURN-MATCH-001; FEATURE="OrderByReturnMatch"; ASPECT=ColumnIndexLookup; STATUS=TESTED; TEST=geodetestlab/specs/order_by_sorting_comprehensive.yml; OWNER=execution; UPDATED=2025-12-28
// D05 Fix: Find the column index for an ORDER BY expression by matching against RETURN expressions
// Returns the column index if the ORDER BY expression matches a RETURN item expression
fn findColumnIndexByExpression(order_expr: ast.Expr, return_items: []const ast.ReturnItem) ?usize {
    for (return_items, 0..) |item, idx| {
        if (exprsEqual(order_expr, item.expr)) {
            return idx;
        }
    }
    return null;
}

// CANARY: REQ=REQ-EXEC-REFACTOR-009; FEATURE="FileModularization"; ASPECT=ReturnAndSorting; STATUS=EXEMPT; OWNER=refactoring; UPDATED=2025-10-17
// D05 Fix: Extended sortRows that accepts optional RETURN items for expression matching
pub fn sortRowsEx(allocator: std.mem.Allocator, result: *ExecutionResult, order: ast.OrderBy, return_items: ?[]const ast.ReturnItem) !void {
    // Check if we're using ordinals (need to add flag) - do this before early return
    var uses_ordinal = false;
    for (order.keys) |key| {
        if (key.expr == .Int) {
            uses_ordinal = true;
            break;
        }
    }
    if (uses_ordinal) {
        // Duplicate flag if result owns memory, otherwise string literal is fine
        const flag = if (result.owns_value_memory) try allocator.dupe(u8, "E:OrdinalSortKey") else "E:OrdinalSortKey";
        try result.flags.append(allocator, flag);
    }

    // One row needs no sorting, but its keys are still evaluated: a key that
    // fails, fails the statement.
    if (result.rows.len == 0) return;

    // Use efficient O(n log n) heap sort with comparison context
    const SortContext = struct {
        allocator: std.mem.Allocator,
        order: ast.OrderBy,
        columns: []const []const u8,
        return_items: ?[]const ast.ReturnItem,
        /// SONNY-2811: the first error evaluating a key. The comparator
        /// cannot return it; the sort is failed with it afterwards.
        key_error: *?anyerror,

        /// `keys_a` and `keys_b`: two rows' values of the ORDER BY keys.
        fn compare(ctx: @This(), keys_a: []const Value, keys_b: []const Value) bool {
            return rowPrecedes(ctx.order.keys, keys_a, keys_b);
        }

        /// SONNY-2811: a key that fails to evaluate (a 22003 overflow, a
        /// type error) fails the statement; it was sorted as NULL, so the
        /// error was hidden and the rows came back in no order.
        fn evalKey(ctx: @This(), expr: ast.Expr, env: Env) Value {
            return evalOrderByExpr(ctx.allocator, expr, env) catch |err| {
                if (ctx.key_error.* == null) ctx.key_error.* = err;
                return .{ .Null = {} };
            };
        }

        fn getValueForKey(ctx: @This(), key: ast.OrderBy.OrderKey, row: []Value) Value {
            if (key.expr == .Int) {
                // GAP-0904: a non-positive ordinal (ORDER BY 0) underflowed the
                // usize cast and panicked. Treat it like the pre-existing
                // out-of-range-high policy: sort as a NULL key.
                if (key.expr.Int < 1) return .{ .Null = {} };
                const col_idx = @as(usize, @intCast(key.expr.Int - 1));
                if (col_idx < row.len) return row[col_idx];
                return .{ .Null = {} };
            } else if (key.expr == .Ident) {
                const col_name = key.expr.Ident.orig;
                for (ctx.columns, 0..) |result_col, idx| {
                    if (std.mem.eql(u8, result_col, col_name)) {
                        return row[idx];
                    }
                }
                if (ctx.return_items) |items| {
                    if (findColumnIndexByExpression(key.expr, items)) |idx| {
                        return row[idx];
                    }
                }
                return .{ .Null = {} };
            } else if (key.expr == .Member) {
                const member = key.expr.Member;
                const prop_name = member.field;
                for (ctx.columns, 0..) |result_col, idx| {
                    if (std.mem.eql(u8, result_col, prop_name)) {
                        return row[idx];
                    }
                }
                if (member.target.* == .Ident) {
                    const target_name = member.target.Ident.orig;
                    for (ctx.columns, 0..) |result_col, idx| {
                        if (result_col.len == target_name.len + 1 + prop_name.len) {
                            if (std.mem.startsWith(u8, result_col, target_name) and
                                result_col[target_name.len] == '.' and
                                std.mem.endsWith(u8, result_col, prop_name))
                            {
                                return row[idx];
                            }
                        }
                    }
                }
                if (ctx.return_items) |items| {
                    if (findColumnIndexByExpression(key.expr, items)) |idx| {
                        return row[idx];
                    }
                }
                const env = Env{
                    .names = ctx.columns,
                    .values = row,
                    .allocator = ctx.allocator,
                };
                return ctx.evalKey(key.expr, env);
            } else {
                if (ctx.return_items) |items| {
                    if (findColumnIndexByExpression(key.expr, items)) |idx| {
                        return row[idx];
                    }
                }
                const env = Env{
                    .names = ctx.columns,
                    .values = row,
                    .allocator = ctx.allocator,
                };
                return ctx.evalKey(key.expr, env);
            }
        }
    };

    // SONNY-6449, SONNY-6450 item 5: each key is evaluated once per row,
    // before the sort, on an arena of the sort's own, freed after it. The
    // comparator evaluated both rows' computed keys at every comparison
    // (`ORDER BY upper(n.s)`, `ORDER BY n.s || 'x'`) and freed none of them:
    // a leak per comparison. The rows are permuted as the heap sort of the
    // rows themselves permuted them.
    var key_arena = std.heap.ArenaAllocator.init(allocator);
    defer key_arena.deinit();
    var key_error: ?anyerror = null;
    const ctx = SortContext{
        .allocator = key_arena.allocator(),
        .order = order,
        .columns = result.columns,
        .return_items = return_items,
        .key_error = &key_error,
    };

    const width = order.keys.len;
    const key_values = try allocator.alloc(Value, result.rows.len * width);
    defer allocator.free(key_values);
    for (result.rows, 0..) |row, r| {
        try execution.checkBudgets();
        for (order.keys, key_values[r * width ..][0..width]) |key, *value| value.* = ctx.getValueForKey(key, row);
    }
    if (key_error) |err| return err;

    const IndexOrder = struct {
        sort: SortContext,
        keys: []const Value,
        width: usize,

        fn lessThan(self: @This(), a: usize, b: usize) bool {
            return self.sort.compare(self.keys[a * self.width ..][0..self.width], self.keys[b * self.width ..][0..self.width]);
        }
    };
    const permutation = try allocator.alloc(usize, result.rows.len);
    defer allocator.free(permutation);
    for (permutation, 0..) |*p, i| p.* = i;
    std.sort.heap(usize, permutation, IndexOrder{ .sort = ctx, .keys = key_values, .width = width }, IndexOrder.lessThan);
    const sorted = try allocator.alloc([]Value, result.rows.len);
    defer allocator.free(sorted);
    for (permutation, sorted) |i, *row| row.* = result.rows[i];
    @memcpy(result.rows, sorted);
}

// CANARY: REQ=REQ-GQL-ORDERBY-WRAPPER-001; FEATURE="OrderBySortRowsWrapper"; ASPECT=BackwardsCompatibility; STATUS=TESTED; TEST=geodetestlab/specs/order_by_sorting_comprehensive.yml; OWNER=execution; UPDATED=2025-12-28
// D05 Fix: Wrapper function for backwards compatibility - calls sortRowsEx with null return items
pub fn sortRows(allocator: std.mem.Allocator, result: *ExecutionResult, order: ast.OrderBy) !void {
    return sortRowsEx(allocator, result, order, null);
}

fn compareValues(a: Value, b: Value) i8 {
    return compareValuesWithNullsPolicy(a, b, .default);
}

// CANARY: REQ=REQ-SONNY-2675-TYPED-ORDERING; FEATURE="ValueOrdering"; ASPECT=NumericTextTemporal; STATUS=TESTED; TEST=tests/test_sonny2675_aggregate_semantics.zig; OWNER=execution; UPDATED=2026-09-25
// CANARY: REQ=REQ-AUDIT-NULL-ORDERING; FEATURE="OrderBy"; ASPECT=OneDefaultForWithAndReturn; STATUS=TESTED; TEST=tests/test_audit_unwind_removed.zig; OWNER=engine; UPDATED=2026-12-24
/// Whether the row with the ORDER BY key values `a` comes before the one with
/// `b`, for every sort. A null goes where NULLS FIRST or NULLS LAST puts it,
/// with ASC and DESC alike; without either it goes first (ISO/IEC 39075:2024
/// 16.17 GR 1, SR 6: one implementation-defined default, whatever the context).
pub fn rowPrecedes(keys: []const ast.OrderBy.OrderKey, a: []const Value, b: []const Value) bool {
    for (keys, a, b) |key, val_a, val_b| {
        const a_is_null = val_a == .Null;
        if (a_is_null and val_b == .Null) continue;
        if (a_is_null or val_b == .Null) return a_is_null == (key.nulls != .last);
        const cmp = compareValuesWithNullsPolicy(val_a, val_b, key.nulls);
        if (cmp != 0) return if (key.desc) cmp > 0 else cmp < 0;
    }
    return false;
}

/// The order of two values: ORDER BY's, min's and max's. Returns -1, 0 or 1.
///
/// NULL sorts per `nulls`. Numbers compare by their exact value across their
/// types (NaN after every number); strings compare by bytes across Str, Text,
/// Char and Varchar; dates, times, timestamps and intervals compare with
/// their own type (an interval by months, then by its day-to-second length);
/// booleans false < true; nodes and edges by id. Values of different kinds
/// order by kind (`getTypeOrder`). The numbers, intervals and zoned times
/// are value_order.zig's, which GROUP BY and DISTINCT keys share: two values
/// compare equal exactly when their keys are equal.
///
/// SONNY-2675: numbers other than Int and Decimal, and every temporal value,
/// used to fall through to the kind order, which ranked them all equal, so
/// `max(n.d)` over doubles or dates returned the group's first value.
pub fn compareValuesWithNullsPolicy(a: Value, b: Value, nulls: ast.OrderBy.NullsPolicy) i8 {
    // Handle nulls based on policy
    if (a == .Null and b == .Null) return 0;
    if (a == .Null) {
        return switch (nulls) {
            .default, .first => -1,
            .last => 1,
        };
    }
    if (b == .Null) {
        return switch (nulls) {
            .default, .first => 1,
            .last => -1,
        };
    }

    if (numberOf(a)) |na| {
        if (numberOf(b)) |nb| return compareNumbers(na, nb);
    }
    if (textOf(a)) |ta| {
        // SONNY-3055: by their NFC forms, as `<` and `=` order them.
        if (textOf(b)) |tb| return orderToI8(canonical_string.orderNoAlloc(ta, tb));
    }
    if (std.meta.activeTag(a) == std.meta.activeTag(b)) {
        switch (a) {
            .Bool => |x| return if (x == b.Bool) 0 else if (x) 1 else -1,
            .Date => |x| return cmpOrdered(i32, x.days_since_epoch, b.Date.days_since_epoch),
            .Time => |x| return cmpOrdered(i64, x.micros_since_midnight, b.Time.micros_since_midnight),
            .TimeTZ => |x| return cmpOrdered(i128, value_order.timeTzUtcMicros(x), value_order.timeTzUtcMicros(b.TimeTZ)),
            .Timestamp => |x| return cmpOrdered(i64, x.micros_since_epoch, b.Timestamp.micros_since_epoch),
            .TimestampTZ => |x| return cmpOrdered(i64, x.micros_since_epoch_utc, b.TimestampTZ.micros_since_epoch_utc),
            .Interval => |x| return value_order.compareIntervals(x, b.Interval),
            .Node => |x| return cmpOrdered(u64, x.id, b.Node.id),
            .Edge => |x| return cmpOrdered(u64, x.id, b.Edge.id),
            .UUID => |x| return orderToI8(std.mem.order(u8, &x.bytes, &b.UUID.bytes)),
            .Bytea => |x| return orderToI8(std.mem.order(u8, x, b.Bytea)),
            else => {},
        }
    }

    // Different kinds - define an arbitrary but consistent order
    const type_order_a = getTypeOrder(a);
    const type_order_b = getTypeOrder(b);
    if (type_order_a < type_order_b) return -1;
    if (type_order_a > type_order_b) return 1;
    return 0;
}

fn orderToI8(order: std.math.Order) i8 {
    return switch (order) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

fn cmpOrdered(comptime T: type, a: T, b: T) i8 {
    if (a < b) return -1;
    if (a > b) return 1;
    return 0;
}

const Number = value_order.Number;
const numberOf = value_order.numberOf;

// CANARY: REQ=REQ-GQL-ORDERBY-DECIMAL-001; FEATURE="OrderByDecimalComparison"; ASPECT=DecimalSort; STATUS=TESTED; TEST=geodetestlab/specs/order_by_sorting_comprehensive.yml; OWNER=execution; UPDATED=2025-12-26
/// Decimals (and integers, and a decimal against an integer) compare exactly
/// at a common scale, as ORDER BY on aggregate results like avg() needs; a
/// double against them compares exactly too (value_order.zig, SONNY-2675).
fn compareNumbers(a: Number, b: Number) i8 {
    return value_order.compareNumbers(a, b);
}

fn textOf(v: Value) ?[]const u8 {
    return switch (v) {
        .Str => |t| t,
        .Text => |t| t,
        .Char => |c| c.data,
        .Varchar => |c| c.data,
        else => null,
    };
}

fn getTypeOrder(v: Value) u8 {
    return switch (v) {
        .Null => 0,
        .Bool => 1,
        .Int, .SmallInt, .BigInt, .Decimal, .Real, .Double => 2,
        .Str, .Text, .Char, .Varchar => 4,
        .List => 5,
        .Node => 6,
        .Edge => 7,
        .Map => 8,
        .ExtValue => 9,
        .Path => 10,
        .Date => 12,
        .Time => 13,
        .TimeTZ => 14,
        .Timestamp => 15,
        .TimestampTZ => 16,
        .Interval => 17,
        .UUID => 11,
        .Bytea => 18,
        // One rank each: types that share one must compare with each other.
        .Json => 19,
        .Jsonb => 20,
        .Xml => 21,
        .Url => 22,
        .Domain => 23,
        .Enum => 24,
        .BitString => 25,
        .VarBit => 26,
        .IntRange => 27,
    };
}

// CANARY: REQ=REQ-GQL-AGG-DETECT-001; FEATURE="AggregationDetection"; ASPECT=RecursiveCheck; STATUS=TESTED; TEST=geodetestlab/specs/geode_functions_comprehensive.yml; OWNER=execution; UPDATED=2025-12-26
// CANARY: REQ=REQ-SONNY-3189-CHAIN-WALKERS; FEATURE="QueryAnalysis"; ASPECT=IterativeWalkers; STATUS=TESTED; TEST=tests/test_sonny3181_expr_chain_cap.zig; OWNER=execution; UPDATED=2026-09-27
// CANARY: REQ=REQ-SONNY-2696-AGGREGATE-DETECTION; FEATURE="AggregationDetection"; ASPECT=NestedAggregates; STATUS=TESTED; TEST=tests/test_sonny2696_aggregate_expressions.zig; OWNER=execution; UPDATED=2026-11-11
/// Whether `root` contains an aggregate call (count, countDistinct, sum, avg,
/// min, max, collect) anywhere outside a pattern or subquery, whose own
/// projection aggregates over its own rows: an item that does is computed
/// over groups.
///
/// SONNY-2696: only arithmetic operators were followed down to the call, so
/// an aggregate inside a function call, a list, a map or a CASE
/// (`toString(count(*))`, `[count(*), sum(n.i)]`) did not make its item
/// aggregating, and the item was evaluated against each input row. The walk
/// is `grouped_having.containsAggregate`, which follows every expression's
/// chains with a loop (SONNY-3189).
pub fn isAggregationExpr(root: ast.Expr) bool {
    return grouped_having.containsAggregate(root);
}

/// Whether `e` is itself a call of one of the aggregate functions (and not an
/// expression with one inside it): the item the aggregate code computes as
/// it is.
pub fn isAggregateCall(e: ast.Expr) bool {
    if (e != .Call) return false;
    const callee = e.Call.callee.*;
    if (callee != .Ident) return false;
    const func_name = callee.Ident.orig;
    return std.ascii.eqlIgnoreCase(func_name, "count") or
        std.ascii.eqlIgnoreCase(func_name, "countDistinct") or
        std.ascii.eqlIgnoreCase(func_name, "sum") or
        std.ascii.eqlIgnoreCase(func_name, "avg") or
        std.ascii.eqlIgnoreCase(func_name, "min") or
        std.ascii.eqlIgnoreCase(func_name, "max") or
        std.ascii.eqlIgnoreCase(func_name, "collect");
}

/// SONNY-3189: as `isAggregationExpr`, left operands and unary operands with
/// a loop.
pub fn isNonConstantExpr(root: ast.Expr) bool {
    var expr: *const ast.Expr = &root;
    while (true) {
        switch (expr.*) {
            .PropertyAccess => return true,
            .Ident => return true,
            .Member => return true,
            .Call => {
                // Check if it's not an aggregation function
                return !isAggregationExpr(expr.*);
            },
            .Binary => |bin| {
                if (isNonConstantExpr(bin.right.*)) return true;
                expr = bin.left;
            },
            .Unary => |un| expr = un.expr,
            // Constants are not non-constant
            .Int, .String, .Bool, .Null, .Decimal => return false,
            else => return true,
        }
    }
}

// CANARY: REQ=REQ-EXEC-RESULT-OWNERSHIP-001; FEATURE="ExecutionResultOwnership"; ASPECT=ReturnProjection; STATUS=TESTED; TEST=tests/test_gap0535_result_ownership.zig; OWNER=execution; UPDATED=2026-06-11
// GAP-0535: bare-RETURN projection results fully own their row values
// (owns_value_memory = true) so ExecutionResult.deinit is leak-free under a
// strict allocator. See ensureOwnedProjectionValue for the ownership rules.
pub fn executeReturnClauseWithEnv(allocator: std.mem.Allocator, ret: ast.ReturnClause, env: Env) !ExecutionResult {
    const items = ret.items;

    // Handle RETURN * - expand to all bound variables
    if (items.len == 1 and items[0].expr == .Ident and std.mem.eql(u8, items[0].expr.Ident.orig, "*")) {
        // Return all variables from the environment
        const total_vars = env.names.len + env.param_names.len;
        var columns = try allocator.alloc([]const u8, total_vars);
        var row = try allocator.alloc(Value, total_vars);

        var idx: usize = 0;
        // Add regular environment variables (GAP-0535: duplicated — env values
        // are borrowed from the caller, the result must own its memory)
        for (env.names, 0..) |name, i| {
            columns[idx] = try allocator.dupe(u8, name);
            row[idx] = try value_utilities.duplicateValue(allocator, env.values[i]);
            idx += 1;
        }
        // Add parameter variables
        for (env.param_names, 0..) |name, i| {
            columns[idx] = try allocator.dupe(u8, name);
            row[idx] = try value_utilities.duplicateValue(allocator, env.param_values[i]);
            idx += 1;
        }

        var rows = try allocator.alloc([]Value, 1);
        rows[0] = row;

        return ExecutionResult{
            .columns = columns,
            .rows = rows,
            .flags = blk: {
                const list = std.ArrayList([]const u8).empty;
                break :blk list;
            },
            .owns_value_memory = true,
        };
    }

    // Collect column names (with disambiguation for duplicates)
    const columns = try generateUniqueColumnNames(allocator, items);
    // SONNY-6483: an item that fails frees what was built.
    errdefer {
        for (columns) |c| allocator.free(c);
        allocator.free(columns);
    }

    // Evaluate expressions with provided environment (GAP-0535: each value is
    // adopted or duplicated so the result fully owns its row memory)
    // SONNY-6449: evaluated on the statement's scratch arena, then copied
    // (`value_utilities.lentAllocator`).
    const lent = value_utilities.lentAllocator(allocator);
    const row = try allocator.alloc(Value, items.len);
    var filled: usize = 0;
    errdefer {
        for (row[0..filled]) |v| value_utilities.freeValue(allocator, v);
        allocator.free(row);
    }
    for (items, 0..) |item, i| {
        const evaluated = try eval.evalExpr(lent, item.expr, env);
        row[i] = try value_utilities.ensureOwnedProjectionValue(allocator, item.expr, evaluated);
        filled += 1;
    }

    var rows = try allocator.alloc([]Value, 1);
    rows[0] = row;

    return ExecutionResult{
        .columns = columns,
        .rows = rows,
        .flags = blk: {
            const list = std.ArrayList([]const u8).empty;
            break :blk list;
        },
        .owns_value_memory = true,
    };
}

fn executeReturnClause(allocator: std.mem.Allocator, ret: ast.ReturnClause) !ExecutionResult {
    return executeReturnClauseWithContext(allocator, ret, .{});
}

fn executeReturnClauseWithContext(allocator: std.mem.Allocator, ret: ast.ReturnClause, context: ExecutionContext) !ExecutionResult {
    return executeReturnClauseWithParams(allocator, ret, context, &.{}, &.{});
}

pub fn executeReturnClauseWithParams(allocator: std.mem.Allocator, ret: ast.ReturnClause, context: ExecutionContext, param_names: []const []const u8, param_values: []const Value) !ExecutionResult {
    // Build environment with authentication context
    var names_list = std.ArrayList([]const u8).empty;
    defer names_list.deinit(allocator);
    var values_list = std.ArrayList(Value).empty;
    defer values_list.deinit(allocator);

    // Add token user to environment if authenticated
    if (context.token != null) {
        try names_list.append(allocator, "__token_user__");
        try values_list.append(allocator, Value{ .Str = context.user orelse "authenticated_user" });
    }

    const env = Env{
        .names = names_list.items,
        .values = values_list.items,
        .param_names = param_names,
        .param_values = param_values,
        .allocator = allocator,
    };
    return executeReturnClauseWithEnv(allocator, ret, env);
}

// Execute SESSION SET statement
fn executeSessionSet(allocator: std.mem.Allocator, ss: ast.SessionSetStatement) !ExecutionResult {
    _ = ss; // Accept the statement but no-op for now

    // Return empty result indicating success
    return ExecutionResult{
        .columns = try allocator.alloc([]const u8, 0),
        .rows = try allocator.alloc([]Value, 0),
        .flags = std.ArrayList([]const u8).empty,
    };
}

// ============================================================================
// Unit Tests for D05 Fix: ORDER BY Expression Matching
// ============================================================================

test "D05: exprsEqual - Ident expressions" {
    const id1 = ast.Expr{ .Ident = .{ .orig = "name", .cnf = "name" } };
    const id2 = ast.Expr{ .Ident = .{ .orig = "name", .cnf = "name" } };
    const id3 = ast.Expr{ .Ident = .{ .orig = "other", .cnf = "other" } };

    try std.testing.expect(exprsEqual(id1, id2));
    try std.testing.expect(!exprsEqual(id1, id3));
}

test "D05: exprsEqual - Member expressions" {
    const allocator = std.testing.allocator;

    // Create n.name Member expression
    const target1 = try allocator.create(ast.Expr);
    target1.* = ast.Expr{ .Ident = .{ .orig = "n", .cnf = "n" } };
    defer allocator.destroy(target1);

    const member1 = ast.Expr{ .Member = .{ .target = target1, .field = "name" } };

    // Create identical n.name
    const target2 = try allocator.create(ast.Expr);
    target2.* = ast.Expr{ .Ident = .{ .orig = "n", .cnf = "n" } };
    defer allocator.destroy(target2);

    const member2 = ast.Expr{ .Member = .{ .target = target2, .field = "name" } };

    // Create different n.age
    const target3 = try allocator.create(ast.Expr);
    target3.* = ast.Expr{ .Ident = .{ .orig = "n", .cnf = "n" } };
    defer allocator.destroy(target3);

    const member3 = ast.Expr{ .Member = .{ .target = target3, .field = "age" } };

    try std.testing.expect(exprsEqual(member1, member2));
    try std.testing.expect(!exprsEqual(member1, member3));
}

test "D05: exprsEqual - Int expressions" {
    const int1 = ast.Expr{ .Int = 42 };
    const int2 = ast.Expr{ .Int = 42 };
    const int3 = ast.Expr{ .Int = 100 };

    try std.testing.expect(exprsEqual(int1, int2));
    try std.testing.expect(!exprsEqual(int1, int3));
}

test "D05: exprsEqual - different types" {
    const int_expr = ast.Expr{ .Int = 42 };
    const id_expr = ast.Expr{ .Ident = .{ .orig = "x", .cnf = "x" } };

    try std.testing.expect(!exprsEqual(int_expr, id_expr));
}

test "D05: findColumnIndexByExpression - finds matching expression" {
    const allocator = std.testing.allocator;

    // Create ORDER BY expression: n.name
    const order_target = try allocator.create(ast.Expr);
    order_target.* = ast.Expr{ .Ident = .{ .orig = "n", .cnf = "n" } };
    defer allocator.destroy(order_target);

    const order_expr = ast.Expr{ .Member = .{ .target = order_target, .field = "name" } };

    // Create RETURN items: [n.name AS persons, n.age AS age]
    const return_target1 = try allocator.create(ast.Expr);
    return_target1.* = ast.Expr{ .Ident = .{ .orig = "n", .cnf = "n" } };
    defer allocator.destroy(return_target1);

    const return_target2 = try allocator.create(ast.Expr);
    return_target2.* = ast.Expr{ .Ident = .{ .orig = "n", .cnf = "n" } };
    defer allocator.destroy(return_target2);

    const return_items = [_]ast.ReturnItem{
        .{ .expr = ast.Expr{ .Member = .{ .target = return_target1, .field = "name" } }, .alias = "persons" },
        .{ .expr = ast.Expr{ .Member = .{ .target = return_target2, .field = "age" } }, .alias = "age" },
    };

    // Find n.name in RETURN items - should be index 0
    const result = findColumnIndexByExpression(order_expr, &return_items);
    try std.testing.expect(result != null);
    try std.testing.expectEqual(@as(usize, 0), result.?);
}

test "D05: findColumnIndexByExpression - returns null for non-matching" {
    const allocator = std.testing.allocator;

    // Create ORDER BY expression: n.unknown
    const order_target = try allocator.create(ast.Expr);
    order_target.* = ast.Expr{ .Ident = .{ .orig = "n", .cnf = "n" } };
    defer allocator.destroy(order_target);

    const order_expr = ast.Expr{ .Member = .{ .target = order_target, .field = "unknown" } };

    // Create RETURN items: [n.name AS persons]
    const return_target = try allocator.create(ast.Expr);
    return_target.* = ast.Expr{ .Ident = .{ .orig = "n", .cnf = "n" } };
    defer allocator.destroy(return_target);

    const return_items = [_]ast.ReturnItem{
        .{ .expr = ast.Expr{ .Member = .{ .target = return_target, .field = "name" } }, .alias = "persons" },
    };

    // Should not find n.unknown
    const result = findColumnIndexByExpression(order_expr, &return_items);
    try std.testing.expect(result == null);
}

// ============================================================================
// Unit Tests for F01 Fix: NULLS LAST with DESC
// ============================================================================

test "F01: compareValuesWithNullsPolicy - NULLS LAST returns 1 for null" {
    const null_val = Value{ .Null = {} };
    const int_val = Value{ .Int = 42 };

    // With NULLS LAST, null should come after non-null (null > non-null)
    const cmp = compareValuesWithNullsPolicy(null_val, int_val, .last);
    try std.testing.expectEqual(@as(i8, 1), cmp);

    // Reverse: non-null compared to null
    const cmp2 = compareValuesWithNullsPolicy(int_val, null_val, .last);
    try std.testing.expectEqual(@as(i8, -1), cmp2);
}

test "F01: compareValuesWithNullsPolicy - NULLS FIRST returns -1 for null" {
    const null_val = Value{ .Null = {} };
    const int_val = Value{ .Int = 42 };

    // With NULLS FIRST, null should come before non-null (null < non-null)
    const cmp = compareValuesWithNullsPolicy(null_val, int_val, .first);
    try std.testing.expectEqual(@as(i8, -1), cmp);

    // Reverse: non-null compared to null
    const cmp2 = compareValuesWithNullsPolicy(int_val, null_val, .first);
    try std.testing.expectEqual(@as(i8, 1), cmp2);
}

test "F01: sortRowsEx - DESC NULLS LAST puts nulls at end" {
    const allocator = std.testing.allocator;

    // Create rows with mixed null and non-null values
    var row1 = try allocator.alloc(Value, 1);
    defer allocator.free(row1);
    row1[0] = Value{ .Null = {} };

    var row2 = try allocator.alloc(Value, 1);
    defer allocator.free(row2);
    row2[0] = Value{ .Int = 100 };

    var row3 = try allocator.alloc(Value, 1);
    defer allocator.free(row3);
    row3[0] = Value{ .Int = 50 };

    var row4 = try allocator.alloc(Value, 1);
    defer allocator.free(row4);
    row4[0] = Value{ .Null = {} };

    var rows = try allocator.alloc([]Value, 4);
    defer allocator.free(rows);
    rows[0] = row1;
    rows[1] = row2;
    rows[2] = row3;
    rows[3] = row4;

    var columns = try allocator.alloc([]const u8, 1);
    defer allocator.free(columns);
    columns[0] = "salary";

    var result = ExecutionResult{
        .columns = columns,
        .rows = rows,
        .flags = std.ArrayList([]const u8).empty,
    };

    // ORDER BY salary DESC NULLS LAST
    const order_expr = ast.Expr{ .Ident = .{ .orig = "salary", .cnf = "salary" } };
    var order_keys = try allocator.alloc(ast.OrderBy.OrderKey, 1);
    defer allocator.free(order_keys);
    order_keys[0] = .{ .expr = order_expr, .desc = true, .nulls = .last };
    const order = ast.OrderBy{ .keys = order_keys };

    try sortRowsEx(allocator, &result, order, null);

    // After sort: should be 100, 50, NULL, NULL (DESC with NULLs at end)
    try std.testing.expectEqual(@as(i64, 100), result.rows[0][0].Int);
    try std.testing.expectEqual(@as(i64, 50), result.rows[1][0].Int);
    try std.testing.expect(result.rows[2][0] == .Null);
    try std.testing.expect(result.rows[3][0] == .Null);
}

test "F01: sortRowsEx - ASC NULLS LAST also puts nulls at end" {
    const allocator = std.testing.allocator;

    var row1 = try allocator.alloc(Value, 1);
    defer allocator.free(row1);
    row1[0] = Value{ .Null = {} };

    var row2 = try allocator.alloc(Value, 1);
    defer allocator.free(row2);
    row2[0] = Value{ .Int = 100 };

    var row3 = try allocator.alloc(Value, 1);
    defer allocator.free(row3);
    row3[0] = Value{ .Int = 50 };

    var rows = try allocator.alloc([]Value, 3);
    defer allocator.free(rows);
    rows[0] = row1;
    rows[1] = row2;
    rows[2] = row3;

    var columns = try allocator.alloc([]const u8, 1);
    defer allocator.free(columns);
    columns[0] = "salary";

    var result = ExecutionResult{
        .columns = columns,
        .rows = rows,
        .flags = std.ArrayList([]const u8).empty,
    };

    // ORDER BY salary ASC NULLS LAST
    const order_expr = ast.Expr{ .Ident = .{ .orig = "salary", .cnf = "salary" } };
    var order_keys = try allocator.alloc(ast.OrderBy.OrderKey, 1);
    defer allocator.free(order_keys);
    order_keys[0] = .{ .expr = order_expr, .desc = false, .nulls = .last };
    const order = ast.OrderBy{ .keys = order_keys };

    try sortRowsEx(allocator, &result, order, null);

    // After sort: should be 50, 100, NULL (ASC with NULL at end)
    try std.testing.expectEqual(@as(i64, 50), result.rows[0][0].Int);
    try std.testing.expectEqual(@as(i64, 100), result.rows[1][0].Int);
    try std.testing.expect(result.rows[2][0] == .Null);
}

test "F01: sortRowsEx - DESC NULLS FIRST puts nulls at beginning" {
    const allocator = std.testing.allocator;

    var row1 = try allocator.alloc(Value, 1);
    defer allocator.free(row1);
    row1[0] = Value{ .Int = 100 };

    var row2 = try allocator.alloc(Value, 1);
    defer allocator.free(row2);
    row2[0] = Value{ .Null = {} };

    var row3 = try allocator.alloc(Value, 1);
    defer allocator.free(row3);
    row3[0] = Value{ .Int = 50 };

    var rows = try allocator.alloc([]Value, 3);
    defer allocator.free(rows);
    rows[0] = row1;
    rows[1] = row2;
    rows[2] = row3;

    var columns = try allocator.alloc([]const u8, 1);
    defer allocator.free(columns);
    columns[0] = "salary";

    var result = ExecutionResult{
        .columns = columns,
        .rows = rows,
        .flags = std.ArrayList([]const u8).empty,
    };

    // ORDER BY salary DESC NULLS FIRST
    const order_expr = ast.Expr{ .Ident = .{ .orig = "salary", .cnf = "salary" } };
    var order_keys = try allocator.alloc(ast.OrderBy.OrderKey, 1);
    defer allocator.free(order_keys);
    order_keys[0] = .{ .expr = order_expr, .desc = true, .nulls = .first };
    const order = ast.OrderBy{ .keys = order_keys };

    try sortRowsEx(allocator, &result, order, null);

    // After sort: should be NULL, 100, 50 (DESC with NULL at beginning)
    try std.testing.expect(result.rows[0][0] == .Null);
    try std.testing.expectEqual(@as(i64, 100), result.rows[1][0].Int);
    try std.testing.expectEqual(@as(i64, 50), result.rows[2][0].Int);
}
