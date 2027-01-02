// The statements of tests/test_audit_unwind_removed.zig that pin what stands
// before, between and after the FORs of a statement (ISO/IEC 39075:2024 14.8):
// every clause is applied or refused with an error that names it, none is
// ignored. Each runs in process in every session mode, leak-checked, and
// against a real server over QUIC and gRPC.

const std = @import("std");
const ast = @import("geode").ast;

/// An integer list parameter.
pub const ListParam = struct { name: []const u8, values: []const i64 };

pub const Case = struct {
    q: []const u8,
    /// The rows, each rendered as `a, b`; in any order unless `ordered`.
    want: []const []const u8 = &.{},
    ordered: bool = false,
    /// The SQLSTATE the server answers, and the error in process.
    code: ?[]const u8 = null,
    err: ?anyerror = null,
    param: ?ListParam = null,
};

/// A WITH and its WHERE, or another part, before a FOR.
pub const parts_before = [_]Case{
    .{ .q = "CREATE (:Wf {k: 1, l: [1, 2]}), (:Wf {k: 2, l: [3]}), (:Wf {k: 3, l: []}), (:Wf {k: 4}), (:Wh {k: 1})-[:WR]->(:Wh {k: 2})" },
    .{ .q = "FOR x IN [3, 4] WITH x WHERE x > 3 FOR y IN [1] RETURN x, y", .want = &.{"4, 1"} },
    .{ .q = "FOR x IN [3, 4] WITH x, x * 2 AS w FOR y IN [1] RETURN x, w, y", .want = &.{ "3, 6, 1", "4, 8, 1" } },
    .{ .q = "FOR x IN [3, 4] WITH x * 2 AS w WHERE w > 6 FOR y IN [w, 0] RETURN w, y", .want = &.{ "8, 8", "8, 0" } },
    .{ .q = "FOR x IN [3, 3, 4] WITH DISTINCT x FOR y IN [1, 2] RETURN x, y", .want = &.{ "3, 1", "3, 2", "4, 1", "4, 2" } },
    .{ .q = "FOR x IN [3, 4] WITH sum(x) AS s FOR y IN [1, 2] RETURN s, y", .want = &.{ "7, 1", "7, 2" } },
    .{ .q = "FOR x IN [3, 4, 4] WITH x, count(*) AS c FOR y IN [1] RETURN x, c, y", .want = &.{ "3, 1, 1", "4, 2, 1" } },
    .{ .q = "FOR x IN [3, 4, 5] WITH x ORDER BY x DESC LIMIT 1 FOR y IN [1, 2] RETURN x, y", .want = &.{ "5, 1", "5, 2" } },
    .{ .q = "FOR x IN [3, 4, 5] WITH x ORDER BY x OFFSET 2 FOR y IN [1] RETURN x, y", .want = &.{"5, 1"} },
    .{ .q = "FOR x IN [3, 4, 5] WITH * ORDER BY x DESC LIMIT 1 FOR y IN [1] RETURN x, y", .want = &.{"5, 1"} },
    .{ .q = "FOR x IN [3, 4, 5] WITH * ORDER BY x DESC LIMIT 1 RETURN x", .want = &.{"5"} },
    .{ .q = "FOR x IN [3, 4] WITH * WHERE x > 3 FOR y IN [1] RETURN x, y", .want = &.{"4, 1"} },
    .{ .q = "FOR x IN [3, 4] WITH x WHERE x > 9 FOR y IN [1] RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "WITH 5 AS x WITH x, 2 AS w WHERE w > 5 FOR y IN [1] RETURN x, y" },
    .{ .q = "WITH 5 AS x WITH x, 2 AS w WHERE w < 5 FOR y IN [w] RETURN x, y", .want = &.{"5, 2"} },
    .{ .q = "WITH 5 AS x WITH x + 1 AS z FOR y IN [z] FOR u IN [y, z] RETURN sum(u) AS s", .want = &.{"12"} },
    .{ .q = "WITH 5 AS x WITH x AS a WITH a + 1 AS b WHERE b > 5 FOR y IN [b] RETURN y", .want = &.{"6"} },
    .{ .q = "MATCH (n:Wf) WITH n.k AS k WITH k WHERE k > 3 FOR y IN [1, 2] RETURN k, y", .want = &.{ "4, 1", "4, 2" } },
    .{ .q = "MATCH (n:Wf) WHERE n.k < 3 WITH n.k AS k RETURN k", .want = &.{ "1", "2" } },
    .{ .q = "MATCH (n:Wf) WHERE n.k < 3 WITH n.k AS k FOR x IN [k + 5] RETURN k, x", .want = &.{ "1, 6", "2, 7" } },
    .{ .q = "MATCH (n:Wf) WHERE n.k < 3 WITH n.k AS k WITH k WHERE k > 1 FOR x IN [k] RETURN x", .want = &.{"2"} },
    .{ .q = "MATCH (n:Wf) WITH n ORDER BY n.k DESC LIMIT 1 WITH n.k AS k FOR y IN [k] RETURN y", .want = &.{"4"} },
    .{ .q = "WITH 4 AS k MATCH (n:Wf {k: k}) WITH n.k AS q FOR y IN [q, 1] RETURN sum(y) AS s", .want = &.{"5"} },

    // The FOR of a later part reads every row that reaches it, once.
    .{ .q = "FOR x IN [1, 2] WITH x FOR y IN [1, 2] RETURN sum(y) AS s", .want = &.{"6"} },
    .{ .q = "FOR x IN [1, 2, 3] WITH x WITH x AS z WHERE z > 1 FOR y IN [z] RETURN count(*) AS c, sum(y) AS s", .want = &.{"2, 5"} },
    .{ .q = "FOR x IN [1, 2, 3] WITH x WITH x AS z FOR y IN [z] RETURN y ORDER BY y DESC LIMIT 1", .want = &.{"3"} },
    .{ .q = "FOR x IN [1, 2] WITH x WITH x AS z FOR y IN [1, 1] RETURN DISTINCT y", .want = &.{"1"} },
    .{ .q = "FOR i IN [1, 2] MATCH (n:Wf) WHERE n.k = i FOR y IN n.l RETURN count(*) AS c, sum(y) AS s", .want = &.{"3, 6"} },
    .{ .q = "FOR i IN [1, 2] MATCH (n:Wf) WHERE n.k = i FOR y IN n.l RETURN y ORDER BY y DESC LIMIT 1", .want = &.{"3"} },
    .{ .q = "FOR i IN [1, 2] MATCH (n:Wf) WHERE n.k = i WITH n, i FOR y IN n.l RETURN i, y", .want = &.{ "1, 1", "1, 2", "2, 3" } },
    .{ .q = "FOR i IN [1, 2] MATCH (n:Wf) WHERE n.k = i WITH sum(n.k) AS s FOR y IN [s] RETURN y", .want = &.{"3"} },
    .{ .q = "FOR i IN [1, 2] MATCH (n:Wf) WHERE n.k = i FOR y IN n.l MATCH (m:Wf) WHERE m.k = y RETURN i, y, m.k AS k", .want = &.{ "1, 1, 1", "1, 2, 2", "2, 3, 3" } },
    .{ .q = "FOR i IN [1, 2] MATCH (n:Wf) WHERE n.k = i FOR y IN n.l FOR z IN [y] MATCH (m:Wf) WHERE m.k = z RETURN sum(m.k) AS s", .want = &.{"6"} },
    .{ .q = "FOR i IN [1, 2] MATCH (n:Wf) FILTER n.k = i LET q = n.k + 10 FOR y IN [q] RETURN y", .want = &.{ "11", "12" } },
    .{ .q = "FOR i IN [1, 2] OPTIONAL MATCH (n:Wf) WHERE n.k = i + 2 FOR y IN [n.k, i] RETURN i, y", .want = &.{ "1, 3", "1, 1", "2, 4", "2, 2" } },

    // NEXT.
    .{ .q = "FOR x IN [1, 2] RETURN x NEXT FOR y IN [x, 5] RETURN x, y", .want = &.{ "1, 1", "1, 5", "2, 2", "2, 5" } },
    .{ .q = "FOR x IN [1, 2] RETURN sum(x) AS s NEXT FOR y IN [s, 5] RETURN y", .want = &.{ "3", "5" } },
    .{ .q = "FOR x IN [1, 2] RETURN x NEXT RETURN x + 1 AS z ORDER BY z DESC LIMIT 1 NEXT FOR y IN [z] RETURN y", .want = &.{"3"} },
    .{ .q = "FOR x IN [1, 2] RETURN x NEXT WITH x WHERE x > 1 FOR y IN [x] RETURN y", .want = &.{"2"} },

    // In a set operand, a CTE, an IN subquery and a CALL { }.
    .{ .q = "FOR x IN [3, 4] WITH x WHERE x > 3 FOR y IN [x] RETURN y UNION ALL RETURN 1 AS y", .want = &.{ "4", "1" } },
    .{ .q = "WITH c AS (FOR x IN [3, 4] WITH x WHERE x > 3 FOR y IN [x] RETURN y) RETURN size(c) AS s", .want = &.{"1"} },
    .{ .q = "FOR v IN [3, 4] FILTER v IN (FOR x IN [3, 4] WITH x WHERE x > 3 FOR y IN [x] RETURN y) RETURN v", .want = &.{"4"} },
    .{ .q = "CALL { FOR x IN [3, 4] WITH x WHERE x > 3 FOR y IN [x] RETURN y } RETURN y", .want = &.{"4"} },
};

/// What a FOR's rows write: the loops nest, FILTER, LET and the page (14.9)
/// stand between them, a MATCH between a FOR and the write is read for every
/// row before anything is written (14.1), and a RETURN answers with no row.
pub const written_after = [_]Case{
    .{ .q = "CREATE (:Ga {k: 1}), (:Ga {k: 2})" },
    // Nested, for every write.
    .{ .q = "FOR x IN [1, 2] FOR y IN [x, 9] CREATE (:Wn {x: x, y: y})" },
    .{ .q = "MATCH (n:Wn) RETURN n.x AS x, n.y AS y", .want = &.{ "1, 1", "1, 9", "2, 2", "2, 9" } },
    .{ .q = "FOR x IN [1, 2, 3] FILTER x > 1 FOR y IN [x, 3] LET z = x + y FOR u IN [z, 0] FILTER u > 5 INSERT (:Wt {u: u, y: y})" },
    .{ .q = "MATCH (n:Wt) RETURN n.u AS u, n.y AS y", .want = &.{ "6, 3", "6, 3" } },
    .{ .q = "FOR x IN [1, 2] FOR y IN [5, 5] MERGE (:Wm {x: x, y: y})" },
    .{ .q = "MATCH (n:Wm) RETURN n.x AS x, n.y AS y", .want = &.{ "1, 5", "2, 5" } },
    .{ .q = "FOR x IN [1, 2] FOR y IN [x * 10] MATCH (n:Ga {k: x}) SET n.v = y" },
    .{ .q = "MATCH (n:Ga) RETURN n.k AS k, n.v AS v", .want = &.{ "1, 10", "2, 20" } },
    .{ .q = "FOR x IN [1] FOR y IN [x + 1] MATCH (n:Ga {k: y}) REMOVE n.v" },
    .{ .q = "MATCH (n:Ga) RETURN n.k AS k, n.v AS v", .want = &.{ "1, 10", "2, null" } },
    .{ .q = "FOR x IN [1] FOR y IN [x] MATCH (n:Wm {x: y}) DELETE n" },
    .{ .q = "FOR x IN [1, 2] FOR y IN [x] MATCH (n:Wn {x: x, y: y}) DETACH DELETE n" },
    .{ .q = "MATCH (n:Wm) RETURN n.x AS x", .want = &.{"2"} },
    .{ .q = "MATCH (n:Wn) RETURN n.x AS x, n.y AS y", .want = &.{ "1, 9", "2, 9" } },
    .{ .q = "MATCH (n:Ga) FOR x IN [1, 2] FOR y IN [n.k + x] CREATE (:Wo {y: y})" },
    .{ .q = "WITH [7, 8] AS l FOR x IN l FOR y IN [x] CREATE (:Wo {y: y})" },
    .{ .q = "MATCH (n:Wo) RETURN n.y AS y", .want = &.{ "2", "3", "3", "4", "7", "8" } },
    .{ .q = "FOR x IN [1, 2] FOR y IN [x, 3] CREATE (n:Wr {y: y}) RETURN sum(n.y) AS s, count(*) AS c", .want = &.{"9, 4"} },
    .{ .q = "FOR x IN [1, 2] FOR y IN [x] CREATE (n:Wr {y: y}) RETURN x, n.y AS y ORDER BY y DESC LIMIT 1", .want = &.{"2, 2"} },
    .{ .q = "FOR x IN [1, 2] FOR y IN [5, 0] CREATE (:Wbad {v: 10 / y})", .code = "22012", .err = error.DivisionByZero },
    // ORDER BY and the page between the loops and before the write.
    .{ .q = "FOR x IN [3, 1, 2] ORDER BY x LIMIT 2 FOR y IN [x, 5] ORDER BY y DESC, x LIMIT 1 CREATE (:Wp {x: x, y: y})" },
    .{ .q = "FOR x IN [3, 1, 2] ORDER BY x DESC OFFSET 1 LET y = x * 2 FILTER y > 2 MERGE (:Wp {x: x, y: y})" },
    .{ .q = "MATCH (n:Wp) RETURN n.x AS x, n.y AS y", .want = &.{ "1, 5", "2, 4" } },
    .{ .q = "FOR x IN [1, 2] LIMIT 1 MATCH (n:Ga {k: x}) SET n.w = 1 RETURN n.k AS k", .want = &.{"1"} },
    // A FILTER between a MATCH and its write, with a FOR and without.
    .{ .q = "FOR x IN [1, 2] MATCH (n:Ga) FILTER n.k = x FILTER x > 1 CREATE (:Wf2 {k: n.k})", .want = &.{"1, 0"} },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Ga) WHERE n.k > 0 FILTER n.k < x MERGE (:Wf2 {k: n.k})" },
    .{ .q = "MATCH (n:Ga) FILTER n.k > 1 CREATE (:Wf2 {k: n.k + 10})", .want = &.{"1, 0"} },
    .{ .q = "MATCH (n:Ga) FILTER n.k > 1 MERGE (:Wf2 {k: n.k + 10})" },
    .{ .q = "MATCH (n:Wf2) RETURN n.k AS k", .want = &.{ "1", "2", "12" } },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Wf2) FILTER n.k = x AND x > 1 SET n.s = x" },
    .{ .q = "MATCH (n:Wf2) FILTER n.k > 9 SET n.s = 9" },
    .{ .q = "MATCH (n:Wf2) RETURN n.k AS k, n.s AS s", .want = &.{ "1, null", "2, 2", "12, 9" } },
    .{ .q = "FOR x IN [2] MATCH (n:Wf2) FILTER n.k = x REMOVE n.s" },
    .{ .q = "FOR x IN [1] MATCH (n:Wf2) FILTER n.k = x DELETE n" },
    .{ .q = "MATCH (n:Wf2) FILTER n.k > 9 DETACH DELETE n" },
    .{ .q = "MATCH (n:Wf2) RETURN n.k AS k, n.s AS s", .want = &.{"2, null"} },
    .{ .q = "FOR x IN [1] OPTIONAL MATCH (n:Ga {k: x}) FILTER n.k = 1 SET n.bad = 1", .code = "0A000", .err = error.WriteClauseNotApplied },
    .{ .q = "FOR x IN [1] MATCH (n:Ga {k: x}) LET z = 2 SET n.bad = z", .code = "0A000", .err = error.WriteClauseNotApplied },
    .{ .q = "MATCH (n:Ga) WHERE n.bad IS NOT NULL RETURN count(*) AS c", .want = &.{"0"} },
    // The RETURN of a write that no row reaches.
    .{ .q = "MATCH (n:Nope) FOR x IN [1] CREATE (:Wz) RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "MATCH (n:Nope) FOR x IN [1] CREATE (:Wz) RETURN sum(x) AS s, count(*) AS c", .want = &.{"null, 0"} },
    .{ .q = "MATCH (n:Nope) FOR x IN [1] CREATE (:Wz) RETURN x" },
    .{ .q = "MATCH (n:Nope) WITH n.k AS k FOR x IN [1] CREATE (:Wz) RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "WITH 1 AS a WHERE a > 5 FOR x IN [1] CREATE (:Wz) RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "FOR x IN [] CREATE (:Wz) RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "FOR x IN [1] FOR y IN [] CREATE (:Wz) RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "FOR x IN [] MATCH (n:Ga) SET n.bad = 1 RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "FOR x IN [1] MATCH (n:Nope) SET n.bad = 1 RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "MATCH (n:Wz) RETURN count(*) AS c", .want = &.{"0"} },
    // Matched before written.
    .{ .q = "CREATE (:Gm {k: 0})" },
    .{ .q = "FOR x IN [1, 2, 3] MATCH (n:Gm) CREATE (:Gm {k: x}) RETURN count(*) AS c", .want = &.{"3"} },
    .{ .q = "MATCH (n:Gm) RETURN n.k AS k", .want = &.{ "0", "1", "2", "3" } },
    .{ .q = "MATCH (n:Gm) CREATE (:Gm {k: n.k + 10})", .want = &.{"4, 0"} },
    .{ .q = "MATCH (n:Gm) RETURN count(*) AS c", .want = &.{"8"} },
    .{ .q = "MATCH (n:Gm) FOR x IN [1, 2] CREATE (:Gm {k: 99})" },
    .{ .q = "MATCH (n:Gm) RETURN count(*) AS c", .want = &.{"24"} },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Gm {k: 99}) DELETE n RETURN count(*) AS c", .want = &.{"32"} },
    .{ .q = "FOR x IN [0, 1] MATCH (n:Gm {k: x}) SET n.k = 1 RETURN count(*) AS c", .want = &.{"2"} },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Gm {k: 2}) SET n.t = coalesce(n.t, 0) + x" },
    .{ .q = "MATCH (n:Gm {k: 2}) RETURN n.t AS t", .want = &.{"3"} },
    .{ .q = "FOR x IN [5, 5, 6] MATCH (n:Gm {k: 2}) MERGE (:Gm {k: x})" },
    .{ .q = "MATCH (n:Gm) WHERE n.k = 5 OR n.k = 6 RETURN n.k AS k", .want = &.{ "5", "6" } },
    .{ .q = "FOR x IN [1, 2] MATCH (a:Gm {k: 5}), (b:Gm {k: 6}) CREATE (a)-[:Ge {w: x}]->(b)", .want = &.{"0, 2"} },
    .{ .q = "FOR x IN [3, 4] MATCH (a:Gm)-[:Ge]->(b:Gm) CREATE (a)-[:Ge {w: x}]->(b) RETURN count(*) AS c", .want = &.{"4"} },
    .{ .q = "MATCH (:Gm)-[e:Ge]->(:Gm) RETURN e.w AS w", .want = &.{ "1", "2", "3", "3", "4", "4" } },
    // A body that reads nothing of the FOR's still runs for every row.
    .{ .q = "CREATE (:Wl {k: 1, c: 0}), (:Wl {k: 2, c: 0})" },
    .{ .q = "FOR x IN [1, 2, 3] MATCH (n:Wl {k: 1}) SET n.c = n.c + 1" },
    .{ .q = "FOR x IN [1, 2, 3] MATCH (n:Wl {k: 1}) SET n.d = 5" },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Wl {k: 1}) REMOVE n.none RETURN count(*) AS c", .want = &.{"2"} },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Wl {k: 1}) MERGE (m:Wl {k: 9}) ON CREATE SET m.c = 0 ON MATCH SET m.c = m.c + 1" },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Wl {k: 2}) DELETE n" },
    .{ .q = "MATCH (n:Wl) RETURN n.k AS k, n.c AS c, n.d AS d", .want = &.{ "1, 3, 5", "9, 1, null" } },
    // SET clauses in order; a CREATE on both sides of a DELETE; a WITH.
    .{ .q = "FOR x IN [1, 2] MATCH (n:Ga {k: x}) SET n.a = x SET n.b = n.a + 1" },
    .{ .q = "MATCH (n:Ga) RETURN n.a AS a, n.b AS b", .want = &.{ "1, 2", "2, 3" } },
    .{ .q = "FOR x IN [1] MATCH (n:Ga) CREATE (:Wbad) DELETE n CREATE (:Wbad)", .code = "0A000", .err = error.WriteClauseNotApplied },
    .{ .q = "FOR x IN [1, 2] WITH x WHERE x > 1 CREATE (:Wbad {k: x})", .code = "0A000", .err = error.WriteClauseNotApplied },
    .{ .q = "MATCH (n:Wbad) RETURN count(*) AS c", .want = &.{"0"} },
};

/// CALL { } and `RETURN *` after a FOR, EXISTS { FOR .. }, names bound twice,
/// and a list whose first element is in parentheses.
pub const subquery_and_star = [_]Case{
    .{ .q = "FOR x IN [1, 2] CALL { WITH x RETURN x * 2 AS y } RETURN x, y", .want = &.{ "1, 2", "2, 4" } },
    .{ .q = "FOR x IN [1, 2] CALL { WITH x RETURN x * 2 AS y } RETURN sum(y) AS s", .want = &.{"6"} },
    .{ .q = "FOR x IN [1, 2] CALL { WITH x RETURN x * 2 AS y } WITH x, y WHERE y > 2 RETURN x", .want = &.{"2"} },
    .{ .q = "FOR x IN [1, 2] CALL { WITH x RETURN x * 2 AS y } RETURN *", .want = &.{ "1, 2", "2, 4" } },
    .{ .q = "FOR x IN [1, 2] CALL { WITH x MATCH (n:Wf) WHERE n.k > x RETURN count(*) AS c } RETURN x, c", .want = &.{ "1, 3", "2, 2" } },
    .{ .q = "FOR x IN [1, 2, 9] CALL { WITH x MATCH (n:Wf {k: x}) RETURN n.k AS k } RETURN x, k ORDER BY x DESC", .want = &.{ "2, 2", "1, 1" }, .ordered = true },
    .{ .q = "FOR x IN [1, 2] CALL { WITH x FOR y IN [x, 0] RETURN y } RETURN x, y", .want = &.{ "1, 1", "1, 0", "2, 2", "2, 0" } },
    .{ .q = "FOR x IN [1, 2] CALL { WITH x FOR y IN [x, 0] RETURN y ORDER BY y LIMIT 1 } RETURN x, y", .want = &.{ "1, 0", "2, 0" } },
    .{ .q = "FOR x IN [1, 2] CALL { RETURN 7 AS y } RETURN x, y", .want = &.{ "1, 7", "2, 7" } },
    .{ .q = "FOR x IN [] CALL { WITH x RETURN x AS y } RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "FOR x IN [1] FOR z IN [x, 5] CALL { WITH z RETURN z + 1 AS y } RETURN x, z, y", .want = &.{ "1, 1, 2", "1, 5, 6" } },
    .{ .q = "FOR x IN [1] CALL { WITH x CREATE (:Wbad {k: x}) RETURN 1 AS y } RETURN y", .code = "0A000", .err = error.WriteClauseNotApplied },
    .{ .q = "MATCH (n:Wbad) RETURN count(*) AS c", .want = &.{"0"} },
    // What a FOR's MATCH passes on to the FOR after it.
    .{ .q = "FOR x IN [1, 2] MATCH (n:Wf {k: x}) FOR y IN [x, 7] MATCH (m:Wf {k: y}) FOR z IN [0] RETURN x, n.k AS nk, y, m.k AS mk, z", .want = &.{ "1, 1, 1, 1, 0", "2, 2, 2, 2, 0" } },
    .{ .q = "WITH 5 AS a FOR x IN [1] MATCH (n:Wf {k: x}) FOR y IN [x] RETURN a, x, y", .want = &.{"5, 1, 1"} },
    .{ .q = "FOR x IN [1] MATCH (n:Wf {k: x}) LET q = 4 FILTER q > x FOR y IN [q] RETURN x, y", .want = &.{"1, 4"} },
    .{ .q = "FOR x IN [1] MATCH (n:Wf {k: x}) WITH n FOR y IN [2] RETURN x", .code = "42000", .err = error.VariableNotInScope },
    .{ .q = "FOR x IN [1] MATCH (n:Wf {k: x}) FOR x IN [2] RETURN x", .code = "42000", .err = error.VariableAlreadyBound },
    // RETURN *: every variable, in the order the statement binds them.
    .{ .q = "FOR x IN [1, 2] RETURN *", .want = &.{ "1", "2" } },
    .{ .q = "FOR x IN [1, 1, 2] RETURN DISTINCT * ORDER BY x DESC", .want = &.{ "2", "1" }, .ordered = true },
    .{ .q = "FOR x IN [1, 2] WITH OFFSET o FOR y IN [x + 5] LET z = 9 RETURN *", .want = &.{ "1, 0, 6, 9", "2, 1, 7, 9" } },
    .{ .q = "WITH 4 AS a FOR x IN [1, 2] RETURN *", .want = &.{ "4, 1", "4, 2" } },
    .{ .q = "FOR x IN [1, 2] WITH x, x + 1 AS y RETURN *", .want = &.{ "1, 2", "2, 3" } },
    .{ .q = "FOR x IN [1, 2] RETURN x, x + 1 AS y NEXT RETURN *", .want = &.{ "1, 2", "2, 3" } },
    .{ .q = "MATCH (n:Wf) WHERE n.k < 3 WITH n.k AS k FOR x IN [k + 5] RETURN *", .want = &.{ "1, 6", "2, 7" } },
    // EXISTS { FOR .. } (19.4).
    .{ .q = "FOR v IN [0, 1, 2] FILTER EXISTS { FOR i IN [1, 2] FILTER i > v RETURN i } RETURN v", .want = &.{ "0", "1" } },
    .{ .q = "FOR v IN [0, 1, 2] FILTER NOT EXISTS { FOR i IN [1, 2] FILTER i > v RETURN i } RETURN v", .want = &.{"2"} },
    .{ .q = "MATCH (n:Wf) WHERE EXISTS { FOR i IN n.l MATCH (m:Wf {k: i}) RETURN m } RETURN n.k AS k", .want = &.{ "1", "2" } },
    .{ .q = "MATCH (n:Wf) WHERE EXISTS { FOR i IN n.l FOR j IN [i] LET q = j RETURN q LIMIT 1 } AND n.k > 1 RETURN n.k AS k", .want = &.{"2"} },
    .{ .q = "FOR v IN [1] FILTER EXISTS { FOR i IN [] RETURN i } RETURN v" },
    .{ .q = "FOR v IN [1] FILTER EXISTS { FOR i IN [1] } RETURN v", .code = "42000", .err = error.UnexpectedToken },
    .{ .q = "FOR v IN [1] FILTER EXISTS { FOR i IN [1] RETURN i UNION RETURN 2 AS i } RETURN v", .code = "0A000", .err = error.UnsupportedQueryShape },
    .{ .q = "FOR i IN [1] LET $p = 2 RETURN i", .code = "0A000", .err = error.UnsupportedQueryShape },
    // A FOR defines new variables.
    .{ .q = "FOR x IN [1] FOR x IN [2] RETURN x", .code = "42000", .err = error.UnexpectedToken },
    .{ .q = "FOR x IN [1] FOR y IN [2] WITH OFFSET x RETURN x", .code = "42000", .err = error.UnexpectedToken },
    .{ .q = "WITH 1 AS x FOR x IN [2] RETURN x", .code = "42000", .err = error.VariableAlreadyBound },
    .{ .q = "MATCH (n:Wf) FOR n IN [2] RETURN n", .code = "42000", .err = error.VariableAlreadyBound },
    .{ .q = "FOR x IN [1] WITH x FOR y IN [2] LET x = 3 RETURN x", .code = "42000", .err = error.VariableAlreadyBound },
    .{ .q = "FOR x IN [1] WITH x AS y FOR x IN [2] RETURN x, y", .want = &.{"2, 1"} },
    // A list, not a pattern comprehension.
    .{ .q = "RETURN size([(1 + 2), 3]) AS s", .want = &.{"2"} },
    .{ .q = "FOR x IN [(1 + 2), (4), (5) - 1] RETURN x", .want = &.{ "3", "4", "4" } },
    .{ .q = "FOR x IN [(1)] FOR y IN [(x)] FOR z IN [(y) + 1, (x + y) * 2] RETURN y, z", .want = &.{ "1, 2", "1, 4" } },
    .{ .q = "RETURN size([(n:Wf) | n.k]) AS s", .want = &.{"4"} },
    .{ .q = "RETURN size([(n:Wf) WHERE n.k > 1 | n.k]) AS s", .want = &.{"3"} },
};

/// A procedure CALL in any part: over every row that reaches it. And parts
/// with a clause that the executor of their shape does not apply.
pub const call_over_rows = [_]Case{
    .{ .q = "FOR x IN [1, 2] MATCH (n:Wf {k: x}) CALL db.labels() YIELD label FILTER label = 'Wf' RETURN n.k AS k, label", .want = &.{ "1, 'Wf'", "2, 'Wf'" } },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Wf {k: x}) WITH n.k AS k CALL db.labels() YIELD label FILTER label = 'Wf' RETURN k, label", .want = &.{ "1, 'Wf'", "2, 'Wf'" } },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Wf {k: x}) CALL db.labels() YIELD label AS l FILTER l = 'Wh' AND x > 1 RETURN x, l", .want = &.{"2, 'Wh'"} },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Wf {k: x}) CALL db.labels() YIELD label FILTER label = 'Wf' RETURN count(*) AS c, sum(n.k) AS s", .want = &.{"2, 3"} },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Wf {k: x}) CALL db.labels() YIELD label FILTER label = 'Wf' RETURN label, count(*) AS c GROUP BY label", .want = &.{"'Wf', 2"} },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Wf {k: x}) CALL db.labels() YIELD label FILTER label = 'Wf' RETURN n.k AS k ORDER BY k DESC LIMIT 1", .want = &.{"2"} },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Wf {k: x}) CALL db.labels() YIELD label FILTER label = 'Wf' RETURN DISTINCT label", .want = &.{"'Wf'"} },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Wf {k: x}) WITH n.k AS k CALL db.labels() YIELD label FILTER label = 'Wf' RETURN *", .want = &.{ "1, 'Wf'", "2, 'Wf'" } },
    .{ .q = "FOR x IN [] MATCH (n:Wf {k: x}) CALL db.labels() YIELD label RETURN n.k AS k, label" },
    .{ .q = "FOR x IN [] MATCH (n:Wf {k: x}) CALL db.labels() YIELD label RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Wh {k: x}) CALL algo.bfs.stream(n) YIELD path RETURN DISTINCT x", .want = &.{ "1", "2" } },
    .{ .q = "FOR x IN [1, 2] CALL db.labels() YIELD label FILTER label = 'Wf' RETURN x, label", .want = &.{ "1, 'Wf'", "2, 'Wf'" } },
    .{ .q = "FOR x IN [1, 2] WITH x + 1 AS y CALL db.labels() YIELD label FILTER label = 'Wf' RETURN y, label", .want = &.{ "2, 'Wf'", "3, 'Wf'" } },
    .{ .q = "FOR x IN [1, 2] LET y = x + 1 CALL db.labels() YIELD label FILTER label = 'Wf' RETURN y, label", .want = &.{ "2, 'Wf'", "3, 'Wf'" } },
    .{ .q = "MATCH (n:Wf {k: 1}) WITH n MATCH (m:Wf {k: 2}) CALL db.labels() YIELD label FILTER label = 'Wf' RETURN n.k AS a, m.k AS b, label", .want = &.{"1, 2, 'Wf'"} },
    .{ .q = "MATCH (n:Wf {k: 1}) WITH n.k AS k CALL db.labels() YIELD label FILTER label = 'Wf' RETURN k, label", .want = &.{"1, 'Wf'"} },
    .{ .q = "WITH 1 AS x MATCH (n:Wf {k: x}) CALL db.labels() YIELD label FILTER label = 'Wf' RETURN x, n.k AS k, label", .want = &.{"1, 1, 'Wf'"} },
    .{ .q = "WITH 1 AS x CALL db.labels() YIELD label FILTER label = 'Wf' RETURN x, label", .want = &.{"1, 'Wf'"} },
    .{ .q = "WITH 1 AS x WITH x + 1 AS y CALL db.labels() YIELD label FILTER label = 'Wf' RETURN y, label", .want = &.{"2, 'Wf'"} },
    .{ .q = "WITH 5 AS x WHERE x > 6 RETURN x" },
    .{ .q = "WITH 5 AS x RETURN count(*) AS c, sum(x) AS s", .want = &.{"1, 5"} },
    .{ .q = "WITH 5 AS x LET y = x + 1 RETURN x, y", .want = &.{"5, 6"} },
    .{ .q = "WITH 5 AS x RETURN x, count(*) AS c GROUP BY x", .want = &.{"5, 1"} },
    .{ .q = "WITH 5 AS x LET y = x + 1 WITH y + 1 AS z RETURN z", .want = &.{"7"} },
    .{ .q = "FOR x IN [1, 2] WITH x + 1 AS y CALL { WITH y RETURN y * 10 AS z } RETURN y, z", .want = &.{ "2, 20", "3, 30" } },
    .{ .q = "FOR x IN [1] CALL { RETURN 2 AS y } WITH * FOR z IN [y, 7] RETURN x, z", .want = &.{ "1, 2", "1, 7" } },
    .{ .q = "FOR x IN [1, 1, 2] CALL { RETURN 2 AS y } WITH DISTINCT x, y RETURN x, y", .want = &.{ "1, 2", "2, 2" } },
    .{ .q = "WITH 1 AS x WHERE x > 1 MATCH (n:Wf) RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "WITH count(*) AS c MATCH (n:Wf {k: 1}) RETURN c, n.k AS k", .want = &.{"1, 1"} },
    // A YIELD of a column the procedure does not return, and an alias.
    .{ .q = "FOR x IN [1] CALL db.labels() YIELD nope RETURN nope", .code = "42000", .err = error.VariableNotInScope },
    .{ .q = "FOR x IN [1] CALL db.labels() YIELD label, nope AS l RETURN x", .code = "42000", .err = error.VariableNotInScope },
    .{ .q = "FOR x IN [1] MATCH (n:Wf {k: x}) CALL db.labels() YIELD nope RETURN nope", .code = "42000", .err = error.VariableNotInScope },
    .{ .q = "MATCH (n:Wh {k: 1}) CALL algo.bfs.stream(n) YIELD nope RETURN nope", .code = "42000", .err = error.VariableNotInScope },
    .{ .q = "CALL db.labels() YIELD nope RETURN nope", .code = "42000", .err = error.VariableNotInScope },
    .{ .q = "FOR x IN [1, 2] CALL db.labels() YIELD label FILTER label = 'Wf' RETURN *", .want = &.{ "1, 'Wf'", "2, 'Wf'" } },
    .{ .q = "WITH 3 AS x FOR y IN [x, 4] CALL db.labels() YIELD label AS l FILTER l = 'Wf' RETURN *", .want = &.{ "3, 3, 'Wf'", "3, 4, 'Wf'" } },
    .{ .q = "CALL db.labels() YIELD nope", .code = "42000", .err = error.VariableNotInScope },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Wh {k: x}) CALL algo.bfs.stream(n) YIELD path AS p RETURN DISTINCT x, CASE WHEN p IS NULL THEN 1 ELSE 0 END AS missing", .want = &.{ "1, 0", "2, 0" } },
    // A WITH of constants: its WHERE and its page are its own.
    .{ .q = "WITH 5 AS x SELECT x", .want = &.{"5"} },
    .{ .q = "WITH 5 AS x SELECT DISTINCT x", .want = &.{"5"} },
    .{ .q = "WITH 5 AS x WHERE x > 1 SELECT DISTINCT x + 1 AS y", .want = &.{"6"} },
    .{ .q = "WITH 5 AS x WHERE x > 6 SELECT DISTINCT x" },
    .{ .q = "WITH 5 AS x SELECT count(*) AS c, sum(x) AS s", .want = &.{"1, 5"} },
    .{ .q = "WITH 5 AS x SELECT x UNION ALL WITH 6 AS x SELECT x", .want = &.{ "5", "6" } },
    .{ .q = "WITH 5 AS x SELECT x ORDER BY x LIMIT 1", .want = &.{"5"} },
    .{ .q = "WITH 1 AS one SELECT 2 AS two MATCH (n:Wf {k: 1}) RETURN two, n.k AS k", .code = "0A000", .err = error.UnsupportedQueryShape },
    .{ .q = "SELECT 2 AS two MATCH (n:Wf {k: 1}) RETURN two, n.k AS k", .code = "42000", .err = error.UnexpectedToken },
    .{ .q = "WITH 1 AS one SELECT 2 AS two MATCH (n:Wf {k: 1}) SET n.x = 1", .code = "0A000", .err = error.WriteClauseNotApplied },
    .{ .q = "MATCH (n:Wf) WHERE n.x IS NOT NULL RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "WITH 1 AS c LIMIT 0 WITH count(*) AS n RETURN n", .want = &.{"0"} },
    .{ .q = "WITH 1 AS c SKIP 1 WITH count(*) AS n RETURN n", .want = &.{"0"} },
    .{ .q = "WITH 1 AS c LIMIT 1 WITH count(*) AS n RETURN n", .want = &.{"1"} },
    .{ .q = "WITH 1 AS c LIMIT 0 WITH c RETURN c" },
    .{ .q = "WITH 1 AS c LIMIT 1 WITH [c, 2] AS l FOR x IN l RETURN x", .want = &.{ "1", "2" } },
    .{ .q = "WITH 1 AS c WHERE c > 0 WITH c + 1 AS d RETURN d", .want = &.{"2"} },
    .{ .q = "WITH 1 AS c WHERE c > 0 WITH DISTINCT c RETURN c", .want = &.{"1"} },
    .{ .q = "WITH 1 AS c WHERE c > 0 WITH count(*) AS n RETURN n", .want = &.{"1"} },
    .{ .q = "WITH 1 AS c WHERE c > 1 WITH count(*) AS n RETURN n", .want = &.{"0"} },
    .{ .q = "WITH 1 AS c WHERE c > 0 RETURN c NEXT RETURN c + 1 AS d", .want = &.{"2"} },
    .{ .q = "WITH 1 AS c WHERE c > 0 WITH c MATCH (n:Wf {k: 1}) RETURN c, n.k AS k", .want = &.{"1, 1"} },
    .{ .q = "MATCH (n:Wf) WITH n.k AS k WITH k AS j WHERE j > 2 WITH sum(j) AS s RETURN s", .want = &.{"7"} },
    .{ .q = "MATCH (n:Wf) WITH n.k AS k WITH k AS j ORDER BY j DESC LIMIT 1 WITH sum(j) AS s RETURN s", .want = &.{"4"} },
    .{ .q = "FOR x IN [1, 2, 3] WITH x WITH x + 1 AS y WHERE y > 2 WITH count(*) AS n RETURN n", .want = &.{"2"} },
    .{ .q = "FOR x IN [2, 1, 1] SELECT DISTINCT x", .want = &.{ "1", "2" } },
    .{ .q = "FOR x IN [2, 1, 1] SELECT DISTINCT x ORDER BY x DESC LIMIT 1", .want = &.{"2"} },
};

/// A name that a CALL returns or yields and that is already bound.
pub const rebound_by_call = [_]Case{
    .{ .q = "FOR x IN [1, 2] CALL { WITH x RETURN 5 AS x } RETURN x", .code = "42000", .err = error.VariableAlreadyBound },
    .{ .q = "FOR x IN [1, 2] CALL { WITH x RETURN x } RETURN x", .code = "42000", .err = error.VariableAlreadyBound },
    .{ .q = "FOR x IN [1, 2] CALL { WITH x RETURN 7 AS y, x } RETURN y", .code = "42000", .err = error.VariableAlreadyBound },
    .{ .q = "FOR label IN [1] MATCH (n:Wf) CALL db.labels() YIELD label RETURN label", .code = "42000", .err = error.VariableAlreadyBound },
    .{ .q = "MATCH (n:Wf) CALL db.labels() YIELD label AS n RETURN n", .code = "42000", .err = error.VariableAlreadyBound },
    .{ .q = "FOR x IN [1, 2] CALL { WITH x RETURN 5 AS y } RETURN x, y", .want = &.{ "1, 5", "2, 5" } },
};

/// ISO/IEC 39075:2024 14.11: a grouping over no rows has no group.
pub const grouped_over_nothing = [_]Case{
    .{ .q = "FOR x IN [] WITH x AS g, count(*) AS c RETURN g, c" },
    .{ .q = "MATCH (n:Nope) WITH n.k AS g, count(*) AS c RETURN g, c" },
    .{ .q = "MATCH (n:Nope) WITH n, count(*) AS c RETURN c" },
    .{ .q = "MATCH (n:Nope) RETURN n.k AS g, count(*) AS c GROUP BY g" },
    .{ .q = "FOR x IN [] WITH x AS g, count(*) AS c FOR y IN [1, 2] RETURN y" },
    .{ .q = "FOR x IN [] WITH count(*) AS c RETURN c", .want = &.{"0"} },
    .{ .q = "MATCH (n:Nope) WITH count(*) AS c, 7 AS k RETURN c, k", .want = &.{"0, 7"} },
    .{ .q = "FOR x IN [3, 3] WITH x AS g, count(*) AS c RETURN g, c", .want = &.{"3, 2"} },
};

/// ISO/IEC 39075:2024 13.2: INSERT after a MATCH, and what a CALL { } after a
/// FOR may not be followed by.
pub const insert_after_match = [_]Case{
    .{ .q = "MATCH (n:Wf) WHERE n.k < 3 INSERT (:Wi {k: n.k})", .want = &.{"2, 0"} },
    .{ .q = "FOR x IN [3, 4] MATCH (n:Wf {k: x}) INSERT (:Wi {k: x})", .want = &.{"2, 0"} },
    .{ .q = "MATCH (n:Wf) WITH n.k AS k WHERE k > 3 INSERT (:Wi {k: k + 1})", .want = &.{"1, 0"} },
    .{ .q = "MATCH (a:Wi {k: 1}), (b:Wi {k: 2}) INSERT (a)-[:WJ]->(b) INSERT (:Wi {k: 6})", .want = &.{"1, 1"} },
    .{ .q = "MATCH (n:Wi) RETURN n.k AS k", .want = &.{ "1", "2", "3", "4", "5", "6" } },
    .{ .q = "MATCH (a:Wi)-[:WJ]->(b:Wi) RETURN a.k AS a, b.k AS b", .want = &.{"1, 2"} },
    .{ .q = "FOR x IN [1] CALL { RETURN 2 AS y } FOR z IN [y] RETURN z", .code = "0A000", .err = error.UnsupportedQueryShape },
    .{ .q = "FOR x IN [1] CALL { RETURN 2 AS y } INSERT (:Bad {k: y})", .code = "0A000", .err = error.UnsupportedQueryShape },
    .{ .q = "FOR x IN [1] CALL { RETURN 2 AS y } CREATE (:Bad {k: y})", .code = "0A000", .err = error.UnsupportedQueryShape },
    .{ .q = "FOR x IN [1] CALL { RETURN 2 AS y } MERGE (:Bad {k: y})", .code = "0A000", .err = error.UnsupportedQueryShape },
};

/// Every write over a relationship, node or path that the MATCH after a FOR
/// names, for one row, several, and one element in more than one row. A write
/// after a MATCH that names a path is refused, with or without a FOR.
pub const named_writes = [_]Case{
    .{ .q = "CREATE (:Na {k: 1})-[:NR {w: 1}]->(:Nb {k: 1}), (:Na {k: 2})-[:NR {w: 2}]->(:Nb {k: 2})" },
    .{ .q = "FOR x IN [2] MATCH (n:Na {k: x})-[r:NR]->(m:Nb) SET m.u = x" },
    .{ .q = "FOR x IN [1, 2, 2] MATCH (n:Na {k: x})-[r:NR]->(m:Nb) SET r.u = x * 10" },
    .{ .q = "FOR x IN [1, 2, 2] MATCH (n:Na {k: x})-[r:NR]->(m:Nb) SET m.v = r.u SET r.v = n.k + x" },
    .{ .q = "FOR x IN [1, 2] MATCH p = (n:Na {k: x})-[r:NR]->(m:Nb) SET r.p = length(p)", .code = "0A000", .err = error.WriteClauseNotApplied },
    .{ .q = "FOR x IN [1, 2, 1] MATCH p = (n:Na {k: x})-[:NR]->(m:Nb) SET m.p = size(nodes(p)) + x", .code = "0A000", .err = error.WriteClauseNotApplied },
    .{ .q = "MATCH (n:Na)-[r:NR]->(m:Nb) RETURN n.k AS k, r.u AS ru, r.v AS rv, m.u AS mu, m.v AS mv", .want = &.{ "1, 10, 2, null, 10", "2, 20, 4, 2, 20" } },
    .{ .q = "FOR x IN [1, 2, 2] MATCH (n:Na {k: x})-[r:NR]->(m:Nb) SET r.c = coalesce(r.c, 0) + 1 RETURN x, r.c AS c, m.k AS k", .want = &.{ "1, 1, 1", "2, 2, 2", "2, 2, 2" } },
    .{ .q = "FOR x IN [1, 2] MATCH p = (n:Na {k: x})-[r:NR]->(m:Nb) SET r.c = 7 RETURN length(p) AS l, r.c AS c", .code = "0A000", .err = error.WriteClauseNotApplied },
    .{ .q = "FOR x IN [2] MATCH (n:Na {k: x})-[r:NR]->(m:Nb) REMOVE r.c" },
    .{ .q = "MATCH (:Na)-[r:NR]->(:Nb) RETURN r.w AS w, r.c AS c", .want = &.{ "1, 1", "2, null" } },

    .{ .q = "FOR x IN [2] MATCH (n:Na {k: x})-[r:NR]->(m:Nb) CREATE (:Nc {k: 1, w: r.w})", .want = &.{"1, 0"} },
    .{ .q = "FOR x IN [1, 2, 2] MATCH (n:Na {k: x})-[r:NR]->(m:Nb) CREATE (n)-[:NS {w: r.w}]->(m)", .want = &.{"0, 3"} },
    .{ .q = "FOR x IN [1, 2] MATCH p = (n:Na {k: x})-[r:NR]->(m:Nb) CREATE (:Nc {k: 2, w: r.w + length(p)})", .code = "0A000", .err = error.WriteClauseNotApplied },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Na {k: x})-[r:NR]->(m:Nb) CREATE (c:Nc {k: 3, w: r.w}) RETURN r.w AS w, c.w AS cw, m.k AS k", .want = &.{ "1, 1, 1", "2, 2, 2" } },
    .{ .q = "FOR x IN [2] MATCH (n:Na {k: x})-[r:NR]->(m:Nb) INSERT (:Nc {k: 4, w: r.w})", .want = &.{"1, 0"} },
    .{ .q = "FOR x IN [1, 2, 2] MATCH (n:Na {k: x})-[r:NR]->(m:Nb) INSERT (m)-[:NI {w: r.w}]->(n)", .want = &.{"0, 3"} },
    .{ .q = "FOR x IN [1, 2] MATCH p = (n:Na {k: x})-[r:NR]->(m:Nb) INSERT (:Nc {k: 5, w: r.w + length(p)})", .code = "0A000", .err = error.WriteClauseNotApplied },
    .{ .q = "FOR x IN [2] MATCH (n:Na {k: x})-[r:NR]->(m:Nb) MERGE (:Nc {k: 6, w: r.w})" },
    .{ .q = "FOR x IN [1, 2, 2] MATCH (n:Na {k: x})-[r:NR]->(m:Nb) MERGE (:Nc {k: 6, w: r.w})" },
    .{ .q = "FOR x IN [1, 2, 2] MATCH (n:Na {k: x})-[r:NR]->(m:Nb) MERGE (n)-[:NM]->(m)" },
    .{ .q = "FOR x IN [1, 2] MATCH p = (n:Na {k: x})-[r:NR]->(m:Nb) MERGE (:Nc {k: 7, w: r.w + length(p)})", .code = "0A000", .err = error.WriteClauseNotApplied },
    .{ .q = "MATCH (n:Nc) RETURN n.k AS k, n.w AS w", .want = &.{ "1, 2", "3, 1", "3, 2", "4, 2", "6, 1", "6, 2" } },
    .{ .q = "MATCH (:Na)-[r:NS]->(:Nb) RETURN r.w AS w", .want = &.{ "1", "2", "2" } },
    .{ .q = "MATCH (:Nb)-[r:NI]->(:Na) RETURN r.w AS w", .want = &.{ "1", "2", "2" } },
    .{ .q = "MATCH (n:Na)-[:NM]->(:Nb) RETURN n.k AS k", .want = &.{ "1", "2" } },

    // A property that reads a variable, in a pattern with a hop and more.
    .{ .q = "FOR x IN [1, 2] MATCH (n:Na {k: x})-[r:NR]->(m:Nb), (o:Nb {k: x}) RETURN x, n.k AS a, o.k AS b", .want = &.{ "1, 1, 1", "2, 2, 2" } },
    .{ .q = "MATCH (n:Na)-[r:NR]->(m:Nb), (o:Nb {k: n.k}) RETURN n.k AS a, o.k AS b", .want = &.{ "1, 1", "2, 2" } },
    .{ .q = "MATCH (n:Na)-[r:NR]->(m:Nb), (o:Nb {k: n.k + 1}) WHERE m.k < 9 RETURN n.k AS a, o.k AS b", .want = &.{"1, 2"} },
    .{ .q = "MATCH (n:Na)-[r:NR]->(m:Nb), (:Nb {k: n.k}) RETURN count(*) AS c", .want = &.{"2"} },
    .{ .q = "MATCH (n:Na)-[r:NR]->(m:Nb), (:Na {k: n.k})-[:NR]->(:Nb {k: m.k}) RETURN n.k AS k, r.w AS w", .want = &.{ "1, 1", "2, 2" } },
    .{ .q = "MATCH (n:Na)-[:NR]->(m:Nb {k: n.k}) RETURN n.k AS a, m.k AS b", .want = &.{ "1, 1", "2, 2" } },
    .{ .q = "MATCH (n:Na)-[:NR]->(m:Nb {k: n.k + 1}) RETURN n.k AS a, m.k AS b" },
    .{ .q = "MATCH (n:Na)-[:NR]->(m:Nb)<-[:NR]-(o:Na {k: m.k}) RETURN n.k AS a, o.k AS b", .want = &.{ "1, 1", "2, 2" } },
    .{ .q = "MATCH (n:Na)-[r:NR {w: n.k}]->(m:Nb) RETURN n.k AS a, m.k AS b", .want = &.{ "1, 1", "2, 2" } },
    .{ .q = "MATCH (n:Na)-[:NR {w: n.k + 1}]->(m:Nb) RETURN n.k AS a" },
    .{ .q = "MATCH p = (n:Na)-[:NR]->(:Nb {k: n.k}) RETURN n.k AS k, length(p) AS l", .want = &.{ "1, 1", "2, 1" } },
    .{ .q = "MATCH (n:Na)-[:NR]->(m:Nb {k: n.k}) WITH n.k AS k, count(*) AS c RETURN k, c", .want = &.{ "1, 1", "2, 1" } },
    .{ .q = "MATCH (n:Na) OPTIONAL MATCH (n)-[:NR]->(m:Nb {k: n.k}) RETURN n.k AS a, m.k AS b", .want = &.{ "1, 1", "2, 2" } },
    .{ .q = "FOR x IN [1] MATCH (n:Na)-[:NR]->(m:Nb {k: n.k}) SET m.p = n.k + x" },
    .{ .q = "MATCH (m:Nb) RETURN m.p AS p", .want = &.{ "2", "3" } },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Na {k: x})-[r:NR]->(m:Nb) MATCH (o:Nb {k: x}) SET o.o = r.w" },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Na {k: x})-[r:NR]->(m:Nb), (o:Nb {k: n.k}) SET r.o = o.k" },
    .{ .q = "MATCH (:Na)-[r:NR]->(m:Nb) RETURN m.o AS o, r.o AS ro", .want = &.{ "1, 1", "2, 2" } },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Na {k: x})-[r:NR]->(m:Nb), (o:Nb {k: x}) CREATE (:Ne {a: n.k, b: o.k})", .want = &.{"2, 0"} },

    // The element reaches the write through a WITH, a list or another part.
    .{ .q = "FOR x IN [1, 2] MATCH (n:Na {k: x})-[r:NR]->(m:Nb) WITH r, m SET m.t = r.w" },
    .{ .q = "MATCH (n:Na)-[r:NR]->(m:Nb) FOR x IN [1, 2] CREATE (:Nd {w: r.w + x})" },
    .{ .q = "MATCH (n:Nb) RETURN n.k AS k, n.t AS t", .want = &.{ "1, 1", "2, 2" } },
    .{ .q = "MATCH (n:Nd) RETURN n.w AS w", .want = &.{ "2", "3", "3", "4" } },
    .{ .q = "FOR x IN [1, 2, 2] MATCH (n:Na {k: x})-[r:NS]->(m:Nb) DELETE r" },
    .{ .q = "FOR x IN [1, 2] MATCH p = (n:Na {k: x})-[r:NR]->(m:Nb) DETACH DELETE m", .code = "0A000", .err = error.WriteClauseNotApplied },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Na {k: x})-[r:NR]->(m:Nb) DETACH DELETE m" },
    .{ .q = "MATCH (:Na)-[r]->(:Nb) RETURN count(*) AS c", .want = &.{"0"} },
};

/// A property map holds for the element it stands on, wherever its values come
/// from: a variable of the pattern bound earlier or later, the row of a FOR or
/// a WITH, or a null, which is equal to nothing (ISO/IEC 39075:2024 16.3 SR 21, 19.3).
/// 1 -2-> 2 -2-> 3 -> 5 and 1 -1-> 4 -2-> 5, the number being the hop's w.
pub const property_maps = [_]Case{
    // The graph.
    .{ .q = "CREATE (a:Pn {i: 1, k: 2}), (b:Pn {i: 2, k: 2}), (c:Pn {i: 3, k: 1}), (d:Pn {i: 4}), (e:Pn {i: 5, k: 2}), (a)-[:PR {w: 2}]->(b), (b)-[:PR {w: 2}]->(c), (a)-[:PR {w: 1}]->(d), (d)-[:PR {w: 2}]->(e), (c)-[:PR]->(e)" },
    // One node each: the server's fast path for a CREATE kept a null.
    .{ .q = "CREATE (:Pz {i: 1, k: NULL, b: true})" },
    .{ .q = "CREATE (:Pz {i: 2, b: false})" },
    .{ .q = "CREATE (:Pz {i: 3, k: 1, b: true})" },
    .{ .q = "MATCH (a:Pz {i: 1}), (b:Pz {i: 2}) CREATE (a)-[:PQ {w: NULL}]->(b)", .want = &.{"0, 1"} },
    .{ .q = "MATCH (a:Pz)-[r:PQ]->(b) RETURN size(keys(a)) AS a, size(keys(r)) AS r, size(keys(b)) AS b", .want = &.{"2, 0, 2"} },
    .{ .q = "MATCH (a:Pn)-[r:PR]->(b:Pn) RETURN a.i AS a, r.w AS w, b.i AS b", .want = &.{ "1, 2, 2", "2, 2, 3", "1, 1, 4", "4, 2, 5", "3, null, 5" } },
    // A quantified hop: every relationship of the path has the map.
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR*1..2 {w: 2}]->(m) RETURN m.i AS i", .want = &.{ "2", "3" } },
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR*2 {w: 2}]->(m) RETURN m.i AS i", .want = &.{"3"} },
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR*0..2 {w: 2}]->(m) RETURN m.i AS i", .want = &.{ "1", "2", "3" } },
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR {w: 2}]->{1,2}(m) RETURN m.i AS i", .want = &.{ "2", "3" } },
    .{ .q = "MATCH (n:Pn {i: 3})-[:PR*1..2 {w: 2}]-(m) RETURN m.i AS i", .want = &.{ "1", "2" } },
    .{ .q = "MATCH (n:Pn {i: 3})<-[r:PR*1..2 {w: 2}]-(m) RETURN m.i AS i, size(r) AS s", .want = &.{ "2, 1", "1, 2" } },
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR*1..2 {w: 2}]->(m) RETURN count(*) AS c, sum(m.i) AS s", .want = &.{"2, 5"} },
    .{ .q = "MATCH p = (n:Pn {i: 1})-[:PR*1..2 {w: 2}]->(m) RETURN m.i AS i, length(p) AS l", .want = &.{ "2, 1", "3, 2" } },
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR*1..2 {w: 2}]->(m) RETURN m.i AS i ORDER BY i LIMIT 1", .want = &.{"2"} },
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR*1..2 {w: 2}]->(m) WITH m.i AS i RETURN i", .want = &.{ "2", "3" } },
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR*1..2 {w: NULL}]->(m) RETURN m.i AS i" },
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR*1..2 {w: n.k}]->(m) RETURN m.i AS i", .want = &.{ "2", "3" } },
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR*1..2 {w: n.k - 1}]->(m) RETURN m.i AS i", .want = &.{"4"} },
    .{ .q = "MATCH (n:Pn)-[:PR*1..2 {w: m.k}]->(m) RETURN n.i AS n, m.i AS m", .want = &.{ "1, 2", "4, 5" } },
    .{ .q = "WITH 2 AS x MATCH (n:Pn {i: 1})-[:PR*1..2 {w: x}]->(m) RETURN m.i AS i", .want = &.{ "2", "3" } },
    .{ .q = "FOR x IN [1, 2, 3] MATCH (n:Pn {i: 1})-[:PR*1..2 {w: x}]->(m) RETURN x, m.i AS i", .want = &.{ "1, 4", "2, 2", "2, 3" } },
    .{ .q = "FOR x IN [{w: 2}, {w: NULL}] MATCH (n:Pn {i: 1})-[:PR*1..2 {w: x.w}]->(m) RETURN m.i AS i", .want = &.{ "2", "3" } },
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR*1..2 {w: 2}]->(m), (o:Pn {k: m.k}) RETURN m.i AS m, o.i AS o", .want = &.{ "2, 1", "2, 2", "2, 5", "3, 3" } },
    .{ .q = "MATCH (n:Pn {i: 1}) OPTIONAL MATCH (n)-[:PR*1..2 {w: 1}]->(m) RETURN m.i AS i", .want = &.{"4"} },
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR*1..2 {w: 2}]->(m) SET m.v = 1" },
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR*1..2 {w: n.k - 1}]->(m) SET m.v = 2" },
    .{ .q = "FOR x IN [1] MATCH (n:Pn {i: 1})-[:PR*2..2 {w: x + 1}]->(m) SET m.u = x" },
    .{ .q = "MATCH (n:Pn) RETURN n.i AS i, n.v AS v, n.u AS u", .want = &.{ "1, null, null", "2, 1, null", "3, 1, 1", "4, 2, null", "5, null, null" } },
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR*1..2 {w: 2}]->(m) CREATE (:Po {i: m.i})", .want = &.{"2, 0"} },
    .{ .q = "MATCH (o:Po) RETURN o.i AS i", .want = &.{ "2", "3" } },
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR*1..2 {w: 2}]->(m) MERGE (n)-[:PM]->(m)" },
    .{ .q = "MATCH (:Pn)-[:PM]->(m) RETURN m.i AS i", .want = &.{ "2", "3" } },
    .{ .q = "MATCH (:Pn)-[r:PM]->() DELETE r" },
    .{ .q = "CREATE (:Pd {i: 1})-[:PE {w: 2}]->(:Pd {i: 2})-[:PE {w: 1}]->(:Pd {i: 3})" },
    .{ .q = "MATCH (n:Pd {i: 1})-[:PE*1..2 {w: 2}]->(m) DETACH DELETE m" },
    .{ .q = "MATCH (n:Pd) RETURN n.i AS i", .want = &.{ "1", "3" } },
    // One hop that reads the row of a FOR or a WITH.
    .{ .q = "FOR x IN [{w: 1}, {w: NULL}, {z: 1}] MATCH (n:Pn)-[r:PR {w: x.w}]->(m) RETURN n.i AS n, m.i AS m", .want = &.{"1, 4"} },
    .{ .q = "FOR x IN [1, 2] MATCH (n:Pn)<-[:PR {w: x}]-(m) RETURN x, count(*) AS c GROUP BY x", .want = &.{ "1, 1", "2, 3" } },
    .{ .q = "WITH 1 AS x MATCH (n:Pn)-[:PR {w: x}]->(m) RETURN m.i AS m", .want = &.{"4"} },
    .{ .q = "FOR x IN [{w: 1}] MATCH (n:Pn)-[r:PR {w: x.w}]->(m) SET m.s = 1, r.s = 1" },
    .{ .q = "MATCH (n:Pn)-[r:PR]->(m) WHERE m.s = 1 RETURN m.i AS m, r.w AS w, r.s AS s", .want = &.{"4, 1, 1"} },
    .{ .q = "CREATE (:Pd {i: 4})-[:PF {w: 1}]->(:Pd {i: 5})-[:PF {w: 2}]->(:Pd {i: 6})" },
    .{ .q = "FOR x IN [{w: 2}, {w: NULL}] MATCH (:Pd)-[r:PF {w: x.w}]->() DELETE r" },
    .{ .q = "MATCH (:Pd)-[r:PF]->() RETURN r.w AS w", .want = &.{"1"} },
    // A subquery whose map reads what the pattern binds later.
    .{ .q = "MATCH (n:Pn) WHERE EXISTS { (n {k: m.k})-[:PR]->(m) } RETURN n.i AS i", .want = &.{"1"} },
    .{ .q = "MATCH (n:Pn) WHERE EXISTS { MATCH (n)-[:PR {w: m.k}]->(m) } RETURN n.i AS i", .want = &.{ "1", "4" } },
    .{ .q = "MATCH (n:Pn) WHERE EXISTS { (n)-[:PR*1..2 {w: m.k}]->(m) } RETURN n.i AS i", .want = &.{ "1", "4" } },
    .{ .q = "MATCH (n:Pn) WHERE EXISTS { (n)-[:PR*2..2 {w: 2}]->(m) } RETURN n.i AS i", .want = &.{"1"} },
    .{ .q = "MATCH (n:Pn) WHERE COUNT { (n)-[:PR]->(m {k: o.k}), (o:Pn {i: 3}) } = 1 RETURN n.i AS i", .want = &.{"2"} },
    .{ .q = "MATCH (n:Pn) WHERE NOT EXISTS { MATCH (n)-[:PR {w: m.k}]->(m) WHERE m.i > 2 } RETURN n.i AS i", .want = &.{ "1", "2", "3", "5" } },
    .{ .q = "MATCH (n:Pn {i: 1}) RETURN size([(n {k: m.k})-[:PR]->(m) | m.i]) AS s", .want = &.{"1"} },
    // Every kind of expression that reads a variable, with a hop and without.
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR {w: 2}]->(m), (o:Pz {b: n.k IS NULL}) RETURN o.i AS i", .want = &.{"2"} },
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR {w: 2}]->(m), (o:Pz {b: n.k IS NOT NULL}) RETURN o.i AS i", .want = &.{ "1", "3" } },
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR {w: 2}]->(m), (o:Pz {b: n.k IN [2]}) RETURN o.i AS i", .want = &.{ "1", "3" } },
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR {w: 2}]->(m), (o:Pn {k: [n.k, 9][0]}) RETURN o.i AS i", .want = &.{ "1", "2", "5" } },
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR {w: 2}]->(m), (o:Pn {k: CASE WHEN n.k = 2 THEN 1 ELSE 2 END}) RETURN o.i AS i", .want = &.{"3"} },
    .{ .q = "MATCH (n:Pn {i: 1}), (o:Pz {b: n.k IS NULL}) RETURN o.i AS i", .want = &.{"2"} },
    .{ .q = "MATCH (n:Pn {i: 1}), (o:Pn {k: [n.k, 9][0]}) RETURN o.i AS i", .want = &.{ "1", "2", "5" } },
    .{ .q = "MATCH (n:Pn {i: 1}), (o:Pz {b: n.k IN [2]}) RETURN o.i AS i", .want = &.{ "1", "3" } },
    .{ .q = "MATCH (n:Pn {i: 1}), (o:Pz {b: n.k IS NULL}) SET o.v = 1" },
    .{ .q = "MATCH (n:Pn {i: 1})-[:PR {w: 2}]->(m), (o:Pz {b: n.k IS NULL}) SET o.u = 1" },
    .{ .q = "MATCH (o:Pz) WHERE o.v = 1 OR o.u = 1 RETURN o.i AS i, o.v AS v, o.u AS u", .want = &.{"2, 1, 1"} },
    // A null matches nothing, not the element that stores a null either.
    .{ .q = "FOR x IN [{a: 1}, {a: NULL}, {z: 1}] MATCH (a:Pz {k: x.a}) RETURN a.i AS i", .want = &.{"3"} },
    .{ .q = "MATCH (a:Pz {k: NULL}) RETURN a.i AS i" },
    .{ .q = "MATCH (a:Pz {k: NULL}) RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "MATCH (a:Pz)-[r:PQ {w: NULL}]->(b) RETURN a.i AS i" },
    .{ .q = "WITH NULL AS x MATCH (a:Pz {k: x}) RETURN a.i AS i" },
    .{ .q = "MATCH (a:Pz), (b:Pz {k: a.k}) RETURN a.i AS a, b.i AS b", .want = &.{"3, 3"} },
    .{ .q = "MATCH (a:Pz)-[:PQ]->(c), (b:Pz {k: a.k}) RETURN b.i AS b" },
    .{ .q = "MATCH (a:Pz {k: a.k}) RETURN a.i AS i", .want = &.{"3"} },
    .{ .q = "MATCH (a:Pz {i: a.k}) RETURN a.i AS i" },
    .{ .q = "MATCH (a:Pz) WHERE EXISTS { (b:Pz {k: a.k}) } RETURN a.i AS i", .want = &.{"3"} },
    .{ .q = "MATCH (a:Pz) OPTIONAL MATCH (b:Pz {k: a.k}) RETURN a.i AS a, b.i AS b", .want = &.{ "1, null", "2, null", "3, 3" } },
    .{ .q = "MATCH (a:Pz {k: NULL}) SET a.n = 1" },
    .{ .q = "MERGE (a:Py {i: 1}) SET a.k = NULL" },
    .{ .q = "MATCH (a:Py {k: NULL}) RETURN a.i AS i" },
    .{ .q = "MATCH (a:Py {k: NULL}), (b:Py {i: 1}) CREATE (a)-[:PY]->(b)" },
    .{ .q = "MATCH (a:Py {k: NULL}), (b:Py {i: 1}) MERGE (a)-[:PY]->(b)" },
    .{ .q = "MATCH (:Py)-[r:PY]->() RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "MATCH (a:Pz {i: 1}), (b:Pz {i: 2}) MERGE (a)-[:PM {w: NULL}]->(b)", .code = "22004", .err = error.NullMergeKey },
    .{ .q = "MATCH (:Pz)-[r:PM]->() RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "MERGE (a:Py {k: NULL}) RETURN a.i AS i", .code = "22004", .err = error.NullMergeKey },
    .{ .q = "FOR x IN [{a: NULL, b: 1}, {a: 1, b: NULL}, {b: 1}, {a: 1, b: 1}] MATCH (a:Pz {k: x.a}), (b:Pz {k: x.b}) CREATE (a)-[:PC]->(b)", .want = &.{"0, 1"} },
    .{ .q = "FOR x IN [{a: NULL, b: 1}, {a: 1, b: NULL}, {b: 1}, {a: 1, b: 1}] MATCH (a:Pz {k: x.a}) MATCH (b:Pz {k: x.b}) MERGE (a)-[:PG]->(b)" },
    .{ .q = "FOR x IN [{a: NULL}, {a: 1}] MATCH (a:Pz {k: x.a}) SET a.n = 2" },
    .{ .q = "MATCH (a:Pz) RETURN a.i AS i, a.n AS n", .want = &.{ "1, null", "2, null", "3, 2" } },
    .{ .q = "MATCH (a:Pz)-[r:PC]->(b:Pz) RETURN a.i AS a, b.i AS b", .want = &.{"3, 3"} },
    .{ .q = "MATCH (a:Pz)-[r:PG]->(b:Pz) RETURN a.i AS a, b.i AS b", .want = &.{"3, 3"} },
    .{ .q = "FOR x IN [{a: NULL}] MATCH (a:Pz {k: x.a}) DETACH DELETE a" },
    .{ .q = "MATCH (a:Pz) RETURN count(*) AS c", .want = &.{"3"} },
};

/// NULLS FIRST and NULLS LAST, and Geode's one default for WITH and RETURN:
/// nulls first, with DESC too (ISO/IEC 39075:2024 16.17 SR 6 leaves it to the
/// implementation, whatever the context). A key reads names in scope only.
pub const ordered_stages = [_]Case{
    .{ .q = "CREATE (:Os {k: 2}), (:Os), (:Os {k: 1})" },
    .{ .q = "FOR x IN [2, NULL, 1] RETURN x ORDER BY x ASC", .want = &.{ "null", "1", "2" }, .ordered = true },
    .{ .q = "FOR x IN [2, NULL, 1] WITH x ORDER BY x ASC RETURN x", .want = &.{ "null", "1", "2" }, .ordered = true },
    .{ .q = "MATCH (n:Os) RETURN n.k AS k ORDER BY k ASC", .want = &.{ "null", "1", "2" }, .ordered = true },
    .{ .q = "MATCH (n:Os) WITH n.k AS k ORDER BY k ASC RETURN k", .want = &.{ "null", "1", "2" }, .ordered = true },
    .{ .q = "MATCH (n:Os) WITH n.k AS k ORDER BY k ASC LIMIT 1 RETURN k", .want = &.{"null"} },
    .{ .q = "MATCH (n:Os) WITH n ORDER BY n.k ASC LIMIT 1 RETURN n.k AS k", .want = &.{"null"} },
    .{ .q = "FOR x IN [2, NULL, 1] RETURN x ORDER BY x DESC", .want = &.{ "null", "2", "1" }, .ordered = true },
    .{ .q = "FOR x IN [2, NULL, 1] WITH x ORDER BY x DESC RETURN x", .want = &.{ "null", "2", "1" }, .ordered = true },
    .{ .q = "MATCH (n:Os) RETURN n.k AS k ORDER BY k DESC", .want = &.{ "null", "2", "1" }, .ordered = true },
    .{ .q = "MATCH (n:Os) WITH n.k AS k ORDER BY k DESC RETURN k", .want = &.{ "null", "2", "1" }, .ordered = true },
    .{ .q = "MATCH (n:Os) WITH n.k AS k ORDER BY k DESC LIMIT 1 RETURN k", .want = &.{"null"} },
    .{ .q = "MATCH (n:Os) WITH n ORDER BY n.k DESC LIMIT 1 RETURN n.k AS k", .want = &.{"null"} },
    .{ .q = "FOR x IN [2, NULL, 1] RETURN x ORDER BY x ASC NULLS FIRST", .want = &.{ "null", "1", "2" }, .ordered = true },
    .{ .q = "FOR x IN [2, NULL, 1] WITH x ORDER BY x ASC NULLS FIRST RETURN x", .want = &.{ "null", "1", "2" }, .ordered = true },
    .{ .q = "MATCH (n:Os) RETURN n.k AS k ORDER BY k ASC NULLS FIRST", .want = &.{ "null", "1", "2" }, .ordered = true },
    .{ .q = "MATCH (n:Os) WITH n.k AS k ORDER BY k ASC NULLS FIRST RETURN k", .want = &.{ "null", "1", "2" }, .ordered = true },
    .{ .q = "MATCH (n:Os) WITH n.k AS k ORDER BY k ASC NULLS FIRST LIMIT 1 RETURN k", .want = &.{"null"} },
    .{ .q = "MATCH (n:Os) WITH n ORDER BY n.k ASC NULLS FIRST LIMIT 1 RETURN n.k AS k", .want = &.{"null"} },
    .{ .q = "FOR x IN [2, NULL, 1] RETURN x ORDER BY x DESC NULLS FIRST", .want = &.{ "null", "2", "1" }, .ordered = true },
    .{ .q = "FOR x IN [2, NULL, 1] WITH x ORDER BY x DESC NULLS FIRST RETURN x", .want = &.{ "null", "2", "1" }, .ordered = true },
    .{ .q = "MATCH (n:Os) RETURN n.k AS k ORDER BY k DESC NULLS FIRST", .want = &.{ "null", "2", "1" }, .ordered = true },
    .{ .q = "MATCH (n:Os) WITH n.k AS k ORDER BY k DESC NULLS FIRST RETURN k", .want = &.{ "null", "2", "1" }, .ordered = true },
    .{ .q = "MATCH (n:Os) WITH n.k AS k ORDER BY k DESC NULLS FIRST LIMIT 1 RETURN k", .want = &.{"null"} },
    .{ .q = "MATCH (n:Os) WITH n ORDER BY n.k DESC NULLS FIRST LIMIT 1 RETURN n.k AS k", .want = &.{"null"} },
    .{ .q = "FOR x IN [2, NULL, 1] RETURN x ORDER BY x ASC NULLS LAST", .want = &.{ "1", "2", "null" }, .ordered = true },
    .{ .q = "FOR x IN [2, NULL, 1] WITH x ORDER BY x ASC NULLS LAST RETURN x", .want = &.{ "1", "2", "null" }, .ordered = true },
    .{ .q = "MATCH (n:Os) RETURN n.k AS k ORDER BY k ASC NULLS LAST", .want = &.{ "1", "2", "null" }, .ordered = true },
    .{ .q = "MATCH (n:Os) WITH n.k AS k ORDER BY k ASC NULLS LAST RETURN k", .want = &.{ "1", "2", "null" }, .ordered = true },
    .{ .q = "MATCH (n:Os) WITH n.k AS k ORDER BY k ASC NULLS LAST LIMIT 1 RETURN k", .want = &.{"1"} },
    .{ .q = "MATCH (n:Os) WITH n ORDER BY n.k ASC NULLS LAST LIMIT 1 RETURN n.k AS k", .want = &.{"1"} },
    .{ .q = "FOR x IN [2, NULL, 1] RETURN x ORDER BY x DESC NULLS LAST", .want = &.{ "2", "1", "null" }, .ordered = true },
    .{ .q = "FOR x IN [2, NULL, 1] WITH x ORDER BY x DESC NULLS LAST RETURN x", .want = &.{ "2", "1", "null" }, .ordered = true },
    .{ .q = "MATCH (n:Os) RETURN n.k AS k ORDER BY k DESC NULLS LAST", .want = &.{ "2", "1", "null" }, .ordered = true },
    .{ .q = "MATCH (n:Os) WITH n.k AS k ORDER BY k DESC NULLS LAST RETURN k", .want = &.{ "2", "1", "null" }, .ordered = true },
    .{ .q = "MATCH (n:Os) WITH n.k AS k ORDER BY k DESC NULLS LAST LIMIT 1 RETURN k", .want = &.{"2"} },
    .{ .q = "MATCH (n:Os) WITH n ORDER BY n.k DESC NULLS LAST LIMIT 1 RETURN n.k AS k", .want = &.{"2"} },
    .{ .q = "FOR x IN [2, 3, 1] WITH x ORDER BY x RETURN x", .want = &.{ "1", "2", "3" }, .ordered = true },
    .{ .q = "FOR x IN [2, 3, 1] WITH x ORDER BY x DESC RETURN x", .want = &.{ "3", "2", "1" }, .ordered = true },
    .{ .q = "FOR x IN [2, 3, 1] WITH x ORDER BY x OFFSET 1 RETURN x", .want = &.{ "2", "3" }, .ordered = true },
    .{ .q = "FOR x IN [2, 3, 1] WITH x, -x AS y ORDER BY y RETURN x", .want = &.{ "3", "2", "1" }, .ordered = true },
    .{ .q = "FOR x IN [2, 3, 1] WITH * ORDER BY x RETURN x", .want = &.{ "1", "2", "3" }, .ordered = true },
    .{ .q = "WITH 1 AS c ORDER BY nope WITH c RETURN c", .code = "42000", .err = error.VariableNotInScope },
    .{ .q = "WITH 1 AS c ORDER BY nope RETURN c", .code = "42000", .err = error.VariableNotInScope },
    .{ .q = "FOR x IN [1] WITH x ORDER BY nope RETURN x", .code = "42000", .err = error.VariableNotInScope },
    .{ .q = "FOR x IN [1] WITH x ORDER BY nope WITH x RETURN x", .code = "42000", .err = error.VariableNotInScope },
    .{ .q = "FOR x IN [1] WITH x ORDER BY nope FOR y IN [x] RETURN y", .code = "42000", .err = error.VariableNotInScope },
    .{ .q = "MATCH (n:Os) WITH n.k AS k ORDER BY nope RETURN k", .code = "42000", .err = error.VariableNotInScope },
    .{ .q = "MATCH (n:Os) WITH n.k AS k ORDER BY nope WITH k RETURN k", .code = "42000", .err = error.VariableNotInScope },
};

/// Where a clause of `ast.Query` that follows a FOR is pinned: the cases, or
/// why the parser cannot set it there. A field with no entry fails to compile.
pub const Field = struct { name: []const u8, cases: []const Case = &.{}, why: []const u8 = "" };

pub const query_fields = [_]Field{
    .{ .name = "let_bindings", .cases = &.{
        .{ .q = "FOR x IN [1, 2] LET $p = x * 10 RETURN x, $p AS p", .code = "0A000", .err = error.UnsupportedQueryShape },
        .{ .q = "FOR x IN [1, 2] LET $p = [x, 7] FOR y IN $p RETURN x, y", .code = "0A000", .err = error.UnsupportedQueryShape },
        .{ .q = "FOR x IN [1, 2] LET $p = x CREATE (:Wbad {k: $p})", .code = "0A000", .err = error.UnsupportedQueryShape },
        .{ .q = "LET $p = [1, 2] FOR x IN $p WITH x WHERE x > 1 FOR y IN $p RETURN x, y", .want = &.{ "2, 1", "2, 2" } },
    } },
    .{ .name = "inline_let_bindings", .cases = &.{
        .{ .q = "FOR x IN [1, 2] MATCH (n:Wf) WHERE n.k = x LET z = n.k + x RETURN z", .want = &.{ "2", "4" } },
        .{ .q = "FOR x IN [1, 2] MATCH (n:Wf) WHERE n.k = x LET z = n.k + x RETURN sum(z) AS s", .want = &.{"6"} },
        .{ .q = "FOR x IN [1, 2] MATCH (n:Wf) WHERE n.k = x LET z = n.k + x FILTER z > 2 RETURN z", .want = &.{"4"} },
    } },
    .{ .name = "optional_match", .cases = &.{
        .{ .q = "FOR x IN [1, 9] OPTIONAL MATCH (n:Wf) WHERE n.k = x RETURN x, n.k AS k", .want = &.{ "1, 1", "9, null" } },
    } },
    .{ .name = "match", .cases = &.{
        .{ .q = "FOR x IN [1, 9] MATCH (n:Wf {k: x}) RETURN x, n.k AS k", .want = &.{"1, 1"} },
    } },
    .{ .name = "create_pattern", .why = "written_after" },
    .{ .name = "where_clause", .cases = &.{
        .{ .q = "FOR x IN [1, 2] MATCH (n:Wf) WHERE n.k > x + 1 RETURN x, n.k AS k", .want = &.{ "1, 3", "1, 4", "2, 4" } },
    } },
    .{ .name = "filter_clause", .cases = &.{
        .{ .q = "FOR x IN [1, 2] MATCH (n:Wf) FILTER n.k > x + 1 RETURN x, n.k AS k", .want = &.{ "1, 3", "1, 4", "2, 4" } },
        .{ .q = "FOR x IN [1, 2] MATCH (n:Wf) FILTER n.k > x + 1 RETURN count(*) AS c", .want = &.{"3"} },
        .{ .q = "FOR x IN [1, 2] MATCH (n:Wf) FILTER n.k > x + 1 WITH n.k AS k, x RETURN x, k", .want = &.{ "1, 3", "1, 4", "2, 4" } },
        .{ .q = "FOR x IN [1, 2] MATCH (n:Wf) FILTER n.k > x + 1 WITH sum(n.k) AS s RETURN s", .want = &.{"11"} },
    } },
    .{ .name = "with_clause", .cases = &.{
        .{ .q = "FOR x IN [1, 2] MATCH (n:Wf) WHERE n.k = x WITH n.k + 1 AS q RETURN q", .want = &.{ "2", "3" } },
        .{ .q = "FOR x IN [1, 2] MATCH (n:Wf) WITH DISTINCT x RETURN x", .want = &.{ "1", "2" } },
        .{ .q = "FOR x IN [1, 2] MATCH (n:Wf) WITH n.k AS k ORDER BY k DESC LIMIT 2 RETURN k", .want = &.{ "4", "4" } },
    } },
    .{ .name = "cte_list", .cases = &.{
        .{ .q = "FOR x IN [1] WITH c AS (RETURN 1 AS n) RETURN size(c) AS s", .code = "42000", .err = error.UnexpectedToken },
    } },
    .{ .name = "set_clauses", .why = "written_after" },
    .{ .name = "remove_clauses", .why = "written_after" },
    .{ .name = "delete_items", .why = "written_after" },
    .{ .name = "detach_delete", .why = "written_after" },
    .{ .name = "group_by", .cases = &.{
        .{ .q = "FOR x IN [1, 1, 2] MATCH (n:Wf) RETURN x, count(*) AS c GROUP BY x", .want = &.{ "1, 8", "2, 4" } },
        .{ .q = "FOR x IN [1, 1, 2] WITH x RETURN x, count(*) AS c GROUP BY x", .want = &.{ "1, 2", "2, 1" } },
        .{ .q = "FOR x IN [1, 1, 2] RETURN x GROUP BY x", .want = &.{ "1", "2" } },
        .{ .q = "FOR x IN [1, 1, 2] WITH x RETURN x GROUP BY x", .want = &.{ "1", "2" } },
        .{ .q = "FOR x IN [1, 1, 2] MATCH (n:Wf) RETURN x GROUP BY x", .want = &.{ "1", "2" } },
    } },
    .{ .name = "having", .cases = &.{
        .{ .q = "FOR x IN [1, 1, 2] WITH x RETURN x, count(*) AS c GROUP BY x HAVING c > 1", .want = &.{"1, 2"} },
        .{ .q = "FOR x IN [1, 1, 2] MATCH (n:Wf) RETURN x, count(*) AS c GROUP BY x HAVING c > 4", .want = &.{"1, 8"} },
        .{ .q = "FOR x IN [1, 2] WITH x RETURN x WHERE x > 1", .want = &.{"2"} },
        .{ .q = "FOR x IN [1, 2] MATCH (n:Wf) RETURN n.k AS k WHERE k > 3", .want = &.{ "4", "4" } },
    } },
    .{ .name = "return_grouping", .cases = &.{
        .{ .q = "FOR x IN [1, 1, 2] WITH x AS y RETURN y, count(*) AS c GROUP BY y", .want = &.{ "1, 2", "2, 1" } },
    } },
    .{ .name = "ret", .cases = &.{
        .{ .q = "FOR x IN [1, 2] MATCH (n:Wf) RETURN DISTINCT x", .want = &.{ "1", "2" } },
        .{ .q = "FOR x IN [1, 1] WITH x RETURN DISTINCT x", .want = &.{"1"} },
    } },
    .{ .name = "order_by", .cases = &.{
        .{ .q = "FOR x IN [1, 2] MATCH (n:Wf) RETURN x, n.k AS k ORDER BY k DESC, x", .want = &.{ "1, 4", "2, 4", "1, 3", "2, 3", "1, 2", "2, 2", "1, 1", "2, 1" }, .ordered = true },
        .{ .q = "FOR x IN [1, 3, 2] WITH x RETURN x ORDER BY x DESC", .want = &.{ "3", "2", "1" }, .ordered = true },
    } },
    .{ .name = "limit", .cases = &.{
        .{ .q = "FOR x IN [1, 3, 2] WITH x RETURN x ORDER BY x LIMIT 1", .want = &.{"1"} },
        .{ .q = "FOR x IN [1, 2] MATCH (n:Wf) RETURN n.k AS k ORDER BY k LIMIT 1", .want = &.{"1"} },
    } },
    .{ .name = "offset", .cases = &.{
        .{ .q = "FOR x IN [1, 3, 2] WITH x RETURN x ORDER BY x OFFSET 2", .want = &.{"3"} },
        .{ .q = "FOR x IN [1, 2] MATCH (n:Wf) RETURN n.k AS k ORDER BY k OFFSET 7", .want = &.{"4"} },
    } },
    .{ .name = "limit_param", .cases = &.{
        .{ .q = "LET $n = 1 FOR x IN [1, 3, 2] RETURN x ORDER BY x LIMIT $n", .want = &.{"1"} },
        .{ .q = "LET $n = 1 FOR x IN [1, 3, 2] WITH x RETURN x ORDER BY x LIMIT $n", .want = &.{"1"} },
    } },
    .{ .name = "offset_param", .cases = &.{
        .{ .q = "LET $n = 2 FOR x IN [1, 3, 2] RETURN x ORDER BY x OFFSET $n", .want = &.{"3"} },
        .{ .q = "LET $n = 2 FOR x IN [1, 3, 2] WITH x RETURN x ORDER BY x OFFSET $n", .want = &.{"3"} },
    } },
    .{ .name = "path_variable", .cases = &.{
        .{ .q = "FOR x IN [1, 2] MATCH p = (n:Wh)-[:WR]->(m:Wh) WHERE m.k > x RETURN length(p) AS h, x", .want = &.{"1, 1"} },
    } },
    .{ .name = "has_recursive_cte", .cases = &.{
        .{ .q = "FOR x IN [1] WITH RECURSIVE c AS (RETURN 1 AS n) RETURN size(c) AS s", .code = "42000", .err = error.UnexpectedToken },
    } },
    .{ .name = "is_initial_with", .cases = &.{
        .{ .q = "FOR x IN [1, 2] WITH x + 1 AS y MATCH (n:Wf {k: y}) RETURN n.k AS k", .want = &.{ "2", "3" } },
    } },
    .{ .name = "call_clause", .cases = &.{
        .{ .q = "FOR x IN [1] MATCH (n:Wf) CALL { RETURN 1 AS y } RETURN y", .code = "0A000", .err = error.UnsupportedQueryShape },
        .{ .q = "FOR x IN [1] CALL db.labels() YIELD label FILTER label = 'Wf' RETURN x, label", .want = &.{"1, 'Wf'"} },
    } },
    .{ .name = "next_query", .why = "parts_before" },
    .{ .name = "for_statement", .why = "parts_before" },
    .{ .name = "initial_call_subquery", .why = "subquery_and_star" },
    .{ .name = "merge_statement", .why = "written_after" },
    .{ .name = "initial_with", .cases = &.{
        .{ .q = "FOR x IN [1, 2] WITH x + 1 AS y MATCH (n:Wf {k: y}) WITH n.k AS k, y RETURN k, y", .want = &.{ "2, 2", "3, 3" } },
    } },
    .{ .name = "initial_where", .cases = &.{
        .{ .q = "FOR x IN [1, 2] WITH x + 1 AS y WHERE y > 2 MATCH (n:Wf {k: y}) RETURN n.k AS k", .want = &.{"3"} },
        .{ .q = "FOR x IN [1, 2] WITH x + 1 AS y WHERE y > 2 MATCH (n:Wf) WHERE n.k = y RETURN n.k AS k", .want = &.{"3"} },
    } },
    .{ .name = "pre_with_where", .cases = &.{
        .{ .q = "FOR x IN [1, 2] MATCH (n:Wf) WHERE n.k > 2 WITH x, n.k AS k RETURN x, k", .want = &.{ "1, 3", "1, 4", "2, 3", "2, 4" } },
    } },
    .{ .name = "with_where", .cases = &.{
        .{ .q = "FOR x IN [1, 2] MATCH (n:Wf) WHERE n.k > 2 WITH x + n.k AS s WHERE s > 5 RETURN s", .want = &.{"6"} },
        .{ .q = "FOR x IN [1, 2] MATCH (n:Wf) WITH count(*) AS c WHERE c > 8 RETURN c" },
    } },
    .{ .name = "chained_write", .why = "written_after" },
    .{ .name = "split_create", .why = "written_after" },
    .{ .name = "select_projection", .cases = &.{
        .{ .q = "FOR x IN [1, 2] SELECT x + 1 AS y", .want = &.{ "2", "3" } },
    } },
    .{ .name = "optional_where", .cases = &.{
        .{ .q = "FOR x IN [1] MATCH (n:Wf {k: x}) OPTIONAL MATCH (m:Wf) WHERE m.k = n.k + 9 RETURN n.k AS k, m.k AS q", .want = &.{"1, null"} },
    } },
    .{ .name = "match_clauses", .cases = &.{
        .{ .q = "FOR x IN [1, 2] MATCH (n:Wf) WHERE n.k = x MATCH (m:Wf) WHERE m.k = n.k + 1 RETURN n.k AS a, m.k AS b", .want = &.{ "1, 2", "2, 3" } },
    } },
    .{ .name = "set_clause_ends", .why = "written_after" },
};

comptime {
    @setEvalBranchQuota(100_000);
    for (std.meta.fields(ast.Query)) |f| {
        const found = for (query_fields) |entry| {
            if (std.mem.eql(u8, entry.name, f.name)) break true;
        } else false;
        if (!found) @compileError("ast.Query." ++ f.name ++ ": pin what it does after a FOR in tests/audit_for_cases.zig");
    }
}

pub const query_field_cases = blk: {
    var all: []const Case = &.{};
    for (query_fields) |f| all = all ++ f.cases;
    break :blk all;
};
