//! Audit 2026-12-22: the periodic check of the auth chain does not refuse the
//! statements that come while it runs, against a real `geode serve` on QUIC
//! and gRPC. Up to 0.8.27 it held the store lock EXCLUSIVE. After a change to
//! any user, each session's next statement has its own user read again; that
//! read tried the lock once, and the client got 58000 "Internal Server Error".
//!
//! The server checks every second and each check is made to last 1.5 s
//! (`GEODE_TEST_PAUSE`, Debug builds only).
//!
//! CANARY: REQ=REQ-AUDIT-AUTH-CHECK-STATEMENTS; FEATURE="AuthOutcomeClassification"; ASPECT=StatementsDuringChainCheck; STATUS=TESTED; TEST=tests/test_audit_auth_check_statements.zig; OWNER=security; UPDATED=2026-12-25
const std = @import("std");
const testing = std.testing;
const kit = @import("audit_access_harness.zig");

const a = kit.a;
const Tally = kit.Tally;
const rounds = 12;

/// Logs in; a check refused logins too, which `refused` counts.
fn login(srv: *const kit.Server, comptime grpc: bool, refused: *usize) !(if (grpc) ?kit.util.GrpcProtoClient else kit.util.QuicProtoClient) {
    const util = kit.util;
    while (true) {
        const c = if (grpc) kit.grpc(srv, util.defaultUsername(), util.defaultPassword(), null) else kit.adminQuic(srv);
        return c catch |err| {
            refused.* += 1;
            if (err != error.HelloRefused or refused.* > 100) return err;
            kit.io().sleep(.fromMilliseconds(100), .awake) catch {};
            continue;
        };
    }
}

const Asker = struct {
    srv: *const kit.Server,
    stop: std.atomic.Value(bool) = .init(false),
    asked: usize = 0,
    refused: usize = 0,
    logins_refused: usize = 0,
    first: [16]u8 = undefined,
    first_len: usize = 0,
    failed: ?anyerror = null,

    fn run(self: *Asker, comptime grpc: bool) void {
        self.ask(grpc) catch |err| {
            self.failed = err;
        };
    }

    fn ask(self: *Asker, comptime grpc: bool) !void {
        const session = try login(self.srv, grpc, &self.logins_refused);
        var c = if (grpc) session orelse return else session;
        defer c.deinit();
        while (!self.stop.load(.acquire)) {
            const got = try kit.status(&c, "RETURN 1 AS x");
            defer a.free(got);
            self.asked += 1;
            if (!std.mem.eql(u8, got, "ok")) {
                if (self.refused == 0) {
                    self.first_len = @min(got.len, self.first.len);
                    @memcpy(self.first[0..self.first_len], got[0..self.first_len]);
                }
                self.refused += 1;
            }
            kit.io().sleep(.fromMilliseconds(2), .awake) catch {};
        }
    }
};

test "statements after a user change are answered while the auth chain is checked" {
    if (!kit.geode.security.request_check.pause_hook_available) return error.SkipZigTest;
    var srv = try kit.Server.start(.{ .env = &.{"GEODE_TEST_PAUSE=auth-check-every=1000,auth-check=1500"} });
    defer srv.deinit();
    var admin_refused: usize = 0;
    var admin = try login(&srv, false, &admin_refused);
    defer admin.deinit();

    var askers = [2]Asker{ .{ .srv = &srv }, .{ .srv = &srv } };
    var t: Tally = .{};
    {
        const threads = [2]std.Thread{
            try std.Thread.spawn(.{}, Asker.run, .{ &askers[0], false }),
            try std.Thread.spawn(.{}, Asker.run, .{ &askers[1], true }),
        };
        defer for (&askers, threads) |*asker, thread| {
            asker.stop.store(true, .release);
            thread.join();
        };
        for (0..rounds) |i| {
            const q = try std.fmt.allocPrint(a, "CREATE USER checked{d} SET PASSWORD '" ++ kit.pw ++ "'", .{i});
            defer a.free(q);
            t.owned("a user change", try kit.status(&admin, q), "ok");
            kit.io().sleep(.fromMilliseconds(300), .awake) catch {};
        }
    }
    for (&askers, [_][]const u8{ "QUIC", "gRPC" }) |*asker, name| {
        if (asker.failed) |err| return err;
        std.debug.print("{s}: {d} statements, {d} refused {s}, {d} logins refused\n", .{ name, asker.asked, asker.refused, asker.first[0..asker.first_len], asker.logins_refused });
    }
    try t.done();
    for (&askers) |*asker| {
        try testing.expect(asker.asked > rounds or !kit.util.grpc_plaintext_served);
        try testing.expectEqual(@as(usize, 0), asker.refused + asker.logins_refused);
    }
    try testing.expectEqual(@as(usize, 0), admin_refused);
}

/// A write in an open transaction whose session cannot be checked afterwards:
/// a user changes while it runs, then a REVOKE keeps the stored records longer
/// than the check waits. The client is told to retry, so its repeat must not
/// write a second node.
fn repeatedWrite(t: *Tally, admin: *kit.util.QuicProtoClient, conn: kit.Conn, comptime name: []const u8) !void {
    try kit.must(admin, "CREATE USER " ++ name ++ " SET PASSWORD '" ++ kit.pw ++ "'");
    try kit.must(admin, "GRANT READ ON GRAPH default TO " ++ name);
    t.owned(name ++ ": BEGIN", try conn.begin(), "ok");
    const write = "CREATE (n:Twice {by: '" ++ name ++ "'}) RETURN n.by";
    const sid = try conn.execute(write);
    kit.sleepMs(result_check_ms / 4);
    try kit.must(admin, "CREATE USER " ++ name ++ "2 SET PASSWORD '" ++ kit.pw ++ "'");
    const revoker = kit.Conn{ .quic = admin };
    const revoke = try revoker.execute("REVOKE READ ON GRAPH default FROM " ++ name);
    t.owned(name ++ ": the write", try conn.outcome(sid), "53000");
    t.owned(name ++ ": REVOKE", try revoker.outcome(revoke), "ok");
    t.owned(name ++ ": the write again", try conn.outcome(try conn.execute(write)), "25P02");
    a.free(try conn.commit());
    t.owned(name ++ ": nodes", try kit.run(admin, "MATCH (n:Twice {by: '" ++ name ++ "'}) RETURN count(n)"), "0");
    t.owned(name ++ ": BEGIN again", try conn.begin(), "ok");
    t.owned(name ++ ": the write in a new transaction", try conn.outcome(try conn.execute(write)), "ok");
    t.owned(name ++ ": COMMIT", try conn.commit(), "ok");
    t.owned(name ++ ": nodes after it", try kit.run(admin, "MATCH (n:Twice {by: '" ++ name ++ "'}) RETURN count(n)"), "1");
}

const result_check_ms = 4000;

test "a write whose session cannot be checked afterwards leaves its transaction with nothing" {
    if (!kit.geode.security.request_check.pause_hook_available) return error.SkipZigTest;
    const pauses = std.fmt.comptimePrint("GEODE_TEST_PAUSE=result-check={d},revoke-held=20000", .{result_check_ms});
    var srv = try kit.Server.start(.{ .env = &.{pauses} });
    defer srv.deinit();
    var admin = try kit.adminQuic(&srv);
    defer admin.deinit();
    var t: Tally = .{};
    {
        var c = try kit.adminQuic(&srv);
        defer c.deinit();
        try repeatedWrite(&t, &admin, .{ .quic = &c }, "quic");
    }
    if (try kit.grpc(&srv, kit.util.defaultUsername(), kit.util.defaultPassword(), null)) |client| {
        var c = client;
        defer c.deinit();
        try repeatedWrite(&t, &admin, .{ .grpc = &c }, "grpc");
    }
    try t.done();
}

test "a user that cannot be checked is an error that says to retry" {
    const pu = kit.geode.proto_util;
    for ([_]anyerror{ error.SecurityStoreUnavailable, error.AuthUnavailable }) |err| {
        const info = pu.unhandledErrorInfo(err);
        try testing.expectEqualStrings("53000", info.code);
        try testing.expect(!std.mem.eql(u8, info.message, "Internal Server Error"));
    }
}
