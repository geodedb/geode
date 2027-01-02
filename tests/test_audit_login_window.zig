// Audit 2026-12-22 (QUIC-WINDOW): what a peer without a login can make the
// server hold in QUIC streams that nobody reads.
//
// Before login only the first stream is read. The QUIC library takes 16 MiB on
// each of 1000 streams, and raises its 256 MiB for the connection whenever the
// peer says it is blocked. Now a connection that has shown no login is closed
// once its streams hold more than `schema.max_bytes_before_login`.
//
// CANARY: REQ=REQ-AUDIT-QUIC-WINDOW; FEATURE="QuicTransport"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_login_window.zig; OWNER=transport; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const harness = @import("node_scan_stream_harness.zig");

const A = std.heap.smp_allocator;
const mib = 1 << 20;
const streams = 30;
const per_stream = 8 * mib;

fn residentKib(pid: std.posix.pid_t) !u64 {
    var path: [64]u8 = undefined;
    var buf: [8192]u8 = undefined;
    const io = std.Io.Threaded.global_single_threaded.io();
    const text = try std.Io.Dir.cwd().readFile(io, try std.fmt.bufPrint(&path, "/proc/{d}/status", .{pid}), &buf);
    const at = std.mem.indexOf(u8, text, "VmRSS:") orelse return error.NoVmRss;
    var words = std.mem.tokenizeAny(u8, text[at + "VmRSS:".len ..], " \t\n");
    return std.fmt.parseInt(u64, words.next().?, 10);
}

fn sizeOf(c: *util.QuicProtoClient, a: std.mem.Allocator, bytes: usize) !void {
    const text = try a.alloc(u8, bytes);
    defer a.free(text);
    @memset(text, 'a');
    const query = try std.fmt.allocPrint(a, "RETURN size('{s}') AS n", .{text});
    defer a.free(query);
    var r = try c.executeAndCollect(A, query, util.emptyParams(), 10);
    defer r.deinit(A);
    try testing.expectEqual(@as(?[]const u8, null), r.error_code);
    try testing.expectEqual(@as(i64, @intCast(bytes)), r.rows[0][0].int);
}

const Client = util.QuicProtoClient;

/// Send `bytes` on a new stream that never ends (so it is not closed here).
fn fill(c: *Client, bytes: usize) !void {
    const s = try c.client.openStream(true);
    const data = try A.alloc(u8, bytes);
    defer A.free(data);
    @memset(data, 0);
    var done: usize = 0;
    var tries: usize = 0;
    while (done < bytes) : (tries += 1) {
        if (tries > 20_000) return error.StreamStalled;
        if (c.client.isClosed()) return error.ConnectionClosed;
        const wrote = s.write(data[done..]) catch 0;
        done += wrote;
        c.client.poll(if (wrote > 0) 0 else 1) catch {};
    }
}

test "QUIC-WINDOW: many connections below the limit stay open and log in, and hold no more than it each" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(A);
    defer arena.deinit();
    const aa = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const addr = try util.formatAddr(aa, try util.getRandomPort());
    var server = try util.spawnServer(A, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", try harness.tmpDirRealpathAlloc(aa, &tmp.sub_path) }, &.{"GEODE_QUIC_HELLO_READ_TIMEOUT_MS=600000"});
    defer server.deinit();
    try util.waitForServerReady(A, addr, 180_000);
    const pid = server.child.id.?;
    const io = std.Io.Threaded.global_single_threaded.io();

    var clients: [40]Client = undefined;
    var open: usize = 0;
    defer for (clients[0..open]) |*c| c.deinit();
    for (&clients) |*c| {
        c.* = try Client.connect(A, addr);
        open += 1;
        // The stream the server reads before a login.
        try testing.expect(try c.ping(A));
    }
    const idle = try residentKib(pid);
    // On a stream of their own, below the limit of 256 KiB.
    for (&clients) |*c| try fill(c, 200 * 1024);
    for (0..25) |_| {
        for (&clients) |*c| c.client.poll(1) catch {};
        io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
    const full = try residentKib(pid);
    std.debug.print("40 connections without a login, 200 KiB each: resident {d} -> {d} KiB\n", .{ idle, full });
    std.debug.print("closed by the server: {d}, holding at most {d} bytes\n", .{ try floodsClosed(&server), try mostHeld(&server) });
    try testing.expectEqual(@as(usize, 0), try floodsClosed(&server));
    for (&clients) |*c| {
        try testing.expect(!c.client.isClosed());
        var hello = try c.hello(A, util.defaultUsername(), util.defaultPassword());
        defer hello.deinit(A);
        try testing.expect(hello.success);
    }
    // Twice the limit: buffers grow in steps.
    try testing.expect(full < idle + 40 * 512);
}

test "QUIC-WINDOW: a peer without a login fills no streams, one with a login sends what it needs" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(A);
    defer arena.deinit();
    const aa = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const addr = try util.formatAddr(aa, try util.getRandomPort());
    // The login timeout is not what ends it.
    var server = try util.spawnServer(A, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", try harness.tmpDirRealpathAlloc(aa, &tmp.sub_path) }, &.{"GEODE_QUIC_HELLO_READ_TIMEOUT_MS=600000"});
    defer server.deinit();
    try util.waitForServerReady(A, addr, 180_000);
    const pid = server.child.id.?;
    const io = std.Io.Threaded.global_single_threaded.io();

    const before = try residentKib(pid);
    var peak = before;
    var taken: usize = 0;
    var closed = false;
    {
        var c = try util.QuicProtoClient.connect(A, addr);
        defer c.deinit();
        // Two bytes of a HELLO that never comes, and data on the others.
        try c.stream.writeAll("\x00\x00");
        const others = try aa.alloc(@TypeOf(c.stream), streams);
        for (others) |*s| s.* = try c.client.openStream(true);
        defer for (others) |s| s.deinit();
        const sent = try aa.alloc(usize, streams);
        @memset(sent, 0);
        const chunk: [32 * 1024]u8 = @splat(0);
        var idle: usize = 0;
        // Until all is sent, the server closes, or nothing moves for 20 s.
        while (taken < streams * per_stream and idle < 20_000) {
            closed = c.client.isClosed();
            if (closed) break;
            var moved = false;
            for (others, sent) |s, *n| {
                if (n.* >= per_stream) continue;
                const wrote = s.write(chunk[0..@min(chunk.len, per_stream - n.*)]) catch 0;
                n.* += wrote;
                taken += wrote;
                moved = moved or wrote > 0;
            }
            c.client.poll(1) catch {};
            if (moved) idle = 0 else {
                idle += 1;
                io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            peak = @max(peak, try residentKib(pid));
        }
        // What was on its way.
        for (0..50) |_| {
            c.client.poll(1) catch {};
            closed = closed or c.client.isClosed();
            io.sleep(.fromMilliseconds(20), .awake) catch {};
            peak = @max(peak, try residentKib(pid));
        }
    }
    std.debug.print("without a login: {d} KiB sent, resident {d} -> {d} KiB, connection ended: {any}\n", .{ taken / 1024, before, peak, closed });

    // A login takes the limit away: more than it, over one connection.
    {
        var c = try util.QuicProtoClient.connect(A, addr);
        defer c.deinit();
        var hello = try c.hello(A, util.defaultUsername(), util.defaultPassword());
        defer hello.deinit(A);
        try testing.expect(hello.success);
        var best: i64 = std.math.maxInt(i64);
        for (0..10) |_| {
            const start = nowMs();
            try sizeOf(&c, A, 4 * mib);
            best = @min(best, nowMs() - start);
        }
        std.debug.print("with a login: a statement of 4 MiB takes {d} ms (best of 10)\n", .{best});
        try testing.expect(!c.client.isClosed());
    }
    try testing.expect(closed);
    try testing.expect(try floodsClosed(&server) >= 1);
    // For what it held, which nobody read, not for its age.
    const held = try mostHeld(&server);
    std.debug.print("closed while it held {d} KiB\n", .{held / 1024});
    try testing.expect(held > 256 * 1024);
    try testing.expect(peak < before + 64 * 1024);
}

/// How often the server closed a connection for `closeFloodsBeforeLogin`. That
/// a client sees its connection end proves less: a loaded machine ends it too.
fn floodsClosed(server: anytype) !usize {
    const text = try server.readLogTail(A, 16 * mib);
    defer A.free(text);
    return std.mem.count(u8, text, "holds too much, or stays too long, without a login");
}

/// The most that a connection held when the server closed it.
fn mostHeld(server: anytype) !u64 {
    const text = try server.readLogTail(A, 16 * mib);
    defer A.free(text);
    var most: u64 = 0;
    var parts = std.mem.splitSequence(u8, text, " held=");
    _ = parts.next();
    while (parts.next()) |rest| {
        const end = std.mem.indexOfNone(u8, rest, "0123456789") orelse rest.len;
        most = @max(most, std.fmt.parseInt(u64, rest[0..end], 10) catch 0);
    }
    return most;
}

fn nowMs() i64 {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
}

fn pollAll(clients: []Client, ms: u32) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    for (0..ms / 20) |_| {
        for (clients) |*c| c.client.poll(1) catch {};
        io.sleep(.fromMilliseconds(20), .awake) catch {};
    }
}

test "QUIC-WINDOW: the cluster port keeps few connections without the token, for a short time, and little of what they send" {
    // The test's node has no CA for its peers, which only a Debug build allows.
    if (builtin.os.tag != .linux or builtin.mode != .Debug) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(A);
    defer arena.deinit();
    const aa = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const addr = try util.formatAddr(aa, try util.getRandomPort());
    const cluster_port = try util.getRandomPort();
    const cluster_addr = try util.formatAddr(aa, cluster_port);
    // A cluster of three whose other two nodes are not there.
    const peers = try std.fmt.allocPrint(aa, "127.0.0.1:{d},127.0.0.1:{d},127.0.0.1:{d}", .{ cluster_port, try util.getRandomPort(), try util.getRandomPort() });
    var server = try util.spawnServer(A, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--cluster-port", try std.fmt.allocPrint(aa, "{d}", .{cluster_port}), "--peers", peers, "--data-dir", try harness.tmpDirRealpathAlloc(aa, &tmp.sub_path) }, &.{ "GEODE_CLUSTER_TOKEN=a cluster token of the test, long enough", "GEODE_NODE_ID=1", "GEODE_CLUSTER_INSECURE=1" });
    defer server.deinit();
    try util.waitForServerReady(A, addr, 180_000);

    // Ten, against at most one for each of the two peers and four more.
    var clients: [10]Client = undefined;
    var open: usize = 0;
    defer for (clients[0..open]) |*c| c.deinit();
    for (&clients) |*c| {
        c.* = try Client.connect(A, cluster_addr);
        open += 1;
        try fill(c, 1);
    }
    pollAll(&clients, 2_000);
    // The oldest went, the newest are there.
    for (clients[0..4]) |*c| try testing.expect(c.client.isClosed());
    for (clients[4..]) |*c| try testing.expect(!c.client.isClosed());
    // Nobody stays without the token.
    pollAll(&clients, 12_000);
    for (&clients) |*c| try testing.expect(c.client.isClosed());

    const waited = try floodsClosed(&server);
    try testing.expect(waited >= 1);

    // More than two of the largest frames at once: closed for what it holds.
    // A loaded machine may take so long to send it that the time comes first.
    for (0..5) |_| {
        var c = try Client.connect(A, cluster_addr);
        defer c.deinit();
        for (0..4) |_| fill(&c, 15 * mib) catch break;
        const start = nowMs();
        while (!c.client.isClosed() and nowMs() - start < 15_000) c.client.poll(5) catch {};
        try testing.expect(c.client.isClosed());
        if (try mostHeld(&server) > 32 * mib) break;
    } else return error.NeverClosedForWhatItHolds;
    std.debug.print("cluster port: closed while it held {d} KiB\n", .{try mostHeld(&server) / 1024});
}
