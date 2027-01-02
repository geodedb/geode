// Audit 2026-12-22, second review, IMPORTANT 2: a statement holding a property
// no node can store was acknowledged on a cluster leader and applied without
// the rest of its properties, on every node: only the standalone paths checked
// a statement before its first write. The reserved keys (`__geode_tenant_id`
// decides which tenant a node belongs to) reached the store through the bulk
// paths of a standalone server too.
//
// Real `geode serve` processes: one standalone, and a cluster of three.
//
// CANARY: REQ=REQ-AUDIT-R2-LEADER-PRECHECK; FEATURE="DistributedCluster"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_write_prechecks.zig; OWNER=distributed; UPDATED=2026-12-22

const std = @import("std");
const fx = @import("audit_cluster_fixture.zig");

const Cluster = fx.Cluster;

/// Longer than a property page holds, shorter than the 65,535 a key may have.
const long_key = "k" ** 20_000;

/// Every write shape a leader replicates, with `<key>` where the bad key goes.
const shapes = [_][]const u8{
    "CREATE (:K1 {a: 1, <key>: 2, b: 3})",
    "INSERT (:K1 {a: 1, <key>: 2, b: 3})",
    "CREATE (:K1 {a: 1})-[:E {a: 1, <key>: 2, b: 3}]->(:K1 {a: 2})",
    "CREATE (:K1 {a: 1}), (:K1 {a: 2, <key>: 2})",
    "MATCH (n:K2) SET n.a = 5, n.<key> = 2, n.b = 3",
    "MERGE (n:K1 {a: 1}) ON CREATE SET n.b = 3, n.<key> = 2",
    "MERGE (n:K1 {a: 1, <key>: 2})",
    "MERGE (n:K2 {a: 1}) ON MATCH SET n.b = 3, n.<key> = 2",
    "MATCH (x:K2 {a: 1}), (y:K3 {a: 1}) CREATE (x)-[:E {a: 1, <key>: 2}]->(y)",
};

const untouched = [_]fx.Check{
    .{ .q = "MATCH (n:K1) RETURN count(n) AS c", .want = 0 },
    .{ .q = "MATCH (n:K2) RETURN sum(n.a) AS c", .want = 1 },
    .{ .q = "MATCH (n:K2) WHERE n.b IS NOT NULL RETURN count(n) AS c", .want = 0 },
    .{ .q = "MATCH ()-[r:E]->() RETURN count(r) AS c", .want = 0 },
    .{ .q = "MATCH (v:V) RETURN count(v) AS c", .want = 1 },
};

fn refusals(c: *Cluster) !void {
    try c.run("CREATE (:K2 {{a: 1}})", .{});
    try c.run("CREATE (:K3 {{a: 1}})", .{});
    try c.run("CREATE (:V {{emb: vectorf32([1.0, 2.0, 3.0])}})", .{});
    const at = if (c.clustered) try c.waitLeader() else 0;
    var bad: usize = 0;
    for ([_][2][]const u8{
        .{ long_key, "PropertyKeyTooLong" },
        .{ "__geode_tenant_id", "ReservedPropertyKey" },
        .{ "__geode_internal_node_id", "ReservedPropertyKey" },
    }) |case| for (shapes) |shape| {
        const q = try std.mem.replaceOwned(u8, c.aa, shape, "<key>", case[0]);
        if (!try c.refuses(at, q, case[1])) bad += 1;
    };
    // A replicated write does not record a label's vector dimension yet
    // (src/distributed/README.md, "Vector indexes"), so a leader has none to
    // hold a vector to.
    if (!c.clustered and !try c.refuses(at, "CREATE (:V {emb: vectorf32([1.0, 2.0])})", "established dimension")) bad += 1;
    for (0..if (c.clustered) 3 else 1) |i| try c.expect(i, "after the refusals", &untouched);
    try std.testing.expectEqual(@as(usize, 0), bad + c.failures);
    // The server still takes writes.
    try c.run("CREATE (:K4 {{a: 1}})", .{});
}

test "R2: a standalone server refuses a statement with a key no node can store or a reserved key, whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var c = try fx.setup(arena.allocator(), threaded.io(), false);
    defer c.deinit();
    try c.spawn(0);
    try c.waitUp(0);
    try refusals(&c);
}

test "R2: a cluster leader refuses the same statements before it proposes anything" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var c = try fx.setup(arena.allocator(), threaded.io(), true);
    defer c.deinit();
    for (0..3) |i| try c.spawn(i);
    _ = try c.waitLeader();
    for (0..3) |i| try c.waitUp(i);
    try refusals(&c);
}
