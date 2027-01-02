// Audit 2026-12-22, SEC-WC: a reseal brings nobody into force silently.
//
// Seen on a kept encrypted 0.8.23 store: a user dropped there came back when
// the lost page tails were repaired. The record has a valid HMAC of its own,
// so `geode auth reseal --accept-unverified` signed it and the user logged in
// again, listed like every other. Such stores also lack records that were
// sealed, which hides the one that is too many.
//
// Real stores, servers and offline commands. The dropped user's record is the
// one the server wrote and signed, put back with its role as the repair did.
//
// CANARY: REQ=REQ-AUDIT-SECWC-RESEAL-UNCONFIRMED; FEATURE="AuthDDLPersistence"; ASPECT=ResealFailsClosed; STATUS=TESTED; TEST=tests/test_audit_reseal_unconfirmed.zig; OWNER=security; UPDATED=2026-12-24
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const util = @import("proto_test_util.zig");
const test_scratch = @import("test_scratch.zig");
const srv = @import("audit_auth_server.zig");
const pw = srv.pw;
const read = "USE GRAPH g2; MATCH (n:Doc) RETURN n.level AS level";
const cwd = std.Io.Dir.cwd();
const io = std.Io.Threaded.global_single_threaded.io();
const accept = "--accept-unverified";

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    scratch: test_scratch.ScratchDir,
    data: []const u8,

    /// `keeper` reads g2 by a grant, `gone` has the role readonly until dropped.
    /// `lost`: sealed records that are missing as well.
    fn init(self: *Fixture, lost: bool) !void {
        self.arena = .init(testing.allocator);
        errdefer self.arena.deinit();
        self.scratch = try test_scratch.ScratchDir.create("audit-reseal");
        errdefer self.scratch.remove();
        const t = self.arena.allocator();
        self.data = try std.fmt.allocPrint(t, "{s}/data", .{self.scratch.path()});
        {
            var s = try srv.Server.start(t, self.data);
            defer s.stop();
            try s.admin(&.{
                "CREATE GRAPH g2",
                "USE GRAPH g2; CREATE (n:Doc {level: 1})",
                "CREATE USER keeper SET PASSWORD '" ++ pw ++ "'",
                "GRANT READ ON GRAPH g2 TO keeper",
                "CREATE USER gone SET PASSWORD '" ++ pw ++ "'",
                "ALTER USER gone SET ROLE readonly",
                "CREATE ROLE spare",
                "CREATE ROLE other",
            });
            try testing.expectEqual(@as(usize, 1), try s.rows("gone", pw, "RETURN 1 AS x"));
        }
        var id: u64 = undefined;
        var record: []srv.Store.Prop = undefined;
        {
            var st = try srv.Store.open(self.data);
            defer st.close();
            id = (try st.agm.findUserIdByName("gone")).?;
            record = try st.properties(t, try st.user("gone"));
        }
        {
            var s = try srv.Server.start(t, self.data);
            defer s.stop();
            try s.admin(&.{"DROP USER gone"});
        }
        var st = try srv.Store.open(self.data);
        defer st.close();
        const node = try st.plant("User", record);
        try st.agm.storage.user_nodes.put(id, node);
        const readonly = st.agm.storage.getRoleByName("readonly") orelse return error.NoRole;
        _ = try st.agm.storage.assignUserRole(id, readonly.id);
        if (lost) for ([_][]const u8{ "spare", "other" }) |name|
            try st.agm.storage.removeRole(st.agm.storage.getRoleByName(name).?.id);
    }

    fn deinit(self: *Fixture) void {
        self.scratch.remove();
        self.arena.deinit();
    }

    fn reseal(self: *Fixture, options: []const []const u8) !srv.Ran {
        const t = self.arena.allocator();
        return srv.cli(t, try std.mem.concat(t, []const u8, &.{ &.{ "auth", "reseal", "--data-dir", self.data }, options }));
    }

    fn passwordFile(self: *Fixture, password: []const u8) ![]const u8 {
        return self.passwordFileOf(password, 0o600);
    }

    fn passwordFileOf(self: *Fixture, password: []const u8, mode: u32) ![]const u8 {
        const path = try std.fmt.allocPrint(self.arena.allocator(), "{s}/pw", .{self.scratch.path()});
        try cwd.writeFile(io, .{ .sub_path = path, .data = try std.fmt.allocPrint(self.arena.allocator(), "{s}\n", .{password}) });
        try cwd.setFilePermissions(io, path, .fromMode(mode), .{});
        return path;
    }

    fn verifies(self: *Fixture) !void {
        try (try srv.cli(self.arena.allocator(), &.{ "auth", "verify", "--data-dir", self.data })).expect(0, &.{});
    }

    fn start(self: *Fixture) !srv.Server {
        return srv.Server.start(self.arena.allocator(), self.data);
    }
};

fn lacks(ran: srv.Ran, text: []const u8) !void {
    if (std.mem.indexOf(u8, ran.text, text) == null) return;
    std.debug.print("it says \"{s}\":\n{s}\n", .{ text, ran.text });
    return error.SaysTooMuch;
}

test "a dropped user whose record is back does not log in after a reseal, and is named" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init(false);
    defer f.deinit();
    const accepted = try f.reseal(&.{accept});
    try accepted.expect(0, &.{"resealed successfully"});
    try f.verifies();
    {
        var s = try f.start();
        defer s.stop();
        // Whom the old seal confirms keeps everything.
        try testing.expectEqual(@as(usize, 1), try s.rows("keeper", pw, read));
        try testing.expectError(error.HelloRefused, s.rows("gone", pw, "RETURN 1 AS x"));
    }
    try accepted.expect(0, &.{ "user:gone (not in the old seal", "comes back disabled", "A user who was deleted earlier can be among them", "geode user enable" });
    try lacks(accepted, "user:keeper");
    try lacks(accepted, "user:geode");
}

test "where sealed records are missing too, nobody is in force but whom the operator confirms" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init(true);
    defer f.deinit();
    const admin = util.defaultUsername();

    const listed = try f.reseal(&.{});
    try listed.expect(1, &.{ "how many is unknown", "user:gone (", "user:keeper (", "grant:READ:g2:keeper (", "A user who was deleted earlier can be among them", "Nothing was changed" });
    // The start confirms nobody, so nobody could run the server.
    try srv.expectStartRefused(f.arena.allocator(), f.data, &.{ "GEODE_AUTH_RESEAL_CHAIN=1", "GEODE_AUTH_RESEAL_ACCEPT_UNVERIFIED=1" }, &.{ "confirms no admin", "geode auth reseal --data-dir" });
    // Nothing is signed on a name that is wrong or a password that is.
    try (try f.reseal(&.{ accept, "--confirm", "user:nobody" })).expect(1, &.{ "user:nobody", "nothing was changed" });
    try (try f.reseal(&.{ accept, "--admin", admin, "--password-file", try f.passwordFile("wrong") })).expect(1, &.{ "wrong password", "nothing was changed" });
    try (try f.reseal(&.{ accept, "--admin", "keeper", "--password-file", try f.passwordFile(pw) })).expect(1, &.{ "not an admin", "nothing was changed" });
    const open_file = try f.reseal(&.{ accept, "--admin", admin, "--password-file", try f.passwordFileOf(util.defaultPassword(), 0o644) });
    try open_file.expect(1, &.{ "others can read the password file", "nothing was changed" });
    try lacks(open_file, util.defaultPassword());
    try testing.expectEqual(@as(?u8, 1), (try srv.cli(f.arena.allocator(), &.{ "auth", "verify", "--data-dir", f.data })).code);

    const done = try f.reseal(&.{ accept, "--admin", admin, "--password-file", try f.passwordFile(util.defaultPassword()) });
    try done.expect(0, &.{ "resealed successfully", "0.8.27 and earlier do not know a grant that is not in force" });
    try lacks(done, util.defaultPassword());
    const log = try cwd.readFileAlloc(io, try std.fmt.allocPrint(f.arena.allocator(), "{s}/audit.jsonl", .{f.data}), f.arena.allocator(), .limited(1 << 20));
    try testing.expect(std.mem.indexOf(u8, log, "user:gone") != null);
    try testing.expect(std.mem.indexOf(u8, log, util.defaultPassword()) == null);
    try f.verifies();
    {
        var s = try f.start();
        defer s.stop();
        try testing.expectError(error.HelloRefused, s.rows("gone", pw, "RETURN 1 AS x"));
        try testing.expectError(error.HelloRefused, s.rows("keeper", pw, read));
    }
    // Each is confirmed by itself: the user, then the grant.
    try (try srv.cli(f.arena.allocator(), &.{ "user", "enable", "keeper", "--data-dir", f.data })).expect(0, &.{});
    var s = try f.start();
    defer s.stop();
    try testing.expectEqualStrings("42501", (try s.run("keeper", pw, &.{read})) orelse "none");
    try s.admin(&.{"GRANT READ ON GRAPH g2 TO keeper"});
    try testing.expectEqual(@as(usize, 1), try s.rows("keeper", pw, read));
}

test "records confirmed by name are in force, the others not" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init(true);
    defer f.deinit();
    const admin = try std.fmt.allocPrint(f.arena.allocator(), "user:{s}", .{util.defaultUsername()});
    try (try f.reseal(&.{ accept, "--confirm", admin, "--confirm", "user:keeper", "--confirm", "grant:READ:g2:keeper" })).expect(0, &.{ "confirmed by the operator", "resealed successfully" });
    try f.verifies();
    var s = try f.start();
    defer s.stop();
    try s.admin(&.{"CREATE USER fresh SET PASSWORD '" ++ pw ++ "'"});
    try testing.expectEqual(@as(usize, 1), try s.rows("keeper", pw, read));
    try testing.expectError(error.HelloRefused, s.rows("gone", pw, "RETURN 1 AS x"));
}

test "a start that reseals leaves the dropped user out" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init(false);
    defer f.deinit();
    var s = try srv.Server.startWith(f.arena.allocator(), f.data, &.{}, &.{ "GEODE_AUTH_RESEAL_CHAIN=1", "GEODE_AUTH_RESEAL_ACCEPT_UNVERIFIED=1" });
    defer s.stop();
    try testing.expectError(error.HelloRefused, s.rows("gone", pw, "RETURN 1 AS x"));
    try testing.expectEqual(@as(usize, 1), try s.rows("keeper", pw, read));
}

test "a policy the old seal does not confirm is decided by name" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init(true);
    defer f.deinit();
    const t = f.arena.allocator();
    try (try f.reseal(&.{ accept, "--confirm-all" })).expect(0, &.{"resealed successfully"});
    {
        var s = try f.start();
        defer s.stop();
        // --confirm-all brings back everyone, as its name says.
        try testing.expectEqual(@as(usize, 1), try s.rows("gone", pw, "RETURN 1 AS x"));
        try s.admin(&.{ "CREATE POLICY pol ON GRAPH g2 FOR READ", "CREATE ROLE spare" });
    }
    {
        var st = try srv.Store.open(f.data);
        defer st.close();
        try st.agm.storage.removeRole(st.agm.storage.getRoleByName("spare").?.id);
    }
    const admin = try std.fmt.allocPrint(t, "user:{s}", .{util.defaultUsername()});
    try (try f.reseal(&.{ accept, "--confirm", admin })).expect(1, &.{ "policy:pol (", "must be confirmed or dropped first", "nothing was changed" });
    try (try f.reseal(&.{ accept, "--confirm", admin, "--confirm", "policy:pol", "--drop", "policy:pol" })).expect(1, &.{"nothing was changed"});
    try (try f.reseal(&.{ accept, "--confirm", admin, "--drop", "policy:pol" })).expect(0, &.{ "deleted by the operator", "resealed successfully" });
    try f.verifies();
    var st = try srv.Store.open(f.data);
    defer st.close();
    try testing.expect(st.agm.storage.getPolicyByName("pol") == null);
}

test "a role record that is not as it was signed gives nobody its new name" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init(false);
    defer f.deinit();
    const t = f.arena.allocator();
    try (try f.reseal(&.{accept})).expect(0, &.{"resealed successfully"});
    {
        var s = try f.start();
        defer s.stop();
        try s.admin(&.{"ALTER USER keeper SET ROLE readonly"});
    }
    {
        // The seal confirms `keeper`, whose right comes from the role's name.
        var st = try srv.Store.open(f.data);
        defer st.close();
        const role = st.agm.storage.getRoleByName("readonly") orelse return error.NoRole;
        try st.store.setNodeProperty(st.agm.storage.role_nodes.get(role.id).?, "name", .{ .String = "admin" });
    }
    const undecided = "must be confirmed or dropped first";
    try (try f.reseal(&.{accept})).expect(1, &.{ "role:admin (not as it was signed", undecided, "nothing was changed" });
    if (srv.Server.startWith(t, f.data, &.{}, &.{ "GEODE_AUTH_RESEAL_CHAIN=1", "GEODE_AUTH_RESEAL_ACCEPT_UNVERIFIED=1" })) |started| {
        var s = started;
        s.stop();
        return error.StartedWithARenamedRole;
    } else |_| {}
    try (try f.reseal(&.{ accept, "--drop", "role:admin" })).expect(0, &.{ "deleted by the operator", "resealed successfully" });
    try f.verifies();
    var s = try f.start();
    defer s.stop();
    const create = "CREATE USER planted SET PASSWORD '" ++ pw ++ "'";
    try testing.expectEqualStrings("42501", (try s.run("keeper", pw, &.{create})) orelse "none");
    // The role is made anew when it is given again.
    try s.admin(&.{"ALTER USER keeper SET ROLE readonly"});
    try testing.expectEqualStrings("42501", (try s.run("keeper", pw, &.{create})) orelse "none");
    try testing.expectEqual(@as(usize, 1), try s.rows("keeper", pw, read));
}

test "a security change after a start that resealed is signed with the server's key" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init(false);
    defer f.deinit();
    {
        var s = try srv.Server.startWith(f.arena.allocator(), f.data, &.{}, &.{ "GEODE_AUTH_RESEAL_CHAIN=1", "GEODE_AUTH_RESEAL_ACCEPT_UNVERIFIED=1" });
        defer s.stop();
        try s.admin(&.{"CREATE USER later SET PASSWORD '" ++ pw ++ "'"});
    }
    // It was signed with 32 zero bytes: the next start was refused.
    try f.verifies();
    var s = try f.start();
    defer s.stop();
    try testing.expectEqual(@as(usize, 1), try s.rows("later", pw, "RETURN 1 AS x"));
}

test "a store an older server signed with a key of zeros is named, not trusted" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init(false);
    defer f.deinit();
    const says = "key of 32 zero bytes";
    try lacks(try f.reseal(&.{}), says);
    try (try f.reseal(&.{accept})).expect(0, &.{"resealed successfully"});
    {
        // What a change did after a start that resealed, up to 0.8.27.
        var st = try srv.Store.open(f.data);
        defer st.close();
        try st.agm.sealChain(&(.{0} ** 32));
    }
    try (try f.reseal(&.{})).expect(1, &.{ says, "user:keeper (not as it was signed", "Nothing was changed" });
    try (try f.reseal(&.{accept})).expect(1, &.{ says, "nothing was changed" });
    try (try f.reseal(&.{ accept, "--confirm-all" })).expect(0, &.{ says, "resealed successfully" });
    try f.verifies();
    var s = try f.start();
    defer s.stop();
    try testing.expectEqual(@as(usize, 1), try s.rows("keeper", pw, read));
}
