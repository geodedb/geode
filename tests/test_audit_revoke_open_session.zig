// Audit 2026-12-22, SEC-WC: a REVOKE counts at once in a session that is open.
//
// CREATE USER stores the role `user`, which reads every graph it may bind; a
// READ grant is what lets it bind one. The bind was checked once, so a
// session on the graph went on reading after the REVOKE until it was closed
// (70 s measured, on 0.8.27 too), while a new session was refused at once.
// The open session asks first here: a new login must not be what makes the
// REVOKE count.
//
// CANARY: REQ=REQ-AUDIT-SECWC-REVOKE-OPEN-SESSION; FEATURE="PerGraphGrants"; ASPECT=OpenSessionRevoke; STATUS=IMPL; TEST=tests/test_audit_revoke_open_session.zig; OWNER=security; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const util = @import("proto_test_util.zig");
const test_scratch = @import("test_scratch.zig");
const srv = @import("audit_auth_server.zig");
const pw = srv.pw;

const read = "MATCH (n) RETURN n.x AS x";
const Case = struct { name: []const u8, hello: []const u8 = "", before: []const []const u8, after: []const u8, action: []const u8 = "READ", on_gc: bool = true };
const cases = [_]Case{
    .{ .name = "USE and MATCH in one request", .before = &.{"USE GRAPH gc; " ++ read}, .after = "USE GRAPH gc; " ++ read },
    .{ .name = "USE, then MATCH", .before = &.{ "USE GRAPH gc", read }, .after = read },
    .{ .name = "another statement than before", .before = &.{ "USE GRAPH gc", read }, .after = "MATCH (m:Doc) RETURN count(m) AS c" },
    .{ .name = "bound at HELLO", .hello = "gc", .before = &.{read}, .after = read },
    .{ .name = "never used", .before = &.{"RETURN 1 AS x"}, .after = "USE GRAPH gc; " ++ read, .on_gc = false },
    .{ .name = "write", .before = &.{ "USE GRAPH gc", "CREATE (n:Made {x: 2})" }, .after = "CREATE (n:Made {x: 3})", .action = "WRITE" },
};

fn code(c: anytype, q: []const u8, buf: *[24]u8) []const u8 {
    var r = c.executeAndCollect(testing.allocator, q, util.emptyParams(), 100) catch |err| return @errorName(err);
    defer r.deinit(testing.allocator);
    return if (r.error_code) |e| std.fmt.bufPrint(buf, "{s}", .{e}) catch "long" else std.fmt.bufPrint(buf, "it ran, {d} row(s)", .{r.rows.len}) catch "it ran";
}

fn run(comptime Client: type, transport: []const u8, addr: []const u8, s: *srv.Server, t: std.mem.Allocator) !usize {
    const a = testing.allocator;
    var wrong: usize = 0;
    for (cases) |k| {
        try s.admin(&.{ "GRANT READ ON GRAPH gc TO keeper", "GRANT WRITE ON GRAPH gc TO keeper" });
        var c = try Client.connect(a, addr);
        defer c.deinit();
        var h = try c.helloWithGraph(a, "keeper", pw, k.hello);
        defer h.deinit(a);
        if (!h.success) return error.HelloRefused;
        var buf: [24]u8 = undefined;
        for (k.before) |q| {
            const got = code(&c, q, &buf);
            if (std.mem.startsWith(u8, got, "it ran")) continue;
            std.debug.print("{s}, {s}, before the REVOKE: {s}: {s}\n", .{ transport, k.name, q, got });
            return error.NotRunBefore;
        }
        try s.admin(&.{try std.fmt.allocPrint(t, "REVOKE {s} ON GRAPH gc FROM keeper", .{k.action})});
        var b2: [24]u8 = undefined;
        var b3: [24]u8 = undefined;
        const open = code(&c, k.after, &buf);
        // In one request: after a refused USE GRAPH the session is on `default`.
        const program = if (std.mem.startsWith(u8, k.after, "USE")) k.after else try std.mem.concat(t, u8, &.{ "USE GRAPH gc; ", k.after });
        const new = (try s.run("keeper", pw, &.{program})) orelse "it ran";
        const again = code(&c, k.after, &b2);
        std.debug.print("{s}, {s}: open session: {s}; new session: {s}; open session again: {s}; USE GRAPH: {s}\n", .{ transport, k.name, open, new, again, code(&c, "USE GRAPH gc", &b3) });
        for ([_][]const u8{ open, new, again }) |got| if (!std.mem.eql(u8, got, "42501")) {
            wrong += 1;
        };
        // Statements this session never sent, on other paths.
        if (k.on_gc and std.mem.eql(u8, k.action, "READ")) for ([_][]const u8{
            "MATCH (fresh:Doc) RETURN fresh.x AS fresh",
            "MATCH (c1:Doc) RETURN count(c1) AS total",
            "MATCH (p1:Doc {x: 1}) RETURN p1.x AS point",
            "MATCH (s1) RETURN s1.x AS sorted ORDER BY sorted LIMIT 5",
            "USE GRAPH gc; MATCH (u1:Doc) RETURN u1.x AS again",
        }) |q| {
            const got = code(&c, q, &b2);
            if (std.mem.eql(u8, got, "42501")) continue;
            std.debug.print("{s}, {s}, open session: {s}: {s}\n", .{ transport, k.name, q, got });
            wrong += 1;
        };
    }
    return wrong;
}

test "SEC-WC: a REVOKE counts at once in an open session" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = arena.allocator();
    var scratch = try test_scratch.ScratchDir.create("audit-revoke-open");
    defer scratch.remove();
    const data = try std.fmt.allocPrint(t, "{s}/data", .{scratch.path()});
    const grpc = try util.formatAddr(t, try util.getRandomPort());
    var s = try srv.Server.startWith(t, data, &.{ "--listen-grpc", grpc }, util.TestEnv.grpcPlaintext());
    defer s.stop();
    try s.admin(&.{ "CREATE USER keeper SET PASSWORD '" ++ pw ++ "'", "CREATE GRAPH gc", "USE GRAPH gc; CREATE (n:Doc {x: 1})" });
    const wrong = try run(util.QuicProtoClient, "QUIC", s.quic, &s, t) + try run(util.GrpcProtoClient, "gRPC", grpc, &s, t);
    try testing.expectEqual(@as(usize, 0), wrong);
}
