const std = @import("std");
const ast = @import("../gql/ast.zig");
const graph_store = @import("../graph_store.zig");
const index_manager = @import("../index/index_manager.zig");
const catalog_mod = @import("../schema/catalog.zig");
const advanced_types = @import("../index/advanced_types_index.zig");

// GAP-0717 / issue #717 (2026-04-16): deleted a 1,114-LOC stale clone of
// executeStatementWithContext plus its private resolveLimitParam helper and
// ~15 dead execution.*/fle_*/value_types imports.  The live dispatcher lives
// in src/execution.zig (line ~919).  The three helpers below are the only
// exports still called from elsewhere (execution.zig:1264 and 1353).

// CANARY: REQ=REQ-ENG-USING-VECTOR-BUILDS-INDEX; FEATURE="VectorIndex"; ASPECT=RuntimeTypeMapping; STATUS=TESTED; TEST=tests/test_using_vector_index.zig; OWNER=index; UPDATED=2026-08-25
/// The parser maps BOTH `USING vector` and `USING HNSW` to `ast.IndexType
/// .vector`, and only `USING vector_f32` to `.vector_f32`. This function used
/// to return null for `.vector`, so the two spellings users actually write
/// created NO runtime index at all: the catalog row existed, SHOW INDEXES
/// listed it, and every knn query silently fell back to the brute-force
/// `scanVectorKnn` path. `.vector` and `.vector_f32` are the same runtime HNSW
/// index; they are only different SPELLINGS of it.
pub fn toRuntimeAdvancedIndexType(index_type: ast.IndexType) ?index_manager.IndexManager.IndexType {
    return switch (index_type) {
        .vector, .vector_f32 => .vector_f32,
        .spatial_geographic => .spatial_geographic,
        .network_cidr => .network_cidr,
        .signature_crypto => .signature_crypto,
        .interval_tree => .interval_tree,
        .jsonb_inverted => .jsonb_inverted,
        .domain_trie => .domain_trie,
        else => null,
    };
}

pub fn runtimeAdvancedIndexTypeFromCatalog(type_name: []const u8) ?index_manager.IndexManager.IndexType {
    // "vector" is the catalog spelling for both `USING vector` and
    // `USING HNSW`; it maps to the same runtime HNSW index as "vector_f32".
    // Without this the DROP path could not release the runtime index it now
    // builds for those spellings.
    if (std.mem.eql(u8, type_name, "vector_f32") or std.mem.eql(u8, type_name, "vector")) return .vector_f32;
    if (std.mem.eql(u8, type_name, "spatial_geographic")) return .spatial_geographic;
    if (std.mem.eql(u8, type_name, "network_cidr")) return .network_cidr;
    if (std.mem.eql(u8, type_name, "signature_crypto")) return .signature_crypto;
    if (std.mem.eql(u8, type_name, "interval_tree") or std.mem.eql(u8, type_name, "IntervalTree")) return .interval_tree;
    if (std.mem.eql(u8, type_name, "jsonb_inverted") or std.mem.eql(u8, type_name, "JsonbInverted")) return .jsonb_inverted;
    if (std.mem.eql(u8, type_name, "domain_trie") or std.mem.eql(u8, type_name, "DomainTrie")) return .domain_trie;
    return null;
}

// CANARY: REQ=REQ-ENG-3912-VECTOR-DIM-LIFECYCLE; FEATURE="VectorIndex"; ASPECT=DimValidationRehydrate; STATUS=TESTED; TEST=tests/test_eng3912_dim_pinning.zig; OWNER=index; UPDATED=2026-08-25
/// ENG-3912(d): make sure the vector dimension guard is armed for the
/// (label, property) a vector is about to be written to.
///
/// `registerVectorDimValidation` used to be called ONLY from DDL execution, so
/// the guard existed for exactly as long as the process that ran the
/// `CREATE INDEX` did. After a restart the catalog still listed the index,
/// `SHOW INDEXES` still reported it, and a mixed-dimension write was accepted
/// without a murmur.
///
/// The re-arming is LAZY — driven from the write chokepoint rather than from
/// catalog load — for two reasons:
///   * it allocates only for properties that are actually vector-indexed AND
///     actually written to, instead of adding process-global state to every
///     caller that merely opens a catalog;
///   * the catalog is the source of truth for which (label, property) pairs
///     are indexed, and it is already loaded by the time any write runs.
///
/// SONNY-7103: the DIMENSION is the catalog row's (`IndexInfo.dimension`),
/// declared at CREATE INDEX or pinned by the index's first vector and
/// persisted then. A row that records none (written before dimensions were
/// persisted) is pinned from the vectors it already covers
/// (`IndexManager.seedVectorDimPin`), and that pin is persisted.
///
/// Idempotent and cheap after the first call: `registerVectorDimValidation`
/// returns immediately for a name it already holds.
pub fn armVectorDimGuard(
    allocator: std.mem.Allocator,
    labels: []const []const u8,
    property: []const u8,
) !void {
    if (labels.len == 0) return;
    const execution = @import("../execution.zig");
    const catalog = execution.getCatalogInstanceIfPresent() orelse return;

    // CANARY: REQ=REQ-SONNY-2795-DROP-INDEX-CATALOG; FEATURE="SchemaCatalog"; ASPECT=VectorReadersLocked; STATUS=TESTED; TEST=tests/test_sonny2795_drop_index_catalog.zig; OWNER=catalog; UPDATED=2026-11-11
    // SONNY-2795: the matching rows' names are copied under the catalog lock
    // (shared), then registered with it released. The map was walked with no
    // lock while DROP INDEX freed rows. Nothing below is called under it.
    var names = std.ArrayList([]const u8).empty;
    var row_labels = std.ArrayList([]const u8).empty;
    var row_graphs = std.ArrayList([]const u8).empty;
    var row_dims = std.ArrayList(u16).empty;
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
        row_labels.deinit(allocator);
        for (row_graphs.items) |g| allocator.free(g);
        row_graphs.deinit(allocator);
        row_dims.deinit(allocator);
    }
    {
        const io = std.Io.Threaded.global_single_threaded.io();
        catalog.rwlock.lockSharedUncancelable(io);
        defer catalog.rwlock.unlockShared(io);
        var iter = catalog.indexes.iterator();
        while (iter.next()) |entry| {
            const info = entry.value_ptr.*;
            if (info.columns.len != 1) continue;
            if (!std.mem.eql(u8, info.columns[0], property)) continue;
            if (!std.mem.eql(u8, info.index_type, "vector") and
                !std.mem.eql(u8, info.index_type, "vector_f32")) continue;
            // The row's label is the matching entry of `labels`, which the
            // caller owns: only the name needs copying.
            const label = for (labels) |l| {
                if (std.mem.eql(u8, info.table_name, l)) break l;
            } else continue;
            try names.ensureUnusedCapacity(allocator, 1);
            try row_labels.ensureUnusedCapacity(allocator, 1);
            try row_graphs.ensureUnusedCapacity(allocator, 1);
            try row_dims.ensureUnusedCapacity(allocator, 1);
            // SONNY-6703: the pin of an index of one graph is that graph's.
            const key = try index_manager.runtimeKey(allocator, info.graph, info.name);
            errdefer allocator.free(key);
            const graph_copy = try allocator.dupe(u8, info.graph);
            names.appendAssumeCapacity(key);
            row_graphs.appendAssumeCapacity(graph_copy);
            row_labels.appendAssumeCapacity(label);
            row_dims.appendAssumeCapacity(info.dimension); // SONNY-7103
        }
    }
    if (names.items.len == 0) return;

    // SONNY-2795: the manager is process-lifetime; `allocator` is the
    // caller's (the write path's per-request arena). See
    // ensureAdvancedVectorIndexForProperty below.
    const manager = try index_manager.ensureGlobalIndexManager(std.heap.smp_allocator);
    for (names.items, row_labels.items, row_graphs.items, row_dims.items) |name, label, row_graph, dim| {
        try manager.registerVectorDimValidationInGraph(name, row_graph, label, property, dim);
    }
}

// CANARY: REQ=REQ-ADVANCED-INDEX-RESTART-REBUILD; FEATURE="VectorIndex"; ASPECT=LazyRebuildAfterRestart; STATUS=TESTED; TEST=tests/test_advanced_index_restart.zig; OWNER=index; UPDATED=2026-08-25
/// Rebuild the advanced (HNSW) vector index for `property` from the catalog, if
/// one is recorded there and the runtime has none.
///
/// ADVANCED-INDEX-RESTART: `ensureAdvancedRuntimeIndex` below is the ONLY site
/// that builds an advanced index, and it runs from CREATE INDEX execution only.
/// Nothing rebuilt on catalog reload, so after a restart the catalog (and
/// SHOW INDEXES) still described a vector index that no longer existed, and
/// `evalVectorKnn` quietly fell back to the brute-force `scanVectorKnn` — right
/// answers, O(n) per query, no diagnostic. The database advertised an index it
/// was not using.
///
/// The rebuild is LAZY — driven from the knn read path, the same shape as
/// `armVectorDimGuard` above — rather than eager at startup:
///   * it pays the scan only for a property that is actually queried, instead
///     of adding an unbounded startup cost proportional to every vector index
///     in the catalog (a cost every restart would pay even for indexes nothing
///     touches);
///   * the catalog is the source of truth and is already loaded by the time any
///     query runs, so there is no ordering constraint to satisfy;
///   * it is bounded: exactly one rebuild per index per process, because the
///     first call registers the index and every later call returns at the
///     `findAdvancedVectorIndexForProperty` check below.
///
/// The rebuilt index gets the metric the DDL recorded (persisted with the
/// catalog row — see `IndexInfo.metric`), not a guessed `l2`, and it arms the
/// ENG-3912 dimension guard exactly as the DDL path does.
///
/// SONNY-2795: the catalog row is copied under `catalog.rwlock` (shared) and
/// used with it released, as in `armVectorDimGuard` above. The map was read
/// with no lock, so a concurrent DROP INDEX could free the row mid-read. The
/// lock is held only for the copy and nothing is called under it, so the
/// self-deadlock the CREATE INDEX note in src/execution.zig describes (a
/// GRAPH lock re-taken on the same thread) cannot arise here: no statement
/// holds the catalog lock while evaluating expressions. SONNY-2795: a DROP
/// INDEX that lands between the copy and the build found no runtime index to
/// tear down, and the build then left one (and its dimension pin) with no
/// catalog row until the next DROP or restart. After the build the row is
/// read again under the shared lock, and what the build made is torn down
/// when the row is gone (`dropRuntimeIndexWithoutRow`).
pub fn ensureAdvancedVectorIndexForProperty(allocator: std.mem.Allocator, property: []const u8) !void {
    return ensureAdvancedVectorIndexForPropertyInGraph(allocator, null, property);
}

/// SONNY-6703: `ensureAdvancedVectorIndexForProperty` for the vector index
/// that serves `graph`: the catalog row of that graph (or an engine-wide one),
/// built under its own runtime key, so two graphs' same-named properties are
/// two independent indexes. A null `graph` takes any row.
pub fn ensureAdvancedVectorIndexForPropertyInGraph(allocator: std.mem.Allocator, graph: ?[]const u8, property: []const u8) !void {
    return ensureVectorIndexMatch(allocator, graph, property, null);
}

/// Like the first KNN lookup after restart but require this exact graph
/// and index name. Borrowed catalog fields never escape their read lock.
pub fn ensureNamedVectorIndex(allocator: std.mem.Allocator, graph: []const u8, name: []const u8) !void {
    return ensureVectorIndexMatch(allocator, graph, null, name);
}

fn ensureVectorIndexMatch(allocator: std.mem.Allocator, graph: ?[]const u8, property_filter: ?[]const u8, name_filter: ?[]const u8) !void {
    // Already registered in this process — the overwhelmingly common case, and
    // what keeps a per-query call cheap.
    if (index_manager.getGlobalIndexManager()) |existing| {
        // Existence probe only — `hasAdvancedVectorIndexForProperty` resolves
        // it under the registry mutex and lets nothing escape, unlike
        // `findAdvancedVectorIndexForProperty`, whose borrowed `meta.name` a
        // concurrent DROP INDEX frees.
        if (property_filter) |p| {
            if (existing.hasAdvancedVectorIndexForPropertyInGraph(graph, p)) return;
        } else {
            const k = try index_manager.runtimeKey(allocator, graph.?, name_filter.?);
            defer allocator.free(k);
            if (existing.vectorGenerations(k)) |_| return else |_| {}
        }
    }

    const execution = @import("../execution.zig");
    const catalog = execution.getCatalogInstanceIfPresent() orelse return;

    // Find the catalog row BEFORE touching the index manager, so a property
    // with no recorded vector index never causes one to be created.
    const Row = struct { name: []u8, property: []u8, label: []u8, metric: ?[]u8, graph: []u8, dimension: u16 };
    const info: Row = blk: {
        const io = std.Io.Threaded.global_single_threaded.io();
        catalog.rwlock.lockSharedUncancelable(io);
        defer catalog.rwlock.unlockShared(io);
        var iter = catalog.indexes.iterator();
        const candidate = while (iter.next()) |entry| {
            const c = entry.value_ptr.*;
            if (c.columns.len != 1) continue;
            if (property_filter) |p| {
                if (!std.mem.eql(u8, c.columns[0], p)) continue;
            } else if (!std.mem.eql(u8, c.name, name_filter.?) or !std.mem.eql(u8, c.graph, graph.?)) continue;
            if (!std.mem.eql(u8, c.index_type, "vector") and
                !std.mem.eql(u8, c.index_type, "vector_f32")) continue;
            if (graph) |g| {
                if (c.graph.len > 0 and !std.mem.eql(u8, c.graph, g)) continue;
            }
            break c;
        } else return;
        const name = try allocator.dupe(u8, candidate.name);
        errdefer allocator.free(name);
        const label = try allocator.dupe(u8, candidate.table_name);
        errdefer allocator.free(label);
        const metric: ?[]u8 = if (candidate.metric) |m| try allocator.dupe(u8, m) else null;
        errdefer if (metric) |m| allocator.free(m);
        const row_graph = try allocator.dupe(u8, candidate.graph);
        errdefer allocator.free(row_graph);
        break :blk .{ .name = name, .property = try allocator.dupe(u8, candidate.columns[0]), .label = label, .metric = metric, .graph = row_graph, .dimension = candidate.dimension };
    };
    defer {
        allocator.free(info.name);
        allocator.free(info.label);
        if (info.metric) |m| allocator.free(m);
        allocator.free(info.graph);
    }
    const property = info.property;
    defer allocator.free(property);
    const key = try index_manager.runtimeKey(allocator, info.graph, info.name);
    defer allocator.free(key);

    // The index manager and every HNSW graph inside it are PROCESS-lifetime, so
    // they must not be built from the caller's allocator here: this runs inside
    // a read query, whose allocator is the per-request arena. A manager created
    // from that arena keeps a dangling vtable pointer the moment the request
    // ends, and the next search faults inside the hnsw library (verified: a GP
    // fault in `searchLayer`). `smp_allocator` is the governance-approved
    // process-lifetime choice — page_allocator is forbidden in src/ — and is
    // the same precedent the adapter-registry lifetime fix set in
    // src/eval_extended.zig. If a manager already exists this argument is
    // ignored, so no other call site's ownership changes.
    const manager = try index_manager.ensureGlobalIndexManager(std.heap.smp_allocator);
    if (manager.hasAdvancedVectorIndexForPropertyInGraph(graph, property)) return;

    // Same order as ensureAdvancedRuntimeIndex: arm the dimension guard, create
    // the (empty, dimension-0) wrapper with the RECORDED metric, register the
    // property mapping, then populate from the store.
    try manager.registerVectorDimValidationInGraph(key, info.graph, info.label, property, info.dimension);
    // SONNY-7103: a row that records no dimension is pinned from its vectors.
    try manager.seedVectorDimPin(key);
    try manager.createAdvancedVectorIndex(key, 0, toRuntimeVectorMetric(info.metric));
    try manager.registerAdvancedPropertyIndexInGraph(key, info.graph, info.label, property, .vector_f32);
    // Run inline rather than through `queueOrRunAdvancedIndexBackfill`: the
    // deferral queue exists to get a backfill out of the CREATE INDEX EXCLUSIVE
    // write lock, and this path runs under a read query, which holds no
    // exclusive lock and needs the index for the query in hand.
    try manager.rebuildAdvancedIndex(graph_store.getGlobalStore(allocator), key);
    dropRuntimeIndexWithoutRow(catalog, manager, key, info.graph, info.name, info.label, property);
}

// CANARY: REQ=REQ-SONNY-2795-DROP-INDEX-CATALOG; FEATURE="SchemaCatalog"; ASPECT=BuildAfterDropRecheck; STATUS=TESTED; TEST=tests/test_sonny2795_drop_index_catalog.zig; OWNER=catalog; UPDATED=2026-11-15
/// SONNY-2795: after `ensureAdvancedVectorIndexForProperty` built the runtime
/// index `name` from its copy of the catalog row, read the row again under
/// the shared catalog lock; when a DROP INDEX removed it meanwhile, tear down
/// the runtime index and its dimension pin, as DROP INDEX does. The lock is
/// released before the teardown: it takes `rebuild_mutex` (tier 1.5), below
/// the catalog lock (tier 2), and no graph lock is taken here. A CREATE INDEX
/// of the same name between the read and the teardown loses only its runtime
/// copy, which the next query rebuilds from its row.
fn dropRuntimeIndexWithoutRow(catalog: anytype, manager: *index_manager.IndexManager, key: []const u8, graph: []const u8, name: []const u8, label: []const u8, property: []const u8) void {
    const row_present = blk: {
        const io = std.Io.Threaded.global_single_threaded.io();
        catalog.rwlock.lockSharedUncancelable(io);
        defer catalog.rwlock.unlockShared(io);
        var iter = catalog.indexes.iterator();
        while (iter.next()) |entry| {
            const c = entry.value_ptr.*;
            if (!std.mem.eql(u8, c.name, name) or !std.mem.eql(u8, c.table_name, label)) continue;
            if (!std.mem.eql(u8, c.graph, graph)) continue;
            if (c.columns.len != 1 or !std.mem.eql(u8, c.columns[0], property)) continue;
            break :blk true;
        }
        break :blk false;
    };
    if (row_present) return;
    _ = manager.dropAdvancedIndex(key, .vector_f32) catch false;
    manager.unregisterVectorDimValidation(key);
}

// CANARY: REQ=REQ-ENG-USING-VECTOR-BUILDS-INDEX; FEATURE="VectorIndex"; ASPECT=MetricThreading; STATUS=TESTED; TEST=tests/test_using_vector_index.zig; OWNER=index; UPDATED=2026-08-25
/// Map the metric string the DDL validated (execution.zig, GAP-0918) onto the
/// runtime wrapper's metric. The build site used to hardcode `.l2`, so a
/// validated `metric = 'cosine'` was accepted, recorded nowhere, and the index
/// was built and QUERIED with Euclidean distance — wrong neighbours, no error.
/// An absent metric keeps the historical `.l2` default.
fn toRuntimeVectorMetric(metric: ?[]const u8) advanced_types.VectorIndexWrapper.DistanceMetric {
    const m = metric orelse return .l2;
    if (std.ascii.eqlIgnoreCase(m, "cosine")) return .cosine;
    if (std.ascii.eqlIgnoreCase(m, "dot") or
        std.ascii.eqlIgnoreCase(m, "dot_product") or
        std.ascii.eqlIgnoreCase(m, "inner_product")) return .dot_product;
    // "l2" / "euclidean" and anything the DDL validator already accepted.
    return .l2;
}

/// SONNY-6474: an acknowledged recovery prefix may leave no runtime
/// registrations. Snapshot the catalog before hydrating or locking graphs.
pub fn repairIndexesAfterDurableUndo(allocator: std.mem.Allocator, store: *graph_store.GraphStore) !void {
    const catalog = try @import("../execution.zig").ensureCatalogInstance(allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Target = struct {
        graph: []const u8,
        name: []const u8,
        label: []const u8,
        property: []const u8,
        metric: ?[]const u8,
        dimension: u16,
        kind: ?index_manager.IndexManager.IndexType,
    };
    var targets: std.ArrayList(Target) = .empty;
    {
        const io = std.Io.Threaded.global_single_threaded.io();
        catalog.rwlock.lockSharedUncancelable(io);
        defer catalog.rwlock.unlockShared(io);
        var it = catalog.indexes.valueIterator();
        while (it.next()) |info| {
            const kind = runtimeAdvancedIndexTypeFromCatalog(info.index_type);
            if (kind == null and !std.mem.startsWith(u8, info.index_type, "fulltext")) continue;
            if (kind != null and info.columns.len != 1) return error.Unsupported;
            try targets.append(a, .{
                .graph = try a.dupe(u8, info.graph),
                .name = try a.dupe(u8, info.name),
                .label = try a.dupe(u8, info.table_name),
                .property = if (kind != null) try a.dupe(u8, info.columns[0]) else "",
                .metric = if (info.metric) |m| try a.dupe(u8, m) else null,
                .dimension = info.dimension,
                .kind = kind,
            });
        }
    }
    for (targets.items) |target| {
        try store.requireGraphHydrated(target.graph);
        const kind = target.kind orelse {
            _ = try @import("fts_index_ops.zig").rebuildFulltextIndex(a, catalog, target.graph, target.name);
            continue;
        };
        const manager = try index_manager.ensureGlobalIndexManager(std.heap.smp_allocator);
        const key = if (kind == .vector_f32) try index_manager.runtimeKey(a, target.graph, target.name) else target.name;
        _ = try manager.dropAdvancedIndex(key, kind);
        const index_type = std.meta.stringToEnum(ast.IndexType, @tagName(kind)) orelse return error.Unsupported;
        var properties = [_][]const u8{target.property};
        try ensureAdvancedRuntimeIndex(allocator, target.graph, target.name, target.label, &properties, index_type, target.metric, target.dimension);
        if (kind == .vector_f32) try manager.seedVectorDimPin(key);
    }
}

pub fn ensureAdvancedRuntimeIndex(
    allocator: std.mem.Allocator,
    index_graph: []const u8,
    index_name: []const u8,
    label: []const u8,
    properties: [][]const u8,
    index_type: ast.IndexType,
    metric: ?[]const u8,
    dimension: u16,
) !void {
    // CANARY: REQ=REQ-GAP-0918-VECTOR-INDEX-VALIDATION; FEATURE="VectorIndex"; ASPECT=DimValidationRegistration; STATUS=TESTED; TEST=tests/test_gap0918_vector_validation.zig; OWNER=index; UPDATED=2026-07-10
    // GAP-0918: register vector-indexed (label, property) pairs for the
    // dimension write-check. This is a lightweight validation registry —
    // deliberately NOT the advanced wrapper machinery, whose per-write
    // drop/recreate churns the hnsw thread pool.
    // CANARY: REQ=REQ-SONNY-2795-DROP-INDEX-CATALOG; FEATURE="SchemaCatalog"; ASPECT=ProcessLifetimeIndexManager; STATUS=TESTED; TEST=tests/test_sonny2795_drop_index_catalog.zig; OWNER=catalog; UPDATED=2026-11-11
    // SONNY-2795: the manager is process-lifetime and `allocator` is the
    // statement's (a per-request arena on the server): if this call created
    // it, the global was left pointing at freed memory. `smp_allocator`, as
    // in ensureAdvancedVectorIndexForProperty above.
    // SONNY-6703: a vector index is the graph's own: its runtime key and its
    // rows are that graph's.
    const per_graph = (index_type == .vector or index_type == .vector_f32);
    const runtime_key = if (per_graph) try index_manager.runtimeKey(allocator, index_graph, index_name) else index_name;
    defer if (per_graph) allocator.free(runtime_key);
    if (per_graph and properties.len == 1) {
        const manager = try index_manager.ensureGlobalIndexManager(std.heap.smp_allocator);
        // SONNY-7103: the dimension CREATE INDEX recorded in the catalog row.
        try manager.registerVectorDimValidationInGraph(runtime_key, index_graph, label, properties[0], dimension);
    }

    const runtime_type = toRuntimeAdvancedIndexType(index_type) orelse return;
    if (properties.len != 1) return error.Unsupported;

    const manager = try index_manager.ensureGlobalIndexManager(std.heap.smp_allocator);
    switch (runtime_type) {
        .vector_f32 => try manager.createAdvancedVectorIndex(runtime_key, 0, toRuntimeVectorMetric(metric)),
        .spatial_geographic => try manager.createAdvancedSpatialIndex(index_name),
        .network_cidr => try manager.createAdvancedNetworkIndex(index_name),
        .signature_crypto => try manager.createAdvancedSignatureIndex(index_name),
        .interval_tree => try manager.createAdvancedIntervalIndex(index_name),
        .jsonb_inverted => try manager.createAdvancedJsonbIndex(index_name),
        .domain_trie => try manager.createAdvancedDomainIndex(index_name),
        else => return,
    }
    if (per_graph) {
        try manager.registerAdvancedPropertyIndexInGraph(runtime_key, index_graph, label, properties[0], runtime_type);
    } else {
        try manager.registerAdvancedPropertyIndex(index_name, label, properties[0], runtime_type);
    }
    try queueOrRunAdvancedIndexBackfill(allocator, manager, runtime_key);
}

// CANARY: REQ=REQ-ENG-CREATE-INDEX-BACKFILL-OUTSIDE-WRITE-LOCK; FEATURE="AdvancedIndex"; ASPECT=DeferredBackfill; STATUS=TESTED; TEST=tests/test_create_index_backfill_deferral.zig; OWNER=index; UPDATED=2026-08-25
/// CREATE INDEX used to run its whole backfill INSIDE the per-graph EXCLUSIVE
/// write lock the transport handler holds for the duration of a mutating
/// statement, so every unrelated write in the database — any label, any
/// session — queued behind a full scan of the indexed label (verified >150s of
/// dead air on a large graph).
///
/// The deferral machinery already exists for the incremental rebuilds
/// (`ExecutionContext.pending_index_rebuilds`, GAP-0511): both the QUIC and
/// gRPC handlers RELEASE the exclusive lock and only then call
/// `rebuildPendingIndexes`, which re-takes a SHARED lock. Enqueuing here puts
/// the CREATE INDEX backfill on that same path, so unrelated writers proceed
/// while it runs.
///
/// Falls back to running the backfill inline when there is no queue to put it
/// on (CLI, embedded and test callers, which hold no transport lock and so
/// block nobody).
///
/// REMAINING LIMITATION, stated plainly: the backfill still runs before the
/// statement's response is written, so the CREATING SESSION still waits for
/// it, and it still takes a shared graph lock for the scan, so a concurrent
/// writer on the SAME graph can still be delayed by lock hand-off. Making the
/// backfill genuinely asynchronous (and keeping the index consistent with
/// writes that land while it runs) needs the incremental-maintenance design
/// this cycle deliberately does not attempt.
fn queueOrRunAdvancedIndexBackfill(
    allocator: std.mem.Allocator,
    manager: *index_manager.IndexManager,
    index_name: []const u8,
) !void {
    const execution = @import("../execution.zig");
    if (execution.getActiveContext()) |ctx| {
        if (ctx.pending_index_rebuilds) |rebuilds| {
            // The keys are freed by the handler that owns the map, so they must
            // be duped with ITS allocator.
            const alloc = ctx.pending_index_rebuilds_allocator orelse allocator;
            const name_copy = try alloc.dupe(u8, index_name);
            const gop = rebuilds.getOrPut(name_copy) catch |err| {
                alloc.free(name_copy);
                return err;
            };
            if (gop.found_existing) alloc.free(name_copy);
            return;
        }
    }

    try manager.rebuildAdvancedIndex(graph_store.getGlobalStore(allocator), index_name);
}
