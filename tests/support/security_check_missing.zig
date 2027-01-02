// A program, not a test build, that changes security state without the check
// the server installs (`auth_ddl_lock.refuseBusy`). Spawned by
// tests/test_audit_security_check_installed.zig.
const std = @import("std");
const geode = @import("geode");
const um = geode.user_management;
const fle = geode.security.fle_role_grants;

const old = "Correct Horse Battery Staple 1";
const new = "Correct Horse Battery Staple 2";

fn savePassword(_: ?*anyopaque, _: []const u8, _: []const u8) anyerror!void {
    std.debug.print("saved a password\n", .{});
}
fn saveGrant(_: ?*anyopaque, _: []const u8, _: []const u8) anyerror!void {
    std.debug.print("saved a grant\n", .{});
}
fn removeGrant(_: ?*anyopaque, _: []const u8, _: []const u8) anyerror!bool {
    std.debug.print("removed a grant\n", .{});
    return true;
}

fn say(what: []const u8, result: anytype) void {
    if (result) |_| std.debug.print("{s}: ran\n", .{what}) else |err| std.debug.print("{s}: {t}\n", .{ what, err });
}

pub fn main() !void {
    const a = std.heap.smp_allocator;
    try um.initUserStore(a);
    try um.createUser(a, "ann", old, "", .User, false);
    try fle.load("ann", "held");
    for ([_]bool{ false, true }) |persisted| {
        if (persisted) {
            um.setPersistentUserWriter(.{ .update_password_fn = &savePassword });
            fle.setPersistence(.{ .ctx = null, .grant_fn = &saveGrant, .revoke_fn = &removeGrant });
        }
        say("password", um.updateUserPassword(a, "ann", new));
        say("grant", fle.grant("ann", "wanted"));
        say("revoke", fle.revoke("ann", "held"));
    }
    std.debug.print("held {}, wanted {}\n", .{ fle.holds("ann", "held"), fle.holds("ann", "wanted") });
}
