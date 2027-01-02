// CANARY: REQ=REQ-SONNY-6688-FLE-MIGRATE-ENCRYPT; FEATURE="FieldLevelEncryption"; ASPECT=MigrateExistingPlaintext; STATUS=TESTED; TEST=tests/test_sonny6688_fle_migrate_encrypt.zig; OWNER=security; UPDATED=2026-11-16
//! SONNY-6688: encrypt the values a field held before it was configured as
//! encrypted (`CALL geode.fle.migrateEncrypt`, `geode fle migrate-encrypt`).
//!
//! `geode.fle.configureField` encrypts values written after it; values
//! already stored stayed plaintext on disk, and nothing migrated them (the
//! storage callback `fle_commands.migrateEncrypt` ran through was never
//! set). This walks the stored records of the field's type through the
//! graph store and writes every plaintext value back, whatever its type: the
//! store's write primitive seals it (`fle_values.seal`), so the value reads
//! as before, with its type, for a permitted role.
//!
//!   * Which records: nodes carrying the type at any position among their
//!     labels and relationships of the type, in the graph the request runs
//!     on, whose write lock it holds. Another graph, named or implied (a call
//!     without a graph argument means `default`), is refused before anything
//!     is written (`GraphLockOrder`). A node with two labels that configure
//!     the field is sealed under the one `fle_values` names; a
//!     value sealed under any type already is left, and one an older build
//!     sealed twice is unwrapped (`repaired`).
//!   * Tenancy: only records the session's tenant sees
//!     (`tenant_visibility.passesTenantFilter*`); a tenant named by the
//!     caller must be the session's own when it has one (else 42501).
//!   * RLS: a node the session's row policies hide is not touched (counted
//!     `skipped_rls`); the run then reports `complete = false`.
//!   * Nothing left on disk (SONNY-6692): when the run reports `complete`,
//!     no plaintext of the field is in any file of the data directory.
//!     After the last batch the graph's dead space is overwritten
//!     (graph-storage `scrubDeadSpace`: freed property and var-store pages,
//!     including the spill pages of values larger than a page, and
//!     tombstoned slab blobs, including the copies an update before the
//!     migration left) and the graph is checkpointed in full, which writes
//!     the cleared pages and truncates the WAL that held the old images
//!     (`StorageAdapter.scrubGraphDeadSpace`), and the graph's hydration
//!     snapshot of property values is removed. It runs under the request's
//!     write lock on the graph (held as it is) or takes it.
//!   * One step per value: the envelope is written over the value in one
//!     engine transaction (`replaceValue`), so a crash at any moment leaves
//!     the old value or its envelope, never neither, and nothing has to be
//!     repaired. graph-storage keeps the bytes a value moves out of until the
//!     scrub above clears them: a run that ends early has left them there,
//!     asks the graph's next full checkpoint for the scrub (`requestScrub`)
//!     and does not report `complete`.
//!   * Batched: `batch_size` values are sealed, then written. Every write is
//!     a durable commit (the WAL is fsynced at each commit; a store in the
//!     opt-in deferred WAL mode is refused, `MigrationNeedsDurableCommits`).
//!     A CANCEL ends the run after the batch it is in (`MigrationCancelled`).
//!   * Indexes: before a run reports `complete`, every full-text index of the
//!     graph and every vector (advanced) index over the field, on any label,
//!     is rebuilt from the store, and the files of full-text indexes that no
//!     longer exist are deleted (`rebuildIndexes`), also when the run found
//!     nothing left to encrypt: an earlier one may have been killed before it
//!     did this. A failure fails the call. The store's own equality indexes
//!     change with each write.
//!   * Transactions: one open in another session that changed the graph
//!     refuses the run before it writes (`MigrationTransactionOpen`): its undo
//!     log holds old values. Of transactions open on other graphs only their
//!     own records stay in that file (`txn_durable_undo.Log.dropEnded`).
//!   * Journals of older versions: up to 0.8.27 a value was removed and then
//!     written, and `<data dir>/fle_migration.journal` held a batch's
//!     envelopes meanwhile. The start of the server finishes one it finds
//!     (`recoverJournal`); none is written any more.
//!   * Resumable: a value already sealed is recognized (authenticated, not
//!     by shape) and skipped, so a run cut short is finished by running it
//!     again, and running it twice changes nothing. The writes are not part
//!     of the statement's undo: a failure part way keeps the batches done.
//!   * Memory: one batch's envelopes at a time, freed when it is written.
//!   * Audited: the caller records the outcome (`fle_admin.auditChange`)
//!     with the counts.
//!
//! Not inside an explicit transaction (refused: the batches commit as they
//! go). A value that cannot be sealed (`FleValueNotEncodable`: it does not
//! survive the property codec, counted `non_string`; `FleValueTooLarge`: over
//! 64 KiB, counted `too_large`) is left and logged with its record's id, the
//! run goes on, and reports `complete = false`.

const std = @import("std");
const graph_store = @import("../graph_store.zig");
const graph_storage_adapter = @import("../storage/graph_storage_adapter.zig");
const fle_integration = @import("../fle_integration.zig");
const fle_values = @import("../fle_values.zig");
const property_mutation = @import("property_mutation.zig");
const fts_index_ops = @import("fts_index_ops.zig");
const tenant_visibility = @import("tenant_visibility.zig");
const match_operations = @import("match_operations.zig");
const statement_undo = @import("../statement_undo.zig");
const request_check = @import("../security/request_check.zig");
const txn_undo_log = @import("../txn_undo_log.zig");
const txn_durable_undo = @import("../txn_durable_undo.zig");
const read_budget = @import("../read_budget.zig");
const logging = @import("logging");
const log = logging.scoped("fle_migration");
const Attr = logging.Attr;

pub const default_batch_size: usize = 1000;
pub const max_batch_size: usize = 100_000;

pub const Options = struct {
    graph: []const u8 = graph_store.DEFAULT_GRAPH_NAME,
    type_name: []const u8,
    field_name: []const u8,
    batch_size: usize = default_batch_size,
    /// The tenant whose records are migrated (null: every tenant the
    /// session sees, for an unscoped session).
    tenant: ?[]const u8 = null,
};

pub const Report = struct {
    /// Records of the type that hold the field.
    scanned: u64 = 0,
    /// Plaintext values written back encrypted.
    encrypted: u64 = 0,
    /// Values already sealed (an earlier run, or written after configureField).
    already_encrypted: u64 = 0,
    /// Values sealed twice, written back sealed once: a build before the
    /// 2026-12-22 audit took the envelope of a value that is no string, or
    /// that another label governs, for plaintext.
    repaired: u64 = 0,
    /// Values that are not strings and cannot be sealed: still plaintext.
    non_string: u64 = 0,
    /// Values over `fle_values.max_value_bytes`: still plaintext.
    too_large: u64 = 0,
    /// Records of other tenants.
    skipped_tenant: u64 = 0,
    /// Of those, values not sealed: a session of that tenant migrates them.
    foreign_plaintext: u64 = 0,
    /// Nodes the session's row policies hide.
    skipped_rls: u64 = 0,
    /// Of those, values not sealed.
    hidden_plaintext: u64 = 0,
    batches: u64 = 0,
    /// SONNY-6692: the graph's dead space was overwritten and checkpointed
    /// (always for a persisted store; an in-memory one writes no files).
    scrubbed: bool = false,
    /// Free pages and dead slab bytes the scrub cleared.
    dead_pages_zeroed: u64 = 0,
    dead_bytes_zeroed: u64 = 0,

    /// Values of the field the run found and left in plaintext.
    pub fn valuesLeft(self: Report) u64 {
        return self.non_string + self.too_large + self.foreign_plaintext + self.hidden_plaintext;
    }

    /// Every value of the field in the graph is sealed, and nothing of the
    /// old values is left in the data directory.
    pub fn complete(self: Report) bool {
        return self.skipped_rls == 0 and self.valuesLeft() == 0 and self.scrubbed;
    }
};

pub const Error = error{ FieldNotEncrypted, MigrationInTransaction, InvalidBatchSize };

/// SONNY-6688 test-only: stop with `error.MigrationInterrupted` after this
/// many batches (0: never), as a crash between batches would. Production
/// code never sets it.
pub var stop_after_batches_for_testing: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

const Kind = enum(u8) { node = 1, edge = 2 };

/// One value of a batch: its record and its envelope (owned).
const Pending = struct {
    kind: Kind,
    id: u64,
    envelope: []u8,
    repair: bool = false,
};

/// Migrate `opts.field_name` of `opts.type_name` in `store`. The caller is
/// an Admin (the procedure gate).
pub fn migrateField(allocator: std.mem.Allocator, store: *graph_store.GraphStore, opts: Options) !Report {
    if (opts.batch_size == 0 or opts.batch_size > max_batch_size) return error.InvalidBatchSize;
    if (txn_undo_log.threadInTxn()) return error.MigrationInTransaction;
    if (std.mem.eql(u8, opts.graph, graph_store.SECURITY_GRAPH_NAME)) return error.InternalGraph;
    if (!fle_integration.fieldRequiresEncryption(opts.type_name, opts.field_name)) return error.FieldNotEncrypted;
    if (graph_store.getGlobalAdapter()) |adapter| {
        if (adapter.config.sync_mode != .sync_each_commit) return error.MigrationNeedsDurableCommits;
    }

    // CANARY: REQ=REQ-AUDIT-FLE-MIGRATE-OWN-GRAPH; FEATURE="FieldLevelEncryption"; ASPECT=OneGraphLocked; STATUS=TESTED; TEST=tests/test_audit_fle_migrate_graph.zig; OWNER=security; UPDATED=2026-12-24
    // The writes below need the graph's own lock: a request holds one graph's.
    if (graph_store.getGlobalAdapter()) |adapter| {
        if (graph_storage_adapter.threadHoldsAnyGraphLock() and !adapter.threadHoldsGraphWriteLock(opts.graph)) return error.GraphLockOrder;
    }
    try refuseOpenTransactions(allocator, store, opts.graph);
    // An open transaction's undo would store its old value, plaintext, again.
    // The statement holds the graph's write lock, so none opens meanwhile.
    try graph_store.refuseIfClaimed(opts.graph);

    // The batches are their own unit of undo: a failure keeps what is done.
    statement_undo.suspendCapture();
    defer statement_undo.resumeCapture();

    var report: Report = .{};
    sealRecords(allocator, store, opts, &report) catch |err| {
        // error-policy: A — `indexFailure` logged it; the caller gets the first error.
        if (report.encrypted + report.repaired > 0) rebuildIndexes(store, opts) catch {};
        return err;
    };
    try rebuildIndexes(store, opts);
    // SONNY-6692: the old values out of the store files and the WAL.
    if (graph_store.getGlobalAdapter()) |adapter| {
        const scrub = try adapter.scrubGraphDeadSpace(opts.graph);
        report.dead_pages_zeroed = scrub.free_pages_zeroed + scrub.orphan_pages_freed;
        report.dead_bytes_zeroed = scrub.slab_bytes_zeroed + scrub.var_slab_bytes_zeroed;
    }
    if (txn_durable_undo.current()) |undo| undo.dropEnded() catch |err| {
        log.err("FLE migrate-encrypt: the records of ended transactions could not be removed from the undo log", &.{ Attr.string("graph", opts.graph), Attr.string("error", @errorName(err)) });
        return error.FleUndoLogNotCleared;
    };
    report.scrubbed = true;
    log.info("FLE migrate-encrypt finished", &.{
        Attr.string("graph", opts.graph),
        Attr.string("type", opts.type_name),
        Attr.string("field", opts.field_name),
        Attr.uint("encrypted", report.encrypted),
        Attr.uint("already_encrypted", report.already_encrypted),
        Attr.uint("repaired", report.repaired),
        Attr.uint("skipped_rls", report.skipped_rls),
        Attr.uint("values_left", report.valuesLeft()),
        Attr.uint("batches", report.batches),
    });
    return report;
}

/// The migration may run for long: an administrator dropped meanwhile does not
/// go on with it.
fn mayGoOn() error{FleMigrationStopped}!void {
    request_check.testPause("fle-batch");
    request_check.asked() catch |err| {
        log.warn("FLE migrate-encrypt stopped: its caller's access ended", &.{Attr.string("error", @errorName(err))});
        return error.FleMigrationStopped;
    };
}

// CANARY: REQ=REQ-AUDIT-FLE-MIGRATE-INDEXES; FEATURE="FieldLevelEncryption"; ASPECT=IndexesRebuiltBeforeComplete; STATUS=TESTED; TEST=tests/test_audit_fle_migrate_graph.zig; OWNER=security; UPDATED=2026-12-24
/// Rebuild the graph's full-text indexes, delete the files of dropped ones,
/// and rebuild every vector index over the field, whatever its label: one on
/// another label of the nodes took the values in while they were plaintext.
fn rebuildIndexes(store: *graph_store.GraphStore, opts: Options) error{ OutOfMemory, FleIndexRebuildFailed }!void {
    fts_index_ops.renewIndexFiles(opts.graph) catch |err| return indexFailure(opts, "full-text", err);
    property_mutation.rebuildAdvancedIndexesOver(store, opts.graph, opts.field_name) catch |err| return indexFailure(opts, "vector", err);
}

fn indexFailure(opts: Options, kind: []const u8, err: anyerror) error{ OutOfMemory, FleIndexRebuildFailed } {
    log.err("FLE migrate-encrypt: an index over the field could not be rebuilt and may hold values it had in plaintext", &.{
        Attr.string("graph", opts.graph),
        Attr.string("field", opts.field_name),
        Attr.string("index_kind", kind),
        Attr.string("error", @errorName(err)),
    });
    return if (err == error.OutOfMemory) error.OutOfMemory else error.FleIndexRebuildFailed;
}

/// Seal and write back every value of the field, batch by batch.
fn sealRecords(allocator: std.mem.Allocator, store: *graph_store.GraphStore, opts: Options, report: *Report) !void {
    var batch: std.ArrayListUnmanaged(Pending) = .empty;
    defer {
        for (batch.items) |p| allocator.free(p.envelope);
        batch.deinit(allocator);
    }
    // Nodes: the ids copied, the writes below change the store.
    const node_ids = blk: {
        const ids = store.getNodesByLabel(opts.graph, opts.type_name) orelse break :blk try allocator.alloc(u64, 0);
        break :blk try allocator.dupe(u64, ids);
    };
    defer allocator.free(node_ids);
    for (node_ids) |id| {
        try collectRecord(allocator, store, .node, id, opts, report, &batch);
        if (batch.items.len >= opts.batch_size) try runBatch(allocator, store, opts, report, &batch);
    }
    const edge_ids = try store.getEdgesByType(allocator, opts.type_name, tenant_visibility.storageTenantFilter(opts.tenant), opts.graph);
    defer allocator.free(edge_ids);
    for (edge_ids) |id| {
        try collectRecord(allocator, store, .edge, id, opts, report, &batch);
        if (batch.items.len >= opts.batch_size) try runBatch(allocator, store, opts, report, &batch);
    }
    if (batch.items.len > 0) try runBatch(allocator, store, opts, report, &batch);
    try mayGoOn();
}

/// Write the batch's envelopes over their values.
fn runBatch(allocator: std.mem.Allocator, store: *graph_store.GraphStore, opts: Options, report: *Report, batch: *std.ArrayListUnmanaged(Pending)) !void {
    defer {
        for (batch.items) |p| allocator.free(p.envelope);
        batch.clearRetainingCapacity();
    }
    try mayGoOn();
    if (graph_store.getGlobalAdapter()) |adapter| adapter.requestScrub(opts.graph);
    for (batch.items) |p| {
        try replaceValue(store, p.kind, p.id, opts.field_name, p.envelope);
        if (p.repair) report.repaired += 1 else report.encrypted += 1;
    }
    report.batches += 1;
    const stop = stop_after_batches_for_testing.load(.acquire);
    if (stop != 0 and report.batches >= stop) return error.MigrationInterrupted;
    if (cancelled()) return error.MigrationCancelled;
}

/// The client canceled the statement or its connection closed.
fn cancelled() bool {
    return read_budget.requestCancelFlags().requestTripped();
}

// CANARY: REQ=REQ-AUDIT-FLE-MIGRATE-OPEN-TXN; FEATURE="FieldLevelEncryption"; ASPECT=OpenTransactionRefused; STATUS=TESTED; TEST=tests/test_audit_fle_migrate_leftovers.zig; OWNER=security; UPDATED=2026-12-24
/// The durable undo log holds the old values of an open transaction's changes
/// until it ends. One that changed `graph` refuses the migration. None can
/// begin to change it later: the request holds the graph's write lock. The
/// records of ended ones, and only those, go at the end (`Log.dropEnded`).
fn refuseOpenTransactions(gpa: std.mem.Allocator, store: *graph_store.GraphStore, graph: []const u8) !void {
    const undo = txn_durable_undo.current() orelse return;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const changes = try undo.openChanges(a);
    // Of a record the transaction itself deleted: that entry names the graph.
    var named: std.AutoHashMapUnmanaged(u64, []const u8) = .empty;
    for (changes) |c| if (c.graph.len > 0) try named.put(a, c.id, c.graph);
    for (changes) |c| {
        const in: ?[]const u8 = if (c.graph.len > 0) c.graph else (switch (c.kind) {
            .node => try store.graphNameOf(a, .node, c.id),
            .edge => try store.graphNameOf(a, .edge, c.id),
        }) orelse named.get(c.id);
        // Deleted by another session: its graph is unknown, its values may be ours.
        if (if (in) |name| std.mem.eql(u8, name, graph) else c.holds_values) return error.MigrationTransactionOpen;
    }
}

/// Write the envelope over the value in one step (kept as it is: the store's
/// write primitive authenticates it).
fn replaceValue(store: *graph_store.GraphStore, kind: Kind, id: u64, field: []const u8, envelope: []const u8) !void {
    switch (kind) {
        .node => try store.setNodeProperty(id, field, .{ .String = envelope }),
        .edge => try store.setEdgeProperty(id, field, .{ .String = envelope }),
    }
}

fn collectRecord(gpa: std.mem.Allocator, store: *graph_store.GraphStore, kind: Kind, id: u64, opts: Options, report: *Report, batch: *std.ArrayListUnmanaged(Pending)) !void {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const allocator = scratch.allocator();
    var edge: graph_store.Edge = undefined;
    var owner: fle_values.Owner = undefined;
    const value = switch (kind) {
        .node => blk: {
            const node = (try store.getNodePtrHydratedChecked(id)) orelse return;
            const carries = for (node.labels) |l| {
                if (std.mem.eql(u8, l, opts.type_name)) break true;
            } else false;
            if (!carries) return;
            const v = node.properties.get(opts.field_name) orelse return;
            report.scanned += 1;
            if (!tenant_visibility.passesTenantFilter(node.*, opts.tenant)) {
                report.skipped_tenant += 1;
                if (v != .Null and !try fle_values.isSealed(allocator, fle_values.nodeOwner(node), opts.field_name, v)) report.foreign_plaintext += 1;
                return;
            }
            if (!match_operations.nodeVisibleUnderSessionRls(allocator, node.*)) {
                report.skipped_rls += 1;
                if (v != .Null and !try fle_values.isSealed(allocator, fle_values.nodeOwner(node), opts.field_name, v)) report.hidden_plaintext += 1;
                return;
            }
            owner = fle_values.nodeOwner(node);
            break :blk v;
        },
        .edge => blk: {
            edge = ((try store.getEdgePtrHydratedChecked(id)) orelse return).*;
            if (!std.mem.eql(u8, edge.label, opts.type_name)) return;
            const v = edge.properties.get(opts.field_name) orelse return;
            report.scanned += 1;
            if (!tenant_visibility.passesTenantFilterEdge(edge, opts.tenant)) {
                report.skipped_tenant += 1;
                if (v != .Null and !try fle_values.isSealed(allocator, fle_values.edgeOwner(&edge), opts.field_name, v)) report.foreign_plaintext += 1;
                return;
            }
            owner = fle_values.edgeOwner(&edge);
            break :blk v;
        },
    };
    if (value == .Null) return;
    if (try fle_values.innerEnvelope(allocator, owner, opts.field_name, value)) |inner| {
        return appendPending(gpa, batch, .{ .kind = kind, .id = id, .envelope = inner, .repair = true });
    }
    // Nothing is written until the batch runs, so the record stays as read.
    const sealed = fle_values.seal(allocator, owner, opts.field_name, value) catch |err| switch (err) {
        error.FleValueNotEncodable, error.FleValueTooLarge => {
            log.warn("FLE migrate-encrypt: a value cannot be sealed and stays plaintext", &.{
                Attr.string("graph", opts.graph),
                Attr.string("record", @tagName(kind)),
                Attr.uint("id", id),
                Attr.string("type", opts.type_name),
                Attr.string("field", opts.field_name),
                Attr.string("reason", if (err == error.FleValueTooLarge) "over 65536 bytes" else "a type that cannot be encoded"),
            });
            if (err == error.FleValueTooLarge) report.too_large += 1 else report.non_string += 1;
            return;
        },
        else => return err,
    };
    const envelope = sealed.owned orelse {
        // Unchanged: sealed already (or the field was unconfigured meanwhile).
        if (!try fle_values.isSealed(allocator, owner, opts.field_name, value)) return error.FieldNotEncrypted;
        report.already_encrypted += 1;
        return;
    };
    try appendPending(gpa, batch, .{ .kind = kind, .id = id, .envelope = @constCast(envelope) });
}

/// `item` with a copy of its envelope that outlives the record's scratch.
fn appendPending(gpa: std.mem.Allocator, batch: *std.ArrayListUnmanaged(Pending), item: Pending) !void {
    var own = item;
    own.envelope = try gpa.dupe(u8, item.envelope);
    errdefer gpa.free(own.envelope);
    try batch.append(gpa, own);
}

// ---------------------------------------------------------------------------
// The journal of older versions
// ---------------------------------------------------------------------------

/// `magic | field_len u16 | field | count u32 | (kind u8 | id u64 |
/// len u32 | envelope)* | crc32 u32`: one batch, whose records are all of one
/// graph, in the order they were written.
pub const journal_file_name = "fle_migration.journal";
const journal_magic = "GFLEMJ1\n";

const Journal = struct {
    field: []const u8,
    entries: []Entry,

    /// Borrows from `raw`.
    fn parse(arena: std.mem.Allocator, raw: []const u8) !Journal {
        if (raw.len < journal_magic.len + 2 + 4 + 4 or !std.mem.eql(u8, raw[0..journal_magic.len], journal_magic)) return error.CorruptFleMigrationJournal;
        const body = raw[0 .. raw.len - 4];
        if (std.mem.readInt(u32, raw[body.len..][0..4], .little) != std.hash.Crc32.hash(body)) return error.CorruptFleMigrationJournal;
        var pos: usize = journal_magic.len;
        const field_len = std.mem.readInt(u16, body[pos..][0..2], .little);
        pos += 2;
        if (body.len - pos < @as(usize, field_len) + 4) return error.CorruptFleMigrationJournal;
        const field = body[pos..][0..field_len];
        pos += field_len;
        const count = std.mem.readInt(u32, body[pos..][0..4], .little);
        pos += 4;
        var entries: std.ArrayListUnmanaged(Entry) = .empty;
        for (0..count) |_| {
            if (body.len - pos < 13) return error.CorruptFleMigrationJournal;
            const kind = std.enums.fromInt(Kind, body[pos]) orelse return error.CorruptFleMigrationJournal;
            const id = std.mem.readInt(u64, body[pos + 1 ..][0..8], .little);
            const len = std.mem.readInt(u32, body[pos + 9 ..][0..4], .little);
            pos += 13;
            if (body.len - pos < len) return error.CorruptFleMigrationJournal;
            try entries.append(arena, .{ .kind = kind, .id = id, .envelope = body[pos..][0..len] });
            pos += len;
        }
        return .{ .field = field, .entries = entries.items };
    }
};

const Entry = struct {
    kind: Kind,
    id: u64,
    envelope: []const u8,
    state: State = .gone,
};

/// What the record of an entry holds now.
const State = enum {
    /// The record was deleted.
    gone,
    /// The entry's envelope: the batch was done with it.
    done,
    /// The value the batch was to replace: it was not there yet.
    waiting,
    /// No value.
    missing,
    /// A value written since.
    newer,
    /// The envelope cannot be opened as this record's.
    undecided,
};

/// Finish the batch that a crash of an older version cut short: a value that
/// was removed and not yet written, and those the batch had not reached, get
/// their envelopes. A value stored since is newer and stays, one the user
/// removed since stays removed as far as that can be told (`removedByBatch`),
/// a deleted record is skipped. The journal goes only when every entry was
/// applied or found obsolete that way; on any error, or an entry that cannot
/// be decided, it is kept and the call fails (the start is refused rather
/// than a value lost). Returns the values written. No journal (or no
/// persisted store): nothing to do.
pub fn recoverJournal(gpa: std.mem.Allocator, store: *graph_store.GraphStore) !usize {
    const adapter = graph_store.getGlobalAdapter() orelse return 0;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try std.fs.path.join(arena, &.{ adapter.data_dir, journal_file_name });
    const raw = std.Io.Dir.cwd().readFileAlloc(std.Io.Threaded.global_single_threaded.io(), path, arena, .limited(1 << 34)) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    const journal = try Journal.parse(arena, raw);
    const entries = journal.entries;

    statement_undo.suspendCapture();
    defer statement_undo.resumeCapture();
    const graph = try graphOf(arena, store, entries);
    var undecided: usize = 0;
    if (graph != null) for (entries) |*e| {
        e.state = try stateOf(gpa, store, journal.field, e.*);
        if (e.state != .undecided) continue;
        undecided += 1;
        log.err("FLE migrate-encrypt: a journaled value cannot be opened as its record's; the journal is kept", &.{ Attr.string("record", @tagName(e.kind)), Attr.uint("id", e.id), Attr.string("field", journal.field) });
    };
    if (undecided > 0) return error.FleMigrationJournalUndecided;
    if (graph) |g| adapter.requestScrub(g);
    var written: usize = 0;
    for (entries, 0..) |e, i| {
        const apply = switch (e.state) {
            .gone, .done => continue,
            .waiting => true,
            .missing => removedByBatch(entries, i),
            .newer => false,
            .undecided => unreachable, // refused above
        };
        // CANARY: REQ=REQ-AUDIT-FLE-RECOVERY-KEEPS-NEWER; FEATURE="FieldLevelEncryption"; ASPECT=JournalRecovery; STATUS=TESTED; TEST=tests/test_sonny6688_fle_migrate_encrypt.zig; OWNER=security; UPDATED=2026-12-24
        if (!apply) {
            log.warn("FLE migrate-encrypt: a value written or removed since its batch stopped stays as it is", &.{ Attr.string("record", @tagName(e.kind)), Attr.uint("id", e.id), Attr.string("field", journal.field) });
            continue;
        }
        if (e.state == .missing) log.warn("FLE migrate-encrypt: a missing value is written back", &.{ Attr.string("record", @tagName(e.kind)), Attr.uint("id", e.id), Attr.string("field", journal.field) });
        try replaceValue(store, e.kind, e.id, journal.field, e.envelope);
        written += 1;
    }
    // Each write committed (fsynced): the journal is no longer needed.
    try removeJournal(adapter.data_dir, path);
    if (written > 0) log.info("FLE migrate-encrypt: finished a batch a crash cut short; run it again to finish the migration", &.{Attr.uint("values", written)});
    return written;
}

/// Was the missing value of entry `i` taken by the batch? It went through the
/// entries in order, writing each before it removed the next: a later entry
/// that is done, or an earlier one still waiting, shows that the user removed
/// this one. Where neither shows it the value is written back.
fn removedByBatch(entries: []const Entry, i: usize) bool {
    for (entries[0..i]) |e| if (e.state == .waiting) return false;
    for (entries[i + 1 ..]) |e| if (e.state == .done) return false;
    return true;
}

/// The graph of the batch, loaded, or null when each of its records was
/// deleted. The journal does not name it: the first record found does. Another
/// graph that cannot be loaded matters only while none was found.
fn graphOf(arena: std.mem.Allocator, store: *graph_store.GraphStore, entries: []const Entry) !?[]const u8 {
    // A graph is loaded at its first use, and its records are not found before.
    const found = try anyGraph(store, entries) orelse blk: {
        store.ensureAllGraphsHydrated();
        break :blk try anyGraph(store, entries);
    };
    const graph = try arena.dupe(u8, found orelse {
        try store.requireAllGraphsHydrated();
        return null;
    });
    try store.requireGraphHydrated(graph);
    return graph;
}

fn anyGraph(store: *graph_store.GraphStore, entries: []const Entry) !?[]const u8 {
    for (entries) |e| switch (e.kind) {
        .node => if (try store.getNodePtrHydratedChecked(e.id)) |n| return n.graph_name,
        .edge => if (try store.getEdgePtrHydratedChecked(e.id)) |r| return r.graph_name,
    };
    return null;
}

fn stateOf(gpa: std.mem.Allocator, store: *graph_store.GraphStore, field: []const u8, e: Entry) !State {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const allocator = scratch.allocator();
    var edge: graph_store.Edge = undefined;
    var owner: fle_values.Owner = undefined;
    const current: ?graph_store.PropertyValue = switch (e.kind) {
        .node => blk: {
            const node = (try store.getNodePtrHydratedChecked(e.id)) orelse return .gone;
            owner = fle_values.nodeOwner(node);
            break :blk node.properties.get(field);
        },
        .edge => blk: {
            edge = ((try store.getEdgePtrHydratedChecked(e.id)) orelse return .gone).*;
            owner = fle_values.edgeOwner(&edge);
            break :blk edge.properties.get(field);
        },
    };
    const value = current orelse graph_store.PropertyValue{ .Null = {} };
    if (value == .String and std.mem.eql(u8, value.String, e.envelope)) return .done;
    const holds = (try fle_values.envelopeHolds(allocator, owner, field, e.envelope, value)) orelse return .undecided;
    if (value == .Null) return .missing;
    // Still in plaintext, or still sealed twice.
    if (holds or (try fle_values.innerEnvelope(allocator, owner, field, value)) != null) return .waiting;
    return .newer;
}

fn removeJournal(dir_path: []const u8, path: []const u8) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    try std.Io.Dir.cwd().deleteFile(io, path);
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    try (std.Io.File{ .handle = dir.handle, .flags = .{ .nonblocking = false } }).sync(io);
}

/// At server start, after the store opened: `recoverJournal`.
pub fn recoverAtStartup(allocator: std.mem.Allocator, store: *graph_store.GraphStore) !void {
    _ = try recoverJournal(allocator, store);
}
