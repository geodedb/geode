// Audit 2026-12-22, SEC-WC: what a dropped user left for somebody else.
//
// DROP USER left the user's per-graph grants stored, under its record id. The
// next start gives a new user the id after the highest user's, which was the
// dropped one's: the new user had its grants. Where that has happened, the
// grant is older than the user who has it: it is not in force until an
// administrator grants it again.
//
// CANARY: REQ=REQ-AUDIT-SECWC-DROPPED-USER; FEATURE="GQL Auth DDL Persistence"; ASPECT=GrantsGoWithTheUser; STATUS=TESTED; TEST=tests/test_audit_dropped_user_grants.zig; OWNER=security; UPDATED=2026-12-24
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const test_scratch = @import("test_scratch.zig");
const util = @import("proto_test_util.zig");
const srv = @import("audit_auth_server.zig");
const pw = srv.pw;
const read = "USE GRAPH g2; MATCH (n:Doc) RETURN n.level AS level";
const make = [_][]const u8{
    "CREATE GRAPH g2",
    "USE GRAPH g2; CREATE (n:Doc {level: 'secret'})",
    "CREATE USER leaver SET PASSWORD '" ++ pw ++ "'",
    "GRANT READ ON GRAPH g2 TO leaver",
};

/// The dropped user's node goes, as in a store an older version left.
fn dropAsOlderVersion(st: *srv.Store) !u64 {
    const kr = try @TypeOf(st.agm).resolveExistingHmacKey(testing.allocator, st.data);
    const id = (try st.agm.findUserIdByName("leaver")).?;
    var change = try st.agm.beginChange();
    defer change.close();
    st.store.deleteNode(st.agm.storage.user_nodes.get(id).?);
    _ = st.agm.storage.user_nodes.remove(id);
    _ = st.agm.storage.removeCachedUser(id);
    try st.agm.sealChain(&kr.key);
    try change.commit();
    return id;
}

fn grantCount(data: []const u8) !usize {
    var st = try srv.Store.open(data);
    defer st.close();
    const grants = try st.agm.listGraphGrants(testing.allocator);
    defer testing.allocator.free(grants);
    return grants.len;
}

const Drop = enum { server, server_killed, offline, older_version };

fn newcomerReads(drop: Drop) !?[]const u8 {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = arena.allocator();
    var scratch = try test_scratch.ScratchDir.create("audit-dropped-grants");
    defer scratch.remove();
    const data = try std.fmt.allocPrint(t, "{s}/data", .{scratch.path()});
    {
        var s = try srv.Server.start(t, data);
        defer if (drop == .server_killed) s.handle.deinit() else s.stop();
        try s.admin(&make);
        try testing.expectEqual(@as(?[]const u8, null), try s.run("leaver", pw, &.{read}));
        if (drop == .server or drop == .server_killed) try s.admin(&.{"DROP USER leaver"});
    }
    switch (drop) {
        .server, .server_killed => {},
        .offline => try (try srv.cli(t, &.{ "user", "delete", "leaver", "--data-dir", data })).expect(0, &.{}),
        .older_version => {
            var st = try srv.Store.open(data);
            defer st.close();
            _ = try dropAsOlderVersion(&st);
        },
    }
    const code = blk: {
        var s = try srv.Server.start(t, data);
        defer s.stop();
        if (drop == .older_version) {
            const said = try s.handle.readLogTail(t, 1 << 20);
            if (std.mem.indexOf(u8, said, "of a user that does not exist") == null) return error.OrphanNotNamed;
        }
        try s.admin(&.{"CREATE USER newcomer SET PASSWORD '" ++ pw ++ "'"});
        break :blk try s.run("newcomer", pw, &.{read});
    };
    const left = try grantCount(data);
    std.debug.print("{t}: a new user reads the dropped user's graph: {s}; grants left {d}\n", .{ drop, code orelse "yes", left });
    if (left != 0) return error.GrantLeft;
    try (try srv.cli(t, &.{ "auth", "verify", "--data-dir", data })).expect(0, &.{});
    return code;
}

test "SEC-WC: a user made after a DROP USER and a restart has none of the dropped user's grants" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var wrong: usize = 0;
    for ([_]Drop{ .server, .server_killed, .offline, .older_version }) |drop| {
        const code = newcomerReads(drop) catch |err| {
            std.debug.print("{t}: {s}\n", .{ drop, @errorName(err) });
            wrong += 1;
            continue;
        };
        if (code == null or !std.mem.eql(u8, code.?, "42501")) wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

const waiting = "read (not in force: older than the user; GRANT it again or REVOKE it) off";

/// What SHOW GRANTS lists for `user`: the privileges, and "off" when not enabled.
fn shown(t: std.mem.Allocator, s: *srv.Server, comptime user: []const u8) ![]const u8 {
    var c = try util.QuicProtoClient.connect(testing.allocator, s.quic);
    defer c.deinit();
    var h = try c.helloWithGraph(testing.allocator, util.defaultUsername(), util.defaultPassword(), null);
    defer h.deinit(testing.allocator);
    var r = try c.executeAndCollect(testing.allocator, "SHOW GRANTS FOR " ++ user, util.emptyParams(), 100);
    defer r.deinit(testing.allocator);
    if (r.error_code) |e| return t.dupe(u8, e);
    var out: std.ArrayList(u8) = .empty;
    for (r.rows) |row| {
        if (row[0] != .null) continue; // a policy
        if (out.items.len > 0) try out.appendSlice(t, "; ");
        try out.appendSlice(t, row[2].string);
        if (!row[4].bool) try out.appendSlice(t, " off");
    }
    return out.items;
}

fn wait() !void {
    // A grant's time is in whole seconds.
    try std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(2100), .awake);
}

/// A store in which `heir` was given a dropped user's id and records.
fn inherit(data: []const u8, t: std.mem.Allocator) !void {
    {
        var s = try srv.Server.start(t, data);
        defer s.stop();
        try s.admin(&make);
    }
    var st = try srv.Store.open(data);
    defer st.close();
    const kr = try @TypeOf(st.agm).resolveExistingHmacKey(testing.allocator, data);
    const admin = st.agm.storage.getUserByUsername(util.defaultUsername()).?;
    try st.agm.grantUserFleRole(&kr.key, (try st.agm.findUserIdByName("leaver")).?, "analyst");
    try wait();
    const id = try dropAsOlderVersion(&st);
    st.agm.next_user_id = id;
    try testing.expectEqual(id, try st.agm.createUser(&kr.key, "heir", "", admin.getPasswordHash(), false));
}

test "SEC-WC: a grant older than its user is not in force until it is granted again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = arena.allocator();
    var scratch = try test_scratch.ScratchDir.create("audit-reused-id");
    defer scratch.remove();
    const data = try std.fmt.allocPrint(t, "{s}/data", .{scratch.path()});
    try inherit(data, t);
    const heir_pw = util.defaultPassword();
    {
        var s = try srv.Server.start(t, data);
        defer s.stop();
        const got = (try s.run("heir", heir_pw, &.{read})) orelse "it ran";
        std.debug.print("the user with a dropped user's id reads its graph: {s}\n", .{got});
        try testing.expectEqualStrings("42501", got);
        const said = try s.handle.readLogTail(t, 1 << 20);
        var lines: usize = 0;
        var it = std.mem.splitScalar(u8, said, '\n');
        while (it.next()) |line| {
            if (std.mem.indexOf(u8, line, "a grant is older than its user") == null) continue;
            try testing.expect(std.mem.indexOf(u8, line, "heir") != null);
            if (std.mem.indexOf(u8, line, "g2") != null or std.mem.indexOf(u8, line, "analyst") != null) lines += 1;
        }
        try testing.expectEqual(@as(usize, 2), lines);
        try testing.expectEqualStrings(waiting, try shown(t, &s, "heir"));
    }
    try (try srv.cli(t, &.{ "user", "permissions", "heir", "--data-dir", data })).expect(0, &.{"READ (not in force"});
    {
        var s = try srv.Server.start(t, data);
        defer s.stop();
        try s.admin(&.{"GRANT READ ON GRAPH g2 TO heir"});
        try testing.expectEqualStrings("read", try shown(t, &s, "heir"));
        try testing.expectEqual(@as(?[]const u8, null), try s.run("heir", heir_pw, &.{read}));
    }
    {
        var s = try srv.Server.start(t, data);
        defer s.stop();
        try testing.expectEqual(@as(?[]const u8, null), try s.run("heir", heir_pw, &.{read}));
    }
}

test "SEC-WC: a REVOKE takes a grant that is not in force" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = arena.allocator();
    var scratch = try test_scratch.ScratchDir.create("audit-reused-id-revoke");
    defer scratch.remove();
    const data = try std.fmt.allocPrint(t, "{s}/data", .{scratch.path()});
    try inherit(data, t);
    {
        var s = try srv.Server.start(t, data);
        defer s.stop();
        try s.admin(&.{"REVOKE READ ON GRAPH g2 FROM heir"});
        try testing.expectEqualStrings("", try shown(t, &s, "heir"));
    }
    try testing.expectEqual(@as(usize, 0), try grantCount(data));
}

test "SEC-WC: no change of a user, no restore makes its grants older than the user" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = arena.allocator();
    var scratch = try test_scratch.ScratchDir.create("audit-grant-kept");
    defer scratch.remove();
    const data = try std.fmt.allocPrint(t, "{s}/data", .{scratch.path()});
    {
        var s = try srv.Server.start(t, data);
        defer s.stop();
        try s.admin(&make);
    }
    // Imported offline, with a grant made offline.
    const stored = blk: {
        var st = try srv.Store.open(data);
        defer st.close();
        break :blk try t.dupe(u8, st.agm.storage.getUserByUsername("leaver").?.getPasswordHash());
    };
    try (try srv.cli(t, &.{ "user", "import", "moved", "--hash", stored, "--data-dir", data })).expect(0, &.{});
    try (try srv.cli(t, &.{ "grant", "read", "--to", "moved", "--graph", "g2", "--data-dir", data })).expect(0, &.{});
    try wait();
    {
        var s = try srv.Server.start(t, data);
        defer s.stop();
        for ([_][]const u8{ "leaver", "moved" }) |u| for ([_][]const u8{
            "ALTER USER {s} SET PASSWORD 'Another Horse Battery Staple 2'",
            "ALTER USER {s} SET PASSWORD '" ++ pw ++ "'",
            "ALTER USER {s} SET ROLE readonly",
            "CALL geode.auth.user_disable('{s}')",
            "CALL geode.auth.user_enable('{s}')",
        }) |q| {
            const at = std.mem.indexOf(u8, q, "{s}").?;
            try s.admin(&.{try std.mem.concat(t, u8, &.{ q[0..at], u, q[at + 3 ..] })});
        };
    }
    try wait();
    try (try srv.cli(t, &.{ "user", "disable", "moved", "--data-dir", data })).expect(0, &.{});
    try (try srv.cli(t, &.{ "user", "enable", "moved", "--data-dir", data })).expect(0, &.{});
    const file = try std.fmt.allocPrint(t, "{s}/b.geode", .{scratch.path()});
    const restored = try std.fmt.allocPrint(t, "{s}/restored", .{scratch.path()});
    try (try srv.cli(t, &.{ "backup", "create", "--local", "--data-dir", data, "--output", file })).expect(0, &.{});
    try (try srv.cli(t, &.{ "restore", file, "--data-dir", restored, "--yes", "--hmac-key-file", try std.fmt.allocPrint(t, "{s}/.geode_hmac_key", .{data}) })).expect(0, &.{});
    for ([_][]const u8{ data, restored }) |dir| {
        var s = try srv.Server.start(t, dir);
        defer s.stop();
        for ([_][]const u8{ "leaver", "moved" }) |u| try testing.expectEqual(@as(?[]const u8, null), try s.run(u, pw, &.{read}));
        const said = try s.handle.readLogTail(t, 1 << 20);
        try testing.expect(std.mem.indexOf(u8, said, "a grant is older than its user") == null);
    }
}
