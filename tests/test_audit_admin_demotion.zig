// Audit 2026-12-22, SEC-WC: `ALTER USER ... SET ROLE` on an admin takes the
// admin rights away, or says that it does not. 0.8.23 answered no error and
// the user stayed admin.
//
// CANARY: REQ=REQ-AUDIT-SECWC-ADMIN-DEMOTED; FEATURE="RoleAssignment"; ASPECT=DemotionTakesEffect; STATUS=TESTED; TEST=tests/test_audit_admin_demotion.zig; OWNER=security; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const util = @import("proto_test_util.zig");
const test_scratch = @import("test_scratch.zig");
const srv = @import("audit_auth_server.zig");
const pw = srv.pw;

test "SEC-WC: an admin given another role loses the admin rights at once and after a restart, or is told that it does not" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = arena.allocator();
    var scratch = try test_scratch.ScratchDir.create("audit-admin-demoted");
    defer scratch.remove();
    const data = try std.fmt.allocPrint(t, "{s}/data", .{scratch.path()});
    const demoted = [_][2][]const u8{ .{ "boss_ro", "readonly" }, .{ "boss_user", "user" } };
    {
        var s = try srv.Server.start(t, data);
        defer s.stop();
        for ([_][]const u8{ "second", "boss_ro", "boss_user" }) |n| try s.admin(&.{
            try std.fmt.allocPrint(t, "CREATE USER {s} SET PASSWORD '" ++ pw ++ "'", .{n}),
            try std.fmt.allocPrint(t, "ALTER USER {s} SET ROLE admin", .{n}),
        });
        for (demoted) |k| {
            var c = try util.QuicProtoClient.connect(testing.allocator, s.quic);
            defer c.deinit();
            var h = try c.helloWithGraph(testing.allocator, k[0], pw, null);
            defer h.deinit(testing.allocator);
            try testing.expectEqual(null, try srv.answer(&c, "SHOW USERS"));
            try testing.expectEqual(null, try s.run("second", pw, &.{try std.fmt.allocPrint(t, "ALTER USER {s} SET ROLE {s}", .{ k[0], k[1] })}));
            try testing.expectEqualStrings("28000", (try srv.answer(&c, "SHOW USERS")).?);
            try testing.expectEqualStrings("42501", (try s.run(k[0], pw, &.{"SHOW USERS"})).?);
        }
        // The first admin is a superuser, which no role change demotes (SONNY-6369).
        for ([_][]const u8{ "readonly", "user" }) |role| {
            const q = try std.fmt.allocPrint(t, "ALTER USER {s} SET ROLE {s}", .{ util.defaultUsername(), role });
            try testing.expectEqualStrings("0A000", (try s.run("second", pw, &.{q})).?);
        }
    }
    var s = try srv.Server.start(t, data);
    defer s.stop();
    for (demoted) |k| try testing.expectEqualStrings("42501", (try s.run(k[0], pw, &.{"SHOW USERS"})).?);
    try s.admin(&.{"SHOW USERS"});
}
