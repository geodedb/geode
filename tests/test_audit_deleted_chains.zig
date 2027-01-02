// CANARY: REQ=REQ-AUDIT-DELETED-CHAINS; FEATURE="StorageEngine"; ASPECT=PropertyChainIndex; STATUS=TESTED; TEST=tests/test_audit_deleted_chains.zig; OWNER=storage; UPDATED=2026-12-24
// Audit 2026-12-22 (MEM-ENG): graph-storage keeps a digest of each node's and
// relationship's property names in memory (`property_chain_index`) and does
// not drop it when the node or relationship is deleted, so a graph that
// creates and deletes grew until the restart, and by the nodes of every
// failed CREATE: their undo deletes them.

const std = @import("std");
const geode = @import("geode");

const testing = std.testing;
const graph_store = geode.graph_store;
const execution = geode.execution;
const query_arena = geode.query_arena;

const G = "gchains";
const use = "USE GRAPH " ++ G ++ "; ";

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// The value of a one-row, one-column answer, else 0.
fn run(session: *execution.SessionState, q: []const u8) !i64 {
    const a = testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const prev_scratch = query_arena.pushScratchAllocator(scratch.allocator());
    defer query_arena.popScratchAllocator(prev_scratch);
    var parsed = try geode.parseGql(q, a);
    defer parsed.deinit();
    const catalog = try execution.ensureCatalogInstance(a);
    var result = try execution.executeProgramWithContext(a, &parsed.program, .{ .catalog = catalog, .session_state = session });
    defer result.deinit(a);
    if (result.rows.len != 1 or result.rows[0].len != 1) return 0;
    return switch (result.rows[0][0]) {
        .Int => |v| v,
        else => 0,
    };
}

/// The digests every shard of G holds.
fn chains() !usize {
    const adapter = graph_store.getGlobalAdapter() orelse return error.NoAdapter;
    const mg = adapter.engines.get(G) orelse return error.GraphNotFound;
    var n: usize = 0;
    for (mg.engine.shards) |shard| n += shard.property_index.chains.count();
    return n;
}

/// The same after a start, which loads them on first use.
fn chainsLoaded() !usize {
    const adapter = graph_store.getGlobalAdapter() orelse return error.NoAdapter;
    const mg = try adapter.openExistingGraph(G);
    for (mg.engine.shards) |shard| try shard.ensureDerivedHydrated();
    return chains();
}

test "MEM-ENG: a deleted node or relationship leaves no property digest in memory" {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_dir = try tmp.dir.realPathFileAlloc(io(), ".", a);
    defer a.free(data_dir);
    defer graph_store.setDataDirOverride(a, null);
    const sum = use ++ "MATCH (x:Keep)-[r:R]->(y:Keep) RETURN sum(x.i + y.i + r.w) AS s";
    const missing = use ++ "MATCH (x:Keep) WHERE x.nothing IS NULL RETURN count(x) AS c";
    var want: i64 = 0;
    {
        const store = try graph_store.initGlobalStore(a, data_dir);
        defer graph_store.deinitGlobalStore();
        defer execution.cleanupCatalogInstance();
        var session = execution.SessionState.init(a);
        defer session.deinit();
        try store.createGraph(G);
        _ = try run(&session, use ++ "FOR i IN range(0, 50) CREATE (:Keep {i: i})-[:R {w: i}]->(:Keep {i: i + 1000})");
        want = try run(&session, sum);
        try testing.expect(want > 0);
        const before = try chains();
        try testing.expect(before >= 150);
        for (0..3) |_| {
            _ = try run(&session, use ++ "FOR i IN range(0, 300) CREATE (:Gone {i: i})-[:R {w: i}]->(:Gone {i: i})");
            try testing.expect(try chains() >= before + 900);
            _ = try run(&session, use ++ "MATCH (n:Gone) DETACH DELETE n");
            const after = try chains();
            std.debug.print("property digests: {d} before, {d} after 600 nodes and 300 relationships came and went\n", .{ before, after });
            try testing.expectEqual(before, after);
        }
        // A delete that is undone: the properties are all there, and one the
        // nodes do not have still is not.
        _ = try run(&session, use ++ "START TRANSACTION; MATCH (n:Keep) DETACH DELETE n; ROLLBACK");
        try testing.expectEqual(want, try run(&session, sum));
        try testing.expectEqual(@as(i64, 100), try run(&session, missing));
        _ = try run(&session, use ++ "MATCH (x:Keep) SET x.i = x.i + 1");
        want += 100;
        try testing.expectEqual(want, try run(&session, sum));
    }
    // A session that only deletes: the digests stay away after its restart.
    var left: usize = 0;
    for (0..3) |start| {
        _ = try graph_store.initGlobalStore(a, data_dir);
        defer graph_store.deinitGlobalStore();
        defer execution.cleanupCatalogInstance();
        var session = execution.SessionState.init(a);
        defer session.deinit();
        if (start == 0) {
            _ = try run(&session, use ++ "FOR i IN range(0, 300) CREATE (:Gone {i: i})-[:R {w: i}]->(:Gone {i: i})");
            continue;
        }
        const loaded = try chainsLoaded();
        std.debug.print("property digests at start {d}: {d}\n", .{ start, loaded });
        if (start == 2) {
            try testing.expectEqual(left, loaded);
            continue;
        }
        _ = try run(&session, use ++ "MATCH (n:Gone) DETACH DELETE n");
        left = try chains();
        try testing.expectEqual(loaded - 900, left);
    }
    _ = try graph_store.initGlobalStore(a, data_dir);
    defer graph_store.deinitGlobalStore();
    defer execution.cleanupCatalogInstance();
    var session = execution.SessionState.init(a);
    defer session.deinit();
    try testing.expectEqual(want, try run(&session, sum));
    try testing.expectEqual(@as(i64, 100), try run(&session, missing));
}
