// What an expression policy sees of a row.
//
// 1. A date, a list or a vector reached the policy engine as NULL, so
//    `row.p IS NULL` admitted a row whose `p` has a value. It is not NULL, and
//    a comparison with it is UNKNOWN, which admits no row.
// 2. Whether a policy reads the row, and the check itself, took the policies'
//    lock separately. A policy replaced in between was evaluated on an empty
//    row, where `row.secret IS NULL` holds.
//
// CANARY: REQ=REQ-AUDIT-ROWSEC-ROW-VALUES; FEATURE="RLS Expression Wiring"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_rowsec_row_values.zig; OWNER=security; UPDATED=2026-12-23

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const h = @import("rls_session_harness.zig");
const rls = @import("rls");
const rls_types = @import("rls_types");

const policy_id = 9001;

fn policy(table: []const u8, expr: []const u8) rls.RLSEngine.Policy {
    return .{
        .id = policy_id,
        .name = "row_values",
        .description = "",
        .graph = "default",
        .table = table,
        .operation = .all,
        .permissive = false,
        .roles = &.{},
        .using_expr = .{ .raw = expr, .parsed = null, .compiled = null, .parameters = &.{} },
        .check_expr = null,
        .enabled = true,
        .created_at = 0,
        .updated_at = 0,
        .created_by = 0,
        .temporal = null,
        .data_classification = null,
        .audit_level = .none,
    };
}

/// An unrestricted session with an empty expression engine, for `bob`.
fn session() !h.Session {
    var s = try h.Session.init(.no_policy);
    errdefer s.deinit();
    const engine = try testing.allocator.create(rls.RLSEngine);
    engine.* = rls.RLSEngine.init(testing.allocator) catch |err| {
        testing.allocator.destroy(engine);
        return err;
    };
    s.expr_engine = engine;
    rls_types.setGlobalExprRLSEngine(@ptrCast(engine));
    s.ctx.user = h.session_user;
    return s;
}

test "a date, a list and a vector are not NULL to a policy, and compare with nothing" {
    var s = try session();
    defer s.deinit();
    for ([_][]const u8{
        "CREATE (:Doc {s: 'date', p: date('2026-01-02')})-[:E {p: date('2026-01-02')}]->(:Doc {s: 'list', p: [1, 2]})",
        "CREATE (:Doc {s: 'vector', p: vectorf32([1.0, 0.0])})-[:E]->(:Doc {s: 'none'})",
        "CREATE (:Doc {s: 'text', p: 'x'})",
    }) |q| try s.execAs(null, q);

    const Case = struct { expr: []const u8, want: []const []const u8 };
    const has_value = [_][]const u8{ "date", "list", "text", "vector" };
    var f: h.Failures = .{};
    const engine = s.expr_engine.?;
    for ([_]Case{
        .{ .expr = "row.p IS NULL", .want = &.{"none"} },
        .{ .expr = "NOT (row.p IS NULL)", .want = &has_value },
        .{ .expr = "row.p = 'x'", .want = &.{"text"} },
        .{ .expr = "row.p <> 'x'", .want = &.{} },
        .{ .expr = "NOT (row.p = 'x')", .want = &.{} },
        .{ .expr = "row.p > 0", .want = &.{} },
        .{ .expr = "NOT (row.p > 0)", .want = &.{} },
        .{ .expr = "row.p", .want = &.{} },
        .{ .expr = "row.p IS NULL OR row.p <> 'y'", .want = &.{ "none", "text" } },
    }) |case| {
        try engine.createPolicy(policy("Doc", case.expr));
        defer engine.deletePolicy(policy_id) catch @panic("deletePolicy");
        const failed = f.items.items.len;
        try h.expectRows(&s, &f, "MATCH (n:Doc) RETURN n.s", case.want);
        if (f.items.items.len > failed) std.debug.print("policy: {s}\n", .{case.expr});
    }
    // An edge type's policy reads the edge's properties the same way.
    try engine.createPolicy(policy("E", "row.p IS NULL"));
    defer engine.deletePolicy(policy_id) catch @panic("deletePolicy");
    try h.expectRows(&s, &f, "MATCH (a:Doc)-[:E]->(b:Doc) RETURN a.s", &.{"vector"});
    try f.finish("row values");
}

test "NaN compares with nothing, so neither a comparison nor its negation admits it" {
    var s = try session();
    defer s.deinit();
    try s.execAs(null, "CREATE (:Doc {s: 'nan'})");
    try s.execAs(null, "CREATE (:Doc {s: 'one', p: 1.0})");
    const store = geode.graph_store.getGlobalStore(testing.allocator);
    try store.setNodeProperty(try s.idOf("nan"), "p", .{ .Float = std.math.nan(f64) });

    const Case = struct { expr: []const u8, want: []const []const u8 };
    var f: h.Failures = .{};
    const engine = s.expr_engine.?;
    for ([_]Case{
        .{ .expr = "row.p < 5.0", .want = &.{"one"} },
        .{ .expr = "NOT (row.p > 5.0)", .want = &.{"one"} },
        .{ .expr = "row.p <= 5", .want = &.{"one"} },
        .{ .expr = "NOT (row.p >= 5)", .want = &.{"one"} },
        .{ .expr = "row.p <> 2.0", .want = &.{"one"} },
        .{ .expr = "NOT (row.p = 2.0)", .want = &.{"one"} },
        .{ .expr = "row.p = row.p", .want = &.{"one"} },
        .{ .expr = "NOT (row.p = row.p)", .want = &.{} },
        .{ .expr = "row.p IS NULL", .want = &.{} },
    }) |case| {
        try engine.createPolicy(policy("Doc", case.expr));
        defer engine.deletePolicy(policy_id) catch @panic("deletePolicy");
        const failed = f.items.items.len;
        try h.expectRows(&s, &f, "MATCH (n:Doc) RETURN n.s", case.want);
        if (f.items.items.len > failed) std.debug.print("policy: {s}\n", .{case.expr});
    }
    try f.finish("NaN");
}

const Swapper = struct {
    engine: *rls.RLSEngine,
    stop: std.atomic.Value(bool) = .init(false),
    swaps: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *Swapper) void {
        while (!self.stop.load(.acquire)) {
            for ([_][]const u8{ "'a' = 'b'", "row.secret IS NULL" }) |expr| {
                self.engine.updatePolicy(policy_id, policy("Doc", expr)) catch {
                    self.failed.store(true, .release);
                    return;
                };
                _ = self.swaps.fetchAdd(1, .monotonic);
            }
        }
    }
};

test "a policy replaced while a row is decided is never evaluated on an empty row" {
    var s = try session();
    defer s.deinit();
    for (0..200) |_| try s.execAs(null, "CREATE (:Doc {s: 'd', secret: 'y'})");
    const engine = s.expr_engine.?;
    // Neither policy admits a row; the first reads no row data.
    try engine.createPolicy(policy("Doc", "'a' = 'b'"));

    var swapper: Swapper = .{ .engine = engine };
    const thread = try std.Thread.spawn(.{}, Swapper.run, .{&swapper});
    var leaked: usize = 0;
    var reads: usize = 0;
    while (reads < 2000 or swapper.swaps.load(.monotonic) < 2000) : (reads += 1) {
        if (swapper.failed.load(.acquire)) break;
        leaked += (h.rowsOf(&s, "MATCH (n:Doc) RETURN n.s") catch |err| {
            swapper.stop.store(true, .release);
            thread.join();
            return err;
        }).len;
        _ = s.arena.reset(.retain_capacity);
        if (leaked > 0) break;
    }
    swapper.stop.store(true, .release);
    thread.join();
    std.debug.print("{d} reads, {d} replaced policies, {d} hidden rows returned\n", .{ reads, swapper.swaps.load(.monotonic), leaked });
    try testing.expect(!swapper.failed.load(.acquire));
    try testing.expectEqual(@as(usize, 0), leaked);
}
