//! The label-deny check of the rows `CALL algo.*` returns, which name nodes by
//! id. The algorithms visit visible nodes only (`AlgoScope`); this is the
//! layer behind them. `algo_dispatch` runs it on the procedure's own columns,
//! before YIELD or RETURN can rename an id column or take it away. The
//! transports check what is left again (`server/rls_filter.zig`).

const std = @import("std");
const execution = @import("../execution.zig");
const value_types = @import("../value_types.zig");
const graph_store = @import("../graph_store.zig");
const rls_types = @import("rls_types");
const logging = @import("logging");

const Value = value_types.Value;
const RLSFilterEngine = rls_types.RLSFilterEngine;
const log = logging.scoped("rls");
const Attr = logging.Attr;

// CANARY: REQ=REQ-SONNY-2729-POSTFILTER-FAIL-CLOSED; FEATURE="RLS Query Enforcement"; ASPECT=FailClosed; STATUS=TESTED; TEST=tests/test_sonny2729_postfilter_fail_closed.zig; OWNER=security; UPDATED=2026-12-23
/// SONNY-2729: a post-filter could not run: it could not allocate its policy
/// snapshot, or the result's shorter row list, or (`StorageReadFailed`) it
/// could not read a node a row names. It has withheld every row of the result,
/// so no row it did not check is returned, and the caller answers with this
/// error (`proto_util.mapError`: 53200, 58000).
pub const FilterError = error{ RowSecurityFilterUnavailable, StorageReadFailed };

/// Free every row of `result` and leave it with none (SONNY-2729).
pub fn withholdAllRows(allocator: std.mem.Allocator, result: *execution.ExecutionResult) void {
    const rows = result.rows;
    result.rows = rows[0..0];
    for (rows) |row| freeResultRow(allocator, result, row);
    allocator.free(rows);
}

/// Free one row of `result`: its values when the result owns them (with the
/// result's own free function, as `ExecutionResult.deinit` does), then the row.
fn freeResultRow(allocator: std.mem.Allocator, result: *const execution.ExecutionResult, row: []Value) void {
    if (result.owns_value_memory) {
        const free_value = result.free_value orelse &execution.freeValue;
        for (row) |val| free_value(allocator, val);
    }
    allocator.free(row);
}

/// Keep the rows of `result` that `check.keeps(row)` accepts, in their order,
/// and free the rest. The row list is reallocated to the rows kept: it used
/// to be shortened in place (a swap-remove that also reordered the rows), so
/// `ExecutionResult.deinit` freed it with the wrong length. If the check or
/// that reallocation fails, every row is withheld (SONNY-2729). Returns the
/// number of rows removed.
pub fn retainRows(allocator: std.mem.Allocator, result: *execution.ExecutionResult, check: anytype) FilterError!usize {
    const rows = result.rows;
    var kept: usize = 0;
    for (rows, 0..) |row, i| {
        const keeps = check.keeps(row) catch |err| {
            // The rows between the kept and this one are freed already.
            for (rows[0..kept]) |r| freeResultRow(allocator, result, r);
            for (rows[i..]) |r| freeResultRow(allocator, result, r);
            allocator.free(rows);
            result.rows = rows[0..0];
            return err;
        };
        if (keeps) {
            rows[kept] = row;
            kept += 1;
        } else {
            freeResultRow(allocator, result, row);
        }
    }
    const removed = rows.len - kept;
    if (removed == 0) return 0;
    result.rows = allocator.realloc(rows, kept) catch {
        // SONNY-2729: withhold the rows kept too, and free the full list.
        for (rows[0..kept]) |row| freeResultRow(allocator, result, row);
        allocator.free(rows);
        result.rows = rows[0..0];
        return error.RowSecurityFilterUnavailable;
    };
    return removed;
}

/// Which nodes a session may not see in one graph, by its denied labels.
pub const NodeCheck = struct {
    denied: *const std.StringHashMap(void),
    store: *graph_store.GraphStore,
    graph: []const u8,

    // CANARY: REQ=REQ-SONNY-3038-ALGO-EVICTED-NODE; FEATURE="RLS Algorithm Filtering"; ASPECT=EvictedNode; STATUS=TESTED; TEST=tests/test_sonny3038_auth_rls_low_findings.zig; OWNER=security; UPDATED=2026-12-23
    /// Does the node `id` carry a denied label? SONNY-3038: a node evicted
    /// from the bounded resident cache is read from the engine, from a
    /// transient copy that touches no cache (`decideOnTransientNode`). A node
    /// that was deleted has no label to deny; "found nowhere" shows that only
    /// once its graph is loaded, so it is loaded first. A node or graph that
    /// cannot be read fails the check.
    pub fn hides(self: NodeCheck, id: u64) FilterError!bool {
        if (self.decide(id) catch |err| return failed(err)) |hidden| return hidden;
        self.store.requireGraphHydrated(self.graph) catch |err| return failed(err);
        return (self.decide(id) catch |err| return failed(err)) orelse false;
    }

    fn decide(self: NodeCheck, id: u64) anyerror!?bool {
        return self.store.decideOnTransientNode(id, self.denied, carriesDeniedLabel);
    }

    fn failed(err: anyerror) FilterError {
        return switch (value_types.storageReadFailed(err)) {
            error.OutOfMemory => error.RowSecurityFilterUnavailable,
            else => error.StorageReadFailed,
        };
    }

    fn carriesDeniedLabel(denied: *const std.StringHashMap(void), node: *const graph_store.Node) std.mem.Allocator.Error!bool {
        for (node.labels) |label| {
            if (denied.contains(label)) return true;
        }
        return false;
    }
};

/// The columns that hold node ids, alone or in a list (`path`). `setId` and
/// Louvain's `community` are the id of a node of the set. No algorithm returns
/// an edge id. Leiden numbers its communities.
const id_columns = [_][]const u8{ "nodeId", "sourceId", "targetId", "setId", "path" };

const RowCheck = struct {
    nodes: NodeCheck,
    columns: []const []const u8,
    /// One more id column, of this procedure.
    also: ?[]const u8,

    pub fn keeps(self: RowCheck, row: []const Value) FilterError!bool {
        for (self.columns, 0..) |name, i| {
            if (!self.holdsIds(name)) continue;
            if (i >= row.len or !try self.admits(row[i])) return false;
        }
        return true;
    }

    fn holdsIds(self: RowCheck, name: []const u8) bool {
        if (self.also) |a| if (std.mem.eql(u8, a, name)) return true;
        for (id_columns) |c| if (std.mem.eql(u8, c, name)) return true;
        return false;
    }

    /// What is no node id (a negative number, another type) cannot be
    /// checked, so its row goes. NULL names nothing.
    fn admits(self: RowCheck, value: Value) FilterError!bool {
        return switch (value) {
            .Null => true,
            .Int => self.admitsId(value),
            .List => |items| for (items) |item| {
                if (!try self.admitsId(item)) break false;
            } else true,
            else => false,
        };
    }

    fn admitsId(self: RowCheck, value: Value) FilterError!bool {
        if (value != .Int) return false;
        const id = std.math.cast(u64, value.Int) orelse return false;
        return !try self.nodes.hides(id);
    }
};

// CANARY: REQ=REQ-AUDIT-ROWSEC-ALGO-ROWS; FEATURE="RLS Algorithm Filtering"; ASPECT=ProcedureColumns; STATUS=TESTED; TEST=tests/test_audit_rowsec_algo_rows.zig; OWNER=security; UPDATED=2026-12-23
/// Drop the rows of a procedure's result whose id columns (`id_columns`, and
/// `also`) name a node with a label denied to `username` in `graph_name`. A
/// graph-level aggregate (density, diameter, ...) has no such column and
/// passes unchanged. For a result as the procedure made it: a column's name
/// says nothing once a RETURN has named it. When the check cannot run, it
/// withholds every row and returns an error.
pub fn filterProcedureRows(
    allocator: std.mem.Allocator,
    result: *execution.ExecutionResult,
    engine: *RLSFilterEngine,
    store: *graph_store.GraphStore,
    username: []const u8,
    graph_name: []const u8,
    also: ?[]const u8,
) FilterError!void {
    if (result.rows.len == 0) return;
    if (engine.policyCount() == 0 or !engine.hasPoliciesForGraph(graph_name)) return;
    var denied = engine.snapshotDeniedLabels(allocator, graph_name, username) catch {
        withholdAllRows(allocator, result);
        return error.RowSecurityFilterUnavailable;
    };
    defer RLSFilterEngine.freeDeniedLabels(&denied);
    if (denied.count() == 0) return;

    const removed = try retainRows(allocator, result, RowCheck{
        .nodes = .{ .denied = &denied, .store = store, .graph = graph_name },
        .columns = result.columns,
        .also = also,
    });
    if (removed > 0) {
        log.info("rls_algo_filter", &.{
            Attr.string("action", "procedure_rows_filtered"),
            Attr.string("user", username),
            Attr.string("graph", graph_name),
        });
    }
}
