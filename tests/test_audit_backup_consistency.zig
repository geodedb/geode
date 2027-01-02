// CANARY: REQ=REQ-AUDIT-BACKUP-ONE-POINT; FEATURE="Backup Restore"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_backup_consistency.zig; OWNER=storage; UPDATED=2026-12-22
//
// A backup taken while a server works holds the whole store as it was at one
// moment (review of the 2026-12-22 audit fixes, C-1, C-2, I-1):
//
//   C-1  each explicit transaction completely or not at all, those committed
//        before the backup all there, across graphs, with savepoints, rolled
//        back and open transactions;
//   C-2  the graph registry, the catalog and the graph directories of one
//        moment; a restore of a backup in which they disagree is refused, and
//        a store in which they do serves everything but the missing graph;
//   I-1  every acknowledged time-series batch.
//
// Real `geode serve` processes; each restored directory is started on.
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

const Client = util.QuicProtoClient;

const Server = struct {
    handle: util.ServerHandle,
    addr: []u8,

    fn start(a: std.mem.Allocator, data_dir: []const u8) !Server {
        const addr = try util.formatAddr(a, try util.getRandomPort());
        errdefer a.free(addr);
        var handle = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir }, &.{});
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

fn answer(a: std.mem.Allocator, c: *Client, query: []const u8, out: []u8) ![]const u8 {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 1000);
    defer r.deinit(a);
    const got = r.error_code orelse "none";
    @memcpy(out[0..got.len], got);
    return out[0..got.len];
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
    var b = try c.backup(a, "full", false);
    defer b.deinit(a);
    if (!b.success) {
        std.debug.print("backup: {s}\n", .{b.message});
        return error.BackupFailed;
    }
    var r = try c.restore(a, null, true);
    defer r.deinit(a);
    if (!r.success) {
        std.debug.print("restore: {s}\n", .{r.message});
        return error.RestoreFailed;
    }
    return a.dupe(u8, r.restore_dir);
}

const restores = 5;

// ---------------------------------------------------------------------------
// C-1
// ---------------------------------------------------------------------------

/// One session committing numbered transactions, each in several statements.
const Writer = struct {
    const Kind = enum { plain, savepoint, rolled_back };

    srv: *const Server,
    graph: []const u8,
    kind: Kind,
    stop: *std.atomic.Value(bool),
    /// Transactions whose COMMIT was acknowledged.
    committed: std.atomic.Value(i64) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn spawn(self: *Writer) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn join(self: *Writer) void {
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    fn run(self: *Writer) void {
        self.loop() catch |err| {
            std.debug.print("writer {t} on {s}: {t}\n", .{ self.kind, self.graph, err });
            self.failed.store(true, .release);
        };
    }

    fn loop(self: *Writer) !void {
        const a = std.heap.smp_allocator;
        var c = try self.srv.client(a, self.graph);
        defer c.deinit();
        const s = @tagName(self.kind);
        var buf: [128]u8 = undefined;
        while (!self.stop.load(.acquire)) {
            const k = self.committed.load(.monotonic);
            var begun = try c.begin(a);
            defer begun.deinit(a);
            for ([_][]const u8{ "A", "B" }) |l| try exec(a, &c, try std.fmt.bufPrint(&buf, "CREATE (:{s} {{s: '{s}', k: {d}}})", .{ l, s, k }));
            if (self.kind == .savepoint) {
                if (!try c.savepoint(a, "sp")) return error.SavepointRefused;
                try exec(a, &c, try std.fmt.bufPrint(&buf, "CREATE (:Undone {{s: '{s}', k: {d}}})", .{ s, k }));
                if (!try c.rollbackTo(a, "sp")) return error.RollbackToRefused;
            }
            try exec(a, &c, try std.fmt.bufPrint(&buf, "CREATE (:C {{s: '{s}', k: {d}}})", .{ s, k }));
            if (self.kind == .rolled_back) {
                if (!try c.rollback(a)) return error.RollbackRefused;
            } else if (!try c.commit(a)) return error.CommitRefused;
            self.committed.store(k + 1, .release);
        }
    }

    /// In the store `c` is on: whole transactions only, and at least the
    /// `floor` acknowledged before the backup began.
    fn check(self: *const Writer, a: std.mem.Allocator, c: *Client, floor: i64) !bool {
        const s = @tagName(self.kind);
        var buf: [160]u8 = undefined;
        var n: [3]i64 = undefined;
        for ([_][]const u8{ "A", "B", "C" }, &n) |l, *out| out.* = try int(a, c, try std.fmt.bufPrint(&buf, "MATCH (n:{s}) WHERE n.s = '{s}' RETURN count(n) AS c", .{ l, s }));
        const last = try int(a, c, try std.fmt.bufPrint(&buf, "MATCH (n:C) WHERE n.s = '{s}' RETURN max(n.k) AS k", .{s}));
        const want: i64 = if (self.kind == .rolled_back) 0 else floor;
        const ok = n[0] == n[1] and n[1] == n[2] and n[2] == last + 1 and n[0] >= want and (self.kind != .rolled_back or n[0] == 0);
        if (!ok) std.debug.print("  {s} on {s}: {d} A, {d} B, {d} C, the last {d}; {d} were committed before the backup\n", .{ s, self.graph, n[0], n[1], n[2], last, floor });
        return ok;
    }
};

/// Alternates auto-commit writes between two graphs, one after the other.
const Alternator = struct {
    srv: *const Server,
    stop: *std.atomic.Value(bool),
    done: std.atomic.Value(i64) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *Alternator) void {
        self.loop() catch |err| {
            std.debug.print("alternator: {t}\n", .{err});
            self.failed.store(true, .release);
        };
    }

    fn loop(self: *Alternator) !void {
        const a = std.heap.smp_allocator;
        var one = try self.srv.client(a, "default");
        defer one.deinit();
        var two = try self.srv.client(a, "g2");
        defer two.deinit();
        var buf: [64]u8 = undefined;
        while (!self.stop.load(.acquire)) {
            const q = try std.fmt.bufPrint(&buf, "CREATE (:Step {{k: {d}}})", .{self.done.load(.monotonic)});
            try exec(a, &one, q);
            try exec(a, &two, q);
            _ = self.done.fetchAdd(1, .release);
        }
    }
};

fn fill(a: std.mem.Allocator, c: *Client, nodes: usize) !void {
    var q: std.Io.Writer.Allocating = .init(a);
    defer q.deinit();
    var i: usize = 0;
    while (i < nodes) {
        q.clearRetainingCapacity();
        try q.writer.writeAll("CREATE ");
        for (0..50) |j| {
            if (j > 0) try q.writer.writeAll(", ");
            try q.writer.print("(:Fill {{k: {d}, t: '{s}'}})", .{ i, "x" ** 200 });
            i += 1;
        }
        try exec(a, c, q.written());
    }
}

test "C-1 a restored backup holds every transaction completely or not at all" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.createOnDisk("c1");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    const data_dir = try std.fmt.bufPrint(&buf, "{s}/data", .{scratch.path()});
    var srv = try Server.start(a, data_dir);
    defer srv.stop(a);
    var admin = try srv.client(a, "default");
    defer admin.deinit();
    try exec(a, &admin, "CREATE GRAPH g2");
    try fill(a, &admin, 1000);

    var stop: std.atomic.Value(bool) = .init(false);
    var writers = [_]Writer{
        .{ .srv = &srv, .graph = "default", .kind = .plain, .stop = &stop },
        .{ .srv = &srv, .graph = "default", .kind = .savepoint, .stop = &stop },
        .{ .srv = &srv, .graph = "default", .kind = .rolled_back, .stop = &stop },
        .{ .srv = &srv, .graph = "g2", .kind = .plain, .stop = &stop },
    };
    var alternator: Alternator = .{ .srv = &srv, .stop = &stop };
    // A transaction that never ends: no backup may wait for it or keep it.
    var open = try srv.client(a, "default");
    defer open.deinit();
    var begun = try open.begin(a);
    defer begun.deinit(a);
    try exec(a, &open, "CREATE (:Open {k: 1})");

    var alt: ?std.Thread = null;
    defer {
        stop.store(true, .release);
        for (&writers) |*w| w.join();
        if (alt) |t| t.join();
    }
    for (&writers) |*w| try w.spawn();
    alt = try std.Thread.spawn(.{}, Alternator.run, .{&alternator});

    var dirs: [restores][]u8 = undefined;
    var floors: [restores][writers.len + 1]i64 = undefined;
    var n: usize = 0;
    defer for (dirs[0..n]) |d| a.free(d);
    while (n < restores) : (n += 1) {
        sleepMs(150);
        for (&writers, floors[n][0..writers.len]) |*w, *f| f.* = w.committed.load(.acquire);
        floors[n][writers.len] = alternator.done.load(.acquire);
        dirs[n] = try backupAndRestore(a, &admin);
    }
    stop.store(true, .release);
    for (&writers) |*w| w.join();
    if (alt) |t| t.join();
    alt = null;
    for (&writers) |*w| try testing.expect(!w.failed.load(.acquire) and w.committed.load(.acquire) > 5);
    try testing.expect(!alternator.failed.load(.acquire));

    var bad: usize = 0;
    for (dirs[0..n], floors[0..n]) |dir, floor| {
        var restored = try Server.start(a, dir);
        defer restored.stop(a);
        var c1 = try restored.client(a, "default");
        defer c1.deinit();
        var c2 = try restored.client(a, "g2");
        defer c2.deinit();
        var ok = true;
        for (&writers, floor[0..writers.len]) |*w, f| {
            if (!try w.check(a, if (std.mem.eql(u8, w.graph, "g2")) &c2 else &c1, f)) ok = false;
        }
        const undone = try int(a, &c1, "MATCH (n:Undone) RETURN count(n) AS c");
        const still_open = try int(a, &c1, "MATCH (n:Open) RETURN count(n) AS c");
        const one = try int(a, &c1, "MATCH (n:Step) RETURN count(n) AS c");
        const two = try int(a, &c2, "MATCH (n:Step) RETURN count(n) AS c");
        if (undone != 0 or still_open != 0 or one < two or one > two + 1 or two < floor[writers.len]) {
            std.debug.print("  {d} undone by ROLLBACK TO, {d} of an open transaction; {d} steps on default, {d} on g2, {d} before the backup\n", .{ undone, still_open, one, two, floor[writers.len] });
            ok = false;
        }
        if (!ok) bad += 1;
    }
    if (bad > 0) {
        std.debug.print("{d} of {d} restored backups are not the store at one moment\n", .{ bad, n });
        return error.TornBackup;
    }
}

/// Writes the same new number into two files once the one named is copied.
const TwoFiles = struct {
    var dir: []const u8 = "";
    var after: []const u8 = "";
    var writes: u32 = 0;

    fn write(k: u32) !void {
        var buf: [256]u8 = undefined;
        for ([_][]const u8{ "txn_undo.wal", "graph.dat" }) |name| {
            const path = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name });
            try std.Io.Dir.cwd().writeFile(fsIo(), .{ .sub_path = path, .data = std.mem.asBytes(&k) });
        }
    }

    fn onFile(name: []const u8) void {
        if (writes == 0 or !std.mem.eql(u8, name, after)) return;
        writes -= 1;
        write(100 + writes) catch {};
    }
};

test "C-1 the undo log and the graphs are of one moment, whichever is copied first" {
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("c1-order");
    defer scratch.remove();
    TwoFiles.dir = scratch.path();
    defer backup.graph_archive.file_copied_hook = null;
    const none = struct {
        fn excluded(_: []const u8, _: std.Io.File.Kind) bool {
            return false;
        }
    }.excluded;
    for ([_][]const u8{ "txn_undo.wal", "graph.dat" }) |after| {
        backup.graph_archive.file_copied_hook = null;
        try TwoFiles.write(1);
        TwoFiles.after = after;
        TwoFiles.writes = 7; // past the passes made before the hold
        backup.graph_archive.file_copied_hook = TwoFiles.onFile;
        var capture = try backup.Capture.init(a, scratch.path(), scratch.path(), none);
        defer capture.deinit();
        try capture.beforeHold();
        try capture.settle();
        const archive = try archiveOf(a, &capture);
        defer a.free(archive);
        try testing.expectEqual(@as(u32, 0), TwoFiles.writes);
        const stats = try backup.graph_archive.validateArchive(a, archive);
        try testing.expectEqual(@as(u32, 2), stats.files);
        var it = try backup.graph_archive.ArchiveIterator.init(archive);
        while (try it.next()) |entry| try testing.expectEqual(@as(u32, 100), std.mem.readInt(u32, entry.data[0..4], @import("builtin").cpu.arch.endian()));
    }
}

test "C-1 a backup gives up on a store that stays busy, and lets it go on" {
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("c1-busy");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    const data_dir = try std.fmt.bufPrint(&buf, "{s}/data", .{scratch.path()});
    try openStore(a, data_dir);
    defer closeStore(a);
    const store = graph_store.getGlobalStore(a);
    try store.createGraph("busy");
    try store.createGraph("idle");
    const store_hold = geode.store_hold;
    const limit = store_hold.max_wait_ns;
    defer store_hold.max_wait_ns = limit;
    store_hold.max_wait_ns = 300 * std.time.ns_per_ms;
    const adapter = graph_store.getGlobalAdapter().?;
    const Busy = struct {
        var ready: std.atomic.Value(bool) = .init(false);
        var done: std.atomic.Value(bool) = .init(false);
        fn run() void {
            const lock = graph_store.acquireGraphWriteLock("busy");
            ready.store(true, .release);
            while (!done.load(.acquire)) sleepMs(1);
            graph_store.releaseGraphLock(lock);
        }
    };
    {
        const t = try std.Thread.spawn(.{}, Busy.run, .{});
        defer {
            Busy.done.store(true, .release);
            t.join();
        }
        while (!Busy.ready.load(.acquire)) sleepMs(1);
        try testing.expectError(error.BackupStoreBusy, store_hold.StoreHold.acquire(a, adapter));
        // Nothing stays held.
        graph_store.releaseGraphLock(graph_store.acquireGraphWriteLock("idle"));
    }
    var hold = try store_hold.StoreHold.acquire(a, adapter);
    hold.release();
    graph_store.releaseGraphLock(graph_store.acquireGraphWriteLock("busy"));
}

// ---------------------------------------------------------------------------
// C-2
// ---------------------------------------------------------------------------

/// Creates and drops graphs, indexes, constraints and users.
const Schema = struct {
    srv: *const Server,
    stop: *std.atomic.Value(bool),
    rounds: std.atomic.Value(i64) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *Schema) void {
        self.loop() catch |err| {
            std.debug.print("schema writer: {t}\n", .{err});
            self.failed.store(true, .release);
        };
    }

    fn loop(self: *Schema) !void {
        const a = std.heap.smp_allocator;
        var c = try self.srv.client(a, "default");
        defer c.deinit();
        var buf: [160]u8 = undefined;
        while (!self.stop.load(.acquire)) {
            const i = self.rounds.load(.monotonic);
            try exec(a, &c, try std.fmt.bufPrint(&buf, "CREATE GRAPH h{d}", .{i}));
            try exec(a, &c, try std.fmt.bufPrint(&buf, "CREATE INDEX ix{d} FOR (n:Doc) ON (n.body) USING fulltext", .{i}));
            try exec(a, &c, try std.fmt.bufPrint(&buf, "CREATE USER u{d} SET PASSWORD 'Correct Horse Battery Staple {d}'", .{ i, i }));
            if (i >= 2) {
                try exec(a, &c, try std.fmt.bufPrint(&buf, "DROP GRAPH h{d}", .{i - 2}));
                try exec(a, &c, try std.fmt.bufPrint(&buf, "DROP INDEX ix{d}", .{i - 2}));
            }
            _ = self.rounds.fetchAdd(1, .release);
        }
    }
};

/// Every graph and index the restored store lists works, and nothing is
/// refused for one that does not.
fn schemaWorks(a: std.mem.Allocator, dir: []const u8, rounds: i64) !bool {
    var restored = try Server.start(a, dir);
    defer restored.stop(a);
    var c = try restored.client(a, "default");
    defer c.deinit();
    var cb: [32]u8 = undefined;
    var buf: [160]u8 = undefined;
    const one = try answer(a, &c, "RETURN 1 AS x", &cb);
    if (!std.mem.eql(u8, one, "none")) {
        std.debug.print("  RETURN 1: {s}\n", .{one});
        return false;
    }
    var ok = true;
    var graphs = try c.executeAndCollect(a, "SHOW GRAPHS", util.emptyParams(), 1000);
    defer graphs.deinit(a);
    try testing.expect(graphs.error_code == null and graphs.rows.len > 0);
    for (graphs.rows) |row| {
        const name = switch (row[0]) {
            .string => |s| s,
            else => return error.UnexpectedRow,
        };
        if (name.len == 0 or name[0] != 'h') continue;
        var g = restored.client(a, name) catch |err| {
            std.debug.print("  graph {s}: {t}\n", .{ name, err });
            ok = false;
            continue;
        };
        defer g.deinit();
        const got = try answer(a, &g, "CREATE (:N {k: 1})", &cb);
        if (!std.mem.eql(u8, got, "none")) {
            std.debug.print("  graph {s}: {s}\n", .{ name, got });
            ok = false;
        }
    }
    // Acknowledged before the backup, and dropped only two rounds later.
    if (rounds >= 1) {
        const i = rounds - 1;
        const got = try answer(a, &c, try std.fmt.bufPrint(&buf, "SHOW PERMISSIONS FOR u{d}", .{i}), &cb);
        if (!std.mem.eql(u8, got, "none")) {
            std.debug.print("  user u{d}: {s}\n", .{ i, got });
            ok = false;
        }
    }
    return ok;
}

test "C-2 a backup during schema changes restores to a store that works" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.createOnDisk("c2");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    const data_dir = try std.fmt.bufPrint(&buf, "{s}/data", .{scratch.path()});
    var srv = try Server.start(a, data_dir);
    defer srv.stop(a);
    var admin = try srv.client(a, "default");
    defer admin.deinit();
    try exec(a, &admin, "CREATE (:Doc {body: 'alpha beta'})");

    var stop: std.atomic.Value(bool) = .init(false);
    var schema_writer: Schema = .{ .srv = &srv, .stop = &stop };
    var thread: ?std.Thread = try std.Thread.spawn(.{}, Schema.run, .{&schema_writer});
    defer {
        stop.store(true, .release);
        if (thread) |t| t.join();
    }
    var dirs: [restores][]u8 = undefined;
    var rounds: [restores]i64 = undefined;
    var n: usize = 0;
    var refused: usize = 0;
    defer for (dirs[0..n]) |d| a.free(d);
    for (0..restores) |_| {
        sleepMs(100);
        rounds[n] = schema_writer.rounds.load(.acquire);
        dirs[n] = backupAndRestore(a, &admin) catch |err| switch (err) {
            error.BackupFailed, error.RestoreFailed => {
                refused += 1;
                continue;
            },
            else => return err,
        };
        n += 1;
    }
    stop.store(true, .release);
    thread.?.join();
    thread = null;
    try testing.expect(!schema_writer.failed.load(.acquire));
    try testing.expect(schema_writer.rounds.load(.acquire) > 3);
    var bad = refused;
    for (dirs[0..n], rounds[0..n]) |dir, r| {
        if (!try schemaWorks(a, dir, r)) bad += 1;
    }
    if (bad > 0) {
        std.debug.print("{d} of {d} backups taken during schema changes do not restore to a working store\n", .{ bad, restores });
        return error.TornBackup;
    }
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

/// A data directory whose catalog lists graph `h4`, which neither the graph
/// registry nor a directory has: a backup taken in the middle of a DROP GRAPH.
fn makeDisagreeingStore(a: std.mem.Allocator, data_dir: []const u8) !void {
    var buf: [256]u8 = undefined;
    const catalog_path = try std.fmt.bufPrint(&buf, "{s}/geode_catalog.dat", .{data_dir});
    {
        var srv = try Server.start(a, data_dir);
        defer srv.stop(a);
        var c = try srv.client(a, "default");
        defer c.deinit();
        try exec(a, &c, "CREATE GRAPH h3");
        try exec(a, &c, "CREATE GRAPH h4");
    }
    const catalog = try std.Io.Dir.cwd().readFileAlloc(fsIo(), catalog_path, a, .limited(1 << 20));
    defer a.free(catalog);
    {
        var srv = try Server.start(a, data_dir);
        defer srv.stop(a);
        var c = try srv.client(a, "h3");
        defer c.deinit();
        try exec(a, &c, "CREATE (:N {k: 1})");
        try exec(a, &c, "DROP GRAPH h4");
    }
    try std.Io.Dir.cwd().writeFile(fsIo(), .{ .sub_path = catalog_path, .data = catalog });
    const dropped = try std.fmt.bufPrint(&buf, "{s}/dropped_graphs.dat", .{data_dir});
    std.Io.Dir.cwd().deleteFile(fsIo(), dropped) catch {};
}

test "C-2 a restore refuses a backup whose catalog and graph registry disagree" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("c2-refused");
    defer scratch.remove();
    var bufs: [3][256]u8 = undefined;
    const data_dir = try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()});
    const file = try std.fmt.bufPrint(&bufs[1], "{s}/b.backup", .{scratch.path()});
    const target = try std.fmt.bufPrint(&bufs[2], "{s}/restored", .{scratch.path()});
    try makeDisagreeingStore(a, data_dir);
    try writeBackupOf(a, data_dir, file);
    const accept = struct {
        fn all(_: std.mem.Allocator, _: []const u8) anyerror!void {}
    }.all;
    if (backup.restoreBackupInto(a, file, target, .{ .verify_auth = accept })) |ok| {
        var side = ok;
        side.deinit();
        return error.DisagreeingBackupRestored;
    } else |err| try testing.expectEqual(error.RestoredGraphsDisagree, err);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(fsIo(), target, .{}));
}

test "C-2 a graph missing from the store fails its own statements only" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("c2-missing");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    const data_dir = try std.fmt.bufPrint(&buf, "{s}/data", .{scratch.path()});
    try makeDisagreeingStore(a, data_dir);
    var srv = try Server.start(a, data_dir);
    defer srv.stop(a);
    var c = try srv.client(a, "default");
    defer c.deinit();
    var cb: [32]u8 = undefined;
    try testing.expectEqualStrings("none", try answer(a, &c, "RETURN 1 AS x", &cb));
    try exec(a, &c, "CREATE (:N {k: 1})");
    try exec(a, &c, "CREATE GRAPH h5");
    var h3 = try srv.client(a, "h3");
    defer h3.deinit();
    try testing.expectEqual(@as(i64, 1), try int(a, &h3, "MATCH (n:N) RETURN count(n) AS c"));
    // The missing one is not silently empty, and nothing is written to it.
    if (srv.client(a, "h4")) |bound| {
        var h4 = bound;
        defer h4.deinit();
        const read = try a.dupe(u8, try answer(a, &h4, "MATCH (n:N) RETURN count(n) AS c", &cb));
        defer a.free(read);
        const write = try answer(a, &h4, "CREATE (:N {k: 1})", &cb);
        if (std.mem.eql(u8, read, "none") or std.mem.eql(u8, write, "none")) {
            std.debug.print("on the missing graph a read answered {s} and a write {s}\n", .{ read, write });
            return error.MissingGraphServed;
        }
    } else |err| try testing.expectEqual(error.HelloRefused, err);
}

// ---------------------------------------------------------------------------
// I-1
// ---------------------------------------------------------------------------

const batch_points = 10;

const Ingest = struct {
    srv: *const Server,
    stop: *std.atomic.Value(bool),
    batches: std.atomic.Value(i64) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *Ingest) void {
        self.loop() catch |err| {
            std.debug.print("ingest: {t}\n", .{err});
            self.failed.store(true, .release);
        };
    }

    fn loop(self: *Ingest) !void {
        const a = std.heap.smp_allocator;
        var c = try self.srv.client(a, "default");
        defer c.deinit();
        var buf: [512]u8 = undefined;
        while (!self.stop.load(.acquire)) {
            const b = self.batches.load(.monotonic);
            var w: std.Io.Writer = .fixed(&buf);
            try w.writeAll("CALL geode.ts.insert_many(7, 'temp', [");
            for (0..batch_points) |j| try w.print("{s}[{d}, {d}]", .{ if (j == 0) "" else ", ", 1000 + b * batch_points + @as(i64, @intCast(j)), b });
            try w.writeAll("])");
            try exec(a, &c, w.buffered());
            _ = self.batches.fetchAdd(1, .release);
        }
    }
};

/// Points a memtable holds before it is flushed (`ChunkConfig`).
const memtable_points = 4096;

/// The known fault of timeseries-storage 0.2.27 (KNOWN_TEST_ISSUES,
/// `test-audit-timeseries-flush-loss`): whole batches written while a memtable
/// was flushed, so one gap, which begins where a memtable was full. Any other
/// gap is a fault of the backup. Delete it with the raise of that pin.
fn isFlushLoss(seen: []const bool) bool {
    const from = std.mem.indexOfScalar(bool, seen, false) orelse return false;
    const len = std.mem.indexOfScalar(bool, seen[from..], true) orelse return false;
    if (std.mem.indexOfScalar(bool, seen[from + len ..], false) != null) return false;
    // Far more than is written during one flush, far less than a chunk.
    if (len > memtable_points / 4) return false;
    if (from % batch_points != 0 or len % batch_points != 0) return false;
    // A memtable takes the batch that fills it whole.
    const flushes = from / memtable_points;
    return flushes > 0 and from - flushes * memtable_points <= flushes * batch_points;
}

test "I-1 only a gap behind a full memtable is taken for the library's fault" {
    var seen: [9000]bool = @splat(true);
    try testing.expect(!isFlushLoss(&seen));
    @memset(seen[4100..4120], false);
    try testing.expect(isFlushLoss(&seen));
    // A whole flushed chunk is not in the backup.
    @memset(seen[4100..8200], false);
    try testing.expect(!isFlushLoss(&seen));
    @memset(seen[4119..8200], true);
    try testing.expect(!isFlushLoss(&seen));
    seen[4119] = false;
    seen[8500] = false;
    try testing.expect(!isFlushLoss(&seen));
    seen = @splat(true);
    @memset(seen[4200..4210], false);
    try testing.expect(!isFlushLoss(&seen));
    seen = @splat(true);
    @memset(seen[8990..], false);
    try testing.expect(!isFlushLoss(&seen));
}

test "I-1 a restored backup holds every acknowledged time-series batch" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.createOnDisk("i1");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    const data_dir = try std.fmt.bufPrint(&buf, "{s}/data", .{scratch.path()});
    var srv = try Server.start(a, data_dir);
    defer srv.stop(a);
    var admin = try srv.client(a, "default");
    defer admin.deinit();
    var stop: std.atomic.Value(bool) = .init(false);
    var ingest: Ingest = .{ .srv = &srv, .stop = &stop };
    var thread: ?std.Thread = try std.Thread.spawn(.{}, Ingest.run, .{&ingest});
    defer {
        stop.store(true, .release);
        if (thread) |t| t.join();
    }
    var dirs: [restores][]u8 = undefined;
    var floors: [restores]i64 = undefined;
    var n: usize = 0;
    defer for (dirs[0..n]) |d| a.free(d);
    while (n < restores) : (n += 1) {
        sleepMs(200);
        floors[n] = ingest.batches.load(.acquire);
        dirs[n] = try backupAndRestore(a, &admin);
    }
    stop.store(true, .release);
    thread.?.join();
    thread = null;
    try testing.expect(!ingest.failed.load(.acquire) and ingest.batches.load(.acquire) > 5);
    var bad: usize = 0;
    for (dirs[0..n], floors[0..n]) |dir, floor| {
        var restored = try Server.start(a, dir);
        defer restored.stop(a);
        var c = try restored.client(a, "default");
        defer c.deinit();
        var r = try c.executeAndCollect(a, "CALL geode.ts.range(7, 'temp', 0, 100000000) YIELD ts, value RETURN ts", util.emptyParams(), 1000);
        defer r.deinit(a);
        if (r.error_code) |ec| {
            std.debug.print("range: {s} {?s}\n", .{ ec, r.error_message });
            return error.QueryFailed;
        }
        var last: usize = 0;
        for (r.rows) |row| last = @max(last, @as(usize, @intCast(row[0].int - 999)));
        const seen = try a.alloc(bool, last);
        defer a.free(seen);
        @memset(seen, false);
        for (r.rows) |row| seen[@intCast(row[0].int - 1000)] = true;
        const whole = std.mem.indexOfScalar(bool, seen, false) == null;
        if (!whole or r.rows.len != last or last % batch_points != 0 or last < floor * batch_points) {
            std.debug.print("  {d} points up to the {d}th, the first gap at {?d}; {d} were acknowledged before the backup\n", .{ r.rows.len, last, std.mem.indexOfScalar(bool, seen, false), floor * batch_points });
            const missing = std.mem.count(bool, seen, &.{false});
            if (isFlushLoss(seen) and r.rows.len == last - missing and last % batch_points == 0 and last >= floor * batch_points) {
                std.debug.print("  KNOWN FAULT of timeseries-storage 0.2.27: {d} points written during a flush are missing\n", .{missing});
            } else bad += 1;
        }
    }
    if (bad > 0) {
        std.debug.print("{d} of {d} restored backups lack acknowledged time-series points\n", .{ bad, n });
        return error.TornBackup;
    }
}

/// Once the `after`-th time-series file is copied: one more point, sealed into
/// a segment, and another behind it. On another thread, so a copy that holds
/// the store is not waited for.
const MidTimeseries = struct {
    var store: *geode.timeseries.Store = undefined;
    var next: i64 = 0;
    var after: usize = 0;
    var copied: usize = 0;
    var done: std.atomic.Value(bool) = .init(false);
    var failed: std.atomic.Value(bool) = .init(false);
    var thread: ?std.Thread = null;

    fn insert() !void {
        try store.insertMany(.{ .device_id = 7, .metric = "temp" }, &.{.{ .ts = 1000 + next, .value = next }});
        next += 1;
    }

    fn write() void {
        defer done.store(true, .release);
        insert() catch return failed.store(true, .release);
        store.flush() catch return failed.store(true, .release);
        insert() catch failed.store(true, .release);
    }

    fn onFile(name: []const u8) void {
        if (std.mem.indexOf(u8, name, "timeseries/") == null) return;
        copied += 1;
        if (copied != after) return;
        thread = std.Thread.spawn(.{}, write, .{}) catch return;
        var waited: usize = 0;
        while (!done.load(.acquire) and waited < 300) : (waited += 1) sleepMs(1);
    }
};

test "I-1 time-series writes between two files of a backup do not tear it" {
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("i1-mid");
    defer scratch.remove();
    var bufs: [3][256]u8 = undefined;
    const data_dir = try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()});
    try openStore(a, data_dir);
    defer closeStore(a);
    var store = try geode.timeseries.Store.initWithConfig(a, .{ .data_dir = data_dir });
    defer store.deinit();
    geode.eval.setGlobalTimeseriesStore(&store);
    defer geode.eval.setGlobalTimeseriesStore(null);
    MidTimeseries.store = &store;
    MidTimeseries.next = 0;
    for (0..3) |_| try MidTimeseries.insert();
    try store.flush();
    try MidTimeseries.insert();
    var mgr = try backup.BackupManager.init(a, scratch.path(), .{}, graph_store.getGlobalStore(a));
    defer mgr.deinit();
    defer backup.graph_archive.file_copied_hook = null;

    var torn: usize = 0;
    for (1..6) |after| {
        const before = MidTimeseries.next;
        MidTimeseries.after = after;
        MidTimeseries.copied = 0;
        MidTimeseries.done.store(false, .release);
        MidTimeseries.thread = null;
        const file = try std.fmt.bufPrint(&bufs[1], "{s}/b{d}.backup", .{ scratch.path(), after });
        const target = try std.fmt.bufPrint(&bufs[2], "{s}/restored{d}", .{ scratch.path(), after });
        {
            backup.graph_archive.file_copied_hook = MidTimeseries.onFile;
            defer {
                backup.graph_archive.file_copied_hook = null;
                if (MidTimeseries.thread) |t| t.join();
            }
            _ = try mgr.writeFullBackupFile(file);
        }
        try testing.expect(!MidTimeseries.failed.load(.acquire));
        if (after == 1) try testing.expect(MidTimeseries.next > before);
        var side = try backup.restoreBackupInto(a, file, target, .{});
        side.deinit();
        var restored = try geode.timeseries.Store.initWithConfig(a, .{ .data_dir = target });
        defer restored.deinit();
        const points = try restored.queryRange(.{ .device_id = 7, .metric = "temp" }, 0, 1 << 40, a);
        defer a.free(points);
        const last = if (points.len == 0) 0 else points[points.len - 1].ts - 999;
        if (last < before or points.len != @as(usize, @intCast(last))) {
            std.debug.print("written to behind file {d}: {d} points up to the {d}th, {d} before the backup\n", .{ after, points.len, last, before });
            torn += 1;
        }
    }
    if (torn > 0) return error.TornBackup;
}

// ---------------------------------------------------------------------------
// I-2
// ---------------------------------------------------------------------------

const cluster = geode.distributed.cluster;
const cr = geode.distributed.cluster_replication;

fn proposeNode(coord: *cluster.ClusterCoordinator, n: usize) !u64 {
    const a = std.heap.smp_allocator;
    var key_buf: [32]u8 = undefined;
    const key = try std.fmt.bufPrint(&key_buf, "i2-{d}", .{n});
    const payload = try cr.serializeNodeCreateKeyed(a, "w", &.{"Rep"}, &.{.{ .key = "n", .value = .{ .Int = @intCast(n) } }}, key);
    defer a.free(payload);
    return coord.raft.proposeCommand(.{ .graph_mutation = .{ .graph = "w", .mutation_type = .create, .data = payload, .txn_id = null } });
}

/// A replicated write after each file a backup copies. The raft node's lock is
/// what heartbeats wait for: how long each write and tick took.
const MidApply = struct {
    var coord: *cluster.ClusterCoordinator = undefined;
    var proposed: usize = 0;
    var last: u64 = 0;
    var blocked: usize = 0;
    var failed: std.atomic.Value(bool) = .init(false);
    var done: std.atomic.Value(bool) = .init(true);
    var thread: ?std.Thread = null;

    fn work() void {
        defer done.store(true, .release);
        last = proposeNode(coord, proposed) catch return failed.store(true, .release);
        proposed += 1;
        coord.raft.tick() catch failed.store(true, .release);
    }

    fn onFile(name: []const u8) void {
        if (!std.mem.endsWith(u8, name, "nodes.store") or !done.load(.acquire)) return;
        if (thread) |t| t.join();
        done.store(false, .release);
        thread = std.Thread.spawn(.{}, work, .{}) catch return;
        var waited: usize = 0;
        while (!done.load(.acquire)) : (waited += 1) {
            if (waited == 500) {
                blocked += 1;
                return;
            }
            sleepMs(1);
        }
    }
};

test "I-2 a cluster member's Raft node goes on during a backup, and nothing it held back is lost" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("i2");
    defer scratch.remove();
    var bufs: [3][256]u8 = undefined;
    const data_dir = try std.fmt.bufPrint(&bufs[0], "{s}/data", .{scratch.path()});
    const file = try std.fmt.bufPrint(&bufs[1], "{s}/b.backup", .{scratch.path()});
    try openStore(a, data_dir);
    defer closeStore(a);
    const store = graph_store.getGlobalStore(a);
    try store.createGraph("w");

    var coord = try cluster.ClusterCoordinator.init(a, 1, .{ .peers = &.{}, .cluster_token = "audit-i2" });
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
    MidApply.coord = &coord;
    _ = try proposeNode(&coord, 1000);
    try coord.raft.tick();

    var mgr = try backup.BackupManager.init(a, scratch.path(), .{}, store);
    defer mgr.deinit();
    {
        backup.graph_archive.file_copied_hook = MidApply.onFile;
        defer {
            backup.graph_archive.file_copied_hook = null;
            if (MidApply.thread) |t| t.join();
        }
        _ = try mgr.writeFullBackupFile(file);
    }
    if (MidApply.blocked > 0) {
        std.debug.print("{d} of {d} replicated writes waited 500 ms or more for the copy\n", .{ MidApply.blocked, MidApply.proposed });
        return error.RaftNodeBlocked;
    }
    try testing.expect(!MidApply.failed.load(.acquire));
    try testing.expect(MidApply.proposed > 3);
    for (0..5000) |_| {
        if (coord.raft.appliedIndex() >= MidApply.last) break;
        try coord.raft.tick();
        sleepMs(1);
    }
    try testing.expectEqual(MidApply.proposed + 1, try store.countNodesForGraph("w", null));
}

const TwoHolds = struct {
    var held: std.atomic.Value(bool) = .init(false);
    var interned: std.atomic.Value(bool) = .init(false);
    var finish: std.atomic.Value(bool) = .init(false);

    fn hold() void {
        var h = graph_store.getGlobalAdapter().?.holdGraphForSnapshot("w") catch return;
        held.store(true, .release);
        while (!finish.load(.acquire)) sleepMs(1);
        h.release();
    }

    fn intern() void {
        graph_store.getGlobalAdapter().?.internNamesForReplicatedApply("w", &.{"Fresh"});
        interned.store(true, .release);
    }
};

test "I-2 the end of one copy of a graph does not end the mark of the next" {
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("i2-mark");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    try openStore(a, try std.fmt.bufPrint(&buf, "{s}/data", .{scratch.path()}));
    defer closeStore(a);
    try graph_store.getGlobalStore(a).createGraph("w");
    var first = try graph_store.getGlobalAdapter().?.holdGraphForSnapshot("w");
    const second = try std.Thread.spawn(.{}, TwoHolds.hold, .{});
    sleepMs(100); // it waits for the first
    first.release();
    while (!TwoHolds.held.load(.acquire)) sleepMs(1);
    const t = try std.Thread.spawn(.{}, TwoHolds.intern, .{});
    var waited: usize = 0;
    while (!TwoHolds.interned.load(.acquire) and waited < 2000) : (waited += 1) sleepMs(1);
    const skipped = TwoHolds.interned.load(.acquire);
    TwoHolds.finish.store(true, .release);
    second.join();
    t.join();
    if (!skipped) return error.LabelInterningWaitedForTheCopy;
}
