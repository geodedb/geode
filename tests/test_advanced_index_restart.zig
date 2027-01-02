// ADVANCED-INDEX-RESTART — an HNSW index that exists only until the process exits.
//
// VERIFIED READ-ONLY AGAINST 1459b456 BEFORE THE FIX:
//
//   `CREATE INDEX … USING vector` builds a real advanced (HNSW) index through
//   `statement_dispatcher.ensureAdvancedRuntimeIndex`, and that is the ONLY
//   call site. Nothing rebuilds advanced indexes when the catalog is reloaded,
//   so after a restart:
//
//       SHOW INDEXES                              -> still lists the index
//       index_manager.findAdvancedVectorIndexForProperty("emb")  -> null
//       RETURN knn('emb', vectorf32([...]), 3, 'l2')             -> correct rows
//
//   Correct rows, because `evalVectorKnn` falls back to a brute-force
//   `scanVectorKnn` over every node when no index is registered. The result set
//   is therefore indistinguishable from the indexed one — the only observable
//   is that the index instance is gone and every query is O(n). That is what
//   makes this silent: the database advertises an index it is not using.
//
//   The metric had a second, worse edge. `IndexInfo` carried no metric at all,
//   so `WITH (metric = 'cosine')` was validated at DDL time, threaded into the
//   runtime wrapper, and then existed nowhere on disk. Any rebuild that guessed
//   would have rebuilt a cosine index with an L2 graph — WORSE recall than the
//   brute-force scan it replaced. The metric is now persisted so the rebuilt
//   index is the index the DDL asked for.
//
// WHAT THESE TESTS PIN (contract, not implementation):
//
//   1. After a restart, the first knn()/vector_knn() query on an indexed
//      property leaves a REGISTERED advanced vector index behind — asserted on
//      index-manager state, not on rows, because the brute-force fallback
//      returns the same rows.
//   2. The rebuilt index carries the metric the DDL recorded, across the
//      restart, for l2 / cosine / dot_product.
//   3. The rebuilt index is POPULATED (its entry count matches the stored
//      vectors), so it is a real index and not an empty shell that quietly
//      falls back on every search.
//   4. The ENG-3912 dimension guard is armed by the rebuild, so a mixed-dimension
//      write is still refused after the restart.
//   5. A property with no catalog index does NOT acquire one (the guard against
//      "fix it by building an index for everything").
//
// CANARY: REQ=REQ-ADVANCED-INDEX-RESTART-REBUILD; FEATURE="VectorIndex"; ASPECT=LazyRebuildAfterRestart; STATUS=TESTED; TEST=tests/test_advanced_index_restart.zig; OWNER=index; UPDATED=2026-08-25
// CANARY: REQ=REQ-ADVANCED-INDEX-RESTART-REBUILD; FEATURE="SchemaCatalog"; ASPECT=VectorMetricPersistence; STATUS=TESTED; TEST=tests/test_advanced_index_restart.zig; OWNER=catalog; UPDATED=2026-08-25

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");

const execution = geode.execution;
const graph_store = geode.graph_store;
const index_manager = geode.index_manager;

fn tmpDirRealpathAlloc(allocator: std.mem.Allocator, tmp_sub_path: []const u8) ![]u8 {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = std.process.currentPath(std.Io.Threaded.global_single_threaded.io(), &cwd_buf) catch return error.GetCwdFailed;
    var actual_len = cwd_len;
    while (actual_len > 0 and cwd_buf[actual_len - 1] == 0) : (actual_len -= 1) {}
    return std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/{s}", .{ cwd_buf[0..actual_len], tmp_sub_path });
}

/// Same store-level restart harness as tests/test_eng3912_dim_pinning.zig: tear
/// the process-global engine state down and bring it back up against the SAME
/// data dir, so the catalog really is reloaded from `geode_catalog.dat`.
const Harness = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    data_dir: []u8,
    session: execution.SessionState,
    ctx: execution.ExecutionContext,

    pub fn init(allocator: std.mem.Allocator) !Harness {
        execution.cleanupCatalogInstance();
        index_manager.cleanupGlobalIndexManager();
        graph_store.deinitGlobalStore();

        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        const data_dir = try tmpDirRealpathAlloc(allocator, &tmp.sub_path);
        errdefer allocator.free(data_dir);

        graph_store.setDataDirOverride(allocator, data_dir);
        _ = graph_store.getGlobalStore(allocator);
        const catalog = try execution.ensureCatalogInstance(allocator);

        return .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .tmp = tmp,
            .data_dir = data_dir,
            .session = execution.SessionState.init(allocator),
            .ctx = execution.ExecutionContext{ .catalog = catalog },
        };
    }

    pub fn deinit(self: *Harness) void {
        self.session.deinit();
        execution.cleanupCatalogInstance();
        index_manager.cleanupGlobalIndexManager();
        graph_store.deinitGlobalStore();
        graph_store.setDataDirOverride(self.allocator, null);
        self.allocator.free(self.data_dir);
        self.arena.deinit();
        self.tmp.cleanup();
    }

    pub fn restart(self: *Harness) !void {
        self.session.deinit();
        execution.cleanupCatalogInstance();
        index_manager.cleanupGlobalIndexManager();
        graph_store.deinitGlobalStore();

        _ = graph_store.getGlobalStore(self.allocator);
        const catalog = try execution.ensureCatalogInstance(self.allocator);
        self.session = execution.SessionState.init(self.allocator);
        self.ctx = execution.ExecutionContext{ .catalog = catalog };
    }

    pub fn exec(self: *Harness, query: []const u8) !execution.ExecutionResult {
        self.ctx.session_state = &self.session;
        const aa = self.arena.allocator();
        var parsed = try geode.parseGqlOptions(query, aa, .{});
        defer parsed.deinit();
        return execution.executeStatementWithContext(aa, parsed.program.statements[0], self.ctx);
    }

    pub fn run(self: *Harness, query: []const u8) !void {
        _ = try self.exec(query);
    }
};

/// The observable: is an advanced vector index REGISTERED for this property?
/// A correct row set proves nothing here — `scanVectorKnn` produces the same
/// rows with no index at all.
fn indexNameForProperty(property: []const u8) ?[]const u8 {
    const mgr = index_manager.getGlobalIndexManager() orelse return null;
    return mgr.findAdvancedVectorIndexForProperty(property);
}

const VectorF32 = geode.types.vector.VectorF32;
const VectorIndexWrapper = geode.index.advanced_types_index.VectorIndexWrapper;

/// SONNY-6703: a vector index is keyed by its graph and name at runtime
/// (`index_manager.runtimeKey`); the tests name it by its catalog name.
fn keyOf(mgr: *index_manager.IndexManager, index_name: []const u8) []const u8 {
    var it = mgr.advanced_property_indexes.keyIterator();
    while (it.next()) |key_ptr| {
        const key = key_ptr.*;
        if (std.mem.eql(u8, key, index_name)) return key;
        if (std.mem.indexOfScalar(u8, key, 0x1f)) |sep| {
            if (std.mem.eql(u8, key[sep + 1 ..], index_name)) return key;
        }
    }
    return index_name;
}

/// The catalog name inside a runtime key.
fn plainName(key: []const u8) []const u8 {
    const sep = std.mem.indexOfScalar(u8, key, 0x1f) orelse return key;
    return key[sep + 1 ..];
}

fn wrapperFor(index_name: []const u8) !*VectorIndexWrapper {
    const mgr = index_manager.getGlobalIndexManager() orelse return error.NoIndexManager;
    return mgr.advanced_vector_indexes.get(keyOf(mgr, index_name)) orelse error.IndexNotBuilt;
}

/// How many entries the BUILT index actually answers with. `scanVectorKnn`
/// cannot reach this — it goes straight to the manager's index instance — so a
/// non-zero count here proves the rebuilt index was populated rather than
/// registered empty and silently falling back on every search.
fn indexedNeighbourCount(index_name: []const u8, query: []const f32, k: u32) !usize {
    const mgr = index_manager.getGlobalIndexManager() orelse return error.NoIndexManager;
    const results = try mgr.queryAdvancedVectorIndexWithMetric(
        keyOf(mgr, index_name),
        VectorF32.fromSlice(query),
        k,
        (try wrapperFor(index_name)).metric,
    );
    defer mgr.allocator.free(results);
    return results.len;
}

// One harness for the whole file: the hnsw library keeps a worker pool alive
// across index lifetimes, so per-test store re-init tears global state out from
// under parked pool threads (same reason as tests/test_eng3912_dim_pinning.zig).
test "ADVANCED-INDEX-RESTART: the HNSW index comes back after a restart, with its metric and contents" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();

    _ = try h.exec("CREATE GRAPH air_g");
    _ = try h.exec("USE GRAPH air_g");

    // Three indexes so the metric assertions cannot pass by defaulting.
    _ = try h.exec("CREATE (:AirL {emb_l: vectorf32([1.0,0.0,0.0])})");
    _ = try h.exec("CREATE (:AirL {emb_l: vectorf32([0.0,1.0,0.0])})");
    _ = try h.exec("CREATE (:AirL {emb_l: vectorf32([0.0,0.0,1.0])})");
    _ = try h.exec("CREATE (:AirC {emb_c: vectorf32([1.0,2.0])})");
    _ = try h.exec("CREATE (:AirD {emb_d: vectorf32([3.0,4.0])})");

    _ = try h.exec("CREATE INDEX air_l ON AirL (emb_l) USING vector WITH (metric = 'l2')");
    _ = try h.exec("CREATE INDEX air_c ON AirC (emb_c) USING vector WITH (metric = 'cosine')");
    _ = try h.exec("CREATE INDEX air_d ON AirD (emb_d) USING HNSW WITH (metric = 'dot_product')");

    // Baseline: the DDL really did build them in this process.
    try testing.expect(indexNameForProperty("emb_l") != null);
    try testing.expectEqual(VectorIndexWrapper.DistanceMetric.l2, (try wrapperFor("air_l")).metric);
    try testing.expectEqual(VectorIndexWrapper.DistanceMetric.cosine, (try wrapperFor("air_c")).metric);
    try testing.expectEqual(VectorIndexWrapper.DistanceMetric.dot_product, (try wrapperFor("air_d")).metric);

    const rows_before = (try h.exec("MATCH (n:AirL) RETURN knn('emb_l', vectorf32([1.0,0.0,0.0]), 3, 'l2')")).rows.len;
    try testing.expect(rows_before > 0);

    try h.restart();
    _ = try h.exec("USE GRAPH air_g");

    // The catalog survived — SHOW INDEXES still advertises all three.
    const shown = try h.exec("SHOW INDEXES");
    var seen: usize = 0;
    for (shown.rows) |row| {
        if (row.len == 0) continue;
        const name = switch (row[0]) {
            .Str => |s| s,
            else => continue,
        };
        if (std.mem.eql(u8, name, "air_l") or std.mem.eql(u8, name, "air_c") or std.mem.eql(u8, name, "air_d")) seen += 1;
    }
    try testing.expectEqual(@as(usize, 3), seen);

    // KEY ASSERTION (RED before the fix: null — nothing rebuilds advanced
    // indexes on catalog reload, so knn() silently brute-force scanned).
    const rows_after = (try h.exec("MATCH (n:AirL) RETURN knn('emb_l', vectorf32([1.0,0.0,0.0]), 3, 'l2')")).rows.len;
    try testing.expectEqual(rows_before, rows_after);

    const rebuilt = indexNameForProperty("emb_l") orelse {
        std.debug.print(
            "\n[ADVANCED-INDEX-RESTART] no advanced vector index registered for 'emb_l' after restart + knn(): the query brute-force scanned\n",
            .{},
        );
        return error.AdvancedIndexNotRebuilt;
    };
    try testing.expectEqualStrings("air_l", plainName(rebuilt));

    // The rebuilt index is POPULATED, not an empty shell that falls back on
    // every search.
    {
        // Dimension adopted from the stored vectors rather than left at 0 (an
        // index created but never populated keeps dimension 0 and a null hnsw
        // handle, and answers every search with an empty slice).
        const wrapper = try wrapperFor("air_l");
        try testing.expectEqual(@as(u16, 3), wrapper.dimension);
        try testing.expect(wrapper.hnsw_index != null);
        try testing.expectEqual(
            @as(usize, 3),
            try indexedNeighbourCount("air_l", &[_]f32{ 1.0, 0.0, 0.0 }, 3),
        );
    }

    // THE METRIC survives the restart. Before this fix `IndexInfo` had no
    // metric field at all, so a rebuild could only have guessed `.l2` — which
    // for the cosine index would have been WORSE than the brute-force scan it
    // replaced.
    _ = try h.exec("MATCH (n:AirC) RETURN knn('emb_c', vectorf32([1.0,2.0]), 1, 'cosine')");
    try testing.expectEqual(VectorIndexWrapper.DistanceMetric.cosine, (try wrapperFor("air_c")).metric);

    _ = try h.exec("MATCH (n:AirD) RETURN knn('emb_d', vectorf32([3.0,4.0]), 1, 'dot')");
    try testing.expectEqual(VectorIndexWrapper.DistanceMetric.dot_product, (try wrapperFor("air_d")).metric);

    // The rebuild is IDEMPOTENT: a second query does not drop and rebuild.
    const mgr = index_manager.getGlobalIndexManager() orelse return error.NoIndexManager;
    const rebuilds_before = mgr.statistics.rebuild_count;
    _ = try h.exec("MATCH (n:AirL) RETURN knn('emb_l', vectorf32([1.0,0.0,0.0]), 3, 'l2')");
    _ = try h.exec("MATCH (n:AirL) RETURN knn('emb_l', vectorf32([0.0,1.0,0.0]), 3, 'l2')");
    try testing.expectEqual(rebuilds_before, mgr.statistics.rebuild_count);

    // The ENG-3912 dimension guard must be armed by the rebuild too — an index
    // that is back must enforce what it enforced before the restart.
    try testing.expectError(
        error.VectorDimensionMismatch,
        h.exec("CREATE (:AirL {emb_l: vectorf32([1.0,2.0])})"),
    );

    // Guard against "fix it by building an index for everything": a property
    // with no catalog index acquires none.
    _ = try h.exec("CREATE (:AirNone {emb_n: vectorf32([1.0,2.0])})");
    _ = try h.exec("MATCH (n:AirNone) RETURN knn('emb_n', vectorf32([1.0,2.0]), 1, 'l2')");
    try testing.expect(indexNameForProperty("emb_n") == null);
}

// ===========================================================================
// geode#875 — bounded-node-cache blindness in the backfill AND the scan.
//
// VERIFIED READ-ONLY against this branch before the fix:
//
//   RC-2: `IndexManager.populateAdvancedIndex` (src/index/index_manager.zig
//     :1998-2019) iterates `store.nodes.iterator()` — the RESIDENT node cache
//     only. The EDGE half of the SAME function was already fixed to enumerate
//     the COMPLETE id set via `store.allEdgeIds()` + `store.getEdgePtrHydrated()`
//     (:2011-2018); the NODE half was never given the twin
//     `store.getAllNodes()` + `store.getNodePtrHydrated()` treatment. After a
//     restart the resident node cache is EMPTY (it fills only on access), so a
//     rebuild/backfill over the resident iterator inserts ~nothing and the
//     index is a populated-count-0 shell.
//
//   RC-3: the brute-force fallback `scanVectorKnn` (src/eval.zig:2476) snapshots
//     `store.nodes.snapshotKeys()` — RESIDENT ONLY, same blindness. So when the
//     empty index (RC-2) falls through to the scan, the scan is ALSO blind and
//     the query answers [] with SQLSTATE 00000: a silent wrong answer.
//
//   RC-9: the restart tests ABOVE seed only a handful of nodes AND run a warming
//     `MATCH (n:AirL) …` before the knn, which HYDRATES those nodes back into
//     the resident cache — so the resident iterator happens to see them and the
//     defect is masked. The tests below deliberately (a) never run a warming
//     MATCH before the first knn/CREATE INDEX after restart, and (b) drive the
//     knn as a BARE `RETURN knn(...)` (no MATCH row source to warm the cache),
//     so the ONLY way the answer can be correct is if the backfill/scan reaches
//     the durable engine rather than the resident mirror.
//
// The correct-answer contract is scale-invariant, so it is pinned at small,
// fast scale (a few dozen nodes) — the eviction/cold-cache mechanism, not row
// count, is what exposes the bug, and a cold cache after restart is empty at
// ANY scale.
//
// CANARY: REQ=REQ-GEODE-875-BACKFILL-BOUNDED-CACHE; FEATURE="VectorIndex"; ASPECT=BackfillEnumeratesFullNodeSet; STATUS=TESTED; TEST=tests/test_advanced_index_restart.zig; OWNER=index; UPDATED=2026-08-31
// CANARY: REQ=REQ-GEODE-875-KNN-SCAN-BOUNDED-CACHE; FEATURE="VectorKnn"; ASPECT=ScanEnumeratesFullNodeSet; STATUS=TESTED; TEST=tests/test_advanced_index_restart.zig; OWNER=eval; UPDATED=2026-08-31

const Value = geode.value_types.Value;

/// The id list a `RETURN knn(...)` projected, or an empty slice when the query
/// answered [] (the silent-wrong-answer shape RC-2/RC-3 produce).
fn knnIds(res: execution.ExecutionResult) ![]Value {
    if (res.rows.len == 0 or res.rows[0].len == 0) return &.{};
    return switch (res.rows[0][0]) {
        .List => |items| items,
        else => error.ExpectedKnnList,
    };
}

fn idsContain(ids: []Value, want: i64) bool {
    for (ids) |v| {
        const got: i64 = switch (v) {
            .Int => |i| i,
            .BigInt => |i| i,
            else => continue,
        };
        if (got == want) return true;
    }
    return false;
}

fn nodeIdOf(h: *Harness, query: []const u8) !i64 {
    const res = try h.exec(query);
    if (res.rows.len == 0 or res.rows[0].len == 0) return error.NoNodeId;
    return switch (res.rows[0][0]) {
        .Int => |i| i,
        .BigInt => |i| i,
        else => error.ExpectedNodeId,
    };
}

/// Neighbour count answered by the BUILT index (0 if the index is an empty
/// shell / dimension-0 / not built), swallowing the query error so a red run
/// reports "0 indexed" rather than an opaque error.
fn indexedCountOrZero(index_name: []const u8, query: []const f32, k: u32) usize {
    return indexedNeighbourCount(index_name, query, k) catch 0;
}

/// Seed `n` :V875 nodes with a 2-D vector emb = [i, 0]. Returns the engine id of
/// the node whose emb is `[target, 0]` (its i == target), captured BEFORE any
/// restart. The MATCH used to capture it warms only THAT node — the true NN of a
/// [target,0] probe lives in it, so a resident-only scan would still have to see
/// the rest to know it is nearest, and the cold-cache tests restart afterwards.
fn seedV875(h: *Harness, n: usize, target: usize) !i64 {
    var i: usize = 0;
    while (i < n) : (i += 1) {
        var buf: [128]u8 = undefined;
        try h.run(try std.fmt.bufPrint(
            &buf,
            "CREATE (:V875 {{i: {d}, emb: vectorf32([{d}.0, 0.0])}})",
            .{ i, i },
        ));
    }
    var qbuf: [96]u8 = undefined;
    return nodeIdOf(h, try std.fmt.bufPrint(&qbuf, "MATCH (n:V875 {{i: {d}}}) RETURN id(n)", .{target}));
}

// RC-3 — the brute-force scan must enumerate the FULL persisted node set, not
// just the resident cache. After a cold restart the resident cache is empty, so
// a bare `RETURN knn(...)` with NO index and NO warming MATCH answers [] today.
test "geode#875 RC-3: a bare knn scan after a cold restart finds the correct nearest neighbour across all persisted nodes" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();

    _ = try h.exec("CREATE GRAPH v875_scan");
    _ = try h.exec("USE GRAPH v875_scan");

    // No CREATE INDEX at all — this is the pure brute-force scan path.
    const nn = try seedV875(&h, 30, 12);

    try h.restart();
    _ = try h.exec("USE GRAPH v875_scan");

    // BARE RETURN knn — no MATCH row source, so nothing warms the resident cache
    // before the scan runs. RED: scanVectorKnn snapshots the (empty) resident
    // cache. With zero rows in scope the scan reports `property_seen == false`,
    // so evalVectorKnn raises error.UnknownProperty (src/eval.zig:2717) — a valid
    // property looks UNKNOWN purely because every node was evicted. GREEN: the
    // scan enumerates the full persisted set, the property is seen, and the true
    // nearest neighbour comes back.
    const res = h.exec("RETURN knn('emb', vectorf32([12.0, 0.0]), 1, 'l2') AS ids") catch |err| {
        std.debug.print(
            "\n[geode#875 RC-3] cold-cache bare knn raised {s}: the scan walked only the (empty) resident mirror, so the valid property 'emb' and its {d} persisted rows were invisible\n",
            .{ @errorName(err), @as(usize, 30) },
        );
        return error.KnnScanBlindToNonResidentNodes;
    };
    const ids = try knnIds(res);
    if (!idsContain(ids, nn)) {
        std.debug.print(
            "\n[geode#875 RC-3] cold-cache brute-force knn returned {d} id(s); the true NN id {d} (an evicted/non-resident node) is missing — the scan walked only the resident mirror\n",
            .{ ids.len, nn },
        );
        return error.KnnScanBlindToNonResidentNodes;
    }
}

// RC-2 — CREATE INDEX after a cold restart must backfill EVERY persisted node,
// not just the resident cache. The knn then answers from a populated index.
test "geode#875 RC-2: CREATE INDEX after a cold restart backfills every persisted node" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();

    _ = try h.exec("CREATE GRAPH v875_backfill");
    _ = try h.exec("USE GRAPH v875_backfill");

    const nn = try seedV875(&h, 30, 7);

    try h.restart();
    _ = try h.exec("USE GRAPH v875_backfill");

    // Build the index on a COLD cache, with NO warming MATCH first. RED:
    // populateAdvancedIndex iterates the empty resident node map and indexes 0.
    _ = try h.exec("CREATE INDEX v875_idx ON V875 (emb) USING vector WITH (metric = 'l2')");

    // (a) The index is POPULATED with all 30 nodes — not an empty shell.
    const indexed = indexedCountOrZero("v875_idx", &[_]f32{ 7.0, 0.0 }, 100);
    if (indexed != 30) {
        std.debug.print(
            "\n[geode#875 RC-2] CREATE INDEX after cold restart populated {d} of 30 persisted nodes — the backfill walked only the resident mirror\n",
            .{indexed},
        );
        return error.BackfillBlindToNonResidentNodes;
    }

    // (b) The knn answers the correct nearest neighbour from that index.
    const res = try h.exec("RETURN knn('emb', vectorf32([7.0, 0.0]), 1, 'l2') AS ids");
    const ids = try knnIds(res);
    try testing.expect(idsContain(ids, nn));
}

// RC-9 — the LAZY rebuild driven from the knn read path (index created BEFORE
// the restart, rebuilt on first query after) must also enumerate the full set.
// This is the exact gap the ADVANCED-INDEX-RESTART tests above leave open: they
// seed 5 nodes and warm the cache with a MATCH, so their rebuild never has to
// reach past the resident mirror.
test "geode#875 RC-9: the lazy rebuild after a restart repopulates from the durable engine, not the empty resident cache" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();

    _ = try h.exec("CREATE GRAPH v875_lazy");
    _ = try h.exec("USE GRAPH v875_lazy");

    const nn = try seedV875(&h, 30, 21);
    // Index created while every node is still resident — it is fully populated
    // in THIS process (baseline: the lazy rebuild after restart must match it).
    _ = try h.exec("CREATE INDEX v875_lazy_idx ON V875 (emb) USING vector WITH (metric = 'l2')");
    {
        const res = try h.exec("RETURN knn('emb', vectorf32([21.0, 0.0]), 1, 'l2') AS ids");
        try testing.expect(idsContain(try knnIds(res), nn));
    }

    try h.restart();
    _ = try h.exec("USE GRAPH v875_lazy");

    // First knn after restart, BARE, no warming MATCH: the runtime index is gone
    // (catalog row survives), so evalVectorKnn drives the lazy rebuild
    // (ensureAdvancedVectorIndexForProperty -> rebuildAdvancedIndex ->
    // populateAdvancedIndex). RED: that rebuild walks the empty resident cache,
    // indexes 0, and the empty index falls through to the equally-blind scan → [].
    const res = try h.exec("RETURN knn('emb', vectorf32([21.0, 0.0]), 1, 'l2') AS ids");
    const ids = try knnIds(res);
    if (!idsContain(ids, nn)) {
        std.debug.print(
            "\n[geode#875 RC-9] lazy rebuild after restart returned {d} id(s); the true NN id {d} is missing — the rebuild repopulated from the empty resident cache\n",
            .{ ids.len, nn },
        );
        return error.LazyRebuildBlindToNonResidentNodes;
    }

    // And the rebuilt index is a real, fully-populated index (30 entries), the
    // same populated-count contract the small-N warmed test above pins at 3.
    try testing.expectEqual(@as(usize, 30), indexedCountOrZero("v875_lazy_idx", &[_]f32{ 21.0, 0.0 }, 100));
}

test "ADVANCED-INDEX-RESTART: an index with no explicit metric keeps the documented l2 default across a restart" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();

    _ = try h.exec("CREATE GRAPH air_def_g");
    _ = try h.exec("USE GRAPH air_def_g");
    _ = try h.exec("CREATE (:AirDef {emb_x: vectorf32([1.0,2.0,3.0])})");
    _ = try h.exec("CREATE (:AirDef {emb_x: vectorf32([4.0,5.0,6.0])})");
    _ = try h.exec("CREATE INDEX air_def ON AirDef (emb_x) USING vector");

    try testing.expectEqual(VectorIndexWrapper.DistanceMetric.l2, (try wrapperFor("air_def")).metric);

    try h.restart();
    _ = try h.exec("USE GRAPH air_def_g");

    // SONNY-6474: even an acknowledged undo leaves a recovery obligation
    // to rebuild catalog indexes before clearing its durable log.
    {
        const pending = try geode.txn_durable_undo.Log.open(h.allocator, h.data_dir, null);
        defer pending.close();
        try pending.logEntries(901, &.{.{ .CreateNode = .{ .node_id = 999999999, .graph_name = "air_def_g" } }});
        try pending.markRecoveryEntryDone(pending.boot, 901, 0);
    }
    const undo = try geode.txn_durable_undo.Log.open(h.allocator, h.data_dir, null);
    defer undo.close();
    const recovered = try geode.txn_durable_undo.recoverAtStartup(undo, graph_store.getGlobalStore(h.allocator));
    try testing.expectEqual(@as(usize, 0), recovered.entries);
    try testing.expectEqual(@as(u64, 0), undo.end);
    try testing.expect(indexNameForProperty("emb_x") != null);

    _ = try h.exec("MATCH (n:AirDef) RETURN knn('emb_x', vectorf32([1.0,2.0,3.0]), 2, 'l2')");

    const name = indexNameForProperty("emb_x") orelse return error.AdvancedIndexNotRebuilt;
    try testing.expectEqualStrings("air_def", plainName(name));
    try testing.expectEqual(VectorIndexWrapper.DistanceMetric.l2, (try wrapperFor("air_def")).metric);
    try testing.expectEqual(
        @as(usize, 2),
        try indexedNeighbourCount("air_def", &[_]f32{ 1.0, 2.0, 3.0 }, 5),
    );
}
