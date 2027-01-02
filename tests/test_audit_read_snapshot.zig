// GAP-0959 (GD-4) and SEC-011: what a node-scan cursor returns while the
// store changes under it.
//
// `src/server/node_scan_stream.zig` releases the graph lock every 512 nodes
// and between pages, on purpose: a long scan must not hold up writers. A
// write that landed in such a gap used to show in the rest of the result, so
// one read returned part of the data from before it and part from after it.
// And a policy or grant changed between two pages did not reach the later one.
//
// The writers below run at a point the test picks: from `test_between_batches`
// (called with no lock held, at the 512-node boundary) or between two PULLs.
// Each runs on its own thread under the graph's write lock and is joined there,
// which also shows that the scan does not block it.
//
// CANARY: REQ=REQ-GAP-0959-SCAN-SNAPSHOT; FEATURE="NodeScanStream"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_read_snapshot.zig; OWNER=engine; UPDATED=2026-12-22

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
const node_scan_stream = geode.node_scan_stream;
const user_mgmt = geode.user_management;
const Harness = harness.Harness;

/// More than two 512-node batches.
const node_count: usize = 1200;

/// The write: every node changes, one goes, one leaves the label, one comes.
const writes = [_][]const u8{
    "MATCH (n:S) SET n.v = 1",
    "MATCH (n:S {i: 1190}) DELETE n",
    "MATCH (n:S {i: 1191}) REMOVE n:S",
    "CREATE (:S {i: 5000, v: 0})",
};

/// One CREATE of `count` `:S` nodes, i = 0..count-1, v = 0.
fn seedQuery(allocator: std.mem.Allocator, count: usize) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    try out.appendSlice(allocator, "CREATE ");
    for (0..count) |i| {
        if (i > 0) try out.appendSlice(allocator, ", ");
        try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "(:S {{i: {d}, v: 0}})", .{i}));
    }
    return out.items;
}

var g_harness: ?*Harness = null;
var g_fired: usize = 0;
var g_writes: []const []const u8 = &writes;
var g_failed: ?anyerror = null;

fn writerMain() void {
    const lock = graph_store.acquireGraphWriteLock("default");
    defer graph_store.releaseGraphLock(lock);
    g_harness.?.seed(g_writes) catch |err| {
        g_failed = err;
    };
}

/// Run the writes once, on another thread, and wait for them.
fn runWriterOnce() void {
    if (g_fired > 0) return;
    g_fired += 1;
    const t = std.Thread.spawn(.{}, writerMain, .{}) catch |err| {
        g_failed = err;
        return;
    };
    t.join();
}

const Fixture = struct {
    h: Harness,
    qa: std.heap.ArenaAllocator,

    fn init(self: *Fixture) !void {
        harness.silenceEngineLogs();
        self.h = try Harness.init(testing.allocator);
        errdefer self.h.deinit();
        self.qa = std.heap.ArenaAllocator.init(testing.allocator);
        try self.h.seed(&.{try seedQuery(self.h.arena.allocator(), node_count)});
        g_harness = &self.h;
        g_fired = 0;
        g_failed = null;
    }

    fn deinit(self: *Fixture) void {
        node_scan_stream.test_between_batches = null;
        g_harness = null;
        self.qa.deinit();
        self.h.deinit();
    }

    fn open(self: *Fixture, query: []const u8) !node_scan_stream.NodeScanStream {
        return harness.openStream(&self.h, testing.allocator, &self.qa, query);
    }
};

/// What a result held: each `i` at most once, and how many rows were of the
/// version before the write.
const Tally = struct {
    seen: [node_count]bool = @splat(false),
    rows: usize = 0,
    old: usize = 0,

    fn add(self: *Tally, i: i64, v: i64) !void {
        self.rows += 1;
        if (v == 0 and i < node_count) self.old += 1;
        if (i < node_count) {
            try testing.expect(!self.seen[@intCast(i)]);
            self.seen[@intCast(i)] = true;
        }
    }

    fn expectBeforeWrite(self: *const Tally) !void {
        if (self.rows != node_count or self.old != node_count) {
            std.debug.print("one read returned {d} rows, {d} of them from before the write (want {d} and {d})\n", .{ self.rows, self.old, node_count, node_count });
            return error.MixedVersions;
        }
    }
};

fn tallyPage(tally: *Tally, rows: []const []geode.value_types.Value) !void {
    for (rows) |row| {
        if (row[0] == .Node) {
            const props = &row[0].Node.properties;
            try tally.add(props.get("i").?.Int, props.get("v").?.Int);
        } else try tally.add(row[0].Int, row[1].Int);
    }
}

test "GAP-0959: a write between two lock batches of one page does not show in the scan" {
    const queries = [_][]const u8{
        "MATCH (n:S) RETURN n.i, n.v",
        "MATCH (n:S) RETURN n",
        "MATCH (n:S) WHERE n.v = 0 RETURN n.i, n.v",
        "MATCH (n) RETURN n.i, n.v",
    };
    for (queries) |query| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        var stream = try f.open(query);
        defer stream.deinit();
        node_scan_stream.test_between_batches = runWriterOnce;
        var tally = Tally{};
        while (true) {
            var page = try stream.buildNextPage(testing.allocator, 5000);
            defer page.result.deinit(testing.allocator);
            try tallyPage(&tally, page.result.rows);
            if (page.final) break;
        }
        if (g_failed) |err| return err;
        try testing.expectEqual(@as(usize, 1), g_fired);
        tally.expectBeforeWrite() catch |err| {
            std.debug.print("  query: {s}\n", .{query});
            return err;
        };
    }
}

test "GAP-0959: a write between two lock batches does not show in a filtered count" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var stream = try f.open("MATCH (n:S) WHERE n.v = 0 RETURN count(n)");
    defer stream.deinit();
    node_scan_stream.test_between_batches = runWriterOnce;
    var page = try stream.buildNextPage(testing.allocator, 0);
    defer page.result.deinit(testing.allocator);
    if (g_failed) |err| return err;
    try testing.expectEqual(@as(usize, 1), g_fired);
    try testing.expectEqual(@as(i64, node_count), page.result.rows[0][0].Int);
}

test "GAP-0959: a write between two pages does not show in the later ones, and the next read sees it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    {
        var stream = try f.open("MATCH (n:S) RETURN n.i, n.v");
        defer stream.deinit();
        var tally = Tally{};
        while (true) {
            var page = try stream.buildNextPage(testing.allocator, 100);
            defer page.result.deinit(testing.allocator);
            try tallyPage(&tally, page.result.rows);
            if (page.final) break;
            runWriterOnce();
        }
        if (g_failed) |err| return err;
        try tally.expectBeforeWrite();
    }
    var after = try f.open("MATCH (n:S) WHERE n.v = 1 RETURN count(n)");
    defer after.deinit();
    var page = try after.buildNextPage(testing.allocator, 0);
    defer page.result.deinit(testing.allocator);
    try testing.expectEqual(@as(i64, node_count - 2), page.result.rows[0][0].Int);
}

test "GAP-0959: a scan whose kept nodes pass the limit fails, and so does one whose graph is gone" {
    const snapshots = geode.graph_storage_adapter.scan_snapshot;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    {
        snapshots.setPerScanLimitForTest(16 * 1024);
        defer snapshots.setPerScanLimitForTest(0);
        var stream = try f.open("MATCH (n:S) RETURN n.i, n.v");
        defer stream.deinit();
        var first = try stream.buildNextPage(testing.allocator, 100);
        first.result.deinit(testing.allocator);
        runWriterOnce();
        if (g_failed) |err| return err; // the writer is not refused
        try testing.expectError(error.ReadSnapshotTooOld, stream.buildNextPage(testing.allocator, 100));
    }
    var stream = try f.open("MATCH (n:S) RETURN n.i, n.v");
    defer stream.deinit();
    const adapter = graph_store.getGlobalAdapter().?;
    const mg = adapter.pinGraph("default").?;
    defer adapter.unpinGraph(mg);
    mg.scan_registry.loseAll();
    try testing.expectError(error.ReadSnapshotLost, stream.buildNextPage(testing.allocator, 100));
}

test "GAP-0959: the images of nodes already served are let go" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var stream = try f.open("MATCH (n:S) RETURN n.i, n.v");
    defer stream.deinit();
    var first = try stream.buildNextPage(testing.allocator, 100);
    first.result.deinit(testing.allocator);
    runWriterOnce();
    if (g_failed) |err| return err;
    const kept = stream.snapshot.?.imageCount();
    try testing.expectEqual(@as(usize, node_count), kept);
    var second = try stream.buildNextPage(testing.allocator, 100);
    second.result.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, node_count - 100), stream.snapshot.?.imageCount());
}

test "GAP-0959: the image of a small node is small" {
    const snapshots = geode.graph_storage_adapter.scan_snapshot;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // 512 bytes a node.
    snapshots.setPerScanLimitForTest(node_count * 512);
    defer snapshots.setPerScanLimitForTest(0);
    var stream = try f.open("MATCH (n:S) RETURN n.i, n.v");
    defer stream.deinit();
    var tally = Tally{};
    while (true) {
        var page = try stream.buildNextPage(testing.allocator, 100);
        defer page.result.deinit(testing.allocator);
        try tallyPage(&tally, page.result.rows);
        if (page.final) break;
        runWriterOnce();
    }
    if (g_failed) |err| return err;
    try tally.expectBeforeWrite();
}

test "GAP-0959: one user's idle cursors do not end another user's scan" {
    const snapshots = geode.graph_storage_adapter.scan_snapshot;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    defer snapshots.setPerScanLimitForTest(0);
    // Twelve updates can take a busy host longer than the 60 s limit.
    snapshots.setIdleLimitForTest(std.time.ns_per_hour);
    defer snapshots.setIdleLimitForTest(0);
    var idle: [12]node_scan_stream.NodeScanStream = undefined;
    var opened: usize = 0;
    defer for (idle[0..opened]) |*s| s.deinit();
    f.h.ctx.user = "hoarder";
    // Each keeps every node, in a version of its own, and that is all there is
    // room for.
    g_writes = &.{"MATCH (n:S) SET n.v = 0"};
    defer g_writes = &writes;
    for (&idle) |*s| {
        s.* = try f.open("MATCH (n:S) RETURN n.i, n.v");
        opened += 1;
        g_fired = 0;
        runWriterOnce();
        if (g_failed) |err| return err;
    }
    g_writes = &writes;
    g_fired = 0;
    const kept = snapshots.totalBytes();
    try testing.expect(kept / (idle.len * node_count) < 256);
    snapshots.setPerScanLimitForTest(kept / 4 + 1);
    f.h.ctx.user = "victim";
    var stream = try f.open("MATCH (n:S) RETURN n.i, n.v");
    defer stream.deinit();
    var tally = Tally{};
    while (true) {
        var page = try stream.buildNextPage(testing.allocator, 100);
        defer page.result.deinit(testing.allocator);
        try tallyPage(&tally, page.result.rows);
        if (page.final) break;
        runWriterOnce();
    }
    if (g_failed) |err| return err;
    try tally.expectBeforeWrite();
    // The other user gave way, and only as far as needed.
    var ended: usize = 0;
    for (&idle) |*s| {
        if (s.buildNextPage(testing.allocator, 100)) |page| {
            var p = page;
            p.result.deinit(testing.allocator);
        } else |err| {
            try testing.expectEqual(error.ReadSnapshotTooOld, err);
            ended += 1;
        }
    }
    try testing.expect(ended > 0 and ended < idle.len);
}

test "GAP-0959: a cursor nobody fetches from expires and lets its nodes go" {
    const snapshots = geode.graph_storage_adapter.scan_snapshot;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var stream = try f.open("MATCH (n:S) RETURN n.i, n.v");
    defer stream.deinit();
    var first = try stream.buildNextPage(testing.allocator, 100);
    first.result.deinit(testing.allocator);
    runWriterOnce();
    if (g_failed) |err| return err;
    try testing.expect(stream.snapshot.?.imageCount() > 0);
    snapshots.setIdleLimitForTest(1);
    defer snapshots.setIdleLimitForTest(0);
    // Any scan that starts sweeps the expired ones.
    var other = try f.open("MATCH (n:S) RETURN n.i, n.v");
    defer other.deinit();
    try testing.expectEqual(@as(usize, 0), stream.snapshot.?.imageCount());
    try testing.expectError(error.ReadCursorExpired, stream.buildNextPage(testing.allocator, 100));
}

test "SEC-011: a time window that passes and a tenant hierarchy change end an open cursor" {
    const rls_types = @import("rls_types");
    const rls = @import("rls");
    const epoch = geode.security.authorization_epoch;
    var engine = try rls.RLSEngine.init(testing.allocator);
    defer engine.deinit();
    const before = rls_types.getGlobalExprRLSEngine();
    rls_types.setGlobalExprRLSEngine(@ptrCast(&engine));
    defer rls_types.setGlobalExprRLSEngine(before);

    const io = std.Io.Threaded.global_single_threaded.io();
    const until = std.Io.Clock.real.now(io).toMilliseconds() + 300;
    try engine.createPolicy(.{
        .id = 11,
        .name = "window",
        .description = "SEC-011",
        .graph = "default",
        .table = "S",
        .operation = .all,
        .permissive = true,
        .roles = &.{},
        .using_expr = .{ .raw = "true", .parsed = null, .compiled = null, .parameters = &.{} },
        .check_expr = null,
        .enabled = true,
        .created_at = 0,
        .updated_at = 0,
        .created_by = 0,
        .temporal = .{ .valid_from = null, .valid_until = until, .time_zone = "UTC", .recurrence = null },
        .data_classification = null,
        .audit_level = .none,
    });
    const open = epoch.current();
    if (std.Io.Clock.real.now(io).toMilliseconds() < until) try epoch.check(open);
    while (std.Io.Clock.real.now(io).toMilliseconds() <= until + 1) io.sleep(.fromNanoseconds(10 * std.time.ns_per_ms), .awake) catch {};
    try testing.expectError(error.CursorAuthorizationChanged, epoch.check(open));

    const passed = epoch.current();
    try epoch.check(passed);
    try engine.hierarchy_manager.addTenant("parent", null);
    try testing.expectError(error.CursorAuthorizationChanged, epoch.check(passed));
    const added = epoch.current();
    try engine.hierarchy_manager.removeTenant("parent");
    try testing.expectError(error.CursorAuthorizationChanged, epoch.check(added));
}

fn grantOnce() void {
    geode.security.fle_role_grants.load("bob", "pii") catch |err| {
        g_failed = err;
    };
}

test "SEC-011: a statement's own change keeps its result, another's during it does not" {
    const role_grants = geode.security.fle_role_grants;
    const epoch = geode.security.authorization_epoch;
    defer role_grants.resetForTesting();
    g_failed = null;
    epoch.beginRequest();
    defer epoch.endRequest();
    try role_grants.load("alice", "pii");
    try epoch.check(epoch.ofRequest());
    const t = try std.Thread.spawn(.{}, grantOnce, .{});
    t.join();
    if (g_failed) |err| return err;
    try testing.expectError(error.CursorAuthorizationChanged, epoch.check(epoch.ofRequest()));
}

// ---------------------------------------------------------------------------
// A scan that cannot be finished is an error, never a last page that is short.
// ---------------------------------------------------------------------------

/// The three page shapes, and the filtered count.
const scan_shapes = [_][]const u8{
    "MATCH (n:S) RETURN n.i, n.v",
    "MATCH (n:S) RETURN n",
    "MATCH (n:S) WHERE n.v = 0 RETURN n.i, n.v",
    "MATCH (n:S) WHERE n.v = 0 RETURN count(n)",
};

const Stop = enum { deadline, cancel, dropping, unreadable };

const StopHook = struct {
    var kind: Stop = .deadline;
    var stream: *node_scan_stream.NodeScanStream = undefined;
    var cancel: std.atomic.Value(bool) = .init(false);
    var graph: *geode.graph_storage_adapter.ManagedGraph = undefined;

    fn stop() void {
        switch (kind) {
            .deadline => stream.deadline_mono_ns = 1,
            .cancel => cancel.store(true, .release),
            // What a DROP GRAPH has done when it has not told the scans yet.
            .dropping => _ = graph.pins.fetchOr(geode.graph_storage_adapter.ManagedGraph.dropped_bit, .seq_cst),
            .unreadable => node_scan_stream.test_materialize_error = error.DataCorruption,
        }
    }

    fn undo() void {
        cancel.store(false, .release);
        node_scan_stream.test_materialize_error = null;
        _ = graph.pins.fetchAnd(~geode.graph_storage_adapter.ManagedGraph.dropped_bit, .seq_cst);
    }
};

test "GAP-0959: a scan stopped inside a page is an error, whatever stops it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const adapter = graph_store.getGlobalAdapter().?;
    StopHook.graph = adapter.pinGraph("default").?;
    defer adapter.unpinGraph(StopHook.graph);
    var silent: usize = 0;
    for (scan_shapes) |query| {
        for (std.enums.values(Stop)) |kind| {
            const want: anyerror = switch (kind) {
                .deadline => error.ReadQueryTimeout,
                .cancel => error.ReadQueryCancelled,
                .dropping => error.ReadSnapshotLost,
                .unreadable => error.DataCorruption,
            };
            var stream = try f.open(query);
            defer stream.deinit();
            stream.cancel_token = &StopHook.cancel;
            StopHook.kind = kind;
            StopHook.stream = &stream;
            node_scan_stream.test_between_batches = StopHook.stop;
            // The second time: what was stopped does not go on.
            for (0..2) |_| {
                if (stream.buildNextPage(testing.allocator, 5000)) |page| {
                    var p = page;
                    std.debug.print("{s}, {s}: a page of {d} row(s), final={}\n", .{ query, @tagName(kind), p.result.rows.len, p.final });
                    p.result.deinit(testing.allocator);
                    silent += 1;
                } else |err| try testing.expectEqual(want, err);
                node_scan_stream.test_between_batches = null;
                StopHook.undo();
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), silent);
}

test "GAP-0959: a scan whose rows are all served ends well after its deadline" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var stream = try f.open("MATCH (n:S) RETURN n.i, n.v LIMIT 100");
    defer stream.deinit();
    var first = try stream.buildNextPage(testing.allocator, 100);
    first.result.deinit(testing.allocator);
    stream.deadline_mono_ns = 1;
    var last = try stream.buildNextPage(testing.allocator, 100);
    defer last.result.deinit(testing.allocator);
    try testing.expect(last.final and last.result.rows.len == 0);
}

// ---------------------------------------------------------------------------
// gRPC: the real Execute and Pull handlers, in process (over a real server an
// authenticated gRPC session never takes the streaming path).
// ---------------------------------------------------------------------------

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

fn intOf(value: schema.Value) !i64 {
    return switch (value.kind orelse return error.NullValue) {
        .int_val => |x| x.value,
        else => error.UnexpectedValueKind,
    };
}

fn tallyWirePage(tally: *Tally, page: schema.DataPage) !void {
    for (page.rows.items) |row| try tally.add(try intOf(row.values.items[0]), try intOf(row.values.items[1]));
}

const GrpcSession = struct {
    store: *grpc.SessionStore,
    id: []const u8,
    ga: std.mem.Allocator,

    fn execute(self: GrpcSession, query: []const u8) !void {
        const req = try encodeProto(self.ga, schema.ExecuteRequest{ .session_id = self.id, .query = query, .params = .empty });
        const resp = try decodeProto(schema.ExecutionResponse, self.ga, try grpc.handleExecute(req, self.ga, null));
        if ((resp.payload orelse return error.MissingPayload) != .schema) return error.UnexpectedPayload;
    }

    fn pull(self: GrpcSession, page_size: u32) !schema.ExecutionResponse {
        const req = try encodeProto(self.ga, schema.PullRequest{ .session_id = self.id, .page_size = page_size });
        const resp = try decodeProto(schema.PullResponse, self.ga, try grpc.handlePull(req, self.ga));
        return resp.response orelse error.MissingPayload;
    }
};

const Part = enum { version, rights };

test "GAP-0959: gRPC Pull pages are one version" {
    try grpcPages(.version);
}

test "SEC-011: gRPC Pull pages end when a grant changes" {
    try grpcPages(.rights);
}

fn grpcPages(part: Part) !void {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const auth_was_enabled = user_mgmt.isAuthEnabled();
    user_mgmt.setAuthEnabled(false);
    defer user_mgmt.setAuthEnabled(auth_was_enabled);

    var grpc_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer grpc_arena.deinit();
    const ga = grpc_arena.allocator();
    var store = grpc.SessionStore.init(ga, .{});
    defer store.deinit();
    grpc.setSessionStore(&store);
    defer grpc.setSessionStore(null);
    const session = GrpcSession{ .store = &store, .id = try store.createSession("", "", null, null, null, false, 0), .ga = ga };
    const entry = store.getEntry(session.id) orelse return error.SessionMissing;

    if (part == .version) {
        try session.execute("MATCH (n:S) RETURN n.i, n.v");
        try testing.expect(entry.state.active_node_scan_stream != null);
        var tally = Tally{};
        while (true) {
            const page = switch ((try session.pull(100)).payload orelse return error.MissingPayload) {
                .page => |p| p,
                else => return error.UnexpectedPayload,
            };
            try tallyWirePage(&tally, page);
            if (page.final) break;
            runWriterOnce();
        }
        if (g_failed) |err| return err;
        try tally.expectBeforeWrite();
        return;
    }

    // The streamed cursor and the materialised one (ORDER BY).
    const role_grants = geode.security.fle_role_grants;
    defer role_grants.resetForTesting();
    for ([_][]const u8{ "MATCH (n:S) RETURN n.i, n.v", "MATCH (n:S) RETURN n.i, n.v ORDER BY n.i" }) |query| {
        try role_grants.load("alice", "pii");
        try session.execute(query);
        const first = try session.pull(100);
        try testing.expect(first.payload.? == .page);
        role_grants.forgetUser("alice");
        const later = try session.pull(100);
        if (later.payload.? != .@"error") {
            std.debug.print("a page was served after the grant was revoked: {s}\n", .{query});
            return error.StaleAuthorization;
        }
        try testing.expectEqualStrings("42501", later.status.?.status_class);
        // The cursor is gone; the statement can be run again.
        try testing.expect(entry.state.active_node_scan_stream == null and entry.state.active_result_values == null);
        try session.execute(query);
        try testing.expect((try session.pull(100)).payload.? == .page);
    }
}

// CANARY: REQ=REQ-AUDIT-M2-STORED-NOT-REPEATED; FEATURE="WireProtocol"; ASPECT=ErrorAfterCommit; STATUS=TESTED; TEST=tests/test_audit_read_snapshot.zig; OWNER=transport; UPDATED=2026-12-23
/// Whether `message` tells its reader to run something again.
fn saysRepeat(message: []const u8) bool {
    for ([_][]const u8{ "retry", "Run the statement again", "Run the read again", "Run it again", "No data was modified", "Nothing was applied" }) |advice| {
        if (std.ascii.indexOfIgnoreCase(message, advice) != null) return true;
    }
    return false;
}

fn saysStored(message: []const u8) bool {
    return std.mem.indexOf(u8, message, "do not repeat it") != null;
}

test "no answer after a stored write says to repeat it, a later page's included" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const auth_was_enabled = user_mgmt.isAuthEnabled();
    user_mgmt.setAuthEnabled(false);
    defer user_mgmt.setAuthEnabled(auth_was_enabled);
    var grpc_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer grpc_arena.deinit();
    const ga = grpc_arena.allocator();
    var store = grpc.SessionStore.init(ga, .{});
    defer store.deinit();
    grpc.setSessionStore(&store);
    defer grpc.setSessionStore(null);
    const session = GrpcSession{ .store = &store, .id = try store.createSession("", "", null, null, null, false, 0), .ga = ga };
    const entry = store.getEntry(session.id) orelse return error.SessionMissing;
    const role_grants = geode.security.fle_role_grants;
    defer role_grants.resetForTesting();

    const read = "MATCH (n:S) RETURN n.i, n.v ORDER BY n.i";
    var wrong: usize = 0;
    for ([_]struct { query: []const u8, stored: bool }{
        .{ .query = "MATCH (n:S {i: 0}) SET n.w = 1; " ++ read, .stored = true },
        .{ .query = read, .stored = false },
    }) |case| {
        for ([_]bool{ false, true }) |pushed| {
            try role_grants.load("alice", "pii");
            try session.execute(case.query);
            var got = PushedPages{ .aa = ga };
            if (pushed) {
                role_grants.forgetUser("alice");
                _ = grpc.pushResultPages(entry, entry.result_epoch, .{ .ctx = @ptrCast(&got), .writeFn = PushedPages.write, .failFn = PushedPages.end }, ga);
                // The transport cuts the trailer at 127 bytes: the note must fit.
                if (saysStored(got.trailer) != case.stored or (case.stored and (got.trailer.len > 127 or saysRepeat(got.trailer)))) wrong += 1;
            } else {
                try testing.expect((try session.pull(100)).payload.? == .page);
                role_grants.forgetUser("alice");
                const later = try session.pull(100);
                got.message = later.payload.?.@"error".message;
                got.code = later.status.?.status_class;
            }
            std.debug.print("M2: stored {}, pushed {}: {s} {s} / {s}\n", .{ case.stored, pushed, got.code orelse "(none)", got.message, got.trailer });
            try testing.expectEqualStrings("42501", got.code orelse return error.StaleAuthorization);
            if (saysStored(got.message) != case.stored or saysRepeat(got.message) == case.stored) wrong += 1;
        }
    }
    // The change is told however the program goes on, and to nobody else.
    for ([_]struct { query: []const u8, stored: bool }{
        .{ .query = "MATCH (n:S {i: 0}) SET n.w = 2; RETURN 1/0 AS x", .stored = true },
        .{ .query = "RETURN 1/0 AS x", .stored = false },
    }) |case| {
        const req = try encodeProto(ga, schema.ExecuteRequest{ .session_id = session.id, .query = case.query, .params = .empty });
        const resp = try decodeProto(schema.ExecutionResponse, ga, try grpc.handleExecute(req, ga, null));
        const message = resp.payload.?.@"error".message;
        std.debug.print("M2: {s}: {s} {s}\n", .{ case.query, resp.status.?.status_class, message });
        if (saysStored(message) != case.stored) wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "the advice to repeat is dropped from every message once a write is stored" {
    const proto_util = geode.proto_util;
    defer proto_util.change_stored = false;
    var advised: usize = 0;
    var wrong: usize = 0;
    inline for (.{
        error.ReadSnapshotTooOld,               error.ReadSnapshotLost,      error.ReadCursorExpired,        error.CursorAuthorizationChanged,
        error.ReadQueryTimeout,                 error.ReadQueryCancelled,    error.ReadQueryBudgetExceeded,  error.WriteConflict,
        error.TransactionConflict,              error.GraphWriteLockTimeout, error.UserTransactionsTooLarge, error.OpenTransactionsTooLarge,
        error.UniqueConstraintFastPathConflict, error.ClusterNotLeader,      error.ClusterProposeFailed,     error.Timeout,
        error.OutOfMemory,                      error.StorageReadFailed,     error.StorageWriteFailed,       error.GrantNotPersisted,
        error.BufferPoolFull,                   error.GraphQuarantined,      error.WriteQueryCancelled,
    }) |err| {
        const info = proto_util.mapError(err);
        proto_util.change_stored = false;
        const plain = try proto_util.dupeErrorMessage(testing.allocator, info.message);
        defer testing.allocator.free(plain);
        try testing.expectEqualStrings(info.message, plain);
        advised += @intFromBool(saysRepeat(plain));
        proto_util.change_stored = true;
        const told = try proto_util.dupeErrorMessage(testing.allocator, info.message);
        defer testing.allocator.free(told);
        if (saysRepeat(told) or !saysStored(told) or told.len < 60) {
            std.debug.print("M2: {s}: {s}\n", .{ @errorName(err), told });
            wrong += 1;
        }
    }
    try testing.expect(advised > 15);
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "a gRPC stream that fails ends with the documented status, and tells of a stored change" {
    const proto_util = geode.proto_util;
    defer proto_util.change_stored = false;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |stored| {
        for ([_]struct { []const u8, u8, u8 }{
            .{ "28000", 16, 16 },
            .{ "42501", 7, 7 },
            .{ "53200", 8, 8 },
            .{ "54000", 8, 8 },
            .{ "40000", 10, 13 },
            .{ "40001", 10, 13 },
            .{ "40003", 13, 13 },
            .{ "57014", 13, 13 },
            .{ "58000", 13, 13 },
        }) |case| {
            const code, const plain, const after_change = case;
            proto_util.change_stored = stored;
            var got = PushedPages{ .aa = arena.allocator() };
            grpc.failStream(.{ .ctx = @ptrCast(&got), .writeFn = PushedPages.write, .failFn = PushedPages.end }, testing.allocator, .{ .code = code, .message = "It failed; retry it" });
            try testing.expectEqual(if (stored) after_change else plain, got.grpc_status);
            try testing.expectEqual(stored, saysStored(got.trailer));
            try testing.expectEqual(stored, saysStored(got.message));
            try testing.expectEqual(!stored, saysRepeat(got.message));
            try testing.expectEqual(!stored, saysRepeat(got.trailer));
            try testing.expect(got.trailer.len <= 127);
            const told = if (stored and std.mem.eql(u8, code, "40001")) "40003" else code;
            try testing.expectEqualStrings(told, got.code orelse return error.NoErrorPage);
        }
    }
}

// CANARY: REQ=REQ-AUDIT-QUERY-BYTES; FEATURE="GrpcStreaming"; ASPECT=TrailerMessageTextRegression; STATUS=TESTED; TEST=tests/test_audit_read_snapshot.zig; OWNER=transport; UPDATED=2026-12-24
test "the page of a failed gRPC stream is UTF-8, its trailer percent-encoded and cut between characters" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { message: []const u8, page: []const u8, trailer: []const u8 }{
        .{ .message = "no graph g\xf6\xdfe", .page = "no graph g??e", .trailer = "no graph g??e" },
        .{ .message = "no graph gr\u{f6}\u{df}e", .page = "no graph gr\u{f6}\u{df}e", .trailer = "no graph gr%C3%B6%C3%9Fe" },
        // A header value holds no control characters.
        .{ .message = "no graph a\r\nb: c\x00", .page = "no graph a\r\nb: c\x00", .trailer = "no graph a  b: c " },
        // What a client decodes is what was said.
        .{ .message = "no graph 100%41 %", .page = "no graph 100%41 %", .trailer = "no graph 100%2541 %25" },
        .{ .message = "x" ** 125 ++ "%y", .page = "x" ** 125 ++ "%y", .trailer = "x" ** 125 },
        .{ .message = "x" ** 124 ++ "%y", .page = "x" ** 124 ++ "%y", .trailer = "x" ** 124 ++ "%25" },
        // The cut falls on a character's first, second, third and fourth byte.
        .{ .message = "x" ** 127 ++ "\u{1f600}y", .page = "x" ** 127 ++ "\u{1f600}y", .trailer = "x" ** 127 },
        .{ .message = "x" ** 126 ++ "\u{1f600}y", .page = "x" ** 126 ++ "\u{1f600}y", .trailer = "x" ** 126 },
        .{ .message = "x" ** 125 ++ "\u{1f600}y", .page = "x" ** 125 ++ "\u{1f600}y", .trailer = "x" ** 125 },
        .{ .message = "x" ** 124 ++ "\u{1f600}y", .page = "x" ** 124 ++ "\u{1f600}y", .trailer = "x" ** 124 },
        .{ .message = "x" ** 123 ++ "\u{1f600}y", .page = "x" ** 123 ++ "\u{1f600}y", .trailer = "x" ** 123 },
        .{ .message = "x" ** 116 ++ "\u{1f600}y", .page = "x" ** 116 ++ "\u{1f600}y", .trailer = "x" ** 116 },
        .{ .message = "x" ** 115 ++ "\u{1f600}y", .page = "x" ** 115 ++ "\u{1f600}y", .trailer = "x" ** 115 ++ "%F0%9F%98%80" },
        // Bytes that begin no character.
        .{ .message = "\x80" ** 200, .page = "?" ** 200, .trailer = "?" ** 127 },
    }) |case| {
        var got = PushedPages{ .aa = a };
        grpc.failStream(.{ .ctx = @ptrCast(&got), .writeFn = PushedPages.write, .failFn = PushedPages.end }, testing.allocator, .{ .code = "58000", .message = case.message });
        try testing.expectEqualStrings(case.page, got.message);
        try testing.expectEqualStrings(case.trailer, got.trailer);
    }
}

const PushedPages = struct {
    aa: std.mem.Allocator,
    rows: usize = 0,
    final: bool = false,
    code: ?[]const u8 = null,
    message: []const u8 = "",
    trailer: []const u8 = "",
    grpc_status: u8 = 0,

    fn end(ctx: *anyopaque, code: u8, message: []const u8) void {
        const self: *PushedPages = @ptrCast(@alignCast(ctx));
        self.grpc_status = code;
        self.trailer = self.aa.dupe(u8, message) catch "";
    }

    fn write(ctx: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *PushedPages = @ptrCast(@alignCast(ctx));
        const resp = try decodeProto(schema.ExecutionResponse, self.aa, bytes);
        switch (resp.payload orelse return error.MissingPayload) {
            .page => |p| {
                self.rows += p.rows.items.len;
                if (p.final) self.final = true;
            },
            .@"error" => |e| {
                self.code = resp.status.?.status_class;
                self.message = e.message;
            },
            else => return error.UnexpectedPayload,
        }
    }
};

test "GAP-0959: gRPC ends a scan it cannot finish with an error, and its transaction" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = geode.txn_undo_log.getGlobalUndoLog(testing.allocator);
    const auth_was_enabled = user_mgmt.isAuthEnabled();
    user_mgmt.setAuthEnabled(false);
    defer user_mgmt.setAuthEnabled(auth_was_enabled);
    var grpc_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer grpc_arena.deinit();
    const ga = grpc_arena.allocator();
    var store = grpc.SessionStore.init(ga, .{});
    defer store.deinit();
    grpc.setSessionStore(&store);
    defer grpc.setSessionStore(null);
    const session = GrpcSession{ .store = &store, .id = try store.createSession("", "", null, null, null, false, 0), .ga = ga };
    const entry = store.getEntry(session.id) orelse return error.SessionMissing;

    for ([_]Stop{ .deadline, .unreadable }) |kind| {
        const want: []const u8 = if (kind == .deadline) "57014" else "58000";
        for ([_]bool{ false, true }) |pushed| {
            const begin = try encodeProto(ga, schema.BeginRequest{ .session_id = session.id });
            if ((try decodeProto(schema.BeginResponse, ga, try grpc.handleBegin(begin, ga))).tx_id.len == 0) return error.BeginRefused;
            try session.execute("MATCH (n:S) RETURN n.i, n.v");
            if (!pushed) try testing.expect((try session.pull(100)).payload.? == .page);
            StopHook.kind = kind;
            StopHook.stream = &entry.state.active_node_scan_stream.?;
            StopHook.stop();
            defer node_scan_stream.test_materialize_error = null;
            var got = PushedPages{ .aa = ga };
            if (pushed) {
                _ = grpc.pushResultPages(entry, entry.result_epoch, .{ .ctx = @ptrCast(&got), .writeFn = PushedPages.write }, ga);
            } else {
                const later = try session.pull(100);
                switch (later.payload orelse return error.MissingPayload) {
                    .page => |p| got.final = p.final,
                    .@"error" => got.code = later.status.?.status_class,
                    else => return error.UnexpectedPayload,
                }
            }
            if (got.final or got.code == null) {
                std.debug.print("{s}, pushed={}: {d} rows, final={}, no error\n", .{ @tagName(kind), pushed, got.rows, got.final });
                return error.SilentlyShortResult;
            }
            try testing.expectEqualStrings(want, got.code.?);
            const commit = try encodeProto(ga, schema.CommitRequest{ .session_id = session.id });
            try testing.expect(!(try decodeProto(schema.CommitResponse, ga, try grpc.handleCommit(commit, ga))).success);
        }
    }
}

test "GAP-0959: the scan deadline setting reaches gRPC" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const auth_was_enabled = user_mgmt.isAuthEnabled();
    user_mgmt.setAuthEnabled(false);
    defer user_mgmt.setAuthEnabled(auth_was_enabled);
    var grpc_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer grpc_arena.deinit();
    const ga = grpc_arena.allocator();
    for ([_]u64{ 0, 60_000 }) |ms| {
        var store = grpc.SessionStore.init(ga, .{ .scan_query_timeout_ms = ms });
        defer store.deinit();
        grpc.setSessionStore(&store);
        defer grpc.setSessionStore(null);
        const session = GrpcSession{ .store = &store, .id = try store.createSession("", "", null, null, null, false, 0), .ga = ga };
        try session.execute("MATCH (n:S) RETURN n.i, n.v");
        const deadline = store.getEntry(session.id).?.state.active_node_scan_stream.?.deadline_mono_ns;
        if (ms == 0) {
            try testing.expectEqual(@as(u64, 0), deadline);
        } else {
            const now = node_scan_stream.monoNanosNowForDeadline();
            try testing.expect(deadline > now and deadline <= now + ms * std.time.ns_per_ms);
        }
    }
}

// ---------------------------------------------------------------------------
// QUIC: a real server that leaves the pages to PULL, a reader and a writer.
// ---------------------------------------------------------------------------

fn quicExec(client: *util.QuicProtoClient, query: []const u8) !void {
    var r = try client.executeAndCollectWithTimeout(testing.allocator, query, util.emptyParams(), 100, 120);
    defer r.deinit(testing.allocator);
    if (r.error_code) |code| {
        std.debug.print("{s} failed: {s} {s}\n", .{ query[0..@min(query.len, 80)], code, r.error_message orelse "" });
        return error.QueryFailed;
    }
}

fn quicReply(client: *util.QuicProtoClient, aa: std.mem.Allocator) !schema.ExecutionResponse {
    while (true) {
        const packet = try client.readPacket(aa, 60_000);
        switch (packet.quic orelse return error.InvalidMessage) {
            .execute => |r| return r,
            .pull => |r| return r.response orelse error.MissingPayload,
            else => {},
        }
    }
}

fn quicPull(client: *util.QuicProtoClient, aa: std.mem.Allocator, page_size: u32) !schema.ExecutionResponse {
    try client.writeMessage(.{ .pull = .{ .request_id = 1, .page_size = page_size, .session_id = "" } });
    return quicReply(client, aa);
}

test "GAP-0959: QUIC PULL pages are one version" {
    try quicPages(.version);
}

test "SEC-011: QUIC PULL pages end when a policy changes" {
    try quicPages(.rights);
}

fn quicPages(part: Part) !void {
    const allocator = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_dir = try harness.tmpDirRealpathAlloc(aa, &tmp.sub_path);
    const addr = try util.formatAddr(aa, try util.getRandomPort());
    var server = try util.spawnServer(allocator, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir }, &.{"GEODE_INLINE_RESULTS=0"});
    defer server.deinit();
    try util.waitForServerReady(allocator, addr, 120_000);

    var reader = try util.QuicProtoClient.connect(allocator, addr);
    defer reader.deinit();
    var writer = try util.QuicProtoClient.connect(allocator, addr);
    defer writer.deinit();
    for ([_]*util.QuicProtoClient{ &reader, &writer }) |c| {
        var hello = try c.hello(allocator, util.defaultUsername(), util.defaultPassword());
        defer hello.deinit(allocator);
        try testing.expect(hello.success);
    }
    var at: usize = 0;
    while (at < node_count) : (at += 100) {
        var q = std.ArrayList(u8).empty;
        try q.appendSlice(aa, "CREATE ");
        for (at..at + 100) |i| try q.appendSlice(aa, try std.fmt.allocPrint(aa, "{s}(:S {{i: {d}, v: 0}})", .{ if (i > at) ", " else "", i }));
        try quicExec(&writer, q.items);
    }

    const read = schema.ExecuteRequest{ .session_id = "", .query = "MATCH (n:S) RETURN n.i, n.v", .params = .empty };
    if (part == .version) {
        try reader.writeMessage(.{ .execute = read });
        try testing.expect((try quicReply(&reader, aa)).payload.? == .schema);
        var tally = Tally{};
        var pages: usize = 0;
        while (true) : (pages += 1) {
            const page = switch ((try quicPull(&reader, aa, 100)).payload orelse return error.MissingPayload) {
                .page => |p| p,
                else => return error.UnexpectedPayload,
            };
            try tallyWirePage(&tally, page);
            if (page.final) break;
            if (pages == 0) for (writes) |q| try quicExec(&writer, q);
        }
        try testing.expect(pages > 2);
        try tally.expectBeforeWrite();
        return;
    }

    try reader.writeMessage(.{ .execute = read });
    try testing.expect((try quicReply(&reader, aa)).payload.? == .schema);
    try testing.expect((try quicPull(&reader, aa, 100)).payload.? == .page);
    try quicExec(&writer, "CREATE POLICY audit_p ON GRAPH * FOR READ USING current_user() = 'alice'");
    const later = try quicPull(&reader, aa, 100);
    if (later.payload.? != .@"error") return error.StaleAuthorization;
    try testing.expectEqualStrings("42501", later.status.?.status_class);
}

test "SEC-011: a QUIC result ended by a policy change fails its transaction" {
    const allocator = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_dir = try harness.tmpDirRealpathAlloc(aa, &tmp.sub_path);
    const addr = try util.formatAddr(aa, try util.getRandomPort());
    var server = try util.spawnServer(allocator, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir }, &.{"GEODE_INLINE_RESULTS_MAX_ROWS=100"});
    defer server.deinit();
    try util.waitForServerReady(allocator, addr, 120_000);
    var reader = try util.QuicProtoClient.connect(allocator, addr);
    defer reader.deinit();
    var writer = try util.QuicProtoClient.connect(allocator, addr);
    defer writer.deinit();
    for ([_]*util.QuicProtoClient{ &reader, &writer }) |c| {
        var hello = try c.hello(allocator, util.defaultUsername(), util.defaultPassword());
        defer hello.deinit(allocator);
        try testing.expect(hello.success);
    }
    const text = try aa.alloc(u8, 8000);
    @memset(text, 'x');
    for (0..20) |i| try quicExec(&writer, try std.fmt.allocPrint(aa, "CREATE (:B {{i: {d}, s: '{s}'}})", .{ i, text }));
    try quicExec(&writer, try seedQuery(aa, 300));

    var begun = try reader.begin(allocator);
    defer begun.deinit(allocator);
    // 48 MB, far past the stream's flow control window: the server waits for
    // this client to read while the policy changes.
    try reader.writeMessage(.{ .execute = .{ .session_id = "", .query = "MATCH (b:B), (n:S) RETURN n.i, b.s ORDER BY n.i", .params = .empty } });
    try testing.expect((try quicReply(&reader, aa)).payload.? == .schema);
    try quicExec(&writer, "CREATE POLICY audit_p ON GRAPH * FOR READ USING current_user() = 'alice'");
    while (true) {
        const reply = try quicReply(&reader, aa);
        switch (reply.payload orelse return error.MissingPayload) {
            .page => |p| if (p.final) return error.StaleAuthorization,
            .@"error" => {
                try testing.expectEqualStrings("42501", reply.status.?.status_class);
                break;
            },
            else => return error.UnexpectedPayload,
        }
    }
    // The transaction the statement ran in is over: COMMIT is refused.
    try testing.expect(!try reader.commit(allocator));
}

test "GAP-0959: QUIC PULL ends a scan past its deadline or on a dropped graph with an error" {
    try quicStopped(false);
}

test "GAP-0959: pages QUIC pushes past the scan deadline end with an error" {
    try quicStopped(true);
}

fn quicStopped(pushed: bool) !void {
    const allocator = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_dir = try harness.tmpDirRealpathAlloc(aa, &tmp.sub_path);
    const addr = try util.formatAddr(aa, try util.getRandomPort());
    const env: []const []const u8 = if (pushed)
        &.{ "GEODE_INLINE_RESULTS_MAX_ROWS=100", "GEODE_SCAN_QUERY_TIMEOUT_MS=1" }
    else
        &.{ "GEODE_INLINE_RESULTS=0", "GEODE_SCAN_QUERY_TIMEOUT_MS=3000" };
    var server = try util.spawnServer(allocator, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir }, env);
    defer server.deinit();
    try util.waitForServerReady(allocator, addr, 120_000);
    var reader = try util.QuicProtoClient.connect(allocator, addr);
    defer reader.deinit();
    var writer = try util.QuicProtoClient.connect(allocator, addr);
    defer writer.deinit();
    for ([_]*util.QuicProtoClient{ &reader, &writer }) |c| {
        var hello = try c.hello(allocator, util.defaultUsername(), util.defaultPassword());
        defer hello.deinit(allocator);
        try testing.expect(hello.success);
    }
    const read = schema.ExecuteRequest{ .session_id = "", .query = "MATCH (n:S) RETURN n.i, n.v", .params = .empty };

    if (!pushed) {
        try quicExec(&writer, "CREATE GRAPH gone");
        try quicExec(&writer, "USE GRAPH gone");
        try quicExec(&writer, try seedQuery(aa, 300));
        try quicExec(&reader, "USE GRAPH gone");
        try quicExec(&writer, "USE GRAPH default");
        try reader.writeMessage(.{ .execute = read });
        try testing.expect((try quicReply(&reader, aa)).payload.? == .schema);
        try testing.expect((try quicPull(&reader, aa, 100)).payload.? == .page);
        try quicExec(&writer, "DROP GRAPH gone");
        const later = try quicPull(&reader, aa, 100);
        if (later.payload.? != .@"error") return error.SilentlyShortResult;
        try testing.expectEqualStrings("40001", later.status.?.status_class);
        try quicExec(&reader, "USE GRAPH default");
    }

    try quicExec(&writer, try seedQuery(aa, node_count));
    var begun = try reader.begin(allocator);
    defer begun.deinit(allocator);
    try reader.writeMessage(.{ .execute = read });
    if (!pushed) {
        try testing.expect((try quicReply(&reader, aa)).payload.? == .schema);
        try testing.expect((try quicPull(&reader, aa, 100)).payload.? == .page);
        std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(3100), .awake) catch {};
        try reader.writeMessage(.{ .pull = .{ .request_id = 1, .page_size = 100, .session_id = "" } });
    }
    var rows: usize = 0;
    while (true) {
        const reply = try quicReply(&reader, aa);
        switch (reply.payload orelse return error.MissingPayload) {
            .schema => {},
            .page => |p| {
                rows += p.rows.items.len;
                if (p.final or !pushed) {
                    std.debug.print("{d} more rows of {d}, final={}, no error\n", .{ rows, node_count, p.final });
                    return error.SilentlyShortResult;
                }
            },
            .@"error" => {
                try testing.expectEqualStrings("57014", reply.status.?.status_class);
                break;
            },
            else => return error.UnexpectedPayload,
        }
    }
    try testing.expect(!try reader.commit(allocator));
}
