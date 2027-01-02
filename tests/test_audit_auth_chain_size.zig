// Audit 2026-12-22, SEC-WC: the auth chain has no greatest number of records.
//
// The auth library hashes the record HMACs through a buffer of 64 KiB, 2047
// of them. The seal took that error for impossible (`catch unreachable`), so
// the change that stored the 2048th user, role, grant or policy ended the
// server.
//
// Real stores, servers and offline commands. The records are stored while the
// server is stopped and sealed once: a GRANT each would seal them all each
// time.
//
// CANARY: REQ=REQ-AUDIT-SECWC-CHAIN-SIZE; FEATURE="GQL Auth DDL Persistence"; ASPECT=ChainOfManyRecords; STATUS=TESTED; TEST=tests/test_audit_auth_chain_size.zig; OWNER=security; UPDATED=2026-12-24
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const auth_hmac = @import("auth_lib").hmac;
const test_scratch = @import("test_scratch.zig");
const srv = @import("audit_auth_server.zig");
const AuthGraphManager = @import("auth_graph_manager").AuthGraphManager;
const pw = srv.pw;
const read = "USE GRAPH g2; MATCH (n:Doc) RETURN n.level AS level";
const library_max = 2047;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    scratch: test_scratch.ScratchDir,
    data: []const u8,

    fn init(self: *Fixture) !void {
        self.arena = .init(testing.allocator);
        errdefer self.arena.deinit();
        self.scratch = try test_scratch.ScratchDir.create("audit-chain-size");
        errdefer self.scratch.remove();
        self.data = try std.fmt.allocPrint(self.arena.allocator(), "{s}/data", .{self.scratch.path()});
        var s = try self.start();
        defer s.stop();
        try s.admin(&.{ "CREATE GRAPH g2", "USE GRAPH g2; CREATE (n:Doc {level: 1})", "CREATE USER many SET PASSWORD '" ++ pw ++ "'", "GRANT READ ON GRAPH g2 TO many", "GRANT WRITE ON GRAPH g2 TO many" });
    }

    fn deinit(self: *Fixture) void {
        self.scratch.remove();
        self.arena.deinit();
    }

    fn start(self: *Fixture) !srv.Server {
        return srv.Server.start(self.arena.allocator(), self.data);
    }

    fn print(self: *Fixture, comptime format: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), format, args);
    }

    fn verify(self: *Fixture) !srv.Ran {
        return srv.cli(self.arena.allocator(), &.{ "auth", "verify", "--data-dir", self.data });
    }

    /// Records of every kind until the chain holds exactly `records`.
    fn fill(self: *Fixture, records: u64) !void {
        const key = try AuthGraphManager.resolveExistingHmacKey(testing.allocator, self.data);
        var st = try srv.Store.open(self.data);
        defer st.close();
        const many = (try st.agm.findUserIdByName("many")) orelse return error.NoUser;
        try testing.expect(st.agm.countAuthRecords() < records);
        while (st.agm.countAuthRecords() < records) {
            const n = st.agm.countAuthRecords();
            const id = 1_000_000 + n;
            const name = try self.print("filler_{d}", .{n});
            switch (n % 6) {
                0 => try st.agm.storage.persistUser(id, name, "filler@example.com", "no-login", ""),
                1 => try st.agm.storage.persistRole(id, name, "", 0, 0, false),
                2 => try st.agm.storage.persistPermission(id, name, "graph", 0, null),
                3 => try st.agm.storage.persistPolicy(.{
                    .policy_id = id,
                    .name = name,
                    .description = "",
                    .graph = "filler",
                    .table = "Filler",
                    .operation = 0,
                    .permissive = true,
                    .enabled = false,
                    .using_clause = null,
                    .check_clause = null,
                    .audit_level = 0,
                    .created_by = 0,
                    .kind = .rls,
                    .mode = .create,
                }),
                4 => _ = try st.agm.storage.persistFleRoleGrant(many, name),
                else => try st.agm.storage.persistGraphGrant(@TypeOf(st.agm.storage).graphGrantId(many, name, 0), many, name, 0),
            }
        }
        try testing.expectEqual(records, st.agm.countAuthRecords());
        try st.agm.sealChain(&key.key);
        try st.agm.verifyChain(&key.key);
    }

    /// The stored seal is what earlier versions store: the library's hash up
    /// to its limit, and HMAC-SHA256(key, sorted record HMACs || count) of
    /// any number.
    fn expectFormat(self: *Fixture) !void {
        const t = self.arena.allocator();
        const key = try AuthGraphManager.resolveExistingHmacKey(testing.allocator, self.data);
        var st = try srv.Store.open(self.data);
        defer st.close();
        var all: std.ArrayList([32]u8) = .empty;
        const s = &st.agm.storage;
        inline for (.{ &s.user_nodes, &s.role_nodes, &s.permission_nodes, &s.policy_nodes, &s.graph_grant_nodes, &s.fle_role_grant_nodes, &s.mfa_recovery_nodes, &s.mfa_attempt_nodes }) |nodes| {
            var it = nodes.valueIterator();
            while (it.next()) |node| {
                const hex = (try st.store.getNodePropertyOrError(node.*, "hmac")) orelse return error.Unsigned;
                _ = try std.fmt.hexToBytes(try all.addOne(t), hex.String);
            }
        }
        std.mem.sort([32]u8, all.items, {}, struct {
            fn less(_: void, x: [32]u8, y: [32]u8) bool {
                return std.mem.order(u8, &x, &y) == .lt;
            }
        }.less);
        var mac = std.crypto.auth.hmac.sha2.HmacSha256.init(&key.key);
        for (all.items) |*one| mac.update(one);
        var count: [8]u8 = undefined;
        std.mem.writeInt(u64, &count, all.items.len, .little);
        mac.update(&count);
        var expected: [32]u8 = undefined;
        mac.final(&expected);
        const root = (try s.loadChainRoot()) orelse return error.NoSeal;
        const stored = root.chain_hash[0..root.chain_hash_len];
        try testing.expectEqual(@as(u64, all.items.len), root.record_count);
        try testing.expectEqualStrings(&auth_hmac.hmacToHex(&expected), stored);
        if (all.items.len <= library_max) {
            const old = try auth_hmac.computeChainHash(&key.key, all.items, all.items.len);
            try testing.expectEqualStrings(&auth_hmac.hmacToHex(&old), stored);
        } else try testing.expectError(error.SerializeOverflow, auth_hmac.computeChainHash(&key.key, all.items, all.items.len));
    }
};

test "a server goes on with more records than the library's buffer holds" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    for ([_]u64{ 2046, 2047, 2048, 5000 }) |records| {
        errdefer std.debug.print("at {d} records\n", .{records});
        try f.fill(records);
        try f.expectFormat();
        const user = try f.print("extra_{d}", .{records});
        {
            // The start verifies the chain; three records more.
            var s = try f.start();
            defer s.stop();
            try s.admin(&.{
                try f.print("CREATE USER {s} SET PASSWORD '" ++ pw ++ "'", .{user}),
                try f.print("GRANT READ ON GRAPH g2 TO {s}", .{user}),
                try f.print("GRANT WRITE ON GRAPH g2 TO {s}", .{user}),
            });
            try testing.expectEqual(@as(usize, 1), try s.rows(user, pw, read));
        }
        try f.expectFormat();
        {
            var s = try f.start();
            defer s.stop();
            try testing.expectEqual(@as(usize, 1), try s.rows(user, pw, read));
            try s.admin(&.{
                try f.print("REVOKE WRITE ON GRAPH g2 FROM {s}", .{user}),
                try f.print("REVOKE READ ON GRAPH g2 FROM {s}", .{user}),
            });
            try testing.expectEqualStrings("42501", (try s.run(user, pw, &.{read})) orelse "it ran");
            try s.admin(&.{try f.print("DROP USER {s}", .{user})});
            try testing.expectError(error.HelloRefused, s.run(user, pw, &.{"RETURN 1 AS x"}));
        }
        {
            var s = try f.start();
            defer s.stop();
            try testing.expectError(error.HelloRefused, s.run(user, pw, &.{"RETURN 1 AS x"}));
            try testing.expectEqual(@as(usize, 1), try s.rows("many", pw, read));
        }
        try (try f.verify()).expect(0, &.{});
        // An offline change seals the whole chain too.
        const t = f.arena.allocator();
        try (try srv.cli(t, &.{ "user", "disable", "many", "--data-dir", f.data })).expect(0, &.{});
        try (try srv.cli(t, &.{ "user", "enable", "many", "--data-dir", f.data })).expect(0, &.{});
        try (try f.verify()).expect(0, &.{});
        try f.expectFormat();
    }
    // The check still finds one changed record among them.
    {
        var st = try srv.Store.open(f.data);
        defer st.close();
        try st.store.setNodeProperty(try st.user("many"), "is_superuser", .{ .Bool = true });
    }
    try (try f.verify()).expect(1, &.{});
    try srv.expectStartRefused(f.arena.allocator(), f.data, &.{}, &.{});
}

test "a stored text longer than any writer stores is a verdict, not a crash" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const t = f.arena.allocator();
    const long = try t.alloc(u8, 70_000);
    @memset(long, 'g');
    {
        var st = try srv.Store.open(f.data);
        defer st.close();
        var it = st.agm.storage.graph_grant_nodes.valueIterator();
        try st.store.setNodeProperty(it.next().?.*, "graph_name", .{ .String = long });
    }
    const ran = try f.verify();
    if (ran.code == null) return error.VerifyCrashed;
    try ran.expect(1, &.{"AuthRecordTooLong"});
    try srv.expectStartRefused(t, f.data, &.{}, &.{"AuthRecordTooLong"});
}

test "a store that 0.8.27 left at its 2048th record is brought up, the record shown first" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const t = f.arena.allocator();
    try f.fill(library_max - 1);
    {
        var s = try f.start();
        defer s.stop();
        try s.admin(&.{"GRANT READ ON GRAPH acknowledged TO many"});
    }
    const before = try srv.cli(t, &.{ "user", "permissions", "many", "--data-dir", f.data });
    try before.expect(0, &.{"acknowledged: READ"});
    // What 0.8.27 did before its seal ended the server: the grant is stored.
    {
        var st = try srv.Store.open(f.data);
        defer st.close();
        const many = (try st.agm.findUserIdByName("many")) orelse return error.NoUser;
        try testing.expectEqual(@as(u64, library_max), st.agm.countAuthRecords());
        try st.agm.storage.persistGraphGrant(@TypeOf(st.agm.storage).graphGrantId(many, "unanswered", 1), many, "unanswered", 1);
    }
    try srv.expectStartRefused(t, f.data, &.{}, &.{"AuthChainTampered"});
    // It names the record and signs nothing.
    const listed = try srv.cli(t, &.{ "auth", "reseal", "--data-dir", f.data });
    try listed.expect(1, &.{ "unanswered", "2048", "Nothing was changed" });
    const unsigned = listed.text[0 .. std.mem.indexOf(u8, listed.text, "What a reseal signs") orelse return error.NoList];
    if (std.mem.indexOf(u8, unsigned, "WRITE for user many on graph unanswered") == null) {
        std.debug.print("the finding does not name the grant:\n{s}\n", .{unsigned});
        return error.RecordNotNamed;
    }
    try testing.expect(std.mem.indexOf(u8, unsigned, "acknowledged") == null);
    try srv.expectStartRefused(t, f.data, &.{}, &.{"AuthChainTampered"});

    try (try srv.cli(t, &.{ "auth", "reseal", "--accept-unverified", "--data-dir", f.data })).expect(0, &.{ "unanswered", "resealed successfully (2048 records)" });
    const after = try srv.cli(t, &.{ "user", "permissions", "many", "--data-dir", f.data });
    var lines = std.mem.tokenizeScalar(u8, before.text, '\n');
    while (lines.next()) |line| {
        // The grants: "  <graph>: READ, WRITE".
        if (!std.mem.startsWith(u8, line, "  ")) continue;
        if (std.mem.indexOf(u8, after.text, line) == null) {
            std.debug.print("after the reseal it lacks \"{s}\"\n", .{line});
            return error.GrantLost;
        }
    }
    var s = try f.start();
    defer s.stop();
    try testing.expectEqual(@as(usize, 1), try s.rows("many", pw, read));
    // The operator takes back what nobody was told was granted.
    try s.admin(&.{ "REVOKE WRITE ON GRAPH unanswered FROM many", "GRANT READ ON GRAPH later TO many" });
}
