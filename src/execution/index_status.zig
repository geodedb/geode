//! Administrative graph-local progress. Catalog names are copied under
//! the catalog lock and released before acquiring any storage handles.
// CANARY: REQ=REQ-SONNY-INDEX-BUILD-TELEMETRY-001; FEATURE="IndexBuild"; ASPECT=Status; STATUS=TESTED; TEST=tests/test_index_build_telemetry.zig; OWNER=execution; UPDATED=2026-12-30
const std = @import("std");
const ast = @import("../gql/ast.zig");
const metadata = @import("../gql/language_metadata.zig");
const Allocator = std.mem.Allocator;
const execution = @import("../execution.zig");
const session_graph = @import("session_graph.zig");
const Value = @import("../value_types.zig").Value;
const build = @import("../index/build_tracker.zig");
const vectors = @import("../index/index_manager.zig");
const graphs = @import("../graph_store.zig");
const helpers = @import("execution_helpers.zig");
const Result = execution.ExecutionResult;

const Index = struct {
    name: []const u8,
    kind: enum { vector, fulltext },
    fn less(_: void, a: Index, b: Index) bool {
        const result = std.mem.order(u8, a.name, b.name);
        return if (result == .eq) @intFromEnum(a.kind) < @intFromEnum(b.kind) else result == .lt;
    }
    fn read(self: Index, a: Allocator, graph: []const u8) !?build.Snapshot {
        switch (self.kind) {
            .vector => {
                const m = vectors.getGlobalIndexManager() orelse return null;
                const key = try vectors.runtimeKey(a, graph, self.name);
                defer a.free(key);
                return m.build_progress.read(key);
            },
            .fulltext => {
                // Do not open a graph or an index just to look at its status.
                const adapter = graphs.getGlobalAdapter() orelse return null;
                const io = std.Io.Threaded.global_single_threaded.io();
                adapter.mutex.lockUncancelable(io);
                defer adapter.mutex.unlock(io);
                const mg = adapter.engines.get(graph) orelse return null;
                const fa = mg.fts_adapter orelse return null;
                return fa.build_progress.read(self.name);
            },
        }
    }
};

pub fn execute(a: Allocator, stmt: ast.CallProcedure, ctx: execution.ExecutionContext) !Result {
    switch (stmt.procedure) {
        .Call => |call| if (call.args.len != 0) return error.InvalidArgs,
        else => return error.InvalidArgs,
    }
    const graph = session_graph.current(ctx);
    try session_graph.authorizeSchemaChange(ctx, graph);
    var list: std.ArrayList(Index) = .empty;
    defer {
        for (list.items) |item| a.free(item.name);
        list.deinit(a);
    }
    {
        const io = std.Io.Threaded.global_single_threaded.io();
        ctx.catalog.rwlock.lockSharedUncancelable(io);
        defer ctx.catalog.rwlock.unlockShared(io);
        var it = ctx.catalog.indexes.valueIterator();
        while (it.next()) |idx| {
            if (!std.mem.eql(u8, idx.graph, graph)) continue;
            const vector = std.mem.eql(u8, idx.index_type, "vector") or std.mem.eql(u8, idx.index_type, "vector_f32");
            if (!vector and !std.mem.startsWith(u8, idx.index_type, "fulltext")) continue;
            try list.ensureUnusedCapacity(a, 1);
            list.appendAssumeCapacity(.{ .name = try a.dupe(u8, idx.name), .kind = if (vector) .vector else .fulltext });
        }
    }
    std.mem.sort(Index, list.items, {}, Index.less);
    const result = try render(a, graph, list.items);
    if (stmt.yield_items) |items| return helpers.filterYieldColumns(a, result, items);
    return result;
}

fn render(a: Allocator, graph: []const u8, list: []const Index) !Result {
    const cols = metadata.index_build_columns;
    const columns = try a.alloc([]const u8, cols.len);
    errdefer a.free(columns);
    var names: usize = 0;
    errdefer for (columns[0..names]) |name| a.free(name);
    for (cols, 0..) |c, i| {
        columns[i] = try a.dupe(u8, c.name);
        names += 1;
    }
    const rows = try a.alloc([]Value, list.len);
    errdefer a.free(rows);
    var n: usize = 0;
    errdefer for (rows[0..n]) |row| {
        for (row[0..3]) |value| a.free(value.Str);
        a.free(row);
    };
    for (list) |item| {
        const info = try item.read(a, graph);
        const row = try a.alloc(Value, cols.len);
        errdefer a.free(row);
        row[0] = .{ .Str = try a.dupe(u8, item.name) };
        errdefer a.free(row[0].Str);
        row[1] = .{ .Str = try a.dupe(u8, @tagName(item.kind)) };
        errdefer a.free(row[1].Str);
        row[2] = .{ .Str = try a.dupe(u8, if (info) |s| @tagName(s.state) else "unobserved") };
        if (info) |data| {
            row[3] = .{ .Int = @intCast(data.done) };
            row[4] = .{ .Int = @intCast(data.expected) };
            row[5] = .{ .Int = data.elapsed_ms };
            row[6] = .{ .Int = @intCast(data.peak) };
        } else {
            @memset(row[3..], .{ .Null = {} });
        }
        rows[n] = row;
        n += 1;
    }
    return .{ .columns = columns, .rows = rows, .owns_value_memory = true, .flags = .empty };
}
