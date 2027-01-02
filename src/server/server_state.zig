const std = @import("std");
const txn_undo_log = @import("../txn_undo_log.zig");
const statement_undo = @import("../statement_undo.zig");
const query_traits = @import("../query/query_traits.zig");
const ast = @import("../gql/ast.zig");
const gsa = @import("../storage/graph_storage_adapter.zig");
const query_audit = @import("query_audit.zig");
const write_walk = @import("../execution/write_walk.zig");
const open_txns = @import("open_txns.zig");

// CANARY: REQ=REQ-SERVER-REFACTOR-001; FEATURE="ServerRefactoring"; ASPECT=SERVER_STATE; STATUS=EXEMPT; OWNER=refactor; UPDATED=2026-01-09
// Phase 3 M3.1 - Server State Management Module (Complete)
// Extracted types: ServerState, SessionConfiguration, CatalogSchema, CatalogGraph, UnionMetrics

/// Value inserted during a transaction with MVCC tracking
pub const ServerStateInsertedValue = struct {
    value: []const u8,
    creator_txn: u64,
    commit_ts: ?u64 = null,
    aborted: bool = false,
};

/// Catalog schema definition for managing database schemas
pub const CatalogSchema = struct {
    name: []const u8,
    created_at: i64,
    created_by: []const u8 = "system",
    description: ?[]const u8 = null,
};

/// Catalog graph definition for managing database graphs
pub const CatalogGraph = struct {
    name: []const u8,
    schema_name: ?[]const u8 = null,
    property_graph: bool = true,
    created_at: i64,
    created_by: []const u8 = "system",
    description: ?[]const u8 = null,
    node_count: u64 = 0,
    edge_count: u64 = 0,
};

// CANARY: REQ=REQ-GRAPH-TYPE-REGISTRY-001; FEATURE="GraphTypeRegistry"; ASPECT=TypeDefinition; STATUS=EXEMPT; OWNER=catalog; UPDATED=2026-01-10
/// Graph type definition for CREATE GRAPH TYPE persistence
pub const GraphTypeDefinition = struct {
    name: []const u8,
    property_graph: bool = true,
    created_at: i64,
    created_by: []const u8 = "system",
    description: ?[]const u8 = null,
    /// Node type definitions (label -> property constraints)
    node_types: ?[]const NodeTypeSpec = null,
    /// Edge type definitions (label -> property constraints, source/target types)
    edge_types: ?[]const EdgeTypeSpec = null,
};

/// Node type specification for graph type definitions
pub const NodeTypeSpec = struct {
    label: []const u8,
    properties: ?[]const PropertySpec = null,
};

/// Edge type specification for graph type definitions
pub const EdgeTypeSpec = struct {
    label: []const u8,
    source_label: ?[]const u8 = null,
    target_label: ?[]const u8 = null,
    properties: ?[]const PropertySpec = null,
};

/// Property specification for node/edge types
pub const PropertySpec = struct {
    name: []const u8,
    type_name: []const u8 = "STRING",
    required: bool = false,
};

/// Session parameter value types for session configuration
pub const SessionParameterValue = union(enum) {
    String: []const u8,
    Graph: []const u8,
    BindingTable: []const u8,
    Value: []const u8,
    Integer: i64,
    Float: f64,
    Boolean: bool,
};

/// Session reset type specifying what to reset in session configuration
pub const SessionResetType = union(enum) {
    AllParameters,
    AllCharacteristics,
    Schema,
    Graph,
    TimeZone,
    Parameter: []const u8,
};

/// Session configuration managing schema, graph, timezone and parameters
pub const SessionConfiguration = struct {
    // Schema settings
    current_schema: ?[]const u8 = null,

    // Graph settings
    current_graph: ?[]const u8 = null,
    property_graph_default: bool = true,

    // CANARY: REQ=REQ-MULTI-TENANT-002; FEATURE="Multi-Tenancy Session"; ASPECT=TenantId; STATUS=TESTED; TEST=geodetestlab/specs/gql_session_management_comprehensive.yml; OWNER=session; UPDATED=2026-01-09
    // Multi-tenancy settings
    tenant_id: ?[]const u8 = null, // Default tenant if not specified in handshake

    // Time zone settings
    time_zone: ?[]const u8 = null,

    // Session parameters (key-value pairs)
    parameters: std.StringHashMap(SessionParameterValue),

    // Allocator for parameter storage
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) SessionConfiguration {
        return .{
            .parameters = std.StringHashMap(SessionParameterValue).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *SessionConfiguration) void {
        // Free all parameter keys and values
        var iterator = self.parameters.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            switch (entry.value_ptr.*) {
                .String => |s| self.allocator.free(s),
                .Graph => |g| self.allocator.free(g),
                .BindingTable => |bt| self.allocator.free(bt),
                else => {},
            }
        }
        self.parameters.deinit();

        // Free schema and graph names if allocated
        if (self.current_schema) |schema| {
            self.allocator.free(schema);
        }
        if (self.current_graph) |graph| {
            self.allocator.free(graph);
        }
        if (self.tenant_id) |tenant| {
            self.allocator.free(tenant);
        }
        if (self.time_zone) |tz| {
            self.allocator.free(tz);
        }
    }

    pub fn setParameter(self: *SessionConfiguration, name: []const u8, value: SessionParameterValue) !void {
        const owned_name = try self.allocator.dupe(u8, name);
        try self.parameters.put(owned_name, value);
    }

    pub fn getParameter(self: *SessionConfiguration, name: []const u8) ?SessionParameterValue {
        return self.parameters.get(name);
    }

    pub fn removeParameter(self: *SessionConfiguration, name: []const u8) void {
        if (self.parameters.fetchRemove(name)) |kv| {
            self.allocator.free(kv.key);
            switch (kv.value) {
                .String => |s| self.allocator.free(s),
                .Graph => |g| self.allocator.free(g),
                .BindingTable => |bt| self.allocator.free(bt),
                else => {},
            }
        }
    }

    pub fn reset(self: *SessionConfiguration, reset_type: SessionResetType) void {
        switch (reset_type) {
            .AllParameters => {
                // Clear all parameters
                var iterator = self.parameters.iterator();
                while (iterator.next()) |entry| {
                    self.allocator.free(entry.key_ptr.*);
                    switch (entry.value_ptr.*) {
                        .String => |s| self.allocator.free(s),
                        .Graph => |g| self.allocator.free(g),
                        .BindingTable => |bt| self.allocator.free(bt),
                        else => {},
                    }
                }
                self.parameters.clearAndFree();
            },
            .AllCharacteristics => {
                // Reset all session characteristics (schema, graph, time zone, etc.)
                if (self.current_schema) |schema| {
                    self.allocator.free(schema);
                    self.current_schema = null;
                }
                if (self.current_graph) |graph| {
                    self.allocator.free(graph);
                    self.current_graph = null;
                }
                if (self.time_zone) |tz| {
                    self.allocator.free(tz);
                    self.time_zone = null;
                }
                self.property_graph_default = true;
            },
            .Schema => {
                if (self.current_schema) |schema| {
                    self.allocator.free(schema);
                    self.current_schema = null;
                }
            },
            .Graph => {
                if (self.current_graph) |graph| {
                    self.allocator.free(graph);
                    self.current_graph = null;
                }
                self.property_graph_default = true;
            },
            .TimeZone => {
                if (self.time_zone) |tz| {
                    self.allocator.free(tz);
                    self.time_zone = null;
                }
            },
            .Parameter => |param_name| {
                self.removeParameter(param_name);
            },
        }
    }
};

/// Union operation metrics tracking input/output rows and hash table size
pub const UnionMetrics = struct {
    left_in: usize,
    right_in: usize,
    out: usize,
    hash_size: ?usize,
};

// Additional imports needed for ServerState (use relative imports since this file is part of geode module)
const execution = @import("../execution.zig");
const node_scan_stream = @import("node_scan_stream.zig");
const authorization_epoch = @import("../security/authorization_epoch.zig");
const acting_identity = @import("acting_identity.zig");
const query_plan_cache = @import("query_plan_cache.zig");
// Note: query_ast_cache type reference is opaque to avoid circular dependency with lib.zig
// The actual type is query_ast_cache.SharedAstCache but we use *anyopaque here
// CANARY: REQ=REQ-ABAC-WIRE-001; FEATURE="ABAC Enforcement"; ASPECT=ServerIntegration; STATUS=IMPL; OWNER=security; UPDATED=2026-11-12
// GAP-0165: Wire ABAC enforcement into server execution paths
const geode_auth = @import("geode_auth");

/// Main server state structure managing all server-side state
/// Extracted from main.zig in Phase 3 M3.2 to enable better modularization
pub const ServerState = struct {
    // SONNY-6596: no per-query memory limit or spill threshold. The
    // executor never spills; the spill-threshold environment variables were
    // read into a field nothing read.
    // Whether to return results inline in RUN_GQL response (vs separate PULL)
    inline_results_enabled: bool = false,
    // Maximum rows to return inline (0 disables the cap; default keeps
    // large row payloads streaming instead of blocking on one huge page)
    inline_results_max_rows: usize = node_scan_stream.default_inline_rows,
    result_ordered: bool = false,
    result_order_keys: []const []const u8 = &.{},
    result_page_index: usize = 0,
    /// I-4: the graphs the statement being served reads
    /// (`session_graph.resultGraphs`), kept with its result; null when not
    /// known (a result taken over from another stream): the session's graph.
    result_graphs: ?[]const []const u8 = null,
    /// What the statement behind the active result changed.
    result_change: query_traits.ProgramChange = .none,
    active_result: bool = false,
    // Optional value-backed result set for protobuf paging.
    active_result_values: ?execution.ExecutionResult = null,
    /// SEC-011: the policies and grants `active_result_values` was authorized
    /// under (`security/authorization_epoch.zig`).
    active_result_epoch: u64 = 0,
    /// The request that opened the active result has stored a change: an
    /// error on a later page must not advise to run it again.
    result_change_stored: bool = false,
    active_node_scan_stream: ?node_scan_stream.NodeScanStream = null,
    /// The user a cluster peer forwarded the result's statement for, whom its
    /// later pages act as; null: the session's own.
    result_identity: ?acting_identity.Identity = null,
    /// What the session holds of the users a cluster peer forwards on it.
    forwarded: acting_identity.Forwarded = .{},
    // Pointer to the shared connection state for cross-stream PULL fallback.
    // Set during stream handler init; null for standalone (non-multiplexed) usage.
    shared_conn: ?*anyopaque = null,
    // SONNY-1835: true when this ServerState drives an ADDITIONAL (sibling) QUIC
    // stream rather than the connection's first/handshake stream. Set at sibling
    // handler init. Used to refuse a sibling that reaches execute with no graph
    // binding (neither inherited from the connection HELLO nor established by its
    // own per-stream HELLO) instead of silently querying the default graph and
    // returning zero rows.
    additional_stream: bool = false,
    // SONNY-1835: set true once this stream has processed its own HELLO. A
    // sibling that never HELLOs and never inherits a binding is refused at
    // execute time; first/handshake streams are never gated on this.
    own_hello_seen: bool = false,
    // Transaction session state: single active txn baseline
    in_txn: bool = false,
    txn_id: u64 = 0,
    /// When transaction `txn_began_id` began, in monotonic milliseconds.
    txn_began_ms: i64 = 0,
    txn_began_id: u64 = 0,
    /// When a request of the transaction's own user last ended, in monotonic
    /// milliseconds: it has been idle since.
    txn_used_ms: i64 = 0,
    /// The message was refused before it ran as anybody (`acting_identity`):
    /// it does not count as a use of the transaction.
    request_refused: bool = false,
    /// A forwarded user is told of a transaction they lost, on a graph or in a
    /// tenant that is not theirs any more: nothing but its end runs there.
    may_only_end_txn: bool = false,
    /// A forwarded user's transaction was undone with a result not fetched to
    /// its end: the next page is refused, not missing. The session's
    /// own user is told by `txn_aborted`.
    result_undone: bool = false,
    /// The open transaction is read-only (BeginRequest.read_only, START
    /// TRANSACTION READ ONLY): a change in it is refused.
    txn_read_only: bool = false,
    // CANARY: REQ=REQ-SONNY-3348-ABORTED-TXN; FEATURE="TransactionManagement"; ASPECT=SessionState; STATUS=TESTED; TEST=tests/test_sonny3348_statement_undo.zig; OWNER=engine; UPDATED=2026-09-29
    // SONNY-3348 (round 18, I2): a statement failed inside the session's
    // explicit transaction, which was rolled back. Until the client ends it
    // (ROLLBACK, or a COMMIT that fails), every statement is refused (25P02,
    // `query_traits.abortedTxnVerdict`). The session left the transaction
    // silently and ran the client's next statements in autocommit.
    txn_aborted: bool = false,
    // SONNY-3348 (round 19, m3): the rollback of the session's transaction
    // could not undo every change (`UndoLog.rollback`'s
    // `error.RollbackIncomplete`). The client's ROLLBACK or COMMIT that ends
    // the transaction reports it (40003), then it is cleared.
    txn_rollback_incomplete: bool = false,
    // CANARY: REQ=REQ-AUDIT-40001-ROLLED-BACK; FEATURE="TransactionManagement"; ASPECT=TimedOutTransaction; STATUS=TESTED; TEST=tests/test_audit_access_ends.zig; OWNER=engine; UPDATED=2026-12-23
    /// The session's transaction ended because its graph was busy (40001), and
    /// so its changes could not be undone at once: they still are to be, by
    /// the session's next request or by `open_txns`. It holds its graph and
    /// its claims until then (`in_txn`), and nothing joins it.
    txn_undo_owed: bool = false,
    /// M-4: held by each request of the session, and by the thread that ends
    /// its transaction between requests (`open_txns`).
    gate: std.Io.Mutex = .init,
    open_txn: open_txns.Entry = .{},
    // CANARY: REQ=REQ-SONNY-2776-TXN-ONE-GRAPH; FEATURE="StatementAuthorization"; ASPECT=TxnGraph; STATUS=TESTED; TEST=tests/test_sonny2776_session_graph_uses.zig; OWNER=security; UPDATED=2026-09-26
    // SONNY-2776: the graph the open transaction changes, owned by
    // `allocator`; null until its first change. A transaction changes one
    // graph: the handlers refuse a change of another (0A000), and COMMIT,
    // ROLLBACK, ROLLBACK TO SAVEPOINT and the teardown take this graph's
    // write lock. They used to take `current_graph`'s, which gRPC never
    // set (so always `default`'s) and QUIC set to the session's latest graph.
    txn_graph: ?[]const u8 = null,
    acting: ?Acting = null,
    /// The tenant of every request that changed something in it, "" for none;
    /// each once, owned like it. A forwarded user may go from one to another.
    txn_tenants: std.ArrayListUnmanaged([]const u8) = .empty,
    /// The changes the open transaction made to `txn_graph`: COMMIT asks
    /// again whether its user may make them (`mayCommitTransaction`).
    txn_actions: write_walk.Actions = .{},
    // CANARY: REQ=REQ-SONNY-2823-SESSION-ENGINE-TXN; FEATURE="TransactionManagement"; ASPECT=SessionState; STATUS=TESTED; TEST=tests/test_sonny2823_session_engine_txn.zig; OWNER=storage; UPDATED=2026-09-26
    // SONNY-2823: the session's engine transaction (R9), opened by the
    // executor on the transaction's first change in a program and committed
    // when that program returns (a ROLLBACK aborts it first). On a thread
    // only while a request of the session runs there (`enterSessionTxn`). It
    // lived in a thread-local until the Geode transaction's COMMIT, which on
    // gRPC and as a statement never ended it, and the next session on the
    // thread joined it. See `graph_storage_adapter.SessionEngineTxn`.
    session_engine_txn: gsa.SessionEngineTxn = .{},
    allocator: std.mem.Allocator,
    // Storage corruption state flags captured at startup (e.g. checksum mismatch on persisted page load).
    storage_checksum_error: bool = false,
    // Original GQL text of the current request.
    query_text: ?[]const u8 = null,
    // MVCC-aware heap of inserted values. commit_ts null => uncommitted.
    inserted_values: std.ArrayList(ServerStateInsertedValue) = undefined,
    global_commit_ts: u64 = 0, // monotonically increasing commit timestamp
    session_snapshot_ts: u64 = 0, // snapshot timestamp captured at BEGIN
    // Aggregation memory metrics (non-PROFILE path instrumentation)
    agg_build_bytes_last: usize = 0,
    agg_emit_bytes_last: usize = 0,

    // Telemetry toggles (env-driven). When enabled, server emits JSON log lines on paging events.
    telemetry_paging: bool = false,

    // Session management state
    session_config: ?SessionConfiguration = null,
    // Execution session state (SESSION SET/RESET/CLOSE)
    exec_session: ?execution.SessionState = null,

    // Index manager for managing database indexes
    index_manager_ptr: ?*anyopaque = null,

    // Index optimizer for query planning
    index_optimizer_ptr: ?*anyopaque = null,

    // Index statistics manager for cost estimation
    index_stats_manager: ?*anyopaque = null,

    // Backup manager for backup/restore operations
    backup_manager: ?*anyopaque = null,

    // Graph state for tracking nodes and edges
    graph_state: ?*struct {
        node_count: u64,
        edge_count: u64,
    } = null,

    // Query plan cache and optimizer for performance optimization
    // Issue #460: Changed from per-connection QueryOptimizer to shared cross-connection optimizer
    query_optimizer: ?*query_plan_cache.SharedQueryOptimizer = null,
    // Query optimizer gating flag (profile/explain always enables it)
    query_optimizer_enabled: bool = false,
    // Parsed AST cache for hot-path query reuse (shared across connections)
    // Type is query_ast_cache.SharedAstCache but we use opaque pointer to avoid circular dependency
    query_ast_cache: ?*anyopaque = null,

    // Catalog management for schemas and graphs
    catalog_schemas: std.HashMap([]const u8, CatalogSchema, std.hash_map.StringContext, std.hash_map.default_max_load_percentage) = undefined,
    catalog_graphs: std.HashMap([]const u8, CatalogGraph, std.hash_map.StringContext, std.hash_map.default_max_load_percentage) = undefined,

    // CANARY: REQ=REQ-GRAPH-TYPE-REGISTRY-001; FEATURE="GraphTypeRegistry"; ASPECT=TypeManagement; STATUS=EXEMPT; OWNER=catalog; UPDATED=2026-01-10
    // Graph type registry for CREATE/DROP GRAPH TYPE persistence
    graph_types: std.HashMap([]const u8, GraphTypeDefinition, std.hash_map.StringContext, std.hash_map.default_max_load_percentage) = undefined,

    // CANARY: REQ=REQ-ABAC-WIRE-002; FEATURE="ABAC Enforcement"; ASPECT=SecurityManager; STATUS=IMPL; OWNER=security; UPDATED=2026-11-12
    // GAP-0165: Security management for RBAC/ABAC - wired into server execution paths
    security_manager: ?*geode_auth.SecurityManager = null,
    current_user_id: ?geode_auth.UserId = null,

    // Authentication state for current session (set by HELLO message handler)
    authenticated_user: ?[]const u8 = null,
    authenticated_password: ?[]const u8 = null,
    // Type is user_management.Role but we use u8 enum value to avoid circular dep
    authenticated_role: ?u8 = null,
    authenticated_auth_version: u64 = 0,
    // AZ-01: the account logged in to (0: not known); a user dropped and
    // created again under the same name is another.
    authenticated_account_id: u64 = 0,
    authenticated_auth_validation_epoch: u64 = 0,
    // Whether the authenticated user must change their password before running queries
    password_reset_required: bool = false,
    // Per-session FLE role requested during HELLO. Owned by ServerState so
    // worker-thread handoff can re-install the role without borrowing from
    // the decoded protobuf packet.
    fle_user_role: ?[]const u8 = null,
    /// What the audit records of this session call it
    /// (`query_audit.sessionTag`); zeros before a HELLO.
    audit_session: [16]u8 = @splat(0),
    /// The open transaction in the audit logs of the graphs it touched.
    audit_txn: ?*query_audit.Transaction = null,

    // CANARY: REQ=REQ-MULTI-GRAPH-004; FEATURE="MultiGraphSupport"; ASPECT=SessionGraph; STATUS=TESTED; TEST=geodetestlab/specs/multi_graph.yml; OWNER=engine; UPDATED=2025-12-20
    // Current graph for this session (set by USE GRAPH command)
    current_graph: ?[]const u8 = null,

    // CANARY: REQ=REQ-DSN-GRAPH-BIND-001; FEATURE="DSNGraphBinding"; ASPECT=SessionGraphBound; STATUS=IMPL; OWNER=engine; UPDATED=2026-03-25
    // When true, this session was bound to a graph via DSN/HELLO and USE GRAPH is rejected
    graph_bound: bool = false,

    pub const NoteError = std.mem.Allocator.Error || error{TooManyTransactionTenants};

    /// SONNY-2776: note that the open transaction changes `graph`; its first
    /// change fixes the transaction's graph.
    ///
    /// SONNY-3134: the transaction graph is held (`holdGraphForTxn`) until
    /// `clearTxnGraph`: DROP GRAPH of it is refused (55006), from any
    /// session. The handlers call this while the request holds the graph's
    /// write lock.
    ///
    /// On an error the change is not remembered: the caller undoes the
    /// transaction, or a right taken away later would not stop its COMMIT.
    pub fn noteTxnWrite(self: *ServerState, graph: []const u8, actions: write_walk.Actions) NoteError!void {
        try self.noteTxnTenant();
        self.txn_actions = self.txn_actions.merge(actions);
        if (self.txn_graph != null) return;
        const graph_store_mod = @import("../graph_store.zig");
        const owned = try self.allocator.dupe(u8, graph);
        errdefer self.allocator.free(owned);
        try graph_store_mod.holdGraphForTxn(owned);
        self.txn_graph = owned;
    }

    /// How many tenants one transaction may change: each is asked for at every
    /// further request of a forwarded user.
    pub const max_txn_tenants = 64;

    fn noteTxnTenant(self: *ServerState) NoteError!void {
        const tenant = (if (self.session_config) |cfg| cfg.tenant_id else null) orelse "";
        for (self.txn_tenants.items) |t| if (std.mem.eql(u8, t, tenant)) return;
        if (self.txn_tenants.items.len >= max_txn_tenants) return error.TooManyTransactionTenants;
        try self.txn_tenants.ensureUnusedCapacity(self.allocator, 1);
        self.txn_tenants.appendAssumeCapacity(try self.allocator.dupe(u8, tenant));
    }

    // CANARY: REQ=REQ-SONNY-2805-TXN-PROGRAM-ORDER; FEATURE="TransactionManagement"; ASPECT=NoteProgram; STATUS=TESTED; TEST=tests/test_sonny2805_txn_sessions.zig; OWNER=engine; UPDATED=2026-12-23
    /// Track the session's transaction after `program` ran. SONNY-2776:
    /// `write_graph` is the graph the program changed (null if it changed
    /// none); the first graph an open transaction changes becomes its graph.
    ///
    /// SONNY-2805: the statements are followed in program order, as the
    /// executor ran them. A COMMIT or ROLLBACK used to end the transaction
    /// whatever came after it: after `COMMIT; START TRANSACTION; ...` the
    /// handler had no transaction and the executor had begun one. The
    /// transaction's id is the undo log's (`leaveSessionTxn`). A transaction
    /// the handler holds and the undo log does not is begun, so its changes
    /// are recorded.
    ///
    /// An error is a change that cannot be remembered, of a transaction that is
    /// still open: the caller fails the request, which undoes it. Without its
    /// graph a transaction would
    /// not hold it against DROP GRAPH, and COMMIT would not ask whether its
    /// user may still make its changes.
    pub fn noteProgram(self: *ServerState, program: *const ast.Program, write_graph: ?[]const u8) NoteError!void {
        var unnoted: ?NoteError = null;
        for (program.statements) |*stmt| {
            self.noteStatement(stmt, write_graph) catch |err| {
                unnoted = err;
            };
            if (!self.in_txn) unnoted = null;
        }
        if (unnoted) |err| return err;
        if (self.in_txn and txn_undo_log.currentThreadTxnId() == 0) txn_undo_log.getGlobalUndoLog(self.allocator).begin();
    }

    /// `program` ran, under the request's lock: commit the engine transaction
    /// it opened (`gsa.settleThreadSessionTxn`), then `noteProgram`.
    pub fn settleProgram(self: *ServerState, program: *const ast.Program, write_graph: ?[]const u8) (NoteError || error{SessionCommitFailed})!void {
        try gsa.settleThreadSessionTxn();
        try self.noteProgram(program, write_graph);
    }

    fn noteStatement(self: *ServerState, stmt: *const ast.Statement, write_graph: ?[]const u8) NoteError!void {
        switch (stmt.*) {
            .StartTransaction => |st| {
                if (st.body == null and !self.in_txn) {
                    self.clearTxnGraph();
                    self.in_txn = true;
                    self.txn_read_only = st.read_only;
                }
            },
            .Commit, .Rollback => self.endTransaction(),
            // SONNY-3026: a PROFILE ran the statement it wraps (the handler
            // refuses one of transaction control; this keeps the bookkeeping
            // honest anyway). An EXPLAIN ran nothing.
            .Profile => |p| try self.noteStatement(p.query, write_graph),
            .Explain => {},
            else => if (self.in_txn and query_traits.isMutatingStatement(stmt)) {
                if (write_graph) |g| try self.noteTxnWrite(g, query_traits.statementActions(stmt));
            },
        }
    }

    /// SONNY-2776: would a change of `graph` make the open transaction change
    /// a second graph?
    pub fn txnWouldSpanGraphs(self: *const ServerState, graph: []const u8) bool {
        if (!self.in_txn) return false;
        const txn_graph = self.txn_graph orelse return false;
        return !std.mem.eql(u8, txn_graph, graph);
    }

    /// SONNY-2776: the graph whose write lock ends the transaction: the graph
    /// it changed, or `fallback` (the session's graph) when it changed none.
    pub fn txnLockGraph(self: *const ServerState, fallback: []const u8) []const u8 {
        return self.txn_graph orelse fallback;
    }

    pub fn clearTxnGraph(self: *ServerState) void {
        if (self.txn_graph) |g| {
            // SONNY-3134: the transaction no longer holds its graph.
            @import("../graph_store.zig").releaseGraphForTxn(g);
            self.allocator.free(g);
        }
        for (self.txn_tenants.items) |t| self.allocator.free(t);
        self.txn_tenants.clearAndFree(self.allocator);
        self.txn_graph = null;
        self.txn_actions = .{};
    }

    /// SONNY-2776: the transaction is over: no transaction id, no graph.
    /// SONNY-3348 (round 19, m3): was the rollback of the transaction the
    /// client now ends incomplete? Cleared.
    pub fn takeRollbackIncomplete(self: *ServerState) bool {
        const incomplete = self.txn_rollback_incomplete;
        self.txn_rollback_incomplete = false;
        return incomplete;
    }

    // CANARY: REQ=REQ-AUDIT-2026-12-22-TXN-TIMEOUT; FEATURE="Transactions"; ASPECT=TransactionAge; STATUS=TESTED; TEST=tests/test_audit_txn_wire.zig; OWNER=transport; UPDATED=2026-12-22
    /// Has the session's transaction been open for `timeout_ms` (0: no limit)?
    pub fn txnPastLimit(self: *const ServerState, timeout_ms: u64) bool {
        const open = self.in_txn and self.txn_id != 0 and !self.txn_aborted;
        return timeout_ms > 0 and (open or self.abortedInTheWay()) and self.txnAgeMs() >= timeout_ms;
    }

    /// Has nobody used it for `timeout_ms` (0: no limit) whose it is?
    pub fn txnIdleFor(self: *const ServerState, timeout_ms: u64) bool {
        return timeout_ms > 0 and self.txnHeld() and self.txnIdleMs() >= timeout_ms;
    }

    /// Is there a transaction for the time limits to end? One a failure
    /// aborted is over for a session of one user; a forwarded user's keeps the
    /// connection's others out.
    pub fn txnHeld(self: *const ServerState) bool {
        return self.in_txn or self.abortedInTheWay();
    }

    /// `query_traits.abortedTxnVerdict` for the session's next statement.
    pub fn abortedTxnVerdict(self: *const ServerState, program: *const ast.Program) query_traits.AbortedTxnVerdict {
        if (self.may_only_end_txn and program.statements.len != 1) return .refuse;
        return query_traits.abortedTxnVerdict(program);
    }

    fn abortedInTheWay(self: *const ServerState) bool {
        return self.txn_aborted and self.forwarded.txn_holder != null;
    }

    /// Before a message is looked at: a forwarded user's transaction idle for
    /// `idle_ms` is over, however busy the connection's others are.
    pub fn endAbandonedTransaction(self: *ServerState, idle_ms: u64) void {
        if (self.forwarded.txn_holder != null and self.txnIdleFor(idle_ms)) self.abortExpiredTransaction();
    }

    pub fn txnIdleMs(self: *const ServerState) u64 {
        return @intCast(@max(0, monoMillis() - self.txn_used_ms));
    }

    pub fn noteTxnUse(self: *ServerState) void {
        self.txn_used_ms = monoMillis();
    }

    fn monoMillis() i64 {
        return @intCast(@import("../graph_store.zig").monoNanosNowPub() / std.time.ns_per_ms);
    }

    pub fn txnAgeMs(self: *const ServerState) u64 {
        return @intCast(@max(0, monoMillis() - self.txn_began_ms));
    }

    /// Round 3 (audit 2026-12-22): the transaction is past a timeout: its
    /// client left it idle, or it is open too long. It is rolled back, as
    /// after a failed statement: the session answers 25P02 until ROLLBACK, or
    /// a COMMIT that fails.
    pub fn abortExpiredTransaction(self: *ServerState) void {
        if (!self.txnHeld()) return;
        std.log.warn("transaction past its timeout rolled back (txn_id={d}, open for {d} ms)", .{ self.txn_id, self.txnAgeMs() });
        self.noteAbortReason("transaction_timeout");
        self.undoTransaction();
    }

    /// Roll back what `txnHeld` says there is, and leave its user to be told.
    /// If it was a forwarded user's, only they are answered so, and the
    /// connection is free for its others. A result left to pull is dropped:
    /// its next page would show what was undone.
    pub fn undoTransaction(self: *ServerState) void {
        const had_result = self.active_result_values != null or self.active_node_scan_stream != null;
        self.resetResult();
        if (self.in_txn) self.rollBackTransaction(self.sessionGraph());
        const forwarded_users = self.forwarded.loseTransaction(self);
        self.txn_aborted = !forwarded_users;
        self.result_undone = had_result and forwarded_users;
    }

    // CANARY: REQ=REQ-AUDIT-FORWARDED-IDENTITY; FEATURE="EnvelopeTrustGate"; ASPECT=ReloginStartsOver; STATUS=TESTED; TEST=tests/test_audit_forwarded_session.zig; OWNER=security; UPDATED=2026-12-24
    /// The session now logs in as `user`. Nothing of somebody else it was
    /// logged in as stays: transaction, result, graph, parameters. With nobody
    /// logged in, an earlier login was ended by a change to its user, and whose
    /// the rest is, is not known.
    pub fn startOverFor(self: *ServerState, user: []const u8) void {
        if (self.authenticated_user) |before| if (std.mem.eql(u8, before, user)) return;
        self.resetResult();
        self.result_undone = false;
        self.rollBackTransaction(self.sessionGraph());
        self.txn_aborted = false;
        self.txn_rollback_incomplete = false;
        self.forwarded.deinit(self.allocator);
        if (self.exec_session) |*s| s.reset();
        if (self.current_graph) |g| self.allocator.free(g);
        self.current_graph = null;
        self.graph_bound = false;
    }

    /// The session's transaction committed: its audit records say so.
    pub fn endAuditTxnAs(self: *ServerState, how: query_audit.Transaction.Ended) void {
        const txn = self.audit_txn orelse return;
        self.audit_txn = null;
        txn.end(how);
    }

    /// Before a COMMIT message commits: true when an audited graph changed
    /// and its log cannot take the record; the transaction is rolled back.
    /// The caller holds no graph lock.
    pub fn refuseUnrecordedCommit(self: *ServerState) bool {
        const txn = self.audit_txn orelse return false;
        txn.prepareCommit() catch {
            txn.reason = "commit_not_recorded";
            self.rollBackTransaction(self.sessionGraph());
            return true;
        };
        return false;
    }

    pub fn endAuditTxn(self: *ServerState) void {
        self.endAuditTxnAs(.aborted);
    }

    /// Why the transaction is about to be rolled back, for its audit record.
    pub fn noteAbortReason(self: *ServerState, reason: []const u8) void {
        if (self.audit_txn) |txn| txn.reason = reason;
    }

    pub fn endTransaction(self: *ServerState) void {
        self.endAuditTxn();
        self.in_txn = false;
        self.txn_undo_owed = false;
        self.txn_id = 0;
        self.txn_read_only = false;
        self.clearTxnGraph();
    }

    /// SONNY-2799, SONNY-2823: what `enterSessionTxn` changed on the thread.
    pub const SessionTxnScope = struct {
        engine: gsa.SessionEngineTxnScope,
        /// The thread's undo-log transaction before (0 for none; another
        /// session's when this one's teardown runs inside that session's
        /// request). `leaveSessionTxn` puts it back.
        prev_undo_txn: u64 = 0,
        /// The user the thread served before (`statement_undo.setThreadUser`).
        prev_user: u64 = 0,
        /// SONNY-3191 (N-4): the hold release the thread had installed
        /// before (`graph_store.setThreadTxnHoldRelease`).
        prev_hold_release: ?@import("../graph_store.zig").TxnHoldRelease = null,
    };

    /// SONNY-3191 (N-4): the executor ended the transaction with a COMMIT or
    /// ROLLBACK statement (`graph_store.releaseThreadTxnHold`): its graph
    /// hold goes now, so the rest of the program can drop the graph.
    fn releaseTxnHoldThunk(ctx: *anyopaque, how: @import("../graph_store.zig").TxnStatementEnd) void {
        const self: *ServerState = @ptrCast(@alignCast(ctx));
        // Here, not after the program: a later statement of it can fail.
        self.endAuditTxnAs(switch (how) {
            .committed => .committed,
            .rolled_back => .rolled_back,
        });
        self.clearTxnGraph();
    }

    // CANARY: REQ=REQ-SONNY-2799-SESSION-UNDO-TXN; FEATURE="TransactionUndoLog"; ASPECT=PerSession; STATUS=TESTED; TEST=tests/test_sonny2805_txn_sessions.zig; OWNER=engine; UPDATED=2026-09-26
    // CANARY: REQ=REQ-SONNY-2823-SESSION-ENGINE-TXN; FEATURE="TransactionManagement"; ASPECT=PerRequestInstall; STATUS=TESTED; TEST=tests/test_sonny2823_session_engine_txn.zig; OWNER=storage; UPDATED=2026-09-26
    /// Make the session's transactions this thread's for one request:
    /// - SONNY-2799: its undo-log transaction (`txn_id`, 0 for none). The
    ///   undo log records each change under the calling thread's
    ///   transaction, and a session's requests run on any worker thread.
    /// - SONNY-2823: its engine transaction (`session_engine_txn`), which
    ///   the executor opens on the transaction's first change in a program
    ///   and commits when that program returns, under the request's lock.
    /// `leaveSessionTxn` takes them back, and gives the thread back what it
    /// held before. Entering again inside the session's own request (a
    /// rollback there) changes nothing.
    pub fn enterSessionTxn(self: *ServerState) SessionTxnScope {
        const engine = gsa.enterSessionEngineTxn(&self.session_engine_txn);
        if (engine.nested) return .{ .engine = engine };
        const prev_undo_txn = txn_undo_log.currentThreadTxnId();
        txn_undo_log.setThreadTxnId(self.txn_id);
        const prev_user = statement_undo.setThreadUser(self.authenticated_user);
        // SONNY-3191 (N-4): a COMMIT or ROLLBACK statement lets the hold go.
        const prev_hold_release = @import("../graph_store.zig").setThreadTxnHoldRelease(.{ .ctx = self, .release = releaseTxnHoldThunk });
        return .{ .engine = engine, .prev_undo_txn = prev_undo_txn, .prev_user = prev_user, .prev_hold_release = prev_hold_release };
    }

    /// After a request, the session's transaction is whatever the undo log's
    /// transaction on this thread is now (a START TRANSACTION, COMMIT or
    /// ROLLBACK in the request moves it); the thread is left with neither of
    /// the session's transactions, for the next session it serves.
    pub fn leaveSessionTxn(self: *ServerState, scope: SessionTxnScope) void {
        self.txn_id = txn_undo_log.currentThreadTxnId();
        if (self.txn_id != 0 and self.txn_id != self.txn_began_id) {
            self.txn_began_id = self.txn_id;
            self.txn_began_ms = monoMillis();
        }
        if (!scope.engine.nested) {
            // A forwarded user's use of theirs is noted by their `Scope`.
            if (self.forwarded.txn_holder == null and !self.request_refused) self.noteTxnUse();
            self.request_refused = false;
            txn_undo_log.setThreadTxnId(scope.prev_undo_txn);
            _ = statement_undo.swapThreadUser(scope.prev_user);
            _ = @import("../graph_store.zig").setThreadTxnHoldRelease(scope.prev_hold_release);
            // The handler's transaction and the undo log's agree after every
            // request. A transaction the undo log no longer has is over. One
            // the handler never took up (a request that failed after its
            // START TRANSACTION ran) is not the session's: its changes stand,
            // as autocommit changes, and its entries go.
            if (self.in_txn and self.txn_id == 0) {
                self.endTransaction();
            } else if (!self.in_txn and self.txn_id != 0) {
                txn_undo_log.getGlobalUndoLog(self.allocator).discardTxn(self.txn_id);
                self.txn_id = 0;
            }
        }
        // SONNY-2823: and no engine transaction outlives the request.
        // SONNY-3027: one still open here outlived the request's write lock:
        // it is aborted, and the transaction it belongs to failed. It is
        // rolled back (under its graph's write lock), so its COMMIT reports
        // the failure rather than keeping changes that were never committed.
        if (gsa.leaveSessionEngineTxn(&self.session_engine_txn, scope.engine) and self.in_txn) {
            self.rollBackTransaction(self.sessionGraph());
            // SONNY-3348 (round 19, m2): and the session is in the aborted
            // transaction until the client ends it; it fell back to
            // autocommit, silently.
            self.txn_aborted = true;
        }
    }

    pub const RequestScope = struct { txn: SessionTxnScope, nested: bool };

    /// `enterSessionTxn` for a request from the client: no other thread ends
    /// the session's transaction until `leaveRequest`.
    pub fn enterRequest(self: *ServerState) RequestScope {
        const nested = gsa.sessionEngineTxnEntered(&self.session_engine_txn);
        if (!nested) {
            self.gate.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
            if (self.txn_undo_owed) _ = self.undoAbandoned(@import("../graph_store.zig").monoNanosNowPub() + open_txns.graph_wait_ns);
        }
        return .{ .txn = self.enterSessionTxn(), .nested = nested };
    }

    pub fn leaveRequest(self: *ServerState, scope: RequestScope) void {
        self.leaveSessionTxn(scope.txn);
        if (scope.nested) return;
        open_txns.note(self);
        self.gate.unlock(std.Io.Threaded.global_single_threaded.io());
    }

    /// SONNY-2823: commit the session's engine transaction, where its undo
    /// transaction commits (the COMMIT RPC). The program that opened it
    /// committed it already; this is the backstop. Called inside the
    /// session's request. SONNY-3031: before the undo transaction commits,
    /// and a failure, or one an earlier request's program left unreported,
    /// fails the COMMIT (`settleThreadSessionTxn`).
    pub fn commitEngineTxn(self: *ServerState) error{SessionCommitFailed}!void {
        _ = self;
        try gsa.settleThreadSessionTxn();
    }

    // CANARY: REQ=REQ-SONNY-2823-SESSION-ENGINE-TXN; FEATURE="TransactionManagement"; ASPECT=RollBack; STATUS=TESTED; TEST=tests/test_sonny2823_session_engine_txn.zig; OWNER=storage; UPDATED=2026-09-26
    /// SONNY-2799: undo the session's transaction (`txn_id`) and end it,
    /// under the write lock of the graph it changed (`fallback_graph` when it
    /// changed none). The caller holds no graph lock.
    ///
    /// SONNY-2823: the session's engine transaction is aborted first, from
    /// any thread and outside a request too (a session's teardown). It was
    /// the thread's, so gRPC could not abort it at all. With no store left
    /// (a teardown after the store's), the transaction is forgotten.
    pub fn rollBackTransaction(self: *ServerState, fallback_graph: []const u8) void {
        _ = self.rollBackTransactionBefore(fallback_graph, null);
    }

    /// `rollBackTransaction`, or false with nothing done when the graph is
    /// not free by `deadline_mono_ns`.
    pub fn rollBackTransactionBefore(self: *ServerState, fallback_graph: []const u8, deadline_mono_ns: ?u64) bool {
        const graph_store_mod = @import("../graph_store.zig");
        if (self.txn_id != 0 or self.session_engine_txn.open) {
            if (graph_store_mod.getCurrentGlobalStore() != null) {
                const lock = lock: {
                    const nested = gsa.undo_goes_first;
                    gsa.undo_goes_first = true;
                    defer gsa.undo_goes_first = nested;
                    const deadline = deadline_mono_ns orelse break :lock graph_store_mod.acquireGraphWriteLock(self.txnLockGraph(fallback_graph));
                    break :lock self.lockForTxnEnd(fallback_graph, deadline) catch return false;
                };
                defer graph_store_mod.releaseGraphLock(lock);
                const scope = self.enterSessionTxn();
                defer self.leaveSessionTxn(scope);
                txn_undo_log.getGlobalUndoLog(self.allocator).rollback(graph_store_mod.getWritableGlobalStore(self.allocator)) catch |err| {
                    // SONNY-3348 (round 19, m3): reported to the client at
                    // its ROLLBACK or COMMIT (`txn_rollback_incomplete`).
                    @import("logging").scoped("server_state").err("transaction rollback could not undo every change", &.{@import("logging").Attr.string("error", @errorName(err))});
                    self.txn_rollback_incomplete = true;
                };
                // SONNY-6529: the session's engine transaction (open when a
                // teardown ends the session mid-request) is ended AFTER the
                // undo, under the lock: the undo's changes joined it and
                // commit with the writes they undo. SONNY-2823 aborted it
                // first; graph-storage 0.4.16's abort undoes the writes,
                // which the store's in-memory copy keeps, and the undo then
                // undid them a second time.
                gsa.endThreadSessionTxn();
            } else {
                txn_undo_log.getGlobalUndoLog(self.allocator).discardTxn(self.txn_id);
                self.session_engine_txn.open = false;
            }
        }
        self.endTransaction();
        return true;
    }

    /// The open transaction, if any, is over because its graph stayed busy.
    /// `ended`: the client was ending it, so nothing more is expected of it;
    /// otherwise it is aborted until the client ends it. The caller holds no
    /// graph lock.
    pub fn abandonTransaction(self: *ServerState, ended: bool) void {
        if (!self.in_txn) return;
        self.txn_undo_owed = true;
        self.txn_aborted = !ended;
    }

    /// Undo an abandoned transaction. False when its graph is not free by
    /// `deadline_mono_ns` (null: wait).
    pub fn undoAbandoned(self: *ServerState, deadline_mono_ns: ?u64) bool {
        if (!self.txn_undo_owed) return true;
        if (!self.rollBackTransactionBefore(self.sessionGraph(), deadline_mono_ns)) return false;
        // The client was told before this was known; its next ROLLBACK or
        // COMMIT reports it.
        if (self.txn_rollback_incomplete) self.txn_aborted = true;
        return true;
    }

    /// Does a transaction take part in what the session sends next?
    pub fn txnOpen(self: *const ServerState) bool {
        return self.in_txn and !self.txn_undo_owed;
    }

    /// Before the session runs something new: a transaction the client has
    /// ended already (COMMIT's 40001) is undone first. When its graph stays
    /// busy until the deadline, only this request fails: the client has
    /// nothing left to end.
    pub fn settleEnded(self: *ServerState, deadline_mono_ns: u64) error{LastTransactionNotUndone}!void {
        if (self.txn_aborted) return;
        if (!self.undoAbandoned(deadline_mono_ns)) return error.LastTransactionNotUndone;
    }

    /// Why the session may not begin a transaction, or null. Waits as
    /// `settleEnded`.
    pub fn refuseBegin(self: *ServerState, deadline_mono_ns: u64) ?anyerror {
        self.settleEnded(deadline_mono_ns) catch |err| return err;
        if (self.txn_aborted) return if (self.txn_undo_owed) error.TransactionBeingUndone else error.TransactionAborted;
        return if (self.in_txn) error.TransactionAlreadyActive else null;
    }

    /// The write lock to end the session's transaction under, by the deadline.
    /// Of a graph that is not there (nothing was changed): the store's, as
    /// `acquireGraphWriteLock`.
    pub fn lockForTxnEnd(self: *const ServerState, fallback_graph: []const u8, deadline_mono_ns: u64) error{Deadline}!@import("../graph_store.zig").GraphLockHandle {
        const graph_store_mod = @import("../graph_store.zig");
        // The graph's lock is taken under the store's, which has no deadline.
        while (!graph_store_mod.tryAcquireStoreLock()) {
            if (graph_store_mod.monoNanosNowPub() >= deadline_mono_ns) return error.Deadline;
            std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(1), .awake) catch {}; // error-policy: A — an early wake only asks again sooner.
        }
        graph_store_mod.releaseStoreLock();
        return graph_store_mod.acquireGraphWriteLockCancelable(self.txnLockGraph(fallback_graph), deadline_mono_ns) catch |err| {
            if (err != error.GraphNotFound) return error.Deadline;
            graph_store_mod.acquireStoreWriteLockCancelable(deadline_mono_ns) catch return error.Deadline;
            return .{ .managed_graph = null, .is_write = true, .holds_global_store_lock = true, .global_lock_is_exclusive = true };
        };
    }

    /// SONNY-2776: the session's graph: the executor session's, or
    /// `current_graph` (the copy QUIC syncs; gRPC never sets it).
    // CANARY: REQ=REQ-SONNY-6334-FLE-REQUEST-CONTEXT; FEATURE="FieldLevelEncryption"; ASPECT=OneRequestContextForQuicAndGrpc; STATUS=TESTED; TEST=tests/test_sonny6334_fle_authorization.zig; OWNER=security; UPDATED=2026-11-11
    /// SONNY-6334: the session's request context on this thread, for the
    /// FLE reads made outside the executor's active context (the result
    /// encoding) and for audit events: the tenant (GAP-0281/0282), the FLE
    /// role its HELLO named, and the GPS decrypt_field gate for its
    /// authenticated principal, asked live (policy changes and USE GRAPH
    /// count). QUIC and gRPC both install it at the start of every request
    /// that runs or encodes a statement, and `clearRequestThreadState` on
    /// every exit, so a pooled thread never carries one request's role into
    /// the next. `self` must outlive the request (both keep the session's
    /// state for its lifetime).
    pub fn installRequestThreadState(self: *const ServerState) void {
        authorization_epoch.beginRequest();
        const fle_integration = @import("../fle_integration.zig");
        const audit_mod = @import("../security/audit.zig");
        const tenant = if (self.session_config) |cfg| cfg.tenant_id else null;
        fle_integration.setCurrentTenantId(tenant);
        audit_mod.setCurrentAuditTenantId(tenant);
        fle_integration.setCurrentUserRole(self.effectiveFleRole());
        fle_integration.setCurrentPlaintextGate(.{ .ctx = self, .allows = sessionAllowsDecrypt });
    }

    // CANARY: REQ=REQ-SONNY-6341-FLE-ROLE-BINDING; FEATURE="FieldLevelEncryption"; ASPECT=FleRoleBoundToPrincipal; STATUS=TESTED; TEST=tests/test_sonny6341_fle_role_binding.zig; OWNER=security; UPDATED=2026-11-12
    /// SONNY-6341: the FLE role this session's requests act under: the one
    /// its HELLO named, when the authenticated user holds it (an Admin's
    /// `CALL geode.fle.grantRole`, `security/fle_role_grants.zig`); else
    /// none, and encrypted fields read as for a role not in their list.
    /// Asked for every request, so a grant or revoke counts from the next
    /// one. With authentication off every session is an implicit admin and
    /// keeps the role it named; `--insecure-allow-all` bypasses this as it
    /// bypasses all authorization. The Admin builtin role holds no FLE role
    /// implicitly: an Admin grants one to itself, audited, like to anyone.
    pub fn effectiveFleRole(self: *const ServerState) ?[]const u8 {
        const role = self.fle_user_role orelse return null;
        const user_mgmt = @import("../security/user_management.zig");
        const gps = @import("../security/gps.zig");
        const fle_role_grants = @import("../security/fle_role_grants.zig");
        if (!user_mgmt.isAuthEnabled() or gps.isInsecureAllowAll()) return role;
        const user = self.authenticated_user orelse return null;
        if (fle_role_grants.holds(user, role)) return role;
        return null;
    }

    /// SONNY-6341: at HELLO, a named FLE role the user does not hold is an
    /// `access_denied` audit event (user, requested role); the session goes
    /// on with no FLE role, so a client that always sends one still
    /// connects. Called once per HELLO by both transports.
    pub fn auditUnheldFleRole(self: *const ServerState) void {
        const requested = self.fle_user_role orelse return;
        if (self.effectiveFleRole() != null) return;
        const audit_mod = @import("../security/audit.zig");
        var buf: [192]u8 = undefined;
        const details = std.fmt.bufPrint(&buf, "fle role not held: {s}", .{requested}) catch "fle role not held";
        audit_mod.logSecurityGraphEvent(self.allocator, .{
            .event_type = .access_denied,
            .action = "fle_role",
            .username = self.authenticated_user orelse "",
            .details = details,
            .result_failure = true,
        });
        @import("logging").scoped("server_state").warn("HELLO named an FLE role the user does not hold; the session has no FLE role", &.{@import("logging").Attr.string("user", self.authenticated_user orelse "")});
    }

    /// SONNY-6334: undoes `installRequestThreadState`.
    pub fn clearRequestThreadState() void {
        authorization_epoch.endRequest();
        const fle_integration = @import("../fle_integration.zig");
        const audit_mod = @import("../security/audit.zig");
        fle_integration.clearCurrentThreadState();
        audit_mod.setCurrentAuditTenantId(null);
    }

    /// GPS decrypt_field for the session's authenticated principal on its
    /// graph. With authentication off every session is an implicit admin;
    /// with it on, an unauthenticated session is refused.
    fn sessionAllowsDecrypt(ctx: ?*const anyopaque) bool {
        const fle_integration = @import("../fle_integration.zig");
        const user_mgmt = @import("../security/user_management.zig");
        const principal_derive = @import("../security/principal_derive.zig");
        const self: *const ServerState = @ptrCast(@alignCast(ctx orelse return false));
        if (!user_mgmt.isAuthEnabled()) return true;
        const username = self.authenticated_user orelse return false;
        const role_raw = self.authenticated_role orelse return false;
        const role_names = [_][]const u8{@tagName(@as(user_mgmt.Role, @enumFromInt(role_raw)))};
        const graph = self.sessionGraph();
        const principal = principal_derive.derivePrincipal(.{
            .username = username,
            .role_names = &role_names,
            .tenant_id = if (self.session_config) |cfg| cfg.tenant_id else null,
            .active_graph = graph,
            .auth_version = self.authenticated_auth_version,
            .account_id = self.authenticated_account_id,
            .auth_method = .password,
            .source = .internal_service,
        });
        return fle_integration.decryptAllowedFor(&principal, graph);
    }

    pub fn sessionGraph(self: *const ServerState) []const u8 {
        const graph_store_mod = @import("../graph_store.zig");
        if (self.exec_session) |*sess| return sess.graph orelse graph_store_mod.DEFAULT_GRAPH_NAME;
        return self.current_graph orelse graph_store_mod.DEFAULT_GRAPH_NAME;
    }

    pub fn setResultGraphs(self: *ServerState, graphs: ?[]const []const u8) void {
        if (self.result_graphs) |old| execution.session_graph.freeResultGraphs(self.allocator, old);
        self.result_graphs = graphs;
        self.result_change = .none;
    }

    // CANARY: REQ=REQ-AUDIT-I-4-RESULT-RECHECK; FEATURE="GraphRBACEnforcement"; ASPECT=PageGate; STATUS=TESTED; TEST=tests/test_audit_access_review.zig; OWNER=security; UPDATED=2026-12-22
    /// I-4: may the session's user, as the grants and policies are now, still
    /// read the graphs its active result comes from? Asked before each page.
    pub fn mayReadResult(self: *const ServerState) bool {
        var role_name: [1][]const u8 = undefined;
        const principal = switch (self.liveUser(&role_name)) {
            .any => return true,
            .none => return false,
            .user => |p| p,
        };
        const own_graph = [_][]const u8{self.sessionGraph()};
        return execution.session_graph.resultPermitted(self.allocator, &principal, self.result_graphs orelse &own_graph);
    }

    // CANARY: REQ=REQ-AUDIT-ACCESS-COMMIT-RECHECK; FEATURE="GraphRBACEnforcement"; ASPECT=CommitGate; STATUS=TESTED; TEST=tests/test_audit_access_running.zig; OWNER=security; UPDATED=2026-12-22
    /// May the session's user, as the grants and policies are now, still make
    /// the changes the open transaction made to its graph? Asked by COMMIT; a
    /// no rolls it back.
    /// The role is the session's: `RequestAccess` has checked the account, whose
    /// version every role change moves.
    pub fn mayCommitTransaction(self: *const ServerState) bool {
        const graph = self.txn_graph orelse return true;
        var role_name: [1][]const u8 = undefined;
        const principal = switch (self.liveUser(&role_name)) {
            .any => return true,
            .none => return false,
            .user => |p| p,
        };
        const graphs = [_][]const u8{graph};
        return execution.session_graph.resultPermitted(self.allocator, &principal, &graphs) and
            execution.session_graph.requestChangePermitted(self.allocator, &principal, false, graph, self.txn_actions);
    }

    pub const SessionAuth = enum { ok, missing, invalidated };

    const Login = struct { user: ?[]const u8, role: ?u8, account_id: u64, auth_version: u64, tenant: ?[]const u8 };

    /// While a request acts as a user a cluster peer forwarded
    /// (`acting_identity`): the login of the peer, borrowed from the scope, and
    /// the forwarded user's account here (`user_mgmt.Standing.number`).
    pub const Acting = struct { peer: Login, account: u64 };

    /// The statement's user is over: its transaction is undone, its result
    /// dropped.
    pub fn undoTransactionAndResult(self: *ServerState, reason: []const u8) void {
        self.noteAbortReason(reason);
        if (self.txnHeld()) self.undoTransaction() else self.resetResult();
    }

    /// Is the session's account (not only its name) still the one that logged
    /// in, unchanged, and may it keep its tenant? Judges only; the caller ends
    /// a session that is not. `epoch` is the change counter this was last
    /// answered for, and moves on a yes. A request for a forwarded user needs
    /// the peer's login and the user's account and tenant.
    pub fn sessionAuth(self: *const ServerState, gpa: std.mem.Allocator, epoch: *u64) !SessionAuth {
        const user_mgmt = @import("../security/user_management.zig");
        if (!user_mgmt.isAuthEnabled()) return .ok;
        const tenant = if (self.session_config) |cfg| cfg.tenant_id else null;
        const login: Login = if (self.acting) |a| a.peer else .{
            .user = self.authenticated_user,
            .role = self.authenticated_role,
            .account_id = self.authenticated_account_id,
            .auth_version = self.authenticated_auth_version,
            .tenant = tenant,
        };
        const username = login.user orelse return .missing;
        if (login.auth_version == 0) return .ok;
        const checked = epoch.*;
        if (!try user_mgmt.isSessionAuthCurrentCached(username, login.account_id, login.auth_version, epoch)) return .invalidated;
        if (epoch.* == checked) return .ok;
        // AZ-03: something changed since the last check: the tenant too. The
        // epoch is taken back when it could not be read, to be checked again.
        errdefer epoch.* = checked;
        if (!try mayKeepTenant(gpa, username, login.role, login.tenant)) return .invalidated;
        const acting = self.acting orelse return .ok;
        const user = self.authenticated_user orelse return .missing;
        const standing = try user_mgmt.standing(user);
        if (standing != .refused and standing.number() == acting.account and try mayKeepTenant(gpa, user, self.authenticated_role, tenant)) return .ok;
        // The session goes on, so it is to be asked again.
        epoch.* = checked;
        return .invalidated;
    }

    fn mayKeepTenant(gpa: std.mem.Allocator, user: []const u8, role: ?u8, tenant: ?[]const u8) !bool {
        const user_mgmt = @import("../security/user_management.zig");
        const is_admin = if (role) |r| @as(user_mgmt.Role, @enumFromInt(r)) == .Admin else false;
        return @import("../security/tenant_binding.zig").sessionMayKeepTenant(gpa, user, is_admin, tenant);
    }

    // CANARY: REQ=REQ-AUDIT-C-1-CHECK-AFTER-WAIT; FEATURE="StatementAuthorization"; ASPECT=RequestAccess; STATUS=TESTED; TEST=tests/test_audit_access_waiting.zig; OWNER=security; UPDATED=2026-12-23
    /// C-1: what a request was let in for, to be asked again after a wait
    /// (`request_check`). Made before the request's first check, so that no
    /// change falls between the two.
    pub const RequestAccess = struct {
        const request_check = @import("../security/request_check.zig");
        const Principal = @import("../security/principal.zig").Principal;

        check: request_check.Check = .{ .judge = judge },
        state: *const ServerState,
        /// `authenticated_auth_validation_epoch`, kept here: a group-commit
        /// worker may ask while the session's own thread waits.
        auth_epoch: u64,
        /// The same, for the account alone (`.account`).
        account_epoch: u64,
        policies: u64,
        attributes: u64,
        principal: ?*const Principal = null,
        change: ?struct { graph: []const u8, self_locking: bool, actions: write_walk.Actions } = null,
        read: ?struct {
            program: *const @import("../gql/ast.zig").Program,
            analysis: *const query_traits.ProgramAnalysis,
            start_graph: []const u8,
            home_graph: []const u8,
        } = null,
        /// It ends the session's transaction with a COMMIT.
        commits: bool = false,
        commit_asked: bool = false,

        pub fn init(state: *const ServerState) RequestAccess {
            return .{
                .state = state,
                .auth_epoch = state.authenticated_auth_validation_epoch,
                .account_epoch = state.authenticated_auth_validation_epoch,
                .policies = policyVersion(),
                .attributes = attributeVersion(),
            };
        }

        fn policyVersion() u64 {
            return @import("../security/policy_version.zig").getPolicyVersion();
        }

        fn attributeVersion() u64 {
            return @import("user_attr_store").generation();
        }

        fn askAccount(self: *const RequestAccess, gpa: std.mem.Allocator, epoch: *u64) !void {
            return switch (try self.state.sessionAuth(gpa, epoch)) {
                .ok => {},
                .missing => error.Unauthenticated,
                .invalidated => error.SessionInvalidated,
            };
        }

        fn judge(check: *request_check.Check, how: request_check.How) anyerror!void {
            const self: *RequestAccess = @fieldParentPtr("check", check);
            const user_mgmt = @import("../security/user_management.zig");
            // smp_allocator: a worker may ask, and the request's allocator is
            // its own thread's.
            const gpa = std.heap.smp_allocator;
            if (how == .account) return self.askAccount(gpa, &self.account_epoch);
            const auth_now = user_mgmt.authInvalidationEpoch();
            const policies = policyVersion();
            const attributes = attributeVersion();
            const moved = how == .afresh or auth_now != self.auth_epoch or policies != self.policies or attributes != self.attributes;
            if (moved) {
                var epoch = if (how == .afresh) auth_now -% 1 else self.auth_epoch;
                try self.askAccount(gpa, &epoch);
            }
            try @import("../execution/tenancy.zig").refuseDroppingTenant(if (self.state.session_config) |cfg| cfg.tenant_id else null);
            if (moved) {
                if (self.change) |c| {
                    if (!execution.session_graph.requestChangePermitted(gpa, self.principal, c.self_locking, c.graph, c.actions)) return error.Unauthorized;
                }
                if (self.read) |r| {
                    if (!try execution.session_graph.requestReadPermitted(gpa, self.principal, r.program, r.analysis, r.start_graph, r.home_graph)) return error.Unauthorized;
                }
            }
            if (self.commits and (moved or !self.commit_asked)) {
                if (!self.state.mayCommitTransaction()) return error.TransactionNotPermitted;
                self.commit_asked = true;
            }
            self.auth_epoch = auth_now;
            self.policies = policies;
            self.attributes = attributes;
        }
    };

    const LiveUser = union(enum) { any, none, user: @import("../security/principal.zig").Principal };

    /// The principal the session's requests are authorized as now. `.any`
    /// when nothing is to be asked: authentication is off, or a federation
    /// peer, whose statement ran as the principal it forwarded.
    fn liveUser(self: *const ServerState, role_name: *[1][]const u8) LiveUser {
        const user_mgmt = @import("../security/user_management.zig");
        if (!user_mgmt.isAuthEnabled()) return .any;
        const username = self.authenticated_user orelse return .none;
        if (@import("../distributed/principal_envelope.zig").shouldTrustEnvelope(username)) return .any;
        role_name[0] = @tagName(@as(user_mgmt.Role, @enumFromInt(self.authenticated_role orelse return .none)));
        return .{ .user = @import("../security/principal_derive.zig").derivePrincipal(.{
            .username = username,
            .role_names = role_name,
            .tenant_id = if (self.session_config) |cfg| cfg.tenant_id else null,
            .active_graph = self.sessionGraph(),
            .auth_version = self.authenticated_auth_version,
            .account_id = self.authenticated_account_id,
            .auth_method = .password,
            .source = .internal_service,
        }) };
    }

    /// Why a result's rows may not be sent (`accessLost`).
    pub const Refusal = struct { code: []const u8, message: []const u8 };

    /// The refusal of a result whose statement left `change` behind. A stored
    /// change stays, and the client is told, so that it does not repeat it.
    pub fn accessLost(change: query_traits.ProgramChange, comptime code: []const u8, comptime message: []const u8) Refusal {
        return .{ .code = code, .message = if (change == .stored) message ++ ". The statement's change is stored: do not repeat it" else message };
    }

    pub fn resetResult(self: *ServerState) void {
        if (self.active_result_values) |*res| {
            res.deinit(self.allocator);
            self.active_result_values = null;
        }
        if (self.active_node_scan_stream) |*stream| {
            stream.deinit();
            self.active_node_scan_stream = null;
        }
        if (self.result_identity) |*id| id.deinit(self.allocator);
        self.result_identity = null;
        for (self.result_order_keys) |key| {
            self.allocator.free(key);
        }
        self.result_order_keys = &.{};
        self.setResultGraphs(null);
        self.result_ordered = false;
        self.result_page_index = 0;
        self.active_result = false;
        self.result_change_stored = false;
        if (self.query_text) |qt| self.allocator.free(qt);
        self.query_text = null;
    }

    // R3 (2026-04-22): teardown hook for the QUIC stream-close path.
    //
    // A QUIC stream may close with an in-flight transaction (client
    // disconnects mid-chunk during the 16-worker ingest workload, or a
    // spurious FIN from the QUIC library).  Without this hook,
    // `state.in_txn` stays true and the process-global undo log keeps
    // the orphaned entries — a subsequent BEGIN on a reused session sees
    // "transaction already in progress" and a later `begin()` from any
    // session would wipe them (aliased with R1).
    //
    // Contract:
    //   - If `in_txn`, roll back the undo log against the caller's
    //     `store` honouring the mutex tier order (per-graph write lock
    //     first, per CLAUDE.md's lock ordering table).  When the store
    //     is null (no adapter wired up, e.g. in unit tests), skip the
    //     store-side rollback but still clear the undo log entries that
    //     belong to this session's thread so they don't leak.
    //   - Clear `in_txn` / `txn_id`.
    //   - Log an audit warning (`orphan-txn rolled back on stream close`).
    //   - Safe to call when no transaction is in flight — returns
    //     cleanly without side effects.
    //
    // The hook is driven from every QUIC stream-close path: the handler
    // cleanup in `handleAdditionalStream`, the per-stream cleanup in
    // `handleQuicConnection`, and `invalidateAuthenticatedSession` in
    // `quic_connection_handler.zig`.
    pub fn tearDownForStreamClose(
        self: *ServerState,
        store: ?*@import("../graph_store.zig").GraphStore,
    ) !void {
        if (!self.in_txn and !self.session_engine_txn.open) return;

        const orphan_txn_id = self.txn_id;
        // SONNY-2776: the graph the transaction changed.
        std.log.warn("orphan-txn rolled back on stream close (txn_id={d}, graph={s})", .{
            orphan_txn_id,
            self.txnLockGraph(self.sessionGraph()),
        });

        if (store == null) {
            // No store — just purge the undo entries that belong to the
            // orphaned transaction so they don't leak or get picked up
            // by a peer transaction's rollback.
            // SONNY-2799: this transaction's entries only (`txn_id` is its
            // undo-log id); `clear()` wiped every session's.
            txn_undo_log.getGlobalUndoLog(self.allocator).discardTxn(orphan_txn_id);
            self.session_engine_txn.open = false;
            self.endTransaction();
            return;
        }
        // SONNY-2823: through `rollBackTransaction`, which also aborts the
        // session's engine transaction (the teardown left it open on the
        // stream's pooled thread) and takes the transaction graph's write
        // lock (lock tier 1 before the undo log).
        self.rollBackTransaction(self.sessionGraph());
    }
};

// CANARY: REQ=REQ-SERVER-REFACTOR-001B; FEATURE="ServerRefactoring"; ASPECT=SERVER_STATE_STRUCT; STATUS=EXEMPT; OWNER=refactor; UPDATED=2025-11-14
// Phase 3 M3.2 - ServerState struct extraction from main.zig
// Extracted complete ServerState struct with all dependencies resolved
