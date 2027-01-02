// SI-1: a QUIC CANCEL reaches only streams of the sender's own connection, and
// ends only the statement in flight.
//
// QUIC stream ids repeat on every connection, so a lookup by id alone let a
// client that never logged in abort every other client's stream 0; the flag
// was never cleared, so the victim's stream then failed every later statement.

const std = @import("std");
const testing = std.testing;
const util = @import("proto_test_util.zig");
const schema = @import("schema");
const quic = @import("transport/quic");
const proc = @import("proc_threads.zig");
const builtin = @import("builtin");

/// 400^3 bindings, none of which survives: it runs for minutes unless cancelled.
const join_query = "MATCH (a:KP), (c:KP), (d:KP) WHERE a.i + c.i + d.i < 0 RETURN a.i";

/// One-row statements that poll the cancel flag. `RETURN 1` and a single-label
/// scan do not, so they succeed even on a stream whose flag is set. The tests of
/// one binary share a data directory: each takes its own label.
const stranger_probe = "MATCH (a:Si1Stranger), (c:Si1Stranger) WHERE a.i + c.i > 0 RETURN a.i";
const own_probe = "MATCH (a:Si1Own), (c:Si1Own) WHERE a.i + c.i > 0 RETURN a.i";
const idle_probe = "MATCH (a:Si1Idle), (c:Si1Idle) WHERE a.i + c.i > 0 RETURN a.i";

fn expectRows(allocator: std.mem.Allocator, client: *util.QuicProtoClient, query: []const u8, rows: usize) !void {
    var result = try client.executeAndCollectWithTimeout(allocator, query, util.emptyParams(), 1000, 60);
    defer result.deinit(allocator);
    if (result.error_code) |code| {
        std.debug.print("{s}: {s} {s}\n", .{ query, code, result.error_message orelse "" });
        return error.StatementFailed;
    }
    try testing.expectEqual(rows, result.rows.len);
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

test "SI-1 a CANCEL from a connection that never logged in does not reach another connection" {
    const allocator = testing.allocator;
    var server = try util.spawnServerRandom(allocator, null);
    defer server.deinit();

    var victim = try util.QuicProtoClient.connect(allocator, server.getAddr());
    defer victim.deinit();
    try login(allocator, &victim);
    try expectRows(allocator, &victim, "CREATE (:Si1Stranger {i: 1})", 0);
    try expectRows(allocator, &victim, "RETURN 1", 1);

    var stranger = try util.QuicProtoClient.connect(allocator, server.getAddr());
    defer stranger.deinit();
    // The victim's stream id, which the stranger's own first stream shares.
    _ = try cancel(allocator, &stranger, victim.stream.stream_id);

    for (0..3) |_| {
        try expectRows(allocator, &victim, "RETURN 1", 1);
        try expectRows(allocator, &victim, stranger_probe, 1);
    }
}

// CANARY: REQ=REQ-AUDIT-SI1-CANCEL-SCOPE; FEATURE="QUIC CANCEL"; ASPECT=StatementScoped; STATUS=TESTED; TEST=tests/test_audit_si1_cancel_scope.zig; OWNER=transport; UPDATED=2026-12-22
test "SI-1 a connection cancels its own running statement from a second stream, and that stream then runs the next one" {
    const allocator = testing.allocator;
    var server = try util.spawnServerRandom(allocator, null);
    defer server.deinit();

    var conn = try MuxConn.connect(allocator, server.getAddr());
    defer conn.client.closeGraceful(quic.app_error.no_error);
    // The wire's stream_id 0 means "this stream", so the statement to cancel
    // runs on the second stream and the CANCEL goes out on the first.
    var control = try conn.openStream();
    defer MuxConn.releaseStream(&control);
    try login(allocator, &control);
    var worker = try conn.openStream();
    defer MuxConn.releaseStream(&worker);
    try login(allocator, &worker);
    try testing.expect(worker.stream.stream_id != 0);
    try expectRows(allocator, &worker, "FOR i IN range(1, 400) CREATE (:KP {i: i})", 0);

    try expectRows(allocator, &worker, "CREATE (:Si1Own {i: 1})", 0);

    try worker.writeMessage(.{ .execute = schema.ExecuteRequest{
        .session_id = worker.session_id,
        .query = join_query,
        .params = .empty,
    } });
    try cancelOnceRunning(allocator, &control, worker.stream.stream_id);
    var packet = try worker.readPacketWait(allocator, .{ .while_server_alive_ms = 30_000 });
    defer packet.deinit(allocator);
    const msg = packet.quic orelse return error.InvalidMessage;
    if (msg != .execute) return error.InvalidMessage;
    const status = msg.execute.status orelse return error.InvalidMessage;
    try testing.expectEqualStrings("57014", status.status_class);

    try expectRows(allocator, &worker, own_probe, 1);
}

// CANARY: REQ=REQ-AUDIT-SI1-CANCEL-SCOPE; FEATURE="QUIC CANCEL"; ASPECT=IdleStream; STATUS=TESTED; TEST=tests/test_audit_si1_cancel_scope.zig; OWNER=transport; UPDATED=2026-12-22
test "SI-1 a CANCEL sent while the target stream is idle does not fail its next statement" {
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
    try expectRows(allocator, &worker, "CREATE (:Si1Idle {i: 1})", 0);

    // The reply to the CREATE is sent before the server is done with it; the
    // PING is answered only after.
    try testing.expect(try worker.ping(allocator));
    try testing.expect(!try cancel(allocator, &control, worker.stream.stream_id));
    try expectRows(allocator, &worker, idle_probe, 1);

    // Self-cancel between statements (stream_id 0).
    try testing.expect(try worker.ping(allocator));
    try testing.expect(!try cancel(allocator, &worker, 0));
    try expectRows(allocator, &worker, idle_probe, 1);
}

// CANARY: REQ=REQ-AUDIT-SI1-CANCEL-SCOPE; FEATURE="QUIC CANCEL"; ASPECT=ConnectionScoped; STATUS=TESTED; TEST=tests/test_audit_si1_cancel_scope.zig; OWNER=transport; UPDATED=2026-12-22
test "SI-1 a running statement cannot be cancelled from another connection" {
    // Per-thread CPU time is how the test knows the join is running.
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = testing.allocator;
    var server = try util.spawnServerRandom(allocator, null);
    defer server.deinit();
    const pid: std.posix.pid_t = server.child.id orelse return error.NoServerPid;

    var conn = try MuxConn.connect(allocator, server.getAddr());
    defer conn.client.closeGraceful(quic.app_error.no_error);
    var control = try conn.openStream();
    defer MuxConn.releaseStream(&control);
    try login(allocator, &control);
    var worker = try conn.openStream();
    defer MuxConn.releaseStream(&worker);
    try login(allocator, &worker);
    try testing.expect(worker.stream.stream_id != 0);
    try expectRows(allocator, &worker, "FOR i IN range(1, 400) CREATE (:KP {i: i})", 0);

    var stranger = try util.QuicProtoClient.connect(allocator, server.getAddr());
    defer stranger.deinit();

    var before: [proc.max_threads]proc.ThreadSample = undefined;
    const start = proc.sampleThreads(pid, &before);
    try worker.writeMessage(.{ .execute = schema.ExecuteRequest{
        .session_id = worker.session_id,
        .query = join_query,
        .params = .empty,
    } });
    _ = try proc.waitForBusyThread(pid, start);

    try testing.expect(!try cancel(allocator, &stranger, worker.stream.stream_id));
    try testing.expectError(error.Timeout, worker.readPacket(allocator, 2000));

    // Still running: its own connection can cancel it.
    try testing.expect(try cancel(allocator, &control, worker.stream.stream_id));
    var packet = try worker.readPacketWait(allocator, .{ .while_server_alive_ms = 30_000 });
    defer packet.deinit(allocator);
    const msg = packet.quic orelse return error.InvalidMessage;
    if (msg != .execute) return error.InvalidMessage;
    const status = msg.execute.status orelse return error.InvalidMessage;
    try testing.expectEqualStrings("57014", status.status_class);
}

// CANARY: REQ=REQ-AUDIT-M5-SCAN-CANCEL; FEATURE="QUIC CANCEL"; ASPECT=PushedScan; STATUS=TESTED; TEST=tests/test_audit_si1_cancel_scope.zig; OWNER=transport; UPDATED=2026-12-23
test "a CANCEL ends a scan whose pages are being pushed" {
    const allocator = testing.allocator;
    var server = try util.spawnServerRandom(allocator, null);
    defer server.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    var conn = try MuxConn.connect(allocator, server.getAddr());
    defer conn.client.closeGraceful(quic.app_error.no_error);
    var control = try conn.openStream();
    defer MuxConn.releaseStream(&control);
    try login(allocator, &control);
    var worker = try conn.openStream();
    defer MuxConn.releaseStream(&worker);
    try login(allocator, &worker);
    const text = try aa.alloc(u8, 8000);
    @memset(text, 'x');
    // 48 MB, far past the stream's flow control window: the server waits for
    // this client to read, with most of the scan to do.
    for (0..20) |_| try expectRows(allocator, &worker, try std.fmt.allocPrint(aa, "FOR i IN range(1, 300) CREATE (:Si1Big {{i: i, s: '{s}'}})", .{text}), 0);

    try worker.writeMessage(.{ .execute = schema.ExecuteRequest{
        .session_id = worker.session_id,
        .query = "MATCH (n:Si1Big) RETURN n.i, n.s",
        .params = .empty,
    } });
    try cancelOnceRunning(allocator, &control, worker.stream.stream_id);
    var rows: usize = 0;
    while (true) {
        var packet = try worker.readPacketWait(allocator, .{ .while_server_alive_ms = 60_000 });
        defer packet.deinit(allocator);
        const msg = packet.quic orelse return error.InvalidMessage;
        if (msg != .execute) return error.InvalidMessage;
        switch (msg.execute.payload orelse return error.MissingPayload) {
            .schema => {},
            .page => |p| {
                rows += p.rows.items.len;
                if (p.final) {
                    std.debug.print("M5: cancelled, and served all of its {d} rows\n", .{rows});
                    return error.ScanNotCancelled;
                }
            },
            .@"error" => {
                try testing.expectEqualStrings("57014", (msg.execute.status orelse return error.MissingStatus).status_class);
                break;
            },
            else => return error.UnexpectedPayload,
        }
    }
    try testing.expect(rows < 6000);
    try expectRows(allocator, &worker, "RETURN 1", 1);
}
