// SONNY-6456 item 4: SIGTERM stalled for seconds before the final flush.
//
// The persistence loop (src/graph_store.zig `persistenceLoop`) and the final
// flush in `stopPersistenceThread` took the default graph's READ lock
// (`acquireGraphReadLockTagged(DEFAULT_GRAPH_NAME, .misc)`) around the WAL
// checkpoint hook. That hook (`wal.checkpointHook` -> `saveToFileEx(true)` ->
// `checkpointAllLight` -> `checkpointOneGraph`) takes each graph's EXCLUSIVE
// lock, so for the default graph it waited on the read lock its own thread
// held until its 5 s deadline ran out and then skipped the graph: "bounded
// checkpoint skipped: rwlock busy past deadline graph=default
// rwlock_state=4294967296" (one reader) on every persistence tick, so the
// default graph's periodic light checkpoint never landed. At SIGTERM,
// `stopPersistenceThread` waited for the tick in progress to run out its
// deadline and then ran into the same wait again in its final flush: ~8.6 s
// before the clean-shutdown flush began on an idle server.
//
// The test starts an idle single-node server whose default graph holds a node
// (so the graph has an engine to checkpoint) with a 1 s persistence interval,
// and an idle cluster node (two configured peers that are down), sends each
// SIGTERM, and asserts the persistence thread stops within 3 s, the process
// exits within 10 s, and no light checkpoint of the default graph was skipped.
//
// CANARY: REQ=REQ-SONNY-6456-SHUTDOWN-PERSISTENCE-STOP; FEATURE="Persistence"; ASPECT=PersistenceStopIsPrompt; STATUS=TESTED; TEST=tests/test_sonny6456_shutdown_persistence_stop.zig; OWNER=storage; UPDATED=2026-11-13

const std = @import("std");
const builtin = @import("builtin");
const geode_test_bin = @import("geode_test_bin");
const test_ports = @import("test_ports.zig");

const BINARY_PATH = geode_test_bin.geode_exe;
const ADMIN_PASSWORD = "Sonny Shutdown Persistence Passphrase";
/// Loopback addresses no other cluster test uses.
const CLUSTER_IP = "127.0.0.71";
const STARTUP_DEADLINE_MS: i64 = 60_000;
/// Bound on "[shutdown] persistence thread stopped (<n>ms, of it <m>ms to end
/// a write to the disk)" without the <m> ms: the thread ends at its next step,
/// and how long the step it is in takes is the disk's (one fsync took 24 s on
/// a loaded host).
const PERSISTENCE_STOP_BOUND_MS: i64 = 3_000;
/// Bound on SIGTERM to process exit for an idle server (the clean-shutdown
/// full checkpoint and the teardown are included; both are sub-second idle).
const EXIT_BOUND_MS: i64 = 10_000;
/// SONNY-6928: the whole SIGTERM-to-exit, disk time included, never exceeds
/// the 45 s the test waits for the process.
const EXIT_CEILING_MS: i64 = 45_000;
const STOPPED_PREFIX = "[shutdown] persistence thread stopped (";
const STOPPED_STEP_INFIX = "ms, of it ";
const SKIP_MARKER = "bounded checkpoint skipped";

fn posixGetenv(name: [*:0]const u8) ?[:0]const u8 {
    return if (std.c.getenv(name)) |p| std.mem.span(p) else null;
}

fn nowMillis() i64 {
    var ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 0 };
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn sleepMs(ms: u64) void {
    std.Io.Threaded.global_single_threaded.io().sleep(.fromNanoseconds(ms * std.time.ns_per_ms), .awake) catch {};
}

fn setNonBlocking(file: std.Io.File) !void {
    const fd = file.handle;
    const flags = std.os.linux.fcntl(fd, std.posix.F.GETFL, 0);
    if (@as(isize, @bitCast(flags)) < 0) return error.FcntlGetFailed;
    const new_flags = flags | @as(u32, @bitCast(std.posix.O{ .NONBLOCK = true }));
    const rc = std.os.linux.fcntl(fd, std.posix.F.SETFL, new_flags);
    if (@as(isize, @bitCast(rc)) < 0) return error.FcntlSetFailed;
}

/// Non-blocking reap; true once `pid` is collected.
fn tryReap(pid: i32, flags: u32) bool {
    var status: u32 = undefined;
    const rc = std.os.linux.waitpid(pid, &status, flags);
    return @as(isize, @bitCast(rc)) > 0;
}

const Server = struct {
    child: std.process.Child,
    out: std.ArrayList(u8) = .empty,

    fn drain(self: *Server, gpa: std.mem.Allocator, io: std.Io) void {
        var tmp: [8192]u8 = undefined;
        for ([_]?std.Io.File{ self.child.stdout, self.child.stderr }) |maybe| {
            const file = maybe orelse continue;
            while (true) {
                const n = file.readStreaming(io, &.{&tmp}) catch break;
                if (n == 0) break;
                self.out.appendSlice(gpa, tmp[0..n]) catch break;
            }
        }
    }

    /// SIGKILL and reap if still running; close the pipes.
    fn deinit(self: *Server, gpa: std.mem.Allocator, io: std.Io) void {
        if (self.child.id) |pid| {
            std.posix.kill(pid, std.posix.SIG.KILL) catch {};
            _ = tryReap(pid, 0);
            self.child.id = null;
        }
        if (self.child.stdout) |f| f.close(io);
        if (self.child.stderr) |f| f.close(io);
        self.child.stdout = null;
        self.child.stderr = null;
        self.out.deinit(gpa);
    }
};

fn spawnServer(aa: std.mem.Allocator, io: std.Io, args: []const []const u8, cluster_env: bool, cluster_port: []const u8, peers: []const u8, step_ms: ?[]const u8) !Server {
    const env = try aa.create(std.process.Environ.Map);
    env.* = std.process.Environ.Map.init(aa);
    try env.put("GEODE_AUTH_HMAC_KEY", "6456" ** 16);
    try env.put("GEODE_ADMIN_PASSWORD", ADMIN_PASSWORD);
    try env.put("GEODE_LSP_PORT", "0");
    if (step_ms) |ms| try env.put("GEODE_TEST_CHECKPOINT_STEP_MS", ms);
    if (cluster_env) {
        try env.put("GEODE_CLUSTER_TOKEN", "sonny6456-shutdown-token");
        try env.put("GEODE_NODE_ID", "1");
        try env.put("GEODE_PEERS", peers);
        try env.put("GEODE_CLUSTER_PORT", cluster_port);
        try env.put("GEODE_CLUSTER_LISTEN_ADDRESS", CLUSTER_IP);
    }
    if (posixGetenv("PATH")) |p| try env.put("PATH", p);
    if (posixGetenv("HOME")) |p| try env.put("HOME", p);
    if (posixGetenv("LD_LIBRARY_PATH")) |p| try env.put("LD_LIBRARY_PATH", p);
    const child = std.process.spawn(io, .{ .argv = args, .environ_map = env, .stdout = .pipe, .stderr = .pipe }) catch return error.SkipZigTest;
    try setNonBlocking(child.stdout.?);
    try setNonBlocking(child.stderr.?);
    return .{ .child = child };
}

fn waitForLine(server: *Server, gpa: std.mem.Allocator, io: std.Io, needle: []const u8, deadline_ms: i64) bool {
    const deadline = nowMillis() + deadline_ms;
    while (nowMillis() < deadline) {
        server.drain(gpa, io);
        if (std.mem.indexOf(u8, server.out.items, needle) != null) return true;
        sleepMs(100);
    }
    return false;
}

/// The QUIC port from the server's JSON transport banner (`"port":<n>`).
fn boundPort(log: []const u8) ?u16 {
    const key = "\"port\":";
    const at = std.mem.indexOf(u8, log, key) orelse return null;
    var end = at + key.len;
    while (end < log.len and std.ascii.isDigit(log[end])) end += 1;
    return std.fmt.parseInt(u16, log[at + key.len .. end], 10) catch null;
}

fn runQuery(aa: std.mem.Allocator, port: u16, gql: []const u8) !void {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const server = try std.fmt.allocPrint(aa, "127.0.0.1:{d}", .{port});
    // SONNY-6782: a release build refuses --insecure-tls-skip-verify without GEODE_ALLOW_INSECURE_TLS=1.
    var env = try std.testing.environ.createMap(aa);
    try env.put("GEODE_ALLOW_INSECURE_TLS", "1");
    const result = try std.process.run(aa, threaded.io(), .{ .environ_map = &env, .argv = &.{
        BINARY_PATH,                  "query", "--server", server,
        "--insecure-tls-skip-verify", "-U",    "geode",    "-P",
        ADMIN_PASSWORD,               gql,
    } });
    if (result.term != .exited or result.term.exited != 0 or std.mem.indexOf(u8, result.stdout, "\"status_class\":\"00000\"") == null) {
        std.debug.print("query failed: {s}\nstdout:\n{s}\nstderr:\n{s}\n", .{ gql, result.stdout, result.stderr });
        return error.QueryFailed;
    }
}

/// `persistence_step_ms`: how much of the stop was the write in progress.
const Outcome = struct { exit_ms: ?i64, persistence_stop_ms: ?i64, persistence_step_ms: ?i64 };

/// The number in "<prefix><n>ms" in `log`, if present.
fn loggedMs(log: []const u8, prefix: []const u8) ?i64 {
    const at = std.mem.indexOf(u8, log, prefix) orelse return null;
    const start = at + prefix.len;
    var end = start;
    while (end < log.len and std.ascii.isDigit(log[end])) end += 1;
    return std.fmt.parseInt(i64, log[start..end], 10) catch null;
}

/// SONNY-6928: whether SIGTERM-to-exit is within bound. The clean-shutdown
/// flush and the store close are disk work whose length is the host's (5.6 s
/// and 2.8 s on a loaded CI runner, single milliseconds locally), so they are
/// taken out by the durations the server reports for them; the rest, where
/// the SONNY-6456 stall was, stays within EXIT_BOUND_MS, and the whole exit
/// within EXIT_CEILING_MS.
fn exitWithinBound(exit_ms: ?i64, log: []const u8) bool {
    const ms = exit_ms orelse return false;
    if (ms > EXIT_CEILING_MS) return false;
    const stopped = log[std.mem.indexOf(u8, log, STOPPED_PREFIX) orelse log.len ..];
    const disk_ms = (loggedMs(stopped, STOPPED_STEP_INFIX) orelse 0) +
        (loggedMs(log, "[shutdown] data flush complete (") orelse 0) +
        (loggedMs(log, "[shutdown] store closed (") orelse 0);
    return ms - disk_ms <= EXIT_BOUND_MS;
}

// The cluster node's shutdown in main pipeline 3099884629, test-zig-release-
// safe [18]: 10683 ms to exit, of it 5621 ms flushing and 2800 ms closing the
// store on a loaded runner's disk; the persistence thread stopped in 0 ms.
const ci_cluster_log =
    \\[shutdown] signal received, flushing data and stopping...
    \\[shutdown] draining 0 connections (timeout 30000ms, GEODE_SHUTDOWN_DRAIN_TIMEOUT_MS)
    \\[shutdown] connection drain complete (0ms)
    \\[shutdown] persistence thread stopped (0ms)
    \\[shutdown] cluster transport stopped (633ms)
    \\[shutdown] data flush complete (5621ms, checkpoint runs since the signal: 1)
    \\[shutdown] store closed (2800ms)
    \\[shutdown] teardown complete (10625ms after the signal)
;

test "SONNY-6928: a slow disk under the clean-shutdown flush does not fail the exit bound" {
    try std.testing.expect(exitWithinBound(10683, ci_cluster_log));
}

test "SONNY-6928: a stall outside the flush still fails the exit bound" {
    // The SONNY-6456 shape: seconds lost before the flush begins, the flush
    // itself quick.
    const stalled =
        \\[shutdown] signal received, flushing data and stopping...
        \\[shutdown] persistence thread stopped (0ms)
        \\[shutdown] data flush complete (7ms, checkpoint runs since the signal: 1)
        \\[shutdown] store closed (3ms)
    ;
    try std.testing.expect(!exitWithinBound(11_500, stalled));
    try std.testing.expect(!exitWithinBound(null, stalled));
}

/// SIGTERM the server and collect it; returns the exit time and the logged
/// persistence-stop time.
fn sigtermAndMeasure(server: *Server, gpa: std.mem.Allocator, io: std.Io) !Outcome {
    const pid = server.child.id.?;
    const t0 = nowMillis();
    try std.posix.kill(pid, std.posix.SIG.TERM);
    var exit_ms: ?i64 = null;
    while (nowMillis() - t0 < 45_000) {
        server.drain(gpa, io);
        if (tryReap(pid, std.os.linux.W.NOHANG)) {
            server.child.id = null;
            exit_ms = nowMillis() - t0;
            break;
        }
        sleepMs(20);
    }
    server.drain(gpa, io);
    const log = server.out.items;
    const stopped = log[std.mem.indexOf(u8, log, STOPPED_PREFIX) orelse log.len ..];
    return .{ .exit_ms = exit_ms, .persistence_stop_ms = loggedMs(log, STOPPED_PREFIX), .persistence_step_ms = loggedMs(stopped, STOPPED_STEP_INFIX) };
}

fn check(name: []const u8, outcome: Outcome, log: []const u8) bool {
    var ok = true;
    std.debug.print("{s}: SIGTERM to exit {?d} ms, persistence thread stop {?d} ms, of it {?d} ms in a write\n", .{ name, outcome.exit_ms, outcome.persistence_stop_ms, outcome.persistence_step_ms });
    if (outcome.persistence_stop_ms == null or outcome.persistence_step_ms == null or outcome.persistence_stop_ms.? - outcome.persistence_step_ms.? > PERSISTENCE_STOP_BOUND_MS) {
        std.debug.print("{s}: persistence thread stop missing or over {d} ms outside the write in progress\n", .{ name, PERSISTENCE_STOP_BOUND_MS });
        ok = false;
    }
    if (!exitWithinBound(outcome.exit_ms, log)) {
        std.debug.print("{s}: exit missing or over {d} ms outside the reported flush and store close (or over {d} ms in all)\n", .{ name, EXIT_BOUND_MS, EXIT_CEILING_MS });
        ok = false;
    }
    if (std.mem.indexOf(u8, log, SKIP_MARKER) != null) {
        std.debug.print("{s}: a light checkpoint was skipped (\"{s}\")\n", .{ name, SKIP_MARKER });
        ok = false;
    }
    if (!ok) {
        const from = std.mem.indexOf(u8, log, "[shutdown] signal") orelse 0;
        var it = std.mem.splitScalar(u8, log, '\n');
        while (it.next()) |line| {
            if (std.mem.indexOf(u8, line, SKIP_MARKER) != null) std.debug.print("  {s}\n", .{line});
        }
        std.debug.print("{s} log after SIGTERM:\n{s}\n", .{ name, log[from..] });
    }
    return ok;
}

test "SONNY-6456: SIGTERM stops the persistence thread promptly on an idle single-node server with a default graph" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    std.Io.Dir.cwd().access(io, BINARY_PATH, .{}) catch return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", aa);
    const data_dir = try std.fmt.allocPrint(aa, "{s}/data", .{dir});
    try std.Io.Dir.cwd().createDirPath(io, data_dir);

    const args = [_][]const u8{
        BINARY_PATH,          "serve",  "--listen",     "127.0.0.1:0",
        "--data-dir",         data_dir, "--log-level",  "info",
        "--persist-interval", "1000",   "--lsp-port=0",
    };
    var server = try spawnServer(aa, io, &args, false, "", "", null);
    defer server.deinit(gpa, io);
    if (!waitForLine(&server, gpa, io, "[startup] server ready", STARTUP_DEADLINE_MS)) {
        std.debug.print("server never became ready:\n{s}\n", .{server.out.items});
        return error.ServerNotReady;
    }
    const port = boundPort(server.out.items) orelse return error.NoBoundPort;
    // A node in the default graph gives it a storage engine to checkpoint.
    try runQuery(aa, port, "CREATE (:Sonny6456 {x: 1})");
    // Several persistence ticks, so SIGTERM lands while one is running.
    var settle: usize = 0;
    while (settle < 70) : (settle += 1) {
        server.drain(gpa, io);
        sleepMs(100);
    }

    const outcome = try sigtermAndMeasure(&server, gpa, io);
    if (!check("single-node", outcome, server.out.items)) return error.SlowPersistenceStop;
}

test "SONNY-6456: SIGTERM stops the persistence thread promptly on an idle cluster node" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (posixGetenv("GEODE_SKIP_SUBPROC_CLUSTER") != null) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    std.Io.Dir.cwd().access(io, BINARY_PATH, .{}) catch return error.SkipZigTest;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", aa);
    const data_dir = try std.fmt.allocPrint(aa, "{s}/data", .{dir});
    try std.Io.Dir.cwd().createDirPath(io, data_dir);

    const cport_num = try test_ports.freeUdpPort();
    const cport = try std.fmt.allocPrint(aa, "{d}", .{cport_num});
    // Nodes 2 and 3 are configured but down: node 1 stays idle.
    const peers = try std.fmt.allocPrint(aa, "{s}:{d},127.0.0.72:{d},127.0.0.73:{d}", .{ CLUSTER_IP, cport_num, cport_num, cport_num });
    const listen = try std.fmt.allocPrint(aa, "{s}:0", .{CLUSTER_IP});
    const args = [_][]const u8{
        BINARY_PATH,          "serve",  "--listen",     listen,
        "--cluster-port",     cport,    "--peers",      peers,
        "--data-dir",         data_dir, "--log-level",  "info",
        "--persist-interval", "1000",   "--lsp-port=0",
    };
    var server = try spawnServer(aa, io, &args, true, cport, peers, null);
    defer server.deinit(gpa, io);
    if (!waitForLine(&server, gpa, io, "[startup] server ready", STARTUP_DEADLINE_MS)) {
        std.debug.print("cluster node never became ready:\n{s}\n", .{server.out.items});
        return error.ServerNotReady;
    }
    var settle: usize = 0;
    while (settle < 70) : (settle += 1) {
        server.drain(gpa, io);
        sleepMs(100);
    }

    const outcome = try sigtermAndMeasure(&server, gpa, io);
    if (!check("cluster node", outcome, server.out.items)) return error.SlowPersistenceStop;
}

// CANARY: REQ=REQ-AUDIT-STOP-LIGHT-CHECKPOINT; FEATURE="Shutdown"; ASPECT=LightCheckpointEndsAtItsNextStep; STATUS=TESTED; TEST=tests/test_sonny6456_shutdown_persistence_stop.zig; OWNER=storage; UPDATED=2026-12-24
// A checkpoint on a slow disk wrote all 16 shards, with a pause as long as
// each write after it, before the thread stopped: 5.5 s on a loaded host.
test "audit 2026-12-22: a stop ends a slow checkpoint after the write in progress" {
    if (builtin.os.tag != .linux or builtin.mode != .Debug) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", aa);
    const data_dir = try std.fmt.allocPrint(aa, "{s}/data", .{dir});
    try std.Io.Dir.cwd().createDirPath(io, data_dir);
    const args = [_][]const u8{
        BINARY_PATH,          "serve",  "--listen",     "127.0.0.1:0",
        "--data-dir",         data_dir, "--log-level",  "info",
        "--persist-interval", "1000",   "--lsp-port=0",
    };
    const step_ms = 1000;
    var server = try spawnServer(aa, io, &args, false, "", "", std.fmt.comptimePrint("{d}", .{step_ms}));
    defer server.deinit(gpa, io);
    if (!waitForLine(&server, gpa, io, "[startup] server ready", STARTUP_DEADLINE_MS)) return error.ServerNotReady;
    const port = boundPort(server.out.items) orelse return error.NoBoundPort;
    try runQuery(aa, port, "CREATE (:Sonny6456 {x: 1})");
    const mark = "a slow step of a light checkpoint";
    if (!waitForLine(&server, gpa, io, mark, 30_000)) return error.NoCheckpoint;
    server.drain(gpa, io);
    // At the start of a step: 15 or fewer follow.
    const before = std.mem.count(u8, server.out.items, mark);
    while (std.mem.count(u8, server.out.items, mark) == before) {
        server.drain(gpa, io);
        sleepMs(10);
    }

    const outcome = try sigtermAndMeasure(&server, gpa, io);
    const log = server.out.items;
    if (!check("slow checkpoint", outcome, log)) return error.SlowPersistenceStop;
    const signal = std.mem.indexOf(u8, log, "[shutdown] signal received") orelse return error.NoSignalLine;
    const after = std.mem.count(u8, log[signal..], mark);
    std.debug.print("slow checkpoint: {d} step(s) begun after the signal\n", .{after});
    // The connection drain before it takes a moment, in which one can begin.
    try std.testing.expect(after <= 2);
    try std.testing.expect(outcome.persistence_stop_ms.? < 3 * step_ms);
}
