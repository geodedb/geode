// The definitions of a LET and the names a query may read: the right value
// or an error, never a silent NULL. An earlier definition of the same LET is
// read wherever the LET stands; a name that is unknown, defined later or
// written in another case is refused (42000).
//
// ISO/IEC 39075:2024 14.7 (LET) and 20.12 SR 8 (a reference names a field in
// scope): cited, text not checked here. Variable names are case sensitive:
// docs/GQL_COMPLIANCE.md, "Case-Sensitivity Contract".
//
// CANARY: REQ=REQ-AUDIT-LET-SCOPE; FEATURE="LetStatement"; ASPECT=DefinitionsAndNames; STATUS=TESTED; TEST=tests/test_audit_let_scope.zig; OWNER=execution; UPDATED=2026-12-24

const std = @import("std");
const testing = std.testing;
const harness = @import("read_semantics_batch_harness.zig");

const Case = harness.Case;

const fixture = [_]Case{
    .{ .q = "CREATE (:LT {k: 1, l: [1, 2]})-[:LE {w: 5}]->(:LT {k: 2, l: [3]})" },
    .{ .q = "CREATE (:LT {k: 3, l: []})" },
};

/// What stands before the LET, an expression over it and that expression's
/// value on each row.
const Place = struct { before: []const u8, x: []const u8, values: []const i64 };

const places = [_]Place{
    .{ .before = "", .x = "1", .values = &.{1} },
    .{ .before = "MATCH (n:LT) ", .x = "n.k", .values = &.{ 1, 2, 3 } },
    .{ .before = "MATCH (n:LT) WHERE n.k > 1 ", .x = "n.k", .values = &.{ 2, 3 } },
    .{ .before = "MATCH (n:LT) FILTER n.k < 3 ", .x = "n.k", .values = &.{ 1, 2 } },
    .{ .before = "MATCH (x:LT)-[r:LE]->(y:LT) ", .x = "r.w + y.k", .values = &.{7} },
    .{ .before = "MATCH (n:LT), (m:LT) WHERE m.k = 1 ", .x = "n.k + m.k", .values = &.{ 2, 3, 4 } },
    .{ .before = "WITH 5 AS v ", .x = "v", .values = &.{5} },
    .{ .before = "FOR v IN [1, 2] ", .x = "v", .values = &.{ 1, 2 } },
    .{ .before = "MATCH (n:LT) WHERE n.k = 1 FOR v IN n.l ", .x = "v + n.k", .values = &.{ 2, 3 } },
    .{ .before = "RETURN 4 AS v NEXT ", .x = "v", .values = &.{4} },
};

/// The rows of a shape: one per value, or one for all of them.
const Rows = union(enum) {
    each: *const fn (i64, []i64) []const i64,
    largest: *const fn (i64, []i64) []const i64,
    sum_plus_count,
    none,
    refused: anyerror,
};

const cells = struct {
    fn put(out: []i64, values: []const i64) []const i64 {
        @memcpy(out[0..values.len], values);
        return out[0..values.len];
    }
    fn a(v: i64, out: []i64) []const i64 {
        return put(out, &.{v});
    }
    fn aAndA(v: i64, out: []i64) []const i64 {
        return put(out, &.{ v, v });
    }
    fn aAndTenfold(v: i64, out: []i64) []const i64 {
        return put(out, &.{ v, v * 10 });
    }
    fn three(v: i64, out: []i64) []const i64 {
        return put(out, &.{ v, v + 1, 2 * v + 1 });
    }
    fn next(v: i64, out: []i64) []const i64 {
        return put(out, &.{v + 1});
    }
    fn afterNext(v: i64, out: []i64) []const i64 {
        return put(out, &.{v + 2});
    }
    fn overOne(v: i64, out: []i64) []const i64 {
        return put(out, &.{if (v > 1) v else 0});
    }
};

/// `$x` is the place's expression, `$max` its largest value.
const Shape = struct { text: []const u8, rows: Rows };

const shapes = [_]Shape{
    .{ .text = "LET a = $x RETURN a", .rows = .{ .each = cells.a } },
    .{ .text = "LET a = $x, b = a RETURN a, b", .rows = .{ .each = cells.aAndA } },
    .{ .text = "LET a = $x, b = a * 10 RETURN a, b", .rows = .{ .each = cells.aAndTenfold } },
    .{ .text = "LET a = $x, b = a + 1, c = a + b RETURN a, b, c", .rows = .{ .each = cells.three } },
    .{ .text = "LET a = $x, b = a + 1 RETURN b", .rows = .{ .each = cells.next } },
    .{ .text = "LET a = $x, b = CASE WHEN a > 1 THEN a ELSE 0 END RETURN b", .rows = .{ .each = cells.overOne } },
    .{ .text = "LET a = $x, b = a + 1 RETURN b ORDER BY a DESC LIMIT 1", .rows = .{ .largest = cells.next } },
    .{ .text = "LET a = $x, b = a + 1 RETURN sum(b) AS s", .rows = .sum_plus_count },
    .{ .text = "LET a = $x FILTER a > 99 RETURN a", .rows = .none },
    .{ .text = "LET a = $x FILTER a >= $max RETURN a", .rows = .{ .largest = cells.a } },
    .{ .text = "LET a = $x, b = a + 1 FILTER b > 99 RETURN b", .rows = .none },
    .{ .text = "LET a = $x, b = a + 1 FILTER b > $max RETURN b", .rows = .{ .largest = cells.next } },
    .{ .text = "LET a = $x, A = 9 RETURN a", .rows = .{ .each = cells.a } },
    .{ .text = "LET b = a, a = $x RETURN a, b", .rows = .{ .refused = error.VariableNotInScope } },
    .{ .text = "LET a = a + 1 RETURN a", .rows = .{ .refused = error.VariableNotInScope } },
    .{ .text = "LET a = $x, b = zz RETURN a, b", .rows = .{ .refused = error.VariableNotInScope } },
    .{ .text = "LET a = $x, b = zz.k RETURN a, b", .rows = .{ .refused = error.VariableNotInScope } },
    .{ .text = "LET a = $x, b = A + 1 RETURN b", .rows = .{ .refused = error.VariableNotInScope } },
    .{ .text = "LET a = $x, B = a + 1 RETURN b", .rows = .{ .refused = error.VariableNotInScope } },
    .{ .text = "LET a = $x RETURN A", .rows = .{ .refused = error.VariableNotInScope } },
    .{ .text = "LET a = $x, a = 9 RETURN a", .rows = .{ .refused = error.UnexpectedToken } },
};

fn render(aa: std.mem.Allocator, row: []const i64) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (row, 0..) |cell, i| try out.print(aa, "{s}{d}", .{ if (i == 0) "" else ", ", cell });
    return out.items;
}

fn caseOf(aa: std.mem.Allocator, place: Place, shape: Shape) !Case {
    var sum: i64 = 0;
    for (place.values) |v| sum += v + 1;
    const max = std.mem.max(i64, place.values);
    const with_x = try std.mem.replaceOwned(u8, aa, shape.text, "$x", place.x);
    const text = try std.mem.replaceOwned(u8, aa, with_x, "$max", try std.fmt.allocPrint(aa, "{d}", .{max}));
    var case: Case = .{ .q = try std.mem.concat(aa, u8, &.{ place.before, text }) };
    var buf: [4]i64 = undefined;
    var want: std.ArrayList([]const u8) = .empty;
    switch (shape.rows) {
        .each => |of| for (place.values) |v| try want.append(aa, try render(aa, of(v, &buf))),
        .largest => |of| try want.append(aa, try render(aa, of(max, &buf))),
        .sum_plus_count => try want.append(aa, try render(aa, &.{sum})),
        .none => {},
        .refused => |err| case.err = err,
    }
    case.want = want.items;
    return case;
}

test "every definition is right or refused, wherever the LET stands" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var cases: std.ArrayList(Case) = .empty;
    try cases.appendSlice(aa, &fixture);
    for (places) |place| {
        for (shapes) |shape| try cases.append(aa, try caseOf(aa, place, shape));
    }
    try harness.inEveryMode("LET", cases.items);
}

test "RETURN * after a LET names what came in and every definition" {
    const a_b = [_][]const u8{ "a", "b" };
    const v_a_b = [_][]const u8{ "v", "a", "b" };
    try harness.inEveryMode("RETURN *", &(fixture ++ [_]Case{
        .{ .q = "LET a = 1, b = a RETURN *", .want = &.{"1, 1"}, .columns = &a_b },
        .{ .q = "LET a = 1, b = 7 RETURN *", .want = &.{"1, 7"}, .columns = &a_b },
        .{ .q = "WITH 5 AS v LET a = v, b = a + 1 RETURN *", .want = &.{"5, 5, 6"}, .columns = &v_a_b },
        .{ .q = "FOR v IN [1, 2] LET a = v, b = a + 1 RETURN *", .want = &.{ "1, 1, 2", "2, 2, 3" }, .columns = &v_a_b },
        .{ .q = "RETURN 4 AS v NEXT LET a = v, b = a + 1 RETURN *", .want = &.{"4, 4, 5"}, .columns = &v_a_b },
        .{ .q = "MATCH (n:LT) LET a = n.k, b = a + 1 RETURN *", .any_rows = true, .columns = &.{ "n", "a", "b" } },
        .{ .q = "MATCH (n:LT) LET a = n.k, b = a + 1 RETURN * NEXT RETURN a, b", .want = &.{ "1, 2", "2, 3", "3, 4" } },
        .{ .q = "MATCH p = (x:LT {k: 1})-[:LE]->(y) LET a = p, b = length(a) RETURN b", .want = &.{"1"} },
        .{ .q = "MATCH (x:LT {k: 2}) LET a = x, b = a, c = b.k RETURN b.k, c", .want = &.{"2, 2"} },
        .{ .q = "WITH 1 AS v CALL { LET a = 1, b = a RETURN b } RETURN b", .want = &.{"1"} },
        .{ .q = "MATCH (n:LT) LET a = n.k, b = a + 1 WITH * RETURN a, b, n.k", .want = &.{ "1, 2, 1", "2, 3, 2", "3, 4, 3" } },
        .{ .q = "WITH 5 AS v LET a = v FILTER a > 4 RETURN *", .want = &.{"5, 5"}, .columns = &.{ "v", "a" } },
        .{ .q = "WITH 5 AS v LET a = v FILTER a > 4 RETURN v, a", .want = &.{"5, 5"} },
        .{ .q = "WITH 5 AS v WHERE v > 5 LET a = v FILTER a > 4 RETURN v, a", .want = &.{} },
        .{ .q = "WITH 5 AS v LET a = v WITH a WHERE a > 4 RETURN a", .want = &.{"5"} },
        .{ .q = "RETURN 4 AS v NEXT LET a = v FILTER a > 3 RETURN *", .want = &.{"4, 4"}, .columns = &.{ "v", "a" } },
        .{ .q = "RETURN 4 AS v NEXT LET a = v FILTER a > 3 RETURN * NEXT RETURN v + a AS s", .err = error.UnsupportedQueryShape },
        .{ .q = "VALUES (1), (2) AS (v) LET a = v, b = a + 1 RETURN *", .want = &.{ "1, 1, 2", "2, 2, 3" }, .columns = &v_a_b },
        .{ .q = "VALUES (1), (2) AS (v) LET a = v FILTER a > 1 RETURN v, a", .want = &.{"2, 2"} },
        .{ .q = "VALUES (1), (2) AS (v) RETURN sum(v) AS s", .want = &.{"3"} },
        .{ .q = "VALUES (1), (2) AS (v) MATCH (n:LT) RETURN sum(v) AS s, count(n) AS c", .want = &.{"9, 6"} },
        .{ .q = "VALUES (1), (2) AS (v) LET v = 3 RETURN v", .err = error.VariableAlreadyBound },
        .{ .q = "VALUES (1), (2) AS (v) LET $p = 3 RETURN v + $p AS s", .want = &.{ "4", "5" } },
    }));
}

// Every projection sorts by a variable it does not return.
test "ORDER BY reads a variable that is not returned" {
    const down = [_][]const u8{ "4", "3", "2" };
    try harness.inEveryMode("ORDER BY", &(fixture ++ [_]Case{
        .{ .q = "MATCH (n:LT) LET a = n.k, b = a + 1 RETURN b ORDER BY a DESC", .want = &down, .ordered = true },
        .{ .q = "MATCH (n:LT) LET a = n.k, b = a + 1 RETURN b ORDER BY 0 - a", .want = &down, .ordered = true },
        // An alias and a variable in one key.
        .{ .q = "MATCH (n:LT) LET a = n.k RETURN a + 1 AS b ORDER BY b * (0 - a)", .want = &down, .ordered = true },
        .{ .q = "MATCH (n:LT) LET a = n.k RETURN a + 1 AS b ORDER BY CASE WHEN b > 2 THEN 0 - a ELSE a END", .want = &.{ "4", "3", "2" }, .ordered = true },
        .{ .q = "MATCH (n:LT) LET a = n.k, b = a + 1 WITH b ORDER BY a DESC LIMIT 1 RETURN b", .want = &.{"4"} },
        .{ .q = "MATCH (n:LT) WITH n.k + 1 AS b ORDER BY n.k DESC LIMIT 1 RETURN b", .want = &.{"4"} },
        .{ .q = "MATCH (n:LT) WITH * RETURN n.k + 1 AS b ORDER BY n.k DESC", .want = &down, .ordered = true },
        .{ .q = "MATCH (n:LT) RETURN n.k AS a, n.k + 1 AS b NEXT RETURN b ORDER BY a DESC", .want = &down, .ordered = true },
        .{ .q = "MATCH (n:LT) RETURN n.k AS a NEXT RETURN a + 1 AS b ORDER BY a DESC LIMIT 1", .want = &.{"4"} },
        .{ .q = "MATCH (n:LT) LET a = n.k RETURN count(*) AS c, sum(a) + 1 AS b GROUP BY a ORDER BY a DESC", .want = &.{ "1, 4", "1, 3", "1, 2" }, .ordered = true },
        .{ .q = "FOR v IN [1, 2, 3] LET a = v, b = a + 1 RETURN b ORDER BY a DESC", .want = &down, .ordered = true },
        .{ .q = "FOR v IN [1, 2, 3] RETURN v + 1 AS b ORDER BY v DESC OFFSET 1 LIMIT 1", .want = &.{"3"} },
        .{ .q = "FOR v IN [1, 2, 3] LET a = v WITH a + 1 AS b ORDER BY a DESC RETURN b", .want = &down, .ordered = true },
        .{ .q = "VALUES (1), (2), (3) AS (v) LET a = v RETURN a + 1 AS b ORDER BY v DESC", .want = &down, .ordered = true },
        .{ .q = "FOR v IN [1, 2, 3] CREATE (:LTo {k: v}) RETURN v + 1 AS b ORDER BY v DESC", .want = &down, .ordered = true },
    }));
}

const NotInScope = error.VariableNotInScope;

test "a name in another case is refused" {
    try harness.inEveryMode("case", &(fixture ++ [_]Case{
        .{ .q = "MATCH (n:LT) RETURN N", .err = NotInScope },
        .{ .q = "MATCH (n:LT) RETURN N.k", .err = NotInScope },
        .{ .q = "MATCH (n:LT) RETURN count(N)", .err = NotInScope },
        .{ .q = "MATCH (n:LT) RETURN N:LT AS o", .err = NotInScope },
        .{ .q = "MATCH (n:LT) WHERE N.k > 1 RETURN n.k", .err = NotInScope },
        .{ .q = "MATCH (n:LT) RETURN n.k AS o ORDER BY N.k", .err = NotInScope },
        .{ .q = "MATCH (n:LT) RETURN n.k AS o ORDER BY O", .err = NotInScope },
        .{ .q = "MATCH (n:LT) RETURN DISTINCT n.k AS o ORDER BY O", .err = NotInScope },
        .{ .q = "MATCH (n:LT) RETURN n.k AS a, count(*) AS c GROUP BY A", .err = NotInScope },
        .{ .q = "MATCH (n:LT) RETURN n.k AS a, count(*) AS c GROUP BY a HAVING C > 0", .err = NotInScope },
        .{ .q = "MATCH (x:LT)-[r:LE]->(y:LT) RETURN R.w", .err = NotInScope },
        .{ .q = "MATCH p = (x:LT)-[:LE]->(y:LT) RETURN length(P)", .err = NotInScope },
        .{ .q = "MATCH (n:LT) WITH n.k AS a RETURN A", .err = NotInScope },
        .{ .q = "MATCH (n:LT) WITH n.k AS a WHERE A > 1 RETURN a", .err = NotInScope },
        .{ .q = "RETURN 4 AS v NEXT RETURN V", .err = NotInScope },
        .{ .q = "FOR v IN [1, 2] RETURN V", .err = NotInScope },
        .{ .q = "MATCH (n:LT) FOR v IN N.l RETURN v", .err = NotInScope },
        .{ .q = "RETURN [e IN [1, 2] | E]", .err = NotInScope },
        .{ .q = "RETURN [e IN [1, 2] WHERE E > 1 | e]", .err = NotInScope },
        .{ .q = "CALL db.labels() YIELD label RETURN LABEL", .err = NotInScope },
        .{ .q = "MATCH (n:LT {k: 1}) SET n.z = N.k", .err = NotInScope },
        .{ .q = "MATCH (n:LT {k: 1}) SET N.z = 1", .err = NotInScope },
        .{ .q = "MATCH (n:LT {k: 1}) DELETE N", .err = NotInScope },
        // Another variable, not a reference.
        .{ .q = "MATCH (n:LT) MATCH (N:LT)-[:LE]->(y:LT) RETURN n.k, N.k", .want = &.{ "1, 1", "2, 1", "3, 1" } },
        .{ .q = "MATCH (n:LT) WHERE EXISTS { (N:LT)-[:LE]->(:LT) } RETURN n.k", .want = &.{ "1", "2", "3" } },
        .{ .q = "MATCH (n:LT) RETURN n.k AS N ORDER BY N DESC LIMIT 1", .want = &.{"3"} },
        .{ .q = "MATCH (n:LT) RETURN n.k AS a, 0 AS A", .want = &.{ "1, 0", "2, 0", "3, 0" } },
        // Labels aside, function names stay case insensitive.
        .{ .q = "MATCH (n:LT) RETURN COUNT(n) AS c", .want = &.{"3"} },
    }));
}

test "a name nothing binds is refused" {
    try harness.inEveryMode("unknown", &(fixture ++ [_]Case{
        // A LET binds for what follows it, not for the clauses before it.
        .{ .q = "MATCH (n:LT) WHERE a = 1 LET a = n.k RETURN a", .err = NotInScope },
        .{ .q = "MATCH (n:LT) FILTER a = 1 LET a = n.k RETURN a", .err = NotInScope },
        .{ .q = "MATCH (n:LT) WHERE a = 1 LET a = n.k FILTER a < 9 RETURN a", .err = NotInScope },
        .{ .q = "MATCH (n:LT {k: a}) LET a = 1 RETURN n.k", .err = NotInScope },
        .{ .q = "MATCH (n:LT) LET a = n.k FILTER a = 1 RETURN a", .want = &.{"1"} },
        .{ .q = "MATCH (n:LT) RETURN n.k + 1 NEXT RETURN zz", .err = NotInScope },
        .{ .q = "MATCH (n:LT) WITH n.k + 1 RETURN zz", .err = NotInScope },
        .{ .q = "VALUES (1) AS (a) RETURN a", .want = &.{"1"} },
        .{ .q = "VALUES (1) AS (a) RETURN zz", .err = NotInScope },
        .{ .q = "VALUES (1) AS (a) RETURN A", .err = NotInScope },
        .{ .q = "VALUES (zz) AS (a) RETURN a", .err = NotInScope },
        .{ .q = "VALUES (1), (2) AS (a) RETURN zz + a", .err = NotInScope },
        .{ .q = "VALUES (1) AS (a) MATCH (n:LT) WHERE n.k = a RETURN n.k", .want = &.{"1"} },
        .{ .q = "VALUES (1) AS (a) MATCH (n:LT) RETURN zz", .err = NotInScope },
        .{ .q = "VALUES (1) AS (a) MATCH (n:LT) WHERE n.k = zz RETURN n.k", .err = NotInScope },
        .{ .q = "CALL db.labels() RETURN zz", .err = NotInScope },
        .{ .q = "CALL db.labels() YIELD * RETURN zz", .err = NotInScope },
        .{ .q = "MATCH (n:LT {k: 1}) CALL db.labels() RETURN n.k, zz", .err = NotInScope },
        .{ .q = "MATCH (label:LT) CALL db.labels() RETURN label", .err = error.VariableAlreadyBound },
        .{ .q = "CALL db.labels() RETURN label AS l ORDER BY zz", .err = NotInScope },
        .{ .q = "CALL db.labels() FILTER zz = 1 RETURN label", .err = NotInScope },
        .{ .q = "CALL db.labels() FILTER label = 'LT' RETURN label", .want = &.{"'LT'"} },
        .{ .q = "MATCH (n:LT {k: 1}) CALL db.labels() FILTER label = 'LT' RETURN n.k, label", .want = &.{"1, 'LT'"} },
        .{ .q = "SELECT zz", .err = NotInScope },
        .{ .q = "SELECT 1 AS a, a + 1 AS b", .err = NotInScope },
        .{ .q = "WITH 5 AS x SELECT x AS a ORDER BY zz", .err = NotInScope },
        .{ .q = "WITH 5 AS x SELECT x AS a, count(*) AS c GROUP BY zz", .err = NotInScope },
        .{ .q = "WITH 5 AS x SELECT 1 AS a ORDER BY x", .want = &.{"1"} },
        .{ .q = "WITH 5 AS x SELECT x AS a NEXT RETURN a, zz", .err = error.UnsupportedQueryShape },
        .{ .q = "WITH 5 AS x SELECT X", .err = NotInScope },
        .{ .q = "WITH 5 AS x SELECT x + zz AS y", .err = NotInScope },
        // A CTE's name is a list, readable after any projection.
        .{ .q = "WITH c AS (MATCH (n:LT) RETURN n.k AS v) FOR r IN c RETURN r.v", .want = &.{ "1", "2", "3" } },
        .{ .q = "WITH c AS (MATCH (n:LT) RETURN n.k AS v) MATCH (n:LT {k: 1}) WITH n.k AS k RETURN size(c), k", .want = &.{"3, 1"} },
        .{ .q = "WITH c AS (MATCH (n:LT) RETURN n.k AS v) RETURN zz", .err = NotInScope },
        .{ .q = "WITH c AS (MATCH (n:LT) RETURN n.k AS v) RETURN C", .err = NotInScope },
        .{ .q = "WITH c AS (MATCH (n:LT) RETURN zz AS v) RETURN size(c)", .err = NotInScope },
        .{ .q = "WITH RECURSIVE c AS (RETURN 1 AS v UNION ALL FOR p IN c FILTER p.v < 3 RETURN p.v + 1 AS v) RETURN size(c)", .want = &.{"3"} },
        .{ .q = "WITH RECURSIVE c AS (RETURN 1 AS v UNION ALL FOR p IN c FILTER zz < 3 RETURN p.v + 1 AS v) RETURN size(c)", .err = NotInScope },
        // A LET is evaluated for one row.
        .{ .q = "MATCH (n:LT) LET a = count(*) RETURN a", .err = error.AggregateInRowFilter },
        .{ .q = "MATCH (n:LT) LET a = n.k, b = a + sum(a) RETURN b", .err = error.AggregateInRowFilter },
        .{ .q = "RETURN 1 AS v NEXT LET a = count(*), b = a RETURN b", .err = error.AggregateInRowFilter },
        .{ .q = "WITH 1 AS v LET a = sum(v) RETURN a", .err = error.AggregateInRowFilter },
        .{ .q = "FOR v IN [1, 2] LET a = count(*) RETURN a", .err = error.AggregateInRowFilter },
        .{ .q = "MATCH (n:LT) LET a = n.k, b = COUNT { MATCH (m:LT) WHERE m.k <= a } RETURN b", .want = &.{ "1", "2", "3" } },
        // No row comes in: none goes out, however many definitions there are.
        .{ .q = "FOR x IN [] LET a = 1 RETURN a", .want = &.{} },
        .{ .q = "FOR x IN [] LET a = 1, b = a RETURN b", .want = &.{} },
        .{ .q = "FOR x IN [] LET a = x, b = a + 1 RETURN *", .want = &.{} },
        .{ .q = "FOR x IN [] LET a = 1, b = a FILTER b > 0 RETURN b", .want = &.{} },
        .{ .q = "FOR x IN [1, 2] FILTER x > 5 LET a = x, b = a RETURN b", .want = &.{} },
        .{ .q = "MATCH (n:None) FOR x IN [1] LET a = x RETURN a", .want = &.{} },
        .{ .q = "MATCH (n:None) FOR x IN [1] LET a = x, b = a RETURN b", .want = &.{} },
        .{ .q = "MATCH (n:None) FOR x IN [1] LET a = 1, b = a WITH b RETURN b", .want = &.{} },
        .{ .q = "MATCH (n:None) LET a = 1 RETURN a", .want = &.{} },
        .{ .q = "MATCH (n:None) LET a = 1, b = a RETURN b", .want = &.{} },
        .{ .q = "WITH 1 AS v WHERE v > 5 LET a = 1, b = a RETURN b", .want = &.{} },
        .{ .q = "FOR x IN [] LET a = 1, b = a RETURN count(*) AS c, sum(b) AS s", .want = &.{"0, null"} },
        .{ .q = "MATCH (n:None) LET a = 1, b = a RETURN count(*) AS c, sum(b) AS s", .want = &.{"0, null"} },
        // A comprehension's own variable hides an outer one of its name.
        .{ .q = "LET x = 3 RETURN [x IN [1, 2] | x] AS b, x", .want = &.{"[1, 2], 3"} },
        .{ .q = "LET x = 3 RETURN [x IN [1, 2, 3] WHERE x > 1] AS b", .want = &.{"[2, 3]"} },
        .{ .q = "MATCH (n:LT {k: 1}) LET x = 3, b = [x IN n.l | x + 1] RETURN b, x", .want = &.{"[2, 3], 3"} },
        .{ .q = "LET x = 3 RETURN all(x IN [1, 2] WHERE x < 3) AS b, any(x IN [1, 2] WHERE x = 3) AS c", .want = &.{"true, false"} },
        .{ .q = "LET x = 3 RETURN [x IN [1, 2] | [x IN [x, 7] | x * 10]] AS b", .want = &.{"[[10, 70], [20, 70]]"} },
        // A LET defines a new variable.
        .{ .q = "MATCH (n:LT) LET n = 1 RETURN n", .err = error.VariableAlreadyBound },
        .{ .q = "RETURN `a b`", .err = NotInScope },
        .{ .q = "RETURN `a.b`", .err = NotInScope },
        .{ .q = "MATCH (n:LT) RETURN `n.k`", .err = NotInScope },
        .{ .q = "RETURN __x", .err = NotInScope },
    }));
}

const KindConflict = error.VariableKindConflict;
const Aggregate = error.AggregateInRowFilter;

// 14.7 (LET), 14.8 (FOR), 16.4 (a pattern variable names one element) and
// 14.10 SR 4 (sort keys after a GROUP BY): cited, text not checked here.
test "a name keeps one meaning, and a sort key reads what it may" {
    try harness.inEveryMode("review", &(fixture ++ [_]Case{
        // A CTE belongs to the query it stands in front of.
        .{ .q = "WITH c AS (RETURN 1 AS v) RETURN size(c) AS s UNION ALL RETURN size(c) AS s", .err = NotInScope },
        .{ .q = "WITH c AS (RETURN 1 AS v) RETURN 5 AS s UNION ALL MATCH (n:LT {k: 1}) RETURN size(c) AS s", .err = NotInScope },
        .{ .q = "WITH c AS (RETURN 1 AS v) RETURN 1 AS s EXCEPT RETURN size(c) AS s", .err = NotInScope },
        .{ .q = "WITH c AS (RETURN 1 AS v) FOR r IN c RETURN r.v AS s UNION ALL FOR r IN c RETURN r.v AS s", .err = NotInScope },
        .{ .q = "WITH c AS (RETURN 1 AS v), d AS (FOR r IN c RETURN r.v AS w) RETURN size(c) + size(d) AS s", .want = &.{"2"} },
        // The value of a LET is no element of a pattern.
        .{ .q = "LET a = 1, b = a MATCH (b:LT) RETURN count(b) AS c", .err = KindConflict },
        .{ .q = "LET a = 1, b = a MATCH (n:LT)-[b:LE]->() RETURN b.w", .err = KindConflict },
        .{ .q = "LET a = 1, b = a MATCH p = (b:LT)-[:LE]->() RETURN length(p)", .err = KindConflict },
        .{ .q = "LET a = 1, b = 2 MATCH (b:LT) RETURN count(b) AS c", .err = KindConflict },
        .{ .q = "MATCH (n:LT {k: 1}) LET b = n.k WITH b MATCH (b:LT) RETURN count(b) AS c", .err = KindConflict },
        .{ .q = "MATCH (n:LT {k: 1}) LET b = n.k, d = b WITH d MATCH (d:LT) RETURN count(d) AS c", .err = KindConflict },
        .{ .q = "MATCH (n:LT) LET b = n.k RETURN b NEXT MATCH (b:LT) RETURN count(b) AS c", .err = KindConflict },
        .{ .q = "MATCH (n:LT {k: 1}) LET b = n WITH b MATCH (b)-[:LE]->(m) RETURN m.k", .want = &.{"2"} },
        .{ .q = "MATCH (n:LT) LET m = n.k RETURN COUNT { MATCH (m:LT) } AS c", .err = KindConflict },
        .{ .q = "MATCH (n:LT) LET m = n.k FILTER EXISTS { MATCH (n)-[:LE]->(m) } RETURN n.k", .err = KindConflict },
        .{ .q = "MATCH (n:LT)-[r:LE]->(o) LET r2 = r.w RETURN COUNT { MATCH (n)-[r2:LE]->(o) } AS c", .err = KindConflict },
        .{ .q = "MATCH (n:LT)-[r:LE]->(o) LET r2 = r.w RETURN COUNT { MATCH (n)-[r2:LE]->{1,2}(o) } AS c", .err = KindConflict },
        .{ .q = "MATCH (n:LT {k: 1}) WITH n, 7 AS m RETURN EXISTS { MATCH (n)-[:LE]->(m) } AS e", .err = KindConflict },
        .{ .q = "MATCH (n:LT {k: 1}) LET m = 7 RETURN [(n)-[:LE]->(m) | m.k] AS e", .err = KindConflict },
        .{ .q = "MATCH (n:LT {k: 1}) LET m = n RETURN COUNT { MATCH (m)-[:LE]->(o) } AS c", .want = &.{"1"} },
        .{ .q = "MATCH (n:LT) OPTIONAL MATCH (n)-[:LE]->(m) RETURN n.k, EXISTS { MATCH (n)-[:LE]->(m) } AS e", .want = &.{ "1, true", "2, false", "3, false" } },
        // Sort keys after a GROUP BY.
        .{ .q = "MATCH (n:LT) LET a = n.k RETURN 10 - a AS z, count(*) AS c GROUP BY a ORDER BY 0 - a LIMIT 1", .want = &.{"7, 1"} },
        .{ .q = "MATCH (n:LT) RETURN 10 - n.k AS z, count(*) AS c GROUP BY n.k ORDER BY 0 - n.k LIMIT 1", .want = &.{"7, 1"} },
        .{ .q = "MATCH (n:LT) LET a = n.k RETURN 10 - a AS z, count(*) AS c GROUP BY a ORDER BY sum(a) DESC LIMIT 1", .want = &.{"7, 1"} },
        .{ .q = "MATCH (n:LT) LET a = n.k RETURN 10 - a AS z GROUP BY a ORDER BY sum(a) * 2 DESC LIMIT 1", .want = &.{"7"} },
        .{ .q = "MATCH (n:LT) LET a = n.k RETURN count(*) AS c, sum(a) AS s GROUP BY a ORDER BY a + 0 DESC LIMIT 1", .want = &.{"1, 3"} },
        .{ .q = "MATCH (n:LT) LET a = n.k, g = a % 2 RETURN g, count(*) AS c GROUP BY g ORDER BY sum(a) LIMIT 1", .want = &.{"0, 1"} },
        .{ .q = "MATCH (n:LT) LET a = n.k, g = a % 2 RETURN g, count(*) AS c GROUP BY g ORDER BY 0 - count(a) LIMIT 1", .want = &.{"1, 2"} },
        .{ .q = "MATCH (n:LT) LET a = n.k RETURN 0 - a AS a, count(*) AS c GROUP BY a ORDER BY sum(a) LIMIT 1", .want = &.{"-1, 1"} },
        .{ .q = "FOR v IN [1, 2, 3] RETURN 10 - v AS z GROUP BY v ORDER BY 0 - v LIMIT 1", .want = &.{"7"} },
        .{ .q = "FOR v IN [1, 2, 3] LET g = v % 2 RETURN g GROUP BY g ORDER BY sum(v) LIMIT 1", .want = &.{"0"} },
        .{ .q = "MATCH (n:LT) RETURN count(*) AS c GROUP BY n.k ORDER BY n.l", .err = NotInScope },
        .{ .q = "MATCH (n:LT) LET a = n.k RETURN sum(a) AS s GROUP BY n.l ORDER BY n.k", .err = NotInScope },
        .{ .q = "MATCH (n:LT) RETURN count(*) AS c GROUP BY n.k ORDER BY n", .err = NotInScope },
        .{ .q = "MATCH (n:LT) RETURN count(*) AS c GROUP BY n ORDER BY n.k DESC LIMIT 1", .want = &.{"1"} },
        .{ .q = "MATCH (n:LT) RETURN n.k AS k, count(*) AS c GROUP BY n.k ORDER BY n.k DESC LIMIT 1", .want = &.{"3, 1"} },
        // An alias below a comprehension or a subquery of a sort key.
        .{ .q = "MATCH (n:LT) LET a = n.k RETURN 10 - a AS z ORDER BY size([x IN [7, 8, 9] WHERE x > z]) + 0 * a DESC", .want = &.{ "7", "8", "9" }, .ordered = true },
        .{ .q = "MATCH (n:LT) RETURN 10 - n.k AS z ORDER BY size([x IN [7, 8, 9] WHERE x > z]) + 0 * n.k DESC", .want = &.{ "7", "8", "9" }, .ordered = true },
        .{ .q = "MATCH (n:LT) LET a = n.k RETURN 0 - a AS z ORDER BY COUNT { MATCH (m:LT) WHERE 0 - m.k > z } DESC", .want = &.{ "-3", "-2", "-1" }, .ordered = true },
        .{ .q = "MATCH (n:LT) LET a = n.k RETURN 0 - a AS z ORDER BY COUNT { MATCH (m:LT) WHERE 0 - m.k > z } + 0 * a DESC LIMIT 1", .want = &.{"-3"} },
        .{ .q = "MATCH (n:LT) LET a = n.k RETURN 0 - a AS z GROUP BY a ORDER BY COUNT { MATCH (m:LT) WHERE 0 - m.k > z } + 0 * a DESC LIMIT 1", .want = &.{"-3"} },
        .{ .q = "FOR v IN [1, 2, 3] RETURN 10 - v AS z ORDER BY size([x IN [7, 8, 9] WHERE x > z]) + 0 * v DESC LIMIT 1", .want = &.{"7"} },
        .{ .q = "MATCH (n:LT) RETURN 0 - n.k AS z GROUP BY n.k ORDER BY COUNT { MATCH (m:LT) WHERE 0 - m.k > z } + 0 * n.k DESC LIMIT 1", .want = &.{"-3"} },
        .{ .q = "MATCH (n:LT) RETURN 0 - n.k AS z GROUP BY n.k ORDER BY COUNT { MATCH (m:LT) WHERE 0 - m.k > z } DESC LIMIT 1", .want = &.{"-3"} },
        .{ .q = "MATCH (n:LT) RETURN 0 - n.k AS z, count(*) AS c GROUP BY n.k ORDER BY size([x IN [-1, -2] WHERE x > z]) * 10 + n.k DESC", .want = &.{ "-3, 1", "-2, 1", "-1, 1" }, .ordered = true },
        // Any name a query may spell is a variable like any other.
        .{ .q = "LET __a = 1, b = 2 RETURN *", .want = &.{"1, 2"} },
        .{ .q = "MATCH (n:LT {k: 1}) LET __row = 1, b = 2 WITH __row, b RETURN *", .want = &.{"1, 2"} },
        .{ .q = "LET `*` = 5, b = 1 RETURN `*`", .err = error.UnsupportedQueryShape },
        .{ .q = "RETURN 5 AS `*`", .err = error.UnsupportedQueryShape },
        // An aggregate is no value of a LET, wherever it stands.
        .{ .q = "LET a = count(*) RETURN a", .err = Aggregate },
        .{ .q = "LET a = count(*), b = a RETURN b", .err = Aggregate },
        .{ .q = "LET a = 5, s = 1 + sum(a) RETURN s", .err = Aggregate },
        .{ .q = "LET $p = count(*) RETURN $p AS p", .err = Aggregate },
        .{ .q = "LET a = 5 RETURN count(*) AS c, sum(a) AS s", .want = &.{"1, 5"} },
        // What a part before the MATCH binds is read after a LET ... FILTER.
        .{ .q = "LET a = 1 MATCH (n:LT) LET b = n.k FILTER b > a RETURN a, b", .want = &.{ "1, 2", "1, 3" } },
        .{ .q = "LET a = 1, c = a MATCH (n:LT) LET b = n.k FILTER b > c RETURN a, b, c", .want = &.{ "1, 2, 1", "1, 3, 1" } },
        .{ .q = "WITH 2 AS v MATCH (n:LT) LET a = n.k * v FILTER a > 2 RETURN a, v", .want = &.{ "4, 2", "6, 2" } },
        .{ .q = "RETURN 2 AS v NEXT MATCH (n:LT) LET a = n.k * v FILTER a > 2 RETURN a, v", .want = &.{ "4, 2", "6, 2" } },
        .{ .q = "LET a = 1 MATCH (n:LT) LET b = n.k FILTER b > a RETURN *", .columns = &.{ "a", "n", "b" }, .any_rows = true },
        .{ .q = "MATCH (m:LT {k: 1}) WITH * MATCH (n:LT) LET b = n.k FILTER b > m.k RETURN m.k, b", .want = &.{ "1, 2", "1, 3" } },
        .{ .q = "MATCH (m:LT {k: 2}) WITH * MATCH (n:LT) LET b = n.k FOR x IN n.l RETURN m.k, b, x", .want = &.{ "2, 1, 1", "2, 1, 2", "2, 2, 3" } },
        .{ .q = "MATCH (m:LT {k: 2}) WITH * MATCH (n:LT) FOR x IN n.l MATCH (q:LT {k: x}) LET c = q.k FILTER c > 1 RETURN n.k, x, c", .want = &.{ "1, 2, 2", "2, 3, 3" } },
        .{ .q = "MATCH (m:LT {k: 1}) WITH m, 7 AS v MATCH (n:LT) LET b = n.k FILTER b > m.k RETURN m.k, b, v", .want = &.{ "1, 2, 7", "1, 3, 7" } },
        .{ .q = "MATCH (m:LT {k: 1}) WITH m MATCH (m)-[r:LE]->(n) LET b = n.k + r.w FILTER b > m.k RETURN m.k, n.k, b", .want = &.{"1, 2, 7"} },
        .{ .q = "MATCH (m:LT {k: 1}) WITH m MATCH (n:LT) LET b = n.k FILTER b > 1 RETURN *", .columns = &.{ "m", "n", "b" }, .any_rows = true },
        .{ .q = "CALL { MATCH (n:LT) LET b = n.k FILTER b > 1 RETURN b } RETURN b", .want = &.{ "2", "3" } },
        .{ .q = "WITH c AS (MATCH (n:LT) LET b = n.k FILTER b > 1 RETURN b) FOR r IN c RETURN r.b AS s", .want = &.{ "2", "3" } },
        .{ .q = "MATCH (m:LT {k: 1}) RETURN * NEXT MATCH (n:LT) LET b = n.k FILTER b > m.k RETURN m.k, b", .want = &.{ "1, 2", "1, 3" } },
        .{ .q = "FOR a IN [1, 2] MATCH (n:LT) LET b = n.k FILTER b > a RETURN a, b", .want = &.{ "1, 2", "1, 3", "2, 3" } },
        .{ .q = "LET a = 1 MATCH (n:LT) FOR x IN n.l RETURN a, x", .want = &.{ "1, 1", "1, 2", "1, 3" } },
        // A list or a map of a LET is freed with the statement.
        .{ .q = "LET a = [1, 2, 3], b = [x IN a WHERE x > 1 | x * size(a)] RETURN b", .want = &.{"[6, 9]"} },
        .{ .q = "LET m = {x: 1, y: {z: 2}}, a = m.y.z, b = m.x + a RETURN a, b", .want = &.{"2, 3"} },
        .{ .q = "LET a = [1, 2], b = a FOR x IN b RETURN x + size(a) AS s", .want = &.{ "3", "4" } },
        .{ .q = "LET a = 'x', b = a || 'y', c = [b] RETURN b, c", .want = &.{"'xy', ['xy']"} },
        .{ .q = "MATCH (n:LT {k: 1}) LET a = n.k, b = [(n)-[r:LE]->(m) WHERE m.k > a | r.w] RETURN b", .want = &.{"[5]"} },
        // A CTE's name is bound too, in every part of its query.
        .{ .q = "WITH c AS (RETURN 1 AS v) LET c = 5 RETURN c", .err = error.VariableAlreadyBound },
        .{ .q = "WITH c AS (RETURN 1 AS v) LET a = 1, c = a RETURN c", .err = error.VariableAlreadyBound },
        .{ .q = "WITH c AS (RETURN 1 AS v) FOR c IN [7] RETURN c", .err = error.VariableAlreadyBound },
        .{ .q = "WITH c AS (RETURN 1 AS v) FOR x IN [7] FOR c IN [8] RETURN c", .err = error.VariableAlreadyBound },
        .{ .q = "WITH c AS (RETURN 1 AS v) FOR x IN [7] LET c = x RETURN c", .err = error.VariableAlreadyBound },
        .{ .q = "WITH c AS (RETURN 1 AS v) MATCH (n:LT) LET c = n.k RETURN c", .err = error.VariableAlreadyBound },
        .{ .q = "WITH c AS (RETURN 1 AS v) MATCH (n:LT) FOR c IN n.l RETURN c", .err = error.VariableAlreadyBound },
        .{ .q = "WITH c AS (RETURN 1 AS v) RETURN 1 AS k NEXT LET c = k RETURN c", .err = error.VariableAlreadyBound },
        .{ .q = "WITH c AS (RETURN 1 AS v) MATCH (c:LT) RETURN count(c) AS s", .err = KindConflict },
        // What docs/GQL_COMPLIANCE.md offers for a VALUES column read later.
        .{ .q = "FOR v IN [2] MATCH (n:LT) LET b = n.k FILTER b = v RETURN n.k AS s", .want = &.{"2"} },
        // A pattern in a subquery reads the names around it.
        .{ .q = "WITH c AS (RETURN 1 AS v) MATCH (n:LT) RETURN COUNT { MATCH (c:LT) } AS s", .err = KindConflict },
        .{ .q = "WITH c AS (RETURN 1 AS v) MATCH (n:LT) RETURN EXISTS { MATCH (n)-[c:LE]->() } AS s", .err = KindConflict },
        .{ .q = "WITH c AS (RETURN 1 AS v) MATCH (n:LT) WHERE EXISTS { (n)-[:LE]->(c) } RETURN n.k", .err = KindConflict },
        .{ .q = "WITH c AS (RETURN 1 AS v) MATCH (n:LT) RETURN [(n)-[:LE]->(c) | c.k] AS s", .err = KindConflict },
        .{ .q = "WITH c AS (RETURN 1 AS v) MATCH (n:LT {k: 1}) RETURN COUNT { MATCH (d:LT) } + size(c) AS s", .want = &.{"4"} },
        .{ .q = "WITH c AS (RETURN 1 AS v) MATCH (n:LT) RETURN size(c) AS s EXCEPT ALL RETURN COUNT { MATCH (c:LT) } - 2 AS s", .want = &.{ "1", "1" } },
        // The chain frees the copies of a list in the rows of a MATCH.
        .{ .q = "WITH [1, 3] AS l MATCH (n:LT) FOR x IN l FILTER x = n.k RETURN x", .want = &.{ "1", "3" } },
        .{ .q = "LET l = [1, 3] MATCH (n:LT) FOR x IN l FILTER x = n.k RETURN x", .want = &.{ "1", "3" } },
        .{ .q = "LET l = ['a', 'b'], m = {z: l} MATCH (n:LT) FOR x IN m.z RETURN count(x) AS s", .want = &.{"6"} },
        .{ .q = "WITH ['a'] AS l MATCH (n:LT) LET k = n.k FILTER k > 1 RETURN size(l) + k AS s", .want = &.{ "3", "4" } },
        .{ .q = "WITH [1, 3] AS l MATCH (n:LT) RETURN l, n NEXT RETURN l[0] + n.k AS s", .want = &.{ "2", "3", "4" } },
        .{ .q = "WITH c AS (RETURN 1 AS v) LET a = size(c) RETURN a", .want = &.{"1"} },
        .{ .q = "WITH c AS (RETURN 1 AS v) RETURN 1 AS c EXCEPT ALL LET c = 5 RETURN c", .want = &.{"1"} },
        .{ .q = "WITH c AS (RETURN 1 AS v) RETURN size(c) AS s EXCEPT ALL FOR c IN [1, 7] RETURN c AS s", .want = &.{} },
        .{ .q = "WITH c AS (RETURN 1 AS v) FOR r IN c RETURN r.v AS s EXCEPT ALL LET c = 5 RETURN c AS s", .want = &.{"1"} },
        .{ .q = "WITH c AS (RETURN 1 AS v) FOR r IN c LET d = r.v RETURN d EXCEPT ALL LET c = 1, d = c RETURN d", .want = &.{} },
        .{ .q = "WITH c AS (RETURN 1 AS v) MATCH (n:LT {k: 1}) RETURN n.k AS s EXCEPT ALL LET c = 5 RETURN c AS s", .want = &.{"1"} },
        .{ .q = "WITH c AS (LET c = 4 RETURN c) FOR r IN c RETURN r.c AS s", .want = &.{"4"} },
        .{ .q = "WITH c AS (RETURN 1 AS v), c AS (RETURN 2 AS v) FOR r IN c RETURN r.v AS s", .err = error.UnexpectedToken },
        .{ .q = "WITH c AS (RETURN 1 AS v), d AS (RETURN 3 AS v), c AS (FOR r IN c RETURN r.v + 1 AS v) FOR r IN c RETURN r.v AS s", .err = error.UnexpectedToken },
        .{ .q = "WITH RECURSIVE c AS (RETURN 1 AS v), c AS (RETURN 2 AS v) RETURN size(c) AS s", .err = error.UnexpectedToken },
        .{ .q = "WITH c AS (RETURN 1 AS v), C AS (RETURN 2 AS v) FOR r IN C RETURN r.v + size(c) AS s", .want = &.{"3"} },
        // VALUES names each of its columns once.
        .{ .q = "VALUES (1, 2) AS (v) RETURN v", .err = error.UnexpectedToken },
        .{ .q = "VALUES (1) AS (v, w) RETURN v, w", .err = error.UnexpectedToken },
        .{ .q = "VALUES (1, 2), (3) AS (v, w) RETURN v, w", .err = error.UnexpectedToken },
        .{ .q = "VALUES (1, 2) AS (v, v) RETURN v", .err = error.UnexpectedToken },
        .{ .q = "VALUES (1), (2) AS (v, v) RETURN v", .err = error.UnexpectedToken },
        .{ .q = "VALUES (1, 2) AS (v, V) RETURN v, V", .want = &.{"1, 2"} },
        // VALUES before a FOR or a set operation is not supported, and says so.
        .{ .q = "VALUES (1), (2) AS (v) FOR x IN [v] RETURN x", .err = error.UnsupportedValuesChain },
        .{ .q = "VALUES (1), (2) AS (v) FOR x IN [zz] RETURN x", .err = error.UnsupportedValuesChain },
    }));
}

/// `text` parsed as one program; no name of its CTEs is left behind.
fn parsesAsProgram(text: []const u8) !void {
    const parser = @import("geode").gql.parser;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var lx = @import("geode").gql.lexer.Lexer{ .src = text };
    var p = parser.Parser{ .lx = &lx, .arena = &arena, .cur = lx.next() };
    defer testing.expectEqual(0, p.cte_names.count()) catch @panic("a CTE's name outlives its query");
    _ = try p.parseProgram();
}

test "a CTE's name is bound in its own query only, whatever statement follows" {
    const statements = [_][]const u8{
        "RETURN size(c) AS s",
        "LET a = 1 RETURN a",
        "LET a = COUNT { MATCH (n:LT) } RETURN a",
        "FOR r IN c RETURN r.v AS s",
        "FOR r IN c LET d = r.v RETURN d",
        "FOR r IN c FILTER r.v > 0 RETURN r.v AS s",
        "MATCH (n:LT) RETURN n.k AS s",
        "MATCH (n:LT) LET d = n.k RETURN d",
        "OPTIONAL MATCH (n:LT) RETURN n.k AS s",
        "MATCH (n:LT) SET n.z = 1",
        "MATCH (n:LT) REMOVE n.z",
        "MATCH (n:LT) DETACH DELETE n",
        "CREATE (:LT {k: 1})",
        "INSERT (:LT {k: 1})",
        "MERGE (:LT {k: 1})",
        "CALL db.labels() YIELD label RETURN label",
        "CALL { LET c = 5 RETURN c AS d } RETURN d",
        "CREATE INDEX lt_k FOR (n:LT) ON (n.k)",
        "SHOW USERS",
        "START TRANSACTION",
        "COMMIT",
        "USE GRAPH g RETURN 1 AS s",
    };
    var failed: usize = 0;
    for (statements) |statement| {
        for ([_][]const u8{ "; LET c = 5 RETURN c", "; FOR c IN [5] RETURN c", "; MATCH (c:LT) RETURN c.k" }) |later| {
            var buf: [256]u8 = undefined;
            const text = try std.fmt.bufPrint(&buf, "WITH c AS (RETURN 1 AS v) {s}{s}", .{ statement, later });
            parsesAsProgram(text) catch |err| {
                failed += 1;
                std.debug.print("{t}: {s}\n", .{ err, text });
            };
        }
    }
    for ([_][]const u8{
        "WITH c AS (RETURN 1 AS v) FOR r IN c RETURN r.v AS s UNION ALL LET c = 5 RETURN c AS s",
        "WITH c AS (RETURN 1 AS v) FOR r IN c RETURN r.v AS s UNION LET c = 5 RETURN c AS s",
        "WITH c AS (RETURN 1 AS v) FOR r IN c RETURN r.v AS s INTERSECT LET c = 5 RETURN c AS s",
        "WITH c AS (RETURN 1 AS v) FOR r IN c CALL { LET c = 5 RETURN c AS d } RETURN d",
    }) |text| parsesAsProgram(text) catch |err| {
        failed += 1;
        std.debug.print("{t}: {s}\n", .{ err, text });
    };
    try testing.expectEqual(0, failed);
    // Refused, and nothing is left of it.
    try testing.expectError(error.VariableAlreadyBound, parsesAsProgram("WITH c AS (RETURN 1 AS v) LET c = 5 RETURN c"));
    try testing.expectError(error.VariableAlreadyBound, parsesAsProgram("WITH c AS (RETURN 1 AS v) LET a = 1, c = 2 RETURN c"));
    try testing.expectError(error.VariableAlreadyBound, parsesAsProgram("WITH c AS (RETURN 1 AS v) USE GRAPH g LET c = 5 RETURN c"));
    try testing.expectError(error.UnexpectedToken, parsesAsProgram("WITH c AS (RETURN 1 AS v) LET = 5 RETURN c"));
}
