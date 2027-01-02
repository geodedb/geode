// SPDX-License-Identifier: Apache-2.0
//! TSQ-2: a bare `CALL geode.ts.*` runs under the server's read budget, and
//! with it the cancel and watchdog scope. The scope for a read-only procedure is
//! installed by `procedure_registry`, which this branch does not change.
//!
//! CANARY: REQ=REQ-TS-CALL-BUDGET-001; FEATURE="TimeSeriesCallBudget"; ASPECT=Server; STATUS=IMPL; TEST=tests/test_audit_ts_call_budget.zig; OWNER=timeseries; UPDATED=2026-12-22

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const util = @import("proto_test_util.zig");

test "TSQ-2: a bare CALL over the read budget is refused by the server" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var server = try util.spawnServerRandom(testing.allocator, &.{"GEODE_READ_EXECUTOR_BUDGET_MB=1"});
    defer server.deinit();
    var c = try util.QuicProtoClient.connect(testing.allocator, server.getAddr());
    defer c.deinit();
    var h = try c.hello(testing.allocator, util.DefaultAuth.username, util.DefaultAuth.password);
    defer h.deinit(testing.allocator);
    try testing.expect(h.success);

    for (0..3) |batch| {
        var q: std.Io.Writer.Allocating = .init(testing.allocator);
        defer q.deinit();
        try q.writer.writeAll("CALL geode.ts.insert_many(1, 'm', [");
        for (0..10_000) |i| try q.writer.print("{s}[{d},1]", .{ if (i == 0) "" else ",", batch * 10_000 + i });
        try q.writer.writeAll("])");
        var r = try c.executeAndCollectWithTimeout(testing.allocator, q.written(), util.emptyParams(), 100, 60);
        defer r.deinit(testing.allocator);
        try testing.expectEqual(@as(?[]const u8, null), r.error_code);
    }

    for ([_][]const u8{
        "CALL geode.ts.range(1, 'm', 0, 30000)",
        "CALL geode.ts.sample_by(1, 'm', 1, 0, 30000, 'avg')",
    }) |q| {
        var r = try c.executeAndCollectWithTimeout(testing.allocator, q, util.emptyParams(), 100, 60);
        defer r.deinit(testing.allocator);
        const code = r.error_code orelse {
            std.debug.print("{s}: answered {d} rows\n", .{ q, r.rows.len });
            return error.NotCharged;
        };
        try testing.expectEqualStrings("53200", code);
    }
}
