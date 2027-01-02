//! SONNY-2775: the one gate for a change of a session's graph.
//!
//! A session's graph decides what its statements read and write, and binding
//! a graph (`bind_graph`) is the permission that guards it. Every way a
//! session's graph changes goes through here:
//!
//! - the statements: USE GRAPH, SESSION SET [PROPERTY] GRAPH, SESSION RESET
//!   and SESSION CLOSE (`change`);
//! - the QUIC and gRPC HELLO, which bind the graph a connection names
//!   (`mayBind`, `set`).
//!
//! Before SESSION SET [PROPERTY] GRAPH took any name as given: no permission
//! check, no existence check, a DSN-bound session could leave its graph, and
//! it created the test graphs G1 and G2 in production. It also stored the name
//! with the request's allocator, which is not the session's.

const std = @import("std");
const execution = @import("../execution.zig");
const graph_store = @import("../graph_store.zig");
const catalog_mod = @import("../schema/catalog.zig");
const query_traits = @import("../query/query_traits.zig");
const gps = @import("../security/gps.zig");
const principal_mod = @import("../security/principal.zig");
const ast = @import("../gql/ast.zig");
const user_mgmt = @import("../security/user_management.zig");
const write_walk = @import("write_walk.zig");

pub const GraphTarget = query_traits.GraphTarget;

// CANARY: REQ=REQ-SONNY-2791-INTERNAL-GRAPHS; FEATURE="GraphRBACEnforcement"; ASPECT=RefuseInternal; STATUS=TESTED; TEST=tests/test_sonny2791_internal_graphs_reseal.zig; OWNER=security; UPDATED=2026-09-26
/// SONNY-2791: the engine's own graphs (`__geode_security`, and every
/// `__geode_*` name) are never a session's graph, and no statement creates or
/// drops one: `error.InternalGraph` (42501), for every user, Admin included.
/// They are written only through their owners (the auth and policy DDL, the
/// security manager). `USE GRAPH __geode_security; CREATE (:Policy ...)`
/// planted records, and `DROP GRAPH __geode_security` removed the security
/// graph.
pub fn refuseInternal(graph: []const u8) error{InternalGraph}!void {
    if (graph_store.isInternalGraphName(graph)) return error.InternalGraph;
}

// CANARY: REQ=REQ-SONNY-3191-RESERVED-GRAPH-NAMES; FEATURE="MultiGraphIsolation"; ASPECT=RefuseReserved; STATUS=TESTED; TEST=tests/test_sonny3191_round13_items.zig; OWNER=storage; UPDATED=2026-09-27
/// SONNY-3191 (N-7): CURRENT_GRAPH, CURRENT_PROPERTY_GRAPH, HOME_GRAPH and
/// HOME_PROPERTY_GRAPH (any case) name the session's current and home
/// graphs (`query_traits.graphTarget`), so no graph may be created or dropped
/// by them: `error.ReservedGraphName` (42939). `CREATE GRAPH CURRENT_GRAPH`
/// created a graph USE GRAPH could never select, and `DROP GRAPH
/// CURRENT_GRAPH` dropped a graph of that name, not the current graph.
pub fn refuseReserved(graph: []const u8) error{ReservedGraphName}!void {
    switch (query_traits.graphTarget(graph)) {
        .named => {},
        .current, .home => return error.ReservedGraphName,
    }
}

/// Does `graph` exist? The default graph always does: every session starts
/// on it, whether or not anything has been stored in it yet.
pub fn exists(catalog: *catalog_mod.Catalog, graph: []const u8) bool {
    if (std.mem.eql(u8, graph, graph_store.DEFAULT_GRAPH_NAME)) return true;
    if (catalog.hasGraph(graph)) return !lost(catalog, graph);
    const store = graph_store.getCurrentGlobalStore() orelse return false;
    return store.graphExists(graph);
}

/// The catalog lists `graph` and the store on disk has no such graph (a
/// damaged or badly restored data directory). It read as an empty graph.
fn lost(catalog: *catalog_mod.Catalog, graph: []const u8) bool {
    if (graph_store.getGlobalAdapter() == null or !catalog.hasGraph(graph)) return false;
    const store = graph_store.getCurrentGlobalStore() orelse return false;
    return !store.graphExists(graph);
}

// CANARY: REQ=REQ-SONNY-2775-SESSION-GRAPH-GATE; FEATURE="GraphRBACEnforcement"; ASPECT=MayBind; STATUS=TESTED; TEST=tests/test_sonny2775_session_graph_gate.zig; OWNER=security; UPDATED=2026-09-26
/// May `principal` bind `graph`?
///
/// - No principal: yes. That is an in-process caller, or a HELLO on a server
///   with authentication off (the HELLO passes null then).
/// - The default graph: yes. Every session starts on it, and HELLO has
///   always let any authenticated user bind it by name.
/// - Otherwise `gps.decide(bind_graph, graph)`: Admin, a grant on the graph,
///   or ReadWrite in a single-tenant deployment. A decision error is a no.
pub fn mayBind(principal: ?*const principal_mod.Principal, graph: []const u8) bool {
    const p = principal orelse return true;
    if (std.mem.eql(u8, graph, graph_store.DEFAULT_GRAPH_NAME)) return true;
    const req = gps.DecisionRequest{
        .principal = p,
        .action = .bind_graph,
        .resource = .{ .graph = graph },
    };
    // smp_allocator: the governance-approved global allocator in src/.
    const decision = gps.decide(std.heap.smp_allocator, &req) catch return false;
    return decision.kind == .allow;
}

// CANARY: REQ=REQ-SEC-DEFAULT-ROLE-FAIL-CLOSED; FEATURE="FailClosedDefaultRole"; ASPECT=ProgramGraphGate; STATUS=TESTED; TEST=tests/test_default_role_fail_closed.zig; OWNER=security; UPDATED=2026-10-11
// CANARY: REQ=REQ-AUDIT-I-2-BOUND-GRAPH-RECHECK; FEATURE="GraphRBACEnforcement"; ASPECT=StatementOnBoundGraph; STATUS=TESTED; TEST=tests/test_audit_access_review.zig; OWNER=security; UPDATED=2026-12-22
// CANARY: REQ=REQ-SEC-PER-GRAPH-GRANTS; FEATURE="PerGraphGrants"; ASPECT=ProgramReadGate; STATUS=TESTED; TEST=tests/test_per_graph_grants.zig; OWNER=security; UPDATED=2026-10-11
/// The QUIC and gRPC handlers' read gate. May `principal` run a program
/// whose statements touch the data of the graphs `programReadGraphList`
/// names (from `start_graph`, the session's graph, with `home_graph` its
/// home; the graph an EXPLAIN'd statement would run on included)? Every
/// principal needs `gps.graphReadPermitted` (`decide(match_, graph)`) on
/// every one: a builtin role with Read, a READ grant on the graph (read from
/// the live grant table, so a GRANT or REVOKE counts at once), or an allow
/// policy naming READ or MATCH on it; and no deny naming READ or MATCH on it.
/// SONNY-2781: a principal whose builtin role holds Read skipped this, so a
/// DENY READ or DENY MATCH never stopped a plain MATCH.
///
/// `bind_graph` alone cannot hold a user with no stored role: every session
/// starts on the default graph, which any authenticated user may bind
/// (`mayBind`), so without this gate the user read the default graph with
/// no grant on it. A program that reads no store (`RETURN 1`, analysed as
/// `analysis`) or touches no graph data (a lone USE GRAPH, which
/// `bind_graph` decides; the security DDL) passes. A data change passes
/// this gate too, on the graph it changes: it reads that graph. Writes are
/// gated separately, by `gps.changePermittedOn`.
///
/// On `start_graph` the principal must also still be allowed to bind it
/// (`mayBind`): a session kept its graph, for reads and writes, after the
/// grant it was bound under was revoked. Both answers are cached until a
/// grant or policy changes.
pub fn programReadPermitted(
    allocator: std.mem.Allocator,
    principal: *const principal_mod.Principal,
    program: *const ast.Program,
    analysis: *const query_traits.ProgramAnalysis,
    start_graph: []const u8,
    home_graph: []const u8,
) !bool {
    if (analysis.kind == .rows and analysis.is_store_free and query_traits.restOfProgramIsNoop(analysis, start_graph)) return true;
    const graphs = try query_traits.programReadGraphList(allocator, program, start_graph, home_graph);
    defer allocator.free(graphs);
    for (graphs) |g| {
        if (!gps.graphReadPermitted(allocator, principal, g)) return false;
        if (std.mem.eql(u8, g, start_graph) and !mayBind(principal, g)) return false;
    }
    return true;
}

// CANARY: REQ=REQ-AUDIT-I-4-RESULT-RECHECK; FEATURE="GraphRBACEnforcement"; ASPECT=ResultGraphs; STATUS=TESTED; TEST=tests/test_audit_access_review.zig; OWNER=security; UPDATED=2026-12-22
/// I-4: the graphs the result of `program` reads (`programReadPermitted`'s
/// list; none for a program that reads no store), copied for the result's
/// life. `freeResultGraphs` frees them.
pub fn resultGraphs(
    allocator: std.mem.Allocator,
    program: *const ast.Program,
    analysis: *const query_traits.ProgramAnalysis,
    start_graph: []const u8,
    home_graph: []const u8,
) ![]const []const u8 {
    if (analysis.kind == .rows and analysis.is_store_free and query_traits.restOfProgramIsNoop(analysis, start_graph)) return &.{};
    const names = try query_traits.programReadGraphList(allocator, program, start_graph, home_graph);
    defer allocator.free(names);
    const copies = try allocator.alloc([]const u8, names.len);
    var n: usize = 0;
    errdefer {
        for (copies[0..n]) |c| allocator.free(c);
        allocator.free(copies);
    }
    for (names) |name| {
        copies[n] = try allocator.dupe(u8, name);
        n += 1;
    }
    return copies;
}

pub fn freeResultGraphs(allocator: std.mem.Allocator, graphs: []const []const u8) void {
    for (graphs) |g| allocator.free(g);
    allocator.free(graphs);
}

/// I-4: may `principal` still read every one of a result's graphs?
pub fn resultPermitted(allocator: std.mem.Allocator, principal: *const principal_mod.Principal, graphs: []const []const u8) bool {
    for (graphs) |g| {
        if (!gps.graphReadPermitted(allocator, principal, g) or !mayBind(principal, g)) return false;
    }
    return true;
}

// CANARY: REQ=REQ-SONNY-2782-AUTH-DISABLED-PARITY; FEATURE="StatementAuthorization"; ASPECT=RequestGate; STATUS=TESTED; TEST=tests/test_sonny2782_auth_disabled_transport_parity.zig; OWNER=security; UPDATED=2026-11-11
/// SONNY-2782: the principal the QUIC and gRPC handlers authorize a request
/// as, and give the executor: `principal` (the session's) whenever
/// authentication is enabled, for every session whatever its role (one with
/// none is refused by every gate); null when authentication is disabled.
///
/// Authentication disabled is the in-process, single-user mode (embedders
/// and tests; `geode serve` always enables authentication). No request is
/// authenticated and none is authorized per user: with no principal every
/// gate answers yes, as for an in-process caller (`mayBind`, `maySchema`,
/// the procedure gate, and the executor's admin gates, which check
/// `isAuthEnabled` themselves), so every request runs as if by an
/// administrator, on every transport, and GPS policies, grants and roles
/// are not consulted. `--insecure-allow-all` changes nothing there. The
/// HELLO and the `/*+BATCH*/` route already used no principal with
/// authentication off; the QUIC handler skipped its gates by the session's
/// role and the gRPC handler ran its write gate anyway (decide answered
/// unauthenticated, so every change was refused 42501 unless
/// --insecure-allow-all), and both gave the executor an anonymous principal,
/// which refused DDL and mutating procedures on both.
pub fn requestPrincipal(principal: *const principal_mod.Principal) ?*const principal_mod.Principal {
    return if (user_mgmt.isAuthEnabled()) principal else null;
}

/// SONNY-2782: the QUIC and gRPC handlers' write gate, for a program that
/// changes state (`StatementPlan.is_mutation`), as `principal`
/// (`requestPrincipal`): a self-locking CALL, which writes no one graph,
/// needs `gps.writePermitted`; any other change `gps.changePermittedOn` on
/// the graph it changes, by the actions it needs. No principal (authentication
/// disabled): yes.
pub fn requestChangePermitted(
    allocator: std.mem.Allocator,
    principal: ?*const principal_mod.Principal,
    self_locking: bool,
    graph: []const u8,
    actions: write_walk.Actions,
) bool {
    const p = principal orelse return true;
    if (self_locking) return gps.writePermitted(allocator, p);
    return gps.changePermittedOn(allocator, p, graph, actions);
}

/// SONNY-2782: the QUIC and gRPC handlers' read gate
/// (`programReadPermitted`), as `principal` (`requestPrincipal`). No
/// principal (authentication disabled): yes.
pub fn requestReadPermitted(
    allocator: std.mem.Allocator,
    principal: ?*const principal_mod.Principal,
    program: *const ast.Program,
    analysis: *const query_traits.ProgramAnalysis,
    start_graph: []const u8,
    home_graph: []const u8,
) !bool {
    const p = principal orelse return true;
    return programReadPermitted(allocator, p, program, analysis, start_graph, home_graph);
}

// CANARY: REQ=REQ-SONNY-2803-GRAPH-DDL-GATE; FEATURE="GraphRBACEnforcement"; ASPECT=MaySchema; STATUS=TESTED; TEST=tests/test_sonny2803_graph_ddl_gate.zig; OWNER=security; UPDATED=2026-09-26
/// SONNY-2803: may `principal` change `graph`'s schema: CREATE or DROP GRAPH
/// on it, or index or constraint DDL on it? `gps.decide(schema, graph)` must
/// allow, and so must binding it (`mayBind`), the permission USE GRAPH needs.
/// Schema is Admin's builtin permission, or a GPS policy's (`FOR SCHEMA` on
/// the graph or on `*`). No principal: yes, as for `mayBind` (an in-process
/// caller).
///
/// The handlers' only gate for DDL was `gps.writePermitted`, write on the
/// database, so a ReadWrite user refused `USE GRAPH g1` could `DROP GRAPH g1`,
/// and ReadWrite, which has no Schema permission, could create and drop any
/// graph, index or constraint.
pub fn maySchema(principal: ?*const principal_mod.Principal, graph: []const u8) bool {
    const p = principal orelse return true;
    const req = gps.DecisionRequest{
        .principal = p,
        .action = .schema,
        .resource = .{ .graph = graph },
    };
    // smp_allocator: the governance-approved global allocator in src/.
    const decision = gps.decide(std.heap.smp_allocator, &req) catch return false;
    if (decision.kind != .allow) return false;
    return mayBind(p, graph);
}

// CANARY: REQ=REQ-SONNY-3030-CATALOG-DDL-GATE; FEATURE="GraphRBACEnforcement"; ASPECT=MaySchemaDatabase; STATUS=TESTED; TEST=tests/test_sonny3030_catalog_ddl_gate.zig; OWNER=security; UPDATED=2026-09-27
/// SONNY-3030: may `principal` change the schema of the whole database:
/// every graph at once? `gps.decide(schema, graph "*")`: Admin's builtin
/// Schema permission, or a GPS policy `FOR SCHEMA` scoped to `*`. An allow
/// scoped to one graph does not match. SONNY-2753: and a DENY SCHEMA on any
/// graph refuses it, as the change binds that graph too
/// (`gps.schemaPermittedEverywhere`). No principal: yes (an in-process
/// caller).
pub fn maySchemaDatabase(principal: ?*const principal_mod.Principal) bool {
    const p = principal orelse return true;
    // smp_allocator: the governance-approved global allocator in src/.
    return gps.schemaPermittedEverywhere(std.heap.smp_allocator, p);
}

/// SONNY-3030: refuse index and constraint DDL (`Unauthorized`, 42501) unless
/// `maySchema` on `graph`, the graph the statement runs on, and
/// `maySchemaDatabase`. Indexes and constraints are catalogued database-wide,
/// by label, and bind every graph: a `FOR SCHEMA` grant on one graph let its
/// holder drop an index an Admin created from another graph, or add a
/// UNIQUE constraint that refused writes there. Checked before the index or
/// constraint is looked up.
pub fn authorizeCatalogSchemaChange(context: execution.ExecutionContext, graph: []const u8) error{Unauthorized}!void {
    try authorizeSchemaChange(context, graph);
    if (!maySchemaDatabase(context.principal)) return error.Unauthorized;
}

// CANARY: REQ=REQ-SONNY-3033-BATCH-GRAPH-GATE; FEATURE="MultiGraphIsolation"; ASPECT=SessionGraphGate; STATUS=TESTED; TEST=tests/test_sonny3033_batch_graph_gate.zig; OWNER=security; UPDATED=2026-09-27
/// SONNY-3033: the session-graph gate for a path that writes the session's
/// graph without the executor (the `/*+BATCH*/` route), in the order every
/// session graph change takes: internal (`InternalGraph`), then permission
/// (`mayBind`, `Unauthorized`), then existence (`GraphNotFound`). The graph is
/// never created here: that needs CREATE GRAPH and the schema permission.
pub fn requireWritable(principal: ?*const principal_mod.Principal, catalog: *catalog_mod.Catalog, graph: []const u8) error{ InternalGraph, Unauthorized, GraphNotFound }!void {
    try refuseInternal(graph);
    if (!mayBind(principal, graph)) return error.Unauthorized;
    if (!exists(catalog, graph)) return error.GraphNotFound;
}

pub const lost_graph_message = "The schema catalog lists this graph and the store does not have it: restore it from a backup, or remove it with DROP GRAPH";

/// SONNY-2824: what a HELLO does with the graph a connection names.
pub const HelloGraph = enum {
    /// Refused: an internal graph, or one the principal may not bind. The
    /// same answer whether or not the graph exists.
    refused,
    /// It exists: bind it.
    bind,
    /// It does not exist, and the principal may change its schema: create
    /// it, then bind it.
    create,
    /// It does not exist, and the principal may not create it.
    missing,
    /// The catalog lists it and the store does not have it: refused, not
    /// created again empty.
    lost,
};

// CANARY: REQ=REQ-SONNY-2824-HELLO-GRAPH-GATE; FEATURE="GraphRBACEnforcement"; ASPECT=HelloGate; STATUS=TESTED; TEST=tests/test_sonny2824_hello_graph_gate.zig; OWNER=security; UPDATED=2026-09-27
/// SONNY-2824: the gate for the graph a QUIC or gRPC HELLO names, in the
/// order every session graph change takes: internal, then permission
/// (`mayBind`), then existence. A graph that does not exist is created only
/// for a principal that may change its schema (`maySchema`, what CREATE GRAPH
/// needs). Both HELLOs created it for any Admin or ReadWrite role, so a
/// ReadWrite user, which has no schema permission, created any graph it named
/// at connect time. No principal (authentication off): every graph is bound
/// or created, as before.
pub fn helloGraph(principal: ?*const principal_mod.Principal, catalog: *catalog_mod.Catalog, graph: []const u8) HelloGraph {
    refuseInternal(graph) catch return .refused;
    if (!mayBind(principal, graph)) return .refused;
    if (exists(catalog, graph)) return .bind;
    if (lost(catalog, graph)) return .lost;
    if (!maySchema(principal, graph)) return .missing;
    return .create;
}

/// SONNY-2803: refuse DDL on `graph` (`Unauthorized`, 42501) unless
/// `maySchema`. The DDL arms call it before they look at whether the graph,
/// index or constraint exists, so a caller refused learns nothing about what
/// exists.
pub fn authorizeSchemaChange(context: execution.ExecutionContext, graph: []const u8) error{Unauthorized}!void {
    if (!maySchema(context.principal, graph)) return error.Unauthorized;
}

/// Store `graph` as `session`'s graph: null is the default graph. The name is
/// owned by the session's allocator, as `SessionState.deinit` and `reset`
/// expect. On an allocation failure the session keeps its graph.
pub fn set(session: *execution.SessionState, graph: ?[]const u8) std.mem.Allocator.Error!void {
    const copy: ?[]const u8 = if (graph) |g| try session.allocator.dupe(u8, g) else null;
    if (session.graph) |old| session.allocator.free(old);
    session.graph = copy;
    session.graph_chosen = true;
}

// CANARY: REQ=REQ-SONNY-3350-ROUND16-MINORS; FEATURE="GraphRBACEnforcement"; ASPECT=AuthorizeSnapshotRead; STATUS=TESTED; TEST=tests/test_sonny3350_round16_minors.zig; OWNER=security; UPDATED=2026-09-28
/// SONNY-3350 (round 17): may the program running in `context` read
/// `graph`, one of the graphs its statements run on
/// (`graph_store.snapshotUnderReadLocks`)? The checks `change` makes for
/// the USE GRAPH that moves the program there, in its order, and nothing
/// else (no existence check: a graph that is not there has nothing to lock
/// or copy, and the executor reports it). The session's own graph needs
/// none: it was bound at HELLO or by an earlier USE GRAPH.
pub fn authorizeSnapshotRead(context: execution.ExecutionContext, graph: []const u8) error{ InternalGraph, GraphBound, Unauthorized }!void {
    if (std.mem.eql(u8, graph, current(context))) return;
    try refuseInternal(graph);
    if (context.graph_bound) return error.GraphBound;
    if (!mayBind(context.principal, graph)) return error.Unauthorized;
}

/// The graph `context`'s session is on.
pub fn current(context: execution.ExecutionContext) []const u8 {
    const session = context.session_state orelse return graph_store.DEFAULT_GRAPH_NAME;
    return session.graph orelse graph_store.DEFAULT_GRAPH_NAME;
}

// CANARY: REQ=REQ-SONNY-2775-SESSION-GRAPH-GATE; FEATURE="GraphRBACEnforcement"; ASPECT=Change; STATUS=TESTED; TEST=tests/test_sonny2775_session_graph_gate.zig; OWNER=security; UPDATED=2026-09-26
/// Move `context`'s session to `target`, for USE GRAPH, SESSION SET
/// [PROPERTY] GRAPH, SESSION RESET and SESSION CLOSE. On an error the
/// session's graph is unchanged.
///
/// - `.current` (CURRENT_GRAPH, CURRENT_PROPERTY_GRAPH): no change.
/// - `.home` (HOME_GRAPH, HOME_PROPERTY_GRAPH, and what SESSION RESET and
///   SESSION CLOSE return to): the session's DSN-bound graph if it has one,
///   else the default graph.
/// - `.named`: that graph.
///
/// A DSN-bound session stays on its graph: naming another is `GraphBound`,
/// naming its own is a no-op. Otherwise the permission check comes first
/// (`Unauthorized`), so a caller who may not bind a graph does not learn
/// whether it exists, and then the existence check (`GraphNotFound`, 3F000).
pub fn change(context: execution.ExecutionContext, target: GraphTarget) !void {
    const now = current(context);
    const wanted: ?[]const u8 = switch (target) {
        .current => return,
        .home => if (context.graph_bound) now else null,
        .named => |name| blk: {
            try refuseInternal(name);
            break :blk name;
        },
    };
    if (context.graph_bound) {
        if (std.mem.eql(u8, wanted orelse graph_store.DEFAULT_GRAPH_NAME, now)) return;
        return error.GraphBound;
    }
    const graph = wanted orelse graph_store.DEFAULT_GRAPH_NAME;
    if (!mayBind(context.principal, graph)) return error.Unauthorized;
    if (!exists(context.catalog, graph)) return error.GraphNotFound;
    if (context.session_state) |session| try set(session, wanted);
}
