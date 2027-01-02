// Audit 2026-12-22 (round 1): the queue of vector-index rebuilds a
// transaction owes, and the undo log behind it.
//
//   PR-3  a rebuild another session queues while a COMMIT flushes stays
//         queued for that session's COMMIT.
//   PR-4  COMMIT rebuilds from a snapshot read under the SHARED lock of the
//         index's own graph, and holds no graph lock while it builds.
//   PR-5  the advanced-index registry is probed under a lock.
//   PR-6  only the writer's own transaction defers its index maintenance.
//   S2    a rebuild that fails at COMMIT is logged and retried, not discarded.
//   PR-9  ending a transaction costs one pass over the undo log.
//   S1    DROP GRAPH's memory purge completes without memory.
//
// Interleavings run inside a real allocator that calls back (`Probe`) or the
// rebuild's before-swap seam; nothing sleeps.
//
// CANARY: REQ=REQ-AUDIT-PR3-REBUILD-QUEUE; FEATURE="VectorIndex"; ASPECT=RebuildQueueRegression; STATUS=TESTED; TEST=tests/test_audit_index_rebuild_queue.zig; OWNER=index; UPDATED=2026-12-22

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const sa = @import("statement_atomicity_fixture.zig");
const fx = sa.fx;

const graph_store = geode.graph_store;
const index_manager = geode.index_manager;
const txn_undo_log = geode.txn_undo_log;
const UndoLog = txn_undo_log.UndoLog;
const runs = sa.runs;
const rowsOf = sa.rowsOf;
const schema = @import("schema");
const grpc = @import("grpc_impl").impl;

fn gio() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// A real allocator that can run out of memory on demand, and calls `hook`
/// before each allocation (not from inside the hook itself).
const Probe = struct {
    child: std.mem.Allocator,
    fail: std.atomic.Value(bool) = .init(false),
    hook: ?*const fn () void = null,

    threadlocal var in_hook = false;

    fn allocator(self: *Probe) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Probe = @ptrCast(@alignCast(ctx));
        if (self.hook) |h| if (!in_hook) {
            in_hook = true;
            defer in_hook = false;
            h();
        };
        if (self.fail.load(.acquire)) return null;
        return self.child.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *Probe = @ptrCast(@alignCast(ctx));
        if (n > m.len and self.fail.load(.acquire)) return false;
        return self.child.rawResize(m, a, n, ra);
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *Probe = @ptrCast(@alignCast(ctx));
        if (n > m.len and self.fail.load(.acquire)) return null;
        return self.child.rawRemap(m, a, n, ra);
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *Probe = @ptrCast(@alignCast(ctx));
        self.child.rawFree(m, a, ra);
    }
};

/// The in-process gRPC server, with the index manager and the undo log on
/// probes.
const Env = struct {
    f: fx.Fixture,
    mgr_probe: Probe,
    undo_probe: Probe,
    over: std.atomic.Value(bool),
    watchdog: std.Thread,

    /// A deadlock ends the run, and names the test.
    fn watch(over: *std.atomic.Value(bool)) void {
        for (0..12_000) |_| {
            if (over.load(.acquire)) return;
            fx.sleepMs(10);
        }
        @panic("the test hangs");
    }

    fn init(self: *Env) !void {
        self.over = .init(false);
        self.mgr_probe = .{ .child = testing.allocator };
        self.undo_probe = .{ .child = testing.allocator };
        try self.f.init();
        index_manager.cleanupGlobalIndexManager();
        _ = try index_manager.ensureGlobalIndexManager(self.mgr_probe.allocator());
        txn_undo_log.deinitGlobalUndoLog();
        _ = txn_undo_log.getGlobalUndoLog(self.undo_probe.allocator());
        self.watchdog = try std.Thread.spawn(.{}, watch, .{&self.over});
    }
    fn deinit(self: *Env) void {
        self.over.store(true, .release);
        self.watchdog.join();
        self.mgr_probe.hook = null;
        self.undo_probe.hook = null;
        self.f.deinit();
        txn_undo_log.deinitGlobalUndoLog();
    }
};

fn mgr() *index_manager.IndexManager {
    return index_manager.getGlobalIndexManager().?;
}

fn undo() *UndoLog {
    return txn_undo_log.getGlobalUndoLog(testing.allocator);
}

fn store() *graph_store.GraphStore {
    return graph_store.getGlobalStore(testing.allocator);
}

fn rebuilds() u64 {
    const m = mgr();
    m.rebuild_mutex.lockUncancelable(gio());
    defer m.rebuild_mutex.unlock(gio());
    return m.statistics.rebuild_count;
}

fn indexedRows(key: []const u8) !usize {
    const m = mgr();
    m.rebuild_mutex.lockUncancelable(gio());
    defer m.rebuild_mutex.unlock(gio());
    const w = m.advanced_vector_indexes.get(key) orelse return error.IndexNotFound;
    return w.ids.count();
}

/// Open a transaction on this thread, leaving any other one open.
fn beginBeside() u64 {
    txn_undo_log.setThreadTxnId(0);
    undo().begin();
    return txn_undo_log.currentThreadTxnId();
}

/// What the QUIC and gRPC COMMIT handlers call once they let their lock go
/// (before the fix: `flushPendingRebuilds`, which took none).
fn flushUnlocked(graph: []const u8) void {
    if (comptime @hasDecl(UndoLog, "flushPendingRebuildsUnlocked"))
        undo().flushPendingRebuildsUnlocked(graph)
    else
        undo().flushPendingRebuilds(store());
}

// --- PR-3 -----------------------------------------------------------------

const Race = struct {
    var other_txn: u64 = 0;
    var fired: u32 = 0;
    fn queueFromOther() void {
        if (fired != 0) return;
        fired = 1;
        const mine = txn_undo_log.currentThreadTxnId();
        txn_undo_log.setThreadTxnId(other_txn);
        defer txn_undo_log.setThreadTxnId(mine);
        undo().queueAdvancedIndexRebuild("default\x1fb3") catch {};
    }
};

test "PR-3: a rebuild queued by another session during a flush is not lost" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("pr3");
    try runs(ga, s, "CREATE INDEX a3 ON A3 (ea3) USING vector WITH (metric = 'l2')");
    try runs(ga, s, "CREATE INDEX b3 ON B3 (eb3) USING vector WITH (metric = 'l2')");

    Race.other_txn = beginBeside();
    Race.fired = 0;
    _ = beginBeside();
    try undo().queueAdvancedIndexRebuild("default\x1fa3");
    try undo().commitDeferRebuilds();
    e.mgr_probe.hook = &Race.queueFromOther;
    undo().flushPendingRebuilds(store());
    e.mgr_probe.hook = null;
    try testing.expectEqual(@as(u32, 1), Race.fired);

    txn_undo_log.setThreadTxnId(Race.other_txn);
    const before = rebuilds();
    try undo().commit(store());
    try testing.expectEqual(before + 1, rebuilds());
}

// --- PR-4 -----------------------------------------------------------------

const LockSeen = struct {
    var graph: []const u8 = "";
    var held: bool = false;
    fn look() void {
        const ad = graph_store.getGlobalAdapter() orelse return;
        const mg = ad.engines.get(graph) orelse return;
        if (mg.rwlock.tryLock(gio())) mg.rwlock.unlock(gio()) else held = true;
    }
};

test "PR-4: the post-COMMIT flush reads the store under the lock of the index's own graph" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("pr4l");
    try runs(ga, s, "USE GRAPH g2");
    try runs(ga, s, "CREATE INDEX l4 ON L4 (el4) USING vector WITH (metric = 'l2')");
    try runs(ga, s, "CREATE (:L4 {k: 1, el4: vectorf32([1.0, 0.0])})");
    try testing.expectEqual(@as(usize, 1), try indexedRows("g2\x1fl4"));

    _ = beginBeside();
    try undo().queueAdvancedIndexRebuild("g2\x1fl4");
    try undo().commitDeferRebuilds();
    LockSeen.graph = "g2";
    LockSeen.held = false;
    e.mgr_probe.hook = &LockSeen.look;
    e.undo_probe.hook = &LockSeen.look;
    // The transaction's graph is g1 here, the index's is g2.
    flushUnlocked("g1");
    e.mgr_probe.hook = null;
    e.undo_probe.hook = null;
    try testing.expect(LockSeen.held);
    try testing.expectEqual(@as(usize, 1), try indexedRows("g2\x1fl4"));
}

const Writer = struct {
    var ga: std.mem.Allocator = undefined;
    var session: []const u8 = "";
    var fired: u32 = 0;
    var err: ?anyerror = null;
    fn write() void {
        runs(ga, session, "CREATE (:Other4 {k: 1})") catch |x| {
            err = x;
        };
        // A property the COMMIT wrote: that transaction is over (no 40001).
        runs(ga, session, "MATCH (n:W4) WHERE n.k = 2 SET n.seen = 1") catch |x| {
            err = x;
        };
    }
    fn hook(name: []const u8) void {
        if (!std.mem.eql(u8, name, "default\x1fw4")) return;
        fired += 1;
        if (fired != 1) return;
        const t = std.Thread.spawn(.{ .stack_size = 16 * 1024 * 1024 }, write, .{}) catch |x| {
            err = x;
            return;
        };
        t.join();
    }
};

test "PR-4: another session writes the graph while a COMMIT builds the index" {
    for ([_]bool{ true, false }) |by_request| {
        var e: Env = undefined;
        try e.init();
        defer e.deinit();
        const ga = e.f.ga();
        const s = try e.f.session("pr4a");
        const other = try e.f.session("pr4b");
        try runs(ga, s, "CREATE INDEX w4 ON W4 (ew4) USING vector WITH (metric = 'l2')");
        try runs(ga, s, "CREATE (:W4 {k: 1, ew4: vectorf32([1.0, 0.0])})");
        try runs(ga, s, "CREATE (:W4 {k: 2, ew4: vectorf32([0.0, 1.0])})");
        if (by_request) try fx.begin(ga, s) else try runs(ga, s, "START TRANSACTION");
        try runs(ga, s, "MATCH (n:W4) WHERE n.k = 2 SET n.ew4 = vectorf32([0.0, -9.0]), n.seen = 0");

        Writer.ga = ga;
        Writer.session = other;
        Writer.fired = 0;
        Writer.err = null;
        index_manager.test_vector_rebuild_before_swap = &Writer.hook;
        defer index_manager.test_vector_rebuild_before_swap = null;
        if (by_request) try testing.expect(try fx.commit(ga, s)) else try runs(ga, s, "COMMIT");
        index_manager.test_vector_rebuild_before_swap = null;

        if (Writer.err) |x| return x;
        try testing.expectEqual(@as(u32, 1), Writer.fired);
        try testing.expectEqual(@as(usize, 1), try rowsOf(ga, s, "MATCH (n:Other4) RETURN n"));
        try testing.expectEqual(@as(usize, 1), try rowsOf(ga, s, "MATCH (n:W4) WHERE n.seen = 1 RETURN n"));
        try testing.expectEqual(@as(usize, 1), try rowsOf(ga, s, "MATCH (n:W4) WHERE id(n) IN knn('ew4', vectorf32([0.0, -8.0]), 1, 'l2') AND n.k = 2 RETURN n"));
    }
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

/// Whether the audit log holds the COMMIT while its index is being built.
const Recorded = struct {
    var fired: u32 = 0;
    var commits: usize = 0;
    var err: ?anyerror = null;
    fn count() !usize {
        const mg = graph_store.getGlobalAdapter().?.engines.get("default").?;
        const text = try std.Io.Dir.cwd().readFileAlloc(gio(), mg.audit_logger.?.config.file_path, testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(text);
        // Not the record before the commit, whose phase is "started".
        var n: usize = 0;
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |l| {
            n += @intFromBool(std.mem.indexOf(u8, l, "TransactionCommit") != null and std.mem.indexOf(u8, l, "finished") != null);
        }
        return n;
    }
    fn hook(_: []const u8) void {
        fired += 1;
        commits = count() catch |x| {
            err = x;
            return;
        };
    }
};

// CANARY: REQ=REQ-AUDIT-I4-COMMIT-RECORD-FIRST; FEATURE="Audit"; ASPECT=RecordBeforeRebuilds; STATUS=TESTED; TEST=tests/test_audit_index_rebuild_queue.zig; OWNER=security; UPDATED=2026-12-24
test "the audit log holds a COMMIT before its indexes are built" {
    _ = setenv("GEODE_AUDIT_GRAPHS", "default", 1);
    defer _ = unsetenv("GEODE_AUDIT_GRAPHS");
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("rec4");
    try runs(ga, s, "CREATE INDEX r4 ON R4 (er4) USING vector WITH (metric = 'l2')");
    try fx.begin(ga, s);
    try runs(ga, s, "CREATE (:R4 {k: 1, er4: vectorf32([1.0, 0.0])})");
    try testing.expectEqual(@as(usize, 0), try Recorded.count());
    Recorded.fired = 0;
    Recorded.commits = 0;
    Recorded.err = null;
    index_manager.test_vector_rebuild_before_swap = &Recorded.hook;
    defer index_manager.test_vector_rebuild_before_swap = null;
    try testing.expect(try fx.commit(ga, s));
    if (Recorded.err) |x| return x;
    try testing.expectEqual(@as(u32, 1), Recorded.fired);
    try testing.expectEqual(@as(usize, 1), Recorded.commits);
}

// --- PR-6 -----------------------------------------------------------------

const knn6 = "MATCH (n:V6) WHERE id(n) IN vector_knn('ev6', vectorf32([-8.0, 0.0]), 9, 'l2') AND n.k = 2 RETURN n";

test "PR-6: a session's committed vector is found while another's changed transaction is open, and after its ROLLBACK" {
    for ([_]bool{ false, true }) |in_txn| {
        var e: Env = undefined;
        try e.init();
        defer e.deinit();
        const ga = e.f.ga();
        const a = try e.f.session("pr6a");
        const b = try e.f.session("pr6b");
        try runs(ga, b, "CREATE INDEX v6 ON V6 (ev6) USING vector WITH (metric = 'l2')");
        try runs(ga, b, "CREATE (:V6 {k: 1, ev6: vectorf32([1.0, 0.0])})");
        try fx.begin(ga, a);
        try runs(ga, a, "CREATE (:Unrelated6 {k: 1})");

        if (in_txn) try fx.begin(ga, b);
        try runs(ga, b, "CREATE (:V6 {k: 2, ev6: vectorf32([-9.0, 0.0])})");
        if (in_txn) try testing.expect(try fx.commit(ga, b));
        const during = try rowsOf(ga, b, knn6);
        try testing.expect(try fx.rollback(ga, a));
        const after = try rowsOf(ga, b, knn6);
        std.debug.print("PR-6 (B in a transaction: {}): found {d} during, {d} after\n", .{ in_txn, during, after });
        try testing.expectEqual(@as(usize, 1), during);
        try testing.expectEqual(@as(usize, 1), after);
        try testing.expectEqual(@as(usize, 2), try indexedRows("default\x1fv6"));
    }
}

// --- S2 -------------------------------------------------------------------

test "S2: a rebuild that fails after a COMMIT is run by the next COMMIT" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("s2c");
    try runs(ga, s, "CREATE INDEX c2 ON C2 (ec2) USING vector WITH (metric = 'l2')");
    _ = beginBeside();
    try undo().queueAdvancedIndexRebuild("default\x1fc2");
    try undo().commitDeferRebuilds();
    e.mgr_probe.fail.store(true, .release);
    flushUnlocked("default");
    e.mgr_probe.fail.store(false, .release);

    const before = rebuilds();
    _ = beginBeside();
    try undo().commit(store());
    try testing.expectEqual(before + 1, rebuilds());
}

// --- PR-9 -----------------------------------------------------------------

test "PR-9: ending a transaction is one pass over the undo log, and keeps the others' order" {
    const n = 20_000;
    var log = UndoLog.init(std.heap.smp_allocator);
    defer log.deinit();
    defer txn_undo_log.setThreadTxnId(0);
    log.begin();
    const a = txn_undo_log.currentThreadTxnId();
    txn_undo_log.setThreadTxnId(0);
    log.begin();
    const b = txn_undo_log.currentThreadTxnId();
    for (0..n) |i| {
        txn_undo_log.setThreadTxnId(a);
        try log.logCreateNode(2 * i, "g");
        txn_undo_log.setThreadTxnId(b);
        try log.logCreateNode(2 * i + 1, "g");
    }
    log.discardTxn(a);
    try testing.expectEqual(@as(usize, n), log.entries.items.len);
    for (log.entries.items, 0..) |entry, i| try testing.expectEqual(@as(u64, 2 * i + 1), entry.CreateNode.node_id);
    // Each at most once; quadratic, this moved 20,000 x 20,000.
    try testing.expect(log.entries_moved <= 2 * n);
}

test "PR-9: ROLLBACK TO SAVEPOINT takes the newest own entries only" {
    var st = try graph_store.GraphStore.init(testing.allocator);
    defer st.deinit();
    var log = UndoLog.init(testing.allocator);
    defer log.deinit();
    defer txn_undo_log.setThreadTxnId(0);
    log.begin();
    const a = txn_undo_log.currentThreadTxnId();
    txn_undo_log.setThreadTxnId(0);
    log.begin();
    const b = txn_undo_log.currentThreadTxnId();
    // a0 b1 a2 | b3 a4 b5 a6
    for ([_]u64{ a, b, a, b, a, b, a }, 0..) |txn, i| {
        txn_undo_log.setThreadTxnId(txn);
        if (i == 4) try log.createSavepoint("sp");
        try log.logCreateNode(9_000 + i, "g");
    }
    txn_undo_log.setThreadTxnId(a);
    try log.rollbackToSavepoint("sp", &st);
    const want = [_]u64{ 9_000, 9_001, 9_002, 9_003, 9_005 };
    try testing.expectEqual(want.len, log.entries.items.len);
    for (want, log.entries.items) |w, entry| try testing.expectEqual(w, entry.CreateNode.node_id);
    try testing.expectEqual(@as(usize, 2), log.threadTxnEntryCount());
}

// --- S1 -------------------------------------------------------------------

test "S1: the DROP GRAPH purge takes every resident of the graph out without memory" {
    var probe: Probe = .{ .child = testing.allocator };
    var st = try graph_store.GraphStore.init(probe.allocator());
    defer st.deinit();
    var labels = [_][]const u8{"N"};
    var prev: u64 = 0;
    for (0..1300) |i| {
        const id = try st.createNodeWithGraph(&labels, "gone");
        if (i > 0) _ = try st.createEdgeWithGraph(prev, id, "E", "gone");
        prev = id;
    }
    const kept = try st.createNodeWithGraph(&labels, "kept");
    probe.fail.store(true, .release);
    st.clearNodesForGraph("gone");
    probe.fail.store(false, .release);
    try testing.expectEqual(@as(usize, 1), st.nodes.count());
    try testing.expectEqual(@as(usize, 0), st.edges.count());
    try testing.expect(st.getNodePtr(kept) != null);
}

// --- I-3 (round 2) ----------------------------------------------------------

const Raced = struct {
    var key: []const u8 = "";
    var done: std.atomic.Value(bool) = .init(false);
    fn rebuild() void {
        mgr().rebuildAdvancedIndex(store(), key) catch {};
        done.store(true, .release);
    }
    /// As its callers in the server do: under the graph's write lock.
    fn rebuildInPlace() void {
        const lock = graph_store.acquireGraphWriteLock("default");
        defer graph_store.releaseGraphLock(lock);
        rebuild();
    }
    fn drop() void {
        _ = mgr().dropAdvancedIndex(key, .vector_f32) catch false;
        done.store(true, .release);
    }
};

/// Until `w` is retired and its teardown waits for the reader that pins it.
fn waitRetired(w: anytype) void {
    while (true) {
        {
            mgr().rebuild_mutex.lockUncancelable(gio());
            defer mgr().rebuild_mutex.unlock(gio());
            if (w.dropped) return;
        }
        fx.sleepMs(1);
    }
}

fn expectGone(key: []const u8) !void {
    try testing.expect(!mgr().hasAdvancedIndexNamed(key));
    try testing.expectError(error.IndexNotFound, indexedRows(key));
}

test "I-3: DROP INDEX while an in-place rebuild waits for a reader does not bring the index back" {
    for ([_]bool{ true, false }) |rebuild_first| {
        var e: Env = undefined;
        try e.init();
        defer e.deinit();
        const ga = e.f.ga();
        const s = try e.f.session("i3");
        const key = "default\x1fi3";
        try runs(ga, s, "CREATE INDEX i3 ON I3 (ei3) USING vector WITH (metric = 'cosine')");
        try runs(ga, s, "CREATE (:I3 {k: 1, ei3: vectorf32([1.0, 0.0])})");

        const reader = try mgr().requireVectorIndex(key);
        Raced.key = key;
        Raced.done.store(false, .release);
        const first = if (rebuild_first) try std.Thread.spawn(.{}, Raced.rebuildInPlace, .{}) else try std.Thread.spawn(.{}, Raced.drop, .{});
        waitRetired(reader);
        if (rebuild_first) Raced.drop() else Raced.rebuildInPlace();
        mgr().releaseVectorIndex(reader);
        first.join();
        try expectGone(key);
    }
}

test "I-3: a rebuild keeps the index's metric while it waits for a reader" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("i3m");
    const key = "default\x1fm3";
    try runs(ga, s, "CREATE INDEX m3 ON M3 (em3) USING vector WITH (metric = 'cosine')");
    try runs(ga, s, "CREATE (:M3 {k: 1, em3: vectorf32([1.0, 0.0])})");
    const reader = try mgr().requireVectorIndex(key);
    Raced.key = key;
    const t = try std.Thread.spawn(.{}, Raced.rebuild, .{});
    waitRetired(reader);
    // Another session's knn, and another rebuild, find the index meanwhile.
    const metric = mgr().vectorIndexMetric(key);
    mgr().rebuildAdvancedIndex(store(), key) catch {};
    mgr().releaseVectorIndex(reader);
    t.join();
    try testing.expectEqual(@as(?@TypeOf(reader.metric), .cosine), metric);
    try testing.expectEqual(@as(?@TypeOf(reader.metric), .cosine), mgr().vectorIndexMetric(key));
    try testing.expectEqual(@as(usize, 1), try indexedRows(key));
}

// --- I-1 (round 2) ----------------------------------------------------------

/// A background rebuild whose snapshot predates `write`, which runs on
/// another thread while the rebuild is held before its swap: until `write`
/// waits for the rebuild, or is over (the defect).
const Behind = struct {
    var key: []const u8 = "";
    var write: *const fn () void = undefined;
    /// Runs in the rebuild while `write` waits for it.
    var meanwhile: ?*const fn () void = null;
    var fired: u32 = 0;
    var waited: bool = false;
    var late: bool = false;
    var done: std.atomic.Value(bool) = .init(false);
    var thread: ?std.Thread = null;

    fn go() void {
        write();
        done.store(true, .release);
    }
    fn waiters() usize {
        if (comptime @hasDecl(index_manager.IndexManager, "rebuildWaiters")) return mgr().rebuildWaiters(key);
        return 0;
    }
    fn hook(name: []const u8) void {
        if (!std.mem.eql(u8, name, key)) return;
        fired += 1;
        if (fired != 1) return;
        thread = std.Thread.spawn(.{ .stack_size = 16 * 1024 * 1024 }, go, .{}) catch return;
        while (!done.load(.acquire) and waiters() == 0) fx.sleepMs(1);
        waited = waiters() > 0;
        if (meanwhile) |m| m();
    }
    fn run(k: []const u8, w: *const fn () void, m: ?*const fn () void) !void {
        key = k;
        write = w;
        meanwhile = m;
        fired = 0;
        waited = false;
        late = false;
        thread = null;
        done.store(false, .release);
        index_manager.test_vector_rebuild_before_swap = &hook;
        defer index_manager.test_vector_rebuild_before_swap = null;
        _ = mgr().rebuildAdvancedVectorIndexNonBlocking(testing.allocator, "default", k) catch {};
        if (thread) |t| t.join();
        try testing.expect(!late);
    }
    /// The write must end while the rebuild is still held: `late` if not.
    fn untilDone() void {
        for (0..60_000) |_| {
            if (done.load(.acquire)) return;
            fx.sleepMs(1);
        }
        late = true;
    }
};

const Committer = struct {
    var ga: std.mem.Allocator = undefined;
    var session: []const u8 = "";
    var ok: bool = false;
    var found: usize = 0;
    var err: ?anyerror = null;
    fn commitThenKnn() void {
        ok = fx.commit(ga, session) catch |x| {
            err = x;
            return;
        };
        found = rowsOf(ga, session, "MATCH (n:I1) WHERE id(n) IN vector_knn('ei1', vectorf32([0.0, -8.0]), 1, 'l2') AND n.k = 2 RETURN n") catch |x| {
            err = x;
            return;
        };
    }
    fn commitOnly() void {
        ok = fx.commit(ga, session) catch |x| {
            err = x;
            return;
        };
    }
    var other: []const u8 = "";
    fn dropIndex() void {
        runs(ga, other, "DROP INDEX i1") catch |x| {
            err = x;
        };
        Behind.untilDone();
    }
    fn setUp(e: *Env) !void {
        ga = e.f.ga();
        session = try e.f.session("i1a");
        other = try e.f.session("i1b");
        ok = false;
        found = 0;
        err = null;
        try runs(ga, session, "CREATE INDEX i1 ON I1 (ei1) USING vector WITH (metric = 'l2')");
        try runs(ga, session, "CREATE (:I1 {k: 1, ei1: vectorf32([1.0, 0.0])})");
        try fx.begin(ga, session);
        try runs(ga, session, "CREATE (:I1 {k: 2, ei1: vectorf32([0.0, -9.0])})");
    }
};

/// The rebuild reads the store before the transaction writes, so its hook
/// writes and commits.
const LateWriter = struct {
    fn writeCommitKnn() void {
        runs(Committer.ga, Committer.session, "MATCH (n:I1) WHERE n.k = 2 SET n.ei1 = vectorf32([0.0, -9.0])") catch |x| {
            Committer.err = x;
            return;
        };
        Committer.commitThenKnn();
    }
};

test "I-1: COMMIT answers once its vector is searchable, though another rebuild was running" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try Committer.setUp(&e);
    // Far from the query until the late write.
    try runs(Committer.ga, Committer.session, "MATCH (n:I1) WHERE n.k = 2 SET n.ei1 = vectorf32([90.0, 0.0])");
    try Behind.run("default\x1fi1", &LateWriter.writeCommitKnn, null);
    if (Committer.err) |x| return x;
    try testing.expect(Committer.ok);
    try testing.expectEqual(@as(usize, 1), Committer.found);
    try testing.expect(Behind.waited);
}

test "I-1: DROP INDEX ends the wait of a COMMIT" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try Committer.setUp(&e);
    try Behind.run("default\x1fi1", &Committer.commitOnly, &Committer.dropIndex);
    if (Committer.err) |x| return x;
    try testing.expect(Behind.waited);
    try testing.expect(Committer.ok);
    try expectGone("default\x1fi1");
}

const Cancelled = struct {
    const By = enum { stream, watchdog, statement, time };
    var flag: std.atomic.Value(bool) = .init(false);
    var statement: geode.read_budget.StatementCancel = .init(.running);
    var by: By = .stream;
    var err: ?anyerror = null;
    fn rebuild() void {
        const rb = geode.read_budget;
        switch (by) {
            .stream => rb.setStreamCancelSource(&flag),
            .watchdog => rb.setWatchdogCancelSource(&flag),
            .statement => rb.setStatementCancelSource(&statement),
            // Over while it waits: the rebuild it waits for is held.
            .time => rb.setReadUntil(rb.monoNs() + 200 * std.time.ns_per_ms),
        }
        defer switch (by) {
            .stream => rb.setStreamCancelSource(null),
            .watchdog => rb.setWatchdogCancelSource(null),
            .statement => rb.setStatementCancelSource(null),
            .time => rb.setReadUntil(0),
        };
        _ = mgr().rebuildAdvancedIndexUnlocked(testing.allocator, "default", "default\x1fc1") catch |x| {
            err = x;
        };
    }
    fn cancel() void {
        switch (by) {
            .stream, .watchdog => flag.store(true, .release),
            .statement => statement.store(.cancelled, .release),
            .time => {},
        }
        Behind.untilDone();
    }
};

test "I-1: a cancel, a disconnect, a time limit or a shutdown ends the wait, and the running rebuild does the work" {
    for (std.enums.values(Cancelled.By)) |by| {
        var e: Env = undefined;
        try e.init();
        defer e.deinit();
        const ga = e.f.ga();
        const s = try e.f.session("i1c");
        try runs(ga, s, "CREATE INDEX c1 ON C1 (ec1) USING vector WITH (metric = 'l2')");
        try runs(ga, s, "CREATE (:C1 {k: 1, ec1: vectorf32([1.0, 0.0])})");
        Cancelled.flag.store(false, .release);
        Cancelled.statement.store(.running, .release);
        Cancelled.by = by;
        Cancelled.err = null;
        try Behind.run("default\x1fc1", &Cancelled.rebuild, &Cancelled.cancel);
        try testing.expect(Behind.waited);
        try testing.expectEqual(@as(?anyerror, null), Cancelled.err);
        // The rebuild that was running went round again for it.
        try testing.expectEqual(@as(u32, 2), Behind.fired);
    }
}

// --- M-2 (round 2) ----------------------------------------------------------

const Again = struct {
    var fired: u32 = 0;
    var held: bool = false;
    fn hook(name: []const u8) void {
        if (!std.mem.eql(u8, name, "default\x1fn2")) return;
        fired += 1;
        if (fired == 1) {
            // What an undo repair of the index does meanwhile.
            const lock = graph_store.acquireGraphWriteLock("default");
            defer graph_store.releaseGraphLock(lock);
            mgr().rebuildAdvancedIndex(store(), name) catch {};
            return;
        }
        const mg = graph_store.getGlobalAdapter().?.engines.get("default").?;
        if (mg.rwlock.tryLock(gio())) mg.rwlock.unlock(gio()) else held = true;
    }
};

test "M-2: the second pass of a rebuild builds with no graph lock held" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("m2");
    try runs(ga, s, "CREATE INDEX n2 ON N2 (en2) USING vector WITH (metric = 'l2')");
    try runs(ga, s, "CREATE (:N2 {k: 1, en2: vectorf32([1.0, 0.0])})");
    Again.fired = 0;
    Again.held = false;
    index_manager.test_vector_rebuild_before_swap = &Again.hook;
    defer index_manager.test_vector_rebuild_before_swap = null;
    _ = try mgr().rebuildAdvancedVectorIndexNonBlocking(testing.allocator, "default", "default\x1fn2");
    try testing.expectEqual(@as(u32, 2), Again.fired);
    try testing.expect(!Again.held);
    try testing.expectEqual(@as(usize, 1), try indexedRows("default\x1fn2"));
}

// --- I-2 (round 2) ----------------------------------------------------------

test "I-2: a program finds the vector it committed, before its rebuild has run" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("i2");
    try runs(ga, s, "CREATE INDEX p2 ON P2 (ep2) USING vector WITH (metric = 'l2')");
    try runs(ga, s, "CREATE (:P2 {k: 1, ep2: vectorf32([1.0, 0.0])})");
    const knn = "MATCH (n:P2) WHERE id(n) IN vector_knn('ep2', vectorf32([0.0, -8.0]), 1, 'l2') AND n.k = 2 RETURN n";
    try testing.expectEqual(@as(usize, 1), try rowsOf(ga, s, "START TRANSACTION; CREATE (:P2 {k: 2, ep2: vectorf32([0.0, -9.0])}); COMMIT; " ++ knn));
    // And by the index once the program is over.
    try testing.expectEqual(@as(usize, 2), try indexedRows("default\x1fp2"));
    try testing.expectEqual(@as(usize, 1), try rowsOf(ga, s, knn));
}

// --- I-4 (round 2) ----------------------------------------------------------

/// The flagger findings of `query`, which must run, over its Pull status.
fn findings(ga: std.mem.Allocator, s: []const u8, query: []const u8) ![]const []const u8 {
    const resp = try fx.execute(ga, s, query);
    switch (resp.payload orelse return error.MissingPayload) {
        .@"error" => return error.QueryFailed,
        else => {},
    }
    const req = try fx.encodeProto(ga, schema.PullRequest{ .session_id = s, .page_size = 8 });
    const pull = try fx.decodeProto(schema.PullResponse, ga, try grpc.handlePull(req, ga));
    const status = pull.response.?.status orelse return &.{};
    return status.flagger_findings.items;
}

fn mentions(list: []const []const u8, needle: []const u8) bool {
    for (list) |f| if (std.mem.indexOf(u8, f, needle) != null) return true;
    return false;
}

/// Memory runs out once the rebuild of any index has begun.
const MidBuild = struct {
    fn hook() void {
        const m = mgr();
        if (!m.rebuild_window_mutex.tryLock()) return;
        const begun = m.rebuild_windows.count() > 0;
        m.rebuild_window_mutex.unlock(gio());
        if (!begun) return;
        const p: *Probe = @ptrCast(@alignCast(m.allocator.ptr));
        p.fail.store(true, .release);
    }
};

const edge_set = "MATCH ()-[r:E4]->() SET r.ee4 = vectorf32([0.0, -9.0])";

fn edgeIndex(ga: std.mem.Allocator, s: []const u8) !void {
    try runs(ga, s, "CREATE INDEX e4 ON E4 (ee4) USING vector WITH (metric = 'l2')");
    try runs(ga, s, "CREATE (:X4)-[:E4 {ee4: vectorf32([1.0, 0.0])}]->(:X4)");
}

test "round 4, I-3: a transaction's knn answers from what the transaction wrote" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("own4");
    try runs(ga, s, "CREATE INDEX own4 ON O4 (eo4) USING vector WITH (metric = 'l2')");
    try runs(ga, s, "CREATE (:O4 {k: 1, eo4: vectorf32([1.0, 0.0])}), (:O4 {k: 2, eo4: vectorf32([5.0, 0.0])}), (:O4 {k: 3, eo4: vectorf32([9.0, 0.0])})");
    const Step = struct { write: []const []const u8, near: []const u8, k: u32 };
    const steps = [_]Step{
        .{ .write = &.{"CREATE (:O4 {k: 4, eo4: vectorf32([-9.0, 0.0])})"}, .near = "[-9.0, 0.0]", .k = 4 },
        .{ .write = &.{"MATCH (n:O4 {k: 1}) SET n.eo4 = vectorf32([0.0, -9.0])"}, .near = "[0.0, -9.0]", .k = 1 },
        .{ .write = &.{"MATCH (n:O4 {k: 2}) REMOVE n.eo4"}, .near = "[4.0, 0.0]", .k = 3 },
        .{ .write = &.{"MATCH (n:O4 {k: 3}) DELETE n"}, .near = "[9.0, -1.0]", .k = 1 },
        .{ .write = &.{ "SAVEPOINT", "MATCH (n:O4 {k: 1}) SET n.eo4 = vectorf32([0.0, 90.0])", "ROLLBACK TO" }, .near = "[0.0, -9.0]", .k = 1 },
    };
    var wrong: usize = 0;
    for ([_][]const u8{ "in the transaction", "after its COMMIT" }) |when| {
        const inside = std.mem.eql(u8, when, "in the transaction");
        if (inside) try fx.begin(ga, s);
        for (steps, 0..) |step, i| {
            // After the COMMIT only what the last step left is there.
            if (!inside and i + 1 < steps.len) continue;
            if (inside) for (step.write) |w| {
                if (std.mem.eql(u8, w, "SAVEPOINT")) {
                    const answer = try grpc.handleSavepoint(try fx.encodeProto(ga, schema.SavepointRequest{ .session_id = s, .name = "sp" }), ga);
                    try testing.expect((try fx.decodeProto(schema.SavepointResponse, ga, answer)).success);
                } else if (std.mem.eql(u8, w, "ROLLBACK TO")) {
                    const answer = try grpc.handleRollbackTo(try fx.encodeProto(ga, schema.RollbackToRequest{ .session_id = s, .name = "sp" }), ga);
                    try testing.expect((try fx.decodeProto(schema.RollbackToResponse, ga, answer)).success);
                } else try runs(ga, s, w);
            };
            const q = try std.fmt.allocPrint(ga, "MATCH (n:O4) WHERE id(n) IN vector_knn('eo4', vectorf32({s}), 1, 'l2') AND n.k = {d} RETURN n", .{ step.near, step.k });
            const found = try rowsOf(ga, s, q);
            if (found != 1) wrong += 1;
            std.debug.print("round 4, I-3: step {d} {s}: {d} of 1\n", .{ i, when, found });
        }
        if (inside) try testing.expect(try fx.commit(ga, s));
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "I-4: a statement whose rebuild could not start says the index is still in use" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("i4a");
    try edgeIndex(ga, s);
    e.mgr_probe.fail.store(true, .release);
    const got = try findings(ga, s, edge_set);
    e.mgr_probe.fail.store(false, .release);
    for (got) |f| std.debug.print("I-4 (not started): {s}\n", .{f});
    try testing.expect(mgr().hasAdvancedIndexNamed("default\x1fe4"));
    try testing.expect(mentions(got, "IndexRebuildPending"));
    try testing.expect(!mentions(got, "IndexBackfillFailed"));
}

test "I-4: a statement whose rebuild failed part way says the index is out of use, and its next use builds it" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("i4b");
    try edgeIndex(ga, s);
    e.mgr_probe.hook = &MidBuild.hook;
    const got = try findings(ga, s, edge_set);
    e.mgr_probe.hook = null;
    e.mgr_probe.fail.store(false, .release);
    for (got) |f| std.debug.print("I-4 (part way): {s}\n", .{f});
    try expectGone("default\x1fe4");
    try testing.expect(mentions(got, "IndexBackfillFailed"));
    try testing.expect(!mentions(got, "IndexRebuildPending"));
    _ = try rowsOf(ga, s, "RETURN vector_knn('ee4', vectorf32([0.0, -8.0]), 1, 'l2') AS ids");
    try testing.expectEqual(@as(usize, 1), try indexedRows("default\x1fe4"));
}

test "I-4: without a COMMIT, the next write to an index runs the rebuild it is owed" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("i4c");
    try runs(ga, s, "CREATE INDEX o4 ON O4 (eo4) USING vector WITH (metric = 'l2')");
    try runs(ga, s, "CREATE INDEX u4 ON U4 (eu4) USING vector WITH (metric = 'l2')");
    _ = txn_undo_log.keepFailedAdvancedIndexRebuild(testing.allocator, "default\x1fo4", error.OutOfMemory);

    const before = rebuilds();
    try runs(ga, s, "CREATE (:U4 {eu4: vectorf32([1.0, 0.0])})");
    try testing.expectEqual(before, rebuilds());
    try runs(ga, s, "CREATE (:O4 {eo4: vectorf32([1.0, 0.0])})");
    try testing.expectEqual(before + 1, rebuilds());
    try testing.expectEqual(@as(usize, 1), try indexedRows("default\x1fo4"));
    try testing.expectEqual(@as(usize, 0), undo().pending_advanced_index_rebuilds.items.len);
    try runs(ga, s, "CREATE (:O4 {eo4: vectorf32([2.0, 0.0])})");
    try testing.expectEqual(before + 1, rebuilds());
}

// --- I-5 (round 2) ----------------------------------------------------------

test "I-5: DROP INDEX while a transaction owes its rebuild: COMMIT succeeds and the index stays dropped" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("i5a");
    const other = try e.f.session("i5b");
    try runs(ga, s, "CREATE INDEX d5 ON D5 (ed5) USING vector WITH (metric = 'l2')");
    try fx.begin(ga, s);
    try runs(ga, s, "CREATE (:D5 {k: 1, ed5: vectorf32([1.0, 0.0])})");
    try testing.expectEqual(@as(usize, 1), undo().pending_advanced_index_rebuilds.items.len);
    try runs(ga, other, "DROP INDEX d5");
    try testing.expect(try fx.commit(ga, s));
    try expectGone("default\x1fd5");
    try testing.expectEqual(@as(usize, 0), undo().pending_advanced_index_rebuilds.items.len);
    try testing.expectEqual(@as(usize, 1), try rowsOf(ga, s, "MATCH (n:D5) WHERE id(n) IN vector_knn('ed5', vectorf32([1.0, 0.0]), 1, 'l2') RETURN n"));
}

test "I-5: a rebuild that fails part way after a COMMIT leaves the commit, and the next knn builds the index" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("i5c");
    try runs(ga, s, "CREATE INDEX f5 ON F5 (ef5) USING vector WITH (metric = 'l2')");
    try fx.begin(ga, s);
    try runs(ga, s, "CREATE (:F5 {k: 1, ef5: vectorf32([1.0, 0.0])})");
    e.mgr_probe.hook = &MidBuild.hook;
    const committed = try fx.commit(ga, s);
    e.mgr_probe.hook = null;
    e.mgr_probe.fail.store(false, .release);
    try testing.expect(committed);
    try expectGone("default\x1ff5");
    try testing.expectEqual(@as(usize, 1), try rowsOf(ga, s, "MATCH (n:F5) WHERE id(n) IN vector_knn('ef5', vectorf32([1.0, 0.0]), 1, 'l2') RETURN n"));
    try testing.expectEqual(@as(usize, 1), try indexedRows("default\x1ff5"));
}

// --- M-1 (round 2) ----------------------------------------------------------

test "M-1: a transaction rebuilds the indexes of the graph it wrote, not another graph's" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("m1");
    try runs(ga, s, "USE GRAPH g2");
    try runs(ga, s, "CREATE INDEX s1 ON S1 (es1) USING vector WITH (metric = 'l2')");
    try runs(ga, s, "USE GRAPH g1");
    try runs(ga, s, "CREATE INDEX s1 ON S1 (es1) USING vector WITH (metric = 'l2')");
    for ([_][]const u8{
        "CREATE (:S1 {k: 1, es1: vectorf32([1.0, 0.0])})",
        "CREATE (:X1)-[:S1 {es1: vectorf32([1.0, 0.0])}]->(:X1)",
        "MATCH ()-[r:S1]->() REMOVE r.es1",
        "MATCH (n:S1) REMOVE n.es1",
        "MATCH (n:S1) SET n = {k: 2}",
        "MATCH (n:S1) REMOVE n:S1",
    }) |write| {
        try fx.begin(ga, s);
        try runs(ga, s, write);
        const owed = undo().pending_advanced_index_rebuilds.items;
        for (owed) |p| if (!std.mem.eql(u8, p.name, "g1\x1fs1")) std.debug.print("M-1: '{s}' owes a rebuild of {s}\n", .{ write, p.name });
        try testing.expectEqual(@as(usize, 1), owed.len);
        try testing.expectEqualStrings("g1\x1fs1", owed[0].name);
        try testing.expect(try fx.commit(ga, s));
    }
}

// --- M-4 (round 2) ----------------------------------------------------------

test "M-4: a rebuild several ended transactions owed is queued once" {
    var log = UndoLog.init(testing.allocator);
    defer log.deinit();
    defer txn_undo_log.setThreadTxnId(0);
    for (0..3) |_| {
        txn_undo_log.setThreadTxnId(0);
        log.begin();
        const txn = txn_undo_log.currentThreadTxnId();
        try log.queueAdvancedIndexRebuild("default\x1fd4");
        try log.queueAdvancedIndexRebuild("default\x1fd4b");
        log.discardTxn(txn);
    }
    try testing.expectEqual(@as(usize, 2), log.pending_advanced_index_rebuilds.items.len);
}

// --- M-5 (round 2) ----------------------------------------------------------

test "M-5: DROP GRAPH takes the graph's vector indexes out without memory" {
    var probe: Probe = .{ .child = testing.allocator };
    var m = index_manager.IndexManager.init(probe.allocator());
    defer m.deinit();
    for ([_][2][]const u8{ .{ "g1\x1fa", "g1" }, .{ "g1\x1fb", "g1" }, .{ "g2\x1fa", "g2" } }) |i| {
        try m.registerVectorDimValidationInGraph(i[0], i[1], "L", "e", 2);
        try m.createAdvancedVectorIndex(i[0], 2, .l2);
        try m.registerAdvancedPropertyIndexInGraph(i[0], i[1], "L", "e", .vector_f32);
    }
    probe.fail.store(true, .release);
    m.dropVectorIndexesForGraph("g1");
    probe.fail.store(false, .release);
    try testing.expectEqual(@as(usize, 1), m.advanced_vector_indexes.count());
    try testing.expectEqual(@as(usize, 1), m.advanced_property_indexes.count());
    try testing.expectEqual(@as(usize, 1), m.vector_dim_registry.count());
    try testing.expect(m.hasAdvancedIndexNamed("g2\x1fa"));
}

// --- C-1 (round 3) ----------------------------------------------------------

/// Replaces node `id`'s vector as the MERGE fast path does: under the graph's
/// SHARED lock, which the rebuild and the refresh hold too. Each write frees
/// the vector before it.
const Replacer = struct {
    var id: u64 = 0;
    var writes: usize = 0;
    var err: ?anyerror = null;
    /// Takes the place of the vectors freed, so that none is written there.
    var taken: std.ArrayList(*[4]f32) = .empty;

    fn write() void {
        // Not from inside a lock of the store: this thread would wait for itself.
        const mg = graph_store.getGlobalAdapter().?.engines.get("default").?;
        for (&mg.shard_locks) |*l| {
            if (!l.tryLock(gio())) return;
            l.unlock(gio());
        }
        for (&store().nodes.shards) |*c| {
            if (!c.map_lock.tryLock(gio())) return;
            c.map_lock.unlock(gio());
        }
        writes += 1;
        const n: f32 = @floatFromInt(writes);
        const data = [_]f32{ n, n, n, n };
        const r = graph_store.getGlobalAdapter().?.bulkMergeNodeWithReservedIdForTenant(
            "default",
            store().reserveNodeId(),
            "C1V",
            "k",
            .{ .Int = 1 },
            &.{.{ .key = "ev", .value = .{ .ExtValue = .{ .VectorF32 = .{ .dim = 4, .data = &data } } } }},
            true,
            "",
        ) catch |x| {
            err = x;
            return;
        };
        id = r.id;
        for (0..4) |_| {
            const block = store().allocator.create([4]f32) catch return;
            block.* = @splat(-1);
            taken.append(testing.allocator, block) catch return store().allocator.destroy(block);
        }
    }
    fn tearDown() void {
        for (taken.items) |block| store().allocator.destroy(block);
        taken.clearAndFree(testing.allocator);
    }
    fn beforeSwap(name: []const u8) void {
        _ = mgr().noteWriteDuringRebuild(name, id);
    }
    const key = "default\x1fc1v";
    fn setUp(e: *Env) !void {
        writes = 0;
        err = null;
        const s = try e.f.session("c1v");
        try runs(e.f.ga(), s, "CREATE INDEX c1v ON C1V (ev) USING vector WITH (metric = 'l2')");
        write();
        if (err) |x| return x;
    }
    /// The indexed vector is one that was written, whole.
    fn expectWhole() !void {
        if (err) |x| return x;
        try testing.expect(writes > 1);
        const w = mgr().advanced_vector_indexes.get(key).?;
        const v = w.hnsw_index.?.nodes.items[w.ids.get(id).?].vector;
        std.debug.print("C-1: {any} after {d} writes\n", .{ v, writes });
        for (v) |x| try testing.expectEqual(v[0], x);
        try testing.expect(v[0] >= 1 and v[0] <= @as(f32, @floatFromInt(writes)));
    }
};

test "C-1: a refresh indexes a vector that is replaced while it does" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    defer Replacer.tearDown();
    try Replacer.setUp(&e);
    e.mgr_probe.hook = &Replacer.write;
    const taken = mgr().refreshCommittedPropertyInGraph(testing.allocator, "default", "C1V", "ev", Replacer.id);
    e.mgr_probe.hook = null;
    try testing.expect(taken);
    try Replacer.expectWhole();
}

test "C-1: the snapshot of a rebuild copies a vector that is replaced meanwhile" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    defer Replacer.tearDown();
    try Replacer.setUp(&e);
    var reader: Probe = .{ .child = testing.allocator, .hook = &Replacer.write };
    try testing.expectEqual(@as(usize, 1), try mgr().rebuildAdvancedVectorIndexNonBlocking(reader.allocator(), "default", Replacer.key));
    try Replacer.expectWhole();
}

test "C-1: the writes made during a rebuild are copied while one of them is replaced" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    defer Replacer.tearDown();
    try Replacer.setUp(&e);
    e.mgr_probe.hook = &Replacer.write;
    index_manager.test_vector_rebuild_before_swap = &Replacer.beforeSwap;
    defer index_manager.test_vector_rebuild_before_swap = null;
    _ = try mgr().rebuildAdvancedVectorIndexNonBlocking(testing.allocator, "default", Replacer.key);
    e.mgr_probe.hook = null;
    try Replacer.expectWhole();
}

/// Reads the vector of a node that is not resident while an insert holds its
/// shard's lock, half way through (`node_slot_allocated_hook`).
const BesideInsert = struct {
    const adapter = geode.graph_storage_adapter;
    const dispatcher = geode.execution.statement_dispatcher;
    var read: *const fn () void = undefined;
    var hooked = false;
    var inserting: std.Thread.Id = 0;
    var reader: ?std.Thread = null;
    var done: std.atomic.Value(bool) = .init(false);
    var done_beside = false;
    var ok = false;

    fn refresh() void {
        ok = mgr().refreshCommittedPropertyInGraph(testing.allocator, "default", "C1V", "ev", Replacer.id);
        done.store(true, .release);
    }
    fn rebuild() void {
        ok = (mgr().rebuildAdvancedVectorIndexNonBlocking(testing.allocator, "default", Replacer.key) catch 0) == 1;
        done.store(true, .release);
    }
    /// The first knn after a restart: its query holds the SHARED lock.
    fn firstKnn() void {
        const lock = graph_store.acquireGraphReadLock("default");
        defer graph_store.releaseGraphLock(lock);
        dispatcher.ensureAdvancedVectorIndexForPropertyInGraph(testing.allocator, "default", "ev") catch {};
        ok = (indexedRows(Replacer.key) catch 0) == 1;
        done.store(true, .release);
    }
    fn dropRuntimeIndex() void {
        _ = mgr().dropAdvancedIndex(Replacer.key, .vector_f32) catch false;
        // As a write through a session records it: without it the first knn
        // looks for it first, under the shard locks.
        var rows = geode.execution.getCatalogInstanceIfPresent().?.indexes.iterator();
        while (rows.next()) |row| {
            if (std.mem.eql(u8, row.value_ptr.*.name, "c1v")) row.value_ptr.*.dimension = 4;
        }
    }
    /// Has every pass but the last one superseded, and holds the last one up
    /// until the insert is under way.
    var passes: u32 = 0;
    var last: std.atomic.Value(bool) = .init(false);
    var under_way: std.atomic.Value(bool) = .init(false);
    fn supersede(name: []const u8) void {
        if (!std.mem.eql(u8, name, Replacer.key) or passes == 8) return;
        passes += 1;
        {
            const lock = graph_store.acquireGraphWriteLock("default");
            defer graph_store.releaseGraphLock(lock);
            mgr().rebuildAdvancedIndex(store(), name) catch {};
            store().nodes.remove(Replacer.id);
        }
        if (passes < 8) return;
        last.store(true, .release);
        while (!under_way.load(.acquire)) fx.sleepMs(1);
    }
    fn startSuperseded() void {
        passes = 0;
        last.store(false, .release);
        under_way.store(false, .release);
        index_manager.test_vector_rebuild_before_swap = &supersede;
        reader = std.Thread.spawn(.{}, rebuild, .{}) catch return;
        while (!last.load(.acquire)) fx.sleepMs(1);
    }
    fn hook(_: *adapter.ManagedGraph) void {
        if (std.Thread.getCurrentId() != inserting or hooked) return;
        hooked = true;
        under_way.store(true, .release);
        if (reader == null) reader = std.Thread.spawn(.{}, struct {
            fn run() void {
                read();
            }
        }.run, .{}) catch return;
        for (0..1_000) |_| {
            if (done.load(.acquire)) break;
            fx.sleepMs(2);
        }
        done_beside = done.load(.acquire);
    }
    fn run(how: *const fn () void, before: ?*const fn () void) !void {
        var e: Env = undefined;
        try e.init();
        defer e.deinit();
        defer Replacer.tearDown();
        try Replacer.setUp(&e);
        store().installNodeCacheHydrate();
        const shard = geode.sharded_store.shardIndex(Replacer.id);
        const beside = while (true) {
            const id = store().reserveNodeId();
            if (geode.sharded_store.shardIndex(id) == shard) break id;
        };
        store().nodes.remove(Replacer.id);
        read = how;
        reader = null;
        done.store(false, .release);
        done_beside = false;
        ok = false;
        hooked = false;
        inserting = std.Thread.getCurrentId();
        if (before) |b| b();
        defer index_manager.test_vector_rebuild_before_swap = null;
        adapter.node_slot_allocated_hook = &hook;
        defer adapter.node_slot_allocated_hook = null;
        const inserted = graph_store.getGlobalAdapter().?.bulkInsertNodeWithReservedId("default", beside, &.{"Beside"}, &.{});
        (reader orelse return error.TestUnexpectedResult).join();
        _ = try inserted;
        try testing.expect(!done_beside);
        try testing.expect(ok);
        try testing.expectEqual(@as(usize, 1), try indexedRows(Replacer.key));
    }
};

test "C-1: a refresh reads a node that is not resident under its shard's lock" {
    try BesideInsert.run(&BesideInsert.refresh, null);
}

test "C-1: the snapshot of a rebuild reads a node that is not resident under its shard's lock" {
    try BesideInsert.run(&BesideInsert.rebuild, null);
}

test "round 4, I-2: the first knn after a restart reads a node that is not resident under its shard's lock" {
    try BesideInsert.run(&BesideInsert.firstKnn, &BesideInsert.dropRuntimeIndex);
}

test "round 4, I-2: the last pass of a rebuild that was superseded every time reads a node under its shard's lock" {
    try BesideInsert.run(&BesideInsert.rebuild, &BesideInsert.startSuperseded);
    try testing.expectEqual(@as(u32, 8), BesideInsert.passes);
}

/// The same for an edge, and for an index that is not a vector's.
const EdgeOrNet = struct {
    var key: []const u8 = "";
    var rows: usize = 0;
    var done: std.atomic.Value(bool) = .init(false);
    var reader: ?std.Thread = null;
    var done_beside = false;
    var inserting: std.Thread.Id = 0;

    fn rebuild() void {
        rows = mgr().rebuildAdvancedVectorIndexNonBlocking(testing.allocator, "default", key) catch 0;
        done.store(true, .release);
    }
    fn hook(_: *geode.graph_storage_adapter.ManagedGraph) void {
        if (std.Thread.getCurrentId() != inserting or reader != null) return;
        reader = std.Thread.spawn(.{}, rebuild, .{}) catch return;
        for (0..1_000) |_| {
            if (done.load(.acquire)) break;
            fx.sleepMs(2);
        }
        done_beside = done.load(.acquire);
    }
    /// Insert a node on the shard of node `id` while `key` is rebuilt.
    fn run(k: []const u8, id: u64) !void {
        key = k;
        rows = 0;
        reader = null;
        done.store(false, .release);
        done_beside = false;
        inserting = std.Thread.getCurrentId();
        const shard = graph_store.getGlobalAdapter().?.nodeEngineShard("default", id);
        const beside = while (true) {
            const b = store().reserveNodeId();
            if (geode.sharded_store.shardIndex(b) == shard) break b;
        };
        geode.graph_storage_adapter.node_slot_allocated_hook = &hook;
        defer geode.graph_storage_adapter.node_slot_allocated_hook = null;
        const inserted = graph_store.getGlobalAdapter().?.bulkInsertNodeWithReservedId("default", beside, &.{"Beside"}, &.{});
        (reader orelse return error.TestUnexpectedResult).join();
        _ = try inserted;
        try testing.expect(!done_beside);
        try testing.expectEqual(@as(usize, 1), rows);
    }
};

test "round 4: a rebuild reads an edge that is not resident under its source's shard lock" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("edge4");
    try runs(ga, s, "CREATE INDEX ge4 ON GE4 (ege4) USING vector WITH (metric = 'l2')");
    try runs(ga, s, "CREATE (:GS4)-[:GE4 {ege4: vectorf32([1.0, 2.0])}]->(:GS4)");
    // Only a bounded cache drops an edge that is stored.
    const cap = store().edges.cap;
    store().edges.cap = 1024;
    defer store().edges.cap = cap;
    const edges = try store().allEdgeIds(ga);
    try testing.expectEqual(@as(usize, 1), edges.len);
    const edge = edges[0];
    const source = (try store().getEdgeHydratedChecked(edge)).?.from_id;
    store().installEdgeCacheHydrate();
    store().edges.remove(edge);
    const copy = try store().copyEdgeProperty(edge, "default", "GE4", "ege4");
    defer store().freeCopiedProperty(copy);
    try testing.expect(copy == .value);
    try testing.expect(!store().writersExcluded(edge));
    try EdgeOrNet.run("default\x1fge4", source);
}

test "round 4: a rebuild of an index that is not a vector's reads a node under its shard's lock" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("net4");
    try runs(ga, s, "CREATE INDEX net4 ON NET4 (addr) USING network_cidr");
    try runs(ga, s, "CREATE (:NET4 {addr: subnet('10.0.0.0/8')})");
    const ids = try store().getAllNodes(ga);
    const id = for (ids) |n| {
        const copy = try store().copyNodeProperty(n, "default", "NET4", "addr");
        defer store().freeCopiedProperty(copy);
        if (copy == .value) break n;
    } else return error.TestUnexpectedResult;
    store().installNodeCacheHydrate();
    store().nodes.remove(id);
    const names = try mgr().advancedIndexNamesForPropertyInGraphAlloc(ga, "default", "NET4", "addr");
    try EdgeOrNet.run(names[0], id);
}

test "round 4: the engine's record of a node may be read under its graph's write lock or its shard's, and no other" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const id = store().reserveNodeId();
    _ = try graph_store.getGlobalAdapter().?.bulkInsertNodeWithReservedId("default", id, &.{"L4"}, &.{});
    try testing.expect(!store().writersExcluded(id));
    {
        const lock = graph_store.acquireGraphReadLock("default");
        defer graph_store.releaseGraphLock(lock);
        try testing.expect(!store().writersExcluded(id));
        const record = store().lockRecord(id).?;
        defer record.release();
        try testing.expect(store().writersExcluded(id));
    }
    const lock = graph_store.acquireGraphWriteLock("default");
    defer graph_store.releaseGraphLock(lock);
    try testing.expect(store().writersExcluded(id));
}

// --- I-1 (round 3) ----------------------------------------------------------

const Unbuilt = struct {
    var ga: std.mem.Allocator = undefined;
    var session: []const u8 = "";
    var found: usize = 0;
    var err: ?anyerror = null;
    fn hook(name: []const u8) void {
        if (!std.mem.eql(u8, name, "default\x1fu1")) return;
        writeAndFind() catch |x| {
            err = x;
        };
    }
    fn writeAndFind() !void {
        try runs(ga, session, "CREATE (:U1 {k: 6, eu1: vectorf32([6.0, 0.0])})");
        found = try rowsOf(ga, session, "MATCH (n:U1) WHERE id(n) IN vector_knn('eu1', vectorf32([0.0, 0.0]), 6, 'l2') RETURN n");
    }
};

test "I-1: while CREATE INDEX builds, a write to the index does not hide the rows it lacks" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("u1");
    try runs(ga, s, "FOR i IN [1, 2, 3, 4, 5] CREATE (:U1 {k: i, eu1: vectorf32([1.0, 0.0])})");
    Unbuilt.ga = ga;
    Unbuilt.session = try e.f.session("u1b");
    Unbuilt.found = 0;
    Unbuilt.err = null;
    index_manager.test_vector_rebuild_before_swap = &Unbuilt.hook;
    defer index_manager.test_vector_rebuild_before_swap = null;
    try runs(ga, s, "CREATE INDEX u1 ON U1 (eu1) USING vector WITH (metric = 'l2')");
    if (Unbuilt.err) |x| return x;
    try testing.expectEqual(@as(usize, 6), Unbuilt.found);
    try testing.expectEqual(@as(usize, 6), try indexedRows("default\x1fu1"));
}

// --- I-2 (round 3) ----------------------------------------------------------

/// DROP INDEX and CREATE INDEX of the same name, by another session, while a
/// rebuild of the first index runs.
const Renewed = struct {
    var ga: std.mem.Allocator = undefined;
    var session: []const u8 = "";
    var create: []const u8 = "";
    var err: ?anyerror = null;
    var reader: ?*Probe = null;
    fn renew() void {
        renewOrFail() catch |x| {
            err = x;
        };
    }
    fn renewOrFail() !void {
        try runs(ga, session, "DROP INDEX v2");
        try runs(ga, session, create);
    }
    fn setUp(e: *Env, new: []const u8) !void {
        ga = e.f.ga();
        session = try e.f.session("v2");
        create = new;
        err = null;
        try runs(ga, session, "CREATE INDEX v2 ON V2 (ev2) USING vector WITH (metric = 'l2')");
        try runs(ga, session, "CREATE (:V2 {k: 1, ev2: vectorf32([1.0, 0.0]), ew2: vectorf32([1.0, 0.0, 0.0])})");
        try runs(ga, session, "CREATE (:V2 {k: 2, ev2: vectorf32([0.0, 1.0]), ew2: vectorf32([0.0, 1.0, 0.0])})");
    }
    /// Once the snapshot's lock is let go: renew the index, and fail the rebuild.
    fn failRebuild() void {
        if (Behind.fired != 0) return;
        const mg = graph_store.getGlobalAdapter().?.engines.get("default").?;
        if (!mg.rwlock.tryLock(gio())) return;
        mg.rwlock.unlock(gio());
        if (!mgr().isRebuilding("default\x1fv2")) return;
        Behind.hook("default\x1fv2");
        reader.?.fail.store(true, .release);
    }
};

test "I-2: a rebuild does not swap its content into an index created under its name with another metric" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try Renewed.setUp(&e, "CREATE INDEX v2 ON V2 (ev2) USING vector WITH (metric = 'cosine')");
    try Behind.run("default\x1fv2", &Renewed.renew, null);
    if (Renewed.err) |x| return x;
    try testing.expectEqual(.cosine, mgr().vectorIndexMetric("default\x1fv2").?);
    try testing.expectEqual(@as(usize, 1), try rowsOf(Renewed.ga, Renewed.session, "MATCH (n:V2 {k: 2}) WHERE id(n) IN vector_knn('ev2', vectorf32([0.0, 9.0]), 1, 'cosine') RETURN n"));
}

test "I-2: a rebuild does not swap its content into an index created under its name with another dimension" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try Renewed.setUp(&e, "CREATE INDEX v2 ON V2 (ew2) USING vector WITH (metric = 'l2')");
    try Behind.run("default\x1fv2", &Renewed.renew, null);
    if (Renewed.err) |x| return x;
    try testing.expectEqual(@as(usize, 1), try rowsOf(Renewed.ga, Renewed.session, "MATCH (n:V2 {k: 2}) WHERE id(n) IN vector_knn('ew2', vectorf32([0.0, 9.0, 0.0]), 1, 'l2') RETURN n"));
}

test "I-2: a rebuild that fails does not take out an index created under its name" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try Renewed.setUp(&e, "CREATE INDEX v2 ON V2 (ev2) USING vector WITH (metric = 'cosine')");
    const key = "default\x1fv2";
    var probe: Probe = .{ .child = testing.allocator, .hook = &Renewed.failRebuild };
    Renewed.reader = &probe;
    Behind.key = key;
    Behind.write = &Renewed.renew;
    Behind.meanwhile = null;
    Behind.fired = 0;
    Behind.thread = null;
    Behind.done.store(false, .release);
    try testing.expectError(error.OutOfMemory, mgr().rebuildAdvancedVectorIndexNonBlocking(probe.allocator(), "default", key));
    if (Behind.thread) |t| t.join();
    if (Renewed.err) |x| return x;
    try testing.expectEqual(@as(usize, 2), try indexedRows(key));
    try testing.expectEqual(.cosine, mgr().vectorIndexMetric(key).?);
}

// --- PR-5 (last: without the lock it crashes) -------------------------------

const Registry = struct {
    m: *index_manager.IndexManager,
    done: std.atomic.Value(bool) = .init(false),
    hits: std.atomic.Value(u64) = .init(0),

    fn probe(self: *Registry) void {
        while (!self.done.load(.acquire)) {
            if (self.m.hasAdvancedIndexForProperty("Churn", "absent")) _ = self.hits.fetchAdd(1, .monotonic);
            if (self.m.hasAdvancedIndexForLabel("Absent")) _ = self.hits.fetchAdd(1, .monotonic);
        }
    }
};

test "PR-5: the registry is probed while CREATE and DROP INDEX change it" {
    for (0..60) |_| {
        var m = index_manager.IndexManager.init(testing.allocator);
        defer m.deinit();
        var r: Registry = .{ .m = &m };
        var threads: [4]std.Thread = undefined;
        for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Registry.probe, .{&r});
        defer for (threads) |t| t.join();
        defer r.done.store(true, .release);
        var buf: [32]u8 = undefined;
        for (0..400) |i| {
            const name = try std.fmt.bufPrint(&buf, "churn_{d}", .{i});
            try m.createAdvancedIntervalIndex(name);
            try m.registerAdvancedPropertyIndex(name, "Churn", "p", .interval_tree);
            if (i % 3 == 0) try testing.expect(try m.dropAdvancedIndex(name, .interval_tree));
        }
        try testing.expectEqual(@as(u64, 0), r.hits.load(.monotonic));
    }
}
