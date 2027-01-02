// CANARY: REQ=REQ-AUDIT-RECOVERED-EDGE-COUNT; FEATURE="CrashRecovery"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_recovered_counts.zig; OWNER=storage; UPDATED=2026-12-24
//
// After a SIGKILL a graph's edge count in the storage statistics was the last
// checkpoint's when the pages written since had already reached their files:
// recovery adds up what the replay changes on them, which is nothing then.
// Also says which answers use that counter: the queries here must be right
// with and without the fix.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const geode_test_bin = @import("geode_test_bin");
const test_scratch = @import("test_scratch.zig");
const util = @import("proto_test_util.zig");

const graph_store = geode.graph_store;
const Client = util.QuicProtoClient;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

fn fsIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn sleepMs(ms: u64) void {
    fsIo().sleep(.fromNanoseconds(@intCast(ms * std.time.ns_per_ms)), .awake) catch {};
}

fn nowMs() u64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(fsIo()).nanoseconds, std.time.ns_per_ms));
}

const tde_key = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";
var extra_env: []const []const u8 = &.{};

const Server = struct {
    handle: util.ServerHandle,
    addr: []u8,

    fn start(a: std.mem.Allocator, data_dir: []const u8) !Server {
        const addr = try util.formatAddr(a, try util.getRandomPort());
        errdefer a.free(addr);
        var handle = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir }, extra_env);
        errdefer handle.deinit();
        try util.waitForServerReady(a, addr, 60000);
        return .{ .handle = handle, .addr = addr };
    }

    fn end(self: *Server, a: std.mem.Allocator, signal: std.posix.SIG) void {
        if (self.handle.child.id) |pid| {
            std.posix.kill(pid, signal) catch {};
            var waited: usize = 0;
            while (util.processAlive(pid) and waited < 600) : (waited += 1) sleepMs(100);
        }
        self.handle.deinit();
        a.free(self.addr);
    }

    fn client(self: *const Server, a: std.mem.Allocator) !Client {
        var c = try Client.connect(a, self.addr);
        errdefer c.deinit();
        var hello = try c.helloWithGraph(a, util.defaultUsername(), util.defaultPassword(), "default");
        defer hello.deinit(a);
        if (!hello.success) return error.HelloRefused;
        return c;
    }
};

/// The first `out.len` columns of the first row; no row is allowed for none.
fn row(a: std.mem.Allocator, c: *Client, query: []const u8, out: []i64) !void {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 1000);
    defer r.deinit(a);
    if (r.error_code) |code| {
        std.debug.print("`{s}`: {s} {?s}\n", .{ query, code, r.error_message });
        return error.QueryFailed;
    }
    if (out.len == 0) return;
    if (r.rows.len == 0) return error.NoRow;
    for (out, r.rows[0][0..out.len]) |*o, v| o.* = switch (v) {
        .int => |n| n,
        .bool => |b| @intFromBool(b),
        else => return error.NotAnInteger,
    };
}

fn exec(a: std.mem.Allocator, c: *Client, query: []const u8) !void {
    try row(a, c, query, &.{});
}

/// Copies every manifest and log of the shards below `from` into `to`, or
/// back.
fn copyLogs(a: std.mem.Allocator, from: []const u8, to: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var d = try cwd.openDir(fsIo(), from, .{ .iterate = true });
    defer d.close(fsIo());
    var target = try cwd.createDirPathOpen(fsIo(), to, .{});
    defer target.close(fsIo());
    var walker = try d.walk(a);
    defer walker.deinit();
    while (try walker.next(fsIo())) |e| {
        if (e.kind != .file) continue;
        const log = std.mem.startsWith(u8, e.basename, "graph.wal");
        if (!log and !std.mem.startsWith(u8, e.basename, "manifest.")) continue;
        try d.copyFile(e.path, target, e.path, fsIo(), .{ .make_path = true });
    }
}

test "a crash after the pages and before the manifest keeps the edge count right" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    defer _ = unsetenv("GEODE_TDE_KEY");
    var wrong: usize = 0;
    for ([_]bool{ false, true }) |encrypted| {
        extra_env = if (encrypted) &.{"GEODE_TDE_KEY=" ++ tde_key} else &.{};
        if (encrypted) _ = setenv("GEODE_TDE_KEY", tde_key, 1);
        var scratch = try test_scratch.ScratchDir.create("edges");
        defer scratch.remove();
        var bufs: [2][256]u8 = undefined;
        const dir = try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()});
        const logs = try std.fmt.bufPrint(&bufs[1], "{s}/logs", .{scratch.path()});
        {
            var srv = try Server.start(a, dir);
            defer srv.end(a, .TERM);
            var c = try srv.client(a);
            defer c.deinit();
            for (0..60) |i| {
                var q: [128]u8 = undefined;
                try exec(a, &c, try std.fmt.bufPrint(&q, "CREATE (:N {{i: {d}}})", .{i}));
            }
            try exec(a, &c, "MATCH (x:N), (y:N) WHERE y.i = x.i + 1 CREATE (x)-[:NEXT]->(y)");
        }
        // Not in the manifests: 59 edges more, and 10 of the first deleted.
        {
            var srv = try Server.start(a, dir);
            defer srv.end(a, .KILL);
            var c = try srv.client(a);
            defer c.deinit();
            try exec(a, &c, "MATCH (x:N), (y:N) WHERE y.i = x.i + 1 CREATE (y)-[:PREV]->(x)");
            try exec(a, &c, "MATCH (x:N)-[r:NEXT]->() WHERE x.i < 10 DELETE r");
        }
        // The restart that applies the log is killed before its manifests.
        try copyLogs(a, dir, logs);
        {
            var srv = try Server.start(a, dir);
            defer srv.end(a, .KILL);
            var c = try srv.client(a);
            defer c.deinit();
            try exec(a, &c, "MATCH ()-[r]->() RETURN count(r)");
        }
        try copyLogs(a, logs, dir);
        for ([_][]const u8{ "after the crash", "after one more restart" }) |when| {
            var srv = try Server.start(a, dir);
            defer srv.end(a, .TERM);
            var c = try srv.client(a);
            defer c.deinit();
            // Before anything that a query fills.
            var stats: [2]i64 = undefined;
            try row(a, &c, "CALL geode.storage.stats('default')", &stats);
            var sound: [2]i64 = undefined;
            try row(a, &c, "CALL geode.storage.integrity('default')", &sound);
            std.debug.print("TDE {}, {s}: nodes {d}, edges {d}, consistent {any}\n", .{ encrypted, when, stats[0], stats[1], sound });
            // Both procedures speak of the first shard only.
            if (sound[0] != 1 or sound[1] != 1) wrong += 1;
            for ([_]struct { []const u8, i64 }{
                .{ "MATCH ()-[r]->() RETURN count(r)", 108 },
                .{ "MATCH ()-[r]->() RETURN count(*)", 108 },
                .{ "MATCH ()-[r:NEXT]->() RETURN count(r)", 49 },
                .{ "MATCH ()-[r:PREV]->() RETURN count(r)", 59 },
                .{ "MATCH (:N)-[r]->(:N) RETURN count(r)", 108 },
                .{ "MATCH (n) RETURN count(n)", 60 },
                .{ "MATCH (x:N {i: 30})-[r]->() RETURN count(r)", 2 },
            }) |q| {
                var n: [1]i64 = undefined;
                try row(a, &c, q[0], &n);
                std.debug.print("    {s}: {d}\n", .{ q[0], n[0] });
                try testing.expectEqual(q[1], n[0]);
            }
            // 108 of 60 * 59.
            var density = try c.executeAndCollect(a, "CALL algo.density()", util.emptyParams(), 10);
            defer density.deinit(a);
            try testing.expectEqual(@as(usize, 1), density.rows.len);
            std.debug.print("    density: {any}\n", .{density.rows[0][0]});
        }
        // Every shard.
        graph_store.deinitGlobalStore();
        _ = try graph_store.initGlobalStore(std.heap.smp_allocator, dir);
        defer {
            geode.execution.cleanupCatalogInstance();
            graph_store.deinitGlobalStore();
            graph_store.setDataDirOverride(std.heap.smp_allocator, null);
        }
        const total = graph_store.getGlobalAdapter().?.getGraphStats("default").?;
        const mg = try graph_store.getGlobalAdapter().?.getDefaultGraph();
        var unsound: usize = 0;
        for (mg.engine.shards) |shard| {
            const report = try shard.checkIntegrity();
            if (!report.node_count_consistent or !report.edge_count_consistent) unsound += 1;
        }
        std.debug.print("TDE {}: all shards: nodes {d}, edges {d}, {d} shards inconsistent\n", .{ encrypted, total.node_count, total.edge_count, unsound });
        if (total.node_count != 60 or total.edge_count != 108 or unsound != 0) wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}
