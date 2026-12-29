// Merge of 2026-12-24: whom the audit records of a forwarded statement name.
// The record was begun before the envelope was read, so it named the cluster
// peer, and whether the user may record in a graph's own log was asked of the
// peer's rights.
//
// A real `geode serve` that knows the cluster token, over QUIC and gRPC.
//
// CANARY: REQ=REQ-AUDIT-FORWARDED-IDENTITY; FEATURE="Audit"; ASPECT=ForwardedStatementRecord; STATUS=TESTED; TEST=tests/test_audit_forwarded_records.zig; OWNER=security; UPDATED=2026-12-24
const std = @import("std");
const builtin = @import("builtin");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");
const forwarded = @import("forwarded_fixture.zig");

const testing = std.testing;
const a = testing.allocator;
const io = testing.io;
const User = forwarded.User;
const security_graph = "__geode_security";

/// The audit log of `graph` in `data`; "" when there is none.
fn logOf(arena: std.mem.Allocator, data: []const u8, graph: []const u8) ![]const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, data, .{ .iterate = true });
    defer dir.close(io);
    // A registry entry is the name's length (u32), the name and the uuid.
    const entry = try std.fmt.allocPrint(arena, "....{s}", .{graph});
    std.mem.writeInt(u32, entry[0..4], @intCast(graph.len), .little);
    var it = dir.iterate();
    while (try it.next(io)) |file| {
        if (file.kind != .file) continue;
        const bytes = dir.readFileAlloc(io, file.name, arena, .limited(16 << 20)) catch continue;
        if (!std.mem.startsWith(u8, bytes, "GEODREG1")) continue;
        const at = (std.mem.indexOf(u8, bytes, entry) orelse continue) + entry.len;
        const path = try std.fmt.allocPrint(arena, "{s}/audit.jsonl", .{&std.fmt.bytesToHex(bytes[at..][0..16].*, .lower)});
        return dir.readFileAlloc(io, path, arena, .limited(16 << 20)) catch "";
    }
    return error.GraphNotInRegistry;
}

const Want = struct {
    log: []const u8,
    user: []const u8,
    action: []const u8,
    graph: []const u8,
    /// "sqlstate" or "reason" of the details, if it has one.
    why: ?[]const u8 = null,
};

fn count(arena: std.mem.Allocator, data: []const u8, want: Want) !usize {
    var n: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, try logOf(arena, data, want.log), '\n');
    while (lines.next()) |line| {
        const r = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
        const details = switch (r.object.get("details") orelse continue) {
            .object => |o| o,
            else => continue,
        };
        const user = details.get("username") orelse continue;
        if (!std.mem.eql(u8, user.string, want.user)) continue;
        if (std.mem.eql(u8, want.action, "*")) {
            n += 1;
            continue;
        }
        if (std.mem.indexOf(u8, line, try std.fmt.allocPrint(arena, "\"graph\":\"{s}\"", .{want.graph})) == null) continue;
        const action = r.object.get("action") orelse continue;
        if (action != .string or !std.mem.eql(u8, action.string, want.action)) continue;
        const why = details.get("sqlstate") orelse details.get("reason");
        if (want.why) |w| {
            if (why == null or !std.mem.eql(u8, why.?.string, w)) continue;
        } else if (why != null) continue;
        n += 1;
    }
    return n;
}

fn expectSays(c: *forwarded.Client, user: ?User, query: []const u8, code: []const u8) !void {
    var answer = try c.ask(query, user);
    defer answer.deinit();
    if (std.mem.eql(u8, answer.code(), code)) return;
    std.debug.print("{s}: {s}: {s}, expected {s}\n", .{ if (user) |u| u.name else "own", query, answer.code(), code });
    return error.WrongAnswer;
}

test "a statement forwarded for a user is recorded as theirs, by their rights" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir = try scratch.ScratchDir.create("audit-forwarded-records");
    defer dir.remove();
    const data = try std.fs.path.join(a, &.{ dir.path(), "data" });
    defer a.free(data);
    var node = try forwarded.Node.startAlone(data, &.{}, &.{"GEODE_AUDIT_GRAPHS=default,other"});
    defer node.stop();
    var admin = try node.connect(.quic);
    defer admin.deinit();
    try testing.expect(try admin.login(util.defaultUsername(), util.defaultPassword(), null));
    try expectSays(&admin, null, "CREATE GRAPH other", "ok");
    var arena_state: std.heap.ArenaAllocator = .init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var wrong: usize = 0;
    inline for (forwarded.lanes) |lane| {
        const tag = @tagName(lane);
        const writer: User = .{ .name = "recwriter" ++ tag, .role = "ReadWrite" };
        const outsider: User = .{ .name = "recoutsider" ++ tag };
        const at_other: User = .{ .name = "recnamed" ++ tag, .graph = "other" };
        const loser: User = .{ .name = "recloser" ++ tag };
        var peer = try node.peer(lane, null);
        defer peer.deinit();

        try expectSays(&peer, writer, "CREATE (:Rec {k: 1})", "ok");
        // The peer could use `other`; they may not, whether they name it in
        // the statement or in the envelope.
        try expectSays(&peer, outsider, "USE GRAPH other", "42501");
        try expectSays(&peer, at_other, "RETURN 1 AS x", "42501");
        // Their transaction ends with their right.
        try expectSays(&admin, null, "CREATE USER " ++ loser.name ++ " SET PASSWORD 'A Passphrase For Fwd Records' ROLE readonly", "ok");
        try expectSays(&admin, null, "GRANT ALL ON GRAPH other TO " ++ loser.name, "ok");
        for ([_][]const u8{ "USE GRAPH other", "START TRANSACTION", "CREATE (:Rec {k: 2})" }) |q| try expectSays(&peer, loser, q, "ok");
        // Another's, refused for it, is recorded as the other's.
        try expectSays(&peer, writer, "RETURN 1 AS x", "25000");
        try expectSays(&admin, null, "REVOKE ALL ON GRAPH other FROM " ++ loser.name, "ok");
        try expectSays(&peer, loser, "RETURN 1 AS x", "42501");

        for ([_]struct { Want, usize }{
            // Before it ran, and after.
            .{ .{ .log = "default", .user = writer.name, .action = "Create", .graph = "default" }, 2 },
            .{ .{ .log = security_graph, .user = outsider.name, .action = "UseGraph", .graph = "other", .why = "42501" }, 1 },
            .{ .{ .log = "other", .user = outsider.name, .action = "*", .graph = "" }, 0 },
            .{ .{ .log = security_graph, .user = at_other.name, .action = "Unparsed", .graph = "default", .why = "42501" }, 1 },
            .{ .{ .log = security_graph, .user = writer.name, .action = "Unparsed", .graph = "default", .why = "25000" }, 1 },
            .{ .{ .log = "other", .user = loser.name, .action = "TransactionBegin", .graph = "other" }, 1 },
            .{ .{ .log = "other", .user = loser.name, .action = "TransactionRollback", .graph = "other", .why = "access_lost" }, 1 },
            // Nothing of it is the peer's.
            .{ .{ .log = "default", .user = "geode-cluster", .action = "*", .graph = "" }, 0 },
            .{ .{ .log = "other", .user = "geode-cluster", .action = "*", .graph = "" }, 0 },
        }) |case| {
            const n = try count(arena, data, case[0]);
            if (n == case[1]) continue;
            wrong += 1;
            std.debug.print("{s}: log of {s}, {s}, {s} on {s} ({?s}): {d} records, expected {d}\n", .{ tag, case[0].log, case[0].user, case[0].action, case[0].graph, case[0].why, n, case[1] });
        }
    }
    if (wrong > 0) for ([_][]const u8{ "default", "other", security_graph }) |g| std.debug.print("== {s}\n{s}\n", .{ g, try logOf(arena, data, g) });
    try testing.expectEqual(0, wrong);
}
