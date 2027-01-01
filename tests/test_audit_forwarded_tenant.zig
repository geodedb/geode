// Review of 2026-12-24: the tenant of a request a cluster peer forwards for a
// user was the one the peer's HELLO or the envelope named. Under strict
// tenancy a user without a tenant-binding grant, refused at their own login,
// read tenant acme.
//
// A real `geode serve` under strict tenancy, a cluster of one, over QUIC and
// gRPC: for each user, and each tenant named or not, the answer to a forwarded
// request is the answer to the same user's own login and statement, whatever
// tenant the peer's connection is in.
//
// CANARY: REQ=REQ-AUDIT-FORWARDED-IDENTITY; FEATURE="EnvelopeTrustGate"; ASPECT=ForwardedTenantDecided; STATUS=TESTED; TEST=tests/test_audit_forwarded_tenant.zig; OWNER=security; UPDATED=2026-12-24
const std = @import("std");
const builtin = @import("builtin");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");
const fixture = @import("audit_fle_server_fixture.zig");
const forwarded = @import("forwarded_fixture.zig");

const testing = std.testing;
const a = testing.allocator;
const password = "A Passphrase For Fwd Tenants";
const query = "MATCH (n:Owned) RETURN n.k AS k";
/// Rows of :Owned by tenant, so an answer tells whose they are.
const acme_rows = 1;
const beta_rows = 2;

const Expected = struct {
    user: []const u8,
    role: []const u8 = "ReadOnly",
    /// The tenant named at login, or in the envelope.
    tenant: ?[]const u8,
    /// Null: refused, 42501.
    rows: ?usize,
};

const expected = [_]Expected{
    .{ .user = "fwdnone", .tenant = null, .rows = null },
    .{ .user = "fwdnone", .tenant = "acme", .rows = null },
    // One grant: their home.
    .{ .user = "fwdhome", .tenant = null, .rows = acme_rows },
    .{ .user = "fwdhome", .tenant = "acme", .rows = acme_rows },
    .{ .user = "fwdhome", .tenant = "beta", .rows = null },
    // Two grants: no home, so one must be named.
    .{ .user = "fwdboth", .tenant = null, .rows = null },
    .{ .user = "fwdboth", .tenant = "beta", .rows = beta_rows },
    // An Admin names any registered tenant, but only by name.
    .{ .user = "fwdadmin", .role = "Admin", .tenant = null, .rows = null },
    .{ .user = "fwdadmin", .role = "Admin", .tenant = "beta", .rows = beta_rows },
    .{ .user = "fwdadmin", .role = "Admin", .tenant = "nosuch", .rows = null },
};

fn seed(data: []const u8) !void {
    var server = try fixture.Server.startWith(data, &.{});
    {
        errdefer server.stop();
        var admin = try server.as(util.defaultUsername(), util.defaultPassword());
        defer admin.deinit();
        for ([_][]const u8{
            "CREATE USER fwdnone SET PASSWORD '" ++ password ++ "' ROLE readonly",
            "CREATE USER fwdhome SET PASSWORD '" ++ password ++ "' ROLE readonly",
            "CREATE USER fwdboth SET PASSWORD '" ++ password ++ "' ROLE readonly",
            "CREATE USER fwdadmin SET PASSWORD '" ++ password ++ "' ROLE admin",
            "CALL geode.tenant.create('acme') YIELD created RETURN created",
            "CALL geode.tenant.create('beta') YIELD created RETURN created",
            "CALL geode.tenant.grant('fwdhome', 'acme') YIELD granted RETURN granted",
            "CALL geode.tenant.grant('fwdboth', 'acme') YIELD granted RETURN granted",
            "CALL geode.tenant.grant('fwdboth', 'beta') YIELD granted RETURN granted",
        }) |q| try fixture.quicOk(&admin, q);
        for ([_][]const u8{ "acme", "beta" }, [_]usize{ acme_rows, beta_rows }) |tenant, rows| {
            var c = try util.QuicProtoClient.connect(a, server.addr);
            defer c.deinit();
            var h = try c.helloWith(a, util.defaultUsername(), util.defaultPassword(), null, tenant);
            defer h.deinit(a);
            try testing.expect(h.success);
            for (0..rows) |_| try fixture.quicOk(&c, "CREATE (:Owned {k: 1})");
        }
    }
    try server.stopClean();
}

fn differs(how: []const u8, lane: forwarded.Lane, want: Expected, answer: *const forwarded.Answer) usize {
    const right = if (want.rows) |rows|
        answer.result.error_code == null and answer.rows() == rows
    else
        std.mem.eql(u8, answer.code(), "42501");
    if (right) return 0;
    std.debug.print("{t}, {s}, {s} naming {?s}: {s}, {d} rows; expected {?d}\n", .{ lane, how, want.user, want.tenant, answer.code(), answer.rows(), want.rows });
    return 1;
}

test "the tenant of a forwarded request is decided by its user's own grants" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir = try scratch.ScratchDir.create("audit-forwarded-tenant");
    defer dir.remove();
    const data = try std.fs.path.join(a, &.{ dir.path(), "data" });
    defer a.free(data);
    try seed(data);
    var node = try forwarded.Node.start(data, &.{"GEODE_STRICT_TENANCY=1"});
    defer node.stop();

    var wrong: usize = 0;
    for (forwarded.lanes) |lane| {
        // What each user gets at a login of their own.
        for (expected) |want| {
            var own = try node.connect(lane);
            defer own.deinit();
            if (!try own.login(want.user, password, want.tenant)) {
                if (want.rows != null) wrong += 1;
                continue;
            }
            var answer = try own.ask(query, null);
            defer answer.deinit();
            wrong += differs("own login", lane, want, &answer);
        }
        // And forwarded, twice in turn on one connection.
        for ([_]?[]const u8{ null, "acme", "beta" }) |peer_tenant| {
            var peer = try node.peer(lane, peer_tenant);
            defer peer.deinit();
            for (0..2) |_| for (expected) |want| {
                var answer = try peer.ask(query, .{ .name = want.user, .role = want.role, .tenant = want.tenant });
                defer answer.deinit();
                const n = differs("forwarded", lane, want, &answer);
                if (n > 0) std.debug.print("  (the peer's tenant: {?s})\n", .{peer_tenant});
                wrong += n;
                // The peer's own is untouched.
                var own = try peer.ask(query, null);
                defer own.deinit();
                const rows: ?usize = if (peer_tenant) |t| (if (std.mem.eql(u8, t, "acme")) acme_rows else beta_rows) else null;
                wrong += differs("the peer itself", lane, .{ .user = "geode-cluster", .tenant = peer_tenant, .rows = rows }, &own);
            };
        }
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}
