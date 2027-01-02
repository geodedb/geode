const std = @import("std");
const set_operations = @import("set_operations.zig");
const ast = @import("../gql/ast.zig");
const eval = @import("../eval.zig");
const graph_store = @import("../graph_store.zig");
const value_types = @import("../value_types.zig");
const distinct_set = @import("distinct_set.zig");
// GAP (write-path OOM, 2026-07-04): working-set budget for the legacy
// write-carrying MATCH executor (env GEODE_WRITE_EXECUTOR_BUDGET_MB).
const write_budget = @import("../write_budget.zig");
// GAP-ENT-0044/0045 (T5): read-executor working-set budget + cancel-on-
// disconnect (env GEODE_READ_EXECUTOR_BUDGET_MB).
const read_budget = @import("../read_budget.zig");
const read_shape = @import("read_shape.zig");
const order_key_columns = @import("order_key_columns.zig");
const row_region = @import("row_region.zig");
const RowRegion = row_region.RowRegion;

const logging = @import("logging");
const qe_log = logging.scoped("execution");
const Attr = logging.Attr;

const execution = @import("../execution.zig");
const value_utilities = @import("value_utilities.zig");
const query_arena = @import("../server/query_arena.zig");
const ExecutionResult = execution.ExecutionResult;
const ExecutionContext = execution.ExecutionContext;
const Binding = execution.Binding;

// Import helper functions used by query execution
const executeMatchQuery = execution.executeMatchQuery;
const executeMatchQueryWithParams = execution.executeMatchQueryWithParams;
const executeMatchQueryImpl = execution.executeMatchQueryImpl;
const executeMultiNodeMatch = execution.executeMultiNodeMatch;
const executeMatchCreateQuery = execution.executeMatchCreateQuery;
const executeMatchCallQuery = execution.executeMatchCallQuery;
const executeCreateQuery = execution.executeCreateQuery;
const executeForWithBindings = execution.executeForWithBindings;
const executeWithClause = execution.executeWithClause;
const executeReturnClauseWithNodes = execution.executeReturnClauseWithNodes;
const executeReturnClauseWithParams = execution.executeReturnClauseWithParams;
const validateGroupBy = execution.validateGroupBy;
const sortRows = execution.sortRows;
const isAggregationExpr = execution.isAggregationExpr;
// GAP-0739 (2026-04-16): evaluateAggregation removed as unsafe dead code.
const allocateColumnStrings = execution.allocateColumnStrings;

// Import for unique column name generation
const match_operations = @import("match_operations.zig");
const planned_read_runtime = @import("planned_read_runtime.zig");
const return_and_sorting = @import("return_and_sorting.zig");
// GAP-0840: shared strict-tenancy decision (opt-in rejection of unscoped reads).
const tenancy = @import("tenancy.zig");
// SONNY-3040: whether a chained part writes.
const query_traits = @import("../query/query_traits.zig");
// SONNY-3139: the executor each part goes to, which the write-shape validator
// checked before the statement ran.
const write_shape = @import("write_shape.zig");
const statement_handlers = @import("statement_handlers.zig");
const result_utils = @import("result_utils.zig");
const generateUniqueColumnNames = match_operations.generateUniqueColumnNames;
const freeColumnNames = match_operations.freeColumnNames;

// Local type aliases
const Value = value_types.Value;
const Env = value_types.Env;

/// Maximum number of recursive-term iterations for a `WITH RECURSIVE` CTE
/// fixpoint loop. Acts as the cycle/runaway guard: the recursive term sees only
/// the previous iteration's NEW rows (the delta working set), and the loop stops
/// once the working set is empty or this cap is reached, whichever comes first.
/// Referenced by docs/GQL_COMPLIANCE.md and docs/KNOWN_TEST_ISSUES.md by name so
/// the documented bound and the code cannot silently drift.
const RECURSIVE_CTE_MAX_ITERATIONS: u32 = 100;

/// Resolve a LIMIT or OFFSET value that may come from a literal or a $param reference.
/// Returns the resolved usize value, or null if neither literal nor param is set.
fn resolveLimitParam(literal: ?usize, param_name: ?[]const u8, param_names: []const []const u8, param_values: []const Value) ?usize {
    if (literal) |v| return v;
    if (param_name) |name| {
        for (param_names, param_values) |pn, pv| {
            if (std.mem.eql(u8, pn, name)) {
                return switch (pv) {
                    .Int => |i| if (i >= 0) @as(usize, @intCast(i)) else null,
                    else => null,
                };
            }
        }
    }
    return null;
}

// CANARY: REQ=REQ-SONNY-3040-CHAINED-WRITES; FEATURE="WriteStep"; ASPECT=ChainedWriteRefusal; STATUS=TESTED; TEST=tests/test_sonny3040_chained_writes.zig; OWNER=engine; UPDATED=2026-09-27
/// SONNY-3040: refuse (0A000) a chain whose parts after the first write: a
/// CREATE, MERGE, SET, REMOVE or DELETE (or a mutating procedure CALL, or a
/// FOR whose body writes) after a WITH that starts a new part. The chain
/// executor evaluates each part's MATCH, WITH, WHERE and RETURN and never its
/// writes, so `MATCH (n:G) WITH n CREATE (n)-[:T]->(:Z)` returned its rows
/// and created nothing, and `MATCH (q:Q) WITH q MATCH (q) DELETE q` deleted
/// nothing. Checked before any part runs, so a refused chain changes nothing.
fn refuseChainedWrites(q: ast.Query) error{WriteClauseNotApplied}!void {
    var part = q.next_query;
    while (part) |p| : (part = p.next_query) {
        var alone = p.*;
        alone.next_query = null;
        if (query_traits.isQueryMutating(&alone)) return error.WriteClauseNotApplied;
    }
}

// CANARY: REQ=REQ-GQL-FOR-RETURN-AGGREGATION; FEATURE="ForStatement"; ASPECT=ChainedFor; STATUS=TESTED; TEST=tests/test_for_aggregation.zig; OWNER=engine; UPDATED=2026-10-11
/// `... WITH ... FOR x IN <list> RETURN ...` (and `MATCH ... FOR`, which
/// the parser makes `MATCH ... WITH * FOR`): the FOR runs over every row of
/// the part before it, `prev`, and its RETURN projects all of the loop's rows
/// at once (`statement_handlers.executeForReturn`). Null when `next` is not
/// the last part, or is not a FOR with a RETURN. The chain ran the FOR's
/// RETURN once per row of `prev`, binding nothing from its list (`MATCH (n)
/// WITH n FOR x IN n.list RETURN x` returned one NULL per node), or, with an
/// aggregate, over `prev`'s rows instead of the loop's.
///
/// SONNY-6555 item 7: a FOR whose body reads runs that body over the FOR's
/// whole table (`runReadForBody`); the chain ran the FOR part per row of
/// `prev`, binding nothing (one empty row per row of `prev`).
///
/// The part's own WITH and its WHERE (`FOR x IN .. WITH x WHERE x > 1 FOR y
/// IN ..`) run over `prev` first (`forPartInput`): they were ignored.
/// `prev` is consumed when a result is returned, and stays the caller's on an
/// error or a null.
fn forAfterPart(allocator: std.mem.Allocator, next: ast.Query, prev: *ExecutionResult, context: ExecutionContext) anyerror!?ExecutionResult {
    const fr = next.for_statement orelse return null;
    if (next.next_query != null) return null;
    // The write allowlist refuses it before anything runs.
    if (fr.body) |body| if (query_traits.isQueryMutating(body)) return error.WriteClauseNotApplied;
    if (try forPartInput(allocator, next, prev, context)) |input| {
        var staged = input;
        errdefer staged.deinit(allocator);
        var alone = next;
        alone.with_clause = null;
        alone.initial_where = null;
        const result = try forAfterPart(allocator, alone, &staged, context);
        prev.deinit(allocator);
        return result;
    }
    var result = if (fr.body) |body|
        try runReadForBody(allocator, fr.*, body, prev.columns, prev.rows, context)
    else
        try statement_handlers.executeForReturn(allocator, fr.*, prev.columns, prev.rows, context);
    // The rows may hold `prev`'s values: its graph entities go with them,
    // and values it owns stay allocated (as the chain's other paths leave
    // them). Its columns and row slices are freed. SONNY-6498: `prev` stays
    // the caller's until here (its entities were dropped when the result
    // tracked some of its own).
    adoptEntities(&result.owned_graph_entities, prev.owned_graph_entities) catch |err| {
        result.deinit(allocator);
        return err;
    };
    prev.owned_graph_entities = null;
    releasePart(allocator, prev);
    return result;
}

// CANARY: REQ=REQ-AUDIT-FOR-AFTER-WITH; FEATURE="ForStatement"; ASPECT=WithBeforeFor; STATUS=TESTED; TEST=tests/test_audit_unwind_removed.zig; OWNER=engine; UPDATED=2026-12-22
/// The rows a FOR part's WITH and the WHERE after it make of `prev`, as any
/// part's initial WITH (`initialStageThenPart`). Null when it changes nothing.
fn forPartInput(allocator: std.mem.Allocator, part: ast.Query, prev: *ExecutionResult, context: ExecutionContext) anyerror!?ExecutionResult {
    const wc = part.with_clause orelse return null;
    const star_alone = wc.items.len == 1 and isStarItem(wc.items[0]) and !wc.distinct and wc.order_by == null and
        wc.limit == null and wc.offset == null and wc.limit_param == null and wc.offset_param == null;
    if (star_alone and part.initial_where == null) return null;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    try value_utilities.ownResultValues(allocator, prev);
    var stage_q = part;
    stage_q.where_clause = part.initial_where;
    stage_q.pre_with_where = null;
    stage_q.with_where = null;
    stage_q = try expandWithStar(arena.allocator(), stage_q, prev.columns);
    var staged = try match_operations.applyWithStage(allocator, stage_q, stage_q.with_clause.?, prev, context.query_param_names, context.query_param_values);
    errdefer staged.deinit(allocator);
    try value_utilities.lendResultValues(allocator, &staged);
    return staged;
}

/// The first part after `head` that reads the whole table reaching it: a last
/// FOR or what `readsWholeTable` names.
fn laterTablePart(head: *ast.Query) ?*ast.Query {
    var part = head.next_query;
    while (part) |p| : (part = p.next_query) {
        if (readsWholeTable(p)) return p;
        if (p.next_query == null and p.for_statement != null) return p;
    }
    return null;
}

// CANARY: REQ=REQ-AUDIT-CHAIN-WHOLE-TABLE; FEATURE="LinearComposition"; ASPECT=EveryClauseApplied; STATUS=TESTED; TEST=tests/test_audit_unwind_removed.zig; OWNER=engine; UPDATED=2026-12-22
/// Whether a part runs over the whole table before it (`partOverTable`): one
/// with a clause that the run per incoming row does not apply (`read_shape`),
/// or `RETURN *`.
fn readsWholeTable(q: *const ast.Query) bool {
    // A last FOR is `forAfterPart`'s.
    if (q.for_statement != null) return q.next_query != null;
    if (write_shape.partWrites(q.*)) return false;
    if (!read_shape.covers(.per_row, q.*)) return true;
    // A sort key may read a variable of the rows that the RETURN drops.
    if (q.next_query == null and !isChainingReturn(q) and order_key_columns.mayReadUnprojected(q) and read_shape.covers(.table, q.*)) return true;
    if (!isChainingReturn(q)) for (q.ret.items) |item| if (isStarItem(item)) return true;
    return false;
}

fn isChainingReturn(q: *const ast.Query) bool {
    const wc = q.with_clause orelse return false;
    return q.ret.items.ptr == wc.items.ptr and q.ret.items.len == wc.items.len;
}

/// `part_in` over every row of `table_in` (consumed), then the rest of the
/// chain. Its clauses run in the order written, each over all the rows: the
/// WITH that starts it, a CALL { }, the pattern (read for each row,
/// `match_operations.readPatternRows`) with its WHERE, FILTER, LET and WITH,
/// the CALL of a procedure, the RETURN.
fn partOverTable(allocator: std.mem.Allocator, table_in: ExecutionResult, part_in: ast.Query, context_in: ExecutionContext) anyerror!ExecutionResult {
    var table = table_in;
    errdefer table.deinit(allocator);
    if (!read_shape.covers(.table, part_in)) return error.UnsupportedQueryShape;
    try match_operations.refuseUnappliedWrites(part_in, .{});
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var part = part_in;
    part.next_query = null;

    var context = context_in;
    if (part.let_bindings.len != 0 or part.cte_list != null) {
        var names: std.ArrayList([]const u8) = .empty;
        var values: std.ArrayList(Value) = .empty;
        try names.appendSlice(aa, context.query_param_names);
        try values.appendSlice(aa, context.query_param_values);
        try bindLetParams(aa, part.let_bindings, &context, &names, &values);
        if (part.cte_list) |list| for (list.ctes) |cte| {
            const bound = try executeCTE(allocator, cte, context, names.items, values.items);
            try names.append(aa, cte.name);
            try values.append(aa, bound);
        };
        context.query_param_names = names.items;
        context.query_param_values = values.items;
    }

    if (part.initial_with orelse if (part.is_initial_with) part.with_clause else null) |initial| {
        var stage_q = part;
        stage_q.with_clause = initial;
        if (!part.is_initial_with) {
            stage_q.group_by = null;
            stage_q.having = null;
        }
        stage_q.where_clause = part.initial_where;
        // The WHEREs before and after the part's second WITH.
        stage_q.pre_with_where = null;
        stage_q.with_where = null;
        stage_q.initial_with = null;
        try stageOverTable(allocator, aa, &table, stage_q, context);
        if (part.is_initial_with) part.with_clause = null;
    }
    part.is_initial_with = false;
    part.initial_with = null;
    part.initial_where = null;

    if (part.initial_call_subquery) |sub| {
        const input = table;
        table = no_table;
        table = try callOverTable(allocator, input, sub.*, context);
        part.initial_call_subquery = null;
    }

    const call_clause = part.call_clause;
    part.call_clause = null;
    if (part.match.chains.len != 0) {
        part = try expandWithStar(aa, part, table.columns);
        const graph = if (context.session_state) |session| session.graph else null;
        if (table.rows.len == 0) {
            // Nothing to extend: the names alone.
            const names = try partVariables(aa, part, table.columns);
            const columns = try dupeColumns(allocator, names);
            table.deinit(allocator);
            table = .{ .columns = columns, .rows = &.{}, .flags = .empty };
        } else {
            match_operations.offerOuterRows(.{ .columns = table.columns, .rows = table.rows, .detach = false });
            defer _ = match_operations.takeOuterRows();
            var read = try match_operations.readPatternRows(allocator, part, context.query_param_names, context.query_param_values, part.inline_let_bindings, graph);
            allocator.free(read.items);
            errdefer read.rows.deinit(allocator);
            try adoptEntities(&read.rows.owned_graph_entities, table.owned_graph_entities);
            table.owned_graph_entities = null;
            releasePart(allocator, &table);
            table = read.rows;
            read.rows = no_table;
        }
    } else {
        const split = part.pre_with_where != null or part.with_where != null;
        const before = if (part.with_clause == null) part.where_clause else if (split) part.pre_with_where else null;
        for ([_]?ast.Expr{ before, part.filter_clause }) |maybe| {
            if (maybe) |condition| try keepRows(allocator, &table, condition, context);
        }
        if (part.inline_let_bindings.len != 0) try extendWithLets(allocator, &table, part.inline_let_bindings, context);
        if (part.with_clause != null) try stageOverTable(allocator, aa, &table, part, context);
    }

    if (call_clause) |cc| {
        var called = try match_operations.callProcedureOverRows(allocator, cc, &table, context);
        defer called.deinit(allocator);
        // The rows outlive the procedure's results.
        try value_utilities.ownResultValues(allocator, &called.rows);
        try value_utilities.lendResultValues(allocator, &called.rows);
        table.deinit(allocator);
        table = called.rows;
        called.rows = no_table;
    }

    if (part_in.next_query) |next| {
        try value_utilities.lendResultValues(allocator, &table);
        const input = table;
        table = no_table;
        return continueChain(allocator, input, next, context);
    }
    if (isChainingReturn(&part_in)) {
        // A SELECT: its items are the WITH's.
        if (part.ret.distinct) try result_utils.applyDistinct(allocator, &table);
        if (part.order_by) |order| try sortRows(allocator, &table, order);
        try execution.applyQueryWindow(allocator, &table, try execution.queryWindow(part, context));
        return table;
    }
    part.ret.items = try spelledOutStar(aa, part.ret.items, table.columns);
    // The WITH is applied: only the RETURN's own grouping is left.
    try validateGroupBy(part.ret, part_in.returnStageGroupBy());
    // `withStageGroupBy` reads whether the part has a WITH.
    part.with_clause = part_in.with_clause;
    var projected = try match_operations.projectReturnOverRows(allocator, part, &table, context.query_param_names, context.query_param_values);
    errdefer projected.deinit(allocator);
    try execution.applyQueryWindow(allocator, &projected, try execution.queryWindow(part, context));
    table.deinit(allocator);
    table = no_table;
    return projected;
}

const no_table: ExecutionResult = .{ .columns = &.{}, .rows = &.{}, .flags = .empty };

/// `stage_q`'s WITH and the WHERE after it over all of `table`.
fn stageOverTable(allocator: std.mem.Allocator, arena: std.mem.Allocator, table: *ExecutionResult, stage_q_in: ast.Query, context: ExecutionContext) !void {
    var stage_q = stage_q_in;
    // `*` is the table's columns: the pattern's are among them.
    stage_q.match = .{ .chains = &.{} };
    stage_q.path_variable = null;
    stage_q.inline_let_bindings = &.{};
    stage_q = try expandWithStar(arena, stage_q, table.columns);
    try value_utilities.ownResultValues(allocator, table);
    const staged = try match_operations.applyWithStage(allocator, stage_q, stage_q.with_clause.?, table, context.query_param_names, context.query_param_values);
    table.deinit(allocator);
    table.* = staged;
    try value_utilities.lendResultValues(allocator, table);
}

/// The part that starts a query, over the unit table (one row, no columns:
/// ISO/IEC 39075:2024 14.1), for one that the dispatcher's executor does not
/// cover (`read_shape.dispatcherCovers`). Its LET parameters and CTEs are
/// among `names` and `values`.
fn headOverTable(allocator: std.mem.Allocator, q: ast.Query, context: ExecutionContext, names: []const []const u8, values: []const Value) anyerror!ExecutionResult {
    var part = q;
    part.let_bindings = &.{};
    part.cte_list = null;
    part.has_recursive_cte = false;
    // The statement's window is applied by who runs the query.
    part.limit = null;
    part.offset = null;
    part.limit_param = null;
    part.offset_param = null;
    var resolved = context;
    resolved.query_param_names = names;
    resolved.query_param_values = values;
    const rows = try allocator.alloc([]Value, 1);
    rows[0] = &.{};
    return partOverTable(allocator, .{ .columns = &.{}, .rows = rows, .flags = .empty }, part, resolved);
}

/// The variables in scope after `part`'s MATCH (or its WITH's names).
fn partVariables(arena: std.mem.Allocator, part: ast.Query, incoming: []const []const u8) ![]const []const u8 {
    if (part.with_clause != null) return partOutputNames(arena, part, incoming);
    var names: std.ArrayList([]const u8) = .empty;
    try appendPatternNames(arena, &names, part);
    for (part.inline_let_bindings) |b| try appendNameOnce(arena, &names, b.variable);
    for (incoming) |n| try appendNameOnce(arena, &names, n);
    return names.items;
}

/// A RETURN's items with `*` as every column. The executors' own columns start
/// with a NUL byte, which no name in a query holds.
pub fn spelledOutStar(arena: std.mem.Allocator, items: []ast.ReturnItem, columns: []const []const u8) ![]ast.ReturnItem {
    for (items) |item| {
        if (isStarItem(item)) break;
    } else return items;
    var names: std.ArrayList([]const u8) = .empty;
    for (columns) |c| if (!std.mem.startsWith(u8, c, "\x00")) try appendNameOnce(arena, &names, c);
    const out = try arena.alloc(ast.ReturnItem, names.items.len);
    for (names.items, out) |n, *item| item.* = .{ .expr = .{ .Ident = .{ .orig = n, .cnf = n } }, .alias = null };
    return out;
}

fn rowEnv(allocator: std.mem.Allocator, table: *const ExecutionResult, row: []const Value, context: *const ExecutionContext) Env {
    return .{
        .names = table.columns,
        .values = row,
        .param_names = context.query_param_names,
        .param_values = context.query_param_values,
        .allocator = allocator,
        .exec_context = @constCast(context),
    };
}

fn extendWithLets(allocator: std.mem.Allocator, table: *ExecutionResult, lets: []const ast.LetBinding, context: ExecutionContext) !void {
    for (lets) |b| {
        const columns = try allocator.alloc([]const u8, table.columns.len + 1);
        errdefer allocator.free(columns);
        const rows = try allocator.alloc([]Value, table.rows.len);
        errdefer allocator.free(rows);
        var filled: usize = 0;
        errdefer for (rows[0..filled]) |row| allocator.free(row);
        for (table.rows, rows) |row, *out| {
            const value = try eval.evalExpr(value_utilities.lentAllocator(allocator), b.value, rowEnv(allocator, table, row, &context));
            out.* = try allocator.alloc(Value, columns.len);
            @memcpy(out.*[0..row.len], row);
            out.*[row.len] = value;
            filled += 1;
        }
        columns[table.columns.len] = try allocator.dupe(u8, b.variable);
        @memcpy(columns[0..table.columns.len], table.columns);
        for (table.rows) |row| allocator.free(row);
        allocator.free(table.rows);
        allocator.free(table.columns);
        table.columns = columns;
        table.rows = rows;
    }
}

fn keepRows(allocator: std.mem.Allocator, table: *ExecutionResult, condition: ast.Expr, context: ExecutionContext) !void {
    const keep = try allocator.alloc(bool, table.rows.len);
    defer allocator.free(keep);
    var kept: usize = 0;
    for (table.rows, keep) |row, *k| {
        k.* = try row_region.holds(allocator, condition, rowEnv(allocator, table, row, &context));
        if (k.*) kept += 1;
    }
    const rows = try allocator.alloc([]Value, kept);
    var at: usize = 0;
    for (table.rows, keep) |row, k| {
        if (k) {
            rows[at] = row;
            at += 1;
        } else allocator.free(row);
    }
    allocator.free(table.rows);
    table.rows = rows;
}

// CANARY: REQ=REQ-AUDIT-FOR-CALL-SUBQUERY; FEATURE="CallSubquery"; ASPECT=PerIncomingRow; STATUS=TESTED; TEST=tests/test_audit_unwind_removed.zig; OWNER=engine; UPDATED=2026-12-22
/// `table_in` (consumed) extended by a CALL { }: its query runs for each row,
/// with the row's columns as its parameters, and each row it returns extends
/// that row.
fn callOverTable(allocator: std.mem.Allocator, table_in: ExecutionResult, sub: ast.Query, context: ExecutionContext) anyerror!ExecutionResult {
    var table = table_in;
    defer releasePart(allocator, &table);
    const names = try std.mem.concat(allocator, []const u8, &.{ table.columns, context.query_param_names });
    defer allocator.free(names);
    const values = try allocator.alloc(Value, names.len);
    defer allocator.free(values);
    @memcpy(values[table.columns.len..], context.query_param_values);
    var sub_context = context;
    sub_context.query_param_names = names;
    sub_context.query_param_values = values;

    var out: ChainRows = .{ .allocator = allocator };
    defer out.deinit();
    var region = RowRegion.init(allocator);
    defer region.deinit();
    const reads = !query_traits.isQueryMutating(&sub);
    for (table.rows) |row| {
        @memcpy(values[0..row.len], row);
        const window = try execution.queryWindow(sub, sub_context);
        if (reads) region.enter();
        errdefer region.abandon();
        var result = try executeQueryWithContext(allocator, sub, sub_context);
        defer releasePart(allocator, &result);
        try execution.applyQueryWindow(allocator, &result, window);
        if (reads) try region.leave(&result);
        if (result.owns_value_memory) try value_utilities.lendResultValues(allocator, &result);
        if (out.columns == null) out.columns = try joinedColumns(allocator, table.columns, result.columns);
        try adoptEntities(&out.entities, result.owned_graph_entities);
        result.owned_graph_entities = null;
        for (result.rows) |sub_row| {
            const joined = try allocator.alloc(Value, row.len + sub_row.len);
            errdefer allocator.free(joined);
            @memcpy(joined[0..row.len], row);
            @memcpy(joined[row.len..], sub_row);
            try out.rows.append(allocator, joined);
        }
    }
    if (out.columns == null) {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var last = &sub;
        while (last.next_query) |next| last = next;
        out.columns = try joinedColumns(allocator, table.columns, try partOutputNames(arena.allocator(), last.*, &.{}));
    }
    try adoptEntities(&out.entities, table.owned_graph_entities);
    table.owned_graph_entities = null;
    return out.finish();
}

fn joinedColumns(allocator: std.mem.Allocator, a: []const []const u8, b: []const []const u8) ![][]const u8 {
    const both = try std.mem.concat(allocator, []const u8, &.{ a, b });
    defer allocator.free(both);
    return dupeColumns(allocator, both);
}

/// A chain whose `table_part` comes after other parts: those run over every row
/// of `current_result_in` (consumed) as a chain of their own that returns the
/// names it passes on, and the rest over that whole table (ISO/IEC 39075:2024
/// 14.3, 14.8). A FOR ran once per row of the first part, so its RETURN's
/// aggregates, DISTINCT, ORDER BY and page each read one row's elements.
fn chainThenTablePart(allocator: std.mem.Allocator, current_result_in: ExecutionResult, next_query_ptr: *ast.Query, table_part: *ast.Query, context: ExecutionContext) anyerror!ExecutionResult {
    var current_result = current_result_in;
    var current_live = true;
    errdefer if (current_live) current_result.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var head: ?*ast.Query = null;
    var prev_copy: ?*ast.Query = null;
    var names: []const []const u8 = current_result.columns;
    var src: *ast.Query = next_query_ptr;
    while (src != table_part) : (src = src.next_query.?) {
        const copy = try aa.create(ast.Query);
        copy.* = src.*;
        if (prev_copy) |pc| pc.next_query = copy else head = copy;
        prev_copy = copy;
        names = try partOutputNames(aa, src.*, names);
    }
    const items = try aa.alloc(ast.ReturnItem, @max(names.len, 1));
    items[0] = .{ .expr = .{ .Int = 1 }, .alias = "\x00row" };
    for (names, items[0..names.len]) |n, *item| {
        // `names` may be the first part's columns, freed before these are read.
        const own = try aa.dupe(u8, n);
        item.* = .{ .expr = .{ .Ident = .{ .orig = own, .cnf = own } }, .alias = null };
    }
    const pass_on = try aa.create(ast.Query);
    pass_on.* = .{
        .optional_match = false,
        .match = .{ .chains = &.{} },
        .where_clause = null,
        .with_clause = null,
        .ret = .{ .items = items, .distinct = false },
        .order_by = null,
        .limit = null,
        .offset = null,
    };
    prev_copy.?.next_query = pass_on;

    current_live = false;
    var table = try continueChain(allocator, current_result, head.?, context);
    value_utilities.lendResultValues(allocator, &table) catch |err| {
        table.deinit(allocator);
        return err;
    };
    return continueChain(allocator, table, table_part, context);
}

// CANARY: REQ=REQ-SONNY-6613-MATCH-WITH-FOR-WRITE; FEATURE="ForStatement"; ASPECT=WriteBodyAfterMatchWith; STATUS=TESTED; TEST=tests/test_sonny6613_match_with_for_write.zig; OWNER=engine; UPDATED=2026-11-15
/// SONNY-6613 item 3b: `MATCH ... WITH ... FOR x IN <list> <body>` whose body
/// writes (`write_shape.matchWithFor`). ISO/IEC 39075:2024 14.8: the FOR
/// extends the WITH's working table. That table is read as a write step reads
/// the rows a WITH after the MATCH keeps (`match_operations.readPatternRows`:
/// the session's tenant scope and policies, the WHERE before the WITH over
/// the pattern's rows, the WITH's grouping, DISTINCT, ORDER BY, window and
/// WHERE), then the body runs for every row of it and every element of that
/// row's list (`executeForWithBindings`). It was refused with 0A000.
fn executeMatchWithFor(allocator: std.mem.Allocator, q: ast.Query, fr: ast.ForStatement, context: ExecutionContext, param_names: []const []const u8, param_values: []const Value) anyerror!ExecutionResult {
    var first = q;
    first.next_query = null;
    const current_graph = if (context.session_state) |session| session.graph else null;
    var table = try match_operations.readPatternRows(allocator, first, param_names, param_values, q.inline_let_bindings, current_graph);
    defer table.deinit(allocator);
    var result = try executeForWithBindings(allocator, fr, table.rows, context);
    // The rows may hold the table's nodes: the result keeps its entities, as
    // `forAfterPart` does.
    adoptEntities(&result.owned_graph_entities, table.rows.owned_graph_entities) catch |err| {
        result.deinit(allocator);
        return err;
    };
    table.rows.owned_graph_entities = null;
    return result;
}

// CANARY: REQ=REQ-SONNY-6555-FOR-CHAIN-STAGE; FEATURE="ForStatement"; ASPECT=ReadBodyOverWholeTable; STATUS=TESTED; TEST=tests/test_sonny6555_for_chain_stage.zig; OWNER=engine; UPDATED=2026-11-14
/// SONNY-6555 item 7: a FOR whose body reads, over the rows reaching it
/// (`in_columns` / `in_rows`). ISO/IEC 39075:2024 14.8: the FOR extends the
/// working table, a record per element of each incoming record's list; the
/// statements after it read that table as a whole (14.3, 14.11). The body
/// is the rest of a chain whose part before it is the FOR's table
/// (`statement_handlers.forTableResult`), so it runs as `continueChain`
/// runs any part: a WITH that aggregates, is DISTINCT or windowed reads
/// every row (`chainStageRows`), a last RETURN aggregates over all of them
/// (`chainFinalAggregate`), its DISTINCT, ORDER BY and window apply to all.
/// The body ran once per element (`executeForWithBindings`), each of those over one
/// element's rows, and after a WITH it read only the WITH's first row.
/// The statement's context is the active one while it runs, as
/// `executeQueryWithContext` makes it: the per-row parts read the session's
/// tenant scope from it (without it a tenant-scoped FOR statement read every
/// tenant's nodes).
pub fn runReadForBody(allocator: std.mem.Allocator, for_stmt: ast.ForStatement, body: *ast.Query, in_columns: []const []const u8, in_rows: []const []Value, context: ExecutionContext) anyerror!ExecutionResult {
    const prev_ctx = execution.pushActiveContext(&context);
    defer execution.popActiveContext(prev_ctx);
    const table = try statement_handlers.forTableResult(allocator, for_stmt, in_columns, in_rows, context);
    return continueChain(allocator, table, body, context);
}

/// `query`, with the rest of its chain, over the rows of `table` (consumed).
pub fn runOverTable(allocator: std.mem.Allocator, table: ExecutionResult, query: *ast.Query, context: ExecutionContext) anyerror!ExecutionResult {
    const prev_ctx = execution.pushActiveContext(&context);
    defer execution.popActiveContext(prev_ctx);
    if (query.for_statement == null and !write_shape.partWrites(query.*)) return partOverTable(allocator, table, query.*, context);
    return continueChain(allocator, table, query, context);
}

/// SONNY-3046: move the graph entities `src` tracks into `dst`, which then
/// frees them; `src` is consumed. Rows of a chained part hold the nodes and
/// relationships an earlier part read (a persisted read hands out copies it
/// tracks), so the result the rows end in must own them; they were dropped,
/// and leaked. Trackers that free their entities differently are not merged
/// (left unfreed rather than freed the wrong way; every executor tracker frees
/// the struct only).
fn adoptEntities(dst: *?*execution.OwnedGraphEntities, src: ?*execution.OwnedGraphEntities) !void {
    // SONNY-6498: every list grows first; a failure leaves `src` whole (it
    // was half copied, then freed by both trackers). SONNY-6613: the path
    // arrays `src` keeps move too, and a tracker that frees differently is
    // linked (it was dropped).
    return execution.OwnedGraphEntities.adopt(dst, src);
}

// CANARY: REQ=REQ-SONNY-6498-ERROR-PATH-OWNERSHIP; FEATURE="ExecutionResultOwnership"; ASPECT=ChainParts; STATUS=TESTED; TEST=tests/test_sonny6297_allocation_failure_sweep.zig; OWNER=execution; UPDATED=2026-11-13
/// SONNY-6498: free what a chained part's result holds once the chain is
/// done with it: its column names, row arrays, flag list and tracked
/// entities (null when taken). Not its values: the chain's rows still read
/// them, and every path freed exactly the arrays (by hand, and only on
/// success).
fn releasePart(allocator: std.mem.Allocator, part: *ExecutionResult) void {
    part.owns_value_memory = false;
    part.deinit(allocator);
}

/// SONNY-6498: the rows a chain collects from the part it runs for each
/// incoming row. Owns them, the column names, the flags and the tracked
/// entities until `finish`, and `deinit` frees them on an error; a part's
/// rows are moved, not copied. The chains built these by hand, and every
/// error after the first part leaked them and the part results in flight.
const ChainRows = struct {
    allocator: std.mem.Allocator,
    columns: ?[][]const u8 = null,
    rows: std.ArrayList([]Value) = .empty,
    flags: std.ArrayList([]const u8) = .empty,
    entities: ?*execution.OwnedGraphEntities = null,

    fn deinit(self: *ChainRows) void {
        if (self.columns) |cols| {
            for (cols) |c| self.allocator.free(c);
            self.allocator.free(cols);
        }
        for (self.rows.items) |r| self.allocator.free(r);
        self.rows.deinit(self.allocator);
        self.flags.deinit(self.allocator);
        if (self.entities) |e| e.deinit();
    }

    /// Take `part_in`'s rows, flags and entities, and the first part's
    /// column names; `part_in` is consumed either way.
    fn take(self: *ChainRows, part_in: ExecutionResult) !void {
        var part = part_in;
        defer releasePart(self.allocator, &part);
        try self.rows.ensureUnusedCapacity(self.allocator, part.rows.len);
        try self.flags.ensureUnusedCapacity(self.allocator, part.flags.items.len);
        if (self.columns == null) self.columns = try dupeColumns(self.allocator, part.columns);
        try adoptEntities(&self.entities, part.owned_graph_entities);
        part.owned_graph_entities = null;
        // Nothing below fails.
        self.rows.appendSliceAssumeCapacity(part.rows);
        self.allocator.free(part.rows);
        part.rows = &.{};
        self.flags.appendSliceAssumeCapacity(part.flags.items);
    }

    /// The result; `self` is empty after.
    fn finish(self: *ChainRows) !ExecutionResult {
        const rows = try self.rows.toOwnedSlice(self.allocator);
        const result = ExecutionResult{
            .columns = self.columns orelse &.{},
            .rows = rows,
            .flags = self.flags,
            .owned_graph_entities = self.entities,
        };
        self.* = .{ .allocator = self.allocator };
        return result;
    }
};

fn dupeColumns(allocator: std.mem.Allocator, columns: []const []const u8) ![][]const u8 {
    const out = try allocator.alloc([]const u8, columns.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |c| allocator.free(c);
        allocator.free(out);
    }
    for (columns, out) |c, *o| {
        o.* = try allocator.dupe(u8, c);
        filled += 1;
    }
    return out;
}

fn appendNameOnce(allocator: std.mem.Allocator, names: *std.ArrayList([]const u8), name: []const u8) !void {
    for (names.items) |existing| if (std.mem.eql(u8, existing, name)) return;
    try names.append(allocator, name);
}

/// The variables `q`'s MATCH pattern names.
fn appendPatternNames(allocator: std.mem.Allocator, names: *std.ArrayList([]const u8), q: ast.Query) !void {
    for (q.match.chains) |chain| {
        if (chain.name) |n| try appendNameOnce(allocator, names, n);
        if (chain.head) |head| if (head.name) |n| try appendNameOnce(allocator, names, n);
        for (chain.hops) |hop| {
            for ([_]?[]const u8{ hop.left.name, hop.rel.name, hop.right.name }) |maybe| {
                if (maybe) |n| try appendNameOnce(allocator, names, n);
            }
        }
    }
    if (q.path_variable) |n| try appendNameOnce(allocator, names, n);
}

fn isStarItem(item: ast.ReturnItem) bool {
    return item.expr == .Ident and std.mem.eql(u8, item.expr.Ident.orig, "*");
}

/// The names `outer` reads `body`'s `columns` by.
fn namesBoundBy(arena: std.mem.Allocator, body: *const ast.Query, outer: ast.Query, columns: [][]const u8) ![][]const u8 {
    // A `*` there shows the columns under their own names. Past a WITH the
    // RETURN's `*` shows the WITH's names instead.
    const projection = if (outer.with_clause) |wc| wc.items else outer.ret.items;
    for (projection) |item| if (isStarItem(item)) return columns;
    var last = body;
    while (last.next_query) |next| last = next;
    if (last.ret.items.len != columns.len) return columns;
    const names = try arena.dupe([]const u8, columns);
    for (last.ret.items, names) |item, *name| {
        const bound = item.boundName();
        if (item.alias == null and !std.mem.eql(u8, bound, "expr") and !isStarItem(item)) name.* = bound;
    }
    return names;
}

/// `RETURN *` after a MATCH or a LET: the variables they (or the WITH) name. The
/// executors read `*` as a variable, and answered one NULL column.
fn expandReturnStar(arena: std.mem.Allocator, q: ast.Query) !ast.Query {
    if (q.next_query != null) return expandChainReturnStar(arena, q);
    if (q.for_statement != null or q.call_clause != null or q.initial_call_subquery != null) return q;
    if (q.match.chains.len == 0 and q.let_bindings.len == 0 and q.with_clause == null) return q;
    if (!hasStar(q.ret.items)) return q;
    const names = try namesAtReturn(arena, q, &.{});
    if (names.len == 0) return q;
    var spelled = q;
    spelled.ret.items = try spelledOutStar(arena, q.ret.items, names);
    return spelled;
}

/// The variables the RETURN of `part` reads, `incoming` being those of the
/// rows it runs over: its last WITH's names, or those that came in (or that
/// the WITH before its pattern names) and those its LETs and its pattern bind.
pub fn namesAtReturn(arena: std.mem.Allocator, part: ast.Query, incoming: []const []const u8) ![]const []const u8 {
    if (part.with_clause != null and !part.is_initial_with) return partOutputNames(arena, part, incoming);
    var names: std.ArrayList([]const u8) = .empty;
    try names.appendSlice(arena, try namesBeforePattern(arena, part, incoming));
    for (part.let_bindings) |binding| try appendNameOnce(arena, &names, binding.variable);
    try appendPatternNames(arena, &names, part);
    for (part.inline_let_bindings) |binding| try appendNameOnce(arena, &names, binding.variable);
    return names.items;
}

/// The names of the WITH that starts `part`, or `incoming`.
fn namesBeforePattern(arena: std.mem.Allocator, part: ast.Query, incoming: []const []const u8) error{OutOfMemory}![]const []const u8 {
    const initial = part.initial_with orelse (if (part.is_initial_with) part.with_clause else null) orelse return incoming;
    var alone = part;
    alone.with_clause = initial;
    alone.is_initial_with = false;
    alone.initial_with = null;
    alone.match = .{ .chains = &.{} };
    alone.path_variable = null;
    alone.inline_let_bindings = &.{};
    return partOutputNames(arena, alone, incoming);
}

fn hasStar(items: []const ast.ReturnItem) bool {
    for (items) |item| if (isStarItem(item)) return true;
    return false;
}

/// `RETURN *` of a chain's last part: what the parts before it pass on, and
/// what it binds itself. A chain with a FOR or a CALL is left as it is.
fn expandChainReturnStar(arena: std.mem.Allocator, q: ast.Query) !ast.Query {
    var incoming: []const []const u8 = &.{};
    var last = &q;
    while (true) {
        if (last.for_statement != null or last.call_clause != null or last.initial_call_subquery != null) return q;
        const next = last.next_query orelse break;
        incoming = try partOutputNames(arena, last.*, incoming);
        last = next;
    }
    if (!hasStar(last.ret.items)) return q;
    const names = try namesAtReturn(arena, last.*, incoming);
    if (names.len == 0) return q;
    // The parts are the statement's: the path to the last one is copied.
    var spelled = q;
    var copy = &spelled;
    while (copy.next_query) |next| {
        const part = try arena.create(ast.Query);
        part.* = next.*;
        copy.next_query = part;
        copy = part;
    }
    copy.ret.items = try spelledOutStar(arena, copy.ret.items, names);
    return spelled;
}

// CANARY: REQ=REQ-SONNY-3046-WITH-BOUND-JOIN; FEATURE="ChainedMatchJoin"; ASPECT=WithStar; STATUS=TESTED; TEST=tests/test_sonny3046_with_bound_variable_join.zig; OWNER=engine; UPDATED=2026-11-11
/// SONNY-3388: `q` with a `WITH *` spelled out: every variable the part can
/// see (`carried`, the row it reads from, and its pattern's), each under its
/// own name, then the WITH's other items. The part's executors did not pass
/// the variables on, so the next part found none of them and bound them
/// again: `MATCH (g)-[r:R]->(x) WITH * MATCH ()-[r]->()` counted every
/// relationship. `q` itself when its WITH has no `*`; what it allocates is
/// `arena`'s.
fn expandWithStar(arena: std.mem.Allocator, q: ast.Query, carried: []const []const u8) !ast.Query {
    const wc = q.with_clause orelse return q;
    const has_star = for (wc.items) |item| {
        if (isStarItem(item)) break true;
    } else false;
    if (!has_star) return q;
    var names: std.ArrayList([]const u8) = .empty;
    if (q.is_initial_with) {
        // The pattern and the LET come after it.
        for (carried) |n| try appendNameOnce(arena, &names, n);
    } else {
        for (try namesBeforePattern(arena, q, carried)) |n| try appendNameOnce(arena, &names, n);
        try appendPatternNames(arena, &names, q);
        for (q.inline_let_bindings) |binding| try appendNameOnce(arena, &names, binding.variable);
    }
    var items: std.ArrayList(ast.ReturnItem) = .empty;
    for (names.items) |n| {
        // An item of the WITH under the same name replaces it.
        const replaced = for (wc.items) |item| {
            if (!isStarItem(item)) if (item.alias) |a| if (std.mem.eql(u8, a, n)) break true;
        } else false;
        if (!replaced) try items.append(arena, .{ .expr = .{ .Ident = .{ .orig = n, .cnf = n } }, .alias = null });
    }
    for (wc.items) |item| if (!isStarItem(item)) try items.append(arena, item);
    var expanded = q;
    var spelled_out = wc;
    spelled_out.items = items.items;
    expanded.with_clause = spelled_out;
    // The chain's parts keep a copy of the WITH's items as their RETURN.
    if (q.ret.items.ptr == wc.items.ptr) expanded.ret = .{ .items = items.items, .distinct = q.ret.distinct };
    return expanded;
}

/// The names `part` passes on to the part after it: its WITH's (or, for
/// NEXT, its RETURN's) items, a `*` standing for `incoming` (or the names of
/// the WITH that starts the part), the pattern's variables and the LET's.
fn partOutputNames(arena: std.mem.Allocator, part: ast.Query, incoming: []const []const u8) error{OutOfMemory}![]const []const u8 {
    const items = if (part.with_clause) |wc| wc.items else part.ret.items;
    var names: std.ArrayList([]const u8) = .empty;
    for (items) |item| {
        if (isStarItem(item)) {
            const before = if (part.is_initial_with) incoming else try namesBeforePattern(arena, part, incoming);
            for (before) |n| try appendNameOnce(arena, &names, n);
            try appendPatternNames(arena, &names, part);
            if (!part.is_initial_with) for (part.inline_let_bindings) |binding| try appendNameOnce(arena, &names, binding.variable);
        } else {
            try appendNameOnce(arena, &names, item.boundName());
        }
    }
    return names.items;
}

/// SONNY-3046 / SONNY-6540: every row the chain copy `head` produces, each
/// row of `current_result` running it (`executeQueryChainWithBindings`, which
/// joins each part's pattern to the row before it), the last part returning
/// `items` (variable names). The first part's nodes and relationships move to
/// the result.
fn collectChainRows(allocator: std.mem.Allocator, current_result: *ExecutionResult, head: *ast.Query, items: []const ast.ReturnItem, context: ExecutionContext) anyerror!ExecutionResult {
    var rows: std.ArrayList([]Value) = .empty;
    var entities: ?*execution.OwnedGraphEntities = null;
    var owns = true;
    errdefer {
        for (rows.items) |row| allocator.free(row);
        rows.deinit(allocator);
        if (entities) |e| e.deinit();
    }
    var region = RowRegion.init(allocator);
    defer region.deinit();
    for (current_result.rows) |row| {
        var next = try runForRow(allocator, &region, head.*, context, current_result.columns, row);
        defer next.deinit(allocator);
        if (!next.owns_value_memory) owns = false;
        try rows.ensureUnusedCapacity(allocator, next.rows.len);
        for (next.rows) |r| rows.appendAssumeCapacity(r);
        allocator.free(next.rows);
        next.rows = &.{};
        try adoptEntities(&entities, next.owned_graph_entities);
        next.owned_graph_entities = null;
    }
    // The rows hold values of the first part's rows too.
    try adoptEntities(&entities, current_result.owned_graph_entities);
    current_result.owned_graph_entities = null;
    const columns = try allocator.alloc([]const u8, items.len);
    var filled: usize = 0;
    errdefer {
        for (columns[0..filled]) |c| allocator.free(c);
        allocator.free(columns);
    }
    for (items, columns) |item, *c| {
        c.* = try allocator.dupe(u8, item.alias orelse item.expr.Ident.orig);
        filled += 1;
    }
    return ExecutionResult{
        .columns = columns,
        .rows = try rows.toOwnedSlice(allocator),
        .flags = .empty,
        .owns_value_memory = owns and current_result.rows.len > 0,
        .owned_graph_entities = entities,
    };
}

// CANARY: REQ=REQ-SONNY-3046-WITH-BOUND-JOIN; FEATURE="ChainedMatchJoin"; ASPECT=FinalAggregate; STATUS=TESTED; TEST=tests/test_sonny3046_with_bound_variable_join.zig; OWNER=engine; UPDATED=2026-11-11
/// SONNY-3046: a chain whose last part aggregates. Each row of the first part
/// runs the rest of the chain (`executeQueryChainWithBindings`, which joins
/// each part's pattern to the row before it), the last part returning its
/// rows' variables instead of its RETURN; the RETURN is then computed over all
/// of those rows by the shared projection (`projectReturnOverRows`: grouping,
/// aggregates, DISTINCT, ORDER BY), and the window applied. This executor read
/// each later MATCH with only the incoming row's columns, applied a part's
/// WITH before its MATCH, never joined a later part to the rows of the part
/// before it, and aggregated with its own integer-only loop:
/// `MATCH (q:Q) WITH q MATCH (q) RETURN count(*)` counted every node once per
/// q, and `... WITH x MATCH (x) RETURN count(*)` read freed memory.
fn chainFinalAggregate(allocator: std.mem.Allocator, current_result_in: ExecutionResult, next_query_ptr: *ast.Query, context: ExecutionContext) anyerror!ExecutionResult {
    var current_result = current_result_in;
    defer current_result.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    // A copy of the chain from `next_query_ptr`; the last part returns the
    // names it can see: what the part before it passes on, and its pattern's
    // variables (or its own WITH's items).
    var head: ?*ast.Query = null;
    var prev_copy: ?*ast.Query = null;
    var incoming: []const []const u8 = current_result.columns;
    var src: ?*ast.Query = next_query_ptr;
    while (src) |p| : (src = p.next_query) {
        const copy = try aa.create(ast.Query);
        copy.* = p.*;
        if (prev_copy) |pc| pc.next_query = copy else head = copy;
        prev_copy = copy;
        if (p.next_query != null) incoming = try partOutputNames(aa, p.*, incoming);
    }
    const last = prev_copy.?;
    const final_query = last.*;
    // SONNY-2682: the last RETURN is checked as a single query's is: plain
    // items beside an aggregate need a GROUP BY (42000). It was grouped
    // implicitly here.
    const is_chaining_return = if (final_query.with_clause) |wc| final_query.ret.items.ptr == wc.items.ptr and final_query.ret.items.len == wc.items.len else false;
    if (!is_chaining_return) try validateGroupBy(final_query.ret, final_query.returnStageGroupBy());
    var names: std.ArrayList([]const u8) = .empty;
    if (last.with_clause != null and last.is_initial_with) {
        // SONNY-6645 item 1: a WITH before the part's MATCH passes on its
        // items, and the MATCH binds its pattern's variables after it.
        for (try partOutputNames(aa, last.*, incoming)) |n| try appendNameOnce(aa, &names, n);
        try appendPatternNames(aa, &names, last.*);
    } else if (last.with_clause != null) {
        for (try partOutputNames(aa, last.*, incoming)) |n| try appendNameOnce(aa, &names, n);
    } else {
        for (incoming) |n| try appendNameOnce(aa, &names, n);
        try appendPatternNames(aa, &names, last.*);
    }
    const items = try aa.alloc(ast.ReturnItem, @max(names.items.len, 1));
    if (names.items.len == 0) {
        items[0] = .{ .expr = .{ .Int = 1 }, .alias = "\x00row" };
    } else {
        for (names.items, items) |n, *item| item.* = .{ .expr = .{ .Ident = .{ .orig = n, .cnf = n } }, .alias = null };
    }
    last.ret = .{ .items = items, .distinct = false };
    last.group_by = null;
    last.having = null;
    last.order_by = null;
    last.limit = null;
    last.offset = null;
    last.limit_param = null;
    last.offset_param = null;

    var rows_result = try collectChainRows(allocator, &current_result, head.?, items, context);
    defer rows_result.deinit(allocator);
    // The first part's values are read by the projection below; it copies
    // what it keeps, so they are freed with `current_result` after it.
    var projected = try match_operations.projectReturnOverRows(allocator, final_query, &rows_result, context.query_param_names, context.query_param_values);
    errdefer projected.deinit(allocator);
    try execution.applyQueryWindow(allocator, &projected, try execution.queryWindow(final_query, context));
    return projected;
}

/// SONNY-6540 item 5: the projection `q` passes to the part after it, as a
/// WITH stage: its WITH (before or after its MATCH), or the RETURN of a part
/// that is that projection alone (`... WITH x WITH sum(x.k) AS s WITH s ...`,
/// its WHERE filtering what it projects).
fn stageOf(q: *const ast.Query) ?ast.WithClause {
    if (q.with_clause) |wc| return wc;
    const projection_only = q.next_query != null and q.ret.items.len > 0 and
        q.match.chains.len == 0 and q.filter_clause == null and q.group_by == null and q.having == null and
        q.call_clause == null and q.for_statement == null;
    if (!projection_only) return null;
    return .{
        .items = q.ret.items,
        .distinct = q.ret.distinct,
        .order_by = if (q.order_by != null) @constCast(&q.order_by.?) else null,
        .limit = q.limit,
        .offset = q.offset,
        .limit_param = q.limit_param,
        .offset_param = q.offset_param,
    };
}

/// SONNY-6540 item 5: whether `q`'s projection (`stageOf`) needs every row
/// reaching the part at once: an aggregate, a GROUP BY, DISTINCT, an ORDER BY,
/// or a SKIP / LIMIT. Run per row of the part before it, each of those was computed over
/// that row's rows alone.
fn isStagePart(q: *const ast.Query) bool {
    const stage = stageOf(q) orelse return false;
    for (stage.items) |item| if (return_and_sorting.isAggregationExpr(item.expr)) return true;
    return stage.distinct or stage.order_by != null or stage.limit != null or stage.offset != null or stage.limit_param != null or stage.offset_param != null or
        q.withStageGroupBy() != null;
}

/// The first part from `head` on whose WITH needs every row (`isStagePart`).
fn firstStagePart(head: *ast.Query) ?*ast.Query {
    var part: ?*ast.Query = head;
    while (part) |p| : (part = p.next_query) {
        if (isStagePart(p)) return p;
    }
    return null;
}

/// SONNY-6540 item 5: the rows `stage_part`'s WITH produces. Every row of
/// `current_result_in` (consumed) runs a copy of the chain from
/// `next_query_ptr` to `stage_part`, whose part returns every variable it can
/// see after its MATCH and the WHERE before its WITH (`collectChainRows`, as
/// `chainFinalAggregate` reads the rows of a last part); the WITH stage then
/// runs over all of those rows, as the planned read runs one
/// (`match_operations.applyWithStage`: the projection and its grouping,
/// DISTINCT, ORDER BY, SKIP and LIMIT, then the WHERE after the WITH).
fn chainStageRows(allocator: std.mem.Allocator, current_result_in: ExecutionResult, next_query_ptr: *ast.Query, stage_part: *ast.Query, context: ExecutionContext) anyerror!ExecutionResult {
    var current_result = current_result_in;
    defer current_result.deinit(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var head: ?*ast.Query = null;
    var prev_copy: ?*ast.Query = null;
    var incoming: []const []const u8 = current_result.columns;
    var src: ?*ast.Query = next_query_ptr;
    while (src) |p| : (src = p.next_query) {
        const copy = try aa.create(ast.Query);
        copy.* = p.*;
        if (prev_copy) |pc| pc.next_query = copy else head = copy;
        prev_copy = copy;
        if (p == stage_part) break;
        incoming = try partOutputNames(aa, p.*, incoming);
    }
    const last = prev_copy.?;
    last.next_query = null;

    // The stage: the part's WITH (`*` spelled out), or a projection-only
    // part's RETURN.
    const expanded = try expandWithStar(aa, stage_part.*, incoming);
    const stage: ast.WithClause = expanded.with_clause orelse stageOf(stage_part).?;

    // The part's rows: its pattern after the WHERE before the WITH, every
    // variable it can see.
    const split = stage_part.pre_with_where != null or stage_part.with_where != null;
    var names: std.ArrayList([]const u8) = .empty;
    for (incoming) |n| try appendNameOnce(aa, &names, n);
    try appendPatternNames(aa, &names, last.*);
    const items = try aa.alloc(ast.ReturnItem, @max(names.items.len, 1));
    if (names.items.len == 0) {
        items[0] = .{ .expr = .{ .Int = 1 }, .alias = "\x00row" };
    } else {
        for (names.items, items) |n, *item| item.* = .{ .expr = .{ .Ident = .{ .orig = n, .cnf = n } }, .alias = null };
    }
    last.with_clause = null;
    last.is_initial_with = false;
    last.ret = .{ .items = items, .distinct = false };
    last.where_clause = if (split) stage_part.pre_with_where else null;
    last.pre_with_where = null;
    last.with_where = null;
    last.group_by = null;
    last.having = null;
    last.order_by = null;
    last.limit = null;
    last.offset = null;
    last.limit_param = null;
    last.offset_param = null;

    var rows_result = try collectChainRows(allocator, &current_result, head.?, items, context);
    defer rows_result.deinit(allocator);
    // The stage's rows outlive these: they copy what they keep.
    try value_utilities.ownResultValues(allocator, &rows_result);
    return match_operations.applyWithStage(allocator, expanded, stage, &rows_result, context.query_param_names, context.query_param_values);
}

/// SONNY-6540 item 5: a part whose WITH comes before its MATCH
/// (`... WITH x WITH x.g AS g, count(*) AS c MATCH (w) WHERE w.g = g ...`):
/// the WITH stage over every row reaching the part, then the part's MATCH
/// and the rest of the chain per row of it. The rows reaching it are the
/// first part's (`current_result_in`, consumed), run through the parts
/// between, which need no stage of their own.
fn initialStageThenPart(allocator: std.mem.Allocator, current_result_in: ExecutionResult, next_query_ptr: *ast.Query, stage_part: *ast.Query, context: ExecutionContext) anyerror!ExecutionResult {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    // The rows reaching the part.
    var incoming = blk: {
        var current_result = current_result_in;
        if (stage_part == next_query_ptr) break :blk current_result;
        defer current_result.deinit(allocator);
        var head: ?*ast.Query = null;
        var prev_copy: ?*ast.Query = null;
        var src: ?*ast.Query = next_query_ptr;
        while (src) |p| : (src = p.next_query) {
            if (p == stage_part) break;
            const copy = try aa.create(ast.Query);
            copy.* = p.*;
            if (prev_copy) |pc| pc.next_query = copy else head = copy;
            prev_copy = copy;
        }
        prev_copy.?.next_query = null;
        var collected: ChainRows = .{ .allocator = allocator };
        defer collected.deinit();
        var region = RowRegion.init(allocator);
        defer region.deinit();
        for (current_result.rows) |row| {
            try collected.take(try runForRow(allocator, &region, head.?.*, context, current_result.columns, row));
        }
        try adoptEntities(&collected.entities, current_result.owned_graph_entities);
        current_result.owned_graph_entities = null;
        break :blk try collected.finish();
    };
    var staged = staged: {
        defer incoming.deinit(allocator);
        try value_utilities.ownResultValues(allocator, &incoming);
        // The WITH and the WHERE after it (`initial_where`; the part's
        // `where_clause` is its MATCH's).
        var stage_q = stage_part.*;
        stage_q.where_clause = stage_part.initial_where;
        stage_q.pre_with_where = null;
        stage_q.with_where = null;
        stage_q = try expandWithStar(aa, stage_q, incoming.columns);
        break :staged try match_operations.applyWithStage(allocator, stage_q, stage_q.with_clause.?, &incoming, context.query_param_names, context.query_param_values);
    };
    errdefer staged.deinit(allocator);

    // The part without its WITH, per row of the stage.
    try value_utilities.lendResultValues(allocator, &staged);
    const rest = try aa.create(ast.Query);
    rest.* = stage_part.*;
    rest.with_clause = null;
    rest.is_initial_with = false;
    rest.initial_with = null;
    rest.initial_where = null;
    return continueChain(allocator, staged, rest, context);
}

/// SONNY-6540 item 5: the last part's RETURN over the rows of its WITH
/// (`staged`, consumed): itself when the RETURN is the WITH's items (a chain
/// ending in a WITH), else the RETURN computed over them by the shared
/// projection, and its window.
fn finishStagePart(allocator: std.mem.Allocator, staged_in: ExecutionResult, part: ast.Query, context: ExecutionContext) anyerror!ExecutionResult {
    var staged = staged_in;
    const wc = part.with_clause orelse return staged;
    if (part.ret.items.len == 0 or (part.ret.items.ptr == wc.items.ptr and part.ret.items.len == wc.items.len)) return staged;
    defer staged.deinit(allocator);
    try validateGroupBy(part.ret, part.returnStageGroupBy());
    var projected = try match_operations.projectReturnOverRows(allocator, part, &staged, context.query_param_names, context.query_param_values);
    errdefer projected.deinit(allocator);
    try execution.applyQueryWindow(allocator, &projected, try execution.queryWindow(part, context));
    return projected;
}

// CANARY: REQ=REQ-EXEC-REFACTOR-011; FEATURE="FileModularization"; ASPECT=QueryExecution; STATUS=EXEMPT; OWNER=refactoring; UPDATED=2025-10-17
// CANARY: REQ=REQ-0003; FEATURE="Engine Contract Requirements"; ASPECT=Execution; STATUS=IMPL; OWNER=execution; UPDATED=2026-11-14
pub fn executeQueryChain(allocator: std.mem.Allocator, current_query: ast.Query, next_query_ptr: *ast.Query, context: ExecutionContext) anyerror!ExecutionResult {
    // SONNY-3040: no part after the first writes (the dispatcher refused or
    // rewrote such a chain before it got here); this chain executor would
    // drop the write.
    try refuseChainedWrites(current_query);
    // SONNY-3388: a `WITH *` passes on every variable, by name.
    var star_arena = std.heap.ArenaAllocator.init(allocator);
    defer star_arena.deinit();
    // Execute the current query (without the next_query link to avoid infinite recursion)
    var current_query_standalone = try expandWithStar(star_arena.allocator(), current_query, &.{});
    current_query_standalone.next_query = null;

    var first_result = try executeQueryWithContext(allocator, current_query_standalone, context);
    // The one row of a LET, or the rows of a MATCH that copies of a value of
    // the WITH or LET before it are in. The chain frees no value of a part,
    // whose later rows may read it: a list or a map stayed allocated.
    const from_value = current_query.initial_with != null or current_query.is_initial_with or
        (current_query.match.chains.len == 0 and current_query.call_clause == null and current_query.initial_call_subquery == null);
    if (first_result.owns_value_memory and from_value) {
        errdefer first_result.deinit(allocator);
        try value_utilities.lendResultValues(allocator, &first_result);
    }
    return continueChain(allocator, first_result, next_query_ptr, context);
}

/// The rest of a chain, from `next_query_ptr`, over `current_result_in` (the
/// rows of the part before it, consumed).
fn continueChain(allocator: std.mem.Allocator, current_result_in: ExecutionResult, next_query_ptr: *ast.Query, context: ExecutionContext) anyerror!ExecutionResult {
    var current_result = current_result_in;
    // SONNY-6498: the first part's result, until a path below consumes it.
    var current_live = true;
    errdefer if (current_live) current_result.deinit(allocator);
    if (try forAfterPart(allocator, next_query_ptr.*, &current_result, context)) |result| {
        current_live = false;
        return result;
    }
    if (readsWholeTable(next_query_ptr)) {
        current_live = false;
        return partOverTable(allocator, current_result, next_query_ptr.*, context);
    }
    if (laterTablePart(next_query_ptr)) |table_part| {
        current_live = false;
        return chainThenTablePart(allocator, current_result, next_query_ptr, table_part, context);
    }

    // CANARY(memory-safety): Validate current_result structure before accessing
    // Prevent corrupted column length from causing OutOfMemory errors
    if (current_result.columns.len > 1000000) {
        // Suspiciously large column count - likely corrupted memory
        qe_log.err("corrupted columns length", &.{
            Attr.int("columns_len", @intCast(current_result.columns.len)),
        });
        return error.CorruptedExecutionResult;
    }

    // CANARY: REQ=REQ-GQL-CHAIN-AGG-TOPLEVEL-001; FEATURE="ChainedAggregationTopLevel"; ASPECT=DetectFinalAgg; STATUS=TESTED; TEST=geodetestlab/specs/gql_query_comprehensive.yml; OWNER=execution; UPDATED=2025-12-26
    // E24/E35 Fix: Find the FINAL query in the chain and check if it has aggregation
    // If so, we need to process all rows together, not one at a time
    var chain_final_query: ast.Query = next_query_ptr.*;
    while (chain_final_query.next_query) |nq| {
        chain_final_query = nq.*;
    }

    var final_has_aggregation = false;
    for (chain_final_query.ret.items) |item| {
        if (return_and_sorting.isAggregationExpr(item.expr)) {
            final_has_aggregation = true;
            break;
        }
    }

    // CANARY: REQ=REQ-GQL-CHAIN-WITH-AGG-001; FEATURE="ChainedWithAggregation"; ASPECT=IntermediateWithAgg; STATUS=TESTED; TEST=tests/test_sonny6540_chain_with_stage.zig; OWNER=execution; UPDATED=2026-11-14
    // CANARY: REQ=REQ-SONNY-6525-WITH-GROUP-KEYS; FEATURE="ChainedWithAggregation"; ASPECT=TypedGroupKeys; STATUS=TESTED; TEST=tests/test_sonny6525_with_group_keys.zig; OWNER=engine; UPDATED=2026-11-14
    // CANARY: REQ=REQ-SONNY-6540-CHAIN-WITH-STAGE; FEATURE="ChainedWithAggregation"; ASPECT=StagePartReadsEveryRow; STATUS=TESTED; TEST=tests/test_sonny6540_chain_with_stage.zig; OWNER=engine; UPDATED=2026-11-14
    // SONNY-6540 item 5: the first later part whose WITH needs every row
    // reaching it (`isStagePart`) runs its whole WITH stage over all of them
    // (`chainStageRows`); the rest of the chain then reads its rows. This
    // grouped the first part's rows for the first aggregating WITH it found,
    // skipping the parts in between and that part's own MATCH, and ignored
    // its WHERE, ORDER BY, SKIP / LIMIT and DISTINCT; a DISTINCT or windowed
    // WITH in a later part ran on each first-part row's rows apart.
    if (firstStagePart(next_query_ptr)) |stage_part| {
        current_live = false;
        if (stage_part.is_initial_with and stage_part.match.chains.len > 0) {
            return initialStageThenPart(allocator, current_result, next_query_ptr, stage_part, context);
        }
        var staged = try chainStageRows(allocator, current_result, next_query_ptr, stage_part, context);
        const rest = stage_part.next_query orelse return finishStagePart(allocator, staged, stage_part.*, context);
        errdefer staged.deinit(allocator);
        try value_utilities.lendResultValues(allocator, &staged);
        return continueChain(allocator, staged, rest, context);
    }

    // CANARY: REQ=REQ-SONNY-3046-WITH-BOUND-JOIN; FEATURE="ChainedMatchJoin"; ASPECT=FinalAggregate; STATUS=TESTED; TEST=tests/test_sonny3046_with_bound_variable_join.zig; OWNER=engine; UPDATED=2026-11-11
    // SONNY-3046: the last part's aggregate over every row the chain's parts
    // produce, each part joined to the row before it (`chainFinalAggregate`).
    if (final_has_aggregation) {
        current_live = false;
        return chainFinalAggregate(allocator, current_result, next_query_ptr, context);
    }

    // CANARY: REQ=REQ-AUDIT-CHAIN-EMPTY-TABLE; FEATURE="LinearComposition"; ASPECT=NoIncomingRow; STATUS=TESTED; TEST=tests/test_audit_unwind_removed.zig; OWNER=engine; UPDATED=2026-12-22
    // No row reaches the next part, so none leaves it (an aggregate over no
    // rows is above): it runs once, with nothing bound, for its column names
    // only. Its rows were returned: `FOR i IN [] MATCH (n) RETURN n` answered
    // every node.
    if (current_result.rows.len == 0) {
        var next_result = try executeQueryChainWithBindings(allocator, next_query_ptr.*, context, &.{}, &.{});
        errdefer next_result.deinit(allocator);
        try execution.applyRowWindow(allocator, &next_result, 0, 0);
        current_live = false;
        releasePart(allocator, &current_result);
        return next_result;
    }

    // Now execute the next query with the current result as bindings
    // For each row in current_result, execute next_query with those bindings
    // SONNY-6498: collected by `ChainRows`, which owns what it took.
    var collected: ChainRows = .{ .allocator = allocator };
    defer collected.deinit();
    var region = RowRegion.init(allocator);
    defer region.deinit();

    for (current_result.rows) |current_row| {
        // Create parameter bindings from current row
        // The columns from current result become parameter names
        // The values from current row become parameter values
        const next_query_with_bindings = next_query_ptr.*;

        // Build parameter arrays from current result
        // Validate that current_row length matches columns length
        if (current_row.len != current_result.columns.len) {
            qe_log.err("row/column length mismatch", &.{
                Attr.int("row_len", @intCast(current_row.len)),
                Attr.int("columns_len", @intCast(current_result.columns.len)),
            });
            return error.MismatchedRowColumnLength;
        }

        // Use try instead of catch unreachable to handle allocation errors gracefully
        var param_names = try std.ArrayList([]const u8).initCapacity(allocator, current_result.columns.len);
        defer param_names.deinit(allocator);
        var param_values = try std.ArrayList(Value).initCapacity(allocator, current_result.columns.len);
        defer param_values.deinit(allocator);

        for (current_result.columns, current_row) |col_name, col_value| {
            try param_names.append(allocator, col_name);
            try param_values.append(allocator, col_value);
        }

        // Execute the next query with these bindings as an initial environment
        try collected.take(try runForRow(allocator, &region, next_query_with_bindings, context, param_names.items, param_values.items));
    }

    // The rows hold the first part's nodes and relationships too.
    try adoptEntities(&collected.entities, current_result.owned_graph_entities);
    current_result.owned_graph_entities = null;
    current_live = false;
    releasePart(allocator, &current_result);

    var result = try collected.finish();
    errdefer result.deinit(allocator);

    // CANARY: REQ=REQ-GQL-CHAIN-ORDERBY-001; FEATURE="ChainOrderBy"; ASPECT=FinalSorting; STATUS=TESTED; TEST=geodetestlab/specs/gql_query_comprehensive.yml; OWNER=execution; UPDATED=2025-12-26
    // Apply ORDER BY from the final query in the chain to the combined result
    // Walk to the end of the chain to get the final query's ORDER BY
    var final_query = next_query_ptr.*;
    while (final_query.next_query) |next| {
        final_query = next.*;
    }
    // SONNY-6555 item 7: the last RETURN's DISTINCT is over every row of
    // the chain (ISO/IEC 39075:2024 14.11), before its ORDER BY and window
    // (14.9); each row's part applied it to that row's rows alone.
    if (final_query.ret.distinct) try result_utils.applyDistinct(allocator, &result);
    if (final_query.order_by) |order| {
        // SONNY-2811: a key that fails to evaluate fails the sort (and the
        // errdefer above frees the result).
        try sortRows(allocator, &result, order);
    }

    // CANARY: REQ=REQ-GQL-CHAIN-LIMIT-001; FEATURE="ChainLimit"; ASPECT=FinalPagination; STATUS=TESTED; TEST=geodetestlab/specs/gql_query_comprehensive.yml; OWNER=execution; UPDATED=2026-10-10
    // Apply SKIP and LIMIT from the final query in the chain after ORDER BY.
    // A SKIP or LIMIT given as a parameter (`LIMIT $n`, which the Go client
    // sends for every `LIMIT ?` since v0.2) windows the chain as a literal
    // does: only the literals were read here, so
    // `MATCH (n) WITH n MATCH (m) ... RETURN m.i LIMIT $n` returned every row.
    try execution.applyQueryWindow(allocator, &result, try execution.queryWindow(final_query, context));

    return result;
}

/// `q` for one incoming row. Unless it writes, what it took to run is freed,
/// and what the result holds is charged to the statement (`RowRegion`).
fn runForRow(allocator: std.mem.Allocator, region: *RowRegion, q: ast.Query, context: ExecutionContext, names: []const []const u8, row: []const Value) anyerror!ExecutionResult {
    if (query_traits.isQueryMutating(&q)) return executeQueryChainWithBindings(allocator, q, context, names, row);
    region.enter();
    errdefer region.abandon();
    var result = try executeQueryChainWithBindings(allocator, q, context, names, row);
    errdefer result.deinit(allocator);
    try region.leave(&result);
    return result;
}

// Helper function to execute a query with pre-existing bindings from a previous query
fn executeQueryChainWithBindings(allocator: std.mem.Allocator, q: ast.Query, context: ExecutionContext, binding_names: []const []const u8, binding_values: []const Value) anyerror!ExecutionResult {
    // Check if this query also has a next_query (multi-level chaining)
    if (q.next_query) |next_query_ptr| {
        // Execute current query with bindings, then chain to next
        // SONNY-3388: a `WITH *` passes on every variable, by name.
        var star_arena = std.heap.ArenaAllocator.init(allocator);
        defer star_arena.deinit();
        var current_query_standalone = try expandWithStar(star_arena.allocator(), q, binding_names);
        current_query_standalone.next_query = null;

        qe_log.debug("executing chained query standalone", &.{});
        var current_result = try executeQueryWithBindingsImpl(allocator, current_query_standalone, context, binding_names, binding_values);
        // SONNY-6498: as in `executeQueryChain`.
        var current_live = true;
        errdefer if (current_live) current_result.deinit(allocator);
        if (try forAfterPart(allocator, next_query_ptr.*, &current_result, context)) |result| {
            current_live = false;
            return result;
        }
        qe_log.debug("chained query result", &.{
            Attr.int("columns", @intCast(current_result.columns.len)),
            Attr.int("rows", @intCast(current_result.rows.len)),
        });

        // CANARY(memory-safety): Validate current_result structure before accessing
        // Prevent corrupted column length from causing OutOfMemory errors
        if (current_result.columns.len > 1000000) {
            // Suspiciously large column count - likely corrupted memory
            qe_log.err("corrupted columns length in chained query", &.{
                Attr.int("columns_len", @intCast(current_result.columns.len)),
            });
            return error.CorruptedExecutionResult;
        }

        // CANARY: REQ=REQ-GQL-WITH-CHAIN-AGG-001; FEATURE="ChainedWithAggregation"; ASPECT=AggregateOverAllRows; STATUS=TESTED; TEST=geodetestlab/specs/gql_query_comprehensive.yml; OWNER=execution; UPDATED=2025-12-26
        // E24/E35 Fix: Check if next query's RETURN contains aggregation
        // If so, we need to aggregate over ALL filtered rows, not process one at a time
        var has_aggregation = false;
        for (next_query_ptr.ret.items) |item| {
            if (return_and_sorting.isAggregationExpr(item.expr)) {
                has_aggregation = true;
                break;
            }
        }

        if (has_aggregation and next_query_ptr.next_query == null) {
            // SONNY-6498: the last part's aggregate over every row, as the
            // outermost chain computes it (`chainFinalAggregate`: the part's
            // pattern joined to each row, the shared projection). This
            // branch applied only the part's WITH and WHERE, evaluated
            // without the statement's parameters, read an item or a WHERE
            // that failed as NULL or false, and folded integers only.
            current_live = false;
            return chainFinalAggregate(allocator, current_result, next_query_ptr, context);
        }

        // Chain to next query using the result as bindings (original per-row logic)
        // SONNY-6498: collected by `ChainRows`, which owns what it took.
        var collected: ChainRows = .{ .allocator = allocator };
        defer collected.deinit();
        var region = RowRegion.init(allocator);
        defer region.deinit();

        for (current_result.rows) |current_row| {
            // Validate that current_row length matches columns length
            if (current_row.len != current_result.columns.len) {
                qe_log.err("row/column length mismatch in chained query", &.{
                    Attr.int("row_len", @intCast(current_row.len)),
                    Attr.int("columns_len", @intCast(current_result.columns.len)),
                });
                return error.MismatchedRowColumnLength;
            }

            // GAP-0220 FIX: Use try for proper error propagation
            var param_names = try std.ArrayList([]const u8).initCapacity(allocator, current_result.columns.len);
            defer param_names.deinit(allocator);
            // GAP-0220 FIX: Use try for proper error propagation
            var param_values = try std.ArrayList(Value).initCapacity(allocator, current_result.columns.len);
            defer param_values.deinit(allocator);

            for (current_result.columns, current_row) |col_name, col_value| {
                try param_names.append(allocator, col_name);
                try param_values.append(allocator, col_value);
            }

            try collected.take(try runForRow(allocator, &region, next_query_ptr.*, context, param_names.items, param_values.items));
        }

        // The rows hold this part's nodes and relationships too.
        try adoptEntities(&collected.entities, current_result.owned_graph_entities);
        current_result.owned_graph_entities = null;
        current_live = false;
        releasePart(allocator, &current_result);
        return collected.finish();
    }

    // No further chaining, just execute with bindings
    return executeQueryWithBindingsImpl(allocator, q, context, binding_names, binding_values);
}

const CombinedParams = struct {
    names: []const []const u8,
    values: []const Value,
    owns: bool,
};

fn combineBindingParams(
    allocator: std.mem.Allocator,
    context: ExecutionContext,
    binding_names: []const []const u8,
    binding_values: []const Value,
) !CombinedParams {
    if (context.query_param_names.len == 0) {
        return .{ .names = binding_names, .values = binding_values, .owns = false };
    }

    std.debug.assert(context.query_param_names.len == context.query_param_values.len);
    const total = context.query_param_names.len + binding_names.len;
    var combined_names = try allocator.alloc([]const u8, total);
    errdefer allocator.free(combined_names);
    var combined_values = try allocator.alloc(Value, total);
    errdefer allocator.free(combined_values);

    @memcpy(combined_names[0..context.query_param_names.len], context.query_param_names);
    @memcpy(combined_values[0..context.query_param_values.len], context.query_param_values);

    if (binding_names.len != 0) {
        @memcpy(combined_names[context.query_param_names.len..], binding_names);
        @memcpy(combined_values[context.query_param_values.len..], binding_values);
    }

    return .{ .names = combined_names, .values = combined_values, .owns = true };
}

// Execute a query with pre-existing bindings available as parameters
pub fn executeQueryWithBindingsImpl(allocator: std.mem.Allocator, q: ast.Query, context: ExecutionContext, binding_names: []const []const u8, binding_values: []const Value) anyerror!ExecutionResult {
    const exec_ctx: *ExecutionContext = @constCast(&context);
    // For simple MATCH patterns with bound variables, we can shortcut the matching
    // and just use the bound values directly in the RETURN clause

    // Check if this is a simple MATCH with only node patterns (no relationships)
    var all_vars_bound = true;
    // GAP-0220 FIX: Use try for proper error propagation
    var bound_var_env_names = std.ArrayList([]const u8).empty;
    defer bound_var_env_names.deinit(allocator);
    // GAP-0220 FIX: Use try for proper error propagation
    var bound_var_env_values = std.ArrayList(Value).empty;
    defer bound_var_env_values.deinit(allocator);

    // CANARY: REQ=REQ-GQL-CHAIN-FIX-002; FEATURE="BoundVariableShortcutFix"; ASPECT=HopsCheck; STATUS=TESTED; TEST=geodetestlab/specs/gql_query_comprehensive.yml; OWNER=execution; UPDATED=2025-12-24
    // Check if all MATCH variables are bound AND there are no relationships to match.
    // If there are relationship hops, we must execute the full match, not the shortcut.
    if (q.match.chains.len > 0) {
        for (q.match.chains) |chain| {
            // First check: if there are any hops (relationships), we cannot use the shortcut
            // regardless of whether the head node variable is bound.
            if (chain.hops.len > 0) {
                all_vars_bound = false;
                break;
            }
            if (chain.head) |node_pattern| {
                // SONNY-3046, SONNY-3388: only a bare `(q)` naming a node the
                // row binds is that node. Labels or properties filter it
                // (`MATCH (g:G) WITH g MATCH (g:X)` matched it anyway), and a
                // path variable, an OPTIONAL MATCH or a name bound to anything
                // but a node go to the matcher, which joins on the binding.
                if (node_pattern.name == null or node_pattern.labels.len != 0 or node_pattern.props != null or
                    chain.name != null or q.path_variable != null or chain.is_optional or chain.is_shortest)
                {
                    all_vars_bound = false;
                    break;
                }
                if (node_pattern.name) |var_name| {
                    // Check if this variable is in the bindings
                    var found = false;
                    for (binding_names, binding_values) |name, value| {
                        if (std.mem.eql(u8, name, var_name) and value == .Node) {
                            try bound_var_env_names.append(allocator, var_name);
                            try bound_var_env_values.append(allocator, value);
                            found = true;
                            break;
                        }
                    }
                    if (!found) {
                        all_vars_bound = false;
                        break;
                    }
                }
            }
        }
    }

    // If there's no MATCH clause, just evaluate RETURN with bindings
    // CANARY: REQ=REQ-GQL-WITH-WHERE-001; FEATURE="ChainedWITHWithWHERE"; ASPECT=WhereEvaluation; STATUS=TESTED; TEST=geodetestlab/specs/gql_query_comprehensive.yml; OWNER=execution; UPDATED=2025-12-24
    if (q.match.chains.len == 0 and binding_names.len > 0) {
        // SONNY-3040: this evaluates the part's WITH, WHERE and RETURN only;
        // a CREATE, MERGE, SET, REMOVE or DELETE here was dropped.
        try match_operations.refuseUnappliedWrites(q, .{});
        const combined = try combineBindingParams(allocator, context, binding_names, binding_values);
        defer if (combined.owns) {
            allocator.free(combined.names);
            allocator.free(combined.values);
        };

        // Start with input bindings
        var current_names: []const []const u8 = binding_names;
        var current_values: []const Value = binding_values;
        // SONNY-6483 (1): the WITH's bindings are this call's; they were
        // never freed (once per incoming row of a chain).
        var with_names: std.ArrayList([]const u8) = .empty;
        defer with_names.deinit(allocator);
        var with_values: std.ArrayList(Value) = .empty;
        defer with_values.deinit(allocator);
        // SONNY-6483 (1): the result borrows its cells, so what an item
        // computes is lent from the statement's scratch arena.
        const lent = value_utilities.lentAllocator(allocator);

        // CANARY: REQ=REQ-GQL-WITH-CHAIN-002; FEATURE="ChainedWithClauseExecution"; ASPECT=BindingTransform; STATUS=TESTED; TEST=geodetestlab/specs/gql_query_comprehensive.yml; OWNER=execution; UPDATED=2025-12-24
        // If there's a WITH clause, first transform bindings by evaluating WITH items
        if (q.with_clause) |with_clause| {
            const env_for_with = Env{
                .allocator = allocator,
                .names = binding_names,
                .values = binding_values,
                .param_names = combined.names,
                .param_values = combined.values,
                .exec_context = exec_ctx,
            };

            // Evaluate WITH items to create new bindings
            try with_names.ensureTotalCapacity(allocator, with_clause.items.len);
            try with_values.ensureTotalCapacity(allocator, with_clause.items.len);

            for (with_clause.items) |item| {
                const val = try eval.evalExpr(lent, item.expr, env_for_with);
                const name = item.boundName();
                with_names.appendAssumeCapacity(name);
                with_values.appendAssumeCapacity(val);
            }

            current_names = with_names.items;
            current_values = with_values.items;
        }

        const env = Env{
            .allocator = allocator,
            .names = current_names,
            .values = current_values,
            .param_names = combined.names,
            .param_values = combined.values,
            .exec_context = exec_ctx,
        };

        // Check WHERE clause - if it evaluates to false, return empty result
        if (q.where_clause) |where_expr| {
            const where_result = try eval.evalCondition(where_expr, env);
            const passes_filter = switch (where_result) {
                .Bool => |b| b,
                else => false,
            };
            if (!passes_filter) {
                const items = q.ret.items;
                const columns = try generateUniqueColumnNames(allocator, items);
                // SONNY-6498: the names, when the rows cannot be had.
                errdefer freeColumnNames(allocator, columns);
                return ExecutionResult{
                    .columns = columns,
                    .rows = try allocator.alloc([]Value, 0),
                    .flags = std.ArrayList([]const u8).empty,
                };
            }
        }

        // Create a single row by evaluating RETURN expressions with (transformed) bindings
        const items = q.ret.items;
        const row = try allocator.alloc(Value, items.len);
        errdefer allocator.free(row);
        for (items, 0..) |item, i| {
            row[i] = try eval.evalExpr(lent, item.expr, env);
        }
        const columns = try generateUniqueColumnNames(allocator, items);
        errdefer freeColumnNames(allocator, columns);

        var rows = try allocator.alloc([]Value, 1);
        rows[0] = row;

        return ExecutionResult{
            .columns = columns,
            .rows = rows,
            .flags = std.ArrayList([]const u8).empty,
        };
    }

    // If all MATCH variables are bound, we can skip matching and just evaluate RETURN
    // CANARY: REQ=REQ-GQL-WITH-WHERE-002; FEATURE="BoundVarsWithWHERE"; ASPECT=WhereEvaluation; STATUS=TESTED; TEST=geodetestlab/specs/gql_query_comprehensive.yml; OWNER=execution; UPDATED=2025-12-24
    if (all_vars_bound and bound_var_env_names.items.len > 0) {
        // SONNY-3040: as above, this applies no write.
        try match_operations.refuseUnappliedWrites(q, .{});
        const items = q.ret.items;
        const columns = try generateUniqueColumnNames(allocator, items);

        const combined = try combineBindingParams(allocator, context, binding_names, binding_values);
        defer if (combined.owns) {
            allocator.free(combined.names);
            allocator.free(combined.values);
        };

        const env = Env{
            .allocator = allocator,
            .names = bound_var_env_names.items,
            .values = bound_var_env_values.items,
            .param_names = combined.names,
            .param_values = combined.values,
            .exec_context = exec_ctx,
        };

        // Check WHERE clause first - if it evaluates to false, return empty result
        if (q.where_clause) |where_expr| {
            const where_result = try eval.evalCondition(where_expr, env);
            const passes_filter = switch (where_result) {
                .Bool => |b| b,
                else => false,
            };
            if (!passes_filter) {
                // WHERE clause failed, return empty result
                return ExecutionResult{
                    .columns = columns,
                    .rows = try allocator.alloc([]Value, 0),
                    .flags = std.ArrayList([]const u8).empty,
                };
            }
        }

        // Create a single row by evaluating RETURN expressions with bound variables
        var row = try allocator.alloc(Value, items.len);

        for (items, 0..) |item, i| {
            row[i] = try eval.evalExpr(allocator, item.expr, env);
        }

        var rows = try allocator.alloc([]Value, 1);
        rows[0] = row;

        return ExecutionResult{
            .columns = columns,
            .rows = rows,
            .flags = std.ArrayList([]const u8).empty,
        };
    }

    // Otherwise, execute the query normally with bindings available as parameters
    // Execute the full query with bindings passed as parameters
    const combined = try combineBindingParams(allocator, context, binding_names, binding_values);
    defer if (combined.owns) {
        allocator.free(combined.names);
        allocator.free(combined.values);
    };
    // CANARY: REQ=REQ-MULTI-GRAPH-012; FEATURE="MultiGraphIsolation"; ASPECT=QueryExecution; STATUS=TESTED; TEST=geodetestlab/specs/multi_graph.yml; OWNER=engine; UPDATED=2025-12-22
    // CANARY: REQ=REQ-SONNY-6645-CHAINED-INITIAL-WITH; FEATURE="ChainedWithClauseExecution"; ASPECT=InitialWithInChainedPart; STATUS=TESTED; TEST=tests/test_sonny6645_query_followups.zig; OWNER=execution; UPDATED=2026-11-16
    // SONNY-6645 item 1: a chained part that starts with a WITH and then
    // matches (`WITH 1 AS a WITH a, 2 AS b MATCH (n) ...`) binds the WITH's
    // values as parameters for its MATCH, WHERE and RETURN, as the same part
    // does at the start of a statement (`executeQueryWithContext`, SONNY-3139
    // C1). It went to the legacy executor with the WITH read as a projection
    // of the matched rows: the MATCH variables read NULL and a WHERE on the
    // WITH's values matched nothing.
    if (write_shape.bindsInitialWithRead(q)) return executeWithInitialWith(allocator, q, context, combined.names, combined.values, .query);
    // Extract current graph from session context for graph-isolated query execution
    const current_graph = if (context.session_state) |session| session.graph else null;
    return executeMatchQueryImpl(allocator, q, combined.names, combined.values, q.inline_let_bindings, current_graph);
}

/// Execute a Common Table Expression (CTE) and return its result as a Value.
/// Simple CTEs execute their body query once. Recursive CTEs use iterative
/// fixpoint evaluation: execute the anchor, then repeatedly execute the recursive
/// term with the working set until no new rows are produced or depth limit is hit.
/// CANARY: REQ=REQ-GQL-CTE-005; FEATURE="CTEExecution"; ASPECT=Evaluator; STATUS=TESTED; TEST=tests/e2e_recursive_queries.zig; OWNER=execution; UPDATED=2026-06-10
fn executeCTE(
    allocator_in: std.mem.Allocator,
    cte: ast.CommonTableExpression,
    context: ExecutionContext,
    param_names: []const []const u8,
    param_values: []const Value,
) anyerror!Value {
    // SONNY-6496 item 2: a CTE's value is bound for the whole statement, and
    // what its body and its iterations compute is the statement's scratch
    // arena's (`value_utilities.lentAllocator`). On the result allocator the
    // body results, every iteration's working set and the value itself were
    // never freed.
    const allocator = value_utilities.lentAllocator(allocator_in);
    switch (cte.body) {
        .simple => |body_query| {
            // Simple CTE: execute body query and convert result to Value.List of Value.Map
            var cte_ctx = context;
            cte_ctx.query_param_names = param_names;
            cte_ctx.query_param_values = param_values;
            const result = try executeQueryWithContext(allocator, body_query.*, cte_ctx);
            return cteResultToValue(allocator, result);
        },
        .recursive => |rec| {
            // Recursive CTE: fixpoint iteration
            // 1. Execute anchor query
            var cte_ctx = context;
            cte_ctx.query_param_names = param_names;
            cte_ctx.query_param_values = param_values;
            const anchor_result = try executeQueryWithContext(allocator, rec.anchor.*, cte_ctx);

            // Accumulate all rows: start with anchor results
            var all_rows = try std.ArrayList([]Value).initCapacity(allocator, anchor_result.rows.len);
            for (anchor_result.rows) |row| {
                try all_rows.append(allocator, row);
            }

            // Working set = current iteration's new rows
            var working_rows = try std.ArrayList([]Value).initCapacity(allocator, anchor_result.rows.len);
            for (anchor_result.rows) |row| {
                try working_rows.append(allocator, row);
            }

            // UNION keeps a row not seen before (22.12), by `RowSet`'s key.
            var seen = set_operations.RowSet.init(allocator);
            defer seen.deinit();
            if (!rec.union_all) for (anchor_result.rows) |row| {
                (try seen.copies(row)).left = 1;
            };

            const columns = anchor_result.columns;
            const max_depth: u32 = RECURSIVE_CTE_MAX_ITERATIONS;
            var iteration: u32 = 0;

            // Iterate: execute recursive term with working set as the CTE reference
            while (working_rows.items.len > 0 and iteration < max_depth) {
                iteration += 1;
                try read_budget.check();

                // Build the CTE value from current working rows for self-reference
                const working_result = ExecutionResult{
                    .columns = columns,
                    .rows = working_rows.items,
                    .flags = std.ArrayList([]const u8).empty,
                };
                const cte_val = try cteResultToValue(allocator, working_result);

                // Execute recursive term with CTE name bound to working set
                var rec_param_names = try std.ArrayList([]const u8).initCapacity(allocator, param_names.len + 1);
                defer rec_param_names.deinit(allocator);
                for (param_names) |pn| try rec_param_names.append(allocator, pn);
                try rec_param_names.append(allocator, cte.name);

                var rec_param_values = try std.ArrayList(Value).initCapacity(allocator, param_values.len + 1);
                defer rec_param_values.deinit(allocator);
                for (param_values) |pv| try rec_param_values.append(allocator, pv);
                try rec_param_values.append(allocator, cte_val);

                var rec_ctx = context;
                rec_ctx.query_param_names = rec_param_names.items;
                rec_ctx.query_param_values = rec_param_values.items;

                const rec_result = try executeQueryWithContext(allocator, rec.recursive_term.*, rec_ctx);

                // Clear working set and replace with new rows
                working_rows.clearRetainingCapacity();
                if (rec_result.rows.len == 0) break;

                for (rec_result.rows) |row| {
                    try read_budget.check();
                    if (!rec.union_all) {
                        // UNION: skip duplicate rows
                        const c = try seen.copies(row);
                        if (c.left != 0) continue;
                        c.left = 1;
                    }
                    try working_rows.append(allocator, row);
                    try all_rows.append(allocator, row);
                }
            }

            // Convert accumulated results to Value.List
            const final_result = ExecutionResult{
                .columns = columns,
                .rows = try all_rows.toOwnedSlice(allocator),
                .flags = std.ArrayList([]const u8).empty,
            };
            return cteResultToValue(allocator, final_result);
        },
    }
}

/// Convert an ExecutionResult into a Value.List of Value.Map entries.
/// Each row becomes a Map with column names as keys.
fn cteResultToValue(allocator: std.mem.Allocator, result: ExecutionResult) !Value {
    var rows = try allocator.alloc(Value, result.rows.len);
    for (result.rows, 0..) |row, i| {
        var map = std.StringHashMap(Value).init(allocator);
        for (result.columns, 0..) |col, j| {
            if (j < row.len) {
                try map.put(col, row[j]);
            }
        }
        rows[i] = .{ .Map = map };
    }
    return .{ .List = rows };
}

// CANARY: REQ=REQ-SONNY-3248-LET-SCOPE; FEATURE="ParameterBinding"; ASPECT=LetShadowsRequest; STATUS=TESTED; TEST=tests/test_sonny_write_allowlist_r4b.zig; OWNER=engine; UPDATED=2026-09-29
/// SONNY-3248: bind each `LET $x = <expr>` of `lets` among the parameters
/// (`names`, `values`), in order, each evaluated with the parameters and the
/// LETs before it. Round 4b-1b (review I-E): a LET that names a parameter
/// the request supplies, or an earlier LET, replaces its value. It was
/// appended after it, and a lookup finds the first: `LET $a = 5 MATCH (n)
/// WHERE n.i = $a` read the request's $a, while the SKIP / LIMIT resolution
/// read the LET's, so one statement read two values of $a.
pub fn bindLetParams(allocator: std.mem.Allocator, lets: []const ast.LetBinding, exec_ctx: ?*ExecutionContext, names: *std.ArrayList([]const u8), values: *std.ArrayList(Value)) !void {
    for (lets) |binding| {
        const let_env = Env{
            .names = &.{},
            .values = &.{},
            .param_names = names.items,
            .param_values = values.items,
            .allocator = allocator,
            .exec_context = exec_ctx,
        };
        // The statement's (`lentAllocator`), as a FOR's list is: `LET $p = [1]
        // ...` leaked the list on every run.
        const value = try eval.evalExpr(value_utilities.lentAllocator(allocator), binding.value, let_env);
        for (names.items, 0..) |name, i| {
            if (std.mem.eql(u8, name, binding.variable)) {
                values.items[i] = value;
                break;
            }
        } else {
            try names.append(allocator, binding.variable);
            try values.append(allocator, value);
        }
    }
}

pub fn executeQueryWithContext(allocator: std.mem.Allocator, q_in: ast.Query, context: ExecutionContext) !ExecutionResult {
    const exec_ctx: *ExecutionContext = @constCast(&context);
    // SONNY-6496: a `WITH *` followed by the part's RETURN passes on every
    // variable, as in a chain (`executeQueryChain`, SONNY-3388); it passed
    // none, so `MATCH (n) WITH * RETURN n.t` answered NULL.
    var star_arena = std.heap.ArenaAllocator.init(allocator);
    defer star_arena.deinit();
    var q = if (q_in.next_query == null and !q_in.is_initial_with) try expandWithStar(star_arena.allocator(), q_in, &.{}) else q_in;
    q = try expandReturnStar(star_arena.allocator(), q);
    // Here too, before the planned read takes the patterns.
    q = try match_operations.mergeRepeatedNodes(star_arena.allocator(), q) orelse q;
    const prev_ctx = execution.pushActiveContext(&context);
    defer execution.popActiveContext(prev_ctx);

    // geode#875 RC-6: install a per-query row-invariant knn() memo across the
    // WHOLE read/write dispatch (planned-read runtime AND the legacy executor).
    // A `WHERE id(n) IN knn(q)` over N candidate rows otherwise re-runs the O(n)
    // brute-force scan once per row (O(n²)); with the memo the variable-free
    // knn() is scanned once and reused for every row. Torn down on return, and
    // AST addresses are never reused within a query, so a cached hit is always
    // the same call site's constant result.
    var knn_memo = eval.KnnMemo{ .allocator = allocator };
    const prev_knn_memo = eval.pushKnnMemo(&knn_memo);
    defer {
        eval.popKnnMemo(prev_knn_memo);
        knn_memo.deinit();
    }
    // CANARY: REQ=REQ-GQL-CHAIN; FEATURE="Query Chaining via WITH"; ASPECT=Execution; STATUS=TESTED; TEST=graph_algorithms; OWNER=execution; UPDATED=2026-01-17

    // Evaluate LET bindings first and add them to parameter environment
    // GAP-0220 FIX: Use try for proper error propagation
    var param_names = std.ArrayList([]const u8).empty;
    defer param_names.deinit(allocator);
    // GAP-0220 FIX: Use try for proper error propagation
    var param_values = std.ArrayList(Value).empty;
    defer param_values.deinit(allocator);

    if (context.query_param_names.len != 0) {
        std.debug.assert(context.query_param_names.len == context.query_param_values.len);
        for (context.query_param_names, context.query_param_values) |name, value| {
            try param_names.append(allocator, name);
            try param_values.append(allocator, value);
        }
    }

    // CANARY: REQ=REQ-SONNY-3248-LET-SCOPE; FEATURE="ParameterBinding"; ASPECT=LetChain; STATUS=TESTED; TEST=tests/test_sonny_write_allowlist_r4b.zig; OWNER=engine; UPDATED=2026-09-28
    // SONNY-3248 (round 4b-1 review I-6): each LET is evaluated with the
    // request's parameters and the LETs before it, in order. It was
    // evaluated with no parameter at all, so `LET $a = 2, $b = $a + 1`
    // bound $b to null (and `LET $x = $p` read $p as null), while
    // `param_check` accepted both.
    try bindLetParams(allocator, q.let_bindings, exec_ctx, &param_names, &param_values);

    // CANARY: REQ=REQ-GQL-CTE-004; FEATURE="CTEExecution"; ASPECT=QueryWiring; STATUS=TESTED; TEST=tests/e2e_recursive_queries.zig; OWNER=execution; UPDATED=2026-06-10
    // Evaluate CTEs (WITH [RECURSIVE] name AS (...)) and bind results as parameters
    if (q.cte_list) |cte_list| {
        for (cte_list.ctes) |cte| {
            const cte_result = try executeCTE(allocator, cte, context, param_names.items, param_values.items);
            try param_names.append(allocator, cte.name);
            try param_values.append(allocator, cte_result);
        }
    }

    // SONNY-3139 (C1): a read that starts with a WITH before its MATCH runs
    // with the WITH's values bound as parameters, as a write does (the query
    // dispatcher binds a write's, under PROFILE too). The WITH was run as a
    // projection of the matched rows, so the MATCH's WHERE and RETURN could
    // not see its values, and a WITH after the MATCH replaced it.
    if (write_shape.bindsInitialWithRead(q)) return executeWithInitialWith(allocator, q, context, param_names.items, param_values.items, .query);

    // Check for GROUP BY validation first
    // CANARY: REQ=REQ-GQL-CHAIN-FIX-003; FEATURE="QueryChainingGroupByFix"; ASPECT=SkipValidation; STATUS=TESTED; TEST=geodetestlab/specs/gql_query_comprehensive.yml; OWNER=execution; UPDATED=2025-12-26
    // Skip validateGroupBy when ret.items is the same as with_clause.items (query chaining mode).
    // In this case, the WITH clause handles aggregation, and ret is just an artifact of chaining.
    const is_chaining_return = if (q.with_clause) |wc| q.ret.items.ptr == wc.items.ptr and q.ret.items.len == wc.items.len else false;
    // A FOR's RETURN (`ret` here is a copy of it) is validated with the FOR's
    // own GROUP BY when it runs (`executeForReturn`).
    const is_for_return = q.for_statement != null and q.match.chains.len == 0;
    if (!is_chaining_return and !is_for_return) {
        // SONNY-6383 item 3: the RETURN's own GROUP BY, not a WITH's
        // (`returnStageGroupBy`): `WITH g, count(*) AS c GROUP BY g RETURN
        // g, sum(c)` mixed an aggregate and a plain item with no GROUP BY of
        // its own and was accepted.
        try validateGroupBy(q.ret, q.returnStageGroupBy());
        // GAP-0914: reject GROUP BY keys that resolve to nothing instead of
        // silently collapsing every row into one null group.
        try execution.validateGroupByResolvable(q);
        // GAP-0926: reject nested aggregates (sum(avg(...))) — always invalid,
        // previously silently NULL.
        try execution.validateNoNestedAggregate(q.ret);
        // SONNY-2683: refuse a RETURN that groups or filters after a CREATE,
        // MERGE, DELETE or procedure CALL, before a read fast path answers it
        // and before anything is written.
        try match_operations.validateGroupedReturnShape(q);
    }

    // COUNT_PUSHDOWN: short-circuit unlabeled `MATCH (n) RETURN count(n)` /
    // `count(*)` before the planned-read runtime materializes one binding
    // row per node. The fast-path delegates to `store.countNodesForGraph`
    // and returns a single-row result. See
    // `match_operations.countNodesFastPath` and
    // docs/audit/bugfix-shell-count-nodes-triage.md for the full rationale.
    const count_pushdown_graph = if (context.session_state) |session| session.graph orelse "default" else "default";
    // GAP-0840: the count / property-aggregate / top-K fast paths below all read
    // tenant-scoped GRAPH DATA, and each requires `q.match.chains.len == 1` (a
    // MATCH over a label) as a precondition — see
    // `analyzeCountFastPath` / `propertyAggregateFastPath` / `topKOrderedFastPath`
    // in match_operations.zig. We therefore resolve the tenant scope through the
    // shared strict-tenancy decision ONLY when the query actually has a MATCH
    // pattern (graph-data access), gating the whole fast-path block on
    // `q.match.chains.len > 0`.
    //
    // This narrowing fixes GAP-0840 over-rejection: a tenant-AGNOSTIC, store-free
    // query (`RETURN 1`, the `RETURN 1 AS x` liveness probe, any bare scalar
    // RETURN) has NO MATCH chain, so it must NOT call `resolveTenantFilter` and
    // must NOT be rejected in strict mode.
    //
    // It does NOT reopen the bypass that 177af0b8 closed: the gate is precisely
    // the precondition that lets any fast path fire (without a MATCH chain all
    // three `*FastPath` calls return null anyway), so every genuine
    // count/sum/avg/min/max/top-K read over a label still flows through
    // `resolveTenantFilter` and `try`-propagates `error.TenantScopeRequired` in
    // strict mode. The normal (non-fast-path) MATCH read remains guarded by
    // `getSessionTenantFilter` -> `resolveTenantFilter` downstream.
    // GAP-ENT-0044/0045 (T5): install the READ-executor budget + cancel scope
    // around the whole read dispatch — the fast-path scan loops below poll
    // read_budget.check() (prompt clean aborts), and the heavy materializers
    // (planned_read_runtime / legacy) additionally run on a METERED allocator
    // so their working set is charged net-live and hard-capped. Write-carrying
    // shapes keep the GAP-ENT-0040 write budget installed further down
    // (mutation atomicity semantics differ); the two scopes never coexist.
    //
    // CANARY: REQ=REQ-GEODE-875-KNN-SCAN-CANCELLABLE; FEATURE="VectorKnn"; ASPECT=ReadBudgetPoll; STATUS=TESTED; TEST=tests/test_vector_knn_silent_failures.zig; OWNER=execution; UPDATED=2026-08-29
    // geode#875 (i): the scope used to require `q.match.chains.len > 0`, so a
    // MATCH-FREE read whose work happens inside an expression — the production
    // shape `RETURN knn('embedding', $q, 10, 'l2')`, an O(resident-nodes)
    // brute-force scan — installed NO scope and was therefore uncancellable no
    // matter how many poll sites the evaluator grew. The gate is now
    // "non-write", not "has a MATCH": every write-carrying shape (with or
    // without a MATCH) still keeps the GAP-ENT-0040 write budget below, so the
    // two scopes still never coexist.
    // SONNY-3040: a chained part's CREATE or MERGE runs as MATCH ... CREATE
    // or MERGE (`chainedWriteAsOneQuery`): a write too, and so is a WITH ..
    // FOR whose body writes.
    const chain_writes = (q.next_query != null or q.for_statement != null) and query_traits.isQueryMutating(&q);
    const write_carrying = q.set_clauses.len > 0 or q.remove_clauses.len > 0 or
        q.delete_items.len > 0 or q.create_pattern != null or q.merge_statement != null or chain_writes;
    // SONNY-6747: a write query's nested queries (chained parts, CALL bodies)
    // are part of the write: no read scope inside it (`beginWriteWindow`).
    const write_window: ?read_budget.WriteWindow = if (write_carrying) read_budget.beginWriteWindow() else null;
    defer if (write_window) |w| read_budget.endWriteWindow(w);
    var read_scope = read_budget.Scope.init();
    var read_wrapper: read_budget.MeteredAllocator = .{ .inner = allocator };
    const read_scope_active = !write_carrying and read_budget.beginStatementScope(&read_scope);
    defer if (read_scope_active) read_budget.endScope(&read_scope);
    const read_metered = if (read_scope_active) read_budget.meter(&read_scope, &read_wrapper, allocator) else allocator;

    if (q.match.chains.len > 0) {
        const count_pushdown_tenant = try tenancy.resolveTenantFilter(context.tenant_id);
        if (try match_operations.countNodesFastPath(allocator, q, count_pushdown_graph, count_pushdown_tenant)) |fast_result| {
            return fast_result;
        }
        // GAP-ENT-0002: O(1) edge-count fast path for untyped directed
        // `MATCH ()-[r]->() RETURN count(r|*)`. Mirrors countNodesFastPath —
        // intercept before planned_read_runtime materializes ~14M rows.
        if (try match_operations.countEdgesFastPath(allocator, q, count_pushdown_graph, count_pushdown_tenant)) |fast_result| {
            return fast_result;
        }
        // Filtered count: `MATCH (n:L) WHERE n.<k> OP lit RETURN count(n|*)`.
        // A bare count(n) is O(1) (countNodesFastPath above); a WHERE drops it
        // off that path and onto the general executor, which materializes one
        // FULL node binding row per node then counts (O(N) materialize-then-
        // count). Stream the label posting instead: read only the predicate key
        // per slot and tally — NO row materialization (getPathRowsMaterialized
        // stays 0). Declines (→ general path) on non-simple WHERE / RLS / tenant
        // shapes it cannot serve identically.
        if (try match_operations.countFilteredFastPath(allocator, q, count_pushdown_graph, count_pushdown_tenant)) |fast_result| {
            return fast_result;
        }
        // GAP-0811 Task 2.2: property-aggregate fast-path
        // (`sum/avg/min/max(p.<key>)`) — skips materializeNode and reads only
        // the aggregated property (plus optional WHERE property).
        if (try match_operations.propertyAggregateFastPath(allocator, q, count_pushdown_graph, count_pushdown_tenant)) |fast_result| {
            return fast_result;
        }
        // GAP-ENT-0043 T1: INDEX-SERVED GROUP BY / DISTINCT / count-by-value —
        // when the single group key is an indexed property and the aggregates
        // are count-only, serve O(distinct) from the exact-property index
        // postings (zero node materialization, zero per-node reads). Declines
        // (null) → the streaming scan below serves the same shape soundly.
        if (try match_operations.indexServedGroupByFastPath(allocator, q, count_pushdown_graph, count_pushdown_tenant)) |fast_result| {
            return fast_result;
        }
        // GAP-ENT-0002 Phase 2c: streaming GROUP BY / DISTINCT fast path —
        // accumulates per-group AggAcc during the label scan, O(groups) space.
        // Intercepts before planned_read_runtime materializes O(nodes) rows.
        if (try match_operations.groupByAggregateFastPath(allocator, q, count_pushdown_graph, count_pushdown_tenant)) |fast_result| {
            return fast_result;
        }
        // H3-P3: ORDERED-INDEX fast path — when `(Label,key)` has a registered +
        // eligible value-ordered index on ALL shards, serve `ORDER BY key LIMIT`
        // from the index (16-shard k-way merge, early-terminate at LIMIT) instead
        // of the full-label top-K heap below. Returns null (→ heap fallback) on
        // any gate miss, so a miss is only slower, never wrong.
        if (try match_operations.orderedScanFastPath(allocator, q, count_pushdown_graph, count_pushdown_tenant)) |fast_result| {
            return fast_result;
        }
        // GAP-0812 Task 3.1: bounded-heap streaming top-K for
        // `MATCH (p:<L>) RETURN p.<key> ORDER BY p.<key> LIMIT K` — walks the
        // label posting list once with a K-bounded heap over the ordered
        // property, skipping materialize-every-node + full-sort + trim.
        if (try match_operations.topKOrderedFastPath(allocator, q, count_pushdown_graph, count_pushdown_tenant)) |fast_result| {
            return fast_result;
        }
    }

    // REQ-RLS-DDL-001 / GAP-0510: planned_read_runtime.executeIfSupported is
    // an RLS-blind fast path — it bypasses passesRLSFilter entirely and reads
    // labelled nodes straight from the storage adapter. When an RLS engine is
    // active for the current session, route around it to the legacy executor
    // (which calls passesRLSFilter for every candidate node). This mirrors the
    // GAP-0805 RLS-aware reclassification at quic_connection_handler.zig:3565.
    if (!match_operations.wouldEvaluateRLS()) {
        if (read_scope_active) {
            // T5: the planned-read materializer runs on the metered allocator.
            // Its per-row loops also poll read_budget.check(); the allocator is
            // the hard backstop for any un-instrumented allocation path.
            const planned_opt = planned_read_runtime.executeIfSupported(read_metered, &q, context, param_names.items, param_values.items) catch |err| {
                if (read_scope.exceeded and err == error.OutOfMemory) return error.ReadQueryBudgetExceeded;
                return err;
            };
            if (planned_opt) |planned_result| {
                var owned_result = planned_result;
                // The metered wrapper dies with THIS frame: re-point any
                // allocator-capturing result fields at the original allocator
                // (pass-through memory — freeing via the inner is legal).
                repointResultAllocators(&owned_result, allocator);
                if (read_scope.exceeded) {
                    // A catch-and-continue site may have swallowed the
                    // backstop's refusal: a tripped scope NEVER returns success.
                    owned_result.deinit(allocator);
                    return error.ReadQueryBudgetExceeded;
                }
                return owned_result;
            }
        } else if (try planned_read_runtime.executeIfSupported(allocator, &q, context, param_names.items, param_values.items)) |planned_result| {
            return planned_result;
        }
    }

    // GAP (write-path OOM, 2026-07-04): install the write-executor working-set
    // budget around the LEGACY dispatch of any write-carrying MATCH shape
    // (SET / REMOVE / DELETE / MATCH..CREATE / MATCH..MERGE — the family whose
    // candidate materialization is O(label)). While the scope is active:
    //   * the dispatch runs on a pass-through METERED allocator (net-live
    //     query-side accounting: candidate lists, env arrays, eval scratch,
    //     rows) — memory is still owned by `allocator`, so the caller frees
    //     the returned ExecutionResult exactly as before;
    //   * graph_store charges detached scan-box adoptions (the O(graph)
    //     resident-growth family from the incident) via the same scope;
    //   * the executor's candidate loops poll write_budget.check() and abort
    //     with error.WriteQueryBudgetExceeded once live > budget — polled
    //     BETWEEN candidates, before a candidate's mutation, so per-node
    //     atomicity holds at the abort (no statement-level rollback exists on
    //     the legacy autocommit path — pre-existing semantics);
    //   * as a hard backstop the metered allocator refuses NEW memory once
    //     tripped, so an un-instrumented path degrades to OutOfMemory which is
    //     translated here — the OOM killer is never the arbiter.
    // Covered point-write shapes were already served engine-direct inside
    // executeMatchQueryImpl (pointWriteFastPath) and stay far below any budget.
    const budget_write_carrying = q.match.chains.len > 0 and
        (q.set_clauses.len > 0 or q.remove_clauses.len > 0 or q.delete_items.len > 0 or
            q.create_pattern != null or q.merge_statement != null or chain_writes);
    if (budget_write_carrying) {
        var budget_scope = write_budget.Scope.init();
        var metered: write_budget.MeteredAllocator = .{ .inner = allocator };
        const meter = budget_scope.budget_bytes != write_budget.unlimited;
        // SONNY-1841: install the write scope whenever the budget is finite OR a
        // per-stream/watchdog cancel source is present — a write-carrying
        // mutation MUST poll cancellation (so an abandoned mutation aborts and
        // releases the per-graph write lock) even when the memory budget is
        // disabled (GEODE_WRITE_EXECUTOR_BUDGET_MB=0). Metering is enabled only
        // when the budget is finite; a cancel-only scope runs on the caller's
        // allocator (no MeteredAllocator wrapper, so no repoint is needed).
        const scope_active = meter or
            budget_scope.cancel != null or budget_scope.watchdog_cancel != null or
            budget_scope.statement_cancel != null;
        if (scope_active) {
            write_budget.beginScope(&budget_scope);
            defer write_budget.endScope(&budget_scope);
            if (meter) {
                var result = runQueryParts(write_budget.meter(&budget_scope, &metered, allocator), q, context, param_names.items, param_values.items) catch |err| {
                    if (budget_scope.exceeded and err == error.OutOfMemory) return error.WriteQueryBudgetExceeded;
                    return err;
                };
                // T5 follow-up hardening: same allocator-escape repoint as the
                // read scope (a MATCH..CREATE RETURN result can carry
                // variable_bindings whose managed map captured the metered
                // wrapper — dangling once this frame returns).
                repointResultAllocators(&result, allocator);
                if (budget_scope.exceeded) {
                    // A catch-and-continue site may have swallowed the backstop's
                    // refusal: a tripped scope NEVER returns success.
                    result.deinit(allocator);
                    return error.WriteQueryBudgetExceeded;
                }
                return result;
            }
            // Cancel-only scope (budget disabled): the executor's write-side
            // candidate/apply loops poll write_budget.check() and abort with
            // error.WriteQueryCancelled at a safe boundary, unwinding to release
            // the write lock. No metering, so run on the caller's allocator.
            return executeLegacyQueryWithResolvedParams(allocator, q, context, param_names.items, param_values.items);
        }
    }

    // T5: legacy READ dispatch runs metered under the read scope (its
    // candidate loops poll read_budget.check() next to the write polls).
    if (read_scope_active) {
        var legacy_result = runQueryParts(read_metered, q, context, param_names.items, param_values.items) catch |err| {
            if (read_scope.exceeded and err == error.OutOfMemory) return error.ReadQueryBudgetExceeded;
            return err;
        };
        repointResultAllocators(&legacy_result, allocator);
        if (read_scope.exceeded) {
            legacy_result.deinit(allocator);
            return error.ReadQueryBudgetExceeded;
        }
        return legacy_result;
    }

    return executeLegacyQueryWithResolvedParams(allocator, q, context, param_names.items, param_values.items);
}

/// A query of several parts runs in a region of its own.
fn runQueryParts(allocator: std.mem.Allocator, q: ast.Query, context: ExecutionContext, names: []const []const u8, values: []const Value) anyerror!ExecutionResult {
    if (q.next_query == null and q.for_statement == null) return executeLegacyQueryWithResolvedParams(allocator, q, context, names, values);
    return row_region.overStatement(allocator, executeLegacyQueryWithResolvedParams, .{ q, context, names, values });
}

/// T5 (GAP-ENT-0044): re-point allocator-CAPTURING result fields at the
/// original allocator after a metered dispatch. The metered wrapper is a
/// stack local of the dispatching frame; its PASS-THROUGH property makes all
/// returned memory the inner allocator's memory (freeing via the inner is
/// legal), but an `std.mem.Allocator` STRUCT stored inside the result
/// (OwnedGraphEntities.allocator, variable_bindings' managed-map allocator)
/// would dangle once the frame returns — result.deinit would then call
/// through a dead vtable pointer (the 2 crashes the gap0044 regression
/// caught). Audited capture sites: ExecutionResult.owned_graph_entities and
/// ExecutionResult.variable_bindings; every other field is unmanaged.
pub fn repointResultAllocators(result: *ExecutionResult, allocator: std.mem.Allocator) void {
    if (result.owned_graph_entities) |entities| entities.setAllocator(allocator);
    if (result.variable_bindings) |bindings| bindings.allocator = allocator;
    // A `Value.Map` in a result row is a managed std.StringHashMap that stored
    // the (stack-local, pass-through) metered allocator; its deinit would call
    // through that dangling wrapper. Repoint every row value's captured
    // allocator at the inner allocator (recurses into nested maps/lists).
    for (result.rows) |row| {
        for (row) |*val| value_utilities.repointValueAllocators(val, allocator);
    }
}

pub fn executeLegacyQueryWithResolvedParams(
    allocator: std.mem.Allocator,
    q: ast.Query,
    context: ExecutionContext,
    resolved_param_names: []const []const u8,
    resolved_param_values: []const Value,
) anyerror!ExecutionResult {
    const exec_ctx: *ExecutionContext = @constCast(&context);
    const param_names = struct { items: []const []const u8 }{ .items = resolved_param_names };
    const param_values = struct { items: []const Value }{ .items = resolved_param_values };

    if (q.next_query) |next_query_ptr| {
        // SONNY-6613 item 3b: MATCH ... WITH ... FOR x IN <list> <write>.
        if (write_shape.matchWithFor(q)) |fr| return executeMatchWithFor(allocator, q, fr.*, context, resolved_param_names, resolved_param_values);
        // CANARY: REQ=REQ-SONNY-3040-CHAINED-WRITES; FEATURE="WriteStep"; ASPECT=ChainDispatch; STATUS=TESTED; TEST=tests/test_sonny3040_chained_writes.zig; OWNER=engine; UPDATED=2026-09-27
        // SONNY-3040: MATCH ... WITH ... CREATE or MERGE is MATCH ... CREATE
        // or MERGE over the WITH's rows; it runs as that. Any other chain
        // whose later part writes is refused before any part runs: the chain
        // executor never applied the write.
        if (write_shape.chainedWriteAsOneQuery(q)) |one| {
            var result = try executeLegacyQueryWithResolvedParams(allocator, one, context, resolved_param_names, resolved_param_values);
            errdefer result.deinit(allocator);
            // The statement's SKIP and LIMIT are the last part's, which the
            // statement dispatcher (reading the first part) does not see.
            const start = resolveLimitParam(one.offset, one.offset_param, resolved_param_names, resolved_param_values) orelse 0;
            var end = result.rows.len;
            if (resolveLimitParam(one.limit, one.limit_param, resolved_param_names, resolved_param_values)) |lim| {
                end = @min(end, std.math.add(usize, start, lim) catch std.math.maxInt(usize));
            }
            if (start != 0 or end != result.rows.len) try execution.applyRowWindow(allocator, &result, start, end);
            return result;
        }
        try refuseChainedWrites(q);
        return executeQueryChain(allocator, q, next_query_ptr, context);
    }

    // CANARY: REQ=REQ-AUDIT-FOR-AFTER-WITH; FEATURE="WithClause"; ASPECT=WhereBeforeWith; STATUS=TESTED; TEST=tests/test_audit_unwind_removed.zig; OWNER=engine; UPDATED=2026-12-22
    // A read the planner does not take (row-level security, a graph with no
    // storage engine) evaluated the WHERE before a WITH over the WITH's rows,
    // where the MATCH's variables are gone: `MATCH (n) WHERE n.k < 3 WITH n.k
    // AS k ...` kept no row.
    if (q.pre_with_where != null and q.with_clause != null and !q.is_initial_with and q.match.chains.len != 0 and !query_traits.isQueryMutating(&q)) {
        const graph = if (context.session_state) |session| session.graph else null;
        const read = try match_operations.readPatternRows(allocator, q, resolved_param_names, resolved_param_values, q.inline_let_bindings, graph);
        allocator.free(read.items);
        var resolved = context;
        resolved.query_param_names = resolved_param_names;
        resolved.query_param_values = resolved_param_values;
        return finishStagePart(allocator, read.rows, q, resolved);
    }

    // CANARY: REQ=REQ-SONNY-3139-WRITE-SHAPES; FEATURE="WriteShapeValidator"; ASPECT=InitialWithBinding; STATUS=TESTED; TEST=tests/test_sonny3139_write_shapes.zig; OWNER=engine; UPDATED=2026-09-27
    // SONNY-3139 (C1): a part that writes after an initial WITH runs with the
    // WITH's values bound as parameters. The WITH was a projection applied
    // after the traversal had written every matched row (and its WHERE, which
    // was deferred past the WITH, dropped none of them).
    if (write_shape.bindsInitialWith(q)) return executeWithInitialWith(allocator, q, context, resolved_param_names, resolved_param_values, .legacy);

    if (!read_shape.dispatcherCovers(q)) return headOverTable(allocator, q, context, resolved_param_names, resolved_param_values);

    // SONNY-3139: the executor the write-shape validator checked this part
    // against (`write_shape.table`).
    switch (write_shape.queryExecutor(q)) {
        // Check if there's BOTH a MATCH and CREATE pattern (MATCH ... CREATE)
        .match_create => {
            const create_graph = if (context.session_state) |session| session.graph else null;
            // Cluster write routing for MATCH…CREATE (edge attach between matched
            // nodes). At HEAD this reached createEdgeWithGraph with NO gate on every
            // node → permanent silent divergence (2026-06-04 bug doc). Follower →
            // error.ClusterNotLeader; leader resolves endpoints to stable ids and
            // replicates a zero-node GNC2; non-replicable shapes fail closed; the
            // ungated DELETE/REMOVE sub-paths of executeMatchCreateQuery are
            // unreachable in cluster mode (the slice rejects those clauses).
            // CANARY: REQ=REQ-DIST-CLUSTER-REPLICATE-MATCH-CREATE; FEATURE="DistributedCluster"; ASPECT=DispatchRouteMatchCreate; STATUS=TESTED; TEST=tests/test_cluster_replicable_mutations.zig; OWNER=distributed; UPDATED=2026-06-10
            {
                const crud = @import("crud_operations.zig");
                if (try crud.executeClusterMatchCreateIfNeeded(allocator, q, create_graph, context)) |cluster_result| {
                    return cluster_result;
                }
            }
            return executeMatchCreateQuery(allocator, q, param_names.items, param_values.items, create_graph);
        },

        // Check if there's a CREATE pattern (CREATE ... WITH ... SET ... RETURN)
        .create => {
            const create_pattern = q.create_pattern.?;
            const create_graph = if (context.session_state) |session| session.graph else null;
            var created = try executeCreateQuery(allocator, q, create_pattern, null, param_names.items, param_values.items, create_graph);
            // SONNY-6351 item 5 (SONNY-3128 residual): the RETURN's ORDER BY,
            // over the created rows; the statement applies its window. The
            // parser refused the ORDER BY, and the executor never sorted.
            if (q.order_by) |order| {
                execution.sortRowsEx(allocator, &created, order, q.ret.items) catch |err| {
                    created.deinit(allocator);
                    return err;
                };
            }
            return created;
        },

        // GAP #57: Check if there's a MERGE statement in the query chain
        .match_merge, .merge => {
            const merge_stmt = q.merge_statement.?;
            const merge_graph = if (context.session_state) |session| session.graph else null;
            const crud = @import("crud_operations.zig");

            // CANARY: REQ=REQ-SONNY-2694-MATCH-MERGE; FEATURE="WriteBehindAggregate"; ASPECT=MergeOncePerMatchedRow; STATUS=TESTED; TEST=tests/test_sonny2694_write_behind_aggregate.zig; OWNER=engine; UPDATED=2026-09-27
            // MATCH ... MERGE: the MERGE runs once per matched row, with that
            // row's bindings as parameters. SONNY-2694: the bindings are the
            // pattern's own (`readPatternBindings`); they were the RETURN's
            // projection, so behind an aggregating RETURN (one row, no variables)
            // the MERGE ran once with nothing bound: `MATCH (n:G) MERGE (m:M {g:
            // n.g}) RETURN count(*)` merged one (:M {g: null}) and returned 1. A
            // RETURN that aggregates or is DISTINCT is computed by the shared
            // projection over the matched rows, each extended with the nodes its
            // MERGE bound. SONNY-3025: so is a plain RETURN (ISO/IEC 39075:2024
            // 14.11: once per record); it was the last MERGE's RETURN, one row.
            if (q.match.chains.len > 0) {
                // SONNY-2683: refuse a grouped or filtered RETURN before anything
                // is written.
                try match_operations.validateGroupedReturnShape(q);
                // SONNY-3043: this runs the MERGE; a DELETE beside it was
                // dropped. SONNY-3144: a SET or REMOVE after it ran on the
                // matched rows as they were read, before the MERGE, and one on a
                // variable the MERGE binds was dropped (`write_shape.table`).
                try match_operations.refuseUnappliedWrites(q, .{ .merge = true });
                const project_rows = q.ret.items.len != 0;

                var bindings = try match_operations.readPatternBindings(allocator, q, param_names.items, param_values.items, q.inline_let_bindings, merge_graph);
                defer bindings.deinit(allocator);
                const match_result = &bindings.rows;
                // A MERGE that creates moves the store's map entries the rows
                // point to.
                try match_operations.stabilizeBindings(allocator, match_result);

                // The node variables the MERGE binds that the MATCH does not, and
                // `created`, as its own RETURN names them (`executeMerge`).
                var merged_names = std.ArrayList([]const u8).empty;
                defer merged_names.deinit(allocator);
                if (project_rows) {
                    const add = struct {
                        fn name(alloc: std.mem.Allocator, list: *std.ArrayList([]const u8), bound: []const []const u8, n: []const u8) !void {
                            for (bound) |col| if (std.mem.eql(u8, col, n)) return;
                            for (list.items) |seen| if (std.mem.eql(u8, seen, n)) return;
                            try list.append(alloc, n);
                        }
                    };
                    for (merge_stmt.pattern.chains) |chain| {
                        if (chain.head) |head| if (head.name) |n| try add.name(allocator, &merged_names, match_result.columns, n);
                        // SONNY-3025: a relationship MERGE's variables too
                        // (`MERGE (a)-[r:R]->(b) RETURN r`).
                        for (chain.hops) |hop| {
                            for ([_]?[]const u8{ hop.left.name, hop.rel.name, hop.right.name }) |maybe| {
                                if (maybe) |n| try add.name(allocator, &merged_names, match_result.columns, n);
                            }
                        }
                    }
                    try add.name(allocator, &merged_names, match_result.columns, "created");
                }
                const merged_items = try allocator.alloc(ast.ReturnItem, merged_names.items.len);
                defer allocator.free(merged_items);
                for (merged_names.items, merged_items) |name, *item| item.* = .{ .expr = .{ .Ident = .{ .orig = name, .cnf = name } }, .alias = null };
                var row_merge = merge_stmt.*;
                if (project_rows) row_merge.return_clause = if (merged_items.len != 0) .{ .items = merged_items, .distinct = false } else null;

                // Build enriched context with MATCH bindings as params
                var merge_param_names = try std.ArrayList([]const u8).initCapacity(allocator, param_names.items.len + match_result.columns.len);
                defer merge_param_names.deinit(allocator);
                var merge_param_values = try std.ArrayList(Value).initCapacity(allocator, param_values.items.len + match_result.columns.len);
                defer merge_param_values.deinit(allocator);

                for (param_names.items) |pn| try merge_param_names.append(allocator, pn);
                for (param_values.items) |pv| try merge_param_values.append(allocator, pv);

                var out_rows = std.ArrayList([]Value).empty;
                defer {
                    for (out_rows.items) |row| allocator.free(row);
                    out_rows.deinit(allocator);
                }

                // Execute MERGE for each MATCH row
                var last_result: ?ExecutionResult = null;
                errdefer if (last_result) |*r| r.deinit(allocator);
                for (match_result.rows) |row| {
                    // Reset bindings to base params
                    merge_param_names.shrinkRetainingCapacity(param_names.items.len);
                    merge_param_values.shrinkRetainingCapacity(param_values.items.len);

                    // Add this row's MATCH bindings
                    for (match_result.columns, 0..) |col, i| {
                        if (i < row.len) {
                            try merge_param_names.append(allocator, col);
                            try merge_param_values.append(allocator, row[i]);
                        }
                    }

                    var merge_ctx = context;
                    merge_ctx.query_param_names = merge_param_names.items;
                    merge_ctx.query_param_values = merge_param_values.items;
                    var merged = try crud.executeMerge(allocator, row_merge, merge_graph, merge_ctx);
                    if (!project_rows) {
                        if (last_result) |*prev| prev.deinit(allocator);
                        last_result = merged;
                        continue;
                    }
                    defer merged.deinit(allocator);
                    const out_row = try allocator.alloc(Value, row.len + merged_names.items.len);
                    errdefer allocator.free(out_row);
                    @memcpy(out_row[0..row.len], row);
                    for (out_row[row.len..], 0..) |*cell, i| {
                        cell.* = if (merged.rows.len != 0 and i < merged.rows[0].len) merged.rows[0][i] else .Null;
                        // Before the next row's MERGE moves the map entry.
                        try match_operations.stabilizeValue(allocator, match_result, cell);
                    }
                    try out_rows.append(allocator, out_row);
                }

                if (project_rows) {
                    const columns = try allocator.alloc([]const u8, match_result.columns.len + merged_names.items.len);
                    defer allocator.free(columns);
                    @memcpy(columns[0..match_result.columns.len], match_result.columns);
                    @memcpy(columns[match_result.columns.len..], merged_names.items);
                    var rows_result = ExecutionResult{
                        .columns = columns,
                        .rows = out_rows.items,
                        .flags = std.ArrayList([]const u8).empty,
                        .owned_graph_entities = match_result.owned_graph_entities,
                    };
                    match_result.owned_graph_entities = null;
                    defer if (rows_result.owned_graph_entities) |entities| entities.deinit();
                    return match_operations.projectReturnOverRows(allocator, q, &rows_result, param_names.items, param_values.items);
                }
                return last_result orelse ExecutionResult{
                    .columns = try allocator.alloc([]const u8, 0),
                    .rows = try allocator.alloc([]Value, 0),
                    .flags = std.ArrayList([]const u8).empty,
                };
            }

            // SONNY-3139: the parameters it evaluates are the resolved ones (an
            // initial WITH's values among them); the context carried the
            // client's only.
            var merge_ctx = context;
            merge_ctx.query_param_names = param_names.items;
            merge_ctx.query_param_values = param_values.items;
            const merge_result = try crud.executeMerge(allocator, merge_stmt.*, merge_graph, merge_ctx);
            return merge_result;
        },

        // SONNY-2694: a DELETE after a SET or REMOVE stays in the query (a MATCH
        // ... DELETE without one is a DELETE statement); the match executor below
        // would apply the SET and drop the DELETE.
        .match_delete => {
            const crud = @import("crud_operations.zig");
            const delete_graph = if (context.session_state) |session| session.graph else null;
            return crud.executeMatchDeleteQuery(allocator, q, param_names.items, param_values.items, delete_graph);
        },

        // Check if there's a MATCH + CALL pattern
        .match_call => return executeMatchCallQuery(allocator, q, context),

        // Check if there's a MATCH pattern
        .match => {
            const match_graph = if (context.session_state) |session| session.graph else null;

            // Cluster write routing for a bare `MATCH … SET/REMOVE` (no CREATE/MERGE/
            // DELETE keyword). At HEAD this fell straight through to the local MATCH
            // path, so a leader SET mutated ONLY the leader's store (SILENT
            // DIVERGENCE) and a follower wrote locally too. The gate makes both fail
            // closed: a follower rejects (error.ClusterNotLeader), the leader resolves
            // stable ids + concrete values and replicates a GUPD through Raft. In
            // standalone mode the helper returns null and the unchanged local path
            // runs. A non-replicable shape fails closed (error.ClusterWriteNotReplicable).
            // CANARY: REQ=REQ-DIST-CLUSTER-REPLICATE-MATCH-SET; FEATURE="DistributedCluster"; ASPECT=DispatchRouteUpdate; STATUS=TESTED; TEST=tests/test_cluster_replicable_mutations.zig; OWNER=distributed; UPDATED=2026-06-09
            if (q.set_clauses.len > 0 or q.remove_clauses.len > 0) {
                const crud = @import("crud_operations.zig");
                if (try crud.executeClusterMatchUpdateIfNeeded(allocator, q, match_graph, context)) |cluster_result| {
                    return cluster_result;
                }
            }

            return executeMatchQueryWithParams(allocator, q, param_names.items, param_values.items, q.inline_let_bindings, match_graph);
        },

        // Handle initial CALL subquery (e.g., CALL { MATCH (n) RETURN n } WITH ... RETURN ...)
        .call_subquery => {
            const call_subq = q.initial_call_subquery.?;
            // SONNY-3248 (round 4b-1 review I-6): the body sees the
            // statement's parameters as `param_check` resolves them: the
            // request's, and the LETs (and CTEs) before the CALL. It ran with
            // the request's only, so `LET $x = 2 CALL { MATCH (n) WHERE n.i =
            // $x RETURN n.i AS k } RETURN k` read $x as null and answered
            // nothing.
            var body_context = context;
            body_context.query_param_names = param_names.items;
            body_context.query_param_values = param_values.items;
            // Execute the CALL subquery to get initial results
            const body_window = try execution.queryWindow(call_subq.*, body_context);
            var call_result = try executeQueryWithContext(allocator, call_subq.*, body_context);
            defer call_result.deinit(allocator);
            try execution.applyQueryWindow(allocator, &call_result, body_window);

            // The rest of the statement reads a column the body did not
            // alias by the name its expression binds: `count` for
            // `count(n)`, whose column is "count(n)". `*` shows the columns.
            const body_columns = call_result.columns;
            var bound_names = std.heap.ArenaAllocator.init(allocator);
            defer bound_names.deinit();
            call_result.columns = try namesBoundBy(bound_names.allocator(), call_subq, q, body_columns);
            defer call_result.columns = body_columns;

            // CANARY: REQ=REQ-SONNY-3389-CALL-RETURN; FEATURE="CallSubquery"; ASPECT=SharedProjection; STATUS=TESTED; TEST=tests/test_sonny3184_optional_match_distinct_call.zig; OWNER=engine; UPDATED=2026-11-11
            // SONNY-3389, SONNY-3167: the rest of the statement over the
            // body's rows: the WITH (its GROUP BY and HAVING), its WHERE, then
            // the RETURN by the shared projection (aggregates, GROUP BY,
            // DISTINCT, ORDER BY) and the statement's SKIP and LIMIT. The
            // RETURN was evaluated once per row (`RETURN count(*)` answered
            // one 1 per row), and the WITH's rows were never freed.
            var input: *ExecutionResult = &call_result;
            var with_result: ?ExecutionResult = null;
            defer if (with_result) |*w| w.deinit(allocator);
            if (q.with_clause) |with_clause| {
                // CANARY: REQ=REQ-GQL-WITH-GROUPBY-003; FEATURE="WithGroupByAggregation"; ASPECT=CallSite; STATUS=TESTED; TEST=geodetestlab/specs/gql_query_comprehensive.yml; OWNER=execution; UPDATED=2025-12-22
                with_result = try execution.executeWithClauseWithGroupByAndParams(allocator, call_result, with_clause, q.withStageGroupBy(), execution.withStageHaving(q), param_names.items, param_values.items);
                // The WITH's rows point at the body's nodes and relationships.
                with_result.?.owned_graph_entities = call_result.owned_graph_entities;
                call_result.owned_graph_entities = null;
                input = &with_result.?;
            }
            if (q.where_clause) |where_expr| {
                var kept: usize = 0;
                for (input.rows) |row| {
                    const env = Env{
                        .names = input.columns,
                        .values = row,
                        .param_names = param_names.items,
                        .param_values = param_values.items,
                        .allocator = allocator,
                        .exec_context = exec_ctx,
                    };
                    const keep = switch (try eval.evalCondition(where_expr, env)) {
                        .Bool => |b| b,
                        else => false,
                    };
                    if (keep) {
                        input.rows[kept] = row;
                        kept += 1;
                    } else {
                        if (input.owns_value_memory) for (row) |val| value_utilities.freeValue(allocator, val);
                        allocator.free(row);
                    }
                }
                if (kept != input.rows.len) {
                    const shrunk = try allocator.realloc(input.rows, kept);
                    input.rows = shrunk;
                }
            }
            // SONNY-2680: the statement's SKIP / LIMIT is applied once, by
            // whoever runs this query as a whole: the statement window
            // (`execution.executeStatementWithContext`), or the CALL { }
            // body window above for a nested one. Applying it here too
            // skipped twice (`... RETURN k ORDER BY k SKIP 1 LIMIT 2`
            // answered one row).
            // `RETURN *`: the columns the body (or the WITH) passed on.
            var star_names = std.heap.ArenaAllocator.init(allocator);
            defer star_names.deinit();
            var spelled = q;
            spelled.ret.items = try spelledOutStar(star_names.allocator(), q.ret.items, input.columns);
            return match_operations.projectReturnOverRows(allocator, spelled, input, param_names.items, param_values.items);
        },

        // Handle standalone WITH clause (e.g., WITH 5 AS x RETURN x)
        .with => {
            const with_clause = q.with_clause.?;
            // The one empty row the WITH projects from. SONNY-6496 item 2: it
            // is this frame's (the WITH only reads it); it was allocated and
            // never freed, on every run.
            var no_cells = [_]Value{};
            var initial_rows = [_][]Value{no_cells[0..]};
            const initial_result = ExecutionResult{
                .columns = &.{},
                .rows = initial_rows[0..],
                .flags = std.ArrayList([]const u8).empty,
            };

            // Apply WITH clause to transform the empty row into WITH variables
            // CANARY: REQ=REQ-GQL-WITH-GROUPBY-003; FEATURE="WithGroupByAggregation"; ASPECT=CallSite; STATUS=TESTED; TEST=geodetestlab/specs/gql_query_comprehensive.yml; OWNER=execution; UPDATED=2025-12-22
            var with_result = try execution.executeWithClauseWithGroupByAndParams(allocator, initial_result, with_clause, q.withStageGroupBy(), execution.withStageHaving(q), param_names.items, param_values.items);
            // SONNY-6496 item 2: the WITH's rows are freed once the FOR or
            // the RETURN has read them (the FOR path never freed them, and an
            // error anywhere below leaked them).
            defer releasePart(allocator, &with_result);

            // Check if there's a FOR statement to execute with WITH bindings
            if (q.for_statement) |for_stmt| {
                // The WITH's WHERE decides which of its rows the FOR extends.
                if (q.initial_where) |where_expr| {
                    // An initial WITH makes one row at most.
                    std.debug.assert(with_result.rows.len <= 1);
                    if (with_result.rows.len == 1) {
                        const env = Env{
                            .names = with_result.columns,
                            .values = with_result.rows[0],
                            .param_names = param_names.items,
                            .param_values = param_values.items,
                            .allocator = allocator,
                            .exec_context = exec_ctx,
                        };
                        if (!truthy(try eval.evalCondition(where_expr, env))) try execution.applyRowWindow(allocator, &with_result, 0, 0);
                    }
                }
                // The CTEs before the WITH are among the resolved parameters.
                var for_context = context;
                for_context.query_param_names = param_names.items;
                for_context.query_param_values = param_values.items;
                return executeForWithBindings(allocator, for_stmt.*, with_result, for_context);
            }

            // Now evaluate RETURN using the WITH results as environment
            // GAP-0220 FIX: Use try for proper error propagation
            var final_rows = try std.ArrayList([]Value).initCapacity(allocator, with_result.rows.len);
            defer final_rows.deinit(allocator);
            errdefer for (final_rows.items) |r| allocator.free(r);
            // The rows borrow what the items compute: lent from the
            // statement's scratch arena (on `allocator` it was never freed).
            const lent = value_utilities.lentAllocator(allocator);

            for (with_result.rows) |with_row| {
                var return_row = try allocator.alloc(Value, q.ret.items.len);
                errdefer allocator.free(return_row);

                // Create environment from WITH results + LET binding parameters
                const env = Env{
                    .names = with_result.columns,
                    .values = with_row,
                    .param_names = param_names.items,
                    .param_values = param_values.items,
                    .allocator = allocator,
                    .exec_context = exec_ctx,
                };

                for (q.ret.items, 0..) |item, i| {
                    return_row[i] = try eval.evalExpr(lent, item.expr, env);
                }

                try final_rows.append(allocator, return_row);
            }

            // Get column names from RETURN clause (Phase 5.1.1 optimization: batch allocation)
            const col_names = try generateUniqueColumnNames(allocator, q.ret.items);
            defer result_utils.freeColumnNames(allocator, col_names);

            // Each piece is the result's as soon as it is made, so an
            // error frees it (`errdefer result.deinit`).
            var result = ExecutionResult{
                .columns = &.{},
                .rows = try final_rows.toOwnedSlice(allocator),
                .flags = std.ArrayList([]const u8).empty,
            };
            errdefer result.deinit(allocator);
            const col_result = try allocateColumnStrings(allocator, col_names);
            result.columns = col_result.columns;
            result.column_buffer = col_result.buffer;
            // The WITH's flags are the result's now.
            result.flags = with_result.flags;
            with_result.flags = .empty;

            // Apply ORDER BY if present
            // SONNY-2811: a key that fails to evaluate fails the sort.
            if (q.order_by) |order| try sortRows(allocator, &result, order);

            return result;
        },

        // Otherwise just execute the return clause
        .return_only => {
            // CANARY: REQ=REQ-SONNY-6483-QUERY-RESIDUALS; FEATURE="QueryChain"; ASPECT=AggregateWithoutMatch; STATUS=TESTED; TEST=tests/test_sonny6483_query_residuals.zig; OWNER=engine; UPDATED=2026-11-13
            // SONNY-6483 (2): an aggregating RETURN with no MATCH aggregates
            // over the one empty record it reads, in the shared projection,
            // as the planned read computes it. The planned read is skipped
            // under an RLS policy, and evaluated per item here `count(1)`
            // was 1, `sum(2)` NULL and `collect(6)` UnknownFunction.
            for (q.ret.items) |item| {
                if (return_and_sorting.isAggregationExpr(item.expr)) return projectReturnOverOneEmptyRow(allocator, q, param_names.items, param_values.items);
            }
            var result = try executeReturnClauseWithParams(allocator, q.ret, context, param_names.items, param_values.items);

            // Apply ORDER BY if present
            if (q.order_by) |order| {
                sortRows(allocator, &result, order) catch |err| {
                    // SONNY-2811: a key that fails to evaluate fails the sort.
                    result.deinit(allocator);
                    return err;
                };
            }

            return result;
        },

        // A chain is dispatched above; the rest run no query part here.
        .chain, .read_part, .values_match, .values_return, .create_statement, .insert_statement, .merge_statement, .delete_statement => unreachable,
    }
}

/// SONNY-6483 (2): a RETURN with no MATCH projected by the shared projection
/// over its one empty record (its aggregates, GROUP BY, HAVING, DISTINCT and
/// ORDER BY included).
fn projectReturnOverOneEmptyRow(allocator: std.mem.Allocator, q: ast.Query, param_names: []const []const u8, param_values: []const Value) !ExecutionResult {
    var record = ExecutionResult{
        .columns = try allocator.alloc([]const u8, 0),
        .rows = &.{},
        .flags = .empty,
    };
    defer record.deinit(allocator);
    const rows = try allocator.alloc([]Value, 1);
    rows[0] = &.{};
    record.rows = rows;
    return match_operations.projectReturnOverRows(allocator, q, &record, param_names, param_values);
}

/// Whether a predicate's value lets a row through.
/// SONNY-3184: a WHERE holds only when it is true. A non-zero integer was
/// taken as true, so `WITH 1 AS k WHERE k MATCH ... SET` wrote.
fn truthy(value: Value) bool {
    return switch (value) {
        .Bool => |b| b,
        else => false,
    };
}

// CANARY: REQ=REQ-SONNY-3139-WRITE-SHAPES; FEATURE="WriteShapeValidator"; ASPECT=InitialWithBinding; STATUS=TESTED; TEST=tests/test_sonny3139_write_shapes.zig; OWNER=engine; UPDATED=2026-09-27
/// SONNY-3139 (C1): a part that writes after an initial WITH
/// (`write_shape.bindsInitialWith`). The WITH is evaluated once, over one
/// empty row, and its values bound as parameters (ahead of the others, so
/// they shadow one of the same name) for the rest of the part: its MATCH, its
/// WHERE and its writes see them. Its WHERE, SKIP and LIMIT decide whether
/// the part runs at all. The write-shape validator refused an aggregate item,
/// an unnamed one, and a WITH that may drop its row before an aggregating
/// RETURN.
fn executeWithInitialWith(
    allocator: std.mem.Allocator,
    q: ast.Query,
    context: ExecutionContext,
    resolved_param_names: []const []const u8,
    resolved_param_values: []const Value,
    comptime via: enum { legacy, query },
) anyerror!ExecutionResult {
    const exec_ctx: *ExecutionContext = @constCast(&context);
    const wc = q.initial_with.?;
    const n = wc.items.len;
    const names = try allocator.alloc([]const u8, n + resolved_param_names.len);
    defer allocator.free(names);
    const values = try allocator.alloc(Value, n + resolved_param_values.len);
    defer allocator.free(values);
    const outer_env = Env{
        .names = &.{},
        .values = &.{},
        .param_names = resolved_param_names,
        .param_values = resolved_param_values,
        .allocator = allocator,
        .exec_context = exec_ctx,
    };
    // SONNY-3148: the values are this part's, and were never freed. What the
    // evaluation allocated (`freeEvaluatedValue`) is freed when the part has
    // run; a result that still holds any of it is made to own copies first
    // (`ownIfHoldsEvaluated`).
    var evaluated: usize = 0;
    defer for (wc.items[0..evaluated], values[0..evaluated]) |item, value| value_utilities.freeEvaluatedValue(allocator, item.expr, value);
    for (wc.items, names[0..n], values[0..n]) |item, *name, *value| {
        name.* = item.alias orelse switch (item.expr) {
            .Ident => |id| id.orig,
            else => return error.WriteClauseNotApplied,
        };
        value.* = try eval.evalExpr(allocator, item.expr, outer_env);
        evaluated += 1;
    }
    @memcpy(names[n..], resolved_param_names);
    @memcpy(values[n..], resolved_param_values);

    var runs = true;
    if (q.initial_where) |where_expr| {
        const env = Env{ .names = &.{}, .values = &.{}, .param_names = names, .param_values = values, .allocator = allocator, .exec_context = exec_ctx };
        runs = truthy(try eval.evalCondition(where_expr, env));
    }
    const offset_lit: ?usize = if (wc.offset) |o| @intCast(o) else null;
    const limit_lit: ?usize = if (wc.limit) |l| @intCast(l) else null;
    if ((resolveLimitParam(offset_lit, wc.offset_param, resolved_param_names, resolved_param_values) orelse 0) > 0) runs = false;
    if (resolveLimitParam(limit_lit, wc.limit_param, resolved_param_names, resolved_param_values)) |lim| {
        if (lim == 0) runs = false;
    }

    var part = write_shape.withoutInitialWith(q);
    if (!runs) {
        // No row: nothing runs, and the RETURN has no row to project.
        return ExecutionResult{
            .columns = try generateUniqueColumnNames(allocator, part.ret.items),
            .rows = try allocator.alloc([]Value, 0),
            .flags = std.ArrayList([]const u8).empty,
        };
    }
    var part_ctx = context;
    part_ctx.query_param_names = names;
    part_ctx.query_param_values = values;
    var result = switch (via) {
        .legacy => try executeLegacyQueryWithResolvedParams(allocator, part, part_ctx, names, values),
        .query => blk: {
            // Its LET and CTE are among the parameters already.
            part.let_bindings = &.{};
            part.cte_list = null;
            break :blk try executeQueryWithContext(allocator, part, part_ctx);
        },
    };
    errdefer result.deinit(allocator);
    // `RETURN ids` (or `[ids]`) returns the value: the result keeps it past
    // the free above.
    try ownIfHoldsEvaluated(allocator, &result, wc.items, values[0..n]);
    return result;
}

/// SONNY-3148: make `result` own its values when a row holds memory that
/// `freeEvaluatedValue` frees for one of `values` (each the value of its
/// item's expression), so the caller can free them. A result that owns its
/// values holds copies already.
fn ownIfHoldsEvaluated(allocator: std.mem.Allocator, result: *ExecutionResult, items: []const ast.ReturnItem, values: []const Value) !void {
    if (result.owns_value_memory) return;
    for (items, values) |item, value| {
        if (value_utilities.rowsHoldEvaluated(result.rows, item.expr, value)) return value_utilities.ownResultValues(allocator, result);
    }
}
