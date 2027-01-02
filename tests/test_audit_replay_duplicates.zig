// Audit 2026-12-22 CL-1: a node was in the exact property index once per
// `SET n:L`, also when it already had the label: a repeated SET on a standalone
// server, and on a cluster node every replay of the entry after a restart.
// `MATCH (n:L {k: 1})` then returned it several times, counted it several
// times and applied a SET to it several times. The posting list was saved, so
// the duplicate outlived the replay.
//
// Real `geode serve` processes: one standalone, and a cluster of three whose
// nodes are SIGKILLed and replay their logs, then restore a leader's snapshot.
// Every answer is compared with the one the statements define.
//
// CANARY: REQ=REQ-AUDIT-CL1-REPLAY-DUPLICATES; FEATURE="StorageIntegrity"; ASPECT=ExactIndexPosting; STATUS=TESTED; TEST=tests/test_audit_replay_duplicates.zig; OWNER=storage; UPDATED=2026-12-22

const std = @import("std");
const fx = @import("audit_cluster_fixture.zig");

const Cluster = fx.Cluster;
const Check = fx.Check;
const setup = fx.setup;

const nodes = 12;

/// `nodes` :A nodes made :L by SET (`twice`: the same SET again); edges; a
/// moved value; a removed label; a deleted node; a MERGE.
fn workload(c: *Cluster, twice: bool) !void {
    for (0..nodes) |k| try c.run("CREATE (:A {{k: {d}, g: 1, t: 'common word{d}'}})", .{ k, k });
    for (0..nodes) |k| try c.run("MATCH (n:A {{k: {d}}}) SET n:L", .{k});
    if (twice) for (0..nodes) |k| try c.run("MATCH (n:A {{k: {d}}}) SET n:L", .{k});
    for (1..nodes) |k| try c.run("MATCH (a:A {{k: {d}}}), (b:A {{k: {d}}}) CREATE (a)-[:R {{w: 1}}]->(b)", .{ k, k - 1 });
    for (0..5) |k| try c.run("CREATE (:V {{k: {d}, emb: vectorf32([{d}.0, 1.0, 0.0])}})", .{ k, k });
    if (twice) for (0..5) |k| try c.run("MATCH (v:V {{k: {d}}}) SET v:V", .{k});
    try c.run("CREATE (:M:M {{k: 1}})", .{});
    try c.run("MATCH (n:L {{k: 10}}) SET n.k = 100", .{});
    try c.run("MATCH (n:A {{k: 11}}) REMOVE n:L", .{});
    try c.run("MATCH (n:L {{k: 9}}) DETACH DELETE n", .{});
    try c.run("MERGE (n:L {{k: 5}}) ON MATCH SET n.m = 1", .{});
}

const checks_common = [_]Check{
    .{ .q = "MATCH (n:L {k: 3}) RETURN count(n) AS c", .want = 1 },
    .{ .q = "MATCH (n:L {g: 1}) RETURN count(n) AS c", .want = 10 },
    .{ .q = "MATCH (n:L {g: 1}) RETURN sum(n.g) AS c", .want = 10 },
    .{ .q = "MATCH (n:A {g: 1}) RETURN count(n) AS c", .want = 11 },
    .{ .q = "MATCH (n:L) RETURN count(n) AS c", .want = 10 },
    .{ .q = "MATCH (n:L) WHERE n.k = 5 RETURN count(n) AS c", .want = 1 },
    .{ .q = "MATCH (n:L {k: 100}) RETURN count(n) AS c", .want = 1 },
    .{ .q = "MATCH (n:L {k: 10}) RETURN count(n) AS c", .want = 0 },
    .{ .q = "MATCH (n:L {k: 11}) RETURN count(n) AS c", .want = 0 },
    .{ .q = "MATCH (n:L {k: 9}) RETURN count(n) AS c", .want = 0 },
    .{ .q = "MATCH (n:L {m: 1}) RETURN count(n) AS c", .want = 1 },
    .{ .q = "MATCH (n:M {k: 1}) RETURN count(n) AS c", .want = 1 },
    .{ .q = "MATCH (a:L {k: 3})-[r:R]->(b:L) RETURN count(r) AS c", .want = 1 },
    .{ .q = "MATCH (:A)-[r:R]->(:A) RETURN count(r) AS c", .want = 9 },
    .{ .q = "MATCH (v:V {k: 2}) RETURN count(v) AS c", .want = 1 },
};
const checks_text = [_]Check{
    .{ .q = "CALL geode.fts.search('cl1_ft', 'common', 50) YIELD node RETURN count(node) AS c", .want = 10 },
    .{ .q = "CALL geode.fts.search('cl1_ft', 'word3', 50) YIELD node RETURN count(node) AS c", .want = 1 },
};
/// As many neighbours as there are vectors: a node twice in the index would
/// take another one's place.
const checks_vector = [_]Check{
    .{ .q = "MATCH (v:V) WHERE id(v) IN knn('emb', vectorf32([0.0, 1.0, 0.0]), 5, 'l2') RETURN count(v) AS c", .want = 5 },
};
const checks_all = checks_common ++ checks_text ++ checks_vector;

fn makeIndexes(c: *Cluster) !void {
    try c.run("CREATE INDEX cl1_ft FOR (n:L) ON (n.t) USING fulltext", .{});
    try c.run("CREATE INDEX cl1_v ON V (emb) USING vector WITH (metric = 'l2')", .{});
}

/// A SET through the index is applied once.
fn incrementOnce(c: *Cluster) !void {
    try c.run("MATCH (n:A {{k: 3}}) SET n.hits = 0", .{});
    try c.run("MATCH (n:L {{k: 3}}) SET n.hits = n.hits + 1", .{});
}
const check_hits = [_]Check{.{ .q = "MATCH (n:A) WHERE n.hits = 1 RETURN count(n) AS c", .want = 1 }};

test "CL-1: a standalone server holds a node once in its indexes after a repeated SET n:L, a label named twice, a rollback and SIGKILL" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var c = try setup(arena.allocator(), threaded.io(), false);
    defer c.deinit();
    try c.spawn(0);
    try c.waitUp(0);
    try makeIndexes(&c);
    try workload(&c, true);
    try c.run("CREATE (:T {{k: 1}})", .{});
    try c.run("START TRANSACTION; MATCH (n:T {{k: 1}}) SET n:T2; ROLLBACK", .{});
    try c.run("MATCH (n:T {{k: 1}}) SET n:T2", .{});
    const all = checks_all ++ [_]Check{.{ .q = "MATCH (n:T2 {k: 1}) RETURN count(n) AS c", .want = 1 }};
    c.failures += try c.wrong(0, &all, "live");
    try incrementOnce(&c);
    c.failures += try c.wrong(0, &check_hits, "live");
    try c.stopClean(0);
    try c.spawn(0);
    try c.waitUp(0);
    try c.expect(0, "after a clean restart", &(all ++ check_hits));
    c.kill(0);
    try c.spawn(0);
    try c.waitUp(0);
    try c.expect(0, "after SIGKILL", &(all ++ check_hits));
    try std.testing.expectEqual(@as(usize, 0), c.failures);
}

test "CL-1: a cluster node that replays its log, or restores a snapshot and replays the rest, answers as before" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var c = try setup(aa, threaded.io(), false);
    defer c.deinit();

    // Index DDL is refused in cluster mode: the nodes start from one store
    // that has the indexes.
    try c.spawn(0);
    try c.waitUp(0);
    try makeIndexes(&c);
    try c.stopClean(0);
    for (1..3) |i| {
        const r = try std.process.run(std.heap.smp_allocator, threaded.io(), .{ .argv = &.{ "cp", "-r", try c.dataDir(0), try c.dataDir(i) } });
        defer std.heap.smp_allocator.free(r.stdout);
        defer std.heap.smp_allocator.free(r.stderr);
        try std.testing.expect(r.term == .exited and r.term.exited == 0);
    }
    c.clustered = true;
    for (0..3) |i| try c.spawn(i);
    _ = try c.waitLeader();
    try workload(&c, false);
    for (0..3) |i| try c.expect(i, "live", &checks_all);

    // Every node replays its whole log.
    for (0..3) |i| c.kill(i);
    for (0..3) |i| c.captures[i].buf.clearRetainingCapacity();
    for (0..3) |i| try c.spawn(i);
    const l = try c.waitLeader();
    for (0..3) |i| try c.expect(i, if (i == l) "leader after a replay" else "follower after a replay", &checks_all);
    try incrementOnce(&c);
    for (0..3) |i| try c.expect(i, "SET after a replay", &check_hits);

    // Nodes that snapshot often; one is down past the leader's compaction.
    for (0..3) |i| c.kill(i);
    for (0..3) |i| c.captures[i].buf.clearRetainingCapacity();
    c.snapshot_entries = "25";
    for (0..3) |i| try c.spawn(i);
    const f = (try c.waitLeader() + 1) % 3;
    c.kill(f);
    for (0..80) |k| try c.run("CREATE (:F {{k: {d}}})", .{k});
    for (0..4) |_| try c.run("MATCH (n:A {{k: 3}}) SET n:L", .{});
    const mark = c.captures[f].buf.items.len;
    try c.spawn(f);
    const last = checks_all ++ check_hits ++ [_]Check{.{ .q = "MATCH (n:F) RETURN count(n) AS c", .want = 80 }};
    try c.expect(f, "after a snapshot restore", &last);
    c.drain();
    try std.testing.expect(std.mem.indexOf(u8, c.captures[f].buf.items[mark..], "durable store restored from the leader's snapshot") != null);
    for (0..3) |i| c.kill(i);
    for (0..3) |i| c.captures[i].buf.clearRetainingCapacity();
    for (0..3) |i| try c.spawn(i);
    _ = try c.waitLeader();
    for (0..3) |i| try c.expect(i, "snapshots, then a replay", &last);
    try std.testing.expectEqual(@as(usize, 0), c.failures);
}
