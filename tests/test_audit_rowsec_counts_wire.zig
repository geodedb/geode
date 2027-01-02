// Audit 2026-12-22: numbers and names that told a user of rows a policy hides
// from them, over the wire (the real server, QUIC and gRPC).
//
// - EXPLAIN gave the size of a hidden label, PROFILE the node and edge counts
//   of the whole store. Under a label deny or a row policy both must answer
//   the same whether the hidden rows are there or not.
// - SHOW TABLES listed a label that is denied to the user.
// - geode.storage.stats and .integrity gave everyone the engine's counters:
//   Admin only.
// - A DELETE refused for an edge to a hidden node (documented) names no node.
//
// CANARY: REQ=REQ-AUDIT-ROWSEC-COUNTS; FEATURE="RLS Query Enforcement"; ASPECT=NoHiddenNumbers; STATUS=TESTED; TEST=tests/test_audit_rowsec_counts_wire.zig; OWNER=security; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const util = @import("proto_test_util.zig");

const A = testing.allocator;
const binary_path = @import("geode_test_bin").geode_exe;
const bob_pw = "Correct Horse Battery Staple Seven";
const hidden = 7;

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
            inline else => |*c| c.executeAndCollect(A, query, util.emptyParams(), 100),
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

    /// The plan or profile the server answers `query` with, as JSON, without
    /// the times and the server's commit counter.
    fn plan(self: *Client, aa: std.mem.Allocator, query: []const u8) ![]const u8 {
        const json = switch (self.*) {
            .quic => |*c| blk: {
                try c.writeMessage(.{ .execute = .{ .session_id = c.session_id, .query = query, .params = util.emptyParams() } });
                var packet = try c.readPacketWait(A, .{ .while_server_alive_ms = 5000 });
                defer packet.deinit(A);
                const msg = packet.quic orelse return error.NoMessage;
                if (msg != .execute) return error.OtherMessage;
                break :blk try payloadJson(aa, msg.execute.payload);
            },
            .grpc => |*c| blk: {
                var adapter = geode.grpc_query_transport.StreamingQueryAdapter{ .stream = c.stream, .stream_ids = &c.stream_ids };
                var transport = adapter.asTransport();
                try transport.beginQueryFn(&transport, A, .{ .session_id = c.session_id, .query_text = query, .format = "json", .params = util.emptyParams() });
                var event = (try transport.nextEventFn(&transport, A, 5)) orelse return error.NoMessage;
                if (event != .execute) return error.OtherMessage;
                defer event.execute.deinit(A);
                break :blk try payloadJson(aa, event.execute.payload);
            },
        };
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < json.len) {
            try out.append(aa, json[i]);
            i += 1;
            if (!std.mem.endsWith(u8, out.items, "_ns\":") and !std.mem.endsWith(u8, out.items, "\"committed_txns\":")) continue;
            while (i < json.len and std.ascii.isDigit(json[i])) i += 1;
        }
        return out.items;
    }

    fn payloadJson(aa: std.mem.Allocator, payload: anytype) ![]const u8 {
        return switch (payload orelse return error.NoPayload) {
            .explain => |e| try geode.explain_payload.explainPayloadToJson(aa, e),
            .profile => |p| try geode.profile_payload.profilePayloadToJson(aa, p),
            else => |p| {
                std.debug.print("answered with {s}\n", .{@tagName(p)});
                return error.OtherPayload;
            },
        };
    }
};

const plans = [_][]const u8{
    "EXPLAIN MATCH (d:Hidden) RETURN d.i AS i",
    "EXPLAIN MATCH (d:Doc) RETURN d.i AS i",
    "EXPLAIN MATCH (d) RETURN d",
    "EXPLAIN MATCH (d:Doc)-[r:E]->(x:Hidden) RETURN d.i AS i",
    "EXPLAIN MATCH (d:Doc) OPTIONAL MATCH (d)-[r:E]->(x:Hidden) RETURN d.i AS i",
    "EXPLAIN MATCH (d:Hidden) RETURN count(d) AS n",
    "PROFILE MATCH (d:Hidden) RETURN d.i AS i",
    "PROFILE MATCH (d:Doc) RETURN d.i AS i",
    "PROFILE MATCH (d:Hidden) RETURN count(d) AS n",
    "PROFILE MATCH (d:Doc {i: 1}) RETURN d.i AS i",
    "PROFILE RETURN 1 AS n",
};

fn hide(admin: *Client) !void {
    for (0..hidden) |i| {
        var buf: [160]u8 = undefined;
        try admin.must(try std.fmt.bufPrint(&buf, "CREATE (:Hidden {{i: {d}, owner: 'alice'}})", .{i}));
    }
    try admin.must("MATCH (d:Doc {i: 0}), (h:Hidden {i: 0}) CREATE (d)-[:E]->(h)");
}

test "a user under row security is told nothing of the rows it hides, over QUIC and gRPC" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.Io.Threaded.global_single_threaded.io();
    var arena = std.heap.ArenaAllocator.init(A);
    defer arena.deinit();
    const aa = arena.allocator();
    const data_dir = try std.fmt.allocPrint(aa, "/tmp/geode-rowsec-counts-{d}", .{try util.getRandomPort()});
    std.Io.Dir.cwd().deleteTree(io, data_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, data_dir);
    defer std.Io.Dir.cwd().deleteTree(io, data_dir) catch {};
    const quic_addr = try util.formatAddr(aa, try util.getRandomPort());
    const grpc_addr = try util.formatAddr(aa, try util.getRandomTcpPort());
    var server = try util.spawnServer(A, &.{ binary_path, "serve", "--listen", quic_addr, "--listen-grpc", grpc_addr, "--data-dir", data_dir }, util.TestEnv.grpcPlaintext());
    defer server.deinit();
    util.waitForServerReady(A, quic_addr, 180_000) catch |err| {
        server.reportStartupFailure(err);
        return err;
    };

    var admin = try Client.connect(.quic, quic_addr, util.defaultUsername(), util.defaultPassword());
    defer admin.deinit();
    try admin.must("CREATE USER bob SET PASSWORD '" ++ bob_pw ++ "' ROLE readwrite");
    for (0..3) |i| try admin.must(try std.fmt.allocPrint(aa, "CREATE (:Doc {{i: {d}, owner: 'bob'}})", .{i}));

    var failures: usize = 0;
    for ([_][]const u8{ "label deny", "row policy" }, 0..) |rule, r| {
        try hide(&admin);
        if (r == 0) {
            try admin.must("CALL geode.rls.add_deny_policy('default', 'Hidden', 'bob')");
        } else {
            try admin.must("CREATE POLICY own_rows ON GRAPH default FOR READ USING (owner = current_user())");
        }
        inline for ([_]std.meta.Tag(Client){ .quic, .grpc }) |tag| {
            const addr = if (tag == .quic) quic_addr else grpc_addr;
            const name = @tagName(tag);
            var bob = try Client.connect(tag, addr, "bob", bob_pw);
            defer bob.deinit();
            var boss = try Client.connect(tag, addr, util.defaultUsername(), util.defaultPassword());
            defer boss.deinit();

            var there: [plans.len][]const u8 = undefined;
            for (plans, &there) |q, *t| t.* = try bob.plan(aa, q);
            // The Admin's PROFILE still counts the store.
            const whole = try boss.plan(aa, "PROFILE RETURN 1 AS n");
            if (std.mem.indexOf(u8, whole, std.fmt.comptimePrint("\"graph_store_nodes\":{d},", .{hidden + 3})) == null) {
                failures += 1;
                std.debug.print("{s}, {s}: the Admin's PROFILE: {s}\n", .{ rule, name, whole });
            }

            // Refused for an edge to a hidden node: documented, and names none.
            {
                var d = try bob.run("MATCH (d:Doc {i: 0}) DELETE d");
                defer d.deinit(A);
                const msg = d.error_message orelse "";
                if (d.error_code == null or !std.mem.eql(u8, d.error_code.?, "G1001") or std.mem.indexOfAny(u8, msg, "0123456789") != null or std.mem.indexOf(u8, msg, "Hidden") != null) {
                    failures += 1;
                    std.debug.print("{s}, {s}: DELETE: {?s} {s}\n", .{ rule, name, d.error_code, msg });
                }
            }
            // SHOW TABLES lists the labels db.labels() does.
            if (r == 0) {
                for ([_]struct { c: *Client, q: []const u8, listed: bool }{
                    .{ .c = &bob, .q = "SHOW TABLES", .listed = false },
                    .{ .c = &bob, .q = "CALL db.labels()", .listed = false },
                    .{ .c = &boss, .q = "SHOW TABLES", .listed = true },
                }) |case| {
                    var t = try case.c.run(case.q);
                    defer t.deinit(A);
                    var doc = false;
                    var hid = false;
                    for (t.rows) |row| {
                        doc = doc or std.mem.eql(u8, row[0].string, "Doc");
                        hid = hid or std.mem.eql(u8, row[0].string, "Hidden");
                    }
                    if (t.error_code != null or !doc or hid != case.listed) {
                        failures += 1;
                        std.debug.print("{s}, {s}: {s}: {?s}, Doc {}, Hidden {}\n", .{ rule, name, case.q, t.error_code, doc, hid });
                    }
                }
            }
            for ([_][]const u8{ "CALL geode.storage.stats()", "CALL geode.storage.stats('default')", "CALL geode.storage.stats() YIELD node_count RETURN node_count", "CALL geode.storage.integrity()", "CALL geode.storage.integrity('default')" }) |q| {
                var b = try bob.run(q);
                defer b.deinit(A);
                var a = try boss.run(q);
                defer a.deinit(A);
                if (b.error_code == null or !std.mem.eql(u8, b.error_code.?, "42501") or b.rows.len != 0 or a.error_code != null or a.rows.len != 1) {
                    failures += 1;
                    std.debug.print("{s}, {s}: {s}: bob {?s} {d} row(s), Admin {?s} {d} row(s)\n", .{ rule, name, q, b.error_code, b.rows.len, a.error_code, a.rows.len });
                }
            }

            // The same questions with the hidden rows gone.
            try admin.must("MATCH (h:Hidden) DETACH DELETE h");
            for (plans, there) |q, t| {
                const gone = try bob.plan(aa, q);
                if (!std.mem.eql(u8, t, gone)) {
                    failures += 1;
                    std.debug.print("{s}, {s}: {s}:\n  there {s}\n  gone  {s}\n", .{ rule, name, q, t, gone });
                }
            }
            try hide(&admin);
        }
        try admin.must("MATCH (h:Hidden) DETACH DELETE h");
        if (r == 0) try admin.must("CALL geode.rls.remove_deny_policy('default', 'Hidden', 'bob')");
    }
    try testing.expectEqual(@as(usize, 0), failures);
}
