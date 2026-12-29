//! How long a stopping server may wait for others before it writes its data.
//! One deadline for every wait, so that their sum has a limit, and the flush
//! after them has its own.
// CANARY: REQ=REQ-AUDIT-E2-SHUTDOWN-WAITS; FEATURE="Shutdown"; ASPECT=OneDeadline; STATUS=TESTED; TEST=src/server/shutdown_waits.zig; OWNER=server; UPDATED=2026-12-23

const std = @import("std");

/// On top of GEODE_SHUTDOWN_DRAIN_TIMEOUT_MS, for the waits that are not the
/// connection drain.
const extra_ms: u64 = 10_000;
/// The store's lock keeps a handler that is left from writing beside the
/// flush, and a graph's lets it be saved: worth a try however late it is.
const lock_min_ms: u64 = 1_000;

pub const Waits = struct {
    began_ms: u64,
    limit_ms: u64,

    pub fn begin(now_ms: u64, drain_timeout_ms: u64) Waits {
        return .{ .began_ms = now_ms, .limit_ms = drain_timeout_ms +| extra_ms };
    }

    /// What one wait may take: `most_ms`, or what the others left.
    pub fn left(self: Waits, now_ms: u64, most_ms: u64) u64 {
        return @min(most_ms, self.limit_ms -| (now_ms -| self.began_ms));
    }

    pub fn lockWait(self: Waits, now_ms: u64) u64 {
        return @max(lock_min_ms, self.left(now_ms, extra_ms));
    }
};

test "the waits together end at one deadline" {
    for ([_]u64{ 0, 1_000, 30_000, std.math.maxInt(u64) }) |drain_ms| {
        const began: u64 = 5_000_000;
        const waits = Waits.begin(began, drain_ms);
        // Every one of them is used up.
        var now = began;
        // The last is the persistence thread's, which has no minimum.
        for ([_]u64{ 10_000, 7_000, drain_ms, drain_ms, 5_000, 5_000 }) |most| {
            const wait = waits.left(now, most);
            try std.testing.expect(wait <= most);
            now +|= wait;
        }
        try std.testing.expect(now - began <= drain_ms +| 10_000);
        // The store's lock and the graphs' locks.
        now +|= waits.lockWait(now);
        now +|= waits.lockWait(now);
        try std.testing.expect(now - began <= drain_ms +| 12_000);
        // A clock that stands still, or an idle server, leaves the whole time.
        try std.testing.expectEqual(@min(7_000, drain_ms +| 10_000), waits.left(began, 7_000));
    }
}
