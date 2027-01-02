// A property map that reads a row's value or an earlier MATCH's variable, in a
// pattern with a hop: `FOR x IN .. MATCH (a {k: x}) MATCH (a)-[r]->(w)`. The
// releases 0.8.23 and 0.8.27 ignored the key and the bound `a`, so a write
// after it changed or deleted every node the pattern reaches.
//
// ISO/IEC 39075:2024 16.7: an element pattern's property specification filters
// the element; a variable already bound keeps its element.
//
// CANARY: REQ=REQ-AUDIT-FOR-HOP-KEYS; FEATURE="MultiChainRelationshipMatch"; ASPECT=KeyFromRow; STATUS=TESTED; TEST=tests/test_audit_for_hop_keys.zig; OWNER=engine; UPDATED=2026-12-23

const harness = @import("read_semantics_batch_harness.zig");
const Case = harness.Case;

// Seed: (:Y{k})-[:R]->(:Q{k})-[:R{w:k}]->(:X{k}) for k 0..3; 8 (:Z{k,g,r}).

test "a key from a FOR row or an earlier MATCH filters a pattern with a hop" {
    const split = " MATCH (a:Q {k: x}) MATCH (a)-[r:R]->(w) RETURN w.k";
    const comma = " MATCH (a:Q {k: x}), (a)-[r:R]->(w) RETURN w.k";
    const hop = " MATCH (a:Q {k: x})-[r:R]->(w) RETURN w.k";
    const two = " MATCH (b:Y {k: x})-[:R]->()-[r:R]->(w) RETURN w.k";
    try harness.inEveryMode("reads", &[_]Case{
        .{ .q = "FOR x IN [999, 998]" ++ split, .want = &.{} },
        .{ .q = "FOR x IN [999, 0]" ++ split, .want = &.{"0"} },
        .{ .q = "FOR x IN [999, 998]" ++ comma, .want = &.{} },
        .{ .q = "FOR x IN [0, 1]" ++ comma, .want = &.{ "0", "1" } },
        .{ .q = "FOR x IN [999, 0]" ++ hop, .want = &.{"0"} },
        .{ .q = "FOR x IN [999, 0]" ++ two, .want = &.{"0"} },
        .{ .q = "FOR x IN [{a: 999}, {a: 2}] MATCH (a:Q {k: x.a}) MATCH (a)-[r:R]->(w) RETURN w.k", .want = &.{"2"} },
        .{ .q = "MATCH (z:Z) MATCH (a:Q {k: z.k + 3})-[r:R]->(w) RETURN a.k, w.k", .want = &.{"3, 3"} },
        .{ .q = "MATCH (z:Z) MATCH (a:Q {k: z.k + 100}) MATCH (a)-[r:R]->(w) RETURN w.k", .want = &.{} },
        .{ .q = "MATCH (a:Q {k: 2}) MATCH (a)-[r:R]->(w) RETURN w.k", .want = &.{"2"} },
    });
}

test "a write after a keyed pattern with a hop changes only what matches" {
    const marked = "MATCH (n) WHERE n.p IS NOT NULL RETURN n.k";
    try harness.inEveryMode("writes", &[_]Case{
        .{ .q = "FOR x IN [999] MATCH (a:Q {k: x}) MATCH (a)-[r:R]->(w) SET w.p = 1", .any_rows = true },
        .{ .q = "FOR x IN [999] MATCH (b:Y {k: x})-[:R]->()-[r:R]->(w) SET w.p = 1", .any_rows = true },
        .{ .q = "MATCH (z:Z) MATCH (a:Q {k: z.k + 100})-[r:R]->(w) SET w.p = 1", .any_rows = true },
        .{ .q = marked, .want = &.{} },
        .{ .q = "FOR x IN [999, 1] MATCH (a:Q {k: x}) MATCH (a)-[r:R]->(w) SET w.p = 1", .any_rows = true },
        .{ .q = marked, .want = &.{"1"} },
        .{ .q = "FOR x IN [999] MATCH (a:Q {k: x}) MATCH (a)-[r:R]->(w) DETACH DELETE w", .any_rows = true },
        .{ .q = "FOR x IN [999] MATCH (a:Q {k: x}), (a)-[r:R]->(w) DELETE r", .any_rows = true },
        .{ .q = "MATCH (a:Q)-[r:R]->(w:X) WHERE r.w IS NOT NULL AND w.k >= 0 AND w.k < 4 RETURN w.k", .want = &.{ "0", "1", "2", "3" } },
    });
}

// ISO/IEC 39075:2024 14.11 / 16.4: every WHERE reads the bound rows.
test "a WHERE after a quantified hop's WHERE keeps the rows" {
    const head = "MATCH (a:Q)-[:S*0..1]->(b) WHERE a.k < 2 ";
    try harness.inEveryMode("quantified then WHERE", &[_]Case{
        .{ .q = head ++ "RETURN b.k", .want = &.{ "0", "1", "1" } },
        .{ .q = head ++ "WITH b WHERE b.k = b.k RETURN b.k", .want = &.{ "0", "1", "1" } },
        .{ .q = head ++ "WITH b WHERE b.k = 1 RETURN b.k", .want = &.{ "1", "1" } },
        .{ .q = head ++ "RETURN b NEXT MATCH (b) WHERE b.k = b.k RETURN b.k", .want = &.{ "0", "1", "1" } },
    });
}
