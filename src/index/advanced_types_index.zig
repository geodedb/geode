const std = @import("std");
const heap = @import("../storage/heap.zig");
const vector = @import("../types/vector.zig");
const geographic = @import("../types/geographic.zig");
const cryptographic = @import("../types/cryptographic.zig");
const hnsw = @import("hnsw_lib");
const rtree = @import("rtree_lib");
const patricia = @import("patricia.zig");
const interval_tree = @import("interval_tree.zig");
const jsonb_inverted = @import("jsonb_inverted.zig");
const domain_trie = @import("domain_trie.zig");
const read_budget = @import("../read_budget.zig");
const vector_graph_check = @import("vector_graph_check.zig");

// CANARY: REQ=REQ-GQL-ADVANCED-INDEX-INTEGRATION; FEATURE="Advanced Types Index Integration"; ASPECT=Index; STATUS=TESTED; TEST=src/index/advanced_types_index.zig; OWNER=index; UPDATED=2026-01-15

/// Advanced types index integration layer
/// Bridges our advanced types (Vector, Geographic, Cryptographic) with specialized indexes
/// Comprehensive error set for advanced index operations
pub const AdvancedIndexError = error{
    // General index errors
    IndexNotFound,
    IndexAlreadyExists,
    IndexCorrupted,
    InvalidIndexType,
    IndexOperationFailed,

    // Vector index specific errors
    DimensionMismatch,
    InvalidVectorType,
    VectorNotFound,
    UnsupportedMetric,
    EmptyVectorData,

    // Spatial index specific errors
    InvalidGeographicType,
    CoordinateOutOfBounds,
    InvalidBoundingBox,
    SpatialIndexOverflow,

    // Network index specific errors
    InvalidIPAddress,
    InvalidSubnet,
    InvalidMACAddress,
    UnsupportedAddressFamily,

    // Cryptographic index specific errors
    InvalidSignature,
    UnsupportedAlgorithm,
    SignatureVerificationFailed,
    InvalidDigest,

    // System level errors
    OutOfMemory,
    InvalidInput,
    PermissionDenied,
    ResourceExhausted,
};

/// Input validation functions for advanced index operations
pub const Validation = struct {
    /// Validate vector for index operations
    pub fn validateVector(vec: vector.VectorF32) AdvancedIndexError!void {
        if (vec.dim == 0) return AdvancedIndexError.EmptyVectorData;
        if (vec.dim > 8192) return AdvancedIndexError.DimensionMismatch; // Reasonable limit
        if (vec.data.len == 0) return AdvancedIndexError.InvalidVectorType;

        // Check for invalid values (NaN, infinity)
        for (0..vec.dim) |i| {
            const val = vec.data[i];
            if (!std.math.isFinite(val)) {
                return AdvancedIndexError.InvalidVectorType;
            }
        }
    }

    /// Validate geographic coordinates
    pub fn validateLatLon(point: geographic.LatLon) AdvancedIndexError!void {
        if (point.lat < -90.0 or point.lat > 90.0) {
            return AdvancedIndexError.CoordinateOutOfBounds;
        }
        if (point.lon < -180.0 or point.lon > 180.0) {
            return AdvancedIndexError.CoordinateOutOfBounds;
        }
        if (!std.math.isFinite(point.lat) or !std.math.isFinite(point.lon)) {
            return AdvancedIndexError.InvalidGeographicType;
        }
    }

    /// Validate network address format
    pub fn validateIPAddress(addr_bytes: []const u8) AdvancedIndexError!void {
        if (addr_bytes.len != 4 and addr_bytes.len != 16) {
            return AdvancedIndexError.InvalidIPAddress;
        }
        // IPv4 and IPv6 addresses are valid if they have correct byte length
        // Additional validation could be added here for reserved ranges
    }

    /// Validate cryptographic signature
    pub fn validateSignature(sig: cryptographic.Signature) AdvancedIndexError!void {
        if (sig.data.len == 0) {
            return AdvancedIndexError.InvalidSignature;
        }
        if (sig.data.len > 1024) { // Reasonable signature size limit
            return AdvancedIndexError.InvalidSignature;
        }
        // Additional algorithm-specific validation could be added here
    }

    /// Validate index name format
    pub fn validateIndexName(name: []const u8) AdvancedIndexError!void {
        if (name.len == 0) return AdvancedIndexError.InvalidInput;
        if (name.len > 255) return AdvancedIndexError.InvalidInput;

        // Check for valid identifier characters
        for (name) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') {
                return AdvancedIndexError.InvalidInput;
            }
        }
    }

    /// Validate search parameters
    pub fn validateSearchParams(k: u32, radius_km: f64) AdvancedIndexError!void {
        if (k == 0) return AdvancedIndexError.InvalidInput;
        if (k > 10000) return AdvancedIndexError.ResourceExhausted; // Reasonable limit
        if (radius_km < 0.0 or radius_km > 40075.0) { // Earth's circumference
            return AdvancedIndexError.InvalidInput;
        }
        if (!std.math.isFinite(radius_km)) {
            return AdvancedIndexError.InvalidInput;
        }
    }
};

pub const AdvancedIndexManager = struct {
    allocator: std.mem.Allocator,
    vector_indexes: std.StringHashMap(*VectorIndexWrapper),
    spatial_indexes: std.StringHashMap(*SpatialIndexWrapper),
    network_indexes: std.StringHashMap(*NetworkIndexWrapper),
    signature_indexes: std.StringHashMap(*SignatureIndexWrapper),
    interval_indexes: std.StringHashMap(*IntervalIndexWrapper),
    jsonb_indexes: std.StringHashMap(*jsonb_inverted.JsonbInvertedIndex),
    domain_indexes: std.StringHashMap(*domain_trie.DomainTrie),

    pub fn init(allocator: std.mem.Allocator) AdvancedIndexManager {
        return AdvancedIndexManager{
            .allocator = allocator,
            .vector_indexes = std.StringHashMap(*VectorIndexWrapper).init(allocator),
            .spatial_indexes = std.StringHashMap(*SpatialIndexWrapper).init(allocator),
            .network_indexes = std.StringHashMap(*NetworkIndexWrapper).init(allocator),
            .signature_indexes = std.StringHashMap(*SignatureIndexWrapper).init(allocator),
            .interval_indexes = std.StringHashMap(*IntervalIndexWrapper).init(allocator),
            .jsonb_indexes = std.StringHashMap(*jsonb_inverted.JsonbInvertedIndex).init(allocator),
            .domain_indexes = std.StringHashMap(*domain_trie.DomainTrie).init(allocator),
        };
    }

    pub fn deinit(self: *AdvancedIndexManager) void {
        // Clean up vector indexes
        var vector_iter = self.vector_indexes.iterator();
        while (vector_iter.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.vector_indexes.deinit();

        // Clean up spatial indexes
        var spatial_iter = self.spatial_indexes.iterator();
        while (spatial_iter.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.spatial_indexes.deinit();

        // Clean up network indexes
        var network_iter = self.network_indexes.iterator();
        while (network_iter.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.network_indexes.deinit();

        // Clean up signature indexes
        var signature_iter = self.signature_indexes.iterator();
        while (signature_iter.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.signature_indexes.deinit();

        // Clean up interval indexes
        var interval_iter = self.interval_indexes.iterator();
        while (interval_iter.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.interval_indexes.deinit();

        // Clean up jsonb indexes
        var jsonb_iter = self.jsonb_indexes.iterator();
        while (jsonb_iter.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.jsonb_indexes.deinit();

        // Clean up domain indexes
        var domain_iter = self.domain_indexes.iterator();
        while (domain_iter.next()) |entry| {
            entry.value_ptr.*.deinit();
            self.allocator.destroy(entry.value_ptr.*);
            self.allocator.free(entry.key_ptr.*);
        }
        self.domain_indexes.deinit();
    }

    /// Create a vector index for similarity search
    pub fn createVectorIndex(self: *AdvancedIndexManager, name: []const u8, dim: u16, metric: VectorIndexWrapper.DistanceMetric) !void {
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);

        const index = try self.allocator.create(VectorIndexWrapper);
        errdefer self.allocator.destroy(index);

        index.* = try VectorIndexWrapper.init(self.allocator, dim, metric);

        try self.vector_indexes.put(name_copy, index);
    }

    /// Create a spatial index for geographic queries
    pub fn createSpatialIndex(self: *AdvancedIndexManager, name: []const u8) !void {
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);

        const index = try self.allocator.create(SpatialIndexWrapper);
        errdefer self.allocator.destroy(index);

        index.* = try SpatialIndexWrapper.init(self.allocator);

        try self.spatial_indexes.put(name_copy, index);
    }

    /// Create a network index for CIDR and network queries
    pub fn createNetworkIndex(self: *AdvancedIndexManager, name: []const u8) !void {
        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);

        const index = try self.allocator.create(NetworkIndexWrapper);
        errdefer self.allocator.destroy(index);

        index.* = try NetworkIndexWrapper.init(self.allocator);

        try self.network_indexes.put(name_copy, index);
    }

    /// Create a signature index for cryptographic verification
    pub fn createSignatureIndex(self: *AdvancedIndexManager, name: []const u8) !void {
        const index = try self.allocator.create(SignatureIndexWrapper);
        index.* = try SignatureIndexWrapper.init(self.allocator);

        const name_copy = try self.allocator.dupe(u8, name);
        try self.signature_indexes.put(name_copy, index);
    }

    /// Create an interval index for range queries
    pub fn createIntervalIndex(self: *AdvancedIndexManager, name: []const u8) !void {
        const index = try self.allocator.create(IntervalIndexWrapper);
        index.* = IntervalIndexWrapper.init(self.allocator);

        const name_copy = try self.allocator.dupe(u8, name);
        try self.interval_indexes.put(name_copy, index);
    }

    /// Create a JSONB inverted index for document path queries
    pub fn createJsonbIndex(self: *AdvancedIndexManager, name: []const u8) !void {
        const index = try self.allocator.create(jsonb_inverted.JsonbInvertedIndex);
        index.* = jsonb_inverted.JsonbInvertedIndex.init(self.allocator);

        const name_copy = try self.allocator.dupe(u8, name);
        try self.jsonb_indexes.put(name_copy, index);
    }

    /// Create a domain trie index for domain queries
    pub fn createDomainIndex(self: *AdvancedIndexManager, name: []const u8) !void {
        const index = try self.allocator.create(domain_trie.DomainTrie);
        index.* = domain_trie.DomainTrie.init(self.allocator);

        const name_copy = try self.allocator.dupe(u8, name);
        try self.domain_indexes.put(name_copy, index);
    }

    /// Insert vector into index with comprehensive validation
    pub fn insertVector(self: *AdvancedIndexManager, index_name: []const u8, node_id: u64, vec: vector.VectorF32) AdvancedIndexError!void {
        // Validate inputs
        try Validation.validateIndexName(index_name);
        try Validation.validateVector(vec);

        if (self.vector_indexes.get(index_name)) |index| {
            index.insert(node_id, vec) catch |err| switch (err) {
                error.DimensionMismatch => return AdvancedIndexError.DimensionMismatch,
                error.OutOfMemory => return AdvancedIndexError.OutOfMemory,
                else => return AdvancedIndexError.IndexOperationFailed,
            };
        } else {
            return AdvancedIndexError.IndexNotFound;
        }
    }

    /// Search for similar vectors with comprehensive validation
    pub fn searchVectors(self: *AdvancedIndexManager, index_name: []const u8, query: vector.VectorF32, k: u32, allocator: std.mem.Allocator) AdvancedIndexError![]VectorSearchResult {
        // Validate inputs
        try Validation.validateIndexName(index_name);
        try Validation.validateVector(query);
        try Validation.validateSearchParams(k, 0.0); // radius doesn't apply to vector search

        if (self.vector_indexes.get(index_name)) |index| {
            return index.search(query, k, allocator) catch |err| switch (err) {
                error.OutOfMemory => AdvancedIndexError.OutOfMemory,
                else => AdvancedIndexError.IndexOperationFailed,
            };
        } else {
            return AdvancedIndexError.IndexNotFound;
        }
    }

    /// Insert geographic point into spatial index with validation
    pub fn insertGeographic(self: *AdvancedIndexManager, index_name: []const u8, node_id: u64, point: geographic.LatLon) AdvancedIndexError!void {
        // Validate inputs
        try Validation.validateIndexName(index_name);
        try Validation.validateLatLon(point);

        if (self.spatial_indexes.get(index_name)) |index| {
            index.insert(node_id, point) catch |err| switch (err) {
                error.OutOfMemory => return AdvancedIndexError.OutOfMemory,
                else => return AdvancedIndexError.IndexOperationFailed,
            };
        } else {
            return AdvancedIndexError.IndexNotFound;
        }
    }

    /// Search for points within radius with validation
    pub fn searchWithinRadius(self: *AdvancedIndexManager, index_name: []const u8, center: geographic.LatLon, radius_km: f64, allocator: std.mem.Allocator) AdvancedIndexError![]SpatialSearchResult {
        // Validate inputs
        try Validation.validateIndexName(index_name);
        try Validation.validateLatLon(center);
        try Validation.validateSearchParams(1, radius_km); // k=1 is dummy for radius validation

        if (self.spatial_indexes.get(index_name)) |index| {
            return index.searchWithinRadius(center, radius_km, allocator) catch |err| switch (err) {
                error.OutOfMemory => return AdvancedIndexError.OutOfMemory,
            };
        } else {
            return AdvancedIndexError.IndexNotFound;
        }
    }

    /// Insert network address into network index
    pub fn insertNetwork(self: *AdvancedIndexManager, index_name: []const u8, node_id: u64, value: heap.Value) !void {
        if (self.network_indexes.get(index_name)) |index| {
            try index.insert(node_id, value);
        } else {
            return error.IndexNotFound;
        }
    }

    pub fn searchInSubnet(self: *AdvancedIndexManager, index_name: []const u8, subnet: heap.Subnet, allocator: std.mem.Allocator) ![]NetworkSearchResult {
        if (self.network_indexes.get(index_name)) |index| {
            return index.searchInSubnet(subnet, allocator);
        } else {
            return error.IndexNotFound;
        }
    }

    // Interval index usage
    pub fn insertInterval(self: *AdvancedIndexManager, index_name: []const u8, low: i64, high: i64, node_id: usize) !void {
        if (self.interval_indexes.get(index_name)) |index| {
            const r = try @import("../types/range.zig").IntRange.init(low, high, .inclusive_exclusive); // Default bounds?
            try index.tree.insert(r, node_id);
        } else {
            return error.IndexNotFound;
        }
    }

    // Jsonb index usage
    pub fn insertJsonb(self: *AdvancedIndexManager, index_name: []const u8, doc_id: usize, document: @import("../types/jsonb.zig").JsonbDocument) !void {
        if (self.jsonb_indexes.get(index_name)) |index| {
            try index.indexDocument(doc_id, document);
        } else {
            return error.IndexNotFound;
        }
    }

    // Domain index usage
    pub fn insertDomain(self: *AdvancedIndexManager, index_name: []const u8, domain: @import("../types/url.zig").Domain, data: usize) !void {
        if (self.domain_indexes.get(index_name)) |index| {
            try index.insert(domain, data);
        } else {
            return error.IndexNotFound;
        }
    }
};

/// Test-only: runs before a comparison looks at its next chunk of vectors.
pub var test_before_compare_chunk: ?*const fn (w: *VectorIndexWrapper) void = null;

/// Wrapper for HNSW vector index with our VectorF32 types
pub const VectorIndexWrapper = struct {
    allocator: std.mem.Allocator,
    hnsw_index: ?hnsw.Hnsw,
    metric: DistanceMetric,
    dimension: u16,
    // CANARY: REQ=REQ-AUDIT-PS8-VECTOR-OVERWRITE; FEATURE="VectorIndex"; ASPECT=RetiredIds; STATUS=TESTED; TEST=tests/test_audit_vector_overwrite.zig; OWNER=index; UPDATED=2026-12-22
    /// The entities indexed, each with the id its vector has in the HNSW
    /// graph. HNSW cannot update or remove, so an overwrite inserts the new
    /// vector under a new internal id and a removal only forgets the old one:
    /// an internal id this map does not name is RETIRED, and a search drops it.
    /// A rebuild starts a wrapper without any.
    ids: std.AutoHashMapUnmanaged(u64, u32) = .{},
    /// Internal id -> entity id, retired ones included.
    owners: std.ArrayListUnmanaged(u64) = .empty,
    /// Guards `ids` and `owners` against a search, which holds only its pin.
    /// Writers also hold `IndexManager.rebuild_mutex` (or own the wrapper), so
    /// they read both without it. Taken before the HNSW index's own lock, and
    /// never held across an insert into it.
    map_lock: std.Io.RwLock = .init,
    /// A rebuild that drops the retired ids is due at this many: a request
    /// moves it on, so one that was lost is made again.
    compaction_at: usize = 0,
    // CANARY: REQ=REQ-AUDIT-I1-UNBUILT-INDEX; FEATURE="VectorIndex"; ASPECT=ScanUntilBuilt; STATUS=TESTED; TEST=tests/test_audit_index_rebuild_queue.zig; OWNER=index; UPDATED=2026-12-22
    /// It holds the store's vectors, not only those written since it was
    /// created (`IndexManager.queryAdvancedVectorIndexWithMetric`). Guarded by
    /// `IndexManager.rebuild_mutex`.
    built: bool = false,
    // CANARY: REQ=REQ-AUDIT-I3-GRAPH-REACH; FEATURE="VectorIndex"; ASPECT=CompareUnreachable; STATUS=TESTED; TEST=tests/test_audit_vector_overwrite.zig; OWNER=index; UPDATED=2026-12-23
    /// What the last `checkGraph` found, and whether it still holds: until the
    /// graph is judged every vector is compared. Guarded by `map_lock`.
    graph: vector_graph_check.Verdict = .{},
    judged: bool = false,
    /// Vectors inserted in a dense place (`Verdict.dense`), which may hide
    /// others, and at how many the graph is judged again: twice those of the
    /// last time. Guarded by `map_lock`.
    dense_inserts: usize = 0,
    dense_at: usize = 0,
    /// Ends a running `checkGraph`: the index was dropped or replaced.
    stop: std.atomic.Value(bool) = .init(false),

    // CANARY: REQ=REQ-VECTOR-INDEX-READER-QUIESCENCE-001; FEATURE="VectorIndex"; ASPECT=ReaderHandleApi; STATUS=TESTED; TEST=tests/test_vector_index_reader_quiescence.zig; OWNER=index; UPDATED=2026-09-01
    /// In-flight reader references, and the "retired, awaiting quiescence"
    /// marker. BOTH are guarded by `IndexManager.rebuild_mutex` — the registry
    /// mutex that also guards `advanced_vector_indexes` — and are meaningless
    /// for a wrapper that is not owned by an `IndexManager`.
    ///
    /// WHY: `Hnsw.deinit` does not take the index's own rw_lock, so the library
    /// offers no lifetime protection to a search that is already inside it.
    /// DROP INDEX and the non-blocking rebuild's SWAP both destroy a live
    /// wrapper, and every knn read path resolved the pointer with no lock at
    /// all — a use-after-free with a multi-millisecond window. `refs` is what a
    /// reader takes (`IndexManager.requireVectorIndex`) to keep the wrapper
    /// addressable for the duration of its search; teardown waits for it to
    /// drain. Same contract, and the same reasoning, as
    /// `fts_storage_adapter.IndexEngine.refs`.
    refs: u32 = 0,
    /// Set when the wrapper has been removed from the registry and is waiting
    /// for `refs` to reach zero. A pin is refused from this point on, so a
    /// reader can never resurrect a retired wrapper.
    dropped: bool = false,

    pub const DistanceMetric = enum {
        l2,
        cosine,
        dot_product,
    };

    pub fn init(allocator: std.mem.Allocator, dim: u16, metric: DistanceMetric) !VectorIndexWrapper {
        return VectorIndexWrapper{
            .allocator = allocator,
            .hnsw_index = if (dim == 0) null else try hnsw.Hnsw.init(allocator, dim, toHnswMetric(metric), .{
                .m = 16,
                .ef_construction = 200,
                .ef_search = 200,
            }),
            .metric = metric,
            .dimension = dim,
            .ids = .{},
            .refs = 0,
            .dropped = false,
        };
    }

    pub fn deinit(self: *VectorIndexWrapper) void {
        if (self.hnsw_index) |*index| {
            index.deinit();
            self.hnsw_index = null;
        }
        self.ids.deinit(self.allocator);
        self.owners.deinit(self.allocator);
        self.allocator.free(self.graph.lost);
    }

    /// How many vectors in the HNSW graph no entity has any more.
    pub fn retired(self: *const VectorIndexWrapper) usize {
        return self.owners.items.len - self.ids.count();
    }

    /// Fewer retired ids than this are not worth a rebuild.
    pub const compaction_min_retired = 1024;

    /// Whether a quarter of a large index (or `compaction_min_retired` ids of a
    /// small one) is retired once `more` vectors are overwritten; the caller
    /// then has it rebuilt.
    pub fn takeCompactionDue(self: *VectorIndexWrapper, more: usize) bool {
        if (self.retired() + more < @max(compaction_min_retired, self.ids.count() / 4, self.compaction_at)) return false;
        // Not from `more`: the statement that announced them may fail.
        self.compaction_at = 2 * self.retired();
        return true;
    }

    /// geode#875 RC-1: is `node_id` already present in the HNSW graph?
    pub fn contains(self: *const VectorIndexWrapper, node_id: u64) bool {
        return self.ids.contains(node_id);
    }

    /// Index `vec` for `node_id`, in place of the vector it has. A search
    /// finds the old one until the new one is in the graph. On error the
    /// entity keeps what it had.
    pub fn insert(self: *VectorIndexWrapper, node_id: u64, vec: vector.VectorF32) !void {
        try self.ensureInitialized(vec.dim);
        if (self.dimension != vec.dim) return error.DimensionMismatch;
        if (self.storedVector(node_id)) |stored| {
            if (std.mem.eql(u8, std.mem.sliceAsBytes(stored), std.mem.sliceAsBytes(vec.data))) return;
        }
        const internal = blk: {
            self.map_lock.lockUncancelable(lockIo());
            defer self.map_lock.unlock(lockIo());
            const next = std.math.cast(u32, self.owners.items.len) orelse return error.OutOfMemory;
            try self.ids.ensureUnusedCapacity(self.allocator, 1);
            try self.owners.append(self.allocator, node_id);
            break :blk next;
        };
        try self.hnsw_index.?.insert(internal, vec.data);
        {
            self.map_lock.lockUncancelable(lockIo());
            defer self.map_lock.unlock(lockIo());
            self.ids.putAssumeCapacity(node_id, internal);
            // No other writer runs, and a search changes nothing.
            const nodes = self.hnsw_index.?.nodes.items;
            if (self.judged and self.graph.use and vector_graph_check.spacing(self, nodes, nodes.len - 1) < self.graph.dense) {
                self.dense_inserts += 1;
                if (self.dense_inserts >= self.dense_at) self.judged = false;
            }
        }
    }

    /// Take `node_id` out of the index. False when it was not in it.
    pub fn remove(self: *VectorIndexWrapper, node_id: u64) bool {
        self.map_lock.lockUncancelable(lockIo());
        defer self.map_lock.unlock(lockIo());
        return self.ids.remove(node_id);
    }

    fn lockIo() std.Io {
        return std.Io.Threaded.global_single_threaded.io();
    }

    /// The vector indexed for `node_id`. The caller is a writer.
    fn storedVector(self: *const VectorIndexWrapper, node_id: u64) ?[]const f32 {
        const internal = self.ids.get(node_id) orelse return null;
        const nodes = self.hnsw_index.?.nodes.items;
        // Internal ids ascend; one whose insert failed may have no node, so a
        // vector's position is at most its id.
        var i: usize = @min(nodes.len, @as(usize, internal) + 1);
        while (i > 0) {
            i -= 1;
            if (nodes[i].id == internal) return nodes[i].vector;
            if (nodes[i].id < internal) break;
        }
        return null;
    }

    /// geode#875 RC-2b: bulk-load `ids`/`vectors` with the HNSW write lock
    /// taken ONCE for the whole batch (per-vector `insert` takes and drops it
    /// per row). Used by the SHADOW build in `IndexManager`'s non-blocking
    /// rebuild, which runs with NO graph lock held, so the batch cost is paid
    /// entirely off the critical path.
    // CANARY: REQ=REQ-GEODE-875-NONBLOCKING-BACKFILL; FEATURE="VectorIndex"; ASPECT=ShadowBatchBuild; STATUS=TESTED; TEST=tests/test_geode875_nonblocking_backfill.zig; OWNER=index; UPDATED=2026-09-01
    pub fn batchInsert(self: *VectorIndexWrapper, ids: []const u64, vectors: []const []const f32) !void {
        if (ids.len != vectors.len) return error.DimensionMismatch;
        if (ids.len == 0) return;
        const dim: u16 = @intCast(vectors[0].len);
        try self.ensureInitialized(dim);
        if (self.dimension != dim) return error.DimensionMismatch;
        const internals = try self.allocator.alloc(u64, ids.len);
        defer self.allocator.free(internals);
        const first = self.owners.items.len;
        _ = std.math.cast(u32, first + ids.len) orelse return error.OutOfMemory;
        for (internals, first..) |*internal, i| internal.* = i;
        {
            self.map_lock.lockUncancelable(lockIo());
            defer self.map_lock.unlock(lockIo());
            try self.ids.ensureUnusedCapacity(self.allocator, @intCast(ids.len));
            try self.owners.appendSlice(self.allocator, ids);
        }
        try self.hnsw_index.?.batchInsert(internals, vectors);
        {
            self.map_lock.lockUncancelable(lockIo());
            defer self.map_lock.unlock(lockIo());
            for (ids, internals) |id, internal| self.ids.putAssumeCapacity(id, @intCast(internal));
            self.judged = false;
        }
    }

    /// Whether the graph is to be judged: it never was, or has grown by a
    /// sixteenth since, or by many vectors in a dense place.
    pub fn checkDue(self: *VectorIndexWrapper) bool {
        self.map_lock.lockSharedUncancelable(lockIo());
        defer self.map_lock.unlockShared(lockIo());
        const nodes = self.owners.items.len;
        if (nodes <= compare_all_max) return false;
        return !self.judged or nodes - self.graph.checked > @max(compare_all_max / 16, self.graph.checked / 16);
    }

    pub fn graphInUse(self: *VectorIndexWrapper) bool {
        self.map_lock.lockSharedUncancelable(lockIo());
        defer self.map_lock.unlockShared(lockIo());
        return self.owners.items.len > compare_all_max and self.judged and self.graph.use;
    }

    /// Judge the graph as it is now (`vector_graph_check.judge`); without
    /// memory for it, every vector is compared. `stop` ends it, and nothing
    /// changes then. One runs at a time, and the caller keeps the wrapper.
    pub fn checkGraph(self: *VectorIndexWrapper) void {
        const dense = blk: {
            self.map_lock.lockSharedUncancelable(lockIo());
            defer self.map_lock.unlockShared(lockIo());
            if (self.owners.items.len <= compare_all_max) return;
            break :blk self.dense_inserts;
        };
        const verdict = vector_graph_check.judge(self, &self.stop) catch |err| switch (err) {
            error.Stopped => return,
            error.OutOfMemory => vector_graph_check.Verdict{ .checked = self.graph.checked },
        };
        // CANARY: REQ=REQ-AUDIT-I1-DENSE-DURING-CHECK; FEATURE="VectorIndex"; ASPECT=CountInsertsDuringCheck; STATUS=TESTED; TEST=tests/test_audit_vector_overwrite.zig; OWNER=index; UPDATED=2026-12-23
        // Those inserted meanwhile were not judged, and `insert` had no
        // measure for them. A group that grows during each check has to double
        // for the next, so that ends; every vector is compared until then.
        var late: usize = 0;
        var at = verdict.checked;
        const index = &self.hnsw_index.?;
        while (verdict.use) {
            if (self.stop.load(.acquire)) {
                self.allocator.free(verdict.lost);
                return;
            }
            self.map_lock.lockSharedUncancelable(lockIo());
            defer self.map_lock.unlockShared(lockIo());
            index.rw_lock.lockSharedUncancelable(lockIo());
            defer index.rw_lock.unlockShared(lockIo());
            const nodes = index.nodes.items;
            if (nodes.len - at <= late_chunk) break;
            const until = at + late_chunk;
            while (at < until) : (at += 1) late += @intFromBool(vector_graph_check.spacing(self, nodes, at) < verdict.dense);
        }
        self.map_lock.lockUncancelable(lockIo());
        defer self.map_lock.unlock(lockIo());
        if (verdict.use) {
            index.rw_lock.lockSharedUncancelable(lockIo());
            defer index.rw_lock.unlockShared(lockIo());
            const nodes = index.nodes.items;
            while (at < nodes.len) : (at += 1) late += @intFromBool(vector_graph_check.spacing(self, nodes, at) < verdict.dense);
        }
        self.allocator.free(self.graph.lost);
        self.graph = verdict;
        self.dense_inserts = dense + late;
        self.dense_at = @max(64, verdict.checked / 512, 2 * dense);
        self.judged = self.dense_inserts < self.dense_at;
    }

    pub fn search(self: *VectorIndexWrapper, query: vector.VectorF32, k: u32, allocator: std.mem.Allocator) ![]VectorSearchResult {
        return self.searchWithMetric(query, k, self.metric, allocator);
    }

    pub fn searchWithMetric(
        self: *VectorIndexWrapper,
        query: vector.VectorF32,
        k: u32,
        metric: DistanceMetric,
        allocator: std.mem.Allocator,
    ) ![]VectorSearchResult {
        if (self.hnsw_index == null) {
            return allocator.alloc(VectorSearchResult, 0);
        }
        if (self.dimension != query.dim) return error.DimensionMismatch;

        // Spec geode-vectorization-and-reranking: the HNSW graph is built with
        // self.metric; a different query metric would silently return the
        // index-metric neighbour set relabeled with the caller's scores.
        // CANARY: REQ=REQ-VECTOR-KNN-METRIC-VALIDATE-001; FEATURE="VectorIndex"; ASPECT=QueryMetricMatchesIndex; STATUS=TESTED; TEST=tests/test_knn_metric_mismatch.zig; OWNER=index; UPDATED=2026-08-28
        if (metric != self.metric) return error.VectorMetricMismatch;

        const results = try self.liveNeighbours(query.data, k);
        defer self.allocator.free(results);

        const search_results = try allocator.alloc(VectorSearchResult, results.len);
        for (results, 0..) |result, i| {
            const base_distance = @as(f32, @floatCast(result.distance));
            const similarity: f32 = switch (metric) {
                .l2, .cosine, .dot_product => self.distanceToSimilarity(metric, base_distance),
            };
            const distance: f32 = switch (metric) {
                .l2, .cosine, .dot_product => base_distance,
            };
            search_results[i] = VectorSearchResult{
                .node_id = result.id,
                .distance = distance,
                .similarity = similarity,
            };
        }

        return search_results;
    }

    /// Up to this many vectors, comparing each costs what a graph search does
    /// (its beam of 200 looks at up to 32 neighbours of each), and is exact.
    pub const compare_all_max = 4096;
    /// How many vectors a comparison looks at before it lets a writer in and
    /// polls the query's cancellation and budget.
    const compare_chunk = 1024;
    /// Vectors whose spacing is measured in one hold of the locks.
    const late_chunk = 32;

    /// The `k` nearest entities: from the graph, with the vectors it does not
    /// lead to compared, or by comparing every vector where that is no dearer
    /// or the graph is no use or not judged yet.
    fn liveNeighbours(self: *VectorIndexWrapper, query: []const f32, k: u32) ![]hnsw.SearchResult {
        return try self.graphNeighbours(query, k, null) orelse self.compareLive(query, k);
    }

    /// Null when the vectors must all be compared. `trial`: the verdict being
    /// reached, for a search that is part of it.
    pub fn graphNeighbours(self: *VectorIndexWrapper, query: []const f32, k: u32, trial: ?vector_graph_check.Verdict) !?[]hnsw.SearchResult {
        self.map_lock.lockSharedUncancelable(lockIo());
        defer self.map_lock.unlockShared(lockIo());
        const graph = trial orelse self.graph;
        if (trial == null and (self.owners.items.len <= compare_all_max or !self.judged or !graph.use)) return null;
        const wanted: usize = @min(k, self.ids.count());
        const index = &self.hnsw_index.?;
        // The library's beam is as wide as what it is asked for.
        var fetch: usize = @max(@as(usize, k) +| @min(self.retired(), @as(usize, k) + 16), if (graph.beam > vector_graph_check.beams[0]) graph.beam else 0);
        while (true) : (fetch *|= 2) {
            // Allocated with the index's own allocator, `self.allocator`. The
            // graph also returns retired ids: it is asked for more until
            // enough live ones came back or it has no more to give.
            const found = try index.knnSearch(query, std.math.lossyCast(u32, fetch));
            defer self.allocator.free(found);
            var live: usize = 0;
            for (found) |r| live += @intFromBool(self.isLive(r.id));
            if (live < wanted) {
                if (found.len < fetch) return null;
                continue;
            }
            var nearest: Nearest = try .init(self.allocator, wanted);
            defer nearest.deinit(self.allocator);
            index.rw_lock.lockSharedUncancelable(lockIo());
            defer index.rw_lock.unlockShared(lockIo());
            const nodes = index.nodes.items;
            for (graph.lost, 0..) |at, n| {
                if (n % compare_chunk == 0) try read_budget.check();
                self.compareNode(&nearest, query, nodes[at]);
            }
            for (nodes[graph.checked..], 0..) |node, n| {
                if (n % compare_chunk == 0) try read_budget.check();
                self.compareNode(&nearest, query, node);
            }
            for (found) |r| if (self.isLive(r.id) and !isCompared(graph, nodes, r.id)) nearest.add(r);
            return try self.takeNearest(&nearest, wanted);
        }
    }

    pub fn isLive(self: *const VectorIndexWrapper, internal: u64) bool {
        return (self.ids.get(self.owners.items[@intCast(internal)]) orelse return false) == internal;
    }

    /// Whether `graphNeighbours` compares the node of `internal` itself.
    fn isCompared(graph: vector_graph_check.Verdict, nodes: []const hnsw.hnsw.Node, internal: u64) bool {
        if (graph.checked < nodes.len and internal >= nodes[graph.checked].id) return true;
        const Key = struct { nodes: []const hnsw.hnsw.Node, id: u64 };
        return std.sort.binarySearch(u32, graph.lost, Key{ .nodes = nodes, .id = internal }, struct {
            fn order(key: Key, at: u32) std.math.Order {
                return std.math.order(key.id, key.nodes[at].id);
            }
        }.order) != null;
    }

    fn compareNode(self: *const VectorIndexWrapper, nearest: *Nearest, query: []const f32, node: hnsw.hnsw.Node) void {
        if (!self.isLive(node.id)) return;
        nearest.add(.{ .id = node.id, .distance = self.distanceTo(query, node) });
    }

    pub fn distanceTo(self: *const VectorIndexWrapper, query: []const f32, node: hnsw.hnsw.Node) f32 {
        return hnsw.distance.compute(toHnswMetric(self.metric), query, node.vector);
    }

    // CANARY: REQ=REQ-AUDIT-COMPARE-POLLS; FEATURE="VectorIndex"; ASPECT=ComparisonCancelBudget; STATUS=TESTED; TEST=tests/test_audit_vector_overwrite.zig; OWNER=index; UPDATED=2026-12-22
    /// The nearest `k` entities, by comparing every vector. The locks are let
    /// go between chunks, so a writer waits for one chunk.
    fn compareLive(self: *VectorIndexWrapper, query: []const f32, k: u32) ![]hnsw.SearchResult {
        const wanted: usize = blk: {
            self.map_lock.lockSharedUncancelable(lockIo());
            defer self.map_lock.unlockShared(lockIo());
            break :blk @min(k, self.ids.count());
        };
        // Some more are kept, for the entities written or removed meanwhile;
        // when even those were too few, the vectors are compared again.
        var spare: usize = 16;
        while (true) : (spare *|= 8) {
            if (try self.compareOnce(query, wanted, wanted +| spare)) |found| return found;
        }
    }

    /// Null when more than `room - wanted` of the nearest ones seen were
    /// retired meanwhile, and what they had pushed out is missing.
    fn compareOnce(self: *VectorIndexWrapper, query: []const f32, wanted: usize, room: usize) !?[]hnsw.SearchResult {
        const index = &self.hnsw_index.?;
        const slots = blk: {
            self.map_lock.lockSharedUncancelable(lockIo());
            defer self.map_lock.unlockShared(lockIo());
            break :blk if (wanted == 0) 0 else @min(room, self.owners.items.len);
        };
        const bytes = slots * @sizeOf(hnsw.SearchResult);
        read_budget.charge(bytes);
        defer read_budget.credit(bytes);
        try read_budget.check();
        var nearest: Nearest = try .init(self.allocator, slots);
        defer nearest.deinit(self.allocator);
        var at: usize = 0;
        while (true) {
            if (comptime @import("builtin").is_test) {
                if (test_before_compare_chunk) |hook| hook(self);
            }
            try read_budget.check();
            self.map_lock.lockSharedUncancelable(lockIo());
            defer self.map_lock.unlockShared(lockIo());
            index.rw_lock.lockSharedUncancelable(lockIo());
            defer index.rw_lock.unlockShared(lockIo());
            const nodes = index.nodes.items;
            // An id older than the latest does not come to life any more: the
            // latest is compared under the locks the answer is taken under.
            const settled = self.owners.items.len -| 1;
            const end = @min(at + compare_chunk, nodes.len);
            while (at < end and nodes[at].id < settled) : (at += 1) self.compareNode(&nearest, query, nodes[at]);
            if (at < nodes.len and nodes[at].id < settled) continue;
            for (nodes[at..]) |node| self.compareNode(&nearest, query, node);
            nearest.keepLive(self);
            if (nearest.items.items.len < wanted and nearest.overflowed) return null;
            return try self.takeNearest(&nearest, wanted);
        }
    }

    /// The nearest nodes seen, by internal id: a heap with the farthest first.
    const Nearest = struct {
        items: std.ArrayListUnmanaged(hnsw.SearchResult),
        wanted: usize,
        /// Some were left out.
        overflowed: bool = false,

        fn init(allocator: std.mem.Allocator, wanted: usize) !Nearest {
            return .{ .items = try .initCapacity(allocator, wanted), .wanted = wanted };
        }
        fn deinit(self: *Nearest, allocator: std.mem.Allocator) void {
            self.items.deinit(allocator);
        }
        fn nearer(_: void, a: hnsw.SearchResult, b: hnsw.SearchResult) bool {
            if (std.math.isNan(a.distance) or std.math.isNan(b.distance)) return !std.math.isNan(a.distance) and std.math.isNan(b.distance);
            return a.distance < b.distance;
        }
        fn add(self: *Nearest, r: hnsw.SearchResult) void {
            const near = &self.items;
            if (near.items.len < self.wanted) {
                near.appendAssumeCapacity(r);
                var i = near.items.len - 1;
                while (i > 0) {
                    const up = (i - 1) / 2;
                    if (!nearer({}, near.items[up], near.items[i])) break;
                    std.mem.swap(hnsw.SearchResult, &near.items[up], &near.items[i]);
                    i = up;
                }
                return;
            }
            self.overflowed = true;
            if (self.wanted == 0 or !nearer({}, r, near.items[0])) return;
            near.items[0] = r;
            var i: usize = 0;
            while (true) {
                var far = i;
                for ([_]usize{ 2 * i + 1, 2 * i + 2 }) |c| {
                    if (c < near.items.len and nearer({}, near.items[far], near.items[c])) far = c;
                }
                if (far == i) return;
                std.mem.swap(hnsw.SearchResult, &near.items[far], &near.items[i]);
                i = far;
            }
        }
        /// Drop the ids retired since they were added.
        fn keepLive(self: *Nearest, w: *const VectorIndexWrapper) void {
            var kept: usize = 0;
            for (self.items.items) |r| if (w.isLive(r.id)) {
                self.items.items[kept] = r;
                kept += 1;
            };
            self.items.shrinkRetainingCapacity(kept);
        }
    };

    /// The `wanted` first of `nearest` as entity ids, the nearest first.
    fn takeNearest(self: *VectorIndexWrapper, nearest: *Nearest, wanted: usize) ![]hnsw.SearchResult {
        std.mem.sortUnstable(hnsw.SearchResult, nearest.items.items, {}, Nearest.nearer);
        nearest.items.shrinkRetainingCapacity(@min(wanted, nearest.items.items.len));
        for (nearest.items.items) |*r| r.id = self.owners.items[@intCast(r.id)];
        return nearest.items.toOwnedSlice(self.allocator);
    }

    fn ensureInitialized(self: *VectorIndexWrapper, dim: u16) !void {
        if (self.hnsw_index == null) {
            self.dimension = dim;
            self.hnsw_index = try hnsw.Hnsw.init(self.allocator, dim, toHnswMetric(self.metric), .{
                .m = 16,
                .ef_construction = 200,
                .ef_search = 200,
            });
        }
    }

    fn toHnswMetric(metric: DistanceMetric) hnsw.DistanceMetric {
        return switch (metric) {
            .l2 => .euclidean,
            .cosine => .cosine,
            .dot_product => .dot_product,
        };
    }

    fn distanceToSimilarity(self: VectorIndexWrapper, metric: DistanceMetric, distance: f32) f32 {
        _ = self;
        return switch (metric) {
            .l2 => 1.0 / (1.0 + distance),
            .cosine => 1.0 - distance,
            .dot_product => distance,
        };
    }
};

/// Wrapper for R-tree spatial index with geographic types
/// CANARY: REQ=REQ-GQL-SPATIAL-001; FEATURE="Spatial Index"; ASPECT=CoordinateStorage; STATUS=TESTED; OWNER=index; UPDATED=2026-01-16
/// GAP-0205 FIX: Added coordinate_map to store actual coordinates for accurate distance calculations
pub const SpatialIndexWrapper = struct {
    allocator: std.mem.Allocator,
    rtree_index: rtree.RTree,
    // GAP-0205 FIX: Store coordinates by node_id for accurate distance calculation
    coordinate_map: std.AutoHashMap(u64, geographic.LatLon),

    pub fn init(allocator: std.mem.Allocator) !SpatialIndexWrapper {
        return SpatialIndexWrapper{
            .allocator = allocator,
            .rtree_index = try rtree.RTree.init(allocator, 16),
            .coordinate_map = std.AutoHashMap(u64, geographic.LatLon).init(allocator),
        };
    }

    pub fn deinit(self: *SpatialIndexWrapper) void {
        self.rtree_index.deinit();
        self.coordinate_map.deinit();
    }

    pub fn insert(self: *SpatialIndexWrapper, node_id: u64, point: geographic.LatLon) !void {
        const mbr = rtree.MBR{
            .min_x = point.lon,
            .min_y = point.lat,
            .max_x = point.lon,
            .max_y = point.lat,
        };
        try self.rtree_index.insert(mbr, node_id);
        // GAP-0205 FIX: Store coordinates for later retrieval during search
        try self.coordinate_map.put(node_id, point);
    }

    // GAP-0205 FIX: Remove method also cleans up coordinate map
    pub fn remove(self: *SpatialIndexWrapper, node_id: u64, point: geographic.LatLon) bool {
        const mbr = rtree.MBR{
            .min_x = point.lon,
            .min_y = point.lat,
            .max_x = point.lon,
            .max_y = point.lat,
        };
        const removed = self.rtree_index.remove(mbr, node_id) catch false;
        if (removed) {
            _ = self.coordinate_map.remove(node_id);
        }
        return removed;
    }

    // GAP-0205 FIX: Get stored coordinates for a node_id
    pub fn getCoordinates(self: *const SpatialIndexWrapper, node_id: u64) ?geographic.LatLon {
        return self.coordinate_map.get(node_id);
    }

    pub fn searchWithinRadius(self: *SpatialIndexWrapper, center: geographic.LatLon, radius_km: f64, allocator: std.mem.Allocator) ![]SpatialSearchResult {
        // Convert radius from km to approximate degrees
        const lat_deg_per_km = 1.0 / 111.0;
        const lon_deg_per_km = 1.0 / (111.0 * @cos(std.math.degreesToRadians(center.lat)));

        const lat_radius = radius_km * lat_deg_per_km;
        const lon_radius = radius_km * lon_deg_per_km;

        const search_mbr = rtree.MBR{
            .min_x = center.lon - lon_radius,
            .min_y = center.lat - lat_radius,
            .max_x = center.lon + lon_radius,
            .max_y = center.lat + lat_radius,
        };

        var candidates = std.ArrayList(u64).empty;
        defer candidates.deinit(allocator);
        try self.rtree_index.search(search_mbr, allocator, &candidates);

        var results = std.ArrayList(SpatialSearchResult).empty;
        defer results.deinit(allocator);

        for (candidates.items) |candidate_id| {
            // GAP-0205 FIX: Retrieve actual coordinates from the coordinate map
            const candidate_point = self.coordinate_map.get(candidate_id) orelse {
                // If coordinates not found, skip this candidate (shouldn't happen in normal operation)
                continue;
            };

            // Calculate actual distance using the real coordinates
            const distance = center.haversineDistance(candidate_point) / 1000.0;

            // Only include results within the radius (precise filtering after bounding box query)
            if (distance <= radius_km) {
                try results.append(allocator, SpatialSearchResult{
                    .node_id = candidate_id,
                    .distance_km = distance,
                    .point = candidate_point,
                });
            }
        }

        return results.toOwnedSlice(allocator);
    }
};

/// Wrapper for Patricia trie network index
/// CANARY: REQ=REQ-GQL-NETWORK-003; FEATURE="Network Index"; ASPECT=ValueStorage; STATUS=TESTED; OWNER=index; UPDATED=2026-01-16
/// GAP-0206 FIX: Added value storage for returning actual network values in search results
pub const NetworkIndexWrapper = struct {
    allocator: std.mem.Allocator,
    patricia_index: patricia.PatriciaTrie,
    // GAP-0206 FIX: Store network values by node_id for accurate search results
    value_map: std.AutoHashMap(u64, heap.Value),

    pub fn init(allocator: std.mem.Allocator) !NetworkIndexWrapper {
        return NetworkIndexWrapper{
            .allocator = allocator,
            .patricia_index = patricia.PatriciaTrie.init(allocator, .both),
            .value_map = std.AutoHashMap(u64, heap.Value).init(allocator),
        };
    }

    pub fn deinit(self: *NetworkIndexWrapper) void {
        self.patricia_index.deinit();
        self.value_map.deinit();
    }

    pub fn insert(self: *NetworkIndexWrapper, node_id: u64, value: heap.Value) !void {
        switch (value) {
            .IpAddr => |ip| {
                const subnet = switch (ip) {
                    .v4 => heap.Subnet{ .addr = ip, .prefix_len = 32 },
                    .v6 => heap.Subnet{ .addr = ip, .prefix_len = 128 },
                };
                try self.patricia_index.insert(subnet, node_id);
                // GAP-0206 FIX: Store the original value for retrieval
                try self.value_map.put(node_id, value);
            },
            .Subnet => |subnet| {
                try self.patricia_index.insert(subnet, node_id);
                // GAP-0206 FIX: Store the original value for retrieval
                try self.value_map.put(node_id, value);
            },
            .Mac => |mac| {
                // GAP-0206 FIX: Store the original value for retrieval
                _ = mac;
                try self.value_map.put(node_id, value);
            },
            else => return error.UnsupportedNetworkType,
        }
    }

    // GAP-0206 FIX: Remove also cleans up value storage
    pub fn remove(self: *NetworkIndexWrapper, node_id: u64) void {
        _ = self.value_map.remove(node_id);
        // Note: Patricia trie removal would need the key, which requires storing the key or value
    }

    // GAP-0206 FIX: Get stored value for a node_id
    pub fn getValue(self: *const NetworkIndexWrapper, node_id: u64) ?heap.Value {
        return self.value_map.get(node_id);
    }

    pub fn searchInSubnet(self: *NetworkIndexWrapper, subnet: heap.Subnet, allocator: std.mem.Allocator) ![]NetworkSearchResult {
        const prefix = try self.subnetToPrefix(subnet);
        defer self.allocator.free(prefix);
        const matches = try self.patricia_index.searchPrefix(prefix, allocator);
        defer allocator.free(matches);

        var results_list = std.ArrayList(NetworkSearchResult).empty;
        defer results_list.deinit(allocator);

        for (matches) |match| {
            // GAP-0206 FIX: Retrieve actual stored value
            if (self.value_map.get(match.value)) |stored_value| {
                try results_list.append(allocator, NetworkSearchResult{
                    .node_id = match.value,
                    .network_value = stored_value,
                });
            }
        }

        return results_list.toOwnedSlice(allocator);
    }

    fn ipToKey(self: NetworkIndexWrapper, ip: heap.IpAddr) ![]u8 {
        switch (ip) {
            .v4 => |octets| {
                const key = try self.allocator.alloc(u8, 4);
                @memcpy(key, &octets);
                return key;
            },
            .v6 => |bytes| {
                const key = try self.allocator.alloc(u8, 16);
                @memcpy(key, &bytes);
                return key;
            },
        }
    }

    // CANARY: REQ=REQ-GQL-NETWORK-001; FEATURE="Network Index"; ASPECT=SubnetKey; STATUS=TESTED; OWNER=index; UPDATED=2026-01-16
    // GAP-0206 FIX: Properly convert subnet to unique key using address bytes + prefix length
    fn subnetToKey(self: NetworkIndexWrapper, subnet: heap.Subnet) ![]u8 {
        // Key format: [address_bytes][prefix_len]
        // For IPv4: 4 bytes address + 1 byte prefix = 5 bytes
        // For IPv6: 16 bytes address + 1 byte prefix = 17 bytes
        switch (subnet.addr) {
            .v4 => |octets| {
                const key = try self.allocator.alloc(u8, 5);
                @memcpy(key[0..4], &octets);
                key[4] = subnet.prefix_len;
                return key;
            },
            .v6 => |bytes| {
                const key = try self.allocator.alloc(u8, 17);
                @memcpy(key[0..16], &bytes);
                key[16] = subnet.prefix_len;
                return key;
            },
        }
    }

    // CANARY: REQ=REQ-GQL-NETWORK-002; FEATURE="Network Index"; ASPECT=SubnetPrefix; STATUS=TESTED; OWNER=index; UPDATED=2026-01-16
    // GAP-0206 FIX: Properly convert subnet to prefix for Patricia trie search
    // Returns the network portion of the address (masked by prefix_len)
    fn subnetToPrefix(self: NetworkIndexWrapper, subnet: heap.Subnet) ![]u8 {
        switch (subnet.addr) {
            .v4 => |octets| {
                // Calculate how many full bytes and remaining bits
                const full_bytes = subnet.prefix_len / 8;
                const remaining_bits = subnet.prefix_len % 8;
                const key_len: usize = if (remaining_bits > 0) full_bytes + 1 else full_bytes;

                const prefix = try self.allocator.alloc(u8, if (key_len == 0) 1 else key_len);

                // Copy full bytes
                for (0..full_bytes) |i| {
                    prefix[i] = octets[i];
                }

                // Apply mask to final byte if there are remaining bits
                if (remaining_bits > 0 and full_bytes < 4) {
                    const mask: u8 = @as(u8, 0xFF) << @intCast(8 - remaining_bits);
                    prefix[full_bytes] = octets[full_bytes] & mask;
                }

                return prefix;
            },
            .v6 => |bytes| {
                // Calculate how many full bytes and remaining bits
                const full_bytes = subnet.prefix_len / 8;
                const remaining_bits = subnet.prefix_len % 8;
                const key_len: usize = if (remaining_bits > 0) full_bytes + 1 else full_bytes;

                const prefix = try self.allocator.alloc(u8, if (key_len == 0) 1 else key_len);

                // Copy full bytes
                for (0..full_bytes) |i| {
                    prefix[i] = bytes[i];
                }

                // Apply mask to final byte if there are remaining bits
                if (remaining_bits > 0 and full_bytes < 16) {
                    const mask: u8 = @as(u8, 0xFF) << @intCast(8 - remaining_bits);
                    prefix[full_bytes] = bytes[full_bytes] & mask;
                }

                return prefix;
            },
        }
    }

    fn macToKey(self: NetworkIndexWrapper, mac: heap.Mac) ![]u8 {
        const key = try self.allocator.alloc(u8, 6);
        @memcpy(key, &mac.bytes);
        return key;
    }
};

/// Hash-based index for cryptographic signatures
pub const SignatureIndexWrapper = struct {
    allocator: std.mem.Allocator,
    signature_map: std.HashMap(SignatureKey, std.ArrayList(u64), SignatureKeyContext, std.hash_map.default_max_load_percentage),

    const SignatureKey = struct {
        algorithm: cryptographic.Signature.SignatureAlg,
        digest_hash: u64, // Hash of first 8 bytes of signature
    };

    const SignatureKeyContext = struct {
        pub fn hash(self: @This(), key: SignatureKey) u64 {
            _ = self;
            return std.hash_map.hashString(key.algorithm.toString()) ^ key.digest_hash;
        }

        pub fn eql(self: @This(), a: SignatureKey, b: SignatureKey) bool {
            _ = self;
            return a.algorithm == b.algorithm and a.digest_hash == b.digest_hash;
        }
    };

    pub fn init(allocator: std.mem.Allocator) !SignatureIndexWrapper {
        return SignatureIndexWrapper{
            .allocator = allocator,
            .signature_map = std.HashMap(SignatureKey, std.ArrayList(u64), SignatureKeyContext, std.hash_map.default_max_load_percentage).init(allocator),
        };
    }

    pub fn deinit(self: *SignatureIndexWrapper) void {
        var iter = self.signature_map.iterator();
        while (iter.next()) |entry| {
            entry.value_ptr.deinit(self.allocator);
        }
        self.signature_map.deinit();
    }

    pub fn insert(self: *SignatureIndexWrapper, node_id: u64, signature: cryptographic.Signature) !void {
        const key = SignatureKey{
            .algorithm = signature.alg,
            .digest_hash = self.hashSignature(signature.signature),
        };

        const result = try self.signature_map.getOrPut(key);
        if (!result.found_existing) {
            result.value_ptr.* = .empty;
        }
        try result.value_ptr.append(self.allocator, node_id);
    }

    pub fn searchByAlgorithm(self: *SignatureIndexWrapper, alg: cryptographic.Signature.SignatureAlg, allocator: std.mem.Allocator) ![]SignatureSearchResult {
        var results = std.ArrayList(SignatureSearchResult).empty;
        defer results.deinit(allocator);

        var iter = self.signature_map.iterator();
        while (iter.next()) |entry| {
            if (entry.key_ptr.algorithm == alg) {
                for (entry.value_ptr.items) |node_id| {
                    try results.append(allocator, SignatureSearchResult{
                        .node_id = node_id,
                        .algorithm = alg,
                    });
                }
            }
        }

        return results.toOwnedSlice(allocator);
    }

    fn hashSignature(self: SignatureIndexWrapper, signature: []const u8) u64 {
        _ = self;
        if (signature.len >= 8) {
            return std.mem.readInt(u64, signature[0..8], .little);
        } else {
            var bytes: [8]u8 = [_]u8{0} ** 8;
            @memcpy(bytes[0..signature.len], signature);
            return std.mem.readInt(u64, &bytes, .little);
        }
    }
};

/// Wrapper for Interval tree (i64 for now)
pub const IntervalIndexWrapper = struct {
    tree: interval_tree.IntIntervalTree,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) IntervalIndexWrapper {
        return IntervalIndexWrapper{
            .tree = interval_tree.IntIntervalTree.init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *IntervalIndexWrapper) void {
        self.tree.deinit();
    }
};

// Search result types
pub const VectorSearchResult = struct {
    node_id: u64,
    distance: f32,
    similarity: f32,
};

pub const SpatialSearchResult = struct {
    node_id: u64,
    distance_km: f64,
    point: geographic.LatLon,
};

pub const NetworkSearchResult = struct {
    node_id: u64,
    network_value: heap.Value,
};

pub const SignatureSearchResult = struct {
    node_id: u64,
    algorithm: cryptographic.Signature.SignatureAlg,
};

// Test suite
test "VectorIndexWrapper operations" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var index = try VectorIndexWrapper.init(allocator, 3, .cosine);
    defer index.deinit();

    // Test vector insertion
    const vec1 = try vector.VectorF32.fromString("[1.0, 2.0, 3.0]", allocator);
    defer vec1.deinit(allocator);

    try index.insert(1, vec1);

    const vec2 = try vector.VectorF32.fromString("[1.1, 2.1, 3.1]", allocator);
    defer vec2.deinit(allocator);

    try index.insert(2, vec2);

    // Test vector search
    const query = try vector.VectorF32.fromString("[1.0, 2.0, 3.0]", allocator);
    defer query.deinit(allocator);

    const results = try index.search(query, 2, allocator);
    defer allocator.free(results);

    try testing.expect(results.len > 0);
    try testing.expectEqual(@as(u64, 1), results[0].node_id); // Should find exact match first
}

test "SpatialIndexWrapper operations" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var index = try SpatialIndexWrapper.init(allocator);
    defer index.deinit();

    // Test point insertion
    const point1 = try geographic.latLonFromCoords(40.7128, -74.0060); // New York
    const point2 = try geographic.latLonFromCoords(40.7589, -73.9851); // Manhattan

    try index.insert(1, point1);
    try index.insert(2, point2);

    // Test radius search
    const center = try geographic.latLonFromCoords(40.7128, -74.0060);
    const results = try index.searchWithinRadius(center, 50.0, allocator); // 50km radius
    defer allocator.free(results);

    try testing.expect(results.len > 0);
}

test "AdvancedIndexManager integration" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var manager = AdvancedIndexManager.init(allocator);
    defer manager.deinit();

    // Test vector index creation and usage
    try manager.createVectorIndex("embeddings", 3, .cosine);

    const vec = try vector.VectorF32.fromString("[1.0, 2.0, 3.0]", allocator);
    defer vec.deinit(allocator);

    try manager.insertVector("embeddings", 1, vec);

    const search_results = try manager.searchVectors("embeddings", vec, 1, allocator);
    defer allocator.free(search_results);

    try testing.expect(search_results.len > 0);

    // Test spatial index creation and usage
    try manager.createSpatialIndex("locations");

    const point = try geographic.latLonFromCoords(40.7128, -74.0060);
    try manager.insertGeographic("locations", 1, point);

    const spatial_results = try manager.searchWithinRadius("locations", point, 10.0, allocator);
    defer allocator.free(spatial_results);

    // GAP-0877: searchWithinRadius is a real implementation (R-tree bounding
    // box + haversine refinement, GAP-0205); the inserted point MUST be found.
    try testing.expectEqual(@as(usize, 1), spatial_results.len);
    try testing.expectEqual(@as(u64, 1), spatial_results[0].node_id);
}
