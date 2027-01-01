// CANARY: REQ=REQ-AUDIT-ST-SLOT; FEATURE="StorageIntegrity"; ASPECT=FailedCreateUndoOutOfMemory; STATUS=TESTED; TEST=tests/test_audit_stray_slot.zig; OWNER=storage; UPDATED=2026-12-23
//! Node slots of failed creates that could not be given back at the time,
//! the delete being out of memory as well. The transaction they were written
//! in must not commit with them: the record names no node, and after a
//! restart it is counted and cannot be deleted. The commit gives them back
//! first (`takeBack`) and is refused when that fails again.
//!
//! One list per shard, touched only by the shard's writer. No allocation.

const std = @import("std");
const gs = @import("graph_storage");
const logging = @import("logging");
const log = logging.scoped("storage");

pub const Strays = struct {
    const Slot = struct {
        id: u64,
        /// Null: the create committed in a transaction of its own.
        txn: ?gs.TxnId,
    };

    slots: [8]Slot = undefined,
    len: usize = 0,
    /// A transaction with more of them than fit.
    overflow: ?gs.TxnId = null,

    pub fn add(self: *Strays, id: u64, txn: ?gs.TxnId) void {
        if (self.len == self.slots.len) {
            if (txn) |t| self.overflow = t;
            return;
        }
        self.slots[self.len] = .{ .id = id, .txn = txn };
        self.len += 1;
    }

    /// `txn` of `shard` is about to commit: give back its slots in it, and
    /// those of creates that committed before. An error when one of its own
    /// is left: `txn` must not commit.
    pub fn takeBack(self: *Strays, shard: *gs.GraphEngine, txn: gs.TxnId) error{StrayNodeSlot}!void {
        var left = false;
        if (self.overflow) |t| if (t == txn or !shard.txn_manager.isActive(t)) {
            left = t == txn;
            self.overflow = null;
        };
        var kept: usize = 0;
        for (self.slots[0..self.len]) |s| {
            const other = if (s.txn) |t| t != txn else false;
            if (!other) {
                if (release(shard, s.id, txn)) |_| continue else |_| if (s.txn != null) {
                    left = true;
                    continue;
                }
            } else if (!shard.txn_manager.isActive(s.txn.?)) continue; // aborted, its slot with it
            self.slots[kept] = s;
            kept += 1;
        }
        self.len = kept;
        if (left) return error.StrayNodeSlot;
    }
};

/// Give back slot `id` of a failed node create, in the open transaction
/// `txn`: its record is deleted, or, when the create wrote none, the shard's
/// live-node count and (for the last one issued) the id are taken back.
pub fn release(shard: *gs.GraphEngine, id: u64, txn: gs.TxnId) !void {
    // An undo: it may use the frames kept back when the create failed for
    // want of one (SONNY-6716).
    gs.buffer_pool.enterUndoReplay();
    defer gs.buffer_pool.leaveUndoReplay();
    const rec = try shard.node_store.getRawSlot(id) orelse return releaseEmpty(shard, id);
    // A delete that failed half-way left the record deleted, but not in the
    // log: written again, it is.
    if (gs.node.isDeleted(&rec)) return shard.putNodeTxn(id, rec, txn);
    return deleteNode(shard, id, txn);
}

/// `deleteNodeTxn` in a transaction whose changes the caller undoes itself.
/// graph-storage deletes the record, logs its page and then counts: when the
/// page cannot be logged the node is gone and still counted, and after a
/// restart the graph is refused as damaged (DataCorruption). A delete of a
/// record deleted before does not fail.
pub fn deleteNode(shard: *gs.GraphEngine, id: u64, txn: gs.TxnId) !void {
    shard.deleteNodeTxn(id, txn) catch |err| {
        const rec = shard.node_store.getRawSlot(id) catch |unread| {
            log.err("a node record cannot be read after its delete failed; its shard may count one node too many", &.{ logging.Attr.uint("node", id), logging.Attr.string("error", @errorName(unread)) });
            return err;
        };
        if (rec != null and gs.node.isDeleted(&rec.?) and shard.manifest.node_count > 0) shard.manifest.node_count -= 1;
        return err;
    };
}

/// As `release`, for a slot without a record.
pub fn releaseEmpty(shard: *gs.GraphEngine, id: u64) void {
    if (shard.manifest.node_count > 0) shard.manifest.node_count -= 1;
    if (shard.manifest.next_node_id == id + shard.idStride()) shard.manifest.next_node_id = id;
}
