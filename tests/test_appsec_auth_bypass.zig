// Ways past a login, a revoked login or a role, each of which worked:
//
//   - CANCEL needed no login and reached any client's stream, and a stream
//     cancelled once failed every later statement;
//   - a dropped user's open session was valid again once the name was
//     re-created, and the grants of a dropped user went to the next new user
//     after a restart;
//   - a HELLO refused after its password was checked left the session with the
//     new identity;
//   - a pending password reset did not stop BACKUP;
//   - ALTER USER ... SET PASSWORD cut the password at a doubled quote;
//   - audit.* procedures ran for any user;
//   - a role that does not exist was stored as `user`.
//
// A real `geode serve` over QUIC, and gRPC for the password statement (Debug
// builds only: a release server serves no plaintext gRPC).
//
// CANARY: REQ=REQ-APPSEC-AUTH-BYPASS; FEATURE="AppSecFuzz"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_appsec_auth_bypass.zig; OWNER=security; UPDATED=2026-12-22
const std = @import("std");
const builtin = @import("builtin");
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");
const Session = @import("appsec_session.zig").Session;

const testing = std.testing;
const gpa = testing.allocator;
const password = "Bypass Passphrase 2026";

fn start(addr: []const u8, grpc: []const u8, data_dir: []const u8, env: []const []const u8) !util.ServerHandle {
    var server = try util.spawnServer(gpa, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--listen-grpc", grpc, "--data-dir", data_dir, "--lsp-port=0" }, env);
    errdefer server.deinit();
    try util.waitForServerReady(gpa, addr, 120_000);
    return server;
}

fn expectLogin(addr: []const u8, who: []const u8, pw: []const u8, graph: ?[]const u8, want: bool, failures: *usize) !void {
    var client = try util.QuicProtoClient.connectWithHandshakeTimeout(gpa, addr, 60);
    defer client.deinit();
    var h = try client.helloWithGraph(gpa, who, pw, graph);
    defer h.deinit(gpa);
    if (h.success == want) return;
    std.debug.print("{s} on {s}: login {s}\n", .{ who, graph orelse "the default graph", if (want) h.error_message else "succeeded" });
    failures.* += 1;
}

test "appsec: a login, its end and its role hold" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var dir = try scratch.ScratchDir.create("appsec-auth");
    defer dir.remove();
    const data_dir = try std.fs.path.join(gpa, &.{ dir.path(), "data" });
    defer gpa.free(data_dir);
    try std.Io.Dir.cwd().createDirPath(testing.io, data_dir);
    const addr = try util.formatAddr(gpa, try util.getRandomPort());
    defer gpa.free(addr);
    const grpc = try util.formatAddr(gpa, try util.getRandomTcpPort());
    defer gpa.free(grpc);

    var failures: usize = 0;
    {
        var server = try start(addr, grpc, data_dir, util.TestEnv.grpcPlaintext());
        defer _ = server.stopGracefully(60_000);
        var admin = try Session.open(addr, util.defaultUsername(), util.defaultPassword(), null, &failures);
        defer admin.close();
        for ([_][]const u8{
            "CREATE USER ro SET PASSWORD '" ++ password ++ "' ROLE readonly",
            "CREATE USER mallory SET PASSWORD '" ++ password ++ "' ROLE readwrite",
            "CREATE USER heir SET PASSWORD '" ++ password ++ "'",
            "CREATE USER quote SET PASSWORD '" ++ password ++ "' ROLE readonly",
            "CREATE USER quoteg SET PASSWORD '" ++ password ++ "' ROLE readonly",
            "CREATE GRAPH priv",
            "GRANT READ ON GRAPH priv TO heir",
            "CREATE (:D {v: 1})",
        }) |q| try admin.does(q);

        // CANCEL from a client that has not logged in, and from another user.
        {
            var victim = try Session.open(addr, "ro", password, null, &failures);
            defer victim.close();
            var stranger = try util.QuicProtoClient.connectWithHandshakeTimeout(gpa, addr, 60);
            defer stranger.deinit();
            var other = try Session.open(addr, "mallory", password, null, &failures);
            defer other.close();
            for ([_]u64{ 0, 4, 8 }) |id| {
                try stranger.writeMessage(.{ .cancel = .{ .stream_id = id } });
                try other.client.writeMessage(.{ .cancel = .{ .stream_id = id } });
            }
            testing.io.sleep(.fromMilliseconds(500), .awake) catch {};
            for (0..3) |_| try victim.is("MATCH (d:D) RETURN count(d) AS n", "1;");
        }

        // A session outlives neither its user nor the user's name.
        {
            var old = try Session.open(addr, "mallory", password, null, &failures);
            defer old.close();
            try old.is("RETURN 1 AS n", "1;");
            try admin.does("DROP USER mallory");
            try old.is("RETURN 1 AS n", "!28000");
            try admin.does("CREATE USER mallory SET PASSWORD 'Another " ++ password ++ "' ROLE admin");
            try old.is("RETURN 1 AS n", "!28000");
        }

        // A HELLO refused after the password check leaves no login behind.
        {
            var s = try Session.open(addr, "ro", password, null, &failures);
            defer s.close();
            var h = try s.client.helloWithGraph(gpa, "quote", password, "priv");
            defer h.deinit(gpa);
            try testing.expect(!h.success);
            // The client logs in as the admin when it holds no session id.
            if (s.client.session_id.len == 0) s.client.session_id = try gpa.dupe(u8, "none");
            try s.is("RETURN 1 AS n", "!28000");
        }

        // The password is the whole literal.
        {
            const change = "SET PASSWORD 'Quoted '' Passphrase 2026'";
            var s = try Session.open(addr, "quote", password, null, &failures);
            defer s.close();
            try s.does("ALTER USER quote " ++ change);
            // A release server refuses the plaintext gRPC client.
            if (util.grpc_plaintext_served) {
                var g = try util.GrpcProtoClient.connect(gpa, grpc);
                defer g.deinit();
                var h = try g.hello(gpa, "quoteg", password);
                defer h.deinit(gpa);
                try testing.expect(h.success);
                var r = try g.executeAndCollect(gpa, "ALTER USER quoteg " ++ change, util.emptyParams(), 10);
                defer r.deinit(gpa);
            }
            const changed: []const []const u8 = if (util.grpc_plaintext_served) &.{ "quote", "quoteg" } else &.{"quote"};
            for (changed) |who| {
                try expectLogin(addr, who, "Quoted ' Passphrase 2026", null, true, &failures);
                try expectLogin(addr, who, "Quoted ", null, false, &failures);
            }
        }

        // Admin procedures, and roles that are not.
        {
            var s = try Session.open(addr, "ro", password, null, &failures);
            defer s.close();
            try s.is("CALL audit.get_merkle_digests()", "!42501");
            try s.is("CALL audit.cleanup_log_files()", "!42501");
            try admin.is("CALL geode.auth.user_create('nobody', '" ++ password ++ "', '', 'superadmin')", "!22023");
            try expectLogin(addr, "nobody", password, null, false, &failures);
        }

        // A grant ends with its user, whoever comes next.
        try expectLogin(addr, "heir", password, "priv", true, &failures);
        try admin.does("DROP USER heir");
    }
    {
        var server = try start(addr, grpc, data_dir, util.TestEnv.grpcPlaintext());
        defer server.deinit();
        var admin = try Session.open(addr, util.defaultUsername(), util.defaultPassword(), null, &failures);
        defer admin.close();
        for ([_][]const u8{ "successor", "heir" }) |who| {
            var q: [160]u8 = undefined;
            try admin.does(try std.fmt.bufPrint(&q, "CREATE USER {s} SET PASSWORD '" ++ password ++ "'", .{who}));
            try expectLogin(addr, who, password, null, true, &failures);
            try expectLogin(addr, who, password, "priv", false, &failures);
        }
    }

    // An admin who must first set a password can do that and nothing else.
    {
        const fresh = try std.fs.path.join(gpa, &.{ dir.path(), "reset" });
        defer gpa.free(fresh);
        try std.Io.Dir.cwd().createDirPath(testing.io, fresh);
        var server = try start(addr, grpc, fresh, &.{"GEODE_ADMIN_PASSWORD=short"});
        defer server.deinit();
        var s = try Session.open(addr, util.defaultUsername(), "short", null, &failures);
        defer s.close();
        var b = try s.client.backup(gpa, "full", false);
        defer b.deinit(gpa);
        if (b.success) {
            std.debug.print("BACKUP ran before the password reset\n", .{});
            failures += 1;
        }
        try s.is("RETURN 1 AS n", "!08P01");
        try s.does("ALTER USER geode SET PASSWORD '" ++ password ++ "'");
        try expectLogin(addr, util.defaultUsername(), password, null, true, &failures);
    }
    try testing.expectEqual(@as(usize, 0), failures);
}
