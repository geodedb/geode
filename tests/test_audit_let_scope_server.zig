// What a client is told about a name nothing binds: the name, and the variable
// that differs from it only in case.
//
// CANARY: REQ=REQ-AUDIT-LET-SCOPE; FEATURE="LetStatement"; ASPECT=ClientMessage; STATUS=TESTED; TEST=tests/test_audit_let_scope_server.zig; OWNER=execution; UPDATED=2026-12-24

const std = @import("std");
const testing = std.testing;
const util = @import("proto_test_util.zig");

const Refusal = struct { q: []const u8, says: []const u8 };

const refusals = [_]Refusal{
    .{ .q = "MATCH (person:P) RETURN Person.k", .says = "'Person' is not bound here, but 'person' is" },
    .{ .q = "LET total = 1, twice = TOTAL * 2 RETURN twice", .says = "'TOTAL' is not bound here, but 'total' is" },
    .{ .q = "MATCH (n:P) RETURN missing", .says = "nothing before this reference binds 'missing'" },
    .{ .q = "CALL db.labels() RETURN LABEL", .says = "'LABEL' is not bound here, but 'label' is" },
    .{ .q = "CALL db.labels() YIELD missed RETURN missed", .says = "binds 'missed'" },
    .{ .q = "LET a = 1, a = 9 RETURN a", .says = "defines a variable once" },
    .{ .q = "MATCH (n:P) LET n = 1 RETURN n", .says = "a LET defines new variables" },
    .{ .q = "SELECT k FROM P", .says = "a FROM clause is not supported: read the graph with MATCH" },
};

fn expectRows(allocator: std.mem.Allocator, client: *util.QuicProtoClient, q: []const u8, count: usize) !void {
    errdefer std.debug.print("query: {s}\n", .{q});
    var result = try client.executeAndCollectWithTimeout(allocator, q, util.emptyParams(), 1000, 60);
    defer result.deinit(allocator);
    if (result.error_code) |code| {
        std.debug.print("{s} {s}\n", .{ code, result.error_message orelse "" });
        return error.StatementFailed;
    }
    try testing.expectEqual(count, result.rows.len);
}

/// The message of each names its clause or its variable.
const named = [_]struct { q: []const u8, code: []const u8, says: []const u8 }{
    .{ .q = "MATCH (n:LS) LET a = n.k CREATE (:LS2 {k: a})", .code = "42000", .says = "CREATE" },
    .{ .q = "MATCH (n:LS) LET a = n.k MERGE (:LS2 {k: a})", .code = "42000", .says = "MERGE" },
    .{ .q = "VALUES (1), (2) AS (v) FOR x IN [v] RETURN x", .code = "0A000", .says = "VALUES" },
    .{ .q = "VALUES (1) AS (v) RETURN v UNION ALL RETURN 7 AS v", .code = "0A000", .says = "VALUES" },
    .{ .q = "LET b = 1 MATCH (b:LS) RETURN b", .code = "42000", .says = "LET" },
    .{ .q = "LET m = 1 RETURN COUNT { MATCH (m:LS) } AS c", .code = "42000", .says = "LET" },
    .{ .q = "WITH c AS (RETURN 1 AS v) LET c = 5 RETURN c", .code = "42000", .says = "already bound" },
    .{ .q = "WITH c AS (RETURN 1 AS v) FOR c IN [7] RETURN c", .code = "42000", .says = "already bound" },
    .{ .q = "WITH c AS (RETURN 1 AS v), c AS (RETURN 2 AS v) RETURN size(c) AS s", .code = "42000", .says = "common table expression" },
    .{ .q = "VALUES (1, 2) AS (v) RETURN v", .code = "42000", .says = "as many values" },
    .{ .q = "VALUES (1, 2) AS (v, v) RETURN v", .code = "42000", .says = "names each column once" },
    .{ .q = "LET a = count(*) RETURN a", .code = "42803", .says = "in a LET" },
};

const placements = [_]struct { q: []const u8, names: []const []const u8 }{
    .{ .q = "MATCH (n:LS) LET a = n.k LET b = a RETURN b", .names = &.{ "a LET after another LET", "in one LET" } },
    .{ .q = "LET a = 1 LET b = a RETURN b", .names = &.{ "another LET", "in one LET" } },
    .{ .q = "WITH 5 AS v LET a = v LET b = a RETURN b", .names = &.{ "a LET after another LET", "in one LET" } },
    .{ .q = "MATCH (n:LS) WITH n.k AS v LET a = v RETURN a", .names = &.{ "a LET after the WITH", "before that WITH" } },
    .{ .q = "MATCH (n:LS) RETURN n.k AS v NEXT LET a = v RETURN a", .names = &.{ "NEXT", "before that WITH or RETURN" } },
    .{ .q = "MATCH (n:LS) LET a = n.k FILTER a > 0 WITH a RETURN a", .names = &.{ "a WITH or NEXT after LET ... FILTER", "WHERE" } },
    .{ .q = "OPTIONAL MATCH (n:LS) LET a = n.k RETURN a", .names = &.{ "LET", "OPTIONAL MATCH", "in a WITH after it" } },
    .{ .q = "MATCH (n:LS) CALL { WITH n RETURN n.k AS v } LET a = v RETURN a", .names = &.{ "CALL { }", "run the subquery first" } },
};

test "a refused name is named" {
    const allocator = testing.allocator;
    var server = try util.spawnServerRandom(allocator, null);
    defer server.deinit();
    var client = try util.QuicProtoClient.connect(allocator, server.getAddr());
    defer client.deinit();
    var hello = try client.hello(allocator, util.defaultUsername(), util.defaultPassword());
    defer hello.deinit(allocator);
    try testing.expect(hello.success);
    var made = try client.executeAndCollectWithTimeout(allocator, "CREATE (:P {k: 1})", util.emptyParams(), 1000, 60);
    made.deinit(allocator);
    // A procedure that writes is refused before it has written.
    try expectRows(allocator, &client, "CALL geode.ts.range(7, 'lt', 0, 100)", 0);
    for ([_][]const u8{
        "CALL geode.ts.insert(7, 'lt', 1, 5) RETURN zz",
        "CALL geode.ts.insert(7, 'lt', 2, 5) RETURN INSERTED",
        "CALL geode.ts.insert(7, 'lt', 3, 5) YIELD zz",
        "CALL geode.ts.insert(7, 'lt', 4, 5) YIELD inserted RETURN zz",
        "CALL geode.ts.insert(7, 'lt', 5, 5) FILTER zz = 1 RETURN inserted",
        "CALL geode.auth.user_create('lt_user', 'Long-enough-9x', 'a@b.c') RETURN generated_password",
    }) |q| {
        errdefer std.debug.print("query: {s}\n", .{q});
        var result = try client.executeAndCollectWithTimeout(allocator, q, util.emptyParams(), 1000, 60);
        defer result.deinit(allocator);
        try testing.expectEqualStrings("42000", result.error_code orelse return error.StatementAnswered);
    }
    try expectRows(allocator, &client, "CALL geode.ts.range(7, 'lt', 0, 100)", 0);
    try expectRows(allocator, &client, "CALL geode.auth.user_list() FILTER username = 'lt_user' RETURN username", 0);
    try expectRows(allocator, &client, "CALL geode.ts.insert(7, 'lt', 6, 5) RETURN inserted", 1);
    try expectRows(allocator, &client, "CALL geode.ts.range(7, 'lt', 0, 100)", 1);
    for (refusals) |refusal| {
        errdefer std.debug.print("query: {s}\n", .{refusal.q});
        var result = try client.executeAndCollectWithTimeout(allocator, refusal.q, util.emptyParams(), 1000, 60);
        defer result.deinit(allocator);
        try testing.expectEqualStrings("42000", result.error_code orelse return error.StatementAnswered);
        const message = result.error_message orelse "";
        errdefer std.debug.print("message: {s}\n", .{message});
        try testing.expect(std.mem.indexOf(u8, message, refusal.says) != null);
    }
    for (named) |c| {
        errdefer std.debug.print("query: {s}\n", .{c.q});
        var result = try client.executeAndCollectWithTimeout(allocator, c.q, util.emptyParams(), 1000, 60);
        defer result.deinit(allocator);
        errdefer std.debug.print("message: {s} {s}\n", .{ result.error_code orelse "", result.error_message orelse "" });
        try testing.expectEqualStrings(c.code, result.error_code orelse return error.StatementAnswered);
        try testing.expect(std.mem.indexOf(u8, result.error_message orelse "", c.says) != null);
    }
    for (placements) |placement| {
        errdefer std.debug.print("query: {s}\n", .{placement.q});
        var result = try client.executeAndCollectWithTimeout(allocator, placement.q, util.emptyParams(), 1000, 60);
        defer result.deinit(allocator);
        try testing.expectEqualStrings("0A000", result.error_code orelse return error.StatementAnswered);
        const message = result.error_message orelse "";
        errdefer std.debug.print("message: {s}\n", .{message});
        for (placement.names) |part| try testing.expect(std.mem.indexOf(u8, message, part) != null);
    }
}
