// Review of 2026-12-24, last round: what a connection keeps of the users a
// peer forwards on it had no end. A transaction one of them abandoned blocked
// the others for good (QUIC) or took the peer's session with it (gRPC), and
// did not even count as idle while they were being refused; a user disabled or
// dropped on the server went on reading in theirs; and 20,000 users who had
// each set a time zone were all kept.
//
// Real `geode serve` processes that know the cluster token but stand alone, so
// that users can be changed, over QUIC and gRPC.
//
// CANARY: REQ=REQ-AUDIT-FORWARDED-IDENTITY; FEATURE="EnvelopeTrustGate"; ASPECT=ForwardedStateBounded; STATUS=TESTED; TEST=tests/test_audit_forwarded_limits.zig; OWNER=security; UPDATED=2026-12-24
const std = @import("std");
const builtin = @import("builtin");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");
const geode = @import("geode");
const fixture = @import("audit_fle_server_fixture.zig");
const forwarded = @import("forwarded_fixture.zig");

const testing = std.testing;
const acting_identity = geode.acting_identity;
const ServerState = geode.server_state.ServerState;
const Principal = geode.security.principal.Principal;
const a = testing.allocator;
const User = forwarded.User;
const Client = forwarded.Client;
const password = "A Passphrase For Fwd Limits";

const bob: User = .{ .name = "limbob", .role = "ReadWrite" };

const here = "MATCH (n:Here) RETURN n.k AS k";
const in_default = 1;
const in_other = 2;
const others_transaction = "25000";
const refused = "28000";

fn sleepMs(ms: i64) !void {
    try testing.io.sleep(.fromMilliseconds(ms), .awake);
}

const Fixture = struct {
    dir: scratch.ScratchDir,
    node: forwarded.Node,
    runs: bool = true,

    /// Kill it, and start it again on its data.
    fn restart(self: *Fixture) !void {
        const data = try std.fs.path.join(a, &.{ self.dir.path(), "data" });
        defer a.free(data);
        self.node.stop();
        self.runs = false;
        self.node = try forwarded.Node.startAlone(data, &.{}, &.{});
        self.runs = true;
    }

    fn init(name: []const u8, args: []const []const u8, env: []const []const u8) !Fixture {
        var dir = try scratch.ScratchDir.create(name);
        errdefer dir.remove();
        const data = try std.fs.path.join(a, &.{ dir.path(), "data" });
        defer a.free(data);
        var node = try forwarded.Node.startAlone(data, args, env);
        errdefer node.stop();
        var c = try admin(&node);
        defer c.deinit();
        for ([_][]const u8{
            "CREATE (:Here {k: 1})",
            "CREATE GRAPH other",
            "USE GRAPH other",
            "CREATE (:Here {k: 2})",
            "CREATE (:Here {k: 3})",
        }) |q| try fixture.quicOk(&c.quic, q);
        return .{ .dir = dir, .node = node };
    }

    fn admin(node: *const forwarded.Node) !Client {
        var c = try node.connect(.quic);
        errdefer c.deinit();
        if (!try c.login(util.defaultUsername(), util.defaultPassword(), null)) return error.HelloRefused;
        return c;
    }

    fn deinit(self: *Fixture) void {
        if (self.runs) self.node.stop();
        self.dir.remove();
    }
};

/// Wrong answers, counted, so one run shows them all.
const Checks = struct {
    about: []const u8 = "",
    lane: forwarded.Lane = .quic,
    wrong: usize = 0,

    fn note(self: *Checks, user: ?User, query: []const u8, answer: *const forwarded.Answer, comptime want: []const u8, args: anytype) void {
        self.wrong += 1;
        std.debug.print("{s} {t}, {s}: {s}: {s}, {d} rows; expected " ++ want ++ "\n", .{ self.about, self.lane, if (user) |u| u.name else "the peer", query, answer.code(), answer.rows() } ++ args);
    }

    fn says(self: *Checks, c: *Client, user: ?User, query: []const u8, code: []const u8) !void {
        var answer = try c.ask(query, user);
        defer answer.deinit();
        if (!std.mem.eql(u8, answer.code(), code)) self.note(user, query, &answer, "{s}", .{code});
    }

    fn sees(self: *Checks, c: *Client, user: ?User, query: []const u8, rows: usize) !void {
        var answer = try c.ask(query, user);
        defer answer.deinit();
        if (answer.result.error_code != null or answer.rows() != rows) self.note(user, query, &answer, "{d}", .{rows});
    }

    /// `user` asks again and again: refused for another's transaction first,
    /// then, within `limit_ms`, answered.
    fn getsIn(self: *Checks, c: *Client, user: User, limit_ms: usize) !void {
        const step_ms = 100;
        var refusals: usize = 0;
        while (true) : (refusals += 1) {
            var answer = try c.ask("RETURN 1 AS x", user);
            defer answer.deinit();
            if (std.mem.eql(u8, answer.code(), others_transaction) and refusals * step_ms < limit_ms) {
                try sleepMs(step_ms);
                continue;
            }
            if (answer.result.error_code != null or refusals == 0) self.note(user, "RETURN 1, again and again", &answer, "25000, then ok within {d} ms", .{limit_ms});
            return;
        }
    }

    /// `user`'s transaction was undone: 25P02 until COMMIT, which fails.
    fn toldOfLoss(self: *Checks, c: *Client, user: User, change: []const u8) !void {
        try self.says(c, user, change, "25P02");
        try self.says(c, user, "COMMIT", "40000");
    }

    fn frame(self: *Checks, c: *Client, comptime verb: Client.Verb, succeeds: bool) !void {
        const code = try c.txn(verb);
        if ((code == null) == succeeds) return;
        self.wrong += 1;
        std.debug.print("{s} {t}, the peer's {t}: {s}; expected {s}\n", .{ self.about, self.lane, verb, code orelse "ok", if (succeeds) "ok" else "a refusal" });
    }

    fn done(self: *const Checks) !void {
        try testing.expectEqual(@as(usize, 0), self.wrong);
    }
};

test "a time limit ends the transaction one user left, and no more" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const alice: User = .{ .name = "limalice", .role = "ReadWrite" };
    const disabled: User = .{ .name = "limdisabled", .role = "ReadWrite" };
    const limit_ms = 2500;
    var checks: Checks = .{};
    for ([_][]const u8{ "--idle-in-transaction-timeout", "--transaction-timeout" }) |limit| {
        checks.about = limit;
        var f = try Fixture.init("audit-forwarded-limit", &.{ limit, std.fmt.comptimePrint("{d}", .{limit_ms}) }, &.{});
        defer f.deinit();
        var admin = try Fixture.admin(&f.node);
        defer admin.deinit();
        try checks.says(&admin, null, "CREATE USER limdisabled SET PASSWORD '" ++ password ++ "' ROLE readwrite", "ok");
        try checks.says(&admin, null, "ALTER USER limdisabled DISABLE", "ok");
        inline for (forwarded.lanes) |lane| {
            const label = if (lane == .quic) "LeftQuic" else "LeftGrpc";
            const rows = "MATCH (n:" ++ label ++ ") RETURN n.k AS k";
            const create = "CREATE (:" ++ label ++ " {k: 1})";
            checks.lane = lane;
            var peer = try f.node.peer(lane, null);
            defer peer.deinit();
            try checks.says(&peer, null, "USE GRAPH other", "ok");
            try checks.says(&peer, bob, "USE GRAPH default", "ok");

            // Nobody asks until it is over.
            try checks.says(&peer, alice, "START TRANSACTION", "ok");
            try checks.says(&peer, alice, create, "ok");
            try sleepMs(2 * limit_ms);
            try checks.sees(&peer, bob, here, in_default);
            // The peer's session is as it was.
            try checks.sees(&peer, null, here, in_other);
            try checks.sees(&peer, null, rows, 0);
            try checks.frame(&peer, .Begin, true);
            try checks.frame(&peer, .Rollback, true);
            // Its owner is told, and nothing of theirs runs until they end it.
            for ([_][]const u8{ create, "RETURN 1 AS x", "START TRANSACTION" }) |q| try checks.says(&peer, alice, q, "25P02");
            // They hold up nobody meanwhile.
            try checks.sees(&peer, bob, here, in_default);
            try checks.says(&peer, alice, "COMMIT", "40000");
            try checks.sees(&peer, alice, rows, 0);

            // Others who are refused meanwhile do not keep it alive.
            try checks.says(&peer, alice, "START TRANSACTION", "ok");
            try checks.says(&peer, alice, create, "ok");
            try checks.getsIn(&peer, bob, 2 * limit_ms);
            try checks.says(&peer, alice, create, "25P02");
            try checks.says(&peer, alice, "ROLLBACK", "ok");
            try checks.sees(&peer, alice, rows, 0);

            // Nor does one a failure aborted stay for good.
            try checks.says(&peer, alice, "START TRANSACTION", "ok");
            try checks.says(&peer, alice, "RETURN 1 / 0 AS x", "22012");
            try checks.getsIn(&peer, bob, 2 * limit_ms);
            try checks.says(&peer, alice, create, "25P02");
            try checks.says(&peer, alice, "ROLLBACK", "ok");
            try checks.says(&peer, alice, create, "ok");
            try checks.sees(&peer, alice, rows, 1);

            // The peer's own, while requests on its connection are refused,
            // whatever the reason. gRPC closes the session with it.
            for ([_]?User{ bob, disabled, null }) |other| {
                var own = try f.node.peer(lane, null);
                defer own.deinit();
                try checks.frame(&own, .Begin, true);
                try checks.says(&own, null, create, "ok");
                for (0..2 * limit_ms / 100) |_| {
                    var answer = if (other) |u| try own.ask("RETURN 1 AS x", u) else try own.askSealed("RETURN 1 AS x", "damaged");
                    defer answer.deinit();
                    if (answer.result.error_code == null) checks.note(other, "RETURN 1", &answer, "a refusal", .{});
                    try sleepMs(100);
                }
                try checks.frame(&own, .Commit, false);
            }
        }
    }
    try checks.done();
}

test "a user disabled or dropped here is refused, and a new one of the name inherits nothing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try Fixture.init("audit-forwarded-account", &.{}, &.{});
    defer f.deinit();
    var admin = try Fixture.admin(&f.node);
    defer admin.deinit();
    var checks: Checks = .{};
    inline for (forwarded.lanes) |lane| {
        checks.lane = lane;
        const name = if (lane == .quic) "limquic" else "limgrpc";
        const alice: User = .{ .name = name, .role = "ReadWrite" };
        const make = "CREATE USER " ++ name ++ " SET PASSWORD '" ++ password ++ "' ROLE readwrite";
        const label = if (lane == .quic) "GoneQuic" else "GoneGrpc";
        const rows = "MATCH (n:" ++ label ++ ") RETURN n.k AS k";
        const open = [_][]const u8{ "USE GRAPH other", "START TRANSACTION", "CREATE (:" ++ label ++ " {k: 1})" };
        var peer = try f.node.peer(lane, null);
        defer peer.deinit();
        var watcher = try f.node.peer(lane, null);
        defer watcher.deinit();
        try checks.says(&watcher, null, "USE GRAPH other", "ok");
        try checks.says(&admin, null, make, "ok");

        checks.about = "disabled:";
        for (open) |q| try checks.says(&peer, alice, q, "ok");
        try checks.says(&admin, null, "ALTER USER " ++ name ++ " DISABLE", "ok");
        for ([_][]const u8{ rows, "COMMIT", "ROLLBACK", here }) |q| try checks.says(&peer, alice, q, refused);
        try checks.sees(&peer, bob, here, in_default);
        try checks.sees(&watcher, null, rows, 0);
        try checks.says(&admin, null, "ALTER USER " ++ name ++ " ENABLE", "ok");
        // The same account goes on: it is told what it lost, and nothing else
        // of its session is gone.
        try checks.toldOfLoss(&peer, alice, "CREATE (:" ++ label ++ " {k: 2})");
        try checks.sees(&peer, alice, here, in_other);

        // They need not ask: their transaction is in nobody's way.
        checks.about = "disabled, silent:";
        for (open) |q| try checks.says(&peer, alice, q, "ok");
        try checks.says(&admin, null, "ALTER USER " ++ name ++ " DISABLE", "ok");
        try sleepMs(2000);
        try checks.frame(&peer, .Begin, true);
        try checks.frame(&peer, .Rollback, true);
        try checks.says(&admin, null, "ALTER USER " ++ name ++ " ENABLE", "ok");
        try checks.toldOfLoss(&peer, alice, "CREATE (:" ++ label ++ " {k: 2})");
        try checks.sees(&watcher, null, rows, 0);

        checks.about = "dropped:";
        for (open) |q| try checks.says(&peer, alice, q, "ok");
        try checks.says(&admin, null, "DROP USER " ++ name, "ok");
        for ([_][]const u8{ rows, "COMMIT", here }) |q| try checks.says(&peer, alice, q, refused);
        // On a connection that never saw them, too.
        try checks.says(&watcher, alice, here, refused);
        try checks.sees(&watcher, null, rows, 0);

        checks.about = "made again:";
        try checks.says(&admin, null, make, "ok");
        for (open) |q| try checks.says(&peer, alice, q, "ok");
        try checks.says(&admin, null, "DROP USER " ++ name, "ok");
        try checks.says(&admin, null, make, "ok");
        try checks.sees(&peer, alice, here, in_default);
        try checks.sees(&watcher, null, rows, 0);
        try checks.says(&peer, alice, "START TRANSACTION", "ok");
        try checks.says(&peer, alice, "ROLLBACK", "ok");

        // Lost while disabled, then dropped and made again: nothing of it is
        // the new user's, not even that a transaction was lost.
        checks.about = "disabled, dropped, made again:";
        for (open) |q| try checks.says(&peer, alice, q, "ok");
        try checks.says(&admin, null, "ALTER USER " ++ name ++ " DISABLE", "ok");
        try checks.says(&peer, alice, rows, refused);
        try checks.says(&admin, null, "DROP USER " ++ name, "ok");
        try checks.says(&admin, null, make, "ok");
        try checks.sees(&peer, alice, here, in_default);

        // First made here in the middle of a transaction: the user goes on.
        checks.about = "made here in the middle:";
        const late: User = .{ .name = name ++ "late", .role = "ReadWrite" };
        for (open) |q| try checks.says(&peer, late, q, "ok");
        try checks.says(&admin, null, "CREATE USER " ++ name ++ "late SET PASSWORD '" ++ password ++ "' ROLE readwrite", "ok");
        try sleepMs(1000);
        try checks.sees(&peer, late, rows, 1);
        // With the rights of now, not of before: the role is the envelope's of
        // each request, the grants are this server's.
        const now: User = .{ .name = late.name, .role = "ReadOnly" };
        try checks.says(&admin, null, "GRANT READ ON GRAPH other TO " ++ name ++ "late", "ok");
        try checks.sees(&peer, now, rows, 1);
        try checks.says(&peer, now, "CREATE (:" ++ label ++ " {k: 3})", "42501");
        try checks.says(&peer, now, "ROLLBACK", "ok");
        try checks.sees(&watcher, null, rows, 0);
        // Without the grant their role may not bind the graph: it is over.
        for (open) |q| try checks.says(&peer, late, q, "ok");
        try checks.says(&admin, null, "REVOKE READ ON GRAPH other FROM " ++ name ++ "late", "ok");
        try checks.says(&peer, now, rows, "42501");
        try checks.sees(&watcher, null, rows, 0);
        try checks.toldOfLoss(&peer, now, rows);

        // One this server never knew is whom the peer says.
        checks.about = "unknown:";
        try checks.sees(&peer, .{ .name = "limnobody" }, here, in_default);
    }
    try checks.done();
}

test "nor do they get the rest of a result" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // A scan's pages wait for a PULL.
    var f = try Fixture.init("audit-forwarded-account-page", &.{}, &.{"GEODE_INLINE_RESULTS=0"});
    defer f.deinit();
    var admin = try Fixture.admin(&f.node);
    defer admin.deinit();
    var checks: Checks = .{};
    const alice: User = .{ .name = "limalice", .role = "ReadWrite", .graph = "other" };
    try checks.says(&admin, null, "CREATE USER limalice SET PASSWORD '" ++ password ++ "' ROLE readwrite", "ok");
    var peer = try f.node.peer(.quic, null);
    defer peer.deinit();
    try testing.expectEqualStrings("ok", try peer.begin(here, alice));
    const first = try peer.pull(1);
    try testing.expectEqualStrings("ok", first.code);
    try testing.expectEqual(1, first.rows);
    try checks.says(&admin, null, "ALTER USER limalice DISABLE", "ok");
    const second = try peer.pull(1);
    try testing.expectEqualStrings(refused, second.code);
    try testing.expectEqual(0, second.rows);
    try checks.done();
}

test "nor the rest of one once they may not bind the graph their transaction changed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try Fixture.init("audit-forwarded-grant-page", &.{}, &.{"GEODE_INLINE_RESULTS=0"});
    defer f.deinit();
    var admin = try Fixture.admin(&f.node);
    defer admin.deinit();
    var checks: Checks = .{};
    const there: User = .{ .name = "limpage", .graph = "other" };
    const elsewhere: User = .{ .name = "limpage", .graph = "default" };
    try checks.says(&admin, null, "CREATE USER limpage SET PASSWORD '" ++ password ++ "' ROLE readonly", "ok");
    try checks.says(&admin, null, "USE GRAPH other", "ok");
    var peer = try f.node.peer(.quic, null);
    defer peer.deinit();
    // The result of either graph: the transaction is what they lose.
    for ([_]User{ there, elsewhere }) |reads| {
        try checks.says(&admin, null, "GRANT ALL ON GRAPH other TO limpage", "ok");
        for ([_][]const u8{ "START TRANSACTION", "CREATE (:Paged {k: 1})" }) |q| try checks.says(&peer, there, q, "ok");
        try testing.expectEqualStrings("ok", try peer.begin(here, reads));
        try checks.says(&admin, null, "REVOKE ALL ON GRAPH other FROM limpage", "ok");
        const page = try peer.pull(1);
        try testing.expectEqualStrings("42501", page.code);
        try testing.expectEqual(0, page.rows);
        try checks.says(&admin, null, "CREATE (:Free {k: 1})", "ok");
        try testing.expectEqualStrings("25P02", (try peer.pull(1)).code);
        try checks.says(&peer, elsewhere, "COMMIT", "40000");
        try testing.expectEqualStrings("ok", try admin.begin("MATCH (n:Paged) RETURN n.k AS k", null));
        const stored = try admin.pull(100);
        try testing.expectEqualStrings("ok", stored.code);
        try testing.expectEqual(0, stored.rows);
    }
    try checks.done();
}

test "a page of a result whose transaction a time limit ended is refused" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try Fixture.init("audit-forwarded-limit-page", &.{ "--idle-in-transaction-timeout", "1500" }, &.{"GEODE_INLINE_RESULTS=0"});
    defer f.deinit();
    var checks: Checks = .{};
    const alice: User = .{ .name = "limalice", .role = "ReadWrite", .graph = "other" };
    var peer = try f.node.peer(.quic, null);
    defer peer.deinit();
    try checks.says(&peer, alice, "START TRANSACTION", "ok");
    try testing.expectEqualStrings("ok", try peer.begin(here, alice));
    try testing.expectEqualStrings("ok", (try peer.pull(1)).code);
    try sleepMs(4000);
    try testing.expectEqualStrings("25P02", (try peer.pull(1)).code);
    try checks.says(&peer, alice, "ROLLBACK", "ok");
    // Ended: the result is only missing now.
    try testing.expect(!std.mem.eql(u8, "25P02", (try peer.pull(1)).code));
    try checks.done();
}

/// One right a user loses while their transaction is open.
const Right = struct {
    /// Of `user`, whose requests name nothing that is theirs to lose.
    user: User,
    /// The same request, naming where the transaction is.
    named: User,
    /// Naming where the user was never allowed.
    wrong: User,
    /// Naming where the user may be all the same.
    elsewhere: User,
    /// Gives, and takes, what `elsewhere` needs.
    elsewhere_give: ?[]const u8 = null,
    elsewhere_take: ?[]const u8 = null,
    /// Shares the connection.
    other: User,
    give: []const u8,
    take: []const u8,
    label: []const u8,

    fn hold(comptime self: Right, checks: *Checks, admin: *Client, peer: *Client) !void {
        try checks.says(admin, null, self.give, "ok");
        try checks.says(peer, self.user, "USE GRAPH other", "ok");
        for ([_][]const u8{ "START TRANSACTION", "CREATE (:" ++ self.label ++ " {k: 1})" }) |q| try checks.says(peer, self.user, q, "ok");
    }

    /// The connection is free, and so is the graph for another connection.
    fn freed(comptime self: Right, checks: *Checks, peer: *Client, watcher: *Client, watches: ?User) !void {
        try checks.says(peer, self.other, "RETURN 1 AS x", "ok");
        try checks.says(watcher, watches, "CREATE (:Free {k: 1})", "ok");
        try checks.sees(watcher, watches, "MATCH (n:" ++ self.label ++ ") RETURN n.k AS k", 0);
    }

    fn check(comptime self: Right, checks: *Checks, admin: *Client, peer: *Client, watcher: *Client, watches: ?User) !void {
        const rows = "MATCH (n:" ++ self.label ++ ") RETURN n.k AS k";
        try checks.says(watcher, watches, "USE GRAPH other", "ok");

        // Somewhere they never were allowed ends nothing.
        checks.about = "wrong one named:";
        try self.hold(checks, admin, peer);
        try checks.says(peer, self.wrong, rows, "42501");
        try checks.sees(peer, self.user, rows, 1);
        try checks.says(peer, self.other, "RETURN 1 AS x", others_transaction);

        checks.about = "taken away:";
        try checks.says(admin, null, self.take, "ok");
        try checks.says(peer, self.user, rows, "42501");
        try self.freed(checks, peer, watcher, watches);
        // They are told, though they may not go on where they were, and only
        // the end of what they lost runs there: nothing behind it does.
        for ([_][]const u8{ rows, "ROLLBACK; " ++ rows, "ROLLBACK; USE GRAPH default; " ++ here }) |q| try checks.says(peer, self.user, q, "25P02");
        try checks.says(peer, self.user, "COMMIT", "40000");
        try checks.says(peer, self.user, rows, "42501");
        try self.freed(checks, peer, watcher, watches);

        // So for a peer that always names it.
        checks.about = "taken away, named:";
        try self.hold(checks, admin, peer);
        try checks.says(admin, null, self.take, "ok");
        try checks.says(peer, self.named, rows, "42501");
        try self.freed(checks, peer, watcher, watches);
        try checks.says(peer, self.named, rows, "25P02");
        try checks.says(peer, self.named, "ROLLBACK", "ok");
        try checks.says(peer, self.named, rows, "42501");

        // One a failure aborted stands in the way as much.
        checks.about = "taken away, aborted:";
        try self.hold(checks, admin, peer);
        try checks.says(peer, self.user, "RETURN 1 / 0 AS x", "22012");
        try checks.says(admin, null, self.take, "ok");
        try checks.says(peer, self.user, "ROLLBACK", "42501");
        try self.freed(checks, peer, watcher, watches);
        try checks.says(peer, self.user, "ROLLBACK", "ok");

        // Nor does naming another place keep it, whether or not they were
        // there before the right was taken: COMMIT stores nothing.
        checks.about = "taken away, elsewhere named:";
        const one = "RETURN 1 AS x";
        for ([_]struct { []const u8, bool }{ .{ one, true }, .{ "COMMIT", true }, .{ "COMMIT", false }, .{ "ROLLBACK", true } }) |case| {
            try self.hold(checks, admin, peer);
            if (self.elsewhere_give) |q| try checks.says(admin, null, q, "ok");
            if (case[1]) {
                try checks.says(peer, self.elsewhere, one, "ok");
                try checks.says(peer, self.other, one, others_transaction);
            }
            try checks.says(admin, null, self.take, "ok");
            try checks.says(peer, self.elsewhere, case[0], "42501");
            try self.freed(checks, peer, watcher, watches);
            try checks.says(peer, self.elsewhere, one, "25P02");
            try checks.says(peer, self.elsewhere, "COMMIT", "40000");
            try checks.says(peer, self.elsewhere, one, "ok");
            try self.freed(checks, peer, watcher, watches);
            if (self.elsewhere_take) |q| try checks.says(admin, null, q, "ok");
        }

        // Given back: they go on.
        checks.about = "given back:";
        try self.hold(checks, admin, peer);
        try checks.says(peer, self.user, "COMMIT", "ok");
        try checks.sees(peer, self.user, rows, 1);
    }
};

test "a user who may no longer go on where their transaction is keeps nobody out" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var checks: Checks = .{};
    {
        var f = try Fixture.init("audit-forwarded-grant", &.{}, &.{});
        defer f.deinit();
        {
            var admin = try Fixture.admin(&f.node);
            defer admin.deinit();
            inline for (forwarded.lanes) |lane| {
                checks.lane = lane;
                const name = "limgrant" ++ @tagName(lane);
                try checks.says(&admin, null, "CREATE USER " ++ name ++ " SET PASSWORD '" ++ password ++ "' ROLE readonly", "ok");
                var peer = try f.node.peer(lane, null);
                defer peer.deinit();
                var watcher = try f.node.peer(lane, null);
                defer watcher.deinit();
                const right: Right = .{
                    .user = .{ .name = name },
                    .named = .{ .name = name, .graph = "other" },
                    .wrong = .{ .name = name, .graph = "nosuchgraph" },
                    .elsewhere = .{ .name = name, .graph = "default" },
                    .other = bob,
                    .give = "GRANT ALL ON GRAPH other TO " ++ name,
                    .take = "REVOKE ALL ON GRAPH other FROM " ++ name,
                    .label = "Grant" ++ @tagName(lane),
                };
                try right.check(&checks, &admin, &peer, &watcher, null);
            }
        }
        // Killed and started again, it has what was committed at the end.
        try f.restart();
        var admin = try Fixture.admin(&f.node);
        defer admin.deinit();
        checks.about = "after a restart:";
        try checks.says(&admin, null, "USE GRAPH other", "ok");
        inline for (forwarded.lanes) |lane| try checks.sees(&admin, null, "MATCH (n:Grant" ++ @tagName(lane) ++ ") RETURN n.k AS k", 1);
    }
    {
        var dir = try scratch.ScratchDir.create("audit-forwarded-tenant-grant");
        defer dir.remove();
        const data = try std.fs.path.join(a, &.{ dir.path(), "data" });
        defer a.free(data);
        var node = try forwarded.Node.startAlone(data, &.{}, &.{"GEODE_STRICT_TENANCY=1"});
        defer node.stop();
        var admin = try Fixture.admin(&node);
        defer admin.deinit();
        for ([_][]const u8{
            "CALL geode.tenant.create('acme') YIELD created RETURN created",
            "CALL geode.tenant.create('beta') YIELD created RETURN created",
            "CALL geode.tenant.create('gamma') YIELD created RETURN created",
        }) |q| try checks.says(&admin, null, q, "ok");
        const boss: User = .{ .name = "limboss", .role = "Admin", .tenant = "acme" };
        inline for (forwarded.lanes) |lane| {
            checks.lane = lane;
            const name = "limtenant" ++ @tagName(lane);
            try checks.says(&admin, null, "CREATE USER " ++ name ++ " SET PASSWORD '" ++ password ++ "' ROLE readwrite", "ok");
            var peer = try node.peer(lane, null);
            defer peer.deinit();
            var watcher = try node.peer(lane, null);
            defer watcher.deinit();
            if (lane == .quic) try checks.says(&watcher, boss, "CREATE GRAPH other", "ok");
            try checks.says(&admin, null, "GRANT ALL ON GRAPH other TO " ++ name, "ok");
            const right: Right = .{
                .user = .{ .name = name, .role = "ReadWrite" },
                .named = .{ .name = name, .role = "ReadWrite", .tenant = "acme" },
                .wrong = .{ .name = name, .role = "ReadWrite", .tenant = "beta" },
                .elsewhere = .{ .name = name, .role = "ReadWrite", .tenant = "gamma", .graph = "default" },
                .elsewhere_give = "CALL geode.tenant.grant('" ++ name ++ "', 'gamma') YIELD granted RETURN granted",
                .elsewhere_take = "CALL geode.tenant.revoke('" ++ name ++ "', 'gamma') YIELD revoked RETURN revoked",
                .other = boss,
                .give = "CALL geode.tenant.grant('" ++ name ++ "', 'acme') YIELD granted RETURN granted",
                .take = "CALL geode.tenant.revoke('" ++ name ++ "', 'acme') YIELD revoked RETURN revoked",
                .label = "Tenant" ++ @tagName(lane),
            };
            try right.check(&checks, &admin, &peer, &watcher, boss);
        }
    }
    try checks.done();
}

test "a user with a smaller role who may still bind the graph keeps their transaction" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try Fixture.init("audit-forwarded-role", &.{}, &.{});
    defer f.deinit();
    var admin = try Fixture.admin(&f.node);
    defer admin.deinit();
    var checks: Checks = .{};
    inline for (forwarded.lanes) |lane| for ([_][]const u8{ "default", "other" }) |graph| {
        checks.lane = lane;
        const name = "limrole" ++ @tagName(lane);
        const label = "Role" ++ @tagName(lane);
        const rows = "MATCH (n:" ++ label ++ ") RETURN n.k AS k";
        const more = "CREATE (:" ++ label ++ " {k: 2})";
        const on_other = std.mem.eql(u8, graph, "other");
        const use = if (on_other) "USE GRAPH other" else "USE GRAPH default";
        if (!on_other) try checks.says(&admin, null, "CREATE USER " ++ name ++ " SET PASSWORD '" ++ password ++ "' ROLE readonly", "ok");
        // On the default graph everybody may be.
        if (on_other) try checks.says(&admin, null, "GRANT READ ON GRAPH other TO " ++ name, "ok");
        var peer = try f.node.peer(lane, null);
        defer peer.deinit();
        const before: User = .{ .name = name, .role = "ReadWrite" };
        const now: User = .{ .name = name, .role = "ReadOnly" };

        // What a login of their own answers them.
        checks.about = "own login:";
        var own = try f.node.connect(lane);
        defer own.deinit();
        try testing.expect(try own.login(name, password, null));
        try checks.says(&own, null, use, "ok");
        for ([_][]const u8{ "ROLLBACK", "COMMIT" }) |end| {
            try checks.says(&own, null, "START TRANSACTION", "ok");
            try checks.says(&own, null, more, "42501");
            try checks.sees(&own, null, rows, 0);
            try checks.says(&own, null, end, "ok");
        }

        checks.about = "forwarded:";
        try checks.says(&peer, before, use, "ok");
        for ([_][]const u8{ "ROLLBACK", "COMMIT" }, [_]usize{ 0, 1 }) |end, left| {
            try checks.says(&peer, before, "START TRANSACTION", "ok");
            try checks.says(&peer, before, "CREATE (:" ++ label ++ " {k: 1})", "ok");
            try checks.says(&peer, now, more, "42501");
            // Still open, and theirs.
            try checks.sees(&peer, now, rows, 1);
            try checks.says(&peer, bob, "RETURN 1 AS x", others_transaction);
            try checks.says(&peer, now, end, "ok");
            try checks.sees(&peer, now, rows, left);
        }
    };
    try checks.done();
}

fn principalOf(name: []const u8) Principal {
    return geode.distributed.principal_envelope.toPrincipal(&.{
        .user_id = null,
        .username = name,
        .roles = &.{"ReadOnly"},
        .custom_roles = &.{},
        .tenant_id = null,
        .active_graph = null,
        .auth_version = 0,
        .policy_version = 0,
        .source = .distributed_worker,
    });
}

const Leaves = enum { nothing, graph, time_zone, graph_and_time_zone };

/// A request for `name` which leaves something; the code it is refused with, or
/// the time zone it found.
fn request(state: *ServerState, name: []const u8, leaves: Leaves) ![]const u8 {
    return requestAs(state, principalOf(name), leaves);
}

fn requestAs(state: *ServerState, principal: Principal, leaves: Leaves) ![]const u8 {
    var p = principal;
    var acting = acting_identity.begin(state, &p) catch |err| return (acting_identity.refusal(err) orelse return err).code;
    defer acting.end();
    const session = &state.exec_session.?;
    const found: []const u8 = if (session.timezone != null) "+01:00" else "";
    switch (leaves) {
        .nothing => {},
        .graph => session.graph_chosen = true,
        .time_zone => try session.setTimeZone("+01:00"),
        .graph_and_time_zone => {
            session.graph_chosen = true;
            try session.setTimeZone("+01:00");
        },
    }
    return found;
}

const Session = struct {
    state: ServerState,

    fn init(self: *Session) void {
        self.state = .{ .allocator = a, .exec_session = .init(a) };
    }

    fn deinit(self: *Session) void {
        self.state.resetResult();
        self.state.forwarded.deinit(a);
        self.state.exec_session.?.deinit();
        if (self.state.session_config) |*c| c.deinit();
        if (self.state.current_graph) |g| a.free(g);
    }

    fn numbered(self: *Session, comptime prefix: []const u8, i: usize, leaves: Leaves) ![]const u8 {
        var buf: [24]u8 = undefined;
        return request(&self.state, try std.fmt.bufPrint(&buf, prefix ++ "{d}", .{i}), leaves);
    }
};

const state_dropped = "55000";

// In process: 20,000 users over the wire would only be slower.
test "a connection keeps a bounded number of users, and tells exactly those it dropped" {
    for ([_]Leaves{ .time_zone, .graph, .nothing }) |leaves| {
        var c: Session = undefined;
        c.init();
        defer c.deinit();
        const n = 20_000;
        var wrong: usize = 0;
        for (0..n) |i| {
            // Told to nobody who lost nothing.
            if ((try c.numbered("u", i, leaves)).len > 0) wrong += 1;
            // Whoever keeps asking stays.
            const zone = try request(&c.state, "busy", .time_zone);
            try testing.expectEqualStrings(if (i == 0) "" else "+01:00", zone);
        }
        try testing.expect(c.state.forwarded.sessions.count() <= 256);
        if (leaves == .graph) {
            // The one graph is made up for by naming one.
            var p = principalOf("u0");
            p.active_graph = "default";
            try testing.expectEqualStrings("", try requestAs(&c.state, p, .nothing));
        }
        // Never on in silence without what they had set; told once.
        for (1..n - 256) |i| {
            if (!std.mem.eql(u8, if (leaves == .nothing) "" else state_dropped, try c.numbered("u", i, .nothing))) wrong += 1;
            if ((try c.numbered("u", i, .nothing)).len > 0) wrong += 1;
        }
        try testing.expectEqual(0, wrong);
    }
}

test "a request refused for its graph does not tell a user what was dropped" {
    for ([_]bool{ false, true }) |dropped_again| {
        var c: Session = undefined;
        c.init();
        defer c.deinit();
        c.state.forwarded.max_users = 2;
        try testing.expectEqualStrings("", try request(&c.state, "first", .graph));
        for (0..3) |i| try testing.expectEqualStrings("", try c.numbered("u", i, .nothing));
        var p = principalOf("first");
        p.active_graph = "nosuchgraph";
        // One who may bind only `default` is not told whether it exists.
        for (0..2) |_| try testing.expectEqualStrings("42501", try requestAs(&c.state, p, .nothing));
        if (dropped_again) for (3..6) |i| try testing.expectEqualStrings("", try c.numbered("u", i, .nothing));
        // Not on the connection's graph before they know.
        try testing.expectEqualStrings(state_dropped, try request(&c.state, "first", .nothing));
        try testing.expectEqualStrings("", try request(&c.state, "first", .nothing));
    }
}

test "naming a graph makes up for a lost graph only" {
    for ([_]Leaves{ .graph, .time_zone, .graph_and_time_zone }) |leaves| {
        var c: Session = undefined;
        c.init();
        defer c.deinit();
        c.state.forwarded.max_users = 2;
        try testing.expectEqualStrings("", try request(&c.state, "first", leaves));
        for (0..3) |i| try testing.expectEqualStrings("", try c.numbered("u", i, .nothing));
        var p = principalOf("first");
        p.active_graph = "default";
        try testing.expectEqualStrings(if (leaves == .graph) "" else state_dropped, try requestAs(&c.state, p, .nothing));
        try testing.expectEqualStrings("", try requestAs(&c.state, p, .nothing));
    }
}

test "with more users dropped than it remembers, a connection tells all it does not keep" {
    var c: Session = undefined;
    c.init();
    defer c.deinit();
    c.state.forwarded.max_users = 2;
    c.state.forwarded.away.max = 8;
    for (0..10) |i| try testing.expectEqualStrings("", try c.numbered("u", i, .time_zone));
    _ = try c.numbered("u", 10, .time_zone);
    for (0..8) |i| {
        try testing.expectEqualStrings(state_dropped, try c.numbered("u", i, .nothing));
        try testing.expectEqualStrings("", try c.numbered("u", i, .nothing));
    }
    try testing.expectEqualStrings(state_dropped, try request(&c.state, "never seen", .nothing));
    try testing.expectEqualStrings("", try request(&c.state, "never seen", .nothing));
}

test "all connections together remember a bounded number of dropped users, and none forgets in silence" {
    // Not there on the code before this.
    if (!@hasDecl(acting_identity, "away_limit")) return error.NoLimitOverAllConnections;
    const was = acting_identity.away_limit;
    defer acting_identity.away_limit = was;
    acting_identity.away_limit = 64;
    try testing.expectEqual(0, acting_identity.awayPlaces());
    {
        var all: [8]Session = undefined;
        for (&all) |*c| {
            c.init();
            c.state.forwarded.max_users = 2;
        }
        defer for (&all) |*c| c.deinit();
        const n = 40;
        for (0..n) |i| for (&all) |*c| {
            _ = try c.numbered("u", i, .time_zone);
            _ = try c.numbered("u", i, .nothing);
            try testing.expect(acting_identity.awayPlaces() <= acting_identity.away_limit);
        };
        var wrong: usize = 0;
        for (0..n - 2) |i| for (&all) |*c| {
            if (!std.mem.eql(u8, state_dropped, try c.numbered("u", i, .nothing))) wrong += 1;
            if ((try c.numbered("u", i, .nothing)).len > 0) wrong += 1;
        };
        try testing.expectEqual(0, wrong);
    }
    // Connections that ended take no place.
    try testing.expectEqual(0, acting_identity.awayPlaces());
}

test "with nobody to drop a new user is refused, and another id under one name is another user" {
    var c: Session = undefined;
    c.init();
    defer c.deinit();
    const state = &c.state;
    state.forwarded.max_users = 1;
    // Has a result to fetch.
    try testing.expectEqualStrings("", try request(state, "reading", .time_zone));
    try testing.expectEqualStrings("53300", try request(state, "new", .nothing));
    try testing.expectEqualStrings("+01:00", try request(state, "reading", .nothing));
    state.resetResult();
    try testing.expectEqualStrings("", try request(state, "new", .nothing));

    state.resetResult();
    var p = principalOf("same");
    p.user_id = 1;
    try testing.expectEqualStrings("", try requestAs(state, p, .time_zone));
    try testing.expectEqualStrings("+01:00", try requestAs(state, p, .nothing));
    p.user_id = 2;
    try testing.expectEqualStrings("", try requestAs(state, p, .nothing));
}

fn cannotDelete(_: ?*anyopaque, _: []const u8) anyerror!void {
    return error.InjectedWriteFailure;
}

test "a user who could not be deleted keeps their state, and one made again gets none of it" {
    const users = geode.user_management;
    users.deinitUserStore();
    try users.initUserStore(a);
    defer users.deinitUserStore();
    const auth_was = users.isAuthEnabled();
    users.setAuthEnabled(true);
    defer users.setAuthEnabled(auth_was);
    var c: Session = undefined;
    c.init();
    defer c.deinit();
    const name = "limkeeps";
    try users.createUser(a, name, password, "limkeeps@example.com", .ReadOnly, false);
    try testing.expectEqualStrings("", try request(&c.state, name, .time_zone));

    users.setPersistentUserWriter(.{ .delete_fn = &cannotDelete });
    try testing.expectError(error.UserNotPersisted, users.deleteUser(name));
    try testing.expectEqualStrings(refused, try request(&c.state, name, .nothing));
    users.setPersistentUserWriter(null);
    try users.setUserActive(a, name, false);
    try users.setUserActive(a, name, true);
    try testing.expectEqualStrings("+01:00", try request(&c.state, name, .nothing));

    // Dropped by the connection, then by an Admin: the new user is not told.
    c.state.forwarded.max_users = 1;
    c.state.resetResult();
    try testing.expectEqualStrings("", try request(&c.state, "other", .nothing));
    c.state.resetResult();
    try users.deleteUser(name);
    try testing.expectEqualStrings(refused, try request(&c.state, name, .nothing));
    try users.createUser(a, name, password, "limkeeps@example.com", .ReadOnly, false);
    try testing.expectEqualStrings("", try request(&c.state, name, .nothing));
}

test "a user made again after a deletion that was stored and reported as failed inherits nothing" {
    const users = geode.user_management;
    users.deinitUserStore();
    try users.initUserStore(a);
    defer users.deinitUserStore();
    const auth_was = users.isAuthEnabled();
    users.setAuthEnabled(true);
    defer users.setAuthEnabled(auth_was);
    var c: Session = undefined;
    c.init();
    defer c.deinit();
    const name = "limstored";
    try users.createUser(a, name, password, "limstored@example.com", .ReadOnly, false);
    try testing.expectEqualStrings("", try request(&c.state, name, .time_zone));
    users.setPersistentUserWriter(.{ .delete_fn = &cannotDelete });
    try testing.expectError(error.UserNotPersisted, users.deleteUser(name));
    users.setPersistentUserWriter(null);
    // Out of the cache, and nothing stored: the deletion had been.
    users.invalidateCachedUser(name);
    try users.createUser(a, name, password, "limstored@example.com", .ReadOnly, false);
    try testing.expectEqualStrings("", try request(&c.state, name, .nothing));
}
