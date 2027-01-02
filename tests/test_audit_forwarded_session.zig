// Review of 2026-12-24: users a cluster peer forwards on one connection shared
// its session. A ReadOnly user read a graph their own HELLO and USE GRAPH were
// refused, because the peer was on it; one user read another's uncommitted
// node and rolled their transaction back; a parameter one set was there for
// the next.
//
// A real `geode serve`, a cluster of one, over QUIC and gRPC.
//
// CANARY: REQ=REQ-AUDIT-FORWARDED-IDENTITY; FEATURE="EnvelopeTrustGate"; ASPECT=ForwardedSessionPerUser; STATUS=TESTED; TEST=tests/test_audit_forwarded_session.zig; OWNER=security; UPDATED=2026-12-24
const std = @import("std");
const builtin = @import("builtin");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");
const geode = @import("geode");
const fixture = @import("audit_fle_server_fixture.zig");
const forwarded = @import("forwarded_fixture.zig");

const testing = std.testing;
const ServerState = geode.server_state.ServerState;
const Principal = geode.security.principal.Principal;
const a = testing.allocator;
const User = forwarded.User;
const Client = forwarded.Client;
const password = "A Passphrase For Fwd Sessions";

/// ReadOnly: may bind the default graph and no other.
const reader: User = .{ .name = "fwdreader" };
/// ReadWrite: may bind any graph.
const alice: User = .{ .name = "fwdalice", .role = "ReadWrite" };
const bob: User = .{ .name = "fwdbob", .role = "ReadWrite" };

fn on(user: User, graph: []const u8) User {
    var u = user;
    u.graph = graph;
    return u;
}

/// Rows of :Here: which graph a statement ran on.
const here = "MATCH (n:Here) RETURN n.k AS k";
const in_default = 1;
const in_other = 2;
const refused_graph = "42501";
const others_transaction = "25000";

const Fixture = struct {
    dir: scratch.ScratchDir,
    node: forwarded.Node,

    fn init(name: []const u8, env: []const []const u8) !Fixture {
        var dir = try scratch.ScratchDir.create(name);
        errdefer dir.remove();
        const data = try std.fs.path.join(a, &.{ dir.path(), "data" });
        defer a.free(data);
        var server = try fixture.Server.startWith(data, &.{});
        {
            errdefer server.stop();
            var admin = try server.as(util.defaultUsername(), util.defaultPassword());
            defer admin.deinit();
            for ([_][]const u8{
                "CREATE USER fwdreader SET PASSWORD '" ++ password ++ "' ROLE readonly",
                "CREATE USER fwdalice SET PASSWORD '" ++ password ++ "' ROLE readwrite",
                "CREATE USER fwdbob SET PASSWORD '" ++ password ++ "' ROLE readwrite",
                "CREATE (:Here {k: 1})",
                "CREATE GRAPH other",
                "USE GRAPH other",
                "CREATE (:Here {k: 2})",
                "CREATE (:Here {k: 3})",
            }) |q| try fixture.quicOk(&admin, q);
        }
        try server.stopClean();
        return .{ .dir = dir, .node = try forwarded.Node.start(data, env) };
    }

    fn deinit(self: *Fixture) void {
        self.node.stop();
        self.dir.remove();
    }
};

/// Wrong answers, counted, so one run shows them all.
const Checks = struct {
    lane: forwarded.Lane = .quic,
    wrong: usize = 0,

    fn says(self: *Checks, c: *Client, user: ?User, query: []const u8, code: []const u8) !void {
        var answer = try c.ask(query, user);
        defer answer.deinit();
        if (std.mem.eql(u8, answer.code(), code)) return;
        self.wrong += 1;
        std.debug.print("{t}, {s}: {s}: {s}, {d} rows; expected {s}\n", .{ self.lane, if (user) |u| u.name else "the peer", query, answer.code(), answer.rows(), code });
    }

    fn sees(self: *Checks, c: *Client, user: ?User, query: []const u8, rows: usize) !void {
        var answer = try c.ask(query, user);
        defer answer.deinit();
        if (answer.result.error_code == null and answer.rows() == rows) return;
        self.wrong += 1;
        std.debug.print("{t}, {s}: {s}: {s}, {d} rows; expected {d}\n", .{ self.lane, if (user) |u| u.name else "the peer", query, answer.code(), answer.rows(), rows });
    }

    /// A read right after a write in a cluster may be too early for it.
    fn comesToSee(self: *Checks, c: *Client, user: ?User, query: []const u8, rows: usize) !void {
        for (0..100) |_| {
            var answer = try c.ask(query, user);
            defer answer.deinit();
            if (answer.result.error_code == null and answer.rows() == rows) return;
            try std.testing.io.sleep(.fromMilliseconds(100), .awake);
        }
        return self.sees(c, user, query, rows);
    }

    /// The connection's own transaction message.
    fn frame(self: *Checks, c: *Client, comptime verb: Client.Verb, succeeds: bool) !void {
        const code = try c.txn(verb);
        if ((code == null) == succeeds) return;
        self.wrong += 1;
        std.debug.print("{t}, the peer's {t}: {s}; expected {s}\n", .{ self.lane, verb, code orelse "ok", if (succeeds) "ok" else "a refusal" });
    }

    fn page(self: *Checks, what: []const u8, got: Client.Page, want: Client.Page) void {
        if (std.mem.eql(u8, got.code, want.code) and got.rows == want.rows) return;
        self.wrong += 1;
        std.debug.print("{s}: {s}, {d} rows; expected {s}, {d}\n", .{ what, got.code, got.rows, want.code, want.rows });
    }

    fn done(self: *const Checks) !void {
        try testing.expectEqual(@as(usize, 0), self.wrong);
    }
};

test "a forwarded request runs only on a graph its user may bind" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try Fixture.init("audit-forwarded-graph", &.{});
    defer f.deinit();
    var checks: Checks = .{};
    for (forwarded.lanes) |lane| {
        checks.lane = lane;
        // The user's own login is refused the graph.
        {
            var own = try f.node.connect(lane);
            defer own.deinit();
            try testing.expect(try own.login(reader.name, password, null));
            try checks.says(&own, null, "USE GRAPH other", refused_graph);
        }
        var peer = try f.node.peer(lane, null);
        defer peer.deinit();
        try checks.says(&peer, null, "USE GRAPH other", "ok");
        try checks.sees(&peer, null, here, in_other);
        // The connection is on it: refused, never quietly on another.
        for ([_][]const u8{ here, "MATCH (n:Here) RETURN count(n) AS c", "USE GRAPH other", "CREATE (:Here {k: 9})" }) |q| {
            try checks.says(&peer, reader, q, refused_graph);
        }
        try checks.sees(&peer, on(reader, "default"), here, in_default);
        try checks.says(&peer, on(reader, "other"), here, refused_graph);
        // Whoever may not bind a graph does not learn whether it exists.
        try checks.says(&peer, on(reader, "nosuch"), here, refused_graph);
        try checks.says(&peer, on(alice, "nosuch"), here, "3F000");
        try checks.says(&peer, on(alice, "__geode_security"), here, refused_graph);
        // Each user keeps the graph they chose, and the peer its own.
        try checks.sees(&peer, alice, here, in_other);
        try checks.says(&peer, alice, "USE GRAPH default", "ok");
        try checks.sees(&peer, bob, here, in_other);
        try checks.sees(&peer, alice, here, in_default);
        try checks.sees(&peer, null, here, in_other);
        try checks.sees(&peer, on(alice, "other"), here, in_other);
    }
    try checks.done();
}

// Nothing reads a session parameter back over the wire (SESSION SET VALUE's
// documented limit), so this asks the handlers' own `ServerState`.
test "schema, time zone and parameters of one user are not there for another" {
    var state: ServerState = .{ .allocator = a, .exec_session = .init(a) };
    defer {
        state.forwarded.deinit(a);
        state.exec_session.?.deinit();
        state.session_config.?.deinit();
    }
    const Step = struct { user: ?[]const u8, sets: ?[]const u8 = null, has: ?[]const u8 };
    for ([_]Step{
        .{ .user = null, .sets = "peer", .has = null },
        .{ .user = "alice", .sets = "alice", .has = null },
        .{ .user = "bob", .has = null },
        .{ .user = "alice", .has = "alice" },
        .{ .user = null, .has = "peer" },
        .{ .user = "bob", .sets = "bob", .has = null },
        .{ .user = "alice", .has = "alice" },
        .{ .user = "bob", .has = "bob" },
    }) |step| {
        var principal: Principal = geode.distributed.principal_envelope.toPrincipal(&.{
            .user_id = null,
            .username = step.user,
            .roles = &.{"ReadOnly"},
            .custom_roles = &.{},
            .tenant_id = null,
            .active_graph = null,
            .auth_version = 0,
            .policy_version = 0,
            .source = .distributed_worker,
        });
        var acting = try geode.acting_identity.begin(&state, if (step.user != null) &principal else null);
        defer acting.end();
        const session = &state.exec_session.?;
        for ([_]?[]const u8{ session.parameters.get("mine"), session.schema, session.timezone }) |held| {
            if (step.has) |want| try testing.expectEqualStrings(want, held orelse "") else try testing.expectEqual(null, held);
        }
        if (step.sets) |value| {
            try session.setParameter("mine", value);
            try session.setSchema(value);
            try session.setTimeZone(value);
        }
    }
    state.resetResult();
}

test "an open transaction is its user's: nobody else on the connection reads, changes or ends it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try Fixture.init("audit-forwarded-txn", &.{});
    defer f.deinit();
    var checks: Checks = .{};
    inline for (forwarded.lanes) |lane| {
        const label = if (lane == .quic) "OpenQuic" else "OpenGrpc";
        checks.lane = lane;
        const rows = "MATCH (n:" ++ label ++ ") RETURN n.k AS k";
        const create = "CREATE (:" ++ label ++ " {k: 1})";
        var peer = try f.node.peer(lane, null);
        defer peer.deinit();
        try checks.comesToSee(&peer, null, here, in_default);

        try checks.says(&peer, alice, "START TRANSACTION", "ok");
        try checks.says(&peer, alice, create, "ok");
        for ([_]?User{ bob, reader, null }) |other| {
            for ([_][]const u8{ rows, create, "COMMIT", "ROLLBACK", "START TRANSACTION", "USE GRAPH default" }) |q| {
                try checks.says(&peer, other, q, others_transaction);
            }
        }
        try checks.frame(&peer, .Begin, false);
        try checks.frame(&peer, .Commit, false);
        try checks.frame(&peer, .Savepoint, false);
        try checks.frame(&peer, .RollbackTo, false);
        try checks.frame(&peer, .Rollback, false);
        // None of it touched it.
        try checks.comesToSee(&peer, alice, rows, 1);
        try checks.says(&peer, alice, "COMMIT", "ok");
        try checks.comesToSee(&peer, bob, rows, 1);

        // One a failure aborted is still theirs to end.
        try checks.says(&peer, alice, "START TRANSACTION", "ok");
        try checks.says(&peer, alice, create, "ok");
        {
            var failed = try peer.ask("RETURN 1 / 0 AS x", alice);
            defer failed.deinit();
            try testing.expect(failed.result.error_code != null);
        }
        try checks.says(&peer, bob, "ROLLBACK", others_transaction);
        try checks.frame(&peer, .Rollback, false);
        try checks.says(&peer, alice, rows, "25P02");
        try checks.says(&peer, alice, "ROLLBACK", "ok");
        try checks.says(&peer, bob, rows, "ok");

        // The peer's own, which no user it forwards may touch.
        try checks.frame(&peer, .Begin, true);
        try checks.says(&peer, null, create, "ok");
        for ([_][]const u8{ rows, "COMMIT", "ROLLBACK" }) |q| try checks.says(&peer, alice, q, others_transaction);
        try checks.frame(&peer, .Savepoint, true);
        try checks.frame(&peer, .Rollback, true);
        try checks.says(&peer, alice, rows, "ok");
    }
    try checks.done();
}

test "a page is neither read from nor lost to another's transaction" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // A scan's pages wait for a PULL.
    var f = try Fixture.init("audit-forwarded-page", &.{"GEODE_INLINE_RESULTS=0"});
    defer f.deinit();
    var checks: Checks = .{};
    var peer = try f.node.peer(.quic, null);
    defer peer.deinit();
    try checks.says(&peer, null, "USE GRAPH other", "ok");
    const ok_row: Client.Page = .{ .code = "ok", .rows = 1 };

    // Alice's result, then the peer's transaction.
    checks.page("alice's statement", .{ .code = try peer.begin(here, alice), .rows = 0 }, .{ .code = "ok", .rows = 0 });
    checks.page("its first page", try peer.pull(1), ok_row);
    try checks.frame(&peer, .Begin, true);
    checks.page("a page within the peer's transaction", try peer.pull(1), .{ .code = others_transaction, .rows = 0 });
    try checks.frame(&peer, .Rollback, true);
    checks.page("the same page after it", try peer.pull(1), ok_row);

    // A refused statement of Bob's takes nothing from Alice's result.
    try checks.says(&peer, alice, "START TRANSACTION", "ok");
    checks.page("alice's second statement", .{ .code = try peer.begin(here, alice), .rows = 0 }, .{ .code = "ok", .rows = 0 });
    checks.page("bob's statement", .{ .code = try peer.begin(here, bob), .rows = 0 }, .{ .code = others_transaction, .rows = 0 });
    checks.page("alice's first page", try peer.pull(1), ok_row);
    checks.page("alice's second page", try peer.pull(1), ok_row);
    try checks.says(&peer, alice, "COMMIT", "ok");
    try checks.done();
}

test "a login as somebody else on a stream starts over" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir = try scratch.ScratchDir.create("audit-forwarded-relogin");
    defer dir.remove();
    const data = try std.fs.path.join(a, &.{ dir.path(), "data" });
    defer a.free(data);
    var server = try fixture.Server.startWith(data, &.{});
    defer server.stop();
    var checks: Checks = .{};
    var c: Client = .{ .quic = try server.as(util.defaultUsername(), util.defaultPassword()) };
    defer c.deinit();
    const open = "MATCH (n:Relogin) RETURN n.k AS k";
    try checks.says(&c, null, "CREATE USER fwdreader SET PASSWORD '" ++ password ++ "' ROLE readonly", "ok");
    try checks.says(&c, null, "CREATE (:Here {k: 1})", "ok");
    try checks.says(&c, null, "CREATE GRAPH other", "ok");
    try checks.says(&c, null, "USE GRAPH other", "ok");
    try checks.frame(&c, .Begin, true);
    try checks.says(&c, null, "CREATE (:Relogin {k: 1})", "ok");
    try testing.expect(try c.login("fwdreader", password, null));
    try checks.frame(&c, .Commit, false);
    try checks.sees(&c, null, here, in_default);
    var other: Client = .{ .quic = try server.as(util.defaultUsername(), util.defaultPassword()) };
    defer other.deinit();
    try checks.says(&other, null, "USE GRAPH other", "ok");
    try checks.sees(&other, null, open, 0);
    try checks.says(&other, null, "CREATE (:Here {k: 2})", "ok");
    try checks.says(&other, null, "CREATE (:Here {k: 3})", "ok");

    // One whose login was ended by a change to their user is somebody else
    // too: nobody is logged in when the next login comes.
    try checks.says(&other, null, "CREATE USER fwdalice SET PASSWORD '" ++ password ++ "' ROLE readwrite", "ok");
    for ([_]User{ reader, alice }) |next| {
        var stale: Client = .{ .quic = try server.as(alice.name, password) };
        defer stale.deinit();
        try checks.says(&stale, null, "USE GRAPH other", "ok");
        try checks.sees(&stale, null, here, in_other);
        try checks.says(&other, null, "ALTER USER fwdalice DISABLE", "ok");
        try checks.says(&stale, null, here, "28000");
        try checks.says(&other, null, "ALTER USER fwdalice ENABLE", "ok");
        try testing.expect(try stale.login(next.name, password, null));
        try checks.sees(&stale, null, here, in_default);
    }
    try checks.done();

    var state: ServerState = .{ .allocator = a, .exec_session = .init(a), .authenticated_user = "fwdalice" };
    defer state.exec_session.?.deinit();
    try state.exec_session.?.setParameter("mine", "1");
    state.startOverFor("fwdalice");
    try testing.expectEqual(1, state.exec_session.?.parameters.count());
    state.startOverFor("fwdbob");
    try testing.expectEqual(0, state.exec_session.?.parameters.count());
}
