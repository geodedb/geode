// CANARY: REQ=REQ-SONNY-7102-STRICT-PRODUCTION-DEFAULT; FEATURE="StrictTenancyAutoDefault"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_sonny7102_strict_default.zig; OWNER=security; UPDATED=2026-12-04
//
// SONNY-7102: strict tenancy is the production default, including tenants
// created at runtime.
//
// GAP-0848 turned strict tenancy on only when a non-default tenant was
// already registered at startup: production mode was never consulted, and a
// tenant created at runtime left a permissive server permissive.
//
//   * the resolver: GEODE_ENV=production resolves strict unless
//     GEODE_PERMISSIVE_TENANCY=1 opts out; explicit --strict-tenancy always
//     wins; the GAP-0848 multi-tenant rule is unchanged;
//   * a tenant created at runtime turns strict on when the server armed it,
//     never for "default", never when not armed (permissive opt-out);
//   * a real `geode serve` with GEODE_ENV=production refuses an unscoped
//     read; one without it serves the read until `geode.tenant.create`, and
//     refuses it right after.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");

const tenancy = geode.tenancy;

test "SONNY-7102 isProductionEnv reads GEODE_ENV=production, any case" {
    try testing.expect(tenancy.isProductionEnv("production"));
    try testing.expect(tenancy.isProductionEnv("PRODUCTION"));
    try testing.expect(tenancy.isProductionEnv(" Production\n"));
    try testing.expect(!tenancy.isProductionEnv(null));
    try testing.expect(!tenancy.isProductionEnv("development"));
    try testing.expect(!tenancy.isProductionEnv(""));
}

test "SONNY-7102 resolver: production mode resolves strict unless explicitly opted out" {
    const R = tenancy.StrictResolution;
    const cases = [_]struct { explicit: bool, prod: bool, multi: bool, permissive: bool, strict: bool, reason: R }{
        .{ .explicit = true, .prod = false, .multi = false, .permissive = true, .strict = true, .reason = .explicit_strict },
        .{ .explicit = true, .prod = true, .multi = true, .permissive = true, .strict = true, .reason = .explicit_strict },
        .{ .explicit = false, .prod = true, .multi = false, .permissive = false, .strict = true, .reason = .auto_strict_production },
        .{ .explicit = false, .prod = true, .multi = true, .permissive = false, .strict = true, .reason = .auto_strict_production },
        .{ .explicit = false, .prod = true, .multi = false, .permissive = true, .strict = false, .reason = .explicit_permissive_override },
        .{ .explicit = false, .prod = false, .multi = true, .permissive = false, .strict = true, .reason = .auto_strict_multi_tenant },
        .{ .explicit = false, .prod = false, .multi = true, .permissive = true, .strict = false, .reason = .explicit_permissive_override },
        .{ .explicit = false, .prod = false, .multi = false, .permissive = false, .strict = false, .reason = .single_tenant_permissive },
    };
    for (cases) |c| {
        const r = tenancy.resolveEffectiveStrictTenancyForPosture(c.explicit, c.prod, c.multi, c.permissive);
        try testing.expectEqual(c.strict, r.strict);
        try testing.expectEqual(c.reason, r.reason);
    }
}

test "SONNY-7102 a tenant created at runtime turns strict tenancy on when armed" {
    defer {
        tenancy.setStrictTenancy(false);
        tenancy.setAutoStrictOnTenantCreate(false);
    }
    // Not armed (GEODE_PERMISSIVE_TENANCY opt-out, or in-process use): nothing changes.
    tenancy.setStrictTenancy(false);
    tenancy.setAutoStrictOnTenantCreate(false);
    try testing.expect(!tenancy.noteTenantCreated("acme"));
    try testing.expect(!tenancy.isStrictTenancy());

    tenancy.setAutoStrictOnTenantCreate(true);
    // The "default" sentinel is no tenant.
    try testing.expect(!tenancy.noteTenantCreated("default"));
    try testing.expect(!tenancy.isStrictTenancy());
    try testing.expect(tenancy.noteTenantCreated("acme"));
    try testing.expect(tenancy.isStrictTenancy());
    // Already strict: no second flip.
    try testing.expect(!tenancy.noteTenantCreated("globex"));
}

// ---------------------------------------------------------------------------
// Real servers
// ---------------------------------------------------------------------------

const Server = struct {
    handle: util.ServerHandle,
    addr: []u8,

    fn start(a: std.mem.Allocator, env: []const []const u8) !Server {
        const port = try util.getRandomPort();
        const addr = try util.formatAddr(a, port);
        errdefer a.free(addr);
        var handle = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr }, env);
        errdefer handle.deinit();
        try util.waitForServerReady(a, addr, 30000);
        return .{ .handle = handle, .addr = addr };
    }

    fn deinit(self: *Server, a: std.mem.Allocator) void {
        self.handle.deinit();
        a.free(self.addr);
    }

    fn admin(self: *const Server, a: std.mem.Allocator) !util.QuicProtoClient {
        var client = try util.QuicProtoClient.connect(a, self.addr);
        errdefer client.deinit();
        client.watchServerLiveness(self.handle.child.id.?);
        var hello = try client.helloWith(a, util.defaultUsername(), util.defaultPassword(), null, null);
        defer hello.deinit(a);
        if (!hello.success) return error.HelloRefused;
        return client;
    }
};

/// "ok" or "error:<code>".
fn outcome(a: std.mem.Allocator, c: *util.QuicProtoClient, query: []const u8) ![]u8 {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 100);
    defer r.deinit(a);
    if (r.error_code) |code| return std.fmt.allocPrint(a, "error:{s}", .{code});
    return a.dupe(u8, "ok");
}

fn expectOutcome(a: std.mem.Allocator, c: *util.QuicProtoClient, query: []const u8, want: []const u8) !void {
    const got = try outcome(a, c, query);
    defer a.free(got);
    if (!std.mem.eql(u8, got, want)) {
        std.debug.print("`{s}`: expected {s}, got {s}\n", .{ query, want, got });
        return error.UnexpectedOutcome;
    }
}

const unscoped_read = "MATCH (n:S7102) RETURN count(n)";

test "SONNY-7102 a production server (GEODE_ENV=production) refuses an unscoped read by default" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var srv = try Server.start(a, &.{ "GEODE_ENV=production", "GEODE_TLS_AUTOGENERATE_CERT=1", "GEODE_ALLOW_INSECURE_TLS=1" });
    defer srv.deinit(a);
    var c = try srv.admin(a);
    defer c.deinit();
    try expectOutcome(a, &c, unscoped_read, "error:42501");
}

test "SONNY-7102 a production server with GEODE_PERMISSIVE_TENANCY=1 serves an unscoped read" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var srv = try Server.start(a, &.{ "GEODE_ENV=production", "GEODE_TLS_AUTOGENERATE_CERT=1", "GEODE_ALLOW_INSECURE_TLS=1", "GEODE_PERMISSIVE_TENANCY=1" });
    defer srv.deinit(a);
    var c = try srv.admin(a);
    defer c.deinit();
    try expectOutcome(a, &c, unscoped_read, "ok");
}

test "SONNY-7102 a tenant created at runtime makes a permissive server strict at once" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var srv = try Server.start(a, &.{});
    defer srv.deinit(a);
    var c = try srv.admin(a);
    defer c.deinit();
    try expectOutcome(a, &c, unscoped_read, "ok");
    try expectOutcome(a, &c, "CALL geode.tenant.create('t7102')", "ok");
    try expectOutcome(a, &c, unscoped_read, "error:42501");
}
