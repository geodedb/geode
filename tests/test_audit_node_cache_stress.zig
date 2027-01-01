// No acknowledged write is lost or applied to an old copy when the caches
// evict all the time.
//
// `geode serve` with one resident node, edge and adjacency list a shard, a
// writer and a scanning reader on each of six graphs, two writers on a
// seventh, and one client that creates users. Each writer keeps what every
// acknowledged statement left; the server's answers are compared with it at
// the end, after SIGKILL and after a clean restart. No write may fail.
//
// CANARY: REQ=REQ-NODE-CACHE-WRITE-PIN; FEATURE="BoundedNodeMirror"; ASPECT=AcknowledgedWrites; STATUS=TESTED; TEST=tests/test_audit_node_cache_stress.zig; OWNER=storage; UPDATED=2026-12-23

const std = @import("std");
const geode_test_bin = @import("geode_test_bin");
const testing = std.testing;
const util = @import("proto_test_util.zig");
const harness = @import("node_scan_stream_harness.zig");

const A = std.heap.smp_allocator;
const WRITERS = 8;
const GRAPHS = 7;
const KEYS = 24;
const RUN_MS = 45_000;
const ENV = [_][]const u8{ "GEODE_NODE_CACHE_ENTRIES=64", "GEODE_EDGE_CACHE_ENTRIES=64", "GEODE_ADJ_CACHE_ENTRIES=64" };
const USER_PASSWORD = "Correct Horse Battery Staple 6647";

fn nowMs() u64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds, std.time.ns_per_ms));
}

const Server = struct { handle: util.ServerHandle, addr: []const u8 };

fn startServer(aa: std.mem.Allocator, data_dir: []const u8) !Server {
    const addr = try util.formatAddr(aa, try util.getRandomPort());
    var handle = try util.spawnServer(A, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir }, try std.mem.concat(aa, []const u8, &.{ util.TestEnv.grpcPlaintext(), &ENV }));
    errdefer handle.deinit();
    try util.waitForServerReady(A, addr, 180_000);
    return .{ .handle = handle, .addr = addr };
}

fn login(addr: []const u8, user: []const u8, password: []const u8) !util.QuicProtoClient {
    var c = try util.QuicProtoClient.connect(A, addr);
    errdefer c.deinit();
    var hello = try c.hello(A, user, password);
    defer hello.deinit(A);
    if (!hello.success) return error.HelloFailed;
    return c;
}

/// Prints and fails on an error answer.
fn exec(c: *util.QuicProtoClient, q: []const u8) !util.ExecResult {
    var r = try c.executeAndCollectWithTimeout(A, q, util.emptyParams(), 1000, 60);
    if (r.error_code) |code| {
        std.debug.print("  {s}\n    {s}: {s}\n", .{ q[0..@min(q.len, 120)], code, r.error_message orelse "" });
        r.deinit(A);
        return error.StatementFailed;
    }
    return r;
}

fn must(c: *util.QuicProtoClient, comptime fmt: []const u8, args: anytype) !void {
    var buf: [512]u8 = undefined;
    var r = try exec(c, try std.fmt.bufPrint(&buf, fmt, args));
    r.deinit(A);
}

/// What the acknowledged writes left of a key.
const Key = struct {
    exists: bool = false,
    v: ?i64 = null,
    w: ?i64 = null,
    extra: bool = false,
    /// Edges to the writer's hub, and the last one's property.
    edges: i64 = 0,
    e: ?i64 = null,
    /// A write of it failed, which is reported at once: its state is open.
    failed: bool = false,
};

const Writer = struct {
    id: usize,
    addr: []const u8,
    until: u64,
    keys: [KEYS]Key = @splat(.{}),
    writes: usize = 0,
    failures: usize = 0,
    broken: ?anyerror = null,

    fn graph(self: *const Writer) usize {
        return @min(self.id, GRAPHS - 1);
    }

    fn open(self: *const Writer, addr: []const u8) !util.QuicProtoClient {
        var c = try login(addr, util.defaultUsername(), util.defaultPassword());
        errdefer c.deinit();
        try must(&c, "USE GRAPH g{d}", .{self.graph()});
        return c;
    }

    fn run(self: *Writer) void {
        self.loop() catch |err| {
            self.broken = err;
        };
    }

    fn loop(self: *Writer) !void {
        var c = try self.open(self.addr);
        defer c.deinit();
        var prng = std.Random.DefaultPrng.init(0x5eed + self.id);
        const rnd = prng.random();
        try must(&c, "CREATE (:Hub {{o: {d}}})", .{self.id});
        while (nowMs() < self.until) {
            const k = rnd.uintLessThan(usize, KEYS);
            const key = &self.keys[k];
            if (key.failed) continue;
            var next = key.*;
            if (self.write(&c, k, &next, rnd.uintLessThan(u8, 12))) |_| {
                key.* = next;
                self.writes += 1;
            } else |err| {
                if (err != error.StatementFailed) return err;
                key.failed = true;
                self.failures += 1;
            }
        }
    }

    fn write(self: *Writer, c: *util.QuicProtoClient, k: usize, key: *Key, op: u8) !void {
        const o = self.id;
        const n: i64 = @intCast(self.writes + 1);
        if (!key.exists) {
            key.* = .{ .exists = true, .v = n };
            return switch (op % 3) {
                0 => must(c, "CREATE (:W {{o: {d}, k: {d}, v: {d}}})", .{ o, k, n }),
                1 => must(c, "MERGE (n:W {{o: {d}, k: {d}}}) ON CREATE SET n.v = {d}", .{ o, k, n }),
                else => must(c, "CREATE (n:W {{o: {d}, k: {d}}}) SET n.v = {d}", .{ o, k, n }),
            };
        }
        switch (op) {
            0, 1, 2 => {
                key.v = n;
                try must(c, "MATCH (n:W {{o: {d}, k: {d}}}) SET n.v = {d}", .{ o, k, n });
            },
            3 => {
                key.v = null;
                try must(c, "MATCH (n:W {{o: {d}, k: {d}}}) REMOVE n.v", .{ o, k });
            },
            4 => {
                key.v = n;
                key.w = null;
                try must(c, "MATCH (n:W {{o: {d}, k: {d}}}) SET n = {{o: {d}, k: {d}, v: {d}}}", .{ o, k, o, k, n });
            },
            5 => {
                key.w = n;
                try must(c, "MERGE (n:W {{o: {d}, k: {d}}}) ON MATCH SET n.w = {d} ON CREATE SET n.v = -1", .{ o, k, n });
            },
            6 => {
                key.extra = true;
                try must(c, "MATCH (n:W {{o: {d}, k: {d}}}) SET n:Extra", .{ o, k });
            },
            7 => {
                key.extra = false;
                try must(c, "MATCH (n:W {{o: {d}, k: {d}}}) REMOVE n:Extra", .{ o, k });
            },
            8 => {
                if (key.edges > 0) return;
                key.edges = 1;
                key.e = n;
                try must(c, "MATCH (n:W {{o: {d}, k: {d}}}), (h:Hub {{o: {d}}}) CREATE (n)-[:R {{e: {d}}}]->(h)", .{ o, k, o, n });
            },
            9 => {
                if (key.edges == 0) return;
                key.e = n;
                try must(c, "MATCH (n:W {{o: {d}, k: {d}}})-[r:R]->() SET r.e = {d}", .{ o, k, n });
            },
            10 => {
                if (key.edges == 0) return;
                key.e = null;
                try must(c, "MATCH (n:W {{o: {d}, k: {d}}})-[r:R]->() REMOVE r.e", .{ o, k });
            },
            else => {
                key.* = .{};
                try must(c, "MATCH (n:W {{o: {d}, k: {d}}}) DETACH DELETE n", .{ o, k });
            },
        }
    }

    fn opt(v: util.TestValue) ?i64 {
        return if (v == .int) v.int else null;
    }

    /// The number of keys whose state is not what the acknowledged writes left.
    fn wrong(self: *const Writer, addr: []const u8, when: []const u8) !usize {
        var c = try self.open(addr);
        defer c.deinit();
        var n_wrong: usize = 0;
        for (self.keys, 0..) |want, k| {
            if (want.failed) continue;
            var got = Key{};
            var copies: usize = 0;
            var buf: [256]u8 = undefined;
            {
                var r = try exec(&c, try std.fmt.bufPrint(&buf, "MATCH (n:W {{o: {d}, k: {d}}}) RETURN n.v, n.w", .{ self.id, k }));
                defer r.deinit(A);
                copies = r.rows.len;
                got.exists = copies > 0;
                if (copies > 0) {
                    got.v = opt(r.rows[0][0]);
                    got.w = opt(r.rows[0][1]);
                }
            }
            {
                var r = try exec(&c, try std.fmt.bufPrint(&buf, "MATCH (n:Extra {{o: {d}, k: {d}}}) RETURN n.k", .{ self.id, k }));
                defer r.deinit(A);
                got.extra = r.rows.len > 0;
                if (r.rows.len > 1) copies = r.rows.len;
            }
            {
                var r = try exec(&c, try std.fmt.bufPrint(&buf, "MATCH (h:Hub {{o: {d}}})<-[r:R]-(n:W) WHERE n.k = {d} RETURN r.e", .{ self.id, k }));
                defer r.deinit(A);
                got.edges = @intCast(r.rows.len);
                if (r.rows.len > 0) got.e = opt(r.rows[0][0]);
            }
            if (copies == @intFromBool(want.exists) and std.meta.eql(want, got)) continue;
            n_wrong += 1;
            std.debug.print("  {s}: writer {d} key {d}: {d} nodes\n    acknowledged {any}\n    stored       {any}\n", .{ when, self.id, k, copies, want, got });
        }
        return n_wrong;
    }
};

const Reader = struct {
    addr: []const u8,
    graph: usize,
    until: u64,
    reads: usize = 0,
    failures: usize = 0,

    fn run(self: *Reader) void {
        self.loop() catch {
            self.failures += 1;
        };
    }

    fn loop(self: *Reader) !void {
        var c = try login(self.addr, util.defaultUsername(), util.defaultPassword());
        defer c.deinit();
        try must(&c, "USE GRAPH g{d}", .{self.graph});
        while (nowMs() < self.until) : (self.reads += 1) {
            try must(&c, "MATCH (n:W) WHERE n.v > 0 RETURN n.k, n.v", .{});
            try must(&c, "MATCH (n:W)-[r:R]->(h) RETURN n.k, r.e, h.o", .{});
        }
    }
};

const Users = struct {
    addr: []const u8,
    until: u64,
    made: usize = 0,
    failures: usize = 0,

    fn run(self: *Users) void {
        self.loop() catch {
            self.failures += 1;
        };
    }

    fn loop(self: *Users) !void {
        var c = try login(self.addr, util.defaultUsername(), util.defaultPassword());
        defer c.deinit();
        while (nowMs() < self.until and self.made < 60) : (self.made += 1) {
            try must(&c, "CREATE USER cache_user{d} SET PASSWORD '{s}'", .{ self.made, USER_PASSWORD });
        }
    }

    fn lost(self: *const Users, addr: []const u8, when: []const u8) usize {
        var n: usize = 0;
        for (0..self.made) |i| {
            var name: [32]u8 = undefined;
            const user = std.fmt.bufPrint(&name, "cache_user{d}", .{i}) catch unreachable;
            var c = login(addr, user, USER_PASSWORD) catch |err| {
                std.debug.print("  {s}: {s} cannot log in: {s}\n", .{ when, user, @errorName(err) });
                n += 1;
                continue;
            };
            c.deinit();
        }
        return n;
    }
};

test "every acknowledged write is there with caches that evict all the time, live and after restarts" {
    var arena = std.heap.ArenaAllocator.init(A);
    defer arena.deinit();
    const aa = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_dir = try harness.tmpDirRealpathAlloc(aa, &tmp.sub_path);
    var server = try startServer(aa, data_dir);
    var up = true;
    defer if (up) server.handle.deinit();
    {
        var c = try login(server.addr, util.defaultUsername(), util.defaultPassword());
        defer c.deinit();
        for (0..GRAPHS) |g| try must(&c, "CREATE GRAPH g{d}", .{g});
    }

    const until = nowMs() + RUN_MS;
    var writers: [WRITERS]Writer = undefined;
    var readers: [GRAPHS]Reader = undefined;
    var users = Users{ .addr = server.addr, .until = until };
    var threads: [WRITERS + GRAPHS + 1]std.Thread = undefined;
    for (&writers, 0..) |*w, i| {
        w.* = .{ .id = i, .addr = server.addr, .until = until };
        threads[i] = try std.Thread.spawn(.{}, Writer.run, .{w});
    }
    for (&readers, 0..) |*r, i| {
        r.* = .{ .addr = server.addr, .graph = i, .until = until };
        threads[WRITERS + i] = try std.Thread.spawn(.{}, Reader.run, .{r});
    }
    threads[WRITERS + GRAPHS] = try std.Thread.spawn(.{}, Users.run, .{&users});
    for (threads) |t| t.join();

    var writes: usize = 0;
    var failures: usize = users.failures;
    for (&writers) |*w| {
        writes += w.writes;
        failures += w.failures;
        if (w.broken) |err| {
            std.debug.print("  writer {d} stopped: {s}\n", .{ w.id, @errorName(err) });
            failures += 1;
        }
    }
    var reads: usize = 0;
    for (readers) |r| {
        reads += r.reads;
        failures += r.failures;
    }
    std.debug.print("{d} acknowledged writes, {d} users, {d} reads, {d} failed statements\n", .{ writes, users.made, reads, failures });

    var wrong: usize = 0;
    for ([_][]const u8{ "live", "after SIGKILL", "after a clean restart" }, 0..) |when, round| {
        if (round > 0) {
            up = false;
            if (round == 1) server.handle.deinit() else _ = server.handle.stopGracefully(120_000);
            server = try startServer(aa, data_dir);
            up = true;
        }
        var here: usize = users.lost(server.addr, when);
        for (&writers) |*w| here += try w.wrong(server.addr, when);
        std.debug.print("{s}: {d} differences\n", .{ when, here });
        wrong += here;
    }
    // Few writes would show nothing.
    try testing.expect(writes > 500 and users.made > 5);
    try testing.expectEqual(0, failures);
    try testing.expectEqual(0, wrong);
}
