//! SEC-011: one number that changes whenever what a session may read can have
//! changed: a GPS policy or per-graph grant, a row-level policy of either
//! engine, the time window of one opening or passing, the tenant hierarchy, a
//! user attribute a policy may test, an FLE role grant, or an FLE field's
//! configuration and plaintext roles. (A user's own role, password
//! and active flag are checked for each request by `validateSessionAuth`.)
//!
//! A result fetched in pages was authorized once, when its statement ran. The
//! statement's epoch is kept with the result, and a later page is served only
//! while the epoch is the same; otherwise the cursor ends
//! (`error.CursorAuthorizationChanged`). Any change counts, not only one that
//! touches this session: what a policy change means for rows already read
//! cannot be told in general, and such changes are rare.

// CANARY: REQ=REQ-SEC-011-CURSOR-AUTHORIZATION; FEATURE="CursorAuthorization"; ASPECT=AuthorizationEpoch; STATUS=TESTED; TEST=tests/test_audit_read_snapshot.zig; OWNER=security; UPDATED=2026-12-22

const std = @import("std");
const policy_version = @import("policy_version.zig");
const fle_role_grants = @import("fle_role_grants.zig");
const fle_catalog = @import("../schema/fle_catalog.zig");
const rls_types = @import("rls_types");
const rls = @import("rls");
const user_attr_store = @import("user_attr_store");

threadlocal var t_request_epoch: ?u64 = null;
threadlocal var t_request_own: u64 = 0;

/// Each counter only grows, so their sum changes with any of them.
pub fn current() u64 {
    const windows: u64 = if (rls_types.getGlobalExprRLSEngine()) |engine|
        @as(*rls.RLSEngine, @ptrCast(@alignCast(engine))).temporalState()
    else
        0;
    return windows +%
        policy_version.getPolicyVersion() +%
        rls_types.changes.load(.acquire) +%
        rls.policy_changes.load(.acquire) +%
        user_attr_store.changes.load(.acquire) +%
        fle_role_grants.changes.load(.acquire) +%
        fle_catalog.SchemaCatalog.changes.load(.acquire);
}

/// The changes this thread made.
fn own() u64 {
    return policy_version.own_changes +%
        rls_types.own_changes +%
        rls.own_changes +%
        user_attr_store.own_changes +%
        fle_role_grants.own_changes +%
        fle_catalog.SchemaCatalog.own_changes;
}

/// The request on this thread starts: its checks are made at or after this
/// epoch.
pub fn beginRequest() void {
    t_request_own = own();
    t_request_epoch = current();
}

pub fn endRequest() void {
    t_request_epoch = null;
}

/// The epoch to keep with a result the request on this thread produced: that
/// of its start, plus the changes its own statement made (a policy change
/// does not end its own result).
pub fn ofRequest() u64 {
    const start = t_request_epoch orelse return current();
    return start +% (own() -% t_request_own);
}

pub fn check(result_epoch: u64) error{CursorAuthorizationChanged}!void {
    if (current() != result_epoch) return error.CursorAuthorizationChanged;
}
