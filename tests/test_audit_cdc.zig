// CANARY: REQ=REQ-AUDIT-CDC; FEATURE="CDCProcedures"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_cdc.zig; OWNER=cdc; UPDATED=2026-12-22
//
// The change data capture findings of the 2026-12-22 audit:
//
//   GS-3  a cluster member refuses CDC (at startup and by procedure) and its
//         status says so; it reported a running stream that never got the
//         changes replicated through the Raft log;
//   GS-4  a resume token from before a restart, before a pause in capture, or
//         behind the retained events is refused (PR-12: they restarted at 1
//         and the reader skipped changes without being told);
//   GS-5  DROP GRAPH and CREATE OR REPLACE GRAPH produce one delete event of
//         the graph per tenant with data in it;
//   SR-3  dropping a tenant produces one delete event of the tenant, read only
//         by an unscoped session; a tenant created again under the name reads
//         none of the old one's events and cannot use its resume tokens.
const std = @import("std");
const builtin = @import("builtin");
const geode = @import("geode");
const testing = std.testing;
const geode_test_bin = @import("geode_test_bin");
const test_scratch = @import("test_scratch.zig");
const util = @import("proto_test_util.zig");

const Server = struct {
    handle: util.ServerHandle,
    addr: []u8,

    fn spawn(a: std.mem.Allocator, data_dir: []const u8, args: []const []const u8, env: []const []const u8) !Server {
        const addr = try util.formatAddr(a, try util.getRandomPort());
        errdefer a.free(addr);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(a);
        try argv.appendSlice(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir });
        try argv.appendSlice(a, args);
        return .{ .handle = try util.spawnServer(a, argv.items, env), .addr = addr };
    }

    fn start(a: std.mem.Allocator, data_dir: []const u8, args: []const []const u8, env: []const []const u8) !Server {
        var self = try spawn(a, data_dir, args, env);
        errdefer self.kill(a);
        try util.waitForServerReady(a, self.addr, 30000);
        return self;
    }

    fn waitExit(self: *Server, max_ms: u64) bool {
        const pid = self.handle.child.id orelse return true;
        var waited: u64 = 0;
        while (util.processAlive(pid) and waited < max_ms) : (waited += 100) {
            std.Io.Threaded.global_single_threaded.io().sleep(.fromNanoseconds(100 * std.time.ns_per_ms), .awake) catch {};
        }
        return !util.processAlive(pid);
    }

    fn stop(self: *Server, a: std.mem.Allocator) void {
        if (self.handle.child.id) |pid| std.posix.kill(pid, .TERM) catch {};
        _ = self.waitExit(60_000);
        self.kill(a);
    }

    fn kill(self: *Server, a: std.mem.Allocator) void {
        self.handle.deinit();
        a.free(self.addr);
    }

    fn admin(self: *const Server, a: std.mem.Allocator, tenant: ?[]const u8) !util.QuicProtoClient {
        var c = try util.QuicProtoClient.connect(a, self.addr);
        errdefer c.deinit();
        var hello = try c.helloWith(a, util.defaultUsername(), util.defaultPassword(), null, tenant);
        defer hello.deinit(a);
        if (!hello.success) {
            std.debug.print("HELLO naming {?s}: {s}\n", .{ tenant, hello.error_message });
            return error.HelloRefused;
        }
        return c;
    }
};

fn exec(a: std.mem.Allocator, c: *util.QuicProtoClient, query: []const u8) !util.ExecResult {
    return c.executeAndCollect(a, query, util.emptyParams(), 1000);
}

fn run(a: std.mem.Allocator, c: *util.QuicProtoClient, query: []const u8) !void {
    var r = try exec(a, c, query);
    defer r.deinit(a);
    if (r.error_code) |code| {
        std.debug.print("`{s}` failed: {s} {?s}\n", .{ query, code, r.error_message });
        return error.QueryFailed;
    }
}

fn expectRefused(a: std.mem.Allocator, c: *util.QuicProtoClient, query: []const u8, code: []const u8, name: []const u8) !void {
    var r = try exec(a, c, query);
    defer r.deinit(a);
    const got = r.error_code orelse "none";
    if (!std.mem.eql(u8, got, code) or std.mem.indexOf(u8, r.error_message orelse "", name) == null) {
        std.debug.print("`{s}`: expected {s} {s}, got {s} {?s} ({d} rows)\n", .{ query, code, name, got, r.error_message, r.rows.len });
        return error.UnexpectedAnswer;
    }
}

fn token(a: std.mem.Allocator, c: *util.QuicProtoClient) !i64 {
    var r = try exec(a, c, "CALL cdc.subscribe() YIELD resume_token RETURN resume_token");
    defer r.deinit(a);
    if (r.error_code != null or r.rows.len != 1) return error.QueryFailed;
    return r.rows[0][0].int;
}

fn readFrom(buf: []u8, since: i64) ![]const u8 {
    return std.fmt.bufPrint(buf, "CALL cdc.get_events({d}) YIELD sequence RETURN sequence", .{since});
}

fn expectEvents(a: std.mem.Allocator, c: *util.QuicProtoClient, since: i64, want: usize) !void {
    var buf: [128]u8 = undefined;
    var r = try exec(a, c, try readFrom(&buf, since));
    defer r.deinit(a);
    if (r.error_code) |code| {
        std.debug.print("cdc.get_events({d}): {s} {?s}\n", .{ since, code, r.error_message });
        return error.QueryFailed;
    }
    try testing.expectEqual(want, r.rows.len);
}

fn dataDir(buf: []u8, scratch: *const test_scratch.ScratchDir) ![]const u8 {
    return std.fmt.bufPrint(buf, "{s}/data", .{scratch.path()});
}

test "GS-4 a resume token the stream cannot continue from is refused" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("gs4");
    defer scratch.remove();
    var dir_buf: [256]u8 = undefined;
    const data_dir = try dataDir(&dir_buf, &scratch);
    const env = [_][]const u8{ "GEODE_CDC_ENABLE=1", "GEODE_CDC_STREAM_RETAIN=5" };
    var q: [128]u8 = undefined;

    var before_restart: i64 = 0;
    {
        var srv = try Server.start(a, data_dir, &.{}, &env);
        defer srv.stop(a);
        var c = try srv.admin(a, null);
        defer c.deinit();

        // A token the stream still covers is continued.
        const t0 = try token(a, &c);
        for (0..3) |_| try run(a, &c, "CREATE (:G4)");
        try expectEvents(a, &c, t0, 3);

        // Behind the retained events.
        for (0..4) |_| try run(a, &c, "CREATE (:G4)");
        try expectRefused(a, &c, try readFrom(&q, t0), "55000", "CdcResumeGap");
        try expectEvents(a, &c, 0, 5);
        try expectEvents(a, &c, t0 + 2, 5);

        // Changes committed while capture was stopped.
        const t1 = try token(a, &c);
        try run(a, &c, "CALL cdc.stop()");
        try run(a, &c, "CREATE (:G4)");
        try run(a, &c, "CALL cdc.start()");
        try expectRefused(a, &c, try readFrom(&q, t1), "55000", "CdcResumeGap");

        before_restart = try token(a, &c);
        try expectEvents(a, &c, before_restart, 0);
    }
    {
        var srv = try Server.start(a, data_dir, &.{}, &env);
        defer srv.stop(a);
        var c = try srv.admin(a, null);
        defer c.deinit();
        for (0..3) |_| try run(a, &c, "CREATE (:G4)");
        try expectRefused(a, &c, try readFrom(&q, before_restart), "55000", "CdcResumeGap");
        // A token of the scheme before this one (it counted from 1).
        try expectRefused(a, &c, try readFrom(&q, 2), "55000", "CdcResumeGap");
        const t = try token(a, &c);
        try run(a, &c, "CREATE (:G4)");
        try expectEvents(a, &c, t, 1);
    }
}

const graph_deletes = "CALL cdc.get_events() YIELD tenant, graph, change_type, entity_type RETURN tenant, graph, change_type, entity_type";

fn cell(v: util.TestValue) []const u8 {
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

/// How many graph delete events of `graph` the session reads, every one of
/// them (when given) naming `tenant`.
fn graphDeletes(a: std.mem.Allocator, c: *util.QuicProtoClient, graph: []const u8, tenant: ?[]const u8) !usize {
    var r = try exec(a, c, graph_deletes);
    defer r.deinit(a);
    if (r.error_code) |code| {
        std.debug.print("cdc.get_events(): {s} {?s}\n", .{ code, r.error_message });
        return error.QueryFailed;
    }
    var n: usize = 0;
    for (r.rows) |row| {
        if (!std.mem.eql(u8, cell(row[3]), "graph")) continue;
        try testing.expectEqualStrings("delete", cell(row[2]));
        if (tenant) |t| try testing.expectEqualStrings(t, cell(row[0]));
        if (std.mem.eql(u8, cell(row[1]), graph)) n += 1;
    }
    return n;
}

test "GS-5 dropping a graph produces one delete event of the graph" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("gs5");
    defer scratch.remove();
    var dir_buf: [256]u8 = undefined;
    const data_dir = try dataDir(&dir_buf, &scratch);
    {
        var srv = try Server.start(a, data_dir, &.{}, &.{"GEODE_CDC_ENABLE=1"});
        defer srv.stop(a);
        var c = try srv.admin(a, null);
        defer c.deinit();
        for ([_][]const u8{ "g5a", "g5b", "g5c" }) |g| {
            var buf: [64]u8 = undefined;
            try run(a, &c, try std.fmt.bufPrint(&buf, "CREATE GRAPH {s}", .{g}));
            try run(a, &c, try std.fmt.bufPrint(&buf, "USE GRAPH {s}", .{g}));
            // An unlabelled node only, in one of them.
            for (0..3) |_| try run(a, &c, if (std.mem.eql(u8, g, "g5b")) "CREATE ()" else "CREATE (:N)-[:R]->(:N)");
            try run(a, &c, "USE GRAPH default");
        }
        try testing.expectEqual(@as(usize, 0), try graphDeletes(a, &c, "g5a", null));
        try run(a, &c, "DROP GRAPH g5a");
        try testing.expectEqual(@as(usize, 1), try graphDeletes(a, &c, "g5a", null));
        try run(a, &c, "CREATE OR REPLACE GRAPH g5b");
        try testing.expectEqual(@as(usize, 1), try graphDeletes(a, &c, "g5b", null));
        // Nothing dropped, no event.
        try run(a, &c, "DROP GRAPH IF EXISTS g5a");
        try testing.expectEqual(@as(usize, 1), try graphDeletes(a, &c, "g5a", null));
    }
    {
        // A graph not touched since the restart.
        var srv = try Server.start(a, data_dir, &.{}, &.{"GEODE_CDC_ENABLE=1"});
        defer srv.stop(a);
        var c = try srv.admin(a, null);
        defer c.deinit();
        try run(a, &c, "DROP GRAPH g5c");
        try testing.expectEqual(@as(usize, 1), try graphDeletes(a, &c, "g5c", "default"));
    }
}

test "GS-5 each tenant with data in the dropped graph gets its own event" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("gs5-tenants");
    defer scratch.remove();
    var dir_buf: [256]u8 = undefined;
    var srv = try Server.start(a, try dataDir(&dir_buf, &scratch), &.{"--strict-tenancy"}, &.{"GEODE_CDC_ENABLE=1"});
    defer srv.stop(a);
    {
        var c = try srv.admin(a, null);
        defer c.deinit();
        try run(a, &c, "CALL geode.tenant.create('alpha')");
        try run(a, &c, "CALL geode.tenant.create('beta')");
        try run(a, &c, "CALL geode.tenant.create('gamma')");
    }
    var ca = try srv.admin(a, "alpha");
    defer ca.deinit();
    var cb = try srv.admin(a, "beta");
    defer cb.deinit();
    var cc = try srv.admin(a, "gamma");
    defer cc.deinit();
    try run(a, &ca, "CREATE GRAPH shared5");
    for ([_]*util.QuicProtoClient{ &ca, &cb }) |c| {
        try run(a, c, "USE GRAPH shared5");
        try run(a, c, "CREATE (:N)");
        try run(a, c, "CREATE (:N)");
        try run(a, c, "USE GRAPH default");
    }
    try run(a, &ca, "DROP GRAPH shared5");
    try testing.expectEqual(@as(usize, 1), try graphDeletes(a, &ca, "shared5", "alpha"));
    try testing.expectEqual(@as(usize, 1), try graphDeletes(a, &cb, "shared5", "beta"));
    // No data there, and no word of the graph.
    try testing.expectEqual(@as(usize, 0), try graphDeletes(a, &cc, "shared5", "gamma"));
}

test "GS-3 a cluster member refuses change data capture" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("gs3");
    defer scratch.remove();
    var dir_buf: [256]u8 = undefined;
    const data_dir = try dataDir(&dir_buf, &scratch);
    var port_buf: [64]u8 = undefined;
    const port_env = try std.fmt.bufPrint(&port_buf, "GEODE_CLUSTER_PORT={d}", .{try util.getRandomPort()});
    const member = [_][]const u8{
        "GEODE_CLUSTER_TOKEN=audit-gs3-cluster-token", "GEODE_NODE_ID=1",
        "GEODE_AUTH_HMAC_KEY=" ++ "35" ** 32,          "GEODE_CLUSTER_LISTEN_ADDRESS=127.0.0.1",
        port_env,
    };

    {
        var srv = try Server.spawn(a, data_dir, &.{}, &(member ++ [_][]const u8{"GEODE_CDC_ENABLE=1"}));
        defer srv.kill(a);
        const exited = srv.waitExit(60_000);
        const log = try srv.handle.readLogTail(a, 1 << 20);
        defer a.free(log);
        const said = std.mem.indexOf(u8, log, "change data capture is not available in cluster mode") != null;
        if (!exited or !said) {
            std.debug.print("GEODE_CDC_ENABLE=1 on a cluster member: exited={} refused={}\n", .{ exited, said });
            return error.NotRefused;
        }
    }
    {
        var srv = try Server.start(a, data_dir, &.{}, &member);
        defer srv.stop(a);
        var c = try srv.admin(a, null);
        defer c.deinit();
        try expectRefused(a, &c, "CALL cdc.enable()", "0A000", "CdcUnavailableInCluster");
        try expectRefused(a, &c, "CALL cdc.start()", "0A000", "CdcUnavailableInCluster");
        // M-3: nor told to start it, or to ask the leader.
        for ([_][]const u8{ "CALL cdc.stop()", "CALL cdc.disable()", "CALL cdc.reset_guardrails()" }) |q| {
            try expectRefused(a, &c, q, "0A000", "CdcUnavailableInCluster");
        }
        var r = try exec(a, &c, "CALL cdc.status() YIELD enabled, streaming RETURN enabled, streaming");
        defer r.deinit(a);
        try testing.expect(r.error_code == null);
        try testing.expectEqual(util.TestValue{ .bool = false }, r.rows[0][0]);
        try testing.expectEqual(util.TestValue{ .bool = false }, r.rows[0][1]);
    }
}

test "GS-3 a cluster token alone is not a cluster" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("gs3-token");
    defer scratch.remove();
    var dir_buf: [256]u8 = undefined;
    var srv = try Server.start(a, try dataDir(&dir_buf, &scratch), &.{}, &.{ "GEODE_CLUSTER_TOKEN=audit-gs3-cluster-token", "GEODE_CDC_ENABLE=1" });
    srv.stop(a);
}

test "SR-3 a recreated tenant does not read the dropped tenant's events" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("sr3");
    defer scratch.remove();
    var dir_buf: [256]u8 = undefined;
    // Permissive: the only mode with sessions that read every tenant.
    var srv = try Server.start(a, try dataDir(&dir_buf, &scratch), &.{}, &.{ "GEODE_CDC_ENABLE=1", "GEODE_PERMISSIVE_TENANCY=1" });
    defer srv.stop(a);
    var c = try srv.admin(a, null);
    defer c.deinit();
    try run(a, &c, "CALL geode.tenant.create('alpha')");
    const unscoped = try token(a, &c);
    var old_token: i64 = 0;
    {
        var old = try srv.admin(a, "alpha");
        defer old.deinit();
        try run(a, &old, "CREATE (:N)");
        try expectEvents(a, &old, 0, 1);
        old_token = try token(a, &old);
    }
    try run(a, &c, "CALL geode.tenant.drop('alpha', true)");
    try run(a, &c, "CALL geode.tenant.create('alpha')");

    var new = try srv.admin(a, "alpha");
    defer new.deinit();
    try expectEvents(a, &new, 0, 0);
    var buf: [128]u8 = undefined;
    try expectRefused(a, &new, try readFrom(&buf, old_token), "55000", "CdcResumeGap");
    const new_token = try token(a, &new);
    try run(a, &new, "CREATE (:N)");
    try expectEvents(a, &new, new_token, 1);

    // The unscoped session misses nothing: both inserts and the drop.
    try expectEvents(a, &c, unscoped, 3);
    var r = try exec(a, &c, "CALL cdc.get_events() YIELD tenant, change_type, entity_type RETURN tenant, change_type, entity_type");
    defer r.deinit(a);
    var drops: usize = 0;
    for (r.rows) |row| {
        if (std.mem.eql(u8, row[2].string, "tenant")) {
            try testing.expectEqualStrings("alpha", row[0].string);
            try testing.expectEqualStrings("delete", row[1].string);
            drops += 1;
        }
    }
    try testing.expectEqual(@as(usize, 1), drops);
}

const stream_mod = geode.cdc_tenant_stream;

fn event(tenant: []const u8, id: u64) stream_mod.Event {
    return .{ .tenant = tenant, .graph = "default", .change_type = .insert, .entity_type = .node, .entity_id = id };
}

test "M-4 a transaction stages no more events than the stream retains, and its commit is then a gap" {
    const a = testing.allocator;
    var s = try stream_mod.Stream.init(a, 8);
    defer s.deinit();
    const before = s.resumeToken();
    for (0..50) |i| try s.stage(1, i, &.{ event("a", i), event("a", i) });
    if (s.staged.getPtr(1)) |list| try testing.expect(list.items.len <= 8);
    // Another transaction is not affected.
    try s.stage(2, 0, &.{event("a", 100)});
    s.commitStaged(2, 0);
    const other = try s.read(a, "a", before, 100);
    stream_mod.freeEvents(a, other);
    try testing.expectEqual(@as(usize, 1), other.len);
    // The commit of the large one: no reader goes on as if it had them.
    const token_before = s.resumeToken();
    s.commitStaged(1, 0);
    try testing.expectError(error.CdcResumeGap, s.read(a, "a", token_before, 100));
    // Rolled back, it leaves nothing.
    for (0..50) |i| try s.stage(3, i, &.{event("a", i)});
    s.truncateStaged(3, 0);
    const t = s.resumeToken();
    s.commitStaged(3, 0);
    const none = try s.read(a, "a", t, 100);
    stream_mod.freeEvents(a, none);
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "M-4 the record of evicted tenants is bounded, and a tenant beyond it still gets a gap" {
    const a = testing.allocator;
    var s = try stream_mod.Stream.init(a, 1);
    defer s.deinit();
    var buf: [32]u8 = undefined;
    var last: u64 = 0;
    for (0..17_000) |i| last = try s.publish(&.{event(try std.fmt.bufPrint(&buf, "t{d}", .{i}), i)}, 0);
    try testing.expect(s.evicted.count() <= 16_384);
    try testing.expectError(error.CdcResumeGap, s.read(a, "t16998", last - 1, 10));
    try testing.expectError(error.CdcResumeGap, s.read(a, "t5", 5, 10));
}

test "M-5 a tenant whose drop failed keeps its change events" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("m5");
    defer scratch.remove();
    var dir_buf: [256]u8 = undefined;
    const data_dir = try dataDir(&dir_buf, &scratch);
    var srv = try Server.start(a, data_dir, &.{}, &.{ "GEODE_CDC_ENABLE=1", "GEODE_PERMISSIVE_TENANCY=1" });
    defer srv.stop(a);
    var c = try srv.admin(a, null);
    defer c.deinit();
    try run(a, &c, "CALL geode.tenant.create('alpha')");
    var alpha = try srv.admin(a, "alpha");
    defer alpha.deinit();
    try run(a, &alpha, "CREATE (:N)");
    try run(a, &alpha, "MATCH (n:N) DELETE n");
    try expectEvents(a, &alpha, 0, 2);

    // The registry cannot write its file: a directory is in the way.
    var buf: [256]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&buf, "{s}/tenants/registry.jsonl.tmp", .{data_dir});
    const io = std.Io.Threaded.global_single_threaded.io();
    try std.Io.Dir.cwd().createDirPath(io, tmp);
    {
        var r = try exec(a, &c, "CALL geode.tenant.drop('alpha', false)");
        defer r.deinit(a);
        try testing.expect(r.error_code != null);
    }
    try expectEvents(a, &alpha, 0, 2);
    try std.Io.Dir.cwd().deleteDir(io, tmp);
    try run(a, &c, "CALL geode.tenant.drop('alpha', false)");
}
