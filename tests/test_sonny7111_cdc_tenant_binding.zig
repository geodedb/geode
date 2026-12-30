// CANARY: REQ=REQ-SONNY-7111-CDC-TENANT-BOUND; FEATURE="CDCProcedures"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_sonny7111_cdc_tenant_binding.zig; OWNER=security; UPDATED=2026-12-04
//
// SONNY-7111: change data capture is tenant-bound.
//
// SONNY-7102 refused every `cdc.*` procedure under strict tenancy because the
// engine's change events carried no tenant. Committed changes are now
// captured with the tenant of the node or edge they changed, and a CDC
// consumer (`CALL cdc.subscribe()`, `CALL cdc.get_events()`) is bound to the
// session's verified tenant:
//
//   * against a real `geode serve --strict-tenancy` with GEODE_CDC_ENABLE=1,
//     two tenants' sessions each read their own tenant's committed changes
//     and never the other's, and every event names its tenant;
//   * naming another tenant's stream (subscribe or read) is refused 42501;
//   * a session with no bound tenant is refused 42501 (fail closed);
//   * the process-wide CDC control and diagnostics stay refused under strict
//     tenancy, and CDC stays Admin only.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");

const password = "Correct Horse Battery Staple 7111";
const alice = "alice7111";
const alpha = "alpha7111";
const beta = "beta7111";

const Server = struct {
    handle: util.ServerHandle,
    quic_addr: []u8,

    fn start(a: std.mem.Allocator) !Server {
        const quic_port = try util.getRandomPort();
        const quic_addr = try util.formatAddr(a, quic_port);
        errdefer a.free(quic_addr);
        var handle = try util.spawnServer(
            a,
            &.{ geode_test_bin.geode_exe, "serve", "--listen", quic_addr, "--strict-tenancy" },
            &.{ "GEODE_CDC_ENABLE=1", "GEODE_QUIC_PASSIVE_TEARDOWN=1" },
        );
        errdefer handle.deinit();
        try util.waitForServerReady(a, quic_addr, 30000);
        return .{ .handle = handle, .quic_addr = quic_addr };
    }

    fn deinit(self: *Server, a: std.mem.Allocator) void {
        self.handle.deinit();
        a.free(self.quic_addr);
    }
};

fn quic(a: std.mem.Allocator, srv: *const Server, user: []const u8, pass: []const u8, tenant: ?[]const u8) !util.QuicProtoClient {
    var client = try util.QuicProtoClient.connect(a, srv.quic_addr);
    errdefer client.deinit();
    client.watchServerLiveness(srv.handle.child.id.?);
    var hello = try client.helloWith(a, user, pass, null, tenant);
    defer hello.deinit(a);
    if (!hello.success) {
        std.debug.print("HELLO as {s} naming {?s} refused: {s}\n", .{ user, tenant, hello.error_message });
        return error.HelloRefused;
    }
    return client;
}

fn admin(a: std.mem.Allocator, srv: *const Server, tenant: ?[]const u8) !util.QuicProtoClient {
    return quic(a, srv, util.defaultUsername(), util.defaultPassword(), tenant);
}

fn run(a: std.mem.Allocator, c: *util.QuicProtoClient, query: []const u8) !void {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 100);
    defer r.deinit(a);
    if (r.error_code) |code| {
        std.debug.print("`{s}` failed: {s} {?s}\n", .{ query, code, r.error_message });
        return error.QueryFailed;
    }
}

fn expectCode(a: std.mem.Allocator, c: *util.QuicProtoClient, query: []const u8, code: []const u8) !void {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 100);
    defer r.deinit(a);
    const got = r.error_code orelse "none";
    if (!std.mem.eql(u8, got, code)) {
        std.debug.print("`{s}`: expected {s}, got {s} {?s}\n", .{ query, code, got, r.error_message });
        return error.UnexpectedAnswer;
    }
}

fn cellString(v: util.TestValue) []const u8 {
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

/// The change events `c`'s session reads: (tenant, change_type, entity_type)
/// per row; checks that every row names `tenant`. Returns the inserts of
/// nodes.
fn nodeInsertsSeen(a: std.mem.Allocator, c: *util.QuicProtoClient, tenant: []const u8) !usize {
    var r = try c.executeAndCollect(a, "CALL cdc.get_events() YIELD sequence, tenant, graph, change_type, entity_type, entity_id RETURN tenant, change_type, entity_type", util.emptyParams(), 1000);
    defer r.deinit(a);
    if (r.error_code) |code| {
        std.debug.print("cdc.get_events() as {s}: {s} {?s}\n", .{ tenant, code, r.error_message });
        return error.QueryFailed;
    }
    var inserts: usize = 0;
    for (r.rows) |row| {
        try testing.expectEqual(@as(usize, 3), row.len);
        if (!std.mem.eql(u8, cellString(row[0]), tenant)) {
            std.debug.print("a session bound to {s} read an event of tenant '{s}'\n", .{ tenant, cellString(row[0]) });
            return error.CrossTenantEvent;
        }
        if (std.mem.eql(u8, cellString(row[1]), "insert") and std.mem.eql(u8, cellString(row[2]), "node")) inserts += 1;
    }
    return inserts;
}

test "SONNY-7111 a strict server's CDC consumer reads only its own tenant's change events" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var srv = try Server.start(a);
    defer srv.deinit(a);

    // Setup as the unscoped admin: two registered tenants, a readwrite user
    // bound to alpha.
    {
        var c = try admin(a, &srv, null);
        defer c.deinit();
        try run(a, &c, "CALL geode.tenant.create('" ++ alpha ++ "')");
        try run(a, &c, "CALL geode.tenant.create('" ++ beta ++ "')");
        try run(a, &c, "CREATE USER " ++ alice ++ " SET PASSWORD '" ++ password ++ "'");
        try run(a, &c, "ALTER USER " ++ alice ++ " SET ROLE readwrite");
        try run(a, &c, "CALL geode.tenant.grant('" ++ alice ++ "', '" ++ alpha ++ "')");

        // No bound tenant: fail closed.
        try expectCode(a, &c, "CALL cdc.get_events()", "42501");
        try expectCode(a, &c, "CALL cdc.subscribe()", "42501");
        try expectCode(a, &c, "CALL cdc.status()", "42501");
    }

    var ca = try admin(a, &srv, alpha);
    defer ca.deinit();
    var cb = try admin(a, &srv, beta);
    defer cb.deinit();

    // A subscription is bound to the session's tenant.
    {
        var r = try ca.executeAndCollect(a, "CALL cdc.subscribe() YIELD tenant, resume_token RETURN tenant, resume_token", util.emptyParams(), 100);
        defer r.deinit(a);
        if (r.error_code) |code| {
            std.debug.print("cdc.subscribe() as {s}: {s} {?s}\n", .{ alpha, code, r.error_message });
            return error.QueryFailed;
        }
        try testing.expectEqual(@as(usize, 1), r.rows.len);
        try testing.expectEqualStrings(alpha, cellString(r.rows[0][0]));
    }

    try run(a, &ca, "CREATE (:C7111 {k: 'a1'})");
    try run(a, &cb, "CREATE (:C7111 {k: 'b1'})");
    try run(a, &ca, "CREATE (:C7111 {k: 'a2'})");
    try run(a, &cb, "MATCH (n:C7111 {k: 'b1'}) SET n.v = 1");

    // Each tenant's consumer sees its own committed changes and no other's.
    try testing.expectEqual(@as(usize, 2), try nodeInsertsSeen(a, &ca, alpha));
    try testing.expectEqual(@as(usize, 1), try nodeInsertsSeen(a, &cb, beta));

    // Checkpoints name only the consumer. Each administrator sees the
    // position saved by its own tenant, even with the same consumer name.
    {
        const get = "CALL cdc.get_checkpoint('projector') YIELD seq RETURN seq";
        try run(a, &ca, "CALL cdc.checkpoint('projector', 1)");
        var absent = try cb.executeAndCollect(a, get, util.emptyParams(), 100);
        defer absent.deinit(a);
        try testing.expect(absent.error_code == null);
        try testing.expectEqual(@as(usize, 0), absent.rows.len);
        try run(a, &cb, "CALL cdc.checkpoint('projector', 2)");
        for ([_]*util.QuicProtoClient{ &ca, &cb }, [_]i64{ 1, 2 }) |c, seq| {
            var got = try c.executeAndCollect(a, get, util.emptyParams(), 100);
            defer got.deinit(a);
            try testing.expect(got.error_code == null);
            try testing.expectEqual(@as(usize, 1), got.rows.len);
            try testing.expectEqual(util.TestValue{ .int = seq }, got.rows[0][0]);
            var pending = try c.executeAndCollect(a, "CALL cdc.get_watermark() YIELD pending_events RETURN pending_events", util.emptyParams(), 100);
            defer pending.deinit(a);
            try testing.expect(pending.error_code == null);
            try testing.expectEqual(@as(usize, 1), pending.rows.len);
            try testing.expectEqual(util.TestValue{ .int = 1 }, pending.rows[0][0]);
        }
    }

    // Naming another tenant's stream is refused; naming its own is not.
    try expectCode(a, &ca, "CALL cdc.subscribe('" ++ beta ++ "')", "42501");
    try expectCode(a, &ca, "CALL cdc.get_events(0, '" ++ beta ++ "')", "42501");
    try expectCode(a, &cb, "CALL cdc.get_events(0, '" ++ alpha ++ "')", "42501");
    try expectCode(a, &ca, "CALL cdc.get_events(0, '" ++ alpha ++ "')", "none");

    // A resume token past the alpha events reads nothing new.
    {
        var r = try ca.executeAndCollect(a, "CALL cdc.subscribe() YIELD resume_token RETURN resume_token", util.emptyParams(), 100);
        defer r.deinit(a);
        try testing.expect(r.error_code == null);
        const token = switch (r.rows[0][0]) {
            .int => |i| i,
            else => return error.UnexpectedAnswer,
        };
        var q_buf: [128]u8 = undefined;
        const q = try std.fmt.bufPrint(&q_buf, "CALL cdc.get_events({d}) YIELD sequence RETURN sequence", .{token});
        var r2 = try ca.executeAndCollect(a, q, util.emptyParams(), 100);
        defer r2.deinit(a);
        try testing.expect(r2.error_code == null);
        try testing.expectEqual(@as(usize, 0), r2.rows.len);
    }

    // The tenant-scoped status counts only the tenant's own events.
    {
        var r = try cb.executeAndCollect(a, "CALL cdc.status() YIELD enabled, event_count RETURN enabled, event_count", util.emptyParams(), 100);
        defer r.deinit(a);
        if (r.error_code) |code| {
            std.debug.print("cdc.status() as {s}: {s} {?s}\n", .{ beta, code, r.error_message });
            return error.QueryFailed;
        }
        try testing.expectEqual(util.TestValue{ .bool = true }, r.rows[0][0]);
        try testing.expectEqual(util.TestValue{ .int = 2 }, r.rows[0][1]);
    }

    // The process-wide control and diagnostics stay refused under strict
    // tenancy: a tenant cannot stop or inspect every tenant's capture.
    try expectCode(a, &ca, "CALL cdc.disable()", "42501");
    try expectCode(a, &ca, "CALL cdc.stop()", "42501");
    try expectCode(a, &ca, "CALL cdc.export_diagnostics()", "42501");

    // CDC stays Admin only: a readwrite user bound to alpha is refused.
    {
        var c = try quic(a, &srv, alice, password, null);
        defer c.deinit();
        try expectCode(a, &c, "CALL cdc.get_events()", "42501");
        try expectCode(a, &c, "CALL cdc.get_watermark()", "42501");
        try expectCode(a, &c, "CALL cdc.get_dlq(1)", "42501");
        try expectCode(a, &c, "CALL cdc.get_checkpoint('projector')", "42501");
        try expectCode(a, &c, "CALL cdc.checkpoint('projector', 3)", "42501");
    }

    // A transaction's changes are delivered at COMMIT, never after a
    // ROLLBACK, and a ROLLBACK TO SAVEPOINT drops the changes it undid.
    {
        var b1 = try ca.begin(a);
        b1.deinit(a);
        try run(a, &ca, "CREATE (:C7111 {k: 'rolled_back'})");
        try testing.expectEqual(@as(usize, 2), try nodeInsertsSeen(a, &ca, alpha));
        try testing.expect(try ca.rollback(a));
        try testing.expectEqual(@as(usize, 2), try nodeInsertsSeen(a, &ca, alpha));

        var b2 = try ca.begin(a);
        b2.deinit(a);
        try run(a, &ca, "CREATE (:C7111 {k: 'kept'})");
        try testing.expect(try ca.savepoint(a, "sp7111"));
        try run(a, &ca, "CREATE (:C7111 {k: 'undone'})");
        try testing.expect(try ca.rollbackTo(a, "sp7111"));
        try testing.expect(try ca.commit(a));
        try testing.expectEqual(@as(usize, 3), try nodeInsertsSeen(a, &ca, alpha));
    }

    // The engine still captures after all that.
    try run(a, &ca, "CREATE (:C7111 {k: 'a3'})");
    try testing.expectEqual(@as(usize, 4), try nodeInsertsSeen(a, &ca, alpha));
    try testing.expectEqual(@as(usize, 1), try nodeInsertsSeen(a, &cb, beta));
}

// ---------------------------------------------------------------------------
// The stream (in-process)
// ---------------------------------------------------------------------------

const stream_mod = geode.cdc_tenant_stream;

fn ev(tenant: []const u8, id: u64) stream_mod.Event {
    return .{ .tenant = tenant, .graph = "default", .change_type = .insert, .entity_type = .node, .entity_id = id };
}

test "SONNY-7111 stream: a reader sees only its tenant's events" {
    var s = try stream_mod.Stream.init(testing.allocator, 8);
    defer s.deinit();
    _ = try s.publish(&.{ ev("a", 1), ev("b", 2), ev("a", 3) }, 0);
    const a_events = try s.read(testing.allocator, "a", 0, 100);
    defer stream_mod.freeEvents(testing.allocator, a_events);
    try testing.expectEqual(@as(usize, 2), a_events.len);
    for (a_events) |e| try testing.expectEqualStrings("a", e.tenant);
    try testing.expectEqual(@as(u64, 1), s.countFor("b"));
    // The empty (unresolved) tenant is read by no concrete scope.
    _ = try s.publish(&.{ev("", 4)}, 0);
    try testing.expectEqual(@as(u64, 2), s.countFor("a"));
    try testing.expectEqual(@as(u64, 4), s.countFor(null));
}

test "SONNY-7111 stream: resume from a sequence, and the ring keeps the newest" {
    var s = try stream_mod.Stream.init(testing.allocator, 3);
    defer s.deinit();
    _ = try s.publish(&.{ ev("a", 1), ev("a", 2), ev("a", 3), ev("a", 4) }, 0);
    const all = try s.read(testing.allocator, "a", 0, 100);
    defer stream_mod.freeEvents(testing.allocator, all);
    try testing.expectEqual(@as(usize, 3), all.len);
    try testing.expectEqual(@as(u64, 2), all[0].entity_id);
    const tok = s.resumeToken();
    try testing.expectEqual(@as(u64, 5), tok);
    const none = try s.read(testing.allocator, "a", tok, 100);
    defer stream_mod.freeEvents(testing.allocator, none);
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "SONNY-7111 stream: a transaction's events wait for COMMIT; ROLLBACK (TO SAVEPOINT) drops them" {
    var s = try stream_mod.Stream.init(testing.allocator, 16);
    defer s.deinit();
    try s.stage(7, 0, &.{ev("a", 1)});
    try s.stage(7, 2, &.{ev("a", 2)});
    try testing.expectEqual(@as(u64, 0), s.countFor("a"));
    s.truncateStaged(7, 2); // ROLLBACK TO a savepoint taken after 2 entries
    s.commitStaged(7, 0);
    try testing.expectEqual(@as(u64, 1), s.countFor("a"));
    try s.stage(8, 0, &.{ev("a", 3)});
    s.truncateStaged(8, 0); // ROLLBACK
    s.commitStaged(8, 0);
    try testing.expectEqual(@as(u64, 1), s.countFor("a"));
}
