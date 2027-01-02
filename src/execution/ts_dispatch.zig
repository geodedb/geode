/// Timeseries Dispatch Module
///
/// Handles routing for the `geode.ts.*` procedure family — the native GQL
/// surface over the timeseries-storage backed Store. This is the direct analog
/// of `fts_dispatch.zig` (the `geode.fts.*` family): row-returning and write
/// operations are exposed via the ISO/IEC 39075:2024 `CALL <proc>(args) [YIELD …]`
/// surface, returning ordinary `ExecutionResult{ columns, rows }` tables that
/// flow over the same in-process / QUIC / gRPC result encoder as every other
/// procedure — no client or transport change, no grammar change (runtime
/// dotted-name dispatch).
///
/// Before this family, there was NO GQL way to WRITE or richly query timeseries
/// over the wire; the 13 scalar `timeseries.*` eval FUNCTIONS only read. The
/// row-returning queries (`range`, `last`, `bucket_avg`, `sample_by`) and the
/// ingest verbs (`insert`, `insert_many`) become procedures because ISO GQL
/// exposes a row set ONLY through `CALL … YIELD`.
///
/// Procedures:
///   - geode.ts.insert(device_id, metric, ts, value)            → YIELD inserted
///   - geode.ts.insert_many(device_id, metric, points)          → YIELD inserted
///   - geode.ts.range(device_id, metric, start_ts, end_ts)      → YIELD ts, value
///   - geode.ts.last(device_id, metric)                         → YIELD ts, value
///   - geode.ts.bucket_avg(device_id, metric, start_ts, end_ts, bucket_seconds)
///                                                              → YIELD bucket_ts, avg
///   - geode.ts.sample_by(device_id, metric, interval_ms, start_ts, end_ts, agg)
///                                                              → YIELD bucket_ts, value
///
/// Value type: i64 ONLY in this surface. A GQL `Int` maps to storage `i64`
/// losslessly (identity). A GQL float literal (`DoubleLit`/`RealLit`/`Decimal`)
/// for a `value`/`ts` argument is REJECTED with `error.TypeMismatch` — there is
/// no wired f64 (`PointF64`) lane through the Store, so accepting a Double would
/// force a silent lossy choice. The float lane is a deferred, explicit follow-up.
///
/// Store resolution: the server-wide store (`getTimeseriesStoreForGraph(null)`).
/// The series a call names belongs to the session's tenant and graph
/// (`ts_scope.seriesKey`), never to anything in the arguments. A missing store
/// is `error.Unsupported` (a clear failure, not a silent empty set).
const std = @import("std");
const ast = @import("../gql/ast.zig");
const value_types = @import("../value_types.zig");
const eval = @import("../eval.zig");
const ts = @import("../timeseries/timeseries.zig");

const execution = @import("../execution.zig");
const cluster_mod = @import("../distributed/cluster.zig");
const execution_helpers = @import("execution_helpers.zig");
const result_utils = @import("result_utils.zig");
const ts_scope = @import("ts_scope.zig");
const fle_admin = @import("fle_admin.zig");
const graph_store = @import("../graph_store.zig");
const tenant_registry = @import("../security/tenant_registry.zig");
const scope_lock = @import("../security/scope_lock.zig");
const audit = @import("../security/audit.zig");
const read_budget = @import("../read_budget.zig");
const logging = @import("logging");
const log = logging.scoped("timeseries");
const filterYieldColumns = execution_helpers.filterYieldColumns;
const ExecutionResult = execution.ExecutionResult;
const ExecutionContext = execution.ExecutionContext;

const Value = value_types.Value;
const Aggregation = ts.lib.store.Aggregation;

/// Execute a `geode.ts.*` procedure. Returns null if the procedure name is not
/// recognized by this dispatcher (the router falls through to UnknownProcedure).
///
/// `proc_name` is the ASCII-lowercased, dotted procedure name (e.g.
/// "geode.ts.range") produced by `procedure_registry.extractNormalizedProcName`.
pub fn execute(
    allocator: std.mem.Allocator,
    proc_name: []const u8,
    call_stmt: ast.CallProcedure,
    context: ExecutionContext,
) !?ExecutionResult {
    // Charges the read scope, where one is installed; forwards otherwise.
    var metered = read_budget.MeteredAllocator{ .inner = allocator };
    return route(metered.allocator(), proc_name, call_stmt, context) catch |err|
        if (err == error.OutOfMemory and read_budget.exceeded()) error.ReadQueryBudgetExceeded else err;
}

fn route(allocator: std.mem.Allocator, proc_name: []const u8, call_stmt: ast.CallProcedure, context: ExecutionContext) !?ExecutionResult {
    if (std.mem.eql(u8, proc_name, "geode.ts.insert")) return try handleInsert(allocator, call_stmt, context);
    if (std.mem.eql(u8, proc_name, "geode.ts.insert_many")) return try handleInsertMany(allocator, call_stmt, context);
    if (std.mem.eql(u8, proc_name, "geode.ts.assign")) return try handleAssign(allocator, call_stmt, context);
    if (std.mem.eql(u8, proc_name, "geode.ts.range")) return try handleRange(allocator, call_stmt, context);
    if (std.mem.eql(u8, proc_name, "geode.ts.last")) return try handleLast(allocator, call_stmt, context);
    if (std.mem.eql(u8, proc_name, "geode.ts.bucket_avg")) return try handleBucketAvg(allocator, call_stmt, context);
    if (std.mem.eql(u8, proc_name, "geode.ts.sample_by")) return try handleSampleBy(allocator, call_stmt, context);
    return null;
}

// ---------------------------------------------------------------------------
// Argument extraction helpers (mirror fts_dispatch's literal-only contract).
// ---------------------------------------------------------------------------

/// The positional argument list of the CALL, or `error.InvalidArgs` if the
/// CallProcedure is not a plain procedure call expression.
fn args(call_stmt: ast.CallProcedure) ![]*ast.Expr {
    return switch (call_stmt.procedure) {
        .Call => |call| call.args,
        else => error.InvalidArgs,
    };
}

/// Extract an integer literal argument. Accepts the AST `.Int` literal (i64)
/// and a unary-negated integer (`-1` parses as `Unary{ .op = .Neg, .expr =
/// .Int }`, not a literal `.Int = -1`). A float literal
/// (`.DoubleLit`/`.RealLit`/`.Decimal`) or any other expression kind is rejected
/// with `error.TypeMismatch` — i64-only ingest.
fn literalInt(expr: *const ast.Expr) error{ TypeMismatch, IntegerOverflow }!i64 {
    return switch (expr.*) {
        .Int => |n| n,
        .Unary => |u| switch (u.op) {
            .Neg => blk: {
                const inner = try literalInt(u.expr);
                break :blk std.math.negate(inner) catch return error.IntegerOverflow;
            },
            .Pos => try literalInt(u.expr),
            else => error.TypeMismatch,
        },
        else => error.TypeMismatch,
    };
}

/// Extract a string literal argument (the form a quoted GQL string parses to).
fn literalString(expr: *const ast.Expr) ![]const u8 {
    return switch (expr.*) {
        .String => |s| s,
        else => error.TypeMismatch,
    };
}

/// Extract the element slice from a list-literal expression. A GQL `[...]`
/// literal parses to `Expr.List` (or `Expr.ArrayLit` on the array-constructor
/// path); both carry `[]*Expr`. Anything else is `error.TypeMismatch`.
fn asExprList(expr: *ast.Expr) ![]*ast.Expr {
    return switch (expr.*) {
        .List => |items| items,
        .ArrayLit => |items| items,
        else => error.TypeMismatch,
    };
}

/// Resolve the timeseries Store on the DEFAULT graph / global pointer, mirroring
/// the FTS facade resolution posture. A missing store is a hard failure.
fn resolveStore() !*ts.Store {
    return eval.getTimeseriesStoreForGraph(null) orelse error.Unsupported;
}

/// Under strict tenancy no session reads the default tenant's series, which is
/// where every series written before series had a tenant is. Called when the
/// server starts strict and when a new tenant turns strict tenancy on.
pub fn warnSeriesWithoutTenant(allocator: std.mem.Allocator) void {
    const store = resolveStore() catch return;
    const count = store.countUnscopedSeries(allocator) catch |err| {
        log.warn("timeseries.series_without_tenant: could not count them", &.{logging.Attr.string("error", @errorName(err))});
        return;
    };
    if (count == 0) return;
    var buf: [320]u8 = undefined;
    log.warn(std.fmt.bufPrint(&buf, "timeseries.series_without_tenant: {d} time-series series belong to the default tenant and graph and no tenant session can read them. Copy each to its tenant with CALL geode.ts.assign(device_id, metric, tenant, graph) (docs/TIMESERIES.md)", .{count}) catch "timeseries.series_without_tenant", &.{});
}

/// A refused width, row count or sum is the caller's argument (22023).
fn mapReadError(err: anyerror) error{ OutOfMemory, InvalidArgs, Unsupported, ReadQueryCancelled, ReadQueryBudgetExceeded } {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ReadQueryCancelled => error.ReadQueryCancelled,
        error.ReadQueryBudgetExceeded => error.ReadQueryBudgetExceeded,
        error.InvalidInterval, error.TooManyRows, error.ValueOutOfRange => error.InvalidArgs,
        else => error.Unsupported,
    };
}

/// Anything the engine refuses other than the batch size is a storage failure.
fn mapInsertError(err: anyerror) error{ OutOfMemory, InvalidArgs, TimeseriesTimestampOutOfRange, StorageWriteFailed } {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BatchTooLarge => error.InvalidArgs,
        error.TimestampOutOfRange => error.TimeseriesTimestampOutOfRange,
        else => {
            log.err("timeseries.write_failed", &.{logging.Attr.string("error", @errorName(err))});
            return error.StorageWriteFailed;
        },
    };
}

/// The key of the series the first two positional args `(device_id, metric)`
/// name in the session's tenant and graph, once the session may `access` it. A
/// negative `device_id` is rejected with `error.InvalidArgs`.
fn keyOf(allocator: std.mem.Allocator, context: ExecutionContext, access: ts_scope.Access, a: []*ast.Expr) !ts.SeriesKey {
    const device_i64 = try literalInt(a[0]);
    if (device_i64 < 0) return error.InvalidArgs;
    return ts_scope.seriesKey(allocator, context, access, device_i64, try literalString(a[1]));
}

/// Project the YIELD columns when present (e.g. `YIELD value` only), matching
/// the FTS path exactly. The YIELD names match the result columns
/// case-insensitively.
fn maybeYield(allocator: std.mem.Allocator, result: ExecutionResult, call_stmt: ast.CallProcedure) !ExecutionResult {
    var r = result;
    if (call_stmt.yield_items) |yield_items| {
        r = try filterYieldColumns(allocator, r, yield_items);
    }
    return r;
}

/// Allocate a 1-row `inserted = n` status table (the write-procedure result).
fn insertedTable(allocator: std.mem.Allocator, n: i64) !ExecutionResult {
    const columns = try allocator.alloc([]const u8, 1);
    columns[0] = try allocator.dupe(u8, "inserted");
    const rows = try allocator.alloc([]Value, 1);
    rows[0] = try allocator.alloc(Value, 1);
    rows[0][0] = Value{ .Int = n };
    return ExecutionResult{
        .columns = columns,
        .rows = rows,
        .flags = std.ArrayList([]const u8).empty,
    };
}

// ---------------------------------------------------------------------------
// WRITE procedures (classified .mutating by default — left out of
// procedure_access.read_only_procedure_names).
// ---------------------------------------------------------------------------

/// `geode.ts.insert(device_id, metric, ts, value)` → 1-row `inserted = 1`.
fn handleInsert(allocator: std.mem.Allocator, call_stmt: ast.CallProcedure, context: ExecutionContext) !ExecutionResult {
    // Cluster fail-closed: ts points are durable (WAL) but have no Raft slice —
    // an ungated ingest lands on ONE node and silently diverges. See
    // docs/TIMESERIES.md (cluster limitation).
    // CANARY: REQ=REQ-DIST-CLUSTER-FAILCLOSED-UNREPLICATED; FEATURE="DistributedCluster"; ASPECT=GateTsIngest; STATUS=TESTED; TEST=tests/test_cluster_replicable_mutations.zig; OWNER=distributed; UPDATED=2026-06-10
    try cluster_mod.gateUnreplicatedWrite();
    const a = try args(call_stmt);
    if (a.len != 4) return error.InvalidArgs;
    const key = try keyOf(allocator, context, .write, a);
    const pt = ts.Point{ .ts = try literalInt(a[2]), .value = try literalInt(a[3]) };
    const store = try resolveStore();
    store.insertMany(key, &.{pt}) catch |err| return mapInsertError(err);
    const result = try insertedTable(allocator, 1);
    return try maybeYield(allocator, result, call_stmt);
}

/// `geode.ts.insert_many(device_id, metric, points)` where `points` is a list
/// of 2-element `[ts, value]` Int lists, e.g. `[[100, 72], [110, 73]]`. Returns
/// 1-row `inserted = N`. One sort + one WAL append for the whole batch.
fn handleInsertMany(allocator: std.mem.Allocator, call_stmt: ast.CallProcedure, context: ExecutionContext) !ExecutionResult {
    // Cluster fail-closed: ts points are durable (WAL) but have no Raft slice —
    // an ungated ingest lands on ONE node and silently diverges. See
    // docs/TIMESERIES.md (cluster limitation).
    try cluster_mod.gateUnreplicatedWrite();
    const a = try args(call_stmt);
    if (a.len != 3) return error.InvalidArgs;
    const key = try keyOf(allocator, context, .write, a);

    // The `points` argument is a list literal of 2-element [ts, value] lists.
    // Accept either AST list variant (.List / .ArrayLit).
    const points_list = try asExprList(a[2]);

    // Build the point slice on a temp arena (freed after the single insertMany).
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const pts = try aa.alloc(ts.Point, points_list.len);
    for (points_list, 0..) |inner_expr, i| {
        const inner = try asExprList(inner_expr);
        if (inner.len != 2) return error.InvalidArgs;
        pts[i] = ts.Point{ .ts = try literalInt(inner[0]), .value = try literalInt(inner[1]) };
    }

    const store = try resolveStore();
    store.insertMany(key, pts) catch |err| return mapInsertError(err);

    const result = try insertedTable(allocator, @intCast(points_list.len));
    return try maybeYield(allocator, result, call_stmt);
}

// CANARY: REQ=REQ-TS-ASSIGN-AUDIT-001; FEATURE="TimeSeriesAssign"; ASPECT=Audit; STATUS=TESTED; TEST=tests/test_audit_ts_wire.zig; OWNER=security; UPDATED=2026-12-22
/// What the audit log says of one `geode.ts.assign`, refused, failed or done.
const AssignAudit = struct {
    device_id: ?i64 = null,
    metric: []const u8 = "",
    tenant: []const u8 = "",
    graph: []const u8 = "",
    copied: u64 = 0,

    /// As much of the target as the arguments name.
    fn of(call_stmt: ast.CallProcedure) AssignAudit {
        var entry = AssignAudit{};
        const a = args(call_stmt) catch return entry;
        if (a.len > 0) entry.device_id = literalInt(a[0]) catch null;
        if (a.len > 1) entry.metric = literalString(a[1]) catch "";
        if (a.len > 2) entry.tenant = literalString(a[2]) catch "";
        if (a.len > 3) entry.graph = literalString(a[3]) catch "";
        return entry;
    }

    /// Names are cut at a character boundary; the metric's length and hash
    /// still tell two long ones apart.
    fn shortened(name: []const u8) []const u8 {
        if (name.len <= 96) return name;
        var n: usize = 96;
        while (n > 0 and name[n] & 0xc0 == 0x80) n -= 1;
        return name[0..n];
    }

    fn record(self: AssignAudit, allocator: std.mem.Allocator, context: ExecutionContext, failure: ?anyerror) void {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(self.metric, &digest, .{});
        const hash = std.fmt.bytesToHex(digest[0..8].*, .lower);
        // Three names of 96 bytes, each byte at most four once escaped.
        var buf: [1536]u8 = undefined;
        // Names are quoted and escaped, so that none can pass for a field.
        const details = std.fmt.bufPrint(&buf, "device_id={?d} metric=\"{f}\" metric_bytes={d} metric_sha256={s} source=default/default tenant=\"{f}\" graph=\"{f}\" points={d} outcome={s}", .{
            self.device_id,                            std.zig.fmtString(shortened(self.metric)), self.metric.len, &hash,
            std.zig.fmtString(shortened(self.tenant)), std.zig.fmtString(shortened(self.graph)),  self.copied,     if (failure) |err| @errorName(err) else "copied",
        }) catch "time-series assignment";
        const refused = if (failure) |err| switch (err) {
            error.Unauthorized, error.Unauthenticated, error.InvalidArgs, error.ClusterNotLeader, error.ClusterWriteNotReplicable => true,
            else => false,
        } else false;
        audit.logSecurityGraphEvent(allocator, .{
            .event_type = if (failure) |err| (if (err == error.Unauthorized or err == error.Unauthenticated) .access_denied else .configuration_change) else .configuration_change,
            .action = "geode.ts.assign",
            .user_id = if (context.principal) |p| (p.user_id orelse 0) else 0,
            .username = context.user orelse "",
            .details = details,
            .result_failure = refused,
            .result_error = failure != null and !refused,
        });
    }
};

pub fn authorizeAssign(allocator: std.mem.Allocator, call_stmt: ast.CallProcedure, context: ExecutionContext) !void {
    fle_admin.requireAdminFor(allocator, "geode.ts.assign", context, "time-series assignment") catch |err| {
        AssignAudit.of(call_stmt).record(allocator, context, err);
        return err;
    };
}

// CANARY: REQ=REQ-TS-SCOPE-002; FEATURE="TimeSeriesScope"; ASPECT=AssignOldSeries; STATUS=TESTED; TEST=tests/test_audit_ts_wire.zig; OWNER=security; UPDATED=2026-12-22
/// `geode.ts.assign(device_id, metric, tenant, graph)` → 1-row `copied = n`.
/// Admin only: copy the series of the default tenant and graph, where every
/// series written before scopes is, to `tenant` and `graph`.
fn handleAssign(allocator: std.mem.Allocator, call_stmt: ast.CallProcedure, context: ExecutionContext) !ExecutionResult {
    var entry = AssignAudit.of(call_stmt);
    assign(allocator, call_stmt, &entry.copied) catch |err| {
        entry.record(allocator, context, err);
        return err;
    };
    entry.record(allocator, context, null);

    var built = result_utils.ResultBuilder.init(allocator);
    errdefer built.deinit();
    try built.column("copied");
    const row = try built.row(1);
    row[0] = .{ .Int = @intCast(entry.copied) };
    return try maybeYield(allocator, try built.finish(), call_stmt);
}

fn assign(allocator: std.mem.Allocator, call_stmt: ast.CallProcedure, copied: *u64) !void {
    try cluster_mod.gateUnreplicatedWrite();
    const a = try args(call_stmt);
    if (a.len != 4) return error.InvalidArgs;
    const device_id = try literalInt(a[0]);
    if (device_id < 0) return error.InvalidArgs;
    const metric = try literalString(a[1]);
    const tenant_name = try literalString(a[2]);
    const graph = try literalString(a[3]);

    const tenant: ?[]const u8 = if (tenant_name.len == 0 or std.mem.eql(u8, tenant_name, tenant_registry.DEFAULT_TENANT_ID)) null else tenant_name;
    if (tenant == null and std.mem.eql(u8, graph, graph_store.DEFAULT_GRAPH_NAME)) return error.InvalidArgs;
    // The engine's own graphs hold no user series, and points cannot be deleted.
    if (graph_store.isInternalGraphName(graph)) return error.InvalidArgs;
    // Taken before the key is derived: a target that changes after this fails
    // the first window.
    var target = try AssignTarget.of(allocator, tenant, graph);
    const from = try ts_scope.keyIn(allocator, null, graph_store.DEFAULT_GRAPH_NAME, device_id, metric);
    const to = ts_scope.keyIn(allocator, tenant, graph, device_id, metric) catch |err| return switch (err) {
        error.Unauthorized => error.InvalidArgs,
        else => err,
    };
    const store = try resolveStore();
    // A write procedure has no scope of its own: this one carries the cancel
    // and the budget.
    var scope = read_budget.Scope.init();
    read_budget.beginScope(&scope);
    defer read_budget.endScope(&scope);
    store.copySeriesGuarded(from, to, copied, target.guard()) catch |err| return switch (err) {
        error.AssignTargetGone => error.InvalidArgs,
        error.ReadQueryCancelled, error.ReadQueryBudgetExceeded, error.SeriesReadFailed => mapReadError(err),
        else => mapInsertError(err),
    };
}

/// The tenant and graph an assignment writes to, as they were when it began.
const AssignTarget = struct {
    allocator: std.mem.Allocator,
    tenant: ?[]const u8,
    graph: []const u8,
    registered_at: ?i64,
    graph_uuid: ?[16]u8,

    /// `InvalidArgs` for a tenant that is not registered or is being dropped.
    fn of(allocator: std.mem.Allocator, tenant: ?[]const u8, graph: []const u8) !AssignTarget {
        return .{
            .allocator = allocator,
            .tenant = tenant,
            .graph = graph,
            .registered_at = try registeredAt(allocator, tenant),
            .graph_uuid = graphUuid(graph),
        };
    }

    /// Null when no registry holds the tenant to any time.
    fn registeredAt(allocator: std.mem.Allocator, tenant: ?[]const u8) !?i64 {
        const tid = tenant orelse return null;
        const registry = tenant_registry.getGlobalRegistry() orelse return null;
        if (registry.isDropping(tid)) return error.InvalidArgs;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const record = registry.get(arena.allocator(), tid) catch |err| return switch (err) {
            error.TenantNotFound => error.InvalidArgs,
            else => error.OutOfMemory,
        };
        return record.created_at_ms;
    }

    /// The default graph cannot be dropped, and its series do not carry it.
    fn graphUuid(graph: []const u8) ?[16]u8 {
        if (std.mem.eql(u8, graph, graph_store.DEFAULT_GRAPH_NAME)) return null;
        return graph_store.GraphStore.getGraphUuid(graph);
    }

    fn guard(self: *AssignTarget) ts.AssignGuard {
        return .{ .ctx = self, .enter = enter, .leave = leave };
    }

    // CANARY: REQ=REQ-TS-ASSIGN-TARGET-001; FEATURE="TimeSeriesAssign"; ASPECT=TargetHeldPerWindow; STATUS=TESTED; TEST=tests/test_audit_ps1_timeseries_bounds.zig; OWNER=security; UPDATED=2026-12-22
    /// Holds `scope_lock`, so that the target cannot be dropped between this
    /// check and the window's writes.
    fn enter(ctx: *anyopaque) anyerror!void {
        const self: *AssignTarget = @ptrCast(@alignCast(ctx));
        scope_lock.lock();
        errdefer scope_lock.unlock();
        const registered_at = registeredAt(self.allocator, self.tenant) catch |err| return switch (err) {
            error.InvalidArgs => error.AssignTargetGone,
            else => err,
        };
        if (registered_at != self.registered_at) return error.AssignTargetGone;
        const uuid = graphUuid(self.graph);
        if (!std.meta.eql(uuid, self.graph_uuid)) return error.AssignTargetGone;
    }

    fn leave(_: *anyopaque) void {
        scope_lock.unlock();
    }
};

// ---------------------------------------------------------------------------
// READ procedures (classified .read_only via procedure_access).
// ---------------------------------------------------------------------------

/// `geode.ts.range(device_id, metric, start_ts, end_ts)` → rows of `(ts, value)`,
/// one per stored point in `[start_ts, end_ts]` (inclusive). The fts.search analog.
fn handleRange(allocator: std.mem.Allocator, call_stmt: ast.CallProcedure, context: ExecutionContext) !ExecutionResult {
    const a = try args(call_stmt);
    if (a.len != 4) return error.InvalidArgs;
    const key = try keyOf(allocator, context, .read, a);
    const start_ts = try literalInt(a[2]);
    const end_ts = try literalInt(a[3]);
    const store = try resolveStore();

    // queryRange allocates the Point slice with the request `allocator`; we copy
    // the i64 values into the result rows (by value) and free the intermediate
    // slice here. The result rows hold only scalar Ints (no owned heap memory),
    // so ExecutionResult.deinit's value-free path is a no-op for them.
    const pts = store.queryRange(key, start_ts, end_ts, allocator) catch |err| return mapReadError(err);
    defer allocator.free(pts);

    var built = result_utils.ResultBuilder.init(allocator);
    errdefer built.deinit();
    try built.column("ts");
    try built.column("value");
    for (pts, 0..) |pt, i| {
        try ts.poll(i);
        const row = try built.row(2);
        row[0] = .{ .Int = pt.ts };
        row[1] = .{ .Int = pt.value };
    }
    const result = try built.finish();
    return try maybeYield(allocator, result, call_stmt);
}

/// `geode.ts.last(device_id, metric)` → 0 or 1 row of `(ts, value)`. An empty /
/// missing series returns 0 rows (the spec-clean "no result"), not an error.
fn handleLast(allocator: std.mem.Allocator, call_stmt: ast.CallProcedure, context: ExecutionContext) !ExecutionResult {
    const a = try args(call_stmt);
    if (a.len != 2) return error.InvalidArgs;
    const key = try keyOf(allocator, context, .read, a);
    const store = try resolveStore();

    var built = result_utils.ResultBuilder.init(allocator);
    errdefer built.deinit();
    try built.column("ts");
    try built.column("value");
    if (store.last(key) catch |err| return mapReadError(err)) |pt| {
        const row = try built.row(2);
        row[0] = .{ .Int = pt.ts };
        row[1] = .{ .Int = pt.value };
    }
    const result = try built.finish();
    return try maybeYield(allocator, result, call_stmt);
}

/// `geode.ts.bucket_avg(device_id, metric, start_ts, end_ts, bucket_seconds)`
/// → rows of `(bucket_ts, avg)`. `avg` is `Null` for an empty bucket.
fn handleBucketAvg(allocator: std.mem.Allocator, call_stmt: ast.CallProcedure, context: ExecutionContext) !ExecutionResult {
    const a = try args(call_stmt);
    if (a.len != 5) return error.InvalidArgs;
    const key = try keyOf(allocator, context, .read, a);
    const start_ts = try literalInt(a[2]);
    const end_ts = try literalInt(a[3]);
    const bucket_seconds = try literalInt(a[4]);
    const store = try resolveStore();

    const out = store.timeBucketAvg(key, bucket_seconds, start_ts, end_ts, allocator) catch |err| return mapReadError(err);
    defer allocator.free(out);

    var built = result_utils.ResultBuilder.init(allocator);
    errdefer built.deinit();
    try built.column("bucket_ts");
    try built.column("avg");
    for (out, 0..) |bucket, i| {
        try ts.poll(i);
        const row = try built.row(2);
        row[0] = .{ .Int = bucket.ts };
        row[1] = if (bucket.avg) |v| .{ .Int = v } else .{ .Null = {} };
    }
    const result = try built.finish();
    return try maybeYield(allocator, result, call_stmt);
}

/// `geode.ts.sample_by(device_id, metric, interval_ms, start_ts, end_ts, agg)`
/// → rows of `(bucket_ts, value)`. `agg` is one of
/// avg/min/max/count/sum/first/last (case-insensitive). `value` is `Null` for
/// an empty bucket.
fn handleSampleBy(allocator: std.mem.Allocator, call_stmt: ast.CallProcedure, context: ExecutionContext) !ExecutionResult {
    const a = try args(call_stmt);
    if (a.len != 6) return error.InvalidArgs;
    const key = try keyOf(allocator, context, .read, a);
    const interval_ms = try literalInt(a[2]);
    const start_ts = try literalInt(a[3]);
    const end_ts = try literalInt(a[4]);
    const agg_str = try literalString(a[5]);
    const agg = parseAggregation(agg_str) orelse return error.InvalidArgs;
    const store = try resolveStore();

    const out = store.sampleBy(key, interval_ms, start_ts, end_ts, agg, allocator) catch |err| return mapReadError(err);
    defer allocator.free(out);

    var built = result_utils.ResultBuilder.init(allocator);
    errdefer built.deinit();
    try built.column("bucket_ts");
    try built.column("value");
    for (out, 0..) |sample, i| {
        try ts.poll(i);
        const row = try built.row(2);
        row[0] = .{ .Int = sample.ts };
        row[1] = if (sample.value) |v| .{ .Int = v } else .{ .Null = {} };
    }
    const result = try built.finish();
    return try maybeYield(allocator, result, call_stmt);
}

/// Map an aggregation name to the storage `Aggregation` enum (case-insensitive),
/// reusing the exact set the existing `timeseries.sample_by` eval function
/// accepts (eval.zig). Returns null for an unknown name.
fn parseAggregation(s: []const u8) ?Aggregation {
    if (std.ascii.eqlIgnoreCase(s, "avg")) return .avg;
    if (std.ascii.eqlIgnoreCase(s, "sum")) return .sum;
    if (std.ascii.eqlIgnoreCase(s, "min")) return .min;
    if (std.ascii.eqlIgnoreCase(s, "max")) return .max;
    if (std.ascii.eqlIgnoreCase(s, "count")) return .count;
    if (std.ascii.eqlIgnoreCase(s, "first")) return .first;
    if (std.ascii.eqlIgnoreCase(s, "last")) return .last;
    return null;
}
