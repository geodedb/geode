//! Audit PS-1, PS-4, PS-5, TSQ-1, TSQ-2: time-series query work is bounded,
//! points are copied under the store lock, and a durable store keeps no
//! series cache.
const std = @import("std");
const geode = @import("geode");
const execution = geode.execution;
const eval = geode.eval;
const ts = geode.timeseries;
const ts_gql = geode.timeseries_gql;

const Store = ts.Store;
const max = std.math.maxInt(i64);
const min = std.math.minInt(i64);

/// The arena is the per-request allocator the scalar functions expect.
fn runQuery(arena: std.mem.Allocator, query: []const u8) !execution.ExecutionResult {
    var parsed = try geode.parseGql(query, arena);
    defer parsed.deinit();
    const catalog = try execution.ensureCatalogInstance(std.testing.allocator);
    defer execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    return execution.executeStatementWithContext(arena, parsed.program.statements[0], .{ .catalog = catalog });
}

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    store: Store,

    fn init(self: *Fixture, store: Store) void {
        self.* = .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .store = store };
        eval.setGlobalTimeseriesStore(&self.store);
    }

    fn deinit(self: *Fixture) void {
        eval.setGlobalTimeseriesStore(null);
        self.store.deinit();
        self.arena.deinit();
    }

    fn query(self: *Fixture, q: []const u8) !execution.ExecutionResult {
        return runQuery(self.arena.allocator(), q);
    }
};

fn durableStore(tmp: *std.testing.TmpDir, buf: []u8) !Store {
    const dir = try std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    return Store.initWithConfig(std.testing.allocator, .{ .data_dir = dir });
}

test "ts durable: no series is cached, and reads come from the engine" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    var f: Fixture = undefined;
    f.init(try durableStore(&tmp, &buf));
    defer f.deinit();

    const missing = try f.query("RETURN timeseries.value(1, 'nope', 0) AS v");
    try std.testing.expect(missing.rows[0][0] == .Null);
    try std.testing.expectEqual(@as(u32, 0), f.store.series_cache.count());

    const key = ts.SeriesKey{ .device_id = 1, .metric = "m" };
    try f.store.insertMany(key, &.{ .{ .ts = -20, .value = 1 }, .{ .ts = -10, .value = 2 } });
    try std.testing.expectEqual(@as(u32, 0), f.store.series_cache.count());
    try f.store.flush();

    const all = try f.store.queryRange(key, min, max, std.testing.allocator);
    defer std.testing.allocator.free(all);
    try std.testing.expectEqual(@as(usize, 2), all.len);
    try std.testing.expectEqual(@as(i64, 2), (try f.store.last(key)).?.value);
    try std.testing.expectEqual(@as(i64, 1), (try f.store.valueBefore(key, -10)).?.value);
    try std.testing.expect((try f.store.valueBefore(key, min)) == null);
    const at = try f.query("RETURN timeseries.value(1, 'm', -15) AS v");
    try std.testing.expectEqual(@as(i64, 1), at.rows[0][0].Int);
}

test "ts durable: a refused engine write stores nothing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    var f: Fixture = undefined;
    f.init(try durableStore(&tmp, &buf));
    defer f.deinit();

    // One point over the engine's append batch limit.
    const pts = try std.testing.allocator.alloc(ts.Point, 16_385);
    defer std.testing.allocator.free(pts);
    for (pts, 0..) |*p, i| p.* = .{ .ts = @intCast(i), .value = 1 };
    const key = ts.SeriesKey{ .device_id = 1, .metric = "big" };

    try std.testing.expectError(error.BatchTooLarge, f.store.insertMany(key, pts));
    try std.testing.expectEqual(@as(u32, 0), f.store.series_cache.count());
    try std.testing.expect((try f.store.last(key)) == null);
}

test "ts: stepCount bounds the rows of one query" {
    if (!@hasDecl(ts, "stepCount")) return error.NoRowBound;
    try std.testing.expectError(error.InvalidInterval, ts.stepCount(0, 10, 0));
    try std.testing.expectError(error.InvalidInterval, ts.stepCount(0, 10, -1));
    try std.testing.expectError(error.TooManyRows, ts.stepCount(min, max, 1));
    try std.testing.expectError(error.TooManyRows, ts.stepCount(0, 1_000_001, 1));
    try std.testing.expectEqual(@as(usize, 1_000_000), try ts.stepCount(0, 1_000_000, 1));
    try std.testing.expectEqual(@as(usize, 2), try ts.stepCount(max - 7, max, 5));
    try std.testing.expectEqual(@as(usize, 0), try ts.stepCount(10, 0, 1));
}

test "ts gql: unbounded or invalid widths are refused" {
    // Without the bound these never return, so they do not run without it.
    if (!@hasDecl(ts, "stepCount")) return error.NoRowBound;
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();
    try f.store.insertMany(.{ .device_id = 1, .metric = "m" }, &.{ .{ .ts = 0, .value = 1 }, .{ .ts = max, .value = 2 } });

    const refused = [_][]const u8{
        "CALL geode.ts.bucket_avg(1, 'm', 0, 10, 0)",
        "CALL geode.ts.bucket_avg(1, 'm', 0, 10, -1)",
        "CALL geode.ts.bucket_avg(1, 'm', 0, 9223372036854775807, 1)",
        "CALL geode.ts.sample_by(1, 'm', 0, 0, 10, 'avg')",
        "CALL geode.ts.sample_by(1, 'm', -1, 0, 10, 'avg')",
        "CALL geode.ts.sample_by(1, 'm', 1, 0, 9223372036854775807, 'avg')",
        "RETURN timeseries.time_bucket(1, 'm', 0, 0, 10)",
        "RETURN timeseries.time_bucket(1, 'm', -1000, 0, 10)",
        "RETURN timeseries.time_bucket(1, 'm', 1000, 0, 9223372036854775807)",
        "RETURN timeseries.sample_by(1, 'm', 0, 0, 10, 'avg')",
        "RETURN timeseries.sample_by(1, 'm', -1, 0, 10, 'avg')",
        "RETURN timeseries.sample_by(1, 'm', 1, 0, 9223372036854775807, 'avg')",
        "RETURN timeseries.moving_avg(1, 'm', 10, 1)",
    };
    for (refused) |q| {
        errdefer std.debug.print("query: {s}\n", .{q});
        try std.testing.expectError(error.InvalidArgs, f.query(q));
    }
}

test "ts gql: buckets and sums at the i64 limit" {
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();
    try f.store.insertMany(.{ .device_id = 1, .metric = "m" }, &.{
        .{ .ts = max - 6, .value = 4 },
        .{ .ts = max - 1, .value = 6 },
    });
    try f.store.insertMany(.{ .device_id = 1, .metric = "big" }, &.{ .{ .ts = 1, .value = max }, .{ .ts = 2, .value = max } });

    const r = try f.query("CALL geode.ts.bucket_avg(1, 'm', 9223372036854775800, 9223372036854775807, 5)");
    try std.testing.expectEqual(@as(usize, 2), r.rows.len);
    try std.testing.expectEqual(@as(i64, max - 7), r.rows[0][0].Int);
    try std.testing.expectEqual(@as(i64, 4), r.rows[0][1].Int);
    try std.testing.expectEqual(@as(i64, max - 2), r.rows[1][0].Int);
    try std.testing.expectEqual(@as(i64, 6), r.rows[1][1].Int);

    try std.testing.expectError(error.InvalidArgs, f.query("CALL geode.ts.sample_by(1, 'big', 10, 0, 10, 'sum')"));
    try std.testing.expectError(error.InvalidArgs, f.query("RETURN timeseries.sample_by(1, 'big', 10, 0, 10, 'sum')"));
    const avg = try f.query("CALL geode.ts.sample_by(1, 'big', 10, 0, 10, 'avg')");
    try std.testing.expectEqual(@as(i64, max), avg.rows[0][1].Int);
}

test "ts gql: series functions at both i64 limits" {
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();
    try f.store.insertMany(.{ .device_id = 1, .metric = "wide" }, &.{ .{ .ts = min, .value = min }, .{ .ts = max, .value = max } });
    try f.store.insertMany(.{ .device_id = 1, .metric = "top" }, &.{ .{ .ts = max - 2, .value = max }, .{ .ts = max, .value = max } });
    try f.store.insertMany(.{ .device_id = 1, .metric = "bottom" }, &.{ .{ .ts = min, .value = min }, .{ .ts = min + 2, .value = min } });

    for ([_][]const u8{
        "RETURN timeseries.moving_avg(1, 'top', 10, 1)",
        "RETURN timeseries.moving_avg(1, 'bottom', 10, 1)",
        "RETURN timeseries.moving_avg(1, 'wide', 9223372036854775807, 9223372036854775807)",
        "RETURN timeseries.rate(1, 'wide', 1000)",
        "RETURN timeseries.derivative(1, 'wide', 1)",
        "RETURN timeseries.interpolate(1, 'wide', 0, 'linear')",
        "RETURN timeseries.interpolate(1, 'wide', 0, 'nearest')",
    }) |q| {
        errdefer std.debug.print("query: {s}\n", .{q});
        const r = try f.query(q);
        try std.testing.expectEqual(@as(usize, 1), r.rows.len);
    }
}

fn insertLoop(store: *Store, done: *std.atomic.Value(bool), failed: *std.atomic.Value(bool)) void {
    defer done.store(true, .release);
    var i: i64 = 0;
    while (i < 20_000) : (i += 1) {
        store.insertMany(.{ .device_id = 9, .metric = "hot" }, &.{.{ .ts = i, .value = i }}) catch {
            failed.store(true, .release);
            return;
        };
    }
}

test "ts gql: reads during concurrent inserts" {
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();
    try f.store.insertMany(.{ .device_id = 9, .metric = "hot" }, &.{.{ .ts = -1, .value = -1 }});

    var done = std.atomic.Value(bool).init(false);
    var failed = std.atomic.Value(bool).init(false);
    const writer = try std.Thread.spawn(.{}, insertLoop, .{ &f.store, &done, &failed });
    var joined = false;
    defer if (!joined) writer.join();
    while (!done.load(.acquire)) {
        _ = f.arena.reset(.retain_capacity);
        // z_normalize reads through extractF64FromSeries.
        _ = try f.query("RETURN timeseries.z_normalize(9, 'hot', 0, 100)");
        const at = try f.query("RETURN timeseries.value_at(9, 'hot', -1)");
        try std.testing.expectEqual(@as(usize, 1), at.rows.len);
    }
    writer.join();
    joined = true;
    try std.testing.expect(!failed.load(.acquire));
}

// QR-1: an argument must not decide how long the server computes. The larger
// reach runs first so that, without the bound, the test fails before the
// unbounded one.
test "QR-1 ts gql: a dtw_shape reach beyond the inputs is refused" {
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();

    try std.testing.expectError(error.InvalidArgs, f.query("RETURN timeseries.dtw_shape([1,2], [1,2], 10000000) AS x"));
    try std.testing.expectError(error.InvalidArgs, f.query("RETURN timeseries.dtw_shape([1,2], [1,2], 9223372036854775807) AS x"));
    try std.testing.expectError(error.InvalidArgs, f.query("RETURN timeseries.dtw_shape([1,2], [1,2], 3) AS x"));
    const ok = try f.query("RETURN timeseries.dtw_shape([1,2], [1,2], 2) AS x");
    try std.testing.expect(ok.rows[0][0] == .Double);
}

test "QR-1 ts gql: quadratic functions over too much input are refused" {
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();

    // 10,001 x 10,001 is just over the limit of 100,000,000 cells.
    const pts = try std.testing.allocator.alloc(ts.Point, 10_001);
    defer std.testing.allocator.free(pts);
    for (pts, 0..) |*p, i| p.* = .{ .ts = @intCast(i), .value = @intCast(i % 7) };
    try f.store.insertMany(.{ .device_id = 1, .metric = "long" }, pts);

    for ([_][]const u8{
        "RETURN timeseries.dtw(range(1, 10002), range(1, 10002), 1) AS x",
        "RETURN timeseries.dtw_derivative(range(1, 10003), range(1, 10003), 1) AS x",
        "RETURN timeseries.dtw_open_end(range(1, 10002), range(1, 10002)) AS x",
        "RETURN timeseries.dtw_soft(range(1, 10002), range(1, 10002), 1.0) AS x",
        "RETURN timeseries.dtw_shape(range(1, 1000), range(1, 1000), 200) AS x",
        "RETURN timeseries.matrix_profile(1, 'long', 0, 20000, 4) AS x",
        "RETURN timeseries.change_points(1, 'long', 0, 20000, 1.0e300, 1) AS x",
    }) |q| {
        errdefer std.debug.print("query: {s}\n", .{q});
        try std.testing.expectError(error.InvalidArgs, f.query(q));
    }
}

// QR-2: the points themselves can be extreme, whatever the parameters are.
fn expectAnswered(f: *Fixture, inserts: []const []const u8, q: []const u8) !void {
    for (inserts) |i| _ = try f.query(i);
    const r = try f.query(q);
    try std.testing.expectEqual(@as(usize, 1), r.rows.len);
}

const far_values = [_][]const u8{
    "CALL geode.ts.insert(71, 'a', 1, 9223372036854775807)",
    "CALL geode.ts.insert(71, 'a', 2, -9223372036854775807)",
};
const far_times = [_][]const u8{
    "CALL geode.ts.insert(72, 'a', -9223372036854775807, 1)",
    "CALL geode.ts.insert(72, 'a', 9223372036854775807, 2)",
};

test "QR-2 ts gql: rate over extreme stored values" {
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();
    try expectAnswered(&f, &far_values, "RETURN timeseries.rate(71, 'a', 1000)");
}

test "QR-2 ts gql: rate over extreme stored timestamps" {
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();
    try expectAnswered(&f, &far_times, "RETURN timeseries.rate(72, 'a', 1000)");
}

test "QR-2 ts gql: moving_avg at an extreme stored timestamp" {
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();
    try expectAnswered(&f, far_times[0..1], "RETURN timeseries.moving_avg(72, 'a', 10, 9223372036854775807)");
}

test "QR-2 ts gql: derivative over extreme stored timestamps" {
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();
    try expectAnswered(&f, &far_times, "RETURN timeseries.derivative(72, 'a', 1)");
}

test "QR-2 ts gql: linear interpolate over extreme stored timestamps" {
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();
    try expectAnswered(&f, &far_times, "RETURN timeseries.interpolate(72, 'a', 0, 'linear')");
}

test "QR-2 ts gql: nearest interpolate over extreme stored timestamps" {
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();
    try expectAnswered(&f, &far_times, "RETURN timeseries.interpolate(72, 'a', 5, 'nearest')");
}

// I1: a point lookup must not read the whole series under the store lock.
test "I1 ts durable: a lookup reads a window of the series, not all of it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    var f: Fixture = undefined;
    f.init(try durableStore(&tmp, &buf));
    defer f.deinit();

    const key = ts.SeriesKey{ .device_id = 1, .metric = "m" };
    const pts = try std.testing.allocator.alloc(ts.Point, 10_000);
    defer std.testing.allocator.free(pts);
    for (0..2) |batch| {
        for (pts, 0..) |*p, i| {
            const at: i64 = @intCast(batch * pts.len + i);
            p.* = .{ .ts = at, .value = at };
        }
        try f.store.insertMany(key, pts);
    }
    try f.store.flush();
    // The first lookup of a series may read all of it to learn where it ends.
    _ = try f.store.last(key);

    const lookups = [_][]const u8{
        "RETURN timeseries.value(1, 'm', 15000) AS v",
        "RETURN timeseries.value(1, 'm', 9223372036854775807) AS v",
        "RETURN timeseries.value_at(1, 'm', 15000) AS v",
        "RETURN timeseries.last_value(1, 'm') AS v",
        "CALL geode.ts.last(1, 'm')",
        "RETURN timeseries.interpolate(1, 'm', 15000, 'linear') AS v",
        "RETURN timeseries.z_normalize(1, 'm', 100, 199) AS v",
    };
    var over: usize = 0;
    for (lookups) |q| {
        const before = f.store.engine.?.stats().query_points_returned;
        _ = try f.query(q);
        const read = f.store.engine.?.stats().query_points_returned - before;
        if (read > 5_000) {
            std.debug.print("{s}: read {d} points\n", .{ q, read });
            over += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), over);

    const at = try f.query("RETURN timeseries.value(1, 'm', 15000) AS v");
    try std.testing.expectEqual(@as(i64, 15000), at.rows[0][0].Int);
    const none = try f.query("RETURN timeseries.value(1, 'm', -1) AS v");
    try std.testing.expect(none.rows[0][0] == .Null);
    try std.testing.expectEqual(@as(i64, 19999), (try f.store.last(key)).?.value);
    // An older point does not become the last; a newer one does.
    try f.store.insertMany(key, &.{.{ .ts = -5_000_000, .value = -5 }});
    try std.testing.expectEqual(@as(i64, 19999), (try f.store.last(key)).?.value);
    try f.store.insertMany(key, &.{.{ .ts = 5_000_000, .value = 7 }});
    try std.testing.expectEqual(@as(i64, 7), (try f.store.last(key)).?.value);
    // Lookups across gaps wider than the first window.
    const gap = try f.query("RETURN timeseries.value(1, 'm', 4000000) AS v");
    try std.testing.expectEqual(@as(i64, 19999), gap.rows[0][0].Int);
    const low = try f.query("RETURN timeseries.value(1, 'm', -1) AS v");
    try std.testing.expectEqual(@as(i64, -5), low.rows[0][0].Int);
}

/// Inserts in-range points, enough to move the series, at every allocation made
/// while the store is not locked, so a reader that sizes its result and then
/// fills it from the live series reads freed memory.
const Injector = struct {
    store: *Store,
    key: ts.SeriesKey,
    next: i64 = 0,

    fn allocator(self: *Injector) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Injector = @ptrCast(@alignCast(ctx));
        if (self.store.store_mutex.tryLock()) {
            self.store.store_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
            var burst: [4096]ts.Point = undefined;
            for (&burst) |*p| {
                self.next += 1;
                p.* = .{ .ts = @mod(self.next, 400), .value = 1 };
            }
            self.store.insertMany(self.key, &burst) catch @panic("insert failed");
        }
        return std.testing.allocator.rawAlloc(len, alignment, ra);
    }
    fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        return std.testing.allocator.rawResize(memory, alignment, len, ra);
    }
    fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        return std.testing.allocator.rawRemap(memory, alignment, len, ra);
    }
    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        std.testing.allocator.rawFree(memory, alignment, ra);
    }
};

test "M2 ts: a point inserted while a series is extracted does not overrun the result" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const key = ts.SeriesKey{ .device_id = 1, .metric = "m" };
    try store.insertMany(key, &.{.{ .ts = 500, .value = 7 }});
    var injector = Injector{ .store = &store, .key = key };
    const values = try ts_gql.extractF64FromSeries(&store, key, 0, 1000, injector.allocator());
    defer std.testing.allocator.free(values);
    try std.testing.expect(injector.next >= 4096);
    try std.testing.expectEqualSlices(f64, &.{7}, values);
}

test "I2 ts gql: a DTW matrix above 33,554,432 cells is refused, not NULL" {
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();
    const refused = [_][]const u8{
        "RETURN timeseries.dtw(range(0,5800), range(0,5800), 0)",
        "RETURN timeseries.dtw_derivative(range(0,5802), range(0,5802), 0)",
        "RETURN timeseries.dtw_open_end(range(0,5800), range(0,5800))",
        "RETURN timeseries.dtw_shape(range(0,5800), range(0,5800), 1)",
    };
    for (refused) |q| try std.testing.expectError(error.InvalidArgs, f.query(q));
}

test "I2 ts gql: an allocation failure in DTW is reported as itself" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const a = failing.allocator();
    const v = [_]f64{ 1, 2, 3 };
    try std.testing.expectError(error.OutOfMemory, ts_gql.executeDTW(a, &v, &v, 0));
    try std.testing.expectError(error.OutOfMemory, ts_gql.executeDTWDerivative(a, &v, &v, 0));
    try std.testing.expectError(error.OutOfMemory, ts_gql.executeDTWOpenEnd(a, &v, &v));
    try std.testing.expectError(error.OutOfMemory, ts_gql.executeDTWShape(a, &v, &v, 1));
    try std.testing.expectError(error.OutOfMemory, ts_gql.executeDTWSoft(a, &v, &v, 1.0));
}

test "I3 ts gql: the scalar forms stop at 100,000 rows, the CALL forms do not" {
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();
    try f.store.insertMany(.{ .device_id = 1, .metric = "m" }, &.{ .{ .ts = 0, .value = 1 }, .{ .ts = 100_000, .value = 2 } });
    const refused = [_][]const u8{
        "RETURN timeseries.sample_by(1, 'm', 1, 0, 100001, 'avg')",
        "RETURN timeseries.time_bucket(1, 'm', 1000, 0, 100001)",
        "RETURN timeseries.moving_avg(1, 'm', 10, 1)",
    };
    for (refused) |q| try std.testing.expectError(error.InvalidArgs, f.query(q));
    const call = try f.query("CALL geode.ts.sample_by(1, 'm', 1, 0, 100001, 'avg')");
    try std.testing.expectEqual(@as(usize, 100_001), call.rows.len);
}

test "I4 ts: a batch over the engine's limit is the caller's argument" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    var f: Fixture = undefined;
    f.init(try durableStore(&tmp, &buf));
    defer f.deinit();
    var q: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer q.deinit();
    try q.writer.writeAll("CALL geode.ts.insert_many(1, 'm', [");
    for (0..16_385) |i| try q.writer.print("{s}[{d},1]", .{ if (i == 0) "" else ",", i });
    try q.writer.writeAll("])");
    try std.testing.expectError(error.InvalidArgs, f.query(q.written()));
}

test "I4 ts: running out of memory on insert is reported as itself" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    var f: Fixture = undefined;
    f.init(Store.init(failing.allocator()));
    defer f.deinit();
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, f.query("CALL geode.ts.insert(1, 'm', 1, 1)"));
}

test "I4 ts: a write the disk refuses is a storage error" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    var f: Fixture = undefined;
    f.init(try durableStore(&tmp, &buf));
    defer f.deinit();

    // No file may grow: the WAL append fails with EFBIG.
    const ignore = std.posix.Sigaction{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.XFSZ, &ignore, null);
    const limit = try std.posix.getrlimit(.FSIZE);
    try std.posix.setrlimit(.FSIZE, .{ .cur = 0, .max = limit.max });
    defer std.posix.setrlimit(.FSIZE, limit) catch {};
    try std.testing.expectError(error.StorageWriteFailed, f.query("CALL geode.ts.insert(1, 'm', 1, 1)"));
}

test "M3 ts durable: an engine read failure is not an empty series" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    var f: Fixture = undefined;
    f.init(try durableStore(&tmp, &buf));
    defer f.deinit();
    try f.store.insertMany(.{ .device_id = 1, .metric = "m" }, &.{.{ .ts = 1, .value = 1 }});
    try f.store.flush();

    const io = std.testing.io;
    var path: [160]u8 = undefined;
    var dir = try std.Io.Dir.cwd().openDir(io, try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/timeseries", .{&tmp.sub_path}), .{ .iterate = true });
    defer dir.close(io);
    var removed: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".tsseg")) continue;
        try dir.deleteFile(io, entry.name);
        removed += 1;
    }
    try std.testing.expect(removed > 0);

    for ([_][]const u8{ "CALL geode.ts.last(1, 'm')", "RETURN timeseries.last_value(1, 'm')" }) |q| {
        if (f.query(q)) |_| {
            std.debug.print("{s}: answered\n", .{q});
            return error.ReadFailureHidden;
        } else |err| try std.testing.expect(err != error.OutOfMemory);
    }
    const nested = "RETURN abs(timeseries.value(1, 'm', 1))";
    try std.testing.expectError(error.Unsupported, f.query(nested));
}

test "M4 ts gql: time_bucket takes a width below one second as one second" {
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();
    try f.store.insertMany(.{ .device_id = 1, .metric = "m" }, &.{ .{ .ts = 0, .value = 1 }, .{ .ts = 1, .value = 2 }, .{ .ts = 2, .value = 3 } });
    for ([_][]const u8{ "RETURN timeseries.time_bucket(1, 'm', 1, 0, 3)", "RETURN timeseries.time_bucket(1, 'm', 999, 0, 3)" }) |q| {
        const res = try f.query(q);
        try std.testing.expectEqual(@as(usize, 3), res.rows[0][0].List.len);
    }
}

test "ts: an interval of zero or less is refused in every entry point" {
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();
    const key = ts.SeriesKey{ .device_id = 1, .metric = "m" };
    try f.store.insertMany(key, &.{ .{ .ts = 0, .value = 1 }, .{ .ts = 10, .value = 2 } });
    for ([_]i64{ 0, -1, min }) |width| {
        try std.testing.expectError(error.InvalidInterval, f.store.sampleBy(key, width, 0, 10, .avg, std.testing.allocator));
        try std.testing.expectError(error.InvalidInterval, f.store.sampleBy(key, width, 10, 0, .avg, std.testing.allocator));
        try std.testing.expectError(error.InvalidInterval, f.store.timeBucketAvg(key, width, 0, 10, std.testing.allocator));
    }
    try std.testing.expectError(error.InvalidArgs, f.query("RETURN timeseries.rate(1, 'm', 0)"));
    try std.testing.expectError(error.InvalidArgs, f.query("RETURN timeseries.rate(1, 'm', -1)"));
}

const read_budget = geode.read_budget;

test "TSQ-2: a cancelled scope stops time-series reads and releases the store" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    for ([_]bool{ false, true }) |durable| {
        var f: Fixture = undefined;
        f.init(if (durable) try durableStore(&tmp, &buf) else Store.init(std.testing.allocator));
        defer f.deinit();
        const key = ts.SeriesKey{ .device_id = 1, .metric = "m" };
        try f.store.insertMany(key, &.{ .{ .ts = 0, .value = 1 }, .{ .ts = 10, .value = 2 }, .{ .ts = 20, .value = 4 } });

        var flag = std.atomic.Value(bool).init(true);
        read_budget.setStreamCancelSource(&flag);
        defer read_budget.setStreamCancelSource(null);
        var scope = read_budget.Scope.init();
        read_budget.beginScope(&scope);
        defer read_budget.endScope(&scope);

        const a = std.testing.allocator;
        try std.testing.expectError(error.ReadQueryCancelled, f.store.queryRange(key, 0, 30, a));
        try std.testing.expectError(error.ReadQueryCancelled, f.store.timeBucketAvg(key, 1, 0, 30, a));
        try std.testing.expectError(error.ReadQueryCancelled, f.store.sampleBy(key, 1, 0, 30, .avg, a));
        if (durable) try std.testing.expectError(error.ReadQueryCancelled, f.store.pointAt(key, 15));

        for ([_][]const u8{
            "CALL geode.ts.range(1, 'm', 0, 30)",
            "CALL geode.ts.bucket_avg(1, 'm', 0, 30, 1)",
            "CALL geode.ts.sample_by(1, 'm', 1, 0, 30, 'avg')",
            "RETURN timeseries.sample_by(1, 'm', 1, 0, 30, 'avg')",
            "RETURN timeseries.time_bucket(1, 'm', 1000, 0, 30)",
            "RETURN timeseries.moving_avg(1, 'm', 10, 1)",
            "RETURN timeseries.rate(1, 'm', 1)",
            "RETURN timeseries.derivative(1, 'm', 1)",
            "RETURN timeseries.z_normalize(1, 'm', 0, 30)",
            "RETURN timeseries.dtw([1,2,3], [1,2,3], 0)",
        }) |q| {
            if (f.query(q)) |_| {
                std.debug.print("{s}: answered\n", .{q});
                return error.NotCancelled;
            } else |err| try std.testing.expectEqual(@as(anyerror, error.ReadQueryCancelled), @as(anyerror, err));
        }
        try std.testing.expect(f.store.store_mutex.tryLock());
        f.store.store_mutex.unlock(std.testing.io);
    }
}

test "TSQ-2: time-series result memory is charged to the read scope" {
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();
    const key = ts.SeriesKey{ .device_id = 1, .metric = "m" };
    const pts = try std.testing.allocator.alloc(ts.Point, 10_000);
    defer std.testing.allocator.free(pts);
    for (pts, 0..) |*p, i| p.* = .{ .ts = @intCast(i), .value = 1 };
    try f.store.insertMany(key, pts);

    // The executor installs its own scope for some statements, inside this one.
    read_budget.setBudgetBytesForTest(16 * 1024);
    defer read_budget.setBudgetBytesForTest(0);

    for ([_][]const u8{
        "CALL geode.ts.range(1, 'm', 0, 10000)",
        "CALL geode.ts.sample_by(1, 'm', 1, 0, 10000, 'avg')",
        "RETURN timeseries.sample_by(1, 'm', 1, 0, 10000, 'avg')",
        "RETURN timeseries.z_normalize(1, 'm', 0, 10000)",
    }) |q| {
        var scope = read_budget.Scope.init();
        read_budget.beginScope(&scope);
        defer read_budget.endScope(&scope);
        if (f.query(q)) |_| {
            std.debug.print("{s}: answered\n", .{q});
            return error.NotCharged;
        } else |err| try std.testing.expectEqual(@as(anyerror, error.ReadQueryBudgetExceeded), @as(anyerror, err));
    }

    read_budget.setBudgetBytesForTest(0);
    const unscoped = try f.query("CALL geode.ts.range(1, 'm', 0, 10000)");
    try std.testing.expectEqual(@as(usize, 10_000), unscoped.rows.len);
}

test "change_points finds the step in a series" {
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();
    const key = ts.SeriesKey{ .device_id = 1, .metric = "step" };
    var pts: [40]ts.Point = undefined;
    for (&pts, 0..) |*p, i| p.* = .{ .ts = @intCast(i), .value = if (i < 20) 0 else 100 };
    try f.store.insertMany(key, &pts);
    const res = try f.query("RETURN timeseries.change_points(1, 'step', 0, 100, 10.0, 2)");
    const found = res.rows[0][0].List;
    try std.testing.expect(found.len >= 1);
    var at_step = false;
    for (found) |cp| at_step = at_step or cp.Int == 20;
    try std.testing.expect(at_step);
}

test "ts gql: an input a function cannot use is refused, not NULL" {
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();
    try f.store.insertMany(.{ .device_id = 1, .metric = "m" }, &.{ .{ .ts = 0, .value = 1 }, .{ .ts = 1, .value = 2 } });
    for ([_][]const u8{
        "RETURN timeseries.matrix_profile(1, 'm', 0, 10, 100)",
        "RETURN timeseries.dtw_shape([1,2,3], [1,2,3], 0)",
        "RETURN timeseries.dtw_soft([1,2,3], [1,2,3], 0.0)",
        "RETURN timeseries.dtw_soft([1,2,3], [1,2,3], -1.0)",
    }) |q| {
        if (f.query(q)) |_| {
            std.debug.print("{s}: answered\n", .{q});
            return error.NotRefused;
        } else |err| try std.testing.expectEqual(@as(anyerror, error.InvalidArgs), @as(anyerror, err));
    }
}

test "ts gql: an analytics failure for lack of memory is reported as itself" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    const a = failing.allocator();
    const v = [_]f64{ 1, 2, 3 };
    // (sbd of short inputs allocates nothing.)
    try std.testing.expectError(error.OutOfMemory, ts_gql.executeCrossCorrelate(a, &v, &v));

    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const key = ts.SeriesKey{ .device_id = 1, .metric = "m" };
    var pts: [40]ts.Point = undefined;
    for (&pts, 0..) |*p, i| p.* = .{ .ts = @intCast(i), .value = @intCast(i % 5) };
    try store.insertMany(key, &pts);
    const calls = [_]ts_gql.TSFunctionParams{
        .{ .change_points = .{ .start_ts = 0, .end_ts = 100, .penalty = 1, .min_size = 2 } },
        .{ .extract_features = .{ .start_ts = 0, .end_ts = 100 } },
        .{ .matrix_profile = .{ .start_ts = 0, .end_ts = 100, .subseq_len = 4 } },
        .{ .z_normalize = .{ .start_ts = 0, .end_ts = 100 } },
    };
    for (calls) |params| {
        const call = ts_gql.TSFunctionCall{ .function_type = params, .series_key = key, .params = params };
        // Fail each allocation in turn until the call has all it needs.
        for (0..64) |fail_index| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var each = std.testing.FailingAllocator.init(arena.allocator(), .{ .fail_index = fail_index });
            const result = ts_gql.executeFunction(&store, call, each.allocator()) catch |err| {
                try std.testing.expectEqual(@as(anyerror, error.OutOfMemory), @as(anyerror, err));
                continue;
            };
            try std.testing.expect(result != .Null);
            break;
        }
    }
}

test "I3 ts gql: no scalar form returns more than 100,000 rows" {
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();
    const pts = try std.testing.allocator.alloc(ts.Point, 100_003);
    defer std.testing.allocator.free(pts);
    for (pts, 0..) |*p, i| p.* = .{ .ts = @intCast(i), .value = 1 };
    try f.store.insertMany(.{ .device_id = 1, .metric = "m" }, pts);
    for ([_][]const u8{
        "RETURN timeseries.rate(1, 'm', 1)",
        "RETURN timeseries.derivative(1, 'm', 1)",
        "RETURN timeseries.z_normalize(1, 'm', 0, 200000)",
    }) |q| {
        if (f.query(q)) |_| {
            std.debug.print("{s}: answered\n", .{q});
            return error.NotRefused;
        } else |err| try std.testing.expectEqual(@as(anyerror, error.InvalidArgs), @as(anyerror, err));
    }
}

test "assign: copying a series is idempotent and completes a partial copy" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    var f: Fixture = undefined;
    f.init(try durableStore(&tmp, &buf));
    defer f.deinit();
    const from = ts.SeriesKey{ .device_id = 1, .metric = "m" };
    const to = ts.SeriesKey{ .device_id = 1, .metric = "m", .id = 0x7c6e_0de5 << 96 | 1 };
    const pts = [_]ts.Point{ .{ .ts = 1, .value = 1 }, .{ .ts = 1, .value = 2 }, .{ .ts = 2, .value = 3 } };
    try f.store.insertMany(from, &pts);
    try f.store.insertMany(to, pts[0..1]);
    try std.testing.expectEqual(@as(u64, 2), try f.store.copySeries(from, to));
    try std.testing.expectEqual(@as(u64, 0), try f.store.copySeries(from, to));
    const got = try f.store.queryRange(to, min, max, std.testing.allocator);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualSlices(ts.Point, &pts, got);
}

test "assign: series without a tenant are counted, in the memtable and in segments" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    var f: Fixture = undefined;
    f.init(try durableStore(&tmp, &buf));
    defer f.deinit();
    const scoped = ts.SeriesKey{ .device_id = 1, .metric = "s", .id = 0x7c6e_0de5 << 96 | 1 };
    try f.store.insertMany(.{ .device_id = 1, .metric = "a" }, &.{.{ .ts = 1, .value = 1 }});
    try f.store.flush();
    try f.store.insertMany(.{ .device_id = 1, .metric = "a" }, &.{.{ .ts = 2, .value = 1 }});
    try f.store.insertMany(.{ .device_id = 2, .metric = "a" }, &.{.{ .ts = 2, .value = 1 }});
    try f.store.insertMany(scoped, &.{.{ .ts = 2, .value = 1 }});
    try std.testing.expectEqual(@as(u64, 2), try f.store.countUnscopedSeries(std.testing.allocator));
}

fn adminQuery(f: *Fixture, query: []const u8) !execution.ExecutionResult {
    const arena = f.arena.allocator();
    var parsed = try geode.parseGql(query, arena);
    defer parsed.deinit();
    const catalog = try execution.ensureCatalogInstance(std.testing.allocator);
    defer execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    return execution.executeStatementWithContext(arena, parsed.program.statements[0], .{ .catalog = catalog, .role = .Admin });
}

test "assign: a tenant that is being dropped is refused" {
    var registry = geode.tenant_registry.TenantRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try registry.create("alpha", null);
    geode.tenant_registry.setGlobalRegistry(&registry);
    defer geode.tenant_registry.setGlobalRegistry(null);
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();
    try f.store.insertMany(.{ .device_id = 1, .metric = "m" }, &.{.{ .ts = 1, .value = 1 }});
    try registry.markDropping("alpha");
    try std.testing.expectError(error.InvalidArgs, adminQuery(&f, "CALL geode.ts.assign(1, 'm', 'alpha', 'default')"));
}

const from_key = ts.SeriesKey{ .device_id = 1, .metric = "m" };
const to_key = ts.SeriesKey{ .device_id = 1, .metric = "m", .id = 0x7c6e_0de5 << 96 | 1 };

fn seed(store: *Store, n: usize) !void {
    const pts = try std.testing.allocator.alloc(ts.Point, n);
    defer std.testing.allocator.free(pts);
    for (pts, 0..) |*p, i| p.* = .{ .ts = @intCast(i * 10), .value = @intCast(i) };
    try store.insertMany(from_key, pts);
}

fn expectSameSeries(store: *Store) !void {
    const a = std.testing.allocator;
    const source = try store.queryRange(from_key, min, max, a);
    defer a.free(source);
    const target = try store.queryRange(to_key, min, max, a);
    defer a.free(target);
    try std.testing.expectEqualSlices(ts.Point, source, target);
}

/// Runs between two windows of a copy, with the store unlocked.
const Between = struct {
    store: *Store,
    calls: usize = 0,
    cancel: ?*std.atomic.Value(bool) = null,

    fn run(ctx: *anyopaque) anyerror!void {
        const self: *Between = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (self.cancel) |flag| return flag.store(true, .release);
        if (self.calls != 2) return;
        // Behind the copy, ahead of it, and one the target already has.
        try self.store.insertMany(from_key, &.{ .{ .ts = -5, .value = 100 }, .{ .ts = 0, .value = 0 }, .{ .ts = 1_000_000, .value = 101 } });
        try self.store.insertMany(to_key, &.{.{ .ts = 1_000_000, .value = 101 }});
    }
};

test "assign: points inserted while a copy runs are neither lost nor doubled" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    for ([_]bool{ false, true }) |durable| {
        var store = if (durable) try durableStore(&tmp, &buf) else Store.init(std.testing.allocator);
        defer store.deinit();
        try seed(&store, 100);
        var between = Between{ .store = &store };
        store.assign_window = 8;
        store.assign_hook = .{ .ctx = &between, .run = Between.run };
        _ = try store.copySeries(from_key, to_key);
        try std.testing.expect(between.calls >= 5);
        try expectSameSeries(&store);
        try std.testing.expectEqual(@as(u64, 0), try store.copySeries(from_key, to_key));
    }
}

test "assign: a cancelled copy stops between windows and is completed by calling again" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    try seed(&store, 100);
    var flag = std.atomic.Value(bool).init(false);
    var between = Between{ .store = &store, .cancel = &flag };
    store.assign_window = 8;
    store.assign_hook = .{ .ctx = &between, .run = Between.run };
    var copied: u64 = 0;
    {
        read_budget.setStreamCancelSource(&flag);
        defer read_budget.setStreamCancelSource(null);
        var scope = read_budget.Scope.init();
        read_budget.beginScope(&scope);
        defer read_budget.endScope(&scope);
        try std.testing.expectError(error.ReadQueryCancelled, store.copySeriesInto(from_key, to_key, &copied));
    }
    try std.testing.expect(copied > 0 and copied < 100);
    store.assign_hook = null;
    try std.testing.expectEqual(100 - copied, try store.copySeries(from_key, to_key));
    try expectSameSeries(&store);
}

test "assign: a copy is charged one window at a time" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    try seed(&store, 20_000);
    store.assign_window = 256;
    read_budget.setBudgetBytesForTest(128 * 1024);
    defer read_budget.setBudgetBytesForTest(0);
    var scope = read_budget.Scope.init();
    read_budget.beginScope(&scope);
    defer read_budget.endScope(&scope);
    try std.testing.expectEqual(@as(u64, 20_000), try store.copySeries(from_key, to_key));
}

fn killSelf(_: *anyopaque) anyerror!void {
    _ = std.c.kill(std.c.getpid(), .KILL);
}

test "assign: a copy killed in the middle is completed by calling again" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    {
        var store = try durableStore(&tmp, &buf);
        defer store.deinit();
        try seed(&store, 1000);
    }
    const pid = std.c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        var store = durableStore(&tmp, &buf) catch std.c._exit(3);
        store.assign_window = 100;
        store.assign_hook = .{ .ctx = &store, .run = killSelf };
        _ = store.copySeries(from_key, to_key) catch std.c._exit(4);
        std.c._exit(2);
    }
    var status: c_int = 0;
    try std.testing.expectEqual(pid, std.c.waitpid(pid, &status, 0));
    try std.testing.expectEqual(@as(c_int, 9), status & 0x7f);

    var store = try durableStore(&tmp, &buf);
    defer store.deinit();
    const partial = try store.queryRange(to_key, min, max, std.testing.allocator);
    defer std.testing.allocator.free(partial);
    try std.testing.expect(partial.len > 0 and partial.len < 1000);
    try std.testing.expectEqual(@as(u64, 1000 - partial.len), try store.copySeries(from_key, to_key));
    try expectSameSeries(&store);
}

test "assign: a read failure is not reported as a failed write" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    var f: Fixture = undefined;
    f.init(try durableStore(&tmp, &buf));
    defer f.deinit();
    try f.store.insertMany(.{ .device_id = 1, .metric = "m" }, &.{.{ .ts = 1, .value = 1 }});
    try f.store.flush();

    var registry = geode.tenant_registry.TenantRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try registry.create("alpha", null);
    geode.tenant_registry.setGlobalRegistry(&registry);
    defer geode.tenant_registry.setGlobalRegistry(null);

    const io = std.testing.io;
    var path: [160]u8 = undefined;
    var dir = try std.Io.Dir.cwd().openDir(io, try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/timeseries", .{&tmp.sub_path}), .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".tsseg")) try dir.deleteFile(io, entry.name);
    }
    try std.testing.expectError(error.Unsupported, adminQuery(&f, "CALL geode.ts.assign(1, 'm', 'alpha', 'default')"));
}

test "ts gql: a distance over empty lists is refused" {
    var f: Fixture = undefined;
    f.init(Store.init(std.testing.allocator));
    defer f.deinit();
    for ([_][]const u8{ "RETURN timeseries.dtw([], [], 0)", "RETURN timeseries.sbd([], [])", "RETURN timeseries.cross_correlate([], [])" }) |q| {
        try std.testing.expectError(error.InvalidArgs, f.query(q));
    }
}

test "assign: a durable series larger than the budget is copied a window at a time" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    var store = try durableStore(&tmp, &buf);
    defer store.deinit();
    // Two runs of 100,000 points, 16 bytes each, with a wide gap between them.
    // Under 2^31: the engine's encoder truncates a larger step.
    var batch: [2000]ts.Point = undefined;
    for ([_]i64{ 0, 1_000_000_000 }) |base| {
        for (0..50) |n| {
            for (&batch, 0..) |*p, i| p.* = .{ .ts = base + @as(i64, @intCast((n * batch.len + i) * 10)), .value = @intCast(i) };
            try store.insertMany(from_key, &batch);
        }
    }
    try store.flush();
    store.assign_window = 4096;
    {
        read_budget.setBudgetBytesForTest(1 << 20);
        defer read_budget.setBudgetBytesForTest(0);
        var scope = read_budget.Scope.init();
        read_budget.beginScope(&scope);
        defer read_budget.endScope(&scope);
        try std.testing.expectEqual(@as(u64, 200_000), try store.copySeries(from_key, to_key));
    }
    try expectSameSeries(&store);
}

/// Takes the target of an assign away between two of its windows.
const Retire = struct {
    registry: *geode.tenant_registry.TenantRegistry,
    how: enum { mark_tenant, drop_tenant, recreate_tenant, drop_graph, recreate_graph },
    done: bool = false,

    fn run(ctx: *anyopaque) anyerror!void {
        const self: *Retire = @ptrCast(@alignCast(ctx));
        if (self.done) return;
        self.done = true;
        const graphs = geode.graph_store.getGlobalStore(std.testing.allocator);
        switch (self.how) {
            .mark_tenant => try self.registry.markDropping("alpha"),
            .drop_tenant => try self.registry.drop("alpha"),
            .recreate_tenant => {
                try self.registry.drop("alpha");
                // The registration time has millisecond resolution.
                try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
                try self.registry.create("alpha", null);
            },
            .drop_graph => try graphs.dropGraph("retired"),
            .recreate_graph => {
                try graphs.dropGraph("retired");
                try graphs.createGraph("retired");
            },
        }
    }
};

test "assign: a target dropped between two windows fails the call" {
    inline for (.{ .mark_tenant, .drop_tenant, .recreate_tenant, .drop_graph, .recreate_graph }) |how| {
        var registry = geode.tenant_registry.TenantRegistry.init(std.testing.allocator);
        defer registry.deinit();
        try registry.create("alpha", null);
        geode.tenant_registry.setGlobalRegistry(&registry);
        defer geode.tenant_registry.setGlobalRegistry(null);
        try geode.graph_store.getGlobalStore(std.testing.allocator).createGraph("retired");
        var f: Fixture = undefined;
        f.init(Store.init(std.testing.allocator));
        defer f.deinit();
        try seed(&f.store, 100);
        var retire = Retire{ .registry = &registry, .how = how };
        f.store.assign_window = 8;
        f.store.assign_hook = .{ .ctx = &retire, .run = Retire.run };
        std.testing.expectError(error.InvalidArgs, adminQuery(&f, "CALL geode.ts.assign(1, 'm', 'alpha', 'retired')")) catch |err| {
            std.debug.print("not refused: {s}\n", .{@tagName(how)});
            return err;
        };
        try std.testing.expect(retire.done);
    }
}

test "assign: a point written to the source and the target during a copy is held once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    for ([_]bool{ false, true }) |durable| {
        var store = if (durable) try durableStore(&tmp, &buf) else Store.init(std.testing.allocator);
        defer store.deinit();
        const Both = struct {
            store: *Store,
            calls: usize = 0,

            fn run(ctx: *anyopaque) anyerror!void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                self.calls += 1;
                if (self.calls != 2) return;
                // Behind the copy: one written to both, and one that the
                // source now holds twice.
                try self.store.insertMany(from_key, &.{ .{ .ts = -5, .value = 100 }, .{ .ts = 0, .value = 0 } });
                try self.store.insertMany(to_key, &.{.{ .ts = -5, .value = 100 }});
            }
        };
        var both = Both{ .store = &store };
        try seed(&store, 100);
        store.assign_window = 8;
        store.assign_hook = .{ .ctx = &both, .run = Both.run };
        _ = try store.copySeries(from_key, to_key);
        try std.testing.expect(both.calls >= 2);
        try expectSameSeries(&store);
    }
}

fn unlockLater(store: *Store) void {
    std.Io.sleep(std.testing.io, .fromSeconds(2), .awake) catch {};
    store.assign_mutex.unlock(std.testing.io);
}

test "assign: a call that waits for another assign can be cancelled" {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    try seed(&store, 10);
    store.assign_mutex.lockUncancelable(std.testing.io);
    const other = try std.Thread.spawn(.{}, unlockLater, .{&store});
    defer other.join();
    var flag = std.atomic.Value(bool).init(true);
    read_budget.setStreamCancelSource(&flag);
    defer read_budget.setStreamCancelSource(null);
    var scope = read_budget.Scope.init();
    read_budget.beginScope(&scope);
    defer read_budget.endScope(&scope);
    try std.testing.expectError(error.ReadQueryCancelled, store.copySeries(from_key, to_key));
    // It gave up while the other call still held the lock.
    try std.testing.expect(!store.assign_mutex.tryLock());
}

fn appendAndFlush(store: *Store, done: *std.atomic.Value(bool), failed: *std.atomic.Value(bool)) void {
    var at: i64 = 1;
    while (!done.load(.acquire)) : (at += 16) {
        var pts: [16]ts.Point = undefined;
        for (&pts, 0..) |*p, i| p.* = .{ .ts = at + @as(i64, @intCast(i)), .value = 1 };
        for (1..9) |device| {
            store.insertMany(.{ .device_id = @intCast(device), .metric = "c" }, &pts) catch {
                failed.store(true, .release);
                return;
            };
        }
    }
}

test "assign: series are counted while segments are flushed and compacted" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    // A small memtable, so that appends keep flushing and compacting.
    var store = try Store.initWithConfig(std.testing.allocator, .{ .data_dir = dir, .chunk_config = .{ .max_points_per_chunk = 64 } });
    defer store.deinit();
    for (1..9) |device| try store.insertMany(.{ .device_id = @intCast(device), .metric = "c" }, &.{.{ .ts = 0, .value = 1 }});
    var done = std.atomic.Value(bool).init(false);
    var failed = std.atomic.Value(bool).init(false);
    const writer = try std.Thread.spawn(.{}, appendAndFlush, .{ &store, &done, &failed });
    defer writer.join();
    defer done.store(true, .release);
    for (0..400) |_| try std.testing.expectEqual(@as(u64, 8), try store.countUnscopedSeries(std.testing.allocator));
    try std.testing.expect(!failed.load(.acquire));
}

test "assign: a window the block headers promise and no point falls in is passed over" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    var store = try durableStore(&tmp, &buf);
    defer store.deinit();
    // A block with a gap, and a later block that starts inside the gap.
    var first: [9]ts.Point = undefined;
    for (&first, 0..) |*p, i| p.* = .{ .ts = if (i == 8) 1000 else @intCast(i), .value = @intCast(i) };
    try store.insertMany(from_key, &first);
    try store.flush();
    var second: [11]ts.Point = undefined;
    for (&second, 0..) |*p, i| p.* = .{ .ts = 500 + @as(i64, @intCast(i)), .value = @intCast(i) };
    try store.insertMany(from_key, &second);
    try store.flush();
    store.assign_window = 8;
    try std.testing.expectEqual(@as(u64, 20), try store.copySeries(from_key, to_key));
    try expectSameSeries(&store);
}

test "assign: a block whose points the encoder moved never passes for a full copy" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    var store = try durableStore(&tmp, &buf);
    defer store.deinit();
    // The last step is 64 longer than the one before it, which
    // timeseries-storage 0.2.27 reads back as 64 shorter.
    var pts: [9]ts.Point = undefined;
    for (&pts, 0..) |*p, i| p.* = .{ .ts = if (i == 8) 72 else @intCast(i), .value = @intCast(i) };
    try store.insertMany(from_key, &pts);
    try store.flush();
    store.assign_window = 8;
    if (store.copySeries(from_key, to_key)) |copied| {
        try std.testing.expectEqual(@as(u64, 9), copied);
    } else |err| try std.testing.expectEqual(error.SeriesReadFailed, err);
}

/// A field of the first block header of the first segment, which starts after
/// the 8 bytes of magic.
fn damageHeader(tmp: *std.testing.TmpDir, offset: u64, bytes: []const u8) !void {
    var path: [160]u8 = undefined;
    var file = try std.Io.Dir.cwd().openFile(std.testing.io, try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/timeseries/1.tsseg", .{&tmp.sub_path}), .{ .mode = .read_write });
    defer file.close(std.testing.io);
    try file.writePositionalAll(std.testing.io, bytes, 8 + offset);
}

test "assign: a damaged block header fails the copy" {
    const Damage = struct { name: []const u8, offset: u64, bytes: []const u8 };
    const zero = std.mem.zeroes([8]u8);
    const huge = [_]u8{0xff} ** 4;
    const far = [_]u8{0} ** 6 ++ [_]u8{ 1, 0 };
    for ([_]bool{ false, true }) |encrypted| {
        for ([_]Damage{
            .{ .name = "series id", .offset = 0, .bytes = &huge },
            .{ .name = "min_ts past max_ts", .offset = 16, .bytes = &far },
            .{ .name = "max_ts lowered", .offset = 24, .bytes = &zero },
            // A point the header promises and the block no longer holds.
            .{ .name = "max_ts raised", .offset = 24, .bytes = &std.mem.toBytes(std.mem.nativeToLittle(i64, 600)) },
            .{ .name = "min_ts lowered", .offset = 16, .bytes = &huge ++ &huge },
            .{ .name = "no points", .offset = 32, .bytes = zero[0..4] },
            .{ .name = "too many points", .offset = 32, .bytes = &huge },
        }) |damage| {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var buf: [128]u8 = undefined;
            const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
            var store = try Store.initWithConfig(std.testing.allocator, .{ .data_dir = dir, .encryption_key = if (encrypted) [_]u8{7} ** 32 else null });
            defer store.deinit();
            try seed(&store, 51);
            try store.flush();
            var later: [51]ts.Point = undefined;
            for (&later, 0..) |*p, i| p.* = .{ .ts = 1000 + @as(i64, @intCast(i)), .value = 1 };
            try store.insertMany(from_key, &later);
            try store.flush();
            try damageHeader(&tmp, damage.offset, damage.bytes);
            store.assign_window = 8;
            std.testing.expectError(error.SeriesReadFailed, store.copySeries(from_key, to_key)) catch |err| {
                std.debug.print("{s}, encrypted={}\n", .{ damage.name, encrypted });
                return err;
            };
        }
    }
}

/// How often an assign of 100 points lets go of the store, when `late` points
/// are written behind it on the sixth time.
fn holdsOfCopy(late: []const ts.Point) !usize {
    var store = Store.init(std.testing.allocator);
    defer store.deinit();
    const Holds = struct {
        store: *Store,
        late: []const ts.Point,
        count: usize = 0,

        fn run(ctx: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
            if (self.count == 6) try self.store.insertMany(from_key, self.late);
        }
    };
    var holds = Holds{ .store = &store, .late = late };
    try seed(&store, 100);
    store.assign_window = 8;
    store.assign_hook = .{ .ctx = &holds, .run = Holds.run };
    _ = try store.copySeries(from_key, to_key);
    try expectSameSeries(&store);
    return holds.count;
}

test "assign: each window of late points has a hold of the store to itself" {
    // Three points, each in a window of its own behind the copy.
    const far_apart = [_]ts.Point{ .{ .ts = 1, .value = 1 }, .{ .ts = 151, .value = 1 }, .{ .ts = 301, .value = 1 } };
    try std.testing.expect(try holdsOfCopy(&far_apart) >= try holdsOfCopy(&.{}) + 3);
}

test "series in the memtable being flushed are counted and copied" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    var store = try durableStore(&tmp, &buf);
    defer store.deinit();
    try store.insertMany(.{ .device_id = 1, .metric = "f" }, &.{.{ .ts = 1, .value = 1 }});

    // What the engine looks like while a flush runs.
    const eng = store.engine.?;
    const held = eng.active_mem.load(.acquire);
    const Memtable = std.meta.Child(@TypeOf(held));
    const fresh = try eng.allocator.create(Memtable);
    defer eng.allocator.destroy(fresh);
    fresh.* = Memtable.init(eng.allocator, 1000);
    defer fresh.deinit();
    eng.active_mem.store(fresh, .release);
    eng.flushing_mem = held;
    defer {
        eng.flushing_mem = null;
        eng.active_mem.store(held, .release);
    }
    try std.testing.expectEqual(@as(u64, 1), try store.countUnscopedSeries(std.testing.allocator));
}

// A store written before timestamps were limited can hold one that the flush
// cannot subtract. Copying its series writes nothing.
test "TS-RANGE: assign writes nothing of a series with a timestamp out of range" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [64]u8 = undefined;
    var store = try durableStore(&tmp, &buf);
    defer store.deinit();
    const from = ts.SeriesKey{ .device_id = 1, .metric = "old" };
    const to = ts.SeriesKey{ .device_id = 2, .metric = "old" };
    try store.insertMany(from, &.{.{ .ts = 1, .value = 1 }});
    // Only the engine still takes such a point.
    try store.engine.?.appendPoints(store.hashKey(from), &.{.{ .ts = max, .value = 2 }});
    var copied: u64 = 0;
    try std.testing.expectError(error.TimestampOutOfRange, store.copySeriesInto(from, to, &copied));
    try std.testing.expectEqual(@as(u64, 0), copied);
    const held = try store.queryRange(to, min, max, std.testing.allocator);
    defer std.testing.allocator.free(held);
    try std.testing.expectEqual(@as(usize, 0), held.len);
}

const tde_key = [_]u8{7} ** 32;

fn expectCopyRefusedOrWhole(store: *Store, original: []const ts.Point, target: u32) !void {
    const to = ts.SeriesKey{ .device_id = 1, .metric = "m", .id = 0x7c6e_0de5 << 96 | @as(u128, target) };
    if (store.copySeries(from_key, to)) |_| {
        const got = try store.queryRange(to, min, max, std.testing.allocator);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualSlices(ts.Point, original, got);
    } else |err| try std.testing.expectEqual(error.SeriesReadFailed, err);
}

/// The testing allocator only logs a second free; this one records it.
const FreeCheck = struct {
    live: std.AutoHashMapUnmanaged(usize, void) = .empty,
    mutex: std.Io.Mutex = .init,
    freed_unknown: bool = false,

    fn allocator(self: *FreeCheck) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn lock(ctx: *anyopaque) *FreeCheck {
        const self: *FreeCheck = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(std.testing.io);
        return self;
    }

    fn unlock(self: *FreeCheck) void {
        self.mutex.unlock(std.testing.io);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self = lock(ctx);
        defer self.unlock();
        const got = std.testing.allocator.rawAlloc(len, alignment, ra) orelse return null;
        self.live.put(std.heap.smp_allocator, @intFromPtr(got), {}) catch @panic("out of memory");
        return got;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) bool {
        const self = lock(ctx);
        defer self.unlock();
        return std.testing.allocator.rawResize(memory, alignment, len, ra);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self = lock(ctx);
        defer self.unlock();
        const got = std.testing.allocator.rawRemap(memory, alignment, len, ra) orelse return null;
        _ = self.live.remove(@intFromPtr(memory.ptr));
        self.live.put(std.heap.smp_allocator, @intFromPtr(got), {}) catch @panic("out of memory");
        return got;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self = lock(ctx);
        defer self.unlock();
        if (!self.live.remove(@intFromPtr(memory.ptr))) {
            self.freed_unknown = true;
            return;
        }
        std.testing.allocator.rawFree(memory, alignment, ra);
    }
};

// The tag of an encrypted block does not cover its header.
test "assign: a count the header states wrongly fails the copy" {
    for ([_]bool{ false, true }) |encrypted| {
        for ([_]bool{ false, true }) |zeros| {
            for ([_]u32{ 49, 50, 52, 120 }) |count| {
                var tmp = std.testing.tmpDir(.{});
                defer tmp.cleanup();
                var buf: [128]u8 = undefined;
                const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
                var frees = FreeCheck{};
                defer frees.live.deinit(std.heap.smp_allocator);
                var store = try Store.initWithConfig(frees.allocator(), .{ .data_dir = dir, .encryption_key = if (encrypted) tde_key else null });
                defer store.deinit();
                var pts: [51]ts.Point = undefined;
                for (&pts, 0..) |*p, i| p.* = .{ .ts = @intCast(i * 10), .value = if (zeros) 0 else @intCast(i) };
                try store.insertMany(from_key, &pts);
                try store.flush();
                try damageHeader(&tmp, 32, std.mem.asBytes(&std.mem.nativeToLittle(u32, count)));
                store.assign_window = 8;
                std.testing.expectError(error.SeriesReadFailed, store.copySeries(from_key, to_key)) catch |err| {
                    std.debug.print("count {d}, encrypted={}, zeros={}\n", .{ count, encrypted, zeros });
                    return err;
                };
                try std.testing.expect(!frees.freed_unknown);
            }
        }
    }
}

test "assign: random damage to an encrypted block header never passes for a full copy" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    var store = try Store.initWithConfig(std.testing.allocator, .{ .data_dir = dir, .encryption_key = tde_key });
    defer store.deinit();
    try seed(&store, 51);
    try store.flush();
    store.assign_window = 8;
    const original = try store.queryRange(from_key, min, max, std.testing.allocator);
    defer std.testing.allocator.free(original);

    var path: [160]u8 = undefined;
    var file = try std.Io.Dir.cwd().openFile(std.testing.io, try std.fmt.bufPrint(&path, "{s}/timeseries/1.tsseg", .{dir}), .{ .mode = .read_write });
    defer file.close(std.testing.io);
    var header: [92]u8 = undefined;
    _ = try file.readPositionalAll(std.testing.io, &header, 8);

    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    for (0..400) |n| {
        var damaged = header;
        const at = random.uintLessThan(usize, header.len);
        if (random.boolean()) damaged[at] ^= @as(u8, 1) << random.int(u3) else random.bytes(damaged[at..@min(at + 8, damaged.len)]);
        try file.writePositionalAll(std.testing.io, &damaged, 8);
        expectCopyRefusedOrWhole(&store, original, @intCast(n + 2)) catch |err| {
            std.debug.print("case {d}, byte {d}\n", .{ n, at });
            return err;
        };
        try file.writePositionalAll(std.testing.io, &header, 8);
    }
}

// Appended to the engine itself, so that the copy is not told of it: only the
// count of what was read against what the source holds can find it.
test "assign: a point the copy did not read is found by the final count" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    var store = try durableStore(&tmp, &buf);
    defer store.deinit();
    try seed(&store, 100);
    const Behind = struct {
        store: *Store,
        calls: usize = 0,

        fn run(ctx: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.calls == 6) try self.store.engine.?.appendPoints(self.store.hashKey(from_key), &.{.{ .ts = -1, .value = 7 }});
        }
    };
    var behind = Behind{ .store = &store };
    store.assign_window = 8;
    store.assign_hook = .{ .ctx = &behind, .run = Behind.run };
    _ = try store.copySeries(from_key, to_key);
    try expectSameSeries(&store);
}

test "assign: retention removing a late point does not fail the copy" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    var store = try Store.initWithConfig(std.testing.allocator, .{ .data_dir = dir, .retention_max_age_ms = 3_600_000 });
    defer store.deinit();
    const now = std.Io.Clock.real.now(std.testing.io).toMilliseconds();
    var pts: [100]ts.Point = undefined;
    for (&pts, 0..) |*p, i| p.* = .{ .ts = now + @as(i64, @intCast(i)), .value = 1 };
    try store.insertMany(from_key, &pts);
    try store.flush();
    const Expire = struct {
        store: *Store,
        old: i64,
        calls: usize = 0,

        fn run(ctx: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.calls != 3) return;
            // Alone in its segment, so that the whole segment is expired.
            try self.store.flush();
            try self.store.insertMany(from_key, &.{.{ .ts = self.old, .value = 1 }});
            try std.testing.expect(try self.store.runRetention() > 0);
        }
    };
    var expire = Expire{ .store = &store, .old = now - 7_200_000 };
    store.assign_window = 8;
    store.assign_hook = .{ .ctx = &expire, .run = Expire.run };
    _ = try store.copySeries(from_key, to_key);
    try expectSameSeries(&store);
}

test "assign: the block check lets go of the segment files between segments" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    var store = try durableStore(&tmp, &buf);
    defer store.deinit();
    var pts: [3]ts.Point = undefined;
    for (0..3) |n| {
        for (&pts, 0..) |*p, i| p.* = .{ .ts = @intCast((n * 3 + i) * 10), .value = @intCast(i) };
        try store.insertMany(from_key, &pts);
        try store.flush();
    }
    const Compact = struct {
        store: *Store,
        calls: usize = 0,
        held: bool = false,

        fn run(ctx: *anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.calls != 1) return;
            const eng = self.store.engine.?;
            if (!eng.query_files.tryLock(eng.io)) {
                self.held = true;
                return;
            }
            eng.query_files.unlock(eng.io);
            // The segments not yet checked are gone after this.
            try eng.compactAll();
        }
    };
    var compact = Compact{ .store = &store };
    store.verify_hook = .{ .ctx = &compact, .run = Compact.run };
    _ = try store.copySeries(from_key, to_key);
    try std.testing.expect(compact.calls >= 1);
    try std.testing.expect(!compact.held);
    try expectSameSeries(&store);
}

// A manifest from before it recorded point counts says 0, which leaves only
// the block's own values to show that points are missing.
test "assign: values the header contradicts fail the copy without a segment count" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    var store = try Store.initWithConfig(std.testing.allocator, .{ .data_dir = dir, .encryption_key = tde_key });
    defer store.deinit();
    var pts: [51]ts.Point = undefined;
    for (&pts, 0..) |*p, i| p.* = .{ .ts = @intCast(i * 10), .value = @intCast(i + 1) };
    try store.insertMany(from_key, &pts);
    try store.flush();
    store.engine.?.man.segments.items[0].point_count = 0;
    try damageHeader(&tmp, 32, &.{ 50, 0, 0, 0 });
    store.assign_window = 8;
    try std.testing.expectError(error.SeriesReadFailed, store.copySeries(from_key, to_key));
}

/// Make the footer of the only segment, which holds one series, say `blocks`.
fn setFooterBlockCount(tmp: *std.testing.TmpDir, blocks: u32) !void {
    const io = std.testing.io;
    var path: [160]u8 = undefined;
    var dir = try std.Io.Dir.cwd().openDir(io, try std.fmt.bufPrint(&path, ".zig-cache/tmp/{s}/timeseries", .{&tmp.sub_path}), .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".tsseg")) continue;
        var file = try dir.openFile(io, entry.name, .{ .mode = .read_write });
        defer file.close(io);
        const len = try file.length(io);
        var at: [8]u8 = undefined;
        _ = try file.readPositionalAll(io, &at, len - 16);
        const body = std.mem.readInt(u64, &at, .little);
        // entry count, then one entry of series id, offset and block count,
        // then the CRC of what comes before it.
        var footer: [36]u8 = undefined;
        _ = try file.readPositionalAll(io, &footer, body);
        try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, footer[0..4], .little));
        try std.testing.expect(std.mem.readInt(u32, footer[28..32], .little) > blocks);
        std.mem.writeInt(u32, footer[28..32], blocks, .little);
        std.mem.writeInt(u32, footer[32..36], std.hash.crc.Crc32Iscsi.hash(footer[0..32]), .little);
        return file.writePositionalAll(io, &footer, body);
    }
    return error.NoSegment;
}

test "assign: a footer that lists too few blocks fails the copy" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    var store = try durableStore(&tmp, &buf);
    defer store.deinit();
    var pts: [200]ts.Point = undefined;
    for (0..3) |n| {
        for (&pts, 0..) |*p, i| p.* = .{ .ts = @intCast(n * 200 + i), .value = 1 };
        try store.insertMany(from_key, &pts);
        try store.flush();
    }
    try store.engine.?.compactAll();
    try setFooterBlockCount(&tmp, 1);
    store.assign_window = 8;
    try std.testing.expectError(error.SeriesReadFailed, store.copySeries(from_key, to_key));
}
