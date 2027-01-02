// CANARY: REQ=REQ-AUDIT-CKPT-STALL; FEATURE="StorageEngine"; ASPECT=LightCheckpointLetsWritersIn; STATUS=TESTED; TEST=tests/test_audit_checkpoint_stall.zig; OWNER=storage; UPDATED=2026-12-23
//
// The periodic light checkpoint held the graph's exclusive lock while it
// flushed and synced all 16 shards, so every writer waited for all of it
// (1.7 to 4.7 s with 32 writers).
//
// Contract: writers get in between two shards, so no write waits for most of
// the checkpoint, and what was acknowledged while checkpoints run survives
// SIGKILL, with and without TDE.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const testing = std.testing;
const geode = @import("geode");
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const disk_store_dir = @import("disk_store_dir.zig");

const graph_store = geode.graph_store;
const execution = geode.execution;
const query_arena = geode.query_arena;

const a = testing.allocator;
const G = "gckpt";

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn sleepMs(ms: i64) void {
    io().sleep(.fromMilliseconds(ms), .awake) catch {};
}

fn nowNs() u64 {
    return @intCast(std.Io.Clock.Timestamp.now(io(), .awake).raw.nanoseconds);
}

fn runQuery(session: *execution.SessionState, q: []const u8) !void {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const prev_scratch = query_arena.pushScratchAllocator(scratch.allocator());
    defer query_arena.popScratchAllocator(prev_scratch);
    var parsed = try geode.parseGql(q, a);
    defer parsed.deinit();
    const catalog = try execution.ensureCatalogInstance(a);
    var result = try execution.executeProgramWithContext(a, &parsed.program, .{ .catalog = catalog, .session_state = session });
    result.deinit(a);
}

/// Creates nodes under the graph's write lock, as the server's general write
/// path does, and keeps its longest wait for that lock.
const LockWriter = struct {
    stop: *std.atomic.Value(bool),
    writes: *std.atomic.Value(u64),
    /// Under the lock: when the last write of any writer got it, and the
    /// longest time in which none did.
    last_ns: *u64,
    gap_ns: *u64,
    longest_ns: u64 = 0,
    err: ?anyerror = null,

    fn run(self: *LockWriter) void {
        self.loop() catch |err| {
            self.err = err;
        };
    }

    fn loop(self: *LockWriter) !void {
        const adapter = graph_store.getGlobalAdapter() orelse return error.NoAdapter;
        const store = graph_store.getCurrentGlobalStore() orelse return error.NoStore;
        while (!self.stop.load(.acquire)) {
            const t0 = nowNs();
            const mg = try adapter.acquireGraphWriteLock(G);
            self.longest_ns = @max(self.longest_ns, nowNs() - t0);
            const got = nowNs();
            self.gap_ns.* = @max(self.gap_ns.*, got - self.last_ns.*);
            self.last_ns.* = got;
            const r = store.createNodeWithGraph(&.{"W"}, G);
            adapter.releaseGraphWriteLock(mg);
            _ = try r;
            _ = self.writes.fetchAdd(1, .monotonic);
        }
    }
};

test "CKPT-STALL: a light checkpoint lets writers in between two shards" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_dir = try tmp.dir.realPathFileAlloc(io(), ".", a);
    defer a.free(data_dir);
    defer graph_store.setDataDirOverride(a, null);
    const store = try graph_store.initGlobalStore(a, data_dir);
    defer graph_store.deinitGlobalStore();
    defer execution.cleanupCatalogInstance();
    var session = execution.SessionState.init(a);
    defer session.deinit();
    try store.createGraph(G);
    const adapter = graph_store.getGlobalAdapter() orelse return error.NoAdapter;

    var best: u64 = 100;
    // On a busy disk one shard can take most of a checkpoint's time; a
    // checkpoint that stops the writers for all of it stays near 100 %.
    for (0..6) |round| {
        for (0..6) |_| {
            try runQuery(&session, "USE GRAPH " ++ G ++ "; FOR i IN range(1, 4000) CREATE (:A {k: i, s: '" ++ "x" ** 200 ++ "'})");
        }
        var stop: std.atomic.Value(bool) = .init(false);
        var writes: std.atomic.Value(u64) = .init(0);
        var last_ns = nowNs();
        var gap_ns: u64 = 0;
        var writers: [4]LockWriter = undefined;
        var threads: [4]std.Thread = undefined;
        for (&writers, &threads) |*w, *t| {
            w.* = .{ .stop = &stop, .writes = &writes, .last_ns = &last_ns, .gap_ns = &gap_ns };
            t.* = try std.Thread.spawn(.{}, LockWriter.run, .{w});
        }
        sleepMs(200);
        const before = writes.load(.monotonic);
        const t0 = nowNs();
        const r = adapter.checkpointAllLight();
        const total_ns = nowNs() - t0;
        const during = writes.load(.monotonic) - before;
        stop.store(true, .release);
        for (&threads) |*t| t.join();
        try r;
        var longest: u64 = 0;
        for (&writers) |*w| {
            if (w.err) |err| return err;
            longest = @max(longest, w.longest_ns);
        }
        const percent = longest * 100 / total_ns;
        std.debug.print("CKPT-STALL round {d}: checkpoint {d} ms, longest wait of a writer {d} ms ({d} %), of all of them {d} ms, {d} writes meanwhile\n", .{ round, total_ns / std.time.ns_per_ms, longest / std.time.ns_per_ms, percent, gap_ns / std.time.ns_per_ms, during });
        best = @min(best, percent);
        if (best < 50) break;
    }
    try testing.expect(best < 50);
}

/// Inserts nodes the way the bulk fast paths do, which count their writes for
/// the checkpoint cadence.
const BulkWriter = struct {
    stop: *std.atomic.Value(bool),
    writes: *std.atomic.Value(u64),
    err: ?anyerror = null,

    fn run(self: *BulkWriter) void {
        self.loop() catch |err| {
            self.err = err;
        };
    }

    fn loop(self: *BulkWriter) !void {
        const adapter = graph_store.getGlobalAdapter() orelse return error.NoAdapter;
        const store = graph_store.getCurrentGlobalStore() orelse return error.NoStore;
        while (!self.stop.load(.acquire)) {
            _ = try adapter.bulkInsertNodeWithReservedId(G, store.reserveNodeId(), &.{"B"}, &.{});
            _ = self.writes.fetchAdd(1, .monotonic);
        }
    }
};

test "CKPT-STALL: writes made between two shards of a checkpoint stay counted for the next" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_dir = try tmp.dir.realPathFileAlloc(io(), ".", a);
    defer a.free(data_dir);
    defer graph_store.setDataDirOverride(a, null);
    const store = try graph_store.initGlobalStore(a, data_dir);
    defer graph_store.deinitGlobalStore();
    defer execution.cleanupCatalogInstance();
    var session = execution.SessionState.init(a);
    defer session.deinit();
    try store.createGraph(G);
    const adapter = graph_store.getGlobalAdapter() orelse return error.NoAdapter;
    try runQuery(&session, "USE GRAPH " ++ G ++ "; FOR i IN range(1, 4000) CREATE (:A {k: i, s: '" ++ "x" ** 200 ++ "'})");

    var stop: std.atomic.Value(bool) = .init(false);
    var writes: std.atomic.Value(u64) = .init(0);
    var writers: [4]BulkWriter = undefined;
    var threads: [4]std.Thread = undefined;
    for (&writers, &threads) |*w, *t| {
        w.* = .{ .stop = &stop, .writes = &writes };
        t.* = try std.Thread.spawn(.{}, BulkWriter.run, .{w});
    }
    sleepMs(200);
    var meanwhile: u64 = 0;
    var uncounted: u64 = 0;
    var result: anyerror!void = {};
    for (0..5) |_| {
        const before = writes.load(.acquire);
        result = adapter.checkpointAllLight();
        result catch break;
        const during = writes.load(.acquire) - before;
        const left = adapter.pendingBulkOps();
        // A writer counts its write just after the adapter did: up to one
        // each of `during` was there when the checkpoint began.
        uncounted = @max(uncounted, during -| writers.len -| left);
        meanwhile += during;
    }
    stop.store(true, .release);
    for (&threads) |*t| t.join();
    try result;
    for (&writers) |*w| if (w.err) |err| return err;
    std.debug.print("CKPT-STALL: {d} writes during 5 checkpoints, at most {d} of one not counted\n", .{ meanwhile, uncounted });
    try testing.expect(meanwhile > writers.len * 5);
    try testing.expectEqual(@as(u64, 0), uncounted);
    // With no writer left, a checkpoint covers them all.
    try adapter.checkpointAllLight();
    try testing.expectEqual(@as(u64, 0), adapter.pendingBulkOps());
}

const Client = struct {
    addr: []const u8,
    id: usize,
    acked: u64 = 0,
    /// The error code of an answer; null while there was none.
    refused: ?[5]u8 = null,

    fn run(self: *Client) void {
        // Ends with the first error: the server is killed under it.
        self.loop() catch {};
    }

    fn loop(self: *Client) !void {
        var c = try connect(self.addr);
        defer c.deinit();
        while (true) {
            var buf: [96]u8 = undefined;
            const q = try std.fmt.bufPrint(&buf, "CREATE (:C {{w: {d}, i: {d}}})-[:R]->(:D)", .{ self.id, self.acked });
            var r = try c.executeAndCollect(a, q, util.emptyParams(), 1000);
            defer r.deinit(a);
            if (r.error_code) |code| {
                var c5: [5]u8 = @splat(' ');
                @memcpy(c5[0..@min(5, code.len)], code[0..@min(5, code.len)]);
                self.refused = c5;
                return error.QueryFailed;
            }
            @atomicStore(u64, &self.acked, self.acked + 1, .monotonic);
        }
    }
};

fn connect(addr: []const u8) !util.QuicProtoClient {
    var c = try util.QuicProtoClient.connect(a, addr);
    errdefer c.deinit();
    var h = try c.hello(a, util.defaultUsername(), util.defaultPassword());
    defer h.deinit(a);
    if (!h.success) return error.HelloFailed;
    return c;
}

fn intOf(c: *util.QuicProtoClient, query: []const u8) !u64 {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 1000);
    defer r.deinit(a);
    if (r.error_code) |code| {
        std.debug.print("{s}: {s}\n", .{ query, code });
        return error.QueryFailed;
    }
    if (r.rows.len != 1) return error.UnexpectedRows;
    return switch (r.rows[0][0]) {
        .int => |v| @intCast(v),
        else => error.UnexpectedValue,
    };
}

/// Writers with a checkpoint every second, SIGKILL, restart: every
/// acknowledged pair is there with its relationship, nothing is there twice
/// and at most one unacknowledged write of each client is.
fn killed(comptime writers: usize, tde: bool, runs: []const i64) !void {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var buf: [96]u8 = undefined;
    var tag: [32]u8 = undefined;
    const dir = try disk_store_dir.make(&buf, "geode-audit-ckpt", try std.fmt.bufPrint(&tag, "{d}-{s}", .{ writers, if (tde) "tde" else "plain" }));
    defer disk_store_dir.remove(dir);
    const env: []const []const u8 = if (tde) &.{"GEODE_TDE_KEY=" ++ "5a" ** 32} else &.{};

    var acked: [writers]u64 = @splat(0);
    for (runs) |run_ms| {
        const addr = try util.formatAddr(a, try util.getRandomPort());
        defer a.free(addr);
        var h = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", dir, "--persist-interval", "1000" }, env);
        defer h.deinit();
        util.waitForServerReady(a, addr, 60_000) catch |err| {
            h.reportStartupFailure(err);
            return err;
        };
        var clients: [writers]Client = undefined;
        for (&clients, 0..) |*cl, i| {
            cl.* = .{ .addr = addr, .id = i };
            var c = try connect(addr);
            defer c.deinit();
            var qb: [160]u8 = undefined;
            const n = try intOf(&c, try std.fmt.bufPrint(&qb, "MATCH (c:C {{w: {d}}})-[:R]->(:D) RETURN count(c) AS n", .{i}));
            const distinct = try intOf(&c, try std.fmt.bufPrint(&qb, "MATCH (c:C {{w: {d}}}) RETURN count(DISTINCT c.i) AS n", .{i}));
            const top = if (n == 0) 0 else try intOf(&c, try std.fmt.bufPrint(&qb, "MATCH (c:C {{w: {d}}}) RETURN max(c.i) + 1 AS n", .{i}));
            if (n != distinct or n != top or n < acked[i] or n > acked[i] + 1) {
                std.debug.print("CKPT-STALL tde={}: client {d}: {d} pairs, {d} distinct, highest {d}, acknowledged {d}\n", .{ tde, i, n, distinct, top, acked[i] });
                return error.AcknowledgedDataDiffers;
            }
            cl.acked = n;
        }
        if (run_ms == 0) break;
        var threads: [clients.len]std.Thread = undefined;
        for (&clients, &threads) |*cl, *t| t.* = try std.Thread.spawn(.{}, Client.run, .{cl});
        sleepMs(run_ms);
        // A busy disk can keep the first write waiting longer than that.
        for (0..600) |_| {
            var any = false;
            for (&clients) |*cl| any = any or @atomicLoad(u64, &cl.acked, .monotonic) > 0;
            if (any) break;
            sleepMs(100);
        }
        try std.posix.kill(h.child.id orelse return error.NoServerPid, .KILL);
        for (&threads) |*t| t.join();
        var sum: u64 = 0;
        for (&clients, &acked) |*cl, *n| {
            n.* = cl.acked;
            sum += cl.acked;
        }
        std.debug.print("CKPT-STALL tde={}: killed after {d} ms, {d} writes acknowledged so far\n", .{ tde, run_ms, sum });
        try testing.expect(sum > 0);
        // The kill ends a client, never an answer.
        for (&clients) |*cl| if (cl.refused) |code| {
            std.debug.print("client {d}: {s}\n", .{ cl.id, code });
            return error.WriteRefused;
        };
    }
}

test "CKPT-STALL: acknowledged writes survive SIGKILL while light checkpoints run" {
    try killed(6, false, &.{ 2300, 3700, 0 });
}

test "CKPT-STALL: acknowledged writes survive SIGKILL while light checkpoints run, with TDE" {
    try killed(6, true, &.{ 2300, 3700, 0 });
}

test "CKPT-STALL: 32 writers are all served while light checkpoints run, and survive SIGKILL" {
    try killed(32, false, &.{ 10_000, 0 });
}
