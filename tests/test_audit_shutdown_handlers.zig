// CANARY: REQ=REQ-AUDIT-SHUT-UAF; FEATURE="GracefulShutdown"; ASPECT=NoTeardownUnderRunningHandler; STATUS=TESTED; TEST=tests/test_audit_shutdown_handlers.zig; OWNER=server; UPDATED=2026-12-23
//
// The thread of a connection's first stream is detached and nothing joined
// it: after the drain timeout, shutdown freed the store under a statement
// that was still running (SIGSEGV after "store closed").
//
// Contract: SIGTERM while statements run past the drain timeout ends the
// process with exit code 0 and no crash; what was acknowledged is there after
// a restart and an open transaction is not.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const linux = std.os.linux;
const testing = std.testing;
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const disk_store_dir = @import("disk_store_dir.zig");
const schema = @import("schema");

const a = testing.allocator;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn sleepMs(ms: i64) void {
    io().sleep(.fromMilliseconds(ms), .awake) catch {};
}

fn connect(addr: []const u8) !util.QuicProtoClient {
    var c = try util.QuicProtoClient.connect(a, addr);
    errdefer c.deinit();
    var h = try c.hello(a, util.defaultUsername(), util.defaultPassword());
    defer h.deinit(a);
    if (!h.success) return error.HelloFailed;
    return c;
}

fn ok(c: *util.QuicProtoClient, query: []const u8) !void {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 1000);
    defer r.deinit(a);
    if (r.error_code) |code| {
        std.debug.print("{s}: {s}\n", .{ query, code });
        return error.QueryFailed;
    }
}

fn intOf(c: *util.QuicProtoClient, query: []const u8) !i64 {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 1000);
    defer r.deinit(a);
    if (r.error_code != null or r.rows.len != 1) return error.QueryFailed;
    return switch (r.rows[0][0]) {
        .int => |v| v,
        else => error.UnexpectedValue,
    };
}

fn start(addr: []const u8, dir: []const u8) !util.ServerHandle {
    return startGrpc(addr, dir, null);
}

fn startGrpc(addr: []const u8, dir: []const u8, grpc_addr: ?[]const u8) !util.ServerHandle {
    const base = [_][]const u8{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", dir, "--persist-interval", "3600000" };
    const argv = try std.mem.concat(a, []const u8, &.{ &base, if (grpc_addr) |g| &.{ "--listen-grpc", g } else &.{} });
    defer a.free(argv);
    var h = try util.spawnServer(a, argv, &.{ "GEODE_SHUTDOWN_DRAIN_TIMEOUT_MS=0", "GEODE_GRPC_ALLOW_PLAINTEXT_FALLBACK=1" });
    errdefer h.deinit();
    util.waitForServerReady(a, addr, 60_000) catch |err| {
        h.reportStartupFailure(err);
        return err;
    };
    return h;
}

/// SIGTERM, then the exit code (128 + the signal when one ended it).
fn terminate(h: *util.ServerHandle) !u32 {
    const pid = h.child.id orelse return error.NoServerPid;
    try posix.kill(pid, .TERM);
    for (0..1200) |_| {
        var st: u32 = 0;
        const rc: isize = @bitCast(linux.waitpid(pid, &st, linux.W.NOHANG));
        if (rc == pid) {
            h.child.id = null; // reaped here
            return if (linux.W.IFEXITED(st)) linux.W.EXITSTATUS(st) else 128 + @as(u32, @intFromEnum(linux.W.TERMSIG(st)));
        }
        sleepMs(50);
    }
    const log = try h.readLogTail(a, 8 * 1024);
    defer a.free(log);
    std.debug.print("the server did not stop within a minute:\n{s}\n", .{log});
    return error.ShutdownWedged;
}

test "SHUT-UAF: SIGTERM past the drain timeout never frees the store under a running statement" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var buf: [96]u8 = undefined;
    const dir = try disk_store_dir.make(&buf, "geode-audit-shut", "range");
    defer disk_store_dir.remove(dir);

    var failed = false;
    // How far a statement is when SIGTERM comes depends on the machine: a
    // range of delays, and statements of several lengths.
    for ([_]i64{ 200, 400, 700, 1000, 1500, 2000, 3000, 4500 }, 0..) |delay, round| {
        const addr = try util.formatAddr(a, try util.getRandomPort());
        defer a.free(addr);
        var h = try start(addr, dir);
        defer h.deinit();

        var c = try connect(addr);
        defer c.deinit();
        try testing.expectEqual(@as(i64, @intCast(round)), try intOf(&c, "MATCH (n:Kept) RETURN count(n) AS c"));
        try testing.expectEqual(@as(i64, 0), try intOf(&c, "MATCH (n:Open) RETURN count(n) AS c"));
        try ok(&c, "CREATE (:Kept)");
        var b = try c.begin(a);
        defer b.deinit(a);
        try ok(&c, "CREATE (:Open)");

        // Statements whose clients never read an answer.
        const queries = [_][]const u8{
            "FOR n IN range(1, 200000) RETURN n",
            "FOR n IN range(1, 100000) WITH n AS x ORDER BY x DESC RETURN x",
            "FOR n IN range(1, 200000) WITH n AS x, n % 7 AS y RETURN y, count(x) AS c",
            "MATCH (k:Kept) FOR n IN range(1, 100000) RETURN k, n",
        };
        var busy: [queries.len]util.QuicProtoClient = undefined;
        var n: usize = 0;
        defer for (busy[0..n]) |*x| x.deinit();
        while (n < busy.len) : (n += 1) {
            busy[n] = try connect(addr);
            errdefer busy[n].deinit();
            try busy[n].writeMessage(.{ .execute = schema.ExecuteRequest{
                .session_id = busy[n].session_id,
                .query = queries[n],
                .params = std.ArrayList(schema.Param).empty,
            } });
        }
        sleepMs(delay);
        const code = try terminate(&h);
        const log = try h.readLogTail(a, 64 * 1024);
        defer a.free(log);
        const crashed = std.mem.indexOf(u8, log, "Segmentation fault") != null or std.mem.indexOf(u8, log, "panic:") != null;
        std.debug.print("SIGTERM {d} ms into the statements: exit code {d}{s}\n", .{ delay, code, if (crashed) ", crashed" else "" });
        if (code != 0 or crashed) {
            failed = true;
            std.debug.print("--- end of the server's output ---\n{s}\n", .{log[log.len -| 6000..]});
        }
    }
    try testing.expect(!failed);
}

const nodes = 220;
/// Runs for many seconds, and holds the graph's lock meanwhile.
const long_write = "FOR j IN range(1, 100000) MATCH (p:P) SET p.v = j";
const long_read = "MATCH (k:P) FOR n IN range(1, 100000) RETURN k, n";

const Dir = struct {
    buf: [96]u8 = undefined,
    path: []const u8 = "",

    fn init(self: *Dir, tag: []const u8) !void {
        self.path = try disk_store_dir.make(&self.buf, "geode-audit-shut", tag);
    }

    fn deinit(self: *Dir) void {
        disk_store_dir.remove(self.path);
    }
};

/// Sets the mode of every directory below and including `path`.
fn chmodDirs(path: []const u8, mode: u32) !void {
    var d = try std.Io.Dir.cwd().openDir(io(), path, .{ .iterate = true });
    defer d.close(io());
    var it = d.iterate();
    while (try it.next(io())) |e| {
        if (e.kind != .directory) continue;
        const sub = try std.fs.path.join(a, &.{ path, e.name });
        defer a.free(sub);
        try chmodDirs(sub, mode);
    }
    const z = try a.dupeZ(u8, path);
    defer a.free(z);
    if (linux.errno(linux.chmod(z, mode)) != .SUCCESS) return error.ChmodFailed;
}

fn send(c: *util.QuicProtoClient, query: []const u8) !void {
    try c.writeMessage(.{ .execute = schema.ExecuteRequest{ .session_id = c.session_id, .query = query, .params = std.ArrayList(schema.Param).empty } });
}

fn logHas(h: *util.ServerHandle, text: []const u8) !bool {
    const log = try h.readLogTail(a, 256 * 1024);
    defer a.free(log);
    return std.mem.indexOf(u8, log, text) != null;
}

/// Makes the directory writable again once the server has reported a failed flush.
const Repair = struct {
    h: *util.ServerHandle,
    path: []const u8,
    failure_seen: bool = false,

    fn run(self: *Repair) void {
        for (0..600) |_| {
            if (logHas(self.h, "clean-shutdown flush failed") catch false) {
                self.failure_seen = true;
                break;
            }
            sleepMs(50);
        }
        chmodDirs(self.path, 0o700) catch |err| std.debug.print("cannot restore the modes: {t}\n", .{err});
    }
};

fn stopWithFailingFlush(tag: []const u8, repaired: bool) !void {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // Modes do not bind root.
    if (linux.geteuid() == 0) return error.SkipZigTest;
    var dir: Dir = .{};
    try dir.init(tag);
    defer dir.deinit();
    {
        const addr = try util.formatAddr(a, try util.getRandomPort());
        defer a.free(addr);
        var h = try start(addr, dir.path);
        defer h.deinit();
        var c = try connect(addr);
        defer c.deinit();
        try ok(&c, "FOR i IN range(1, 221) CREATE (:P {i: i, v: 0})");
        var busy = try connect(addr);
        defer busy.deinit();
        try send(&busy, long_read);
        sleepMs(1500);

        try chmodDirs(dir.path, 0o500);
        defer chmodDirs(dir.path, 0o700) catch {};
        var repair: Repair = .{ .h = &h, .path = dir.path };
        var t: ?std.Thread = if (repaired) try std.Thread.spawn(.{}, Repair.run, .{&repair}) else null;
        const code = terminate(&h) catch |err| {
            if (t) |th| th.join();
            return err;
        };
        if (t) |th| th.join();
        t = null;

        const log = try h.readLogTail(a, 256 * 1024);
        defer a.free(log);
        errdefer std.debug.print("exit code {d}\n{s}\n", .{ code, log[log.len -| 5000..] });
        const has = struct {
            fn f(l: []const u8, text: []const u8) bool {
                return std.mem.indexOf(u8, l, text) != null;
            }
        }.f;
        std.debug.print("{s}: exit code {d}, without teardown: {}\n", .{ tag, code, has(log, "exiting without freeing") });
        try testing.expect(has(log, "clean-shutdown flush failed"));
        if (repaired) {
            try testing.expect(repair.failure_seen);
            try testing.expect(has(log, "[shutdown] data flush complete"));
            try testing.expect(!has(log, "[shutdown] ERROR"));
            try testing.expectEqual(@as(u32, 0), code);
        } else {
            try testing.expect(!has(log, "[shutdown] data flush complete"));
            try testing.expect(has(log, "[shutdown] ERROR: the data flush failed"));
            try testing.expectEqual(@as(u32, 74), code);
        }
    }
    const addr = try util.formatAddr(a, try util.getRandomPort());
    defer a.free(addr);
    var h = try start(addr, dir.path);
    defer h.deinit();
    var c = try connect(addr);
    defer c.deinit();
    try testing.expectEqual(@as(i64, nodes), try intOf(&c, "MATCH (p:P) RETURN count(p) AS n"));
}

test "a stop beside a running statement reports a flush that failed" {
    try stopWithFailingFlush("failed", false);
}

test "a stop beside a running statement retries a flush that failed" {
    try stopWithFailingFlush("retried", true);
}

test "a read that never ends does not keep the server from stopping" {
    if (builtin.os.tag != .linux or builtin.mode != .Debug) return error.SkipZigTest;
    var dir: Dir = .{};
    try dir.init("stalled");
    defer dir.deinit();
    {
        const addr = try util.formatAddr(a, try util.getRandomPort());
        defer a.free(addr);
        var h = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", dir.path, "--persist-interval", "3600000" }, &.{ "GEODE_SHUTDOWN_DRAIN_TIMEOUT_MS=0", "GEODE_TEST_READ_STALL_MS=600000" });
        defer h.deinit();
        try util.waitForServerReady(a, addr, 60_000);
        var c = try connect(addr);
        defer c.deinit();
        try ok(&c, "FOR i IN range(1, 221) CREATE (:P {i: i, v: 0})");
        try ok(&c, "CREATE GRAPH stalled");
        try ok(&c, "USE GRAPH stalled");
        try ok(&c, "FOR i IN range(1, 221) CREATE (:P {i: i, v: 0})");
        // Acknowledged, and in no data file when the server stops.
        try ok(&c, "MATCH (p:P) SET p.v = 7");
        try ok(&c, "FOR i IN range(1, 51) CREATE (:Late {i: i})");
        try send(&c, "MATCH (p:P) RETURN sum(p.i) AS n");
        sleepMs(1500);

        const began = std.Io.Clock.Timestamp.now(io(), .awake).raw.nanoseconds;
        const code = try terminate(&h);
        const took_ms = @divTrunc(std.Io.Clock.Timestamp.now(io(), .awake).raw.nanoseconds - began, std.time.ns_per_ms);
        const log = try h.readLogTail(a, 256 * 1024);
        defer a.free(log);
        errdefer std.debug.print("{s}\n", .{log[log.len -| 5000..]});
        std.debug.print("stalled: exit code {d} after {d} ms\n", .{ code, took_ms });
        // Not a clean stop, and it says so.
        try testing.expectEqual(@as(u32, 74), code);
        try testing.expect(std.mem.indexOf(u8, log, "a statement that does not end still holds a graph's lock") != null);
        try testing.expect(std.mem.indexOf(u8, log, "[shutdown] data flush complete") == null);
        // The waits have 10 s together, and 1 s for each of the last two.
        try testing.expect(took_ms < 25_000);
    }
    const addr = try util.formatAddr(a, try util.getRandomPort());
    defer a.free(addr);
    var h = try start(addr, dir.path);
    defer h.deinit();
    var c = try connect(addr);
    defer c.deinit();
    try testing.expectEqual(@as(i64, nodes), try intOf(&c, "MATCH (p:P) RETURN count(p) AS n"));
    try ok(&c, "USE GRAPH stalled");
    try testing.expectEqual(@as(i64, nodes), try intOf(&c, "MATCH (p:P) RETURN count(p) AS n"));
    try testing.expectEqual(@as(i64, nodes * 7), try intOf(&c, "MATCH (p:P) RETURN sum(p.v) AS n"));
    try testing.expectEqual(@as(i64, 50), try intOf(&c, "MATCH (l:Late) RETURN count(l) AS n"));
    try testing.expectEqual(@as(i64, nodes * (nodes + 1) / 2), try intOf(&c, "MATCH (p:P) RETURN sum(p.i) AS n"));
}

test "a write that never ends does not keep the server from stopping" {
    if (builtin.os.tag != .linux or builtin.mode != .Debug) return error.SkipZigTest;
    var dir: Dir = .{};
    try dir.init("stalled-write");
    defer dir.deinit();
    {
        const addr = try util.formatAddr(a, try util.getRandomPort());
        defer a.free(addr);
        // The write stays at its sixth change of `late_v`, with the graph's lock.
        var h = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", dir.path, "--persist-interval", "3600000" }, &.{ "GEODE_SHUTDOWN_DRAIN_TIMEOUT_MS=0", "GEODE_TEST_STATEMENT_KILL_KEY=late_v", "GEODE_TEST_STATEMENT_KILL_AFTER=5", "GEODE_TEST_STATEMENT_STALL_MS=600000" });
        defer h.deinit();
        try util.waitForServerReady(a, addr, 60_000);
        var c = try connect(addr);
        defer c.deinit();
        try ok(&c, "FOR i IN range(1, 221) CREATE (:P {i: i, w: 0})");
        try ok(&c, "MATCH (p:P) SET p.w = 7");
        try ok(&c, "FOR i IN range(1, 51) CREATE (:Late {i: i})");
        try send(&c, "MATCH (p:P) SET p.late_v = 99");
        for (0..200) |_| {
            if (try logHas(&h, "a statement stays at a change")) break;
            sleepMs(50);
        } else return error.WriteDidNotStall;

        const code = try terminate(&h);
        const log = try h.readLogTail(a, 256 * 1024);
        defer a.free(log);
        errdefer std.debug.print("{s}\n", .{log[log.len -| 5000..]});
        std.debug.print("stalled write: exit code {d}\n", .{code});
        try testing.expectEqual(@as(u32, 74), code);
        try testing.expect(std.mem.indexOf(u8, log, "a statement that does not end still holds a graph's lock") != null);
        try testing.expect(std.mem.indexOf(u8, log, "[shutdown] data flush complete") == null);
    }
    const addr = try util.formatAddr(a, try util.getRandomPort());
    defer a.free(addr);
    var h = try start(addr, dir.path);
    defer h.deinit();
    var c = try connect(addr);
    defer c.deinit();
    // What was acknowledged, and nothing of the write that was not.
    try testing.expectEqual(@as(i64, nodes), try intOf(&c, "MATCH (p:P) RETURN count(p) AS n"));
    try testing.expectEqual(@as(i64, nodes * 7), try intOf(&c, "MATCH (p:P) RETURN sum(p.w) AS n"));
    try testing.expectEqual(@as(i64, 0), try intOf(&c, "MATCH (p:P) WHERE p.late_v IS NOT NULL RETURN count(p) AS n"));
    try testing.expectEqual(@as(i64, 50), try intOf(&c, "MATCH (l:Late) RETURN count(l) AS n"));
}

const GrpcWrite = struct {
    addr: []const u8,
    /// What the client saw; the server's end is an error too.
    result: anyerror!void = {},

    fn run(self: *GrpcWrite) void {
        self.result = self.go();
    }

    fn go(self: *GrpcWrite) !void {
        var c = try util.GrpcProtoClient.connect(a, self.addr);
        defer c.deinit();
        var h = try c.hello(a, util.defaultUsername(), util.defaultPassword());
        h.deinit(a);
        var r = try c.executeAndCollect(a, long_write, util.emptyParams(), 1000);
        r.deinit(a);
    }
};

test "a stop during a write that holds the graph's lock is clean and keeps none of it, over QUIC and gRPC" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir: Dir = .{};
    try dir.init("lock");
    defer dir.deinit();
    for ([_]bool{ false, true, false }, 0..) |grpc, round| {
        const addr = try util.formatAddr(a, try util.getRandomPort());
        defer a.free(addr);
        const gaddr = try util.formatAddr(a, try util.getRandomTcpPort());
        defer a.free(gaddr);
        var h = try startGrpc(addr, dir.path, gaddr);
        defer h.deinit();
        var c = try connect(addr);
        defer c.deinit();
        if (round == 0) try ok(&c, "FOR i IN range(1, 221) CREATE (:P {i: i, v: 0})");
        try testing.expectEqual(@as(i64, nodes), try intOf(&c, "MATCH (p:P) WHERE p.v = 0 RETURN count(p) AS n"));
        if (round == 2) break; // both rounds were checked

        var busy = try connect(addr);
        defer busy.deinit();
        var g: GrpcWrite = .{ .addr = gaddr };
        var t: ?std.Thread = null;
        if (grpc) t = try std.Thread.spawn(.{}, GrpcWrite.run, .{&g}) else try send(&busy, long_write);
        sleepMs(1500);
        const code = terminate(&h);
        if (t) |th| th.join();
        const log = try h.readLogTail(a, 256 * 1024);
        defer a.free(log);
        errdefer std.debug.print("{s}\n", .{log[log.len -| 5000..]});
        std.debug.print("{s}: exit code {!d}, client: {!}\n", .{ if (grpc) "gRPC" else "QUIC", code, g.result });
        try testing.expectEqual(@as(u32, 0), try code);
        try testing.expect(std.mem.indexOf(u8, log, "Segmentation fault") == null and std.mem.indexOf(u8, log, "panic:") == null);
        try testing.expect(std.mem.indexOf(u8, log, "[shutdown] data flush complete") != null);
    }
}
