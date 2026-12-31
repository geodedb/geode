// CANARY: REQ=REQ-SONNY-CDC-ORDERED-RESUMABLE-001; FEATURE="CDC"; ASPECT=OrderingResumeBackpressure; STATUS=TESTED; TEST=tests/test_cdc_ordered_resumable.zig; OWNER=streaming; UPDATED=2026-12-30
const std = @import("std");
const geode = @import("geode");
const cdc = geode.cdc_tenant_stream;
const Stream = cdc.Stream;
const t = std.testing;
const a = t.allocator;
fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}
fn change(tenant: []const u8, graph: []const u8, id: u64) cdc.Event {
    return .{ .tenant = tenant, .graph = graph, .change_type = .insert, .entity_type = .node, .entity_id = id };
}
const a1 = change("a", "docs", 11);
const b1 = change("b", "docs", 12);
const other = change("a", "other", 13);
const a2 = change("a", "docs", 14);
const a3 = change("a", "docs", 15);

fn open(dir: std.Io.Dir, max: usize, dead: usize) !Stream {
    const path = try dir.realPathFileAlloc(io(), ".", a);
    defer a.free(path);
    return Stream.open(a, .{ .capacity = max, .dead_capacity = dead }, path, null);
}
fn expectIds(s: *Stream, tenant: ?[]const u8, graph: []const u8, from: u64, limit: usize, expected: []const u64) !void {
    const page = try s.readScoped(a, tenant, graph, from, limit);
    defer cdc.freeEvents(a, page);
    try t.expectEqual(expected.len, page.len);
    var prev: u64 = 0;
    for (expected, page) |id, e| {
        try t.expect(e.sequence >= from and e.sequence > prev);
        try t.expectEqual(id, e.entity_id);
        try t.expectEqualStrings(graph, e.graph);
        if (tenant) |v| try t.expectEqualStrings(v, e.tenant);
        prev = e.sequence;
    }
}

test "SONNY-807 retained counts and last sequence follow scoped reads across wrap, clear and failure" {
    var s = try Stream.init(a, 3);
    defer s.deinit();
    const Stats = cdc.RetainedStats;
    try t.expectEqual(Stats{}, try s.retainedStats("a", "docs"));
    _ = try s.publish(&.{ a1, b1, other, a2, b1 }, 101);
    try expectIds(&s, "a", "docs", 0, 10, &.{14});
    try t.expectEqual(Stats{ .event_count = 1, .last_seq_id = 4 }, try s.retainedStats("a", "docs"));
    try t.expectEqual(Stats{ .event_count = 2, .last_seq_id = 4 }, try s.retainedStats("a", null));
    try t.expectEqual(Stats{ .event_count = 2, .last_seq_id = 5 }, try s.retainedStats(null, "docs"));
    try t.expectEqual(Stats{ .event_count = 3, .last_seq_id = 5 }, try s.retainedStats(null, null));
    try t.expectEqual(Stats{}, try s.retainedStats("b", "other"));
    try t.expectEqual(@as(u64, 1), s.countScoped("b", "docs"));
    s.clear();
    try t.expectEqual(Stats{}, try s.retainedStats(null, null));
    _ = try s.publish(&.{a3}, 102);
    try t.expectEqual(Stats{ .event_count = 1, .last_seq_id = 6 }, try s.retainedStats("a", "docs"));
    s.markFailed();
    try t.expectError(error.CdcCaptureUnavailable, s.retainedStats(null, null));
}

test "SONNY-807 ordered inclusive pages and scoped checkpoints survive restart and compaction" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var s = try open(tmp.dir, 10, 3);
        defer s.deinit();
        try t.expectEqual(@as(u64, 1), try s.publish(&.{ a1, b1, other, a2 }, 100));
        try expectIds(&s, "a", "docs", 1, 1, &.{11});
        try expectIds(&s, "a", "docs", 2, 10, &.{14});
        try expectIds(&s, "b", "docs", 1, 10, &.{12});
        try expectIds(&s, "a", "other", 1, 10, &.{13});
        try expectIds(&s, null, "docs", 1, 10, &.{ 11, 12, 14 });
        try t.expect(s.checkpointFor("b", "docs", "projector") == null);
        const cp = try s.saveCheckpoint("a", "docs", "projector", 4, 101);
        try t.expectEqual(@as(i64, 101), cp.updated_ms);
        try t.expectEqual(cp, try s.saveCheckpoint("a", "docs", "projector", 4, 103));
        try t.expectError(error.CdcCheckpointRegression, s.saveCheckpoint("a", "docs", "projector", 1, 104));
        try t.expectError(error.InvalidArgs, s.saveCheckpoint("a", "docs", "next", 7, 104));
        try t.expectError(error.InvalidArgs, s.saveCheckpoint("a", "docs", "next", 3, 104));
        try t.expectError(error.InvalidArgs, s.saveCheckpoint("a", "docs", "", 4, 104));
        try t.expectError(error.InvalidArgs, s.saveCheckpoint("a", "docs", "bad value", 4, 104));
        try t.expect(s.checkpointFor("b", "docs", "projector") == null);
        try t.expect(s.checkpointFor("a", "other", "projector") == null);
        try t.expect(s.checkpointFor(null, "docs", "projector") == null);
        try s.compact();
        _ = try s.publish(&.{a3}, 110);
    }
    {
        var s = try open(tmp.dir, 10, 3);
        defer s.deinit();
        try t.expectEqual(@as(u64, 6), s.resumeToken());
        const cp = s.checkpointFor("a", "docs", "projector").?;
        try t.expectEqual(@as(u64, 4), cp.seq);
        try t.expectEqual(@as(i64, 101), cp.updated_ms);
        try expectIds(&s, "a", "docs", cp.seq + 1, 10, &.{15});
        try t.expectEqual(@as(u64, 6), try s.publish(&.{change("a", "docs", 16)}, 120));
        try expectIds(&s, "a", "docs", 5, 10, &.{ 15, 16 });
        try t.expect(s.checkpointFor("b", "docs", "projector") == null);
        _ = try s.saveCheckpoint("b", "docs", "projector", 2, 130);
    }
    var s = try open(tmp.dir, 10, 3);
    defer s.deinit();
    try t.expectEqual(@as(u64, 2), s.checkpointFor("b", "docs", "projector").?.seq);
    try t.expectEqual(@as(u64, 4), s.checkpointFor("a", "docs", "projector").?.seq);
}

test "SONNY-807 overflow expires positive cursors and preserves a bounded scope-filtered dead-letter queue" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var s = try open(tmp.dir, 2, 3);
        defer s.deinit();
        _ = try s.publish(&.{ a1, b1, other, a2, a3 }, 200);
        const stats = try s.watermark("a", "docs");
        try t.expectEqual(@as(u64, 5), stats.current_watermark);
        try t.expectEqual(@as(usize, 2), stats.pending_events);
        try t.expectEqual(@as(usize, 2), stats.pending_capacity);
        try t.expectEqual(@as(usize, 1), stats.dlq_depth);
        try t.expect(stats.backpressure_active);
        try t.expectError(error.CdcCursorExpired, s.readScoped(a, "a", "docs", 1, 10));
        try expectIds(&s, "a", "docs", 0, 10, &.{ 14, 15 });
        try expectIds(&s, "a", "docs", 4, 10, &.{ 14, 15 });
        const dl = try s.deadLetters(a, "a", "docs", 10);
        defer cdc.freeDropped(a, dl);
        try t.expectEqual(@as(usize, 1), dl.len);
        try t.expectEqual(@as(u64, 11), dl[0].event.entity_id);
        try t.expectEqual(@as(i64, 200), dl[0].dropped_at_ms);
        const other_dl = try s.deadLetters(a, "b", "docs", 10);
        defer cdc.freeDropped(a, other_dl);
        try t.expectEqual(@as(usize, 1), other_dl.len);
        try t.expectEqual(@as(u64, 12), other_dl[0].event.entity_id);
        try s.compact();
    }
    var s = try open(tmp.dir, 2, 3);
    defer s.deinit();
    try t.expectEqual(@as(u64, 6), s.resumeToken());
    try t.expectError(error.CdcCursorExpired, s.readScoped(a, "a", "docs", 1, 10));
    try expectIds(&s, "a", "docs", 4, 10, &.{ 14, 15 });
    const other_dl = try s.deadLetters(a, "a", "other", 1);
    defer cdc.freeDropped(a, other_dl);
    try t.expectEqual(@as(usize, 1), other_dl.len);
    try t.expectEqual(@as(u64, 13), other_dl[0].event.entity_id);
}

test "SONNY-807 staged and rolled-back updates stay off disk until commit" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var s = try open(tmp.dir, 20, 10);
        defer s.deinit();
        try s.stage(1, 1, &.{a1});
        try s.stage(1, 2, &.{a2});
        try s.stage(2, 0, &.{a3});
        try s.stage(3, 0, &.{other});
        s.truncateStaged(3, 0);
        s.commitStaged(3, 100);
        try expectIds(&s, "a", "docs", 0, 20, &.{});
        s.truncateStaged(1, 2);
        s.commitStaged(1, 200);
        try expectIds(&s, "a", "docs", 0, 20, &.{11});
        try t.expectEqual(@as(u64, 2), s.resumeToken());
    }
    var s = try open(tmp.dir, 20, 10);
    defer s.deinit();
    try expectIds(&s, "a", "docs", 0, 20, &.{11});
    try expectIds(&s, "a", "other", 0, 20, &.{});
    try t.expectEqual(@as(u64, 2), s.resumeToken());
}

// Exercise a real persistent server, including restart on the same directory.
const util = @import("proto_test_util.zig");
const bin = @import("geode_test_bin");
const Client = util.QuicProtoClient;
fn query(c: *Client, q: []const u8) !util.ExecResult {
    var r = try c.executeAndCollect(a, q, util.emptyParams(), 100);
    errdefer r.deinit(a);
    if (r.error_code) |code| {
        std.debug.print("CDC query {s} failed {s} {s}\n", .{ q, code, r.error_message orelse "" });
        return error.QueryFailed;
    }
    return r;
}
fn execute(c: *Client, q: []const u8) !void {
    var r = try query(c, q);
    r.deinit(a);
}
fn checkCode(c: *Client, q: []const u8, code: []const u8) !void {
    var r = try c.executeAndCollect(a, q, util.emptyParams(), 100);
    defer r.deinit(a);
    try t.expectEqualStrings(code, r.error_code orelse "success");
}
fn expectSeq(c: *Client, q: []const u8, expected: []const i64) !void {
    var r = try query(c, q);
    defer r.deinit(a);
    try t.expectEqual(expected.len, r.rows.len);
    for (r.rows, expected) |row, want| try t.expectEqual(util.TestValue{ .int = want }, row[0]);
}
fn exercise(addr: []const u8, restart: bool) !void {
    var c = try Client.connect(a, addr);
    defer c.deinit();
    var hello = try c.hello(a, util.defaultUsername(), util.defaultPassword());
    defer hello.deinit(a);
    try t.expect(hello.success);
    const cp = "CALL cdc.get_checkpoint('sonny-projector') YIELD seq RETURN seq";
    const page = "CALL cdc.get_events(0, 2) YIELD sequence RETURN sequence";
    const dlq = "CALL cdc.get_dlq(1) YIELD seq_id, graph_name, reason RETURN seq_id, graph_name, reason";
    if (!restart) {
        try expectSeq(&c, cp, &.{});
        try execute(&c, "CREATE (:Change807 {k:1})");
        try execute(&c, "CREATE (:Change807 {k:2})");
        try expectSeq(&c, page, &.{ 1, 2 });
        try expectSeq(&c, "CALL cdc.get_events(1, 1) YIELD sequence RETURN sequence", &.{1});
        try checkCode(&c, "CALL cdc.get_events(0, 0)", "22023");
        try checkCode(&c, "CALL cdc.checkpoint('sonny-projector', 3)", "22023");
        try expectSeq(&c, "CALL cdc.checkpoint('sonny-projector', 1) YIELD seq RETURN seq", &.{1});
        try execute(&c, "CREATE (:Change807 {k:3})");
        try execute(&c, "CREATE (:Change807 {k:4})");
        try execute(&c, "CREATE (:Change807 {k:5})");
    }
    try expectSeq(&c, cp, &.{1});
    try expectSeq(&c, page, &.{ 3, 4 });
    try expectSeq(&c, "CALL cdc.get_events(5, 10) YIELD sequence RETURN sequence", &.{5});
    try checkCode(&c, "CALL cdc.get_events(2, 10)", "72000");
    {
        var r = try query(&c, dlq);
        defer r.deinit(a);
        try t.expectEqual(@as(usize, 1), r.rows.len);
        try t.expectEqual(util.TestValue{ .int = 2 }, r.rows[0][0]);
        try t.expectEqualStrings("default", r.rows[0][1].string);
        try t.expectEqualStrings("buffer_full", r.rows[0][2].string);
    }
    {
        var r = try query(&c, "CALL cdc.get_watermark() YIELD current_watermark, pending_events, pending_capacity, backpressure_active, dlq_depth RETURN current_watermark, pending_events, pending_capacity, backpressure_active, dlq_depth");
        defer r.deinit(a);
        try t.expectEqual(@as(usize, 1), r.rows.len);
        for ([_]i64{ 5, 3, 3 }, 0..) |want, i| try t.expectEqual(util.TestValue{ .int = want }, r.rows[0][i]);
        try t.expectEqual(util.TestValue{ .bool = true }, r.rows[0][3]);
        try t.expectEqual(util.TestValue{ .int = 1 }, r.rows[0][4]);
    }
    if (restart) {
        try execute(&c, "CALL cdc.checkpoint('sonny-projector', 5)");
        try expectSeq(&c, "CALL cdc.get_watermark() YIELD pending_events RETURN pending_events", &.{0});
        try checkCode(&c, "CALL cdc.checkpoint('sonny-projector', 4)", "22023");
        try execute(&c, "CREATE (:Change807 {k:6})");
        try expectSeq(&c, "CALL cdc.get_events(6, 1) YIELD sequence RETURN sequence", &.{6});
    }
}
test "SONNY-807 QUIC server resumes the committed stream and saved cursor after restart" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io(), ".", a);
    defer a.free(path);
    for ([_]bool{ false, true }) |restart| {
        const addr = try util.formatAddr(a, try util.getRandomPort());
        defer a.free(addr);
        var srv = try util.spawnServer(a, &.{ bin.geode_exe, "serve", "--listen", addr, "--data-dir", path }, &.{ "GEODE_CDC_ENABLE=1", "GEODE_CDC_MAX_PENDING=3", "GEODE_CDC_DLQ_CAPACITY=2", "GEODE_QUIC_PASSIVE_TEARDOWN=1" });
        var released = false;
        defer if (!released) srv.deinit();
        try util.waitForServerReady(a, addr, 30000);
        try exercise(addr, restart);
        const outcome = srv.stopGracefully(30000);
        released = true;
        try t.expect(outcome == .exited);
    }
}

test "SONNY-807 gauges count unacknowledged work and use the slowest consumer" {
    var s = try Stream.create(a, .{ .capacity = 3, .dead_capacity = 2 });
    defer s.deinit();
    _ = try s.publish(&.{ a1, a2 }, 100);
    _ = try s.saveCheckpoint("a", "docs", "slow", 1, 200);
    _ = try s.saveCheckpoint("a", "docs", "fast", 2, 300);
    const m = s.metricsSnapshot(1100);
    try t.expectEqual(@as(i64, 1), m.depth);
    try t.expectEqual(@as(f64, 1), m.lag);
    _ = try s.saveCheckpoint("a", "docs", "slow", 2, 1200);
    const done = s.metricsSnapshot(2100);
    try t.expectEqual(@as(i64, 0), done.depth);
    try t.expectEqual(@as(f64, 0), done.lag);
    _ = try s.publish(&.{ b1, other, a3 }, 2400);
    try t.expectEqual(@as(usize, 0), (try s.watermark("a", "docs")).dlq_depth);
    try t.expectEqual(@as(i64, 3), s.metricsSnapshot(2600).depth);
}

test "SONNY-807 refused damaged journal and no silent loss after I/O failure" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var s = try open(tmp.dir, 3, 1);
        defer s.deinit();
        _ = try s.publish(&.{ a1, a2 }, 100);
        const f = try tmp.dir.openFile(io(), "tenant_cdc.wal", .{ .mode = .read_write });
        defer f.close(io());
        try f.setLength(io(), (try f.length(io())) - 1);
        try t.expectError(error.CdcJournalCorrupt, s.publish(&.{a3}, 200));
        try t.expectEqual(@as(u64, 3), s.resumeToken());
        try t.expectError(error.CdcCaptureUnavailable, s.readScoped(a, "a", "docs", 1, 2));
        try t.expectError(error.CdcCaptureUnavailable, s.saveCheckpoint("a", "docs", "reader", 1, 201));
    }
    try t.expectError(error.CdcJournalCorrupt, open(tmp.dir, 3, 1));
}

test "SONNY-807 shrinking and growing retention after restart preserves acknowledged history and never replays expired events" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var s = try open(tmp.dir, 4, 5);
        defer s.deinit();
        _ = try s.publish(&.{ a1, a2, a3 }, 100);
        _ = try s.saveCheckpoint("a", "docs", "reader", 1, 102);
    }
    {
        var s = try open(tmp.dir, 1, 3);
        defer s.deinit();
        try expectIds(&s, "a", "docs", 0, 5, &.{15});
        const dl = try s.deadLetters(a, "a", "docs", 5);
        defer cdc.freeDropped(a, dl);
        try t.expectEqual(@as(usize, 1), dl.len);
        try t.expectEqual(@as(u64, 14), dl[0].event.entity_id);
        try t.expectEqual(@as(u64, 1), (try s.loadCheckpoint("a", "docs", "reader")).?.seq);
        _ = try s.publish(&.{b1}, 110);
    }
    var s = try open(tmp.dir, 4, 2);
    defer s.deinit();
    try t.expectError(error.CdcCursorExpired, s.readScoped(a, "a", "docs", 3, 5));
    try expectIds(&s, "a", "docs", 0, 5, &.{});
    try expectIds(&s, "b", "docs", 4, 5, &.{12});
    try t.expectEqual(@as(usize, 2), (try s.watermark("a", "docs")).dlq_depth);
}

test "SONNY-807 a committed transaction larger than the ring uses the same bounded overflow as autocommit" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var s = try open(tmp.dir, 1, 1);
        defer s.deinit();
        try s.stage(8, 0, &.{ a1, a2 });
        try s.stage(8, 1, &.{a3});
        try expectIds(&s, "a", "docs", 0, 3, &.{});
        try s.commitStagedChecked(8, 400);
    }
    var s = try open(tmp.dir, 1, 1);
    defer s.deinit();
    try expectIds(&s, "a", "docs", 0, 5, &.{15});
    const dl = try s.deadLetters(a, "a", "docs", 5);
    defer cdc.freeDropped(a, dl);
    try t.expectEqual(@as(usize, 1), dl.len);
    try t.expectEqual(@as(u64, 14), dl[0].event.entity_id);
    try t.expectEqual(@as(u64, 4), s.resumeToken());
}

test "SONNY-807 an explicitly reported capture gap survives restart and prevents an apparently healthy tail" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var s = try open(tmp.dir, 3, 1);
        defer s.deinit();
        _ = try s.publish(&.{a1}, 150);
        s.markFailed();
        try t.expectError(error.CdcCaptureUnavailable, s.ensureAvailable());
    }
    if (open(tmp.dir, 3, 1)) |opened| {
        var s = opened;
        defer s.deinit();
        return error.UnreportedCaptureGap;
    } else |err| try t.expectEqual(error.CdcCaptureUnavailable, err);
}

test "SONNY-807 a sealed stream reopens with its storage adapter identity after a checkpoint and compaction" {
    const storage = @import("graph_storage");
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io(), ".", a);
    defer a.free(path);
    var key: [32]u8 = undefined;
    var identity: [16]u8 = undefined;
    io().random(&key);
    io().random(&identity);
    var cipher = storage.side_file_crypto.Cipher.init(key, identity);
    defer cipher.deinit();
    {
        var s = try Stream.open(a, .{ .capacity = 2, .dead_capacity = 2 }, path, cipher);
        defer s.deinit();
        _ = try s.publish(&.{ a1, b1 }, 4);
        _ = try s.saveCheckpoint("a", "docs", "importer", 1, 8);
        try s.compact();
        _ = try s.publish(&.{ a2, a3 }, 10);
    }
    var s = try Stream.open(a, .{ .capacity = 2, .dead_capacity = 2 }, path, cipher);
    defer s.deinit();
    try t.expectEqual(@as(u64, 1), (try s.loadCheckpoint("a", "docs", "importer")).?.seq);
    try expectIds(&s, "a", "docs", 3, 3, &.{ 14, 15 });
    try t.expectEqual(@as(usize, 1), (try s.watermark("b", "docs")).dlq_depth);
}

test "SONNY-807 invalid queue sizes fail before startup" {
    for ([_]cdc.Options{ .{ .capacity = 0 }, .{ .capacity = 1000001 }, .{ .dead_capacity = 100001 }, .{ .dead_capacity = 0 } }) |options| {
        try t.expectError(error.InvalidArgs, Stream.create(a, options));
    }
}
