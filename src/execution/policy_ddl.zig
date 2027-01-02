// CANARY: REQ=REQ-SONNY-2757-DURABLE-POLICY-DDL; FEATURE="GPS Policy Persistence"; ASPECT=DurableDdl; STATUS=TESTED; TEST=tests/test_sonny2757_policy_hygiene.zig; OWNER=security; UPDATED=2026-09-26
//
// SONNY-2757: the GPS policy changes, made durable or not at all. Shared by
// the policy DDL (CREATE / ALTER / DROP POLICY, execution.zig) and the
// geode.auth.policy_create / policy_delete procedures (auth_dispatch.zig).
//
// The server installs write-through hooks that persist each change to
// `__geode_security`. Before this:
// - (P25) ALTER and DROP POLICY changed the in-memory catalog, then only
//   logged a failed write-through. A revocation (a DROP, or the DISABLE of
//   an allow) held until the next restart, when the stored policy came back.
// - (P26) geode.auth.policy_create used the tolerant `addPolicy` (no length
//   limits, an expression that does not compile installed fail-closed) and
//   persisted nothing; policy_delete persisted nothing either, so a deleted
//   policy came back at the next restart.
// Now every change passes the DDL checks, and a failed write-through fails
// the statement with the catalog as it was. In a CLI or test context no
// hooks are installed and the catalog alone changes, as before.

const std = @import("std");
const policy_catalog = @import("../security/policy_catalog.zig");
const request_check = @import("../security/request_check.zig");
const StorageAdapter = @import("../storage/graph_storage_adapter.zig").StorageAdapter;
const logging = @import("logging");
const log = logging.scoped("execution");
const Attr = logging.Attr;

const PolicyCatalog = policy_catalog.PolicyCatalog;

/// CREATE POLICY: the DDL checks (`addPolicyStrict`: lengths, a USING
/// expression that compiles, a unique name), then the write-through. If the
/// write-through fails the policy is taken out again and the error returned.
pub fn create(pol_cat: *PolicyCatalog, spec: policy_catalog.PolicySpec) !void {
    // SONNY-6329: the lookup, the catalog change, the write-through and the
    // undo are one step against every other auth / policy change.
    const ddl_guard = try request_check.beginSecurityChange();
    defer ddl_guard.release();
    try StorageAdapter.refuseBusySecurityGraph();
    try pol_cat.addPolicyStrict(spec);
    const hooks = policy_catalog.getWriteThroughHooks() orelse return;
    hooks.persist(hooks.ctx, spec) catch |err| {
        log.warn("GPS policy persistence to __geode_security failed; the policy was not created", &.{
            Attr.string("name", spec.name),
            Attr.string("error", @errorName(err)),
        });
        // error-policy: B — the primary error is returned; the policy is then
        // enforced until a restart, and stored nowhere.
        pol_cat.removePolicy(spec.name) catch |undo| log.err("a policy that could not be stored could not be taken out either", &.{ Attr.string("name", spec.name), Attr.string("error", @errorName(undo)) });
        return err;
    };
}

pub const DropOutcome = enum { removed, not_found };

/// DROP POLICY. The stored record is deleted first, and the catalog entry
/// only once that succeeded: a failed write-through fails the statement and
/// changes nothing, so a revocation is never in memory only. A policy with no
/// stored record (the write-through reports PolicyNotFound) is dropped from
/// the catalog. `if_exists`: a missing policy is `.not_found`, not an error.
pub fn drop(pol_cat: *PolicyCatalog, name: []const u8, if_exists: bool) !DropOutcome {
    // SONNY-6329: the lookup, the catalog change, the write-through and the
    // undo are one step against every other auth / policy change.
    const ddl_guard = try request_check.beginSecurityChange();
    defer ddl_guard.release();
    try StorageAdapter.refuseBusySecurityGraph();
    // SONNY-2756: a locked lookup; the policy is not held past it.
    if (!pol_cat.contains(name)) {
        if (if_exists) return .not_found;
        return error.PolicyNotFound;
    }
    if (policy_catalog.getWriteThroughHooks()) |hooks| {
        hooks.drop(hooks.ctx, name) catch |err| {
            if (err != error.PolicyNotFound) {
                log.warn("GPS DROP POLICY persistence to __geode_security failed; the policy was not dropped", &.{
                    Attr.string("name", name),
                    Attr.string("error", @errorName(err)),
                });
                return err;
            }
        };
    }
    pol_cat.removePolicy(name) catch |err| {
        if (err == error.PolicyNotFound and if_exists) return .not_found;
        return err;
    };
    return .removed;
}

/// ALTER POLICY. The catalog change comes first (it checks the rename and
/// the name's length); if the write-through then fails, the catalog is put
/// back as it was (the name and the enabled flag) and the error returned.
pub fn alter(pol_cat: *PolicyCatalog, name: []const u8, set_enabled: ?bool, rename_to: ?[]const u8) !void {
    // SONNY-6329: the lookup, the catalog change, the write-through and the
    // undo are one step against every other auth / policy change.
    const ddl_guard = try request_check.beginSecurityChange();
    defer ddl_guard.release();
    try StorageAdapter.refuseBusySecurityGraph();
    // SONNY-2756: the flag is copied under the catalog's lock; a pointer to
    // the policy was kept past it before.
    const old_enabled = pol_cat.enabledOf(name) orelse return error.PolicyNotFound;
    try pol_cat.alterPolicy(name, set_enabled, rename_to);
    const hooks = policy_catalog.getWriteThroughHooks() orelse return;
    hooks.alter(hooks.ctx, name, set_enabled, rename_to) catch |err| {
        log.warn("GPS ALTER POLICY persistence to __geode_security failed; the change was undone", &.{
            Attr.string("name", name),
            Attr.string("error", @errorName(err)),
        });
        const current_name = rename_to orelse name;
        const back_to: ?[]const u8 = if (rename_to != null and !std.mem.eql(u8, current_name, name)) name else null;
        pol_cat.alterPolicy(current_name, old_enabled, back_to) catch |undo_err| {
            log.err("GPS ALTER POLICY could not be undone after its persistence failed; the catalog differs from __geode_security until restart", &.{
                Attr.string("name", current_name),
                Attr.string("error", @errorName(undo_err)),
            });
        };
        return err;
    };
}
