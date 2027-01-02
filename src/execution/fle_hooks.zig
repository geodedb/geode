const std = @import("std");
const fle_values = @import("../fle_values.zig");
const graph_store = @import("../graph_store.zig");
const logging = @import("logging");
const fle_log = logging.scoped("fle");
const Attr = logging.Attr;

// Field-Level Encryption Execution Hooks
// CANARY: REQ=REQ-FLE-EXECUTION-001; FEATURE="FieldLevelEncryption"; ASPECT=EXECUTION; STATUS=TESTED; TEST=tests/test_sonny6321_tde_fle_cases.zig; OWNER=security; UPDATED=2026-11-12
// CANARY: REQ=REQ-FLE-FAILSECURE-001; FEATURE="FLEFailSecure"; ASPECT=SECURITY; STATUS=TESTED; TEST=src/security/test_fle_enforcement.zig; OWNER=security; UPDATED=2026-01-28

// GAP-0852 follow-up: the context-preferring role/tenant helpers used to live
// here as `currentUserRolePreferringContext` / `currentTenantIdPreferringContext`
// (each with its own lazy `@import("../execution.zig")`). They were duplicated
// across four modules and are now consolidated as
// `fle_integration.rolePreferringActiveContext` / `.tenantPreferringActiveContext`.

/// GAP-0854 follow-up: the internal HMAC-chained security graph
/// (`__geode_security`) must NEVER receive an FLE envelope. Its nodes/edges
/// carry common labels (`User`, `Role`, `HAS_ROLE`) that collide with
/// application schema, so a user-configured FLE field such as `('User','email')`
/// would otherwise be encrypted by this execution-layer hook BEFORE the value
/// reaches graph_store — and because the stored bytes are already an FLE
/// envelope, graph_store's own `isSecurityGraphName` guard (which only keeps
/// a value from being encrypted there) can no longer undo it. The auth
/// HMAC chain is computed over plaintext, so the rewritten property would brick
/// the next restart. Mirror the graph_store guard at this layer using the
/// single source-of-truth constant.
fn isSecurityGraph(graph_name: ?[]const u8) bool {
    const name = graph_name orelse return false;
    return std.mem.eql(u8, name, graph_store.SECURITY_GRAPH_NAME);
}

/// Error type for FLE hooks - fail-secure behavior
pub const FLEHookError = error{
    /// Encryption failed and cannot proceed safely
    EncryptionFailed,
    /// Field was marked for encryption but encryption could not be performed
    EncryptionRequired,
    /// The value does not fit an envelope (`fle_values.max_value_bytes`)
    FleValueTooLarge,
    /// Memory allocation failed
    OutOfMemory,
};

/// The value to store for a property the executor writes: `value` sealed when
/// a label of the record (or the edge's type) configures the field, whatever
/// its type (`fle_values.seal`). The caller frees `Sealed.owned`.
/// SECURITY: fail-secure: a field that must be encrypted and cannot be is an
/// error, never the plaintext.
/// CANARY: REQ=REQ-FLE-FAILSECURE-002; FEATURE="FLEFailSecure"; ASPECT=EncryptionRequired; STATUS=TESTED; TEST=tests/test_audit_fle_types_labels.zig; OWNER=security; UPDATED=2026-12-22
pub fn sealProperty(
    allocator: std.mem.Allocator,
    graph_name: ?[]const u8,
    owner: fle_values.Owner,
    field_name: []const u8,
    value: graph_store.PropertyValue,
) FLEHookError!fle_values.Sealed {
    // GAP-0854 follow-up: the auth HMAC chain is computed over the security
    // graph's plaintext (TDE protects it at rest).
    if (isSecurityGraph(graph_name)) return .{ .value = value };
    return fle_values.seal(allocator, owner, field_name, value) catch |err| {
        fle_log.err("SECURITY: encryption required but failed; refusing to write plaintext", &.{
            Attr.string("type", fle_values.governingLabel(owner.labels, field_name) orelse "Unknown"),
            Attr.string("field", field_name),
            Attr.string("error", @errorName(err)),
        });
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.FleValueTooLarge => error.FleValueTooLarge,
            else => error.EncryptionRequired,
        };
    };
}
