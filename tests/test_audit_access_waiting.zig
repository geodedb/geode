//! Audit 2026-12-22, access control, the third security review (C-1, I-1),
//! against real `geode serve` processes on QUIC and gRPC: a request that
//! waited for a graph's lock is asked again before it changes anything. Its
//! user was dropped, refused or created anew meanwhile; the statement, the
//! COMMIT or the account change ran all the same.
//!
//! CANARY: REQ=REQ-AUDIT-C-1-CHECK-AFTER-WAIT; FEATURE="StatementAuthorization"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_access_waiting.zig; OWNER=security; UPDATED=2026-12-23
const std = @import("std");
const kit = @import("audit_access_harness.zig");

const util = kit.util;
const a = kit.a;
const pw = kit.pw;
const pw2 = kit.pw2;
const Conn = kit.Conn;
const Tally = kit.Tally;
const Server = kit.Server;
const must = kit.must;
const run = kit.run;
const status = kit.status;

/// Holds graph `big`'s write lock for seconds (see `slowly`).
const slow_write = "MATCH (x:S), (y:S) WHERE x.k + y.k = 0 CREATE (m:Held {k: 1}) RETURN m.k";

/// Grow `big` until `slow_write` takes `ms`.
fn slowly(owner: *util.QuicProtoClient, ms: i64) !void {
    var nodes: usize = 0;
    var took: i64 = 0;
    while (took < ms) {
        const more = if (nodes == 0) 200 else nodes / 2;
        const q = try std.fmt.allocPrint(a, "FOR x IN range({d}, {d}) CREATE (:S {{k: x}})", .{ nodes, nodes + more - 1 });
        defer a.free(q);
        try must(owner, q);
        nodes += more;
        if (nodes > 30_000) return error.QueryTooFast;
        const from = kit.nowMs();
        try must(owner, slow_write);
        took = kit.nowMs() - from;
    }
}

const Loss = enum { none, dropped, anew, write_revoked };

const Case = struct {
    user: []const u8,
    /// What waits; null: the COMMIT message.
    waits: ?[]const u8,
    /// Run in a transaction opened before the wait.
    before: ?[]const u8 = null,
    loss: Loss,
    want: []const u8,
    role: []const u8 = "readwrite",
};

const cases = [_]Case{
    .{ .user = "stays", .waits = "CREATE (:Fine {k: 0})", .loss = .none, .want = "ok" },
    .{ .user = "creates", .waits = "CREATE (:Kept {k: 1})", .loss = .dropped, .want = "28000" },
    .{ .user = "merges", .waits = "MERGE (:Kept {k: 2})", .loss = .dropped, .want = "28000" },
    .{ .user = "batches", .waits = "/*+BATCH*/ MERGE (:Kept {k: 3}); MERGE (:Kept {k: 4})", .loss = .dropped, .want = "28000" },
    .{ .user = "links", .waits = "MATCH (x:P {k: 1}), (y:P {k: 2}) CREATE (x)-[:KEPT]->(y)", .loss = .dropped, .want = "28000" },
    .{ .user = "general", .waits = "CREATE (n:Kept {k: 5}) RETURN n.k", .loss = .dropped, .want = "28000" },
    .{ .user = "revoked", .waits = "CREATE (n:Kept {k: 6}) RETURN n.k", .loss = .write_revoked, .want = "42501" },
    .{ .user = "revokedfast", .waits = "CREATE (:Kept {k: 7})", .loss = .write_revoked, .want = "42501" },
    .{ .user = "anew", .waits = "CREATE (:Kept {k: 8})", .loss = .anew, .want = "28000" },
    .{ .user = "commits", .waits = null, .before = "CREATE (:Kept {k: 9})", .loss = .dropped, .want = "error:28000" },
    .{ .user = "commitstmt", .waits = "COMMIT", .before = "CREATE (:Kept {k: 10})", .loss = .dropped, .want = "28000" },
    .{ .user = "commitanew", .waits = null, .before = "CREATE (:Kept {k: 11})", .loss = .anew, .want = "error:28000" },
    .{ .user = "commitrevoked", .waits = null, .before = "CREATE (:Kept {k: 12})", .loss = .write_revoked, .want = "error:42501" },
    .{ .user = "commitstmtrevoked", .waits = "COMMIT", .before = "CREATE (:Kept {k: 13})", .loss = .write_revoked, .want = "42501" },
    .{ .user = "admincreates", .waits = "CREATE USER backdoor SET PASSWORD '" ++ pw2 ++ "' ROLE admin", .loss = .dropped, .want = "28000", .role = "admin" },
    .{ .user = "adminpolicy", .waits = "CREATE POLICY backdoor ON GRAPH big FOR WRITE USING (true)", .loss = .dropped, .want = "28000", .role = "admin" },
    .{ .user = "admindenies", .waits = "CALL geode.rls.add_deny_policy('big', 'S', 'backdoor')", .loss = .dropped, .want = "28000", .role = "admin" },
    .{ .user = "admintenant", .waits = "CALL geode.tenant.create('backdoor')", .loss = .dropped, .want = "28000", .role = "admin" },
};

/// One admin statement for `case`, formatted.
fn admin1(admin: *util.QuicProtoClient, comptime fmt: []const u8, args: anytype) !void {
    const q = try std.fmt.allocPrint(a, fmt, args);
    defer a.free(q);
    try must(admin, q);
}

fn makeUser(admin: *util.QuicProtoClient, case: Case) !void {
    // A role without WRITE, so that the grant is what the revoke takes.
    const role = if (case.loss == .write_revoked) "readonly" else case.role;
    try admin1(admin, "CREATE USER {s} SET PASSWORD '" ++ pw ++ "' ROLE {s}", .{ case.user, role });
    if (case.loss == .write_revoked) {
        try admin1(admin, "GRANT READ ON GRAPH big TO {s}", .{case.user});
        try admin1(admin, "GRANT WRITE ON GRAPH big TO {s}", .{case.user});
    }
}

fn waiting(t: *Tally, srv: *Server, comptime transport: []const u8, some: []const Case) !void {
    const by_grpc = comptime std.mem.eql(u8, transport, "gRPC");
    const Client = if (by_grpc) util.GrpcProtoClient else util.QuicProtoClient;
    var admin = try kit.adminQuic(srv);
    defer admin.deinit();
    var owner = (try kit.quicOn(srv, util.defaultUsername(), util.defaultPassword(), "big", null)).?;
    defer owner.deinit();

    const clients = try a.alloc(Client, some.len);
    defer a.free(clients);
    var open: usize = 0;
    defer for (clients[0..open]) |*c| c.deinit();
    for (some) |case| {
        try makeUser(&admin, case);
        clients[open] = if (by_grpc) (try kit.grpcOn(srv, case.user, pw, "big")) orelse return else (try kit.quicOn(srv, case.user, pw, "big", null)).?;
        open += 1;
        if (case.before) |q| {
            try must(&clients[open - 1], "START TRANSACTION");
            try must(&clients[open - 1], q);
        }
    }

    const sids = try a.alloc(u31, some.len);
    defer a.free(sids);
    const from = kit.nowMs();
    const slow = Conn{ .quic = &owner };
    _ = try slow.execute(slow_write);
    kit.sleepMs(300);
    for (some, clients, sids) |case, *c, *sid| {
        const conn = if (by_grpc) Conn{ .grpc = c } else Conn{ .quic = c };
        sid.* = if (case.waits) |q| try conn.execute(q) else try conn.sendCommit();
    }
    kit.sleepMs(500);
    for (some) |case| switch (case.loss) {
        .none => {},
        .dropped => try admin1(&admin, "DROP USER {s}", .{case.user}),
        .anew => {
            try admin1(&admin, "DROP USER {s}", .{case.user});
            try makeUser(&admin, case);
        },
        .write_revoked => try admin1(&admin, "REVOKE WRITE ON GRAPH big FROM {s}", .{case.user}),
    };
    const lost = kit.nowMs() - from;
    t.owned(transport ++ ", the slow write", try slow.outcome(0), "ok");
    const held = kit.nowMs() - from;
    // Else the statements did not wait past the loss, and show nothing.
    if (held < lost + 200) {
        std.debug.print("the lock was held {d} ms, access went after {d} ms\n", .{ held, lost });
        return error.LockNotHeldLongEnough;
    }
    for (some, clients, sids) |case, *c, sid| {
        const conn = if (by_grpc) Conn{ .grpc = c } else Conn{ .quic = c };
        const got = if (case.waits == null) try conn.committed(sid) else try conn.outcome(sid);
        var name: [128]u8 = undefined;
        t.owned(try std.fmt.bufPrint(&name, "{s}, {s}", .{ transport, case.user }), got, case.want);
    }
    t.owned(transport ++ ", nodes stored by users without access", try run(&owner, "MATCH (n:Kept) RETURN count(n)"), "0");
    t.owned(transport ++ ", edges stored by users without access", try run(&owner, "MATCH (:P)-[r:KEPT]->(:P) RETURN count(r)"), "0");
    t.owned(transport ++ ", the node of the user that stays", try run(&owner, "MATCH (n:Fine) RETURN count(n)"), "1");
    if (try kit.quicAs(srv, "backdoor", pw2, null)) |conn| {
        var c = conn;
        c.deinit();
        t.expect("a dropped administrator's new user", "logs in", "refused");
    }
    for ([_][]const u8{ "CALL geode.auth.policy_list()", "CALL geode.rls.list_deny_policies()", "CALL geode.tenant.list()" }) |query| {
        var r = try admin.executeAndCollect(a, query, util.emptyParams(), 100);
        defer r.deinit(a);
        if (r.error_code) |code| t.expect(transport ++ ", " ++ "a list the administrator reads", code, "rows");
        for (r.rows) |row| for (row) |v| {
            const text = try kit.cell(v);
            defer a.free(text);
            if (std.mem.eql(u8, text, "backdoor")) t.expect(query, "what a dropped administrator made", "nothing of it");
        };
    }
}

fn prepare(srv: *Server) !void {
    var admin = try kit.adminQuic(srv);
    defer admin.deinit();
    try must(&admin, "CREATE GRAPH big");
    var owner = (try kit.quicOn(srv, util.defaultUsername(), util.defaultPassword(), "big", null)).?;
    defer owner.deinit();
    try must(&owner, "CREATE (:P {k: 1})");
    try must(&owner, "CREATE (:P {k: 2})");
    try slowly(&owner, 9_000);
}

test "C-1, I-1: a request that waited for the graph is asked again (QUIC)" {
    var srv = try Server.start(.{ .args = &.{ "--persist-interval", "3600000" } });
    defer srv.deinit();
    errdefer srv.printLog();
    try prepare(&srv);
    var t = Tally{};
    try waiting(&t, &srv, "QUIC", &cases);
    try t.done();
}

test "C-1, I-1: a request that waited for the graph is asked again (gRPC)" {
    if (!util.grpc_plaintext_served) return;
    var srv = try Server.start(.{ .args = &.{ "--persist-interval", "3600000" } });
    defer srv.deinit();
    errdefer srv.printLog();
    try prepare(&srv);
    var t = Tally{};
    try waiting(&t, &srv, "gRPC", &cases);
    try t.done();
}

test "C-1: the fast paths without group commit" {
    var srv = try Server.start(.{ .args = &.{ "--persist-interval", "3600000" }, .env = &.{"GEODE_GROUP_COMMIT=0"} });
    defer srv.deinit();
    errdefer srv.printLog();
    try prepare(&srv);
    var t = Tally{};
    try waiting(&t, &srv, "QUIC", cases[0..9]);
    try t.done();
}

test "C-1: a statement over gRPC waits for a graph as long as over QUIC" {
    if (!util.grpc_plaintext_served) return;
    var srv = try Server.start(.{ .args = &.{ "--persist-interval", "3600000" }, .env = &.{"GEODE_GRAPH_WRITE_LOCK_TIMEOUT_MS=1000"} });
    defer srv.deinit();
    errdefer srv.printLog();
    try prepare(&srv);
    var owner = (try kit.quicOn(&srv, util.defaultUsername(), util.defaultPassword(), "big", null)).?;
    defer owner.deinit();
    var other = (try kit.grpcOn(&srv, util.defaultUsername(), util.defaultPassword(), "big")).?;
    defer other.deinit();
    const slow = Conn{ .quic = &owner };
    _ = try slow.execute(slow_write);
    kit.sleepMs(300);
    var t = Tally{};
    t.owned("a write over gRPC past the limit", try status(&other, "CREATE (n:Kept {k: 1}) RETURN n.k"), "error:40001");
    t.owned("the slow write", try slow.outcome(0), "ok");
    t.owned("a write over gRPC afterwards", try status(&other, "CREATE (n:Kept {k: 1}) RETURN n.k"), "ok");
    try t.done();
}
