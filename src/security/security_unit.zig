// CANARY: REQ=REQ-AUDIT-SECWC-OWN-UNIT; FEATURE="GQL Auth DDL Persistence"; ASPECT=ChangeCommitsBeforeLockRelease; STATUS=TESTED; TEST=tests/test_audit_security_ddl_concurrency.zig; OWNER=security; UPDATED=2026-12-23
//! One change to `__geode_security` (a user, role, grant, policy, restriction
//! or MFA record, and the chain seal over it) as a unit: it commits, whole,
//! before `auth_ddl_lock` is let go.
//!
//! Audit 2026-12-22 (SEC-WC). CREATE and ALTER POLICY, CREATE and DROP ROLE
//! and the FLE role grants wrote in their auto-commit statement's engine
//! transaction, which commits when the statement ends, after the lock was let
//! go: the next change wrote pages of the open transaction (WriteConflict),
//! could not be undone, and the graph was quarantined. The other changes
//! committed every write by itself, so a crash between two of them left a
//! chain that does not verify, and the server refused to start.
//!
//! With the durable undo log installed, a unit's writes join engine
//! transactions that end with it, and its undo is on disk before the first of
//! several commits (SONNY-6658, SONNY-6942), so a crash leaves all of it or
//! none. It is part of neither its statement nor an explicit transaction,
//! whose undo record and engine transactions are set aside meanwhile: a
//! statement that fails later, or a ROLLBACK, keeps it, as the manager's
//! record maps do (SONNY-1333).
//!
//! Without the durable undo log every write commits by itself, and the record
//! in memory undoes a change that fails.
//!
//! A unit that is closed without a commit that succeeded is rolled back, as a
//! failed statement is: its undo record is replayed, and what the engine
//! cannot end cleanly quarantines the graph until the restart, which opens it
//! at its last committed state. It is never committed: `defer unit.close()`,
//! and `try unit.commit()` last. A unit inside another that is closed so fails
//! the outer one too.

const std = @import("std");
const auth_ddl_lock = @import("auth_ddl_lock.zig");
const execution = @import("../execution.zig");
const statement_undo = @import("../statement_undo.zig");
const storage_adapter = @import("../storage/graph_storage_adapter.zig");
const txn_undo_log = @import("../txn_undo_log.zig");
const logging = @import("logging");
const log = logging.scoped("security_unit");

threadlocal var t_depth: u32 = 0;
/// A unit inside the open one was closed without a commit.
threadlocal var t_failed: bool = false;

/// The statement and transaction of the thread while its unit is open.
threadlocal var t_undo_aside: statement_undo.SetAside = undefined;
threadlocal var t_txns_aside: storage_adapter.TxnsAside = undefined;
threadlocal var t_txn_aside: txn_undo_log.ThreadTxnState = undefined;

pub const Unit = struct {
    /// Inside another unit of this thread, which commits it.
    nested: bool,
    committed: bool = false,
    guard: auth_ddl_lock.Guard,

    /// The change is complete: commit it. After an error `close` rolls it
    /// back.
    pub fn commit(self: *Unit) !void {
        if (t_failed or statement_undo.unitLostWrite()) return error.SecurityChangeIncomplete;
        if (!self.nested) {
            try execution.commitAutoCommitStatement(false);
            statement_undo.clearUnit();
        }
        self.committed = true;
    }

    /// Ends the unit: rolled back unless it was committed.
    pub fn close(self: *Unit) void {
        t_depth -= 1;
        if (self.nested) {
            if (!self.committed) t_failed = true;
        } else {
            if (!self.committed) rollBack();
            t_failed = false;
            statement_undo.endUnit(&t_undo_aside);
            storage_adapter.restoreTxns(&t_txns_aside);
            _ = txn_undo_log.swapThreadTxn(t_txn_aside);
        }
        self.guard.release();
    }
};

/// Is a unit open on this thread?
pub fn open() bool {
    return t_depth > 0;
}

/// Take `auth_ddl_lock` and open a unit; a unit inside another is part of it.
pub fn begin() Unit {
    const guard = auth_ddl_lock.acquire();
    const nested = t_depth > 0;
    if (!nested) {
        t_txn_aside = txn_undo_log.swapThreadTxn(.{});
        storage_adapter.setTxnsAside(&t_txns_aside);
        statement_undo.beginUnit(&t_undo_aside);
    }
    t_depth += 1;
    return .{ .nested = nested, .guard = guard };
}

/// As `execution.endStatementFailed`, but when the undo is incomplete, or the
/// engine could not commit, the engine transactions still open are aborted,
/// not committed: what is on disk is then the last committed state, or what
/// the undo log leads back to it at the restart. After a failed commit the
/// engine no longer has what that transaction wrote, while the store's copy
/// does: an undo of it in the engine stored a deleted record a second time,
/// and deleting it later left one.
fn rollBack() void {
    const graphs = statement_undo.changedGraphs();
    const commit_failed = for (graphs.items[0..graphs.len]) |mg| {
        if (mg.quarantine.load(.acquire) != 0) break true;
    } else false;
    const undone = statement_undo.rollBackUnit(commit_failed) and !commit_failed;
    const durable_id = statement_undo.takeDurableId();
    if (!undone) {
        log.err("a security change that failed could not be undone in the storage engine; the security graph is refused until the restart that opens it without the change", &.{});
        storage_adapter.abortAutoStatementTxn();
        if (!commit_failed) for (graphs.items[0..graphs.len]) |mg| storage_adapter.quarantineAfterTxnFailure(mg, .commit_failed, error.StatementUndoIncomplete, "a security change");
    }
    execution.endFailedAutoCommitStatement(durable_id, undone, graphs);
}
