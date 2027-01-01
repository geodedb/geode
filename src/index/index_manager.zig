const std = @import("std");
const otel = @import("otel");
const otel_metrics = @import("otel_metrics");

// Zig 0.16 compat: std.time.milliTimestamp/timestamp/microTimestamp removed.
fn compat_milliTimestamp() i64 {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    if (comptime @import("builtin").os.tag == .linux) {
        const rc = std.os.linux.clock_gettime(.REALTIME, &ts);
        if (rc != 0) return 0;
    } else {
        const rc = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
        if (rc != 0) return 0;
    }
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}
fn compat_timestamp() i64 {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    if (comptime @import("builtin").os.tag == .linux) {
        const rc = std.os.linux.clock_gettime(.REALTIME, &ts);
        if (rc != 0) return 0;
    } else {
        const rc = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
        if (rc != 0) return 0;
    }
    return @as(i64, ts.sec);
}
fn compat_microTimestamp() i64 {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    if (comptime @import("builtin").os.tag == .linux) {
        const rc = std.os.linux.clock_gettime(.REALTIME, &ts);
        if (rc != 0) return 0;
    } else {
        const rc = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
        if (rc != 0) return 0;
    }
    return @as(i64, ts.sec) * 1_000_000 + @divTrunc(@as(i64, ts.nsec), 1_000);
}
const Allocator = std.mem.Allocator;
const btree = @import("btree.zig");
const fulltext = @import("fulltext.zig");
const hnsw = @import("hnsw_lib");
const rtree = @import("rtree_lib");
const advanced_types = @import("advanced_types_index.zig");
const jsonb_inverted = @import("jsonb_inverted.zig");
const domain_trie = @import("domain_trie.zig");
const vector_index = @import("vector_index.zig");
const vector_graph_check = @import("vector_graph_check.zig");
const spatial_index = @import("spatial_index.zig");
const graph_store = @import("../graph_store.zig");
const read_budget = @import("../read_budget.zig");
const eval_extended = @import("../eval_extended.zig");
const logging = @import("logging");
const property_codec = @import("../property_value_codec.zig");
const vector_types = @import("../types/vector.zig");
const geographic = @import("../types/geographic.zig");
const jsonb = @import("../types/jsonb.zig");
const url = @import("../types/url.zig");
const cryptographic = @import("../types/cryptographic.zig");

var global_index_manager: ?*IndexManager = null;
/// Guards the creation and teardown of `global_index_manager`. Public for
/// tests/test_sonny2795_drop_index_catalog.zig, which holds it to stop the
/// knn path's lazy build between its catalog copy and its build.
pub var global_index_manager_mutex: std.Io.Mutex = std.Io.Mutex.init;

// Comprehensive index management for graph database
// CANARY: REQ=REQ-PERF-MERGE-001; FEATURE="IndexRebuild"; ASPECT=DeferredRebuild; STATUS=IMPL; OWNER=engine; UPDATED=2026-04-10
pub const IndexManager = struct {
    allocator: Allocator,
    property_indexes: std.StringHashMap(PropertyIndex),
    label_indexes: std.StringHashMap(LabelIndex),
    composite_indexes: std.ArrayList(CompositeIndex),
    fulltext_indexes: std.StringHashMap(fulltext.FullTextIndex),
    spatial_indexes: std.StringHashMap(*rtree.RTree),
    vector_indexes: std.StringHashMap(*anyopaque), // hnsw.Hnsw instances
    // Advanced type indexes
    advanced_vector_indexes: std.StringHashMap(*advanced_types.VectorIndexWrapper),
    advanced_spatial_indexes: std.StringHashMap(*advanced_types.SpatialIndexWrapper),
    advanced_network_indexes: std.StringHashMap(*advanced_types.NetworkIndexWrapper),
    advanced_signature_indexes: std.StringHashMap(*advanced_types.SignatureIndexWrapper),
    advanced_interval_indexes: std.StringHashMap(*advanced_types.IntervalIndexWrapper),
    advanced_jsonb_indexes: std.StringHashMap(*jsonb_inverted.JsonbInvertedIndex),
    advanced_domain_indexes: std.StringHashMap(*domain_trie.DomainTrie),
    advanced_property_indexes: std.StringHashMap(AdvancedPropertyIndex),
    // GAP-0918: lightweight dimension-validation registry for vector-indexed
    // (label, property) pairs, keyed by index name. Deliberately separate
    // from the wrapper machinery (no rebuild churn); dim 0 = not yet
    // established, adopted from the first vector written.
    vector_dim_registry: std.StringHashMap(VectorDimEntry),
    // CANARY: REQ=REQ-ENG-3922-VECTOR-DIM-GUARD; FEATURE="VectorIndex"; ASPECT=UnindexedDimRegistry; STATUS=TESTED; TEST=tests/test_eng3922_dim_guard.zig; OWNER=index; UPDATED=2026-08-29
    // ENG-3922(a): the same dimension pin for an (label, property) pair that has
    // NO vector index. `vector_dim_registry` above is keyed by INDEX NAME, so it
    // holds zero entries for an unindexed pair and the guard covered nothing —
    // yet mixed dimensions under one property are a data-integrity defect with
    // or without an index (`vector_cosine` over a dim-4/dim-3 pair yields NULL,
    // a knn scan silently drops the non-conforming rows).
    //
    // Keyed by "graph\x00label\x00property". Scope is PER GRAPH, deliberately
    // unlike the indexed registry: an HNSW index is a process-global object
    // keyed by index name whose backfill selects by label+property with no graph
    // filter, so its pin has to be process-wide (pinned by
    // tests/test_eng3912_dim_pinning.zig). An unindexed property has no such
    // shared object behind it, so the same label+property in another graph is a
    // separate property with its own dimension.
    //
    // Entries are created LAZILY on the first vector write to the pair and
    // seeded from COMMITTED data (`scanCommittedVectorDim`), so nothing a
    // refused statement carries can pin anything, and a restart re-derives the
    // pin from what is stored rather than from whichever write happens to
    // arrive first.
    vector_dim_unindexed: std.StringHashMap(VectorDimEntry),
    /// Guards `vector_dim_unindexed` — BOTH its structure and its entries.
    ///
    /// Unlike the indexed registry, which is only ever populated from DDL
    /// (under the statement's exclusive graph lock), this map is INSERTED INTO
    /// from the write path, and two writes to different graphs run under
    /// different graph locks — i.e. genuinely concurrently.
    ///
    /// LOCK ORDERING: leaf. It is acquired while the caller already holds its
    /// per-graph write lock, and it is NEVER held while calling into
    /// `graph_store` (the one-shot seed scan, which takes the store's own
    /// locks, runs with this mutex released — see `unindexedVectorDim`).
    vector_dim_mutex: std.Io.Mutex = std.Io.Mutex.init,
    statistics: IndexStatistics,
    /// GAP-0511: Mutex protecting rebuild operations so they can safely run
    /// outside the graph write lock without racing with concurrent rebuilds.
    ///
    /// It is ALSO the vector-index REGISTRY mutex: it guards the
    /// `advanced_vector_indexes` map AND every wrapper's `refs`/`dropped`
    /// in-flight reference state (see `requireVectorIndex`). Reusing it rather
    /// than adding a second lock keeps a single tier: every teardown of a
    /// vector wrapper already ran under it, so "held ⇒ no wrapper can be
    /// destroyed" is an invariant the incremental-insert path relied on
    /// implicitly and now relies on explicitly.
    ///
    /// LOCK ORDERING (GAP-0278 table): sits BELOW the per-graph rwlock — a
    /// caller may hold a graph lock, and a shard lock, and then take
    /// `rebuild_mutex`, never the reverse. `rebuild_window_mutex` is below it.
    /// INVARIANT: never acquire a graph lock while holding `rebuild_mutex`
    /// (`rebuildAdvancedVectorIndexNonBlocking` deliberately releases it before
    /// taking the SHARED lock for its snapshot and again for its drain).
    rebuild_mutex: std.Io.Mutex = std.Io.Mutex.init,
    // CANARY: REQ=REQ-VECTOR-INDEX-READER-QUIESCENCE-002; FEATURE="VectorIndex"; ASPECT=DropWaitsForReaders; STATUS=TESTED; TEST=tests/test_vector_index_reader_quiescence.zig; OWNER=index; UPDATED=2026-09-01
    /// Signalled when the last in-flight reference on a RETIRED vector wrapper
    /// is released. Broadcast (not signal): the condition is shared by every
    /// index in the registry, so a single wake could land on a teardown waiting
    /// for a different wrapper and be swallowed by its predicate re-check.
    /// Waiters use `waitUncancelable`, which releases `rebuild_mutex` while
    /// parked — so a drop that is waiting for quiescence never blocks an
    /// unrelated lookup, and never blocks the very `releaseVectorIndex` it is
    /// waiting for. Mirrors `fts_storage_adapter.drained`.
    vector_drained: std.Io.Condition = .init,
    // CANARY: REQ=REQ-AUDIT-PR5-REGISTRY-LOCK; FEATURE="VectorIndex"; ASPECT=PropertyRegistryLock; STATUS=TESTED; TEST=tests/test_audit_index_rebuild_queue.zig; OWNER=index; UPDATED=2026-12-22
    /// Guards `advanced_property_indexes` for the readers that do not hold
    /// `rebuild_mutex`: the map is changed under BOTH (this one exclusive), and
    /// read under either. Every labelled property write probes the map, and
    /// `rebuild_mutex` is held for a whole in-place build, which must not stall
    /// the writes no index covers.
    ///
    /// LOCK ORDERING: leaf, below `rebuild_mutex`. Nothing is acquired while it
    /// is held, and it covers only the map operation or the copy.
    property_registry_lock: std.Io.RwLock = .init,
    /// geode#875 RC-2b: the set of indexes currently being rebuilt into a
    /// SHADOW wrapper, each mapped to the entity ids written while its window
    /// was armed. Mirrors `fts_storage_adapter.rebuilds` exactly: a rebuild
    /// snapshots the id set under a brief SHARED graph lock and then builds
    /// with NO lock held, so a write landing mid-build would otherwise be lost
    /// against the pre-write snapshot. Armed by `beginRebuild`, fed by
    /// `noteWriteDuringRebuild` (called from the write path via
    /// `tryIncrementalInsertForProperty`), drained by `endRebuild`.
    rebuild_windows: std.StringHashMapUnmanaged(*RebuildWindow) = .{},
    /// How many passes the non-blocking rebuilds have begun
    /// (`RebuildWindow.pass`). Guarded by `rebuild_window_mutex`.
    rebuild_passes: u64 = 0,
    /// Counts the reads of the store for `rebuildFromValues`. Guarded by
    /// `rebuild_mutex`.
    value_reads: u64 = 0,
    /// The latest `AdvancedPropertyIndex.generation`. Guarded by `rebuild_mutex`.
    index_generations: u64 = 0,
    /// Guards `rebuild_windows`, every `RebuildWindow` and `rebuild_passes`. LOCK ORDERING: leaf, and strictly BELOW
    /// `rebuild_mutex` — `tryIncrementalInsertForProperty` takes
    /// `rebuild_mutex` and then this one; nothing ever takes `rebuild_mutex`
    /// while holding this.
    rebuild_window_mutex: std.Io.Mutex = std.Io.Mutex.init,

    /// The thread that judges a vector index's graph (`checkGraphIfDue`), or
    /// did and is to be joined. Guarded by `rebuild_mutex`.
    check_thread: ?std.Thread = null,
    checking: bool = false,

    // GAP-0918: entry in the vector dimension-validation registry.
    pub const VectorDimEntry = struct {
        label: []const u8,
        property: []const u8,
        /// ENG-3922(a): the graph this pin is scoped to, for an entry in
        /// `vector_dim_unindexed`. SONNY-6703: an INDEXED pin is scoped to
        /// its index's graph too (the index is per graph); null only for an
        /// engine-wide index, whose pin covers every graph. Owned.
        graph: ?[]const u8 = null,
        /// The established dimension, or 0 when no vector has been COMMITTED
        /// under this (label, property) yet.
        dim: u16,
        /// ENG-3912(d): whether the one-shot "derive the pin from already
        /// committed data" pass has run for this entry. Without this the FIRST
        /// write after a restart would establish whatever dimension it
        /// happened to carry and the guard would silently invert (mixed
        /// dimensions accepted). SONNY-7103: an indexed pin is now recorded in
        /// the catalog row and comes back with it (`seed_attempted` true); the
        /// pass serves a row that records none (written before SONNY-7103).
        seed_attempted: bool = false,
        /// SONNY-7103: that pass found vectors of more than one dimension
        /// under the index (a catalog row written before SONNY-7103 records
        /// none, and a path that judged no dimension stored them): no pin
        /// can be chosen safely, so the index refuses every vector write and
        /// knn() (`VectorIndexDimensionAmbiguous`) until it is dropped.
        ambiguous: bool = false,
    };

    pub const IndexType = enum {
        btree,
        hash,
        fulltext,
        spatial,
        bitmap,
        vector,
        // Advanced type indexes
        vector_f32,
        spatial_geographic,
        network_cidr,
        signature_crypto,
        interval_tree,
        jsonb_inverted,
        domain_trie,
    };

    pub const AdvancedPropertyIndex = struct {
        /// The runtime KEY of the index: `runtimeKey(graph, catalog name)` for
        /// an index created in a graph, the bare catalog name for an
        /// engine-wide one (SONNY-6703).
        name: []const u8,
        label: []const u8,
        property: []const u8,
        index_type: IndexType,
        /// SONNY-6703: the graph the index serves; its rows are exactly that
        /// graph's. Empty serves every graph, as an engine-wide catalog row
        /// does. Owned when non-empty.
        graph: []const u8 = "",
        // CANARY: REQ=REQ-AUDIT-I2-INDEX-GENERATION; FEATURE="VectorIndex"; ASPECT=RebuildOwnIndexOnly; STATUS=TESTED; TEST=tests/test_audit_index_rebuild_queue.zig; OWNER=index; UPDATED=2026-12-22
        /// Which index of this name it is: a rebuild of one that was dropped
        /// must not touch one created since.
        generation: u64 = 0,
        /// A vector index's, as CREATE INDEX recorded it.
        metric: advanced_types.VectorIndexWrapper.DistanceMetric = .l2,
        /// `value_reads` when the values it was last built from were read, for
        /// an index that is not a vector's.
        values_read: u64 = 0,
    };

    pub const PropertyIndex = struct {
        name: []const u8,
        label: []const u8,
        property: []const u8,
        type: IndexType,
        unique: bool,
        btree_index: ?*anyopaque, // Actually btree.BTree([]const u8, u64, order)
        hash_index: ?HashIndex,
        spatial_index: ?*rtree.RTree,
        vector_index: ?*anyopaque, // Actually hnsw.Hnsw
        fulltext_index: ?*fulltext.FullTextIndex,
        statistics: IndexStats,
    };

    pub const LabelIndex = struct {
        name: []const u8,
        label: []const u8,
        type: IndexType,
        node_ids: std.ArrayList(u64),
        bitmap: ?BitMap,
        statistics: IndexStats,
    };

    pub const CompositeIndex = struct {
        name: []const u8,
        label: []const u8,
        properties: [][]const u8,
        type: IndexType,
        unique: bool,
        btree_index: ?*anyopaque, // Actually btree.BTree([]const u8, u64, order)
        statistics: IndexStats,
    };

    pub const IndexStats = struct {
        entries: u64,
        size_bytes: u64,
        height: u32,
        fill_factor: f64,
        last_updated: i64,
        read_count: u64,
        write_count: u64,
        cache_hits: u64,
        cache_misses: u64,
    };

    pub const IndexStatistics = struct {
        total_indexes: u64,
        total_entries: u64,
        total_size_bytes: u64,
        index_hits: u64,
        index_misses: u64,
        rebuild_count: u64,
        last_analyze: i64,
    };

    pub const HashIndex = struct {
        buckets: []Bucket,
        size: usize,
        count: usize,

        pub const Bucket = struct {
            entries: std.ArrayList(Entry),
        };

        pub const Entry = struct {
            key: []const u8,
            value: u64,
        };
    };

    pub const BitMap = struct {
        bits: []u64,
        size: usize,

        pub fn set(self: *BitMap, index: usize) void {
            const word = index / 64;
            const bit = index % 64;
            self.bits[word] |= @as(u64, 1) << @intCast(bit);
        }

        pub fn clear(self: *BitMap, index: usize) void {
            const word = index / 64;
            const bit = index % 64;
            self.bits[word] &= ~(@as(u64, 1) << @intCast(bit));
        }

        pub fn isSet(self: *BitMap, index: usize) bool {
            const word = index / 64;
            const bit = index % 64;
            return (self.bits[word] & (@as(u64, 1) << @intCast(bit))) != 0;
        }
    };

    pub fn init(allocator: Allocator) IndexManager {
        return .{
            .allocator = allocator,
            .property_indexes = std.StringHashMap(PropertyIndex).init(allocator),
            .label_indexes = std.StringHashMap(LabelIndex).init(allocator),
            .composite_indexes = std.ArrayList(CompositeIndex).empty,
            .fulltext_indexes = std.StringHashMap(fulltext.FullTextIndex).init(allocator),
            .spatial_indexes = std.StringHashMap(*rtree.RTree).init(allocator),
            .vector_indexes = std.StringHashMap(*anyopaque).init(allocator),
            // Initialize advanced type indexes
            .advanced_vector_indexes = std.StringHashMap(*advanced_types.VectorIndexWrapper).init(allocator),
            .advanced_spatial_indexes = std.StringHashMap(*advanced_types.SpatialIndexWrapper).init(allocator),
            .advanced_network_indexes = std.StringHashMap(*advanced_types.NetworkIndexWrapper).init(allocator),
            .advanced_signature_indexes = std.StringHashMap(*advanced_types.SignatureIndexWrapper).init(allocator),
            .advanced_interval_indexes = std.StringHashMap(*advanced_types.IntervalIndexWrapper).init(allocator),
            .advanced_jsonb_indexes = std.StringHashMap(*jsonb_inverted.JsonbInvertedIndex).init(allocator),
            .advanced_domain_indexes = std.StringHashMap(*domain_trie.DomainTrie).init(allocator),
            .advanced_property_indexes = std.StringHashMap(AdvancedPropertyIndex).init(allocator),
            .vector_dim_registry = std.StringHashMap(VectorDimEntry).init(allocator),
            .vector_dim_unindexed = std.StringHashMap(VectorDimEntry).init(allocator),
            .statistics = .{
                .total_indexes = 0,
                .total_entries = 0,
                .total_size_bytes = 0,
                .index_hits = 0,
                .index_misses = 0,
                .rebuild_count = 0,
                .last_analyze = 0,
            },
        };
    }

    pub fn deinit(self: *IndexManager) void {
        var prop_it = self.property_indexes.iterator();
        while (prop_it.next()) |entry| {
            if (entry.value_ptr.btree_index) |tree_ptr| {
                const BTreeType = btree.BTree([]const u8, u64, 32);
                const tree: *BTreeType = @ptrCast(@alignCast(tree_ptr));
                tree.deinit();
                self.allocator.destroy(tree);
            }
            if (entry.value_ptr.hash_index) |*hash| {
                for (hash.buckets) |*bucket| {
                    bucket.entries.deinit(self.allocator);
                }
                self.allocator.free(hash.buckets);
            }
        }
        self.property_indexes.deinit();

        var label_it = self.label_indexes.iterator();
        while (label_it.next()) |entry| {
            entry.value_ptr.node_ids.deinit(self.allocator);
            if (entry.value_ptr.bitmap) |*bm| {
                self.allocator.free(bm.bits);
            }
        }
        self.label_indexes.deinit();

        for (self.composite_indexes.items) |*index| {
            if (index.btree_index) |tree_ptr| {
                const BTreeType = btree.BTree([]const u8, u64, 32);
                const tree: *BTreeType = @ptrCast(@alignCast(tree_ptr));
                tree.deinit();
                self.allocator.destroy(tree);
            }
        }
        self.composite_indexes.deinit(self.allocator);

        var ft_it = self.fulltext_indexes.iterator();
        while (ft_it.next()) |entry| {
            entry.value_ptr.*.deinit();
        }
        self.fulltext_indexes.deinit();

        var spatial_it = self.spatial_indexes.iterator();
        while (spatial_it.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
        }
        self.spatial_indexes.deinit();

        var vector_it = self.vector_indexes.iterator();
        while (vector_it.next()) |entry| {
            // Cast to Hnsw and deinit
            var hnsw_index: *hnsw.Hnsw = @ptrCast(@alignCast(entry.value_ptr.*));
            hnsw_index.deinit();
            self.allocator.destroy(hnsw_index);
        }
        self.vector_indexes.deinit();

        // geode#875 RC-2b: any rebuild window still armed at shutdown.
        var rebuild_window_it = self.rebuild_windows.iterator();
        while (rebuild_window_it.next()) |entry| {
            entry.value_ptr.*.written.deinit(self.allocator);
            self.allocator.destroy(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.rebuild_windows.deinit(self.allocator);

        {
            const io = std.Io.Threaded.global_single_threaded.io();
            self.rebuild_mutex.lockUncancelable(io);
            defer self.rebuild_mutex.unlock(io);
            var checked = self.advanced_vector_indexes.valueIterator();
            while (checked.next()) |w| w.*.stop.store(true, .release);
        }
        if (self.check_thread) |t| t.join();

        // Cleanup advanced type indexes
        var adv_vector_it = self.advanced_vector_indexes.iterator();
        while (adv_vector_it.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.advanced_vector_indexes.deinit();

        var adv_spatial_it = self.advanced_spatial_indexes.iterator();
        while (adv_spatial_it.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.advanced_spatial_indexes.deinit();

        var adv_network_it = self.advanced_network_indexes.iterator();
        while (adv_network_it.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.advanced_network_indexes.deinit();

        var adv_signature_it = self.advanced_signature_indexes.iterator();
        while (adv_signature_it.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.advanced_signature_indexes.deinit();

        var adv_interval_it = self.advanced_interval_indexes.iterator();
        while (adv_interval_it.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.advanced_interval_indexes.deinit();

        var adv_jsonb_it = self.advanced_jsonb_indexes.iterator();
        while (adv_jsonb_it.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.advanced_jsonb_indexes.deinit();

        var adv_domain_it = self.advanced_domain_indexes.iterator();
        while (adv_domain_it.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.advanced_domain_indexes.deinit();

        var adv_prop_it = self.advanced_property_indexes.iterator();
        while (adv_prop_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.name);
            self.allocator.free(entry.value_ptr.label);
            self.allocator.free(entry.value_ptr.property);
            if (entry.value_ptr.graph.len > 0) self.allocator.free(entry.value_ptr.graph);
        }
        self.advanced_property_indexes.deinit();

        var vdim_it = self.vector_dim_registry.iterator();
        while (vdim_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.label);
            self.allocator.free(entry.value_ptr.property);
            if (entry.value_ptr.graph) |g| self.allocator.free(g);
        }
        self.vector_dim_registry.deinit();

        var vdim_free_it = self.vector_dim_unindexed.iterator();
        while (vdim_free_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.label);
            self.allocator.free(entry.value_ptr.property);
            if (entry.value_ptr.graph) |g| self.allocator.free(g);
        }
        self.vector_dim_unindexed.deinit();
    }

    // Create a property index
    pub fn createPropertyIndex(
        self: *IndexManager,
        name: []const u8,
        label: []const u8,
        property: []const u8,
        index_type: IndexType,
        unique: bool,
    ) !void {
        const index = PropertyIndex{
            .name = try self.allocator.dupe(u8, name),
            .label = try self.allocator.dupe(u8, label),
            .property = try self.allocator.dupe(u8, property),
            .type = index_type,
            .unique = unique,
            .btree_index = if (index_type == .btree) blk: {
                const BTreeType = btree.BTree([]const u8, u64, 32);
                const tree = self.allocator.create(BTreeType) catch break :blk null;
                tree.* = BTreeType.init(self.allocator);
                break :blk @as(?*anyopaque, tree);
            } else null,
            .hash_index = if (index_type == .hash)
                try self.createHashIndex(1024)
            else
                null,
            .spatial_index = if (index_type == .spatial) blk: {
                const spatial = try self.allocator.create(rtree.RTree);
                spatial.* = try rtree.RTree.init(self.allocator, 16);
                try self.spatial_indexes.put(name, spatial);
                break :blk spatial;
            } else null,
            .vector_index = if (index_type == .vector) blk: {
                // Default to 128-dimensional vectors with M=16, ef_construction=200
                const vector = try self.allocator.create(hnsw.Hnsw);
                vector.* = try hnsw.Hnsw.init(self.allocator, 128, .euclidean, .{
                    .m = 16,
                    .ef_construction = 200,
                    .ef_search = 200,
                });
                try self.vector_indexes.put(name, vector);
                break :blk @as(?*anyopaque, vector);
            } else null,
            .fulltext_index = null,
            .statistics = .{
                .entries = 0,
                .size_bytes = 0,
                .height = 0,
                .fill_factor = 0,
                .last_updated = compat_timestamp(),
                .read_count = 0,
                .write_count = 0,
                .cache_hits = 0,
                .cache_misses = 0,
            },
        };

        try self.property_indexes.put(name, index);
        self.statistics.total_indexes += 1;
    }

    // Create a label index
    pub fn createLabelIndex(
        self: *IndexManager,
        name: []const u8,
        label: []const u8,
        use_bitmap: bool,
    ) !void {
        const index = LabelIndex{
            .name = try self.allocator.dupe(u8, name),
            .label = try self.allocator.dupe(u8, label),
            .type = if (use_bitmap) .bitmap else .hash,
            .node_ids = std.ArrayList(u64).empty,
            .bitmap = if (use_bitmap) blk: {
                const bm = BitMap{
                    .bits = try self.allocator.alloc(u64, 1024),
                    .size = 1024 * 64,
                };
                @memset(bm.bits, 0);
                break :blk bm;
            } else null,
            .statistics = .{
                .entries = 0,
                .size_bytes = 0,
                .height = 0,
                .fill_factor = 0,
                .last_updated = compat_timestamp(),
                .read_count = 0,
                .write_count = 0,
                .cache_hits = 0,
                .cache_misses = 0,
            },
        };

        try self.label_indexes.put(name, index);
        self.statistics.total_indexes += 1;
    }

    // Create a composite index
    pub fn createCompositeIndex(
        self: *IndexManager,
        name: []const u8,
        label: []const u8,
        properties: [][]const u8,
        unique: bool,
    ) !void {
        var props = try self.allocator.alloc([]const u8, properties.len);
        for (properties, 0..) |prop, i| {
            props[i] = try self.allocator.dupe(u8, prop);
        }

        const index = CompositeIndex{
            .name = try self.allocator.dupe(u8, name),
            .label = try self.allocator.dupe(u8, label),
            .properties = props,
            .type = .btree,
            .unique = unique,
            .btree_index = blk: {
                const BTreeType = btree.BTree([]const u8, u64, 32);
                const tree = self.allocator.create(BTreeType) catch break :blk null;
                tree.* = BTreeType.init(self.allocator);
                break :blk @as(?*anyopaque, tree);
            },
            .statistics = .{
                .entries = 0,
                .size_bytes = 0,
                .height = 0,
                .fill_factor = 0,
                .last_updated = compat_timestamp(),
                .read_count = 0,
                .write_count = 0,
                .cache_hits = 0,
                .cache_misses = 0,
            },
        };

        try self.composite_indexes.append(self.allocator, index);
        self.statistics.total_indexes += 1;
    }

    // Create a full-text index
    pub fn createFullTextIndex(
        self: *IndexManager,
        name: []const u8,
        label: []const u8,
        properties: [][]const u8,
    ) !void {
        _ = self;
        _ = name;
        _ = label;
        _ = properties;

        // After the fts-storage migration the FullTextIndex facade no longer
        // has a standalone `init` — it must be constructed with `initBacked`
        // over a per-graph `FtsStorageAdapter`, which `IndexManager` does not
        // own. The live FTS path is `ManagedGraph.getFulltextIndex` in
        // graph_storage_adapter.zig (adapter created in `initFtsForGraph`).
        // This IndexManager entry point has no callers and the adapter-backed
        // CREATE-INDEX wiring is a follow-up task; fail explicitly rather than
        // silently no-op so a future caller is forced through the owning path.
        return error.FullTextIndexRequiresAdapter;
    }

    // Insert into property index
    pub fn insertIntoPropertyIndex(
        self: *IndexManager,
        index_name: []const u8,
        key: []const u8,
        node_id: u64,
    ) !void {
        if (self.property_indexes.getPtr(index_name)) |index| {
            index.statistics.write_count += 1;
            const t0 = otel.internal.clock.unixNanoNow();

            switch (index.type) {
                .btree => {
                    if (index.btree_index) |tree_ptr| {
                        const BTreeType = btree.BTree([]const u8, u64, 32);
                        const tree: *BTreeType = @ptrCast(@alignCast(tree_ptr));
                        const key_copy = try self.allocator.dupe(u8, key);
                        try tree.insert(key_copy, node_id);
                        index.statistics.entries += 1;
                        const elapsed_s = @as(f64, @floatFromInt(otel.internal.clock.unixNanoNow() -| t0)) / @as(f64, std.time.ns_per_s);
                        otel_metrics.recordIndexUpdate(.btree, .create, elapsed_s);
                    }
                },
                .hash => {
                    if (index.hash_index) |*hash| {
                        try self.insertIntoHashIndex(hash, key, node_id);
                        index.statistics.entries += 1;
                        const elapsed_s = @as(f64, @floatFromInt(otel.internal.clock.unixNanoNow() -| t0)) / @as(f64, std.time.ns_per_s);
                        otel_metrics.recordIndexUpdate(.hash, .create, elapsed_s);
                    }
                },
                else => {},
            }

            self.statistics.total_entries += 1;
        }
    }

    // Insert into label index
    pub fn insertIntoLabelIndex(
        self: *IndexManager,
        index_name: []const u8,
        node_id: u64,
    ) !void {
        if (self.label_indexes.getPtr(index_name)) |index| {
            index.statistics.write_count += 1;

            try index.node_ids.append(self.allocator, node_id);

            if (index.bitmap) |*bm| {
                if (node_id < bm.size) {
                    bm.set(node_id);
                }
            }

            index.statistics.entries += 1;
            self.statistics.total_entries += 1;
        }
    }

    // Lookup in property index
    pub fn lookupPropertyIndex(
        self: *IndexManager,
        index_name: []const u8,
        key: []const u8,
    ) !?u64 {
        const t0 = otel.internal.clock.unixNanoNow();
        if (self.property_indexes.getPtr(index_name)) |index| {
            index.statistics.read_count += 1;

            switch (index.type) {
                .btree => {
                    if (index.btree_index) |tree_ptr| {
                        const BTreeType = btree.BTree([]const u8, u64, 32);
                        const tree: *BTreeType = @ptrCast(@alignCast(tree_ptr));
                        if (tree.search(key)) |value| {
                            index.statistics.cache_hits += 1;
                            self.statistics.index_hits += 1;
                            const elapsed_s = @as(f64, @floatFromInt(otel.internal.clock.unixNanoNow() -| t0)) / @as(f64, std.time.ns_per_s);
                            otel_metrics.recordIndexLookup(.btree, elapsed_s, .success);
                            return value;
                        }
                        index.statistics.cache_misses += 1;
                        self.statistics.index_misses += 1;
                        const elapsed_s = @as(f64, @floatFromInt(otel.internal.clock.unixNanoNow() -| t0)) / @as(f64, std.time.ns_per_s);
                        otel_metrics.recordIndexLookup(.btree, elapsed_s, .error_);
                    }
                },
                .hash => {
                    if (index.hash_index) |*hash| {
                        if (self.lookupInHashIndex(hash, key)) |value| {
                            index.statistics.cache_hits += 1;
                            self.statistics.index_hits += 1;
                            const elapsed_s = @as(f64, @floatFromInt(otel.internal.clock.unixNanoNow() -| t0)) / @as(f64, std.time.ns_per_s);
                            otel_metrics.recordIndexLookup(.hash, elapsed_s, .success);
                            return value;
                        }
                        const elapsed_s = @as(f64, @floatFromInt(otel.internal.clock.unixNanoNow() -| t0)) / @as(f64, std.time.ns_per_s);
                        otel_metrics.recordIndexLookup(.hash, elapsed_s, .error_);
                    }
                },
                else => {},
            }

            index.statistics.cache_misses += 1;
            self.statistics.index_misses += 1;
        }

        return null;
    }

    /// Range scan on property index using B-tree range query
    /// Returns all node IDs where the indexed value is between start_key and end_key
    /// No query path calls this, so no script exercises it.
    /// CANARY: REQ=REQ-GQL-INDEX-RANGE-001; FEATURE="B-Tree Range Scan"; ASPECT=QUERY; STATUS=IMPL; OWNER=storage; UPDATED=2026-12-22
    pub fn rangeScan(
        self: *IndexManager,
        index_name: []const u8,
        start_key: []const u8,
        end_key: []const u8,
        inclusive: bool,
    ) ![]u64 {
        if (self.property_indexes.getPtr(index_name)) |index| {
            index.statistics.read_count += 1;

            if (index.btree_index) |tree_ptr| {
                const BTreeType = btree.BTree([]const u8, u64, 32);
                const tree: *BTreeType = @ptrCast(@alignCast(tree_ptr));

                // Perform actual B-tree range scan
                const results = try tree.range(start_key, end_key);
                defer self.allocator.free(results);

                // Extract node IDs from results
                var node_ids = std.ArrayList(u64).empty;

                for (results) |r| {
                    const key_cmp_start = std.mem.order(u8, r.key, start_key);
                    const key_cmp_end = std.mem.order(u8, r.key, end_key);

                    // Check inclusivity
                    const in_range = if (inclusive)
                        (key_cmp_start != .lt and key_cmp_end != .gt)
                    else
                        (key_cmp_start == .gt and key_cmp_end == .lt);

                    if (in_range or inclusive) {
                        try node_ids.append(self.allocator, r.value);
                    }
                }

                // Update statistics
                index.statistics.cache_hits += node_ids.items.len;
                self.statistics.index_hits += node_ids.items.len;

                return try node_ids.toOwnedSlice(self.allocator);
            }
        }

        return try self.allocator.alloc(u64, 0);
    }

    // Get nodes by label
    pub fn getNodesByLabel(
        self: *IndexManager,
        index_name: []const u8,
    ) ![]u64 {
        if (self.label_indexes.getPtr(index_name)) |index| {
            index.statistics.read_count += 1;
            index.statistics.cache_hits += index.node_ids.items.len;
            self.statistics.index_hits += index.node_ids.items.len;

            return try self.allocator.dupe(u64, index.node_ids.items);
        }

        return &[_]u64{};
    }

    // Analyze and update statistics
    pub fn analyzeIndexes(self: *IndexManager) !void {
        self.statistics.last_analyze = compat_timestamp();

        // Update statistics for each index
        var prop_it = self.property_indexes.iterator();
        while (prop_it.next()) |entry| {
            const index = entry.value_ptr;
            if (index.btree_index) |tree_ptr| {
                const BTreeType = btree.BTree([]const u8, u64, 32);
                const tree: *BTreeType = @ptrCast(@alignCast(tree_ptr));
                // Update statistics based on tree state
                index.statistics.height = tree.getHeight();
                index.statistics.fill_factor = @as(f64, @floatFromInt(index.statistics.entries)) / @as(f64, @floatFromInt(tree.getCapacity()));
                index.statistics.size_bytes = tree.getSizeBytes();
            }
        }

        // Calculate total size
        self.statistics.total_size_bytes = 0;
        prop_it = self.property_indexes.iterator();
        while (prop_it.next()) |entry| {
            self.statistics.total_size_bytes += entry.value_ptr.statistics.size_bytes;
        }
    }

    // Check if an index should be used based on selectivity
    pub fn shouldUseIndex(
        self: *IndexManager,
        index_name: []const u8,
        estimated_rows: u64,
        total_rows: u64,
    ) bool {
        _ = self;
        _ = index_name;

        // Use index if selectivity is less than 10%
        const selectivity = @as(f64, @floatFromInt(estimated_rows)) /
            @as(f64, @floatFromInt(total_rows));
        return selectivity < 0.1;
    }

    // Helper functions
    fn createHashIndex(self: *IndexManager, bucket_count: usize) !HashIndex {
        const buckets = try self.allocator.alloc(HashIndex.Bucket, bucket_count);
        for (buckets) |*bucket| {
            bucket.* = HashIndex.Bucket{
                .entries = std.ArrayList(HashIndex.Entry).empty,
            };
        }

        return HashIndex{
            .buckets = buckets,
            .size = bucket_count,
            .count = 0,
        };
    }

    fn insertIntoHashIndex(self: *IndexManager, hash: *HashIndex, key: []const u8, value: u64) !void {
        const hash_value = std.hash_map.hashString(key);
        const bucket_index = hash_value % hash.size;

        try hash.buckets[bucket_index].entries.append(self.allocator, .{
            .key = try self.allocator.dupe(u8, key),
            .value = value,
        });

        hash.count += 1;
    }

    fn lookupInHashIndex(self: *IndexManager, hash: *HashIndex, key: []const u8) ?u64 {
        _ = self;

        const hash_value = std.hash_map.hashString(key);
        const bucket_index = hash_value % hash.size;

        for (hash.buckets[bucket_index].entries.items) |entry| {
            if (std.mem.eql(u8, entry.key, key)) {
                return entry.value;
            }
        }

        return null;
    }

    // Spatial index operations
    pub fn createSpatialIndex(
        self: *IndexManager,
        name: []const u8,
        label: []const u8,
        property: []const u8,
    ) !void {
        try self.createPropertyIndex(name, label, property, .spatial, false);
    }

    pub fn insertIntoSpatialIndex(
        self: *IndexManager,
        index_name: []const u8,
        mbr: rtree.MBR,
        node_id: u64,
    ) !void {
        if (self.spatial_indexes.get(index_name)) |spatial| {
            try spatial.insert(mbr, node_id);
        } else if (self.property_indexes.getPtr(index_name)) |index| {
            if (index.spatial_index) |spatial| {
                try spatial.insert(mbr, node_id);
                index.statistics.entries += 1;
                self.statistics.total_entries += 1;
            }
        }
    }

    pub fn searchSpatialIndex(
        self: *IndexManager,
        index_name: []const u8,
        query_mbr: rtree.MBR,
    ) ![]u64 {
        var results = std.ArrayList(u64).empty;
        defer results.deinit(self.allocator);

        if (self.spatial_indexes.get(index_name)) |spatial| {
            try spatial.search(query_mbr, self.allocator, &results);
        } else if (self.property_indexes.getPtr(index_name)) |index| {
            if (index.spatial_index) |spatial| {
                try spatial.search(query_mbr, self.allocator, &results);
                index.statistics.read_count += 1;
            }
        }

        return results.toOwnedSlice(self.allocator);
    }

    // Vector index operations
    pub fn createVectorIndex(
        self: *IndexManager,
        name: []const u8,
        label: []const u8,
        property: []const u8,
        dimensions: u16,
    ) !void {
        const index_name = try self.allocator.dupe(u8, name);
        const index = PropertyIndex{
            .name = index_name,
            .label = try self.allocator.dupe(u8, label),
            .property = try self.allocator.dupe(u8, property),
            .type = .vector,
            .unique = false,
            .btree_index = null,
            .hash_index = null,
            .spatial_index = null,
            .vector_index = blk: {
                const vector = try self.allocator.create(hnsw.Hnsw);
                vector.* = try hnsw.Hnsw.init(self.allocator, dimensions, .euclidean, .{
                    .m = 16,
                    .ef_construction = 200,
                    .ef_search = 200,
                });
                try self.vector_indexes.put(index_name, vector);
                break :blk @as(?*anyopaque, vector);
            },
            .fulltext_index = null,
            .statistics = .{
                .entries = 0,
                .size_bytes = 0,
                .height = 0,
                .fill_factor = 0,
                .last_updated = compat_timestamp(),
                .read_count = 0,
                .write_count = 0,
                .cache_hits = 0,
                .cache_misses = 0,
            },
        };

        try self.property_indexes.put(index_name, index);
        self.statistics.total_indexes += 1;
    }

    pub fn insertIntoVectorIndex(
        self: *IndexManager,
        index_name: []const u8,
        vector_data: []const f32,
        node_id: u64,
    ) !void {
        if (self.vector_indexes.get(index_name)) |vector_idx| {
            const hnsw_index: *hnsw.Hnsw = @ptrCast(@alignCast(vector_idx));
            try hnsw_index.insert(node_id, vector_data);
        } else if (self.property_indexes.getPtr(index_name)) |index| {
            if (index.vector_index) |vector_idx| {
                const hnsw_index: *hnsw.Hnsw = @ptrCast(@alignCast(vector_idx));
                try hnsw_index.insert(node_id, vector_data);
                index.statistics.entries += 1;
                index.statistics.write_count += 1;
                self.statistics.total_entries += 1;
            }
        }
    }

    pub fn knnSearchVectorIndex(
        self: *IndexManager,
        index_name: []const u8,
        query_vector: []const f32,
        k: usize,
    ) ![]struct { id: u64, score: f64 } {
        const t0 = otel.internal.clock.unixNanoNow();
        if (self.vector_indexes.get(index_name)) |vector_idx| {
            const hnsw_index: *hnsw.Hnsw = @ptrCast(@alignCast(vector_idx));
            const raw_results = try hnsw_index.knnSearch(query_vector, @intCast(k));
            const elapsed_s = @as(f64, @floatFromInt(otel.internal.clock.unixNanoNow() -| t0)) / @as(f64, std.time.ns_per_s);
            otel_metrics.recordHnswSearch(.l2, elapsed_s);
            return try mapSearchResults(self.allocator, raw_results);
        } else if (self.property_indexes.getPtr(index_name)) |index| {
            if (index.vector_index) |vector_idx| {
                const hnsw_index: *hnsw.Hnsw = @ptrCast(@alignCast(vector_idx));
                index.statistics.read_count += 1;
                const raw_results = try hnsw_index.knnSearch(query_vector, @intCast(k));
                const elapsed_s = @as(f64, @floatFromInt(otel.internal.clock.unixNanoNow() -| t0)) / @as(f64, std.time.ns_per_s);
                otel_metrics.recordHnswSearch(.l2, elapsed_s);
                return try mapSearchResults(self.allocator, raw_results);
            }
        }

        return try self.allocator.alloc(struct { id: u64, score: f64 }, 0);
    }

    fn mapSearchResults(
        allocator: std.mem.Allocator,
        raw_results: []const hnsw.SearchResult,
    ) ![]struct { id: u64, score: f64 } {
        const results = try allocator.alloc(struct { id: u64, score: f64 }, raw_results.len);
        for (raw_results, 0..) |result, i| {
            results[i] = .{
                .id = result.id,
                .score = @as(f64, result.distance),
            };
        }
        allocator.free(raw_results);
        return results;
    }

    // Advanced type index management functions
    //
    // `rebuild_mutex` guards the wrapper maps (its other readers and every
    // teardown hold it): a create takes it, the *Locked* variants are for a
    // caller that holds it.

    pub fn createAdvancedVectorIndex(
        self: *IndexManager,
        name: []const u8,
        dimension: u16,
        metric: advanced_types.VectorIndexWrapper.DistanceMetric,
    ) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        return self.createAdvancedVectorIndexLocked(name, dimension, metric);
    }

    fn createAdvancedVectorIndexLocked(
        self: *IndexManager,
        name: []const u8,
        dimension: u16,
        metric: advanced_types.VectorIndexWrapper.DistanceMetric,
    ) !void {
        if (name.len == 0 or name.len > 255) return error.InvalidInput;
        if (dimension > 8192) return error.InvalidInput;

        if (self.advanced_vector_indexes.contains(name)) {
            return error.IndexAlreadyExists;
        }

        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);

        const wrapper = try self.allocator.create(advanced_types.VectorIndexWrapper);
        errdefer self.allocator.destroy(wrapper);

        wrapper.* = try advanced_types.VectorIndexWrapper.init(self.allocator, dimension, metric);
        errdefer wrapper.deinit();

        try self.advanced_vector_indexes.put(owned_name, wrapper);
        self.statistics.total_indexes += 1;
    }

    pub fn createAdvancedSpatialIndex(
        self: *IndexManager,
        name: []const u8,
    ) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        return self.createAdvancedSpatialIndexLocked(name);
    }

    fn createAdvancedSpatialIndexLocked(
        self: *IndexManager,
        name: []const u8,
    ) !void {
        if (name.len == 0 or name.len > 255) return error.InvalidInput;

        if (self.advanced_spatial_indexes.contains(name)) {
            return error.IndexAlreadyExists;
        }

        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);

        const wrapper = try self.allocator.create(advanced_types.SpatialIndexWrapper);
        errdefer self.allocator.destroy(wrapper);

        wrapper.* = try advanced_types.SpatialIndexWrapper.init(self.allocator);
        errdefer wrapper.deinit();

        try self.advanced_spatial_indexes.put(owned_name, wrapper);
        self.statistics.total_indexes += 1;
    }

    pub fn createAdvancedNetworkIndex(
        self: *IndexManager,
        name: []const u8,
    ) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        return self.createAdvancedNetworkIndexLocked(name);
    }

    fn createAdvancedNetworkIndexLocked(
        self: *IndexManager,
        name: []const u8,
    ) !void {
        if (self.advanced_network_indexes.contains(name)) {
            return error.IndexAlreadyExists;
        }

        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);

        const wrapper = try self.allocator.create(advanced_types.NetworkIndexWrapper);
        wrapper.* = try advanced_types.NetworkIndexWrapper.init(self.allocator);

        try self.advanced_network_indexes.put(owned_name, wrapper);
        self.statistics.total_indexes += 1;
    }

    pub fn createAdvancedSignatureIndex(
        self: *IndexManager,
        name: []const u8,
    ) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        return self.createAdvancedSignatureIndexLocked(name);
    }

    fn createAdvancedSignatureIndexLocked(
        self: *IndexManager,
        name: []const u8,
    ) !void {
        if (self.advanced_signature_indexes.contains(name)) {
            return error.IndexAlreadyExists;
        }

        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);

        const wrapper = try self.allocator.create(advanced_types.SignatureIndexWrapper);
        wrapper.* = try advanced_types.SignatureIndexWrapper.init(self.allocator);

        try self.advanced_signature_indexes.put(owned_name, wrapper);
        self.statistics.total_indexes += 1;
    }

    pub fn createAdvancedIntervalIndex(
        self: *IndexManager,
        name: []const u8,
    ) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        return self.createAdvancedIntervalIndexLocked(name);
    }

    fn createAdvancedIntervalIndexLocked(
        self: *IndexManager,
        name: []const u8,
    ) !void {
        if (self.advanced_interval_indexes.contains(name)) {
            return error.IndexAlreadyExists;
        }

        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);

        const wrapper = try self.allocator.create(advanced_types.IntervalIndexWrapper);
        wrapper.* = advanced_types.IntervalIndexWrapper.init(self.allocator);

        try self.advanced_interval_indexes.put(owned_name, wrapper);
        self.statistics.total_indexes += 1;
    }

    pub fn createAdvancedJsonbIndex(
        self: *IndexManager,
        name: []const u8,
    ) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        return self.createAdvancedJsonbIndexLocked(name);
    }

    fn createAdvancedJsonbIndexLocked(
        self: *IndexManager,
        name: []const u8,
    ) !void {
        if (self.advanced_jsonb_indexes.contains(name)) {
            return error.IndexAlreadyExists;
        }

        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);

        const index = try self.allocator.create(jsonb_inverted.JsonbInvertedIndex);
        index.* = jsonb_inverted.JsonbInvertedIndex.init(self.allocator);

        try self.advanced_jsonb_indexes.put(owned_name, index);
        self.statistics.total_indexes += 1;
    }

    pub fn createAdvancedDomainIndex(
        self: *IndexManager,
        name: []const u8,
    ) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        return self.createAdvancedDomainIndexLocked(name);
    }

    fn createAdvancedDomainIndexLocked(
        self: *IndexManager,
        name: []const u8,
    ) !void {
        if (self.advanced_domain_indexes.contains(name)) {
            return error.IndexAlreadyExists;
        }

        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);

        const index = try self.allocator.create(domain_trie.DomainTrie);
        index.* = domain_trie.DomainTrie.init(self.allocator);

        try self.advanced_domain_indexes.put(owned_name, index);
        self.statistics.total_indexes += 1;
    }

    // Advanced type index operations

    // =======================================================================
    // Vector-index reader handles (refcount + quiescence).
    //
    // `Hnsw.deinit` does not take the index's own rw_lock, so a search that is
    // already inside the graph gets NO lifetime protection from the library —
    // exactly the posture `fts.Engine.deinit` documents, which is why the fts
    // adapter pins every reader. Both writers here destroy a live wrapper (the
    // shadow SWAP in `rebuildAdvancedVectorIndexNonBlocking` and
    // `dropAdvancedIndex`), so every read path that dereferences a wrapper
    // WITHOUT holding `rebuild_mutex` must pin it first.
    //
    // Code that already holds `rebuild_mutex` needs no pin: every teardown runs
    // under that mutex, so "mutex held ⇒ no wrapper can be destroyed".
    // =======================================================================

    // CANARY: REQ=REQ-VECTOR-INDEX-READER-QUIESCENCE-001; FEATURE="VectorIndex"; ASPECT=ReaderHandleApi; STATUS=TESTED; TEST=tests/test_vector_index_reader_quiescence.zig; OWNER=index; UPDATED=2026-09-01
    /// Pin the live wrapper for `index_name` and return it. EVERY caller must
    /// pair this with `releaseVectorIndex` via a `defer` placed on the line
    /// IMMEDIATELY after the call, before any early return can fire — the
    /// reference is what keeps DROP INDEX and the rebuild swap from destroying
    /// the wrapper mid-search.
    ///
    /// `error.IndexNotFound` when the name is absent OR already retired, so a
    /// dangling pointer is never handed out.
    pub fn requireVectorIndex(
        self: *IndexManager,
        index_name: []const u8,
    ) !*advanced_types.VectorIndexWrapper {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        return self.requireVectorIndexLocked(index_name);
    }

    /// `requireVectorIndex` for a caller that ALREADY holds `rebuild_mutex`.
    fn requireVectorIndexLocked(
        self: *IndexManager,
        index_name: []const u8,
    ) !*advanced_types.VectorIndexWrapper {
        const wrapper = self.advanced_vector_indexes.get(index_name) orelse return error.IndexNotFound;
        if (wrapper.dropped) return error.IndexNotFound;
        wrapper.refs += 1;
        return wrapper;
    }

    // CANARY: REQ=REQ-VECTOR-INDEX-READER-QUIESCENCE-002; FEATURE="VectorIndex"; ASPECT=DropWaitsForReaders; STATUS=TESTED; TEST=tests/test_vector_index_reader_quiescence.zig; OWNER=index; UPDATED=2026-09-01
    /// Drop the in-flight reference taken by `requireVectorIndex`. When the
    /// last reference on a RETIRED wrapper drains, wakes the teardown waiting
    /// on it. The broadcast happens AFTER `rebuild_mutex` is released so the
    /// woken waiter is not handed a lock we still hold; see
    /// `fts_storage_adapter.releaseIndex` for the full lost-wakeup argument
    /// (the waiter registers itself before parking, inside `waitUncancelable`).
    pub fn releaseVectorIndex(
        self: *IndexManager,
        wrapper: *advanced_types.VectorIndexWrapper,
    ) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        if (wrapper.refs > 0) wrapper.refs -= 1;
        const wake = wrapper.refs == 0 and wrapper.dropped;
        self.rebuild_mutex.unlock(io);
        if (wake) self.vector_drained.broadcast(io);
    }

    // CANARY: REQ=REQ-AUDIT-I1-CHECK-THREAD; FEATURE="VectorIndex"; ASPECT=BackgroundGraphCheck; STATUS=TESTED; TEST=tests/test_audit_vector_overwrite.zig; OWNER=index; UPDATED=2026-12-23
    /// Have the graph of `wrapper`, which the caller has a pin on, judged on a
    /// thread of its own when that is due. One check runs at a time: while
    /// another index's does, and when no thread can be had, the queries of this
    /// one go on comparing, and the next of them asks again.
    fn checkGraphIfDue(self: *IndexManager, index_name: []const u8, wrapper: *advanced_types.VectorIndexWrapper) void {
        if (!wrapper.checkDue()) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        if (self.checking or wrapper.dropped) return;
        // It ended: it takes no lock any more.
        if (self.check_thread) |t| t.join();
        const name = self.allocator.dupe(u8, index_name) catch return;
        // error-policy: A — the next query asks again.
        self.check_thread = std.Thread.spawn(.{}, checkGraphThread, .{ self, name, wrapper }) catch null;
        if (self.check_thread == null) return self.allocator.free(name);
        self.checking = true;
        wrapper.refs += 1;
    }

    fn checkGraphThread(self: *IndexManager, index_name: []u8, wrapper: *advanced_types.VectorIndexWrapper) void {
        defer self.allocator.free(index_name);
        wrapper.checkGraph();
        logVerdict(index_name, wrapper);
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        wrapper.refs -= 1;
        self.checking = false;
        const wake = wrapper.refs == 0 and wrapper.dropped;
        self.rebuild_mutex.unlock(io);
        if (wake) self.vector_drained.broadcast(io);
    }

    // CANARY: REQ=REQ-AUDIT-I1-VERDICT-LOG; FEATURE="VectorIndex"; ASPECT=GraphVerdictLogged; STATUS=TESTED; TEST=tests/test_audit_vector_overwrite.zig; OWNER=index; UPDATED=2026-12-23
    /// Say how the queries of the index are answered from now on.
    fn logVerdict(index_name: []const u8, wrapper: *advanced_types.VectorIndexWrapper) void {
        if (wrapper.stop.load(.acquire)) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        wrapper.map_lock.lockSharedUncancelable(io);
        const v = wrapper.graph;
        const judged = wrapper.judged;
        wrapper.map_lock.unlockShared(io);
        // Too much was inserted meanwhile: another check follows.
        if (!judged) return;
        // The key of an index is its graph's name, 0x1f and its own.
        const cut = std.mem.indexOfScalar(u8, index_name, 0x1f);
        const attrs = [_]logging.Attr{
            .string("index", if (cut) |c| index_name[c + 1 ..] else index_name),
            .string("graph", if (cut) |c| index_name[0..c] else ""),
            .string("search", if (v.use) "graph, approximate" else "every vector compared, exact"),
            .uint("vectors", v.checked),
            .uint("beam", v.beam),
            .float("own_found_percent", v.worst_own),
            .float("recall_percent", v.worst),
        };
        // The recall is not measured once too few own vectors are found.
        const told = if (v.worst_own < vector_graph_check.min_own_percent) attrs[0 .. attrs.len - 1] else &attrs;
        const log = logging.scoped("index");
        if (v.use) log.info("vector index graph accepted", told) else log.warn("vector index graph refused", told);
    }

    /// Whether the graph of vector index `index_name` answers its queries, as
    /// far as the last check goes; null while a check is due or runs.
    pub fn vectorGraphInUse(self: *IndexManager, index_name: []const u8) ?bool {
        const wrapper = self.requireVectorIndex(index_name) catch return null;
        defer self.releaseVectorIndex(wrapper);
        if (wrapper.checkDue()) return null;
        return wrapper.graphInUse();
    }

    /// Retire `wrapper`: mark it dropped, wait for every in-flight reader to
    /// release, then tear it down and release its entries from the statistics.
    ///
    /// PRECONDITION: `rebuild_mutex` is held AND `wrapper` has already been
    /// removed (or replaced) in `advanced_vector_indexes`, so no new pin can be
    /// taken against it. The wait uses `waitUncancelable`, which releases the
    /// mutex while parked — unrelated lookups and the very `releaseVectorIndex`
    /// this is waiting for both proceed. NEVER call this while holding a graph
    /// lock that an in-flight reader could need (no read path does: a pinned
    /// knn touches only the wrapper).
    fn retireVectorWrapperLocked(
        self: *IndexManager,
        wrapper: *advanced_types.VectorIndexWrapper,
    ) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        wrapper.dropped = true;
        wrapper.stop.store(true, .release);
        while (wrapper.refs != 0) self.vector_drained.waitUncancelable(io, &self.rebuild_mutex);
        // Sole owner from here: unreachable through the registry and drained to
        // zero references, so no other thread holds this pointer.
        // CANARY: REQ=REQ-VECTOR-INDEX-READER-QUIESCENCE-004; FEATURE="VectorIndex"; ASPECT=EntryStatisticsNoDrift; STATUS=TESTED; TEST=tests/test_vector_index_reader_quiescence.zig; OWNER=index; UPDATED=2026-09-01
        // The retired wrapper's rows leave the total with it. Without this a
        // rebuild reported 2N entries for an N-row index and a dropped index's
        // rows stayed in the total forever.
        const entries: u64 = wrapper.ids.count();
        self.statistics.total_entries -|= entries;
        wrapper.deinit();
        self.allocator.destroy(wrapper);
    }

    /// Insert one vector into `index_name`'s wrapper.
    ///
    /// Pins the wrapper for the duration of the insert; a caller that already
    /// holds `rebuild_mutex` must use `insertIntoAdvancedVectorIndexLocked`
    /// instead (this one would self-deadlock).
    pub fn insertIntoAdvancedVectorIndex(
        self: *IndexManager,
        index_name: []const u8,
        vector_value: vector_types.VectorF32,
        entity_id: u64,
    ) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        return self.insertIntoAdvancedVectorIndexLocked(index_name, vector_value, entity_id);
    }

    /// `insertIntoAdvancedVectorIndex` for a caller that ALREADY holds
    /// `rebuild_mutex` (the backfill and the incremental-insert fast path). No
    /// pin is needed: teardown only ever runs under that same mutex.
    fn insertIntoAdvancedVectorIndexLocked(
        self: *IndexManager,
        index_name: []const u8,
        vector_value: vector_types.VectorF32,
        entity_id: u64,
    ) !void {
        const wrapper = self.advanced_vector_indexes.get(index_name) orelse return error.IndexNotFound;
        if (wrapper.dropped) return error.IndexNotFound;
        const present = wrapper.contains(entity_id);
        try wrapper.insert(entity_id, vector_value);
        if (!present) self.statistics.total_entries += 1;
    }

    pub fn insertIntoAdvancedSpatialIndex(
        self: *IndexManager,
        index_name: []const u8,
        location: @import("../types/geographic.zig").LatLon,
        entity_id: u64,
    ) !void {
        if (self.advanced_spatial_indexes.getPtr(index_name)) |wrapper| {
            try wrapper.*.insert(entity_id, location);
            self.statistics.total_entries += 1;
        } else {
            return error.IndexNotFound;
        }
    }

    pub fn insertIntoAdvancedNetworkIndex(
        self: *IndexManager,
        index_name: []const u8,
        value: @import("../storage/heap.zig").Value,
        entity_id: u64,
    ) !void {
        if (self.advanced_network_indexes.getPtr(index_name)) |wrapper| {
            try wrapper.*.insert(entity_id, value);
            self.statistics.total_entries += 1;
        } else {
            return error.IndexNotFound;
        }
    }

    pub fn insertIntoAdvancedIntervalIndex(
        self: *IndexManager,
        index_name: []const u8,
        lower: i32,
        upper: i32,
        entity_id: u64,
    ) !void {
        if (self.advanced_interval_indexes.getPtr(index_name)) |wrapper| {
            const r = try @import("../types/range.zig").IntRange.init(lower, upper, .inclusive_exclusive);
            try wrapper.*.tree.insert(r, @as(usize, @intCast(entity_id)));
            self.statistics.total_entries += 1;
        } else {
            return error.IndexNotFound;
        }
    }

    pub fn insertIntoAdvancedJsonbIndex(
        self: *IndexManager,
        index_name: []const u8,
        entity_id: u64,
        document: jsonb.JsonbDocument,
    ) !void {
        if (self.advanced_jsonb_indexes.getPtr(index_name)) |index| {
            try index.*.indexDocument(entity_id, document);
            self.statistics.total_entries += 1;
        } else {
            return error.IndexNotFound;
        }
    }

    pub fn insertIntoAdvancedDomainIndex(
        self: *IndexManager,
        index_name: []const u8,
        domain: url.Domain,
        entity_id: u64,
    ) !void {
        if (self.advanced_domain_indexes.getPtr(index_name)) |index| {
            try index.*.insert(domain, entity_id);
            self.statistics.total_entries += 1;
        } else {
            return error.IndexNotFound;
        }
    }

    /// knn against `index_name`. The wrapper is PINNED across the search: a
    /// concurrent DROP INDEX / rebuild swap waits for this reference before
    /// tearing the HNSW graph down (`Hnsw.deinit` takes no rw_lock, so nothing
    /// else would stop it from freeing the graph mid-search).
    // CANARY: REQ=REQ-VECTOR-INDEX-READER-QUIESCENCE-001; FEATURE="VectorIndex"; ASPECT=ReaderHandleApi; STATUS=TESTED; TEST=tests/test_vector_index_reader_quiescence.zig; OWNER=index; UPDATED=2026-09-01
    pub fn queryAdvancedVectorIndex(
        self: *IndexManager,
        index_name: []const u8,
        query_vector: @import("../types/vector.zig").VectorF32,
        k: u32,
    ) ![]advanced_types.VectorSearchResult {
        const wrapper = try self.requireVectorIndex(index_name);
        defer self.releaseVectorIndex(wrapper);
        self.checkGraphIfDue(index_name, wrapper);
        return try wrapper.search(query_vector, k, self.allocator);
    }

    // CANARY: REQ=REQ-VECTOR-INDEX-READER-QUIESCENCE-001; FEATURE="VectorIndex"; ASPECT=ReaderHandleApi; STATUS=TESTED; TEST=tests/test_vector_index_reader_quiescence.zig; OWNER=index; UPDATED=2026-09-01
    pub fn queryAdvancedVectorIndexWithMetric(
        self: *IndexManager,
        index_name: []const u8,
        query_vector: @import("../types/vector.zig").VectorF32,
        k: u32,
        metric: advanced_types.VectorIndexWrapper.DistanceMetric,
    ) ![]advanced_types.VectorSearchResult {
        const wrapper = blk: {
            const io = std.Io.Threaded.global_single_threaded.io();
            self.rebuild_mutex.lockUncancelable(io);
            defer self.rebuild_mutex.unlock(io);
            const w = self.advanced_vector_indexes.get(index_name) orelse return error.IndexNotFound;
            // It lacks the rows its first build has yet to give it.
            if (!w.built) return error.IndexNotFound;
            break :blk try self.requireVectorIndexLocked(index_name);
        };
        defer self.releaseVectorIndex(wrapper);
        self.checkGraphIfDue(index_name, wrapper);
        return try wrapper.searchWithMetric(query_vector, k, metric, self.allocator);
    }

    pub fn searchAdvancedVectorIndex(
        self: *IndexManager,
        index_name: []const u8,
        query_vector: @import("../types/vector.zig").VectorF32,
        k: u32,
    ) ![]struct { id: u64, score: f64 } {
        const results = try self.queryAdvancedVectorIndex(index_name, query_vector, k);
        defer self.allocator.free(results);

        const converted = try self.allocator.alloc(struct { id: u64, score: f64 }, results.len);
        for (results, 0..) |result, i| {
            converted[i] = .{
                .id = result.node_id,
                .score = result.distance,
            };
        }
        return converted;
    }

    pub fn queryAdvancedSpatialIndex(
        self: *IndexManager,
        index_name: []const u8,
        query_location: @import("../types/geographic.zig").LatLon,
        radius_km: f64,
    ) ![]advanced_types.SpatialSearchResult {
        if (self.advanced_spatial_indexes.getPtr(index_name)) |wrapper| {
            return try wrapper.*.searchWithinRadius(query_location, radius_km, self.allocator);
        } else {
            return error.IndexNotFound;
        }
    }

    pub fn registerAdvancedPropertyIndex(
        self: *IndexManager,
        index_name: []const u8,
        label: []const u8,
        property: []const u8,
        index_type: IndexType,
    ) !void {
        return self.registerAdvancedPropertyIndexInGraph(index_name, "", label, property, index_type);
    }

    /// SONNY-6703: `registerAdvancedPropertyIndex` for an index that serves ONE
    /// graph (`graph` non-empty): the backfill, the rebuilds and the
    /// incremental inserts of this index see that graph's rows only.
    /// `index_name` is the runtime key (`runtimeKey`).
    pub fn registerAdvancedPropertyIndexInGraph(
        self: *IndexManager,
        index_name: []const u8,
        graph: []const u8,
        label: []const u8,
        property: []const u8,
        index_type: IndexType,
    ) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        if (self.advanced_property_indexes.contains(index_name)) return;

        const owned_key = try self.allocator.dupe(u8, index_name);
        errdefer self.allocator.free(owned_key);
        const owned_name = try self.allocator.dupe(u8, index_name);
        errdefer self.allocator.free(owned_name);
        const owned_label = try self.allocator.dupe(u8, label);
        errdefer self.allocator.free(owned_label);
        const owned_prop = try self.allocator.dupe(u8, property);
        errdefer self.allocator.free(owned_prop);
        const owned_graph = if (graph.len > 0) try self.allocator.dupe(u8, graph) else "";
        errdefer if (owned_graph.len > 0) self.allocator.free(owned_graph);

        self.property_registry_lock.lockUncancelable(io);
        defer self.property_registry_lock.unlock(io);
        try self.advanced_property_indexes.put(owned_key, .{
            .name = owned_name,
            .label = owned_label,
            .property = owned_prop,
            .index_type = index_type,
            .graph = owned_graph,
            .generation = self.index_generations + 1,
            .metric = if (self.advanced_vector_indexes.get(index_name)) |w| w.metric else .l2,
        });
        self.index_generations += 1;
    }

    // CANARY: REQ=REQ-GAP-0918-VECTOR-INDEX-VALIDATION; FEATURE="VectorIndex"; ASPECT=DimensionWriteCheck; STATUS=TESTED; TEST=tests/test_gap0918_vector_validation.zig; OWNER=index; UPDATED=2026-07-10
    /// GAP-0918: register a vector-indexed (label, property) pair in the
    /// lightweight dimension-validation registry. The first vector written
    /// establishes the dimension; later mismatches are rejected.
    pub fn registerVectorDimValidation(
        self: *IndexManager,
        index_name: []const u8,
        label: []const u8,
        property: []const u8,
    ) !void {
        return self.registerVectorDimValidationInGraph(index_name, "", label, property, 0);
    }

    // CANARY: REQ=REQ-SONNY-7103-EMBEDDING-SPACE-PINNING; FEATURE="VectorIndex"; ASPECT=PinFromCatalog; STATUS=TESTED; TEST=tests/test_sonny7103_embedding_space_pinning.zig; OWNER=index; UPDATED=2026-12-04
    /// SONNY-6703: `registerVectorDimValidation` for an index of one graph
    /// (`graph` non-empty): its pin applies to writes in that graph only.
    ///
    /// SONNY-7103: `pinned_dim` is the dimension the catalog row records
    /// (`IndexInfo.dimension`: declared at CREATE INDEX, or pinned by the
    /// index's first vector and persisted then), 0 when it records none. A
    /// recorded dimension is the pin, whatever the store holds: it survives a
    /// restart, and the deletion of every vector, which the dimension derived
    /// from stored data (`seedVectorDim`) did not. An entry already held is
    /// given a recorded dimension it lacks.
    pub fn registerVectorDimValidationInGraph(
        self: *IndexManager,
        index_name: []const u8,
        graph: []const u8,
        label: []const u8,
        property: []const u8,
        pinned_dim: u16,
    ) !void {
        if (self.vector_dim_registry.getPtr(index_name)) |existing| {
            if (pinned_dim != 0 and existing.dim == 0) {
                existing.dim = pinned_dim;
                existing.seed_attempted = true;
            }
            return;
        }
        const owned_key = try self.allocator.dupe(u8, index_name);
        errdefer self.allocator.free(owned_key);
        const owned_label = try self.allocator.dupe(u8, label);
        errdefer self.allocator.free(owned_label);
        const owned_prop = try self.allocator.dupe(u8, property);
        errdefer self.allocator.free(owned_prop);
        const owned_graph: ?[]const u8 = if (graph.len > 0) try self.allocator.dupe(u8, graph) else null;
        errdefer if (owned_graph) |g| self.allocator.free(g);
        try self.vector_dim_registry.put(owned_key, .{
            .label = owned_label,
            .property = owned_prop,
            .graph = owned_graph,
            .dim = pinned_dim,
            .seed_attempted = pinned_dim != 0,
        });
    }

    /// SONNY-7103: establish the pin of the registered index `index_name`
    /// from data already committed, if it has none and has not tried yet
    /// (`seedVectorDim`, which persists what it finds). For an index whose
    /// catalog row records no dimension (one created before dimensions were
    /// persisted): its pin is taken from its existing vectors on the first
    /// touch after the upgrade, a write's or a knn()'s.
    pub fn seedVectorDimPin(self: *IndexManager, index_name: []const u8) !void {
        const meta = self.vector_dim_registry.getPtr(index_name) orelse return;
        if (meta.dim == 0 and !meta.seed_attempted) try self.seedVectorDim(meta);
    }

    /// SONNY-7103: is a vector index on `property` serving `graph` marked
    /// ambiguous (its stored vectors disagree; no pin)? knn() over the
    /// property is refused then, whichever path would answer it.
    pub fn vectorDimAmbiguousForProperty(self: *IndexManager, graph: []const u8, property: []const u8) bool {
        var iter = self.vector_dim_registry.iterator();
        while (iter.next()) |entry| {
            const meta = entry.value_ptr;
            if (!meta.ambiguous) continue;
            if (!std.mem.eql(u8, meta.property, property)) continue;
            if (!dimEntryServesGraph(meta, graph)) continue;
            return true;
        }
        return false;
    }

    /// SONNY-7103: the pin of the registered index `index_name` (0: none),
    /// or `error.VectorIndexDimensionAmbiguous` when its stored vectors are
    /// of more than one dimension and none could be pinned.
    pub fn vectorDimPin(self: *IndexManager, index_name: []const u8) error{VectorIndexDimensionAmbiguous}!u16 {
        const meta = self.vector_dim_registry.get(index_name) orelse return 0;
        if (meta.ambiguous) return error.VectorIndexDimensionAmbiguous;
        return meta.dim;
    }

    // CANARY: REQ=REQ-ENG-3912-VECTOR-DIM-LIFECYCLE; FEATURE="VectorIndex"; ASPECT=DimRegistryFollowsCatalog; STATUS=TESTED; TEST=tests/test_eng3912_dim_pinning.zig; OWNER=index; UPDATED=2026-08-25
    /// ENG-3912(d): drop every dimension pin. The registry is DERIVED from the
    /// catalog (it is re-registered from the reloaded index rows), so it is
    /// released with the catalog — otherwise the entries a catalog load
    /// created would outlive it with nothing able to free them.
    pub fn clearVectorDimRegistry(self: *IndexManager) void {
        var it = self.vector_dim_registry.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.label);
            self.allocator.free(entry.value_ptr.property);
            if (entry.value_ptr.graph) |g| self.allocator.free(g);
        }
        self.vector_dim_registry.clearAndFree();
    }

    // CANARY: REQ=REQ-ENG-3912-VECTOR-DIM-LIFECYCLE; FEATURE="VectorIndex"; ASPECT=DimValidationUnregister; STATUS=TESTED; TEST=tests/test_eng3912_dim_pinning.zig; OWNER=index; UPDATED=2026-08-25
    /// ENG-3912(b): drop an index's dimension pin. Without this, `DROP INDEX`
    /// left the pin in force with NO index present — the property stayed
    /// locked to a dimension that nothing was indexing any more, and there was
    /// no statement that could clear it. Frees the duped strings symmetrically
    /// with `registerVectorDimValidation`. A no-op for an unknown name, so the
    /// DROP path can call it unconditionally.
    pub fn unregisterVectorDimValidation(self: *IndexManager, index_name: []const u8) void {
        if (self.vector_dim_registry.fetchRemove(index_name)) |kv| {
            self.allocator.free(kv.key);
            self.allocator.free(kv.value.label);
            self.allocator.free(kv.value.property);
            if (kv.value.graph) |g| self.allocator.free(g);
        }
    }

    // CANARY: REQ=REQ-ENG-3912-VECTOR-DIM-LIFECYCLE; FEATURE="VectorIndex"; ASPECT=DimValidatePure; STATUS=TESTED; TEST=tests/test_eng3912_dim_pinning.zig; OWNER=index; UPDATED=2026-08-25
    /// GAP-0918: validate the dimension of a vector being written under an
    /// HNSW-indexed (label, property). Before that check a dim-3 vector was
    /// silently accepted into a dim-4 index — mixed-dimension vectors under
    /// one index with no signal to the caller.
    ///
    /// ENG-3912(a) — THIS FUNCTION IS PURE WITH RESPECT TO THE CANDIDATE
    /// WRITE. It used to ADOPT the candidate's dimension as a side effect
    /// (`if (meta.dim == 0) meta.dim = dim`). Because it is called from the
    /// statement-level atomicity PRE-PASS (execution/write_precheck.zig),
    /// which runs BEFORE the write is allowed, a statement that was then
    /// REFUSED still left its first vector's dimension pinned forever — a
    /// refused `CREATE (…dim3…), (…dim4…)` bricked the property at dim 3 with
    /// ZERO rows stored and no statement able to clear it. Adoption now lives
    /// in `adoptVectorDimension`, called only AFTER a write commits.
    ///
    /// Deriving the pin from data that is ALREADY COMMITTED (`seedVectorDim`)
    /// is a different thing and is still done here: it cannot pin a dimension
    /// that no stored vector has.
    pub fn checkVectorDimensionForWrite(
        self: *IndexManager,
        labels: []const []const u8,
        property: []const u8,
        dim: u16,
    ) !void {
        return self.checkVectorDimensionForWriteInGraph(null, labels, property, dim);
    }

    // CANARY: REQ=REQ-ENG-3922-VECTOR-DIM-GUARD; FEATURE="VectorIndex"; ASPECT=UnindexedDimWriteCheck; STATUS=TESTED; TEST=tests/test_eng3922_dim_guard.zig; OWNER=index; UPDATED=2026-08-29
    /// `checkVectorDimensionForWrite` extended to the UNINDEXED case (ENG-3922).
    ///
    /// The indexed pins are consulted first and, when one covers the pair, they
    /// are the whole answer — their process-wide scope is deliberate (see
    /// `vector_dim_unindexed`). Only when NO index guards the pair does the
    /// per-graph pin apply, created lazily here and seeded from committed data.
    ///
    /// Still PURE with respect to the candidate write: nothing the caller is
    /// about to write is adopted, so a statement refused after this point leaves
    /// no pin behind (ENG-3912(a)). Seeding reads only data that is already
    /// stored, so it cannot pin a dimension no stored vector has.
    ///
    /// `graph` null (no session context to resolve it from) skips the unindexed
    /// half rather than guessing a graph — a mis-scoped pin would refuse a write
    /// that is perfectly valid in its own graph.
    pub fn checkVectorDimensionForWriteInGraph(
        self: *IndexManager,
        graph: ?[]const u8,
        labels: []const []const u8,
        property: []const u8,
        dim: u16,
    ) !void {
        return self.checkVectorDimensionForWriteInGraphExcluding(graph, labels, property, dim, null);
    }

    /// `checkVectorDimensionForWriteInGraph` with the identity of the node the
    /// write REPLACES. The unindexed pin is derived from committed data; on an
    /// overwrite, the row being replaced must not testify against its own
    /// replacement (a re-embedding SET on the sole holder was permanently
    /// refused). The cached pin is therefore only a fast ACCEPT: on a mismatch
    /// the dimension is re-derived from live committed data (excluding
    /// `exclude_node_id`), which also releases a pin whose establishing rows
    /// have all been deleted — the former KNOWN RESIDUAL of ENG-3922.
    pub fn checkVectorDimensionForWriteInGraphExcluding(
        self: *IndexManager,
        graph: ?[]const u8,
        labels: []const []const u8,
        property: []const u8,
        dim: u16,
        exclude_node_id: ?u64,
    ) !void {
        if (try self.checkIndexedVectorDimensionForWrite(graph, labels, property, dim)) return;

        const graph_name = graph orelse return;
        for (labels) |label| {
            const pinned = self.unindexedVectorDim(graph_name, label, property) catch continue;
            if (pinned == 0) continue;
            if (pinned == dim) continue;
            // Cached pin disagrees — it may be stale (rows deleted, or the sole
            // holder is the row this write replaces). Re-derive from committed
            // data. Still PURE w.r.t. the candidate write: `live` reflects only
            // stored data, never the candidate, and a live pin of 0 is NOT
            // written back (a refused statement downstream must leave the
            // conservative cached value in place — ENG-3912(a)).
            const live = try self.scanCommittedVectorDimExcluding(graph_name, label, property, exclude_node_id);
            if (live != 0) self.repinUnindexedVectorDim(graph_name, label, property, live);
            if (live == 0) continue;
            if (live != dim) return error.VectorDimensionMismatch;
        }
    }

    // CANARY: REQ=REQ-ENG-3922-VECTOR-DIM-GUARD; FEATURE="VectorIndex"; ASPECT=UnindexedDimLazySeed; STATUS=TESTED; TEST=tests/test_eng3922_dim_guard.zig; OWNER=index; UPDATED=2026-08-29
    /// The pinned dimension for an unindexed (graph, label, property), or 0 when
    /// no committed vector has established one. The entry is created on first
    /// use and seeded exactly once from committed data.
    ///
    /// The seed scan runs with `vector_dim_mutex` RELEASED — it reads the graph
    /// store, which takes the store's own locks, and this mutex is a leaf that
    /// must never enclose them. The window that opens (two threads scanning the
    /// same pair concurrently) is benign: both read the same committed data and
    /// the first writer wins, so they compute the same dimension.
    ///
    /// The pin is cached process state, trusted as a fast ACCEPT only: when a
    /// candidate write disagrees with it, the checker re-derives the dimension
    /// from live committed data (`checkVectorDimensionForWriteInGraphExcluding`),
    /// so deleting every establishing row — or overwriting the sole holder —
    /// releases the pin without a restart. The re-derive scan runs only on
    /// mismatch, so the common same-dimension write stays O(1).
    fn unindexedVectorDim(
        self: *IndexManager,
        graph: []const u8,
        label: []const u8,
        property: []const u8,
    ) !u16 {
        const io = std.Io.Threaded.global_single_threaded.io();
        const key = try std.fmt.allocPrint(self.allocator, "{s}\x00{s}\x00{s}", .{ graph, label, property });
        defer self.allocator.free(key);

        self.vector_dim_mutex.lockUncancelable(io);
        if (self.vector_dim_unindexed.get(key)) |existing| {
            if (existing.seed_attempted) {
                self.vector_dim_mutex.unlock(io);
                return existing.dim;
            }
        }
        self.vector_dim_mutex.unlock(io);

        const seeded_dim = try self.scanCommittedVectorDim(graph, label, property);

        self.vector_dim_mutex.lockUncancelable(io);
        defer self.vector_dim_mutex.unlock(io);

        if (self.vector_dim_unindexed.getPtr(key)) |existing| {
            if (!existing.seed_attempted) {
                existing.seed_attempted = true;
                if (existing.dim == 0) existing.dim = seeded_dim;
            }
            return existing.dim;
        }

        try self.putUnindexedVectorDim(key, graph, label, property, seeded_dim);
        return seeded_dim;
    }

    /// Insert a new unindexed pin. Caller holds `vector_dim_mutex` and has
    /// already established that `key` is absent.
    fn putUnindexedVectorDim(
        self: *IndexManager,
        key: []const u8,
        graph: []const u8,
        label: []const u8,
        property: []const u8,
        dim: u16,
    ) !void {
        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);
        const owned_graph = try self.allocator.dupe(u8, graph);
        errdefer self.allocator.free(owned_graph);
        const owned_label = try self.allocator.dupe(u8, label);
        errdefer self.allocator.free(owned_label);
        const owned_prop = try self.allocator.dupe(u8, property);
        errdefer self.allocator.free(owned_prop);

        try self.vector_dim_unindexed.put(owned_key, .{
            .label = owned_label,
            .property = owned_prop,
            .graph = owned_graph,
            .dim = dim,
            .seed_attempted = true,
        });
    }

    /// The dimension of the first committed vector under (graph, label,
    /// property), or 0 when the property holds no vector yet. Takes no
    /// index-manager lock (see `unindexedVectorDim`).
    fn scanCommittedVectorDim(
        self: *IndexManager,
        graph: []const u8,
        label: []const u8,
        property: []const u8,
    ) !u16 {
        return try self.scanCommittedVectorDimExcluding(graph, label, property, null);
    }

    /// SONNY-7103: the dimensions of the vectors committed under (`label`,
    /// `property`) in `graph`: the first one found (0: none) and whether any
    /// other differs. CREATE INDEX ... USING vector pins its dimension from
    /// them, and refuses a declared dimension they do not all have.
    pub fn committedVectorDims(
        self: *IndexManager,
        graph: []const u8,
        label: []const u8,
        property: []const u8,
    ) !struct { first: u16, mixed: bool } {
        const store = graph_store.getGlobalStore(self.allocator);
        const ids = store.getNodesByLabel(graph, label) orelse return .{ .first = 0, .mixed = false };
        var first: u16 = 0;
        for (ids) |node_id| {
            const copy = try store.copyNodeProperty(node_id, "", null, property);
            defer store.freeCopiedProperty(copy);
            const d = vectorDimOfPropertyValue(copy.get() orelse continue) orelse continue;
            if (first == 0) {
                first = d;
            } else if (d != first) {
                return .{ .first = first, .mixed = true };
            }
        }
        return .{ .first = first, .mixed = false };
    }

    /// `scanCommittedVectorDim`, skipping `exclude_node_id` — the row a
    /// pending overwrite replaces must not establish the dimension the
    /// overwrite is judged against.
    fn scanCommittedVectorDimExcluding(
        self: *IndexManager,
        graph: []const u8,
        label: []const u8,
        property: []const u8,
        exclude_node_id: ?u64,
    ) !u16 {
        const store = graph_store.getGlobalStore(self.allocator);
        const ids = store.getNodesByLabel(graph, label) orelse return 0;
        for (ids) |node_id| {
            if (exclude_node_id) |ex| {
                if (node_id == ex) continue;
            }
            const copy = try store.copyNodeProperty(node_id, "", null, property);
            defer store.freeCopiedProperty(copy);
            if (vectorDimOfPropertyValue(copy.get() orelse continue)) |stored_dim| return stored_dim;
        }
        return 0;
    }

    /// Establish an unindexed pin from a vector that has just COMMITTED. Only
    /// ever fills in a pin that is not established yet.
    fn adoptUnindexedVectorDim(
        self: *IndexManager,
        graph: []const u8,
        label: []const u8,
        property: []const u8,
        dim: u16,
    ) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const key = std.fmt.allocPrint(self.allocator, "{s}\x00{s}\x00{s}", .{ graph, label, property }) catch return;
        defer self.allocator.free(key);

        self.vector_dim_mutex.lockUncancelable(io);
        defer self.vector_dim_mutex.unlock(io);

        if (self.vector_dim_unindexed.getPtr(key)) |existing| {
            if (existing.dim == 0) {
                existing.dim = dim;
                existing.seed_attempted = true;
            }
            return;
        }
        self.putUnindexedVectorDim(key, graph, label, property, dim) catch return;
    }

    /// Move an ESTABLISHED unindexed pin to `dim` (adopt only fills dim == 0).
    /// Callers pass a dimension that reflects committed data: either a fresh
    /// re-derivation (`scanCommittedVectorDimExcluding`), or a write that has
    /// already passed the dimension check and committed — so overwriting the
    /// cached value can never contradict stored vectors.
    fn repinUnindexedVectorDim(
        self: *IndexManager,
        graph: []const u8,
        label: []const u8,
        property: []const u8,
        dim: u16,
    ) void {
        if (dim == 0) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        const key = std.fmt.allocPrint(self.allocator, "{s}\x00{s}\x00{s}", .{ graph, label, property }) catch return;
        defer self.allocator.free(key);

        self.vector_dim_mutex.lockUncancelable(io);
        defer self.vector_dim_mutex.unlock(io);

        if (self.vector_dim_unindexed.getPtr(key)) |existing| {
            existing.dim = dim;
            existing.seed_attempted = true;
            return;
        }
        self.putUnindexedVectorDim(key, graph, label, property, dim) catch return;
    }

    /// Post-commit sibling of `adoptVectorDimensionInGraph` for the UNINDEXED
    /// half only: a committed overwrite that legitimately changed the sole
    /// holder's dimension must move the established pin with it. Indexed pins
    /// are deliberately process-wide sticky and are not touched. Called only
    /// AFTER the store write commits, with the dimension the check accepted.
    pub fn repinUnindexedVectorDimsInGraph(
        self: *IndexManager,
        graph: ?[]const u8,
        labels: []const []const u8,
        property: []const u8,
        dim: u16,
    ) void {
        if (dim == 0) return;
        var iter = self.vector_dim_registry.iterator();
        while (iter.next()) |entry| {
            if (matchesLabelProperty(entry.value_ptr, labels, property)) return;
        }
        const graph_name = graph orelse return;
        for (labels) |label| {
            self.repinUnindexedVectorDim(graph_name, label, property, dim);
        }
    }

    // CANARY: REQ=REQ-ENG-3922-VECTOR-DIM-GUARD; FEATURE="VectorIndex"; ASPECT=UnindexedDimGraphDrop; STATUS=TESTED; TEST=tests/test_eng3922_dim_guard.zig; OWNER=index; UPDATED=2026-08-29
    /// Release every unindexed pin belonging to `graph`. The pin describes the
    /// graph's committed data, so when the graph is dropped the data — and the
    /// pin's justification — is gone; keeping it would refuse a perfectly valid
    /// write to a freshly re-created graph of the same name.
    // CANARY: REQ=REQ-SONNY-7103-EMBEDDING-SPACE-PINNING; FEATURE="VectorIndex"; ASPECT=IndexedPinCheck; STATUS=TESTED; TEST=tests/test_sonny7103_embedding_space_pinning.zig; OWNER=index; UPDATED=2026-12-04
    /// The INDEXED half of `checkVectorDimensionForWriteInGraphExcluding`:
    /// refuse `dim` when a vector index on (`labels`, `property`) serving
    /// `graph` is pinned to another dimension. True when such an index
    /// exists (its pin is then the whole answer).
    ///
    /// SONNY-7103: called on its own for a value an index takes as a vector
    /// but the unindexed guard never judged (a numeric list, a VECTORI32):
    /// a list `[1.0, 2.0]` written to a property indexed at dimension 3 was
    /// stored, and indexed, as a second embedding space.
    pub fn checkIndexedVectorDimensionForWrite(
        self: *IndexManager,
        graph: ?[]const u8,
        labels: []const []const u8,
        property: []const u8,
        dim: u16,
    ) !bool {
        var indexed = false;
        var iter = self.vector_dim_registry.iterator();
        while (iter.next()) |entry| {
            const meta = entry.value_ptr;
            if (!matchesLabelProperty(meta, labels, property)) continue;
            if (!dimEntryServesGraph(meta, graph)) continue;
            indexed = true;
            if (meta.dim == 0 and !meta.seed_attempted) try self.seedVectorDim(meta);
            if (meta.ambiguous) return error.VectorIndexDimensionAmbiguous; // SONNY-7103
            if (meta.dim == 0) continue;
            if (meta.dim != dim) return error.VectorDimensionMismatch;
        }
        return indexed;
    }

    /// The INDEXED half of `adoptVectorDimensionInGraph`; true when a vector
    /// index on the pair serves `graph`. SONNY-7103: a numeric list or a
    /// VECTORI32 an index takes as a vector pins it as a VECTOR_F32 does.
    pub fn adoptIndexedVectorDimensionInGraph(
        self: *IndexManager,
        graph: ?[]const u8,
        labels: []const []const u8,
        property: []const u8,
        dim: u16,
    ) bool {
        if (dim == 0) return false;
        var indexed = false;
        var iter = self.vector_dim_registry.iterator();
        while (iter.next()) |entry| {
            const meta = entry.value_ptr;
            if (!matchesLabelProperty(meta, labels, property)) continue;
            if (!dimEntryServesGraph(meta, graph)) continue;
            indexed = true;
            if (meta.dim == 0 and !meta.ambiguous) {
                meta.dim = dim;
                meta.seed_attempted = true;
                persistVectorDimPin(meta); // SONNY-7103
            }
        }
        return indexed;
    }

    /// SONNY-6703: DROP GRAPH: tear down the vector indexes of `graph` (their
    /// wrappers, property rows and dimension pins). An index of another graph,
    /// or an engine-wide one, is not the graph's and stays.
    /// Allocates nothing: the graph is gone whether or not there is memory.
    pub fn dropVectorIndexesForGraph(self: *IndexManager, graph: []const u8) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        while (self.vectorIndexOfGraphLocked(graph)) |name| {
            self.unregisterVectorDimValidation(name);
            _ = self.dropAdvancedIndexLocked(name, .vector_f32);
        }
    }

    fn vectorIndexOfGraphLocked(self: *IndexManager, graph: []const u8) ?[]const u8 {
        var it = self.advanced_property_indexes.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.index_type == .vector_f32 and std.mem.eql(u8, e.value_ptr.graph, graph)) return e.value_ptr.name;
        }
        return null;
    }

    pub fn dropUnindexedVectorDimsForGraph(self: *IndexManager, graph: []const u8) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.vector_dim_mutex.lockUncancelable(io);
        defer self.vector_dim_mutex.unlock(io);

        var doomed: std.ArrayList([]const u8) = .empty;
        defer doomed.deinit(self.allocator);

        var iter = self.vector_dim_unindexed.iterator();
        while (iter.next()) |entry| {
            const entry_graph = entry.value_ptr.graph orelse continue;
            if (!std.mem.eql(u8, entry_graph, graph)) continue;
            doomed.append(self.allocator, entry.key_ptr.*) catch return;
        }

        for (doomed.items) |key| {
            if (self.vector_dim_unindexed.fetchRemove(key)) |kv| {
                self.allocator.free(kv.key);
                self.allocator.free(kv.value.label);
                self.allocator.free(kv.value.property);
                if (kv.value.graph) |g| self.allocator.free(g);
            }
        }
    }

    // CANARY: REQ=REQ-ENG-3912-VECTOR-DIM-LIFECYCLE; FEATURE="VectorIndex"; ASPECT=DimAdoptAfterCommit; STATUS=TESTED; TEST=tests/test_eng3912_dim_pinning.zig; OWNER=index; UPDATED=2026-08-25
    /// ENG-3912(a): establish the dimension pin from a vector that has just
    /// been COMMITTED. Called from the single node-property write chokepoint
    /// (`property_mutation.setNodePropertyFromValue`) after the store write
    /// returns, so a refused statement can never pin anything.
    pub fn adoptVectorDimension(
        self: *IndexManager,
        labels: []const []const u8,
        property: []const u8,
        dim: u16,
    ) void {
        self.adoptVectorDimensionInGraph(null, labels, property, dim);
    }

    // CANARY: REQ=REQ-ENG-3922-VECTOR-DIM-GUARD; FEATURE="VectorIndex"; ASPECT=UnindexedDimAdoptAfterCommit; STATUS=TESTED; TEST=tests/test_eng3922_dim_guard.zig; OWNER=index; UPDATED=2026-08-29
    /// `adoptVectorDimension` extended to the per-graph unindexed pins.
    /// Same contract: called only AFTER the store write commits, and it only
    /// ever fills in a pin that is not established yet.
    pub fn adoptVectorDimensionInGraph(
        self: *IndexManager,
        graph: ?[]const u8,
        labels: []const []const u8,
        property: []const u8,
        dim: u16,
    ) void {
        if (dim == 0) return;
        if (self.adoptIndexedVectorDimensionInGraph(graph, labels, property, dim)) return;

        const graph_name = graph orelse return;
        for (labels) |label| {
            self.adoptUnindexedVectorDim(graph_name, label, property, dim);
        }
    }

    // CANARY: REQ=REQ-ENG-3912-VECTOR-DIM-LIFECYCLE; FEATURE="VectorIndex"; ASPECT=DimSeedFromCommittedData; STATUS=TESTED; TEST=tests/test_eng3912_dim_pinning.zig; OWNER=index; UPDATED=2026-08-25
    /// ENG-3912(d): re-establish an unestablished pin from data that is already
    /// stored. The pin is process state, not catalog state, so after a restart
    /// the re-registered entry starts at `dim = 0`; without this the first
    /// post-restart write would set the pin to ITS OWN dimension and the guard
    /// would happily accept a dimension that disagrees with every stored
    /// vector. One shot per entry per process: a miss (no vectors stored yet)
    /// marks the entry seeded so this is not re-run on every write.
    fn seedVectorDim(self: *IndexManager, meta: *VectorDimEntry) !void {
        meta.seed_attempted = true;
        const store = graph_store.getGlobalStore(self.allocator);
        const graph_names = store.listGraphNames(self.allocator) catch return;
        defer {
            for (graph_names) |name| self.allocator.free(name);
            self.allocator.free(graph_names);
        }
        // An INDEXED pin guards an index whose backfill selects by
        // label+property with NO graph filter, so it is seeded from every
        // graph. The per-graph (unindexed) pins seed through
        // `scanCommittedVectorDim` instead, against their own graph only.
        // SONNY-7103: every vector is read, not just the first: the pin is
        // recorded for good, so it is taken only from vectors that agree. An
        // index over vectors of more than one dimension (stored before
        // SONNY-7103 by a path that judged none) is marked ambiguous and
        // refuses writes and knn() with a message that says how to recover.
        var first: u16 = 0;
        var other: u16 = 0;
        for (graph_names) |graph_name| {
            // SONNY-6703: an index of one graph pins from that graph only.
            if (meta.graph) |own| if (!std.mem.eql(u8, own, graph_name)) continue;
            const ids = store.getNodesByLabel(graph_name, meta.label) orelse continue;
            for (ids) |node_id| {
                const copy = try store.copyNodeProperty(node_id, "", null, meta.property);
                defer store.freeCopiedProperty(copy);
                const stored_dim = vectorDimOfPropertyValue(copy.get() orelse continue) orelse continue;
                if (first == 0) {
                    first = stored_dim;
                } else if (stored_dim != first) {
                    other = stored_dim;
                    break;
                }
            }
            if (other != 0) break;
        }
        if (other != 0) {
            meta.ambiguous = true;
            std.log.scoped(.index_manager).warn(
                "vector index on ({s}).{s} holds vectors of dimension {d} and {d} and records none (catalog written before SONNY-7103): writes and knn() on it are refused; DROP INDEX, remove the vectors of the wrong dimension, and CREATE INDEX ... WITH (dimension = N)",
                .{ meta.label, meta.property, first, other },
            );
            return;
        }
        if (first != 0) {
            meta.dim = first;
            persistVectorDimPin(meta); // SONNY-7103
        }
    }

    /// UNSAFE FOR CONCURRENT USE — the returned slice is `meta.name`, the
    /// MANAGER's own allocation, which `removeAdvancedPropertyIndex` frees on
    /// the next DROP INDEX. Kept only for single-threaded callers (tests) that
    /// consume the name immediately. Production read paths must use
    /// `findAdvancedVectorIndexForPropertyAlloc` (owned duplicate) or
    /// `hasAdvancedVectorIndexForProperty` (existence probe, nothing escapes).
    pub fn findAdvancedVectorIndexForProperty(self: *IndexManager, property: []const u8) ?[]const u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.property_registry_lock.lockSharedUncancelable(io);
        defer self.property_registry_lock.unlockShared(io);
        var iter = self.advanced_property_indexes.iterator();
        while (iter.next()) |entry| {
            const meta = entry.value_ptr.*;
            if (meta.index_type == .vector_f32 and std.mem.eql(u8, meta.property, property)) {
                return meta.name;
            }
        }
        return null;
    }

    // CANARY: REQ=REQ-VECTOR-INDEX-READER-QUIESCENCE-005; FEATURE="VectorIndex"; ASPECT=MetadataOwnership; STATUS=TESTED; TEST=tests/test_vector_index_reader_quiescence.zig; OWNER=index; UPDATED=2026-09-01
    /// The name of the vector index registered for `property`, as an
    /// `allocator`-owned DUPLICATE the caller frees.
    ///
    /// Ownership is in the signature on purpose. The borrowed spelling above
    /// hands out `meta.name`, and every caller then holds it across work the
    /// manager knows nothing about — in `eval.zig`'s knn path, across an
    /// O(store) `labelSolelyCarriesProperty` scan — while a concurrent DROP
    /// INDEX frees exactly that allocation in `removeAdvancedPropertyIndex`.
    /// A duplicate cannot be regressed into a dangling read by a later change
    /// to the manager's own free discipline.
    pub fn findAdvancedVectorIndexForPropertyAlloc(
        self: *IndexManager,
        allocator: Allocator,
        property: []const u8,
    ) !?[]u8 {
        return self.findAdvancedVectorIndexForPropertyInGraphAlloc(allocator, null, property);
    }

    /// SONNY-6703: the runtime key of the vector index that serves `graph`
    /// for `property`, an `allocator`-owned duplicate. A null `graph` finds
    /// an index of any graph.
    pub fn findAdvancedVectorIndexForPropertyInGraphAlloc(
        self: *IndexManager,
        allocator: Allocator,
        graph: ?[]const u8,
        property: []const u8,
    ) !?[]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        var iter = self.advanced_property_indexes.iterator();
        while (iter.next()) |entry| {
            const meta = entry.value_ptr.*;
            if (meta.index_type == .vector_f32 and std.mem.eql(u8, meta.property, property) and metaServesGraph(meta, graph)) {
                return try allocator.dupe(u8, meta.name);
            }
        }
        return null;
    }

    /// Existence probe for a vector index on `property`. Nothing escapes the
    /// registry mutex, so this is safe against a concurrent DROP INDEX where
    /// `findAdvancedVectorIndexForProperty(..) != null` is not.
    pub fn hasAdvancedVectorIndexForProperty(self: *IndexManager, property: []const u8) bool {
        return self.hasAdvancedVectorIndexForPropertyInGraph(null, property);
    }

    /// SONNY-6703: the existence probe for the vector index that serves
    /// `graph` (one of that graph, or an engine-wide one). A null `graph`
    /// asks about any graph.
    pub fn hasAdvancedVectorIndexForPropertyInGraph(self: *IndexManager, graph: ?[]const u8, property: []const u8) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        var iter = self.advanced_property_indexes.iterator();
        while (iter.next()) |entry| {
            const meta = entry.value_ptr.*;
            if (meta.index_type == .vector_f32 and std.mem.eql(u8, meta.property, property) and metaServesGraph(meta, graph)) return true;
        }
        return false;
    }

    /// SONNY-6703: the metric the vector index `index_name` was built with,
    /// or null when the manager holds no such index.
    pub fn vectorIndexMetric(self: *IndexManager, index_name: []const u8) ?advanced_types.VectorIndexWrapper.DistanceMetric {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        const w = self.advanced_vector_indexes.get(index_name) orelse return null;
        return w.metric;
    }

    /// SONNY-6703: whether the advanced index `index_name` serves one graph
    /// (false for an engine-wide index, or an unknown name).
    pub fn advancedIndexIsGraphScoped(self: *IndexManager, index_name: []const u8) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        const meta = self.advanced_property_indexes.get(index_name) orelse return false;
        return meta.graph.len > 0;
    }

    /// The LABEL an advanced index is registered for, as an `allocator`-owned
    /// duplicate (caller frees), or null when the index is unknown. Same
    /// ownership reasoning as `findAdvancedVectorIndexForPropertyAlloc`: the
    /// knn authority check holds the label across an O(store) scan.
    pub fn advancedIndexLabelAlloc(
        self: *IndexManager,
        allocator: Allocator,
        index_name: []const u8,
    ) !?[]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        const meta = self.advanced_property_indexes.get(index_name) orelse return null;
        return try allocator.dupe(u8, meta.label);
    }

    /// Whether the advanced index `index_name` (its runtime key) is registered.
    pub fn hasAdvancedIndexNamed(self: *IndexManager, index_name: []const u8) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.property_registry_lock.lockSharedUncancelable(io);
        defer self.property_registry_lock.unlockShared(io);
        return self.advanced_property_indexes.contains(index_name);
    }

    /// Whether `queued` names an advanced index registered for (label, property).
    pub fn anyQueuedForProperty(self: *IndexManager, queued: *const std.StringHashMap(void), label: []const u8, property: []const u8) bool {
        if (queued.count() == 0) return false;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.property_registry_lock.lockSharedUncancelable(io);
        defer self.property_registry_lock.unlockShared(io);
        var iter = self.advanced_property_indexes.iterator();
        while (iter.next()) |entry| {
            const meta = entry.value_ptr.*;
            if (!std.mem.eql(u8, meta.label, label) or !std.mem.eql(u8, meta.property, property)) continue;
            if (queued.contains(meta.name)) return true;
        }
        return false;
    }

    /// Whether any advanced index is registered for a label+property pair (a
    /// scan of the registry). Used by property_mutation to skip expensive
    /// rebuilds when no index exists.
    pub fn hasAdvancedIndexForProperty(self: *IndexManager, label: []const u8, property: []const u8) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.property_registry_lock.lockSharedUncancelable(io);
        defer self.property_registry_lock.unlockShared(io);
        var iter = self.advanced_property_indexes.iterator();
        while (iter.next()) |entry| {
            const meta = entry.value_ptr.*;
            if (std.mem.eql(u8, meta.label, label) and std.mem.eql(u8, meta.property, property)) {
                return true;
            }
        }
        return false;
    }

    /// Whether any advanced index is registered for a label.
    pub fn hasAdvancedIndexForLabel(self: *IndexManager, label: []const u8) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.property_registry_lock.lockSharedUncancelable(io);
        defer self.property_registry_lock.unlockShared(io);
        var iter = self.advanced_property_indexes.iterator();
        while (iter.next()) |entry| {
            if (std.mem.eql(u8, entry.value_ptr.*.label, label)) return true;
        }
        return false;
    }

    /// geode#875 RC-1: incrementally insert ONE entity's vector into every
    /// advanced VECTOR index registered for (label, property), instead of the
    /// O((K+M)·M) full drop+rebuild the write path used to run per write.
    ///
    /// Returns true only when EVERY matching index was updated incrementally.
    /// Returns false (and the caller must fall back to a full rebuild) when:
    ///   * a matching index is not a vector index (no incremental path here),
    ///   * the id is ALREADY present — an OVERWRITE — because HNSW has no
    ///     in-place update/remove, so a second insert would leave a stale
    ///     duplicate; the rebuild rebuilds from the committed store state, and
    ///   * the property value does not coerce to a vector, or the insert failed.
    /// On a false return any partial incremental inserts are harmless: the
    /// caller's rebuild drops and repopulates the index from scratch.
    pub fn tryIncrementalInsertForProperty(
        self: *IndexManager,
        label: []const u8,
        property: []const u8,
        entity_id: u64,
        prop: graph_store.PropertyValue,
    ) bool {
        return self.tryIncrementalInsertForPropertyInGraph(null, label, property, entity_id, prop);
    }

    /// SONNY-6703: `tryIncrementalInsertForProperty` for an entity of `graph`:
    /// only the indexes that serve that graph take it. A null `graph` (the
    /// caller cannot name it) returns false when an index of one graph is
    /// registered for the pair, so the caller's full rebuild, which selects by
    /// graph, answers.
    pub fn tryIncrementalInsertForPropertyInGraph(
        self: *IndexManager,
        graph: ?[]const u8,
        label: []const u8,
        property: []const u8,
        entity_id: u64,
        prop: graph_store.PropertyValue,
    ) bool {
        self.rebuild_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rebuild_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
        return self.applyPropertyWriteLocked(graph, label, property, entity_id, prop);
    }

    // CANARY: REQ=REQ-AUDIT-PS8-COMMIT-ORDER; FEATURE="VectorIndex"; ASPECT=IndexLastCommittedVector; STATUS=TESTED; TEST=tests/test_audit_vector_overwrite.zig; OWNER=index; UPDATED=2026-12-22
    /// `tryIncrementalInsertForPropertyInGraph` for a write that let its graph
    /// lock go: another session may have replaced the value since, and have
    /// indexed its own first. The value is read from the store here, under
    /// `rebuild_mutex`, so whichever write is applied last, the index holds
    /// the last committed one. The caller holds no graph lock.
    pub fn refreshCommittedPropertyInGraph(
        self: *IndexManager,
        allocator: std.mem.Allocator,
        graph: []const u8,
        label: []const u8,
        property: []const u8,
        entity_id: u64,
    ) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        const lock = graph_store.acquireGraphReadLockTagged(graph, .misc);
        defer graph_store.releaseGraphLock(lock);
        const store = graph_store.getGlobalStore(allocator);
        const read = self.lockRebuildAndCopy(store, graph, label, property, entity_id) catch return false;
        defer if (read.record) |r| r.release();
        defer self.rebuild_mutex.unlock(io);
        defer store.freeCopiedProperty(read.copy);
        return self.applyPropertyWriteLocked(graph, label, property, entity_id, read.copy.get());
    }

    fn applyPropertyWriteLocked(
        self: *IndexManager,
        graph: ?[]const u8,
        label: []const u8,
        property: []const u8,
        entity_id: u64,
        prop: ?graph_store.PropertyValue,
    ) bool {
        var handled_any = false;
        var iter = self.advanced_property_indexes.iterator();
        while (iter.next()) |entry| {
            const meta = entry.value_ptr.*;
            if (!std.mem.eql(u8, meta.label, label) or !std.mem.eql(u8, meta.property, property)) continue;
            if (graph == null and meta.graph.len > 0) return false;
            if (!metaServesGraph(meta, graph)) continue;
            if (meta.index_type != .vector_f32) return false;
            // geode#875 RC-2b: while this index is rebuilding into a SHADOW
            // wrapper, whose snapshot may predate the write, the write is also
            // queued for it; the index in use takes it now.
            const rebuilding = self.queueIfRebuilding(meta.name, entity_id);
            const applied = self.applyVectorWriteLocked(meta.name, entity_id, prop);
            if (!applied and !rebuilding) return false;
            handled_any = true;
        }
        return handled_any;
    }

    // CANARY: REQ=REQ-SONNY-6595-FAST-PATH-VECTOR-MAINTENANCE; FEATURE="VectorIndex"; ASPECT=IndexNamesCopied; STATUS=TESTED; TEST=tests/test_sonny6595_vector_write_paths.zig; OWNER=index; UPDATED=2026-11-15
    /// SONNY-6595: the names of the advanced indexes registered for
    /// (label, property), copied into `allocator` under the registry lock (a
    /// concurrent DROP INDEX frees the manager's own strings). Caller frees
    /// each name and the slice. Empty when none is registered.
    pub fn advancedIndexNamesForPropertyAlloc(
        self: *IndexManager,
        allocator: std.mem.Allocator,
        label: []const u8,
        property: []const u8,
    ) ![][]u8 {
        return self.advancedIndexNamesForPropertyInGraphAlloc(allocator, null, label, property);
    }

    /// SONNY-6703: the runtime keys of the advanced indexes of (label,
    /// property) that serve `graph` (any graph when null).
    pub fn advancedIndexNamesForPropertyInGraphAlloc(
        self: *IndexManager,
        allocator: std.mem.Allocator,
        graph: ?[]const u8,
        label: []const u8,
        property: []const u8,
    ) ![][]u8 {
        return self.copyIndexNames(allocator, graph, label, property);
    }

    /// The runtime keys of the advanced indexes on `label`, any property, that
    /// serve `graph` (any graph when null).
    pub fn advancedIndexNamesForLabelInGraphAlloc(self: *IndexManager, allocator: std.mem.Allocator, graph: ?[]const u8, label: []const u8) ![][]u8 {
        return self.copyIndexNames(allocator, graph, label, null);
    }

    fn copyIndexNames(self: *IndexManager, allocator: std.mem.Allocator, graph: ?[]const u8, label: []const u8, property: ?[]const u8) ![][]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.property_registry_lock.lockSharedUncancelable(io);
        defer self.property_registry_lock.unlockShared(io);
        var names: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer {
            for (names.items) |n| allocator.free(n);
            names.deinit(allocator);
        }
        var iter = self.advanced_property_indexes.iterator();
        while (iter.next()) |entry| {
            const meta = entry.value_ptr.*;
            if (!std.mem.eql(u8, meta.label, label)) continue;
            if (property) |p| if (!std.mem.eql(u8, meta.property, p)) continue;
            if (!metaServesGraph(meta, graph)) continue;
            try names.ensureUnusedCapacity(allocator, 1);
            names.appendAssumeCapacity(try allocator.dupe(u8, meta.name));
        }
        return names.toOwnedSlice(allocator);
    }

    // =======================================================================
    // geode#875 RC-2b: the non-blocking (shadow) rebuild window.
    //
    // `rebuildAdvancedIndexCounted` below drops the live index, recreates it
    // EMPTY and repopulates it with a hydrating scan + one HNSW insert per row.
    // Its transport call sites used to hold the per-graph rwlock SHARED across
    // the whole thing, and `StorageAdapter.acquireGraphWriteLock` spins until
    // readers drain — so every unrelated writer in the database stalled for the
    // full build (measured ~90 s at 4 000 x 256 dims).
    //
    // `rebuildAdvancedVectorIndexNonBlocking` replaces that for vector indexes:
    // it takes the SHARED lock only long enough to COPY the (id, vector) pairs
    // out of the store, builds a shadow wrapper with NO graph lock held, and
    // swaps it in under `rebuild_mutex`. This window API is what keeps a write
    // landing mid-build from being lost against the pre-write snapshot; it
    // mirrors `fts_storage_adapter.zig`'s rebuild window one-for-one.
    // =======================================================================

    /// Arm the rebuild window for `index_name`. Returns
    /// `error.RebuildInProgress` when a rebuild of the SAME index is already in
    /// flight, so two builds cannot race for the same swap slot.
    // CANARY: REQ=REQ-GEODE-875-NONBLOCKING-BACKFILL; FEATURE="VectorIndex"; ASPECT=RebuildWindowApi; STATUS=TESTED; TEST=tests/test_geode875_nonblocking_backfill.zig; OWNER=index; UPDATED=2026-09-01
    pub fn beginRebuild(self: *IndexManager, index_name: []const u8) !void {
        self.rebuild_window_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rebuild_window_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
        if (self.rebuild_windows.contains(index_name)) return error.RebuildInProgress;
        const name_copy = try self.allocator.dupe(u8, index_name);
        errdefer self.allocator.free(name_copy);
        const window = try self.allocator.create(RebuildWindow);
        errdefer self.allocator.destroy(window);
        window.* = .{};
        try self.rebuild_windows.put(self.allocator, name_copy, window);
        self.beginPassLocked(window);
    }

    /// The next snapshot of `window`'s rebuild is about to be read: it holds
    /// every write made before this. Caller holds `rebuild_window_mutex`.
    fn beginPassLocked(self: *IndexManager, window: *RebuildWindow) void {
        self.rebuild_passes += 1;
        window.pass = self.rebuild_passes;
        window.again = false;
        window.written.clearRetainingCapacity();
    }

    // CANARY: REQ=REQ-AUDIT-PS8-VECTOR-OVERWRITE; FEATURE="VectorIndex"; ASPECT=OverwriteInPlace; STATUS=TESTED; TEST=tests/test_audit_vector_overwrite.zig; OWNER=index; UPDATED=2026-12-22
    /// Bring vector index `index_name` up to `entity_id`'s value of the indexed
    /// property (null: it has none, or the entity left the index's label). An
    /// overwrite retires the old vector; a value that is not a vector, like
    /// none at all, takes the entity out. False when the index cannot take it.
    /// Caller holds `rebuild_mutex`.
    fn applyVectorWriteLocked(self: *IndexManager, index_name: []const u8, entity_id: u64, prop: ?graph_store.PropertyValue) bool {
        const wrapper = self.advanced_vector_indexes.get(index_name) orelse return false;
        const vec = if (prop) |p| indexableVector(self.allocator, p) catch return false else null;
        if (vec) |v| {
            defer if (v.owned) |data| self.allocator.free(data);
            self.insertIntoAdvancedVectorIndexLocked(index_name, v.value, entity_id) catch return false;
        } else if (wrapper.remove(entity_id)) {
            self.statistics.total_entries -|= 1;
        }
        return true;
    }

    /// Take `entity_id` out of the vector indexes over (label, property) that
    /// serve `graph`. False when there is none, or one of them needs the full
    /// rebuild (it is no vector index).
    pub fn tryIncrementalRemoveForPropertyInGraph(self: *IndexManager, graph: []const u8, label: []const u8, property: []const u8, entity_id: u64) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        return self.applyPropertyWriteLocked(graph, label, property, entity_id, null);
    }

    /// Whether a vector index over (label, property) that serves `graph` has
    /// so many retired ids that it is due a rebuild. True once per rebuild.
    /// Once `more` further vectors are overwritten, that is. A null `property`
    /// asks for every index on `label`.
    pub fn takeVectorCompactionDue(self: *IndexManager, graph: []const u8, label: []const u8, property: ?[]const u8, more: usize) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        var due = false;
        var iter = self.advanced_property_indexes.iterator();
        while (iter.next()) |entry| {
            const meta = entry.value_ptr.*;
            if (meta.index_type != .vector_f32) continue;
            if (!std.mem.eql(u8, meta.label, label)) continue;
            if (property) |p| if (!std.mem.eql(u8, meta.property, p)) continue;
            if (!metaServesGraph(meta, graph) or self.isRebuilding(meta.name)) continue;
            const wrapper = self.advanced_vector_indexes.get(meta.name) orelse continue;
            if (wrapper.takeCompactionDue(more)) due = true;
        }
        return due;
    }

    // CANARY: REQ=REQ-AUDIT-DELETE-RETIRES; FEATURE="VectorIndex"; ASPECT=DeletedEntityRetired; STATUS=TESTED; TEST=tests/test_audit_vector_overwrite.zig; OWNER=index; UPDATED=2026-12-22
    /// Take the deleted entity `entity_id` of `graph` out of every vector index
    /// on `label`.
    pub fn removeDeletedEntity(self: *IndexManager, graph: []const u8, label: []const u8, entity_id: u64) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        var iter = self.advanced_property_indexes.iterator();
        while (iter.next()) |entry| {
            const meta = entry.value_ptr.*;
            if (meta.index_type != .vector_f32 or !std.mem.eql(u8, meta.label, label) or !metaServesGraph(meta, graph)) continue;
            _ = self.queueIfRebuilding(meta.name, entity_id);
            _ = self.applyVectorWriteLocked(meta.name, entity_id, null);
        }
    }

    /// Queue `entity_id` into `index_name`'s rebuild window when that window is
    /// armed, and report whether it was captured (deduped — noting the same id
    /// twice drains once). A `true` return means the caller MUST NOT perform
    /// the live index write: the id is safely captured and `endRebuild`'s drain
    /// re-applies it to the freshly swapped-in wrapper. `false` is the ordinary
    /// path (no rebuild in flight, caller proceeds as usual) and is also what an
    /// OOM queue-insert returns, so a failed capture falls through to the live
    /// write instead of silently dropping the row.
    // CANARY: REQ=REQ-GEODE-875-NONBLOCKING-BACKFILL; FEATURE="VectorIndex"; ASPECT=ConcurrentWriteQueued; STATUS=TESTED; TEST=tests/test_geode875_nonblocking_backfill.zig; OWNER=index; UPDATED=2026-09-01
    pub fn noteWriteDuringRebuild(self: *IndexManager, index_name: []const u8, entity_id: u64) bool {
        return self.queueIfRebuilding(index_name, entity_id);
    }

    fn queueIfRebuilding(self: *IndexManager, index_name: []const u8, entity_id: u64) bool {
        self.rebuild_window_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rebuild_window_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
        const window = self.rebuild_windows.get(index_name) orelse return false;
        // Without memory for the id, the store is read again before the swap.
        window.written.put(self.allocator, entity_id, {}) catch {
            window.again = true;
        };
        return true;
    }

    // CANARY: REQ=REQ-SONNY-6421-VECTOR-REBUILD-AGAIN; FEATURE="VectorIndex"; ASPECT=RebuildAgainAfterSwap; STATUS=TESTED; TEST=tests/test_sonny6421_index_maintenance.zig; OWNER=index; UPDATED=2026-11-12
    /// SONNY-6421: have `index_name`'s armed non-blocking rebuild read the
    /// store again before it swaps: its snapshot is superseded by an in-place
    /// rebuild (an undo repair, a REMOVE of a label), and the swap would put the snapshot's rows back. False when no window
    /// is armed (nothing to supersede: an in-place rebuild then stands as
    /// built).
    pub fn requestRebuildAgain(self: *IndexManager, index_name: []const u8) bool {
        self.rebuild_window_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rebuild_window_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
        const window = self.rebuild_windows.get(index_name) orelse return false;
        window.again = true;
        return true;
    }

    /// True when `index_name` currently has an armed rebuild window.
    pub fn isRebuilding(self: *IndexManager, index_name: []const u8) bool {
        self.rebuild_window_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rebuild_window_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
        return self.rebuild_windows.contains(index_name);
    }

    /// Atomically disarm `index_name`'s rebuild window and return the entity
    /// ids queued while it was armed, as an `allocator`-owned slice (caller
    /// frees). A name that was never armed returns an empty slice.
    // CANARY: REQ=REQ-GEODE-875-NONBLOCKING-BACKFILL; FEATURE="VectorIndex"; ASPECT=RebuildWindowApi; STATUS=TESTED; TEST=tests/test_geode875_nonblocking_backfill.zig; OWNER=index; UPDATED=2026-09-01
    pub fn endRebuild(self: *IndexManager, index_name: []const u8, allocator: std.mem.Allocator) ![]u64 {
        var written = self.disarmRebuild(index_name, .failed) orelse return &[_]u64{};
        defer written.deinit(self.allocator);
        const out = try allocator.alloc(u64, written.count());
        var it = written.keyIterator();
        var i: usize = 0;
        while (it.next()) |k| : (i += 1) out[i] = k.*;
        return out;
    }

    /// Disarm `index_name`'s window and hand its written ids to the caller
    /// (null: none was armed). The last thread waiting for the rebuild frees
    /// the window.
    fn disarmRebuild(self: *IndexManager, index_name: []const u8, outcome: RebuildWindow.State) ?std.AutoHashMapUnmanaged(u64, void) {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_window_mutex.lockUncancelable(io);
        defer self.rebuild_window_mutex.unlock(io);
        const kv = self.rebuild_windows.fetchRemove(index_name) orelse return null;
        self.allocator.free(kv.key);
        const window = kv.value;
        const written = window.written;
        window.written = .{};
        window.state = outcome;
        if (window.waiters == 0) self.allocator.destroy(window);
        return written;
    }

    fn discardRebuild(self: *IndexManager, index_name: []const u8, outcome: RebuildWindow.State) void {
        var written = self.disarmRebuild(index_name, outcome) orelse return;
        written.deinit(self.allocator);
    }

    /// Whether the rebuild must read the store again (`requestRebuildAgain`);
    /// its next pass then begins.
    fn takeRebuildAgain(self: *IndexManager, index_name: []const u8) bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_window_mutex.lockUncancelable(io);
        defer self.rebuild_window_mutex.unlock(io);
        const window = self.rebuild_windows.get(index_name) orelse return false;
        if (!window.again) return false;
        self.beginPassLocked(window);
        return true;
    }

    /// How many threads wait for `index_name`'s running rebuild to end.
    pub fn rebuildWaiters(self: *IndexManager, index_name: []const u8) usize {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_window_mutex.lockUncancelable(io);
        defer self.rebuild_window_mutex.unlock(io);
        const window = self.rebuild_windows.get(index_name) orelse return 0;
        return window.waiters;
    }

    /// GAP-0511: Rebuild an advanced index. A caller that holds the write lock
    /// of the index's graph gets it rebuilt in place, under `rebuild_mutex`;
    /// for any other a vector index is built from a snapshot, as by
    /// `rebuildAdvancedVectorIndexNonBlocking`, or by the rebuild of it that
    /// runs already.
    pub fn rebuildAdvancedIndex(
        self: *IndexManager,
        store: *graph_store.GraphStore,
        index_name: []const u8,
    ) !void {
        _ = try self.rebuildAdvancedIndexCounted(store, index_name);
    }

    /// Same as `rebuildAdvancedIndex`, but returns the number of entities the
    /// backfill inserted (geode#875 RC-5). CREATE INDEX and the quic/grpc rebuild
    /// call sites use this to log/surface a real nodes_indexed count instead of
    /// swallowing a silently-zero-indexed backfill.
    pub fn rebuildAdvancedIndexCounted(
        self: *IndexManager,
        store: *graph_store.GraphStore,
        index_name: []const u8,
    ) !usize {
        const io = std.Io.Threaded.global_single_threaded.io();
        const graph = blk: {
            self.rebuild_mutex.lockUncancelable(io);
            defer self.rebuild_mutex.unlock(io);
            const meta = self.advanced_property_indexes.get(index_name) orelse return 0;
            if (meta.index_type != .vector_f32) break :blk null;
            if (meta.graph.len > 0 and writersExcluded(meta.graph)) {
                // SONNY-6421: this rebuild reads the store as it is now; a
                // non-blocking rebuild of the index building from an older
                // snapshot would swap that snapshot back in, so it runs again
                // after its swap.
                _ = self.requestRebuildAgain(index_name);
                return self.rebuildVectorIndexLocked(store, meta);
            }
            break :blk try self.allocator.dupe(u8, if (meta.graph.len > 0) meta.graph else graph_store.DEFAULT_GRAPH_NAME);
        } orelse return self.rebuildFromValues(store, index_name);
        defer self.allocator.free(graph);
        while (true) {
            return self.rebuildAdvancedVectorIndexNonBlocking(self.allocator, graph, index_name) catch |err| {
                if (err != error.RebuildInProgress) return err;
                if (self.requestRebuildAgain(index_name)) return 0;
                continue;
            };
        }
    }

    /// Whether the calling thread keeps every writer of `graph` out, so that
    /// its rows can be read under `rebuild_mutex`, where no shard lock can be
    /// taken.
    fn writersExcluded(graph: []const u8) bool {
        const adapter = graph_store.getGlobalAdapter() orelse return true;
        return adapter.threadHoldsGraphWriteLock(graph);
    }

    // CANARY: REQ=REQ-AUDIT-I2-VALUES-BEFORE-MUTEX; FEATURE="AdvancedIndex"; ASPECT=ShardLockedBackfill; STATUS=TESTED; TEST=tests/test_audit_index_rebuild_queue.zig; OWNER=index; UPDATED=2026-12-23
    /// Rebuild an advanced index that is not a vector's. Its values are copied
    /// first, each under its shard's lock, and `rebuild_mutex` is taken then:
    /// a rebuild whose copy is older than the one the index has leaves it.
    fn rebuildFromValues(self: *IndexManager, store: *graph_store.GraphStore, index_name: []const u8) !usize {
        const io = std.Io.Threaded.global_single_threaded.io();
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const read, const own = blk: {
            self.rebuild_mutex.lockUncancelable(io);
            defer self.rebuild_mutex.unlock(io);
            const meta = self.advanced_property_indexes.get(index_name) orelse return 0;
            self.value_reads += 1;
            break :blk .{ self.value_reads, AdvancedPropertyIndex{
                .name = index_name,
                .index_type = meta.index_type,
                .generation = meta.generation,
                .graph = try arena.allocator().dupe(u8, meta.graph),
                .label = try arena.allocator().dupe(u8, meta.label),
                .property = try arena.allocator().dupe(u8, meta.property),
            } };
        };
        var values: std.ArrayListUnmanaged(EntityValue) = .empty;
        defer {
            for (values.items) |v| store.freeCopiedProperty(v.copy);
            values.deinit(self.allocator);
        }
        // SONNY-6594 (2): a body that cannot be read fails the rebuild, and
        // leaves no index behind.
        const failure: ?anyerror = if (self.copyIndexedValues(store, own, &values)) |_| null else |err| err;

        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        const row = self.advanced_property_indexes.getPtr(index_name) orelse return 0;
        if (row.generation != own.generation or row.values_read > read) return values.items.len;
        const meta = row.*;
        const index_type = meta.index_type;

        // The registry row stays through the rebuild: a write in another graph
        // that probed for the index between its removal and its return would
        // skip its maintenance. A failure takes it out with the index.
        errdefer {
            _ = self.dropAdvancedStructureLocked(index_name, index_type);
            self.removeAdvancedPropertyIndex(index_name);
        }
        if (failure) |err| return err;

        // `rebuild_mutex` is HELD for this whole sequence, so every drop below
        // goes through a *Locked* variant — taking it again would
        // self-deadlock (`std.Io.Mutex` is not reentrant). Holding it across
        // drop -> recreate -> repopulate is also what makes the rebuild atomic
        // to a concurrent reader: it either pins the old wrapper (and the drop
        // waits for it) or is refused until the new one is registered.
        switch (index_type) {
            .spatial_geographic => {
                _ = self.dropAdvancedStructureLocked(index_name, .spatial_geographic);
                try self.createAdvancedSpatialIndexLocked(index_name);
            },
            .network_cidr => {
                _ = self.dropAdvancedStructureLocked(index_name, .network_cidr);
                try self.createAdvancedNetworkIndexLocked(index_name);
            },
            .signature_crypto => {
                _ = self.dropAdvancedStructureLocked(index_name, .signature_crypto);
                try self.createAdvancedSignatureIndexLocked(index_name);
            },
            .interval_tree => {
                _ = self.dropAdvancedStructureLocked(index_name, .interval_tree);
                try self.createAdvancedIntervalIndexLocked(index_name);
            },
            .jsonb_inverted => {
                _ = self.dropAdvancedStructureLocked(index_name, .jsonb_inverted);
                try self.createAdvancedJsonbIndexLocked(index_name);
            },
            .domain_trie => {
                _ = self.dropAdvancedStructureLocked(index_name, .domain_trie);
                try self.createAdvancedDomainIndexLocked(index_name);
            },
            else => return 0,
        }

        // SONNY-6594 (2): a backfill that fails (a body it cannot read) leaves
        // no index behind: registered, it answered without the rows it never
        // got. The catalog row stays; a vector index is rebuilt from it by the
        // next query that needs it, any other is scanned around.
        var indexed: usize = 0;
        for (values.items) |v| {
            if (try self.insertAdvancedPropertyValue(meta, v.id, v.copy.value)) indexed += 1;
        }
        row.values_read = read;
        self.statistics.rebuild_count += 1;
        return indexed;
    }

    const EntityValue = struct { id: u64, copy: graph_store.GraphStore.PropertyCopy };

    fn copyIndexedValues(self: *IndexManager, store: *graph_store.GraphStore, meta: AdvancedPropertyIndex, values: *std.ArrayListUnmanaged(EntityValue)) !void {
        const lock = graph_store.acquireGraphReadLockUnlessHeld(if (meta.graph.len > 0) meta.graph else graph_store.DEFAULT_GRAPH_NAME, .misc);
        defer if (lock) |l| graph_store.releaseGraphLock(l);
        const node_ids = try store.getAllNodes(self.allocator);
        defer self.allocator.free(node_ids);
        for (node_ids) |id| try self.keepValue(store, id, try store.copyNodeProperty(id, meta.graph, meta.label, meta.property), values);
        const edge_ids = try store.allEdgeIds(self.allocator);
        defer self.allocator.free(edge_ids);
        for (edge_ids) |id| try self.keepValue(store, id, try store.copyEdgeProperty(id, meta.graph, meta.label, meta.property), values);
    }

    fn keepValue(self: *IndexManager, store: *graph_store.GraphStore, id: u64, copy: graph_store.GraphStore.PropertyCopy, values: *std.ArrayListUnmanaged(EntityValue)) !void {
        if (copy != .value) return;
        errdefer store.freeCopiedProperty(copy);
        try values.append(self.allocator, .{ .id = id, .copy = copy });
    }

    // CANARY: REQ=REQ-AUDIT-I3-REBUILD-RETIRE-LAST; FEATURE="VectorIndex"; ASPECT=InPlaceRebuildSwap; STATUS=TESTED; TEST=tests/test_audit_index_rebuild_queue.zig; OWNER=index; UPDATED=2026-12-22
    /// The in-place rebuild of vector index `meta`: the new wrapper takes the
    /// old one's place and is filled, and only then is the old one retired.
    /// Retiring waits for the readers and lets `rebuild_mutex` go meanwhile, so
    /// a DROP INDEX can run and free `meta`'s strings: nothing here reads them,
    /// or changes the registry, after it. The caller holds the write lock of
    /// the index's graph.
    fn rebuildVectorIndexLocked(self: *IndexManager, store: *graph_store.GraphStore, meta: AdvancedPropertyIndex) !usize {
        const old = self.advanced_vector_indexes.get(meta.name);
        self.startVectorRebuildLocked(meta, old) catch |err| {
            _ = self.dropAdvancedIndexLocked(meta.name, .vector_f32);
            return err;
        };
        const indexed = self.populateVectorIndexLocked(store, meta) catch |err| {
            _ = self.dropAdvancedIndexLocked(meta.name, .vector_f32);
            if (old) |w| self.retireVectorWrapperLocked(w);
            return err;
        };
        self.advanced_vector_indexes.get(meta.name).?.built = true;
        self.statistics.rebuild_count += 1;
        if (old) |w| self.retireVectorWrapperLocked(w);
        return indexed;
    }

    /// Put an empty wrapper like `old` in its slot. On error `old` is there.
    fn startVectorRebuildLocked(self: *IndexManager, meta: AdvancedPropertyIndex, old: ?*advanced_types.VectorIndexWrapper) !void {
        const w = old orelse return self.createAdvancedVectorIndexLocked(meta.name, 0, meta.metric);
        const fresh = try self.allocator.create(advanced_types.VectorIndexWrapper);
        errdefer self.allocator.destroy(fresh);
        fresh.* = try advanced_types.VectorIndexWrapper.init(self.allocator, w.dimension, meta.metric);
        self.advanced_vector_indexes.getPtr(meta.name).?.* = fresh;
    }

    /// geode#875 RC-2b: rebuild `index_name` WITHOUT pinning the per-graph
    /// SHARED lock across the HNSW build.
    ///
    /// `rebuildAdvancedIndexCounted` above drops the live index, recreates it
    /// EMPTY, and repopulates it with a hydrating scan plus one HNSW insert per
    /// row. Its transport call sites used to hold the graph rwlock SHARED for
    /// that whole span, and `StorageAdapter.acquireGraphWriteLock` spins until
    /// readers drain — so EVERY unrelated writer stalled for the full build
    /// (~90 s at 4 000 x 256 dims), and readers saw an EMPTY index throughout.
    ///
    /// This variant instead:
    ///   1. arms the rebuild window (a concurrent rebuild of the same index is
    ///      refused rather than racing for the same swap slot),
    ///   2. takes the SHARED lock only long enough to COPY out every
    ///      (entity id, vector) pair — a hydrating scan plus an N x dim memcpy,
    ///      trivial next to the graph build — and RELEASES it,
    ///   3. builds a SHADOW `VectorIndexWrapper` from the copies with NO graph
    ///      lock held (`batchInsert` takes the HNSW write lock once),
    ///   4. swaps the shadow in under `rebuild_mutex` — readers keep seeing the
    ///      OLD, fully populated index right up to the swap — and
    ///   5. disarms the window and re-applies the ids written while it was
    ///      armed (most of them to the shadow, before the swap).
    ///
    /// Only vector indexes take this path; the other advanced index types are
    /// cheap to build and keep the in-place rebuild under the caller's lock.
    /// Returns the number of entities the shadow build indexed.
    // CANARY: REQ=REQ-GEODE-875-NONBLOCKING-BACKFILL; FEATURE="VectorIndex"; ASPECT=IndexQueryableDuringRebuild; STATUS=TESTED; TEST=tests/test_geode875_nonblocking_backfill.zig; OWNER=index; UPDATED=2026-09-01
    pub fn rebuildAdvancedVectorIndexNonBlocking(
        self: *IndexManager,
        allocator: std.mem.Allocator,
        graph_name: []const u8,
        index_name: []const u8,
    ) !usize {
        var renewed = false;
        while (true) : (renewed = true) {
            return (self.rebuildVectorIndexOnce(allocator, graph_name, index_name) catch |err| {
                if (renewed and err == error.RebuildInProgress) return 0;
                return err;
            }) orelse continue;
        }
    }

    /// Null when the index was dropped meanwhile, and a rebuild was asked for
    /// of the one created since under its name.
    fn rebuildVectorIndexOnce(
        self: *IndexManager,
        allocator: std.mem.Allocator,
        graph_name: []const u8,
        index_name: []const u8,
    ) !?usize {
        const io = std.Io.Threaded.global_single_threaded.io();

        // Snapshot the metadata we need under `rebuild_mutex` — a concurrent
        // DROP INDEX frees the manager-owned label/property strings, so the
        // lock-free phases below run against copies.
        var label_copy: ?[]u8 = null;
        var property_copy: ?[]u8 = null;
        var index_graph_copy: ?[]u8 = null; // SONNY-6703: "" serves every graph
        var dimension: u16 = 0;
        var metric: advanced_types.VectorIndexWrapper.DistanceMetric = .l2;
        var generation: u64 = 0;
        var is_vector = false;
        var exists = false;
        defer {
            if (label_copy) |l| self.allocator.free(l);
            if (property_copy) |p| self.allocator.free(p);
            if (index_graph_copy) |g| self.allocator.free(g);
        }
        {
            self.rebuild_mutex.lockUncancelable(io);
            defer self.rebuild_mutex.unlock(io);
            if (self.advanced_property_indexes.get(index_name)) |meta| {
                exists = true;
                index_graph_copy = try self.allocator.dupe(u8, meta.graph);
                if (meta.index_type == .vector_f32) {
                    is_vector = true;
                    label_copy = try self.allocator.dupe(u8, meta.label);
                    property_copy = try self.allocator.dupe(u8, meta.property);
                    metric = meta.metric;
                    generation = meta.generation;
                    if (self.advanced_vector_indexes.get(index_name)) |w| dimension = w.dimension;
                }
            }
        }
        if (!exists) return 0;
        const index_graph = index_graph_copy.?;
        // The rows of an index of one graph are read under THAT graph's lock,
        // whichever graph the caller wrote; `graph_name` serves an engine-wide
        // index.
        const lock_graph = if (index_graph.len > 0) index_graph else graph_name;

        if (!is_vector) return try self.rebuildFromValues(graph_store.getPrimaryGlobalStore(allocator), index_name);

        const label = label_copy.?;
        const property = property_copy.?;

        try self.beginRebuild(index_name);
        // Once it is disarmed, the next window under this name is another's.
        var armed = true;
        // SONNY-6594 (2): a rebuild that fails (a body it cannot read) leaves
        // no index behind. The live one is what the rebuild replaces: empty
        // after CREATE INDEX, stale after an undo or a REMOVE. The next query
        // that needs it rebuilds it from the catalog row.
        errdefer {
            self.rebuild_mutex.lockUncancelable(io);
            defer self.rebuild_mutex.unlock(io);
            const own = self.isGenerationLocked(index_name, generation);
            // The waiters learn of the failure before the row goes. An index
            // created meanwhile did not fail, and stays.
            if (armed) self.discardRebuild(index_name, if (own) .failed else .unfinished);
            if (own) _ = self.dropAdvancedIndexLocked(index_name, .vector_f32);
        }

        var spec: VectorRebuild = .{
            .allocator = allocator,
            .name = index_name,
            .index_graph = index_graph,
            .lock_graph = lock_graph,
            .label = label,
            .property = property,
            .dimension = dimension,
            .metric = metric,
            .generation = generation,
            .armed = &armed,
        };
        // CANARY: REQ=REQ-AUDIT-M2-REBUILD-PASSES; FEATURE="VectorIndex"; ASPECT=SecondPassUnlocked; STATUS=TESTED; TEST=tests/test_audit_index_rebuild_queue.zig; OWNER=index; UPDATED=2026-12-22
        // SONNY-6421: a pass whose snapshot was superseded is not swapped in;
        // the store is read again.
        for (0..max_rebuild_passes) |_| {
            const result = try self.vectorRebuildPass(spec);
            if (result != .superseded) return self.endPass(result, index_name, &armed);
        }
        // CANARY: REQ=REQ-AUDIT-I2-LAST-PASS; FEATURE="VectorIndex"; ASPECT=SharedLockedLastPass; STATUS=TESTED; TEST=tests/test_audit_index_rebuild_queue.zig; OWNER=index; UPDATED=2026-12-23
        // Superseded every time: one more pass, with the SHARED lock held
        // throughout. It keeps the statements that ask for another pass out;
        // the writes of a fast path, which takes the lock shared too, are in
        // the window. An engine-wide index has other graphs' writers besides.
        const lock = graph_store.acquireGraphReadLockUnlessHeld(lock_graph, .misc);
        defer if (lock) |l| graph_store.releaseGraphLock(l);
        spec.last = index_graph.len > 0;
        const result = try self.vectorRebuildPass(spec);
        if (result == .superseded) return error.RebuildSuperseded;
        return self.endPass(result, index_name, &armed);
    }

    /// What `rebuildVectorIndexOnce` returns after its last pass.
    fn endPass(self: *IndexManager, result: PassResult, index_name: []const u8, armed: *bool) ?usize {
        switch (result) {
            .superseded => unreachable,
            .built => |n| return n,
            .dropped => {
                // `again`: by a statement that wrote the new index, and did
                // not wait.
                const again = self.takeRebuildAgain(index_name);
                self.discardRebuild(index_name, .unfinished);
                armed.* = false;
                return if (again) null else 0;
            },
        }
    }

    const max_rebuild_passes = 8;
    const max_drain_rounds = 4;

    /// What the passes of one non-blocking rebuild share (copies, not the
    /// registry's strings).
    const VectorRebuild = struct {
        allocator: std.mem.Allocator,
        name: []const u8,
        index_graph: []const u8,
        lock_graph: []const u8,
        label: []const u8,
        property: []const u8,
        dimension: u16,
        metric: advanced_types.VectorIndexWrapper.DistanceMetric,
        generation: u64,
        /// Its window is still in `rebuild_windows`.
        armed: *bool,
        /// Swap even when superseded.
        last: bool = false,
    };

    const PassResult = union(enum) { built: usize, superseded, dropped };

    /// Snapshot, build, swap: one pass of `rebuildAdvancedVectorIndexNonBlocking`.
    fn vectorRebuildPass(self: *IndexManager, spec: VectorRebuild) !PassResult {
        const io = std.Io.Threaded.global_single_threaded.io();
        const allocator = spec.allocator;
        var dimension = spec.dimension;

        // --- 1. Snapshot under the SHARED lock: ids plus a COPY of every
        //        indexed vector, into one flat owned buffer.
        var ids: std.ArrayListUnmanaged(u64) = .empty;
        defer ids.deinit(allocator);
        var flat: std.ArrayListUnmanaged(f32) = .empty;
        defer flat.deinit(allocator);
        {
            const lock = graph_store.acquireGraphReadLockUnlessHeld(spec.lock_graph, .misc);
            defer if (lock) |l| graph_store.releaseGraphLock(l);
            // Not a read's own copy: it holds that read's graphs only, and the
            // index serves every statement.
            const store = graph_store.getPrimaryGlobalStore(allocator);

            // geode#875 RC-2 (bounded-cache-safe): enumerate the COMPLETE
            // persisted id set and hydrate each body — the resident map alone
            // misses evicted / cold entities (it is EMPTY after a restart).
            const node_ids = try store.getAllNodes(allocator);
            defer allocator.free(node_ids);
            for (node_ids) |nid| {
                // SONNY-6594 (2): a body that cannot be read fails the build
                // (it was skipped, and the index served without the row).
                const copy = try store.copyNodeProperty(nid, spec.index_graph, spec.label, spec.property);
                defer store.freeCopiedProperty(copy);
                try self.snapshotVectorRow(allocator, copy.get() orelse continue, nid, &dimension, &ids, &flat);
            }

            const edge_ids = try store.allEdgeIds(allocator);
            defer allocator.free(edge_ids);
            for (edge_ids) |eid| {
                const copy = try store.copyEdgeProperty(eid, spec.index_graph, spec.label, spec.property);
                defer store.freeCopiedProperty(copy);
                try self.snapshotVectorRow(allocator, copy.get() orelse continue, eid, &dimension, &ids, &flat);
            }
        }
        // --- The graph lock is RELEASED (unless the caller holds it: the
        //     first knn after a restart, the last pass). Everything below is
        //     lock-free, so an EXCLUSIVE writer can acquire immediately
        //     instead of spinning for the whole build.

        // --- 2/3. Build the shadow wrapper. The live wrapper is untouched, so
        //     readers keep seeing the fully populated old index.
        const shadow = try self.allocator.create(advanced_types.VectorIndexWrapper);
        errdefer self.allocator.destroy(shadow);
        shadow.* = try advanced_types.VectorIndexWrapper.init(self.allocator, dimension, spec.metric);
        var shadow_owned = true;
        errdefer if (shadow_owned) shadow.deinit();

        if (ids.items.len > 0 and dimension > 0) {
            const rows = try allocator.alloc([]const f32, ids.items.len);
            defer allocator.free(rows);
            for (rows, 0..) |*row, i| row.* = flat.items[i * dimension ..][0..dimension];
            try shadow.batchInsert(ids.items, rows);
        }

        if (comptime @import("builtin").is_test) {
            if (test_vector_rebuild_before_swap) |hook| hook(spec.name);
        }

        // Bring the shadow up to the writes made while it was built, so the
        // swap hides none of them. Bounded: a busy writer's last ones are
        // re-applied after it.
        for (0..max_drain_rounds) |_| {
            var written = self.takeWritten(spec.name);
            defer written.deinit(self.allocator);
            if (written.count() == 0) break;
            try self.drainWritten(spec, &written, shadow);
        }
        const indexed = shadow.ids.count();

        // --- 4. Swap under `rebuild_mutex`, and disarm the window with it: a
        //     write from here on is the new wrapper's own.
        var written = blk: {
            self.rebuild_mutex.lockUncancelable(io);
            defer self.rebuild_mutex.unlock(io);
            // DROP INDEX won the race when there is no slot: a dropped index
            // is not resurrected, nor swapped into one created since.
            const slot = if (self.isGenerationLocked(spec.name, spec.generation)) self.advanced_vector_indexes.getPtr(spec.name) else null;
            // An in-place rebuild asks under `rebuild_mutex`, so what it built
            // is never swapped away.
            const superseded = slot != null and self.takeRebuildAgain(spec.name) and !spec.last;
            if (slot == null or superseded) {
                shadow.deinit();
                shadow_owned = false;
                self.allocator.destroy(shadow);
                return if (superseded) .superseded else .dropped;
            }
            const old = slot.?.*;
            slot.?.* = shadow;
            shadow_owned = false;
            const ids_written = self.disarmRebuild(spec.name, .built);
            spec.armed.* = false;
            // Not before it has the writes re-applied below.
            shadow.built = if (ids_written) |w| w.count() == 0 else true;
            // CANARY: REQ=REQ-VECTOR-INDEX-READER-QUIESCENCE-003; FEATURE="VectorIndex"; ASPECT=SwapPinnedReader; STATUS=TESTED; TEST=tests/test_vector_index_reader_quiescence.zig; OWNER=index; UPDATED=2026-09-01
            // The slot now points at the shadow, so any pin taken from here
            // on resolves to the NEW wrapper. The OLD one is retired: its
            // holders keep getting correct rows out of it and the teardown
            // waits for them (the wait releases `rebuild_mutex`). A holder
            // takes no graph lock while it has its pin, so the wait ends
            // though the caller may hold one.
            self.statistics.total_entries += indexed;
            self.statistics.rebuild_count += 1;
            self.retireVectorWrapperLocked(old);
            break :blk ids_written orelse return .{ .built = indexed };
        };
        defer written.deinit(self.allocator);

        // --- 5. Re-apply the writes captured since step 3.
        try self.drainWritten(spec, &written, null);
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        if (self.isGenerationLocked(spec.name, spec.generation)) {
            if (self.advanced_vector_indexes.get(spec.name)) |w| w.built = true;
        }

        return .{ .built = indexed };
    }

    // CANARY: REQ=REQ-AUDIT-I1-REBUILD-WAIT; FEATURE="VectorIndex"; ASPECT=WaitForRunningRebuild; STATUS=TESTED; TEST=tests/test_audit_index_rebuild_queue.zig; OWNER=index; UPDATED=2026-12-22
    /// `rebuildAdvancedVectorIndexNonBlocking` for a write that must be in the
    /// index when this returns. While another rebuild of the index runs, whose
    /// snapshot may predate the write, the caller waits, with no lock held,
    /// and then builds, or waits for a rebuild that began after the write. The
    /// caller holds no graph lock.
    ///
    /// The wait ends when the index is dropped (0: there is nothing to build),
    /// and when the client cancels, disconnects or the server shuts down: the
    /// running rebuild then reads the store again for the write.
    pub fn rebuildAdvancedIndexUnlocked(
        self: *IndexManager,
        allocator: std.mem.Allocator,
        graph_name: []const u8,
        index_name: []const u8,
    ) !usize {
        const mark = self.lastRebuildPass();
        while (true) {
            return self.rebuildAdvancedVectorIndexNonBlocking(allocator, graph_name, index_name) catch |err| {
                if (err != error.RebuildInProgress) return err;
                if (try self.awaitRebuild(index_name, mark)) return 0;
                continue;
            };
        }
    }

    /// Whether `index_name` is still the index it was at `generation`. The
    /// caller holds `rebuild_mutex`.
    fn isGenerationLocked(self: *IndexManager, index_name: []const u8, generation: u64) bool {
        const meta = self.advanced_property_indexes.get(index_name) orelse return false;
        return meta.generation == generation;
    }

    fn lastRebuildPass(self: *IndexManager) u64 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_window_mutex.lockUncancelable(io);
        defer self.rebuild_window_mutex.unlock(io);
        return self.rebuild_passes;
    }

    /// Wait for `index_name`'s running rebuild to end. True when nothing is
    /// left to do for a write made at pass `mark`; false when the caller must
    /// rebuild.
    fn awaitRebuild(self: *IndexManager, index_name: []const u8, mark: u64) !bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        const window = blk: {
            self.rebuild_window_mutex.lockUncancelable(io);
            defer self.rebuild_window_mutex.unlock(io);
            const w = self.rebuild_windows.get(index_name) orelse return false;
            w.waiters += 1;
            break :blk w;
        };
        defer {
            self.rebuild_window_mutex.lockUncancelable(io);
            defer self.rebuild_window_mutex.unlock(io);
            window.waiters -= 1;
            if (window.waiters == 0 and window.state != .running) self.allocator.destroy(window);
        }
        while (true) {
            const present = self.hasAdvancedIndexNamed(index_name);
            {
                self.rebuild_window_mutex.lockUncancelable(io);
                defer self.rebuild_window_mutex.unlock(io);
                switch (window.state) {
                    .running => {},
                    .built => return window.pass > mark,
                    .unfinished => return false,
                    .failed => return error.IndexRebuildFailed,
                }
            }
            if (!present) return true;
            if (read_budget.cancelRequested()) {
                if (self.requestRebuildAgain(index_name)) return true;
                return error.RebuildInProgress; // it ended meanwhile: owed
            }
            // error-policy: A — the loop looks again, only sooner.
            io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
    }

    /// The ids written since the last call; the window stays armed.
    fn takeWritten(self: *IndexManager, index_name: []const u8) std.AutoHashMapUnmanaged(u64, void) {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_window_mutex.lockUncancelable(io);
        defer self.rebuild_window_mutex.unlock(io);
        const window = self.rebuild_windows.get(index_name) orelse return .{};
        defer window.written = .{};
        return window.written;
    }

    /// Bring `shadow`, or the index in use when null, up to what the store
    /// holds for the `written` ids. The SHARED lock is retaken per id (each
    /// hold covers one property read plus one HNSW insert) — never re-held
    /// across the whole drain.
    fn drainWritten(self: *IndexManager, spec: VectorRebuild, written: *const std.AutoHashMapUnmanaged(u64, void), shadow: ?*advanced_types.VectorIndexWrapper) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const store = graph_store.getPrimaryGlobalStore(spec.allocator); // as in `vectorRebuildPass`
        var it = written.keyIterator();
        while (it.next()) |id| {
            const lock = graph_store.acquireGraphReadLockUnlessHeld(spec.lock_graph, .misc);
            defer if (lock) |l| graph_store.releaseGraphLock(l);
            if (shadow) |w| {
                const of_node = try store.copyNodeProperty(id.*, spec.index_graph, spec.label, spec.property);
                const copy = if (of_node != .absent) of_node else try store.copyEdgeProperty(id.*, spec.index_graph, spec.label, spec.property);
                defer store.freeCopiedProperty(copy);
                const vec = if (copy.get()) |p| try indexableVector(self.allocator, p) else null;
                if (vec) |v| {
                    defer if (v.owned) |data| self.allocator.free(data);
                    w.insert(id.*, v.value) catch |err| switch (err) {
                        // As in the snapshot: the row is not the index's.
                        error.DimensionMismatch => _ = w.remove(id.*),
                        else => return err,
                    };
                } else _ = w.remove(id.*);
                continue;
            }
            // Read under the mutex: see `refreshCommittedPropertyInGraph`.
            const read = try self.lockRebuildAndCopy(store, spec.index_graph, spec.label, spec.property, id.*);
            defer if (read.record) |r| r.release();
            defer self.rebuild_mutex.unlock(io);
            defer store.freeCopiedProperty(read.copy);
            if (!self.isGenerationLocked(spec.name, spec.generation)) return;
            _ = self.applyVectorWriteLocked(spec.name, id.*, read.copy.get());
        }
    }

    const LockedRead = struct {
        copy: graph_store.GraphStore.PropertyCopy,
        record: ?graph_store.GraphStore.RecordLock,
    };

    /// Take `rebuild_mutex` and copy the value entity `id` gives the index. An
    /// entity that is not a resident node is read under its record's lock, a
    /// graph lock and so taken before the mutex. The caller, which holds the
    /// graph's lock, releases both; on error neither is held.
    fn lockRebuildAndCopy(self: *IndexManager, store: *graph_store.GraphStore, graph: []const u8, label: []const u8, property: []const u8, id: u64) !LockedRead {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        errdefer self.rebuild_mutex.unlock(io);
        if (try store.copyResidentNodeProperty(id, graph, label, property)) |copy| return .{ .copy = copy, .record = null };
        self.rebuild_mutex.unlock(io);
        const record = store.lockRecord(id);
        self.rebuild_mutex.lockUncancelable(io);
        errdefer if (record) |r| r.release();
        const of_node = try store.copyNodePropertyExcluded(id, graph, label, property);
        const copy = if (of_node != .absent) of_node else try store.copyEdgePropertyExcluded(id, graph, label, property);
        return .{ .copy = copy, .record = record };
    }

    /// Copy one entity's indexed vector into the flat snapshot buffer. The
    /// FIRST vector seen establishes the build dimension when the index has
    /// none yet (a deferred-init wrapper); a row of a different dimension is
    /// skipped rather than aborting the whole rebuild.
    fn snapshotVectorRow(
        self: *IndexManager,
        allocator: std.mem.Allocator,
        prop: graph_store.PropertyValue,
        entity_id: u64,
        dimension: *u16,
        ids: *std.ArrayListUnmanaged(u64),
        flat: *std.ArrayListUnmanaged(f32),
    ) !void {
        const vec = vectorFromPropertyValue(self.allocator, prop) orelse return;
        defer if (vec.owned) |data| self.allocator.free(data);
        if (dimension.* == 0) dimension.* = vec.value.dim;
        if (vec.value.dim != dimension.*) {
            // error-policy: B — a dimension-mismatched row cannot enter an HNSW
            // graph of a different width; skip it and keep the rest of the
            // index buildable (the GAP-0918 write guard is what prevents this).
            std.log.scoped(.index_manager).warn(
                "skipping entity {d} in vector index rebuild: dim {d} != index dim {d}",
                .{ entity_id, vec.value.dim, dimension.* },
            );
            return;
        }
        try ids.append(allocator, entity_id);
        try flat.appendSlice(allocator, vec.value.data[0..vec.value.dim]);
    }

    // CANARY: REQ=REQ-VECTOR-INDEX-READER-QUIESCENCE-002; FEATURE="VectorIndex"; ASPECT=DropWaitsForReaders; STATUS=TESTED; TEST=tests/test_vector_index_reader_quiescence.zig; OWNER=index; UPDATED=2026-09-01
    /// Drop an advanced index. For a VECTOR index the teardown blocks until
    /// every in-flight `requireVectorIndex` reference has been released, so a
    /// knn already inside the HNSW graph is never freed under.
    pub fn dropAdvancedIndex(
        self: *IndexManager,
        index_name: []const u8,
        index_type: IndexType,
    ) !bool {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        return self.dropAdvancedIndexLocked(index_name, index_type);
    }

    /// `dropAdvancedIndex` for a caller that ALREADY holds `rebuild_mutex`.
    /// The registry row goes first: retiring a vector wrapper lets the mutex
    /// go while it waits for the readers, and a rebuild that found the row
    /// then would bring the index back. `index_name` may be the row's own.
    fn dropAdvancedIndexLocked(
        self: *IndexManager,
        index_name: []const u8,
        index_type: IndexType,
    ) bool {
        const row = if (self.advanced_property_indexes.get(index_name)) |meta| meta.index_type == index_type else false;
        const kv = if (row) self.takeAdvancedPropertyIndex(index_name) else null;
        defer if (kv) |r| self.freePropertyIndexRow(r.key, r.value);
        return self.dropAdvancedStructureLocked(index_name, index_type) or row;
    }

    /// The index's structure alone; its registry row stays.
    fn dropAdvancedStructureLocked(
        self: *IndexManager,
        index_name: []const u8,
        index_type: IndexType,
    ) bool {
        switch (index_type) {
            .vector_f32 => {
                if (self.advanced_vector_indexes.fetchRemove(index_name)) |kv| {
                    // Unreachable through the registry from here, so no new pin
                    // can be taken; `retireVectorWrapperLocked` waits for the
                    // in-flight ones, releases the entries from the statistics,
                    // and only then frees the wrapper.
                    self.retireVectorWrapperLocked(kv.value);
                    self.allocator.free(kv.key);
                    self.statistics.total_indexes -= 1;
                    return true;
                }
            },
            .spatial_geographic => {
                if (self.advanced_spatial_indexes.fetchRemove(index_name)) |kv| {
                    kv.value.deinit();
                    self.allocator.destroy(kv.value);
                    self.allocator.free(kv.key);
                    self.statistics.total_indexes -= 1;
                    return true;
                }
            },
            .network_cidr => {
                if (self.advanced_network_indexes.fetchRemove(index_name)) |kv| {
                    kv.value.deinit();
                    self.allocator.destroy(kv.value);
                    self.allocator.free(kv.key);
                    self.statistics.total_indexes -= 1;
                    return true;
                }
            },
            .signature_crypto => {
                if (self.advanced_signature_indexes.fetchRemove(index_name)) |kv| {
                    kv.value.deinit();
                    self.allocator.destroy(kv.value);
                    self.allocator.free(kv.key);
                    self.statistics.total_indexes -= 1;
                    return true;
                }
            },
            .interval_tree => {
                if (self.advanced_interval_indexes.fetchRemove(index_name)) |kv| {
                    kv.value.deinit();
                    self.allocator.destroy(kv.value);
                    self.allocator.free(kv.key);
                    self.statistics.total_indexes -= 1;
                    return true;
                }
            },
            .jsonb_inverted => {
                if (self.advanced_jsonb_indexes.fetchRemove(index_name)) |kv| {
                    kv.value.deinit();
                    self.allocator.destroy(kv.value);
                    self.allocator.free(kv.key);
                    self.statistics.total_indexes -= 1;
                    return true;
                }
            },
            .domain_trie => {
                if (self.advanced_domain_indexes.fetchRemove(index_name)) |kv| {
                    kv.value.deinit();
                    self.allocator.destroy(kv.value);
                    self.allocator.free(kv.key);
                    self.statistics.total_indexes -= 1;
                    return true;
                }
            },
            else => return false,
        }
        return false;
    }

    /// Backfill vector index `meta` from the store. Returns the number of
    /// entities (nodes + edges) actually inserted, so a caller can surface a
    /// real nodes_indexed count instead of swallowing a zero-indexed backfill
    /// as success (geode#875 RC-5). The caller holds `rebuild_mutex` and the
    /// write lock of the index's graph.
    fn populateVectorIndexLocked(self: *IndexManager, store: *graph_store.GraphStore, meta: AdvancedPropertyIndex) !usize {
        var indexed: usize = 0;

        // geode#875 RC-2 (bounded-cache-safe): enumerate the COMPLETE persisted
        // node id set and hydrate each body, mirroring the edge half below.
        // Iterating the resident `store.nodes` map alone misses evicted / cold
        // nodes (the resident cache is EMPTY after a restart until first access),
        // so a rebuild/backfill over the resident iterator inserts ~nothing and
        // leaves a populated-count-0 shell.
        const adv_node_ids = try store.getAllNodes(self.allocator);
        defer self.allocator.free(adv_node_ids);
        for (adv_node_ids) |__nid| {
            // SONNY-6594 (2): a body that cannot be read fails the backfill.
            const copy = try store.copyNodePropertyExcluded(__nid, meta.graph, meta.label, meta.property);
            defer store.freeCopiedProperty(copy);
            if (try self.insertAdvancedPropertyValue(meta, __nid, copy.get() orelse continue)) indexed += 1;
        }

        // PHASE 1 (edge-engine-direct): enumerate the COMPLETE edge id set
        // (bounded-cache-safe) and hydrate each body, instead of iterating the
        // resident `store.edges` map (which under a bounded edge cache would miss
        // evicted edges when building the index).
        const adv_edge_ids = try store.allEdgeIds(self.allocator);
        defer self.allocator.free(adv_edge_ids);
        for (adv_edge_ids) |__eid| {
            const copy = try store.copyEdgePropertyExcluded(__eid, meta.graph, meta.label, meta.property);
            defer store.freeCopiedProperty(copy);
            if (try self.insertAdvancedPropertyValue(meta, __eid, copy.get() orelse continue)) indexed += 1;
        }
        return indexed;
    }

    /// Insert one entity's property value into `meta`'s index. Returns true when
    /// a value was actually inserted (the property coerced to the index's type),
    /// so the backfill can report an honest indexed count (geode#875 RC-5).
    fn insertAdvancedPropertyValue(
        self: *IndexManager,
        meta: AdvancedPropertyIndex,
        entity_id: u64,
        prop: graph_store.PropertyValue,
    ) !bool {
        switch (meta.index_type) {
            .vector_f32 => {
                if (vectorFromPropertyValue(self.allocator, prop)) |vec| {
                    defer if (vec.owned) |data| self.allocator.free(data);
                    // Reached only from `populateVectorIndexLocked`, which runs
                    // under `rebuild_mutex` — hence the *Locked* variant.
                    try self.insertIntoAdvancedVectorIndexLocked(meta.name, vec.value, entity_id);
                    return true;
                }
            },
            .spatial_geographic => {
                if (latLonFromPropertyValue(prop)) |location| {
                    try self.insertIntoAdvancedSpatialIndex(meta.name, location, entity_id);
                    return true;
                }
            },
            .network_cidr => {
                if (networkValueFromPropertyValue(prop)) |network_value| {
                    try self.insertIntoAdvancedNetworkIndex(meta.name, network_value, entity_id);
                    return true;
                }
            },
            .signature_crypto => {
                if (signatureFromPropertyValue(self.allocator, prop)) |signature| {
                    defer signature.deinit(self.allocator);
                    if (self.advanced_signature_indexes.getPtr(meta.name)) |wrapper| {
                        try wrapper.*.insert(entity_id, signature);
                        self.statistics.total_entries += 1;
                        return true;
                    }
                }
            },
            .interval_tree => {
                if (intRangeFromPropertyValue(prop)) |r| {
                    if (r.lower) |lower| {
                        if (r.upper) |upper| {
                            try self.insertIntoAdvancedIntervalIndex(meta.name, lower, upper, entity_id);
                            return true;
                        }
                    }
                }
            },
            .jsonb_inverted => {
                if (jsonbFromPropertyValue(self.allocator, prop)) |doc| {
                    defer doc.deinit(self.allocator);
                    try self.insertIntoAdvancedJsonbIndex(meta.name, entity_id, doc);
                    return true;
                }
            },
            .domain_trie => {
                if (domainFromPropertyValue(self.allocator, prop)) |domain| {
                    defer domain.deinit(self.allocator);
                    try self.insertIntoAdvancedDomainIndex(meta.name, domain, entity_id);
                    return true;
                }
            },
            else => {},
        }
        return false;
    }

    /// A non-blocking rebuild in flight (`rebuild_windows`). Everything in it is
    /// guarded by `rebuild_window_mutex`.
    const RebuildWindow = struct {
        const State = enum { running, built, unfinished, failed };

        /// The entity ids written since its pass began.
        written: std.AutoHashMapUnmanaged(u64, void) = .{},
        /// SONNY-6421: read the store again before the swap.
        again: bool = false,
        /// The number of its latest pass (`rebuild_passes`): a write made when
        /// that count was lower is in the pass's snapshot.
        pass: u64 = 0,
        state: State = .running,
        /// Threads in `awaitRebuild`; the last one frees a window that ended.
        waiters: usize = 0,
    };

    fn removeAdvancedPropertyIndex(self: *IndexManager, index_name: []const u8) void {
        if (self.takeAdvancedPropertyIndex(index_name)) |kv| self.freePropertyIndexRow(kv.key, kv.value);
    }

    fn takeAdvancedPropertyIndex(self: *IndexManager, index_name: []const u8) ?@TypeOf(self.advanced_property_indexes).KV {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.property_registry_lock.lockUncancelable(io);
        defer self.property_registry_lock.unlock(io);
        return self.advanced_property_indexes.fetchRemove(index_name);
    }

    fn freePropertyIndexRow(self: *IndexManager, key: []const u8, meta: AdvancedPropertyIndex) void {
        self.allocator.free(key);
        self.allocator.free(meta.name);
        self.allocator.free(meta.label);
        self.allocator.free(meta.property);
        if (meta.graph.len > 0) self.allocator.free(meta.graph);
    }
};

/// SONNY-6421 test seam (test builds only): runs in
/// `rebuildAdvancedVectorIndexNonBlocking` after the shadow is built from its
/// snapshot and before it is swapped in, with no graph lock and no
/// `rebuild_mutex` held.
pub var test_vector_rebuild_before_swap: ?*const fn (index_name: []const u8) void = null;

pub fn ensureGlobalIndexManager(allocator: std.mem.Allocator) !*IndexManager {
    global_index_manager_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer global_index_manager_mutex.unlock(std.Io.Threaded.global_single_threaded.io());

    if (global_index_manager) |manager| return manager;

    const manager = try allocator.create(IndexManager);
    manager.* = IndexManager.init(allocator);
    global_index_manager = manager;
    return manager;
}

pub fn getGlobalIndexManager() ?*IndexManager {
    return global_index_manager;
}

// CANARY: REQ=REQ-SONNY-6636-VECTOR-REARM; FEATURE="Raft Snapshot Persistence"; ASPECT=VectorIndexesRebuiltAfterRestore; STATUS=IMPL; OWNER=index; UPDATED=2026-11-16
/// SONNY-6636 (1): a Raft snapshot restore replaced `graph_name`'s files.
/// The vector indexes are not per graph and held the old graph's vectors:
/// rebuild every one from the store (`rebuildAdvancedVectorIndexNonBlocking`,
/// which takes the graph's shared lock itself). Runs with no graph lock and
/// not under `rebuild_mutex` (`raft_snapshot_manager.setGraphRestoredHook`).
/// A failure is logged; the index is rebuilt by its next use.
pub fn rebuildVectorIndexesForRestoredGraph(graph_name: []const u8) void {
    const self = global_index_manager orelse return;
    const allocator = self.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    {
        self.rebuild_mutex.lockUncancelable(io);
        defer self.rebuild_mutex.unlock(io);
        var it = self.advanced_property_indexes.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.index_type != .vector_f32) continue;
            // SONNY-6703: an index of another graph did not change.
            if (e.value_ptr.graph.len > 0 and !std.mem.eql(u8, e.value_ptr.graph, graph_name)) continue;
            const copy = allocator.dupe(u8, e.key_ptr.*) catch return;
            names.append(allocator, copy) catch {
                allocator.free(copy);
                return;
            };
        }
    }
    for (names.items) |name| {
        _ = self.rebuildAdvancedIndexUnlocked(allocator, graph_name, name) catch |err| {
            std.log.warn("vector index {s} could not be rebuilt after the restore of graph {s}: {s}", .{ name, graph_name, @errorName(err) });
        };
    }
}

// CANARY: REQ=REQ-ENG-3922-VECTOR-DIM-GUARD; FEATURE="VectorIndex"; ASPECT=UnindexedDimRegistry; STATUS=TESTED; TEST=tests/test_eng3922_dim_guard.zig; OWNER=index; UPDATED=2026-08-29
/// The index manager for the vector dimension guard, created on demand.
///
/// ENG-3922(a): the guard's write sites used to read `getGlobalIndexManager()`
/// and do nothing when it returned null. That was sound while every pin came
/// from `CREATE INDEX` DDL (which creates the manager), but the unindexed pin
/// has no DDL behind it — in a database where no index was ever created the
/// guard would simply not exist.
///
/// `smp_allocator` deliberately, NEVER the caller's allocator: this runs on the
/// write path whose allocator is a per-request arena, and the manager is
/// process-lifetime. Same reasoning, and the same governance-approved choice, as
/// `statement_dispatcher.ensureAdvancedVectorIndexForProperty`. Returns null
/// rather than failing a write if the manager cannot be created.
pub fn ensureGlobalIndexManagerForDimGuard() ?*IndexManager {
    if (global_index_manager) |manager| return manager;
    return ensureGlobalIndexManager(std.heap.smp_allocator) catch null;
}

pub fn cleanupGlobalIndexManager() void {
    global_index_manager_mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer global_index_manager_mutex.unlock(std.Io.Threaded.global_single_threaded.io());

    if (global_index_manager) |manager| {
        const allocator = manager.allocator;
        manager.deinit();
        allocator.destroy(manager);
        global_index_manager = null;
    }
}

const OwnedVector = struct {
    value: vector_types.VectorF32,
    owned: ?[]f32 = null,
};

// CANARY: REQ=REQ-GEODE-877-KNN-LIST-PROPERTY; FEATURE="VectorKnn"; ASPECT=NumericListCoercion; STATUS=TESTED; TEST=tests/test_vector_knn_silent_failures.zig; OWNER=index; UPDATED=2026-08-29
/// geode#877 (a): a numeric element of a stored LIST property as an f64, or
/// null for anything non-numeric. Mirrors `eval.numericValueAsF64` over the
/// stored (ExtValue) representation — a node written `{embedding: [1.0, 0.0]}`
/// (the natural shape for a JSON / client-side embedding) stores
/// `ExtValue.List`, never `ExtValue.VectorF32`.
fn numericExtValueAsF64(item: eval_extended.ExtValue) ?f64 {
    return switch (item) {
        .Int => |v| @floatFromInt(v),
        .SmallInt => |v| @floatFromInt(v),
        .BigInt => |v| @floatFromInt(v),
        .Real => |v| @floatCast(v),
        .Double => |v| v,
        .Decimal => |d| @as(f64, @floatFromInt(d.coeff)) / std.math.pow(f64, 10.0, @floatFromInt(d.scale)),
        else => null,
    };
}

/// The dimension of a numeric ExtValue list, or null when the list is empty,
/// wider than a vector dimension, or carries a non-numeric element. Skipping
/// (rather than erroring) keeps a `{embedding: ['a','b']}` row a non-candidate
/// exactly as a String-typed property already is.
fn numericExtListDim(items: []const eval_extended.ExtValue) ?u16 {
    if (items.len == 0 or items.len > std.math.maxInt(u16)) return null;
    for (items) |item| {
        if (numericExtValueAsF64(item) == null) return null;
    }
    return @intCast(items.len);
}

/// `vectorFromPropertyValue`, telling a value that is no vector (null) from
/// one there was no memory to convert.
fn indexableVector(allocator: std.mem.Allocator, prop: graph_store.PropertyValue) error{OutOfMemory}!?OwnedVector {
    if (vectorFromPropertyValue(allocator, prop)) |v| return v;
    const converts = switch (prop) {
        .ExtValue => |ext| switch (ext) {
            .VectorI32 => true,
            .List => |items| numericExtListDim(items) != null,
            else => false,
        },
        else => false,
    };
    return if (converts) error.OutOfMemory else null;
}

fn vectorFromPropertyValue(allocator: std.mem.Allocator, prop: graph_store.PropertyValue) ?OwnedVector {
    const ext = switch (prop) {
        .ExtValue => |value| value,
        else => return null,
    };

    return switch (ext) {
        .VectorF32 => |vec| .{ .value = .{ .dim = vec.dim, .data = vec.data } },
        .VectorI32 => |vec| blk: {
            const converted = allocator.alloc(f32, @intCast(vec.dim)) catch return null;
            for (vec.data, 0..) |item, i| converted[i] = @floatFromInt(item);
            break :blk .{
                .value = .{ .dim = vec.dim, .data = converted },
                .owned = converted,
            };
        },
        // geode#877 (a): a LIST-typed embedding property was skipped here, so
        // the index was built over NOTHING and then shadowed the brute-force
        // scan (geode#877 (b)) — the compounded silent empty result.
        .List => |items| blk: {
            const dim = numericExtListDim(items) orelse break :blk null;
            const converted = allocator.alloc(f32, dim) catch break :blk null;
            for (items, 0..) |item, i| {
                converted[i] = @floatCast(numericExtValueAsF64(item).?);
            }
            break :blk .{
                .value = .{ .dim = dim, .data = converted },
                .owned = converted,
            };
        },
        else => null,
    };
}

/// ENG-3912: the dimension of a stored vector property, or null when the
/// property does not hold a vector.
/// SONNY-7103: the dimension an index takes a stored value as (a VECTOR_F32,
/// a VECTOR_I32 or a numeric list), or null for a value it does not index.
pub fn propertyValueVectorDim(prop: graph_store.PropertyValue) ?u16 {
    return vectorDimOfPropertyValue(prop);
}

fn vectorDimOfPropertyValue(prop: graph_store.PropertyValue) ?u16 {
    const ext = switch (prop) {
        .ExtValue => |value| value,
        else => return null,
    };
    return switch (ext) {
        .VectorF32 => |vec| vec.dim,
        .VectorI32 => |vec| vec.dim,
        // geode#877 (a): keep the dimension inference in lock-step with
        // `vectorFromPropertyValue` above, or an index over a list-typed
        // property would infer dimension 0 for rows it then indexes at dim N.
        .List => |items| numericExtListDim(items),
        else => null,
    };
}

// CANARY: REQ=REQ-SONNY-7103-EMBEDDING-SPACE-PINNING; FEATURE="VectorIndex"; ASPECT=PinPersisted; STATUS=TESTED; TEST=tests/test_sonny7103_embedding_space_pinning.zig; OWNER=index; UPDATED=2026-12-04
/// SONNY-7103: records a vector index's newly established dimension pin in
/// the schema catalog (`IndexInfo.dimension`), so it survives a restart and
/// the deletion of every vector. Installed by the execution layer
/// (`execution.ensureCatalogInstance`), which owns the catalog; null in a
/// process with no catalog. Called with the index's graph ("" for an
/// engine-wide index), label and property, after the pin is set in memory,
/// with no lock of this manager held. The callee takes the catalog lock
/// (tier 2) and may be called with a graph lock held (tier 1), never with
/// the catalog lock held.
pub var vector_dim_pin_hook: ?*const fn (graph: []const u8, label: []const u8, property: []const u8, dim: u16) void = null;

fn persistVectorDimPin(meta: *const IndexManager.VectorDimEntry) void {
    const hook = vector_dim_pin_hook orelse return;
    if (meta.dim == 0) return;
    hook(meta.graph orelse "", meta.label, meta.property, meta.dim);
}

/// SONNY-6703: the runtime key of the advanced index `name` of `graph`:
/// `graph`, 0x1F, `name`. Index names are unique per graph (SONNY-6294) and
/// the graph is part of the key, so two graphs hold independent indexes of one
/// name. An empty `graph` (an engine-wide index) keys by the bare name.
/// Caller frees.
pub fn runtimeKey(allocator: Allocator, graph: []const u8, name: []const u8) ![]u8 {
    if (graph.len == 0) return allocator.dupe(u8, name);
    return std.fmt.allocPrint(allocator, "{s}\x1f{s}", .{ graph, name });
}

/// SONNY-6703: whether the advanced index `meta` serves `graph`: it is of
/// that graph, or engine-wide. A null `graph` matches every index.
fn metaServesGraph(meta: IndexManager.AdvancedPropertyIndex, graph: ?[]const u8) bool {
    if (meta.graph.len == 0) return true;
    const g = graph orelse return true;
    return std.mem.eql(u8, meta.graph, g);
}

/// SONNY-6703: whether the indexed dimension pin `meta` guards a write in
/// `graph`. A pin of an engine-wide index, and a write whose graph is unknown,
/// keep the old process-wide scope.
fn dimEntryServesGraph(meta: *const IndexManager.VectorDimEntry, graph: ?[]const u8) bool {
    const own = meta.graph orelse return true;
    const g = graph orelse return true;
    return std.mem.eql(u8, own, g);
}

fn matchesLabelProperty(
    meta: *const IndexManager.VectorDimEntry,
    labels: []const []const u8,
    property: []const u8,
) bool {
    if (!std.mem.eql(u8, meta.property, property)) return false;
    for (labels) |lb| {
        if (std.mem.eql(u8, meta.label, lb)) return true;
    }
    return false;
}

fn latLonFromPropertyValue(prop: graph_store.PropertyValue) ?geographic.LatLon {
    const ext = switch (prop) {
        .ExtValue => |value| value,
        else => return null,
    };

    return switch (ext) {
        .LatLon => |location| geographic.LatLon.initUnchecked(location.lat, location.lon),
        .LatLonAlt => |location| geographic.LatLon.initUnchecked(location.lat, location.lon),
        else => null,
    };
}

fn networkValueFromPropertyValue(prop: graph_store.PropertyValue) ?@import("../storage/heap.zig").Value {
    return switch (prop) {
        .ExtValue => |ext| switch (ext) {
            .IpAddr, .Subnet, .Mac => property_codec.extValueToHeapValue(ext),
            else => null,
        },
        else => null,
    };
}

fn signatureFromPropertyValue(allocator: std.mem.Allocator, prop: graph_store.PropertyValue) ?cryptographic.Signature {
    const ext = switch (prop) {
        .ExtValue => |value| value,
        else => return null,
    };

    return switch (ext) {
        .Text => |text| cryptographic.Signature.fromString(text, allocator) catch null,
        .Str => |text| cryptographic.Signature.fromString(text, allocator) catch null,
        else => null,
    };
}

fn intRangeFromPropertyValue(prop: graph_store.PropertyValue) ?@import("../types/range.zig").IntRange {
    return switch (prop) {
        .ExtValue => |ext| switch (ext) {
            .IntRange => |r| r,
            else => null,
        },
        else => null,
    };
}

fn jsonbFromPropertyValue(allocator: std.mem.Allocator, prop: graph_store.PropertyValue) ?jsonb.JsonbDocument {
    return switch (prop) {
        .ExtValue => |ext| switch (ext) {
            .Jsonb => |doc| jsonb.JsonbDocument.fromString(allocator, doc.data) catch null,
            .Json => |doc| jsonb.JsonbDocument.fromString(allocator, doc) catch null,
            else => null,
        },
        .String => |text| jsonb.JsonbDocument.fromString(allocator, text) catch null,
        else => null,
    };
}

fn domainFromPropertyValue(allocator: std.mem.Allocator, prop: graph_store.PropertyValue) ?url.Domain {
    return switch (prop) {
        .ExtValue => |ext| switch (ext) {
            .Domain => |domain| cloneDomain(allocator, domain),
            .Url => |parsed_url| url.Domain.fromString(allocator, parsed_url.host) catch null,
            .Text => |text| url.Domain.fromString(allocator, text) catch null,
            .Str => |text| url.Domain.fromString(allocator, text) catch null,
            else => null,
        },
        .String => |text| url.Domain.fromString(allocator, text) catch null,
        else => null,
    };
}

fn cloneDomain(allocator: std.mem.Allocator, domain: url.Domain) ?url.Domain {
    const domain_str = domain.toString(allocator) catch return null;
    defer allocator.free(domain_str);
    return url.Domain.fromString(allocator, domain_str) catch null;
}
