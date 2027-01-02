// PS-10 (audit 2026-12-22): every MATCH without a label wrote a WARN line.
//
// CANARY: REQ=REQ-AUDIT-PS10-SCAN-WARNING; FEATURE="MATCH"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_scan_warning.zig; OWNER=engine; UPDATED=2026-12-23
const std = @import("std");
const builtin = @import("builtin");
const scan_warning = @import("geode").execution.scan_warning;
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");
const fixture = @import("audit_fle_server_fixture.zig");

const testing = std.testing;

test "PS-10: the first is reported at once, then one a minute with the number since" {
    var rate: scan_warning.Rate = .{};
    try testing.expectEqual(@as(?u64, 1), rate.note(5));
    for (0..41) |i| try testing.expectEqual(@as(?u64, null), rate.note(@intCast(6 + i)));
    try testing.expectEqual(@as(?u64, 42), rate.note(5 + scan_warning.interval_ms));
    try testing.expectEqual(@as(?u64, null), rate.note(6 + scan_warning.interval_ms));
    try testing.expectEqual(@as(?u64, 2), rate.note(5 + 3 * scan_warning.interval_ms));
}

test "PS-10: a server asked for many unlabelled MATCHes warns once for each shape" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var root = try scratch.ScratchDir.create("audit-ps10");
    defer root.remove();
    const data = try std.fs.path.join(a, &.{ root.path(), "data" });
    defer a.free(data);
    var server = try fixture.Server.start(data);
    defer server.stop();
    var c = try server.as(util.defaultUsername(), util.defaultPassword());
    defer c.deinit();
    try fixture.quicOk(&c, "CREATE (:W {k: 1})-[:R]->(:W {k: 2})");
    const started = std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .awake);
    for (0..30) |_| {
        try fixture.quicOk(&c, "MATCH (n) SET n.z = n.k");
        try fixture.quicOk(&c, "MATCH (n), (m) SET n.z = m.k");
        try fixture.quicOk(&c, "MATCH (n), (m) RETURN n.k AS k, m.k AS l");
        try fixture.quicOk(&c, "MATCH (n)-[r]->(m), (o) RETURN n.k AS k, o.k AS l");
        try fixture.quicOk(&c, "MATCH (o), (n)-[r]->(m) RETURN n.k AS k, o.k AS l");
    }
    const took = started.untilNow(std.Io.Threaded.global_single_threaded.io(), .awake).toMilliseconds();
    const log = try server.handle.readLogTail(a, 1 << 20);
    defer a.free(log);
    var wrong: usize = 0;
    const minutes: usize = @intCast(@divTrunc(took, scan_warning.interval_ms));
    for ([_][]const u8{
        "multi-node MATCH graph-scoped scan",
        "simple node-pattern MATCH graph-scoped scan",
        "relationship MATCH graph-scoped scan",
    }) |line| {
        const n = std.mem.count(u8, log, line);
        std.debug.print("PS-10: '{s}': {d} lines for 30 rounds\n", .{ line, n });
        if (n < 1 or n > 1 + minutes) wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}
