// Audit 2026-12-22, QR-3 round 2: undoing a transaction another session
// changed the same data after, in process through the real gRPC handlers on a
// persisted store. No mocks: a full disk is the kernel's own ENOSPC (the undo
// log's file replaced with /dev/full), a failed undo is the undo log's own
// test seam.
//
//   C1: A deletes a relationship, B deletes one of its nodes, A rolls back:
//     the graph was taken out of service until a restart, which could not
//     restore the relationship either. The same for every kind of change: a
//     ROLLBACK (or a restart) never writes over what another session has
//     committed since, and reports success when nothing is left to undo.
//     Since round 3 B's change is refused until A ends (40001,
//     `test_audit_txn_claims.zig`); only the undo at a restart can still meet
//     such a history, in a log an earlier version wrote.
//   I1: a transaction whose undo was incomplete was recorded as rolled back.
//   I2: undoing a DELETE wrote the undo log, so a full disk made the rollback
//     incomplete and took the graph out of service.
//   I3: one failed statement refused the writes of every graph.
//   I4: the refusal has an error name of its own, and a retry can succeed.
//
// CANARY: REQ=REQ-AUDIT-QR3-UNDO-CONFLICTS; FEATURE="TransactionManagement"; ASPECT=UndoAfterOtherSession; STATUS=TESTED; TEST=tests/test_audit_txn_undo_conflicts.zig; OWNER=storage; UPDATED=2026-12-22

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const fx = @import("sonny738_r12_grpc_fixture.zig");
const undo = @import("audit_txn_undo_fixture.zig");

const graph_store = geode.graph_store;
const statement_undo = geode.statement_undo;
const txn_undo_log = geode.txn_undo_log;
const UndoLog = undo.UndoLog;
const rows = undo.rows;
const expectRows = undo.expectRows;
const restart = undo.restart;

const Case = struct {
    name: []const u8,
    seed: []const []const u8,
    a: []const []const u8,
    b: []const []const u8,
    read: []const u8,
    /// B's change does not meet A's: it runs while A is open.
    apart: bool = false,
    /// A is undone, B's change stands.
    b_wins: []const u8,
    /// Neither changed anything.
    neither: []const u8,
    /// Recovery of an earlier version's log, in which B changed what A had
    /// created: `b_wins` there.
    b_wins_old: ?[]const u8 = null,
};

const cases = [_]Case{
    .{
        .name = "relationship deleted, then its node",
        .seed = &.{ "CREATE (:C {k: 1})", "CREATE (:C {k: 2})", "MATCH (a:C {k: 1}), (b:C {k: 2}) CREATE (a)-[:R {w: 1}]->(b)" },
        .a = &.{"MATCH (:C {k: 1})-[r:R]->(:C {k: 2}) DELETE r"},
        .b = &.{"MATCH (n:C {k: 2}) DETACH DELETE n"},
        .read = "MATCH (n:C) OPTIONAL MATCH (n)-[r:R]->() RETURN n.k, r.w ORDER BY n.k",
        .b_wins = "1|null",
        .neither = "1|1;2|null",
    },
    .{
        .name = "property set, set again",
        .seed = &.{"CREATE (:C {k: 1, x: 1})"},
        .a = &.{ "MATCH (n:C) SET n.x = 2", "MATCH (n:C) SET n.x = 3" },
        .b = &.{"MATCH (n:C) SET n.x = 4"},
        .read = "MATCH (n:C) RETURN n.x",
        .b_wins = "4",
        .neither = "1",
    },
    .{
        .name = "property set, set to the same value",
        .seed = &.{"CREATE (:C {k: 1, x: 1})"},
        .a = &.{"MATCH (n:C) SET n.x = 2"},
        .b = &.{"MATCH (n:C) SET n.x = 2"},
        .read = "MATCH (n:C) RETURN n.x",
        .b_wins = "2",
        .neither = "1",
    },
    .{
        .name = "property set, removed",
        .seed = &.{"CREATE (:C {k: 1, x: 1})"},
        .a = &.{"MATCH (n:C) SET n.x = 2"},
        .b = &.{"MATCH (n:C) REMOVE n.x"},
        .read = "MATCH (n:C) RETURN n.x",
        .b_wins = "null",
        .neither = "1",
    },
    .{
        .name = "property removed, set",
        .seed = &.{"CREATE (:C {k: 1, x: 1})"},
        .a = &.{"MATCH (n:C) REMOVE n.x"},
        .b = &.{"MATCH (n:C) SET n.x = 5"},
        .read = "MATCH (n:C) RETURN n.x",
        .b_wins = "5",
        .neither = "1",
    },
    .{
        .name = "property removed, removed again",
        .seed = &.{"CREATE (:C {k: 1, x: 1})"},
        .a = &.{"MATCH (n:C) REMOVE n.x"},
        .b = &.{"MATCH (n:C) REMOVE n.x"},
        .read = "MATCH (n:C) RETURN n.x",
        .b_wins = "null",
        .neither = "1",
        .b_wins_old = "1", // B changed nothing: its log has no entry
    },
    .{
        .name = "another property of the node",
        .apart = true,
        .seed = &.{"CREATE (:C {k: 1, x: 1, y: 1})"},
        .a = &.{"MATCH (n:C) SET n.x = 2"},
        .b = &.{"MATCH (n:C) SET n.y = 7"},
        .read = "MATCH (n:C) RETURN n.x, n.y",
        .b_wins = "1|7",
        .neither = "1|1",
    },
    .{
        .name = "node changed, then deleted",
        .seed = &.{"CREATE (:C {k: 1, x: 1})"},
        .a = &.{"MATCH (n:C) SET n.x = 2, n:T"},
        .b = &.{"MATCH (n:C) DELETE n"},
        .read = "MATCH (n:C) OPTIONAL MATCH (m:T) RETURN n.x, m.x",
        .b_wins = "",
        .neither = "1|null",
    },
    .{
        .name = "label added, removed",
        .seed = &.{"CREATE (:C {k: 1})"},
        .a = &.{"MATCH (n:C) SET n:T"},
        .b = &.{"MATCH (n:C) REMOVE n:T"},
        .read = "MATCH (n:T) RETURN count(n)",
        .b_wins = "0",
        .neither = "0",
    },
    .{
        .name = "label added, added again",
        .seed = &.{"CREATE (:C {k: 1})"},
        .a = &.{"MATCH (n:C) SET n:T"},
        .b = &.{"MATCH (n:C) SET n:T"},
        .read = "MATCH (n:T) RETURN count(n)",
        .b_wins = "1",
        .neither = "0",
        .b_wins_old = "0", // B changed nothing: its log has no entry
    },
    .{
        .name = "label removed, removed again",
        .seed = &.{"CREATE (:C:T {k: 1})"},
        .a = &.{"MATCH (n:C) REMOVE n:T"},
        .b = &.{"MATCH (n:C) REMOVE n:T"},
        .read = "MATCH (n:T) RETURN count(n)",
        .b_wins = "0",
        .neither = "1",
        .b_wins_old = "1", // B changed nothing: its log has no entry
    },
    .{
        .name = "label removed, added",
        .seed = &.{"CREATE (:C:T {k: 1})"},
        .a = &.{"MATCH (n:C) REMOVE n:T"},
        .b = &.{"MATCH (n:C) SET n:T"},
        .read = "MATCH (n:T) RETURN count(n)",
        .b_wins = "1",
        .neither = "1",
    },
    .{
        // In an old log B's relationship needs the node, which stays.
        .name = "node created, then linked to",
        .seed = &.{"CREATE (:C {k: 1})"},
        .a = &.{"CREATE (:N {x: 1})"},
        .b = &.{"MATCH (a:C {k: 1}), (n:N) CREATE (a)-[:R {w: 1}]->(n)"},
        .read = "MATCH (a:C) OPTIONAL MATCH (a)-[r:R]->(n:N) RETURN r.w, n.x",
        .b_wins = "null|null",
        .neither = "null|null",
        .b_wins_old = "1|1",
    },
    .{
        .name = "node created, then changed",
        .seed = &.{},
        .a = &.{"CREATE (:C {k: 1})"},
        .b = &.{"MATCH (n:C) SET n.y = 1"},
        .read = "MATCH (n:C) RETURN n.k, n.y",
        .b_wins = "",
        .neither = "",
        .b_wins_old = "1|1",
    },
    .{
        .name = "node created, then deleted",
        .seed = &.{},
        .a = &.{"CREATE (:C {k: 1})"},
        .b = &.{"MATCH (n:C) DELETE n"},
        .read = "MATCH (n:C) RETURN count(n)",
        .b_wins = "0",
        .neither = "0",
    },
    .{
        // In an old log B's change to the relationship needs A's nodes too.
        .name = "path created, then its relationship changed",
        .seed = &.{},
        .a = &.{"CREATE (:C {k: 1})-[:R {w: 1}]->(:C {k: 2})"},
        .b = &.{"MATCH (:C)-[r:R]->(:C) SET r.v = 9"},
        .read = "MATCH (:C)-[r:R]->(:C) RETURN r.w, r.v",
        .b_wins = "",
        .neither = "",
        .b_wins_old = "1|9",
    },
    .{
        .name = "relationship property set, set again",
        .seed = &.{"CREATE (:C {k: 1})-[:R {w: 1}]->(:C {k: 2})"},
        .a = &.{"MATCH (:C)-[r:R]->(:C) SET r.w = 2"},
        .b = &.{"MATCH (:C)-[r:R]->(:C) SET r.w = 3"},
        .read = "MATCH (:C)-[r:R]->(:C) RETURN r.w",
        .b_wins = "3",
        .neither = "1",
    },
    .{
        .name = "relationship changed, then deleted",
        .seed = &.{"CREATE (:C {k: 1})-[:R {w: 1}]->(:C {k: 2})"},
        .a = &.{"MATCH (:C)-[r:R]->(:C) SET r.w = 2"},
        .b = &.{"MATCH (:C)-[r:R]->(:C) DELETE r"},
        .read = "MATCH (:C)-[r:R]->(:C) RETURN r.w",
        .b_wins = "",
        .neither = "1",
    },
    .{
        .name = "node deleted, then its neighbour",
        .seed = &.{"CREATE (:C {k: 1, x: 1})-[:R {w: 1}]->(:C {k: 2})"},
        .a = &.{"MATCH (n:C {k: 1}) DETACH DELETE n"},
        .b = &.{"MATCH (n:C {k: 2}) DETACH DELETE n"},
        .read = "MATCH (n:C) OPTIONAL MATCH (n)-[r:R]->() RETURN n.k, n.x, r.w ORDER BY n.k",
        .b_wins = "1|1|null",
        .neither = "1|1|1;2|null|null",
    },
};

fn trackedTxns() usize {
    return geode.undo_conflicts.live.openTxns();
}

const Order = enum {
    /// B is an auto-commit statement; A rolls back.
    auto_commit,
    /// B's transaction commits; A rolls back.
    b_commits,
    /// A rolls back while B's transaction is open; B commits.
    a_first_b_commits,
    /// A rolls back while B's transaction is open; B rolls back.
    a_first,
    /// B rolls back; A rolls back.
    b_first,
    /// B is an auto-commit statement; the server stops with A open.
    auto_commit_crash,
    b_commits_crash,
    /// A has rolled back; the server stops with B open.
    a_first_crash,
    /// The server stops with both open.
    both_crash,

    fn bWins(self: Order) bool {
        return switch (self) {
            .auto_commit, .b_commits, .a_first_b_commits, .auto_commit_crash, .b_commits_crash => true,
            else => false,
        };
    }
};

const Report = struct {
    bad: usize = 0,

    fn note(self: *Report, c: Case, order: Order, comptime fmt: []const u8, args: anytype) void {
        std.debug.print("{s}, {s}: " ++ fmt ++ "\n", .{ c.name, @tagName(order) } ++ args);
        self.bad += 1;
    }
};

test "C1: undoing a transaction never writes over another session's commit, and never quarantines" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var r: Report = .{};
    for (std.enums.values(Order)) |order| {
        var f: fx.Fixture = undefined;
        try f.init();
        defer f.deinit();
        const ga = f.ga();
        var a = try f.session("c1a");
        var b = try f.session("c1b");
        var log = try UndoLog.install(graph_store.getGlobalAdapter().?.data_dir);
        defer log.uninstall();

        for (cases, 0..) |c, i| {
            try fx.expectRuns(ga, a, "MATCH (n) DETACH DELETE n");
            for (c.seed) |q| try fx.expectRuns(ga, a, q);
            try fx.begin(ga, a);
            for (c.a) |q| try fx.expectRuns(ga, a, q);
            const b_txn = order != .auto_commit and order != .auto_commit_crash;
            if (b_txn) try fx.begin(ga, b);
            const answer = (try fx.outcome(ga, b, c.b[0])) orelse "ran";
            if (!std.mem.eql(u8, answer, if (c.apart) "ran" else "40001")) r.note(c, order, "B's change answered {s}", .{answer});

            const steps: []const u8 = switch (order) {
                .auto_commit => "a",
                .b_commits => "Ba",
                .a_first_b_commits => "aB",
                .a_first => "ab",
                .b_first => "ba",
                .auto_commit_crash, .both_crash => "!",
                .b_commits_crash => "B!",
                .a_first_crash => "a!",
            };
            for (steps) |s| switch (s) {
                'a' => if (!try fx.rollback(ga, a)) r.note(c, order, "A's ROLLBACK reported a failure", .{}),
                'b' => if (!try fx.rollback(ga, b)) r.note(c, order, "B's ROLLBACK reported a failure", .{}),
                // The refusal rolled B's transaction back.
                'B' => if (try fx.commit(ga, b) != c.apart) r.note(c, order, "B's COMMIT answered {}", .{!c.apart}),
                else => {
                    a = try restart(&f, &log, try std.fmt.allocPrint(ga, "c1a-{d}", .{i}));
                    b = try f.session(try std.fmt.allocPrint(ga, "c1b-{d}", .{i}));
                },
            };
            for ([_]bool{ false, true }) |again| {
                // A is over: what B was refused runs now.
                if (again) if (try fx.outcome(ga, b, c.b[0])) |refused| r.note(c, order, "B's change answered {s} again", .{refused});
                const want = if (again or c.apart and order.bWins()) c.b_wins else c.neither;
                const got = rows(ga, a, c.read) catch |err| {
                    r.note(c, order, "the read failed: {s}", .{@errorName(err)});
                    return error.GraphOutOfService;
                };
                if (!std.mem.eql(u8, got, want)) r.note(c, order, "got \"{s}\", want \"{s}\"", .{ got, want });
            }
            if (try fx.outcome(ga, a, "CREATE (:After {i: 1})")) |code| {
                r.note(c, order, "a later write answered {s}", .{code});
                return error.GraphOutOfService;
            }
            if (trackedTxns() != 0) r.note(c, order, "a claim is left", .{});
        }

        // What the rollbacks left is what is on disk.
        try fx.expectRuns(ga, a, "MATCH (n) DETACH DELETE n");
        a = try restart(&f, &log, "c1-end");
        try expectRows(ga, a, "MATCH (n) RETURN count(n)", "0");
    }
    try testing.expectEqual(@as(usize, 0), r.bad);
}

test "C1: a restart on an earlier version's log never writes over a later commit" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    var a = try f.session("old-a");
    var b = try f.session("old-b");
    var log = try UndoLog.install(graph_store.getGlobalAdapter().?.data_dir);
    defer log.uninstall();
    var bad: usize = 0;
    for ([_]bool{ true, false }) |commits| for (cases, 0..) |c, i| {
        try fx.expectRuns(ga, a, "MATCH (n) DETACH DELETE n");
        for (c.seed) |q| try fx.expectRuns(ga, a, q);
        {
            geode.undo_conflicts.test_overlaps = true;
            defer geode.undo_conflicts.test_overlaps = false;
            try fx.begin(ga, a);
            for (c.a) |q| try fx.expectRuns(ga, a, q);
            try fx.begin(ga, b);
            for (c.b) |q| try fx.expectRuns(ga, b, q);
            if (commits) try testing.expect(try fx.commit(ga, b));
        }
        const report = try undo.restartReport(&f, &log);
        a = try f.session(try std.fmt.allocPrint(ga, "old-a{}-{d}", .{ commits, i }));
        b = try f.session(try std.fmt.allocPrint(ga, "old-b{}-{d}", .{ commits, i }));
        const got = try rows(ga, a, c.read);
        const want = if (commits) c.b_wins_old orelse c.b_wins else c.neither;
        if (report.failed_entries == 0 and std.mem.eql(u8, got, want)) continue;
        std.debug.print("{s}, B {s}: {d} not undone, got \"{s}\", want \"{s}\"\n", .{ c.name, if (commits) "committed" else "open", report.failed_entries, got, want });
        bad += 1;
    };
    try testing.expectEqual(@as(usize, 0), bad);
}

test "C1: savepoints, three sessions, and a restart" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    var a = try f.session("sa");
    const b = try f.session("sb");
    var c = try f.session("sc");
    var log = try UndoLog.install(graph_store.getGlobalAdapter().?.data_dir);
    defer log.uninstall();
    const read = "MATCH (n:S) RETURN n.x, n.y, n.z";
    try fx.expectRuns(ga, a, "CREATE (:S {x: 1, y: 1, z: 1})");

    // Three transactions change one node, each a property of its own.
    try fx.begin(ga, a);
    try fx.expectRuns(ga, a, "MATCH (n:S) SET n.x = 2");
    try fx.begin(ga, b);
    try fx.expectRuns(ga, b, "MATCH (n:S) SET n.y = 2");
    try undo.savepoint(&f, b, "sp");
    try fx.expectRuns(ga, b, "MATCH (n:S) SET n.z = 2");
    try undo.rollbackTo(&f, b, "sp");
    try expectRows(ga, b, read, "2|2|1");
    // B took z back, and holds it until it ends.
    _ = try fx.expectRefused(ga, c, "MATCH (n:S) SET n.z = 3", "40001");
    try testing.expect(try fx.rollback(ga, a));
    try fx.expectRuns(ga, c, "MATCH (n:S) SET n.x = 9");
    try expectRows(ga, c, read, "9|2|1");
    a = try restart(&f, &log, "sa2");
    c = try f.session("sc2");
    try expectRows(ga, a, read, "9|1|1");
    try fx.expectRuns(ga, c, "MATCH (n:S) SET n.y = 3, n.z = 3");
}

test "I2: a rollback of a DELETE needs no undo log write, and its replay is repeatable" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    var s = try f.session("i2");
    var log = try UndoLog.install(graph_store.getGlobalAdapter().?.data_dir);
    defer log.uninstall();
    const read = "MATCH (n:I2) OPTIONAL MATCH (n:T)-[r:R]->() RETURN n.k, n.x, r.w ORDER BY n.k";
    const whole = "1|1|5;2|null|null";
    try fx.expectRuns(ga, s, "CREATE (:I2:T {k: 1, x: 1})-[:R {w: 5}]->(:I2 {k: 2})");

    // The disk is full: the rollback is complete, writes wait for its record,
    // and the graph is back in service, without a restart, once there is room.
    try fx.begin(ga, s);
    try fx.expectRuns(ga, s, "MATCH (n:I2 {k: 1}) DETACH DELETE n");
    try log.breakWrites();
    const complete = try fx.rollback(ga, s);
    const blocked = try fx.outcome(ga, s, "CREATE (:I2 {k: 3})");
    log.repairWrites();
    const later = try fx.outcome(ga, s, "CREATE (:I2b {k: 3})");
    try testing.expect(complete);
    try testing.expectEqualStrings("40000", blocked orelse "ran");
    try testing.expectEqualStrings("ran", later orelse "ran");
    try expectRows(ga, s, read, whole);
    s = try restart(&f, &log, "i2b");
    try expectRows(ga, s, read, whole);
    try expectRows(ga, s, "MATCH (n:I2b) RETURN count(n)", "1");

    // A crash in the middle of the replay: the node is there again, without
    // all its labels and properties, or its relationship without its own.
    for (0..3) |stage| {
        try fx.begin(ga, s);
        try fx.expectRuns(ga, s, "MATCH (n:I2 {k: 1}) DETACH DELETE n");
        {
            const lock = graph_store.acquireGraphWriteLock("default");
            defer graph_store.releaseGraphLock(lock);
            statement_undo.suspendCapture();
            defer statement_undo.resumeCapture();
            const del = undo.deletedNode() orelse return error.NoDeleteEntry;
            try f.st.createNodeWithReservedIdGraphAndTenant(del.node_id, &.{"I2"}, "default", graph_store.DEFAULT_TENANT_ID);
            if (stage > 0) {
                const e = undo.deletedEdge() orelse return error.NoDeleteEntry;
                try f.st.restoreDeletedEdge(e.edge_id, e.from_id, e.to_id, e.label, "default", if (stage == 2) "other" else graph_store.DEFAULT_TENANT_ID);
            }
        }
        s = try restart(&f, &log, try std.fmt.allocPrint(ga, "i2-{d}", .{stage}));
        try expectRows(ga, s, read, whole);
    }
}

test "I1: a transaction whose undo was incomplete is never recorded as over" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_]bool{ false, true }) |commits| {
        var f: fx.Fixture = undefined;
        try f.init();
        defer f.deinit();
        const ga = f.ga();
        var s = try f.session("i1");
        var log = try UndoLog.install(graph_store.getGlobalAdapter().?.data_dir);
        defer log.uninstall();
        try fx.expectRuns(ga, s, "CREATE (:I1 {x: 1, y: 1})");

        try fx.begin(ga, s);
        try fx.expectRuns(ga, s, "MATCH (n:I1) SET n.y = 2");
        try undo.savepoint(&f, s, "sp");
        try fx.expectRuns(ga, s, "MATCH (n:I1) SET n.x = 2");
        statement_undo.test_fail_undo_entries.store(1, .release);
        const undone = if (undo.rollbackTo(&f, s, "sp")) |_| true else |_| false;
        statement_undo.test_fail_undo_entries.store(0, .release);
        try testing.expect(!undone);
        // It logs one more entry before it is refused.
        _ = try fx.outcome(ga, s, "MATCH (n:I1) SET n.x = 3");
        if (commits) {
            try testing.expect(!try fx.commit(ga, s));
        } else {
            try testing.expect(!try fx.rollback(ga, s));
        }
        s = try restart(&f, &log, "i1b");
        try expectRows(ga, s, "MATCH (n:I1) RETURN n.x, n.y", "1|1");
        try fx.expectRuns(ga, s, "MATCH (n:I1) SET n.x = 5");
    }
}

test "I3: a statement whose undo is incomplete stops its own graph only" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_]bool{ true, false }) |in_txn| {
        var f: fx.Fixture = undefined;
        try f.init();
        defer f.deinit();
        const ga = f.ga();
        var s = try f.session("i3");
        const g1 = try f.session("i3g1");
        try fx.expectRuns(ga, g1, "USE GRAPH g1");
        var log = try UndoLog.install(graph_store.getGlobalAdapter().?.data_dir);
        defer log.uninstall();
        const cap = &geode.graph_storage_adapter.auto_shard_write_cap;
        const cap_was = cap.swap(4, .monotonic);
        defer cap.store(cap_was, .monotonic);
        for (0..40) |i| try fx.expectRuns(ga, s, try std.fmt.allocPrint(ga, "CREATE (:I3 {{i: {d}, x: 1}})", .{i}));

        if (in_txn) try fx.begin(ga, s);
        statement_undo.test_fail_undo_entries.store(1, .release);
        geode.eval.test_force_limit_error = error.ExpressionTooDeep;
        const code = try fx.outcome(ga, s, "MATCH (n:I3) SET n.x = 2, n.y = 2 RETURN CASE WHEN n.i = 39 THEN ('" ++ geode.eval.test_force_limit_marker ++ "' = 'x') ELSE true END AS e");
        geode.eval.test_force_limit_error = null;
        statement_undo.test_fail_undo_entries.store(0, .release);
        try testing.expectEqualStrings("40003", code orelse "ran");
        if (in_txn) _ = try fx.rollback(ga, s);

        try testing.expectEqualStrings("58000", (try fx.outcome(ga, s, "CREATE (:I3 {i: 99})")) orelse "ran");
        try testing.expectEqualStrings("ran", (try fx.outcome(ga, g1, "CREATE (:Other {x: 1})")) orelse "ran");
        s = try restart(&f, &log, "i3b");
        try expectRows(ga, s, "MATCH (n:I3) WHERE n.x <> 1 OR n.y IS NOT NULL RETURN count(n)", "0");
        try expectRows(ga, s, "USE GRAPH g1; MATCH (n:Other) RETURN count(n)", "1");
    }
}

test "I4: a replicated apply is refused by name and succeeds when it is run again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    const s = try f.session("i4");
    var log = try UndoLog.install(graph_store.getGlobalAdapter().?.data_dir);
    defer log.uninstall();
    try fx.expectRuns(ga, s, "CREATE (:I4 {x: 1})");
    try fx.begin(ga, s);
    try fx.expectRuns(ga, s, "MATCH (n:I4) SET n.x = 2");
    try log.breakWrites();
    _ = try fx.rollback(ga, s);

    // As `applyGraphMutation` writes: the graph's apply hold, no transaction
    // and no statement on the thread.
    const ad = graph_store.getGlobalAdapter().?;
    try testing.expect(!txn_undo_log.threadInTxn() and !statement_undo.suspended());
    const mg = try ad.beginReplicatedApply("default");
    defer ad.endReplicatedApply(mg);
    graph_store.GraphStore.enterReplicatedApply();
    defer graph_store.GraphStore.leaveReplicatedApply();
    const id = f.st.reserveNodeId();
    try testing.expectError(error.RollbackNotRecorded, f.st.createNodeWithReservedIdGraphAndTenant(id, &.{"I4"}, "default", graph_store.DEFAULT_TENANT_ID));
    log.repairWrites();
    try f.st.createNodeWithReservedIdGraphAndTenant(id, &.{"I4"}, "default", graph_store.DEFAULT_TENANT_ID);
}
