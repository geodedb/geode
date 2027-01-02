// GAP-0959, second review: what a long read costs the others.
//
// A long materialized read and one write used to hold up every new read of
// the graph until the long read ended, with no limit on any of the waits; and
// a read of any graph held the store lock, so that the periodic check of the
// auth HMAC chain skipped its rounds and a Raft restore stopped every graph.
//
// Times are compared with the length of the long read, never with a constant.
//
// CANARY: REQ=REQ-GAP-0959-READ-WAITS; FEATURE="StatementIsolation"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_read_holds.zig; OWNER=engine; UPDATED=2026-12-22

const std = @import("std");
const geode_test_bin = @import("geode_test_bin");
const testing = std.testing;
const geode = @import("geode");
const auth_graph_manager_mod = @import("auth_graph_manager");
const util = @import("proto_test_util.zig");
const harness = @import("node_scan_stream_harness.zig");
const protobuf = @import("protobuf");
const schema = @import("schema");
const wire = geode.grpc_query_transport;

const graph_store = geode.graph_store;
const read_budget = geode.read_budget;
const read_regime = geode.read_regime;

const A = std.heap.smp_allocator;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn nap(ms: u64) void {
    io().sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
}

fn nowMs() u64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io()).nanoseconds, std.time.ns_per_ms));
}

const Transport = enum { quic, grpc };

const Server = struct {
    handle: util.ServerHandle,
    quic_addr: []const u8,
    grpc_addr: []const u8,

    fn start(aa: std.mem.Allocator, data_dir: []const u8, args: []const []const u8, env: []const []const u8) !Server {
        const quic_addr = try util.formatAddr(aa, try util.getRandomPort());
        const grpc_addr = try util.formatAddr(aa, try util.getRandomTcpPort());
        var handle = try util.spawnServer(A, try std.mem.concat(aa, []const u8, &.{ &.{ geode_test_bin.geode_exe, "serve", "--listen", quic_addr, "--listen-grpc", grpc_addr, "--data-dir", data_dir }, args }), try std.mem.concat(aa, []const u8, &.{ util.TestEnv.grpcPlaintext(), env }));
        errdefer handle.deinit();
        try util.waitForServerReady(A, quic_addr, 180_000);
        return .{ .handle = handle, .quic_addr = quic_addr, .grpc_addr = grpc_addr };
    }
};

/// The gRPC test client runs one Execute per connection; its session outlives
/// the connection.
const Client = union(Transport) {
    quic: util.QuicProtoClient,
    grpc: struct { addr: []const u8, session_id: []u8 },

    fn connect(server: *const Server, t: Transport) !Client {
        switch (t) {
            .quic => {
                var c = try util.QuicProtoClient.connect(A, server.quic_addr);
                errdefer c.deinit();
                var hello = try c.hello(A, util.defaultUsername(), util.defaultPassword());
                defer hello.deinit(A);
                if (!hello.success) return error.HelloFailed;
                return .{ .quic = c };
            },
            .grpc => {
                var c = try util.GrpcProtoClient.connect(A, server.grpc_addr);
                defer c.deinit();
                var hello = try c.hello(A, util.defaultUsername(), util.defaultPassword());
                defer hello.deinit(A);
                if (!hello.success) return error.HelloFailed;
                return .{ .grpc = .{ .addr = server.grpc_addr, .session_id = try A.dupe(u8, c.session_id) } };
            },
        }
    }

    fn deinit(self: *Client) void {
        switch (self.*) {
            .quic => |*c| c.deinit(),
            .grpc => |*s| A.free(s.session_id),
        }
    }

    fn exec(self: *Client, q: []const u8) !util.ExecResult {
        switch (self.*) {
            .quic => |*c| return c.executeAndCollectWithTimeout(A, q, util.emptyParams(), 1000, 120),
            .grpc => |*s| {
                var c = try util.GrpcProtoClient.connect(A, s.addr);
                defer c.deinit();
                c.session_id = try A.dupe(u8, s.session_id);
                return c.executeAndCollect(A, q, util.emptyParams(), 1000);
            },
        }
    }

    fn must(self: *Client, q: []const u8) !void {
        var r = try self.exec(q);
        defer r.deinit(A);
        if (r.error_code) |code| {
            std.debug.print("{s} failed: {s} {s}\n", .{ q[0..@min(q.len, 80)], code, r.error_message orelse "" });
            return error.QueryFailed;
        }
    }
};

const Job = struct {
    server: *const Server,
    transport: Transport,
    q: []const u8,
    begin: u64 = 0,
    end: u64 = 0,
    code: [64]u8 = undefined,
    len: usize = 0,
    done: std.atomic.Value(bool) = .init(false),

    /// On a connection of its own, as other clients are.
    fn run(self: *Job) void {
        self.finish() catch |err| self.note(@errorName(err));
        self.done.store(true, .release);
    }

    fn finish(self: *Job) !void {
        var c = try Client.connect(self.server, self.transport);
        defer c.deinit();
        self.begin = nowMs();
        var r = try c.exec(self.q);
        self.end = nowMs();
        defer r.deinit(A);
        self.note(r.error_code orelse "ok");
        if (r.error_code != null) std.debug.print("  {s}: {s}\n", .{ self.q[0..@min(self.q.len, 60)], r.error_message orelse "" });
    }

    fn note(self: *Job, what: []const u8) void {
        self.len = @min(what.len, self.code.len);
        @memcpy(self.code[0..self.len], what[0..self.len]);
    }

    fn answer(self: *const Job) []const u8 {
        return self.code[0..self.len];
    }

    fn took(self: *const Job) u64 {
        return self.end - self.begin;
    }
};

const World = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    server: Server,
    long_q: []const u8,
    long_ms: u64,

    /// A server with a read that takes at least `min_ms` alone (or, when
    /// `min_ms` is 0, one that takes very long, not tried).
    fn init(self: *World, env: []const []const u8, min_ms: u64) !void {
        return self.initArgs(&.{}, env, min_ms);
    }

    fn initArgs(self: *World, args: []const []const u8, env: []const []const u8, min_ms: u64) !void {
        self.arena = std.heap.ArenaAllocator.init(A);
        errdefer self.arena.deinit();
        const aa = self.arena.allocator();
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.server = try Server.start(aa, try harness.tmpDirRealpathAlloc(aa, &self.tmp.sub_path), args, env);
        errdefer self.server.handle.deinit();
        var c = try Client.connect(&self.server, .quic);
        defer c.deinit();
        var i: usize = 0;
        while (i < 500) {
            var q: std.ArrayList(u8) = .empty;
            try q.appendSlice(aa, "CREATE ");
            for (0..100) |k| {
                try q.appendSlice(aa, try std.fmt.allocPrint(aa, "{s}(:S {{i: {d}, v: 0}})", .{ if (k == 0) "" else ", ", i }));
                i += 1;
            }
            try c.must(q.items);
        }
        var k: usize = if (min_ms == 0) 500 else 25;
        while (true) : (k *= 2) {
            self.long_q = try std.fmt.allocPrint(aa, "MATCH (a:S), (b:S) WHERE a.i < {d} AND a.i + b.i = -1 RETURN count(a)", .{k});
            if (min_ms == 0) return;
            var j = Job{ .server = &self.server, .transport = .quic, .q = self.long_q };
            j.run();
            if (!std.mem.eql(u8, j.answer(), "ok")) return error.LongReadFailed;
            self.long_ms = j.took();
            std.debug.print("long read: {d} ms\n", .{self.long_ms});
            if (self.long_ms >= min_ms or k >= 500) return;
        }
    }

    fn deinit(self: *World) void {
        self.server.handle.deinit();
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn count(self: *World, q: []const u8) !i64 {
        var c = try Client.connect(&self.server, .quic);
        defer c.deinit();
        var r = try c.exec(q);
        defer r.deinit(A);
        if (r.error_code != null) return error.QueryFailed;
        return r.rows[0][0].int;
    }
};

fn transports() []const Transport {
    return if (util.grpc_plaintext_served) &.{ .quic, .grpc } else &.{.quic};
}

test "GAP-0959: a long read and one write do not hold up the other reads" {
    var w: World = undefined;
    try w.init(&.{}, 6000);
    defer w.deinit();
    for (transports()) |t| {
        // The bulk path and the executor's.
        for ([_][]const u8{ "CREATE (:W {k: 1})", "MATCH (n:S) WHERE n.i = 1 SET n.v = 3" }) |write| {
            var long = Job{ .server = &w.server, .transport = t, .q = w.long_q };
            const tl = try std.Thread.spawn(.{}, Job.run, .{&long});
            nap(w.long_ms / 6);
            var wr = Job{ .server = &w.server, .transport = t, .q = write };
            const tw = try std.Thread.spawn(.{}, Job.run, .{&wr});
            nap(w.long_ms / 12);
            // One small read after the other until the long one has ended: a
            // loaded machine may be slow at a single one of them.
            var took: std.ArrayList(u64) = .empty;
            defer took.deinit(A);
            var first_end: u64 = 0;
            var small_ok = true;
            while (took.items.len == 0 or !long.done.load(.acquire)) {
                var rd = Job{ .server = &w.server, .transport = t, .q = "MATCH (n:S) WHERE n.i < 5 RETURN n.i ORDER BY n.i" };
                rd.run();
                small_ok = small_ok and std.mem.eql(u8, rd.answer(), "ok");
                if (took.items.len == 0) first_end = rd.end;
                try took.append(A, rd.took());
            }
            tl.join();
            tw.join();
            std.mem.sort(u64, took.items, {}, std.sort.asc(u64));
            const median = took.items[(took.items.len - 1) / 2];
            std.debug.print("{s}: long read {d} ms, write {d} ms, {d} small reads, median {d} ms, slowest {d} ms, the first ended {d} ms before the long one, write ended {d} ms after it: {s}\n", .{ @tagName(t), long.took(), wr.took(), took.items.len, median, took.items[took.items.len - 1], @as(i64, @intCast(long.end)) - @as(i64, @intCast(first_end)), @as(i64, @intCast(wr.end)) - @as(i64, @intCast(long.end)), write });
            try testing.expectEqualStrings("ok", long.answer());
            try testing.expectEqualStrings("ok", wr.answer());
            try testing.expect(small_ok);
            // The write had to wait, or the case shows nothing.
            try testing.expect(wr.end + long.took() / 4 >= long.end);
            try testing.expect(first_end < long.end);
            try testing.expect(median < long.took() / 2);
        }
    }
}

test "GAP-0959: a materialized read ends at GEODE_SCAN_QUERY_TIMEOUT_MS with an error" {
    var w: World = undefined;
    try w.init(&.{"GEODE_SCAN_QUERY_TIMEOUT_MS=1500"}, 0);
    defer w.deinit();
    for (transports()) |t| {
        for ([_][]const u8{ w.long_q, "MATCH (a:S), (b:S), (c:S) WHERE a.i + b.i + c.i = -1 RETURN a.i ORDER BY a.i" }) |q| {
            var j = Job{ .server = &w.server, .transport = t, .q = q };
            j.run();
            std.debug.print("{s}: {s} after {d} ms\n", .{ @tagName(t), j.answer(), j.took() });
            try testing.expectEqualStrings("57014", j.answer());
            try testing.expect(j.took() >= 1000);
        }
        // The next read has its own time.
        var next = Job{ .server = &w.server, .transport = t, .q = "MATCH (n:S) RETURN count(n)" };
        next.run();
        try testing.expectEqualStrings("ok", next.answer());
    }
}

test "GAP-0959: a write that waits too long for a read is refused and writes nothing" {
    var w: World = undefined;
    try w.init(&.{"GEODE_GRAPH_WRITE_LOCK_TIMEOUT_MS=700"}, 9000);
    defer w.deinit();
    const writes = [_][]const u8{
        "CREATE (:W {k: 1})",
        "MERGE (n:W {k: 2})",
        "/*+BATCH*/MERGE (n:W {k: 3}) SET n.v = 1; MERGE (n:W {k: 4}) SET n.v = 1",
        "MATCH (n:S) WHERE n.i = 1 SET n.v = 3",
    };
    for (transports()) |t| {
        var long = Job{ .server = &w.server, .transport = t, .q = w.long_q };
        const tl = try std.Thread.spawn(.{}, Job.run, .{&long});
        nap(w.long_ms / 8);
        var jobs: [writes.len]Job = undefined;
        var threads: [writes.len]std.Thread = undefined;
        const used = if (t == .quic) writes.len else 1;
        for (jobs[0..used], threads[0..used], 0..) |*j, *th, i| {
            j.* = .{ .server = &w.server, .transport = t, .q = if (t == .quic) writes[i] else writes[3] };
            th.* = try std.Thread.spawn(.{}, Job.run, .{j});
        }
        for (threads[0..used]) |th| th.join();
        tl.join();
        try testing.expectEqualStrings("ok", long.answer());
        for (jobs[0..used]) |*j| {
            std.debug.print("{s}: {s} after {d} ms (long read {d} ms): {s}\n", .{ @tagName(t), j.answer(), j.took(), long.took(), j.q });
            try testing.expectEqualStrings("40001", j.answer());
            try testing.expect(j.end < long.end);
        }
        try testing.expectEqual(@as(i64, 0), try w.count("MATCH (n:W) RETURN count(n)"));
        try testing.expectEqual(@as(i64, 0), try w.count("MATCH (n:S) WHERE n.v = 3 RETURN count(n)"));
    }
    // The graph takes writes again.
    var j = Job{ .server = &w.server, .transport = .quic, .q = writes[0] };
    j.run();
    try testing.expectEqualStrings("ok", j.answer());
}

// ---------------------------------------------------------------------------
// The auth chain check
// ---------------------------------------------------------------------------

const HMAC_KEY = [_]u8{0x59} ** 32;

/// Ordinary reads that hold their graph, one overlapping the next.
const Readers = struct {
    var stop: std.atomic.Value(bool) = .init(false);
    var holding: std.atomic.Value(u32) = .init(0);
    var failed: std.atomic.Value(bool) = .init(false);

    fn run(graph: []const u8, offset_ms: u64) void {
        nap(offset_ms);
        while (!stop.load(.acquire)) {
            var hold: read_regime.ReadHold = undefined;
            hold.begin(A, graph, .live, .snapshot) catch {
                failed.store(true, .release);
                return;
            };
            _ = holding.fetchAdd(1, .acq_rel);
            nap(600);
            _ = holding.fetchSub(1, .acq_rel);
            hold.deinit();
        }
    }
};

test "GAP-0959: overlapping reads cannot make the auth chain check skip its round" {
    harness.silenceEngineLogs();
    var h = try harness.Harness.init(testing.allocator);
    defer h.deinit();
    try h.seed(&.{"CREATE (:S {i: 1})"});
    var sec_store = try graph_store.GraphStore.init(testing.allocator);
    defer sec_store.deinit();
    var agm = try auth_graph_manager_mod.AuthGraphManager.init(testing.allocator, &sec_store);
    defer agm.deinit();
    agm.hmac_key = HMAC_KEY;
    const alice = try agm.createUser(&HMAC_KEY, "alice", "alice@example.com", "not_a_real_hash", false);

    Readers.stop.store(false, .release);
    var threads: [3]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Readers.run, .{ "default", 200 * i });
    var joined = false;
    defer if (!joined) {
        Readers.stop.store(true, .release);
        for (threads) |t| t.join();
    };
    while (Readers.holding.load(.acquire) < 2) nap(5);

    for (0..3) |_| {
        agm.last_verify_round.store(.none, .release);
        agm.runVerifyRound();
        try testing.expectEqual(.passed, agm.last_verify_round.load(.acquire));
    }
    // And it sees tampering while they go on.
    var record = agm.storage.getUser(alice).?;
    record.is_superuser = true;
    try agm.storage.user_cache.put(alice, record);
    agm.runVerifyRound();
    try testing.expectEqual(.mismatch, agm.last_verify_round.load(.acquire));
    try testing.expect(Readers.holding.load(.acquire) > 0);

    Readers.stop.store(true, .release);
    for (threads) |t| t.join();
    joined = true;
    try testing.expect(!Readers.failed.load(.acquire));
}

// NEW API: what follows does not compile against the code before the fix.

const LoopJob = struct {
    pub const Result = void;
    started: *std.atomic.Value(bool),

    pub fn run(self: LoopJob) anyerror!void {
        self.started.store(true, .release);
        while (true) {
            try read_budget.check();
            nap(1);
        }
    }

    pub fn discard(_: LoopJob, _: void) void {}
};

const LongRead = struct {
    started: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,

    fn run(self: *LongRead) void {
        self.read() catch |err| {
            self.err = err;
        };
    }

    fn read(self: *LongRead) !void {
        var hold: read_regime.ReadHold = undefined;
        try hold.begin(A, "default", .live, .snapshot);
        defer hold.deinit();
        try hold.run(LoopJob{ .started = &self.started }, true);
    }
};

test "GAP-0959: a restore ends the reads that run and does not wait for them" {
    harness.silenceEngineLogs();
    var h = try harness.Harness.init(testing.allocator);
    defer h.deinit();
    try h.seed(&.{"CREATE (:S {i: 1})"});
    var r: LongRead = .{};
    const t = try std.Thread.spawn(.{}, LongRead.run, .{&r});
    while (!r.started.load(.acquire)) nap(1);
    // Others may use the store while it runs: it let the store lock go.
    graph_store.acquireStoreWriteLock();
    graph_store.releaseStoreWriteLock();
    try testing.expect(r.err == null);

    graph_store.acquireStoreWriteLockForRestore();
    graph_store.releaseStoreWriteLock();
    t.join();
    try testing.expectEqual(@as(?anyerror, error.ReadSnapshotLost), r.err);
    var after: read_regime.ReadHold = undefined;
    try after.begin(A, "default", .live, .snapshot);
    after.deinit();
}

test "GAP-0959: how long readers queue behind waiting writers, and writers behind readers" {
    const Queue = geode.read_gate.ReaderQueue;
    const s = std.time.ns_per_s;
    var q: Queue = .{};
    const t0: u64 = 1000 * s;
    q.writerWaits(t0);
    // A reader queues one second.
    try testing.expect(q.queues(t0, t0));
    try testing.expect(q.queues(t0, t0 + Queue.queue_ns - 1));
    try testing.expect(!q.queues(t0, t0 + Queue.queue_ns));
    // No writer got in for `open_ns`, though others gave up and came again:
    // closed for `closed_ns`, whoever waits.
    q.writerWaits(t0 + 20 * s);
    const closed = t0 + Queue.open_ns;
    try testing.expect(q.queues(t0, closed));
    try testing.expect(q.queues(t0, closed + Queue.closed_ns - 1));
    // Then open again, and closed again.
    const open = closed + Queue.closed_ns;
    try testing.expect(!q.queues(t0, open));
    try testing.expect(!q.queues(t0, open + Queue.open_ns - 1));
    try testing.expect(q.queues(t0, open + Queue.open_ns));
    // A writer got in: all begins anew.
    q.writerIn();
    try testing.expect(!q.queues(t0, open + Queue.open_ns));
}

const GateUser = struct {
    gate: *geode.read_gate.Gate,
    side: geode.read_gate.Side,
    since: u64,
    cancel: read_budget.CancelFlags = .{},
    entered: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *GateUser) void {
        self.gate.enter(self.side, self.cancel, self.since) catch {
            self.failed.store(true, .release);
            return;
        };
        self.entered.store(true, .release);
    }
};

test "GAP-0959: readers pass a waiting writer after their turn, but not in a closed phase" {
    var gate: geode.read_gate.Gate = .{};
    const now = read_budget.monoNs();
    try gate.enter(.readers, .{}, now);
    var writer = GateUser{ .gate = &gate, .side = .writers, .since = now };
    const tw = try std.Thread.spawn(.{}, GateUser.run, .{&writer});
    while (gate.queue.next_close_ns.load(.acquire) == 0) nap(1);
    // One that has queued long enough goes in, past the writer.
    try gate.enter(.readers, .{}, now -| 5 * std.time.ns_per_s);
    // Not once no writer got in for too long.
    gate.queue.next_close_ns.store(read_budget.monoNs(), .release);
    var late = GateUser{ .gate = &gate, .side = .readers, .since = now -| 5 * std.time.ns_per_s };
    const tr = try std.Thread.spawn(.{}, GateUser.run, .{&late});
    nap(100);
    try testing.expect(!late.entered.load(.acquire) and !writer.entered.load(.acquire));
    gate.leave(.readers);
    gate.leave(.readers);
    tw.join();
    try testing.expect(writer.entered.load(.acquire) and !late.entered.load(.acquire));
    // A thread the writer waits for joins it, past the reader that waits.
    try testing.expect(gate.join(.writers));
    gate.leave(.writers);
    gate.leave(.writers);
    tr.join();
    try testing.expect(late.entered.load(.acquire));
    try testing.expect(!gate.join(.writers));
    // A wait that is given up leaves nothing behind.
    var quitter = GateUser{ .gate = &gate, .side = .writers, .since = 0, .cancel = .{ .until_ns = read_budget.monoNs() + 20 * std.time.ns_per_ms } };
    quitter.run();
    try testing.expect(quitter.failed.load(.acquire));
    gate.leave(.readers);
    try gate.enter(.writers, .{}, read_budget.monoNs());
    gate.leave(.writers);
}

test "GAP-0959: a user and a graph have a limited number of open cursors" {
    const snap = geode.graph_storage_adapter.scan_snapshot;
    snap.setCursorLimitsForTest(3, 5);
    defer snap.setCursorLimitsForTest(0, 0);
    const one = try snap.Registry.create(testing.allocator);
    defer one.unref();
    const two = try snap.Registry.create(testing.allocator);
    defer two.unref();
    var all: std.ArrayList(*snap.Snapshot) = .empty;
    defer all.deinit(testing.allocator);
    defer for (all.items) |s| s.end();
    const Open = struct {
        fn open(list: *std.ArrayList(*snap.Snapshot), r: *snap.Registry, owner: u64, paused: bool) !*snap.Snapshot {
            const s = try r.begin(owner);
            errdefer s.end();
            try list.append(testing.allocator, s);
            if (paused) s.pause();
            nap(2);
            return s;
        }
    };
    // A user's fourth ends the user's oldest, on whichever graph; a scan that
    // runs neither counts nor ends.
    const running = try Open.open(&all, one, 1, false);
    const a1 = try Open.open(&all, one, 1, true);
    const a2 = try Open.open(&all, two, 1, true);
    const a3 = try Open.open(&all, one, 1, true);
    try a1.check();
    const a4 = try Open.open(&all, one, 1, true);
    try testing.expectError(error.ReadCursorExpired, a1.check());
    try testing.expectError(error.ReadCursorExpired, a1.unpause());
    for ([_]*snap.Snapshot{ running, a2, a3, a4 }) |s| try s.check();
    // Graph one has two waiting of user 1. Its sixth ends one of the user
    // who has the most there.
    const b1 = try Open.open(&all, one, 2, true);
    const b2 = try Open.open(&all, one, 2, true);
    const b3 = try Open.open(&all, one, 2, true);
    try b1.check();
    const c1 = try Open.open(&all, one, 3, true);
    try testing.expectError(error.ReadCursorExpired, b1.check());
    for ([_]*snap.Snapshot{ running, a2, a3, a4, b2, b3, c1 }) |s| try s.check();
}

// CANARY: REQ=REQ-GAP-0959-CURSOR-LIMITS; FEATURE="NodeScanStream"; ASPECT=LimitCost; STATUS=TESTED; TEST=tests/test_audit_read_holds.zig; OWNER=storage; UPDATED=2026-12-23
test "GAP-0959: the cursor limits cost a page nothing, and one walk past a limit" {
    const snap = geode.graph_storage_adapter.scan_snapshot;
    snap.setCursorLimitsForTest(1000, 200);
    defer snap.setCursorLimitsForTest(0, 0);
    const graph = try snap.Registry.create(testing.allocator);
    defer graph.unref();
    var all: [200]*snap.Snapshot = undefined;
    var n: usize = 0;
    defer for (all[0..n]) |s| s.end();
    snap.test_visits = 0;
    // 40 users, five pages each cursor.
    while (n < all.len) : (n += 1) {
        all[n] = try graph.begin(1 + n % 40);
        for (0..5) |_| {
            all[n].pause();
            try all[n].unpause();
        }
        all[n].pause();
    }
    try testing.expectEqual(@as(usize, 0), snap.test_visits);
    // One more: of user 1, who then has the most there.
    const over = try graph.begin(1);
    defer over.end();
    over.pause();
    try testing.expect(snap.test_visits <= all.len + 1);
    try testing.expectError(error.ReadCursorExpired, all[0].check());
    for (all[1..]) |s| try s.check();
    try over.check();
    // One that failed, or goes on, is no longer counted.
    try all[1].unpause();
    snap.test_visits = 0;
    const next = try graph.begin(7);
    defer next.end();
    next.pause();
    try testing.expectEqual(@as(usize, 0), snap.test_visits);
}

/// The messages of a transaction, which `Client` has no use for elsewhere.
const Txn = struct {
    client: Client,

    /// The decoded response of a one-shot gRPC call of `method` on a fresh
    /// connection (its session outlives the connection).
    fn call(self: *Txn, comptime method: []const u8, req: anytype, comptime Response: type) !Response {
        const s = self.client.grpc;
        var c = try util.GrpcProtoClient.connect(A, s.addr);
        defer c.deinit();
        const bytes = try wire.encodeMessage(A, req);
        defer A.free(bytes);
        const id = try c.stream_ids.take();
        try wire.sendRequest(A, c.stream, "/geode.GeodeService/" ++ method, bytes, id);
        const reply = try wire.readResponseOn(A, c.stream, id, .{}) orelse return error.NoReply;
        defer A.free(reply);
        var r: std.Io.Reader = .fixed(reply);
        return protobuf.decode(Response, &r, A);
    }

    fn send(self: *Txn, comptime method: []const u8, req: anytype, comptime Response: type) !bool {
        var resp = try self.call(method, req, Response);
        defer resp.deinit(A);
        return resp.success;
    }

    fn begin(self: *Txn) !bool {
        switch (self.client) {
            .quic => |*c| {
                var r = try c.begin(A);
                defer r.deinit(A);
                return r.tx_id.len > 0;
            },
            .grpc => |s| {
                var r = try self.call("Begin", schema.BeginRequest{ .session_id = s.session_id }, schema.BeginResponse);
                defer r.deinit(A);
                return r.tx_id.len > 0;
            },
        }
    }

    fn savepoint(self: *Txn) !bool {
        return switch (self.client) {
            .quic => |*c| c.savepoint(A, "sp"),
            .grpc => |s| self.send("Savepoint", schema.SavepointRequest{ .name = "sp", .session_id = s.session_id }, schema.SavepointResponse),
        };
    }

    fn rollback(self: *Txn) !bool {
        return switch (self.client) {
            .quic => |*c| c.rollback(A),
            .grpc => |s| self.send("Rollback", schema.RollbackRequest{ .session_id = s.session_id }, schema.RollbackResponse),
        };
    }

    /// Begin, a node with `k: 1`, a savepoint, one with `k: 2`; the mark `t` of
    /// both. False when the graph's lock was not to be had in time (40001).
    fn setUp(self: *Txn, mark: usize) !bool {
        try testing.expect(try self.begin());
        for (1..3) |k| {
            var buf: [64]u8 = undefined;
            var r = try self.client.exec(try std.fmt.bufPrint(&buf, "CREATE (:Rt {{t: {d}, k: {d}}})", .{ mark, k }));
            defer r.deinit(A);
            if (r.error_code) |code| {
                try testing.expectEqualStrings("40001", code);
                return false;
            }
            if (k == 1) try testing.expect(try self.savepoint());
        }
        return true;
    }

    fn rollbackTo(self: *Txn) !bool {
        return switch (self.client) {
            .quic => |*c| c.rollbackTo(A, "sp"),
            .grpc => |s| self.send("RollbackTo", schema.RollbackToRequest{ .name = "sp", .session_id = s.session_id }, schema.RollbackToResponse),
        };
    }

    fn commit(self: *Txn) !bool {
        return switch (self.client) {
            .quic => |*c| c.commit(A),
            .grpc => |s| self.send("Commit", schema.CommitRequest{ .session_id = s.session_id }, schema.CommitResponse),
        };
    }
};

// CANARY: REQ=REQ-AUDIT-ROLLBACK-TO-DEADLINE; FEATURE="TransactionSavepoints"; ASPECT=LockWaitBounded; STATUS=TESTED; TEST=tests/test_audit_read_holds.zig; OWNER=transport; UPDATED=2026-12-24
test "a RollbackTo message waits for its graph no longer than a write, changes nothing then, and works when sent again" {
    var w: World = undefined;
    // No periodic checkpoint: one that waits for the long read gets the graph
    // right after it, and may have it for longer than the 700 ms.
    try w.initArgs(&.{ "--persist-interval", "3600000" }, &.{"GEODE_GRAPH_WRITE_LOCK_TIMEOUT_MS=700"}, 9000);
    defer w.deinit();
    var failed = false;
    for (transports(), 0..) |t, n| {
        var txn: Txn = .{ .client = try Client.connect(&w.server, t) };
        defer txn.client.deinit();
        // Nothing runs beside it yet, but a loaded machine may take the 700 ms.
        const mark = for (0..10) |try_no| {
            if (try txn.setUp(10 * n + try_no)) break 10 * n + try_no;
            _ = try txn.rollback();
        } else return error.NoLockForTheSetup;
        var long = Job{ .server = &w.server, .transport = t, .q = w.long_q };
        const tl = try std.Thread.spawn(.{}, Job.run, .{&long});
        nap(w.long_ms / 8);
        const ok = txn.rollbackTo();
        const end = nowMs();
        tl.join();
        try testing.expectEqualStrings("ok", long.answer());
        std.debug.print("{s}: RollbackTo answered {any}, {d} ms before the long read ({d} ms) ended\n", .{ @tagName(t), ok, @as(i64, @intCast(long.end)) - @as(i64, @intCast(end)), long.took() });
        if (try ok or end >= long.end) {
            failed = true;
            continue;
        }
        // The test knows that the graph was busy and nothing was undone, so it
        // may send it again. A client cannot tell that from a failed undo, and
        // should roll the whole transaction back.
        try testing.expect(try txn.rollbackTo());
        try testing.expect(try txn.commit());
        var buf: [64]u8 = undefined;
        try testing.expectEqual(@as(i64, 1), try w.count(try std.fmt.bufPrint(&buf, "MATCH (n:Rt) WHERE n.t = {d} RETURN count(n)", .{mark})));
    }
    try testing.expect(!failed);
}

test "GAP-0959: what the errors of these waits say" {
    const lost = geode.proto_util.mapError(error.ReadSnapshotLost);
    try testing.expectEqualStrings("40001", lost.code);
    // Also when the graph is as it was and replicated writes got in the way.
    try testing.expect(std.mem.indexOf(u8, lost.message, "replicated writes") != null);
    const refused = geode.proto_util.mapError(error.GraphWriteLockTimeout);
    try testing.expectEqualStrings("40001", refused.code);
    try testing.expect(std.mem.indexOf(u8, refused.message, "GEODE_GRAPH_WRITE_LOCK_TIMEOUT_MS") != null);
}

/// A read that does not poll: an apply runs into it twice, and one waits for it.
const DeafRead = struct {
    pub const Result = void;
    const long_ms = 1500;

    tries: *usize,
    waited_ms: *std.atomic.Value(u64),
    held_until_ms: *u64,

    fn apply(waited: ?*std.atomic.Value(u64)) void {
        const adapter = geode.graph_store.getGlobalAdapter().?;
        const start = nowMs();
        const mg = adapter.beginReplicatedApply("default") catch unreachable;
        if (waited) |w| w.store(@max(nowMs() - start, 1), .release);
        adapter.endReplicatedApply(mg);
    }

    pub fn run(self: DeafRead) anyerror!void {
        self.tries.* += 1;
        if (self.tries.* < 3) {
            const t = try std.Thread.spawn(.{}, apply, .{null});
            return t.join();
        }
        const t = try std.Thread.spawn(.{}, apply, .{self.waited_ms});
        t.detach();
        nap(long_ms);
        self.held_until_ms.* = self.waited_ms.load(.acquire);
    }

    pub fn discard(_: DeafRead, _: void) void {}
};

test "GAP-0959: a Raft apply waits 400 ms for a read, whether the read polls or not" {
    var h = try harness.Harness.init(testing.allocator);
    defer h.deinit();
    try h.seed(&.{"CREATE (:S {k: 1})"});
    var tries: usize = 0;
    var waited: std.atomic.Value(u64) = .init(0);
    var inside: u64 = 0;
    {
        var hold: geode.read_regime.ReadHold = undefined;
        try hold.begin(testing.allocator, "default", .live, .snapshot);
        defer hold.deinit();
        try testing.expectError(error.ReadSnapshotLost, hold.run(DeafRead{ .tries = &tries, .waited_ms = &waited, .held_until_ms = &inside }, true));
    }
    try testing.expectEqual(@as(usize, 3), tries);
    // It got in while the read still ran.
    while (waited.load(.acquire) == 0) nap(5);
    try testing.expect(inside >= 300 and inside < DeafRead.long_ms - 300);
    // The lock is free again, and a read holds it to its end.
    DeafRead.apply(null);
    try h.seed(&.{"CREATE (:S {k: 2})"});
}
