// Audit 2026-12-22, SEC-WC: a user made under a dropped user's name is another
// user, in the same server run too.
//
// CREATE USER x ROLE readwrite, a write by x, DROP USER x, CREATE USER x ROLE
// readonly: x could still write until the restart, although SHOW USERS said
// `readonly` (0.8.23, 0.8.27). Decisions were kept under the name and the
// auth_version, and that starts again with each user. A session of the first
// x was good again under the same pair, and x's attributes stayed.
//
// CANARY: REQ=REQ-AUDIT-SECWC-REUSED-NAME; FEATURE="GQL Auth DDL Persistence"; ASPECT=ReusedNameOwnRights; STATUS=TESTED; TEST=tests/test_audit_reused_user_name.zig; OWNER=security; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const util = @import("proto_test_util.zig");
const test_scratch = @import("test_scratch.zig");
const srv = @import("audit_auth_server.zig");
const pw = srv.pw;

const write = "CREATE (:Written)";
const write_gc = "USE GRAPH gc; CREATE (:Written)";

fn code(c: anytype, q: []const u8, buf: *[32]u8) []const u8 {
    var r = c.executeAndCollect(testing.allocator, q, util.emptyParams(), 100) catch |err| return @errorName(err);
    defer r.deinit(testing.allocator);
    return if (r.error_code) |e| std.fmt.bufPrint(buf, "{s}", .{e}) catch "long" else "ok";
}

fn Checks(comptime Client: type) type {
    return struct {
        s: *srv.Server,
        t: std.mem.Allocator,
        transport: []const u8,
        addr: []const u8,
        wrong: usize = 0,

        const Self = @This();

        fn login(self: *Self, user: []const u8) !Client {
            var c = try Client.connect(testing.allocator, self.addr);
            errdefer c.deinit();
            var h = try c.hello(testing.allocator, user, pw);
            defer h.deinit(testing.allocator);
            if (!h.success) return error.HelloRefused;
            return c;
        }

        fn expect(self: *Self, what: []const u8, want: []const u8, got: []const u8) void {
            if (std.mem.eql(u8, want, got)) return;
            self.wrong += 1;
            std.debug.print("{s}, {s}: {s}, not {s}\n", .{ self.transport, what, got, want });
        }

        /// `query` in a new session of `user`.
        fn ask(self: *Self, what: []const u8, user: []const u8, query: []const u8, want: []const u8) !void {
            var buf: [32]u8 = undefined;
            var c = self.login(user) catch |err| switch (err) {
                error.HelloRefused => return self.expect(what, want, "HelloRefused"),
                else => return err,
            };
            defer c.deinit();
            self.expect(what, want, code(&c, query, &buf));
        }

        /// Runs `format` with the user's name, as the administrator.
        fn ddl(self: *Self, comptime format: []const u8, user: []const u8) !void {
            try self.s.admin(&.{try std.fmt.allocPrint(self.t, format, .{user})});
        }

        fn make(self: *Self, user: []const u8, role: []const u8) !void {
            try self.s.admin(&.{try std.fmt.allocPrint(self.t, "CREATE USER {s} SET PASSWORD '{s}' ROLE {s}", .{ user, pw, role })});
        }

        fn name(self: *Self, what: []const u8) ![]const u8 {
            return std.fmt.allocPrint(self.t, "{s}_{s}", .{ what, self.transport });
        }

        fn run(self: *Self) !usize {
            const writer = try self.name("writer");
            try self.make(writer, "readwrite");
            try self.ask("a readwrite user writes", writer, write, "ok");
            try self.ddl("DROP USER {s}", writer);
            try self.make(writer, "readonly");
            try self.ask("readonly under a writer's name", writer, write, "42501");

            const boss = try self.name("boss");
            try self.make(boss, "admin");
            try self.ask("an administrator lists the users", boss, "SHOW USERS", "ok");
            try self.ask("an administrator makes a user", boss, try std.fmt.allocPrint(self.t, "CREATE USER by_{s} SET PASSWORD '{s}' ROLE readonly", .{ boss, pw }), "ok");
            try self.ddl("DROP USER {s}", boss);
            try self.make(boss, "readonly");
            try self.ask("SHOW USERS under an administrator's name", boss, "SHOW USERS", "42501");
            try self.ask("a write under an administrator's name", boss, write, "42501");
            try self.ask("CREATE USER under an administrator's name", boss, "CREATE USER planted SET PASSWORD '" ++ pw ++ "' ROLE admin", "42501");

            // The rights of a grant.
            const holder = try self.name("holder");
            try self.make(holder, "user");
            try self.ddl("GRANT READ ON GRAPH gc TO {s}", holder);
            try self.ddl("GRANT WRITE ON GRAPH gc TO {s}", holder);
            try self.ask("a granted write", holder, write_gc, "ok");
            try self.ddl("DROP USER {s}", holder);
            try self.make(holder, "user");
            try self.ask("a write under the name of a user with the grant", holder, write_gc, "42501");
            try self.ddl("GRANT READ ON GRAPH gc TO {s}", holder);
            try self.ask("the same with READ granted", holder, write_gc, "42501");

            // Sessions that stay open over the DROP, after the new user logged in.
            for ([_][]const u8{ "readonly", "admin" }) |role| {
                const open = try std.fmt.allocPrint(self.t, "open_{s}_{s}", .{ role, self.transport });
                try self.make(open, "admin");
                var c = try self.login(open);
                defer c.deinit();
                var buf: [32]u8 = undefined;
                self.expect("the open session before the DROP", "ok", code(&c, "SHOW USERS", &buf));
                try self.ddl("DROP USER {s}", open);
                try self.make(open, role);
                try self.ask("the new user logs in", open, "RETURN 1 AS x", "ok");
                self.expect("SHOW USERS in the dropped administrator's session", "28000", code(&c, "SHOW USERS", &buf));
            }

            // Without a DROP.
            const down = try self.name("down");
            try self.make(down, "readwrite");
            try self.ask("before SET ROLE", down, write, "ok");
            var kept = try self.login(down);
            defer kept.deinit();
            var buf: [32]u8 = undefined;
            self.expect("the open session before SET ROLE", "ok", code(&kept, write, &buf));
            try self.ddl("ALTER USER {s} SET ROLE readonly", down);
            try self.ask("after SET ROLE readonly", down, write, "42501");
            self.expect("the open session after SET ROLE", "28000", code(&kept, write, &buf));
            try self.ddl("CALL geode.auth.user_disable('{s}')", down);
            try self.ask("disabled", down, write, "HelloRefused");
            try self.ddl("CALL geode.auth.user_enable('{s}')", down);
            try self.ask("enabled again", down, write, "42501");

            // What a policy compares against.
            const marked = try self.name("marked");
            try self.make(marked, "readonly");
            try self.ddl("CALL geode.auth.user_set_attribute('{s}', 'clearance', 'top')", marked);
            try self.ddl("DROP USER {s}", marked);
            try self.make(marked, "readonly");
            const code_now = (try self.s.run(util.defaultUsername(), util.defaultPassword(), &.{try std.fmt.allocPrint(self.t, "CALL geode.auth.user_remove_attribute('{s}', 'clearance')", .{marked})})) orelse "ok";
            self.expect("the dropped user's attribute", "42002", code_now);
            // 42002 is not about the user: its own attribute can be removed.
            try self.ddl("CALL geode.auth.user_set_attribute('{s}', 'clearance', 'low')", marked);
            try self.ddl("CALL geode.auth.user_remove_attribute('{s}', 'clearance')", marked);
            return self.wrong;
        }
    };
}

test "SEC-WC: a user under a dropped user's name has its own rights only" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = arena.allocator();
    var scratch = try test_scratch.ScratchDir.create("audit-reused-name");
    defer scratch.remove();
    const data = try std.fmt.allocPrint(t, "{s}/data", .{scratch.path()});
    var wrong: usize = 0;
    {
        const grpc = try util.formatAddr(t, try util.getRandomPort());
        var s = try srv.Server.startWith(t, data, &.{ "--listen-grpc", grpc }, util.TestEnv.grpcPlaintext());
        defer s.stop();
        try s.admin(&.{"CREATE GRAPH gc"});
        var quic: Checks(util.QuicProtoClient) = .{ .s = &s, .t = t, .transport = "quic", .addr = s.quic };
        wrong += try quic.run();
        var over_grpc: Checks(util.GrpcProtoClient) = .{ .s = &s, .t = t, .transport = "grpc", .addr = grpc };
        wrong += try over_grpc.run();
    }
    var s = try srv.Server.start(t, data);
    defer s.stop();
    var after: Checks(util.QuicProtoClient) = .{ .s = &s, .t = t, .transport = "quic", .addr = s.quic };
    try after.ask("after a restart", "writer_quic", write, "42501");
    try testing.expectEqual(@as(usize, 0), wrong + after.wrong);
}
