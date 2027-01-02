// CANARY: REQ=REQ-MULTI-GRAPH-SECURITY-001; FEATURE="MultiGraphSecurity"; ASPECT=RBACGraphScope; STATUS=TESTED; TEST=geodetestlab/specs/multi_graph.yml; OWNER=security; UPDATED=2025-12-20
// Multi-Graph Security Extensions
// Extends RBAC, FLE, and Audit with graph-scoped access control

const std = @import("std");
const policy_version = @import("policy_version.zig");

// Zig 0.16 compat: std.time.milliTimestamp/timestamp/microTimestamp removed.
fn compat_milliTimestamp() i64 {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    if (comptime @import("builtin").os.tag == .linux) {
        const rc = std.os.linux.clock_gettime(.REALTIME, &ts);
        if (rc != 0) return 0;
    } else {
        const rc = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
        if (rc != 0) return 0;
    }
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}
fn compat_timestamp() i64 {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    if (comptime @import("builtin").os.tag == .linux) {
        const rc = std.os.linux.clock_gettime(.REALTIME, &ts);
        if (rc != 0) return 0;
    } else {
        const rc = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
        if (rc != 0) return 0;
    }
    return @as(i64, ts.sec);
}
fn compat_microTimestamp() i64 {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    if (comptime @import("builtin").os.tag == .linux) {
        const rc = std.os.linux.clock_gettime(.REALTIME, &ts);
        if (rc != 0) return 0;
    } else {
        const rc = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
        if (rc != 0) return 0;
    }
    return @as(i64, ts.sec) * 1_000_000 + @divTrunc(@as(i64, ts.nsec), 1_000);
}
const Allocator = std.mem.Allocator;
const auth = @import("geode_auth");

// ============================================================================
// Graph-Scoped RBAC
// ============================================================================

/// Graph-scoped role assignment
/// Allows users to have different roles in different graphs
pub const GraphRoleAssignment = struct {
    user_id: auth.UserId,
    role_id: auth.RoleId,
    graph_name: []const u8,
    granted_at: i64,
    granted_by: ?auth.UserId,
};

/// Graph-scoped permission
/// Extends base Permission with graph context
pub const GraphPermission = struct {
    id: auth.PermissionId,
    name: []const u8,
    graph_name: ?[]const u8, // null = all graphs (global permission)
    resource: []const u8,
    action: auth.Action,
    conditions: ?[]const u8,
    created_at: i64,
};

/// Composite key for graph-scoped role lookups
pub const GraphRoleKey = struct {
    user_id: auth.UserId,
    graph_name_hash: u64,

    pub fn init(user_id: auth.UserId, graph_name: []const u8) GraphRoleKey {
        return .{
            .user_id = user_id,
            .graph_name_hash = std.hash.Wyhash.hash(0, graph_name),
        };
    }
};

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

    /// Graph-scoped role assignments: (user_id, graph_hash) -> roles
    graph_user_roles: std.AutoHashMap(GraphRoleKey, std.ArrayList(auth.RoleId)),

    /// Global role assignments (apply to all graphs)
    global_user_roles: std.AutoHashMap(auth.UserId, std.ArrayList(auth.RoleId)),

    /// Role permissions (unchanged - roles have same permissions across graphs)
    role_permissions: std.AutoHashMap(auth.RoleId, std.ArrayList(auth.Permission)),

    /// Role hierarchy
    role_hierarchy: std.AutoHashMap(auth.RoleId, std.ArrayList(auth.RoleId)),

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
            .graph_user_roles = std.AutoHashMap(GraphRoleKey, std.ArrayList(auth.RoleId)).init(allocator),
            .global_user_roles = std.AutoHashMap(auth.UserId, std.ArrayList(auth.RoleId)).init(allocator),
            .role_permissions = std.AutoHashMap(auth.RoleId, std.ArrayList(auth.Permission)).init(allocator),
            .role_hierarchy = std.AutoHashMap(auth.RoleId, std.ArrayList(auth.RoleId)).init(allocator),
            .graph_user_grants = std.AutoHashMap(GraphGrantKey, void).init(allocator),
        };
    }

    pub fn deinit(self: *Self) void {
        // Free graph user roles
        var git = self.graph_user_roles.iterator();
        while (git.next()) |entry| {
            entry.value_ptr.deinit(self.allocator);
        }
        self.graph_user_roles.deinit();

        // Free global user roles
        var uit = self.global_user_roles.iterator();
        while (uit.next()) |entry| {
            entry.value_ptr.deinit(self.allocator);
        }
        self.global_user_roles.deinit();

        // Free role permissions
        var pit = self.role_permissions.iterator();
        while (pit.next()) |entry| {
            entry.value_ptr.deinit(self.allocator);
        }
        self.role_permissions.deinit();

        // Free role hierarchy
        var hit = self.role_hierarchy.iterator();
        while (hit.next()) |entry| {
            entry.value_ptr.deinit(self.allocator);
        }
        self.role_hierarchy.deinit();

        // Free grant set (keys are value types — no heap strings to free)
        self.graph_user_grants.deinit();
    }

    /// Assign a role to a user for a specific graph
    pub fn assignRoleForGraph(
        self: *Self,
        user_id: auth.UserId,
        role_id: auth.RoleId,
        graph_name: []const u8,
    ) !void {
        const key = GraphRoleKey.init(user_id, graph_name);

        if (self.graph_user_roles.getPtr(key)) |roles| {
            // Check if already assigned
            for (roles.items) |rid| {
                if (rid == role_id) return;
            }
            try roles.append(self.allocator, role_id);
        } else {
            var roles = try std.ArrayList(auth.RoleId).initCapacity(self.allocator, 1);
            try roles.append(self.allocator, role_id);
            try self.graph_user_roles.put(key, roles);
        }
    }

    /// Assign a global role (applies to all graphs)
    pub fn assignGlobalRole(
        self: *Self,
        user_id: auth.UserId,
        role_id: auth.RoleId,
    ) !void {
        if (self.global_user_roles.getPtr(user_id)) |roles| {
            for (roles.items) |rid| {
                if (rid == role_id) return;
            }
            try roles.append(self.allocator, role_id);
        } else {
            var roles = try std.ArrayList(auth.RoleId).initCapacity(self.allocator, 1);
            try roles.append(self.allocator, role_id);
            try self.global_user_roles.put(user_id, roles);
        }
    }

    /// Revoke a role from a user for a specific graph
    pub fn revokeRoleForGraph(
        self: *Self,
        user_id: auth.UserId,
        role_id: auth.RoleId,
        graph_name: []const u8,
    ) !void {
        const key = GraphRoleKey.init(user_id, graph_name);

        if (self.graph_user_roles.getPtr(key)) |roles| {
            for (roles.items, 0..) |rid, i| {
                if (rid == role_id) {
                    _ = roles.swapRemove(i);
                    return;
                }
            }
        }
    }

    /// Check if user has permission for a resource in a specific graph
    pub fn hasPermission(
        self: *Self,
        user_id: auth.UserId,
        graph_name: []const u8,
        resource: []const u8,
        action: auth.Action,
    ) bool {
        // Check graph-specific roles first
        const key = GraphRoleKey.init(user_id, graph_name);
        if (self.graph_user_roles.get(key)) |roles| {
            for (roles.items) |rid| {
                if (self.checkRolePermission(rid, resource, action)) return true;
            }
        }

        // Fall back to global roles
        if (self.global_user_roles.get(user_id)) |roles| {
            for (roles.items) |rid| {
                if (self.checkRolePermission(rid, resource, action)) return true;
            }
        }

        return false;
    }

    fn checkRolePermission(self: *Self, role_id: auth.RoleId, resource: []const u8, action: auth.Action) bool {
        if (self.role_permissions.get(role_id)) |perms| {
            for (perms.items) |perm| {
                if (std.mem.eql(u8, perm.resource, resource) and (perm.action == action or perm.action == .all)) {
                    return true;
                }
            }
        }
        // Check parent roles
        if (self.role_hierarchy.get(role_id)) |parents| {
            for (parents.items) |p| {
                if (self.checkRolePermission(p, resource, action)) return true;
            }
        }
        return false;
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

    /// Remove every live grant of `user_id` (DROP USER).
    pub fn forgetUser(self: *Self, user_id: u64) void {
        {
            self.lockGrants();
            defer self.unlockGrants();
            var it = self.graph_user_grants.keyIterator();
            while (it.next()) |key| if (key.user_id == user_id) {
                self.graph_user_grants.removeByPtr(key);
            };
        }
        _ = policy_version.incrementPolicyVersion();
    }

    /// Remove every live grant on `graph_name` (DROP GRAPH).
    pub fn forgetGraph(self: *Self, graph_name: []const u8) void {
        const hash = GraphGrantKey.init(0, graph_name, 0).graph_hash;
        {
            self.lockGrants();
            defer self.unlockGrants();
            var it = self.graph_user_grants.keyIterator();
            while (it.next()) |key| if (key.graph_hash == hash) {
                self.graph_user_grants.removeByPtr(key);
            };
        }
        _ = policy_version.incrementPolicyVersion();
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

// ============================================================================
// Graph-Scoped Security Context
// ============================================================================

/// Extended security context with graph awareness
pub const GraphSecurityContext = struct {
    user: *auth.User,
    roles: []const auth.Role,
    current_graph: ?[]const u8,
    session_attributes: std.StringHashMap([]const u8),
    request_attributes: std.StringHashMap([]const u8),
    environment: auth.EnvironmentInfo,

    /// Check if context has a specific permission in the current graph
    pub fn hasPermission(self: *const GraphSecurityContext, rbac: *GraphRBACPolicy, resource: []const u8, action: auth.Action) bool {
        if (self.user.is_superuser) return true;
        const graph = self.current_graph orelse return false;
        return rbac.hasPermission(self.user.id, graph, resource, action);
    }
};

// ============================================================================
// Graph-Scoped FLE Catalog
// ============================================================================

/// Graph-scoped FLE type key
pub const GraphTypeKey = struct {
    graph_name: []const u8,
    type_name: []const u8,

    pub fn format(self: GraphTypeKey, allocator: Allocator) ![]const u8 {
        return std.fmt.allocPrint(allocator, "{s}.{s}", .{ self.graph_name, self.type_name });
    }
};

/// Graph-aware FLE schema catalog wrapper
/// Manages per-graph type encryption metadata
pub const GraphSchemaCatalog = struct {
    allocator: Allocator,
    mutex: std.Io.Mutex = std.Io.Mutex.init,

    /// Map of "graph.type" -> type metadata
    schemas: std.StringHashMap(*@import("../schema/annotations.zig").TypeMetadata),

    const Self = @This();

    pub fn init(allocator: Allocator) Self {
        return .{
            .allocator = allocator,
            .schemas = std.StringHashMap(*@import("../schema/annotations.zig").TypeMetadata).init(allocator),
        };
    }

    pub fn deinit(self: *Self) void {
        self.mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.mutex.unlock(std.Io.Threaded.global_single_threaded.io());

        var it = self.schemas.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.schemas.deinit();
    }

    /// Register a type for a specific graph
    pub fn registerTypeForGraph(
        self: *Self,
        graph_name: []const u8,
        type_name: []const u8,
        type_meta: @import("../schema/annotations.zig").TypeMetadata,
    ) !void {
        self.mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.mutex.unlock(std.Io.Threaded.global_single_threaded.io());

        const key = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ graph_name, type_name });
        errdefer self.allocator.free(key);

        if (self.schemas.contains(key)) {
            return error.TypeAlreadyExists;
        }

        const type_meta_ptr = try self.allocator.create(@import("../schema/annotations.zig").TypeMetadata);
        type_meta_ptr.* = type_meta;
        try self.schemas.put(key, type_meta_ptr);
    }

    /// Check if a field is encrypted for a type in a specific graph
    pub fn isFieldEncrypted(
        self: *Self,
        graph_name: []const u8,
        type_name: []const u8,
        field_name: []const u8,
    ) bool {
        self.mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.mutex.unlock(std.Io.Threaded.global_single_threaded.io());

        var key_buf: [512]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{s}.{s}", .{ graph_name, type_name }) catch return false;

        if (self.schemas.get(key)) |type_meta_ptr| {
            return type_meta_ptr.isFieldEncrypted(field_name);
        }
        return false;
    }

    /// Grant plaintext access for a field in a specific graph
    pub fn grantPlaintextAccessForGraph(
        self: *Self,
        graph_name: []const u8,
        type_name: []const u8,
        field_name: []const u8,
        role: []const u8,
    ) !void {
        self.mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.mutex.unlock(std.Io.Threaded.global_single_threaded.io());

        var key_buf: [512]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{s}.{s}", .{ graph_name, type_name }) catch return error.InvalidKey;

        const type_meta_ptr = self.schemas.getPtr(key) orelse return error.TypeNotFound;
        const type_meta = type_meta_ptr.*;

        const field_meta_ptr = type_meta.fields.getPtr(field_name) orelse return error.FieldNotFound;

        // Check if role already has access
        for (field_meta_ptr.visibility.to_roles) |existing| {
            if (std.mem.eql(u8, existing, role)) return;
        }

        // Add role
        const new_roles = try self.allocator.alloc([]const u8, field_meta_ptr.visibility.to_roles.len + 1);
        if (field_meta_ptr.visibility.to_roles.len > 0) {
            @memcpy(new_roles[0..field_meta_ptr.visibility.to_roles.len], field_meta_ptr.visibility.to_roles);
        }
        new_roles[field_meta_ptr.visibility.to_roles.len] = try self.allocator.dupe(u8, role);
        field_meta_ptr.visibility.to_roles = new_roles;
    }
};

// SONNY-6511: GraphAuditEvent / GraphAuditLog (a graph-scoped audit log) and
// GraphRBACPolicy.getRolesForGraph were deleted: they did not compile on Zig
// 0.16 and nothing called them. Graph-scoped audit events go through the
// server audit logger (src/security/audit.zig).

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

test "GraphRBACPolicy - assign and check graph-scoped roles" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var rbac = GraphRBACPolicy.init(allocator);
    defer rbac.deinit();

    // Assign role to user for graph1
    try rbac.assignRoleForGraph(1, 100, "graph1");

    // Add permission to the role
    var perms = try std.ArrayList(auth.Permission).initCapacity(allocator, 1);
    try perms.append(allocator, .{
        .id = 1,
        .name = "read_nodes",
        .resource = "node",
        .action = .read,
        .conditions = null,
        .created_at = 0,
    });
    try rbac.role_permissions.put(100, perms);

    // User should have permission in graph1
    try testing.expect(rbac.hasPermission(1, "graph1", "node", .read));

    // User should NOT have permission in graph2
    try testing.expect(!rbac.hasPermission(1, "graph2", "node", .read));
}

test "GraphRBACPolicy - global roles apply to all graphs" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var rbac = GraphRBACPolicy.init(allocator);
    defer rbac.deinit();

    // Assign global admin role
    try rbac.assignGlobalRole(1, 1);

    // Add all permission to the role
    var perms = try std.ArrayList(auth.Permission).initCapacity(allocator, 1);
    try perms.append(allocator, .{
        .id = 1,
        .name = "admin",
        .resource = "node",
        .action = .all,
        .conditions = null,
        .created_at = 0,
    });
    try rbac.role_permissions.put(1, perms);

    // User should have permission in any graph
    try testing.expect(rbac.hasPermission(1, "graph1", "node", .read));
    try testing.expect(rbac.hasPermission(1, "graph2", "node", .read));
    try testing.expect(rbac.hasPermission(1, "any_graph", "node", .delete));
}

test "GraphRBACPolicy - revoke graph role" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var rbac = GraphRBACPolicy.init(allocator);
    defer rbac.deinit();

    // Assign and then revoke
    try rbac.assignRoleForGraph(1, 100, "graph1");

    var perms = try std.ArrayList(auth.Permission).initCapacity(allocator, 1);
    try perms.append(allocator, .{
        .id = 1,
        .name = "read",
        .resource = "node",
        .action = .read,
        .conditions = null,
        .created_at = 0,
    });
    try rbac.role_permissions.put(100, perms);

    try testing.expect(rbac.hasPermission(1, "graph1", "node", .read));

    try rbac.revokeRoleForGraph(1, 100, "graph1");

    try testing.expect(!rbac.hasPermission(1, "graph1", "node", .read));
}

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

test "GraphRBACPolicy - graph binding authorization check" {
    // Simulates the RBAC check performed during HELLO graph binding.
    // When a user has an explicit graph assignment with read permission, access is granted.
    // When a user has an explicit graph assignment WITHOUT read permission, access is denied.
    // When no explicit assignment exists, access falls through to global role (allowed).
    const testing = std.testing;
    const allocator = testing.allocator;

    var rbac = GraphRBACPolicy.init(allocator);
    defer rbac.deinit();

    const user_alice = std.hash.Wyhash.hash(0, "alice");
    const user_bob = std.hash.Wyhash.hash(0, "bob");
    const role_reader: u64 = 200;
    const role_none: u64 = 201; // A role with no permissions

    // Set up role_reader with read permission on "graph" resource
    var read_perms = try std.ArrayList(auth.Permission).initCapacity(allocator, 1);
    try read_perms.append(allocator, .{ .id = 1, .name = "graph_read", .resource = "graph", .action = .read, .conditions = null, .created_at = 0 });
    try rbac.role_permissions.put(role_reader, read_perms);

    // role_none has no permissions (empty)
    var no_perms = std.ArrayList(auth.Permission).empty;
    _ = &no_perms; // suppress unused warning
    try rbac.role_permissions.put(role_none, no_perms);

    // Alice gets reader role on "sales_graph"
    try rbac.assignRoleForGraph(user_alice, role_reader, "sales_graph");

    // Bob gets a role with no permissions on "sales_graph" (explicitly denied)
    try rbac.assignRoleForGraph(user_bob, role_none, "sales_graph");

    // Alice can read sales_graph
    try testing.expect(rbac.hasPermission(user_alice, "sales_graph", "graph", .read));
    // Alice cannot read other_graph (no assignment, falls through — returns false from RBAC)
    try testing.expect(!rbac.hasPermission(user_alice, "other_graph", "graph", .read));

    // Bob cannot read sales_graph (explicit assignment but no read permission)
    try testing.expect(!rbac.hasPermission(user_bob, "sales_graph", "graph", .read));

    // Check that explicit assignment exists for bob+sales_graph (used by handler to deny)
    const bob_key = GraphRoleKey.init(user_bob, "sales_graph");
    try testing.expect(rbac.graph_user_roles.get(bob_key) != null);

    // No explicit assignment for alice on other_graph (handler falls through to global role)
    const alice_other_key = GraphRoleKey.init(user_alice, "other_graph");
    try testing.expect(rbac.graph_user_roles.get(alice_other_key) == null);
}
