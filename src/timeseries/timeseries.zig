// Thin compatibility wrapper -- delegates to the external timeseries library
// while preserving the public API surface used by Geode consumers.
//
// Upstream: @import("timeseries_lib")  (geode/build.zig wires this)

// CANARY: REQ=REQ-TS-STORE-001; FEATURE="TimeSeriesStore"; ASPECT=Core; STATUS=TESTED; TEST=src/timeseries/timeseries.zig:"ts: insert/order/last/asof"; OWNER=timeseries; UPDATED=2026-04-01
// CANARY: REQ=REQ-TS-INSERT-001; FEATURE="TimeSeriesInsertMany"; ASPECT=DataIngestion; STATUS=TESTED; TEST=src/timeseries/timeseries.zig:"ts: insert/order/last/asof"; OWNER=timeseries; UPDATED=2026-04-01
// CANARY: REQ=REQ-TS-LAST-001; FEATURE="TimeSeriesLast"; ASPECT=Query; STATUS=TESTED; TEST=src/timeseries/timeseries.zig:"ts: insert/order/last/asof"; OWNER=timeseries; UPDATED=2026-04-01
// CANARY: REQ=REQ-TS-VALUEBEFORE-001; FEATURE="TimeSeriesValueBefore"; ASPECT=Query; STATUS=TESTED; TEST=src/timeseries/timeseries.zig:"ts: insert/order/last/asof"; OWNER=timeseries; UPDATED=2026-04-01
// CANARY: REQ=REQ-TS-SAMPLEBY-001; FEATURE="TimeSeriesSampleBy"; ASPECT=Aggregation; STATUS=TESTED; TEST=src/timeseries/timeseries.zig:"ts: sampleBy aggregations"; OWNER=timeseries; UPDATED=2026-04-01
// CANARY: REQ=REQ-TS-TIMEBUCKET-001; FEATURE="TimeSeriesTimeBucketAvg"; ASPECT=Aggregation; STATUS=TESTED; TEST=src/timeseries/timeseries.zig:"ts: timeBucketAvg basic"; OWNER=timeseries; UPDATED=2026-04-01
// CANARY: REQ=REQ-TS-VALUEAT-001; FEATURE="TimeSeriesValueAt"; ASPECT=Query; STATUS=TESTED; TEST=src/timeseries/timeseries.zig:"ts: valueAt and lastValue"; OWNER=timeseries; UPDATED=2026-04-01
// CANARY: REQ=REQ-TS-SERIESKEY-001; FEATURE="TimeSeriesSeriesKey"; ASPECT=Types; STATUS=TESTED; TEST=src/timeseries/timeseries.zig:"ts: insert/order/last/asof"; OWNER=timeseries; UPDATED=2026-04-01
// CANARY: REQ=REQ-TS-POINT-001; FEATURE="TimeSeriesPoint"; ASPECT=Types; STATUS=TESTED; TEST=src/timeseries/timeseries.zig:"ts: insert/order/last/asof"; OWNER=timeseries; UPDATED=2026-04-01
// CANARY: REQ=REQ-TS-PERSIST-001; FEATURE="TimeSeriesPersistence"; ASPECT=StoreConfig; STATUS=TESTED; TEST=tests/ts_durability.zig; OWNER=timeseries; UPDATED=2026-06-10
// CANARY: REQ=REQ-TS-PERSIST-002; FEATURE="TimeSeriesLoadFromDisk"; ASPECT=Startup; STATUS=TESTED; TEST=tests/ts_durability.zig; OWNER=timeseries; UPDATED=2026-06-10
// CANARY: REQ=REQ-TS-PERSIST-003; FEATURE="TimeSeriesSync"; ASPECT=Shutdown; STATUS=TESTED; TEST=tests/ts_durability.zig; OWNER=timeseries; UPDATED=2026-06-10
// CANARY: REQ=REQ-TS-DURABILITY-001; FEATURE="TimeSeriesFailClosedOpen"; ASPECT=Core; STATUS=TESTED; TEST=tests/ts_durability.zig; OWNER=timeseries; UPDATED=2026-06-10
// CANARY: REQ=REQ-TS-RETENTION-002; FEATURE="TimeSeriesRetentionPrune"; ASPECT=Core; STATUS=TESTED; TEST=tests/ts_durability.zig; OWNER=timeseries; UPDATED=2026-06-10
// CANARY: REQ=REQ-TS-TDE-001; FEATURE="TimeSeriesTDE"; ASPECT=Core; STATUS=TESTED; TEST=tests/ts_durability.zig; OWNER=timeseries; UPDATED=2026-06-10

const ts_lib = @import("timeseries_lib");
const ts_storage = @import("timeseries_storage_lib");
const thread_pool = @import("thread_pool");
const std = @import("std");
const read_budget = @import("../read_budget.zig");

// Re-export core store types at the same names the rest of Geode expects.
pub const Point = ts_lib.Point;
pub const PointF64 = ts_lib.PointF64;
pub const SeriesKey = struct {
    device_id: i64,
    metric: []const u8,
    /// The engine id of a series outside the default tenant and graph (see
    /// `execution/ts_scope.zig`). Null: the id of the two fields above, which
    /// stored data has.
    id: ?u128 = null,
};
pub const Series = ts_lib.Series;

// CANARY: REQ=REQ-TS-QUERY-BOUNDS-001; FEATURE="TimeSeriesQueryBounds"; ASPECT=Core; STATUS=TESTED; TEST=tests/test_audit_ps1_timeseries_bounds.zig; OWNER=timeseries; UPDATED=2026-12-22
/// Rows one query may produce. Width and range come from the client, so the
/// row count is checked before the loop, not discovered by it.
pub const max_result_rows: usize = 1_000_000;

// CANARY: REQ=REQ-TS-READ-SCOPE-001; FEATURE="TimeSeriesReadScope"; ASPECT=CancelAndBudget; STATUS=TESTED; TEST=tests/test_audit_ps1_timeseries_bounds.zig; OWNER=timeseries; UPDATED=2026-12-22
/// Loops over rows, buckets or points call this with their index, so a
/// cancelled or over-budget read stops. Nothing happens without a read scope.
pub fn poll(i: usize) read_budget.CheckError!void {
    if (i % 1024 == 0) try read_budget.check();
}

pub const BoundsError = error{ InvalidInterval, TooManyRows, ValueOutOfRange };

/// Steps of `width` needed to cover `[start_ts, end_ts)`.
pub fn stepCount(start_ts: i64, end_ts: i64, width: i64) BoundsError!usize {
    if (width <= 0) return error.InvalidInterval;
    if (end_ts <= start_ts) return 0;
    const span = @as(i128, end_ts) - start_ts;
    const steps = @divTrunc(span + width - 1, width);
    if (steps > max_result_rows) return error.TooManyRows;
    return @intCast(steps);
}

/// GAP-0865 (a): durability posture for persistent stores.
///
/// * `.fail_closed` (default): any engine open/load error — including the
///   engine's own fail-closed WAL-replay and segment-verification errors —
///   propagates out of `initWithConfig`. A corrupt or unreadable timeseries
///   directory is surfaced to the operator, never silently replaced by an
///   empty store.
/// * `.best_effort`: explicit opt-in to the legacy soft-fail posture —
///   engine open errors degrade to the non-persistent in-memory store with
///   a warning log. Configure via `GEODE_TS_DURABILITY=best_effort`.
pub const Durability = enum { fail_closed, best_effort };

pub const StoreConfig = struct {
    data_dir: ?[]const u8 = null,
    chunk_config: ChunkConfig = .{},
    /// GAP-0865 (a): see `Durability`. Default is fail-closed.
    durability: Durability = .fail_closed,
    /// GAP-0865 (c): age-based retention in milliseconds. When set, a
    /// retention pass (`runRetention`, plus the throttled opportunistic
    /// pass on ingest) deletes whole expired segments from disk via the
    /// engine's `pruneExpired`. `null` (default) disables retention —
    /// nothing is ever deleted implicitly. Wire from
    /// `GEODE_TS_RETENTION_DAYS` via `retentionMsFromEnv()`.
    retention_max_age_ms: ?i64 = null,
    /// Test seam: overrides the "now" reference used by retention cutoff
    /// math (engine `retention_now_override`). `null` = real clock.
    retention_now_override: ?i64 = null,
    /// GAP-0865 (e): optional AES-256-GCM key for engine-level TDE of every
    /// on-disk timeseries artefact (WAL records, segment blocks TSSEG003,
    /// manifest TSMNF002). Fail-closed on reopen with a wrong/missing key.
    /// Wire from `GEODE_TDE_KEY` via `encryptionKeyFromEnv()` (SONNY-6590: on
    /// whenever the key is set; `GEODE_TS_TDE=0` opts out).
    encryption_key: ?[32]u8 = null,
};

/// Read the durability posture from `GEODE_TS_DURABILITY`
/// (`best_effort` opts into soft-fail; anything else = fail-closed).
pub fn durabilityFromEnv() Durability {
    const v = std.c.getenv("GEODE_TS_DURABILITY") orelse return .fail_closed;
    const s = std.mem.span(v);
    if (std.mem.eql(u8, s, "best_effort")) return .best_effort;
    return .fail_closed;
}

/// Read the retention window from `GEODE_TS_RETENTION_DAYS` (whole days,
/// > 0). Unset, unparsable, or non-positive values disable retention —
/// an unparsable value is logged so a typo cannot silently disable a
/// configured retention policy.
pub fn retentionMsFromEnv() ?i64 {
    const v = std.c.getenv("GEODE_TS_RETENTION_DAYS") orelse return null;
    const s = std.mem.span(v);
    const days = std.fmt.parseInt(i64, s, 10) catch {
        std.log.scoped(.timeseries).warn(
            "GEODE_TS_RETENTION_DAYS is not a valid integer; retention disabled: '{s}'",
            .{s},
        );
        return null;
    };
    if (days <= 0) return null;
    return days * std.time.ms_per_day;
}

// CANARY: REQ=REQ-SONNY-6590-TS-TDE-DEFAULT; FEATURE="TimeSeriesTDE"; ASPECT=OnWithTdeKey; STATUS=TESTED; TEST=tests/test_sonny6590_tde_side_files.zig; OWNER=security; UPDATED=2026-11-15
/// Read the timeseries TDE key: the 32-byte key from `GEODE_TDE_KEY` (64 hex
/// chars, the variable the rest of geode's TDE uses).
///
/// SONNY-6590: time-series encryption follows `GEODE_TDE_KEY`. With the key
/// set, time-series data is encrypted unless `GEODE_TS_TDE` is explicitly
/// `0`/`false` (plaintext time-series beside an encrypted graph store, logged
/// at ERROR on every open; the only use is reading a store written in
/// plaintext before this change, see `Store.initWithConfig`). It used to be
/// opt-in (`GEODE_TS_TDE=1`), so a server with only `GEODE_TDE_KEY` wrote
/// time-series values in plaintext. FAIL-CLOSED: `GEODE_TS_TDE=1` without a
/// valid key, or any other `GEODE_TS_TDE` value, is an error.
pub fn encryptionKeyFromEnv() error{ InvalidTsTdeKey, InvalidTsTdeSetting }!?[32]u8 {
    const key_set = if (std.c.getenv("GEODE_TDE_KEY")) |k| std.mem.span(k).len != 0 else false;
    if (std.c.getenv("GEODE_TS_TDE")) |flag| {
        const fs = std.mem.span(flag);
        if (std.mem.eql(u8, fs, "0") or std.ascii.eqlIgnoreCase(fs, "false")) {
            if (key_set) std.log.scoped(.timeseries).err("GEODE_TS_TDE=0 with GEODE_TDE_KEY set: time-series data is written and read in PLAINTEXT beside the encrypted graph store (SONNY-6590). Use it only to export a time-series store written before TDE covered time-series, then unset it", .{});
            return null;
        }
        if (!(std.mem.eql(u8, fs, "1") or std.ascii.eqlIgnoreCase(fs, "true"))) {
            std.log.scoped(.timeseries).err("GEODE_TS_TDE must be 1/true or 0/false; refusing to guess whether time-series data is encrypted", .{});
            return error.InvalidTsTdeSetting;
        }
    } else if (!key_set) return null;

    const key_env = std.c.getenv("GEODE_TDE_KEY") orelse {
        std.log.scoped(.timeseries).err("GEODE_TS_TDE is set but GEODE_TDE_KEY is missing", .{});
        return error.InvalidTsTdeKey;
    };
    const key_hex = std.mem.span(key_env);
    if (key_hex.len != 64) {
        std.log.scoped(.timeseries).err("GEODE_TDE_KEY must be 64 hex chars for timeseries TDE", .{});
        return error.InvalidTsTdeKey;
    }
    var key: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&key, key_hex) catch {
        std.log.scoped(.timeseries).err("GEODE_TDE_KEY contains invalid hex", .{});
        return error.InvalidTsTdeKey;
    };
    return key;
}

/// SONNY-6590: where an empty plaintext store is moved before it is deleted.
const discarded_store_suffix = ".plaintext-discard";

fn removeDiscardedStore(allocator: std.mem.Allocator, data_dir: []const u8) !void {
    const discard = try std.fmt.allocPrint(allocator, "{s}{s}", .{ data_dir, discarded_store_suffix });
    defer allocator.free(discard);
    try std.Io.Dir.cwd().deleteTree(std.Io.Threaded.global_single_threaded.io(), discard);
}

/// SONNY-6590: `data_dir` holds a time-series store written in plaintext
/// (before time-series encryption followed `GEODE_TDE_KEY`) and the server
/// now runs with the key. Every graph gets a time-series store when it is
/// created, so this is every graph of an existing TDE deployment, nearly all
/// of them empty. An empty store is replaced: moved aside (one rename, so a
/// crash leaves either the old store or none) and deleted; the caller then
/// creates an encrypted one. A store that holds points is not migrated (the
/// engine cannot list its series) and the open fails with
/// `error.TimeseriesNotEncrypted`: the server will not keep plaintext data
/// under the key, and will not drop it either.
fn replaceEmptyPlaintextStore(allocator: std.mem.Allocator, engine_config: ts_storage.engine.Config, pool: *thread_pool.ThreadPool) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var plain_config = engine_config;
    plain_config.encryption_key = null;
    const points: u64 = blk: {
        var eng = try ts_storage.engine.Engine.init(allocator, plain_config, pool);
        defer eng.deinit();
        eng.mu.lockUncancelable(eng.io);
        defer eng.mu.unlock(eng.io);
        var n: u64 = eng.active_mem.load(.acquire).point_count.load(.acquire);
        // A replayed log can have started a flush.
        if (eng.flushing_mem) |mem| n += mem.point_count.load(.acquire);
        for (eng.man.segments.items) |seg| n += @max(seg.point_count, 1);
        break :blk n;
    };
    // The caller logs it (the server's startup, or the graph open).
    if (points != 0) return error.TimeseriesNotEncrypted;
    const discard = try std.fmt.allocPrint(allocator, "{s}{s}", .{ engine_config.data_dir, discarded_store_suffix });
    defer allocator.free(discard);
    try removeDiscardedStore(allocator, engine_config.data_dir);
    try std.Io.Dir.cwd().rename(engine_config.data_dir, std.Io.Dir.cwd(), discard, io);
    try removeDiscardedStore(allocator, engine_config.data_dir);
    try std.Io.Dir.cwd().createDirPath(io, engine_config.data_dir);
    std.log.scoped(.timeseries).info("replaced the empty plaintext time-series store '{s}' with an encrypted one (SONNY-6590)", .{engine_config.data_dir});
}

/// Minimum interval between opportunistic retention passes triggered from
/// the ingest path (GAP-0865 (c)). Keeps the prune scan off the per-insert
/// hot path while guaranteeing retention runs on any actively-ingesting
/// store without operator intervention.
const auto_prune_interval_ms: i64 = 60_000;

/// The top 32 bits of the id of a series outside the default tenant and graph
/// (`ts_scope`).
pub const scoped_id_tag: u128 = 0x7c6e_0de5 << 96;
pub const scoped_id_tag_mask: u128 = 0xffff_ffff << 96;

pub fn isScopedId(id: u128) bool {
    return id & scoped_id_tag_mask == scoped_id_tag;
}

pub const AssignHook = struct { ctx: *anyopaque, run: *const fn (*anyopaque) anyerror!void };

/// What a copy holds while it writes, so that its target cannot go away.
pub const AssignGuard = struct {
    ctx: *anyopaque,
    /// Fails, holding nothing, once the target is gone.
    enter: *const fn (*anyopaque) anyerror!void,
    leave: *const fn (*anyopaque) void,
};

const AssignWatch = struct {
    source: u128,
    /// Everything before this has been read.
    cursor: i64 = std.math.minInt(i64),
    late: std.ArrayList(Point) = .empty,
    failed: bool = false,
    /// The windows have read all there was. Every later append is behind.
    read_done: bool = false,
    late_turn: bool = false,
    /// Points the windows held, and points appended behind them.
    read: u64 = 0,
    noted: u64 = 0,
    /// Segments whose blocks of the source have been decoded once.
    verified: Verified = .empty,
};

/// Segment ids.
const Verified = std.AutoHashMapUnmanaged(u64, void);

/// The furthest from zero a timestamp of an engine-backed store may be. A flush
/// subtracts timestamps, and then those differences, in i64: within this bound
/// neither can overflow, in any order.
pub const max_timestamp: i64 = (1 << 61) - 1;

pub const Store = struct {
    allocator: std.mem.Allocator,
    /// One `copySeries` at a time. Taken before `store_mutex`.
    assign_mutex: std.Io.Mutex = std.Io.Mutex.init,
    /// The running copy, under `store_mutex`.
    assign_watch: ?*AssignWatch = null,
    /// The most points one window of a copy holds, ties aside.
    assign_window: usize = 65_536,
    /// Test seam: run between two windows, with the store unlocked.
    assign_hook: ?AssignHook = null,
    verify_hook: ?AssignHook = null,
    engine: ?*ts_storage.engine.Engine,
    pool: ?*thread_pool.ThreadPool,
    config: StoreConfig,
    /// The points of the in-memory store. Empty when an engine backs the
    /// store: every read then comes from the engine.
    series_cache: std.AutoHashMap(u128, *Series),
    // B0 bug-1 fix: serialize all access to `series_cache` (and the per-series
    // point ArrayLists it owns). Before native `geode.ts.*` GQL ingest landed,
    // the Store was only ever driven single-threaded; the QUIC server's
    // worker-thread pool can now drive concurrent inserts/reads, which raced the
    // unsynchronized cache. This is a NEW leaf-tier mutex below every other
    // geode lock (it touches no other lock). The non-recursive mutex means
    // public methods that call each other do so via private `*Unlocked` helpers
    // while holding the lock — never re-entrantly.
    //
    // Zig 0.16 retired `std.Thread.Mutex`; we use the Io-integrated
    // `std.Io.Mutex` + `std.Io.Threaded.global_single_threaded.io()` pattern
    // used everywhere else in geode (graph_store.zig, schema_provider.zig). The
    // `lockHere()`/`unlockHere()` helpers below keep the call sites readable.
    store_mutex: std.Io.Mutex = std.Io.Mutex.init,
    /// Durable store only: no point of the series is later than this. Set by
    /// the first backward lookup of a series, so that later ones start at its
    /// end and not at the i64 maximum. Guarded by `store_mutex`.
    newest: std.AutoHashMapUnmanaged(u128, i64) = .empty,
    // GAP-0865 (c): wall-clock ms of the last opportunistic retention pass
    // run from the ingest path. Guarded by `store_mutex`.
    last_auto_prune_ms: i64 = 0,

    pub fn init(allocator: std.mem.Allocator) Store {
        return .{
            .allocator = allocator,
            .engine = null,
            .pool = null,
            .config = .{},
            .series_cache = std.AutoHashMap(u128, *Series).init(allocator),
        };
    }

    pub fn initWithConfig(allocator: std.mem.Allocator, config: StoreConfig) !Store {
        if (config.data_dir == null) return init(allocator);

        // GAP-0865 (a): the durability posture decides what an engine
        // open/load failure means. Fail-closed (default) propagates the
        // error — corrupt on-disk state must be surfaced, never silently
        // replaced with an empty store. Best-effort is the explicit opt-in
        // to the legacy degrade-to-memory behaviour.
        return initDurable(allocator, config) catch |err| switch (config.durability) {
            .fail_closed => err,
            // SONNY-6590: plaintext data under the TDE key is never papered
            // over with an in-memory store.
            .best_effort => if (err == error.TimeseriesNotEncrypted) err else blk: {
                std.log.scoped(.timeseries).warn(
                    "timeseries engine open failed ({s}); best_effort configured — degrading to non-persistent in-memory store",
                    .{@errorName(err)},
                );
                break :blk init(allocator);
            },
        };
    }

    fn initDurable(allocator: std.mem.Allocator, config: StoreConfig) !Store {
        // We create a dedicated thread pool for the timeseries engine
        const pool_ptr = try allocator.create(thread_pool.ThreadPool);
        errdefer allocator.destroy(pool_ptr);

        pool_ptr.* = try thread_pool.ThreadPool.init(allocator, .{
            .min_threads = 2,
            .max_threads = 4,
            // 2026-06-08 idle-CPU fix: this is the EXT thread_pool (the engine's
            // init signature requires *thread_pool.ThreadPool), so it does NOT
            // inherit geode's wrapper default and would otherwise use the upstream
            // 250µs idle park — 4 workers spinning at ~4000 wakes/s each on an idle
            // server that never touches timeseries (the Store is created
            // unconditionally at startup; see src/server/main.zig). Workers wake on
            // task-submit signal regardless of this timeout, so park long.
            .idle_park_after_ns = 500 * std.time.ns_per_ms,
        });
        errdefer pool_ptr.deinit();

        const data_dir_owned = try std.fmt.allocPrint(allocator, "{s}/timeseries", .{config.data_dir.?});
        // ts_storage.engine.Engine.init may copy/own data_dir on success, but
        // on failure (e.g. error.FileNotFound) the owned slice would leak. The
        // errdefer below frees it on any failure path before Engine.init's
        // ownership transfer; we clear it manually on the success path.
        var data_dir_owned_for_errdefer: ?[]u8 = data_dir_owned;
        errdefer if (data_dir_owned_for_errdefer) |slc| allocator.free(slc);

        // GAP-0865 (a): the engine deliberately refuses to mkdir its own
        // data_dir; create `{data_dir}/timeseries` (and parents) here so a
        // FRESH directory opens durably instead of error.FileNotFound. This
        // closes the trap where a brand-new server silently degraded to a
        // memory-only store because nothing ever created the subdirectory.
        try std.Io.Dir.cwd().createDirPath(std.Io.Threaded.global_single_threaded.io(), data_dir_owned);
        // SONNY-6590: an empty plaintext store being replaced when a crash hit.
        if (config.encryption_key != null) try removeDiscardedStore(allocator, data_dir_owned);

        const engine_config = ts_storage.engine.Config{
            .data_dir = data_dir_owned,
            .max_memtable_points = config.chunk_config.max_points_per_chunk,
            // GAP-0865 (c): age-based retention window; pruned via
            // `runRetention` / the throttled ingest-path pass.
            .retention_max_age_ms = config.retention_max_age_ms,
            .retention_now_override = config.retention_now_override,
            // GAP-0865 (e): engine-level TDE (WAL + segments + manifest).
            .encryption_key = config.encryption_key,
        };

        const engine_ptr = try allocator.create(ts_storage.engine.Engine);
        errdefer allocator.destroy(engine_ptr);

        // SONNY-6590 / SONNY-6615: timeseries-storage 0.2.21 refuses, and
        // leaves untouched, a ts.wal it cannot decode (0.2.20 truncated it
        // to nothing, losing every point not yet flushed). Without the key,
        // an encrypted store is TimeseriesNeedsTdeKey. Under the key, a store
        // in plaintext (manifest, segment or WAL) goes to the empty-store
        // replacement, which refuses it (TimeseriesNotEncrypted) when it
        // holds points. WalAuthFailed (another key) and WalCorrupted
        // (mid-log damage) pass through as themselves and never reach the
        // replacement, which deletes.
        engine_ptr.* = ts_storage.engine.Engine.init(allocator, engine_config, pool_ptr) catch |err| blk: {
            if (config.encryption_key == null) {
                if (err == error.WalEncryptionMismatch) return error.TimeseriesNeedsTdeKey;
                return err;
            }
            const plaintext = err == error.UnexpectedPlaintextManifest or
                err == error.UnexpectedPlaintextSegment or
                err == error.WalEncryptionMismatch;
            if (!plaintext) return err;
            try replaceEmptyPlaintextStore(allocator, engine_config, pool_ptr);
            break :blk try ts_storage.engine.Engine.init(allocator, engine_config, pool_ptr);
        };
        // Engine.init succeeded; assume it took ownership of data_dir_owned.
        data_dir_owned_for_errdefer = null;
        errdefer {
            engine_ptr.deinit();
            allocator.free(engine_ptr.config.data_dir);
        }

        // GAP-0865 (b): in the default `.batch` durability mode the engine's
        // WAL is opened with manual_sync=true — WAL records are written
        // through to the file per append (crash-safe against process death)
        // but fsync'd ONLY by this background syncer (power-loss window
        // bounded by wal_sync_interval_ms, default 100ms). Geode previously
        // never started it, leaving the fsync window unbounded. The engine
        // is at its final heap address here, as the API requires.
        try engine_ptr.startBackgroundSyncer();

        return Store{
            .allocator = allocator,
            .engine = engine_ptr,
            .pool = pool_ptr,
            .config = config,
            .series_cache = std.AutoHashMap(u128, *Series).init(allocator),
        };
    }

    pub fn deinit(self: *Store) void {
        self.freeSeriesCache();
        self.series_cache.deinit();
        self.newest.deinit(self.allocator);

        if (self.engine) |eng| {
            // CANARY: REQ=REQ-SONNY-6619-TS-WAL-DIR-RELEASE; FEATURE="Timeseries"; ASPECT=WalDirHandleClosed; STATUS=TESTED; TEST=tests/test_sonny6619_offline.zig; OWNER=storage; UPDATED=2026-11-15
            // CANARY: REQ=REQ-SONNY-6615-TS-WAL-DIR-OWNER; FEATURE="Timeseries"; ASPECT=WalDirClosedOnce; STATUS=TESTED; TEST=tests/test_sonny6615_ts_wal_dir_close.zig; OWNER=storage; UPDATED=2026-11-15
            // timeseries-storage >= 0.2.22 closes the WAL directory that
            // `Engine.init` opened (SONNY-6619 / SONNY-6623). geode must not
            // close it again: the number is free by then and may already be
            // another thread's descriptor on the same directory (SONNY-6615).
            eng.deinit();
            self.allocator.free(eng.config.data_dir);
            self.allocator.destroy(eng);
            self.engine = null;
        }
        if (self.pool) |p| {
            p.deinit();
            self.allocator.destroy(p);
            self.pool = null;
        }
    }

    pub fn loadFromDisk(self: *Store) !void {
        // Engine's init() already replays WAL and loads segments.
        _ = self;
    }

    pub fn sync(self: *Store) !void {
        if (self.engine) |eng| {
            try eng.sync();
        }
    }

    /// GAP-0865: force a synchronous memtable flush — on return any
    /// accepted points have been sealed into an on-disk segment and the
    /// manifest published. No-op for the in-memory store.
    pub fn flush(self: *Store) !void {
        self.lockHere();
        defer self.unlockHere();
        if (self.engine) |eng| try eng.flush();
    }

    /// GAP-0865 (c): run a retention pass. Flushes the memtable (so freshly
    /// accepted-but-unflushed old points become prunable segments), then
    /// deletes every whole segment older than the configured
    /// `retention_max_age_ms` from disk and the manifest via the engine's
    /// `pruneExpired`. Returns the number of segments removed. A no-op
    /// (returns 0) when retention is not configured or the store is
    /// in-memory.
    ///
    /// Lock note: `store_mutex` is geode's tier-7 leaf lock; the engine's
    /// internal `mu` is library-internal and is already taken under
    /// `store_mutex` by every existing call path (appendPoints/queryPoints),
    /// so flush/pruneExpired here introduce no new ordering edge.
    pub fn runRetention(self: *Store) !u32 {
        self.lockHere();
        defer self.unlockHere();
        const eng = self.engine orelse return 0;
        if (self.config.retention_max_age_ms == null) return 0;
        try eng.flush();
        return try eng.pruneExpired();
    }

    fn freeSeriesCache(self: *Store) void {
        var it = self.series_cache.valueIterator();
        while (it.next()) |s_ptr| {
            const s = s_ptr.*;
            s.points.deinit(self.allocator);
            self.allocator.free(s.key.metric);
            self.allocator.destroy(s);
        }
        self.series_cache.clearRetainingCapacity();
    }

    fn hashKeyStatic(k: SeriesKey) u128 {
        if (k.id) |id| return id;
        var h1 = std.hash.Wyhash.init(0);
        h1.update(std.mem.asBytes(&k.device_id));
        h1.update(k.metric);
        const x1 = h1.final();
        var h2 = std.hash.Wyhash.init(0x517cc1b727220a95);
        h2.update(std.mem.asBytes(&k.device_id));
        h2.update(k.metric);
        const x2 = h2.final();
        return (@as(u128, x1) << 64) | @as(u128, x2);
    }

    pub fn hashKey(self: *Store, k: SeriesKey) u128 {
        _ = self;
        return hashKeyStatic(k);
    }

    // B0 bug-1 helpers: acquire/release `store_mutex` via the global
    // single-threaded io (the geode-wide std.Io.Mutex idiom).
    fn lockHere(self: *Store) void {
        self.store_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    }
    fn unlockHere(self: *Store) void {
        self.store_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    }

    pub fn insertMany(self: *Store, key: SeriesKey, pts: []const Point) !void {
        if (pts.len == 0) return;
        self.lockHere();
        defer self.unlockHere();
        return self.insertManyUnlocked(key, pts);
    }

    /// Keep for the running copy the points appended behind it. A failed
    /// append may leave points unnoted; copying again finds them.
    fn noteLateUnlocked(self: *Store, sid: u128, pts: []const Point) void {
        const watch = self.assign_watch orelse return;
        if (watch.source != sid) return;
        for (pts) |p| {
            if (p.ts >= watch.cursor) continue;
            watch.late.append(self.allocator, p) catch {
                watch.failed = true;
                continue;
            };
            watch.noted += 1;
        }
    }

    fn insertManyUnlocked(self: *Store, key: SeriesKey, pts: []const Point) !void {
        // A durable store caches nothing, so a write the engine refuses
        // leaves no point behind.
        if (self.engine) |eng| {
            for (pts) |point| {
                if (point.ts < -max_timestamp or point.ts > max_timestamp) return error.TimestampOutOfRange;
            }
            const engine_pts = @as([]const ts_storage.types.Point, @ptrCast(pts));
            const sid = self.hashKey(key);
            // Before the append: a failed one may still have kept points.
            if (self.newest.getPtr(sid)) |hint| {
                for (pts) |p| hint.* = @max(hint.*, p.ts);
            }
            try eng.appendPoints(sid, engine_pts);
            self.noteLateUnlocked(sid, pts);

            // GAP-0865 (c): opportunistic retention on the ingest path,
            // throttled to once per `auto_prune_interval_ms`, so a
            // configured retention window actually deletes expired
            // segments on a live server without a dedicated scheduler.
            // Prune-only (no forced flush): natural memtable rotation
            // seals segments; un-flushed points are pruned on a later
            // pass once their segment ages out. Errors are recorded, not
            // propagated — an ingest must not fail because a concurrent
            // prune hit a transient I/O error.
            if (self.config.retention_max_age_ms != null) {
                const now_ns = std.Io.Clock.Timestamp.now(
                    std.Io.Threaded.global_single_threaded.io(),
                    .real,
                ).raw.nanoseconds;
                const now_ms: i64 = @intCast(@divTrunc(now_ns, std.time.ns_per_ms));
                if (now_ms - self.last_auto_prune_ms >= auto_prune_interval_ms) {
                    self.last_auto_prune_ms = now_ms;
                    _ = eng.pruneExpired() catch |err| {
                        std.log.scoped(.timeseries).warn(
                            "opportunistic retention prune failed: {s}",
                            .{@errorName(err)},
                        );
                    };
                }
            }
            return;
        }

        const series = try self.getOrCreateSeriesUnlocked(key);
        try series.points.appendSlice(self.allocator, pts);
        self.noteLateUnlocked(self.hashKey(key), pts);

        keepNewest(&series.points);
    }

    /// Sort by timestamp and keep the last write of each, as the engine does.
    fn keepNewest(points: *std.ArrayList(Point)) void {
        // Stable, so writes of one timestamp stay in the order they came.
        std.mem.sort(Point, points.items, {}, timeLess);
        var n: usize = 0;
        for (points.items) |point| {
            if (n > 0 and points.items[n - 1].ts == point.ts) n -= 1;
            points.items[n] = point;
            n += 1;
        }
        points.shrinkRetainingCapacity(n);
    }

    fn timeLess(_: void, a: Point, b: Point) bool {
        return a.ts < b.ts;
    }

    pub fn last(self: *Store, key: SeriesKey) !?Point {
        self.lockHere();
        defer self.unlockHere();
        return self.lastUnlocked(key);
    }

    fn lastUnlocked(self: *Store, key: SeriesKey) !?Point {
        return self.atOrBeforeUnlocked(key, std.math.maxInt(i64));
    }

    pub fn valueBefore(self: *Store, key: SeriesKey, ts: i64) !?Point {
        self.lockHere();
        defer self.unlockHere();
        return self.valueBeforeUnlocked(key, ts);
    }

    fn valueBeforeUnlocked(self: *Store, key: SeriesKey, ts: i64) !?Point {
        if (ts == std.math.minInt(i64)) return null;
        return self.atOrBeforeUnlocked(key, ts - 1);
    }

    /// The window of a lookup's first pass is 2^10, and each pass widens it by
    /// four up to 2^62. The pass after that asks for the whole remaining range,
    /// so a lookup ends after at most this many.
    const lookup_passes = 28;

    fn lookupWidth(pass: usize) i64 {
        return @as(i64, 1) << @intCast(10 + 2 * pass);
    }

    /// The last point in the narrowest window `[anchor - width, hi]` that has
    /// one. The engine has no such query.
    fn lastInWindowsUnlocked(self: *Store, eng: *ts_storage.engine.Engine, sid: u128, anchor: i64, hi: i64) !?Point {
        const min_ts = std.math.minInt(i64);
        var metered = read_budget.MeteredAllocator{ .inner = self.allocator };
        var arena = std.heap.ArenaAllocator.init(metered.allocator());
        defer arena.deinit();
        for (0..lookup_passes) |pass| {
            try read_budget.check();
            const lo = if (pass + 1 == lookup_passes) min_ts else anchor -| lookupWidth(pass);
            _ = arena.reset(.retain_capacity);
            var iter = try eng.queryPoints(arena.allocator(), sid, lo, hi);
            try read_budget.check();
            var found: ?Point = null;
            var n: usize = 0;
            while (iter.next()) |pt| : (n += 1) {
                try poll(n);
                found = .{ .ts = pt.ts, .value = pt.value };
            }
            if (found != null or lo == min_ts) return found;
        }
        unreachable;
    }

    /// The latest point at or before `ts`.
    fn atOrBeforeUnlocked(self: *Store, key: SeriesKey, ts: i64) !?Point {
        const sid = self.hashKey(key);
        const eng = self.engine orelse {
            const s = self.series_cache.get(sid) orelse return null;
            const i = std.sort.upperBound(Point, s.points.items, ts, compareTs);
            return if (i == 0) null else s.points.items[i - 1];
        };
        const newest = self.newest.get(sid) orelse newest: {
            // Windows that end at the i64 maximum and start before now, so
            // that only a recent part of the series is read.
            const now_ns = std.Io.Clock.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .real).raw.nanoseconds;
            const now_ms: i64 = @intCast(@divTrunc(now_ns, std.time.ns_per_ms));
            const latest = try self.lastInWindowsUnlocked(eng, sid, now_ms, std.math.maxInt(i64)) orelse return null;
            try self.newest.put(self.allocator, sid, latest.ts);
            break :newest latest.ts;
        };
        const hi = @min(ts, newest);
        return self.lastInWindowsUnlocked(eng, sid, hi, hi);
    }

    /// The earliest point at or after `ts`.
    fn atOrAfterUnlocked(self: *Store, key: SeriesKey, ts: i64) !?Point {
        const sid = self.hashKey(key);
        const eng = self.engine orelse {
            const s = self.series_cache.get(sid) orelse return null;
            const i = std.sort.lowerBound(Point, s.points.items, ts, compareTs);
            return if (i == s.points.items.len) null else s.points.items[i];
        };
        const end = self.newest.get(sid) orelse std.math.maxInt(i64);
        if (ts > end) return null;
        var metered = read_budget.MeteredAllocator{ .inner = self.allocator };
        var arena = std.heap.ArenaAllocator.init(metered.allocator());
        defer arena.deinit();
        for (0..lookup_passes) |pass| {
            try read_budget.check();
            const hi = if (pass + 1 == lookup_passes) end else @min(ts +| lookupWidth(pass), end);
            _ = arena.reset(.retain_capacity);
            var iter = try eng.queryPoints(arena.allocator(), sid, ts, hi);
            try read_budget.check();
            if (iter.next()) |pt| return .{ .ts = pt.ts, .value = pt.value };
            if (hi == end) return null;
        }
        unreachable;
    }

    // CANARY: REQ=REQ-TS-SCOPE-002; FEATURE="TimeSeriesScope"; ASPECT=AssignOldSeries; STATUS=TESTED; TEST=tests/test_audit_ts_wire.zig; OWNER=timeseries; UPDATED=2026-12-22
    /// Add to `to` the points of `from` that it does not already hold, and
    /// return how many. Safe to run again after a failure or a crash.
    pub fn copySeries(self: *Store, from: SeriesKey, to: SeriesKey) !u64 {
        var copied: u64 = 0;
        try self.copySeriesInto(from, to, &copied);
        return copied;
    }

    // CANARY: REQ=REQ-TS-ASSIGN-WINDOWS-001; FEATURE="TimeSeriesAssign"; ASPECT=BoundedCopy; STATUS=TESTED; TEST=tests/test_audit_ps1_timeseries_bounds.zig; OWNER=timeseries; UPDATED=2026-12-22
    /// `copySeries` that also counts into `copied` when it fails part way. It
    /// copies one time window at a time, releases `store_mutex` in between, and
    /// polls the read scope before each.
    pub fn copySeriesInto(self: *Store, from: SeriesKey, to: SeriesKey, copied: *u64) !void {
        return self.copySeriesGuarded(from, to, copied, null);
    }

    /// `copySeriesInto` that holds `guard` around each window.
    pub fn copySeriesGuarded(self: *Store, from: SeriesKey, to: SeriesKey, copied: *u64, guard: ?AssignGuard) !void {
        // Retention can remove a point appended behind the copy before it is
        // copied. A second pass, which adds only what is missing, then succeeds.
        self.copyPass(from, to, copied, guard) catch |err| switch (err) {
            error.SeriesReadFailed => return self.copyPass(from, to, copied, guard),
            else => return err,
        };
    }

    fn copyPass(self: *Store, from: SeriesKey, to: SeriesKey, copied: *u64, guard: ?AssignGuard) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        while (!self.assign_mutex.tryLock()) {
            try read_budget.check();
            try std.Io.sleep(io, .fromMilliseconds(10), .awake);
        }
        defer self.assign_mutex.unlock(io);

        var watch = AssignWatch{ .source = self.hashKey(from) };
        self.lockHere();
        self.assign_watch = &watch;
        self.unlockHere();
        defer {
            self.lockHere();
            self.assign_watch = null;
            watch.late.deinit(self.allocator);
            watch.verified.deinit(self.allocator);
            self.unlockHere();
        }

        // Decode every block of the source once, with the store unlocked.
        if (self.engine) |eng| self.verifySegments(eng, watch.source, &watch.verified) catch |err| return readFailure(err);

        // A series written before the bound can hold a point the target may not:
        // then nothing of it is copied.
        if (self.engine != null) {
            for ([_][2]i64{ .{ std.math.minInt(i64), -max_timestamp - 1 }, .{ max_timestamp + 1, std.math.maxInt(i64) } }) |outside| {
                const points = self.queryRange(from, outside[0], outside[1], self.allocator) catch |err| return readFailure(err);
                defer self.allocator.free(points);
                if (points.len > 0) return error.TimestampOutOfRange;
            }
        }

        var metered = read_budget.MeteredAllocator{ .inner = self.allocator };
        while (try self.copyWindow(from, to, &watch, metered.allocator(), copied, guard)) {
            if (self.assign_hook) |hook| try hook.run(hook.ctx);
        }
    }

    /// One hold of the store: the next window of the source, or of the points
    /// appended behind it. False once there is neither.
    fn copyWindow(self: *Store, from: SeriesKey, to: SeriesKey, watch: *AssignWatch, allocator: std.mem.Allocator, copied: *u64, guard: ?AssignGuard) !bool {
        if (guard) |g| try g.enter(g.ctx);
        defer if (guard) |g| g.leave(g.ctx);
        self.lockHere();
        defer self.unlockHere();
        try read_budget.check();
        if (watch.failed) return error.OutOfMemory;

        const reading = self.assign_watch != null;
        if (watch.late.items.len > 0 and (watch.late_turn or !reading)) {
            watch.late_turn = false;
            try self.copyLateUnlocked(from, to, watch, allocator, copied);
            return reading or watch.late.items.len > 0;
        }
        if (!reading) return false;
        watch.late_turn = true;

        if (watch.read_done) {
            try self.checkAllReadUnlocked(watch);
            self.assign_watch = null;
            return watch.late.items.len > 0;
        }
        const window = (self.readWindowUnlocked(from, watch.cursor, &watch.verified, allocator) catch |err| return readFailure(err)) orelse {
            watch.cursor = std.math.maxInt(i64);
            watch.read_done = true;
            return true;
        };
        defer allocator.free(window.points);
        // The cursor moves on, or the copy fails.
        if (window.end < watch.cursor) return error.SeriesReadFailed;
        try self.insertMissingUnlocked(to, window.points, .keep, allocator, copied);
        watch.read += window.points.len + window.shadowed;

        if (window.end == std.math.maxInt(i64)) {
            watch.cursor = window.end;
            watch.read_done = true;
        } else watch.cursor = window.end + 1;
        return true;
    }

    /// Fails unless the windows and the late points account for every point the
    /// source holds, so that no fault in reading it passes for a full copy. The
    /// count can be lax while a compaction or a prune runs during the copy: what
    /// was read is then no longer all held, which leaves room for a lost point.
    fn checkAllReadUnlocked(self: *Store, watch: *AssignWatch) !void {
        var held = SeriesPoints{ .sid = watch.source };
        if (self.engine) |eng| {
            // A flush publishes its segment before it lets go of the memtable:
            // counted between the two, its points are counted twice.
            const io = std.Io.Threaded.global_single_threaded.io();
            while (true) {
                eng.mu.lockUncancelable(io);
                const flushing = eng.flushing_mem != null;
                eng.mu.unlock(io);
                if (!flushing) break;
                try read_budget.check();
                try std.Io.sleep(io, .fromMilliseconds(1), .awake);
            }
            walkEngine(eng, self.allocator, watch.source, std.math.minInt(i64), &watch.verified, &held) catch |err| return readFailure(err);
        } else if (self.series_cache.get(watch.source)) |s| {
            held.points = s.points.items.len;
        }
        if (watch.read + watch.noted < held.points) return error.SeriesReadFailed;
    }

    /// The points of one series, by the block headers and the memtables.
    const SeriesPoints = struct {
        sid: u128,
        points: u64 = 0,

        fn memory(self: *SeriesPoints, id: u128, points: []const ts_storage.types.Point) anyerror!void {
            if (id == self.sid) self.points += points.len;
        }

        fn block(self: *SeriesPoints, header: ts_storage.segment.BlockHeader) anyerror!void {
            if (header.series_id == self.sid) self.points += header.stats.count;
        }
    };

    /// Copy what `to` lacks at the timestamps of the first window of late
    /// points, and drop those. The source is read again, so that a point also
    /// written to `to` is not doubled and one the source holds twice stays so.
    fn copyLateUnlocked(self: *Store, from: SeriesKey, to: SeriesKey, watch: *AssignWatch, allocator: std.mem.Allocator, copied: *u64) !void {
        const late = watch.late.items;
        std.mem.sort(Point, late, {}, pointLess);
        const window = (self.readWindowUnlocked(from, late[0].ts, &watch.verified, allocator) catch |err| return readFailure(err)) orelse return error.SeriesReadFailed;
        defer allocator.free(window.points);

        var done: usize = 0;
        var i: usize = 0;
        var kept: usize = 0;
        for (window.points) |p| {
            if (done < late.len and late[done].ts < p.ts) return error.SeriesReadFailed;
            while (i < late.len and late[i].ts < p.ts) i += 1;
            if (i < late.len and late[i].ts == p.ts) {
                window.points[kept] = p;
                kept += 1;
                while (done < late.len and late[done].ts == p.ts) done += 1;
            }
        }
        // Every late point up to the window's end has to have been there.
        if (done == 0 or (done < late.len and late[done].ts <= window.end)) return error.SeriesReadFailed;
        try self.insertMissingUnlocked(to, window.points[0..kept], .replace, allocator, copied);
        watch.late.replaceRangeAssumeCapacity(0, done, &.{});
    }

    const Window = struct {
        /// In `pointLess` order, owned by the caller.
        points: []Point,
        /// Every point from the cursor up to here is in `points`.
        end: i64,
        /// Stored points passed over for a newer write of their timestamp.
        shadowed: u64,
    };

    /// About `assign_window` points of `key` from `cursor` on, or null when
    /// there are none. The range can hold no point and still not be the last.
    fn readWindowUnlocked(self: *Store, key: SeriesKey, cursor: i64, verified: *Verified, allocator: std.mem.Allocator) !?Window {
        try read_budget.check();
        const range = try self.planWindowUnlocked(key, cursor, verified, allocator) orelse return null;
        var shadowed: u64 = 0;
        const points = try self.collectUnlocked(key, range.first, range.end, self.assign_window, &shadowed, allocator);
        std.mem.sort(Point, points, {}, pointLess);
        const full = points.len >= self.assign_window;
        return .{ .points = points, .end = if (full) points[points.len - 1].ts else range.end, .shadowed = shadowed };
    }

    /// Where a block or a memtable's part of a series starts, from the cursor
    /// on, and how many points it has.
    const Held = struct {
        first: i64,
        count: u64,

        fn before(_: void, a: Held, b: Held) bool {
            return a.first < b.first;
        }
    };

    /// The range of the next window, from block headers and memtables alone.
    /// The engine decodes every block a range touches, so the range ends where
    /// the blocks it would touch hold more than a window. Blocks that start at
    /// one timestamp, or overlap because points came out of time order, are
    /// read together whatever they hold.
    fn planWindowUnlocked(self: *Store, key: SeriesKey, cursor: i64, verified: *Verified, allocator: std.mem.Allocator) !?struct { first: i64, end: i64 } {
        const sid = self.hashKey(key);
        const eng = self.engine orelse {
            const s = self.series_cache.get(sid) orelse return null;
            const items = s.points.items;
            const i = std.sort.lowerBound(Point, items, cursor, compareTs);
            if (i == items.len) return null;
            const last_in = i + @min(self.assign_window, items.len - i) - 1;
            const rest = last_in + 1 == items.len;
            return .{ .first = items[i].ts, .end = if (rest) std.math.maxInt(i64) else items[last_in].ts };
        };

        const Plan = struct {
            sid: u128,
            cursor: i64,
            held: std.ArrayList(Held) = .empty,
            allocator: std.mem.Allocator,

            fn memory(plan: *@This(), id: u128, points: []const ts_storage.types.Point) anyerror!void {
                if (id != plan.sid) return;
                var held = Held{ .first = std.math.maxInt(i64), .count = 0 };
                for (points) |p| {
                    if (p.ts < plan.cursor) continue;
                    held.first = @min(held.first, p.ts);
                    held.count += 1;
                }
                if (held.count > 0) try plan.held.append(plan.allocator, held);
            }

            fn block(plan: *@This(), header: ts_storage.segment.BlockHeader) anyerror!void {
                if (header.series_id != plan.sid or header.stats.max_ts < plan.cursor) return;
                try plan.held.append(plan.allocator, .{ .first = @max(header.stats.min_ts, plan.cursor), .count = header.stats.count });
            }
        };
        var plan = Plan{ .sid = sid, .cursor = cursor, .allocator = allocator };
        defer plan.held.deinit(allocator);
        try walkEngine(eng, allocator, sid, cursor, verified, &plan);

        const held = plan.held.items;
        if (held.len == 0) return null;
        std.mem.sort(Held, held, {}, Held.before);
        const first = held[0].first;
        var count: u64 = 0;
        for (held) |h| {
            count += h.count;
            if (count > self.assign_window and h.first > first) return .{ .first = first, .end = h.first - 1 };
        }
        return .{ .first = first, .end = std.math.maxInt(i64) };
    }

    /// Check the source's blocks before the copy takes the store. The file
    /// lease is held for one segment at a time: one compacted away meanwhile is
    /// passed over, and what replaced it is checked in the next round.
    fn verifySegments(self: *Store, eng: *ts_storage.engine.Engine, sid: u128, verified: *Verified) !void {
        const io = eng.io;
        for (0..3) |_| {
            var ids: std.ArrayList(u64) = .empty;
            defer ids.deinit(self.allocator);
            {
                eng.mu.lockUncancelable(io);
                defer eng.mu.unlock(io);
                for (eng.man.segments.items) |seg| {
                    if (!verified.contains(seg.id)) try ids.append(self.allocator, seg.id);
                }
            }
            if (ids.items.len == 0) return;
            for (ids.items) |id| {
                try read_budget.check();
                {
                    eng.query_files.lockSharedUncancelable(io);
                    defer eng.query_files.unlockShared(io);
                    const listed = listed: {
                        eng.mu.lockUncancelable(io);
                        defer eng.mu.unlock(io);
                        for (eng.man.segments.items) |seg| {
                            if (seg.id == id) break :listed seg;
                        }
                        continue;
                    };
                    var reader = try openSegment(eng, self.allocator, id);
                    defer reader.deinit();
                    try verifySegment(self.allocator, &reader, sid, listed.point_count);
                    try verified.put(eng.allocator, id, {});
                }
                if (self.verify_hook) |hook| try hook.run(hook.ctx);
            }
        }
    }

    fn openSegment(eng: *ts_storage.engine.Engine, allocator: std.mem.Allocator, id: u64) !ts_storage.segment.SegmentReader {
        const path = try ts_storage.segment.segmentPath(allocator, eng.config.data_dir, id);
        defer allocator.free(path);
        return ts_storage.segment.SegmentReader.initWithEncryption(allocator, path, if (eng.config.encryption_key) |k| .{
            .key = k,
            .graph_uuid = eng.man.ts_uuid,
            .segment_id = id,
        } else null);
    }

    /// Count every block and decode those of `sid`. Read from the start, not
    /// through the footer: neither the footer nor the headers are covered by
    /// the tag of an encrypted block. The manifest says how many points the
    /// segment has, unless it is from before it recorded that (0).
    fn verifySegment(allocator: std.mem.Allocator, reader: *ts_storage.segment.SegmentReader, sid: u128, point_count: u64) !void {
        var blocks = reader.iterator();
        var points: u64 = 0;
        var own: u32 = 0;
        while (try blocks.next()) |block| {
            try read_budget.check();
            points += block.header.stats.count;
            if (block.header.series_id != sid) continue;
            own += 1;
            try verifyBlock(allocator, block);
        }
        if (point_count != 0 and points != point_count) return error.BlockCorrupted;
        if (reader.footer != null) {
            const indexed = if (reader.findSeries(sid)) |hit| hit.count else 0;
            if (own != indexed) return error.BlockCorrupted;
        }
    }

    /// Give `visitor` every series of the memtables, then every block of every
    /// segment that reaches `from_ts`: all of them, or those of `series`.
    /// Appends, flushes and compactions go on meanwhile: the segment list and
    /// both memtables are taken under one lock, and the file lease keeps the
    /// listed files until they are read, as in `Engine.queryPoints`. With
    /// `verified`, a segment's blocks are decoded before its headers are seen.
    fn walkEngine(eng: *ts_storage.engine.Engine, allocator: std.mem.Allocator, series: ?u128, from_ts: i64, verified: ?*Verified, visitor: anytype) !void {
        const Visitor = @TypeOf(visitor);
        const io = eng.io;
        eng.query_files.lockSharedUncancelable(io);
        defer eng.query_files.unlockShared(io);

        var segments: std.ArrayList(ts_storage.manifest.SegmentMeta) = .empty;
        defer segments.deinit(allocator);
        {
            eng.mu.lockUncancelable(io);
            defer eng.mu.unlock(io);
            for (eng.man.segments.items) |seg| {
                if (seg.max_ts >= from_ts) try segments.append(allocator, seg);
            }
            const memory = std.meta.Child(Visitor).memory;
            try eng.active_mem.load(.acquire).forEachSeries(visitor, memory);
            if (eng.flushing_mem) |mem| try mem.forEachSeries(visitor, memory);
        }

        for (segments.items) |seg| {
            try read_budget.check();
            var reader = try openSegment(eng, allocator, seg.id);
            defer reader.deinit();
            if (verified) |v| {
                if (!v.contains(seg.id)) {
                    try verifySegment(allocator, &reader, series.?, seg.point_count);
                    try v.put(eng.allocator, seg.id, {});
                }
            }
            var blocks = reader.iterator();
            var remaining: u32 = std.math.maxInt(u32);
            if (series) |sid| {
                if (reader.findSeries(sid)) |hit| {
                    blocks.offset = hit.offset;
                    remaining = hit.count;
                } else if (reader.footer != null) continue;
            }
            while (remaining > 0) : (remaining -= 1) {
                const block = try blocks.next() orelse break;
                if (series) |sid| {
                    // The footer says these blocks are this series'.
                    if (reader.footer != null and block.header.series_id != sid) return error.BlockCorrupted;
                }
                try visitor.block(block.header);
            }
        }
    }

    /// A header is trusted only once its block has been decoded, which checks
    /// the CRC, or the tag, which does not cover the header.
    fn verifyBlock(allocator: std.mem.Allocator, block: ts_storage.segment.Block) !void {
        const stats = block.header.stats;
        if (stats.count == 0 or stats.min_ts > stats.max_ts) return error.BlockCorrupted;
        // An arena: the library frees its buffer twice when a decode fails.
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const points = try block.decodePoints(arena.allocator());
        // The windows of a copy are planned from the header, so every point has
        // to be where it says.
        if (points.len != stats.count or points[0].ts != stats.min_ts or points[points.len - 1].ts != stats.max_ts) return error.BlockCorrupted;
        for (points[1..], points[0 .. points.len - 1]) |p, prev| {
            if (p.ts < prev.ts) return error.BlockCorrupted;
        }
        var sum: i128 = 0;
        var lowest: i64 = std.math.maxInt(i64);
        var highest: i64 = std.math.minInt(i64);
        for (points) |p| {
            sum += p.value;
            lowest = @min(lowest, p.value);
            highest = @max(highest, p.value);
        }
        if (sum != stats.sum or lowest != stats.min_value or highest != stats.max_value) return error.BlockCorrupted;
        if (points[0].value != stats.first_value or points[points.len - 1].value != stats.last_value) return error.BlockCorrupted;
    }

    /// Insert the points of `source` (in `pointLess` order) that `to` lacks.
    /// Where `to` has another value at a timestamp, `held_value` says whether
    /// it stays.
    fn insertMissingUnlocked(self: *Store, to: SeriesKey, source: []Point, held_value: enum { keep, replace }, allocator: std.mem.Allocator, copied: *u64) !void {
        if (source.len == 0) return;
        const held = self.queryRangeUnlocked(to, source[0].ts, source[source.len - 1].ts, allocator) catch |err| return readFailure(err);
        defer allocator.free(held);
        std.mem.sort(Point, held, {}, pointLess);

        var missing: std.ArrayList(Point) = .empty;
        defer missing.deinit(allocator);
        var h: usize = 0;
        var i: usize = 0;
        while (i < source.len) {
            const at = source[i].ts;
            var end = i;
            while (end < source.len and source[end].ts == at) end += 1;
            const group = source[i..end];
            i = end;
            while (h < held.len and held[h].ts < at) h += 1;
            // A value the source does not have there is the target's own write.
            // Without one, what the target lacks is left from an earlier copy.
            var own = false;
            var k = h;
            while (k < held.len and held[k].ts == at) : (k += 1) {
                if (std.sort.binarySearch(Point, group, held[k], pointOrder) == null) own = true;
            }
            if (own and held_value == .keep) continue;
            for (group) |p| {
                while (h < held.len and pointLess({}, held[h], p)) h += 1;
                if (h < held.len and held[h].ts == p.ts and held[h].value == p.value) {
                    h += 1;
                } else try missing.append(allocator, p);
            }
        }

        var done: usize = 0;
        while (done < missing.items.len) {
            const batch = missing.items[done..@min(done + assign_batch, missing.items.len)];
            try self.insertManyUnlocked(to, batch);
            done += batch.len;
            copied.* += batch.len;
        }
    }

    /// A copy reads and writes; its caller must tell which failed.
    fn readFailure(err: anyerror) error{ OutOfMemory, ReadQueryCancelled, ReadQueryBudgetExceeded, SeriesReadFailed } {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ReadQueryCancelled => error.ReadQueryCancelled,
            error.ReadQueryBudgetExceeded => error.ReadQueryBudgetExceeded,
            else => error.SeriesReadFailed,
        };
    }

    /// Within the engine's batch limit.
    const assign_batch = 16_384;

    fn pointOrder(a: Point, b: Point) std.math.Order {
        if (a.ts != b.ts) return std.math.order(a.ts, b.ts);
        return std.math.order(a.value, b.value);
    }

    fn pointLess(_: void, a: Point, b: Point) bool {
        return if (a.ts == b.ts) a.value < b.value else a.ts < b.ts;
    }

    /// How many stored series have an id derived from `(device_id, metric)`
    /// alone, which is what the default tenant on the default graph has.
    pub fn countUnscopedSeries(self: *Store, allocator: std.mem.Allocator) !u64 {
        self.lockHere();
        defer self.unlockHere();
        var seen: std.AutoHashMapUnmanaged(u128, void) = .empty;
        defer seen.deinit(allocator);

        const eng = self.engine orelse {
            var it = self.series_cache.keyIterator();
            while (it.next()) |id| if (!isScopedId(id.*)) try seen.put(allocator, id.*, {});
            return seen.count();
        };
        const Count = struct {
            seen: *std.AutoHashMapUnmanaged(u128, void),
            allocator: std.mem.Allocator,

            fn memory(count: *@This(), id: u128, _: []const ts_storage.types.Point) anyerror!void {
                if (!isScopedId(id)) try count.seen.put(count.allocator, id, {});
            }

            fn block(count: *@This(), header: ts_storage.segment.BlockHeader) anyerror!void {
                if (!isScopedId(header.series_id)) try count.seen.put(count.allocator, header.series_id, {});
            }
        };
        var count = Count{ .seen = &seen, .allocator = allocator };
        try walkEngine(eng, allocator, null, std.math.minInt(i64), null, &count);
        return seen.count();
    }

    fn compareTs(ts: i64, p: Point) std.math.Order {
        return std.math.order(ts, p.ts);
    }

    /// Query the points in `[start_ts, end_ts]` — INCLUSIVE of both bounds in
    /// BOTH the durable engine path AND the in-memory cache path (B0 bug-2 fix).
    /// The durable engine (`eng.queryPoints`) is end-inclusive by lib contract;
    /// the in-memory branch was historically end-EXCLUSIVE (`p.ts < end_ts`),
    /// so the same query dropped a boundary point in cache mode but kept it in
    /// durable mode. Both branches now use `p.ts <= end_ts` so the two modes
    /// return identical slices.
    pub fn queryRange(self: *Store, key: SeriesKey, start_ts: i64, end_ts: i64, allocator: std.mem.Allocator) ![]Point {
        self.lockHere();
        defer self.unlockHere();
        return self.queryRangeUnlocked(key, start_ts, end_ts, allocator);
    }

    fn queryRangeUnlocked(self: *Store, key: SeriesKey, start_ts: i64, end_ts: i64, allocator: std.mem.Allocator) ![]Point {
        var shadowed: u64 = 0;
        return self.collectUnlocked(key, start_ts, end_ts, std.math.maxInt(usize), &shadowed, allocator);
    }

    /// The range, ended early once it holds `limit` points and the next one
    /// has a later timestamp.
    fn collectUnlocked(self: *Store, key: SeriesKey, start_ts: i64, end_ts: i64, limit: usize, shadowed: *u64, allocator: std.mem.Allocator) ![]Point {
        var points: std.ArrayList(Point) = .empty;
        errdefer points.deinit(allocator);

        if (self.engine) |eng| {
            const sid = self.hashKey(key);
            // Engine contract: every allocation for the returned iterator is
            // made on the arena passed to queryPoints and is reclaimed by
            // freeing that arena (the iterator has no deinit). Passing the
            // caller's raw allocator here leaked the iterator's heap/slice
            // allocations on every durable-path queryRange (found by the
            // GAP-0865 durability suite under std.testing.allocator).
            var metered = read_budget.MeteredAllocator{ .inner = self.allocator };
            var arena = std.heap.ArenaAllocator.init(metered.allocator());
            defer arena.deinit();
            try read_budget.check();
            var iter = try eng.queryPoints(arena.allocator(), sid, start_ts, end_ts);

            // timeseries-storage 0.2.27 returns every copy and has no count.
            const counts = @hasField(@TypeOf(iter.*), "superseded");
            var n: usize = 0;
            while (true) : (n += 1) {
                // Before `next`, which also counts the copies of the point it
                // returns, and the point that ends a window is read again.
                if (counts) shadowed.* = iter.superseded;
                const pt = iter.next() orelse {
                    if (counts) shadowed.* = iter.superseded;
                    break;
                };
                try poll(n);
                if (points.items.len >= limit and pt.ts != points.items[points.items.len - 1].ts) break;
                try points.append(allocator, .{ .ts = pt.ts, .value = pt.value });
            }
        } else {
            if (self.series_cache.get(self.hashKey(key))) |s| {
                for (s.points.items, 0..) |p, i| {
                    try poll(i);
                    if (p.ts >= start_ts and p.ts <= end_ts) {
                        if (points.items.len >= limit and p.ts != points.items[points.items.len - 1].ts) break;
                        try points.append(allocator, p);
                    }
                }
            }
        }
        return points.toOwnedSlice(allocator);
    }

    /// The points of `key`, oldest first, copied under `store_mutex`. A
    /// `*Series` must not leave the lock: a concurrent insert reallocates its
    /// points. A missing series is empty and is not added to the cache.
    pub fn copyPoints(self: *Store, key: SeriesKey, allocator: std.mem.Allocator) ![]Point {
        self.lockHere();
        defer self.unlockHere();
        return self.queryRangeUnlocked(key, std.math.minInt(i64), std.math.maxInt(i64), allocator);
    }

    /// The point at `ts`, or the closest one before it.
    pub fn pointAt(self: *Store, key: SeriesKey, ts: i64) !?Point {
        self.lockHere();
        defer self.unlockHere();
        return self.atOrBeforeUnlocked(key, ts);
    }

    /// The point at `ts`, or the closest one after it.
    pub fn pointFrom(self: *Store, key: SeriesKey, ts: i64) !?Point {
        self.lockHere();
        defer self.unlockHere();
        return self.atOrAfterUnlocked(key, ts);
    }

    fn getOrCreateSeriesUnlocked(self: *Store, key: SeriesKey) !*Series {
        const hk = self.hashKey(key);
        if (self.series_cache.get(hk)) |s| return s;

        const s = try self.allocator.create(Series);
        errdefer self.allocator.destroy(s);
        s.* = .{
            .key = .{
                .device_id = key.device_id,
                .metric = try self.allocator.dupe(u8, key.metric),
            },
            .points = .empty,
        };
        errdefer self.allocator.free(s.key.metric);

        try self.series_cache.put(hk, s);
        return s;
    }

    pub fn timeBucketAvg(
        self: *Store,
        key: SeriesKey,
        bucket_seconds: i64,
        start_ts: i64,
        end_ts: i64,
        allocator: std.mem.Allocator,
    ) ![]ts_lib.store.BucketAvgRow {
        self.lockHere();
        defer self.unlockHere();

        const steps = try stepCount(start_ts, end_ts, bucket_seconds);
        const points = try self.queryRangeUnlocked(key, start_ts, end_ts, allocator);
        defer allocator.free(points);

        var results: std.ArrayList(ts_lib.store.BucketAvgRow) = .empty;
        errdefer results.deinit(allocator);

        var pt_idx: usize = 0;

        for (0..steps) |i| {
            try poll(i);
            const current_bucket_start: i64 = @intCast(@as(i128, start_ts) + @as(i128, @intCast(i)) * bucket_seconds);
            const bucket_end = @as(i128, current_bucket_start) + bucket_seconds;
            var sum: i128 = 0;
            var count: i64 = 0;

            while (pt_idx < points.len and points[pt_idx].ts < bucket_end) {
                try poll(pt_idx);
                sum += points[pt_idx].value;
                count += 1;
                pt_idx += 1;
            }

            if (count > 0) {
                const avg: i64 = @intCast(@divTrunc(sum, count));
                try results.append(allocator, .{ .ts = current_bucket_start, .avg = avg });
            } else {
                try results.append(allocator, .{ .ts = current_bucket_start, .avg = null });
            }
        }

        return results.toOwnedSlice(allocator);
    }

    pub fn sampleBy(
        self: *Store,
        key: SeriesKey,
        interval_ms: i64,
        start_ts: i64,
        end_ts: i64,
        agg: ts_lib.store.Aggregation,
        allocator: std.mem.Allocator,
    ) ![]ts_lib.store.SampleRow {
        self.lockHere();
        defer self.unlockHere();

        const steps = try stepCount(start_ts, end_ts, interval_ms);
        const points = try self.queryRangeUnlocked(key, start_ts, end_ts, allocator);
        defer allocator.free(points);

        var results: std.ArrayList(ts_lib.store.SampleRow) = .empty;
        errdefer results.deinit(allocator);

        var pt_idx: usize = 0;

        for (0..steps) |i| {
            try poll(i);
            const current_bucket_start: i64 = @intCast(@as(i128, start_ts) + @as(i128, @intCast(i)) * interval_ms);
            const bucket_end = @as(i128, current_bucket_start) + interval_ms;

            var sum: i128 = 0;
            var count: i64 = 0;
            var min: i64 = std.math.maxInt(i64);
            var max: i64 = std.math.minInt(i64);
            var first: ?i64 = null;
            var last_val: ?i64 = null;

            while (pt_idx < points.len and points[pt_idx].ts < bucket_end) {
                try poll(pt_idx);
                const val = points[pt_idx].value;
                if (first == null) first = val;
                last_val = val;
                sum += val;
                count += 1;
                if (val < min) min = val;
                if (val > max) max = val;
                pt_idx += 1;
            }

            var result_val: ?i64 = null;
            if (count > 0) {
                switch (agg) {
                    .avg => result_val = @intCast(@divTrunc(sum, count)),
                    .sum => result_val = std.math.cast(i64, sum) orelse return error.ValueOutOfRange,
                    .min => result_val = min,
                    .max => result_val = max,
                    .count => result_val = count,
                    .first => result_val = first,
                    .last => result_val = last_val,
                }
            }

            try results.append(allocator, .{ .ts = current_bucket_start, .value = result_val });
        }

        return results.toOwnedSlice(allocator);
    }
};
pub const ChunkConfig = ts_lib.ChunkConfig;
pub const ChunkStorage = ts_lib.ChunkStorage;

// Re-export the external library's full namespace so advanced consumers
// (e.g. DTW, matrix profile, features) can reach sub-modules.
pub const lib = ts_lib;

// ---------------------------------------------------------------------------
// Tests -- verify that the external library types work through this wrapper.
// ---------------------------------------------------------------------------

//const std = @import("std");

test "ts: insert/order/last/asof" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();
    const key = SeriesKey{ .device_id = 1, .metric = "temp" };
    try st.insertMany(key, &.{ .{ .ts = 100, .value = 10 }, .{ .ts = 90, .value = 9 }, .{ .ts = 110, .value = 11 } });
    const l = (try st.last(key)).?;
    try std.testing.expect(l.ts == 110 and l.value == 11);
    const p = (try st.valueBefore(key, 105)).?;
    try std.testing.expect(p.ts == 100 and p.value == 10);
}

test "ts: timeBucketAvg basic" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();
    const key = SeriesKey{ .device_id = 1, .metric = "temp" };
    try st.insertMany(key, &.{ .{ .ts = 0, .value = 10 }, .{ .ts = 5, .value = 20 }, .{ .ts = 10, .value = 30 } });
    const out = try st.timeBucketAvg(key, 10, 0, 20, allocator);
    defer allocator.free(out);
    try std.testing.expect(out.len == 2);
    try std.testing.expect(out[0].ts == 0 and out[0].avg.? == 15);
    try std.testing.expect(out[1].ts == 10 and out[1].avg.? == 30);
}

test "ts: sampleBy aggregations" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();

    const key = SeriesKey{ .device_id = 1, .metric = "cpu" };
    try st.insertMany(key, &.{
        .{ .ts = 1000, .value = 10 },
        .{ .ts = 2000, .value = 20 },
        .{ .ts = 3000, .value = 30 },
        .{ .ts = 11000, .value = 40 },
        .{ .ts = 12000, .value = 50 },
    });

    // Test AVG aggregation
    const avg_result = try st.sampleBy(key, 10000, 0, 20000, .avg, allocator);
    defer allocator.free(avg_result);
    try std.testing.expect(avg_result.len == 2);
    try std.testing.expect(avg_result[0].value.? == 20); // avg of 10,20,30
    try std.testing.expect(avg_result[1].value.? == 45); // avg of 40,50

    // Test MIN aggregation
    const min_result = try st.sampleBy(key, 10000, 0, 20000, .min, allocator);
    defer allocator.free(min_result);
    try std.testing.expect(min_result[0].value.? == 10);
    try std.testing.expect(min_result[1].value.? == 40);

    // Test MAX aggregation
    const max_result = try st.sampleBy(key, 10000, 0, 20000, .max, allocator);
    defer allocator.free(max_result);
    try std.testing.expect(max_result[0].value.? == 30);
    try std.testing.expect(max_result[1].value.? == 50);

    // Test COUNT aggregation
    const count_result = try st.sampleBy(key, 10000, 0, 20000, .count, allocator);
    defer allocator.free(count_result);
    try std.testing.expect(count_result[0].value.? == 3);
    try std.testing.expect(count_result[1].value.? == 2);
}

test "ts: valueAt and lastValue" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();

    const key = SeriesKey{ .device_id = 1, .metric = "memory" };
    try st.insertMany(key, &.{
        .{ .ts = 1000, .value = 100 },
        .{ .ts = 2000, .value = 200 },
        .{ .ts = 3000, .value = 300 },
    });

    // Test lastValue
    const last = (try st.last(key)).?;
    try std.testing.expect(last.ts == 3000 and last.value == 300);

    // Test valueAt (exact match)
    const hk = st.hashKey(key);
    const series = st.series_cache.get(hk).?;
    const exact = series.valueAt(2000).?;
    try std.testing.expect(exact.ts == 2000 and exact.value == 200);

    // Test valueAt (interpolated/closest)
    const closest = series.valueAt(2500).?;
    try std.testing.expect(closest.ts == 2000 and closest.value == 200);
}

// ---------------------------------------------------------------------------
// GAP-0284: SUM/FIRST/LAST aggregation tests
// ---------------------------------------------------------------------------

test "ts: sampleBy SUM aggregation" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();

    const key = SeriesKey{ .device_id = 2, .metric = "bytes" };
    try st.insertMany(key, &.{
        .{ .ts = 1000, .value = 10 },
        .{ .ts = 2000, .value = 20 },
        .{ .ts = 3000, .value = 30 },
        .{ .ts = 11000, .value = 40 },
        .{ .ts = 12000, .value = 50 },
    });

    const result = try st.sampleBy(key, 10000, 0, 20000, .sum, allocator);
    defer allocator.free(result);

    // Bucket [0, 10000): points 10+20+30 = 60
    // Bucket [10000, 20000): points 40+50 = 90
    try std.testing.expect(result.len == 2);
    try std.testing.expectEqual(@as(i64, 60), result[0].value.?);
    try std.testing.expectEqual(@as(i64, 90), result[1].value.?);
}

test "ts: sampleBy FIRST aggregation" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();

    const key = SeriesKey{ .device_id = 2, .metric = "bytes" };
    try st.insertMany(key, &.{
        .{ .ts = 1000, .value = 10 },
        .{ .ts = 2000, .value = 20 },
        .{ .ts = 3000, .value = 30 },
        .{ .ts = 11000, .value = 40 },
        .{ .ts = 12000, .value = 50 },
    });

    const result = try st.sampleBy(key, 10000, 0, 20000, .first, allocator);
    defer allocator.free(result);

    // Bucket [0, 10000): first point value = 10
    // Bucket [10000, 20000): first point value = 40
    try std.testing.expect(result.len == 2);
    try std.testing.expectEqual(@as(i64, 10), result[0].value.?);
    try std.testing.expectEqual(@as(i64, 40), result[1].value.?);
}

test "ts: sampleBy LAST aggregation" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();

    const key = SeriesKey{ .device_id = 2, .metric = "bytes" };
    try st.insertMany(key, &.{
        .{ .ts = 1000, .value = 10 },
        .{ .ts = 2000, .value = 20 },
        .{ .ts = 3000, .value = 30 },
        .{ .ts = 11000, .value = 40 },
        .{ .ts = 12000, .value = 50 },
    });

    const result = try st.sampleBy(key, 10000, 0, 20000, .last, allocator);
    defer allocator.free(result);

    // Bucket [0, 10000): last point value = 30
    // Bucket [10000, 20000): last point value = 50
    try std.testing.expect(result.len == 2);
    try std.testing.expectEqual(@as(i64, 30), result[0].value.?);
    try std.testing.expectEqual(@as(i64, 50), result[1].value.?);
}

test "ts: sampleBy SUM/FIRST/LAST with empty bucket" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();

    const key = SeriesKey{ .device_id = 3, .metric = "gap" };
    // Points only in first bucket, second bucket empty
    try st.insertMany(key, &.{
        .{ .ts = 100, .value = 5 },
        .{ .ts = 200, .value = 15 },
    });

    const sum_result = try st.sampleBy(key, 1000, 0, 2000, .sum, allocator);
    defer allocator.free(sum_result);
    try std.testing.expect(sum_result.len == 2);
    try std.testing.expectEqual(@as(i64, 20), sum_result[0].value.?);
    try std.testing.expect(sum_result[1].value == null); // empty bucket

    const first_result = try st.sampleBy(key, 1000, 0, 2000, .first, allocator);
    defer allocator.free(first_result);
    try std.testing.expectEqual(@as(i64, 5), first_result[0].value.?);
    try std.testing.expect(first_result[1].value == null);

    const last_result = try st.sampleBy(key, 1000, 0, 2000, .last, allocator);
    defer allocator.free(last_result);
    try std.testing.expectEqual(@as(i64, 15), last_result[0].value.?);
    try std.testing.expect(last_result[1].value == null);
}

// ---------------------------------------------------------------------------
// GAP-0285: valueAt and timeBucketAvg dedicated tests
// ---------------------------------------------------------------------------

test "ts: valueAt — before first timestamp returns null" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();

    const key = SeriesKey{ .device_id = 4, .metric = "val" };
    try st.insertMany(key, &.{
        .{ .ts = 5000, .value = 50 },
        .{ .ts = 6000, .value = 60 },
    });

    const hk = st.hashKey(key);
    const series = st.series_cache.get(hk).?;

    // Timestamp before all points — binary search finds nothing before
    const result = series.valueAt(1000);
    try std.testing.expect(result == null);
}

test "ts: valueAt — after last timestamp returns last-before point" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();

    const key = SeriesKey{ .device_id = 4, .metric = "val" };
    try st.insertMany(key, &.{
        .{ .ts = 1000, .value = 10 },
        .{ .ts = 2000, .value = 20 },
        .{ .ts = 3000, .value = 30 },
    });

    const hk = st.hashKey(key);
    const series = st.series_cache.get(hk).?;

    // Timestamp after all points — returns last point (closest before)
    const result = series.valueAt(9999).?;
    try std.testing.expectEqual(@as(i64, 3000), result.ts);
    try std.testing.expectEqual(@as(i64, 30), result.value);
}

test "ts: valueAt — exact match returns exact point" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();

    const key = SeriesKey{ .device_id = 4, .metric = "val" };
    try st.insertMany(key, &.{
        .{ .ts = 1000, .value = 10 },
        .{ .ts = 2000, .value = 20 },
        .{ .ts = 3000, .value = 30 },
    });

    const hk = st.hashKey(key);
    const series = st.series_cache.get(hk).?;

    // Exact match on first, middle, and last
    const first = series.valueAt(1000).?;
    try std.testing.expectEqual(@as(i64, 1000), first.ts);
    try std.testing.expectEqual(@as(i64, 10), first.value);

    const mid = series.valueAt(2000).?;
    try std.testing.expectEqual(@as(i64, 2000), mid.ts);
    try std.testing.expectEqual(@as(i64, 20), mid.value);

    const end = series.valueAt(3000).?;
    try std.testing.expectEqual(@as(i64, 3000), end.ts);
    try std.testing.expectEqual(@as(i64, 30), end.value);
}

test "ts: valueAt — empty series returns null" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();

    const key = SeriesKey{ .device_id = 5, .metric = "empty" };
    // Create the series with zero points. insertMany short-circuits on
    // empty slices, so go straight through getOrCreateSeriesUnlocked to ensure
    // an empty-points series object exists in the cache.
    const series = try st.getOrCreateSeriesUnlocked(key);
    const result = series.valueAt(1000);
    try std.testing.expect(result == null);
}

test "ts: timeBucketAvg — empty range returns empty" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();

    const key = SeriesKey{ .device_id = 6, .metric = "empty_range" };
    try st.insertMany(key, &.{
        .{ .ts = 100, .value = 10 },
    });

    // end <= start → should return empty slice
    const result = try st.timeBucketAvg(key, 10, 100, 100, allocator);
    try std.testing.expectEqual(@as(usize, 0), result.len);

    // Also test reversed range
    const result2 = try st.timeBucketAvg(key, 10, 200, 100, allocator);
    try std.testing.expectEqual(@as(usize, 0), result2.len);
}

test "ts: timeBucketAvg — single-point bucket" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();

    const key = SeriesKey{ .device_id = 6, .metric = "single" };
    try st.insertMany(key, &.{
        .{ .ts = 5, .value = 42 },
    });

    // One bucket [0, 10) containing one point with value 42
    const result = try st.timeBucketAvg(key, 10, 0, 10, allocator);
    defer allocator.free(result);
    try std.testing.expectEqual(@as(usize, 1), result.len);
    try std.testing.expectEqual(@as(i64, 0), result[0].ts);
    try std.testing.expectEqual(@as(i64, 42), result[0].avg.?);
}

test "ts: timeBucketAvg — bucket with no points returns null avg" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();

    const key = SeriesKey{ .device_id = 6, .metric = "sparse" };
    try st.insertMany(key, &.{
        .{ .ts = 5, .value = 100 },
        // gap: no points in [10, 20)
        .{ .ts = 25, .value = 200 },
    });

    const result = try st.timeBucketAvg(key, 10, 0, 30, allocator);
    defer allocator.free(result);
    try std.testing.expectEqual(@as(usize, 3), result.len);
    try std.testing.expectEqual(@as(i64, 100), result[0].avg.?); // bucket [0,10)
    try std.testing.expect(result[1].avg == null); // bucket [10,20) — empty
    try std.testing.expectEqual(@as(i64, 200), result[2].avg.?); // bucket [20,30)
}

test "ts: timeBucketAvg — boundary: point exactly at bucket start" {
    const allocator = std.testing.allocator;
    var st = Store.init(allocator);
    defer st.deinit();

    const key = SeriesKey{ .device_id = 6, .metric = "boundary" };
    try st.insertMany(key, &.{
        .{ .ts = 0, .value = 10 },
        .{ .ts = 10, .value = 20 },
        .{ .ts = 20, .value = 30 },
    });

    // Buckets: [0,10), [10,20), [20,30)
    // ts=0 in bucket 0, ts=10 in bucket 1, ts=20 in bucket 2
    const result = try st.timeBucketAvg(key, 10, 0, 30, allocator);
    defer allocator.free(result);
    try std.testing.expectEqual(@as(usize, 3), result.len);
    try std.testing.expectEqual(@as(i64, 10), result[0].avg.?);
    try std.testing.expectEqual(@as(i64, 20), result[1].avg.?);
    try std.testing.expectEqual(@as(i64, 30), result[2].avg.?);
}

// ---------------------------------------------------------------------------
// GAP-0292: Persistence round-trip test via wrapper
// ---------------------------------------------------------------------------

test "ts: persist-restart-query via StoreConfig" {
    const allocator = std.testing.allocator;

    // SONNY-6348: a private, randomly named directory (std.testing.tmpDir,
    // under .zig-cache/tmp), not a predictable /tmp/geode_ts_persist_<pid>
    // that was deleted and recreated whoever owned it.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [128]u8 = undefined;
    const test_dir = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const tio = std.Io.Threaded.global_single_threaded.io();
    // ts_storage.engine.Engine.init requires both the parent data_dir AND
    // its internal /timeseries subdir to exist before construction.
    var ts_subdir_buf: [192]u8 = undefined;
    const ts_subdir = try std.fmt.bufPrint(&ts_subdir_buf, "{s}/timeseries", .{test_dir});
    try std.Io.Dir.cwd().createDirPath(tio, ts_subdir);

    const key = SeriesKey{ .device_id = 7, .metric = "voltage" };

    // Phase 1: insert and deinit (flush to disk).
    {
        var st = try Store.initWithConfig(allocator, .{
            .data_dir = test_dir,
            .chunk_config = .{ .max_points_per_chunk = 10 },
        });
        defer st.deinit();

        try st.insertMany(key, &.{
            .{ .ts = 100, .value = 220 },
            .{ .ts = 200, .value = 221 },
            .{ .ts = 300, .value = 219 },
        });
    }

    // Phase 2: reload and verify.
    {
        var st2 = try Store.initWithConfig(allocator, .{
            .data_dir = test_dir,
            .chunk_config = .{ .max_points_per_chunk = 10 },
        });
        defer st2.deinit();

        try st2.loadFromDisk();

        const last = try st2.last(key);
        try std.testing.expect(last != null);
        try std.testing.expectEqual(@as(i64, 300), last.?.ts);
        try std.testing.expectEqual(@as(i64, 219), last.?.value);
    }
}

test "ts: StoreConfig re-export available" {
    // Verify that StoreConfig, ChunkConfig, ChunkStorage are accessible through the wrapper.
    const cfg = StoreConfig{ .data_dir = null };
    try std.testing.expect(cfg.data_dir == null);
    const cc = ChunkConfig{};
    try std.testing.expect(cc.retention_days == 30);
}
