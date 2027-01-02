// Audit 2026-12-22, QR-3 round 3: first writer wins. A change that overlaps
// another open transaction's is refused with 40001, so undoing a transaction,
// live or at a restart, never meets another session's change. In process
// through the real gRPC handlers on a persisted store, no mocks.
//
// Before, the second writer went on and the undo of the first worked around
// it, which lost committed nodes at a restart, left relationships without an
// end node, kept half of a node that was never committed, broke UNIQUE and
// IS NOT NULL constraints and kept uncommitted values.
//
// CANARY: REQ=REQ-AUDIT-QR3-WRITE-CLAIMS; FEATURE="TransactionManagement"; ASPECT=FirstWriterWins; STATUS=TESTED; TEST=tests/test_audit_txn_claims.zig; OWNER=storage; UPDATED=2026-12-22

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const grpc = @import("grpc_impl").impl;
const fx = @import("sonny738_r12_grpc_fixture.zig");
const undo = @import("audit_txn_undo_fixture.zig");
const model = @import("audit_txn_model.zig");

const graph_store = geode.graph_store;
const statement_undo = geode.statement_undo;
const txn_undo_log = geode.txn_undo_log;
const UndoEntry = txn_undo_log.UndoEntry;
const UndoLog = undo.UndoLog;
const expectRows = undo.expectRows;

const Script = struct {
    name: []const u8,
    /// `a query` runs in session a; `a! query` is refused with 40001, `a23505
    /// query` with that code. BEGIN, COMMIT, ROLLBACK, SAVEPOINT and ROLLBACK
    /// TO are the session's; KILL stops the server with what is open.
    steps: []const []const u8,
    read: []const u8,
    want: []const u8,
};

const unique_u = "a CREATE CONSTRAINT claims_u FOR (n:U) REQUIRE n.k IS UNIQUE";
const entities = "MATCH (n) OPTIONAL MATCH (n)-[r]->() RETURN count(n), count(r)";

const scripts = [_]Script{
    .{
        .name = "C1: a node linked to, unlinked, and lost",
        .steps = &.{ "a CREATE (:M {k: 1})", "a BEGIN", "a CREATE (:N {k: 1})", "b! MATCH (n:N), (m:M) CREATE (n)-[:R]->(m)", "a MATCH (:N)-[r:R]->(:M) DELETE r", "KILL" },
        .read = entities,
        .want = "1|0",
    },
    .{
        .name = "C1: a node linked to, deleted, and lost",
        .steps = &.{ "a CREATE (:M {k: 1})", "a BEGIN", "a CREATE (:N {k: 1})", "b! MATCH (n:N), (m:M) CREATE (n)-[:R]->(m)", "a MATCH (n:N) DETACH DELETE n", "KILL" },
        .read = entities,
        .want = "1|0",
    },
    .{
        .name = "I1: a created node two others used, creator first",
        .steps = &.{ "a CREATE (:M {k: 1})", "a BEGIN", "a CREATE (:N {k: 1})", "b BEGIN", "b! MATCH (n:N), (m:M) CREATE (n)-[:R]->(m)", "c MATCH (:N)-[r:R]->(:M) DELETE r", "a ROLLBACK", "b ROLLBACK" },
        .read = "MATCH (n:N) RETURN count(n)",
        .want = "0",
    },
    .{
        .name = "I1: a created node two others used, creator last",
        .steps = &.{ "a CREATE (:M {k: 1})", "a BEGIN", "a CREATE (:N {k: 1})", "b BEGIN", "b! MATCH (n:N), (m:M) CREATE (n)-[:R]->(m)", "c MATCH (:N)-[r:R]->(:M) DELETE r", "b ROLLBACK", "a ROLLBACK" },
        .read = "MATCH (n:N) RETURN count(n)",
        .want = "0",
    },
    .{
        .name = "I2: a UNIQUE key given up by DELETE",
        .steps = &.{ unique_u, "a CREATE (:U {k: 1})", "a BEGIN", "a MATCH (n:U) DELETE n", "b! CREATE (:U {k: 1})", "a ROLLBACK", "b23505 CREATE (:U {k: 1})" },
        .read = "MATCH (n:U {k: 1}) RETURN count(n)",
        .want = "1",
    },
    .{
        .name = "I2: a UNIQUE key given up by SET",
        .steps = &.{ "a CREATE (:U {k: 1})", "a BEGIN", "a MATCH (n:U) SET n.k = 2", "b! CREATE (:U {k: 1})", "a ROLLBACK" },
        .read = "MATCH (n:U {k: 1}) RETURN count(n)",
        .want = "1",
    },
    .{
        .name = "I2: a UNIQUE key given up by REMOVE of the property, and a restart",
        .steps = &.{ "a CREATE (:U {k: 1})", "a BEGIN", "a MATCH (n:U) REMOVE n.k", "b! CREATE (:U {k: 1})", "KILL", "b23505 CREATE (:U {k: 1})" },
        .read = "MATCH (n:U {k: 1}) RETURN count(n)",
        .want = "1",
    },
    .{
        .name = "I2: a UNIQUE key given up by REMOVE of the label",
        .steps = &.{ "a CREATE (:U {k: 1})", "a BEGIN", "a MATCH (n:U) REMOVE n:U", "b! CREATE (:U {k: 1})", "b! MERGE (:U {k: 1})", "a ROLLBACK" },
        .read = "MATCH (n:U {k: 1}) RETURN count(n)",
        .want = "1",
    },
    .{
        .name = "I2: a UNIQUE key given up and taken back to a savepoint",
        .steps = &.{ "a CREATE (:U {k: 1})", "a BEGIN", "a SAVEPOINT sp", "a MATCH (n:U) DELETE n", "b! CREATE (:U {k: 1})", "a ROLLBACK TO sp", "a COMMIT" },
        .read = "MATCH (n:U {k: 1}) RETURN count(n)",
        .want = "1",
    },
    .{
        .name = "I2: a UNIQUE key given up for good can be taken after the COMMIT",
        .steps = &.{ "a CREATE (:U {k: 1})", "a BEGIN", "a MATCH (n:U) SET n.k = 2", "a CREATE (:U {k: 1})", "a COMMIT", "b MATCH (n:U {k: 2}) DELETE n", "b CREATE (:U {k: 2})" },
        .read = "MATCH (n:U) RETURN count(n)",
        .want = "2",
    },
    .{
        .name = "I2: another property of a node that took a key given up",
        .steps = &.{ "a CREATE (:U {k: 1})", "a CREATE (:U {k: 2})", "a BEGIN", "a MATCH (n:U {k: 1}) SET n.k = 3", "a MATCH (n:U {k: 2}) SET n.k = 1", "b MATCH (n:U {k: 1}) SET n.x = 5", "a ROLLBACK" },
        .read = "MATCH (n:U) RETURN n.k, n.x ORDER BY n.k",
        .want = "1|null;2|5",
    },
    .{
        .name = "I2: the key and the label of one node changed by two",
        .steps = &.{ "a CREATE (:U:P {k: 1})", "a CREATE (:U {k: 2})", "a BEGIN", "a MATCH (n:P) REMOVE n:U", "b! MATCH (n:P) SET n.k = 2", "a ROLLBACK" },
        .read = "MATCH (n:U) RETURN count(n)",
        .want = "2",
    },
    .{
        .name = "I2: the key of an uncommitted create may be free again",
        .steps = &.{ "a BEGIN", "a CREATE (:U {k: 5})", "b! CREATE (:U {k: 5})", "a ROLLBACK", "b CREATE (:U {k: 5})", "a23505 CREATE (:U {k: 5})" },
        .read = "MATCH (n:U {k: 5}) RETURN count(n)",
        .want = "1",
    },
    .{
        .name = "I2: CREATE CONSTRAINT while a duplicate is deleted",
        .steps = &.{ "a CREATE (:V {k: 1})", "a CREATE (:V {k: 1, x: 1})", "a BEGIN", "a MATCH (n:V {x: 1}) DELETE n", "b! CREATE CONSTRAINT claims_v FOR (n:V) REQUIRE n.k IS UNIQUE", "a ROLLBACK", "b23505 CREATE CONSTRAINT claims_v FOR (n:V) REQUIRE n.k IS UNIQUE" },
        .read = "MATCH (n:V) RETURN count(n)",
        .want = "2",
    },
    .{
        .name = "I2: CREATE CONSTRAINT IS NOT NULL while a value is set",
        .steps = &.{ "a CREATE (:X1 {x: 1})", "a BEGIN", "a MATCH (n:X1) SET n.k = 1", "b! CREATE CONSTRAINT claims_x1 FOR (n:X1) REQUIRE n.k IS NOT NULL", "a ROLLBACK" },
        .read = "MATCH (n:X1) RETURN n.k",
        .want = "null",
    },
    .{
        .name = "I3: a node of an IS NOT NULL label linked to",
        .steps = &.{ "a CREATE CONSTRAINT claims_w FOR (n:W) REQUIRE n.k IS NOT NULL", "a CREATE (:M {k: 1})", "a BEGIN", "a CREATE (:W {k: 1})", "b! MATCH (m:M), (n:W) CREATE (m)-[:R]->(n)", "a ROLLBACK" },
        .read = "MATCH (n:W) RETURN count(n)",
        .want = "0",
    },
    .{
        .name = "I4: a value overlaid to a savepoint, then a crash",
        .steps = &.{ "a CREATE (:S {x: 1})", "a BEGIN", "a MATCH (n:S) SET n.x = 2", "b BEGIN", "b SAVEPOINT sp", "b! MATCH (n:S) SET n.x = 3", "b ROLLBACK", "KILL" },
        .read = "MATCH (n:S) RETURN n.x",
        .want = "1",
    },
    .{
        .name = "a claim outlives ROLLBACK TO",
        .steps = &.{ "a CREATE (:S {x: 1})", "b BEGIN", "b SAVEPOINT sp", "b MATCH (n:S) SET n.x = 3", "b ROLLBACK TO sp", "c! MATCH (n:S) SET n.x = 4", "KILL" },
        .read = "MATCH (n:S) RETURN n.x",
        .want = "1",
    },
    .{
        .name = "a claim outlives ROLLBACK TO, and ends with its transaction",
        .steps = &.{ "a CREATE (:S {x: 1})", "b BEGIN", "b SAVEPOINT sp", "b MATCH (n:S) SET n.x = 3", "b ROLLBACK TO sp", "b COMMIT", "c MATCH (n:S) SET n.x = 4", "KILL" },
        .read = "MATCH (n:S) RETURN n.x",
        .want = "4",
    },
    .{
        .name = "a failed statement ends its transaction, and its claims",
        .steps = &.{ "a CREATE (:U {k: 1})", "a CREATE (:U {k: 2})", "b BEGIN", "b MATCH (n:U {k: 1}) SET n.x = 1", "b23505 MATCH (n:U {k: 2}) SET n.k = 1", "c MATCH (n:U {k: 2}) SET n.k = 4, n.x = 3", "b25P02 MATCH (n:U) SET n.x = 2", "KILL" },
        .read = "MATCH (n:U) RETURN n.k, n.x ORDER BY n.k",
        .want = "1|null;4|3",
    },
    .{
        .name = "a transaction never conflicts with itself",
        .steps = &.{ "a CREATE (:S {x: 1})-[:R {w: 1}]->(:S {x: 5})", "a BEGIN", "a MATCH (n:S {x: 1}) SET n.x = 2, n:T", "a MATCH (n:T) SET n.x = 3 REMOVE n:T", "a MATCH ()-[r:R]->() SET r.w = 2", "a MATCH ()-[r:R]->() DELETE r", "a CREATE (:N {x: 1})", "a MATCH (n:N), (s:S {x: 3}) CREATE (n)-[:R {w: 3}]->(s)", "a MERGE (n:N {x: 1}) SET n.x = 4", "a MATCH (n:S {x: 5}) DETACH DELETE n", "a COMMIT" },
        .read = "MATCH (n) OPTIONAL MATCH (n)-[r]->() RETURN n.x, r.w ORDER BY n.x",
        .want = "3|null;4|3",
    },
    .{
        .name = "two properties of a node, and a value derived from an uncommitted read",
        .steps = &.{ "a CREATE (:S {x: 1, y: 1})", "a BEGIN", "a MATCH (n:S) SET n.x = 2", "b MATCH (n:S) SET n.y = n.x", "a ROLLBACK" },
        .read = "MATCH (n:S) RETURN n.x, n.y",
        .want = "1|2",
    },
    .{
        .name = "an end of a deleted relationship",
        .steps = &.{ "a CREATE (:S {x: 1})-[:R {w: 1}]->(:S {x: 2})", "a BEGIN", "a MATCH ()-[r:R]->() DELETE r", "b MATCH (n:S {x: 1}) SET n.y = 1", "b! MATCH (n:S {x: 2}) DELETE n", "a ROLLBACK" },
        .read = "MATCH (n:S) OPTIONAL MATCH (n)-[r:R]->() RETURN n.x, n.y, r.w ORDER BY n.x",
        .want = "1|1|1;2|null|null",
    },
    .{
        .name = "DETACH DELETE takes a relationship another transaction changed",
        .steps = &.{ "a CREATE (:S {x: 1})-[:R {w: 1}]->(:S {x: 2})", "a BEGIN", "a MATCH ()-[r:R]->() SET r.w = 2", "b! MATCH (n:S {x: 2}) DETACH DELETE n", "a ROLLBACK" },
        .read = "MATCH (n:S) OPTIONAL MATCH (n)-[r:R]->() RETURN n.x, r.w ORDER BY n.x",
        .want = "1|1;2|null",
    },
    .{
        .name = "MERGE finds an uncommitted node",
        .steps = &.{ "a BEGIN", "a CREATE (:G {k: 1})", "b! MERGE (:G {k: 1})", "b! MERGE (n:G {k: 1}) ON MATCH SET n.x = 1", "a ROLLBACK", "b MERGE (:G {k: 1})" },
        .read = "MATCH (n:G) RETURN n.k, n.x",
        .want = "1|null",
    },
    .{
        .name = "MERGE finds a node by an uncommitted value",
        .steps = &.{ "a CREATE (:G {k: 1})", "a BEGIN", "a MATCH (n:G) SET n.k = 2", "b! MERGE (:G {k: 2})", "a ROLLBACK", "b MERGE (:G {k: 2})" },
        .read = "MATCH (n:G) RETURN n.k ORDER BY n.k",
        .want = "1;2",
    },
    .{
        .name = "MERGE finds an uncommitted relationship",
        .steps = &.{ "a CREATE (:P {k: 1})", "a CREATE (:P {k: 2})", "a BEGIN", "a MATCH (p:P {k: 1}), (q:P {k: 2}) CREATE (p)-[:L]->(q)", "b! MATCH (p:P {k: 1}), (q:P {k: 2}) MERGE (p)-[:L]->(q)", "a ROLLBACK", "b MATCH (p:P {k: 1}), (q:P {k: 2}) MERGE (p)-[:L]->(q)" },
        .read = entities,
        .want = "2|1",
    },
    .{
        .name = "a refused statement is undone whole, with its transaction",
        .steps = &.{ "a CREATE (:S {k: 1, x: 1})", "a CREATE (:S {k: 2, x: 1})", "a CREATE (:S {k: 3, x: 1})", "a BEGIN", "a MATCH (n:S {k: 2}) SET n.x = 2", "b BEGIN", "b CREATE (:K {q: 1})", "b! MATCH (n:S) SET n.x = 9, n.y = 9", "b25P02 MATCH (n:S {k: 1}) SET n.z = 1", "b ROLLBACK", "a ROLLBACK" },
        .read = "MATCH (n:S) OPTIONAL MATCH (m:K) RETURN n.k, n.x, n.y, n.z, m.q ORDER BY n.k",
        .want = "1|1|null|null|null;2|1|null|null|null;3|1|null|null|null",
    },
    .{
        .name = "a removal, which the store cannot report, is refused too",
        .steps = &.{ "a CREATE (:S {x: 1})-[:R {w: 1}]->(:S {x: 2})", "a BEGIN", "a MATCH (n:S {x: 1}) SET n.x = 5", "a MATCH ()-[r:R]->() SET r.w = 5", "b! MATCH (n:S {x: 5}) REMOVE n.x", "b! MATCH ()-[r:R]->() REMOVE r.w", "a COMMIT" },
        .read = "MATCH (n:S) OPTIONAL MATCH (n)-[r:R]->() RETURN n.x, r.w ORDER BY n.x",
        .want = "2|null;5|5",
    },
    keysApart("K1", "date('2024-01-01')", "date('2024-01-01')", "date('2025-06-06')"),
    keysApart("K2", "'" ++ long ++ "a'", "'" ++ long ++ "a'", "'" ++ long ++ "b'"),
    keysApart("K3", "[1, 2]", "[1, 2]", "[1, 3]"),
    keysApart("K4", "time('10:00:00+01:00')", "time('09:00:00+00:00')", "time('10:00:00+00:00')"),
    keysApart("K5", "1", "1.0", "2"),
};

const long = "x" ** 1500;

/// While a node of `label` gives up the UNIQUE key `was`, that key (`same`) is
/// taken and `other` is free.
fn keysApart(comptime label: []const u8, comptime was: []const u8, comptime same: []const u8, comptime other: []const u8) Script {
    return .{
        .name = "a UNIQUE key given up holds back that key only: " ++ label,
        .steps = &.{
            "a CREATE CONSTRAINT claims_" ++ label ++ " FOR (n:" ++ label ++ ") REQUIRE n.k IS UNIQUE",
            "a CREATE (:" ++ label ++ " {k: " ++ was ++ "})",
            "a BEGIN",
            "a MATCH (n:" ++ label ++ ") DELETE n",
            "b CREATE (:" ++ label ++ " {k: " ++ other ++ "})",
            "b! CREATE (:" ++ label ++ " {k: " ++ same ++ "})",
            "a ROLLBACK",
            "b23505 CREATE (:" ++ label ++ " {k: " ++ same ++ "})",
        },
        .read = "MATCH (n:" ++ label ++ ") RETURN count(n)",
        .want = "2",
    };
}

fn openTxns() usize {
    return geode.undo_conflicts.live.openTxns();
}

test "a change that overlaps an open transaction's is refused, and nothing else is" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    var s: [3][]const u8 = .{ try f.session("a"), try f.session("b"), try f.session("c") };
    var log = try UndoLog.install(graph_store.getGlobalAdapter().?.data_dir);
    defer log.uninstall();
    var bad: usize = 0;
    for (scripts, 0..) |sc, i| {
        const before = bad;
        var stuck = false;
        for (sc.steps) |step| {
            if (std.mem.eql(u8, step, "KILL")) {
                s[0] = undo.restart(&f, &log, try std.fmt.allocPrint(ga, "a{d}", .{i})) catch |err| {
                    std.debug.print("{s}: the restart failed: {s}\n", .{ sc.name, @errorName(err) });
                    bad += 1;
                    break;
                };
                for (s[1..], "bc") |*x, c| x.* = try f.session(try std.fmt.allocPrint(ga, "{c}{d}", .{ c, i }));
                continue;
            }
            const space = std.mem.indexOfScalar(u8, step, ' ').?;
            const who = s[step[0] - 'a'];
            const want: []const u8 = if (space == 1) "ran" else if (step[1] == '!') "40001" else step[1..space];
            const q = step[space + 1 ..];
            const got: []const u8 = if (std.mem.eql(u8, q, "BEGIN")) blk: {
                try fx.begin(ga, who);
                break :blk "ran";
            } else if (std.mem.eql(u8, q, "COMMIT"))
                if (try fx.commit(ga, who)) "ran" else "a failure"
            else if (std.mem.eql(u8, q, "ROLLBACK"))
                if (try fx.rollback(ga, who)) "ran" else "a failure"
            else if (std.mem.startsWith(u8, q, "SAVEPOINT ")) blk: {
                try undo.savepoint(&f, who, q["SAVEPOINT ".len..]);
                break :blk "ran";
            } else if (std.mem.startsWith(u8, q, "ROLLBACK TO ")) blk: {
                try undo.rollbackTo(&f, who, q["ROLLBACK TO ".len..]);
                break :blk "ran";
            } else (try fx.outcome(ga, who, q)) orelse "ran";
            if (!std.mem.eql(u8, got, want)) {
                std.debug.print("{s}: \"{s}\" answered {s}, want {s}\n", .{ sc.name, step, got, want });
                bad += 1;
            }
        }
        const rows = undo.rows(ga, s[0], sc.read) catch |err| @errorName(err);
        if (!std.mem.eql(u8, rows, sc.want)) {
            std.debug.print("{s}: got \"{s}\", want \"{s}\"\n", .{ sc.name, rows, sc.want });
            bad += 1;
        }
        if (openTxns() != 0) {
            std.debug.print("{s}: a claim is left\n", .{sc.name});
            bad += 1;
        }
        if (try fx.outcome(ga, s[0], "MATCH (n) DETACH DELETE n")) |code| {
            std.debug.print("{s}: the graph cannot be emptied: {s}\n", .{ sc.name, code });
            bad += 1;
            stuck = true;
        }
        if (bad != before) std.debug.print("\n", .{});
        if (stuck) break;
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

// CANARY: REQ=REQ-AUDIT-QR3-CONSTRAINT-SAVEPOINT; FEATURE="ConstraintEnforcement"; ASPECT=CreateConstraintOverSavepointChanges; STATUS=TESTED; TEST=tests/test_audit_txn_claims.zig; OWNER=storage; UPDATED=2026-12-22
test "CREATE CONSTRAINT is refused over what a ROLLBACK TO gives back to a transaction's own node" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const Rule = struct { require: []const u8, nodes: []const []const u8, changes: []const []const u8, broken: []const u8 };
    // `$` is the label. Each change makes the data fit the constraint; undone,
    // it does not.
    const twice = [_][]const u8{ "CREATE (:$ {k: 1})", "CREATE (:$ {k: 1, y: 1})" };
    const apart = [_][]const u8{ "MATCH (n:$ {y: 1}) SET n.k = 2", "MATCH (n:$ {y: 1}) SET n = {k: 2, y: 1}", "MATCH (n:$ {y: 1}) REMOVE n:$", "MATCH (n:$ {y: 1}) DELETE n" };
    const rules = [_]Rule{
        .{ .require = "n.k IS UNIQUE", .nodes = &twice, .changes = &(apart ++ .{"MATCH (n:$ {y: 1}) REMOVE n.k"}), .broken = "MATCH (n:$ {k: 1}) RETURN count(n)" },
        .{ .require = "(n.k) IS NODE KEY", .nodes = &twice, .changes = &apart, .broken = "MATCH (n:$ {k: 1}) RETURN count(n)" },
        .{ .require = "n.k IS NOT NULL", .nodes = &.{ "CREATE (:$ {k: 1})", "CREATE (:$ {y: 1})" }, .changes = &apart, .broken = "MATCH (n:$) WHERE n.k IS NULL OR n.k = 1 RETURN count(n)" },
    };
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    const a = try f.session("a");
    const b = try f.session("b");
    var bad: usize = 0;
    var n: usize = 0;
    const When = enum { before_savepoint, created_after, after, nested };
    for (rules) |rule| for (rule.changes) |change| for ([_][]const u8{ a, b }) |who| for (std.enums.values(When)) |when| {
        n += 1;
        const label = try std.fmt.allocPrint(ga, "R{d}", .{n});
        const with = struct {
            fn text(x: std.mem.Allocator, q: []const u8, l: []const u8) ![]const u8 {
                return std.mem.replaceOwned(u8, x, q, "$", l);
            }
        }.text;
        try fx.begin(ga, a);
        if (when == .created_after) try undo.savepoint(&f, a, "s");
        for (rule.nodes) |q| try fx.expectRuns(ga, a, try with(ga, q, label));
        if (when == .after or when == .nested) try undo.savepoint(&f, a, "s");
        try fx.expectRuns(ga, a, try with(ga, change, label));
        if (when == .before_savepoint) try undo.savepoint(&f, a, "s");
        if (when == .nested) try undo.savepoint(&f, a, "s2");
        const want: ?[]const u8 = switch (when) {
            .before_savepoint, .created_after => null,
            .after, .nested => if (who.ptr == a.ptr) "25001" else "40001",
        };
        const got = try fx.outcome(ga, who, try std.fmt.allocPrint(ga, "CREATE CONSTRAINT cr{d} FOR (n:{s}) REQUIRE {s}", .{ n, label, rule.require }));
        var ok = if (want) |w| got != null and std.mem.eql(u8, got.?, w) else got == null;
        if (got != null and who.ptr == a.ptr) {
            _ = try fx.rollback(ga, a);
        } else {
            try undo.rollbackTo(&f, a, "s");
            if (!try fx.commit(ga, a)) ok = false;
        }
        const broken = try undo.rows(ga, b, try with(ga, rule.broken, label));
        if (got == null and std.mem.eql(u8, broken, "2")) ok = false;
        if (!ok) {
            std.debug.print("{s}; {s}; {s}, by {s}: answered {s}, want {s}; rows that break it: {s}\n", .{ rule.require, change, @tagName(when), if (who.ptr == a.ptr) "itself" else "another", got orelse "ran", want orelse "ran", broken });
            bad += 1;
        }
    };
    try testing.expectEqual(@as(usize, 0), openTxns());
    try testing.expectEqual(@as(usize, 0), bad);
}

test "a transaction past its claim limit is refused, and changes nothing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (!@hasDecl(geode.undo_conflicts, "max_claims")) return error.NoClaims;
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    const a = try f.session("a");
    const b = try f.session("b");
    for (0..8) |i| try fx.expectRuns(ga, a, try std.fmt.allocPrint(ga, "CREATE (:L {{k: {d}, x: 1}})", .{i}));
    const was = geode.undo_conflicts.max_claims;
    defer geode.undo_conflicts.max_claims = was;
    geode.undo_conflicts.max_claims = 6;
    try fx.begin(ga, a);
    try fx.expectRuns(ga, a, "MATCH (n:L) WHERE n.k < 3 SET n.x = 2");
    for (0..3) |i| _ = try fx.expectRefused(ga, b, try std.fmt.allocPrint(ga, "MATCH (n:L {{k: {d}}}) SET n.x = 3", .{i}), "40001");
    const err = try fx.expectRefused(ga, a, "MATCH (n:L) WHERE n.k >= 3 SET n.x = 2", "53200");
    try testing.expect(std.mem.startsWith(u8, err.message, "TransactionTooLarge:"));
    try testing.expect(try fx.rollback(ga, a));
    try expectRows(ga, b, "MATCH (n:L) RETURN sum(n.x)", "8");
    try fx.expectRuns(ga, b, "MATCH (n:L) SET n.x = 3");
}

// CANARY: REQ=REQ-AUDIT-QR3-CLAIM-CAP; FEATURE="TransactionManagement"; ASPECT=GlobalClaimLimit; STATUS=TESTED; TEST=tests/test_audit_txn_claims.zig; OWNER=storage; UPDATED=2026-12-22
test "the open transactions together have a claim limit: 53200, and the statement's transaction is rolled back" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    const a = try f.session("a");
    const b = try f.session("b");
    for (0..8) |i| try fx.expectRuns(ga, a, try std.fmt.allocPrint(ga, "CREATE (:L {{k: {d}, x: 1}})", .{i}));
    const was = geode.undo_conflicts.max_open_claims;
    defer geode.undo_conflicts.max_open_claims = was;
    geode.undo_conflicts.max_open_claims = 8;
    const others = Limits.set(0, 8);
    defer others.restore();
    try fx.begin(ga, a);
    try fx.expectRuns(ga, a, "MATCH (n:L) WHERE n.k < 3 SET n.x = 2");
    try fx.begin(ga, b);
    try fx.expectRuns(ga, b, "MATCH (n:L {k: 3}) SET n.x = 3");
    // Two too many: not one of them is changed, nor k 3 any more.
    _ = try fx.expectRefused(ga, b, "MATCH (n:L) WHERE n.k > 3 REMOVE n.x", "53200");
    _ = try fx.expectRefused(ga, b, "MATCH (n:L {k: 3}) SET n.x = 3", "25P02");
    try testing.expect(try fx.rollback(ga, b));
    try testing.expectEqual(@as(usize, 1), openTxns());
    // An auto-commit statement claims nothing; the other transaction goes on.
    try fx.expectRuns(ga, b, "MATCH (n:L) WHERE n.k > 3 SET n.x = 1");
    try fx.expectRuns(ga, a, "MATCH (n:L {k: 3}) SET n.x = 2");
    _ = try fx.expectRefused(ga, a, "CREATE (:L {k: 9, x: 1})", "53200");
    try testing.expect(try fx.rollback(ga, a));
    try expectRows(ga, b, "MATCH (n:L) RETURN count(n), sum(n.x)", "8|8");
    // Nothing is held any more.
    try fx.begin(ga, b);
    try fx.expectRuns(ga, b, "MATCH (n:L) WHERE n.k < 4 SET n.x = 2");
    try testing.expect(try fx.commit(ga, b));
}

/// The floor of each transaction and the limit of each user.
const Limits = struct {
    floor: usize = 0,
    user: usize = 0,

    const exist = @hasDecl(geode.undo_conflicts, "min_claims");

    fn set(floor: usize, user: usize) Limits {
        if (!exist) return .{};
        defer geode.undo_conflicts.min_claims = floor;
        defer geode.undo_conflicts.max_user_claims = user;
        return .{ .floor = geode.undo_conflicts.min_claims, .user = geode.undo_conflicts.max_user_claims };
    }

    fn restore(self: Limits) void {
        if (exist) _ = set(self.floor, self.user);
    }
};

// CANARY: REQ=REQ-AUDIT-QR3-CLAIM-SHARES; FEATURE="TransactionManagement"; ASPECT=PerUserLimitAndFloor; STATUS=TESTED; TEST=tests/test_audit_txn_claims.zig; OWNER=storage; UPDATED=2026-12-23
test "one user's open transactions leave room for the others', and every transaction may change a little" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const live = &geode.undo_conflicts.live;
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    const was = geode.undo_conflicts.max_open_claims;
    defer geode.undo_conflicts.max_open_claims = was;
    geode.undo_conflicts.max_open_claims = 16;
    const others = Limits.set(2, 8);
    defer others.restore();
    const auto = try f.session("auto");
    for (0..40) |i| try fx.expectRuns(ga, auto, try std.fmt.allocPrint(ga, "CREATE (:L {{k: {d}, x: 1}})", .{i}));

    // Each SET claims two.
    const T = struct {
        next: usize = 0,

        fn sets(self: *@This(), x: std.mem.Allocator, n: usize) ![]const u8 {
            defer self.next += n;
            return std.fmt.allocPrint(x, "MATCH (n:L) WHERE n.k >= {d} AND n.k < {d} SET n.x = 2", .{ self.next, self.next + n });
        }
    };
    var t: T = .{};

    // The user a, in sessions of its own, takes what it can get.
    var a: [4][]const u8 = undefined;
    var refused: usize = 0;
    for (&a) |*s| {
        s.* = try f.session("a");
        try fx.expectRuns(ga, s.*, "START TRANSACTION");
        if (try fx.outcome(ga, s.*, try t.sets(ga, 4))) |code| {
            try testing.expectEqualStrings("53200", code);
            try testing.expect(try fx.rollback(ga, s.*));
            refused += 1;
        }
    }
    // Another's transactions go on.
    const b = try f.session("b");
    try fx.begin(ga, b);
    try fx.expectRuns(ga, b, try t.sets(ga, 3));
    try testing.expectEqual(@as(usize, 3), refused);
    try testing.expectEqual(@as(usize, 14), live.count);

    // The floor, for a too: one SET, again and again, and no second one.
    try fx.begin(ga, a[1]);
    const little = try t.sets(ga, 1);
    for (0..3) |_| try fx.expectRuns(ga, a[1], little);
    const too_much = try fx.expectRefused(ga, a[1], try t.sets(ga, 1), "53200");
    try testing.expect(std.mem.startsWith(u8, too_much.message, "UserTransactionsTooLarge:"));
    try testing.expect(try fx.rollback(ga, a[1]));
    try fx.begin(ga, a[1]);
    try fx.expectRuns(ga, a[1], little);

    // Past their floors a holds 6, b 4 and c 6: the server's limit.
    const c = try f.session("c");
    try fx.begin(ga, c);
    try fx.expectRuns(ga, c, try t.sets(ga, 4));
    try testing.expect(geode.user_management.isAuthEnabled() == false);
    const d = try f.session("d");
    try fx.begin(ga, d);
    const full = try fx.expectRefused(ga, d, try t.sets(ga, 2), "53200");
    try testing.expect(std.mem.startsWith(u8, full.message, "OpenTransactionsTooLarge:"));
    try testing.expect(try fx.rollback(ga, d));
    try fx.begin(ga, d);
    try fx.expectRuns(ga, d, try t.sets(ga, 1));
    try testing.expectEqual(@as(usize, 26), live.count);
    // An auto-commit statement claims nothing.
    try fx.expectRuns(ga, auto, try t.sets(ga, 6));

    // Every end gives back what was held: COMMIT, ROLLBACK, a lost
    // connection's, a closed session's and a dropped user's.
    try testing.expect(try fx.commit(ga, a[0]));
    try testing.expectEqual(@as(usize, 18), live.count);
    try testing.expect(try fx.rollback(ga, b));
    try testing.expectEqual(@as(usize, 12), live.count);
    try f.sessions.getEntry(c).?.state.tearDownForStreamClose(graph_store.getGlobalStore(testing.allocator));
    try testing.expectEqual(@as(usize, 4), live.count);
    f.sessions.config.idle_in_transaction_timeout_ms = 1;
    fx.sleepMs(5);
    try testing.expectEqual(@as(usize, 2), f.sessions.reap(grpc.monoMillis()));
    try testing.expectEqual(@as(usize, 0), live.count);
    f.sessions.config.idle_in_transaction_timeout_ms = 0;

    const users = geode.user_management;
    defer users.deinitUserStore();
    try users.createUser(testing.allocator, "leaver", "Leaver Test Passphrase 1", "", .ReadWrite, false);
    users.setAuthEnabled(true);
    defer users.setAuthEnabled(false);
    const gone = try f.sessions.createSession("leaver", "", .ReadWrite, null, null, false, (try users.currentAuthVersion("leaver")).?);
    try fx.begin(ga, gone);
    try fx.expectRuns(ga, gone, try t.sets(ga, 3));
    try testing.expectEqual(@as(usize, 6), live.count);
    try users.deleteUser("leaver");
    _ = f.sessions.reap(grpc.monoMillis());
    try testing.expectEqual(@as(usize, 0), live.count);
    try testing.expectEqual(@as(usize, 0), openTxns());
    if (Limits.exist) {
        try testing.expectEqual(@as(usize, 0), live.shared);
        try testing.expectEqual(@as(usize, 0), live.users.count());
    }
}

test "a transaction's claims are released in chunks, and hold until then" {
    const Claims = geode.undo_conflicts.Claims;
    var c: Claims = .{ .allocator = testing.allocator };
    const n = geode.undo_conflicts.release_chunk * 2 + 1;
    for (0..n) |i| try c.claim(1, "g", .{ .create_node = i + 1 });
    try c.claim(2, "g", .{ .node_property = .{ .id = n + 1, .key = "x" } });
    var free: usize = 0;
    for ([_]bool{ true, true, false }) |more| {
        try testing.expect(c.othersIn(2, "g"));
        try testing.expectEqual(more, c.releaseSome(1));
        const before = free;
        free = 0;
        for (0..n) |i| if (c.check(0, .{ .delete_node = i + 1 })) |_| {
            free += 1;
        } else |_| {};
        try testing.expect(free > before and free - before <= geode.undo_conflicts.release_chunk);
    }
    try testing.expectEqual(n, free);
    try testing.expect(!c.othersIn(2, "g"));
    try testing.expectEqual(@as(usize, 1), c.openTxns());
    try testing.expectError(error.TransactionConflict, c.check(0, .{ .delete_node = n + 1 }));
    c.end(2);
    try testing.expectEqual(@as(usize, 0), c.openTxns());
}

test "a transaction's graphs are named with the claims' mutex free" {
    const Claims = geode.undo_conflicts.Claims;
    const Seen = struct {
        claims: *Claims,
        names: usize = 0,
        locked: usize = 0,

        fn add(self: *@This(), name: []const u8) void {
            if (name.len == 2) self.names += 1;
            if (self.claims.mutex.tryLock()) self.claims.mutex.unlock(std.Io.Threaded.global_single_threaded.io()) else self.locked += 1;
        }
    };
    var c: Claims = .{ .allocator = testing.allocator };
    defer c.clear();
    for ([_][]const u8{ "g1", "g2" }, 1..) |g, id| try c.claim(1, g, .{ .create_node = id });
    var seen: Seen = .{ .claims = &c };
    try c.forGraphs(1, &seen, Seen.add);
    try testing.expectEqual(@as(usize, 2), seen.names);
    try testing.expectEqual(@as(usize, 0), seen.locked);
}

// CANARY: REQ=REQ-AUDIT-QR3-KEY-HASH; FEATURE="ConstraintEnforcement"; ASPECT=EqualValuesHashAlike; STATUS=TESTED; TEST=tests/test_audit_txn_claims.zig; OWNER=engine; UPDATED=2026-12-22
test "equal property values hash alike, and different ones of a type do not all" {
    return @import("audit_value_hash.zig").run();
}

// ---------------------------------------------------------------------------
// Recovery
// ---------------------------------------------------------------------------

/// A log as the version before claims could leave it, where a committed change
/// follows a lost transaction's change of the same data.
const OldLog = struct {
    f: *fx.Fixture,
    log: *UndoLog,

    /// `t` 1 is lost, any other commits.
    fn wrote(self: OldLog, t: u64, entries: []const UndoEntry) !void {
        try self.log.l.logEntries(900 + t, entries);
        if (t != 1) try self.log.l.markEnded(900 + t, .committed);
    }

    /// The records written from here on are an earlier version's.
    fn byEarlierVersion(self: OldLog) void {
        self.log.l.boot = 0x0123_4567_89ab_cdef;
    }

    fn node(self: OldLog, label: []const u8) u64 {
        return self.f.st.getNodesByLabel("default", label).?[0];
    }
};

fn setEntry(id: u64, key: []const u8, old: ?i64) UndoEntry {
    return .{ .SetNodeProperty = .{ .node_id = id, .key = key, .had_old_value = old != null, .old_value = .{ .key = key, .value_type = if (old != null) int_type else 0, .int_value = old orelse 0 } } };
}

/// `SerializedProperty.value_type` of an integer.
const int_type: u8 = 2;

test "a Raft apply is never refused by a claim, and never part of a statement" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    const s = try f.session("a");
    try fx.expectRuns(ga, s, "CREATE (:V {k: 1, x: 1})");
    try fx.begin(ga, s);
    try fx.expectRuns(ga, s, "MATCH (v:V) SET v.x = 2");
    const node = f.st.getNodesByLabel("default", "V").?[0];

    // A statement of another session is open on the thread that applies.
    statement_undo.begin(true);
    defer {
        _ = statement_undo.finishFailed(true);
        _ = geode.eval.takeDeferredLimitError(true);
    }
    try testing.expectError(error.TransactionConflict, f.st.setNodeProperty(node, "x", .{ .Int = 3 }));
    {
        graph_store.GraphStore.enterReplicatedApply();
        defer graph_store.GraphStore.leaveReplicatedApply();
        try f.st.setNodeProperty(node, "x", .{ .Int = 3 });
    }
    try testing.expectEqual(@as(usize, 1), geode.undo_conflicts.live.openTxns());
    try testing.expect(statement_undo.capturing());
}

test "recovery of a log written before claims never deletes a node that has relationships" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const dflt = graph_store.DEFAULT_TENANT_ID;
    // The lost transaction deleted the relationship, or its node too.
    for ([_]bool{ false, true }) |detached| {
        var f: fx.Fixture = undefined;
        try f.init();
        defer f.deinit();
        const ga = f.ga();
        var s = try f.session("old");
        var log = try UndoLog.install(graph_store.getGlobalAdapter().?.data_dir);
        defer log.uninstall();
        const old: OldLog = .{ .f = &f, .log = &log };

        try fx.expectRuns(ga, s, "CREATE (:M {k: 1})");
        try fx.expectRuns(ga, s, "CREATE (:N)");
        try fx.expectRuns(ga, s, "MATCH (n:N), (m:M) CREATE (n)-[:R {w: 1}]->(m)");
        const n = old.node("N");
        const m = old.node("M");
        const r = (try f.st.getOutgoingEdgeIdsChecked(n))[0];
        try fx.expectRuns(ga, s, if (detached) "MATCH (n:N) DETACH DELETE n" else "MATCH ()-[r:R]->() DELETE r");

        const del_edge: UndoEntry = .{ .DeleteEdge = .{ .edge_id = r, .from_id = n, .to_id = m, .label = "R", .properties = &.{}, .graph_name = "default", .tenant_id = dflt } };
        const del_node: UndoEntry = .{ .DeleteNode = .{ .node_id = n, .labels = &.{"N"}, .properties = &.{}, .graph_name = "default", .tenant_id = dflt } };
        try old.wrote(1, &.{.{ .CreateNode = .{ .node_id = n, .graph_name = "" } }});
        try old.wrote(2, &.{.{ .CreateEdge = .{ .edge_id = r, .graph_name = "" } }});
        try old.wrote(1, if (detached) &.{ del_edge, del_node } else &.{del_edge});

        s = try undo.restart(&f, &log, "old2");
        try expectRows(ga, s, "MATCH (n:N)-[r:R]->(m:M) RETURN count(n), count(r), count(m)", "1|1|1");
        try fx.expectRuns(ga, s, "MATCH (n) DETACH DELETE n");
        try expectRows(ga, s, "MATCH (n) RETURN count(n)", "0");
    }
}

test "recovery of a log written before claims keeps a later commit, and only that" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    var s = try f.session("old");
    var log = try UndoLog.install(graph_store.getGlobalAdapter().?.data_dir);
    defer log.uninstall();
    const old: OldLog = .{ .f = &f, .log = &log };
    // Lost: x and y set to 2, and a node; committed since: x set to 3, and a
    // relationship of that node deleted.
    try fx.expectRuns(ga, s, "CREATE (:S {x: 3, y: 2})");
    try fx.expectRuns(ga, s, "CREATE (:N)");
    const n = old.node("S");
    const created = old.node("N");
    const gone: u64 = 77;
    try old.wrote(1, &.{ setEntry(n, "x", 1), setEntry(n, "y", 1), .{ .CreateNode = .{ .node_id = created, .graph_name = "" } }, .{ .CreateEdge = .{ .edge_id = gone, .graph_name = "" } } });
    try old.wrote(2, &.{setEntry(n, "x", 2)});
    try old.wrote(3, &.{.{ .DeleteEdge = .{ .edge_id = gone, .from_id = created, .to_id = n, .label = "R", .properties = &.{}, .graph_name = "default", .tenant_id = graph_store.DEFAULT_TENANT_ID } }});
    s = try undo.restart(&f, &log, "old2");
    try expectRows(ga, s, "MATCH (n:S) RETURN n.x, n.y", "3|1");
    try expectRows(ga, s, "MATCH (n:N) RETURN count(n)", "0");
}

// CANARY: REQ=REQ-AUDIT-QR3-OLD-LOG-WARNING; FEATURE="TransactionManagement"; ASPECT=EarlierVersionLog; STATUS=TESTED; TEST=tests/test_audit_txn_claims.zig; OWNER=storage; UPDATED=2026-12-22
test "the documented limit of an earlier version's log: it has no auto-commit statement; its open transactions' graphs are named" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_]bool{ true, false }) |earlier| {
        var f: fx.Fixture = undefined;
        try f.init();
        defer f.deinit();
        const ga = f.ga();
        var s = try f.session("old");
        const other = try f.session("other");
        try fx.expectRuns(ga, other, "USE GRAPH g1");
        try fx.expectRuns(ga, other, "CREATE (:O {x: 1})");
        var log = try UndoLog.install(graph_store.getGlobalAdapter().?.data_dir);
        defer log.uninstall();
        const old: OldLog = .{ .f = &f, .log = &log };
        try fx.expectRuns(ga, s, "CREATE (:O {x: 1})");
        const n = old.node("O");
        if (earlier) old.byEarlierVersion();
        geode.undo_conflicts.test_overlaps = true;
        defer geode.undo_conflicts.test_overlaps = false;
        try fx.begin(ga, s);
        try fx.expectRuns(ga, s, "MATCH (n:O) SET n.x = 2");
        // Acknowledged, on one shard: never in the log.
        const b = try f.session("b");
        try fx.expectRuns(ga, b, "MATCH (n:O) SET n.x = 3");
        try fx.begin(ga, other);
        try fx.expectRuns(ga, other, "MATCH (n:O) SET n.x = 2");
        // An ended one names nothing.
        try old.wrote(2, &.{setEntry(n, "y", null)});

        geode.undo_conflicts.test_overlaps = false;
        s = try undo.restart(&f, &log, "old2");
        try expectRows(ga, s, "MATCH (n:O) RETURN n.x", "1");
        try testing.expectEqualStrings(if (earlier) "default, g1" else "", log.l.earlier_version_graphs);
        // What this version writes is its own.
        try fx.begin(ga, s);
        try fx.expectRuns(ga, s, "MATCH (n:O) SET n.x = 4");
        s = try undo.restart(&f, &log, "old3");
        try testing.expectEqualStrings("", log.l.earlier_version_graphs);
        try expectRows(ga, s, "MATCH (n:O) RETURN n.x", "1");
    }
}

test "a start on an earlier version's log goes on when its graphs cannot be named for want of memory" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    var s = try f.session("old");
    var log = try UndoLog.install(graph_store.getGlobalAdapter().?.data_dir);
    defer log.uninstall();
    const old: OldLog = .{ .f = &f, .log = &log };
    try fx.expectRuns(ga, s, "CREATE (:O {x: 1})");
    old.byEarlierVersion();
    try fx.begin(ga, s);
    try fx.expectRuns(ga, s, "MATCH (n:O) SET n.x = 2");
    var none = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    geode.txn_durable_undo.test_names_allocator = none.allocator();
    defer geode.txn_durable_undo.test_names_allocator = null;
    s = try undo.restart(&f, &log, "old2");
    try testing.expect(none.has_induced_failure);
    try testing.expectEqualStrings("", log.l.earlier_version_graphs);
    try expectRows(ga, s, "MATCH (n:O) RETURN n.x", "1");
}

test "a restart that cannot undo everything keeps the log and stops the graph; the next one finishes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    var s = try f.session("k1");
    const other = try f.session("k2");
    try fx.expectRuns(ga, other, "USE GRAPH g1");
    var log = try UndoLog.install(graph_store.getGlobalAdapter().?.data_dir);
    defer log.uninstall();
    try fx.expectRuns(ga, s, "CREATE (:K {x: 1, y: 1})");
    try fx.expectRuns(ga, other, "CREATE (:K {x: 1})");
    try fx.begin(ga, s);
    try fx.expectRuns(ga, s, "MATCH (n:K) SET n.x = 2, n.y = 2");
    try fx.begin(ga, other);
    try fx.expectRuns(ga, other, "MATCH (n:K) SET n.x = 2");

    // The newest change, g1's, is undone first, and fails.
    statement_undo.test_fail_undo_entries.store(1, .release);
    defer statement_undo.test_fail_undo_entries.store(0, .release);
    var report = try undo.restartReport(&f, &log);
    try testing.expectEqual(@as(usize, 1), report.failed_entries);
    s = try f.session("k3");
    const g1 = try f.session("k4");
    try fx.expectRuns(ga, g1, "USE GRAPH g1");
    _ = try fx.expectRefused(ga, g1, "MATCH (n:K) SET n.x = 7", "58000");
    // The other transaction is over: this commit outlives the next restart.
    try expectRows(ga, s, "MATCH (n:K) RETURN n.x, n.y", "1|1");
    try fx.expectRuns(ga, s, "MATCH (n:K) SET n.x = 7");
    // So does the log, whatever ends in between, and a migration to field
    // encryption, which takes ended transactions out of it.
    try log.l.dropEnded();
    try fx.begin(ga, s);
    try fx.expectRuns(ga, s, "MATCH (n:K) SET n.y = 7");
    try log.l.dropEnded();
    log.real = log.l.file;
    try testing.expect(try fx.commit(ga, s));

    report = try undo.restartReport(&f, &log);
    try testing.expectEqual(@as(usize, 0), report.failed_entries);
    s = try f.session("k5");
    try expectRows(ga, s, "MATCH (n:K) RETURN n.x, n.y", "7|7");
    try expectRows(ga, s, "USE GRAPH g1; MATCH (n:K) RETURN n.x", "1");
}

test "a crash during recovery: the next start finishes it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    var s = try f.session("r");
    var log = try UndoLog.install(graph_store.getGlobalAdapter().?.data_dir);
    defer log.uninstall();
    const read = "MATCH (n:R) OPTIONAL MATCH (n)-[r:L]->() RETURN n.k, n.x, r.w ORDER BY n.k";
    const whole = "1|1|5;2|1|null";
    try fx.expectRuns(ga, s, "CREATE (:R:T {k: 1, x: 1})-[:L {w: 5}]->(:R {k: 2, x: 1})");
    var cut: usize = 0;
    while (true) : (cut += 1) {
        try fx.begin(ga, s);
        for ([_][]const u8{ "CREATE (:R {k: 3})-[:L {w: 6}]->(:R {k: 4})", "MATCH (n:R {k: 1}) SET n.x = 2 REMOVE n:T", "MATCH (n:R {k: 1}) DETACH DELETE n", "MATCH (n:R {k: 2}) SET n.x = 3" }) |q| try fx.expectRuns(ga, s, q);
        const done = try undo.undoSomeOfTheLog(&f, &log, cut);
        s = try undo.restart(&f, &log, try std.fmt.allocPrint(ga, "r{d}", .{cut}));
        try expectRows(ga, s, read, whole);
        try expectRows(ga, s, "MATCH (n:T) RETURN count(n)", "1");
        if (done) break;
    }
    try testing.expect(cut > 8);
}

// ---------------------------------------------------------------------------

test "three random sessions and a crash at any step, against a model" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try model.run();
}
