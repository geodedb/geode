// CANARY: REQ=REQ-AUDIT-MEM-ENG; FEATURE="TransactionManagement"; ASPECT=EngineTxnMemoryBounded; STATUS=TESTED; TEST=tests/test_audit_engine_memory.zig; OWNER=storage; UPDATED=2026-12-23
//! The memory an open engine transaction holds on a shard.
//!
//! graph-storage logs a full image of a page at every write to it, and keeps
//! them all in the shard's WAL batch buffer until the transaction commits
//! (GAP-0900): two 8 KiB images for one SET, 100,000 times over for 100,000
//! SETs of one node. Only the last image of a page is needed: the batch
//! reaches the log as a whole or, after a crash or an abort, not at all, and
//! recovery applies the highest-numbered committed image of a page
//! (SONNY-6473). `note` drops the others, so what is held is in proportion to
//! the pages changed. The images kept are the bytes graph-storage wrote, in
//! their order, with their LSNs.
//!
//! graph-storage never frees the buffer; `release` does once a transaction
//! that needed a large one is over.
//!
//! Everything here runs on the shard's writer, with the locks its writes hold.

const std = @import("std");
const gs = @import("graph_storage");

/// Images are first dropped at this size, and a buffer larger than it is not
/// kept for the next transaction.
pub const floor: usize = 1024 * 1024;

/// What `note` knows of the transaction it last saw on a shard.
pub const ShardTxn = struct {
    txn: ?gs.TxnId = null,
    /// Drop images again at this size: twice what the last time left, so the
    /// work stays in proportion to what is written.
    coalesce_at: usize = floor,
    /// Undo journal records counted so far, and the bytes of their old values.
    counted: usize = 0,
    old_values: u64 = 0,
    /// The bytes held.
    held: u64 = 0,
};

/// `txn` of `shard` is about to write: drop the images it no longer needs and
/// count what it holds.
pub fn note(shard: *gs.GraphEngine, state: *ShardTxn, txn: gs.TxnId) void {
    if (state.txn != txn) state.* = .{ .txn = txn };
    var held: u64 = 0;
    const wal = &shard.wal;
    if (wal.batch_active and wal.batch_txn_id == txn) {
        if (wal.batch_arena.items.len >= state.coalesce_at) {
            coalesce(wal);
            state.coalesce_at = @max(floor, wal.batch_arena.items.len * 2);
        }
        held += wal.batch_arena.capacity + wal.batch_spans.capacity * @sizeOf(@TypeOf(wal.batch_spans.items[0]));
    }
    if (shard.txn_manager.journal(txn)) |j| {
        const records = j.records.items;
        // The journal gave up and dropped its records.
        if (records.len < state.counted) {
            state.counted = 0;
            state.old_values = 0;
        }
        for (records[state.counted..]) |r| switch (r) {
            .prop_restore => |p| state.old_values += p.old_blob.len,
            else => {},
        };
        state.counted = records.len;
        held += state.old_values + j.records.capacity * @sizeOf(gs.txn_undo.UndoRec);
    }
    state.held = held;
}

/// `txn` of `shard` is about to commit: a large batch is written once a page.
pub fn beforeCommit(shard: *gs.GraphEngine, txn: gs.TxnId) void {
    const wal = &shard.wal;
    if (wal.batch_active and wal.batch_txn_id == txn and wal.batch_arena.items.len >= floor) coalesce(wal);
}

/// A transaction of `shard` is over: free the buffers a large one left.
pub fn release(shard: *gs.GraphEngine) void {
    const wal = &shard.wal;
    if (wal.batch_active or wal.batch_arena.capacity <= floor) return;
    wal.batch_arena.clearAndFree(wal.allocator);
    wal.batch_spans.clearAndFree(wal.allocator);
    wal.batch_ptrs.clearAndFree(wal.allocator);
}

const PageKey = struct { file: u8, page: u64 };

/// The page a serialized WAL record is an image of; null for another record.
/// Layout (`gs.wal_record.WalRecord`): lsn 8, txn 8, type 1, file 1, page 8.
fn imageOf(record: []const u8) ?PageKey {
    if (record.len < 26 or record[16] != @intFromEnum(gs.wal_record.WalRecordType.page_update)) return null;
    return .{ .file = record[17], .page = std.mem.readInt(u64, record[18..26], .little) };
}

/// Keep only the last image of each page in the open batch. Out of memory for
/// the index of pages, every image stays.
pub fn coalesce(wal: *gs.wal.WalManager) void {
    const arena = wal.batch_arena.items;
    const spans = wal.batch_spans.items;
    var seen: std.AutoHashMapUnmanaged(PageKey, void) = .empty;
    defer seen.deinit(wal.allocator);

    // Newest first: an image of a page seen already is superseded.
    var i = spans.len;
    var dropped: usize = 0;
    while (i > 0) {
        i -= 1;
        const key = imageOf(arena[spans[i].off..][0..spans[i].len]) orelse continue;
        const page = seen.getOrPut(wal.allocator, key) catch break;
        if (page.found_existing) {
            spans[i].len = 0;
            dropped += 1;
        }
    }
    if (dropped == 0) return;

    var end: usize = 0;
    var kept: usize = 0;
    for (spans) |s| {
        if (s.len == 0) continue;
        std.mem.copyForwards(u8, arena[end..][0..s.len], arena[s.off..][0..s.len]);
        spans[kept] = .{ .off = end, .len = s.len };
        end += s.len;
        kept += 1;
    }
    wal.batch_arena.shrinkRetainingCapacity(end);
    wal.batch_spans.shrinkRetainingCapacity(kept);
}

// graph-storage exports neither the layout of a record nor the batch buffer:
// this is what notices a version that changes them.
test "coalesce keeps the last image of each page as graph-storage wrote it" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var wal = try gs.wal.WalManager.init(a, tmp.dir, @splat(7), 0, .{ .create_identity_if_missing = true });
    defer wal.deinit();

    const txn: u64 = 0x1122334455667788;
    // Page numbers that differ in one byte each, and one page in two files.
    const pages = [_]PageKey{
        .{ .file = 3, .page = 0x0102030405060708 },
        .{ .file = 4, .page = 0x0102030405060708 },
        .{ .file = 3, .page = 0x0102030405060709 },
        .{ .file = 3, .page = 0x0202030405060708 },
    };
    const rounds = 5;
    try wal.beginBatch(txn);
    var last_lsn: [pages.len]u64 = undefined;
    for (0..rounds) |round| for (pages, 0..) |p, i| {
        const payload: [100]u8 = @splat(@intCast(round * pages.len + i));
        var r: gs.wal_record.WalRecord = .{ .lsn = 0, .txn_id = txn, .record_type = .page_update, .file_id = p.file, .page_id = p.page, .payload = &payload, .checksum = 0 };
        last_lsn[i] = try wal.appendRecord(&r);
    };
    // A record that is not an image stays, whatever page it names.
    for (0..2) |_| {
        var r: gs.wal_record.WalRecord = .{ .lsn = 0, .txn_id = txn, .record_type = .commit_txn, .file_id = pages[0].file, .page_id = pages[0].page, .payload = &.{}, .checksum = 0 };
        _ = try wal.appendRecord(&r);
    }

    coalesce(&wal);

    const spans = wal.batch_spans.items;
    try std.testing.expectEqual(pages.len + 2, spans.len);
    var end: usize = 0;
    for (spans, 0..) |s, i| {
        try std.testing.expectEqual(end, s.off);
        end += s.len;
        const got = try gs.wal_record.WalRecord.deserialize(a, wal.batch_arena.items[s.off..][0..s.len]);
        defer got.record.deinit(a);
        try std.testing.expectEqual(s.len, got.bytes_read);
        try std.testing.expectEqual(got.record.computeChecksum(), got.record.checksum);
        try std.testing.expectEqual(txn, got.record.txn_id);
        if (i >= pages.len) {
            try std.testing.expectEqual(gs.wal_record.WalRecordType.commit_txn, got.record.record_type);
            continue;
        }
        try std.testing.expectEqual(pages[i].file, got.record.file_id);
        try std.testing.expectEqual(pages[i].page, got.record.page_id);
        try std.testing.expectEqual(last_lsn[i], got.record.lsn);
        const want: [100]u8 = @splat(@intCast((rounds - 1) * pages.len + i));
        try std.testing.expectEqualSlices(u8, &want, got.record.payload);
    }
    try std.testing.expectEqual(end, wal.batch_arena.items.len);
}
