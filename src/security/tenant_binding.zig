// CANARY: REQ=REQ-SONNY-7102-TENANT-BINDING; FEATURE="TenantBinding"; ASPECT=ServerVerifiedHelloTenant; STATUS=TESTED; TEST=tests/test_sonny7102_tenant_binding.zig; OWNER=security; UPDATED=2026-12-04
//
// SONNY-7102 / GAP-0818: the tenant a session is bound to is decided by the
// server from the authenticated principal, never copied from the client.
//
// Before this, QUIC HELLO and the gRPC Handshake stored whatever `tenant_id`
// the client sent as the session's tenant scope, so any authenticated user
// could name any tenant and read and write as it.
//
// Geode's auth model has no user -> tenant column; the association is the
// tenant-binding grant, held durably in the tenant registry
// (`tenant_registry.grantBinding`, `CALL geode.tenant.grant(user, scope)`,
// admin_tenant only, audited). Under strict tenancy (the only mode in which
// a tenant scope isolates anything: a permissive session with no tenant
// already reads every tenant) a HELLO's tenant is decided here:
//
//   * a claim (a concrete tenant id) is bound only if the principal holds a
//     grant naming it, or the `ANY_TENANT` grant (a trusted service
//     principal serving many tenants, e.g. Lanning's one service user per
//     deployment, which opens one connection per tenant); otherwise the
//     HELLO is refused;
//   * no claim (absent, empty or "default"): a principal holding exactly one
//     grant, for one tenant, is bound to that tenant (its home tenant is
//     derived, not asked for); any other principal is unscoped, which strict
//     tenancy refuses for every tenant-scoped statement;
//   * an Admin (superusers resolve to Admin) with no grant naming the tenant
//     may select a tenant only explicitly (a claim, never derived), only one
//     the tenant registry holds and is not dropping (its allowed scope: an
//     administered tenant), and every such selection is audited;
//   * with no authenticated principal (authentication off) a claim cannot be
//     verified and is refused;
//   * a federation peer (cluster token) is a trusted node identity that
//     forwards the originating session's tenant; its claim is kept.
//
// `decide` is the pure decision (every input a parameter, unit-testable);
// `bindSessionTenant` gathers the live inputs (strict tenancy, the
// principal's grants, the registry) and audits the outcome. Both transports
// call `bindSessionTenant`.

const std = @import("std");
const tenant_registry = @import("tenant_registry.zig");
const audit = @import("audit.zig");
const tenancy = @import("../execution/tenancy.zig");

const logging = @import("logging");
const log = logging.scoped("tenant_binding");
const Attr = logging.Attr;

pub const ANY_TENANT = tenant_registry.ANY_TENANT;

pub const BindingError = error{
    /// The principal holds no grant for the tenant it claimed (and is not an
    /// Admin selecting a registered tenant).
    TenantBindingRefused,
    /// A tenant was claimed with no authenticated principal to verify it
    /// against.
    TenantBindingUnverified,
};

pub const Reason = enum {
    /// Strict tenancy is off: the claim is kept as sent (no isolation is
    /// promised in that mode).
    not_enforced,
    /// A federation peer forwarding a session's tenant.
    trusted_peer,
    /// No tenant bound.
    unscoped,
    /// No claim; the principal's single grant was bound.
    home_tenant,
    /// The claim is named by one of the principal's grants.
    granted,
    /// The claim is covered by the principal's `ANY_TENANT` grant.
    granted_any,
    /// An Admin explicitly selected a registered tenant.
    admin_registered,
};

pub const Input = struct {
    /// Strict tenancy is effective.
    enforce: bool,
    /// The session authenticated with the cluster token.
    trusted_peer: bool = false,
    /// The authenticated user, or null with authentication off.
    principal: ?[]const u8,
    /// The principal's role is Admin.
    is_admin: bool = false,
    /// The tenant the client sent in HELLO.
    claimed: ?[]const u8,
    /// The principal's tenant-binding grants.
    grants: []const []const u8 = &.{},
    /// The claimed tenant is in the tenant registry and not being dropped.
    claimed_registered: bool = false,
};

pub const Decision = struct {
    /// The tenant to bind (borrowed from `Input.claimed` or `Input.grants`),
    /// or null for an unscoped session.
    tenant: ?[]const u8,
    reason: Reason,
};

/// A concrete tenant scope: not empty and not the "default" sentinel (the
/// same rule as `tenancy.isConcreteScope`).
fn concrete(tid: ?[]const u8) ?[]const u8 {
    const t = tid orelse return null;
    if (t.len == 0) return null;
    if (std.mem.eql(u8, t, tenant_registry.DEFAULT_TENANT_ID)) return null;
    return t;
}

fn holds(grants: []const []const u8, scope: []const u8) bool {
    for (grants) |g| if (std.mem.eql(u8, g, scope)) return true;
    return false;
}

/// The SONNY-7102 tenant-binding decision. See the file header.
pub fn decide(in: Input) BindingError!Decision {
    if (!in.enforce) return .{ .tenant = in.claimed, .reason = .not_enforced };
    if (in.trusted_peer) return .{ .tenant = in.claimed, .reason = .trusted_peer };

    const claim = concrete(in.claimed);
    if (in.principal == null) {
        if (claim != null) return error.TenantBindingUnverified;
        return .{ .tenant = null, .reason = .unscoped };
    }

    const c = claim orelse {
        if (in.grants.len == 1 and !std.mem.eql(u8, in.grants[0], ANY_TENANT)) {
            return .{ .tenant = in.grants[0], .reason = .home_tenant };
        }
        return .{ .tenant = null, .reason = .unscoped };
    };
    if (holds(in.grants, c)) return .{ .tenant = c, .reason = .granted };
    if (holds(in.grants, ANY_TENANT)) return .{ .tenant = c, .reason = .granted_any };
    if (in.is_admin and in.claimed_registered) return .{ .tenant = c, .reason = .admin_registered };
    return error.TenantBindingRefused;
}

/// The HELLO error message for a refused binding (both transports).
pub fn refusalMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.TenantBindingUnverified => "Tenant binding refused: a tenant cannot be verified without authentication (SONNY-7102)",
        else => "Tenant binding refused: this user holds no tenant-binding grant for the tenant it named (SONNY-7102; an administrator grants one with CALL geode.tenant.grant)",
    };
}

pub const BindArgs = struct {
    /// The authenticated user (null with authentication off).
    principal: ?[]const u8,
    is_admin: bool = false,
    trusted_peer: bool = false,
    claimed: ?[]const u8,
    /// Binds nothing: a session or request bound before is asked about again.
    /// Only a refusal is audited.
    asks_again: bool = false,
};

/// Decide the tenant a new session is bound to (see `decide`) with the live
/// inputs: whether strict tenancy is effective, the principal's grants from
/// the global tenant registry, and whether the claimed tenant is registered.
/// Returns an owned copy of the tenant to bind (free with `allocator`), or
/// null. A refusal, and every bind strict tenancy verified that is not the
/// principal's own grant, is audited.
pub fn bindSessionTenant(allocator: std.mem.Allocator, args: BindArgs) (BindingError || error{OutOfMemory})!?[]u8 {
    const enforce = tenancy.isStrictTenancy();
    const reg = tenant_registry.getGlobalRegistry();

    var grants: []const []const u8 = &.{};
    var grants_owned = false;
    if (enforce and !args.trusted_peer) {
        if (reg) |r| if (args.principal) |p| {
            grants = try r.bindingsFor(allocator, p);
            grants_owned = true;
        };
    }
    defer if (grants_owned) tenant_registry.TenantRegistry.freeScopes(allocator, grants);

    var registered = false;
    if (enforce and args.is_admin) {
        if (reg) |r| if (concrete(args.claimed)) |c| {
            registered = r.contains(c) and !r.isDropping(c);
        };
    }

    const decision = decide(.{
        .enforce = enforce,
        .trusted_peer = args.trusted_peer,
        .principal = args.principal,
        .is_admin = args.is_admin,
        .claimed = args.claimed,
        .grants = grants,
        .claimed_registered = registered,
    }) catch |err| {
        auditRefusal(allocator, args, err);
        return err;
    };

    if (!args.asks_again) switch (decision.reason) {
        .granted_any, .admin_registered, .home_tenant => auditBind(allocator, args.principal orelse "", decision),
        .not_enforced, .trusted_peer, .unscoped, .granted => {},
    };
    const t = decision.tenant orelse return null;
    return try allocator.dupe(u8, t);
}

// CANARY: REQ=REQ-AUDIT-AZ-03-LIVE-TENANT; FEATURE="TenantBinding"; ASPECT=LiveSessionRecheck; STATUS=TESTED; TEST=tests/test_audit_access.zig; OWNER=security; UPDATED=2026-12-22
/// AZ-03: may a live session of `principal` keep the tenant it is bound to?
/// A binding was decided at HELLO only, so a revoked grant, or strict
/// tenancy turning on, left the session where it was. The transports ask
/// when the auth invalidation epoch has moved (a revoke and a tenant create
/// move it), not for every statement. An unscoped session keeps its (lack
/// of) scope, which strict tenancy refuses per statement; an Admin may
/// select any tenant, and `tenancy.refuseDroppingTenant` answers for one
/// that is not registered. A refusal is audited.
pub fn sessionMayKeepTenant(allocator: std.mem.Allocator, principal: []const u8, is_admin: bool, tenant: ?[]const u8) error{OutOfMemory}!bool {
    const bound = concrete(tenant) orelse return true;
    if (is_admin or !tenancy.isStrictTenancy()) return true;
    const reg = tenant_registry.getGlobalRegistry();
    const grants: []const []const u8 = if (reg) |r| try r.bindingsFor(allocator, principal) else &.{};
    defer if (reg != null) tenant_registry.TenantRegistry.freeScopes(allocator, grants);
    if (holds(grants, bound) or holds(grants, ANY_TENANT)) return true;
    auditRefusal(allocator, .{ .principal = principal, .claimed = bound }, error.TenantBindingRefused);
    return false;
}

fn auditRefusal(allocator: std.mem.Allocator, args: BindArgs, err: BindingError) void {
    const user = args.principal orelse "";
    const why = switch (err) {
        error.TenantBindingRefused => "the principal holds no tenant-binding grant for the tenant it named",
        error.TenantBindingUnverified => "a tenant was named with no authenticated principal to verify it",
    };
    log.warn("tenant binding refused", &.{
        Attr.string("user", user[0..@min(user.len, 256)]),
        Attr.string("error", @errorName(err)),
    });
    audit.logSecurityGraphEvent(allocator, .{
        .event_type = .access_denied,
        .action = "TENANT_BIND",
        .username = user[0..@min(user.len, 256)],
        .details = why,
        .fields = &.{ .{ "tenant", args.claimed orelse "" }, .{ "error", @errorName(err) } },
        .result_failure = true,
    });
}

fn auditBind(allocator: std.mem.Allocator, user: []const u8, decision: Decision) void {
    audit.logSecurityGraphEvent(allocator, .{
        .event_type = .access_granted,
        .action = "TENANT_BIND",
        .username = user[0..@min(user.len, 256)],
        .details = "tenant bound",
        .fields = &.{ .{ "tenant", decision.tenant orelse "" }, .{ "reason", @tagName(decision.reason) } },
    });
}
