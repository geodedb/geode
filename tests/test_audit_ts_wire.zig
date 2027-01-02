//! Audit round 1 review items for time-series, over QUIC against a spawned
//! server.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const util = @import("proto_test_util.zig");
const geode = @import("geode");
const geode_test_bin = @import("geode_test_bin");

const Client = struct {
    c: util.QuicProtoClient,

    fn connect(server: *util.ServerHandle) !Client {
        var c = try util.QuicProtoClient.connect(testing.allocator, server.getAddr());
        errdefer c.deinit();
        var h = try c.hello(testing.allocator, util.DefaultAuth.username, util.DefaultAuth.password);
        defer h.deinit(testing.allocator);
        try testing.expect(h.success);
        return .{ .c = c };
    }

    fn run(self: *Client, q: []const u8) !util.ExecResult {
        return self.c.executeAndCollectWithTimeout(testing.allocator, q, util.emptyParams(), 100, 30);
    }

    fn expectRuns(self: *Client, q: []const u8) !void {
        var r = try self.run(q);
        defer r.deinit(testing.allocator);
        if (r.error_code) |code| {
            std.debug.print("{s}: {s} {s}\n", .{ q, code, r.error_message orelse "" });
            return error.QueryFailed;
        }
    }

    fn expectError(self: *Client, q: []const u8, want: []const u8) !void {
        var r = try self.run(q);
        defer r.deinit(testing.allocator);
        const got = r.error_code orelse {
            std.debug.print("{s}: ran; expected {s}\n", .{ q, want });
            return error.ExpectedRefusal;
        };
        if (!std.mem.eql(u8, got, want)) std.debug.print("{s}: {s} {s}\n", .{ q, got, r.error_message orelse "" });
        try testing.expectEqualStrings(want, got);
    }
};

test "C1: DTW inputs with no finite warping path are refused and the server survives" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var server = try util.spawnServerRandom(testing.allocator, util.TestEnv.standard());
    defer server.deinit();
    var a = try Client.connect(&server);
    defer a.c.deinit();

    const refused = [_][]const u8{
        "RETURN timeseries.dtw([1,2,3,4,5],[1],1) AS d",
        "RETURN timeseries.dtw([1e200,1e200],[0,0],0) AS d",
        "RETURN timeseries.dtw_derivative([0,1,2,3,4,5,6],[0,1],1) AS d",
        "RETURN timeseries.dtw_derivative([0,1e200,0],[0,0,0],0) AS d",
        "RETURN timeseries.dtw_open_end([1e200,1e200],[0,0]) AS d",
        "RETURN timeseries.dtw_shape([1e200,1e200],[0,0],1) AS d",
    };
    for (refused) |q| {
        try a.expectError(q, "22023");
        try a.expectRuns("RETURN 1 AS alive");
    }
    try a.expectRuns("RETURN timeseries.dtw([1,2,3,4,5],[1],4) AS d");
    try a.expectRuns("RETURN timeseries.dtw([1,2,3],[1,2,3],0) AS d");
    try a.expectRuns("RETURN timeseries.dtw_derivative([0,1,2,3,4,5,6],[0,1],5) AS d");
    try a.expectRuns("RETURN timeseries.dtw_shape([1,2,3],[1,2,3],2) AS d");
}

// SR-1: a series belongs to a tenant, a graph, a device and a metric.

/// A server on its own data directory, so that it can be stopped and started.
const Server = struct {
    handle: util.ServerHandle,
    addr: []const u8,
    dir_buf: [64]u8 = undefined,
    dir_len: usize = 0,

    fn start(data_dir: []const u8, env: []const []const u8) !Server {
        const addr = try util.formatAddr(testing.allocator, try util.getRandomPort());
        errdefer testing.allocator.free(addr);
        var handle = try util.spawnServer(testing.allocator, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir }, env);
        errdefer handle.deinit();
        try util.waitForServerReady(testing.allocator, addr, 30000);
        return .{ .handle = handle, .addr = addr };
    }

    fn stop(self: *Server) void {
        _ = self.handle.stopGracefully(30_000);
        testing.allocator.free(self.addr);
    }

    fn session(self: *Server, user: []const u8, password: []const u8, graph: ?[]const u8, tenant: ?[]const u8) !Client {
        var c = try util.QuicProtoClient.connect(testing.allocator, self.addr);
        errdefer c.deinit();
        c.watchServerLiveness(self.handle.child.id.?);
        var h = try c.helloWith(testing.allocator, user, password, graph, tenant);
        defer h.deinit(testing.allocator);
        if (!h.success) {
            std.debug.print("HELLO refused: {s}\n", .{h.error_message});
            return error.HelloRefused;
        }
        return .{ .c = c };
    }

    fn admin(self: *Server, graph: ?[]const u8, tenant: ?[]const u8) !Client {
        return self.session(util.DefaultAuth.username, util.DefaultAuth.password, graph, tenant);
    }
};

fn tmpDataDir(tmp: *std.testing.TmpDir, buf: []u8) ![]const u8 {
    return std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
}

/// The integer rows of `q` as `a|b;c|d`, NULL as `null`.
fn expectRows(c: *Client, q: []const u8, want: []const u8) !void {
    var r = try c.run(q);
    defer r.deinit(testing.allocator);
    if (r.error_code) |code| {
        std.debug.print("{s}: {s} {s}\n", .{ q, code, r.error_message orelse "" });
        return error.QueryFailed;
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    for (r.rows, 0..) |row, i| {
        if (i > 0) try out.append(testing.allocator, ';');
        for (row, 0..) |cell, j| {
            if (j > 0) try out.append(testing.allocator, '|');
            switch (cell) {
                .int => |v| try out.print(testing.allocator, "{d}", .{v}),
                .null => try out.appendSlice(testing.allocator, "null"),
                else => try out.appendSlice(testing.allocator, "?"),
            }
        }
    }
    if (!std.mem.eql(u8, out.items, want)) std.debug.print("{s}: expected '{s}', got '{s}'\n", .{ q, want, out.items });
    try testing.expectEqualStrings(want, out.items);
}

const range_q = "CALL geode.ts.range(1, 'revenue', 0, 1000)";
const last_q = "CALL geode.ts.last(1, 'revenue')";
const value_q = "RETURN timeseries.value(1, 'revenue', 100) AS v";

test "SR-1: strict tenancy, a tenant reads and writes only its own series" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [64]u8 = undefined;
    const dir = try tmpDataDir(&tmp, &buf);
    const env = [_][]const u8{"GEODE_STRICT_TENANCY=1"};
    var server = try Server.start(dir, &env);
    var running = true;
    defer if (running) server.stop();

    {
        var root = try server.admin(null, null);
        defer root.c.deinit();
        try root.expectRuns("CALL geode.tenant.grant('geode', '*')");
    }
    {
        var root = try server.admin(null, null);
        defer root.c.deinit();
        try root.expectRuns("CALL geode.tenant.create('alpha')");
        try root.expectRuns("CALL geode.tenant.create('beta')");
        // No scope: refused.
        try root.expectError(range_q, "42501");
        try root.expectError(value_q, "42501");
        try root.expectError("CALL geode.ts.insert(1, 'revenue', 100, 5)", "42501");
    }
    {
        var alpha = try server.admin(null, "alpha");
        defer alpha.c.deinit();
        try alpha.expectRuns("CALL geode.ts.insert(1, 'revenue', 100, 900)");
        var beta = try server.admin(null, "beta");
        defer beta.c.deinit();
        try expectRows(&beta, range_q, "");
        try expectRows(&beta, last_q, "");
        try expectRows(&beta, value_q, "null");
        try beta.expectRuns("CALL geode.ts.insert_many(1, 'revenue', [[100, -1], [200, -2]])");
        try expectRows(&beta, range_q, "100|-1;200|-2");
        try expectRows(&alpha, range_q, "100|900");
        try expectRows(&alpha, last_q, "100|900");
        try expectRows(&alpha, value_q, "900");
    }

    server.stop();
    running = false;
    server = try Server.start(dir, &env);
    running = true;
    {
        var alpha = try server.admin(null, "alpha");
        defer alpha.c.deinit();
        try expectRows(&alpha, range_q, "100|900");
    }
    // A recreated tenant of the same name does not see the dropped one's series.
    {
        var root = try server.admin(null, null);
        defer root.c.deinit();
        try root.expectRuns("CALL geode.tenant.drop('alpha', true)");
        try root.expectRuns("CALL geode.tenant.create('alpha')");
    }
    var alpha = try server.admin(null, "alpha");
    defer alpha.c.deinit();
    try expectRows(&alpha, range_q, "");
    try expectRows(&alpha, value_q, "null");
    var beta = try server.admin(null, "beta");
    defer beta.c.deinit();
    try expectRows(&beta, range_q, "100|-1;200|-2");
}

test "SR-1: a series belongs to its graph, and needs access to that graph" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [64]u8 = undefined;
    var server = try Server.start(try tmpDataDir(&tmp, &buf), &.{});
    defer server.stop();

    var root = try server.admin(null, null);
    defer root.c.deinit();
    try root.expectRuns("CREATE GRAPH g_a");
    try root.expectRuns("CREATE USER tsro SET PASSWORD 'Tsro Reader Passphrase 1' ROLE readonly");
    try root.expectRuns("CALL geode.ts.insert(1, 'revenue', 100, 7)");
    {
        var a = try server.admin("g_a", null);
        defer a.c.deinit();
        try expectRows(&a, range_q, "");
        try a.expectRuns("CALL geode.ts.insert(1, 'revenue', 100, 900)");
        try expectRows(&a, range_q, "100|900");
        try expectRows(&a, value_q, "900");
    }
    try expectRows(&root, range_q, "100|7");
    try expectRows(&root, value_q, "7");

    var ro = try server.session("tsro", "Tsro Reader Passphrase 1", null, null);
    defer ro.c.deinit();
    try expectRows(&ro, range_q, "100|7");
    try expectRows(&ro, value_q, "7");
    try ro.expectError("CALL geode.ts.insert(1, 'revenue', 101, 1)", "42501");

    try root.expectRuns("DROP GRAPH g_a");
    try root.expectRuns("CREATE GRAPH g_a");
    var again = try server.admin("g_a", null);
    defer again.c.deinit();
    try expectRows(&again, range_q, "");
    try expectRows(&again, value_q, "null");
}

test "SR-1: series written before scopes belong to the default tenant and graph" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [64]u8 = undefined;
    const dir = try tmpDataDir(&tmp, &buf);
    {
        // What an older server did: the points under the library's id of
        // (device, metric).
        var store = try geode.timeseries.Store.initWithConfig(testing.allocator, .{ .data_dir = dir });
        defer store.deinit();
        var library: geode.timeseries.lib.store.Store = undefined;
        const id = library.hashKey(.{ .device_id = 1, .metric = "revenue" });
        try store.engine.?.appendPoints(id, &.{.{ .ts = 100, .value = 42 }});
        try store.flush();
    }
    var server = try Server.start(dir, &.{});
    defer server.stop();
    var root = try server.admin(null, null);
    defer root.c.deinit();
    try expectRows(&root, range_q, "100|42");
    try expectRows(&root, value_q, "42");
}

fn serverLogHas(server: *Server, needle: []const u8) !bool {
    const path = server.handle.log_path_buf[0..server.handle.log_path_len];
    const log = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(16 << 20));
    defer testing.allocator.free(log);
    return std.mem.indexOf(u8, log, needle) != null;
}

test "assign: a strict server reports old series, and an administrator assigns them" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [64]u8 = undefined;
    const dir = try tmpDataDir(&tmp, &buf);
    {
        var server = try Server.start(dir, &.{});
        defer server.stop();
        // Before there is a second tenant, which turns strict tenancy on.
        var first = try server.admin(null, null);
        defer first.c.deinit();
        try first.expectRuns("CALL geode.ts.insert_many(1, 'revenue', [[100, 7], [200, 8]])");
        var root = try server.admin(null, null);
        defer root.c.deinit();
        try root.expectRuns("CALL geode.tenant.grant('geode', '*')");
        var again = try server.admin(null, null);
        defer again.c.deinit();
        try again.expectRuns("CALL geode.tenant.create('alpha')");
        try again.expectRuns("CREATE USER tsrw SET PASSWORD 'Tsrw Writer Passphrase 1' ROLE readwrite");
    }
    var server = try Server.start(dir, &.{"GEODE_STRICT_TENANCY=1"});
    defer server.stop();
    try testing.expect(try serverLogHas(&server, "timeseries.series_without_tenant"));

    const assign_q = "CALL geode.ts.assign(1, 'revenue', 'alpha', 'default')";
    var alpha = try server.admin(null, "alpha");
    defer alpha.c.deinit();
    try expectRows(&alpha, range_q, "");
    var rw = try server.session("tsrw", "Tsrw Writer Passphrase 1", null, null);
    defer rw.c.deinit();
    try rw.expectError(assign_q, "42501");

    var root = try server.admin(null, null);
    defer root.c.deinit();
    try root.expectError("CALL geode.ts.assign(1, 'revenue', 'nobody', 'default')", "22023");
    try root.expectError("CALL geode.ts.assign(1, 'revenue', 'alpha', 'nograph')", "22023");
    try root.expectError("CALL geode.ts.assign(1, 'revenue', 'default', 'default')", "22023");
    try expectRows(&root, assign_q, "2");
    try expectRows(&root, assign_q, "0");
    try expectRows(&alpha, range_q, "100|7;200|8");
}

test "assign: an internal graph is not a target" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [64]u8 = undefined;
    var server = try Server.start(try tmpDataDir(&tmp, &buf), &.{});
    defer server.stop();
    var root = try server.admin(null, null);
    defer root.c.deinit();
    try root.expectRuns("CALL geode.ts.insert(1, 'x', 1, 1)");
    try root.expectError("CALL geode.ts.assign(1, 'x', 'default', '__geode_security')", "22023");
}

test "assign: the audit log records copies and refusals, with a long name shortened" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [64]u8 = undefined;
    const dir = try tmpDataDir(&tmp, &buf);
    {
        var server = try Server.start(dir, &.{"GEODE_AUDIT_ENABLED=1"});
        defer server.stop();
        var root = try server.admin(null, null);
        defer root.c.deinit();
        try root.expectRuns("CALL geode.ts.insert_many(1, 'revenue', [[100, 7], [200, 8]])");
        try root.expectRuns("CALL geode.tenant.create('alpha')");
        var again = try server.admin(null, null);
        defer again.c.deinit();
        try again.expectRuns("CREATE USER tsrw SET PASSWORD 'Tsrw Writer Passphrase 1' ROLE readwrite");
        var granter = try server.admin(null, null);
        defer granter.c.deinit();
        try granter.expectRuns("CALL geode.tenant.grant('tsrw', 'alpha')");
        var rw = try server.session("tsrw", "Tsrw Writer Passphrase 1", null, "alpha");
        defer rw.c.deinit();
        try rw.expectError("CALL geode.ts.assign(7, 'revenue', 'alpha', 'default')", "42501");
        try again.expectError("CALL geode.ts.assign(8, 'revenue', 'nobody', 'default')", "22023");
        try expectRows(&again, "CALL geode.ts.assign(1, 'revenue', 'alpha', 'default')", "2");
        try expectRows(&again, "CALL geode.ts.assign(1, '" ++ "m" ** 600 ++ "', 'alpha', 'default')", "0");
        try expectRows(&again, "CALL geode.ts.assign(1, 'x\" tenant=beta\n points=999', 'alpha', 'default')", "0");
    }
    var path: [96]u8 = undefined;
    const log = try std.Io.Dir.cwd().readFileAlloc(testing.io, try std.fmt.bufPrint(&path, "{s}/audit.jsonl", .{dir}), testing.allocator, .limited(16 << 20));
    defer testing.allocator.free(log);
    var lines = std.mem.splitScalar(u8, log, '\n');
    var found: [5]bool = @splat(false);
    const wanted = [5][]const []const u8{
        &.{ "device_id=7", "Unauthorized", "tenant=\\\"alpha\\\"" },
        &.{ "device_id=8", "InvalidArgs", "tenant=\\\"nobody\\\"", "graph=\\\"default\\\"" },
        &.{ "device_id=1 metric=\\\"revenue\\\"", "source=default/default", "tenant=\\\"alpha\\\"", "points=2" },
        &.{ "device_id=1 metric=\\\"mmmm", "metric_bytes=600", "tenant=\\\"alpha\\\"", "points=0" },
        // The name is quoted, and its quote and newline are escaped.
        &.{"metric=\\\"x\\\\\\\" tenant=beta\\\\n points=999\\\" metric_bytes="},
    };
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"geode.ts.assign\"") == null) continue;
        for (wanted, &found) |parts, *hit| {
            for (parts) |part| {
                if (std.mem.indexOf(u8, line, part) == null) break;
            } else hit.* = true;
        }
    }
    try testing.expectEqualSlices(bool, &@as([5]bool, @splat(true)), &found);
}

test "assign: the warning is logged when the first tenant turns strict tenancy on" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [64]u8 = undefined;
    var server = try Server.start(try tmpDataDir(&tmp, &buf), &.{});
    defer server.stop();
    var root = try server.admin(null, null);
    defer root.c.deinit();
    try root.expectRuns("CALL geode.ts.insert(1, 'x', 1, 1)");
    try testing.expect(!try serverLogHas(&server, "timeseries.series_without_tenant"));
    try root.expectRuns("CALL geode.tenant.create('alpha')");
    try testing.expect(try serverLogHas(&server, "timeseries.series_without_tenant"));
}

/// One memtable of points, so that the server flushes.
fn fillMemtable(c: *Client) !void {
    var q: std.ArrayList(u8) = .empty;
    defer q.deinit(testing.allocator);
    for (0..9) |b| {
        q.clearRetainingCapacity();
        try q.appendSlice(testing.allocator, "CALL geode.ts.insert_many(9, 'fill', [");
        for (0..512) |i| try q.print(testing.allocator, "{s}[{d},1]", .{ if (i == 0) "" else ",", b * 512 + i });
        try q.appendSlice(testing.allocator, "])");
        try c.expectRuns(q.items);
    }
    try std.Io.sleep(testing.io, .fromSeconds(2), .awake);
}

// What docs/TIMESERIES.md says: the storage library's compaction keeps one point
// per timestamp. A change here is a change of what users keep.
test "TS-SAME-TIME: compaction keeps one of two points at a timestamp" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [64]u8 = undefined;
    const dir = try tmpDataDir(&tmp, &dir_buf);
    var server = try Server.start(dir, &.{});
    defer server.stop();
    var c = try server.admin(null, null);
    defer c.c.deinit();
    const range = "CALL geode.ts.range(5, 'd', 0, 9223372036854775807)";
    try c.expectRuns("CALL geode.ts.insert_many(5, 'd', [[1000000, 1], [1000000, 2]])");
    {
        var r = try c.run(range);
        defer r.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 2), r.rows.len);
    }
    for (0..5) |_| try fillMemtable(&c);
    var r = try c.run(range);
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), r.rows.len);
}

// A timestamp this far from zero makes the flush overflow: ts - prev_ts and the
// change of that difference are i64 subtractions in the storage library.

const ts_limit: i64 = (1 << 61) - 1;

test "TS-RANGE: every write path refuses a timestamp the flush cannot subtract" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [64]u8 = undefined;
    const dir = try tmpDataDir(&tmp, &dir_buf);
    var q: [512]u8 = undefined;
    {
        var server = try Server.start(dir, &.{});
        defer server.stop();
        var c = try server.admin(null, null);
        defer c.c.deinit();

        for ([_]i64{ ts_limit + 1, -ts_limit - 1, std.math.maxInt(i64), -std.math.maxInt(i64) }) |bad| {
            try c.expectError(try std.fmt.bufPrint(&q, "CALL geode.ts.insert(5, 'm', {d}, 1)", .{bad}), "22003");
            try c.expectError(try std.fmt.bufPrint(&q, "CALL geode.ts.insert_many(5, 'm', [[1, 1], [{d}, 2], [3, 3]])", .{bad}), "22003");
        }
        try expectRows(&c, "CALL geode.ts.range(5, 'm', -9223372036854775807, 9223372036854775807)", "");
        try c.expectRuns(try std.fmt.bufPrint(&q, "CALL geode.ts.insert_many(5, 'm', [[{d}, 1], [{d}, 2]])", .{ -ts_limit, ts_limit }));
        try fillMemtable(&c);
        try expectRows(&c, "RETURN 1 AS alive", "1");
    }
    var server = try Server.start(dir, &.{});
    defer server.stop();
    var c = try server.admin(null, null);
    defer c.c.deinit();
    try fillMemtable(&c);
    try expectRows(&c, "RETURN 1 AS alive", "1");
    // Reads take any bound.
    try expectRows(&c, "CALL geode.ts.range(6, 'm', -9223372036854775807, 9223372036854775807)", "");
    try c.expectRuns("CALL geode.ts.last(5, 'm')");
    try c.expectRuns("CALL geode.ts.bucket_avg(9, 'fill', 9223372036854775800, 9223372036854775807, 5)");
    try c.expectRuns("CALL geode.ts.sample_by(9, 'fill', 9223372036854775807, -9223372036854775807, 9223372036854775807, 'sum')");
}
