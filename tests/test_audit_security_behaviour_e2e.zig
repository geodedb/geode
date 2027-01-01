// GAP-0977 (audit 2026-12-22): the tests of four security requirements would
// have passed with the behaviour gone. They called the pure function behind
// it, searched the source for its name, took a server that did not start for a
// pass, or read a "restart" back from the store still in memory. Here each
// requirement is seen from outside a real `geode serve`:
//
//   3   before a login every message but HELLO, PING and CANCEL is refused, by
//       the connection's one gate (new kinds of message included);
//   4   a forwarded identity (ExecuteRequest field 4) counts on a connection
//       logged in with the cluster token, and on no other;
//   7   --insecure-allow-all does not start in production without the override;
//   13  ALTER POLICY (disable, rename) survives SIGKILL and a restart.
//
// Row 48 is tests/test_audit_cluster_token_rotation.zig.
//
// CANARY: REQ=REQ-AUDIT-GAP0977-SECURITY-E2E; FEATURE="SecurityRequirements"; ASPECT=BehaviourFromOutside; STATUS=TESTED; TEST=tests/test_audit_security_behaviour_e2e.zig; OWNER=security; UPDATED=2026-12-23
const std = @import("std");
const builtin = @import("builtin");
const geode = @import("geode");
const schema = @import("schema");
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");
const fixture = @import("audit_fle_server_fixture.zig");

const testing = std.testing;
const a = testing.allocator;
const Server = fixture.Server;
const ok = fixture.quicOk;
const refused = fixture.quicRefused;
const envelope = geode.distributed.principal_envelope;

const nobody = "e2enobody";
const nobody_password = "Nobody E2e Passphrase 1";
/// What a `readonly` user may not do without a policy.
const change = "CREATE (:E2e {k: 2})";

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const Dir = struct {
    root: scratch.ScratchDir,
    data: []u8,

    fn create(name: []const u8) !Dir {
        var root = try scratch.ScratchDir.create(name);
        errdefer root.remove();
        return .{ .data = try std.fs.path.join(a, &.{ root.path(), "data" }), .root = root };
    }

    fn remove(self: *Dir) void {
        a.free(self.data);
        self.root.remove();
    }
};

fn adminOf(server: *Server) !util.QuicProtoClient {
    return server.as(util.defaultUsername(), util.defaultPassword());
}

/// The code of the error `msg` is answered with, or the kind of the answer.
fn answerTo(c: *util.QuicProtoClient, msg: schema.QuicClientMessage, buf: []u8) ![]const u8 {
    try c.writeMessage(msg);
    var packet = try c.readPacket(a, 15_000);
    defer packet.deinit(a);
    const reply = packet.quic orelse return error.EmptyAnswer;
    const text = switch (reply) {
        .execute => |r| if (r.payload) |p| switch (p) {
            .@"error" => |e| e.code,
            else => @tagName(p),
        } else "no payload",
        else => @tagName(reply),
    };
    return std.fmt.bufPrint(buf, "{s}", .{text});
}

test "GAP-0977 row 3: before a login every message but HELLO, PING and CANCEL is refused with 28000" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir = try Dir.create("gap0977-preauth");
    defer dir.remove();
    var server = try Server.startWith(dir.data, &.{"GEODE_CDC_ENABLE=1"});
    defer server.stop();
    var open: usize = 0;
    inline for (std.meta.fields(schema.QuicClientMessage)) |f| {
        if (comptime std.mem.eql(u8, f.name, "hello") or std.mem.eql(u8, f.name, "ping") or std.mem.eql(u8, f.name, "cancel")) continue;
        var body: f.type = undefined;
        inline for (std.meta.fields(f.type)) |m| {
            @field(body, m.name) = m.defaultValue() orelse switch (m.type) {
                []const u8 => "x",
                bool => false,
                else => switch (@typeInfo(m.type)) {
                    .int, .float => 0,
                    else => m.type.empty,
                },
            };
        }
        if (comptime std.mem.eql(u8, f.name, "execute")) body.query = "RETURN 1 AS x";
        if (comptime std.mem.eql(u8, f.name, "cdc_ctrl")) body.action = "RESET_GUARDRAILS";
        var c = try util.QuicProtoClient.connect(a, server.addr);
        defer c.deinit();
        var buf: [64]u8 = undefined;
        const got = try answerTo(&c, @unionInit(schema.QuicClientMessage, f.name, body), &buf);
        if (!std.mem.eql(u8, got, "28000")) {
            std.debug.print("{s} before a login: answered {s}\n", .{ f.name, got });
            open += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), open);
    // The gate lets a login through, and what follows it.
    var c = try adminOf(&server);
    defer c.deinit();
    try ok(&c, "RETURN 1 AS x");
}

/// `change` as `user`, forwarded with `roles`.
fn forwarded(c: *util.QuicProtoClient, user: []const u8, roles: []const []const u8, buf: []u8) ![]const u8 {
    const bytes = try envelope.serialize(a, .{
        .user_id = null,
        .username = user,
        .roles = roles,
        .custom_roles = &.{},
        .tenant_id = null,
        .active_graph = null,
        .auth_version = 0,
        .policy_version = 0,
        .source = .distributed_coordinator,
    });
    defer a.free(bytes);
    return answerTo(c, .{ .execute = .{
        .session_id = c.session_id,
        .query = change,
        .params = .empty,
        .principal_envelope_bytes = bytes,
    } }, buf);
}

fn answered(got: []const u8) !void {
    if (std.mem.eql(u8, got, "schema") or std.mem.eql(u8, got, "page")) return;
    std.debug.print("answered {s}\n", .{got});
    return error.NotAnswered;
}

test "GAP-0977 row 4: a forwarded identity counts only on a connection logged in with the cluster token" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir = try Dir.create("gap0977-envelope");
    defer dir.remove();
    var buf: [64]u8 = undefined;
    {
        var server = try Server.start(dir.data);
        defer server.stop();
        var admin = try adminOf(&server);
        defer admin.deinit();
        try ok(&admin, "CREATE (:E2e {k: 1})");
        try ok(&admin, "CREATE USER " ++ nobody ++ " SET PASSWORD '" ++ nobody_password ++ "' ROLE readonly");
        var c = try server.as(nobody, nobody_password);
        defer c.deinit();
        try refused(&c, change, "42501");
        // It says it is the administrator.
        try testing.expectEqualStrings("42501", try forwarded(&c, util.defaultUsername(), &.{"Admin"}, &buf));
        // Nor does a user's identity go down to what it forwards.
        try answered(try forwarded(&admin, nobody, &.{"ReadOnly"}, &buf));
        // The federation name needs the cluster's token, and there is none.
        try testing.expectError(error.HelloRefused, server.as("geode-cluster", nobody_password));
        try testing.expectError(error.HelloRefused, server.as("geode-cluster", ""));
    }
    const token = "gap0977-cluster-token-0123456789abcdef";
    var server = try Server.startCluster(dir.data, &.{"GEODE_CLUSTER_TOKEN=" ++ token});
    defer server.stop();
    try testing.expectError(error.HelloRefused, server.as("geode-cluster", "gap0977-another-token-0123456789abc"));
    var peer = try server.as("geode-cluster", token);
    defer peer.deinit();
    // The node is its cluster's leader before the peer asks.
    var admin = try adminOf(&server);
    defer admin.deinit();
    try fixture.firstClusterWrite(&admin, change);
    // The identity it forwards decides.
    try testing.expectEqualStrings("42501", try forwarded(&peer, nobody, &.{"ReadOnly"}, &buf));
    try answered(try forwarded(&peer, util.defaultUsername(), &.{"Admin"}, &buf));
}

test "GAP-0977 row 7: geode serve --insecure-allow-all does not start in production without the override" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const flag = "--insecure-allow-all";
    const production = "GEODE_ENV=production";
    const override = "GEODE_INSECURE_ALLOW_ALL_I_UNDERSTAND=1";
    const Case = struct { flag: bool, env: []const []const u8, starts: bool };
    for ([_]Case{
        .{ .flag = true, .env = &.{production}, .starts = false },
        .{ .flag = true, .env = &.{ production, override }, .starts = true },
        .{ .flag = false, .env = &.{production}, .starts = true },
    }) |case| {
        var dir = try Dir.create("gap0977-insecure");
        defer dir.remove();
        const addr = try util.formatAddr(a, try util.getRandomPort());
        defer a.free(addr);
        const args = [_][]const u8{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", dir.data, flag };
        var handle = try util.spawnServer(a, args[0 .. args.len - @intFromBool(!case.flag)], case.env);
        defer handle.deinit();
        if (case.starts) {
            util.waitForServerReady(a, addr, 60_000) catch |err| {
                const tail = try handle.readLogTail(a, 2000);
                defer a.free(tail);
                std.debug.print("{any}: {s}\n{s}\n", .{ case, @errorName(err), tail });
                return err;
            };
            continue;
        }
        var waited: usize = 0;
        while (util.processAlive(handle.child.id.?)) : (waited += 1) {
            if (waited == 600) return error.StartedInProduction;
            io().sleep(.fromMilliseconds(50), .awake) catch {};
        }
        const tail = try handle.readLogTail(a, 8000);
        defer a.free(tail);
        // It ended for this reason, not another.
        if (std.mem.indexOf(u8, tail, "refusing to start") == null or std.mem.indexOf(u8, tail, flag) == null) {
            std.debug.print("{s}\n", .{tail});
            return error.WrongReason;
        }
        const term = try handle.child.wait(handle.threaded.io());
        try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, term);
    }
}

fn policyRow(c: *util.QuicProtoClient, name: []const u8) !?bool {
    var r = try c.executeAndCollect(a, "SHOW POLICIES", util.emptyParams(), 100);
    defer r.deinit(a);
    if (r.error_code) |code| {
        std.debug.print("SHOW POLICIES: {s} {?s}\n", .{ code, r.error_message });
        return error.UnexpectedStatus;
    }
    for (r.rows) |row| if (std.mem.eql(u8, row[0].string, name)) return row[3].bool;
    return null;
}

test "GAP-0977 row 13: ALTER POLICY survives SIGKILL and a restart" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir = try Dir.create("gap0977-policy");
    defer dir.remove();
    {
        var server = try Server.start(dir.data);
        defer server.stop(); // SIGKILL
        var admin = try adminOf(&server);
        defer admin.deinit();
        try ok(&admin, "CREATE (:E2e {k: 1})");
        try ok(&admin, "CREATE USER " ++ nobody ++ " SET PASSWORD '" ++ nobody_password ++ "' ROLE readonly");
        try ok(&admin, "CREATE POLICY e2e_write ON GRAPH * FOR WRITE");
        try ok(&admin, "CREATE POLICY e2e_old ON GRAPH e2e_other FOR READ");
        var c = try server.as(nobody, nobody_password);
        defer c.deinit();
        try ok(&c, change);
        try ok(&admin, "ALTER POLICY e2e_write SET ENABLED false");
        try ok(&admin, "ALTER POLICY e2e_old RENAME TO e2e_new");
        try refused(&c, change, "42501");
    }
    {
        var server = try Server.start(dir.data);
        defer server.stop();
        var admin = try adminOf(&server);
        defer admin.deinit();
        var c = try server.as(nobody, nobody_password);
        defer c.deinit();
        try refused(&c, change, "42501");
        try testing.expectEqual(@as(?bool, false), try policyRow(&admin, "e2e_write"));
        try testing.expectEqual(@as(?bool, true), try policyRow(&admin, "e2e_new"));
        try testing.expectEqual(@as(?bool, null), try policyRow(&admin, "e2e_old"));
        try ok(&admin, "ALTER POLICY e2e_write SET ENABLED true");
    }
    var server = try Server.start(dir.data);
    defer server.stop();
    var c = try server.as(nobody, nobody_password);
    defer c.deinit();
    try ok(&c, change);
}
