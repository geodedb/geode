// Bounded caches of one resident entry a shard, and a way to put every node
// a test made out of the node cache, as a graph larger than the cache or a
// restart does.

const std = @import("std");
const geode = @import("geode");
const graph_store = geode.graph_store;
const node_cache = graph_store.node_cache_mod;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const cache_vars = [_][*:0]const u8{ "GEODE_NODE_CACHE_ENTRIES", "GEODE_EDGE_CACHE_ENTRIES", "GEODE_ADJ_CACHE_ENTRIES" };
const CAP = std.fmt.comptimePrint("{d}", .{node_cache.SHARD_COUNT});

/// Before the store is made. Undo with `restoreCaches`.
pub fn boundCaches() !void {
    for (cache_vars) |name| if (setenv(name, CAP, 1) != 0) return error.SetEnvFailed;
}

pub fn restoreCaches() void {
    for (cache_vars) |name| _ = unsetenv(name);
}

/// Two nodes of each shard, in a graph of their own that no statement reads:
/// reading them takes every other node out of the cache.
pub const Filler = struct {
    ids: [node_cache.SHARD_COUNT][2]u64 = undefined,
    edge_ids: [node_cache.SHARD_COUNT][2]u64 = undefined,

    pub fn init(self: *Filler, store: *graph_store.GraphStore) !void {
        // As the server does at startup; until then the caches are unbounded.
        store.installNodeCacheHydrate();
        store.installAdjCacheHydrate();
        store.installEdgeCacheHydrate();
        store.createGraph("filler") catch |err| if (err != error.GraphAlreadyExists) return err;
        var n = [_]usize{0} ** node_cache.SHARD_COUNT;
        var left: usize = node_cache.SHARD_COUNT * 2;
        while (left > 0) {
            const id = try store.createNodeWithGraph(&.{"Filler"}, "filler");
            const shard = node_cache.shardOf(id);
            if (n[shard] == 2) continue;
            self.ids[shard][n[shard]] = id;
            n[shard] += 1;
            left -= 1;
        }
    }

    pub fn evict(self: *const Filler, store: *graph_store.GraphStore) !void {
        for (self.ids) |pair| for (pair) |id| {
            _ = try store.nodes.getOrHydratePtr(id);
        };
        var it = store.nodes.iterator();
        while (it.next()) |entry| if (!std.mem.eql(u8, entry.value_ptr.graph_name, "filler")) return error.NodeNotEvicted;
    }

    /// The same for edges, between two of the nodes. After `init`.
    pub fn initEdges(self: *Filler, store: *graph_store.GraphStore) !void {
        var n = [_]usize{0} ** node_cache.SHARD_COUNT;
        var left: usize = node_cache.SHARD_COUNT * 2;
        while (left > 0) {
            const id = try store.createEdgeWithGraph(self.ids[0][0], self.ids[0][1], "FILL", "filler");
            const shard = node_cache.shardOf(id);
            if (n[shard] == 2) continue;
            self.edge_ids[shard][n[shard]] = id;
            n[shard] += 1;
            left -= 1;
        }
    }

    pub fn evictEdges(self: *const Filler, store: *graph_store.GraphStore) !void {
        for (self.edge_ids) |pair| for (pair) |id| {
            _ = try store.getEdgeHydratedChecked(id);
        };
        var it = store.edges.iterator();
        while (it.next()) |entry| if (!std.mem.eql(u8, entry.value_ptr.graph_name, "filler")) return error.EdgeNotEvicted;
    }
};
