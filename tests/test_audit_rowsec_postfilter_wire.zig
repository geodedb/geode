// The transports' row post-filter, over the wire: the real server, QUIC and
// gRPC, a user with a denied label.
//
// - A post-filter that cannot read a node withholds every row. The client
//   gets that as an error (58000), never as an empty or shorter result, also
//   when the result is longer than one page: the filters run on the complete
//   result, before its first page is sent. The server is armed with a Debug
//   fault hook (`rls_filter.armTestFault`); the answer is the real one.
// - A write whose rows are withheld is stored: the error does not undo it.
// - In an explicit transaction that error fails the transaction, as any other
//   error does.
// - A column a RETURN names `nodeId` holds what the RETURN put there. The
//   post-filter took any number in it for a node id and dropped the row when
//   a hidden node has that id.
//
// CANARY: REQ=REQ-AUDIT-ROWSEC-POSTFILTER-WIRE; FEATURE="RLS Query Enforcement"; ASPECT=ErrorReachesClient; STATUS=TESTED; TEST=tests/test_audit_rowsec_postfilter_wire.zig; OWNER=security; UPDATED=2026-12-23

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const util = @import("proto_test_util.zig");

const A = testing.allocator;
const binary_path = @import("geode_test_bin").geode_exe;
const bob_pw = "Correct Horse Battery Staple Seven";
/// Rows a page holds, visible nodes, and the row count the filters fail over.
const page = 20;
const docs = 60;
const fail_over = 50;

const Client = union(enum) {
    quic: util.QuicProtoClient,
    grpc: util.GrpcProtoClient,

    fn connect(comptime tag: std.meta.Tag(Client), addr: []const u8, user: []const u8, password: []const u8) !Client {
        const T = if (tag == .quic) util.QuicProtoClient else util.GrpcProtoClient;
        var c = try T.connect(A, addr);
        errdefer c.deinit();
        var hello = try c.hello(A, user, password);
        defer hello.deinit(A);
        if (!hello.success) return error.HelloRefused;
        return @unionInit(Client, @tagName(tag), c);
    }
    fn deinit(self: *Client) void {
        switch (self.*) {
            inline else => |*c| c.deinit(),
        }
    }
    fn run(self: *Client, query: []const u8) !util.ExecResult {
        return switch (self.*) {
            inline else => |*c| c.executeAndCollect(A, query, util.emptyParams(), page),
        };
    }
    fn must(self: *Client, query: []const u8) !void {
        var r = try self.run(query);
        defer r.deinit(A);
        if (r.error_code) |c| {
            std.debug.print("`{s}`: {s} {?s}\n", .{ query, c, r.error_message });
            return error.QueryRefused;
        }
    }
    fn int(self: *Client, query: []const u8) !i64 {
        var r = try self.run(query);
        defer r.deinit(A);
        if (r.error_code != null or r.rows.len != 1) return error.NoAnswer;
        return r.rows[0][0].int;
    }
};

test "a post-filter that cannot read a node reaches the client as an error, and a RETURN's own nodeId keeps its rows, over QUIC and gRPC" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    // The hook is compiled into a Debug server only.
    if (comptime builtin.mode != .Debug) return error.SkipZigTest;
    const io = std.Io.Threaded.global_single_threaded.io();
    var arena = std.heap.ArenaAllocator.init(A);
    defer arena.deinit();
    const aa = arena.allocator();
    const data_dir = try std.fmt.allocPrint(aa, "/tmp/geode-rowsec-postfilter-{d}", .{try util.getRandomPort()});
    std.Io.Dir.cwd().deleteTree(io, data_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, data_dir);
    defer std.Io.Dir.cwd().deleteTree(io, data_dir) catch {};

    const quic_addr = try util.formatAddr(aa, try util.getRandomPort());
    const grpc_addr = try util.formatAddr(aa, try util.getRandomTcpPort());
    const env = try std.mem.concat(aa, []const u8, &.{ util.TestEnv.grpcPlaintext(), &.{std.fmt.comptimePrint("GEODE_TEST_POSTFILTER_FAIL_OVER={d}", .{fail_over})} });
    var server = try util.spawnServer(A, &.{ binary_path, "serve", "--listen", quic_addr, "--listen-grpc", grpc_addr, "--data-dir", data_dir }, env);
    defer server.deinit();
    util.waitForServerReady(A, quic_addr, 180_000) catch |err| {
        server.reportStartupFailure(err);
        return err;
    };

    var admin = try Client.connect(.quic, quic_addr, util.defaultUsername(), util.defaultPassword());
    defer admin.deinit();
    try admin.must("CREATE USER bob SET PASSWORD '" ++ bob_pw ++ "' ROLE readwrite");
    try admin.must("CREATE (:Hidden {s: 'h'})");
    for (0..docs) |i| try admin.must(try std.fmt.allocPrint(aa, "CREATE (:Doc {{i: {d}, w: 0}})", .{i}));
    const hidden = try admin.int("MATCH (h:Hidden) RETURN id(h) AS id");
    try admin.must("CALL geode.rls.add_deny_policy('default', 'Hidden', 'bob')");

    var failures: usize = 0;
    inline for ([_]std.meta.Tag(Client){ .quic, .grpc }) |tag| {
        var bob = try Client.connect(tag, if (tag == .quic) quic_addr else grpc_addr, "bob", bob_pw);
        defer bob.deinit();
        const name = @tagName(tag);

        // Short enough for the filters: whole, over several pages.
        const Case = struct { q: []const u8, rows: ?usize };
        for ([_]Case{
            .{ .q = "MATCH (d:Doc) WHERE d.i < 45 RETURN d", .rows = 45 },
            // Longer: the filter of whole nodes, then the filter of node ids.
            .{ .q = "MATCH (d:Doc) RETURN d", .rows = null },
            .{ .q = "CALL algo.degree.stream()", .rows = null },
            .{ .q = "MATCH (d:Doc) SET d.w = d.w + 1 RETURN d", .rows = null },
            // A RETURN's own `nodeId`: the number of a hidden node, others
            // that name none, and text.
            .{ .q = try std.fmt.allocPrint(aa, "RETURN {d} AS nodeId", .{hidden}), .rows = 1 },
            .{ .q = try std.fmt.allocPrint(aa, "CALL algo.degree.stream() YIELD degree RETURN {d} AS nodeId LIMIT 1", .{hidden}), .rows = 1 },
            .{ .q = "RETURN -1 AS nodeId", .rows = 1 },
            .{ .q = "RETURN 987654321 AS nodeId", .rows = 1 },
            .{ .q = "MATCH (d:Doc {i: 3}) RETURN 'text' AS nodeId", .rows = 1 },
        }) |case| {
            var r = try bob.run(case.q);
            defer r.deinit(A);
            const ok = if (case.rows) |n|
                r.error_code == null and r.rows.len == n
            else
                r.error_code != null and std.mem.eql(u8, r.error_code.?, "58000") and r.rows.len == 0;
            if (!ok) {
                failures += 1;
                std.debug.print("{s}: {s}: {d} row(s), error {?s} {?s}; want {?d} row(s)\n", .{ name, case.q, r.rows.len, r.error_code, r.error_message, case.rows });
            }
        }
        // In an explicit transaction it fails the transaction, as any other
        // statement that is answered with an error: what it wrote is undone,
        // and nothing runs until the client ends it.
        try bob.must("START TRANSACTION");
        try bob.must("CREATE (:Aborted)");
        inline for (.{ "MATCH (d:Doc) SET d.w = 100 RETURN d", "RETURN 1 AS n", "COMMIT" }, .{ "58000", null, null }) |q, code| {
            var r = try bob.run(q);
            defer r.deinit(A);
            const want: ?[]const u8 = code;
            if (r.error_code == null or (want != null and !std.mem.eql(u8, r.error_code.?, want.?))) {
                failures += 1;
                std.debug.print("{s}: in a transaction: {s}: error {?s} {?s}\n", .{ name, q, r.error_code, r.error_message });
            }
        }
        try bob.must("RETURN 1 AS n");
        if (try admin.int("MATCH (a:Aborted) RETURN count(a) AS n") != 0) {
            failures += 1;
            std.debug.print("{s}: a write of the failed transaction is stored\n", .{name});
        }
        // The write answered with an error is stored, once a transport.
        const want: i64 = if (tag == .quic) 1 else 2;
        const stored = try admin.int("MATCH (d:Doc) RETURN min(d.w) AS w");
        if (stored != want) {
            failures += 1;
            std.debug.print("{s}: the stored value is {d}, not {d}\n", .{ name, stored, want });
        }
    }
    try testing.expectEqual(@as(usize, 0), failures);
}
