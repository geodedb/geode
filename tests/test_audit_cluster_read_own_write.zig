//! Audit 2026-12-22, round 5: a cluster leader answered a write when it was
//! committed, before it was applied to its own store, so a read right after the
//! answer missed the row (57 of 60 times on a one-node cluster). A write is
//! answered after its apply on the leader: every later read there sees it, on
//! the same connection, on another one and over the other transport.
//!
//! CANARY: REQ=REQ-AUDIT-R5-READ-OWN-WRITE; FEATURE="DistributedCluster"; ASPECT=AnswerAfterApply; STATUS=TESTED; TEST=tests/test_audit_cluster_read_own_write.zig; OWNER=distributed; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");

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

fn rows(c: anytype, q: []const u8) !usize {
    var r = try c.executeAndCollect(a, q, util.emptyParams(), 10);
    defer r.deinit(a);
    if (r.error_code != null) return error.StatementFailed;
    return r.rows.len;
}

const How = enum { autocommit, transaction };

/// Of `n` writes on `w`, how many a read on `r` misses.
fn missed(w: anytype, r: anytype, tag: []const u8, how: How, n: usize) !usize {
    var out: usize = 0;
    for (0..n) |i| {
        var wb: [96]u8 = undefined;
        var rb: [96]u8 = undefined;
        if (how == .transaction) try run(w, "START TRANSACTION");
        try run(w, try std.fmt.bufPrint(&wb, "CREATE (:{s}{d} {{k: 1}})", .{ tag, i }));
        if (how == .transaction) try run(w, "COMMIT");
        if (try rows(r, try std.fmt.bufPrint(&rb, "MATCH (n:{s}{d}) WHERE n.k = 1 RETURN n.k AS k", .{ tag, i })) != 1) out += 1;
    }
    return out;
}

test "a read on the leader sees every write it answered before" {
    if (!util.grpc_plaintext_served) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var node = try Node.start("audit-r5-own-write", "100000");
    defer node.stop();
    var q1 = try node.quic();
    defer q1.deinit();
    var q2 = try node.quic();
    defer q2.deinit();
    var g1 = try node.grpc();
    defer g1.deinit();
    const n = 60;
    const got = [_]usize{
        try missed(&q1, &q1, "Qa", .autocommit, n),
        try missed(&q1, &q1, "Qt", .transaction, n),
        try missed(&q1, &q2, "Qo", .autocommit, n),
        try missed(&g1, &g1, "Ga", .autocommit, n),
        try missed(&g1, &q1, "Gq", .autocommit, n),
        try missed(&q1, &g1, "Qg", .autocommit, n),
    };
    print("of {d} reads right after a write, missed: QUIC {d}, in a transaction {d}, another connection {d}; gRPC {d}, gRPC then QUIC {d}, QUIC then gRPC {d}\n", .{ n, got[0], got[1], got[2], got[3], got[4], got[5] });
    for (got) |m| try testing.expectEqual(@as(usize, 0), m);
}

test "a read on the leader sees every write it answered before, also while it snapshots its store" {
    if (!util.grpc_plaintext_served) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // The applies wait while the store is copied, and the copy takes the
    // graph's read lock.
    var node = try Node.start("audit-r5-own-write-snap", "25");
    defer node.stop();
    var q1 = try node.quic();
    defer q1.deinit();
    const t0 = nowMs();
    const got = try missed(&q1, &q1, "Sn", .autocommit, 200);
    const took = nowMs() - t0;
    print("snapshots every 25 entries: of 200 reads {d} missed, {d} ms\n", .{ got, took });
    try testing.expectEqual(@as(usize, 0), got);
}

const Writer = struct {
    node: *Node,
    id: usize,
    failed: bool = false,

    fn go(self: *Writer) void {
        self.work() catch {
            self.failed = true;
        };
    }

    fn work(self: *Writer) !void {
        const al = std.heap.smp_allocator;
        var c = try util.QuicProtoClient.connect(al, self.node.quic_addr);
        defer c.deinit();
        var h = try c.hello(al, util.defaultUsername(), util.defaultPassword());
        defer h.deinit(al);
        for (0..per_writer) |i| {
            var b: [96]u8 = undefined;
            var r = try c.executeAndCollect(al, try std.fmt.bufPrint(&b, "CREATE (:Tp {{w: {d}, i: {d}}})", .{ self.id, i }), util.emptyParams(), 10);
            defer r.deinit(al);
            if (r.error_code != null) return error.StatementFailed;
        }
    }
};
const per_writer = 150;

test "writers side by side: every write is there when the last answer came" {
    if (!util.grpc_plaintext_served) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var node = try Node.start("audit-r5-own-write-many", "100000");
    defer node.stop();
    var q = try node.quic();
    defer q.deinit();
    var total: i64 = 0;
    for ([_]usize{ 1, 8 }) |writers| {
        var ws: [8]Writer = undefined;
        var ts: [8]std.Thread = undefined;
        const t0 = nowMs();
        for (0..writers) |i| {
            ws[i] = .{ .node = &node, .id = i };
            ts[i] = try std.Thread.spawn(.{}, Writer.go, .{&ws[i]});
        }
        for (ts[0..writers]) |t| t.join();
        const took = @max(1, nowMs() - t0);
        for (ws[0..writers]) |w| try testing.expect(!w.failed);
        total += @intCast(writers * per_writer);
        var r = try q.executeAndCollect(a, "MATCH (n:Tp) RETURN count(n) AS c", util.emptyParams(), 10);
        defer r.deinit(a);
        print("{d} writers: {d} writes/s\n", .{ writers, @divTrunc(@as(i64, @intCast(writers * per_writer * 1000)), took) });
        try testing.expectEqual(total, r.rows[0][0].int);
    }
}
