// CANARY: REQ=REQ-MULTI-GRAPH-SECURITY-001; FEATURE="MultiGraphSecurity"; ASPECT=ExplicitGraphGrants; STATUS=TESTED; TEST=tests/e2e_multi_graph_security.zig; OWNER=security; UPDATED=2027-01-02
// Explicit per-graph privilege grants used by server authorization.
// FLE and audit are implemented in their respective production modules.

const std = @import("std");
const policy_version = @import("policy_version.zig");

const Allocator = std.mem.Allocator;

// CANARY: REQ=REQ-AUTH-GRAPH-PERSIST-037; FEATURE="AuthDDLPersistence"; ASPECT=GraphGrantKey; STATUS=IMPL; OWNER=security; UPDATED=2026-05-12
/// Composite key for per-graph explicit privilege grants (distinct from role-based access).
/// action: 0=read, 1=write, 2=schema
pub const GraphGrantKey = struct {
    user_id: u64,
    graph_hash: u64,
    action: u8,

    pub fn init(user_id: u64, graph_name: []const u8, action: u8) GraphGrantKey {
        return .{
            .user_id = user_id,
            .graph_hash = std.hash.Wyhash.hash(0, graph_name),
            .action = action,
        };
    }
};

/// Bulk-load entry for hydrating graph grants at startup (P7).
/// A local struct avoids importing user_storage from this module.
pub const GraphGrantLoadEntry = struct {
    user_id: u64,
    graph_name: []const u8,
    action: u8,
};

/// Graph-aware RBAC policy manager
pub const GraphRBACPolicy = struct {
    allocator: Allocator,

    // CANARY: REQ=REQ-AUTH-GRAPH-PERSIST-038; FEATURE="AuthDDLPersistence"; ASPECT=GraphUserGrantsField; STATUS=IMPL; OWNER=security; UPDATED=2026-05-12
    /// Per-graph explicit privilege grants: (user_id, graph_hash, action) -> present.
    /// action: 0=read, 1=write, 2=schema. Distinct from role-based access.
    graph_user_grants: std.AutoHashMap(GraphGrantKey, void),
    /// Guards `graph_user_grants`. REQ-SEC-PER-GRAPH-GRANTS: gps.decide reads
    /// grants on every connection's request (read, write and schema gates,
    /// not only bind), while a GRANT or REVOKE on another connection may
    /// rehash the map.
    grants_mutex: std.Io.Mutex = std.Io.Mutex.init,

    const Self = @This();

    pub fn init(allocator: Allocator) Self {
        return .{
            .allocator = allocator,
            .graph_user_grants = std.AutoHashMap(GraphGrantKey, void).init(allocator),
        };
    }

    pub fn deinit(self: *Self) void {
        self.graph_user_grants.deinit();
    }

    // CANARY: REQ=REQ-AUTH-GRAPH-PERSIST-039; FEATURE="AuthDDLPersistence"; ASPECT=GrantGraphPermission; STATUS=IMPL; OWNER=security; UPDATED=2026-05-12
    /// Record an explicit per-graph privilege grant for a user (idempotent).
    /// action: 0=read, 1=write, 2=schema
    pub fn grantGraphPermission(self: *Self, user_id: u64, graph_name: []const u8, action: u8) !void {
        const key = GraphGrantKey.init(user_id, graph_name, action);
        const had = blk: {
            self.lockGrants();
            defer self.unlockGrants();
            break :blk try self.graph_user_grants.fetchPut(key, {});
        };
        // After the change, so a decision cached under the old version
        // cannot be served once the version moves.
        if (had == null) _ = policy_version.incrementPolicyVersion();
    }

    // CANARY: REQ=REQ-AUTH-GRAPH-PERSIST-040; FEATURE="AuthDDLPersistence"; ASPECT=RevokeGraphPermission; STATUS=IMPL; OWNER=security; UPDATED=2026-05-12
    /// Remove an explicit per-graph privilege grant for a user.
    /// Returns true if the grant was present (and removed), false if it was absent.
    ///
    /// A change bumps the GPS policy version. gps.decide caches decisions keyed
    /// by (auth_version, policy_version, ...), and a grant changes neither the
    /// user's auth_version nor a policy: without the bump a revoked READ grant
    /// kept allowing bind_graph from the cache, so the user went on reading the
    /// graph until restart, and a deny cached before a GRANT outlived it.
    pub fn revokeGraphPermission(self: *Self, user_id: u64, graph_name: []const u8, action: u8) bool {
        const key = GraphGrantKey.init(user_id, graph_name, action);
        const removed = blk: {
            self.lockGrants();
            defer self.unlockGrants();
            break :blk self.graph_user_grants.remove(key);
        };
        if (removed) _ = policy_version.incrementPolicyVersion();
        return removed;
    }

    // CANARY: REQ=REQ-AUTH-GRAPH-PERSIST-041; FEATURE="AuthDDLPersistence"; ASPECT=HasGraphGrant; STATUS=IMPL; OWNER=security; UPDATED=2026-05-12
    /// Return true if the user has an explicit per-graph privilege grant.
    /// action: 0=read, 1=write, 2=schema
    pub fn hasGraphGrant(self: *Self, user_id: u64, graph_name: []const u8, action: u8) bool {
        const key = GraphGrantKey.init(user_id, graph_name, action);
        self.lockGrants();
        defer self.unlockGrants();
        return self.graph_user_grants.contains(key);
    }

    fn lockGrants(self: *Self) void {
        self.grants_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    }

    fn unlockGrants(self: *Self) void {
        self.grants_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    }

    // CANARY: REQ=REQ-AUTH-GRAPH-PERSIST-025; FEATURE="AuthDDLPersistence"; ASPECT=LoadGraphGrants; STATUS=IMPL; OWNER=security; UPDATED=2026-05-11
    /// Bulk-insert graph grants from startup hydration (P7).
    /// Translates GraphGrantLoadEntry records (local type) into internal keys.
    pub fn loadGraphGrants(self: *Self, records: []const GraphGrantLoadEntry) !void {
        for (records) |rec| {
            try self.grantGraphPermission(rec.user_id, rec.graph_name, rec.action);
        }
    }
};

// SONNY-6516: removed unreachable graph-role assignments, GraphSecurityContext,
// and GraphSchemaCatalog / GraphTypeKey. Live explicit per-graph grants remain;
// production FLE metadata uses schema/fle_catalog.zig.
// SONNY-6511: GraphAuditEvent / GraphAuditLog and getRolesForGraph were
// removed as unreachable; graph-scoped audit events use security/audit.zig.

// ============================================================================
// Global RBAC Policy Instance
// GAP-0283: Singleton graph RBAC policy for production use.
// Set during server startup; accessed by QUIC/gRPC handlers and stored procedures.
// CANARY: REQ=REQ-MULTI-GRAPH-RBAC-WIRE-005; FEATURE="GraphRBACEnforcement"; ASPECT=GlobalSingleton; STATUS=IMPL; OWNER=security; UPDATED=2026-04-01
// ============================================================================

var g_graph_rbac_policy: ?*GraphRBACPolicy = null;

/// Set the global graph RBAC policy (called from server initialization).
pub fn setGlobalPolicy(policy: ?*GraphRBACPolicy) void {
    g_graph_rbac_policy = policy;
}

/// Get the global graph RBAC policy.
pub fn getGlobalPolicy() ?*GraphRBACPolicy {
    return g_graph_rbac_policy;
}

// ============================================================================
// Tests
// ============================================================================

test "GraphRBACPolicy - global policy singleton" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Initially null
    try testing.expect(getGlobalPolicy() == null);

    var rbac = GraphRBACPolicy.init(allocator);
    defer rbac.deinit();

    setGlobalPolicy(&rbac);
    try testing.expect(getGlobalPolicy() != null);
    try testing.expect(getGlobalPolicy() == &rbac);

    // Clean up global state for other tests
    setGlobalPolicy(null);
    try testing.expect(getGlobalPolicy() == null);
}
