//! Session-scoped retrieval checks against a declared pair of indexes.
// CANARY: REQ=REQ-SONNY-RETRIEVAL-READY-001; FEATURE="RetrievalReady"; ASPECT=Verdict; STATUS=TESTED; TEST=tests/test_retrieval_ready.zig; OWNER=execution; UPDATED=2026-12-30
const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("../gql/ast.zig");
const metadata = @import("../gql/language_metadata.zig");
const execution = @import("../execution.zig");
const Result = execution.ExecutionResult;
const Context = execution.ExecutionContext;
const Value = @import("../value_types.zig").Value;
const reads = @import("../read_budget.zig");
const sessions = @import("session_graph.zig");
const stats = @import("retrieval_coverage.zig");
const helpers = @import("execution_helpers.zig");
const eq = std.mem.eql;

const Spec = struct {
    graph: []const u8,
    labels: []const []const u8,
    fts_index: []const u8,
    vector_index: []const u8,
    min_node_count: usize = 1,
    min_edge_count: usize = 0,
    min_fts_coverage: f64 = 1,
    min_vector_coverage: f64 = 1,
    expected_node_digest: ?[]const u8 = null,
    expected_edge_digest: ?[]const u8 = null,
    expected_vector_generation: ?i64 = null,
    knn_probe: ?@import("retrieval_knn.zig").Sample = null,
    plan_probes: []const []const u8 = &.{},

    fn validate(self: Spec) !void {
        try nameCheck(self.graph);
        try nameCheck(self.fts_index);
        try nameCheck(self.vector_index);
        if (self.labels.len == 0 or self.labels.len > 64 or self.plan_probes.len > 8) return error.InvalidArgs;
        if (self.knn_probe) |sample| {
            if (self.plan_probes.len == 8 or sample.dimension == 0 or sample.dimension > 4096) return error.InvalidArgs;
            try nameCheck(sample.label);
            try nameCheck(sample.property);
            if (!eq(u8, sample.metric, "l2") and !eq(u8, sample.metric, "cosine") and !eq(u8, sample.metric, "dot")) return error.InvalidArgs;
        }
        for (self.labels, 0..) |label, i| {
            try nameCheck(label);
            for (self.labels[0..i]) |other| if (eq(u8, label, other)) return error.InvalidArgs;
        }
        for (self.plan_probes) |query| if (query.len == 0 or query.len > 4096) return error.InvalidArgs;
        for ([_]f64{ self.min_vector_coverage, self.min_fts_coverage }) |v| if (!std.math.isFinite(v) or v < 0 or v > 1) return error.InvalidArgs;
        if (self.expected_vector_generation) |id| if (id <= 0) return error.InvalidArgs;
        for ([_]?[]const u8{ self.expected_node_digest, self.expected_edge_digest }) |opt| {
            const hex = opt orelse continue;
            if (hex.len != 64) return error.InvalidArgs;
            for (hex) |digit| if (!std.ascii.isHex(digit) or std.ascii.isUpper(digit)) return error.InvalidArgs;
        }
    }
};

fn nameCheck(name: []const u8) !void {
    if (name.len == 0 or name.len > 255 or std.mem.trim(u8, name, " \t\n\r").len != name.len) return error.InvalidArgs;
    for (name) |b| if (b < 32 or b == 127) return error.InvalidArgs;
}

pub fn execute(a: Allocator, proc_name: []const u8, stmt: ast.CallProcedure, ctx: Context) !Result {
    const ready = eq(u8, proc_name, "geode.retrieval.ready");
    if (!ready and !eq(u8, proc_name, "geode.retrieval.coverage")) return error.UnknownProcedure;
    const args = switch (stmt.procedure) {
        .Call => |call| call.args,
        else => return error.InvalidArgs,
    };
    if (args.len != @as(usize, if (ready) 1 else 2)) return error.InvalidArgs;
    // The driver binds the JSON and coverage selectors as named values.
    // Borrow only strings for this call. Parameters are never evaluated as GQL.
    var strings: [2][]const u8 = undefined;
    for (args, 0..) |arg, i| strings[i] = switch (arg.*) {
        .String => |literal| literal,
        .Param => |key| switch (try helpers.traversalParameter(ctx, key)) {
            .Str => |bound| bound,
            else => return error.TypeMismatch,
        },
        else => return error.TypeMismatch,
    };
    _ = try @import("tenant_visibility.zig").resolveScope(ctx.tenant_id);
    if (!sessions.mayBind(ctx.principal, sessions.current(ctx))) return error.Unauthorized;
    var scope = reads.Scope.init();
    const own = reads.activeScope() == null;
    if (own) reads.beginScope(&scope);
    defer if (own) reads.endScope(&scope);
    try reads.check();
    var meter = reads.MeteredAllocator{ .inner = a };
    var arena = std.heap.ArenaAllocator.init(meter.allocator());
    defer arena.deinit();
    const scratch = arena.allocator();
    var result = (if (ready) verdict(a, scratch, ctx, strings[0]) else details(a, scratch, ctx, strings[0], strings[1])) catch |err| {
        try reads.check();
        return err;
    };
    reads.check() catch |err| {
        result.deinit(a);
        return err;
    };
    if (stmt.yield_items) |items| return helpers.filterYieldColumns(a, result, items);
    return result;
}

fn details(a: Allocator, scratch: Allocator, ctx: Context, label: []const u8, property: []const u8) !Result {
    try nameCheck(label);
    try nameCheck(property);
    const labels = &[_][]const u8{label};
    const indexes = try stats.find(scratch, ctx, labels, null, null, property);
    defer for (indexes) |*index| index.deinit();
    const sample = try stats.scan(scratch, ctx, labels, indexes, false);
    const rows = try scratch.alloc([7]Value, @max(indexes.len, 1));
    if (indexes.len == 0) rows[0] = .{ .{ .Int = 0 }, .{ .Int = @intCast(sample.nodes) }, .{ .Double = 0 }, .{ .Null = {} }, .{ .Null = {} }, .{ .Null = {} }, .{ .Str = "missing" } };
    for (indexes, rows[0..indexes.len]) |index, *row| {
        row.* = .{
            .{ .Int = if (index.state == .live) @intCast(index.count) else 0 },
            .{ .Int = @intCast(sample.nodes) },
            .{ .Double = index.coverage(sample.nodes) },
            .{ .Str = index.selection.name },
            .{ .Str = @tagName(index.selection.kind) },
            if (index.generation) |id| .{ .Int = id } else .{ .Null = {} },
            .{ .Str = @tagName(index.state) },
        };
    }
    return render(a, &metadata.retrieval_coverage_columns, rows);
}

fn verdict(a: Allocator, scratch: Allocator, ctx: Context, input: []const u8) !Result {
    if (input.len == 0 or input.len > 65536) return error.InvalidArgs;
    const spec = std.json.parseFromSliceLeaky(Spec, scratch, input, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidArgs,
    };
    try spec.validate();
    if (!eq(u8, spec.graph, sessions.current(ctx))) return error.InvalidArgs;
    const ft = try stats.find(scratch, ctx, spec.labels, spec.fts_index, .fulltext, null);
    const vt = try stats.find(scratch, ctx, spec.labels, spec.vector_index, .vector, null);
    var ix: [2]stats.Index = undefined;
    var count: usize = 0;
    const text: ?*stats.Index = if (ft.len == 1) blk: {
        ix[count] = ft[0];
        count += 1;
        break :blk &ix[count - 1];
    } else null;
    const vector: ?*stats.Index = if (vt.len == 1) blk: {
        ix[count] = vt[0];
        count += 1;
        break :blk &ix[count - 1];
    } else null;
    const indexes = ix[0..count];
    defer for (indexes) |*index| index.deinit();
    const sample = try stats.scan(scratch, ctx, spec.labels, indexes, true);
    const fts = if (text) |index| index.coverage(sample.nodes) else 0;
    const vec = if (vector) |index| index.coverage(sample.nodes) else 0;
    var reasons: std.ArrayList([]const u8) = .empty;
    if (sample.nodes < @max(1, spec.min_node_count)) try reasons.append(scratch, "min_node_count");
    if (sample.edges < spec.min_edge_count) try reasons.append(scratch, "min_edge_count");
    if (spec.expected_node_digest) |expected| if (!eq(u8, expected, &sample.node_digest)) try reasons.append(scratch, "node_digest");
    if (spec.expected_edge_digest) |expected| if (!eq(u8, expected, &sample.edge_digest)) try reasons.append(scratch, "edge_digest");
    if (text == null or !text.?.stable()) try reasons.append(scratch, "fts index not live");
    if (vector == null or !vector.?.stable()) try reasons.append(scratch, "vector index generation not live");
    if (spec.expected_vector_generation) |expected| if (vector == null or vector.?.generation != expected) try reasons.append(scratch, "vector generation changed");
    if (fts < spec.min_fts_coverage) try reasons.append(scratch, "fts_coverage");
    if (vec < spec.min_vector_coverage) try reasons.append(scratch, "vector_coverage");

    // Release the document membership pin before making a new search.
    if (text) |index| index.deinit();
    var probes = spec.plan_probes.len != 0;
    for (spec.plan_probes) |query| {
        try reads.check();
        if (!try probe(scratch, ctx, query, text, vector)) probes = false;
    }
    if (spec.knn_probe) |basis| {
        try reads.check();
        const hit = if (vector) |index| try basis.run(scratch, index) else false;
        if (!hit) probes = false;
    }
    if (!probes) try reasons.append(scratch, "plan_probe");
    if (text) |index| if (index.state == .live and !index.verifyText(ctx)) try reasons.append(scratch, "fts changed during probe");
    if (vector) |index| if (index.state == .live and !index.stable()) try reasons.append(scratch, "vector changed during probe");
    const reason = try std.mem.join(scratch, ", ", reasons.items);
    const now = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
    const rows = [_][10]Value{.{
        .{ .Bool = reasons.items.len == 0 }, .{ .Str = reason },
        .{ .Int = @intCast(sample.nodes) },  .{ .Int = @intCast(sample.edges) },
        .{ .Str = &sample.node_digest },     .{ .Str = &sample.edge_digest },
        .{ .Double = fts },                  .{ .Double = vec },
        .{ .Bool = probes },                 .{ .Int = now },
    }};
    try reads.check();
    return render(a, &metadata.retrieval_ready_columns, &rows);
}

// Compile only literal indexed reads. No general query or subquery is
// submitted for execution, even if it parses as a valid statement.
fn probe(a: Allocator, ctx: Context, query: []const u8, text: ?*stats.Index, vector: ?*stats.Index) !bool {
    const Lexer = @import("../gql/lexer.zig").Lexer;
    const Parser = @import("../gql/parser.zig").Parser;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var lexer = Lexer{ .src = query };
    var parser = Parser{ .lx = &lexer, .arena = &arena, .cur = lexer.next() };
    const program = parser.parseProgram() catch return false;
    if (program.statements.len != 1) return false;
    const call = switch (program.statements[0]) {
        .Query => |q| return @import("retrieval_knn.zig").check(arena.allocator(), q, vector orelse return false),
        .Call => |c| switch (c) {
            .Procedure => |p| p,
            else => return false,
        },
        else => return false,
    };
    if (call.yield_items != null or call.filter != null or call.return_clause != null or call.group_by != null or call.having != null or call.order_by != null or call.limit != null or call.offset != null or call.limit_param != null or call.offset_param != null) return false;
    const name = try @import("procedure_registry.zig").extractNormalizedProcName(a, call);
    if (!eq(u8, name, "geode.fts.search")) return false;
    const index = text orelse return false;
    if (index.state != .live) return false;
    const args = switch (call.procedure) {
        .Call => |c| c.args,
        else => return false,
    };
    if (args.len < 2 or args.len > 3 or args[0].* != .String or args[1].* != .String) return false;
    if (!eq(u8, args[0].String, index.selection.name) or args[1].String.len == 0 or args[1].String.len > 512) return false;
    if (args.len == 3 and (args[2].* != .Int or args[2].Int < 1 or args[2].Int > 100)) return false;
    var result = (@import("fts_dispatch.zig").execute(a, name, call, ctx) catch |err| switch (err) {
        error.OutOfMemory, error.ReadQueryCancelled, error.ReadQueryBudgetExceeded, error.Unauthorized => return err,
        else => return false,
    }) orelse return false;
    defer result.deinit(a);
    return result.rows.len != 0;
}

fn render(a: Allocator, cols: []const metadata.ProcedureColumn, source: anytype) !Result {
    const columns = try a.alloc([]const u8, cols.len);
    errdefer a.free(columns);
    var names: usize = 0;
    errdefer for (columns[0..names]) |name| a.free(name);
    for (cols, 0..) |c, i| {
        columns[i] = try a.dupe(u8, c.name);
        names += 1;
    }
    const rows = try a.alloc([]Value, source.len);
    errdefer a.free(rows);
    var n: usize = 0;
    errdefer for (rows[0..n]) |row| {
        for (row) |v| if (v == .Str) {
            a.free(v.Str);
        };
        a.free(row);
    };
    for (source) |input| {
        const row = try a.alloc(Value, cols.len);
        @memset(row, .{ .Null = {} });
        rows[n] = row;
        n += 1;
        for (input, 0..) |v, i| row[i] = if (v == .Str) .{ .Str = try a.dupe(u8, v.Str) } else v;
    }
    return .{ .columns = columns, .rows = rows, .flags = .empty, .owns_value_memory = true };
}
