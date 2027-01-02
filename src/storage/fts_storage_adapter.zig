// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros
//
// CANARY: REQ=REQ-STORAGE-FTS-ADAPTER-001; FEATURE="FTS storage adapter"; ASPECT=Wrapper; STATUS=TESTED; OWNER=core; UPDATED=2026-05-30
//
//! geode-shaped wrapper around the external `fts-storage` library.
//!
//! This file is a pure storage seam: it imports ONLY `std` and the
//! `fts_storage_lib` external module. It deliberately pulls in NO geode
//! internals (no graph_store, no tokenizer, no otel) so it stays cheap to
//! compile and test in isolation via the dedicated `test-fts-storage-adapter`
//! build step. Geode-specific glue (tokenization, node scanning, GQL dispatch)
//! lives in a later layer that consumes this adapter.
//!
//! ## Model
//!
//! - A registry of per-named-index `fts.Engine` instances, each rooted at
//!   `{base_dir}/<name>` where `base_dir` is `{graph_dir}/fts` supplied by the
//!   caller (a later task wires the per-graph fts directory). The adapter owns
//!   the per-index child directories but NOT `base_dir` itself — the caller
//!   opened `base_dir` and must close it AFTER `deinit`.
//! - `doc_id == node_id` (u64) — identity mapping, no translation table.
//!
//! ## Locking (GAP-0278 tiers)
//!
//! - `mu` is a brief registry mutex. It guards the `indexes` map AND every
//!   `IndexEngine.refs` in-flight reference count: acquire, look up / insert /
//!   remove / count, release. It is NEVER held across index or search I/O
//!   (the quiescence wait in `dropIndex` uses `drained.waitUncancelable`,
//!   which releases `mu` while blocked).
//! - Each `IndexEngine.write_mu` is a leaf-level mutex that serializes WRITES
//!   to that one engine, honoring the fts-storage single-writer contract.
//! - Searches do NOT take `write_mu`; multiple concurrent searches against
//!   the same engine are allowed, and the library's internal shared rw-lock
//!   covers reader/writer overlap while the engine is ALIVE. Engine LIFETIME
//!   is NOT covered by that rw-lock — `fts.Engine.deinit` does not take it
//!   and explicitly delegates its quiescence contract to the caller — so
//!   every reader AND writer path pins the engine with an in-flight
//!   reference (`requireIndex` / paired `releaseIndex`), and `dropIndex`
//!   tears an engine down only after its refcount drains to zero. Each
//!   `TermIterator` is fully drained and deinited before returning, so
//!   writers are never starved by a leaked reader.
//! - Lock/wait ordering: `write_mu` is acquired only while holding no other
//!   adapter lock; `releaseIndex` acquires `mu` only after `write_mu` was
//!   released (defer order in the write paths); `dropIndex` never waits for
//!   quiescence while holding `mu` (the condition wait releases it) or
//!   `write_mu` (never taken there at all).
//! - Same-name `createIndex` racing a DRAINING `dropIndex`'s `deleteTree`
//!   (i.e. one thread recreating `name` while another is still inside the
//!   post-quiescence teardown/delete for the SAME name) is only safe because
//!   ALL production callers that invoke `dropIndex` then `createIndex` for
//!   the same name back-to-back — `DROP INDEX` followed by a later
//!   `CREATE INDEX` DDL statement, and `CALL geode.fts.rebuild`'s internal
//!   drop→create — are themselves serialized by the per-graph exclusive
//!   write lock (each is a "mutating" GQL statement; see
//!   `src/execution/procedure_access.zig` classification and
//!   `docs/GQL_AUTH_DDL.md`). That serialization is what guarantees no two
//!   drop→create sequences for the SAME index name ever interleave today. A
//!   future caller that invokes `dropIndex`/`createIndex` directly — outside
//!   statement execution, bypassing that per-graph lock — would reintroduce
//!   the race.
//! - `rebuilds` (Task 3, geode-vectorization-and-reranking): a SEPARATE small
//!   registry, also guarded by `mu`, that lets `CALL geode.fts.rebuild`
//!   queue concurrent writers across its drop→create→backfill window instead
//!   of either erroring on a momentarily-absent engine or double-indexing
//!   past the backfill snapshot. See the `rebuilds` field doc comment for
//!   the full model, including a documented narrow-race residual.

const std = @import("std");
const poll_lock = @import("poll_lock.zig");
const builtin = @import("builtin");
const fts = @import("fts_storage_lib");

/// A single search result. `node_id == doc_id` by construction.
pub const Hit = struct {
    node_id: u64,
    score: f32,
};

/// A search result carrying the term's token-positions inside the document.
/// Positions are the raw-stream token ordinals supplied at index time (the
/// fts-storage positional contract — see the lib's `TermIterator.Match`).
/// `positions` is owned by the caller (duped out of the iterator, which only
/// lends its slice until the next `next()`); free each entry's positions and
/// the outer slice — or use `freePositionalHits`.
pub const PositionalHit = struct {
    node_id: u64,
    score: f32,
    positions: []u32,
};

/// Free a slice returned by `searchPositions`.
pub fn freePositionalHits(allocator: std.mem.Allocator, hits: []PositionalHit) void {
    for (hits) |h| allocator.free(h.positions);
    if (hits.len > 0) allocator.free(hits);
}

pub const Error = error{
    IndexExists,
    IndexNotFound,
    /// Task 3 (geode-vectorization-and-reranking): `beginRebuild` was called
    /// for an index name that is already mid-rebuild (a prior `beginRebuild`
    /// has not yet been paired with `endRebuild`).
    RebuildInProgress,
    /// ST-2: the index's segments are encrypted and no key was given.
    FulltextIndexEncrypted,
    /// ST-2: the index's segments are encrypted under another key.
    FulltextIndexKeyMismatch,
    /// I-3: a segment of the index could not be read; `dropIndex` and
    /// `createIndex` (a rebuild) make it whole again.
    FulltextIndexDamaged,
    /// The name is no plain directory name (index names are identifiers).
    InvalidIndexName,
};

// CANARY: REQ=REQ-AUDIT-ST2-FTS-TDE; FEATURE="TDEFileLevelEncryption"; ASPECT=FulltextSegmentsEncrypted; STATUS=TESTED; TEST=tests/test_audit_storage_hardening.zig; OWNER=security; UPDATED=2026-12-22
/// ST-2: the key full-text segments are encrypted under (AES-256-GCM, by the
/// library) and a value derived beside it that identifies the key without
/// revealing it.
pub const SegmentKey = struct { key: [32]u8, check: [32]u8 };

// CANARY: REQ=REQ-AUDIT-FTS-INDEX-KEY; FEATURE="TDEFileLevelEncryption"; ASPECT=KeyPerFulltextIndex; STATUS=TESTED; TEST=tests/test_fts_storage_adapter.zig; OWNER=security; UPDATED=2026-12-22
/// Where the `SegmentKey` of each index of the graph comes from: one key per
/// index name, so a segment moved to another index does not decrypt there
/// (the library binds a segment to nothing but its key). `derive` is the
/// caller's, from the at-rest key.
pub const SegmentKeys = struct {
    at_rest_key: [32]u8,
    graph_uuid: [16]u8,
    derive: *const fn (keys: *const SegmentKeys, index_name: []const u8) anyerror!SegmentKey,
};

/// ST-2: what an index opened under a `SegmentKey` still has in plaintext.
pub const PlaintextExposure = enum {
    /// The library does not encrypt `wal/fts.wal`.
    wal,
    /// An index written without a key: its segments are plaintext too.
    segments_and_wal,
};
pub const ExposureHook = *const fn (base_path: []const u8, index_name: []const u8, exposure: PlaintextExposure) void;

/// Present in the directory of an index whose segments are encrypted: magic,
/// then `SegmentKey.check`. The library renames a segment it cannot decrypt
/// to `seg_<id>.corrupt` and goes on without it, so the engine is opened with
/// the key only when this file names that key.
const key_marker_name = "geode.key-check";
const key_marker_tmp = "geode.key-check.tmp";
const key_marker_magic = "GFTSKEY1";

pub const FtsStorageAdapter = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// `{graph_dir}/fts`. Owned by the caller — do NOT close in `deinit`.
    base_dir: std.Io.Dir,
    /// Owned copy of the base dir path, retained for diagnostics / future
    /// path-building needs. Child dirs are created base_dir-relative.
    base_path: []const u8,
    /// Registry of name -> engine wrapper. Guarded by `mu`.
    indexes: std.StringHashMapUnmanaged(*IndexEngine) = .{},
    /// Registry-lookup mutex (brief; never held across I/O). This Zig 0.16
    /// toolchain exposes the Io-integrated `std.Io.Mutex` (lock/unlock take the
    /// `io`) rather than `std.Thread.Mutex`; we use it so the scheduler can see
    /// contention. Stored `self.io` is passed to every lock/unlock.
    mu: std.Io.Mutex = .init,
    /// Held while an index is created or opened, before `mu`: opening one
    /// flushes, and a backup copies the files with none being opened.
    open_mu: std.Io.Mutex = .init,
    /// Paired with `mu`: `dropIndex` waits on this until the target engine's
    /// `refs` drains to zero; `releaseIndex` broadcasts when the last
    /// reference on a dropped engine goes away. Shared adapter-wide (drops
    /// are rare), hence broadcast rather than signal — a single wake could
    /// otherwise land on a dropper waiting for a DIFFERENT engine and be
    /// swallowed by its predicate re-check.
    drained: std.Io.Condition = .init,

    /// Task 3 (geode-vectorization-and-reranking): rebuild-state registry,
    /// keyed by index name. An entry is present while `CALL geode.fts.rebuild`
    /// is mid-flight for that name (between `beginRebuild` and `endRebuild`),
    /// absent otherwise. Guarded by `mu`, same as `indexes` — the two maps
    /// are keyed identically (index name) but are otherwise independent:
    /// `rebuilds` survives the ENGINE's absence (it exists precisely across
    /// the drop→create gap where `indexes` has no entry for the name).
    ///
    /// The value is the deduped set of node ids a concurrent writer observed
    /// via `noteWriteDuringRebuild` during the window, instead of writing
    /// them into the (possibly absent, mid drop→create) engine.
    /// `noteWriteDuringRebuild` is called from
    /// `fts_index_ops.maintainFulltextOnWrite`'s per-node write hook BEFORE
    /// it would otherwise call `indexNode`/`deleteNode` — the caller MUST
    /// skip that write on a `true` return. The rebuild's backfill phase does
    /// NOT consult this map (it re-reads current store state directly);
    /// only the POST-backfill drain in `fts_index_ops.rebuildFulltextIndex`
    /// does, via `endRebuild`, reindexing every pending id NOT already
    /// covered by the backfill snapshot with a plain `.create`-style write —
    /// NEVER delete-then-reindex (fts-storage tombstones are permanent per
    /// doc_id, so a stray delete on a doc_id backfill just wrote would
    /// permanently hide it). A node deleted mid-rebuild whose id ends up
    /// pending is still handled correctly with no special casing: the
    /// drain's write reads the store fresh and naturally no-ops for a node
    /// that no longer exists.
    ///
    /// KNOWN RESIDUAL (narrow TOCTOU, accepted): `noteWriteDuringRebuild`'s
    /// check and the write's own `indexNode`/`deleteNode` call (which
    /// separately pins the engine via `requireIndex`) are two SEPARATE `mu`
    /// critical sections, not one atomic operation — a write whose
    /// pre-check observed "not rebuilding" can still lose a race against
    /// `beginRebuild` immediately followed by `dropIndex`'s registry
    /// removal, landing `Error.IndexNotFound`. As of the 2026-08-29
    /// rebuild-race hardening round (review Finding 1), this IS
    /// caught+logged-at-debug by EVERY write-hook caller in
    /// `fts_index_ops.maintainFulltextOnWrite` — delete AND create/update
    /// legs alike (`fts_index_ops.zig`); previously the create/update leg
    /// had a bare `try` and would propagate the error instead of absorbing
    /// it, which is what made this residual observable as flaky/crashing
    /// racer-thread failures in `tests/test_fts_rebuild.zig`. This window is
    /// bounded by the CPU-only gap between `beginRebuild` and `dropIndex`'s
    /// `fetchRemove` (a couple of statements, no I/O) — NOT by `dropIndex`'s
    /// teardown I/O or the backfill duration, which is what this queue
    /// closes (the dominant, I/O-bound share of the window). Closing the
    /// residual fully would require folding "check rebuilding" and "pin the
    /// engine" into one `mu` critical section shared by every write caller —
    /// but `indexNode`/`deleteNode` are ALSO called directly by the
    /// backfill loop itself (the rebuild's own authoritative writer, which
    /// must NEVER be queued); gating at that shared low level with no
    /// caller-identity signal would silently break backfill instead of
    /// closing the residual. Accepted for now, same posture as the other
    /// documented residuals in this codebase (see CLAUDE.md Known
    /// Limitations).
    rebuilds: std.StringHashMapUnmanaged(std.AutoHashMapUnmanaged(u64, void)) = .{},

    /// SONNY-6368: the rebuilding indexes (keys of `rebuilds`) that must be
    /// rebuilt again once the running pass's backfill is done, because
    /// something changed the store under that backfill in a way the pending
    /// set cannot carry: an undo, whose repair would rebuild the index and
    /// is refused while a rebuild runs (`requestRebuildAgain`). The running
    /// rebuild takes the request with its pass (`finishRebuildPass`) and
    /// starts over from the store. Guarded by `mu`; keys owned.
    rebuild_again: std.StringHashMapUnmanaged(void) = .{},

    /// ST-2: set right after `init`, before any index is opened.
    segment_keys: ?SegmentKeys = null,
    /// The indexes found damaged (keys owned), so that not each search and
    /// each write reads the index again. Under `open_mu`.
    damaged: std.StringHashMapUnmanaged(void) = .{},
    exposure_hook: ?ExposureHook = null,

    pub const IndexEngine = struct {
        engine: *fts.Engine,
        /// What `engine` borrows as its key; zero without one.
        segment_key: [32]u8 = @splat(0),
        /// `{base_dir}/<name>`. Opened by the adapter; closed in `deinit`.
        dir: std.Io.Dir,
        /// Owned copy of the index name.
        name: []u8,
        /// Serializes writes to THIS engine (single-writer lib contract).
        write_mu: std.Io.Mutex = .init,
        /// Segment-order guard (Task 13, cluster FTS symmetry): the library's
        /// segment writer DELTA-ENCODES each term's posting doc_ids at flush
        /// time assuming they were appended in ASCENDING order — a smaller
        /// doc_id after a larger one in the same memtable integer-overflows
        /// `doc_id - last_doc_id` (fts-storage src/segment.zig:327). Executor
        /// writes use monotonically-increasing time-based node ids, so this
        /// never fired pre-cluster; raft-apply writes use the GNC2 id band
        /// (~2^40, BELOW the ~2^57 time-based floor), so interleaving the two
        /// produces descending ids. The adapter tracks the largest doc_id
        /// indexed into the CURRENT memtable and force-flushes (sealing the
        /// in-order memtable into a segment) before indexing a smaller id.
        /// Per-segment delta decoding makes overlapping id ranges ACROSS
        /// segments fine. Guarded by `write_mu`; conservative-high after an
        /// engine-internal auto-flush (worst case: one redundant no-op flush).
        max_doc_id_since_flush: u64 = 0,
        /// In-flight reference count, guarded by the ADAPTER's `mu` (never by
        /// `write_mu`). `requireIndex` increments it under `mu` before handing
        /// this pointer out; `releaseIndex` decrements it under `mu` after the
        /// operation fully completes (deferred AFTER the `write_mu` unlock in
        /// write paths, and after iterator teardown in search paths).
        /// `dropIndex` tears the engine down only once this drains to zero, so
        /// a pinned `IndexEngine` — including `engine`, `dir`, `name`, and the
        /// memory `write_mu` itself lives in — is guaranteed alive for the
        /// whole operation (REQ-FTS-DROP-WRITER-RACE-001).
        refs: u32 = 0,
        /// Set true by `dropIndex` (atomic store, inside its `mu` critical
        /// section) the moment the index is removed from the registry — i.e.
        /// BEFORE teardown, while the engine is still alive. Write paths
        /// (`indexNode`, `indexNodeBatch`, `deleteNode`, `flush`) load it
        /// immediately after acquiring `write_mu` and bail with
        /// `Error.IndexNotFound`. That check is a SEMANTIC refusal (don't
        /// apply a write to an index whose on-disk tree is about to be
        /// deleted), NOT the memory-safety mechanism — lifetime is guaranteed
        /// by `refs` above. Atomic because it is written under `mu` but read
        /// under `write_mu`; no single lock covers both sides. Searches
        /// deliberately skip the check: a search that pinned the engine before
        /// the drop simply completes against the still-alive engine (benign:
        /// results for a just-dropped index).
        dropped: std.atomic.Value(bool) = .init(false),
    };

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        base_dir: std.Io.Dir,
        base_path: []const u8,
    ) !*FtsStorageAdapter {
        const self = try allocator.create(FtsStorageAdapter);
        errdefer allocator.destroy(self);

        const path_copy = try allocator.dupe(u8, base_path);
        errdefer allocator.free(path_copy);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .base_dir = base_dir,
            .base_path = path_copy,
            .indexes = .{},
            .mu = .init,
            .drained = .init,
        };
        return self;
    }

    /// Flush + tear down every engine, close each index dir, free names and the
    /// registry map and base_path, then destroy self. Does NOT close base_dir
    /// (caller owns it and must close it after this returns). Shutdown-time
    /// quiescence is the CALLER's contract (no in-flight adapter operations may
    /// exist when this runs) — `refs` is not consulted here.
    pub fn deinit(self: *FtsStorageAdapter) void {
        var it = self.indexes.iterator();
        while (it.next()) |entry| {
            const ie = entry.value_ptr.*;
            // error-policy: A — best-effort durability: fts.Engine.deinit does
            // NOT flush, so we flush here before tearing the engine down.
            // Swallow errors — deinit must not fail, and a flush failure on
            // shutdown leaves the WAL as the recovery source of truth.
            ie.engine.flush() catch {};
            ie.engine.deinit();
            ie.dir.close(self.io);
            self.freeIndexEngine(ie);
        }
        var dit = self.damaged.keyIterator();
        while (dit.next()) |k| self.allocator.free(k.*);
        self.damaged.deinit(self.allocator);
        self.indexes.deinit(self.allocator);

        // Defensive: a rebuild should always have paired begin/end by the
        // time shutdown runs (no in-flight adapter operations may exist per
        // this function's contract), but free any leftover entries rather
        // than leak.
        var rit = self.rebuilds.iterator();
        while (rit.next()) |entry| {
            entry.value_ptr.deinit(self.allocator);
            self.allocator.free(entry.key_ptr.*);
        }
        self.rebuilds.deinit(self.allocator);
        var ait = self.rebuild_again.keyIterator();
        while (ait.next()) |k| self.allocator.free(k.*);
        self.rebuild_again.deinit(self.allocator);

        if (self.segment_keys) |*k| std.crypto.secureZero(u8, &k.at_rest_key);
        self.allocator.free(self.base_path);
        self.allocator.destroy(self);
    }

    fn freeIndexEngine(self: *FtsStorageAdapter, ie: *IndexEngine) void {
        std.crypto.secureZero(u8, &ie.segment_key);
        self.allocator.free(ie.name);
        self.allocator.destroy(ie);
    }

    // CANARY: REQ=REQ-AUDIT-FTS-DAMAGE; FEATURE="FullText"; ASPECT=DamagedSegmentRefused; STATUS=TESTED; TEST=tests/test_fts_storage_adapter.zig; OWNER=fts; UPDATED=2026-12-22
    /// I-3: whether the library left out a segment it could not read. It
    /// renames an encrypted one to `seg_<id>.corrupt`, logs that and goes on;
    /// the manifest names the segment until the next flush.
    fn segmentsMissing(self: *FtsStorageAdapter, engine: *fts.Engine, dir: std.Io.Dir) !bool {
        if (engine.segments.items.len != engine.current_manifest.segments.items.len) return true;
        var segments = dir.openDir(self.io, "segments", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        defer segments.close(self.io);
        var it = segments.iterate();
        while (try it.next(self.io)) |entry| {
            if (std.mem.endsWith(u8, entry.name, ".corrupt")) return true;
        }
        return false;
    }

    fn noteDamaged(self: *FtsStorageAdapter, name: []const u8) void {
        if (self.damaged.contains(name)) return;
        const key = self.allocator.dupe(u8, name) catch return;
        self.damaged.put(self.allocator, key, {}) catch self.allocator.free(key);
    }

    /// ST-2: whether the segments of the index in `dir` are, or for an empty
    /// directory from now on will be, encrypted under `key`.
    fn segmentsEncrypted(self: *FtsStorageAdapter, dir: std.Io.Dir, key: ?*const SegmentKey) !bool {
        var buf: [key_marker_magic.len + 32 + 1]u8 = undefined;
        const marker: ?[]const u8 = dir.readFile(self.io, key_marker_name, &buf) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (marker) |m| {
            const k = key orelse return Error.FulltextIndexEncrypted;
            if (m.len != key_marker_magic.len + 32 or
                !std.mem.eql(u8, m[0..key_marker_magic.len], key_marker_magic) or
                !std.mem.eql(u8, m[key_marker_magic.len..], &k.check)) return Error.FulltextIndexKeyMismatch;
            return true;
        }
        const k = key orelse return false;
        // Anything but a cut-short marker write: an index from before ST-2.
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (!std.mem.eql(u8, entry.name, key_marker_tmp)) return false;
        }
        {
            const f = try dir.createFile(self.io, key_marker_tmp, .{ .permissions = filePermissions() });
            defer f.close(self.io);
            try f.writeStreamingAll(self.io, key_marker_magic ++ "");
            try f.writeStreamingAll(self.io, &k.check);
            try f.sync(self.io);
        }
        try dir.rename(key_marker_tmp, dir, key_marker_name, self.io);
        if (comptime builtin.os.tag == .linux) {
            if (std.os.linux.errno(std.os.linux.fsync(dir.handle)) != .SUCCESS) return error.InputOutput;
        }
        return true;
    }

    fn filePermissions() std.Io.File.Permissions {
        return if (comptime builtin.os.tag == .windows) .default_file else .fromMode(0o600);
    }

    /// Create-vs-open intent for `openOrCreate`. `create` requires the on-disk
    /// index dir to NOT already exist; `open` requires it to already exist.
    /// This makes the two public entry points clean complements across adapter
    /// restarts: the on-disk dir is the source of truth, not just the in-memory
    /// registry (a fresh adapter's registry is empty even when an index is
    /// durably present on disk).
    const Intent = enum { create, open };

    /// True if `{base_dir}/<name>` already exists on disk. Uses `access`, which
    /// is a pure existence probe — no directory is created as a side effect.
    fn indexDirExists(self: *FtsStorageAdapter, name: []const u8) bool {
        self.base_dir.access(self.io, name, .{}) catch return false;
        return true;
    }

    /// An index's name is the name of its directory in `base_dir`: one path
    /// component, never a path out of it.
    pub fn isDirName(name: []const u8) bool {
        return name.len > 0 and name.len <= std.Io.Dir.max_name_bytes and name[0] != '.' and
            std.mem.indexOfAny(u8, name, "/\\\x00") == null;
    }

    /// Create a brand-new index named `name`. Errors `IndexExists` if one is
    /// already registered in-memory OR already present on disk. Creates
    /// `{base_dir}/<name>/` and initializes a fresh engine over it.
    pub fn createIndex(self: *FtsStorageAdapter, name: []const u8) !void {
        try self.openOrCreate(name, .create);
    }

    /// Open an EXISTING on-disk index named `name`, replaying its WAL/segments
    /// via `Engine.init`. Errors `IndexExists` if already registered in-memory,
    /// or `IndexNotFound` if no on-disk dir exists for `name`. A later task
    /// decides create-vs-open at the call site; both are implemented here so
    /// reopen-after-restart is exercised.
    pub fn openIndex(self: *FtsStorageAdapter, name: []const u8) !void {
        try self.openOrCreate(name, .open);
    }

    /// Shared create/open path. `intent` gates on the on-disk dir's prior
    /// existence (see `Intent`); both paths then `createDirPathOpen` the child
    /// dir and `Engine.init` over it (Engine.init replays whatever is on disk,
    /// so it is correct for both a fresh and an existing directory).
    fn openOrCreate(self: *FtsStorageAdapter, name: []const u8, intent: Intent) !void {
        if (!isDirName(name)) return Error.InvalidIndexName;
        self.open_mu.lockUncancelable(self.io);
        defer self.open_mu.unlock(self.io);
        // Pre-check the in-memory registry (brief lock) and the on-disk state
        // before doing any allocation or directory I/O. The definitive
        // duplicate-name guard is re-checked under the lock at insert time.
        {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            if (self.indexes.contains(name)) return Error.IndexExists;
        }
        const exists = self.indexDirExists(name);
        switch (intent) {
            .create => if (exists) return Error.IndexExists,
            .open => {
                if (!exists) return Error.IndexNotFound;
                if (self.damaged.contains(name)) return Error.FulltextIndexDamaged;
            },
        }

        // Open (creating if needed) the per-index child dir base_dir-relative
        // via std.Io.Dir.createDirPathOpen(dir, io, sub_path, options) — this
        // is the same call the fts-storage example uses, but rooted at our
        // base_dir instead of cwd so child paths stay tidy.
        var child = try self.base_dir.createDirPathOpen(self.io, name, .{ .open_options = .{ .iterate = true } });
        errdefer child.close(self.io);

        var index_key: ?SegmentKey = if (self.segment_keys) |*keys| try keys.derive(keys, name) else null;
        defer if (index_key) |*k| std.crypto.secureZero(u8, std.mem.asBytes(k));
        const encrypted = try self.segmentsEncrypted(child, if (index_key) |*k| k else null);

        const ie = try self.allocator.create(IndexEngine);
        errdefer self.allocator.destroy(ie);
        const segment_key: [32]u8 = if (encrypted) index_key.?.key else @splat(0);
        ie.* = .{ .engine = undefined, .segment_key = segment_key, .dir = child, .name = undefined };
        errdefer std.crypto.secureZero(u8, &ie.segment_key);

        // single_writer_thread_check = false: geode's QUIC server drives the engine
        // from a worker-thread pool, so init and a later flush/deinit/index/delete
        // can run on different threads. Concurrency is still enforced by the
        // adapter's per-engine write_mu plus the engine's rw_lock (writers
        // exclusive / readers shared); only the thread-identity debug assert is
        // disabled. Without this, DROP INDEX / teardown on a different worker thread
        // tripped assertOwnedByCurrentThread and crashed the server (fts-storage 0.1.1).
        const engine = try fts.Engine.initWithConfig(self.io, self.allocator, child, .{
            .single_writer_thread_check = false,
            .aead_key = if (encrypted) &ie.segment_key else null,
        });
        errdefer engine.deinit();
        // Before the flush below, which would drop the entry of a segment left
        // out from the manifest.
        if (try self.segmentsMissing(engine, child)) {
            self.noteDamaged(name);
            return Error.FulltextIndexDamaged;
        }
        if (self.segment_keys != null) {
            if (self.exposure_hook) |hook| hook(self.base_path, name, if (encrypted) .wal else .segments_and_wal);
        }

        // Segment-order guard priming (WAL-replay reopen hole): Engine.init
        // replays the WAL into a fresh memtable, which may already contain
        // high (time-band, ~2^57) doc_ids — but IndexEngine starts with
        // max_doc_id_since_flush = 0, so a subsequent SMALLER (GNC2-band,
        // ~2^40) id would pass guardPostingOrder and hit the segment-flush
        // delta-encoding overflow. Force one flush right after `.open`: an
        // empty replayed memtable makes this a no-op (engine.zig:1024), and a
        // non-empty one gets sealed into a segment — either way tracker=0 is
        // then truthful.
        if (intent == .open) try engine.flush();

        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        ie.engine = engine;
        ie.name = name_copy;

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        // Not taken meanwhile: only this function adds one, under `open_mu`.
        try self.indexes.put(self.allocator, name_copy, ie);
    }

    /// Remove the registry entry, wait for every in-flight reference to
    /// drain, then flush + tear down the engine, close its dir, free the
    /// wrapper and delete its on-disk tree. An index that is not open (since a
    /// restart, engines open at first use) loses its tree just the same.
    /// Errors `IndexNotFound` if there is neither an engine nor a tree. A
    /// tree that cannot be deleted is an error: it holds the indexed text.
    /// The engine is closed all the same, and the call can be repeated.
    ///
    /// Refcounted quiescence (REQ-FTS-DROP-WRITER-RACE-001): every operation
    /// that touches `ie.engine` — writers (`indexNode`, `indexNodeBatch`,
    /// `deleteNode`, `flush`) AND searches (`search`, `searchPositions`) —
    /// pins the wrapper via `requireIndex` (refs++ under `mu`) and releases it
    /// only after the operation fully completes. After the map removal below,
    /// `requireIndex` can hand out no NEW references; waiting for `refs == 0`
    /// therefore guarantees no thread holds (or will ever again obtain) this
    /// pointer before we deinit the engine and free the allocation. This is
    /// what makes teardown safe: the library's `Engine.deinit` takes no
    /// internal lock and delegates its quiescence contract to the caller, and
    /// a straggler locking/unlocking `write_mu` inside a freed `IndexEngine`
    /// would be a use-after-free even if it never touched `engine`.
    ///
    /// The wait uses the adapter's `drained` condition paired with `mu`
    /// (`waitUncancelable` releases `mu` while blocked, so registry lookups
    /// for OTHER indexes are never stalled), and no lock is held during the
    /// teardown I/O. Teardown stays SYNCHRONOUS by design: `geode.fts.rebuild`
    /// does drop→create on the same name, so the on-disk tree must be gone
    /// before this returns.
    // CANARY: REQ=REQ-FTS-DROP-WRITER-RACE-001; FEATURE="FullText"; ASPECT=DropDrainsWriters; STATUS=TESTED; TEST=tests/test_fts_storage_adapter.zig; OWNER=fts; UPDATED=2026-08-29
    // CANARY: REQ=REQ-AUDIT-FTS-DROP-DELETES-FILES; FEATURE="FullText"; ASPECT=DropDeletesTree; STATUS=TESTED; TEST=tests/test_audit_fle_migrate_leftovers.zig; OWNER=fts; UPDATED=2026-12-24
    pub fn dropIndex(self: *FtsStorageAdapter, name: []const u8) !void {
        // Below it deletes the directory of that name.
        if (!isDirName(name)) return Error.InvalidIndexName;
        var was_open = self.closeForDrop(name);
        self.open_mu.lockUncancelable(self.io);
        defer self.open_mu.unlock(self.io);
        // Opened again before the lock was held.
        while (self.getIndex(name) != null) {
            self.open_mu.unlock(self.io);
            was_open = self.closeForDrop(name) or was_open;
            self.open_mu.lockUncancelable(self.io);
        }
        if (self.damaged.fetchRemove(name)) |kv| self.allocator.free(kv.key);
        if (!was_open) {
            self.base_dir.access(self.io, name, .{}) catch |err| switch (err) {
                error.FileNotFound => return Error.IndexNotFound,
                else => {}, // deleting it says why
            };
        }
        try self.base_dir.deleteTree(self.io, name);
    }

    /// Take `name`'s engine out of the registry and tear it down once nothing
    /// uses it. False when it is not open.
    fn closeForDrop(self: *FtsStorageAdapter, name: []const u8) bool {
        self.mu.lockUncancelable(self.io);
        const kv = self.indexes.fetchRemove(name) orelse {
            self.mu.unlock(self.io);
            return false;
        };
        const ie = kv.value;
        // Semantic refusal marker for stragglers that pinned `ie` before the
        // removal above but haven't reached their `write_mu` section yet: they
        // observe `dropped` and return `Error.IndexNotFound` instead of
        // applying a write to an index whose on-disk tree is about to be
        // deleted. (Their memory safety comes from the refcount, not this.)
        ie.dropped.store(true, .release);
        // Quiescence: drain every in-flight reader/writer. The predicate is
        // re-checked under `mu` on every wake, and `releaseIndex` broadcasts
        // when the last reference on a dropped engine goes away.
        while (ie.refs != 0) self.drained.waitUncancelable(self.io, &self.mu);
        self.mu.unlock(self.io);

        // Sole owner from here: the map entry is gone and refs drained to
        // zero, so no other thread holds this pointer. Lock-free teardown.
        // error-policy: A — the index is being dropped and its on-disk tree
        // deleted below; a failed final flush cannot lose anything we keep.
        ie.engine.flush() catch {};
        ie.engine.deinit();
        ie.dir.close(self.io);
        self.freeIndexEngine(ie);
        return true;
    }

    /// What `base_dir` holds beside the indexes `known` (allocated in `arena`).
    pub fn strayNames(self: *FtsStorageAdapter, arena: std.mem.Allocator, known: []const []const u8) ![]const []const u8 {
        // `base_dir` may have been opened without `iterate`.
        var dir = try std.Io.Dir.cwd().openDir(self.io, self.base_path, .{ .iterate = true });
        defer dir.close(self.io);
        var out: std.ArrayListUnmanaged([]const u8) = .empty;
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .directory) continue;
            for (known) |k| {
                if (std.mem.eql(u8, k, entry.name)) break;
            } else try out.append(arena, try arena.dupe(u8, entry.name));
        }
        return out.items;
    }

    /// Resolve the engine wrapper for `name`, or null. Brief registry lookup.
    /// Takes NO in-flight reference — the returned pointer is NOT protected
    /// against a concurrent `dropIndex`. External callers use this strictly
    /// as an existence probe (`== null`); any operation that dereferences the
    /// engine must go through the adapter's own methods, which pin via
    /// `requireIndex`.
    pub fn getIndex(self: *FtsStorageAdapter, name: []const u8) ?*IndexEngine {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.indexes.get(name);
    }

    /// What `holdWrites` took.
    pub const WriteHold = struct { engines: []*IndexEngine };

    /// Hold off every write to every index of the graph, and the opening of
    /// an index (which may flush), until `releaseWrites`: a backup copies
    /// their files. Null when one is busy past `deadline_ns`
    /// (`poll_lock.now`).
    pub fn holdWrites(self: *FtsStorageAdapter, allocator: std.mem.Allocator, deadline_ns: u64) !?WriteHold {
        if (!poll_lock.mutex(&self.open_mu, deadline_ns)) return null;
        var pinned: std.ArrayList(*IndexEngine) = .empty;
        var locked: usize = 0;
        var held = false;
        defer if (!held) {
            for (pinned.items, 0..) |ie, i| {
                if (i < locked) ie.write_mu.unlock(self.io);
                self.releaseIndex(ie);
            }
            pinned.deinit(allocator);
            self.open_mu.unlock(self.io);
        };
        {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            try pinned.ensureTotalCapacityPrecise(allocator, self.indexes.count());
            var it = self.indexes.valueIterator();
            while (it.next()) |ie| {
                ie.*.refs += 1;
                pinned.appendAssumeCapacity(ie.*);
            }
        }
        while (locked < pinned.items.len) : (locked += 1) {
            if (!poll_lock.mutex(&pinned.items[locked].write_mu, deadline_ns)) return null;
        }
        const engines = try pinned.toOwnedSlice(allocator);
        held = true;
        return .{ .engines = engines };
    }

    pub fn releaseWrites(self: *FtsStorageAdapter, allocator: std.mem.Allocator, hold: *WriteHold) void {
        for (hold.engines) |ie| {
            ie.write_mu.unlock(self.io);
            self.releaseIndex(ie);
        }
        allocator.free(hold.engines);
        self.open_mu.unlock(self.io);
    }

    /// Resolve the engine wrapper for `name` and pin it with an in-flight
    /// reference (refs++ under `mu`). EVERY caller must pair this with
    /// `releaseIndex` via a `defer` placed on the line IMMEDIATELY after this
    /// call, before any other early return can fire — the reference is what
    /// keeps `dropIndex` from deiniting the engine and freeing the wrapper
    /// out from under the operation. Never call twice for the same operation
    /// without releasing in between.
    fn requireIndex(self: *FtsStorageAdapter, name: []const u8) !*IndexEngine {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const ie = self.indexes.get(name) orelse return Error.IndexNotFound;
        ie.refs += 1;
        return ie;
    }

    /// Drop the in-flight reference taken by `requireIndex`. When the last
    /// reference on a dropped engine drains, wakes `dropIndex`'s quiescence
    /// wait. In write paths the pairing `defer` runs AFTER the `write_mu`
    /// unlock (LIFO defer order), so `mu` is never acquired while `write_mu`
    /// is held.
    fn releaseIndex(self: *FtsStorageAdapter, ie: *IndexEngine) void {
        self.mu.lockUncancelable(self.io);
        ie.refs -= 1;
        const wake = ie.refs == 0 and ie.dropped.load(.acquire);
        self.mu.unlock(self.io);
        // Broadcast, not signal: `drained` is shared adapter-wide, and a
        // single wake could land on a dropper waiting for a different engine
        // (whose predicate re-check would swallow it). Waking outside the
        // critical section is safe — the waiter registered itself before
        // releasing `mu` inside `waitUncancelable`, so no wakeup is lost.
        // Mechanically (lib/std/Io.zig `Condition.waitInner`): a waiter
        // increments `state.waiters` and captures the current `epoch` BEFORE
        // calling `mutex.unlock(io)` to park — so by the time we can even
        // acquire `mu` above (`dropIndex` must have already unlocked it to
        // reach `waitInner`'s futex wait), it is already counted. `broadcast`
        // claims that count via a CAS loop and bumps `epoch` before
        // futex-waking; the waiter's futex wait compares against the epoch
        // it captured, so the wake is observed whether it lands just before
        // the futex call (the CAS/epoch bump already happened) or while
        // parked (the futex wake fires) — no lost-wakeup window either way.
        // This deliberately DIFFERS from `group_commit.zig`'s
        // `signal(io)`-while-`queue_mutex`-held idiom: holding the lock
        // across signal is also correct there, just sometimes wasteful (a
        // woken waiter can immediately re-block on the still-held lock).
        // Here `dropIndex`'s `waitUncancelable` reacquires `mu` on every wake
        // specifically to re-check `refs`, so broadcasting AFTER releasing
        // `mu` avoids handing the woken waiter a lock we are still holding.
        if (wake) self.drained.broadcast(self.io);
    }

    /// Task 3 (geode-vectorization-and-reranking): register `index_name` as
    /// currently rebuilding — see the `rebuilds` field doc comment for the
    /// full model. Errors `Error.RebuildInProgress` if `index_name` is
    /// already rebuilding (a concurrent `CALL geode.fts.rebuild` on the SAME
    /// index is refused rather than two drop→create sequences racing each
    /// other for the same on-disk tree).
    // CANARY: REQ=REQ-FTS-REBUILD-WINDOW-001; FEATURE="CALL geode.fts.rebuild"; ASPECT=RebuildStateRegistry; STATUS=TESTED; TEST=tests/test_fts_rebuild.zig; OWNER=fts; UPDATED=2026-08-29
    pub fn beginRebuild(self: *FtsStorageAdapter, index_name: []const u8) !void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.rebuilds.contains(index_name)) return Error.RebuildInProgress;
        const name_copy = try self.allocator.dupe(u8, index_name);
        errdefer self.allocator.free(name_copy);
        try self.rebuilds.put(self.allocator, name_copy, .{});
    }

    /// MUST be called with `mu` already held. Shared by `noteWriteDuringRebuild`
    /// (the public pre-check called from `maintainFulltextOnWrite`, before it
    /// would otherwise reach `indexNode`/`deleteNode`) — kept as a tiny
    /// locked-body helper so both call sites stay in sync.
    fn queueIfRebuildingLocked(self: *FtsStorageAdapter, index_name: []const u8, node_id: u64) bool {
        const pending = self.rebuilds.getPtr(index_name) orelse return false;
        // Zero-loss reasoning (review Finding 2, 2026-08-29): on a
        // SUCCESSFUL queue insert, return `true` so the caller skips the
        // live write entirely — the id is safely captured in `pending` and
        // will be reindexed by `endRebuild`'s post-backfill drain. On an OOM
        // queue-insert FAILURE, we must NOT also return `true`: the id would
        // then be neither queued (put failed) NOR written live (caller
        // skipped it on `true`) — a genuine silent loss. Instead return
        // `false` so the caller falls through and attempts the live write:
        // best-effort, since the engine may still exist (this write raced
        // ahead of `dropIndex`), in which case the write lands normally and
        // is later safely overwritten again by the drain (idempotent
        // re-index); if the engine is already gone, the write hits
        // `Error.IndexNotFound`, which every write-hook caller now
        // catches+logs (see `fts_index_ops.maintainFulltextOnWrite`) — a
        // documented, non-silent no-op, not data loss.
        pending.put(self.allocator, node_id, {}) catch return false;
        return true;
    }

    /// Task 3: if `index_name` is currently rebuilding, queue `node_id` into
    /// its pending set (deduped — re-queuing the same id is a no-op) and
    /// return `true`. The caller (`fts_index_ops.maintainFulltextOnWrite`)
    /// MUST skip the live engine write for this id on a `true` return — the
    /// rebuild's post-backfill drain (`endRebuild`) will reindex it from
    /// current store state. Returns `false` when `index_name` is not
    /// rebuilding (the normal path — nothing queued, caller proceeds as
    /// usual). See the `rebuilds` field doc comment for the documented
    /// narrow-race residual this pre-check does not fully close on its own.
    // CANARY: REQ=REQ-FTS-REBUILD-WINDOW-001; FEATURE="CALL geode.fts.rebuild"; ASPECT=ConcurrentWriteQueued; STATUS=TESTED; TEST=tests/test_fts_rebuild.zig; OWNER=fts; UPDATED=2026-08-29
    pub fn noteWriteDuringRebuild(self: *FtsStorageAdapter, index_name: []const u8, node_id: u64) bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.queueIfRebuildingLocked(index_name, node_id);
    }

    /// Task 3: atomically clear the rebuilding flag for `index_name` and
    /// return its drained pending node ids as an `allocator`-owned slice
    /// (caller frees it). After this returns, `noteWriteDuringRebuild`
    /// returns `false` again for `index_name`. A name that was never
    /// rebuilding (or already drained) returns an empty slice — defensive;
    /// every real call site pairs this with a prior successful
    /// `beginRebuild`.
    // CANARY: REQ=REQ-FTS-REBUILD-WINDOW-001; FEATURE="CALL geode.fts.rebuild"; ASPECT=RebuildStateRegistry; STATUS=TESTED; TEST=tests/test_fts_rebuild.zig; OWNER=fts; UPDATED=2026-08-29
    pub fn endRebuild(self: *FtsStorageAdapter, index_name: []const u8, allocator: std.mem.Allocator) ![]u64 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        // SONNY-6368: a request to run again ends with the rebuild (this is
        // the end of a failed rebuild, or of one that took its passes).
        if (self.rebuild_again.fetchRemove(index_name)) |kv| self.allocator.free(kv.key);
        return self.endRebuildLocked(index_name, allocator);
    }

    fn endRebuildLocked(self: *FtsStorageAdapter, index_name: []const u8, allocator: std.mem.Allocator) ![]u64 {
        const kv = self.rebuilds.fetchRemove(index_name) orelse return &[_]u64{};
        var pending = kv.value;
        defer pending.deinit(self.allocator);
        self.allocator.free(kv.key);

        const out = try allocator.alloc(u64, pending.count());
        var it = pending.keyIterator();
        var i: usize = 0;
        while (it.next()) |k| : (i += 1) out[i] = k.*;
        return out;
    }

    // CANARY: REQ=REQ-SONNY-6368-REBUILD-AGAIN; FEATURE="FullText"; ASPECT=RebuildAgainRequest; STATUS=TESTED; TEST=tests/test_sonny6368_index_maintenance.zig; OWNER=fts; UPDATED=2026-11-12
    /// SONNY-6368: ask the rebuild running for `index_name` to run again
    /// from the store once its current pass is done. Returns true when one
    /// is running and took the request, false when none is (the caller
    /// rebuilds itself). For a change the pending set cannot carry: an undo,
    /// whose repair rebuilds the index and was refused, and dropped, while a
    /// rebuild ran (that rebuild's backfill may have read the undone value).
    pub fn requestRebuildAgain(self: *FtsStorageAdapter, index_name: []const u8) !bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (!self.rebuilds.contains(index_name)) return false;
        if (self.rebuild_again.contains(index_name)) return true;
        const name_copy = try self.allocator.dupe(u8, index_name);
        errdefer self.allocator.free(name_copy);
        try self.rebuild_again.put(self.allocator, name_copy, {});
        return true;
    }

    /// SONNY-6368: one pass of a rebuild is done. When nobody asked for
    /// another (`requestRebuildAgain`), this is `endRebuild`: the rebuild
    /// ends and `pending` is its queue. Otherwise the rebuild stays armed
    /// (writers keep queueing), the request is taken, `again` is true, and
    /// `pending` is the queue so far, which the next pass's backfill covers.
    /// One critical section, so a request is either taken by this pass or
    /// finds no rebuild running.
    pub const RebuildPass = struct { pending: []u64, again: bool };

    pub fn finishRebuildPass(self: *FtsStorageAdapter, index_name: []const u8, allocator: std.mem.Allocator) !RebuildPass {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (!self.rebuild_again.contains(index_name))
            return .{ .pending = try self.endRebuildLocked(index_name, allocator), .again = false };
        var out: []u64 = &[_]u64{};
        if (self.rebuilds.getPtr(index_name)) |queued| {
            out = try allocator.alloc(u64, queued.count());
            var it = queued.keyIterator();
            var i: usize = 0;
            while (it.next()) |k| : (i += 1) out[i] = k.*;
            queued.clearRetainingCapacity();
        }
        // Taken only once nothing below can fail: a request is never lost.
        const kv = self.rebuild_again.fetchRemove(index_name).?;
        self.allocator.free(kv.key);
        return .{ .pending = out, .again = true };
    }

    /// Segment-order guard helper (see `IndexEngine.max_doc_id_since_flush`):
    /// MUST be called with `ie.write_mu` held. Seals the current memtable into
    /// a segment when `incoming_min_doc_id` would land out of order, then
    /// resets the tracker. Equal ids are fine (delta 0), so only strictly
    /// smaller ids force the flush.
    fn guardPostingOrder(ie: *IndexEngine, incoming_min_doc_id: u64) !void {
        if (incoming_min_doc_id < ie.max_doc_id_since_flush) {
            try ie.engine.flush();
            ie.max_doc_id_since_flush = 0;
        }
    }

    /// Index (or re-index) `node_id` with `terms` into `name`. Serialized per
    /// engine via `write_mu`.
    pub fn indexNode(
        self: *FtsStorageAdapter,
        name: []const u8,
        node_id: u64,
        terms: []const fts.TermPosting,
    ) !void {
        _ = try self.indexNodeImpl(name, node_id, terms, false);
    }

    /// Append a complete document only if this engine has not indexed its id.
    /// Rebuild backfill and delayed create hooks can reach the same fresh
    /// engine after the rebuild flag has changed. Serialize the presence check
    /// with the append so either writer can win without duplicating postings.
    // CANARY: REQ=REQ-FTS-REBUILD-WINDOW-001; FEATURE="CALL geode.fts.rebuild"; ASPECT=CreateIdempotency; STATUS=TESTED; TEST=tests/test_fts_rebuild.zig; OWNER=fts; UPDATED=2026-10-25
    pub fn indexNodeIfAbsent(
        self: *FtsStorageAdapter,
        name: []const u8,
        node_id: u64,
        terms: []const fts.TermPosting,
    ) !bool {
        return self.indexNodeImpl(name, node_id, terms, true);
    }

    fn indexNodeImpl(
        self: *FtsStorageAdapter,
        name: []const u8,
        node_id: u64,
        terms: []const fts.TermPosting,
        if_absent: bool,
    ) !bool {
        const ie = try self.requireIndex(name);
        defer self.releaseIndex(ie);
        ie.write_mu.lockUncancelable(self.io);
        defer ie.write_mu.unlock(self.io);
        // Tail of the dropIndex/writer race (REQ-FTS-DROP-WRITER-RACE-001):
        // this `ie` may have been pinned via requireIndex BEFORE dropIndex
        // removed it from the registry. Our reference keeps the engine alive
        // (dropIndex drains refs before teardown); this check is the semantic
        // refusal — don't apply a write to an index being dropped.
        if (ie.dropped.load(.acquire)) return Error.IndexNotFound;
        // Reuse the memtable's document set and persisted segment norms; no
        // second per-document set is needed. A delayed create must not
        // resurrect an id that has subsequently been tombstoned.
        if (if_absent and (ie.engine.memtable.seen_docs.contains(node_id) or
            ie.engine.all_norms.contains(node_id) or ie.engine.all_tombstones.contains(node_id))) return false;
        try guardPostingOrder(ie, node_id);
        try ie.engine.indexDocument(node_id, terms);
        if (node_id > ie.max_doc_id_since_flush) ie.max_doc_id_since_flush = node_id;
        return true;
    }

    /// Bulk index a batch of documents (one fsync per batch) into `name`.
    pub fn indexNodeBatch(
        self: *FtsStorageAdapter,
        name: []const u8,
        docs: []const fts.DocBatch,
    ) !void {
        const ie = try self.requireIndex(name);
        defer self.releaseIndex(ie);
        ie.write_mu.lockUncancelable(self.io);
        defer ie.write_mu.unlock(self.io);
        // Tail of the dropIndex/writer race (REQ-FTS-DROP-WRITER-RACE-001) —
        // see the identical check in `indexNode`.
        if (ie.dropped.load(.acquire)) return Error.IndexNotFound;
        // Segment-order guard: flush ahead of the batch if ANY id in it would
        // land below the memtable's running max, then track the batch max.
        // CALLER CONTRACT: ids WITHIN one batch MUST be ascending — callers
        // (bulk-MERGE reindex) pass store-ordered ascending ids; a fully
        // general per-batch sort is deliberately avoided on this hot path
        // (the debug assert below pins the contract). The single-doc
        // `indexNode` path (executor + raft apply) is fully guarded.
        var batch_min: u64 = std.math.maxInt(u64);
        var batch_max: u64 = 0;
        var prev_id: u64 = 0;
        for (docs, 0..) |d, di| {
            // Within-batch ascending contract (see comment above): a
            // descending pair would delta-overflow the segment writer.
            if (di > 0) std.debug.assert(d.doc_id >= prev_id);
            prev_id = d.doc_id;
            if (d.doc_id < batch_min) batch_min = d.doc_id;
            if (d.doc_id > batch_max) batch_max = d.doc_id;
        }
        if (docs.len > 0) try guardPostingOrder(ie, batch_min);
        try ie.engine.indexDocumentBatch(docs);
        if (batch_max > ie.max_doc_id_since_flush) ie.max_doc_id_since_flush = batch_max;
    }

    /// Tombstone `node_id` in `name`.
    pub fn deleteNode(self: *FtsStorageAdapter, name: []const u8, node_id: u64) !void {
        const ie = try self.requireIndex(name);
        defer self.releaseIndex(ie);
        ie.write_mu.lockUncancelable(self.io);
        defer ie.write_mu.unlock(self.io);
        // Tail of the dropIndex/writer race (REQ-FTS-DROP-WRITER-RACE-001) —
        // see the identical check in `indexNode`.
        if (ie.dropped.load(.acquire)) return Error.IndexNotFound;
        try ie.engine.deleteDocument(node_id);
    }

    /// Force a synchronous flush of `name`'s memtable to a segment.
    pub fn flush(self: *FtsStorageAdapter, name: []const u8) !void {
        const ie = try self.requireIndex(name);
        defer self.releaseIndex(ie);
        ie.write_mu.lockUncancelable(self.io);
        defer ie.write_mu.unlock(self.io);
        // Tail of the dropIndex/writer race (REQ-FTS-DROP-WRITER-RACE-001) —
        // see the identical check in `indexNode`.
        if (ie.dropped.load(.acquire)) return Error.IndexNotFound;
        try ie.engine.flush();
        // Memtable sealed — reset the segment-order tracker.
        ie.max_doc_id_since_flush = 0;
    }

    /// Search `name` for `term`, returning up to `max_results` hits sorted by
    /// score descending (`max_results == 0` means unlimited). The caller owns
    /// the returned slice and must free it with `allocator`.
    ///
    /// The iterator is fully drained and deinited BEFORE returning so the
    /// library's shared rw-lock is released and writers are never blocked by a
    /// leaked reader. No `write_mu` is taken — concurrent searches are allowed
    /// — but the engine IS pinned via the `requireIndex`/`releaseIndex`
    /// in-flight reference for the whole search: the library's rw-lock only
    /// covers reader/writer overlap on a live engine, not engine lifetime
    /// (`Engine.deinit` takes no lock), so the reference is what keeps a
    /// concurrent `dropIndex` from deiniting the engine mid-search. A search
    /// that pinned the engine before a drop completes normally against the
    /// still-alive engine (benign: results for a just-dropped index).
    pub fn search(
        self: *FtsStorageAdapter,
        name: []const u8,
        allocator: std.mem.Allocator,
        term: []const u8,
        max_results: usize,
    ) ![]Hit {
        const ie = try self.requireIndex(name);
        defer self.releaseIndex(ie);

        var hits: std.ArrayListUnmanaged(Hit) = .empty;
        defer hits.deinit(allocator);

        {
            var it = try fts.TermIterator.init(allocator, ie.engine, term);
            defer it.deinit();
            while (try it.next()) |m| {
                try hits.append(allocator, .{ .node_id = m.doc_id, .score = m.score });
            }
        }

        // Sort by score DESC; tie-break on node_id ASC for deterministic order.
        std.mem.sort(Hit, hits.items, {}, lessByScoreDesc);

        const n = if (max_results == 0)
            hits.items.len
        else
            @min(max_results, hits.items.len);

        const out = try allocator.alloc(Hit, n);
        @memcpy(out, hits.items[0..n]);
        return out;
    }

    fn lessByScoreDesc(_: void, a: Hit, b: Hit) bool {
        if (a.score != b.score) return a.score > b.score;
        return a.node_id < b.node_id;
    }

    /// Search `name` for `term`, returning EVERY hit with its token-positions
    /// (no cap — phrase/proximity callers must see all candidate docs before
    /// positional gating). Positions are duped: the lib's `Match.positions` is
    /// only valid until the iterator advances, so each slice is copied out
    /// before `next()` is called again. Sorted by node_id ascending for
    /// deterministic downstream intersection. Caller owns the result; free with
    /// `freePositionalHits`.
    ///
    /// Same locking posture as `search`: iterator fully drained + deinited
    /// before returning, no `write_mu` taken, engine pinned against a
    /// concurrent `dropIndex` via the `requireIndex`/`releaseIndex` in-flight
    /// reference for the whole search.
    // CANARY: REQ=REQ-GQL-FTS-ADV-001; FEATURE="Advanced FTS"; ASPECT=PositionalSearch; STATUS=TESTED; TEST=tests/test_fts_storage_adapter.zig; OWNER=index; UPDATED=2026-06-10
    pub fn searchPositions(
        self: *FtsStorageAdapter,
        name: []const u8,
        allocator: std.mem.Allocator,
        term: []const u8,
    ) ![]PositionalHit {
        const ie = try self.requireIndex(name);
        defer self.releaseIndex(ie);

        var hits: std.ArrayListUnmanaged(PositionalHit) = .empty;
        errdefer {
            for (hits.items) |h| allocator.free(h.positions);
            hits.deinit(allocator);
        }

        {
            var it = try fts.TermIterator.init(allocator, ie.engine, term);
            defer it.deinit();
            while (try it.next()) |m| {
                const pos_copy = try allocator.dupe(u32, m.positions);
                errdefer allocator.free(pos_copy);
                try hits.append(allocator, .{
                    .node_id = m.doc_id,
                    .score = m.score,
                    .positions = pos_copy,
                });
            }
        }

        std.mem.sort(PositionalHit, hits.items, {}, struct {
            fn lessThan(_: void, a: PositionalHit, b: PositionalHit) bool {
                return a.node_id < b.node_id;
            }
        }.lessThan);

        return try hits.toOwnedSlice(allocator);
    }
};
