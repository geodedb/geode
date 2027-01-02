// A node with edges is deleted whole or not at all, also when the server is
// killed between two of its edges, or between them and the node.
//
// A real `geode serve` (a Debug build) kills itself (SIGKILL) right after its
// (n+1)th edge of a type was deleted in the engine
// (`statement_undo.testKillAfterEdgeDelete`). The statement was never answered,
// so after the restart all of it must be there.
//
// CANARY: REQ=REQ-NODE-DELETE-CRASH-ATOMIC; FEATURE="TransactionManagement"; ASPECT=NodeDeleteKilledMidway; STATUS=TESTED; TEST=tests/test_audit_delete_crash.zig; OWNER=storage; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const crash = @import("delete_crash_server.zig");

const A = testing.allocator;
const io = crash.io;
const Server = crash.Server;

/// Edges of the hub, half of them in, from nodes on every shard.
const spokes = 48;

test "a DETACH DELETE killed halfway leaves the node and all of its edges" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    if (comptime builtin.mode != .Debug) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(A);
    defer arena.deinit();
    const aa = arena.allocator();
    const data_dir = try crash.dataDir(aa);
    defer std.Io.Dir.cwd().deleteTree(io, data_dir) catch {};
    {
        var s = try Server.start(aa, data_dir, null);
        defer s.proc.deinit();
        try s.ok("CREATE (:Hub {v: 7})");
        for (0..spokes) |i| {
            try s.ok(try std.fmt.allocPrint(aa, "CREATE (:Spoke {{i: {d}}})", .{i}));
            const ends = if (i % 2 == 0) [_][]const u8{ "h", "s" } else [_][]const u8{ "s", "h" };
            try s.ok(try std.fmt.allocPrint(aa, "MATCH (h:Hub), (s:Spoke {{i: {d}}}) CREATE ({s})-[:LINK {{w: {d}}}]->({s})", .{ i, ends[0], i, ends[1] }));
        }
    }
    var wrong: usize = 0;
    // The last: every edge is deleted, the node is not.
    for ([_]usize{ 1, spokes / 2, spokes - 1 }) |after| {
        {
            var s = try Server.start(aa, data_dir, try crash.armed(aa, "LINK", after));
            defer s.proc.deinit();
            try s.dies("MATCH (h:Hub) DETACH DELETE h");
        }
        var s = try Server.start(aa, data_dir, null);
        defer s.proc.deinit();
        const got = [_]i64{
            try s.count("MATCH (h:Hub {v: 7}) RETURN count(h)"),
            try s.count("MATCH (:Hub)-[r:LINK]->(s:Spoke) WHERE r.w = s.i RETURN count(r)"),
            try s.count("MATCH (:Hub)<-[r:LINK]-(s:Spoke) WHERE r.w = s.i RETURN count(r)"),
            try s.count("MATCH ()-[r:LINK]->() RETURN count(r)"),
            try s.count("MATCH (s:Spoke) RETURN count(s)"),
        };
        const want = [_]i64{ 1, spokes / 2, spokes / 2, spokes, spokes };
        if (!std.mem.eql(i64, &got, &want)) {
            wrong += 1;
            std.debug.print("killed after {d} edges: hub, edges out, in, all, spokes = {any}, not {any}\n", .{ after + 1, got, want });
        }
    }
    // It can still be deleted, for good.
    {
        var s = try Server.start(aa, data_dir, null);
        defer s.proc.deinit();
        try s.ok("MATCH (h:Hub) DETACH DELETE h");
    }
    var s = try Server.start(aa, data_dir, null);
    defer s.proc.deinit();
    try testing.expectEqual(0, try s.count("MATCH (h:Hub) RETURN count(h)"));
    try testing.expectEqual(0, try s.count("MATCH ()-[r:LINK]->() RETURN count(r)"));
    try testing.expectEqual(spokes, try s.count("MATCH (s:Spoke) RETURN count(s)"));
    try testing.expectEqual(0, wrong);
}
