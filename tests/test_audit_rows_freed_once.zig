// CANARY: REQ=REQ-AUDIT-ROWS-FREED-ONCE; FEATURE="ExecutionResultOwnership"; ASPECT=LaterPartFails; STATUS=TESTED; TEST=tests/test_audit_rows_freed_once.zig; OWNER=execution; UPDATED=2026-12-24
//! Audit 2026-12-22: when a later part of a query fails, the rows of the part
//! before it are freed once. A chain freed the rows of an aggregating,
//! DISTINCT or limited WITH twice; the WHERE after a CALL { }, a FILTER after
//! an OPTIONAL MATCH, a set operation and the start nodes of a pattern freed
//! what they dropped and then failed, and it was freed again. Each shape is
//! ended by an error of its own, by a refused allocation at every place, and
//! by a CANCEL at every poll, and by a real server over QUIC and gRPC.

const std = @import("std");
const builtin = @import("builtin");
const geode = @import("geode");
const geode_test_bin = @import("geode_test_bin");
const h = @import("statement_leak_harness.zig");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");

const testing = std.testing;
const read_budget = geode.read_budget;

const visible = [_][]const u8{
    "CREATE (:Z {g: 0, k: 0, s: 'a'})-[:R]->(:Y {v: 1})",
    "CREATE (:Z {g: 0, k: 1, s: 'b'})-[:R]->(:Y {v: 2})",
    "CREATE (:Z {g: 1, k: 2, s: 'c'})",
    "CREATE (:Z {g: 1, k: 3, s: 'c'})",
};
const hidden = [_][]const u8{"CREATE (:Z{H} {g: 7, k: 7, s: 'h'})"};

/// Each fails in the part after the one that made or dropped rows.
const failing = [_][]const u8{
    // A stage over the whole table, then a part that fails.
    "MATCH (z:Z) WITH z WITH z.g AS g, count(*) AS c WITH 1 / (g - g) AS d RETURN d",
    "MATCH (z:Z) WITH z WITH DISTINCT z.s AS s, z.g AS g WITH s, 1 / (g - g) AS d RETURN s, d",
    "MATCH (z:Z) WITH z WITH z.s AS s, z.g AS g ORDER BY s SKIP 1 LIMIT 2 WITH s, 1 / (g - g) AS d RETURN s, d",
    "MATCH (z:Z) WITH z.g AS g, count(*) AS c MATCH (w:Z) WHERE 1 / (g - g) = c RETURN w.k",
    "MATCH (z:Z) WITH z.s AS s, z.k AS k ORDER BY 1 / (k - k) RETURN s",
    // NEXT.
    "MATCH (z:Z) RETURN z.g AS g, count(*) AS c NEXT RETURN 1 / (g - g) AS d",
    "MATCH (z:Z) RETURN z.g AS g, z.k AS k NEXT RETURN g, count(*) AS n NEXT RETURN 1 / (g - g) AS d",
    // LET, a FOR.
    "FOR x IN [1, 2] LET a = x, c = count(*), d = a RETURN 1 / (d - d) AS e",
    "FOR x IN [1, 0] LET a = x, b = a, c = count(*) RETURN 1 / a AS q",
    "FOR x IN [1, 2] MATCH (n:Z) WITH x, count(*) AS c MATCH (m:Z) RETURN 1 / (m.k - m.k) AS q",
    "FOR x IN [1, 2] MATCH (n:Z) WITH x, n.g AS g WITH g, count(*) AS c WITH 1 / (g - g) AS q RETURN q",
    "MATCH (n:Z) WITH n.g AS x WITH x, count(*) AS c WITH x, c RETURN 1 / (x - 1) AS q",
    "MATCH (z:Z) WITH z.g AS g, count(*) AS c FOR x IN [1, 2] RETURN 1 / (g - g) AS d",
    // The WHERE after a CALL { }: it drops a row, then fails at the next.
    "CALL { MATCH (z:Z) RETURN z.k AS k } WITH k WHERE 1 / (k - 1) > 5 RETURN k",
    "CALL { MATCH (z:Z) RETURN z.s AS s, z.k AS k ORDER BY k } WITH s, k WHERE 1 / (k - 2) > 5 RETURN s",
    // The FILTER after an OPTIONAL MATCH.
    "MATCH (z:Z) OPTIONAL MATCH (z)-[:R]->(y:Y) FILTER 1 / (z.k - 2) > 5 RETURN z.s, y.v",
    // The operands of a set operation.
    "MATCH (z:Z) RETURN z.g AS g UNION MATCH (z:Z) WITH z.g AS g, count(*) AS c RETURN 1 / (g - g) AS g",
    "MATCH (z:Z) RETURN z.g AS g EXCEPT MATCH (z:Z) WITH z.g AS g, count(*) AS c RETURN 1 / (g - g) AS g",
    // A subquery.
    "MATCH (y:Y) WHERE y.v IN (MATCH (z:Z) WITH z WITH z.g AS g, count(*) AS c WITH 1 / (g - g) AS d RETURN d) RETURN y.v",
};

/// The same places, with an answer.
const answering = [_]h.Case{
    .{ .q = "MATCH (z:Z) WITH z WITH z.g AS g, count(*) AS c WITH g + c AS d RETURN d", .want = &.{ "2", "3" } },
    .{ .q = "MATCH (z:Z) WITH z WITH DISTINCT z.s AS s WITH s || '!' AS t RETURN t", .want = &.{ "'a!'", "'b!'", "'c!'" } },
    .{ .q = "MATCH (z:Z) WITH z WITH z.s AS s ORDER BY s LIMIT 2 WITH s || '!' AS t RETURN t", .want = &.{ "'a!'", "'b!'" } },
    .{ .q = "FOR x IN [1, 2] LET a = x, c = count(*), d = a RETURN c, d", .want = &.{ "1, 1", "1, 2" } },
    .{ .q = "CALL { MATCH (z:Z) RETURN z.s AS s, z.k AS k } WITH s, k WHERE k > 1 RETURN s, k", .want = &.{ "'c', 2", "'c', 3" } },
    .{ .q = "MATCH (z:Z) OPTIONAL MATCH (z)-[:R]->(y:Y) FILTER z.k > 0 RETURN z.s, y.v", .want = &.{ "'b', 2", "'c', null", "'c', null" } },
    // A pattern's start nodes, checked and window-bound.
    .{ .q = "MATCH (z:Z {g: 1}) RETURN z.k", .want = &.{ "2", "3" } },
    .{ .q = "MATCH (z:Z {g: 1}) RETURN z.k LIMIT 100", .want = &.{ "2", "3" } },
    .{ .q = "MATCH (z:Z {g: 0})-[:R]->(y) RETURN z.s, y.v LIMIT 100", .want = &.{ "'a', 1", "'b', 2" } },
    .{ .q = "MATCH (z:Z) RETURN z.s AS s UNION MATCH (z:Z) RETURN z.s || '!' AS s", .want = &.{ "'a'", "'b'", "'c'", "'a!'", "'b!'", "'c!'" } },
    .{ .q = "MATCH (z:Z) RETURN z.s AS s UNION ALL MATCH (z:Z {k: 0}) RETURN z.s AS s", .want = &.{ "'a'", "'b'", "'c'", "'c'", "'a'" } },
    .{ .q = "MATCH (z:Z) RETURN z.s AS s INTERSECT MATCH (z:Z {g: 1}) RETURN z.s AS s", .want = &.{"'c'"} },
    .{ .q = "MATCH (z:Z) RETURN z.s AS s INTERSECT ALL MATCH (z:Z {g: 1}) RETURN z.s AS s", .want = &.{ "'c'", "'c'" } },
    .{ .q = "MATCH (z:Z) RETURN z.s AS s EXCEPT MATCH (z:Z {g: 0}) RETURN z.s AS s", .want = &.{"'c'"} },
    .{ .q = "MATCH (z:Z) RETURN z.s AS s EXCEPT ALL MATCH (z:Z {k: 2}) RETURN z.s AS s", .want = &.{ "'a'", "'b'", "'c'" } },
    // More copies on the right than on the left: the count went below zero.
    .{ .q = "MATCH (z:Z {k: 2}) RETURN z.g AS g EXCEPT ALL MATCH (z:Z) RETURN z.g AS g" },
};

test "a query whose later part fails frees the earlier rows once, in every session" {
    var cases: [failing.len]h.Case = undefined;
    for (failing, &cases) |q, *c| c.* = .{ .q = q, .err = error.DivisionByZero };
    try h.inEveryMode("a later part that fails", &visible, &hidden, &cases);
}

test "the same places answer, set operations with copies among them" {
    try h.inEveryMode("the rows kept", &visible, &hidden, &answering);
}

fn eachQuery(comptime body: fn (*h.Session, []const u8) anyerror!usize) !void {
    var bad: usize = 0;
    for (h.modes) |mode| {
        var s = try h.Session.init(mode);
        defer s.deinit();
        try s.seed(&visible, &hidden);
        for (failing) |q| bad += try body(&s, q);
        for (answering) |c| bad += try body(&s, c.q);
    }
    try testing.expectEqual(0, bad);
}

fn refuseEach(s: *h.Session, q: []const u8) anyerror!usize {
    const r = try h.sweep(s, q, &.{}, 8000);
    if (r.completed and r.leaks.items.len == 0) return 0;
    std.debug.print("[{t}] {s}: {d} runs, completed={}, leaks at {any}\n", .{ s.mode, q, r.runs, r.completed, r.leaks.items[0..@min(8, r.leaks.items.len)] });
    return 1;
}

test "a refused allocation anywhere frees every row once" {
    try eachQuery(refuseEach);
}

var polls: std.atomic.Value(usize) = .init(0);
var cancel_at: usize = 0;
var cancelled: std.atomic.Value(bool) = .init(false);

fn onPoll() void {
    if (polls.fetchAdd(1, .acq_rel) == cancel_at) cancelled.store(true, .release);
}

fn cancelEach(s: *h.Session, q: []const u8) anyerror!usize {
    read_budget.test_on_check = &onPoll;
    defer read_budget.test_on_check = null;
    read_budget.setReadInterrupt(&cancelled);
    defer read_budget.setReadInterrupt(null);
    var bad: usize = 0;
    cancel_at = 0;
    while (cancel_at < 2000) : (cancel_at += 1) {
        polls.store(0, .release);
        cancelled.store(false, .release);
        const o = try h.run(s, .embedded, q, &.{}, false);
        const reached = cancelled.load(.acquire);
        if (o.leaked) {
            std.debug.print("[{t}] {s}: cancelled at poll {d}: leaked\n", .{ s.mode, q, cancel_at });
            bad += 1;
        }
        if (reached and o.err == null) {
            std.debug.print("[{t}] {s}: cancelled at poll {d}: answered\n", .{ s.mode, q, cancel_at });
            bad += 1;
        }
        if (!reached) return bad;
    }
    return bad + 1;
}

test "a CANCEL at any poll frees every row once" {
    try eachQuery(cancelEach);
}

test "a server outlives queries whose later part fails, over QUIC and gRPC" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var root = try scratch.ScratchDir.create("audit-rows-once");
    defer root.remove();
    const addr = try util.formatAddr(a, try util.getRandomPort());
    defer a.free(addr);
    const grpc_addr = try util.formatAddr(a, try util.getRandomTcpPort());
    defer a.free(grpc_addr);
    // Without TLS, which only a test build serves (`grpc_plaintext_served`).
    const with_grpc = util.grpc_plaintext_served;
    const args = [_][]const u8{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", root.path(), "--listen-grpc", grpc_addr };
    var server = try util.spawnServer(a, args[0..if (with_grpc) 8 else 6], &.{"GEODE_GRPC_ALLOW_PLAINTEXT_FALLBACK=1"});
    defer server.deinit();
    try util.waitForServerReady(a, addr, 120_000);
    const pid = server.child.id orelse return error.ServerEnded;

    var quic = try util.QuicProtoClient.connect(a, addr);
    defer quic.deinit();
    var hello = try quic.hello(a, util.defaultUsername(), util.defaultPassword());
    defer hello.deinit(a);
    var grpc: ?util.GrpcProtoClient = if (with_grpc) try util.GrpcProtoClient.connect(a, grpc_addr) else null;
    defer if (grpc) |*g| g.deinit();
    if (grpc) |*g| {
        var greeting = try g.hello(a, util.defaultUsername(), util.defaultPassword());
        greeting.deinit(a);
    }
    for (visible) |q| {
        var r = try quic.executeAndCollectWithTimeout(a, q, util.emptyParams(), 100, 60);
        r.deinit(a);
    }
    for (0..50) |round| {
        for (failing) |q| {
            try asked("quic", quic.executeAndCollectWithTimeout(a, q, util.emptyParams(), 100, 10), &server, pid, round, q, "22012");
            if (grpc) |*g| try asked("grpc", g.executeAndCollect(a, q, util.emptyParams(), 100), &server, pid, round, q, "22012");
        }
        for (answering) |c| {
            try asked("quic", quic.executeAndCollectWithTimeout(a, c.q, util.emptyParams(), 100, 10), &server, pid, round, c.q, null);
            if (grpc) |*g| try asked("grpc", g.executeAndCollect(a, c.q, util.emptyParams(), 100), &server, pid, round, c.q, null);
        }
    }
}

fn asked(over: []const u8, outcome: anyerror!util.ExecResult, server: *util.ServerHandle, pid: std.posix.pid_t, round: usize, q: []const u8, code: ?[]const u8) !void {
    const a = testing.allocator;
    if (outcome) |answer| {
        var r = answer;
        defer r.deinit(a);
        const right = if (code) |want| r.error_code != null and std.mem.eql(u8, want, r.error_code.?) else r.error_code == null;
        if (right and util.processAlive(pid)) return;
        std.debug.print("{s} round {d}: {s}: {s} {s}\n", .{ over, round, q, r.error_code orelse "ran", r.error_message orelse "" });
    } else |err| std.debug.print("{s} round {d}: {s}: {t}\n", .{ over, round, q, err });
    const alive = util.processAlive(pid);
    std.debug.print("the server is {s}\n", .{if (alive) "running" else "gone"});
    if (server.readLogTail(a, 3000)) |tail| {
        defer a.free(tail);
        std.debug.print("{s}\n", .{tail});
    } else |_| {}
    return if (alive) error.WrongAnswer else error.ServerEnded;
}
