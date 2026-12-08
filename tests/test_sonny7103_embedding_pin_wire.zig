// SONNY-7103 (embedding_space_pinning), over the wire: a vector index's
// dimension pin, once recorded in the catalog, holds on every node write
// path a client reaches, the QUIC fast paths and the /*+BATCH*/ bulk MERGE
// included, after a SIGKILL and after a checkpointed restart, with no vector
// left in the store.
//
// tests/test_sonny7103_embedding_space_pinning.zig pins the executor paths
// in process. The fast paths (`executeBulkSimpleCreate`,
// `executeBulkSimpleMerge`, `executeBatchSimpleMerge`) write through the
// storage adapter and judge a vector by the shared dimension registry
// (`checkBulkVectorDims`), which a restart empties: they see the pin only if
// it is re-armed from the catalog row (`IndexInfo.dimension`).
//
// The matrix: one server per transport (QUIC, plaintext gRPC).
//   * P7103.pemb: an index with no declared dimension, pinned to 3 by its first
//     vector, written by the fast-path CREATE; every P node is then deleted.
//   * Q7103.qemb: an index declared `WITH (dimension = 4)` that never held a
//     vector.
// The pins are set, every P node is deleted, and the matrix is run once
// (it ends by deleting every node of both labels); the server is then
// SIGKILLed right after those deletes (SONNY-7109: such a restart used to
// quarantine the graph), the matrix is run again, the server is SIGKILLed a
// second time, run again, and finally stopped with SIGTERM (checkpoint) and
// run once more. Each run, with no vector stored, writes a vector of the
// wrong dimension on every path (refused, 22000, nothing stored) and of the
// pinned one (accepted), and asks knn() over each property with a query
// vector of the wrong dimension (refused, 22000) and of the pinned one
// (answers).
//
// CANARY: REQ=REQ-SONNY-7103-EMBEDDING-SPACE-PINNING; FEATURE="VectorIndex"; ASPECT=WirePathMatrix; STATUS=TESTED; TEST=tests/test_sonny7103_embedding_pin_wire.zig; OWNER=index; UPDATED=2026-12-04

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
        const cmd = try std.fmt.allocPrint(allocator, "exec '{s}' serve --listen {s} --listen-grpc {s} --data-dir '{s}' --persist-interval 300 2>>'{s}'", .{ geode_test_bin.geode_exe, quic_addr, grpc_addr, data_dir, log_path });
        defer allocator.free(cmd);
        var handle = try util.spawnServer(allocator, &.{ "/bin/sh", "-c", cmd, "--data-dir" }, util.TestEnv.grpcPlaintext());
        errdefer handle.deinit();
        try util.waitForServerReady(allocator, quic_addr, 30000);
        return .{ .handle = handle, .quic_addr = quic_addr, .grpc_addr = grpc_addr };
    }

    /// SIGTERM, then wait for the server to exit (its shutdown checkpoint).
    fn stop(self: *Server) !void {
        const pid = self.handle.child.id orelse return error.NoServerPid;
        try std.posix.kill(pid, .TERM);
        var waited_ms: u64 = 0;
        while (util.processAlive(pid)) : (waited_ms += 100) {
            if (waited_ms >= 60_000) return error.ServerDidNotStop;
            io().sleep(.fromMilliseconds(100), .awake) catch {};
        }
    }

    /// SIGKILL (a no-op after `stop`), and free the addresses.
    fn kill(self: *Server, allocator: std.mem.Allocator) void {
        self.handle.deinit();
        allocator.free(self.quic_addr);
        allocator.free(self.grpc_addr);
    }
};

/// A named VECTOR_F32 parameter ("[x, y, z]").
const VParam = struct { name: []const u8, text: []const u8 };

fn buildParams(allocator: std.mem.Allocator, vparams: []const VParam) !std.ArrayList(schema.Param) {
    var params = util.emptyParams();
    errdefer {
        for (params.items) |*p| p.deinit(allocator);
        params.deinit(allocator);
    }
    for (vparams) |vp| {
        const name = try allocator.dupe(u8, vp.name);
        errdefer allocator.free(name);
        const type_name = try allocator.dupe(u8, "VECTOR_F32");
        errdefer allocator.free(type_name);
        const text = try allocator.dupe(u8, vp.text);
        errdefer allocator.free(text);
        try params.append(allocator, .{
            .name = name,
            .value = .{ .kind = .{ .ext_val = .{ .type_name = type_name, .data = .{ .text = text } } } },
        });
    }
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

    fn exec(self: *Client, allocator: std.mem.Allocator, q: []const u8, vparams: []const VParam) !util.ExecResult {
        const params = try buildParams(allocator, vparams);
        switch (self.*) {
            .quic => |*c| return c.executeAndCollect(allocator, q, params, 1000),
            .grpc => |*s| {
                var c = try util.GrpcProtoClient.connect(allocator, s.addr);
                defer c.deinit();
                c.session_id = try allocator.dupe(u8, s.session_id);
                return c.executeAndCollect(allocator, q, params, 1000);
            },
        }
    }

    fn rows(self: *Client, allocator: std.mem.Allocator, q: []const u8, vparams: []const VParam) !usize {
        var r = try self.exec(allocator, q, vparams);
        defer r.deinit(allocator);
        if (r.error_code) |c| {
            std.debug.print("{s}: {s} {s}\n", .{ q, c, r.error_message orelse "" });
            return error.QueryFailed;
        }
        return r.rows.len;
    }

    fn ok(self: *Client, allocator: std.mem.Allocator, q: []const u8, vparams: []const VParam) !void {
        _ = try self.rows(allocator, q, vparams);
    }
};

/// One write path; "{L}" is the label, "{p}" the indexed property, "{w}" the
/// path's key; `$q` the vector,
/// `$b` the second batch node's.
const Path = struct { name: []const u8, setup: ?[]const u8 = null, write: []const u8, second: bool = false };

const write_paths = [_]Path{
    .{ .name = "executor CREATE", .write = "CREATE (n:{L} {key: '{w}', {p}: $q}) RETURN n.key AS k" },
    .{ .name = "fast-path CREATE", .write = "CREATE (:{L} {key: '{w}', {p}: $q})" },
    .{ .name = "fast-path MERGE ON CREATE SET", .write = "MERGE (n:{L} {key: '{w}'}) ON CREATE SET n.{p} = $q" },
    .{ .name = "fast-path MERGE SET", .setup = "CREATE (:{L} {key: '{w}'})", .write = "MERGE (n:{L} {key: '{w}'}) SET n.{p} = $q" },
    .{ .name = "executor MERGE", .write = "MERGE (n:{L} {key: '{w}'}) ON CREATE SET n.{p} = $q RETURN n.key AS k" },
    .{ .name = "/*+BATCH*/ bulk MERGE", .write = "/*+BATCH*/ MERGE (n:{L} {key: '{w}'}) ON CREATE SET n.{p} = $q; MERGE (m:{L} {key: '{w}x'}) ON CREATE SET m.{p} = $b", .second = true },
    .{ .name = "MATCH ... SET", .setup = "CREATE (:{L} {key: '{w}'})", .write = "MATCH (n:{L}) WHERE n.key = '{w}' SET n.{p} = $q" },
    .{ .name = "UNWIND ... CREATE", .write = "UNWIND [1] AS i CREATE (:{L} {key: '{w}', {p}: $q})" },
};

/// One indexed property and its pin.
const Space = struct { label: []const u8, prop: []const u8, wrong: []const u8, right: []const u8 };
const spaces = [_]Space{
    // Pinned to 3 by its first vector (every vector since deleted).
    .{ .label = "P7103", .prop = "pemb", .wrong = "[1.0, 2.0]", .right = "[1.0, 2.0, 3.0]" },
    // Declared 4 and never held a vector; a 3-dim one is the wrong space.
    .{ .label = "Q7103", .prop = "qemb", .wrong = "[1.0, 2.0, 3.0]", .right = "[1.0, 2.0, 3.0, 4.0]" },
};

const Run = struct {
    allocator: std.mem.Allocator,
    transport: Transport,
    failed: usize = 0,

    fn subst(self: *Run, q: []const u8, sp: Space, key: []const u8) ![]u8 {
        const a = try std.mem.replaceOwned(u8, self.allocator, q, "{L}", sp.label);
        defer self.allocator.free(a);
        const b = try std.mem.replaceOwned(u8, self.allocator, a, "{p}", sp.prop);
        defer self.allocator.free(b);
        return std.mem.replaceOwned(u8, self.allocator, b, "{w}", key);
    }

    fn report(self: *Run, timing: []const u8, label: []const u8, name: []const u8, what: []const u8, detail: []const u8, pass: bool) void {
        if (!pass) self.failed += 1;
        std.debug.print("SONNY-7103 | {s:<4} | {s:<18} | {s:<5} | {s:<30} | {s:<18} | {s} | {s}\n", .{
            @tagName(self.transport), timing, label, name, what, detail, if (pass) "PASS" else "FAIL",
        });
    }

    /// The number of `sp` nodes keyed `key` (or `key`x) that carry its vector.
    fn stored(self: *Run, client: *Client, sp: Space, key: []const u8) !usize {
        var cb: [192]u8 = undefined;
        const q = try std.fmt.bufPrint(&cb, "MATCH (n:{s}) WHERE (n.key = '{s}' OR n.key = '{s}x') AND n.{s} IS NOT NULL RETURN n.key AS k", .{ sp.label, key, key, sp.prop });
        return client.rows(self.allocator, q, &.{});
    }

    fn write(self: *Run, client: *Client, timing: []const u8, sp: Space, p: Path, key: []const u8, vec: []const u8, want_refused: bool) !void {
        if (p.setup) |s| {
            const stmt = try self.subst(s, sp, key);
            defer self.allocator.free(stmt);
            try client.ok(self.allocator, stmt, &.{});
        }
        const stmt = try self.subst(p.write, sp, key);
        defer self.allocator.free(stmt);
        var vps: [2]VParam = .{ .{ .name = "q", .text = vec }, .{ .name = "b", .text = vec } };
        var res = try client.exec(self.allocator, stmt, vps[0..if (p.second) 2 else 1]);
        defer res.deinit(self.allocator);
        const n = try self.stored(client, sp, key);
        var db: [160]u8 = undefined;
        const detail = try std.fmt.bufPrint(&db, "{s} {s} stored {d}", .{ res.error_code orelse "ok", res.error_message orelse "", n });
        const pass = if (want_refused)
            (res.error_code != null and std.mem.eql(u8, res.error_code.?, "22000") and n == 0)
        else
            (res.error_code == null and n == (if (p.second) @as(usize, 2) else 1));
        self.report(timing, sp.label, p.name, if (want_refused) "wrong dim refused" else "pinned dim stored", detail, pass);
    }

    /// Every path, the wrong dimension then the pinned one, on every space;
    /// then knn() with each; then every vector is deleted again.
    fn probe(self: *Run, client: *Client, timing: []const u8, round: usize) !void {
        for (spaces) |sp| {
            for (write_paths, 0..) |p, i| {
                var kb: [32]u8 = undefined;
                const bad = try std.fmt.bufPrint(&kb, "w{d}r{d}", .{ i, round });
                try self.write(client, timing, sp, p, bad, sp.wrong, true);
                var gb: [32]u8 = undefined;
                const good = try std.fmt.bufPrint(&gb, "g{d}r{d}", .{ i, round });
                try self.write(client, timing, sp, p, good, sp.right, false);
            }
            // knn() over the property (`sp.label` is its only carrier, so
            // the index answers).
            {
                var r = try self.knnOn(client, sp, sp.wrong);
                defer r.deinit(self.allocator);
                const pass = r.error_code != null and std.mem.eql(u8, r.error_code.?, "22000");
                self.report(timing, sp.label, "knn()", "wrong dim refused", r.error_code orelse "ran", pass);
            }
            {
                var r = try self.knnOn(client, sp, sp.right);
                defer r.deinit(self.allocator);
                const pass = r.error_code == null and r.rows.len > 0;
                self.report(timing, sp.label, "knn()", "pinned dim answers", r.error_code orelse "ok", pass);
            }
            var db: [96]u8 = undefined;
            try client.ok(self.allocator, try std.fmt.bufPrint(&db, "MATCH (n:{s}) DETACH DELETE n", .{sp.label}), &.{});
        }
    }

    /// knn() over `sp.prop`.
    fn knnOn(self: *Run, client: *Client, sp: Space, vec: []const u8) !util.ExecResult {
        var qb: [160]u8 = undefined;
        const q = try std.fmt.bufPrint(&qb, "UNWIND knn('{s}', $q, 3, 'l2') AS id RETURN id", .{sp.prop});
        return client.exec(self.allocator, q, &.{.{ .name = "q", .text = vec }});
    }
};

/// Runs the matrix for one transport; the number of cells that fail.
fn runTransport(allocator: std.mem.Allocator, transport: Transport) !usize {
    const port = try util.getRandomPort();
    const data_dir = try std.fmt.allocPrint(allocator, "/tmp/geode-sonny7103-pin-{s}-{d}", .{ @tagName(transport), port });
    defer allocator.free(data_dir);
    const log_path = try std.fmt.allocPrint(allocator, "{s}.server.log", .{data_dir});
    defer allocator.free(log_path);
    try std.Io.Dir.cwd().createDirPath(io(), data_dir);
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    var keep_log = false;
    defer if (!keep_log) std.Io.Dir.cwd().deleteFile(io(), log_path) catch {};
    errdefer {
        keep_log = true;
        std.debug.print("SONNY-7103: server log kept: {s}\n", .{log_path});
    }

    var run: Run = .{ .allocator = allocator, .transport = transport };

    // Set up, probe, SIGKILL: the pin the fast-path CREATE established must
    // already be in the catalog (it is recorded when it is set, not at a
    // checkpoint). The probe ends by DETACH DELETEing every node of each
    // label, so the SIGKILL lands right after a full-label delete.
    {
        var server = try Server.start(allocator, data_dir, log_path);
        defer server.kill(allocator);
        var client = try Client.connect(allocator, &server, transport);
        defer client.deinit();
        try client.ok(allocator, "CREATE INDEX p7103 ON P7103 (pemb) USING vector WITH (metric = 'l2')", &.{});
        // The first vector, by the fast-path CREATE, pins 3; then it goes.
        try client.ok(allocator, "CREATE (:P7103 {key: 'first', pemb: $q})", &.{.{ .name = "q", .text = "[9.0, 9.0, 9.0]" }});
        try client.ok(allocator, "MATCH (n:P7103) DETACH DELETE n", &.{});
        try client.ok(allocator, "CREATE INDEX q7103 ON Q7103 (qemb) USING vector WITH (metric = 'l2', dimension = 4)", &.{});
        try run.probe(&client, "before restart", 0);
    }
    // SIGKILL restart (SONNY-7109: the graph must not be quarantined after a
    // crash that followed a full-label DETACH DELETE): probe; SIGKILL again.
    {
        var server = try Server.start(allocator, data_dir, log_path);
        defer server.kill(allocator);
        var client = try Client.connect(allocator, &server, transport);
        defer client.deinit();
        try run.probe(&client, "SIGKILL, restart", 1);
    }
    // Second SIGKILL restart: probe; SIGTERM.
    {
        var server = try Server.start(allocator, data_dir, log_path);
        defer server.kill(allocator);
        var client = try Client.connect(allocator, &server, transport);
        defer client.deinit();
        try run.probe(&client, "2nd SIGKILL", 2);
        try server.stop();
    }
    // Checkpointed restart with no vector stored: probe.
    {
        var server = try Server.start(allocator, data_dir, log_path);
        defer server.kill(allocator);
        var client = try Client.connect(allocator, &server, transport);
        defer client.deinit();
        try run.probe(&client, "SIGTERM, restart", 3);
    }
    if (run.failed > 0) {
        keep_log = true;
        std.debug.print("SONNY-7103: {s}: {d} cell(s) failed (server log kept: {s})\n", .{ @tagName(transport), run.failed, log_path });
    }
    return run.failed;
}

test "SONNY-7103: a recorded vector dimension holds on every wire write path, the fast paths and /*+BATCH*/ included, across a SIGKILL and a checkpointed restart" {
    // SONNY-6770: raw Linux syscalls (SIGSYS on macOS).
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var failed: usize = 0;
    for (transports) |t| failed += try runTransport(testing.allocator, t);
    try testing.expectEqual(@as(usize, 0), failed);
}
