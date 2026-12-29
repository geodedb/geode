// SI-7 (audit 2026-12-22): the LSP listener `geode serve` co-hosts took any
// number of connections and kept each one, a thread and up to 16 MiB of a
// message that never came, for as long as the peer liked, logged in or not.
//
// Real servers and sockets: silent peers, peers that send one byte at a time,
// a flood of connections, a message too large before a login, an idle session;
// a logged-in user keeps getting answers meanwhile.
//
// CANARY: REQ=REQ-AUDIT-SI7-LSP-SESSION-LIMITS; FEATURE="Embedded LSP"; ASPECT=LoginAndIdleLimits; STATUS=TESTED; TEST=tests/test_audit_lsp_session_limits.zig; OWNER=lsp; UPDATED=2026-12-23
const std = @import("std");
const builtin = @import("builtin");
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const test_ports = @import("test_ports.zig");
const scratch = @import("test_scratch.zig");
const fixture = @import("audit_fle_server_fixture.zig");

const testing = std.testing;
const a = testing.allocator;
const fd_t = std.c.fd_t;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn sleepMs(ms: u64) void {
    io().sleep(.fromNanoseconds(@as(i96, ms) * std.time.ns_per_ms), .awake) catch {};
}

fn monoMs() u64 {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
}

const Server = struct {
    dir: scratch.ScratchDir,
    handle: util.ServerHandle,
    lsp_port: u16,
    addr: []u8,

    fn start(name: []const u8, settings: []const []const u8) !Server {
        var dir = try scratch.ScratchDir.create(name);
        errdefer dir.remove();
        const data = try std.fs.path.join(a, &.{ dir.path(), "data" });
        defer a.free(data);
        const lsp_port = try test_ports.freeTcpPort();
        const addr = try util.formatAddr(a, try test_ports.freeUdpPortExcept(&.{lsp_port}));
        errdefer a.free(addr);
        var buf: [32]u8 = undefined;
        var env: [8][]const u8 = undefined;
        env[0] = try std.fmt.bufPrint(&buf, "GEODE_LSP_PORT={d}", .{lsp_port});
        @memcpy(env[1..][0..settings.len], settings);
        var handle = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data }, env[0 .. settings.len + 1]);
        errdefer handle.deinit();
        try util.waitForServerReady(a, addr, 60_000);
        return .{ .dir = dir, .handle = handle, .lsp_port = lsp_port, .addr = addr };
    }

    fn stop(self: *Server) void {
        self.handle.deinit();
        a.free(self.addr);
        self.dir.remove();
    }

    fn connect(self: *const Server) !fd_t {
        const deadline = monoMs() + 30_000;
        while (true) : (sleepMs(50)) {
            if (connectFrom(self.lsp_port, 1)) |fd| return fd;
            if (monoMs() >= deadline) return error.ConnectFailed;
        }
    }

    /// A session of the admin, logged in.
    fn login(self: *const Server) !fd_t {
        const fd = try self.connect();
        errdefer _ = std.c.close(fd);
        if (!sendLogin(fd, util.defaultUsername(), util.defaultPassword())) return error.SessionClosed;
        if (!try loggedIn(fd)) return error.LoginRefused;
        return fd;
    }
};

/// A connection from 127.0.0.`source`.
fn connectFrom(port: u16, source: u8) ?fd_t {
    const fd = std.c.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
    if (fd < 0) return null;
    var sa = std.posix.sockaddr.in{ .family = std.posix.AF.INET, .port = 0, .addr = std.mem.nativeToBig(u32, 0x7F000000 + @as(u32, source)), .zero = .{0} ** 8 };
    if (std.c.bind(fd, @ptrCast(&sa), @sizeOf(std.posix.sockaddr.in)) == 0) {
        sa.port = std.mem.nativeToBig(u16, port);
        sa.addr = std.mem.nativeToBig(u32, 0x7F000001);
        if (std.c.connect(fd, @ptrCast(&sa), @sizeOf(std.posix.sockaddr.in)) == 0) return fd;
    }
    _ = std.c.close(fd);
    return null;
}

fn sendLogin(fd: fd_t, user: []const u8, password: []const u8) bool {
    var buf: [512]u8 = undefined;
    const body = std.fmt.bufPrint(&buf,
        \\{{"jsonrpc":"2.0","id":1,"method":"initialize","params":{{"processId":null,"rootUri":null,"capabilities":{{}},"initializationOptions":{{"geode":{{"username":"{s}","password":"{s}"}}}}}}}}
    , .{ user, password }) catch return false;
    return sendFrame(fd, body);
}

/// What `sendLogin` was answered.
fn loggedIn(fd: fd_t) !bool {
    const answer = try receive(fd, "\"id\":1");
    defer a.free(answer);
    return std.mem.indexOf(u8, answer, "\"capabilities\"") != null;
}

/// `write` without SIGPIPE; false once the server closed the connection.
fn send(fd: fd_t, bytes: []const u8) bool {
    return std.c.send(fd, bytes.ptr, bytes.len, std.os.linux.MSG.NOSIGNAL) == @as(isize, @intCast(bytes.len));
}

fn closed(fd: fd_t) bool {
    var b: [1]u8 = undefined;
    const n = std.c.recv(fd, &b, 1, std.os.linux.MSG.PEEK | std.os.linux.MSG.DONTWAIT);
    if (n == 0) return true;
    return n < 0 and std.posix.errno(n) != .AGAIN;
}

fn sendFrame(fd: fd_t, body: []const u8) bool {
    var head: [48]u8 = undefined;
    return send(fd, std.fmt.bufPrint(&head, "Content-Length: {d}\r\n\r\n", .{body.len}) catch return false) and send(fd, body);
}

fn request(fd: fd_t, body: []const u8, needle: []const u8) ![]u8 {
    if (!sendFrame(fd, body)) return error.SessionClosed;
    return receive(fd, needle);
}

/// What arrived when the frame with `needle` is among it.
fn receive(fd: fd_t, needle: []const u8) ![]u8 {
    var got: std.ArrayList(u8) = .empty;
    errdefer got.deinit(a);
    const deadline = monoMs() + 30_000;
    while (std.mem.indexOf(u8, got.items, needle) == null) {
        if (monoMs() > deadline) return error.NoAnswer;
        var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&pfd, 500) == 0) continue;
        var chunk: [16384]u8 = undefined;
        const n = std.c.recv(fd, &chunk, chunk.len, 0);
        if (n <= 0) return error.SessionClosed;
        try got.appendSlice(a, chunk[0..@intCast(n)]);
    }
    return got.toOwnedSlice(a);
}

/// The logged-in user asks for something and is answered.
fn ask(fd: fd_t, id: u32) !void {
    var buf: [256]u8 = undefined;
    var needle: [24]u8 = undefined;
    const body = try std.fmt.bufPrint(&buf,
        \\{{"jsonrpc":"2.0","id":{d},"method":"textDocument/hover","params":{{"textDocument":{{"uri":"file:///x.gql"}},"position":{{"line":0,"character":0}}}}}}
    , .{id});
    a.free(try request(fd, body, try std.fmt.bufPrint(&needle, "\"id\":{d}", .{id})));
}

fn countOpen(fds: []const fd_t) usize {
    var n: usize = 0;
    for (fds) |fd| n += @intFromBool(!closed(fd));
    return n;
}

fn closeAll(fds: []const fd_t) void {
    for (fds) |fd| _ = std.c.close(fd);
}

test "SI-7: peers that do not log in are closed in time and in number, and a logged-in user keeps working" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var server = try Server.start("audit-si7-login", &.{ "GEODE_LSP_LOGIN_TIMEOUT_MS=3000", "GEODE_LSP_MAX_LOGINS=8" });
    defer server.stop();
    const user = try server.login();
    defer _ = std.c.close(user);
    var id: u32 = 10;

    // Silent, one byte at a time in the header, one byte at a time in the body.
    var slow: [6]fd_t = undefined;
    for (&slow) |*fd| fd.* = try server.connect();
    defer closeAll(&slow);
    try testing.expect(send(slow[5], "Content-Length: 5000\r\n\r\n"));
    const t0 = monoMs();
    while (countOpen(&slow) > 0 and monoMs() - t0 < 12_000) : (sleepMs(100)) {
        _ = send(slow[4], "C");
        _ = send(slow[5], " ");
        try ask(user, id);
        id += 1;
    }
    const took = monoMs() - t0;
    std.debug.print("SI-7: {d} of 6 peers without a login left after {d} ms\n", .{ countOpen(&slow), took });
    try testing.expectEqual(@as(usize, 0), countOpen(&slow));
    try testing.expect(took > 1_500); // the time to log in is theirs

    // A message no login needs: closed at once.
    {
        const fd = try server.connect();
        defer _ = std.c.close(fd);
        try testing.expect(send(fd, "Content-Length: 8000000\r\n\r\n"));
        const t1 = monoMs();
        while (!closed(fd) and monoMs() - t1 < 1_500) sleepMs(20);
        try testing.expect(closed(fd));
    }

    // Many at once: the oldest make room, and a login gets in between them.
    var flood: [60]fd_t = undefined;
    var opened: usize = 0;
    defer closeAll(flood[0..opened]);
    const t2 = monoMs();
    for (&flood) |*fd| {
        fd.* = try server.connect();
        opened += 1;
    }
    sleepMs(300);
    const open = countOpen(&flood);
    const flood_ms = monoMs() - t2;
    std.debug.print("SI-7: {d} of 60 connections open after {d} ms\n", .{ open, flood_ms });
    try testing.expect(open <= 8);
    if (flood_ms < 2_500) try testing.expect(open >= 1);
    try ask(user, id);
    const second = try server.login();
    defer _ = std.c.close(second);
    try ask(second, 2);
    try ask(user, id + 1);
}

test "SI-7: sessions are bounded, an idle one is closed and gives its place, a busy one stays" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var server = try Server.start("audit-si7-idle", &.{ "GEODE_LSP_IDLE_TIMEOUT_MS=3000", "GEODE_LSP_MAX_SESSIONS=2" });
    defer server.stop();
    const busy = try server.login();
    defer _ = std.c.close(busy);
    const idle = try server.login();
    defer _ = std.c.close(idle);
    {
        const third = try server.connect();
        defer _ = std.c.close(third);
        const t = monoMs();
        while (!closed(third) and monoMs() - t < 1_500) sleepMs(20);
        try testing.expect(closed(third));
    }
    const t0 = monoMs();
    var id: u32 = 10;
    while (monoMs() - t0 < 7_000) : (id += 1) {
        try ask(busy, id);
        // A part of a message is no use of the session.
        _ = send(idle, "C");
        sleepMs(300);
    }
    try testing.expect(closed(idle));
    const next = try server.login();
    defer _ = std.c.close(next);
    try ask(next, 2);
    try ask(busy, id);
}

test "SI-7: logins that arrive together do not pass the limit of sessions" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var server = try Server.start("audit-si7-together", &.{"GEODE_LSP_MAX_SESSIONS=2"});
    defer server.stop();
    var fds: [8]fd_t = undefined;
    var opened: usize = 0;
    defer closeAll(fds[0..opened]);
    // All are connected before the first has logged in.
    for (&fds) |*fd| {
        fd.* = try server.connect();
        opened += 1;
    }
    for (fds) |fd| try testing.expect(sendLogin(fd, util.defaultUsername(), util.defaultPassword()));
    var in: usize = 0;
    for (fds) |fd| in += @intFromBool(try loggedIn(fd));
    std.debug.print("SI-7: {d} of 8 logged in, the limit is 2\n", .{in});
    try testing.expectEqual(@as(usize, 2), in);
}

test "SI-7: one user cannot take every session" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var server = try Server.start("audit-si7-user", &.{"GEODE_LSP_MAX_SESSIONS_PER_USER=2"});
    defer server.stop();
    const other = "si7other";
    const password = "Another Passphrase For SI7 1";
    {
        var c = try util.QuicProtoClient.connect(a, server.addr);
        defer c.deinit();
        var h = try c.hello(a, util.defaultUsername(), util.defaultPassword());
        defer h.deinit(a);
        try fixture.quicOk(&c, "CREATE USER " ++ other ++ " SET PASSWORD '" ++ password ++ "' ROLE readonly");
    }
    const first = try server.login();
    defer _ = std.c.close(first);
    const second = try server.login();
    var second_open = true;
    defer if (second_open) {
        _ = std.c.close(second);
    };
    try testing.expectError(error.LoginRefused, server.login());
    const fd = try server.connect();
    defer _ = std.c.close(fd);
    try testing.expect(sendLogin(fd, other, password));
    try testing.expect(try loggedIn(fd));
    // A session that ends gives its place back.
    _ = std.c.close(second);
    second_open = false;
    const t0 = monoMs();
    const again = while (true) : (sleepMs(100)) {
        break server.login() catch |err| {
            if (err != error.LoginRefused or monoMs() - t0 > 10_000) return err;
            continue;
        };
    };
    defer _ = std.c.close(again);
    try ask(again, 2);
    try ask(first, 2);
}

/// `per_s` connections a second from 127.0.0.`source`, silent or each with a
/// login of a user who does not exist.
const Flood = struct {
    port: u16,
    source: u8,
    per_s: u64,
    logins: bool,
    stop: std.atomic.Value(bool) = .init(false),
    opened: std.atomic.Value(u64) = .init(0),

    fn run(f: *Flood) void {
        var ring: [64]?fd_t = @splat(null);
        defer for (ring) |fd| {
            if (fd) |x| _ = std.c.close(x);
        };
        const t0 = monoMs();
        var i: u64 = 0;
        while (!f.stop.load(.acquire) and monoMs() - t0 < 120_000) {
            const slot = &ring[i % ring.len];
            if (slot.*) |x| _ = std.c.close(x);
            slot.* = connectFrom(f.port, f.source);
            i += 1;
            if (slot.*) |x| {
                _ = f.opened.fetchAdd(1, .monotonic);
                var name: [24]u8 = undefined;
                if (f.logins) _ = sendLogin(x, std.fmt.bufPrint(&name, "nobody{d}", .{i}) catch unreachable, "Wrong Passphrase For Nobody");
            }
            const due = t0 + i * 1000 / f.per_s;
            const now = monoMs();
            if (due > now) sleepMs(due - now);
        }
    }
};

test "SI-7: a flood of connections cuts no login off" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var server = try Server.start("audit-si7-flood", &.{});
    defer server.stop();
    // The first tells that the listener is there.
    _ = std.c.close(try server.login());
    for ([_]Flood{
        // The user's own address, as every client behind loopback has.
        .{ .port = server.lsp_port, .source = 1, .per_s = 400, .logins = false },
        // Another address that keeps the server checking passwords.
        .{ .port = server.lsp_port, .source = 2, .per_s = 100, .logins = true },
    }) |case| {
        var flood = case;
        const thread = try std.Thread.spawn(.{}, Flood.run, .{&flood});
        defer thread.join();
        defer flood.stop.store(true, .release);
        sleepMs(1000);
        const before = flood.opened.load(.monotonic);
        const t0 = monoMs();
        var cut: usize = 0;
        var slowest: u64 = 0;
        for (0..8) |_| {
            const t = monoMs();
            // Closed before its password came it may try again.
            const fd = while (true) {
                break server.login() catch |err| {
                    if (err != error.SessionClosed or monoMs() - t > 30_000) return err;
                    cut += 1;
                    continue;
                };
            };
            _ = std.c.close(fd);
            slowest = @max(slowest, monoMs() - t);
        }
        const rate = (flood.opened.load(.monotonic) - before) * 1000 / @max(1, monoMs() - t0);
        std.debug.print("SI-7: flood from 127.0.0.{d}, {d}/s, logins {}: {d} cut off, the slowest of 8 logins {d} ms\n", .{ case.source, rate, case.logins, cut, slowest });
        try testing.expect(cut <= 1);
        try testing.expect(slowest < 20_000);
    }
}
