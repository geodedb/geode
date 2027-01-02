//! Audit 2026-12-22, round 7 (M2, M3 and the lows): a cluster commits every
//! statement on its own, also inside a transaction. A ROLLBACK, or the COMMIT
//! of a transaction that failed, answered as if the earlier statements were
//! gone; they are stored on every node. The answer (40003), or the log when no
//! client is left to answer, now says how many are stored. And a statement
//! that fails while the leader evaluates it answers the code a single node
//! answers.
//! Round 8: what was stored stays as it was stored, also where the thread that
//! proposes applies (a cluster with one voter).
//!
//! CANARY: REQ=REQ-AUDIT-R7-STORED-STATEMENTS; FEATURE="DistributedCluster"; ASPECT=TransactionEndAnswer; STATUS=TESTED; TEST=tests/test_audit_cluster_stored_statements.zig; OWNER=distributed; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const schema = @import("schema");
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");
const fx = @import("audit_cluster_fixture.zig");
const geode = @import("geode");

const a = testing.allocator;
const print = std.debug.print;

fn sleepMs(ms: u64) void {
    std.Io.sleep(std.Io.Threaded.global_single_threaded.io(), .{ .nanoseconds = ms * std.time.ns_per_ms }, .awake) catch {};
}

const Node = struct {
    root: scratch.ScratchDir,
    data: []u8,
    quic_addr: []u8,
    grpc_addr: []u8,
    handle: util.ServerHandle,
    cluster_port: ?u16,

    /// Alone, or a cluster of one node: the leader of itself.
    fn start(name: []const u8, clustered: bool) !Node {
        var root = try scratch.ScratchDir.create(name);
        errdefer root.remove();
        const data = try std.fs.path.join(a, &.{ root.path(), "data" });
        errdefer a.free(data);
        const quic_addr = try util.formatAddr(a, try util.getRandomPort());
        errdefer a.free(quic_addr);
        const grpc_addr = try util.formatAddr(a, try util.getRandomTcpPort());
        errdefer a.free(grpc_addr);
        const cluster_port: ?u16 = if (clustered) try util.getRandomPort() else null;
        var handle = try spawn(quic_addr, grpc_addr, data, cluster_port);
        errdefer handle.deinit();
        var n: Node = .{ .root = root, .data = data, .quic_addr = quic_addr, .grpc_addr = grpc_addr, .handle = handle, .cluster_port = cluster_port };
        try n.waitLeads("CREATE (:P {k: 1, v: 1})");
        return n;
    }

    fn spawn(quic_addr: []const u8, grpc_addr: []const u8, data: []const u8, cluster_port: ?u16) !util.ServerHandle {
        var port: [40]u8 = undefined;
        const cluster_env = [_][]const u8{
            "GEODE_CLUSTER_TOKEN=audit-r7-stored-statements-token-0123456789",
            "GEODE_NODE_ID=1",
            "GEODE_CLUSTER_LISTEN_ADDRESS=127.0.0.1",
            try std.fmt.bufPrint(&port, "GEODE_CLUSTER_PORT={d}", .{cluster_port orelse 0}),
        };
        const env = try std.mem.concat(a, []const u8, &.{ util.TestEnv.grpcPlaintext(), if (cluster_port != null) &cluster_env else &.{} });
        defer a.free(env);
        var handle = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", quic_addr, "--listen-grpc", grpc_addr, "--data-dir", data }, env);
        errdefer handle.deinit();
        try util.waitForServerReady(a, quic_addr, 30_000);
        return handle;
    }

    /// SIGKILL or a clean stop, and a start on the same store.
    fn restart(self: *Node, clean: bool) !void {
        if (clean) _ = self.handle.stopGracefully(60_000) else self.handle.deinit();
        self.handle = try spawn(self.quic_addr, self.grpc_addr, self.data, self.cluster_port);
        try self.waitLeads("MATCH (n:Nothing) SET n.x = 1");
    }

    /// Until it leads itself and takes the write `q`.
    fn waitLeads(self: *Node, q: []const u8) !void {
        var c = try self.client(util.QuicProtoClient);
        defer c.deinit();
        for (0..150) |_| {
            var r = try Reply.of(&c, q);
            defer r.deinit();
            if (r.code.len == 0) return;
            sleepMs(200);
        }
        return error.NoLeader;
    }

    fn stop(self: *Node) void {
        self.handle.deinit();
        a.free(self.quic_addr);
        a.free(self.grpc_addr);
        a.free(self.data);
        self.root.remove();
    }

    fn client(self: *Node, comptime Client: type) !Client {
        var c = try Client.connect(a, if (Client == util.GrpcProtoClient) self.grpc_addr else self.quic_addr);
        errdefer c.deinit();
        var h = try c.hello(a, util.defaultUsername(), util.defaultPassword());
        defer h.deinit(a);
        return if (h.success) c else error.HelloRefused;
    }
};

const Reply = struct {
    code: []u8,
    message: []u8,

    fn of(c: anytype, q: []const u8) !Reply {
        var r = try c.executeAndCollect(a, q, util.emptyParams(), 10);
        defer r.deinit(a);
        return make(r.error_code orelse "", r.error_message orelse "");
    }

    fn make(code: []const u8, message: []const u8) !Reply {
        const c = try a.dupe(u8, code);
        errdefer a.free(c);
        return .{ .code = c, .message = try a.dupe(u8, message) };
    }

    fn deinit(self: *Reply) void {
        a.free(self.code);
        a.free(self.message);
    }
};

var g_wrong: usize = 0;

fn check(what: []const u8, q: []const u8, r: Reply, code: []const u8, parts: []const []const u8) void {
    var ok = std.mem.eql(u8, r.code, code);
    for (parts) |p| {
        const absent = p[0] == '!';
        if ((std.mem.indexOf(u8, r.message, if (absent) p[1..] else p) == null) != absent) ok = false;
    }
    if (!ok) g_wrong += 1;
    print("[{s}] {s}{s}: '{s}' {s}\n", .{ what, if (ok) "" else "WRONG ", q, r.code, r.message });
}

fn say(what: []const u8, c: anytype, q: []const u8, code: []const u8, parts: []const []const u8) !void {
    var r = try Reply.of(c, q);
    defer r.deinit();
    check(what, q, r, code, parts);
}

fn stored(what: []const u8, c: anytype, label: []const u8, want: i64) !void {
    var b: [80]u8 = undefined;
    var r = try c.executeAndCollect(a, try std.fmt.bufPrint(&b, "MATCH (n:{s}) RETURN count(n) AS c", .{label}), util.emptyParams(), 10);
    defer r.deinit(a);
    if (r.error_code != null or r.rows.len != 1) return error.StatementFailed;
    const got = r.rows[0][0].int;
    if (got != want) g_wrong += 1;
    print("[{s}] {s}{s} stored: {d}\n", .{ what, if (got != want) "WRONG " else "", label, got });
}

const start_q = "START TRANSACTION";
/// Never replicated: 0A000.
const refused_q = "MERGE (x:P1 {id: 1})-[:R]->(y:P2 {id: 1})";
const none: []const []const u8 = &.{};

fn statements(what: []const u8, c: anytype) !void {
    // ROLLBACK after stored statements.
    try say(what, c, start_q, "", none);
    try say(what, c, "CREATE (:T1)", "", none);
    try say(what, c, "CREATE (:T1)", "", none);
    try say(what, c, "ROLLBACK", "40003", &.{ "TransactionWritesStored", "2 statements" });
    try stored(what, c, "T1", 2);
    try say(what, c, start_q ++ "; CREATE (:T2); ROLLBACK; CREATE (:T2)", "40003", &.{ "TransactionWritesStored", "1 statement ", "what followed in this request did not run" });
    try stored(what, c, "T2", 1);
    // COMMIT of a transaction that failed.
    try say(what, c, start_q, "", none);
    try say(what, c, "CREATE (:T3)", "", none);
    try say(what, c, refused_q, "0A000", &.{ "ClusterWriteNotReplicable", "!nothing was written" });
    try say(what, c, "CREATE (:T3)", "25P02", none);
    try say(what, c, "COMMIT", "40003", &.{ "TransactionWritesStored", "1 statement " });
    try stored(what, c, "T3", 1);
    try say(what, c, start_q ++ "; CREATE (:T4); " ++ refused_q ++ "; COMMIT", "40003", &.{ "TransactionWritesStored", "1 statement ", "ClusterWriteNotReplicable" });
    try stored(what, c, "T4", 1);
    try say(what, c, start_q ++ "; CREATE (:T5); " ++ refused_q ++ "; ROLLBACK", "40003", &.{ "TransactionWritesStored", "1 statement " });
    try stored(what, c, "T5", 1);
    // Nothing stored: as on a single node.
    try say(what, c, start_q, "", none);
    try say(what, c, "MATCH (n:Nothing) DELETE n", "", none);
    try say(what, c, "MATCH (n:Nothing) DETACH DELETE n RETURN n.k AS k", "", none);
    try say(what, c, "MATCH (n:Nothing) SET n.k = 1", "", none);
    try say(what, c, "MERGE (:P {k: 1})", "", none);
    try say(what, c, "ROLLBACK", "", none);
    try say(what, c, start_q, "", none);
    try say(what, c, "MATCH (n:P) RETURN n.k AS k", "", none);
    try say(what, c, "ROLLBACK", "", none);
    try say(what, c, start_q, "", none);
    try say(what, c, refused_q, "0A000", none);
    try say(what, c, "COMMIT", "40000", &.{"rolled back"});
    // And the session is well.
    try say(what, c, start_q ++ "; CREATE (:T6); COMMIT", "", none);
    try say(what, c, "CREATE (:T6)", "", none);
    try stored(what, c, "T6", 2);
    // A request without a transaction.
    try say(what, c, "CREATE (:T7); " ++ refused_q, "0A000", &.{ "ClusterWriteNotReplicable", "!nothing was written" });
    try stored(what, c, "T7", 1);
    // The refusal names its cause.
    try say(what, c, "CREATE (:Two), (:Two)", "", none);
    try say(what, c, "MATCH (x:Two), (y:P) CREATE (x)-[:R]->(y)", "0A000", &.{ "ClusterWriteNotReplicable", "several nodes" });
    try say(what, c, "MATCH (n:Two) DELETE n", "", none);
    // A body in braces is one statement, and one entry: all of it, or nothing.
    try say(what, c, start_q ++ " { CREATE (:T8); CREATE (:T8) }", "", none);
    try stored(what, c, "T8", 2);
    try say(what, c, start_q ++ " { CREATE (:T8); " ++ refused_q ++ " }", "0A000", none);
    try say(what, c, start_q ++ " { CREATE (:T8); CREATE (:T8 {v: 1/0}) }", "22012", none);
    try stored(what, c, "T8", 2);
}

fn frame(c: *util.QuicProtoClient, commit: bool) !Reply {
    if (commit) try c.writeMessage(.{ .commit = .{ .session_id = "" } }) else try c.writeMessage(.{ .rollback = .{ .session_id = "" } });
    var packet = try c.readPacketWait(a, .{ .while_server_alive_ms = 5000 });
    defer packet.deinit(a);
    const ok, const err: ?schema.Error = switch (packet.quic orelse return error.InvalidMessage) {
        .commit => |m| .{ m.success, m.@"error" },
        .rollback => |m| .{ m.success, m.@"error" },
        else => return error.InvalidMessage,
    };
    const e = err orelse return Reply.make(if (ok) "" else "no error", "");
    return Reply.make(e.code, e.message);
}

fn frames(c: *util.QuicProtoClient) !void {
    const what = "QUIC messages";
    for ([_]bool{ false, true }) |commit| {
        var b = try c.begin(a);
        b.deinit(a);
        try say(what, c, "CREATE (:F1)", "", none);
        if (commit) try say(what, c, refused_q, "0A000", none);
        var r = try frame(c, commit);
        defer r.deinit();
        check(what, if (commit) "COMMIT" else "ROLLBACK", r, "40003", &.{ "TransactionWritesStored", "1 statement " });
    }
    try stored(what, c, "F1", 2);
    // ROLLBACK TO undoes what came after the savepoint, or says it did not.
    var b = try c.begin(a);
    b.deinit(a);
    try say(what, c, "CREATE (:F2)", "", none);
    try testing.expect(try c.savepoint(a, "s"));
    const nothing_after = try c.rollbackTo(a, "s");
    try say(what, c, "CREATE (:F2)", "", none);
    const stored_after = try c.rollbackTo(a, "s");
    print("[{s}] ROLLBACK TO: {any} with nothing after the savepoint, {any} with a stored statement after it\n", .{ what, nothing_after, stored_after });
    if (!nothing_after or stored_after) g_wrong += 1;
    var r = try frame(c, true);
    defer r.deinit();
    check(what, "COMMIT", r, "", none);
}

test "the end of a transaction says which statements are stored" {
    if (!util.grpc_plaintext_served) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    g_wrong = 0;
    var node = try Node.start("audit-r7-txn", true);
    defer node.stop();
    {
        var q = try node.client(util.QuicProtoClient);
        defer q.deinit();
        try statements("QUIC", &q);
        try frames(&q);
        for (1..9) |i| {
            var b: [40]u8 = undefined;
            try say("reset", &q, try std.fmt.bufPrint(&b, "MATCH (n:T{d}) DELETE n", .{i}), "", none);
        }
        var g = try node.client(util.GrpcProtoClient);
        defer g.deinit();
        try statements("gRPC", &g);
        // The client goes away in the middle of one.
        try say("QUIC", &q, start_q, "", none);
        try say("QUIC", &q, "CREATE (:Gone)", "", none);
    }
    var logged = false;
    for (0..100) |_| {
        const log = try node.handle.readLogTail(a, 256 * 1024);
        defer a.free(log);
        if (std.mem.indexOf(u8, log, "its stored statements were not undone")) |i| {
            print("the log: {s}\n", .{log[i..@min(log.len, i + 160)]});
            logged = true;
            break;
        }
        sleepMs(100);
    }
    if (!logged) print("WRONG the log does not say that the lost client's statement is stored\n", .{});
    try testing.expect(logged);
    try testing.expectEqual(@as(usize, 0), g_wrong);
}

test "an error of the statement itself keeps the code of a single node" {
    if (!util.grpc_plaintext_served) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var alone = try Node.start("audit-r7-alone", false);
    defer alone.stop();
    var leader = try Node.start("audit-r7-leader", true);
    defer leader.stop();
    var one = try alone.client(util.QuicProtoClient);
    defer one.deinit();
    var quic = try leader.client(util.QuicProtoClient);
    defer quic.deinit();
    var grpc = try leader.client(util.GrpcProtoClient);
    defer grpc.deinit();
    g_wrong = 0;
    for ([_][]const u8{
        "CREATE (:E {v: 1/0})",
        "CREATE (:E {v: 'abc' + 1})",
        "CREATE (:E {v: nosuch(1)})",
        "CREATE (:E {v: 1}) RETURN 1/0 AS x",
        "CREATE (x:E {v: 1/0}), (y:E), (x)-[:R]->(y)",
        "MERGE (:E {v: 1/0})",
        "MERGE (n:E {v: 1}) ON CREATE SET n.w = 1/0",
        "MATCH (n:P) SET n.w = 1/0",
        "MATCH (n:P {k: 1/0}) SET n.w = 1",
        "MATCH (x:P), (y:P) WHERE x.k / 0 = 1 CREATE (x)-[:R]->(y)",
        "MATCH (x:P), (y:P) CREATE (x)-[:R {v: 1/0}]->(y)",
    }) |q| {
        var want = try Reply.of(&one, q);
        defer want.deinit();
        if (want.code.len == 0) print("[alone] {s}: no error\n", .{q});
        try say("QUIC", &quic, q, want.code, none);
        try say("gRPC", &grpc, q, want.code, none);
    }
    try stored("leader", &quic, "E", 0);
    try testing.expectEqual(@as(usize, 0), g_wrong);
}

/// The statements of a transaction that ends by `end` (after a statement that
/// fails, if `fails`), and what each must leave: all of it.
fn whole(what: []const u8, c: anytype, comptime n: []const u8, end: []const u8, fails: bool) !void {
    try say(what, c, "CREATE (:S" ++ n ++ " {k: 1, v: 1}), (:D" ++ n ++ " {k: 1}), (:X" ++ n ++ " {k: 1}), (:Y" ++ n ++ " {k: 1})", "", none);
    try say(what, c, start_q, "", none);
    try say(what, c, "CREATE (:C" ++ n ++ " {k: 2, s: 'two'})", "", none);
    try say(what, c, "MERGE (n:G" ++ n ++ " {k: 2}) ON CREATE SET n.w = 3", "", none);
    try say(what, c, "MATCH (n:S" ++ n ++ ") SET n.v = 7, n.new = 1", "", none);
    try say(what, c, "MATCH (n:D" ++ n ++ ") DELETE n", "", none);
    try say(what, c, "MATCH (x:X" ++ n ++ "), (y:Y" ++ n ++ ") CREATE (x)-[:R" ++ n ++ " {v: 5}]->(y)", "", none);
    if (fails) try say(what, c, "CREATE (:C" ++ n ++ " {k: 1/0})", "22012", none);
    // The transaction knows all it stored: no apply took it off the thread.
    const answer: []const []const u8 = &.{"5 statements"};
    if (fails or end[0] == 'R') try say(what, c, end, "40003", answer) else try say(what, c, end, "", none);
}

fn wholeStored(what: []const u8, c: anytype, comptime n: []const u8) !void {
    for ([_][]const u8{
        "MATCH (n:C" ++ n ++ " {k: 2, s: 'two'}) RETURN count(n) AS c",
        "MATCH (n:G" ++ n ++ " {k: 2, w: 3}) RETURN count(n) AS c",
        "MATCH (n:S" ++ n ++ " {k: 1, v: 7, new: 1}) RETURN count(n) AS c",
        "MATCH (:X" ++ n ++ ")-[r:R" ++ n ++ "]->(:Y" ++ n ++ ") WHERE r.v = 5 RETURN count(r) AS c",
        "MATCH (n:D" ++ n ++ ") RETURN count(n) + 1 AS c",
    }) |q| {
        var r = try c.executeAndCollect(a, q, util.emptyParams(), 10);
        defer r.deinit(a);
        const got: i64 = if (r.error_code == null and r.rows.len == 1) r.rows[0][0].int else -1;
        if (got == 1) continue;
        g_wrong += 1;
        print("[{s}] WRONG {s}: {d}\n", .{ what, q, got });
    }
}

fn wholes(what: []const u8, c: anytype, comptime n: []const u8) !void {
    try whole(what, c, n ++ "r", "ROLLBACK", false);
    try whole(what, c, n ++ "f", "ROLLBACK", true);
    try whole(what, c, n ++ "c", "COMMIT", true);
    try whole(what, c, n ++ "o", "COMMIT", false);
}

fn wholesStored(what: []const u8, c: anytype, comptime n: []const u8) !void {
    try wholeStored(what, c, n ++ "r");
    try wholeStored(what, c, n ++ "f");
    try wholeStored(what, c, n ++ "c");
    try wholeStored(what, c, n ++ "o");
}

test "round 8: what a transaction stored in a cluster of one stays whole, whatever ends it" {
    if (!util.grpc_plaintext_served) return error.SkipZigTest;
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    g_wrong = 0;
    var node = try Node.start("audit-r8-one", true);
    defer node.stop();
    {
        var q = try node.client(util.QuicProtoClient);
        defer q.deinit();
        var g = try node.client(util.GrpcProtoClient);
        defer g.deinit();
        try wholes("QUIC", &q, "q");
        try wholes("gRPC", &g, "g");
        try wholesStored("QUIC", &q, "q");
        try wholesStored("gRPC", &g, "g");
        // The process dies in the middle of a transaction.
        try say("QUIC", &q, start_q, "", none);
        try say("QUIC", &q, "CREATE (:K {k: 2})", "", none);
        try say("QUIC", &q, "MATCH (n:P) SET n.v = 9", "", none);
        try node.restart(false);
    }
    for ([_][]const u8{ "after SIGKILL", "after a clean stop" }) |what| {
        {
            var q = try node.client(util.QuicProtoClient);
            defer q.deinit();
            try wholesStored(what, &q, "q");
            try wholesStored(what, &q, "g");
            try stored(what, &q, "K {k: 2}", 1);
            try stored(what, &q, "P {k: 1, v: 9}", 1);
        }
        try node.restart(true);
    }
    try testing.expectEqual(@as(usize, 0), g_wrong);
}

test "round 8: and in a cluster of three, on every node" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    g_wrong = 0;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var cl = try fx.setup(arena.allocator(), threaded.io(), true);
    defer cl.deinit();
    for (0..3) |i| try cl.spawn(i);
    for (0..3) |i| try cl.waitUp(i);
    try fx.lead(&cl, "CREATE (:Up {{k: 1}})", .{});
    const l = try cl.waitLeader();
    {
        var q = try memberClient(&cl, l);
        defer q.deinit();
        try wholes("leader of three", &q, "t");
    }
    sleepMs(2000);
    for (0..3) |i| {
        cl.drain();
        var q = try memberClient(&cl, i);
        defer q.deinit();
        try wholesStored(fx.NODE_IPS[i], &q, "t");
    }
    try testing.expectEqual(@as(usize, 0), g_wrong);
}

fn memberClient(cl: *fx.Cluster, i: usize) !util.QuicProtoClient {
    var c = try util.QuicProtoClient.connect(a, try cl.clientAddr(i));
    errdefer c.deinit();
    var h = try c.hello(a, "geode", fx.ADMIN_PW);
    defer h.deinit(a);
    return if (h.success) c else error.HelloRefused;
}

/// One entry, applied inside a request's statement and transaction with the
/// allocator failing after `n` uses (null: with no store): is the request's state as it was?
fn applyInRequest(catalog: *geode.catalog.Catalog, n: ?usize) !bool {
    const undo = geode.txn_undo_log;
    const cr = geode.distributed.cluster_replication;
    const apply = geode.distributed.raft_apply;
    const budget = geode.read_budget;
    const fle = geode.fle_integration;
    var store = try geode.graph_store.GraphStore.init(a);
    defer store.deinit();
    const label = [_][]const u8{"Q"};
    const nodes = [_]cr.NodeSpec{ .{ .labels = &label, .props = &.{} }, .{ .labels = &label, .props = &.{} } };
    const body = try cr.serializeMultiCreate(a, "g", &nodes, &.{.{ .from = .{ .position = 0 }, .to = .{ .position = 1 }, .edge_type = "R", .props = &.{} }});
    defer a.free(body);
    const data = try cr.wrapWithTenant(a, "theirs", body);
    defer a.free(data);

    const before = undo.threadTxnState();
    defer undo.setThreadTxnState(before);
    undo.setThreadTxnState(.{ .txn_id = 77, .active = true, .stored = .{ .stored = 3 } });
    geode.statement_undo.begin(true);
    defer _ = geode.statement_undo.finishFailed(true);
    const context: geode.execution.ExecutionContext = .{ .catalog = catalog, .tenant_id = "ours" };
    const outer = geode.execution.pushActiveContext(&context);
    defer geode.execution.popActiveContext(outer);
    fle.setCurrentTenantId("ours");
    defer fle.setCurrentTenantId(null);
    var scope = budget.Scope.init();
    budget.beginScope(&scope);
    defer budget.endScope(&scope);

    var failing: std.testing.FailingAllocator = .init(a, .{ .fail_index = n orelse std.math.maxInt(usize) });
    const result = apply.applyCommand(failing.allocator(), if (n == null) null else &store, .{ .graph_mutation = .{ .graph = "g", .mutation_type = .create, .data = data, .txn_id = null } }, 30);
    if (result) |r| failing.allocator().free(r) else |_| {}

    const state = undo.threadTxnState();
    try testing.expectEqual(@as(u64, 77), state.txn_id);
    try testing.expect(state.active);
    try testing.expectEqual(@as(u32, 3), state.stored.stored);
    try testing.expect(geode.statement_undo.capturing());
    try testing.expectEqual(@as(usize, 0), geode.statement_undo.pendingCount());
    try testing.expectEqual(@as(?*const geode.execution.ExecutionContext, &context), geode.execution.getActiveContext());
    try testing.expectEqualStrings("ours", fle.getCurrentTenantId());
    try testing.expectEqual(@as(?*budget.Scope, &scope), budget.swapScope(&scope));
    if (result) |_| {
        try testing.expectEqual(@as(usize, 2), store.nodes.count());
        return true;
    } else |_| return false;
}

test "round 8: an apply gives the request its thread state back, also when it fails" {
    // First without a store, then with each allocation failing in turn.
    var root = try scratch.ScratchDir.create("audit-r8-apply");
    defer root.remove();
    const catalog = try geode.catalog.Catalog.init(a, root.path());
    defer {
        catalog.deinit();
        a.destroy(catalog);
    }
    try testing.expect(!try applyInRequest(catalog, null));
    var n: usize = 0;
    while (!try applyInRequest(catalog, n)) : (n += 1) try testing.expect(n < 1000);
    try testing.expect(n > 0);
}
