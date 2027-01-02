// LIVE-C and LIVE-F of the 2026-12-22 audit, with a real server:
// - one connected client that asks nothing kept every QUIC poll worker polling
//   (0.6 of a core for as long as it stayed);
// - a client that vanished must be dropped at --idle-timeout.
//
// CANARY: REQ=REQ-AUDIT-LIVE-IDLE; FEATURE="QUICTransport"; ASPECT=QuietPollWorkersWait; STATUS=TESTED; TEST=tests/test_audit_live_idle.zig; OWNER=transport; UPDATED=2026-12-24
const std = @import("std");
const builtin = @import("builtin");
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = std.Io.Threaded.global_single_threaded.io();

fn sleepMs(ms: u64) void {
    io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
}

fn nowNs() u64 {
    var ts: std.posix.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// CPU time of `pid` over `ms` in percent of one core.
fn cpuPercent(pid: std.posix.pid_t, ms: u64) !f64 {
    const start = nowNs();
    const before = try cpuTicks(pid);
    sleepMs(ms);
    const after = try cpuTicks(pid);
    const seconds = @as(f64, @floatFromInt(nowNs() - start)) / std.time.ns_per_s;
    return @as(f64, @floatFromInt(after - before)) / 100.0 / seconds * 100.0; // USER_HZ
}

fn cpuTicks(pid: std.posix.pid_t) !u64 {
    var path: [64]u8 = undefined;
    var buf: [4096]u8 = undefined;
    const stat = try std.Io.Dir.cwd().readFile(io, try std.fmt.bufPrint(&path, "/proc/{d}/stat", .{pid}), &buf);
    // Fields 14 and 15, counted from the state (3) behind the name.
    var it = std.mem.tokenizeScalar(u8, stat[(std.mem.lastIndexOfScalar(u8, stat, ')') orelse return error.BadStat) + 1 ..], ' ');
    for (3..14) |_| _ = it.next();
    const user = try std.fmt.parseInt(u64, it.next() orelse return error.BadStat, 10);
    return user + try std.fmt.parseInt(u64, it.next() orelse return error.BadStat, 10);
}

/// The server's gauge of open QUIC connections.
fn openConnections(port: u16) !u64 {
    const linux = std.os.linux;
    const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.NoSocket;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    const addr: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    if (linux.errno(linux.connect(fd, @ptrCast(&addr), @sizeOf(@TypeOf(addr)))) != .SUCCESS) return error.NoMetrics;
    const request = "GET /metrics HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
    if (linux.write(fd, request, request.len) != request.len) return error.NoMetrics;
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    while (true) {
        var buf: [16384]u8 = undefined;
        const n = linux.read(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        try body.appendSlice(gpa, buf[0..n]);
        // The server may keep the connection.
        const head = std.mem.indexOf(u8, body.items, "\r\n\r\n") orelse continue;
        const at = std.ascii.indexOfIgnoreCase(body.items[0..head], "content-length:") orelse continue;
        const line = std.mem.sliceTo(body.items[at + "content-length:".len .. head], '\r');
        if (body.items.len >= head + 4 + try std.fmt.parseInt(usize, std.mem.trim(u8, line, " "), 10)) break;
    }
    var lines = std.mem.splitScalar(u8, body.items, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "quic_active_connections ")) continue;
        const text = std.mem.trim(u8, line[(std.mem.lastIndexOfScalar(u8, line, ' ') orelse continue) + 1 ..], " \r");
        return @intFromFloat(try std.fmt.parseFloat(f64, text));
    }
    return error.NoGauge;
}

fn query(client: *util.QuicProtoClient) !void {
    var r = try client.executeAndCollect(gpa, "RETURN 1 AS n", util.emptyParams(), 10);
    defer r.deinit(gpa);
    if (r.error_code != null or r.rows.len != 1) return error.QueryFailed;
}

fn login(server: *const util.ServerHandle) !util.QuicProtoClient {
    var client = try util.QuicProtoClient.connect(gpa, server.getAddr());
    errdefer client.deinit();
    var h = try client.hello(gpa, util.defaultUsername(), util.defaultPassword());
    defer h.deinit(gpa);
    if (!h.success) return error.HelloFailed;
    return client;
}

test "LIVE-C, LIVE-F: an idle client costs no CPU and gets prompt answers, a vanished one is dropped at the idle timeout" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var root = try scratch.ScratchDir.create("audit-live-idle");
    defer root.remove();
    const metrics = try util.getRandomTcpPort();
    var env: [64]u8 = undefined;
    // A store the caller's environment names is never opened.
    const named = try std.fmt.allocPrint(gpa, "GEODE_DATA_DIR={s}", .{root.path()});
    defer gpa.free(named);
    const port = try util.getRandomPort();
    const addr = try util.formatAddr(gpa, port);
    // As many poll workers as a release build has.
    var server = util.spawnServer(gpa, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", root.path(), "--idle-timeout", "12000" }, &.{ named, "GEODE_LSP_PORT=0", "GEODE_QUIC_POLL_WORKERS=16", try std.fmt.bufPrint(&env, "GEODE_METRICS_PORT={d}", .{metrics}) }) catch |err| {
        gpa.free(addr);
        return err;
    };
    server.port = port;
    server.addr = addr;
    defer server.deinit();
    util.waitForSpawnedServer(&server, 90_000) catch |err| {
        server.reportStartupFailure(err);
        return err;
    };
    // The probes that waited for the server are gone first.
    for (0..300) |_| {
        if (try openConnections(metrics) == 0) break;
        sleepMs(100);
    } else return error.ProbesNeverDropped;
    const pid = server.child.id.?;
    sleepMs(1000);
    const none = try cpuPercent(pid, 3000);

    var idle = try login(&server);
    defer idle.deinit();
    try query(&idle);
    try testing.expectEqual(@as(u64, 1), try openConnections(metrics));
    sleepMs(500);
    const one = try cpuPercent(pid, 3000);
    std.debug.print("CPU: {d:.1}% with no client, {d:.1}% with an idle one\n", .{ none, one });

    // Asked after a pause, it answers at once.
    var slowest: u64 = 0;
    for (0..20) |_| {
        sleepMs(150); // the poll workers are quiet after 100 ms
        const start = nowNs();
        try query(&idle);
        slowest = @max(slowest, nowNs() - start);
    }
    std.debug.print("slowest answer after a pause: {d} ms\n", .{slowest / std.time.ns_per_ms});

    var gone = try login(&server);
    try query(&gone);
    const last_heard = nowNs();
    try testing.expectEqual(@as(u64, 2), try openConnections(metrics));
    gone.abandon();
    var dropped_ms: ?u64 = null;
    while (nowNs() - last_heard < 30 * std.time.ns_per_s) {
        // The other one stays in use.
        try query(&idle);
        if (try openConnections(metrics) == 1) {
            dropped_ms = (nowNs() - last_heard) / std.time.ns_per_ms;
            break;
        }
        sleepMs(200);
    }
    std.debug.print("the vanished client was dropped after {?d} ms (idle timeout 12000)\n", .{dropped_ms});
    try query(&idle);

    try testing.expect(one <= none + 10.0);
    try testing.expect(slowest < 500 * std.time.ns_per_ms);
    try testing.expect(dropped_ms != null and dropped_ms.? >= 11_000 and dropped_ms.? < 17_000);
}
