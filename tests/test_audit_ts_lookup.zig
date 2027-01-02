// SPDX-License-Identifier: Apache-2.0
//! Point lookups on a durable series end, whatever timestamp is asked for. A
//! lookup that does not end holds the server-wide store lock, so each test ends
//! the process itself after a deadline.
//!
//! CANARY: REQ=REQ-TS-LOOKUP-BOUND-001; FEATURE="TimeSeriesLookup"; ASPECT=Termination; STATUS=TESTED; TEST=tests/test_audit_ts_lookup.zig; OWNER=timeseries; UPDATED=2026-12-22

const std = @import("std");
const geode = @import("geode");
const ts = geode.timeseries;
const read_budget = geode.read_budget;

const max = std.math.maxInt(i64);
const min = std.math.minInt(i64);

const Deadline = struct {
    done: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    fn start(self: *Deadline) !void {
        self.thread = try std.Thread.spawn(.{}, watch, .{self});
    }
    fn watch(self: *Deadline) void {
        for (0..2_000) |_| {
            if (self.done.load(.acquire)) return;
            std.testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        std.debug.print("a time-series lookup did not end within 20 s\n", .{});
        std.process.exit(1);
    }
    fn stop(self: *Deadline) void {
        self.done.store(true, .release);
        self.thread.join();
    }
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    buf: [128]u8 = undefined,
    store: ts.Store,
    deadline: Deadline = .{},

    fn init(self: *Fixture, config: ts.StoreConfig) !void {
        self.tmp = std.testing.tmpDir(.{});
        self.deadline = .{};
        var c = config;
        c.data_dir = try std.fmt.bufPrint(&self.buf, ".zig-cache/tmp/{s}", .{&self.tmp.sub_path});
        self.store = try ts.Store.initWithConfig(std.testing.allocator, c);
        try self.deadline.start();
    }
    fn deinit(self: *Fixture) void {
        self.deadline.stop();
        self.store.deinit();
        self.tmp.cleanup();
    }
};

const key = ts.SeriesKey{ .device_id = 1, .metric = "x" };

fn expectAt(found: ?ts.Point, want: ?i64) !void {
    try std.testing.expectEqual(want, if (found) |p| @as(?i64, p.ts) else null);
}

test "a lookup before the first point ends, and finds the ends of a series" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    try f.store.insertMany(key, &.{ .{ .ts = 1000, .value = 1 }, .{ .ts = 2000, .value = 2 } });

    // Twice: the first backward lookup of a series takes another path.
    for (0..2) |_| {
        try expectAt(try f.store.pointAt(key, 500), null);
        try expectAt(try f.store.pointAt(key, 0), null);
        try expectAt(try f.store.pointAt(key, min), null);
        try expectAt(try f.store.pointAt(key, 1000), 1000);
        try expectAt(try f.store.pointAt(key, 1999), 1000);
        try expectAt(try f.store.pointAt(key, 2000), 2000);
        try expectAt(try f.store.pointAt(key, max), 2000);
        try expectAt(try f.store.pointFrom(key, min), 1000);
        try expectAt(try f.store.pointFrom(key, -max), 1000);
        try expectAt(try f.store.pointFrom(key, 1000), 1000);
        try expectAt(try f.store.pointFrom(key, 2000), 2000);
        try expectAt(try f.store.pointFrom(key, 2001), null);
        try expectAt(try f.store.pointFrom(key, max), null);
        try expectAt(try f.store.last(key), 2000);
    }
}

test "a lookup of a series at the i64 limits ends" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    // What a store written before timestamps were bounded can hold.
    try f.store.engine.?.appendPoints(f.store.hashKey(key), &.{ .{ .ts = min, .value = 1 }, .{ .ts = max, .value = 2 } });
    try expectAt(try f.store.pointAt(key, min), min);
    try expectAt(try f.store.pointAt(key, max - 1), min);
    try expectAt(try f.store.last(key), max);
    try expectAt(try f.store.pointFrom(key, min + 1), max);
}

test "a lookup of an empty series ends" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    try expectAt(try f.store.last(key), null);
    try expectAt(try f.store.pointAt(key, 0), null);
    try expectAt(try f.store.pointAt(key, min), null);
    try expectAt(try f.store.pointFrom(key, min), null);
    try expectAt(try f.store.pointFrom(key, -max), null);
}

test "a lookup of a fully pruned series ends" {
    var f: Fixture = undefined;
    try f.init(.{ .retention_max_age_ms = 1000, .retention_now_override = 1_000_000 });
    defer f.deinit();
    try f.store.insertMany(key, &.{.{ .ts = 10, .value = 1 }});
    try expectAt(try f.store.last(key), 10);
    _ = try f.store.runRetention();
    try expectAt(try f.store.last(key), null);
    try expectAt(try f.store.pointAt(key, max), null);
    try expectAt(try f.store.pointFrom(key, -max), null);
}

test "a lookup is cancelled, and its memory is charged to the read scope" {
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    const pts = try std.testing.allocator.alloc(ts.Point, 10_000);
    defer std.testing.allocator.free(pts);
    for (pts, 0..) |*p, i| p.* = .{ .ts = @intCast(i), .value = 1 };
    try f.store.insertMany(key, pts);

    {
        var flag = std.atomic.Value(bool).init(true);
        read_budget.setStreamCancelSource(&flag);
        defer read_budget.setStreamCancelSource(null);
        var scope = read_budget.Scope.init();
        read_budget.beginScope(&scope);
        defer read_budget.endScope(&scope);
        try std.testing.expectError(error.ReadQueryCancelled, f.store.pointAt(key, -1));
        try std.testing.expectError(error.ReadQueryCancelled, f.store.pointFrom(key, 0));
    }
    read_budget.setBudgetBytesForTest(16 * 1024);
    defer read_budget.setBudgetBytesForTest(0);
    for ([_]bool{ false, true }) |forward| {
        var scope = read_budget.Scope.init();
        read_budget.beginScope(&scope);
        defer read_budget.endScope(&scope);
        const got = if (forward) f.store.pointFrom(key, 0) else f.store.last(key);
        if (got) |_| return error.NotCharged else |_| try std.testing.expect(scope.exceeded);
    }
}
