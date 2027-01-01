// GAP-0959 (GD-4), review of fa1262e54: every read shape answers from one
// version of the data, over QUIC and gRPC.
//
// The node scan got a snapshot of its own; the other shapes ran on the live
// store with no lock (one hop, OPTIONAL MATCH, variable length, ...), or on a
// copy for the part the executor read and on the live engine for the rest.
//
// In process, the write is started at a point the test picks, from inside the
// executor's own row loop (`read_budget.test_on_check`). It runs on another
// thread through the production lock or bulk entry point, and the read goes on
// when the write is done, or after `write_window_ms` when the read excludes
// it. Over the wire, real clients read while another writes.
//
// CANARY: REQ=REQ-GAP-0959-READ-REGIME; FEATURE="StatementIsolation"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_read_versions.zig; OWNER=engine; UPDATED=2026-12-22

const std = @import("std");
const geode_test_bin = @import("geode_test_bin");
const testing = std.testing;
const schema = @import("schema");
const protobuf = @import("protobuf");
const geode = @import("geode");
const grpc = @import("grpc_impl").impl;
const util = @import("proto_test_util.zig");
const harness = @import("node_scan_stream_harness.zig");

const graph_store = geode.graph_store;
const read_budget = geode.read_budget;
const node_scan_stream = geode.node_scan_stream;
const user_mgmt = geode.user_management;
const cr = geode.distributed.cluster_replication;
const raft_apply = geode.distributed.raft_apply;
const Harness = harness.Harness;

const A = std.heap.smp_allocator;
const N: usize = 1200;
const write_window_ms: u64 = 400;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn nap(ms: i64) void {
    io().sleep(.fromMilliseconds(ms), .awake) catch {};
}

fn nowMs() u64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io()).nanoseconds, std.time.ns_per_ms));
}

/// What a result of one version looks like while a writer repeats
/// `MATCH (n:S) SET n.v = k`.
const Want = enum { same_v, some_v, one_row, no_row, two_same, sum, hundreds, pairs };
const Read = struct { q: []const u8, want: Want };
const reads = [_]Read{
    .{ .q = "MATCH (n:S) RETURN n.v, n.i", .want = .same_v },
    .{ .q = "MATCH (n:S) RETURN n.v, n.i ORDER BY n.i", .want = .same_v },
    .{ .q = "MATCH (n:S) RETURN DISTINCT n.v", .want = .one_row },
    .{ .q = "MATCH (n:S) RETURN n.v, count(n) GROUP BY n.v", .want = .one_row },
    .{ .q = "MATCH (n:S) RETURN min(n.v), max(n.v)", .want = .two_same },
    .{ .q = "MATCH (n:S) RETURN sum(n.v)", .want = .sum },
    .{ .q = "MATCH (h:H)-[:R]->(n:S) RETURN n.v", .want = .same_v },
    .{ .q = "MATCH (h:H) OPTIONAL MATCH (h)-[:R]->(n:S) RETURN n.v", .want = .same_v },
    .{ .q = "MATCH (h:H {k: 0})-[:R*1..1]->(n:S) RETURN n.v", .want = .same_v },
    .{ .q = "MATCH (h:H), (n:S) RETURN n.v", .want = .same_v },
    .{ .q = "MATCH (n:S) WITH n.v AS v RETURN v", .want = .same_v },
    .{ .q = "MATCH (n:S) WHERE EXISTS { MATCH (h:H)-[:R]->(n) } RETURN n.v", .want = .same_v },
    .{ .q = "MATCH (n:S) RETURN n.v AS v UNION MATCH (n:S) RETURN n.v AS v", .want = .one_row },
    .{ .q = "MATCH (n:S) RETURN n.v AS v INTERSECT MATCH (n:S) RETURN n.v AS v", .want = .one_row },
    .{ .q = "MATCH (n:S) RETURN n.v AS v EXCEPT MATCH (n:S) RETURN n.v AS v", .want = .no_row },
    .{ .q = "MATCH (h:H), (n:S) WHERE n.i < 40 RETURN n.v, length(shortestPath((h)-[*]->(n)))", .want = .some_v },
};

/// Over the wire too: a program that reads two graphs.
const several_graphs = [_]Read{
    .{ .q = "USE GRAPH side; MATCH (n:P) RETURN count(n) AS c; USE GRAPH default; MATCH (n:S) RETURN n.v ORDER BY n.i", .want = .same_v },
    .{ .q = "USE GRAPH side; MATCH (n:P) RETURN count(n) AS c; USE GRAPH default; MATCH (h:H)-[:R]->(n:S) RETURN min(n.v), max(n.v)", .want = .two_same },
};

/// On the graph `side`, while a writer repeats `Wire.sideWrite`.
const side_reads = [_]Read{
    .{ .q = "CALL algo.degree.stream() YIELD nodeId, degree RETURN degree", .want = .pairs },
    .{ .q = "CALL algo.unionFind.stream() YIELD nodeId, setId RETURN count(nodeId)", .want = .hundreds },
    .{ .q = "CALL geode.ts.range(7, 'm', 0, 100000000) YIELD ts, value RETURN ts, value", .want = .hundreds },
    .{ .q = "MATCH (a:P)-[:Q]->(b:P) RETURN count(a)", .want = .hundreds },
};

/// `rows` as integers, column by column.
fn oneVersion(rows: []const []const i64, want: Want) bool {
    switch (want) {
        .same_v => {
            if (rows.len != N) return false;
            for (rows) |r| if (r[0] != rows[0][0]) return false;
            return true;
        },
        .some_v => {
            if (rows.len == 0) return false;
            for (rows) |r| if (r[0] != rows[0][0]) return false;
            return true;
        },
        .one_row => return rows.len == 1,
        .no_row => return rows.len == 0,
        // One count, or that many rows.
        .hundreds => return rows.len > 0 and @mod(if (rows.len == 1) rows[0][0] else @as(i64, @intCast(rows.len)), 100) == 0,
        // Every node has its one edge.
        .pairs => {
            for (rows) |r| if (r[0] != 1) return false;
            return rows.len > 0 and rows.len % 100 == 0;
        },
        .two_same => return rows.len == 1 and rows[0][0] == rows[0][1],
        .sum => return rows.len == 1 and @mod(rows[0][0], @as(i64, N)) == 0,
    }
}

fn seedQueries(aa: std.mem.Allocator) ![]const []const u8 {
    var out = std.ArrayList([]const u8).empty;
    var at: usize = 0;
    while (at < N) : (at += 100) {
        var q = std.ArrayList(u8).empty;
        try q.appendSlice(aa, "CREATE ");
        for (at..at + 100) |i| try q.appendSlice(aa, try std.fmt.allocPrint(aa, "{s}(:S {{i: {d}, v: 1}})", .{ if (i > at) ", " else "", i }));
        try out.append(aa, q.items);
    }
    try out.append(aa, "CREATE (:H {k: 0})");
    try out.append(aa, "MATCH (h:H), (n:S) CREATE (h)-[:R]->(n)");
    return out.items;
}

// ---------------------------------------------------------------------------
// In process: the gRPC Execute handler, the write started from a row loop.
// ---------------------------------------------------------------------------

const Writer = enum { statement, bulk, raft, raft_once };

/// The nodes a bulk or Raft writer changes, one statement each, in this order.
const touched = 12;
fn touchedI(k: usize) i64 {
    return @intCast((k * 437) % N);
}

const Interleave = struct {
    var armed: std.atomic.Value(bool) = .init(false);
    var polls: std.atomic.Value(usize) = .init(0);
    var batches: std.atomic.Value(usize) = .init(0);
    var fire_at: usize = 0;
    var kind: Writer = .statement;
    var done: std.atomic.Value(bool) = .init(false);
    var finished_inside: bool = false;
    var failed: ?anyerror = null;
    var thread: ?std.Thread = null;
    var h: *Harness = undefined;
    var ids: [touched]u64 = undefined;

    fn hook() void {
        if (polls.fetchAdd(1, .acq_rel) == fire_at) fire();
    }

    /// A streamed scan lets go of its locks between batches and polls there.
    fn batchHook() void {
        if (batches.fetchAdd(1, .acq_rel) == fire_at / 700) fire();
    }

    fn fire() void {
        if (!armed.swap(false, .acq_rel)) return;
        thread = std.Thread.spawn(.{}, run, .{}) catch |err| {
            failed = err;
            return;
        };
        const start = nowMs();
        while (!done.load(.acquire) and nowMs() - start < write_window_ms) nap(1);
        finished_inside = done.load(.acquire);
    }

    fn run() void {
        write() catch |err| {
            failed = err;
        };
        done.store(true, .release);
    }

    fn write() !void {
        switch (kind) {
            .statement => {
                const lock = graph_store.acquireGraphWriteLock("default");
                defer graph_store.releaseGraphLock(lock);
                try h.seed(&.{"MATCH (n:S) SET n.v = 2"});
            },
            .bulk => {
                const adapter = graph_store.getGlobalAdapter().?;
                const store = graph_store.getPrimaryGlobalStore(A);
                for (0..touched) |k| {
                    const i = touchedI(k);
                    const r = try adapter.bulkMergeNodeWithReservedIdForTenant("default", store.reserveNodeId(), "S", "i", .{ .Int = i }, &.{ .{ .key = "i", .value = .{ .Int = i } }, .{ .key = "v", .value = .{ .Int = 2 } } }, true, graph_store.DEFAULT_TENANT_ID);
                    if (r.created) return error.BulkMergeCreatedANode;
                }
            },
            .raft_once => {
                const props = [_]cr.Prop{.{ .key = "v", .value = .{ .Int = 2 } }};
                var updates: [touched]cr.NodeUpdate = undefined;
                for (&updates, ids) |*u, id| u.* = .{ .node_id = id, .set_props = &props };
                const payload = try cr.serializeUpdate(A, "default", &updates);
                defer A.free(payload);
                const out = try raft_apply.applyCommand(A, graph_store.getPrimaryGlobalStore(A), .{ .graph_mutation = .{ .graph = "default", .mutation_type = .update, .data = payload, .txn_id = null } }, 900);
                A.free(out);
            },
            .raft => {
                const store = graph_store.getPrimaryGlobalStore(A);
                for (ids, 0..) |id, k| {
                    const props = [_]cr.Prop{.{ .key = "v", .value = .{ .Int = 2 } }};
                    const payload = try cr.serializeUpdate(A, "default", &.{.{ .node_id = id, .set_props = &props }});
                    defer A.free(payload);
                    const out = try raft_apply.applyCommand(A, store, .{ .graph_mutation = .{ .graph = "default", .mutation_type = .update, .data = payload, .txn_id = null } }, 900 + k);
                    A.free(out);
                }
            },
        }
    }

    fn arm(at: usize, w: Writer) void {
        kind = w;
        fire_at = at;
        failed = null;
        thread = null;
        finished_inside = false;
        done.store(false, .release);
        polls.store(0, .release);
        batches.store(0, .release);
        armed.store(true, .release);
        read_budget.test_on_check = hook;
        node_scan_stream.test_between_batches = batchHook;
    }

    /// Whether the write was started, once it is over.
    fn finish() !bool {
        read_budget.test_on_check = null;
        node_scan_stream.test_between_batches = null;
        const started = !armed.swap(false, .acq_rel);
        if (thread) |t| t.join();
        thread = null;
        if (failed) |err| return err;
        return started;
    }
};

fn encodeProto(allocator: std.mem.Allocator, msg: anytype) ![]u8 {
    var aw: std.Io.Writer.Allocating = try .initCapacity(allocator, 256);
    defer aw.deinit();
    try protobuf.encode(&aw.writer, allocator, msg);
    return allocator.dupe(u8, aw.written());
}

fn decodeProto(comptime T: type, allocator: std.mem.Allocator, bytes: []const u8) !T {
    var reader: std.Io.Reader = .fixed(bytes);
    return protobuf.decode(T, &reader, allocator);
}

const InProcess = struct {
    h: Harness,
    auth_was_enabled: bool,
    arena: std.heap.ArenaAllocator,
    store: grpc.SessionStore,
    id: []const u8,

    fn init(self: *InProcess) !void {
        harness.silenceEngineLogs();
        self.h = try Harness.init(testing.allocator);
        errdefer self.h.deinit();
        try self.h.seed(try seedQueries(self.h.arena.allocator()));
        self.auth_was_enabled = user_mgmt.isAuthEnabled();
        user_mgmt.setAuthEnabled(false);
        self.arena = std.heap.ArenaAllocator.init(testing.allocator);
        const ga = self.arena.allocator();
        self.store = grpc.SessionStore.init(ga, .{});
        grpc.setSessionStore(&self.store);
        self.id = try self.store.createSession("", "", null, null, null, false, 0);
        Interleave.h = &self.h;
    }

    fn deinit(self: *InProcess) void {
        grpc.setSessionStore(null);
        self.store.deinit();
        self.arena.deinit();
        user_mgmt.setAuthEnabled(self.auth_was_enabled);
        self.h.deinit();
    }

    fn execute(self: *InProcess, aa: std.mem.Allocator, query: []const u8) !schema.ExecutionResponse {
        const req = try encodeProto(aa, schema.ExecuteRequest{ .session_id = self.id, .query = query, .params = .empty });
        return decodeProto(schema.ExecutionResponse, aa, try grpc.handleExecute(req, self.arena.allocator(), null));
    }

    /// Execute `query` and pull all its rows, as integers.
    fn rows(self: *InProcess, aa: std.mem.Allocator, query: []const u8) ![]const []const i64 {
        const first = try self.execute(aa, query);
        if ((first.payload orelse return error.MissingPayload) != .schema) {
            std.debug.print("{s}: {s} {s}\n", .{ query, first.status.?.status_class, if (first.payload.? == .@"error") first.payload.?.@"error".message else "" });
            return error.QueryFailed;
        }
        var out = std.ArrayList([]const i64).empty;
        while (true) {
            const req = try encodeProto(aa, schema.PullRequest{ .session_id = self.id, .page_size = 5000 });
            const resp = try decodeProto(schema.PullResponse, aa, try grpc.handlePull(req, self.arena.allocator()));
            const page = switch ((resp.response orelse return error.MissingPayload).payload.?) {
                .page => |p| p,
                else => return error.UnexpectedPayload,
            };
            for (page.rows.items) |row| {
                const cells = try aa.alloc(i64, row.values.items.len);
                for (cells, row.values.items) |*c, v| c.* = switch (v.kind orelse return error.NullValue) {
                    .int_val => |x| x.value,
                    else => return error.UnexpectedValueKind,
                };
                try out.append(aa, cells);
            }
            if (page.final) return out.items;
        }
    }
};

/// Where in the row loop the write starts: early, and once most rows are read.
/// A query that an index answers has one step for each value.
const fire_points = [_]usize{ 0, 3, 700, 1500 };

test "GAP-0959: a write inside a read's row loop does not show in part of it" {
    var bad: usize = 0;
    var never: usize = 0;
    for (reads) |r| {
        var started: usize = 0;
        for (fire_points) |at| {
            var p: InProcess = undefined;
            try p.init();
            defer p.deinit();
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            Interleave.arm(at, .statement);
            const got = p.rows(arena.allocator(), r.q);
            if (try Interleave.finish()) started += 1;
            if (!oneVersion(try got, r.want)) {
                bad += 1;
                std.debug.print("mixed versions (write at poll {d}): {s}\n", .{ at, r.q });
            }
            // The next read sees the write.
            if (Interleave.done.load(.acquire)) {
                const after = try p.rows(arena.allocator(), "MATCH (n:S) RETURN min(n.v), max(n.v)");
                try testing.expectEqualSlices(i64, &.{ 2, 2 }, after[0]);
            }
        }
        std.debug.print("write started inside {d} of {d} runs: {s}\n", .{ started, fire_points.len, r.q });
        if (started == 0) never += 1;
    }
    try testing.expectEqual(@as(usize, 0), never);
    try testing.expectEqual(@as(usize, 0), bad);
}

/// A bulk or Raft writer changes `touched` nodes, one statement each: what a
/// read shows of them must be a prefix of that sequence.
fn expectPrefix(rows: []const []const i64) !void {
    var seen: [touched]bool = @splat(false);
    if (rows.len != N) return error.RowsMissing;
    for (rows) |r| {
        if (r[0] != 2) continue;
        for (0..touched) |k| if (touchedI(k) == r[1]) {
            seen[k] = true;
        };
    }
    for (1..touched) |k| if (seen[k] and !seen[k - 1]) {
        std.debug.print("statement {d} shows and statement {d} does not\n", .{ k + 1, k });
        return error.MixedVersions;
    };
}

const sequence_reads = [_][]const u8{
    "MATCH (h:H)-[:R]->(n:S) RETURN n.v, n.i",
    "MATCH (h:H), (n:S) RETURN n.v, n.i",
    "MATCH (n:S) RETURN n.v, n.i",
};

fn sequenceTest(w: Writer) !void {
    var bad: usize = 0;
    for (sequence_reads, 0..) |q, qi| {
        for ([_]usize{ 200, 600, 900 }) |at| {
            var p: InProcess = undefined;
            try p.init();
            defer p.deinit();
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const aa = arena.allocator();
            for (&Interleave.ids, 0..) |*id, k| {
                id.* = @intCast((try p.rows(aa, try std.fmt.allocPrint(aa, "MATCH (n:S {{i: {d}}}) RETURN id(n)", .{touchedI(k)})))[0][0]);
            }
            Interleave.arm(at, w);
            const got = p.rows(aa, q);
            const started = try Interleave.finish();
            // The streamed scan does not poll the row loop's check.
            if (qi < 2) try testing.expect(started);
            expectPrefix(try got) catch |err| {
                if (err != error.MixedVersions) return err;
                bad += 1;
            };
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

test "GAP-0959: bulk statements landing inside a read show as a prefix or not at all" {
    try sequenceTest(.bulk);
}

test "GAP-0959: Raft applies landing inside a read show as a prefix or not at all" {
    try sequenceTest(.raft);
}

test "GAP-0959: a PROFILE counts rows of one version while a Raft apply writes" {
    // The planned run and the executor's.
    const profiled = [_][]const u8{
        "PROFILE MATCH (n:S) WHERE n.v = 1 RETURN n.i",
        "PROFILE MATCH (h:H)-[:R]->(n:S) WHERE n.v = 1 RETURN n.i",
        "PROFILE MATCH (h:H), (n:S) WHERE n.v = 1 RETURN n.i",
        "PROFILE MATCH (n:S) WHERE n.v = 1 WITH n.i AS i RETURN i",
    };
    var bad: usize = 0;
    var landed: usize = 0;
    for (profiled) |q| {
        for ([_]usize{ 200, 600, 900 }) |at| {
            var p: InProcess = undefined;
            try p.init();
            defer p.deinit();
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const aa = arena.allocator();
            for (&Interleave.ids, 0..) |*id, k| {
                id.* = @intCast((try p.rows(aa, try std.fmt.allocPrint(aa, "MATCH (n:S {{i: {d}}}) RETURN id(n)", .{touchedI(k)})))[0][0]);
            }
            Interleave.arm(at, .raft_once);
            const resp = p.execute(aa, q);
            if (try Interleave.finish()) landed += 1;
            const ops = switch ((try resp).payload orelse return error.MissingPayload) {
                .profile => |r| r.ops.items,
                else => return error.UnexpectedPayload,
            };
            // The last operator returns what the statement does.
            var returned: u64 = 0;
            for (ops) |op| returned = op.rows;
            if (returned != N and returned != N - touched) {
                std.debug.print("{s}, apply at {d}: {d} rows\n", .{ q, at, returned });
                bad += 1;
            }
        }
    }
    try testing.expect(landed > 0);
    try testing.expectEqual(@as(usize, 0), bad);
}

test "GAP-0959: a label count does not show part of a running statement" {
    var p: InProcess = undefined;
    try p.init();
    defer p.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const Creator = struct {
        var stop: std.atomic.Value(bool) = .init(false);
        var failed: ?anyerror = null;
        fn run(h: *Harness) void {
            loop(h) catch |err| {
                failed = err;
            };
        }
        fn loop(h: *Harness) !void {
            const q = try std.fmt.allocPrint(h.arena.allocator(), "CREATE (:S {{v: 1}}){s}", .{", (:S {v: 1})" ** 99});
            while (!stop.load(.acquire)) {
                const lock = graph_store.acquireGraphWriteLock("default");
                defer graph_store.releaseGraphLock(lock);
                try h.seed(&.{q});
            }
        }
    };
    const t = try std.Thread.spawn(.{}, Creator.run, .{&p.h});
    var bad: usize = 0;
    var first: ?anyerror = null;
    const start = nowMs();
    while (nowMs() - start < 3000) {
        const got = p.rows(arena.allocator(), "MATCH (n:S) RETURN count(n)") catch |err| {
            first = err;
            break;
        };
        if (@mod(got[0][0], 100) != 0) bad += 1;
    }
    Creator.stop.store(true, .release);
    t.join();
    if (first) |err| return err;
    if (Creator.failed) |err| return err;
    try testing.expectEqual(@as(usize, 0), bad);
}

test "GAP-0959: a read waiting for a writer ends when its client goes away" {
    var p: InProcess = undefined;
    try p.init();
    defer p.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const Holder = struct {
        var gone: std.atomic.Value(bool) = .init(false);
        var held: std.atomic.Value(bool) = .init(false);
        var release: std.atomic.Value(bool) = .init(false);
        fn hold() void {
            const lock = graph_store.acquireGraphWriteLock("default");
            defer graph_store.releaseGraphLock(lock);
            held.store(true, .release);
            const start = nowMs();
            while (!release.load(.acquire) and nowMs() - start < 6000) nap(1);
        }
        fn hangUp() void {
            nap(200);
            gone.store(true, .release);
        }
    };
    for ([_][]const u8{ "MATCH (h:H)-[:R]->(n:S) RETURN n.v", "MATCH (n:S) RETURN n.v", "MATCH (n:S) RETURN count(n)", "MATCH (n:S) RETURN n.v ORDER BY n.i" }) |q| {
        Holder.gone.store(false, .release);
        Holder.held.store(false, .release);
        Holder.release.store(false, .release);
        const holder = try std.Thread.spawn(.{}, Holder.hold, .{});
        while (!Holder.held.load(.acquire)) nap(1);
        const client = try std.Thread.spawn(.{}, Holder.hangUp, .{});
        const prev = read_budget.streamCancelSource();
        read_budget.setStreamCancelSource(&Holder.gone);
        const start = nowMs();
        const resp = p.execute(arena.allocator(), q);
        const took = nowMs() - start;
        read_budget.setStreamCancelSource(prev);
        Holder.release.store(true, .release);
        client.join();
        holder.join();
        const r = try resp;
        std.debug.print("cancelled wait: {d} ms, {s}\n", .{ took, q });
        try testing.expect(r.payload.? == .@"error");
        try testing.expectEqualStrings("57014", r.status.?.status_class);
        try testing.expect(took < 2000);
    }
}

// ---------------------------------------------------------------------------
// Over the wire: one writer and several readers on a real server.
// ---------------------------------------------------------------------------

const Transport = enum { quic, grpc };

const Server = struct {
    handle: util.ServerHandle,
    quic_addr: []const u8,
    grpc_addr: []const u8,

    fn start(aa: std.mem.Allocator, data_dir: []const u8) !Server {
        const quic_addr = try util.formatAddr(aa, try util.getRandomPort());
        const grpc_addr = try util.formatAddr(aa, try util.getRandomTcpPort());
        var handle = try util.spawnServer(A, &.{ geode_test_bin.geode_exe, "serve", "--listen", quic_addr, "--listen-grpc", grpc_addr, "--data-dir", data_dir }, util.TestEnv.grpcPlaintext());
        errdefer handle.deinit();
        try util.waitForServerReady(A, quic_addr, 180_000);
        return .{ .handle = handle, .quic_addr = quic_addr, .grpc_addr = grpc_addr };
    }
};

/// The gRPC test client runs one Execute per connection; its session outlives
/// the connection.
const Client = union(Transport) {
    quic: util.QuicProtoClient,
    grpc: struct { addr: []const u8, session_id: []u8 },

    fn connect(server: *const Server, t: Transport) !Client {
        switch (t) {
            .quic => {
                var c = try util.QuicProtoClient.connect(A, server.quic_addr);
                errdefer c.deinit();
                var hello = try c.hello(A, util.defaultUsername(), util.defaultPassword());
                defer hello.deinit(A);
                if (!hello.success) return error.HelloFailed;
                return .{ .quic = c };
            },
            .grpc => {
                var c = try util.GrpcProtoClient.connect(A, server.grpc_addr);
                defer c.deinit();
                var hello = try c.hello(A, util.defaultUsername(), util.defaultPassword());
                defer hello.deinit(A);
                if (!hello.success) return error.HelloFailed;
                return .{ .grpc = .{ .addr = server.grpc_addr, .session_id = try A.dupe(u8, c.session_id) } };
            },
        }
    }

    fn deinit(self: *Client) void {
        switch (self.*) {
            .quic => |*c| c.deinit(),
            .grpc => |*s| A.free(s.session_id),
        }
    }

    fn exec(self: *Client, q: []const u8) !util.ExecResult {
        switch (self.*) {
            .quic => |*c| return c.executeAndCollectWithTimeout(A, q, util.emptyParams(), 1000, 120),
            .grpc => |*s| {
                var c = try util.GrpcProtoClient.connect(A, s.addr);
                defer c.deinit();
                c.session_id = try A.dupe(u8, s.session_id);
                return c.executeAndCollect(A, q, util.emptyParams(), 1000);
            },
        }
    }

    fn must(self: *Client, q: []const u8) !void {
        var r = try self.exec(q);
        defer r.deinit(A);
        if (r.error_code) |code| {
            std.debug.print("{s} failed: {s} {s}\n", .{ q[0..@min(q.len, 80)], code, r.error_message orelse "" });
            return error.QueryFailed;
        }
    }
};

const Wire = struct {
    var stop: std.atomic.Value(bool) = .init(false);
    var writes: std.atomic.Value(usize) = .init(0);
    var write_failed: std.atomic.Value(bool) = .init(false);

    var begun: std.atomic.Value(usize) = .init(0);

    /// `statement` again and again.
    fn writer(c: *Client, statement: *const fn (*Client, usize) anyerror!void) void {
        var k: usize = 2;
        while (!stop.load(.acquire)) : (k += 1) {
            _ = begun.fetchAdd(1, .acq_rel);
            statement(c, k) catch {
                write_failed.store(true, .release);
                return;
            };
            _ = writes.fetchAdd(1, .acq_rel);
        }
    }

    fn setAll(c: *Client, k: usize) !void {
        var buf: [96]u8 = undefined;
        try c.must(try std.fmt.bufPrint(&buf, "MATCH (n:S) SET n.v = {d}", .{k}));
    }

    /// In turn 100 pairs of nodes, each with its edge, and 100 points.
    fn sideWrite(c: *Client, k: usize) !void {
        var arena = std.heap.ArenaAllocator.init(A);
        defer arena.deinit();
        const aa = arena.allocator();
        var q = std.ArrayList(u8).empty;
        if (k % 2 == 0) {
            try q.appendSlice(aa, "CREATE ");
            for (0..100) |i| try q.appendSlice(aa, if (i == 0) "(:P)-[:Q]->(:P)" else ", (:P)-[:Q]->(:P)");
        } else {
            try q.appendSlice(aa, "CALL geode.ts.insert_many(7, 'm', [");
            for (0..100) |i| try q.appendSlice(aa, try std.fmt.allocPrint(aa, "{s}[{d}, 1]", .{ if (i == 0) "" else ", ", k * 100 + i }));
            try q.appendSlice(aa, "]) YIELD inserted RETURN inserted");
        }
        try c.must(q.items);
        // The graph stays small enough to read whole.
        nap(20);
    }

    const Reader = struct {
        c: *Client,
        r: Read,
        until: u64,
        in_transaction: bool = false,
        runs: usize = 0,
        mixed: usize = 0,
        /// Runs a write was under way in.
        overlapped: usize = 0,
        err: ?anyerror = null,

        fn run(self: *Reader) void {
            while (nowMs() < self.until or (self.overlapped == 0 and nowMs() < self.until + 60_000)) self.once() catch |err| {
                self.err = err;
                return;
            };
        }

        fn once(self: *Reader) !void {
            if (self.in_transaction) try self.c.must("START TRANSACTION");
            const finished_before = writes.load(.acquire);
            var res = try self.c.exec(self.r.q);
            defer res.deinit(A);
            if (begun.load(.acquire) > finished_before) self.overlapped += 1;
            if (self.in_transaction) try self.c.must("COMMIT");
            if (res.error_code) |code| {
                std.debug.print("{s}: {s} {s}\n", .{ self.r.q, code, res.error_message orelse "" });
                return error.QueryFailed;
            }
            var arena = std.heap.ArenaAllocator.init(A);
            defer arena.deinit();
            const rows = try arena.allocator().alloc([]const i64, res.rows.len);
            for (rows, res.rows) |*out, row| {
                const cells = try arena.allocator().alloc(i64, row.len);
                for (cells, row) |*cell, v| cell.* = switch (v) {
                    .int => |x| x,
                    else => return error.UnexpectedValueKind,
                };
                out.* = cells;
            }
            self.runs += 1;
            if (!oneVersion(rows, self.r.want)) self.mixed += 1;
        }
    };

    const readers = 3;

    /// Run each of `shapes` on both transports while `w` repeats `statement`.
    /// `alone` counts the shapes no write was under way in.
    fn group(server: *const Server, w: *Client, statement: *const fn (*Client, usize) anyerror!void, use: []const u8, shapes: []const Read, in_transaction: bool, mixed: *usize, alone: *usize) !void {
        stop.store(false, .release);
        begun.store(0, .release);
        writes.store(0, .release);
        const t = try std.Thread.spawn(.{}, writer, .{ w, statement });
        defer {
            stop.store(true, .release);
            t.join();
        }
        // Plaintext gRPC is served by Debug builds only (SONNY-6782).
        const transports: []const Transport = if (util.grpc_plaintext_served) &.{ .quic, .grpc } else &.{.quic};
        for (transports) |tr| {
            var clients: [readers]Client = undefined;
            for (&clients) |*c| {
                c.* = try Client.connect(server, tr);
                try c.must(use);
            }
            defer for (&clients) |*c| c.deinit();
            for (shapes) |r| {
                var jobs: [readers]Reader = undefined;
                var threads: [readers]std.Thread = undefined;
                const writes_before = writes.load(.acquire);
                const start = nowMs();
                for (&jobs, &clients) |*j, *c| j.* = .{ .c = c, .r = r, .until = start + 2000, .in_transaction = in_transaction };
                for (&threads, &jobs) |*th, *j| th.* = try std.Thread.spawn(.{}, Reader.run, .{j});
                for (threads) |th| th.join();
                const ms = nowMs() - start;
                var runs: usize = 0;
                var bad: usize = 0;
                var overlapped: usize = 0;
                for (jobs) |j| {
                    if (j.err) |err| return err;
                    runs += j.runs;
                    bad += j.mixed;
                    overlapped += j.overlapped;
                }
                mixed.* += bad;
                if (overlapped == 0) alone.* += 1;
                const wrote = writes.load(.acquire) - writes_before;
                std.debug.print("RATE {s}{s} reads={d} overlapped={d} mixed={d} reads/s={d} writes/s={d} {s}\n", .{ @tagName(tr), if (in_transaction) " (transaction)" else "", runs, overlapped, bad, runs * 1000 / ms, wrote * 1000 / ms, r.q });
                if (write_failed.load(.acquire)) return error.WriterFailed;
            }
        }
    }
};

test "GAP-0959: reads over QUIC and gRPC show one version while a writer runs" {
    var arena = std.heap.ArenaAllocator.init(A);
    defer arena.deinit();
    const aa = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var server = try Server.start(aa, try harness.tmpDirRealpathAlloc(aa, &tmp.sub_path));
    defer server.handle.deinit();
    var w = try Client.connect(&server, .quic);
    defer w.deinit();
    for (try seedQueries(aa)) |q| try w.must(q);

    for ([_][]const u8{ "CREATE GRAPH side", "USE GRAPH side" }) |q| try w.must(q);
    try Wire.sideWrite(&w, 0);
    try Wire.sideWrite(&w, 1);
    try w.must("USE GRAPH default");

    var mixed: usize = 0;
    var alone: usize = 0;
    try Wire.group(&server, &w, Wire.setAll, "USE GRAPH default", &reads, false, &mixed, &alone);
    try Wire.group(&server, &w, Wire.setAll, "USE GRAPH default", &several_graphs, false, &mixed, &alone);
    // A streamed scan, a hop, an aggregate and a set operation.
    try Wire.group(&server, &w, Wire.setAll, "USE GRAPH default", &.{ reads[0], reads[4], reads[6], reads[13] }, true, &mixed, &alone);
    try w.must("USE GRAPH side");
    try Wire.group(&server, &w, Wire.sideWrite, "USE GRAPH side", &side_reads, false, &mixed, &alone);
    try testing.expectEqual(@as(usize, 0), mixed);
    try testing.expectEqual(@as(usize, 0), alone);
}
