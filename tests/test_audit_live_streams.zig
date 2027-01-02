// 2026-12-22 audit (STREAM-POOL-STARVE): every open QUIC stream beyond a
// connection's first kept a worker of the shared stream pool (at most 64)
// until it closed. The streams past that were accepted, queued and never
// answered, so one account, a read-only one too, kept all others out.
//
// CANARY: REQ=REQ-AUDIT-LIVE-STREAMS; FEATURE="StreamMultiplexing"; ASPECT=StreamsBeyondPoolWorkers; STATUS=TESTED; TEST=tests/test_audit_live_streams.zig; OWNER=server; UPDATED=2026-12-24
const std = @import("std");
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");
const quic = @import("transport/quic");

const gpa = std.testing.allocator;
/// A starved stream is never answered; a loaded machine can take seconds.
const answer_ms = 30_000;
var slowest_ms: i64 = 0;

fn nowMs() i64 {
    return @intCast(@divFloor(std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds, std.time.ns_per_ms));
}

const Conn = struct {
    client: quic.QuicClient,
    streams: std.ArrayList(util.QuicProtoClient) = .empty,
    user: []const u8 = "",
    password: []const u8 = "",

    fn connect(port: u16) !Conn {
        var client = quic.QuicClient.init(gpa);
        errdefer client.deinit();
        try client.connectInsecure("127.0.0.1", port, true);
        try client.waitForHandshake(30);
        return .{ .client = client };
    }

    /// The connection's first stream, logged in.
    fn login(self: *Conn, user: []const u8, password: []const u8) !void {
        self.user = user;
        self.password = password;
        _ = try self.open();
    }

    /// One more stream, logged in as every client does.
    fn open(self: *Conn) !*util.QuicProtoClient {
        if (try self.tryOpen()) |why| {
            std.debug.print("stream refused: {s}\n", .{why});
            return error.StreamRefused;
        }
        return &self.streams.items[self.streams.items.len - 1];
    }

    /// The name of the refusal, or null: the stream is open and logged in.
    fn tryOpen(self: *Conn) !?[]const u8 {
        try self.streams.append(gpa, .{ .allocator = gpa, .client = self.client, .stream = try self.client.openStream(true) });
        const s = &self.streams.items[self.streams.items.len - 1];
        const asked = nowMs();
        var h = try s.helloWithTimeout(gpa, self.user, self.password, answer_ms);
        defer h.deinit(gpa);
        slowest_ms = @max(slowest_ms, nowMs() - asked);
        if (h.success) return null;
        for (refusals) |name| {
            if (std.mem.startsWith(u8, h.error_message, "53300 ") and std.mem.startsWith(u8, h.error_message[6..], name)) return name;
        }
        std.debug.print("HELLO: {s}\n", .{h.error_message});
        return error.HelloFailed;
    }

    /// Open one more stream and ask on it; it stays open. Null when it was
    /// answered, otherwise the refusal's name.
    fn use(self: *Conn) !?[]const u8 {
        return try self.tryOpen() orelse ask(&self.streams.items[self.streams.items.len - 1]);
    }

    fn close(self: *Conn) void {
        for (self.streams.items) |*s| {
            s.stream.deinit();
            if (s.session_id.len > 0) gpa.free(s.session_id);
        }
        self.streams.deinit(gpa);
        self.client.closeGraceful(quic.app_error.no_error);
    }
};

const refusals = [_][]const u8{ "TooManyConnectionStreams", "TooManyAccountStreams", "TooManyServerStreams", "TooManyRunningStatements" };

fn ask(s: *util.QuicProtoClient) !?[]const u8 {
    var r = try s.executeAndCollectWithTimeout(gpa, "RETURN 1 AS n", util.emptyParams(), 10, answer_ms / 1000);
    defer r.deinit(gpa);
    const code = r.error_code orelse return if (r.rows.len == 1) null else error.WrongAnswer;
    try std.testing.expectEqualStrings("53300", code);
    for (refusals) |name| if (std.mem.startsWith(u8, r.error_message orelse "", name)) return name;
    return error.UnknownRefusal;
}

const reader_password = "Rook plays 0823 quietly here now";

/// A read-only account, and nodes for `long_read`.
fn prepare(port: u16) !void {
    var admin: Conn = try .connect(port);
    defer admin.close();
    try admin.login(util.defaultUsername(), util.defaultPassword());
    try run(&admin.streams.items[0], "CREATE USER reader SET PASSWORD '" ++ reader_password ++ "' ROLE readonly");
    try run(&admin.streams.items[0], "FOR i IN range(1, 400) CREATE (:KP {i: i})");
}

/// Runs far longer than the test.
const long_read = "MATCH (a:KP), (c:KP), (d:KP) WHERE a.i + c.i + d.i < 0 RETURN a.i";

fn send(s: *util.QuicProtoClient, query: []const u8) !void {
    try s.writeMessage(.{ .execute = .{ .query = query, .params = util.emptyParams() } });
}

const Server = struct {
    root: scratch.ScratchDir,
    handle: util.ServerHandle,

    fn start(env: []const []const u8) !Server {
        var root = try scratch.ScratchDir.create("audit-live-streams");
        errdefer root.remove();
        // A store the caller's environment names is never opened.
        const named = try std.fmt.allocPrint(gpa, "GEODE_DATA_DIR={s}", .{root.path()});
        defer gpa.free(named);
        const all = try std.mem.concat(gpa, []const u8, &.{ &.{ named, "GEODE_LSP_PORT=0" }, env });
        defer gpa.free(all);
        const port = try util.getRandomPort();
        const addr = try util.formatAddr(gpa, port);
        var server = util.spawnServer(gpa, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", root.path() }, all) catch |err| {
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
        return .{ .root = root, .handle = server };
    }
};

test "every open stream is answered, also past the 64 workers of the stream pool" {
    var server = try Server.start(&.{});
    defer server.root.remove();
    defer server.handle.deinit();

    var conns: [2]Conn = undefined;
    var open: usize = 0;
    defer for (conns[0..open]) |*c| c.close();
    while (open < conns.len) : (open += 1) conns[open] = try .connect(server.handle.port);

    var answered: usize = 0;
    for (&conns) |*c| {
        try c.login(util.defaultUsername(), util.defaultPassword());
        for (0..41) |_| {
            const refused = c.use() catch |err| {
                std.debug.print("stream {d} got no answer: {s}\n", .{ answered + 1, @errorName(err) });
                return err;
            };
            try std.testing.expectEqual(null, refused);
            answered += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 82), answered);
    std.debug.print("slowest login of 84 streams: {d} ms\n", .{slowest_ms});
}

test "an account that holds all it may leaves the others in, is told so, and gets its streams back" {
    var server = try Server.start(&.{"GEODE_QUIC_MAX_GLOBAL_STREAM_THREADS=160"});
    defer server.root.remove();
    var stopped = false;
    defer if (!stopped) server.handle.deinit();
    const port = server.handle.port;

    try prepare(port);

    // 65 streams on the first connection, 15 on the second: 80 of 160.
    var a: Conn = try .connect(port);
    var a_open = true;
    defer if (a_open) a.close();
    try a.login("reader", reader_password);
    for (0..64) |_| try std.testing.expectEqual(null, try a.use());
    try std.testing.expectEqualStrings("TooManyConnectionStreams", (try a.use()).?);

    var b: Conn = try .connect(port);
    defer b.close();
    try b.login("reader", reader_password);
    for (0..14) |_| try std.testing.expectEqual(null, try b.use());
    try std.testing.expectEqualStrings("TooManyAccountStreams", (try b.use()).?);
    // Those it has still answer.
    try std.testing.expectEqual(null, try ask(&b.streams.items[3]));

    // Another account logs in, pings and asks, on first and further streams.
    {
        var other: Conn = try .connect(port);
        defer other.close();
        try other.login(util.defaultUsername(), util.defaultPassword());
        try std.testing.expect(try other.streams.items[0].ping(gpa));
        try std.testing.expectEqual(null, try ask(&other.streams.items[0]));
        const further = try other.open();
        try std.testing.expect(try further.ping(gpa));
        for (0..20) |_| try std.testing.expectEqual(null, try other.use());
    }

    // Closed streams can be opened again.
    a.close();
    a_open = false;
    const until = nowMs() + answer_ms;
    while (try b.use()) |why| {
        try std.testing.expectEqualStrings("TooManyAccountStreams", why);
        if (nowMs() > until) return error.StreamsNotGivenBack;
    }

    // And a stop does not wait for the idle ones, held or parked.
    stopped = true;
    const stop_begun = nowMs();
    try std.testing.expectEqual(util.ServerHandle.StopOutcome.exited, server.handle.stopGracefully(20_000));
    std.debug.print("stop with idle streams open: {d} ms\n", .{nowMs() - stop_begun});
}

test "one account's long statements, in and out of transactions, leave the others in" {
    var server = try Server.start(&.{});
    defer server.root.remove();
    defer server.handle.deinit();
    const port = server.handle.port;
    try prepare(port);

    var load: Load = try .open(port, "reader", reader_password, false);
    defer load.close();
    for ([_]usize{ 56, 112 }) |running| {
        if (running == 56) try load.sendFirst() else try load.sendInTxns();
        const begun = nowMs();
        var other: Conn = try .connect(port);
        defer other.close();
        try other.login(util.defaultUsername(), util.defaultPassword());
        const s = try other.open();
        try std.testing.expect(try s.ping(gpa));
        try run(s, "RETURN 1 AS n");
        var txn = try s.begin(gpa);
        txn.deinit(gpa);
        try run(s, "RETURN 1 AS n");
        try std.testing.expect(try s.commit(gpa));
        const took = nowMs() - begun;
        std.debug.print("login, ping, query and transaction beside {d} long statements: {d} ms\n", .{ running, took });
        // Less than the 30 s a statement waits for its turn.
        try std.testing.expect(took < 20_000);
    }
    try load.expectRunning();
    // The refused transaction is still open.
    try std.testing.expect(try load.txns.streams.items[57].rollback(gpa));
}

test "COMMIT and ROLLBACK as query text are not refused when their account runs all it may" {
    var server = try Server.start(&.{});
    defer server.root.remove();
    defer server.handle.deinit();
    const port = server.handle.port;
    try prepare(port);
    var admin: Conn = try .connect(port);
    defer admin.close();
    try admin.login(util.defaultUsername(), util.defaultPassword());
    const outside = &admin.streams.items[0];
    try run(outside, "CREATE USER writer SET PASSWORD '" ++ reader_password ++ "' ROLE readwrite");
    try run(outside, "CREATE GRAPH claims");
    try run(outside, "USE GRAPH claims");
    try run(outside, "CREATE (:C {k: 1, v: 0}), (:C {k: 2, v: 0})");

    // Two transactions that each keep a node from other writers.
    var ending: Conn = try .connect(port);
    defer ending.close();
    try ending.login("writer", reader_password);
    const sets = [_][]const u8{ "MATCH (c:C {k: 1}) SET c.v = 1", "MATCH (c:C {k: 2}) SET c.v = 1" };
    var txns: [2]*util.QuicProtoClient = undefined;
    for (0..2) |_| _ = try ending.open();
    for (&txns, sets, 1..) |*t, set, i| {
        t.* = &ending.streams.items[i];
        try run(t.*, "USE GRAPH claims");
        try run(t.*, "START TRANSACTION");
        try run(t.*, set);
        try expectCode(outside, set, "40001");
    }

    var load: Load = try .open(port, "writer", reader_password, true);
    defer load.close();
    try load.sendFirst();
    try load.sendInTxns();

    try expectCode(txns[0], "RETURN 1 AS n", "53300");
    // Not a way past the limits for what follows it.
    try expectCode(txns[0], "COMMIT; RETURN 1 AS n", "53300");
    try expectCode(outside, sets[0], "40001");
    try run(txns[0], "COMMIT");
    try run(txns[1], "ROLLBACK");
    try load.expectRunning();
    try run(outside, "MATCH (c:C {k: 1, v: 1}), (d:C {k: 2, v: 0}) SET c.v = 2, d.v = 2");
    var r = try outside.executeAndCollectWithTimeout(gpa, "MATCH (c:C {v: 2}) RETURN c.k AS k", util.emptyParams(), 10, 25);
    defer r.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), r.rows.len);
}

/// All that one account can have running: 56 long statements on `first`, and
/// 56 more in open transactions.
const Load = struct {
    first: Conn,
    txns: Conn,

    /// With `all_in_txns` the first 56 are in open transactions too. Then none
    /// of them waits for a place that one of the others got before it.
    fn open(port: u16, user: []const u8, password: []const u8, all_in_txns: bool) !Load {
        var first: Conn = try .connect(port);
        errdefer first.close();
        try first.login(user, password);
        for (0..56) |_| {
            try std.testing.expectEqual(null, try first.use());
            if (!all_in_txns) continue;
            var begun = try first.streams.items[first.streams.items.len - 1].begin(gpa);
            begun.deinit(gpa);
        }
        var txns: Conn = try .connect(port);
        errdefer txns.close();
        try txns.login(user, password);
        for (0..57) |_| {
            var begun = try (try txns.open()).begin(gpa);
            begun.deinit(gpa);
        }
        return .{ .first = first, .txns = txns };
    }

    fn sendFirst(self: *Load) !void {
        for (self.first.streams.items[1..]) |*s| try send(s, long_read);
    }

    /// All of them run once the account's 57th transaction is refused.
    fn sendInTxns(self: *Load) !void {
        for (self.txns.streams.items[1..57]) |*s| try send(s, long_read);
        const until = nowMs() + 60_000;
        while (nowMs() < until) {
            if (try ask(&self.txns.streams.items[57])) |why|
                return std.testing.expectEqualStrings("TooManyRunningStatements", why);
            // The one just asked may have had the place of a long one.
            for (self.running()) |streams| for (streams) |*s| {
                var packet = s.readPacket(gpa, 1) catch |err| if (err == error.Timeout) continue else return err;
                packet.deinit(gpa);
                try send(s, long_read);
            };
        }
        return error.NotFull;
    }

    fn running(self: *Load) [2][]util.QuicProtoClient {
        return .{ self.first.streams.items[1..], self.txns.streams.items[1..57] };
    }

    fn expectRunning(self: *Load) !void {
        for (self.running()) |streams|
            for (streams) |*s| try std.testing.expectError(error.Timeout, s.readPacket(gpa, 1));
    }

    fn close(self: *Load) void {
        self.first.close();
        self.txns.close();
    }
};

fn expectCode(s: *util.QuicProtoClient, query: []const u8, code: []const u8) !void {
    var r = try s.executeAndCollectWithTimeout(gpa, query, util.emptyParams(), 10, 25);
    defer r.deinit(gpa);
    try std.testing.expectEqualStrings(code, r.error_code orelse "none");
}

test "more writers of one graph than statement slots all end" {
    var server = try Server.start(&.{"GEODE_QUIC_STREAM_WORKERS=2"});
    defer server.root.remove();
    defer server.handle.deinit();
    var held: Conn = try .connect(server.handle.port);
    defer held.close();
    try held.login(util.defaultUsername(), util.defaultPassword());
    // A transaction that changed the graph, on a further stream.
    const txn = try held.open();
    var begun = try txn.begin(gpa);
    begun.deinit(gpa);
    try run(txn, "CREATE (:Held {n: 0})");

    const Writer = struct {
        fn work(port: u16, failed: *std.atomic.Value(u32)) void {
            write(port) catch |err| {
                std.debug.print("writer: {s}\n", .{@errorName(err)});
                _ = failed.fetchAdd(1, .acq_rel);
            };
        }
        fn write(port: u16) !void {
            var c: Conn = try .connect(port);
            defer c.close();
            try c.login(util.defaultUsername(), util.defaultPassword());
            const s = try c.open();
            for (0..10) |_| {
                try run(s, "CREATE (:W {n: 1})");
                try run(s, "MATCH (w:W) RETURN count(w) AS n");
            }
        }
    };
    var failed: std.atomic.Value(u32) = .init(0);
    var threads: [8]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Writer.work, .{ server.handle.port, &failed });
    // Its statements never wait for a slot behind those that may wait for it.
    for (0..10) |_| try run(txn, "CREATE (:Held {n: 1})");
    try std.testing.expect(try txn.commit(gpa));
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(u32, 0), failed.load(.acquire));
}

fn run(s: *util.QuicProtoClient, query: []const u8) !void {
    var r = try s.executeAndCollectWithTimeout(gpa, query, util.emptyParams(), 10, 25);
    defer r.deinit(gpa);
    if (r.error_code) |code| {
        std.debug.print("{s}: {s} {s}\n", .{ query, code, r.error_message orelse "" });
        return error.QueryFailed;
    }
}
