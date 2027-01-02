// I-5 (audit 2026-12-22, round 2): the QUIC COMMIT frame of a transaction that
// wrote a vector answers once the vector is searchable, also while another
// session keeps rebuilding the same index. A real `geode serve`, two clients,
// and CommitRequest frames as a driver sends them.
//
// CANARY: REQ=REQ-AUDIT-I5-COMMIT-VECTOR-WIRE; FEATURE="VectorIndex"; ASPECT=CommitFrameThenKnn; STATUS=TESTED; TEST=tests/test_audit_commit_vector_wire.zig; OWNER=transport; UPDATED=2026-12-22

const std = @import("std");
const builtin = @import("builtin");
const geode_test_bin = @import("geode_test_bin");
const testing = std.testing;
const util = @import("proto_test_util.zig");
const schema = @import("schema");

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const Client = struct {
    c: util.QuicProtoClient,

    fn open(addr: []const u8, pid: std.posix.pid_t) !Client {
        var c = try util.QuicProtoClient.connect(testing.allocator, addr);
        errdefer c.deinit();
        c.watchServerLiveness(pid);
        var hello = try c.hello(testing.allocator, util.defaultUsername(), util.defaultPassword());
        defer hello.deinit(testing.allocator);
        if (!hello.success) return error.HelloRefused;
        return .{ .c = c };
    }

    /// The first column of the only row, null when there is none.
    fn run(self: *Client, comptime fmt: []const u8, args: anytype) !?i64 {
        var buf: [512]u8 = undefined;
        return self.send(try std.fmt.bufPrint(&buf, fmt, args), util.emptyParams());
    }

    /// `query` with the vector parameter $q = [x, y]. The MERGE fast path takes
    /// a parameter and no `vectorf32(...)`.
    fn runWith(self: *Client, query: []const u8, x: usize, y: usize) !?i64 {
        return self.runWithVector(query, try std.fmt.allocPrint(testing.allocator, "[{d}, {d}]", .{ x, y }));
    }

    /// Takes `vector`.
    fn runWithVector(self: *Client, query: []const u8, vector: []const u8) !?i64 {
        const a = testing.allocator;
        var params = util.emptyParams();
        try params.append(a, .{
            .name = try a.dupe(u8, "q"),
            .value = .{ .kind = .{ .ext_val = .{
                .type_name = try a.dupe(u8, "VECTOR_F32"),
                .data = .{ .text = vector },
            } } },
        });
        return self.send(query, params);
    }

    fn send(self: *Client, query: []const u8, params: @TypeOf(util.emptyParams())) !?i64 {
        var res = try self.c.executeAndCollectWithTimeout(testing.allocator, query, params, 100, 60);
        const code = res.error_code;
        res.error_code = null;
        defer res.deinit(testing.allocator);
        defer if (code) |c| testing.allocator.free(c);
        if (code) |c| {
            std.debug.print("'{s}' answered {s}: {s}\n", .{ query, c, res.error_message orelse "" });
            return error.StatementFailed;
        }
        if (res.rows.len == 0 or res.rows[0].len == 0) return null;
        return switch (res.rows[0][0]) {
            .int => |v| v,
            .bool => |v| @intFromBool(v),
            else => null,
        };
    }

    fn begin(self: *Client) !void {
        var b = try self.c.begin(testing.allocator);
        b.deinit(testing.allocator);
    }

    fn commit(self: *Client) !void {
        try self.c.writeMessage(.{ .commit = schema.CommitRequest{ .session_id = "" } });
        var packet = try self.c.readPacket(testing.allocator, 30_000);
        defer packet.deinit(testing.allocator);
        const msg = packet.quic orelse return error.InvalidMessage;
        if (msg != .commit) return error.InvalidMessage;
        if (!msg.commit.success) return error.CommitRefused;
    }

    /// The `k` of the node nearest to [x, y].
    fn nearest(self: *Client, x: usize, y: usize) !?i64 {
        return self.run("MATCH (n:W5) WHERE id(n) IN vector_knn('ew5', vectorf32([{d}.0, {d}.0]), 1, 'l2') RETURN n.k AS k", .{ x, y });
    }
};

const rounds = 25;

/// Session A: each round commits a new vector, then moves it, and asks for it
/// right after each COMMIT.
fn commitThenFind(a: *Client, base: usize) !void {
    for (0..rounds) |i| {
        const k: i64 = @intCast(base + i);
        try a.begin();
        _ = try a.run("CREATE (:W5 {{k: {d}, ew5: vectorf32([{d}.0, 1000.0])}})", .{ k, 10 * k });
        try a.commit();
        try testing.expectEqual(@as(?i64, k), try a.nearest(@intCast(10 * k), 1000));

        try a.begin();
        _ = try a.run("MATCH (n:W5 {{k: {d}}}) SET n.ew5 = vectorf32([{d}.0, 2000.0])", .{ k, 10 * k });
        try a.commit();
        try testing.expectEqual(@as(?i64, k), try a.nearest(@intCast(10 * k), 2000));
    }
}

const Writer = struct {
    client: *Client,
    stop: std.atomic.Value(bool) = .init(false),
    commits: std.atomic.Value(usize) = .init(0),
    failed: ?anyerror = null,

    /// Session B: moves one far-away vector, in a transaction each time, so
    /// each COMMIT rebuilds the index.
    fn loop(self: *Writer) void {
        self.work() catch |err| {
            self.failed = err;
        };
    }

    fn work(self: *Writer) !void {
        while (!self.stop.load(.acquire)) {
            const n = self.commits.load(.monotonic);
            try self.client.begin();
            _ = try self.client.run("MATCH (n:W5 {{k: 0}}) SET n.ew5 = vectorf32([{d}.0, 900000.0])", .{n % 7});
            try self.client.commit();
            _ = self.commits.fetchAdd(1, .release);
        }
    }
};

test "I-5: knn right after the QUIC COMMIT frame finds the committed vector, also while another session writes" {
    // SONNY-6770: raw Linux syscalls (SIGSYS on macOS).
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io(), &cwd_buf);
    const data_dir = try std.fmt.allocPrint(aa, "{s}/.zig-cache/tmp/{s}", .{ cwd_buf[0..cwd_len], &tmp.sub_path });

    const port = try util.getRandomPort();
    const addr = try util.formatAddr(testing.allocator, port);
    defer testing.allocator.free(addr);
    var handle = try util.spawnServer(testing.allocator, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir }, &.{});
    defer handle.deinit();
    try util.waitForServerReady(testing.allocator, addr, 30000);

    var a = try Client.open(addr, handle.child.id.?);
    defer a.c.deinit();
    _ = try a.run("CREATE INDEX w5 ON W5 (ew5) USING vector WITH (metric = 'l2')", .{});
    for (0..64) |i| _ = try a.run("CREATE (:W5 {{k: {d}, ew5: vectorf32([{d}.0, 900000.0])}})", .{ i, i });

    try commitThenFind(&a, 1000);

    var b = try Client.open(addr, handle.child.id.?);
    defer b.c.deinit();
    var writer: Writer = .{ .client = &b };
    const thread = try std.Thread.spawn(.{}, Writer.loop, .{&writer});
    const found = commitThenFind(&a, 2000);
    writer.stop.store(true, .release);
    thread.join();
    try found;
    if (writer.failed) |err| return err;
    std.debug.print("I-5: {d} commits of another session during {d}\n", .{ writer.commits.load(.acquire), 2 * rounds });
    try testing.expect(writer.commits.load(.acquire) > 0);
}

/// One of two sessions that replace the same node's vector at the same time,
/// through the MERGE fast path, which indexes after it let the graph lock go.
const Merger = struct {
    client: *Client,
    x: usize,
    ready: *std.atomic.Value(usize),
    go: *std.atomic.Value(usize),
    failed: ?anyerror = null,

    const rounds_raced = 60;

    fn loop(self: *Merger) void {
        for (1..rounds_raced + 1) |round| {
            while (self.go.load(.acquire) < round) std.atomic.spinLoopHint();
            if (self.failed == null) {
                _ = self.client.runWith("MERGE (n:R8 {k: 1}) SET n.er8 = $q", self.x, round) catch |err| {
                    self.failed = err;
                };
            }
            _ = self.ready.fetchAdd(1, .release);
        }
    }
};

test "PS-8: of two sessions replacing one vector at once, the index holds the one the store holds" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io(), &cwd_buf);
    const data_dir = try std.fmt.allocPrint(aa, "{s}/.zig-cache/tmp/{s}", .{ cwd_buf[0..cwd_len], &tmp.sub_path });
    const port = try util.getRandomPort();
    const addr = try util.formatAddr(testing.allocator, port);
    defer testing.allocator.free(addr);
    var handle = try util.spawnServer(testing.allocator, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir }, &.{});
    defer handle.deinit();
    try util.waitForServerReady(testing.allocator, addr, 30000);

    var clients: [3]Client = undefined;
    for (&clients) |*c| c.* = try Client.open(addr, handle.child.id.?);
    defer for (&clients) |*c| c.c.deinit();
    const main = &clients[2];
    _ = try main.run("CREATE INDEX r8 ON R8 (er8) USING vector WITH (metric = 'l2')", .{});
    _ = try main.run("CREATE (:R8 {{k: 1, er8: vectorf32([0.0, 0.0])}})", .{});
    // Beside each place the vector can be, so an index that has it at the
    // other place answers one of these.
    _ = try main.run("CREATE (:R8 {{k: 2, er8: vectorf32([1000.0, 200.0])}})", .{});
    _ = try main.run("CREATE (:R8 {{k: 3, er8: vectorf32([9000.0, 200.0])}})", .{});

    var ready: std.atomic.Value(usize) = .init(0);
    var go: std.atomic.Value(usize) = .init(0);
    var mergers = [_]Merger{
        .{ .client = &clients[0], .x = 1000, .ready = &ready, .go = &go },
        .{ .client = &clients[1], .x = 9000, .ready = &ready, .go = &go },
    };
    var threads: [2]std.Thread = undefined;
    for (&threads, &mergers) |*t, *m| t.* = try std.Thread.spawn(.{}, Merger.loop, .{m});
    var stale: usize = 0;
    var failed: ?anyerror = null;
    for (1..Merger.rounds_raced + 1) |round| {
        go.store(round, .release);
        while (ready.load(.acquire) < 2 * round) std.atomic.spinLoopHint();
        if (failed != null) continue;
        var at_store: usize = 0;
        for ([_]usize{ 1000, 9000 }) |x| {
            const found = main.run("MATCH (n:R8 {{k: 1}}) WHERE vector_l2(n.er8, vectorf32([{d}.0, {d}.0])) < 1.0 RETURN n.k AS k", .{ x, round }) catch |err| {
                failed = err;
                break;
            };
            if (found == null) continue;
            at_store += 1;
            const near = main.run("MATCH (n:R8) WHERE id(n) IN vector_knn('er8', vectorf32([{d}.0, {d}.0]), 1, 'l2') RETURN n.k AS k", .{ x, round }) catch |err| {
                failed = err;
                break;
            };
            if (near != 1) stale += 1;
        }
        if (failed == null and at_store != 1) failed = error.NodeNotWhereItWasPut;
    }
    for (threads) |t| t.join();
    if (failed) |err| return err;
    for (mergers) |m| if (m.failed) |err| return err;
    std.debug.print("PS-8: {d} of {d} raced overwrites left the index stale\n", .{ stale, Merger.rounds_raced });
    try testing.expectEqual(@as(usize, 0), stale);
}

/// Sessions that replace one node's vector, without a pause.
const Replacer = struct {
    client: *Client,
    first: usize,
    left: *std.atomic.Value(usize),
    failed: ?anyerror = null,

    const dim = 1024;
    const writes = 300;

    fn filled(x: usize) ![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(testing.allocator);
        for (0..dim) |i| try text.print(testing.allocator, "{c}{d}", .{ @as(u8, if (i == 0) '[' else ','), x });
        try text.append(testing.allocator, ']');
        return text.toOwnedSlice(testing.allocator);
    }
    fn loop(self: *Replacer) void {
        defer _ = self.left.fetchSub(1, .release);
        for (0..writes) |i| {
            const vector = filled(100 + (self.first + i) % 5) catch |err| return self.fail(err);
            _ = self.client.runWithVector("MERGE (n:C8 {k: 1}) SET n.ec8 = $q", vector) catch |err| return self.fail(err);
        }
    }
    fn fail(self: *Replacer, err: anyerror) void {
        self.failed = err;
    }
};

test "C-1: a vector that sessions keep replacing is always indexed whole" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io(), &cwd_buf);
    const data_dir = try std.fmt.allocPrint(aa, "{s}/.zig-cache/tmp/{s}", .{ cwd_buf[0..cwd_len], &tmp.sub_path });
    const port = try util.getRandomPort();
    const addr = try util.formatAddr(testing.allocator, port);
    defer testing.allocator.free(addr);
    var handle = try util.spawnServer(testing.allocator, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir }, &.{});
    defer handle.deinit();
    try util.waitForServerReady(testing.allocator, addr, 30000);

    var clients: [5]Client = undefined;
    for (&clients) |*c| c.* = try Client.open(addr, handle.child.id.?);
    defer for (&clients) |*c| c.c.deinit();
    const main = &clients[4];
    _ = try main.run("CREATE INDEX c8 ON C8 (ec8) USING vector WITH (metric = 'l2')", .{});
    _ = try main.runWithVector("MERGE (n:C8 {k: 1}) SET n.ec8 = $q", try Replacer.filled(100));
    // The query is 102 throughout and each vector written is at most 2 off,
    // so 99 is farther than all of them, and nearer than one of them with a
    // single number that is 72 or more off, as in freed memory.
    _ = try main.runWithVector("MERGE (n:C8 {k: 2}) SET n.ec8 = $q", try Replacer.filled(99));

    // Is node 1 the nearest? Without MATCH: a label scan reads the engine
    // beside the MERGEs with no lock, and can fail with 58000 (not the
    // index's read).
    const replaced = (try main.run("MATCH (n:C8 {{k: 1}}) RETURN id(n) AS id", .{})) orelse return error.TestUnexpectedResult;
    const ask = try std.fmt.allocPrint(aa, "RETURN {d} IN vector_knn('ec8', $q, 1, 'l2') AS nearest", .{replaced});
    try testing.expectEqual(@as(?i64, 1), try main.runWithVector(ask, try Replacer.filled(102)));
    try testing.expectEqual(@as(?i64, 0), try main.runWithVector(ask, try Replacer.filled(99)));

    var left: std.atomic.Value(usize) = .init(4);
    var replacers: [4]Replacer = undefined;
    var threads: [4]std.Thread = undefined;
    for (&threads, &replacers, clients[0..4], 0..) |*t, *r, *c, i| {
        r.* = .{ .client = c, .first = i, .left = &left };
        t.* = try std.Thread.spawn(.{}, Replacer.loop, .{r});
    }
    var asked: usize = 0;
    var torn: usize = 0;
    var failed: ?anyerror = null;
    while (left.load(.acquire) > 0) {
        if (failed != null) {
            io().sleep(.fromMilliseconds(5), .awake) catch {};
            continue;
        }
        const near = blk: {
            const q = Replacer.filled(102) catch |err| break :blk err;
            break :blk main.runWithVector(ask, q);
        } catch |err| {
            failed = err;
            continue;
        };
        asked += 1;
        if (near != 1) torn += 1;
    }
    for (threads) |t| t.join();
    if (failed) |err| return err;
    for (replacers) |r| if (r.failed) |err| return err;
    std.debug.print("C-1: {d} of {d} searches met a vector that no session wrote\n", .{ torn, asked });
    try testing.expect(asked > 0);
    try testing.expectEqual(@as(usize, 0), torn);
}

test "PS-8: overwrites through the MERGE fast path compact the index" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = try std.process.currentPath(io(), &cwd_buf);
    const data_dir = try std.fmt.allocPrint(aa, "{s}/.zig-cache/tmp/{s}/data", .{ cwd_buf[0..cwd_len], &tmp.sub_path });
    const port = try util.getRandomPort();
    const addr = try util.formatAddr(testing.allocator, port);
    defer testing.allocator.free(addr);
    const cmd = try std.fmt.allocPrint(aa, "exec '{s}' serve --listen {s} --data-dir '{s}' 2>>'{s}.log'", .{ geode_test_bin.geode_exe, addr, data_dir, data_dir });
    var handle = try util.spawnServer(testing.allocator, &.{ "/bin/sh", "-c", cmd, "--data-dir" }, &.{});
    defer handle.deinit();
    try util.waitForServerReady(testing.allocator, addr, 30000);
    var c = try Client.open(addr, handle.child.id.?);
    defer c.c.deinit();
    _ = try c.run("CREATE INDEX m8 ON M8 (em8) USING vector WITH (metric = 'l2')", .{});
    _ = try c.runWith("MERGE (n:M8 {k: 1}) SET n.em8 = $q", 0, 0);
    const compacted = "Vector index rebuilt after a fast-path write";
    const overwrites = 1024;
    for (1..overwrites + 1) |i| {
        if (i == overwrites) try testing.expectEqual(@as(usize, 0), try countInLog(aa, tmp, compacted));
        _ = try c.runWith("MERGE (n:M8 {k: 1}) SET n.em8 = $q", i, 0);
    }
    try testing.expectEqual(@as(?i64, 1), try c.run("MATCH (n:M8) WHERE id(n) IN vector_knn('em8', vectorf32([{d}.0, 0.0]), 1, 'l2') RETURN n.k AS k", .{overwrites}));
    try testing.expectEqual(@as(usize, 1), try countInLog(aa, tmp, compacted));
}

fn countInLog(aa: std.mem.Allocator, tmp: std.testing.TmpDir, text: []const u8) !usize {
    const log = try tmp.dir.readFileAlloc(io(), "data.log", aa, .limited(64 * 1024 * 1024));
    return std.mem.count(u8, log, text);
}
