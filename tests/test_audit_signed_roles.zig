// Audit 2026-12-22, AZ-06: a user's role is a HAS_ROLE edge, which the auth
// chain did not cover. Somebody who can write the data files, without the HMAC
// key, gave a user the role `admin`, and the server started and let them in.
// The chain of a new store covers the roles; an operator has that of an older
// one cover them with `geode auth sign-roles --accept-roles`.
//
// Real stores, servers and offline commands; the store is changed while it is
// stopped, as such a person would.
//
// CANARY: REQ=REQ-AUDIT-AZ06-SIGNED-ROLES; FEATURE="AuthOutcomeClassification"; ASPECT=RoleEdgePlanted; STATUS=TESTED; TEST=tests/test_audit_signed_roles.zig; OWNER=security; UPDATED=2026-12-24
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const test_scratch = @import("test_scratch.zig");
const srv = @import("audit_auth_server.zig");
const AuthGraphManager = @import("auth_graph_manager").AuthGraphManager;
const security_graph = @import("geode").graph_store.SECURITY_GRAPH_NAME;
const pw = srv.pw;
const create = "CREATE USER made SET PASSWORD '" ++ pw ++ "'";
const drop = "DROP USER made";
const uncovered = "does not cover the users' roles";

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    scratch: test_scratch.ScratchDir,
    data: []const u8,

    /// `raised` holds the role `readonly`, `boss` the role `admin`.
    fn init(self: *Fixture) !void {
        self.arena = .init(testing.allocator);
        errdefer self.arena.deinit();
        self.scratch = try test_scratch.ScratchDir.create("audit-signed-roles");
        errdefer self.scratch.remove();
        self.data = try std.fmt.allocPrint(self.arena.allocator(), "{s}/data", .{self.scratch.path()});
        var s = try srv.Server.start(self.arena.allocator(), self.data);
        defer s.stop();
        try s.admin(&.{
            "CREATE USER raised SET PASSWORD '" ++ pw ++ "'",
            "ALTER USER raised SET ROLE readonly",
            "CREATE USER boss SET PASSWORD '" ++ pw ++ "'",
            "ALTER USER boss SET ROLE admin",
        });
    }

    fn deinit(self: *Fixture) void {
        self.scratch.remove();
        self.arena.deinit();
    }

    fn cli(self: *Fixture, comptime command: []const u8, more: []const []const u8) !srv.Ran {
        const t = self.arena.allocator();
        return srv.cli(t, try std.mem.concat(t, []const u8, &.{ &.{ "auth", command, "--data-dir", self.data }, more }));
    }

    /// Another HAS_ROLE edge, to the role `admin`.
    fn raise(self: *Fixture) !void {
        var st = try srv.Store.open(self.data);
        defer st.close();
        const admin = st.agm.storage.role_nodes.get((st.agm.storage.getRoleByName("admin") orelse return error.NoRole).id).?;
        _ = try st.store.createEdgeWithGraph(try st.user("raised"), admin, "HAS_ROLE", security_graph);
    }

    /// Sealed as a version seals it that does not sign roles: over a store
    /// of its own, or (`was_signed`) over one whose roles were signed.
    fn sealWithoutRoles(self: *Fixture, was_signed: bool) !void {
        var st = try srv.Store.open(self.data);
        defer st.close();
        const kr = try AuthGraphManager.resolveExistingHmacKey(testing.allocator, self.data);
        var change = try st.agm.beginChange();
        defer change.close();
        st.agm.storage.roles_signed = false;
        try st.agm.sealChain(&kr.key);
        if (!was_signed) try st.store.setNodeProperty(st.agm.storage.chain_root_node.?, "roles_seal", .{ .String = "" });
        try change.commit();
    }

    /// The server's answers to `raised` and `boss` creating a user, and
    /// whether the start warned.
    fn expectRights(self: *Fixture, raised_may: bool, warned: bool) !void {
        const t = self.arena.allocator();
        var s = try srv.Server.start(t, self.data);
        defer s.stop();
        try testing.expectEqualStrings(if (raised_may) "it ran" else "42501", (try s.run("raised", pw, &.{create})) orelse "it ran");
        if (raised_may) try s.admin(&.{drop});
        try testing.expectEqual(null, try s.run("boss", pw, &.{ create, drop }));
        const log = try s.handle.readLogTail(t, 1 << 20);
        try testing.expectEqual(@as(usize, @intFromBool(warned)), std.mem.count(u8, log, uncovered));
    }

    fn expectRefused(self: *Fixture) !void {
        try srv.expectStartRefused(self.arena.allocator(), self.data, &.{}, &.{ "RecordHmacMismatch", "geode auth reseal" });
        try (try self.cli("verify", &.{})).expect(1, &.{"RecordHmacMismatch"});
        try (try self.cli("sign-roles", &.{"--accept-roles"})).expect(1, &.{ "does not verify", "nothing was changed" });
        try (try self.cli("verify", &.{})).expect(1, &.{"RecordHmacMismatch"});
    }
};

test "a role planted in a new store is refused, and so is one taken away" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_]bool{ true, false }) |plant| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        try f.expectRights(false, false);
        if (plant) {
            try f.raise();
        } else {
            var st = try srv.Store.open(f.data);
            defer st.close();
            const edges = (try st.store.getOutgoingEdgeIdsOrError(try st.user("raised"))).?;
            try testing.expectEqual(1, edges.len);
            st.store.deleteEdge(edges[0]);
        }
        try f.expectRefused();
        // What the operator is shown before they accept it.
        try (try f.cli("reseal", &.{})).expect(1, &.{ "does not verify: user", "'raised' (not as it was signed", if (plant) "user 'raised': role admin" else "user 'raised': role none", "Nothing was changed" });
        // Without the mark that the roles are covered, the seal is no other.
        {
            var st = try srv.Store.open(f.data);
            defer st.close();
            try st.store.setNodeProperty(st.agm.storage.chain_root_node.?, "roles_seal", .{ .String = "" });
        }
        try f.expectRefused();
    }
}

test "security changes on the server and offline keep the roles covered" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const t = f.arena.allocator();
    {
        var s = try srv.Server.start(t, f.data);
        defer s.stop();
        try s.admin(&.{ "ALTER USER raised SET ROLE readwrite", "ALTER USER boss SET ROLE readonly", "ALTER USER raised DISABLE", "ALTER USER raised ENABLE", create, "DROP USER boss" });
    }
    try (try f.cli("verify", &.{})).expect(0, &.{"integrity OK"});
    try (try srv.cli(t, &.{ "user", "create", "boss", "b@example.com", "--password", pw, "--role", "admin", "--data-dir", f.data })).expect(0, &.{});
    try (try srv.cli(t, &.{ "user", "delete", "made", "--data-dir", f.data })).expect(0, &.{});
    const verified = try f.cli("verify", &.{});
    try verified.expect(0, &.{"integrity OK"});
    try testing.expect(std.mem.indexOf(u8, verified.text, "not covered") == null);
    try f.expectRights(false, false);
    try f.raise();
    try f.expectRefused();
    // Accepted as it is, the roles stay covered.
    try (try f.cli("reseal", &.{"--accept-unverified"})).expect(0, &.{"resealed successfully"});
    try f.expectRights(true, false);
}

test "the roles of an older store are signed only when the operator accepts the list" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_]bool{ false, true }) |was_signed| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        try f.sealWithoutRoles(was_signed);
        // As before, with one warning; no start signs them by itself.
        try f.expectRights(false, true);
        try f.expectRights(false, true);
        try (try f.cli("verify", &.{})).expect(0, &.{ "integrity OK", "not covered", "geode auth sign-roles" });
        // An edge planted now goes unnoticed: the operator must see it.
        try f.raise();
        try f.expectRights(true, true);
        try (try f.cli("sign-roles", &.{})).expect(1, &.{ "user 'raised': role admin\n  leads to several or unknown role records: 'readonly' 'admin'", "user 'boss': role admin\n", "Nothing was changed", "--accept-roles" });
        try (try f.cli("verify", &.{})).expect(0, &.{"not covered"});
        {
            var s = try srv.Server.start(f.arena.allocator(), f.data);
            defer s.stop();
            try s.admin(&.{"ALTER USER raised SET ROLE readonly"});
        }
        const signed = try f.cli("sign-roles", &.{"--accept-roles"});
        try signed.expect(0, &.{ "user 'raised': role readonly\n", "covers the roles of 3 users" });
        try testing.expect(std.mem.indexOf(u8, signed.text, "leads to several") == null);
        const audit = try std.Io.Dir.cwd().readFileAlloc(std.Io.Threaded.global_single_threaded.io(), try std.fmt.allocPrint(f.arena.allocator(), "{s}/audit.jsonl", .{f.data}), f.arena.allocator(), .unlimited);
        for ([_][]const u8{ "AUTH_ROLES_ACCEPTED", "AUTH_ROLES_SIGNED" }) |action| try testing.expect(std.mem.indexOf(u8, audit, action) != null);
        try (try f.cli("sign-roles", &.{"--accept-roles"})).expect(0, &.{"nothing to do"});
        try f.expectRights(false, false);
        try f.raise();
        try f.expectRefused();
    }
}
