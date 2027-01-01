/// Algorithm Dispatch Module
///
/// Handles routing for all `algo.*` procedure calls including centrality
/// algorithms, community detection, graph statistics, traversals (BFS/DFS/Dijkstra).
///
/// Extracted from procedure_registry.zig as part of the procedure dispatch refactoring.
const std = @import("std");
const ast = @import("../gql/ast.zig");
const graph_store = @import("../graph_store.zig");
const value_types = @import("../value_types.zig");

const execution = @import("../execution.zig");
const execution_helpers = @import("execution_helpers.zig");
const traversal = @import("recursion_handler.zig");
const filterYieldColumns = execution_helpers.filterYieldColumns;
const extractMapParameter = execution_helpers.extractMapParameter;
const extractU32FromMap = execution_helpers.extractU32FromMap;
const ExecutionResult = execution.ExecutionResult;
const ExecutionContext = execution.ExecutionContext;

const Value = value_types.Value;

// SONNY-1318 (GEO-UP-005): the session's tenant scope is resolved ONCE per
// procedure invocation here (`execute` below) and threaded into every handler
// as an explicit parameter. Before this, not one of the `algo.*` procedures
// read `context.tenant_id` at all, so a tenant could traverse into and score
// another tenant's nodes through a `CALL` even though the equivalent `MATCH`
// read is filtered (`match_operations.passesTenantFilterSlice`).
//
// `resolveTenantFilter` is the SAME decision the executor's read paths make:
// a concrete scope yields that tenant id; an unscoped/"default" session yields
// `null` (all tenants, legacy behaviour) in a non-strict deployment and
// `error.TenantScopeRequired` (42501) under strict tenancy. The error
// PROPAGATES out of `execute`, so an unscoped strict session is refused rather
// than silently widened.
// Review R3: the shared visibility module re-exports this decision as
// `resolveScope`, so the algo dispatcher imports THAT rather than `tenancy`
// directly — one module, one name, for both the scope decision and the
// per-row/edge predicates the handlers thread it into.
const tenant_visibility = @import("tenant_visibility.zig");

// CANARY: REQ=REQ-SONNY-2685-ALGO-ROW-VISIBILITY; FEATURE="GraphProcedureRowVisibility"; ASPECT=DispatchScope; STATUS=TESTED; TEST=tests/test_sonny2685_algo_rls.zig; OWNER=security; UPDATED=2026-09-26
// SONNY-2685: the procedures applied the tenant scope but not the session's
// RLS policies or its graph. `execute` now builds one `AlgoScope` per call,
// before any graph data is touched, and every handler takes it.
const AlgoScope = @import("algo_scope.zig").AlgoScope;

// ---------------------------------------------------------------------------
// StaticStringMap dispatch table — O(1) lookup replaces sequential if-else chain.
// Each procedure name (including aliases) maps to a handler with a uniform
// signature.  Unused parameters are discarded inside each handler.
// ---------------------------------------------------------------------------
const AlgoHandler = *const fn (
    std.mem.Allocator,
    *graph_store.GraphStore,
    ast.CallProcedure,
    ExecutionContext,
    /// SONNY-1318 / SONNY-2685: the call's scope: the session's graph, its
    /// RESOLVED tenant scope and its RLS policies. A required parameter, not
    /// an ambient lookup, so a handler added later that forgets it is a
    /// compile error and not a silent leak.
    *AlgoScope,
) anyerror!ExecutionResult;

const dispatch_table = std.StaticStringMap(AlgoHandler).initComptime(.{
    // ==================== Centrality Algorithms ====================
    // NOTE: procedure names are normalized to lowercase by extractNormalizedProcName
    // (ISO/IEC 39075:2024 RQ-0022), so all keys here MUST be lowercase.
    .{ "algo.degree.stream", handleDegree },
    .{ "algo.degreecentrality.stream", handleDegree },
    .{ "degree", handleDegree },
    .{ "algo.betweenness.stream", handleBetweenness },
    .{ "algo.betweennesscentrality.stream", handleBetweenness },
    .{ "betweenness", handleBetweenness },
    .{ "algo.closeness.stream", handleCloseness },
    .{ "algo.closenesscentrality.stream", handleCloseness },
    .{ "closeness", handleCloseness },
    .{ "algo.eigenvector.stream", handleEigenvector },
    .{ "eigenvector", handleEigenvector },
    .{ "algo.pagerank.stream", handlePageRank },
    .{ "pagerank", handlePageRank },
    .{ "algo.louvain.stream", handleLouvain },
    .{ "louvain", handleLouvain },
    .{ "algo.labelpropagation.stream", handleLabelPropagation },
    .{ "labelpropagation", handleLabelPropagation },
    .{ "algo.unionfind.stream", handleUnionFind },
    .{ "unionfind", handleUnionFind },
    .{ "algo.scc.stream", handleSCC },
    .{ "scc", handleSCC },
    // CANARY: REQ=REQ-GQL-068; FEATURE="ExposedAlgorithms"; ASPECT=Centrality; STATUS=TESTED; TEST=tests/test_sonny2685_algo_rls.zig; OWNER=graph; UPDATED=2026-11-12
    .{ "algo.harmonic.stream", handleHarmonic },
    .{ "harmonic", handleHarmonic },
    .{ "algo.bridgeleverage.stream", handleBridgeLeverage },
    .{ "bridgeleverage", handleBridgeLeverage },
    .{ "algo.greycardinal.stream", handleGreyCardinal },
    .{ "greycardinal", handleGreyCardinal },
    .{ "algo.leiden.stream", handleLeiden },
    .{ "leiden", handleLeiden },
    .{ "algo.articulationpoints.stream", handleArticulationPoints },
    .{ "articulationpoints", handleArticulationPoints },
    .{ "algo.bridges.stream", handleBridges },
    .{ "bridges", handleBridges },
    .{ "algo.biconnectedcomponents.stream", handleBiconnected },
    .{ "biconnected", handleBiconnected },
    .{ "biconnectedcomponents", handleBiconnected },
    // ==================== Graph Statistics ====================
    // CANARY: REQ=REQ-GQL-GRAPH-STATS-001; FEATURE="GraphStatistics"; ASPECT=CallProcedure; STATUS=TESTED; TEST="GAP-0514 P3: graph statistics procedures return real values through CALL"; OWNER=execution; UPDATED=2026-06-11
    // CANARY: REQ=REQ-FN-DISPATCH-PARITY; FEATURE="GraphStatistics"; ASPECT=StreamAliasParity; STATUS=TESTED; TEST=tests/test_fn_dispatch_parity.zig; OWNER=execution; UPDATED=2026-08-25
    // FN-DISPATCH-PARITY: src/gql/language_metadata.zig advertises the `.stream` spelling
    // (and a bare alias) for every one of these, but only the bare `algo.<name>`
    // key was registered — so the exact names SHOW PROCEDURES prints, and the
    // exact `example` strings in the metadata, all raised UnknownProcedure.
    // Aliasing is the cheap half of the fix; the sweep test walks
    // language_metadata.procedures and CALLs every advertised name + alias.
    .{ "algo.graphdensity", handleGraphDensity },
    .{ "algo.graphdensity.stream", handleGraphDensity },
    .{ "graphdensity", handleGraphDensity },
    .{ "algo.density", handleGraphDensity },
    .{ "algo.graphdiameter", handleGraphDiameter },
    .{ "algo.graphdiameter.stream", handleGraphDiameter },
    .{ "graphdiameter", handleGraphDiameter },
    .{ "algo.diameter", handleGraphDiameter },
    .{ "algo.meandistance", handleMeanDistance },
    .{ "algo.meandistance.stream", handleMeanDistance },
    .{ "meandistance", handleMeanDistance },
    .{ "algo.globalclustering", handleGlobalClustering },
    .{ "algo.globalclustering.stream", handleGlobalClustering },
    .{ "globalclustering", handleGlobalClustering },
    .{ "algo.globalclusteringcoefficient", handleGlobalClustering },
    .{ "algo.katz.stream", handleKatz },
    .{ "katz", handleKatz },
    .{ "algo.katzcentrality.stream", handleKatz },
    .{ "algo.hits.stream", handleHITS },
    .{ "hits", handleHITS },
    .{ "algo.trianglecount", handleTriangleCount },
    .{ "algo.trianglecounting", handleTriangleCount },
    .{ "algo.trianglecounting.stream", handleTriangleCount },
    .{ "trianglecounting", handleTriangleCount },
    .{ "algo.localclustering", handleLocalClustering },
    .{ "algo.localclustering.stream", handleLocalClustering },
    .{ "localclustering", handleLocalClustering },
    .{ "algo.localclusteringcoefficient", handleLocalClustering },
    .{ "algo.kcore.stream", handleKCore },
    .{ "kcore", handleKCore },
    .{ "algo.kshell.stream", handleKShell },
    .{ "kshell", handleKShell },
    // ==================== Traversal Algorithms ====================
    .{ "algo.bfs.stream", handleBFS },
    .{ "bfs", handleBFS },
    .{ "algo.dfs.stream", handleDFS },
    .{ "dfs", handleDFS },
    .{ "algo.dijkstra.stream", handleDijkstra },
    .{ "algo.shortestpath.dijkstra", handleDijkstra },
    .{ "dijkstra", handleDijkstra },
});

/// Execute an algo.* procedure. Returns null if the procedure name is not recognized
/// by this dispatcher (caller should fall through to other dispatchers).
pub fn execute(
    allocator: std.mem.Allocator,
    proc_name: []const u8,
    store: *graph_store.GraphStore,
    call_stmt: ast.CallProcedure,
    context: ExecutionContext,
) !?ExecutionResult {
    if (dispatch_table.get(proc_name)) |handler| {
        // SONNY-1318: resolve ONCE, here, before any graph data is touched.
        // Under strict tenancy with no scope this raises
        // `error.TenantScopeRequired` and the procedure never runs.
        // Review R3: name the decision through `tenant_visibility.resolveScope`,
        // the single alias the shared visibility module exports, so "the one
        // name every call site uses" is true rather than aspirational (it is a
        // thin `tenancy.resolveTenantFilter` forwarder — same behaviour).
        const tenant_filter = try tenant_visibility.resolveScope(context.tenant_id);
        // SONNY-2685: the session's graph, tenant scope and RLS policies, for
        // every node and edge the algorithm visits.
        const scope = try AlgoScope.create(allocator, execution.session_graph.current(context), tenant_filter);
        defer scope.destroy();
        return try handler(allocator, store, call_stmt, context, scope);
    }
    return null;
}

// ===========================================================================
// Handler functions — each has the uniform AlgoHandler signature.
// ===========================================================================

fn handleDegree(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocTwoColumns(allocator, "nodeId", "degree");
    return execution.executeDegreeCentrality(allocator, store, columns, scope);
}
fn handleBetweenness(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocTwoColumns(allocator, "nodeId", "betweenness");
    return execution.executeBetweennessCentrality(allocator, store, columns, scope);
}
fn handleCloseness(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocTwoColumns(allocator, "nodeId", "closeness");
    return execution.executeClosenessCentrality(allocator, store, columns, scope);
}
fn handleEigenvector(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocTwoColumns(allocator, "nodeId", "eigenvector");
    return execution.executeEigenvectorCentrality(allocator, store, columns, scope);
}
fn handlePageRank(allocator: std.mem.Allocator, store: *graph_store.GraphStore, call_stmt: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocTwoColumns(allocator, "nodeId", "score");
    var params: ?std.json.Value = null;
    if (call_stmt.procedure == .Call) {
        if (call_stmt.procedure.Call.args.len > 0) {
            params = null;
        }
    }
    return execution.executePageRank(allocator, store, columns, params, scope);
}
fn handleLouvain(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocTwoColumns(allocator, "nodeId", "community");
    return execution.executeLouvainCommunities(allocator, store, columns, scope);
}
fn handleLabelPropagation(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocTwoColumns(allocator, "nodeId", "label");
    return execution.executeLabelPropagation(allocator, store, columns, scope);
}
fn handleUnionFind(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocTwoColumns(allocator, "nodeId", "setId");
    return execution.executeUnionFind(allocator, store, columns, scope);
}
fn handleSCC(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocTwoColumns(allocator, "nodeId", "componentId");
    return execution.executeSCC(allocator, store, columns, scope);
}
fn handleHarmonic(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocTwoColumns(allocator, "nodeId", "harmonic");
    return execution.executeHarmonicCentrality(allocator, store, columns, scope);
}
fn handleBridgeLeverage(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocTwoColumns(allocator, "nodeId", "bridgeLeverage");
    return execution.executeBridgeLeverageCentrality(allocator, store, columns, scope);
}
fn handleGreyCardinal(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocTwoColumns(allocator, "nodeId", "composite");
    return execution.executeGreyCardinalComposite(allocator, store, columns, scope);
}
fn handleLeiden(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocTwoColumns(allocator, "nodeId", "community");
    return execution.executeLeidenCommunities(allocator, store, columns, scope);
}
fn handleArticulationPoints(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocator.alloc([]const u8, 1);
    columns[0] = try allocator.dupe(u8, "nodeId");
    return execution.executeArticulationPoints(allocator, store, columns, scope);
}
fn handleBridges(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocTwoColumns(allocator, "sourceId", "targetId");
    return execution.executeBridges(allocator, store, columns, scope);
}
fn handleBiconnected(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocTwoColumns(allocator, "nodeId", "componentId");
    return execution.executeBiconnectedComponents(allocator, store, columns, scope);
}
fn handleGraphDensity(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocator.alloc([]const u8, 1);
    columns[0] = try allocator.dupe(u8, "density");
    return execution.executeGraphDensity(allocator, store, columns, scope);
}
fn handleGraphDiameter(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocator.alloc([]const u8, 1);
    columns[0] = try allocator.dupe(u8, "diameter");
    return execution.executeGraphDiameter(allocator, store, columns, scope);
}
fn handleMeanDistance(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocator.alloc([]const u8, 1);
    columns[0] = try allocator.dupe(u8, "meanDistance");
    return execution.executeMeanDistance(allocator, store, columns, scope);
}
fn handleGlobalClustering(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocator.alloc([]const u8, 1);
    columns[0] = try allocator.dupe(u8, "coefficient");
    return execution.executeGlobalClusteringCoefficient(allocator, store, columns, scope);
}
fn handleKatz(allocator: std.mem.Allocator, store: *graph_store.GraphStore, call_stmt: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocTwoColumns(allocator, "nodeId", "score");
    var params: ?std.json.Value = null;
    if (call_stmt.procedure == .Call) {
        if (call_stmt.procedure.Call.args.len > 0) {
            params = null;
        }
    }
    return execution.executeKatzCentrality(allocator, store, columns, params, scope);
}
fn handleHITS(allocator: std.mem.Allocator, store: *graph_store.GraphStore, call_stmt: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocator.alloc([]const u8, 3);
    columns[0] = try allocator.dupe(u8, "nodeId");
    columns[1] = try allocator.dupe(u8, "hub");
    columns[2] = try allocator.dupe(u8, "authority");
    var params: ?std.json.Value = null;
    if (call_stmt.procedure == .Call) {
        if (call_stmt.procedure.Call.args.len > 0) {
            params = null;
        }
    }
    return execution.executeHITS(allocator, store, columns, params, scope);
}
fn handleTriangleCount(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocator.alloc([]const u8, 1);
    columns[0] = try allocator.dupe(u8, "triangleCount");
    return execution.executeTriangleCounting(allocator, store, columns, scope);
}
fn handleLocalClustering(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocTwoColumns(allocator, "nodeId", "coefficient");
    return execution.executeLocalClusteringCoefficient(allocator, store, columns, scope);
}
fn handleKCore(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocTwoColumns(allocator, "nodeId", "coreness");
    return execution.executeKCore(allocator, store, columns, scope);
}
fn handleKShell(allocator: std.mem.Allocator, store: *graph_store.GraphStore, _: ast.CallProcedure, _: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const columns = try allocTwoColumns(allocator, "nodeId", "shell");
    return execution.executeKShell(allocator, store, columns, scope);
}

// ==================== Traversal Handlers ====================

// CANARY: REQ=REQ-SONNY-635; FEATURE="Bounded traversal"; ASPECT=ProcedureOptions; STATUS=TESTED; TEST=tests/test_gap0883_algo_procedures.zig; OWNER=graph; UPDATED=2026-12-30
// Parse once for all three procedures. A supplied constraint must either be
// applied on every hop or rejected before traversal starts.
const TraversalOptions = struct {
    direction: traversal.TraversalDirection = .Both,
    max_nodes: ?u32 = null,
    max_neighbors: ?u32 = null,
    max_depth: ?u32 = null,
    max_time_ms: ?u32 = null,
    max_cost: ?f64 = null,
    simple_paths: bool = false,
    provenance: bool = false,
    weight: []const u8 = "weight",

    fn addType(scope: *AlgoScope, label: []const u8) !void {
        if (label.len == 0) return error.InvalidArgument;
        try scope.relationship_types.put(scope.allocator, label, {});
    }

    fn addTypes(scope: *AlgoScope, expr: *const ast.Expr, context: ExecutionContext) !void {
        switch (expr.*) {
            .List, .ArrayLit => |items| {
                if (items.len == 0) return error.InvalidArgument;
                for (items) |item| try addType(scope, try execution_helpers.extractTraversalString(item, context));
            },
            .Param => |param| {
                const bound = try execution_helpers.traversalParameter(context, param);
                if (bound != .List or bound.List.len == 0) return error.InvalidArgument;
                for (bound.List) |item| {
                    if (item != .Str) return error.InvalidArgument;
                    try addType(scope, item.Str);
                }
            },
            else => return error.InvalidArgument,
        }
    }

    fn parse(comptime weighted: bool, map: []const ast.Property, context: ExecutionContext, scope: *AlgoScope) !TraversalOptions {
        var opts: TraversalOptions = .{};
        for (map, 0..) |prop, i| {
            // A valid map has a small fixed set of options. Reject duplicates
            // even if the first occurrence used the default value.
            for (map[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier.key, prop.key)) return error.InvalidArgument;
            }
            if (std.mem.eql(u8, prop.key, "maxDepth")) {
                const depth = execution_helpers.extractTraversalInteger(prop.value, context) catch |err| switch (err) {
                    error.InvalidArgument => return error.InvalidTraversalDepth,
                    else => return err,
                };
                opts.max_depth = std.math.cast(u32, depth) orelse return error.InvalidTraversalDepth;
            } else if (std.mem.eql(u8, prop.key, "validAt")) {
                scope.valid_at = try execution_helpers.extractTraversalInteger(prop.value, context);
            } else if (std.mem.eql(u8, prop.key, "edgeVersion")) {
                scope.edge_version = try execution_helpers.extractTraversalInteger(prop.value, context);
            } else if (std.mem.eql(u8, prop.key, "maxNeighbors")) {
                opts.max_neighbors = try execution_helpers.extractTraversalNodeBudget(prop.value, context);
            } else if (std.mem.eql(u8, prop.key, "provenance")) {
                const name = try execution_helpers.extractTraversalString(prop.value, context);
                if (!std.mem.eql(u8, name, "edges")) return error.InvalidArgument;
                opts.provenance = true;
            } else if (!weighted and std.mem.eql(u8, prop.key, "cyclePolicy")) {
                const name = try execution_helpers.extractTraversalString(prop.value, context);
                opts.simple_paths = if (std.mem.eql(u8, name, "simple")) true else if (std.mem.eql(u8, name, "walk")) false else return error.InvalidArgument;
            } else if (std.mem.eql(u8, prop.key, "maxTimeMs")) {
                const value = try execution_helpers.extractTraversalInteger(prop.value, context);
                opts.max_time_ms = std.math.cast(u32, value) orelse return error.InvalidArgument;
            } else if (std.mem.eql(u8, prop.key, "maxNodes")) {
                opts.max_nodes = try execution_helpers.extractTraversalNodeBudget(prop.value, context);
            } else if (std.mem.eql(u8, prop.key, "relationshipType")) {
                if (scope.relationship_types.count() != 0) return error.InvalidArgument;
                try addType(scope, try execution_helpers.extractTraversalString(prop.value, context));
            } else if (std.mem.eql(u8, prop.key, "relationshipTypes")) {
                if (scope.relationship_types.count() != 0) return error.InvalidArgument;
                try addTypes(scope, prop.value, context);
            } else if (std.mem.eql(u8, prop.key, "direction")) {
                const name = try execution_helpers.extractTraversalString(prop.value, context);
                opts.direction = if (std.mem.eql(u8, name, "outgoing")) .Outgoing else if (std.mem.eql(u8, name, "incoming")) .Incoming else if (std.mem.eql(u8, name, "both")) .Both else return error.InvalidArgument;
            } else if (weighted and std.mem.eql(u8, prop.key, "maxCost")) {
                opts.max_cost = try execution_helpers.extractTraversalCost(prop.value, context);
            } else if (weighted and std.mem.eql(u8, prop.key, "relationshipWeightProperty")) {
                opts.weight = try execution_helpers.extractTraversalString(prop.value, context);
                if (opts.weight.len == 0) return error.InvalidArgument;
            } else return error.InvalidArgument;
        }
        return opts;
    }
};

fn traversalColumns(allocator: std.mem.Allocator, weighted: bool, provenance: bool) ![][]const u8 {
    const len: usize = if (weighted) 2 else 1;
    const columns = try allocator.alloc([]const u8, len + @as(usize, @intFromBool(provenance)));
    errdefer allocator.free(columns);
    for (columns, 0..) |*column, i| {
        column.* = allocator.dupe(u8, if (i == 0) "path" else if (i == len) "edges" else "cost") catch |err| {
            for (columns[0..i]) |done| allocator.free(done);
            return err;
        };
    }
    return columns;
}

fn runTraversal(comptime which: enum { bfs, dfs, dijkstra }, allocator: std.mem.Allocator, store: *graph_store.GraphStore, call_stmt: ast.CallProcedure, context: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    const args = switch (call_stmt.procedure) {
        .Call => |call| call.args,
        else => &[_]*ast.Expr{},
    };
    const weighted = which == .dijkstra;
    const offset = if (weighted) 2 else 1;
    if (args.len > offset + 1) return error.InvalidArgument;
    const start = execution_helpers.extractNodeId(args, 0, context) orelse return error.MissingStartNode;
    const end = if (weighted) execution_helpers.extractNodeId(args, 1, context) orelse return error.MissingEndNode else 0;
    var options: TraversalOptions = .{};
    if (args.len > offset) {
        if (weighted and (args[offset].* == .String or args[offset].* == .Param)) {
            options.weight = try execution_helpers.extractTraversalString(args[offset], context);
            if (options.weight.len == 0) return error.InvalidArgument;
        } else {
            const map = extractMapParameter(args, offset) orelse return error.InvalidArgument;
            options = try TraversalOptions.parse(weighted, map, context, scope);
        }
    }
    const previous_deadline = traversal.installTraversalDeadline(options.max_time_ms);
    defer traversal.restoreTraversalDeadline(previous_deadline);
    const columns = try traversalColumns(allocator, weighted, options.provenance);
    var result = blk: {
        errdefer {
            for (columns) |name| allocator.free(name);
            allocator.free(columns);
        }
        break :blk switch (which) {
            .bfs, .dfs => try (if (which == .bfs) traversal.executeBFSDirected else traversal.executeDFSDirected)(
                allocator,
                store,
                columns,
                start,
                options.max_depth orelse 10,
                scope,
                options.direction,
                options.max_nodes,
                options.simple_paths,
                options.max_neighbors,
            ),
            .dijkstra => try traversal.executeDijkstraDirected(
                allocator,
                store,
                columns,
                start,
                end,
                options.weight,
                scope,
                options.direction,
                options.max_nodes,
                options.max_cost,
                options.max_depth,
                options.max_neighbors,
            ),
        };
    };
    if (call_stmt.yield_items) |yield_items| {
        result = try filterYieldColumns(allocator, result, yield_items);
    }
    return result;
}

fn handleBFS(allocator: std.mem.Allocator, store: *graph_store.GraphStore, call_stmt: ast.CallProcedure, context: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    return runTraversal(.bfs, allocator, store, call_stmt, context, scope);
}

fn handleDFS(allocator: std.mem.Allocator, store: *graph_store.GraphStore, call_stmt: ast.CallProcedure, context: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    return runTraversal(.dfs, allocator, store, call_stmt, context, scope);
}

fn handleDijkstra(allocator: std.mem.Allocator, store: *graph_store.GraphStore, call_stmt: ast.CallProcedure, context: ExecutionContext, scope: *AlgoScope) anyerror!ExecutionResult {
    return runTraversal(.dijkstra, allocator, store, call_stmt, context, scope);
}

/// Allocate a two-column header array. DRY helper for the common pattern.
fn allocTwoColumns(allocator: std.mem.Allocator, col0: []const u8, col1: []const u8) ![][]const u8 {
    const columns = try allocator.alloc([]const u8, 2);
    columns[0] = try allocator.dupe(u8, col0);
    columns[1] = try allocator.dupe(u8, col1);
    return columns;
}
