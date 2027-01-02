// The node cache is bounded, and empty after a restart that hydrates from a
// snapshot. Four readers walked a cache as if it held everything:
//   - the node universe of every `CALL algo.*` procedure, and of the graph
//     statistics: evicted nodes were missing from the answer in a transaction
//     body (`START TRANSACTION { CALL ... }`), which reads the store itself
//     and not a snapshot;
//   - MERGE of a node pattern without a label: an evicted node was not found,
//     and MERGE created a second one;
//   - a cluster leader's MATCH ... SET without a label: evicted nodes were not
//     updated;
//   - knn() without an index over an edge property: evicted edges were left
//     out, or the property was unknown.
// Each statement here runs with its nodes, or edges, out of the cache. The
// last test holds the other readers of a whole graph to the same rule.
//
// CANARY: REQ=REQ-AUDIT-ROWSEC-EVICTED-NODES; FEATURE="BoundedNodeCache"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_rowsec_evicted_nodes.zig; OWNER=storage; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const h = @import("rls_session_harness.zig");
const c = @import("sonny3348_cluster_harness.zig");
const evicted = @import("evicted_nodes_harness.zig");

const cluster_mod = geode.distributed.cluster;
const raft_apply = geode.distributed.raft_apply;
const graph_store = geode.graph_store;

/// Run `query` with the session's context active, as the server does; its
/// policies apply only then.
fn run(s: *h.Session, query: []const u8) !geode.execution.ExecutionResult {
    const prev = geode.execution.pushActiveContext(&s.ctx);
    defer geode.execution.popActiveContext(prev);
    return s.run(query);
}

fn sortedRows(s: *h.Session, query: []const u8) ![]const u8 {
    const aa = s.arena.allocator();
    const rows = try aa.dupe([]const u8, try h.rowsOf(s, query));
    std.mem.sort([]const u8, rows, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return std.mem.join(aa, ";", rows);
}

fn seed(s: *h.Session) !void {
    try s.execAs(null, "CREATE (:Doc {s: 'a'})-[:E]->(:Doc {s: 'b'})");
    try s.execAs(null, "MATCH (b:Doc {s: 'b'}) CREATE (b)-[:E]->(:Doc {s: 'c'})");
    try s.execAs(null, "MATCH (b:Doc {s: 'b'}) CREATE (b)-[:E]->(:Hidden {s: 'h'})");
}

fn algorithmsReadEveryNode(mode: h.Mode) !void {
    try evicted.boundCaches();
    defer evicted.restoreCaches();
    var s = try h.Session.init(mode);
    defer s.deinit();
    try seed(&s);
    const store = graph_store.getGlobalStore(testing.allocator);
    const hidden = mode != .no_policy;
    const aa = s.arena.allocator();
    const names = [_][]const u8{ "a", "b", "c", "h" };
    var ids: [names.len]u64 = undefined;
    for (names, &ids) |name, *id| id.* = try s.idOf(name);
    var filler: evicted.Filler = .{};
    try filler.init(store);
    try s.restrict("Hidden");

    const shown: usize = if (hidden) 3 else 4;
    var wrong: usize = 0;
    for ([_]bool{ false, true }) |body| for ([_][]const u8{
        "CALL algo.degree.stream()",
        "CALL algo.pagerank.stream()",
        "CALL algo.closeness.stream()",
        "CALL algo.unionfind.stream()",
        "CALL algo.labelpropagation.stream()",
        "CALL algo.scc.stream()",
    }) |call| {
        const q = if (body) try std.fmt.allocPrint(aa, "START TRANSACTION {{ {s} }}", .{call}) else call;
        try filler.evict(store);
        var result = try run(&s, q);
        defer result.deinit(aa);
        for (ids[0..shown], names[0..shown]) |id, name| {
            var n: usize = 0;
            for (result.rows) |row| {
                if (row[0] == .Int and row[0].Int == @as(i64, @intCast(id))) n += 1;
            }
            if (n == 1) continue;
            wrong += 1;
            std.debug.print("{s} ({s}): {d} rows for node {s}\n", .{ q, @tagName(mode), n, name });
        }
        if (result.rows.len != shown) {
            wrong += 1;
            std.debug.print("{s} ({s}): {d} rows, not {d}\n", .{ q, @tagName(mode), result.rows.len, shown });
        }
    };
    try testing.expectEqual(@as(usize, 0), wrong);

    // Edges over ordered pairs: 3 of 12, or 2 of 6 without the hidden node.
    for ([_][]const u8{ "CALL algo.density()", "START TRANSACTION { CALL algo.density() }" }) |q| {
        try filler.evict(store);
        var density = try run(&s, q);
        defer density.deinit(aa);
        const d = density.rows[0][0].Decimal;
        const got = @as(f64, @floatFromInt(d.coeff)) / std.math.pow(f64, 10, @floatFromInt(d.scale));
        try testing.expectApproxEqAbs(@as(f64, if (hidden) 2.0 / 6.0 else 3.0 / 12.0), got, 0.001);
    }
}

test "an algorithm answers for nodes that are not in the cache" {
    try algorithmsReadEveryNode(.no_policy);
}

test "an algorithm under a row policy answers for the visible nodes that are not in the cache" {
    try algorithmsReadEveryNode(.label_policy);
}

// Where a walk starts decides the direction of a bridge and the component an
// articulation point is counted in. It started where a hash table's order,
// which changes with the number of nodes, put it.
test "an unrelated node does not change what an algorithm answers" {
    var s = try h.Session.init(.no_policy);
    defer s.deinit();
    for (0..24) |_| try s.execAs(null, "CREATE (:Doc)-[:E]->(:Doc)");
    const calls = [_][]const u8{ "CALL algo.bridges.stream()", "START TRANSACTION { CALL algo.bridges.stream() }" };
    var before: [calls.len][]const u8 = undefined;
    for (calls, &before) |q, *b| b.* = try sortedRows(&s, q);
    for (0..80) |_| try s.execAs(null, "CREATE (:Other)");
    for (calls, before) |q, b| try testing.expectEqualStrings(b, try sortedRows(&s, q));
    try testing.expectEqualStrings(before[0], before[1]);
}

test "MERGE without a label finds a node that is not in the cache" {
    try evicted.boundCaches();
    defer evicted.restoreCaches();
    var s = try h.Session.init(.no_policy);
    defer s.deinit();
    try seed(&s);
    const store = graph_store.getGlobalStore(testing.allocator);
    const c_id = try s.idOf("c");
    var filler: evicted.Filler = .{};
    try filler.init(store);

    try filler.evict(store);
    const merged = try run(&s, "MERGE (n {s: 'c'}) RETURN id(n) AS id");
    try testing.expectEqual(@as(usize, 1), merged.rows.len);
    try testing.expectEqual(@as(i64, @intCast(c_id)), merged.rows[0][0].Int);
    try testing.expectEqualStrings("1", try sortedRows(&s, "MATCH (n {s: 'c'}) RETURN count(n) AS n"));

    // A pattern nothing matches still creates its node, once.
    try filler.evict(store);
    try s.execAs(null, "MERGE (n {s: 'new'})");
    try filler.evict(store);
    try s.execAs(null, "MERGE (n {s: 'new'})");
    try testing.expectEqualStrings("1", try sortedRows(&s, "MATCH (n {s: 'new'}) RETURN count(n) AS n"));
}

test "a cluster leader's MATCH ... SET without a label updates nodes that are not in the cache" {
    // SONNY-6770: raw Linux syscalls (SIGSYS on macOS).
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try evicted.boundCaches();
    defer evicted.restoreCaches();
    var s = try h.Session.init(.no_policy);
    defer s.deinit();
    try seed(&s);
    const store = graph_store.getGlobalStore(testing.allocator);
    var filler: evicted.Filler = .{};
    try filler.init(store);

    raft_apply.setGlobalStore(store);
    defer raft_apply.resetGlobalStore();
    var cl: c.Cluster = undefined;
    try cl.init(testing.allocator);
    defer cl.deinit();
    const deadline = c.nowMs() + 10_000;
    while (cl.leader.raft.committedIndex() == 0) {
        if (c.nowMs() > deadline) return error.NoCommit;
        std.Io.sleep(std.Io.Threaded.global_single_threaded.io(), .{ .nanoseconds = 5 * std.time.ns_per_ms }, .awake) catch {};
    }
    cluster_mod.setGlobalClusterCoordinator(cl.leader);
    defer cluster_mod.clearGlobalClusterCoordinator();

    const before = try cl.settle();
    try filler.evict(store);
    try s.execAs(null, "MATCH (n) SET n.touched = 1");
    try testing.expect(try cl.settle() > before);
    try testing.expectEqualStrings("a;b;c;h", try sortedRows(&s, "MATCH (n) WHERE n.touched = 1 RETURN n.s AS s"));
}

test "knn() without an index finds edges that are not in the cache" {
    try evicted.boundCaches();
    defer evicted.restoreCaches();
    var s = try h.Session.init(.no_policy);
    defer s.deinit();
    try s.execAs(null, "CREATE (:Doc {s: 'a'})-[:E {w: vectorf32([1.0, 0.0])}]->(:Doc {s: 'b'})");
    try s.execAs(null, "MATCH (b:Doc {s: 'b'}) CREATE (b)-[:E {w: vectorf32([0.0, 1.0])}]->(:Doc {s: 'c'})");
    const store = graph_store.getGlobalStore(testing.allocator);
    var filler: evicted.Filler = .{};
    try filler.init(store);
    try filler.initEdges(store);
    try filler.evictEdges(store);
    try testing.expectEqualStrings("2", try sortedRows(&s, "RETURN size(knn('w', vectorf32([0.0, 1.0]), 5, 'l2')) AS n"));
}

test "constraint and index builds, listings and DELETE read what is not in the cache" {
    try evicted.boundCaches();
    defer evicted.restoreCaches();
    var s = try h.Session.init(.no_policy);
    defer s.deinit();
    try s.execAs(null, "CREATE (:Doc {s: 'a', k: 1, emb: vectorf32([1.0, 0.0])})-[:E {ek: 1}]->(:Doc {s: 'b', k: 1, emb: vectorf32([0.0, 1.0])})");
    try s.execAs(null, "CREATE (:Other {o: 1})");
    const store = graph_store.getGlobalStore(testing.allocator);
    var filler: evicted.Filler = .{};
    try filler.init(store);
    try filler.initEdges(store);
    const evict = struct {
        fn all(f: *const evicted.Filler, st: *graph_store.GraphStore) !void {
            try f.evictEdges(st);
            try f.evict(st);
        }
    }.all;

    try evict(&filler, store);
    try testing.expectError(error.UniqueConstraintViolation, s.execAs(null, "CREATE CONSTRAINT one_k FOR (d:Doc) REQUIRE d.k IS UNIQUE"));
    try evict(&filler, store);
    try testing.expectError(error.NotNullConstraintViolation, s.execAs(null, "CREATE CONSTRAINT has_z FOR (d:Doc) REQUIRE d.z IS NOT NULL"));

    try evict(&filler, store);
    try s.execAs(null, "CREATE INDEX doc_emb ON Doc (emb) USING vector");
    try evict(&filler, store);
    try testing.expectEqualStrings("2", try sortedRows(&s, "RETURN size(knn('emb', vectorf32([0.0, 1.0]), 5, 'l2')) AS n"));

    const Case = struct { q: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .q = "MATCH (n) RETURN count(n) AS n", .want = "3" },
        .{ .q = "MATCH ()-[r]->() RETURN count(r) AS n", .want = "1" },
        .{ .q = "MATCH (n) WHERE n.k = 1 RETURN n.s AS s", .want = "a;b" },
        .{ .q = "MATCH ()-[r:E]->() RETURN r.ek AS k", .want = "1" },
        .{ .q = "CALL db.labels()", .want = "Doc;Other" },
        .{ .q = "CALL db.relationshipTypes()", .want = "E" },
        .{ .q = "CALL db.propertyKeys()", .want = "ek;emb;k;o;s" },
    }) |case| {
        try evict(&filler, store);
        const got = try sortedRows(&s, case.q);
        testing.expectEqualStrings(case.want, got) catch |err| {
            std.debug.print("{s}\n", .{case.q});
            return err;
        };
    }

    try evict(&filler, store);
    try s.execAs(null, "MATCH (n) DETACH DELETE n");
    try testing.expectEqualStrings("0", try sortedRows(&s, "MATCH (n) RETURN count(n) AS n"));
}
