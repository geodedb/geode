// The label-deny check behind the graph procedures.
//
// The algorithms visit visible nodes only; the check behind them reads the
// ids in the rows again. It ran in the transports, after YIELD and RETURN,
// on `nodeId`, `sourceId` and `targetId` only: a `path` list was never
// checked, an id column a RETURN renamed or counted was gone, and a value
// that names no node passed. "Found nowhere" also passed as "deleted" when
// the node's graph was not loaded.
//
// CANARY: REQ=REQ-AUDIT-ROWSEC-ALGO-ROWS; FEATURE="RLS Algorithm Filtering"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_rowsec_algo_rows.zig; OWNER=security; UPDATED=2026-12-23

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const h = @import("rls_session_harness.zig");
const rls_types = @import("rls_types");
const rls_filter = @import("grpc_impl").rls_filter;

const execution = geode.execution;
const graph_store = geode.graph_store;
const Value = h.Value;

fn idOf(s: *h.Session, name: []const u8) !u64 {
    const q = try std.fmt.allocPrint(s.arena.allocator(), "MATCH (n {{s: '{s}'}}) RETURN id(n) AS id", .{name});
    const r = try s.run(q);
    return @intCast(r.rows[0][0].Int);
}

test "a walk that sees a hidden node returns it in no id column, before YIELD and RETURN" {
    // The procedure's own columns, and what a RETURN makes of them: the
    // number of nodes in each path, or the ids under another name.
    const queries = [_][]const u8{
        "CALL algo.bfs.stream({a}, {maxDepth: 2})",
        "CALL algo.dfs.stream({a}, {maxDepth: 2}) YIELD path RETURN size(path) AS n",
        "CALL algo.dijkstra.stream({a}, {h}, 'w') YIELD cost RETURN cost > 2 AS far",
        "CALL algo.degree.stream() YIELD nodeId RETURN nodeId AS x",
        "CALL algo.unionfind.stream()",
    };
    var failures: usize = 0;
    for (queries) |template| {
        var s = try h.Session.init(.label_policy);
        defer s.deinit();
        const aa = s.arena.allocator();
        try s.execAs(null, "CREATE (:Doc {s: 'a'})-[:E {w: 1}]->(:Hidden {s: 'h'})");
        const a = try idOf(&s, "a");
        const hid = try idOf(&s, "h");
        const with_a = try std.mem.replaceOwned(u8, aa, template, "{a}", try std.fmt.allocPrint(aa, "{d}", .{a}));
        const q = try std.mem.replaceOwned(u8, aa, with_a, "{h}", try std.fmt.allocPrint(aa, "{d}", .{hid}));
        const before = try h.rowsOf(&s, q);
        try s.restrict("Hidden");
        execution.algo_scope.test_walk_sees_all = true;
        const during = h.rowsOf(&s, q);
        execution.algo_scope.test_walk_sees_all = false;
        const after = try h.rowsOf(&s, q);
        // Each query has a row that is there because of `h`.
        try testing.expect(!std.mem.eql(u8, try std.mem.join(aa, ";", before), try std.mem.join(aa, ";", after)));
        for (try during) |row| {
            const known = for (after) |r| {
                if (std.mem.eql(u8, r, row)) break true;
            } else false;
            if (!known) {
                failures += 1;
                std.debug.print("{s}\n  row {s} names a hidden node\n", .{ q, row });
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), failures);
}

fn result(columns: []const []const u8, rows: []const []const Value) !execution.ExecutionResult {
    const a = testing.allocator;
    const cols = try a.alloc([]const u8, columns.len);
    for (columns, cols) |c, *out| out.* = try a.dupe(u8, c);
    const out_rows = try a.alloc([]Value, rows.len);
    for (rows, out_rows) |row, *out| out.* = try a.dupe(Value, row);
    return .{ .columns = cols, .rows = out_rows, .flags = std.ArrayList([]const u8).empty };
}

test "a value that names no node drops its row, a deleted node keeps it" {
    var s = try h.Session.init(.label_policy);
    defer s.deinit();
    const store = graph_store.getGlobalStore(testing.allocator);
    const seen = try store.createNodeWithGraph(&.{"Doc"}, "default");
    const hidden = try store.createNodeWithGraph(&.{"Hidden"}, "default");
    const gone = try store.createNodeWithGraph(&.{"Hidden"}, "default");
    store.deleteNode(gone);
    try s.restrict("Hidden");
    const engine = s.label_engine.?;

    const S: Value = .{ .Int = @intCast(seen) };
    const H: Value = .{ .Int = @intCast(hidden) };
    const G: Value = .{ .Int = @intCast(gone) };
    const columns = [_][]const u8{ "score", "nodeId", "sourceId", "targetId", "path" };
    const one: Value = .{ .Int = 1 };
    var seen_path = [_]Value{ S, S };
    var gone_path = [_]Value{ S, G };
    var hidden_path = [_]Value{ S, H };
    var negative_path = [_]Value{ S, .{ .Int = -1 } };
    var text_path = [_]Value{ S, .{ .Str = "x" } };
    const good: Value = .{ .List = &seen_path };
    const rows = [_][]const Value{
        &.{ one, S, S, S, good },
        &.{ one, G, S, S, .{ .List = &gone_path } },
        &.{ one, S, S, S, .Null },
        // Dropped, each for one column.
        &.{ one, H, S, S, good },
        &.{ one, S, H, S, good },
        &.{ one, S, S, H, good },
        &.{ one, S, S, S, .{ .List = &hidden_path } },
        &.{ one, S, S, S, .{ .List = &negative_path } },
        &.{ one, S, S, S, .{ .List = &text_path } },
        &.{ one, .{ .Int = -1 }, S, S, good },
        &.{ one, .{ .Str = "x" }, S, S, good },
        &.{ one, S, S, S },
    };
    var r = try result(&columns, &rows);
    defer r.deinit(testing.allocator);
    try execution.algo_row_filter.filterProcedureRows(testing.allocator, &r, engine, store, h.session_user, "default", null);
    try testing.expectEqual(@as(usize, 3), r.rows.len);

    // Leiden's community is a number, Louvain's the id of a node.
    for ([_]?[]const u8{ null, "community" }, [_]usize{ 1, 0 }) |also, want| {
        var c = try result(&.{ "nodeId", "community" }, &.{&.{ S, H }});
        defer c.deinit(testing.allocator);
        try execution.algo_row_filter.filterProcedureRows(testing.allocator, &c, engine, store, h.session_user, "default", also);
        try testing.expectEqual(want, c.rows.len);
    }

    // The transports see what a RETURN made: any value may bear the name.
    var t = try result(&columns, &rows);
    defer t.deinit(testing.allocator);
    const removed = try rls_filter.applyAlgorithmRLSFilter(testing.allocator, &t, engine, store, h.session_user, "default");
    try testing.expectEqual(@as(usize, 3), removed);
}

test "a node whose graph is not loaded is not taken for a deleted one" {
    var s = try h.Session.init(.label_policy);
    defer s.deinit();
    const hidden = blk: {
        const store = graph_store.getGlobalStore(testing.allocator);
        try store.createGraph("g2");
        break :blk try store.createNodeWithGraph(&.{"Hidden"}, "g2");
    };
    graph_store.deinitGlobalStore();
    // As after a crash: no saved id map, so the graph's nodes are known only
    // once its first access has built it.
    {
        var dir = try s.tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
        defer dir.close(testing.io);
        var walker = try dir.walk(testing.allocator);
        defer walker.deinit();
        var deleted: usize = 0;
        while (try walker.next(testing.io)) |entry| {
            if (!std.mem.eql(u8, entry.basename, "idmap.snapshot")) continue;
            try entry.dir.deleteFile(testing.io, entry.basename);
            deleted += 1;
        }
        try testing.expect(deleted > 0);
    }
    const store = graph_store.getGlobalStore(testing.allocator);
    try testing.expect(store.getIdMap("g2") == null or store.getIdMap("g2").?.nodeSlot(hidden) == null);
    try s.restrict("Unused");
    try s.label_engine.?.addDenyPolicy("g2", "Hidden", h.session_user);
    var r = try result(&.{"nodeId"}, &.{&.{.{ .Int = @intCast(hidden) }}});
    defer r.deinit(testing.allocator);
    const removed = try rls_filter.applyAlgorithmRLSFilter(testing.allocator, &r, s.label_engine.?, store, h.session_user, "g2");
    try testing.expectEqual(@as(usize, 1), removed);

    // A graph that cannot be loaded shows no node to be deleted.
    try testing.expect(store.forceHydrationQuarantineForTest("g2"));
    defer graph_store.clearQuarantinedReadError();
    var unknown = try result(&.{"nodeId"}, &.{&.{.{ .Int = 12345 }}});
    defer unknown.deinit(testing.allocator);
    try testing.expectError(error.StorageReadFailed, rls_filter.applyAlgorithmRLSFilter(testing.allocator, &unknown, s.label_engine.?, store, h.session_user, "g2"));
    try testing.expectEqual(@as(usize, 0), unknown.rows.len);
}

test "only a procedure's own columns are read as node ids by the transports" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, bool }{
        .{ "CALL algo.degree.stream()", true },
        .{ "CALL algo.degree.stream() YIELD degree RETURN degree AS nodeId", false },
        .{ "CALL algo.degree.stream() YIELD degree AS nodeId", false },
        .{ "MATCH (n:Doc) RETURN count(n) AS nodeId", false },
        .{ "RETURN 5 AS nodeId", false },
    }) |case| {
        const parsed = try geode.parseGql(case[0], arena.allocator());
        testing.expectEqual(case[1], rls_filter.rowsAreProcedureColumns(&parsed.program)) catch |err| {
            std.debug.print("{s}\n", .{case[0]});
            return err;
        };
    }
}
