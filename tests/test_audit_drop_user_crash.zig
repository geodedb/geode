// DROP USER is stored whole or not at all, also when the server is killed
// between the delete of the user's role edge and of the user's node.
//
// Intentionally red on this branch (docs/KNOWN_TEST_ISSUES.md): the user stays,
// without its role. fix/2026-12-22-secddl stores a security change as a unit;
// this passes there.
//
// CANARY: REQ=REQ-DROP-USER-CRASH-ATOMIC; FEATURE="GQL Auth DDL Persistence"; ASPECT=KilledMidway; STATUS=IMPL; TEST=tests/test_audit_drop_user_crash.zig; OWNER=security; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const crash = @import("delete_crash_server.zig");

const A = testing.allocator;
const io = crash.io;
const Server = crash.Server;
const password = crash.password;

test "a DROP USER killed halfway leaves the user with its role" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    if (comptime builtin.mode != .Debug) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(A);
    defer arena.deinit();
    const aa = arena.allocator();
    const data_dir = try crash.dataDir(aa);
    defer std.Io.Dir.cwd().deleteTree(io, data_dir) catch {};
    {
        var s = try Server.start(aa, data_dir, try crash.armed(aa, "HAS_ROLE", 1));
        defer s.proc.deinit();
        try s.ok("CREATE USER drop_one SET PASSWORD '" ++ password ++ "' ROLE readwrite");
        try s.ok("CREATE USER drop_two SET PASSWORD '" ++ password ++ "' ROLE readwrite");
        try s.ok("DROP USER drop_one");
        // Its role edge is deleted, its node is not.
        try s.dies("DROP USER drop_two");
    }
    var s = try Server.start(aa, data_dir, null);
    defer s.proc.deinit();
    try testing.expectError(error.HelloRefused, s.exec("drop_one", password, "RETURN 1"));
    if (s.exec("drop_two", password, "CREATE (:Before)")) |res| {
        var r = res;
        defer r.deinit(A);
        if (r.error_code) |c| {
            std.debug.print("drop_two is there without its role: its write answered {s}\n", .{c});
            return error.HalfDropped;
        }
        try s.ok("DROP USER drop_two");
    } else |err| if (err != error.HelloRefused) return err;
}
