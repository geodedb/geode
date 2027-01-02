const std = @import("std");
const read_budget = @import("../read_budget.zig");
const builtin = @import("builtin");
const ast = @import("../gql/ast.zig");
const eval = @import("../eval.zig");
const order_key_columns = @import("order_key_columns.zig");
const write_budget = @import("../write_budget.zig");
const graph_store = @import("../graph_store.zig");
// GAP-0840: shared strict-tenancy decision (opt-in rejection of unscoped reads).
const tenancy = @import("tenancy.zig");
const tenant_visibility = @import("tenant_visibility.zig");
/// SONNY-6606 (1): SHOW TABLES lists the session graph's labels, as db.labels.
const meta_dispatch = @import("meta_dispatch.zig");
const value_types = @import("../value_types.zig");

// Zig 0.16 compat: Io.Dir.realpathAlloc removed. Build an absolute path by joining cwd with the relative tmp sub_path.
fn tmpDirRealpathAlloc(allocator: std.mem.Allocator, tmp_sub_path: []const u8) ![]u8 {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = std.process.currentPath(std.Io.Threaded.global_single_threaded.io(), &cwd_buf) catch return error.GetCwdFailed;
    var actual_len = cwd_len;
    while (actual_len > 0 and cwd_buf[actual_len - 1] == 0) : (actual_len -= 1) {}
    return std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/{s}", .{ cwd_buf[0..actual_len], tmp_sub_path });
}

// Import from parent execution module
const execution = @import("../execution.zig");
const ExecutionResult = execution.ExecutionResult;
const ExecutionContext = execution.ExecutionContext;
const admin_ddl = @import("admin_ddl.zig");
const session_graph = @import("session_graph.zig");
const catalog_mod = @import("../schema/catalog.zig");
const planned_read_runtime = @import("planned_read_runtime.zig");
const result_utils = @import("result_utils.zig");
const value_utilities = @import("value_utilities.zig");
const row_region = @import("row_region.zig");

// Import helper functions used by statement handlers
const getCatalog = execution.getCatalog;
const checkBudgets = execution.checkBudgets;
const executeStatementWithContext = execution.executeStatementWithContext;

// Local type aliases
const Value = value_types.Value;
const Env = value_types.Env;

/// CLOCK_MONOTONIC nanoseconds (GAP-0868: real PROFILE wall-clock timing).
/// Same compat pattern as graph_storage_adapter.monoNanosNow.
fn monoNanosNow() u64 {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    if (comptime builtin.os.tag == .linux) {
        _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    } else {
        _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    }
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

// CANARY: REQ=REQ-EXEC-REFACTOR-007; FEATURE="ExecutionRefactoring"; ASPECT=STATEMENT_HANDLERS; STATUS=EXEMPT; OWNER=refactor; UPDATED=2025-10-17
// Extracted statement handlers (SHOW, FOR, VALUES, EXPLAIN, PROFILE) from execution.zig for better modularity (M1 Phase 7)

pub fn executeShow(allocator: std.mem.Allocator, s: ast.ShowStatement, context: ExecutionContext) !ExecutionResult {
    // M2: Get catalog from context via dependency injection
    const cat = getCatalog(allocator, context);
    const writable_store = graph_store.getWritableGlobalStore(allocator);
    var read_session = try graph_store.QueryReadSession.initIfAvailable(allocator, writable_store);
    defer if (read_session) |*session| session.deinit();
    const read_store: *graph_store.GraphStore = if (read_session) |*session|
        session.store()
    else
        writable_store;

    const column_list = switch (s.show_type) {
        .indexes => &[_][]const u8{ "name", "type", "table", "columns" },
        .constraints => &[_][]const u8{ "name", "type", "table", "columns" },
        .tables => &[_][]const u8{ "name", "type" },
        .graphs => &[_][]const u8{"name"},
        .procedures => &[_][]const u8{ "name", "signature" },
        .functions => &[_][]const u8{ "name", "signature", "return_type" },
        .users => return admin_ddl.executeShowUsers(allocator, context),
        .roles => return admin_ddl.executeShowRoles(allocator, context),
        .permissions => return admin_ddl.executeShowPermissions(allocator, s.target, context),
        .version => return admin_ddl.executeShowVersion(allocator),
        .capabilities => return admin_ddl.executeShowCapabilities(allocator),
        // CANARY: REQ=REQ-DIST-SHOW-CLUSTER-STATUS; FEATURE="SHOW CLUSTER STATUS"; ASPECT=ShowDispatch; STATUS=TESTED; TEST=tests/test_show_cluster_status.zig; OWNER=distributed; UPDATED=2026-05-26
        // Early-return: cluster_status builds its own columns / rows from the
        // global ClusterCoordinator pointer rather than the catalog, so it
        // does not pass through the catalog-locked column-and-row builder
        // below.
        .cluster_status => return admin_ddl.executeShowClusterStatus(allocator, context),
        // GPS policy DDL (Phase 4): SHOW POLICIES returns empty result set until
        // Phase 5 wires the persistent catalog.  Column schema matches Phase 5 plan.
        // SONNY-2732: `valid` is false for a stored policy whose expression no
        // longer compiles (kept fail-closed until rewritten).
        .policies => &[_][]const u8{ "name", "graph", "actions", "enabled", "valid", "using" },
        // SONNY-1333: SHOW GRANTS builds its own rows (policies, then the
        // stored per-graph grants) outside the catalog lock: reading the
        // grants takes the security graph's locks.
        .grants_for => return admin_ddl.executeShowGrants(allocator, s.target, context),
    };

    // Allocate and copy column names
    var columns = try allocator.alloc([]const u8, column_list.len);
    for (column_list, 0..) |col, i| {
        columns[i] = try allocator.dupe(u8, col);
    }

    // Build rows based on show type
    var rows_list = std.ArrayList([]Value).empty;

    // Phase 3: Shared lock for SHOW (read-only, allows concurrent access)
    cat.rwlock.lockSharedUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer cat.rwlock.unlockShared(std.Io.Threaded.global_single_threaded.io());

    switch (s.show_type) {
        .indexes => {
            // CANARY: REQ=REQ-GPS-METADATA-003; FEATURE="GPS Metadata Isolation"; ASPECT=ShowIndexesFilter; STATUS=TESTED; TEST=tests/test_gps_metadata_filtering.zig; OWNER=security; UPDATED=2026-05-20
            // Task 3-8: Gate SHOW INDEXES by tenant + active graph. When the
            // execution context carries a Principal with an active_graph, verify
            // the principal can bind that graph via gps.decide(.bind_graph). If
            // denied, return an empty result. When principal is null
            // (legacy/test paths) the bind check is skipped.
            // CANARY: REQ=REQ-SONNY-1319-GRAPH-SCOPED-CATALOG; FEATURE="SchemaCatalog"; ASPECT=ShowGraphScope; STATUS=TESTED; TEST=tests/test_sonny1319_graph_scoped_catalog.zig; OWNER=catalog; UPDATED=2026-11-11
            // SONNY-1319: only the session's graph's catalog is listed (its own
            // rows and the engine-wide ones), not every graph's.
            const gps_mod_idx = @import("../security/gps.zig");
            const active_graph_idx: ?[]const u8 = if (context.session_state) |ss| ss.graph else null;
            const idx_allowed = blk: {
                if (context.principal) |princ| {
                    if (active_graph_idx) |graph| {
                        const req_bind = gps_mod_idx.DecisionRequest{
                            .principal = princ,
                            .action = .bind_graph,
                            .resource = .{ .graph = graph },
                        };
                        const decision = try gps_mod_idx.decide(std.heap.smp_allocator, &req_bind);
                        break :blk decision.kind == .allow;
                    }
                }
                break :blk true;
            };
            if (idx_allowed) {
                const show_graph = session_graph.current(context);
                var iter = cat.indexes.iterator();
                while (iter.next()) |entry| {
                    const info = entry.value_ptr.*;
                    if (!catalog_mod.rowInGraph(info.graph, show_graph)) continue;
                    var row = try allocator.alloc(Value, 4);
                    row[0] = Value{ .Str = try allocator.dupe(u8, info.name) };
                    row[1] = Value{ .Str = try allocator.dupe(u8, info.index_type) };
                    row[2] = Value{ .Str = try allocator.dupe(u8, info.table_name) };

                    // Join columns with comma
                    var columns_str = std.ArrayList(u8).empty;
                    for (info.columns, 0..) |col, i| {
                        if (i > 0) try columns_str.appendSlice(allocator, ", ");
                        try columns_str.appendSlice(allocator, col);
                    }
                    row[3] = Value{ .Str = try columns_str.toOwnedSlice(allocator) };

                    try rows_list.append(allocator, row);
                }
            }
        },
        .graphs => {
            // CANARY: REQ=REQ-GPS-METADATA-002; FEATURE="GPS Metadata Isolation"; ASPECT=ShowGraphsFilter; STATUS=TESTED; TEST=tests/test_gps_metadata_filtering.zig; OWNER=security; UPDATED=2026-05-20
            // Task 3-7: Filter SHOW GRAPHS by bind_graph access. When the
            // execution context carries a Principal, each graph is checked via
            // gps.decide(.bind_graph). Only graphs that return .allow are
            // included in the result. When principal is null (legacy/test paths)
            // all graphs are returned to preserve backward compatibility.
            const gps_mod = @import("../security/gps.zig");
            // CANARY: REQ=REQ-SONNY-6547-SHOW-GRAPHS-ERRORS; FEATURE="SHOW GRAPHS"; ASPECT=ListingErrorPropagates; STATUS=TESTED; TEST=tests/test_sonny6547_show_graphs_errors.zig; OWNER=execution; UPDATED=2026-11-14
            // SONNY-6547 (2): a listing that fails fails the statement; it
            // answered no rows (`catch null`), as SHOW TABLES did (SONNY-6541).
            const names = try read_store.listGraphNames(allocator);
            defer {
                for (names) |name| allocator.free(name);
                allocator.free(names);
            }
            for (names) |name| {
                // GPS filter: skip graphs the principal cannot bind
                if (context.principal) |princ| {
                    const req_bind = gps_mod.DecisionRequest{
                        .principal = princ,
                        .action = .bind_graph,
                        .resource = .{ .graph = name },
                    };
                    const decision = try gps_mod.decide(std.heap.smp_allocator, &req_bind);
                    if (decision.kind != .allow) continue;
                }
                var row = try allocator.alloc(Value, 1);
                row[0] = Value{ .Str = try allocator.dupe(u8, name) };
                try rows_list.append(allocator, row);
            }
        },
        .constraints => {
            // GAP-0139: SHOW CONSTRAINTS implementation
            // CANARY: REQ=REQ-SHOW-CONSTRAINTS-002; FEATURE="SHOW CONSTRAINTS"; ASPECT=StatementHandler; STATUS=TESTED; TEST=geodetestlab/specs/gap_139_show_statements.yml; OWNER=execution; UPDATED=2026-01-13
            // CANARY: REQ=REQ-GPS-METADATA-004; FEATURE="GPS Metadata Isolation"; ASPECT=ShowConstraintsFilter; STATUS=TESTED; TEST=tests/test_gps_metadata_filtering.zig; OWNER=security; UPDATED=2026-05-20
            // Task 3-8: Gate SHOW CONSTRAINTS by tenant + active graph. Same
            // policy as SHOW INDEXES above — when a Principal with an active_graph
            // is present, verify bind_graph access before exposing constraint
            // metadata. Legacy paths without a principal see everything.
            const gps_mod_con = @import("../security/gps.zig");
            const active_graph_con: ?[]const u8 = if (context.session_state) |ss| ss.graph else null;
            const con_allowed = blk: {
                if (context.principal) |princ| {
                    if (active_graph_con) |graph| {
                        const req_bind = gps_mod_con.DecisionRequest{
                            .principal = princ,
                            .action = .bind_graph,
                            .resource = .{ .graph = graph },
                        };
                        const decision = try gps_mod_con.decide(std.heap.smp_allocator, &req_bind);
                        break :blk decision.kind == .allow;
                    }
                }
                break :blk true;
            };
            if (con_allowed) {
                // SONNY-1319: the session's graph's constraints only.
                const show_graph = session_graph.current(context);
                var iter = cat.constraints.iterator();
                while (iter.next()) |entry| {
                    const info = entry.value_ptr.*;
                    if (!catalog_mod.rowInGraph(info.graph, show_graph)) continue;
                    var row = try allocator.alloc(Value, 4);
                    row[0] = Value{ .Str = try allocator.dupe(u8, info.name) };

                    // Convert constraint type enum to string
                    const type_str = switch (info.constraint_type) {
                        .unique => "UNIQUE",
                        .node_key => "NODE KEY",
                        .not_null => "NOT NULL",
                        .exists => "EXISTS",
                    };
                    row[1] = Value{ .Str = try allocator.dupe(u8, type_str) };
                    row[2] = Value{ .Str = try allocator.dupe(u8, info.label) };

                    // Join properties with comma
                    var props_str = std.ArrayList(u8).empty;
                    for (info.properties, 0..) |prop, i| {
                        if (i > 0) try props_str.appendSlice(allocator, ", ");
                        try props_str.appendSlice(allocator, prop);
                    }
                    row[3] = Value{ .Str = try props_str.toOwnedSlice(allocator) };

                    try rows_list.append(allocator, row);
                }
            }
        },
        .tables => {
            // GAP-0139: SHOW TABLES implementation
            // CANARY: REQ=REQ-SHOW-TABLES-001; FEATURE="SHOW TABLES"; ASPECT=StatementHandler; STATUS=TESTED; TEST=geodetestlab/specs/gap_139_show_statements.yml; OWNER=execution; UPDATED=2026-01-13
            // In a graph database, node labels act as "tables"
            // Return unique node labels from the graph storage
            // GAP-0509: pass the session tenant filter so SHOW TABLES
            // only returns labels the current tenant actually uses.
            // GAP-0840: route through the shared strict-tenancy decision so an
            // unscoped/"default" SHOW TABLES is rejected in strict mode rather
            // than leaking every tenant's label set (same footgun as the
            // read paths).
            const session_tenant: ?[]const u8 = try tenancy.resolveTenantFilter(context.tenant_id);
            // SONNY-6344: a parent tenant also lists its descendants' labels.
            // CANARY: REQ=REQ-SONNY-6541-SHOW-TABLES-ERRORS; FEATURE="SHOW TABLES"; ASPECT=ListingErrorPropagates; STATUS=TESTED; TEST=tests/test_sonny6541_show_tables_errors.zig; OWNER=execution; UPDATED=2026-11-14
            // SONNY-6541 (4): a listing that fails fails the statement; it
            // answered no rows (out of memory, a quarantined graph).
            // SONNY-6606 (1): of the session's graph only (it listed every
            // graph's, __geode_security's included).
            const labels = try meta_dispatch.sessionGraphLabels(allocator, read_store, context, session_tenant);
            defer {
                for (labels) |label| {
                    allocator.free(label);
                }
                allocator.free(labels);
            }
            for (labels) |label| {
                var row = try allocator.alloc(Value, 2);
                row[0] = Value{ .Str = try allocator.dupe(u8, label) };
                row[1] = Value{ .Str = try allocator.dupe(u8, "NODE") }; // All are node labels
                try rows_list.append(allocator, row);
            }
        },
        .procedures => {
            // GAP-0139: SHOW PROCEDURES implementation
            // CANARY: REQ=REQ-SHOW-PROCEDURES-001; FEATURE="SHOW PROCEDURES"; ASPECT=StatementHandler; STATUS=TESTED; TEST=geodetestlab/specs/gap_139_show_statements.yml; OWNER=execution; UPDATED=2026-01-13
            // Geode currently has no user-defined stored procedures
            // Return empty result set (procedures might be added in future)
        },
        // The first switch returns early for these; this arm is unreachable in practice (defensive)
        .users, .roles, .permissions, .version, .capabilities, .cluster_status, .grants_for => unreachable,
        // GPS policy DDL (Phase 4, Task 4-4): enumerate in-memory PolicyCatalog.
        // CANARY: REQ=REQ-GPS-DDL-003; FEATURE="GPS Policy DDL"; ASPECT=ShowPoliciesExecution; STATUS=TESTED; TEST=tests/test_gps_policy_ddl_integration.zig; OWNER=security; UPDATED=2026-05-20
        .policies => {
            const policy_catalog_mod = @import("../security/policy_catalog.zig");
            if (policy_catalog_mod.getGlobalCatalog()) |pol_cat| {
                // SONNY-2756: the rows copy each policy under a shared hold
                // of the catalog; a policy change waits for it.
                const view = pol_cat.acquireRead();
                defer view.release();
                for (view.policies()) |*pol| {
                    // Build "actions" column: comma-separated action names.
                    var actions_buf = std.ArrayList(u8).empty;
                    for (pol.actions, 0..) |a, ai| {
                        if (ai > 0) try actions_buf.appendSlice(allocator, ", ");
                        try actions_buf.appendSlice(allocator, @tagName(a));
                    }
                    const actions_str = try actions_buf.toOwnedSlice(allocator);

                    var row = try allocator.alloc(Value, 6);
                    row[0] = Value{ .Str = try allocator.dupe(u8, pol.name) };
                    row[1] = Value{ .Str = try allocator.dupe(u8, pol.scope_graph) };
                    row[2] = Value{ .Str = actions_str };
                    row[3] = Value{ .Bool = pol.enabled };
                    row[4] = Value{ .Bool = policy_catalog_mod.PolicyCatalog.policyIsValid(pol) };
                    // The USING condition as written (`true` when there was none).
                    row[5] = Value{ .Str = try allocator.dupe(u8, pol.expression_source) };
                    try rows_list.append(allocator, row);
                }
            }
            // If catalog not yet initialized, return empty rows (safe for pre-startup tests).
        },
        .functions => {
            // GAP-0139: SHOW FUNCTIONS implementation
            // CANARY: REQ=REQ-SHOW-FUNCTIONS-001; FEATURE="SHOW FUNCTIONS"; ASPECT=StatementHandler; STATUS=TESTED; TEST=geodetestlab/specs/gap_139_show_statements.yml; OWNER=execution; UPDATED=2026-01-13
            // Return built-in functions list
            const builtin_functions = [_]struct { name: []const u8, signature: []const u8, return_type: []const u8 }{
                // String functions
                .{ .name = "substring", .signature = "(string, start, [length])", .return_type = "STRING" },
                .{ .name = "replace", .signature = "(string, search, replace)", .return_type = "STRING" },
                .{ .name = "trim", .signature = "(string)", .return_type = "STRING" },
                .{ .name = "ltrim", .signature = "(string)", .return_type = "STRING" },
                .{ .name = "rtrim", .signature = "(string)", .return_type = "STRING" },
                .{ .name = "left", .signature = "(string, length)", .return_type = "STRING" },
                .{ .name = "right", .signature = "(string, length)", .return_type = "STRING" },
                .{ .name = "upper", .signature = "(string)", .return_type = "STRING" },
                .{ .name = "lower", .signature = "(string)", .return_type = "STRING" },
                .{ .name = "reverse", .signature = "(string)", .return_type = "STRING" },
                .{ .name = "split", .signature = "(string, delimiter)", .return_type = "LIST" },
                .{ .name = "toString", .signature = "(value)", .return_type = "STRING" },
                // Collection functions
                .{ .name = "size", .signature = "(list|map|string)", .return_type = "INTEGER" },
                .{ .name = "length", .signature = "(list|path)", .return_type = "INTEGER" },
                .{ .name = "keys", .signature = "(map|node)", .return_type = "LIST" },
                .{ .name = "values", .signature = "(map)", .return_type = "LIST" },
                .{ .name = "head", .signature = "(list)", .return_type = "ANY" },
                .{ .name = "tail", .signature = "(list)", .return_type = "LIST" },
                .{ .name = "last", .signature = "(list)", .return_type = "ANY" },
                .{ .name = "range", .signature = "(start, end, [step])", .return_type = "LIST" },
                // CANARY: REQ=REQ-FN-DISPATCH-PARITY; FEATURE="SHOW FUNCTIONS"; ASPECT=ReduceUnadvertised; STATUS=TESTED; TEST=tests/test_fn_dispatch_parity.zig; OWNER=execution; UPDATED=2026-08-25
                // FN-DISPATCH-PARITY: `reduce(acc = seed, x IN list | expr)` is NOT
                // implemented — the higher-order form is not even accepted by
                // the parser (`RETURN reduce(acc = 0, x IN [1,2,3] | acc + x)`
                // is a syntax error), let alone dispatched. Advertising it here
                // told users a construct exists that cannot be written at all,
                // so the row is removed rather than faked. Re-add it in the
                // same commit that lands the grammar + evaluator.
                // Numeric functions
                .{ .name = "abs", .signature = "(number)", .return_type = "NUMBER" },
                .{ .name = "ceil", .signature = "(number)", .return_type = "INTEGER" },
                .{ .name = "floor", .signature = "(number)", .return_type = "INTEGER" },
                .{ .name = "round", .signature = "(number, [precision])", .return_type = "NUMBER" },
                .{ .name = "sign", .signature = "(number)", .return_type = "INTEGER" },
                .{ .name = "sqrt", .signature = "(number)", .return_type = "FLOAT" },
                .{ .name = "log", .signature = "(number)", .return_type = "FLOAT" },
                .{ .name = "log10", .signature = "(number)", .return_type = "FLOAT" },
                .{ .name = "exp", .signature = "(number)", .return_type = "FLOAT" },
                .{ .name = "sin", .signature = "(number)", .return_type = "FLOAT" },
                .{ .name = "cos", .signature = "(number)", .return_type = "FLOAT" },
                .{ .name = "tan", .signature = "(number)", .return_type = "FLOAT" },
                .{ .name = "rand", .signature = "()", .return_type = "FLOAT" },
                // Aggregation functions
                .{ .name = "count", .signature = "(expr)", .return_type = "INTEGER" },
                .{ .name = "sum", .signature = "(expr)", .return_type = "NUMBER" },
                .{ .name = "avg", .signature = "(expr)", .return_type = "FLOAT" },
                .{ .name = "min", .signature = "(expr)", .return_type = "ANY" },
                .{ .name = "max", .signature = "(expr)", .return_type = "ANY" },
                .{ .name = "collect", .signature = "(expr)", .return_type = "LIST" },
                // CANARY: REQ=REQ-UNSUPPORTED-AGGREGATE-REJECTION; FEATURE="SHOW FUNCTIONS"; ASPECT=UnimplementedAggregatesUnadvertised; STATUS=TESTED; TEST=tests/test_unsupported_aggregates.zig; OWNER=execution; UPDATED=2026-08-25
                // UNSUPPORTED-AGGREGATES: stdev / percentileCont / percentileDisc were listed
                // here but are the same unimplemented aggregates the parser now
                // refuses by their snake_case spellings. They are removed rather
                // than left advertised — src/execution/aggregation_evaluation.zig
                // implements exactly count/sum/avg/min/max/collect. Re-add them
                // in the same commit that lands the implementations.
                // Predicate functions
                .{ .name = "all", .signature = "(var IN list WHERE predicate)", .return_type = "BOOLEAN" },
                .{ .name = "any", .signature = "(var IN list WHERE predicate)", .return_type = "BOOLEAN" },
                .{ .name = "none", .signature = "(var IN list WHERE predicate)", .return_type = "BOOLEAN" },
                .{ .name = "single", .signature = "(var IN list WHERE predicate)", .return_type = "BOOLEAN" },
                .{ .name = "exists", .signature = "(pattern)", .return_type = "BOOLEAN" },
                // Type functions
                .{ .name = "type", .signature = "(relationship)", .return_type = "STRING" },
                // valueType(value): the value's type name (Cypher/GQL-alignment
                // spelling over getTypeName; edges report "RELATIONSHIP", not
                // the relationship label — that is type()'s job).
                .{ .name = "valueType", .signature = "(value)", .return_type = "STRING" },
                .{ .name = "labels", .signature = "(node)", .return_type = "LIST" },
                .{ .name = "id", .signature = "(node|relationship)", .return_type = "INTEGER" },
                // CANARY: REQ=REQ-FN-DISPATCH-PARITY; FEATURE="SHOW FUNCTIONS"; ASPECT=ElementIdUnadvertised; STATUS=TESTED; TEST=tests/test_fn_dispatch_parity.zig; OWNER=execution; UPDATED=2026-08-25
                // FN-DISPATCH-PARITY: `elementId(node|relationship)` is NOT
                // implemented — `MATCH (n) RETURN elementId(n)` was
                // error.UnknownFunction. It is the ISO/Neo4j *element id*
                // scheme (an opaque, database-scoped string identity), and
                // this engine has made no decision about what that string
                // would be; `id()` immediately above is the implemented
                // identity surface. Advertising a second, absent identity
                // function invited clients to key on it. Re-add this row in
                // the same commit that lands an element-id scheme.
                .{ .name = "properties", .signature = "(node|relationship|map)", .return_type = "MAP" },
                // Path functions
                .{ .name = "nodes", .signature = "(path)", .return_type = "LIST" },
                .{ .name = "relationships", .signature = "(path)", .return_type = "LIST" },
                // Temporal functions
                .{ .name = "date", .signature = "([map|string])", .return_type = "DATE" },
                .{ .name = "time", .signature = "([map|string])", .return_type = "TIME" },
                // datetime: the map constructor form is NOT implemented (only
                // the string/no-arg forms dispatch); advertising "[map|string]"
                // was a FN-DISPATCH-PARITY lie of the elementId/point kind.
                // Re-widen the signature in the commit that lands the map form.
                .{ .name = "datetime", .signature = "([string])", .return_type = "DATETIME" },
                .{ .name = "localtime", .signature = "([map|string])", .return_type = "LOCAL_TIME" },
                .{ .name = "localdatetime", .signature = "([map|string])", .return_type = "LOCAL_DATETIME" },
                .{ .name = "duration", .signature = "(map|string)", .return_type = "DURATION" },
                // CANARY: REQ=REQ-FN-DISPATCH-PARITY; FEATURE="SHOW FUNCTIONS"; ASPECT=PointUnadvertised; STATUS=TESTED; TEST=tests/test_fn_dispatch_parity.zig; OWNER=execution; UPDATED=2026-08-25
                // FN-DISPATCH-PARITY: `point(map)` is NOT implemented —
                // `RETURN point({x: 1.0, y: 2.0})` was error.UnknownFunction.
                // It is the Cypher spatial constructor, whose map form carries
                // a CRS decision (cartesian vs wgs-84, 2D vs 3D) this engine
                // has not made. The implemented geometry constructors are the
                // `st_*` family (`st_point(x, y)`, `geometryfromtext(wkt)`)
                // plus `latlon`/`latlonalt`; a fourth, incompatible spelling
                // was advertised and answered nowhere. Re-add this row in the
                // same commit that lands a CRS-carrying point constructor.
                // Vector functions. docs/@BUGS_731.md bug 8f: `distance` was
                // advertised here as a GEOSPATIAL point-to-point function — a
                // fourth, incompatible scheme. It is a VECTOR distance (the
                // geospatial distance is ST_Distance), so this row is now
                // aligned with src/gql/language_metadata.zig and the engine.
                .{ .name = "distance", .signature = "(v1, v2[, metric])", .return_type = "FLOAT" },
                .{ .name = "similarity", .signature = "(v1, v2[, metric])", .return_type = "FLOAT" },
                .{ .name = "cosine", .signature = "(v1, v2)", .return_type = "FLOAT" },
                .{ .name = "euclidean", .signature = "(v1, v2)", .return_type = "FLOAT" },
                .{ .name = "manhattan", .signature = "(v1, v2)", .return_type = "FLOAT" },
                .{ .name = "vector_l2", .signature = "(v1, v2)", .return_type = "FLOAT" },
                .{ .name = "vector_cosine", .signature = "(v1, v2)", .return_type = "FLOAT" },
                .{ .name = "vector_dot", .signature = "(v1, v2)", .return_type = "FLOAT" },
                .{ .name = "vector_knn", .signature = "(property, query_vector, k, metric)", .return_type = "LIST" },
                .{ .name = "knn", .signature = "(property, query_vector, k, metric)", .return_type = "LIST" },
                // Coalesce/null handling
                .{ .name = "coalesce", .signature = "(expr...)", .return_type = "ANY" },
                .{ .name = "nullIf", .signature = "(value1, value2)", .return_type = "ANY" },
            };

            for (builtin_functions) |func| {
                var row = try allocator.alloc(Value, 3);
                row[0] = Value{ .Str = try allocator.dupe(u8, func.name) };
                row[1] = Value{ .Str = try allocator.dupe(u8, func.signature) };
                row[2] = Value{ .Str = try allocator.dupe(u8, func.return_type) };
                try rows_list.append(allocator, row);
            }
        },
    }

    return ExecutionResult{
        .columns = columns,
        .rows = try rows_list.toOwnedSlice(allocator),
        .flags = std.ArrayList([]const u8).empty,
        // All Str values in the rows are freshly dupe()'d above; set this flag
        // so that ExecutionResult.deinit() calls freeValue() on each value and
        // does not leak under the debug allocator or in test harnesses.
        .owns_value_memory = true,
    };
}

// CANARY: REQ=REQ-GQL-FOR-WRITE-BODY-876; FEATURE="ForStatement"; ASPECT=BodyResultAggregation; STATUS=TESTED; TEST=tests/test_for_write_body.zig; OWNER=engine; UPDATED=2026-08-29
/// Accumulator that folds the per-iteration results of a FOR body into a single
/// ExecutionResult without leaking or double-freeing any of the ownership-
/// carrying fields (values, column buffer, flags, graph entities, bindings).
const ForBodyAccumulator = struct {
    rows: std.ArrayList([]Value) = .empty,
    columns: ?[][]const u8 = null,
    column_buffer: ?[]u8 = null,
    flags: ?std.ArrayList([]const u8) = null,
    owns_value_memory: bool = false,
    seen_result: bool = false,
    entities: ?*execution.OwnedGraphEntities = null,
    bindings: ?*std.StringHashMap(u64) = null,

    /// Take everything the iteration result owns; `result` owns nothing after
    /// this returns (so it must NOT be deinit'd by the caller).
    fn absorb(self: *ForBodyAccumulator, allocator: std.mem.Allocator, result: *ExecutionResult) !void {
        // Value-memory ownership folds with AND. Every iteration runs the SAME
        // body shape, so the flag is uniform in practice; a hypothetical mixed
        // batch degrades to "borrowed", which can only leak — never free memory
        // the result did not own.
        if (!self.seen_result) {
            self.owns_value_memory = result.owns_value_memory;
            self.seen_result = true;
        } else if (!result.owns_value_memory) {
            self.owns_value_memory = false;
        }

        // CANARY: REQ=REQ-SONNY-6613-FOR-WRITE-RESULT; FEATURE="ForStatement"; ASPECT=NoRowsWithoutReturn; STATUS=TESTED; TEST=tests/test_sonny6613_for_write_result.zig; OWNER=engine; UPDATED=2026-11-15
        // SONNY-6613 item 3: a body with no RETURN has no result rows (ISO/IEC
        // 39075:2024 14.1); its run's row of no columns was kept, one per
        // element. A row of no columns owns no values.
        if (result.columns.len == 0) {
            for (result.rows) |row| allocator.free(row);
            allocator.free(result.rows);
            result.rows = &.{};
        }
        // Reserve first: every transfer below must be infallible so a failure
        // can never leave a row owned by BOTH the accumulator and `result`.
        try self.rows.ensureUnusedCapacity(allocator, result.rows.len);
        for (result.rows) |row| self.rows.appendAssumeCapacity(row);
        allocator.free(result.rows);
        result.rows = &.{};

        if (self.columns == null and result.columns.len > 0) {
            self.columns = result.columns;
            self.column_buffer = result.column_buffer;
        } else {
            if (result.column_buffer) |buffer| {
                allocator.free(buffer);
            } else {
                for (result.columns) |col| allocator.free(col);
            }
            allocator.free(result.columns);
        }
        result.columns = &.{};
        result.column_buffer = null;

        if (self.flags == null) {
            self.flags = result.flags;
        } else {
            if (result.owns_value_memory) {
                for (result.flags.items) |flag| allocator.free(flag);
            }
            result.flags.deinit(allocator);
        }
        result.flags = .empty;

        if (result.owned_graph_entities) |entities| {
            // SONNY-2463: the merged nodes are freed with the accumulator's
            // `destroy_node`, so both trackers must free their nodes the same
            // way: `adopt` absorbs a tracker that does (it moves the path
            // arrays it keeps too, SONNY-6613, and frees the tracker,
            // SONNY-2394) and keeps one that does not (SONNY-6740: an
            // element's copies free in full, a body without a RETURN's nodes
            // do not) alive with it.
            try execution.OwnedGraphEntities.adopt(&self.entities, entities);
            result.owned_graph_entities = null;
        }

        if (result.variable_bindings) |vb| {
            if (self.bindings == null) {
                self.bindings = vb;
            } else {
                vb.deinit();
                allocator.destroy(vb);
            }
            result.variable_bindings = null;
        }
    }

    fn finish(self: *ForBodyAccumulator, allocator: std.mem.Allocator) !ExecutionResult {
        return ExecutionResult{
            .columns = self.columns orelse try allocator.alloc([]const u8, 0),
            .rows = try self.rows.toOwnedSlice(allocator),
            .flags = self.flags orelse std.ArrayList([]const u8).empty,
            .owns_value_memory = self.owns_value_memory,
            .column_buffer = self.column_buffer,
            .owned_graph_entities = self.entities,
            .variable_bindings = self.bindings,
        };
    }

    fn deinit(self: *ForBodyAccumulator, allocator: std.mem.Allocator) void {
        for (self.rows.items) |row| {
            if (self.owns_value_memory) {
                for (row) |value| execution.freeValue(allocator, value);
            }
            allocator.free(row);
        }
        self.rows.deinit(allocator);
        if (self.columns) |cols| {
            if (self.column_buffer) |buffer| {
                allocator.free(buffer);
            } else {
                for (cols) |col| allocator.free(col);
            }
            allocator.free(cols);
        }
        if (self.flags) |*flags| flags.deinit(allocator);
        if (self.entities) |entities| {
            entities.deinit(); // also frees the tracker (SONNY-2394)
        }
        if (self.bindings) |bindings| {
            bindings.deinit();
            allocator.destroy(bindings);
        }
    }
};

// CANARY: REQ=REQ-GQL-FOR-WRITE-BODY-876; FEATURE="ForStatement"; ASPECT=BodyExecution; STATUS=TESTED; TEST=tests/test_for_write_body.zig; OWNER=engine; UPDATED=2026-08-29
/// geode#876: execute the FOR body once per row of the FOR's table, a row per
/// element its FILTERs keep. The loop variable (plus WITH ORDINALITY / WITH
/// OFFSET counters, its LETs and any enclosing WITH bindings) rides as query parameters, which is how the body's CREATE / MERGE /
/// MATCH...SET clauses already resolve bare identifiers (Env.get falls back to
/// param bindings, value_types.zig:186). Dispatch goes through the ordinary
/// executeQueryWithContext path, so cluster write gating, budgets, RLS/tenancy
/// and the FTS live-maintenance hooks all fire exactly as they do for a
/// standalone statement.
fn runForBodyInto(
    allocator: std.mem.Allocator,
    body: *const ast.Query,
    table: ForTable,
    context: ExecutionContext,
    acc: *ForBodyAccumulator,
) !void {
    // The row's names come first, so the loop variable (the first column)
    // shadows an outer binding or parameter of its name.
    const names = try std.mem.concat(allocator, []const u8, &.{ table.columns, context.query_param_names });
    defer allocator.free(names);
    const values = try allocator.alloc(Value, names.len);
    defer allocator.free(values);
    @memcpy(values[table.columns.len..], context.query_param_values);

    for (table.rows) |row| {
        try checkBudgets();
        @memcpy(values[0..row.len], row);
        var iter_ctx = context;
        iter_ctx.query_param_names = names;
        iter_ctx.query_param_values = values;

        var iter_result = try execution.executeQueryWithContext(allocator, body.*, iter_ctx);
        errdefer iter_result.deinit(allocator);
        // SONNY-6740: the rows are read after the later elements have run (a
        // staged RETURN, the whole result). A node or relationship a row holds
        // is the store's own, which a later element's CREATE moves when it
        // grows the shard: each element's rows own copies of theirs.
        try value_utilities.ownGraphEntities(allocator, &iter_result);
        try acc.absorb(allocator, &iter_result);
    }
}

/// Whether a writing `body` runs once over the whole `table`: one that
/// matches does, so that no row matches what an earlier one wrote. A cluster
/// leader proposes each row's write by itself, so a body whose writes its own
/// MATCH could read is refused there when there is more than one row.
fn matchesOverTable(allocator: std.mem.Allocator, body: ast.Query, table: ForTable) !bool {
    if (body.match.chains.len == 0) return false;
    if (@import("../distributed/cluster.zig").getGlobalClusterCoordinator() == null) return true;
    if (table.rows.len > 1 and try @import("match_write_overlap.zig").writesReachMatch(allocator, body)) return error.ClusterWriteNotReplicable;
    return false;
}

/// `body` over all of `table`: its MATCH is read for every row, then its
/// writes are applied to the rows it matched, then its RETURN is computed over
/// them.
fn runMatchWriteInto(allocator: std.mem.Allocator, body: *const ast.Query, table: ForTable, context: ExecutionContext, acc: *ForBodyAccumulator) !void {
    const match_operations = @import("match_operations.zig");
    match_operations.offerOuterRows(.{ .columns = table.columns, .rows = table.rows });
    defer _ = match_operations.takeOuterRows();
    var result = try execution.executeQueryWithContext(allocator, body.*, context);
    errdefer result.deinit(allocator);
    // Every write executor reads its MATCH for the offered rows; one that did
    // not would have run once for all of them.
    if (match_operations.takeOuterRows() != null) return error.WriteClauseNotApplied;
    try value_utilities.ownGraphEntities(allocator, &result);
    try acc.absorb(allocator, &result);
}

pub fn executeForWithBindings(allocator: std.mem.Allocator, for_stmt: ast.ForStatement, with_result: ExecutionResult, context: ExecutionContext) !ExecutionResult {
    // A FOR with a RETURN runs over every row of the WITH, and its RETURN
    // projects (and aggregates over) all of the loop's rows at once.
    const body = for_stmt.body orelse
        return executeForReturn(allocator, for_stmt, with_result.columns, with_result.rows, context);
    // SONNY-6555 item 7: a body that reads runs over the FOR's whole working
    // table: every row of the WITH (only the first was read), its stages
    // (an aggregate, DISTINCT, ORDER BY, SKIP / LIMIT) over all of them.
    if (readsOnlyBody(body)) return @import("query_execution.zig").runReadForBody(allocator, for_stmt, body, with_result.columns, with_result.rows, context);
    // The part of the statement before the FOR may have opened the budget.
    if (write_budget.activeScope() != null) return executeWritingFor(allocator, for_stmt, body, with_result, context);
    const window = read_budget.beginWriteWindow();
    defer read_budget.endWriteWindow(window);
    var scope = write_budget.Scope.init();
    write_budget.beginScope(&scope);
    defer write_budget.endScope(&scope);
    var metered = write_budget.MeteredAllocator{ .inner = allocator };
    var result = row_region.overStatement(metered.allocator(), executeWritingFor, .{ for_stmt, body, with_result, context }) catch |err| {
        if (scope.exceeded and err == error.OutOfMemory) return error.WriteQueryBudgetExceeded;
        return err;
    };
    @import("query_execution.zig").repointResultAllocators(&result, allocator);
    if (scope.exceeded) {
        result.deinit(allocator);
        return error.WriteQueryBudgetExceeded;
    }
    return result;
}

fn executeWritingFor(allocator: std.mem.Allocator, for_stmt: ast.ForStatement, body: *ast.Query, with_result: ExecutionResult, context: ExecutionContext) anyerror!ExecutionResult {
    // CANARY: REQ=REQ-SONNY-6587-FOR-WRITE-EVERY-ROW; FEATURE="ForStatement"; ASPECT=WriteBodyAfterWith; STATUS=TESTED; TEST=tests/test_sonny6587_for_write_after_with.zig; OWNER=engine; UPDATED=2026-11-15
    // SONNY-6587 item 5: every row of the WITH, each with its own list (ISO/IEC
    // 39075:2024 14.8); the first row only was used. The write allowlist
    // admits a WITH of values (write_shape.allowWithFor) and, SONNY-6613,
    // MATCH ... WITH (write_shape.allowMatchWithFor) here.
    const write_shape = @import("write_shape.zig");
    const has_return = body.next_query == null and body.ret.items.len != 0;
    const staged = write_shape.returnStagesNeedWholeTable(body.*);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const carrier = if (staged) try @import("write_shape.zig").stagedCarrierBody(arena.allocator(), body.*) else null;
    const run_body: *const ast.Query = if (carrier) |*c| c else body;
    var acc = ForBodyAccumulator{};
    errdefer acc.deinit(allocator);
    // The whole table first: every list, FILTER and LET is evaluated before
    // the body writes anything.
    const table = try forTable(allocator, for_stmt, .{ .columns = with_result.columns, .rows = with_result.rows }, .table, context);
    defer freeForTable(allocator, table);
    // With no row nothing runs; the RETURN still answers (a count is 0).
    if (table.rows.len == 0) {
        if (has_return) return stageForReturn(allocator, body.*, &acc, context);
        return acc.finish(allocator);
    }
    if (try matchesOverTable(allocator, body.*, table)) {
        try runMatchWriteInto(allocator, run_body, table, context, &acc);
    } else {
        try runForBodyInto(allocator, run_body, table, context, &acc);
    }
    if (staged) return stageForReturn(allocator, body.*, &acc, context);
    return acc.finish(allocator);
}

/// SONNY-6717: the RETURN of a writing FOR body over the rows every element
/// contributed (`acc`, `stagedCarrierBody`'s columns): its items projected and
/// aggregated over all of them, then DISTINCT, ORDER BY, SKIP and LIMIT, as
/// `executeForReturn` stages a FOR's RETURN.
fn stageForReturn(allocator: std.mem.Allocator, body: ast.Query, acc: *ForBodyAccumulator, context: ExecutionContext) !ExecutionResult {
    var return_clause = body.ret;
    try execution.validateGroupBy(return_clause, body.group_by);
    try execution.validateNoNestedAggregate(return_clause);
    var input = try acc.finish(allocator);
    defer {
        // The projection below holds the values; free the arrays only.
        input.owns_value_memory = false;
        input.deinit(allocator);
    }
    var order_by = body.order_by;
    var extended = if (order_by == null or return_clause.distinct) null else try order_key_columns.extend(allocator, input.columns, return_clause.items, body.group_by, body.having, order_by.?);
    defer if (extended) |*e| e.deinit();
    if (extended) |e| {
        return_clause.items = e.items;
        order_by = e.order;
    }
    const projection = ast.WithClause{ .items = return_clause.items };
    var result = try execution.executeWithClauseWithGroupByAndParams(
        allocator,
        input,
        projection,
        body.group_by,
        body.having,
        context.query_param_names,
        context.query_param_values,
    );
    errdefer result.deinit(allocator);
    if (result.owned_graph_entities == null) {
        result.owned_graph_entities = input.owned_graph_entities;
        input.owned_graph_entities = null;
    }

    const columns = try result_utils.generateUniqueColumnNames(allocator, return_clause.items);
    for (result.columns) |col| allocator.free(col);
    allocator.free(result.columns);
    result.columns = columns;

    if (return_clause.distinct) try result_utils.applyDistinct(allocator, &result);
    if (order_by) |order| try execution.sortRowsEx(allocator, &result, order, return_clause.items);

    const start = try forWindowValue(body.offset, body.offset_param, context) orelse 0;
    const limit = try forWindowValue(body.limit, body.limit_param, context);
    var end = result.rows.len;
    if (limit) |l| end = @min(end, std.math.add(usize, start, l) catch std.math.maxInt(usize));
    if (start != 0 or end != result.rows.len) try execution.applyRowWindow(allocator, &result, start, end);
    if (extended) |e| try order_key_columns.drop(allocator, &result, e.count);
    return result;
}

// CANARY: REQ=REQ-AUDIT-FOR-LIST-ONLY; FEATURE="ForStatement"; ASPECT=ElementsOfAList; STATUS=TESTED; TEST=tests/test_audit_unwind_removed.zig; OWNER=engine; UPDATED=2026-12-22
/// The elements a FOR iterates for its list's value: a list's; none for a
/// Null (an unbound `$param` yields no iteration, never one over a null). ISO/IEC
/// 39075:2024 14.8 iterates a list value: anything else is a type error (22G03;
/// it was iterated as if it were a list of itself).
fn forElements(collection_value: Value) ![]const Value {
    return switch (collection_value) {
        .List => |list| list,
        .Null => &.{},
        else => error.TypeMismatch,
    };
}

/// A binding table: column names and rows of values.
const ForTable = struct {
    columns: []const []const u8,
    rows: []const []Value,
    /// Holds the rows, unless each is an allocation of its own.
    arena: ?std.heap.ArenaAllocator.State = null,
};

/// Whether a table's rows end with it, or each may be handed on.
const RowOwner = enum { table, row };

/// `table` extended by one FOR header, as ISO/IEC 39075 FOR extends the
/// working table: every row once per element of the header's list
/// (evaluated in that row), with the loop variable (and its ORDINALITY or
/// OFFSET) bound, then its LETs; a row a FILTER does not hold for is dropped.
/// The loop's names come first, so they shadow an outer name.
/// The new table's columns and rows are allocated; the values are borrowed.
/// Rows that end with the table are freed at once: one at a time, a cancelled
/// statement took as long to stop as it had run.
fn expandForTable(allocator: std.mem.Allocator, header: ast.ForLoop, table: ForTable, owner: RowOwner, context: ExecutionContext) !ForTable {
    var extra: usize = 1 + @as(usize, @intFromBool(header.ordinality_var != null)) + @as(usize, @intFromBool(header.offset_var != null));
    // The steps up to the first page read one row; the rest read the table.
    var per_row: usize = header.steps.len;
    for (header.steps, 0..) |*step, i| {
        // Neither an aggregate's rows nor its groups exist here.
        if (step.condition()) |e| if (execution.isAggregationExpr(e.*)) return error.AggregateInRowFilter;
        for (step.keys()) |k| if (execution.isAggregationExpr(k.expr)) return error.AggregateInRowFilter;
        if (step.* == .let) extra += 1;
        if (step.* == .page) per_row = @min(per_row, i);
    }
    const columns = try allocator.alloc([]const u8, extra + table.columns.len);
    errdefer allocator.free(columns);
    var c: usize = 0;
    columns[c] = header.variable;
    c += 1;
    if (header.ordinality_var) |name| {
        columns[c] = name;
        c += 1;
    }
    if (header.offset_var) |name| {
        columns[c] = name;
        c += 1;
    }
    for (header.steps) |step| if (step == .let) {
        columns[c] = step.let.variable;
        c += 1;
    };
    @memcpy(columns[extra..], table.columns);

    var row_arena = std.heap.ArenaAllocator.init(allocator);
    errdefer row_arena.deinit();
    const row_alloc = if (owner == .table) row_arena.allocator() else allocator;
    // The integers of a `range()` are copied to the rows, which borrow the
    // elements of any other list.
    var range_arena = std.heap.ArenaAllocator.init(allocator);
    defer range_arena.deinit();
    const is_range = isRangeCall(header.collection);
    var range_bytes: u64 = 0;
    defer read_budget.credit(range_bytes);
    var rows = std.ArrayList([]Value).empty;
    errdefer {
        if (owner == .row) for (rows.items) |row| allocator.free(row);
        rows.deinit(allocator);
    }
    for (table.rows) |row| {
        // A row whose list is empty polls too.
        try checkBudgets();
        // The request params ride along so a `$param` list resolves.
        const env = Env{
            .names = table.columns,
            .values = row,
            .allocator = allocator,
            .param_names = context.query_param_names,
            .param_values = context.query_param_values,
        };
        // SONNY-6449: a list the header computes is the statement's (its
        // scratch arena): the rows borrow its elements, and it leaked.
        _ = range_arena.reset(.retain_capacity);
        read_budget.credit(range_bytes);
        const charged = read_budget.mark();
        const collection_value = if (is_range)
            try eval.evalExpr(range_arena.allocator(), header.collection, env)
        else
            try forList(allocator, header.collection, env);
        // The integers of a range() are gone at the next row, and so is
        // their charge.
        range_bytes = if (is_range) read_budget.mark() - charged else 0;
        // Computing one list can take long.
        try checkBudgets();
        const items = try forElements(collection_value);
        try rows.ensureUnusedCapacity(allocator, items.len);
        for (items, 0..) |item, idx| {
            try checkBudgets();
            const new_row = try row_alloc.alloc(Value, extra + row.len);
            var kept = false;
            defer if (!kept) row_alloc.free(new_row);
            var v: usize = 0;
            new_row[v] = item;
            v += 1;
            if (header.ordinality_var != null) {
                new_row[v] = Value{ .Int = @intCast(idx + 1) };
                v += 1;
            }
            if (header.offset_var != null) {
                new_row[v] = Value{ .Int = @intCast(idx) };
                v += 1;
            }
            @memset(new_row[v..extra], .Null);
            @memcpy(new_row[extra..], row);
            kept = try applyForSteps(allocator, header.steps[0..per_row], columns, new_row, v, context);
            if (kept) rows.appendAssumeCapacity(new_row);
        }
    }
    var next_let: usize = extra;
    for (header.steps) |step| next_let -= @intFromBool(step == .let);
    for (header.steps[0..per_row]) |step| next_let += @intFromBool(step == .let);
    for (header.steps[per_row..]) |step| switch (step) {
        .page => |page| try pageForRows(allocator, row_alloc, page, columns, &rows, context),
        .filter, .let => {
            var kept: usize = 0;
            var at: usize = 0;
            // Rows before `kept` stay, those from `at` on are unread; what is
            // between was moved or freed, so an error leaves no gap.
            errdefer {
                std.mem.copyForwards([]Value, rows.items[kept..], rows.items[at..]);
                rows.shrinkRetainingCapacity(kept + (rows.items.len - at));
            }
            while (at < rows.items.len) {
                try checkBudgets();
                const row = rows.items[at];
                const keep = try applyForSteps(allocator, &.{step}, columns, row, next_let, context);
                at += 1;
                if (keep) {
                    rows.items[kept] = row;
                    kept += 1;
                } else row_alloc.free(row);
            }
            rows.shrinkRetainingCapacity(kept);
            if (step == .let) next_let += 1;
        },
    };
    return .{ .columns = columns, .rows = try rows.toOwnedSlice(allocator), .arena = if (owner == .table) row_arena.state else null };
}

/// Whether `list` is `range(..)`, whose value is a list of integers.
fn isRangeCall(list: ast.Expr) bool {
    if (list != .Call or list.Call.callee.* != .Ident) return false;
    return std.ascii.eqlIgnoreCase(list.Call.callee.Ident.orig, "range");
}

// CANARY: REQ=REQ-AUDIT-FOR-PAGE; FEATURE="ForStatement"; ASPECT=OrderByAndPageStatement; STATUS=TESTED; TEST=tests/test_audit_unwind_removed.zig; OWNER=engine; UPDATED=2026-12-22
/// ISO/IEC 39075:2024 14.9 after a FOR: `rows` sorted by the keys, then the
/// page of them.
fn pageForRows(allocator: std.mem.Allocator, row_alloc: std.mem.Allocator, page: ast.ForPage, columns: []const []const u8, rows: *std.ArrayList([]Value), context: ExecutionContext) !void {
    if (page.order_by) |order| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const aa = arena.allocator();
        // The keys' values, then the row they belong to: a key may read a
        // parameter or a subquery, and a number is a constant, not a column.
        const names = try aa.alloc([]const u8, order.keys.len + 1);
        const keys = try aa.alloc(ast.OrderBy.OrderKey, order.keys.len);
        for (order.keys, keys, names[0..order.keys.len], 0..) |k, *key, *name, i| {
            name.* = try std.fmt.allocPrint(aa, "key{d}", .{i});
            key.* = .{ .expr = .{ .Ident = .{ .orig = name.*, .cnf = name.* } }, .desc = k.desc, .nulls = k.nulls };
        }
        names[order.keys.len] = "row";
        const sorted = try aa.alloc([]Value, rows.items.len);
        for (rows.items, sorted, 0..) |row, *cells, i| {
            try checkBudgets();
            cells.* = try aa.alloc(Value, names.len);
            const env = Env{
                .names = columns,
                .values = row,
                .allocator = allocator,
                .param_names = context.query_param_names,
                .param_values = context.query_param_values,
                .exec_context = @constCast(&context),
            };
            for (order.keys, cells.*[0..order.keys.len]) |k, *cell| cell.* = try eval.evalExpr(value_utilities.lentAllocator(allocator), k.expr, env);
            cells.*[order.keys.len] = .{ .Int = @intCast(i) };
        }
        var table = ExecutionResult{ .columns = names, .rows = sorted, .flags = .empty };
        try execution.sortRowsEx(aa, &table, .{ .keys = keys }, null);
        const before = try aa.dupe([]Value, rows.items);
        for (table.rows, rows.items) |cells, *row| row.* = before[@intCast(cells[order.keys.len].Int)];
    }
    const start = @min(try forWindowValue(page.offset, page.offset_param, context) orelse 0, rows.items.len);
    const count = @min(try forWindowValue(page.limit, page.limit_param, context) orelse rows.items.len, rows.items.len - start);
    for (rows.items[0..start]) |row| row_alloc.free(row);
    for (rows.items[start + count ..]) |row| row_alloc.free(row);
    std.mem.copyForwards([]Value, rows.items[0..count], rows.items[start..][0..count]);
    rows.shrinkRetainingCapacity(count);
}

// CANARY: REQ=REQ-AUDIT-FOR-STEPS; FEATURE="ForStatement"; ASPECT=FilterAndLetExecution; STATUS=TESTED; TEST=tests/test_audit_unwind_removed.zig; OWNER=engine; UPDATED=2026-12-22
/// The FILTERs and LETs of a FOR over one row it made, in the order written:
/// each LET fills the next column from `at`. False when a FILTER's condition is
/// not True (ISO/IEC 39075:2024 14.6: null drops the row too).
fn applyForSteps(allocator: std.mem.Allocator, steps: []const ast.ForStep, columns: []const []const u8, row: []Value, at: usize, context: ExecutionContext) !bool {
    var next = at;
    for (steps) |step| {
        const env = Env{
            .names = columns,
            .values = row,
            .allocator = allocator,
            .param_names = context.query_param_names,
            .param_values = context.query_param_values,
            .exec_context = @constCast(&context),
        };
        switch (step) {
            .filter => |condition| {
                if (!try row_region.holds(allocator, condition, env)) return false;
            },
            .let => |b| {
                row[next] = try eval.evalExpr(value_utilities.lentAllocator(allocator), b.value, env);
                next += 1;
            },
            // Over the whole table (`pageForRows`).
            .page => unreachable,
        }
    }
    return true;
}

/// `in` extended by every header of `for_stmt`, outermost first. The caller
/// frees it (`freeForTable`); its values are borrowed.
fn forTable(allocator: std.mem.Allocator, for_stmt: ast.ForStatement, in: ForTable, owner: RowOwner, context: ExecutionContext) !ForTable {
    var table = try expandForTable(allocator, .{
        .variable = for_stmt.variable,
        .collection = for_stmt.collection,
        .ordinality_var = for_stmt.ordinality_var,
        .offset_var = for_stmt.offset_var,
        .steps = for_stmt.steps,
    }, in, if (for_stmt.nested.len == 0) owner else .table, context);
    errdefer freeForTable(allocator, table);
    for (for_stmt.nested, 1..) |header, i| {
        const next = try expandForTable(allocator, header, table, if (i == for_stmt.nested.len) owner else .table, context);
        freeForTable(allocator, table);
        table = next;
    }
    return table;
}

fn freeForTable(allocator: std.mem.Allocator, table: ForTable) void {
    if (table.arena) |state| state.promote(allocator).deinit() else for (table.rows) |row| allocator.free(row);
    allocator.free(table.rows);
    allocator.free(table.columns);
}

// CANARY: REQ=REQ-SONNY-6555-FOR-CHAIN-STAGE; FEATURE="ForStatement"; ASPECT=ReadBodyOverWholeTable; STATUS=TESTED; TEST=tests/test_sonny6555_for_chain_stage.zig; OWNER=engine; UPDATED=2026-11-14
/// SONNY-6555 item 7: the working table every FOR header of `for_stmt`
/// extends from `in_columns` / `in_rows` (ISO/IEC 39075:2024 14.8: a record
/// per element of each incoming record's list), as a result the chain
/// executor reads as the part before the FOR's body: its column names and
/// row arrays are its own, its values are borrowed (`owns_value_memory`
/// false).
pub fn forTableResult(
    allocator: std.mem.Allocator,
    for_stmt: ast.ForStatement,
    in_columns: []const []const u8,
    in_rows: []const []Value,
    context: ExecutionContext,
) !ExecutionResult {
    const table = try forTable(allocator, for_stmt, .{ .columns = in_columns, .rows = in_rows }, .row, context);
    var owns_table = true;
    defer if (owns_table) freeForTable(allocator, table);
    const columns = try allocator.alloc([]const u8, table.columns.len);
    var filled: usize = 0;
    errdefer {
        for (columns[0..filled]) |c| allocator.free(c);
        allocator.free(columns);
    }
    for (table.columns, columns) |c, *o| {
        o.* = try allocator.dupe(u8, c);
        filled += 1;
    }
    try orderColumns(allocator, for_stmt, in_columns, columns, table.rows);
    // The rows move to the result; the column-name slice is freed.
    allocator.free(table.columns);
    owns_table = false;
    return ExecutionResult{
        .columns = columns,
        .rows = @constCast(table.rows),
        .flags = std.ArrayList([]const u8).empty,
    };
}

/// `columns`, and the cells of `rows`, in the order the statement binds them,
/// which a later `RETURN *` returns. A name bound twice stays as it is: the
/// loop's comes first.
fn orderColumns(allocator: std.mem.Allocator, for_stmt: ast.ForStatement, in_columns: []const []const u8, columns: [][]const u8, rows: []const []Value) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const names = try forNamesInOrder(arena.allocator(), for_stmt, in_columns);
    if (names.len != columns.len) return;
    const from = try arena.allocator().alloc(usize, names.len);
    for (names, from, 0..) |name, *f, i| {
        for (names[0..i]) |earlier| if (std.mem.eql(u8, earlier, name)) return;
        f.* = for (columns, 0..) |c, k| {
            if (std.mem.eql(u8, c, name)) break k;
        } else return;
    }
    const old_columns = try arena.allocator().dupe([]const u8, columns);
    for (from, columns) |f, *c| c.* = old_columns[f];
    const old = try arena.allocator().alloc(Value, names.len);
    for (rows) |row| {
        @memcpy(old, row);
        for (from, row) |f, *cell| cell.* = old[f];
    }
}

/// SONNY-6555 item 7: whether a FOR's body runs over the FOR's whole working
/// table (`query_execution.runReadForBody`): a body that reads. A body that
/// writes still runs once per element (geode#876).
fn readsOnlyBody(body: *const ast.Query) bool {
    return !@import("../query/query_traits.zig").isQueryMutating(body);
}

/// What a FOR's `RETURN *` names, in the order the statement binds it.
fn forNamesInOrder(arena: std.mem.Allocator, for_stmt: ast.ForStatement, in_columns: []const []const u8) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    try names.appendSlice(arena, in_columns);
    const first = ast.ForLoop{ .variable = for_stmt.variable, .collection = for_stmt.collection, .ordinality_var = for_stmt.ordinality_var, .offset_var = for_stmt.offset_var, .steps = for_stmt.steps };
    for (0..1 + for_stmt.nested.len) |i| {
        const loop = if (i == 0) first else for_stmt.nested[i - 1];
        try names.append(arena, loop.variable);
        if (loop.ordinality_var) |n| try names.append(arena, n);
        if (loop.offset_var) |n| try names.append(arena, n);
        for (loop.steps) |step| if (step == .let) try names.append(arena, step.let.variable);
    }
    return names.items;
}

/// A FOR's SKIP or LIMIT: the literal, else the named parameter's value.
fn forWindowValue(literal: ?usize, param: ?[]const u8, context: ExecutionContext) !?usize {
    if (literal) |v| return v;
    const name = param orelse return null;
    for (context.query_param_names, context.query_param_values) |pn, pv| {
        if (std.mem.eql(u8, pn, name)) return switch (pv) {
            .Int => |i| if (i >= 0) @as(usize, @intCast(i)) else error.InvalidWindowParameter,
            else => error.InvalidWindowParameter,
        };
    }
    return null;
}

// CANARY: REQ=REQ-GQL-FOR-RETURN-AGGREGATION; FEATURE="ForStatement"; ASPECT=ReturnAggregation; STATUS=TESTED; TEST=tests/test_for_aggregation.zig; OWNER=engine; UPDATED=2026-10-11
/// `FOR ... RETURN ...` over the rows `in_columns`/`in_rows` (one empty row
/// for a FOR that starts a statement; the rows of a WITH or MATCH before it).
/// Each FOR header extends the rows (`expandForTable`); the RETURN then
/// projects the resulting table the way a RETURN after a MATCH does: an
/// aggregate (sum, count, avg, min, max, collect) is computed over all of its
/// rows (one row when nothing is grouped, even with no rows: sum NULL, count
/// 0); a non-aggregated item next to one needs a GROUP BY (42803 otherwise);
/// then DISTINCT, ORDER BY, SKIP and LIMIT. A bare variable names its
/// column after itself (`generateUniqueColumnNames`).
///
/// Each element's RETURN was evaluated on its own, so `FOR x IN [1, 2, 3]
/// RETURN sum(x)` returned three rows of NULL, ORDER BY, SKIP and LIMIT were
/// ignored, and every unaliased column was named `?column?`.
pub fn executeForReturn(
    allocator: std.mem.Allocator,
    for_stmt: ast.ForStatement,
    in_columns: []const []const u8,
    in_rows: []const []Value,
    context: ExecutionContext,
) !ExecutionResult {
    var return_clause = for_stmt.return_clause orelse return error.InvalidForStatement;
    try execution.validateGroupBy(return_clause, for_stmt.group_by);
    try execution.validateNoNestedAggregate(return_clause);

    const table = try forTable(allocator, for_stmt, .{ .columns = in_columns, .rows = in_rows }, .table, context);
    defer freeForTable(allocator, table);
    var star_arena = std.heap.ArenaAllocator.init(allocator);
    defer star_arena.deinit();
    return_clause.items = try @import("query_execution.zig").spelledOutStar(star_arena.allocator(), return_clause.items, try forNamesInOrder(star_arena.allocator(), for_stmt, in_columns));

    // The projection: the WITH projection's, which aggregates and groups
    // as a RETURN after a MATCH does (validated above).
    const input = ExecutionResult{
        .columns = @constCast(table.columns),
        .rows = @constCast(table.rows),
        .flags = std.ArrayList([]const u8).empty,
    };
    var order_by = for_stmt.order_by;
    var extended = if (order_by == null or return_clause.distinct) null else try order_key_columns.extend(allocator, table.columns, return_clause.items, for_stmt.group_by, null, order_by.?);
    defer if (extended) |*e| e.deinit();
    if (extended) |e| {
        return_clause.items = e.items;
        order_by = e.order;
    }
    const projection = ast.WithClause{ .items = return_clause.items };
    var result = try execution.executeWithClauseWithGroupByAndParams(
        allocator,
        input,
        projection,
        for_stmt.group_by,
        null,
        context.query_param_names,
        context.query_param_values,
    );
    errdefer result.deinit(allocator);

    // Column names as a RETURN after a MATCH names them.
    const columns = try result_utils.generateUniqueColumnNames(allocator, return_clause.items);
    for (result.columns) |col| allocator.free(col);
    allocator.free(result.columns);
    result.columns = columns;

    if (return_clause.distinct) try result_utils.applyDistinct(allocator, &result);
    if (order_by) |order| try execution.sortRowsEx(allocator, &result, order, return_clause.items);

    const start = try forWindowValue(for_stmt.offset, for_stmt.offset_param, context) orelse 0;
    const limit = try forWindowValue(for_stmt.limit, for_stmt.limit_param, context);
    var end = result.rows.len;
    if (limit) |l| end = @min(end, std.math.add(usize, start, l) catch std.math.maxInt(usize));
    if (start != 0 or end != result.rows.len) try execution.applyRowWindow(allocator, &result, start, end);
    if (extended) |e| try order_key_columns.drop(allocator, &result, e.count);
    return result;
}

// CANARY: REQ=REQ-AUDIT-FOR-BUDGET; FEATURE="ForStatement"; ASPECT=BudgetAndCancel; STATUS=TESTED; TEST=tests/test_audit_unwind_removed.zig; OWNER=engine; UPDATED=2026-12-22
/// A statement that starts with a FOR, under the read (or the write) budget and
/// the statement's cancel sources, as one that starts with a MATCH is
/// (`query_execution.executeQueryWithContext`).
pub fn executeFor(allocator: std.mem.Allocator, for_stmt: ast.ForStatement, context: ExecutionContext) anyerror!ExecutionResult {
    // One that writes: `executeForWithBindings`.
    if (for_stmt.body) |body| if (!readsOnlyBody(body)) return runLeadingFor(allocator, for_stmt, context);
    var scope = read_budget.Scope.init();
    var metered: read_budget.MeteredAllocator = .{ .inner = allocator };
    if (!read_budget.beginStatementScope(&scope)) return runLeadingFor(allocator, for_stmt, context);
    defer read_budget.endScope(&scope);
    var result = row_region.overStatement(read_budget.meter(&scope, &metered, allocator), runLeadingFor, .{ for_stmt, context }) catch |err| {
        if (scope.exceeded and err == error.OutOfMemory) return error.ReadQueryBudgetExceeded;
        return err;
    };
    @import("query_execution.zig").repointResultAllocators(&result, allocator);
    if (scope.exceeded) {
        result.deinit(allocator);
        return error.ReadQueryBudgetExceeded;
    }
    return result;
}

/// The list of a FOR, charged to the budget of the statement that runs: it is
/// on the statement's scratch arena, which no budget meters.
fn forList(allocator: std.mem.Allocator, collection: ast.Expr, env: Env) !Value {
    const lent = value_utilities.lentAllocator(allocator);
    // The caller's allocator, or a region's arena, is metered already.
    if (lent.ptr == allocator.ptr or row_region.active()) return eval.evalExpr(lent, collection, env);
    var read = read_budget.MeteredAllocator{ .inner = lent };
    var write = write_budget.MeteredAllocator{ .inner = lent };
    const metered = if (write_budget.activeScope() != null) write.allocator() else read.allocator();
    var value = eval.evalExpr(metered, collection, env) catch |err| {
        if (err == error.OutOfMemory) try checkBudgets();
        return err;
    };
    // Its maps hold the allocator they were built on, which ends here. What
    // the row lends the list is not on it, and is left as it is.
    value_utilities.repointValueAllocatorsFrom(&value, metered, lent);
    return value;
}

fn runLeadingFor(allocator: std.mem.Allocator, for_stmt: ast.ForStatement, context: ExecutionContext) !ExecutionResult {
    // geode#876: `FOR x IN <list> <data-modifying statement>` — run the body
    // once per element instead of projecting a RETURN. An empty collection
    // therefore writes nothing (zero iterations).
    if (for_stmt.body) |body| {
        // SONNY-6555 item 7: a body that reads runs over the FOR's whole
        // working table (one empty row in), not once per element: its
        // aggregate, DISTINCT, ORDER BY, SKIP / LIMIT read every element's
        // rows (ISO/IEC 39075:2024 14.8, 14.11).
        if (readsOnlyBody(body)) {
            var no_values = [_]Value{};
            const one_row = [_][]Value{&no_values};
            return @import("query_execution.zig").runReadForBody(allocator, for_stmt, body, &.{}, &one_row, context);
        }
        var cells = [_]Value{};
        var one = [_][]Value{&cells};
        return executeForWithBindings(allocator, for_stmt, .{ .columns = &.{}, .rows = &one, .flags = .empty }, context);
    }

    // One empty row in: the FOR's rows come from its list alone.
    var empty_row = [_]Value{};
    const input_rows = [_][]Value{&empty_row};
    return executeForReturn(allocator, for_stmt, &.{}, &input_rows, context);
}

// CANARY: REQ=REQ-AUDIT-LET-VALUES; FEATURE="ValuesStatement"; ASPECT=RowsAreTheWorkingTable; STATUS=TESTED; TEST=tests/test_audit_let_scope.zig; OWNER=engine; UPDATED=2026-12-24
/// `VALUES (.., ..), (.., ..) AS (a, b)`: its rows, or the query after it over them.
/// That query ran once per row (its aggregates, ORDER BY and window too), and
/// with no MATCH only its RETURN items were evaluated: a LET, a FILTER, an
/// ORDER BY and a LIMIT were dropped.
pub fn executeValues(allocator: std.mem.Allocator, values_stmt: ast.ValuesStatement, context: ExecutionContext) !ExecutionResult {
    const next: ?*ast.Query = if (values_stmt.next_statement) |statement| switch (statement.*) {
        .Query => |*query| query,
        else => return error.UnsupportedValuesChain,
    } else null;
    // The request's parameters are in scope of the row expressions.
    const env = Env{
        .allocator = allocator,
        .names = &.{},
        .values = &.{},
        .param_names = context.query_param_names,
        .param_values = context.query_param_values,
    };
    // The rows of a query after them borrow what they compute.
    const cells_of = if (next != null) value_utilities.lentAllocator(allocator) else allocator;

    var rows: std.ArrayList([]Value) = .empty;
    var columns: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (rows.items) |row| allocator.free(row);
        rows.deinit(allocator);
        for (columns.items) |column| allocator.free(column);
        columns.deinit(allocator);
    }
    for (values_stmt.rows) |exprs| {
        try rows.ensureUnusedCapacity(allocator, 1);
        // One value for each column name: the parser refuses another number.
        const row = try allocator.alloc(Value, exprs.len);
        @memset(row, .Null);
        rows.appendAssumeCapacity(row);
        for (exprs, row[0..exprs.len]) |expr, *cell| cell.* = try eval.evalExpr(cells_of, expr, env);
    }
    try columns.ensureTotalCapacity(allocator, values_stmt.column_names.len);
    for (values_stmt.column_names) |name| columns.appendAssumeCapacity(try allocator.dupe(u8, name));
    const column_names = try columns.toOwnedSlice(allocator);
    columns = .fromOwnedSlice(column_names);
    const table = ExecutionResult{ .columns = column_names, .rows = try rows.toOwnedSlice(allocator), .flags = .empty };
    columns = .empty;
    const query = next orelse return table;
    return @import("query_execution.zig").runOverTable(allocator, table, query, context);
}

pub fn executeExplain(allocator: std.mem.Allocator, exp: ast.ExplainStatement, context: ExecutionContext) anyerror!ExecutionResult {
    // M2: context now used for catalog access via dependency injection
    // EXPLAIN shows the query execution plan with cost estimates

    switch (exp.query.*) {
        .Query => |q| {
            var planned_query = q;
            if (try planned_read_runtime.buildPlanIfSupported(allocator, &planned_query, context)) |plan| {
                var owned_plan = plan;
                defer owned_plan.deinit(allocator);
                return buildPlannedExplainResult(allocator, owned_plan);
            }
        },
        else => {},
    }

    // Helper to format plan operations with stack buffer (performance optimization)
    const formatPlanOp = struct {
        fn format(alloc: std.mem.Allocator, comptime fmt: []const u8, args: anytype) ![]const u8 {
            var buf: [256]u8 = undefined;
            const result = try std.fmt.bufPrint(&buf, fmt, args);
            return try alloc.dupe(u8, result);
        }
    }.format;

    // Generate plan steps with cost information (pre-size for typical query)
    var plan_steps = try std.ArrayList(struct { op: []const u8, cost: i64 }).initCapacity(allocator, 10);
    defer plan_steps.deinit(allocator);
    // SONNY-6498: the rows copy each step's text; it was never freed.
    defer for (plan_steps.items) |step| allocator.free(step.op);

    // Track cumulative cost
    var total_cost: i64 = 0;

    // Analyze the query and build plan with cost estimates
    const query_stmt = exp.query.*;
    switch (query_stmt) {
        .Query => |q| {
            if (q.match.chains.len > 0) {
                const chain = q.match.chains[0];
                if (chain.head != null) {
                    // SONNY-6276: this plan is built only when the planned
                    // runtime declines the query (above), so the legacy
                    // executor runs it. It said IndexSeek for any catalog
                    // index on the first inline property or an indexed
                    // equality anywhere in the WHERE. SONNY-6941: it seeks
                    // where the legacy executor does (`legacyStartUsesIndex`,
                    // what its PROFILE reports), and scans otherwise.
                    if (planned_read_runtime.legacyStartUsesIndex(allocator, context, &q)) {
                        const index_cost: i64 = 10;
                        total_cost += index_cost;
                        try plan_steps.append(allocator, .{ .op = try formatPlanOp(allocator, "IndexSeek (cost: {})", .{index_cost}), .cost = index_cost });
                    } else {
                        // NodeScan base cost: 100 per node
                        const node_cost: i64 = 100;
                        total_cost += node_cost;
                        try plan_steps.append(allocator, .{ .op = try formatPlanOp(allocator, "NodeScan (cost: {})", .{node_cost}), .cost = node_cost });
                    }
                }
                if (chain.hops.len > 0) {
                    // ExpandRelationships cost: 50 per hop
                    const expand_cost: i64 = @intCast(chain.hops.len * 50);
                    total_cost += expand_cost;
                    try plan_steps.append(allocator, .{ .op = try formatPlanOp(allocator, "ExpandRelationships (cost: {})", .{expand_cost}), .cost = expand_cost });
                }
            }
            if (q.where_clause != null) {
                // Filter cost: 10 per condition
                const filter_cost: i64 = 10;
                total_cost += filter_cost;
                try plan_steps.append(allocator, .{ .op = try formatPlanOp(allocator, "Filter (cost: {})", .{filter_cost}), .cost = filter_cost });
            }
            if (q.filter_clause != null) {
                // Additional filter cost
                const filter_cost: i64 = 10;
                total_cost += filter_cost;
                try plan_steps.append(allocator, .{ .op = try formatPlanOp(allocator, "Filter FILTER clause (cost: {})", .{filter_cost}), .cost = filter_cost });
            }
            if (q.group_by != null) {
                // Aggregate cost: 200 for grouping
                const agg_cost: i64 = 200;
                total_cost += agg_cost;
                try plan_steps.append(allocator, .{ .op = try formatPlanOp(allocator, "Aggregate (cost: {})", .{agg_cost}), .cost = agg_cost });
            }
            if (q.order_by != null) {
                // Sort cost: 150 for sorting
                const sort_cost: i64 = 150;
                total_cost += sort_cost;
                try plan_steps.append(allocator, .{ .op = try formatPlanOp(allocator, "Sort (cost: {})", .{sort_cost}), .cost = sort_cost });
            }
            if (q.limit != null or q.offset != null) {
                // Limit cost: 5
                const limit_cost: i64 = 5;
                total_cost += limit_cost;
                try plan_steps.append(allocator, .{ .op = try formatPlanOp(allocator, "Limit (cost: {})", .{limit_cost}), .cost = limit_cost });
            }
            if (q.ret.distinct) {
                // Distinct cost: 100
                const distinct_cost: i64 = 100;
                total_cost += distinct_cost;
                try plan_steps.append(allocator, .{ .op = try formatPlanOp(allocator, "Distinct (cost: {})", .{distinct_cost}), .cost = distinct_cost });
            }
            // Project cost: 5
            const project_cost: i64 = 5;
            total_cost += project_cost;
            try plan_steps.append(allocator, .{ .op = try formatPlanOp(allocator, "Project (cost: {})", .{project_cost}), .cost = project_cost });
        },
        .Create => {
            // CREATE costs
            const create_node_cost: i64 = 50;
            const create_rel_cost: i64 = 75;
            total_cost += create_node_cost + create_rel_cost;

            try plan_steps.append(allocator, .{ .op = try formatPlanOp(allocator, "CreateNodes (cost: {})", .{create_node_cost}), .cost = create_node_cost });
            try plan_steps.append(allocator, .{ .op = try formatPlanOp(allocator, "CreateRelationships (cost: {})", .{create_rel_cost}), .cost = create_rel_cost });
        },
        .Delete => {
            // DELETE cost
            const delete_cost: i64 = 100;
            total_cost += delete_cost;
            try plan_steps.append(allocator, .{ .op = try formatPlanOp(allocator, "DeleteNodes (cost: {})", .{delete_cost}), .cost = delete_cost });
        },
        else => {
            const generic_cost: i64 = 50;
            total_cost += generic_cost;
            try plan_steps.append(allocator, .{ .op = try formatPlanOp(allocator, "ExecuteStatement (cost: {})", .{generic_cost}), .cost = generic_cost });
        },
    }

    // Create result with plan column. SONNY-6498: built so that a failed
    // allocation frees what was made (`ResultBuilder`); the result owns its
    // cells (they leaked with it).
    var b = result_utils.ResultBuilder.init(allocator);
    errdefer b.deinit();
    try b.column("plan");
    // Add header row
    try b.textRow(&.{"EXPLAIN"});
    // Add operation rows
    var line_buf: [512]u8 = undefined;
    for (plan_steps.items) |step| {
        try b.textRow(&.{try std.fmt.bufPrint(&line_buf, "  {s}", .{step.op})});
    }
    // Add total cost row
    try b.textRow(&.{try std.fmt.bufPrint(&line_buf, "Total cost: {}", .{total_cost})});
    return b.finish();
}

// CANARY: REQ=GAP-0868; FEATURE="PROFILE runtime telemetry"; ASPECT=WallClockTiming; STATUS=TESTED; TEST=tests/test_gap0868_profile_timing.zig; OWNER=execution; UPDATED=2026-06-10
// PROFILE executes the wrapped statement and returns execution statistics.
//
// Two result shapes:
//   - planned_query_profile: storage-native reads carry a RuntimeTrace with
//     REAL per-operator timing (time_ns, input_rows, rows per RuntimeOp) —
//     see planned_read_runtime.executeProfiledIfSupported.
//   - query_profile (fallback): non-Query statements (SHOW, DDL, ...) and
//     reads demoted by the concrete-tenant guard (GAP-0846/GAP-0509) are
//     executed through the generic dispatcher; GAP-0868 wraps that execution
//     in a CLOCK_MONOTONIC window and reports real statement-level `time_ms`
//     (previously a hard-coded `time = 1` placeholder). Per-operator timing
//     is NOT available on this path — the generic dispatcher exposes no
//     operator hooks; that residual is documented in docs/EXPLAIN_PROFILE.md.
pub fn executeProfile(allocator: std.mem.Allocator, prof: ast.ProfileStatement, context: ExecutionContext) anyerror!ExecutionResult {
    switch (prof.query.*) {
        .Query => |q| {
            var planned_query = q;
            if (try planned_read_runtime.executeProfiledIfSupported(
                allocator,
                &planned_query,
                context,
                context.query_param_names,
                context.query_param_values,
                true,
            )) |planned| {
                var owned_planned = planned;
                defer owned_planned.deinitMetadata(allocator);
                defer owned_planned.result.deinit(allocator);
                return buildPlannedProfileResult(allocator, owned_planned);
            }
        },
        else => {},
    }

    // Execute the wrapped statement under a real monotonic wall-clock window
    // (GAP-0868). The window covers exactly the statement's execution — not
    // parse (already done by the caller) and not profile-row construction.
    const profile_start_ns = monoNanosNow();
    var query_result = try executeStatementWithContext(allocator, prof.query.*, context);
    const profile_elapsed_ns = monoNanosNow() -| profile_start_ns;
    defer query_result.deinit(allocator);

    // Return profiling statistics. SONNY-6498: built so that a failed
    // allocation frees what was made (`ResultBuilder`).
    var b = result_utils.ResultBuilder.init(allocator);
    errdefer b.deinit();
    try b.column("metric");
    try b.column("value");
    // Profile type indicator
    try b.textRow(&.{ "profile", "query_profile" });
    // Row count
    try profileMetric(&b, "rows", .{ .Int = @intCast(query_result.rows.len) });
    // Column count
    try profileMetric(&b, "columns", .{ .Int = @intCast(query_result.columns.len) });
    // Execution time: real wall-clock milliseconds measured around the
    // wrapped statement (GAP-0868; replaces the old `time = 1` placeholder).
    try profileMetric(&b, "time_ms", .{ .Int = @intCast(profile_elapsed_ns / std.time.ns_per_ms) });
    // GAP-0535: every row value above is a fresh dupe (metric-name strings)
    // or a scalar — the result fully owns its value memory, so deinit is
    // leak-free under a strict allocator (this was the leak the GAP-0868
    // test originally had to hide behind an arena).
    return b.finish();
}

// CANARY: REQ=REQ-GPS-EXPLAIN-001; FEATURE="GPS EXPLAIN POLICY"; ASPECT=ExecutorFunction; STATUS=TESTED; TEST=tests/test_gps_explain_policy.zig; OWNER=security; UPDATED=2026-05-21
// CANARY: REQ=REQ-SONNY-6313-EXPLAIN-POLICY-GATES; FEATURE="GPS EXPLAIN POLICY"; ASPECT=SameQuestionsAsTheGates; STATUS=TESTED; TEST=tests/test_sonny6313_explain_policy_gates.zig; OWNER=security; UPDATED=2026-11-12
// EXPLAIN POLICY FOR <inner_query>
//
// Reports, one row per question, the GPS decisions the QUIC and gRPC
// handlers' gates would ask for the inner statement in this session, with
// columns:
//
//   step | action | resource | decision | reason_code
//
// SONNY-6313: the questions are the gates' own, for the session's graph:
//   * the read gate (`session_graph.programReadPermitted`):
//     `decide(match_, graph)` on every graph the statement reads
//     (`query_traits.programReadGraphList`), unless it reads no store;
//   * the write gate (`session_graph.requestChangePermitted`), for a
//     statement that changes data (`write_walk.statementActions`): the
//     actions `gps.changePermittedOn` asks on the graph it changes (CREATE,
//     UPDATE, DELETE; WRITE and SCHEMA for DDL; WRITE, CREATE, UPDATE and
//     DELETE for a change no finer action names), or, for a self-locking
//     procedure, `gps.writePermitted` (write on the database, refused by a
//     deny of a write on any graph).
// SONNY-6369: then the checks the executor makes itself: USE GRAPH's
// `mayBind`, the procedure gate (`gps.procedurePermitted`), and the DDL
// schema gates (`maySchema` on the graph, `maySchemaDatabase` for DDL
// catalogued database-wide).
// A statement nothing asks about (the security DDL, SHOW, session
// statements) reports the one action `classifyAction` derives, on the
// database. It used to report that one action on the database for every
// statement, which no graph-scoped policy matches (SONNY-2753) and which
// is not what the per-action gates ask (SONNY-2781).
//
// When the execution context carries no Principal, an unauthenticated decision
// is returned (reason_code = "no_principal") — GPS's standard behaviour.
pub fn executeExplainPolicy(allocator: std.mem.Allocator, ep: ast.ExplainPolicyStatement, context: ExecutionContext) anyerror!ExecutionResult {
    const gps = @import("../security/gps.zig");
    const principal_mod = @import("../security/principal.zig");
    const query_traits = @import("../query/query_traits.zig");
    const write_walk = @import("write_walk.zig");

    // Use the context's canonical Principal when available; otherwise fall back
    // to an anonymous stub so the call always reaches gps.decide().
    const anon_principal = principal_mod.Principal{
        .user_id = null,
        .username = null,
        .session_id = null,
        .tenant_id = null,
        .active_graph = null,
        .roles = &.{},
        .custom_roles = &.{},
        .auth_method = .anonymous,
        .auth_version = 0,
        .mfa_state = .none,
        .elevation_until = null,
        .api_key_id = null,
        .certificate_subject = null,
        .risk_context = .unknown,
        .source = .internal_service,
        .attributes = principal_mod.AttributeMap.emptySentinel(),
    };
    const principal: *const principal_mod.Principal = if (context.principal) |p| p else &anon_principal;

    // The inner statement as the one statement of a program, from the
    // session's graph, as the handlers plan a request.
    var stmts = [_]ast.Statement{ep.inner.*};
    const program = ast.Program{ .statements = &stmts };
    const start_graph = session_graph.current(context);
    const home_graph = if (context.graph_bound) start_graph else graph_store.DEFAULT_GRAPH_NAME;

    var asks = std.ArrayList(PolicyAsk).empty;
    defer asks.deinit(allocator);

    // The read gate.
    const analysis = query_traits.analyzeProgram(&program);
    const store_free = analysis.kind == .rows and analysis.is_store_free and query_traits.restOfProgramIsNoop(&analysis, start_graph);
    if (!store_free) {
        const graphs = try query_traits.programReadGraphList(allocator, &program, start_graph, home_graph);
        defer allocator.free(graphs);
        for (graphs) |g| try addPolicyAsk(allocator, &asks, .match_, g);
    }

    // The write gate.
    const actions = write_walk.statementActions(ep.inner, .{});
    var self_locking_write = false;
    if (actions.writesData()) {
        if (query_traits.isSelfLockingProgram(&program)) {
            self_locking_write = true;
            try addPolicyAsk(allocator, &asks, .write, null);
        } else {
            const g = query_traits.programGraph(&program, start_graph, home_graph) orelse start_graph;
            if (actions.create) try addPolicyAsk(allocator, &asks, .create, g);
            if (actions.update) try addPolicyAsk(allocator, &asks, .update, g);
            if (actions.delete) try addPolicyAsk(allocator, &asks, .delete, g);
            if (actions.schema) {
                try addPolicyAsk(allocator, &asks, .write, g);
                try addPolicyAsk(allocator, &asks, .schema, g);
            }
            if (actions.write) {
                for ([_]gps.Action{ .write, .create, .update, .delete }) |a| try addPolicyAsk(allocator, &asks, a, g);
            }
        }
    }

    // CANARY: REQ=REQ-SONNY-6369-EXPLAIN-POLICY-EXECUTOR-CHECKS; FEATURE="GPS EXPLAIN POLICY"; ASPECT=ExecutorGates; STATUS=TESTED; TEST=tests/test_sonny6369_query_exit_and_auth_residuals.zig; OWNER=security; UPDATED=2026-11-12
    // SONNY-6369: the checks the executor makes itself, after the handlers'
    // gates. They were not reported, so a statement those refused looked
    // allowed.
    var proc_name: ?[]u8 = null;
    defer if (proc_name) |n| allocator.free(n);
    switch (ep.inner.*) {
        // USE GRAPH (`session_graph.change`): `mayBind` on the graph it moves
        // to. A DSN-bound session does not move; the default graph needs no
        // check.
        .UseGraph => |ug| if (!context.graph_bound) {
            const target: ?[]const u8 = switch (query_traits.graphTarget(ug.graph_name)) {
                .current => null,
                .home => home_graph,
                .named => |n| n,
            };
            if (target) |g| {
                if (!std.mem.eql(u8, g, graph_store.DEFAULT_GRAPH_NAME)) try addPolicyAsk(allocator, &asks, .bind_graph, g);
            }
        },
        // The procedure gate (`procedure_registry.executeCallProcedure`):
        // read or write by the procedure's class, on the procedure, and no
        // deny on the graph it runs on (`gps.procedurePermitted`).
        .Call => |c| switch (c) {
            .Procedure => |proc| {
                const procedure_registry = @import("procedure_registry.zig");
                const procedure_access = @import("procedure_access.zig");
                proc_name = try procedure_registry.extractNormalizedProcName(allocator, proc);
                const action: gps.Action = switch (procedure_access.classifyProcedureName(proc_name.?)) {
                    .read_only => .read,
                    .mutating => .write,
                };
                // SONNY-7103: every procedure runs on the session's graph,
                // the fulltext ones included.
                try addAsk(allocator, &asks, .{ .action = action, .graph = start_graph, .procedure = proc_name.? });
            },
            .Subquery => {},
        },
        // The DDL schema gates (`session_graph.authorizeSchemaChange`,
        // `authorizeCatalogSchemaChange`, `maySchemaDatabase`): schema and
        // bind on the graph the statement names or runs on, and, for DDL
        // catalogued database-wide, schema on every graph.
        .CreateGraph => |cg| try addSchemaAsks(allocator, &asks, cg.name),
        .DropGraph => |dg| try addSchemaAsks(allocator, &asks, dg.name),
        .CreateIndex => |ci| {
            // SONNY-7103: a fulltext index is the session graph's, as any.
            _ = ci;
            try addSchemaAsks(allocator, &asks, start_graph);
            try addAsk(allocator, &asks, .{ .action = .schema, .graph = "*", .everywhere = true });
        },
        .DropIndex => {
            try addSchemaAsks(allocator, &asks, graph_store.DEFAULT_GRAPH_NAME);
            try addAsk(allocator, &asks, .{ .action = .schema, .graph = "*", .everywhere = true });
        },
        .CreateConstraint, .DropConstraint => {
            try addSchemaAsks(allocator, &asks, start_graph);
            try addAsk(allocator, &asks, .{ .action = .schema, .graph = "*", .everywhere = true });
        },
        .CreateSchema, .DropSchema => try addAsk(allocator, &asks, .{ .action = .schema, .graph = "*", .everywhere = true }),
        else => {},
    }

    // Nothing asks: the one action the statement names, on the database.
    if (asks.items.len == 0) try addPolicyAsk(allocator, &asks, classifyAction(ep.inner.*), null);

    const columns = try allocator.alloc([]const u8, 5);
    columns[0] = try allocator.dupe(u8, "step");
    columns[1] = try allocator.dupe(u8, "action");
    columns[2] = try allocator.dupe(u8, "resource");
    columns[3] = try allocator.dupe(u8, "decision");
    columns[4] = try allocator.dupe(u8, "reason_code");

    const rows = try allocator.alloc([]Value, asks.items.len);
    for (asks.items, 0..) |ask, i| {
        const req = gps.DecisionRequest{
            .principal = principal,
            .action = ask.action,
            .resource = if (ask.procedure) |name|
                gps.ResourceRef{ .procedure = name }
            else if (ask.graph) |g|
                gps.ResourceRef{ .graph = g }
            else
                gps.ResourceRef{ .database = {} },
        };
        var decision = try gps.decide(allocator, &req);
        if (decision.kind == .allow) {
            // `gps.writePermitted` also refuses a change of every graph when
            // a write is denied on any one graph; `schemaPermittedEverywhere`
            // likewise for schema; `procedurePermitted` when the action is
            // denied on the graph the procedure runs on.
            if (self_locking_write and ask.graph == null and ask.procedure == null and !gps.writePermitted(allocator, principal)) {
                decision = .{ .kind = .deny, .reason_code = "deny_on_a_graph" };
            } else if (ask.everywhere and !gps.schemaPermittedEverywhere(allocator, principal)) {
                decision = .{ .kind = .deny, .reason_code = "deny_on_a_graph" };
            } else if (ask.procedure) |name| {
                if (!try gps.procedurePermitted(allocator, principal, ask.action, name, ask.graph.?)) {
                    decision = .{ .kind = .deny, .reason_code = "deny_on_graph" };
                }
            }
        }
        const row = try allocator.alloc(Value, 5);
        row[0] = Value{ .Int = @intCast(i + 1) };
        row[1] = Value{ .Str = try allocator.dupe(u8, @tagName(ask.action)) };
        row[2] = Value{ .Str = if (ask.procedure) |name|
            try std.fmt.allocPrint(allocator, "procedure:{s}", .{name})
        else if (ask.graph) |g|
            try std.fmt.allocPrint(allocator, "graph:{s}", .{g})
        else
            try allocator.dupe(u8, "database") };
        row[3] = Value{ .Str = try allocator.dupe(u8, @tagName(decision.kind)) };
        row[4] = Value{ .Str = try allocator.dupe(u8, decision.reason_code) };
        rows[i] = row;
    }

    return ExecutionResult{
        .columns = columns,
        .rows = rows,
        .flags = std.ArrayList([]const u8).empty,
        .owns_value_memory = true,
    };
}

/// One question EXPLAIN POLICY reports: `action` on `graph`, or on the
/// database when null; on `procedure` when set (`graph` is then the graph it
/// runs on, whose denies also refuse it). `everywhere`: schema on every
/// graph (`graph` "*", and no deny on any graph).
const PolicyAsk = struct {
    action: @import("../security/gps.zig").Action,
    graph: ?[]const u8,
    procedure: ?[]const u8 = null,
    everywhere: bool = false,
};

fn optEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn addAsk(allocator: std.mem.Allocator, asks: *std.ArrayList(PolicyAsk), ask: PolicyAsk) !void {
    for (asks.items) |a| {
        if (a.action == ask.action and a.everywhere == ask.everywhere and optEql(a.graph, ask.graph) and optEql(a.procedure, ask.procedure)) return;
    }
    try asks.append(allocator, ask);
}

fn addPolicyAsk(allocator: std.mem.Allocator, asks: *std.ArrayList(PolicyAsk), action: @import("../security/gps.zig").Action, graph: ?[]const u8) !void {
    try addAsk(allocator, asks, .{ .action = action, .graph = graph });
}

/// SONNY-6369: what `session_graph.maySchema` asks for DDL on `graph`:
/// schema on it, and bind (`mayBind`; the default graph needs none).
fn addSchemaAsks(allocator: std.mem.Allocator, asks: *std.ArrayList(PolicyAsk), graph: []const u8) !void {
    try addPolicyAsk(allocator, asks, .schema, graph);
    if (!std.mem.eql(u8, graph, graph_store.DEFAULT_GRAPH_NAME)) try addPolicyAsk(allocator, asks, .bind_graph, graph);
}

/// Map an AST Statement to the GPS Action it primarily requires. EXPLAIN
/// POLICY reports it for a statement neither handler gate asks about.
fn classifyAction(stmt: ast.Statement) @import("../security/gps.zig").Action {
    const gps = @import("../security/gps.zig");
    _ = gps; // Action enum values referenced via return type
    return switch (stmt) {
        // Read operations
        .Query, .Union, .ScanValues, .InsertValue => .match_,
        // Write / graph mutation
        .Create, .Insert, .Merge => .create,
        .Delete => .delete,
        // Schema / DDL
        .CreateIndex, .DropIndex, .CreateConstraint, .DropConstraint, .CreateSchema, .DropSchema, .CreateGraph, .DropGraph, .CreateGraphType, .DropGraphType, .CreatePolicy, .DropPolicy, .AlterPolicy => .schema,
        // Auth admin
        .CreateUser, .AlterUser, .DropUser, .CreateRole, .DropRole, .Grant, .Revoke => .admin_user,
        // geode#876: a FOR carrying a data-modifying body is a WRITE, and GPS
        // must see it as one. A read-only `FOR ... RETURN` keeps .show_metadata.
        // CANARY: REQ=REQ-GQL-FOR-WRITE-BODY-876-CLASSIFY; FEATURE="ForStatement"; ASPECT=GpsActionClassification; STATUS=TESTED; TEST=tests/test_for_write_body.zig; OWNER=query_traits; UPDATED=2026-08-29
        .For => |f| if (f.body) |body| classifyQueryAction(body) else .show_metadata,
        // Metadata / introspection
        .Show, .Values, .Explain, .ExplainPolicy, .Profile, .Call, .Backup, .Restore, .SessionSet, .SessionReset, .SessionClose, .UseGraph, .StartTransaction, .Commit, .Rollback => .show_metadata,
    };
}

/// Map a Query body to the GPS Action its clauses require. Mirrors the
/// statement-level mapping above: DELETE > CREATE/MERGE > SET/REMOVE > read.
fn classifyQueryAction(q: *const ast.Query) @import("../security/gps.zig").Action {
    if (q.delete_items.len > 0) return .delete;
    if (q.create_pattern != null or q.merge_statement != null) return .create;
    if (q.set_clauses.len > 0 or q.remove_clauses.len > 0) return .update;
    return .match_;
}

fn buildPlannedExplainResult(allocator: std.mem.Allocator, plan: planned_read_runtime.Plan) !ExecutionResult {
    // SONNY-6498: built so that a failed allocation frees what was made.
    var b = result_utils.ResultBuilder.init(allocator);
    errdefer b.deinit();
    try b.column("plan");
    for (plan.ops) |op| try b.textRow(&.{plannedOpName(op.kind)});
    // GAP-0535: all row values are fresh dupes — fully owned.
    return b.finish();
}

/// One `metric, value` row of a PROFILE result.
fn profileMetric(b: *result_utils.ResultBuilder, metric: []const u8, value: Value) !void {
    const r = try b.row(2);
    r[0] = try b.text(metric);
    r[1] = value;
}

fn buildPlannedProfileResult(allocator: std.mem.Allocator, planned: planned_read_runtime.ProfiledExecution) !ExecutionResult {
    // SONNY-6498: built so that a failed allocation frees what was made.
    var b = result_utils.ResultBuilder.init(allocator);
    errdefer b.deinit();
    try b.column("metric");
    try b.column("value");
    try b.textRow(&.{ "profile", "planned_query_profile" });
    try profileMetric(&b, "rows", .{ .Int = @intCast(planned.result.rows.len) });
    try profileMetric(&b, "columns", .{ .Int = @intCast(planned.result.columns.len) });
    try profileMetric(&b, "time_ns", .{ .Int = @intCast(planned.trace.totalTimeNs()) });
    try profileMetric(&b, "operators", .{ .Int = @intCast(planned.trace.ops.len) });
    // GAP-0535: all row values are fresh dupes or scalars — fully owned.
    return b.finish();
}

fn plannedOpName(kind: planned_read_runtime.OpKind) []const u8 {
    return switch (kind) {
        .ConstProjection => "ConstProjection",
        .AllNodesScan => "AllNodesScan",
        .LabelScan => "LabelScan",
        .ExpandOut => "ExpandOut",
        .ExpandIn => "ExpandIn",
        .ExpandEither => "ExpandEither",
        .OptionalMatch => "OptionalMatch",
        .VarLengthExpand => "VarLengthExpand",
        .ShortestPath => "ShortestPath",
        .PathModeExpand => "PathModeExpand",
        .PathCapture => "PathCapture",
        .CallProcedure => "CallProcedure",
        .CallSubquery => "CallSubquery",
        .Create => "Create",
        .Merge => "Merge",
        .Set => "Set",
        .Remove => "Remove",
        .Delete => "Delete",
        .RecursiveCTE => "RecursiveCTE",
        .QueryChain => "QueryChain",
        .LegacyExecute => "LegacyExecute",
        .Filter => "Filter",
        .Aggregate => "Aggregate",
        .Project => "Project",
        .Distinct => "Distinct",
        .Limit => "Limit",
        .Sort => "Sort",
        .IndexSeek => "IndexSeek",
    };
}
const Catalog = @import("../schema/catalog.zig").Catalog;
const testing = std.testing;

test "executeShow tables reads persisted snapshot state" {
    const saved_override = graph_store.saveDataDirOverride();
    defer saved_override.restore();
    graph_store.deinitGlobalStore();
    defer graph_store.deinitGlobalStore();

    var store_tmp = testing.tmpDir(.{});
    defer store_tmp.cleanup();

    const store_dir = try tmpDirRealpathAlloc(testing.allocator, &store_tmp.sub_path);
    defer testing.allocator.free(store_dir);

    const store = try graph_store.initGlobalStore(testing.allocator, store_dir);
    var labels = [_][]const u8{"Person"};
    _ = try store.createNodeWithGraph(&labels, "default");

    const adapter = graph_store.getGlobalAdapter() orelse return error.AdapterNotInitialized;
    try adapter.checkpointAll();

    // Simulate a stale compatibility cache; SHOW TABLES must re-read persisted storage.
    try store.clearNodes();

    var catalog_tmp = testing.tmpDir(.{});
    defer catalog_tmp.cleanup();

    const catalog_dir = try tmpDirRealpathAlloc(testing.allocator, &catalog_tmp.sub_path);
    defer testing.allocator.free(catalog_dir);

    const catalog = try Catalog.init(testing.allocator, catalog_dir);
    defer {
        catalog.deinit();
        testing.allocator.destroy(catalog);
    }

    var result = try executeShow(
        testing.allocator,
        .{ .show_type = .tables },
        .{ .catalog = catalog },
    );
    defer result.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), result.rows.len);
    try testing.expect(result.rows[0].len >= 1);
    try testing.expect(result.rows[0][0] == .Str);
    try testing.expectEqualStrings("Person", result.rows[0][0].Str);
}
