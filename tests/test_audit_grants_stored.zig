// Audit 2026-12-22, SEC-WC: what was granted is what is stored, listed and
// enforced.
//
// Users get their rights in one statement, in two and in the reverse order;
// the grant records, `geode user permissions` and what the server lets the
// users do are compared with them after a clean stop, after a kill, and after
// the store was filled with records offline. WRITE alone does not bind a graph
// (docs/GQL_AUTH_DDL.md, Bind). A record taken out offline must show in all
// three.
//
// CANARY: REQ=REQ-AUDIT-SECWC-GRANTED-IS-ENFORCED; FEATURE="GQL Auth DDL Persistence"; ASPECT=StoredListedEnforced; STATUS=TESTED; TEST=tests/test_audit_grants_stored.zig; OWNER=security; UPDATED=2026-12-24
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const graph_store = @import("geode").graph_store;
const test_scratch = @import("test_scratch.zig");
const srv = @import("audit_auth_server.zig");
const AuthGraphManager = @import("auth_graph_manager").AuthGraphManager;
const pw = srv.pw;
const read = "USE GRAPH g2; MATCH (n:Doc) RETURN n.level AS level";
const write = "USE GRAPH g2; CREATE (n:Made {x: 1})";
const names = [_][]const u8{ "READ", "WRITE", "SCHEMA" };

const User = struct { name: []const u8, does: []const []const u8, holds: []const u8 };
const users = [_]User{
    .{ .name = "many", .does = &.{ "GRANT READ ON GRAPH g2 TO many", "GRANT WRITE ON GRAPH g2 TO many" }, .holds = &.{ 0, 1 } },
    .{ .name = "turned", .does = &.{ "GRANT WRITE ON GRAPH g2 TO turned", "GRANT READ ON GRAPH g2 TO turned" }, .holds = &.{ 0, 1 } },
    .{ .name = "whole", .does = &.{"GRANT ALL ON GRAPH g2 TO whole"}, .holds = &.{ 0, 1, 2 } },
    .{ .name = "reader", .does = &.{"GRANT READ ON GRAPH g2 TO reader"}, .holds = &.{0} },
    .{ .name = "writer", .does = &.{"GRANT WRITE ON GRAPH g2 TO writer"}, .holds = &.{1} },
    .{ .name = "nobody", .does = &.{}, .holds = &.{} },
};

const Fixture = struct {
    t: std.mem.Allocator,
    data: []const u8,
    wrong: usize = 0,

    quiet: bool = false,

    fn say(self: *Fixture, comptime format: []const u8, args: anytype) void {
        if (!self.quiet) std.debug.print("GRANTS " ++ format ++ "\n", args);
        self.wrong += 1;
    }

    fn enforced(self: *Fixture, when: []const u8, s: *srv.Server) !void {
        for (users) |u| for ([_][]const u8{ read, write }, 0..) |q, action| {
            const held = std.mem.indexOfScalar(u8, u.holds, 0) != null and std.mem.indexOfScalar(u8, u.holds, @intCast(action)) != null;
            const code = (try s.run(u.name, pw, &.{q})) orelse "ok";
            if (!std.mem.eql(u8, code, if (held) "ok" else "42501")) self.say("{s}: {s} of {s}: {s}, granted {}", .{ when, names[action], u.name, code, held });
        };
    }

    /// The records on the stopped store, and what `geode user permissions` lists.
    fn stored(self: *Fixture, when: []const u8) !void {
        {
            var st = try srv.Store.open(self.data);
            defer st.close();
            const nodes = st.store.getNodesByLabel(graph_store.SECURITY_GRAPH_NAME, "GraphGrant") orelse &.{};
            var found: [users.len][3]usize = @splat(@splat(0));
            for (nodes) |node| {
                const graph = try self.text(&st, node, "graph_name");
                if (std.mem.startsWith(u8, graph, "filler_")) continue;
                const user_id = try int(&st, node, "user_id");
                const action = try int(&st, node, "action");
                const hmac = try self.text(&st, node, "hmac");
                std.debug.print("GRANT-RECORD {s}: node {d} id {d} user {d} action {d} graph '{s}' granted_at {d} hmac {s}\n", .{ when, node, try int(&st, node, "id"), user_id, action, graph, try int(&st, node, "granted_at"), hmac[0..@min(hmac.len, 12)] });
                for (users, &found) |u, *f| {
                    const id = (try st.agm.findUserIdByName(u.name)) orelse return error.NoUser;
                    if (user_id == @as(i64, @intCast(id)) and action >= 0 and action < 3 and std.mem.eql(u8, graph, "g2")) f[@intCast(action)] += 1;
                }
            }
            std.debug.print("GRANT-RECORD {s}: {d} grant nodes, {d} mapped, {d} records\n", .{ when, nodes.len, st.agm.storage.graph_grant_nodes.count(), st.agm.countAuthRecords() });
            for (users, found) |u, f| for (f, names, 0..) |n, name, action| {
                const held: usize = @intFromBool(std.mem.indexOfScalar(u8, u.holds, @intCast(action)) != null);
                if (n != held) self.say("{s}: {d} records of {s} for {s}, granted {d}", .{ when, n, name, u.name, held });
            };
        }
        for (users) |u| {
            const ran = try srv.cli(self.t, &.{ "user", "permissions", u.name, "--data-dir", self.data });
            var line: std.ArrayList(u8) = .empty;
            try line.appendSlice(self.t, "g2:");
            for (u.holds, 0..) |action, i| try line.print(self.t, "{s} {s}", .{ if (i == 0) "" else ",", names[action] });
            const listed = if (u.holds.len == 0) std.mem.indexOf(u8, ran.text, "g2:") == null else std.mem.indexOf(u8, ran.text, try std.fmt.allocPrint(self.t, "  {s}\n", .{line.items})) != null;
            if (!listed) self.say("{s}: listed for {s}, granted {s}:\n{s}", .{ when, u.name, line.items, ran.text[0..@min(ran.text.len, 600)] });
        }
    }

    fn text(self: *Fixture, st: *srv.Store, node: u64, key: []const u8) ![]const u8 {
        const v = (try st.store.getNodePropertyOrError(node, key)) orelse return "";
        return if (v == .String) self.t.dupe(u8, v.String) else "";
    }

    fn int(st: *srv.Store, node: u64, key: []const u8) !i64 {
        const v = (try st.store.getNodePropertyOrError(node, key)) orelse return -1;
        return if (v == .Int) v.Int else -1;
    }

    fn fill(self: *Fixture, records: u64) !void {
        const key = try AuthGraphManager.resolveExistingHmacKey(testing.allocator, self.data);
        var st = try srv.Store.open(self.data);
        defer st.close();
        const id = (try st.agm.findUserIdByName("many")) orelse return error.NoUser;
        while (st.agm.countAuthRecords() < records) {
            const name = try std.fmt.allocPrint(self.t, "filler_{d}", .{st.agm.countAuthRecords()});
            try st.agm.storage.persistGraphGrant(@TypeOf(st.agm.storage).graphGrantId(id, name, 0), id, name, 0);
        }
        try st.agm.sealChain(&key.key);
        try st.agm.verifyChain(&key.key);
    }
};

test "SEC-WC: the rights granted are the rights stored, listed and enforced" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = arena.allocator();
    var scratch = try test_scratch.ScratchDir.create("audit-grants-stored");
    defer scratch.remove();
    var f = Fixture{ .t = t, .data = try std.fmt.allocPrint(t, "{s}/data", .{scratch.path()}) };
    {
        var s = try srv.Server.start(t, f.data);
        defer s.stop();
        try s.admin(&.{ "CREATE GRAPH g2", "USE GRAPH g2; CREATE (n:Doc {level: 1})" });
        for (users) |u| {
            try s.admin(&.{try std.fmt.allocPrint(t, "CREATE USER {s} SET PASSWORD '" ++ pw ++ "'", .{u.name})});
            try s.admin(u.does);
        }
        try f.enforced("granted", &s);
    }
    try f.stored("after a clean stop");
    {
        var s = try srv.Server.start(t, f.data);
        defer s.handle.deinit(); // SIGKILL
        try f.enforced("started after a clean stop", &s);
    }
    try f.stored("after a kill");
    try f.fill(1500);
    try f.stored("filled");
    {
        var s = try srv.Server.start(t, f.data);
        defer s.handle.deinit();
        try f.enforced("filled and started", &s);
    }
    try f.stored("filled, after a kill");
    {
        var s = try srv.Server.start(t, f.data);
        defer s.stop();
        try f.enforced("filled, started after a kill", &s);
    }
    try testing.expectEqual(@as(usize, 0), f.wrong);

    // The comparisons see a right that is gone: many's READ, taken out.
    {
        const key = try AuthGraphManager.resolveExistingHmacKey(testing.allocator, f.data);
        var st = try srv.Store.open(f.data);
        defer st.close();
        const id = (try st.agm.findUserIdByName("many")) orelse return error.NoUser;
        try st.agm.storage.discardGraphGrant(id, "g2", 0);
        try st.agm.sealChain(&key.key);
    }
    f.quiet = true;
    try f.stored("one taken out");
    try testing.expectEqual(@as(usize, 2), f.wrong); // the record, the listing
    var s = try srv.Server.start(t, f.data);
    defer s.stop();
    try f.enforced("one taken out", &s);
    try testing.expectEqual(@as(usize, 4), f.wrong); // no READ, and so no bind to write
}
