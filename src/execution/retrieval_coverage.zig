//! Retrieval qualification over the active graph's visible rows. Membership
//! comes from the current runtime indexes. A catalog row alone proves nothing.
// CANARY: REQ=REQ-SONNY-RETRIEVAL-READY-001; FEATURE="RetrievalReady"; ASPECT=Coverage; STATUS=TESTED; TEST=tests/test_retrieval_ready.zig; OWNER=execution; UPDATED=2026-12-30
const std = @import("std");
const Allocator = std.mem.Allocator;
const graph_store = @import("../graph_store.zig");
const values = @import("../value_types.zig");
const execution = @import("../execution.zig");
const Context = execution.ExecutionContext;
const managers = @import("../index/index_manager.zig");
const adapter = @import("../storage/fts_storage_adapter.zig");
const Scope = @import("algo_scope.zig").AlgoScope;
const reads = @import("../read_budget.zig");
const current = @import("session_graph.zig").current;
const eq = std.mem.eql;

pub const Kind = enum { fulltext, vector };
pub const State = enum { live, missing, building, changed };

pub const Selection = struct {
    name: []const u8,
    label: []const u8,
    property: []const u8,
    kind: Kind,
};

pub const Index = struct {
    selection: Selection,
    state: State = .missing,
    count: usize = 0,
    key: []const u8 = "",
    generation: ?i64 = null,
    vector_stamp: ?@import("../index/vector_generation.zig").Generation = null,
    text_stamp: ?adapter.FtsStorageAdapter.CoverageStamp = null,
    fulltext: ?adapter.FtsStorageAdapter.ReadLease = null,
    pub fn deinit(self: *Index) void {
        if (self.fulltext) |lease| lease.deinit();
        self.fulltext = null;
    }

    fn open(self: *Index, a: Allocator, ctx: Context) !void {
        const graph = current(ctx);
        const row = self.selection;
        switch (row.kind) {
            .vector => {
                const m = managers.getGlobalIndexManager() orelse return;
                self.key = try managers.runtimeKey(a, graph, row.name);
                const versions = m.vectorGenerations(self.key) catch |err| {
                    if (err == error.RebuildInProgress) self.state = .building;
                    return;
                };
                if (versions.live.entity_count != versions.live.expected_count or versions.live.state != .live) return;
                self.generation = versions.live.id;
                self.vector_stamp = versions.live;
            },
            .fulltext => {
                try @import("fts_dispatch.zig").refuseEncryptedFulltext(a, ctx, graph, row.name);
                const store = graph_store.getGlobalAdapter() orelse return;
                // Resolve the same facade as a normal full-text search. On a
                // checkpointed restart this opens the published segments.
                const facade = store.getFulltextIndexNamed(graph, row.name) orelse return;
                const fa = facade.adapter;
                if (fa.build_progress.read(row.name)) |activity| switch (activity.state) {
                    .snapshotting, .building, .swapping => {
                        self.state = .building;
                        return;
                    },
                    .failed => return,
                    .idle => {},
                };
                self.fulltext = fa.acquireReadLease(row.name) catch return;
                self.text_stamp = self.fulltext.?.coverageStamp();
            },
        }
        self.state = .live;
    }

    fn include(self: *Index, node: *const graph_store.Node) !void {
        if (self.state != .live or !hasLabel(node.labels, self.selection.label)) return;
        switch (self.selection.kind) {
            .vector => {
                const prop = node.properties.get(self.selection.property) orelse return;
                if (managers.propertyValueVectorDim(prop) == null) return;
                const m = managers.getGlobalIndexManager() orelse {
                    self.state = .changed;
                    return;
                };
                const found = m.vectorGenerationContains(self.key, self.generation.?, node.id) catch {
                    self.state = .changed;
                    return;
                };
                if (found) self.count += 1;
            },
            .fulltext => {
                if (try self.fulltext.?.containsDocument(node.id)) self.count += 1;
            },
        }
    }

    pub fn stable(self: *Index) bool {
        if (self.state != .live) return false;
        if (self.generation) |id| {
            const m = managers.getGlobalIndexManager() orelse return false;
            const versions = m.vectorGenerations(self.key) catch return false;
            return versions.live.id == id and std.meta.eql(self.vector_stamp.?, versions.live);
        }
        const lease = self.fulltext orelse return false;
        return lease.isCurrent(self.selection.name) and std.meta.eql(self.text_stamp.?, lease.coverageStamp());
    }

    // Take a fresh pin after the probe. Holding the old one while
    // resolving another facade could stall a concurrent index drop.
    pub fn verifyText(self: *Index, ctx: Context) bool {
        const store = graph_store.getGlobalAdapter() orelse return false;
        const mg = store.lookupManagedGraph(current(ctx)) catch return false;
        const fa = mg.fts_adapter orelse return false;
        self.fulltext = fa.acquireReadLease(self.selection.name) catch return false;
        return self.stable();
    }

    pub fn coverage(self: Index, n: usize) f64 {
        return if (n == 0 or self.state != .live) 0 else @as(f64, @floatFromInt(self.count)) / @as(f64, @floatFromInt(n));
    }
};

fn hasLabel(labels: []const []const u8, want: []const u8) bool {
    for (labels) |label| if (eq(u8, label, want)) return true;
    return false;
}

// Copy only a graph-matched row while holding the catalog read lock.
// When looking up by property alone, keep every covering index.
pub fn find(a: Allocator, ctx: Context, labels: []const []const u8, name: ?[]const u8, kind: ?Kind, property: ?[]const u8) ![]Index {
    const graph = current(ctx);
    var list: std.ArrayList(Index) = .empty;
    const io = std.Io.Threaded.global_single_threaded.io();
    ctx.catalog.rwlock.lockSharedUncancelable(io);
    defer ctx.catalog.rwlock.unlockShared(io);
    var it = ctx.catalog.indexes.valueIterator();
    while (it.next()) |row| {
        if (!eq(u8, row.graph, graph) or !hasLabel(labels, row.table_name)) continue;
        if (name) |want| if (!eq(u8, row.name, want)) continue;
        const k: Kind = if (std.mem.startsWith(u8, row.index_type, "fulltext")) .fulltext else if (eq(u8, row.index_type, "vector") or eq(u8, row.index_type, "vector_f32")) .vector else continue;
        if (kind) |want| if (k != want) continue;
        if (row.columns.len == 0) continue;
        if (property) |p| if (!hasLabel(row.columns, p)) continue;
        try list.append(a, .{ .selection = .{
            .name = try a.dupe(u8, row.name),
            .label = try a.dupe(u8, row.table_name),
            .property = try a.dupe(u8, property orelse row.columns[0]),
            .kind = k,
        } });
    }
    return list.toOwnedSlice(a);
}

pub const Digest = [64]u8;
fn digest(comptime domain: []const u8, ids: []const u64) Digest {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("geode.retrieval." ++ domain ++ ".v1\x00");
    var buf: [8]u8 = undefined;
    for (ids) |id| {
        std.mem.writeInt(u64, &buf, id, .big);
        hash.update(&buf);
    }
    return std.fmt.bytesToHex(hash.finalResult(), .lower);
}

pub const Snapshot = struct {
    nodes: usize,
    edges: usize,
    node_digest: Digest,
    edge_digest: Digest,
};

// The request arena owns metadata. Leases are always released by the
// caller, including on budget or cancellation errors.
pub fn scan(a: Allocator, ctx: Context, labels: []const []const u8, indexes: []Index, with_edges: bool) !Snapshot {
    const tenant = try @import("tenant_visibility.zig").resolveScope(ctx.tenant_id);
    const scope = try Scope.create(a, current(ctx), tenant);
    defer scope.destroy();
    const store = graph_store.getGlobalStore(a);
    try reads.check();
    for (indexes) |*index| try index.open(a, ctx);
    // A coverage query has one graph and one label. Copy the posting
    // under its lock, then release it before taking any node or index lock.
    // The posting supplies candidates only. Recheck graph, tenant, policy,
    // label and actual runtime membership below. Multi-label readiness
    // retains the complete graph scan and its endpoint digest.
    const single = !with_edges and labels.len == 1;
    const node_ids = if (single)
        (try store.snapshotNodesByLabel(a, scope.graph(), labels[0])) orelse try a.alloc(u64, 0)
    else
        try store.getAllNodes(a);
    defer a.free(node_ids);
    try reads.check();
    // A restored graph enumerates ids in hash order. Sort once, before
    // fetching bodies, to visit nearby ids together. Compaction below
    // preserves this order for the digest and the endpoint checks.
    std.mem.sort(u64, node_ids, {}, std.sort.asc(u64));
    // The graph and tenant tag are always required. A policy can use
    // any field. Without one, text membership uses only the node id,
    // while vector membership also needs the indexed property.
    const fields: graph_store.GraphStore.ProbeFields = if (!single or scope.hop.rls_may_deny or indexes.len > 1)
        .all
    else if (indexes.len == 1 and indexes[0].selection.kind == .vector)
        .{ .property = indexes[0].selection.property }
    else
        .metadata;
    var row = std.heap.ArenaAllocator.init(a);
    defer row.deinit();
    var n: usize = 0;
    for (node_ids, 0..) |id, processed| {
        try reads.check();
        if (processed != 0 and processed % 256 == 0) reads.completedBatch();
        defer {
            // The visibility verdict cache stores ids, but its predicate
            // row borrows property keys and values from this snapshot.
            scope.rls_row.clearRetainingCapacity();
            _ = row.reset(.retain_capacity);
        }
        if (processed != 0 and node_ids[processed - 1] == id) continue;
        const node = try store.snapshotProbeFields(&row, id, fields) orelse continue;
        if (!scope.nodeVisible(&node)) continue;
        for (labels) |label| {
            if (hasLabel(node.labels, label)) break;
        } else continue;
        node_ids[n] = id;
        n += 1;
        for (indexes) |*index| try index.include(&node);
    }
    const nodes = node_ids[0..n];
    const edge_ids = if (with_edges) try store.allEdgeIds(a) else try a.alloc(u64, 0);
    defer a.free(edge_ids);
    try reads.check();
    var e: usize = 0;
    for (edge_ids, 0..) |id, processed| {
        try reads.check();
        if (processed != 0 and processed % 256 == 0) reads.completedBatch();
        const edge = try store.getEdgeHydratedChecked(id) orelse continue;
        if (!contains(nodes, edge.from_id) or !contains(nodes, edge.to_id)) continue;
        if (!scope.edgeTraversable(store, edge)) continue;
        edge_ids[e] = id;
        e += 1;
    }
    const edges = edge_ids[0..e];
    std.mem.sort(u64, edges, {}, std.sort.asc(u64));
    for (indexes) |*index| if (index.state == .live and !index.stable()) {
        index.state = .changed;
    };
    try reads.check();
    return .{ .nodes = n, .edges = e, .node_digest = digest("nodes", nodes), .edge_digest = digest("edges", edges) };
}

pub fn contains(sorted: []const u64, id: u64) bool {
    var lo: usize = 0;
    var hi = sorted.len;
    while (lo < hi) {
        const i = lo + (hi - lo) / 2;
        if (sorted[i] == id) return true;
        if (sorted[i] < id) lo = i + 1 else hi = i;
    }
    return false;
}
