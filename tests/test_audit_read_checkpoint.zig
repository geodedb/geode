// RD-5: a checkpoint frees the node copies a graph's reads left behind
// (`GraphStore.scan_hydrated_nodes`, and what the node, edge and adjacency
// caches retired). A read of a session with a tenant ran on the store itself
// with no lock held, so a checkpoint during it freed the nodes in its rows:
// the server died, or the row had other data. A result kept such pointers
// after its statement let go of the graph, too.
//
// CANARY: REQ=REQ-RD-5-READ-CHECKPOINT; FEATURE="StatementIsolation"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_read_checkpoint.zig; OWNER=engine; UPDATED=2026-12-22

const std = @import("std");
const geode_test_bin = @import("geode_test_bin");
const testing = std.testing;
const util = @import("proto_test_util.zig");
const harness = @import("node_scan_stream_harness.zig");

const A = std.heap.smp_allocator;
const n_nodes = 160;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn nap(ms: u64) void {
    io().sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
}

const Conn = union(enum) {
    quic: util.QuicProtoClient,
    grpc: struct { addr: []const u8, session_id: []u8 },

    fn exec(self: *Conn, q: []const u8) !util.ExecResult {
        switch (self.*) {
            .quic => |*c| return c.executeAndCollectWait(A, q, util.emptyParams(), 1000, 120, .{ .while_server_alive_ms = 120_000 }, null),
            // The gRPC test client runs one Execute per connection.
            .grpc => |*s| {
                var c = try util.GrpcProtoClient.connect(A, s.addr);
                defer c.deinit();
                c.session_id = try A.dupe(u8, s.session_id);
                return c.executeAndCollect(A, q, util.emptyParams(), 1000);
            },
        }
    }

    fn must(self: *Conn, q: []const u8) !void {
        var r = try self.exec(q);
        defer r.deinit(A);
        if (r.error_code) |code| {
            std.debug.print("{s} failed: {s} {s}\n", .{ q[0..@min(q.len, 80)], code, r.error_message orelse "" });
            return error.QueryFailed;
        }
    }

    fn deinit(self: *Conn) void {
        switch (self.*) {
            .quic => |*c| c.deinit(),
            .grpc => |*s| A.free(s.session_id),
        }
    }
};

/// Whom the readers log in as: with a row policy, a user it hides rows from.
const Reader = struct { tenant: ?[]const u8 = null, rls: bool = false };
const rls_user = "bob";
const rls_password = "Quiet harbor lantern drifts 27";

const World = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    handle: util.ServerHandle,
    quic_addr: []const u8,
    grpc_addr: []const u8,
    reader: Reader,
    stop: std.atomic.Value(bool) = .init(false),
    writes: std.atomic.Value(u32) = .init(0),

    fn init(self: *World, reader: Reader) !void {
        self.* = .{ .arena = .init(A), .tmp = undefined, .handle = undefined, .quic_addr = undefined, .grpc_addr = undefined, .reader = reader };
        errdefer self.arena.deinit();
        const aa = self.arena.allocator();
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.quic_addr = try util.formatAddr(aa, try util.getRandomPort());
        self.grpc_addr = try util.formatAddr(aa, try util.getRandomTcpPort());
        // Small caches, so that nodes, edges and edge lists are evicted too.
        const env = try std.mem.concat(aa, []const u8, &.{ util.TestEnv.grpcPlaintext(), &.{ "GEODE_NODE_CACHE_ENTRIES=64", "GEODE_EDGE_CACHE_ENTRIES=64", "GEODE_ADJ_CACHE_ENTRIES=64" } });
        self.handle = try util.spawnServer(A, &.{ geode_test_bin.geode_exe, "serve", "--listen", self.quic_addr, "--listen-grpc", self.grpc_addr, "--persist-interval", "100", "--data-dir", try harness.tmpDirRealpathAlloc(aa, &self.tmp.sub_path) }, env);
        errdefer self.handle.deinit();
        try util.waitForServerReady(A, self.quic_addr, 180_000);
        {
            var admin = try self.quicOn(null, null);
            defer admin.deinit();
            try admin.must("CREATE GRAPH big");
            if (reader.tenant) |t| {
                for ([_][]const u8{ t, "other" }) |name| try admin.must(try std.fmt.allocPrint(aa, "CALL geode.tenant.create('{s}')", .{name}));
                // What no answer to `t` may hold: rows of another tenant.
                var other = try self.quicOn("big", "other");
                defer other.deinit();
                try hidden(aa, &other);
            }
            if (reader.rls) {
                try admin.must("CREATE USER " ++ rls_user ++ " SET PASSWORD '" ++ rls_password ++ "' ROLE readwrite");
                if (reader.tenant) |t| {
                    try admin.must(try std.fmt.allocPrint(aa, "CALL geode.tenant.grant('" ++ rls_user ++ "', '{s}')", .{t}));
                    try admin.must("GRANT ALL ON GRAPH big TO " ++ rls_user);
                }
                try admin.must("CREATE POLICY own_rows ON GRAPH * FOR READ USING owner = current_user()");
            }
        }
        var c = try self.quic();
        defer c.deinit();
        // Nor rows of another owner.
        if (reader.rls) try hidden(aa, &c);
        for (0..n_nodes) |k| try c.must(try std.fmt.allocPrint(aa, "CREATE (:S {{k: {d}, s: 's-{d}', v: 0, owner: '" ++ rls_user ++ "', l: ['s-{d}', 's-x']}})", .{ k, k, k }));
        for (0..n_nodes - 1) |k| try c.must(try std.fmt.allocPrint(aa, "MATCH (a:S {{k: {d}}}), (b:S {{k: {d}}}) CREATE (a)-[:N {{w: 's-{d}', owner: '" ++ rls_user ++ "'}}]->(b)", .{ k, k + 1, k }));
    }

    /// Rows the shapes would match, of whoever `c` is and an owner who is
    /// not the readers' user.
    fn hidden(aa: std.mem.Allocator, c: *Conn) !void {
        for (0..40) |k| try c.must(try std.fmt.allocPrint(aa, "CREATE (:S {{k: {d}, s: 'hidden-{d}', v: 0, owner: 'eve', l: ['hidden', 'hidden']}})", .{ k, k }));
    }

    fn deinit(self: *World) void {
        self.handle.deinit();
        self.tmp.cleanup();
        self.arena.deinit();
    }

    fn username(self: *const World) []const u8 {
        return if (self.reader.rls) rls_user else util.defaultUsername();
    }

    fn password(self: *const World) []const u8 {
        return if (self.reader.rls) rls_password else util.defaultPassword();
    }

    fn quic(self: *World) !Conn {
        return self.quicAs("big", self.reader.tenant, self.username(), self.password());
    }

    fn quicOn(self: *World, graph: ?[]const u8, tenant: ?[]const u8) !Conn {
        return self.quicAs(graph, tenant, util.defaultUsername(), util.defaultPassword());
    }

    fn quicAs(self: *World, graph: ?[]const u8, tenant: ?[]const u8, user: []const u8, pass: []const u8) !Conn {
        var c = try util.QuicProtoClient.connect(A, self.quic_addr);
        errdefer c.deinit();
        c.watchServerLiveness(self.handle.child.id.?);
        var h = try c.helloWith(A, user, pass, graph, tenant);
        defer h.deinit(A);
        if (!h.success) {
            std.debug.print("HELLO {s} on {s}: {s}\n", .{ user, graph orelse "-", h.error_message });
            return error.HelloFailed;
        }
        return .{ .quic = c };
    }

    fn grpc(self: *World) !Conn {
        var c = try util.GrpcProtoClient.connect(A, self.grpc_addr);
        defer c.deinit();
        var h = try c.helloWithTenant(A, self.username(), self.password(), self.reader.tenant);
        defer h.deinit(A);
        if (!h.success) return error.HelloFailed;
        var conn = Conn{ .grpc = .{ .addr = self.grpc_addr, .session_id = try A.dupe(u8, c.session_id) } };
        errdefer conn.deinit();
        try conn.must("USE GRAPH big");
        return conn;
    }

    /// Something for every tick to checkpoint.
    fn write(self: *World) void {
        var c = self.quic() catch return;
        defer c.deinit();
        var i: usize = 0;
        while (!self.stop.load(.acquire)) : (i += 1) {
            c.must(if (i % 2 == 0) "CREATE (:W {i: 1})" else "MATCH (n:S {k: 5}) SET n.v = n.v + 1") catch return;
            _ = self.writes.fetchAdd(1, .monotonic);
            nap(5);
        }
    }

    fn dead(self: *World) bool {
        return !util.processAlive(self.handle.child.id.?);
    }

    fn report(self: *World, q: []const u8) void {
        std.debug.print("the server died during: {s}\n", .{q});
        const log = self.handle.readLogTail(A, 6000) catch return;
        defer A.free(log);
        std.debug.print("{s}\n", .{log});
    }
};

/// `rows` rows (0: however many there are); a one-cell answer is `value`.
const Shape = struct { q: []const u8, rows: usize, value: ?i64 = null };

const pairs = "MATCH (x:S), (y:S) WHERE x.k + y.k < 38 ";
const shapes = [_]Shape{
    .{ .q = pairs ++ "RETURN x.s AS i, y.s AS j ORDER BY i, j", .rows = 741 },
    .{ .q = pairs ++ "RETURN x, y NEXT RETURN count(x.s) AS c", .rows = 1, .value = 741 },
    .{ .q = pairs ++ "RETURN x.s AS i, y.s AS j NEXT RETURN i, j", .rows = 741 },
    .{ .q = "MATCH (x:S), (y:S) WHERE x.k + y.k = 159 RETURN x, y", .rows = 160 },
    .{ .q = "MATCH (x:S), (y:S) WHERE x.s = y.s AND x.k + y.k >= 0 RETURN x.s, y.s", .rows = 160 },
    .{ .q = "MATCH (a:S)-[e:N]->(b:S), (c:S) WHERE a.k + c.k < 38 RETURN a, e, b, c.s", .rows = 741 },
    .{ .q = "MATCH (a:S)-[:N]->{1,3}(b:S), (c:S) WHERE a.k + c.k < 38 RETURN count(b.s)", .rows = 1, .value = 2223 },
    .{ .q = pairs ++ "RETURN x.s AS s, count(y.s) AS c GROUP BY s ORDER BY s", .rows = 38 },
    .{ .q = pairs ++ "AND COUNT { MATCH (x)-[:N]->(z:S) WHERE z.s <> '' } = 1 RETURN x.s, y", .rows = 741 },
    .{ .q = pairs ++ "AND EXISTS { MATCH (x)-[:N]->(z:S) WHERE z.k > y.k } RETURN x.s, y", .rows = 380 },
    // On threads of their own: an arm of a UNION, the algorithms' workers.
    .{ .q = "MATCH (x:S) RETURN x UNION ALL MATCH (y:S) WHERE y.k < 20 RETURN y AS x", .rows = 180 },
    .{ .q = "MATCH (x:S) RETURN x.s AS s UNION MATCH (y:S) WHERE y.k < 20 RETURN y.s AS s", .rows = 160 },
    .{ .q = "MATCH (x:S) RETURN x.l AS l UNION ALL MATCH (y:S) WHERE y.k < 20 RETURN y.l AS l", .rows = 180 },
    .{ .q = "MATCH (a:S)-[e:N]->(b:S) RETURN a, e, b UNION ALL MATCH (a:S)-[e:N]->(b:S) WHERE a.k < 20 RETURN a, e, b UNION ALL MATCH (a:S)-[e:N]->(b:S) WHERE a.k < 10 RETURN a, e, b", .rows = 189 },
    .{ .q = "MATCH (x:S) RETURN count(x) AS c UNION ALL MATCH (y:S) WHERE y.k >= 0 RETURN count(y) AS c UNION ALL MATCH (z:S) WHERE COUNT { MATCH (z)-[:N]->(:S) } = 2 RETURN 160 AS c", .rows = 2, .value = 160 },
    .{ .q = "MATCH (x:S) RETURN x.s AS s INTERSECT MATCH (y:S) WHERE y.k < 20 RETURN y.s AS s", .rows = 20 },
    .{ .q = "MATCH (x:S) RETURN x.s AS s EXCEPT MATCH (y:S) WHERE y.k < 20 RETURN y.s AS s", .rows = 140 },
    .{ .q = "CALL algo.degree.stream() YIELD nodeId, degree RETURN nodeId, degree", .rows = 0 },
};

fn check(r: *const util.ExecResult, s: Shape) !void {
    if (r.error_code) |code| {
        std.debug.print("{s}: {s} {s}\n", .{ s.q, code, r.error_message orelse "" });
        return error.QueryFailed;
    }
    errdefer std.debug.print("wrong answer: {s}: {d} rows\n", .{ s.q, r.rows.len });
    if (s.rows > 0) try testing.expectEqual(s.rows, r.rows.len);
    if (s.value) |v| {
        for (r.rows) |row| try testing.expectEqual(v, row[0].int);
        return;
    }
    for (r.rows) |row| for (row) |cell| switch (cell) {
        .string => |str| try testing.expect(std.mem.startsWith(u8, str, "s-")),
        .node => |n| {
            try testing.expectEqual(@as(usize, 1), n.label_count);
            try testing.expectEqual(@as(usize, 5), n.property_count);
        },
        // The edges form one chain: a row (a, e, b, ..) holds a's edge to b.
        .edge => |e| {
            try testing.expectEqualStrings("N", e.label);
            try testing.expectEqual(row[0].node.id, e.from_id);
            try testing.expectEqual(row[2].node.id, e.to_id);
        },
        else => {},
    };
}

fn longReads(reader: Reader) !void {
    var w: World = undefined;
    try w.init(reader);
    defer w.deinit();
    const writer = try std.Thread.spawn(.{}, World.write, .{&w});
    defer writer.join();
    defer w.stop.store(true, .release);
    var q = try w.quic();
    defer q.deinit();
    var g: ?Conn = if (util.grpc_plaintext_served) try w.grpc() else null;
    defer if (g) |*c| c.deinit();
    for (0..2) |_| for (shapes) |s| {
        for ([_]?*Conn{ &q, if (g) |*c| c else null }) |conn| {
            const c = conn orelse continue;
            var r = c.exec(s.q) catch |err| {
                nap(200);
                if (!w.dead()) return err;
                w.report(s.q);
                return error.ServerDied;
            };
            defer r.deinit(A);
            try check(&r, s);
        }
    };
    try testing.expect(w.writes.load(.monotonic) > 10);
}

test "RD-5: checkpoints during long reads of a tenant's session" {
    try longReads(.{ .tenant = "acme" });
}

test "RD-5: checkpoints during long reads of a session without a tenant" {
    try longReads(.{});
}

test "RD-5: checkpoints during long reads under a row policy" {
    try longReads(.{ .rls = true });
}

test "RD-5: checkpoints during long reads under a row policy in a tenant" {
    try longReads(.{ .tenant = "acme", .rls = true });
}

/// The rows of a statement are sent after it let go of its graph, and a client
/// that reads slowly makes that last.
fn slowClient(reader: Reader) !void {
    var w: World = undefined;
    try w.init(reader);
    defer w.deinit();
    const aa = w.arena.allocator();
    const text = try aa.alloc(u8, 8_000);
    @memset(text, 's');
    var c = try w.quic();
    defer c.deinit();
    for (0..n_nodes) |k| try c.must(try std.fmt.allocPrint(aa, "CREATE (:B {{k: {d}, s: '{s}'}})", .{ k, text }));
    const writer = try std.Thread.spawn(.{}, World.write, .{&w});
    defer writer.join();
    defer w.stop.store(true, .release);
    // Many pages of rows, more than a client that reads nothing takes. The
    // written nodes are the ones a result holds by pointer into the store.
    for ([_][]const u8{
        "MATCH (x:B), (y:S) WHERE y.k < 40 SET x.v = 1 RETURN x",
        "MATCH (x:B), (y:S) WHERE y.k < 40 SET x.v = 1 RETURN x.s, y",
        "MATCH (x:B), (y:S) WHERE y.k < 40 RETURN x, y",
        "MATCH (x:B), (y:S) WHERE y.k < 40 RETURN x.s AS s ORDER BY x.k",
    }) |q| {
        try c.quic.writeMessage(.{ .execute = .{ .query = q, .session_id = c.quic.session_id, .params = util.emptyParams() } });
        nap(2500);
        var rows: usize = 0;
        var wrong: usize = 0;
        while (true) {
            var pkt = c.quic.readPacketWait(A, .{ .while_server_alive_ms = 60_000 }) catch |err| {
                nap(200);
                std.debug.print("{s}: {s} after {d} values, {d} wrong\n", .{ q, @errorName(err), rows, wrong });
                if (!w.dead()) return err;
                w.report(q);
                return error.ServerDied;
            };
            defer pkt.deinit(A);
            const page = switch ((pkt.quic orelse return error.UnexpectedReply).execute.payload orelse return error.UnexpectedReply) {
                .schema => continue,
                .page => |p| p,
                .@"error" => |e| {
                    std.debug.print("{s}: {s} {s}\n", .{ q, e.code, e.message });
                    return error.QueryFailed;
                },
                else => return error.UnexpectedReply,
            };
            for (page.rows.items) |row| for (row.values.items) |v| {
                rows += 1;
                const kind = v.kind orelse {
                    wrong += 1;
                    continue;
                };
                switch (kind) {
                    .string_val => |s| if (!std.mem.eql(u8, s.value, text)) {
                        wrong += 1;
                    },
                    .node_val => |n| {
                        var good = false;
                        for (n.properties.items) |p| {
                            if (!std.mem.eql(u8, p.key, "s")) continue;
                            const pv = p.value orelse continue;
                            const pk = pv.kind orelse continue;
                            if (pk == .string_val) good = std.mem.eql(u8, pk.string_val.value, text) or std.mem.startsWith(u8, pk.string_val.value, "s-");
                        }
                        if (!good) wrong += 1;
                    },
                    else => wrong += 1,
                }
            };
            if (page.final) break;
        }
        std.debug.print("{s}: {d} values, {d} wrong\n", .{ q, rows, wrong });
        try testing.expectEqual(@as(usize, 0), wrong);
        try testing.expect(rows >= 40 * n_nodes);
    }
}

test "RD-5: checkpoints while a slow client reads the rows of a tenant's session" {
    try slowClient(.{ .tenant = "acme" });
}

test "RD-5: checkpoints while a slow client reads the rows of a session without a tenant" {
    try slowClient(.{});
}
