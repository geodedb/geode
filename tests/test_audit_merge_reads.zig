// Audit round 4, C1: a node scan cut short by its deadline or by a cancel
// ended with a final page and 00000, as if the rows were all there were.
//
// And a client's CANCEL ends a scan's wait for the graph's lock.
//
// CANARY: REQ=REQ-AUDIT-R4-C1-CUT-SCAN-FAILS; FEATURE="NodeScanStream"; ASPECT=MergeRegression; STATUS=TESTED; TEST=tests/test_audit_merge_reads.zig; OWNER=transport; UPDATED=2026-12-23

const std = @import("std");
const harness = @import("node_scan_stream_harness.zig");
const testing = std.testing;
const geode = @import("geode");
const graph_store = geode.graph_store;
const read_budget = geode.read_budget;

const Cut = enum { deadline, cancel };

test "R4-C1: a scan cut by its deadline or a cancel fails, it does not end" {
    harness.silenceEngineLogs();
    var h = try harness.Harness.init(testing.allocator);
    defer h.deinit();
    try harness.seedMany(&h);
    var short: usize = 0;
    for ([_][]const u8{ harness.many_query, "MATCH (n:M) RETURN n", "MATCH (n:M) WHERE n.i >= 0 RETURN count(n)" }) |query| {
        for ([_]Cut{ .deadline, .cancel }) |cut| for ([_]bool{ false, true }) |after_a_page| {
            const counts = std.mem.indexOf(u8, query, "count") != null;
            if (counts and after_a_page) continue;
            var qa = std.heap.ArenaAllocator.init(testing.allocator);
            defer qa.deinit();
            var stream = try harness.openStream(&h, testing.allocator, &qa, query);
            defer stream.deinit();
            if (after_a_page) {
                var page = try stream.buildNextPage(testing.allocator, 10);
                defer page.result.deinit(testing.allocator);
                try testing.expect(!page.final);
            }
            var gone = std.atomic.Value(bool).init(true);
            switch (cut) {
                .deadline => stream.deadline_mono_ns = 1,
                .cancel => stream.cancel_token = &gone,
            }
            var page = stream.buildNextPage(testing.allocator, 10) catch continue;
            defer page.result.deinit(testing.allocator);
            std.debug.print("R4-C1: {s}, cut by its {s}: a page of {d} rows, final {}\n", .{ query, @tagName(cut), page.result.rows.len, page.final });
            short += 1;
        };
    }
    try testing.expectEqual(@as(usize, 0), short);
}

test "SI-1: a CANCEL ends a scan's wait for the graph's lock" {
    harness.silenceEngineLogs();
    var h = try harness.Harness.init(testing.allocator);
    defer h.deinit();
    try harness.seedMany(&h);
    var qa = std.heap.ArenaAllocator.init(testing.allocator);
    defer qa.deinit();
    var stream = try harness.openStream(&h, testing.allocator, &qa, harness.many_query);
    defer stream.deinit();

    const Reader = struct {
        stream: @TypeOf(&stream),
        statement: read_budget.StatementCancel = .init(.running),
        ended: std.atomic.Value(bool) = .init(false),
        failure: ?anyerror = null,

        fn main(self: *@This()) void {
            read_budget.setStatementCancelSource(&self.statement);
            defer read_budget.setStatementCancelSource(null);
            defer self.ended.store(true, .release);
            var page = self.stream.buildNextPage(testing.allocator, 10) catch |err| {
                self.failure = err;
                return;
            };
            page.result.deinit(testing.allocator);
        }
    };
    var reader: Reader = .{ .stream = &stream };
    const io = std.Io.Threaded.global_single_threaded.io();
    const lock = graph_store.acquireGraphWriteLock(stream.graph_name);
    const thread = std.Thread.spawn(.{}, Reader.main, .{&reader}) catch |err| {
        graph_store.releaseGraphLock(lock);
        return err;
    };
    io.sleep(.fromMilliseconds(200), .awake) catch {};
    const waited = !reader.ended.load(.acquire);
    reader.statement.store(.cancelled, .release);
    var ms: usize = 0;
    while (!reader.ended.load(.acquire) and ms < 5000) : (ms += 10) io.sleep(.fromMilliseconds(10), .awake) catch {};
    const ended = reader.ended.load(.acquire);
    graph_store.releaseGraphLock(lock);
    thread.join();
    try testing.expect(waited);
    try testing.expect(ended);
    try testing.expectEqual(@as(?anyerror, error.ReadQueryCancelled), reader.failure);
}

// CANARY: REQ=REQ-AUDIT-M1-SCAN-LOCK-WAIT-LIMIT; FEATURE="NodeScanStream"; ASPECT=Deadline; STATUS=TESTED; TEST=tests/test_audit_merge_reads.zig; OWNER=transport; UPDATED=2026-12-23
test "a scan that waits for the graph's lock ends at its time limit" {
    harness.silenceEngineLogs();
    var h = try harness.Harness.init(testing.allocator);
    defer h.deinit();
    try harness.seedMany(&h);
    const io = std.Io.Threaded.global_single_threaded.io();
    const Reader = struct {
        stream: *geode.node_scan_stream.NodeScanStream,
        ended_ns: std.atomic.Value(u64) = .init(0),
        failure: ?anyerror = null,

        fn main(self: *@This()) void {
            defer self.ended_ns.store(read_budget.monoNs(), .release);
            var page = self.stream.buildNextPage(testing.allocator, 10) catch |err| {
                self.failure = err;
                return;
            };
            page.result.deinit(testing.allocator);
        }
    };
    var late: usize = 0;
    // The two shapes wait in two places.
    for ([_][]const u8{ harness.many_query, "MATCH (n:M) WHERE n.i >= 0 RETURN count(n)" }) |query| {
        var qa = std.heap.ArenaAllocator.init(testing.allocator);
        defer qa.deinit();
        var stream = try harness.openStream(&h, testing.allocator, &qa, query);
        defer stream.deinit();
        var reader: Reader = .{ .stream = &stream };
        const lock = graph_store.acquireGraphWriteLock(stream.graph_name);
        const start = read_budget.monoNs();
        stream.deadline_mono_ns = start + 300 * std.time.ns_per_ms;
        const thread = std.Thread.spawn(.{}, Reader.main, .{&reader}) catch |err| {
            graph_store.releaseGraphLock(lock);
            return err;
        };
        var ms: usize = 0;
        while (reader.ended_ns.load(.acquire) == 0 and ms < 4000) : (ms += 10) io.sleep(.fromMilliseconds(10), .awake) catch {};
        graph_store.releaseGraphLock(lock);
        thread.join();
        const waited_ms = (reader.ended_ns.load(.acquire) - start) / std.time.ns_per_ms;
        std.debug.print("M1: {s}: limit 300 ms, waited {d} ms, {?}\n", .{ query, waited_ms, reader.failure });
        if (waited_ms < 300 or waited_ms > 2000) late += 1;
        try testing.expectEqual(@as(?anyerror, error.ReadQueryTimeout), reader.failure);
    }
    try testing.expectEqual(@as(usize, 0), late);
}

/// What a request's thread tells its scans with, on both transports.
const Source = enum { client_gone, stall, statement };

const CancelHook = struct {
    var source: Source = .client_gone;
    var gone: std.atomic.Value(bool) = .init(false);
    var stalled: std.atomic.Value(bool) = .init(false);
    var statement: read_budget.StatementCancel = .init(.running);

    fn fire() void {
        switch (source) {
            .client_gone => gone.store(true, .release),
            .stall => stalled.store(true, .release),
            .statement => statement.store(.cancelled, .release),
        }
    }
};

// CANARY: REQ=REQ-AUDIT-M5-SCAN-CANCEL; FEATURE="NodeScanStream"; ASPECT=RequestCancelSources; STATUS=TESTED; TEST=tests/test_audit_merge_reads.zig; OWNER=transport; UPDATED=2026-12-23
test "a CANCEL, a disconnect and a shutdown stop a scan that is running" {
    harness.silenceEngineLogs();
    var h = try harness.Harness.init(testing.allocator);
    defer h.deinit();
    // More than one lock batch (512).
    for (0..6) |_| try h.seed(&.{"FOR i IN range(1, 200) CREATE (:M {i: i})"});
    read_budget.setStreamCancelSource(&CancelHook.gone);
    defer read_budget.setStreamCancelSource(null);
    read_budget.setWatchdogCancelSource(&CancelHook.stalled);
    defer read_budget.setWatchdogCancelSource(null);
    read_budget.setStatementCancelSource(&CancelHook.statement);
    defer read_budget.setStatementCancelSource(null);
    geode.node_scan_stream.test_between_batches = CancelHook.fire;
    defer geode.node_scan_stream.test_between_batches = null;
    var went_on: usize = 0;
    for ([_][]const u8{ "MATCH (n:M) RETURN n.i", "MATCH (n:M) WHERE n.i >= 0 RETURN count(n)" }) |query| {
        for (std.enums.values(Source)) |source| {
            CancelHook.source = source;
            CancelHook.gone.store(false, .release);
            CancelHook.stalled.store(false, .release);
            CancelHook.statement.store(.running, .release);
            var qa = std.heap.ArenaAllocator.init(testing.allocator);
            defer qa.deinit();
            // As the gRPC handler leaves it: no token of the scan's own.
            var stream = try harness.openStream(&h, testing.allocator, &qa, query);
            defer stream.deinit();
            try testing.expect(stream.cancel_token == null);
            var page = stream.buildNextPage(testing.allocator, 5000) catch |err| {
                try testing.expectEqual(error.ReadQueryCancelled, err);
                try testing.expect(source != .stall);
                continue;
            };
            defer page.result.deinit(testing.allocator);
            // A client that reads a long result sends nothing: no stall.
            if (source == .stall) continue;
            std.debug.print("M5: {s}: {s} did not stop it: {d} rows, final {}\n", .{ query, @tagName(source), page.result.rows.len, page.final });
            went_on += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), went_on);
}
