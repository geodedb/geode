// Audit 2026-12-22: how much a peer that has shown no login can send.
//
// Up to 16 MiB of one message were taken from it and decoded, on QUIC and on
// the cluster port, and 4 MiB on gRPC. Now it is
// `schema.max_message_bytes_before_login`; what logs in has the full size.
//
// CANARY: REQ=REQ-AUDIT-LOGIN-CEILING; FEATURE="WireProtocol"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_login_ceiling.zig; OWNER=transport; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode_test_bin = @import("geode_test_bin");
const geode = @import("geode");
const protobuf = @import("protobuf");
const schema = @import("schema");
const raft_schema = @import("raft_schema");
const util = @import("proto_test_util.zig");
const harness = @import("node_scan_stream_harness.zig");
const wire = geode.grpc_query_transport;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const A = std.heap.smp_allocator;
const ceiling = 64 * 1024;
// The longest a user name (63), a password (256) and a graph name (128) may be.
const long_user = "u" ** 63;
const long_password = "Longest Password Allowed " ** 10 ++ "Geode1";
const long_graph = "g" ** 128;
comptime {
    std.debug.assert(long_password.len == 256);
}

const Server = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    quic: []const u8,
    grpc: []const u8,
    handle: util.ServerHandle,

    fn start(self: *Server) !void {
        return self.startWith(&.{});
    }

    fn startWith(self: *Server, options: []const []const u8) !void {
        self.arena = .init(A);
        const aa = self.arena.allocator();
        self.tmp = testing.tmpDir(.{});
        self.quic = try util.formatAddr(aa, try util.getRandomPort());
        self.grpc = try util.formatAddr(aa, try util.getRandomTcpPort());
        const args = [_][]const u8{ geode_test_bin.geode_exe, "serve", "--listen", self.quic, "--listen-grpc", self.grpc, "--data-dir", try harness.tmpDirRealpathAlloc(aa, &self.tmp.sub_path) };
        self.handle = try util.spawnServer(A, try std.mem.concat(aa, []const u8, &.{ &args, options }), util.TestEnv.grpcPlaintext());
        try util.waitForServerReady(A, self.quic, 180_000);
    }

    fn stop(self: *Server) void {
        self.handle.deinit();
        self.tmp.cleanup();
        self.arena.deinit();
    }
};

fn sizeQuery(a: std.mem.Allocator, bytes: usize) ![]u8 {
    const text = try a.alloc(u8, bytes);
    @memset(text, 'a');
    return std.fmt.allocPrint(a, "RETURN size('{s}') AS n", .{text});
}

fn run(client: anytype, query: []const u8) !void {
    var r = try client.executeAndCollect(A, query, util.emptyParams(), 10);
    defer r.deinit(A);
    if (r.error_code) |code| {
        std.debug.print("{s}...: {s} {?s}\n", .{ query[0..@min(query.len, 60)], code, r.error_message });
        return error.QueryFailed;
    }
}

fn expectSize(client: anytype, a: std.mem.Allocator, bytes: usize) !void {
    var r = try client.executeAndCollect(A, try sizeQuery(a, bytes), util.emptyParams(), 10);
    defer r.deinit(A);
    try testing.expectEqual(@as(?[]const u8, null), r.error_code);
    try testing.expectEqual(@as(i64, @intCast(bytes)), r.rows[0][0].int);
}

test "a message over the ceiling is refused before login, a HELLO with the longest names and a large statement after it are not" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var server: Server = undefined;
    try server.start();
    defer server.stop();
    const aa = server.arena.allocator();

    // Everything a HELLO names, as long as it may be.
    {
        var admin = try util.QuicProtoClient.connect(A, server.quic);
        defer admin.deinit();
        var hello = try admin.hello(A, util.defaultUsername(), util.defaultPassword());
        defer hello.deinit(A);
        try testing.expect(hello.success);
        try run(&admin, "CREATE GRAPH " ++ long_graph);
        try run(&admin, "CREATE USER " ++ long_user ++ " SET PASSWORD '" ++ long_password ++ "'");
        try run(&admin, "ALTER USER " ++ long_user ++ " SET ROLE admin");
    }
    const longest = schema.HelloRequest{
        .username = long_user,
        .password = long_password,
        .tenant_id = "default",
        .client_name = "c" ** 256,
        .client_version = "v" ** 256,
        .wanted_conformance = "min",
        .graph = long_graph,
        .role = "r" ** 127,
    };
    const too_large = schema.HelloRequest{ .username = "x", .password = "y", .client_name = "c" ** ceiling };

    {
        var c = try util.QuicProtoClient.connect(A, server.quic);
        defer c.deinit();
        try c.writeMessage(.{ .hello = longest });
        var reply = try c.readPacketWait(A, .{ .while_server_alive_ms = 60_000 });
        defer reply.deinit(A);
        errdefer std.debug.print("quic: {s}\n", .{reply.quic.?.hello.error_message});
        try testing.expect(reply.quic.?.hello.success);
        c.session_id = try A.dupe(u8, reply.quic.?.hello.session_id);
        try expectSize(&c, aa, 4 * ceiling);
    }
    {
        var c = try util.QuicProtoClient.connect(A, server.quic);
        defer c.deinit();
        try c.writeMessage(.{ .hello = too_large });
        // The answer, or the close that follows it, whichever is seen first.
        if (c.readPacketWait(A, .{ .while_server_alive_ms = 60_000 })) |packet| {
            var reply = packet;
            defer reply.deinit(A);
            try testing.expect(reply.quic.? == .execute);
            const payload = reply.quic.?.execute.payload.?;
            try testing.expectEqualStrings("54000", payload.@"error".code);
            try testing.expect(std.mem.indexOf(u8, payload.@"error".message, "before login") != null);
        } else |err| {
            std.debug.print("quic: {t}\n", .{err});
            try testing.expect(err == error.Closed or err == error.ConnectionClosed);
        }
    }

    if (!util.grpc_plaintext_served) return;
    const session = blk: {
        var c = try util.GrpcProtoClient.connect(A, server.grpc);
        defer c.deinit();
        const reply = try handshake(&c, aa, longest);
        errdefer std.debug.print("grpc: {s}\n", .{reply.error_message});
        try testing.expect(reply.success);
        break :blk reply.session_id;
    };
    {
        var c = try util.GrpcProtoClient.connect(A, server.grpc);
        defer c.deinit();
        const reply = try handshake(&c, aa, too_large);
        try testing.expect(!reply.success);
        try testing.expect(std.mem.indexOf(u8, reply.error_message, "before login") != null);
    }
    // A client goes on with its session on a new connection, with any size.
    {
        var c = try util.GrpcProtoClient.connect(A, server.grpc);
        defer c.deinit();
        c.session_id = try A.dupe(u8, session);
        try expectSize(&c, aa, 4 * ceiling);
    }

    // An id that is no logged-in session does not raise the ceiling, and the
    // refusal does not say what the id was: never one, a session whose user
    // was dropped, one of another server, one that expired.
    var other: Server = undefined;
    try other.startWith(&.{ "--grpc-session-idle-timeout", "2000" });
    defer other.stop();
    const foreign = try login(aa, other.grpc, util.defaultUsername(), util.defaultPassword());
    const revoked = blk: {
        var admin = try util.QuicProtoClient.connect(A, server.quic);
        defer admin.deinit();
        var hello = try admin.hello(A, util.defaultUsername(), util.defaultPassword());
        defer hello.deinit(A);
        try run(&admin, "CREATE USER dropped SET PASSWORD 'Dropped Passphrase 2026'");
        const id = try login(aa, server.grpc, "dropped", "Dropped Passphrase 2026");
        try run(&admin, "DROP USER dropped");
        break :blk id;
    };
    // Idle past the limit. A call that finds the session makes it last longer,
    // so each look is after a longer pause.
    var pause_ms: u64 = 4000;
    while (true) : (pause_ms += 4000) {
        try testing.expect(pause_ms < 60_000);
        std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(@intCast(pause_ms)), .awake) catch {};
        const told = try execute(aa, other.grpc, foreign, "RETURN 1 AS n");
        if (told == null) continue;
        std.debug.print("a small call with the expired session: {s}\n", .{told.?});
        try testing.expect(std.mem.indexOf(u8, told.?, "idle past") != null);
        break;
    }
    for ([_][3][]const u8{
        .{ "never one", server.grpc, "sess_00000000000000000000000000000000" },
        .{ "no id", server.grpc, "not a session" },
        .{ "its user dropped", server.grpc, revoked },
        .{ "another server's", server.grpc, foreign },
        .{ "expired", other.grpc, foreign },
    }) |c| {
        const told = try execute(aa, c[1], c[2], try sizeQuery(aa, 4 * ceiling)) orelse {
            std.debug.print("{s}: the large call ran\n", .{c[0]});
            return error.TestUnexpectedResult;
        };
        errdefer std.debug.print("{s}\n", .{c[0]});
        try testing.expectEqualStrings("28000 message before login exceeds the maximum of 65536 bytes; log in first", told);
    }
}

fn login(a: std.mem.Allocator, addr: []const u8, user: []const u8, password: []const u8) ![]const u8 {
    var c = try util.GrpcProtoClient.connect(A, addr);
    defer c.deinit();
    const reply = try handshake(&c, a, .{ .username = user, .password = password });
    errdefer std.debug.print("{s}: {s}\n", .{ user, reply.error_message });
    try testing.expect(reply.success);
    return reply.session_id;
}

/// What a new connection that sends `query` with `session` is told, or null
/// when the query ran.
fn execute(a: std.mem.Allocator, addr: []const u8, session: []const u8, query: []const u8) !?[]const u8 {
    var c = try util.GrpcProtoClient.connect(A, addr);
    defer c.deinit();
    c.session_id = try A.dupe(u8, session);
    var r = try c.executeAndCollect(A, query, util.emptyParams(), 10);
    defer r.deinit(A);
    const code = r.error_code orelse return null;
    return try std.fmt.allocPrint(a, "{s} {s}", .{ code, r.error_message orelse "" });
}

fn handshake(c: *util.GrpcProtoClient, a: std.mem.Allocator, req: schema.HelloRequest) !schema.HelloResponse {
    var out: std.Io.Writer.Allocating = .init(a);
    try protobuf.encode(&out.writer, a, req);
    const id = try c.stream_ids.take();
    try wire.sendRequest(A, c.stream, wire.handshake_method_path, out.written(), id);
    const bytes = try wire.readResponseOn(a, c.stream, id, .{}) orelse return error.NoReply;
    var reader: std.Io.Reader = .fixed(bytes);
    return protobuf.decode(schema.HelloResponse, &reader, a);
}

const Bytes = struct {
    left: []const u8,

    pub fn read(self: *Bytes, buf: []u8) !usize {
        const n = @min(buf.len, self.left.len, 1200);
        @memcpy(buf[0..n], self.left[0..n]);
        self.left = self.left[n..];
        return n;
    }
};

/// A Raft frame of about `bytes`, with the token first or last.
fn raftFrame(out: *std.Io.Writer.Allocating, a: std.mem.Allocator, token: []const u8, token_first: bool, bytes: usize) !void {
    const command = try a.alloc(u8, bytes);
    @memset(command, 0);
    var entries: std.ArrayList(raft_schema.RaftLogEntry) = .empty;
    try entries.append(a, .{ .term = 1, .index = 1, .command_bytes = command });
    var body: std.Io.Writer.Allocating = .init(a);
    const envelope = raft_schema.RaftEnvelope{ .term = 1, .from = 2, .nonce = 3, .message = .{ .append_entries = .{ .term = 1, .entries = entries } } };
    if (token_first) try protobuf.encode(&body.writer, a, raft_schema.RaftEnvelope{ .auth_token = token });
    try protobuf.encode(&body.writer, a, envelope);
    if (!token_first) try protobuf.encode(&body.writer, a, raft_schema.RaftEnvelope{ .auth_token = token });
    try out.writer.writeInt(u32, @intCast(body.written().len), .big);
    try out.writer.writeAll(body.written());
}

test "the cluster port holds a large Raft frame only from a peer that has shown the token" {
    const raft = geode.distributed.raft_consensus;
    const token = "a cluster token of the test, long enough";
    _ = setenv("GEODE_CLUSTER_TOKEN", token, 1);
    defer _ = unsetenv("GEODE_CLUSTER_TOKEN");
    var arena = std.heap.ArenaAllocator.init(A);
    defer arena.deinit();
    const aa = arena.allocator();

    // What the frames below may take together: the ceiling, not their size.
    const room = try aa.alloc(u8, ceiling + 1024);
    var limited = std.heap.FixedBufferAllocator.init(room);
    var trusted = false;
    var wire_bytes: std.Io.Writer.Allocating = .init(aa);
    try raftFrame(&wire_bytes, aa, "not the token", true, 8 << 20);
    try raftFrame(&wire_bytes, aa, token, false, 8 << 20);
    var stream = Bytes{ .left = wire_bytes.written() };
    for (0..2) |_| {
        try testing.expectError(error.FrameWithoutToken, raft.readRaftFrame(limited.allocator(), &stream, &trusted));
        try testing.expect(!trusted);
        limited.reset();
    }
    // The stream is still in step: nothing is left of the two.
    try testing.expectError(error.EndOfStream, raft.readRaftFrame(limited.allocator(), &stream, &trusted));

    // The token last: a small frame, then a large one. First: a large one at once.
    for ([_]bool{ false, true }) |token_first| {
        trusted = false;
        wire_bytes = .init(aa);
        if (!token_first) try raftFrame(&wire_bytes, aa, token, false, 10);
        try raftFrame(&wire_bytes, aa, token, token_first, 1 << 20);
        stream = .{ .left = wire_bytes.written() };
        while (stream.left.len > 0) {
            const frame = try raft.readRaftFrame(testing.allocator, &stream, &trusted);
            defer frame.deinit(testing.allocator);
            try testing.expectEqualStrings(token, frame.auth_token);
            try testing.expect(trusted);
        }
    }

    // Our own frames put the token first.
    const msg = raft.Message{ .request_vote = .{ .term = 1, .candidate_id = 2, .last_log_index = 0, .last_log_term = 0, .pre_vote = false } };
    const ours = try raft.encodeRaftFrame(testing.allocator, 2, 1, msg);
    defer testing.allocator.free(ours);
    try testing.expectEqual(@as(usize, 2), std.mem.indexOf(u8, ours, token).?);
}
