// Audit 2026-12-22, SEC-WC: a security change needs the check for another
// writer of the security graph.
//
// The server installs it (`server_init.wireAuthDDLCallbacks`) for password
// changes and FLE role grants, whose files cannot import the storage adapter.
// A program that did not install it must refuse the change, not skip the
// check. Only test builds, as this one, go on without.
//
// CANARY: REQ=REQ-AUDIT-SECWC-CONFLICT-CLEAN; FEATURE="GQL Auth DDL Persistence"; ASPECT=MissingCheckRefused; STATUS=TESTED; TEST=tests/test_audit_security_check_installed.zig; OWNER=security; UPDATED=2026-12-24
const std = @import("std");
const testing = std.testing;
const lock = @import("geode").security.auth_ddl_lock;
const program = @import("security_check_options").program;

test "SEC-WC: a program without the check refuses password changes and FLE role grants" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    const r = try std.process.run(testing.allocator, threaded.io(), .{ .argv = &.{program} });
    defer testing.allocator.free(r.stdout);
    defer testing.allocator.free(r.stderr);
    var said: std.ArrayList(u8) = .empty;
    defer said.deinit(testing.allocator);
    var lines = std.mem.tokenizeScalar(u8, r.stderr, '\n');
    while (lines.next()) |line| {
        for ([_][]const u8{ "password", "grant", "revoke", "saved", "removed", "held" }) |start| {
            if (std.mem.startsWith(u8, line, start)) try said.print(testing.allocator, "{s}\n", .{line});
        }
    }
    const refused = "password: SecurityCheckNotInstalled\ngrant: SecurityCheckNotInstalled\nrevoke: SecurityCheckNotInstalled\n";
    try testing.expectEqualStrings(refused ++ refused ++ "held true, wanted false\n", said.items);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
}

test "SEC-WC: a test build may leave the check out, and an installed one decides" {
    const Busy = struct {
        fn check() anyerror!void {
            return error.WriteConflict;
        }
    };
    try lock.refuseBusy(null);
    try testing.expectError(error.WriteConflict, lock.refuseBusy(&Busy.check));
}
