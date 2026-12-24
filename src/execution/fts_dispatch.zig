/// Full-Text Search Dispatch Module
///
/// Handles routing for the `geode.fts.*` procedure family. The single procedure
/// today is `geode.fts.search(index, query [, max])` which yields a `(node,
/// score)` binding table via the ISO/IEC 39075:2024 `CALL <proc>(args) YIELD …`
/// surface.
///
/// This REPLACES the prior (non-GQL) scalar `fulltext_search(...)` value
/// function that returned a `List` of `Map` records the caller had to `UNWIND`.
/// `UNWIND` is a Cypher construct, not ISO GQL — the standard exposes a row set
/// ONLY through `CALL … YIELD` (see `.migration/GQL-SPEC-set-return.md`). This
/// dispatcher returns an ordinary `ExecutionResult{ columns = {"node","score"},
/// rows }` that flows over the same in-process / QUIC / gRPC result encoder as
/// every other procedure — no client or transport change.
///
/// `node` is yielded as the node id (`Value.Int`). The FTS facade returns
/// `SearchResult{ doc_id: u64, score: f64 }` where `doc_id == node_id` by
/// construction; there is no allocator-free path from a procedure handler to
/// materialize a full Node value (the store node accessor needs a live read
/// snapshot the dispatcher does not own), so we yield the stable node id. A
/// consumer can bind it into a subsequent `MATCH (n) WHERE id(n) = node …`
/// pattern. The column is named `node` (not `node_id`) to match the
/// spec-recommended `YIELD node, score` surface.
const std = @import("std");
const ast = @import("../gql/ast.zig");
const graph_store = @import("../graph_store.zig");
const value_types = @import("../value_types.zig");
const fulltext = @import("../index/fulltext.zig");

const execution = @import("../execution.zig");
const execution_helpers = @import("execution_helpers.zig");
const filterYieldColumns = execution_helpers.filterYieldColumns;
const ExecutionResult = execution.ExecutionResult;
const ExecutionContext = execution.ExecutionContext;

// Spec geode-vectorization-and-reranking (FTS data boundary): row-visibility
// authorization (tenant + RLS) for hits resolved OUTSIDE the MATCH loop.
const rls = @import("rls");
const match_operations = @import("match_operations.zig");

// SONNY-1318 review R2: the ONE strict-tenancy decision every tenant-scoped
// read makes (`schema_introspection.zig:155`, `meta_dispatch.zig:115`,
// `algo_dispatch.zig`). `geode.fts.*` passed the RAW `context.tenant_id`
// straight to `passesRowVisibilityFilters`, so under strict tenancy an
// UNSCOPED session got the all-tenants view from FTS while every other
// procedure refused it — a fail-OPEN hole in the strict-tenancy contract.
const tenancy = @import("tenancy.zig");

// SONNY-7103 (fts_multi_graph): every `geode.fts.*` procedure works on the
// session's graph: its fulltext index, its catalog rows and its nodes.
const session_graph = @import("session_graph.zig");

// Task 3 (geode-vectorization-and-reranking ingestion invariant): CALL
// geode.fts.rebuild backfill procedure + cluster fail-closed gate (mirrors
// ts_dispatch.zig's import of the same gate for geode.ts.insert).
const fts_index_ops = @import("fts_index_ops.zig");
const cluster_mod = @import("../distributed/cluster.zig");

const Value = value_types.Value;

/// Default cap on returned hits when the optional `max` argument is omitted.
const DEFAULT_MAX_RESULTS: usize = 100;

/// Execute a `geode.fts.*` procedure. Returns null if the procedure name is not
/// recognized by this dispatcher (the router falls through to UnknownProcedure).
///
/// `proc_name` is the ASCII-lowercased, dotted procedure name (e.g.
/// "geode.fts.search") produced by `procedure_registry.extractNormalizedProcName`.
pub fn execute(
    allocator: std.mem.Allocator,
    proc_name: []const u8,
    call_stmt: ast.CallProcedure,
    context: ExecutionContext,
) !?ExecutionResult {
    if (std.mem.eql(u8, proc_name, "geode.fts.search")) {
        return try handleFtsSearch(allocator, call_stmt, context);
    }
    // CANARY: REQ=REQ-GQL-FTS-ADV-001; FEATURE="Advanced FTS"; ASPECT=Dispatch; STATUS=TESTED; TEST=tests/test_gap0869_fts_advanced.zig; OWNER=index; UPDATED=2026-06-10
    if (std.mem.eql(u8, proc_name, "geode.fts.phrase")) {
        return try handleFtsPhrase(allocator, call_stmt, context);
    }
    if (std.mem.eql(u8, proc_name, "geode.fts.proximity")) {
        return try handleFtsProximity(allocator, call_stmt, context);
    }
    // CANARY: REQ=REQ-FTS-REBUILD-001; FEATURE="CALL geode.fts.rebuild"; ASPECT=Dispatch; STATUS=TESTED; TEST=tests/test_fts_rebuild.zig; OWNER=index; UPDATED=2026-08-28
    if (std.mem.eql(u8, proc_name, "geode.fts.rebuild")) {
        return try handleFtsRebuild(allocator, call_stmt, context);
    }
    return null;
}

/// `geode.fts.search(index_name, query [, max])` → rows of `(node, score)`.
///
///   - arg[0] index_name : string literal (the named fulltext index)
///   - arg[1] query      : string literal (the search text)
///   - arg[2] max        : optional non-negative integer literal (default 100)
///
/// Errors:
///   - `error.InvalidArgs`  — wrong arity, missing args, or negative max.
///   - `error.TypeMismatch` — an argument was not the expected literal type.
///   - `error.Unsupported`  — the adapter/graph/index does not exist (a clear
///                            failure rather than a silent empty result, matching
///                            the prior scalar surface's contract).
// CANARY: REQ=REQ-SONNY-6335-NO-INDEX-ON-ENCRYPTED-FIELD; FEATURE="FieldLevelEncryption"; ASPECT=FulltextSearchRefused; STATUS=TESTED; TEST=tests/test_sonny6335_fle_identity_and_indexes.zig; OWNER=security; UPDATED=2026-11-12
/// SONNY-6335: a fulltext index over an FLE-encrypted field (one made before
/// CREATE INDEX refused them) holds ciphertext tokens: a search over it is
/// refused (0A000) instead of silently matching nothing.
fn refuseEncryptedFulltext(allocator: std.mem.Allocator, context: ExecutionContext, graph: []const u8, index_name: []const u8) !void {
    const fle_integration = @import("../fle_integration.zig");
    if (!fle_integration.hasEncryptedFields()) return;
    const rows = try context.catalog.listIndexesForGraph(allocator, graph);
    defer allocator.free(rows);
    for (rows) |row| {
        if (!std.mem.eql(u8, row.name, index_name)) continue;
        for (row.columns) |col| {
            if (fle_integration.fieldRequiresEncryption(row.table_name, col)) return error.IndexOnEncryptedField;
        }
    }
}

fn handleFtsSearch(
    allocator: std.mem.Allocator,
    call_stmt: ast.CallProcedure,
    context: ExecutionContext,
) !ExecutionResult {
    const args = switch (call_stmt.procedure) {
        .Call => |call| call.args,
        else => return error.InvalidArgs,
    };
    if (args.len < 2 or args.len > 3) return error.InvalidArgs;

    const index_name = try literalString(args[0]);
    const graph = ftsGraph(context); // SONNY-7103
    try refuseEncryptedFulltext(allocator, context, graph, index_name); // SONNY-6335
    const query_text = try literalString(args[1]);

    var max_results: usize = DEFAULT_MAX_RESULTS;
    if (args.len == 3) {
        if (args[2].* != .Int) return error.TypeMismatch;
        const n = args[2].Int;
        if (n < 0) return error.InvalidArgs;
        max_results = @intCast(n);
    }

    // SONNY-1318 review m-3: resolve the session scope ONCE, at handler entry,
    // BEFORE the index read. Strict tenancy + no concrete scope must refuse the
    // request outright rather than search the index and then discard every hit
    // in `filterAuthorizedHits` — same fail-closed-first ordering the other
    // tenant-scoped procedures use.
    const filter_tenant = try resolveHandlerScope(context);

    // SONNY-7103: resolve the named fulltext facade on the SESSION's graph
    // (it was always the default graph's, SONNY-2790): an index of that name
    // in another graph is another index and is never read here. A missing
    // adapter, graph, or index is a hard failure so the client gets a clear
    // error, not a silent empty set.
    const facade = try resolveFacade(graph, index_name);

    // FullTextIndex.search(query, max) → []SearchResult{ doc_id, score }.
    // OWNERSHIP: the facade allocates the returned slice with its OWN stored
    // allocator (`facade.allocator`, the global-store allocator — see
    // FullTextIndex.search: `self.allocator.alloc(SearchResult, n)`), NOT the
    // per-request `allocator` passed to this handler. It must therefore be freed
    // with `facade.allocator`; freeing it with the request allocator is an
    // invalid free that crashes over the wire (the request and global allocators
    // differ on the server; they only coincide in the in-process test harness).

    // Spec geode-vectorization-and-reranking (FTS data boundary): over-fetch
    // ids -> resolve under database-enforced authorization -> discard
    // unauthorized rows BEFORE results leave the engine.
    // CANARY: REQ=REQ-FTS-ROW-VISIBILITY-001; FEATURE="FullText"; ASPECT=SearchRowFilter; STATUS=TESTED; TEST=tests/test_fts_authorization.zig; OWNER=security; UPDATED=2026-08-28
    var label_arena = std.heap.ArenaAllocator.init(allocator);
    defer label_arena.deinit();
    var authorized = try visibleHits(allocator, facade, .{ .ranked = query_text }, max_results, graph, filter_tenant, try indexLabels(label_arena.allocator(), context, graph, index_name));
    defer authorized.deinit(allocator);

    // Build the (node, score) binding table. Column names are dupe'd so they own
    // their lifetime alongside the result spine (matches algo_dispatch's
    // allocTwoColumns ownership; ExecutionResult.deinit frees columns + rows).
    const columns = try allocator.alloc([]const u8, 2);
    columns[0] = try allocator.dupe(u8, "node");
    columns[1] = try allocator.dupe(u8, "score");

    const rows = try allocator.alloc([]Value, authorized.items.len);
    for (authorized.items, 0..) |hit, i| {
        const row = try allocator.alloc(Value, 2);
        // FullTextIndex.SearchResult fields are `doc_id: u64` (== node id) and
        // `score: f64` (already widened from the engine's f32 in the facade).
        row[0] = Value{ .Int = @intCast(hit.doc_id) };
        row[1] = Value{ .Double = hit.score };
        rows[i] = row;
    }

    var result = ExecutionResult{
        .columns = columns,
        .rows = rows,
        .flags = std.ArrayList([]const u8).empty,
    };

    // Project the YIELD columns when present (e.g. `YIELD score` only). The
    // YIELD names must match the result columns case-insensitively; here the
    // canonical columns are `node` and `score`.
    if (call_stmt.yield_items) |yield_items| {
        result = try filterYieldColumns(allocator, result, yield_items);
    }
    return result;
}

/// `geode.fts.phrase(index_name, phrase [, max])` → rows of `(node, score)`.
///
/// Exact-adjacency phrase search over the persisted positional postings:
/// matches documents in which the phrase terms appear at consecutive raw-token
/// ordinals (stopword gaps preserved on both sides — see
/// `FullTextIndex.phraseSearch`). Same arg shapes and error contract as
/// `geode.fts.search`.
// CANARY: REQ=REQ-GQL-FTS-ADV-001; FEATURE="Advanced FTS"; ASPECT=PhraseProc; STATUS=TESTED; TEST=tests/test_gap0869_fts_advanced.zig; OWNER=index; UPDATED=2026-06-10
fn handleFtsPhrase(
    allocator: std.mem.Allocator,
    call_stmt: ast.CallProcedure,
    context: ExecutionContext,
) !ExecutionResult {
    const args = switch (call_stmt.procedure) {
        .Call => |call| call.args,
        else => return error.InvalidArgs,
    };
    if (args.len < 2 or args.len > 3) return error.InvalidArgs;

    const index_name = try literalString(args[0]);
    const graph = ftsGraph(context); // SONNY-7103
    try refuseEncryptedFulltext(allocator, context, graph, index_name); // SONNY-6335
    const phrase_text = try literalString(args[1]);

    var max_results: usize = DEFAULT_MAX_RESULTS;
    if (args.len == 3) {
        if (args[2].* != .Int) return error.TypeMismatch;
        const n = args[2].Int;
        if (n < 0) return error.InvalidArgs;
        max_results = @intCast(n);
    }

    // SONNY-1318 review m-3: refuse before the index read (see handleFtsSearch).
    const filter_tenant = try resolveHandlerScope(context);

    const facade = try resolveFacade(graph, index_name);

    // Spec geode-vectorization-and-reranking (FTS data boundary): over-fetch
    // ids -> resolve under database-enforced authorization -> discard
    // unauthorized rows BEFORE results leave the engine.
    // CANARY: REQ=REQ-FTS-ROW-VISIBILITY-001; FEATURE="FullText"; ASPECT=PhraseRowFilter; STATUS=TESTED; TEST=tests/test_fts_authorization.zig; OWNER=security; UPDATED=2026-08-28
    var label_arena = std.heap.ArenaAllocator.init(allocator);
    defer label_arena.deinit();
    var authorized = try visibleHits(allocator, facade, .{ .phrase = phrase_text }, max_results, graph, filter_tenant, try indexLabels(label_arena.allocator(), context, graph, index_name));
    defer authorized.deinit(allocator);

    return try buildNodeScoreResult(allocator, call_stmt, authorized.items);
}

/// `geode.fts.proximity(index_name, query, distance [, max])` → rows of
/// `(node, score)`.
///
/// Order-insensitive NEAR search: matches documents in which every distinct
/// query term occurs within a token window of `distance` (inclusive,
/// max(pos) - min(pos) <= distance over the persisted positional postings).
/// Requires at least 2 distinct non-stopword terms (`error.InvalidArgs`
/// otherwise) and a non-negative `distance`.
// CANARY: REQ=REQ-GQL-FTS-ADV-001; FEATURE="Advanced FTS"; ASPECT=ProximityProc; STATUS=TESTED; TEST=tests/test_gap0869_fts_advanced.zig; OWNER=index; UPDATED=2026-06-10
fn handleFtsProximity(
    allocator: std.mem.Allocator,
    call_stmt: ast.CallProcedure,
    context: ExecutionContext,
) !ExecutionResult {
    const args = switch (call_stmt.procedure) {
        .Call => |call| call.args,
        else => return error.InvalidArgs,
    };
    if (args.len < 3 or args.len > 4) return error.InvalidArgs;

    const index_name = try literalString(args[0]);
    const graph = ftsGraph(context); // SONNY-7103
    try refuseEncryptedFulltext(allocator, context, graph, index_name); // SONNY-6335
    const query_text = try literalString(args[1]);

    if (args[2].* != .Int) return error.TypeMismatch;
    const dist_raw = args[2].Int;
    if (dist_raw < 0) return error.InvalidArgs;
    const distance: u32 = std.math.cast(u32, dist_raw) orelse return error.InvalidArgs;

    var max_results: usize = DEFAULT_MAX_RESULTS;
    if (args.len == 4) {
        if (args[3].* != .Int) return error.TypeMismatch;
        const n = args[3].Int;
        if (n < 0) return error.InvalidArgs;
        max_results = @intCast(n);
    }

    // SONNY-1318 review m-3: refuse before the index read (see handleFtsSearch).
    const filter_tenant = try resolveHandlerScope(context);

    const facade = try resolveFacade(graph, index_name);

    // Spec geode-vectorization-and-reranking (FTS data boundary): over-fetch
    // ids -> resolve under database-enforced authorization -> discard
    // unauthorized rows BEFORE results leave the engine.
    // CANARY: REQ=REQ-FTS-ROW-VISIBILITY-001; FEATURE="FullText"; ASPECT=ProximityRowFilter; STATUS=TESTED; TEST=tests/test_fts_authorization.zig; OWNER=security; UPDATED=2026-08-28
    var label_arena = std.heap.ArenaAllocator.init(allocator);
    defer label_arena.deinit();
    var authorized = try visibleHits(allocator, facade, .{ .near = .{ .terms = query_text, .distance = distance } }, max_results, graph, filter_tenant, try indexLabels(label_arena.allocator(), context, graph, index_name));
    defer authorized.deinit(allocator);

    return try buildNodeScoreResult(allocator, call_stmt, authorized.items);
}

/// SONNY-1318 review R2 + m-3: the ONE strict-tenancy decision every
/// `geode.fts.*` row-returning handler makes, resolved ONCE at handler entry
/// and BEFORE the index read.
///
///   * concrete scope            -> that tenant id (filtered exactly as before)
///   * unscoped, strict mode ON  -> error.TenantScopeRequired (propagated to
///                                  the wire through each handler's `!`)
///   * unscoped, strict mode OFF -> null (all tenants, legacy, unchanged)
///
/// Resolving here rather than inside `filterAuthorizedHits` means a strict
/// session with no scope is refused before `facade.search`/`phraseSearch`/
/// `proximitySearch` touches the index at all. The three handlers are otherwise
/// unchanged: the same value reaches the same row filter.
fn resolveHandlerScope(context: ExecutionContext) tenancy.TenancyError!?[]const u8 {
    return tenancy.resolveTenantFilter(context.tenant_id);
}

// CANARY: REQ=REQ-SONNY-7103-FTS-MULTI-GRAPH; FEATURE="FullText"; ASPECT=SessionGraphProcedures; STATUS=TESTED; TEST=tests/test_sonny7103_fts_multi_graph.zig; OWNER=fts; UPDATED=2026-12-04
/// SONNY-7103: the graph every `geode.fts.*` procedure works on: the
/// session's (after its USE GRAPH). It was the default graph whatever the
/// session's (SONNY-2790), so a tenant isolated by graph searched, and two
/// graphs' same-named indexes were, one index.
fn ftsGraph(context: ExecutionContext) []const u8 {
    return session_graph.current(context);
}

/// Resolve the named fulltext facade on `graph` (same resolver and failure
/// contract as `handleFtsSearch`). Each graph's fulltext engines live in its
/// own `ManagedGraph`, so a same-named index of another graph is never found.
fn resolveFacade(graph: []const u8, index_name: []const u8) !*fulltext.FullTextIndex {
    const adapter = graph_store.getGlobalAdapter() orelse return error.Unsupported;
    return adapter.getFulltextIndexNamed(graph, index_name) orelse
        error.Unsupported;
}

/// `geode.fts.rebuild(index_name)` → one row of `(index, nodes_indexed)`.
///
/// Spec geode-vectorization-and-reranking ingestion invariant: "On deployed
/// versions where bulk-MERGE bypasses FTS maintenance, rebuild/backfill the
/// affected index before marking ingestion ready." Drops and recreates the
/// named fulltext engine, re-backfills from current store contents, and
/// re-arms the label registry — the first-class alternative to DROP INDEX +
/// CREATE INDEX. Unlike search/phrase/proximity, this returns a COUNT, not
/// node rows, so there is no row-visibility filtering to apply here.
///
///   - arg[0] index_name : string literal (the named fulltext index)
///
/// Classified `.mutating` by omission from `procedure_access.read_only_procedure_names`
/// (fail-closed default) and cluster-gated: the rebuild's drop+recreate+
/// backfill writes have no Raft replication slice, so an ungated rebuild on a
/// follower would land the rebuilt engine on ONE node and silently diverge
/// the cluster — same rationale as `geode.ts.insert` (ts_dispatch.zig).
///
/// Errors:
///   - `error.InvalidArgs`   — wrong arity.
///   - `error.TypeMismatch`  — the argument was not a string literal.
///   - `error.IndexNotFound` — the index is unknown to both the schema
///                             catalog and the in-memory label registry.
///   - `error.FulltextUnavailable` — FTS is unavailable on the graph (no
///                             adapter/graph/fts_adapter); see
///                             `fts_index_ops.rebuildFulltextIndex`.
// CANARY: REQ=REQ-FTS-REBUILD-001; FEATURE="CALL geode.fts.rebuild"; ASPECT=RebuildProc; STATUS=TESTED; TEST=tests/test_fts_rebuild.zig; OWNER=index; UPDATED=2026-08-28
fn handleFtsRebuild(
    allocator: std.mem.Allocator,
    call_stmt: ast.CallProcedure,
    context: ExecutionContext,
) !ExecutionResult {
    const args = switch (call_stmt.procedure) {
        .Call => |call| call.args,
        else => return error.InvalidArgs,
    };
    if (args.len != 1) return error.InvalidArgs;

    const index_name = try literalString(args[0]);

    // CANARY: REQ=REQ-DIST-CLUSTER-FAILCLOSED-UNREPLICATED; FEATURE="DistributedCluster"; ASPECT=GateFtsRebuild; STATUS=TESTED; TEST=tests/test_cluster_replicable_mutations.zig; OWNER=distributed; UPDATED=2026-08-28
    try cluster_mod.gateUnreplicatedWrite();

    // SONNY-7103: the session graph's index, rebuilt from that graph's nodes.
    const nodes_indexed = try fts_index_ops.rebuildFulltextIndex(
        allocator,
        context.catalog,
        ftsGraph(context),
        index_name,
    );

    const columns = try allocator.alloc([]const u8, 2);
    columns[0] = try allocator.dupe(u8, "index");
    columns[1] = try allocator.dupe(u8, "nodes_indexed");

    const rows = try allocator.alloc([]Value, 1);
    const row = try allocator.alloc(Value, 2);
    row[0] = Value{ .Str = try allocator.dupe(u8, index_name) };
    // The count covers rows the session may not see (REQ-APPSEC-HIDDEN-COUNTS).
    row[1] = if (@import("planned_read_runtime.zig").sessionIsRestricted(context)) .{ .Null = {} } else .{ .Int = @intCast(nodes_indexed) };
    rows[0] = row;

    // SONNY-2755: the result frees the `index` string it dupes; it leaked.
    var result = ExecutionResult{
        .columns = columns,
        .rows = rows,
        .flags = std.ArrayList([]const u8).empty,
        .owns_value_memory = true,
    };

    if (call_stmt.yield_items) |yield_items| {
        result = try filterYieldColumns(allocator, result, yield_items);
    }
    return result;
}

const Search = union(enum) {
    ranked: []const u8,
    phrase: []const u8,
    near: struct { terms: []const u8, distance: u32 },
};

// CANARY: REQ=REQ-APPSEC-FTS-LIMIT; FEATURE="FullText"; ASPECT=LimitCountsVisibleHits; STATUS=TESTED; TEST=tests/test_appsec_session_isolation.zig; OWNER=security; UPDATED=2026-12-22
/// The best `max` hits the caller may see (0: all). The limit was applied to all hits
/// and the hidden ones then dropped: fewer rows than there were, and a missing
/// row told of a hidden document that matched.
fn visibleHits(
    allocator: std.mem.Allocator,
    facade: *fulltext.FullTextIndex,
    query: Search,
    max: usize,
    graph: []const u8,
    filter_tenant: ?[]const u8,
    index_labels: []const []const u8,
) !std.ArrayList(fulltext.FullTextIndex.SearchResult) {
    // Whether rows can be hidden, not whether any are: the way hits are scored
    // must not tell either.
    const may_hide = filter_tenant != null or match_operations.rlsMayDenyForSession();
    var fetch = if (may_hide) 0 else max;
    while (true) {
        // The facade allocates with its own allocator, not the request's.
        const hits = (switch (query) {
            .ranked => |text| facade.search(text, fetch),
            .phrase => |text| facade.phraseSearch(text, fetch),
            .near => |near| facade.proximitySearch(near.terms, near.distance, fetch),
        }) catch |err| return if (err == error.TooFewTerms) error.InvalidArgs else error.Unsupported;
        defer facade.allocator.free(hits);
        var visible = try filterAuthorizedHits(allocator, graph, hits, filter_tenant, index_labels);
        if (may_hide) {
            errdefer visible.deinit(allocator);
            facade.rescoreAmong(switch (query) {
                .ranked, .phrase => |text| text,
                .near => |near| near.terms,
            }, visible.items) catch return error.Unsupported;
        }
        if (fetch == 0 and max == 0) return visible;
        if (fetch == 0 or visible.items.len >= max or hits.len < fetch) {
            visible.shrinkRetainingCapacity(@min(visible.items.len, max));
            return visible;
        }
        visible.deinit(allocator);
        fetch *|= 4;
    }
}

/// Filter fts-storage hits down to the rows the caller is authorized to see.
///
/// Spec geode-vectorization-and-reranking (FTS data boundary): "ACL/RLS/
/// classification enforcement before evidence reaches reranker/LLM" and
/// "over-fetch IDs, resolve under database-enforced authorization, discard
/// unauthorized rows". `hits` are resolved OUTSIDE the MATCH loop straight
/// from the fts-storage engine's persisted positional postings, so — unlike
/// ordinary MATCH rows — they never pass through
/// `match_operations.passesRowVisibilityFilters` unless this runs first.
///
/// The node is read under its shard's SHARED map_lock so the property map
/// cannot be realloc-freed mid-read by a concurrent writer (same locking
/// contract as scanVectorKnn after ENG-3954, `git show 448ac850`). A hit
/// whose node is not resident falls back — OUTSIDE the shard lock — to
/// `store.nodes.getOrHydrate`, the by-value, concurrency-safe hydrate-on-miss
/// accessor (node_cache.zig ~:295-325): a durable node the bounded cache has
/// evicted is NOT "deleted since indexing" and must not be silently dropped
/// from results, so it is rehydrated from the engine and run through the same
/// visibility check as a resident hit (same fix shape as Task 5's write-side
/// hydrate-on-miss fallback in `fts_index_ops.indexNodeDocument`, commit
/// `34c3988b`). Only a hydrate miss (the node is genuinely gone from the
/// engine too) drops the hit, matching the prior resident-only contract.
///
/// Scope boundary: this hydrates for SEARCH HIT RESOLUTION only. The
/// unrelated `eval.zig` `scanVectorKnn` bounded-cache scan remains
/// resident-only by separate, documented design (its own ticket) — it is not
/// touched here.
fn filterAuthorizedHits(
    allocator: std.mem.Allocator,
    graph: []const u8,
    hits: []const fulltext.FullTextIndex.SearchResult,
    filter_tenant: ?[]const u8,
    index_labels: []const []const u8,
) !std.ArrayList(fulltext.FullTextIndex.SearchResult) {
    const store = graph_store.getGlobalStore(graph_store.global_allocator());
    var reusable_row = std.StringHashMap(rls.Value).init(allocator);
    defer reusable_row.deinit();

    var authorized = try std.ArrayList(fulltext.FullTextIndex.SearchResult).initCapacity(allocator, hits.len);
    errdefer authorized.deinit(allocator);
    for (hits) |hit| {
        var resident_node: ?graph_store.Node = null;
        {
            store.nodes.lockShardShared(hit.doc_id);
            defer store.nodes.unlockShardShared(hit.doc_id);
            if (store.nodes.getPtrUnlocked(hit.doc_id)) |np| resident_node = np.*;
        }

        // CANARY: REQ=REQ-FTS-ROW-VISIBILITY-HYDRATE-001; FEATURE="FullText"; ASPECT=SearchHitHydrate; STATUS=TESTED; TEST=tests/test_fts_authorization.zig; OWNER=security; UPDATED=2026-08-29
        // CANARY: REQ=REQ-SONNY-6567-FTS-UNREADABLE-HIT; FEATURE="FullText"; ASPECT=UnreadableHitFailsSearch; STATUS=TESTED; TEST=tests/test_sonny6567_fts_unreadable_hit.zig; OWNER=fts; UPDATED=2026-11-15
        // Never call the hydrating accessor while the shard lock is held —
        // it is self-locking (getOrHydrate re-takes the same map_lock) and
        // re-entrant cache calls are forbidden. We are outside that lock here
        // (the block above already released it). SONNY-6567 (3): null is a
        // node that is gone (deleted, the posting stale): its hit is skipped.
        // An error is a node that exists and could not be read: the search
        // fails. It was taken for "gone" (`catch null`), and the hit was left
        // out of a result reported as complete.
        const node = resident_node orelse
            (try store.nodes.getOrHydrate(hit.doc_id)) orelse continue;

        // CANARY: REQ=REQ-SONNY-7103-FTS-MULTI-GRAPH; FEATURE="FullText"; ASPECT=HitInSearchedGraph; STATUS=TESTED; TEST=tests/test_sonny7103_fts_multi_graph.zig; OWNER=fts; UPDATED=2026-12-04
        // SONNY-7103: a hit is a node of the searched graph or nothing. A
        // graph's engine indexes only its own nodes, so this never drops a
        // hit it should keep: it is the isolation guarantee stated where the
        // rows leave the engine, not left to how each write path picks its
        // graph.
        if (!std.mem.eql(u8, node.graph_name, graph)) continue;
        // SONNY-6421: a node that no longer carries the index's label is not
        // in the index, whatever postings it left: the engine cannot take a
        // document out, and a label can go by a path that does no index
        // maintenance (an undo of SET n:L, a replicated apply).
        if (index_labels.len > 0 and !carriesAnyLabel(node.labels, index_labels)) continue;
        if (match_operations.passesRowVisibilityFilters(&reusable_row, node, filter_tenant)) {
            authorized.appendAssumeCapacity(hit);
        }
    }
    return authorized;
}

fn carriesAnyLabel(node_labels: []const []const u8, wanted: []const []const u8) bool {
    for (node_labels) |have| {
        for (wanted) |w| if (std.mem.eql(u8, have, w)) return true;
    }
    return false;
}

// CANARY: REQ=REQ-SONNY-6421-FTS-LABEL-FILTER; FEATURE="FullText"; ASPECT=SearchLabelFilter; STATUS=TESTED; TEST=tests/test_sonny6421_index_maintenance.zig; OWNER=fts; UPDATED=2026-11-12
/// SONNY-6421: the labels whose nodes `index_name` indexes (its catalog row's
/// `FOR (n:Label)`, else the fulltext label registry), copied into
/// `allocator`. Empty when neither knows the index; the search then filters
/// by visibility only, as before.
fn indexLabels(allocator: std.mem.Allocator, context: ExecutionContext, graph: []const u8, index_name: []const u8) ![]const []const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    {
        const rows = try context.catalog.listIndexesForGraph(allocator, graph);
        defer allocator.free(rows);
        for (rows) |row| {
            if (!std.mem.eql(u8, row.name, index_name)) continue;
            try out.append(allocator, try allocator.dupe(u8, row.table_name));
        }
    }
    if (out.items.len == 0) {
        const adapter = graph_store.getGlobalAdapter() orelse return out.toOwnedSlice(allocator);
        const mg = adapter.lookupManagedGraph(graph) catch return out.toOwnedSlice(allocator);
        for (try mg.snapshotFtsLabelIndex(allocator)) |entry| {
            if (std.mem.eql(u8, entry.name, index_name)) try out.append(allocator, entry.label);
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Build the `(node, score)` binding table from facade SearchResults, applying
/// YIELD projection when present. Shared by search/phrase/proximity handlers.
fn buildNodeScoreResult(
    allocator: std.mem.Allocator,
    call_stmt: ast.CallProcedure,
    hits: anytype,
) !ExecutionResult {
    const columns = try allocator.alloc([]const u8, 2);
    columns[0] = try allocator.dupe(u8, "node");
    columns[1] = try allocator.dupe(u8, "score");

    const rows = try allocator.alloc([]Value, hits.len);
    for (hits, 0..) |hit, i| {
        const row = try allocator.alloc(Value, 2);
        row[0] = Value{ .Int = @intCast(hit.doc_id) };
        row[1] = Value{ .Double = hit.score };
        rows[i] = row;
    }

    var result = ExecutionResult{
        .columns = columns,
        .rows = rows,
        .flags = std.ArrayList([]const u8).empty,
    };

    if (call_stmt.yield_items) |yield_items| {
        result = try filterYieldColumns(allocator, result, yield_items);
    }
    return result;
}

/// Extract a string literal argument. Accepts the AST `.String` literal node
/// (the form a quoted GQL string parses to). Returns `error.TypeMismatch` for
/// any other expression kind.
fn literalString(expr: *const ast.Expr) ![]const u8 {
    return switch (expr.*) {
        .String => |s| s,
        else => error.TypeMismatch,
    };
}
