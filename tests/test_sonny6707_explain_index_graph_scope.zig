// SONNY-6707 regression: EXPLAIN and PROFILE name a catalog index only when
// it is in the session's graph.
//
// SONNY-1335 / SONNY-6276 made PROFILE report `IndexSeek` (named after the
// catalog index) and EXPLAIN show `IndexSeek` only where a btree or hash
// catalog index covers the label and property IN THE SESSION GRAPH.
// `planned_read_runtime.equalityIndexName` scanned every row of the index
// catalog by label and first column and never compared the row's graph
// (`catalog.rowInGraph`), although SONNY-1319 made index rows graph-scoped: a
// graph with no such index was shown, and profiled, as seeking on the index of
// another graph with the same label and property.
//
// Drives the real gRPC Execute handler in process (the QUIC handler builds the
// same payloads) against a persisted store with graphs g1 and g2.
//
// CANARY: REQ=REQ-SONNY-6707-EXPLAIN-INDEX-GRAPH-SCOPE; FEATURE="EXPLAIN"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_sonny6707_explain_index_graph_scope.zig; OWNER=engine; UPDATED=2026-11-17

const std = @import("std");
const testing = std.testing;
const schema = @import("schema");
const fx = @import("sonny738_r12_grpc_fixture.zig");

const q_where = "MATCH (n:PlanProbe) WHERE n.note = 'n1' RETURN n.k";
const q_inline = "MATCH (n:PlanProbe {note: 'n1'}) RETURN n.k";

/// The access path a plan or profile claims: an index operator, and the index
/// names it carries (PROFILE only).
const Claim = struct { index: bool, names: usize, first: []const u8 };

fn explain(ga: std.mem.Allocator, session: []const u8, body: []const u8) !Claim {
    const q = try std.fmt.allocPrint(ga, "EXPLAIN {s}", .{body});
    const resp = try fx.execute(ga, session, q);
    const p = switch (resp.payload orelse return error.MissingPayload) {
        .explain => |p| p,
        .@"error" => |e| {
            std.debug.print("{s}: {s} {s}\n", .{ q, e.code, e.message });
            return error.QueryFailed;
        },
        else => return error.ExpectedExplain,
    };
    var index = false;
    for (p.ops.items) |op| {
        if (std.mem.eql(u8, op.kind, "IndexSeek") or std.mem.eql(u8, op.kind, "NodeIndexScan")) index = true;
    }
    return .{ .index = index, .names = 0, .first = "" };
}

fn profile(ga: std.mem.Allocator, session: []const u8, body: []const u8) !Claim {
    const q = try std.fmt.allocPrint(ga, "PROFILE {s}", .{body});
    const resp = try fx.execute(ga, session, q);
    const p = switch (resp.payload orelse return error.MissingPayload) {
        .profile => |p| p,
        .@"error" => |e| {
            std.debug.print("{s}: {s} {s}\n", .{ q, e.code, e.message });
            return error.QueryFailed;
        },
        else => return error.ExpectedProfile,
    };
    var index = false;
    var names: usize = 0;
    var first: []const u8 = "";
    for (p.ops.items) |op| {
        if (std.mem.eql(u8, op.op, "IndexSeek") or std.mem.eql(u8, op.op, "NodeIndexScan") or op.index_name.len > 0) index = true;
        if (op.index_name.len > 0) {
            if (names == 0) first = op.index_name;
            names += 1;
        }
    }
    return .{ .index = index, .names = names, .first = first };
}

fn expectPath(ga: std.mem.Allocator, session: []const u8, label: []const u8, body: []const u8, want_index: bool) !void {
    const e = try explain(ga, session, body);
    const p = try profile(ga, session, body);
    if (e.index != want_index or p.index != want_index or (want_index and !std.mem.eql(u8, p.first, "pp_note")) or (!want_index and p.names != 0)) {
        std.debug.print("[{s}] {s}: EXPLAIN index={} PROFILE index={} names={d} first=\"{s}\"; want index={}\n", .{ label, body, e.index, p.index, p.names, p.first, want_index });
    }
    try testing.expectEqual(want_index, e.index);
    try testing.expectEqual(want_index, p.index);
    if (want_index) try testing.expectEqualStrings("pp_note", p.first) else try testing.expectEqual(@as(usize, 0), p.names);
}

test "SONNY-6707: EXPLAIN and PROFILE take an index from the session graph only" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    const s1 = try f.session("one");
    const s2 = try f.session("two");

    try fx.expectRuns(ga, s1, "USE GRAPH g1");
    try fx.expectRuns(ga, s1, "CREATE (:PlanProbe {k: 1, note: 'n1'})");
    try fx.expectRuns(ga, s2, "USE GRAPH g2");
    try fx.expectRuns(ga, s2, "CREATE (:PlanProbe {k: 2, note: 'n1'})");

    // The index exists in g1 only.
    try fx.expectRuns(ga, s1, "CREATE INDEX pp_note FOR (n:PlanProbe) ON (n.note)");

    try expectPath(ga, s1, "g1 has the index", q_where, true);
    try expectPath(ga, s1, "g1 has the index", q_inline, true);

    // g2 has the same label and property, and no such index: a scan.
    try expectPath(ga, s2, "g2 has none", q_where, false);
    try expectPath(ga, s2, "g2 has none", q_inline, false);

    // Once g2 declares its own, g2 seeks on it.
    try fx.expectRuns(ga, s2, "CREATE INDEX pp_note FOR (n:PlanProbe) ON (n.note)");
    try expectPath(ga, s2, "g2 has its own", q_where, true);

    // Dropping g1's index leaves g2's alone, and g1 scans.
    try fx.expectRuns(ga, s1, "DROP INDEX pp_note");
    try expectPath(ga, s1, "g1 dropped", q_where, false);
    try expectPath(ga, s2, "g2 keeps its own", q_where, true);
}
