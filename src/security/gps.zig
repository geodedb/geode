// CANARY: REQ=REQ-GPS-PDP-001; FEATURE="GPS Decision Engine"; ASPECT=TypeDefinition; STATUS=TESTED; TEST=tests/test_gps_decide.zig; OWNER=security; UPDATED=2026-05-20
//
// Geode Policy System — central decision API.
//
// Phase 2 scope: define decision types and a skeleton decide() that handles
// the empty/unauthenticated case. Later Phase 2 tasks layer in builtin-role
// grants (2-4), graph grants (2-5), the --insecure-allow-all flag (2-9), and
// the RLS-VM IndeterminatePolicy mapping (2-8, COMPLETE). The decision API is
// the only place Phase 3+ code should consult for authorization outcomes.
//
// RLS-VM linkage (task 2-8, complete):
//   rls_core.evaluateCompiledExpressionWithUsername now returns
//   error.IndeterminatePolicy when the bytecode program terminates with an
//   empty stack (no result produced). This propagates up through
//   checkRowAccessByUsername and is caught by match_operations.passesRLSExprFilter
//   via `catch false`, mapping the indeterminate outcome to a row-level deny.
//   In Phase 4, this error will be surfaced through the policy layer here in
//   decide() and map to PolicyDecisionKind.indeterminate, giving callers
//   structured visibility into the reason for denial.
//
// Reference: docs/geode-policy-plan.md "Canonical principal, resource, action,
// and decision models".

const std = @import("std");
const principal_mod = @import("principal.zig");
const decision_cache = @import("decision_cache.zig");
const policy_version = @import("policy_version.zig");

// CANARY: REQ=REQ-GPS-PDP-007; FEATURE="GPS Decision Engine"; ASPECT=InsecureAllowAll; STATUS=TESTED; TEST=tests/test_gps_decide.zig; OWNER=security; UPDATED=2026-05-20
// Process-wide flag enabling the --insecure-allow-all bypass. Written once at
// startup by CLI parsing; read on every decide() call. Uses the same
// std.atomic.Value(bool) pattern as user_management.auth_enabled.
var g_insecure_allow_all: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

pub fn setInsecureAllowAll(value: bool) void {
    g_insecure_allow_all.store(value, .release);
}

pub fn isInsecureAllowAll() bool {
    return g_insecure_allow_all.load(.acquire);
}

// CANARY: REQ=REQ-GAP-0842-INSECURE-BANNER-001; FEATURE="InsecureAllowAllStartupBanner"; ASPECT=BannerText; STATUS=TESTED; TEST=tests/test_gap0842_insecure_allow_all_banner.zig; OWNER=security; UPDATED=2026-06-08
// GAP-0842: prominent, unmistakable startup banner emitted when
// --insecure-allow-all is set. The flag short-circuits gps.decide() for EVERY
// request (see decide() below), which means tenant isolation, row-level
// security (RLS), and field-level-encryption (FLE) authorization are ALL
// disabled — every connection can read every tenant's data.
//
// We deliberately do NOT auto-refuse-to-start when multiple tenants' data is
// present on disk: a tenant is a per-record string tag (graph_store.tenant_id),
// NOT an on-disk directory (storage is laid out per-GRAPH at
// {data_dir}/graphs/{uuid}/...), so "is more than one tenant present?" cannot
// be answered without a full scan of every node/edge across every graph at
// startup. That is neither cheap nor safe (it would force loading/decrypting
// all graph data before the listener is up), so per the GAP-0842 guidance we
// escalate to a prominent banner + documentation rather than inventing a
// fragile heuristic. See docs/security/MULTI_TENANT_HARDENING.md.
//
// Returns a multi-line, comptime-constant banner suitable for logging or
// printing to stderr at startup. Kept as a pure function so it is unit-testable
// without standing up a server.
pub fn insecureAllowAllBanner() []const u8 {
    return (
        \\========================================================================
        \\  SECURITY WARNING: --insecure-allow-all IS ENABLED
        \\------------------------------------------------------------------------
        \\  ALL authorization checks are BYPASSED. This disables:
        \\    * Tenant isolation  (every connection can read EVERY tenant's data)
        \\    * Row-level security (RLS policies are NOT evaluated)
        \\    * Field-level encryption (FLE) decrypt authorization
        \\  NOT FOR PRODUCTION. Never set --insecure-allow-all on a deployment
        \\  that holds more than one tenant's data. See
        \\  docs/security/MULTI_TENANT_HARDENING.md.
        \\========================================================================
    );
}

// CANARY: REQ=REQ-GAP-0850-INSECURE-GUARD-001; FEATURE="InsecureAllowAllProductionGuard"; ASPECT=StartupGuard; STATUS=TESTED; TEST=tests/test_gap0850_insecure_guard.zig; OWNER=security; UPDATED=2026-06-09
// GAP-0850: refuse-to-start guard for --insecure-allow-all in production.
//
// GAP-0842 added a prominent startup banner + docs for --insecure-allow-all,
// but nothing PREVENTED it from being enabled on a production deployment. This
// guard escalates that to a hard refuse-to-start when production conditions are
// detected, with an explicit break-glass override for the rare legitimate
// recovery scenario.
//
// "Production conditions" are intentionally OR'd so either signal is sufficient:
//   * `is_release` — a non-Debug optimize build (release-safe/fast/small). A
//     debug build is assumed to be a developer/test workstation.
//   * `env_production` — `GEODE_ENV=production` (case-insensitive) set in the
//     environment, which operators can assert independently of the build mode.
//
// Break-glass override: `GEODE_INSECURE_ALLOW_ALL_I_UNDERSTAND=1`. The verbose,
// unmistakable variable name is deliberate — it cannot be set by accident and
// documents acknowledgement of the bypass in the deployment manifest. When the
// override is present the guard permits startup (the GAP-0842 banner still
// fires loudly elsewhere).
//
// Kept as a pure function (mode/env/override are PARAMETERS, not read from the
// process here) so it is fully unit-testable in a Debug test binary without
// mutating real environment state. The startup call site in
// `src/server/main.zig` supplies the live values.
pub const InsecureModeError = error{InsecureAllowAllRefusedInProduction};

/// Name of the break-glass override environment variable. Exported so the
/// startup fatal-log message and tests reference the exact same string.
pub const insecure_override_env = "GEODE_INSECURE_ALLOW_ALL_I_UNDERSTAND";

/// Validate that `--insecure-allow-all` is permitted under the current
/// conditions. Returns `error.InsecureAllowAllRefusedInProduction` when the
/// flag is enabled AND a production condition holds AND the break-glass
/// override is not set. All other combinations return cleanly.
///
///   * `insecure_allow_all` — the parsed `--insecure-allow-all` flag.
///   * `is_release`        — `builtin.mode != .Debug` at the call site.
///   * `env_production`    — `GEODE_ENV` resolves to "production".
///   * `override`          — `GEODE_INSECURE_ALLOW_ALL_I_UNDERSTAND` is truthy.
pub fn validateInsecureMode(
    insecure_allow_all: bool,
    is_release: bool,
    env_production: bool,
    override: bool,
) InsecureModeError!void {
    if (!insecure_allow_all) return; // flag off — nothing to guard.
    if (override) return; // explicit break-glass acknowledgement.
    if (is_release or env_production) {
        return error.InsecureAllowAllRefusedInProduction;
    }
    // Debug build, non-production env, flag on: allowed (dev/test).
}

pub const Action = enum {
    read,
    write,
    schema,
    match_,
    create,
    update,
    delete,
    execute_procedure,
    admin_user,
    admin_role,
    admin_tenant,
    bind_graph,
    show_metadata,
    decrypt_field,
    unwrap_key,
};

pub const ResourceRef = union(enum) {
    database: void,
    graph: []const u8,
    tenant: []const u8,
    node: struct { graph: []const u8, id: u64 },
    edge: struct { graph: []const u8, id: u64 },
    procedure: []const u8,
    metadata: struct { kind: []const u8 },
};

pub const PolicyDecisionKind = enum {
    allow,
    deny,
    unauthenticated,
    unauthorized,
    indeterminate,
    audit_only,
};

pub const Obligation = struct {};

pub const AuditFields = struct {
    subject: ?[]const u8 = null,
    action_name: ?[]const u8 = null,
    resource_summary: ?[]const u8 = null,
    decision_reason: ?[]const u8 = null,
};

pub const PolicyDecision = struct {
    kind: PolicyDecisionKind,
    reason_code: []const u8,
    obligations: []const Obligation = &.{},
    audit_fields: AuditFields = .{},
    cacheable: bool = false,
};

pub const DecisionRequest = struct {
    principal: *const principal_mod.Principal,
    action: Action,
    resource: ResourceRef,
};

// CANARY: REQ=REQ-GPS-PDP-002; FEATURE="GPS Decision Engine"; ASPECT=BuiltinRoleGrants; STATUS=TESTED; TEST=tests/test_gps_decide.zig; OWNER=security; UPDATED=2026-05-21
// Phase 6 (Task 6-6) migrated (:GraphGrant) records to (:Policy) rows at
// startup, and Phase 7 (Task 7-7) removed the graph_grant_check_fn path from
// decide(), leaving those rows the only way a grant reached it. That made a
// GRANT wait for a restart, kept a revoked grant's row, and let a grant on one
// graph match database-wide requests. REQ-SEC-PER-GRAPH-GRANTS (2026-10)
// reads grants from the live GraphRBACPolicy through graph_grant_check_fn
// again, scoped to the request's graph, and retires the migrated rows
// (grant_migration.retireMigratedGrantPolicies).
// REQ-GPS-INVARIANT-001 ASPECT=FailOpenInterim STATUS=COMPLETE for site #2.
const user_mgmt = @import("user_management.zig");
const execution = @import("../execution.zig");
const write_walk = @import("../execution/write_walk.zig");
const tenancy = @import("../execution/tenancy.zig");

/// Map a GPS Action to the user_management.Permission it requires.
/// Returns null for actions that have no legacy permission analogue (admin-only
/// actions are handled separately in later Phase 2 tasks).
fn actionToPermission(action: Action) ?user_mgmt.Permission {
    return switch (action) {
        .read, .match_, .show_metadata => .Read,
        .write, .create, .update, .delete => .Write,
        .schema => .Schema,
        else => null,
    };
}

// CANARY: REQ=REQ-GPS-CACHE-001; FEATURE="GPS Decision Cache"; ASPECT=ResourceHash; STATUS=TESTED; TEST=tests/test_gps_decision_cache.zig; OWNER=security; UPDATED=2026-05-20
/// Hash a ResourceRef into a u64 for use as a decision-cache key component.
fn hashResource(r: ResourceRef) u64 {
    var hasher = std.hash.Wyhash.init(0);
    switch (r) {
        .database => hasher.update("db"),
        .graph => |g| {
            hasher.update("graph:");
            hasher.update(g);
        },
        .tenant => |t| {
            hasher.update("tenant:");
            hasher.update(t);
        },
        .node => |n| {
            hasher.update("node:");
            hasher.update(n.graph);
        },
        .edge => |e| {
            hasher.update("edge:");
            hasher.update(e.graph);
        },
        .procedure => |p| {
            hasher.update("proc:");
            hasher.update(p);
        },
        .metadata => |m| {
            hasher.update("meta:");
            hasher.update(m.kind);
        },
    }
    return hasher.final();
}

pub fn decide(allocator: std.mem.Allocator, req: *const DecisionRequest) !PolicyDecision {

    // CANARY: REQ=REQ-GPS-PDP-007; FEATURE="GPS Decision Engine"; ASPECT=InsecureAllowAll; STATUS=TESTED; TEST=tests/test_gps_decide.zig; OWNER=security; UPDATED=2026-05-20
    // --insecure-allow-all: process-wide kill-switch that short-circuits all
    // authorization logic. Set only when the flag is present at CLI startup.
    // This is the canonical bypass path. (The legacy auth-disabled
    // short-circuit lived in execution.checkPermission, removed in SONNY-2781.)
    if (g_insecure_allow_all.load(.acquire)) {
        return PolicyDecision{
            .kind = .allow,
            .reason_code = "insecure_allow_all",
        };
    }

    // CANARY: REQ=REQ-GPS-CACHE-001; FEATURE="GPS Decision Cache"; ASPECT=DecideLookup; STATUS=TESTED; TEST=tests/test_gps_decision_cache.zig; OWNER=security; UPDATED=2026-05-20
    // Cache lookup: only cache authenticated principals (auth_version != 0).
    // Anonymous / legacy paths use auth_version = 0 and are never cached so that
    // unauthenticated decisions can never be served from stale cache entries.
    const should_cache = req.principal.auth_version != 0;
    var cache_key: ?decision_cache.Key = null;
    if (should_cache) {
        if (decision_cache.getGlobalCache()) |cache| {
            // CANARY: REQ=REQ-GPS-CACHE-002; FEATURE="GPS Decision Cache"; ASPECT=PrincipalIdentityKey; STATUS=TESTED; TEST=geode-test-harness/geodetestlab-cli/specs/gps_phase7_alter_show_explain.yml; OWNER=security; UPDATED=2026-05-21
            // Mix the principal's username (or user_id) into the cache key so a
            // decision for one principal is never served to another. Without this
            // mix bob's "unauthorized" decision could be returned to alice when
            // both share the same (auth_version, policy_version) tuple.
            //
            // A policy expression can also read the session's tenant and
            // active graph (current_tenant(), current_graph()), so they are
            // mixed in as well: the same user in another tenant or graph is a
            // different key. Each field is length-prefixed so adjacent fields
            // cannot run together.
            const principal_hash: u64 = blk: {
                var h = std.hash.Wyhash.init(0);
                if (req.principal.username) |u| h.update(u);
                if (req.principal.user_id) |uid| h.update(std.mem.asBytes(&uid));
                for ([_]?[]const u8{ req.principal.tenant_id, req.principal.active_graph }) |field| {
                    if (field) |v| {
                        const len: u64 = v.len;
                        h.update(std.mem.asBytes(&len));
                        h.update(v);
                    } else h.update("\x00null");
                }
                break :blk h.final();
            };
            const key = decision_cache.Key{
                .auth_version = req.principal.auth_version,
                .policy_version = policy_version.getPolicyVersion(),
                .action_tag = @intFromEnum(req.action),
                .resource_hash = hashResource(req.resource),
                .principal_hash = principal_hash,
            };
            cache_key = key;
            if (cache.lookup(key)) |cached| {
                return cached;
            }
        }
    }

    // CANARY: REQ=REQ-GPS-CACHE-001; FEATURE="GPS Decision Cache"; ASPECT=DecideInsert; STATUS=TESTED; TEST=tests/test_gps_decision_cache.zig; OWNER=security; UPDATED=2026-05-20
    // Helper: insert a decision into the cache (if cache_key was set) then return it.
    // error-policy: A — allocation errors from cache.insert are swallowed; a cache
    // failure must never block an authorization decision (decision still returned).
    const cacheAndReturn = struct {
        fn f(key: ?decision_cache.Key, d: PolicyDecision) PolicyDecision {
            if (key) |k| {
                if (decision_cache.getGlobalCache()) |cache| {
                    cache.insert(k, d) catch {};
                }
            }
            return d;
        }
    }.f;

    if (req.principal.username == null) {
        // Do not cache unauthenticated decisions — auth_version is 0 for these
        // paths, so cache_key is already null and cacheAndReturn is a no-op.
        return cacheAndReturn(cache_key, PolicyDecision{
            .kind = .unauthenticated,
            .reason_code = "no_principal",
        });
    }

    // CANARY: REQ=REQ-SONNY-2756-POLICY-CATALOG-LOCK; FEATURE="GPS Policy Evaluation"; ASPECT=DecideOneCatalog; STATUS=TESTED; TEST=tests/test_sonny2756_policy_catalog_concurrency.zig; OWNER=security; UPDATED=2026-11-11
    // SONNY-2756: one shared hold on the policy catalog from the deny scan to
    // the allow scan, so the decision is the one a single catalog gives and
    // no policy change frees what the scans read. A change (CREATE, ALTER or
    // DROP POLICY on another connection) waits for it, briefly: nothing in
    // between blocks. The cache key above carries the policy version read
    // before this hold; a change bumps the version under its exclusive hold,
    // after changing the catalog, so a decision computed from the old
    // catalog is never cached under the new version.
    const pc = @import("policy_catalog.zig");
    const view: ?pc.PolicyCatalog.ReadView = if (pc.getGlobalCatalog()) |cat| cat.acquireRead() else null;
    defer if (view) |v| v.release();
    const policies: []const pc.Policy = if (view) |v| v.policies() else &.{};

    // CANARY: REQ=REQ-SONNY-2744-GPS-DENY-OVERRIDES; FEATURE="GPS Policy Evaluation"; ASPECT=DenyOverridesAllow; STATUS=TESTED; TEST=tests/test_sonny2744_gps_deny.zig; OWNER=security; UPDATED=2026-09-25
    // SONNY-2744: a matching deny-effect policy refuses the request, whatever
    // would allow it below: a builtin role, an Admin shortcut (decrypt_field,
    // unwrap_key) or an allow policy. The policy catalog below used to skip
    // deny policies, so a deny never denied. Only actions a policy can name
    // (`policyMatchesAction`) can be denied; --insecure-allow-all, above,
    // still overrides everything.
    if (denyPolicyIn(policies, allocator, req)) {
        return cacheAndReturn(cache_key, PolicyDecision{
            .kind = .deny,
            .reason_code = "policy_deny",
        });
    }
    if (view) |v| {
        if (closedByRefusedPolicy(v.refused(), req.principal, req.action, req.resource)) {
            return cacheAndReturn(cache_key, PolicyDecision{
                .kind = .deny,
                .reason_code = "unusable_policy_record",
            });
        }
    }

    // CANARY: REQ=REQ-GPS-METADATA-000; FEATURE="GPS Metadata Isolation"; ASPECT=DecideShowMetadata; STATUS=TESTED; TEST=tests/test_gps_show_metadata.zig; OWNER=security; UPDATED=2026-05-20
    // show_metadata is always allowed at the decision layer for authenticated
    // principals. The actual metadata handlers filter rows by tenant and
    // accessible graphs (Phase 3 tasks 3-4 through 3-8). Evaluated after the
    // unauthenticated check so anonymous callers still receive .unauthenticated.
    if (req.action == .show_metadata) {
        return cacheAndReturn(cache_key, PolicyDecision{
            .kind = .allow,
            .reason_code = "show_metadata_audit_only",
        });
    }

    // CANARY: REQ=REQ-GPS-PROC-001; FEATURE="GPS Procedure Enforcement"; ASPECT=AdminAllowed; STATUS=TESTED; TEST=tests/test_gps_procedure_enforcement.zig; OWNER=security; UPDATED=2026-05-20
    // CANARY: REQ=REQ-GPS-PROC-001; FEATURE="GPS Procedure Enforcement"; ASPECT=ReadOnlyForMutatingDenied; STATUS=TESTED; TEST=tests/test_gps_procedure_enforcement.zig; OWNER=security; UPDATED=2026-05-20
    // Phase 5 task 5-1: execute_procedure — Admin is always allowed. For other
    // principals the registry remaps the action to .read (read_only procedures)
    // or .write (mutating procedures) before calling decide(), so this branch
    // handles only the unknown-classification fallback where the raw
    // .execute_procedure action arrives. Without a builtin-role that maps to
    // Read or Write (e.g., ReadOnly has Read, Admin has all), this falls through
    // to the policy catalog. A bare .execute_procedure action with no policy
    // match produces .unauthorized — preserving the fail-closed default.
    if (req.action == .execute_procedure) {
        for (req.principal.roles) |role_name| {
            if (std.mem.eql(u8, role_name, "Admin")) {
                return cacheAndReturn(cache_key, PolicyDecision{
                    .kind = .allow,
                    .reason_code = "execute_procedure_admin",
                });
            }
        }
        // Fall through: no builtin-role shortcut for the raw execute_procedure
        // action — the policy catalog below is the last resort.
    }

    // CANARY: REQ=REQ-GPS-FLE-001; FEATURE="GPS FLE Enforcement"; ASPECT=DecryptFieldGate; STATUS=TESTED; TEST=tests/test_gps_fle_enforcement.zig; OWNER=security; UPDATED=2026-05-20
    // CANARY: REQ=REQ-GPS-FLE-001; FEATURE="GPS FLE Enforcement"; ASPECT=UnwrapKeyGate; STATUS=TESTED; TEST=tests/test_gps_fle_enforcement.zig; OWNER=security; UPDATED=2026-05-20
    // Phase 5 task 5-3: explicit GPS gates for FLE decrypt_field and unwrap_key.
    // Admin is always allowed. Other principals must have an explicit Policy in
    // the catalog with action = .decrypt_field or .unwrap_key respectively.
    // If no matching policy exists, decide() returns .unauthorized (fail-closed).
    // The fallthrough to the policy catalog below handles the explicit-allow case.
    if (req.action == .decrypt_field or req.action == .unwrap_key) {
        for (req.principal.roles) |role_name| {
            if (std.mem.eql(u8, role_name, "Admin")) {
                return cacheAndReturn(cache_key, PolicyDecision{
                    .kind = .allow,
                    .reason_code = "fle_admin",
                });
            }
        }
        // Non-admin: fall through to policy catalog. If a Policy row with
        // action = .decrypt_field (or .unwrap_key) and expression_source = "true"
        // exists, the catalog loop below grants access. Without such a policy,
        // decide() returns .unauthorized after the catalog loop.
    }

    // CANARY: REQ=REQ-GPS-BIND-001; FEATURE="GPS BindGraph Action"; ASPECT=AdminAllowed; STATUS=TESTED; TEST=tests/test_gps_bind_graph.zig; OWNER=security; UPDATED=2026-05-20
    // CANARY: REQ=REQ-GPS-BIND-001; FEATURE="GPS BindGraph Action"; ASPECT=GrantWidening; STATUS=TESTED; TEST=tests/test_gps_bind_graph.zig; OWNER=security; UPDATED=2026-05-20
    // Phase 3 task 3-1: bind_graph — Admin always allowed; non-admin requires a
    // Read grant on the target graph via graph_grant_check_fn. This is the
    // non-bypassable gate for USE GRAPH and any operation that switches the
    // active graph context. Evaluated before generic role/permission mapping so
    // it cannot be widened by a permission-level grant for unrelated actions.
    if (req.action == .bind_graph) {
        for (req.principal.roles) |role_name| {
            if (std.mem.eql(u8, role_name, "Admin")) {
                return cacheAndReturn(cache_key, PolicyDecision{
                    .kind = .allow,
                    .reason_code = "bind_graph_admin",
                });
            }
        }
        if (req.resource == .graph) {
            const target_graph = req.resource.graph;
            if (execution.graph_grant_check_fn) |grant_fn| {
                if (req.principal.username) |uname| {
                    if (grant_fn(uname, target_graph, 0)) {
                        return cacheAndReturn(cache_key, PolicyDecision{
                            .kind = .allow,
                            .reason_code = "bind_graph_grant",
                        });
                    }
                }
            }
        }
        // CANARY: REQ=REQ-GPS-BIND-001; FEATURE="GPS BindGraph Action"; ASPECT=ReadWritePermissiveSingleTenant; STATUS=TESTED; TEST=geodetestlab/specs/rls_cross_tenant_query_shapes.yml; OWNER=security; UPDATED=2026-07-08
        // Additive/permissive per-graph binding in the default single-tenant config.
        // The per-graph grant is ADDITIVE, not mandatory, for a ReadWrite principal
        // in a non-strict deployment: ReadWrite already holds a baseline write
        // capability over the single tenant's graphs (the QUIC HELLO path lets it
        // auto-create and bind brand-new graphs with no grant), so denying it an
        // *existing* ungranted graph is inconsistent and breaks the documented
        // permissive-single-tenant model — RLS/ABAC/FLE govern row/field access,
        // NOT graph-bind (see CLAUDE.md "Auth DDL persistence"). ReadOnly holds NO
        // baseline graph capability, so it still requires an explicit grant: this
        // preserves the NEW-1 (#861) cross-graph BOLA fix, whose regression test
        // (tests/test_new1_cross_graph_bola.zig) denies a *ReadOnly* user an
        // ungranted graph. When strict tenancy is in effect (auto-enabled for any
        // multi-tenant deployment — GAP-0848), the grant is mandatory for every
        // non-admin role, so this permissive path is gated on !isStrictTenancy().
        if (!tenancy.isStrictTenancy()) {
            for (req.principal.roles) |role_name| {
                if (std.mem.eql(u8, role_name, "ReadWrite")) {
                    return cacheAndReturn(cache_key, PolicyDecision{
                        .kind = .allow,
                        .reason_code = "bind_graph_readwrite_permissive_single_tenant",
                    });
                }
            }
        }
        return cacheAndReturn(cache_key, PolicyDecision{
            .kind = .unauthorized,
            .reason_code = "bind_graph_no_evidence",
        });
    }

    // CANARY: REQ=REQ-GPS-ADMIN-TENANT-001; FEATURE="GPS AdminTenant Action"; ASPECT=AdminAllowed; STATUS=TESTED; TEST=tests/test_gap0839_tenant_lifecycle.zig; OWNER=security; UPDATED=2026-06-08
    // GAP-0839: admin_tenant — the authorization gate for tenant lifecycle
    // administration (CALL geode.tenant.create/list/show/drop/set_quota).
    // Admin is always allowed; any non-Admin principal is denied (fail-closed).
    // There is no permission-level analogue (actionToPermission returns null for
    // admin_tenant), so without this branch every caller — including Admin —
    // would fall through to the policy catalog and be denied, leaving tenant
    // administration unreachable. Tenant admin is intentionally admin-only and
    // is NOT widenable by a graph/Read/Write grant; only the Admin builtin role
    // (or, in a future iteration, an explicit admin_tenant Policy) authorizes it.
    if (req.action == .admin_tenant) {
        for (req.principal.roles) |role_name| {
            if (std.mem.eql(u8, role_name, "Admin")) {
                return cacheAndReturn(cache_key, PolicyDecision{
                    .kind = .allow,
                    .reason_code = "admin_tenant_admin",
                });
            }
        }
        return cacheAndReturn(cache_key, PolicyDecision{
            .kind = .unauthorized,
            .reason_code = "admin_tenant_not_admin",
        });
    }

    // Phase 2 task 2-4: builtin-role evaluation.
    // Walk the principal's roles slice, resolve each to a user_management.Role,
    // and ask hasPermission() — preserving legacy semantics bit-identically.
    // Task 2-9 layers the insecure-allow-all flag (handled above).
    // Phase 7 task 7-7: graph-grant widening shim removed; policy_catalog below
    // is the sole path for grant-based widening after builtin-role evaluation.
    if (actionToPermission(req.action)) |perm| {
        for (req.principal.roles) |role_name| {
            if (user_mgmt.Role.fromString(role_name)) |role| {
                if (user_mgmt.hasPermission(role, perm)) {
                    return cacheAndReturn(cache_key, PolicyDecision{
                        .kind = .allow,
                        .reason_code = "builtin_role",
                    });
                }
            }
        }
    }

    // CANARY: REQ=REQ-SEC-DEFAULT-ROLE-FAIL-CLOSED; FEATURE="FailClosedDefaultRole"; ASPECT=GrantOnlyGraphAccess; STATUS=TESTED; TEST=tests/test_default_role_fail_closed.zig; OWNER=security; UPDATED=2026-10-11
    // CANARY: REQ=REQ-SEC-PER-GRAPH-GRANTS; FEATURE="PerGraphGrants"; ASPECT=LiveGrantInDecide; STATUS=TESTED; TEST=tests/test_per_graph_grants.zig; OWNER=security; UPDATED=2026-10-11
    // Per-graph grants, for every role. The builtin role above allows an
    // action on every graph; a per-graph grant allows its own action on its
    // own graph only: READ allows read, WRITE allows write, SCHEMA allows
    // schema (docs/GQL_AUTH_DDL.md: grants are additive over the global role).
    // The grant is read from the live GraphRBACPolicy, which GRANT and REVOKE
    // update at once (and bump the policy version, so no cached decision
    // outlives them). Grants used to reach this function only as Policy rows
    // that grant_migration wrote at startup: a GRANT did nothing until a
    // restart, a REVOKE never removed the row, and the row, scoped to one
    // graph, also matched database-wide requests (`policyMatchesResource`), so
    // a WRITE grant on one graph allowed writes on all of them. A request on
    // no graph in particular (the database, a procedure, `*`) is never allowed
    // by a grant, and a deny policy, applied above, overrides one.
    if (resourceGraph(req.resource)) |graph| {
        if (grantActionCode(req.action)) |code| {
            if (execution.graph_grant_check_fn) |grant_fn| {
                if (req.principal.username) |uname| {
                    if (grant_fn(uname, graph, code)) {
                        return cacheAndReturn(cache_key, PolicyDecision{
                            .kind = .allow,
                            .reason_code = "graph_grant",
                        });
                    }
                }
            }
        }
    }

    // CANARY: REQ=REQ-GPS-POLICY-EVAL-001; FEATURE="GPS Policy Evaluation"; ASPECT=ExplicitAllow; STATUS=TESTED; TEST=tests/test_gps_policy_evaluation.zig; OWNER=security; UPDATED=2026-05-20
    // CANARY: REQ=REQ-GPS-EXPR-001; FEATURE="GPS Expression Compilation"; ASPECT=DecideEvalExpression; STATUS=TESTED; TEST=tests/test_gps_policy_expression.zig; OWNER=security; UPDATED=2026-05-20
    // Phase 4: explicit policy match via the global PolicyCatalog.
    // Phase 5 (Task 5-4): attribute-based expression predicates are now
    // evaluated via the compiled CompiledExpression stored on each Policy.
    for (policies) |*policy| {
        // SONNY-2744: deny policies were applied above.
        if (policy.effect != .allow) continue;
        if (!policy.enabled) continue;
        if (!policyMatchesAction(policy.*, req.action)) continue;
        if (!policyCovers(policy.*, req.resource)) continue;
        if (policyExpressionHolds(allocator, policy, req)) {
            return cacheAndReturn(cache_key, PolicyDecision{
                .kind = .allow,
                .reason_code = "policy_match",
            });
        }
    }

    return cacheAndReturn(cache_key, PolicyDecision{
        .kind = .unauthorized,
        .reason_code = "no_evidence",
    });
}

/// SONNY-2744: is there an enabled deny-effect policy among `policies` (a
/// catalog the caller holds, SONNY-2756) that matches `req` (action, resource
/// and USING expression)? SONNY-2753: resources match by `policyCovers`, as
/// for allow policies: a policy scoped to one graph covers that graph and its
/// nodes and edges only.
fn denyPolicyIn(policies: []const @import("policy_catalog.zig").Policy, allocator: std.mem.Allocator, req: *const DecisionRequest) bool {
    for (policies) |*policy| {
        if (policy.effect != .deny) continue;
        if (!policy.enabled) continue;
        if (!policyMatchesAction(policy.*, req.action)) continue;
        if (!policyCovers(policy.*, req.resource)) continue;
        if (policyExpressionHolds(allocator, policy, req)) return true;
    }
    return false;
}

// CANARY: REQ=REQ-AUDIT-ROWSEC-UNUSABLE-POLICIES; FEATURE="GPS Policy Evaluation"; ASPECT=RefusedRecordClosesGraph; STATUS=TESTED; TEST=tests/test_audit_rowsec_unusable_policies.zig; OWNER=security; UPDATED=2026-12-23
/// A stored policy that could not be loaded closes the graph it belongs to
/// ("*": every graph) to everyone but an Admin: reads, writes, schema changes
/// and field decryption. Binding the graph and the metadata listings stay as
/// they are.
fn closedByRefusedPolicy(refused: []const @import("policy_catalog.zig").RefusedPolicy, principal: *const principal_mod.Principal, action: Action, resource: ResourceRef) bool {
    if (refused.len == 0 or !closableAction(action) or isAdmin(principal)) return false;
    for (refused) |*r| {
        if (r.enabled and scopeCovers(r.scope_graph, resource)) return true;
    }
    return false;
}

/// As `closedByRefusedPolicy`, for a request that touches every graph.
fn closedOnAnyGraph(refused: []const @import("policy_catalog.zig").RefusedPolicy, principal: *const principal_mod.Principal) bool {
    if (refused.len == 0 or isAdmin(principal)) return false;
    for (refused) |*r| {
        if (r.enabled) return true;
    }
    return false;
}

fn closableAction(action: Action) bool {
    return switch (action) {
        .read, .match_, .write, .create, .update, .delete, .schema, .decrypt_field => true,
        else => false,
    };
}

fn isAdmin(principal: *const principal_mod.Principal) bool {
    for (principal.roles) |role_name| {
        if (std.mem.eql(u8, role_name, "Admin")) return true;
    }
    return false;
}

// CANARY: REQ=REQ-SONNY-2753-GRAPH-SCOPED-DENY; FEATURE="GPS Policy Evaluation"; ASPECT=EveryGraphDeny; STATUS=TESTED; TEST=tests/test_sonny2753_graph_scoped_deny.zig; OWNER=security; UPDATED=2026-11-11
/// SONNY-2753: does an enabled deny-effect policy for `action` (by
/// `policyMatchesAction`) whose USING expression holds for `principal` apply
/// on ANY graph, whatever its scope? A request that changes every graph at
/// once (a self-locking procedure CALL, `writePermitted`; index, constraint
/// and schema DDL, catalogued database-wide, `schemaPermittedEverywhere`)
/// changes the graph a deny is scoped to as well, so such a deny refuses it.
/// --insecure-allow-all bypasses this too, as it bypasses `decide`.
///
/// SONNY-2756: `actions` are checked under one shared hold of the catalog.
fn denyOnAnyGraph(allocator: std.mem.Allocator, principal: *const principal_mod.Principal, actions: []const Action) bool {
    if (g_insecure_allow_all.load(.acquire)) return false;
    const pc = @import("policy_catalog.zig");
    const cat = pc.getGlobalCatalog() orelse return false;
    const view = cat.acquireRead();
    defer view.release();
    for (actions) |action| {
        if (denyOnAnyGraphIn(view.policies(), allocator, principal, action)) return true;
    }
    return closedOnAnyGraph(view.refused(), principal);
}

fn denyOnAnyGraphIn(policies: []const @import("policy_catalog.zig").Policy, allocator: std.mem.Allocator, principal: *const principal_mod.Principal, action: Action) bool {
    const req = DecisionRequest{ .principal = principal, .action = action, .resource = .{ .database = {} } };
    for (policies) |*policy| {
        if (policy.effect != .deny) continue;
        if (!policy.enabled) continue;
        if (!policyMatchesAction(policy.*, action)) continue;
        if (policyExpressionHolds(allocator, policy, &req)) return true;
    }
    return false;
}

/// SONNY-2753: is there a deny for `action` on `graph` (a policy scoped to
/// `graph` or `*`)? The procedure gate's graph check: a procedure is a
/// resource of its own, which only `*` policies cover, and it runs on a
/// graph, which the graph's policies cover.
fn denyOnGraph(allocator: std.mem.Allocator, principal: *const principal_mod.Principal, action: Action, graph: []const u8) bool {
    if (g_insecure_allow_all.load(.acquire)) return false;
    const pc = @import("policy_catalog.zig");
    const cat = pc.getGlobalCatalog() orelse return false;
    const view = cat.acquireRead();
    defer view.release();
    const req = DecisionRequest{ .principal = principal, .action = action, .resource = .{ .graph = graph } };
    return denyPolicyIn(view.policies(), allocator, &req) or
        closedByRefusedPolicy(view.refused(), principal, action, req.resource);
}

/// Does `policy`'s USING expression hold for `req`? The trivial "true" holds.
/// A policy whose expression failed to compile when it was loaded
/// (`PolicyCatalog.policyIsValid` false) is kept fail-closed: as an allow it
/// never holds (it grants nothing), and, SONNY-2744, as a deny it always holds
/// (it keeps refusing) until an operator rewrites it.
fn policyExpressionHolds(allocator: std.mem.Allocator, policy: *const @import("policy_catalog.zig").Policy, req: *const DecisionRequest) bool {
    const policy_expression = @import("policy_expression.zig");
    const cexpr = if (policy.compiled) |*compiled| compiled else {
        if (std.mem.eql(u8, policy.expression_source, "true")) return true;
        return policy.effect == .deny;
    };

    // CANARY: REQ=REQ-GPS-ABAC-001; FEATURE="GPS ABAC Predicates"; ASPECT=DecidePopulateAttributes; STATUS=TESTED; TEST=tests/test_gps_abac_predicates.zig; OWNER=security; UPDATED=2026-05-22
    // Build an evaluation context from the current request.
    // Phase 6 (Task 6-2): principal_attributes is populated from the
    // caller's AttributeMap so that eq_principal_attr predicates can
    // match ABAC key/value pairs without any additional allocation.
    //
    // GAP-0284 (2026-05-22): the principal carried by every transport
    // (QUIC, gRPC, MCP, distributed) is currently constructed with
    // attributes=emptySentinel() because derivePrincipal() runs without
    // an allocator. To make ABAC predicates actually fire, fall back
    // to the security/user_attribute_store snapshot keyed by the
    // authenticated username when the principal's own attribute slice
    // is empty.
    var attrs = SessionAttributes.resolve(allocator, req.principal.attributes.entries, req.principal.username) catch {
        // The principal's attributes cannot be read. Fail closed: a deny
        // holds, and an allow sees no attributes (so grants on none).
        if (policy.effect == .deny) return true;
        return policy_expression.evaluate(cexpr, .{
            .current_user = req.principal.username,
            .current_tenant = req.principal.tenant_id,
            .current_graph = req.principal.active_graph,
            .resource_label = null,
        });
    };
    defer attrs.deinit();
    const ctx = policy_expression.PolicyEvalContext{
        .current_user = req.principal.username,
        .current_tenant = req.principal.tenant_id,
        .current_graph = req.principal.active_graph,
        .resource_label = switch (req.resource) {
            // For node resources, use the first label as resource_label.
            // Phase 5: a richer label-set predicate can land in Phase 6.
            else => null,
        },
        .principal_attributes = attrs.entries,
        // A statement-level decision has no row: every row condition in the
        // expression is unknown, which `evaluate` reports as not holding
        // (see policy_expression.evalRowCondition).
        .row = null,
    };
    return policy_expression.evaluate(cexpr, ctx);
}

/// The principal attributes a policy expression reads, resolved once.
///
/// GAP-0284 (2026-05-22): the principal carried by every transport (QUIC,
/// gRPC, MCP, distributed) is currently constructed with
/// attributes=emptySentinel() because derivePrincipal() runs without an
/// allocator. To make ABAC predicates actually fire, fall back to the
/// security/user_attribute_store snapshot keyed by the authenticated username
/// when the principal's own attribute slice is empty.
const SessionAttributes = struct {
    allocator: std.mem.Allocator,
    entries: []const @import("policy_expression.zig").AttributeEntry,
    owned: ?[]@import("policy_expression.zig").AttributeEntry = null,

    const AttributeEntry = @import("policy_expression.zig").AttributeEntry;

    fn resolve(allocator: std.mem.Allocator, raw_entries: []const principal_mod.AttributeMap.Entry, username: ?[]const u8) !SessionAttributes {
        comptime std.debug.assert(@sizeOf(principal_mod.AttributeMap.Entry) == @sizeOf(AttributeEntry));
        if (raw_entries.len > 0) {
            return .{
                .allocator = allocator,
                .entries = @as([*]const AttributeEntry, @ptrCast(raw_entries.ptr))[0..raw_entries.len],
            };
        }
        const uname = username orelse return .{ .allocator = allocator, .entries = &.{} };
        const snap = try @import("user_attr_store").snapshotEntries(allocator, uname, AttributeEntry);
        return .{ .allocator = allocator, .entries = snap, .owned = snap };
    }

    fn deinit(self: *SessionAttributes) void {
        const snap = self.owned orelse return;
        for (snap) |e| {
            self.allocator.free(e.key);
            self.allocator.free(e.value);
        }
        self.allocator.free(snap);
    }
};

// CANARY: REQ=REQ-RLS-SESSION-ROW-CONDITIONS; FEATURE="GPS Row Conditions"; ASPECT=RowPolicyApplicability; STATUS=TESTED; TEST=tests/test_rls_session_row_conditions.zig; OWNER=security; UPDATED=2026-10-11
/// The session a row condition is evaluated for. Built per read from the
/// active execution context, so a session function is always this session's
/// value at query time, never a value captured when the policy was created.
pub const RowSession = struct {
    username: ?[]const u8,
    tenant_id: ?[]const u8,
    active_graph: ?[]const u8,
    attributes: []const principal_mod.AttributeMap.Entry = &.{},
};

// CANARY: REQ=REQ-AUDIT-ROWSEC-UNUSABLE-POLICIES; FEATURE="GPS Policy Evaluation"; ASPECT=UncompiledPolicyHidesRows; STATUS=TESTED; TEST=tests/test_audit_rowsec_unusable_policies.zig; OWNER=security; UPDATED=2026-12-23
/// Does `policy` filter rows: enabled, for READ or MATCH (the only actions
/// DDL accepts a row condition for), and with a row condition or a USING text
/// that does not compile (`PolicyCatalog.decidesRows`)? The second kind was
/// left out, so a row condition that no longer compiled stopped filtering.
fn isRowPolicy(policy: *const @import("policy_catalog.zig").Policy) bool {
    if (!policy.enabled) return false;
    if (!@import("policy_catalog.zig").PolicyCatalog.decidesRows(policy)) return false;
    for (policy.actions) |a| {
        if (a == .read or a == .match_) return true;
    }
    return false;
}

fn rowPolicyScopeMatches(scope_graph: []const u8, graph_name: []const u8) bool {
    return std.mem.eql(u8, scope_graph, "*") or std.mem.eql(u8, scope_graph, graph_name);
}

/// Is any row policy installed? The read path uses this to send reads to
/// the executor that applies `rowPoliciesAllow` to every row, instead of a
/// fast path that applies no row-level security.
pub fn rowPoliciesConfigured() bool {
    const pc = @import("policy_catalog.zig");
    const cat = pc.getGlobalCatalog() orelse return false;
    const view = cat.acquireRead();
    defer view.release();
    for (view.refused()) |*r| {
        if (r.enabled) return true;
    }
    if (cat.row_condition_policies == 0) return false;
    for (view.policies()) |*policy| {
        if (isRowPolicy(policy)) return true;
    }
    return false;
}

// CANARY: REQ=REQ-RLS-SESSION-ROW-CONDITIONS; FEATURE="GPS Row Conditions"; ASPECT=RowPolicyVerdict; STATUS=TESTED; TEST=tests/test_rls_session_row_conditions.zig; OWNER=security; UPDATED=2026-10-11
/// May `session` read a row of `graph_name` whose properties `row` reads,
/// under the policies with row conditions (`owner = current_user()`)?
///
/// A policy whose USING text does not compile, and a stored policy record
/// that could not be loaded, hide every row in their scope: what they were
/// written to keep back is not known. (The caller lets an Admin past.)
///
/// The other row policies that apply are the enabled READ / MATCH policies
/// with a row condition whose scope is `*` or `graph_name`. With none, the row is
/// visible (they are an overlay, as other RLS policies are). Otherwise, as in
/// PostgreSQL, the row is visible only if at least one allow policy's
/// condition holds for it and no deny policy's condition does.
///
/// Every row is decided afresh for the session in hand: the decision is never
/// put in the GPS decision cache, so one user's verdict cannot be served to
/// another. Fail-closed: a condition that cannot be evaluated (a missing,
/// null or non-string property, a missing session value, or attributes that
/// cannot be read) does not hold for an allow policy and does hold for a deny
/// policy. AND / OR propagate an unknown comparison with three-valued logic
/// (`policy_expression.evaluateTruth`) before that decision (SONNY-4878).
/// Refused memory is an error, not a decision about the row.
pub fn rowPoliciesAllow(allocator: std.mem.Allocator, session: RowSession, graph_name: []const u8, row: @import("policy_expression.zig").RowAccessor) std.mem.Allocator.Error!bool {
    const policy_expression = @import("policy_expression.zig");
    const pc = @import("policy_catalog.zig");
    const cat = pc.getGlobalCatalog() orelse return true;
    const view = cat.acquireRead();
    defer view.release();
    for (view.refused()) |*r| {
        if (r.enabled and rowPolicyScopeMatches(r.scope_graph, graph_name)) return false;
    }
    if (cat.row_condition_policies == 0) return true;

    var attrs: ?SessionAttributes = null;
    var attrs_failed = false;
    defer if (attrs) |*a| a.deinit();

    var allow_applies = false;
    var allowed = false;
    for (view.policies()) |*policy| {
        if (!isRowPolicy(policy)) continue;
        if (!rowPolicyScopeMatches(policy.scope_graph, graph_name)) continue;
        const cexpr = if (policy.compiled) |*c| c else return false;

        var entries: []const policy_expression.AttributeEntry = &.{};
        if (cexpr.reads_attributes) {
            if (attrs == null and !attrs_failed) {
                attrs = SessionAttributes.resolve(allocator, session.attributes, session.username) catch |err| blk: {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    attrs_failed = true;
                    break :blk null;
                };
            }
            if (attrs) |a| entries = a.entries else if (policy.effect == .deny) return false;
        }

        // SONNY-4878: three-valued. A deny applies unless its condition is
        // FALSE (an unknown comparison withholds the row); an allow matches
        // only when its condition is TRUE.
        const t = policy_expression.evaluateTruth(cexpr, .{
            .current_user = session.username,
            .current_tenant = session.tenant_id,
            .current_graph = session.active_graph,
            .resource_label = null,
            .principal_attributes = entries,
            .row = row,
        });
        switch (policy.effect) {
            .deny => if (t != .false_) return false,
            .allow => {
                allow_applies = true;
                if (t == .true_) allowed = true;
            },
        }
    }
    return !allow_applies or allowed;
}

// CANARY: REQ=REQ-SEC-DEFAULT-ROLE-FAIL-CLOSED; FEATURE="FailClosedDefaultRole"; ASPECT=GrantOnlyPrincipal; STATUS=TESTED; TEST=tests/test_default_role_fail_closed.zig; OWNER=security; UPDATED=2026-10-11
/// Is `principal` a user with no stored role (`user_management.Role.None`)?
/// Such a principal holds no global permission and reaches a graph only
/// through a per-graph grant on it.
pub fn isGrantOnly(principal: *const principal_mod.Principal) bool {
    const none_name = @tagName(user_mgmt.Role.None);
    for (principal.roles) |role_name| {
        if (std.mem.eql(u8, role_name, none_name)) return true;
    }
    return false;
}

/// The per-graph grant action code (`GraphRBACPolicy`: 0=read, 1=write,
/// 2=schema) that covers `action`, or null when no per-graph grant does.
fn grantActionCode(action: Action) ?u8 {
    return switch (action) {
        .read, .match_ => 0,
        .write, .create, .update, .delete => 1,
        .schema => 2,
        else => null,
    };
}

/// The one graph `resource` lies in, or null when it lies in no graph in
/// particular: the database, a tenant, a procedure, metadata, or the
/// wildcard graph `*` (every graph at once).
fn resourceGraph(resource: ResourceRef) ?[]const u8 {
    const graph = switch (resource) {
        .graph => |g| g,
        .node => |n| n.graph,
        .edge => |e| e.graph,
        .database, .tenant, .procedure, .metadata => return null,
    };
    if (std.mem.eql(u8, graph, "*")) return null;
    return graph;
}

/// `decide(action, graph)` is allow; an error is no.
fn allowedOn(allocator: std.mem.Allocator, principal: *const principal_mod.Principal, action: Action, graph: []const u8) bool {
    const req = DecisionRequest{
        .principal = principal,
        .action = action,
        .resource = .{ .graph = graph },
    };
    const decision = decide(allocator, &req) catch return false;
    return decision.kind == .allow;
}

// CANARY: REQ=REQ-SEC-PER-GRAPH-GRANTS; FEATURE="PerGraphGrants"; ASPECT=GraphReadGate; STATUS=TESTED; TEST=tests/test_per_graph_grants.zig; OWNER=security; UPDATED=2026-10-11
// CANARY: REQ=REQ-SONNY-2781-GPS-ACTION-ENFORCEMENT; FEATURE="GPS Policy Evaluation"; ASPECT=ReadGateDecide; STATUS=TESTED; TEST=tests/test_sonny2781_gps_action_enforcement.zig; OWNER=security; UPDATED=2026-11-11
/// May `principal` read the data of `graph`? `decide(match_, graph)`, for
/// every principal: a builtin role with Read (every graph, as before), a
/// READ grant on the graph, or an allow policy naming READ or MATCH on it;
/// and no deny naming READ or MATCH on it. SONNY-2781: a principal whose
/// builtin role holds Read skipped `decide`, so a DENY READ or DENY MATCH
/// never stopped a plain MATCH.
pub fn graphReadPermitted(allocator: std.mem.Allocator, principal: *const principal_mod.Principal, graph: []const u8) bool {
    return allowedOn(allocator, principal, .match_, graph);
}

// CANARY: REQ=REQ-SEC-PER-GRAPH-GRANTS; FEATURE="PerGraphGrants"; ASPECT=GraphWriteGate; STATUS=TESTED; TEST=tests/test_per_graph_grants.zig; OWNER=security; UPDATED=2026-10-11
/// The QUIC and gRPC handlers' write gate for a program that changes
/// `graph`'s data (`StatementPlan.lock_graph`), for every principal:
/// `decide(write, graph)`. A builtin role with Write allows it on every
/// graph, unchanged; a WRITE grant on `graph`, or an allow policy scoped to
/// `graph` or `*`, allows it there only; a deny policy on `graph` or `*`
/// refuses it. A grant or policy on another graph does not count: the gate
/// used to ask for write on the whole database, which any graph-scoped allow
/// policy matched, so a WRITE grant on one graph let its holder write every
/// graph.
pub fn writePermittedOn(allocator: std.mem.Allocator, principal: *const principal_mod.Principal, graph: []const u8) bool {
    return allowedOn(allocator, principal, .write, graph);
}

// CANARY: REQ=REQ-SONNY-2781-GPS-ACTION-ENFORCEMENT; FEATURE="GPS Policy Evaluation"; ASPECT=PerActionWriteGate; STATUS=TESTED; TEST=tests/test_sonny2781_gps_action_enforcement.zig; OWNER=security; UPDATED=2026-11-11
/// SONNY-2781: the QUIC and gRPC handlers' write gate for a program that
/// changes `graph`'s data (`StatementPlan.lock_graph`), by the actions the
/// program needs (`StatementPlan.actions`, the write walk that also decides
/// the lock and the read-only floor):
///
/// - CREATE / INSERT / INSERT VALUE / MERGE: `decide(create, graph)`;
/// - SET / REMOVE / a MERGE's ON MATCH SET: `decide(update, graph)`;
/// - DELETE / DETACH DELETE: `decide(delete, graph)`;
/// - graph, graph type, schema, index and constraint DDL:
///   `decide(write, graph)` and `decide(schema, graph)` (the executor's DDL
///   gates also ask SCHEMA on the graph the statement names, and on every
///   graph for catalog-wide DDL);
/// - a change no finer action names (a CALL of a procedure that changes
///   data, BACKUP / RESTORE): `decide` of WRITE, CREATE, UPDATE and DELETE.
///
/// WRITE is the umbrella (`policyMatchesAction`): a deny naming WRITE matches
/// every one of these requests, and an allow naming WRITE allows all but
/// SCHEMA; a deny naming CREATE, UPDATE or DELETE stops only the statements
/// that need it, and an allow naming one allows only them. A builtin role
/// with Write, and a per-graph WRITE grant, allow all of CREATE, UPDATE,
/// DELETE and WRITE. The gate used to ask `decide(write, graph)` alone, so a
/// deny naming CREATE, UPDATE or DELETE stopped nothing and an allow naming
/// one allowed nothing. An error answers no.
pub fn changePermittedOn(allocator: std.mem.Allocator, principal: *const principal_mod.Principal, graph: []const u8, actions: write_walk.Actions) bool {
    if (actions.create and !allowedOn(allocator, principal, .create, graph)) return false;
    if (actions.update and !allowedOn(allocator, principal, .update, graph)) return false;
    if (actions.delete and !allowedOn(allocator, principal, .delete, graph)) return false;
    if (actions.schema) {
        if (!allowedOn(allocator, principal, .write, graph)) return false;
        if (!allowedOn(allocator, principal, .schema, graph)) return false;
    }
    if (actions.write) {
        for ([_]Action{ .write, .create, .update, .delete }) |a| {
            if (!allowedOn(allocator, principal, a, graph)) return false;
        }
    }
    return true;
}

// CANARY: REQ=REQ-SONNY-2743-WHOLE-PROGRAM-GATE; FEATURE="StatementAuthorization"; ASPECT=WriteGate; STATUS=TESTED; TEST=tests/test_sonny2743_whole_program_gate.zig; OWNER=security; UPDATED=2026-09-25
/// SONNY-2743: may `principal` change the store as a whole, on no one graph
/// in particular? `decide(write, database)`: a builtin role with Write, or an
/// allow policy scoped to `*`. A grant or a policy scoped to one graph does
/// not allow it (REQ-SEC-PER-GRAPH-GRANTS). A program that changes one
/// graph's data is gated by `writePermittedOn` instead; this is the gate for
/// a program that writes no single graph (a self-locking procedure CALL that
/// takes each graph's lock itself). An error answers no.
///
/// SONNY-2753: such a program writes every graph, so a deny of WRITE (or of
/// CREATE, UPDATE or DELETE, which it cannot tell apart) on ANY graph refuses
/// it (`denyOnAnyGraph`). A graph-scoped deny no longer matches the database
/// itself in `decide`.
pub fn writePermitted(allocator: std.mem.Allocator, principal: *const principal_mod.Principal) bool {
    const req = DecisionRequest{
        .principal = principal,
        .action = .write,
        .resource = .{ .database = {} },
    };
    const decision = decide(allocator, &req) catch return false;
    if (decision.kind != .allow) return false;
    return !denyOnAnyGraph(allocator, principal, &.{ .write, .create, .update, .delete });
}

/// SONNY-2753: may `principal` change the schema of every graph at once
/// (index, constraint and schema DDL, catalogued database-wide;
/// `session_graph.maySchemaDatabase`)? `decide(schema, graph "*")` must
/// allow (Admin's Schema, or a `FOR SCHEMA` policy scoped to `*`; no grant
/// and no graph-scoped policy), and no DENY SCHEMA on any graph may apply:
/// such a change binds that graph too.
pub fn schemaPermittedEverywhere(allocator: std.mem.Allocator, principal: *const principal_mod.Principal) bool {
    const req = DecisionRequest{
        .principal = principal,
        .action = .schema,
        .resource = .{ .graph = "*" },
    };
    const decision = decide(allocator, &req) catch return false;
    if (decision.kind != .allow) return false;
    return !denyOnAnyGraph(allocator, principal, &.{.schema});
}

// CANARY: REQ=REQ-SONNY-2753-GRAPH-SCOPED-DENY; FEATURE="GPS Procedure Enforcement"; ASPECT=ProcedureGraphDeny; STATUS=TESTED; TEST=tests/test_sonny2753_graph_scoped_deny.zig; OWNER=security; UPDATED=2026-11-11
/// SONNY-2753: may `principal` run procedure `name`, asking `action` (read
/// for a read-only procedure, write for one that changes something), on
/// `graph` (the graph it runs on)? `decide(action, procedure)` must allow
/// (a builtin role, or a `*` policy: a procedure is no one graph's), and no
/// deny for `action` scoped to `graph` (or `*`) may apply. A deny scoped to
/// one graph used to match every procedure, so a DENY READ on g refused every
/// read-only procedure on every graph.
pub fn procedurePermitted(allocator: std.mem.Allocator, principal: *const principal_mod.Principal, action: Action, name: []const u8, graph: []const u8) !bool {
    const req = DecisionRequest{
        .principal = principal,
        .action = action,
        .resource = .{ .procedure = name },
    };
    const decision = try decide(allocator, &req);
    if (decision.kind != .allow) return false;
    return !denyOnGraph(allocator, principal, action, graph);
}

fn policyMatchesAction(policy: @import("policy_catalog.zig").Policy, action: Action) bool {
    const pc = @import("policy_catalog.zig");
    for (policy.actions) |a| {
        const matches = switch (action) {
            .read => a == .read,
            .match_ => a == .read or a == .match_,
            .write => a == .write,
            .create => a == .write or a == .create,
            .update => a == .write or a == .update,
            .delete => a == .write or a == .delete,
            .schema => a == .schema,
            // CANARY: REQ=REQ-GPS-FLE-001; FEATURE="GPS FLE Enforcement"; ASPECT=PolicyMatchAction; STATUS=TESTED; TEST=tests/test_gps_fle_enforcement.zig; OWNER=security; UPDATED=2026-05-20
            // Phase 5 task 5-3: FLE-specific actions are expressible in the policy catalog.
            // A Policy with action = .decrypt_field grants non-admin principals the ability
            // to decrypt FLE-protected fields. Similarly for .unwrap_key.
            .decrypt_field => a == .decrypt_field,
            .unwrap_key => a == .unwrap_key,
            // Remaining actions have no policy_catalog.Action analogue; they rely on
            // builtin-role or special-case paths in decide().
            else => false,
        };
        _ = pc;
        if (matches) return true;
    }
    return false;
}

// CANARY: REQ=REQ-SEC-PER-GRAPH-GRANTS; FEATURE="PerGraphGrants"; ASPECT=AllowPolicyScope; STATUS=TESTED; TEST=tests/test_per_graph_grants.zig; OWNER=security; UPDATED=2026-10-11
// CANARY: REQ=REQ-SONNY-2753-GRAPH-SCOPED-DENY; FEATURE="GPS Policy Evaluation"; ASPECT=OneResourceRule; STATUS=TESTED; TEST=tests/test_sonny2753_graph_scoped_deny.zig; OWNER=security; UPDATED=2026-11-11
/// Does a policy scoped to `policy.scope_graph` cover `resource`? One rule
/// for allow and deny policies. A policy scoped to `*` covers everything. A
/// policy scoped to one graph covers that graph and the nodes and edges in
/// it, and nothing else: not another graph, not `*` (every graph), and not a
/// request on no graph in particular (the database, a tenant, a procedure,
/// metadata).
///
/// Allow policies used to match by `policyMatchesResource`, which let a
/// graph-scoped policy match every non-graph resource: the handlers' write
/// gate asked for write on the database, so an allow policy `FOR WRITE` on
/// one graph allowed writes on every graph (REQ-SEC-PER-GRAPH-GRANTS). Deny
/// policies kept that match until SONNY-2753, so a deny on one graph refused
/// every procedure, a node or edge of any graph, and every decryption. Where
/// a request changes every graph at once, `denyOnAnyGraph` applies a deny on
/// any graph explicitly.
fn policyCovers(policy: @import("policy_catalog.zig").Policy, resource: ResourceRef) bool {
    return scopeCovers(policy.scope_graph, resource);
}

fn scopeCovers(scope_graph: []const u8, resource: ResourceRef) bool {
    if (std.mem.eql(u8, scope_graph, "*")) return true;
    return switch (resource) {
        .graph => |g| std.mem.eql(u8, scope_graph, g),
        .node => |n| std.mem.eql(u8, scope_graph, n.graph),
        .edge => |e| std.mem.eql(u8, scope_graph, e.graph),
        .database, .tenant, .procedure, .metadata => false,
    };
}
