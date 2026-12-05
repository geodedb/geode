// CANARY: REQ=REQ-SONNY-7102-TENANT-BINDING; FEATURE="TenantBinding"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_sonny7102_tenant_binding.zig; OWNER=security; UPDATED=2026-12-04
//
// SONNY-7102 / GAP-0818: a session's tenant is server-verified.
//
// QUIC HELLO and the gRPC Handshake stored whatever tenant id the client
// sent, so any authenticated user could name any tenant and read and write
// as it. Under strict tenancy the server now binds a HELLO's tenant only as
// the authenticated principal's tenant-binding grants allow
// (`src/security/tenant_binding.zig`, grants held durably in the tenant
// registry, `CALL geode.tenant.grant / revoke / grants`):
//
//   * the pure decision (`tenant_binding.decide`) for every principal kind;
//   * grants are durable (they survive a reopen of the registry) and a bad
//     scope or user name is refused;
//   * against a real `geode serve --strict-tenancy`, over QUIC and gRPC: a
//     user bound to one tenant gets it without naming it and is refused any
//     other; a user with no grant is refused any tenant; a service principal
//     with the '*' grant binds whichever tenant it names (Lanning's model:
//     one service user, one connection per tenant) until the grant is
//     revoked; the admin may select a tenant only once it is registered.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");

const tb = geode.tenant_binding;
const tenant_registry = geode.tenant_registry;

// ---------------------------------------------------------------------------
// The pure decision
// ---------------------------------------------------------------------------

fn expectBound(in: tb.Input, tenant: ?[]const u8, reason: tb.Reason) !void {
    const d = try tb.decide(in);
    try testing.expectEqual(reason, d.reason);
    if (tenant) |t| {
        try testing.expect(d.tenant != null);
        try testing.expectEqualStrings(t, d.tenant.?);
    } else try testing.expect(d.tenant == null);
}

test "SONNY-7102 decide: strict tenancy off keeps the claim (no isolation is promised there)" {
    try expectBound(.{ .enforce = false, .principal = "mallory", .claimed = "acme" }, "acme", .not_enforced);
}

test "SONNY-7102 decide: a claim is bound only when a grant names it" {
    const alice_grants = [_][]const u8{"acme"};
    try expectBound(.{ .enforce = true, .principal = "alice", .claimed = "acme", .grants = &alice_grants }, "acme", .granted);
    try testing.expectError(error.TenantBindingRefused, tb.decide(.{ .enforce = true, .principal = "alice", .claimed = "globex", .grants = &alice_grants }));
    try testing.expectError(error.TenantBindingRefused, tb.decide(.{ .enforce = true, .principal = "bob", .claimed = "acme" }));
}

test "SONNY-7102 decide: a principal's single tenant is derived when none is named" {
    const alice_grants = [_][]const u8{"acme"};
    try expectBound(.{ .enforce = true, .principal = "alice", .claimed = null, .grants = &alice_grants }, "acme", .home_tenant);
    try expectBound(.{ .enforce = true, .principal = "alice", .claimed = "", .grants = &alice_grants }, "acme", .home_tenant);
    try expectBound(.{ .enforce = true, .principal = "alice", .claimed = "default", .grants = &alice_grants }, "acme", .home_tenant);
    // Two grants, or the any-tenant grant: nothing to derive.
    const two = [_][]const u8{ "acme", "globex" };
    try expectBound(.{ .enforce = true, .principal = "carol", .claimed = null, .grants = &two }, null, .unscoped);
    const any = [_][]const u8{"*"};
    try expectBound(.{ .enforce = true, .principal = "svc", .claimed = null, .grants = &any }, null, .unscoped);
    try expectBound(.{ .enforce = true, .principal = "bob", .claimed = null }, null, .unscoped);
}

test "SONNY-7102 decide: the any-tenant grant binds whichever tenant is named" {
    const any = [_][]const u8{"*"};
    try expectBound(.{ .enforce = true, .principal = "svc", .claimed = "acme", .grants = &any }, "acme", .granted_any);
    try expectBound(.{ .enforce = true, .principal = "svc", .claimed = "globex", .grants = &any }, "globex", .granted_any);
}

test "SONNY-7102 decide: an admin selects only a registered tenant, and only by naming it" {
    try expectBound(.{ .enforce = true, .principal = "root", .is_admin = true, .claimed = "acme", .claimed_registered = true }, "acme", .admin_registered);
    try testing.expectError(error.TenantBindingRefused, tb.decide(.{ .enforce = true, .principal = "root", .is_admin = true, .claimed = "acme", .claimed_registered = false }));
    try expectBound(.{ .enforce = true, .principal = "root", .is_admin = true, .claimed = null }, null, .unscoped);
    // A non-admin gains nothing from a registered tenant.
    try testing.expectError(error.TenantBindingRefused, tb.decide(.{ .enforce = true, .principal = "bob", .claimed = "acme", .claimed_registered = true }));
}

test "SONNY-7102 decide: no principal cannot claim a tenant; a federation peer is trusted" {
    try testing.expectError(error.TenantBindingUnverified, tb.decide(.{ .enforce = true, .principal = null, .claimed = "acme" }));
    try expectBound(.{ .enforce = true, .principal = null, .claimed = null }, null, .unscoped);
    try expectBound(.{ .enforce = true, .trusted_peer = true, .principal = "geode-cluster", .claimed = "acme" }, "acme", .trusted_peer);
}

// ---------------------------------------------------------------------------
// Durable grants
// ---------------------------------------------------------------------------

fn tmpDirRealpathAlloc(allocator: std.mem.Allocator, tmp_sub_path: []const u8) ![]u8 {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = std.process.currentPath(std.Io.Threaded.global_single_threaded.io(), &cwd_buf) catch return error.GetCwdFailed;
    var actual_len = cwd_len;
    while (actual_len > 0 and cwd_buf[actual_len - 1] == 0) : (actual_len -= 1) {}
    return std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/{s}", .{ cwd_buf[0..actual_len], tmp_sub_path });
}

test "SONNY-7102 grants: grant, revoke, list, and refusal of a bad scope or user name" {
    var reg = tenant_registry.TenantRegistry.init(testing.allocator);
    defer reg.deinit();

    try testing.expect(try reg.grantBinding("alice", "acme"));
    try testing.expect(!try reg.grantBinding("alice", "acme"));
    try testing.expect(try reg.grantBinding("svc", "*"));
    try testing.expectError(error.InvalidBindingScope, reg.grantBinding("alice", "default"));
    try testing.expectError(error.InvalidBindingScope, reg.grantBinding("alice", ""));
    try testing.expectError(error.InvalidBindingScope, reg.grantBinding("alice", "has space"));
    try testing.expectError(error.InvalidUsername, reg.grantBinding("", "acme"));
    try testing.expectError(error.InvalidUsername, reg.grantBinding("a\"b", "acme"));

    const alice_scopes = try reg.bindingsFor(testing.allocator, "alice");
    defer tenant_registry.TenantRegistry.freeScopes(testing.allocator, alice_scopes);
    try testing.expectEqual(@as(usize, 1), alice_scopes.len);
    try testing.expectEqualStrings("acme", alice_scopes[0]);

    const all = try reg.listBindings(testing.allocator);
    defer tenant_registry.TenantRegistry.freeGrants(testing.allocator, all);
    try testing.expectEqual(@as(usize, 2), all.len);
    try testing.expectEqualStrings("alice", all[0].username);
    try testing.expectEqualStrings("svc", all[1].username);

    try testing.expect(try reg.revokeBinding("svc", "*"));
    try testing.expect(!try reg.revokeBinding("svc", "*"));
    try testing.expectEqual(@as(usize, 1), try reg.revokeAllBindings("alice"));
    const none = try reg.bindingsFor(testing.allocator, "alice");
    defer tenant_registry.TenantRegistry.freeScopes(testing.allocator, none);
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "SONNY-7102 grants: durable across a reopen of the registry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_dir = try tmpDirRealpathAlloc(testing.allocator, &tmp.sub_path);
    defer testing.allocator.free(data_dir);
    {
        var reg = try tenant_registry.TenantRegistry.initWithDataDir(testing.allocator, data_dir);
        defer reg.deinit();
        _ = try reg.grantBinding("alice", "acme");
        _ = try reg.grantBinding("svc", "*");
        _ = try reg.grantBinding("svc", "globex");
        _ = try reg.revokeBinding("svc", "globex");
    }
    {
        var reg = try tenant_registry.TenantRegistry.initWithDataDir(testing.allocator, data_dir);
        defer reg.deinit();
        const all = try reg.listBindings(testing.allocator);
        defer tenant_registry.TenantRegistry.freeGrants(testing.allocator, all);
        try testing.expectEqual(@as(usize, 2), all.len);
        try testing.expectEqualStrings("alice", all[0].username);
        try testing.expectEqualStrings("acme", all[0].scope);
        try testing.expectEqualStrings("svc", all[1].username);
        try testing.expectEqualStrings("*", all[1].scope);
    }
}

// ---------------------------------------------------------------------------
// A real server under --strict-tenancy
// ---------------------------------------------------------------------------

const password = "Correct Horse Battery Staple 7102";
const alice = "alice7102";
const bob = "bob7102";
const svc = "svc7102";
const acme = "acme7102";
const globex = "globex7102";

const Server = struct {
    handle: util.ServerHandle,
    quic_addr: []u8,
    grpc_addr: []u8,

    fn start(a: std.mem.Allocator) !Server {
        const quic_port = try util.getRandomPort();
        var grpc_port = try util.getRandomTcpPort();
        while (grpc_port == quic_port) grpc_port = try util.getRandomTcpPort();
        const quic_addr = try util.formatAddr(a, quic_port);
        errdefer a.free(quic_addr);
        const grpc_addr = try util.formatAddr(a, grpc_port);
        errdefer a.free(grpc_addr);
        var handle = try util.spawnServer(
            a,
            &.{ geode_test_bin.geode_exe, "serve", "--listen", quic_addr, "--listen-grpc", grpc_addr, "--strict-tenancy" },
            util.TestEnv.grpcPlaintext(),
        );
        errdefer handle.deinit();
        try util.waitForServerReady(a, quic_addr, 30000);
        if (util.grpc_plaintext_served) try util.waitForGrpcServerReady(a, grpc_addr, 30000);
        return .{ .handle = handle, .quic_addr = quic_addr, .grpc_addr = grpc_addr };
    }

    fn deinit(self: *Server, a: std.mem.Allocator) void {
        self.handle.deinit();
        a.free(self.quic_addr);
        a.free(self.grpc_addr);
    }
};

/// A QUIC session as `user` naming `tenant`; null when HELLO is refused.
fn quic(a: std.mem.Allocator, srv: *const Server, user: []const u8, pass: []const u8, tenant: ?[]const u8) !?util.QuicProtoClient {
    var client = try util.QuicProtoClient.connect(a, srv.quic_addr);
    errdefer client.deinit();
    client.watchServerLiveness(srv.handle.child.id.?);
    var hello = try client.helloWith(a, user, pass, null, tenant);
    defer hello.deinit(a);
    if (!hello.success) {
        client.deinit();
        return null;
    }
    return client;
}

/// The first cell of `query` as text, or "error:<code>".
fn answer(a: std.mem.Allocator, c: *util.QuicProtoClient, query: []const u8) ![]u8 {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 100);
    defer r.deinit(a);
    if (r.error_code) |code| return std.fmt.allocPrint(a, "error:{s}", .{code});
    if (r.rows.len == 0 or r.rows[0].len == 0) return a.dupe(u8, "none");
    return switch (r.rows[0][0]) {
        .int => |i| std.fmt.allocPrint(a, "{d}", .{i}),
        .string => |s| a.dupe(u8, s),
        .bool => |b| std.fmt.allocPrint(a, "{}", .{b}),
        else => a.dupe(u8, "?"),
    };
}

fn expectAnswer(a: std.mem.Allocator, c: *util.QuicProtoClient, query: []const u8, want: []const u8) !void {
    const got = try answer(a, c, query);
    defer a.free(got);
    if (!std.mem.eql(u8, got, want)) {
        std.debug.print("`{s}`: expected {s}, got {s}\n", .{ query, want, got });
        return error.UnexpectedAnswer;
    }
}

fn admin(a: std.mem.Allocator, srv: *const Server) !util.QuicProtoClient {
    return (try quic(a, srv, util.defaultUsername(), util.defaultPassword(), null)) orelse error.AdminHelloRefused;
}

fn expectRefused(a: std.mem.Allocator, srv: *const Server, user: []const u8, tenant: ?[]const u8) !void {
    if (try quic(a, srv, user, password, tenant)) |c| {
        var cc = c;
        cc.deinit();
        std.debug.print("HELLO as {s} naming {?s} was accepted\n", .{ user, tenant });
        return error.HelloAccepted;
    }
}

const count_query = "MATCH (n:T7102) RETURN count(n)";

test "SONNY-7102 a strict server binds a HELLO's tenant only as the principal's grants allow (QUIC)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var srv = try Server.start(a);
    defer srv.deinit(a);

    {
        var c = try admin(a, &srv);
        defer c.deinit();
        const setup = [_][]const u8{
            "CREATE USER " ++ alice ++ " SET PASSWORD '" ++ password ++ "'",
            "ALTER USER " ++ alice ++ " SET ROLE readwrite",
            "CREATE USER " ++ bob ++ " SET PASSWORD '" ++ password ++ "'",
            "ALTER USER " ++ bob ++ " SET ROLE readwrite",
            "CREATE USER " ++ svc ++ " SET PASSWORD '" ++ password ++ "'",
            "ALTER USER " ++ svc ++ " SET ROLE readwrite",
        };
        for (setup) |q| {
            var r = try c.executeAndCollect(a, q, util.emptyParams(), 100);
            defer r.deinit(a);
            if (r.error_code) |code| {
                std.debug.print("setup `{s}` failed: {s}\n", .{ q, code });
                return error.SetupFailed;
            }
        }
        try expectAnswer(a, &c, "CALL geode.tenant.grant('" ++ alice ++ "', '" ++ acme ++ "') YIELD granted RETURN granted", "true");
        try expectAnswer(a, &c, "CALL geode.tenant.grant('" ++ svc ++ "', '*') YIELD granted RETURN granted", "true");
        // A grant for a user that does not exist, or a non-tenant scope, is refused.
        try expectAnswer(a, &c, "CALL geode.tenant.grant('ghost7102', '" ++ acme ++ "')", "error:42002");
        try expectAnswer(a, &c, "CALL geode.tenant.grant('" ++ bob ++ "', 'default')", "error:22023");
        try expectAnswer(a, &c, "CALL geode.tenant.grants('" ++ alice ++ "') YIELD scope RETURN scope", acme);
    }
    // Tenant administration is admin-only.
    {
        var c = (try quic(a, &srv, bob, password, null)).?;
        defer c.deinit();
        try expectAnswer(a, &c, "CALL geode.tenant.grant('" ++ bob ++ "', '*')", "error:42501");
    }

    // alice: bound to acme without naming it, and when she names it.
    {
        var c = (try quic(a, &srv, alice, password, null)) orelse return error.AliceRefused;
        defer c.deinit();
        try expectAnswer(a, &c, "CREATE (:T7102 {k: 1})", "none");
        try expectAnswer(a, &c, count_query, "1");
    }
    {
        var c = (try quic(a, &srv, alice, password, acme)) orelse return error.AliceRefused;
        defer c.deinit();
        try expectAnswer(a, &c, count_query, "1");
    }
    // ...and refused any other tenant (the claim differs from her binding).
    try expectRefused(a, &srv, alice, globex);

    // bob: no grant. Refused any tenant; unscoped, strict tenancy refuses reads.
    try expectRefused(a, &srv, bob, acme);
    {
        var c = (try quic(a, &srv, bob, password, null)) orelse return error.BobRefused;
        defer c.deinit();
        try expectAnswer(a, &c, count_query, "error:42501");
    }

    // svc ('*'): binds whichever tenant it names, each scoped to its own rows.
    {
        var c = (try quic(a, &srv, svc, password, acme)) orelse return error.SvcRefused;
        defer c.deinit();
        try expectAnswer(a, &c, count_query, "1");
    }
    {
        var c = (try quic(a, &srv, svc, password, globex)) orelse return error.SvcRefused;
        defer c.deinit();
        try expectAnswer(a, &c, count_query, "0");
    }

    // The admin: no grant, tenant unregistered -> refused; registered -> bound.
    try testing.expect((try quic(a, &srv, util.defaultUsername(), util.defaultPassword(), acme)) == null);
    {
        var c = try admin(a, &srv);
        defer c.deinit();
        try expectAnswer(a, &c, "CALL geode.tenant.create('" ++ acme ++ "') YIELD created RETURN created", "true");
        try expectAnswer(a, &c, "CALL geode.tenant.revoke('" ++ svc ++ "', '*') YIELD revoked RETURN revoked", "true");
    }
    {
        var c = (try quic(a, &srv, util.defaultUsername(), util.defaultPassword(), acme)) orelse return error.AdminSelectRefused;
        defer c.deinit();
        try expectAnswer(a, &c, count_query, "1");
    }
    // A revoked grant binds nothing.
    try expectRefused(a, &srv, svc, acme);

    // DROP USER takes the user's grants with it.
    {
        var c = try admin(a, &srv);
        defer c.deinit();
        const dropped = try answer(a, &c, "DROP USER " ++ alice);
        defer a.free(dropped);
        try testing.expect(!std.mem.startsWith(u8, dropped, "error:"));
        try expectAnswer(a, &c, "CALL geode.tenant.grants('" ++ alice ++ "') YIELD scope RETURN scope", "none");
    }
}

test "SONNY-7102 the gRPC Handshake binds the tenant as QUIC HELLO does" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (!util.grpc_plaintext_served) return error.SkipZigTest;
    const a = testing.allocator;
    var srv = try Server.start(a);
    defer srv.deinit(a);
    {
        var c = try admin(a, &srv);
        defer c.deinit();
        const setup = [_][]const u8{
            "CREATE USER " ++ alice ++ " SET PASSWORD '" ++ password ++ "'",
            "ALTER USER " ++ alice ++ " SET ROLE readwrite",
            "CALL geode.tenant.grant('" ++ alice ++ "', '" ++ acme ++ "')",
        };
        for (setup) |q| {
            var r = try c.executeAndCollect(a, q, util.emptyParams(), 100);
            defer r.deinit(a);
            if (r.error_code) |code| {
                std.debug.print("setup `{s}` failed: {s}\n", .{ q, code });
                return error.SetupFailed;
            }
        }
    }
    const cases = [_]struct { user: []const u8, pass: []const u8, tenant: ?[]const u8, ok: bool }{
        .{ .user = alice, .pass = password, .tenant = acme, .ok = true },
        .{ .user = alice, .pass = password, .tenant = null, .ok = true },
        .{ .user = alice, .pass = password, .tenant = globex, .ok = false },
        // An unregistered tenant (the servers of this process share a data
        // directory, and the QUIC test registered acme7102).
        .{ .user = util.defaultUsername(), .pass = util.defaultPassword(), .tenant = "initech7102", .ok = false },
    };
    for (cases) |cs| {
        var client = try util.GrpcProtoClient.connect(a, srv.grpc_addr);
        defer client.deinit();
        var h = try client.helloWithTenant(a, cs.user, cs.pass, cs.tenant);
        defer h.deinit(a);
        if (h.success != cs.ok) {
            std.debug.print("gRPC HELLO as {s} naming {?s}: expected success={}, got {} ({s})\n", .{ cs.user, cs.tenant, cs.ok, h.success, h.error_message });
            return error.UnexpectedHello;
        }
        if (!cs.ok) try testing.expect(std.mem.indexOf(u8, h.error_message, "Tenant binding refused") != null);
    }
}
