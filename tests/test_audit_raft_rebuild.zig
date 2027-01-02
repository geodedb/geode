// Audit 2026-12-22, second review: a cluster node that comes back. One that
// restarts right after SIGKILL hears from the leader at once. One with an
// empty data directory says that its store is not the one the log began with.
// One rebuilt as src/distributed/README.md says ("Rebuild one node"), or from
// a snapshot, holds the data, constraints and indexes of the others.
//
// Real `geode serve` processes (audit_cluster_fixture.zig).
//
// CANARY: REQ=REQ-AUDIT-R2-REBUILD-NODE; FEATURE="DistributedCluster"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_raft_rebuild.zig; OWNER=distributed; UPDATED=2026-12-22

const std = @import("std");
const fx = @import("audit_cluster_fixture.zig");

const Cluster = fx.Cluster;
const statusInt = fx.statusInt;
const statusText = fx.statusText;
const lead = fx.lead;
const sh = fx.sh;

test "R2: a follower restarted right after SIGKILL hears from the leader within seconds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var c = try fx.setup(arena.allocator(), threaded.io(), true);
    defer c.deinit();
    for (0..3) |i| try c.spawn(i);
    const f = (try c.waitLeader() + 1) % 3;
    for (0..3) |i| try c.waitUp(i);
    try c.run("CREATE (:K {{k: 1}})", .{});
    for (0..2) |round| {
        c.kill(f);
        c.captures[f].buf.clearRetainingCapacity();
        try c.spawn(f);
        try c.waitUp(f);
        const up = fx.nowMillis();
        while (try statusInt(&c, f, f, "leader_id") orelse 0 == 0) {
            if (fx.nowMillis() - up > 8_000) {
                std.debug.print("round {d}: the restarted node still knows no leader after 8 s\n", .{round});
                return error.NoLeaderHeard;
            }
            fx.sleepMs(200);
        }
    }
}

const base_nodes = 20;

/// Three nodes from one store that has data, a full-text index and, in
/// another graph, a constraint (their DDL is refused in cluster mode, and so
/// is every write to a graph with a constraint).
fn startFromOneStore(c: *Cluster) !void {
    try c.spawn(0);
    try c.waitUp(0);
    try c.run("CREATE GRAPH cg", .{});
    try c.run("USE GRAPH cg; CREATE CONSTRAINT rb_u FOR (n:U) REQUIRE n.k IS UNIQUE", .{});
    try c.run("USE GRAPH cg; CREATE (:U {{k: 4}})", .{});
    try c.run("CREATE INDEX rb_ft FOR (n:D) ON (n.t) USING fulltext", .{});
    for (0..base_nodes) |k| try c.run("CREATE (:D {{k: {d}, v: 0, t: 'common base{d}'}})", .{ k, k });
    try c.run("MATCH (a:D {{k: 1}}), (b:D {{k: 2}}) CREATE (a)-[:R {{w: 7}}]->(b)", .{});
    try c.stopClean(0);
    for (1..3) |i| try sh(c, &.{ "cp", "-r", try c.dataDir(0), try c.dataDir(i) });
    c.clustered = true;
    for (0..3) |i| try c.spawn(i);
    _ = try c.waitLeader();
    for (0..3) |i| try c.waitUp(i);
}

/// `n` nodes from `from` on, and a change to a node of the first store.
fn write(c: *Cluster, from: usize, n: usize) !void {
    for (from..from + n) |k| try lead(c, "CREATE (:D {{k: {d}, v: 0, t: 'common later{d}'}})", .{ k, k });
    try lead(c, "MATCH (n:D {{k: 3}}) SET n.v = {d}", .{from});
}

fn checks(c: *Cluster, total: usize, v: usize) ![]const fx.Check {
    const out = try c.aa.dupe(fx.Check, &.{
        .{ .q = "MATCH (n:D) RETURN count(n) AS c", .want = @intCast(total) },
        .{ .q = "MATCH (n:D {k: 3}) RETURN n.v AS c", .want = @intCast(v) },
        .{ .q = "MATCH (:D {k: 1})-[r:R]->(:D {k: 2}) RETURN r.w AS c", .want = 7 },
        .{ .q = "CALL geode.fts.search('rb_ft', 'common', 500) YIELD node RETURN count(node) AS c", .want = @intCast(total) },
        .{ .q = "CALL geode.fts.search('rb_ft', 'base4', 500) YIELD node RETURN count(node) AS c", .want = 1 },
        .{ .q = "USE GRAPH cg; MATCH (n:U) RETURN count(n) AS c", .want = 1 },
        .{ .q = "MATCH (n:D {k: 21}) RETURN n.k AS c", .want = 21 },
    });
    return out;
}

/// Stop leaders, one at a time, until node `f` leads.
fn makeLeader(c: *Cluster, f: usize) !void {
    for (0..12) |_| {
        const l = try c.waitLeader();
        if (l == f) return;
        try c.stopClean(l);
        c.captures[l].buf.clearRetainingCapacity();
        _ = try c.waitLeader();
        try c.spawn(l);
        try c.waitUp(l);
    }
    return error.NeverLed;
}

/// Node `f`, leading, holds what the others hold and keeps the constraint.
fn leadsLikeTheOthers(c: *Cluster, f: usize, total: usize, v: usize) !void {
    try makeLeader(c, f);
    if (!try c.refuses(f, "USE GRAPH cg; CREATE (:U {k: 4})", "ClusterWriteNotReplicable")) c.failures += 1;
    try lead(c, "CREATE (:D {{k: 9000, v: 0, t: 'common lead'}})", .{});
    for (0..3) |i| try c.expect(i, "the rebuilt node leads", try checks(c, total + 1, v));
    try std.testing.expectEqual(@as(usize, 0), c.failures);
}

fn waitApplied(c: *Cluster, i: usize, index: i64) !void {
    const deadline = fx.nowMillis() + 60_000;
    while (fx.nowMillis() < deadline) : (fx.sleepMs(300)) {
        if ((try statusInt(c, i, i, "applied_index") orelse 0) >= index) return;
    }
    std.debug.print("node {d} never applied entry {d}\n", .{ i + 1, index });
    return error.NotCaughtUp;
}

test "R2: a node started with an empty data directory says that its store is not the log's, and does not pass for a healthy one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var c = try fx.setup(arena.allocator(), threaded.io(), false);
    defer c.deinit();
    try startFromOneStore(&c);
    try write(&c, base_nodes, 5);
    const f = (try c.waitLeader() + 1) % 3;
    c.kill(f);
    try sh(&c, &.{ "rm", "-rf", try c.dataDir(f) });
    // Another leader than the one that saw node f acknowledge entries: that
    // one never sends them again (raft 0.2.9).
    const l = try c.waitLeader();
    try c.stopClean(l);
    c.captures[l].buf.clearRetainingCapacity();
    c.captures[f].buf.clearRetainingCapacity();
    try c.spawn(l);
    try c.waitUp(l);
    _ = try c.waitLeader();
    try c.spawn(f);
    try c.waitUp(f);
    const deadline = fx.nowMillis() + 20_000;
    while (!try statusText(&c, f, "RaftStoreNotThisLog")) : (fx.sleepMs(300)) {
        if (fx.nowMillis() < deadline) continue;
        const out = try c.query(f, "SHOW CLUSTER STATUS");
        defer c.gpa.free(out);
        std.debug.print("the node with an empty store reports {s}\n", .{out[0..@min(out.len, 600)]});
        return error.LooksHealthy;
    }
    try std.testing.expectEqual(@as(?i64, 0), try statusInt(&c, f, f, "applied_index"));
    // The others are as they were.
    for (0..3) |i| if (i != f) try c.expect(i, "beside an empty node", try checks(&c, base_nodes + 5, base_nodes));
    try std.testing.expectEqual(@as(usize, 0), c.failures);
}

test "R2: a node rebuilt from a stopped node's data directory holds data, constraints and indexes, and can lead" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var c = try fx.setup(arena.allocator(), threaded.io(), false);
    defer c.deinit();
    try startFromOneStore(&c);
    try write(&c, base_nodes, 5);
    const l = try c.waitLeader();
    const f = (l + 1) % 3;
    const source = (l + 2) % 3;
    c.kill(f); // its data directory is lost
    try write(&c, base_nodes + 5, 5);
    try sh(&c, &.{ "rm", "-rf", try c.dataDir(f) });

    // The README's steps, with no writes meanwhile.
    try waitApplied(&c, source, (try statusInt(&c, l, l, "applied_index")).?);
    try c.stopClean(source);
    const to = try c.dataDir(f);
    try sh(&c, &.{ "cp", "-r", try c.dataDir(source), to });
    for ([_][]const u8{ "raft/hard_state", "raft/.lock", "raft/peer_versions", ".geode.lock", ".geode_hmac_key", ".geode_admin_password", "server.key", "server.crt" }) |name| {
        try sh(&c, &.{ "rm", "-f", try std.fmt.allocPrint(c.aa, "{s}/{s}", .{ to, name }) });
    }
    c.captures[source].buf.clearRetainingCapacity();
    c.captures[l].buf.clearRetainingCapacity();
    try c.spawn(source);
    try c.waitUp(source);
    _ = try c.waitLeader();
    c.captures[f].buf.clearRetainingCapacity();
    try c.spawn(f);
    try c.waitUp(f);
    try write(&c, base_nodes + 10, 5);
    const total = base_nodes + 15;
    for (0..3) |i| try c.expect(i, "after the rebuild", try checks(&c, total, base_nodes + 10));
    try leadsLikeTheOthers(&c, f, total, base_nodes + 10);
}

test "R2: a leader's snapshot brings the constraints and index definitions with the data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var c = try fx.setup(arena.allocator(), threaded.io(), false);
    defer c.deinit();
    c.snapshot_entries = "20";
    try startFromOneStore(&c);
    try write(&c, base_nodes, 5);
    const f = (try c.waitLeader() + 1) % 3;
    c.kill(f);
    try write(&c, base_nodes + 5, 60); // the leader compacts its log
    try sh(&c, &.{ "rm", "-f", try std.fmt.allocPrint(c.aa, "{s}/geode_catalog.dat", .{try c.dataDir(f)}) });
    c.captures[f].buf.clearRetainingCapacity();
    try c.spawn(f);
    try c.waitUp(f);
    const total = base_nodes + 65;
    for (0..3) |i| try c.expect(i, "after the snapshot", try checks(&c, total, base_nodes + 5));
    c.drain();
    try std.testing.expect(std.mem.indexOf(u8, c.captures[f].buf.items, "restored from the leader's snapshot") != null);
    try leadsLikeTheOthers(&c, f, total, base_nodes + 5);
}
