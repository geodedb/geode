// What a session may not see, it may not read by another way, count, or
// change. Each of these did:
//
//   - `geode.ts.*` and `timeseries.*`: one set of series for every graph and
//     tenant, open to an unscoped session under strict tenancy;
//   - DETACH DELETE took relationships the session cannot see;
//   - EXPLAIN, PROFILE, geode.storage.stats and geode.fts.rebuild gave totals
//     that include hidden rows;
//   - a fulltext limit was spent on hidden documents;
//   - db.indexes() and SHOW INDEXES named labels of other graphs and tenants.
//
// Also: a bucket interval of 0 never ended, and a far timestamp or a large sum
// aborted the server.
//
// A real `geode serve` over QUIC.
//
// CANARY: REQ=REQ-APPSEC-SESSION-ISOLATION; FEATURE="AppSecFuzz"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_appsec_session_isolation.zig; OWNER=security; UPDATED=2026-12-22
const std = @import("std");
const builtin = @import("builtin");
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");

const testing = std.testing;
const gpa = testing.allocator;
const password = "Isolation Passphrase 2026";

const Session = @import("appsec_session.zig").Session;

test "appsec: a session reads, counts and deletes only what it may see" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var dir = try scratch.ScratchDir.create("appsec-isolation");
    defer dir.remove();
    const data_dir = try std.fs.path.join(gpa, &.{ dir.path(), "data" });
    defer gpa.free(data_dir);
    try std.Io.Dir.cwd().createDirPath(testing.io, data_dir);
    const addr = try util.formatAddr(gpa, try util.getRandomPort());
    defer gpa.free(addr);
    var server = try util.spawnServer(gpa, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir, "--lsp-port=0" }, util.TestEnv.standard());
    defer server.deinit();
    try util.waitForServerReady(gpa, addr, 120_000);

    var failures: usize = 0;
    var admin = try Session.open(addr, util.defaultUsername(), util.defaultPassword(), null, &failures);
    defer admin.close();
    for ([_][]const u8{
        "CREATE USER rw SET PASSWORD '" ++ password ++ "' ROLE readwrite",
        "CREATE USER ro SET PASSWORD '" ++ password ++ "' ROLE readonly",
        "CREATE USER alice SET PASSWORD '" ++ password ++ "' ROLE readwrite",
        "CREATE USER bob SET PASSWORD '" ++ password ++ "' ROLE readwrite",
        "CREATE GRAPH priv",
        "CREATE (:Pub {k: 'p1'})-[:OWNS]->(:Secret {k: 's1'})",
        "CREATE (:Pub {k: 'p2'})-[:OWNS]->(:Pub {k: 'p3'})",
        "CREATE (:Secret {k: 's2'}), (:Secret {k: 's3'})",
        "CALL geode.ts.insert(1, 'm', 100, 7)",
    }) |q| try admin.does(q);
    // The totals are anyone's until a policy may hide some of the rows.
    {
        var ro = try Session.open(addr, "ro", password, null, &failures);
        defer ro.close();
        try ro.does("CALL geode.storage.stats() YIELD node_count RETURN node_count");
    }
    try admin.does("CALL geode.rls.add_deny_policy('default', 'Secret', 'rw')");

    // Bounds, as a user who may only read. Each of these hung or aborted it.
    {
        var ro = try Session.open(addr, "ro", password, null, &failures);
        defer ro.close();
        const max = "9223372036854775807";
        try ro.is("CALL geode.ts.bucket_avg(1, 'm', 0, 200, 0)", "!22023");
        try ro.is("CALL geode.ts.bucket_avg(1, 'm', 0, 200, -5)", "!22023");
        try ro.is("CALL geode.ts.sample_by(1, 'm', 0, 0, 200, 'sum')", "!22023");
        try ro.is("CALL geode.ts.sample_by(1, 'm', 1, 0, " ++ max ++ ", 'sum')", "!22023");
        try ro.is("CALL geode.ts.bucket_avg(1, 'm', 0, " ++ max ++ ", " ++ max ++ ")", "0,7;");
        try ro.is("CALL geode.ts.sample_by(1, 'm', " ++ max ++ ", -" ++ max ++ ", " ++ max ++ ", 'sum')", "-" ++ max ++ ",null;0,7;");
        try ro.is("CALL geode.ts.bucket_avg(1, 'm', 0, 200, 100)", "0,null;100,7;");
        try ro.is("RETURN timeseries.value(1, 'm', 150)", "7;");

        try admin.does("CALL geode.ts.insert_many(3, 'big', [[0, " ++ max ++ "], [1, " ++ max ++ "]])");
        try ro.is("CALL geode.ts.sample_by(3, 'big', 10, 0, 10, 'sum')", "!22003");
        try admin.does("CALL geode.ts.insert_many(2, 'far', [[-" ++ max ++ ", -" ++ max ++ "], [0, " ++ max ++ "], [" ++ max ++ ", " ++ max ++ "]])");
        try ro.is("CALL geode.ts.sample_by(2, 'far', " ++ max ++ ", 0, " ++ max ++ ", 'sum')", "0," ++ max ++ ";");
        for ([_][]const u8{
            "RETURN timeseries.moving_avg(2, 'far', " ++ max ++ ", " ++ max ++ ")",
            "RETURN timeseries.moving_avg(2, 'far', 1, 1)",
            "RETURN timeseries.rate(2, 'far', 1000)",
            "RETURN timeseries.derivative(2, 'far', 2)",
            "RETURN timeseries.interpolate(2, 'far', 5, 'linear')",
            "RETURN timeseries.interpolate(2, 'far', -5, 'nearest')",
            "RETURN timeseries.time_bucket(2, 'far', 1, 0, 10)",
        }) |q| {
            var buf: [16384]u8 = undefined;
            _ = try ro.answer(q, &buf);
            try ro.is("RETURN 1", "1;");
        }
    }

    // A policy hides Secret from rw.
    {
        var rw = try Session.open(addr, "rw", password, null, &failures);
        defer rw.close();
        try rw.is("MATCH (n:Secret) RETURN count(n)", "0;");
        try rw.is("MATCH (n:Pub {k: 'p1'}) DETACH DELETE n", "!42501");
        try admin.is("MATCH (:Pub {k: 'p1'})-[r:OWNS]->(:Secret) RETURN count(r)", "1;");
        try rw.does("MATCH (n:Pub {k: 'p2'}) DETACH DELETE n");
        try admin.is("MATCH (n:Pub) RETURN count(n)", "2;");
        try rw.is("CALL geode.storage.stats()", "!42501");
        try rw.mentions("SHOW INDEXES", "Secret", false);
        // A policy names the user and the label hidden from that user.
        for ([_][]const u8{ "CALL geode.rls.list_deny_policies()", "CALL geode.rls.policy_count()", "CALL geode.auth.policy_list()", "SHOW POLICIES" }) |q| {
            try rw.is(q, "!42501");
            try admin.does(q);
        }
        try admin.mentions("SHOW INDEXES", "Secret", true);

        const plan = try rw.client.executeProfileJson(gpa, "EXPLAIN MATCH (n:Secret) RETURN n.k");
        defer gpa.free(plan);
        if (std.mem.indexOf(u8, plan, "\"est_rows\":3") != null) {
            std.debug.print("EXPLAIN tells rw how many Secret nodes there are: {s}\n", .{plan});
            failures += 1;
        }
        const profile = try rw.client.executeProfileJson(gpa, "PROFILE MATCH (n:Pub) RETURN n.k");
        defer gpa.free(profile);
        if (std.mem.indexOf(u8, profile, "\"graph_store_nodes\":0") == null) {
            std.debug.print("PROFILE tells rw how many nodes there are: {s}\n", .{profile});
            failures += 1;
        }
    }

    // A graph's series are its own.
    {
        var priv = try Session.open(addr, util.defaultUsername(), util.defaultPassword(), "priv", &failures);
        defer priv.close();
        try priv.does("CREATE (:PrivOnly)-[:PRIVREL]->(:PrivOnly)");
        try priv.is("CALL geode.ts.last(1, 'm')", "");
        try priv.does("CALL geode.ts.insert(8, 'p', 100, 5555)");
        try priv.is("CALL geode.ts.last(8, 'p')", "100,5555;");
        try priv.is("RETURN timeseries.value(8, 'p', 100)", "5555;");
        try admin.is("CALL geode.ts.last(8, 'p')", "");
        try admin.is("RETURN timeseries.value(8, 'p', 100)", "null;");
        try admin.mentions("CALL db.indexes()", "PrivOnly", false);
        try admin.mentions("CALL db.indexes()", "PRIVREL", false);
        try priv.mentions("CALL db.indexes()", "PrivOnly", true);
    }

    // Two tenants in one graph. From here strict tenancy is on.
    for ([_][]const u8{
        "CREATE INDEX docs FOR (n:Doc) ON (n.body) USING fulltext",
        "CALL geode.tenant.create('acme')",
        "CALL geode.tenant.create('globex')",
        "CALL geode.tenant.grant('alice', 'acme')",
        "CALL geode.tenant.grant('bob', 'globex')",
    }) |q| try admin.does(q);
    var alice = try Session.open(addr, "alice", password, null, &failures);
    defer alice.close();
    var bob = try Session.open(addr, "bob", password, null, &failures);
    defer bob.close();

    try alice.does("CALL geode.ts.insert(1, 'acme.revenue', 100, 4242)");
    for ([_][]const u8{ "CALL geode.ts.last(1, 'acme.revenue')", "CALL geode.ts.range(1, 'acme.revenue', 0, 1000)" }) |q| try bob.is(q, "");
    try bob.is("RETURN timeseries.value(1, 'acme.revenue', 100)", "null;");
    try bob.does("CALL geode.ts.insert(1, 'acme.revenue', 200, -1)");
    try alice.is("CALL geode.ts.range(1, 'acme.revenue', 0, 1000)", "100,4242;");
    try bob.is("CALL geode.ts.range(1, 'acme.revenue', 0, 1000)", "200,-1;");
    try alice.is("RETURN timeseries.value(1, 'acme.revenue', 300)", "4242;");
    try admin.is("CALL geode.ts.last(1, 'm')", "!42501");
    try admin.is("RETURN timeseries.value(1, 'm', 100)", "!42501");

    try alice.does("CREATE (:Doc {t: 'a', body: 'secret secret secret'})-[:ACMEREL]->(:Doc {t: 'a', body: 'secret secret'})");
    try bob.does("CREATE (:Doc {t: 'b', body: 'a secret among many other words'})");
    var buf: [256]u8 = undefined;
    const all = try gpa.dupe(u8, try bob.answer("CALL geode.fts.search('docs', 'secret') YIELD node RETURN node", &buf));
    defer gpa.free(all);
    try testing.expectEqual(1, std.mem.count(u8, all, ";"));
    try bob.is("CALL geode.fts.search('docs', 'secret', 1) YIELD node RETURN node", all);
    try bob.is("CALL geode.fts.search('docs', 'secret', 0) YIELD node RETURN node", all); // 0: no limit
    // Nor does a score tell of documents it may not see.
    for ([_][]const u8{
        "CALL geode.fts.search('docs', 'secret words')",
        "CALL geode.fts.phrase('docs', 'secret')",
        "CALL geode.fts.proximity('docs', 'secret words', 9)",
    }) |q| {
        var score_buf: [256]u8 = undefined;
        const before = try gpa.dupe(u8, try bob.answer(q, &score_buf));
        defer gpa.free(before);
        try testing.expectEqual(1, std.mem.count(u8, before, ";"));
        try alice.does("CREATE (:Doc {t: 'a', body: 'secret words of acme'}), (:Doc {t: 'a', body: 'secret plans'})");
        try bob.is(q, before);
    }
    try bob.is("CALL geode.fts.rebuild('docs') YIELD nodes_indexed RETURN nodes_indexed", "null;");
    try bob.is("CALL geode.storage.stats()", "!42501");
    try bob.mentions("CALL db.indexes()", "ACMEREL", false);
    try alice.mentions("CALL db.indexes()", "ACMEREL", true);

    // A tenant that takes a dropped one's name does not get its series.
    for ([_][]const u8{
        "CALL geode.tenant.drop('globex', true)",
        "CALL geode.tenant.create('globex')",
        "CALL geode.tenant.grant('bob', 'globex')",
    }) |q| try admin.does(q);
    {
        var heir = try Session.open(addr, "bob", password, null, &failures);
        defer heir.close();
        try heir.is("CALL geode.ts.range(1, 'acme.revenue', 0, 1000)", "");
        try heir.does("CALL geode.ts.insert(1, 'acme.revenue', 300, 9)");
        try heir.is("CALL geode.ts.range(1, 'acme.revenue', 0, 1000)", "300,9;");
    }
    try alice.is("CALL geode.ts.range(1, 'acme.revenue', 0, 1000)", "100,4242;");

    try testing.expectEqual(0, failures);
}
