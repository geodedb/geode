//! Audit 2026-12-22, the security review of the access-control fixes, in
//! process: I-2 (a deny that stops the bind stops the read), I-3 (grants and
//! ids of removed users, over a real AuthGraphManager and store) and M-6 (a
//! session whose user is no longer stored).
//!
//! CANARY: REQ=REQ-AUDIT-2026-12-22-USER-RECORDS; FEATURE="AuthDDLPersistence"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_access_review_unit.zig; OWNER=security; UPDATED=2026-12-22
const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const agm_mod = @import("auth_graph_manager");
const hydration = @import("auth_startup_hydration");
const AuthGraphManager = agm_mod.AuthGraphManager;
const graph_store = geode.graph_store;
const user_mgmt = geode.user_management;
const dc = geode.security.decision_cache;
const policy_catalog = geode.security.policy_catalog;
const principal_mod = geode.security.principal;

const KEY = [_]u8{0x31} ** 32;

fn principal(username: []const u8, roles: []const []const u8) principal_mod.Principal {
    return .{
        .user_id = 1,
        .username = username,
        .session_id = null,
        .tenant_id = null,
        .active_graph = null,
        .roles = roles,
        .custom_roles = &.{},
        .auth_method = .password,
        .auth_version = 2,
        .mfa_state = .none,
        .elevation_until = null,
        .api_key_id = null,
        .certificate_subject = null,
        .risk_context = principal_mod.RiskContext.unknown,
        .attributes = principal_mod.AttributeMap.emptySentinel(),
        .source = .test_harness,
    };
}

test "I-2: a session is refused on a graph its user may not bind, or a deny names" {
    var cache = dc.DecisionCache.init(testing.allocator, 64);
    defer cache.deinit();
    var catalog = policy_catalog.PolicyCatalog.init(testing.allocator);
    defer catalog.deinit();
    dc.setGlobalCache(&cache);
    defer dc.clearGlobalCache();
    policy_catalog.setGlobalCatalog(&catalog);
    defer policy_catalog.clearGlobalCatalog();
    const strict_was = geode.tenancy.isStrictTenancy();
    defer geode.tenancy.setStrictTenancy(strict_was);
    geode.tenancy.setStrictTenancy(false);

    const statements = [_][]const u8{ "MATCH (n) RETURN n", "CREATE (:T {k: 1})", "MATCH (n) SET n.k = 2", "CALL db.labels() YIELD label" };
    // ReadWrite binds any graph while tenancy is permissive, and none
    // without a grant once it is strict.
    const p = principal("erin", &.{"ReadWrite"});
    for (statements) |q| try testing.expect(try readPermitted(&p, q, "g1"));
    geode.tenancy.setStrictTenancy(true);
    for (statements) |q| {
        try testing.expect(!try readPermitted(&p, q, "g1"));
        try testing.expect(try readPermitted(&p, q, "default"));
    }
    // Leaving the graph, and a statement that reads no store, stay possible.
    try testing.expect(try readPermitted(&p, "USE GRAPH default", "g1"));
    try testing.expect(try readPermitted(&p, "RETURN 1", "g1"));
    geode.tenancy.setStrictTenancy(false);

    // A deny added while the session is on the graph.
    const read = [_]policy_catalog.Action{.read};
    try catalog.addPolicy(.{ .name = "no_g1", .scope_graph = "g1", .actions = &read, .effect = .deny, .expression_source = "true", .enabled = true });
    for (statements) |q| {
        try testing.expect(!try readPermitted(&p, q, "g1"));
        try testing.expect(try readPermitted(&p, q, "g2"));
    }
}

fn readPermitted(p: *const principal_mod.Principal, query: []const u8, graph: []const u8) !bool {
    var parsed = try geode.parseGql(query, testing.allocator);
    defer parsed.deinit();
    const analysis = geode.query_traits.analyzeRequest(&parsed.program);
    return geode.execution.session_graph.programReadPermitted(testing.allocator, p, &parsed.program, &analysis, graph, "default");
}

const World = struct {
    store: graph_store.GraphStore,
    agm: AuthGraphManager,

    fn init(self: *World) !void {
        self.store = try graph_store.GraphStore.init(testing.allocator);
        errdefer self.store.deinit();
        self.agm = try AuthGraphManager.init(testing.allocator, &self.store);
        self.agm.hmac_key = KEY;
    }

    /// The manager a restart opens over the same records.
    fn restart(self: *World) !void {
        self.agm.deinit();
        self.agm = try AuthGraphManager.init(testing.allocator, &self.store);
        self.agm.hmac_key = KEY;
        try self.agm.verifyChain(&KEY);
    }

    fn deinit(self: *World) void {
        self.agm.deinit();
        self.store.deinit();
    }

    fn user(self: *World, name: []const u8) !u64 {
        return self.agm.createUser(&KEY, name, "", "not_a_real_hash", false);
    }

    fn grants(self: *World) !usize {
        const g = try self.agm.listGraphGrants(testing.allocator);
        defer testing.allocator.free(g);
        const f = try self.agm.listFleRoleGrants(testing.allocator);
        defer testing.allocator.free(f);
        return g.len + f.len;
    }
};

test "I-3: a removed user's grants go with its record, and its id is not used again" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const ada = try w.user("ada1222");
    const bob = try w.user("bob1222");
    try w.agm.grantUserGraphPermission(&KEY, ada, "g1", 0);
    try w.agm.grantUserGraphPermission(&KEY, bob, "g1", 0);
    try w.agm.grantUserGraphPermission(&KEY, bob, "g2", 1);
    try w.agm.grantUserFleRole(&KEY, bob, "pii_reader");
    // What the offline `geode user delete` calls.
    try w.agm.storage.removeUser(bob);
    try w.agm.sealChain(&KEY);
    try testing.expectEqual(@as(usize, 1), try w.grants());
    try w.restart();
    try testing.expectEqual(@as(usize, 1), try w.grants());
    const eve = try w.user("eve1222");
    try testing.expect(eve > bob);
    try w.agm.removeUser(&KEY, eve);
    try w.agm.removeUser(&KEY, ada);
    try w.restart();
    // No user is left, and no id comes back.
    try testing.expect(try w.user("flo1222") > eve);
    try w.agm.verifyChain(&KEY);
}

test "I-3: a grant left by an earlier version goes at startup, and the chain verifies" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const ada = try w.user("ada1222");
    try w.agm.grantUserGraphPermission(&KEY, ada, "g1", 0);
    try w.agm.grantUserFleRole(&KEY, ada, "pii_reader");
    // A user dropped by a version that left its grants: ids 40 and 41.
    try w.agm.grantUserGraphPermission(&KEY, 40, "g1", 0);
    try w.agm.grantUserGraphPermission(&KEY, 41, "g2", 1);
    try w.agm.grantUserFleRole(&KEY, 41, "pii_reader");
    try w.restart();
    if (!@hasDecl(hydration, "removeOrphanedUserRecords")) return error.OrphansAreKept;
    try testing.expectEqual(@as(usize, 3), try hydration.removeOrphanedUserRecords(testing.allocator, &w.agm));
    try testing.expectEqual(@as(usize, 2), try w.grants());
    try w.restart();
    try testing.expectEqual(@as(usize, 0), try hydration.removeOrphanedUserRecords(testing.allocator, &w.agm));
    try testing.expectEqual(@as(usize, 2), try w.grants());
    try testing.expect(try w.user("eve1222") > 41);
}

/// The resolver callbacks `server_init` installs, over a real manager.
const Stored = struct {
    fn lookup(_: ?*anyopaque, _: std.mem.Allocator, _: []const u8) anyerror!?user_mgmt.User {
        return null; // `isSessionAuthCurrentCached` finds the user cached.
    }
    fn hasUsers(ctx: ?*anyopaque) anyerror!bool {
        return of(ctx).hasAuthRecords();
    }
    fn identity(ctx: ?*anyopaque, username: []const u8) anyerror!?user_mgmt.AccountIdentity {
        const rec = of(ctx).storage.getUserByUsername(username) orelse return null;
        return .{ .user_id = rec.id, .auth_version = rec.auth_version };
    }
    fn of(ctx: ?*anyopaque) *AuthGraphManager {
        return @ptrCast(@alignCast(ctx.?));
    }
};

test "M-6: a session whose user is not stored any more is not current" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try user_mgmt.initUserStore(testing.allocator);
    defer user_mgmt.deinitUserStore();
    try user_mgmt.createUser(testing.allocator, "ghost1222", "Correct Horse Battery Staple 1222", "", .ReadWrite, false);
    var epoch: u64 = 0;
    // Nothing is stored in this process: the cached account is the account.
    try testing.expect(try user_mgmt.isSessionAuthCurrentCached("ghost1222", 0, 1, &epoch));

    user_mgmt.setPersistentUserResolver(.{ .ctx = @ptrCast(&w.agm), .lookup_fn = &Stored.lookup, .has_users_fn = &Stored.hasUsers, .identity_fn = &Stored.identity });
    defer user_mgmt.setPersistentUserResolver(null);
    try testing.expect(!try user_mgmt.isSessionAuthCurrentCached("ghost1222", 0, 1, &epoch));
}
