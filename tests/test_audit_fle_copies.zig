// CANARY: REQ=REQ-AUDIT-FLE-COPIES; FEATURE="FieldLevelEncryption"; ASPECT=NoPlaintextInCopies; STATUS=TESTED; TEST=tests/test_audit_fle_copies.zig; OWNER=security; UPDATED=2026-12-22
//
// Audit GS-1/GS-2/GD-2, the copies of the data: a value of a property
// configured for field-level encryption is in plaintext in no server log, no
// backup, no restored directory, no undo log of a transaction a crash ended,
// no Raft snapshot and no file an ordered, spatial or interval index writes;
// written and read over gRPC as over QUIC, with and without GEODE_TDE_KEY.
// Every case runs the geode this build emitted.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const util = @import("proto_test_util.zig");
const fixture = @import("audit_fle_server_fixture.zig");
const geode_test_bin = @import("geode_test_bin");
const quicOk = fixture.quicOk;
const quicAll = fixture.quicAll;
const quicRefused = fixture.quicRefused;
const redacted = fixture.redacted;

const reader = "copyreader";
const reader_password = "Reader Copies Passphrase 1";
const tde_key = "7e" ** 32;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn freshDir(buf: []u8, comptime name: []const u8) ![]const u8 {
    const root = try std.fmt.bufPrint(buf, "/tmp/geode-" ++ name ++ "-{d}", .{std.os.linux.getpid()});
    std.Io.Dir.cwd().deleteTree(io(), root) catch {};
    try std.Io.Dir.cwd().createDirPath(io(), root);
    return root;
}

/// No plaintext in the directory, nor in the server's log. The point's
/// coordinates are searched as the doubles a point is stored as.
fn expectClean(root: []const u8, when: []const u8) !void {
    try fixture.expectNoneOnDisk(root, when);
    for ([_]f64{ point_x, point_y }) |c| {
        if (try fixture.dirContains(root, &std.mem.toBytes(c))) {
            std.debug.print("coordinate {d} is on disk {s}\n", .{ c, when });
            return error.PlaintextAtRest;
        }
    }
    for ([_][]const u8{ "12.345678901", "1234567891" }) |s| if (try fixture.dirContains(root, s)) {
        std.debug.print("{s} is on disk {s}\n", .{ s, when });
        return error.PlaintextAtRest;
    };
}

const point_x: f64 = 12.345678901234;
const point_y: f64 = 54.321098765432;

const Grpc = struct {
    server: fixture.Server,
    grpc_addr: []u8,

    fn start(data_dir: []const u8, env: []const []const u8) !Grpc {
        const a = testing.allocator;
        const all_env = try std.mem.concat(a, []const u8, &.{ &.{"GEODE_MASTER_KEY=" ++ fixture.master_key}, util.TestEnv.grpcPlaintext(), env });
        defer a.free(all_env);
        const port = try util.getRandomPort();
        var grpc_port = try util.getRandomTcpPort();
        while (grpc_port == port) grpc_port = try util.getRandomTcpPort();
        const addr = try util.formatAddr(a, port);
        errdefer a.free(addr);
        const grpc_addr = try util.formatAddr(a, grpc_port);
        errdefer a.free(grpc_addr);
        var handle = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--listen-grpc", grpc_addr, "--data-dir", data_dir, "--log-level", "debug" }, all_env);
        errdefer handle.deinit();
        try util.waitForServerReady(a, addr, 60000);
        return .{ .server = .{ .handle = handle, .addr = addr }, .grpc_addr = grpc_addr };
    }

    /// The server's own log holds no secret; then SIGKILL.
    fn kill(self: *Grpc) void {
        self.server.stop();
        testing.allocator.free(self.grpc_addr);
    }

    fn expectLogClean(self: *Grpc) !void {
        const log = try self.server.handle.readLogTail(testing.allocator, 1 << 30);
        defer testing.allocator.free(log);
        for ([_][]const u8{ "SECRET-", fixture.secret_int_text, "12.345678901" }) |s| if (std.mem.indexOf(u8, log, s)) |at| {
            std.debug.print("'{s}' is in the server's log: {s}\n", .{ s, log[at -| 200..@min(log.len, at + 100)] });
            return error.PlaintextInLog;
        };
    }

    /// `q` in a gRPC session of its own; `role` names the FLE role. Plaintext
    /// gRPC is served by Debug builds only (SONNY-6782): others ask over QUIC.
    fn ask(self: *Grpc, user: []const u8, password: []const u8, role: ?[]const u8, q: []const u8) !util.ExecResult {
        const a = testing.allocator;
        if (!util.grpc_plaintext_served) {
            var q_client = if (role) |r| try self.server.asRole(user, password, r) else try self.server.as(user, password);
            defer q_client.deinit();
            return q_client.executeAndCollect(a, q, util.emptyParams(), 100);
        }
        const session = blk: {
            var c = try util.GrpcProtoClient.connect(a, self.grpc_addr);
            defer c.deinit();
            var resp = try geode.grpc_query_transport.helloOn(a, c.stream, try c.stream_ids.take(), .{ .username = user, .password = password, .role = role }, .{});
            defer resp.deinit(a);
            if (!resp.success) return error.HelloRefused;
            break :blk try a.dupe(u8, resp.session_id);
        };
        var c = util.GrpcProtoClient.connect(a, self.grpc_addr) catch |err| {
            a.free(session);
            return err;
        };
        defer c.deinit();
        c.session_id = session;
        return c.executeAndCollect(a, q, util.emptyParams(), 100);
    }

    fn askOk(self: *Grpc, q: []const u8) !void {
        var r = try self.ask(util.defaultUsername(), util.defaultPassword(), "pii", q);
        defer r.deinit(testing.allocator);
        if (r.error_code) |c| {
            std.debug.print("{s}: {s} {?s}\n", .{ q, c, r.error_message });
            return error.UnexpectedStatus;
        }
    }

    fn askOne(self: *Grpc, user: []const u8, password: []const u8, role: ?[]const u8, q: []const u8, want: []const u8) !void {
        var r = try self.ask(user, password, role, q);
        defer r.deinit(testing.allocator);
        if (r.error_code) |c| {
            std.debug.print("{s}: {s} {?s}\n", .{ q, c, r.error_message });
            return error.UnexpectedStatus;
        }
        try testing.expectEqual(@as(usize, 1), r.rows.len);
        try testing.expect(r.rows[0][0] == .string);
        try testing.expectEqualStrings(want, r.rows[0][0].string);
    }
};

/// The rows every later server (after a crash, on a restored copy) returns.
fn expectReadable(server: *fixture.Server) !void {
    var a = try server.admin("pii");
    defer a.deinit();
    var r = try server.as(reader, reader_password);
    defer r.deinit();
    try quicAll(&a, "MATCH (n:Cp {k: 1}) RETURN n.ssn", 1, "SECRET-QUIC");
    try quicAll(&a, "MATCH (n:Cp {k: 2}) RETURN n.ssn", 1, "SECRET-GRPC");
    try quicAll(&a, "MATCH (n:Cp {k: 3}) RETURN n.ssn", 1, "SECRET-KEPT");
    try quicAll(&a, "MATCH (n:Cp {k: 8}) RETURN n.ssn", 1, "SECRET-LABELLED");
    try quicAll(&r, "MATCH (n:Cp) WHERE n.k <= 8 RETURN n.ssn", 8, redacted);
    var i = try a.executeAndCollect(testing.allocator, "MATCH (n:Cp {k: 4}) RETURN n.ssn", util.emptyParams(), 10);
    defer i.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), i.rows.len);
    try testing.expect(i.rows[0][0] == .int);
    try testing.expectEqual(fixture.secret_int, i.rows[0][0].int);
}

fn lifecycle(comptime name: []const u8, env: []const []const u8) !void {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var buf: [64]u8 = undefined;
    const root = try freshDir(&buf, name);
    defer std.Io.Dir.cwd().deleteTree(io(), root) catch {};
    const data_dir = try std.fmt.allocPrint(a, "{s}/data", .{root});
    defer a.free(data_dir);
    try std.Io.Dir.cwd().createDirPath(io(), data_dir);

    {
        var s = try Grpc.start(data_dir, env);
        defer s.kill();
        var c = try s.server.admin("pii");
        defer c.deinit();
        try quicOk(&c, "CREATE USER " ++ reader ++ " SET PASSWORD '" ++ reader_password ++ "' ROLE readonly");
        try quicOk(&c, "CALL geode.fle.configureField('Cp', 'ssn', {visibility: ['pii']})");
        try quicOk(&c, "CALL geode.fle.grantRole('geode', 'pii')");
        // On another label of the same nodes: ordered, spatial, interval.
        try quicOk(&c, "CREATE INDEX cp_ordered ON CpOther(ssn) USING btree");
        try quicOk(&c, "CREATE INDEX cp_spatial FOR (n:CpSpace) ON (n.ssn) USING spatial_geographic");
        try quicOk(&c, "CREATE INDEX cp_interval FOR (n:CpSpan) ON (n.ssn) USING interval_tree");

        try quicOk(&c, "CREATE (:Cp:CpOther {k: 1, ssn: 'SECRET-QUIC'})");
        try s.askOk("CREATE (:Cp:CpOther {k: 2, ssn: 'SECRET-GRPC'})");
        try quicOk(&c, "CREATE (:CpOther:Cp {k: 3, ssn: 'SECRET-KEPT'})");
        try s.askOk("CREATE (:Cp:CpOther {k: 4, ssn: " ++ fixture.secret_int_text ++ "})");
        try quicOk(&c, "CREATE (:CpSpace:Cp {k: 5, ssn: LatLon(54.321098765432, 12.345678901234)})");
        try s.askOk("CREATE (:Cp:CpSpace {k: 6, ssn: LatLon(54.321098765432, 12.345678901234)})");
        try quicOk(&c, "CREATE (:CpSpan:Cp {k: 7, ssn: Range('int4', 1234567891, 1987654321, '[)')})");
        try quicOk(&c, "CREATE (:CpOther {k: 8})");
        try s.askOk("MATCH (n:CpOther {k: 8}) SET n:Cp, n.ssn = 'SECRET-LABELLED'");
        try s.askOne(util.defaultUsername(), util.defaultPassword(), "pii", "MATCH (n:Cp {k: 1}) RETURN n.ssn", "SECRET-QUIC");
        try s.askOne(reader, reader_password, null, "MATCH (n:Cp {k: 2}) RETURN n.ssn", redacted);
        try expectClean(root, "while the server runs");

        // A transaction the crash ends: its undo log is on disk now.
        try quicOk(&c, "START TRANSACTION");
        try quicOk(&c, "MATCH (n:Cp {k: 3}) SET n.ssn = 'SECRET-OPEN'");
        try quicOk(&c, "MATCH (n:Cp {k: 4}) REMOVE n.ssn");
        try quicOk(&c, "MATCH (n:Cp {k: 1}) REMOVE n:Cp");
        try quicOk(&c, "MATCH (n:Cp {k: 2}) DETACH DELETE n");
        try quicOk(&c, "CREATE (:CpOther:Cp {k: 9, ssn: 'SECRET-NEW'})");
        try expectClean(root, "with a transaction open");
        // Errors and refusals are logged; they name no value.
        try quicRefused(&c, "MATCH (n:Cp {k: 3}) SET n.ssn = 'SECRET-BAD' + ", "42000");
        try s.expectLogClean();
    }
    try expectClean(root, "after SIGKILL with a transaction open");

    const restored = blk: {
        var s = try Grpc.start(data_dir, env);
        defer s.kill();
        try expectReadable(&s.server);
        var c = try s.server.admin("pii");
        defer c.deinit();
        try quicAll(&c, "MATCH (n:Cp {k: 9}) RETURN n.ssn", 0, "");
        try expectClean(root, "after the undo");
        for ([_]bool{ false, true }) |compress| {
            var b = try c.backup(a, "full", compress);
            defer b.deinit(a);
            if (!b.success) std.debug.print("backup: {s}\n", .{b.message});
            try testing.expect(b.success);
        }
        try expectClean(root, "with a backup");
        var r = try c.restore(a, null, true);
        defer r.deinit(a);
        if (!r.success) std.debug.print("restore: {s}\n", .{r.message});
        try testing.expect(r.success);
        try expectClean(root, "with a restored copy");
        try s.expectLogClean();
        break :blk try a.dupe(u8, r.restore_dir);
    };
    defer a.free(restored);
    {
        // The FLE catalog is not graph data: an operator brings it, with the
        // key, as the restore documentation says.
        try copyCatalog(data_dir, restored);
        var s = try Grpc.start(restored, env);
        defer s.kill();
        var c = try s.server.admin("pii");
        defer c.deinit();
        try quicAll(&c, "MATCH (n:Cp {k: 1}) RETURN n.ssn", 1, "SECRET-QUIC");
        try quicAll(&c, "MATCH (n:Cp {k: 8}) RETURN n.ssn", 1, "SECRET-LABELLED");
        try s.expectLogClean();
    }
    try expectClean(root, "after serving the restored copy");
}

/// Copy the FLE side files the restored directory lacks.
fn copyCatalog(from: []const u8, to: []const u8) !void {
    var src = try std.Io.Dir.cwd().openDir(io(), from, .{ .iterate = true });
    defer src.close(io());
    var dst = try std.Io.Dir.cwd().openDir(io(), to, .{});
    defer dst.close(io());
    var it = src.iterate();
    while (try it.next(io())) |e| {
        if (e.kind != .file or std.mem.indexOf(u8, e.name, "fle") == null) continue;
        dst.access(io(), e.name, .{}) catch {
            const data = try src.readFileAlloc(io(), e.name, testing.allocator, .limited(1 << 24));
            defer testing.allocator.free(data);
            try dst.writeFile(io(), .{ .sub_path = e.name, .data = data });
        };
    }
}

test "GS-1: no copy of the data holds a protected value in plaintext: indexes, undo after a crash, backup, restore, the server log, over QUIC and gRPC" {
    try lifecycle("flecopies", &.{});
}

test "GS-1: the same with GEODE_TDE_KEY" {
    try lifecycle("flecopies-tde", &.{"GEODE_TDE_KEY=" ++ tde_key});
}

test "GD-2: a cluster node's Raft snapshots hold no protected value in plaintext, and a restarted node reads it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var buf: [64]u8 = undefined;
    const root = try freshDir(&buf, "flecopies-raft");
    defer std.Io.Dir.cwd().deleteTree(io(), root) catch {};
    {
        var s = try fixture.Server.start(root);
        var stopped = false;
        defer if (!stopped) s.stop();
        {
            var c = try s.admin("pii");
            defer c.deinit();
            try quicOk(&c, "CREATE USER " ++ reader ++ " SET PASSWORD '" ++ reader_password ++ "' ROLE readonly");
            try quicOk(&c, "CALL geode.fle.configureField('Cp', 'ssn', {visibility: ['pii']})");
            try quicOk(&c, "CALL geode.fle.grantRole('geode', 'pii')");
        }
        stopped = true;
        try s.stopClean();
    }
    const env = [_][]const u8{"GEODE_RAFT_SNAPSHOT_ENTRIES=10"};
    {
        var s = try fixture.Server.startCluster(root, &env);
        defer s.stop();
        var c = try s.admin("pii");
        defer c.deinit();
        try fixture.firstClusterWrite(&c, "CREATE (:Ready)");
        for (0..40) |i| {
            var q: [128]u8 = undefined;
            try quicOk(&c, try std.fmt.bufPrint(&q, "CREATE (:CpR {{k: {d}}})", .{i}));
            try quicOk(&c, try std.fmt.bufPrint(&q, "MATCH (n:CpR {{k: {d}}}) SET n:Cp, n.ssn = 'SECRET-{d}'", .{ i, i }));
        }
        var tries: usize = 0;
        while (true) : (tries += 1) {
            const log = try s.handle.readLogTail(testing.allocator, 1 << 26);
            defer testing.allocator.free(log);
            if (std.mem.indexOf(u8, log, "snapshot taken") != null) break;
            if (tries == 60) return error.NoSnapshotTaken;
            std.Io.sleep(io(), .{ .nanoseconds = 500 * std.time.ns_per_ms }, .awake) catch {};
        }
        // Each SET found the node created just before it.
        try quicAll(&c, "MATCH (n:Cp {k: 7}) RETURN n.ssn", 1, "SECRET-7");
        try fixture.expectNoneOnDisk(root, "with a Raft snapshot");
    }
    try fixture.expectNoneOnDisk(root, "after SIGKILL");
    {
        var s = try fixture.Server.startCluster(root, &env);
        defer s.stop();
        var c = try s.admin("pii");
        defer c.deinit();
        try fixture.firstClusterWrite(&c, "CREATE (:Ready)");
        // By the label the nodes were created with: with or without an FLE
        // field, a restarted cluster node lists a node twice under a label
        // whose SET entry it replayed (reported separately).
        try quicAll(&c, "MATCH (n:CpR {k: 7}) RETURN n.ssn", 1, "SECRET-7");
        try quicAll(&c, "MATCH (n:CpR {k: 39}) RETURN n.ssn", 1, "SECRET-39");
        var r = try s.as(reader, reader_password);
        defer r.deinit();
        try quicAll(&r, "MATCH (n:CpR) RETURN n.ssn", 40, redacted);
    }
}
