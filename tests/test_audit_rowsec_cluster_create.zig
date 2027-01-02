// Audit 2026-12-22: a cluster leader's MATCH ... CREATE binds only the rows
// the session's MATCH can see, as a single node does. The leader resolved its
// candidates on graph, tenant, labels and properties only: it made edges to
// hidden nodes, evaluated WHERE on them, and refused a statement as ambiguous
// because of one.
//
// An in-process 3-node cluster (the SONNY-3348 fixture) and a single node run
// the same statements as user bob, under a label deny and under an expression
// policy, and must leave the same edges. No mocks.
//
// CANARY: REQ=REQ-AUDIT-ROWSEC-CLUSTER-CREATE; FEATURE="DistributedCluster"; ASPECT=MatchCreateRowVisibility; STATUS=TESTED; TEST=tests/test_audit_rowsec_cluster_create.zig; OWNER=distributed; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const h = @import("rls_session_harness.zig");
const c = @import("sonny3348_cluster_harness.zig");

const cluster_mod = geode.distributed.cluster;
const raft_apply = geode.distributed.raft_apply;
const graph_store = geode.graph_store;

const Case = struct {
    q: []const u8,
    /// Edges at the visible nodes after it.
    p1: usize,
    p2: usize,
};

const cases = [_]Case{
    // The hidden node is not matched: no edge.
    .{ .q = "MATCH (a:Doc {s: 'p1'}), (b:Doc {s: 'leak'}) CREATE (a)-[:X]->(b)", .p1 = 0, .p2 = 0 },
    .{ .q = "MATCH (a:Doc {s: 'leak'}), (b:Doc {s: 'p1'}) CREATE (a)-[:X]->(b)", .p1 = 0, .p2 = 0 },
    // WHERE is not evaluated on it: neither a match nor an error tells.
    .{ .q = "MATCH (a:Doc {s: 'p1'}), (b:Doc {s: 'leak'}) WHERE b.cls = 'secret' CREATE (a)-[:X]->(b)", .p1 = 0, .p2 = 0 },
    .{ .q = "MATCH (a:Doc {s: 'p1'}), (b:Doc {s: 'leak'}) WHERE 1 / (b.a - 1) = 1 CREATE (a)-[:X]->(b)", .p1 = 0, .p2 = 0 },
    // `a: 1` is the hidden node and p1: only p1 is seen, so it is one match.
    .{ .q = "MATCH (a:Doc {s: 'p2'}), (b:Doc {a: 1}) CREATE (a)-[:X]->(b)", .p1 = 1, .p2 = 1 },
    // And between visible nodes as before.
    .{ .q = "MATCH (a:Doc {s: 'p1'}), (b:Doc {s: 'p2'}) WHERE b.a = 2 CREATE (a)-[:X]->(b)", .p1 = 2, .p2 = 2 },
};

fn runCases(mode: h.Mode, clustered: bool) !usize {
    var s = try h.Session.init(mode);
    defer s.deinit();
    try s.execAs(null, "CREATE (:Doc:Hidden {s: 'leak', cls: 'secret', a: 1})");
    try s.execAs(null, "CREATE (:Doc {s: 'p1', cls: 'public', a: 1})");
    try s.execAs(null, "CREATE (:Doc {s: 'p2', cls: 'public', a: 2})");
    try s.restrict("Hidden");

    var cl: c.Cluster = undefined;
    if (clustered) {
        raft_apply.setGlobalStore(graph_store.getGlobalStore(testing.allocator));
        errdefer raft_apply.resetGlobalStore();
        try cl.init(testing.allocator);
        errdefer cl.deinit();
        const deadline = c.nowMs() + 10_000;
        while (cl.leader.raft.committedIndex() == 0) {
            if (c.nowMs() > deadline) return error.NoCommit;
            std.Io.sleep(std.Io.Threaded.global_single_threaded.io(), .{ .nanoseconds = 5 * std.time.ns_per_ms }, .awake) catch {};
        }
        _ = try cl.settle();
        cluster_mod.setGlobalClusterCoordinator(cl.leader);
    }
    defer if (clustered) {
        cluster_mod.clearGlobalClusterCoordinator();
        cl.deinit();
        raft_apply.resetGlobalStore();
    };

    var bad: usize = 0;
    for (cases) |case| {
        const err: []const u8 = if (s.execAs(null, case.q)) |_| "" else |e| @errorName(e);
        if (clustered) _ = try cl.settle();
        const got = [_]usize{ h.incidentEdges(try s.idOf("leak")), h.incidentEdges(try s.idOf("p1")), h.incidentEdges(try s.idOf("p2")) };
        if (err.len != 0 or got[0] != 0 or got[1] != case.p1 or got[2] != case.p2) {
            bad += 1;
            std.debug.print("[{s}, {s}] {s}: {s}; edges at leak, p1, p2: {any}, want {{ 0, {d}, {d} }}\n", .{ if (clustered) "cluster leader" else "single node", @tagName(mode), case.q, if (err.len == 0) "ok" else err, got, case.p1, case.p2 });
        }
    }
    return bad;
}

test "a single node's MATCH ... CREATE under row policies (the reference)" {
    try testing.expectEqual(@as(usize, 0), try runCases(.label_policy, false) + try runCases(.expr_policy, false));
}

test "a cluster leader's MATCH ... CREATE under row policies makes the edges a single node makes" {
    // SONNY-6770: raw Linux syscalls (SIGSYS on macOS).
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try testing.expectEqual(@as(usize, 0), try runCases(.label_policy, true) + try runCases(.expr_policy, true));
}
