const std = @import("std");
const graph_store = @import("../graph_store.zig");
const tde = @import("../storage/tde_file_encryption.zig");
const syncDir = @import("../storage/graph_restore_intent.zig").syncDir;

// Zig 0.16 compat: Io.Dir.realpathAlloc removed. Build an absolute path by joining cwd with the relative tmp sub_path.
fn tmpDirRealpathAlloc(allocator: std.mem.Allocator, tmp_sub_path: []const u8) ![]u8 {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = std.process.currentPath(std.Io.Threaded.global_single_threaded.io(), &cwd_buf) catch return error.GetCwdFailed;
    var actual_len = cwd_len;
    while (actual_len > 0 and cwd_buf[actual_len - 1] == 0) : (actual_len -= 1) {}
    return std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/{s}", .{ cwd_buf[0..actual_len], tmp_sub_path });
}

// CANARY: REQ=REQ-LIB-MIGRATION-SLOG-003; FEATURE="Structured Logging"; ASPECT=Schema; STATUS=EXEMPT; OWNER=schema; UPDATED=2026-01-24
const logging = @import("logging");
const log = logging.scoped("schema");
const Attr = logging.Attr;

// CANARY: REQ=REQ-TDE-FILELEVEL-001; FEATURE="TDEFileLevelEncryption"; ASPECT=SchemaCatalog; STATUS=TESTED; OWNER=security; UPDATED=2026-01-28

// PERF: PHASE3_RWLOCK - RwLock for concurrent catalog access
// CANARY: REQ=REQ-PERF-PHASE3-001; FEATURE="ConcurrencyOptimization"; ASPECT=CATALOG_LOCK; STATUS=EXEMPT; OWNER=performance; UPDATED=2025-10-17
// CANARY: REQ=REQ-ARCH-M2-FIX; FEATURE="DependencyInjection"; ASPECT=CATALOG; STATUS=EXEMPT; OWNER=core; UPDATED=2025-10-17
// Phase 3 optimization: RwLock allows concurrent reads (2-3x concurrent query throughput)
// M2 Fix: Refactored from global mutable state to dependency injection pattern

// IndexInfo stores metadata about an index
// CANARY: REQ=REQ-INDEX-001; FEATURE="IndexManagement"; ASPECT=Catalog; STATUS=TESTED; OWNER=storage; UPDATED=2025-10-14
pub const IndexInfo = struct {
    name: []const u8, // Index name (user-provided)
    index_type: []const u8, // btree, hash, fulltext, etc.
    table_name: []const u8, // Label/table name
    columns: [][]const u8, // Property names
    // CANARY: REQ=REQ-ADVANCED-INDEX-RESTART-REBUILD; FEATURE="SchemaCatalog"; ASPECT=VectorMetricPersistence; STATUS=TESTED; TEST=tests/test_advanced_index_restart.zig; OWNER=catalog; UPDATED=2026-08-25
    // ADVANCED-INDEX-RESTART: the distance metric of a vector/HNSW index
    // (`WITH (metric = 'cosine')`) used to live ONLY in the runtime wrapper the
    // DDL built. It was validated, threaded into the index, and then persisted
    // nowhere — so an index rebuilt from the catalog after a restart could only
    // have guessed `l2`, which for a cosine index is a WORSE answer than the
    // brute-force scan it replaces. `null` means "not recorded" and keeps the
    // documented `l2` default. Non-vector index types leave it null.
    metric: ?[]const u8 = null,
    // CANARY: REQ=REQ-SONNY-1319-GRAPH-SCOPED-CATALOG; FEATURE="SchemaCatalog"; ASPECT=IndexGraphField; STATUS=TESTED; TEST=tests/test_sonny1319_graph_scoped_catalog.zig; OWNER=catalog; UPDATED=2026-11-11
    // SONNY-1319: the graph the index belongs to. ENGINE_WIDE_GRAPH ("") is a
    // row that applies to every graph: one the engine-global catalog wrote
    // before rows carried a graph, or an implicit auto-index.
    graph: []const u8 = ENGINE_WIDE_GRAPH,
    // CANARY: REQ=REQ-SONNY-7103-EMBEDDING-SPACE-PINNING; FEATURE="SchemaCatalog"; ASPECT=DimensionField; STATUS=TESTED; TEST=tests/test_sonny7103_embedding_space_pinning.zig; OWNER=catalog; UPDATED=2026-12-04
    // SONNY-7103: the embedding dimension of a vector index: declared at
    // CREATE INDEX (`WITH (dimension = N)`), taken from the vectors the index
    // covers when it is created, or pinned by its first vector and recorded
    // then (`Catalog.pinVectorIndexDimension`). 0 = not pinned yet. Every
    // write path refuses a vector of another dimension. Persisted in the
    // DIMENSION_TRAILER_MAGIC trailer; a row read from a file without it is 0
    // and is pinned from its existing vectors on first use.
    dimension: u16 = 0,
};

// CANARY: REQ=REQ-SONNY-1319-GRAPH-SCOPED-CATALOG; FEATURE="SchemaCatalog"; ASPECT=GraphScope; STATUS=TESTED; TEST=tests/test_sonny1319_graph_scoped_catalog.zig; OWNER=catalog; UPDATED=2026-11-11
/// SONNY-1319: the graph of an index or constraint row that applies to every
/// graph. Rows read from a catalog file written before rows carried a graph
/// get it, so an upgrade keeps their old (engine-global) meaning and loses
/// nothing.
pub const ENGINE_WIDE_GRAPH: []const u8 = "";

/// SONNY-1319: is a row of `row_graph` part of `graph`'s catalog?
pub fn rowInGraph(row_graph: []const u8, graph: []const u8) bool {
    return row_graph.len == 0 or std.mem.eql(u8, row_graph, graph);
}

/// SONNY-1319: does an index of this catalog type have a runtime structure
/// that is process-wide and keyed by index NAME alone (the spatial, network,
/// signature, interval, JSONB and domain advanced indexes — mirrors
/// `statement_dispatcher.runtimeAdvancedIndexTypeFromCatalog`)? Such a name
/// cannot also be used in another graph: both rows would share one structure
/// (SONNY-1223), and dropping either would drop it.
///
/// SONNY-6703: the HNSW vector index is NOT in the list. Its runtime structure
/// is keyed by graph and name (`index_manager.runtimeKey`), so two graphs hold
/// independent vector indexes of one name.
pub fn indexHasNameKeyedRuntime(index_type: []const u8) bool {
    const names = [_][]const u8{
        "spatial_geographic", "network_cidr",  "signature_crypto", "interval_tree", "IntervalTree",
        "jsonb_inverted",     "JsonbInverted", "domain_trie",      "DomainTrie",
    };
    for (names) |n| {
        if (std.mem.eql(u8, index_type, n)) return true;
    }
    return false;
}

/// SONNY-1319: map key of an index or constraint row:
/// "<graph>\x1f<label>:<name>". The unit separator keeps a graph name that
/// contains ':' from colliding with a label.
fn graphScopedKey(allocator: std.mem.Allocator, graph: []const u8, label: []const u8, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}\x1f{s}:{s}", .{ graph, label, name });
}

/// SONNY-1319: trailer appended after the constraint records, carrying each
/// row's graph in record order. The file has no format version, so the graphs
/// cannot ride in the records themselves; a file with no trailer (written by
/// the engine-global catalog) loads every row as ENGINE_WIDE_GRAPH, and an
/// older reader stops after the constraint records and ignores it.
const GRAPH_TRAILER_MAGIC = "GSC1";

// CANARY: REQ=REQ-SONNY-7103-EMBEDDING-SPACE-PINNING; FEATURE="SchemaCatalog"; ASPECT=DimensionTrailer; STATUS=TESTED; TEST=tests/test_sonny7103_embedding_space_pinning.zig; OWNER=catalog; UPDATED=2026-12-04
/// SONNY-7103: trailer after the graph trailer carrying each index row's
/// `dimension` (u16 little-endian) in record order. A file without it (written
/// before SONNY-7103) loads every row with dimension 0; a reader older than
/// SONNY-7103 stops after the graph trailer and ignores it, so the file stays
/// readable by the release before (with the pins derived from data, as then).
const DIMENSION_TRAILER_MAGIC = "GSD1";

/// SONNY-7103: is `index_type` a vector (HNSW) index's catalog type?
pub fn isVectorIndexType(index_type: []const u8) bool {
    return std.mem.eql(u8, index_type, "vector") or std.mem.eql(u8, index_type, "vector_f32");
}

// CANARY: REQ=REQ-ADVANCED-INDEX-RESTART-REBUILD; FEATURE="SchemaCatalog"; ASPECT=VectorMetricPersistence; STATUS=TESTED; TEST=tests/test_advanced_index_restart.zig; OWNER=catalog; UPDATED=2026-08-25
/// On-disk separator between an index's type and its optional metric.
///
/// The catalog file (`geode_catalog.dat`) has no format version in its header,
/// so a NEW trailing field per index record cannot be added without making
/// every existing file unreadable. The metric therefore rides inside the
/// existing length-prefixed `index_type` slot as `"<type>|<metric>"`. The
/// on-disk GRAMMAR is unchanged, a file written before this change (no `|`)
/// loads exactly as before, and the split is confined to save()/load() — the
/// in-memory `index_type` never contains a metric. A `|` cannot appear in an
/// index type (they are a fixed enum) or in a metric (validated against a
/// fixed allow-list at DDL time, src/execution.zig).
const INDEX_TYPE_METRIC_SEP: u8 = '|';

// CANARY: REQ=REQ-CONSTRAINT-001; FEATURE="ConstraintManagement"; ASPECT=Catalog; STATUS=TESTED; TEST=geodetestlab/specs/gql_catalog_operations_comprehensive.yml; OWNER=schema; UPDATED=2026-01-09
// ConstraintInfo stores metadata about a schema constraint
pub const ConstraintInfo = struct {
    name: []const u8, // Constraint name (user-provided)
    constraint_type: ConstraintType, // Type of constraint
    label: []const u8, // Node/edge label
    properties: [][]const u8, // Property names involved
    is_enforced: bool, // Whether constraint is currently enforced
    // SONNY-1319: the graph the constraint belongs to (see IndexInfo.graph).
    graph: []const u8 = ENGINE_WIDE_GRAPH,

    pub const ConstraintType = enum {
        unique, // IS UNIQUE - single property uniqueness
        node_key, // IS NODE KEY - composite key (implies unique + not null)
        not_null, // IS NOT NULL - property must be present
        exists, // EXISTS - legacy syntax, same as not_null
    };
};

/// Label-scoped index identifier "label:index_name" (same index name allowed
/// on different labels). SONNY-1319: the catalog's map key is no longer this;
/// it is graph-scoped as well (`graphScopedKey`).
pub fn getScopedIndexKey(allocator: std.mem.Allocator, label: []const u8, index_name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}:{s}", .{ label, index_name });
}

// CANARY: REQ=REQ-AUTO-INDEX-002; FEATURE="AutoIdIndex"; ASPECT=Detection; STATUS=TESTED; OWNER=schema; UPDATED=2026-02-07
/// Check if an index name follows the auto-index naming convention (auto_idx_*_id)
pub fn isAutoIndex(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "auto_idx_") and std.mem.endsWith(u8, name, "_id");
}

fn isZeroUuid(uuid: [16]u8) bool {
    for (uuid) |byte| {
        if (byte != 0) return false;
    }
    return true;
}

/// SONNY-2846: is `row` an enforced UNIQUE or NODE KEY constraint?
pub fn enforcesUnique(row: ConstraintInfo) bool {
    return row.is_enforced and (row.constraint_type == .unique or row.constraint_type == .node_key);
}

// CANARY: REQ=REQ-SONNY-6281-EXISTENCE-CONSTRAINTS; FEATURE="ConstraintEnforcement"; ASPECT=CatalogKinds; STATUS=TESTED; TEST=tests/test_sonny6281_existence_constraints.zig; OWNER=catalog; UPDATED=2026-11-12
/// SONNY-6281: does `row` require its properties to be present and not
/// NULL (NOT NULL, the legacy EXISTS, and the existence half of NODE KEY)?
pub fn enforcesExistence(row: ConstraintInfo) bool {
    return row.is_enforced and (row.constraint_type == .not_null or row.constraint_type == .exists or row.constraint_type == .node_key);
}

/// SONNY-2846 / SONNY-6281: is `row` checked at statement end (any kind,
/// enforced)? Each such row holds one count of its graph's bulk fast-path
/// fence (`graph_store.addUniqueFence`) for as long as it is in the
/// catalog; SONNY-6270: DROP CONSTRAINT gives that count back.
pub fn fencesFastPaths(row: ConstraintInfo) bool {
    return enforcesUnique(row) or enforcesExistence(row);
}

/// SONNY-1319: may rows of `a` and `b` name the same object? An engine-wide
/// row is in every graph.
fn graphsOverlap(a: []const u8, b: []const u8) bool {
    return a.len == 0 or b.len == 0 or std.mem.eql(u8, a, b);
}

/// SONNY-1319: `graph`'s row for (label, name), else the engine-wide one.
/// Caller holds the catalog rwlock.
fn lookupInGraph(
    comptime V: type,
    allocator: std.mem.Allocator,
    map: *const std.StringHashMap(V),
    graph: []const u8,
    label: []const u8,
    name: []const u8,
) !?V {
    for ([_][]const u8{ graph, ENGINE_WIDE_GRAPH }) |g| {
        var key_buf: [512]u8 = undefined;
        if (std.fmt.bufPrint(&key_buf, "{s}\x1f{s}:{s}", .{ g, label, name })) |key| {
            if (map.get(key)) |v| return v;
        } else |_| {
            const key = try graphScopedKey(allocator, g, label, name);
            defer allocator.free(key);
            if (map.get(key)) |v| return v;
        }
        if (g.len == 0) break;
    }
    return null;
}

fn readLenPrefixed(allocator: std.mem.Allocator, reader: *std.Io.Reader) ![]u8 {
    var len_buf: [4]u8 = undefined;
    if ((try reader.readSliceShort(&len_buf)) < 4) return error.InvalidCatalogFile;
    const len = std.mem.readInt(u32, &len_buf, .little);
    const bytes = try allocator.alloc(u8, len);
    errdefer allocator.free(bytes);
    if ((try reader.readSliceShort(bytes)) < len) return error.InvalidCatalogFile;
    return bytes;
}

fn appendLenPrefixed(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), bytes: []const u8) !void {
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(bytes.len), .little);
    try buf.appendSlice(allocator, &len_buf);
    try buf.appendSlice(allocator, bytes);
}

/// Catalog manages database metadata (schemas, graphs, indexes, constraints)
/// Thread-safe via RwLock for concurrent access
pub const Catalog = struct {
    allocator: std.mem.Allocator,
    rwlock: std.Io.RwLock,
    schemas: std.StringHashMap(void),
    graphs: std.StringHashMap([16]u8),
    indexes: std.StringHashMap(IndexInfo),
    constraints: std.StringHashMap(ConstraintInfo),
    /// Empty: an in-memory catalog (a session with no data directory),
    /// never read from or written to a file (SONNY-2795).
    data_dir: []const u8,

    /// Initialize a new catalog with dependency injection
    /// Takes ownership of data_dir string
    pub fn init(allocator: std.mem.Allocator, data_dir: []const u8) !*Catalog {
        var self = try allocator.create(Catalog);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .rwlock = std.Io.RwLock.init,
            .schemas = std.StringHashMap(void).init(allocator),
            .graphs = std.StringHashMap([16]u8).init(allocator),
            .indexes = std.StringHashMap(IndexInfo).init(allocator),
            .constraints = std.StringHashMap(ConstraintInfo).init(allocator),
            .data_dir = try allocator.dupe(u8, data_dir),
        };
        // SONNY-2809 (round 7): a failed load leaked the data directory's
        // copy and every entry it had read (found by the allocation-failure
        // test in tests/test_sonny2809_duplicate_constraint.zig).
        errdefer self.deinit();

        try self.load();

        return self;
    }

    /// Take the rows of `fresh`, another instance on the same directory (a
    /// Raft snapshot brought the leader's file). The caller holds `rwlock`
    /// exclusively and leaves `fresh`, which has the old rows now, allocated:
    /// a statement that runs may still borrow them.
    pub fn takeRowsLocked(self: *Catalog, fresh: *Catalog) void {
        std.mem.swap(std.StringHashMap(void), &self.schemas, &fresh.schemas);
        std.mem.swap(std.StringHashMap([16]u8), &self.graphs, &fresh.graphs);
        std.mem.swap(std.StringHashMap(IndexInfo), &self.indexes, &fresh.indexes);
        std.mem.swap(std.StringHashMap(ConstraintInfo), &self.constraints, &fresh.constraints);
    }

    /// Clean up catalog resources
    /// NOTE: Should only be called when no other threads are accessing the catalog
    pub fn deinit(self: *Catalog) void {
        // No locking needed - this should only be called during cleanup when no other threads access catalog

        // Free all allocated memory properly
        // Note: In tests, this must be called with the same allocator that created the catalog

        // Free HashMap keys and values
        {
            var iter = self.schemas.iterator();
            while (iter.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
            }
            self.schemas.deinit();
        }

        {
            var iter = self.graphs.iterator();
            while (iter.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
            }
            self.graphs.deinit();
        }

        {
            var iter = self.indexes.iterator();
            while (iter.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
                self.freeIndexInfo(entry.value_ptr.*);
            }
            self.indexes.deinit();
        }

        // Free constraint entries
        {
            var iter = self.constraints.iterator();
            while (iter.next()) |entry| {
                self.allocator.free(entry.key_ptr.*);
                self.freeConstraintInfo(entry.value_ptr.*);
            }
            self.constraints.deinit();
        }

        self.allocator.free(self.data_dir);
        // Caller is responsible for destroying the Catalog struct itself
    }

    /// Free every catalog-owned field of an index row.
    pub fn freeIndexInfo(self: *Catalog, info: IndexInfo) void {
        self.allocator.free(info.name);
        self.allocator.free(info.index_type);
        self.allocator.free(info.table_name);
        if (info.metric) |m| self.allocator.free(m);
        for (info.columns) |col| self.allocator.free(col);
        self.allocator.free(info.columns);
        self.allocator.free(info.graph);
    }

    /// Free every catalog-owned field of a constraint row.
    pub fn freeConstraintInfo(self: *Catalog, info: ConstraintInfo) void {
        self.allocator.free(info.name);
        self.allocator.free(info.label);
        for (info.properties) |prop| self.allocator.free(prop);
        self.allocator.free(info.properties);
        self.allocator.free(info.graph);
    }

    // CANARY: REQ=REQ-SONNY-2795-DROP-INDEX-CATALOG; FEATURE="SchemaCatalog"; ASPECT=InMemoryCatalog; STATUS=TESTED; TEST=tests/test_sonny2795_drop_index_catalog.zig; OWNER=catalog; UPDATED=2026-11-11
    /// SONNY-2795: does this catalog live in a file? Not with no data
    /// directory: such a session used to share /tmp/geode_catalog.dat with
    /// every other one, loading whatever an earlier run left there. Its
    /// store is in memory, and so is its catalog.
    pub fn isPersisted(self: *const Catalog) bool {
        return self.data_dir.len > 0;
    }

    /// Save catalog to disk
    /// NOTE: Caller must hold rwlock (either shared or exclusive) before calling
    pub fn save(self: *Catalog) !void {
        // No locking - caller must hold rwlock
        // This is necessary because save() is typically called while holding a write lock
        if (!self.isPersisted()) return;

        const catalog_path = try std.fmt.allocPrint(self.allocator, "{s}/geode_catalog.dat", .{self.data_dir});
        defer self.allocator.free(catalog_path);

        // Buffer all data to memory first for TDE encryption
        var buffer = try std.ArrayList(u8).initCapacity(self.allocator, 4096);
        defer buffer.deinit(self.allocator);

        // Write header: schema_count, graph_count, index_count, constraint_count
        var header: [16]u8 = undefined;
        std.mem.writeInt(u32, header[0..4], @intCast(self.schemas.count()), .little);
        std.mem.writeInt(u32, header[4..8], @intCast(self.graphs.count()), .little);
        std.mem.writeInt(u32, header[8..12], @intCast(self.indexes.count()), .little);
        std.mem.writeInt(u32, header[12..16], @intCast(self.constraints.count()), .little);
        try buffer.appendSlice(self.allocator, &header);

        // Write schemas (just names)
        var schema_iter = self.schemas.iterator();
        while (schema_iter.next()) |entry| {
            const name = entry.key_ptr.*;
            var len_buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &len_buf, @intCast(name.len), .little);
            try buffer.appendSlice(self.allocator, &len_buf);
            try buffer.appendSlice(self.allocator, name);
        }

        // Write graphs (name + 16-byte UUID)
        var graph_iter = self.graphs.iterator();
        while (graph_iter.next()) |entry| {
            const name = entry.key_ptr.*;
            const uuid = entry.value_ptr.*;
            if (isZeroUuid(uuid)) return error.GraphUuidUnavailable;
            var len_buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &len_buf, @intCast(name.len), .little);
            try buffer.appendSlice(self.allocator, &len_buf);
            try buffer.appendSlice(self.allocator, name);
            try buffer.appendSlice(self.allocator, &uuid);
        }

        // SONNY-1319: each row's graph, in record order (GRAPH_TRAILER_MAGIC).
        var trailer = try std.ArrayList(u8).initCapacity(self.allocator, 64);
        defer trailer.deinit(self.allocator);
        try trailer.appendSlice(self.allocator, GRAPH_TRAILER_MAGIC);
        // SONNY-7103: each index row's dimension, in record order.
        var dim_trailer = try std.ArrayList(u8).initCapacity(self.allocator, 64);
        defer dim_trailer.deinit(self.allocator);
        try dim_trailer.appendSlice(self.allocator, DIMENSION_TRAILER_MAGIC);

        // Write indexes
        var index_iter = self.indexes.iterator();
        while (index_iter.next()) |entry| {
            const index_info = entry.value_ptr.*;
            try appendLenPrefixed(self.allocator, &trailer, index_info.graph);
            var dim_buf: [2]u8 = undefined;
            std.mem.writeInt(u16, &dim_buf, index_info.dimension, .little);
            try dim_trailer.appendSlice(self.allocator, &dim_buf);

            // Write index name
            var name_len_buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &name_len_buf, @intCast(index_info.name.len), .little);
            try buffer.appendSlice(self.allocator, &name_len_buf);
            try buffer.appendSlice(self.allocator, index_info.name);

            // Write index type, with the optional metric appended after
            // INDEX_TYPE_METRIC_SEP (see that constant for why it rides in this
            // slot rather than in a new field).
            const encoded_type: []const u8 = if (index_info.metric) |m|
                try std.fmt.allocPrint(self.allocator, "{s}{c}{s}", .{ index_info.index_type, INDEX_TYPE_METRIC_SEP, m })
            else
                index_info.index_type;
            defer if (index_info.metric != null) self.allocator.free(encoded_type);

            var type_len_buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &type_len_buf, @intCast(encoded_type.len), .little);
            try buffer.appendSlice(self.allocator, &type_len_buf);
            try buffer.appendSlice(self.allocator, encoded_type);

            // Write table name
            var table_len_buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &table_len_buf, @intCast(index_info.table_name.len), .little);
            try buffer.appendSlice(self.allocator, &table_len_buf);
            try buffer.appendSlice(self.allocator, index_info.table_name);

            // Write column count and columns
            var col_count_buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &col_count_buf, @intCast(index_info.columns.len), .little);
            try buffer.appendSlice(self.allocator, &col_count_buf);

            for (index_info.columns) |col| {
                var col_len_buf: [4]u8 = undefined;
                std.mem.writeInt(u32, &col_len_buf, @intCast(col.len), .little);
                try buffer.appendSlice(self.allocator, &col_len_buf);
                try buffer.appendSlice(self.allocator, col);
            }
        }

        // Write constraints
        var constraint_iter = self.constraints.iterator();
        while (constraint_iter.next()) |entry| {
            const constraint_info = entry.value_ptr.*;
            try appendLenPrefixed(self.allocator, &trailer, constraint_info.graph);

            // Write constraint name
            var name_len_buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &name_len_buf, @intCast(constraint_info.name.len), .little);
            try buffer.appendSlice(self.allocator, &name_len_buf);
            try buffer.appendSlice(self.allocator, constraint_info.name);

            // Write constraint type (as u8)
            const type_byte: [1]u8 = .{@intFromEnum(constraint_info.constraint_type)};
            try buffer.appendSlice(self.allocator, &type_byte);

            // Write label
            var label_len_buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &label_len_buf, @intCast(constraint_info.label.len), .little);
            try buffer.appendSlice(self.allocator, &label_len_buf);
            try buffer.appendSlice(self.allocator, constraint_info.label);

            // Write is_enforced flag
            const enforced_byte: [1]u8 = .{if (constraint_info.is_enforced) 1 else 0};
            try buffer.appendSlice(self.allocator, &enforced_byte);

            // Write property count and properties
            var prop_count_buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &prop_count_buf, @intCast(constraint_info.properties.len), .little);
            try buffer.appendSlice(self.allocator, &prop_count_buf);

            for (constraint_info.properties) |prop| {
                var prop_len_buf: [4]u8 = undefined;
                std.mem.writeInt(u32, &prop_len_buf, @intCast(prop.len), .little);
                try buffer.appendSlice(self.allocator, &prop_len_buf);
                try buffer.appendSlice(self.allocator, prop);
            }
        }

        try buffer.appendSlice(self.allocator, trailer.items);
        try buffer.appendSlice(self.allocator, dim_trailer.items);

        // CANARY: REQ=REQ-AUDIT-M3-CATALOG-SAVE; FEATURE="SchemaCatalog"; ASPECT=AtomicSave; STATUS=TESTED; TEST=tests/test_audit_catalog_save.zig; OWNER=catalog; UPDATED=2026-12-23
        // A new file, synced and renamed: a save that fails or is cut short
        // leaves the old one.
        try tde.writeEncryptedFilePrivate(self.allocator, catalog_path, buffer.items);
        try syncDir(self.data_dir);
    }

    /// Load catalog from disk
    pub fn load(self: *Catalog) !void {
        if (!self.isPersisted()) return;
        const catalog_path = try std.fmt.allocPrint(self.allocator, "{s}/geode_catalog.dat", .{self.data_dir});
        defer self.allocator.free(catalog_path);

        // Check if file exists first
        std.Io.Dir.cwd().access(std.Io.Threaded.global_single_threaded.io(), catalog_path, .{}) catch |err| {
            if (err == error.FileNotFound) return;
            return err;
        };

        // Read and decrypt file using TDE
        const data = try tde.readDecryptedFile(self.allocator, catalog_path);
        defer self.allocator.free(data);

        // Lock for modifying catalog state
        self.rwlock.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlock(std.Io.Threaded.global_single_threaded.io());

        // Create stream to read from decrypted data
        var reader: std.Io.Reader = .fixed(data);

        // Read header
        var header: [16]u8 = undefined;
        const bytes_read = reader.readSliceShort(&header) catch 0;
        if (bytes_read < 16) return error.InvalidCatalogFile;

        const schema_count = std.mem.readInt(u32, header[0..4], .little);
        const graph_count = std.mem.readInt(u32, header[4..8], .little);
        const index_count = std.mem.readInt(u32, header[8..12], .little);
        const constraint_count = std.mem.readInt(u32, header[12..16], .little);

        // Read schemas
        var i: u32 = 0;
        while (i < schema_count) : (i += 1) {
            var len_buf: [4]u8 = undefined;
            if ((try reader.readSliceShort(&len_buf)) < 4) return error.InvalidCatalogFile;
            const name_len = std.mem.readInt(u32, &len_buf, .little);

            const name = try self.allocator.alloc(u8, name_len);
            errdefer self.allocator.free(name);
            if ((try reader.readSliceShort(name)) < name_len) return error.InvalidCatalogFile;

            try self.schemas.put(name, {});
        }

        // Read graphs (name + 16-byte UUID).
        i = 0;
        while (i < graph_count) : (i += 1) {
            var len_buf: [4]u8 = undefined;
            if ((try reader.readSliceShort(&len_buf)) < 4) return error.InvalidCatalogFile;
            const name_len = std.mem.readInt(u32, &len_buf, .little);

            const name = try self.allocator.alloc(u8, name_len);
            errdefer self.allocator.free(name);
            if ((try reader.readSliceShort(name)) < name_len) return error.InvalidCatalogFile;

            var uuid: [16]u8 = .{0} ** 16;
            if ((try reader.readSliceShort(&uuid)) < 16) return error.InvalidCatalogFile;
            if (isZeroUuid(uuid)) return error.GraphUuidUnavailable;

            try self.graphs.put(name, uuid);
        }

        // Ensure catalog graphs exist in GraphStore registry using the stored
        // UUIDs so the correct graph-storage directories are reopened.
        const store = graph_store.getGlobalStore(self.allocator);
        var newly_opened: std.ArrayList([]const u8) = .empty;
        defer newly_opened.deinit(self.allocator);
        var graph_iter = self.graphs.iterator();
        while (graph_iter.next()) |entry| {
            const graph_name = entry.key_ptr.*;
            const uuid = entry.value_ptr.*;
            if (!store.graphExists(graph_name)) {
                try store.openOrCreateGraphWithUuid(graph_name, uuid);
                // Key lifetime: `graph_name` is owned by self.graphs (freed at
                // catalog deinit), and the registration below runs within this
                // call — no dupe needed.
                try newly_opened.append(self.allocator, graph_name);
            }
        }

        // Register ONLY the graphs this catalog load just opened for lazy
        // hydration. The previous blanket `store.loadFromFile()` here cleared
        // the WHOLE global node/edge cache (freeing every resident value) and
        // re-registered every graph — on a live server the catalog's lazy init
        // (first catalog-touching query) raced the in-flight first-touch
        // hydration and freed the sub-heap its merge batches still referenced
        // (the 14.27M ~100 s SEGV). Already-registered graphs keep their
        // hydration state and resident products untouched.
        try store.registerAdapterGraphsForLazyHydration(newly_opened.items);

        // SONNY-1319: rows are keyed by graph, and the graphs follow every
        // record (GRAPH_TRAILER_MAGIC), so the rows wait here until the
        // trailer has been read. `moved_*` counts the ones the maps own.
        var pending_indexes: std.ArrayList(IndexInfo) = .empty;
        var pending_constraints: std.ArrayList(ConstraintInfo) = .empty;
        var moved_indexes: usize = 0;
        var moved_constraints: usize = 0;
        defer {
            for (pending_indexes.items[moved_indexes..]) |info| self.freeIndexInfo(info);
            pending_indexes.deinit(self.allocator);
            for (pending_constraints.items[moved_constraints..]) |info| self.freeConstraintInfo(info);
            pending_constraints.deinit(self.allocator);
        }

        // Read indexes
        i = 0;
        while (i < index_count) : (i += 1) {
            // Read index name
            var name_len_buf: [4]u8 = undefined;
            if ((try reader.readSliceShort(&name_len_buf)) < 4) return error.InvalidCatalogFile;
            const name_len = std.mem.readInt(u32, &name_len_buf, .little);
            const name = try self.allocator.alloc(u8, name_len);
            errdefer self.allocator.free(name);
            if ((try reader.readSliceShort(name)) < name_len) return error.InvalidCatalogFile;

            // Read index type. A file written after ADVANCED-INDEX-RESTART may
            // carry "<type>|<metric>" in this slot; one written before it never
            // contains the separator and loads exactly as it always did.
            var type_len_buf: [4]u8 = undefined;
            if ((try reader.readSliceShort(&type_len_buf)) < 4) return error.InvalidCatalogFile;
            const type_len = std.mem.readInt(u32, &type_len_buf, .little);
            const encoded_type = try self.allocator.alloc(u8, type_len);
            defer self.allocator.free(encoded_type);
            if ((try reader.readSliceShort(encoded_type)) < type_len) return error.InvalidCatalogFile;

            const sep = std.mem.indexOfScalar(u8, encoded_type, INDEX_TYPE_METRIC_SEP);
            const index_type = try self.allocator.dupe(u8, if (sep) |at| encoded_type[0..at] else encoded_type);
            errdefer self.allocator.free(index_type);
            const metric: ?[]const u8 = if (sep) |at|
                try self.allocator.dupe(u8, encoded_type[at + 1 ..])
            else
                null;
            errdefer if (metric) |m| self.allocator.free(m);

            // Read table name
            var table_len_buf: [4]u8 = undefined;
            if ((try reader.readSliceShort(&table_len_buf)) < 4) return error.InvalidCatalogFile;
            const table_len = std.mem.readInt(u32, &table_len_buf, .little);
            const table_name = try self.allocator.alloc(u8, table_len);
            errdefer self.allocator.free(table_name);
            if ((try reader.readSliceShort(table_name)) < table_len) return error.InvalidCatalogFile;

            // Read column count
            var col_count_buf: [4]u8 = undefined;
            if ((try reader.readSliceShort(&col_count_buf)) < 4) return error.InvalidCatalogFile;
            const col_count = std.mem.readInt(u32, &col_count_buf, .little);

            // Read columns
            const columns = try self.allocator.alloc([]const u8, col_count);
            errdefer self.allocator.free(columns);
            var col_idx: u32 = 0;
            while (col_idx < col_count) : (col_idx += 1) {
                var col_len_buf: [4]u8 = undefined;
                if ((try reader.readSliceShort(&col_len_buf)) < 4) return error.InvalidCatalogFile;
                const col_len = std.mem.readInt(u32, &col_len_buf, .little);
                const col = try self.allocator.alloc(u8, col_len);
                errdefer self.allocator.free(col);
                if ((try reader.readSliceShort(col)) < col_len) return error.InvalidCatalogFile;
                columns[col_idx] = col;
            }

            const index_info = IndexInfo{
                .name = name,
                .index_type = index_type,
                .table_name = table_name,
                .columns = columns,
                .metric = metric,
            };

            try pending_indexes.append(self.allocator, index_info);
        }

        // Read constraints (if present in catalog file)
        i = 0;
        while (i < constraint_count) : (i += 1) {
            // Read constraint name
            var name_len_buf: [4]u8 = undefined;
            if ((try reader.readSliceShort(&name_len_buf)) < 4) return error.InvalidCatalogFile;
            const name_len = std.mem.readInt(u32, &name_len_buf, .little);
            const name = try self.allocator.alloc(u8, name_len);
            errdefer self.allocator.free(name);
            if ((try reader.readSliceShort(name)) < name_len) return error.InvalidCatalogFile;

            // Read constraint type
            var type_byte: [1]u8 = undefined;
            if ((try reader.readSliceShort(&type_byte)) < 1) return error.InvalidCatalogFile;
            const constraint_type: ConstraintInfo.ConstraintType = @enumFromInt(type_byte[0]);

            // Read label
            var label_len_buf: [4]u8 = undefined;
            if ((try reader.readSliceShort(&label_len_buf)) < 4) return error.InvalidCatalogFile;
            const label_len = std.mem.readInt(u32, &label_len_buf, .little);
            const label = try self.allocator.alloc(u8, label_len);
            errdefer self.allocator.free(label);
            if ((try reader.readSliceShort(label)) < label_len) return error.InvalidCatalogFile;

            // Read is_enforced flag
            var enforced_byte: [1]u8 = undefined;
            if ((try reader.readSliceShort(&enforced_byte)) < 1) return error.InvalidCatalogFile;
            const is_enforced = enforced_byte[0] != 0;

            // Read property count
            var prop_count_buf: [4]u8 = undefined;
            if ((try reader.readSliceShort(&prop_count_buf)) < 4) return error.InvalidCatalogFile;
            const prop_count = std.mem.readInt(u32, &prop_count_buf, .little);

            // Read properties
            const properties = try self.allocator.alloc([]const u8, prop_count);
            errdefer self.allocator.free(properties);
            var prop_idx: u32 = 0;
            while (prop_idx < prop_count) : (prop_idx += 1) {
                var prop_len_buf: [4]u8 = undefined;
                if ((try reader.readSliceShort(&prop_len_buf)) < 4) return error.InvalidCatalogFile;
                const prop_len = std.mem.readInt(u32, &prop_len_buf, .little);
                const prop = try self.allocator.alloc(u8, prop_len);
                errdefer self.allocator.free(prop);
                if ((try reader.readSliceShort(prop)) < prop_len) return error.InvalidCatalogFile;
                properties[prop_idx] = prop;
            }

            const constraint_info = ConstraintInfo{
                .name = name,
                .constraint_type = constraint_type,
                .label = label,
                .properties = properties,
                .is_enforced = is_enforced,
            };

            try pending_constraints.append(self.allocator, constraint_info);
        }

        // SONNY-1319: the graph of every row. No trailer: a file the
        // engine-global catalog wrote, whose rows keep their every-graph
        // meaning (ENGINE_WIDE_GRAPH). Anything else after the records is not
        // a catalog this engine wrote.
        var magic: [GRAPH_TRAILER_MAGIC.len]u8 = undefined;
        const magic_len = try reader.readSliceShort(&magic);
        if (magic_len != 0) {
            if (magic_len != magic.len or !std.mem.eql(u8, &magic, GRAPH_TRAILER_MAGIC)) return error.InvalidCatalogFile;
            for (pending_indexes.items) |*info| info.graph = try readLenPrefixed(self.allocator, &reader);
            for (pending_constraints.items) |*info| info.graph = try readLenPrefixed(self.allocator, &reader);

            // SONNY-7103: the dimension trailer, when the file has one.
            var dim_magic: [DIMENSION_TRAILER_MAGIC.len]u8 = undefined;
            const dim_magic_len = try reader.readSliceShort(&dim_magic);
            if (dim_magic_len != 0) {
                if (dim_magic_len != dim_magic.len or !std.mem.eql(u8, &dim_magic, DIMENSION_TRAILER_MAGIC)) return error.InvalidCatalogFile;
                for (pending_indexes.items) |*info| {
                    var dim_buf: [2]u8 = undefined;
                    if ((try reader.readSliceShort(&dim_buf)) < 2) return error.InvalidCatalogFile;
                    info.dimension = std.mem.readInt(u16, &dim_buf, .little);
                }
            }
        }

        for (pending_indexes.items) |info| {
            const key = try graphScopedKey(self.allocator, info.graph, info.table_name, info.name);
            errdefer self.allocator.free(key);
            if (self.indexes.contains(key)) return error.InvalidCatalogFile;
            try self.indexes.put(key, info);
            moved_indexes += 1;
        }
        for (pending_constraints.items) |info| {
            const key = try graphScopedKey(self.allocator, info.graph, info.label, info.name);
            errdefer self.allocator.free(key);
            if (self.constraints.contains(key)) return error.InvalidCatalogFile;
            try self.constraints.put(key, info);
            moved_constraints += 1;
        }
    }

    // CANARY: REQ=REQ-CONSTRAINT-002; FEATURE="ConstraintManagement"; ASPECT=CatalogMethods; STATUS=TESTED; TEST=geodetestlab/specs/gql_catalog_operations_comprehensive.yml; OWNER=schema; UPDATED=2026-01-09
    // CANARY: REQ=REQ-SONNY-1319-GRAPH-SCOPED-CATALOG; FEATURE="SchemaCatalog"; ASPECT=ConstraintGraphScope; STATUS=TESTED; TEST=tests/test_sonny1319_graph_scoped_catalog.zig; OWNER=catalog; UPDATED=2026-11-11
    /// Add a constraint to the catalog, in `info.graph`. SONNY-1319: a
    /// same-named constraint in ANOTHER graph is no duplicate; one in the same
    /// graph, or an engine-wide one (which is in every graph), is.
    /// SONNY-6294: on any label. DROP CONSTRAINT names a constraint by name
    /// alone, so a name is one constraint of a graph (as an index name is).
    pub fn addConstraint(self: *Catalog, info: ConstraintInfo) !void {
        self.rwlock.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlock(std.Io.Threaded.global_single_threaded.io());

        // SONNY-2809: the errdefer frees scoped_key on every error return
        // below; an explicit free as well made every duplicate CREATE
        // CONSTRAINT free the key twice (the bug GAP-0903 fixed in addIndex).
        const scoped_key = try graphScopedKey(self.allocator, info.graph, info.label, info.name);
        errdefer self.allocator.free(scoped_key);

        if (self.constraintNameTakenLocked(info.graph, info.name)) return error.ConstraintAlreadyExists;

        // Duplicate strings for catalog ownership
        const owned_name = try self.allocator.dupe(u8, info.name);
        errdefer self.allocator.free(owned_name);

        const owned_label = try self.allocator.dupe(u8, info.label);
        errdefer self.allocator.free(owned_label);

        const owned_graph = try self.allocator.dupe(u8, info.graph);
        errdefer self.allocator.free(owned_graph);

        const owned_props = try self.allocator.alloc([]const u8, info.properties.len);
        var props_filled: usize = 0;
        errdefer {
            for (owned_props[0..props_filled]) |prop| self.allocator.free(prop);
            self.allocator.free(owned_props);
        }

        for (info.properties, 0..) |prop, idx| {
            owned_props[idx] = try self.allocator.dupe(u8, prop);
            props_filled = idx + 1;
        }

        const owned_info = ConstraintInfo{
            .name = owned_name,
            .constraint_type = info.constraint_type,
            .label = owned_label,
            .properties = owned_props,
            .is_enforced = info.is_enforced,
            .graph = owned_graph,
        };

        try self.constraints.put(scoped_key, owned_info);
        self.save() catch |err| {
            // SONNY-2809 (GAP-0903 sibling hazard): the entry now belongs to
            // the map. Remove it before re-raising so the errdefers above free
            // exactly the memory still owned; the map kept dangling pointers.
            _ = self.constraints.remove(scoped_key);
            return err;
        };
    }

    // CANARY: REQ=REQ-SONNY-6270-DROP-CONSTRAINT; FEATURE="SchemaCatalog"; ASPECT=DropConstraintPersisted; STATUS=TESTED; TEST=tests/test_sonny6270_drop_constraint.zig; OWNER=catalog; UPDATED=2026-11-11
    /// SONNY-6270: remove the constraint rows at `keys` and persist, as
    /// `addConstraint` persists an added one (`takeIndexesLocked`'s twin). If
    /// the save fails every row is put back, so memory matches disk, and the
    /// error is returned. Every key must name a row (the caller found them
    /// under the same lock hold).
    ///
    /// Caller holds the rwlock EXCLUSIVE, and owns the rows written to
    /// `out` (`out.len == keys.len`): `allocator.free(kv.key)` and
    /// `freeConstraintInfo(kv.value)`.
    pub fn takeConstraintsLocked(self: *Catalog, keys: []const []const u8, out: []std.StringHashMap(ConstraintInfo).KV) !void {
        std.debug.assert(out.len == keys.len);
        for (keys, out) |key, *slot| slot.* = self.constraints.fetchRemove(key).?;
        self.save() catch |err| {
            // The removals freed the slots these take back: no allocation.
            for (out) |kv| self.constraints.putAssumeCapacityNoClobber(kv.key, kv.value);
            return err;
        };
    }

    // CANARY: REQ=REQ-SONNY-6294-DROP-INDEX-RULES; FEATURE="SchemaCatalog"; ASPECT=NameIsOneObjectPerGraph; STATUS=TESTED; TEST=tests/test_sonny6294_drop_index_rules.zig; OWNER=catalog; UPDATED=2026-11-11
    /// SONNY-6294: does `graph`'s catalog hold a constraint named `name`, on
    /// any label (its own row, or an engine-wide one)?
    pub fn constraintNameTaken(self: *Catalog, graph: []const u8, name: []const u8) bool {
        self.rwlock.lockSharedUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlockShared(std.Io.Threaded.global_single_threaded.io());
        return self.constraintNameTakenLocked(graph, name);
    }

    fn constraintNameTakenLocked(self: *Catalog, graph: []const u8, name: []const u8) bool {
        var it = self.constraints.valueIterator();
        while (it.next()) |row| {
            if (std.mem.eql(u8, row.name, name) and graphsOverlap(row.graph, graph)) return true;
        }
        return false;
    }

    /// Get a constraint of the default graph's catalog by label and name.
    /// The row borrows the catalog's memory, which DROP CONSTRAINT frees:
    /// test it for null, do not read it.
    pub fn getConstraint(self: *Catalog, label: []const u8, name: []const u8) !?ConstraintInfo {
        return self.getConstraintInGraph(graph_store.DEFAULT_GRAPH_NAME, label, name);
    }

    /// SONNY-1319: get a constraint of `graph`'s catalog (its own row, else an
    /// engine-wide one) by label and name. The row borrows the catalog's
    /// memory and the lock is released on return (SONNY-6270): test it for
    /// null, do not read it.
    pub fn getConstraintInGraph(self: *Catalog, graph: []const u8, label: []const u8, name: []const u8) !?ConstraintInfo {
        self.rwlock.lockSharedUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlockShared(std.Io.Threaded.global_single_threaded.io());
        return lookupInGraph(ConstraintInfo, self.allocator, &self.constraints, graph, label, name);
    }

    // CANARY: REQ=REQ-SONNY-2846-UNIQUE-ENFORCEMENT; FEATURE="ConstraintEnforcement"; ASPECT=CatalogCopy; STATUS=TESTED; TEST=tests/test_sonny2846_unique_constraint_enforcement.zig; OWNER=catalog; UPDATED=2026-11-11
    /// SONNY-2846: a deep copy, in `allocator`, of every enforced row
    /// (SONNY-6281: of every kind, `fencesFastPaths`; all graphs;
    /// `rowInGraph` tells where each applies).
    /// Copied under the lock held shared, which is released before the
    /// caller reads the store: the catalog lock (tier 2) is never held while
    /// a graph lock (tier 1) or the node cache is taken (the SONNY-2795
    /// pattern). Pass an arena: the copies are not freed one by one.
    pub fn copyEnforcedConstraints(self: *Catalog, allocator: std.mem.Allocator) ![]ConstraintInfo {
        self.rwlock.lockSharedUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlockShared(std.Io.Threaded.global_single_threaded.io());

        var result = std.ArrayList(ConstraintInfo).empty;
        var iter = self.constraints.valueIterator();
        while (iter.next()) |row| {
            if (!fencesFastPaths(row.*)) continue;
            const props = try allocator.alloc([]const u8, row.properties.len);
            for (row.properties, props) |p, *out| out.* = try allocator.dupe(u8, p);
            try result.append(allocator, .{
                .name = try allocator.dupe(u8, row.name),
                .constraint_type = row.constraint_type,
                .label = try allocator.dupe(u8, row.label),
                .properties = props,
                .is_enforced = true,
                .graph = try allocator.dupe(u8, row.graph),
            });
        }
        return result.toOwnedSlice(allocator);
    }

    /// Add a schema to the catalog and persist
    pub fn addSchema(self: *Catalog, name: []const u8) !void {
        self.rwlock.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlock(std.Io.Threaded.global_single_threaded.io());

        if (self.schemas.contains(name)) {
            return error.DuplicateSchema;
        }

        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);

        try self.schemas.put(owned_name, {});
        // SONNY-2809: as in addConstraint, a failed save must not leave the
        // map holding the key the errdefer frees.
        self.save() catch |err| {
            _ = self.schemas.remove(owned_name);
            return err;
        };
    }

    /// Remove a schema from the catalog and persist
    pub fn removeSchema(self: *Catalog, name: []const u8) !void {
        self.rwlock.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlock(std.Io.Threaded.global_single_threaded.io());

        const entry = self.schemas.fetchRemove(name) orelse return error.SchemaNotFound;
        self.allocator.free(entry.key);
        try self.save();
    }

    /// Check if schema exists in the catalog
    pub fn hasSchema(self: *Catalog, name: []const u8) bool {
        self.rwlock.lockSharedUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlockShared(std.Io.Threaded.global_single_threaded.io());

        return self.schemas.contains(name);
    }

    // CANARY: REQ=REQ-GRAPH-META-001; FEATURE="GraphMetadataPersistence"; ASPECT=AddGraph; STATUS=EXEMPT; OWNER=catalog; UPDATED=2026-03-29
    /// Add a graph to the catalog without persisting it yet. Call
    /// `updateGraphUuid()` or `addGraphWithUuid()` before saving.
    pub fn addGraph(self: *Catalog, name: []const u8) !void {
        self.rwlock.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlock(std.Io.Threaded.global_single_threaded.io());

        // Check if graph already exists
        if (self.graphs.contains(name)) {
            return error.GraphAlreadyExists;
        }

        // Duplicate name for ownership
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);

        try self.graphs.put(owned_name, .{0} ** 16);
    }

    /// Add a graph to the catalog with its assigned storage UUID and persist it.
    pub fn addGraphWithUuid(self: *Catalog, name: []const u8, uuid: [16]u8) !void {
        self.rwlock.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlock(std.Io.Threaded.global_single_threaded.io());

        if (isZeroUuid(uuid)) return error.GraphUuidUnavailable;
        if (self.graphs.contains(name)) return error.GraphAlreadyExists;

        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);

        try self.graphs.put(owned_name, uuid);
        // SONNY-2809: as in addConstraint.
        self.save() catch |err| {
            _ = self.graphs.remove(owned_name);
            return err;
        };
    }

    /// Update the stored UUID for a graph after the storage adapter has
    /// created the engine.
    pub fn updateGraphUuid(self: *Catalog, name: []const u8, uuid: [16]u8) !void {
        if (isZeroUuid(uuid)) return error.GraphUuidUnavailable;

        self.rwlock.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlock(std.Io.Threaded.global_single_threaded.io());

        if (self.graphs.getPtr(name)) |ptr| {
            ptr.* = uuid;
            try self.save();
            return;
        }
        return error.GraphNotFound;
    }

    // CANARY: REQ=REQ-AUDIT-R2-CATALOG-UUIDS; FEATURE="Raft Snapshot Persistence"; ASPECT=CatalogFollowsRegistry; STATUS=TESTED; TEST=tests/test_audit_raft_snapshot_catalogs.zig; OWNER=catalog; UPDATED=2026-12-23
    /// Make every graph row name the uuid this node's graph registry has: a
    /// Raft snapshot restore puts the leader's uuids into the registry, and
    /// maybe its catalog here. A row of a graph the registry does not have
    /// goes, but for the default graph's (made by its first use). At most one
    /// save. Call it with no lock held.
    pub fn followGraphRegistry(self: *Catalog, allocator: std.mem.Allocator) !void {
        if (!self.isPersisted()) return;
        const adapter = graph_store.getGlobalAdapter() orelse return;
        if (!std.mem.eql(u8, adapter.data_dir, self.data_dir)) return;
        const io = std.Io.Threaded.global_single_threaded.io();

        // No graph lock may be taken under the catalog's, so the registry is
        // read in between, and a row that changes meanwhile is left alone:
        // its graph was made or dropped by a statement.
        const Row = struct { name: []u8, listed: [16]u8, registered: ?[16]u8 = null };
        var rows: std.ArrayList(Row) = .empty;
        defer {
            for (rows.items) |r| allocator.free(r.name);
            rows.deinit(allocator);
        }
        {
            self.rwlock.lockSharedUncancelable(io);
            defer self.rwlock.unlockShared(io);
            try rows.ensureTotalCapacity(allocator, self.graphs.count());
            var it = self.graphs.iterator();
            while (it.next()) |e| {
                rows.appendAssumeCapacity(.{ .name = try allocator.dupe(u8, e.key_ptr.*), .listed = e.value_ptr.* });
            }
        }
        for (rows.items) |*r| r.registered = adapter.getGraphUuid(r.name);

        self.rwlock.lockUncancelable(io);
        defer self.rwlock.unlock(io);
        var changed = false;
        for (rows.items) |r| {
            const uuid = self.graphs.getPtr(r.name) orelse continue;
            if (!std.mem.eql(u8, uuid, &r.listed)) continue;
            if (r.registered) |registered| {
                if (std.mem.eql(u8, uuid, &registered)) continue;
                const was = std.fmt.bytesToHex(uuid.*, .lower);
                const is = std.fmt.bytesToHex(registered, .lower);
                log.warn("schema catalog: a graph's row named another uuid than the graph registry; it names the registry's now", &.{
                    Attr.string("graph", r.name),
                    Attr.string("old_uuid", &was),
                    Attr.string("new_uuid", &is),
                });
                uuid.* = registered;
            } else {
                if (std.mem.eql(u8, r.name, graph_store.DEFAULT_GRAPH_NAME)) continue;
                const was = std.fmt.bytesToHex(uuid.*, .lower);
                log.warn("schema catalog: the row of a graph that the graph registry does not have is deleted", &.{
                    Attr.string("graph", r.name),
                    Attr.string("uuid", &was),
                });
                self.allocator.free(self.graphs.fetchRemove(r.name).?.key);
            }
            changed = true;
        }
        if (changed) try self.save();
    }

    // CANARY: REQ=REQ-GRAPH-META-002; FEATURE="GraphMetadataPersistence"; ASPECT=RemoveGraph; STATUS=EXEMPT; OWNER=catalog; UPDATED=2026-01-09
    /// Remove a graph from the catalog and persist
    pub fn removeGraph(self: *Catalog, name: []const u8) !void {
        self.rwlock.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlock(std.Io.Threaded.global_single_threaded.io());

        const entry = self.graphs.fetchRemove(name) orelse return error.GraphNotFound;

        // Free the stored key
        self.allocator.free(entry.key);

        try self.save();
    }

    // CANARY: REQ=REQ-GRAPH-META-003; FEATURE="GraphMetadataPersistence"; ASPECT=GraphExists; STATUS=EXEMPT; OWNER=catalog; UPDATED=2026-01-09
    /// Check if a graph exists in the catalog
    pub fn graphExists(self: *Catalog, name: []const u8) bool {
        self.rwlock.lockSharedUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlockShared(std.Io.Threaded.global_single_threaded.io());

        return self.graphs.contains(name);
    }

    /// Alias for graphExists (schema manager compatibility)
    pub fn hasGraph(self: *Catalog, name: []const u8) bool {
        return self.graphExists(name);
    }

    /// List all graphs in the catalog
    /// Returns an owned slice of graph names. Caller must free each name and the slice.
    pub fn listGraphs(self: *Catalog, allocator: std.mem.Allocator) ![][]const u8 {
        self.rwlock.lockSharedUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlockShared(std.Io.Threaded.global_single_threaded.io());

        var result = std.ArrayList([]const u8).empty;
        errdefer {
            for (result.items) |name| {
                allocator.free(name);
            }
            result.deinit(allocator);
        }

        var iter = self.graphs.iterator();
        while (iter.next()) |entry| {
            const name_copy = try allocator.dupe(u8, entry.key_ptr.*);
            try result.append(allocator, name_copy);
        }

        return result.toOwnedSlice(allocator);
    }

    // CANARY: REQ=REQ-AUTO-INDEX-001; FEATURE="AutoIdIndex"; ASPECT=CatalogMethod; STATUS=TESTED; OWNER=schema; UPDATED=2026-02-07
    /// Auto-create a btree index on the `id` property for a label if one doesn't exist.
    /// Uses IF NOT EXISTS semantics - safe to call repeatedly.
    pub fn ensureAutoIdIndex(self: *Catalog, label: []const u8) !void {
        const index_name = try std.fmt.allocPrint(self.allocator, "auto_idx_{s}_id", .{label});
        // SONNY-2809 audit: on an allocation failure below, these (and the
        // "id" column) were leaked.
        errdefer self.allocator.free(index_name);
        // SONNY-1319: an auto-index is implicit and per label, not per graph:
        // it is an engine-wide row.
        const scoped_key = try graphScopedKey(self.allocator, ENGINE_WIDE_GRAPH, label, index_name);
        errdefer self.allocator.free(scoped_key);

        self.rwlock.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlock(std.Io.Threaded.global_single_threaded.io());

        const exists = self.indexes.contains(scoped_key) or self.hasIndexRowLocked(label, index_name);
        if (exists) {
            self.allocator.free(scoped_key);
            self.allocator.free(index_name);
            return; // Already exists
        }

        // Create owned copies for catalog storage
        const owned_type = try self.allocator.dupe(u8, "btree");
        errdefer self.allocator.free(owned_type);
        const owned_table = try self.allocator.dupe(u8, label);
        errdefer self.allocator.free(owned_table);
        const cols = try self.allocator.alloc([]const u8, 1);
        errdefer self.allocator.free(cols);
        cols[0] = try self.allocator.dupe(u8, "id");
        errdefer self.allocator.free(cols[0]);

        const info = IndexInfo{
            .name = index_name,
            .index_type = owned_type,
            .table_name = owned_table,
            .columns = cols,
        };

        try self.indexes.put(scoped_key, info);
        self.save() catch |err| {
            log.warn("Failed to persist auto-index", &.{
                Attr.string("index", index_name),
                Attr.string("error", @errorName(err)),
            });
        };
    }

    /// Is there a row named `index_name` on `label`, in any graph? Caller
    /// holds the rwlock.
    fn hasIndexRowLocked(self: *Catalog, label: []const u8, index_name: []const u8) bool {
        var it = self.indexes.valueIterator();
        while (it.next()) |row| {
            if (std.mem.eql(u8, row.name, index_name) and std.mem.eql(u8, row.table_name, label)) return true;
        }
        return false;
    }

    // CANARY: REQ=REQ-SONNY-1319-GRAPH-SCOPED-CATALOG; FEATURE="SchemaCatalog"; ASPECT=IndexGraphScope; STATUS=TESTED; TEST=tests/test_sonny1319_graph_scoped_catalog.zig; OWNER=catalog; UPDATED=2026-11-11
    /// Add an index to the catalog, in `info.graph`, and persist.
    ///
    /// SONNY-1319: `DuplicateIndex` for a same-named index in the same graph,
    /// or an engine-wide one (which is in every graph). SONNY-6294: on any
    /// label: DROP INDEX names an index by name alone (and the fulltext and
    /// vector runtimes are keyed by name), so a name is one index of a graph;
    /// a second label under the name made DROP INDEX pick one at random. A
    /// same-named index in ANOTHER graph is no duplicate, unless either one's
    /// runtime structure is keyed by name alone (`indexHasNameKeyedRuntime`):
    /// then the two would be one structure, and the CREATE is refused with
    /// `IndexNameInUseByOtherGraph` — never swallowed by IF NOT EXISTS, which
    /// asks about this graph only.
    pub fn addIndex(self: *Catalog, info: IndexInfo) !void {
        self.rwlock.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlock(std.Io.Threaded.global_single_threaded.io());

        // GAP-0903: the errdefer frees scoped_key on every error return below;
        // an explicit free as well made every duplicate CREATE INDEX
        // double-free the key, corrupting the allocator.
        const scoped_key = try graphScopedKey(self.allocator, info.graph, info.table_name, info.name);
        errdefer self.allocator.free(scoped_key);

        var in_other_graph = false;
        var it = self.indexes.valueIterator();
        while (it.next()) |row| {
            if (!std.mem.eql(u8, row.name, info.name)) continue;
            if (graphsOverlap(row.graph, info.graph)) {
                return error.DuplicateIndex;
            } else if (indexHasNameKeyedRuntime(row.index_type) or indexHasNameKeyedRuntime(info.index_type)) {
                in_other_graph = true;
            }
        }
        if (in_other_graph) return error.IndexNameInUseByOtherGraph;

        const owned_name = try self.allocator.dupe(u8, info.name);
        errdefer self.allocator.free(owned_name);
        const owned_type = try self.allocator.dupe(u8, info.index_type);
        errdefer self.allocator.free(owned_type);
        const owned_table = try self.allocator.dupe(u8, info.table_name);
        errdefer self.allocator.free(owned_table);
        const owned_graph = try self.allocator.dupe(u8, info.graph);
        errdefer self.allocator.free(owned_graph);

        const owned_metric: ?[]const u8 = if (info.metric) |m| try self.allocator.dupe(u8, m) else null;
        errdefer if (owned_metric) |m| self.allocator.free(m);

        const owned_cols = try self.allocator.alloc([]const u8, info.columns.len);
        var cols_filled: usize = 0;
        errdefer {
            for (owned_cols[0..cols_filled]) |c| self.allocator.free(c);
            self.allocator.free(owned_cols);
        }
        for (info.columns, 0..) |col, idx| {
            owned_cols[idx] = try self.allocator.dupe(u8, col);
            cols_filled = idx + 1;
        }

        const owned_info = IndexInfo{
            .name = owned_name,
            .index_type = owned_type,
            .table_name = owned_table,
            .columns = owned_cols,
            .metric = owned_metric,
            .graph = owned_graph,
            .dimension = info.dimension, // SONNY-7103
        };

        try self.indexes.put(scoped_key, owned_info);
        self.save() catch |err| {
            // GAP-0903 sibling hazard: the entry (and its memory) now belongs to
            // the map. Remove it before re-raising so the errdefers above free
            // exactly the memory we still own instead of leaving the map holding
            // dangling pointers.
            _ = self.indexes.remove(scoped_key);
            return err;
        };
    }

    // CANARY: REQ=REQ-SONNY-7103-EMBEDDING-SPACE-PINNING; FEATURE="SchemaCatalog"; ASPECT=PinPersisted; STATUS=TESTED; TEST=tests/test_sonny7103_embedding_space_pinning.zig; OWNER=catalog; UPDATED=2026-12-04
    /// SONNY-7103: record `dim` as the dimension of the vector index rows of
    /// `graph` ("" = engine-wide rows) over (`label`, `property`) that record
    /// none yet, and persist. A row that already records a dimension keeps
    /// it: a pin is set once, and only DROP INDEX clears it. If the save
    /// fails the rows are put back to 0 and the error returned (the in-memory
    /// pin still holds for this process; the next pin attempt saves again).
    pub fn pinVectorIndexDimension(self: *Catalog, graph: []const u8, label: []const u8, property: []const u8, dim: u16) !void {
        if (dim == 0) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.rwlock.lockUncancelable(io);
        defer self.rwlock.unlock(io);
        var pinned: [8]*IndexInfo = undefined;
        var n: usize = 0;
        var it = self.indexes.valueIterator();
        while (it.next()) |row| {
            if (!isVectorIndexType(row.index_type)) continue;
            if (row.dimension != 0) continue;
            if (!std.mem.eql(u8, row.graph, graph)) continue;
            if (!std.mem.eql(u8, row.table_name, label)) continue;
            if (row.columns.len != 1 or !std.mem.eql(u8, row.columns[0], property)) continue;
            if (n == pinned.len) break;
            row.dimension = dim;
            pinned[n] = row;
            n += 1;
        }
        if (n == 0) return;
        self.save() catch |err| {
            for (pinned[0..n]) |row| row.dimension = 0;
            return err;
        };
    }

    // CANARY: REQ=REQ-SONNY-2795-DROP-INDEX-CATALOG; FEATURE="SchemaCatalog"; ASPECT=DropIndexPersisted; STATUS=TESTED; TEST=tests/test_sonny2795_drop_index_catalog.zig; OWNER=catalog; UPDATED=2026-11-11
    /// SONNY-2795: remove the index rows at `keys` and persist, as `addIndex`
    /// persists an added one.
    /// SONNY-6294: several rows at once (the rows of one name a catalog
    /// written before names were one index per graph holds on several
    /// labels), saved once. If the save fails every row is
    /// put back and the error returned. Every key must name a row (the
    /// caller found them under the same lock hold). Caller holds the rwlock
    /// EXCLUSIVE and owns the rows written to `out` (`out.len == keys.len`).
    pub fn takeIndexesLocked(self: *Catalog, keys: []const []const u8, out: []std.StringHashMap(IndexInfo).KV) !void {
        std.debug.assert(out.len == keys.len);
        for (keys, out) |key, *slot| slot.* = self.indexes.fetchRemove(key).?;
        self.save() catch |err| {
            // The removals freed the slots these take back: no allocation.
            for (out) |kv| self.indexes.putAssumeCapacityNoClobber(kv.key, kv.value);
            return err;
        };
    }

    // CANARY: REQ=REQ-SONNY-6720-DROP-GRAPH-CATALOG; FEATURE="SchemaCatalog"; ASPECT=DropGraphRemovesRows; STATUS=TESTED; TEST=tests/test_sonny6720_drop_graph_catalog.zig; OWNER=catalog; UPDATED=2026-11-17
    /// The catalog rows `removeGraphRows` took out.
    pub const GraphRows = struct {
        indexes: []std.StringHashMap(IndexInfo).KV,
        constraints: []std.StringHashMap(ConstraintInfo).KV,
    };

    /// SONNY-6720: DROP GRAPH: remove every index and constraint row scoped
    /// to `graph` (rows of every type; an engine-wide row belongs to no graph
    /// and stays) and persist once. If the save fails every row is put back
    /// and the error returned. The caller owns the rows: free the slices with
    /// `allocator`, each `kv.key` with the catalog's allocator, and each
    /// value with `freeIndexInfo` / `freeConstraintInfo`, after tearing down
    /// what ran for them (a name-keyed advanced index, a unique fence).
    pub fn removeGraphRows(self: *Catalog, allocator: std.mem.Allocator, graph: []const u8) !GraphRows {
        std.debug.assert(graph.len > 0);
        self.rwlock.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlock(std.Io.Threaded.global_single_threaded.io());

        var index_keys: std.ArrayList([]const u8) = .empty;
        defer index_keys.deinit(allocator);
        var constraint_keys: std.ArrayList([]const u8) = .empty;
        defer constraint_keys.deinit(allocator);
        var it = self.indexes.iterator();
        while (it.next()) |e| {
            if (std.mem.eql(u8, e.value_ptr.graph, graph)) try index_keys.append(allocator, e.key_ptr.*);
        }
        var cit = self.constraints.iterator();
        while (cit.next()) |e| {
            if (std.mem.eql(u8, e.value_ptr.graph, graph)) try constraint_keys.append(allocator, e.key_ptr.*);
        }

        const idx_out = try allocator.alloc(std.StringHashMap(IndexInfo).KV, index_keys.items.len);
        errdefer allocator.free(idx_out);
        const con_out = try allocator.alloc(std.StringHashMap(ConstraintInfo).KV, constraint_keys.items.len);
        errdefer allocator.free(con_out);
        if (idx_out.len == 0 and con_out.len == 0) return .{ .indexes = idx_out, .constraints = con_out };

        for (index_keys.items, idx_out) |key, *slot| slot.* = self.indexes.fetchRemove(key).?;
        for (constraint_keys.items, con_out) |key, *slot| slot.* = self.constraints.fetchRemove(key).?;
        self.save() catch |err| {
            // The removals freed the slots these take back: no allocation.
            for (idx_out) |kv| self.indexes.putAssumeCapacityNoClobber(kv.key, kv.value);
            for (con_out) |kv| self.constraints.putAssumeCapacityNoClobber(kv.key, kv.value);
            return err;
        };
        return .{ .indexes = idx_out, .constraints = con_out };
    }

    /// SONNY-6720: catalog load: remove every index and constraint row whose
    /// graph is not in `existing` (the graphs the store knows, hydrated or
    /// not, plus the catalog's own graph list): the leftovers of a DROP GRAPH
    /// by a binary that did not remove them. An engine-wide row belongs to no
    /// graph and stays. One save; if it fails every row is put back and the
    /// error returned. The caller owns the rows, as for `removeGraphRows`.
    pub fn removeRowsOfMissingGraphs(self: *Catalog, allocator: std.mem.Allocator, existing: []const []const u8) !GraphRows {
        self.rwlock.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlock(std.Io.Threaded.global_single_threaded.io());

        var index_keys: std.ArrayList([]const u8) = .empty;
        defer index_keys.deinit(allocator);
        var constraint_keys: std.ArrayList([]const u8) = .empty;
        defer constraint_keys.deinit(allocator);
        var it = self.indexes.iterator();
        while (it.next()) |e| {
            if (!graphIsListed(e.value_ptr.graph, existing)) try index_keys.append(allocator, e.key_ptr.*);
        }
        var cit = self.constraints.iterator();
        while (cit.next()) |e| {
            if (!graphIsListed(e.value_ptr.graph, existing)) try constraint_keys.append(allocator, e.key_ptr.*);
        }

        const idx_out = try allocator.alloc(std.StringHashMap(IndexInfo).KV, index_keys.items.len);
        errdefer allocator.free(idx_out);
        const con_out = try allocator.alloc(std.StringHashMap(ConstraintInfo).KV, constraint_keys.items.len);
        errdefer allocator.free(con_out);
        if (idx_out.len == 0 and con_out.len == 0) return .{ .indexes = idx_out, .constraints = con_out };

        for (index_keys.items, idx_out) |key, *slot| slot.* = self.indexes.fetchRemove(key).?;
        for (constraint_keys.items, con_out) |key, *slot| slot.* = self.constraints.fetchRemove(key).?;
        self.save() catch |err| {
            for (idx_out) |kv| self.indexes.putAssumeCapacityNoClobber(kv.key, kv.value);
            for (con_out) |kv| self.constraints.putAssumeCapacityNoClobber(kv.key, kv.value);
            return err;
        };
        return .{ .indexes = idx_out, .constraints = con_out };
    }

    fn graphIsListed(graph: []const u8, existing: []const []const u8) bool {
        if (graph.len == 0) return true; // engine-wide
        for (existing) |name| {
            if (std.mem.eql(u8, name, graph)) return true;
        }
        return false;
    }

    /// Get index metadata of the default graph's catalog by label and name.
    pub fn getIndex(self: *Catalog, label: []const u8, index_name: []const u8) !?IndexInfo {
        return self.getIndexInGraph(graph_store.DEFAULT_GRAPH_NAME, label, index_name);
    }

    /// SONNY-1319: get index metadata of `graph`'s catalog (its own row, else
    /// an engine-wide one) by label and name.
    pub fn getIndexInGraph(self: *Catalog, graph: []const u8, label: []const u8, index_name: []const u8) !?IndexInfo {
        self.rwlock.lockSharedUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlockShared(std.Io.Threaded.global_single_threaded.io());
        return lookupInGraph(IndexInfo, self.allocator, &self.indexes, graph, label, index_name);
    }

    // GAP-0139: SHOW INDEXES implementation
    // CANARY: REQ=REQ-SHOW-INDEXES-001; FEATURE="SHOW INDEXES"; ASPECT=CatalogList; STATUS=TESTED; TEST=geodetestlab/specs/gap_139_show_statements.yml; OWNER=catalog; UPDATED=2026-01-13
    /// List all indexes in the catalog
    /// Returns a dynamically allocated slice of IndexInfo. Caller owns the returned slice.
    // CANARY: REQ=REQ-SONNY-6335-NO-INDEX-ON-ENCRYPTED-FIELD; FEATURE="FieldLevelEncryption"; ASPECT=IndexedFieldLookup; STATUS=TESTED; TEST=tests/test_sonny6335_fle_identity_and_indexes.zig; OWNER=security; UPDATED=2026-11-12
    /// SONNY-6335: the name (a copy in `allocator`) of an index, or an
    /// enforced UNIQUE / NODE KEY constraint, over `label`.`prop` in any
    /// graph; null when there is none. Such an index would hold the
    /// field's ciphertext (or, written elsewhere, its plaintext), so FLE
    /// refuses to encrypt the field while one exists.
    pub fn indexOrUniqueOnField(self: *Catalog, allocator: std.mem.Allocator, label: []const u8, prop: []const u8) !?[]u8 {
        self.rwlock.lockSharedUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlockShared(std.Io.Threaded.global_single_threaded.io());
        var it = self.indexes.valueIterator();
        while (it.next()) |row| {
            if (!std.mem.eql(u8, row.table_name, label)) continue;
            for (row.columns) |c| {
                if (std.mem.eql(u8, c, prop)) return try allocator.dupe(u8, row.name);
            }
        }
        var cit = self.constraints.valueIterator();
        while (cit.next()) |row| {
            if (!enforcesUnique(row.*) or !std.mem.eql(u8, row.label, label)) continue;
            for (row.properties) |c| {
                if (std.mem.eql(u8, c, prop)) return try allocator.dupe(u8, row.name);
            }
        }
        return null;
    }

    /// SONNY-6347: the names (copies in `allocator`) of the indexes, and
    /// enforced UNIQUE / NODE KEY constraints, any of whose columns
    /// `covered(label, prop)` names. `covered` runs under the catalog lock,
    /// so it must take no lock ordered before it.
    pub fn indexesOnFields(self: *Catalog, allocator: std.mem.Allocator, covered: *const fn ([]const u8, []const u8) bool) ![][]u8 {
        self.rwlock.lockSharedUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlockShared(std.Io.Threaded.global_single_threaded.io());
        var names = std.ArrayList([]u8).empty;
        errdefer {
            for (names.items) |n| allocator.free(n);
            names.deinit(allocator);
        }
        var it = self.indexes.valueIterator();
        while (it.next()) |row| {
            for (row.columns) |c| {
                if (!covered(row.table_name, c)) continue;
                try names.append(allocator, try allocator.dupe(u8, row.name));
                break;
            }
        }
        var cit = self.constraints.valueIterator();
        while (cit.next()) |row| {
            if (!enforcesUnique(row.*)) continue;
            for (row.properties) |c| {
                if (!covered(row.label, c)) continue;
                try names.append(allocator, try allocator.dupe(u8, row.name));
                break;
            }
        }
        return names.toOwnedSlice(allocator);
    }

    pub fn listAllIndexes(self: *Catalog, allocator: std.mem.Allocator) ![]IndexInfo {
        self.rwlock.lockSharedUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlockShared(std.Io.Threaded.global_single_threaded.io());

        var result = std.ArrayList(IndexInfo).empty;
        errdefer result.deinit(allocator);

        var iter = self.indexes.iterator();
        while (iter.next()) |entry| {
            try result.append(allocator, entry.value_ptr.*);
        }

        return result.toOwnedSlice(allocator);
    }

    /// SONNY-1319: the indexes of `graph`'s catalog (its own rows and the
    /// engine-wide ones). Caller owns the returned slice, not its rows.
    pub fn listIndexesForGraph(self: *Catalog, allocator: std.mem.Allocator, graph: []const u8) ![]IndexInfo {
        self.rwlock.lockSharedUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlockShared(std.Io.Threaded.global_single_threaded.io());

        var result = std.ArrayList(IndexInfo).empty;
        errdefer result.deinit(allocator);
        var iter = self.indexes.valueIterator();
        while (iter.next()) |info| {
            if (rowInGraph(info.graph, graph)) try result.append(allocator, info.*);
        }
        return result.toOwnedSlice(allocator);
    }

    // GAP-0139: SHOW SCHEMAS implementation
    // CANARY: REQ=REQ-SHOW-SCHEMAS-001; FEATURE="SHOW SCHEMAS"; ASPECT=CatalogList; STATUS=TESTED; TEST=geodetestlab/specs/gap_139_show_statements.yml; OWNER=catalog; UPDATED=2026-01-13
    /// List all schemas in the catalog
    /// Returns a dynamically allocated slice of schema names. Caller owns the returned slice.
    pub fn listAllSchemas(self: *Catalog, allocator: std.mem.Allocator) ![][]const u8 {
        self.rwlock.lockSharedUncancelable(std.Io.Threaded.global_single_threaded.io());
        defer self.rwlock.unlockShared(std.Io.Threaded.global_single_threaded.io());

        var result = std.ArrayList([]const u8).empty;
        errdefer {
            for (result.items) |name| {
                allocator.free(name);
            }
            result.deinit(allocator);
        }

        var iter = self.schemas.iterator();
        while (iter.next()) |entry| {
            const name_copy = try allocator.dupe(u8, entry.key_ptr.*);
            try result.append(allocator, name_copy);
        }

        return result.toOwnedSlice(allocator);
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

// CANARY: REQ=REQ-GRAPH-PERSIST-005; FEATURE="NamedGraphPersistence"; ASPECT=CatalogTests; STATUS=TESTED; OWNER=schema; UPDATED=2026-01-29

const testing = std.testing;

const TestCatalog = struct {
    allocator: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    data_dir: []u8,
    cat: *Catalog,

    pub fn init(allocator: std.mem.Allocator) !TestCatalog {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        const data_dir = try tmpDirRealpathAlloc(allocator, &tmp.sub_path);
        errdefer allocator.free(data_dir);

        const cat = try Catalog.init(allocator, data_dir);
        errdefer {
            cat.deinit();
            allocator.destroy(cat);
        }

        return .{
            .allocator = allocator,
            .tmp = tmp,
            .data_dir = data_dir,
            .cat = cat,
        };
    }

    pub fn deinit(self: *TestCatalog) void {
        self.cat.deinit();
        self.allocator.destroy(self.cat);
        self.allocator.free(self.data_dir);
        self.tmp.cleanup();
    }
};

test "GAP384_Catalog_init_creates_empty_catalog" {
    // Issue #384: Test that Catalog initializes with empty graphs map
    const allocator = testing.allocator;

    var ctx = try TestCatalog.init(allocator);
    defer ctx.deinit();
    const cat = ctx.cat;

    try testing.expectEqual(@as(usize, 0), cat.graphs.count());
    try testing.expectEqual(@as(usize, 0), cat.schemas.count());
    try testing.expectEqual(@as(usize, 0), cat.indexes.count());
    try testing.expectEqual(@as(usize, 0), cat.constraints.count());
}

test "GAP384_Catalog_register_graph_works" {
    // Issue #384: Test that registerGraph adds a graph to the catalog
    const allocator = testing.allocator;

    var ctx = try TestCatalog.init(allocator);
    defer ctx.deinit();
    const cat = ctx.cat;

    try cat.addGraph("test_graph");

    try testing.expectEqual(@as(usize, 1), cat.graphs.count());
    try testing.expect(cat.graphs.contains("test_graph"));
}

test "GAP384_Catalog_register_multiple_graphs" {
    // Issue #384: Test multiple graph registration
    const allocator = testing.allocator;

    var ctx = try TestCatalog.init(allocator);
    defer ctx.deinit();
    const cat = ctx.cat;

    try cat.addGraph("graph1");
    try cat.addGraph("graph2");
    try cat.addGraph("graph3");

    try testing.expectEqual(@as(usize, 3), cat.graphs.count());
    try testing.expect(cat.graphs.contains("graph1"));
    try testing.expect(cat.graphs.contains("graph2"));
    try testing.expect(cat.graphs.contains("graph3"));
}

test "GAP384_Catalog_drop_graph_works" {
    // Issue #384: Test that dropGraph removes a graph from the catalog
    const allocator = testing.allocator;

    var ctx = try TestCatalog.init(allocator);
    defer ctx.deinit();
    const cat = ctx.cat;

    try cat.addGraph("temp_graph");
    try testing.expect(cat.graphs.contains("temp_graph"));

    try cat.removeGraph("temp_graph");
    try testing.expect(!cat.graphs.contains("temp_graph"));
}

test "GAP384_Catalog_drop_nonexistent_graph_returns_false" {
    // Issue #384: Test that dropping non-existent graph returns false
    const allocator = testing.allocator;

    var ctx = try TestCatalog.init(allocator);
    defer ctx.deinit();
    const cat = ctx.cat;

    const result = cat.removeGraph("nonexistent_graph");
    try testing.expectError(error.GraphNotFound, result);
}

test "GAP384_Catalog_list_graphs_returns_all_graphs" {
    // Issue #384: Test that listGraphs returns all registered graphs
    const allocator = testing.allocator;

    var ctx = try TestCatalog.init(allocator);
    defer ctx.deinit();
    const cat = ctx.cat;

    try cat.addGraph("alpha");
    try cat.addGraph("beta");

    const graphs = try cat.listGraphs(allocator);
    defer {
        for (graphs) |name| allocator.free(name);
        allocator.free(graphs);
    }

    try testing.expectEqual(@as(usize, 2), graphs.len);
    // Note: Order may vary due to hash map iteration
}

// CANARY: REQ=REQ-AUTO-INDEX-001; FEATURE="AutoIdIndex"; ASPECT=CatalogTests; STATUS=TESTED; OWNER=schema; UPDATED=2026-02-07

test "ensureAutoIdIndex creates index" {
    const allocator = testing.allocator;

    var ctx = try TestCatalog.init(allocator);
    defer ctx.deinit();
    const cat = ctx.cat;

    try cat.ensureAutoIdIndex("Person");

    // Verify index was created
    const idx = try cat.getIndex("Person", "auto_idx_Person_id");
    try testing.expect(idx != null);
    try testing.expectEqualStrings("btree", idx.?.index_type);
    try testing.expectEqualStrings("Person", idx.?.table_name);
    try testing.expectEqual(@as(usize, 1), idx.?.columns.len);
    try testing.expectEqualStrings("id", idx.?.columns[0]);
}

test "ensureAutoIdIndex is idempotent" {
    const allocator = testing.allocator;

    var ctx = try TestCatalog.init(allocator);
    defer ctx.deinit();
    const cat = ctx.cat;

    try cat.ensureAutoIdIndex("Person");
    try cat.ensureAutoIdIndex("Person"); // Should not error or duplicate

    try testing.expectEqual(@as(usize, 1), cat.indexes.count());
}

test "isAutoIndex recognizes auto-indexes" {
    try testing.expect(isAutoIndex("auto_idx_Person_id"));
    try testing.expect(isAutoIndex("auto_idx_Company_id"));
    try testing.expect(isAutoIndex("auto_idx_KNOWS_id"));
}

test "isAutoIndex rejects regular indexes" {
    try testing.expect(!isAutoIndex("idx_Person_name"));
    try testing.expect(!isAutoIndex("auto_idx_Person_name"));
    try testing.expect(!isAutoIndex("my_index"));
    try testing.expect(!isAutoIndex(""));
}
