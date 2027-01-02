// Audit 2026-12-22, full-text search and what a statement hides or undoes:
//
// - The limit of geode.fts.search, phrase and proximity counts the hits the
//   session may see. It was applied before the row filter, so hidden hits that
//   score higher took the places of visible ones, and the shorter answer told
//   that they exist.
// - A DETACH DELETE that is cancelled between two edges leaves the node's
//   entries in the fulltext, vector and property indexes. The fulltext entry
//   went before the edges, and nothing brought it back.
// - A search ends when its statement is cancelled (57014) or over its budget
//   (53200), wherever it is, and lets go of the index then: a DROP INDEX waits
//   for every search of it. It read the whole index first, unmetered, and an
//   error of it was "Unsupported".
//
// CANARY: REQ=REQ-AUDIT-ROWSEC-FULLTEXT; FEATURE="FullText"; ASPECT=LimitAfterRowFilter; STATUS=TESTED; TEST=tests/test_audit_rowsec_fulltext.zig; OWNER=fts; UPDATED=2026-12-24

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const h = @import("rls_session_harness.zig");

const execution = geode.execution;
const statement_undo = geode.statement_undo;

/// As a server runs a statement: a program, so with its undo.
fn program(s: *h.Session, q: []const u8) !execution.ExecutionResult {
    const aa = s.arena.allocator();
    const parsed = try aa.create(@TypeOf(try geode.parseGql(q, aa)));
    parsed.* = try geode.parseGql(q, aa);
    return execution.executeProgramWithContext(aa, &parsed.program, s.ctx);
}

fn int(s: *h.Session, q: []const u8) !i64 {
    const r = try program(s, q);
    if (r.rows.len != 1) return error.NotOneRow;
    return r.rows[0][0].Int;
}

const hidden = 120;
const visible = 3;

fn limits(mode: h.Mode) !usize {
    var s = try h.Session.init(mode);
    defer s.deinit();
    const aa = s.arena.allocator();
    // Hidden from the session, and better hits: shorter, and more of them
    // than the default limit.
    for (0..hidden) |_| try s.execAs(if (mode == .tenant_scoped) h.tenant_b else null, "CREATE (:Doc:Hidden {cls: 'secret', t: 'apple pie apple pie'})");
    for (0..visible) |i| try s.execAs(if (mode == .tenant_scoped) h.tenant_a else null, try std.fmt.allocPrint(aa, "CREATE (:Doc {{cls: 'public', v: {d}, t: 'apple pie with a long list of other words{s}'}})", .{ i, ([_][]const u8{ "", " and more", " and more and yet more" })[i] }));
    try s.execAs(null, "CREATE INDEX docs FOR (n:Doc) ON (n.t) USING fulltext");
    try s.restrict("Hidden");

    var bad: usize = 0;
    for ([_][]const u8{ "search('docs', 'apple'", "phrase('docs', 'apple pie'", "proximity('docs', 'apple pie', 3" }) |call| {
        // The order the visible hits have among themselves.
        const all = try program(&s, try std.fmt.allocPrint(aa, "CALL geode.fts.{s}, 0)", .{call}));
        for ([_]?usize{ 0, 1, 2, visible, 50, null }) |max| {
            const q = if (max) |m| try std.fmt.allocPrint(aa, "CALL geode.fts.{s}, {d})", .{ call, m }) else try std.fmt.allocPrint(aa, "CALL geode.fts.{s})", .{call});
            const r = try program(&s, q);
            const want = if (max == null or max.? == 0) visible else @min(max.?, visible);
            var same = r.rows.len == want and all.rows.len == visible;
            if (same) for (r.rows, all.rows[0..want]) |a, b| {
                same = same and a[0].Int == b[0].Int;
            };
            if (!same) {
                bad += 1;
                std.debug.print("[{s}] {s}: {d} row(s), want {d}\n", .{ @tagName(mode), q, r.rows.len, want });
            }
        }
    }
    return bad;
}

test "the limit of a full-text search counts the hits the session may see" {
    var bad: usize = 0;
    for ([_]h.Mode{ .label_policy, .expr_policy, .tenant_scoped }) |mode| bad += try limits(mode);
    try testing.expectEqual(@as(usize, 0), bad);
}

const Cancel = struct {
    var flag: std.atomic.Value(bool) = .init(false);
    var left: usize = 0;
    fn hook(_: u64) void {
        if (left == 0) flag.store(true, .release) else left -= 1;
    }
};

const spokes = 6;

/// How many of the hubs each index, the nodes and their edges answer.
const Answers = struct { fulltext: i64, vector: i64, property: i64, nodes: i64, edges: i64 };

fn answers(s: *h.Session) !Answers {
    return .{
        .fulltext = try int(s, "CALL geode.fts.search('hubs', 'apple') YIELD node RETURN count(node) AS n"),
        .vector = try int(s, "RETURN size(knn('emb', vectorf32([0.0, 1.0]), 5, 'l2')) AS n"),
        .property = try int(s, "MATCH (n:Hub {s: 'hub0'}) RETURN count(n) AS n") + try int(s, "MATCH (n:Hub {s: 'hub1'}) RETURN count(n) AS n"),
        .nodes = try int(s, "MATCH (n:Hub) RETURN count(n) AS n"),
        .edges = try int(s, "MATCH (:Hub)-[r:E]->(:Spoke) RETURN count(r) AS n"),
    };
}

test "a cancelled DETACH DELETE leaves the nodes in every index" {
    var s = try h.Session.init(.no_policy);
    defer s.deinit();
    const aa = s.arena.allocator();
    for (0..2) |i| {
        try s.execAs(null, try std.fmt.allocPrint(aa, "CREATE (:Hub {{s: 'hub{d}', t: 'apple pie', emb: vectorf32([0.0, 1.0])}})", .{i}));
        for (0..spokes) |_| try s.execAs(null, try std.fmt.allocPrint(aa, "MATCH (x:Hub {{s: 'hub{d}'}}) CREATE (x)-[:E]->(:Spoke)", .{i}));
    }
    try s.execAs(null, "CREATE INDEX hubs FOR (n:Hub) ON (n.t) USING fulltext");
    try s.execAs(null, "CREATE INDEX hub_emb ON Hub (emb) USING vector WITH (metric = 'l2')");
    try s.execAs(null, "CREATE INDEX hub_s ON Hub (s) USING btree");
    const whole = Answers{ .fulltext = 2, .vector = 2, .property = 2, .nodes = 2, .edges = 2 * spokes };
    try testing.expectEqual(whole, try answers(&s));

    geode.read_budget.setWatchdogCancelSource(&Cancel.flag);
    defer geode.read_budget.setWatchdogCancelSource(null);
    var bad: usize = 0;
    // In the first node's edges, and in the second's, the first being gone.
    for ([_]usize{ 0, 3, spokes, spokes + 2 }) |k| {
        Cancel.left = k;
        statement_undo.test_after_edge_delete = &Cancel.hook;
        const got = program(&s, "MATCH (n:Hub) DETACH DELETE n");
        statement_undo.test_after_edge_delete = null;
        Cancel.flag.store(false, .release);
        if (got) |_| return error.NotCancelled else |err| try testing.expectEqual(error.WriteQueryCancelled, err);
        const now = try answers(&s);
        if (!std.meta.eql(whole, now)) {
            bad += 1;
            std.debug.print("cancelled after edge {d}: {any}, want {any}\n", .{ k, now, whole });
        }
        // Whole again for the next round, whatever this one lost.
        _ = try program(&s, "CALL geode.fts.rebuild('hubs')");
    }
    // One that is not cancelled takes them all.
    _ = try program(&s, "MATCH (n:Hub) DETACH DELETE n");
    try testing.expectEqual(Answers{ .fulltext = 0, .vector = 0, .property = 0, .nodes = 0, .edges = 0 }, try answers(&s));
    try testing.expectEqual(@as(usize, 0), bad);
}

const searches = [_][]const u8{
    "CALL geode.fts.search('docs', 'apple pie', 3)",
    "CALL geode.fts.phrase('docs', 'apple pie', 3)",
    "CALL geode.fts.proximity('docs', 'apple pie', 3, 3)",
};

const CancelAtCheck = struct {
    var flag: std.atomic.Value(bool) = .init(false);
    var left: usize = 0;
    fn hook() void {
        // The answer's copy is checked too, with the search over and no scope.
        if (geode.read_budget.activeScope() == null) return;
        if (left == 0) flag.store(true, .release) else left -= 1;
    }
};

/// How many searches still hold the index.
fn holders() usize {
    const facade = geode.graph_store.getGlobalAdapter().?.getFulltextIndexNamed(geode.graph_store.DEFAULT_GRAPH_NAME, "docs").?;
    return @intCast(facade.adapter.getIndex("docs").?.refs);
}

test "a search ends with its statement and lets go of the index" {
    var s = try h.Session.init(.no_policy);
    defer s.deinit();
    for (0..700) |_| try s.execAs(null, "CREATE (:Doc {t: 'apple pie'})");
    try s.execAs(null, "CREATE INDEX docs FOR (n:Doc) ON (n.t) USING fulltext");

    const budget = geode.read_budget;
    budget.setWatchdogCancelSource(&CancelAtCheck.flag);
    defer budget.setWatchdogCancelSource(null);
    for (searches) |call| {
        // Cancelled at its first check, its second, ... until one is not reached.
        var k: usize = 0;
        while (true) : (k += 1) {
            CancelAtCheck.left = k;
            budget.test_on_check = &CancelAtCheck.hook;
            const got = program(&s, call);
            budget.test_on_check = null;
            const reached = CancelAtCheck.flag.swap(false, .acq_rel);
            try testing.expectEqual(@as(usize, 0), holders());
            if (got) |r| {
                try testing.expectEqual(false, reached);
                try testing.expectEqual(@as(usize, 3), r.rows.len);
                break;
            } else |err| {
                try testing.expectEqual(error.ReadQueryCancelled, err);
                try testing.expectEqualStrings("57014", geode.proto_util.mapError(err).code);
            }
        }
        // Two terms of 700 postings, a check at every 256 of them.
        std.debug.print("{s}: {d} checks\n", .{ call, k });
        try testing.expect(k >= 6);

        // From next to nothing to enough for all of it.
        var bytes: u64 = 1;
        var refused: usize = 0;
        while (true) : (bytes *= 4) {
            budget.setBudgetBytesForTest(bytes);
            const got = program(&s, call);
            budget.setBudgetBytesForTest(0);
            try testing.expectEqual(@as(usize, 0), holders());
            if (got) |r| {
                try testing.expectEqual(@as(usize, 3), r.rows.len);
                break;
            } else |err| {
                refused += 1;
                try testing.expectEqual(error.ReadQueryBudgetExceeded, err);
                try testing.expectEqualStrings("53200", geode.proto_util.mapError(err).code);
            }
        }
        // 700 hits of 16 bytes at least.
        try testing.expect(bytes > 700 * 16 and refused > 0);
    }
    _ = try program(&s, "DROP INDEX docs");
}
