//! Audit 2026-12-22, round 6 (N1): a cluster leader evaluated a write against
//! its own store, which can lack committed entries (their applies are held
//! while a snapshot copies the store, or are a moment behind the commit).
//! Eight writers that MERGE the same 60 keys left 81 nodes, and 480
//! acknowledged `v = v + 1` added up to 359. A write is evaluated only once
//! every entry its graph's store lacks is applied
//! (`distributed/write_gate.zig`): the counts are exact with and without
//! snapshots, over QUIC and gRPC, in transactions, in requests of several
//! statements, and when the leader changes meanwhile.
//!
//! CANARY: REQ=REQ-AUDIT-R6-WRITE-GATE; FEATURE="DistributedCluster"; ASPECT=EvaluatedOnAppliedStore; STATUS=TESTED; TEST=tests/test_audit_cluster_write_gate.zig; OWNER=distributed; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");
const fx = @import("audit_cluster_fixture.zig");

const a = testing.allocator;
const print = std.debug.print;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn nowMs() i64 {
    return @intCast(@divTrunc(std.Io.Clock.now(.awake, io()).nanoseconds, std.time.ns_per_ms));
}

const Node = struct {
    root: scratch.ScratchDir,
    data: []u8,
    quic_addr: []u8,
    grpc_addr: []u8,
    handle: util.ServerHandle,

    /// A cluster of one node: the leader of itself.
    fn start(name: []const u8, snapshot_entries: []const u8) !Node {
        var root = try scratch.ScratchDir.create(name);
        errdefer root.remove();
        const data = try std.fs.path.join(a, &.{ root.path(), "data" });
        errdefer a.free(data);
        const quic_addr = try util.formatAddr(a, try util.getRandomPort());
        errdefer a.free(quic_addr);
        const grpc_addr = try util.formatAddr(a, try util.getRandomTcpPort());
        errdefer a.free(grpc_addr);
        {
            // Constraints are not replicated: this one is from before the
            // cluster was formed.
            var alone = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", quic_addr, "--data-dir", data }, &.{});
            defer alone.deinit();
            try util.waitForServerReady(a, quic_addr, 30_000);
            var c = try util.QuicProtoClient.connect(a, quic_addr);
            defer c.deinit();
            var h = try c.hello(a, util.defaultUsername(), util.defaultPassword());
            defer h.deinit(a);
            try run(&c, "CREATE GRAPH gu");
            try run(&c, "USE GRAPH gu; CREATE CONSTRAINT gu_k FOR (n:U) REQUIRE n.k IS UNIQUE");
        }
        var b1: [40]u8 = undefined;
        var b2: [60]u8 = undefined;
        const env = try std.mem.concat(a, []const u8, &.{ util.TestEnv.grpcPlaintext(), &.{
            "GEODE_CLUSTER_TOKEN=audit-r5-read-own-write-token-0123456789",
            "GEODE_NODE_ID=1",
            "GEODE_CLUSTER_LISTEN_ADDRESS=127.0.0.1",
            try std.fmt.bufPrint(&b1, "GEODE_CLUSTER_PORT={d}", .{try util.getRandomPort()}),
            try std.fmt.bufPrint(&b2, "GEODE_RAFT_SNAPSHOT_ENTRIES={s}", .{snapshot_entries}),
        } });
        defer a.free(env);
        var handle = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", quic_addr, "--listen-grpc", grpc_addr, "--data-dir", data }, env);
        errdefer handle.deinit();
        try util.waitForServerReady(a, quic_addr, 30_000);
        var n: Node = .{ .root = root, .data = data, .quic_addr = quic_addr, .grpc_addr = grpc_addr, .handle = handle };
        var c = try n.quic();
        defer c.deinit();
        // Until it leads itself.
        const deadline = nowMs() + 30_000;
        while (true) {
            run(&c, "CREATE (:Ready {k: 1})") catch |err| {
                if (nowMs() > deadline) return err;
                std.Io.sleep(io(), .{ .nanoseconds = 200 * std.time.ns_per_ms }, .awake) catch {};
                continue;
            };
            return n;
        }
    }

    fn stop(self: *Node) void {
        self.handle.deinit();
        a.free(self.quic_addr);
        a.free(self.grpc_addr);
        a.free(self.data);
        self.root.remove();
    }

    fn quic(self: *Node) !util.QuicProtoClient {
        var c = try util.QuicProtoClient.connect(a, self.quic_addr);
        errdefer c.deinit();
        var h = try c.hello(a, util.defaultUsername(), util.defaultPassword());
        defer h.deinit(a);
        return if (h.success) c else error.HelloRefused;
    }

    fn grpc(self: *Node) !util.GrpcProtoClient {
        var c = try util.GrpcProtoClient.connect(a, self.grpc_addr);
        errdefer c.deinit();
        var h = try c.hello(a, util.defaultUsername(), util.defaultPassword());
        defer h.deinit(a);
        return if (h.success) c else error.HelloRefused;
    }
};

fn run(c: anytype, q: []const u8) !void {
    var r = try c.executeAndCollect(a, q, util.emptyParams(), 10);
    defer r.deinit(a);
    if (r.error_code) |code| {
        print("{s}: {s} {s}\n", .{ q, code, r.error_message orelse "" });
        return error.StatementFailed;
    }
}

fn sleepMs(ms: u64) void {
    std.Io.sleep(io(), .{ .nanoseconds = ms * std.time.ns_per_ms }, .awake) catch {};
}

fn intOf(c: anytype, q: []const u8) !i64 {
    var r = try c.executeAndCollect(a, q, util.emptyParams(), 10);
    defer r.deinit(a);
    if (r.error_code != null or r.rows.len != 1) return error.StatementFailed;
    return r.rows[0][0].int;
}

/// What each writer repeats.
const Kind = enum {
    /// MERGE of keys 0..n, the same ones in every writer.
    merge,
    /// `v = v + 1` on one node.
    add,
    /// The same, as a statement of an explicit transaction.
    add_txn,
    /// One request of two such statements.
    add_twice,
    /// CREATE of keys 0..n, the same ones in every writer, under a UNIQUE
    /// constraint.
    unique,
};
const add_q = "MATCH (n:Cnt {k: 1}) SET n.v = n.v + 1";

const Target = struct { addr: []const u8, user: []const u8, pw: []const u8, grpc: bool = false };

const Racer = struct {
    to: Target,
    kind: Kind,
    n: usize,
    ok: usize = 0,
    refused: usize = 0,
    /// Answers that do not say whether the write is stored.
    unknown: usize = 0,
    slowest_ms: i64 = 0,
    failed: ?anyerror = null,
    left: *std.atomic.Value(usize),

    fn go(self: *Racer) void {
        defer _ = self.left.fetchSub(1, .acq_rel);
        (if (self.to.grpc) self.work(util.GrpcProtoClient) else self.work(util.QuicProtoClient)) catch |err| {
            self.failed = err;
        };
    }

    /// `never`: refused for good, a retry does not help (0A000).
    const Answer = enum { ok, refused, unknown, never };

    fn one(c: anytype, q: []const u8) !Answer {
        const al = std.heap.smp_allocator;
        var r = try c.executeAndCollect(al, q, util.emptyParams(), 10);
        defer r.deinit(al);
        const code = r.error_code orelse return .ok;
        if (std.mem.eql(u8, code, "40001")) return .refused;
        if (std.mem.eql(u8, code, "0A000")) return .never;
        if (std.mem.eql(u8, code, "08006") or std.mem.eql(u8, code, "40003")) return .unknown;
        print("{s}: {s} {s}\n", .{ q, code, r.error_message orelse "" });
        return error.StatementFailed;
    }

    fn work(self: *Racer, comptime Client: type) !void {
        const al = std.heap.smp_allocator;
        var c = try Client.connect(al, self.to.addr);
        defer c.deinit();
        var h = try c.hello(al, self.to.user, self.to.pw);
        defer h.deinit(al);
        for (0..self.n) |i| {
            var b: [96]u8 = undefined;
            const q = switch (self.kind) {
                .merge => try std.fmt.bufPrint(&b, "MERGE (:K {{k: {d}}})", .{i}),
                .add, .add_txn => add_q,
                .add_twice => add_q ++ "; " ++ add_q,
                .unique => try std.fmt.bufPrint(&b, "USE GRAPH gu; CREATE (:U {{k: {d}}})", .{i}),
            };
            const t0 = nowMs();
            if (self.kind == .add_txn and try one(&c, "START TRANSACTION") != .ok) return error.StatementFailed;
            const got = try one(&c, q);
            if (self.kind == .add_txn) _ = try one(&c, if (got == .ok) "COMMIT" else "ROLLBACK");
            self.slowest_ms = @max(self.slowest_ms, nowMs() - t0);
            switch (got) {
                .ok => self.ok += 1,
                .refused => self.refused += 1,
                .unknown => self.unknown += 1,
                .never => if (self.kind == .unique) {
                    self.refused += 1;
                } else return error.StatementFailed,
            }
        }
    }
};

const Outcome = struct { ok: i64, refused: i64, unknown: i64, slowest_ms: i64, took_ms: i64 };

/// `writers` at once on `to`; `midway` (a cluster's leader change) runs once
/// a quarter of a second in. The nodes' output is read meanwhile.
fn race(to: Target, kind: Kind, writers: usize, each: usize, cluster: ?*fx.Cluster, midway: ?*const fn (*fx.Cluster) anyerror!void) !Outcome {
    var left: std.atomic.Value(usize) = .init(writers);
    var rs: [8]Racer = undefined;
    var ts: [8]std.Thread = undefined;
    const t0 = nowMs();
    for (rs[0..writers], ts[0..writers]) |*r, *t| {
        r.* = .{ .to = to, .kind = kind, .n = each, .left = &left };
        t.* = try std.Thread.spawn(.{}, Racer.go, .{r});
    }
    var midway_err: ?anyerror = null;
    var done_midway = midway == null;
    while (left.load(.acquire) > 0) : (sleepMs(5)) {
        const c = cluster orelse continue;
        c.drain();
        if (!done_midway and nowMs() - t0 > 250) {
            done_midway = true;
            midway.?(c) catch |err| {
                midway_err = err;
            };
        }
    }
    for (ts[0..writers]) |t| t.join();
    if (midway_err) |err| return err;
    var out: Outcome = .{ .ok = 0, .refused = 0, .unknown = 0, .slowest_ms = 0, .took_ms = nowMs() - t0 };
    for (rs[0..writers]) |r| {
        if (r.failed) |err| if (midway == null) return err;
        out.ok += @intCast(r.ok);
        out.refused += @intCast(r.refused);
        out.unknown += @intCast(r.unknown);
        out.slowest_ms = @max(out.slowest_ms, r.slowest_ms);
    }
    return out;
}

fn fresh(comptime Client: type, to: Target, q: []const u8) !i64 {
    var c = try Client.connect(a, to.addr);
    defer c.deinit();
    var h = try c.hello(a, to.user, to.pw);
    defer h.deinit(a);
    return intOf(&c, q);
}

/// The nodes MERGE left, or how far the counter is; one line of numbers.
fn exact(what: []const u8, to: Target, c: anytype, kind: Kind, writers: usize, each: usize, cluster: ?*fx.Cluster) !bool {
    try run(c, "MATCH (n:K) DETACH DELETE n");
    try run(c, "MATCH (n:Cnt) SET n.v = 0");
    const o = try race(to, kind, writers, each, cluster, null);
    // Over a new connection: a long race outlasts the server's idle limit
    // (300 s), and `c` was idle meanwhile.
    const count_q = if (kind == .merge) "MATCH (n:K) RETURN count(n) AS c" else "MATCH (n:Cnt) RETURN n.v AS c";
    const got = if (to.grpc) try fresh(util.GrpcProtoClient, to, count_q) else try fresh(util.QuicProtoClient, to, count_q);
    const want: i64 = switch (kind) {
        .merge => @intCast(each),
        .add, .add_txn => o.ok,
        .add_twice => 2 * o.ok,
        .unique => unreachable,
    };
    print("{s}, {s}: {d} writers x {d}: ok {d}, refused {d}, unknown {d}; {d} of {d}; {d} ms, slowest {d} ms\n", .{ what, @tagName(kind), writers, each, o.ok, o.refused, o.unknown, got, want, o.took_ms, o.slowest_ms });
    // No writer starves: none is refused, or waits long.
    return got == want and o.refused == 0 and o.unknown == 0 and o.slowest_ms < 10_000;
}

fn oneNode(name: []const u8, what: []const u8, snapshot_entries: []const u8) !void {
    if (!util.grpc_plaintext_served) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var node = try Node.start(name, snapshot_entries);
    defer node.stop();
    var q = try node.quic();
    defer q.deinit();
    try run(&q, "CREATE (:Cnt {k: 1, v: 0})");
    var wrong: usize = 0;
    for ([_]bool{ false, true }) |grpc| {
        const to: Target = .{ .addr = if (grpc) node.grpc_addr else node.quic_addr, .user = util.defaultUsername(), .pw = util.defaultPassword(), .grpc = grpc };
        var b: [96]u8 = undefined;
        const w = try std.fmt.bufPrint(&b, "{s}, {s}", .{ what, if (grpc) "gRPC" else "QUIC" });
        inline for (.{ Kind.merge, Kind.add, Kind.add_txn, Kind.add_twice }) |kind| {
            if (!try exact(w, to, &q, kind, 8, 60, null)) wrong += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "writers side by side count exactly" {
    try oneNode("audit-r6-gate", "no snapshot", "100000");
}

test "writers side by side count exactly while the store is snapshotted every 25 entries" {
    try oneNode("audit-r6-gate-snap", "a snapshot every 25 entries", "25");
}

test "writers side by side count exactly past the default snapshot limit" {
    if (!util.grpc_plaintext_served) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var node = try Node.start("audit-r6-gate-default", "10000");
    defer node.stop();
    var q = try node.quic();
    defer q.deinit();
    try run(&q, "CREATE (:Cnt {k: 1, v: 0})");
    const to: Target = .{ .addr = node.quic_addr, .user = util.defaultUsername(), .pw = util.defaultPassword() };
    try testing.expect(try exact("one node, past 10,000 entries", to, &q, .add, 8, 1300, null));
    // One writer lost updates too, on 0.8.27 every second one.
    try testing.expect(try exact("one node", to, &q, .add, 1, 480, null));
}

// A constraint is not checked where a replicated write is applied, so the
// leader refuses every one to a graph with a UNIQUE rule: none can break it.
test "a graph with a UNIQUE key takes no replicated write, so none is there twice" {
    if (!util.grpc_plaintext_served) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var node = try Node.start("audit-r6-gate-unique", "25");
    defer node.stop();
    var q = try node.quic();
    defer q.deinit();
    const o = try race(.{ .addr = node.quic_addr, .user = util.defaultUsername(), .pw = util.defaultPassword() }, .unique, 8, 60, null, null);
    const nodes = try intOf(&q, "USE GRAPH gu; MATCH (n:U) RETURN count(n) AS c");
    const keys = try intOf(&q, "USE GRAPH gu; MATCH (n:U) RETURN count(DISTINCT n.k) AS c");
    print("UNIQUE: ok {d}, refused {d}: {d} nodes, {d} keys\n", .{ o.ok, o.refused, nodes, keys });
    try testing.expectEqual(@as(i64, 480), o.refused);
    try testing.expectEqual(@as(i64, 0), nodes);
}

/// The refusal of `q`: its SQLSTATE and the name its message starts with.
fn expectRefusal(c: anytype, what: []const u8, q: []const u8, code: []const u8, name: []const u8, says: []const u8) !void {
    var r = try c.executeAndCollect(a, q, util.emptyParams(), 10);
    defer r.deinit(a);
    const got = r.error_code orelse "none";
    const msg = r.error_message orelse "";
    print("{s}: {s}: {s} {s}\n", .{ what, q[0..@min(q.len, 60)], got, msg });
    if (!std.mem.eql(u8, got, code) or std.mem.indexOf(u8, msg, name) == null or std.mem.indexOf(u8, msg, says) == null) g_wrong += 1;
}
var g_wrong: usize = 0;

const many = blk: {
    var q: []const u8 = "CREATE (:Many)";
    for (0..40) |_| q = q ++ ", (:Many)";
    break :blk q;
};

fn permanentRefusals(what: []const u8, c: anytype) !void {
    const name = "ClusterWriteNotReplicable";
    for ([_]bool{ false, true }) |txn| {
        for ([_][3][]const u8{
            .{ "gu", "CREATE (:U {k: 1})", "constraint" },
            .{ "default", "MERGE (x:P1 {id: 1})-[:R]->(y:P2 {id: 1})", "CLUSTER_WRITES.md" },
            .{ "default", "MATCH (x:Ready) CREATE (x)-[:R]->(:P1 {id: 1})", "CLUSTER_WRITES.md" },
            .{ "default", many, "smaller" },
        }) |case| {
            var b: [40]u8 = undefined;
            try run(c, try std.fmt.bufPrint(&b, "USE GRAPH {s}", .{case[0]}));
            if (txn) try run(c, "START TRANSACTION");
            try expectRefusal(c, what, case[1], "0A000", name, case[2]);
            if (txn) try run(c, "ROLLBACK");
        }
    }
    try run(c, "USE GRAPH default");
    try expectRefusal(c, what, "CREATE INDEX r6_i FOR (n:P1) ON (n.id)", "0A000", name, "CLUSTER_WRITES.md");
    for ([_][]const u8{ "P1", "P2", "Many" }) |label| {
        var b: [60]u8 = undefined;
        try testing.expectEqual(@as(i64, 0), try intOf(c, try std.fmt.bufPrint(&b, "MATCH (n:{s}) RETURN count(n) AS c", .{label})));
    }
}

// CANARY: REQ=REQ-AUDIT-R6-REFUSAL-CODE; FEATURE="DistributedCluster"; ASPECT=PermanentRefusalSqlstate; STATUS=TESTED; TEST=tests/test_audit_cluster_write_gate.zig; OWNER=distributed; UPDATED=2026-12-24
test "refusal codes: 0A000 for what no retry cures, 40001 for the wrong node" {
    if (!util.grpc_plaintext_served) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    g_wrong = 0;
    {
        var node = try Node.start("audit-r6-refusals", "10000");
        defer node.stop();
        var q = try node.quic();
        defer q.deinit();
        try permanentRefusals("QUIC", &q);
        var g = try node.grpc();
        defer g.deinit();
        try permanentRefusals("gRPC", &g);
    }
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var c = try fx.setup(arena.allocator(), threaded.io(), true);
    defer c.deinit();
    for (0..3) |i| try c.spawn(i);
    for (0..3) |i| try c.waitUp(i);
    const follower = (try c.waitLeader() + 1) % 3;
    var q = try util.QuicProtoClient.connect(a, try c.clientAddr(follower));
    defer q.deinit();
    var h = try q.hello(a, "geode", fx.ADMIN_PW);
    defer h.deinit(a);
    try expectRefusal(&q, "follower", "CREATE INDEX r6_i FOR (n:P1) ON (n.id)", "40001", "ClusterNotLeader", "leader");
    try testing.expectEqual(@as(usize, 0), g_wrong);
}

test "three nodes: writers side by side count exactly past the default snapshot limit" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var c = try fx.setup(arena.allocator(), threaded.io(), true);
    defer c.deinit();
    c.snapshot_entries = "10000";
    for (0..3) |i| try c.spawn(i);
    for (0..3) |i| try c.waitUp(i);
    try fx.lead(&c, "CREATE (:Cnt {{k: 1, v: 0}})", .{});
    const to: Target = .{ .addr = try c.clientAddr(try c.waitLeader()), .user = "geode", .pw = fx.ADMIN_PW };
    var q = try util.QuicProtoClient.connect(a, to.addr);
    defer q.deinit();
    var h = try q.hello(a, to.user, to.pw);
    defer h.deinit(a);
    try testing.expect(try exact("three nodes, past 10,000 entries", to, &q, .add, 8, 1300, &c));
    try testing.expect(try exact("three nodes, past 10,000 entries", to, &q, .merge, 8, 60, &c));
}

/// What eight writers on the next leader were answered, from the moment it
/// says it leads (the writers of the killed one still wait for theirs).
var on_next: Outcome = undefined;

fn killLeader(c: *fx.Cluster) anyerror!void {
    c.kill(try c.waitLeader());
    const next = try c.waitLeader();
    on_next = try race(.{ .addr = try c.clientAddr(next), .user = "geode", .pw = fx.ADMIN_PW }, .add, 8, 40, c, null);
}

test "three nodes: the counts are exact, and a new leader counts on from the old one" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var c = try fx.setup(arena.allocator(), threaded.io(), true);
    defer c.deinit();
    c.snapshot_entries = "25";
    for (0..3) |i| try c.spawn(i);
    for (0..3) |i| try c.waitUp(i);
    try fx.lead(&c, "CREATE (:Cnt {{k: 1, v: 0}})", .{});
    var wrong: usize = 0;
    {
        const l = try c.waitLeader();
        const to: Target = .{ .addr = try c.clientAddr(l), .user = "geode", .pw = fx.ADMIN_PW };
        var q = try util.QuicProtoClient.connect(a, to.addr);
        defer q.deinit();
        var h = try q.hello(a, to.user, to.pw);
        defer h.deinit(a);
        inline for (.{ Kind.merge, Kind.add, Kind.add_twice }) |kind| {
            if (!try exact("three nodes, a snapshot every 25 entries", to, &q, kind, 8, 60, &c)) wrong += 1;
        }
    }
    // The leader is killed under eight writers; eight others go on at once
    // on the next one. What was acknowledged is there, and each write whose
    // outcome is not known counts at most once.
    var ok: i64 = 0;
    var unknown: i64 = 0;
    try fx.lead(&c, "MATCH (n:Cnt) SET n.v = 0", .{});
    for (0..3) |round| {
        const old = try c.waitLeader();
        const o = try race(.{ .addr = try c.clientAddr(old), .user = "geode", .pw = fx.ADMIN_PW }, .add, 8, 400, &c, &killLeader);
        ok += o.ok;
        // Each writer's connection broke with at most one answer owed.
        unknown += o.unknown + 8;
        ok += on_next.ok;
        unknown += on_next.unknown;
        const got = blk: {
            var q = try util.QuicProtoClient.connect(a, try c.clientAddr(try c.waitLeader()));
            defer q.deinit();
            var h = try q.hello(a, "geode", fx.ADMIN_PW);
            defer h.deinit(a);
            break :blk try intOf(&q, "MATCH (n:Cnt) RETURN n.v AS c");
        };
        print("leader change {d}: acknowledged {d} so far, not known {d}: v {d}\n", .{ round + 1, ok, unknown, got });
        if (got < ok or got > ok + unknown) wrong += 1;
        try c.spawn(old);
        try c.waitUp(old);
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}
