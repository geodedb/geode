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
//!     labels and relationships of the type, in one graph (the procedure's
//!     graph argument, `default` without one; never an internal graph, and
//!     only one the caller may bind). A node with two labels that configure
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
//!   * Not left on disk: graph-storage keeps a replaced value's bytes in
//!     the tombstoned slot it moves out of (the undo needs them), so a plain
//!     overwrite left the plaintext in `props.store`. Each value is removed
//!     first (the record's property blob is rewritten in place, shrunk, the
//!     freed bytes zeroed) and then set to its envelope. A value too large
//!     for a property page (spilled to the var store, over a page) keeps
//!     its old pages' bytes until they are reused (docs/FIELD_LEVEL_ENCRYPTION.md).
//!   * Batched: `batch_size` records per batch, each batch journaled ahead
//!     (below). Every write is a durable commit (the WAL is fsynced at each
//!     commit; a store in the opt-in deferred WAL mode is refused,
//!     `MigrationNeedsDurableCommits`). The rewritten pages, and the
//!     truncation of the WAL that still holds the old values, reach the
//!     store files at the next checkpoint (the periodic one, or at
//!     shutdown): the procedure runs under the request's graph lock, which a
//!     checkpoint takes, so it does not checkpoint itself.
//!   * Crash-safe: before a batch changes anything, its envelopes are
//!     written to `<data dir>/fle_migration.journal` (fsynced; it holds
//!     envelopes and record ids, no plaintext) and the journal is removed
//!     once the batch's writes have committed. A crash between a value's removal and
//!     its write is repaired from the journal at the next server start
//!     (`recoverAtStartup`) or the next run.
//!   * Indexes: a full-text or vector index on another label of a migrated
//!     node that held the old value is rebuilt after the statement.
//!   * Resumable: a value already sealed is recognized (authenticated, not
//!     by shape) and skipped, so a run cut short is finished by running it
//!     again, and running it twice changes nothing. The writes are not part
//!     of the statement's undo: a failure part way keeps the batches done.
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
const fle_integration = @import("../fle_integration.zig");
const fle_values = @import("../fle_values.zig");
const property_mutation = @import("property_mutation.zig");
const tenant_visibility = @import("tenant_visibility.zig");
const match_operations = @import("match_operations.zig");
const statement_undo = @import("../statement_undo.zig");
const txn_undo_log = @import("../txn_undo_log.zig");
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

/// SONNY-6688 test-only: the next value replaced stops with
/// `error.MigrationInterrupted` after its removal and before its write, as
/// a crash there would (the journal is left for `recoverJournal`).
/// Production code never sets it.
pub var crash_between_remove_and_write_for_testing: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

const Kind = enum(u8) { node = 1, edge = 2 };

/// One value of a batch: its record and its envelope (owned).
const Pending = struct {
    kind: Kind,
    id: u64,
    envelope: []u8,
    repair: bool = false,
};

pub const journal_file_name = "fle_migration.journal";
const journal_magic = "GFLEMJ1\n";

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

    // An open transaction's undo would store its old value, plaintext, again.
    // The statement holds the graph's write lock, so none opens meanwhile.
    try graph_store.refuseIfClaimed(opts.graph);

    // The batches are their own unit of undo: a failure keeps what is done.
    statement_undo.suspendCapture();
    defer statement_undo.resumeCapture();

    // A batch a crash cut short is finished first.
    _ = try recoverJournal(allocator, store);

    var report: Report = .{};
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
        try collectRecord(allocator, store, .node, id, opts, &report, &batch);
        if (batch.items.len >= opts.batch_size) try runBatch(allocator, store, opts, &report, &batch);
    }
    const edge_ids = try store.getEdgesByType(allocator, opts.type_name, tenant_visibility.storageTenantFilter(opts.tenant), opts.graph);
    defer allocator.free(edge_ids);
    for (edge_ids) |id| {
        try collectRecord(allocator, store, .edge, id, opts, &report, &batch);
        if (batch.items.len >= opts.batch_size) try runBatch(allocator, store, opts, &report, &batch);
    }
    if (batch.items.len > 0) try runBatch(allocator, store, opts, &report, &batch);
    // SONNY-6692: the old values out of the store files and the WAL.
    if (graph_store.getGlobalAdapter()) |adapter| {
        const scrub = try adapter.scrubGraphDeadSpace(opts.graph);
        report.dead_pages_zeroed = scrub.free_pages_zeroed + scrub.orphan_pages_freed;
        report.dead_bytes_zeroed = scrub.slab_bytes_zeroed + scrub.var_slab_bytes_zeroed;
    }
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

/// Write the batch's envelopes ahead, scrub and replace each value, then
/// checkpoint and drop the journal.
fn runBatch(allocator: std.mem.Allocator, store: *graph_store.GraphStore, opts: Options, report: *Report, batch: *std.ArrayListUnmanaged(Pending)) !void {
    defer {
        for (batch.items) |p| allocator.free(p.envelope);
        batch.clearRetainingCapacity();
    }
    const data_dir: ?[]const u8 = if (graph_store.getGlobalAdapter()) |a| a.data_dir else null;
    if (data_dir) |dir| try writeJournal(allocator, dir, opts.field_name, batch.items);
    for (batch.items) |p| {
        try replaceValue(store, p.kind, p.id, opts.field_name, p.envelope);
        if (p.repair) report.repaired += 1 else report.encrypted += 1;
        if (p.kind == .node) try property_mutation.queueIndexRebuildsForSealed(store, p.id, opts.field_name);
    }
    // Each write committed (fsynced): the journal is no longer needed.
    if (data_dir) |dir| try removeJournal(allocator, dir);
    report.batches += 1;
    const stop = stop_after_batches_for_testing.load(.acquire);
    if (stop != 0 and report.batches >= stop) return error.MigrationInterrupted;
}

/// Remove the value (the record's property blob is rewritten in place,
/// shrunk, so the old bytes are overwritten or zeroed) and write the
/// envelope (kept as it is: the store's write primitive authenticates it).
fn replaceValue(store: *graph_store.GraphStore, kind: Kind, id: u64, field: []const u8, envelope: []const u8) !void {
    switch (kind) {
        .node => store.removeNodeProperty(id, field),
        .edge => store.removeEdgeProperty(id, field),
    }
    if (crash_between_remove_and_write_for_testing.swap(false, .acq_rel)) return error.MigrationInterrupted;
    switch (kind) {
        .node => try store.setNodeProperty(id, field, .{ .String = envelope }),
        .edge => try store.setEdgeProperty(id, field, .{ .String = envelope }),
    }
}

fn collectRecord(allocator: std.mem.Allocator, store: *graph_store.GraphStore, kind: Kind, id: u64, opts: Options, report: *Report, batch: *std.ArrayListUnmanaged(Pending)) !void {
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
        errdefer allocator.free(inner);
        return batch.append(allocator, .{ .kind = kind, .id = id, .envelope = inner, .repair = true });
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
    errdefer allocator.free(envelope);
    try batch.append(allocator, .{ .kind = kind, .id = id, .envelope = @constCast(envelope) });
}

// ---------------------------------------------------------------------------
// The journal
// ---------------------------------------------------------------------------

fn journalPath(allocator: std.mem.Allocator, dir: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ dir, journal_file_name });
}

/// `magic | field_len u16 | field | count u32 | (kind u8 | id u64 |
/// len u32 | envelope)* | crc32 u32`, written to a temporary file, fsynced,
/// renamed into place and the directory fsynced.
fn writeJournal(allocator: std.mem.Allocator, dir: []const u8, field: []const u8, items: []const Pending) !void {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(allocator);
    var w8: [8]u8 = undefined;
    try buf.appendSlice(allocator, journal_magic);
    std.mem.writeInt(u16, w8[0..2], @intCast(field.len), .little);
    try buf.appendSlice(allocator, w8[0..2]);
    try buf.appendSlice(allocator, field);
    std.mem.writeInt(u32, w8[0..4], @intCast(items.len), .little);
    try buf.appendSlice(allocator, w8[0..4]);
    for (items) |p| {
        try buf.append(allocator, @intFromEnum(p.kind));
        std.mem.writeInt(u64, &w8, p.id, .little);
        try buf.appendSlice(allocator, &w8);
        std.mem.writeInt(u32, w8[0..4], @intCast(p.envelope.len), .little);
        try buf.appendSlice(allocator, w8[0..4]);
        try buf.appendSlice(allocator, p.envelope);
    }
    std.mem.writeInt(u32, w8[0..4], std.hash.Crc32.hash(buf.items), .little);
    try buf.appendSlice(allocator, w8[0..4]);

    const io = std.Io.Threaded.global_single_threaded.io();
    const path = try journalPath(allocator, dir);
    defer allocator.free(path);
    const tmp = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
    defer allocator.free(tmp);
    {
        const f = try std.Io.Dir.cwd().createFile(io, tmp, .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, buf.items);
        try f.sync(io);
    }
    try std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), path, io);
    try syncDir(dir);
}

fn removeJournal(allocator: std.mem.Allocator, dir: []const u8) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = try journalPath(allocator, dir);
    defer allocator.free(path);
    std.Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    try syncDir(dir);
}

fn syncDir(dir_path: []const u8) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    try (std.Io.File{ .handle = dir.handle, .flags = .{ .nonblocking = false } }).sync(io);
}

/// Finish the batch a crash cut short: every journaled record whose field
/// is missing (removed, not yet rewritten) or not its envelope gets the
/// envelope; then the journal goes. Returns the values rewritten. No
/// journal (or no persisted store): nothing to do. A journal that does not
/// parse is an error (the start is refused rather than a value lost).
pub fn recoverJournal(allocator: std.mem.Allocator, store: *graph_store.GraphStore) !usize {
    const adapter = graph_store.getGlobalAdapter() orelse return 0;
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = try journalPath(allocator, adapter.data_dir);
    defer allocator.free(path);
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 34)) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer allocator.free(raw);
    if (raw.len < journal_magic.len + 2 + 4 + 4 or !std.mem.eql(u8, raw[0..journal_magic.len], journal_magic)) return error.CorruptFleMigrationJournal;
    if (std.mem.readInt(u32, raw[raw.len - 4 ..][0..4], .little) != std.hash.Crc32.hash(raw[0 .. raw.len - 4])) return error.CorruptFleMigrationJournal;
    const body = raw[0 .. raw.len - 4];
    var pos: usize = journal_magic.len;
    const field_len = std.mem.readInt(u16, body[pos..][0..2], .little);
    pos += 2;
    if (body.len - pos < field_len + 4) return error.CorruptFleMigrationJournal;
    const field = body[pos..][0..field_len];
    pos += field_len;
    const count = std.mem.readInt(u32, body[pos..][0..4], .little);
    pos += 4;

    statement_undo.suspendCapture();
    defer statement_undo.resumeCapture();
    var rewritten: usize = 0;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        if (body.len - pos < 13) return error.CorruptFleMigrationJournal;
        const kind = std.enums.fromInt(Kind, body[pos]) orelse return error.CorruptFleMigrationJournal;
        const id = std.mem.readInt(u64, body[pos + 1 ..][0..8], .little);
        const len = std.mem.readInt(u32, body[pos + 9 ..][0..4], .little);
        pos += 13;
        if (body.len - pos < len) return error.CorruptFleMigrationJournal;
        const envelope = body[pos..][0..len];
        pos += len;
        const current: ?graph_store.PropertyValue = switch (kind) {
            .node => try store.getNodePropertyOrError(id, field),
            .edge => if (try store.getEdgePtrHydratedChecked(id)) |e| e.properties.get(field) else continue,
        };
        // Recovery runs before any write after the crash (at server start,
        // or first in the next run), so the field is the envelope (done),
        // missing (removed, not rewritten) or the old value (not reached).
        if (current) |v| {
            if (v == .String and std.mem.eql(u8, v.String, envelope)) continue;
        }
        if (current == null) {
            switch (kind) {
                .node => try store.setNodeProperty(id, field, .{ .String = envelope }),
                .edge => try store.setEdgeProperty(id, field, .{ .String = envelope }),
            }
        } else {
            try replaceValue(store, kind, id, field, envelope);
        }
        rewritten += 1;
    }
    // Each write committed (fsynced; checkpointing here could wait on the
    // request's own graph lock).
    try removeJournal(allocator, adapter.data_dir);
    if (rewritten > 0) log.info("FLE migrate-encrypt: finished a batch a crash cut short", &.{Attr.uint("values", rewritten)});
    return rewritten;
}

/// At server start, after the store opened: `recoverJournal`.
pub fn recoverAtStartup(allocator: std.mem.Allocator, store: *graph_store.GraphStore) !void {
    _ = try recoverJournal(allocator, store);
}
