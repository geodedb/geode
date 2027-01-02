// CANARY: REQ=REQ-AUDIT-C-1-CHECK-AFTER-WAIT; FEATURE="StatementAuthorization"; ASPECT=AskAgain; STATUS=TESTED; TEST=tests/test_audit_access_waiting.zig; OWNER=security; UPDATED=2026-12-23
//! C-1: what a request was allowed is asked again after every wait.
//!
//! The transports check a request's account, tenant, change and read
//! permission, then wait for a graph's lock, for minutes under load. A
//! statement of a user dropped or refused meanwhile ran all the same: an
//! administrator's queued CREATE USER ran twelve seconds after the
//! administrator was dropped.
//!
//! The transport installs the request's `Check` for its thread; whoever
//! waited calls `again`. The group-commit workers, which apply a write on
//! another thread, get it with the operation. With none installed (in-process
//! callers) nothing is asked. The check itself is
//! `ServerState.RequestAccess`.

const std = @import("std");
const builtin = @import("builtin");
const auth_ddl_lock = @import("auth_ddl_lock.zig");
const write_fence = @import("write_fence.zig");

pub const How = enum {
    /// Costs a compare of the change counters while nothing changed.
    if_changed,
    /// Reads the account and asks every permission again whatever they say.
    afresh,
    /// The account only, as `if_changed`: for work that takes the session's
    /// own tenant away.
    account,
};

/// Why a request may not go on (`asked`).
pub const Refusal = error{ Unauthenticated, SessionInvalidated, Unauthorized, TransactionNotPermitted, TenantDropping, TenantNotRegistered, AccessNotChecked };

pub const Check = struct {
    judge: *const fn (*Check, How) anyerror!void,
    /// Several group-commit workers may ask for one request at once.
    mutex: std.Io.Mutex = .init,
    /// A refused request stays refused.
    refused: ?anyerror = null,
    /// The request made a change no undo takes back (`noteLasting`).
    lasting: bool = false,

    pub fn ask(self: *Check, how: How) anyerror!void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.refused) |err| return err;
        self.judge(self, how) catch |err| {
            self.refused = err;
            return err;
        };
    }
};

threadlocal var installed: ?*Check = null;
/// The open statement made a change its undo must not take back.
threadlocal var kept: bool = false;

/// Returns the one installed before, for `restore`.
pub fn install(check: *Check) ?*Check {
    const prev = installed;
    installed = check;
    return prev;
}

pub fn restore(prev: ?*Check) void {
    installed = prev;
}

pub fn current() ?*Check {
    return installed;
}

/// May this thread's request still do what it was let in for? Call with the
/// lock held that it waited for, before anything is written. A refusal is
/// only judged here: ending the session takes graph locks.
pub fn again() anyerror!void {
    if (installed) |check| try check.ask(.if_changed);
}

/// `again` for a caller whose errors are named. A check that could not be made
/// (out of memory, an unreadable record) is `AccessNotChecked`.
pub fn asked() Refusal!void {
    again() catch |err| return switch (err) {
        error.Unauthenticated, error.SessionInvalidated, error.Unauthorized, error.TransactionNotPermitted, error.TenantDropping, error.TenantNotRegistered => |e| e,
        else => error.AccessNotChecked,
    };
}

/// Is the account still the one that sent the request?
pub fn accountAgain() anyerror!void {
    if (installed) |check| try check.ask(.account);
}

/// Was this thread's request refused by its check?
pub fn wasRefused() bool {
    const check = installed orelse return false;
    const io = std.Io.Threaded.global_single_threaded.io();
    check.mutex.lockUncancelable(io);
    defer check.mutex.unlock(io);
    return check.refused != null;
}

/// The request made a change outside the graphs' data (time-series points,
/// accounts, policies, schema), which stays when its statement or transaction
/// is undone: a refusal must not say that nothing was kept.
pub fn noteLasting() void {
    if (installed) |check| check.lasting = true;
}

pub fn madeLasting() bool {
    return if (installed) |check| check.lasting else false;
}

/// A statement begins: nothing it did is kept yet.
pub fn beginStatement() void {
    kept = false;
}

/// The open statement changed the accounts, or committed a transaction of its
/// own: `beforeSettle` asks nothing more.
pub fn keepStatement() void {
    kept = true;
}

/// Asked right before an auto-commit statement's changes become permanent. A
/// refusal fails the statement, which undoes them.
pub fn beforeSettle() Refusal!void {
    if (!kept) try asked();
}

/// Hold `auth_ddl_lock` for a change to accounts, roles, grants, policies,
/// row security, tenants or field encryption, with the caller's account read
/// under it. A change made as part of another asks nothing: DROP USER of
/// oneself goes on to edit the policies that name the user.
pub fn beginSecurityChange() anyerror!SecurityChange {
    const guard = try lockSecurityChange();
    noteLasting();
    return .{ .guard = guard };
}

pub const SecurityChange = struct {
    guard: auth_ddl_lock.Guard,

    /// Before the change is answered: waits for the batches that were let in
    /// before it.
    pub fn release(self: SecurityChange) void {
        self.guard.release();
        if (!auth_ddl_lock.heldByThisThread()) write_fence.waitForEarlier();
    }
};

fn lockSecurityChange() anyerror!auth_ddl_lock.Guard {
    const nested = auth_ddl_lock.heldByThisThread();
    const guard = auth_ddl_lock.acquire();
    errdefer guard.release();
    if (!nested) if (installed) |check| try check.ask(.afresh);
    keepStatement();
    return guard;
}

/// The same check for a change that waits for graph locks itself, which
/// `auth_ddl_lock` must not be held across.
pub fn confirmSecurityChange() anyerror!void {
    const guard = try lockSecurityChange();
    guard.release();
}

/// Test hook, Debug builds only: the server sleeps at the points named in
/// `GEODE_TEST_PAUSE` ("<point>=<ms>,..."), so that a test can take an
/// account's access away right there.
pub const pause_hook_available = builtin.mode == .Debug;

pub fn testPause(comptime point: []const u8) void {
    const ms = testMs(point) orelse return;
    std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(ms), .awake) catch {}; // error-policy: A — an early wake only asks again sooner.
}

/// The time `GEODE_TEST_PAUSE` gives `point`.
pub fn testMs(comptime point: []const u8) ?u31 {
    if (comptime !pause_hook_available) return null;
    const env = std.mem.span(std.c.getenv("GEODE_TEST_PAUSE") orelse return null);
    var it = std.mem.tokenizeScalar(u8, env, ',');
    while (it.next()) |entry| {
        if (!std.mem.startsWith(u8, entry, point ++ "=")) continue;
        return std.fmt.parseInt(u31, entry[point.len + 1 ..], 10) catch null; // error-policy: A — Debug-only test hook: a value that is no number sets no pause.
    }
    return null;
}
