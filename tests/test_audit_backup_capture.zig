// CANARY: REQ=REQ-AUDIT-BACKUP-CAPTURE; FEATURE="Backup Restore"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_backup_capture.zig; OWNER=storage; UPDATED=2026-12-23
//
// The second review of the 2026-12-22 audit's backup fixes: no changed file is
// missed however long a write takes; a member that installed a Raft snapshot
// can be backed up; nobody waits seconds for a backup that waits for a lock;
// memory does not grow with the store; what a damaged graph, an oversized
// transaction of one tenant, a long index name and a tenant drop do.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const backup = @import("storage/backup");
const geode_test_bin = @import("geode_test_bin");
const test_scratch = @import("test_scratch.zig");
const util = @import("proto_test_util.zig");

const graph_store = geode.graph_store;
const execution = geode.execution;
const Client = util.QuicProtoClient;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

fn fsIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn archiveOf(a: std.mem.Allocator, capture: *backup.Capture) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try capture.writeTo(&out.writer, null);
    return out.toOwnedSlice();
}

fn sleepMs(ms: u64) void {
    fsIo().sleep(.fromNanoseconds(@intCast(ms * std.time.ns_per_ms)), .awake) catch {};
}

fn nowNs() u64 {
    return @intCast(std.Io.Clock.awake.now(fsIo()).nanoseconds);
}

var extra_env: []const []const u8 = &.{};

const Server = struct {
    handle: util.ServerHandle,
    addr: []u8,

    fn start(a: std.mem.Allocator, data_dir: []const u8) !Server {
        const addr = try util.formatAddr(a, try util.getRandomPort());
        errdefer a.free(addr);
        var handle = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir }, extra_env);
        errdefer handle.deinit();
        try util.waitForServerReady(a, addr, 30000);
        return .{ .handle = handle, .addr = addr };
    }

    fn stop(self: *Server, a: std.mem.Allocator) void {
        if (self.handle.child.id) |pid| {
            std.posix.kill(pid, .TERM) catch {};
            var waited: usize = 0;
            while (util.processAlive(pid) and waited < 600) : (waited += 1) sleepMs(100);
        }
        self.handle.deinit();
        a.free(self.addr);
    }

    fn client(self: *const Server, a: std.mem.Allocator, graph: ?[]const u8) !Client {
        var c = try Client.connect(a, self.addr);
        errdefer c.deinit();
        var hello = try c.helloWithGraph(a, util.defaultUsername(), util.defaultPassword(), graph);
        defer hello.deinit(a);
        if (!hello.success) return error.HelloRefused;
        return c;
    }
};

/// Runs `query`; prints and fails on any error answer.
fn exec(a: std.mem.Allocator, c: *Client, query: []const u8) !void {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 1000);
    defer r.deinit(a);
    if (r.error_code) |code| {
        std.debug.print("`{s}`: {s} {?s}\n", .{ query, code, r.error_message });
        return error.QueryFailed;
    }
}

/// The integer in the first column of the only row.
fn int(a: std.mem.Allocator, c: *Client, query: []const u8) !i64 {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 1000);
    defer r.deinit(a);
    if (r.error_code) |ec| {
        std.debug.print("`{s}`: {s} {?s}\n", .{ query, ec, r.error_message });
        return error.QueryFailed;
    }
    try testing.expectEqual(@as(usize, 1), r.rows.len);
    return switch (r.rows[0][0]) {
        .int => |v| v,
        .null => -1,
        else => error.NotAnInteger,
    };
}

/// Backs up over `c` and restores the backup beside the data directory; the
/// restored directory (caller frees).
fn backupAndRestore(a: std.mem.Allocator, c: *Client) ![]u8 {
    // A statement may keep the store busy for longer than a backup waits, on a
    // slow disk; the answer says to try again.
    for (0..5) |_| {
        var b = try c.backup(a, "full", false);
        defer b.deinit(a);
        if (b.success) break;
        std.debug.print("backup: {s}\n", .{b.message});
        if (std.mem.indexOf(u8, b.message, "the store was busy for too long") == null) return error.BackupFailed;
    } else return error.BackupFailed;
    var r = try c.restore(a, null, true);
    defer r.deinit(a);
    if (!r.success) {
        std.debug.print("restore: {s}\n", .{r.message});
        return error.RestoreFailed;
    }
    return a.dupe(u8, r.restore_dir);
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

/// A full backup of `data_dir` as its files are, as a backup that held no
/// graph DDL off wrote it.
fn writeBackupOf(a: std.mem.Allocator, data_dir: []const u8, path: []const u8) !void {
    var archive = try backup.graph_archive.Builder.init(a);
    errdefer archive.deinit(a);
    var dir = try std.Io.Dir.cwd().openDir(fsIo(), data_dir, .{ .iterate = true });
    defer dir.close(fsIo());
    var it = dir.iterate();
    while (try it.next(fsIo())) |entry| {
        if (backup.isExcludedFromBackup(entry.name, entry.kind)) continue;
        const full = try std.fmt.allocPrint(a, "{s}/{s}", .{ data_dir, entry.name });
        defer a.free(full);
        if (entry.kind == .directory) _ = try archive.appendTree(a, full, entry.name) else try archive.appendFile(a, full, entry.name);
    }
    const payload = try archive.finish(a);
    defer a.free(payload);
    const header: backup.BackupHeader = .{
        .magic = backup.BACKUP_MAGIC,
        .version = backup.BACKUP_VERSION,
        .backup_type = .full,
        .timestamp = 1,
        .compression = .none,
        .payload_len = payload.len,
        .checksum = std.hash.crc.Crc32.hash(payload),
    };
    const file = try std.Io.Dir.cwd().createFile(fsIo(), path, .{});
    defer file.close(fsIo());
    try file.writePositionalAll(fsIo(), std.mem.asBytes(&header), 0);
    try file.writePositionalAll(fsIo(), payload, @sizeOf(backup.BackupHeader));
}

fn acceptAuth(_: std.mem.Allocator, _: []const u8) anyerror!void {}

fn none(_: []const u8, _: std.Io.File.Kind) bool {
    return false;
}

// ---------------------------------------------------------------------------
// 1. Every changed file is seen
// ---------------------------------------------------------------------------

/// One `pwrite` over all of a file, whose source is `size` bytes 'b' that must
/// come from disk first: the kernel stamps the file, then takes its time to
/// copy.
const SlowWrite = struct {
    cold: std.testing.TmpDir,
    fd: i32,
    source: usize,
    path: [*:0]const u8,
    /// Written holding this graph's lock, as a server's writers do.
    graph: ?[]const u8 = null,
    started: std.atomic.Value(bool) = .init(false),
    ended: std.atomic.Value(bool) = .init(false),

    const size = 192 << 20;
    const linux = std.os.linux;

    fn init(path: [*:0]const u8) !SlowWrite {
        // Not in the scratch directory, which may be in memory.
        var cold = testing.tmpDir(.{});
        errdefer cold.cleanup();
        const file = try cold.dir.createFile(fsIo(), "cold", .{ .read = true });
        const chunk = try testing.allocator.alloc(u8, 1 << 20);
        defer testing.allocator.free(chunk);
        @memset(chunk, 'b');
        for (0..size / chunk.len) |i| try file.writePositionalAll(fsIo(), chunk, i * chunk.len);
        const map = linux.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, file.handle, 0);
        if (linux.errno(map) != .SUCCESS) return error.NoMap;
        _ = linux.madvise(@ptrFromInt(map), size, linux.MADV.RANDOM);
        return .{ .cold = cold, .fd = file.handle, .source = map, .path = path };
    }

    fn deinit(self: *SlowWrite) void {
        _ = linux.munmap(@ptrFromInt(self.source), size);
        _ = linux.close(self.fd);
        self.cold.cleanup();
    }

    /// The file is `size` bytes 'a' again, and what is to be written is cold.
    fn prepare(self: *SlowWrite, old: []const u8) !void {
        try std.Io.Dir.cwd().writeFile(fsIo(), .{ .sub_path = std.mem.span(self.path), .data = old });
        _ = linux.madvise(@ptrFromInt(self.source), size, linux.MADV.DONTNEED);
        _ = linux.fsync(self.fd);
        _ = linux.fadvise(self.fd, 0, 0, linux.POSIX_FADV.DONTNEED);
        self.started.store(false, .release);
        self.ended.store(false, .release);
        sleepMs(100);
    }

    fn run(self: *SlowWrite) void {
        const lock = if (self.graph) |g| graph_store.acquireGraphWriteLock(g) else null;
        defer if (lock) |l| graph_store.releaseGraphLock(l);
        const fd = linux.open(self.path, .{ .ACCMODE = .RDWR }, 0);
        defer self.ended.store(true, .release);
        self.started.store(true, .release);
        if (linux.errno(fd) != .SUCCESS) return;
        _ = linux.pwrite(@intCast(fd), @ptrFromInt(self.source), size, 0);
        _ = linux.close(@intCast(fd));
    }

    fn waitStarted(self: *SlowWrite) void {
        while (!self.started.load(.acquire)) std.atomic.spinLoopHint();
        sleepMs(40);
    }
};

test "1 a write longer than a clock tick leaves no old bytes in the archive" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.heap.smp_allocator;
    var scratch = try test_scratch.ScratchDir.create("slow");
    defer scratch.remove();
    var bufs: [2][256]u8 = undefined;
    const store = try std.fmt.bufPrint(&bufs[0], "{s}/store", .{scratch.path()});
    try std.Io.Dir.cwd().createDirPath(fsIo(), store);
    var slow = try SlowWrite.init(try std.fmt.bufPrintZ(&bufs[1], "{s}/graph.dat", .{store}));
    defer slow.deinit();
    const old = try a.alloc(u8, SlowWrite.size);
    defer a.free(old);
    @memset(old, 'a');
    var stale: usize = 0;
    var overlapped: usize = 0;
    for (0..4) |_| {
        try slow.prepare(old);
        var capture = try backup.Capture.init(a, store, scratch.path(), none);
        defer capture.deinit();
        const t = try std.Thread.spawn(.{}, SlowWrite.run, .{&slow});
        {
            defer t.join(); // what the hold waits for
            slow.waitStarted();
            try capture.beforeHold();
            if (!slow.ended.load(.acquire)) overlapped += 1;
        }
        try capture.settle();
        const archive = try archiveOf(a, &capture);
        defer a.free(archive);
        var it = try backup.graph_archive.ArchiveIterator.init(archive);
        if (std.mem.indexOfScalar(u8, (try it.next()).?.data, 'a') != null) stale += 1;
    }
    std.debug.print("slow writes: {d} of 4 overlapped the copy, {d} left old bytes\n", .{ overlapped, stale });
    if (stale > 0) return error.StaleArchive;
}

test "1 a backup of an open store waits for the writes in progress" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = std.heap.smp_allocator;
    var scratch = try test_scratch.ScratchDir.create("slowstore");
    defer scratch.remove();
    var bufs: [4][256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()});
    const file = try std.fmt.bufPrint(&bufs[1], "{s}/b.backup", .{scratch.path()});
    try openStore(a, dir);
    defer closeStore(a);
    try graph_store.getGlobalStore(a).createGraph("w");
    var slow = try SlowWrite.init(try std.fmt.bufPrintZ(&bufs[2], "{s}/big.dat", .{dir}));
    defer slow.deinit();
    slow.graph = "w";
    const old = try a.alloc(u8, SlowWrite.size);
    defer a.free(old);
    @memset(old, 'a');
    var mgr = try backup.BackupManager.init(a, scratch.path(), .{}, graph_store.getGlobalStore(a));
    defer mgr.deinit();
    var stale: usize = 0;
    for (0..3) |_| {
        try slow.prepare(old);
        const t = try std.Thread.spawn(.{}, SlowWrite.run, .{&slow});
        {
            defer t.join();
            slow.waitStarted();
            // The newest file is another one.
            try std.Io.Dir.cwd().writeFile(fsIo(), .{ .sub_path = try std.fmt.bufPrint(&bufs[3], "{s}/zz.dat", .{dir}), .data = "new" });
            _ = try mgr.writeFullBackupFile(file);
        }
        var decoded = try backup.readBackupFile(a, file, null);
        defer decoded.deinit(a);
        var it = try backup.graph_archive.ArchiveIterator.init(decoded.archive);
        while (try it.next()) |e| {
            if (std.mem.eql(u8, e.name, "big.dat") and std.mem.indexOfScalar(u8, e.data, 'a') != null) stale += 1;
        }
    }
    std.debug.print("backups of an open store: {d} of 3 with old bytes\n", .{stale});
    if (stale > 0) return error.StaleArchive;
}

fn stampMtime(path: [*:0]const u8, seconds: isize) !void {
    const linux = std.os.linux;
    const times = [2]linux.timespec{ .{ .sec = seconds, .nsec = 0 }, .{ .sec = seconds, .nsec = 0 } };
    if (linux.errno(linux.utimensat(linux.AT.FDCWD, path, &times, 0)) != .SUCCESS) return error.StampFailed;
}

const ReplaceOnCopy = struct {
    var target: []const u8 = "";
    var with: []const u8 = "";
    var left: u32 = 0;

    /// Replaces the file just copied by one of its size and mtime.
    fn onFile(_: []const u8) void {
        if (left == 0) return;
        left -= 1;
        std.Io.Dir.cwd().rename(with, std.Io.Dir.cwd(), target, fsIo()) catch {};
    }
};

test "1 stamps from the future do not keep a backup busy, and a file renamed into place is seen" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("stamps");
    defer scratch.remove();
    var bufs: [3][256]u8 = undefined;
    const cwd = std.Io.Dir.cwd();
    const store = try std.fmt.bufPrint(&bufs[0], "{s}/store", .{scratch.path()});
    try cwd.createDirPath(fsIo(), store);
    const path = try std.fmt.bufPrintZ(&bufs[1], "{s}/graph.dat", .{store});
    const other = try std.fmt.bufPrintZ(&bufs[2], "{s}/other", .{scratch.path()});
    const now: isize = @intCast(@divTrunc(std.Io.Clock.real.now(fsIo()).nanoseconds, std.time.ns_per_s));
    // The first after a clock step backwards; the second as `cp -p` leaves it.
    for ([_]isize{ now + 3600, now - 86400 }) |stamp| {
        try cwd.writeFile(fsIo(), .{ .sub_path = path, .data = "old" });
        try cwd.writeFile(fsIo(), .{ .sub_path = other, .data = "new" });
        try stampMtime(path, stamp);
        try stampMtime(other, stamp);
        sleepMs(50);
        ReplaceOnCopy.target = path;
        ReplaceOnCopy.with = other;
        ReplaceOnCopy.left = 1;
        backup.graph_archive.file_copied_hook = ReplaceOnCopy.onFile;
        defer backup.graph_archive.file_copied_hook = null;
        var capture = try backup.Capture.init(a, store, scratch.path(), none);
        defer capture.deinit();
        try capture.beforeHold();
        try capture.settle();
        const archive = try archiveOf(a, &capture);
        defer a.free(archive);
        var it = try backup.graph_archive.ArchiveIterator.init(archive);
        try testing.expectEqualStrings("new", (try it.next()).?.data);
    }
}

// ---------------------------------------------------------------------------
// 2. A member that installed a Raft snapshot
// ---------------------------------------------------------------------------

fn seed(a: std.mem.Allocator, dir: []const u8, graphs: []const []const u8, n: usize) !void {
    var srv = try Server.start(a, dir);
    defer srv.stop(a);
    for (graphs) |g| {
        var c = try srv.client(a, g);
        defer c.deinit();
        for (0..n) |_| try exec(a, &c, "CREATE (:N {k: 1})");
    }
}

fn restoreFile(a: std.mem.Allocator, file: []const u8, target: []const u8, key_from: ?[]const u8) !void {
    var side = try backup.restoreBackupInto(a, file, target, .{ .verify_auth = acceptAuth, .hmac_key_from = key_from });
    side.deinit();
}

test "2 a member that installed a Raft snapshot is backed up and restored" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("member");
    defer scratch.remove();
    var bufs: [6][256]u8 = undefined;
    const follower = try std.fmt.bufPrint(&bufs[0], "{s}/follower", .{scratch.path()});
    const leader = try std.fmt.bufPrint(&bufs[1], "{s}/leader", .{scratch.path()});
    const file = try std.fmt.bufPrint(&bufs[2], "{s}/b.backup", .{scratch.path()});
    const older = try std.fmt.bufPrint(&bufs[3], "{s}/older.backup", .{scratch.path()});
    try seed(a, follower, &.{"w"}, 1);
    try seed(a, leader, &.{"w"}, 3);
    const manager = geode.distributed.raft_snapshot_manager;
    try openStore(a, leader);
    const snap = blk: {
        defer closeStore(a);
        break :blk try manager.encodeDurableSnapshot(a, graph_store.getGlobalAdapter().?, null);
    };
    defer a.free(snap);
    {
        try openStore(a, follower);
        defer closeStore(a);
        try manager.restoreDurableSnapshot(a, graph_store.getGlobalStore(a), graph_store.getGlobalAdapter().?, snap, .{ .index = 5, .term = 1 }, null);
        var mgr = try backup.BackupManager.init(a, scratch.path(), .{}, graph_store.getGlobalStore(a));
        defer mgr.deinit();
        _ = try mgr.writeFullBackupFile(file);
    }
    try writeBackupOf(a, follower, older);
    for ([_][]const u8{ file, older }, 0..) |f, i| {
        const target = try std.fmt.bufPrint(&bufs[4], "{s}/restored{d}", .{ scratch.path(), i });
        try restoreFile(a, f, target, follower);
        var srv = try Server.start(a, target);
        defer srv.stop(a);
        var c = try srv.client(a, "w");
        defer c.deinit();
        try testing.expectEqual(@as(i64, 3), try int(a, &c, "MATCH (n:N) RETURN count(n) AS c"));
    }
}

test "2 a restore names a graph whose catalog is older than it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("older");
    defer scratch.remove();
    var bufs: [5][256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()});
    const file = try std.fmt.bufPrint(&bufs[1], "{s}/b.backup", .{scratch.path()});
    const catalog_path = try std.fmt.bufPrint(&bufs[2], "{s}/geode_catalog.dat", .{dir});
    try seed(a, dir, &.{ "w", "v" }, 1);
    // The catalog from before "w" was dropped and made again.
    const catalog = try std.Io.Dir.cwd().readFileAlloc(fsIo(), catalog_path, a, .limited(1 << 20));
    defer a.free(catalog);
    {
        var srv = try Server.start(a, dir);
        defer srv.stop(a);
        var c = try srv.client(a, "v");
        defer c.deinit();
        try exec(a, &c, "DROP GRAPH w");
        try exec(a, &c, "CREATE GRAPH w");
        var w = try srv.client(a, "w");
        defer w.deinit();
        try exec(a, &w, "CREATE (:N {k: 1})");
    }
    try std.Io.Dir.cwd().writeFile(fsIo(), .{ .sub_path = catalog_path, .data = catalog });
    // A member that installed a snapshot has such a catalog as a rule.
    for ([_]bool{ false, true }, 0..) |member, i| {
        const target = try std.fmt.bufPrint(&bufs[3], "{s}/restored{d}", .{ scratch.path(), i });
        if (member) try std.Io.Dir.cwd().writeFile(fsIo(), .{ .sub_path = try std.fmt.bufPrint(&bufs[4], "{s}/raft_store.index", .{dir}), .data = "" });
        try writeBackupOf(a, dir, file);
        var side = try backup.restoreBackupInto(a, file, target, .{ .verify_auth = acceptAuth });
        defer side.deinit();
        for (side.graphs) |g| {
            const line = try std.fmt.allocPrint(a, "{f}", .{g});
            defer a.free(line);
            const warned = std.mem.indexOf(u8, line, "older") != null;
            if (warned != (std.mem.eql(u8, g.name, "w") and !member)) {
                std.debug.print("{s}\n", .{line});
                return error.WrongGraphNamed;
            }
        }
    }
}

test "2 graphs under each other's name and a missing directory are refused" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("swapped");
    defer scratch.remove();
    var bufs: [6][256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()});
    const file = try std.fmt.bufPrint(&bufs[1], "{s}/b.backup", .{scratch.path()});
    const target = try std.fmt.bufPrint(&bufs[2], "{s}/restored", .{scratch.path()});
    try seed(a, dir, &.{ "w", "v" }, 1);
    const ids = blk: {
        try openStore(a, dir);
        defer closeStore(a);
        const adapter = graph_store.getGlobalAdapter().?;
        break :blk [2][16]u8{ adapter.registeredGraphUuid("w").?, adapter.registeredGraphUuid("v").? };
    };
    const catalog_path = try std.fmt.bufPrint(&bufs[3], "{s}/geode_catalog.dat", .{dir});
    const catalog = try std.Io.Dir.cwd().readFileAlloc(fsIo(), catalog_path, a, .limited(1 << 20));
    defer a.free(catalog);
    const swapped = try a.dupe(u8, catalog);
    defer a.free(swapped);
    for (ids, 0..) |id, i| @memcpy(swapped[std.mem.indexOf(u8, catalog, &id).?..][0..16], &ids[1 - i]);
    try std.Io.Dir.cwd().writeFile(fsIo(), .{ .sub_path = catalog_path, .data = swapped });
    try writeBackupOf(a, dir, file);
    try testing.expectError(error.RestoredGraphsDisagree, restoreFile(a, file, target, null));

    try std.Io.Dir.cwd().writeFile(fsIo(), .{ .sub_path = catalog_path, .data = catalog });
    const graph_dir = try std.fmt.bufPrint(&bufs[4], "{s}/{s}", .{ dir, std.fmt.bytesToHex(ids[0], .lower) });
    try std.Io.Dir.cwd().deleteTree(fsIo(), graph_dir);
    try writeBackupOf(a, dir, file);
    if (restoreFile(a, file, target, null)) |_| return error.MissingGraphRestored else |_| {}
}

// ---------------------------------------------------------------------------
// 3. Nobody waits for a backup that waits
// ---------------------------------------------------------------------------

/// What a security change does: the auth DDL lock, then, some work later,
/// `__geode_security`.
const AuthChange = struct {
    var done: std.atomic.Value(bool) = .init(false);

    fn run() void {
        while (!done.load(.acquire)) {
            const guard = geode.security.auth_ddl_lock.acquire();
            sleepMs(50);
            graph_store.releaseGraphLock(graph_store.acquireGraphWriteLock(graph_store.SECURITY_GRAPH_NAME));
            guard.release();
            sleepMs(5);
        }
    }
};

const Innocent = struct {
    var done: std.atomic.Value(bool) = .init(false);
    var worst: u64 = 0;

    fn run() void {
        while (!done.load(.acquire)) {
            const t0 = nowNs();
            graph_store.releaseGraphLock(graph_store.acquireGraphWriteLock("w"));
            worst = @max(worst, nowNs() - t0);
            sleepMs(1);
        }
    }
};

test "3 a writer does not wait while a backup waits for a security change" {
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("stall");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    try openStore(a, try std.fmt.bufPrint(&buf, "{s}/data", .{scratch.path()}));
    defer closeStore(a);
    try graph_store.getGlobalStore(a).createGraph("w");
    const adapter = graph_store.getGlobalAdapter().?;
    _ = try adapter.getOrCreateGraph(graph_store.SECURITY_GRAPH_NAME);
    const change = try std.Thread.spawn(.{}, AuthChange.run, .{});
    const writer = try std.Thread.spawn(.{}, Innocent.run, .{});
    var failed: usize = 0;
    for (0..5) |_| {
        sleepMs(20);
        var hold = geode.store_hold.StoreHold.acquire(a, adapter) catch {
            failed += 1;
            continue;
        };
        hold.release();
    }
    AuthChange.done.store(true, .release);
    Innocent.done.store(true, .release);
    change.join();
    writer.join();
    std.debug.print("the writer's longest wait: {d} ms; {d} of 5 holds failed\n", .{ Innocent.worst / std.time.ns_per_ms, failed });
    try testing.expectEqual(@as(usize, 0), failed);
    try testing.expect(Innocent.worst < 300 * std.time.ns_per_ms);
}

const Loop = struct {
    srv: *const Server,
    stop: *std.atomic.Value(bool),
    users: bool,
    rounds: usize = 0,
    finished: std.atomic.Value(usize) = .init(0),
    worst: std.atomic.Value(u64) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *Loop) void {
        self.loop() catch |err| {
            std.debug.print("loop: {t}\n", .{err});
            self.failed.store(true, .release);
        };
    }

    fn loop(self: *Loop) !void {
        const a = std.heap.smp_allocator;
        var c = try self.srv.client(a, "default");
        defer c.deinit();
        var buf: [160]u8 = undefined;
        while (!self.stop.load(.acquire)) : (self.rounds += 1) {
            const t0 = nowNs();
            try exec(a, &c, if (self.users)
                try std.fmt.bufPrint(&buf, "CREATE USER u{d} SET PASSWORD 'Correct Horse Battery Staple {d}'", .{ self.rounds, self.rounds })
            else
                "CREATE (:W {k: 1})");
            const took = nowNs() - t0;
            if (took > std.time.ns_per_s) std.debug.print("a {s} took {d} ms, until {d}\n", .{ if (self.users) "CREATE USER" else "write", took / std.time.ns_per_ms, nowNs() / std.time.ns_per_ms });
            _ = self.worst.fetchMax(took, .monotonic);
            _ = self.finished.fetchAdd(1, .release);
            sleepMs(1);
        }
    }
};

test "3 every backup succeeds while users are created, and both go on during it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.createOnDisk("users");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    var srv = try Server.start(a, try std.fmt.bufPrint(&buf, "{s}/data", .{scratch.path()}));
    defer srv.stop(a);
    // Copying and compressing it takes far longer than one write.
    {
        const text = try a.alloc(u8, 200_000);
        defer a.free(text);
        var prng = std.Random.DefaultPrng.init(5);
        var c = try srv.client(a, "default");
        defer c.deinit();
        for (0..150) |_| {
            for (text) |*x| x.* = prng.random().intRangeAtMost(u8, 'a', 'z');
            const q = try std.fmt.allocPrint(a, "CREATE (:Big {{t: '{s}'}})", .{text});
            defer a.free(q);
            try exec(a, &c, q);
        }
    }
    var stop: std.atomic.Value(bool) = .init(false);
    var loops = [_]Loop{ .{ .srv = &srv, .stop = &stop, .users = true }, .{ .srv = &srv, .stop = &stop, .users = false } };
    var threads: [2]std.Thread = undefined;
    for (&loops, &threads) |*l, *t| t.* = try std.Thread.spawn(.{}, Loop.run, .{l});
    var ok: usize = 0;
    var stalled: usize = 0;
    {
        defer {
            stop.store(true, .release);
            for (threads) |t| t.join();
        }
        var admin = try srv.client(a, "default");
        defer admin.deinit();
        sleepMs(500);
        for (0..6) |_| {
            const t0 = nowNs();
            var done = [_]usize{ loops[0].finished.load(.acquire), loops[1].finished.load(.acquire) };
            var b = try admin.backup(a, "full", true);
            defer b.deinit(a);
            if (b.success) ok += 1 else std.debug.print("backup: {s}\n", .{b.message});
            for (&loops, &done) |*l, *n| {
                n.* = l.finished.load(.acquire) - n.*;
                // One can end that began before the backup, and one that waited
                // for its end.
                if (n.* <= 2) stalled += 1;
            }
            std.debug.print("backup of {d} KiB: {d} ms, meanwhile {d} users and {d} writes\n", .{ b.size_bytes >> 10, (nowNs() - t0) / std.time.ns_per_ms, done[0], done[1] });
            sleepMs(100);
        }
    }
    const worst = loops[1].worst.load(.monotonic) / std.time.ns_per_ms;
    std.debug.print("{d} of 6 backups; {d} users, {d} writes, the longest took {d} ms\n", .{ ok, loops[0].rounds, loops[1].rounds, worst });
    if (loops[0].failed.load(.acquire) or loops[1].failed.load(.acquire)) {
        const log = try srv.handle.readLogTail(a, 64 << 20);
        defer a.free(log);
        var lines = std.mem.splitScalar(u8, log, '\n');
        while (lines.next()) |line| if (std.mem.indexOf(u8, line, " ERROR ") != null) std.debug.print("{s}\n", .{line});
        return error.WriteFailedDuringBackup;
    }
    try testing.expectEqual(@as(usize, 6), ok);
    // Not a limit in milliseconds: on a busy disk one fsync takes seconds.
    try testing.expectEqual(@as(usize, 0), stalled);
}

// ---------------------------------------------------------------------------
// 4. Memory and disk space
// ---------------------------------------------------------------------------

/// Fails an allocation that would take more than `limit` bytes in all.
const Capped = struct {
    child: std.mem.Allocator,
    limit: usize,
    used: std.atomic.Value(usize) = .init(0),
    peak: std.atomic.Value(usize) = .init(0),

    fn allocator(self: *Capped) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn take(self: *Capped, n: usize) bool {
        const now = self.used.fetchAdd(n, .monotonic) + n;
        if (now > self.limit) {
            _ = self.used.fetchSub(n, .monotonic);
            return false;
        }
        _ = self.peak.fetchMax(now, .monotonic);
        return true;
    }

    fn alloc(ctx: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Capped = @ptrCast(@alignCast(ctx));
        if (!self.take(len)) return null;
        return self.child.rawAlloc(len, al, ra) orelse {
            _ = self.used.fetchSub(len, .monotonic);
            return null;
        };
    }

    fn resize(ctx: *anyopaque, m: []u8, al: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *Capped = @ptrCast(@alignCast(ctx));
        if (len > m.len and !self.take(len - m.len)) return false;
        if (!self.child.rawResize(m, al, len, ra)) {
            if (len > m.len) _ = self.used.fetchSub(len - m.len, .monotonic);
            return false;
        }
        if (len < m.len) _ = self.used.fetchSub(m.len - len, .monotonic);
        return true;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, m: []u8, al: std.mem.Alignment, ra: usize) void {
        const self: *Capped = @ptrCast(@alignCast(ctx));
        self.child.rawFree(m, al, ra);
        _ = self.used.fetchSub(m.len, .monotonic);
    }
};

test "4 a backup of a store larger than its memory limit" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    const cwd = std.Io.Dir.cwd();
    var scratch = try test_scratch.ScratchDir.createOnDisk("memory");
    defer scratch.remove();
    var bufs: [5][256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()});
    const out = try std.fmt.bufPrint(&bufs[1], "{s}/out", .{scratch.path()});
    try openStore(a, dir);
    defer closeStore(a);
    try graph_store.getGlobalStore(a).createGraph("w");
    // Half of it compresses, and its size is no multiple of a block.
    const size = (48 << 20) + 12345;
    const big = try std.heap.smp_allocator.alloc(u8, size);
    defer std.heap.smp_allocator.free(big);
    var prng = std.Random.DefaultPrng.init(1);
    prng.random().bytes(big[0 .. size / 2]);
    @memset(big[size / 2 ..], 'x');
    try cwd.writeFile(fsIo(), .{ .sub_path = try std.fmt.bufPrint(&bufs[2], "{s}/big.dat", .{dir}), .data = big });
    defer _ = unsetenv("GEODE_TDE_KEY");
    for ([_]backup.BackupConfig{
        .{},
        .{ .compression = .gzip },
        .{ .encryption = true },
        .{ .compression = .gzip, .encryption = true },
    }, 0..) |config, i| {
        if (config.encryption) _ = setenv("GEODE_TDE_KEY", "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f", 1);
        defer _ = unsetenv("GEODE_TDE_KEY");
        var capped: Capped = .{ .child = std.heap.smp_allocator, .limit = 16 << 20 };
        const file = try std.fmt.bufPrint(&bufs[3], "{s}/b{d}.backup", .{ out, i });
        {
            var mgr = try backup.BackupManager.init(capped.allocator(), out, config, graph_store.getGlobalStore(a));
            defer mgr.deinit();
            _ = try mgr.writeFullBackupFile(file);
        }
        std.debug.print("compression {t}, encryption {}: at most {d} KiB held\n", .{ config.compression, config.encryption, capped.peak.load(.monotonic) >> 10 });
        try testing.expectEqual(@as(usize, 0), capped.used.load(.monotonic));
        var decoded = try backup.readBackupFile(std.heap.smp_allocator, file, null);
        defer decoded.deinit(std.heap.smp_allocator);
        var it = try backup.graph_archive.ArchiveIterator.init(decoded.archive);
        const found = while (try it.next()) |e| {
            if (std.mem.eql(u8, e.name, "big.dat")) break std.mem.eql(u8, e.data, big);
        } else false;
        try testing.expect(found);
        // Nothing beside the backups, and nobody else may read them.
        var d = try cwd.openDir(fsIo(), out, .{ .iterate = true });
        defer d.close(fsIo());
        var files = d.iterate();
        var n: usize = 0;
        while (try files.next(fsIo())) |e| : (n += 1) {
            try testing.expect(std.mem.endsWith(u8, e.name, ".backup") and e.name[0] == 'b');
            try testing.expectEqual(@as(u32, 0o600), @intFromEnum((try d.statFile(fsIo(), e.name, .{})).permissions) & 0o777);
        }
        try testing.expectEqual(i + 1, n);
    }
}

const Copied = struct {
    var files: usize = 0;

    fn onFile(_: []const u8) void {
        files += 1;
    }
};

test "4 too little space is said before anything is copied, and killed backups leave nothing for good" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    const cwd = std.Io.Dir.cwd();
    var scratch = try test_scratch.ScratchDir.create("space");
    defer scratch.remove();
    var bufs: [5][256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()});
    const out = try std.fmt.bufPrint(&bufs[1], "{s}/out", .{scratch.path()});
    try openStore(a, dir);
    defer closeStore(a);
    try graph_store.getGlobalStore(a).createGraph("w");
    var mgr = try backup.BackupManager.init(a, out, .{ .compression = .gzip }, graph_store.getGlobalStore(a));
    defer mgr.deinit();
    const file = try std.fmt.bufPrint(&bufs[2], "{s}/b.backup", .{out});

    // What two backups left whose process was killed, and one that runs.
    const dead = try std.fmt.bufPrint(&bufs[3], "{s}/.full_1.backup.partial-1a", .{out});
    const live = try std.fmt.bufPrint(&bufs[4], "{s}/.full_2.backup.partial-2b", .{out});
    try cwd.writeFile(fsIo(), .{ .sub_path = dead, .data = "partial" });
    const running = try cwd.createFile(fsIo(), live, .{ .lock = .exclusive });
    defer running.close(fsIo());
    sleepMs(1200);
    _ = try mgr.writeFullBackupFile(file);
    try testing.expectError(error.FileNotFound, cwd.access(fsIo(), dead, .{}));
    try cwd.access(fsIo(), live, .{});
    try cwd.deleteFile(fsIo(), file);

    // 8 TiB, all of it a hole.
    const huge = try cwd.createFile(fsIo(), try std.fmt.bufPrint(&bufs[3], "{s}/huge.dat", .{dir}), .{});
    defer huge.close(fsIo());
    try huge.setLength(fsIo(), 8 << 40);
    Copied.files = 0;
    backup.graph_archive.file_copied_hook = Copied.onFile;
    defer backup.graph_archive.file_copied_hook = null;
    try testing.expectError(error.BackupNoSpace, mgr.writeFullBackupFile(file));
    try testing.expectEqual(@as(usize, 0), Copied.files);
    try testing.expectError(error.FileNotFound, cwd.access(fsIo(), file, .{}));
}

test "4 the directory of a backup is synced after the rename" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // Root opens any directory.
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("dirsync");
    defer scratch.remove();
    var bufs: [3][256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()});
    const out = try std.fmt.bufPrintZ(&bufs[1], "{s}/out", .{scratch.path()});
    try openStore(a, dir);
    defer closeStore(a);
    try graph_store.getGlobalStore(a).createGraph("w");
    var mgr = try backup.BackupManager.init(a, out, .{}, graph_store.getGlobalStore(a));
    defer mgr.deinit();
    // One that can be written to and not be opened for a sync.
    try testing.expectEqual(@as(usize, 0), std.os.linux.chmod(out, 0o300));
    defer _ = std.os.linux.chmod(out, 0o700);
    const file = try std.fmt.bufPrint(&bufs[2], "{s}/b.backup", .{out});
    try testing.expectError(error.BackupDirSyncFailed, mgr.writeFullBackupFile(file));
    try std.Io.Dir.cwd().access(fsIo(), file, .{});
}

/// COMMIT on its own connection.
const Commit = struct {
    client: *Client,
    ms: u64 = 0,

    fn run(self: *Commit) void {
        const t0 = nowNs();
        _ = self.client.commit(std.heap.smp_allocator) catch {};
        self.ms = (nowNs() - t0) / std.time.ns_per_ms;
    }
};

test "4 a client that does not read its backup holds up no COMMIT on a dropped graph" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("stalled");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    var srv = try Server.start(a, try std.fmt.bufPrint(&buf, "{s}/data", .{scratch.path()}));
    defer srv.stop(a);
    var admin = try srv.client(a, "default");
    defer admin.deinit();
    // More than a connection's flow control window takes.
    const text = try a.alloc(u8, 32 << 10);
    defer a.free(text);
    @memset(text, 'x');
    const q = try std.fmt.allocPrint(a, "CREATE (:Big {{t: '{s}'}})", .{text});
    defer a.free(q);
    for (0..400) |_| try exec(a, &admin, q);
    try exec(a, &admin, "CREATE GRAPH gone");
    var txn = try srv.client(a, "gone");
    defer txn.deinit();
    var begun = try txn.begin(a);
    defer begun.deinit(a);
    try exec(a, &admin, "DROP GRAPH gone");

    var idle = try srv.client(a, "default");
    try idle.writeMessage(.{ .backup = .{ .backup_type = "full" } });
    var packet = try idle.readPacketWait(a, .{ .while_server_alive_ms = 60000 });
    packet.deinit(a);
    // Reads none of the file.
    var commit: Commit = .{ .client = &txn };
    const t = try std.Thread.spawn(.{}, Commit.run, .{&commit});
    sleepMs(8000);
    idle.abandon();
    t.join();
    std.debug.print("COMMIT took {d} ms\n", .{commit.ms});
    try testing.expect(commit.ms < 5000);
}

test "4 a COMMIT on a dropped graph does not wait for a backup that is being made" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("commit");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    var srv = try Server.start(a, try std.fmt.bufPrint(&buf, "{s}/data", .{scratch.path()}));
    defer srv.stop(a);
    var admin = try srv.client(a, "default");
    defer admin.deinit();
    // Compressing it takes a debug build a while.
    const text = try a.alloc(u8, 200_000);
    defer a.free(text);
    var prng = std.Random.DefaultPrng.init(5);
    for (0..250) |_| {
        for (text) |*x| x.* = prng.random().intRangeAtMost(u8, 'a', 'z');
        const q = try std.fmt.allocPrint(a, "CREATE (:Big {{t: '{s}'}})", .{text});
        defer a.free(q);
        try exec(a, &admin, q);
    }
    try exec(a, &admin, "CREATE GRAPH gone");
    var txn = try srv.client(a, "gone");
    defer txn.deinit();
    var begun = try txn.begin(a);
    defer begun.deinit(a);
    try exec(a, &admin, "DROP GRAPH gone");

    const Backup = struct {
        client: *Client,
        ms: std.atomic.Value(u64) = .init(0),
        ok: bool = false,

        fn run(self: *@This()) void {
            const t0 = nowNs();
            var b = self.client.backup(std.heap.smp_allocator, "full", true) catch return;
            defer b.deinit(std.heap.smp_allocator);
            self.ok = b.success;
            self.ms.store((nowNs() - t0) / std.time.ns_per_ms, .release);
        }
    };
    var one: Backup = .{ .client = &admin };
    const t = try std.Thread.spawn(.{}, Backup.run, .{&one});
    sleepMs(2000);
    var commit: Commit = .{ .client = &txn };
    commit.run();
    const during = one.ms.load(.acquire) == 0;
    t.join();
    std.debug.print("COMMIT took {d} ms, the backup {d} ms\n", .{ commit.ms, one.ms.load(.acquire) });
    try testing.expect(one.ok);
    try testing.expect(during);
    try testing.expect(commit.ms < 3000);
}

// ---------------------------------------------------------------------------
// 5. Out of memory for a held Raft entry
// ---------------------------------------------------------------------------

const cluster = geode.distributed.cluster;
const cr = geode.distributed.cluster_replication;

/// Once the backup holds the store: a replicated write is committed while the
/// Raft node cannot allocate a copy of it.
const HeldEntry = struct {
    var coord: *cluster.ClusterCoordinator = undefined;
    var touch: []const u8 = "";
    var touched: u32 = 0;
    var ran: bool = false;
    var thread: ?std.Thread = null;

    fn refused() bool {
        return @atomicLoad(bool, &coord.raft.snapshot_job_spoiled, .acquire);
    }

    /// Proposes with memory for ever more allocations, until the one that
    /// fails is the copy of the committed entry.
    fn work() void {
        const real = coord.raft.allocator;
        defer coord.raft.allocator = real;
        for (0..60) |i| {
            var failing = testing.FailingAllocator.init(real, .{ .fail_index = i });
            coord.raft.allocator = failing.allocator();
            propose(coord, i) catch continue;
            if (refused()) return;
        }
    }

    fn onFile(_: []const u8) void {
        if (ran) return;
        if (coord.raft.applies_paused == 0) {
            // Something to copy under the hold.
            touched += 1;
            var buf: [16]u8 = undefined;
            const data = std.fmt.bufPrint(&buf, "{d:0>8}", .{touched}) catch return;
            std.Io.Dir.cwd().writeFile(fsIo(), .{ .sub_path = touch, .data = data }) catch {};
            return;
        }
        ran = true;
        thread = std.Thread.spawn(.{}, work, .{}) catch return;
        for (0..200) |_| if (!refused()) sleepMs(10);
    }
};

fn propose(coord: *cluster.ClusterCoordinator, n: usize) !void {
    const a = std.heap.smp_allocator;
    var key_buf: [32]u8 = undefined;
    const key = try std.fmt.bufPrint(&key_buf, "held-{d}", .{n});
    const payload = try cr.serializeNodeCreateKeyed(a, "w", &.{"Rep"}, &.{.{ .key = "n", .value = .{ .Int = @intCast(n) } }}, key);
    defer a.free(payload);
    _ = try coord.raft.proposeCommand(.{ .graph_mutation = .{ .graph = "w", .mutation_type = .create, .data = payload, .txn_id = null } });
}

test "5 a backup during which a committed entry could not be held back fails" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("held");
    defer scratch.remove();
    var bufs: [3][256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()});
    const file = try std.fmt.bufPrint(&bufs[1], "{s}/b.backup", .{scratch.path()});
    try openStore(a, dir);
    defer closeStore(a);
    const store = graph_store.getGlobalStore(a);
    try store.createGraph("w");
    var coord = try cluster.ClusterCoordinator.init(a, 1, .{ .peers = &.{}, .cluster_token = "audit-held" });
    defer coord.deinit();
    const saved = cluster.getGlobalClusterCoordinator();
    cluster.setGlobalClusterCoordinator(&coord);
    defer if (saved) |c| cluster.setGlobalClusterCoordinator(c) else cluster.clearGlobalClusterCoordinator();
    for (0..10_000) |_| {
        if (coord.raft.role() == .leader) break;
        try coord.raft.tick();
        sleepMs(1);
    }
    try testing.expect(coord.raft.role() == .leader);
    HeldEntry.coord = &coord;
    HeldEntry.touch = try std.fmt.bufPrint(&bufs[2], "{s}/zz.dat", .{dir});
    try std.Io.Dir.cwd().writeFile(fsIo(), .{ .sub_path = HeldEntry.touch, .data = "00000000" });
    var mgr = try backup.BackupManager.init(a, scratch.path(), .{}, store);
    defer mgr.deinit();
    const got = blk: {
        backup.graph_archive.file_copied_hook = HeldEntry.onFile;
        defer {
            backup.graph_archive.file_copied_hook = null;
            if (HeldEntry.thread) |t| t.join();
        }
        break :blk mgr.writeFullBackupFile(file);
    };
    try testing.expect(HeldEntry.ran and HeldEntry.refused());
    if (got) |_| return error.BackupOfAStoreWrittenTo else |err| try testing.expectEqual(error.BackupStoreBusy, err);
    _ = try mgr.writeFullBackupFile(file);
}

// ---------------------------------------------------------------------------
// 6. A replicated CREATE or DROP GRAPH
// ---------------------------------------------------------------------------

const ReplicatedCreate = struct {
    var done: std.atomic.Value(bool) = .init(false);
    var failed: bool = false;

    fn run() void {
        defer done.store(true, .release);
        const a = std.heap.smp_allocator;
        const out = geode.distributed.raft_apply.applyCommand(a, graph_store.getGlobalStore(a), .{ .schema_change = .{ .operation = .create_graph, .graph = "r", .schema = "" } }, 7) catch {
            failed = true;
            return;
        };
        a.free(out);
    }
};

test "6 a replicated schema change waits for the graph layout" {
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("layout");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    try openStore(a, try std.fmt.bufPrint(&buf, "{s}/data", .{scratch.path()}));
    defer closeStore(a);
    const layout = geode.graph_layout_lock;
    try testing.expect(layout.tryExclusiveUntil(0));
    const t = try std.Thread.spawn(.{}, ReplicatedCreate.run, .{});
    sleepMs(300);
    const early = ReplicatedCreate.done.load(.acquire);
    layout.releaseExclusive();
    t.join();
    try testing.expect(!ReplicatedCreate.failed);
    if (early) return error.GraphMadeDuringACopy;
}

// ---------------------------------------------------------------------------
// 7. A damaged graph
// ---------------------------------------------------------------------------

test "7 a backup and a restore name the damaged graph and keep the others" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    const tde: []const []const u8 = &.{"GEODE_TDE_KEY=000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f"};
    for ([_][]const []const u8{ &.{}, tde }) |env| {
        extra_env = env;
        defer extra_env = &.{};
        var scratch = try test_scratch.ScratchDir.create("damaged");
        defer scratch.remove();
        var bufs: [2][256]u8 = undefined;
        const dir = try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()});
        try seed(a, dir, &.{ "w", "fine" }, 40);
        // Every node page of the graph with the most of `w`'s rows: found by
        // its name in the registry of a store opened without a server.
        const hex = blk: {
            if (env.len > 0) _ = setenv("GEODE_TDE_KEY", "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f", 1);
            defer _ = unsetenv("GEODE_TDE_KEY");
            const detached = try graph_store.openDetachedAdapter(a, dir);
            defer detached.deinit();
            break :blk std.fmt.bytesToHex(detached.registeredGraphUuid("w").?, .lower);
        };
        var d = try std.Io.Dir.cwd().openDir(fsIo(), try std.fmt.bufPrint(&bufs[1], "{s}/{s}", .{ dir, &hex }), .{ .iterate = true });
        defer d.close(fsIo());
        var walker = try d.walk(a);
        defer walker.deinit();
        while (try walker.next(fsIo())) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.basename, "nodes.store")) continue;
            const f = try e.dir.openFile(fsIo(), e.basename, .{ .mode = .read_write });
            defer f.close(fsIo());
            const n = (try f.stat(fsIo())).size;
            var off: u64 = 100;
            while (off + 8 < n) : (off += 512) try f.writePositionalAll(fsIo(), "DAMAGED!", off);
        }
        var srv = try Server.start(a, dir);
        defer srv.stop(a);
        var admin = try srv.client(a, "default");
        defer admin.deinit();
        var refused = try admin.backup(a, "full", false);
        defer refused.deinit(a);
        std.debug.print("backup: {s}\n", .{refused.message});
        try testing.expect(!refused.success);
        try testing.expect(std.mem.indexOf(u8, refused.message, "'w'") != null and std.mem.indexOf(u8, refused.message, "nodes.store") != null);
        try testing.expect(std.mem.indexOf(u8, refused.message, "'fine'") == null);
        var b = try admin.backupAs(a, .{ .backup_type = "full", .allow_damaged = true });
        defer b.deinit(a);
        std.debug.print("backup: {s}\n", .{b.message});
        try testing.expect(b.success);
        try testing.expect(std.mem.indexOf(u8, b.message, "'w'") != null and std.mem.indexOf(u8, b.message, "damaged") != null);
        try testing.expect(std.mem.indexOf(u8, b.message, "'fine'") == null);
        var r = try admin.restore(a, null, true);
        defer r.deinit(a);
        std.debug.print("restore: {s}\n", .{r.message});
        try testing.expect(r.success);
        try testing.expect(std.mem.indexOf(u8, r.message, "graph 'w' is damaged") != null);
        try testing.expect(std.mem.indexOf(u8, r.message, "graph 'fine' is damaged") == null);
        try testing.expect(std.mem.indexOf(u8, r.message, "made with --allow-damaged") != null);
        {
            var threaded: std.Io.Threaded = .init(a, .{});
            defer threaded.deinit();
            const backups = try std.fs.path.join(a, &.{ std.fs.path.dirname(r.restore_dir).?, "data", "backups" });
            defer a.free(backups);
            const listed = try std.process.run(a, threaded.io(), .{ .argv = &.{ geode_test_bin.geode_exe, "backup", "list", "--dir", backups } });
            defer a.free(listed.stdout);
            defer a.free(listed.stderr);
            std.debug.print("{s}\n", .{listed.stderr});
            try testing.expect(std.mem.indexOf(u8, listed.stderr, "DAMAGED") != null);
        }
        var restored = try Server.start(a, r.restore_dir);
        defer restored.stop(a);
        var c = try restored.client(a, "fine");
        defer c.deinit();
        try testing.expectEqual(@as(i64, 40), try int(a, &c, "MATCH (n:N) RETURN count(n) AS c"));
    }
}

/// Changes the files `name` of every shard of the graph directory `dir`.
fn damageFiles(a: std.mem.Allocator, dir: []const u8, name: []const u8) !usize {
    var d = try std.Io.Dir.cwd().openDir(fsIo(), dir, .{ .iterate = true });
    defer d.close(fsIo());
    var walker = try d.walk(a);
    defer walker.deinit();
    var n: usize = 0;
    while (try walker.next(fsIo())) |e| {
        if (e.kind != .file or !std.mem.startsWith(u8, e.basename, name)) continue;
        const f = try e.dir.openFile(fsIo(), e.basename, .{ .mode = .read_write });
        defer f.close(fsIo());
        const size = (try f.stat(fsIo())).size;
        if (size < 16) continue;
        // Near the beginning: a log goes on behind it.
        try f.writePositionalAll(fsIo(), "DAMAGED!", @min(40, size / 2 - 4));
        n += 1;
    }
    return n;
}

fn localBackup(a: std.mem.Allocator, dir: []const u8, out: []const u8, allow: bool) !std.process.RunResult {
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const args = [_][]const u8{ geode_test_bin.geode_exe, "backup", "create", "--local", "--data-dir", dir, "--output", out, "--allow-damaged" };
    return std.process.run(a, threaded.io(), .{ .argv = args[0..if (allow) args.len else args.len - 1] });
}

test "7 a backup of a graph with a damaged log, manifest or label file fails and names the file" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var wrong: usize = 0;
    for ([_][]const u8{ "graph.wal", "manifest.", "labels.dict", "shard_manifest.json" }) |name| {
        var scratch = try test_scratch.ScratchDir.create("closed");
        defer scratch.remove();
        var bufs: [3][256]u8 = undefined;
        const dir = try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()});
        const out = try std.fmt.bufPrint(&bufs[1], "{s}/out.backup", .{scratch.path()});
        {
            // Killed, so the logs hold what was written.
            var srv = try Server.start(a, dir);
            defer srv.stop(a);
            for ([_][]const u8{ "w", "fine" }) |g| {
                var c = try srv.client(a, g);
                defer c.deinit();
                for (0..60) |_| try exec(a, &c, "CREATE (:N {k: 1})");
            }
            try std.posix.kill(srv.handle.child.id.?, .KILL);
        }
        const hex = blk: {
            // The graph's id, from a copy of the store that is opened.
            const copy = try std.fmt.bufPrint(&bufs[2], "{s}/copy", .{scratch.path()});
            try copyTree(a, dir, copy);
            const detached = try graph_store.openDetachedAdapter(a, copy);
            defer detached.deinit();
            break :blk std.fmt.bytesToHex(detached.registeredGraphUuid("w").?, .lower);
        };
        const changed = try damageFiles(a, try std.fmt.bufPrint(&bufs[2], "{s}/{s}", .{ dir, &hex }), name);
        try testing.expect(changed > 0);

        var srv = try Server.start(a, dir);
        defer srv.stop(a);
        var admin = try srv.client(a, "default");
        defer admin.deinit();
        var b = try admin.backup(a, "full", false);
        defer b.deinit(a);
        std.debug.print("{s}, server: {s}\n", .{ name, b.message });
        if (b.success or std.mem.indexOf(u8, b.message, "'w'") == null or std.mem.indexOf(u8, b.message, name) == null or std.mem.indexOf(u8, b.message, "'fine'") != null) wrong += 1;
        var allowed = try admin.backupAs(a, .{ .backup_type = "full", .allow_damaged = true });
        defer allowed.deinit(a);
        if (!allowed.success or std.mem.indexOf(u8, allowed.message, "'w'") == null) {
            std.debug.print("{s}, allowed: {s}\n", .{ name, allowed.message });
            wrong += 1;
        }

        // Without a server.
        const local = try std.fmt.bufPrint(&bufs[2], "{s}/copy", .{scratch.path()});
        const local_graph = try std.fs.path.join(a, &.{ local, &hex });
        defer a.free(local_graph);
        _ = try damageFiles(a, local_graph, name);
        const r = try localBackup(a, local, out, false);
        defer {
            a.free(r.stdout);
            a.free(r.stderr);
        }
        std.debug.print("{s}, --local: {any}\n{s}\n", .{ name, r.term, r.stderr[r.stderr.len -| 600..] });
        if (r.term == .exited and r.term.exited == 0) wrong += 1;
        if (std.mem.indexOf(u8, r.stderr, name) == null or std.mem.indexOf(u8, r.stderr, "'w'") == null) wrong += 1;
        if (std.Io.Dir.cwd().access(fsIo(), out, .{})) |_| {
            wrong += 1;
        } else |_| {}
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

fn copyTree(a: std.mem.Allocator, from: []const u8, to: []const u8) !void {
    var b = try backup.graph_archive.Builder.init(a);
    errdefer b.deinit(a);
    _ = try b.appendTree(a, from, "d");
    const payload = try b.finish(a);
    defer a.free(payload);
    try std.Io.Dir.cwd().createDirPath(fsIo(), to);
    _ = try backup.graph_archive.writeTree(a, to, payload, "d", false);
}

// ---------------------------------------------------------------------------
// 8. One tenant's oversized transaction
// ---------------------------------------------------------------------------

const stream_mod = geode.cdc_tenant_stream;

fn event(tenant: []const u8, id: u64) stream_mod.Event {
    return .{ .tenant = tenant, .graph = "g", .change_type = .insert, .entity_type = .node, .entity_id = id };
}

test "8 an oversized transaction is a gap for the tenants it touched only" {
    const a = testing.allocator;
    var s = try stream_mod.Stream.init(a, 8);
    defer s.deinit();
    const before = s.resumeToken();
    for (0..20) |i| try s.stage(1, i, &.{event("big", i)});
    try s.stage(1, 20, &.{event("late", 1)}); // after it was too large
    s.commitStaged(1, 0);
    _ = try s.publish(&.{event("other", 1)}, 0);
    for ([_][]const u8{ "big", "late" }) |t| try testing.expectError(error.CdcResumeGap, s.read(a, t, before, 100));
    // Whoever sees every tenant misses them too.
    try testing.expectError(error.CdcResumeGap, s.read(a, null, before, 100));
    const got = try s.read(a, "other", before, 100);
    defer stream_mod.freeEvents(a, got);
    try testing.expectEqual(@as(usize, 1), got.len);
    // From behind the commit on, `big` goes on.
    const after = s.resumeToken();
    _ = try s.publish(&.{event("big", 99)}, 0);
    const more = try s.read(a, "big", after, 100);
    defer stream_mod.freeEvents(a, more);
    try testing.expectEqual(@as(usize, 1), more.len);
}

// ---------------------------------------------------------------------------
// 9. A long full-text index name
// ---------------------------------------------------------------------------

test "9 a full-text index name of any length has a key of its own" {
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("ftsname");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    _ = setenv("GEODE_TDE_KEY", "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f", 1);
    defer _ = unsetenv("GEODE_TDE_KEY");
    const adapter = try graph_store.openDetachedAdapter(a, try std.fmt.bufPrint(&buf, "{s}/data", .{scratch.path()}));
    defer adapter.deinit();
    const mg = try adapter.getOrCreateGraph("w");
    const keys = &mg.fts_adapter.?.segment_keys.?;
    const one = try keys.derive(keys, "a" ** 2000);
    const two = try keys.derive(keys, "a" ** 1999 ++ "b");
    const short = try keys.derive(keys, "a");
    try testing.expect(!std.mem.eql(u8, &one.key, &two.key) and !std.mem.eql(u8, &one.key, &short.key));
    try testing.expect(!std.mem.eql(u8, &one.key, &one.check));
}

// ---------------------------------------------------------------------------
// 11. A tenant drop
// ---------------------------------------------------------------------------

const TenantDrop = struct {
    srv: *const Server,
    failed: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *TenantDrop) void {
        const t0 = nowNs();
        defer std.debug.print("the drop took {d} ms\n", .{(nowNs() - t0) / std.time.ns_per_ms});
        defer self.done.store(true, .release);
        self.drop() catch |err| {
            std.debug.print("drop: {t}\n", .{err});
            self.failed.store(true, .release);
        };
    }

    fn drop(self: *TenantDrop) !void {
        const a = std.heap.smp_allocator;
        var c = try self.srv.client(a, "default");
        defer c.deinit();
        try exec(a, &c, "CALL geode.tenant.drop('acme', true)");
    }
};

fn tenantClient(srv: *const Server, a: std.mem.Allocator, tenant: []const u8) !Client {
    var c = try Client.connect(a, srv.addr);
    errdefer c.deinit();
    var hello = try c.helloWith(a, util.defaultUsername(), util.defaultPassword(), "default", tenant);
    defer hello.deinit(a);
    if (!hello.success) return error.HelloRefused;
    return c;
}

test "11 a backup holds a tenant with all of its rows or not at all" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.createOnDisk("tenant");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    var srv = try Server.start(a, try std.fmt.bufPrint(&buf, "{s}/data", .{scratch.path()}));
    defer srv.stop(a);
    var admin = try srv.client(a, "default");
    defer admin.deinit();
    const rows = 6000;
    var half: usize = 0;
    var during: usize = 0;
    for (0..3) |_| {
        try exec(a, &admin, "CALL geode.tenant.create('acme')");
        {
            var c = try tenantClient(&srv, a, "acme");
            defer c.deinit();
            var q: std.Io.Writer.Allocating = .init(a);
            defer q.deinit();
            for (0..rows / 50) |_| {
                q.clearRetainingCapacity();
                try q.writer.writeAll("CREATE ");
                for (0..50) |j| try q.writer.print("{s}(:T {{k: {d}}})", .{ if (j == 0) "" else ", ", j });
                try exec(a, &c, q.written());
            }
        }
        var drop: TenantDrop = .{ .srv = &srv };
        const t = try std.Thread.spawn(.{}, TenantDrop.run, .{&drop});
        const dir = blk: {
            defer t.join();
            sleepMs(10);
            if (!drop.done.load(.acquire)) during += 1;
            break :blk try backupAndRestore(a, &admin);
        };
        defer a.free(dir);
        try testing.expect(!drop.failed.load(.acquire));
        var restored = try Server.start(a, dir);
        defer restored.stop(a);
        var c = try restored.client(a, "default");
        defer c.deinit();
        var tenants = try c.executeAndCollect(a, "CALL geode.tenant.list() YIELD tenant_id RETURN tenant_id", util.emptyParams(), 100);
        defer tenants.deinit(a);
        var listed = false;
        for (tenants.rows) |row| switch (row[0]) {
            .string => |s| if (std.mem.eql(u8, s, "acme")) {
                listed = true;
            },
            else => {},
        };
        // A store with a tenant asks every session for its own.
        var t_c = if (listed) try tenantClient(&restored, a, "acme") else try restored.client(a, "default");
        defer t_c.deinit();
        const there = try int(a, &t_c, "MATCH (n:T) RETURN count(n) AS c");
        std.debug.print("restored: {d} rows, the tenant is listed: {}\n", .{ there, listed });
        if (there != if (listed) @as(i64, rows) else 0) half += 1;
    }
    try testing.expect(during > 0);
    if (half > 0) return error.TenantDropCaughtHalfway;
}
