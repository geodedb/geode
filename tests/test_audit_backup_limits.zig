// CANARY: REQ=REQ-AUDIT-BACKUP-LIMITS; FEATURE="Backup Restore"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_backup_limits.zig; OWNER=storage; UPDATED=2026-12-23
//
// The third review of the 2026-12-22 audit's backup fixes: the pause for
// writers has a limit and does not grow with the store.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const backup = @import("storage/backup");
const test_scratch = @import("test_scratch.zig");

const graph_store = geode.graph_store;
const execution = geode.execution;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const tde_key = "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f";

fn fsIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn sleepMs(ms: u64) void {
    fsIo().sleep(.fromNanoseconds(@intCast(ms * std.time.ns_per_ms)), .awake) catch {};
}

fn nowNs() u64 {
    return @intCast(std.Io.Clock.awake.now(fsIo()).nanoseconds);
}

fn openStore(a: std.mem.Allocator, data_dir: []const u8) !void {
    execution.cleanupCatalogInstance();
    graph_store.deinitGlobalStore();
    _ = try graph_store.initGlobalStore(a, data_dir);
}

fn closeStore(a: std.mem.Allocator) void {
    execution.cleanupCatalogInstance();
    graph_store.deinitGlobalStore();
    graph_store.setDataDirOverride(a, null);
}

fn acceptAuth(_: std.mem.Allocator, _: []const u8) anyerror!void {}

// ---------------------------------------------------------------------------
// 1. The pause
// ---------------------------------------------------------------------------

/// Changes one node after the other and checkpoints, as a busy server does.
const Churn = struct {
    ids: []const u64,
    stop: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    /// The last change that was answered.
    written: std.atomic.Value(i64) = .init(-1),
    longest_ns: u64 = 0,
    /// Files that every write changes.
    touch: []const [:0]const u8 = &.{},

    fn run(self: *Churn) void {
        self.loop() catch |err| {
            std.debug.print("churn: {t}\n", .{err});
            self.failed.store(true, .release);
        };
    }

    fn loop(self: *Churn) !void {
        const adapter = graph_store.getGlobalAdapter().?;
        var checkpoint_at = nowNs();
        var n = self.written.load(.acquire) + 1;
        while (!self.stop.load(.acquire)) : (n += 1) {
            const t0 = nowNs();
            {
                const lock = graph_store.acquireGraphWriteLock("w");
                defer graph_store.releaseGraphLock(lock);
                try adapter.setNodeProperty("w", self.ids[@intCast(@mod(n, @as(i64, @intCast(self.ids.len))))], "k", .{ .Int = n });
                // As a write anywhere in each of them does.
                for (self.touch) |path| _ = std.os.linux.utimensat(std.os.linux.AT.FDCWD, path, null, 0);
            }
            self.longest_ns = @max(self.longest_ns, nowNs() - t0);
            self.written.store(n, .release);
            if (nowNs() - checkpoint_at > 300 * std.time.ns_per_ms) {
                try adapter.checkpointAllLight();
                checkpoint_at = nowNs();
            }
            sleepMs(1);
        }
    }
};

/// `n` nodes of 24 KiB each in graph `w`; their ids.
fn fill(a: std.mem.Allocator, n: usize) ![]u64 {
    try graph_store.getGlobalStore(a).createGraph("w");
    const adapter = graph_store.getGlobalAdapter().?;
    const ids = try a.alloc(u64, n);
    errdefer a.free(ids);
    const text = try a.alloc(u8, 24 << 10);
    defer a.free(text);
    var prng = std.Random.DefaultPrng.init(7);
    for (ids) |*id| {
        for (text) |*c| c.* = prng.random().intRangeAtMost(u8, 'a', 'z');
        const lock = graph_store.acquireGraphWriteLock("w");
        defer graph_store.releaseGraphLock(lock);
        id.* = try adapter.createNode("w", &.{"N"});
        try adapter.setNodeProperty("w", id.*, "v", .{ .String = text });
    }
    try adapter.checkpointAllLight();
    return ids;
}

/// The restored store has every change up to one of them and none after it,
/// and that is not before `since`.
fn expectPrefix(a: std.mem.Allocator, dir: []const u8, ids: []const u64, since: i64) !void {
    try openStore(a, dir);
    defer closeStore(a);
    const adapter = graph_store.getGlobalAdapter().?;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const got = try arena.allocator().alloc(i64, ids.len);
    var last: i64 = -1;
    for (ids, got) |id, *k| {
        k.* = if (try adapter.getNodeProperty("w", id, "k", arena.allocator())) |v| v.int else -1;
        last = @max(last, k.*);
        const v = (try adapter.getNodeProperty("w", id, "v", arena.allocator())).?;
        try testing.expectEqual(@as(usize, 24 << 10), v.string.len);
    }
    std.debug.print("restored up to change {d}; {d} was answered before the backup\n", .{ last, since });
    try testing.expect(last >= since);
    const n: i64 = @intCast(ids.len);
    for (got, 0..) |k, i| {
        const lag = @mod(last - @as(i64, @intCast(i)), n);
        try testing.expectEqual(if (last - lag >= 0) last - lag else -1, k);
    }
}

fn dirBytes(a: std.mem.Allocator, path: []const u8) !u64 {
    var dir = try std.Io.Dir.cwd().openDir(fsIo(), path, .{ .iterate = true });
    defer dir.close(fsIo());
    var walker = try dir.walk(a);
    defer walker.deinit();
    var total: u64 = 0;
    while (try walker.next(fsIo())) |e| {
        if (e.kind == .file) total += (try e.dir.statFile(fsIo(), e.basename, .{})).size;
    }
    return total;
}

/// The logs and page files of every shard.
fn storeFiles(a: std.mem.Allocator, path: []const u8) ![]const [:0]const u8 {
    var dir = try std.Io.Dir.cwd().openDir(fsIo(), path, .{ .iterate = true });
    defer dir.close(fsIo());
    var walker = try dir.walk(a);
    var out: std.ArrayList([:0]const u8) = .empty;
    while (try walker.next(fsIo())) |e| {
        if (e.kind != .file or !(std.mem.endsWith(u8, e.basename, ".store") or std.mem.eql(u8, e.basename, "graph.wal"))) continue;
        try out.append(a, try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ path, e.path }, 0));
    }
    return out.items;
}

/// What a backup read of a store of `n` nodes while it held writers off, the
/// most of three.
fn heldBytes(a: std.mem.Allocator, n: usize, size: *u64) !u64 {
    var scratch = try test_scratch.ScratchDir.createOnDisk("pause");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, "{s}/data", .{scratch.path()});
    try openStore(a, dir);
    defer closeStore(a);
    const ids = try fill(a, n);
    defer a.free(ids);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var churn: Churn = .{ .ids = ids, .touch = try storeFiles(arena.allocator(), dir) };
    try testing.expect(churn.touch.len > 0);
    const t = try std.Thread.spawn(.{}, Churn.run, .{&churn});
    var most: u64 = 0;
    {
        defer {
            churn.stop.store(true, .release);
            t.join();
        }
        sleepMs(500);
        for (0..3) |_| {
            var check = try backup.PageCheck.init(a, graph_store.getGlobalAdapter().?.config);
            defer check.deinit();
            var capture = try backup.Capture.init(a, dir, scratch.path(), backup.isExcludedFromBackup);
            defer capture.deinit();
            capture.page_check = &check;
            try backup.captureDataDir(a, dir, &capture);
            std.debug.print("{d} KiB read under the hold, {d} KiB of them replaced logs\n", .{ capture.held_bytes >> 10, capture.held_log_bytes >> 10 });
            most = @max(most, capture.held_bytes);
        }
    }
    try testing.expect(!churn.failed.load(.acquire));
    size.* = try dirBytes(a, dir);
    std.debug.print("a store of {d} KiB: at most {d} KiB read under the hold, longest write {d} ms\n", .{ size.* >> 10, most >> 10, churn.longest_ns / std.time.ns_per_ms });
    return most;
}

test "1 what a backup reads while writers wait does not grow with the store" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.heap.smp_allocator;
    var sizes: [2]u64 = undefined;
    const small = try heldBytes(a, 500, &sizes[0]);
    const large = try heldBytes(a, 4000, &sizes[1]);
    try testing.expect(sizes[1] > 5 * sizes[0]);
    try testing.expect(large < sizes[1] / 10);
    try testing.expect(large < 2 * small + (4 << 20));
}

test "1 a backup beside writes and checkpoints holds every change up to one moment" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.heap.smp_allocator;
    defer _ = unsetenv("GEODE_TDE_KEY");
    for ([_]bool{ false, true }) |encrypted| {
        if (encrypted) _ = setenv("GEODE_TDE_KEY", tde_key, 1);
        var scratch = try test_scratch.ScratchDir.createOnDisk("prefix");
        defer scratch.remove();
        var bufs: [4][256]u8 = undefined;
        const dir = try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()});
        const out = try std.fmt.bufPrint(&bufs[1], "{s}/out", .{scratch.path()});
        const rounds = 4;
        var since: [rounds]i64 = undefined;
        var ids: []u64 = &.{};
        defer a.free(ids);
        {
            try openStore(a, dir);
            defer closeStore(a);
            ids = try fill(a, 300);
            var churn: Churn = .{ .ids = ids };
            const t = try std.Thread.spawn(.{}, Churn.run, .{&churn});
            {
                defer {
                    churn.stop.store(true, .release);
                    t.join();
                }
                var mgr = try backup.BackupManager.init(a, out, .{}, graph_store.getGlobalStore(a));
                defer mgr.deinit();
                for (&since, 0..) |*s, i| {
                    sleepMs(170);
                    s.* = churn.written.load(.acquire);
                    _ = try mgr.writeFullBackupFile(try std.fmt.bufPrint(&bufs[2], "{s}/b{d}.backup", .{ out, i }));
                    try testing.expectEqual(@as(usize, 0), mgr.damaged().len);
                }
            }
            try testing.expect(!churn.failed.load(.acquire));
        }
        for (since, 0..) |s, i| {
            const target = try std.fmt.bufPrint(&bufs[3], "{s}/restored{d}", .{ scratch.path(), i });
            var side = try backup.restoreBackupInto(a, try std.fmt.bufPrint(&bufs[2], "{s}/b{d}.backup", .{ out, i }), target, .{ .verify_auth = acceptAuth });
            side.deinit();
            try expectPrefix(a, target, ids, s);
        }
    }
}

/// Replaces every value while a backup copies the store, with a checkpoint
/// after it, then every other one again: the rest is in no log any more but
/// the one that the checkpoint replaced.
const Replace = struct {
    var ids: []const u64 = &.{};
    var checkpoint: enum { none, light, full } = .none;
    var copied: u32 = 0;
    var round: u32 = 0;
    var failed: bool = false;

    const len = 9000;

    fn text(n: u32, i: usize, buf: *[len]u8) []const u8 {
        var prng = std.Random.DefaultPrng.init(@as(u64, n) << 32 | i);
        // Another length each time: it goes to other slots.
        const s = buf[0 .. len - 1500 * @as(usize, n)];
        for (s) |*c| c.* = prng.random().intRangeAtMost(u8, 'a', 'z');
        return s;
    }

    /// The last change of a value.
    fn last(i: usize) u32 {
        return if (i % 2 == 0) 2 else 1;
    }

    fn all(n: u32) !void {
        const adapter = graph_store.getGlobalAdapter().?;
        var buf: [len]u8 = undefined;
        for (ids, 0..) |id, i| {
            if (n == 2 and last(i) != 2) continue;
            const lock = graph_store.acquireGraphWriteLock("w");
            defer graph_store.releaseGraphLock(lock);
            try adapter.setNodeProperty("w", id, "t", .{ .String = text(n, i, &buf) });
        }
        round = n;
    }

    fn onFile(name: []const u8) void {
        if (!std.mem.endsWith(u8, name, "/var.store")) return;
        copied += 1;
        // Some shards are copied before this, the others after it.
        if (copied != 6) return;
        change() catch |err| {
            std.debug.print("replace: {t}\n", .{err});
            failed = true;
        };
    }

    fn change() !void {
        const adapter = graph_store.getGlobalAdapter().?;
        try all(1);
        switch (checkpoint) {
            .none => {},
            .light => try adapter.checkpointAllLight(),
            .full => try adapter.checkpointAll(),
        }
        try all(2);
    }
};

test "1 a restored backup has no value that was replaced while it was made" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.heap.smp_allocator;
    defer _ = unsetenv("GEODE_TDE_KEY");
    defer backup.graph_archive.file_copied_hook = null;
    var wrong: usize = 0;
    for ([_]bool{ false, true }) |encrypted| for ([_]@TypeOf(Replace.checkpoint){ .none, .light, .full }) |checkpoint| {
        if (encrypted) _ = setenv("GEODE_TDE_KEY", tde_key, 1) else _ = unsetenv("GEODE_TDE_KEY");
        var scratch = try test_scratch.ScratchDir.create("replaced");
        defer scratch.remove();
        var bufs: [3][256]u8 = undefined;
        const dir = try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()});
        const file = try std.fmt.bufPrint(&bufs[1], "{s}/b.backup", .{scratch.path()});
        const target = try std.fmt.bufPrint(&bufs[2], "{s}/restored", .{scratch.path()});
        var ids: []u64 = &.{};
        defer a.free(ids);
        {
            try openStore(a, dir);
            defer closeStore(a);
            ids = try fill(a, 100);
            Replace.ids = ids;
            Replace.checkpoint = checkpoint;
            Replace.copied = 0;
            Replace.failed = false;
            try Replace.all(0);
            try graph_store.getGlobalAdapter().?.checkpointAllLight();
            backup.graph_archive.file_copied_hook = Replace.onFile;
            defer backup.graph_archive.file_copied_hook = null;
            var mgr = try backup.BackupManager.init(a, scratch.path(), .{}, graph_store.getGlobalStore(a));
            defer mgr.deinit();
            _ = try mgr.writeFullBackupFile(file);
            try testing.expect(!Replace.failed);
            try testing.expectEqual(@as(u32, 2), Replace.round);
        }
        var side = try backup.restoreBackupInto(a, file, target, .{ .verify_auth = acceptAuth });
        side.deinit();
        try openStore(a, target);
        defer closeStore(a);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var old: usize = 0;
        for (ids, 0..) |id, i| {
            var buf: [Replace.len]u8 = undefined;
            const v = try graph_store.getGlobalAdapter().?.getNodeProperty("w", id, "t", arena.allocator()) orelse {
                old += 1;
                continue;
            };
            if (v != .string or !std.mem.eql(u8, v.string, Replace.text(Replace.last(i), i, &buf))) old += 1;
        }
        std.debug.print("TDE {}, checkpoint {t}: {d} of {d} values are not the last ones\n", .{ encrypted, checkpoint, old, ids.len });
        wrong += old;
    };
    try testing.expectEqual(@as(usize, 0), wrong);
}

/// A checkpoint whose logs the backup does not get.
const Lost = struct {
    const graphs = 18;
    var why: enum { got, no_place, no_file } = .got;
    var again = false;
    var ids: []const u64 = &.{};
    var hex: [32]u8 = undefined;
    var copied: u32 = 0;
    var kept: usize = 0;
    var done = false;

    fn graphName(i: usize, buf: *[8]u8) []const u8 {
        return std.fmt.bufPrint(buf, "o{d}", .{i}) catch unreachable;
    }

    fn last(i: usize) u32 {
        return if (again and i % 4 == 0) 2 else 1;
    }

    fn change(n: u32) !void {
        var buf: [Replace.len]u8 = undefined;
        for (ids, 0..) |id, i| {
            if (last(i) < n) continue;
            const lock = graph_store.acquireGraphWriteLock("w");
            defer graph_store.releaseGraphLock(lock);
            try graph_store.getGlobalAdapter().?.setNodeProperty("w", id, "t", .{ .String = Replace.text(n, i, &buf) });
        }
    }

    fn fillOthers() !void {
        var buf: [8]u8 = undefined;
        for (0..graphs) |g| for (0..64) |_| {
            const name = graphName(g, &buf);
            const lock = graph_store.acquireGraphWriteLock(name);
            defer graph_store.releaseGraphLock(lock);
            _ = try graph_store.getGlobalAdapter().?.createNode(name, &.{"X"});
        };
    }

    fn onFile(name: []const u8) void {
        if (!std.mem.endsWith(u8, name, "/var.store") or std.mem.indexOf(u8, name, &hex) == null) return;
        copied += 1;
        step() catch |err| std.debug.print("lost log: {t}\n", .{err});
    }

    fn step() !void {
        const adapter = graph_store.getGlobalAdapter().?;
        const engine = adapter.engines.get("w").?.engine;
        // A checkpoint with nothing to write, while shards are copied.
        if (copied == 8) geode.retired_logs.beforeCheckpoint(engine);
        if (copied != 12) return;
        geode.retired_logs.afterCheckpoint(engine);
        if (why == .no_place) {
            try fillOthers();
            try adapter.checkpointAllLight();
        }
        kept = try keptLogs();
        try change(1);
        if (why == .no_file) {
            try moveLogs(engine, "graph.wal", "graph.away");
            geode.retired_logs.beforeCheckpoint(engine);
            try moveLogs(engine, "graph.away", "graph.wal");
            try engine.checkpointLight();
            geode.retired_logs.afterCheckpoint(engine);
        } else try adapter.checkpointAllLight();
        try change(2);
        done = true;
    }

    fn moveLogs(engine: anytype, from: []const u8, to: []const u8) !void {
        for (engine.shards) |shard| {
            var bufs: [2][std.fs.max_path_bytes]u8 = undefined;
            const cwd = std.Io.Dir.cwd();
            try cwd.rename(try std.fmt.bufPrint(&bufs[0], "{s}/wal/{s}", .{ shard.graph_dir.path, from }), cwd, try std.fmt.bufPrint(&bufs[1], "{s}/wal/{s}", .{ shard.graph_dir.path, to }), fsIo());
        }
    }
};

test "1 a backup that did not get the log of a checkpoint copies the graph again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.heap.smp_allocator;
    var wrong: usize = 0;
    for ([_]@TypeOf(Lost.why){ .got, .no_place, .no_file }) |why| for ([_]bool{ false, true }) |again| {
        var scratch = try test_scratch.ScratchDir.createOnDisk("lost");
        defer scratch.remove();
        var bufs: [3][256]u8 = undefined;
        const dir = try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()});
        const file = try std.fmt.bufPrint(&bufs[1], "{s}/b.backup", .{scratch.path()});
        const target = try std.fmt.bufPrint(&bufs[2], "{s}/restored", .{scratch.path()});
        var ids: []u64 = &.{};
        defer a.free(ids);
        {
            try openStore(a, dir);
            defer closeStore(a);
            ids = try fill(a, 200);
            const adapter = graph_store.getGlobalAdapter().?;
            for (0..Lost.graphs) |g| {
                var buf: [8]u8 = undefined;
                try graph_store.getGlobalStore(a).createGraph(Lost.graphName(g, &buf));
            }
            Lost.why = why;
            Lost.again = again;
            Lost.ids = ids;
            Lost.hex = std.fmt.bytesToHex(adapter.registeredGraphUuid("w").?, .lower);
            Lost.copied = 0;
            Lost.done = false;
            try Lost.fillOthers();
            try Lost.change(0);
            try adapter.checkpointAllLight();
            backup.graph_archive.file_copied_hook = Lost.onFile;
            defer backup.graph_archive.file_copied_hook = null;
            var mgr = try backup.BackupManager.init(a, scratch.path(), .{}, graph_store.getGlobalStore(a));
            defer mgr.deinit();
            _ = try mgr.writeFullBackupFile(file);
            try testing.expect(Lost.done);
            // As many as wait at most: the list was full.
            if (why == .no_place) try testing.expect(Lost.kept >= 256);
        }
        var side = try backup.restoreBackupInto(a, file, target, .{ .verify_auth = acceptAuth });
        side.deinit();
        try openStore(a, target);
        defer closeStore(a);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var old: usize = 0;
        var unreadable: usize = 0;
        for (ids, 0..) |id, i| {
            var buf: [Replace.len]u8 = undefined;
            const v = graph_store.getGlobalAdapter().?.getNodeProperty("w", id, "t", arena.allocator()) catch null orelse {
                unreadable += 1;
                continue;
            };
            if (v != .string or !std.mem.eql(u8, v.string, Replace.text(Lost.last(i), i, &buf))) old += 1;
        }
        std.debug.print("log {t}, changed again {}: {d} values old, {d} unreadable of {d}\n", .{ why, again, old, unreadable, ids.len });
        wrong += old + unreadable;
    };
    try testing.expectEqual(@as(usize, 0), wrong);
}

/// Replaced logs that this process keeps open: their space is not free yet.
fn keptLogs() !usize {
    var dir = try std.Io.Dir.cwd().openDir(fsIo(), "/proc/self/fd", .{ .iterate = true });
    defer dir.close(fsIo());
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(fsIo())) |e| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = dir.readLink(fsIo(), e.name, &buf) catch continue;
        if (std.mem.endsWith(u8, buf[0..len], "/graph.wal (deleted)")) n += 1;
    }
    return n;
}

/// Watches how much of a running backup's file is not on the disk yet.
const DirtyWatch = struct {
    stop: std.atomic.Value(bool) = .init(false),
    most: u64 = 0,
    seen: usize = 0,
    unsupported: bool = false,

    fn run(self: *DirtyWatch) void {
        const linux = std.os.linux;
        while (!self.stop.load(.acquire)) : (sleepMs(1)) {
            for (3..256) |fd| {
                var path: [64]u8 = undefined;
                var to: [std.fs.max_path_bytes]u8 = undefined;
                const link = std.fmt.bufPrintZ(&path, "/proc/self/fd/{d}", .{fd}) catch unreachable;
                const n = linux.readlink(link, &to, to.len);
                if (linux.errno(n) != .SUCCESS or std.mem.indexOf(u8, to[0..n], ".partial-") == null or std.mem.indexOf(u8, to[0..n], ".spill") != null) continue;
                // struct cachestat_range { off, len }; len 0: to the end.
                const range = [2]u64{ 0, 0 };
                // struct cachestat { cache, dirty, writeback, evicted, recently_evicted }
                var stat: [5]u64 = @splat(0);
                switch (linux.errno(linux.syscall4(.cachestat, fd, @intFromPtr(&range), @intFromPtr(&stat), 0))) {
                    .SUCCESS => {},
                    .NOSYS, .OPNOTSUPP => {
                        self.unsupported = true;
                        return;
                    },
                    else => continue,
                }
                self.seen += 1;
                self.most = @max(self.most, (stat[1] + stat[2]) * std.heap.pageSize());
            }
        }
    }
};

test "1 a backup brings its file to the disk in small steps, so that no commit waits for gigabytes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.heap.smp_allocator;
    var scratch = try test_scratch.ScratchDir.createOnDisk("steps");
    defer scratch.remove();
    var bufs: [2][256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()});
    const file = try std.fmt.bufPrint(&bufs[1], "{s}/b.backup", .{scratch.path()});
    try openStore(a, dir);
    defer closeStore(a);
    a.free(try fill(a, 6000));
    var watch: DirtyWatch = .{};
    const t = try std.Thread.spawn(.{}, DirtyWatch.run, .{&watch});
    {
        defer {
            watch.stop.store(true, .release);
            t.join();
        }
        var mgr = try backup.BackupManager.init(a, scratch.path(), .{}, graph_store.getGlobalStore(a));
        defer mgr.deinit();
        const m = try mgr.writeFullBackupFile(file);
        try testing.expect(m.size_bytes > 128 << 20);
    }
    if (watch.unsupported) return error.SkipZigTest;
    std.debug.print("at most {d} KiB not on the disk ({d} looks)\n", .{ watch.most >> 10, watch.seen });
    try testing.expect(watch.seen > 10);
    try testing.expect(watch.most <= geode.disk_space.Pace.step + (4 << 20));
}

test "1 the logs that a backup keeps are free after it, and too many of them end it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.heap.smp_allocator;
    var scratch = try test_scratch.ScratchDir.createOnDisk("kept");
    defer scratch.remove();
    var bufs: [2][256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()});
    const file = try std.fmt.bufPrint(&bufs[1], "{s}/b.backup", .{scratch.path()});
    try openStore(a, dir);
    defer closeStore(a);
    const ids = try fill(a, 100);
    defer a.free(ids);
    Replace.ids = ids;
    Replace.checkpoint = .light;
    Replace.failed = false;
    var mgr = try backup.BackupManager.init(a, scratch.path(), .{}, graph_store.getGlobalStore(a));
    defer mgr.deinit();
    backup.graph_archive.file_copied_hook = Kept.onFile;
    defer backup.graph_archive.file_copied_hook = null;
    defer geode.retired_logs.max_kept_bytes = std.math.maxInt(u64);
    for ([_]u64{ std.math.maxInt(u64), 1 }) |room| {
        geode.retired_logs.max_kept_bytes = room;
        Replace.copied = 0;
        Kept.most = 0;
        const made = mgr.writeFullBackupFile(file);
        try testing.expect(!Replace.failed);
        std.debug.print("room for {d} bytes of logs: at most {d} kept, {d} after the backup\n", .{ room, Kept.most, try keptLogs() });
        if (room == 1) {
            try testing.expectError(error.BackupLogsNoSpace, made);
            try testing.expectEqual(@as(usize, 0), Kept.most);
        } else {
            _ = try made;
            try testing.expect(Kept.most > 0);
        }
        try testing.expectEqual(@as(usize, 0), try keptLogs());
        // Writes and checkpoints go on.
        try Replace.all(3);
        try graph_store.getGlobalAdapter().?.checkpointAllLight();
    }
}

const Kept = struct {
    var most: usize = 0;

    fn onFile(name: []const u8) void {
        Replace.onFile(name);
        most = @max(most, keptLogs() catch 0);
    }
};

/// A slow disk, once the backup holds the store.
const SlowCopy = struct {
    var files: std.atomic.Value(u32) = .init(0);

    fn onFile(name: []const u8) void {
        const f = std.Io.Dir.cwd().createFile(fsIo(), path, .{ .truncate = false }) catch return;
        defer f.close(fsIo());
        // Changes again as soon as it is copied, so the hold copies it too.
        if (std.mem.endsWith(u8, name, "changing.dat")) f.writeStreamingAll(fsIo(), std.mem.asBytes(&files.fetchAdd(1, .monotonic))) catch return;
        sleepMs(40);
    }
    var path: []const u8 = "";
};

test "1 a backup that would hold writers off for too long fails, and they go on" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.heap.smp_allocator;
    var scratch = try test_scratch.ScratchDir.create("limit");
    defer scratch.remove();
    var bufs: [4][256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()});
    const out = try std.fmt.bufPrint(&bufs[1], "{s}/out", .{scratch.path()});
    try openStore(a, dir);
    defer closeStore(a);
    const ids = try fill(a, 20);
    defer a.free(ids);
    var mgr = try backup.BackupManager.init(a, out, .{}, graph_store.getGlobalStore(a));
    defer mgr.deinit();
    const file = try std.fmt.bufPrint(&bufs[2], "{s}/b.backup", .{out});
    SlowCopy.path = try std.fmt.bufPrint(&bufs[3], "{s}/changing.dat", .{dir});
    backup.graph_archive.file_copied_hook = SlowCopy.onFile;
    defer backup.graph_archive.file_copied_hook = null;
    defer _ = unsetenv("GEODE_BACKUP_MAX_HOLD_MS");

    _ = setenv("GEODE_BACKUP_MAX_HOLD_MS", "soon", 1);
    try testing.expectError(error.InvalidBackupMaxHold, mgr.writeFullBackupFile(file));

    _ = setenv("GEODE_BACKUP_MAX_HOLD_MS", "400", 1);
    var churn: Churn = .{ .ids = ids };
    const t = try std.Thread.spawn(.{}, Churn.run, .{&churn});
    const result = result: {
        defer {
            sleepMs(300);
            churn.stop.store(true, .release);
            t.join();
        }
        break :result mgr.writeFullBackupFile(file);
    };
    std.debug.print("longest write beside a slow backup: {d} ms\n", .{churn.longest_ns / std.time.ns_per_ms});
    try testing.expectError(error.BackupHoldTooLong, result);
    try testing.expect(!churn.failed.load(.acquire));
    try testing.expect(churn.longest_ns < 2 * std.time.ns_per_s);
    var d = try std.Io.Dir.cwd().openDir(fsIo(), out, .{ .iterate = true });
    defer d.close(fsIo());
    var left = d.iterate();
    try testing.expect(try left.next(fsIo()) == null);
}

// ---------------------------------------------------------------------------
// 2. The memory of a restore, and what a backup may unpack to
// ---------------------------------------------------------------------------

/// The most that was allocated at one time.
const Peak = struct {
    child: std.mem.Allocator,
    now: std.atomic.Value(usize) = .init(0),
    most: std.atomic.Value(usize) = .init(0),

    fn allocator(self: *Peak) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn add(self: *Peak, n: usize) void {
        _ = self.most.fetchMax(self.now.fetchAdd(n, .monotonic) + n, .monotonic);
    }

    fn changed(self: *Peak, old: usize, new: usize) void {
        if (new > old) self.add(new - old) else _ = self.now.fetchSub(old - new, .monotonic);
    }

    fn alloc(ctx: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Peak = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(len, al, ra) orelse return null;
        self.add(len);
        return p;
    }

    fn resize(ctx: *anyopaque, buf: []u8, al: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *Peak = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(buf, al, len, ra)) return false;
        self.changed(buf.len, len);
        return true;
    }

    fn remap(ctx: *anyopaque, buf: []u8, al: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *Peak = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(buf, al, len, ra) orelse return null;
        self.changed(buf.len, len);
        return p;
    }

    fn free(ctx: *anyopaque, buf: []u8, al: std.mem.Alignment, ra: usize) void {
        const self: *Peak = @ptrCast(@alignCast(ctx));
        self.child.rawFree(buf, al, ra);
        _ = self.now.fetchSub(buf.len, .monotonic);
    }
};

const Kind = struct { gzip: bool, encrypted: bool };
const kinds = [_]Kind{
    .{ .gzip = false, .encrypted = false },
    .{ .gzip = true, .encrypted = false },
    .{ .gzip = false, .encrypted = true },
    .{ .gzip = true, .encrypted = true },
};

/// A backup in `out` of a small store that also has a file of `filler` bytes.
fn backupWith(a: std.mem.Allocator, root: []const u8, out: []const u8, kind: Kind, filler: usize) !void {
    if (kind.encrypted) _ = setenv("GEODE_TDE_KEY", tde_key, 1) else _ = unsetenv("GEODE_TDE_KEY");
    var buf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, "{s}/data", .{root});
    std.Io.Dir.cwd().deleteTree(fsIo(), dir) catch {};
    try openStore(a, dir);
    defer closeStore(a);
    a.free(try fill(a, 5));
    var name: [256]u8 = undefined;
    const f = try std.Io.Dir.cwd().createFile(fsIo(), try std.fmt.bufPrint(&name, "{s}/filler.dat", .{dir}), .{});
    defer f.close(fsIo());
    const block = try a.alloc(u8, 1 << 20);
    defer a.free(block);
    for (block, 0..) |*b, i| b.* = @truncate(i / 512);
    for (0..filler / block.len) |i| {
        std.mem.writeInt(u64, block[0..8], i, .little);
        try f.writeStreamingAll(fsIo(), block);
    }
    var mgr = try backup.BackupManager.init(a, std.fs.path.dirname(out).?, .{ .compression = if (kind.gzip) .gzip else .none, .encryption = kind.encrypted }, graph_store.getGlobalStore(a));
    defer mgr.deinit();
    _ = try mgr.writeFullBackupFile(out);
}

/// Nothing whose name starts with `target`'s is beside it.
fn expectNothingAt(target: []const u8) !void {
    var d = try std.Io.Dir.cwd().openDir(fsIo(), std.fs.path.dirname(target).?, .{ .iterate = true });
    defer d.close(fsIo());
    var it = d.iterate();
    while (try it.next(fsIo())) |e| {
        try testing.expect(!std.mem.startsWith(u8, e.name, std.fs.path.basename(target)));
    }
}

fn expectSameFile(a: std.mem.Allocator, one: []const u8, two: []const u8) !void {
    const x = try std.Io.Dir.cwd().readFileAlloc(fsIo(), one, a, .unlimited);
    defer a.free(x);
    const y = try std.Io.Dir.cwd().readFileAlloc(fsIo(), two, a, .unlimited);
    defer a.free(y);
    try testing.expect(std.mem.eql(u8, x, y));
}

test "2 the memory of a restore does not grow with the backup" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.heap.smp_allocator;
    defer _ = unsetenv("GEODE_TDE_KEY");
    for (kinds) |kind| {
        var scratch = try test_scratch.ScratchDir.createOnDisk("restore");
        defer scratch.remove();
        var bufs: [4][256]u8 = undefined;
        const file = try std.fmt.bufPrint(&bufs[0], "{s}/b.backup", .{scratch.path()});
        const target = try std.fmt.bufPrint(&bufs[1], "{s}/restored", .{scratch.path()});
        var most: [2]usize = undefined;
        for ([_]usize{ 1 << 20, 48 << 20 }, &most) |filler, *m| {
            try backupWith(a, scratch.path(), file, kind, filler);
            var peak: Peak = .{ .child = a };
            var side = try backup.restoreBackupInto(peak.allocator(), file, target, .{ .verify_auth = acceptAuth });
            side.deinit();
            m.* = peak.most.load(.monotonic);
            try expectSameFile(a, try std.fmt.bufPrint(&bufs[2], "{s}/data/filler.dat", .{scratch.path()}), try std.fmt.bufPrint(&bufs[3], "{s}/filler.dat", .{target}));
            try std.Io.Dir.cwd().deleteTree(fsIo(), target);
        }
        std.debug.print("restore, gzip {}, encrypted {}: {d} KiB in memory for a file of 1 MiB, {d} KiB for 48 MiB\n", .{ kind.gzip, kind.encrypted, most[0] >> 10, most[1] >> 10 });
        try testing.expect(most[1] < most[0] + (8 << 20));
    }
}

test "2 every backup that unpacks to more than is allowed is refused, before it takes the memory" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.heap.smp_allocator;
    defer _ = unsetenv("GEODE_TDE_KEY");
    defer _ = unsetenv("GEODE_BACKUP_MAX_UNPACKED_BYTES");
    var scratch = try test_scratch.ScratchDir.createOnDisk("allowed");
    defer scratch.remove();
    var bufs: [2][256]u8 = undefined;
    const file = try std.fmt.bufPrint(&bufs[0], "{s}/b.backup", .{scratch.path()});
    const target = try std.fmt.bufPrint(&bufs[1], "{s}/restored", .{scratch.path()});
    for (kinds) |kind| {
        _ = unsetenv("GEODE_BACKUP_MAX_UNPACKED_BYTES");
        try backupWith(a, scratch.path(), file, kind, 32 << 20);
        _ = setenv("GEODE_BACKUP_MAX_UNPACKED_BYTES", "16777216", 1);
        var peak: Peak = .{ .child = a };
        if (backup.restoreBackupInto(peak.allocator(), file, target, .{ .verify_auth = acceptAuth })) |side_const| {
            var side = side_const;
            side.deinit();
            std.debug.print("gzip {}, encrypted {}: restored beyond the limit\n", .{ kind.gzip, kind.encrypted });
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.BackupUnpackedTooLarge, err);
        try testing.expectError(error.BackupUnpackedTooLarge, backup.readBackupFile(a, file, null));
        try testing.expect(peak.most.load(.monotonic) < 8 << 20);
        try expectNothingAt(target);
    }
}

fn writeBackup(path: []const u8, compression: backup.CompressionType, payload: []const u8, len: u64) !void {
    var header = std.mem.zeroes(backup.BackupHeader);
    header.magic = 0x47454F42;
    header.version = 4;
    header.compression = compression;
    header.payload_len = len;
    header.checksum = std.hash.crc.Crc32.hash(payload);
    const f = try std.Io.Dir.cwd().createFile(fsIo(), path, .{});
    defer f.close(fsIo());
    try f.writeStreamingAll(fsIo(), std.mem.asBytes(&header));
    try f.writeStreamingAll(fsIo(), payload);
    try f.setLength(fsIo(), @sizeOf(backup.BackupHeader) + len);
}

test "2 a small file made to unpack to much takes no memory, and a backup larger than the disk is refused unread" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.heap.smp_allocator;
    var scratch = try test_scratch.ScratchDir.create("bomb");
    defer scratch.remove();
    var bufs: [2][256]u8 = undefined;
    const file = try std.fmt.bufPrint(&bufs[0], "{s}/b.backup", .{scratch.path()});
    const target = try std.fmt.bufPrint(&bufs[1], "{s}/restored", .{scratch.path()});

    // An archive that says it has a file of 1 TiB, and 64 MiB of zeros.
    var out: std.Io.Writer.Allocating = try .initCapacity(a, 1 << 20);
    defer out.deinit();
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    defer a.free(window);
    const gz = try a.create(std.compress.flate.Compress);
    defer a.destroy(gz);
    gz.* = try .init(&out.writer, window, .gzip, .default);
    try gz.writer.writeAll("GEODBAK1");
    try gz.writer.writeInt(u32, 1, .little);
    try gz.writer.writeInt(u32, 1, .little);
    try gz.writer.writeInt(u32, 1, .little);
    try gz.writer.writeAll("z");
    try gz.writer.writeInt(u64, 1 << 40, .little);
    try gz.writer.splatByteAll(0, 64 << 20);
    try gz.finish();
    try writeBackup(file, .gzip, out.written(), out.written().len);
    std.debug.print("{d} bytes unpack to 64 MiB\n", .{out.written().len});
    var peak: Peak = .{ .child = a };
    try testing.expectError(error.BackupUnpackedTooLarge, backup.restoreBackupInto(peak.allocator(), file, target, .{}));
    std.debug.print("{d} KiB in memory\n", .{peak.most.load(.monotonic) >> 10});
    try testing.expect(peak.most.load(.monotonic) < 8 << 20);

    // 8 TiB, all but the beginning a hole.
    try writeBackup(file, .none, "GEODBAK1", 8 << 40);
    const t0 = nowNs();
    try testing.expectError(error.RestoreNoSpace, backup.restoreBackupInto(peak.allocator(), file, target, .{}));
    try testing.expect(nowNs() - t0 < 10 * std.time.ns_per_s);
    try expectNothingAt(target);
}

test "2 a gzip backup that ends too early or was changed is refused" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.heap.smp_allocator;
    var scratch = try test_scratch.ScratchDir.create("cut");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    const file = try std.fmt.bufPrint(&buf, "{s}/b.backup", .{scratch.path()});
    var out: std.Io.Writer.Allocating = try .initCapacity(a, 1 << 20);
    defer out.deinit();
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    defer a.free(window);
    const gz = try a.create(std.compress.flate.Compress);
    defer a.destroy(gz);
    gz.* = try .init(&out.writer, window, .gzip, .default);
    try gz.writer.writeAll("GEODBAK1");
    try gz.writer.writeInt(u32, 1, .little);
    try gz.writer.writeInt(u32, 1, .little);
    try gz.writer.writeInt(u32, 1, .little);
    try gz.writer.writeAll("z");
    try gz.writer.writeInt(u64, 600, .little);
    var prng = std.Random.DefaultPrng.init(3);
    for (0..600) |_| try gz.writer.writeByte(prng.random().intRangeAtMost(u8, 'a', 'k'));
    try gz.finish();
    const whole = out.written();
    try writeBackup(file, .gzip, whole, whole.len);
    {
        var b = try backup.openBackupFile(a, file, null, scratch.path());
        b.deinit();
    }
    var opened: usize = 0;
    const part = try a.alloc(u8, whole.len + 8);
    defer a.free(part);
    for (0..whole.len) |n| {
        // The size it records is right, so that it is unpacked.
        @memcpy(part[0..n], whole[0..n]);
        @memcpy(part[n..][0..4], whole[whole.len - 4 ..]);
        for ([_]usize{ n, n + 4 }) |len| {
            if (len == whole.len) continue;
            try writeBackup(file, .gzip, part[0..len], len);
            if (backup.openBackupFile(a, file, null, scratch.path())) |b| {
                var o = b;
                o.deinit();
                std.debug.print("cut to {d} of {d} bytes: opened\n", .{ len, whole.len });
                // Only the checksum of the last block may be missing.
                if (len < whole.len - 8) opened += 1;
            } else |_| {}
        }
    }
    @memcpy(part[0..whole.len], whole);
    for (10..whole.len) |n| for ([_]u8{ 1, 0x10, 0x80, 0xff }) |bits| {
        part[n] ^= bits;
        defer part[n] ^= bits;
        try writeBackup(file, .gzip, part[0..whole.len], whole.len);
        // Refused or not, it comes back.
        if (backup.openBackupFile(a, file, null, scratch.path())) |b| {
            var o = b;
            o.deinit();
        } else |_| {}
    };
    try testing.expectEqual(@as(usize, 0), opened);
}

test "2 a changed encrypted backup is refused, whatever its checksum says" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.heap.smp_allocator;
    defer _ = unsetenv("GEODE_TDE_KEY");
    var scratch = try test_scratch.ScratchDir.create("tag");
    defer scratch.remove();
    var bufs: [2][256]u8 = undefined;
    const file = try std.fmt.bufPrint(&bufs[0], "{s}/b.backup", .{scratch.path()});
    const target = try std.fmt.bufPrint(&bufs[1], "{s}/restored", .{scratch.path()});
    try backupWith(a, scratch.path(), file, .{ .gzip = false, .encrypted = true }, 1 << 20);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(fsIo(), file, a, .unlimited);
    defer a.free(bytes);
    const payload = bytes[@sizeOf(backup.BackupHeader)..];
    payload[payload.len - 4096] ^= 1;
    var header = std.mem.bytesToValue(backup.BackupHeader, bytes[0..@sizeOf(backup.BackupHeader)]);
    header.checksum = std.hash.crc.Crc32.hash(payload);
    @memcpy(bytes[0..@sizeOf(backup.BackupHeader)], std.mem.asBytes(&header));
    try std.Io.Dir.cwd().writeFile(fsIo(), .{ .sub_path = file, .data = bytes });
    try testing.expectError(error.DecryptionFailed, backup.restoreBackupInto(a, file, target, .{}));
    try expectNothingAt(target);
}

test "2 the memory of a control group is what counts" {
    if (comptime !@hasDecl(backup, "memory_limit")) return error.TestUnexpectedResult else {
        var scratch = try test_scratch.ScratchDir.create("cgroup");
        defer scratch.remove();
        var d = try std.Io.Dir.cwd().openDir(fsIo(), scratch.path(), .{});
        defer d.close(fsIo());
        try d.createDirPath(fsIo(), "a.slice/b.scope");
        try d.createDirPath(fsIo(), "memory/docker/1");
        const limit = backup.memory_limit.cgroupLimit;
        const v2 = "0::/a.slice/b.scope\n";
        try testing.expectEqual(@as(?u64, null), limit(v2, scratch.path()));
        try d.writeFile(fsIo(), .{ .sub_path = "a.slice/b.scope/memory.max", .data = "max\n" });
        try testing.expectEqual(@as(?u64, null), limit(v2, scratch.path()));
        try d.writeFile(fsIo(), .{ .sub_path = "a.slice/memory.max", .data = "1073741824\n" });
        try testing.expectEqual(@as(?u64, 1 << 30), limit(v2, scratch.path()));
        try d.writeFile(fsIo(), .{ .sub_path = "a.slice/b.scope/memory.max", .data = "536870912\n" });
        try testing.expectEqual(@as(?u64, 1 << 29), limit(v2, scratch.path()));
        // Version 1, in a container that does not have the path it reads.
        try d.writeFile(fsIo(), .{ .sub_path = "memory/memory.limit_in_bytes", .data = "268435456\n" });
        try testing.expectEqual(@as(?u64, 1 << 28), limit("5:cpu:/x\n4:memory:/not/here\n", scratch.path()));
        if (builtin.os.tag == .linux) try testing.expect(backup.memory_limit.available() > 0);
    }
}

// ---------------------------------------------------------------------------
// 3. The fourth review: what a backup waits for, and which damage it sees
// ---------------------------------------------------------------------------

/// Holds a graph's lock until it is told to let go.
const Holder = struct {
    graph: []const u8,
    write: bool,
    held: std.atomic.Value(bool) = .init(false),
    end: std.atomic.Value(bool) = .init(false),

    fn run(self: *Holder) void {
        const lock = if (self.write) graph_store.acquireGraphWriteLock(self.graph) else graph_store.acquireGraphReadLock(self.graph);
        defer graph_store.releaseGraphLock(lock);
        self.held.store(true, .release);
        while (!self.end.load(.acquire)) sleepMs(5);
    }
};

fn sameError(a: ?anyerror, b: ?anyerror) bool {
    const x = a orelse return b == null;
    return x == (b orelse return false);
}

const OneBackup = struct {
    mgr: *backup.BackupManager,
    file: []const u8,
    err: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *OneBackup) void {
        if (self.mgr.writeFullBackupFile(self.file)) |_| {} else |err| self.err = err;
        self.done.store(true, .release);
    }
};

test "3 a backup beside a held lock ends: refused in time for a writer, made for a reader" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.heap.smp_allocator;
    const limit = geode.store_hold.max_wait_ns;
    defer geode.store_hold.max_wait_ns = limit;
    geode.store_hold.max_wait_ns = std.time.ns_per_s;
    var scratch = try test_scratch.ScratchDir.create("held");
    defer scratch.remove();
    var bufs: [2][256]u8 = undefined;
    try openStore(a, try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()}));
    defer closeStore(a);
    a.free(try fill(a, 20));
    try graph_store.getGlobalStore(a).createGraph(graph_store.SECURITY_GRAPH_NAME);
    var mgr = try backup.BackupManager.init(a, scratch.path(), .{}, graph_store.getGlobalStore(a));
    defer mgr.deinit();
    var wrong: usize = 0;
    for ([_]Holder{
        .{ .graph = graph_store.SECURITY_GRAPH_NAME, .write = true },
        .{ .graph = "w", .write = true },
        // Statements that only read.
        .{ .graph = "w", .write = false },
    }) |which| {
        var holder = which;
        const h = try std.Thread.spawn(.{}, Holder.run, .{&holder});
        while (!holder.held.load(.acquire)) sleepMs(1);
        var one: OneBackup = .{ .mgr = &mgr, .file = try std.fmt.bufPrint(&bufs[1], "{s}/b.backup", .{scratch.path()}) };
        const t0 = nowNs();
        const t = try std.Thread.spawn(.{}, OneBackup.run, .{&one});
        while (!one.done.load(.acquire) and nowNs() - t0 < 20 * std.time.ns_per_s) sleepMs(5);
        const ended = one.done.load(.acquire);
        holder.end.store(true, .release);
        h.join();
        t.join();
        std.debug.print("{s} held to {s}: {s}, {?t}\n", .{ which.graph, if (which.write) "write" else "read", if (ended) "ended" else "no end in 20 s", one.err });
        const expected: ?anyerror = if (which.write) error.BackupStoreBusy else null;
        if (!ended or !sameError(one.err, expected)) wrong += 1;
        std.Io.Dir.cwd().deleteFile(fsIo(), one.file) catch {};
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

/// The files of the tree `dir` whose name is `name`.
fn filesNamed(arena: std.mem.Allocator, dir: []const u8, name: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var d = try std.Io.Dir.cwd().openDir(fsIo(), dir, .{ .iterate = true });
    defer d.close(fsIo());
    var walker = try d.walk(arena);
    while (try walker.next(fsIo())) |e| {
        if (e.kind == .file and std.mem.eql(u8, e.basename, name)) try out.append(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, e.path }));
    }
    return out.items;
}

test "3 a backup names the free page list and the label names that keep a graph from being opened" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.heap.smp_allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    defer _ = unsetenv("GEODE_TDE_KEY");
    const Case = struct { damage: enum { none, free, free_with_log, labels, cut_log, cut_log_closed }, encrypted: bool = false, touched: bool = false };
    var wrong: usize = 0;
    for ([_]Case{
        .{ .damage = .none },
        .{ .damage = .none, .encrypted = true },
        .{ .damage = .free },
        .{ .damage = .free, .encrypted = true },
        .{ .damage = .free, .touched = true },
        // The engine makes a new list then.
        .{ .damage = .free_with_log },
        .{ .damage = .labels },
        .{ .damage = .labels, .touched = true },
        // What a copy that ends within a record looks like.
        .{ .damage = .cut_log },
        .{ .damage = .cut_log, .encrypted = true },
        // What a crash leaves: the engine cuts it off when it opens the graph.
        .{ .damage = .cut_log_closed },
    }) |case| {
        if (case.encrypted) _ = setenv("GEODE_TDE_KEY", tde_key, 1) else _ = unsetenv("GEODE_TDE_KEY");
        var scratch = try test_scratch.ScratchDir.create("kinds");
        defer scratch.remove();
        const dir = try std.fmt.allocPrint(arena, "{s}/data", .{scratch.path()});
        const file = try std.fmt.allocPrint(arena, "{s}/b.backup", .{scratch.path()});
        var w: [32]u8 = undefined;
        var other: [32]u8 = undefined;
        var ids: []u64 = undefined;
        {
            try openStore(a, dir);
            defer closeStore(a);
            ids = try fill(arena, 40);
            const adapter = graph_store.getGlobalAdapter().?;
            try graph_store.getGlobalStore(a).createGraph("other");
            {
                const lock = graph_store.acquireGraphWriteLock("other");
                defer graph_store.releaseGraphLock(lock);
                _ = try adapter.createNode("other", &.{"Elsewhere"});
            }
            try adapter.checkpointAllLight();
            w = std.fmt.bytesToHex(adapter.registeredGraphUuid("w").?, .lower);
            other = std.fmt.bytesToHex(adapter.registeredGraphUuid("other").?, .lower);
        }
        const graph_dir = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, &w });
        const cut = case.damage == .cut_log or case.damage == .cut_log_closed;
        const name = if (case.damage == .labels) "labels.dict" else if (cut) "graph.wal" else "free.store";
        const damaged_files = try filesNamed(arena, graph_dir, name);
        try testing.expectEqual(@as(usize, 16), damaged_files.len);
        const damageFree = struct {
            fn f(files: []const []const u8) !void {
                for (files) |path| {
                    const x = try std.Io.Dir.cwd().openFile(fsIo(), path, .{ .mode = .read_write });
                    defer x.close(fsIo());
                    try x.writePositionalAll(fsIo(), "DAMAGED!DAMAGED!", 0);
                }
            }
        }.f;
        const cutLogs = struct {
            fn f(files: []const []const u8) !void {
                for (files) |path| {
                    const x = try std.Io.Dir.cwd().openFile(fsIo(), path, .{ .mode = .read_write });
                    defer x.close(fsIo());
                    try x.writePositionalAll(fsIo(), "\xff\xff\xff", (try x.stat(fsIo())).size);
                }
            }
        }.f;
        switch (case.damage) {
            .free => try damageFree(damaged_files),
            .labels => {
                const from = (try filesNamed(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, &other }), name))[0];
                const bytes = try std.Io.Dir.cwd().readFileAlloc(fsIo(), from, arena, .unlimited);
                for (damaged_files[1..]) |path| try std.Io.Dir.cwd().writeFile(fsIo(), .{ .sub_path = path, .data = bytes });
            },
            .cut_log_closed => try cutLogs(damaged_files),
            else => {},
        }
        try openStore(a, dir);
        defer closeStore(a);
        const adapter = graph_store.getGlobalAdapter().?;
        if (case.touched) {
            if (adapter.getNodeProperty("w", ids[0], "k", arena)) |_| return error.GraphOpened else |_| {}
        }
        if (case.damage == .cut_log) try adapter.setNodeProperty("w", ids[0], "k", .{ .Int = 1 });
        if (case.damage == .cut_log) try cutLogs(damaged_files);
        if (case.damage == .free_with_log) {
            for (ids, 0..) |id, i| {
                const lock = graph_store.acquireGraphWriteLock("w");
                defer graph_store.releaseGraphLock(lock);
                try adapter.setNodeProperty("w", id, "k", .{ .Int = @intCast(i) });
            }
            try damageFree(damaged_files);
        }
        const refused = case.damage == .free or case.damage == .labels or case.damage == .cut_log;
        for ([_]bool{ false, true }) |allow| {
            var mgr = try backup.BackupManager.init(a, scratch.path(), .{ .allow_damaged = allow }, graph_store.getGlobalStore(a));
            defer mgr.deinit();
            const err: ?anyerror = if (mgr.writeFullBackupFile(file)) |_| null else |e| e;
            const expected: ?anyerror = if (refused and !allow) error.BackupStoreDamaged else null;
            var text: std.Io.Writer.Allocating = .init(arena);
            for (mgr.damaged()) |g| try text.writer.print("{f}\n", .{g});
            std.debug.print("{any}, allowed {}: {?t}: {s}\n", .{ case, allow, err, text.written() });
            const named = std.mem.indexOf(u8, text.written(), "'w'") != null and std.mem.indexOf(u8, text.written(), name) != null;
            if (!sameError(err, expected) or named != refused or mgr.damaged().len != @intFromBool(refused)) wrong += 1;
            if (err == null and ((try backup.readBackupHeader(file)).header.damaged != 0) != refused) wrong += 1;
        }
        const target = try std.fmt.allocPrint(arena, "{s}/restored", .{scratch.path()});
        var side = try backup.restoreBackupInto(a, file, target, .{ .verify_auth = acceptAuth });
        defer side.deinit();
        for (side.graphs) |g| std.debug.print("    restored {f}\n", .{g});
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "3 a manifest that cannot be opened fails the backup, and is not called damaged" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.heap.smp_allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scratch = try test_scratch.ScratchDir.create("unopened");
    defer scratch.remove();
    const dir = try std.fmt.allocPrint(arena, "{s}/data", .{scratch.path()});
    try openStore(a, dir);
    defer closeStore(a);
    a.free(try fill(a, 20));
    const shard = std.fs.path.dirname((try filesNamed(arena, dir, "var.store"))[0]).?;
    // Every open of it fails, as with no file descriptor left.
    for ([_][]const u8{ "manifest.a", "manifest.b" }) |m| {
        const path = try std.fs.path.join(arena, &.{ shard, m });
        std.Io.Dir.cwd().deleteFile(fsIo(), path) catch |err| if (err != error.FileNotFound) return err;
        try std.Io.Dir.cwd().symLink(fsIo(), m, path, .{});
    }
    var mgr = try backup.BackupManager.init(a, scratch.path(), .{}, graph_store.getGlobalStore(a));
    defer mgr.deinit();
    try testing.expectError(error.SymLinkLoop, mgr.writeFullBackupFile(try std.fmt.allocPrint(arena, "{s}/b.backup", .{scratch.path()})));
    try testing.expectEqual(@as(usize, 0), mgr.damaged().len);
}

test "3 a large graph with a shard whose manifests cannot be read is named, and backed up if that is allowed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.heap.smp_allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scratch = try test_scratch.ScratchDir.createOnDisk("manifests");
    defer scratch.remove();
    const dir = try std.fmt.allocPrint(arena, "{s}/data", .{scratch.path()});
    const file = try std.fmt.allocPrint(arena, "{s}/b.backup", .{scratch.path()});
    {
        try openStore(a, dir);
        defer closeStore(a);
        a.free(try fill(a, 8000));
    }
    var shard: []const u8 = "";
    for (try filesNamed(arena, dir, "var.store")) |path| {
        const size = (try std.Io.Dir.cwd().statFile(fsIo(), path, .{})).size;
        // More than is copied while writers wait.
        if (size > 9 << 20) shard = std.fs.path.dirname(path).?;
    }
    try testing.expect(shard.len > 0);
    for ([_][]const u8{ "manifest.a", "manifest.b" }) |m| {
        try std.Io.Dir.cwd().writeFile(fsIo(), .{ .sub_path = try std.fs.path.join(arena, &.{ shard, m }), .data = "DAMAGED!" ** 20 });
    }
    try openStore(a, dir);
    defer closeStore(a);
    for ([_]bool{ false, true }) |allow| {
        var mgr = try backup.BackupManager.init(a, scratch.path(), .{ .allow_damaged = allow }, graph_store.getGlobalStore(a));
        defer mgr.deinit();
        const err: ?anyerror = if (mgr.writeFullBackupFile(file)) |_| null else |e| e;
        std.debug.print("manifests damaged, allowed {}: {?t}\n", .{ allow, err });
        try testing.expectEqual(@as(?anyerror, if (allow) null else error.BackupStoreDamaged), err);
        try testing.expectEqual(@as(usize, 1), mgr.damaged().len);
        const text = try std.fmt.allocPrint(arena, "{f}", .{mgr.damaged()[0]});
        for ([_][]const u8{ "'w'", std.fs.path.basename(shard), "manifest.a", "manifest.b" }) |part| {
            try testing.expect(std.mem.indexOf(u8, text, part) != null);
        }
    }
    try testing.expect((try backup.readBackupHeader(file)).header.damaged != 0);
}
