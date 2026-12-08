// SONNY-7109, over the wire: a SIGKILL right after DETACH DELETE of every
// node of a label must not quarantine the graph on the restart.
//
// Found by the SONNY-7103 wire matrix (tests/test_sonny7103_embedding_pin_wire.zig):
// nodes were created under one label, every one of them was DETACH DELETEd,
// and the server was SIGKILLed. On the restart the first-touch hydration
// found 0 live node records against a shard manifest count of 1 and
// quarantined the default graph (58000 DataCorruption); a SIGTERM restart
// was fine.
//
// One server per transport (QUIC, plaintext gRPC), one case per shape:
//   * one plain node, deleted;
//   * many nodes on many shards, deleted;
//   * the SONNY-7103 shape: a vector index, one fast-path CREATE that pins
//     its dimension, a second vector index declared WITH (dimension = 4),
//     the node DETACH DELETEd;
//   * nodes deleted with their edges, half of a label kept;
//   * rounds of vector-indexed creates and full-label deletes under the
//     server's WAL-triggered light checkpoints.
// Whether a checkpoint lands between a delete's page write and its manifest
// is timing over the wire, so this is a guard on the wire path; the
// in-process test (tests/test_sonny7109_full_label_delete_crash.zig) is the
// deterministic reproduction.
// Each case runs on a fresh data directory: set up, delete, SIGKILL,
// restart, then every read must answer (no 58000), the counts must be the
// survivors', and a write and a read after it must work.
//
// CANARY: REQ=REQ-SONNY-7109-FULL-LABEL-DELETE-CRASH; FEATURE="CrashRecovery"; ASPECT=WireSigkillAfterDelete; STATUS=TESTED; TEST=tests/test_sonny7109_full_label_delete_crash_wire.zig; OWNER=storage; UPDATED=2026-12-07

const std = @import("std");
const builtin = @import("builtin");
const geode_test_bin = @import("geode_test_bin");
const testing = std.testing;
const util = @import("proto_test_util.zig");
const schema = @import("schema");

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const Transport = enum { quic, grpc };
/// SONNY-6782: plaintext gRPC is served in Debug only.
const transports: []const Transport = if (util.grpc_plaintext_served) &.{ .quic, .grpc } else &.{.quic};

const Server = struct {
    handle: util.ServerHandle,
    quic_addr: []u8,
    grpc_addr: []u8,

    fn start(allocator: std.mem.Allocator, data_dir: []const u8, log_path: []const u8) !Server {
        const quic_port = try util.getRandomPort();
        var grpc_port = try util.getRandomTcpPort();
        while (grpc_port == quic_port) grpc_port = try util.getRandomTcpPort();
        const quic_addr = try util.formatAddr(allocator, quic_port);
        errdefer allocator.free(quic_addr);
        const grpc_addr = try util.formatAddr(allocator, grpc_port);
        errdefer allocator.free(grpc_addr);
        // No periodic checkpoint inside a case: the crash recovery replays
        // every write since the server's start.
        const cmd = try std.fmt.allocPrint(allocator, "exec '{s}' serve --listen {s} --listen-grpc {s} --data-dir '{s}' --persist-interval 300 2>>'{s}'", .{ geode_test_bin.geode_exe, quic_addr, grpc_addr, data_dir, log_path });
        defer allocator.free(cmd);
        var handle = try util.spawnServer(allocator, &.{ "/bin/sh", "-c", cmd, "--data-dir" }, util.TestEnv.grpcPlaintext());
        errdefer handle.deinit();
        try util.waitForServerReady(allocator, quic_addr, 30000);
        return .{ .handle = handle, .quic_addr = quic_addr, .grpc_addr = grpc_addr };
    }

    /// SIGKILL, and free the addresses.
    fn kill(self: *Server, allocator: std.mem.Allocator) void {
        self.handle.deinit();
        allocator.free(self.quic_addr);
        allocator.free(self.grpc_addr);
    }
};

/// A statement and its VECTOR_F32 parameter `$q` ("[x, y, z]"), if any.
const Stmt = struct { q: []const u8, vec: ?[]const u8 = null };

fn buildParams(allocator: std.mem.Allocator, vec: ?[]const u8) !std.ArrayList(schema.Param) {
    var params = util.emptyParams();
    const text_in = vec orelse return params;
    errdefer {
        for (params.items) |*p| p.deinit(allocator);
        params.deinit(allocator);
    }
    const name = try allocator.dupe(u8, "q");
    errdefer allocator.free(name);
    const type_name = try allocator.dupe(u8, "VECTOR_F32");
    errdefer allocator.free(type_name);
    const text = try allocator.dupe(u8, text_in);
    errdefer allocator.free(text);
    try params.append(allocator, .{
        .name = name,
        .value = .{ .kind = .{ .ext_val = .{ .type_name = type_name, .data = .{ .text = text } } } },
    });
    return params;
}

/// The gRPC test client runs one Execute per connection; the session
/// outlives the connection.
const Client = union(Transport) {
    quic: util.QuicProtoClient,
    grpc: struct { allocator: std.mem.Allocator, addr: []const u8, session_id: []u8 },

    fn connect(allocator: std.mem.Allocator, server: *Server, t: Transport) !Client {
        switch (t) {
            .quic => {
                var c = try util.QuicProtoClient.connect(allocator, server.quic_addr);
                errdefer c.deinit();
                c.watchServerLiveness(server.handle.child.id orelse return error.NoServerPid);
                var h = try c.hello(allocator, util.defaultUsername(), util.defaultPassword());
                defer h.deinit(allocator);
                if (!h.success) return error.HelloFailed;
                return .{ .quic = c };
            },
            .grpc => {
                var c = try util.GrpcProtoClient.connect(allocator, server.grpc_addr);
                defer c.deinit();
                var h = try c.hello(allocator, util.defaultUsername(), util.defaultPassword());
                defer h.deinit(allocator);
                if (!h.success) return error.HelloFailed;
                return .{ .grpc = .{ .allocator = allocator, .addr = server.grpc_addr, .session_id = try allocator.dupe(u8, c.session_id) } };
            },
        }
    }

    fn deinit(self: *Client) void {
        switch (self.*) {
            .quic => |*c| c.deinit(),
            .grpc => |*s| s.allocator.free(s.session_id),
        }
    }

    fn exec(self: *Client, allocator: std.mem.Allocator, q: []const u8) !util.ExecResult {
        return self.execStmt(allocator, .{ .q = q });
    }

    fn execStmt(self: *Client, allocator: std.mem.Allocator, st: Stmt) !util.ExecResult {
        const params = try buildParams(allocator, st.vec);
        switch (self.*) {
            .quic => |*c| return c.executeAndCollect(allocator, st.q, params, 1000),
            .grpc => |*s| {
                var c = try util.GrpcProtoClient.connect(allocator, s.addr);
                defer c.deinit();
                c.session_id = try allocator.dupe(u8, s.session_id);
                return c.executeAndCollect(allocator, st.q, params, 1000);
            },
        }
    }

    fn ok(self: *Client, allocator: std.mem.Allocator, st: Stmt) !void {
        var r = try self.execStmt(allocator, st);
        defer r.deinit(allocator);
        if (r.error_code) |c| {
            std.debug.print("SONNY-7109: setup {s}: {s} {s}\n", .{ st.q, c, r.error_message orelse "" });
            return error.QueryFailed;
        }
    }
};

const Check = struct { query: []const u8, want: i64 };

const Case = struct {
    name: []const u8,
    setup: []const Stmt,
    /// Run after the SIGKILL restart, in order; each must answer `want`.
    checks: []const Check,
};

/// One round of the "churn" case: a vector-indexed node is created, then
/// every node of its label is deleted (one statement, one transaction, each).
const churn_round = [_]Stmt{
    .{ .q = "CREATE (:F7109 {k: 1, femb: $q})", .vec = "[1.0, 2.0, 3.0]" },
    .{ .q = "MATCH (n:F7109) DETACH DELETE n" },
};

const cases = [_]Case{
    .{
        .name = "one node",
        .setup = &.{
            .{ .q = "CREATE (:A7109 {k: 1})" },
            .{ .q = "MATCH (n:A7109) DETACH DELETE n" },
        },
        .checks = &.{
            .{ .query = "MATCH (n) RETURN count(n) AS c", .want = 0 },
            .{ .query = "MATCH (n:A7109) RETURN count(n) AS c", .want = 0 },
        },
    },
    .{
        .name = "many nodes",
        .setup = &.{
            .{ .q = "UNWIND range(0, 300) AS i CREATE (:B7109 {k: i})" },
            .{ .q = "MATCH (n:B7109) DETACH DELETE n" },
        },
        .checks = &.{
            .{ .query = "MATCH (n) RETURN count(n) AS c", .want = 0 },
            .{ .query = "MATCH (n:B7109) RETURN count(n) AS c", .want = 0 },
        },
    },
    .{
        // tests/test_sonny7103_embedding_pin_wire.zig's set-up.
        .name = "vector index",
        .setup = &.{
            .{ .q = "CREATE INDEX p7109 ON P7109 (pemb) USING vector WITH (metric = 'l2')" },
            // The first vector, by the fast-path CREATE, pins 3.
            .{ .q = "CREATE (:P7109 {key: 'first', pemb: $q})", .vec = "[9.0, 9.0, 9.0]" },
            .{ .q = "CREATE INDEX q7109 ON Q7109 (qemb) USING vector WITH (metric = 'l2', dimension = 4)" },
            .{ .q = "MATCH (n:P7109) DETACH DELETE n" },
        },
        .checks = &.{
            .{ .query = "MATCH (n) RETURN count(n) AS c", .want = 0 },
            .{ .query = "MATCH (n:P7109) RETURN count(n) AS c", .want = 0 },
        },
    },
    .{
        .name = "edges, half kept",
        .setup = &.{
            .{ .q = "UNWIND range(0, 40) AS i CREATE (:D7109 {k: i})" },
            .{ .q = "MATCH (d:D7109) CREATE (:C7109 {k: d.k})-[:R7109]->(d)" },
            .{ .q = "MATCH (n:C7109) DETACH DELETE n" },
        },
        .checks = &.{
            .{ .query = "MATCH (n) RETURN count(n) AS c", .want = 40 },
            .{ .query = "MATCH (n:C7109) RETURN count(n) AS c", .want = 0 },
            .{ .query = "MATCH (n:D7109) RETURN count(n) AS c", .want = 40 },
            .{ .query = "MATCH ()-[r]->() RETURN count(r) AS c", .want = 0 },
        },
    },
    .{
        // Rounds of creates and full-label deletes under the server's
        // WAL-triggered light checkpoints, so a checkpoint may write a
        // deleted node's page ahead of its manifest before the SIGKILL. That
        // timing is not under the test's control: over the wire it is a
        // guard, not a reliable reproduction;
        // tests/test_sonny7109_full_label_delete_crash.zig reaches the state
        // deterministically in process, and the SONNY-7103 wire matrix hit
        // it in two of three runs before the fix.
        .name = "churn",
        .setup = &([_]Stmt{.{ .q = "CREATE INDEX f7109 ON F7109 (femb) USING vector WITH (metric = 'l2')" }} ++ churn_round ** 60),
        .checks = &.{
            .{ .query = "MATCH (n) RETURN count(n) AS c", .want = 0 },
            .{ .query = "MATCH (n:F7109) RETURN count(n) AS c", .want = 0 },
        },
    },
};

/// The one integer `q` answers, or null (after printing why).
fn count(allocator: std.mem.Allocator, client: *Client, q: []const u8) !?i64 {
    var r = try client.exec(allocator, q);
    defer r.deinit(allocator);
    if (r.error_code) |c| {
        std.debug.print("SONNY-7109: {s}: {s} {s}\n", .{ q, c, r.error_message orelse "" });
        return null;
    }
    if (r.rows.len != 1 or r.rows[0].len != 1 or r.rows[0][0] != .int) {
        std.debug.print("SONNY-7109: {s}: {d} row(s), not one integer\n", .{ q, r.rows.len });
        return null;
    }
    return r.rows[0][0].int;
}

/// One case on a fresh data directory; the number of checks that fail.
fn runCase(allocator: std.mem.Allocator, transport: Transport, case: Case, case_index: usize) !usize {
    const port = try util.getRandomPort();
    const data_dir = try std.fmt.allocPrint(allocator, "/tmp/geode-sonny7109-{s}-{d}-{d}", .{ @tagName(transport), case_index, port });
    defer allocator.free(data_dir);
    const log_path = try std.fmt.allocPrint(allocator, "{s}.server.log", .{data_dir});
    defer allocator.free(log_path);
    try std.Io.Dir.cwd().createDirPath(io(), data_dir);
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    var keep_log = false;
    defer if (!keep_log) std.Io.Dir.cwd().deleteFile(io(), log_path) catch {};
    errdefer {
        keep_log = true;
        std.debug.print("SONNY-7109: server log kept: {s}\n", .{log_path});
    }

    // Set up and delete, then SIGKILL.
    {
        var server = try Server.start(allocator, data_dir, log_path);
        defer server.kill(allocator);
        var client = try Client.connect(allocator, &server, transport);
        defer client.deinit();
        for (case.setup) |st| try client.ok(allocator, st);
        // The same answers before the crash: the oracle.
        for (case.checks) |chk| {
            const got = try count(allocator, &client, chk.query);
            if (got == null or got.? != chk.want) {
                std.debug.print("SONNY-7109 | {s:<4} | {s:<16} | before the SIGKILL: {s} want {d} got {?d}\n", .{ @tagName(transport), case.name, chk.query, chk.want, got });
                return error.OracleMismatch;
            }
        }
    }

    // SIGKILL restart: every read answers with the survivors' counts, and a
    // write and the read after it work.
    var failed: usize = 0;
    {
        var server = try Server.start(allocator, data_dir, log_path);
        defer server.kill(allocator);
        var client = try Client.connect(allocator, &server, transport);
        defer client.deinit();
        for (case.checks) |chk| {
            const got = try count(allocator, &client, chk.query);
            const pass = got != null and got.? == chk.want;
            if (!pass) failed += 1;
            std.debug.print("SONNY-7109 | {s:<4} | {s:<16} | {s:<40} | want {d} got {?d} | {s}\n", .{
                @tagName(transport), case.name, chk.query, chk.want, got, if (pass) "PASS" else "FAIL",
            });
        }
        const write_ok = blk: {
            var r = try client.exec(allocator, "CREATE (:E7109 {k: 1})");
            defer r.deinit(allocator);
            if (r.error_code) |c| {
                std.debug.print("SONNY-7109: write after restart: {s} {s}\n", .{ c, r.error_message orelse "" });
                break :blk false;
            }
            break :blk true;
        };
        const after = try count(allocator, &client, "MATCH (n:E7109) RETURN count(n) AS c");
        const pass = write_ok and after != null and after.? == 1;
        if (!pass) failed += 1;
        std.debug.print("SONNY-7109 | {s:<4} | {s:<16} | {s:<40} | {s}\n", .{
            @tagName(transport), case.name, "write, then read it", if (pass) "PASS" else "FAIL",
        });
    }
    if (failed > 0) {
        keep_log = true;
        std.debug.print("SONNY-7109: {s} / {s}: {d} check(s) failed (server log kept: {s})\n", .{ @tagName(transport), case.name, failed, log_path });
    }
    return failed;
}

test "SONNY-7109: a SIGKILL right after DETACH DELETE of every node of a label does not quarantine the graph" {
    // SONNY-6770: raw Linux syscalls (SIGSYS on macOS).
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var failed: usize = 0;
    for (transports) |t| {
        for (cases, 0..) |c, i| failed += try runCase(testing.allocator, t, c, i);
    }
    try testing.expectEqual(@as(usize, 0), failed);
}
