// A stop must not look clean when it was not (2026-12-22 audit, LIVE-G): the
// server printed "data flush complete" after a checkpoint that failed, and
// exited 0 then and after a flush that ran out of time.
//
// CANARY: REQ=REQ-AUDIT-LIVE-STOP-STATUS; FEATURE="Shutdown"; ASPECT=UncleanStopExitCode; STATUS=TESTED; TEST=tests/test_audit_live_stop_status.zig; OWNER=storage; UPDATED=2026-12-23
const std = @import("std");
const builtin = @import("builtin");
const geode_test_bin = @import("geode_test_bin");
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

/// The directories of the graphs (32 hex characters).
fn graphDirs(a: std.mem.Allocator, data_dir: []const u8) ![]const []const u8 {
    var dir = try cwd().openDir(io, data_dir, .{ .iterate = true });
    defer dir.close(io);
    var out: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind == .directory and e.name.len == 32) try out.append(a, try a.dupe(u8, e.name));
    }
    return out.items;
}

// CANARY: REQ=REQ-AUDIT-FLUSH-NAMES-SKIPPED; FEATURE="Shutdown"; ASPECT=UnopenedGraphsNamed; STATUS=TESTED; TEST=tests/test_audit_live_stop_status.zig; OWNER=storage; UPDATED=2026-12-24
// "data flush complete" was also said when the checkpoint had left out graphs
// it could not open.
test "a stop names the graphs it could not open and saves the others" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var healthy: std.StringHashMapUnmanaged(void) = .empty;
    var root = try scratch.ScratchDir.create("audit-live-stop-broken");
    defer root.remove();
    {
        var server = try start(root.path(), &.{});
        defer server.deinit();
        try write(&server);
        var client = try login(&server);
        defer client.deinit();
        for (try graphDirs(a, root.path())) |d| try healthy.put(a, d, {});
        for ([_][]const u8{ "CREATE GRAPH brk_a", "CREATE GRAPH brk_b", "USE GRAPH brk_a", "CREATE (:B {i: 1})", "USE GRAPH brk_b", "CREATE (:B {i: 1})" }) |q| _ = try ask(&client, q);
        const s = try stop(&server);
        defer gpa.free(s.log);
        try testing.expect(s.has("[shutdown] data flush complete"));
    }
    // The two graphs made last lose their manifest.
    var broken: usize = 0;
    for (try graphDirs(a, root.path())) |d| {
        if (healthy.contains(d)) continue;
        try cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ root.path(), d, "shard_manifest.json" }), .data = "not a manifest" });
        broken += 1;
    }
    try testing.expectEqual(@as(usize, 2), broken);

    var server = try start(root.path(), &.{});
    defer server.deinit();
    try write(&server);
    const s = try stop(&server);
    defer gpa.free(s.log);
    errdefer std.debug.print("exit code {d}\n{s}\n", .{ s.code, s.log[s.log.len -| 3000..] });
    try testing.expect(!s.has("[shutdown] data flush complete"));
    try testing.expect(s.has("[shutdown] graph 'brk_a' was not checkpointed"));
    try testing.expect(s.has("[shutdown] graph 'brk_b' was not checkpointed"));
    try testing.expect(s.has("[shutdown] data flush done except for the 2 graph(s)"));
    try testing.expect(!s.has("[shutdown] ERROR"));
    try testing.expectEqual(@as(u8, 0), s.code);
}
