// CANARY: REQ=REQ-AUDIT-BACKUP-ONE-POINT; FEATURE="Backup Restore"; ASPECT=GraphDdlHeldOff; STATUS=TESTED; TEST=tests/test_audit_backup_consistency.zig; OWNER=storage; UPDATED=2026-12-22
//! The lock between the statements that create or drop a graph and a backup.
//!
//! Such a statement changes the graph registry, a directory and the schema
//! catalog one after the other, and CREATE GRAPH (also a HELLO that names a
//! new graph) holds no other lock, since there is no graph to lock yet. A
//! backup between two of the steps held a graph the catalog lists and the
//! store does not have. They hold this SHARED from the first step to the
//! last; a backup takes it EXCLUSIVE.
//!
//! Lock order: after the graph locks the statement already holds; the adapter's
//! mutex, the locks of the graph being made or dropped and the catalog's are
//! taken under it. The backup only tries it (`StoreHold`), so it never waits
//! for a statement that waits for it.

const std = @import("std");
const poll = @import("poll_lock.zig");

const io = std.Io.Threaded.global_single_threaded.io();

var lock: std.Io.RwLock = .init;
threadlocal var depth: u32 = 0;

/// Re-entrant per thread: a second SHARED acquire behind a waiting writer
/// would wait for itself.
pub fn changing() Guard {
    if (depth == 0) lock.lockSharedUncancelable(io);
    depth += 1;
    return .{};
}

pub const Guard = struct {
    pub fn release(_: Guard) void {
        depth -= 1;
        if (depth == 0) lock.unlockShared(io);
    }
};

pub fn tryExclusiveUntil(deadline_ns: u64) bool {
    return poll.exclusive(&lock, deadline_ns);
}

pub fn releaseExclusive() void {
    lock.unlock(io);
}
