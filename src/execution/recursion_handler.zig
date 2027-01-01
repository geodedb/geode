/// Recursion and Path Traversal Handler
///
/// This module provides graph traversal algorithms including BFS, DFS, and Dijkstra's
/// shortest path. It handles recursion depth tracking and path building for complex
/// graph queries.
///
/// Extracted as part of Phase 2, M2.1 of the modularization effort.
const std = @import("std");
const ast = @import("../gql/ast.zig");
const eval = @import("../eval.zig");
const graph_store = @import("../graph_store.zig");
const value_types = @import("../value_types.zig");
const decimal128 = @import("../types/decimal128.zig");
const read_budget = @import("../read_budget.zig");

threadlocal var traversal_deadline_ns: ?i128 = null;

fn traversalNow() i128 {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toNanoseconds();
}

/// Scoped per-call deadline; nested calls cannot extend an enclosing deadline.
pub fn installTraversalDeadline(max_time_ms: ?u32) ?i128 {
    const previous = traversal_deadline_ns;
    if (max_time_ms) |ms| {
        const deadline = traversalNow() + @as(i128, ms) * std.time.ns_per_ms;
        traversal_deadline_ns = if (previous) |outer| @min(outer, deadline) else deadline;
    }
    return previous;
}

pub fn restoreTraversalDeadline(previous: ?i128) void {
    traversal_deadline_ns = previous;
}

fn checkTraversalCancelled() !void {
    if (traversal_deadline_ns) |deadline| {
        if (traversalNow() >= deadline) return error.TraversalTimeLimitExceeded;
    }
    try read_budget.check();
    // A standalone CALL need not have a MATCH read-budget scope installed.
    if (read_budget.streamCancelSource()) |flag| {
        if (flag.load(.acquire)) return error.ReadQueryCancelled;
    }
    if (read_budget.watchdogCancelSource()) |flag| {
        if (flag.load(.acquire)) return error.ReadQueryCancelled;
    }
}

// Import from parent execution module
const execution = @import("../execution.zig");
const ExecutionResult = execution.ExecutionResult;

// SONNY-1318 (GEO-UP-005): the shared, hierarchy-aware tenant visibility
// predicate — the SAME one `match_operations.zig` applies to a MATCH read.
// Before this, BFS/DFS/Dijkstra walked raw adjacency with no tenant term at
// all, so `CALL algo.bfs.stream(<A node>)` happily crossed into another
// tenant's subgraph.
const tenant_visibility = @import("tenant_visibility.zig");

// SONNY-2685: BFS, DFS and Dijkstra take the call's `AlgoScope` (the
// session's graph, tenant scope and RLS policies) in place of the bare tenant
// scope: a node or edge the session cannot see is neither visited nor used,
// so it changes no path or distance. See `algo_scope.zig`.
const AlgoScope = @import("algo_scope.zig").AlgoScope;

// Local type aliases
const Value = value_types.Value;

// CANARY: REQ=REQ-EXEC-REFACTOR-006; FEATURE="ExecutionRefactoring"; ASPECT=RECURSION_HANDLER; STATUS=EXEMPT; OWNER=refactor; UPDATED=2025-11-12

/// Recursively build member path from AST expression
/// Handles expressions like `a.b.c` and converts them to string representations
pub fn buildMemberPath(allocator: std.mem.Allocator, expr: *ast.Expr, result: *std.ArrayList(u8)) !void {
    switch (expr.*) {
        .Member => |member| {
            // Recursively build the target path first
            try buildMemberPath(allocator, member.target, result);
            // Add dot separator
            try result.append(allocator, '.');
            // Add this field name
            try result.appendSlice(allocator, member.field);
        },
        .Ident => |ident| {
            // Base case: identifier
            try result.appendSlice(allocator, ident.orig);
        },
        else => {
            // Unknown expression type
            try result.appendSlice(allocator, "unknown");
        },
    }
}

pub const TraversalDirection = enum { Both, Outgoing, Incoming };

// CANARY: REQ=REQ-SONNY-635; FEATURE="Bounded traversal"; ASPECT=VisiblePaths; STATUS=TESTED; TEST=tests/test_gap0883_algo_procedures.zig; OWNER=graph; UPDATED=2026-12-30
// Each visit keeps an index into the same append-only array. Scheduling a
// hop costs one entry even for deep paths. Only the result owns full paths.
const Visit = struct {
    node: u64,
    parent: ?usize = null,
    edge: u64 = 0,
    depth: u32 = 0,
    cost: f64 = 0,

    fn key(self: Visit, bounded: bool) u128 {
        // A shorter, more costly prefix can still reach the destination when
        // a cheaper prefix has exhausted the hop budget.
        return @as(u128, self.node) | (if (bounded) @as(u128, self.depth) << 64 else 0);
    }
};

const Hop = struct {
    node: u64,
    edge: u64,
    weight: f64,

    fn compare(breadth: bool, left: Hop, right: Hop) std.math.Order {
        const order = if (left.node != right.node) std.math.order(left.node, right.node) else std.math.order(left.edge, right.edge);
        return if (breadth) order else order.invert();
    }
};

fn rawWeight(edge: graph_store.Edge, property: []const u8) !f64 {
    const stored = edge.properties.get(property) orelse return 1.0;
    const weight: f64 = switch (stored) {
        .Int => |value| @floatFromInt(value),
        .Float => |value| value,
        .Decimal => |d| @as(f64, @floatFromInt(d.coeff)) / std.math.pow(f64, 10.0, @floatFromInt(d.scale)),
        else => return error.InvalidArgument,
    };
    if (!std.math.isFinite(weight) or weight < 0) return error.InvalidArgument;
    return weight;
}

const Search = struct {
    allocator: std.mem.Allocator,
    store: *graph_store.GraphStore,
    scope: *AlgoScope,
    direction: TraversalDirection,
    max_depth: ?u32,
    max_nodes: ?u32,
    max_neighbors: ?u32,
    weight_property: ?[]const u8 = null,
    visits: std.ArrayList(Visit) = .empty,

    fn deinit(self: *Search) void {
        self.visits.deinit(self.allocator);
    }

    fn schedule(self: *Search, visit: Visit) !usize {
        if (self.max_nodes) |limit| {
            if (self.visits.items.len >= limit) return error.TraversalNodeLimitExceeded;
        }
        const index = self.visits.items.len;
        try self.visits.append(self.allocator, visit);
        return index;
    }

    fn contains(self: *const Search, at: usize, node: u64) !bool {
        var cursor: ?usize = at;
        while (cursor) |index| {
            try checkTraversalCancelled();
            const visit = self.visits.items[index];
            if (visit.node == node) return true;
            cursor = visit.parent;
        }
        return false;
    }

    // Load a direction only when the caller needs its next eligible hop.
    // In particular, a small node budget must not allocate one entry per
    // outgoing edge of a hub before it can stop the search.
    const Hops = struct {
        search: *Search,
        at: usize,
        simple: bool,
        edges: []const u64 = &.{},
        phase: enum { initial, outgoing, incoming } = .initial,
        accepted: usize = 0,

        fn next(it: *Hops) !?Hop {
            const search = it.search;
            const current = search.visits.items[it.at];
            if (search.max_depth) |limit| {
                if (current.depth >= limit) return null;
            }

            while (true) {
                try checkTraversalCancelled();
                if (it.edges.len == 0) {
                    if (it.phase == .initial and search.direction != .Incoming) {
                        it.phase = .outgoing;
                        it.edges = try search.store.getOutgoingEdgeIdsOrError(current.node) orelse &.{};
                    } else if (it.phase != .incoming and search.direction != .Outgoing) {
                        it.phase = .incoming;
                        it.edges = try search.store.getIncomingEdgeIdsOrError(current.node) orelse &.{};
                    } else return null;
                    continue;
                }
                const id = it.edges[0];
                it.edges = it.edges[1..];
                // A different path may hydrate an edge and resize this
                // shard while we check the endpoints and read the weight.
                // Keep the value, never an address into the shard.
                const edge = (try search.store.getEdgeHydratedChecked(id)) orelse continue;
                const target = if (it.phase == .outgoing) edge.to_id else edge.from_id;
                // A loop appears in both adjacency lists. Count its id once.
                if (it.phase == .incoming and search.direction == .Both and target == current.node) continue;
                if (!search.scope.edgeTraversable(search.store, edge)) continue;
                if (it.simple and try search.contains(it.at, target)) continue;
                if (search.max_neighbors) |limit| {
                    if (it.accepted >= limit) return error.TraversalHubLimitExceeded;
                }
                it.accepted += 1;
                const weight = if (search.weight_property) |prop| try rawWeight(edge, prop) else 1.0;
                return .{ .node = target, .edge = id, .weight = weight };
            }
        }
    };

    fn makeRow(self: *const Search, at: usize, width: usize) ![]Value {
        const weighted = self.weight_property != null;
        const with_edges = width == (if (weighted) @as(usize, 3) else 2);
        const terminal = self.visits.items[at];
        const row = try self.allocator.alloc(Value, width);
        errdefer self.allocator.free(row);
        const nodes = try self.allocator.alloc(Value, @as(usize, terminal.depth) + 1);
        errdefer self.allocator.free(nodes);
        const edges = try self.allocator.alloc(Value, if (with_edges) terminal.depth else 0);
        errdefer self.allocator.free(edges);
        var cursor: ?usize = at;
        while (cursor) |index| {
            try checkTraversalCancelled();
            const visit = self.visits.items[index];
            nodes[visit.depth] = .{ .Int = std.math.cast(i64, visit.node) orelse return error.NumericOverflow };
            if (with_edges and visit.depth != 0) {
                edges[visit.depth - 1] = .{ .Int = std.math.cast(i64, visit.edge) orelse return error.NumericOverflow };
            }
            cursor = visit.parent;
        }
        row[0] = .{ .List = nodes };
        if (weighted) {
            const coeff = try decimal128.checkedScaledCoeff(terminal.cost, 100.0);
            row[1] = .{ .Decimal = .{ .coeff = coeff, .scale = 2 } };
        }
        if (with_edges) row[width - 1] = .{ .List = edges };
        return row;
    }

    fn result(self: *const Search, columns: [][]const u8, terminals: []const usize) !ExecutionResult {
        const rows = try self.allocator.alloc([]Value, terminals.len);
        var ready: usize = 0;
        errdefer {
            for (rows[0..ready]) |row| {
                for (row) |value| {
                    if (value == .List) self.allocator.free(value.List);
                }
                self.allocator.free(row);
            }
            self.allocator.free(rows);
        }
        for (terminals, 0..) |at, i| {
            rows[i] = try self.makeRow(at, columns.len);
            ready += 1;
        }
        try checkTraversalCancelled();
        return .{ .columns = columns, .rows = rows, .flags = .empty, .owns_value_memory = true };
    }

    fn walk(self: *Search, start: u64, columns: [][]const u8, simple: bool, comptime breadth: bool) !ExecutionResult {
        try checkTraversalCancelled();
        if (!self.scope.nodeIdVisible(self.store, start)) return self.result(columns, &.{});
        var order: std.ArrayList(usize) = .empty;
        defer order.deinit(self.allocator);
        var pending: std.ArrayList(usize) = .empty;
        defer pending.deinit(self.allocator);
        try pending.append(self.allocator, try self.schedule(.{ .node = start }));
        var siblings = std.PriorityQueue(Hop, bool, Hop.compare).initContext(breadth);
        defer siblings.deinit(self.allocator);
        var head: usize = 0;
        while (pending.items.len > head) {
            try checkTraversalCancelled();
            const at = if (breadth) blk: {
                defer head += 1;
                break :blk pending.items[head];
            } else pending.pop().?;
            try order.append(self.allocator, at);
            const parent = self.visits.items[at];
            // DFS pushes the highest id first. Keep cancellation checks
            // between individual heap operations even for large hubs.
            var hops: Hops = .{ .search = self, .at = at, .simple = simple };
            while (try hops.next()) |hop| {
                if (self.max_nodes) |limit| {
                    if (siblings.count() >= limit - self.visits.items.len) return error.TraversalNodeLimitExceeded;
                }
                try siblings.push(self.allocator, hop);
            }
            while (siblings.pop()) |hop| {
                try checkTraversalCancelled();
                const index = try self.schedule(.{
                    .node = hop.node,
                    .parent = at,
                    .edge = hop.edge,
                    .depth = parent.depth + 1,
                });
                try pending.append(self.allocator, index);
            }
        }
        return self.result(columns, order.items);
    }

    const FrontierEntry = struct {
        index: usize,
        cost: f64,
        node: u64,

        fn compare(_: void, lhs: FrontierEntry, rhs: FrontierEntry) std.math.Order {
            if (lhs.cost != rhs.cost) return std.math.order(lhs.cost, rhs.cost);
            if (lhs.node != rhs.node) return std.math.order(lhs.node, rhs.node);
            return std.math.order(lhs.index, rhs.index);
        }
    };

    fn shortest(self: *Search, start: u64, end: u64, columns: [][]const u8, max_cost: ?f64) !ExecutionResult {
        try checkTraversalCancelled();
        if (!self.scope.nodeIdVisible(self.store, start) or !self.scope.nodeIdVisible(self.store, end))
            return self.result(columns, &.{});
        const bounded = self.max_depth != null;
        var distances = std.AutoHashMap(u128, usize).init(self.allocator);
        defer distances.deinit();
        var queue: std.PriorityQueue(FrontierEntry, void, FrontierEntry.compare) = .empty;
        defer queue.deinit(self.allocator);
        const first = try self.schedule(.{ .node = start });
        try queue.push(self.allocator, .{ .index = first, .cost = 0, .node = start });
        try distances.put(start, first);
        while (queue.pop()) |entry| {
            try checkTraversalCancelled();
            const current = self.visits.items[entry.index];
            if (entry.index != distances.get(current.key(bounded)).?) continue;
            if (current.node == end) return self.result(columns, &.{entry.index});

            // Nonnegative weights cannot improve a path by revisiting an
            // ancestor. With a depth bound such cycles would otherwise enter
            // the queue as separate, progressively deeper prefixes.
            // Keep the distance map pointed at the best visit for each
            // destination. Coalesce parallel edges before queueing so that
            // improving a candidate here spends only one slot. Visits from
            // earlier expansions are immutable, even if a cheaper path wins.
            const first_new = self.visits.items.len;
            var hops: Hops = .{ .search = self, .at = entry.index, .simple = bounded };
            while (try hops.next()) |hop| {
                const cost = current.cost + hop.weight;
                if (!std.math.isFinite(cost)) return error.InvalidArgument;
                if (max_cost) |limit| {
                    if (cost > limit) continue;
                }
                const next: Visit = .{
                    .node = hop.node,
                    .parent = entry.index,
                    .edge = hop.edge,
                    .cost = cost,
                    .depth = std.math.add(u32, current.depth, 1) catch return error.InvalidTraversalDepth,
                };
                const key = next.key(bounded);
                if (distances.get(key)) |index| {
                    const best = &self.visits.items[index];
                    if (index >= first_new) {
                        if (cost < best.cost or (cost == best.cost and hop.edge < best.edge))
                            best.* = next;
                        continue;
                    }
                    if (cost >= best.cost) continue;
                }
                try distances.put(key, try self.schedule(next));
            }
            for (self.visits.items[first_new..], first_new..) |candidate, index| {
                try checkTraversalCancelled();
                try queue.push(self.allocator, .{ .index = index, .cost = candidate.cost, .node = candidate.node });
            }
        }
        return self.result(columns, &.{});
    }
};

/// Breadth-first path traversal. Scope is mandatory for every entry point.
pub fn executeBFS(allocator: std.mem.Allocator, store: *graph_store.GraphStore, columns: [][]const u8, start_node_id: u64, max_depth: u32, scope: *AlgoScope) !ExecutionResult {
    return executeBFSDirected(allocator, store, columns, start_node_id, max_depth, scope, .Both, null, false, null);
}

pub fn executeBFSDirected(allocator: std.mem.Allocator, store: *graph_store.GraphStore, columns: [][]const u8, start_node_id: u64, max_depth: u32, scope: *AlgoScope, direction: TraversalDirection, max_nodes: ?u32, simple_paths: bool, max_neighbors: ?u32) !ExecutionResult {
    var search: Search = .{
        .allocator = allocator,
        .store = store,
        .scope = scope,
        .direction = direction,
        .max_depth = max_depth,
        .max_nodes = max_nodes,
        .max_neighbors = max_neighbors,
    };
    defer search.deinit();
    return search.walk(start_node_id, columns, simple_paths, true);
}

/// Depth-first path traversal. Scope is mandatory for every entry point.
pub fn executeDFS(allocator: std.mem.Allocator, store: *graph_store.GraphStore, columns: [][]const u8, start_node_id: u64, max_depth: u32, scope: *AlgoScope) !ExecutionResult {
    return executeDFSDirected(allocator, store, columns, start_node_id, max_depth, scope, .Both, null, false, null);
}

pub fn executeDFSDirected(allocator: std.mem.Allocator, store: *graph_store.GraphStore, columns: [][]const u8, start_node_id: u64, max_depth: u32, scope: *AlgoScope, direction: TraversalDirection, max_nodes: ?u32, simple_paths: bool, max_neighbors: ?u32) !ExecutionResult {
    var search: Search = .{
        .allocator = allocator,
        .store = store,
        .scope = scope,
        .direction = direction,
        .max_depth = max_depth,
        .max_nodes = max_nodes,
        .max_neighbors = max_neighbors,
    };
    defer search.deinit();
    return search.walk(start_node_id, columns, simple_paths, false);
}

/// Shortest visible path with nonnegative edge weights. Scope is mandatory for every entry point.
pub fn executeDijkstra(allocator: std.mem.Allocator, store: *graph_store.GraphStore, columns: [][]const u8, start_id: u64, end_id: u64, weight_property: []const u8, scope: *AlgoScope) !ExecutionResult {
    return executeDijkstraDirected(allocator, store, columns, start_id, end_id, weight_property, scope, .Both, null, null, null, null);
}

pub fn executeDijkstraDirected(allocator: std.mem.Allocator, store: *graph_store.GraphStore, columns: [][]const u8, start_id: u64, end_id: u64, weight_property: []const u8, scope: *AlgoScope, direction: TraversalDirection, max_nodes: ?u32, max_cost: ?f64, max_depth: ?u32, max_neighbors: ?u32) !ExecutionResult {
    var search: Search = .{
        .allocator = allocator,
        .store = store,
        .scope = scope,
        .direction = direction,
        .max_depth = max_depth,
        .max_nodes = max_nodes,
        .max_neighbors = max_neighbors,
        .weight_property = weight_property,
    };
    defer search.deinit();
    return search.shortest(start_id, end_id, columns, max_cost);
}

/// The standalone lookup keeps its historical unit weight when absent.
/// Traversal itself only considers edges actually returned by adjacency.
pub fn getEdgeWeight(store: *graph_store.GraphStore, from_id: u64, to_id: u64, weight_prop: []const u8, scope: *AlgoScope) !f64 {
    var best: ?f64 = null;
    inline for (.{ true, false }) |outgoing| {
        const ids = if (outgoing) try store.getOutgoingEdgeIdsOrError(from_id) else try store.getIncomingEdgeIdsOrError(from_id);
        if (ids) |edges| for (edges) |id| {
            try checkTraversalCancelled();
            const edge = (try store.getEdgeHydratedChecked(id)) orelse continue;
            const next = if (outgoing) edge.to_id else edge.from_id;
            if (next != to_id or !scope.edgeTraversable(store, edge)) continue;
            const weight = try rawWeight(edge, weight_prop);
            if (best == null or weight < best.?) best = weight;
        };
    }
    return best orelse 1.0;
}

// =============================================================================
// Tests
// =============================================================================

test "buildMemberPath - simple identifier" {
    const testing = std.testing;

    var ident_expr = ast.Expr{ .Ident = .{ .orig = "foo", .cnf = "FOO" } };
    var result = try std.ArrayList(u8).initCapacity(testing.allocator, 0);
    defer result.deinit(testing.allocator);

    try buildMemberPath(testing.allocator, &ident_expr, &result);

    try testing.expect(std.mem.eql(u8, result.items, "foo"));
}

test "buildMemberPath - member expression" {
    const testing = std.testing;

    var ident_expr = ast.Expr{ .Ident = .{ .orig = "a", .cnf = "A" } };
    var member_expr = ast.Expr{ .Member = .{ .target = &ident_expr, .field = "b" } };

    var result = try std.ArrayList(u8).initCapacity(testing.allocator, 0);
    defer result.deinit(testing.allocator);

    try buildMemberPath(testing.allocator, &member_expr, &result);

    try testing.expect(std.mem.eql(u8, result.items, "a.b"));
}

test "getEdgeWeight - default weight" {
    const testing = std.testing;

    var store = try graph_store.GraphStore.init(testing.allocator);
    defer store.deinit();

    const scope = try AlgoScope.create(testing.allocator, graph_store.DEFAULT_GRAPH_NAME, null);
    defer scope.destroy();
    const weight = try getEdgeWeight(&store, 1, 2, "weight", scope);
    try testing.expectEqual(@as(f64, 1.0), weight);
}

test "BFS - single node" {
    const testing = std.testing;

    var store = try graph_store.GraphStore.init(testing.allocator);
    defer store.deinit();

    // Add single node
    _ = try store.createNode(&[_][]const u8{});

    const columns = &[_][]const u8{"path"};
    const scope = try AlgoScope.create(testing.allocator, graph_store.DEFAULT_GRAPH_NAME, null);
    defer scope.destroy();
    var result = try executeBFS(testing.allocator, &store, @as([][]const u8, @constCast(columns)), 1, 0, scope);
    defer {
        for (result.rows) |row| {
            for (row) |val| {
                if (val == .List) {
                    testing.allocator.free(val.List);
                }
            }
            testing.allocator.free(row);
        }
        testing.allocator.free(result.rows);
        result.flags.deinit(testing.allocator);
    }

    try testing.expectEqual(@as(usize, 1), result.rows.len);
}

test "DFS - single node" {
    const testing = std.testing;

    var store = try graph_store.GraphStore.init(testing.allocator);
    defer store.deinit();

    // Add single node
    _ = try store.createNode(&[_][]const u8{});

    const columns = &[_][]const u8{"path"};
    const scope = try AlgoScope.create(testing.allocator, graph_store.DEFAULT_GRAPH_NAME, null);
    defer scope.destroy();
    var result = try executeDFS(testing.allocator, &store, @as([][]const u8, @constCast(columns)), 1, 0, scope);
    defer {
        for (result.rows) |row| {
            for (row) |val| {
                if (val == .List) {
                    testing.allocator.free(val.List);
                }
            }
            testing.allocator.free(row);
        }
        testing.allocator.free(result.rows);
        result.flags.deinit(testing.allocator);
    }

    try testing.expectEqual(@as(usize, 1), result.rows.len);
}

test "Dijkstra - no path" {
    const testing = std.testing;

    var store = try graph_store.GraphStore.init(testing.allocator);
    defer store.deinit();

    // Add two disconnected nodes
    const n1 = try store.createNode(&[_][]const u8{});
    const n2 = try store.createNode(&[_][]const u8{});
    _ = n1;
    _ = n2;

    const columns = &[_][]const u8{ "path", "distance" };
    const scope = try AlgoScope.create(testing.allocator, graph_store.DEFAULT_GRAPH_NAME, null);
    defer scope.destroy();
    var result = try executeDijkstra(testing.allocator, &store, @as([][]const u8, @constCast(columns)), 1, 2, "weight", scope); // start_id=1 end_id=2 OK
    defer {
        for (result.rows) |row| {
            testing.allocator.free(row);
        }
        testing.allocator.free(result.rows);
        result.flags.deinit(testing.allocator);
    }

    try testing.expectEqual(@as(usize, 0), result.rows.len);
}
