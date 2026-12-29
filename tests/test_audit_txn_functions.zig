// Audit 2026-12-22, transaction and function defects, in process through the
// real gRPC handlers on a persisted store (QR-3, QR-8, QR-9) and the real
// evaluator (QR-4, QR-5, QR-6). No mocks: the failed log write of QR-3 is the
// kernel's own ENOSPC, the undo log's file replaced with /dev/full.
//
//   QR-3: a ROLLBACK whose end record could not be written to
//     `txn_undo.wal` stayed open in the log; the server went on committing,
//     and the next start undid the rolled back transaction a second time,
//     over the later commits. Writes are now refused (40000) until the
//     record is on disk.
//   QR-8: BeginRequest.read_only and START TRANSACTION READ ONLY were
//     ignored.
//   QR-9: an empty `MATCH (n:L) RETURN n` was declared NULL on gRPC.
//   QR-4: round(-19, -1) was -10. QR-5: cosine() skipped DOUBLE elements.
//   QR-6: jaccard([1,1],[1]) was 2.00.
//
// CANARY: REQ=REQ-AUDIT-QR3-ROLLBACK-SEAL; FEATURE="TransactionManagement"; ASPECT=UnsealedRollbackRefusesWrites; STATUS=TESTED; TEST=tests/test_audit_txn_functions.zig; OWNER=storage; UPDATED=2026-12-22

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const schema = @import("schema");
const grpc = @import("grpc_impl").impl;
const fx = @import("sonny738_r12_grpc_fixture.zig");
const undo = @import("audit_txn_undo_fixture.zig");

const graph_store = geode.graph_store;
const durable = geode.txn_durable_undo;
const statement_undo = geode.statement_undo;
const UndoLog = undo.UndoLog;
const rows = undo.rows;
const expectRows = undo.expectRows;
const restart = undo.restart;

test "QR-3: a rollback that could not be recorded is never undone over a later commit" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    var s = try f.session("qr3");
    var log = try UndoLog.install(graph_store.getGlobalAdapter().?.data_dir);
    defer log.uninstall();

    // SET, DELETE and CREATE: the transaction's change, the later commit, and
    // what must be there after the restart.
    const cases = [_]struct { seed: []const u8, change: []const u8, later: []const u8, read: []const u8, before: []const u8, after: []const u8, code: []const u8 = "40000" }{
        .{
            .seed = "CREATE (:QSet {x: 1})",
            .change = "MATCH (n:QSet) SET n.x = 2",
            .later = "MATCH (n:QSet) SET n.x = 3",
            .read = "MATCH (n:QSet) RETURN n.x",
            .before = "1",
            .after = "3",
        },
        .{
            .seed = "CREATE (:QDel {x: 1})",
            .change = "MATCH (n:QDel) SET n.x = 2",
            .later = "MATCH (n:QDel) DELETE n",
            .read = "MATCH (n:QDel) RETURN count(n)",
            .before = "1",
            .after = "0",
        },
        .{
            .seed = "CREATE (:QNew {x: 1})",
            .change = "CREATE (:QNew {x: 2})",
            .later = "CREATE (:QNew {x: 3})",
            .read = "MATCH (n:QNew) RETURN n.x ORDER BY n.x",
            .before = "1",
            .after = "1;3",
        },
        .{
            .seed = "CREATE (:QRem {x: 1, y: 1})",
            .change = "MATCH (n:QRem) SET n.y = 2",
            .later = "MATCH (n:QRem) REMOVE n.y",
            .read = "MATCH (n:QRem) RETURN n.x, n.y",
            .before = "1|1",
            .after = "1|null",
            // A void store method, whose storage errors all answer this.
            .code = "58000",
        },
    };
    var bad: usize = 0;
    for (cases, 0..) |c, i| {
        try fx.expectRuns(ga, s, c.seed);
        try fx.begin(ga, s);
        try fx.expectRuns(ga, s, c.change);
        try log.breakWrites();
        // The changes are undone; only the record of it is missing.
        _ = try fx.rollback(ga, s);
        try expectRows(ga, s, c.read, c.before);

        // While the record cannot be written, no change is accepted.
        const refused = try fx.outcome(ga, s, c.later);
        if (refused == null or !std.mem.eql(u8, refused.?, c.code)) {
            std.debug.print("{s}: accepted ({?s}) with an unrecorded rollback in the undo log\n", .{ c.later, refused });
            bad += 1;
        }
        // Reads go on, and the log heals by itself.
        if (refused != null) try expectRows(ga, s, c.read, c.before);
        log.repairWrites();
        if (refused != null) try fx.expectRuns(ga, s, c.later);
        try testing.expectEqual(@as(u32, if (refused == null) 1 else 0), log.l.open_txns.count());

        s = try restart(&f, &log, try std.fmt.allocPrint(ga, "qr3-{d}", .{i}));
        const got = try rows(ga, s, c.read);
        if (!std.mem.eql(u8, got, c.after)) {
            std.debug.print("{s}: {s} after the restart, want {s} (the later commit was undone)\n", .{ c.read, got, c.after });
            bad += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

test "QR-3: a rollback that could not undo every change is never recorded as done" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    var s = try f.session("qr3i");
    var log = try UndoLog.install(graph_store.getGlobalAdapter().?.data_dir);
    defer log.uninstall();

    // The node stays deleted. The log must go on saying so, or no restart
    // restores it. (A full disk alone does not make a rollback incomplete:
    // tests/test_audit_txn_undo_conflicts.zig, I2.)
    try fx.expectRuns(ga, s, "CREATE (:QInc {x: 1})");
    try fx.begin(ga, s);
    try fx.expectRuns(ga, s, "MATCH (n:QInc) DELETE n");
    statement_undo.test_fail_undo_entries.store(1, .release);
    try testing.expect(!try fx.rollback(ga, s));
    statement_undo.test_fail_undo_entries.store(0, .release);
    const later = try fx.outcome(ga, s, "CREATE (:QInc {x: 2})");
    s = try restart(&f, &log, "qr3i2");
    try expectRows(ga, s, "MATCH (n:QInc) RETURN n.x ORDER BY n.x", "1");
    try testing.expectEqualStrings("58000", later orelse "ran");
    try fx.expectRuns(ga, s, "CREATE (:QInc {x: 2})");
}

test "QR-3: a crash while the rollback is unrecorded, and another session's transaction" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    var s = try f.session("qr3a");
    var log = try UndoLog.install(graph_store.getGlobalAdapter().?.data_dir);
    defer log.uninstall();

    try fx.expectRuns(ga, s, "CREATE (:QC {k: 1, x: 1})");
    try fx.expectRuns(ga, s, "CREATE (:QC {k: 2, x: 1})");

    // The process dies while the record is missing: nothing was committed
    // after the rollback, so undoing it again changes nothing.
    try fx.begin(ga, s);
    try fx.expectRuns(ga, s, "MATCH (n:QC {k: 1}) SET n.x = 2");
    try log.breakWrites();
    _ = try fx.rollback(ga, s);
    s = try restart(&f, &log, "qr3a2");
    try expectRows(ga, s, "MATCH (n:QC) RETURN n.k, n.x ORDER BY n.k", "1|1;2|1");

    // Another session's open transaction can neither write nor commit past
    // the missing record, and is itself rolled back whole.
    const other = try f.session("qr3b");
    try fx.begin(ga, other);
    try fx.expectRuns(ga, other, "MATCH (n:QC {k: 2}) SET n.x = 5");
    try fx.begin(ga, s);
    try fx.expectRuns(ga, s, "MATCH (n:QC {k: 1}) SET n.x = 2");
    try log.breakWrites();
    _ = try fx.rollback(ga, s);
    try testing.expect(!try fx.commit(ga, other));
    log.repairWrites();
    try fx.expectRuns(ga, s, "MATCH (n:QC {k: 1}) SET n.x = 7");
    try testing.expectEqual(@as(u32, 0), log.l.open_txns.count());
    s = try restart(&f, &log, "qr3a3");
    try expectRows(ga, s, "MATCH (n:QC) RETURN n.k, n.x ORDER BY n.k", "1|7;2|1");
}

test "QR-3: an auto-commit statement whose undo is incomplete quarantines its graph" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    var s = try f.session("qr3c");
    var log = try UndoLog.install(graph_store.getGlobalAdapter().?.data_dir);
    defer log.uninstall();

    // Past the write cap a shard's transaction commits mid-statement, the
    // undo on disk first (SONNY-6942), so the statement goes durable.
    const cap = &geode.graph_storage_adapter.auto_shard_write_cap;
    const cap_was = cap.swap(4, .monotonic);
    defer cap.store(cap_was, .monotonic);
    const n: usize = 200;
    // One statement each, so they are on every shard.
    for (1..n + 1) |i| try fx.expectRuns(ga, s, try std.fmt.allocPrint(ga, "CREATE (:QI {{i: {d}, x: 1}})", .{i}));
    try expectRows(ga, s, "MATCH (n:QI) RETURN count(n)", "200");
    const failing = try std.fmt.allocPrint(ga, "MATCH (n:QI) SET n.x = 2, n.y = 2, n.z = 2 RETURN CASE WHEN n.i = {d} THEN ('" ++ geode.eval.test_force_limit_marker ++ "' = 'x') ELSE true END AS e", .{n});
    const r0 = durable.records_written_total.load(.monotonic);
    statement_undo.test_fail_undo_entries.store(1, .release);
    geode.eval.test_force_limit_error = error.ExpressionTooDeep;
    const code = try fx.outcome(ga, s, failing);
    geode.eval.test_force_limit_error = null;
    statement_undo.test_fail_undo_entries.store(0, .release);
    try testing.expectEqualStrings("40003", code orelse "ran");
    // The premise: the statement had logged its undo, and stays open there.
    try testing.expect(durable.records_written_total.load(.monotonic) > r0);
    try testing.expectEqual(@as(u32, 1), log.l.open_txns.count());

    // The next start undoes it again, so nothing may commit until then.
    const later = try fx.outcome(ga, s, "MATCH (n:QI) WHERE n.i = 1 SET n.x = 3");
    try testing.expectEqualStrings("58000", later orelse "ran");
    s = try restart(&f, &log, "qr3c2");
    try expectRows(ga, s, "MATCH (n:QI) WHERE n.x <> 1 OR n.y IS NOT NULL OR n.z IS NOT NULL RETURN count(n)", "0");
    try fx.expectRuns(ga, s, "MATCH (n:QI) WHERE n.i = 1 SET n.x = 3");
}

fn beginReadOnly(ga: std.mem.Allocator, session: []const u8) !void {
    const req = try fx.encodeProto(ga, schema.BeginRequest{ .session_id = session, .read_only = true });
    const resp = try fx.decodeProto(schema.BeginResponse, ga, try grpc.handleBegin(req, ga));
    if (resp.tx_id.len == 0) return error.BeginRefused;
}

// CANARY: REQ=REQ-AUDIT-QR8-READ-ONLY-TXN; FEATURE="TransactionManagement"; ASPECT=GrpcReadOnlyTransaction; STATUS=TESTED; TEST=tests/test_audit_txn_functions.zig; OWNER=engine; UPDATED=2026-12-22
test "QR-8: a read-only transaction refuses every change over gRPC" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    const s = try f.session("qr8");
    try fx.expectRuns(ga, s, "CREATE (:RO {x: 1})");

    const writes = [_][]const u8{
        "CREATE (:RO {x: 2})",
        "INSERT (:RO {x: 2})",
        "MERGE (:RO {x: 2})",
        "MATCH (n:RO) SET n.x = 2",
        "MATCH (n:RO) REMOVE n.x",
        "MATCH (n:RO) DETACH DELETE n",
        "CREATE INDEX ro_x FOR (n:RO) ON (n.x)",
        "CREATE GRAPH ro_g",
        "CREATE USER ro_u SET PASSWORD 'Read Only Passphrase 1'",
        "CALL geode.ts.insert(1, 'm', 1, 1)",
        "PROFILE CREATE (:RO {x: 2})",
    };
    var bad: usize = 0;
    for ([_]bool{ true, false }) |by_message| {
        if (by_message) try beginReadOnly(ga, s) else try fx.expectRuns(ga, s, "START TRANSACTION READ ONLY");
        for (writes) |w| {
            const code = try fx.outcome(ga, s, w);
            if (code == null or !std.mem.eql(u8, code.?, "25G03")) {
                std.debug.print("read-only transaction ({s}): {s} answered {s}\n", .{ if (by_message) "BeginRequest" else "START TRANSACTION", w, code orelse "success" });
                bad += 1;
            }
        }
        try fx.expectRuns(ga, s, "RETURN 1 AS one");
        _ = try fx.rollback(ga, s);
        try expectRows(ga, s, "MATCH (n:RO) RETURN n.x", "1");
        // The next transaction is read-write again.
        try fx.begin(ga, s);
        if (try fx.outcome(ga, s, "MATCH (n:RO) SET n.x = 1")) |code| {
            std.debug.print("a read-write transaction after a read-only one: {s}\n", .{code});
            bad += 1;
        }
        _ = try fx.commit(ga, s);
    }
    // The access mode holds where the program sets it, and ends with the
    // transaction.
    for ([_][]const u8{
        "START TRANSACTION READ ONLY; CREATE (:RO {x: 9}); COMMIT",
        "START TRANSACTION READ ONLY { CREATE (:RO {x: 9}) }",
    }) |q| {
        const code = try fx.outcome(ga, s, q);
        if (code == null or !std.mem.eql(u8, code.?, "25G03")) {
            std.debug.print("{s} answered {s}\n", .{ q, code orelse "success" });
            bad += 1;
        }
    }
    try fx.expectRuns(ga, s, "START TRANSACTION READ WRITE { CREATE (:RW {x: 1}) }");
    try expectRows(ga, s, "MATCH (n:RO) RETURN count(n)", "1");
    try testing.expectEqual(@as(usize, 0), bad);
}

// CANARY: REQ=REQ-AUDIT-QR9-EMPTY-NODE-TYPE; FEATURE="ResultMetadata"; ASPECT=EmptyNodeColumn; STATUS=TESTED; TEST=tests/test_audit_txn_functions.zig; OWNER=engine; UPDATED=2026-12-22
test "QR-9: an empty node result is declared NODE over gRPC" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    const s = try f.session("qr9");
    // As a server runs it: with the row-level security engine installed and
    // the session authenticated, the executor answers, not the node stream.
    const rls_types = @import("rls_types");
    var engine = rls_types.RLSFilterEngine.init(testing.allocator);
    defer engine.deinit();
    rls_types.setGlobalRLSFilterEngine(&engine);
    defer rls_types.setGlobalRLSFilterEngine(null);
    const entry = f.sessions.acquire(s) orelse return error.NoSession;
    entry.state.authenticated_user = "geode";
    f.sessions.release(entry);
    defer if (f.sessions.acquire(s)) |e| {
        e.state.authenticated_user = null;
        f.sessions.release(e);
    };

    try fx.expectRuns(ga, s, "CREATE (:Some9 {x: 1})");
    var bad: usize = 0;
    for ([_][2][]const u8{
        .{ "MATCH (n:Nope9) RETURN n", "NODE" },
        .{ "MATCH (n:Some9) WHERE n.x = 2 RETURN n", "NODE" },
        .{ "MATCH (n:Some9) RETURN n", "NODE" },
        .{ "MATCH (n:Nope9) RETURN n.x", "NULL" },
    }) |c| {
        const resp = try fx.execute(ga, s, c[0]);
        const def = switch (resp.payload orelse return error.MissingPayload) {
            .schema => |d| d,
            else => return error.UnexpectedPayload,
        };
        if (!std.mem.eql(u8, def.columns.items[0].type, c[1])) {
            std.debug.print("{s}: declared {s}, want {s}\n", .{ c[0], def.columns.items[0].type, c[1] });
            bad += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

// CANARY: REQ=REQ-AUDIT-QR4-ROUND-NEGATIVE; FEATURE="MathFunctions"; ASPECT=RoundHalfAwayFromZero; STATUS=TESTED; TEST=tests/test_audit_txn_functions.zig; OWNER=eval; UPDATED=2026-12-22
// CANARY: REQ=REQ-AUDIT-QR56-LIST-SIMILARITY; FEATURE="SimilarityAlgorithms"; ASPECT=ListInputs; STATUS=TESTED; TEST=tests/test_audit_txn_functions.zig; OWNER=eval; UPDATED=2026-12-22
test "QR-4, QR-5, QR-6: round() to tens, cosine() and jaccard() over lists" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    const s = try f.session("qr4");

    var bad: usize = 0;
    // Each expression is true.
    for ([_][]const u8{
        // Half away from zero, as DECIMAL and DOUBLE.
        "round(-19, -1) = -20",
        "round(-9, -1) = -10",
        "round(-14, -1) = -10",
        "round(-15, -1) = -20",
        "round(-5, -1) = -10",
        "round(-4, -1) = 0",
        "round(19, -1) = 20",
        "round(15, -1) = 20",
        "round(14, -1) = 10",
        "round(-19.0, -1) = -20",
        "round(-1.9E1, -1) = -20",
        "round(-1250, -2) = -1300",
        "round(-9223372036854775807, -30) = 0",
        "round(-9223372036854775807, -100) = 0",
        "round(4999999999999999999, -19) = 0",
        "round(-4999999999999999999, -19) = 0",
        "round(-9223372036854775807, 0) = -9223372036854775807",
        "round(-9223372036854775804, -1) = -9223372036854775800",
        // The limits of INT64.
        "round(9223372036854775807, 0) = 9223372036854775807",
        "round(9223372036854775807) = 9223372036854775807",
        "round(9223372036854775807, 2) = 9223372036854775807",
        "round(9223372036854775804, -1) = 9223372036854775800",
        "round(9223372036854775807, -30) = 0",
        "round(-9223372036854775807 - 1, 0) = -9223372036854775807 - 1",
        "round(-9223372036854775807 - 1) = -9223372036854775807 - 1",
        "round(-9223372036854775807 - 1, -30) = 0",
        "round(4999999999999999999, -18) = 5000000000000000000",
        // DOUBLE elements count.
        "abs(cosine([1, 2.0E0], [1, 30.0E0]) - 0.908829) < 0.00001",
        "cosine([1.5E0, 2.0E0], [1.5E0, 2.0E0]) = 1",
        "cosine([1.0E0, 0.0E0], [0.0E0, 1.0E0]) = 0",
        "cosine([1, 2], [1, 2]) = 1",
        "cosine([1.5, 2.5], [1.5, 2.5]) = 1",
        "cosine([0, 0], [1, 1]) IS NULL",
        "cosine([1, 1], [0, 0]) IS NULL",
        "cosine([0, 0], [0, 0]) IS NULL",
        "cosine([0.0E0, 0.0], [1, 1]) IS NULL",
        "cosine([1, NULL], [1, 2]) IS NULL",
        // Extreme but finite magnitudes do not overflow the norms.
        "cosine([1.0E200, 0], [1.0E200, 0]) = 1",
        "cosine([1.0E-200, 0], [1.0E-200, 0]) = 1",
        // Sets.
        "jaccard([1, 1], [1]) = 1",
        "jaccard([1], [1, 1]) = 1",
        "jaccard([1, 1, 2], [2, 2, 3]) = 0.33",
        "jaccard([1, 2, 3], [2, 3, 4]) = 0.50",
        "jaccard(['a', 'a'], ['b']) = 0",
        "jaccard([], []) = 0",
        // Numbers by value, as `=` compares them.
        "1 = 1.0 AND 1 = 1.0E0",
        "jaccard([1], [1.0]) = 1",
        "jaccard([1, 1.0, 1.0E0], [1.00]) = 1",
        "jaccard([0.5], [0.5E0]) = 1",
        "jaccard([1, 2], [1.0, 3]) = 0.33",
        "jaccard(['1'], [1]) = 0",
        "jaccard([[1, 2]], [[1.0, 2]]) = 1",
        "jaccard([NULL, NULL], [NULL]) = 1",
        // The vector siblings read DOUBLE elements.
        "vector_cosine([1.5E0, 2.0E0], [1.5E0, 2.0E0]) = 1",
        "euclidean([1.5E0, 2.0E0], [1.5E0, 5.0E0]) = 3",
    }) |e| {
        const q = try std.fmt.allocPrint(ga, "RETURN CASE WHEN {s} THEN 1 ELSE 0 END AS ok", .{e});
        if (try fx.outcome(ga, s, q)) |code| {
            std.debug.print("{s}: {s}\n", .{ e, code });
            bad += 1;
            continue;
        }
        const got = try rows(ga, s, q);
        if (!std.mem.eql(u8, got, "1")) {
            std.debug.print("{s}: false\n", .{e});
            bad += 1;
        }
    }
    for ([_][2][]const u8{
        .{ "round(9223372036854775807, -1)", "22003" },
        .{ "round(-9223372036854775807, -1)", "22003" },
        .{ "round(-9223372036854775807 - 1, -1)", "22003" },
        .{ "round(-5000000000000000000, -19)", "22003" },
        .{ "round(5000000000000000000, -19)", "22003" },
        .{ "cosine([1, 'a'], [1, 2])", "22G03" },
    }) |c| {
        const code = try fx.outcome(ga, s, try std.fmt.allocPrint(ga, "RETURN {s} AS x", .{c[0]}));
        if (code == null or !std.mem.eql(u8, code.?, c[1])) {
            std.debug.print("{s}: {s}, want {s}\n", .{ c[0], code orelse "success", c[1] });
            bad += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
}
