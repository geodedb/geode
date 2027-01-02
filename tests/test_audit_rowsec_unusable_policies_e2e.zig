// A stored policy that cannot be used, against the real server: a policy whose
// USING text does not compile and a damaged policy record are written to a
// stopped server's store (sealed with its own key, as an older version would
// have left them), and the server is started on it again.
//
// Over QUIC and gRPC: a user who is not an Admin gets no rows, or is refused,
// an Admin reads on, SHOW POLICIES says why, startup logs an ERROR, and DROP
// POLICY opens the graph again, for good.
//
// CANARY: REQ=REQ-AUDIT-ROWSEC-UNUSABLE-POLICIES; FEATURE="GPS Policy Evaluation"; ASPECT=UnusablePolicyEndToEnd; STATUS=TESTED; TEST=tests/test_audit_rowsec_unusable_policies_e2e.zig; OWNER=security; UPDATED=2026-12-23

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const util = @import("proto_test_util.zig");
const cli_auth = @import("cli_auth_helpers");
const policy_persistence = @import("policy_persistence");
const AuthGraphManager = @import("auth_graph_manager").AuthGraphManager;

const A = testing.allocator;
const binary_path = @import("geode_test_bin").geode_exe;
const bob_pw = "Correct Horse Battery Staple Seven";
const doc_q = "MATCH (d:RowsecDoc) RETURN d.owner AS owner";

const Transport = enum { quic, grpc };

const Server = struct {
    proc: util.ServerHandle,
    quic_addr: []const u8,
    grpc_addr: []const u8,

    fn start(aa: std.mem.Allocator, data_dir: []const u8) !Server {
        const quic_addr = try util.formatAddr(aa, try util.getRandomPort());
        const grpc_addr = try util.formatAddr(aa, try util.getRandomTcpPort());
        var proc = try util.spawnServer(A, &.{ binary_path, "serve", "--listen", quic_addr, "--listen-grpc", grpc_addr, "--data-dir", data_dir }, util.TestEnv.grpcPlaintext());
        errdefer proc.deinit();
        util.waitForServerReady(A, quic_addr, 180_000) catch |err| {
            proc.reportStartupFailure(err);
            return err;
        };
        return .{ .proc = proc, .quic_addr = quic_addr, .grpc_addr = grpc_addr };
    }

    fn stop(self: *Server) void {
        // Frees the handle as well.
        _ = self.proc.stopGracefully(60_000);
    }

    fn run(self: *const Server, t: Transport, user: []const u8, password: []const u8, query: []const u8) !util.ExecResult {
        switch (t) {
            inline else => |tag| {
                const Client = if (tag == .quic) util.QuicProtoClient else util.GrpcProtoClient;
                var c = try Client.connect(A, if (tag == .quic) self.quic_addr else self.grpc_addr);
                defer c.deinit();
                var h = try c.hello(A, user, password);
                defer h.deinit(A);
                if (!h.success) return error.HelloRefused;
                return c.executeAndCollect(A, query, util.emptyParams(), 10);
            },
        }
    }

    fn admin(self: *const Server, query: []const u8) !usize {
        var r = try self.run(.quic, util.defaultUsername(), util.defaultPassword(), query);
        defer r.deinit(A);
        if (r.error_code) |c| {
            std.debug.print("`{s}`: {s} {?s}\n", .{ query, c, r.error_message });
            return error.QueryRefused;
        }
        return r.rows.len;
    }

    const Seen = union(enum) { rows: usize, refused };

    /// What bob and the admin get for the document, on both transports.
    fn expectReads(self: *const Server, what: []const u8, bob: Seen) !void {
        var wrong: usize = 0;
        for ([_]Transport{ .quic, .grpc }) |t| {
            inline for (.{ .{ "bob", bob_pw, bob }, .{ util.defaultUsername(), util.defaultPassword(), Seen{ .rows = 1 } } }) |who| {
                var r = try self.run(t, who[0], who[1], doc_q);
                defer r.deinit(A);
                const want: Seen = who[2];
                const ok = switch (want) {
                    .rows => |n| r.error_code == null and r.rows.len == n,
                    .refused => r.rows.len == 0 and r.error_code != null and std.mem.eql(u8, r.error_code.?, "42501"),
                };
                if (!ok) {
                    wrong += 1;
                    std.debug.print("{s}, {s}, {s}: {d} row(s), error {?s} {?s}; want {any}\n", .{ what, @tagName(t), who[0], r.rows.len, r.error_code, r.error_message, want });
                }
            }
        }
        if (wrong > 0) return error.WrongRows;
    }

    /// The one policy listed: its name, that it is not valid, and why.
    fn expectListed(self: *const Server, name: []const u8, reason_has: []const u8) !void {
        for ([_]Transport{ .quic, .grpc }) |t| {
            var r = try self.run(t, util.defaultUsername(), util.defaultPassword(), "SHOW POLICIES");
            defer r.deinit(A);
            try testing.expect(r.error_code == null);
            try testing.expectEqual(@as(usize, 7), r.columns.len);
            try testing.expectEqualStrings("reason", r.columns[6]);
            try testing.expectEqual(@as(usize, 1), r.rows.len);
            try testing.expectEqualStrings(name, r.rows[0][0].string);
            try testing.expect(!r.rows[0][4].bool);
            try testing.expect(std.mem.indexOf(u8, r.rows[0][6].string, reason_has) != null);
        }
    }

    fn expectLogged(self: *Server, name: []const u8) !void {
        const log = try self.proc.readLogTail(A, 1 << 20);
        defer A.free(log);
        var lines = std.mem.splitScalar(u8, log, '\n');
        while (lines.next()) |line| {
            if (std.mem.indexOf(u8, line, "a stored policy cannot be used") != null and
                std.mem.indexOf(u8, line, "ERR") != null and
                std.mem.indexOf(u8, line, name) != null) return;
        }
        std.debug.print("no ERROR about {s} in the server's log:\n{s}\n", .{ name, log[log.len -| 4000..] });
        return error.NotLogged;
    }
};

const Stored = enum { does_not_compile, no_using_text };

/// Write policy `name` to the stopped server's store. A record that lost its
/// text no longer matches its HMAC: the server starts on it only after a
/// `geode auth reseal`, which is `resealChain` on a store opened anew.
fn storePolicy(data_dir: []const u8, name: []const u8, what: Stored) !void {
    var process = std.heap.ArenaAllocator.init(A);
    defer process.deinit();
    const pa = process.allocator();
    const kr = try AuthGraphManager.resolveHmacKey(pa, data_dir);
    {
        var mgr = try cli_auth.initCliAuthManager(pa, data_dir);
        defer geode.graph_store.deinitGlobalStore();
        defer cli_auth.deinitAndSaveCliAuth(pa, &mgr);
        try mgr.verifyChain(&kr.key);
        try policy_persistence.persistPolicy(&mgr, &kr.key, .{
            .name = name,
            .scope_graph = "default",
            .actions = &.{.read},
            .effect = .allow,
            .expression_source = if (what == .does_not_compile) "owner = banana()" else "owner = current_user()",
            .enabled = true,
        });
        if (what == .does_not_compile) return;
        var it = mgr.storage.policyIterator();
        const node = while (it.next()) |record| {
            if (std.mem.eql(u8, record.getName(), name)) break mgr.storage.policy_nodes.get(record.id).?;
        } else return error.PolicyNotFound;
        mgr.storage.store.removeNodeProperty(node, "using_clause");
    }
    var mgr = try cli_auth.initCliAuthManager(pa, data_dir);
    defer geode.graph_store.deinitGlobalStore();
    defer cli_auth.deinitAndSaveCliAuth(pa, &mgr);
    try testing.expectError(error.RecordHmacMismatch, mgr.verifyChain(&kr.key));
    try mgr.resealChain(&kr.key, .{});
}

test "a policy the server cannot use after a restart withholds its graph's rows until it is dropped, over QUIC and gRPC" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.Dir.cwd().access(io, binary_path, .{}) catch return error.GeodeBinaryMissing;
    var arena = std.heap.ArenaAllocator.init(A);
    defer arena.deinit();
    const aa = arena.allocator();
    const data_dir = try std.fmt.allocPrint(aa, "/tmp/geode-rowsec-unusable-{d}", .{try util.getRandomPort()});
    std.Io.Dir.cwd().deleteTree(io, data_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, data_dir);
    defer std.Io.Dir.cwd().deleteTree(io, data_dir) catch {};

    {
        var s = try Server.start(aa, data_dir);
        defer s.stop();
        _ = try s.admin("CREATE USER bob SET PASSWORD '" ++ bob_pw ++ "' ROLE readwrite");
        _ = try s.admin("CREATE (:RowsecDoc {owner: 'bob'})");
        try s.expectReads("no policy", .{ .rows = 1 });
    }

    try storePolicy(data_dir, "p_bad", .does_not_compile);
    {
        var s = try Server.start(aa, data_dir);
        defer s.stop();
        try s.expectReads("USING text does not compile", .{ .rows = 0 });
        try s.expectListed("p_bad", "USING");
        try s.expectLogged("p_bad");
        _ = try s.admin("DROP POLICY p_bad");
        try s.expectReads("p_bad dropped", .{ .rows = 1 });
    }

    try storePolicy(data_dir, "p_rec", .no_using_text);
    {
        var s = try Server.start(aa, data_dir);
        defer s.stop();
        try s.expectReads("damaged record", .refused);
        try s.expectListed("p_rec", "using_clause");
        try s.expectLogged("p_rec");
        _ = try s.admin("DROP POLICY p_rec");
        try s.expectReads("p_rec dropped", .{ .rows = 1 });
    }

    var s = try Server.start(aa, data_dir);
    defer s.stop();
    try s.expectReads("restarted after the drops", .{ .rows = 1 });
    try testing.expectEqual(@as(usize, 0), try s.admin("SHOW POLICIES"));
}
