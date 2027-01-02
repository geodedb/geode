// A stop must not look clean when it was not (2026-12-22 audit, LIVE-G): the
// server printed "data flush complete" after a checkpoint that failed, and
// exited 0 then and after a flush that ran out of time.
//
// CANARY: REQ=REQ-AUDIT-LIVE-STOP-STATUS; FEATURE="Shutdown"; ASPECT=UncleanStopExitCode; STATUS=TESTED; TEST=tests/test_audit_live_stop_status.zig; OWNER=storage; UPDATED=2026-12-23
const std = @import("std");
const builtin = @import("builtin");
const geode_test_bin = @import("geode_test_bin");
const geode = @import("geode");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = std.Io.Threaded.global_single_threaded.io();
const cwd = std.Io.Dir.cwd;

fn start(data_dir: []const u8, extra: []const []const u8) !util.ServerHandle {
    const port = try util.getRandomPort();
    const addr = try util.formatAddr(gpa, port);
    // A store the caller's environment names is never opened.
    const named = try std.fmt.allocPrint(gpa, "GEODE_DATA_DIR={s}", .{data_dir});
    defer gpa.free(named);
    // No periodic checkpoint: the stop's own is the one under test.
    const base = [_][]const u8{ named, "GEODE_LSP_PORT=0", "GEODE_SHUTDOWN_DRAIN_TIMEOUT_MS=5000" };
    const env = try std.mem.concat(gpa, []const u8, &.{ &base, extra });
    defer gpa.free(env);
    var server = util.spawnServer(gpa, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir, "--persist-interval", "3600000" }, env) catch |err| {
        gpa.free(addr);
        return err;
    };
    server.port = port;
    server.addr = addr;
    errdefer server.deinit();
    util.waitForSpawnedServer(&server, 90_000) catch |err| {
        server.reportStartupFailure(err);
        return err;
    };
    return server;
}

fn ask(client: *util.QuicProtoClient, q: []const u8) !i64 {
    var r = try client.executeAndCollect(gpa, q, util.emptyParams(), 10);
    defer r.deinit(gpa);
    if (r.error_code) |code| {
        std.debug.print("'{s}' answered {s} {s}\n", .{ q, code, r.error_message orelse "" });
        return error.QueryFailed;
    }
    return if (r.rows.len == 1 and r.rows[0].len == 1 and r.rows[0][0] == .int) r.rows[0][0].int else 0;
}

fn login(server: *const util.ServerHandle) !util.QuicProtoClient {
    var client = try util.QuicProtoClient.connect(gpa, server.getAddr());
    errdefer client.deinit();
    var h = try client.hello(gpa, util.defaultUsername(), util.defaultPassword());
    defer h.deinit(gpa);
    if (!h.success) return error.HelloFailed;
    return client;
}

const nodes = 50;

fn write(server: *const util.ServerHandle) !void {
    var client = try login(server);
    defer client.deinit();
    var buf: [64]u8 = undefined;
    for (0..nodes) |i| _ = try ask(&client, try std.fmt.bufPrint(&buf, "CREATE (:P {{i: {d}}})", .{i}));
}

const Stopped = struct {
    code: u8,
    log: []u8,

    fn has(self: Stopped, text: []const u8) bool {
        return std.mem.indexOf(u8, self.log, text) != null;
    }
};

/// SIGTERM, then the exit code and the output. The server is reaped here.
fn stop(server: *util.ServerHandle) !Stopped {
    const pid = server.child.id.?;
    try std.posix.kill(pid, .TERM);
    var waited: usize = 0;
    var status: u32 = 0;
    while (true) : (waited += 1) {
        const rc = std.os.linux.wait4(pid, &status, std.os.linux.W.NOHANG, null);
        if (rc == @as(usize, @intCast(pid))) break;
        if (waited > 1200) return error.ServerDidNotStop;
        io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
    server.child.id = null;
    const log = try server.readLogTail(gpa, 256 * 1024);
    errdefer gpa.free(log);
    if (!std.os.linux.W.IFEXITED(status)) {
        std.debug.print("the server was ended by a signal, status {d}\n", .{status});
        return error.KilledBySignal;
    }
    return .{ .code = std.os.linux.W.EXITSTATUS(status), .log = log };
}

/// Sets the mode of every directory below and including `path`.
fn chmodDirs(path: []const u8, mode: std.posix.mode_t) !void {
    var dir = try cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .directory) continue;
        const sub = try std.fs.path.join(gpa, &.{ path, e.name });
        defer gpa.free(sub);
        try chmodDirs(sub, mode);
    }
    const z = try gpa.dupeZ(u8, path);
    defer gpa.free(z);
    if (std.os.linux.errno(std.os.linux.chmod(z, mode)) != .SUCCESS) return error.ChmodFailed;
}

fn expectAllNodes(data_dir: []const u8) !void {
    var server = try start(data_dir, &.{});
    defer server.deinit();
    var client = try login(&server);
    defer client.deinit();
    try testing.expectEqual(@as(i64, nodes), try ask(&client, "MATCH (n:P) RETURN count(n) AS c"));
}

test "a clean stop says so and exits 0" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var root = try scratch.ScratchDir.create("audit-live-stop-clean");
    defer root.remove();
    var server = try start(root.path(), &.{});
    defer server.deinit();
    try write(&server);
    const s = try stop(&server);
    defer gpa.free(s.log);
    errdefer std.debug.print("exit code {d}\n{s}\n", .{ s.code, s.log[s.log.len -| 3000..] });
    try testing.expectEqual(@as(u8, 0), s.code);
    try testing.expect(s.has("[shutdown] data flush complete"));
    try testing.expect(!s.has("[shutdown] ERROR"));
}

test "a stop whose checkpoint fails reports an error, exits 74 and loses nothing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // Modes do not bind root.
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var root = try scratch.ScratchDir.create("audit-live-stop-failed");
    defer root.remove();
    var server = try start(root.path(), &.{});
    defer server.deinit();
    try write(&server);
    const s = blk: {
        try chmodDirs(root.path(), 0o500);
        defer chmodDirs(root.path(), 0o700) catch |err| std.debug.print("cannot restore the modes: {t}\n", .{err});
        break :blk try stop(&server);
    };
    defer gpa.free(s.log);
    errdefer std.debug.print("exit code {d}\n{s}\n", .{ s.code, s.log[s.log.len -| 3000..] });
    // The setup worked: the checkpoint did fail.
    try testing.expect(s.has("clean-shutdown flush failed"));
    try testing.expect(!s.has("[shutdown] data flush complete"));
    try testing.expect(s.has("[shutdown] ERROR: the data flush failed"));
    try testing.expectEqual(@as(u8, 74), s.code);
    try expectAllNodes(root.path());
}

fn chmodDir(path: []const u8, mode: std.posix.mode_t) !void {
    const z = try gpa.dupeZ(u8, path);
    defer gpa.free(z);
    if (std.os.linux.errno(std.os.linux.chmod(z, mode)) != .SUCCESS) return error.ChmodFailed;
}

test "a stop that cannot save the graph registry exits 74 and loses nothing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    var root = try scratch.ScratchDir.create("audit-live-stop-registry");
    defer root.remove();
    var server = try start(root.path(), &.{});
    defer server.deinit();
    try write(&server);
    const s = blk: {
        // The registry lies in the data directory itself; the graphs' own
        // directories stay writable.
        try chmodDir(root.path(), 0o500);
        defer chmodDir(root.path(), 0o700) catch |err| std.debug.print("cannot restore the mode: {t}\n", .{err});
        break :blk try stop(&server);
    };
    defer gpa.free(s.log);
    errdefer std.debug.print("exit code {d}\n{s}\n", .{ s.code, s.log[s.log.len -| 3000..] });
    try testing.expect(s.has("failed to persist graph registry"));
    try testing.expect(!s.has("full checkpoint failed"));
    try testing.expectEqual(@as(u8, 74), s.code);
    try testing.expect(!s.has("[shutdown] data flush complete"));
    try expectAllNodes(root.path());
}

test "a graph that cannot be closed after the flush makes the stop unclean" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    const store = geode.graph_store;
    for ([_]bool{ false, true }) |fails| {
        var root = try scratch.ScratchDir.create("audit-live-stop-close");
        defer root.remove();
        _ = try store.initGlobalAdapter(std.heap.smp_allocator, root.path());
        _ = try store.initGlobalStore(std.heap.smp_allocator, root.path());
        const adapter = store.getGlobalAdapter().?;
        _ = try adapter.createNode(store.DEFAULT_GRAPH_NAME, &.{"P"});
        store.flushForCleanShutdown();
        try testing.expect(!store.cleanShutdownUnflushed());
        // A write that came after the flush: the close has to save it.
        _ = try adapter.createNode(store.DEFAULT_GRAPH_NAME, &.{"P"});
        if (fails) try chmodDirs(root.path(), 0o500);
        store.deinitGlobalStore();
        if (fails) try chmodDirs(root.path(), 0o700);
        try testing.expectEqual(fails, store.cleanShutdownUnflushed());
        // The write is in the log.
        const again = try geode.graph_storage_adapter.StorageAdapter.init(gpa, root.path(), .{});
        defer again.deinit();
        const ids = try again.getNodesByLabel(store.DEFAULT_GRAPH_NAME, "P", gpa);
        defer gpa.free(ids);
        try testing.expectEqual(@as(usize, 2), ids.len);
    }
}

test "a stop whose flush runs out of time reports an error, exits 75 and loses nothing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var root = try scratch.ScratchDir.create("audit-live-stop-late");
    defer root.remove();
    var server = try start(root.path(), &.{ "GEODE_TEST_SHUTDOWN_FLUSH_STALL_MS=60000", "GEODE_CLEAN_SHUTDOWN_FLUSH_TIMEOUT_MS=5000" });
    defer server.deinit();
    try write(&server);
    const s = try stop(&server);
    defer gpa.free(s.log);
    errdefer std.debug.print("exit code {d}\n{s}\n", .{ s.code, s.log[s.log.len -| 3000..] });
    try testing.expect(s.has("[shutdown] ERROR: durability flush exceeded 5000ms budget"));
    try testing.expect(!s.has("[shutdown] data flush complete"));
    try testing.expectEqual(@as(u8, 75), s.code);
    try expectAllNodes(root.path());
}
