// UNWIND is Cypher, not ISO/IEC 39075:2024 GQL, and Geode does not accept it:
// the ISO form is `FOR x IN <list>` (14.8 <for statement>).
//
// - UNWIND as a clause is a syntax error (42000) in every position, with a
//   message that says it is not GQL and names FOR, over QUIC and gRPC, and it
//   writes nothing. UNWIND is in neither keyword list of 21.3, so it is an
//   ordinary identifier.
// - Everything the clause did runs through FOR (`for_cases`): against a real
//   server over QUIC and gRPC, and in process in every session mode on a
//   leak-checked allocator.
//
// CANARY: REQ=REQ-AUDIT-UNWIND-REMOVED; FEATURE="ForStatement"; ASPECT=UnwindRemoved; STATUS=TESTED; TEST=tests/test_audit_unwind_removed.zig; OWNER=parser; UPDATED=2026-12-22

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const geode_test_bin = @import("geode_test_bin");
const schema = @import("schema");
const quic = @import("transport/quic");
const util = @import("proto_test_util.zig");
const harness = @import("read_semantics_batch_harness.zig");

const execution = geode.execution;
const Value = geode.value_types.Value;
const read_budget = geode.read_budget;

const for_table = @import("audit_for_cases.zig");
const ListParam = for_table.ListParam;
const Case = for_table.Case;

const nums = ListParam{ .name = "l", .values = &.{ 1, 2, 3 } };

const for_cases = [_]Case{
    .{ .q = "CREATE (:Uf {k: 1, l: [1, 2]}), (:Uf {k: 2, l: [3]}), (:Uf {k: 3, l: []}), (:Uf {k: 4})" },

    // A name nothing binds is refused whatever its characters; an unaliased
    // column is read by the name the result gives it.
    .{ .q = "MATCH (n:Uf) RETURN `n.k`", .code = "42000", .err = error.VariableNotInScope },
    .{ .q = "FOR x IN [1] RETURN `a b`", .code = "42000", .err = error.VariableNotInScope },
    .{ .q = "FOR x IN [1] RETURN `count(*)`", .code = "42000", .err = error.VariableNotInScope },
    .{ .q = "FOR x IN [1] RETURN __x", .code = "42000", .err = error.VariableNotInScope },
    .{ .q = "MATCH (n:Uf) RETURN __n.k", .code = "42000", .err = error.VariableNotInScope },
    .{ .q = "FOR x IN [1] RETURN __pattern_target__", .code = "42000", .err = error.VariableNotInScope },
    // The part after a CALL reads the function name, not the column text; a
    // sort key of the same projection reads either.
    .{ .q = "CALL { MATCH (n:Uf) RETURN count(*) } RETURN count AS c", .want = &.{"4"} },
    .{ .q = "CALL { MATCH (n:Uf) RETURN count(*) } RETURN `count(*)` AS c", .code = "42000", .err = error.VariableNotInScope },
    .{ .q = "MATCH (n:Uf) RETURN count(*) ORDER BY `count(*)`", .want = &.{"4"} },
    .{ .q = "FOR x IN [1, 2] RETURN toString(x) ORDER BY `toString(x)` DESC", .want = &.{ "'2'", "'1'" }, .ordered = true },
    .{ .q = "MATCH (n:Uf {k: 1}) RETURN size([(n)-[:Nosuch]->()]) AS c", .want = &.{"0"} },

    // Filter the elements: 14.6 <filter statement> after the FOR.
    .{ .q = "FOR x IN [1, 2, 3] FILTER x > 1 RETURN x", .want = &.{ "2", "3" }, .ordered = true },
    .{ .q = "FOR x IN [1, 2, 3] FILTER WHERE x > 1 RETURN x", .want = &.{ "2", "3" }, .ordered = true },
    .{ .q = "FOR x IN [1, 2, 3, 4] FILTER x > 1 FILTER x < 4 RETURN x", .want = &.{ "2", "3" }, .ordered = true },
    .{ .q = "FOR x IN [1, null, 3] FILTER x > 1 RETURN x", .want = &.{"3"} },
    .{ .q = "FOR x IN [1, 2, 3] FILTER x > 9 RETURN x" },
    .{ .q = "FOR x IN [1, 2, 3] FILTER x > 1 RETURN sum(x) AS s, count(*) AS c", .want = &.{"5, 2"} },
    .{ .q = "FOR x IN [1, 2, 3] FILTER x > 9 RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "FOR x IN [3, 1, 2, 2] FILTER x > 1 RETURN DISTINCT x ORDER BY x DESC LIMIT 1", .want = &.{"3"} },
    .{ .q = "FOR x IN [1, 2, 3] FILTER x > 1 RETURN x + 10 AS y", .want = &.{ "12", "13" } },
    .{ .q = "FOR p IN [[1, 2], [3]] FOR x IN p FILTER x > 1 RETURN x", .want = &.{ "2", "3" } },
    .{ .q = "FOR x IN [4, 5, 6] WITH OFFSET i FILTER i > 0 RETURN x, i", .want = &.{ "5, 1", "6, 2" } },
    // A WHERE is not a statement of its own (14.4): FILTER is.
    .{ .q = "FOR x IN [1, 2, 3] WHERE x > 1 RETURN x", .code = "42000", .err = error.UnexpectedToken },

    // The list: a parameter, a property, a MATCH, LET or WITH, a nested list.
    .{ .q = "FOR x IN $l RETURN x", .want = &.{ "1", "2", "3" }, .ordered = true, .param = nums },
    .{ .q = "FOR x IN $l FILTER x > 1 RETURN x", .want = &.{ "2", "3" }, .param = nums },
    .{ .q = "LET l = [1, 2] FOR x IN l RETURN x", .want = &.{ "1", "2" } },
    .{ .q = "LET l = [1, 2] FOR x IN l RETURN x, size(l) AS s", .want = &.{ "1, 2", "2, 2" } },
    .{ .q = "LET a = 1, l = [a, 2] FOR x IN l RETURN x", .want = &.{ "1", "2" } },
    .{ .q = "LET l = [1, 2, 3] FOR x IN l FILTER x > 1 RETURN x", .want = &.{ "2", "3" } },
    .{ .q = "LET $p = [1, 2] RETURN size($p) AS s, $p[1] AS e", .want = &.{"2, 2"} },
    .{ .q = "LET $p = [1, 2] FOR x IN $p RETURN x", .want = &.{ "1", "2" } },
    .{ .q = "WITH [1, 2] AS l FOR x IN l RETURN x", .want = &.{ "1", "2" } },
    .{ .q = "WITH $l AS l FOR x IN l RETURN x", .want = &.{ "1", "2", "3" }, .param = nums },
    .{ .q = "WITH [1, 2] AS l FOR x IN l FILTER x > 1 RETURN x", .want = &.{"2"} },
    .{ .q = "WITH [1, 2] AS l WHERE size(l) > 5 FOR x IN l RETURN x" },
    .{ .q = "WITH [1, 2] AS l WHERE size(l) = 2 FOR x IN l RETURN x", .want = &.{ "1", "2" } },
    .{ .q = "WITH 1 AS one FOR x IN [1, 2] RETURN x, one", .want = &.{ "1, 1", "2, 1" } },
    .{ .q = "MATCH (n:Uf) FOR x IN n.l RETURN n.k AS k, x", .want = &.{ "1, 1", "1, 2", "2, 3" } },
    .{ .q = "MATCH (n:Uf) FOR x IN n.l FILTER x > 1 RETURN n.k AS k, x", .want = &.{ "1, 2", "2, 3" } },
    .{ .q = "MATCH (n:Uf) WHERE n.k < 2 FOR x IN n.l RETURN n.k AS k, x", .want = &.{ "1, 1", "1, 2" } },
    .{ .q = "MATCH (n:Uf) FILTER n.k < 2 FOR x IN n.l RETURN n.k AS k, x", .want = &.{ "1, 1", "1, 2" } },
    .{ .q = "MATCH (n:Uf) LET l = n.l FOR x IN l RETURN n.k AS k, x", .want = &.{ "1, 1", "1, 2", "2, 3" } },
    .{ .q = "MATCH (n:Uf) WITH n.l AS l FOR x IN l RETURN x", .want = &.{ "1", "2", "3" } },
    .{ .q = "MATCH (n:Uf) WITH n.l AS l FOR x IN l FILTER x < 3 RETURN x", .want = &.{ "1", "2" } },
    .{ .q = "MATCH (n:Uf) WITH collect(n.k) AS ks FOR k IN ks RETURN k", .want = &.{ "1", "2", "3", "4" } },
    .{ .q = "MATCH (n:Uf) WITH collect(n.k) AS ks FOR k IN ks RETURN sum(k) AS s", .want = &.{"10"} },
    .{ .q = "FOR p IN [[1, 2], [3]] FOR x IN p RETURN x", .want = &.{ "1", "2", "3" } },
    .{ .q = "FOR p IN [[1, 2], [3]] RETURN size(p) AS s", .want = &.{ "2", "1" } },
    .{ .q = "FOR m IN [{k: 5}, {k: 6}] RETURN m.k AS k", .want = &.{ "5", "6" } },
    .{ .q = "FOR x IN ['a', 'b'] RETURN x", .want = &.{ "'a'", "'b'" } },

    // The WITH before it: its page, its WHERE, and the page of the FOR.
    .{ .q = "WITH [3, 1, 2] AS l FOR x IN l RETURN x ORDER BY x OFFSET 1 LIMIT 1", .want = &.{"2"}, .ordered = true },
    .{ .q = "MATCH (n:Uf) FOR x IN n.l RETURN x ORDER BY x OFFSET 1 LIMIT 1", .want = &.{"2"}, .ordered = true },
    .{ .q = "MATCH (n:Uf) WITH n.l AS l FOR x IN l RETURN x ORDER BY x DESC OFFSET 1 LIMIT 1", .want = &.{"2"}, .ordered = true },
    .{ .q = "WITH [1, 2] AS l LIMIT 0 FOR x IN l RETURN x" },
    .{ .q = "WITH 2 AS k WHERE k > 5 FOR x IN [1, 2] RETURN x" },
    .{ .q = "MATCH (n:Uf) LET l = n.l FILTER n.k < 2 FOR x IN l RETURN x", .want = &.{ "1", "2" } },
    .{ .q = "FOR x IN [1, 2] WITH x, x + 1 AS y RETURN x, y", .want = &.{ "1, 2", "2, 3" } },
    .{ .q = "FOR x IN [1, 2] FOR y IN [x, 5] FILTER x > 1 RETURN x, y", .want = &.{ "2, 2", "2, 5" } },

    // Null, empty, a null element; a value that is no list (14.8 takes a
    // <list value expression>): 22G03, invalid value type.
    .{ .q = "FOR x IN null RETURN x" },
    .{ .q = "FOR x IN null RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "FOR x IN [] RETURN x" },
    .{ .q = "FOR x IN [] RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "FOR x IN [null] RETURN x", .want = &.{"null"} },
    .{ .q = "FOR x IN 5 RETURN x", .code = "22G03", .err = error.TypeMismatch },
    .{ .q = "FOR x IN 'ab' RETURN x", .code = "22G03", .err = error.TypeMismatch },
    .{ .q = "FOR x IN {k: 1} RETURN x", .code = "22G03", .err = error.TypeMismatch },
    .{ .q = "WITH 5 AS l FOR x IN l RETURN x", .code = "22G03", .err = error.TypeMismatch },
    .{ .q = "FOR x IN 5 CREATE (:Un {i: x})", .code = "22G03", .err = error.TypeMismatch },
    .{ .q = "WITH 5 AS l FOR x IN l CREATE (:Un {i: x})", .code = "22G03", .err = error.TypeMismatch },
    .{ .q = "FOR x IN [] CREATE (:Un {i: x})" },
    .{ .q = "FOR x IN null CREATE (:Un {i: x})" },
    .{ .q = "MATCH (n:Un) RETURN count(*) AS c", .want = &.{"0"} },

    // Aggregates, ORDER BY, the page, DISTINCT, GROUP BY.
    .{ .q = "FOR x IN [3, 1, 2] RETURN sum(x) AS s, count(x) AS c, min(x) AS mn, max(x) AS mx", .want = &.{"6, 3, 1, 3"} },
    .{ .q = "FOR x IN [3, 1, 2] RETURN size(collect(x)) AS c", .want = &.{"3"} },
    .{ .q = "FOR x IN [3, 1, 2] RETURN x ORDER BY x", .want = &.{ "1", "2", "3" }, .ordered = true },
    .{ .q = "FOR x IN [3, 1, 2] RETURN x ORDER BY x DESC LIMIT 2", .want = &.{ "3", "2" }, .ordered = true },
    .{ .q = "FOR x IN [3, 1, 2] RETURN x ORDER BY x OFFSET 1 LIMIT 1", .want = &.{"2"} },
    .{ .q = "FOR x IN [1, 1, 2] RETURN DISTINCT x", .want = &.{ "1", "2" } },
    .{ .q = "FOR x IN [1, 1, 2] RETURN x, count(*) AS c GROUP BY x", .want = &.{ "1, 2", "2, 1" } },

    // A read after it.
    .{ .q = "FOR k IN [1, 2] MATCH (n:Uf) WHERE n.k = k RETURN n.k AS k", .want = &.{ "1", "2" } },
    .{ .q = "WITH 1 AS one FOR k IN [1, 2] MATCH (n:Uf) WHERE n.k = k RETURN n.k AS k, one", .want = &.{ "1, 1", "2, 1" } },
    .{ .q = "FOR k IN [1, 2] WITH k MATCH (n:Uf) WHERE n.k = k RETURN n.k AS k", .want = &.{ "1", "2" } },
    .{ .q = "FOR x IN [1, 2, 3] WITH x WHERE x > 1 RETURN sum(x) AS s", .want = &.{"5"} },

    // A set operand, the first and a later one.
    .{ .q = "FOR x IN [1, 2] RETURN x UNION ALL RETURN 3 AS x", .want = &.{ "1", "2", "3" } },
    .{ .q = "RETURN 3 AS x UNION ALL FOR x IN [1, 2] RETURN x", .want = &.{ "3", "1", "2" } },
    .{ .q = "FOR x IN [1, 2] RETURN x UNION FOR x IN [2, 3] RETURN x", .want = &.{ "1", "2", "3" } },
    .{ .q = "RETURN 'c' AS x UNION ALL FOR v IN [toUpper('a'), toUpper('b')] RETURN v AS x", .want = &.{ "'c'", "'A'", "'B'" } },
    .{ .q = "FOR v IN [toUpper('a'), toUpper('b')] RETURN v AS x UNION ALL RETURN 'c' AS x", .want = &.{ "'c'", "'A'", "'B'" } },
    .{ .q = "RETURN 2 AS x UNION ALL FOR x IN [1, 2, 3] FILTER x > 1 RETURN x", .want = &.{ "2", "2", "3" } },
    .{ .q = "FOR x IN [1, 2, 3] FILTER x > 1 RETURN x UNION ALL RETURN 2 AS x", .want = &.{ "2", "2", "3" } },
    .{ .q = "FOR x IN [1, 2, 3] RETURN x EXCEPT FOR x IN [2] RETURN x", .want = &.{ "1", "3" } },
    .{ .q = "RETURN 2 AS x INTERSECT FOR x IN [1, 2, 3] RETURN x", .want = &.{"2"} },
    .{ .q = "(FOR x IN [1, 2] RETURN x UNION ALL RETURN 3 AS x) EXCEPT ALL FOR x IN [1] RETURN x", .want = &.{ "2", "3" } },
    .{ .q = "RETURN 0 AS x UNION ALL WITH [1, 2] AS l FOR x IN l RETURN x", .want = &.{ "0", "1", "2" } },
    .{ .q = "RETURN 0 AS x UNION ALL FOR x IN $l RETURN x", .want = &.{ "0", "1", "2", "3" }, .param = nums },

    // Every operator, with and without ALL, FOR as the first operand, the later
    // one, both, and in parentheses.
    .{ .q = "FOR x IN [1, 2, 2, 3] RETURN x UNION RETURN 2 AS x", .want = &.{ "1", "2", "3" } },
    .{ .q = "RETURN 2 AS x UNION FOR x IN [2, 3, 3, 4] RETURN x", .want = &.{ "2", "3", "4" } },
    .{ .q = "FOR x IN [1, 2, 2, 3] RETURN x UNION FOR x IN [2, 3, 3, 4] RETURN x", .want = &.{ "1", "2", "3", "4" } },
    .{ .q = "(FOR x IN [1, 2, 2, 3] RETURN x) UNION FOR x IN [2, 3, 3, 4] RETURN x", .want = &.{ "1", "2", "3", "4" } },
    .{ .q = "FOR x IN [1, 2, 2, 3] RETURN x UNION ALL RETURN 2 AS x", .want = &.{ "1", "2", "2", "2", "3" } },
    .{ .q = "RETURN 2 AS x UNION ALL FOR x IN [2, 3, 3, 4] RETURN x", .want = &.{ "2", "2", "3", "3", "4" } },
    .{ .q = "FOR x IN [1, 2, 2, 3] RETURN x UNION ALL FOR x IN [2, 3, 3, 4] RETURN x", .want = &.{ "1", "2", "2", "2", "3", "3", "3", "4" } },
    .{ .q = "(FOR x IN [1, 2, 2, 3] RETURN x) UNION ALL FOR x IN [2, 3, 3, 4] RETURN x", .want = &.{ "1", "2", "2", "2", "3", "3", "3", "4" } },
    .{ .q = "FOR x IN [1, 2, 2, 3] RETURN x EXCEPT RETURN 2 AS x", .want = &.{ "1", "3" } },
    .{ .q = "RETURN 2 AS x EXCEPT FOR x IN [2, 3, 3, 4] RETURN x" },
    .{ .q = "FOR x IN [1, 2, 2, 3] RETURN x EXCEPT FOR x IN [2, 3, 3, 4] RETURN x", .want = &.{"1"} },
    .{ .q = "(FOR x IN [1, 2, 2, 3] RETURN x) EXCEPT FOR x IN [2, 3, 3, 4] RETURN x", .want = &.{"1"} },
    .{ .q = "FOR x IN [1, 2, 2, 3] RETURN x EXCEPT ALL RETURN 2 AS x", .want = &.{ "1", "2", "3" } },
    .{ .q = "RETURN 2 AS x EXCEPT ALL FOR x IN [2, 3, 3, 4] RETURN x" },
    .{ .q = "FOR x IN [1, 2, 2, 3] RETURN x EXCEPT ALL FOR x IN [2, 3, 3, 4] RETURN x", .want = &.{ "1", "2" } },
    .{ .q = "(FOR x IN [1, 2, 2, 3] RETURN x) EXCEPT ALL FOR x IN [2, 3, 3, 4] RETURN x", .want = &.{ "1", "2" } },
    .{ .q = "FOR x IN [1, 2, 2, 3] RETURN x INTERSECT RETURN 2 AS x", .want = &.{"2"} },
    .{ .q = "RETURN 2 AS x INTERSECT FOR x IN [2, 3, 3, 4] RETURN x", .want = &.{"2"} },
    .{ .q = "FOR x IN [1, 2, 2, 3] RETURN x INTERSECT FOR x IN [2, 3, 3, 4] RETURN x", .want = &.{ "2", "3" } },
    .{ .q = "(FOR x IN [1, 2, 2, 3] RETURN x) INTERSECT FOR x IN [2, 3, 3, 4] RETURN x", .want = &.{ "2", "3" } },
    .{ .q = "FOR x IN [1, 2, 2, 3] RETURN x INTERSECT ALL RETURN 2 AS x", .want = &.{"2"} },
    .{ .q = "RETURN 2 AS x INTERSECT ALL FOR x IN [2, 3, 3, 4] RETURN x", .want = &.{"2"} },
    .{ .q = "FOR x IN [1, 2, 2, 3] RETURN x INTERSECT ALL FOR x IN [2, 3, 3, 4] RETURN x", .want = &.{ "2", "3" } },
    .{ .q = "(FOR x IN [1, 2, 2, 3] RETURN x) INTERSECT ALL FOR x IN [2, 3, 3, 4] RETURN x", .want = &.{ "2", "3" } },
    // A page at the end is the whole operation's.
    .{ .q = "FOR x IN [3, 1] RETURN x UNION ALL FOR x IN [4, 2] RETURN x ORDER BY x DESC LIMIT 2", .want = &.{ "4", "3" }, .ordered = true },
    .{ .q = "RETURN 9 AS x UNION ALL FOR x IN [4, 2] RETURN x ORDER BY x OFFSET 1 LIMIT 1", .want = &.{"4"}, .ordered = true },
    .{ .q = "FOR x IN [3, 1] RETURN x UNION ALL RETURN 2 AS x ORDER BY x LIMIT 2", .want = &.{ "1", "2" }, .ordered = true },
    // An operand whose FOR has a reading body, or follows a MATCH.
    .{ .q = "RETURN 9 AS k UNION ALL FOR k IN [1, 2] MATCH (n:Uf) WHERE n.k = k RETURN n.k AS k", .want = &.{ "1", "2", "9" } },
    .{ .q = "FOR k IN [1, 2] MATCH (n:Uf) WHERE n.k = k RETURN n.k AS k UNION ALL RETURN 9 AS k", .want = &.{ "1", "2", "9" } },
    .{ .q = "RETURN 9 AS x UNION ALL MATCH (n:Uf) FOR x IN n.l RETURN x", .want = &.{ "1", "2", "3", "9" } },
    .{ .q = "MATCH (n:Uf) FOR x IN n.l FILTER x > 1 RETURN x UNION ALL RETURN 9 AS x", .want = &.{ "2", "3", "9" } },
    .{ .q = "RETURN 1 AS x UNION ALL FOR x IN 5 RETURN x", .code = "22G03", .err = error.TypeMismatch },

    // Subqueries.
    .{ .q = "CALL { FOR x IN [1, 2] RETURN x } RETURN x", .want = &.{ "1", "2" } },
    .{ .q = "CALL { FOR x IN [1, 2] FILTER x > 1 RETURN x } RETURN x", .want = &.{"2"} },
    .{ .q = "MATCH (n:Uf) WHERE n.k IN (FOR x IN [1, 2] RETURN x) RETURN n.k AS k", .want = &.{ "1", "2" } },
    .{ .q = "MATCH (n:Uf) WHERE n.k IN (FOR x IN [1, 2] FILTER x > 1 RETURN x) RETURN n.k AS k", .want = &.{"2"} },

    // A CTE's value, and a recursive CTE's recursive term.
    .{ .q = "WITH e AS (RETURN 2 AS n) FOR r IN e RETURN r.n AS n", .want = &.{"2"} },
    .{ .q = "WITH RECURSIVE nums AS (RETURN 1 AS n UNION ALL FOR p IN nums FILTER p.n < 5 RETURN p.n + 1 AS n) RETURN size(nums) AS s", .want = &.{"5"} },
    .{ .q = "WITH RECURSIVE nums AS (RETURN 1 AS n UNION ALL FOR p IN nums FILTER p.n < 5 RETURN p.n + 1 AS n) FOR r IN nums RETURN r.n AS n", .want = &.{ "1", "2", "3", "4", "5" } },
    .{ .q = "WITH RECURSIVE nums AS (RETURN 1 AS n UNION ALL FOR p IN nums FILTER p.n < 5 RETURN p.n + 1 AS n) FOR r IN nums FILTER r.n > 3 RETURN r.n AS n", .want = &.{ "4", "5" } },
    .{ .q = "WITH RECURSIVE nums AS (RETURN 1 AS n UNION ALL FOR p IN nums FILTER p.n < 5 RETURN p.n + 1 AS n) FOR r IN nums RETURN sum(r.n) AS s", .want = &.{"15"} },
    // UNION ends a cycle; UNION ALL stops at the 100-iteration cap.
    .{ .q = "WITH RECURSIVE c AS (RETURN 1 AS n UNION FOR p IN c RETURN 3 - p.n AS n) RETURN size(c) AS s", .want = &.{"2"} },
    .{ .q = "WITH RECURSIVE c AS (RETURN 1 AS n UNION ALL FOR p IN c RETURN 3 - p.n AS n) RETURN size(c) AS s", .want = &.{"101"} },
    // Two rows an iteration: the filter keeps the frontier bounded.
    .{ .q = "WITH RECURSIVE t AS (RETURN 1 AS n UNION FOR p IN t FOR s IN [p.n * 2, p.n * 2 + 1] FILTER s < 8 RETURN s AS n) RETURN size(t) AS s", .want = &.{"7"} },

    // Bodies that write, a row per element.
    .{ .q = "FOR i IN [1, 2] CREATE (:Uc {i: i})" },
    .{ .q = "FOR i IN [3] INSERT (:Uc {i: i})" },
    .{ .q = "FOR i IN $l CREATE (:Uc {i: i + 10})", .param = nums },
    .{ .q = "MATCH (n:Uc) RETURN n.i AS i", .want = &.{ "1", "2", "3", "11", "12", "13" } },
    .{ .q = "FOR i IN [3, 3, 4] MERGE (:Um {i: i})" },
    .{ .q = "MATCH (n:Um) RETURN n.i AS i", .want = &.{ "3", "4" } },
    .{ .q = "WITH [5, 6] AS l FOR i IN l CREATE (:Uw {i: i})" },
    .{ .q = "LET l = [7, 8] FOR i IN l CREATE (:Uw {i: i})" },
    .{ .q = "LET $p = [9] FOR i IN $p CREATE (:Uw {i: i})" },
    .{ .q = "WITH $l AS l FOR i IN l CREATE (:Uw {i: i})", .param = nums },
    .{ .q = "MATCH (n:Uw) RETURN n.i AS i", .want = &.{ "1", "2", "3", "5", "6", "7", "8", "9" } },
    .{ .q = "FOR i IN [1, 2] CREATE (n:Ur {i: i}) RETURN n.i AS i", .want = &.{ "1", "2" } },
    .{ .q = "FOR i IN [1, 2] CREATE (n:Ur {i: i + 2}) RETURN count(*) AS c", .want = &.{"2"} },
    .{ .q = "FOR i IN [1, 2] MATCH (n:Ur) WHERE n.i = i SET n.x = i * 10 RETURN n.x AS x", .want = &.{ "10", "20" } },
    .{ .q = "WITH [3, 4] AS l FOR i IN l MATCH (n:Ur) WHERE n.i = i SET n.x = i * 10 RETURN n.x AS x", .want = &.{ "30", "40" } },
    .{ .q = "FOR i IN [1, 2] MATCH (n:Ur) WHERE n.i = i CREATE (n)-[:Ue]->(:Ut {i: i}) RETURN i", .want = &.{ "1", "2" } },
    .{ .q = "MATCH (a:Ur)-[:Ue]->(b:Ut) RETURN a.i AS a, b.i AS b", .want = &.{ "1, 1", "2, 2" } },
    .{ .q = "MATCH (n:Ur) WITH n.i AS a FOR j IN [1, 2] CREATE (:Uj {a: a, j: j})" },
    .{ .q = "MATCH (n:Uj) RETURN count(*) AS c", .want = &.{"8"} },
    .{ .q = "FOR i IN [3, 4] MATCH (n:Ur) WHERE n.i = i DELETE n" },
    .{ .q = "MATCH (n:Ur) RETURN n.i AS i", .want = &.{ "1", "2" } },
    // A WITH that keeps no row writes nothing.
    .{ .q = "WITH [1] AS l LIMIT 0 FOR i IN l CREATE (:Un {i: i})" },
    .{ .q = "WITH 1 AS k WHERE k > 5 FOR i IN [1] CREATE (:Un {i: i})" },
    // A body that writes runs per element of one list.
    .{ .q = "FOR p IN [[1]] FOR i IN p CREATE (:Uq {i: i})" },
    .{ .q = "MATCH (n:Uq) RETURN n.i AS i", .want = &.{"1"} },
    .{ .q = "MATCH (n:Un) RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "WITH 1 AS k WHERE k < 5 FOR i IN [k, 2] CREATE (n:Uv {i: i}) RETURN n.i AS i", .want = &.{ "1", "2" } },
    // Any element that fails undoes the statement.
    .{ .q = "FOR i IN [1, 0] CREATE (:Uz {v: 10 / i})", .code = "22012", .err = error.DivisionByZero },
    .{ .q = "MATCH (n:Uz) RETURN count(*) AS c", .want = &.{"0"} },

    // UNWIND is a name like any other (21.3).
    .{ .q = "CREATE (:Unwind {unwind: 7})" },
    .{ .q = "MATCH (unwind:Unwind) RETURN unwind.unwind AS unwind", .want = &.{"7"} },
    .{ .q = "MATCH (unwind:Unwind) WHERE unwind.unwind = 7 SET unwind.k = 1 RETURN unwind.k AS k", .want = &.{"1"} },
    .{ .q = "RETURN 1 AS unwind", .want = &.{"1"} },
    .{ .q = "WITH 1 AS unwind RETURN unwind + 1 AS x", .want = &.{"2"} },
    .{ .q = "LET unwind = [4, 5] RETURN unwind[0] AS x", .want = &.{"4"} },
    .{ .q = "FOR unwind IN [1, 2] RETURN unwind", .want = &.{ "1", "2" } },
    .{ .q = "FOR UNWIND IN [1, 2] RETURN UNWIND ORDER BY UNWIND DESC", .want = &.{ "2", "1" }, .ordered = true },
};

/// A clause after a FOR takes effect or is refused: never parsed and dropped.
const clause_cases = [_]Case{
    // FILTER before a body that writes or deletes: only the elements it keeps.
    .{ .q = "FOR i IN [1, 2, 3, 4] FILTER i > 3 CREATE (:Fc {i: i})" },
    .{ .q = "FOR i IN [1, 2, 3, 4] FILTER WHERE i > 3 INSERT (:Fc {i: i + 10})" },
    .{ .q = "FOR i IN [1, 2, 3, 4] FILTER i > 1 FILTER i < 3 CREATE (:Fc {i: i + 20})" },
    .{ .q = "FOR i IN [1, null, 4] FILTER i > 3 CREATE (:Fc {i: i + 30})" },
    .{ .q = "FOR i IN [1, 2] FILTER i > 9 CREATE (:Fc {i: i})" },
    .{ .q = "FOR i IN [5, 6] WITH OFFSET o FILTER o > 0 CREATE (:Fc {i: i + 40})" },
    .{ .q = "FOR i IN [5, 6] WITH ORDINALITY o FILTER o < 2 CREATE (:Fc {i: i + 50})" },
    .{ .q = "WITH [1, 2] AS l FOR i IN l FILTER i > 1 CREATE (:Fc {i: i + 60})" },
    .{ .q = "LET l = [1, 2] FOR i IN l FILTER i > 1 CREATE (:Fc {i: i + 70})" },
    .{ .q = "FOR i IN $l FILTER i > 2 CREATE (:Fc {i: i + 80})", .param = nums },
    .{ .q = "FOR i IN [1, 2] FILTER i > 1 CREATE (n:Fc {i: i + 90}) RETURN n.i AS i", .want = &.{"92"} },
    .{ .q = "FOR i IN [1, 2, 3] FILTER i > 1 CREATE (n:Fc {i: i + 100}) RETURN count(*) AS c", .want = &.{"2"} },
    .{ .q = "MATCH (n:Fc) RETURN n.i AS i", .want = &.{ "4", "14", "22", "34", "46", "55", "62", "72", "83", "92", "102", "103" } },
    .{ .q = "FOR i IN [1, 2, 3] FILTER i > 2 MERGE (:Fm {i: i})" },
    .{ .q = "MATCH (n:Fm) RETURN n.i AS i", .want = &.{"3"} },
    .{ .q = "CREATE (:Fs {i: 1}), (:Fs {i: 2}), (:Fs {i: 3})" },
    .{ .q = "FOR i IN [1, 2, 3] FILTER i > 2 MATCH (n:Fs) WHERE n.i = i SET n.x = 9" },
    .{ .q = "MATCH (n:Fs) WHERE n.x = 9 RETURN n.i AS i", .want = &.{"3"} },
    .{ .q = "FOR i IN [1, 2, 3] FILTER i > 2 MATCH (n:Fs) SET n.y = i" },
    .{ .q = "MATCH (n:Fs) WHERE n.y = 3 RETURN n.i AS i", .want = &.{ "1", "2", "3" } },
    .{ .q = "FOR i IN [1, 2] FILTER i > 9 MATCH (n:Fs) DELETE n" },
    .{ .q = "FOR i IN [1, 2, 3] FILTER i > 2 MATCH (n:Fs) WHERE n.i = i REMOVE n.x" },
    .{ .q = "MATCH (n:Fs) WHERE n.x = 9 RETURN n.i AS i" },
    .{ .q = "FOR i IN [1, 2, 3] FILTER i > 2 MATCH (n:Fs {i: i}) DETACH DELETE n" },
    .{ .q = "MATCH (n:Fs) RETURN n.i AS i", .want = &.{ "1", "2" } },
    .{ .q = "FOR i IN [1, 2] FILTER i > 1 MATCH (n:Fs) WHERE n.i = i CREATE (n)-[:Fe]->(:Ft {i: i})", .want = &.{"1, 1"} },
    .{ .q = "MATCH (a:Fs)-[:Fe]->(b:Ft) RETURN a.i AS a, b.i AS b", .want = &.{"2, 2"} },
    .{ .q = "MATCH (n:Fs) FOR i IN [1, 2] FILTER i > n.i CREATE (:Fn {i: i})" },
    .{ .q = "MATCH (n:Fs) WITH n.i AS a FOR i IN [1, 2] FILTER i > a CREATE (:Fn {i: i + 10})" },
    .{ .q = "MATCH (n:Fn) RETURN n.i AS i", .want = &.{ "2", "12" } },
    // Between a MATCH and its write, after the FOR.
    .{ .q = "FOR i IN [1, 2] MATCH (n:Fs) FILTER n.i = i SET n.z = i" },
    .{ .q = "FOR i IN [1, 2] MATCH (n:Fs) FILTER n.i = i AND i > 1 SET n.z = 7" },
    .{ .q = "MATCH (n:Fs) RETURN n.i AS i, n.z AS z", .want = &.{ "1, 1", "2, 7" } },
    // A LET, an ORDER BY or a page before a write.
    .{ .q = "FOR i IN [1, 2] LET y = i * 10 CREATE (:Fl {i: y})" },
    .{ .q = "FOR i IN [1, 2] LET y = i * 10 FILTER y > 10 CREATE (:Fl {i: y + 1})" },
    .{ .q = "FOR i IN [1, 2] FILTER i > 1 LET y = i * 10 CREATE (:Fl {i: y + 2})" },
    .{ .q = "MATCH (n:Fl) RETURN n.i AS i", .want = &.{ "10", "20", "21", "22" } },
    .{ .q = "FOR i IN [3, 1, 2] LIMIT 1 CREATE (:Fp {i: i})" },
    .{ .q = "FOR i IN [3, 1, 2] ORDER BY i LIMIT 1 CREATE (:Fp {i: i + 10})" },
    .{ .q = "FOR i IN [3, 1, 2] OFFSET 2 CREATE (:Fp {i: i + 20})" },
    .{ .q = "FOR i IN [1, 2, 3] WITH i ORDER BY i DESC LIMIT 1 CREATE (:Fp {i: i + 30})", .code = "0A000", .err = error.WriteClauseNotApplied },
    .{ .q = "FOR i IN [1, 2, 3] WITH i WHERE i > 2 CREATE (:Fp {i: i + 40})", .code = "0A000", .err = error.WriteClauseNotApplied },
    .{ .q = "MATCH (n:Fp) RETURN n.i AS i", .want = &.{ "3", "11", "22" } },
    .{ .q = "FOR i IN [1, 2, 3] CREATE (n:Fr {i: i}) RETURN n.i AS i ORDER BY i DESC LIMIT 1", .want = &.{"3"} },
    .{ .q = "FOR i IN [1, 2] FOR j IN [i] FILTER j > 1 CREATE (:Fq {i: j})" },
    .{ .q = "MATCH (n:Fq) RETURN n.i AS i", .want = &.{"2"} },

    // Reads: FILTER in every position a FOR has.
    .{ .q = "FOR i IN range(1, 101) FILTER i % 2 = 0 RETURN count(i) AS c", .want = &.{"50"} },
    .{ .q = "FOR i IN [1, 2, 3, 4] FILTER WHERE i > 1 FILTER WHERE i < 4 RETURN sum(i) AS s", .want = &.{"5"} },
    .{ .q = "FOR i IN [1, 2] FILTER null RETURN i" },
    .{ .q = "FOR i IN [5, 6] WITH ORDINALITY o FILTER o = 2 RETURN i, o", .want = &.{"6, 2"} },
    .{ .q = "FOR i IN [1, 1, 2] FILTER i < 2 RETURN i, count(*) AS c GROUP BY i", .want = &.{"1, 2"} },
    .{ .q = "FOR i IN [1, 2, 3] FILTER i > 1 FOR j IN [i, 9] RETURN i, j", .want = &.{ "2, 2", "2, 9", "3, 3", "3, 9" } },
    .{ .q = "FOR i IN [1, 2, 3] FILTER i > 1 FOR j IN [i, 9] FILTER j < 3 RETURN i, j", .want = &.{"2, 2"} },
    .{ .q = "RETURN [1, 2, 3] AS l NEXT FOR i IN l FILTER i > 2 RETURN i", .want = &.{"3"} },
    .{ .q = "FOR i IN [1, 2, 3] FILTER i > 1 RETURN i NEXT FILTER i < 3 RETURN i", .want = &.{"2"} },
    .{ .q = "FOR i IN [1, 2, 3] FILTER i > 1 RETURN i NEXT RETURN sum(i) AS s", .want = &.{"5"} },
    .{ .q = "FOR i IN [1, 2, 3] FILTER i > 1 WITH i WHERE i < 3 RETURN i", .want = &.{"2"} },
    .{ .q = "FOR i IN [1, 2, 3] FILTER i > 1 MATCH (n:Fs) WHERE n.i = i RETURN n.i AS i", .want = &.{"2"} },
    .{ .q = "FOR i IN [1, 2] MATCH (n:Fs) FILTER n.i = i RETURN n.i AS i", .want = &.{ "1", "2" } },
    .{ .q = "FOR i IN [1, 2, 3] FILTER i > 2 OPTIONAL MATCH (n:Fs) WHERE n.i = i RETURN i, n.i AS k", .want = &.{"3, null"} },
    .{ .q = "MATCH (n:Fs) RETURN n.i AS k, COUNT { FOR i IN [1, 2] FILTER i > n.i RETURN i } AS c", .code = "42000", .err = error.UnexpectedToken },
    .{ .q = "MATCH (n:Fs) WHERE EXISTS { FOR i IN [1, 2] FILTER i > n.i RETURN i } RETURN n.i AS k", .want = &.{"1"} },
    .{ .q = "FOR i IN [1, 2, 3] FILTER i > 1 RETURN i EXCEPT FOR i IN [1, 2, 3] FILTER i > 2 RETURN i", .want = &.{"2"} },
    .{ .q = "FOR i IN [1, 2, 3] FILTER i > 1 AND i < 3 RETURN i UNION FOR i IN [3, 4] FILTER i > 3 RETURN i", .want = &.{ "2", "4" } },
    // A FILTER over names nothing binds is an error, not an empty answer.
    .{ .q = "FOR i IN [1, 2] FILTER j > 1 RETURN i", .code = "42000", .err = error.VariableNotInScope },

    // A FOR that keeps no row leaves nothing for what follows it to read.
    .{ .q = "FOR i IN [1, 2] FILTER i > 9 MATCH (n:Fs) RETURN n.i AS i" },
    .{ .q = "FOR i IN [1, 2] FILTER i > 9 MATCH (n:Fs) RETURN count(*) AS c", .want = &.{"0"} },
    .{ .q = "FOR i IN [] MATCH (n:Fs) RETURN n.i AS i" },
    .{ .q = "FOR i IN [1, 2] FILTER i > 9 OPTIONAL MATCH (n:Fs) RETURN i, n.i AS k" },
    .{ .q = "FOR i IN [1, 2] FILTER i > 9 WITH i AS j RETURN j" },
    .{ .q = "FOR i IN [1, 2] FILTER i > 9 FOR j IN [1, 2] RETURN j" },
    .{ .q = "MATCH (m:Fnone) WITH m MATCH (n:Fs) RETURN n.i AS i" },
    .{ .q = "MATCH (n:Fs) WITH n.i AS k WHERE k > 9 WITH k AS j RETURN j" },
    // A subquery in the condition reads the loop variable, before any write.
    .{ .q = "FOR i IN [1, 5] FILTER EXISTS { MATCH (n:Fs) WHERE n.i = i } RETURN i", .want = &.{"1"} },
    .{ .q = "FOR i IN [1, 5] FILTER NOT EXISTS { MATCH (n:Fs) WHERE n.i = i } RETURN i", .want = &.{"5"} },
    .{ .q = "FOR i IN [1, 5] FILTER COUNT { MATCH (n:Fs) WHERE n.i = i } > 0 FILTER i < 3 RETURN count(*) AS c", .want = &.{"1"} },
    .{ .q = "FOR i IN [1, 5] FILTER i IN (MATCH (n:Fs) RETURN n.i AS k) RETURN i", .want = &.{"1"} },
    // An aggregate has no rows to read there.
    .{ .q = "FOR i IN [1, 2] FILTER count(*) > 1 RETURN i", .code = "42803", .err = error.AggregateInRowFilter },
    .{ .q = "FOR i IN [1, 2] LET y = sum(i) RETURN y", .code = "42803", .err = error.AggregateInRowFilter },
    .{ .q = "FOR i IN [1, 2] FILTER count(*) > 1 CREATE (:Fz {i: i})", .code = "42803", .err = error.AggregateInRowFilter },
    // In the order written: the division is not reached.
    .{ .q = "FOR i IN [0, 2] FILTER i > 0 LET y = 10 / i FILTER y = 5 RETURN y", .want = &.{"5"} },
    .{ .q = "FOR i IN [2, 0] LET y = 10 / i CREATE (:Fz {i: y})", .code = "22012", .err = error.DivisionByZero },

    // LET after a FOR.
    .{ .q = "FOR i IN [1, 2] LET y = i * 10, z = y + i RETURN i, y, z", .want = &.{ "1, 10, 11", "2, 20, 22" } },
    .{ .q = "FOR i IN [1, 2] LET y = i * 10 WITH y WHERE y > 10 RETURN y", .want = &.{"20"} },
    .{ .q = "FOR i IN [1, 2] LET y = i MATCH (n:Fs) WHERE n.i = y RETURN n.i AS i, y", .want = &.{ "1, 1", "2, 2" } },
    .{ .q = "FOR i IN [1, 2] WITH OFFSET o LET y = i + o FOR j IN [y, o] FILTER j > 0 LET k = j + y RETURN i, k", .want = &.{ "1, 2", "2, 6", "2, 4" } },
    .{ .q = "MATCH (n:Fs) FOR i IN [1, 2] LET y = i + n.i FILTER y > 3 RETURN n.i AS k, y", .want = &.{"2, 4"} },
    .{ .q = "FOR i IN [1, 2] LET i = 5 RETURN i", .code = "42000", .err = error.UnexpectedToken },
    .{ .q = "FOR i IN [1, 2] LET y = 5 LET y = 6 RETURN y", .code = "42000", .err = error.UnexpectedToken },
    .{ .q = "FOR i IN [1, 2] LET y = z, z = 1 RETURN y", .code = "42000", .err = error.VariableNotInScope },
    .{ .q = "FOR i IN [1, 2] LET y = i * 10 RETURN i, y", .want = &.{ "1, 10", "2, 20" } },
    .{ .q = "FOR i IN [1, 2] LET y = i * 10 FILTER y > 10 RETURN y", .want = &.{"20"} },
    .{ .q = "FOR i IN [1, 2] FILTER i > 1 LET y = i * 10 RETURN y", .want = &.{"20"} },
    .{ .q = "FOR i IN [1, 2] FILTER i > 1 LET y = i * 10, z = i + 1 RETURN y, z", .want = &.{"20, 3"} },
    .{ .q = "FOR i IN [1, 2] LET y = i * 10 RETURN sum(y) AS s", .want = &.{"30"} },
    .{ .q = "FOR i IN [1, 2] LET y = [i, 5] FOR j IN y FILTER j < 5 RETURN j", .want = &.{ "1", "2" } },

    // ORDER BY and the page as a statement of their own (14.9).
    .{ .q = "FOR i IN [3, 1, 2] ORDER BY i RETURN i", .want = &.{ "1", "2", "3" }, .ordered = true },
    .{ .q = "FOR i IN [3, 1, 2] ORDER BY i LIMIT 2 RETURN i", .want = &.{ "1", "2" }, .ordered = true },
    .{ .q = "FOR i IN [3, 1, 2] ORDER BY i DESC OFFSET 1 LIMIT 1 RETURN i", .want = &.{"2"} },
    .{ .q = "FOR i IN [3, 1, 2] LIMIT 1 RETURN i", .want = &.{"3"} },
    .{ .q = "FOR i IN [3, 1, 2] OFFSET 2 RETURN i", .want = &.{"2"} },
    .{ .q = "FOR i IN [3, 1, 2] LIMIT 2 RETURN sum(i) AS s", .want = &.{"4"} },
    .{ .q = "FOR i IN [3, 1, 2] FILTER i < 3 ORDER BY i LIMIT 1 RETURN i", .want = &.{"1"} },
    .{ .q = "MATCH (n:Fs) FOR i IN [n.i, 5] FILTER i < 5 RETURN i ORDER BY i DESC LIMIT 1", .want = &.{"2"} },

    // Not GQL after a FOR.
    .{ .q = "FOR i IN [1, 2] WHERE i > 1 CREATE (:Fz {i: i})", .code = "42000", .err = error.UnexpectedToken },
    .{ .q = "FOR i IN [1, 2] FILTER i > 1 WHERE i < 3 RETURN i", .code = "42000", .err = error.UnexpectedToken },
    .{ .q = "FOR i IN [1, 2] RETURN i FILTER i > 1", .code = "42000", .err = error.UnexpectedToken },
    .{ .q = "FOR i IN [1, 2] RETURN i WHERE i > 1", .code = "42000", .err = error.UnexpectedToken },
    .{ .q = "FOR i IN [1, 2] RETURN i LIMIT 1 LIMIT 2", .code = "42000", .err = error.UnexpectedToken },
    .{ .q = "FOR i IN [1, 2] RETURN i LIMIT 1 ORDER BY i", .code = "42000", .err = error.UnexpectedToken },
    .{ .q = "MATCH (n:Fz) RETURN count(*) AS c", .want = &.{"0"} },
};

const all_cases = for_cases ++ clause_cases ++ for_table.parts_before ++ for_table.query_field_cases ++ for_table.written_after ++ for_table.subquery_and_star ++
    for_table.call_over_rows ++ for_table.rebound_by_call ++ for_table.grouped_over_nothing ++ for_table.insert_after_match ++ for_table.named_writes ++ for_table.property_maps ++ for_table.ordered_stages;

/// UNWIND as a clause, in every position it was or could be written in.
const refused = [_][]const u8{
    "UNWIND [1, 2] AS x RETURN x",
    "unwind [1, 2] AS x RETURN x",
    "UNWIND $l AS x RETURN x",
    "UNWIND range(1, 3) AS x RETURN x",
    "UNWIND [1, 2] AS x WHERE x > 1 RETURN x",
    "UNWIND [1] AS x CREATE (:Bad {x: x})",
    "UNWIND [1] AS x MERGE (:Bad {x: x})",
    "UNWIND [1] AS x INSERT (:Bad {x: x})",
    "MATCH (n:Uf) UNWIND n.l AS x RETURN x",
    "MATCH (n:Uf) WHERE n.k = 1 UNWIND n.l AS x RETURN x",
    "MATCH (n:Uf) WITH n.l AS l UNWIND l AS x RETURN x",
    "MATCH (n:Uf) WITH n UNWIND n.l AS x RETURN x",
    "MATCH (n:Uf) WITH n.l AS l WHERE l IS NOT NULL UNWIND l AS x RETURN x",
    "MATCH (n:Uf) LET l = n.l UNWIND l AS x RETURN x",
    "WITH [1, 2] AS l UNWIND l AS x RETURN x",
    "WITH 1 AS one UNWIND [1] AS x CREATE (:Bad {x: x})",
    "WITH 1 AS one UNWIND [1] AS x MATCH (n:Uf) SET n.bad = x",
    "WITH 1 AS one UNWIND [1] AS x MATCH (n:Uf) DELETE n",
    "LET l = [1, 2] UNWIND l AS x RETURN x",
    "LET $p = [1, 2] UNWIND $p AS x RETURN x",
    "FOR x IN [[1]] UNWIND x AS y RETURN y",
    "FOR x IN [1] FILTER x = 1 UNWIND [x] AS y RETURN y",
    "CREATE (:Bad) UNWIND [1] AS x RETURN x",
    "MATCH (n:Uf) SET n.bad = 1 UNWIND [1] AS x RETURN x",
    "CALL { UNWIND [1] AS x RETURN x } RETURN x",
    "CALL { RETURN 1 AS y } UNWIND [y] AS x RETURN x",
    "MATCH (n:Uf) WHERE n.k IN (UNWIND [1] AS x RETURN x) RETURN n.k",
    "MATCH (n:Uf) WHERE EXISTS { UNWIND [1] AS x RETURN x } RETURN n.k",
    "UNWIND [1] AS x RETURN x UNION RETURN 2 AS x",
    "RETURN 2 AS x UNION UNWIND [1] AS x RETURN x",
    "RETURN 2 AS x EXCEPT ALL UNWIND [1] AS x RETURN x",
    "(RETURN 2 AS x UNION ALL UNWIND [1] AS x RETURN x) EXCEPT RETURN 1 AS x",
    "RETURN 1 AS y NEXT UNWIND [y] AS x RETURN x",
    "WITH RECURSIVE c AS (RETURN 1 AS n UNION ALL UNWIND c AS p WHERE p.n < 5 RETURN p.n + 1 AS n) RETURN c",
    "WITH RECURSIVE c AS (RETURN 1 AS n UNION ALL FOR p IN c FILTER p.n < 5 RETURN p.n + 1 AS n) UNWIND c AS x RETURN x",
    "WITH c AS (UNWIND [1] AS x RETURN x) RETURN c",
    "EXPLAIN UNWIND [1] AS x RETURN x",
    "PROFILE UNWIND [1] AS x RETURN x",
    "PROFILE WITH 1 AS one UNWIND [1] AS x RETURN x",
    "RETURN 1 AS a; UNWIND [1] AS x RETURN x",
};

fn saysNotGql(message: []const u8) bool {
    return std.mem.indexOf(u8, message, "UNWIND is not GQL") != null and
        std.mem.indexOf(u8, message, "FOR x IN <list>") != null;
}

test "UNWIND as a clause is a 42000 syntax error that names FOR, in every position" {
    var failed: usize = 0;
    for (refused) |q| {
        var outcome = try geode.parseGqlOutcome(q, testing.allocator, .{});
        defer outcome.deinit();
        switch (outcome) {
            .Ok => {
                std.debug.print("  parsed: {s}\n", .{q});
                failed += 1;
            },
            .Err => |e| if (!std.mem.eql(u8, e.code, "42000") or !saysNotGql(e.msg)) {
                std.debug.print("  {s}: {s} {s}\n", .{ q, e.code, e.msg });
                failed += 1;
            },
        }
    }
    try testing.expectEqual(@as(usize, 0), failed);
}

test "an error elsewhere near a variable named unwind does not blame a clause" {
    for ([_][]const u8{ "MATCH (unwind:X) RETURN unwind unwind", "RETURN unwind.", "MATCH (n) RETURN n ORDER unwind", "MATCH (n) WHERE n.k IN (unwind[0], 9) RETURN n", "WITH [1] AS unwind WHERE 1 IN (unwind) RETURN 1 AS x" }) |q| {
        var outcome = try geode.parseGqlOutcome(q, testing.allocator, .{});
        defer outcome.deinit();
        try testing.expect(outcome == .Err);
        try testing.expect(!saysNotGql(outcome.Err.msg));
    }
}

test "FOR does what UNWIND did, in every session mode, and leaks nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const all = all_cases;
    var cases: [all.len]harness.Case = undefined;
    for (all, &cases) |c, *o| {
        o.* = .{ .q = c.q, .want = c.want, .ordered = c.ordered, .err = c.err };
        if (c.param) |p| {
            const items = try aa.alloc(Value, p.values.len);
            for (p.values, items) |v, *i| i.* = .{ .Int = v };
            const params = try aa.alloc(harness.Param, 1);
            params[0] = .{ .name = p.name, .value = .{ .List = items } };
            o.params = params;
        }
    }
    try harness.inEveryMode("FOR for UNWIND", &cases);
}

// ---------------------------------------------------------------------------
// The read budget and the cancel flag inside a recursive CTE.

fn run(allocator: std.mem.Allocator, query: []const u8) !execution.ExecutionResult {
    var parsed = try geode.parseGql(query, allocator);
    defer parsed.deinit();
    const catalog = try execution.ensureCatalogInstance(testing.allocator);
    const ctx = execution.ExecutionContext{ .catalog = catalog };
    return execution.executeStatementWithContext(allocator, parsed.program.statements[0], ctx);
}

/// 40 doublings are 2^40 rows: only a poll inside the recursion ends it.
const doubling = "WITH RECURSIVE c AS (RETURN 1 AS n UNION ALL FOR p IN c FOR s IN [1, 2] FILTER p.n < 40 RETURN p.n + 1 AS n) RETURN size(c) AS s";

const Canceller = struct {
    flag: std.atomic.Value(bool) = .init(false),
    fn fire(self: *Canceller) void {
        testing.io.sleep(.fromMilliseconds(300), .awake) catch {};
        self.flag.store(true, .release);
    }
};

test "a recursive CTE over FOR stops when it is cancelled mid-recursion" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    defer execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    var c = Canceller{};
    const thread = try std.Thread.spawn(.{}, Canceller.fire, .{&c});
    defer thread.join();
    read_budget.setStreamCancelSource(&c.flag);
    defer read_budget.setStreamCancelSource(null);
    try testing.expectError(error.ReadQueryCancelled, run(arena.allocator(), doubling));
}

test "a recursive CTE over FOR stops at the read budget" {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    defer execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    read_budget.setBudgetBytesForTest(16 * 1024 * 1024);
    defer read_budget.setBudgetBytesForTest(0);
    try testing.expectError(error.ReadQueryBudgetExceeded, run(arena.allocator(), doubling));
}

/// Both read a flag that is already set, and a list of five million elements
/// under a budget of 16 MiB, wherever the FOR stands.
const leading = [_]struct { q: []const u8, big: []const u8, writes: bool = false }{
    .{ .q = "FOR x IN [1] RETURN x", .big = "FOR x IN range(0, 5000000) RETURN count(*) AS c" },
    .{ .q = "FOR x IN [1] FOR y IN [x] RETURN y", .big = "FOR x IN [1] FOR y IN range(0, 5000000) FILTER y < 0 RETURN y" },
    .{ .q = "FOR x IN [1] WITH x RETURN x", .big = "FOR x IN range(0, 5000000) WITH x RETURN sum(x) AS s" },
    .{ .q = "FOR x IN [1] CREATE (:Bz {k: x})", .big = "FOR x IN range(0, 5000000) FILTER x < 0 CREATE (:Bz {k: x})", .writes = true },
    .{ .q = "FOR x IN [1] MERGE (:Bz {k: x})", .big = "FOR x IN range(0, 5000000) FILTER x < 0 MERGE (:Bz {k: x})", .writes = true },
    .{ .q = "WITH 1 AS a FOR x IN [a] CREATE (:Bz {k: x})", .big = "WITH 0 AS a FOR x IN range(a, 5000000) FILTER x < a CREATE (:Bz {k: x})", .writes = true },
};

test "a statement that starts with a FOR observes the cancel flag" {
    defer execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var flag = std.atomic.Value(bool).init(true);
    for ([_]bool{ true, false }) |stream| {
        read_budget.setStreamCancelSource(if (stream) &flag else null);
        read_budget.setWatchdogCancelSource(if (stream) null else &flag);
        defer read_budget.setStreamCancelSource(null);
        defer read_budget.setWatchdogCancelSource(null);
        for (leading) |c| {
            testing.expectError(if (c.writes) error.WriteQueryCancelled else error.ReadQueryCancelled, run(arena.allocator(), c.q)) catch |err| {
                std.debug.print("  {s}\n", .{c.q});
                return err;
            };
        }
    }
    const left = try run(arena.allocator(), "MATCH (n:Bz) RETURN count(*) AS c");
    try testing.expectEqual(@as(i64, 0), left.rows[0][0].Int);
}

/// Each runs to its end unless the loop named by `why` polls: `after` is past
/// the polls of the steps before it.
const polled = [_]struct { q: []const u8, after: u64, why: []const u8 }{
    .{ .q = "FOR a IN range(0, 1000) FOR b IN [] RETURN count(*) AS c", .after = 1500, .why = "rows whose list is empty" },
    .{ .q = "FOR a IN range(0, 1000) ORDER BY a LIMIT 1000 FILTER a < 0 RETURN a", .after = 2500, .why = "a FILTER after a page" },
    .{ .q = "FOR a IN range(0, 1000) ORDER BY a LIMIT 1000 LET b = a + 1 RETURN count(*) AS c", .after = 2500, .why = "a LET after a page" },
    .{ .q = "FOR a IN range(0, 1000) RETURN a + 1 AS b", .after = 1500, .why = "the projection" },
    .{ .q = "FOR a IN range(0, 1000) RETURN sum(a) AS s", .after = 1500, .why = "an aggregate" },
    .{ .q = "FOR a IN range(0, 1000) WITH a % 3 AS g, count(*) AS c RETURN g, c", .after = 1500, .why = "an implicit grouping" },
    .{ .q = "FOR a IN range(0, 1000) RETURN a % 3 AS g, count(*) AS c GROUP BY g", .after = 1500, .why = "a GROUP BY" },
    .{ .q = "FOR a IN range(0, 1000) RETURN a ORDER BY a", .after = 2500, .why = "the keys of a RETURN's ORDER BY" },
    .{ .q = "FOR a IN range(0, 1000) RETURN DISTINCT a", .after = 2500, .why = "DISTINCT" },
    .{ .q = "FOR a IN range(0, 1000) WITH a ORDER BY a LIMIT 3 RETURN a", .after = 2500, .why = "the keys of a WITH's ORDER BY" },
};

test "a FOR and every step over its rows poll the cancel" {
    defer execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    // A statement polls only under a budget or a cancel source.
    var flag = std.atomic.Value(bool).init(false);
    read_budget.setStreamCancelSource(&flag);
    defer read_budget.setStreamCancelSource(null);
    defer read_budget.setCancelAfterChecksForTest(null);
    var failed: usize = 0;
    for (polled) |c| {
        read_budget.setCancelAfterChecksForTest(null);
        _ = try run(arena.allocator(), c.q);
        read_budget.setCancelAfterChecksForTest(c.after);
        if (run(arena.allocator(), c.q)) |_| {} else |err| {
            if (err == error.ReadQueryCancelled) continue;
            std.debug.print("  {s}: {s}\n", .{ c.q, @errorName(err) });
        }
        std.debug.print("  {s}: {s} did not poll\n", .{ c.q, c.why });
        failed += 1;
    }
    try testing.expectEqual(@as(usize, 0), failed);
}

/// 300 x 300 pairs when the chains join before a map is read; every step of a
/// join polls, so the unfixed join ends at the limit.
const narrowed = [_][]const u8{
    "MATCH (n:Sp {k: 5})-[r]->(m:Tp), (o:Tp {k: 5}) RETURN count(*) AS c",
    "FOR x IN [5, 9] MATCH (n:Sp {k: x})-[r]->(m:Tp), (o:Tp {k: x}) RETURN count(*) AS c",
    "WITH 5 AS x MATCH (n:Sp {k: x})-[r]->(m:Tp), (o:Tp {k: x}) RETURN count(*) AS c",
    "FOR x IN [{k: 5}] MATCH (n:Sp {k: x.k})-[r]->(m:Tp), (o:Tp {k: x.k + 1}) RETURN count(*) AS c",
    "FOR x IN [5, 9] MATCH (n:Sp {k: x})-[r]->(m:Tp), (o:Tp {k: n.k}) RETURN count(*) AS c",
    "FOR x IN [5, 9] MATCH (n:Sp {k: x})-[r {w: x}]->(m:Tp), (o:Tp {k: x}) RETURN count(*) AS c",
};

test "a map that reads the row of a FOR narrows its chain before the join" {
    defer execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    _ = try run(arena.allocator(), "FOR i IN range(0, 300) CREATE (:Sp {k: i})-[:SR {w: i}]->(:Tp {k: i})");
    var flag = std.atomic.Value(bool).init(false);
    read_budget.setStreamCancelSource(&flag);
    defer read_budget.setStreamCancelSource(null);
    defer read_budget.setCancelAfterChecksForTest(null);
    var failed: usize = 0;
    for (narrowed) |q| {
        read_budget.setCancelAfterChecksForTest(20_000);
        const rows: i64 = if (std.mem.startsWith(u8, q, "FOR x IN [5")) 2 else 1;
        if (run(arena.allocator(), q)) |r| {
            if (r.rows.len == 1 and r.rows[0][0] == .Int and r.rows[0][0].Int == rows) continue;
            std.debug.print("  {s}: wrong count\n", .{q});
        } else |err| std.debug.print("  {s}: {s}\n", .{ q, @errorName(err) });
        failed += 1;
    }
    try testing.expectEqual(@as(usize, 0), failed);
}

test "the list of a FOR counts against the statement's budget" {
    defer execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    read_budget.setBudgetBytesForTest(16 * 1024 * 1024);
    defer read_budget.setBudgetBytesForTest(0);
    geode.write_budget.setBudgetBytesForTest(16 * 1024 * 1024);
    defer geode.write_budget.setBudgetBytesForTest(0);
    for (leading) |c| {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        testing.expectError(if (c.writes) error.WriteQueryBudgetExceeded else error.ReadQueryBudgetExceeded, run(arena.allocator(), c.big)) catch |err| {
            std.debug.print("  {s}\n", .{c.big});
            return err;
        };
        _ = try run(arena.allocator(), "FOR x IN range(0, 1000) RETURN sum(x) AS s");
    }
}

/// Counts what is live, over the general allocator.
const Counting = struct {
    live: usize = 0,
    peak: usize = 0,

    fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn moved(self: *Counting, old: usize, new: usize) void {
        self.live = self.live - old + new;
        self.peak = @max(self.peak, self.live);
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const ptr = std.heap.smp_allocator.rawAlloc(len, alignment, ra) orelse return null;
        moved(@ptrCast(@alignCast(ctx)), 0, len);
        return ptr;
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        if (!std.heap.smp_allocator.rawResize(memory, alignment, new_len, ra)) return false;
        moved(@ptrCast(@alignCast(ctx)), memory.len, new_len);
        return true;
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const ptr = std.heap.smp_allocator.rawRemap(memory, alignment, new_len, ra) orelse return null;
        moved(@ptrCast(@alignCast(ctx)), memory.len, new_len);
        return ptr;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        std.heap.smp_allocator.rawFree(memory, alignment, ra);
        moved(@ptrCast(@alignCast(ctx)), memory.len, 0);
    }
};

/// One node `:Br` whose `s` has 16 KB, read by 4000 rows: 64 MB when what each
/// row took stays.
const per_row = [_]struct { q: []const u8, writes: bool = false, kept: bool = false }{
    .{ .q = "FOR x IN range(0, 4000) MATCH (n:Br {k: 1}) RETURN count(n.s) AS c" },
    .{ .q = "FOR x IN range(0, 4000) MATCH (n:Br {k: 1}) WITH x, n RETURN count(n) AS c" },
    .{ .q = "FOR x IN range(0, 4000) MATCH (n:Br {k: 1}) FILTER n.s || 'y' <> 'y' RETURN count(*) AS c" },
    .{ .q = "FOR x IN range(0, 4000) CALL { MATCH (n:Br {k: 1}) RETURN n.k AS k } RETURN count(k) AS c" },
    .{ .q = "WITH 1 AS one FOR x IN range(0, 4000) MATCH (n:Br {k: one}) RETURN count(n.s) AS c" },
    .{ .q = "FOR x IN range(0, 4000) MATCH (n:Br {k: 1}) SET n.w = x RETURN count(*) AS c", .writes = true },
    .{ .q = "FOR x IN range(0, 4000) MATCH (n:Br {k: 1}) SET n.w = size(n.s || 'y') RETURN count(*) AS c", .writes = true },
    .{ .q = "FOR x IN range(0, 4000) MATCH (n:Br {k: 1}) WITH x, n.s || 'y' AS s RETURN count(s) AS c", .kept = true },
    .{ .q = "FOR x IN range(0, 4000) CALL { MATCH (n:Br {k: 1}) RETURN n.s || 'y' AS s } RETURN count(s) AS c", .kept = true },
    .{ .q = "FOR x IN range(0, 4000) MATCH (n:Br {k: 1}) WITH n, n.s || 'y' AS s SET n.w = 9", .writes = true, .kept = true },
};

test "what a row after a FOR took is freed, and what it keeps counts against the budget" {
    defer execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    execution.initEvaluator();
    var counting: Counting = .{};
    const gpa = counting.allocator();
    const store = geode.graph_store.getGlobalStore(gpa);
    const mb = 1024 * 1024;
    read_budget.setBudgetBytesForTest(24 * mb);
    defer read_budget.setBudgetBytesForTest(0);
    geode.write_budget.setBudgetBytesForTest(24 * mb);
    defer geode.write_budget.setBudgetBytesForTest(0);
    var failed: usize = 0;
    const setup = "CREATE (:Br {k: 1, s: '" ++ "b" ** 16384 ++ "'})";
    for (0..per_row.len + 1) |i| {
        const c = if (i == 0) null else per_row[i - 1];
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const prev = geode.query_arena.pushScratchAllocator(scratch.allocator());
        defer geode.query_arena.popScratchAllocator(prev);
        const before = counting.live;
        counting.peak = before;
        const boxes = store.scan_hydrated_nodes.items.len;
        const got = run(gpa, if (c) |q| q.q else setup);
        const grown = counting.peak - before;
        // The node copies a row leaves in the store, which `counting` does not see.
        const left_boxes = store.scan_hydrated_nodes.items.len - boxes;
        if (got) |result| {
            var r = result;
            defer r.deinit(gpa);
            const q = c orelse continue;
            if (!q.kept and grown < 24 * mb and left_boxes < 10 and r.rows[0][0].Int == 4000) continue;
        } else |err| {
            const q = c orelse return err;
            if (q.kept and err == if (q.writes) error.WriteQueryBudgetExceeded else error.ReadQueryBudgetExceeded) continue;
        }
        std.debug.print("  {s}: {s}, peak grew by {d} KiB, {d} node copies left\n", .{ c.?.q, if (got) |_| "ok" else |err| @errorName(err), grown / 1024, left_boxes });
        failed += 1;
    }
    var left = try run(gpa, "MATCH (n:Br) RETURN n.w AS w");
    defer left.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), failed);
    try testing.expectEqual(@as(i64, 16385), left.rows[0][0].Int);
}

// ---------------------------------------------------------------------------
// A real server, over QUIC and gRPC.

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const Transport = enum { quic, grpc };
/// Plaintext gRPC is served in Debug only (SONNY-6782).
const transports: []const Transport = if (util.grpc_plaintext_served) &.{ .quic, .grpc } else &.{.quic};

const Server = struct {
    handle: util.ServerHandle,
    quic_addr: []u8,
    grpc_addr: []u8,

    fn start(allocator: std.mem.Allocator, data_dir: []const u8, log_path: []const u8, env: []const u8) !Server {
        const quic_port = try util.getRandomPort();
        var grpc_port = try util.getRandomTcpPort();
        while (grpc_port == quic_port) grpc_port = try util.getRandomTcpPort();
        const quic_addr = try util.formatAddr(allocator, quic_port);
        errdefer allocator.free(quic_addr);
        const grpc_addr = try util.formatAddr(allocator, grpc_port);
        errdefer allocator.free(grpc_addr);
        const cmd = try std.fmt.allocPrint(allocator, "{s} exec '{s}' serve --listen {s} --listen-grpc {s} --data-dir '{s}' 2>>'{s}'", .{ env, geode_test_bin.geode_exe, quic_addr, grpc_addr, data_dir, log_path });
        defer allocator.free(cmd);
        var handle = try util.spawnServer(allocator, &.{ "/bin/sh", "-c", cmd, "--data-dir" }, util.TestEnv.grpcPlaintext());
        errdefer handle.deinit();
        try util.waitForServerReady(allocator, quic_addr, 30000);
        return .{ .handle = handle, .quic_addr = quic_addr, .grpc_addr = grpc_addr };
    }

    fn kill(self: *Server, allocator: std.mem.Allocator) void {
        self.handle.deinit();
        allocator.free(self.quic_addr);
        allocator.free(self.grpc_addr);
    }
};

/// The gRPC test client runs one Execute per connection; the session
/// outlives the connection.
const Client = union(Transport) {
    quic: util.QuicProtoClient,
    grpc: struct { allocator: std.mem.Allocator, addr: []const u8, session_id: []u8 },

    fn connect(allocator: std.mem.Allocator, server: *Server, t: Transport) !Client {
        switch (t) {
            .quic => {
                var c = try util.QuicProtoClient.connect(allocator, server.quic_addr);
                errdefer c.deinit();
                c.watchServerLiveness(server.handle.child.id orelse return error.NoServerPid);
                var h = try c.hello(allocator, util.defaultUsername(), util.defaultPassword());
                defer h.deinit(allocator);
                if (!h.success) return error.HelloFailed;
                return .{ .quic = c };
            },
            .grpc => {
                var c = try util.GrpcProtoClient.connect(allocator, server.grpc_addr);
                defer c.deinit();
                var h = try c.hello(allocator, util.defaultUsername(), util.defaultPassword());
                defer h.deinit(allocator);
                if (!h.success) return error.HelloFailed;
                return .{ .grpc = .{ .allocator = allocator, .addr = server.grpc_addr, .session_id = try allocator.dupe(u8, c.session_id) } };
            },
        }
    }

    fn deinit(self: *Client) void {
        switch (self.*) {
            .quic => |*c| c.deinit(),
            .grpc => |*s| s.allocator.free(s.session_id),
        }
    }

    fn exec(self: *Client, allocator: std.mem.Allocator, q: []const u8, param: ?ListParam) !util.ExecResult {
        var params = util.emptyParams();
        if (param) |p| try params.append(allocator, try util.makeIntListParam(allocator, p.name, p.values));
        switch (self.*) {
            .quic => |*c| return c.executeAndCollect(allocator, q, params, 1000),
            .grpc => |*s| {
                var c = try util.GrpcProtoClient.connect(allocator, s.addr);
                defer c.deinit();
                c.session_id = try allocator.dupe(u8, s.session_id);
                return c.executeAndCollect(allocator, q, params, 1000);
            },
        }
    }
};

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn renderRows(aa: std.mem.Allocator, r: util.ExecResult, sorted: bool) ![]const u8 {
    const rows = try aa.alloc([]const u8, r.rows.len);
    for (r.rows, rows) |row, *out| {
        const cells = try aa.alloc([]const u8, row.len);
        for (row, cells) |cell, *text| text.* = switch (cell) {
            .null => "null",
            .int => |v| try std.fmt.allocPrint(aa, "{d}", .{v}),
            .string => |s| try std.fmt.allocPrint(aa, "'{s}'", .{s}),
            else => try std.fmt.allocPrint(aa, "<{s}>", .{@tagName(cell)}),
        };
        out.* = try std.mem.join(aa, ", ", cells);
    }
    if (sorted) std.mem.sort([]const u8, rows, {}, lessThan);
    return std.mem.join(aa, " | ", rows);
}

fn overTransport(t: Transport) !usize {
    // The arena holds what the client collects, too.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const allocator = testing.allocator;

    const data_dir = try std.fmt.allocPrint(aa, "/tmp/geode-unwind-removed-{s}-{d}", .{ @tagName(t), try util.getRandomPort() });
    const log_path = try std.fmt.allocPrint(aa, "{s}.server.log", .{data_dir});
    try std.Io.Dir.cwd().createDirPath(io(), data_dir);
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    var server = try Server.start(allocator, data_dir, log_path, "");
    defer std.Io.Dir.cwd().deleteFile(io(), log_path) catch {};
    defer server.kill(allocator);
    var client = try Client.connect(allocator, &server, t);
    defer client.deinit();

    var failed: usize = 0;
    for (all_cases) |c| {
        var r = try client.exec(allocator, c.q, c.param);
        defer r.deinit(allocator);
        const got_code = r.error_code orelse "none";
        if (!std.mem.eql(u8, got_code, c.code orelse "none")) {
            std.debug.print("  [{s}] {s}: want code {s}, got {s} {s}\n", .{ @tagName(t), c.q, c.code orelse "none", got_code, r.error_message orelse "" });
            failed += 1;
            continue;
        }
        if (c.code != null) continue;
        const want_rows = try aa.dupe([]const u8, c.want);
        if (!c.ordered) std.mem.sort([]const u8, want_rows, {}, lessThan);
        const want = try std.mem.join(aa, " | ", want_rows);
        const got = try renderRows(aa, r, !c.ordered);
        if (!std.mem.eql(u8, want, got) or r.rows.len != c.want.len) {
            std.debug.print("  [{s}] {s}: want {{{s}}}, got {{{s}}}\n", .{ @tagName(t), c.q, want, got });
            failed += 1;
        }
    }
    for (refused) |q| {
        var r = try client.exec(allocator, q, nums);
        defer r.deinit(allocator);
        const code = r.error_code orelse "none";
        if (!std.mem.eql(u8, code, "42000") or !saysNotGql(r.error_message orelse "")) {
            std.debug.print("  [{s}] {s}: want 42000 and the FOR message, got {s} {s}\n", .{ @tagName(t), q, code, r.error_message orelse "" });
            failed += 1;
        }
    }
    // The refused writes wrote nothing.
    for ([_][]const u8{ "MATCH (n:Bad) RETURN count(*) AS c", "MATCH (n:Uf) WHERE n.bad IS NOT NULL RETURN count(*) AS c" }) |q| {
        var r = try client.exec(allocator, q, null);
        defer r.deinit(allocator);
        const got = try renderRows(aa, r, true);
        if (!std.mem.eql(u8, got, "0")) {
            std.debug.print("  [{s}] {s}: want 0, got {s}\n", .{ @tagName(t), q, got });
            failed += 1;
        }
    }
    return failed;
}

test "over QUIC and gRPC: FOR answers every case, UNWIND is refused with 42000 and writes nothing" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var failed: usize = 0;
    for (transports) |t| failed += try overTransport(t);
    try testing.expectEqual(@as(usize, 0), failed);
}

test "over QUIC and gRPC: the budgets reach a statement that starts with a FOR" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const data_dir = try std.fmt.allocPrint(arena.allocator(), "/tmp/geode-unwind-budget-{d}", .{try util.getRandomPort()});
    const log_path = try std.fmt.allocPrint(arena.allocator(), "{s}.server.log", .{data_dir});
    try std.Io.Dir.cwd().createDirPath(io(), data_dir);
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    var server = try Server.start(allocator, data_dir, log_path, "GEODE_READ_EXECUTOR_BUDGET_MB=40 GEODE_WRITE_EXECUTOR_BUDGET_MB=40");
    defer std.Io.Dir.cwd().deleteFile(io(), log_path) catch {};
    defer server.kill(allocator);
    var failed: usize = 0;
    for (transports) |t| {
        var client = try Client.connect(allocator, &server, t);
        defer client.deinit();
        for (leading) |c| {
            var r = try client.exec(allocator, c.big, null);
            defer r.deinit(allocator);
            if (!std.mem.eql(u8, r.error_code orelse "none", "53200")) {
                std.debug.print("  [{s}] {s}: want 53200, got {s}\n", .{ @tagName(t), c.big, r.error_code orelse "none" });
                failed += 1;
            }
            var ok = try client.exec(allocator, "FOR x IN range(0, 1000) RETURN count(*) AS c", null);
            defer ok.deinit(allocator);
            if (ok.error_code != null) failed += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), failed);
}

/// The peak resident memory of `pid` in KiB, since `resetPeak`.
fn peakKib(pid: std.posix.pid_t) !u64 {
    var path: [64]u8 = undefined;
    var buf: [8192]u8 = undefined;
    const text = try std.Io.Dir.cwd().readFile(io(), try std.fmt.bufPrint(&path, "/proc/{d}/status", .{pid}), &buf);
    const at = std.mem.indexOf(u8, text, "VmHWM:") orelse return error.NoPeak;
    var words = std.mem.tokenizeAny(u8, text[at + 6 ..], " \t\n");
    return std.fmt.parseInt(u64, words.next().?, 10);
}

fn resetPeak(pid: std.posix.pid_t) !void {
    var path: [64]u8 = undefined;
    const file = try std.Io.Dir.cwd().openFile(io(), try std.fmt.bufPrint(&path, "/proc/{d}/clear_refs", .{pid}), .{ .mode = .write_only });
    defer file.close(io());
    try file.writeStreamingAll(io(), "5");
}

test "over QUIC and gRPC: FOR .. MATCH frees what each row took, and what it keeps counts against the budget" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const data_dir = try std.fmt.allocPrint(aa, "/tmp/geode-unwind-rows-{d}", .{try util.getRandomPort()});
    const log_path = try std.fmt.allocPrint(aa, "{s}.server.log", .{data_dir});
    try std.Io.Dir.cwd().createDirPath(io(), data_dir);
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    var server = try Server.start(allocator, data_dir, log_path, "GEODE_READ_EXECUTOR_BUDGET_MB=40 GEODE_WRITE_EXECUTOR_BUDGET_MB=40");
    defer std.Io.Dir.cwd().deleteFile(io(), log_path) catch {};
    defer server.kill(allocator);
    const pid = server.handle.child.id orelse return error.NoServerPid;

    // 16 KB a node: 30,000 reads of one are 480 MB.
    const big = try aa.alloc(u8, 16384);
    @memset(big, 'b');
    const Step = struct { q: []const u8, code: []const u8 = "none", want: ?[]const u8 = null, freed: bool = false };
    const setup = [_]Step{
        .{ .q = try std.fmt.allocPrint(aa, "CREATE (:Br {{k: 1, s: '{s}'}})", .{big}) },
        .{ .q = "FOR x IN range(0, 20) INSERT (:Bs {k: x, v: 0})" },
    };
    const steps = [_]Step{
        .{ .q = "FOR x IN range(0, 30000) MATCH (n:Br {k: 1}) RETURN count(n.s) AS c", .want = "30000", .freed = true },
        .{ .q = "FOR x IN range(0, 30000) MATCH (n:Br {k: 1}) WITH x, n RETURN count(n) AS c", .want = "30000", .freed = true },
        .{ .q = "FOR x IN range(0, 30000) CALL { MATCH (n:Br {k: 1}) RETURN n.k AS k } RETURN count(k) AS c", .want = "30000", .freed = true },
        .{ .q = "FOR x IN range(0, 10000) MATCH (n:Bs {k: 1}) SET n.w = x RETURN count(*) AS c", .want = "10000" },
        .{ .q = "FOR x IN range(0, 5000) MATCH (n:Br {k: 1}) WITH x, n.s || 'y' AS s RETURN count(s) AS c", .code = "53200" },
        .{ .q = "FOR x IN range(0, 5000) MATCH (n:Br {k: 1}) WITH n, n.s || 'y' AS s SET n.w = 1", .code = "53200" },
        .{ .q = "FOR x IN range(0, 30000) MATCH (n:Bs) SET n.v = 1", .code = "53200" },
        .{ .q = "MATCH (n:Bs {v: 1}) RETURN count(*) AS c", .want = "0" },
        .{ .q = "MATCH (n:Br) RETURN n.w AS w", .want = "null" },
    };
    const max_growth_kib = 192 * 1024;
    var failed: usize = 0;
    for (transports, 0..) |t, round| {
        var client = try Client.connect(allocator, &server, t);
        defer client.deinit();
        for (if (round == 0) &setup else setup[0..0]) |s| {
            var r = try client.exec(allocator, s.q, null);
            defer r.deinit(allocator);
            try testing.expect(r.error_code == null);
        }
        for (steps) |s| {
            try resetPeak(pid);
            const before = try peakKib(pid);
            var r = try client.exec(allocator, s.q, null);
            defer r.deinit(allocator);
            const grown = (try peakKib(pid)) -| before;
            const code = r.error_code orelse "none";
            const got = if (s.want != null and r.error_code == null) try renderRows(aa, r, true) else "";
            if (!std.mem.eql(u8, code, s.code) or !std.mem.eql(u8, got, s.want orelse "") or (s.freed and grown > max_growth_kib)) {
                std.debug.print("  [{s}] {s}: want {s} {s}, got {s} {s}, peak grew by {d} KiB\n", .{ @tagName(t), s.q, s.code, s.want orelse "", code, got, grown });
                failed += 1;
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), failed);
}

/// Four million rows, then an aggregate over them.
const long_for = "FOR a IN range(0, 2000) FOR b IN range(0, 2000) RETURN sum(a + b)";

// The gRPC half is in tests/test_sonny6759_grpc_disconnect_cancel.zig: gRPC has
// no CANCEL frame, a client resets the statement's stream.
test "over QUIC: a CANCEL stops a FOR that only reads" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    var server = try util.spawnServerRandom(allocator, null);
    defer server.deinit();
    const addr = try util.parseAddr(server.getAddr());
    var conn = quic.QuicClient.init(allocator);
    {
        errdefer conn.deinit();
        try conn.connectInsecure(addr.host, addr.port, true);
        try conn.waitForHandshake(10);
    }
    // This frees it, too.
    defer conn.closeGraceful(quic.app_error.no_error);
    // The wire's stream id 0 is "this stream": the statement runs on the second.
    var streams: [2]util.QuicProtoClient = undefined;
    var opened: usize = 0;
    defer for (streams[0..opened]) |*s| {
        s.stream.deinit();
        if (s.session_id.len > 0) allocator.free(s.session_id);
    };
    for (&streams) |*s| {
        s.* = .{ .allocator = allocator, .client = conn, .stream = try conn.openStream(true) };
        opened += 1;
        var hello = try s.hello(allocator, util.defaultUsername(), util.defaultPassword());
        defer hello.deinit(allocator);
        try testing.expect(hello.success);
    }
    const control = &streams[0];
    const worker = &streams[1];
    // Its whole run, then a CANCEL early, in the middle and late in one: while
    // the lists are expanded and while the aggregate reads the rows.
    const whole = try runUntil(allocator, control, worker, null);
    std.debug.print("  the FOR ran {d} ms: {s}\n", .{ whole.ms, &whole.code });
    var stopped: usize = 0;
    for ([_]i64{ 10, 50, 85 }) |percent| {
        const r = try runUntil(allocator, control, worker, @divTrunc(whole.ms * percent, 100));
        std.debug.print("  a CANCEL at {d} %: {s} {d} ms after it\n", .{ percent, &r.code, r.ms });
        // Faster than the first run: it had ended.
        if (!r.cancelled) continue;
        try testing.expectEqualStrings("57014", &r.code);
        try testing.expect(r.ms < 2000);
        stopped += 1;
    }
    try testing.expect(stopped >= 2);
}

const Ended = struct { code: [5]u8 = "00000".*, cancelled: bool = false, ms: i64 };

/// `long_for` on `worker`, with a CANCEL from `control` `cancel_at` ms after
/// it was sent. `ms` is counted from the CANCEL, or from the start.
fn runUntil(allocator: std.mem.Allocator, control: *util.QuicProtoClient, worker: *util.QuicProtoClient, cancel_at: ?i64) !Ended {
    var from = std.Io.Clock.awake.now(io());
    try worker.writeMessage(.{ .execute = schema.ExecuteRequest{ .session_id = worker.session_id, .query = long_for, .params = .empty } });
    var out: Ended = .{ .ms = 0 };
    if (cancel_at) |ms| {
        try io().sleep(.fromMilliseconds(ms), .awake);
        // A server counts a CANCEL only while the statement runs.
        for (0..5) |_| {
            from = std.Io.Clock.awake.now(io());
            try control.writeMessage(.{ .cancel = .{ .stream_id = worker.stream.stream_id } });
            var packet = try control.readPacketWait(allocator, .{ .while_server_alive_ms = 30_000 });
            defer packet.deinit(allocator);
            const msg = packet.quic orelse return error.InvalidMessage;
            if (msg != .cancel) return error.InvalidMessage;
            out.cancelled = msg.cancel.cancelled;
            if (out.cancelled) break;
            try io().sleep(.fromMilliseconds(50), .awake);
        }
    }
    // The schema, any rows, then the end or the error.
    while (true) {
        var packet = try worker.readPacketWait(allocator, .{ .while_server_alive_ms = 90_000 });
        defer packet.deinit(allocator);
        const msg = packet.quic orelse return error.InvalidMessage;
        if (msg != .execute) return error.InvalidMessage;
        const last = if (msg.execute.payload) |payload| switch (payload) {
            .page => |page| page.final,
            .@"error" => true,
            else => false,
        } else true;
        if (msg.execute.status) |status| if (status.status_class.len == 5) @memcpy(&out.code, status.status_class);
        if (last) break;
    }
    out.ms = from.durationTo(std.Io.Clock.awake.now(io())).toMilliseconds();
    return out;
}

test "over QUIC and gRPC: a FOR over 2000 x 2000 rows stays within a budget of 256 MB" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const data_dir = try std.fmt.allocPrint(aa, "/tmp/geode-unwind-long-{d}", .{try util.getRandomPort()});
    const log_path = try std.fmt.allocPrint(aa, "{s}.server.log", .{data_dir});
    try std.Io.Dir.cwd().createDirPath(io(), data_dir);
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    var server = try Server.start(allocator, data_dir, log_path, "GEODE_READ_EXECUTOR_BUDGET_MB=256 GEODE_WRITE_EXECUTOR_BUDGET_MB=256");
    defer std.Io.Dir.cwd().deleteFile(io(), log_path) catch {};
    defer server.kill(allocator);
    const pid = server.handle.child.id orelse return error.NoServerPid;
    const head = "FOR a IN range(0, 2000) FOR b IN range(0, 2000) ";
    var failed: usize = 0;
    for (transports) |t| {
        var client = try Client.connect(allocator, &server, t);
        defer client.deinit();
        for ([_]struct { tail: []const u8, code: []const u8, max_mib: u64 }{
            // 256 MB counted, and what the allocator adds.
            .{ .tail = "RETURN sum(a + b) AS s", .code = "53200", .max_mib = 384 },
            .{ .tail = "RETURN a, b", .code = "53200", .max_mib = 384 },
            .{ .tail = "RETURN DISTINCT a + b AS s ORDER BY s LIMIT 1", .code = "53200", .max_mib = 384 },
            // Each row is an allocation, for which a debug build's allocator
            // keeps two stack traces that nothing counts.
            .{ .tail = "WITH a, b RETURN count(*) AS c", .code = "53200", .max_mib = 512 },
            // Nothing is kept of a row that is dropped, nor of its list.
            .{ .tail = "FILTER a < 0 RETURN a", .code = "none", .max_mib = 64 },
            .{ .tail = "FILTER a < 0 INSERT (:Bz {k: a})", .code = "none", .max_mib = 64 },
        }) |c| {
            try resetPeak(pid);
            const before = try peakKib(pid);
            const from = std.Io.Clock.awake.now(io());
            var r = try client.exec(allocator, try std.mem.concat(aa, u8, &.{ head, c.tail }), null);
            defer r.deinit(allocator);
            const grown = (try peakKib(pid)) -| before;
            const code = r.error_code orelse "none";
            std.debug.print("  [{s}] {s}{s}: {s} in {d} ms, peak grew by {d} MiB\n", .{ @tagName(t), head, c.tail, code, from.durationTo(std.Io.Clock.awake.now(io())).toMilliseconds(), grown / 1024 });
            if (grown > c.max_mib * 1024 or !std.mem.eql(u8, code, c.code)) failed += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), failed);
}
