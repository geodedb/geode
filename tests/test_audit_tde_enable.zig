// Audit 2026-12-22, round 4, I4: encrypting a store that exists, as
// docs/TDE_FILE_LEVEL_ENCRYPTION.md says ("Upgrading Existing Installations",
// "Enabling TDE on an existing cluster"): the server refuses the old store
// under a key, so the data is written again through queries into a new one,
// and a cluster is formed from copies of that.
//
// CANARY: REQ=REQ-AUDIT-I4-ENABLE-TDE; FEATURE="TDEFileLevelEncryption"; ASPECT=ExistingStore; STATUS=TESTED; TEST=tests/test_audit_tde_enable.zig; OWNER=security; UPDATED=2026-12-23

const std = @import("std");
const fx = @import("audit_cluster_fixture.zig");
const Cluster = fx.Cluster;

fn ask(c: *Cluster, i: usize, comptime fmt: []const u8, args: anytype) ![]const u8 {
    const q = try std.fmt.allocPrint(c.aa, fmt, args);
    c.drain();
    const out = try c.query(i, q);
    defer c.gpa.free(out);
    if (out.len == 0 or std.mem.indexOf(u8, out, "rror") != null) {
        std.debug.print("node {d}: {s}: {s}\n", .{ i + 1, q, out[0..@min(out.len, 400)] });
        return error.StatementFailed;
    }
    return c.aa.dupe(u8, out);
}

fn rows(c: *Cluster, out: []const u8) ![]const std.json.Value {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, c.aa, std.mem.trim(u8, out, " \r\n"), .{});
    return parsed.object.get("rows").?.array.items;
}

const people = 25;

test "I4: a plaintext store is refused under a key, and its data goes into an encrypted cluster as documented" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var c = try fx.setup(arena.allocator(), threaded.io(), false);
    defer c.deinit();

    // The store there is.
    try c.spawn(0);
    try c.waitUp(0);
    _ = try ask(&c, 0, "CREATE INDEX people_ft FOR (n:Person) ON (n.bio) USING fulltext", .{});
    for (0..people) |k| _ = try ask(&c, 0, "CREATE (:Person {{k: {d}, bio: 'plainword bio{d}'}})", .{ k, k });
    for (1..people) |k| _ = try ask(&c, 0, "MATCH (a:Person {{k: 0}}), (b:Person {{k: {d}}}) CREATE (a)-[:KNOWS {{since: {d}}}]->(b)", .{ k, 1990 + k });
    try c.stopClean(0);

    // Setting the key is not a way: the server does not start.
    const key = "5d1f" ** 16;
    c.tde_key = key;
    c.captures[0].buf.clearRetainingCapacity();
    try c.spawn(0);
    const deadline = fx.nowMillis() + 45_000;
    while (c.children[0].?.id) |pid| : (fx.sleepMs(200)) {
        c.drain();
        if (fx.tryReap(pid, std.os.linux.W.NOHANG)) c.children[0].?.id = null;
        if (fx.nowMillis() > deadline) return error.StartedOnAPlaintextStore;
    }
    c.drain();
    try std.testing.expect(std.mem.indexOf(u8, c.captures[0].buf.items, "EncryptionKeyMismatch") != null);
    c.kill(0);

    // The old store, untouched, and a new one under the key, side by side.
    c.tde_key = null;
    try c.spawn(0);
    try c.waitUp(0);
    c.tde_key = key;
    try c.spawn(1);
    try c.waitUp(1);
    _ = try ask(&c, 1, "CREATE INDEX people_ft FOR (n:Person) ON (n.bio) USING fulltext", .{});
    for (try rows(&c, try ask(&c, 0, "MATCH (n:Person) RETURN n.k AS k, n.bio AS bio ORDER BY k", .{}))) |r| {
        _ = try ask(&c, 1, "CREATE (:Person {{k: {d}, bio: '{s}'}})", .{ r.object.get("k").?.integer, r.object.get("bio").?.string });
    }
    for (try rows(&c, try ask(&c, 0, "MATCH (a:Person)-[r:KNOWS]->(b:Person) RETURN a.k AS a, b.k AS b, r.since AS since", .{}))) |r| {
        _ = try ask(&c, 1, "MATCH (a:Person {{k: {d}}}), (b:Person {{k: {d}}}) CREATE (a)-[:KNOWS {{since: {d}}}]->(b)", .{ r.object.get("a").?.integer, r.object.get("b").?.integer, r.object.get("since").?.integer });
    }
    const checks = [_]fx.Check{
        .{ .q = "MATCH (n:Person) RETURN count(n) AS c", .want = people },
        .{ .q = "MATCH (:Person {k: 0})-[r:KNOWS]->(:Person) RETURN count(r) AS c", .want = people - 1 },
        .{ .q = "MATCH (:Person {k: 0})-[r:KNOWS]->(:Person {k: 7}) RETURN r.since AS c", .want = 1997 },
        .{ .q = "CALL geode.fts.search('people_ft', 'plainword', 100) YIELD node RETURN count(node) AS c", .want = people },
    };
    for (0..2) |i| try c.expect(i, "side by side", &checks);
    try c.stopClean(0);
    try c.stopClean(1);
    // The data is not in clear in the new one, but for the words in a
    // full-text index (docs/TDE_FILE_LEVEL_ENCRYPTION.md).
    const found = try std.process.run(c.aa, c.io, .{ .argv = &.{ "grep", "-rl", "--exclude-dir=fts", "plainword", try c.dataDir(1) } });
    try std.testing.expectEqualStrings("", found.stdout);

    // The cluster, from copies of it.
    for ([_]usize{ 0, 2 }) |i| {
        try fx.sh(&c, &.{ "rm", "-rf", try c.dataDir(i) });
        try fx.sh(&c, &.{ "cp", "-r", try c.dataDir(1), try c.dataDir(i) });
    }
    c.clustered = true;
    for (0..3) |i| {
        c.captures[i].buf.clearRetainingCapacity();
        try c.spawn(i);
    }
    for (0..3) |i| try c.waitUp(i);
    for (0..3) |i| try c.expect(i, "the encrypted cluster", &checks);
    try fx.lead(&c, "CREATE (:Person {{k: 1000, bio: 'afterwards'}})", .{});
    for (0..3) |i| try c.expect(i, "a write to it", &.{.{ .q = "MATCH (n:Person) RETURN count(n) AS c", .want = people + 1 }});
    try std.testing.expectEqual(@as(usize, 0), c.failures);
}
