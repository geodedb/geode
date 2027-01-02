//! Audit 2026-12-22, access control, the fourth security review (I-1), against
//! real `geode serve` processes on QUIC and gRPC: work that is running when its
//! user loses access changes nothing more.
//!
//!   A program asked once, after it had the graph's lock: statements that began
//!   after DROP USER was acknowledged were stored, and so was a single write
//!   that ended seconds after it.
//!   A field's encryption and a tenant's drop asked once for all their rows.
//!   The fifth review: half of a /*+BATCH*/ was stored, and what a transaction
//!   does not undo (time-series points) stayed, while the answer said that no
//!   change was kept; the edge backfill did not say which graphs were done; an
//!   index and a constraint were made after the last look.
//!   The sixth: a batch asked once for all its shards, so the ones that waited
//!   stored their part seconds after DROP USER.
//!   The seventh: a part that had asked went on, and was made durable, after
//!   DROP USER had answered.
//!
//! CANARY: REQ=REQ-AUDIT-2026-12-22-ACCESS-PROGRAM; FEATURE="AccessControl"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_access_program.zig; OWNER=security; UPDATED=2026-12-23
const std = @import("std");
const builtin = @import("builtin");
const kit = @import("audit_access_harness.zig");

const util = kit.util;
const a = kit.a;
const pw = kit.pw;
const Tally = kit.Tally;
const Server = kit.Server;
const Conn = kit.Conn;
const must = kit.must;
const run = kit.run;

const slow_write = "MATCH (x:S), (y:S) WHERE x.k + y.k = 0 CREATE (m:Held {k: 1}) RETURN m.k";
const slow_read = "MATCH (x:S), (y:S) WHERE x.k + y.k = 0 RETURN count(x)";

const Case = struct {
    query: []const u8,
    revoke: bool = false,
    want: []const u8,
    /// How many Made, Held and Late nodes are there afterwards.
    kept: []const u8,
};

const cases = [_]Case{
    .{ .query = slow_write, .want = "28000", .kept = "0 0 0" },
    .{ .query = slow_write, .revoke = true, .want = "42501", .kept = "0 0 0" },
    .{ .query = slow_write ++ "; CREATE (n:Late {k: 1}) RETURN n.k; CREATE (n:Late {k: 2}) RETURN n.k", .want = "28000", .kept = "0 0 0" },
    .{ .query = slow_read ++ "; CREATE (n:Late {k: 1}) RETURN n.k", .want = "28000", .kept = "0 0 0" },
    .{ .query = "CREATE (:Made {k: 1}); " ++ slow_write ++ "; CREATE (:Late {k: 1})", .want = "28000, stored", .kept = "1 0 0" },
    .{ .query = "CREATE (:Made {k: 1}); " ++ slow_write ++ "; CREATE (:Late {k: 1})", .revoke = true, .want = "42501, stored", .kept = "1 0 0" },
    .{ .query = "START TRANSACTION; CREATE (:Made {k: 1}); " ++ slow_write ++ "; CREATE (:Late {k: 1}); COMMIT", .want = "28000", .kept = "0 0 0" },
    .{ .query = "START TRANSACTION { CREATE (:Made {k: 1}); " ++ slow_write ++ "; CREATE (:Late {k: 1}) }", .want = "28000", .kept = "0 0 0" },
    .{ .query = "START TRANSACTION { CREATE (:Made {k: 1}); " ++ slow_write ++ " }", .want = "28000", .kept = "0 0 0" },
    .{ .query = "START TRANSACTION { CREATE (:Made {k: 1}); CALL geode.ts.insert(7, 'load', 100, 1); " ++ slow_write ++ " }", .want = "28000, not undone", .kept = "0 0 0" },
    .{ .query = "START TRANSACTION; CALL geode.ts.insert(7, 'load', 100, 1); " ++ slow_write ++ "; COMMIT", .want = "28000, not undone", .kept = "0 0 0" },
};

test "I-1: a program changes nothing after its user lost access" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{ .args = &.{ "--persist-interval", "3600000" } });
    defer srv.deinit();
    errdefer |err| if (err == error.ServerExited) srv.printLog();
    var t = Tally{};
    var admin = try kit.adminQuic(&srv);
    defer admin.deinit();
    try must(&admin, "CREATE GRAPH big");
    var owner = (try kit.quicOn(&srv, util.defaultUsername(), util.defaultPassword(), "big", null)).?;
    defer owner.deinit();

    // As many nodes as make the write run for seconds on this host.
    var nodes: usize = 0;
    var took: i64 = 0;
    while (took < 3_000) {
        const more = if (nodes == 0) 200 else nodes / 2;
        const q = try std.fmt.allocPrint(a, "FOR x IN range({d}, {d}) CREATE (:S {{k: x}})", .{ nodes, nodes + more - 1 });
        defer a.free(q);
        try must(&owner, q);
        nodes += more;
        if (nodes > 30_000) return error.QueryTooFast;
        const from = kit.nowMs();
        try must(&owner, slow_read);
        took = kit.nowMs() - from;
    }

    for (cases) |case| {
        inline for (.{ "QUIC", "gRPC" }) |transport| {
            const quic = comptime std.mem.eql(u8, transport, "QUIC");
            if (quic or util.grpc_plaintext_served) {
                try must(&admin, "DROP USER IF EXISTS eve");
                try must(&admin, if (case.revoke) "CREATE USER eve SET PASSWORD '" ++ pw ++ "' ROLE readonly" else "CREATE USER eve SET PASSWORD '" ++ pw ++ "' ROLE readwrite");
                try must(&admin, "GRANT READ ON GRAPH big TO eve");
                try must(&admin, "GRANT WRITE ON GRAPH big TO eve");
                var c = if (quic) (try kit.quicOn(&srv, "eve", pw, "big", null)).? else (try kit.grpcOn(&srv, "eve", pw, "big")).?;
                defer c.deinit();
                const conn: Conn = if (quic) .{ .quic = &c } else .{ .grpc = &c };
                const what = try std.fmt.allocPrint(a, "{s}, {s}: {s}", .{ transport, if (case.revoke) "REVOKE WRITE" else "DROP USER", case.query });
                defer a.free(what);

                const sid = try conn.execute(case.query);
                kit.sleepMs(700);
                try must(&admin, if (case.revoke) "REVOKE WRITE ON GRAPH big FROM eve" else "DROP USER eve");
                const changed = kit.nowMs();
                const got = try conn.outcome(sid);
                if (kit.nowMs() - changed < 300) {
                    a.free(got);
                    t.expect(what, "too early", case.want);
                } else t.owned(what, got, case.want);

                var kept: [3][]u8 = undefined;
                inline for (.{ "Made", "Held", "Late" }, 0..) |label, i| {
                    kept[i] = try run(&owner, "MATCH (n:" ++ label ++ ") RETURN count(n)");
                    try must(&owner, "MATCH (n:" ++ label ++ ") DELETE n");
                }
                defer for (kept) |k| a.free(k);
                t.owned("what it kept", try std.mem.join(a, " ", &kept), case.kept);
            }
        }
    }

    // Nobody loses anything: the same work is stored.
    try must(&admin, "CREATE USER fay SET PASSWORD '" ++ pw ++ "' ROLE readwrite");
    {
        var fay = (try kit.quicOn(&srv, "fay", pw, "big", null)).?;
        defer fay.deinit();
        const conn = Conn{ .quic = &fay };
        const sid = try conn.execute("CREATE (:Made {k: 1}); " ++ slow_write ++ "; START TRANSACTION { CREATE (:Late {k: 1}); CREATE (:Late {k: 2}) }");
        kit.sleepMs(300);
        try must(&admin, "CREATE USER another SET PASSWORD '" ++ pw ++ "' ROLE readwrite");
        t.owned("another user's change", try conn.outcome(sid), "ok");
        t.owned("its nodes", try run(&owner, "MATCH (n:Late) RETURN count(n)"), "2");
        // A user's change of their own account is not undone, and ends the
        // program there.
        t.owned("DROP USER of oneself", try kit.status(&admin, "CREATE USER boss SET PASSWORD '" ++ pw ++ "' ROLE admin"), "ok");
        var boss = (try kit.quicOn(&srv, "boss", pw, "big", null)).?;
        defer boss.deinit();
        const bconn = Conn{ .quic = &boss };
        t.owned("then a write", try bconn.outcome(try bconn.execute("DROP USER boss; CREATE (:Made {k: 7})")), "28000, stored");
        t.owned("the write", try run(&owner, "MATCH (n:Made {k: 7}) RETURN count(n)"), "0");
        t.expect("the account", if (try kit.quicOn(&srv, "boss", pw, "big", null) == null) "gone" else "there", "gone");
    }
    try t.done();
}

const master_key = "00112233445566778899aabbccddeeff" ** 2;

test "I-1: field encryption and a tenant drop stop when their administrator is dropped" {
    if (builtin.os.tag != .linux or builtin.mode != .Debug) return error.SkipZigTest;
    var srv = try Server.start(.{ .env = &.{ "GEODE_MASTER_KEY=" ++ master_key, "GEODE_TEST_PAUSE=fle-batch=500,tenant-row=300" } });
    defer srv.deinit();
    errdefer |err| if (err == error.ServerExited) srv.printLog();
    var t = Tally{};
    var admin = try kit.adminQuic(&srv);
    defer admin.deinit();
    try must(&admin, "CALL geode.tenant.create('acme')");
    var acme = try kit.quic(&srv, util.defaultUsername(), util.defaultPassword(), "acme");
    defer acme.deinit();
    try must(&acme, "FOR x IN range(1, 12) CREATE (:Row {k: x})");
    try must(&admin, "FOR x IN range(1, 8) CREATE (:Person {ssn: 'ssn-0000'})");
    try must(&admin, "CALL geode.fle.configureField('Person', 'ssn', { algorithm: 'AES-256-GCM', visibility: ['admin'] })");

    // Both hold the default graph's lock, which an account change made there
    // would wait for.
    try must(&admin, "CREATE GRAPH elsewhere");
    var accounts = (try kit.quicOn(&srv, util.defaultUsername(), util.defaultPassword(), "elsewhere", null)).?;
    defer accounts.deinit();

    inline for (.{ "QUIC", "gRPC" }) |transport| {
        const quic = comptime std.mem.eql(u8, transport, "QUIC");
        if (quic or util.grpc_plaintext_served) {
            for ([_][]const u8{ "CALL geode.fle.migrateEncrypt('Person', 'ssn', 1)", "CALL geode.tenant.drop('acme', true)" }) |op| {
                // The gRPC user goes on where the QUIC one was stopped.
                try must(&accounts, "CREATE USER ops SET PASSWORD '" ++ pw ++ "' ROLE admin");
                var c = if (quic) try kit.quic(&srv, "ops", pw, null) else (try kit.grpc(&srv, "ops", pw, null)).?;
                defer c.deinit();
                const conn: Conn = if (quic) .{ .quic = &c } else .{ .grpc = &c };
                const sid = try conn.execute(op);
                kit.sleepMs(1_100);
                try must(&accounts, "DROP USER ops");
                const from = kit.nowMs();
                t.owned(op, try conn.outcome(sid), "42501");
                t.expect("it stopped", if (kit.nowMs() - from < 1_000) "at once" else "late", "at once");
            }
        }
    }
    // An administrator finishes both.
    const encrypted = try run(&admin, "CALL geode.fle.migrateEncrypt('Person', 'ssn', 8) YIELD already_encrypted RETURN already_encrypted");
    defer a.free(encrypted);
    const already = std.fmt.parseInt(i64, encrypted, 10) catch -1;
    t.expect("values encrypted before the stop", if (already > 0 and already < 8) "some" else encrypted, "some");
    const deleted = try run(&admin, "CALL geode.tenant.drop('acme', true) YIELD nodes_deleted RETURN nodes_deleted");
    defer a.free(deleted);
    const rest = std.fmt.parseInt(i64, deleted, 10) catch -1;
    t.expect("rows left by the stop", if (rest > 0 and rest < 12) "some" else deleted, "some");
    try t.done();
}

const find_docs = "CALL geode.fts.search('doc_body', 'apple', 100) YIELD node RETURN count(node)";

test "I-1: a batch, an index, a constraint and the edge backfill whose user is dropped" {
    if (builtin.os.tag != .linux or builtin.mode != .Debug) return error.SkipZigTest;
    var srv = try Server.start(.{ .env = &.{"GEODE_TEST_PAUSE=batch-shard=1500,index-row=1500,index-built=1500,constraint-row=1500,edge-graph=1500"}, .args = &.{ "--persist-interval", "3600000" } });
    defer srv.deinit();
    errdefer |err| if (err == error.ServerExited) srv.printLog();
    var t = Tally{};
    var admin = try kit.adminQuic(&srv);
    defer admin.deinit();
    try must(&admin, "CREATE GRAPH big");
    try must(&admin, "CREATE GRAPH elsewhere");
    var accounts = (try kit.quicOn(&srv, util.defaultUsername(), util.defaultPassword(), "elsewhere", null)).?;
    defer accounts.deinit();
    var owner = (try kit.quicOn(&srv, util.defaultUsername(), util.defaultPassword(), "big", null)).?;
    defer owner.deinit();
    try must(&owner, "FOR x IN range(1, 50) CREATE (:Doc {k: x, body: 'red apple'})");

    try must(&owner, "CREATE INDEX doc_body FOR (n:Doc) ON (n.body) USING fulltext");
    const found_before = try run(&owner, find_docs);
    defer a.free(found_before);
    t.expect("the index before any refusal", found_before, "49"); // range() leaves out its end
    try must(&owner, "DROP INDEX doc_body");

    // QUIC only. Half of the shards start later than the others.
    var batch: std.ArrayList(u8) = .empty;
    defer batch.deinit(a);
    try batch.appendSlice(a, "/*+BATCH*/ ");
    for (0..400) |i| try batch.print(a, "{s}MERGE (n:Batch {{k: {d}}})", .{ if (i == 0) "" else "; ", i });
    try must(&accounts, "CREATE USER eve SET PASSWORD '" ++ pw ++ "' ROLE readwrite");
    try must(&accounts, "GRANT READ ON GRAPH big TO eve");
    try must(&accounts, "GRANT WRITE ON GRAPH big TO eve");
    var eve = (try kit.quicOn(&srv, "eve", pw, "big", null)).?;
    defer eve.deinit();
    const by_eve = Conn{ .quic = &eve };
    const merges = try by_eve.execute(batch.items);
    const count_batch = "MATCH (n:Batch) RETURN count(n)";
    var early = try run(&owner, count_batch);
    defer a.free(early);
    // Until the shards that do not wait are done.
    const since = kit.nowMs();
    while (kit.nowMs() - since < 1_200) {
        kit.sleepMs(150);
        const now = try run(&owner, count_batch);
        const same = std.mem.eql(u8, now, early) and !std.mem.eql(u8, now, "0");
        a.free(early);
        early = now;
        if (same) break;
    }
    try must(&accounts, "DROP USER eve");
    const answer = try by_eve.refusal(merges);
    defer a.free(answer);
    const stored = try run(&owner, count_batch);
    defer a.free(stored);
    std.debug.print("batch: {s} stored before DROP USER, {s} in all; {s}\n", .{ early, stored, answer });
    t.expect("a batch stores nothing after DROP USER", stored, early);
    t.expect("some of it was stored before", if (std.mem.eql(u8, early, "0") or std.mem.eql(u8, early, "400")) "no" else "yes", "yes");
    const said = try std.fmt.allocPrint(a, " {s} of the 400 ", .{stored});
    defer a.free(said);
    t.expect("the answer to a batch that was cut short", if (std.mem.startsWith(u8, answer, "28000: ") and std.mem.indexOf(u8, answer, said) != null and std.mem.indexOf(u8, answer, "is stored") != null) "names what is stored" else answer, "names what is stored");

    inline for (.{ "QUIC", "gRPC" }) |transport| {
        const quic = comptime std.mem.eql(u8, transport, "QUIC");
        if (quic or util.grpc_plaintext_served) {
            const Op = struct { name: []const u8, query: []const u8, drop_after_ms: u32, want: []const u8 };
            for ([_]Op{
                .{ .name = "index before its row", .query = "CREATE INDEX doc_body FOR (n:Doc) ON (n.body) USING fulltext", .drop_after_ms = 600, .want = "28000" },
                .{ .name = "index once built", .query = "CREATE INDEX doc_body FOR (n:Doc) ON (n.body) USING fulltext", .drop_after_ms = 2_200, .want = "28000" },
                .{ .name = "plain index once built", .query = "CREATE INDEX doc_k FOR (n:Doc) ON (n.k)", .drop_after_ms = 2_200, .want = "28000" },
                .{ .name = "constraint", .query = "CREATE CONSTRAINT doc_key FOR (n:Doc) REQUIRE n.k IS UNIQUE", .drop_after_ms = 600, .want = "28000" },
            }) |op| {
                try must(&accounts, "CREATE USER ops SET PASSWORD '" ++ pw ++ "' ROLE admin");
                var c = if (quic) (try kit.quicOn(&srv, "ops", pw, "big", null)).? else (try kit.grpcOn(&srv, "ops", pw, "big")).?;
                defer c.deinit();
                const conn: Conn = if (quic) .{ .quic = &c } else .{ .grpc = &c };
                const what = try std.fmt.allocPrint(a, "{s}, {s}", .{ transport, op.name });
                defer a.free(what);
                const sid = try conn.execute(op.query);
                kit.sleepMs(op.drop_after_ms);
                try must(&accounts, "DROP USER ops");
                t.owned(what, try conn.outcome(sid), op.want);
            }
            // The edge backfill takes the graphs in order of name.
            try must(&accounts, "CREATE USER ops SET PASSWORD '" ++ pw ++ "' ROLE admin");
            var c = if (quic) try kit.quic(&srv, "ops", pw, null) else (try kit.grpc(&srv, "ops", pw, null)).?;
            defer c.deinit();
            const conn: Conn = if (quic) .{ .quic = &c } else .{ .grpc = &c };
            const sid = try conn.execute("CALL geode.tenant.backfill_edge_tags()");
            kit.sleepMs(2_200);
            try must(&accounts, "DROP USER ops");
            const got = try conn.refusal(sid);
            defer a.free(got);
            t.expect(transport ++ ", the graphs done", if (std.mem.startsWith(u8, got, "42501: ") and std.mem.indexOf(u8, got, "Done, and kept: big. ") != null) "named" else got, "named");
        }
    }
    // Nothing is left of them: an administrator makes the same ones.
    try must(&owner, "CREATE INDEX doc_body FOR (n:Doc) ON (n.body) USING fulltext");
    t.owned("the index finds each node once", try run(&owner, find_docs), found_before);
    try must(&owner, "CREATE INDEX doc_k FOR (n:Doc) ON (n.k)");
    try must(&owner, "CREATE CONSTRAINT doc_key FOR (n:Doc) REQUIRE n.k IS UNIQUE");
    t.owned("the constraint", try kit.status(&owner, "CREATE (:Doc {k: 1})"), "error:23505");

    try t.done();
}

test "seventh review: DROP USER answers when what a batch may still store is stored" {
    if (builtin.os.tag != .linux or builtin.mode != .Debug) return error.SkipZigTest;
    var srv = try Server.start(.{ .env = &.{"GEODE_TEST_PAUSE=batch-op=60,batch-commit=2000"}, .args = &.{ "--persist-interval", "3600000" } });
    defer srv.deinit();
    errdefer |err| if (err == error.ServerExited) srv.printLog();
    var t = Tally{};
    var admin = try kit.adminQuic(&srv);
    defer admin.deinit();
    try must(&admin, "CREATE GRAPH big");
    try must(&admin, "CREATE GRAPH elsewhere");
    var accounts = (try kit.quicOn(&srv, util.defaultUsername(), util.defaultPassword(), "elsewhere", null)).?;
    defer accounts.deinit();
    var owner = (try kit.quicOn(&srv, util.defaultUsername(), util.defaultPassword(), "big", null)).?;
    defer owner.deinit();
    var batch: std.ArrayList(u8) = .empty;
    defer batch.deinit(a);
    try batch.appendSlice(a, "/*+BATCH*/ ");
    for (0..400) |i| try batch.print(a, "{s}MERGE (n:Batch {{k: {d}}})", .{ if (i == 0) "" else "; ", i });
    const count_batch = "MATCH (n:Batch) RETURN count(n)";

    // While merges are applied, and while the last of them wait for the disk.
    for ([_]u32{ 900, 3_000 }) |drop_after_ms| {
        try must(&accounts, "CREATE USER eve SET PASSWORD '" ++ pw ++ "' ROLE readwrite");
        try must(&accounts, "GRANT READ ON GRAPH big TO eve");
        try must(&accounts, "GRANT WRITE ON GRAPH big TO eve");
        var eve = (try kit.quicOn(&srv, "eve", pw, "big", null)).?;
        defer eve.deinit();
        const by_eve = Conn{ .quic = &eve };
        const merges = try by_eve.execute(batch.items);
        kit.sleepMs(drop_after_ms);
        try must(&accounts, "DROP USER eve");
        const dropped = kit.nowMs();
        const then = try run(&owner, count_batch);
        defer a.free(then);
        const answer = try by_eve.refusal(merges);
        defer a.free(answer);
        const late = kit.nowMs() - dropped;
        const stored = try run(&owner, count_batch);
        defer a.free(stored);
        std.debug.print("DROP USER after {d} ms: {s} merges stored then, {s} in all, the batch ended {d} ms later: {s}\n", .{ drop_after_ms, then, stored, late, answer });
        t.expect("merges applied after DROP USER answered", stored, then);
        t.expect("the last part was made durable", if (late < 1_000) "before the answer" else "after it", "before the answer");
        const said = try std.fmt.allocPrint(a, " {s} of the 400 ", .{stored});
        defer a.free(said);
        // By the second time all of them may have been applied.
        const all = drop_after_ms == 3_000 and std.mem.eql(u8, stored, "400");
        t.expect("some were stored", if (!all and (std.mem.eql(u8, stored, "0") or std.mem.eql(u8, stored, "400"))) stored else "some", "some");
        t.expect("the number in the answer", if (all or std.mem.startsWith(u8, answer, "28000: ") and std.mem.indexOf(u8, answer, said) != null) "right" else answer, "right");
        try must(&owner, "MATCH (n:Batch) DELETE n");
    }
    try t.done();
}
