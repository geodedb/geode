//! SI-7: how long a connection to the LSP listener of `geode serve` may take
//! to log in, how long a session may stay idle, and how many of both there are.
//! The listener (`server/main.zig`, `EmbeddedLsp`) shuts the socket of one that
//! breaks a limit down, which ends its blocked read or write.
//!
// CANARY: REQ=REQ-AUDIT-SI7-LSP-SESSION-LIMITS; FEATURE="Embedded LSP"; ASPECT=SessionWatch; STATUS=TESTED; TEST=tests/test_audit_lsp_session_limits.zig; OWNER=lsp; UPDATED=2026-12-23

const std = @import("std");

/// The largest message before a login; an `initialize` is far smaller.
pub const max_login_message: usize = 1024 * 1024;

/// How often the listener looks for connections past their time.
pub const check_interval_ms = 200;

/// How many passwords are checked at once. Each takes a processor for the time
/// of a key derivation, whether it is right or wrong.
pub const max_checks = 8;

/// The settings; docs/SERVER_FEATURES.md, "Number Variables".
pub const Limits = struct {
    login_timeout_ms: i64,
    /// 0: none.
    idle_timeout_ms: i64,
    /// Connections that have not logged in and whose password is not being
    /// checked (`max_checks` more are).
    max_logins: usize,
    /// Sessions that have.
    max_sessions: usize,
    /// Of these, those of one user.
    max_user_sessions: usize,
};

pub const Watch = struct {
    /// When it connected, then when it sent its last whole message.
    last_ms: std.atomic.Value(i64),
    logged_in: std.atomic.Value(bool) = .init(false),
    /// Its socket was shut down. The listener's, under its mutex.
    closing: bool = false,
    /// Its password, once it came. The listener's, under its mutex.
    check: enum { none, waiting, running } = .none,
    /// The order in which passwords came.
    turn: u64 = 0,

    /// May it make room for another connection? A login in progress may not.
    pub fn evictable(self: *const Watch) bool {
        return !self.closing and self.check != .running and !self.logged_in.load(.acquire);
    }

    /// Of two evictable connections, does this one go first? Before all others
    /// one that sent no password, the oldest first; then the last password.
    pub fn goesBefore(self: *const Watch, other: *const Watch) bool {
        if (self.check != other.check) return self.check == .none;
        if (self.check == .waiting) return self.turn > other.turn;
        return self.last_ms.load(.monotonic) < other.last_ms.load(.monotonic);
    }

    pub fn init(now_ms: i64) Watch {
        return .{ .last_ms = .init(now_ms) };
    }

    /// The session handled a whole message. Before the login that does not
    /// extend its time. The listener sets `logged_in` with the password's
    /// check; a login that failed after it gives the place back here.
    pub fn messageDone(self: *Watch, now_ms: i64, logged_in: bool) void {
        if (logged_in) self.last_ms.store(now_ms, .monotonic);
        self.logged_in.store(logged_in, .release);
    }

    pub fn overdue(self: *const Watch, limits: Limits, now_ms: i64) bool {
        if (self.check == .running) return false;
        const limit = if (self.logged_in.load(.acquire)) limits.idle_timeout_ms else limits.login_timeout_ms;
        return limit > 0 and now_ms - self.last_ms.load(.monotonic) >= limit;
    }
};
