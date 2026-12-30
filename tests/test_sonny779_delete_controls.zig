// CANARY: REQ=REQ-SONNY-779-BATCH-DELETE; FEATURE="BatchDelete"; ASPECT=TenantAndBudget; STATUS=TESTED; TEST=tests/test_sonny779_delete_controls.zig; OWNER=execution; UPDATED=2026-12-30
const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const h = @import("sonny738_write_harness.zig");

const remove = "/*+BATCH*/ MATCH (a:Q {i: 0}) DELETE a; MATCH (b:Q {i: 1}) DELETE b";

fn run(s: *h.Session, text: []const u8) !void {
    const aa = s.arena.allocator();
    var parsed = try geode.parseGql(text, aa);
    defer parsed.deinit();
    var ctx = s.ctx;
    ctx.batch_requested = true;
    var result = try geode.execution.executeProgramWithContext(aa, &parsed.program, ctx);
    defer result.deinit(aa);
    try testing.expectEqual(@as(usize, 0), result.rows.len);
}

fn rows(s: *h.Session, n: usize) !void {
    var result = try s.run("MATCH (q:Q) RETURN q.i");
    defer result.deinit(s.arena.allocator());
    try testing.expectEqual(n, result.rows.len);
}

test "SONNY-779 overlapping key sets remain local to the active tenant across a checkpoint" {
    var s = try h.Session.init(.tenant_scoped);
    defer s.deinit();
    try s.seed();
    try s.execAs(h.tenant_b, null, "CREATE (:Q {i: 0}), (:Q {i: 1})");
    try rows(&s, 4);
    try run(&s, remove);
    try rows(&s, 2);
    try s.reopen();
    try rows(&s, 2);
    s.ctx.tenant_id = h.tenant_b;
    try rows(&s, 4);
    try run(&s, remove);
    try rows(&s, 2);
}

test "SONNY-779 budget exhaustion leaves all original rows and the next delete can succeed" {
    var s = try h.Session.init(.in_memory);
    defer s.deinit();
    try s.seed();
    {
        geode.write_budget.setBudgetBytesForTest(32);
        defer geode.write_budget.setBudgetBytesForTest(0);
        try testing.expectError(error.WriteQueryBudgetExceeded, run(&s, remove));
    }
    try rows(&s, 4);
    try run(&s, remove);
    try rows(&s, 2);
}

test "SONNY-779 cancellation before apply keeps the group and releases the budget scope" {
    var s = try h.Session.init(.in_memory);
    defer s.deinit();
    try s.seed();
    {
        var cancel = std.atomic.Value(bool).init(true);
        geode.read_budget.setStreamCancelSource(&cancel);
        defer geode.read_budget.setStreamCancelSource(null);
        try testing.expectError(error.WriteQueryCancelled, run(&s, remove));
    }
    try testing.expect(geode.write_budget.activeScope() == null);
    try rows(&s, 4);
    try run(&s, remove);
    try rows(&s, 2);
}
