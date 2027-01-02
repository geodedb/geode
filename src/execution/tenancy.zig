// CANARY: REQ=REQ-MULTI-TENANT-STRICT-001; FEATURE="StrictTenancyMode"; ASPECT=ProcessFlag; STATUS=TESTED; TEST=tests/test_gap0840_strict_tenancy.zig; OWNER=security; UPDATED=2026-06-08
//
// GAP-0840: opt-in strict-tenancy mode.
//
// Background: `tenant_id == "default"` or an unset session tenant historically
// resolved to a *null* tenant filter, which the storage/match layers interpret
// as "match ALL tenants". A session that authenticates without a tenant scope
// (or with the literal "default") therefore silently sees every tenant's data —
// a latent cross-tenant data leak (the failure is silent: no error, just broader
// results, which is the worst kind for an isolation control).
//
// This module centralises the tenant-filter decision used by BOTH tenant-filter
// entry points (`crud_operations.tenantFilterFromContext` and
// `match_operations.getSessionTenantFilter`) so the footgun is closed in one
// place:
//
//   * Strict mode OFF (default, unchanged behaviour): an unscoped / "default"
//     tenant resolves to `null` (all-tenants) exactly as before, but a
//     rate-limited WARN is emitted the first time so operators notice that
//     tenant isolation is disabled for that request.
//
//   * Strict mode ON (opt-in via `--strict-tenancy` / `GEODE_STRICT_TENANCY=1`):
//     an unscoped / "default" tenant-scoped operation is REJECTED with
//     `error.TenantScopeRequired` rather than silently widened to all tenants.
//
// The flag mirrors the `--insecure-allow-all` wiring in `src/security/gps.zig`:
// a process-wide `std.atomic.Value(bool)` written once at startup by CLI/env
// parsing and read on every tenant-filter resolution.

const std = @import("std");
const graph_store = @import("../graph_store.zig");
const tenant_registry = @import("../security/tenant_registry.zig");

const logging = @import("logging");
const log = logging.scoped("tenancy");

// GAP-0848 follow-up: keep the multi-tenant signal and the strict-tenancy
// resolver in lock-step. `tenant_registry.hasNonDefaultTenant()` decides "is
// this multi-tenant?" by excluding `tenant_registry.DEFAULT_TENANT_ID`, while
// `isConcreteScope` (below) decides "does this request have a concrete scope?"
// by comparing against `graph_store.DEFAULT_TENANT_ID`. Those two ideas of "the
// default tenant" MUST be the same string or the auto-strict default could trip
// on a scope the resolver still treats as concrete (or vice versa). The
// tenant_registry leaf module intentionally does not import the heavy graph_store
// module, so this is the single place that has both in scope — assert equality
// at comptime here so any future drift is a build error, not a silent leak.
comptime {
    if (!std.mem.eql(u8, tenant_registry.DEFAULT_TENANT_ID, graph_store.DEFAULT_TENANT_ID)) {
        @compileError("tenant_registry.DEFAULT_TENANT_ID must equal graph_store.DEFAULT_TENANT_ID (GAP-0848 multi-tenant signal / strict-tenancy resolver must share the default-tenant sentinel)");
    }
}

/// Returned when strict-tenancy mode is enabled and a tenant-scoped operation
/// is attempted without a concrete (non-"default", non-empty) tenant scope.
/// Surfaced to the client as a query error (via `@errorName`).
pub const TenancyError = error{TenantScopeRequired};

// Process-wide strict-tenancy flag. Written once at startup by CLI/env parsing
// (see `src/server/cli_args.zig` + `src/server/main.zig`); read on every
// tenant-filter resolution. Same `std.atomic.Value(bool)` pattern as
// `gps.g_insecure_allow_all`.
var g_strict_tenancy: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

pub fn setStrictTenancy(value: bool) void {
    g_strict_tenancy.store(value, .release);
}

pub fn isStrictTenancy() bool {
    return g_strict_tenancy.load(.acquire);
}

// CANARY: REQ=REQ-GAP-0848-TENANCY-DEFAULT-001; FEATURE="StrictTenancyAutoDefault"; ASPECT=ConfigResolution; STATUS=TESTED; TEST=tests/test_gap0848_tenancy_default.zig; OWNER=security; UPDATED=2026-06-09
//
// GAP-0848: make strict tenancy the DEFAULT in a multi-tenant deployment.
//
// GAP-0840 made strict tenancy purely opt-in, which left the dangerous default:
// a multi-tenant deployment that forgot `--strict-tenancy` still treated an
// unset/empty/"default" tenant as "all tenants" — a silent cross-tenant leak.
//
// This resolver flips that. When the deployment is detected as multi-tenant
// (see `tenant_registry.hasNonDefaultTenant`) and strict tenancy was NOT
// explicitly configured, the effective mode resolves to STRICT. Operators who
// genuinely want the legacy permissive behaviour in a multi-tenant deployment
// must opt back in loudly via `GEODE_PERMISSIVE_TENANCY=1`. Explicitly-set
// strict always stays strict, and single-tenant deployments are completely
// unaffected (effective == explicit).
//
// Decision table (explicit_strict, multi_tenant, permissive_override) -> effective:
//   (true,  *,     *    ) -> strict      (operator asked for strict)
//   (false, false, *    ) -> permissive  (single-tenant: unchanged legacy)
//   (false, true,  false) -> strict      (AUTO-STRICT: the GAP-0848 fix)
//   (false, true,  true ) -> permissive  (explicit break-glass opt-out)
//
// Pure function: every input is a parameter so it is unit-testable in a Debug
// binary with no global/registry/env state. The startup call site in
// `src/server/main.zig` supplies the live values and then calls
// `setStrictTenancy(effective)`.

/// The reason an effective strict-tenancy decision was reached, for honest
/// startup logging.
pub const StrictResolution = enum {
    /// Strict because the operator explicitly configured it.
    explicit_strict,
    /// Permissive in a single-tenant deployment (legacy default, unchanged).
    single_tenant_permissive,
    /// Strict auto-enabled because a multi-tenant deployment was detected and
    /// strict was not explicitly configured (the GAP-0848 fix).
    auto_strict_multi_tenant,
    /// Permissive in a multi-tenant deployment because the operator explicitly
    /// opted out via GEODE_PERMISSIVE_TENANCY (loud warning at the call site).
    explicit_permissive_override,
    /// SONNY-7102: strict because the server runs in production mode
    /// (`GEODE_ENV=production`) and strict was not explicitly configured.
    auto_strict_production,
};

/// Resolve the effective strict-tenancy mode at startup.
///
///   * `explicit_strict`     — `--strict-tenancy` / `GEODE_STRICT_TENANCY=1` was set.
///   * `multi_tenant`        — `tenant_registry.hasNonDefaultTenant()`.
///   * `permissive_override` — `GEODE_PERMISSIVE_TENANCY` is truthy.
///
/// Returns the effective strict boolean plus the reason for logging.
pub fn resolveEffectiveStrictTenancy(
    explicit_strict: bool,
    multi_tenant: bool,
    permissive_override: bool,
) struct { strict: bool, reason: StrictResolution } {
    if (explicit_strict) {
        return .{ .strict = true, .reason = .explicit_strict };
    }
    if (!multi_tenant) {
        return .{ .strict = false, .reason = .single_tenant_permissive };
    }
    // Multi-tenant, strict not explicitly configured.
    if (permissive_override) {
        return .{ .strict = false, .reason = .explicit_permissive_override };
    }
    return .{ .strict = true, .reason = .auto_strict_multi_tenant };
}

// CANARY: REQ=REQ-SONNY-7102-STRICT-PRODUCTION-DEFAULT; FEATURE="StrictTenancyAutoDefault"; ASPECT=ProductionDefault; STATUS=TESTED; TEST=tests/test_sonny7102_strict_default.zig; OWNER=security; UPDATED=2026-12-04
//
// SONNY-7102: strict tenancy is the default in production mode, and a tenant
// created at runtime turns it on.
//
// GAP-0848 consulted only "is a non-default tenant registered at startup",
// so a production deployment with no tenants registered yet (Lanning's: its
// tenants are named by the client, never registered) started permissive,
// and `CALL geode.tenant.create` on a running permissive server left it
// permissive until a restart.
//
// Production mode here is `GEODE_ENV=production` (case-insensitive), the
// operator's declaration of a production deployment (the GAP-0850 / SEC-CLI-01
// posture variable). A release build alone does not turn strict tenancy on:
// release binaries are also Geode's single-tenant distribution and run the
// CI test aggregate (`-Doptimize=ReleaseSafe`), where an unscoped session is
// the normal case. A production deployment that is genuinely single-tenant
// opts out loudly with GEODE_PERMISSIVE_TENANCY=1, as a multi-tenant one does.
//
// Decision table (explicit_strict, production, multi_tenant, permissive):
//   (true,  *,     *,     *    ) -> strict      (explicit_strict)
//   (false, true,  *,     false) -> strict      (auto_strict_production)
//   (false, *,     true,  false) -> strict      (auto_strict_multi_tenant)
//   (false, true,  *,     true ) -> permissive  (explicit_permissive_override)
//   (false, false, true,  true ) -> permissive  (explicit_permissive_override)
//   (false, false, false, *    ) -> permissive  (single_tenant_permissive)

/// Does `GEODE_ENV`'s value (null when unset) declare production mode?
pub fn isProductionEnv(geode_env: ?[]const u8) bool {
    const v = geode_env orelse return false;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, v, " \t\r\n"), "production");
}

/// `resolveEffectiveStrictTenancy` with production mode consulted
/// (SONNY-7102; see the decision table above).
pub fn resolveEffectiveStrictTenancyForPosture(
    explicit_strict: bool,
    production: bool,
    multi_tenant: bool,
    permissive_override: bool,
) struct { strict: bool, reason: StrictResolution } {
    if (explicit_strict) return .{ .strict = true, .reason = .explicit_strict };
    if (production) {
        if (permissive_override) return .{ .strict = false, .reason = .explicit_permissive_override };
        return .{ .strict = true, .reason = .auto_strict_production };
    }
    const r = resolveEffectiveStrictTenancy(explicit_strict, multi_tenant, permissive_override);
    return .{ .strict = r.strict, .reason = r.reason };
}

// SONNY-7102: armed at startup (unless GEODE_PERMISSIVE_TENANCY opted out) so
// that a tenant created at runtime turns strict tenancy on, as one registered
// at startup does (GAP-0848). Off by default: in-process callers (tests,
// embedded use) that never resolved the startup mode are unaffected.
var g_auto_strict_on_tenant_create: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

pub fn setAutoStrictOnTenantCreate(armed: bool) void {
    g_auto_strict_on_tenant_create.store(armed, .release);
}

pub fn autoStrictOnTenantCreate() bool {
    return g_auto_strict_on_tenant_create.load(.acquire);
}

/// SONNY-7102: a tenant was created at runtime (`geode.tenant.create`). When
/// armed and strict tenancy is off, the deployment has just become
/// multi-tenant: strict tenancy is turned on now, not at the next restart.
/// Returns true when this call turned it on.
pub fn noteTenantCreated(tenant_id: []const u8) bool {
    if (!autoStrictOnTenantCreate()) return false;
    if (std.mem.eql(u8, tenant_id, tenant_registry.DEFAULT_TENANT_ID)) return false;
    if (g_strict_tenancy.swap(true, .acq_rel)) return false;
    log.warn(
        "SECURITY: a tenant was created at runtime, so this deployment is multi-tenant — strict tenancy ENABLED now (SONNY-7102). Tenant-scoped operations with no concrete tenant scope will be REJECTED. To keep the legacy permissive behaviour, restart with GEODE_PERMISSIVE_TENANCY=1.",
        &.{logging.Attr.string("tenant", tenant_id)},
    );
    return true;
}

// Rate-limiter for the non-strict "tenant isolation disabled" warning so we log
// it once-ish instead of per request/row. We only need a coarse "have we warned
// recently" gate; an atomic bool flipped on first warn is sufficient and never
// spams. One warning per process lifetime is the right signal-to-noise for a
// configuration footgun.
var g_warned_unscoped: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Reset the rate-limiter (test-only).
pub fn resetWarnState() void {
    g_warned_unscoped.store(false, .release);
}

/// Returns true if `tid` represents a concrete tenant scope (i.e. NOT the empty
/// string and NOT the wildcard "default" sentinel).
pub fn isConcreteScope(tid: []const u8) bool {
    if (tid.len == 0) return false;
    return !std.mem.eql(u8, tid, graph_store.DEFAULT_TENANT_ID);
}

/// Resolve the tenant filter for a tenant-scoped operation.
///
/// `maybe_tid` is the session's resolved `tenant_id` (`context.tenant_id`).
///
///   * A concrete scope returns that tenant id (`?[]const u8` = the id).
///   * An unscoped / empty / "default" scope:
///       - strict mode ON  -> `error.TenantScopeRequired`
///       - strict mode OFF -> `null` (all-tenants, unchanged) + a one-time WARN.
///
/// Both `crud_operations.tenantFilterFromContext` and
/// `match_operations.getSessionTenantFilter` delegate here so the
/// null=all-tenants footgun is closed in exactly one place.
// CANARY: REQ=REQ-SONNY-6607-TENANT-LIFECYCLE; FEATURE="TenantLifecycle"; ASPECT=DroppingTenantRefused; STATUS=TESTED; TEST=tests/test_sonny6607_tenant_lifecycle.zig; OWNER=security; UPDATED=2026-11-15
/// SONNY-6607 (4): refuse a statement whose session tenant is registered and
/// marked as being dropped (a DROP that failed part-way leaves it so until
/// it is retried). Its sessions went on reading and writing it. Checked at
/// every statement's entry (`executeStatementWithContext`,
/// `executeProgramWithContext`) and by the QUIC handler before its fast
/// paths (SONNY-6612 (2)).
///
/// SONNY-6612 (2): once tenants are administered (a tenant other than the
/// default was ever created, `TenantRegistry.isAdministered`), a session
/// scoped to a tenant the registry does not know is refused too
/// (`TenantNotRegistered`, fail closed): it read and wrote under any tenant
/// id a client asserted, or under one that was dropped, the last one too.
/// With no registry, or one that never held a tenant (single tenant, or
/// client-asserted tenancy not administered through the registry), nothing
/// is refused.
pub fn refuseDroppingTenant(maybe_tid: ?[]const u8) error{ TenantDropping, TenantNotRegistered }!void {
    const tid = maybe_tid orelse return;
    if (!isConcreteScope(tid)) return;
    const reg = tenant_registry.getGlobalRegistry() orelse return;
    if (reg.isDropping(tid)) {
        log.warn("tenant is being dropped; its statement is refused", &.{logging.Attr.string("tenant", tid)});
        return error.TenantDropping;
    }
    if (!reg.contains(tid) and reg.isAdministered()) {
        log.warn("tenant is not registered; its statement is refused", &.{logging.Attr.string("tenant", tid)});
        return error.TenantNotRegistered;
    }
}

pub fn resolveTenantFilter(maybe_tid: ?[]const u8) TenancyError!?[]const u8 {
    if (maybe_tid) |tid| {
        if (isConcreteScope(tid)) return tid;
    }

    // Unscoped / empty / "default".
    if (isStrictTenancy()) {
        log.warn(
            "GAP-0840: strict tenancy enabled — rejecting tenant-scoped operation with no concrete tenant scope (unset/empty/\"default\")",
            &.{},
        );
        return error.TenantScopeRequired;
    }

    // Non-strict (default): preserve the legacy all-tenants behaviour but emit a
    // rate-limited warning that tenant isolation is disabled for this request.
    if (!g_warned_unscoped.swap(true, .acq_rel)) {
        log.warn(
            "tenant isolation DISABLED for a tenant-scoped request: session tenant is unset/empty/\"default\", so it can read ALL tenants' data. " ++
                "Set a concrete tenant scope, or enable --strict-tenancy / GEODE_STRICT_TENANCY=1 to reject unscoped access. " ++
                "(This warning is rate-limited to once per process.)",
            &.{},
        );
    }
    return null;
}

const testing = std.testing;

test "resolveTenantFilter: concrete scope returns the tenant id (both modes)" {
    setStrictTenancy(false);
    defer setStrictTenancy(false);
    resetWarnState();

    const r1 = try resolveTenantFilter("tenant_alpha");
    try testing.expect(r1 != null);
    try testing.expectEqualStrings("tenant_alpha", r1.?);

    setStrictTenancy(true);
    const r2 = try resolveTenantFilter("tenant_alpha");
    try testing.expect(r2 != null);
    try testing.expectEqualStrings("tenant_alpha", r2.?);
}

test "resolveTenantFilter: non-strict mode returns null for unscoped/default" {
    setStrictTenancy(false);
    defer setStrictTenancy(false);
    resetWarnState();

    try testing.expect((try resolveTenantFilter(null)) == null);
    try testing.expect((try resolveTenantFilter("")) == null);
    try testing.expect((try resolveTenantFilter(graph_store.DEFAULT_TENANT_ID)) == null);
}

test "resolveTenantFilter: strict mode rejects unscoped/empty/default" {
    setStrictTenancy(true);
    defer setStrictTenancy(false);
    resetWarnState();

    try testing.expectError(error.TenantScopeRequired, resolveTenantFilter(null));
    try testing.expectError(error.TenantScopeRequired, resolveTenantFilter(""));
    try testing.expectError(error.TenantScopeRequired, resolveTenantFilter(graph_store.DEFAULT_TENANT_ID));
}
