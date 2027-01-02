//! Audit 2026-12-22, access control, the second security review, against real
//! `geode serve` processes on QUIC and gRPC:
//!
//!   I-4  a statement that is still running when its user loses access answers
//!        no row; a change it was still making is undone, one an earlier
//!        statement of its program made is stored, and the answer says so.
//!   COMMIT asks again: a revoked user's transaction is rolled back.
//!
//! CANARY: REQ=REQ-AUDIT-2026-12-22-ACCESS-RUNNING; FEATURE="AccessControl"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_access_running.zig; OWNER=security; UPDATED=2026-12-22
const std = @import("std");
const builtin = @import("builtin");
const kit = @import("audit_access_harness.zig");

const util = kit.util;
const a = kit.a;
const pw = kit.pw;
const Tally = kit.Tally;
const Server = kit.Server;
const Conn = kit.Conn;
const nowMs = kit.nowMs;
const sleepMs = kit.sleepMs;
const run = kit.run;
const status = kit.status;
const must = kit.must;

/// The answer to `query`, sent a moment before `change` and read after it, its
/// pages counted together (the transports page differently). An answer that was
/// there already shows nothing: "too early".
fn during(admin: *util.QuicProtoClient, conn: Conn, query: []const u8, change: []const []const u8) ![]u8 {
    const sid = try conn.execute(query);
    sleepMs(400);
    for (change) |stmt| try must(admin, stmt);
    const changed = nowMs();
    var final = false;
    var rows: ?usize = null;
    var got = try conn.next(sid, &final);
    if (nowMs() - changed < 100) {
        a.free(got);
        return a.dupe(u8, "too early");
    }
    while (!final) {
        const more = try conn.next(sid, &final);
        defer a.free(more);
        if (std.mem.endsWith(u8, more, " rows")) {
            rows = (rows orelse 0) + try std.fmt.parseInt(usize, more[0 .. more.len - " rows".len], 10);
            continue;
        }
        const all = try std.fmt.allocPrint(a, "{s}, {s}", .{ got, more });
        a.free(got);
        got = all;
    }
    const n = rows orelse return got;
    defer a.free(got);
    return std.fmt.allocPrint(a, "{s}, {d} rows", .{ got, n });
}

const pairs = "MATCH (x:S), (y:S) WHERE x.k + y.k < 38 ";
const sorted = pairs ++ "RETURN x.k AS i, y.k AS j ORDER BY i, j";
const change_one = "MATCH (x:S), (y:S) WHERE x.k + y.k = 0 CREATE (m:Made {k: 1}) RETURN m.k";

/// A session of `user` in tenant acme on graph big.
fn quicUser(srv: *const Server, user: []const u8) !util.QuicProtoClient {
    return (try kit.quicOn(srv, user, pw, "big", "acme")) orelse error.HelloRefused;
}

fn grpcUser(srv: *const Server, user: []const u8) !?util.GrpcProtoClient {
    var c = (try kit.grpc(srv, user, pw, "acme")) orelse return null;
    errdefer c.deinit();
    try must(&c, "USE GRAPH big");
    return c;
}

fn newRita(admin: *util.QuicProtoClient) !void {
    try must(admin, "DROP USER IF EXISTS rita");
    try must(admin, "CREATE USER rita SET PASSWORD '" ++ pw ++ "' ROLE readonly");
    try must(admin, "GRANT READ ON GRAPH big TO rita");
    try must(admin, "GRANT WRITE ON GRAPH big TO rita");
    try must(admin, "CALL geode.tenant.grant('rita', 'acme')");
}

const Case = struct { what: []const u8, query: []const u8, change: []const u8, want: []const u8 };

test "I-4: a statement still running when its user loses access answers no row" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // Checkpoints run during the reads too (RD-5).
    var srv = try Server.start(.{ .args = &.{ "--persist-interval", "100" } });
    defer srv.deinit();
    errdefer |err| if (err == error.ServerExited) srv.printLog();
    var t = Tally{};
    var admin = try kit.adminQuic(&srv);
    defer admin.deinit();
    try must(&admin, "CREATE GRAPH big");
    try must(&admin, "CALL geode.tenant.create('acme')");
    var owner = (try kit.quicOn(&srv, util.defaultUsername(), util.defaultPassword(), "big", "acme")).?;
    defer owner.deinit();

    // As many nodes as make the query run for seconds on this host.
    var nodes: usize = 0;
    var took: i64 = 0;
    while (took < 4_000) {
        const more = if (nodes == 0) 200 else nodes / 2;
        const q = try std.fmt.allocPrint(a, "FOR x IN range({d}, {d}) CREATE (:S {{k: x}})", .{ nodes, nodes + more - 1 });
        defer a.free(q);
        try must(&owner, q);
        nodes += more;
        const from = nowMs();
        const sid = try (Conn{ .quic = &owner }).execute(sorted);
        var final = false;
        while (!final) a.free(try (Conn{ .quic = &owner }).next(sid, &final));
        took = nowMs() - from;
        if (nodes > 20_000) return error.QueryTooFast;
    }
    t.owned("the nodes", try run(&owner, "MATCH (n:S {k: 0}) RETURN count(n)"), "1");

    const drop = "DROP USER rita";
    const cases = [_]Case{
        .{ .what = "sorted, DROP USER", .query = sorted, .change = drop, .want = "28000" },
        .{ .what = "sorted, REVOKE READ", .query = sorted, .change = "REVOKE READ ON GRAPH big FROM rita", .want = "42501" },
        .{ .what = "sorted, role change", .query = sorted, .change = "ALTER USER rita SET ROLE readwrite", .want = "28000" },
        .{ .what = "sorted, tenant revoke", .query = sorted, .change = "CALL geode.tenant.revoke('rita', 'acme')", .want = "28000" },
        .{ .what = "PROFILE, DROP USER", .query = "PROFILE " ++ sorted, .change = drop, .want = "28000" },
        .{ .what = "PROFILE, REVOKE READ", .query = "PROFILE " ++ sorted, .change = "REVOKE READ ON GRAPH big FROM rita", .want = "42501" },
        .{ .what = "a change, DROP USER", .query = change_one, .change = drop, .want = "28000" },
        .{ .what = "a change, REVOKE READ", .query = change_one, .change = "REVOKE READ ON GRAPH big FROM rita", .want = "42501" },
        // Its first statement is done, and its answer says so.
        .{ .what = "a stored change and a read, DROP USER", .query = "CREATE (:Made {k: 1}); " ++ sorted, .change = drop, .want = "28000, stored" },
        .{ .what = "a stored change and a read, REVOKE READ", .query = "CREATE (:Made {k: 1}); " ++ sorted, .change = "REVOKE READ ON GRAPH big FROM rita", .want = "42501, stored" },
        // Another user's change does not stop it.
        .{ .what = "another user's grant", .query = sorted, .change = "GRANT READ ON GRAPH big TO other", .want = "schema, 741 rows" },
    };
    try must(&admin, "CREATE USER other SET PASSWORD '" ++ pw ++ "' ROLE readonly");
    var stored: usize = 0;
    for (cases) |case| {
        inline for (.{ "QUIC ", "gRPC " }) |transport| {
            const quic = comptime std.mem.eql(u8, transport, "QUIC ");
            if (quic or util.grpc_plaintext_served) {
                try newRita(&admin);
                var c = if (quic) try quicUser(&srv, "rita") else (try grpcUser(&srv, "rita")).?;
                defer c.deinit();
                const conn: Conn = if (quic) .{ .quic = &c } else .{ .grpc = &c };
                const what = try std.fmt.allocPrint(a, "{s}{s}", .{ transport, case.what });
                defer a.free(what);
                t.owned(what, try during(&admin, conn, case.query, &.{case.change}), case.want);
                if (std.mem.indexOf(u8, case.query, "Made") != null) {
                    if (std.mem.endsWith(u8, case.want, "stored")) stored += 1;
                    var n: [8]u8 = undefined;
                    t.owned("what it stored", try run(&owner, "MATCH (m:Made) RETURN count(m)"), try std.fmt.bufPrint(&n, "{d}", .{stored}));
                }
            }
        }
    }

    // In an explicit transaction: rolled back, and not called stored.
    try must(&owner, "MATCH (m:Made) DELETE m");
    inline for (.{ "QUIC ", "gRPC " }) |transport| {
        const quic = comptime std.mem.eql(u8, transport, "QUIC ");
        if (quic or util.grpc_plaintext_served) {
            try newRita(&admin);
            var c = if (quic) try quicUser(&srv, "rita") else (try grpcUser(&srv, "rita")).?;
            defer c.deinit();
            const conn: Conn = if (quic) .{ .quic = &c } else .{ .grpc = &c };
            try must(&c, "START TRANSACTION");
            t.owned(transport ++ "in a transaction", try during(&admin, conn, change_one, &.{"REVOKE READ ON GRAPH big FROM rita"}), "42501");
            t.owned(transport ++ "the transaction's change", try run(&owner, "MATCH (m:Made) RETURN count(m)"), "0");
        }
    }

    // A count waiting for the graph behind another user's writer.
    {
        try newRita(&admin);
        var c = try quicUser(&srv, "rita");
        defer c.deinit();
        const writer = Conn{ .quic = &owner };
        const wid = try writer.execute(change_one);
        sleepMs(200);
        t.owned("a waiting count, DROP USER", try during(&admin, .{ .quic = &c }, "MATCH (n:S) RETURN count(n)", &.{drop}), "28000");
        var final = false;
        while (!final) a.free(try writer.next(wid, &final));
    }
    try t.done();
}

test "COMMIT is refused when the user may no longer change the graph" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{});
    defer srv.deinit();
    errdefer |err| if (err == error.ServerExited) srv.printLog();
    var t = Tally{};
    var admin = try kit.adminQuic(&srv);
    defer admin.deinit();
    try must(&admin, "CREATE GRAPH big");
    try must(&admin, "CREATE USER rita SET PASSWORD '" ++ pw ++ "' ROLE readonly");
    var owner = (try kit.quicOn(&srv, util.defaultUsername(), util.defaultPassword(), "big", null)).?;
    defer owner.deinit();

    const End = struct { change: ?[]const u8, want: []const u8, kept: []const u8 };
    for ([_]End{
        .{ .change = "REVOKE WRITE ON GRAPH big FROM rita", .want = "error:42501", .kept = "0" },
        .{ .change = "REVOKE READ ON GRAPH big FROM rita", .want = "error:42501", .kept = "0" },
        .{ .change = null, .want = "ok", .kept = "1" },
    }) |end| {
        inline for (.{ "QUIC message", "QUIC statement", "gRPC message", "gRPC statement" }) |form| {
            const quic = comptime std.mem.startsWith(u8, form, "QUIC");
            if (quic or util.grpc_plaintext_served) {
                try must(&admin, "GRANT READ ON GRAPH big TO rita");
                try must(&admin, "GRANT WRITE ON GRAPH big TO rita");
                var c = if (quic) (try kit.quicOn(&srv, "rita", pw, "big", null)).? else (try kit.grpcOn(&srv, "rita", pw, "big")).?;
                defer c.deinit();
                const conn: Conn = if (quic) .{ .quic = &c } else .{ .grpc = &c };
                try must(&c, "START TRANSACTION");
                try must(&c, "CREATE (:Kept {k: 1})");
                if (end.change) |stmt| try must(&admin, stmt);
                const what = try std.fmt.allocPrint(a, "{s}, {s}", .{ form, end.change orelse "no change" });
                defer a.free(what);
                t.owned(what, if (comptime std.mem.endsWith(u8, form, "message")) try conn.commit() else try status(&c, "COMMIT"), end.want);
                t.owned("what it kept", try run(&owner, "MATCH (n:Kept) RETURN count(n)"), end.kept);
                try must(&owner, "MATCH (n:Kept) DELETE n");
            }
        }
    }
    try t.done();
}

test "M-4: a dropped or disabled user's open transaction is rolled back" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{});
    defer srv.deinit();
    errdefer |err| if (err == error.ServerExited) srv.printLog();
    var t = Tally{};
    var admin = try kit.adminQuic(&srv);
    defer admin.deinit();
    for ([_][]const u8{ "DROP USER rita", "ALTER USER rita DISABLE" }) |change| {
        inline for (.{ "QUIC", "gRPC" }) |transport| {
            const quic = comptime std.mem.eql(u8, transport, "QUIC");
            if (quic or util.grpc_plaintext_served) {
                try must(&admin, "DROP USER IF EXISTS rita");
                try must(&admin, "CREATE USER rita SET PASSWORD '" ++ pw ++ "' ROLE readwrite");
                try must(&admin, "CREATE GRAPH IF NOT EXISTS held");
                try must(&admin, "CREATE GRAPH kept");
                var gone = if (quic) (try kit.quicOn(&srv, "rita", pw, "held", null)).? else (try kit.grpcOn(&srv, "rita", pw, "held")).?;
                defer gone.deinit();
                var stays = if (quic) (try kit.quicOn(&srv, util.defaultUsername(), util.defaultPassword(), "kept", null)).? else (try kit.grpcOn(&srv, util.defaultUsername(), util.defaultPassword(), "kept")).?;
                defer stays.deinit();
                for ([_]@TypeOf(&gone){ &gone, &stays }) |c| {
                    try must(c, "START TRANSACTION");
                    try must(c, "CREATE (:Open {k: 1})");
                }
                t.owned(transport ++ ", a drop while the transaction is open", try status(&admin, "DROP GRAPH held"), "error:55006");
                try must(&admin, change);
                // The session sends nothing more; its transaction still ends.
                var dropped = try status(&admin, "DROP GRAPH held");
                const from = kit.nowMs();
                while (!std.mem.eql(u8, dropped, "ok") and kit.nowMs() - from < 10_000) {
                    a.free(dropped);
                    kit.sleepMs(100);
                    dropped = try status(&admin, "DROP GRAPH held");
                }
                t.owned(change, dropped, "ok");
                t.owned(transport ++ ", the user's next statement", try status(&gone, "RETURN 1"), "error:28000");
                // Another user's transaction is not touched.
                try must(&stays, "COMMIT");
                t.owned(transport ++ ", the other user's change", try run(&stays, "MATCH (n:Open) RETURN count(n)"), "1");
                try must(&admin, "DROP GRAPH kept");
                a.free(try status(&admin, "DROP GRAPH IF EXISTS held"));
            }
        }
    }
    try t.done();
}
