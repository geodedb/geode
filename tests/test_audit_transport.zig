// Audit round 1 (2026-12-22), transport findings, against real `geode serve`
// processes and the real in-process gRPC handler.
//
//   SI-3  silent or dripping TCP clients held every gRPC connection permit.
//   SI-6  one silent socket on the metrics port stalled GET /health.
//   T3    the QUIC HELLO deadline was checked only between whole messages.
//   T6    a scan page that could not be built was answered as a final page.
//   SI-2  a gRPC query wrote no audit event; no user graph could be audited.
//   GS-7  a malformed GEODE_METRICS_PORT opened the listener on 9090.
//
// and what the review of those fixes found:
//
//   I1  a scan that failed on a pushed page ended the gRPC call with OK.
//   I3  a client that never logged in kept its gRPC connection.
//   I4  audit records held the statement's text.
//   R3-*  the second review, by item: R3-1 how a failed stream ends; R3-2 the
//         log of a dropped graph; R3-3 no hash of a statement; R3-4 records of
//         transactions; R3-5 USE GRAPH; R3-6 rotation and the size limit;
//         R3-7 QUIC logins per address; R3-8 a result too large to send.
//   R4-*  the third review, by item: R4-I1 floods of refused statements; R4-I2
//         and R4-I3 what the size limit lets through and how it ends; R4-M1 an
//         earlier COMMIT; R4-M2 the order of rotated files; R4-M5 QUIC key
//         updates.
//   R5-*  the fourth review, by item: R5-IA a read before a refused move;
//         R5-IB the graph a flood of refusals is about; R5-MA a live log that
//         was moved away with no limit set.
//   I5  1 s to say HELLO, and a HELLO that had arrived could be refused.
//
// CANARY: REQ=REQ-AUDIT-SI3-GRPC-ADMISSION; FEATURE="GrpcTransport"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_transport.zig; OWNER=transport; UPDATED=2026-12-22

const std = @import("std");
const builtin = @import("builtin");
const geode_test_bin = @import("geode_test_bin");
const geode = @import("geode");
const schema = @import("schema");
const protobuf = @import("protobuf");
const grpc = @import("grpc_impl").impl;
const harness = @import("node_scan_stream_harness.zig");
const util = @import("proto_test_util.zig");
const has_openssl = @import("openssl_config").enable_openssl;
const testing = std.testing;
const posix = std.posix;
const graph_store = geode.graph_store;
const audit = geode.security.audit;

const c = if (has_openssl) @cImport({
    @cInclude("openssl/ssl.h");
    @cInclude("openssl/err.h");
}) else struct {};

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn nowMs() i64 {
    var ts: posix.timespec = .{ .sec = 0, .nsec = 0 };
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn sleepMs(ms: i64) void {
    io().sleep(.fromMilliseconds(ms), .awake) catch {};
}

// --- raw TCP clients -------------------------------------------------------

/// A TCP connection from 127.0.0.`host` to 127.0.0.1:`port`.
fn dialFrom(host: u8, port: u16) !posix.fd_t {
    const fd = std.c.socket(posix.AF.INET, posix.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = std.c.close(fd);
    const local = posix.sockaddr.in{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, host }) };
    if (std.c.bind(fd, @ptrCast(&local), @sizeOf(posix.sockaddr.in)) != 0) return error.BindFailed;
    const peer = posix.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    if (std.c.connect(fd, @ptrCast(&peer), @sizeOf(posix.sockaddr.in)) != 0) return error.ConnectFailed;
    return fd;
}

fn sendBytes(fd: posix.fd_t, bytes: []const u8) bool {
    return std.c.send(fd, bytes.ptr, bytes.len, posix.MSG.NOSIGNAL) == @as(isize, @intCast(bytes.len));
}

/// Whether the peer has closed `fd` (EOF or reset), waiting `wait_ms`.
fn peerClosed(fd: posix.fd_t, wait_ms: i32) bool {
    const deadline = nowMs() + wait_ms;
    while (true) {
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
        const left: i32 = @intCast(@max(deadline - nowMs(), 0));
        const n = posix.poll(&fds, left) catch return true;
        if (n == 0) return false;
        var buf: [512]u8 = undefined;
        if (std.c.recv(fd, &buf, buf.len, 0) <= 0) return true;
    }
}

/// Send one byte to each of `fds` every `every_ms` until the server has
/// closed them all; how long that took, or null if some were still open
/// after `give_up_ms`.
fn dripUntilClosed(fds: []const posix.fd_t, every_ms: i32, give_up_ms: i64) ?i64 {
    const t0 = nowMs();
    while (nowMs() - t0 < give_up_ms) {
        var open: usize = 0;
        for (fds) |fd| {
            if (peerClosed(fd, 0)) continue;
            open += 1;
            _ = sendBytes(fd, "\x00");
        }
        if (open == 0) return nowMs() - t0;
        sleepMs(every_ms);
    }
    return null;
}

const TlsClient = struct {
    ctx: *c.SSL_CTX,
    ssl: *c.SSL,
    fd: posix.fd_t,

    /// Complete a TLS handshake from 127.0.0.`host`, or fail within `wait_s`.
    fn connect(host: u8, port: u16, wait_s: i64) !TlsClient {
        const fd = try dialFrom(host, port);
        errdefer _ = std.c.close(fd);
        const tv = posix.timeval{ .sec = @intCast(wait_s), .usec = 0 };
        try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&tv));
        const ctx = c.SSL_CTX_new(c.TLS_client_method()) orelse return error.NoContext;
        errdefer c.SSL_CTX_free(ctx);
        const ssl = c.SSL_new(ctx) orelse return error.NoSsl;
        errdefer c.SSL_free(ssl);
        const alpn = "\x02h2";
        _ = c.SSL_set_alpn_protos(ssl, alpn, alpn.len);
        if (c.SSL_set_fd(ssl, fd) != 1) return error.SetFdFailed;
        if (c.SSL_connect(ssl) != 1) return error.HandshakeFailed;
        return .{ .ctx = ctx, .ssl = ssl, .fd = fd };
    }

    fn deinit(self: TlsClient) void {
        c.SSL_free(self.ssl);
        c.SSL_CTX_free(self.ctx);
        _ = std.c.close(self.fd);
    }
};

// --- servers ---------------------------------------------------------------

const Server = struct {
    handle: util.ServerHandle,
    addr: []u8,
    data_dir: []u8,
    tmp: testing.TmpDir,

    fn start(extra: []const []const u8, env: []const []const u8) !Server {
        const a = testing.allocator;
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const base = try harness.tmpDirRealpathAlloc(a, &tmp.sub_path);
        defer a.free(base);
        const data_dir = try std.fmt.allocPrint(a, "{s}/data", .{base});
        errdefer a.free(data_dir);
        try std.Io.Dir.cwd().createDirPath(io(), data_dir);
        const addr = try util.formatAddr(a, try util.getRandomPort());
        errdefer a.free(addr);
        var argv = std.ArrayList([]const u8).empty;
        defer argv.deinit(a);
        try argv.appendSlice(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir });
        try argv.appendSlice(a, extra);
        var handle = try util.spawnServer(a, argv.items, env);
        errdefer handle.deinit();
        try util.waitForServerReady(a, addr, 120_000);
        return .{ .handle = handle, .addr = addr, .data_dir = data_dir, .tmp = tmp };
    }

    /// Stop the server and start another on its data directory, without gRPC.
    fn restart(self: *Server, env: []const []const u8) !void {
        const a = testing.allocator;
        self.handle.deinit();
        const addr = try util.formatAddr(a, try util.getRandomPort());
        a.free(self.addr);
        self.addr = addr;
        self.handle = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", self.data_dir }, env);
        try util.waitForServerReady(a, addr, 120_000);
    }

    /// SIGTERM, and wait for the server's own shutdown.
    fn terminate(self: *Server) !void {
        const pid = self.handle.child.id orelse return error.NoServerPid;
        try posix.kill(pid, .TERM);
        const deadline = nowMs() + 90_000;
        while (util.processAlive(pid)) {
            if (nowMs() > deadline) return error.StillRunning;
            sleepMs(50);
        }
    }

    fn stop(self: *Server) void {
        self.handle.deinit();
        testing.allocator.free(self.addr);
        testing.allocator.free(self.data_dir);
        self.tmp.cleanup();
    }
};

// --- SI-3 ------------------------------------------------------------------

test "SI-3: silent clients of one address leave gRPC to the others, and its slots come back" {
    if (comptime !has_openssl or builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    const port = try util.getRandomTcpPort();
    const listen = try util.formatAddr(a, port);
    defer a.free(listen);
    // The handshake deadline is far past the wait below: only the ceiling
    // can keep a permit free.
    var srv = try Server.start(&.{ "--listen-grpc", listen }, &.{
        "GRPC_ZIG_MAX_CONNS=8",
        "GEODE_GRPC_MAX_CONNS_PER_IP=2",
        "GEODE_GRPC_HANDSHAKE_TIMEOUT_MS=120000",
    });
    defer srv.stop();

    var silent: [12]posix.fd_t = undefined;
    var opened: usize = 0;
    defer for (silent[0..opened]) |fd| {
        _ = std.c.close(fd);
    };
    for (&silent) |*fd| {
        fd.* = try dialFrom(2, port);
        opened += 1;
    }
    sleepMs(500);
    const other = TlsClient.connect(1, port, 20) catch |err| {
        std.debug.print("SI-3: 12 silent sockets from 127.0.0.2 denied 127.0.0.1 a TLS handshake: {s}\n", .{@errorName(err)});
        return err;
    };
    other.deinit();

    // The two that fit are held; the rest were refused at once.
    var still_open: usize = 0;
    for (silent) |fd| {
        if (!peerClosed(fd, 1000)) still_open += 1;
    }
    try testing.expectEqual(@as(usize, 2), still_open);

    for (silent) |fd| _ = std.c.close(fd);
    opened = 0;
    // The address's slots are free again once the server sees the closes.
    const deadline = nowMs() + 20_000;
    while (true) {
        const again = TlsClient.connect(2, port, 5) catch |err| {
            if (nowMs() > deadline) return err;
            sleepMs(100);
            continue;
        };
        again.deinit();
        break;
    }
}

test "SI-3: a client dripping its TLS handshake or HTTP/2 preface is closed at the deadline" {
    if (comptime !has_openssl or builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    const port = try util.getRandomTcpPort();
    const listen = try util.formatAddr(a, port);
    defer a.free(listen);
    var srv = try Server.start(&.{ "--listen-grpc", listen }, &.{"GEODE_GRPC_HANDSHAKE_TIMEOUT_MS=3000"});
    defer srv.stop();

    var fds: [4]posix.fd_t = undefined;
    var opened: usize = 0;
    defer for (fds[0..opened]) |fd| {
        _ = std.c.close(fd);
    };
    for (&fds) |*fd| {
        fd.* = try dialFrom(1, port);
        opened += 1;
        // A handshake record of 512 bytes, sent a byte at a time.
        try testing.expect(sendBytes(fd.*, "\x16\x03\x01\x02\x00\x01\x00\x01\xfc\x03\x03"));
    }
    const took = dripUntilClosed(&fds, 200, 25_000) orelse {
        std.debug.print("SI-3: dripping TLS clients were still connected after 25 s (deadline 3 s)\n", .{});
        return error.NoHandshakeDeadline;
    };
    std.debug.print("SI-3: dripping TLS clients closed after {d} ms\n", .{took});
    try testing.expect(took >= 1_500);

    // The handshake done, the same deadline covers the HTTP/2 preface.
    const tls = try TlsClient.connect(1, port, 20);
    defer tls.deinit();
    const preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
    const t0 = nowMs();
    var i: usize = 0;
    while (nowMs() - t0 < 25_000) : (i += 1) {
        if (i < preface.len - 1) _ = c.SSL_write(tls.ssl, preface[i..].ptr, 1);
        // (Session tickets arrive too: read until the server's close.)
        if (peerClosed(tls.fd, 500)) break;
    } else return error.NoPrefaceDeadline;
}

// --- I3: the login deadline -------------------------------------------------

/// HTTP/2 over a `TlsClient`, for one call at a time.
const H2Tls = struct {
    tls: TlsClient,
    next_stream: u31 = 1,

    fn connect(port: u16) !H2Tls {
        const self = H2Tls{ .tls = try TlsClient.connect(1, port, 20) };
        const preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
        if (c.SSL_write(self.tls.ssl, preface, preface.len) <= 0) return error.SendFailed;
        try self.writeFrame(0x4, 0, 0, "");
        return self;
    }

    fn writeFrame(self: H2Tls, kind: u8, flags: u8, stream: u31, payload: []const u8) !void {
        var buf: [1024]u8 = undefined;
        std.mem.writeInt(u24, buf[0..3], @intCast(payload.len), .big);
        buf[3] = kind;
        buf[4] = flags;
        std.mem.writeInt(u32, buf[5..9], stream, .big);
        @memcpy(buf[9..][0..payload.len], payload);
        if (c.SSL_write(self.tls.ssl, &buf, @intCast(9 + payload.len)) <= 0) return error.SendFailed;
    }

    const Frame = struct { kind: u8, flags: u8, stream: u32, payload: []u8 };

    /// The next frame, or null when the server has ended the connection.
    fn readFrame(self: H2Tls, buf: []u8) !?Frame {
        if (!try self.readExact(buf[0..9])) return null;
        const len = std.mem.readInt(u24, buf[0..3], .big);
        const head = Frame{ .kind = buf[3], .flags = buf[4], .stream = std.mem.readInt(u32, buf[5..9], .big), .payload = buf[0..len] };
        if (len > 0 and !try self.readExact(buf[0..len])) return null;
        return head;
    }

    fn readExact(self: H2Tls, out: []u8) !bool {
        var got: usize = 0;
        while (got < out.len) {
            const n = c.SSL_read(self.tls.ssl, out[got..].ptr, @intCast(out.len - got));
            if (n > 0) {
                got += @intCast(n);
                continue;
            }
            // SO_RCVTIMEO passed, or the connection is over.
            return if (std.posix.errno(-1) == .AGAIN) error.Timeout else false;
        }
        return true;
    }

    /// One unary call; its message (in `buf`), or null when the server ended
    /// the connection instead.
    fn call(self: *H2Tls, path: []const u8, message: []const u8, buf: []u8) !?[]const u8 {
        const stream = self.next_stream;
        self.next_stream += 2;
        var headers: [128]u8 = undefined;
        const block = try std.fmt.bufPrint(&headers, "\x83\x86\x04{c}{s}\x5f\x10application/grpc", .{ @as(u8, @intCast(path.len)), path });
        try self.writeFrame(0x1, 0x4, stream, block);
        var data: [512]u8 = undefined;
        data[0] = 0;
        std.mem.writeInt(u32, data[1..5], @intCast(message.len), .big);
        @memcpy(data[5..][0..message.len], message);
        try self.writeFrame(0x0, 0x1, stream, data[0 .. 5 + message.len]);
        var answer: ?[]const u8 = null;
        var used: usize = 0;
        while (try self.readFrame(buf[used..])) |frame| {
            if (frame.stream != stream) continue;
            if (frame.kind == 0x0 and frame.payload.len >= 5) {
                answer = frame.payload[5..];
                used = frame.payload.len;
            }
            if (frame.flags & 0x1 != 0 and (frame.kind == 0x0 or frame.kind == 0x1)) return answer orelse error.NoMessage;
        }
        return null;
    }
};

test "I3: a gRPC connection without a login is closed at its deadline, whatever it sends; one with a login stays" {
    if (comptime !has_openssl or builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    const port = try util.getRandomTcpPort();
    const listen = try util.formatAddr(a, port);
    defer a.free(listen);
    // (The suite's servers may run with plaintext gRPC; this one must not.)
    var srv = try Server.start(&.{ "--listen-grpc", listen }, &.{ "GEODE_GRPC_LOGIN_TIMEOUT_MS=3000", "GEODE_GRPC_ALLOW_PLAINTEXT_FALLBACK=0" });
    defer srv.stop();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var buf: [64 * 1024]u8 = undefined;

    // One logs in, one goes on with the first one's session, as a client
    // that reconnected does.
    var user = try H2Tls.connect(port);
    defer user.tls.deinit();
    const hello = try encodeProto(aa, schema.HelloRequest{ .username = util.defaultUsername(), .password = util.defaultPassword() });
    var reader: std.Io.Reader = .fixed(try user.call("/geode.GeodeService/Handshake", hello, &buf) orelse return error.HandshakeRefused);
    const login = try protobuf.decode(schema.HelloResponse, &reader, aa);
    try testing.expect(login.success);
    const query = try encodeProto(aa, schema.ExecuteRequest{ .session_id = login.session_id, .query = "RETURN 1 AS x", .params = .empty });
    var again = try H2Tls.connect(port);
    defer again.tls.deinit();
    try testing.expect(try again.call("/geode.GeodeService/Execute", query, &buf) != null);

    // One sends HTTP/2 PINGs, one calls Ping as a health check does, and one
    // fails to log in.
    const Kind = enum { h2_ping, ping_call, bad_login };
    for ([_]Kind{ .h2_ping, .ping_call, .bad_login }) |kind| {
        var conn = try H2Tls.connect(port);
        defer conn.tls.deinit();
        const t0 = nowMs();
        var goaway: ?[]const u8 = null;
        const took = while (nowMs() - t0 < 15_000) {
            const open = switch (kind) {
                .h2_ping => blk: {
                    // A failed send: the server has closed, and what it sent
                    // before is still to be read.
                    conn.writeFrame(0x6, 0, 0, "12345678") catch {};
                    while (try conn.readFrame(&buf)) |frame| {
                        if (frame.kind == 0x7) goaway = try aa.dupe(u8, frame.payload);
                        if (frame.kind == 0x6) break :blk true;
                    }
                    break :blk false;
                },
                .ping_call => (conn.call("/geode.GeodeService/Ping", "", &buf) catch null) != null,
                .bad_login => (conn.call("/geode.GeodeService/Handshake", "", &buf) catch null) != null,
            };
            if (!open) break nowMs() - t0;
            sleepMs(50);
        } else {
            std.debug.print("I3: a connection without a login ({s}) was still served after 15 s (deadline 3 s)\n", .{@tagName(kind)});
            return error.NoLoginDeadline;
        };
        std.debug.print("I3: a connection without a login ({s}) was closed after {d} ms\n", .{ @tagName(kind), took });
        try testing.expect(took >= 1_500);
        if (kind == .h2_ping) {
            // NO_ERROR, and no stream named as the last one served.
            const payload = goaway orelse return error.NoGoaway;
            try testing.expectEqualSlices(u8, &.{ 0x7f, 0xff, 0xff, 0xff, 0, 0, 0, 0 }, payload[0..8]);
        }
        // The next health check gets a connection and an answer.
        var fresh = try H2Tls.connect(port);
        defer fresh.tls.deinit();
        try testing.expect(try fresh.call("/geode.GeodeService/Ping", "", &buf) != null);
    }
    try testing.expect(try user.call("/geode.GeodeService/Execute", query, &buf) != null);
    try testing.expect(try again.call("/geode.GeodeService/Execute", query, &buf) != null);
}

// --- SI-6, GS-7 ------------------------------------------------------------

/// GET /health on `port`; the status line's code, or an error in `wait_s`.
fn getHealth(port: u16, wait_s: i64) !u16 {
    const fd = try dialFrom(1, port);
    defer _ = std.c.close(fd);
    const tv = posix.timeval{ .sec = @intCast(wait_s), .usec = 0 };
    try posix.setsockopt(fd, posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&tv));
    if (!sendBytes(fd, "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n")) return error.SendFailed;
    var buf: [512]u8 = undefined;
    const n = std.c.recv(fd, &buf, buf.len, 0);
    if (n <= 0) return error.NoAnswer;
    const got = buf[0..@intCast(n)];
    if (got.len < 12 or !std.mem.startsWith(u8, got, "HTTP/1.1 ")) return error.BadAnswer;
    return std.fmt.parseInt(u16, got[9..12], 10);
}

test "SI-6: /health answers while slow clients are connected, and a dripping request is cut off" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const port = try util.getRandomTcpPort();
    var env_buf: [64]u8 = undefined;
    const port_env = try std.fmt.bufPrint(&env_buf, "GEODE_METRICS_PORT={d}", .{port});
    var srv = try Server.start(&.{}, &.{port_env});
    defer srv.stop();
    try testing.expectEqual(@as(u16, 200), try getHealth(port, 10));

    var slow: [200]posix.fd_t = undefined;
    var opened: usize = 0;
    defer for (slow[0..opened]) |fd| {
        _ = std.c.close(fd);
    };
    for (&slow, 0..) |*fd, i| {
        fd.* = try dialFrom(1, port);
        opened += 1;
        if (i % 2 == 0) _ = sendBytes(fd.*, "GET /hea");
        if (i == 0 or i == 100 or i == 199) {
            const code = getHealth(port, 5) catch |err| {
                std.debug.print("SI-6: /health did not answer in 5 s with {d} slow clients: {s}\n", .{ i + 1, @errorName(err) });
                return err;
            };
            try testing.expectEqual(@as(u16, 200), code);
        }
    }

    const drip = [_]posix.fd_t{try dialFrom(1, port)};
    defer _ = std.c.close(drip[0]);
    const took = dripUntilClosed(&drip, 200, 30_000) orelse return error.NoRequestDeadline;
    std.debug.print("SI-6: a dripping request was closed after {d} ms\n", .{took});
    try testing.expectEqual(@as(u16, 200), try getHealth(port, 5));
}

test "R3-7: one address cannot hold every QUIC login, and its places come back" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    const limit = 4;
    var srv = try Server.start(&.{}, &.{ "GEODE_QUIC_DETACHED_CONNECTION_ADMISSION=1", "GEODE_QUIC_MAX_LOGINS_PER_IP=4" });
    defer srv.stop();
    const usable = struct {
        /// Whether a new connection is served.
        fn usable(addr: []const u8) bool {
            var client = util.QuicProtoClient.connect(testing.allocator, addr) catch return false;
            defer client.deinit();
            return client.ping(testing.allocator) catch false;
        }
    }.usable;

    // Connections with a login hold no place.
    var logged_in: [limit]util.QuicProtoClient = undefined;
    var open: usize = 0;
    defer for (logged_in[0..open]) |*cl| cl.deinit();
    while (open < limit) {
        logged_in[open] = try util.QuicProtoClient.connect(a, srv.addr);
        open += 1;
        var h = try logged_in[open - 1].hello(a, util.defaultUsername(), util.defaultPassword());
        defer h.deinit(a);
        try testing.expect(h.success);
    }
    {
        var silent: [limit]util.QuicProtoClient = undefined;
        var n: usize = 0;
        defer for (silent[0..n]) |*cl| cl.deinit();
        while (n < limit) {
            silent[n] = try util.QuicProtoClient.connect(a, srv.addr);
            n += 1;
            try testing.expect(try silent[n - 1].ping(a));
        }
        if (usable(srv.addr)) {
            std.debug.print("R3-7: with {d} connections without a login, another one of the address was served\n", .{limit});
            return error.NoLimitPerAddress;
        }
        // The others keep working, and one that logs in gives its place back.
        try testing.expect(try logged_in[0].ping(a));
        var h = try silent[0].hello(a, util.defaultUsername(), util.defaultPassword());
        defer h.deinit(a);
        try testing.expect(h.success);
        const deadline = nowMs() + 10_000;
        while (!usable(srv.addr)) {
            if (nowMs() > deadline) return error.LoginKeptItsPlace;
            sleepMs(200);
        }
    }
    // So do those that go away.
    const deadline = nowMs() + 40_000;
    while (true) {
        var again: [limit]util.QuicProtoClient = undefined;
        var n: usize = 0;
        defer for (again[0..n]) |*cl| cl.deinit();
        while (n < limit) {
            again[n] = util.QuicProtoClient.connect(a, srv.addr) catch break;
            n += 1;
            if (!(again[n - 1].ping(a) catch false)) break;
        } else break;
        if (nowMs() > deadline) return error.PlacesNotGivenBack;
        sleepMs(500);
    }
}

test "R3-7: a malformed GEODE_QUIC_MAX_LOGINS_PER_IP refuses startup" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try harness.tmpDirRealpathAlloc(a, &tmp.sub_path);
    defer a.free(base);
    const data_dir = try std.fmt.allocPrint(a, "{s}/data", .{base});
    defer a.free(data_dir);
    for ([_][]const u8{ "0", "-1", "many" }) |value| {
        const addr = try util.formatAddr(a, try util.getRandomPort());
        defer a.free(addr);
        const env = try std.fmt.allocPrint(a, "GEODE_QUIC_MAX_LOGINS_PER_IP={s}", .{value});
        defer a.free(env);
        var handle = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir }, &.{env});
        defer handle.deinit();
        const pid = handle.child.id orelse return error.NoServerPid;
        const deadline = nowMs() + 60_000;
        while (util.processAlive(pid)) {
            if (nowMs() > deadline) return error.MalformedLimitAccepted;
            sleepMs(50);
        }
        const log = try handle.readLogTail(a, 64 * 1024);
        defer a.free(log);
        try testing.expect(std.mem.indexOf(u8, log, "GEODE_QUIC_MAX_LOGINS_PER_IP") != null);
    }
}

test "GS-7: a malformed GEODE_METRICS_PORT refuses startup and names the variable" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try harness.tmpDirRealpathAlloc(a, &tmp.sub_path);
    defer a.free(base);
    const data_dir = try std.fmt.allocPrint(a, "{s}/data", .{base});
    defer a.free(data_dir);

    // The last one is what Kubernetes sets in the pods of a namespace with a
    // service named geode-metrics.
    for ([_][]const u8{ "90x90", "70000", "0", " 9090", "+9090", "9_090", "tcp://10.0.0.1:9090" }) |value| {
        const addr = try util.formatAddr(a, try util.getRandomPort());
        defer a.free(addr);
        const env = try std.fmt.allocPrint(a, "GEODE_METRICS_PORT={s}", .{value});
        defer a.free(env);
        var handle = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir }, &.{env});
        defer handle.deinit();
        const pid = handle.child.id orelse return error.NoServerPid;
        const deadline = nowMs() + 30_000;
        while (util.processAlive(pid)) {
            if (nowMs() > deadline) {
                std.debug.print("GS-7: GEODE_METRICS_PORT='{s}': the server started\n", .{value});
                return error.MalformedPortAccepted;
            }
            sleepMs(50);
        }
        const log = try handle.readLogTail(a, 64 * 1024);
        defer a.free(log);
        try testing.expect(std.mem.indexOf(u8, log, "GEODE_METRICS_PORT") != null);
        const named = std.mem.indexOf(u8, log, "enableServiceLinks: false") != null;
        try testing.expectEqual(std.mem.startsWith(u8, value, "tcp://"), named);
        // Refused before the data directory was created.
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io(), data_dir, .{}));
    }
}

// --- T3 --------------------------------------------------------------------

/// Poll until the server closes `client`'s connection, sending one byte on
/// its stream every 200 ms when `drip`; the elapsed ms, or null.
fn quicClosedAfter(client: *util.QuicProtoClient, drip: bool, give_up_ms: i64) ?i64 {
    const t0 = nowMs();
    var last = t0;
    while (nowMs() - t0 < give_up_ms) {
        client.client.poll(5) catch {};
        if (client.client.isClosed()) return nowMs() - t0;
        if (drip and nowMs() - last >= 200) {
            last = nowMs();
            client.stream.writeAll("\x00") catch {};
        }
    }
    return null;
}

test "T3: one deadline bounds a QUIC stream from open to authentication" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var srv = try Server.start(&.{}, &.{"GEODE_QUIC_HELLO_READ_TIMEOUT_MS=3000"});
    defer srv.stop();

    {
        var client = try util.QuicProtoClient.connect(a, srv.addr);
        defer client.deinit();
        // A 4096-byte message, a byte at a time.
        try client.stream.writeAll("\x00\x00\x10\x00");
        const took = quicClosedAfter(&client, true, 25_000) orelse {
            std.debug.print("T3: a dripping HELLO was still being read after 25 s (deadline 3 s)\n", .{});
            return error.NoHelloDeadline;
        };
        std.debug.print("T3: a dripping HELLO was closed after {d} ms\n", .{took});
        try testing.expect(took >= 1_500);
    }
    {
        // A PING is not a login: the deadline still runs.
        var client = try util.QuicProtoClient.connect(a, srv.addr);
        defer client.deinit();
        try testing.expect(try client.ping(a));
        _ = quicClosedAfter(&client, false, 25_000) orelse {
            std.debug.print("T3: a connection that only pinged was still open after 25 s\n", .{});
            return error.NoHelloDeadline;
        };
    }
    {
        // An authenticated session is not bounded by it.
        var client = try util.QuicProtoClient.connect(a, srv.addr);
        defer client.deinit();
        var h = try client.hello(a, util.defaultUsername(), util.defaultPassword());
        defer h.deinit(a);
        try testing.expect(h.success);
        try testing.expectEqual(@as(?i64, null), quicClosedAfter(&client, false, 5_000));
        try testing.expect(try client.ping(a));
    }
    {
        // A refused login can be corrected on the same stream.
        var client = try util.QuicProtoClient.connect(a, srv.addr);
        defer client.deinit();
        var bad = try client.hello(a, util.defaultUsername(), "not the password");
        defer bad.deinit(a);
        try testing.expect(!bad.success);
        var good = try client.hello(a, util.defaultUsername(), util.defaultPassword());
        defer good.deinit(a);
        try testing.expect(good.success);
    }
}

test "I5: a QUIC client that is slow to say HELLO still logs in under the default deadline" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var srv = try Server.start(&.{}, &.{});
    defer srv.stop();
    var client = try util.QuicProtoClient.connect(a, srv.addr);
    defer client.deinit();
    // A PING opens the stream; the HELLO follows 2.5 s later.
    try testing.expect(try client.ping(a));
    if (quicClosedAfter(&client, false, 2_500)) |took| {
        std.debug.print("I5: a client without a HELLO was closed after {d} ms\n", .{took});
        return error.ClosedTooSoon;
    }
    var h = try client.hello(a, util.defaultUsername(), util.defaultPassword());
    defer h.deinit(a);
    try testing.expect(h.success);
}

test "I5: a HELLO that arrived before the deadline is answered after it" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    // The server is past the deadline by the time it has answered the PINGs
    // that arrive with the HELLO.
    var srv = try Server.start(&.{}, &.{"GEODE_QUIC_HELLO_READ_TIMEOUT_MS=1"});
    defer srv.stop();
    var client = try util.QuicProtoClient.connect(a, srv.addr);
    defer client.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var bytes: std.ArrayList(u8) = .empty;
    const ping = try encodeProto(aa, schema.ClientPacket{ .quic = .{ .ping = .{} } });
    const hello = try encodeProto(aa, schema.ClientPacket{ .quic = .{ .hello = .{ .username = util.defaultUsername(), .password = util.defaultPassword() } } });
    const pings = 60;
    for (0..pings + 1) |i| {
        const message = if (i < pings) ping else hello;
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(message.len), .big);
        try bytes.appendSlice(aa, &len);
        try bytes.appendSlice(aa, message);
    }
    try testing.expect(bytes.items.len < 1_000); // one packet
    try client.stream.writeAll(bytes.items);
    var answered: usize = 0;
    while (true) {
        const packet = client.readPacketWait(aa, .{ .deadline_ms = 20_000 }) catch |err| {
            std.debug.print("I5: {s} after {d} of {d} PINGs; the HELLO sent with them was not answered\n", .{ @errorName(err), answered, pings });
            return err;
        };
        switch (packet.quic orelse return error.UnexpectedReply) {
            .ping => answered += 1,
            .hello => |h| {
                try testing.expect(h.success);
                break;
            },
            else => return error.UnexpectedReply,
        }
    }
    try testing.expectEqual(@as(usize, pings), answered);
}

// --- T6 --------------------------------------------------------------------

const Scan = struct { rows: usize = 0, failed: bool = false, code: [5]u8 = undefined };

/// EXECUTE, then a PULL for each page the server does not push (the test
/// client's own collector never PULLs).
fn scanByMessage(client: *util.QuicProtoClient, query: []const u8) !Scan {
    try client.writeMessage(.{ .execute = .{ .session_id = client.session_id, .query = query, .params = util.emptyParams() } });
    var scan = Scan{};
    var pulls = false;
    while (true) {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const packet = client.readPacketWait(arena.allocator(), .{ .deadline_ms = if (pulls) 60_000 else 5_000 }) catch |err| {
            if (err != error.Timeout or pulls) return err;
            // Nothing pushed: ask.
            pulls = true;
            try client.writeMessage(.{ .pull = .{ .request_id = 1, .page_size = 10, .session_id = client.session_id } });
            continue;
        };
        const resp = switch (packet.quic orelse continue) {
            .execute => |r| r,
            .pull => |p| p.response orelse return error.UnexpectedReply,
            else => continue,
        };
        switch (resp.payload orelse continue) {
            .page => |page| {
                scan.rows += page.rows.items.len;
                if (page.final) return scan;
                if (pulls) try client.writeMessage(.{ .pull = .{ .request_id = 1, .page_size = 10, .session_id = client.session_id } });
            },
            .@"error" => |e| {
                scan.failed = true;
                @memcpy(&scan.code, e.code[0..5]);
                return scan;
            },
            else => {},
        }
    }
}

test "T6: a QUIC scan page that cannot be built is an error, inline and on PULL" {
    // The fault hook exists in Debug servers only.
    if (comptime builtin.mode != .Debug or builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    const Case = struct { inline_results: []const u8, fault: []const u8, rows: usize };
    for ([_]Case{
        .{ .inline_results = "GEODE_INLINE_RESULTS=0", .fault = "GEODE_TEST_SCAN_FAULT_AFTER=25", .rows = 20 },
        .{ .inline_results = "GEODE_INLINE_RESULTS=1", .fault = "GEODE_TEST_SCAN_FAULT_AFTER=25", .rows = 20 },
        .{ .inline_results = "GEODE_INLINE_RESULTS=1", .fault = "GEODE_TEST_SCAN_FAULT_AFTER=5", .rows = 0 },
    }) |case| {
        var srv = try Server.start(&.{}, &.{ case.inline_results, "GEODE_INLINE_RESULTS_MAX_ROWS=10", case.fault });
        defer srv.stop();
        var client = try util.QuicProtoClient.connect(a, srv.addr);
        defer client.deinit();
        for (0..40) |i| {
            var q_buf: [64]u8 = undefined;
            const q = try std.fmt.bufPrint(&q_buf, "CREATE (:M {{i: {d}}})", .{i});
            var r = try client.executeAndCollect(a, q, util.emptyParams(), 10);
            defer r.deinit(a);
            try testing.expectEqual(@as(?[]const u8, null), r.error_code);
        }
        const got = try scanByMessage(&client, "MATCH (n:M) RETURN n.i");
        std.debug.print("T6: {s} {s}: {d} rows, error {s}\n", .{ case.inline_results, case.fault, got.rows, if (got.failed) &got.code else "(none)" });
        if (!got.failed) return error.TruncatedAsSuccess;
        try testing.expectEqualStrings("58000", &got.code);
        try testing.expectEqual(case.rows, got.rows);
        // The session goes on.
        var one = try client.executeAndCollect(a, "RETURN 1 AS x", util.emptyParams(), 10);
        defer one.deinit(a);
        try testing.expectEqual(@as(?[]const u8, null), one.error_code);
        try testing.expectEqual(@as(usize, 1), one.rows.len);
    }
}

test "T6: the scan fails on an unreadable node and skips only a vanished one" {
    harness.silenceEngineLogs();
    var h = try harness.Harness.init(testing.allocator);
    defer h.deinit();
    try harness.seedMany(&h);
    const nss = geode.node_scan_stream;
    for ([_][]const u8{
        "MATCH (n:M) RETURN n.s, n.i",
        "MATCH (n:M) RETURN n",
        "MATCH (n:M) WHERE n.i >= 0 RETURN count(n)",
        "MATCH (n:M) WHERE n.i >= 0 RETURN n.s LIMIT 5",
    }) |src| {
        for ([_]@TypeOf(nss.test_materialize_error.?){ error.DataCorruption, error.NodeNotFound }) |fault| {
            var qa = std.heap.ArenaAllocator.init(testing.allocator);
            defer qa.deinit();
            nss.test_materialize_error = fault;
            defer nss.test_materialize_error = null;
            const outcome: anyerror!void = blk: {
                var stream = harness.openStream(&h, testing.allocator, &qa, src) catch |err| break :blk err;
                defer stream.deinit();
                var page = stream.buildNextPage(testing.allocator, 100) catch |err| break :blk err;
                page.result.deinit(testing.allocator);
            };
            if (fault == error.NodeNotFound) {
                try outcome;
            } else testing.expectError(error.DataCorruption, outcome) catch |err| {
                std.debug.print("T6: {s}: an unreadable node did not fail the scan\n", .{src});
                return err;
            };
        }
    }
}

// --- I1: a streamed Execute that fails ends with a failure ------------------

const h2 = geode.grpc_query_transport;

/// What a client saw of one streamed Execute, up to the end of its stream.
const Streamed = struct {
    rows: usize = 0,
    final: bool = false,
    code: ?[5]u8 = null,
    /// The error message says that a change is stored.
    stored: bool = false,
    /// The grpc-status trailer; null: the stream ended without one.
    status: ?u8 = null,
};

/// The value of the literal `grpc-status` header in `block`, if it is there.
fn grpcStatus(block: []const u8) ?u8 {
    const at = (std.mem.indexOf(u8, block, "grpc-status") orelse return null) + "grpc-status".len;
    if (at >= block.len or at + 1 + block[at] > block.len) return null;
    return std.fmt.parseInt(u8, block[at + 1 ..][0..block[at]], 10) catch null;
}

fn readStreamed(stream: std.Io.net.Stream, stream_id: u31) !Streamed {
    const a = testing.allocator;
    var got = Streamed{};
    var data = std.ArrayList(u8).empty;
    defer data.deinit(a);
    while (true) {
        const frame = try h2.readFrame(a, stream, .{});
        defer a.free(frame.payload);
        if (frame.stream_id != stream_id) continue;
        switch (frame.frame_type) {
            0x0 => {
                try data.appendSlice(a, frame.payload);
                if (frame.payload.len > 0) {
                    var credit: [4]u8 = undefined;
                    std.mem.writeInt(u32, &credit, @intCast(frame.payload.len), .big);
                    try h2.writeFrame(stream, 0x8, 0, 0, &credit);
                    try h2.writeFrame(stream, 0x8, 0, stream_id, &credit);
                }
            },
            0x1 => if (grpcStatus(frame.payload)) |s| {
                got.status = s;
            },
            0x3 => return error.StreamReset,
            else => {},
        }
        while (data.items.len >= 5) {
            const len = std.mem.readInt(u32, data.items[1..5], .big);
            if (data.items.len < 5 + len) break;
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            var reader: std.Io.Reader = .fixed(data.items[5..][0..len]);
            const resp = try protobuf.decode(schema.ExecutionResponse, &reader, arena.allocator());
            if (resp.payload) |payload| switch (payload) {
                .page => |page| {
                    got.rows += page.rows.items.len;
                    got.final = page.final;
                },
                .@"error" => |e| {
                    got.code = e.code[0..5].*;
                    got.stored = std.mem.indexOf(u8, e.message, "stored: do not repeat") != null;
                },
                else => {},
            };
            try data.replaceRange(a, 0, 5 + len, &.{});
        }
        if ((frame.frame_type == 0x0 or frame.frame_type == 0x1) and frame.flags & 0x1 != 0) return got;
    }
}

/// A real grpc-zig server transport on one end of a socket pair and the
/// client's end, HTTP/2 set up.
const H2Pair = struct {
    client: std.Io.net.Stream,
    trans: grpc.GrpcTransport,

    fn init(a: std.mem.Allocator) !H2Pair {
        var fds: [2]posix.fd_t = undefined;
        if (std.c.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds) != 0) return error.SocketPairFailed;
        var streams: [2]std.Io.net.Stream = undefined;
        for (&streams, fds) |*s, fd| s.* = .{ .socket = .{ .handle = fd, .address = .{ .ip4 = .loopback(0) } } };
        const tv = posix.timeval{ .sec = 60, .usec = 0 };
        try posix.setsockopt(fds[0], posix.SOL.SOCKET, posix.SO.RCVTIMEO, std.mem.asBytes(&tv));
        if (!sendBytes(fds[0], "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")) return error.SendFailed;
        try h2.writeFrame(streams[0], 0x4, 0, 0, &.{});
        return .{ .client = streams[0], .trans = try grpc.GrpcTransport.initServer(a, io(), streams[1]) };
    }

    fn deinit(self: *H2Pair) void {
        self.trans.deinit();
        self.client.close(io());
    }

    /// One streamed Execute through the production handler, as the client
    /// reads it.
    fn execute(self: *H2Pair, a: std.mem.Allocator, sid: []const u8, query: []const u8, stream_id: u31) !Streamed {
        const req = try encodeProto(a, schema.ExecuteRequest{ .session_id = sid, .query = query, .params = .empty });
        self.trans.last_stream_id = stream_id;
        try grpc.handleExecuteStreaming(req, &self.trans, a);
        return readStreamed(self.client, stream_id);
    }
};

test "I1: a gRPC scan page that cannot be built is an error on Execute and on Pull, and fails the transaction" {
    if (comptime builtin.mode != .Debug or builtin.os.tag != .linux) return error.SkipZigTest;
    harness.silenceEngineLogs();
    var h = try harness.Harness.init(testing.allocator);
    defer h.deinit();
    // The undo log keeps its first caller's allocator, here the harness's arena.
    const ga = std.heap.c_allocator;
    _ = geode.txn_undo_log.getGlobalUndoLog(ga);
    for (0..300) |i| {
        var q_buf: [64]u8 = undefined;
        try h.seed(&.{try std.fmt.bufPrint(&q_buf, "CREATE (:M {{i: {d}}})", .{i})});
    }
    const user_mgmt = geode.user_management;
    const auth_was_enabled = user_mgmt.isAuthEnabled();
    user_mgmt.setAuthEnabled(false);
    defer user_mgmt.setAuthEnabled(auth_was_enabled);

    var sessions = grpc.SessionStore.init(ga, .{});
    defer sessions.deinit();
    grpc.setSessionStore(&sessions);
    defer grpc.setSessionStore(null);

    const nss = geode.node_scan_stream;
    defer nss.armScanFault(std.math.maxInt(u64));
    const scan = "MATCH (n:M) RETURN n.i";
    for ([_]bool{ false, true }) |by_pull| {
        nss.armScanFault(std.math.maxInt(u64));
        const sid = try sessions.createSession("", "", null, null, null, false, 0);
        var pair = try H2Pair.init(testing.allocator);
        defer pair.deinit();
        const whole = try pair.execute(ga, sid, scan, 1);
        try testing.expectEqual(Streamed{ .rows = 300, .final = true, .status = 0 }, whole);
        _ = try pair.execute(ga, sid, "START TRANSACTION", 3);
        _ = try pair.execute(ga, sid, "CREATE (:Other {i: 1})", 5);

        // The second page (rows 129 to 256) reads an unreadable node.
        nss.armScanFault(nss.getNodesMaterializedTotal() + 200);
        if (by_pull) {
            const req = try encodeProto(ga, schema.ExecuteRequest{ .session_id = sid, .query = scan, .params = .empty });
            _ = try grpc.handleExecute(req, ga, null);
            var rows: usize = 0;
            const code = while (true) {
                const pull = try encodeProto(ga, schema.PullRequest{ .page_size = 128, .session_id = sid });
                var reader: std.Io.Reader = .fixed(try grpc.handlePull(pull, ga));
                const resp = try protobuf.decode(schema.PullResponse, &reader, ga);
                switch (resp.response.?.payload.?) {
                    .page => |page| {
                        rows += page.rows.items.len;
                        try testing.expect(!page.final);
                    },
                    .@"error" => |e| break e.code,
                    else => return error.UnexpectedPayload,
                }
            };
            try testing.expectEqual(@as(usize, 128), rows);
            try testing.expectEqualStrings("58000", code);
        } else {
            const got = try pair.execute(ga, sid, scan, 7);
            if (got.code == null and got.status == 0) {
                std.debug.print("I1: a failed scan ended with {d} of 300 rows and grpc-status 0\n", .{got.rows});
                return error.TruncatedAsSuccess;
            }
            try testing.expectEqual(@as(usize, 128), got.rows);
            try testing.expectEqualStrings("58000", &(got.code orelse return error.NoErrorPayload));
        }
        nss.armScanFault(std.math.maxInt(u64));
        const after = try pair.execute(ga, sid, "MATCH (o:Other) RETURN o.i", 9);
        testing.expectEqualStrings("25P02", &(after.code orelse "(ok).".*)) catch |err| {
            std.debug.print("I1: the transaction of the failed scan went on\n", .{});
            return err;
        };
        _ = try pair.execute(ga, sid, "ROLLBACK", 11);
        const left = try pair.execute(ga, sid, "MATCH (o:Other) RETURN o.i", 13);
        try testing.expectEqual(Streamed{ .rows = 0, .final = true, .status = 0 }, left);
    }
}

/// Counts pages and keeps the status a stream was ended with.
const EndSink = struct {
    pages: usize = 0,
    errors: usize = 0,
    status: ?u8 = null,

    fn write(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *EndSink = @ptrCast(@alignCast(ctx));
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var reader: std.Io.Reader = .fixed(bytes);
        const resp = try protobuf.decode(schema.ExecutionResponse, &reader, arena.allocator());
        if (resp.payload.? == .@"error") self.errors += 1 else self.pages += 1;
    }

    fn fail(ctx: *anyopaque, code: u8, _: []const u8) void {
        const self: *EndSink = @ptrCast(@alignCast(ctx));
        self.status = code;
    }
};

test "I1: a pushed page that cannot be encoded ends the stream with a status" {
    harness.silenceEngineLogs();
    var h = try harness.Harness.init(testing.allocator);
    defer h.deinit();
    const user_mgmt = geode.user_management;
    const auth_was_enabled = user_mgmt.isAuthEnabled();
    user_mgmt.setAuthEnabled(false);
    defer user_mgmt.setAuthEnabled(auth_was_enabled);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const ga = arena.allocator();
    var sessions = grpc.SessionStore.init(ga, .{});
    defer sessions.deinit();
    grpc.setSessionStore(&sessions);
    defer grpc.setSessionStore(null);
    const sid = try sessions.createSession("", "", null, null, null, false, 0);
    const entry = sessions.getEntry(sid) orelse return error.SessionMissing;
    const req = try encodeProto(ga, schema.ExecuteRequest{ .session_id = sid, .query = "FOR n IN range(1, 1000) RETURN n", .params = .empty });
    var epoch: u64 = 0;
    _ = try grpc.handleExecute(req, ga, &epoch);

    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var end = EndSink{};
    const outcome = grpc.pushResultPages(entry, epoch, .{ .ctx = @ptrCast(&end), .writeFn = EndSink.write, .failFn = EndSink.fail }, failing.allocator());
    try testing.expectEqual(grpc.PushOutcome.build_failed, outcome);
    if (end.status == null or end.status.? == 0) {
        std.debug.print("I1: a page that could not be encoded left the stream to end with grpc-status 0\n", .{});
        return error.TruncatedAsSuccess;
    }
    try testing.expect(!entry.state.active_result);
}

/// A peer that fails or refuses a page, as `how` says.
const RefusingSink = struct {
    how: enum { broken, full },
    end: EndSink = .{},

    fn write(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *RefusingSink = @ptrCast(@alignCast(ctx));
        if (self.how == .broken) return error.ConnectionResetByPeer;
        return EndSink.write(@ptrCast(&self.end), bytes);
    }

    fn window(ctx: *anyopaque) i64 {
        const self: *RefusingSink = @ptrCast(@alignCast(ctx));
        // Room for an error, none for a page of 128 rows.
        return if (self.how == .full) 300 else std.math.maxInt(i32);
    }

    fn fail(ctx: *anyopaque, code: u8, message: []const u8) void {
        const self: *RefusingSink = @ptrCast(@alignCast(ctx));
        EndSink.fail(@ptrCast(&self.end), code, message);
    }
};

test "R3-1: a page the peer does not take ends the stream with a status and fails the transaction" {
    harness.silenceEngineLogs();
    var h = try harness.Harness.init(testing.allocator);
    defer h.deinit();
    const ga = std.heap.c_allocator;
    _ = geode.txn_undo_log.getGlobalUndoLog(ga);
    const user_mgmt = geode.user_management;
    const auth_was_enabled = user_mgmt.isAuthEnabled();
    user_mgmt.setAuthEnabled(false);
    defer user_mgmt.setAuthEnabled(auth_was_enabled);
    var sessions = grpc.SessionStore.init(ga, .{});
    defer sessions.deinit();
    grpc.setSessionStore(&sessions);
    defer grpc.setSessionStore(null);

    for ([_]RefusingSink{ .{ .how = .broken }, .{ .how = .full } }) |template| {
        var sink = template;
        const sid = try sessions.createSession("", "", null, null, null, false, 0);
        const entry = sessions.getEntry(sid) orelse return error.SessionMissing;
        var pair = try H2Pair.init(testing.allocator);
        defer pair.deinit();
        _ = try pair.execute(ga, sid, "START TRANSACTION", 1);
        _ = try pair.execute(ga, sid, "CREATE (:Kept {i: 1})", 3);
        const req = try encodeProto(ga, schema.ExecuteRequest{ .session_id = sid, .query = "FOR n IN range(1, 1000) RETURN n", .params = .empty });
        var epoch: u64 = 0;
        _ = try grpc.handleExecute(req, ga, &epoch);
        const outcome = grpc.pushResultPages(entry, epoch, .{ .ctx = @ptrCast(&sink), .writeFn = RefusingSink.write, .windowFn = RefusingSink.window, .failFn = RefusingSink.fail }, testing.allocator);
        std.debug.print("R3-1: {s} peer: outcome {s}, grpc-status {?d}, error pages {d}\n", .{ @tagName(sink.how), @tagName(outcome), sink.end.status, sink.end.errors });
        try testing.expectEqual(if (sink.how == .full) grpc.PushOutcome.window_exhausted else .write_failed, outcome);
        const after = try pair.execute(ga, sid, "MATCH (o:Kept) RETURN o.i", 5);
        testing.expectEqualStrings("25P02", &(after.code orelse "(ok).".*)) catch |err| {
            std.debug.print("R3-1: the transaction of the result that was not sent went on\n", .{});
            return err;
        };
        try testing.expect((sink.end.status orelse 0) != 0);
        if (sink.how == .full) try testing.expectEqual(@as(usize, 1), sink.end.errors);
        _ = try pair.execute(ga, sid, "ROLLBACK", 7);
        const left = try pair.execute(ga, sid, "MATCH (o:Kept) RETURN o.i", 9);
        try testing.expectEqual(Streamed{ .rows = 0, .final = true, .status = 0 }, left);
    }
}

test "I1: a gRPC result past the page bound is an error on the wire" {
    if (comptime !util.grpc_plaintext_served or builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    const listen = try util.formatAddr(a, try util.getRandomTcpPort());
    defer a.free(listen);
    var srv = try Server.start(&.{ "--listen-grpc", listen }, &.{"GEODE_GRPC_ALLOW_PLAINTEXT_FALLBACK=1"});
    defer srv.stop();
    var client = try util.GrpcProtoClient.connect(a, listen);
    defer client.deinit();
    var hello = try client.hello(a, util.defaultUsername(), util.defaultPassword());
    defer hello.deinit(a);
    try testing.expect(hello.success);

    // 1000 pages of 128 rows is the bound.
    for ([_]struct { rows: usize, whole: bool }{ .{ .rows = 128_000, .whole = true }, .{ .rows = 130_000, .whole = false } }) |case| {
        var q_buf: [64]u8 = undefined;
        const req = try encodeProto(a, schema.ExecuteRequest{
            .session_id = client.session_id,
            .query = try std.fmt.bufPrint(&q_buf, "FOR n IN range(0, {d}) RETURN n", .{case.rows}),
            .params = .empty,
        });
        defer a.free(req);
        const id = try client.stream_ids.take();
        try h2.sendRequest(a, client.stream, h2.execute_method_path, req, id);
        const got = try readStreamed(client.stream, id);
        std.debug.print("I1: {d} rows asked, {d} sent, final {}, error {s}, grpc-status {?d}\n", .{ case.rows, got.rows, got.final, if (got.code) |*code| code else "(none)", got.status });
        if (case.whole) {
            try testing.expectEqual(Streamed{ .rows = case.rows, .final = true, .status = 0 }, got);
        } else {
            if (got.code == null and got.status == 0) return error.TruncatedAsSuccess;
            try testing.expectEqualStrings("54000", &(got.code orelse return error.NoErrorPayload));
            try testing.expectEqual(@as(?u8, 8), got.status);
        }
    }
}

test "R3-8: a result past the page bound undoes its statement, or says what is stored" {
    if (comptime !util.grpc_plaintext_served or builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    const listen = try util.formatAddr(a, try util.getRandomTcpPort());
    defer a.free(listen);
    var srv = try Server.start(&.{ "--listen-grpc", listen }, &.{"GEODE_GRPC_ALLOW_PLAINTEXT_FALLBACK=1"});
    defer srv.stop();
    var client = try util.GrpcProtoClient.connect(a, listen);
    defer client.deinit();
    var hello = try client.hello(a, util.defaultUsername(), util.defaultPassword());
    defer hello.deinit(a);
    try testing.expect(hello.success);
    const Run = struct {
        fn run(cl: *util.GrpcProtoClient, query: []const u8) !Streamed {
            const req = try encodeProto(testing.allocator, schema.ExecuteRequest{ .session_id = cl.session_id, .query = query, .params = .empty });
            defer testing.allocator.free(req);
            const id = try cl.stream_ids.take();
            try h2.sendRequest(testing.allocator, cl.stream, h2.execute_method_path, req, id);
            return readStreamed(cl.stream, id);
        }
    };
    try testing.expectEqual(@as(?[5]u8, null), (try Run.run(&client, "CREATE (:One {v: 0})")).code);
    const rows = "FOR x IN range(1, 130001) RETURN x";
    const and_rows = "RETURN n.v AS x UNION ALL WITH 1 AS w " ++ rows;
    // `sent`: rows went out before the bound was met, so the stream fails. An
    // undone statement has no result: its error is the whole answer, as any
    // statement's that fails.
    const Case = struct { query: []const u8, stored: bool, v: []const u8, sent: bool };
    var wrong: usize = 0;
    for ([_]Case{
        // One statement: undone, whole.
        .{ .query = "MATCH (n:One) SET n.v = 40 " ++ and_rows, .stored = false, .v = "0", .sent = false },
        // The change has committed when the result turns out too large.
        .{ .query = "MATCH (n:One) SET n.v = 41; " ++ rows, .stored = true, .v = "41", .sent = true },
        .{ .query = "MATCH (n:One) SET n.v = 42; MATCH (n:One) SET n.w = 1 " ++ and_rows, .stored = true, .v = "42", .sent = false },
        // Nothing changed.
        .{ .query = rows, .stored = false, .v = "42", .sent = true },
    }) |case| {
        const t0 = nowMs();
        const got = try Run.run(&client, case.query);
        var q_buf: [96]u8 = undefined;
        const now = try Run.run(&client, try std.fmt.bufPrint(&q_buf, "MATCH (n:One) WHERE n.v = {s} AND n.w IS NULL RETURN n.v", .{case.v}));
        std.debug.print("R3-8: {s}: error {s}, says stored {}, v is {s}: {}, rows {d}, grpc-status {?d}, {d} ms\n", .{ case.query, if (got.code) |*code| code else "(none)", got.stored, case.v, now.rows == 1, got.rows, got.status, nowMs() - t0 });
        if (got.final or (got.rows > 0) != case.sent) wrong += 1;
        if ((got.status orelse return error.NoGrpcStatus) != @as(u8, if (case.sent) 8 else 0)) wrong += 1;
        if (!std.mem.eql(u8, &(got.code orelse "00000".*), "54000")) wrong += 1;
        if (got.stored != case.stored or now.rows != 1) wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

// --- SI-2 ------------------------------------------------------------------

fn encodeProto(allocator: std.mem.Allocator, msg: anytype) ![]u8 {
    var aw: std.Io.Writer.Allocating = try .initCapacity(allocator, 256);
    defer aw.deinit();
    try protobuf.encode(&aw.writer, allocator, msg);
    return allocator.dupe(u8, aw.written());
}

/// The directory of `graph`, from the registry file of `data_dir`.
fn graphDir(a: std.mem.Allocator, data_dir: []const u8, graph: []const u8) !?[]const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io(), data_dir, .{ .iterate = true });
    defer dir.close(io());
    // An entry is the name's length (u32), the name and the uuid.
    const entry = try std.fmt.allocPrint(a, "....{s}", .{graph});
    std.mem.writeInt(u32, entry[0..4], @intCast(graph.len), .little);
    var it = dir.iterate();
    while (try it.next(io())) |file| {
        if (file.kind != .file) continue;
        const bytes = dir.readFileAlloc(io(), file.name, a, .limited(16 << 20)) catch continue;
        if (!std.mem.startsWith(u8, bytes, "GEODREG1")) continue;
        const at = (std.mem.indexOf(u8, bytes, entry) orelse continue) + entry.len;
        return try std.fmt.allocPrint(a, "{s}/{s}", .{ data_dir, &std.fmt.bytesToHex(bytes[at..][0..16].*, .lower) });
    }
    return null;
}

/// The audit log of `graph`; "" when it has none, or no record about it.
fn auditLogOf(a: std.mem.Allocator, data_dir: []const u8, graph: []const u8) ![]const u8 {
    const path = try std.fmt.allocPrint(a, "{s}/audit.jsonl", .{(try graphDir(a, data_dir, graph)) orelse return error.GraphNotInRegistry});
    const text = std.Io.Dir.cwd().readFileAlloc(io(), path, a, .limited(16 << 20)) catch return "";
    const about = try std.fmt.allocPrint(a, "\"graph\":\"{s}\"", .{graph});
    return if (std.mem.indexOf(u8, text, about) != null) text else "";
}

/// The graph directories (a uuid in hex) under `data_dir`.
fn graphDirs(a: std.mem.Allocator, data_dir: []const u8) ![]const []const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io(), data_dir, .{ .iterate = true });
    defer dir.close(io());
    var out: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io())) |entry| {
        if (entry.kind == .directory and entry.name.len == 32) try out.append(a, try a.dupe(u8, entry.name));
    }
    return out.items;
}

/// One client on either transport; `run` returns the SQLSTATE of the answer,
/// or null for a statement that succeeded.
const AuditClient = union(enum) {
    quic: *util.QuicProtoClient,
    grpc: *util.GrpcProtoClient,

    fn run(self: AuditClient, a: std.mem.Allocator, query: []const u8, read_only: bool) !?[5]u8 {
        switch (self) {
            .quic => |client| {
                try client.writeMessage(.{ .execute = .{ .session_id = client.session_id, .query = query, .params = .empty, .read_only = read_only } });
                // The PING is answered once the statement is over.
                try client.writeMessage(.{ .ping = .{} });
                var code: ?[5]u8 = null;
                while (true) {
                    const packet = try client.readPacketWait(a, .{ .deadline_ms = 60_000 });
                    switch (packet.quic orelse continue) {
                        .ping => return code,
                        .execute => |r| if (r.payload) |payload| if (payload == .@"error") {
                            code = payload.@"error".code[0..5].*;
                        },
                        else => {},
                    }
                }
            },
            .grpc => |client| {
                const req = try encodeProto(a, schema.ExecuteRequest{ .session_id = client.session_id, .query = query, .params = .empty, .read_only = read_only });
                const id = try client.stream_ids.take();
                try h2.sendRequest(a, client.stream, h2.execute_method_path, req, id);
                return (try readStreamed(client.stream, id)).code;
            },
        }
    }
};

const AuditCase = struct {
    query: []const u8,
    /// Changes data, and is not refused before it runs.
    runs_a_write: bool = false,
    read_only: bool = false,
    result: []const u8 = "success",
    kind: []const u8 = "",
    rows: ?[]const u8 = null,
};

fn detail(record: std.json.Value, key: []const u8) ?[]const u8 {
    const v = record.object.get("details").?.object.get(key) orelse return null;
    return v.string;
}

/// The records of each numbered statement in `text`, in the statements' order.
fn statementsOf(a: std.mem.Allocator, text: []const u8) ![]const []const std.json.Value {
    var by_number: std.StringArrayHashMapUnmanaged(std.ArrayList(std.json.Value)) = .empty;
    for (try recordsOf(a, text)) |r| {
        const at = try by_number.getOrPutValue(a, detail(r, "statement") orelse continue, .empty);
        try at.value_ptr.append(a, r);
    }
    by_number.sort(struct {
        keys: []const []const u8,
        pub fn lessThan(c2: @This(), x: usize, y: usize) bool {
            return std.mem.lessThan(u8, c2.keys[x], c2.keys[y]);
        }
    }{ .keys = by_number.keys() });
    const out = try a.alloc([]const std.json.Value, by_number.count());
    for (out, by_number.values()) |*o, list| o.* = list.items;
    return out;
}

/// The records of a log, DIGEST and KEY_EPOCH ones left out.
fn recordsOf(a: std.mem.Allocator, text: []const u8) ![]const std.json.Value {
    var out: std.ArrayList(std.json.Value) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const r = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        const kind = r.object.get("event_type").?.string;
        if (std.mem.eql(u8, kind, "DIGEST") or std.mem.eql(u8, kind, "system_event")) continue;
        try out.append(a, r);
    }
    return out.items;
}

test "SI-2, I4: a statement on an audited graph leaves the same records on both transports, and never its text" {
    if (comptime !util.grpc_plaintext_served or builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const listen = try util.formatAddr(aa, try util.getRandomTcpPort());
    var srv = try Server.start(&.{ "--listen-grpc", listen }, &.{ "GEODE_GRPC_ALLOW_PLAINTEXT_FALLBACK=1", "GEODE_AUDIT_GRAPHS=default, no_such_graph" });
    defer srv.stop();
    var quic = try util.QuicProtoClient.connect(a, srv.addr);
    defer quic.deinit();
    var quic_hello = try quic.hello(a, util.defaultUsername(), util.defaultPassword());
    defer quic_hello.deinit(a);
    var rpc = try util.GrpcProtoClient.connect(a, listen);
    defer rpc.deinit();
    var rpc_hello = try rpc.hello(a, util.defaultUsername(), util.defaultPassword());
    defer rpc_hello.deinit(a);

    var shapes: [2][]const u8 = undefined;
    var before: usize = 0;
    for ([_]AuditClient{ .{ .quic = &quic }, .{ .grpc = &rpc } }, &shapes, "QG") |client, *shape, t| {
        const q = struct {
            fn fmt(al: std.mem.Allocator, tag: u8, comptime text: []const u8) []const u8 {
                const out = al.dupe(u8, text) catch unreachable;
                std.mem.replaceScalar(u8, out, '~', tag);
                return out;
            }
        }.fmt;
        const cases = [_]AuditCase{
            .{ .query = q(aa, t, "CREATE (:Au~ {name: 'lit-~-1'})"), .runs_a_write = true },
            .{ .query = q(aa, t, "MERGE (:Au~ {name: 'lit-~-2'})"), .runs_a_write = true },
            .{ .query = q(aa, t, "MATCH (n:Au~) WHERE n.name = 'lit-~-1' RETURN n.name"), .rows = "1" },
            .{ .query = q(aa, t, "MATCH (n:Au~) RETURN count(n) AS c"), .rows = "1" },
            .{ .query = q(aa, t, "MATCH (x:Au~ {name: 'lit-~-1'}), (y:Au~ {name: 'lit-~-2'}) CREATE (x)-[:Rel~]->(y)"), .runs_a_write = true },
            .{ .query = q(aa, t, "MATCH (n:Au~ {name: 'lit-~-1'}) SET n.v = 47114711"), .runs_a_write = true },
            .{ .query = q(aa, t, "CREATE (:Au~ {name: 'lit-~-3'})"), .read_only = true, .result = "failure" },
            .{ .query = q(aa, t, "MATCH (n:Au~ RETURN 'lit-~-4'"), .result = "error_", .kind = "Unparsed" },
            .{ .query = q(aa, t, "MATCH (n:Au~) RETURN 1 / 0 AS lit"), .result = "error_" },
            // A password that no keyword gives away.
            .{ .query = q(aa, t, "ALTER USER lit~ SET PASSWROD 'lit-~-5'"), .result = "error_", .kind = "Unparsed" },
            .{ .query = q(aa, t, "CREATE USER lit~ SET PASSWORD 'Passw0rd lit-~- Horse Battery'"), .runs_a_write = true, .kind = "CreateUser" },
        };
        var codes: [cases.len]?[5]u8 = undefined;
        for (cases, &codes) |case, *code| code.* = try client.run(aa, case.query, case.read_only);
        // The last record of a gRPC call may still be on its way.
        _ = try client.run(aa, "RETURN 1 AS fence", false);

        const text = try auditLogOf(aa, srv.data_dir, "default");
        if (text.len == 0) {
            std.debug.print("I4: no audit log holds a record about the graph 'default'\n", .{});
            return error.NoAuditLog;
        }
        for ([_][]const u8{ "lit-", "47114711", "Passw0rd", "MATCH", "RETURN" }) |never| {
            if (std.mem.indexOf(u8, text, never) != null) {
                std.debug.print("I4: the audit log holds '{s}'\n", .{never});
                return error.StatementTextInAuditLog;
            }
        }
        var out: std.ArrayList(u8) = .empty;
        const statements = try statementsOf(aa, text);
        if (statements.len != before + cases.len + 1) {
            std.debug.print("R3-3: {d} statements were sent, {d} are recorded with a number\n", .{ before + cases.len + 1, statements.len });
            return error.StatementsNotNumbered;
        }
        defer before = statements.len;
        for (cases, codes, statements[before..][0..cases.len]) |case, code, records| {
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(case.query, &digest, .{});
            const hex = std.fmt.bytesToHex(digest, .lower);
            if (std.mem.indexOf(u8, text, &hex) != null or std.mem.indexOf(u8, text, "sha256\"") != null) {
                std.debug.print("R3-3: the log holds a hash of '{s}'\n", .{case.query});
                return error.StatementHashInAuditLog;
            }
            var started: ?i64 = null;
            var finished: ?i64 = null;
            for (records) |r| {
                const action = r.object.get("action").?.string;
                const seq = r.object.get("seq_no").?.integer;
                if (std.mem.eql(u8, detail(r, "phase").?, "started")) {
                    started = seq;
                    try testing.expectEqualStrings("partial", r.object.get("result").?.string);
                    continue;
                }
                try testing.expectEqual(@as(?i64, null), finished);
                finished = seq;
                if (case.rows) |n| try testing.expectEqualStrings(n, detail(r, "rows") orelse "(none)");
                testing.expectEqualStrings(case.result, r.object.get("result").?.string) catch |err| {
                    std.debug.print("I4: '{s}' was recorded otherwise\n", .{case.query});
                    return err;
                };
                try testing.expectEqualStrings(util.defaultUsername(), detail(r, "username").?);
                try testing.expectEqualStrings("default", r.object.get("resource").?.object.get("graph").?.string);
                const session = r.object.get("session").?.string;
                try testing.expectEqual(@as(usize, 16), session.len);
                if (code) |*c5| {
                    try testing.expectEqualStrings(c5, detail(r, "sqlstate").?);
                } else {
                    try testing.expectEqual(@as(?[]const u8, null), detail(r, "sqlstate"));
                }
                if (case.kind.len > 0) try testing.expectEqualStrings(case.kind, action);
                if (std.mem.eql(u8, case.kind, "Unparsed")) try testing.expectEqualStrings("", detail(r, "changes").?);
                try out.print(aa, "{s} [{s}] {s} {s} {s}\n", .{ action, detail(r, "changes").?, r.object.get("event_type").?.string, r.object.get("result").?.string, detail(r, "sqlstate") orelse "" });
            }
            if (finished == null or (started != null) != case.runs_a_write or (started != null and started.? >= finished.?)) {
                std.debug.print("I4: '{s}': started {?d}, finished {?d}\n", .{ case.query, started, finished });
                return error.MissingRecord;
            }
        }
        try testing.expect(std.mem.indexOf(u8, text, if (t == 'Q') quic.session_id else rpc.session_id) == null);
        shape.* = out.items;
    }
    testing.expectEqualStrings(shapes[0], shapes[1]) catch |err| {
        std.debug.print("I4: QUIC (first) and gRPC (second) record the same statements differently\n", .{});
        return err;
    };
    const log = try srv.handle.readLogTail(aa, 4 << 20);
    try testing.expect(std.mem.indexOf(u8, log, "no_such_graph") != null);
}

/// The transactions of a log in the order they began: "Begin,CREATE...,"
/// one line each, with results and reasons.
fn transactionsOf(a: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var by_number: std.StringArrayHashMapUnmanaged(std.ArrayList(u8)) = .empty;
    for (try recordsOf(a, text)) |r| {
        const at = try by_number.getOrPutValue(a, detail(r, "transaction") orelse continue, .empty);
        const action = r.object.get("action").?.string;
        if (at.value_ptr.items.len > 0) try at.value_ptr.append(a, ' ');
        try at.value_ptr.print(a, "{s}:{s}", .{ if (std.mem.startsWith(u8, action, "Transaction")) action["Transaction".len..] else action, r.object.get("result").?.string });
        if (detail(r, "reason")) |why| try at.value_ptr.print(a, "({s})", .{why});
    }
    const out = try a.alloc([]const u8, by_number.count());
    for (out, by_number.values()) |*o, list| o.* = list.items;
    return out;
}

test "R3-4: a transaction's statements name it, and its end is recorded whoever ends it" {
    if (comptime !util.grpc_plaintext_served or builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const listen = try util.formatAddr(aa, try util.getRandomTcpPort());
    var srv = try Server.start(&.{ "--listen-grpc", listen }, &.{ "GEODE_GRPC_ALLOW_PLAINTEXT_FALLBACK=1", "GEODE_AUDIT_GRAPHS=default" });
    defer srv.stop();
    {
        var quic = try util.QuicProtoClient.connect(a, srv.addr);
        defer quic.deinit();
        var hello = try quic.hello(a, util.defaultUsername(), util.defaultPassword());
        defer hello.deinit(a);
        const on: AuditClient = .{ .quic = &quic };
        const none: ?[5]u8 = null;
        // 1: the messages, rolled back.
        var b1 = try quic.begin(a);
        defer b1.deinit(a);
        try testing.expectEqual(none, try on.run(aa, "CREATE (:Undone)", false));
        try testing.expect(try quic.rollback(a));
        // 2: the messages, committed, a savepoint in between.
        var b2 = try quic.begin(a);
        defer b2.deinit(a);
        try testing.expectEqual(none, try on.run(aa, "CREATE (:Done)", false));
        try testing.expect(try quic.savepoint(a, "secretsavepoint"));
        try testing.expectEqual(none, try on.run(aa, "CREATE (:HalfUndone)", false));
        try testing.expect(try quic.rollbackTo(a, "secretsavepoint"));
        try testing.expect(try quic.commit(a));
        // 3, 4: the statements.
        for ([_][]const u8{ "COMMIT", "ROLLBACK" }) |how| {
            try testing.expectEqual(none, try on.run(aa, "START TRANSACTION", false));
            try testing.expectEqual(none, try on.run(aa, "CREATE (:ByStatement)", false));
            try testing.expectEqual(none, try on.run(aa, how, false));
        }
        // 5: a statement that fails.
        var b5 = try quic.begin(a);
        defer b5.deinit(a);
        try testing.expectEqual(none, try on.run(aa, "CREATE (:Undone)", false));
        try testing.expect((try on.run(aa, "RETURN 1 / 0 AS x", false)) != null);
        _ = try quic.rollback(a);
        // 6: a client that goes away.
        var b6 = try quic.begin(a);
        defer b6.deinit(a);
        try testing.expectEqual(none, try on.run(aa, "CREATE (:Undone)", false));
    }
    {
        var rpc = try util.GrpcProtoClient.connect(a, listen);
        defer rpc.deinit();
        var hello = try rpc.hello(a, util.defaultUsername(), util.defaultPassword());
        defer hello.deinit(a);
        const on: AuditClient = .{ .grpc = &rpc };
        // 7, 8
        for ([_][]const u8{ "COMMIT", "ROLLBACK" }) |how| {
            for ([_][]const u8{ "START TRANSACTION", "CREATE (:ByStatement)", how }) |query| {
                try testing.expectEqual(@as(?[5]u8, null), try on.run(aa, query, false));
            }
        }
    }
    const wanted = [_][]const u8{
        "Begin:success Create:partial Create:success Rollback:success(rollback)",
        "Begin:success Create:partial Create:success Savepoint:success Create:partial Create:success RollbackToSavepoint:success Commit:partial Commit:success",
        "Begin:success StartTransaction:success Create:partial Create:success Commit:partial Commit:success Commit:success",
        "Begin:success StartTransaction:success Create:partial Create:success Rollback:success(rollback) Rollback:success",
        "Begin:success Create:partial Create:success Rollback:error_(statement_failed) Query:error_",
        "Begin:success Create:partial Create:success Rollback:error_(disconnect)",
        "Begin:success StartTransaction:success Create:partial Create:success Commit:partial Commit:success Commit:success",
        "Begin:success StartTransaction:success Create:partial Create:success Rollback:success(rollback) Rollback:success",
    };
    var got: []const []const u8 = &.{};
    var text: []const u8 = "";
    for (0..100) |_| {
        text = try auditLogOf(aa, srv.data_dir, "default");
        got = try transactionsOf(aa, text);
        if (got.len == wanted.len and std.mem.endsWith(u8, got[5], ")")) break;
        sleepMs(100); // The disconnect takes the server a moment.
    }
    for (got, 0..) |g, i| std.debug.print("R3-4: {d}: {s}\n", .{ i + 1, g });
    try testing.expectEqual(wanted.len, got.len);
    for (wanted, got) |w, g| try testing.expectEqualStrings(w, g);
    try testing.expect(std.mem.indexOf(u8, text, "secretsavepoint") == null);
}

test "R3-4: a transaction its time limit ends says so" {
    if (comptime !util.grpc_plaintext_served or builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const listen = try util.formatAddr(aa, try util.getRandomTcpPort());
    var srv = try Server.start(&.{ "--listen-grpc", listen, "--idle-in-transaction-timeout", "0", "--transaction-timeout", "1500" }, &.{ "GEODE_GRPC_ALLOW_PLAINTEXT_FALLBACK=1", "GEODE_AUDIT_GRAPHS=default" });
    defer srv.stop();
    var quic = try util.QuicProtoClient.connect(a, srv.addr);
    defer quic.deinit();
    var hello = try quic.hello(a, util.defaultUsername(), util.defaultPassword());
    defer hello.deinit(a);
    var rpc = try util.GrpcProtoClient.connect(a, listen);
    defer rpc.deinit();
    var rpc_hello = try rpc.hello(a, util.defaultUsername(), util.defaultPassword());
    defer rpc_hello.deinit(a);
    // A graph has no log before its first write.
    try testing.expectEqual(@as(?[5]u8, null), try (AuditClient{ .quic = &quic }).run(aa, "CREATE (:First)", false));
    // The session of the first stays, that of the second is closed.
    const reasons = [_][]const u8{ "transaction_timeout", "session_timeout" };
    for ([_]AuditClient{ .{ .quic = &quic }, .{ .grpc = &rpc } }, 1..) |on, n| {
        for ([_][]const u8{ "START TRANSACTION", "CREATE (:Undone)" }) |query| {
            try testing.expectEqual(@as(?[5]u8, null), try on.run(aa, query, false));
        }
        var got: []const []const u8 = &.{};
        for (0..100) |_| {
            got = try transactionsOf(aa, try auditLogOf(aa, srv.data_dir, "default"));
            if (got.len == n and std.mem.endsWith(u8, got[n - 1], ")")) break;
            sleepMs(100);
        }
        try testing.expectEqual(n, got.len);
        const want = try std.fmt.allocPrint(aa, "Begin:success StartTransaction:success Create:partial Create:success Rollback:error_({s})", .{reasons[n - 1]});
        try testing.expectEqualStrings(want, got[n - 1]);
    }
}

/// An in-process session (gRPC handlers) on a store whose graph "fin" is audited.
const FinSession = struct {
    h: harness.Harness,
    sessions: *grpc.SessionStore,
    sid: []const u8,

    const ga = std.heap.c_allocator;

    fn init() !FinSession {
        harness.silenceEngineLogs();
        _ = geode.txn_undo_log.getGlobalUndoLog(ga);
        const h = try harness.Harness.init(testing.allocator);
        const adapter = graph_store.getGlobalAdapter() orelse return error.NoAdapter;
        adapter.audit_graphs = "fin";
        const sessions = try ga.create(grpc.SessionStore);
        sessions.* = grpc.SessionStore.init(ga, .{});
        grpc.setSessionStore(sessions);
        const sid = try sessions.createSession("root", "", .Admin, null, null, false, 0);
        return .{ .h = h, .sessions = sessions, .sid = sid };
    }

    fn deinit(self: *FinSession) void {
        grpc.setSessionStore(null);
        self.sessions.deinit();
        ga.destroy(self.sessions);
        if (graph_store.getGlobalAdapter()) |adapter| adapter.audit_graphs = "";
        self.h.deinit();
    }

    fn run(self: *FinSession, a: std.mem.Allocator, query: []const u8) !?schema.ExecutionResponse {
        const req = try encodeProto(ga, schema.ExecuteRequest{ .session_id = self.sid, .query = query, .params = .empty });
        defer ga.free(req);
        const bytes = try grpc.handleExecute(req, ga, null);
        defer ga.free(bytes);
        var reader: std.Io.Reader = .fixed(try a.dupe(u8, bytes));
        return try protobuf.decode(schema.ExecutionResponse, &reader, a);
    }

    fn code(self: *FinSession, a: std.mem.Allocator, query: []const u8) ![]const u8 {
        const resp = (try self.run(a, query)) orelse return "";
        const payload = resp.payload orelse return "";
        return if (payload == .@"error") payload.@"error".code else "";
    }

    fn log(graph: []const u8) !*audit.AuditLogger {
        const adapter = graph_store.getGlobalAdapter() orelse return error.NoAdapter;
        return (try adapter.getOrCreateGraph(graph)).audit_logger orelse error.NotAudited;
    }

    /// The log's disk is full from here on.
    fn fill(logger: *audit.AuditLogger) !void {
        const full = try std.Io.Dir.cwd().openFile(io(), "/dev/full", .{ .mode = .read_write });
        const old = logger.file;
        logger.file = full;
        if (old) |f| f.close(io());
    }
};

test "R3-4: a COMMIT that cannot be recorded does not commit" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var s = try FinSession.init();
    defer s.deinit();
    const ga = FinSession.ga;
    try testing.expectEqualStrings("", try s.code(aa, "CREATE GRAPH fin"));
    try testing.expectEqualStrings("", try s.code(aa, "USE GRAPH fin"));
    // The COMMIT message, then the statement.
    for ([_]bool{ true, false }) |by_message| {
        try testing.expectEqualStrings("", try s.code(aa, "START TRANSACTION"));
        try testing.expectEqualStrings("", try s.code(aa, "CREATE (:Lost {id: 1})"));
        const logger = try FinSession.log("fin");
        const file = logger.file.?;
        logger.file = try std.Io.Dir.cwd().openFile(io(), "/dev/full", .{ .mode = .read_write });
        const message = if (by_message) blk: {
            const req = try encodeProto(ga, schema.CommitRequest{ .session_id = s.sid });
            defer ga.free(req);
            const bytes = try grpc.handleCommit(req, ga);
            defer ga.free(bytes);
            var reader: std.Io.Reader = .fixed(try aa.dupe(u8, bytes));
            const resp = try protobuf.decode(schema.CommitResponse, &reader, aa);
            if (resp.success) {
                std.debug.print("R3-4: a COMMIT that could not be recorded succeeded\n", .{});
                return error.UnrecordedCommit;
            }
            break :blk resp.@"error".?.message;
        } else blk: {
            const resp = (try s.run(aa, "COMMIT")).?.payload.?;
            if (resp != .@"error") return error.UnrecordedCommit;
            try testing.expectEqualStrings("58000", resp.@"error".code);
            break :blk resp.@"error".message;
        };
        try testing.expect(std.mem.indexOf(u8, message, "rolled back") != null);
        logger.file.?.close(io());
        logger.file = file;
        const adapter = graph_store.getGlobalAdapter().?;
        try testing.expectEqual(@as(u64, 0), try adapter.nodeCount("fin"));
        try testing.expect(!s.sessions.getEntry(s.sid).?.state.in_txn);
    }
}

test "R3-5: moving to a graph, and the time series, are recorded where they happen" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var srv = try Server.start(&.{}, &.{"GEODE_AUDIT_GRAPHS=fin,default"});
    defer srv.stop();
    var client = try util.QuicProtoClient.connect(a, srv.addr);
    defer client.deinit();
    var h = try client.hello(a, util.defaultUsername(), util.defaultPassword());
    defer h.deinit(a);
    const on: AuditClient = .{ .quic = &client };
    for ([_][]const u8{
        "CREATE GRAPH fin",
        "CREATE GRAPH other",
        "USE GRAPH other",
        "CALL geode.ts.insert(7, 'temp', 1000, 21)",
        "CREATE INDEX words FOR (n:Doc) ON (n.body) USING fulltext",
        "USE GRAPH fin",
    }) |query| {
        const code = try on.run(aa, query, false);
        if (code) |*c5| {
            std.debug.print("R3-5: '{s}' answered {s}\n", .{ query, c5 });
            return error.StatementFailed;
        }
    }
    const fin = try auditLogOf(aa, srv.data_dir, "fin");
    const default_log = try auditLogOf(aa, srv.data_dir, "default");
    var moved = false;
    for (try recordsOf(aa, fin)) |r| moved = moved or std.mem.eql(u8, r.object.get("action").?.string, "UseGraph");
    var inserted = false;
    for (try recordsOf(aa, default_log)) |r| inserted = inserted or (std.mem.eql(u8, r.object.get("action").?.string, "Call") and std.mem.eql(u8, r.object.get("result").?.string, "success"));
    std.debug.print("R3-5: USE GRAPH recorded in its graph: {}, geode.ts.insert recorded in default: {}\n", .{ moved, inserted });
    try testing.expect(moved);
    try testing.expect(inserted);
}

/// The logs kept of dropped graphs.
fn droppedLogs(a: std.mem.Allocator, data_dir: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const all = try std.fmt.allocPrint(a, "{s}/dropped_audit", .{data_dir});
    var dir = std.Io.Dir.cwd().openDir(io(), all, .{ .iterate = true }) catch return out.items;
    defer dir.close(io());
    var it = dir.iterate();
    while (try it.next(io())) |entry| {
        const path = try std.fmt.allocPrint(a, "{s}/audit.jsonl", .{entry.name});
        const stat = try dir.statFile(io(), path, .{});
        try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
        try out.append(a, try dir.readFileAlloc(io(), path, a, .limited(16 << 20)));
    }
    return out.items;
}

test "R3-2: the log of a dropped or replaced graph is kept, and the security log says who dropped it" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var srv = try Server.start(&.{}, &.{"GEODE_AUDIT_GRAPHS=fin"});
    defer srv.stop();
    {
        var client = try util.QuicProtoClient.connect(a, srv.addr);
        defer client.deinit();
        var h = try client.hello(a, util.defaultUsername(), util.defaultPassword());
        defer h.deinit(a);
        const on: AuditClient = .{ .quic = &client };
        for ([_][]const u8{
            "CREATE GRAPH fin",
            "USE GRAPH fin",
            "CREATE (:First)",
            "CREATE OR REPLACE GRAPH fin",
            "CREATE (:Second)",
            "USE GRAPH default",
            "DROP GRAPH fin",
            "CREATE GRAPH fin",
        }) |query| {
            const code = try on.run(aa, query, false);
            if (code) |*c5| {
                std.debug.print("R3-2: '{s}' answered {s}\n", .{ query, c5 });
                return error.StatementFailed;
            }
        }
    }
    const kept = try droppedLogs(aa, srv.data_dir);
    std.debug.print("R3-2: {d} logs of dropped graphs kept\n", .{kept.len});
    try testing.expectEqual(@as(usize, 2), kept.len);
    for (kept) |text| {
        var wrote = false;
        for (try recordsOf(aa, text)) |r| wrote = wrote or std.mem.indexOf(u8, detail(r, "changes") orelse "", "create") != null;
        try testing.expect(wrote);
    }
    const security_dir = (try graphDir(aa, srv.data_dir, "__geode_security")) orelse return error.GraphNotInRegistry;
    const security = try std.Io.Dir.cwd().readFileAlloc(io(), try std.fmt.allocPrint(aa, "{s}/audit.jsonl", .{security_dir}), aa, .limited(16 << 20));
    var ddl: std.ArrayList(u8) = .empty;
    for (try recordsOf(aa, security)) |r| {
        const resource = r.object.get("resource").?.object;
        if (!std.mem.eql(u8, (resource.get("graph") orelse continue).string, "fin")) continue;
        try testing.expectEqualStrings(util.defaultUsername(), detail(r, "username").?);
        try ddl.print(aa, "{s}:{s} ", .{ r.object.get("action").?.string, r.object.get("result").?.string });
    }
    try testing.expectEqualStrings("CreateGraph:partial CreateGraph:success CreateGraph:partial CreateGraph:success DropGraph:partial DropGraph:success CreateGraph:partial CreateGraph:success ", ddl.items);
    // The directory is no graph's: the store opens with it there.
    try srv.restart(&.{"GEODE_AUDIT_GRAPHS=fin"});
    try testing.expectEqual(@as(usize, 2), (try droppedLogs(aa, srv.data_dir)).len);
}

test "R3-2: a graph is not dropped when its drop cannot be recorded or its log not kept" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var s = try FinSession.init();
    defer s.deinit();
    const adapter = graph_store.getGlobalAdapter().?;
    try testing.expectEqualStrings("", try s.code(aa, "CREATE GRAPH fin"));
    try testing.expectEqualStrings("", try s.code(aa, "USE GRAPH fin"));
    try testing.expectEqualStrings("", try s.code(aa, "CREATE (:Kept)"));
    try testing.expectEqualStrings("", try s.code(aa, "USE GRAPH default"));
    // A file where the directory of kept logs goes.
    const blocker = try std.fmt.allocPrint(aa, "{s}/dropped_audit", .{adapter.data_dir});
    (try std.Io.Dir.cwd().createFile(io(), blocker, .{})).close(io());
    for ([_][]const u8{ "DROP GRAPH fin", "CREATE OR REPLACE GRAPH fin" }) |ddl| {
        const code = try s.code(aa, ddl);
        std.debug.print("R3-2: '{s}' with a log that cannot be kept answered '{s}'\n", .{ ddl, code });
        try testing.expectEqualStrings("58030", code);
        try testing.expectEqual(@as(u64, 1), try adapter.nodeCount("fin"));
    }
    try std.Io.Dir.cwd().deleteFile(io(), blocker);
    _ = try adapter.getOrCreateGraph(graph_store.SECURITY_GRAPH_NAME);
    try FinSession.fill(try FinSession.log(graph_store.SECURITY_GRAPH_NAME));
    for ([_][]const u8{ "DROP GRAPH fin", "CREATE OR REPLACE GRAPH fin" }) |ddl| {
        try testing.expectEqualStrings("58000", try s.code(aa, ddl));
        try testing.expectEqual(@as(u64, 1), try adapter.nodeCount("fin"));
    }
}

/// `geode audit verify` on `path`: its exit code.
fn verifyLog(a: std.mem.Allocator, path: []const u8, extra: []const []const u8) !u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ geode_test_bin.geode_exe, "audit", "verify", "--require-digest", "--file", path });
    try argv.appendSlice(a, extra);
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const res = try std.process.run(a, threaded.io(), .{ .argv = argv.items });
    std.debug.print("R3-6: verify {s}: {s}\n", .{ if (extra.len > 0) extra[0] else "", res.stderr[0..@min(res.stderr.len, 400)] });
    return switch (res.term) {
        .exited => |code| code,
        else => error.VerifierCrashed,
    };
}

test "R3-6: the log rotates without losing a record, and stops its graph's statements at its limit" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const rotating = [_][]const u8{ "GEODE_AUDIT_GRAPHS=default", "GEODE_AUDIT_ROTATE_BYTES=8192", "GEODE_AUDIT_MAX_BYTES=" };
    var srv = try Server.start(&.{}, &rotating);
    defer srv.stop();
    const Login = struct {
        client: util.QuicProtoClient,
        hello: util.HelloResult,
        fn open(addr: []const u8) !@This() {
            var client = try util.QuicProtoClient.connect(testing.allocator, addr);
            errdefer client.deinit();
            const answer = try client.hello(testing.allocator, util.defaultUsername(), util.defaultPassword());
            return .{ .client = client, .hello = answer };
        }
        fn close(self: *@This()) void {
            self.hello.deinit(testing.allocator);
            self.client.deinit();
        }
    };
    for (0..2) |round| {
        if (round == 1) try srv.restart(&rotating);
        var on = try Login.open(srv.addr);
        defer on.close();
        for (0..40) |_| try testing.expectEqual(@as(?[5]u8, null), try (AuditClient{ .quic = &on.client }).run(aa, "CREATE (:R)", false));
    }
    const dir = (try graphDir(aa, srv.data_dir, "default")) orelse return error.GraphNotInRegistry;
    const log_path = try std.fmt.allocPrint(aa, "{s}/audit.jsonl", .{dir});
    const rotated = try rotatedFiles(aa, dir);
    std.debug.print("R3-6: {d} rotated files\n", .{rotated.len});
    try testing.expect(rotated.len >= 2);
    var created: usize = 0;
    var total: u64 = 0;
    for (rotated) |path| {
        const text = try std.Io.Dir.cwd().readFileAlloc(io(), path, aa, .limited(16 << 20));
        try testing.expect(text.len < 8192 + 4096);
        total += text.len;
        for (try recordsOf(aa, text)) |r| created += @intFromBool(std.mem.eql(u8, detail(r, "phase") orelse "", "started"));
    }
    const live = try std.Io.Dir.cwd().readFileAlloc(io(), log_path, aa, .limited(16 << 20));
    total += live.len;
    for (try recordsOf(aa, live)) |r| created += @intFromBool(std.mem.eql(u8, detail(r, "phase") orelse "", "started"));
    try testing.expectEqual(@as(usize, 80), created);
    const key = std.mem.trim(u8, try std.Io.Dir.cwd().readFileAlloc(io(), try std.fmt.allocPrint(aa, "{s}.pub", .{log_path}), aa, .limited(4096)), " \n");
    try testing.expectEqual(@as(u8, 0), try verifyLog(aa, log_path, &.{ "--pubkey", key }));

    // At the limit: an open transaction ends, nothing new begins.
    const max = try std.fmt.allocPrint(aa, "GEODE_AUDIT_MAX_BYTES={d}", .{total + 6000});
    try srv.restart(&.{ "GEODE_AUDIT_GRAPHS=default", "GEODE_AUDIT_ROTATE_BYTES=8192", max });
    var on = try Login.open(srv.addr);
    defer on.close();
    const client: AuditClient = .{ .quic = &on.client };
    try testing.expectEqual(@as(?[5]u8, null), try client.run(aa, "START TRANSACTION", false));
    var refused: ?[5]u8 = null;
    for (0..40) |_| {
        refused = try client.run(aa, "CREATE (:Limit)", false);
        if (refused != null) break;
    }
    try testing.expectEqualStrings("58000", &(refused orelse return error.LimitNotApplied));
    _ = try client.run(aa, "ROLLBACK", false);
    try testing.expectEqualStrings("58000", &((try client.run(aa, "MATCH (n:R) RETURN count(n) AS c", false)) orelse return error.ReadUnrecorded));
    try testing.expectEqual(@as(u8, 0), try verifyLog(aa, log_path, &.{ "--pubkey", key }));
    // Archived: it goes on, and the verifier says what is missing.
    for (rotated) |path| try std.Io.Dir.cwd().deleteFile(io(), path);
    sleepMs(1500);
    try testing.expectEqual(@as(?[5]u8, null), try client.run(aa, "CREATE (:Again)", false));
    try testing.expect(try verifyLog(aa, log_path, &.{ "--pubkey", key }) != 0);
    try testing.expectEqual(@as(u8, 0), try verifyLog(aa, log_path, &.{ "--allow-missing-start", "--pubkey", key }));
}

fn rotatedFiles(a: std.mem.Allocator, dir_path: []const u8) ![]const []const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io(), dir_path, .{ .iterate = true });
    defer dir.close(io());
    var out: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io())) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "audit.jsonl.")) continue;
        _ = std.fmt.parseInt(u64, entry.name["audit.jsonl.".len..], 10) catch continue;
        const stat = try dir.statFile(io(), entry.name, .{});
        try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(stat.permissions.toMode() & 0o777)));
        try out.append(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ dir_path, entry.name }));
    }
    return out.items;
}

test "I4: no graph is audited unless it is listed" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var srv = try Server.start(&.{}, &.{"GEODE_AUDIT_GRAPHS="});
    defer srv.stop();
    var client = try util.QuicProtoClient.connect(a, srv.addr);
    defer client.deinit();
    var h = try client.hello(a, util.defaultUsername(), util.defaultPassword());
    defer h.deinit(a);
    try testing.expectEqual(@as(?[5]u8, null), try (AuditClient{ .quic = &client }).run(aa, "CREATE (:NotAudited)", false));
    try testing.expectEqualStrings("", try auditLogOf(aa, srv.data_dir, "default"));
}

test "I4: an audited graph refuses changes it cannot record, and does not open without its log" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var srv = try Server.start(&.{}, &.{});
    defer srv.stop();
    var log_path: []const u8 = undefined;
    {
        var client = try util.QuicProtoClient.connect(a, srv.addr);
        defer client.deinit();
        var h = try client.hello(a, util.defaultUsername(), util.defaultPassword());
        defer h.deinit(a);
        const on: AuditClient = .{ .quic = &client };
        try testing.expectEqual(@as(?[5]u8, null), try on.run(aa, "CREATE (:Before)", false));
        const before = try graphDirs(aa, srv.data_dir);
        try testing.expectEqual(@as(?[5]u8, null), try on.run(aa, "CREATE GRAPH audited", false));
        try testing.expectEqual(@as(?[5]u8, null), try on.run(aa, "USE GRAPH audited", false));
        try testing.expectEqual(@as(?[5]u8, null), try on.run(aa, "CREATE (:Kept)", false));
        const after = try graphDirs(aa, srv.data_dir);
        const new = for (after) |name| {
            for (before) |old| {
                if (std.mem.eql(u8, name, old)) break;
            } else break name;
        } else return error.NoGraphDirectory;
        log_path = try std.fmt.allocPrint(aa, "{s}/{s}/audit.jsonl", .{ srv.data_dir, new });
    }

    // A full disk: the log opens and takes no record.
    try std.Io.Dir.cwd().symLink(io(), "/dev/full", log_path, .{});
    try srv.restart(&.{"GEODE_AUDIT_GRAPHS=audited"});
    {
        var client = try util.QuicProtoClient.connect(a, srv.addr);
        defer client.deinit();
        var h = try client.hello(a, util.defaultUsername(), util.defaultPassword());
        defer h.deinit(a);
        const on: AuditClient = .{ .quic = &client };
        try testing.expectEqual(@as(?[5]u8, null), try on.run(aa, "USE GRAPH audited", false));
        const refused = try on.run(aa, "CREATE (:Unrecorded)", false);
        testing.expectEqualStrings("58000", &(refused orelse "00000".*)) catch |err| {
            std.debug.print("I4: a write whose audit record could not be written was not refused\n", .{});
            return err;
        };
        // A read is answered: it changes nothing.
        try testing.expectEqual(Scan{ .rows = 1 }, blk: {
            var got = try scanByMessage(&client, "MATCH (n:Kept) RETURN n");
            got.code = undefined;
            break :blk got;
        });
        try testing.expectEqual(@as(usize, 0), (try scanByMessage(&client, "MATCH (n:Unrecorded) RETURN n")).rows);
        // A graph that is not listed is not affected.
        try testing.expectEqual(@as(?[5]u8, null), try on.run(aa, "USE GRAPH default", false));
        try testing.expectEqual(@as(?[5]u8, null), try on.run(aa, "CREATE (:Elsewhere)", false));
    }

    // A log that cannot be opened: the graph does not open.
    try std.Io.Dir.cwd().deleteFile(io(), log_path);
    try std.Io.Dir.cwd().createDirPath(io(), log_path);
    try srv.restart(&.{"GEODE_AUDIT_GRAPHS=audited"});
    {
        var client = try util.QuicProtoClient.connect(a, srv.addr);
        defer client.deinit();
        var h = try client.hello(a, util.defaultUsername(), util.defaultPassword());
        defer h.deinit(a);
        const on: AuditClient = .{ .quic = &client };
        try testing.expectEqual(@as(?[5]u8, null), try on.run(aa, "CREATE (:StillServed)", false));
        const used = try on.run(aa, "USE GRAPH audited", false);
        const read = try on.run(aa, "MATCH (n:Kept) RETURN n", false);
        if (used == null and read == null) {
            std.debug.print("I4: a graph whose audit log cannot be opened was served\n", .{});
            return error.ServedUnaudited;
        }
    }
}

test "I4: an audit logger outlives the DROP GRAPH of its graph while it is held" {
    harness.silenceEngineLogs();
    var h = try harness.Harness.init(testing.allocator);
    defer h.deinit();
    const adapter = graph_store.getGlobalAdapter() orelse return error.NoAdapter;
    adapter.audit_graphs = "held";
    defer adapter.audit_graphs = "";
    _ = try adapter.createGraph("held");
    const logger = (try adapter.acquireAuditLogger("held", false)) orelse return error.NotAudited;
    defer logger.release();
    try adapter.dropGraph("held");
    try logger.logEvent(.{ .event_type = .data_access, .resource = "held", .action = "AFTER_DROP" });
    try testing.expectEqual(@as(?*audit.AuditLogger, null), try adapter.acquireAuditLogger("held", false));
}

test "I4: what auditing costs a statement, off and on" {
    harness.silenceEngineLogs();
    var h = try harness.Harness.init(testing.allocator);
    defer h.deinit();
    try harness.seedMany(&h);
    const adapter = graph_store.getGlobalAdapter() orelse return error.NoAdapter;
    const ga = std.heap.c_allocator;
    var sessions = grpc.SessionStore.init(ga, .{});
    defer sessions.deinit();
    grpc.setSessionStore(&sessions);
    defer grpc.setSessionStore(null);
    const sid = try sessions.createSession("root", "", .Admin, null, null, false, 0);
    const state = (sessions.getEntry(sid) orelse return error.NoSession).state;

    const query = "MATCH (n:M {s: 'x'}) RETURN n.i AS i LIMIT 1";
    var off_ns: u64 = 0;
    for ([_]bool{ false, true }) |on| {
        adapter.audit_graphs = "";
        const mg = try adapter.getOrCreateGraph("default");
        if (on) {
            const logger = try testing.allocator.create(audit.AuditLogger);
            errdefer testing.allocator.destroy(logger);
            logger.* = try audit.AuditLogger.initForGraph(testing.allocator, h.data_dir);
            mg.audit_logger = logger;
            adapter.audit_graphs = "default";
        }
        defer if (on) {
            adapter.audit_graphs = "";
            mg.audit_logger.?.release();
            mg.audit_logger = null;
        };
        const rounds: usize = if (on) 2_000 else 1_000_000;
        const t0 = monoNs();
        for (0..rounds) |_| {
            var s: geode.query_audit.Statement = undefined;
            s.begin(ga, state, "default");
            s.start() catch return error.Refused;
            s.end();
        }
        const each = (monoNs() - t0) / rounds;
        if (!on) off_ns = each;
        const req = try encodeProto(ga, schema.ExecuteRequest{ .session_id = sid, .query = query, .params = .empty });
        defer ga.free(req);
        const t1 = monoNs();
        for (0..500) |_| ga.free(try grpc.handleExecute(req, ga, null));
        std.debug.print("I4: auditing {s}: {d} ns a statement for the hooks alone; a whole statement takes {d} ns ({s} build)\n", .{ if (on) "on" else "off", each, (monoNs() - t1) / 500, @tagName(builtin.mode) });
    }
    // Off, a statement pays a null check: far below a microsecond.
    try testing.expect(off_ns < 1_000);
}

fn monoNs() u64 {
    var ts: posix.timespec = .{ .sec = 0, .nsec = 0 };
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

// --- the third review -------------------------------------------------------

const QuicLogin = struct {
    client: util.QuicProtoClient,
    hello: util.HelloResult,

    fn open(addr: []const u8, user: []const u8, password: []const u8) !QuicLogin {
        var client = try util.QuicProtoClient.connect(testing.allocator, addr);
        errdefer client.deinit();
        var answer = try client.hello(testing.allocator, user, password);
        if (!answer.success) {
            answer.deinit(testing.allocator);
            return error.HelloFailed;
        }
        return .{ .client = client, .hello = answer };
    }

    fn close(self: *QuicLogin) void {
        self.hello.deinit(testing.allocator);
        self.client.deinit();
    }

    fn run(self: *QuicLogin, a: std.mem.Allocator, query: []const u8) !?[5]u8 {
        return (AuditClient{ .quic = &self.client }).run(a, query, false);
    }

    fn must(self: *QuicLogin, a: std.mem.Allocator, query: []const u8) !void {
        if (try self.run(a, query)) |code| {
            std.debug.print("setup '{s}' answered {s}\n", .{ query, &code });
            return error.StatementFailed;
        }
    }
};

/// Everything the log of `graph` holds, rotated files first.
fn wholeLogOf(a: std.mem.Allocator, data_dir: []const u8, graph: []const u8) ![]const u8 {
    const dir = (try graphDir(a, data_dir, graph)) orelse return error.GraphNotInRegistry;
    var out: std.ArrayList(u8) = .empty;
    for (try rotatedFiles(a, dir)) |path| try out.appendSlice(a, try std.Io.Dir.cwd().readFileAlloc(io(), path, a, .limited(16 << 20)));
    const live = try std.fmt.allocPrint(a, "{s}/audit.jsonl", .{dir});
    try out.appendSlice(a, std.Io.Dir.cwd().readFileAlloc(io(), live, a, .limited(16 << 20)) catch "");
    return out.items;
}

/// How often `text` records something `user` did, and how much more it says
/// was suppressed.
const Told = struct { records: usize = 0, suppressed: usize = 0, notices: usize = 0 };

fn toldOf(a: std.mem.Allocator, text: []const u8, user: []const u8) !Told {
    var told = Told{};
    for (try recordsOf(a, text)) |r| {
        const who = detail(r, "username") orelse continue;
        if (!std.mem.eql(u8, who, user)) continue;
        if (detail(r, "suppressed")) |n| {
            told.suppressed += try std.fmt.parseInt(usize, n, 10);
            told.notices += 1;
        } else told.records += 1;
    }
    return told;
}

const eve_password = "Str0ng Eve Passphrase 1";

test "R4-I1: a user without a grant cannot use up the log of an audited graph" {
    if (comptime !util.grpc_plaintext_served or builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const listen = try util.formatAddr(aa, try util.getRandomTcpPort());
    var srv = try Server.start(&.{ "--listen-grpc", listen }, &.{ "GEODE_GRPC_ALLOW_PLAINTEXT_FALLBACK=1", "GEODE_AUDIT_GRAPHS=secret,default", "GEODE_AUDIT_ROTATE_BYTES=10000", "GEODE_AUDIT_MAX_BYTES=40000" });
    defer srv.stop();
    var root = try QuicLogin.open(srv.addr, util.defaultUsername(), util.defaultPassword());
    defer root.close();
    for ([_][]const u8{
        "CREATE GRAPH secret",
        "CREATE GRAPH other",
        "CREATE USER eve SET PASSWORD '" ++ eve_password ++ "'",
        "GRANT READ ON GRAPH other TO eve",
    }) |query| try root.must(aa, query);
    const default_before = (try wholeLogOf(aa, srv.data_dir, "default")).len;

    var eve = try QuicLogin.open(srv.addr, "eve", eve_password);
    defer eve.close();
    var rpc = try util.GrpcProtoClient.connect(a, listen);
    defer rpc.deinit();
    var rpc_hello = try rpc.hello(a, "eve", eve_password);
    defer rpc_hello.deinit(a);
    const refused = "42501";
    var asked: usize = 0;
    for ([_][]const u8{
        "USE GRAPH secret", // refused by the executor
        "USE GRAPH secret; CREATE (:Eve)", // by the handler
        "SESSION SET GRAPH secret",
        "CREATE OR REPLACE GRAPH secret",
        "DROP GRAPH secret",
        "CALL geode.tenant.drop('nobody')", // acts on every graph
    }) |query| for (0..60) |i| {
        const client: AuditClient = if (i % 2 == 0) .{ .quic = &eve.client } else .{ .grpc = &rpc };
        const code = (try client.run(aa, query, false)) orelse {
            std.debug.print("R4-I1: '{s}' was served to eve\n", .{query});
            return error.EveAllowed;
        };
        if (!std.mem.eql(u8, &code, refused)) {
            std.debug.print("R4-I1: '{s}' #{d} answered {s}\n", .{ query, i, &code });
            return error.UnexpectedAnswer;
        }
        asked += 1;
    };
    // The graphs go on being served, and say nothing of eve.
    try root.must(aa, "USE GRAPH secret");
    try root.must(aa, "CREATE (:Mine)");
    try root.must(aa, "MATCH (n:Mine) RETURN n");
    const secret = try toldOf(aa, try wholeLogOf(aa, srv.data_dir, "secret"), "eve");
    const default_log = try wholeLogOf(aa, srv.data_dir, "default");
    std.debug.print("R4-I1: {d} records of eve in the log of secret, default grew by {d} bytes\n", .{ secret.records, default_log.len - default_before });
    try testing.expectEqual(@as(usize, 0), secret.records);
    try testing.expectEqual(@as(usize, 0), (try toldOf(aa, default_log, "eve")).records);
    // The security log has the first of each kind at once, and that more were suppressed.
    const at_once = try wholeLogOf(aa, srv.data_dir, "__geode_security");
    for ([_][]const u8{ "\"UseGraph\"", "\"SessionSet\"", "\"DropGraph\"" }) |kind| {
        if (std.mem.indexOf(u8, at_once, kind) == null) {
            std.debug.print("R4-I1: no {s} of eve in the security log\n", .{kind});
            return error.EventHidden;
        }
    }
    try testing.expect(std.mem.indexOf(u8, at_once, "\"ip_address\":\"127.0.0.1\"") != null);
    try testing.expect((try toldOf(aa, at_once, "eve")).notices > 0);
    // And, when the server stops, how many.
    try srv.terminate();
    const told = try toldOf(aa, try wholeLogOf(aa, srv.data_dir, "__geode_security"), "eve");
    std.debug.print("R4-I1: {d} refusals asked for; security log: {d} records, {d} more counted\n", .{ asked, told.records, told.suppressed });
    try testing.expect(told.records + told.suppressed >= asked);
    try testing.expect(told.records + told.notices < 200);
}

test "R4-I1: denials in the server's own log are limited and counted" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var srv = try Server.start(&.{}, &.{"GEODE_AUDIT_ENABLED=1"});
    defer srv.stop();
    var root = try QuicLogin.open(srv.addr, util.defaultUsername(), util.defaultPassword());
    defer root.close();
    try root.must(aa, "CREATE USER eve SET PASSWORD '" ++ eve_password ++ "'");
    var eve = try QuicLogin.open(srv.addr, "eve", eve_password);
    defer eve.close();
    const path = try std.fmt.allocPrint(aa, "{s}/audit.jsonl", .{srv.data_dir});
    // Her login is a record too.
    const login = try toldOf(aa, try std.Io.Dir.cwd().readFileAlloc(io(), path, aa, .limited(16 << 20)), "eve");
    for (0..100) |_| {
        const code = (try eve.run(aa, "DROP USER geode")) orelse return error.EveAllowed;
        try testing.expectEqualStrings("42501", &code);
    }
    const during = try toldOf(aa, try std.Io.Dir.cwd().readFileAlloc(io(), path, aa, .limited(16 << 20)), "eve");
    try srv.terminate();
    const told = try toldOf(aa, try std.Io.Dir.cwd().readFileAlloc(io(), path, aa, .limited(16 << 20)), "eve");
    std.debug.print("R4-I1: 100 denials: {d} records and {d} notices during, {d} records and {d} counted after\n", .{ during.records, during.notices, told.records, told.suppressed });
    try testing.expect(during.records >= 1 and during.records <= 20 and during.notices >= 1);
    try testing.expectEqual(@as(usize, 100), told.records - login.records + told.suppressed);
}

/// Run `query` until it is refused for the size limit.
fn untilRefused(a: std.mem.Allocator, on: *QuicLogin, query: []const u8) !void {
    for (0..400) |_| {
        const code = (try on.run(a, query)) orelse continue;
        try testing.expectEqualStrings("58000", &code);
        return;
    }
    return error.LimitNotApplied;
}

test "R4-I2: at the size limit only the end of an open transaction is let through" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var srv = try Server.start(&.{}, &.{ "GEODE_AUDIT_GRAPHS=default", "GEODE_AUDIT_ROTATE_BYTES=8000", "GEODE_AUDIT_MAX_BYTES=32000" });
    defer srv.stop();
    var on = try QuicLogin.open(srv.addr, util.defaultUsername(), util.defaultPassword());
    defer on.close();
    var other = try QuicLogin.open(srv.addr, util.defaultUsername(), util.defaultPassword());
    defer other.close();
    try on.must(aa, "CREATE (:R {i: 1})");
    try other.must(aa, "START TRANSACTION");
    try untilRefused(aa, &on, "MATCH (r:R) RETURN r.i");
    var served: usize = 0;
    for ([_][]const u8{
        "MATCH (r:R) RETURN r.i; ROLLBACK",
        "START TRANSACTION; MATCH (r:R) RETURN r.i; COMMIT",
        "START TRANSACTION; COMMIT; MATCH (r:R) RETURN r.i",
        "COMMIT",
        "ROLLBACK",
        "START TRANSACTION; ROLLBACK",
    }) |program| {
        const code = try on.run(aa, program);
        std.debug.print("R4-I2: '{s}' at the limit: {s}\n", .{ program, if (code) |*c5| c5 else "served" });
        if (!std.mem.eql(u8, &(code orelse "00000".*), "58000")) served += 1;
    }
    // In the open transaction too.
    if (!std.mem.eql(u8, &((try other.run(aa, "MATCH (r:R) RETURN r.i; COMMIT")) orelse "00000".*), "58000")) served += 1;
    try testing.expectEqual(@as(usize, 0), served);
    // The end of an open transaction is.
    _ = try other.run(aa, "ROLLBACK");
    try testing.expectEqualStrings("58000", &((try other.run(aa, "ROLLBACK")) orelse return error.ServedAtLimit));
}

test "R4-I3: a rotation size the limit cannot hold refuses startup, and names both settings" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try harness.tmpDirRealpathAlloc(a, &tmp.sub_path);
    defer a.free(base);
    const data_dir = try std.fmt.allocPrint(a, "{s}/data", .{base});
    defer a.free(data_dir);
    for ([_][]const u8{ "0", "50000" }) |rotate| {
        const addr = try util.formatAddr(a, try util.getRandomPort());
        defer a.free(addr);
        const env = try std.fmt.allocPrint(a, "GEODE_AUDIT_ROTATE_BYTES={s}", .{rotate});
        defer a.free(env);
        var handle = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir }, &.{ "GEODE_AUDIT_GRAPHS=default", "GEODE_AUDIT_MAX_BYTES=40000", env });
        defer handle.deinit();
        const pid = handle.child.id orelse return error.NoServerPid;
        const deadline = nowMs() + 60_000;
        while (util.processAlive(pid)) {
            if (nowMs() > deadline) {
                std.debug.print("R4-I3: a server with a limit of 40000 and a rotation size of {s} serves\n", .{rotate});
                return error.NonsenseAccepted;
            }
            sleepMs(50);
        }
        const log = try handle.readLogTail(a, 64 * 1024);
        defer a.free(log);
        for ([_][]const u8{ "GEODE_AUDIT_ROTATE_BYTES", "GEODE_AUDIT_MAX_BYTES" }) |name| try testing.expect(std.mem.indexOf(u8, log, name) != null);
    }
}

test "R4-I3: at the limit, archiving frees the graph while the server runs" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    // The limit alone: the default rotation size is far above it.
    var srv = try Server.start(&.{}, &.{ "GEODE_AUDIT_GRAPHS=default", "GEODE_AUDIT_ROTATE_BYTES=", "GEODE_AUDIT_MAX_BYTES=40000" });
    defer srv.stop();
    var on = try QuicLogin.open(srv.addr, util.defaultUsername(), util.defaultPassword());
    defer on.close();
    try on.must(aa, "CREATE (:R {i: 1})");
    const read = "MATCH (r:R) RETURN r.i";
    const dir = (try graphDir(aa, srv.data_dir, "default")) orelse return error.GraphNotInRegistry;
    const live = try std.fmt.allocPrint(aa, "{s}/audit.jsonl", .{dir});
    const key = std.mem.trim(u8, try std.Io.Dir.cwd().readFileAlloc(io(), try std.fmt.allocPrint(aa, "{s}.pub", .{live}), aa, .limited(4096)), " \n");
    const archive = try std.fmt.allocPrint(aa, "{s}/../archive", .{srv.data_dir});
    try std.Io.Dir.cwd().createDirPath(io(), archive);
    for ([_][]const u8{ "the rotated files", "the live file" }, 0..) |what, round| {
        try untilRefused(aa, &on, read);
        const rotated = try rotatedFiles(aa, dir);
        std.debug.print("R4-I3: {d} rotated files at the limit; archiving {s}\n", .{ rotated.len, what });
        if (rotated.len == 0) return error.NothingToArchive;
        for (rotated) |path| {
            const to = try std.fmt.allocPrint(aa, "{s}/{s}", .{ archive, std.fs.path.basename(path) });
            try std.Io.Dir.cwd().rename(path, std.Io.Dir.cwd(), to, io());
        }
        if (round == 1) {
            const to = try std.fmt.allocPrint(aa, "{s}/audit.jsonl.9999999999999", .{archive});
            try std.Io.Dir.cwd().rename(live, std.Io.Dir.cwd(), to, io());
        }
        sleepMs(1500);
        try on.must(aa, read);
        try on.must(aa, read);
        // The live file is there, and holds what came since.
        const text = try std.Io.Dir.cwd().readFileAlloc(io(), live, aa, .limited(16 << 20));
        try testing.expect((try recordsOf(aa, text)).len >= 2);
    }
    try srv.terminate();
    try testing.expectEqual(@as(u8, 0), try verifyLog(aa, live, &.{ "--allow-missing-start", "--pubkey", key }));
    // With what was archived it is one chain from the first record on.
    for (try rotatedFiles(aa, archive)) |path| {
        const back = try std.fmt.allocPrint(aa, "{s}/{s}", .{ dir, std.fs.path.basename(path) });
        try std.Io.Dir.cwd().rename(path, std.Io.Dir.cwd(), back, io());
    }
    try testing.expectEqual(@as(u8, 0), try verifyLog(aa, live, &.{ "--pubkey", key }));
}

test "R4-M1: an answer too large to send says what an earlier COMMIT or an insert stored" {
    if (comptime !util.grpc_plaintext_served or builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    const listen = try util.formatAddr(a, try util.getRandomTcpPort());
    defer a.free(listen);
    var srv = try Server.start(&.{ "--listen-grpc", listen }, &.{"GEODE_GRPC_ALLOW_PLAINTEXT_FALLBACK=1"});
    defer srv.stop();
    var client = try util.GrpcProtoClient.connect(a, listen);
    defer client.deinit();
    var hello = try client.hello(a, util.defaultUsername(), util.defaultPassword());
    defer hello.deinit(a);
    const Run = struct {
        fn run(cl: *util.GrpcProtoClient, query: []const u8) !Streamed {
            const req = try encodeProto(testing.allocator, schema.ExecuteRequest{ .session_id = cl.session_id, .query = query, .params = .empty });
            defer testing.allocator.free(req);
            const id = try cl.stream_ids.take();
            try h2.sendRequest(testing.allocator, cl.stream, h2.execute_method_path, req, id);
            return readStreamed(cl.stream, id);
        }
    };
    try testing.expectEqual(@as(?[5]u8, null), (try Run.run(&client, "CREATE (:One {v: 0})")).code);
    const rows = "FOR x IN range(1, 130001) RETURN x";
    const too_large_write = "MATCH (n:One) SET n.w = 1 RETURN n.v AS x UNION ALL WITH 1 AS w " ++ rows;
    const Case = struct { before: []const []const u8 = &.{}, query: []const u8, stored: bool };
    var wrong: usize = 0;
    for ([_]Case{
        .{ .query = "START TRANSACTION; CREATE (:Two); COMMIT; " ++ too_large_write, .stored = true },
        .{ .query = "START TRANSACTION; CREATE (:Two); COMMIT; " ++ rows, .stored = true },
        .{ .before = &.{ "START TRANSACTION", "CREATE (:Two)" }, .query = "COMMIT; " ++ rows, .stored = true },
        .{ .before = &.{ "START TRANSACTION", "CREATE (:Two)" }, .query = "COMMIT; " ++ too_large_write, .stored = true },
        .{ .query = "CALL geode.ts.insert(7, 'temp', 1000, 21); " ++ rows, .stored = true },
        .{ .query = "CALL geode.ts.insert(7, 'temp', 2000, 21); " ++ too_large_write, .stored = true },
        .{ .query = "START TRANSACTION; CALL geode.ts.insert(7, 'temp', 3000, 21); ROLLBACK; " ++ rows, .stored = true },
        // Nothing stored.
        .{ .query = "START TRANSACTION; COMMIT; " ++ rows, .stored = false },
        .{ .query = "START TRANSACTION; CREATE (:Two); ROLLBACK; " ++ rows, .stored = false },
        .{ .before = &.{ "START TRANSACTION", "CREATE (:Two)" }, .query = "ROLLBACK; " ++ rows, .stored = false },
        .{ .before = &.{ "START TRANSACTION", "MATCH (n:One) RETURN n.v" }, .query = "COMMIT; " ++ rows, .stored = false },
    }) |case| {
        for (case.before) |query| try testing.expectEqual(@as(?[5]u8, null), (try Run.run(&client, query)).code);
        const got = try Run.run(&client, case.query);
        std.debug.print("R4-M1: {s}: error {s}, says stored {}\n", .{ case.query, if (got.code) |*code| code else "(none)", got.stored });
        if (!std.mem.eql(u8, &(got.code orelse "00000".*), "54000") or got.stored != case.stored) wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
    // The point outlived its ROLLBACK.
    try testing.expectEqual(@as(usize, 1), (try Run.run(&client, "CALL geode.ts.range(7, 'temp', 3000, 3000)")).rows);
}

/// The error a QUIC request is answered with, if any.
const QuicError = struct {
    code: [5]u8,
    stored: bool,

    fn of(client: *util.QuicProtoClient, query: []const u8) !?QuicError {
        var r = try client.executeAndCollectWithTimeout(testing.allocator, query, util.emptyParams(), 100, 120);
        defer r.deinit(testing.allocator);
        const code = r.error_code orelse return null;
        if (code.len != 5) return error.UnexpectedCode;
        return .{ .code = code[0..5].*, .stored = std.mem.endsWith(u8, r.error_message orelse "", "A change of this request is stored: do not repeat it") };
    }
};

fn quicCount(client: *util.QuicProtoClient, query: []const u8) !i64 {
    var r = try client.executeAndCollectWithTimeout(testing.allocator, query, util.emptyParams(), 100, 120);
    defer r.deinit(testing.allocator);
    if (r.error_code != null or r.rows.len != 1) return error.QueryFailed;
    return switch (r.rows[0][0]) {
        .int => |v| v,
        else => error.UnexpectedValue,
    };
}

/// Makes and drops a constraint, over and over: the batches that run
/// meanwhile are refused in part.
const ConstraintChurn = struct {
    client: *util.QuicProtoClient,
    stop: std.atomic.Value(bool) = .init(false),

    fn run(self: *ConstraintChurn) void {
        while (!self.stop.load(.acquire)) {
            _ = QuicError.of(self.client, "CREATE CONSTRAINT churn FOR (n:Churn) REQUIRE n.k IS UNIQUE") catch return;
            _ = QuicError.of(self.client, "DROP CONSTRAINT churn") catch return;
        }
    }
};

// CANARY: REQ=REQ-AUDIT-STORED-NOTE-EVERY-PATH; FEATURE="WireProtocol"; ASPECT=BatchMerge; STATUS=TESTED; TEST=tests/test_audit_transport.zig; OWNER=transport; UPDATED=2026-12-24
// Every MERGE of a batch commits by itself. A driver repeats a 40001, so a
// batch that stored some of its nodes must not answer one.
test "audit: a batch of MERGEs that failed in part says so and is not to be repeated" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var srv = try Server.start(&.{}, &.{});
    defer srv.stop();
    var clients: [2]util.QuicProtoClient = undefined;
    for (&clients, 0..) |*new, i| {
        errdefer for (clients[0..i]) |*open| open.deinit();
        new.* = try util.QuicProtoClient.connect(a, srv.addr);
        errdefer new.deinit();
        var hello = try new.hello(a, util.defaultUsername(), util.defaultPassword());
        defer hello.deinit(a);
        if (!hello.success) return error.HelloRefused;
    }
    defer for (&clients) |*each| each.deinit();
    const client = &clients[0];

    // One value over the size limit.
    const long = try a.alloc(u8, (1 << 20) + 1000);
    defer a.free(long);
    @memset(long, 'x');
    const part = try std.fmt.allocPrint(a, "/*+BATCH*/MERGE (n:Part {{k: 1}}); MERGE (n:Part {{k: 2}}) ON CREATE SET n.t = '{s}'", .{long});
    defer a.free(part);
    const got = (try QuicError.of(client, part)) orelse return error.BatchRan;
    std.debug.print("batch with one value too large: {s}, says stored {}, {d} stored\n", .{ got.code, got.stored, try quicCount(client, "MATCH (n:Part) RETURN count(n) AS c") });
    try testing.expectEqualStrings("54000", &got.code);
    try testing.expectEqual(@as(i64, 1), try quicCount(client, "MATCH (n:Part) RETURN count(n) AS c"));
    try testing.expect(got.stored);
    const none = try std.fmt.allocPrint(a, "/*+BATCH*/MERGE (n:Part {{k: 3}}) ON CREATE SET n.t = '{s}'; MERGE (n:Part {{k: 4}}) ON CREATE SET n.t = '{s}'", .{ long, long });
    defer a.free(none);
    try testing.expect(!((try QuicError.of(client, none)) orelse return error.BatchRan).stored);

    // Batches while a constraint is made.
    var churn: ConstraintChurn = .{ .client = &clients[1] };
    const thread = try std.Thread.spawn(.{}, ConstraintChurn.run, .{&churn});
    defer thread.join();
    defer churn.stop.store(true, .release);
    const deadline = nowMs() + 60_000;
    var refused: usize = 0;
    var in_part: usize = 0;
    var wrong: usize = 0;
    var round: usize = 0;
    var query: std.ArrayList(u8) = .empty;
    defer query.deinit(a);
    while (nowMs() < deadline and in_part < 5) : (round += 1) {
        query.clearRetainingCapacity();
        try query.appendSlice(a, "/*+BATCH*/");
        for (0..64) |k| try query.print(a, "{s}MERGE (n:Churn {{k: {d}}})", .{ if (k > 0) "; " else "", round * 64 + k });
        const e = (try QuicError.of(client, query.items)) orelse continue;
        refused += 1;
        var buf: [128]u8 = undefined;
        const stored = try quicCount(client, try std.fmt.bufPrint(&buf, "MATCH (n:Churn) WHERE n.k >= {d} RETURN count(n) AS c", .{round * 64}));
        in_part += @intFromBool(stored > 0);
        const right: []const u8 = if (stored > 0) "40003" else "40001";
        if (e.stored == (stored > 0) and std.mem.eql(u8, &e.code, right)) continue;
        wrong += 1;
        std.debug.print("batch {d}: {s}, says stored {}, {d} of 64 stored\n", .{ round, e.code, e.stored, stored });
    }
    std.debug.print("{d} batches, {d} refused, {d} of them stored in part\n", .{ round, refused, in_part });
    try testing.expectEqual(@as(usize, 0), wrong);
}

fn appendRecord(logger: *audit.AuditLogger, n: usize) !void {
    var details = std.StringHashMap([]const u8).init(testing.allocator);
    defer details.deinit();
    var buf: [24]u8 = undefined;
    try details.put("n", try std.fmt.bufPrint(&buf, "{d}", .{n}));
    var ev = audit.AuditEvent{
        .timestamp = @intCast(n),
        .event_type = .data_access,
        .severity = .info,
        .user_id = 0,
        .session_id = null,
        .resource = .{ .type = "graph", .id = "g", .name = "g", .graph = "g", .table = null },
        .action = "Query",
        .result = .success,
        .details = details,
    };
    try logger.appendAuditEvent(&ev);
}

test "R4-M2: a clock that steps back does not put the rotated files out of order" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try harness.tmpDirRealpathAlloc(aa, &tmp.sub_path);
    const path = try std.fmt.allocPrint(aa, "{s}/audit.jsonl", .{dir});
    const config = audit.AuditLogger.Config{ .enabled = true, .file_path = path, .rotate_bytes = 3000, .digest_interval = 5 };
    const ahead: u64 = 4_000_000_000_000; // a clock in the year 2096
    {
        var logger = try audit.AuditLogger.init(testing.allocator, config);
        defer logger.deinit();
        var n: usize = 0;
        while ((try rotatedFiles(aa, dir)).len == 0) : (n += 1) try appendRecord(&logger, n);
        // The name the first rotation gave under that clock.
        try std.Io.Dir.cwd().rename((try rotatedFiles(aa, dir))[0], std.Io.Dir.cwd(), try std.fmt.allocPrint(aa, "{s}.{d}", .{ path, ahead }), io());
        while ((try rotatedFiles(aa, dir)).len < 3) : (n += 1) try appendRecord(&logger, n);
    }
    const key = std.mem.trim(u8, try std.Io.Dir.cwd().readFileAlloc(io(), try std.fmt.allocPrint(aa, "{s}.pub", .{path}), aa, .limited(4096)), " \n");
    var stamps: std.ArrayList(u64) = .empty;
    for (try rotatedFiles(aa, dir)) |name| try stamps.append(aa, try std.fmt.parseInt(u64, name[path.len + 1 ..], 10));
    std.mem.sort(u64, stamps.items, {}, std.sort.asc(u64));
    std.debug.print("R4-M2: rotated as {any}\n", .{stamps.items});
    const ordered = try verifyLog(aa, path, &.{ "--pubkey", key });
    // Files named by an older server under such a clock: the chain orders them.
    for (stamps.items, [_]u64{ 300, 100, 200 }) |from, to| {
        try std.Io.Dir.cwd().rename(try std.fmt.allocPrint(aa, "{s}.{d}", .{ path, from }), std.Io.Dir.cwd(), try std.fmt.allocPrint(aa, "{s}.{d}", .{ path, to }), io());
    }
    const shuffled = try verifyLog(aa, path, &.{ "--pubkey", key });
    std.debug.print("R4-M2: verify exits {d} as rotated, {d} under names out of order\n", .{ ordered, shuffled });
    try testing.expectEqual(@as(u64, ahead), stamps.items[0]);
    try testing.expectEqual(@as(u8, 0), ordered);
    try testing.expectEqual(@as(u8, 0), shuffled);
    // A log that ends with a rotation goes on from the file last written, whatever its name.
    try std.Io.Dir.cwd().rename(path, std.Io.Dir.cwd(), try std.fmt.allocPrint(aa, "{s}.50", .{path}), io());
    {
        var logger = try audit.AuditLogger.init(testing.allocator, config);
        defer logger.deinit();
        try appendRecord(&logger, 1000);
    }
    try testing.expectEqual(@as(u8, 0), try verifyLog(aa, path, &.{ "--pubkey", key }));
    // A file taken out of the middle is still a gap.
    try std.Io.Dir.cwd().deleteFile(io(), try std.fmt.allocPrint(aa, "{s}.100", .{path}));
    try testing.expect(try verifyLog(aa, path, &.{ "--pubkey", key }) != 0);
}

test "R4-M5: a QUIC connection that floods key updates is closed" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var srv = try Server.start(&.{}, &.{});
    defer srv.stop();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    for ([_]bool{ false, true }) |flood| {
        var on = try QuicLogin.open(srv.addr, util.defaultUsername(), util.defaultPassword());
        defer on.close();
        const conn = on.client.client.connection orelse return error.NoConnection;
        const t0 = nowMs();
        var pings: usize = 0;
        const closed = while (nowMs() - t0 < 9_000) : (pings += 1) {
            // The library updates its keys after 512 packets; make it now.
            if (flood) conn.tx_sent_packets_since_key = 512;
            on.client.writeMessage(.{ .ping = .{} }) catch break true;
            _ = on.client.readPacketWait(arena.allocator(), .{ .deadline_ms = 4_000 }) catch break true;
            _ = arena.reset(.retain_capacity);
        } else false;
        std.debug.print("R4-M5: flood {}: {d} pings, {d} key updates in {d} ms, closed {}\n", .{ flood, pings, conn.tx_key_gen, nowMs() - t0, closed });
        if (flood) try testing.expect(conn.tx_key_gen > 100);
        try testing.expectEqual(flood, closed);
    }
}

// --- the fourth review ------------------------------------------------------

/// CANCEL for one HTTP/2 stream.
const cancel_code = [4]u8{ 0, 0, 0, 8 };

/// Wait until eve has more than `before` records in the log of `graph`.
fn recordedMore(a: std.mem.Allocator, srv: *const Server, graph: []const u8, before: usize) !bool {
    const deadline = nowMs() + 60_000;
    while (true) {
        if ((try toldOf(a, try wholeLogOf(a, srv.data_dir, graph), "eve")).records > before) return true;
        if (nowMs() > deadline) return false;
        sleepMs(200);
    }
}

test "R5-IA: whatever a program ends with, what it read of an audited graph is recorded" {
    if (comptime !util.grpc_plaintext_served or builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    const listen = try util.formatAddr(aa, try util.getRandomTcpPort());
    var srv = try Server.start(&.{ "--listen-grpc", listen }, &.{ "GEODE_GRPC_ALLOW_PLAINTEXT_FALLBACK=1", "GEODE_AUDIT_GRAPHS=pins,secret", "GEODE_SCAN_QUERY_TIMEOUT_MS=20000" });
    defer srv.stop();
    var root = try QuicLogin.open(srv.addr, util.defaultUsername(), util.defaultPassword());
    defer root.close();
    for ([_][]const u8{
        "CREATE GRAPH pins",
        "CREATE GRAPH plain",
        "CREATE GRAPH secret",
        "CREATE USER eve SET PASSWORD '" ++ eve_password ++ "'",
        "GRANT READ ON GRAPH pins TO eve",
        "USE GRAPH pins",
        "CREATE (:S {pin: '7391'})",
        "FOR i IN range(1, 400) CREATE (:KP {i: i})",
    }) |query| try root.must(aa, query);

    const slow = "MATCH (a:KP), (c:KP), (d:KP) WHERE a.i + c.i + d.i < 0 RETURN a.i";
    const Ended = struct { query: []const u8, code: ?[]const u8 };
    var missing: usize = 0;
    inline for (.{ "quic", "grpc" }) |transport| {
        const over_quic = comptime std.mem.eql(u8, transport, "quic");
        var quic: QuicLogin = undefined;
        var rpc: util.GrpcProtoClient = undefined;
        var rpc_hello: util.HelloResult = undefined;
        if (over_quic) {
            quic = try QuicLogin.open(srv.addr, "eve", eve_password);
        } else {
            rpc = try util.GrpcProtoClient.connect(a, listen);
            rpc_hello = try rpc.hello(a, "eve", eve_password);
        }
        defer if (over_quic) quic.close() else {
            rpc_hello.deinit(a);
            rpc.deinit();
        };
        const client: AuditClient = if (over_quic) .{ .quic = &quic.client } else .{ .grpc = &rpc };
        if (try client.run(aa, "USE GRAPH pins", false)) |_| return error.EveNotGranted;
        for ([_]Ended{
            // Nothing matches: refused for the other graph.
            .{ .query = "MATCH (s:S) WHERE s.pin STARTS WITH '8' RETURN 1/0 AS x; USE GRAPH plain", .code = "42501" },
            .{ .query = "MATCH (s:S) WHERE s.pin STARTS WITH '8' RETURN 1/0 AS x; USE GRAPH secret", .code = "42501" },
            .{ .query = "MATCH (s:S) WHERE s.pin STARTS WITH '8' RETURN 1/0 AS x; SESSION SET GRAPH plain", .code = "42501" },
            // It matches: a runtime error.
            .{ .query = "MATCH (s:S) WHERE s.pin STARTS WITH '7' RETURN 1/0 AS x; USE GRAPH plain", .code = "22012" },
            .{ .query = "MATCH (s:S) RETURN s.pin; USE GRAPH", .code = null }, // a syntax error
            .{ .query = slow, .code = "57014" }, // out of time
        }) |case| {
            const before = (try toldOf(aa, try wholeLogOf(aa, srv.data_dir, "pins"), "eve")).records;
            const code = try client.run(aa, case.query, false);
            const recorded = (try toldOf(aa, try wholeLogOf(aa, srv.data_dir, "pins"), "eve")).records > before;
            std.debug.print("R5-IA: {s}: '{s}': {s}, recorded {}\n", .{ transport, case.query, if (code) |*c5| c5 else "served", recorded });
            if (case.code) |want| try testing.expectEqualStrings(want, &(code orelse "00000".*));
            missing += @intFromBool(!recorded);
        }
        // Cancelled, and the connection lost, before the move is reached.
        const left = slow ++ "; USE GRAPH plain";
        if (!over_quic) {
            const before = (try toldOf(aa, try wholeLogOf(aa, srv.data_dir, "pins"), "eve")).records;
            const id = try rpc.stream_ids.take();
            try h2.sendRequest(a, rpc.stream, h2.execute_method_path, try encodeProto(aa, schema.ExecuteRequest{ .session_id = rpc.session_id, .query = left, .params = .empty }), id);
            sleepMs(1000);
            try h2.writeFrame(rpc.stream, 0x3, 0, id, &cancel_code);
            const recorded = try recordedMore(aa, &srv, "pins", before);
            std.debug.print("R5-IA: {s}: cancelled, recorded {}\n", .{ transport, recorded });
            missing += @intFromBool(!recorded);
        }
        const before = before: {
            if (over_quic) {
                var other = try QuicLogin.open(srv.addr, "eve", eve_password);
                defer other.close();
                try other.must(aa, "USE GRAPH pins");
                const n = (try toldOf(aa, try wholeLogOf(aa, srv.data_dir, "pins"), "eve")).records;
                try other.client.writeMessage(.{ .execute = .{ .session_id = other.client.session_id, .query = left, .params = .empty } });
                for (0..20) |_| {
                    other.client.client.poll(0) catch {};
                    sleepMs(50);
                }
                break :before n;
            }
            var other = try util.GrpcProtoClient.connect(a, listen);
            defer other.deinit();
            var hello = try other.hello(a, "eve", eve_password);
            defer hello.deinit(a);
            _ = try (AuditClient{ .grpc = &other }).run(aa, "USE GRAPH pins", false);
            const n = (try toldOf(aa, try wholeLogOf(aa, srv.data_dir, "pins"), "eve")).records;
            try h2.sendRequest(a, other.stream, h2.execute_method_path, try encodeProto(aa, schema.ExecuteRequest{ .session_id = other.session_id, .query = left, .params = .empty }), try other.stream_ids.take());
            sleepMs(1000);
            break :before n;
        };
        const recorded = try recordedMore(aa, &srv, "pins", before);
        std.debug.print("R5-IA: {s}: connection lost, recorded {}\n", .{ transport, recorded });
        missing += @intFromBool(!recorded);
    }
    try testing.expectEqual(@as(usize, 0), missing);
}

// CANARY: REQ=REQ-AUDIT-M6-PUSHED-SCAN-AUDIT; FEATURE="AuditLog"; ASPECT=TimedOutPushedScan; STATUS=TESTED; TEST=tests/test_audit_transport.zig; OWNER=transport; UPDATED=2026-12-23
test "a scan that runs out of time while its pages are pushed is recorded" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var srv = try Server.start(&.{}, &.{ "GEODE_AUDIT_GRAPHS=pins", "GEODE_INLINE_RESULTS_MAX_ROWS=100", "GEODE_SCAN_QUERY_TIMEOUT_MS=4000" });
    defer srv.stop();
    var root = try QuicLogin.open(srv.addr, util.defaultUsername(), util.defaultPassword());
    defer root.close();
    for ([_][]const u8{
        "CREATE GRAPH pins",
        "CREATE USER eve SET PASSWORD '" ++ eve_password ++ "'",
        "GRANT READ ON GRAPH pins TO eve",
        "USE GRAPH pins",
    }) |query| try root.must(aa, query);
    // 48 MB: far more than flow control lets the server send unread.
    const text = try aa.alloc(u8, 8000);
    @memset(text, 'x');
    const seed = try std.fmt.allocPrint(aa, "FOR i IN range(1, 300) CREATE (:Big {{i: i, s: '{s}'}})", .{text});
    for (0..20) |_| try root.must(aa, seed);

    var eve = try QuicLogin.open(srv.addr, "eve", eve_password);
    defer eve.close();
    try eve.must(aa, "USE GRAPH pins");
    const before = (try toldOf(aa, try wholeLogOf(aa, srv.data_dir, "pins"), "eve")).records;
    try eve.client.writeMessage(.{ .execute = .{ .session_id = eve.client.session_id, .query = "MATCH (n:Big) RETURN n.i, n.s", .params = .empty } });
    // Alive, but not reading, until the limit is past.
    for (0..120) |_| {
        eve.client.client.poll(0) catch {};
        sleepMs(50);
    }
    var rows: usize = 0;
    const code = while (true) {
        const packet = try eve.client.readPacketWait(a, .{ .deadline_ms = 60_000 });
        var owned = packet;
        defer owned.deinit(a);
        const r = (owned.quic orelse continue).execute;
        switch (r.payload orelse continue) {
            .page => |p| {
                rows += p.rows.items.len;
                if (p.final) return error.ScanNotTimedOut;
            },
            .@"error" => |e| break e.code[0..5].*,
            else => {},
        }
    };
    std.debug.print("M6: {d} rows, then {s}\n", .{ rows, &code });
    try testing.expectEqualStrings("57014", &code);
    try testing.expect(rows > 0 and rows < 6000);
    try testing.expect(try recordedMore(aa, &srv, "pins", before));
    // It says how it ended.
    var said = false;
    for (try recordsOf(aa, try wholeLogOf(aa, srv.data_dir, "pins"))) |r| {
        if (!std.mem.eql(u8, detail(r, "username") orelse continue, "eve")) continue;
        said = said or std.mem.eql(u8, detail(r, "sqlstate") orelse continue, "57014");
    }
    try testing.expect(said);
}

/// The records of `user` in `text` that are about `graph`.
fn aboutGraph(a: std.mem.Allocator, text: []const u8, user: []const u8, graph: []const u8) !usize {
    var n: usize = 0;
    for (try recordsOf(a, text)) |r| {
        if (!std.mem.eql(u8, detail(r, "username") orelse continue, user)) continue;
        n += @intFromBool(std.mem.eql(u8, r.object.get("resource").?.object.get("graph").?.string, graph));
    }
    return n;
}

test "R5-IB: a flood of refusals hides neither the graph nor another user's" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var srv = try Server.start(&.{}, &.{"GEODE_AUDIT_GRAPHS=*"});
    defer srv.stop();
    var root = try QuicLogin.open(srv.addr, util.defaultUsername(), util.defaultPassword());
    defer root.close();
    for ([_][]const u8{
        "CREATE GRAPH secret",
        "CREATE GRAPH payroll",
        "CREATE USER eve SET PASSWORD '" ++ eve_password ++ "'",
    }) |query| try root.must(aa, query);
    var eve = try QuicLogin.open(srv.addr, "eve", eve_password);
    defer eve.close();
    var asked: usize = 0;
    const refuse = struct {
        fn refuse(on: *QuicLogin, al: std.mem.Allocator, query: []const u8) !void {
            const code = (try on.run(al, query)) orelse return error.EveAllowed;
            errdefer std.debug.print("R5-IB: '{s}' answered {s}\n", .{ query, &code });
            try testing.expectEqualStrings("42501", &code);
        }
    }.refuse;
    // As many kinds of program as she likes.
    for (0..32) |n| {
        var query: std.ArrayList(u8) = .empty;
        for (0..5) |bit| try query.appendSlice(aa, if ((n >> @intCast(bit)) & 1 == 0) "RETURN 1 AS x; " else "MATCH (r:R) RETURN r.i; ");
        for (0..n % 3) |_| try query.appendSlice(aa, "START TRANSACTION; COMMIT; ");
        try query.appendSlice(aa, "USE GRAPH secret");
        try refuse(&eve, aa, query.items);
        asked += 1;
    }
    // As many graphs that do not exist.
    for (0..100) |n| {
        _ = (try eve.run(aa, try std.fmt.allocPrint(aa, "USE GRAPH nosuch{d}", .{n}))) orelse return error.EveAllowed;
        asked += 1;
    }
    for (0..20) |_| {
        try refuse(&eve, aa, "USE GRAPH payroll");
        asked += 1;
    }
    try srv.terminate();
    const text = try wholeLogOf(aa, srv.data_dir, "__geode_security");
    const told = try toldOf(aa, text, "eve");
    const payroll = try aboutGraph(aa, text, "eve", "payroll");
    const secret = try aboutGraph(aa, text, "eve", "secret");
    std.debug.print("R5-IB: {d} refusals: {d} records, {d} counted; {d} name secret, {d} payroll\n", .{ asked, told.records, told.suppressed, secret, payroll });
    try testing.expect(payroll >= 10);
    try testing.expectEqual(asked, told.records + told.suppressed);
    // Three kinds: secret, payroll, graphs that do not exist.
    try testing.expect(told.records <= 3 * 10);
}

test "R5-MA: a live log moved away with no limit set is begun again, and goes on rotating" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    for ([_]u64{ 0, 4000 }) |max_bytes| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try harness.tmpDirRealpathAlloc(aa, &tmp.sub_path);
        const path = try std.fmt.allocPrint(aa, "{s}/audit.jsonl", .{dir});
        const moved = try std.fmt.allocPrint(aa, "{s}/moved", .{dir});
        // The limit, when there is one, is far away.
        const config = audit.AuditLogger.Config{ .enabled = true, .file_path = path, .rotate_bytes = 4000, .max_bytes = max_bytes * 1000, .digest_interval = 5 };
        {
            var logger = try audit.AuditLogger.init(testing.allocator, config);
            defer logger.deinit();
            var n: usize = 0;
            while (n < 3) : (n += 1) try appendRecord(&logger, n);
            try std.Io.Dir.cwd().rename(path, std.Io.Dir.cwd(), moved, io());
            const archived = (try std.Io.Dir.cwd().statFile(io(), moved, .{})).size;
            sleepMs(1100);
            while (n < 60) : (n += 1) try appendRecord(&logger, n);
            const grew = (try std.Io.Dir.cwd().statFile(io(), moved, .{})).size - archived;
            const rotated = (try rotatedFiles(aa, dir)).len;
            std.debug.print("R5-MA: limit {d}: {d} bytes more in the moved file, {d} rotated files\n", .{ config.max_bytes, grew, rotated });
            try testing.expectEqual(@as(u64, 0), grew);
            try testing.expect(rotated >= 2);
            _ = try std.Io.Dir.cwd().statFile(io(), path, .{});
        }
        const key = std.mem.trim(u8, try std.Io.Dir.cwd().readFileAlloc(io(), try std.fmt.allocPrint(aa, "{s}.pub", .{path}), aa, .limited(4096)), " \n");
        try testing.expect(try verifyLog(aa, path, &.{ "--pubkey", key }) != 0);
        try std.Io.Dir.cwd().rename(moved, std.Io.Dir.cwd(), try std.fmt.allocPrint(aa, "{s}.1", .{path}), io());
        try testing.expectEqual(@as(u8, 0), try verifyLog(aa, path, &.{ "--pubkey", key }));
    }
}

test "R5-MA: a file put in the place of a moved live log is used only if it is an empty one of the server's" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const Put = enum { empty, content, symlink, readable_by_all, hard_link };
    var wrong: usize = 0;
    for (std.enums.values(Put)) |put| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try harness.tmpDirRealpathAlloc(aa, &tmp.sub_path);
        const path = try std.fmt.allocPrintSentinel(aa, "{s}/audit.jsonl", .{dir}, 0);
        const moved = try std.fmt.allocPrint(aa, "{s}/audit.jsonl.1", .{dir});
        const other = try std.fmt.allocPrintSentinel(aa, "{s}/other", .{dir}, 0);
        const config = audit.AuditLogger.Config{ .enabled = true, .file_path = path, .rotate_bytes = 4000, .digest_interval = 5 };
        {
            var logger = try audit.AuditLogger.init(testing.allocator, config);
            defer logger.deinit();
            var n: usize = 0;
            while (n < 3) : (n += 1) try appendRecord(&logger, n);
            try cwd.rename(path, cwd, moved, io());
            const archived = (try cwd.statFile(io(), moved, .{})).size;
            const text = if (put == .content) "somebody's\n" else "";
            const at = if (put == .symlink or put == .hard_link) other else path;
            const mode: u32 = if (put == .readable_by_all) 0o644 else 0o600;
            const made = try cwd.createFile(io(), at, .{ .exclusive = true, .permissions = .fromMode(@intCast(mode)) });
            try made.writeStreamingAll(io(), text);
            made.close(io());
            if (put == .symlink) try testing.expectEqual(@as(c_int, 0), std.c.symlink(other.ptr, path.ptr));
            if (put == .hard_link) try testing.expectEqual(@as(c_int, 0), std.c.link(other.ptr, path.ptr));
            sleepMs(1100);
            while (n < 60) : (n += 1) try appendRecord(&logger, n);
            const grew = (try cwd.statFile(io(), moved, .{})).size - archived;
            const rotated = (try rotatedFiles(aa, dir)).len - 1;
            std.debug.print("R5-MA: {t}: {d} bytes more in the moved file, {d} rotated files\n", .{ put, grew, rotated });
            if (put == .empty) {
                wrong += @intFromBool(grew != 0 or rotated < 2);
            } else {
                // Left alone, not renamed as a rotated log, and no record is lost.
                const left = cwd.readFileAlloc(io(), path, aa, .limited(1 << 20)) catch "gone";
                wrong += @intFromBool(grew == 0 or rotated != 0 or !std.mem.eql(u8, left, text));
                // Taken away: the log goes on at its path.
                cwd.deleteFile(io(), path) catch {};
                sleepMs(1100);
                while (n < 70) : (n += 1) try appendRecord(&logger, n);
                const live = cwd.readFileAlloc(io(), path, aa, .limited(1 << 20)) catch "";
                wrong += @intFromBool(live.len == 0);
            }
        }
        const key = std.mem.trim(u8, try cwd.readFileAlloc(io(), try std.fmt.allocPrint(aa, "{s}.pub", .{path}), aa, .limited(4096)), " \n");
        const verified = try verifyLog(aa, path, &.{ "--pubkey", key });
        std.debug.print("R5-MA: {t}: verify exits {d}\n", .{ put, verified });
        wrong += @intFromBool(verified != 0);
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}
