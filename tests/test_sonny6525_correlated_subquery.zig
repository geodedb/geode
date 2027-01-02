// SONNY-6525 item 1: a correlated IN subquery reads the outer row.
//
// ISO/IEC 39075:2024: a nested query runs on the incoming working record
// of the expression around it, so an outer variable it names is that row's
// value (20.12 <binding variable reference> SR 8 resolves the name there),
// and a pattern variable of that record constrains the nested MATCH (14.4
// SR 5 c), GR 1: its pattern's columns of the record's names are not new). The
// subquery of `x IN (MATCH ... RETURN ...)` ran without the outer row: an
// outer variable read NULL, so `MATCH (n) WHERE n.k IN (MATCH (m) WHERE
// m.t = n.t RETURN m.k)` returned no rows and NOT IN kept every row.
//
// Every case in the in-memory, persisted, tenant-scoped and RLS-policy
// sessions, leak-checked.
//
// CANARY: REQ=REQ-SONNY-6525-CORRELATED-SUBQUERY; FEATURE="SubqueryEvaluation"; ASPECT=Correlation; STATUS=TESTED; TEST=tests/test_sonny6525_correlated_subquery.zig; OWNER=engine; UPDATED=2026-11-13

const std = @import("std");
const harness = @import("read_semantics_batch_harness.zig");

const Case = harness.Case;

const refused = error.UnsupportedQueryShape;

const cases = [_]Case{
    .{ .q = "CREATE (:C6525 {k: 1, t: 'a'})-[:L6525]->(:D6525 {s: 'x'}), (:C6525 {k: 2, t: 'a'}), (:C6525 {k: 3, t: 'b'}), (:C6525 {k: 4, t: 'c'})" },

    // The issue's statement: each n is in its own group.
    .{ .q = "MATCH (n:C6525) WHERE n.k IN (MATCH (m:C6525) WHERE m.t = n.t RETURN m.k) RETURN n.k AS k", .want = &.{ "1", "2", "3", "4" } },
    .{ .q = "MATCH (n:C6525) WHERE n.k + 1 IN (MATCH (m:C6525) WHERE m.t = n.t RETURN m.k) RETURN n.k AS k", .want = &.{"1"} },
    .{ .q = "MATCH (n:C6525) WHERE n.k + 1 NOT IN (MATCH (m:C6525) WHERE m.t = n.t RETURN m.k) RETURN n.k AS k", .want = &.{ "2", "3", "4" } },
    // In a projection, and with a parameter beside the outer variable.
    .{ .q = "MATCH (n:C6525) RETURN n.k AS k, n.k + 1 IN (MATCH (m:C6525) WHERE m.t = n.t RETURN m.k) AS b", .want = &.{ "1, true", "2, false", "3, false", "4, false" } },
    .{ .q = "MATCH (n:C6525) WHERE n.k IN (MATCH (m:C6525) WHERE m.t = n.t AND m.k >= $lo RETURN m.k) RETURN n.k AS k", .params = &.{.{ .name = "lo", .value = harness.int(2) }}, .want = &.{ "2", "3", "4" } },
    // A projected alias is an outer variable too.
    .{ .q = "MATCH (n:C6525) WITH n, n.t AS t WHERE n.k IN (MATCH (m:C6525) WHERE m.t = t AND m.k > 1 RETURN m.k) RETURN n.k AS k", .want = &.{ "2", "3", "4" } },
    // Two levels deep: the innermost reads the outermost row.
    .{ .q = "MATCH (n:C6525) WHERE n.k IN (MATCH (m:C6525) WHERE m.k IN (MATCH (o:C6525) WHERE o.t = n.t RETURN o.k) RETURN m.k) RETURN n.k AS k", .want = &.{ "1", "2", "3", "4" } },
    // SONNY-6537. A repeated pattern variable constrains the nested MATCH
    // to the incoming row. An unrelated node with the same label must not
    // match just because the same edge exists elsewhere in the graph.
    .{ .q = "MATCH (n:C6525) WHERE 'x' IN (MATCH (n)-[:L6525]->(o) RETURN o.s) RETURN n.k AS k", .want = &.{"1"}, .subquery_runs = 4 },
    .{ .q = "MATCH (n:C6525) WHERE 'x' NOT IN (MATCH (n)-[:L6525]->(o) RETURN o.s) RETURN n.k AS k", .want = &.{ "2", "3", "4" } },
    .{ .q = "MATCH (n:C6525) WHERE 1 IN (MATCH (n:C6525) RETURN n.k) RETURN n.k AS k", .want = &.{"1"} },
    .{ .q = "MATCH (n:C6525) WHERE 1 IN (MATCH (n:D6525) RETURN 1) RETURN n.k AS k", .want = &.{} },
    .{ .q = "MATCH (n:C6525) WHERE 1 IN (MATCH (n {k: 2}) RETURN 1) RETURN n.k AS k", .want = &.{"2"} },
    .{ .q = "MATCH (n:C6525) WHERE 1 IN (MATCH (n:C6525) WHERE n.k = 3 RETURN 1) RETURN n.k AS k", .want = &.{"3"} },
    .{ .q = "MATCH (n:C6525) WHERE 1 IN (MATCH (o:D6525)<-[:L6525]-(n) RETURN 1) RETURN n.k AS k", .want = &.{"1"} },
    .{ .q = "MATCH (n:C6525) WHERE 1 IN (MATCH (n)-[:L6525]->(o) RETURN 1 LIMIT 0) RETURN n.k AS k", .want = &.{} },
    .{ .q = "MATCH (n:C6525) WHERE 1 IN (MATCH (n)-[:L6525]->(o) RETURN 1 OFFSET 1) RETURN n.k AS k", .want = &.{} },
    .{ .q = "MATCH (n:C6525) WHERE 1 IN (UNWIND [1] AS n RETURN n) RETURN n.k AS k", .want = &.{} },
    .{ .q = "MATCH (n:C6525) WHERE 1 IN (FOR n IN [1] RETURN n) RETURN n.k AS k", .want = &.{} },
    .{ .q = "MATCH (n:C6525) WHERE 1 IN (LET n = 1 RETURN n) RETURN n.k AS k", .want = &.{} },
    .{ .q = "MATCH (n:C6525) WHERE 1 IN (UNWIND [n] AS n RETURN 1) RETURN n.k AS k", .want = &.{ "1", "2", "3", "4" } },
    .{ .q = "MATCH (n:C6525) WHERE 1 IN (FOR n IN [n] RETURN 1) RETURN n.k AS k", .want = &.{ "1", "2", "3", "4" } },
    .{ .q = "MATCH (n:C6525) WHERE 1 IN (LET n = n RETURN 1) RETURN n.k AS k", .want = &.{ "1", "2", "3", "4" } },
    .{ .q = "MATCH (n:C6525) WITH n.k AS x WHERE 1 IN (FOR x IN [2, 3] RETURN 1) RETURN x", .want = &.{ "2", "3" } },
    .{ .q = "MATCH (n:C6525) WITH n.k AS x WHERE 1 IN (UNWIND [2, 3] AS x RETURN 1) RETURN x", .want = &.{ "2", "3" } },
    .{ .q = "MATCH (n:C6525) WITH n.k AS x WHERE 1 IN (LET x = 2 RETURN 1) RETURN x", .want = &.{"2"} },
    .{ .q = "MATCH (n:C6525) WITH n.k AS x WHERE 1 IN (FOR y IN [2, 3] FOR x IN [y] RETURN 1) RETURN x", .want = &.{ "2", "3" } },
    .{ .q = "MATCH (n:C6525) WITH n.k AS x WHERE 1 IN (FOR y IN [] FOR x IN [2] RETURN 1) RETURN x", .want = &.{} },
    .{ .q = "MATCH (n:C6525) WITH n.k AS x WHERE 1 IN (FOR y IN [2, 2] FOR x IN [y] RETURN 1 OFFSET 1) RETURN x", .want = &.{"2"} },
    .{ .q = "MATCH (n:C6525) WITH n.k AS x WHERE 1 IN (MATCH (m:C6525) WHERE 1 IN (FOR x IN [2] RETURN 1) RETURN 1) RETURN x", .want = &.{"2"} },
    .{ .q = "MATCH (n:C6525) WITH n.k AS x WHERE 1 IN (MATCH (m:C6525) WHERE 1 IN (UNWIND [3] AS x RETURN 1) RETURN 1) RETURN x", .want = &.{"3"} },
    .{ .q = "MATCH (n:C6525) WITH n.k AS x WHERE 1 IN (MATCH (m:C6525) WHERE 1 IN (LET x = 4 RETURN 1) RETURN 1) RETURN x", .want = &.{"4"} },
    .{ .q = "MATCH (n:C6525) WHERE n.k IN (LET x = n.k RETURN x AS v) RETURN n.k AS k", .want = &.{ "1", "2", "3", "4" } },
    .{ .q = "MATCH (n:C6525) WHERE n.k IN (LET x = n.k MATCH (n)-[:L6525]->(o) RETURN x AS v) RETURN n.k AS k", .want = &.{"1"} },
    .{ .q = "MATCH (n:C6525) WHERE n.k IN (LET x = n.k MATCH (n)-[:L6525]->(o) RETURN x AS v LIMIT 0) RETURN n.k AS k", .want = &.{} },
    .{ .q = "MATCH (n:C6525) WHERE 1 IN (MATCH (n)-[:L6525]->(o) RETURN count(o)) RETURN n.k AS k", .want = &.{"1"} },
    .{ .q = "MATCH (n:C6525) WHERE 0 IN (MATCH (n)-[:L6525]->(o) RETURN count(o)) RETURN n.k AS k", .want = &.{ "2", "3", "4" } },
    .{ .q = "MATCH (n:C6525) WHERE n.k IN (LET x = n.k MATCH (n) RETURN x AS v) RETURN n.k AS k", .want = &.{ "1", "2", "3", "4" } },
    // Incoming row variables can appear in the projection, target, or both
    // ends of a hop. A request parameter stays a separate input.
    .{ .q = "MATCH (n:C6525) WHERE n.k IN (MATCH (n)-[:L6525]->(o) WHERE n.k >= $lo RETURN n.k) RETURN n.k AS k", .params = &.{.{ .name = "lo", .value = .{ .Int = 1 } }}, .want = &.{"1"} },
    .{ .q = "MATCH (n:C6525) WHERE 'x' IN (MATCH (n)-[:L6525]->(o) WHERE n.k >= $lo RETURN o.s) RETURN n.k AS k", .params = &.{.{ .name = "lo", .value = .{ .Int = 2 } }}, .want = &.{} },
    .{ .q = "MATCH (n:C6525) WHERE 1 IN (MATCH (n)-[:L6525]->(n) RETURN 1) RETURN n.k AS k", .want = &.{} },
    .{ .q = "MATCH (n:C6525) WHERE 1 NOT IN (MATCH (n)-[:L6525]->(o) RETURN 1 LIMIT 0) RETURN n.k AS k", .want = &.{ "1", "2", "3", "4" } },
    .{ .q = "MATCH (n:C6525) WHERE 1 IN (MATCH (n:C6525) RETURN 1 LIMIT $maximum) RETURN n.k AS k", .params = &.{.{ .name = "maximum", .value = .{ .Int = 0 } }}, .want = &.{} },
    .{ .q = "MATCH (n:C6525) WHERE 1 IN (MATCH (n:C6525) WHERE n.k IS NOT NULL RETURN 1 OFFSET 1) RETURN n.k AS k", .want = &.{} },
    .{ .q = "MATCH (n:C6525) WHERE 'x' IN (MATCH (n)-[:L6525]->(o) WITH n, o RETURN o.s) RETURN n.k AS k", .want = &.{"1"} },
    .{ .q = "MATCH (n:C6525) WITH n AS renamed WHERE 'x' IN (MATCH (renamed)-[:L6525]->(o) RETURN o.s) RETURN renamed.k AS k", .want = &.{"1"} },
    .{ .q = "MATCH (n:C6525) WHERE 'x' IN (MATCH (m:C6525) WHERE m.k IN (MATCH (n)-[:L6525]->(o) RETURN n.k) RETURN 'x') RETURN n.k AS k", .want = &.{"1"} },
    .{ .q = "MATCH (n:C6525) WHERE 1 IN (MATCH (o:D6525) RETURN 1 LIMIT 0) RETURN n.k AS k", .want = &.{}, .subquery_runs = 1 },
    .{ .q = "MATCH (n:C6525) WHERE 1 IN (MATCH (o:D6525) RETURN 1 OFFSET 1) RETURN n.k AS k", .want = &.{}, .subquery_runs = 1 },
    // The outer variable can also appear after a local iteration. A zero
    // cardinality FOR contributes no rows. Windows cover the joined result.
    .{ .q = "MATCH (n:C6525) WHERE 'x' IN (FOR flag IN [1] MATCH (n)-[:L6525]->(o) RETURN o.s) RETURN n.k AS k", .want = &.{"1"} },
    .{ .q = "MATCH (n:C6525) WHERE 'x' IN (FOR flag IN [] MATCH (n)-[:L6525]->(o) RETURN o.s) RETURN n.k AS k", .want = &.{} },
    .{ .q = "MATCH (n:C6525) WHERE 2 IN (FOR flag IN [1, 2] MATCH (n)-[:L6525]->(o) RETURN flag OFFSET 1 LIMIT 1) RETURN n.k AS k", .want = &.{"1"} },
    .{ .q = "MATCH (n:C6525) WHERE 'x' IN (UNWIND [1] AS flag MATCH (n)-[:L6525]->(o) RETURN o.s) RETURN n.k AS k", .want = &.{"1"} },
    .{ .q = "MATCH (n:C6525) WHERE 'x' IN (UNWIND [] AS flag MATCH (n)-[:L6525]->(o) RETURN o.s) RETURN n.k AS k", .want = &.{} },
    .{ .q = "MATCH (n:C6525) WHERE 'x' IN (MATCH (n)-[:L6525]->(o) WITH o MATCH (target:D6525) RETURN target.s) RETURN n.k AS k", .want = &.{"1"} },
    .{ .q = "MATCH (n:C6525) WHERE n.k IN (FOR x IN [n.k] RETURN x) RETURN n.k AS k", .want = &.{ "1", "2", "3", "4" } },
    .{ .q = "MATCH (n:C6525) WHERE 'x' IN (MATCH (n)-[:L6525]->(o) WITH o RETURN o.s LIMIT 0) RETURN n.k AS k", .want = &.{} },
    // A correlated subquery runs once per outer row.
    .{ .q = "MATCH (n:C6525) WHERE n.k IN (MATCH (m:C6525) WHERE m.t = n.t RETURN m.k) RETURN n.k AS k", .want = &.{ "1", "2", "3", "4" }, .subquery_runs = 4 },
    // An uncorrelated subquery answers as before, and runs once for the
    // statement, not once per row; so does one that reads only a request
    // parameter.
    .{ .q = "MATCH (n:C6525) WHERE n.k IN (MATCH (m:C6525) WHERE m.t = 'a' RETURN m.k) RETURN n.k AS k", .want = &.{ "1", "2" }, .subquery_runs = 1 },
    .{ .q = "MATCH (n:C6525) RETURN n.k AS k, n.k IN (MATCH (m:C6525) WHERE m.k >= $lo RETURN m.k) AS b", .params = &.{.{ .name = "lo", .value = harness.int(3) }}, .want = &.{ "1, false", "2, false", "3, true", "4, true" }, .subquery_runs = 1 },

    // EXISTS { } and COUNT { } read the outer row (they did; pinned here).
    .{ .q = "MATCH (n:C6525) WHERE EXISTS { MATCH (m:C6525) WHERE m.t = n.t AND m.k > n.k } RETURN n.k AS k", .want = &.{"1"} },
    .{ .q = "MATCH (n:C6525) RETURN n.k AS k, COUNT { MATCH (m:C6525) WHERE m.t = n.t } AS c", .want = &.{ "1, 2", "2, 2", "3, 1", "4, 1" } },
    // CALL { } after a MATCH (a correlated CALL) is refused (SONNY-6343).
    .{ .q = "MATCH (n:C6525) CALL { WITH n MATCH (m:C6525) WHERE m.t = n.t RETURN count(m) AS c } RETURN n.k AS k, c", .err = refused },
};

test "SONNY-6525: a correlated IN / NOT IN subquery reads the outer row, in every session" {
    try harness.inEveryMode("SONNY-6525 correlated subquery", &cases);
}
