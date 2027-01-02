// A node that cannot be read is not a hidden node.
//
// Under a row policy a traversal, a procedure, a degree and a knn() decide
// each node they reach on a transient copy (`decideOnTransientNode`). When the
// copy could not be made (here: the store is refused memory), the answer was
// "no such node", and the statement returned fewer rows, a shorter path or a
// smaller degree and reported success.
//
// The store's memory is refused at the k-th allocation of a statement, alone
// or with every one after it, for every k until the statement needs no more.
// The caches hold none of the nodes when the statement starts. Each run must
// give the whole answer or an error. The procedures run in a transaction body,
// where they read the store itself; a CALL of its own reads a snapshot.
//
// CANARY: REQ=REQ-AUDIT-ROWSEC-UNREADABLE-NODE; FEATURE="TraversalRowVisibility"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_rowsec_unreadable_node.zig; OWNER=security; UPDATED=2026-12-23

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const h = @import("rls_session_harness.zig");
const evicted = @import("evicted_nodes_harness.zig");

const rls_filter = @import("grpc_impl").rls_filter;
const execution = geode.execution;
const graph_store = geode.graph_store;
const gps = geode.security.gps;
const policy_catalog = geode.security.policy_catalog;
/// The store's memory: refuses this thread's `left`-th allocation from `arm`,
/// alone or with all after it.
const Refusing = struct {
    threadlocal var left: ?usize = null;
    threadlocal var and_after = false;
    threadlocal var refused = false;

    const allocator: std.mem.Allocator = .{ .ptr = undefined, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };

    fn arm(n: usize, all_after: bool) void {
        left = n;
        and_after = all_after;
        refused = false;
    }
    fn disarm() bool {
        left = null;
        return refused;
    }
    fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        if (left) |n| {
            if (n > 0) {
                left = n - 1;
            } else if (and_after or !refused) {
                refused = true;
                return null;
            }
        }
        return testing.allocator.rawAlloc(len, alignment, ra);
    }
    fn resize(_: *anyopaque, m: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        return testing.allocator.rawResize(m, alignment, new_len, ra);
    }
    fn remap(_: *anyopaque, m: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return testing.allocator.rawRemap(m, alignment, new_len, ra);
    }
    fn free(_: *anyopaque, m: []u8, alignment: std.mem.Alignment, ra: usize) void {
        testing.allocator.rawFree(m, alignment, ra);
    }
};

fn answer(s: *h.Session, query: []const u8) ![]const u8 {
    return std.mem.join(s.arena.allocator(), ";", try h.rowsOf(s, query));
}

test "a statement under a row policy that cannot read a node fails, and never answers without it" {
    try evicted.boundCaches();
    defer evicted.restoreCaches();
    graph_store.setTestGlobalStoreAllocator(Refusing.allocator);
    defer graph_store.setTestGlobalStoreAllocator(null);
    var s = try h.Session.init(.label_policy);
    defer s.deinit();
    const aa = s.arena.allocator();

    for ([_][]const u8{
        "CREATE (:Doc {s: 'a', emb: vectorf32([1.0, 0.0])})-[:E {eemb: vectorf32([1.0, 0.0])}]->(:Doc {s: 'b', emb: vectorf32([0.5, 0.5])})",
        "MATCH (b:Doc {s: 'b'}) CREATE (b)-[:E {eemb: vectorf32([0.0, 1.0])}]->(:Doc {s: 'c', emb: vectorf32([0.0, 1.0])})",
        "MATCH (b:Doc {s: 'b'}) CREATE (b)-[:E]->(:Hidden {s: 'h'})",
        "CREATE (:Vec {s: 'v1', only: vectorf32([1.0, 0.0])})",
        "CREATE (:Vec {s: 'v2', only: vectorf32([0.0, 1.0])})",
        "CREATE INDEX vec_only ON Vec (only) USING vector",
    }) |q| s.execAs(null, q) catch |err| {
        std.debug.print("{s}: {s}\n", .{ q, @errorName(err) });
        return err;
    };
    const store = graph_store.getGlobalStore(testing.allocator);
    const b = blk: {
        const r = try s.run("MATCH (b:Doc {s: 'b'}) RETURN id(b) AS id");
        break :blk r.rows[0][0].Int;
    };
    const a = blk: {
        const r = try s.run("MATCH (a:Doc {s: 'a'}) RETURN id(a) AS id");
        break :blk r.rows[0][0].Int;
    };
    var filler: evicted.Filler = .{};
    try filler.init(store);
    try s.restrict("Hidden");
    // As a server request: the policies apply to a CALL through it.
    const previous = execution.pushActiveContext(&s.ctx);
    defer execution.popActiveContext(previous);

    const Case = struct { q: []const u8, want: ?[]const u8 = null };
    const cases = [_]Case{
        .{ .q = "MATCH (:Doc {s: 'a'})-[:E*1..3]->(x) RETURN x.s AS s", .want = "b;c" },
        .{ .q = "MATCH (a:Doc {s: 'a'}) RETURN COUNT { (a)-[:E*1..3]->(x) } AS n", .want = "2" },
        .{ .q = "MATCH (a:Doc {s: 'a'}), (c:Doc {s: 'c'}) RETURN length(shortestPath((a)-[:E*1..5]->(c))) AS n", .want = "2" },
        .{ .q = try std.fmt.allocPrint(aa, "RETURN outdegree({d}) AS n", .{b}), .want = "1" },
        .{ .q = "START TRANSACTION { CALL algo.degree.stream() }" },
        .{ .q = "START TRANSACTION { CALL algo.unionfind.stream() }" },
        .{ .q = try std.fmt.allocPrint(aa, "START TRANSACTION {{ CALL algo.bfs.stream({d}, {{maxDepth: 3}}) }}", .{a}) },
        .{ .q = "RETURN size(knn('eemb', vectorf32([0.0, 1.0]), 5, 'l2')) AS n", .want = "2" },
        .{ .q = "RETURN size(knn('only', vectorf32([0.0, 1.0]), 5, 'l2')) AS n", .want = "2" },
    };
    var failures: usize = 0;
    for (cases) |case| {
        const whole = try answer(&s, case.q);
        if (case.want) |want| try testing.expectEqualStrings(want, whole);
        var refusals: usize = 0;
        for ([_]bool{ false, true }) |all_after| {
            var k: usize = 0;
            while (true) : (k += 1) {
                try filler.evict(store);
                Refusing.arm(k, all_after);
                const got = answer(&s, case.q);
                const refused = Refusing.disarm();
                if (got) |text| {
                    if (!std.mem.eql(u8, text, whole)) {
                        failures += 1;
                        std.debug.print("{s}\n  allocation {d} refused{s}: answered {s}, not {s}\n", .{ case.q, k, if (all_after) " and all after it" else "", text, whole });
                    }
                    // Both are 53200; the second is the check of a procedure's rows.
                } else |err| if (err != error.OutOfMemory and err != error.RowSecurityFilterUnavailable) {
                    failures += 1;
                    std.debug.print("{s}\n  allocation {d} refused: {s}\n", .{ case.q, k, @errorName(err) });
                }
                if (!refused) break;
                refusals += 1;
            }
        }
        std.debug.print("{s}: {d} refusals\n", .{ case.q, refusals });
        try testing.expect(refusals > 0);
    }
    try testing.expectEqual(@as(usize, 0), failures);
}

test "the algorithm post-filter withholds every row when it cannot read a node a row names" {
    try evicted.boundCaches();
    defer evicted.restoreCaches();
    graph_store.setTestGlobalStoreAllocator(Refusing.allocator);
    defer graph_store.setTestGlobalStoreAllocator(null);
    var s = try h.Session.init(.label_policy);
    defer s.deinit();
    const store = graph_store.getGlobalStore(testing.allocator);
    const seen = try store.createNodeWithGraph(&.{"Doc"}, "default");
    const hidden = try store.createNodeWithGraph(&.{"Hidden"}, "default");
    var filler: evicted.Filler = .{};
    try filler.init(store);
    try s.restrict("Hidden");

    // Row order: one dropped, one kept, then the ones checked last.
    const ids = [_]u64{ hidden, seen, hidden, seen };
    var refusals: usize = 0;
    var k: usize = 0;
    while (true) : (k += 1) {
        var result = try idRows(&ids);
        defer result.deinit(testing.allocator);
        try filler.evict(store);
        Refusing.arm(k, false);
        const removed = rls_filter.applyAlgorithmRLSFilter(testing.allocator, &result, s.label_engine.?, store, h.session_user, "default");
        const refused = Refusing.disarm();
        if (removed) |n| {
            try testing.expectEqual(@as(usize, 2), n);
            try testing.expectEqual(@as(usize, 2), result.rows.len);
            for (result.rows) |row| try testing.expectEqual(@as(i64, @intCast(seen)), row[0].Int);
        } else |err| {
            try testing.expect(err == error.RowSecurityFilterUnavailable or err == error.StorageReadFailed);
            try testing.expectEqual(@as(usize, 0), result.rows.len);
        }
        if (!refused) break;
        refusals += 1;
    }
    try testing.expect(refusals > 0);
}

fn idRows(ids: []const u64) !execution.ExecutionResult {
    const a = testing.allocator;
    const columns = try a.alloc([]const u8, 1);
    columns[0] = try a.dupe(u8, "nodeId");
    const rows = try a.alloc([]h.Value, ids.len);
    for (ids, rows) |id, *row| {
        row.* = try a.alloc(h.Value, 1);
        row.*[0] = .{ .Int = @intCast(id) };
    }
    return .{ .columns = columns, .rows = rows, .flags = std.ArrayList([]const u8).empty };
}

// A row or tenant check that could not run.
//
// Refused memory while a row was prepared for a policy hid the row: the
// statement answered without it and reported success.
//
// CANARY: REQ=REQ-AUDIT-ROWSEC-CHECK-ERRORS; FEATURE="RLS Expression Wiring"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_rowsec_unreadable_node.zig; OWNER=security; UPDATED=2026-12-23

/// The verdict of a check that may be declared without an error.
fn verdict(v: anytype) anyerror!bool {
    return v;
}

test "a row check that is refused memory is an error, not a hidden row" {
    var s = try h.Session.init(.expr_policy);
    defer s.deinit();
    try s.execAs(null, "CREATE (:Doc {s: 'a'})-[:OPEN {x: 'plain'}]->(:Doc {s: 'b'})");
    try s.restrict("");
    try s.restrictEdgeType("OPEN");
    const store = graph_store.getGlobalStore(testing.allocator);
    const eid = ((try store.getOutgoingEdgeIdsOrError(try s.idOf("a"))) orelse return error.NoEdge)[0];
    const edge = (try store.getEdgeHydratedChecked(eid)) orelse return error.NoEdge;

    const prev = execution.pushActiveContext(&s.ctx);
    defer execution.popActiveContext(prev);
    var none = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var row = std.StringHashMap(@import("rls").Value).init(none.allocator());
    defer row.deinit();
    try testing.expectError(error.OutOfMemory, verdict(execution.passesEdgeRLSFilter(&row, &edge)));
    var whole = std.StringHashMap(@import("rls").Value).init(testing.allocator);
    defer whole.deinit();
    try testing.expect(try verdict(execution.passesEdgeRLSFilter(&whole, &edge)));
}

fn noProperties(_: *const anyopaque, _: []const u8) @import("geode").security.policy_expression.RowValue {
    return .missing;
}

test "session attributes that are refused memory are an error, not a hidden row" {
    var cat = policy_catalog.PolicyCatalog.init(testing.allocator);
    defer cat.deinit();
    try cat.addPolicyStrict(.{
        .name = "by_team",
        .scope_graph = "g",
        .actions = &.{.read},
        .effect = .allow,
        .expression_source = "owner = current_user() OR principal.attributes.team = 'blue'",
        .enabled = true,
    });
    policy_catalog.setGlobalCatalog(&cat);
    defer policy_catalog.clearGlobalCatalog();
    const none: u8 = 0;
    const session = gps.RowSession{ .username = "alice", .tenant_id = null, .active_graph = null };
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    // The store holds one attribute of alice, so the snapshot allocates.
    const attrs = @import("user_attr_store");
    attrs.setAllocatorForTesting(testing.allocator);
    defer attrs.resetForTesting(testing.allocator);
    try attrs.setAttribute(testing.allocator, "alice", "team", "blue");
    try testing.expectError(error.OutOfMemory, verdict(gps.rowPoliciesAllow(failing.allocator(), session, "g", .{ .ctx = &none, .getFn = noProperties })));
    try testing.expect(try verdict(gps.rowPoliciesAllow(testing.allocator, session, "g", .{ .ctx = &none, .getFn = noProperties })));
}
