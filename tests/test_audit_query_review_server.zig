// Review of audit round 1 through a spawned server: parenthesised operands
// (C1), streamed paths (I1), per-pattern path modes (I3) and CANCEL of a
// parallel UNION (I5).
//
// CANARY: REQ=REQ-AUDIT-QUERY-REVIEW; FEATURE="QueryReview"; ASPECT=Server; STATUS=TESTED; TEST=tests/test_audit_query_review_server.zig; OWNER=execution; UPDATED=2026-12-22

const std = @import("std");
const testing = std.testing;
const util = @import("proto_test_util.zig");
const schema = @import("schema");
const quic = @import("transport/quic");
const named = @import("audit_column_names_table.zig").names;

/// 400^3 bindings, none of which survives: it runs for minutes unless cancelled.
const join_query = "MATCH (a:KP), (c:KP), (d:KP) WHERE a.i + c.i + d.i < 0 RETURN a.i";

fn query(allocator: std.mem.Allocator, client: *util.QuicProtoClient, text: []const u8, want: []const i64) !void {
    var result = try client.executeAndCollectWithTimeout(allocator, text, util.emptyParams(), 1000, 60);
    defer result.deinit(allocator);
    if (result.error_code) |code| {
        std.debug.print("{s}: {s} {s}\n", .{ text, code, result.error_message orelse "" });
        return error.StatementFailed;
    }
    errdefer std.debug.print("query: {s}\n", .{text});
    try testing.expectEqual(want.len, result.rows.len);
    for (result.rows, want) |row, value| try testing.expectEqual(value, row[0].int);
}

fn login(allocator: std.mem.Allocator, client: *util.QuicProtoClient) !void {
    var hello = try client.hello(allocator, util.defaultUsername(), util.defaultPassword());
    defer hello.deinit(allocator);
    try testing.expect(hello.success);
}

/// Send CANCEL for `target` on `from` and return the server's answer, which it
/// sends after setting the flag.
fn cancel(allocator: std.mem.Allocator, from: *util.QuicProtoClient, target: u64) !bool {
    try from.writeMessage(.{ .cancel = .{ .stream_id = target } });
    var packet = try from.readPacketWait(allocator, .{ .while_server_alive_ms = 5000 });
    defer packet.deinit(allocator);
    const msg = packet.quic orelse return error.InvalidMessage;
    if (msg != .cancel) return error.InvalidMessage;
    return msg.cancel.cancelled;
}

/// CANCEL counts only a running statement, and nothing tells the client when
/// one has started: repeat until the server says it cancelled it.
fn cancelOnceRunning(allocator: std.mem.Allocator, from: *util.QuicProtoClient, target: u64) !void {
    for (0..600) |_| {
        if (try cancel(allocator, from, target)) return;
        std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(100), .awake) catch {};
    }
    return error.StatementNeverRan;
}

/// One QUIC connection carrying several streams. A stream wrapper borrows the
/// connection: release it with `releaseStream`, never `QuicProtoClient.deinit`.
const MuxConn = struct {
    allocator: std.mem.Allocator,
    client: quic.QuicClient,

    fn connect(allocator: std.mem.Allocator, addr: []const u8) !MuxConn {
        const parsed = try util.parseAddr(addr);
        var client = quic.QuicClient.init(allocator);
        errdefer client.deinit();
        try client.connectInsecure(parsed.host, parsed.port, true);
        try client.waitForHandshake(10);
        return .{ .allocator = allocator, .client = client };
    }

    fn openStream(self: *MuxConn) !util.QuicProtoClient {
        const stream = try self.client.openStream(true);
        return .{ .allocator = self.allocator, .client = self.client, .stream = stream };
    }

    fn releaseStream(s: *util.QuicProtoClient) void {
        s.stream.deinit();
        if (s.session_id.len > 0) s.allocator.free(s.session_id);
        s.session_id = "";
    }
};

test "C1, I1 and I3 over the wire" {
    const allocator = testing.allocator;
    var server = try util.spawnServerRandom(allocator, null);
    defer server.deinit();
    var client = try util.QuicProtoClient.connect(allocator, server.getAddr());
    defer client.deinit();
    try login(allocator, &client);
    try query(allocator, &client, "FOR i IN range(1, 4) CREATE (:O {v: i})", &.{});
    try query(allocator, &client, "(MATCH (n:O) RETURN n.v AS x ORDER BY n.v LIMIT 1) UNION ALL RETURN 9 AS x", &.{ 1, 9 });
    try query(allocator, &client, "FOR i IN range(1, 10) CREATE (:K {i: i})", &.{});
    {
        var made = try client.executeAndCollectWithTimeout(allocator, "MATCH (a:K), (b:K) WHERE a.i <> b.i CREATE (a)-[:T]->(b)", util.emptyParams(), 1000, 60);
        made.deinit(allocator);
    }
    try query(allocator, &client, "MATCH TRAIL (a:K {i: 1})-[:T*1..8]->(x) RETURN 1 AS c LIMIT 3", &.{ 1, 1, 1 });
    try query(allocator, &client, "MATCH (a:K {i: 1}) WHERE EXISTS { MATCH (a)-[:T*1..8]->(x) } RETURN a.i AS i", &.{1});
    try query(allocator, &client, "MATCH (a:K {i: 1}) MATCH TRAIL (a)-[:T*1..2]->(x) RETURN count(*) AS c", &.{72});

    try query(allocator, &client, "RETURN 1 AS x INTERSECT RETURN 1 AS x", &.{1});
    try query(allocator, &client, "RETURN 1 AS x EXCEPT RETURN 2 AS x", &.{1});
    try query(allocator, &client, "RETURN 1 AS x INTERSECT ALL RETURN 2 AS x", &.{});
    try query(allocator, &client, "RETURN 1 AS x EXCEPT ALL RETURN 1 AS x", &.{});
}

test "I5: CANCEL reaches the arms of a parallel UNION" {
    const allocator = testing.allocator;
    var server = try util.spawnServerRandom(allocator, null);
    defer server.deinit();

    var conn = try MuxConn.connect(allocator, server.getAddr());
    defer conn.client.closeGraceful(quic.app_error.no_error);
    var control = try conn.openStream();
    defer MuxConn.releaseStream(&control);
    try login(allocator, &control);
    var worker = try conn.openStream();
    defer MuxConn.releaseStream(&worker);
    try login(allocator, &worker);
    try query(allocator, &worker, "FOR i IN range(1, 400) CREATE (:KP {i: i})", &.{});

    try worker.writeMessage(.{ .execute = schema.ExecuteRequest{
        .session_id = worker.session_id,
        .query = join_query ++ " UNION " ++ join_query,
        .params = .empty,
    } });
    try cancelOnceRunning(allocator, &control, worker.stream.stream_id);
    var packet = try worker.readPacketWait(allocator, .{ .while_server_alive_ms = 30_000 });
    defer packet.deinit(allocator);
    const msg = packet.quic orelse return error.InvalidMessage;
    if (msg != .execute) return error.InvalidMessage;
    const status = msg.execute.status orelse return error.InvalidMessage;
    try testing.expectEqualStrings("57014", status.status_class);
}

test "a column is named after its expression on a persisted server" {
    const allocator = testing.allocator;
    var server = try util.spawnServerRandom(allocator, null);
    defer server.deinit();
    var client = try util.QuicProtoClient.connect(allocator, server.getAddr());
    defer client.deinit();
    try login(allocator, &client);
    for ([_][]const u8{
        "FOR k IN range(0, 4) CREATE (:Y {k: k})-[:R]->(:Q {k: k})-[:R]->(:X {k: k})",
        "FOR k IN range(0, 8) CREATE (:Z {k: k, g: k / 4})",
        "MATCH (a:Q {k: 0}), (b:Q {k: 1}) CREATE (a)-[:S]->(b)",
    }) |q| {
        var made = try client.executeAndCollectWithTimeout(allocator, q, util.emptyParams(), 1000, 60);
        defer made.deinit(allocator);
        try testing.expect(made.error_code == null);
    }
    var wrong: usize = 0;
    for (named) |n| {
        var r = try client.executeAndCollectWithTimeout(allocator, n.q, util.emptyParams(), 1000, 60);
        defer r.deinit(allocator);
        const same = r.error_code == null and r.columns.len == n.columns.len and for (r.columns, n.columns) |got, want| {
            if (!std.mem.eql(u8, got, want)) break false;
        } else true;
        if (same) continue;
        wrong += 1;
        std.debug.print("{s}: want {s}.., got", .{ n.q, n.columns[0] });
        for (r.columns) |c| std.debug.print(" {s}", .{c});
        std.debug.print(" {s} {s}\n", .{ r.error_code orelse "", r.error_message orelse "" });
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

/// A complete digraph on `n` :K nodes.
fn seedComplete(allocator: std.mem.Allocator, client: *util.QuicProtoClient, comptime n: u32) !void {
    for ([_][]const u8{
        std.fmt.comptimePrint("FOR i IN range(1, {d}) CREATE (:K {{i: i}})", .{n + 1}),
        "MATCH (a:K), (b:K) WHERE a.i <> b.i CREATE (a)-[:T]->(b)",
    }) |q| {
        var made = try client.executeAndCollectWithTimeout(allocator, q, util.emptyParams(), 1000, 60);
        defer made.deinit(allocator);
        try testing.expect(made.error_code == null);
    }
}

test "CANCEL ends a COUNT, an EXISTS and a walk inside them" {
    const allocator = testing.allocator;
    var server = try util.spawnServerRandom(allocator, null);
    defer server.deinit();
    var conn = try MuxConn.connect(allocator, server.getAddr());
    defer conn.client.closeGraceful(quic.app_error.no_error);
    var control = try conn.openStream();
    defer MuxConn.releaseStream(&control);
    try login(allocator, &control);
    var worker = try conn.openStream();
    defer MuxConn.releaseStream(&worker);
    try login(allocator, &worker);
    try seedComplete(allocator, &worker, 12);

    const chain = "-[:T]->()" ** 8;
    for ([_][]const u8{
        "MATCH (a:K {i: 1}) RETURN COUNT { MATCH (a)" ++ chain ++ " }",
        "MATCH (a:K {i: 1}) WHERE EXISTS { MATCH (a)" ++ chain ++ "-[:T]->(z) WHERE z.i < 0 } RETURN a.i",
    }) |slow| {
        errdefer std.debug.print("not cancelled: {s}\n", .{slow});
        try worker.writeMessage(.{ .execute = schema.ExecuteRequest{ .session_id = worker.session_id, .query = slow, .params = .empty } });
        // Not at once: a CANCEL that lands before the walk starts is answered
        // by any poll ahead of it, and shows nothing about the walk.
        std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(700), .awake) catch {};
        try cancelOnceRunning(allocator, &control, worker.stream.stream_id);
        var packet = try worker.readPacketWait(allocator, .{ .while_server_alive_ms = 20_000 });
        defer packet.deinit(allocator);
        const msg = packet.quic orelse return error.InvalidMessage;
        if (msg != .execute) return error.InvalidMessage;
        const status = msg.execute.status orelse return error.InvalidMessage;
        try testing.expectEqualStrings("57014", status.status_class);
    }
}

/// The server's peak resident memory, in KiB.
fn peakKb(server: *const util.ServerHandle) !u64 {
    var path: [64]u8 = undefined;
    var buf: [8192]u8 = undefined;
    const name = try std.fmt.bufPrint(&path, "/proc/{d}/status", .{server.child.id.?});
    const fd = try std.posix.openat(std.posix.AT.FDCWD, name, .{}, 0);
    defer _ = std.c.close(fd);
    const text = buf[0..try std.posix.read(fd, &buf)];
    const at = std.mem.indexOf(u8, text, "VmHWM:") orelse return error.NoPeak;
    var words = std.mem.tokenizeAny(u8, text[at + 6 ..], " \t\n");
    return std.fmt.parseInt(u64, words.next() orelse return error.NoPeak, 10);
}

/// Resets the server's peak resident set to what it holds now (`clear_refs` 5),
/// so a seed's peak does not hide the growth measured after it.
fn resetPeak(server: *const util.ServerHandle) !void {
    var path: [64]u8 = undefined;
    const name = try std.fmt.bufPrintZ(&path, "/proc/{d}/clear_refs", .{server.child.id.?});
    const fd = std.c.open(name, .{ .ACCMODE = .WRONLY });
    if (fd < 0) return error.NoClearRefs;
    defer _ = std.c.close(fd);
    if (std.c.write(fd, "5", 1) != 1) return error.NoClearRefs;
}

test "a variable-length walk stays within the read budget" {
    const allocator = testing.allocator;
    var server = try util.spawnServerRandom(allocator, &.{"GEODE_READ_EXECUTOR_BUDGET_MB=32"});
    defer server.deinit();
    var client = try util.QuicProtoClient.connect(allocator, server.getAddr());
    defer client.deinit();
    try login(allocator, &client);
    // The servers of this file share a data directory: a label of its own.
    for ([_][]const u8{
        "FOR i IN range(0, 10) CREATE (:Dense {i: i})",
        "MATCH (a:Dense), (b:Dense) WHERE a.i <> b.i CREATE (a)-[:D]->(b)",
    }) |q| {
        var made = try client.executeAndCollectWithTimeout(allocator, q, util.emptyParams(), 1000, 60);
        defer made.deinit(allocator);
        try testing.expect(made.error_code == null);
    }
    try query(allocator, &client, "MATCH (:Dense)-[r:D]->(:Dense) RETURN count(*)", &.{90});
    try resetPeak(&server);
    const before = try peakKb(&server);
    const started = std.Io.Clock.awake.now(std.testing.io);
    var result = try client.executeAndCollectWithTimeout(allocator, "MATCH (a:Dense)-[:D*1..5]->(b) WHERE b.i < 0 RETURN count(*)", util.emptyParams(), 1000, 120);
    defer result.deinit(allocator);
    std.debug.print("walk took {d} ms\n", .{started.durationTo(std.Io.Clock.awake.now(std.testing.io)).toMilliseconds()});
    const grown = (try peakKb(&server)) - before;
    std.debug.print("peak grew {d} KiB\n", .{grown});
    // Some 290,000 paths, none of them a row: unrefused, their scratch was
    // over twice the budget.
    try testing.expectEqualStrings("53200", result.error_code orelse "answered");
    try testing.expect(grown < 96 * 1024);
}

test "a set operand's clauses, RETURN * and refusals on a persisted server" {
    const allocator = testing.allocator;
    var server = try util.spawnServerRandom(allocator, null);
    defer server.deinit();
    var client = try util.QuicProtoClient.connect(allocator, server.getAddr());
    defer client.deinit();
    try login(allocator, &client);
    var made = try client.executeAndCollectWithTimeout(allocator, "FOR i IN range(1, 4) CREATE (:So {k: i})", util.emptyParams(), 1000, 60);
    made.deinit(allocator);
    try query(allocator, &client, "MATCH (n:So) RETURN n.k AS x ORDER BY x DESC LIMIT 1 UNION ALL RETURN 100 AS x", &.{ 3, 100 });
    var star = try client.executeAndCollectWithTimeout(allocator, "MATCH (n:So {k: 1}) RETURN *", util.emptyParams(), 1000, 60);
    defer star.deinit(allocator);
    try testing.expect(star.error_code == null);
    try testing.expectEqual(@as(usize, 1), star.rows.len);
    try testing.expectEqual(@as(usize, 1), star.columns.len);
    try testing.expectEqualStrings("n", star.columns[0]);
    for ([_][]const u8{
        "RETURN 1 AS x UNION ((RETURN 2 AS x) UNION RETURN 3 AS x)",
        "RETURN 1 AS x UNION (RETURN 2 AS x UNION RETURN 3 AS x)",
    }) |nested| {
        var refused = try client.executeAndCollectWithTimeout(allocator, nested, util.emptyParams(), 1000, 60);
        defer refused.deinit(allocator);
        errdefer std.debug.print("{s}: {s}\n", .{ nested, refused.error_message orelse "answered" });
        try testing.expect(std.mem.indexOf(u8, refused.error_message orelse "", "nested") != null);
    }
    // A time-series call answers an error only where there is a store.
    var bogus = try client.executeAndCollectWithTimeout(allocator, "MATCH (a:So {k: 1}) WHERE NOT EXISTS { MATCH (b:So) WHERE timeseries.interpolate(1, 'x', 150, 'bogus') > 0 } RETURN a.k", util.emptyParams(), 1000, 60);
    defer bogus.deinit(allocator);
    try testing.expectEqualStrings("22023", bogus.error_code orelse "answered");
}

/// Runs `text` on a server with a 64 MiB read budget, and returns how much its
/// peak resident memory grew, in KiB, and the status it answered with ("" for
/// rows, whose first cell is checked against `want`).
fn measured(allocator: std.mem.Allocator, server: *const util.ServerHandle, client: *util.QuicProtoClient, text: []const u8, want: ?i64) !u64 {
    try resetPeak(server);
    const before = try peakKb(server);
    var result = try client.executeAndCollectWithTimeout(allocator, text, util.emptyParams(), 1000, 300);
    defer result.deinit(allocator);
    const grown = (try peakKb(server)) -| before;
    std.debug.print("{s}: peak grew {d} KiB\n", .{ text, grown });
    errdefer std.debug.print("{s}: {s} {s}\n", .{ text, result.error_code orelse "answered", result.error_message orelse "" });
    if (want) |value| {
        try testing.expect(result.error_code == null);
        try testing.expectEqual(value, result.rows[0][0].int);
    } else {
        try testing.expectEqualStrings("53200", result.error_code orelse "answered");
    }
    return grown;
}

test "COUNT, EXISTS, quantifiers and comprehensions hold the process within the budget" {
    const allocator = testing.allocator;
    var server = try util.spawnServerRandom(allocator, &.{"GEODE_READ_EXECUTOR_BUDGET_MB=64"});
    defer server.deinit();
    var client = try util.QuicProtoClient.connect(allocator, server.getAddr());
    defer client.deinit();
    try login(allocator, &client);
    try query(allocator, &client, "FOR i IN range(0, 100) CREATE (:Cw {i: i})", &.{});

    var over: usize = 0;
    // A comma pattern: a million combinations of a hundred nodes.
    if (try measured(allocator, &server, &client, "RETURN COUNT { MATCH (b:Cw), (c:Cw), (d:Cw) WHERE b.i < 0 }", 0) > 96 * 1024) over += 1;
    if (try measured(allocator, &server, &client, "MATCH (a:Cw {i: 1}) WHERE NOT EXISTS { MATCH (b:Cw), (c:Cw), (d:Cw) WHERE d.i < 0 } RETURN a.i", 1) > 96 * 1024) over += 1;
    if (try measured(allocator, &server, &client, "RETURN CASE WHEN all(x IN range(0, 5000000) WHERE x >= 0) THEN 1 ELSE 0 END", 1) > 96 * 1024) over += 1;
    // Lists past the budget are refused before they take the memory.
    if (try measured(allocator, &server, &client, "RETURN size(range(0, 9999999))", null) > 96 * 1024) over += 1;
    if (try measured(allocator, &server, &client, "RETURN size([x IN range(0, 5000000) | x])", null) > 256 * 1024) over += 1;
    try testing.expectEqual(@as(usize, 0), over);
}

test "a repeated name before NEXT is refused as that" {
    const allocator = testing.allocator;
    var server = try util.spawnServerRandom(allocator, null);
    defer server.deinit();
    var client = try util.QuicProtoClient.connect(allocator, server.getAddr());
    defer client.deinit();
    try login(allocator, &client);
    var refused = try client.executeAndCollectWithTimeout(allocator, "RETURN 1 AS x, 2 AS x NEXT RETURN *", util.emptyParams(), 1000, 60);
    defer refused.deinit(allocator);
    errdefer std.debug.print("message: {s}\n", .{refused.error_message orelse "answered"});
    try testing.expect(std.mem.indexOf(u8, refused.error_message orelse "", "NEXT") != null);
}

// CANARY: REQ=REQ-AUDIT-ELEMENT-MEMORY; FEATURE="ListComprehension"; ASPECT=FilterScratch; STATUS=TESTED; TEST=tests/test_audit_query_review_server.zig; OWNER=eval; UPDATED=2026-12-23
test "what a list element's filter builds is gone with the element" {
    const allocator = testing.allocator;
    var server = try util.spawnServerRandom(allocator, &.{"GEODE_READ_EXECUTOR_BUDGET_MB=256"});
    defer server.deinit();
    var client = try util.QuicProtoClient.connect(allocator, server.getAddr());
    defer client.deinit();
    try login(allocator, &client);

    var over: usize = 0;
    const long = "'" ++ "a" ** 200 ++ "'";
    // 1,000,000 concatenations of 200 bytes, none kept.
    if (try measured(allocator, &server, &client, "RETURN size([x IN range(0, 1000000) WHERE " ++ long ++ " || 'b' = 'z' | x])", 0) > 128 * 1024) over += 1;
    // 2,000 inner lists of 2,000 elements each, one at a time.
    if (try measured(allocator, &server, &client, "RETURN CASE WHEN all(x IN range(0, 2000) WHERE size([y IN range(0, 2000) WHERE y < 0 | y]) = 0) THEN 1 ELSE 0 END", 1) > 128 * 1024) over += 1;
    if (try measured(allocator, &server, &client, "RETURN size([x IN range(0, 2000) WHERE size([y IN range(0, 2000) WHERE y < 0 | y]) = 0 | x])", 2000) > 128 * 1024) over += 1;
    try testing.expectEqual(@as(usize, 0), over);
}

// CANARY: REQ=REQ-AUDIT-SUBQUERY-MEMORY; FEATURE="CountSubquery"; ASPECT=NodeCopies; STATUS=TESTED; TEST=tests/test_audit_query_review_server.zig; OWNER=engine; UPDATED=2026-12-23
test "a correlated COUNT keeps one copy of a node, not one for every outer row" {
    const allocator = testing.allocator;
    var server = try util.spawnServerRandom(allocator, &.{"GEODE_READ_EXECUTOR_BUDGET_MB=256"});
    defer server.deinit();
    var client = try util.QuicProtoClient.connect(allocator, server.getAddr());
    defer client.deinit();
    try login(allocator, &client);
    try query(allocator, &client, "FOR i IN range(0, 1000) CREATE (:Cn {i: i})", &.{});

    // A million nodes read by the subquery, a thousand distinct ones.
    const grown = try measured(allocator, &server, &client, "MATCH (a:Cn) WHERE COUNT { MATCH (b:Cn) WHERE b.i < a.i } >= 0 RETURN count(*)", 1000);
    try testing.expect(grown < 128 * 1024);
}

// CANARY: REQ=REQ-AUDIT-ELEMENT-MEMORY; FEATURE="ExpressionEvaluator"; ASPECT=ConsumedLists; STATUS=TESTED; TEST=tests/test_audit_query_review_server.zig; OWNER=eval; UPDATED=2026-12-23
test "a list an expression only counts or searches is not kept for every row" {
    const allocator = testing.allocator;
    var server = try util.spawnServerRandom(allocator, &.{"GEODE_READ_EXECUTOR_BUDGET_MB=256"});
    defer server.deinit();
    var client = try util.QuicProtoClient.connect(allocator, server.getAddr());
    defer client.deinit();
    try login(allocator, &client);

    var over: usize = 0;
    for ([_][]const u8{
        "FOR i IN range(1, 100000) RETURN sum(size([x IN range(1, 100) | x + i]))",
        "FOR i IN range(1, 100000) RETURN sum(CASE WHEN i IN range(1, 1000) THEN 1 ELSE 0 END)",
        "FOR i IN range(1, 100000) RETURN sum(CASE WHEN all(x IN range(1, 100) WHERE x > 0) THEN 1 ELSE 0 END)",
    }, // `range(a, b)` stops before b.
        [_]i64{ 9_899_901, 999, 99999 }) |text, want|
    {
        if (try measured(allocator, &server, &client, text, want) > 128 * 1024) over += 1;
    }
    try testing.expectEqual(@as(usize, 0), over);
}

// CANARY: REQ=REQ-AUDIT-ELEMENT-MEMORY; FEATURE="ExpressionEvaluator"; ASPECT=RowConditions; STATUS=TESTED; TEST=tests/test_audit_query_review_server.zig; OWNER=eval; UPDATED=2026-12-24
test "what a row's expressions build over a product is gone with the row" {
    const allocator = testing.allocator;
    // A Debug build on a loaded host takes longer over a product than the
    // connection's stall watchdog waits (57014); memory is what is measured.
    var server = try util.spawnServerRandom(allocator, &.{"GEODE_QUIC_STALL_CANCEL_MS=600000"});
    defer server.deinit();
    var client = try util.QuicProtoClient.connect(allocator, server.getAddr());
    defer client.deinit();
    try login(allocator, &client);
    try query(allocator, &client, "FOR i IN range(0, 300) CREATE (:Cx {i: i})", &.{});
    try query(allocator, &client, "FOR i IN range(0, 300) CREATE (:Cy {i: i})", &.{});

    // 12,000 rows, each building a list of a thousand: hundreds of MiB when
    // one is kept for each.
    const from = "MATCH (a:Cx), (b:Cy) WHERE a.i < 40 ";
    var over: usize = 0;
    for ([_]struct { text: []const u8, want: i64 }{
        .{ .text = from ++ "AND b.i IN range(0, 1000) RETURN count(*)", .want = 12000 },
        .{ .text = from ++ "AND head(range(0, 1000)) = 0 RETURN count(*)", .want = 12000 },
        .{ .text = from ++ "AND size([x IN range(0, 1000) | x + a.i]) > 0 RETURN count(*)", .want = 12000 },
        .{ .text = from ++ "AND EXISTS { MATCH (c:Cy) WHERE c.i = a.i AND c.i IN range(0, 1000) } RETURN count(*)", .want = 12000 },
        .{ .text = from ++ "RETURN count(head(range(0, 1000)))", .want = 12000 },
        .{ .text = from ++ "RETURN sum(last(range(0, 1000)))", .want = 11_988_000 },
        .{ .text = from ++ "RETURN sum(range(0, 1000)[1])", .want = 12000 },
        .{ .text = from ++ "RETURN a.i ORDER BY head(range(0, 1000)), a.i LIMIT 1", .want = 0 },
        .{ .text = "MATCH (a:Cx) OPTIONAL MATCH (b:Cy) WHERE a.i < 40 AND b.i IN range(0, 1000) RETURN count(b)", .want = 12000 },
        // Every combination rejected: each held 2 KB of its two nodes.
        .{ .text = "MATCH (a:Cx), (b:Cy) WHERE false RETURN count(*)", .want = 0 },
        .{ .text = from ++ "RETURN count(range(0, 1000))", .want = 12000 },
    }) |c| {
        if (try measured(allocator, &server, &client, c.text, c.want) > 128 * 1024) over += 1;
    }
    try testing.expectEqual(@as(usize, 0), over);
}

test "what a FOR's range() took is given back before its next row" {
    const allocator = testing.allocator;
    var server = try util.spawnServerRandom(allocator, &.{"GEODE_READ_EXECUTOR_BUDGET_MB=32"});
    defer server.deinit();
    var client = try util.QuicProtoClient.connect(allocator, server.getAddr());
    defer client.deinit();
    try login(allocator, &client);
    // Two million elements in all, a thousand at a time.
    try query(allocator, &client, "FOR i IN range(0, 2000) FOR x IN range(0, 1000) FILTER x = 0 RETURN count(*)", &.{2000});
    try query(allocator, &client, "FOR i IN range(0, 50) FOR j IN range(0, 50) FOR x IN range(0, 1000) FILTER x = 0 RETURN count(*)", &.{2500});
    try query(allocator, &client, "FOR i IN range(0, 2000) FOR x IN range(0, 1000) FILTER x = i RETURN x LIMIT 1", &.{0});
}
