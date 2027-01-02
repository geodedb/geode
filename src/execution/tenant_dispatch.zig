/// Tenant Lifecycle Dispatch Module (GAP-0839)
///
/// Handles routing for the `geode.tenant.*` procedure family — the native GQL
/// surface for tenant provisioning / lifecycle. This is the direct analog of
/// `ts_dispatch.zig` (`geode.ts.*`) and `fts_dispatch.zig` (`geode.fts.*`):
/// row-returning and mutating operations are exposed via the ISO/IEC
/// 39075:2024 `CALL <proc>(args) [YIELD …]` surface, returning ordinary
/// `ExecutionResult{ columns, rows }` tables that flow over the same in-process
/// / QUIC / gRPC result encoder as every other procedure — no client or
/// transport change, no grammar change (runtime dotted-name dispatch).
///
/// Before this family, a tenant only "existed" implicitly by data being tagged
/// with its `tenant_id`. There was NO create/list/show/drop lifecycle, no
/// production seam to populate the GAP-0838 tenant hierarchy, and no production
/// path to configure per-tenant quotas (GAP-0289 `setQuota` was tests-only).
///
/// Procedures:
///   - geode.tenant.create(tenant_id[, parent])   → YIELD tenant_id, parent, created
///   - geode.tenant.list()                         → YIELD tenant_id, parent, active,
///                                                          max_connections, max_concurrent_queries
///   - geode.tenant.show(tenant_id)                → YIELD tenant_id, parent, active,
///                                                          max_connections, max_concurrent_queries
///   - geode.tenant.drop(tenant_id)                → YIELD tenant_id, dropped
///   - geode.tenant.set_quota(tenant_id, max_connections, max_concurrent_queries,
///                            max_graphs, max_nodes_per_graph) → YIELD tenant_id, updated
///   - geode.tenant.backfill_edge_tags([dry_run])  → YIELD edge_id, graph, edge_type,
///                                                          edge_tenant, from_tenant,
///                                                          to_tenant, action, reason
///     (SONNY-2693: re-tags the `default` edges between two nodes of one
///     tenant and reports every other edge whose tags disagree)
///   - geode.tenant.grant(username, scope)         → YIELD username, scope, granted
///   - geode.tenant.revoke(username, scope)        → YIELD username, scope, revoked
///   - geode.tenant.grants([username])             → YIELD username, scope
///     (SONNY-7102 / GAP-0818: tenant-binding grants. `scope` is a tenant id
///     or '*' (any tenant). Under strict tenancy a session's HELLO tenant is
///     bound only as its principal's grants allow — see
///     src/security/tenant_binding.zig. Durable in the tenant registry,
///     admin_tenant only, every grant and revoke audited.)
///
/// Wiring (the load-bearing integrations):
///   - create / create-with-parent registers the tenant in the DURABLE
///     `tenant_registry` (survives restart) AND calls GAP-0838's
///     `HierarchyManager.addTenant(tenant_id, parent)` on the global expr-RLS
///     engine — this is the production population seam GAP-0838 deferred.
///   - set_quota (and create with a later set_quota) calls
///     `tenant_quota.setQuota(...)` on the global quota manager, so per-tenant
///     quotas become configurable in PRODUCTION (closing the tests-only gap).
///
/// Authorization + audit (fail-closed): EVERY procedure in this family — read
/// AND write — is gated on the `admin_tenant` GPS action via `gps.decide()`
/// before any registry mutation or read. Tenant administration is admin-only;
/// an unauthorized caller is rejected with `error.Unauthorized`. This is in
/// ADDITION to the generic procedure gate in procedure_registry (which only
/// maps to .read/.write and would wrongly admit any Write user to a mutating
/// tenant op). The explicit admin_tenant gate here is the real control.
const std = @import("std");
const ast = @import("../gql/ast.zig");
const value_types = @import("../value_types.zig");

const execution = @import("../execution.zig");
const execution_helpers = @import("execution_helpers.zig");
const filterYieldColumns = execution_helpers.filterYieldColumns;
const ExecutionResult = execution.ExecutionResult;
const ExecutionContext = execution.ExecutionContext;

const gps = @import("../security/gps.zig");
const principal_mod = @import("../security/principal.zig");
const user_mgmt = @import("../security/user_management.zig");
const request_check = @import("../security/request_check.zig");
const policy_version = @import("../security/policy_version.zig");
const statement_undo = @import("../statement_undo.zig");
const undo_conflicts = @import("../undo_conflicts.zig");
const cdc_capture = @import("cdc_capture.zig");
const result_utils = @import("result_utils.zig");
const tenant_registry = @import("../security/tenant_registry.zig");
const tenant_quota = @import("../security/tenant_quota.zig");
const graph_store = @import("../graph_store.zig");
const cluster_mod = @import("../distributed/cluster.zig");
const tenancy = @import("tenancy.zig");
const rls_core = @import("rls");
const rls_types = @import("rls_types");

const logging = @import("logging");
const log = logging.scoped("tenant_dispatch");
const Attr = logging.Attr;

const Value = value_types.Value;

/// Execute a `geode.tenant.*` procedure. Returns null if the procedure name is
/// not recognized by this dispatcher (the router falls through to
/// UnknownProcedure).
///
/// `proc_name` is the ASCII-lowercased, dotted procedure name (e.g.
/// "geode.tenant.create") produced by `extractNormalizedProcName`.
pub fn execute(
    allocator: std.mem.Allocator,
    proc_name: []const u8,
    call_stmt: ast.CallProcedure,
    context: ExecutionContext,
) !?ExecutionResult {
    // Recognize the family up-front so unknown geode.tenant.* names produce a
    // clear UnknownProcedure (null) AFTER the family is confirmed, not before.
    const is_create = std.mem.eql(u8, proc_name, "geode.tenant.create");
    const is_list = std.mem.eql(u8, proc_name, "geode.tenant.list");
    const is_show = std.mem.eql(u8, proc_name, "geode.tenant.show");
    const is_drop = std.mem.eql(u8, proc_name, "geode.tenant.drop");
    const is_set_quota = std.mem.eql(u8, proc_name, "geode.tenant.set_quota");
    const is_backfill = std.mem.eql(u8, proc_name, "geode.tenant.backfill_edge_tags");
    const is_grant = std.mem.eql(u8, proc_name, "geode.tenant.grant");
    const is_revoke = std.mem.eql(u8, proc_name, "geode.tenant.revoke");
    const is_grants = std.mem.eql(u8, proc_name, "geode.tenant.grants");
    if (!(is_create or is_list or is_show or is_drop or is_set_quota or is_backfill or is_grant or is_revoke or is_grants)) return null;

    // The changes that take no other graph's lock run under `auth_ddl_lock`;
    // a drop deletes rows, and the backfill locks every graph.
    const ddl_guard = if (is_create or is_set_quota or is_grant or is_revoke) try request_check.beginSecurityChange() else null;
    defer if (ddl_guard) |g| g.release();
    if (is_drop or is_backfill) try request_check.confirmSecurityChange();

    // ── Authorization gate (fail-closed): admin_tenant on every op. ──────────
    try requireAdminTenant(allocator, context, proc_name);

    // ── Cluster fail-closed gate (mutating ops only) ─────────────────────────
    // The durable tenant_registry + GAP-0838 hierarchy + quota manager are all
    // per-node with no Raft slice — an ungated create/drop/set_quota lands on
    // ONE node and silently diverges. Placed AFTER requireAdminTenant so an
    // unauthorized caller still sees the authz error first; for an authorized
    // caller the gate error name (ClusterNotLeader / ClusterWriteNotReplicable)
    // reaches the wire unmasked. Reads (list/show) stay open.
    // CANARY: REQ=REQ-DIST-CLUSTER-FAILCLOSED-UNREPLICATED; FEATURE="DistributedCluster"; ASPECT=GateTenantOps; STATUS=TESTED; TEST=tests/test_cluster_replicable_mutations.zig; OWNER=distributed; UPDATED=2026-06-10
    if (is_create or is_drop or is_set_quota or is_grant or is_revoke) try cluster_mod.gateUnreplicatedWrite();

    if (is_create) return try handleCreate(allocator, call_stmt);
    if (is_grant or is_revoke) return try handleBindingChange(allocator, call_stmt, context, is_grant);
    if (is_grants) return try handleGrants(allocator, call_stmt);
    if (is_list) return try handleList(allocator, call_stmt);
    if (is_show) return try handleShow(allocator, call_stmt);
    if (is_drop) return try handleDrop(allocator, call_stmt, context);
    if (is_set_quota) return try handleSetQuota(allocator, call_stmt);
    // Gates its own cluster write (a dry run writes nothing).
    if (is_backfill) return try handleBackfillEdgeTags(allocator, call_stmt, context);
    unreachable;
}

// ---------------------------------------------------------------------------
// Authorization
// ---------------------------------------------------------------------------

/// Gate tenant administration on the `admin_tenant` GPS action: a
/// synthesized principal + `gps.decide()` (the pattern of the removed
/// `execution.checkPermission`, SONNY-2781) for the admin_tenant action.
/// Fail-closed: a missing principal/role yields Unauthenticated; a non-admin
/// yields Unauthorized.
///
/// When auth is disabled (single-tenant dev / CLI / tests), the operation is
/// permitted (the auth-disabled posture of the other admin gates), so the
/// in-process test path and `--insecure-allow-all` continue to work exactly
/// as every other admin op does.
fn requireAdminTenant(
    allocator: std.mem.Allocator,
    context: ExecutionContext,
    proc_name: []const u8,
) !void {
    if (!user_mgmt.isAuthEnabled()) return;

    var synth_principal: principal_mod.Principal = undefined;
    const principal_ptr: *const principal_mod.Principal = if (context.principal) |p| p else blk: {
        if (context.role == null) return error.Unauthenticated;
        const role_name = @tagName(context.role.?);
        synth_principal = principal_mod.Principal{
            .user_id = null,
            .username = context.user,
            .session_id = null,
            .tenant_id = context.tenant_id,
            .active_graph = if (context.session_state) |ss| ss.graph else null,
            .roles = &[_][]const u8{role_name},
            .custom_roles = &.{},
            .auth_method = .password,
            .auth_version = 0,
            .mfa_state = .none,
            .elevation_until = null,
            .api_key_id = null,
            .certificate_subject = null,
            .risk_context = principal_mod.RiskContext.unknown,
            .attributes = principal_mod.AttributeMap.emptySentinel(),
            .source = .unattributed,
        };
        break :blk &synth_principal;
    };

    if (principal_ptr.username == null) return error.Unauthenticated;

    const req = gps.DecisionRequest{
        .principal = principal_ptr,
        .action = .admin_tenant,
        .resource = .{ .database = {} },
    };
    const decision = try gps.decide(allocator, &req);

    // Audit trail: every tenant-admin decision is logged with subject + outcome.
    log.info("tenant_admin.authz", &.{
        Attr.string("procedure", proc_name),
        Attr.string("subject", principal_ptr.username orelse "<none>"),
        Attr.string("decision", @tagName(decision.kind)),
        Attr.string("reason", decision.reason_code),
    });

    switch (decision.kind) {
        .allow => return,
        .unauthenticated => return error.Unauthenticated,
        else => return error.Unauthorized,
    }
}

// ---------------------------------------------------------------------------
// Argument extraction (literal-only, mirrors ts_dispatch's contract)
// ---------------------------------------------------------------------------

fn args(call_stmt: ast.CallProcedure) ![]*ast.Expr {
    return switch (call_stmt.procedure) {
        .Call => |call| call.args,
        else => error.InvalidArgs,
    };
}

fn literalString(expr: *const ast.Expr) ![]const u8 {
    return switch (expr.*) {
        .String => |s| s,
        else => error.TypeMismatch,
    };
}

fn literalInt(expr: *const ast.Expr) error{ TypeMismatch, IntegerOverflow }!i64 {
    return switch (expr.*) {
        .Int => |n| n,
        .Unary => |u| switch (u.op) {
            .Neg => blk: {
                const inner = try literalInt(u.expr);
                break :blk std.math.negate(inner) catch return error.IntegerOverflow;
            },
            .Pos => try literalInt(u.expr),
            else => error.TypeMismatch,
        },
        else => error.TypeMismatch,
    };
}

fn literalBool(expr: *const ast.Expr) !bool {
    return switch (expr.*) {
        .Bool => |b| b,
        else => error.TypeMismatch,
    };
}

fn literalU32(expr: *const ast.Expr) !u32 {
    const v = try literalInt(expr);
    if (v < 0 or v > std.math.maxInt(u32)) return error.InvalidArgs;
    return @intCast(v);
}

fn literalU64(expr: *const ast.Expr) !u64 {
    const v = try literalInt(expr);
    if (v < 0) return error.InvalidArgs;
    return @intCast(v);
}

/// Apply an optional YIELD projection. Our result rows hold OWNED values
/// (duped `.Str`, plus scalar `.Bool`/`.Int`/`.Null`), so the base result is
/// built with `owns_value_memory = true` and freed value-by-value by
/// `ExecutionResult.deinit`.
///
/// SONNY-2755: `filterYieldColumns` keeps that ownership and frees the
/// dropped columns' names and values itself. This used to free the dropped
/// values here and mark the filtered result as owning its values, so for
/// `YIELD tenant_id, tenant_id` each kept value, and the column's name, was
/// freed twice.
fn maybeYield(allocator: std.mem.Allocator, result: ExecutionResult, call_stmt: ast.CallProcedure) !ExecutionResult {
    const yield_items = call_stmt.yield_items orelse return result;
    return filterYieldColumns(allocator, result, yield_items);
}

/// Free a single Value's owned heap memory (only `.Str` carries an allocation in
/// our result tables; scalars are no-ops).
fn freeValue(allocator: std.mem.Allocator, val: Value) void {
    switch (val) {
        .Str => |s| allocator.free(s),
        else => {},
    }
}

/// Resolve the durable global tenant registry. A null registry (server started
/// without one wired) is a hard, honest failure rather than a silent no-op.
fn resolveRegistry() !*tenant_registry.TenantRegistry {
    return tenant_registry.getGlobalRegistry() orelse error.Unsupported;
}

/// Populate the GAP-0838 production hierarchy from a create. A duplicate
/// (already-present) tenant in the hierarchy is benign. SONNY-6607 (4): any
/// other failure is the create's error (the caller undoes the registry
/// write): it was logged and the create reported success with a tenant the
/// hierarchy did not know (its parent did not see its rows; a cascade drop
/// of the parent missed it).
fn addToHierarchy(tenant_id: []const u8, parent: ?[]const u8) !void {
    const engine_ptr = rls_types.getGlobalExprRLSEngine() orelse return;
    const engine: *rls_core.RLSEngine = @ptrCast(@alignCast(engine_ptr));
    engine.hierarchy_manager.addTenant(tenant_id, parent) catch |err| switch (err) {
        error.TenantAlreadyExists => {}, // already populated — fine
        else => {
            log.err("tenant_admin.hierarchy_add_failed; the create is undone", &.{
                Attr.string("tenant", tenant_id),
                Attr.string("error", @errorName(err)),
            });
            return err;
        },
    };
}

/// Push a quota override into the PRODUCTION quota manager (GAP-0289). No-op if
/// no global quota manager is wired (CLI/test).
fn applyQuotaToManager(
    tenant_id: []const u8,
    max_connections: u32,
    max_concurrent_queries: u32,
    max_graphs: u32,
    max_nodes_per_graph: u64,
) void {
    const qm = tenant_quota.getGlobalQuotaManager() orelse return;
    qm.setQuota(tenant_id, .{
        .max_connections = max_connections,
        .max_concurrent_queries = max_concurrent_queries,
        .max_graphs = max_graphs,
        .max_nodes_per_graph = max_nodes_per_graph,
    }) catch |err| log.warn("tenant_admin.quota_apply_failed", &.{
        Attr.string("tenant", tenant_id),
        Attr.string("error", @errorName(err)),
    });
}

// ---------------------------------------------------------------------------
// Procedure handlers
// ---------------------------------------------------------------------------

/// `geode.tenant.create(tenant_id[, parent])` → 1 row (tenant_id, parent, created).
/// Registers in the durable registry AND populates the GAP-0838 hierarchy.
fn handleCreate(allocator: std.mem.Allocator, call_stmt: ast.CallProcedure) !ExecutionResult {
    const a = try args(call_stmt);
    if (a.len != 1 and a.len != 2) return error.InvalidArgs;
    const tenant_id = try literalString(a[0]);
    const parent: ?[]const u8 = if (a.len == 2) try literalString(a[1]) else null;

    const reg = try resolveRegistry();
    try reg.create(tenant_id, parent);

    // GAP-0838 seam: populate the production hierarchy. Parent must already be
    // in the hierarchy for a non-null parent to attach; create() above already
    // verified the parent exists in the registry, and registry creates mirror
    // into the hierarchy, so the parent is present unless the server started
    // with pre-existing registry rows (hydrated) but an empty hierarchy. In
    // that hydrate-without-rehydrate case the hierarchy add is best-effort and
    // logged; the registry remains authoritative. SONNY-6607 (4): a failed
    // add fails the create and removes the tenant from the registry again.
    addToHierarchy(tenant_id, parent) catch |err| {
        reg.drop(tenant_id) catch |drop_err| log.err("tenant_admin.create_undo_failed; the tenant stays registered without its hierarchy node", &.{
            Attr.string("tenant", tenant_id),
            Attr.string("error", @errorName(drop_err)),
        });
        return err;
    };
    // SONNY-7102: the deployment is multi-tenant from now on; strict
    // tenancy turns on now (when the server armed it at startup), not at
    // the next restart.
    _ = tenancy.noteTenantCreated(tenant_id);
    // AZ-03: strict tenancy may be on since, and a tenant dropped and made
    // again is another tenant: live sessions check their binding again.
    user_mgmt.notePersistentAuthMutation();

    const columns = try allocator.alloc([]const u8, 3);
    columns[0] = try allocator.dupe(u8, "tenant_id");
    columns[1] = try allocator.dupe(u8, "parent");
    columns[2] = try allocator.dupe(u8, "created");
    const rows = try allocator.alloc([]Value, 1);
    rows[0] = try allocator.alloc(Value, 3);
    rows[0][0] = Value{ .Str = try allocator.dupe(u8, tenant_id) };
    rows[0][1] = if (parent) |p| Value{ .Str = try allocator.dupe(u8, p) } else Value{ .Null = {} };
    rows[0][2] = Value{ .Bool = true };

    const result = ExecutionResult{
        .columns = columns,
        .rows = rows,
        .flags = std.ArrayList([]const u8).empty,
        .owns_value_memory = true,
    };
    return try maybeYield(allocator, result, call_stmt);
}

// CANARY: REQ=REQ-SONNY-7102-TENANT-BINDING-GRANTS; FEATURE="TenantBinding"; ASPECT=GrantProcedures; STATUS=TESTED; TEST=tests/test_sonny7102_tenant_binding.zig; OWNER=security; UPDATED=2026-12-04
/// SONNY-7102: `geode.tenant.grant(username, scope)` /
/// `geode.tenant.revoke(username, scope)` → 1 row (username, scope,
/// granted|revoked). The user must exist for a grant. Every call, success or
/// failure, is an audit event (action TENANT_BINDING_GRANT / _REVOKE).
fn handleBindingChange(allocator: std.mem.Allocator, call_stmt: ast.CallProcedure, context: ExecutionContext, grant: bool) !ExecutionResult {
    const a = try args(call_stmt);
    if (a.len != 2) return error.InvalidArgs;
    const username = try literalString(a[0]);
    const scope = try literalString(a[1]);
    const action = if (grant) "TENANT_BINDING_GRANT" else "TENANT_BINDING_REVOKE";

    const changed = bindingChange(allocator, username, scope, grant) catch |err| {
        auditBindingChange(allocator, action, context, username, scope, @errorName(err));
        return err;
    };
    auditBindingChange(allocator, action, context, username, scope, null);

    const columns = try allocator.alloc([]const u8, 3);
    columns[0] = try allocator.dupe(u8, "username");
    columns[1] = try allocator.dupe(u8, "scope");
    columns[2] = try allocator.dupe(u8, if (grant) "granted" else "revoked");
    const rows = try allocator.alloc([]Value, 1);
    rows[0] = try allocator.alloc(Value, 3);
    rows[0][0] = Value{ .Str = try allocator.dupe(u8, username) };
    rows[0][1] = Value{ .Str = try allocator.dupe(u8, scope) };
    rows[0][2] = Value{ .Bool = changed };
    const result = ExecutionResult{
        .columns = columns,
        .rows = rows,
        .flags = std.ArrayList([]const u8).empty,
        .owns_value_memory = true,
    };
    return try maybeYield(allocator, result, call_stmt);
}

fn bindingChange(allocator: std.mem.Allocator, username: []const u8, scope: []const u8, grant: bool) !bool {
    const reg = try resolveRegistry();
    if (!grant) {
        // AZ-03: live sessions bound under the grant check it again.
        defer user_mgmt.notePersistentAuthMutation();
        return reg.revokeBinding(username, scope);
    }
    // A grant names an existing user: a grant made for a name no user holds
    // yet would be inherited by whoever is created under it.
    const user = try user_mgmt.getUserSummary(allocator, username) orelse return error.UserNotFound;
    user.deinit(allocator);
    return reg.grantBinding(username, scope);
}

fn auditBindingChange(allocator: std.mem.Allocator, action: []const u8, context: ExecutionContext, username: []const u8, scope: []const u8, failure: ?[]const u8) void {
    const audit_mod = @import("../security/audit.zig");
    audit_mod.logSecurityGraphEvent(allocator, .{
        .event_type = .configuration_change,
        .action = action,
        .user_id = if (context.principal) |p| (p.user_id orelse 0) else 0,
        .username = context.user orelse "",
        .target_username = username[0..@min(username.len, 256)],
        .fields = &.{ .{ "scope", scope }, .{ "error", failure orelse "" } },
        .result_failure = failure != null,
    });
}

/// SONNY-7102: `geode.tenant.grants([username])` → one row per grant
/// (username, scope), sorted; all users' without an argument.
fn handleGrants(allocator: std.mem.Allocator, call_stmt: ast.CallProcedure) !ExecutionResult {
    const a = try args(call_stmt);
    if (a.len > 1) return error.InvalidArgs;
    const only: ?[]const u8 = if (a.len == 1) try literalString(a[0]) else null;

    const reg = try resolveRegistry();
    const grants = try reg.listBindings(allocator);
    defer tenant_registry.TenantRegistry.freeGrants(allocator, grants);

    var rows_list = std.ArrayList([]Value).empty;
    errdefer {
        for (rows_list.items) |row| {
            for (row) |v| freeValue(allocator, v);
            allocator.free(row);
        }
        rows_list.deinit(allocator);
    }
    for (grants) |g| {
        if (only) |u| if (!std.mem.eql(u8, u, g.username)) continue;
        const row = try allocator.alloc(Value, 2);
        row[0] = Value{ .Str = try allocator.dupe(u8, g.username) };
        row[1] = Value{ .Str = try allocator.dupe(u8, g.scope) };
        try rows_list.append(allocator, row);
    }
    const columns = try allocator.alloc([]const u8, 2);
    columns[0] = try allocator.dupe(u8, "username");
    columns[1] = try allocator.dupe(u8, "scope");
    const result = ExecutionResult{
        .columns = columns,
        .rows = try rows_list.toOwnedSlice(allocator),
        .flags = std.ArrayList([]const u8).empty,
        .owns_value_memory = true,
    };
    return try maybeYield(allocator, result, call_stmt);
}

/// `geode.tenant.list()` → one row per registered tenant.
fn handleList(allocator: std.mem.Allocator, call_stmt: ast.CallProcedure) !ExecutionResult {
    const a = try args(call_stmt);
    if (a.len != 0) return error.InvalidArgs;

    const reg = try resolveRegistry();
    const recs = try reg.list(allocator);
    defer tenant_registry.TenantRegistry.freeRecordSlice(allocator, recs);

    const result = try recordsToTable(allocator, recs);
    return try maybeYield(allocator, result, call_stmt);
}

/// `geode.tenant.show(tenant_id)` → 0 or 1 row. A missing tenant returns 0 rows
/// (the spec-clean "no result"), not an error.
fn handleShow(allocator: std.mem.Allocator, call_stmt: ast.CallProcedure) !ExecutionResult {
    const a = try args(call_stmt);
    if (a.len != 1) return error.InvalidArgs;
    const tenant_id = try literalString(a[0]);

    const reg = try resolveRegistry();
    var recs_buf: [1]tenant_registry.TenantRecord = undefined;
    var n: usize = 0;
    if (reg.get(allocator, tenant_id)) |rec| {
        recs_buf[0] = rec;
        n = 1;
    } else |err| switch (err) {
        tenant_registry.RegistryError.TenantNotFound => {},
        else => return err,
    }
    const recs = recs_buf[0..n];
    defer for (recs) |rec| {
        allocator.free(rec.tenant_id);
        if (rec.parent) |p| allocator.free(p);
    };

    const result = try recordsToTable(allocator, recs);
    return try maybeYield(allocator, result, call_stmt);
}

/// `geode.tenant.drop(tenant_id[, cascade])` → 1 row (tenant_id, dropped, nodes_deleted, edges_deleted).
///
/// GAP-0847 safe drop semantics. The pre-GAP-0847 drop removed ONLY the registry
/// record and ORPHANED the tenant's data (nodes/edges stayed tagged with a
/// tenant id that no longer existed) AND left the GAP-0838 hierarchy node
/// dangling. The corrected semantics:
///
///   • `cascade` (2nd arg) defaults to FALSE.
///   • A NON-cascade drop is REFUSED (`error.TenantHasData`) when the tenant
///     still has data rows (nodes or edges tagged with its id), and REFUSED
///     (`error.TenantHasChildren`) when it has child tenants in the hierarchy —
///     so an operator never silently orphans data or descendants.
///   • A `cascade = true` drop deletes the tenant's edges FIRST, then its nodes
///     (referential consistency), recursively drops child tenants bottom-up,
///     removes the hierarchy node, and finally removes the registry record.
///
/// Deletion uses the existing per-tenant scan primitives (`getAllEdgesForTenant`
/// / `getAllNodesForTenant`) and the existing `deleteEdge`/`deleteNode` store
/// methods, which route through the storage adapter vtable (WAL + durable
/// segment delete) when one is wired — so a cascade drop is durable and audited
/// exactly like any other delete, with an additional summary audit line here.
/// Other tenants' rows are never touched (the scan filters strictly on tenant id).
// CANARY: REQ=REQ-SONNY-6567-TENANT-DROP-FAILURES; FEATURE="TenantLifecycle"; ASPECT=DropFailsLoudlyRetryable; STATUS=TESTED; TEST=tests/test_sonny6567_tenant_drop_failures.zig; OWNER=security; UPDATED=2026-11-15
/// SONNY-6567 (4): the order of a drop, and what a failure leaves.
///
///   1. (cascade) mark the tenant as being dropped: `active = false`, written
///      to the registry file (`TenantRegistry.markDropping`); no child tenant
///      can be created under it from here on.
///   2. (cascade) drop each child tenant, bottom-up, the same way.
///   3. delete the tenant's rows (edges, then nodes).
///   4. remove it from the tenant hierarchy.
///   5. remove its registry record, written to the file (or the record is
///      restored and the drop fails).
///
/// Any failure fails the drop with its error (none is swallowed any more:
/// the hierarchy removal and a child's registry lookup were logged or
/// ignored, and the registry's own write of the file was logged while the
/// drop reported success). What was removed stays removed: the drop does not
/// take part in the statement's undo (it cannot take back the registry and
/// hierarchy changes, so it must not take back the rows either — a failed
/// drop rolled a child's rows back after the child had left the registry,
/// orphaning them), and it is refused inside a transaction
/// (`TenantDropInTransaction`), as `backfill_edge_tags` is. The tenant stays
/// registered, marked, and a retry (also after a restart, which rebuilds
/// the hierarchy from the registry) finishes the drop.
fn handleDrop(allocator: std.mem.Allocator, call_stmt: ast.CallProcedure, context: ExecutionContext) !ExecutionResult {
    var caller = DropCaller{ .allocator = allocator, .context = &context, .policies = policy_version.getPolicyVersion() };
    const a = try args(call_stmt);
    if (a.len != 1 and a.len != 2) return error.InvalidArgs;
    const tenant_id = try literalString(a[0]);
    const cascade: bool = if (a.len == 2) try literalBool(a[1]) else false;

    // ── Reserved-tenant guard (GAP-0847 follow-up). ─────────────────────────
    // The reserved DEFAULT_TENANT_ID ("default") is the implicit scope for every
    // untagged row in the store. A cascade drop of "default" would scan-match and
    // delete every such row, then remove the sentinel registry record — i.e. wipe
    // the whole single-tenant store. Refuse before touching any data, regardless
    // of cascade. (The registry-side drop also enforces this, but we fail fast and
    // with a tenant-specific error here, before scanning.)
    if (std.mem.eql(u8, tenant_id, graph_store.DEFAULT_TENANT_ID)) {
        return tenant_registry.RegistryError.TenantReserved;
    }

    const reg = try resolveRegistry();
    // The tenant must exist before we touch any data — surface TenantNotFound.
    if (!reg.contains(tenant_id)) return tenant_registry.RegistryError.TenantNotFound;
    if (context.transaction_state == .Active) return error.TenantDropInTransaction;

    const engine: ?*rls_core.RLSEngine = if (rls_types.getGlobalExprRLSEngine()) |ep| @ptrCast(@alignCast(ep)) else null;

    // ── Non-cascade guards, before anything changes. ─────────────────────────
    // A parent with children may only be dropped with cascade (which drops the
    // children first, bottom-up); a tenant with rows only with cascade.
    if (!cascade) {
        if (engine) |e| if (e.hierarchy_manager.hasChildren(tenant_id)) return error.TenantHasChildren;
    }

    // The answer is built before anything changes, so a failure to build it
    // cannot follow a completed drop.
    var result = blk: {
        var b = result_utils.ResultBuilder.init(allocator);
        errdefer b.deinit();
        try b.column("tenant_id");
        try b.column("dropped");
        try b.column("nodes_deleted");
        try b.column("edges_deleted");
        const r = try b.row(4);
        r[0] = try b.text(tenant_id);
        r[1] = .{ .Bool = false };
        break :blk try b.finish();
    };
    var result_handed = false;
    errdefer if (!result_handed) result.deinit(allocator);

    // Whatever the drop removed, also one that failed after its children
    // went: live sessions check their tenant and binding again.
    defer user_mgmt.notePersistentAuthMutation();
    if (cascade) {
        if (graph_store.getCurrentGlobalStore()) |store| try refuseIfRowsClaimed(allocator, store, engine, tenant_id);
        try reg.markDropping(tenant_id);
    }

    statement_undo.suspendCapture();
    defer statement_undo.resumeCapture();

    if (cascade) if (engine) |e| {
        if (e.hierarchy_manager.hasChildren(tenant_id)) try dropChildrenCascade(allocator, e, reg, tenant_id, &caller);
    };

    // ── Data guard + cascade deletion. ───────────────────────────────────────
    var nodes_deleted: usize = 0;
    var edges_deleted: usize = 0;
    if (graph_store.getCurrentGlobalStore()) |store| {
        const edge_ids = try store.getAllEdgesForTenant(allocator, tenant_id);
        defer allocator.free(edge_ids);
        const node_ids = try store.getAllNodesForTenant(allocator, tenant_id);
        defer allocator.free(node_ids);

        if ((edge_ids.len > 0 or node_ids.len > 0) and !cascade) {
            return error.TenantHasData;
        }

        if (cascade) {
            const counts = try deleteTenantRows(store, tenant_id, edge_ids, node_ids, &caller);
            edges_deleted = counts.edges;
            nodes_deleted = counts.nodes;
        }
    }

    // ── Hierarchy, then the registry record (last). ──────────────────────────
    if (cascade) try caller.mayGoOn() else try caller.ask();
    if (engine) |e| try removeFromHierarchy(e, tenant_id);
    try @import("auth_dispatch.zig").forgetTenant(tenant_id);
    try reg.dropThen(tenant_id, &cdc_capture.tenantDropped);

    // Summary audit: subject is logged by the authz gate; here we record the
    // destructive outcome (counts) so a cascade drop is attributable.
    log.info("tenant_admin.drop", &.{
        Attr.string("tenant", tenant_id),
        Attr.string("cascade", if (cascade) "true" else "false"),
        Attr.int("nodes_deleted", @intCast(nodes_deleted)),
        Attr.int("edges_deleted", @intCast(edges_deleted)),
    });

    result.rows[0][1] = .{ .Bool = true };
    result.rows[0][2] = .{ .Int = @intCast(nodes_deleted) };
    result.rows[0][3] = .{ .Int = @intCast(edges_deleted) };
    result_handed = true;
    return try maybeYield(allocator, result, call_stmt);
}

/// Who drops the tenant. The rows may take long to delete: an administrator
/// whose account or right to administer tenants ends meanwhile deletes no more.
/// The session's own tenant is not asked: it may be the one that goes.
const DropCaller = struct {
    allocator: std.mem.Allocator,
    context: *const ExecutionContext,
    policies: u64,

    fn mayGoOn(self: *DropCaller) error{TenantDropStopped}!void {
        request_check.testPause("tenant-row");
        self.ask() catch |err| {
            log.warn("tenant_admin.drop stopped: its caller's access ended", &.{Attr.string("error", @errorName(err))});
            return error.TenantDropStopped;
        };
    }

    fn ask(self: *DropCaller) !void {
        try request_check.accountAgain();
        const now = policy_version.getPolicyVersion();
        if (now == self.policies) return;
        try requireAdminTenant(self.allocator, self.context.*, "geode.tenant.drop");
        self.policies = now;
    }
};

/// SONNY-6567 (4): remove `tenant_id` from the hierarchy. Absent is fine (a
/// tenant the hierarchy never had, or a retry after the removal); any other
/// failure (a child added meanwhile: `TenantHasChildren`) fails the drop. It
/// was logged, or ignored, and the drop went on.
fn removeFromHierarchy(engine: *rls_core.RLSEngine, tenant_id: []const u8) !void {
    engine.hierarchy_manager.removeTenant(tenant_id) catch |err| switch (err) {
        error.TenantNotFound => {},
        else => {
            log.err("tenant_admin.hierarchy_remove_failed: the tenant was not dropped", &.{
                Attr.string("tenant", tenant_id),
                Attr.string("error", @errorName(err)),
            });
            return err;
        },
    };
}

// CANARY: REQ=REQ-SONNY-6302-WRITE-ERRORS; FEATURE="TenantLifecycle"; ASPECT=DropDeleteFailure; STATUS=TESTED; TEST=tests/test_sonny6302_edge_write_and_delete_errors.zig; OWNER=security; UPDATED=2026-11-11
/// GAP-0847: shared scan-result deletion for a single tenant. Deletes EDGES
/// before NODES (deleting a node first would leave dangling adjacency entries
/// the edge delete relies on for slot routing), returning the count actually
/// issued. The caller owns / frees the id slices.
///
/// SONNY-6302: a delete that fails (the storage engine refused it, or out of
/// memory) fails the drop, BEFORE the hierarchy node and the registry record
/// are removed: the tenant is still registered, what was deleted stays
/// deleted (each delete is failure-atomic, in memory and in the engine), and
/// the rest of its rows remain; the error and both counts are logged. A retry
/// rescans and finishes the drop. (The void `deleteEdge` / `deleteNode` only
/// logged a failed delete, so the drop went on to remove the tenant and
/// reported success with the tenant's rows still in the store.)
fn deleteTenantRows(
    store: *graph_store.GraphStore,
    tenant_id: []const u8,
    edge_ids: []const u64,
    node_ids: []const u64,
    caller: *DropCaller,
) !struct { edges: usize, nodes: usize } {
    var edges: usize = 0;
    var nodes: usize = 0;
    try checkRows(store, tenant_id, edge_ids, node_ids);
    for (edge_ids) |eid| {
        try caller.mayGoOn();
        store.deleteEdgeChecked(eid) catch |err| {
            logDropDeleteFailed(tenant_id, err, edges, edge_ids.len, nodes, node_ids.len);
            return err;
        };
        edges += 1;
    }
    for (node_ids) |nid| {
        try caller.mayGoOn();
        store.deleteNodeChecked(nid) catch |err| {
            logDropDeleteFailed(tenant_id, err, edges, edge_ids.len, nodes, node_ids.len);
            return err;
        };
        nodes += 1;
    }
    return .{ .edges = edges, .nodes = nodes };
}

/// Neither the drop nor what it removes is undone, so a row an open
/// transaction has changed, or would give back, refuses it (40001).
fn checkRows(store: *graph_store.GraphStore, tenant_id: []const u8, edge_ids: []const u64, node_ids: []const u64) !void {
    if (undo_conflicts.live.openTxns() == 0) return;
    try undo_conflicts.check(.{ .drop_tenant = tenant_id });
    for (edge_ids) |id| {
        const edge = (try store.getEdgeHydratedChecked(id)) orelse continue;
        try undo_conflicts.check(.{ .delete_edge = .{ .id = id, .from = edge.from_id, .to = edge.to_id } });
    }
    for (node_ids) |id| try undo_conflicts.check(.{ .delete_node = id });
}

/// `checkRows` for the tenant and its descendants, before anything changes.
fn refuseIfRowsClaimed(allocator: std.mem.Allocator, store: *graph_store.GraphStore, engine: ?*rls_core.RLSEngine, tenant_id: []const u8) !void {
    if (undo_conflicts.live.openTxns() == 0) return;
    const edge_ids = try store.getAllEdgesForTenant(allocator, tenant_id);
    defer allocator.free(edge_ids);
    const node_ids = try store.getAllNodesForTenant(allocator, tenant_id);
    defer allocator.free(node_ids);
    try checkRows(store, tenant_id, edge_ids, node_ids);
    const e = engine orelse return;
    const children = try e.hierarchy_manager.getChildrenAlloc(allocator, tenant_id);
    defer rls_core.HierarchyManager.freeChildren(allocator, children);
    for (children) |child| try refuseIfRowsClaimed(allocator, store, engine, child);
}

fn logDropDeleteFailed(tenant_id: []const u8, err: anyerror, edges_done: usize, edges_total: usize, nodes_done: usize, nodes_total: usize) void {
    log.err("tenant_admin.drop_delete_failed: the tenant was not dropped; rows remain", &.{
        Attr.string("tenant", tenant_id),
        Attr.string("error", @errorName(err)),
        Attr.int("edges_deleted", @intCast(edges_done)),
        Attr.int("edges_remaining", @intCast(edges_total - edges_done)),
        Attr.int("nodes_deleted", @intCast(nodes_done)),
        Attr.int("nodes_remaining", @intCast(nodes_total - nodes_done)),
    });
}

/// GAP-0847: recursively cascade-drop every descendant of `tenant_id`,
/// bottom-up. For each direct child we recurse first (so grandchildren go
/// before children), then delete the child's data rows, then remove the child
/// from the hierarchy AND the registry. The parent itself is handled by the
/// caller. Children are snapshotted before mutation so we don't iterate a list
/// we are concurrently shrinking.
fn dropChildrenCascade(
    allocator: std.mem.Allocator,
    engine: *rls_core.RLSEngine,
    reg: *tenant_registry.TenantRegistry,
    tenant_id: []const u8,
    caller: *DropCaller,
) !void {
    const children = try engine.hierarchy_manager.getChildrenAlloc(allocator, tenant_id);
    defer rls_core.HierarchyManager.freeChildren(allocator, children);

    for (children) |child| {
        try caller.mayGoOn();
        // SONNY-6567 (4): marked first, as the tenant itself (a child the
        // registry does not know is in the hierarchy only).
        reg.markDropping(child) catch |err| switch (err) {
            tenant_registry.RegistryError.TenantNotFound => {},
            else => return err,
        };
        // Recurse first: grandchildren before this child.
        try dropChildrenCascade(allocator, engine, reg, child, caller);

        // Delete the child's data rows (edges before nodes).
        var c_nodes: usize = 0;
        var c_edges: usize = 0;
        if (graph_store.getCurrentGlobalStore()) |store| {
            const edge_ids = try store.getAllEdgesForTenant(allocator, child);
            defer allocator.free(edge_ids);
            const node_ids = try store.getAllNodesForTenant(allocator, child);
            defer allocator.free(node_ids);
            const counts = try deleteTenantRows(store, child, edge_ids, node_ids, caller);
            c_edges = counts.edges;
            c_nodes = counts.nodes;
        }

        // SONNY-6567 (4): a child added under this one meanwhile
        // (`TenantHasChildren`) fails the drop; it was ignored (`catch {}`).
        try caller.mayGoOn();
        try removeFromHierarchy(engine, child);
        try @import("auth_dispatch.zig").forgetTenant(child);

        // Registry record for the child (a child in the hierarchy may not be
        // in the registry). The registry is the caller's; it was looked up
        // again here, and a failure to find it skipped the record.
        reg.dropThen(child, &cdc_capture.tenantDropped) catch |err| switch (err) {
            tenant_registry.RegistryError.TenantNotFound => cdc_capture.tenantDropped(child),
            else => return err,
        };

        log.info("tenant_admin.drop", &.{
            Attr.string("tenant", child),
            Attr.string("cascade", "true"),
            Attr.int("nodes_deleted", @intCast(c_nodes)),
            Attr.int("edges_deleted", @intCast(c_edges)),
        });
    }
}

/// `geode.tenant.set_quota(tenant_id, max_connections, max_concurrent_queries,
/// max_graphs, max_nodes_per_graph)` → 1 row (tenant_id, updated). Persists the
/// override in the registry AND pushes it to the live quota manager.
fn handleSetQuota(allocator: std.mem.Allocator, call_stmt: ast.CallProcedure) !ExecutionResult {
    const a = try args(call_stmt);
    if (a.len != 5) return error.InvalidArgs;
    const tenant_id = try literalString(a[0]);
    const max_connections = try literalU32(a[1]);
    const max_concurrent_queries = try literalU32(a[2]);
    const max_graphs = try literalU32(a[3]);
    const max_nodes_per_graph = try literalU64(a[4]);

    const reg = try resolveRegistry();
    try reg.setQuota(tenant_id, max_connections, max_concurrent_queries, max_graphs, max_nodes_per_graph);

    // GAP-0289 seam: make the override live in PRODUCTION.
    applyQuotaToManager(tenant_id, max_connections, max_concurrent_queries, max_graphs, max_nodes_per_graph);

    const columns = try allocator.alloc([]const u8, 2);
    columns[0] = try allocator.dupe(u8, "tenant_id");
    columns[1] = try allocator.dupe(u8, "updated");
    const rows = try allocator.alloc([]Value, 1);
    rows[0] = try allocator.alloc(Value, 2);
    rows[0][0] = Value{ .Str = try allocator.dupe(u8, tenant_id) };
    rows[0][1] = Value{ .Bool = true };

    const result = ExecutionResult{
        .columns = columns,
        .rows = rows,
        .flags = std.ArrayList([]const u8).empty,
        .owns_value_memory = true,
    };
    return try maybeYield(allocator, result, call_stmt);
}

// CANARY: REQ=REQ-SONNY-2693-EDGE-TAG-BACKFILL; FEATURE="PerTenantIsolation"; ASPECT=BackfillProcedure; STATUS=TESTED; TEST=tests/test_sonny2693_edge_tenant_rule.zig; OWNER=security; UPDATED=2026-09-25
/// `geode.tenant.backfill_edge_tags([dry_run])` → one row per edge it
/// re-tagged or reports: (edge_id, graph, edge_type, edge_tenant, from_tenant,
/// to_tenant, action, reason).
///
/// SONNY-2693: a session sees an edge only when the edge's own tenant tag and
/// both endpoints are visible to it, with no exception for `default`. Edges
/// the GAP-0891 worker bug wrote as `default` between two nodes of one tenant
/// were visible to that tenant through the removed endpoint bridge and are
/// now hidden. This re-tags each of them to its endpoints' tenant (`action`
/// 'retagged'), and lists every other edge whose tags disagree ('mixed') for
/// an operator to resolve; it changes nothing else. `edge_tenant` is the tag
/// before the run; a null endpoint tenant means that endpoint resolves
/// nowhere. With `dry_run` = true nothing is changed and would-be re-tags
/// report 'would_retag'. Rerunning is safe: a re-tagged edge is consistent
/// and is not listed again. See `GraphStore.backfillEdgeTenantTags`.
///
/// SONNY-2733: it takes each graph's write lock in turn, and holds no other.
/// An edge it cannot re-tag or read is 'failed', with the error's name in
/// `reason` (null on every other row), and the run goes on; so is a graph it
/// cannot lock in time, as one row with a null `edge_id`. It skips the
/// engine's own graphs (`__geode_security`). It must be the only statement in
/// its request: the transport handlers then run it without their statement
/// lock, and anywhere else it fails with `GraphLockHeld`.
///
/// Admin-only (the family's `admin_tenant` gate), and only in a session with
/// no concrete tenant scope: it changes every tenant's edges, so an admin
/// scoped to one tenant is refused (`TenantScopedSession`). A real run is a
/// durable write with no Raft slice, so a cluster refuses it like create/drop,
/// and it is not part of a transaction (ROLLBACK could not undo its re-tags),
/// so it is refused inside one (`BackfillInTransaction`). A dry run is allowed
/// in both.
///
/// It takes no RETURN or ORDER BY (`BackfillProjection`): the executor would
/// evaluate them after this returns, against the store, and the handlers hold
/// no lock for a lone CALL of it (`query_traits.isSelfLockingProgram`). YIELD,
/// LIMIT and OFFSET are fine.
fn handleBackfillEdgeTags(allocator: std.mem.Allocator, call_stmt: ast.CallProcedure, context: ExecutionContext) !ExecutionResult {
    if (call_stmt.return_clause != null or call_stmt.order_by != null) return error.BackfillProjection;
    if (context.tenant_id) |tid| {
        if (tenancy.isConcreteScope(tid)) return error.TenantScopedSession;
    }
    const a = try args(call_stmt);
    if (a.len > 1) return error.InvalidArgs;
    const dry_run: bool = if (a.len == 1) try literalBool(a[0]) else false;
    if (!dry_run and context.transaction_state == .Active) return error.BackfillInTransaction;
    if (!dry_run) try cluster_mod.gateUnreplicatedWrite();

    const entries: []const graph_store.GraphStore.EdgeTagBackfillEntry = if (graph_store.getCurrentGlobalStore()) |store|
        try store.backfillEdgeTenantTags(allocator, dry_run)
    else
        &.{};
    defer if (entries.len > 0) graph_store.GraphStore.freeEdgeTagBackfillEntries(allocator, entries);

    var retagged: usize = 0;
    var mixed: usize = 0;
    var failed: usize = 0;
    for (entries) |entry| switch (entry.action) {
        .retagged, .would_retag => retagged += 1,
        .mixed => mixed += 1,
        .failed => failed += 1,
    };
    const summary = [_]Attr{
        Attr.string("dry_run", if (dry_run) "true" else "false"),
        Attr.int("retagged", @intCast(retagged)),
        Attr.int("mixed", @intCast(mixed)),
        Attr.int("failed", @intCast(failed)),
    };
    if (failed > 0) {
        log.warn("tenant_admin.backfill_edge_tags: some edges failed; run it again to retry them", &summary);
    } else {
        log.info("tenant_admin.backfill_edge_tags", &summary);
    }

    const column_names = [_][]const u8{ "edge_id", "graph", "edge_type", "edge_tenant", "from_tenant", "to_tenant", "action", "reason" };
    const columns = try allocator.alloc([]const u8, column_names.len);
    var columns_filled: usize = 0;
    errdefer {
        for (columns[0..columns_filled]) |c| allocator.free(c);
        allocator.free(columns);
    }
    for (column_names) |name| {
        columns[columns_filled] = try allocator.dupe(u8, name);
        columns_filled += 1;
    }

    const rows = try allocator.alloc([]Value, entries.len);
    var rows_filled: usize = 0;
    errdefer {
        for (rows[0..rows_filled]) |row| {
            for (row) |v| freeValue(allocator, v);
            allocator.free(row);
        }
        allocator.free(rows);
    }
    for (entries) |entry| {
        const row = try allocator.alloc(Value, column_names.len);
        @memset(row, Value{ .Null = {} });
        errdefer {
            for (row) |v| freeValue(allocator, v);
            allocator.free(row);
        }
        if (entry.edge_id) |id| row[0] = Value{ .Int = @bitCast(id) };
        row[1] = Value{ .Str = try allocator.dupe(u8, entry.graph_name) };
        if (entry.edge_type) |t| row[2] = Value{ .Str = try allocator.dupe(u8, t) };
        if (entry.edge_tenant) |t| row[3] = Value{ .Str = try allocator.dupe(u8, t) };
        if (entry.from_tenant) |t| row[4] = Value{ .Str = try allocator.dupe(u8, t) };
        if (entry.to_tenant) |t| row[5] = Value{ .Str = try allocator.dupe(u8, t) };
        row[6] = Value{ .Str = try allocator.dupe(u8, @tagName(entry.action)) };
        if (entry.reason) |r| row[7] = Value{ .Str = try allocator.dupe(u8, r) };
        rows[rows_filled] = row;
        rows_filled += 1;
    }

    const result = ExecutionResult{
        .columns = columns,
        .rows = rows,
        .flags = std.ArrayList([]const u8).empty,
        .owns_value_memory = true,
    };
    return try maybeYield(allocator, result, call_stmt);
}

// ---------------------------------------------------------------------------
// Result shaping
// ---------------------------------------------------------------------------

/// Render a slice of tenant records as a 5-column table:
/// (tenant_id, parent, active, max_connections, max_concurrent_queries).
/// The quota columns reflect the registry override when present, else the
/// tenant_quota defaults so a `list()` row is always a complete, truthful view
/// of the effective limits.
fn recordsToTable(allocator: std.mem.Allocator, recs: []const tenant_registry.TenantRecord) !ExecutionResult {
    const default_quota = tenant_quota.TenantQuota{};

    const columns = try allocator.alloc([]const u8, 5);
    columns[0] = try allocator.dupe(u8, "tenant_id");
    columns[1] = try allocator.dupe(u8, "parent");
    columns[2] = try allocator.dupe(u8, "active");
    columns[3] = try allocator.dupe(u8, "max_connections");
    columns[4] = try allocator.dupe(u8, "max_concurrent_queries");

    const rows = try allocator.alloc([]Value, recs.len);
    for (recs, 0..) |rec, i| {
        const row = try allocator.alloc(Value, 5);
        row[0] = Value{ .Str = try allocator.dupe(u8, rec.tenant_id) };
        row[1] = if (rec.parent) |p| Value{ .Str = try allocator.dupe(u8, p) } else Value{ .Null = {} };
        row[2] = Value{ .Bool = rec.active };
        const conns: u32 = if (rec.has_quota) rec.max_connections else default_quota.max_connections;
        const queries: u32 = if (rec.has_quota) rec.max_concurrent_queries else default_quota.max_concurrent_queries;
        row[3] = Value{ .Int = @intCast(conns) };
        row[4] = Value{ .Int = @intCast(queries) };
        rows[i] = row;
    }

    return ExecutionResult{
        .columns = columns,
        .rows = rows,
        .flags = std.ArrayList([]const u8).empty,
        .owns_value_memory = true,
    };
}
