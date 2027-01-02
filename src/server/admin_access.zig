// CANARY: REQ=REQ-AUDIT-C-1-CHECK-AFTER-WAIT; FEATURE="StatementAuthorization"; ASPECT=AdminAccess; STATUS=TESTED; TEST=tests/test_audit_access_backup.zig; OWNER=security; UPDATED=2026-12-23
//! The administrator behind a backup, restore or upload, for as long as it
//! runs (`request_check`).
//!
//! These read or write the whole database, for minutes, and asked once at
//! their start: an administrator dropped meanwhile still received the backup.
//!
//! It holds its own copy of the identity: a restore job outlives the request,
//! and gRPC lets the session go once the request is let in.
const std = @import("std");
const request_check = @import("../security/request_check.zig");
const user_mgmt = @import("../security/user_management.zig");
const ServerState = @import("server_state.zig").ServerState;

pub const AdminAccess = struct {
    const gpa = std.heap.smp_allocator;

    check: request_check.Check = .{ .judge = judge },
    /// Owned; empty when authentication is off.
    username: []const u8 = "",
    account_id: u64 = 0,
    auth_version: u64 = 0,
    epoch: u64 = 0,

    /// Of a session whose Admin role was just checked.
    pub fn init(state: *const ServerState) error{OutOfMemory}!AdminAccess {
        return .{
            .username = try gpa.dupe(u8, state.authenticated_user orelse ""),
            .account_id = state.authenticated_account_id,
            .auth_version = state.authenticated_auth_version,
            .epoch = state.authenticated_auth_validation_epoch,
        };
    }

    pub fn deinit(self: *AdminAccess) void {
        gpa.free(self.username);
        self.username = "";
    }

    /// The one installed on this thread, copied for another thread.
    pub fn ofThisThread() error{OutOfMemory}!?AdminAccess {
        const check = request_check.current() orelse return null;
        if (check.judge != &judge) return null;
        const self: *const AdminAccess = @fieldParentPtr("check", check);
        return .{ .username = try gpa.dupe(u8, self.username), .account_id = self.account_id, .auth_version = self.auth_version, .epoch = self.epoch };
    }

    /// The account, not only its name, and its version: a changed role is a
    /// new version, so the account is still an Admin.
    fn judge(check: *request_check.Check, how: request_check.How) anyerror!void {
        const self: *AdminAccess = @fieldParentPtr("check", check);
        if (!user_mgmt.isAuthEnabled()) return;
        if (self.username.len == 0) return error.Unauthenticated;
        if (how == .afresh) self.epoch = user_mgmt.authInvalidationEpoch() -% 1;
        if (!try user_mgmt.isSessionAuthCurrentCached(self.username, self.account_id, self.auth_version, &self.epoch)) return error.SessionInvalidated;
    }
};
