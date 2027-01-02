// Random MATCH patterns whose property maps read variables: of the pattern,
// bound earlier or later, of a FOR, a WITH, a LET or the row around a subquery,
// on nodes, relationships, quantified hops and shortestPath, in reads and writes
// (SET, CREATE, MERGE, DELETE), over QUIC and gRPC. Each
// answer is compared with the one a small reference matcher gave
// (scripts/test/gen_pattern_map_corpus.py, a fixed seed; the first line of the
// corpus says how it was made). ISO/IEC 39075:2024 16.3 SR 21, 19.3.
//
// CANARY: REQ=REQ-AUDIT-PATTERN-MAP-CORPUS; FEATURE="PatternPropertyMaps"; ASPECT=RandomPatterns; STATUS=TESTED; TEST=tests/test_audit_pattern_map_corpus.zig; OWNER=engine; UPDATED=2026-12-24

const std = @import("std");
const testing = std.testing;
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");

const corpus = @embedFile("data/pattern_map_corpus.txt");

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The rows as the corpus writes them: cells joined by a comma, sorted, or `none`.
fn rendered(aa: std.mem.Allocator, r: util.ExecResult) ![]const u8 {
    if (r.rows.len == 0) return "none";
    const rows = try aa.alloc([]const u8, r.rows.len);
    for (r.rows, rows) |row, *out| {
        const cells = try aa.alloc([]const u8, row.len);
        for (row, cells) |cell, *text| text.* = switch (cell) {
            .null => "null",
            .int => |v| try std.fmt.allocPrint(aa, "{d}", .{v}),
            else => try std.fmt.allocPrint(aa, "<{s}>", .{@tagName(cell)}),
        };
        out.* = try std.mem.join(aa, ",", cells);
    }
    std.mem.sort([]const u8, rows, {}, lessThan);
    return std.mem.join(aa, "|", rows);
}

const Transport = enum { quic, grpc };
/// Plaintext gRPC is served in Debug only (SONNY-6782).
const transports: []const Transport = if (util.grpc_plaintext_served) &.{ .quic, .grpc } else &.{.quic};

/// The answers over `transport` that differ from the corpus.
fn wrongAnswers(transport: Transport) !usize {
    const allocator = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const port = try util.getRandomPort();
    const addr = try util.formatAddr(aa, port);
    var grpc_port = try util.getRandomTcpPort();
    while (grpc_port == port) grpc_port = try util.getRandomTcpPort();
    const grpc_addr = try util.formatAddr(aa, grpc_port);
    const data_dir = try std.fmt.allocPrint(aa, "/tmp/geode-pattern-map-corpus-{d}", .{port});
    const log_path = try std.fmt.allocPrint(aa, "{s}.server.log", .{data_dir});
    try std.Io.Dir.cwd().createDirPath(io(), data_dir);
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    defer std.Io.Dir.cwd().deleteFile(io(), log_path) catch {};
    const cmd = try std.fmt.allocPrint(aa, "exec '{s}' serve --listen {s} --listen-grpc {s} --data-dir '{s}' 2>>'{s}'", .{ geode_test_bin.geode_exe, addr, grpc_addr, data_dir, log_path });
    var server = try util.spawnServer(allocator, &.{ "/bin/sh", "-c", cmd, "--data-dir" }, util.TestEnv.grpcPlaintext());
    defer server.deinit();
    try util.waitForServerReady(allocator, addr, 30000);
    var client = try util.QuicProtoClient.connect(allocator, addr);
    defer client.deinit();
    client.watchServerLiveness(server.child.id orelse return error.NoServerPid);
    var hello = try client.hello(allocator, util.defaultUsername(), util.defaultPassword());
    defer hello.deinit(allocator);
    try testing.expect(hello.success);
    var session_id: []const u8 = "";
    if (transport == .grpc) {
        var c = try util.GrpcProtoClient.connect(allocator, grpc_addr);
        defer c.deinit();
        var h = try c.hello(allocator, util.defaultUsername(), util.defaultPassword());
        defer h.deinit(allocator);
        try testing.expect(h.success);
        session_id = try aa.dupe(u8, c.session_id);
    }

    var compared: usize = 0;
    var failed: usize = 0;
    var lines = std.mem.splitScalar(u8, corpus, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "q\t")) continue;
        const query = line[2..];
        var params = util.emptyParams();
        if (std.mem.indexOf(u8, query, "$p") != null) try params.append(allocator, try util.makeIntParam(allocator, "p", 2));
        var r = switch (transport) {
            .quic => try client.executeAndCollect(allocator, query, params, 1000),
            .grpc => r: {
                var c = try util.GrpcProtoClient.connect(allocator, grpc_addr);
                defer c.deinit();
                c.session_id = try allocator.dupe(u8, session_id);
                break :r try c.executeAndCollect(allocator, query, params, 1000);
            },
        };
        defer r.deinit(allocator);
        const got = if (r.error_code) |code| code else try rendered(aa, r);
        const next = lines.peek() orelse "";
        const want: ?[]const u8 = if (std.mem.startsWith(u8, next, "=\t")) next[2..] else null;
        if (want != null) compared += 1;
        if (if (want) |w| std.mem.eql(u8, w, got) else r.error_code == null) continue;
        failed += 1;
        if (failed <= 40) std.debug.print("  [{s}] {s}\n    want {s}\n    got  {s}\n", .{ @tagName(transport), query, want orelse "no error", got });
    }
    if (failed != 0) std.debug.print("  {d} of {d} answers are wrong\n", .{ failed, compared });
    try testing.expect(compared > 1000);
    return failed;
}

test "random patterns give the rows a reference matcher gives, over QUIC and gRPC" {
    var failed: usize = 0;
    for (transports) |t| failed += try wrongAnswers(t);
    try testing.expectEqual(@as(usize, 0), failed);
}
