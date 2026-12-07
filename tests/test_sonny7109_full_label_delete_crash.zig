// SONNY-7109: a crash right after DETACH DELETE of every node of a label
// quarantined the graph on the restart (58000 DataCorruption: "hydration scan
// found 0 live node record(s) but the shard manifest counts 1").
//
// Root cause. graph-storage persists a shard's `manifest.node_count` at a
// checkpoint and, after a crash, heals it from the WAL tail it replays: each
// replayed node page adds (its live records after replay) - (its live records
// in the on-disk page before replay). That is exact only while the on-disk
// page still holds what the checkpoint counted. A checkpoint writes its pages
// first and its manifest last, so a process killed between the two (the
// server's WAL-triggered light checkpoint fires every few hundred ms under
// writes) leaves a node page on disk NEWER than the manifest: here the
// tombstone of a delete made after the previous checkpoint. The replayed
// delete then counts 0 instead of -1, the manifest keeps counting the deleted
// node, and the first-touch hydration (REQ-GQL-028) finds fewer live records
// than the manifest promises and quarantines the graph.
//
// The fix (`StorageAdapter`, `reconcileRecoveredNodeCounts`): after a
// recovery that replayed node pages, a shard whose live records disagree with
// its healed count is reconciled to its live records when the gap is within
// what the replayed pages can explain (fewer: at most their tombstoned
// records, the deletes the heal can have missed; more: at most their live
// records, the creates it can have missed). A larger gap is left in place,
// so lost or zeroed node pages still quarantine the graph.
//
// The crash is simulated in process (as tests/test_gap0910_0915_crash_recovery.zig):
// the store is abandoned without close or checkpoint. "A checkpoint killed
// after its page flush" is the shard buffer pools' `flushAll` (the
// checkpoint's step 2) with no manifest write after it.
//
// CANARY: REQ=REQ-SONNY-7109-FULL-LABEL-DELETE-CRASH; FEATURE="CrashRecovery"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_sonny7109_full_label_delete_crash.zig; OWNER=storage; UPDATED=2026-12-07

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");

const execution = geode.execution;
const graph_store = geode.graph_store;

const PAGE_SIZE: u64 = 8192;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn tmpDirRealpathAlloc(allocator: std.mem.Allocator, tmp_sub_path: []const u8) ![]u8 {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = std.process.currentPath(io(), &cwd_buf) catch return error.GetCwdFailed;
    var actual_len = cwd_len;
    while (actual_len > 0 and cwd_buf[actual_len - 1] == 0) : (actual_len -= 1) {}
    return std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/{s}", .{ cwd_buf[0..actual_len], tmp_sub_path });
}

fn execIn(alloc: std.mem.Allocator, ctx: execution.ExecutionContext, query: []const u8) !execution.ExecutionResult {
    var parsed = try geode.parseGqlOptions(query, alloc, .{});
    defer parsed.deinit();
    return execution.executeStatementWithContext(alloc, parsed.program.statements[0], ctx);
}

fn countOf(alloc: std.mem.Allocator, ctx: execution.ExecutionContext, query: []const u8) !i64 {
    const res = try execIn(alloc, ctx, query);
    try testing.expectEqual(@as(usize, 1), res.rows.len);
    return switch (res.rows[0][0]) {
        .Int => |i| i,
        else => error.ExpectedInt,
    };
}

/// The default graph's live-node count summed over its shard manifests.
fn manifestNodeCount() !u64 {
    const ad = graph_store.getGlobalAdapter() orelse return error.AdapterUnavailable;
    const mg = try ad.getDefaultGraph();
    var n: u64 = 0;
    for (mg.engine.shards) |shard| n += @atomicLoad(u64, &shard.manifest.node_count, .seq_cst);
    return n;
}

/// The first half of a checkpoint that the process did not survive: every
/// dirty page of the default graph is written to its store file, and no
/// manifest is written after it.
fn flushPagesWithoutManifest() !void {
    const ad = graph_store.getGlobalAdapter() orelse return error.AdapterUnavailable;
    const mg = try ad.getDefaultGraph();
    for (mg.engine.shards) |shard| try shard.buffer_pool.flushAll();
}

/// Zero every written page of every nodes.store under `data_dir` and remove
/// the hydration snapshots and labels.idx contents (as
/// tests/test_sonny6541_quarantine_first_read.zig), so the reopen's hydration
/// rebuilds from the damaged node store.
fn zeroNodeStores(allocator: std.mem.Allocator, data_dir: []const u8) !usize {
    var dir = try std.Io.Dir.cwd().openDir(io(), data_dir, .{ .iterate = true });
    defer dir.close(io());
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    var zeroed: usize = 0;
    var snapshots: std.ArrayList([]u8) = .empty;
    defer {
        for (snapshots.items) |p| allocator.free(p);
        snapshots.deinit(allocator);
    }
    while (try walker.next(io())) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.eql(u8, entry.basename, "labels.idx")) {
            var file = try entry.dir.openFile(io(), entry.basename, .{ .mode = .read_write });
            defer file.close(io());
            try file.setLength(io(), 0);
            continue;
        }
        if (std.mem.startsWith(u8, entry.basename, "hydration_") and std.mem.endsWith(u8, entry.basename, ".snap")) {
            try snapshots.append(allocator, try std.fmt.allocPrint(allocator, "{s}/{s}", .{ data_dir, entry.path }));
            continue;
        }
        if (!std.mem.eql(u8, entry.basename, "nodes.store")) continue;
        var file = try entry.dir.openFile(io(), entry.basename, .{ .mode = .read_write });
        defer file.close(io());
        const len = try file.length(io());
        var page: u64 = 0;
        while ((page + 1) * PAGE_SIZE <= len) : (page += 1) {
            var header: [32]u8 = undefined;
            _ = try file.readPositionalAll(io(), &header, page * PAGE_SIZE);
            if (std.mem.allEqual(u8, &header, 0)) continue;
            const zeros = [_]u8{0} ** PAGE_SIZE;
            try file.writePositionalAll(io(), &zeros, page * PAGE_SIZE);
            zeroed += 1;
        }
    }
    for (snapshots.items) |p| try std.Io.Dir.cwd().deleteFile(io(), p);
    return zeroed;
}

const Crash = enum {
    /// Killed with the deletes only in the WAL (graph-storage's heal is
    /// exact here; it passed before the fix).
    after_deletes,
    /// Killed by a checkpoint between its page flush and its manifest write.
    mid_checkpoint,
};

const Scenario = struct {
    /// Run, then a light checkpoint (the manifest counts these nodes).
    seed: []const []const u8,
    /// Run after the checkpoint, then the crash.
    after: []const []const u8,
    crash: Crash,
    /// Zero every node page on disk after the crash (genuine damage).
    zero_node_pages: bool = false,
};

const Reopened = struct {
    tmp: testing.TmpDir,
    data_dir: []u8,
    arena: std.heap.ArenaAllocator,
    session: *execution.SessionState,
    ctx: execution.ExecutionContext,

    fn alloc(self: *Reopened) std.mem.Allocator {
        return self.arena.allocator();
    }

    fn quarantined(self: *Reopened) bool {
        return graph_store.getGlobalStore(self.alloc()).graphQuarantineError(graph_store.DEFAULT_GRAPH_NAME) != null;
    }

    fn count(self: *Reopened, q: []const u8) !i64 {
        return countOf(self.alloc(), self.ctx, q);
    }

    fn destroy(self: *Reopened) void {
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        graph_store.setDataDirOverride(testing.allocator, null);
        self.arena.deinit();
        testing.allocator.free(self.data_dir);
        self.tmp.cleanup();
        testing.allocator.destroy(self);
    }
};

/// Seed, checkpoint, write, crash as `sc` says; reopen and hydrate the
/// default graph. The caller destroys the result.
fn crashAndReopen(sc: Scenario) !*Reopened {
    const allocator = testing.allocator;
    const r = try allocator.create(Reopened);
    errdefer allocator.destroy(r);
    r.tmp = testing.tmpDir(.{});
    errdefer r.tmp.cleanup();
    r.data_dir = try tmpDirRealpathAlloc(allocator, &r.tmp.sub_path);
    errdefer allocator.free(r.data_dir);

    // Arena: everything the "killed process" held leaks by design.
    var crash_arena = std.heap.ArenaAllocator.init(allocator);
    defer crash_arena.deinit();
    const aa = crash_arena.allocator();
    {
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        graph_store.setDataDirOverride(allocator, r.data_dir);
        _ = try graph_store.initGlobalStore(aa, r.data_dir);
        const catalog = try execution.ensureCatalogInstance(aa);
        const session = try aa.create(execution.SessionState);
        session.* = execution.SessionState.init(aa);
        var ctx = execution.ExecutionContext{ .catalog = catalog };
        ctx.session_state = session;

        for (sc.seed) |q| _ = try execIn(aa, ctx, q);
        const ad = graph_store.getGlobalAdapter() orelse return error.AdapterUnavailable;
        try ad.checkpointAllLight();
        for (sc.after) |q| _ = try execIn(aa, ctx, q);
        if (sc.crash == .mid_checkpoint) try flushPagesWithoutManifest();

        // Hard crash: no close, no checkpoint, no catalog cleanup.
        graph_store.abandonGlobalStoreForCrashSim();
        execution.cleanupCatalogInstance();
    }
    if (sc.zero_node_pages) try testing.expect(try zeroNodeStores(allocator, r.data_dir) > 0);

    r.arena = std.heap.ArenaAllocator.init(allocator);
    errdefer r.arena.deinit();
    const ra = r.arena.allocator();
    _ = try graph_store.initGlobalStore(ra, r.data_dir);
    const catalog = try execution.ensureCatalogInstance(ra);
    r.session = try ra.create(execution.SessionState);
    r.session.* = execution.SessionState.init(ra);
    r.ctx = execution.ExecutionContext{ .catalog = catalog };
    r.ctx.session_state = r.session;
    // The server hydrates a graph on its first read; the in-process harness
    // needs the explicit nudge.
    graph_store.getGlobalStore(ra).ensureGraphHydrated(graph_store.DEFAULT_GRAPH_NAME);
    return r;
}

// range() is half-open in Geode (SONNY-6466): 40 A nodes, 25 B nodes.
const seed_a = "UNWIND range(0, 40) AS i CREATE (:A7109 {k: i})";
const seed_b = "UNWIND range(0, 25) AS i CREATE (:B7109 {k: i})";
const delete_a = "MATCH (n:A7109) DETACH DELETE n";

test "SONNY-7109: a checkpoint killed after its page flush, right after a full-label DETACH DELETE, does not quarantine the graph" {
    const r = try crashAndReopen(.{ .seed = &.{seed_a}, .after = &.{delete_a}, .crash = .mid_checkpoint });
    defer r.destroy();
    try testing.expect(!r.quarantined());
    try testing.expectEqual(@as(i64, 0), try r.count("MATCH (n) RETURN count(n)"));
    try testing.expectEqual(@as(i64, 0), try r.count("MATCH (n:A7109) RETURN count(n)"));
    try testing.expectEqual(@as(u64, 0), try manifestNodeCount());
    // The graph takes writes and answers them.
    _ = try execIn(r.alloc(), r.ctx, "CREATE (:A7109 {k: 99})");
    try testing.expectEqual(@as(i64, 1), try r.count("MATCH (n:A7109) RETURN count(n)"));
    try testing.expectEqual(@as(u64, 1), try manifestNodeCount());
}

test "SONNY-7109: one label deleted, another kept, checkpoint killed after its page flush: counts are the survivors'" {
    const r = try crashAndReopen(.{ .seed = &.{ seed_a, seed_b }, .after = &.{delete_a}, .crash = .mid_checkpoint });
    defer r.destroy();
    try testing.expect(!r.quarantined());
    try testing.expectEqual(@as(i64, 25), try r.count("MATCH (n) RETURN count(n)"));
    try testing.expectEqual(@as(i64, 0), try r.count("MATCH (n:A7109) RETURN count(n)"));
    try testing.expectEqual(@as(i64, 25), try r.count("MATCH (n:B7109) RETURN count(n)"));
    try testing.expectEqual(@as(u64, 25), try manifestNodeCount());
}

test "SONNY-7109: creates and deletes after the checkpoint, checkpoint killed after its page flush: counts agree" {
    const r = try crashAndReopen(.{
        .seed = &.{seed_a},
        .after = &.{ seed_b, delete_a, "CREATE (:C7109 {k: 1})" },
        .crash = .mid_checkpoint,
    });
    defer r.destroy();
    try testing.expect(!r.quarantined());
    try testing.expectEqual(@as(i64, 26), try r.count("MATCH (n) RETURN count(n)"));
    try testing.expectEqual(@as(u64, 26), try manifestNodeCount());
}

test "SONNY-7109: a crash with the full-label delete only in the WAL does not quarantine the graph" {
    const r = try crashAndReopen(.{ .seed = &.{seed_a}, .after = &.{delete_a}, .crash = .after_deletes });
    defer r.destroy();
    try testing.expect(!r.quarantined());
    try testing.expectEqual(@as(i64, 0), try r.count("MATCH (n) RETURN count(n)"));
    try testing.expectEqual(@as(u64, 0), try manifestNodeCount());
}

test "SONNY-7109: lost node pages are still found after a crash recovery that replayed a delete" {
    // The WAL tail replays the one deleted node's page; every other node
    // page is zeroed on disk. The gap is far more than the replayed pages'
    // tombstones can explain, so the graph is still quarantined.
    const r = try crashAndReopen(.{
        .seed = &.{ seed_a, seed_b },
        .after = &.{"MATCH (n:A7109) WHERE n.k = 0 DETACH DELETE n"},
        .crash = .mid_checkpoint,
        .zero_node_pages = true,
    });
    defer r.destroy();
    try testing.expect(r.quarantined());
}
