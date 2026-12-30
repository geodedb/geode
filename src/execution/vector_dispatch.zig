//! Session graph administration for live and retained vector generations.
// CANARY: REQ=REQ-SONNY-VECTOR-GENERATION-001; FEATURE="VectorIndex"; ASPECT=GenerationProcedures; STATUS=TESTED; TEST=tests/test_vector_generation_promotion.zig; OWNER=index; UPDATED=2026-12-30
const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("../gql/ast.zig");
const execution = @import("../execution.zig");
const ExecutionResult = execution.ExecutionResult;
const Value = @import("../value_types.zig").Value;
const manager = @import("../index/index_manager.zig");
const metadata = @import("../gql/language_metadata.zig");
const vg = @import("../index/vector_generation.zig");
const session_graph = @import("session_graph.zig");
const helpers = @import("execution_helpers.zig");

const Operation = enum { generations, rebuild, promote, rollback };

pub fn execute(allocator: Allocator, proc_name: []const u8, stmt: ast.CallProcedure, context: execution.ExecutionContext) !ExecutionResult {
    const operation = std.meta.stringToEnum(Operation, proc_name["geode.vector.".len..]) orelse return error.UnknownProcedure;
    const args = switch (stmt.procedure) {
        .Call => |call| call.args,
        else => return error.InvalidArgs,
    };
    if (args.len != @as(usize, if (operation == .promote) 2 else 1)) return error.InvalidArgs;
    const name = switch (args[0].*) {
        .String => |s| s,
        else => return error.TypeMismatch,
    };
    if (name.len == 0) return error.InvalidArgs;
    const target: ?i64 = if (operation == .promote) switch (args[1].*) {
        .Int => |n| if (n > 0) n else return error.InvalidArgs,
        else => return error.TypeMismatch,
    } else null;
    if (stmt.yield_items) |items| {
        for (items) |item| {
            const field = helpers.yieldColumnName(item);
            for (metadata.vector_generation_columns) |col| {
                if (std.mem.eql(u8, field, col.name)) break;
            } else return error.InvalidArgs;
        }
    }

    // Even the read-only operation reports counts for the entire index.
    const graph = session_graph.current(context);
    try session_graph.authorizeSchemaChange(context, graph);
    if (operation != .generations) {
        try @import("../distributed/cluster.zig").gateUnreplicatedWrite();
        if (context.transaction_state == .Active or @import("../txn_undo_log.zig").threadInTxn()) return error.VectorGenerationInTransaction;
    }

    const key = try manager.runtimeKey(allocator, graph, name);
    defer allocator.free(key);
    const indexes = try manager.ensureGlobalIndexManager(std.heap.smp_allocator);
    // Recover only the named index in the selected graph after a restart.
    // No generation references survive a process restart.
    _ = indexes.vectorGenerations(key) catch |err| blk: {
        if (err != error.IndexNotFound) return err;
        try @import("statement_dispatcher.zig").ensureNamedVectorIndex(allocator, graph, name);
        break :blk try indexes.vectorGenerations(key);
    };
    switch (operation) {
        .generations => {},
        .promote, .rollback => try indexes.promoteVectorGeneration(allocator, key, target),
        .rebuild => try indexes.refreshVectorGeneration(
            allocator,
            @import("../graph_store.zig").getGlobalStore(allocator),
            graph,
            key,
            @import("../index/vector_build.zig").Limits.configured(),
        ),
    }
    const result = try rowsFor(allocator, try indexes.vectorGenerations(key));
    if (stmt.yield_items) |items| return helpers.filterYieldColumns(allocator, result, items);
    return result;
}

fn rowsFor(allocator: Allocator, snapshot: vg.Snapshot) !ExecutionResult {
    const cols = metadata.vector_generation_columns;
    const columns = try allocator.alloc([]const u8, cols.len);
    errdefer allocator.free(columns);
    var names: usize = 0;
    errdefer for (columns[0..names]) |name| allocator.free(name);
    for (cols, 0..) |col, i| {
        columns[i] = try allocator.dupe(u8, col.name);
        names += 1;
    }
    const n = 1 + @as(usize, @intFromBool(snapshot.previous != null)) + @as(usize, @intFromBool(snapshot.rejected != null));
    const rows = try allocator.alloc([]Value, n);
    errdefer allocator.free(rows);
    var built: usize = 0;
    errdefer for (rows[0..built]) |row| {
        allocator.free(row[1].Str);
        allocator.free(row[4].Str);
        allocator.free(row);
    };
    for ([_]?vg.Generation{ snapshot.live, snapshot.previous, snapshot.rejected }) |item| {
        const entry = item orelse continue;
        const row = try allocator.alloc(Value, cols.len);
        errdefer allocator.free(row);
        row[0] = .{ .Int = entry.id };
        row[1] = .{ .Str = try allocator.dupe(u8, @tagName(entry.state)) };
        errdefer allocator.free(row[1].Str);
        row[2] = .{ .Int = @intCast(entry.entity_count) };
        row[3] = .{ .Int = @intCast(entry.expected_count) };
        row[4] = .{ .Str = try std.fmt.allocPrint(allocator, "{x:0>16}", .{entry.digest}) };
        row[5] = .{ .Int = entry.built_at };
        rows[built] = row;
        built += 1;
    }
    return .{ .columns = columns, .rows = rows, .flags = .empty, .owns_value_memory = true };
}
