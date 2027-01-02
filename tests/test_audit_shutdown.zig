// Audit round 3, item 10: SIGTERM with a QUIC statement still running. The
// connection drain counts connections, not the threads that serve them, so
// with a short GEODE_SHUTDOWN_DRAIN_TIMEOUT_MS the store was flushed and freed
// while a query handler read it (a segmentation fault after "store closed").
//
// Each round starts a real `geode serve` with a drain limit of 0, runs a
// cartesian of 8 million combinations over QUIC, part of the rounds inside a
// transaction that wrote, and stops the server. It must exit 0 without a
// crash, and the next start must have the committed node and not the open
// transaction's.
//
// Round 4 (M4): the same for an embedded LSP session that outlives its drain,
// here one whose thread is held (ptrace) until the server has given up on it,
// and which then goes on with the document it was sent.
//
// CANARY: REQ=REQ-AUDIT-R3-10-QUIC-SHUTDOWN-UAF; FEATURE="QuicServerLifecycle"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_shutdown.zig; OWNER=transport; UPDATED=2026-12-22

const std = @import("std");
const builtin = @import("builtin");
const geode_test_bin = @import("geode_test_bin");
const harness = @import("node_scan_stream_harness.zig");
const util = @import("proto_test_util.zig");
const testing = std.testing;
const linux = std.os.linux;

const rounds = 6;
const slow = "MATCH (a:Slow), (b:Slow), (c:Slow) RETURN count(*) AS c";

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn sleepMs(ms: u64) void {
    io().sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
}

fn waitExit(pid: std.posix.pid_t, deadline_ms: u64) ?u32 {
    var waited: u64 = 0;
    while (waited < deadline_ms) : (waited += 50) {
        var status: u32 = 0;
        const rc: isize = @bitCast(linux.waitpid(pid, &status, linux.W.NOHANG));
        if (rc == pid) return status;
        if (rc < 0) return null;
        sleepMs(50);
    }
    return null;
}

const Login = struct {
    client: util.QuicProtoClient,
    hello: util.HelloResult,

    fn open(a: std.mem.Allocator, addr: []const u8) !Login {
        var client = try util.QuicProtoClient.connect(a, addr);
        errdefer client.deinit();
        const hello = try client.hello(a, util.defaultUsername(), util.defaultPassword());
        if (!hello.success) return error.HelloFailed;
        return .{ .client = client, .hello = hello };
    }

    fn rows(self: *Login, a: std.mem.Allocator, query: []const u8) !usize {
        var res = try self.client.executeAndCollect(a, query, util.emptyParams(), 1000);
        defer res.deinit(a);
        if (res.error_code) |code| {
            std.debug.print("{s}: {s} {s}\n", .{ query, code, res.error_message orelse "" });
            return error.StatementFailed;
        }
        return res.rows.len;
    }
};

test "R3-10: a QUIC statement running at the forced end of the drain does not read a freed store" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    // The clients are abandoned with their server; nothing to report leaked.
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try harness.tmpDirRealpathAlloc(a, &tmp.sub_path);
    const data_dir = try std.fmt.allocPrint(a, "{s}/data", .{base});
    try std.Io.Dir.cwd().createDirPath(io(), data_dir);

    var crashed: usize = 0;
    for (0..rounds + 1) |round| {
        const addr = try util.formatAddr(a, try util.getRandomPort());
        const log_path = try std.fmt.allocPrint(a, "{s}/server-{d}.log", .{ base, round });
        const cmd = try std.fmt.allocPrint(a, "exec '{s}' serve --listen {s} --data-dir '{s}' 2>>'{s}'", .{ geode_test_bin.geode_exe, addr, data_dir, log_path });
        var handle = try util.spawnServer(a, &.{ "/bin/sh", "-c", cmd }, &.{"GEODE_SHUTDOWN_DRAIN_TIMEOUT_MS=0"});
        defer handle.deinit();
        const pid = handle.child.id orelse return error.NoServerPid;
        try util.waitForServerReady(a, addr, 120_000);

        var c = try Login.open(a, addr);
        if (round == 0) {
            _ = try c.rows(a, "FOR i IN range(0, 200) CREATE (:Slow {i: i})");
            _ = try c.rows(a, "INSERT (:Kept {i: 1})");
        }
        try testing.expectEqual(@as(usize, 200), try c.rows(a, "MATCH (n:Slow) RETURN n.i"));
        try testing.expectEqual(@as(usize, 1), try c.rows(a, "MATCH (n:Kept) RETURN n.i"));
        try testing.expectEqual(@as(usize, 0), try c.rows(a, "MATCH (n:Open) RETURN n.i"));
        if (round == rounds) break;

        if (round % 2 == 1) {
            _ = try c.rows(a, "START TRANSACTION");
            _ = try c.rows(a, "INSERT (:Open {i: 1})");
        }
        try c.client.writeMessage(.{ .execute = .{ .session_id = c.client.session_id, .query = slow, .params = .empty } });
        for (0..20) |_| {
            c.client.client.poll(0) catch {};
            sleepMs(50);
        }
        try std.posix.kill(pid, .TERM);
        const status = waitExit(pid, 60_000);
        if (status != null) handle.child.id = null;
        const log = try std.Io.Dir.cwd().readFileAlloc(io(), log_path, a, .limited(64 << 20));
        const s = status orelse return error.ShutdownNotWithinDeadline;
        const clean = linux.W.IFEXITED(s) and linux.W.EXITSTATUS(s) == 0 and
            std.mem.indexOf(u8, log, "Segmentation fault") == null and std.mem.indexOf(u8, log, "panic:") == null;
        std.debug.print("R3-10: round {d}: exit status {x}, crashed {}\n", .{ round, s, !clean });
        if (!clean) {
            crashed += 1;
            std.debug.print("{s}\n", .{log[log.len -| 3000..]});
        }
        try testing.expect(std.mem.indexOf(u8, log, "[shutdown] data flush complete") != null);
    }
    try testing.expectEqual(@as(usize, 0), crashed);
}

fn dialLsp(port: u16) !std.c.fd_t {
    const deadline: usize = 600;
    for (0..deadline) |_| {
        const fd = std.c.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
        if (fd < 0) return error.SocketFailed;
        const peer = std.posix.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        if (std.c.connect(fd, @ptrCast(&peer), @sizeOf(std.posix.sockaddr.in)) == 0) return fd;
        _ = std.c.close(fd);
        sleepMs(50);
    }
    return error.LspNotListening;
}

fn sendFrame(a: std.mem.Allocator, fd: std.c.fd_t, body: []const u8) !void {
    const frame = try std.fmt.allocPrint(a, "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
    var off: usize = 0;
    while (off < frame.len) {
        const n = std.c.send(fd, frame[off..].ptr, frame.len - off, std.posix.MSG.NOSIGNAL);
        if (n <= 0) return error.SendFailed;
        off += @intCast(n);
    }
}

/// A didOpen message with a document of about `bytes`.
fn didOpen(a: std.mem.Allocator, uri: []const u8, bytes: usize) ![]const u8 {
    const line = "MATCH (n:Slow) WHERE n.i = 1 RETURN n.i;\\n";
    const text = try a.alloc(u8, bytes / line.len * line.len);
    for (0..text.len / line.len) |i| @memcpy(text[i * line.len ..][0..line.len], line);
    return std.fmt.allocPrint(a,
        \\{{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{{"textDocument":{{"uri":"{s}","languageId":"gql","version":1,"text":"{s}"}}}}}}
    , .{ uri, text });
}

fn readUntil(fd: std.c.fd_t, wanted: []const u8) !void {
    var buf: [65536]u8 = undefined;
    var kept: usize = 0;
    while (true) {
        const n = std.c.read(fd, buf[kept..].ptr, buf.len - kept);
        if (n <= 0) return error.SessionClosed;
        const have = kept + @as(usize, @intCast(n));
        if (std.mem.indexOf(u8, buf[0..have], wanted) != null) return;
        kept = @min(have, wanted.len);
        std.mem.copyForwards(u8, buf[0..kept], buf[have - kept .. have]);
    }
}

const Ticks = std.AutoHashMapUnmanaged(linux.pid_t, u64);

/// The CPU time of each thread of `pid`.
fn cpuTicks(a: std.mem.Allocator, pid: linux.pid_t) !Ticks {
    var out: Ticks = .empty;
    var dir = try std.Io.Dir.cwd().openDir(io(), try std.fmt.allocPrint(a, "/proc/{d}/task", .{pid}), .{ .iterate = true });
    defer dir.close(io());
    var it = dir.iterate();
    while (try it.next(io())) |entry| {
        const tid = std.fmt.parseInt(linux.pid_t, entry.name, 10) catch continue;
        const path = try std.fmt.allocPrintSentinel(a, "/proc/{d}/task/{d}/stat", .{ pid, tid }, 0);
        const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDONLY });
        if (fd < 0) continue;
        defer _ = std.c.close(fd);
        var buf: [1024]u8 = undefined;
        const n = std.c.read(fd, &buf, buf.len);
        if (n <= 0) continue;
        const stat = buf[0..@intCast(n)];
        // utime is the 12th field after the name.
        var fields = std.mem.tokenizeScalar(u8, stat[(std.mem.lastIndexOfScalar(u8, stat, ')') orelse continue) + 1 ..], ' ');
        for (0..11) |_| _ = fields.next();
        try out.put(a, tid, try std.fmt.parseInt(u64, fields.next() orelse continue, 10));
    }
    return out;
}

fn busiest(before: Ticks, after: Ticks) ?linux.pid_t {
    var best: ?linux.pid_t = null;
    var most: u64 = 0;
    var it = after.iterator();
    while (it.next()) |kv| {
        const used = kv.value_ptr.* -| (before.get(kv.key_ptr.*) orelse 0);
        if (used <= most) continue;
        most = used;
        best = kv.key_ptr.*;
    }
    return best;
}

const any_thread: u32 = 0x40000000; // __WALL

/// Stop one thread of our child; the others run on.
fn hold(tid: linux.pid_t) !void {
    if (linux.errno(linux.ptrace(linux.PTRACE.SEIZE, tid, 0, 0, 0)) != .SUCCESS) return error.PtraceRefused;
    errdefer letGo(tid);
    if (linux.errno(linux.ptrace(linux.PTRACE.INTERRUPT, tid, 0, 0, 0)) != .SUCCESS) return error.PtraceRefused;
    var status: u32 = 0;
    const rc: isize = @bitCast(linux.waitpid(tid, &status, any_thread));
    if (rc != tid or !linux.W.IFSTOPPED(status)) return error.ThreadNotStopped;
}

fn letGo(tid: linux.pid_t) void {
    if (linux.errno(linux.ptrace(linux.PTRACE.DETACH, tid, 0, 0, 0)) == .SUCCESS) return;
    // The process ended with the thread held: until its tracer has collected
    // the thread, no wait for the process returns.
    for (0..200) |_| {
        var status: u32 = 0;
        if (linux.waitpid(tid, &status, any_thread | linux.W.NOHANG) != 0) return;
        sleepMs(50);
    }
}

test "R4-M4: the store is not freed under an LSP session that outlives its drain" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    try stopWithSessionHeld(.saved);
}

// CANARY: REQ=REQ-AUDIT-M3-FAILED-FLUSH-TOLD; FEATURE="Shutdown"; ASPECT=ExitWithHandlersLeft; STATUS=TESTED; TEST=tests/test_audit_shutdown.zig; OWNER=server; UPDATED=2026-12-23
test "a flush that fails while a session still runs is not reported as a clean stop" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    // Modes do not bind root.
    if (linux.geteuid() == 0) return error.SkipZigTest;
    try stopWithSessionHeld(.failed);
}

/// Sets the mode of every directory below and including `path`.
fn chmodDirs(a: std.mem.Allocator, path: []const u8, mode: std.posix.mode_t) !void {
    var dir = try std.Io.Dir.cwd().openDir(io(), path, .{ .iterate = true });
    defer dir.close(io());
    var it = dir.iterate();
    while (try it.next(io())) |e| {
        if (e.kind == .directory) try chmodDirs(a, try std.fs.path.join(a, &.{ path, e.name }), mode);
    }
    if (linux.errno(linux.chmod(try a.dupeZ(u8, path), mode)) != .SUCCESS) return error.ChmodFailed;
}

fn stopWithSessionHeld(flush: enum { saved, failed }) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try harness.tmpDirRealpathAlloc(a, &tmp.sub_path);
    const data_dir = try std.fmt.allocPrint(a, "{s}/data", .{base});
    try std.Io.Dir.cwd().createDirPath(io(), data_dir);
    const addr = try util.formatAddr(a, try util.getRandomPort());
    const lsp_port = try util.getRandomTcpPort();
    const log_path = try std.fmt.allocPrint(a, "{s}/server.log", .{base});
    const cmd = try std.fmt.allocPrint(a, "exec '{s}' serve --listen {s} --data-dir '{s}' 2>>'{s}'", .{ geode_test_bin.geode_exe, addr, data_dir, log_path });
    var handle = try util.spawnServer(a, &.{ "/bin/sh", "-c", cmd }, &.{ "GEODE_SHUTDOWN_DRAIN_TIMEOUT_MS=0", try std.fmt.allocPrint(a, "GEODE_LSP_PORT={d}", .{lsp_port}) });
    defer handle.deinit();
    const pid = handle.child.id orelse return error.NoServerPid;
    try util.waitForServerReady(a, addr, 120_000);

    if (flush == .failed) {
        // A change to flush, made before a thread is held: that thread may
        // have what a statement waits for.
        var c = try Login.open(a, addr);
        var res = try c.client.executeAndCollectWithTimeout(a, "INSERT (:Kept {i: 1})", util.emptyParams(), 1000, 60);
        defer res.deinit(a);
        if (res.error_code != null) return error.StatementFailed;
    }
    const fd = try dialLsp(lsp_port);
    defer _ = std.c.close(fd);
    const limit = std.posix.timeval{ .sec = 120, .usec = 0 };
    try std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&limit));
    try sendFrame(a, fd, try std.fmt.allocPrint(a,
        \\{{"jsonrpc":"2.0","id":1,"method":"initialize","params":{{"processId":null,"rootUri":null,"capabilities":{{}},"initializationOptions":{{"geode":{{"username":"{s}","password":"{s}","graph":"default"}}}}}}}}
    , .{ util.defaultUsername(), util.defaultPassword() }));
    var answer: [4096]u8 = undefined;
    const n = std.c.read(fd, &answer, answer.len);
    if (n <= 0 or std.mem.indexOf(u8, answer[0..@intCast(n)], "\"capabilities\"") == null) return error.InitializeRefused;
    try sendFrame(a, fd, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    // Its thread is held where it waits for a message: however fast the
    // machine, the session does not end while the server waits for it.
    const before_doc = try cpuTicks(a, pid);
    try sendFrame(a, fd, try didOpen(a, "file:///first.gql", 2 * 1024 * 1024));
    try sendFrame(a, fd, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"textDocument/hover\",\"params\":{\"textDocument\":{\"uri\":\"file:///first.gql\"},\"position\":{\"line\":0,\"character\":1}}}");
    try readUntil(fd, "\"id\":2");
    sleepMs(200);
    const session = busiest(before_doc, try cpuTicks(a, pid)) orelse return error.NoSessionThread;
    try hold(session);
    std.debug.print("R4-M4: flush {t}: session thread held\n", .{flush});
    var held = true;
    defer if (held) letGo(session);
    try sendFrame(a, fd, try didOpen(a, "file:///second.gql", 64 * 1024));

    // No directory takes a new file from here on.
    if (flush == .failed) try chmodDirs(a, data_dir, 0o500);
    defer if (flush == .failed) chmodDirs(a, data_dir, 0o700) catch |err| std.debug.print("cannot restore the modes: {t}\n", .{err});

    try std.posix.kill(pid, .TERM);
    for (0..1200) |_| {
        const so_far = try std.Io.Dir.cwd().readFileAlloc(io(), log_path, a, .limited(64 << 20));
        if (std.mem.indexOf(u8, so_far, "LSP session(s) still running") != null) break;
        sleepMs(50);
    }
    letGo(session);
    held = false;
    const status = waitExit(pid, 120_000);
    if (status != null) handle.child.id = null;
    const log = try std.Io.Dir.cwd().readFileAlloc(io(), log_path, a, .limited(64 << 20));
    const s = status orelse return error.ShutdownNotWithinDeadline;
    const tail = log[std.mem.indexOf(u8, log, "[shutdown] signal received") orelse 0 ..];
    const outlived = std.mem.indexOf(u8, tail, "LSP session(s) still running") != null;
    const freed = std.mem.indexOf(u8, tail, "store closed") != null;
    std.debug.print("R4-M4: exit status {x}, session outlived its drain {}, store freed {}\n", .{ s, outlived, freed });
    if (!outlived) {
        std.debug.print("{s}\n", .{tail[0..@min(tail.len, 3000)]});
        return error.SessionEndedInTime;
    }
    try testing.expect(!freed);
    // All its waits together: 10 s and the drain limit, 0 here, and 1 s at the end.
    const ready = "[shutdown] ready to flush ";
    const at = (std.mem.indexOf(u8, tail, ready) orelse return error.WaitsNotReported) + ready.len;
    const waited = try std.fmt.parseInt(u64, tail[at .. at + (std.mem.indexOf(u8, tail[at..], "ms") orelse return error.WaitsNotReported)], 10);
    std.debug.print("E2: ready to flush after {d} ms\n", .{waited});
    try testing.expect(waited < 13_000);
    const claimed = std.mem.indexOf(u8, tail, "[shutdown] data flush complete") != null;
    if (flush == .failed) {
        // The setup worked: the checkpoint did fail.
        try testing.expect(std.mem.indexOf(u8, tail, "clean-shutdown flush failed") != null);
        try testing.expect(!claimed);
        try testing.expect(std.mem.indexOf(u8, tail, "[shutdown] ERROR") != null);
        try testing.expect(linux.W.IFEXITED(s) and linux.W.EXITSTATUS(s) == 74);
        return;
    }
    try testing.expect(linux.W.IFEXITED(s) and linux.W.EXITSTATUS(s) == 0);
    try testing.expect(claimed);
}
