// Audit 2026-12-22, round 4, C1 and I2: a node that lost its data directory,
// or got another's, takes no confirmed write away from the cluster, and joins
// again without a manual step. Real `geode serve` processes
// (audit_cluster_fixture.zig). The rules alone: test_audit_raft_membership_sim.zig.
//
// CANARY: REQ=REQ-AUDIT-C1-CLUSTER-ID; FEATURE="DistributedCluster"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_raft_cluster_id.zig; OWNER=distributed; UPDATED=2026-12-23

const std = @import("std");
const fx = @import("audit_cluster_fixture.zig");
const Cluster = fx.Cluster;

const Env = struct {
    arena: std.heap.ArenaAllocator,
    threaded: std.Io.Threaded,
    c: Cluster,

    fn init(self: *Env, clustered: bool) !void {
        self.arena = .init(std.testing.allocator);
        errdefer self.arena.deinit();
        self.threaded = .init(std.heap.smp_allocator, .{});
        errdefer self.threaded.deinit();
        self.c = try fx.setup(self.arena.allocator(), self.threaded.io(), clustered);
    }

    fn deinit(self: *Env) void {
        self.c.deinit();
        self.threaded.deinit();
        self.arena.deinit();
    }
};

fn start(c: *Cluster, nodes: []const usize) !void {
    for (nodes) |i| {
        c.captures[i].buf.clearRetainingCapacity();
        try c.spawn(i);
    }
    for (nodes) |i| try c.waitUp(i);
}

fn write(c: *Cluster, from: usize, n: usize) !void {
    for (from..from + n) |k| try fx.lead(c, "CREATE (:D {{k: {d}}})", .{k});
}

fn has(c: *Cluster, nodes: []const usize, total: usize, when: []const u8) !void {
    for (nodes) |i| try c.expect(i, when, &.{.{ .q = "MATCH (n:D) RETURN count(DISTINCT n.k) AS c", .want = @intCast(total) }});
    try std.testing.expectEqual(@as(usize, 0), c.failures);
}

fn waitStatus(c: *Cluster, i: usize, want: []const u8, there: bool, ms: i64) !void {
    const deadline = fx.nowMillis() + ms;
    while (try fx.statusText(c, i, want) != there) : (fx.sleepMs(300)) {
        if (fx.nowMillis() < deadline) continue;
        c.drain();
        const buf = c.captures[i].buf.items;
        std.debug.print("node {d}: {s} {s}\n{s}\n", .{ i + 1, if (there) "never says" else "still says", want, buf[buf.len -| 3000..] });
        return error.WrongStatus;
    }
}

fn wipe(c: *Cluster, i: usize) !void {
    try fx.sh(c, &.{ "rm", "-rf", try c.dataDir(i) });
}

/// None of `nodes`, the only ones that run, leads for `ms`. (A node may still
/// name one that was stopped.)
fn noLeader(c: *Cluster, nodes: []const usize, ms: i64) !void {
    const until = fx.nowMillis() + ms;
    while (fx.nowMillis() < until) : (fx.sleepMs(300)) {
        for (nodes) |i| {
            const leader = try fx.statusInt(c, i, i, "leader_id") orelse continue;
            for (nodes) |j| if (leader == @as(i64, @intCast(j + 1))) {
                std.debug.print("node {d} says that node {d} leads\n", .{ i + 1, leader });
                return error.LeaderWithoutTheData;
            };
        }
    }
}

test "C1: an emptied node elects no node that lacks confirmed writes, and joins again by itself" {
    var env: Env = undefined;
    try env.init(true);
    defer env.deinit();
    const c = &env.c;
    c.snapshot_entries = "20";
    try start(c, &.{ 0, 1, 2 });
    try write(c, 0, 5);
    try has(c, &.{ 0, 1, 2 }, 5, "after forming");
    const a = try c.waitLeader();
    const b = (a + 1) % 3;
    const old = (a + 2) % 3;
    try c.stopClean(old);
    try write(c, 5, 5); // confirmed by a and b alone
    try c.stopClean(b);
    try c.stopClean(a);
    try wipe(c, b);
    try start(c, &.{ b, old });
    try noLeader(c, &.{ b, old }, 15_000);
    try waitStatus(c, b, "RaftNodeWithoutLog", true, 5_000);

    try start(c, &.{a});
    try has(c, &.{ 0, 1, 2 }, 10, "after the node with the writes is back");
    try waitStatus(c, b, "Raft", false, 30_000);
    // The id and the admission are no commands, and nothing is wrong with them.
    c.drain();
    for (&c.captures) |*log| try std.testing.expect(std.mem.indexOf(u8, log.buf.items, "does not decode here") == null);

    // It counts again: without `old`, the other two take writes. Its
    // admission outlives the entry that carried it.
    c.kill(old);
    try write(c, 10, 60);
    try c.stopClean(b);
    try c.stopClean(a);
    try start(c, &.{ a, b });
    try write(c, 70, 3);
    try start(c, &.{old});
    try has(c, &.{ 0, 1, 2 }, 73, "at the end");
    for (0..3) |i| try waitStatus(c, i, "Raft", false, 10_000);
}

test "C1: a node with another cluster's directory gives and takes nothing, and says which two clusters" {
    var env: Env = undefined;
    try env.init(true);
    defer env.deinit();
    const c = &env.c;
    try start(c, &.{ 0, 1, 2 });
    try write(c, 0, 3);
    try has(c, &.{ 0, 1, 2 }, 3, "first cluster");
    for (0..3) |i| try c.stopClean(i);
    const foreign = try std.fmt.allocPrint(c.aa, "{s}/foreign", .{c.certs.dir});
    try fx.sh(c, &.{ "mv", try c.dataDir(2), foreign });
    try wipe(c, 0);
    try wipe(c, 1);
    try start(c, &.{ 0, 1, 2 });
    try write(c, 100, 5);
    try has(c, &.{ 0, 1, 2 }, 5, "second cluster");
    try c.stopClean(2);
    try wipe(c, 2);
    try fx.sh(c, &.{ "mv", foreign, try c.dataDir(2) });
    try start(c, &.{2});
    try waitStatus(c, 2, "RaftOtherCluster", true, 20_000);
    c.drain();
    try std.testing.expect(std.mem.indexOf(u8, c.captures[2].buf.items, "peer_cluster_id") != null);
    try write(c, 200, 2);
    try has(c, &.{ 0, 1 }, 7, "beside a foreign node");
    try has(c, &.{2}, 3, "the foreign node");
    // Its vote counts for nobody.
    const l = try c.waitLeader();
    try c.stopClean(l);
    try noLeader(c, &.{ 1 - l, 2 }, 12_000);
}

test "C1: what was defined before the cluster was formed belongs to the store its log began on" {
    var env: Env = undefined;
    try env.init(false);
    defer env.deinit();
    const c = &env.c;
    try start(c, &.{0});
    try c.run("CREATE INDEX ci_ft FOR (n:D) ON (n.t) USING fulltext", .{});
    try c.stopClean(0);
    for (1..3) |i| try fx.sh(c, &.{ "cp", "-r", try c.dataDir(0), try c.dataDir(i) });
    c.clustered = true;
    try start(c, &.{ 0, 1, 2 });
    try fx.lead(c, "CREATE (:D {{k: 0, t: 'before'}})", .{});
    const f = (try c.waitLeader() + 1) % 3;
    try has(c, &.{ 0, 1, 2 }, 1, "from one store");
    c.kill(f);
    try wipe(c, f);
    try start(c, &.{f});
    try waitStatus(c, f, "RaftStoreNotThisLog", true, 20_000);
    try std.testing.expectEqual(@as(?i64, 0), try fx.statusInt(c, f, f, "applied_index"));
}

test "C1: forming takes no noticeable time, and a third node that starts late joins without a manual step" {
    var env: Env = undefined;
    try env.init(true);
    defer env.deinit();
    const c = &env.c;
    try start(c, &.{ 0, 1 });
    _ = try c.waitLeader();
    const led = fx.nowMillis();
    try write(c, 0, 1);
    const took = fx.nowMillis() - led;
    std.debug.print("first write {d} ms after the first leader was seen\n", .{took});
    try std.testing.expect(took < 4_000);
    try write(c, 1, 9);
    try start(c, &.{2});
    try has(c, &.{ 0, 1, 2 }, 10, "after the late start");
    try waitStatus(c, 2, "Raft", false, 20_000);
    c.kill(try c.waitLeader());
    c.drain();
    try write(c, 10, 2);
    try has(c, &.{2}, 12, "the late node in the majority");
}

test "I2: a node put back to an older copy of its directory is found out, admitted again and caught up" {
    var env: Env = undefined;
    try env.init(true);
    defer env.deinit();
    const c = &env.c;
    try start(c, &.{ 0, 1, 2 });
    try write(c, 0, 3);
    const f = (try c.waitLeader() + 1) % 3;
    try has(c, &.{f}, 3, "before the copy");
    try c.stopClean(f);
    const copy = try std.fmt.allocPrint(c.aa, "{s}/older", .{c.certs.dir});
    try fx.sh(c, &.{ "cp", "-r", try c.dataDir(f), copy });
    try start(c, &.{f});
    try write(c, 3, 10);
    try has(c, &.{f}, 13, "before the loss");
    c.kill(f);
    try wipe(c, f);
    try fx.sh(c, &.{ "mv", copy, try c.dataDir(f) });
    try start(c, &.{f});
    try write(c, 13, 1);
    const deadline = fx.nowMillis() + 90_000;
    const all = [_]fx.Check{.{ .q = "MATCH (n:D) RETURN count(DISTINCT n.k) AS c", .want = 14 }};
    while (try c.wrong(f, &all, null) != 0) : (fx.sleepMs(1000)) if (fx.nowMillis() > deadline) return error.NeverCaughtUp;
    try waitStatus(c, f, "Raft", false, 10_000);
    c.drain();
    try std.testing.expect(std.mem.indexOf(u8, c.captures[f].buf.items, "is admitted") != null);
}

/// Restart leaders until node `f` leads.
fn lead(c: *Cluster, f: usize) !void {
    for (0..15) |_| {
        const l = try c.waitLeader();
        if (l == f) return;
        try c.stopClean(l);
        c.captures[l].buf.clearRetainingCapacity();
        _ = try c.waitLeader();
        try start(c, &.{l});
    }
    return error.NeverLed;
}

// Needs a server built from dcc4605c0 (the last release before the id), named
// by GEODE_TEST_OLD_GEODE; skipped without it.
test "C1: an existing cluster gets its id while it is upgraded, and an old node is not harmed by the entry" {
    const old = fx.posixGetenv("GEODE_TEST_OLD_GEODE") orelse return error.SkipZigTest;
    var env: Env = undefined;
    try env.init(true);
    defer env.deinit();
    const c = &env.c;
    c.binaries = .{old} ** 3;
    try start(c, &.{ 0, 1, 2 });
    try write(c, 0, 4);
    var total: usize = 4;
    for (0..3) |i| {
        try c.stopClean(i);
        c.binaries[i] = fx.BINARY_PATH;
        try start(c, &.{i});
        try write(c, total, 3);
        total += 3;
        try has(c, &.{ 0, 1, 2 }, total, "during the upgrade");
        // Every old node also after a restart, and with either kind of leader.
        const l = try c.waitLeader();
        try c.stopClean(l);
        try start(c, &.{l});
        try write(c, total, 1);
        total += 1;
        try has(c, &.{ 0, 1, 2 }, total, "after another leader");
    }
    const deadline = fx.nowMillis() + 20_000;
    for (0..3) |i| while (true) : (fx.sleepMs(300)) {
        c.drain();
        if (std.mem.indexOf(u8, c.captures[i].buf.items, "belongs to the cluster") != null) break;
        // Restarted since: it says so by refusing a stranger only; the file does.
        const file = try std.fmt.allocPrint(c.aa, "{s}/raft_store.cluster", .{try c.dataDir(i)});
        if (std.Io.Dir.cwd().access(c.io, file, .{})) |_| break else |_| {}
        if (fx.nowMillis() > deadline) return error.NoClusterId;
    };

    // A new cluster with one old node: the entry is in its log.
    for (0..3) |i| try c.stopClean(i);
    for (0..3) |i| try wipe(c, i);
    c.snapshot_entries = "20";
    c.binaries[2] = old;
    try start(c, &.{ 0, 1 });
    try write(c, 0, 3);
    try start(c, &.{2});
    try has(c, &.{ 0, 1, 2 }, 3, "an old node with the entry");
    try c.stopClean(2);
    try start(c, &.{2});
    try write(c, 3, 2);
    try has(c, &.{ 0, 1, 2 }, 5, "an old node restarted on the entry");
    // Snapshots of old nodes cover the entry; one is restored by an old node.
    try c.stopClean(1);
    c.binaries[1] = old;
    try start(c, &.{1});
    try lead(c, 1);
    try c.stopClean(2);
    try write(c, 5, 60);
    try start(c, &.{2});
    try has(c, &.{ 0, 1, 2 }, 65, "an old node behind an old leader's compacted log");
    c.drain();
    try std.testing.expect(std.mem.indexOf(u8, c.captures[2].buf.items, "restored from the leader's snapshot") != null);
    for ([_]usize{ 2, 1 }) |i| {
        try c.stopClean(i);
        c.binaries[i] = fx.BINARY_PATH;
        try start(c, &.{i});
    }
    // Led by one that never saw the id: it takes the cluster's, no second one.
    try lead(c, 2);
    try write(c, 65, 1);
    try has(c, &.{ 0, 1, 2 }, 66, "all upgraded");
    const until = fx.nowMillis() + 20_000;
    for (0..3) |i| while (true) : (fx.sleepMs(300)) {
        const file = try std.fmt.allocPrint(c.aa, "{s}/raft_store.cluster", .{try c.dataDir(i)});
        const first = try std.fmt.allocPrint(c.aa, "{s}/raft_store.cluster", .{try c.dataDir(0)});
        const x = std.Io.Dir.cwd().readFileAlloc(c.io, first, c.aa, .limited(4096)) catch "";
        const y = std.Io.Dir.cwd().readFileAlloc(c.io, file, c.aa, .limited(4096)) catch "?";
        if (std.mem.eql(u8, x, y)) break;
        if (fx.nowMillis() > until) return error.TwoClusterIds;
    };
    for (0..3) |i| try waitStatus(c, i, "Raft", false, 10_000);
}
