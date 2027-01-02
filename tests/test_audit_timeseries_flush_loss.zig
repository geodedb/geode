//! Intentionally red until the time-series library is raised past 0.2.27
//! (docs/KNOWN_TEST_ISSUES.md). A flush there takes the number of the last log
//! record at its end, when the memtable was swapped long before: points
//! inserted meanwhile count as flushed, and only memory has them until the next
//! flush. A crash loses them, and a backup does not hold them.
const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const test_scratch = @import("test_scratch.zig");

const Store = geode.timeseries.Store;
const key: geode.timeseries.SeriesKey = .{ .device_id = 7, .metric = "temp" };

fn fsIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn copyTree(a: std.mem.Allocator, from: []const u8, to: []const u8) !void {
    var src = try std.Io.Dir.cwd().openDir(fsIo(), from, .{ .iterate = true });
    defer src.close(fsIo());
    try std.Io.Dir.cwd().createDirPath(fsIo(), to);
    var dst = try std.Io.Dir.cwd().openDir(fsIo(), to, .{});
    defer dst.close(fsIo());
    var walker = try src.walk(a);
    defer walker.deinit();
    while (try walker.next(fsIo())) |e| switch (e.kind) {
        .directory => try dst.createDirPath(fsIo(), e.path),
        .file => {
            const bytes = try src.readFileAlloc(fsIo(), e.path, a, .unlimited);
            defer a.free(bytes);
            try dst.writeFile(fsIo(), .{ .sub_path = e.path, .data = bytes });
        },
        else => {},
    };
}

test "points inserted during a flush are on disk after it" {
    const a = std.heap.smp_allocator;
    var scratch = try test_scratch.ScratchDir.createOnDisk("tsflush");
    defer scratch.remove();
    var bufs: [2][256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()});
    try std.Io.Dir.cwd().createDirPath(fsIo(), dir);
    // A full memtable is flushed by a thread of its own, while inserts go on.
    const full = 200;
    var store = try Store.initWithConfig(a, .{ .data_dir = dir, .chunk_config = .{ .max_points_per_chunk = full } });
    defer store.deinit();
    var next: i64 = 0;
    var lost: i64 = 0;
    for (0..10) |round| {
        for (0..full + full / 2) |_| {
            try store.insertMany(key, &.{.{ .ts = 1 + next, .value = next }});
            next += 1;
        }
        while (!store.workersIdle()) fsIo().sleep(.fromNanoseconds(std.time.ns_per_ms), .awake) catch {};
        // What a crash leaves now.
        const copy = try std.fmt.bufPrint(&bufs[1], "{s}/copy{d}", .{ scratch.path(), round });
        try copyTree(a, dir, copy);
        var after = try Store.initWithConfig(a, .{ .data_dir = copy });
        defer after.deinit();
        const points = try after.queryRange(key, 0, 1 << 40, a);
        defer a.free(points);
        const missing = next - @as(i64, @intCast(points.len));
        if (missing != 0) std.debug.print("round {d}: {d} of {d} points are missing\n", .{ round, missing, next });
        lost += missing;
    }
    try testing.expectEqual(@as(i64, 0), lost);
}
