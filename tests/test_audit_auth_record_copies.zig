// Audit 2026-12-22, SEC-WC: a security record stored twice.
//
// A record's HMAC does not cover the node it is on, and the auth chain counts
// record ids. Somebody who can write the data files, without the HMAC key,
// copied a signed record to a second node and changed the first: the chain
// verified on the copy, and the login (the first node with the name) read the
// changed one, a superuser. The same for a role node renamed to `admin`.
//
// Real stores, servers and offline commands; the store is changed while it is
// stopped, as such a person would.
//
// CANARY: REQ=REQ-AUDIT-SECWC-RECORD-COPIES; FEATURE="AuthOutcomeClassification"; ASPECT=RecordStoredTwice; STATUS=TESTED; TEST=tests/test_audit_auth_record_copies.zig; OWNER=security; UPDATED=2026-12-24
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const test_scratch = @import("test_scratch.zig");
const srv = @import("audit_auth_server.zig");
const AuthGraphManager = @import("auth_graph_manager").AuthGraphManager;
const pw = srv.pw;
const new_pw = "Correct Horse Battery Staple 2";

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    scratch: test_scratch.ScratchDir,
    data: []const u8,

    /// `raised` holds the role `readonly`; `reader` may read g2.
    fn init(self: *Fixture) !void {
        self.arena = .init(testing.allocator);
        errdefer self.arena.deinit();
        self.scratch = try test_scratch.ScratchDir.create("audit-record-copies");
        errdefer self.scratch.remove();
        self.data = try std.fmt.allocPrint(self.arena.allocator(), "{s}/data", .{self.scratch.path()});
        var s = try srv.Server.start(self.arena.allocator(), self.data);
        defer s.stop();
        try s.admin(&.{
            "CREATE GRAPH g2",
            "CREATE USER raised SET PASSWORD '" ++ pw ++ "'",
            "ALTER USER raised SET ROLE readonly",
            "CREATE USER reader SET PASSWORD '" ++ pw ++ "'",
            "GRANT READ ON GRAPH g2 TO reader",
        });
    }

    fn deinit(self: *Fixture) void {
        self.scratch.remove();
        self.arena.deinit();
    }

    fn cli(self: *Fixture, comptime args: []const []const u8, more: []const []const u8) !srv.Ran {
        const t = self.arena.allocator();
        return srv.cli(t, try std.mem.concat(t, []const u8, &.{ args, &.{ "--data-dir", self.data }, more }));
    }

    /// Refused by the start and by every command, whatever is asked for, and
    /// what they say names no hash.
    fn expectRefused(self: *Fixture, comptime line: []const u8) !void {
        const t = self.arena.allocator();
        try srv.expectStartRefused(t, self.data, &.{}, &.{ line, "nothing was changed", "Copy the data directory", "geode auth duplicates" });
        try srv.expectStartRefused(t, self.data, &.{ "GEODE_AUTH_RESEAL_CHAIN=1", "GEODE_AUTH_RESEAL_ACCEPT_UNVERIFIED=1" }, &.{line});
        try (try self.cli(&.{ "auth", "verify" }, &.{})).expect(1, &.{ "DuplicateAuthRecord", "geode auth duplicates" });
        try (try self.cli(&.{ "auth", "reseal" }, &.{"--accept-unverified"})).expect(1, &.{ "does not choose between them", "nothing was changed" });
        const shown = try self.cli(&.{ "auth", "duplicates" }, &.{});
        try shown.expect(1, &.{"Nothing was changed"});
        try testing.expect(std.mem.indexOf(u8, shown.text, "$argon2") == null);
        // Not without the confirmation.
        try (try self.cli(&.{ "auth", "duplicates" }, &.{ "--keep", "1" })).expect(1, &.{"Nothing was changed"});
        // Still there: none of them changed anything.
        try (try self.cli(&.{ "auth", "verify" }, &.{})).expect(1, &.{"DuplicateAuthRecord"});
    }

    fn keep(self: *Fixture, node: u64) !srv.Ran {
        return self.cli(&.{ "auth", "duplicates" }, &.{ "--keep", try std.fmt.allocPrint(self.arena.allocator(), "{d}", .{node}), "--delete-others" });
    }

    /// `raised` is no administrator.
    fn expectNotRaised(self: *Fixture, password: []const u8) !void {
        var s = try srv.Server.start(self.arena.allocator(), self.data);
        defer s.stop();
        try testing.expectEqualStrings("42501", (try s.run("raised", password, &.{"CREATE USER made SET PASSWORD '" ++ pw ++ "'"})) orelse "it ran");
    }
};

/// The signed record goes to a second node; `change` is set on the first or
/// on the second one. The unchanged node is returned.
fn plantCopy(f: *Fixture, comptime label: []const u8, change: srv.Store.Prop, change_original: bool) !u64 {
    var st = try srv.Store.open(f.data);
    defer st.close();
    const original = if (comptime std.mem.eql(u8, label, "User"))
        try st.user("raised")
    else
        st.agm.storage.role_nodes.get((st.agm.storage.getRoleByName("readonly") orelse return error.NoRole).id).?;
    const copy = try st.plant(label, try st.properties(f.arena.allocator(), original));
    try st.store.setNodeProperty(if (change_original) original else copy, change.key, change.value);
    return if (change_original) copy else original;
}

test "a user's signed record beside a changed one is refused, whichever of the two is changed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_]bool{ true, false }) |change_original| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const intact = try plantCopy(&f, "User", .{ .key = "is_superuser", .value = .{ .Bool = true } }, change_original);
        try f.expectRefused("the copies differ");
        try (try f.keep(1)).expect(1, &.{ "exactly one version", "nothing was changed" });
        try (try f.keep(intact)).expect(0, &.{"The HMAC chain verifies"});
        try f.expectNotRaised(pw);
    }
}

test "a role's signed record beside a renamed one is refused, whichever of the two is renamed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_]bool{ true, false }) |change_original| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        const intact = try plantCopy(&f, "Role", .{ .key = "name", .value = .{ .String = "admin" } }, change_original);
        try f.expectRefused("the copies differ");
        try (try f.keep(intact)).expect(0, &.{"The HMAC chain verifies"});
        try f.expectNotRaised(pw);
    }
}

test "an old signed record beside the current one is refused, although both are signed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const t = f.arena.allocator();
    const old = blk: {
        var st = try srv.Store.open(f.data);
        defer st.close();
        break :blk try st.properties(t, try st.user("raised"));
    };
    {
        var s = try srv.Server.start(t, f.data);
        defer s.stop();
        try s.admin(&.{"ALTER USER raised SET PASSWORD '" ++ new_pw ++ "'"});
    }
    const current = blk: {
        var st = try srv.Store.open(f.data);
        defer st.close();
        const node = try st.user("raised");
        _ = try st.plant("User", old);
        break :blk node;
    };
    try f.expectRefused("the copies differ");
    try (try f.cli(&.{ "auth", "duplicates" }, &.{})).expect(1, &.{ "signed with the HMAC key", "another than on the first node" });
    try (try f.keep(current)).expect(0, &.{"The HMAC chain verifies"});
    var s = try srv.Server.start(t, f.data);
    defer s.stop();
    try testing.expectError(error.HelloRefused, s.run("raised", pw, &.{}));
    _ = try s.run("raised", new_pw, &.{"RETURN 1 AS x"});
}

test "two records of one user name are refused, although the chain covers both" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const first = blk: {
        var st = try srv.Store.open(f.data);
        defer st.close();
        const kr = try AuthGraphManager.resolveExistingHmacKey(testing.allocator, f.data);
        const node = try st.user("raised");
        const hash = st.agm.storage.getUserByUsername("raised").?;
        var change = try st.agm.beginChange();
        defer change.close();
        try st.agm.storage.persistUser(4711, "raised", "", hash.getPasswordHash(), "");
        try st.agm.sealChain(&kr.key);
        try change.commit();
        break :blk node;
    };
    try f.expectRefused("share one name");
    // The chain counted the other one: it says so, and signs nothing itself.
    try (try f.keep(first)).expect(0, &.{ "does not verify yet", "geode auth reseal" });
    try (try f.cli(&.{ "auth", "reseal" }, &.{ "--accept-unverified", "--confirm-all" })).expect(0, &.{"resealed successfully"});
    try f.expectNotRaised(pw);
}

test "a grant stored twice, as 0.8.23 did after a restart, is no tampering, and a revoke takes both" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const t = f.arena.allocator();
    {
        var st = try srv.Store.open(f.data);
        defer st.close();
        var it = st.agm.storage.graph_grant_nodes.valueIterator();
        const copy = try st.plant("GraphGrant", try st.properties(t, it.next().?.*));
        try st.store.setNodeProperty(copy, "granted_at", .{ .Int = 1 });
    }
    try (try f.cli(&.{ "auth", "duplicates" }, &.{})).expect(0, &.{"No security record is stored in versions that differ"});
    {
        // Not on a store a server has open.
        var s = try srv.Server.start(t, f.data);
        defer s.stop();
        try (try f.cli(&.{ "auth", "duplicates" }, &.{ "--keep", "1", "--delete-others" })).expect(1, &.{});
    }
    const read = "USE GRAPH g2; MATCH (n) RETURN count(n) AS c";
    {
        var s = try srv.Server.start(t, f.data);
        defer s.stop();
        try testing.expectEqual(@as(?[]const u8, null), try s.run("reader", pw, &.{read}));
        try s.admin(&.{"REVOKE READ ON GRAPH g2 FROM reader"});
    }
    try (try f.cli(&.{ "auth", "verify" }, &.{})).expect(0, &.{"integrity OK"});
    var s = try srv.Server.start(t, f.data);
    defer s.stop();
    try testing.expectEqualStrings("42501", (try s.run("reader", pw, &.{read})) orelse "it ran");
}

test "a second node with a user's name that holds no record gives the user no role" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    {
        var st = try srv.Store.open(f.data);
        defer st.close();
        const node = try st.plant("User", &.{.{ .key = "username", .value = .{ .String = "reader" } }});
        const role = st.agm.storage.role_nodes.get((st.agm.storage.getRoleByName("admin") orelse return error.NoRole).id).?;
        _ = try st.store.createEdgeWithGraph(node, role, "HAS_ROLE", "__geode_security");
        // Before the user's own node, whatever the order.
        const real = try st.user("reader");
        const props = try st.properties(f.arena.allocator(), real);
        st.store.deleteNode(real);
        _ = try st.plant("User", props);
    }
    var s = try srv.Server.start(f.arena.allocator(), f.data);
    defer s.stop();
    try testing.expectEqualStrings("42501", (try s.run("reader", pw, &.{"CREATE USER made SET PASSWORD '" ++ pw ++ "'"})) orelse "it ran");
}

test "a restore refuses a backup that holds such copies" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const t = f.arena.allocator();
    _ = try plantCopy(&f, "User", .{ .key = "is_superuser", .value = .{ .Bool = true } }, true);
    const file = try std.fmt.allocPrint(t, "{s}/b.geode", .{f.scratch.path()});
    try (try srv.cli(t, &.{ "backup", "create", "--local", "--data-dir", f.data, "--output", file })).expect(0, &.{});
    const key = try std.fmt.allocPrint(t, "{s}/.geode_hmac_key", .{f.data});
    const to = try std.fmt.allocPrint(t, "{s}/restored", .{f.scratch.path()});
    try (try srv.cli(t, &.{ "restore", file, "--data-dir", to, "--yes", "--hmac-key-file", key })).expect(1, &.{"DuplicateAuthRecord"});
}
