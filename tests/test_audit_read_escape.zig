// RD-5: a result shows what the graph held when it was read, whatever happens
// to the graph once the read let go of it.
//
// A result may point into the store. What it points at must be the result's
// own, or belong to the copy of the graph it was read from. Two parts were
// neither: the rows of a parallel UNION arm, which read the store itself while
// the request's thread read a copy, and a stored list, which was not copied.
//
// In process, at the point where the read lets go of its locks, a statement
// writes every property and a checkpoint runs. The answer must be the one the
// same statement gave before.
//
// CANARY: REQ=REQ-RD-5-READ-CHECKPOINT; FEATURE="StatementIsolation"; ASPECT=ResultEscapesNothing; STATUS=TESTED; TEST=tests/test_audit_read_escape.zig; OWNER=engine; UPDATED=2026-12-23

const std = @import("std");
const testing = std.testing;
const schema = @import("schema");
const protobuf = @import("protobuf");
const geode = @import("geode");
const grpc = @import("grpc_impl").impl;
const harness = @import("node_scan_stream_harness.zig");

const graph_store = geode.graph_store;
const read_regime = geode.read_regime;
const user_mgmt = geode.user_management;
const Harness = harness.Harness;

/// Above `set_operations.PARALLEL_UNION_MIN_POSTING_SIZE`.
const n_nodes = 600;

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

const World = struct {
    h: Harness,
    auth_was_enabled: bool,
    arena: std.heap.ArenaAllocator,
    sessions: grpc.SessionStore,
    id: []const u8,

    fn init(self: *World, tenant: ?[]const u8) !void {
        harness.silenceEngineLogs();
        self.h = try Harness.init(testing.allocator);
        errdefer self.h.deinit();
        if (tenant) |t| self.h.ctx.tenant_id = t;
        self.auth_was_enabled = user_mgmt.isAuthEnabled();
        user_mgmt.setAuthEnabled(false);
        self.arena = std.heap.ArenaAllocator.init(testing.allocator);
        const ga = self.arena.allocator();
        self.sessions = grpc.SessionStore.init(ga, .{});
        grpc.setSessionStore(&self.sessions);
        self.id = try self.sessions.createSession("", "", null, tenant, null, false, 0);
        var at: usize = 0;
        while (at < n_nodes) : (at += 100) {
            var q = std.ArrayList(u8).empty;
            try q.appendSlice(ga, "CREATE ");
            for (at..at + 100) |i| try q.appendSlice(ga, try std.fmt.allocPrint(ga, "{s}(:S {{i: {d}, s: 'old-{d}-abcdefghijklmnopqrstuvwxyz', l: ['old-{d}-first', 'old-{d}-second']}})", .{ if (i > at) ", " else "", i, i, i, i }));
            _ = try self.answer(ga, q.items);
        }
        _ = try self.answer(ga, "MATCH (a:S), (b:S) WHERE a.i < 60 AND b.i = a.i + 1 CREATE (a)-[:N {w: 'old-abcdefghijklmnopqrstuvwxyz'}]->(b)");
    }

    fn deinit(self: *World) void {
        grpc.setSessionStore(null);
        self.sessions.deinit();
        self.arena.deinit();
        user_mgmt.setAuthEnabled(self.auth_was_enabled);
        self.h.deinit();
    }

    fn execute(self: *World, aa: std.mem.Allocator, query: []const u8) !schema.ExecutionResponse {
        const req = try encodeProto(aa, schema.ExecuteRequest{ .session_id = self.id, .query = query, .params = .empty });
        return decodeProto(schema.ExecutionResponse, aa, try grpc.handleExecute(req, self.arena.allocator(), null));
    }

    /// The error code `query` answers; "" for none.
    fn code(self: *World, aa: std.mem.Allocator, query: []const u8) ![]const u8 {
        const first = try self.execute(aa, query);
        return switch (first.payload orelse return error.MissingPayload) {
            .@"error" => |e| e.code,
            else => "",
        };
    }

    /// The rows of `query` as they are sent.
    fn answer(self: *World, aa: std.mem.Allocator, query: []const u8) ![]const []const u8 {
        const first = try self.execute(aa, query);
        switch (first.payload orelse return error.MissingPayload) {
            .schema => {},
            .@"error" => |e| {
                std.debug.print("{s}: {s} {s}\n", .{ query[0..@min(query.len, 120)], e.code, e.message });
                return error.QueryFailed;
            },
            else => return error.UnexpectedPayload,
        }
        var out = std.ArrayList([]const u8).empty;
        while (true) {
            const pull = try encodeProto(aa, schema.PullRequest{ .session_id = self.id, .page_size = 5000 });
            const resp = try decodeProto(schema.PullResponse, aa, try grpc.handlePull(pull, self.arena.allocator()));
            const page = switch ((resp.response orelse return error.MissingPayload).payload.?) {
                .page => |p| p,
                else => return error.UnexpectedPayload,
            };
            for (page.rows.items) |row| try out.append(aa, try encodeProto(aa, row));
            if (page.final) return out.items;
        }
    }
};

/// Everything the read could still point at is written over and freed, once.
const Release = struct {
    var world: ?*World = null;
    var failed: ?anyerror = null;

    fn hook() void {
        const w = world orelse return;
        world = null;
        // On a thread of its own: the reader's has the read's state.
        const t = std.Thread.spawn(.{}, run, .{w}) catch |err| {
            failed = err;
            return;
        };
        t.join();
    }

    fn run(w: *World) void {
        overwrite(w) catch |err| {
            failed = err;
        };
    }

    fn overwrite(w: *World) !void {
        const lock = graph_store.acquireGraphWriteLock("default");
        {
            defer graph_store.releaseGraphLock(lock);
            try w.h.seed(&.{
                "MATCH (n:S) SET n.s = 'new', n.l = ['new']",
                "MATCH (a:S)-[e:N]->(b:S) SET e.w = 'new'",
            });
        }
        try graph_store.getGlobalAdapter().?.checkpointGraph("default");
    }
};

const Case = struct { q: []const u8, rows: usize, parallel: bool = false };
const cases = [_]Case{
    .{ .q = "MATCH (n:S) WITH n RETURN n, n.s, n.l", .rows = n_nodes },
    .{ .q = "MATCH (n:S) WITH n RETURN collect(n.l), collect(n)", .rows = 1 },
    .{ .q = "MATCH (a:S)-[e:N]->(b:S) RETURN a.l, e, b", .rows = 60 },
    .{ .q = "MATCH p = (a:S)-[:N]->(b:S) RETURN p, [a.l, a.s]", .rows = 60 },
    .{ .q = "MATCH (n:S) RETURN n UNION ALL MATCH (m:S) WHERE m.i < 20 RETURN m AS n", .rows = n_nodes + 20, .parallel = true },
    .{ .q = "MATCH (n:S) WHERE n.i < 20 RETURN n UNION ALL MATCH (m:S) RETURN m AS n", .rows = n_nodes + 20, .parallel = true },
    .{ .q = "MATCH (n:S) RETURN n.s AS x UNION ALL MATCH (m:S) WHERE m.i < 20 RETURN m.s AS x", .rows = n_nodes + 20, .parallel = true },
    .{ .q = "MATCH (n:S) RETURN n.l AS x UNION ALL MATCH (m:S) WHERE m.i < 20 RETURN m.l AS x", .rows = n_nodes + 20, .parallel = true },
    .{ .q = "MATCH (n:S) RETURN n.s AS x UNION MATCH (m:S) WHERE m.i < 20 RETURN m.s AS x", .rows = n_nodes, .parallel = true },
    .{ .q = "MATCH (a:S)-[e:N]->(b:S) RETURN a, e, b UNION ALL MATCH (a:S)-[e:N]->(b:S) WHERE a.i < 20 RETURN a, e, b UNION ALL MATCH (a:S)-[e:N]->(b:S) WHERE a.i < 10 RETURN a, e, b", .rows = 90, .parallel = true },
    .{ .q = "MATCH (n:S) RETURN n.s AS x INTERSECT MATCH (m:S) WHERE m.i < 20 RETURN m.s AS x", .rows = 20 },
    .{ .q = "MATCH (n:S) RETURN n.s AS x EXCEPT MATCH (m:S) WHERE m.i < 20 RETURN m.s AS x", .rows = n_nodes - 20 },
    .{ .q = "CALL { MATCH (n:S) RETURN n, n.s, n.l }", .rows = n_nodes },
};

fn escapes(tenant: ?[]const u8) !void {
    var failures: usize = 0;
    for (cases) |c| {
        var w: World = undefined;
        try w.init(tenant);
        defer w.deinit();
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const aa = arena.allocator();
        const before = geode.execution.parallelUnionInvocations();
        const want = w.answer(aa, c.q) catch |err| {
            failures += 1;
            std.debug.print("{s}: {s}\n", .{ @errorName(err), c.q });
            continue;
        };
        if (want.len != c.rows) {
            failures += 1;
            std.debug.print("{d} rows, not {d}: {s}\n", .{ want.len, c.rows, c.q });
        }
        try testing.expectEqual(c.parallel, geode.execution.parallelUnionInvocations() > before);
        Release.failed = null;
        Release.world = &w;
        read_regime.test_on_release = Release.hook;
        defer read_regime.test_on_release = null;
        const got = try w.answer(aa, c.q);
        if (Release.failed) |err| return err;
        try testing.expect(Release.world == null);
        try testing.expectEqual(want.len, got.len);
        var wrong: usize = 0;
        for (want, got) |x, y| {
            if (!std.mem.eql(u8, x, y)) wrong += 1;
        }
        if (wrong > 0) {
            failures += 1;
            std.debug.print("{d} of {d} rows changed after they were read: {s}\n", .{ wrong, got.len, c.q });
        }
    }
    try testing.expectEqual(@as(usize, 0), failures);
}

test "RD-5: a result of a tenant's session does not change after it was read" {
    try escapes("acme");
}

test "RD-5: a result of a session without a tenant does not change after it was read" {
    try escapes(null);
}

// CANARY: REQ=REQ-GAP-0959-READ-REGIME; FEATURE="StatementIsolation"; ASPECT=ResultCopyBudget; STATUS=TESTED; TEST=tests/test_audit_read_escape.zig; OWNER=engine; UPDATED=2026-12-23
test "GAP-0959: the copy of a read's result counts against the read's budget, that of a write's does not" {
    var w: World = undefined;
    try w.init(null);
    defer w.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const text = try aa.alloc(u8, 8192);
    @memset(text, 'x');
    for (0..200) |i| _ = try w.answer(aa, try std.fmt.allocPrint(aa, "CREATE (:B {{i: {d}, s: '{s}', l: ['{s}']}})", .{ i, text, text }));
    _ = try w.answer(aa, "CREATE (:C {i: 0})");
    const read = "MATCH (n:B) WITH n RETURN n";
    try testing.expectEqualStrings("", try w.code(aa, read));
    // The rows point into the store; their copy is above 3 MiB.
    geode.read_budget.setBudgetBytesForTest(2 * 1024 * 1024);
    defer geode.read_budget.setBudgetBytesForTest(0);
    try testing.expectEqualStrings("53200", try w.code(aa, read));
    try testing.expectEqualStrings("", try w.code(aa, "MATCH (n:B) SET n.v = 1 RETURN n"));
    try testing.expectEqual(@as(usize, 1), (try w.answer(aa, "MATCH (n:C) WITH n RETURN n")).len);
}

/// The client goes away at the second poll: in the second row, or in the list
/// of the only one.
const Leaves = struct {
    var gone: std.atomic.Value(bool) = .init(false);
    var polls: usize = 0;

    fn onCheck() void {
        polls += 1;
        if (polls == 2) gone.store(true, .release);
    }

    fn reset() void {
        polls = 0;
        gone.store(false, .release);
    }
};

test "GAP-0959: the copy of a read's result ends when its client is gone" {
    var w: World = undefined;
    try w.init(null);
    defer w.deinit();
    const aa = w.h.arena.allocator();
    for ([_][]const u8{ "MATCH (n:S) WITH n RETURN n", "MATCH (n:S), (m:S) WHERE m.i < 2 RETURN collect(n) AS c" }) |q| {
        var result = try w.h.run(q);
        result.owns_value_memory = false;
        var scope: geode.read_budget.Scope = .{ .budget_bytes = geode.read_budget.unlimited, .cancel = &Leaves.gone };
        geode.read_budget.beginScope(&scope);
        defer geode.read_budget.endScope(&scope);
        geode.read_budget.test_on_check = Leaves.onCheck;
        defer geode.read_budget.test_on_check = null;
        Leaves.reset();
        try testing.expectError(error.ReadQueryCancelled, geode.execution.ownResultValues(aa, &result));
        Leaves.reset();
        try testing.expectError(error.ReadQueryCancelled, geode.execution.ownGraphEntities(aa, &result));
    }
}
