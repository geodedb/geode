//! Audit 2026-12-22, access control, the fourth security review (M-1 to M-3),
//! against real `geode serve` processes: how a transaction ends.
//!
//!   The transactions of a dropped user were rolled back one after another,
//!   each wait without limit: one busy graph held up all the others.
//!   A HELLO that rolled an aborted transaction back left it "aborted" for the
//!   next user.
//!   COMMIT waited for its graph without limit.
//!   After COMMIT's 40001 the session stayed refused when it sent something
//!   before the undo, and writers that followed each other kept the undo waiting
//!   for a minute.
//!   And the policies of a dropped graph: a policy made for its name while the
//!   drop ran is the same live and after a restart.
//!
//! CANARY: REQ=REQ-AUDIT-2026-12-22-ACCESS-ENDS; FEATURE="AccessControl"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_access_ends.zig; OWNER=security; UPDATED=2026-12-23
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

fn root(srv: *const Server, graph: ?[]const u8) !util.QuicProtoClient {
    return (try kit.quicOn(srv, util.defaultUsername(), util.defaultPassword(), graph, null)) orelse error.HelloRefused;
}

/// As many nodes as keep `slow_write` running, and the graph locked, for
/// `ms` on this host.
fn fill(c: *util.QuicProtoClient, ms: i64) !void {
    var nodes: usize = 0;
    var took: i64 = 0;
    while (took < ms) {
        const more = if (nodes == 0) 200 else nodes / 2;
        const q = try std.fmt.allocPrint(a, "FOR x IN range({d}, {d}) CREATE (:S {{k: x}})", .{ nodes, nodes + more - 1 });
        defer a.free(q);
        try must(c, q);
        nodes += more;
        if (nodes > 40_000) return error.QueryTooFast;
        const from = kit.nowMs();
        try must(c, "MATCH (x:S), (y:S) WHERE x.k + y.k = 0 RETURN count(x)");
        took = kit.nowMs() - from;
    }
}

test "M-1: a busy graph does not hold up the rollback on the others" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{ .args = &.{ "--persist-interval", "3600000" } });
    defer srv.deinit();
    errdefer |err| if (err == error.ServerExited) srv.printLog();
    var t = Tally{};
    var admin = try kit.adminQuic(&srv);
    defer admin.deinit();
    // The busy one is opened first, last and in between.
    const graphs = [_][]const u8{ "big0", "idle0", "idle1", "big1", "idle2", "idle3", "big2" };
    try must(&admin, "CREATE USER eve SET PASSWORD '" ++ pw ++ "' ROLE readwrite");
    for (graphs) |g| {
        const q = try std.fmt.allocPrint(a, "CREATE GRAPH {s}", .{g});
        defer a.free(q);
        try must(&admin, q);
    }
    var eve: [graphs.len]util.QuicProtoClient = undefined;
    var watch: [graphs.len]util.QuicProtoClient = undefined;
    var opened: usize = 0;
    defer for (eve[0..opened], watch[0..opened]) |*e, *w| {
        e.deinit();
        w.deinit();
    };
    for (graphs, 0..) |g, i| {
        watch[i] = try root(&srv, g);
        errdefer watch[i].deinit();
        eve[i] = (try kit.quicOn(&srv, "eve", pw, g, null)) orelse return error.HelloRefused;
        opened += 1;
    }
    for (graphs, 0..) |g, i| if (std.mem.startsWith(u8, g, "big")) try fill(&watch[i], 5_000);
    for (&eve) |*e| {
        try must(e, "START TRANSACTION");
        try must(e, "CREATE (:T {k: 1})");
    }

    var sids: [graphs.len]u31 = undefined;
    for (graphs, 0..) |g, i| if (std.mem.startsWith(u8, g, "big")) {
        sids[i] = try (Conn{ .quic = &watch[i] }).execute(slow_write);
    };
    kit.sleepMs(500);
    const from = kit.nowMs();
    try must(&admin, "DROP USER eve");
    for (graphs, 0..) |g, i| if (std.mem.startsWith(u8, g, "idle")) {
        try gone(&t, g, &watch[i], from + 2_000);
    };
    for (graphs, 0..) |g, i| if (std.mem.startsWith(u8, g, "big")) {
        t.owned(g, try (Conn{ .quic = &watch[i] }).outcome(sids[i]), "ok");
        if (kit.nowMs() - from < 2_000) t.expect(g, "free before the others were looked at", "busy");
    };
    // And these come next, each once its graph is free.
    for (graphs, 0..) |g, i| if (std.mem.startsWith(u8, g, "big")) try gone(&t, g, &watch[i], kit.nowMs() + 3_000);
    try t.done();
}

fn gone(t: *Tally, graph: []const u8, c: *util.QuicProtoClient, until: i64) !void {
    while (true) {
        const n = try run(c, "MATCH (n:T) RETURN count(n)");
        defer a.free(n);
        if (std.mem.eql(u8, n, "0")) return;
        if (kit.nowMs() > until) return t.expect(graph, n, "0");
        kit.sleepMs(50);
    }
}

test "M-2: a HELLO leaves nothing of the last user's transaction" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{});
    defer srv.deinit();
    errdefer |err| if (err == error.ServerExited) srv.printLog();
    var t = Tally{};
    var admin = try kit.adminQuic(&srv);
    defer admin.deinit();
    try must(&admin, "CREATE USER fay SET PASSWORD '" ++ pw ++ "' ROLE readwrite");

    // Aborted by its own statement.
    var c = try kit.adminQuic(&srv);
    defer c.deinit();
    try must(&c, "START TRANSACTION");
    try must(&c, "CREATE (:T {k: 1})");
    const failed = try kit.status(&c, "CREATE (:T {k: 1 / 0})");
    defer a.free(failed);
    t.expect("the failing statement", if (std.mem.startsWith(u8, failed, "error:")) "refused" else failed, "refused");
    t.owned("the aborted transaction", try kit.status(&c, "RETURN 1"), "error:25P02");
    t.expect("HELLO", if (try kit.rehello(&c, "fay", pw, null, null)) "ok" else "refused", "ok");
    t.owned("the next user's statement", try kit.status(&c, "CREATE (:Next {k: 1})"), "ok");
    t.owned("the next user's transaction", try kit.status(&c, "START TRANSACTION"), "ok");
    t.owned("and its end", try kit.status(&c, "COMMIT"), "ok");

    // Rolled back because its user was dropped.
    try must(&admin, "CREATE USER eve SET PASSWORD '" ++ pw ++ "' ROLE readwrite");
    var e = try kit.quic(&srv, "eve", pw, null);
    defer e.deinit();
    try must(&e, "START TRANSACTION");
    try must(&e, "CREATE (:T {k: 1})");
    try must(&admin, "DROP USER eve");
    try gone(&t, "the dropped user's node", &admin, kit.nowMs() + 5_000);
    t.expect("HELLO after a drop", if (try kit.rehello(&e, "fay", pw, null, null)) "ok" else "refused", "ok");
    t.owned("the next user's statement after a drop", try kit.status(&e, "CREATE (:Next {k: 2})"), "ok");
    t.owned("what is stored", try run(&admin, "MATCH (n:Next) RETURN count(n)"), "2");
    try t.done();
}

/// A session on `graph` over QUIC or gRPC.
fn on(comptime quic: bool, srv: *const Server, graph: []const u8) !(if (quic) util.QuicProtoClient else util.GrpcProtoClient) {
    if (quic) return root(srv, graph);
    return (try kit.grpcOn(srv, util.defaultUsername(), util.defaultPassword(), graph)) orelse error.HelloRefused;
}

/// `slow_write` runs and has the graph when this returns: `probe`'s write
/// gives up.
fn hold(owner: *util.QuicProtoClient, probe: *util.QuicProtoClient) !u31 {
    const sid = try (Conn{ .quic = owner }).execute(slow_write);
    while (true) {
        const got = try kit.status(probe, "MERGE (p:Probe {k: 1}) RETURN p.k");
        defer a.free(got);
        if (std.mem.eql(u8, got, "error:40001")) return sid;
        kit.sleepMs(20);
    }
}

const deposit = "MATCH (x:Account) SET x.balance = x.balance + 10";
const balance = "MATCH (x:Account) RETURN x.balance";

test "M-3: 40001 means rolled back, for COMMIT and for a statement, and a retry stores its change once" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{ .env = &.{"GEODE_GRAPH_WRITE_LOCK_TIMEOUT_MS=1000"}, .args = &.{ "--persist-interval", "3600000" } });
    defer srv.deinit();
    errdefer |err| if (err == error.ServerExited) srv.printLog();
    var t = Tally{};
    var admin = try kit.adminQuic(&srv);
    defer admin.deinit();
    try must(&admin, "CREATE GRAPH big");
    var owner = try root(&srv, "big");
    defer owner.deinit();
    try must(&owner, "CREATE (:Account {balance: 0})");
    try fill(&owner, 9_000);
    var probe = try root(&srv, "big");
    defer probe.deinit();
    const writer = Conn{ .quic = &owner };

    const Ends = enum { commit_message, commit_statement, statement };
    inline for (.{ "QUIC", "gRPC" }) |transport| {
        const quic = comptime std.mem.eql(u8, transport, "QUIC");
        if (quic or util.grpc_plaintext_served) {
            inline for (@typeInfo(Ends).@"enum".fields) |field| {
                const how: Ends = @enumFromInt(field.value);
                const what = transport ++ " " ++ field.name;
                var c = try on(quic, &srv, "big");
                defer c.deinit();
                const conn: Conn = if (quic) .{ .quic = &c } else .{ .grpc = &c };
                t.owned(what ++ ": BEGIN", try conn.begin(), "ok");
                try must(&c, deposit);
                const sid = try hold(&owner, &probe);
                const from = kit.nowMs();
                t.owned(what, switch (how) {
                    .commit_message => try conn.commit(),
                    .commit_statement => try kit.status(&c, "COMMIT"),
                    .statement => try kit.status(&c, "CREATE (:T {k: 1})"),
                }, "error:40001");
                const took = kit.nowMs() - from;
                if (took > 2_500) {
                    std.debug.print("{s}: {d} ms\n", .{ what, took });
                    t.expect(what, "late", "after its second");
                }
                // The graph is still busy: the transaction is not undone yet,
                // and nothing joins it or runs beside it. After a COMMIT the
                // session waits for the undo, and is not marked; after a
                // failed statement the client has to end the transaction.
                const early = if (how == .statement) "error:25P02" else "error:40001";
                t.owned(what ++ ": BEGIN before it is undone", try conn.begin(), early);
                t.owned(what ++ ": START TRANSACTION before it is undone", try kit.status(&c, "START TRANSACTION"), early);
                t.owned(what ++ ": a change before it is undone", try kit.status(&c, deposit), early);
                if (how == .statement) t.owned(what ++ ": COMMIT of what was refused", try conn.commit(), "error:40000");
                t.owned(what ++ ": the writer", try writer.outcome(sid), "ok");

                // Undone with no request of the session, and the claims are free.
                kit.sleepMs(1_500);
                t.owned(what ++ ": the balance once it is undone", try run(&owner, balance), "0");
                try must(&owner, "MATCH (x:Account) SET x.touched = 1");

                // The client's retry.
                t.owned(what ++ ": BEGIN again", try conn.begin(), "ok");
                t.owned(what ++ ": BEGIN twice", try conn.begin(), "error:25001");
                try must(&c, deposit);
                t.owned(what ++ ": COMMIT", try conn.commit(), "ok");
                t.owned(what ++ ": the balance after the retry", try run(&owner, balance), "10");
                try must(&owner, "MATCH (x:Account) SET x.balance = 0");
            }

            // After COMMIT's 40001 the transaction is over: the retry begins
            // at once, with no ROLLBACK, when the graph is free.
            var c = try on(quic, &srv, "big");
            defer c.deinit();
            const conn: Conn = if (quic) .{ .quic = &c } else .{ .grpc = &c };
            t.owned(transport ++ " retry: BEGIN", try conn.begin(), "ok");
            try must(&c, deposit);
            const sid = try hold(&owner, &probe);
            t.owned(transport ++ " retry: COMMIT", try conn.commit(), "error:40001");
            t.owned(transport ++ " retry: the writer", try writer.outcome(sid), "ok");
            t.owned(transport ++ " retry: BEGIN again", try conn.begin(), "ok");
            try must(&c, deposit);
            t.owned(transport ++ " retry: COMMIT again", try conn.commit(), "ok");
            t.owned(transport ++ " retry: the balance", try run(&owner, balance), "10");

            // Within the wait the graph comes free, and the statement runs.
            {
                t.owned(transport ++ " wait: BEGIN", try conn.begin(), "ok");
                try must(&c, deposit);
                const held = try hold(&owner, &probe);
                t.owned(transport ++ " wait: COMMIT", try conn.commit(), "error:40001");
                var got = try kit.status(&c, "RETURN 1");
                while (std.mem.eql(u8, got, "error:40001")) {
                    a.free(got);
                    got = try kit.status(&c, "RETURN 1");
                }
                t.owned(transport ++ " wait: a statement, with no ROLLBACK", got, "ok");
                t.owned(transport ++ " wait: the writer", try writer.outcome(held), "ok");
                t.owned(transport ++ " wait: the balance", try run(&owner, balance), "10");
            }

            // ROLLBACK waits for the graph, and then all is undone.
            t.owned(transport ++ " ROLLBACK: BEGIN", try conn.begin(), "ok");
            try must(&c, deposit);
            const sid2 = try hold(&owner, &probe);
            t.owned(transport ++ " ROLLBACK: a statement", try kit.status(&c, "CREATE (:T {k: 1})"), "error:40001");
            t.owned(transport ++ " ROLLBACK", try conn.rollback(), "ok");
            t.owned(transport ++ " ROLLBACK: the balance", try run(&c, balance), "10");
            t.owned(transport ++ " ROLLBACK: the writer", try writer.outcome(sid2), "ok");
            t.owned(transport ++ " ROLLBACK: the next change", try kit.status(&c, "MATCH (x:Account) SET x.balance = 0"), "ok");
            t.owned(transport ++ " ROLLBACK: nothing of the statement", try run(&owner, "MATCH (n:T) RETURN count(n)"), "0");
        }
    }
    try t.done();
}

/// Writes that take the graph's lock one after another, from one session.
const Busy = struct {
    srv: *const Server,
    stop: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),

    fn loop(self: *Busy) void {
        self.write() catch self.failed.store(true, .release);
    }

    fn write(self: *Busy) !void {
        var c = try root(self.srv, "big");
        defer c.deinit();
        while (!self.stop.load(.acquire)) {
            const got = try kit.status(&c, slow_write);
            defer a.free(got);
            // Not one that gave up waiting.
            if (std.mem.eql(u8, got, "ok")) _ = self.done.fetchAdd(1, .monotonic);
        }
    }
};

fn undone(srv: *Server) !usize {
    const text = try srv.handle.readLogTail(a, 4_000_000);
    defer a.free(text);
    return std.mem.count(u8, text, "undid the changes of a transaction");
}

test "sixth review: writers that follow each other do not hold up an undo" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{ .env = &.{"GEODE_GRAPH_WRITE_LOCK_TIMEOUT_MS=1000"}, .args = &.{ "--persist-interval", "3600000" } });
    defer srv.deinit();
    errdefer |err| if (err == error.ServerExited) srv.printLog();
    var t = Tally{};
    var admin = try kit.adminQuic(&srv);
    defer admin.deinit();
    try must(&admin, "CREATE GRAPH big");
    var owner = try root(&srv, "big");
    defer owner.deinit();
    try fill(&owner, 600);
    for ([_]usize{ 2, 4, 8 }) |writers| {
        var c = try root(&srv, "big");
        defer c.deinit();
        const conn = Conn{ .quic = &c };
        var ended = false;
        for (0..12) |_| {
            t.owned("BEGIN", try conn.begin(), "ok");
            try must(&c, "CREATE (:T {k: 1})");
            const before = try undone(&srv);
            var busy = Busy{ .srv = &srv };
            var threads: [8]std.Thread = undefined;
            var started: usize = 0;
            defer {
                busy.stop.store(true, .release);
                for (threads[0..started]) |th| th.join();
            }
            while (started < writers) : (started += 1) threads[started] = try std.Thread.spawn(.{}, Busy.loop, .{&busy});
            kit.sleepMs(1_500);
            const got = try conn.commit();
            defer a.free(got);
            // It may get the graph within its second.
            if (std.mem.eql(u8, got, "ok")) continue;
            t.expect("COMMIT", got, "error:40001");
            ended = true;
            const from = kit.nowMs();
            const writes = busy.done.load(.monotonic);
            while (kit.nowMs() - from < 60_000 and try undone(&srv) == before) kit.sleepMs(50);
            const took = kit.nowMs() - from;
            const first = busy.done.load(.monotonic) - writes;
            std.debug.print("{d} writers: undone after {d} ms, {d} writes went first\n", .{ writers, took, first });
            // The one that runs, and those whose answers were on their way.
            t.expect("the writes that went before the undo", if (first <= writers + 1) "few" else "many", "few");
            if (busy.failed.load(.acquire)) return error.WriterFailed;
            break;
        }
        if (!ended) std.debug.print("{d} writers: COMMIT always got the graph\n", .{writers});
        t.expect("a COMMIT that gave up", if (ended or writers < 8) "yes" else "no", "yes");
        try must(&owner, "MATCH (n:Held) DELETE n");
    }
    t.owned("a reader afterwards", try kit.status(&owner, "MATCH (n:T) RETURN count(n)"), "ok");
    try t.done();
}

const live_policies = "SHOW POLICIES";

test "review 3, M-1: a dropped graph's policies are the same live and after a restart" {
    if (builtin.os.tag != .linux or builtin.mode != .Debug) return error.SkipZigTest;
    var srv = try Server.start(.{ .env = &.{"GEODE_TEST_PAUSE=forget-graph=5000"} });
    defer srv.deinit();
    errdefer |err| if (err == error.ServerExited) srv.printLog();
    var t = Tally{};
    {
        var admin = try kit.adminQuic(&srv);
        defer admin.deinit();
        for ([_][]const u8{ "CREATE GRAPH g", "CREATE GRAPH h", "CREATE GRAPH elsewhere", "CREATE POLICY p ON GRAPH g FOR READ" }) |q| try must(&admin, q);
        var other = try root(&srv, "elsewhere");
        defer other.deinit();
        const conn = Conn{ .quic = &admin };
        const sid = try conn.execute("DROP GRAPH g");
        // The stored p is gone, the live one is not.
        const from = kit.nowMs();
        while (!try kit.audited(&srv, &.{ "DROP_POLICY", "its graph was dropped" })) {
            if (kit.nowMs() - from > 60_000) return error.StoredPolicyNotDropped;
            kit.sleepMs(20);
        }
        t.owned("the live policies meanwhile", try run(&other, live_policies), "p");
        // Refused when it finds none left.
        a.free(try kit.status(&other, "DROP POLICY p"));
        try must(&other, "CREATE POLICY p ON GRAPH h FOR READ");
        t.owned("DROP GRAPH", try conn.outcome(sid), "ok");
        t.owned("the live policies", try run(&other, live_policies), "p");
    }
    try srv.stop();
    try srv.startAgain();
    var admin = try kit.adminQuic(&srv);
    defer admin.deinit();
    t.owned("the policies after a restart", try run(&admin, live_policies), "p");
    try t.done();
}
