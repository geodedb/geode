// Audit 2026-12-22, SEC-WC: REVOKE of a grant that is stored more than once.
//
// Version 0.8.23 kept a grant under a clamped id for about half of all grants
// and did not find it again after a restart: the same GRANT stored a second
// node. REVOKE removed the first match only, answered that it was done, and
// the other one gave the right back at the next start.
//
// CANARY: REQ=REQ-AUDIT-SECWC-REVOKE-ALL-COPIES; FEATURE="GQL Auth DDL Persistence"; ASPECT=RevokeRemovesEveryCopy; STATUS=TESTED; TEST=tests/test_audit_revoke_repeated_grant.zig; OWNER=security; UPDATED=2026-12-24
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const test_scratch = @import("test_scratch.zig");
const srv = @import("audit_auth_server.zig");
const pw = srv.pw;
const read = "USE GRAPH g2; MATCH (n) RETURN count(n) AS c";
const denied = "42501";

/// Copies of the first `label` record, each under another id, made at another
/// time or (`same_time`) at the same one.
fn repeat(st: *srv.Store, t: std.mem.Allocator, label: []const u8, same_time: bool) !void {
    const first = st.store.getNodesByLabel("__geode_security", label).?[0];
    const props = try st.properties(t, first);
    for ([_]?i64{ std.math.maxInt(i64), -1, 7, null }, 0..) |id, i| {
        var kept: std.ArrayList(srv.Store.Prop) = .empty;
        for (props) |p| {
            if (std.mem.eql(u8, p.key, "id") or (!same_time and std.mem.eql(u8, p.key, "granted_at"))) continue;
            try kept.append(t, p);
        }
        if (!same_time) try kept.append(t, .{ .key = "granted_at", .value = .{ .Int = @intCast(1000 + i) } });
        if (id) |v| try kept.append(t, .{ .key = "id", .value = .{ .Int = v } });
        _ = try st.plant(label, kept.items);
    }
}

fn count(data: []const u8, label: []const u8) !usize {
    var st = try srv.Store.open(data);
    defer st.close();
    return if (st.store.getNodesByLabel("__geode_security", label)) |nodes| nodes.len else 0;
}

test "SEC-WC: a REVOKE removes every stored copy of the grant, whatever its id" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = arena.allocator();
    var scratch = try test_scratch.ScratchDir.create("audit-revoke-copies");
    defer scratch.remove();
    const data = try std.fmt.allocPrint(t, "{s}/data", .{scratch.path()});
    {
        var s = try srv.Server.start(t, data);
        defer s.stop();
        try s.admin(&.{ "CREATE GRAPH g2", "CREATE USER reader SET PASSWORD '" ++ pw ++ "'", "GRANT READ ON GRAPH g2 TO reader" });
    }
    {
        var st = try srv.Store.open(data);
        defer st.close();
        try st.agm.grantUserFleRole(&(try @TypeOf(st.agm).resolveExistingHmacKey(testing.allocator, data)).key, (try st.agm.findUserIdByName("reader")).?, "analyst");
        try repeat(&st, t, "GraphGrant", true);
        try repeat(&st, t, "FleRoleGrant", true);
    }
    {
        // The manager maps one node of each grant, as after an upgrade.
        var st = try srv.Store.open(data);
        defer st.close();
        const kr = try @TypeOf(st.agm).resolveExistingHmacKey(testing.allocator, data);
        try st.agm.sealChain(&kr.key);
    }
    {
        var s = try srv.Server.start(t, data);
        defer s.stop();
        try testing.expectEqual(@as(?[]const u8, null), try s.run("reader", pw, &.{read}));
        try s.admin(&.{"REVOKE READ ON GRAPH g2 FROM reader"});
        try testing.expectEqualStrings(denied, (try s.run("reader", pw, &.{read})) orelse "it ran");
    }
    {
        var s = try srv.Server.start(t, data);
        defer s.stop();
        const after = (try s.run("reader", pw, &.{read})) orelse "it ran";
        std.debug.print("after REVOKE and a restart: {s}\n", .{after});
        try testing.expectEqualStrings(denied, after);
    }
    try testing.expectEqual(@as(usize, 0), try count(data, "GraphGrant"));
    {
        var st = try srv.Store.open(data);
        defer st.close();
        const kr = try @TypeOf(st.agm).resolveExistingHmacKey(testing.allocator, data);
        try testing.expect(try st.agm.revokeUserFleRole(&kr.key, (try st.agm.findUserIdByName("reader")).?, "analyst"));
    }
    try testing.expectEqual(@as(usize, 0), try count(data, "FleRoleGrant"));
    try (try srv.cli(t, &.{ "auth", "verify", "--data-dir", data })).expect(0, &.{});
}

test "SEC-WC: a REVOKE that cannot remove one of the copies fails and removes none" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = arena.allocator();
    var scratch = try test_scratch.ScratchDir.create("audit-revoke-fault");
    defer scratch.remove();
    const data = try std.fmt.allocPrint(t, "{s}/data", .{scratch.path()});
    {
        var s = try srv.Server.start(t, data);
        defer s.stop();
        try s.admin(&.{ "CREATE GRAPH g2", "CREATE USER reader SET PASSWORD '" ++ pw ++ "'", "GRANT READ ON GRAPH g2 TO reader" });
    }
    {
        var st = try srv.Store.open(data);
        defer st.close();
        try repeat(&st, t, "GraphGrant", false);
    }
    {
        var st = try srv.Store.open(data);
        defer st.close();
        const kr = try @TypeOf(st.agm).resolveExistingHmacKey(testing.allocator, data);
        try st.agm.sealChain(&kr.key);
        const id = (try st.agm.findUserIdByName("reader")).?;
        const Backend = @TypeOf(st.agm.storage);
        Backend.skip_deletes_for_testing.store(3, .release);
        Backend.fail_deletes_for_testing.store(1, .release);
        defer Backend.fail_deletes_for_testing.store(0, .release);
        try testing.expectError(error.SecurityRecordDeleteFailed, st.agm.revokeUserGraphPermission(&kr.key, id, "g2", 0));
    }
    try testing.expectEqual(@as(usize, 5), try count(data, "GraphGrant"));
    try (try srv.cli(t, &.{ "auth", "verify", "--data-dir", data })).expect(0, &.{});
}

test "SEC-WC: a chain sealed over a grant stored several times verifies at every start" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = arena.allocator();
    var scratch = try test_scratch.ScratchDir.create("audit-revoke-order");
    defer scratch.remove();
    const data = try std.fmt.allocPrint(t, "{s}/data", .{scratch.path()});
    {
        var s = try srv.Server.start(t, data);
        defer s.stop();
        try s.admin(&.{ "CREATE GRAPH g2", "CREATE USER reader SET PASSWORD '" ++ pw ++ "'", "GRANT READ ON GRAPH g2 TO reader" });
    }
    {
        var st = try srv.Store.open(data);
        defer st.close();
        try repeat(&st, t, "GraphGrant", false);
    }
    {
        var st = try srv.Store.open(data);
        defer st.close();
        const kr = try @TypeOf(st.agm).resolveExistingHmacKey(testing.allocator, data);
        try st.agm.sealChain(&kr.key);
    }
    for (0..5) |_| try (try srv.cli(t, &.{ "auth", "verify", "--data-dir", data })).expect(0, &.{});
    for (0..2) |_| {
        var s = try srv.Server.start(t, data);
        s.stop();
    }
}
