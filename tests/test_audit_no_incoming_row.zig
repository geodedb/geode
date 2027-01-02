// CANARY: REQ=REQ-AUDIT-CHAIN-EMPTY-TABLE; FEATURE="LinearComposition"; ASPECT=NoIncomingRow; STATUS=TESTED; TEST=tests/test_audit_no_incoming_row.zig; OWNER=engine; UPDATED=2026-12-24
//! Audit 2026-12-22: a part of a query that no row reaches returns no row
//! (ISO/IEC 39075:2024 14.3: a statement extends its incoming working
//! table), evaluates nothing and writes nothing. The part ran once with
//! nothing bound and its rows were returned: `FOR x IN [] LET a = 1 RETURN a`
//! answered a row per node of the graph, and with a second definition that
//! reads the first failed with 58000 MismatchedRowColumnLength.

const std = @import("std");
const h = @import("statement_leak_harness.zig");

const testing = std.testing;

const visible = [_][]const u8{
    "CREATE (:Z {k: 0, s: 'a'}), (:Z {k: 1, s: 'b'}), (:Z {k: 2, s: 'c'})",
};
const hidden = [_][]const u8{"CREATE (:Z{H} {k: 7, s: 'h'})"};

const cases = [_]h.Case{
    .{ .q = "FOR x IN [] LET a = 1, b = a RETURN b" },
    .{ .q = "FOR x IN [] LET a = 1 RETURN a" },
    .{ .q = "FOR x IN [] LET a = x, b = a RETURN b, a" },
    .{ .q = "FOR x IN [] LET a = 1, b = a RETURN *" },
    .{ .q = "FOR x IN [] LET a = 1 / 0, b = a RETURN b" },
    .{ .q = "FOR x IN [] LET a = 1 / 0 RETURN a" },
    .{ .q = "FOR x IN [] RETURN 1 AS y" },
    .{ .q = "FOR x IN [] MATCH (z:Z) RETURN z.k AS k" },
    .{ .q = "FOR x IN [] MATCH (z:Z) LET a = z.k RETURN a" },
    .{ .q = "MATCH (n:None) FOR x IN [1] LET a = 1, b = a RETURN b" },
    .{ .q = "MATCH (n:None) FOR x IN [1] LET a = 1 RETURN a" },
    .{ .q = "MATCH (n:None) FOR x IN [1] LET a = x, b = a RETURN b" },
    .{ .q = "MATCH (n:None) LET a = 1, b = a RETURN b" },
    .{ .q = "MATCH (n:None) LET a = 1 RETURN a" },
    .{ .q = "MATCH (n:None) WITH n RETURN 1 AS y" },
    .{ .q = "MATCH (n:None) WITH n WITH 1 AS o RETURN o" },
    .{ .q = "MATCH (n:None) WITH n.k AS k WITH k WITH k RETURN 1 / 0 AS y" },
    .{ .q = "MATCH (n:None) WITH n.k AS k MATCH (z:Z) RETURN z.k AS k" },
    .{ .q = "MATCH (n:None) WITH n.k AS k MATCH (z:Z) WITH z RETURN z.k AS k" },
    .{ .q = "MATCH (n:None) WITH n.k AS k OPTIONAL MATCH (z:Z) RETURN z.k AS k" },
    .{ .q = "MATCH (z:Z) WITH z MATCH (n:None) WITH n RETURN 1 AS y" },
    .{ .q = "MATCH (z:Z) WITH z MATCH (n:None) WITH n MATCH (y:Z) RETURN y.k AS k" },
    .{ .q = "MATCH (n:None) RETURN n.k AS k NEXT RETURN 1 AS y" },
    .{ .q = "MATCH (n:None) RETURN n.k AS k NEXT MATCH (z:Z) RETURN z.k AS k" },
    .{ .q = "MATCH (n:None) RETURN n.k AS k NEXT MATCH (z:Z) RETURN z.k AS k NEXT RETURN k + 1 AS j" },
    .{ .q = "CALL { MATCH (n:None) WITH n.k AS k MATCH (z:Z) RETURN z.k AS j } RETURN j" },
    .{ .q = "MATCH (z:Z) WHERE z.k IN (MATCH (n:None) WITH n.k AS k MATCH (y:Z) RETURN y.k AS j) RETURN z.k AS k" },
    .{ .q = "MATCH (n:None) WITH n RETURN 1 AS y UNION ALL MATCH (z:Z {k: 1}) RETURN z.k AS y", .want = &.{"1"} },
    .{ .q = "MATCH (n:Z) WITH n.k AS k LIMIT 0 MATCH (z:Z) RETURN z.k AS k" },
    .{ .q = "MATCH (n:Z) WITH n WHERE n.k > 99 MATCH (z:Z) RETURN z.k AS k" },
    // An aggregate without a group has its one row, and the part after it
    // runs for that row.
    .{ .q = "MATCH (n:None) WITH count(*) AS c RETURN c", .want = &.{"0"} },
    .{ .q = "MATCH (n:None) WITH count(*) AS c MATCH (z:Z {k: 1}) RETURN c, z.k AS k", .want = &.{"0, 1"} },
    .{ .q = "MATCH (n:None) WITH n WITH count(n) AS c MATCH (z:Z) RETURN c, z.k AS k", .want = &.{ "0, 0", "0, 1", "0, 2" } },
    .{ .q = "MATCH (n:None) RETURN count(*) AS c NEXT MATCH (z:Z {k: 1}) RETURN c, z.k AS k", .want = &.{"0, 1"} },
    // An OPTIONAL MATCH without a match has its row of nulls.
    .{ .q = "OPTIONAL MATCH (n:None) RETURN n.k AS k", .want = &.{"null"} },
    .{ .q = "OPTIONAL MATCH (n:None) WITH n.k AS k MATCH (z:Z {k: 1}) RETURN k, z.k AS j", .want = &.{"null, 1"} },
    .{ .q = "MATCH (z:Z {k: 1}) OPTIONAL MATCH (n:None) WITH z, n RETURN z.k AS k, n.k AS j", .want = &.{"1, null"} },
    .{ .q = "FOR x IN [] LET a = 1, b = a RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "MATCH (n:None) WITH n.k AS k MATCH (z:Z) RETURN count(z) AS c", .want = &.{"0"} },
    // Rows that bind no name are rows.
    .{ .q = "MATCH (:Z) LET a = 1 RETURN a", .want = &.{ "1", "1", "1" } },
    .{ .q = "MATCH (:Z) WITH 1 AS o RETURN o", .want = &.{ "1", "1", "1" } },
    .{ .q = "MATCH (:Z) FOR x IN [1, 2] LET a = x, b = a RETURN b", .want = &.{ "1", "2", "1", "2", "1", "2" } },
};

test "a part that no row reaches returns none" {
    try h.inEveryMode("no incoming row", &visible, &hidden, &cases);
}

const Named = struct { q: []const u8, columns: []const []const u8 };

test "its result has the columns it would have with rows" {
    const named = [_]Named{
        .{ .q = "FOR x IN [] LET a = 1, b = a RETURN b, a AS c", .columns = &.{ "b", "c" } },
        .{ .q = "FOR x IN [] MATCH (z:Z) RETURN z.k, z", .columns = &.{ "k", "z" } },
        .{ .q = "MATCH (n:None) WITH n RETURN 1 AS y", .columns = &.{"y"} },
        .{ .q = "MATCH (n:None) WITH n.k AS k MATCH (z:Z) RETURN k, z.k", .columns = &.{ "k", "z.k" } },
        .{ .q = "MATCH (n:None) RETURN n.k AS k NEXT MATCH (z:Z) RETURN z.k AS k NEXT RETURN k + 1 AS j", .columns = &.{"j"} },
        .{ .q = "MATCH (z:Z) WITH z MATCH (n:None) WITH n RETURN 1 AS y", .columns = &.{"y"} },
    };
    var bad: usize = 0;
    for (h.modes) |mode| {
        var s = try h.Session.init(mode);
        defer s.deinit();
        try s.seed(&visible, &hidden);
        for (named) |c| {
            var r = s.exec(testing.allocator, c.q, &.{}) catch |err| {
                std.debug.print("[{t}] {s}: {t}\n", .{ mode, c.q, err });
                bad += 1;
                continue;
            };
            defer r.deinit(testing.allocator);
            const same = r.rows.len == 0 and r.columns.len == c.columns.len and for (r.columns, c.columns) |got, want| {
                if (!std.mem.eql(u8, got, want)) break false;
            } else true;
            if (same) continue;
            bad += 1;
            std.debug.print("[{t}] {s}: {d} rows, columns", .{ mode, c.q, r.rows.len });
            for (r.columns) |name| std.debug.print(" {s}", .{name});
            std.debug.print("\n", .{});
        }
    }
    try testing.expectEqual(0, bad);
}

test "a write that no row reaches writes nothing" {
    const writes = [_][]const u8{
        "MATCH (n:None) WITH n.k AS k MATCH (z:Z) SET z.hit = 1",
        "MATCH (n:None) WITH n.k AS k MATCH (z:Z) DELETE z",
        "MATCH (n:None) WITH n.k AS k MATCH (z:Z) DETACH DELETE z",
        "MATCH (n:None) WITH n MATCH (z:Z) DETACH DELETE z",
        "MATCH (n:None) WITH n.k AS k CREATE (:New {k: 1})",
        "MATCH (n:None) WITH n.k AS k CREATE (:New {k: k})",
        "MATCH (n:None) WITH n.k AS k MATCH (z:Z) CREATE (:New {k: z.k})",
        "MATCH (n:None) WITH n.k AS k MERGE (:New {k: 1})",
        "FOR x IN [] MATCH (n) DELETE n",
        "FOR x IN [] MATCH (n) DETACH DELETE n",
        "FOR x IN [] MATCH (n:Z) SET n.hit = 1",
        "FOR x IN [] CREATE (:New)",
        "FOR x IN [] MERGE (:New {k: 1})",
        "MATCH (n:None) FOR x IN [1] CREATE (:New)",
        "MATCH (n:None) FOR x IN [1] MATCH (z:Z) DETACH DELETE z",
        "MATCH (n:None) RETURN n.k AS k NEXT MATCH (z:Z) DETACH DELETE z",
        "MATCH (n:None) RETURN n.k AS k NEXT MATCH (z:Z) SET z.hit = 1",
        "MATCH (n:None) RETURN n.k AS k NEXT CREATE (:New)",
        "MATCH (n:Z) WITH n WHERE n.k > 99 MATCH (z:Z) DETACH DELETE z",
        "MATCH (n:Z) WITH n WHERE n.k > 99 MATCH (z:Z) SET z.hit = 1",
        "MATCH (n:Z) WITH n WHERE n.k > 99 CREATE (:New)",
        "MATCH (n:Z) WITH n.k AS k LIMIT 0 MATCH (z:Z) DETACH DELETE z",
        "MATCH (n:Z) WITH n.k AS k LIMIT 0 MATCH (z:Z) SET z.hit = 1",
        "MATCH (n:Z) WITH n.k AS k LIMIT 0 CREATE (:New)",
        "MATCH (n:None) WITH n.k AS k WITH k MATCH (z:Z) DETACH DELETE z",
        "MATCH (n:None) MATCH (z:Z) DETACH DELETE z",
        "MATCH (n:None), (z:Z) DETACH DELETE z",
        "MATCH (n:None) WITH n.k AS k CREATE (w:New {k: k}) RETURN w.k AS k",
    };
    var bad: usize = 0;
    for (h.modes) |mode| {
        var s = try h.Session.init(mode);
        defer s.deinit();
        try s.seed(&visible, &hidden);
        for (writes) |q| {
            if (s.exec(testing.allocator, q, &.{})) |result| {
                var r = result;
                if (r.rows.len != 0) {
                    bad += 1;
                    std.debug.print("[{t}] {s}: {d} rows\n", .{ mode, q, r.rows.len });
                }
                r.deinit(testing.allocator);
            } else |err| if (err != error.WriteClauseNotApplied) { // a shape it refuses with rows too
                bad += 1;
                std.debug.print("[{t}] {s}: {t}\n", .{ mode, q, err });
            }
            for ([_][]const u8{ "MATCH (w:New) RETURN w.k AS k", "MATCH (z:Z) WHERE z.hit = 1 RETURN z.k AS k" }) |check| {
                var left = try s.exec(testing.allocator, check, &.{});
                defer left.deinit(testing.allocator);
                if (left.rows.len == 0) continue;
                bad += 1;
                std.debug.print("[{t}] {s}: wrote\n", .{ mode, q });
            }
            var z = try s.exec(testing.allocator, "MATCH (z:Z) RETURN z.k AS k", &.{});
            defer z.deinit(testing.allocator);
            if (z.rows.len != 3) {
                bad += 1;
                std.debug.print("[{t}] {s}: {d} nodes left\n", .{ mode, q, z.rows.len });
            }
        }
        // The checks see a write that has a row.
        for ([_][]const u8{ "FOR x IN [1] CREATE (:New {k: x})", "FOR x IN [1] MATCH (z:Z) SET z.hit = x" }) |q| {
            var r = try s.exec(testing.allocator, q, &.{});
            r.deinit(testing.allocator);
        }
        var seen = try s.exec(testing.allocator, "MATCH (w:New), (z:Z) WHERE z.hit = 1 RETURN z.k AS k", &.{});
        defer seen.deinit(testing.allocator);
        try testing.expectEqual(3, seen.rows.len);
    }
    try testing.expectEqual(0, bad);
}
