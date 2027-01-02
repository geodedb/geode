// Audit 2026-12-22: a value in a result never frees through an allocator that
// ended before it.
//
// A JSON document and a typed array kept the allocator they were made with. The
// copy of a read's result is made through one on the stack of the function that
// copies, so freeing the answer of `MATCH (v:Val) WITH v RETURN v`, with a map
// in a property of `v`, called into a dead frame and ended the server. The maps
// a parallel UNION arm computed kept the arm's.
//
// Over QUIC and gRPC, on a real server, in one page and in many: every shape
// answers its rows, and the server outlives the answers.
//
// CANARY: REQ=REQ-RD-5-READ-CHECKPOINT; FEATURE="ExecutionResultOwnership"; ASPECT=ValuesKeepNoAllocator; STATUS=TESTED; TEST=tests/test_audit_value_allocators.zig; OWNER=execution; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");
const geode_test_bin = @import("geode_test_bin");

const n_val = 40;
/// Above `set_operations.PARALLEL_UNION_MIN_POSTING_SIZE`.
const n_big = 600;

/// `first`: the first cell of the first row, when it is a string.
const Case = struct { q: []const u8, rows: ?usize, first: ?[]const u8 = null };

const reads = [_]Case{
    // Nodes, relationships and paths whose properties hold them.
    .{ .q = "MATCH (v:Val) RETURN v", .rows = n_val },
    .{ .q = "MATCH (v:Val) WITH v RETURN v", .rows = n_val },
    .{ .q = "MATCH (v:Val) WITH v ORDER BY v.i LIMIT 5 RETURN v", .rows = 5 },
    .{ .q = "MATCH (a:Val)-[e:L]->(b:Val) WITH a, e, b RETURN a, e, b", .rows = n_val - 1 },
    .{ .q = "MATCH ()-[e:L]->() WITH e RETURN e", .rows = n_val - 1 },
    .{ .q = "MATCH p = (a:Val)-[:L]->(b:Val) RETURN p", .rows = n_val - 1 },
    .{ .q = "MATCH p = (a:Val)-[:L]->(b:Val) WITH p RETURN p, nodes(p)", .rows = n_val - 1 },
    // The values themselves.
    .{ .q = "MATCH (v:Val) RETURN v.owner, v.deep, v.maps, v.arr, v.words", .rows = n_val },
    .{ .q = "MATCH (v:Val) WITH v.owner AS o, v.deep AS d, v.maps AS m, v.arr AS a RETURN o, d, m, a", .rows = n_val },
    .{ .q = "MATCH (v:Val) WITH v, v.owner AS o RETURN v, o, [o, v.deep], {o: o, a: v.arr, v: v}", .rows = n_val },
    .{ .q = "MATCH (v:Val) RETURN DISTINCT v.owner", .rows = 4 },
    .{ .q = "MATCH (v:Val) RETURN DISTINCT v", .rows = n_val },
    .{ .q = "MATCH (v:Val) WITH DISTINCT v.deep AS d RETURN d", .rows = 4 },
    .{ .q = "MATCH (v:Val) WITH v RETURN v, v.owner ORDER BY v.i DESC", .rows = n_val },
    .{ .q = "MATCH (v:Val) WITH v RETURN v.owner ORDER BY v.i SKIP 3 LIMIT 9", .rows = 9 },
    .{ .q = "MATCH (v:Val) RETURN collect(v), collect(v.owner), collect(v.arr), collect({o: v.owner})", .rows = 1 },
    .{ .q = "MATCH (v:Val) WITH collect(v) AS vs, collect(v.maps) AS ms RETURN vs, ms", .rows = 1 },
    .{ .q = "MATCH (v:Val) WITH v.i % 4 AS g, collect(v) AS vs, collect(v.owner) AS os RETURN g, vs, os", .rows = 4 },
    .{ .q = "MATCH (v:Val) WITH collect(v) AS vs FOR x IN vs RETURN x, x.owner", .rows = n_val },
    .{ .q = "MATCH (v:Val) WITH v LIMIT 3 MATCH (w:Val) WHERE w.i < 5 RETURN v, w.owner", .rows = 15 },
    .{ .q = "MATCH (v:Val) WHERE v.i = 1 OPTIONAL MATCH (v)-[e:L]->(w) WITH v, e, w RETURN v, e, w", .rows = 1 },
    // Set operations, NEXT and subqueries. How many rows a set operation keeps
    // of whole nodes and maps is not asked here (null).
    .{ .q = "MATCH (v:Val) RETURN v UNION ALL MATCH (w:Val) WHERE w.i < 5 RETURN w AS v", .rows = n_val + 5 },
    .{ .q = "MATCH (v:Val) RETURN v.owner AS o UNION MATCH (w:Val) RETURN w.owner AS o", .rows = 4 },
    .{ .q = "MATCH (v:Val) RETURN v EXCEPT MATCH (w:Val) WHERE w.i < 5 RETURN w AS v", .rows = null },
    .{ .q = "MATCH (v:Val) RETURN v INTERSECT MATCH (w:Val) WHERE w.i < 5 RETURN w AS v", .rows = null },
    .{ .q = "MATCH (v:Val) RETURN v.owner AS o EXCEPT MATCH (w:Val) WHERE w.i < 2 RETURN w.owner AS o", .rows = 2 },
    .{ .q = "MATCH (v:Big) RETURN v UNION ALL MATCH (w:Big) WHERE w.i < 5 RETURN w AS v", .rows = n_big + 5 },
    .{ .q = "MATCH (v:Big) RETURN v.owner AS o UNION ALL MATCH (w:Big) RETURN w.owner AS o", .rows = 2 * n_big },
    .{ .q = "MATCH (v:Big) RETURN {i: v.i, o: v.owner, l: [{k: v.i}]} AS m UNION ALL MATCH (w:Big) RETURN {i: w.i, o: w.owner, l: [{k: w.i}]} AS m", .rows = 2 * n_big },
    .{ .q = "MATCH (v:Big) RETURN {i: v.i} AS m UNION MATCH (w:Big) RETURN {i: w.i} AS m", .rows = null },
    .{ .q = "MATCH (v:Val) RETURN v, v.owner AS o NEXT RETURN v, o", .rows = n_val },
    .{ .q = "CALL { MATCH (v:Val) RETURN v, v.owner AS o } RETURN v, o", .rows = n_val },
    .{ .q = "CALL { MATCH (v:Val) RETURN v, {a: v.arr, o: v.owner} AS m } WITH v, m RETURN v, m, v.deep", .rows = n_val },
    .{ .q = "MATCH (v:Val) LET o = v.owner, m = {o: v.owner} RETURN v, o, m", .rows = n_val },
    // Functions that read a document.
    .{ .q = "MATCH (v:Val) WITH v, v.owner AS o ORDER BY v.i RETURN jsonb_get(o, '$.k')", .rows = n_val, .first = "bob-0" },
    .{ .q = "MATCH (v:Val) WITH v.owner AS o WHERE jsonb_exists(o, 'k') RETURN o, array_length([o, o])", .rows = n_val },
    .{ .q = "MATCH (v:Val) RETURN jsonb_get(v.deep, '$.a'), v.arr", .rows = n_val },
    .{ .q = "RETURN {a: {b: [1, {c: 'x'}]}}, jsonb('{\"a\": 1}'), array([1, 2])", .rows = 1 },
};

const writes = [_]Case{
    .{ .q = "CREATE (t:Tmp {owner: {k: 'bob'}, arr: array([1, 2])}) RETURN t, t.owner, t.arr", .rows = 1 },
    .{ .q = "MATCH (t:Tmp) SET t.owner = {k: {n: 'eve'}} RETURN t, t.owner", .rows = 1 },
    .{ .q = "MATCH (t:Tmp) WITH t SET t.maps = [jsonb('{\"k\": 1}'), array([1, 2])] RETURN t", .rows = 1 },
    .{ .q = "MERGE (t:Tmp {i: 1}) ON CREATE SET t.owner = {k: 'eve'} RETURN t, t.owner", .rows = 1 },
    .{ .q = "MATCH (t:Tmp {i: 1}), (v:Val {i: 1}) CREATE (t)-[e:M {w: {k: 'x'}}]->(v) RETURN t, e, v", .rows = 1 },
    .{ .q = "MATCH (t:Tmp) DETACH DELETE t", .rows = null },
};

const Kind = std.meta.Tag(Client);
const Client = union(enum) {
    quic: util.QuicProtoClient,
    grpc: util.GrpcProtoClient,

    fn connect(comptime kind: std.meta.Tag(Client), addr: []const u8) !Client {
        const T = if (kind == .quic) util.QuicProtoClient else util.GrpcProtoClient;
        var c = try T.connect(testing.allocator, addr);
        errdefer c.deinit();
        var hello = try c.hello(testing.allocator, util.defaultUsername(), util.defaultPassword());
        defer hello.deinit(testing.allocator);
        if (!hello.success) return error.HelloRefused;
        return @unionInit(Client, @tagName(kind), c);
    }

    fn deinit(self: *Client) void {
        switch (self.*) {
            inline else => |*c| c.deinit(),
        }
    }

    fn run(self: *Client, q: []const u8, page: u32) !util.ExecResult {
        return switch (self.*) {
            inline else => |*c| try c.executeAndCollect(testing.allocator, q, util.emptyParams(), page),
        };
    }
};

/// A server on its data directory, started again when a query ended it.
const World = struct {
    aa: std.mem.Allocator,
    dir: []const u8,
    server: util.ServerHandle = undefined,
    client: ?Client = null,
    kind: Kind = .quic,
    addr: [2][]const u8 = undefined,

    fn start(self: *World) !void {
        self.addr = .{ try util.formatAddr(self.aa, try util.getRandomPort()), try util.formatAddr(self.aa, try util.getRandomTcpPort()) };
        self.server = try util.spawnServer(testing.allocator, &.{ geode_test_bin.geode_exe, "serve", "--listen", self.addr[0], "--listen-grpc", self.addr[1], "--data-dir", self.dir }, util.TestEnv.grpcPlaintext());
        errdefer self.server.deinit();
        util.waitForServerReady(testing.allocator, self.addr[0], 120_000) catch |err| {
            self.server.reportStartupFailure(err);
            return err;
        };
        try self.connect();
    }

    fn connect(self: *World) !void {
        self.disconnect();
        self.client = switch (self.kind) {
            .quic => try Client.connect(.quic, self.addr[0]),
            .grpc => try Client.connect(.grpc, self.addr[1]),
        };
    }

    fn disconnect(self: *World) void {
        if (self.client) |*c| c.deinit();
        self.client = null;
    }

    fn alive(self: *World) bool {
        return util.processAlive(self.server.child.id orelse return false);
    }

    /// True when `c` answered its rows and the server runs on.
    fn right(self: *World, c: Case, page: u32) !bool {
        var ok = true;
        if (self.client.?.run(c.q, page)) |answer| {
            var r = answer;
            defer r.deinit(testing.allocator);
            if (r.error_code) |code| {
                ok = false;
                std.debug.print("[{t} {d}] {s} {s}: {s}\n", .{ self.kind, page, code, r.error_message orelse "", c.q[0..@min(c.q.len, 300)] });
            } else if (c.rows != null and r.rows.len != c.rows.?) {
                ok = false;
                std.debug.print("[{t} {d}] {s}: {d} rows, not {d}\n", .{ self.kind, page, c.q, r.rows.len, c.rows.? });
            } else if (c.first) |want| {
                const got = if (r.rows[0][0] == .string) r.rows[0][0].string else "no string";
                if (!std.mem.eql(u8, want, got)) {
                    ok = false;
                    std.debug.print("[{t} {d}] {s}: {s}, not {s}\n", .{ self.kind, page, c.q, got, want });
                }
            }
        } else |err| {
            ok = false;
            std.debug.print("[{t} {d}] {s}: {t}\n", .{ self.kind, page, c.q, err });
        }
        // The answer is freed after its last page is sent.
        if (ok) if (self.client.?.run("RETURN 1", 10)) |answer| {
            var r = answer;
            r.deinit(testing.allocator);
        } else |err| {
            ok = false;
            std.debug.print("[{t} {d}] {s}: then {t}\n", .{ self.kind, page, c.q, err });
        };
        if (self.alive()) {
            if (ok) return true;
            if (self.connect()) return false else |_| {}
        }
        std.debug.print("[{t} {d}] {s}: ENDED THE SERVER\n", .{ self.kind, page, c.q });
        self.disconnect();
        self.server.deinit();
        try self.start();
        return false;
    }
};

fn seed(w: *World) !void {
    const val = "MATCH (a:Val), (b:Val) WHERE b.i = a.i + 1 CREATE (a)-[:L {w: {k: 'e'}, l: array([1, 2])}]->(b)";
    for ([_]struct { []const u8, usize }{ .{ "Val", n_val }, .{ "Big", n_big } }) |set| {
        var at: usize = 0;
        while (at < set[1]) : (at += 20) {
            var q: std.ArrayList(u8) = .empty;
            try q.appendSlice(w.aa, "CREATE ");
            for (at..at + 20) |i| try q.appendSlice(w.aa, try std.fmt.allocPrint(w.aa, "{s}(:{s} {{i: {d}, owner: {{k: 'bob-{d}'}}, deep: {{a: {{b: [1, {{c: 'x-{d}'}}]}}}}, maps: [jsonb('{{\"k\": 1}}'), jsonb('{{\"k\": 2}}')], arr: array([1, 2, 3]), words: ['a', 'b']}})", .{ if (i > at) ", " else "", set[0], i, i % 4, i % 4 }));
            if (!try w.right(.{ .q = q.items, .rows = null }, 100)) return error.SeedFailed;
        }
    }
    if (!try w.right(.{ .q = val, .rows = null }, 100)) return error.SeedFailed;
}

test "the server outlives every answer that holds maps, documents and arrays" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    if (!util.grpc_plaintext_served) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var root = try scratch.ScratchDir.create("audit-value-allocators");
    defer root.remove();
    var w = World{ .aa = arena.allocator(), .dir = root.path() };
    try w.start();
    defer w.server.deinit();
    defer w.disconnect();
    try seed(&w);

    var failures: usize = 0;
    for ([_]Kind{ .quic, .grpc }) |kind| {
        w.kind = kind;
        try w.connect();
        for ([_]u32{ 5000, 3 }) |page| for (reads) |c| {
            // The answers about :Big in pages of 100.
            if (!try w.right(c, if (std.mem.indexOf(u8, c.q, ":Big") != null) @max(page, 100) else page)) failures += 1;
        };
        for (writes) |c| {
            if (!try w.right(c, 1)) failures += 1;
        }
    }
    if (failures > 0) std.debug.print("{d} of {d} answers failed\n", .{ failures, 2 * (2 * reads.len + writes.len) });
    try testing.expectEqual(@as(usize, 0), failures);
}
