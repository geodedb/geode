//! One limit on the memory that all requests of a user hold at once.
//!
//! The read and write budgets and the message decoder each limit one request.
//! A user who sends many requests at once multiplies them: eight statements
//! under the default 8 GiB budget may take 64 GiB. Every running statement and
//! every decoded message is therefore also charged to its user's account.
//!
//! `GEODE_USER_MEMORY_MB` sets the limit. Unset or 0 means no limit: a default
//! would refuse single statements that earlier releases answered. `geode serve`
//! refuses to start on a value that is no number (server/env_numbers.zig).
// CANARY: REQ=REQ-APPSEC-USER-MEMORY; FEATURE="ResourceLimits"; ASPECT=PerUserMemory; STATUS=TESTED; TEST=tests/test_appsec_hostile_values.zig; OWNER=security; UPDATED=2026-12-31
const std = @import("std");

pub const env_var_name = "GEODE_USER_MEMORY_MB";

const Account = std.atomic.Value(u64);

const allocator = std.heap.c_allocator;

/// One account for each user name that was ever charged, never freed: the
/// names are those of authenticated users.
var accounts: std.StringHashMapUnmanaged(*Account) = .empty;
var accounts_mutex: std.Io.Mutex = .init;

/// Stands for a user whose account could not be made: it takes no charge.
var refusing: Account = .init(std.math.maxInt(u64));

/// A charge moves the account in steps of this size, rounded down: small
/// requests cost no shared atomic operation and are not counted.
const step: u64 = 256 * 1024;

const unlimited = std.math.maxInt(u64);

var limit_cache: std.atomic.Value(u64) = .init(0);

pub fn limitBytes() u64 {
    const cached = limit_cache.load(.monotonic);
    if (cached != 0) return cached;
    const limit = configuredLimit();
    limit_cache.store(limit, .monotonic);
    return limit;
}

/// For a caller that did not go through the startup check, a value that is no
/// number leaves no limit.
fn configuredLimit() u64 {
    const raw = std.c.getenv(env_var_name) orelse return unlimited;
    const mb = std.fmt.parseInt(u64, std.mem.span(raw), 10) catch return unlimited; // error-policy: A — `geode serve` refused it at startup
    return if (mb == 0) unlimited else mb *| (1 << 20);
}

fn accountOf(name: []const u8) *Account {
    const io = std.Io.Threaded.global_single_threaded.io();
    accounts_mutex.lockUncancelable(io);
    defer accounts_mutex.unlock(io);
    if (accounts.get(name)) |account| return account;
    const key = allocator.dupe(u8, name) catch return &refusing; // error-policy: A — no memory refuses the charge
    const account = allocator.create(Account) catch { // error-policy: A — as above
        allocator.free(key);
        return &refusing;
    };
    account.* = .init(0);
    accounts.put(allocator, key, account) catch { // error-policy: A — as above
        allocator.destroy(account);
        allocator.free(key);
        return &refusing;
    };
    return account;
}

/// What one request holds of its user's account. Used by one thread at a time.
pub const Charge = struct {
    account: ?*Account = null,
    held: u64 = 0,

    /// Charge `user` from now on. No user (the server's own work) is not
    /// charged, and nothing is while there is no limit.
    pub fn setUser(self: *Charge, user: ?[]const u8) void {
        const account = if (user != null and limitBytes() != unlimited) accountOf(user.?) else null;
        if (account == self.account) return;
        self.release();
        self.account = account;
    }

    /// Make the charge `bytes`. False when the user's requests would then hold
    /// more than the limit; the charge is unchanged.
    pub fn cover(self: *Charge, bytes: u64) bool {
        const account = self.account orelse return true;
        const want = bytes - bytes % step;
        if (want > self.held) {
            if (account == &refusing) return false;
            const more = want - self.held;
            if (account.fetchAdd(more, .monotonic) +| more > limitBytes()) {
                _ = account.fetchSub(more, .monotonic);
                return false;
            }
        } else if (want < self.held) {
            _ = account.fetchSub(self.held - want, .monotonic);
        }
        self.held = want;
        return true;
    }

    pub fn release(self: *Charge) void {
        _ = self.cover(0);
    }
};

test "the requests of a user share one limit" {
    const saved = limit_cache.load(.monotonic);
    defer limit_cache.store(saved, .monotonic);
    limit_cache.store(4 * step, .monotonic);

    var a: Charge = .{};
    var b: Charge = .{};
    var other: Charge = .{};
    a.setUser("user-memory-a");
    b.setUser("user-memory-a");
    other.setUser("user-memory-b");
    try std.testing.expect(a.cover(3 * step));
    try std.testing.expect(!b.cover(2 * step));
    try std.testing.expectEqual(@as(u64, 0), b.held);
    try std.testing.expect(b.cover(step + 1));
    try std.testing.expect(other.cover(4 * step));
    // What one gives back the other may take.
    try std.testing.expect(a.cover(step));
    try std.testing.expect(b.cover(3 * step));
    // Another user's name on the connection leaves nothing behind.
    b.setUser("user-memory-c");
    try std.testing.expect(a.cover(4 * step));
    a.release();
    other.release();
    try std.testing.expectEqual(@as(u64, 0), a.account.?.load(.monotonic));
    var none: Charge = .{};
    try std.testing.expect(none.cover(std.math.maxInt(u64)));
}
