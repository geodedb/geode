// Audit 2026-12-22, SEC-WC: concurrent security changes and the engine
// transactions of `__geode_security`.
//
// CREATE and ALTER POLICY (and CREATE and DROP ROLE, geode.fle.grantRole and
// revokeRole) wrote the security graph in their auto-commit statement's engine
// transaction, which commits when the statement ends; `auth_ddl_lock` was let
// go before that. The next change, on any session, wrote the pages of the open
// transaction (every change writes the chain seal): `WriteConflict`, which
// could not be undone (40003), and the security graph was quarantined. Each
// change is now a unit that commits before the lock is let go
// (`src/security/security_unit.zig`).
//
// 1. A real server: eight sessions (QUIC and gRPC, three session graphs) run
//    every kind of security change at once, and two users without
//    administrator rights change their own passwords. Every statement runs;
//    after a SIGKILL the chain verifies and every change is there.
// 2. A real server killed in the middle of such changes: the chain verifies
//    and every acknowledged change is there.
// 3. A real server: a security change in an explicit transaction is its own
//    unit of undo (docs/GQL_AUTH_DDL.md), and an open transaction does not
//    keep another session's change waiting.
// 4. A real server refuses a store whose chain an older version damaged, says
//    how to recover, and `geode auth reseal` keeps its users and grants.
//    A store that was tampered with: it names the records and signs them only
//    with --accept-unverified, which the audit log keeps; a start with
//    GEODE_AUTH_RESEAL_CHAIN=1 does the same.
// 5. In process: a second change runs while the first one's statement is still
//    open; a statement that fails after its change keeps it; a change that
//    meets an engine transaction of another writer is refused with
//    WriteConflict (40001) with nothing changed.
//
// CANARY: REQ=REQ-AUDIT-SECWC-OWN-UNIT; FEATURE="GQL Auth DDL Persistence"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_security_ddl_concurrency.zig; OWNER=security; UPDATED=2026-12-23

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const gs = @import("graph_storage");
const geode_test_bin = @import("geode_test_bin");
const auth_graph_manager_mod = @import("auth_graph_manager");
const policy_persistence = @import("policy_persistence");
const test_scratch = @import("test_scratch.zig");
const util = @import("proto_test_util.zig");

const graph_store = geode.graph_store;
const execution = geode.execution;
const gsa = geode.graph_storage_adapter;
const policy_catalog = geode.security.policy_catalog;
const policy_ddl = execution.policy_ddl;
const AuthGraphManager = auth_graph_manager_mod.AuthGraphManager;

const exe = geode_test_bin.geode_exe;
const io = std.Io.Threaded.global_single_threaded.io();

fn sleepMs(ms: i64) void {
    io.sleep(.fromMilliseconds(ms), .awake) catch {};
}

// ---------------------------------------------------------------------------
// A real server

const n_sessions = 8;
const n_rounds = 4;
const graphs = [_][]const u8{ "default", "g2", "g3", "g2" };

const Server = struct {
    quic: []u8,
    grpc: []u8,
    handle: util.ServerHandle,

    fn start(a: std.mem.Allocator, data: []const u8) !Server {
        const quic = try util.formatAddr(a, try util.getRandomPort());
        errdefer a.free(quic);
        const grpc = try util.formatAddr(a, try util.getRandomTcpPort());
        errdefer a.free(grpc);
        var handle = try util.spawnServer(a, &.{ exe, "serve", "--listen", quic, "--listen-grpc", grpc, "--data-dir", data }, util.TestEnv.grpcPlaintext());
        errdefer handle.deinit();
        try util.waitForServerReady(a, quic, 60000);
        if (util.grpc_plaintext_served) try util.waitForGrpcServerReady(a, grpc, 60000);
        return .{ .quic = quic, .grpc = grpc, .handle = handle };
    }

    fn stop(self: *Server, a: std.mem.Allocator) util.ServerHandle.StopOutcome {
        const outcome = self.handle.stopGracefully(60000);
        a.free(self.quic);
        a.free(self.grpc);
        return outcome;
    }

    fn kill(self: *Server, a: std.mem.Allocator) void {
        self.handle.deinit(); // SIGKILL
        a.free(self.quic);
        a.free(self.grpc);
    }

    fn login(self: *Server, a: std.mem.Allocator, user: []const u8, password: []const u8, graph: ?[]const u8) !util.QuicProtoClient {
        var c = try util.QuicProtoClient.connect(a, self.quic);
        errdefer c.deinit();
        var h = try c.helloWithGraph(a, user, password, graph);
        defer h.deinit(a);
        if (!h.success) return error.HelloRefused;
        return c;
    }

    fn admin(self: *Server, a: std.mem.Allocator, graph: ?[]const u8) !util.QuicProtoClient {
        return self.login(a, util.defaultUsername(), util.defaultPassword(), graph);
    }
};

/// Runs `query`; counts and prints an error answer.
fn run(a: std.mem.Allocator, c: anytype, bad: *usize, who: []const u8, query: []const u8) !void {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 100);
    defer r.deinit(a);
    const code = r.error_code orelse return;
    bad.* += 1;
    if (bad.* <= 4) std.debug.print("{s}: {s}: {s} {s}\n", .{ who, query, code, r.error_message orelse "" });
}

/// One administrator's session: the whole life of users, grants, roles, FLE
/// role grants and policies, `n_rounds` times; the last round's user, grant
/// and policy stay.
const Admin = struct {
    server: *Server,
    id: usize,
    grpc: bool,
    graph: []const u8,
    bad: usize = 0,
    done: usize = 0,
    ended: ?anyerror = null,

    fn thread(self: *Admin) void {
        self.session() catch |err| {
            self.ended = err;
        };
    }

    fn session(self: *Admin) !void {
        const a = std.heap.smp_allocator;
        if (self.grpc) {
            var c = try util.GrpcProtoClient.connect(a, self.server.grpc);
            defer c.deinit();
            var h = try c.helloWithGraph(a, util.defaultUsername(), util.defaultPassword(), self.graph);
            defer h.deinit(a);
            if (!h.success) return error.HelloRefused;
            return self.rounds(a, &c);
        }
        var c = try self.server.admin(a, self.graph);
        defer c.deinit();
        return self.rounds(a, &c);
    }

    fn rounds(self: *Admin, a: std.mem.Allocator, c: anytype) !void {
        const who = if (self.grpc) "gRPC" else "QUIC";
        const s = self.id;
        var buf: [256]u8 = undefined;
        for (0..n_rounds) |i| {
            try self.step(a, c, who, try std.fmt.bufPrint(&buf, "CREATE USER d{d}x{d} SET PASSWORD 'Correct Horse Battery Staple {d}'", .{ s, i, i }));
            try self.step(a, c, who, try std.fmt.bufPrint(&buf, "GRANT READ ON GRAPH {s} TO d{d}x{d}", .{ self.graph, s, i }));
            try self.step(a, c, who, try std.fmt.bufPrint(&buf, "CREATE POLICY p{d}x{d} ON GRAPH {s} FOR READ", .{ s, i, self.graph }));
            try self.step(a, c, who, try std.fmt.bufPrint(&buf, "CREATE ROLE r{d}x{d}", .{ s, i }));
            try self.step(a, c, who, try std.fmt.bufPrint(&buf, "CALL geode.fle.grantRole('d{d}x{d}', 'pii')", .{ s, i }));
            try self.step(a, c, who, try std.fmt.bufPrint(&buf, "ALTER USER d{d}x{d} SET PASSWORD 'Another Correct Horse Battery {d}'", .{ s, i, i }));
            try self.step(a, c, who, try std.fmt.bufPrint(&buf, "ALTER POLICY p{d}x{d} SET ENABLED false", .{ s, i }));
            try self.step(a, c, who, try std.fmt.bufPrint(&buf, "CREATE (:W {{s: {d}, k: {d}}})", .{ s, i }));
            try self.step(a, c, who, try std.fmt.bufPrint(&buf, "ALTER USER d{d}x{d} SET ROLE readonly", .{ s, i }));
            try self.step(a, c, who, try std.fmt.bufPrint(&buf, "CALL geode.fle.revokeRole('d{d}x{d}', 'pii')", .{ s, i }));
            try self.step(a, c, who, try std.fmt.bufPrint(&buf, "DROP ROLE r{d}x{d}", .{ s, i }));
            if (i + 1 == n_rounds) return;
            try self.step(a, c, who, try std.fmt.bufPrint(&buf, "REVOKE READ ON GRAPH {s} FROM d{d}x{d}", .{ self.graph, s, i }));
            try self.step(a, c, who, try std.fmt.bufPrint(&buf, "DROP POLICY p{d}x{d}", .{ s, i }));
            try self.step(a, c, who, try std.fmt.bufPrint(&buf, "DROP USER d{d}x{d}", .{ s, i }));
        }
    }

    fn step(self: *Admin, a: std.mem.Allocator, c: anytype, who: []const u8, query: []const u8) !void {
        try run(a, c, &self.bad, who, query);
        self.done += 1;
    }
};

/// A user without administrator rights who changes their own password.
const Own = struct {
    server: *Server,
    name: []const u8,
    grpc: bool,
    bad: usize = 0,
    ended: ?anyerror = null,

    fn password(buf: []u8, i: usize) ![]const u8 {
        return std.fmt.bufPrint(buf, "My Own Correct Horse Battery {d}", .{i});
    }

    fn thread(self: *Own) void {
        for (0..n_rounds) |i| self.change(i) catch |err| {
            self.ended = err;
            return;
        };
    }

    fn change(self: *Own, i: usize) !void {
        const a = std.heap.smp_allocator;
        var old_buf: [64]u8 = undefined;
        var new_buf: [64]u8 = undefined;
        const old = try password(&old_buf, i);
        var buf: [160]u8 = undefined;
        const query = try std.fmt.bufPrint(&buf, "ALTER USER {s} SET PASSWORD '{s}'", .{ self.name, try password(&new_buf, i + 1) });
        if (self.grpc) {
            var c = try util.GrpcProtoClient.connect(a, self.server.grpc);
            defer c.deinit();
            var h = try c.hello(a, self.name, old);
            defer h.deinit(a);
            if (!h.success) return error.HelloRefused;
            return run(a, &c, &self.bad, self.name, query);
        }
        var c = try self.server.login(a, self.name, old, null);
        defer c.deinit();
        try run(a, &c, &self.bad, self.name, query);
    }
};

/// `geode auth verify`: does the HMAC chain of the stopped store verify?
fn chainVerifies(a: std.mem.Allocator, data: []const u8) !bool {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const r = try std.process.run(a, threaded.io(), .{ .argv = &.{ exe, "auth", "verify", "--data-dir", data } });
    defer a.free(r.stdout);
    defer a.free(r.stderr);
    if (r.term == .exited and r.term.exited == 0) return true;
    std.debug.print("geode auth verify: {any}\n{s}\n{s}\n", .{ r.term, r.stdout, r.stderr });
    return false;
}

test "SEC-WC: security changes of eight sessions wait for each other, all succeed, and survive a SIGKILL" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("audit-secwc");
    defer scratch.remove();
    var dir_buf: [256]u8 = undefined;
    const data = try std.fmt.bufPrint(&dir_buf, "{s}/data", .{scratch.path()});

    var bad: usize = 0;
    {
        var server = try Server.start(a, data);
        defer server.kill(a);
        {
            var c = try server.admin(a, null);
            defer c.deinit();
            var pw_buf: [64]u8 = undefined;
            var buf: [160]u8 = undefined;
            for ([_][]const u8{ "CREATE GRAPH g2", "CREATE GRAPH g3" }) |q| try run(a, &c, &bad, "setup", q);
            for ([_][]const u8{ "ownq", "owng" }) |name| {
                try run(a, &c, &bad, "setup", try std.fmt.bufPrint(&buf, "CREATE USER {s} SET PASSWORD '{s}'", .{ name, try Own.password(&pw_buf, 0) }));
            }
        }
        try testing.expectEqual(@as(usize, 0), bad);

        var admins: [n_sessions]Admin = undefined;
        var owns = [_]Own{
            .{ .server = &server, .name = "ownq", .grpc = false },
            .{ .server = &server, .name = "owng", .grpc = util.grpc_plaintext_served },
        };
        var threads: [n_sessions + owns.len]std.Thread = undefined;
        for (&admins, 0..) |*s, i| {
            s.* = .{ .server = &server, .id = i, .grpc = i % 2 == 1 and util.grpc_plaintext_served, .graph = graphs[i / 2] };
            threads[i] = try std.Thread.spawn(.{}, Admin.thread, .{s});
        }
        for (&owns, 0..) |*o, i| threads[n_sessions + i] = try std.Thread.spawn(.{}, Own.thread, .{o});
        for (threads) |t| t.join();

        var done: usize = 0;
        for (&admins) |*s| {
            bad += s.bad;
            done += s.done;
            if (s.ended) |err| {
                std.debug.print("session {d} ended: {t}\n", .{ s.id, err });
                bad += 1;
            }
        }
        for (&owns) |*o| {
            bad += o.bad;
            if (o.ended) |err| {
                std.debug.print("{s} ended: {t}\n", .{ o.name, err });
                bad += 1;
            }
        }
        const log_text = try server.handle.readLogTail(a, 64 << 20);
        defer a.free(log_text);
        for ([_][]const u8{ "WriteConflict", "graph quarantined", "could not be undone" }) |needle| {
            const n = std.mem.count(u8, log_text, needle);
            if (n == 0) continue;
            std.debug.print("the server logged \"{s}\" {d} times\n", .{ needle, n });
            bad += 1;
        }
        std.debug.print("SEC-WC: {d} statements, {d} wrong\n", .{ done, bad });
    }
    if (!try chainVerifies(a, data)) bad += 1;

    var server = try Server.start(a, data);
    defer _ = server.stop(a);
    var buf: [160]u8 = undefined;
    var pw_buf: [64]u8 = undefined;
    for (0..n_sessions) |s| {
        const name = try std.fmt.bufPrint(&buf, "d{d}x{d}", .{ s, n_rounds - 1 });
        const pw = try std.fmt.bufPrint(&pw_buf, "Another Correct Horse Battery {d}", .{n_rounds - 1});
        // Bound to the session's graph, which the GRANT allows, with the role
        // the ALTER USER set.
        if (server.login(a, name, pw, graphs[s / 2])) |client| {
            var c = client;
            defer c.deinit();
            try run(a, &c, &bad, name, "MATCH (n:W) RETURN count(n) AS c");
            var r = try c.executeAndCollect(a, "CREATE (:W)", util.emptyParams(), 10);
            defer r.deinit(a);
            if (!std.mem.eql(u8, r.error_code orelse "", "42501")) {
                std.debug.print("after the restart {s} is not readonly: {s}\n", .{ name, r.error_code orelse "ran" });
                bad += 1;
            }
        } else |err| {
            std.debug.print("after the restart {s}: {t}\n", .{ name, err });
            bad += 1;
        }
    }
    for ([_][]const u8{ "ownq", "owng" }) |name| {
        var c = server.login(a, name, try Own.password(&pw_buf, n_rounds), null) catch |err| {
            std.debug.print("after the restart {s}: {t}\n", .{ name, err });
            bad += 1;
            continue;
        };
        c.deinit();
    }
    var c = try server.admin(a, null);
    defer c.deinit();
    for (0..n_sessions) |s| {
        try run(a, &c, &bad, "after the restart", try std.fmt.bufPrint(&buf, "DROP POLICY p{d}x{d}", .{ s, n_rounds - 1 }));
        try run(a, &c, &bad, "after the restart", try std.fmt.bufPrint(&buf, "REVOKE READ ON GRAPH {s} FROM d{d}x{d}", .{ graphs[s / 2], s, n_rounds - 1 }));
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

/// Creates users with grants, roles, FLE role grants and policies until the
/// server is gone; counts the acknowledged ones.
const Creator = struct {
    server: *Server,
    id: usize,
    round: usize,
    grpc: bool,
    /// All its changes inside one explicit transaction, never ended.
    in_txn: bool = false,
    users: usize = 0,
    policies: usize = 0,
    refused: usize = 0,
    acked: *std.atomic.Value(usize),

    fn thread(self: *Creator) void {
        self.session() catch {}; // the server is gone
    }

    fn session(self: *Creator) !void {
        const a = std.heap.smp_allocator;
        if (self.grpc) {
            var c = try util.GrpcProtoClient.connect(a, self.server.grpc);
            defer c.deinit();
            var h = try c.helloWithGraph(a, util.defaultUsername(), util.defaultPassword(), "g2");
            defer h.deinit(a);
            return self.create(a, &c);
        }
        var c = try self.server.admin(a, null);
        defer c.deinit();
        return self.create(a, &c);
    }

    fn create(self: *Creator, a: std.mem.Allocator, c: anytype) !void {
        var buf: [192]u8 = undefined;
        if (self.in_txn) {
            try run(a, c, &self.refused, "creator", "START TRANSACTION");
            try run(a, c, &self.refused, "creator", "CREATE (:Open {k: 1})");
        }
        for (0..1000) |i| {
            const n = .{ self.round, self.id, i };
            try self.ack(a, c, try std.fmt.bufPrint(&buf, "CREATE USER k{d}s{d}x{d} SET PASSWORD 'Correct Horse Battery Staple 1'", n));
            try self.ack(a, c, try std.fmt.bufPrint(&buf, "GRANT READ ON GRAPH g2 TO k{d}s{d}x{d}", n));
            self.users = i + 1;
            try self.ack(a, c, try std.fmt.bufPrint(&buf, "CREATE ROLE kr{d}s{d}x{d}", n));
            try self.ack(a, c, try std.fmt.bufPrint(&buf, "CREATE POLICY k{d}s{d}x{d} ON GRAPH g2 FOR READ", n));
            try self.ack(a, c, try std.fmt.bufPrint(&buf, "ALTER POLICY k{d}s{d}x{d} SET ENABLED false", n));
            self.policies = i + 1;
            try self.ack(a, c, try std.fmt.bufPrint(&buf, "CALL geode.fle.grantRole('k{d}s{d}x{d}', 'pii')", n));
        }
    }

    fn ack(self: *Creator, a: std.mem.Allocator, c: anytype, query: []const u8) !void {
        try run(a, c, &self.refused, "creator", query);
        _ = self.acked.fetchAdd(1, .acq_rel);
    }
};

// CANARY: REQ=REQ-AUDIT-SECWC-OWN-UNIT; FEATURE="GQL Auth DDL Persistence"; ASPECT=KilledMidChange; STATUS=TESTED; TEST=tests/test_audit_security_ddl_concurrency.zig; OWNER=security; UPDATED=2026-12-23
test "SEC-WC: a server killed in the middle of security changes starts again with every acknowledged one" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("audit-secwc-kill");
    defer scratch.remove();
    var dir_buf: [256]u8 = undefined;
    const data = try std.fmt.bufPrint(&dir_buf, "{s}/data", .{scratch.path()});
    var bad: usize = 0;
    for (0..5) |round| {
        var acked: std.atomic.Value(usize) = .init(0);
        var creators: [6]Creator = undefined;
        {
            var server = try Server.start(a, data);
            var up = true;
            defer if (up) server.kill(a);
            if (round == 0) {
                var c = try server.admin(a, null);
                defer c.deinit();
                try run(a, &c, &bad, "setup", "CREATE GRAPH g2");
            }
            var threads: [creators.len]std.Thread = undefined;
            for (&creators, 0..) |*k, i| {
                k.* = .{ .server = &server, .id = i, .round = round, .grpc = i % 2 == 1 and util.grpc_plaintext_served, .in_txn = i < 2, .acked = &acked };
                threads[i] = try std.Thread.spawn(.{}, Creator.thread, .{k});
            }
            var waited: usize = 0;
            while (acked.load(.acquire) < 20 + 7 * round and waited < 60_000) : (waited += 1) sleepMs(1);
            std.posix.kill(server.handle.child.id.?, .KILL) catch {};
            for (threads) |t| t.join();
            server.kill(a);
            up = false;
        }
        for (&creators) |*k| bad += k.refused;
        if (!try chainVerifies(a, data)) {
            std.debug.print("round {d}: killed after {d} acknowledged changes\n", .{ round, acked.load(.acquire) });
            return error.ChainDamagedByKill;
        }
        var server = try Server.start(a, data);
        defer server.kill(a);
        var admin = try server.admin(a, null);
        defer admin.deinit();
        var buf: [160]u8 = undefined;
        for (&creators) |*k| {
            for (0..k.users) |i| try run(a, &admin, &bad, "after the kill", try std.fmt.bufPrint(&buf, "REVOKE READ ON GRAPH g2 FROM k{d}s{d}x{d}", .{ round, k.id, i }));
            for (0..k.policies) |i| try run(a, &admin, &bad, "after the kill", try std.fmt.bufPrint(&buf, "DROP POLICY k{d}s{d}x{d}", .{ round, k.id, i }));
            if (k.users > 0) try run(a, &admin, &bad, "after the kill", try std.fmt.bufPrint(&buf, "DROP USER k{d}s{d}x{d}", .{ round, k.id, k.users - 1 }));
        }
        std.debug.print("SEC-WC kill round {d}: {d} acknowledged, {d} wrong\n", .{ round, acked.load(.acquire), bad });
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

// CANARY: REQ=REQ-AUDIT-SECWC-EXPLICIT-TXN; FEATURE="GQL Auth DDL Persistence"; ASPECT=OwnUnitOfUndo; STATUS=TESTED; TEST=tests/test_audit_security_ddl_concurrency.zig; OWNER=security; UPDATED=2026-12-23
test "SEC-WC: a security change in an explicit transaction stays, and does not refuse another session's" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("audit-secwc-txn");
    defer scratch.remove();
    var dir_buf: [256]u8 = undefined;
    const data = try std.fmt.bufPrint(&dir_buf, "{s}/data", .{scratch.path()});

    var bad: usize = 0;
    {
        var server = try Server.start(a, data);
        defer _ = server.stop(a);
        var c1 = try server.admin(a, null);
        defer c1.deinit();
        var c2 = try server.admin(a, null);
        defer c2.deinit();
        try run(a, &c1, &bad, "setup", "CREATE POLICY kept ON GRAPH default FOR READ");
        for ([_][]const u8{
            "START TRANSACTION",
            "CREATE (:Open {k: 1})",
            "CREATE POLICY one ON GRAPH default FOR READ",
            "ALTER POLICY kept RENAME TO renamed",
            "CREATE ROLE txnrole",
            "CREATE USER txnuser SET PASSWORD 'Correct Horse Battery Staple 1'",
            "CALL geode.fle.grantRole('txnuser', 'pii')",
            "CREATE (:Open {k: 2})",
        }) |q| try run(a, &c1, &bad, "in the transaction", q);
        for ([_][]const u8{
            "CREATE POLICY two ON GRAPH default FOR READ",
            "CREATE ROLE otherrole",
            "CREATE USER otheruser SET PASSWORD 'Correct Horse Battery Staple 2'",
        }) |q| try run(a, &c2, &bad, "beside the transaction", q);
        try run(a, &c1, &bad, "in the transaction", "ROLLBACK");
        // One more change seals the chain over whatever is stored.
        try run(a, &c2, &bad, "after the rollback", "DROP POLICY two");
    }
    if (!try chainVerifies(a, data)) bad += 1;
    var server = try Server.start(a, data);
    defer _ = server.stop(a);
    var c = try server.admin(a, null);
    defer c.deinit();
    {
        // The transaction's own changes are gone.
        var r = try c.executeAndCollect(a, "MATCH (n:Open) RETURN n.k AS k", util.emptyParams(), 100);
        defer r.deinit(a);
        try testing.expectEqual(@as(usize, 0), r.rows.len);
    }
    for ([_][]const u8{
        "DROP POLICY one",
        "DROP POLICY renamed",
        "DROP ROLE txnrole",
        "DROP USER txnuser",
        "DROP USER otheruser",
    }) |q| try run(a, &c, &bad, "after the restart", q);
    try testing.expectEqual(@as(usize, 0), bad);
}

fn runGeode(a: std.mem.Allocator, argv: []const []const u8) !std.process.RunResult {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    return std.process.run(a, threaded.io(), .{ .argv = argv });
}

// CANARY: REQ=REQ-AUDIT-SECWC-REFUSAL-SAYS-HOW; FEATURE="GQL Auth DDL Persistence"; ASPECT=DamagedChainRecovery; STATUS=TESTED; TEST=tests/test_audit_security_ddl_concurrency.zig; OWNER=security; UPDATED=2026-12-23
test "SEC-WC: a store whose chain is damaged is refused with the way to recover, which keeps users and grants" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("audit-secwc-damaged");
    defer scratch.remove();
    var dir_buf: [256]u8 = undefined;
    const data = try std.fmt.bufPrint(&dir_buf, "{s}/data", .{scratch.path()});
    const pw = "Correct Horse Battery Staple 1";
    var bad: usize = 0;
    {
        var server = try Server.start(a, data);
        defer _ = server.stop(a);
        var c = try server.admin(a, null);
        defer c.deinit();
        for ([_][]const u8{
            "CREATE GRAPH g2",
            "CREATE USER stays SET PASSWORD '" ++ pw ++ "'",
            "ALTER USER stays SET ROLE readonly",
            "GRANT READ ON GRAPH g2 TO stays",
            "CREATE POLICY stays ON GRAPH g2 FOR READ",
            "CREATE ROLE lost",
        }) |q| try run(a, &c, &bad, "setup", q);
    }
    // What the older version left: a record gone with the chain still counting
    // it (RecordCountMismatch).
    {
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        const store = try graph_store.initGlobalStore(a, data);
        defer {
            execution.cleanupCatalogInstance();
            graph_store.deinitGlobalStore();
            graph_store.setDataDirOverride(a, null);
        }
        var agm = try AuthGraphManager.init(a, store);
        defer agm.deinit();
        const role = agm.storage.getRoleByName("lost") orelse return error.NoRoleNode;
        try agm.storage.removeRole(role.id);
        store.saveIfDirty();
    }
    // Refused, promptly, with the way out; nothing listens.
    {
        const quic = try util.formatAddr(a, try util.getRandomPort());
        defer a.free(quic);
        var handle = try util.spawnServer(a, &.{ exe, "serve", "--listen", quic, "--data-dir", data }, util.TestEnv.grpcPlaintext());
        defer handle.deinit();
        var waited: usize = 0;
        while (util.processAlive(handle.child.id.?) and waited < 60_000) : (waited += 20) sleepMs(20);
        try testing.expect(!util.processAlive(handle.child.id.?));
        const text = try handle.readLogTail(a, 1 << 20);
        defer a.free(text);
        for ([_][]const u8{ "RecordCountMismatch", "Refusing to start", "geode auth reseal --data-dir" }) |needle| {
            if (std.mem.indexOf(u8, text, needle) != null) continue;
            std.debug.print("the refusal does not say \"{s}\"\n", .{needle});
            bad += 1;
        }
    }
    // It shows what is wrong and changes nothing until told to.
    try expectReseal(a, &.{ "--data-dir", data }, false, &.{ "RecordCountMismatch", "at least 1 sealed records are gone", "cannot tell which", "user 'geode': role admin\n", "user 'stays': role readonly\n  grant READ on graph 'g2'\n", "Nothing was changed", "--accept-unverified" });
    try testing.expect(!try chainVerifies(a, data));
    // A policy can allow or deny: not without a word about it.
    try expectReseal(a, &.{ "--data-dir", data, "--accept-unverified" }, false, &.{ "policy:stays", "must be confirmed or dropped first", "nothing was changed" });
    try testing.expect(!try chainVerifies(a, data));
    try expectReseal(a, &.{ "--data-dir", data, "--accept-unverified", "--confirm", "user:geode", "--confirm", "user:stays", "--confirm", "grant:READ:g2:stays", "--confirm", "policy:stays" }, true, &.{ "at least 1 sealed records are gone", "resealed successfully" });
    try expectAudited(a, data, "at least 1 sealed records are gone");
    if (!try chainVerifies(a, data)) bad += 1;
    try testing.expectEqual(@as(usize, 0), bad);
    var server = try Server.start(a, data);
    defer _ = server.stop(a);
    var u = try server.login(a, "stays", pw, "g2");
    defer u.deinit();
    try run(a, &u, &bad, "after the reseal", "MATCH (n) RETURN count(n) AS c");
    var c = try server.admin(a, null);
    defer c.deinit();
    for ([_][]const u8{ "DROP POLICY stays", "REVOKE READ ON GRAPH g2 FROM stays", "DROP USER stays" }) |q| try run(a, &c, &bad, "after the reseal", q);
    try testing.expectEqual(@as(usize, 0), bad);
}

/// Runs `geode auth reseal` with `args`, which must succeed or not, and say
/// every one of `says`.
fn expectReseal(a: std.mem.Allocator, args: []const []const u8, ok: bool, says: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.appendSlice(a, &.{ exe, "auth", "reseal" });
    try argv.appendSlice(a, args);
    const r = try runGeode(a, argv.items);
    defer a.free(r.stdout);
    defer a.free(r.stderr);
    var wrong = (r.term == .exited and r.term.exited == 0) != ok;
    for (says) |text| if (std.mem.indexOf(u8, r.stderr, text) == null) {
        std.debug.print("reseal does not say \"{s}\"\n", .{text});
        wrong = true;
    };
    if (!wrong) return;
    std.debug.print("geode auth reseal: {any}\n{s}\n", .{ r.term, r.stderr });
    return error.WrongReseal;
}

/// The audit log has the reseal, before and after, with `text`, and verifies.
fn expectAudited(a: std.mem.Allocator, data: []const u8, text: []const u8) !void {
    const path = try std.fmt.allocPrint(a, "{s}/audit.jsonl", .{data});
    defer a.free(path);
    const log = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
    defer a.free(log);
    for ([_][]const u8{ "AUTH_CHAIN_RESEAL_ACCEPTED", "AUTH_CHAIN_RESEALED", text }) |needle| {
        if (std.mem.indexOf(u8, log, needle) != null) continue;
        std.debug.print("the audit log has no \"{s}\":\n{s}\n", .{ needle, log });
        return error.NotAudited;
    }
    const r = try runGeode(a, &.{ exe, "audit", "verify", "--file", path });
    defer a.free(r.stdout);
    defer a.free(r.stderr);
    if (r.term == .exited and r.term.exited == 0) return;
    std.debug.print("geode audit verify: {any}\n{s}{s}\n", .{ r.term, r.stdout, r.stderr });
    return error.AuditLogInvalid;
}

fn makeStore(a: std.mem.Allocator, data: []const u8) !void {
    const pw = "Correct Horse Battery Staple 1";
    var bad: usize = 0;
    {
        var server = try Server.start(a, data);
        defer _ = server.stop(a);
        var c = try server.admin(a, null);
        defer c.deinit();
        for ([_][]const u8{
            "CREATE USER honest SET PASSWORD '" ++ pw ++ "'",
            "CREATE USER raised SET PASSWORD '" ++ pw ++ "'",
            "CREATE POLICY pol ON GRAPH default FOR READ",
        }) |q| try run(a, &c, &bad, "setup", q);
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

/// Somebody without the key makes one user a superuser and adds a role.
fn tamper(a: std.mem.Allocator, data: []const u8) !void {
    execution.cleanupCatalogInstance();
    graph_store.deinitGlobalStore();
    const store = try graph_store.initGlobalStore(a, data);
    defer {
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        graph_store.setDataDirOverride(a, null);
    }
    var agm = try AuthGraphManager.init(a, store);
    defer agm.deinit();
    const uid = (try agm.findUserIdByName("raised")) orelse return error.NoUser;
    try store.setNodeProperty(agm.storage.user_nodes.get(uid).?, "is_superuser", .{ .Bool = true });
    try agm.storage.persistRole(4711, "planted", "", 0, 0, false);
    store.saveIfDirty();
}

// CANARY: REQ=REQ-AUDIT-SECWC-RESEAL-CONFIRMED; FEATURE="AuthInitCLI"; ASPECT=TamperedStore; STATUS=TESTED; TEST=tests/test_audit_security_ddl_concurrency.zig; OWNER=security; UPDATED=2026-12-23
test "SEC-WC: reseal of a store that was tampered with names the records, and signs them only when told to" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("audit-secwc-tampered");
    defer scratch.remove();
    var dir_buf: [256]u8 = undefined;
    const data = try std.fmt.bufPrint(&dir_buf, "{s}/data", .{scratch.path()});
    try makeStore(a, data);
    // An intact chain: nothing to do, whatever the flags.
    try expectReseal(a, &.{ "--data-dir", data, "--accept-unverified" }, true, &.{"nothing to reseal"});
    try tamper(a, data);
    const shown = [_][]const u8{ "'raised' (not as it was signed", "role 4711 'planted' (never signed)", "at least 1 records were added", "cannot tell which" };
    try expectReseal(a, &.{ "--data-dir", data }, false, &(shown ++ .{"Nothing was changed"}));
    try testing.expect(!try chainVerifies(a, data));
    // Without the key nothing can be checked: refused, and no key is made.
    var key_buf: [300]u8 = undefined;
    var away_buf: [300]u8 = undefined;
    const key = try std.fmt.bufPrint(&key_buf, "{s}/.geode_hmac_key", .{data});
    const away = try std.fmt.bufPrint(&away_buf, "{s}/key", .{scratch.path()});
    const cwd = std.Io.Dir.cwd();
    try cwd.rename(key, cwd, away, io);
    try expectReseal(a, &.{ "--data-dir", data, "--accept-unverified" }, false, &.{ "no HMAC key", "nothing was changed", "--new-key" });
    try testing.expectError(error.FileNotFound, cwd.access(io, key, .{}));
    try cwd.rename(away, cwd, key, io);

    try expectReseal(a, &.{ "--data-dir", data, "--accept-unverified" }, true, &(shown ++ .{"resealed successfully"}));
    try expectAudited(a, data, "planted");
    try testing.expect(try chainVerifies(a, data));
}

/// A start with `env` that must be refused, and say every one of `says`.
fn expectStartRefused(a: std.mem.Allocator, data: []const u8, env: []const []const u8, says: []const []const u8) !void {
    const quic = try util.formatAddr(a, try util.getRandomPort());
    defer a.free(quic);
    var handle = try util.spawnServer(a, &.{ exe, "serve", "--listen", quic, "--data-dir", data }, env);
    defer handle.deinit();
    var waited: usize = 0;
    while (util.processAlive(handle.child.id.?) and waited < 60_000) : (waited += 20) sleepMs(20);
    const text = try handle.readLogTail(a, 1 << 20);
    defer a.free(text);
    if (util.processAlive(handle.child.id.?)) {
        std.debug.print("the server started with {s}\n", .{env[env.len - 1]});
        return error.ServerStarted;
    }
    for (says) |needle| if (std.mem.indexOf(u8, text, needle) == null) {
        std.debug.print("the refusal does not say \"{s}\":\n{s}\n", .{ needle, text });
        return error.WrongRefusal;
    };
}

// CANARY: REQ=REQ-AUDIT-SECWC-RESEAL-CONFIRMED; FEATURE="AuthGraphManager Integration"; ASPECT=StartupReseal; STATUS=TESTED; TEST=tests/test_audit_security_ddl_concurrency.zig; OWNER=security; UPDATED=2026-12-23
test "SEC-WC: a start with GEODE_AUTH_RESEAL_CHAIN=1 names the planted records, and signs them only when told to and recorded" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("audit-secwc-startup");
    defer scratch.remove();
    var dir_buf: [256]u8 = undefined;
    const data = try std.fmt.bufPrint(&dir_buf, "{s}/data", .{scratch.path()});
    try makeStore(a, data);
    try tamper(a, data);
    const shown = [_][]const u8{ "'raised' (not as it was signed", "role 4711 'planted' (never signed)", "nothing was changed" };
    try expectStartRefused(a, data, &.{"GEODE_AUTH_RESEAL_CHAIN=1"}, &(shown ++ .{"GEODE_AUTH_RESEAL_ACCEPT_UNVERIFIED=1"}));
    try testing.expect(!try chainVerifies(a, data));
    // An audit log that cannot be written: its parent is a file.
    const no_log = try std.fmt.allocPrint(a, "GEODE_AUDIT_LOG_PATH={s}/.geode_hmac_key/audit.jsonl", .{data});
    defer a.free(no_log);
    try expectStartRefused(a, data, &.{ "GEODE_AUTH_RESEAL_CHAIN=1", "GEODE_AUTH_RESEAL_ACCEPT_UNVERIFIED=1", no_log }, &(shown ++ .{"cannot be recorded"}));
    try testing.expect(!try chainVerifies(a, data));

    const quic = try util.formatAddr(a, try util.getRandomPort());
    defer a.free(quic);
    {
        var handle = try util.spawnServer(a, &.{ exe, "serve", "--listen", quic, "--data-dir", data }, &.{ "GEODE_AUTH_RESEAL_CHAIN=1", "GEODE_AUTH_RESEAL_ACCEPT_UNVERIFIED=1" });
        util.waitForServerReady(a, quic, 60000) catch |err| {
            handle.deinit();
            return err;
        };
        try testing.expectEqual(.exited, handle.stopGracefully(60000));
    }
    try expectAudited(a, data, "planted");
    try testing.expect(try chainVerifies(a, data));
}

// ---------------------------------------------------------------------------
// In process: the server's store, undo log, auth manager and policy hooks.

const HMAC_KEY = [_]u8{0x5c} ** 32;

const World = struct {
    scratch: test_scratch.ScratchDir,
    data: []u8,
    agm: AuthGraphManager,
    cat: policy_catalog.PolicyCatalog,
    catalog: *geode.catalog.Catalog,

    const Hooks = struct {
        fn manager(ctx: *anyopaque) *AuthGraphManager {
            return @ptrCast(@alignCast(ctx));
        }
        fn persist(ctx: *anyopaque, spec: policy_catalog.PolicySpec) anyerror!void {
            try policy_persistence.persistPolicy(manager(ctx), &HMAC_KEY, spec);
        }
        fn drop(ctx: *anyopaque, name: []const u8) anyerror!void {
            try policy_persistence.dropPolicy(manager(ctx), &HMAC_KEY, name);
        }
        fn alter(ctx: *anyopaque, name: []const u8, set_enabled: ?bool, rename_to: ?[]const u8) anyerror!void {
            try policy_persistence.alterPolicy(manager(ctx), &HMAC_KEY, name, set_enabled, rename_to);
        }
    };

    fn init(self: *World) !void {
        const a = testing.allocator;
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        self.scratch = try test_scratch.ScratchDir.create("audit-secwc-unit");
        self.data = try std.fmt.allocPrint(a, "{s}/data", .{self.scratch.path()});
        try std.Io.Dir.cwd().createDirPath(io, self.data);
        const store = try graph_store.initGlobalStore(a, self.data);
        geode.txn_durable_undo.install(try geode.txn_durable_undo.Log.open(a, self.data, null));
        self.catalog = try execution.ensureCatalogInstance(a);
        self.agm = try AuthGraphManager.init(std.heap.smp_allocator, store);
        self.agm.hmac_key = HMAC_KEY;
        _ = try self.agm.createRole(&HMAC_KEY, "seed", "");
        self.cat = policy_catalog.PolicyCatalog.init(std.heap.smp_allocator);
        policy_catalog.setWriteThroughHooks(.{ .ctx = &self.agm, .persist = Hooks.persist, .drop = Hooks.drop, .alter = Hooks.alter });
    }

    fn deinit(self: *World) void {
        const a = testing.allocator;
        policy_catalog.setWriteThroughHooks(null);
        self.cat.deinit();
        self.agm.deinit();
        if (geode.txn_durable_undo.uninstall()) |l| l.close();
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        graph_store.setDataDirOverride(a, null);
        a.free(self.data);
        self.scratch.remove();
    }

    fn quarantined(_: *World) !bool {
        const mg = try graph_store.getGlobalAdapter().?.lookupManagedGraph(graph_store.SECURITY_GRAPH_NAME);
        return mg.quarantine.load(.acquire) != 0;
    }

    fn inCatalog(self: *World, name: []const u8) bool {
        return self.cat.contains(name);
    }

    /// The next start: a manager loaded from the store verifies the chain.
    fn nextStartHas(self: *World, name: []const u8) !bool {
        try self.agm.verifyChain(&HMAC_KEY);
        var fresh = try AuthGraphManager.init(testing.allocator, graph_store.getCurrentGlobalStore().?);
        defer fresh.deinit();
        try fresh.verifyChain(&HMAC_KEY);
        return fresh.findPolicyIdByName(name) != null;
    }

    fn specOf(name: []const u8) policy_catalog.PolicySpec {
        return .{ .name = name, .scope_graph = "default", .actions = &.{.read}, .effect = .allow, .expression_source = "true", .enabled = true };
    }

    const Change = enum { create, alter, drop };

    /// `change` of policy `name` as an auto-commit statement of this thread;
    /// `pause` runs between the change and the statement's end.
    fn statement(self: *World, change: Change, name: []const u8, pause: ?*const fn () void) !void {
        execution.enterEntryPoint();
        defer execution.leaveEntryPoint();
        execution.beginStatementScope(true);
        const r: anyerror!void = switch (change) {
            .create => policy_ddl.create(&self.cat, specOf(name)),
            .alter => policy_ddl.alter(&self.cat, name, false, null),
            .drop => if (policy_ddl.drop(&self.cat, name, false)) |_| {} else |err| err,
        };
        if (pause) |p| p();
        r catch |err| return execution.endStatementFailed(true, err);
        try execution.endStatementSucceeded(true, self.catalog);
    }
};

const Second = struct {
    var world: *World = undefined;
    var change: World.Change = .create;
    var name: []const u8 = "";
    var thread: ?std.Thread = null;
    var ended: std.atomic.Value(bool) = .init(false);
    var ended_early = false;
    var failed: ?anyerror = null;

    fn body() void {
        world.statement(change, name, null) catch |err| {
            failed = err;
        };
        ended.store(true, .release);
    }

    /// Between the first change and its statement's end: runs the second.
    fn race() void {
        ended.store(false, .release);
        failed = null;
        thread = std.Thread.spawn(.{}, body, .{}) catch return;
        for (0..200) |_| {
            if (ended.load(.acquire)) break;
            sleepMs(5);
        }
        ended_early = ended.load(.acquire);
    }
};

// CANARY: REQ=REQ-AUDIT-SECWC-OWN-UNIT; FEATURE="GQL Auth DDL Persistence"; ASPECT=NextChangeRunsInOpenStatement; STATUS=TESTED; TEST=tests/test_audit_security_ddl_concurrency.zig; OWNER=security; UPDATED=2026-12-23
test "SEC-WC: a security change runs while the statement of the one before it is still open" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.statement(.create, "old", null);

    Second.world = &w;
    var bad: usize = 0;
    for ([_]struct { World.Change, []const u8, World.Change, []const u8 }{
        .{ .create, "a", .create, "b" },
        .{ .create, "c", .drop, "a" },
        .{ .alter, "old", .alter, "b" },
        .{ .alter, "c", .drop, "old" },
    }) |pair| {
        Second.change = pair[2];
        Second.name = pair[3];
        w.statement(pair[0], pair[1], Second.race) catch |err| {
            std.debug.print("{t} {s}: {t}\n", .{ pair[0], pair[1], err });
            bad += 1;
        };
        if (Second.thread) |t| t.join();
        if (!Second.ended_early) {
            std.debug.print("{t} {s} waited for the end of the statement of {t} {s}\n", .{ pair[2], pair[3], pair[0], pair[1] });
            bad += 1;
        }
        if (Second.failed) |err| {
            std.debug.print("{t} {s}: {t}\n", .{ pair[2], pair[3], err });
            bad += 1;
        }
    }
    if (try w.quarantined()) {
        std.debug.print("the security graph is quarantined\n", .{});
        bad += 1;
    }
    try testing.expectEqual(@as(usize, 0), bad);
    try testing.expect(try w.nextStartHas("b"));
    try testing.expect(try w.nextStartHas("c"));
    try testing.expect(!try w.nextStartHas("a"));
    try testing.expect(!try w.nextStartHas("old"));
}

// CANARY: REQ=REQ-AUDIT-SECWC-OWN-UNIT; FEATURE="GQL Auth DDL Persistence"; ASPECT=FailedStatementKeepsChange; STATUS=TESTED; TEST=tests/test_audit_security_ddl_concurrency.zig; OWNER=security; UPDATED=2026-12-23
test "SEC-WC: a statement that fails after its security change keeps it, in the store as in memory" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    {
        execution.enterEntryPoint();
        defer execution.leaveEntryPoint();
        execution.beginStatementScope(true);
        try policy_ddl.create(&w.cat, World.specOf("kept"));
        const err = execution.endStatementFailed(true, @as(anyerror, error.QueryCancelled));
        try testing.expectEqual(@as(anyerror, error.QueryCancelled), err);
    }
    try testing.expect(w.inCatalog("kept"));
    try testing.expect(try w.nextStartHas("kept"));
    // The next change seals the chain over it.
    try w.statement(.create, "next", null);
    try testing.expect(try w.nextStartHas("kept"));
    try testing.expect(try w.nextStartHas("next"));
    try testing.expect(!try w.quarantined());
}

/// Another writer: an engine transaction left open on the page of the role
/// record, whose HMAC every chain seal stores.
const Foreign = struct {
    var opened: std.atomic.Value(bool) = .init(false);
    var let_go: std.atomic.Value(bool) = .init(false);
    var failed: ?anyerror = null;

    fn body(node: u64) void {
        write(node) catch |err| {
            failed = err;
        };
        opened.store(true, .release);
    }

    fn write(node: u64) !void {
        const adapter = graph_store.getGlobalAdapter().?;
        var txn: gsa.StatementTxn = undefined;
        try adapter.beginStatementTxnForShard(graph_store.SECURITY_GRAPH_NAME, gs.shard_count.shardOfNode(node), &txn);
        defer txn.commit() catch |err| {
            failed = err;
        };
        try adapter.setNodeProperty(graph_store.SECURITY_GRAPH_NAME, node, "foreign", .{ .Int = 1 });
        opened.store(true, .release);
        while (!let_go.load(.acquire)) sleepMs(1);
    }
};

// CANARY: REQ=REQ-AUDIT-SECWC-CONFLICT-CLEAN; FEATURE="GQL Auth DDL Persistence"; ASPECT=ForeignTxnRefusedFirst; STATUS=TESTED; TEST=tests/test_audit_security_ddl_concurrency.zig; OWNER=security; UPDATED=2026-12-23
test "SEC-WC: a security change that meets another writer's engine transaction is refused with nothing changed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.statement(.create, "old", null);
    const store = graph_store.getCurrentGlobalStore().?;
    const role = (store.getNodesByLabel(graph_store.SECURITY_GRAPH_NAME, "Role") orelse return error.NoRoleNode)[0];
    const node = store.getIdMap(graph_store.SECURITY_GRAPH_NAME).?.nodeSlot(role) orelse return error.NoRoleNode;

    var bad: usize = 0;
    for ([_]struct { World.Change, []const u8 }{ .{ .create, "new" }, .{ .alter, "old" }, .{ .drop, "old" } }) |c| {
        Foreign.opened.store(false, .release);
        Foreign.let_go.store(false, .release);
        Foreign.failed = null;
        const t = try std.Thread.spawn(.{}, Foreign.body, .{node});
        while (!Foreign.opened.load(.acquire)) sleepMs(1);
        const r = w.statement(c[0], c[1], null);
        Foreign.let_go.store(true, .release);
        t.join();
        if (r) |_| {
            std.debug.print("{t} {s} ran beside the other writer\n", .{ c[0], c[1] });
            bad += 1;
        } else |err| if (err != error.WriteConflict) {
            std.debug.print("{t} {s}: {t}, not WriteConflict\n", .{ c[0], c[1], err });
            bad += 1;
        }
        if (Foreign.failed) |err| {
            std.debug.print("the other writer: {t}\n", .{err});
            bad += 1;
        }
        if (try w.quarantined()) {
            std.debug.print("the security graph is quarantined\n", .{});
            return error.SecurityGraphQuarantined;
        }
        if (w.inCatalog("new") or !w.inCatalog("old") or !w.cat.enabledOf("old").?) {
            std.debug.print("the refused {t} {s} changed the catalog\n", .{ c[0], c[1] });
            bad += 1;
        }
        if (try w.nextStartHas("new") or !try w.nextStartHas("old")) {
            std.debug.print("the refused {t} {s} changed the store\n", .{ c[0], c[1] });
            bad += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
    // Again without the other writer.
    try w.statement(.create, "new", null);
    try w.statement(.alter, "old", null);
    try w.statement(.drop, "old", null);
    try testing.expect(try w.nextStartHas("new"));
    try testing.expect(!try w.nextStartHas("old"));
}
