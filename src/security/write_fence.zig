// CANARY: REQ=REQ-AUDIT-WRITE-FENCE; FEATURE="StatementAuthorization"; ASPECT=NothingAfterDropUser; STATUS=TESTED; TEST=tests/test_audit_access_program.zig; OWNER=security; UPDATED=2026-12-23
//! A change of accounts or permissions waits for the group-commit batches that
//! asked before it (`request_check`), up to their fsync: a merge was made
//! durable a second after DROP USER had answered.
//!
//! A batch enters inside its graph's gate (`StorageAdapter.enterBatchTxn`), when
//! no writer can hold the graph's lock any more, and leaves after its commit.
//! Whoever waits holds at most the locks of its session's graphs, which such a
//! batch does not need, and never `auth_ddl_lock`, which the batch's checks
//! take.

const std = @import("std");
const log = @import("logging").scoped("security");

const max_wait_ms = 5_000;

var mutex: std.Io.Mutex = .init;
/// Changes of side so far. Batches enter on side `turns & 1`; the side is
/// changed only when the other one is empty.
var turns: u64 = 0;
var inside: [2]u32 = .{ 0, 0 };

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub const Entry = struct {
    side: u1,

    pub fn leave(self: Entry) void {
        mutex.lockUncancelable(io());
        defer mutex.unlock(io());
        inside[self.side] -= 1;
    }
};

/// Before the batch asks for the first time. The mutex orders it: a batch that
/// `waitForEarlier` does not see asks after the change.
pub fn enter() Entry {
    mutex.lockUncancelable(io());
    defer mutex.unlock(io());
    const side: u1 = @truncate(turns);
    inside[side] += 1;
    return .{ .side = side };
}

/// Until every batch that is inside now has left, 5 seconds at most. Batches
/// that enter later do not prolong it.
pub fn waitForEarlier() void {
    var from: ?u64 = null;
    const until = std.Io.Clock.awake.now(io()).toMilliseconds() + max_wait_ms;
    while (true) {
        {
            mutex.lockUncancelable(io());
            defer mutex.unlock(io());
            const start = from orelse turns;
            from = start;
            const side: u1 = @truncate(start);
            if (turns == start and inside[side ^ 1] == 0) turns += 1;
            if (turns > start + 1 or (turns == start + 1 and inside[side] == 0)) return;
        }
        if (std.Io.Clock.awake.now(io()).toMilliseconds() >= until) {
            log.warn("a change of accounts or permissions is answered while a batch that asked before it is still being stored", &.{});
            return;
        }
        io().sleep(.fromMilliseconds(1), .awake) catch {}; // error-policy: A — an early wake only asks again sooner.
    }
}
