// CANARY: REQ=REQ-SONNY-3368-BOUNDED-JOIN; FEATURE="MultiChainRelationshipMatch"; ASPECT=RepeatedStart; STATUS=TESTED; TEST=tests/test_sonny3368_repeated_start.zig; OWNER=engine; UPDATED=2026-12-30
const std = @import("std");
const geode = @import("geode");
const harness = @import("sonny738_write_harness.zig");
const testing = std.testing;

fn check(s: *harness.Session, q: []const u8, rows: usize, scans: u64) !void {
    geode.graph_store.resetGetNodesByLabelsCount();
    var result = try s.run(q);
    defer result.deinit(s.arena.allocator());
    try testing.expectEqual(rows, result.rows.len);
    try testing.expectEqual(scans, geode.graph_store.getNodesByLabelsCallCount());
}

test "SONNY-3368 repeated independent starts reuse one label scan, with fresh property tests" {
    for (harness.all_modes) |mode| {
        var s = try harness.Session.init(mode);
        defer s.deinit();
        try s.seed();
        geode.graph_store.resetTestOutgoingReads();
        const before = geode.graph_store.testScanBoxes();
        try check(&s, "MATCH (a:G)-[:R]->(b), (c:G), (d:G), (e:G {i: -1}) RETURN a.i", 0, 1);
        try testing.expectEqual(@as(u64, 0), geode.graph_store.testOutgoingReads());
        try testing.expectEqual(before, geode.graph_store.testScanBoxes());
        try check(&s, "MATCH (a:G)-[:R]->(b), (c:G), (d:G {i: 4}) RETURN a.i, c.i", 100, 1);
        try testing.expect(geode.graph_store.testOutgoingReads() > 0);
        geode.graph_store.resetTestOutgoingReads();
        try check(&s, "MATCH (a:G)-[:R]->(b), (e:G {i: 888}) RETURN count(*) AS n", 1, 1);
        try testing.expectEqual(@as(u64, 0), geode.graph_store.testOutgoingReads());
        try check(&s, "MATCH (a:G)-[:R]->(b), (e:G {i: 2+2}) RETURN a.i", 10, 1);
        try check(&s, "MATCH (a:G)-[:R]->(b), (e:G {i: 1}), (f:G {i: 2}) RETURN a.i", 10, 1);
        // The first filtered start is never the source of an unfiltered one.
        try check(&s, "MATCH (a:G {i: 2})-[:R]->(b), (c:G), (d:G {i: 5}) RETURN c.i", 10, 2);
        try check(&s, "MATCH (a:G)-[:R]->(b), (c:Q), (d:G {i: 3}) RETURN a.i, c.i", 40, 2);
        const own: ?[]const u8 = if (mode == .tenant_scoped) harness.tenant_a else null;
        // Include isolated nodes, and consider a node with two neighbors only
        // once as an independent start. The matched side has 11 paths.
        try s.execAs(own, null, "CREATE (:G {i: 10, g: 'a', t: 1})");
        try s.execAs(own, null, "MATCH (a:G {i: 2}), (b:X {j: 5}) CREATE (a)-[:R {w: 'second'}]->(b)");
        try check(&s, "MATCH (a:G)-[:R]->(b), (c:G {i: 10}) RETURN c.i", 11, 1);
        try check(&s, "MATCH (a:G)-[:R]->(b), (c:G {i: 2}) RETURN c.i", 11, 1);
        try check(&s, "MATCH (a:G)-[:R]->(b), (c:G) RETURN a.i, c.i", 121, 1);
        try check(&s, "MATCH (a:G), (c:G)-[:R]->(b) RETURN a.i, c.i", 121, 1);
        if (mode == .tenant_scoped) {
            s.ctx.tenant_id = harness.tenant_b;
            try check(&s, "MATCH (a:G)-[:R]->(b), (c:G), (d:G {i: 2}) RETURN c.i", 0, 1);
            try check(&s, "MATCH (a:G)-[:R]->(b), (c:G), (d:G {i: 100}) RETURN c.i", 9, 1);
        }
    }
}
