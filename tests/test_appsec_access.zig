// What a login may do and see, on a real `geode serve`. Each of these was so:
//
//   - `ALTER USER <self> SET PASSWORD 'a''b'` set the password to `a` when that
//     met the password policy, on QUIC and gRPC; CREATE USER and an Admin's
//     ALTER USER stored `a''b` as written;
//   - `"a""b"` kept both quotes and `"a''b"` lost one: only the quote a literal
//     is written in is doubled (ISO/IEC 39075:2024 21.1);
//   - any user could run the `audit.*` procedures, `audit.cleanup_log_files`
//     among them, and list every policy and whom it hides what from;
//   - SHOW INDEXES and db.indexes() named labels a policy hides, or that only
//     another graph or tenant has;
//   - the data directory and some files in it were readable by others.
//
// gRPC in Debug builds only: a release server serves no plaintext gRPC.
//
// CANARY: REQ=REQ-APPSEC-ACCESS; FEATURE="AppSecFuzz"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_appsec_access.zig; OWNER=security; UPDATED=2026-12-29
const std = @import("std");
const builtin = @import("builtin");
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");
const Session = @import("appsec_session.zig").Session;

const testing = std.testing;
const gpa = testing.allocator;
const password = "Access Passphrase 2026";

const Server = struct {
    dir: scratch.ScratchDir,
    data_dir: []u8,
    addr: []u8,
    grpc: []u8,
    handle: util.ServerHandle,

    fn start(name: []const u8) !Server {
        var dir = try scratch.ScratchDir.create(name);
        errdefer dir.remove();
        const data_dir = try std.fs.path.join(gpa, &.{ dir.path(), "data" });
        errdefer gpa.free(data_dir);
        const addr = try util.formatAddr(gpa, try util.getRandomPort());
        errdefer gpa.free(addr);
        const grpc = try util.formatAddr(gpa, try util.getRandomTcpPort());
        errdefer gpa.free(grpc);
        // The umask most shells have.
        const cmd = try std.fmt.allocPrint(gpa, "umask 022; exec '{s}' serve --listen {s} --listen-grpc {s} --data-dir '{s}' --lsp-port=0", .{ geode_test_bin.geode_exe, addr, grpc, data_dir });
        defer gpa.free(cmd);
        var handle = try util.spawnServer(gpa, &.{ "/bin/sh", "-c", cmd }, util.TestEnv.grpcPlaintext());
        errdefer handle.deinit();
        try util.waitForServerReady(gpa, addr, 120_000);
        return .{ .dir = dir, .data_dir = data_dir, .addr = addr, .grpc = grpc, .handle = handle };
    }

    fn stop(self: *Server) void {
        self.handle.deinit();
        gpa.free(self.grpc);
        gpa.free(self.addr);
        gpa.free(self.data_dir);
        self.dir.remove();
    }
};

fn expectLogin(addr: []const u8, who: []const u8, pw: []const u8, want: bool, failures: *usize) !void {
    var client = try util.QuicProtoClient.connectWithHandshakeTimeout(gpa, addr, 60);
    defer client.deinit();
    var h = try client.helloWithGraph(gpa, who, pw, null);
    defer h.deinit(gpa);
    if (h.success == want) return;
    std.debug.print("{s} with [{s}]: login {s}\n", .{ who, pw, if (want) h.error_message else "succeeded" });
    failures.* += 1;
}

test "appsec: a string literal is what it says, a password too" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var server = try Server.start("appsec-literal");
    defer server.stop();

    var failures: usize = 0;
    var admin = try Session.open(server.addr, util.defaultUsername(), util.defaultPassword(), null, &failures);
    defer admin.close();

    for ([_][2][]const u8{
        .{ "RETURN 'a''b' AS v", "a'b;" },
        .{ "RETURN 'a\"\"b' AS v", "a\"\"b;" },
        .{ "RETURN \"a\"\"b\" AS v", "a\"b;" },
        .{ "RETURN \"a''b\" AS v", "a''b;" },
        .{ "RETURN 'a\\'b\\\\c\\n' AS v", "a'b\\c\n;" },
        .{ "RETURN size('''''') AS v", "2;" },
        .{ "CREATE (n:Lit {v: \"a''b\"}) RETURN n.v AS v", "a''b;" },
    }) |c| try admin.is(c[0], c[1]);

    for ([_][]const u8{ "own", "owng", "dq", "comment", "other" }) |who| {
        var q: [160]u8 = undefined;
        try admin.does(try std.fmt.bufPrint(&q, "CREATE USER {s} SET PASSWORD '" ++ password ++ "' ROLE readonly", .{who}));
    }
    try admin.does("CREATE USER made SET PASSWORD 'Made '' Passphrase 2026' ROLE readonly");
    try admin.does("ALTER USER other SET PASSWORD 'Other '' Passphrase 2026'");
    const Own = struct { who: []const u8, literal: []const u8 };
    for ([_]Own{
        .{ .who = "own", .literal = "'Quoted Passphrase 2026 '' tail'" },
        .{ .who = "dq", .literal = "\"Quoted Passphrase 2026 ' tail\"" },
        .{ .who = "comment", .literal = "'Quoted Passphrase 2026 '' tail'; -- changed" },
    }) |c| {
        var s = try Session.open(server.addr, c.who, password, null, &failures);
        defer s.close();
        var q: [160]u8 = undefined;
        try s.does(try std.fmt.bufPrint(&q, "ALTER USER {s} SET PASSWORD {s}", .{ c.who, c.literal }));
    }
    if (util.grpc_plaintext_served) {
        var g = try util.GrpcProtoClient.connect(gpa, server.grpc);
        defer g.deinit();
        var h = try g.hello(gpa, "owng", password);
        defer h.deinit(gpa);
        try testing.expect(h.success);
        var r = try g.executeAndCollect(gpa, "ALTER USER owng SET PASSWORD 'Quoted Passphrase 2026 '' tail'", util.emptyParams(), 10);
        defer r.deinit(gpa);
        try testing.expectEqual(null, r.error_code);
        try expectLogin(server.addr, "owng", "Quoted Passphrase 2026 ' tail", true, &failures);
        try expectLogin(server.addr, "owng", "Quoted Passphrase 2026 ", false, &failures);
    }
    for ([_][]const u8{ "own", "dq", "comment" }) |who| try expectLogin(server.addr, who, "Quoted Passphrase 2026 ' tail", true, &failures);
    try expectLogin(server.addr, "own", "Quoted Passphrase 2026 ", false, &failures);
    try expectLogin(server.addr, "made", "Made ' Passphrase 2026", true, &failures);
    try expectLogin(server.addr, "other", "Other ' Passphrase 2026", true, &failures);

    // A statement that goes on after the literal changes nothing.
    {
        var s = try Session.open(server.addr, "own", "Quoted Passphrase 2026 ' tail", null, &failures);
        defer s.close();
        var buf: [1024]u8 = undefined;
        const got = try s.answer("ALTER USER own SET PASSWORD 'Another Passphrase 2026' 'x'", &buf);
        if (got.len == 0 or got[0] != '!') failures += 1;
        try expectLogin(server.addr, "own", "Quoted Passphrase 2026 ' tail", true, &failures);
    }
    try testing.expectEqual(0, failures);
}

test "appsec: the audit log, the policies and the hidden labels are the Admin's" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var server = try Server.start("appsec-listings");
    defer server.stop();

    var failures: usize = 0;
    var admin = try Session.open(server.addr, util.defaultUsername(), util.defaultPassword(), null, &failures);
    defer admin.close();
    for ([_][]const u8{
        "CREATE USER rw SET PASSWORD '" ++ password ++ "' ROLE readwrite",
        "CREATE USER ro SET PASSWORD '" ++ password ++ "' ROLE readonly",
        "CREATE GRAPH priv",
        "CREATE (:Pub {k: 'p'})-[:OWNS]->(:Secret {k: 's'})",
        "CREATE (:Pub {k: 'p'})-[:KNOWS]->(:Pub {k: 'q'})",
        "CREATE INDEX by_key FOR (n:Pub) ON (n.k)",
        "CREATE INDEX covert FOR (n:Secret) ON (n.k)",
        "CREATE INDEX unused FOR (n:Later) ON (n.k)",
        "CALL geode.rls.add_deny_policy('default', 'Secret', 'rw')",
    }) |q| try admin.does(q);

    const listings = [_][]const u8{ "SHOW POLICIES", "CALL geode.auth.policy_list()", "CALL geode.rls.list_deny_policies()", "CALL geode.rls.policy_count()" };
    const audit = [_][]const u8{ "CALL audit.get_merkle_digests()", "CALL audit.cleanup_log_files()", "CALL audit.cleanup_test_artifacts()", "CALL audit.test_file_output()", "CALL audit.configure_rotation()" };
    for ([_][]const u8{ "rw", "ro" }) |who| {
        var s = try Session.open(server.addr, who, password, null, &failures);
        defer s.close();
        for (listings ++ audit) |q| try s.is(q, "!42501");
    }
    for (listings) |q| try admin.does(q);
    try admin.does("CALL audit.test_auth_categories()");
    try admin.is("CALL audit.configure_rotation()", "!0A000");

    {
        var rw = try Session.open(server.addr, "rw", password, null, &failures);
        defer rw.close();
        for ([_][]const u8{ "SHOW INDEXES", "CALL db.indexes()" }) |q| {
            for ([_][]const u8{ "Secret", "covert", "OWNS" }) |hidden| {
                try rw.mentions(q, hidden, false);
                try admin.mentions(q, hidden, true);
            }
            // An index on a label no node has yet hides nothing.
            for ([_][]const u8{ "by_key", "auto_idx_Pub_id", "KNOWS", "unused" }) |shown| try rw.mentions(q, shown, true);
        }
    }
    {
        var priv = try Session.open(server.addr, util.defaultUsername(), util.defaultPassword(), "priv", &failures);
        defer priv.close();
        try priv.does("CREATE (:PrivOnly)-[:PRIVREL]->(:PrivOnly)");
        for ([_][]const u8{ "SHOW INDEXES", "CALL db.indexes()" }) |q| for ([_][]const u8{ "PrivOnly", "PRIVREL" }) |name| {
            try priv.mentions(q, name, true);
            try admin.mentions(q, name, false);
        };
    }

    // Two tenants in one graph.
    for ([_][]const u8{
        "CREATE USER alice SET PASSWORD '" ++ password ++ "' ROLE readwrite",
        "CREATE USER bob SET PASSWORD '" ++ password ++ "' ROLE readwrite",
        "CALL geode.tenant.create('acme')",
        "CALL geode.tenant.create('globex')",
        "CALL geode.tenant.grant('alice', 'acme')",
        "CALL geode.tenant.grant('bob', 'globex')",
    }) |q| try admin.does(q);
    var alice = try Session.open(server.addr, "alice", password, null, &failures);
    defer alice.close();
    var bob = try Session.open(server.addr, "bob", password, null, &failures);
    defer bob.close();
    try alice.does("CREATE (:Acme)-[:ACMEREL]->(:Acme)");
    for ([_][]const u8{ "SHOW INDEXES", "CALL db.indexes()" }) |q| {
        try alice.mentions(q, "ACMEREL", true);
        try bob.mentions(q, "ACMEREL", false);
        try bob.mentions(q, "auto_idx_Acme_id", false);
    }

    // Everything the server made is its owner's only.
    var data = try std.Io.Dir.cwd().openDir(testing.io, server.data_dir, .{ .iterate = true });
    defer data.close(testing.io);
    const own = try data.stat(testing.io);
    var open: usize = @intFromBool(own.permissions.toMode() & 0o077 != 0);
    var seen: usize = 0;
    var walk = try data.walk(gpa);
    defer walk.deinit();
    while (try walk.next(testing.io)) |entry| {
        if (entry.kind != .file and entry.kind != .directory) continue;
        const st = entry.dir.statFile(testing.io, entry.basename, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        seen += 1;
        if (st.permissions.toMode() & 0o077 == 0 or std.mem.endsWith(u8, entry.basename, ".pub") or std.mem.endsWith(u8, entry.basename, ".crt")) continue;
        std.debug.print("{s}: mode {o}\n", .{ entry.path, st.permissions.toMode() & 0o777 });
        open += 1;
    }
    try testing.expect(seen > 0);
    try testing.expectEqual(0, open);
    try testing.expectEqual(0, failures);
}
