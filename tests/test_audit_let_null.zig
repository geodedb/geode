// CANARY: REQ=REQ-AUDIT-LET-NULL; FEATURE="LetStatement"; ASPECT=AfterAMatch; STATUS=IMPL; TEST=tests/test_audit_let_null.zig; OWNER=engine; UPDATED=2026-12-24
//! Audit 2026-12-22, intentionally red (docs/KNOWN_TEST_ISSUES.md): a LET
//! after a MATCH evaluates its definitions apart, so one that reads another
//! reads null (ISO/IEC 39075:2024 14.7 SR 9-11: it sees the ones before it),
//! and a list comprehension's variable is hidden by a definition of its name.
//! fix/2026-12-22-let answers these; the merge of that branch registers this
//! step through shardDep.

const h = @import("read_semantics_batch_harness.zig");

const cases = [_]h.Case{
    .{ .q = "MATCH (n:Z) WHERE n.k < 3 LET a = n.k, b = a RETURN b", .want = &.{ "0", "1", "2" } },
    .{ .q = "MATCH (n:Z) WHERE n.k < 3 LET a = n.k, b = a * 10 WITH b WHERE b > 5 RETURN b", .want = &.{ "10", "20" } },
    .{ .q = "MATCH (:Z {k: 1}) LET a = 1, b = a RETURN b", .want = &.{"1"} },
    .{ .q = "LET x = 3, b = [x IN [1, 2] | x] RETURN b", .want = &.{"[1, 2]"} },
};

test "a definition of a LET after a MATCH sees the ones before it" {
    try h.inEveryMode("LET after a MATCH", &cases);
}
