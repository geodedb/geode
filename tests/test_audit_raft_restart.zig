// Audit 2026-12-22, round 5, M3: a node of a real three-node cluster that was
// stopped with SIGKILL takes part again as soon as it is back. Nobody closes
// the QUIC connections of a killed process, so its peers held on to them, and
// it to those of a peer killed at the same time, until they timed out: a new
// row was read 60 to 70 s after the restart.
//
// CANARY: REQ=REQ-AUDIT-R2-PEER-RESTARTED; FEATURE="DistributedCluster"; ASPECT=KilledNodeIsBackSoon; STATUS=TESTED; TEST=tests/test_audit_raft_restart.zig; OWNER=distributed; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const fx = @import("audit_cluster_fixture.zig");
const Cluster = fx.Cluster;

/// From when the last node started answers queries until every node reads
/// every row. The transport gives a connection up by itself only after
/// `Transport.peer_stall_budget_ms` (15 s) without an answer, twice in a row,
/// so within that time the new process itself must have been noticed. It takes
/// about 3 s.
const limit_ms: i64 = 15_000;

fn allRead(c: *Cluster, total: usize) !bool {
    for (0..3) |i| {
        const n = c.wrong(i, &.{.{ .q = "MATCH (n:D) RETURN count(DISTINCT n.k) AS c", .want = @intCast(total) }}, null) catch return false;
        if (n != 0) return false;
    }
    return true;
}

fn backInTime(c: *Cluster, total: usize, what: []const u8) !void {
    const from = fx.nowMillis();
    while (!try allRead(c, total)) : (fx.sleepMs(200)) {
        if (fx.nowMillis() - from < limit_ms) continue;
        std.debug.print("{s}: not every node reads all {d} rows after {d} ms\n", .{ what, total, fx.nowMillis() - from });
        return error.NotBackInTime;
    }
    std.debug.print("{s}: {d} ms\n", .{ what, fx.nowMillis() - from });
}

test "round 5, M3: a node stopped with SIGKILL reads new rows soon after its restart, also when the leader was killed too" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var c = try fx.setup(arena.allocator(), threaded.io(), true);
    defer c.deinit();
    // An emptied node needs a snapshot.
    c.snapshot_entries = "20";
    for (0..3) |i| try c.spawn(i);
    for (0..3) |i| try c.waitUp(i);
    var total: usize = 0;
    while (total < 25) : (total += 1) try fx.lead(&c, "CREATE (:D {{k: {d}}})", .{total});

    for (0..2) |_| {
        const f = (try c.waitLeader() + 1) % 3;
        c.kill(f);
        try fx.lead(&c, "CREATE (:D {{k: {d}}})", .{total});
        total += 1;
        try c.spawn(f);
        try c.waitUp(f);
        try backInTime(&c, total, "a follower killed");
    }
    // Emptied and killed twice, the second time while the leader sends it the
    // snapshot; in the later rounds the leader goes too, just after the
    // follower connected to it.
    for ([_][3]u64{ .{ 1_000, 0, 0 }, .{ 1_600, 0, 0 }, .{ 2_200, 0, 0 }, .{ 1_500, 1_000, 500 }, .{ 1_500, 1_700, 1_500 }, .{ 1_500, 2_400, 0 }, .{ 1_500, 3_200, 1_000 } }) |ms| {
        const l = try c.waitLeader();
        const f = (l + 1) % 3;
        for (0..2) |n| {
            c.kill(f);
            try fx.sh(&c, &.{ "rm", "-rf", try c.dataDir(f) });
            c.captures[f].buf.clearRetainingCapacity();
            try c.spawn(f);
            if (n == 0) fx.sleepMs(ms[0]);
        }
        if (ms[1] > 0) {
            fx.sleepMs(ms[1]);
            c.kill(l);
            fx.sleepMs(ms[2]);
            c.captures[l].buf.clearRetainingCapacity();
            try c.spawn(l);
            try c.waitUp(l);
        }
        try c.waitUp(f);
        try backInTime(&c, total, if (ms[1] > 0) "a follower emptied and killed twice, then its leader" else "a follower emptied and killed twice");
        try fx.lead(&c, "CREATE (:D {{k: {d}}})", .{total});
        total += 1;
    }
}
