// PS-8 (audit 2026-12-22): a vector index takes an overwrite and a removal
// without a rebuild. The old vector's internal id is retired, a search drops
// it, and one rebuild compacts an index once many ids are retired.
//
// CANARY: REQ=REQ-AUDIT-PS8-VECTOR-OVERWRITE; FEATURE="VectorIndex"; ASPECT=OverwriteRegression; STATUS=TESTED; TEST=tests/test_audit_vector_overwrite.zig; OWNER=index; UPDATED=2026-12-22

const std = @import("std");
const testing = std.testing;
const logging = @import("logging");
const geode = @import("geode");
const sa = @import("statement_atomicity_fixture.zig");
const fx = sa.fx;

const index_manager = geode.index_manager;
const txn_undo_log = geode.txn_undo_log;
const Wrapper = geode.index.advanced_types_index.VectorIndexWrapper;
const runs = sa.runs;
const rowsOf = sa.rowsOf;

fn gio() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const Env = struct {
    f: fx.Fixture,

    fn init(self: *Env) !void {
        try self.f.init();
        index_manager.cleanupGlobalIndexManager();
        _ = try index_manager.ensureGlobalIndexManager(testing.allocator);
    }
    fn deinit(self: *Env) void {
        index_manager.test_vector_rebuild_before_swap = null;
        self.f.deinit();
        txn_undo_log.deinitGlobalUndoLog();
    }
};

fn mgr() *index_manager.IndexManager {
    return index_manager.getGlobalIndexManager().?;
}

fn rebuilds() u64 {
    const m = mgr();
    m.rebuild_mutex.lockUncancelable(gio());
    defer m.rebuild_mutex.unlock(gio());
    return m.statistics.rebuild_count;
}

const Held = struct { live: usize, retired: usize };

fn held(key: []const u8) !Held {
    const m = mgr();
    m.rebuild_mutex.lockUncancelable(gio());
    defer m.rebuild_mutex.unlock(gio());
    const w = m.advanced_vector_indexes.get(key) orelse return error.IndexNotFound;
    return .{ .live = w.ids.count(), .retired = w.retired() };
}

fn runf(ga: std.mem.Allocator, s: []const u8, comptime fmt: []const u8, args: anytype) !void {
    try runs(ga, s, try std.fmt.allocPrint(ga, fmt, args));
}

/// Whether node `k` of label `l` is the nearest to (x, y).
fn nearest(ga: std.mem.Allocator, s: []const u8, l: []const u8, k: usize, x: i64, y: i64, metric: []const u8) !bool {
    const q = try std.fmt.allocPrint(ga, "MATCH (n:{s} {{k: {d}}}) WHERE id(n) IN vector_knn('e', vectorf32([{d}.0, {d}.0]), 1, '{s}') RETURN n", .{ l, k, x, y, metric });
    return 1 == try rowsOf(ga, s, q);
}

test "PS-8: writing the same vector, or a value that is no vector to a node the index lacks, changes nothing" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("p8a");
    try runs(ga, s, "CREATE INDEX a8 ON A8 (e) USING vector WITH (metric = 'l2')");
    try runs(ga, s, "CREATE (:A8 {k: 1, e: vectorf32([1.0, 0.0])})");
    try runs(ga, s, "CREATE (:A8 {k: 2})");
    const before = rebuilds();
    try runs(ga, s, "MATCH (n:A8 {k: 1}) SET n.e = vectorf32([1.0, 0.0])");
    try runs(ga, s, "MATCH (n:A8 {k: 2}) SET n.e = 7");
    try testing.expectEqual(before, rebuilds());
    try testing.expectEqual(Held{ .live = 1, .retired = 0 }, try held("default\x1fa8"));
}

test "PS-8: the rebuilds of a loop of overwrites do not grow with it, and knn answers the last vector" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("p8b");
    try runs(ga, s, "CREATE INDEX b8 ON B8 (e) USING vector WITH (metric = 'l2')");
    for (0..8) |i| try runf(ga, s, "CREATE (:B8 {{k: {d}, e: vectorf32([{d}.0, 0.0])}})", .{ i, i });
    const before = rebuilds();
    for ([_]usize{ 50, 200 }) |n| {
        for (0..n) |i| try runf(ga, s, "MATCH (n:B8 {{k: 3}}) SET n.e = vectorf32([0.0, {d}.0])", .{100 + i});
        std.debug.print("PS-8: {d} rebuilds after {d} overwrites\n", .{ rebuilds() - before, n });
        try testing.expectEqual(before, rebuilds());
        try testing.expect(try nearest(ga, s, "B8", 3, 0, @intCast(99 + n), "l2"));
        // Its first vector is gone: another node is the nearest there.
        try testing.expect(!try nearest(ga, s, "B8", 3, 3, 0, "l2"));
    }
    try testing.expectEqual(@as(usize, 8), (try held("default\x1fb8")).live);
}

test "PS-8: a removed vector is not found, and removing it rebuilds nothing" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("p8c");
    try runs(ga, s, "CREATE INDEX c8 ON C8 (e) USING vector WITH (metric = 'l2')");
    for (0..5) |i| try runf(ga, s, "CREATE (:C8 {{k: {d}, e: vectorf32([{d}.0, 0.0])}})", .{ i, i });
    const before = rebuilds();
    try runs(ga, s, "MATCH (n:C8 {k: 1}) REMOVE n.e");
    try testing.expectEqual(@as(usize, 4), (try held("default\x1fc8")).live);
    try runs(ga, s, "MATCH (n:C8 {k: 2}) SET n.e = 7");
    try testing.expectEqual(@as(usize, 3), (try held("default\x1fc8")).live);
    try testing.expectEqual(before, rebuilds());
    try testing.expect(!try nearest(ga, s, "C8", 1, 1, 0, "l2"));
    try testing.expectEqual(@as(usize, 3), try rowsOf(ga, s, "MATCH (n:C8) WHERE id(n) IN vector_knn('e', vectorf32([1.0, 0.0]), 5, 'l2') RETURN n"));
    // Taken back in.
    try runs(ga, s, "MATCH (n:C8 {k: 1}) SET n.e = vectorf32([1.0, 0.0])");
    try testing.expect(try nearest(ga, s, "C8", 1, 1, 0, "l2"));
    try testing.expectEqual(before, rebuilds());
}

test "PS-8: an overwrite is found under each metric" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("p8d");
    for ([_][]const u8{ "l2", "cosine", "dot" }) |metric| {
        const l = try std.fmt.allocPrint(ga, "D8{s}", .{metric});
        const key = try std.fmt.allocPrint(ga, "default\x1fd8{s}", .{metric});
        try runf(ga, s, "CREATE INDEX d8{s} ON {s} (e) USING vector WITH (metric = '{s}')", .{ metric, l, metric });
        try runf(ga, s, "CREATE (:{s} {{k: 1, e: vectorf32([5.0, 0.0])}})", .{l});
        try runf(ga, s, "CREATE (:{s} {{k: 2, e: vectorf32([0.0, 5.0])}})", .{l});
        try runf(ga, s, "CREATE (:{s} {{k: 3, e: vectorf32([-5.0, 0.0])}})", .{l});
        const before = rebuilds();
        try runf(ga, s, "MATCH (n:{s} {{k: 1}}) SET n.e = vectorf32([0.0, -5.0])", .{l});
        try testing.expectEqual(before, rebuilds());
        try testing.expectEqual(Held{ .live = 3, .retired = 1 }, try held(key));
        // `e` is indexed on one label per round, so drop the others' rows.
        const down = try nearest(ga, s, l, 1, 0, -5, metric);
        const right = try nearest(ga, s, l, 1, 5, 0, metric);
        try runf(ga, s, "DROP INDEX d8{s}", .{metric});
        try runf(ga, s, "MATCH (n:{s}) DELETE n", .{l});
        try testing.expect(down);
        // (5, 0) was node 1's: nothing nearer than a right angle is left.
        if (!std.mem.eql(u8, metric, "l2")) continue;
        try testing.expect(!right);
    }
}

/// `n` entities whose first vectors lie round the query, all moved away.
fn retiredCluster(w: *Wrapper, n: usize, moves: usize) !void {
    for (0..n) |i| {
        for (0..moves + 1) |m| {
            const near: f32 = @as(f32, @floatFromInt(i * 7 + m)) / 4096.0;
            const v = [_]f32{ 1.0 + near, 1.0, near };
            try w.insert(1000 + i, .{ .dim = 3, .data = &v });
        }
        const v = [_]f32{ @floatFromInt(i + 1), -20.0, @floatFromInt(n - i) };
        try w.insert(1000 + i, .{ .dim = 3, .data = &v });
    }
}

test "PS-8: a search gives k results though every vector near it is retired, under each metric" {
    // Few enough to compare each, and more than that (a graph search).
    for ([_]usize{ 5, 36 }) |moves| for ([_]Wrapper.DistanceMetric{ .l2, .cosine, .dot_product }) |metric| {
        var w = try Wrapper.init(testing.allocator, 3, metric);
        defer w.deinit();
        const n = 120;
        try retiredCluster(&w, n, moves);
        try testing.expectEqual(n * (moves + 1), w.retired());
        try testing.expectEqual(moves == 36, w.owners.items.len > Wrapper.compare_all_max);
        const q = [_]f32{ 1.0, 1.0, 0.0 };
        for ([_]u32{ 1, 10, n, n + 50 }) |k| {
            const found = try w.search(.{ .dim = 3, .data = &q }, k, testing.allocator);
            defer testing.allocator.free(found);
            try testing.expectEqual(@as(usize, @min(k, n)), found.len);
            var seen: std.AutoHashMapUnmanaged(u64, void) = .{};
            defer seen.deinit(testing.allocator);
            var last: f64 = -std.math.inf(f64);
            for (found) |r| {
                try testing.expect(r.node_id >= 1000 and r.node_id < 1000 + n);
                try testing.expect(!(try seen.getOrPut(testing.allocator, r.node_id)).found_existing);
                try testing.expect(r.distance >= last);
                last = r.distance;
            }
        }
    };
}

test "PS-8: a graph search over a larger index still finds the nearest after many overwrites" {
    const n = Wrapper.compare_all_max;
    const moved = 1000;
    var w = try Wrapper.init(testing.allocator, 4, .l2);
    defer w.deinit();
    var prng = std.Random.DefaultPrng.init(8);
    const rnd = prng.random();
    const at = try testing.allocator.alloc([4]f32, n);
    defer testing.allocator.free(at);
    const ids = try testing.allocator.alloc(u64, n);
    defer testing.allocator.free(ids);
    const rows = try testing.allocator.alloc([]const f32, n);
    defer testing.allocator.free(rows);
    for (at, ids, rows, 0..) |*v, *id, *row, i| {
        for (v) |*x| x.* = rnd.float(f32);
        id.* = i;
        row.* = v;
    }
    try w.batchInsert(ids, rows);
    // Half of the overwrites move one entity a little each time, half move
    // the others anywhere.
    for (0..moved) |m| {
        const i = if (m % 2 == 0) 7 else rnd.uintLessThan(usize, n);
        for (&at[i]) |*x| x.* = if (m % 2 == 0) x.* + 0.0001 else rnd.float(f32);
        try w.insert(i, .fromSlice(&at[i]));
    }
    try testing.expectEqual(@as(usize, moved), w.retired());
    w.checkGraph();
    var hits: usize = 0;
    const queries = 100;
    for (0..queries) |q| {
        // Every tenth query is beside the entity moved most.
        var v = at[7];
        if (q % 10 != 0) for (&v) |*x| {
            x.* = rnd.float(f32);
        };
        const found = try w.search(.fromSlice(&v), 10, testing.allocator);
        defer testing.allocator.free(found);
        try testing.expectEqual(@as(usize, 10), found.len);
        for (found) |f| {
            var nearer: usize = 0;
            for (at) |o| if (distance(&o, &v) < distance(&at[@intCast(f.node_id)], &v)) {
                nearer += 1;
            };
            if (nearer < 10) hits += 1;
        }
    }
    std.debug.print("PS-8: recall@10 {d}/{d} with {d} of {d} ids retired\n", .{ hits, 10 * queries, moved, n + moved });
    try testing.expect(hits >= 10 * queries * 9 / 10);
}

fn distance(a: *const [4]f32, b: *const [4]f32) f32 {
    var sum: f32 = 0;
    for (a, b) |x, y| sum += (x - y) * (x - y);
    return sum;
}

const Searcher = struct {
    const key = "default\x1ff8";
    const count = 12;
    var stop: std.atomic.Value(bool) = .init(false);
    var searches: std.atomic.Value(usize) = .init(0);
    var wrong: std.atomic.Value(usize) = .init(0);

    /// Every entity has a vector at every moment, so each search for all of
    /// them must return each of them once.
    fn loop() void {
        const q = [_]f32{ 0.0, 0.0 };
        while (!stop.load(.acquire)) {
            const found = mgr().queryAdvancedVectorIndex(key, .{ .dim = 2, .data = &q }, count) catch {
                _ = wrong.fetchAdd(1, .monotonic);
                return;
            };
            defer testing.allocator.free(found);
            var ok = found.len == count;
            for (found, 0..) |r, i| {
                for (found[0..i]) |o| if (o.node_id == r.node_id) {
                    ok = false;
                };
            }
            if (!ok) _ = wrong.fetchAdd(1, .monotonic);
            _ = searches.fetchAdd(1, .release);
        }
    }
};

test "PS-8: a search during overwrites finds each entity once" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("p8f");
    try runs(ga, s, "CREATE INDEX f8 ON F8 (e) USING vector WITH (metric = 'l2')");
    for (0..Searcher.count) |i| try runf(ga, s, "CREATE (:F8 {{k: {d}, e: vectorf32([{d}.0, 0.0])}})", .{ i, i });
    Searcher.stop.store(false, .release);
    Searcher.searches.store(0, .release);
    Searcher.wrong.store(0, .release);
    const t = try std.Thread.spawn(.{ .stack_size = 16 * 1024 * 1024 }, Searcher.loop, .{});
    var failed: ?anyerror = null;
    var i: usize = 0;
    // Until both have run enough, however the threads are scheduled.
    while (i < 120 or Searcher.searches.load(.acquire) < 50) : (i += 1) {
        runf(ga, s, "MATCH (n:F8 {{k: {d}}}) SET n.e = vectorf32([{d}.0, 1.0])", .{ i % Searcher.count, i }) catch |x| {
            failed = x;
            break;
        };
        if (Searcher.wrong.load(.acquire) > 0) break;
    }
    Searcher.stop.store(true, .release);
    t.join();
    if (failed) |x| return x;
    try testing.expectEqual(@as(usize, 0), Searcher.wrong.load(.acquire));
}

test "PS-8: an overwrite rolled back, or undone by its failed statement, leaves the first vector" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("p8g");
    try runs(ga, s, "CREATE INDEX g8 ON G8 (e) USING vector WITH (metric = 'l2')");
    for (1..4) |i| try runf(ga, s, "CREATE (:G8 {{k: {d}, e: vectorf32([{d}.0, 0.0])}})", .{ i, i });

    try fx.begin(ga, s);
    try runs(ga, s, "MATCH (n:G8 {k: 1}) SET n.e = vectorf32([50.0, 50.0])");
    _ = try fx.rollback(ga, s);
    try testing.expect(try nearest(ga, s, "G8", 1, 1, 0, "l2"));
    try testing.expect(!try nearest(ga, s, "G8", 1, 50, 50, "l2"));

    const r = try sa.runOn(ga, s, "MATCH (n:G8) SET n.e = vectorf32([50.0, 50.0]), n.z = 10 / (3 - n.k)");
    try testing.expect(r.failed());
    for (1..4) |i| try testing.expect(try nearest(ga, s, "G8", i, @intCast(i), 0, "l2"));
    try testing.expectEqual(@as(usize, 3), (try held("default\x1fg8")).live);
}

test "PS-8: an index is rebuilt from the store after a restart, without the retired vectors" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("p8h");
    try runs(ga, s, "CREATE INDEX h8 ON H8 (e) USING vector WITH (metric = 'l2')");
    for (0..6) |i| try runf(ga, s, "CREATE (:H8 {{k: {d}, e: vectorf32([{d}.0, 0.0])}})", .{ i, i });
    try runs(ga, s, "MATCH (n:H8 {k: 2}) SET n.e = vectorf32([0.0, 70.0])");
    try testing.expectEqual(Held{ .live = 6, .retired = 1 }, try held("default\x1fh8"));
    // What a restart leaves of an advanced index: its catalog row.
    index_manager.cleanupGlobalIndexManager();
    _ = try index_manager.ensureGlobalIndexManager(testing.allocator);
    try testing.expect(try nearest(ga, s, "H8", 2, 0, 70, "l2"));
    try testing.expect(!try nearest(ga, s, "H8", 2, 2, 0, "l2"));
    try testing.expectEqual(Held{ .live = 6, .retired = 0 }, try held("default\x1fh8"));
}

test "PS-8: one rebuild compacts an index once enough ids are retired" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("p8i");
    try runs(ga, s, "CREATE INDEX i8 ON I8 (e) USING vector WITH (metric = 'l2')");
    const n = 64;
    for (0..n) |i| try runf(ga, s, "CREATE (:I8 {{k: {d}, e: vectorf32([{d}.0, 0.0])}})", .{ i, i });
    const before = rebuilds();
    var writes: usize = 0;
    while (writes + n < Wrapper.compaction_min_retired) : (writes += n) {
        try runf(ga, s, "MATCH (n:I8) SET n.e = vectorf32([n.k, {d}.0])", .{writes + 1});
    }
    try testing.expectEqual(before, rebuilds());
    try testing.expectEqual(writes, (try held("default\x1fi8")).retired);
    for (0..2) |_| {
        try runf(ga, s, "MATCH (n:I8) SET n.e = vectorf32([n.k, {d}.0])", .{writes + 1});
        writes += n;
    }
    try testing.expectEqual(before + 1, rebuilds());
    const h = try held("default\x1fi8");
    try testing.expectEqual(@as(usize, n), h.live);
    try testing.expect(h.retired <= n);
    try testing.expect(try nearest(ga, s, "I8", 9, 9, @intCast(writes - n + 1), "l2"));
}

const During = struct {
    var ga: std.mem.Allocator = undefined;
    var session: []const u8 = "";
    var fired: u32 = 0;
    var err: ?anyerror = null;
    fn hook(name: []const u8) void {
        if (!std.mem.eql(u8, name, "default\x1fj8")) return;
        fired += 1;
        if (fired > 1) return;
        write() catch |x| {
            err = x;
        };
    }
    fn write() !void {
        try runs(ga, session, "MATCH (n:J8 {k: 1}) SET n.e = vectorf32([0.0, 80.0])");
        try runs(ga, session, "MATCH (n:J8 {k: 2}) REMOVE n.e");
        try runs(ga, session, "CREATE (:J8 {k: 5, e: vectorf32([0.0, -80.0])})");
        // The index in use has them at once.
        if (!try nearest(ga, session, "J8", 1, 0, 80, "l2")) return error.OverwriteNotFound;
        if (!try nearest(ga, session, "J8", 5, 0, -80, "l2")) return error.CreateNotFound;
    }
};

test "PS-8: writes made while the index is rebuilt are found during it and after it, in one pass" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    During.ga = e.f.ga();
    During.session = try e.f.session("p8j");
    During.fired = 0;
    During.err = null;
    const ga = During.ga;
    const s = During.session;
    try runs(ga, s, "CREATE INDEX j8 ON J8 (e) USING vector WITH (metric = 'l2')");
    for (1..5) |i| try runf(ga, s, "CREATE (:J8 {{k: {d}, e: vectorf32([{d}.0, 0.0])}})", .{ i, i });
    index_manager.test_vector_rebuild_before_swap = &During.hook;
    _ = try mgr().rebuildAdvancedVectorIndexNonBlocking(testing.allocator, "default", "default\x1fj8");
    index_manager.test_vector_rebuild_before_swap = null;
    if (During.err) |x| return x;
    try testing.expectEqual(@as(u32, 1), During.fired);
    try testing.expectEqual(@as(usize, 4), (try held("default\x1fj8")).live);
    try testing.expect(try nearest(ga, s, "J8", 1, 0, 80, "l2"));
    try testing.expect(!try nearest(ga, s, "J8", 1, 1, 0, "l2"));
    try testing.expect(!try nearest(ga, s, "J8", 2, 2, 0, "l2"));
    try testing.expect(try nearest(ga, s, "J8", 5, 0, -80, "l2"));
}

test "PS-8: a write indexed late gives the index the store's vector, not its own older one" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("p8k");
    try runs(ga, s, "CREATE INDEX k8 ON K8 (e) USING vector WITH (metric = 'l2')");
    try runs(ga, s, "CREATE (:K8 {k: 1, e: vectorf32([1.0, 0.0])})");
    try runs(ga, s, "CREATE (:K8 {k: 2, e: vectorf32([0.0, 60.0])})");
    try runs(ga, s, "MATCH (n:K8 {k: 1}) SET n.e = vectorf32([0.0, 90.0])");
    const at_store = [_]f32{ 0.0, 90.0 };
    const older = [_]f32{ 1.0, 0.0 };
    const id = blk: {
        const found = try mgr().queryAdvancedVectorIndex("default\x1fk8", .fromSlice(&at_store), 1);
        defer testing.allocator.free(found);
        break :blk found[0].node_id;
    };
    // The index as a session whose write was replaced meanwhile left it.
    try testing.expect(mgr().tryIncrementalInsertForPropertyInGraph("default", "K8", "e", id, .{ .ExtValue = .{ .VectorF32 = .{ .dim = 2, .data = &older } } }));
    try testing.expect(!try nearest(ga, s, "K8", 1, 0, 90, "l2"));
    // What the fast path runs after its commit.
    try testing.expect(mgr().refreshCommittedPropertyInGraph(testing.allocator, "default", "K8", "e", id));
    try testing.expect(try nearest(ga, s, "K8", 1, 0, 90, "l2"));
}

// --- Round 3 ----------------------------------------------------------------

/// `n` vectors in clusters far apart, one cluster after another.
const Clusters = struct {
    flat: []f32,
    rows: [][]const f32,
    ids: []u64,

    fn init(n: usize, clusters: usize) !Clusters {
        const a = testing.allocator;
        var prng = std.Random.DefaultPrng.init(42);
        const rnd = prng.random();
        const c: Clusters = .{ .flat = try a.alloc(f32, n * 8), .rows = try a.alloc([]const f32, n), .ids = try a.alloc(u64, n) };
        const centers = try a.alloc(f32, clusters * 8);
        defer a.free(centers);
        for (centers) |*x| x.* = rnd.float(f32) * 10;
        for (c.rows, c.ids, 0..) |*row, *id, i| {
            const v = c.flat[i * 8 ..][0..8];
            for (v, centers[(i * clusters / n) * 8 ..][0..8]) |*x, at| x.* = at + rnd.floatNorm(f32) * 0.05;
            row.* = v;
            id.* = 1000 + i;
        }
        return c;
    }
    fn deinit(self: Clusters) void {
        testing.allocator.free(self.flat);
        testing.allocator.free(self.rows);
        testing.allocator.free(self.ids);
    }
};

/// How many of the ten nearest `w` finds, in percent, for 100 of `rows`.
fn recallOf(w: *Wrapper, rows: []const []const f32) !usize {
    var hits: usize = 0;
    for (0..100) |i| {
        const q = rows[i * rows.len / 100];
        const found = try w.search(.fromSlice(q), 10, testing.allocator);
        defer testing.allocator.free(found);
        for (found) |f| {
            var nearer: usize = 0;
            const own = rows[@intCast(f.node_id - 1000)];
            for (rows) |r| nearer += @intFromBool(sq(r, q) < sq(own, q));
            hits += @intFromBool(nearer < 10);
        }
    }
    return hits / 10;
}

fn sq(a: []const f32, b: []const f32) f32 {
    var sum: f32 = 0;
    for (a, b) |x, y| sum += (x - y) * (x - y);
    return sum;
}

test "I-3: a search of a clustered index finds the nearest, after a build and after inserts" {
    const c = try Clusters.init(5005, 5);
    defer c.deinit();
    for ([_]usize{ 5005, 4200 }) |built| {
        var w = try Wrapper.init(testing.allocator, 8, .l2);
        defer w.deinit();
        try w.batchInsert(c.ids[0..built], c.rows[0..built]);
        w.checkGraph();
        for (c.ids[built..], c.rows[built..]) |id, row| try w.insert(id, .fromSlice(row));
        const recall = try recallOf(&w, c.rows);
        std.debug.print("I-3: recall@10 {d}% of 5005 clustered vectors, {d} by the build\n", .{ recall, built });
        try testing.expect(recall >= 99);
    }
}

test "I-3: a search for every vector gives every vector" {
    const c = try Clusters.init(Wrapper.compare_all_max + 1, 2);
    defer c.deinit();
    var w = try Wrapper.init(testing.allocator, 8, .l2);
    defer w.deinit();
    try w.batchInsert(c.ids, c.rows);
    const found = try w.search(.fromSlice(c.rows[0]), @intCast(c.ids.len), testing.allocator);
    defer testing.allocator.free(found);
    try testing.expectEqual(c.ids.len, found.len);
}

test "I-3: comparing every vector ends on a cancel and on the budget" {
    const rb = geode.read_budget;
    const c = try Clusters.init(2000, 2);
    defer c.deinit();
    var w = try Wrapper.init(testing.allocator, 8, .l2);
    defer w.deinit();
    try w.batchInsert(c.ids, c.rows);
    const flag: std.atomic.Value(bool) = .init(true);
    for ([_]rb.Scope{ .{ .budget_bytes = 1 << 30, .cancel = &flag }, .{ .budget_bytes = 1000 } }) |scope| {
        var s = scope;
        rb.beginScope(&s);
        defer rb.endScope(&s);
        if (w.search(.fromSlice(c.rows[0]), 2000, testing.allocator)) |found| {
            testing.allocator.free(found);
            return error.SearchNotEnded;
        } else |err| {
            // Not named: the search raised neither before.
            try testing.expectEqualStrings(if (scope.cancel != null) "ReadQueryCancelled" else "ReadQueryBudgetExceeded", @errorName(err));
        }
    }
}

test "DELETE and DETACH DELETE take the vectors out, and enough of them compact the index" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("r3d");
    const key = "default\x1fd9";
    try runs(ga, s, "CREATE INDEX d9 ON D9 (e) USING vector WITH (metric = 'l2')");
    for (0..30) |i| {
        try runf(ga, s, "CREATE (:D9 {{k: {d}, e: vectorf32([{d}.0, 0.0])}})", .{ i, i });
        try runs(ga, s, "MATCH (n:D9) DELETE n");
        try runf(ga, s, "CREATE (:D9 {{k: {d}, e: vectorf32([{d}.0, 0.0])}})-[:T9]->(:E9)", .{ i, i });
        try runs(ga, s, "MATCH (n:D9) DETACH DELETE n");
    }
    try testing.expectEqual(Held{ .live = 0, .retired = 60 }, try held(key));

    try runs(ga, s, "CREATE (:D9 {k: 1, e: vectorf32([1.0, 0.0])})");
    try fx.begin(ga, s);
    try runs(ga, s, "MATCH (n:D9) DELETE n");
    _ = try fx.rollback(ga, s);
    try testing.expect(try nearest(ga, s, "D9", 1, 1, 0, "l2"));

    const before = rebuilds();
    for (0..Wrapper.compaction_min_retired / 64) |i| {
        try runf(ga, s, "FOR i IN range(0, 64) CREATE (:D9 {{k: 9, e: vectorf32([i, {d}.0])}})", .{i});
        try runs(ga, s, "MATCH (n:D9 {k: 9}) DELETE n");
    }
    try testing.expectEqual(before + 1, rebuilds());
    try testing.expectEqual(Held{ .live = 1, .retired = 0 }, try held(key));
}

const Bulk = struct {
    var retired: usize = 0;
    fn hook(name: []const u8) void {
        if (std.mem.eql(u8, name, "default\x1fb9")) retired = mgr().advanced_vector_indexes.get(name).?.retired();
    }
};

test "I-5: a SET that makes an index due for its rebuild inserts nothing under the write lock" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("r3b");
    const n = Wrapper.compaction_min_retired;
    try runf(ga, s, "FOR i IN range(0, {d}) CREATE (:B9 {{k: i, e: vectorf32([i, 0.0])}})", .{n});
    try runs(ga, s, "CREATE INDEX b9 ON B9 (e) USING vector WITH (metric = 'l2')");
    index_manager.test_vector_rebuild_before_swap = &Bulk.hook;
    for ([_][]const u8{
        "MATCH (n:B9) SET n.e = vectorf32([n.k, 7.0])",
        "FOR i IN [1] MATCH (n:B9) SET n.e = vectorf32([n.k, 8.0])",
        "MATCH (n:B9) SET n = {k: n.k, e: vectorf32([n.k, 9.0])}",
    }, 7..) |q, y| {
        const before = rebuilds();
        Bulk.retired = std.math.maxInt(usize);
        try runs(ga, s, q);
        std.debug.print("I-5: {d} vectors retired before the rebuild\n", .{Bulk.retired});
        try testing.expectEqual(@as(usize, 0), Bulk.retired);
        try testing.expectEqual(before + 1, rebuilds());
        try testing.expectEqual(Held{ .live = n, .retired = 0 }, try held("default\x1fb9"));
        try testing.expect(try nearest(ga, s, "B9", 5, 5, @intCast(y), "l2"));
    }
}

test "an index is compacted where no transport runs the rebuilds" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("r3q");
    try runs(ga, s, "CREATE INDEX q9 ON Q9 (e) USING vector WITH (metric = 'l2')");
    try runs(ga, s, "FOR i IN range(0, 64) CREATE (:Q9 {k: i, e: vectorf32([i, 0.0])})");
    const execution = geode.execution;
    const ctx: execution.ExecutionContext = .{ .catalog = try execution.ensureCatalogInstance(testing.allocator) };
    const before = rebuilds();
    for (1..Wrapper.compaction_min_retired / 64 + 1) |i| {
        var parsed = try geode.parseGql(try std.fmt.allocPrint(ga, "MATCH (n:Q9) SET n.e = vectorf32([n.k, {d}.0])", .{i}), ga);
        defer parsed.deinit();
        _ = try execution.executeStatementWithContext(ga, parsed.program.statements[0], ctx);
    }
    try testing.expectEqual(before + 1, rebuilds());
    try testing.expect((try held("default\x1fq9")).retired < 64);
}

// --- Round 4: the graph is judged by searching it ---------------------------

const ati = geode.index.advanced_types_index;
const graph_check = geode.index.vector_graph_check;

/// As the index orders by.
fn metricDistance(metric: Wrapper.DistanceMetric, a: []const f32, b: []const f32) f32 {
    var dot: f32 = 0;
    var aa: f32 = 0;
    var bb: f32 = 0;
    for (a, b) |x, y| {
        dot += x * y;
        aa += x * x;
        bb += y * y;
    }
    return switch (metric) {
        .l2 => sq(a, b),
        .cosine => 1 - dot / (@sqrt(aa) * @sqrt(bb)),
        .dot_product => -dot,
    };
}

/// `base` vectors at random, then `extra` almost equal ones (or random ones).
const Grouped = struct {
    dim: u16,
    metric: Wrapper.DistanceMetric,
    flat: []f32,
    rows: [][]const f32,
    ids: []u64,
    base: usize,

    fn init(metric: Wrapper.DistanceMetric, dim: u16, base: usize, extra: usize, spread: ?f32) !Grouped {
        const a = testing.allocator;
        var prng = std.Random.DefaultPrng.init(7);
        const rnd = prng.random();
        const n = base + extra;
        const g: Grouped = .{ .dim = dim, .metric = metric, .base = base, .flat = try a.alloc(f32, n * dim), .rows = try a.alloc([]const f32, n), .ids = try a.alloc(u64, n) };
        const centre = try a.alloc(f32, dim);
        defer a.free(centre);
        for (centre) |*x| x.* = if (metric == .cosine) rnd.floatNorm(f32) else 0.5;
        for (g.rows, g.ids, 0..) |*row, *id, i| {
            const v = g.flat[i * dim ..][0..dim];
            for (v, centre) |*x, at| x.* = if (i >= base and spread != null)
                at + rnd.floatNorm(f32) * spread.?
            else if (metric == .cosine) rnd.floatNorm(f32) else rnd.float(f32);
            row.* = v;
            id.* = 1000 + i;
        }
        return g;
    }
    fn deinit(self: Grouped) void {
        testing.allocator.free(self.flat);
        testing.allocator.free(self.rows);
        testing.allocator.free(self.ids);
    }
    fn near(self: Grouped, q: []const f32) ![]At {
        const list = try testing.allocator.alloc(At, self.rows.len);
        for (list, self.rows, 0..) |*x, row, i| x.* = .{ .d = metricDistance(self.metric, q, row), .i = i };
        std.mem.sortUnstable(At, list, {}, At.less);
        return list;
    }
    /// recall@10, in percent, for 50 vectors ranked `from` and on from the
    /// group's first.
    fn recall(self: Grouped, w: *Wrapper, from: usize, step: usize) !usize {
        const around = try self.near(self.rows[@min(self.base, self.rows.len - 1)]);
        defer testing.allocator.free(around);
        var hits: usize = 0;
        for (0..50) |i| {
            const q = self.rows[around[from + i * step].i];
            const exact = try self.near(q);
            defer testing.allocator.free(exact);
            const found = try w.search(.fromSlice(q), 10, testing.allocator);
            defer testing.allocator.free(found);
            for (found) |f| hits += @intFromBool(metricDistance(self.metric, q, self.rows[f.node_id - 1000]) <= exact[9].d);
        }
        return hits / 5;
    }
    const At = struct {
        d: f32,
        i: usize,
        fn less(_: void, a: At, b: At) bool {
            return a.d < b.d;
        }
    };
};

test "round 4, I-1: a search near a dense group finds the nearest, after a build and after inserts" {
    const Case = struct { metric: Wrapper.DistanceMetric, dim: u16, extra: usize, inserted: bool = false };
    for ([_]Case{
        .{ .metric = .l2, .dim = 4, .extra = 300 },
        .{ .metric = .l2, .dim = 4, .extra = 624, .inserted = true },
        .{ .metric = .cosine, .dim = 32, .extra = 700 },
        .{ .metric = .cosine, .dim = 128, .extra = 700 },
    }) |c| {
        const g = try Grouped.init(c.metric, c.dim, 4200, c.extra, 0.001);
        defer g.deinit();
        var w = try Wrapper.init(testing.allocator, c.dim, c.metric);
        defer w.deinit();
        const built = if (c.inserted) g.base else g.rows.len;
        try w.batchInsert(g.ids[0..built], g.rows[0..built]);
        w.checkGraph();
        for (g.ids[built..], g.rows[built..]) |id, row| try w.insert(id, .fromSlice(row));
        const recall = try g.recall(&w, c.extra, 6);
        std.debug.print("round 4, I-1: {s} dim {d}, {d} close ones{s}: recall@10 {d}%\n", .{ @tagName(c.metric), c.dim, c.extra, if (c.inserted) " inserted" else "", recall });
        try testing.expect(recall >= graph_check.min_recall_percent);
        w.checkGraph();
        try testing.expect(!w.graphInUse());
        try testing.expect(try g.recall(&w, c.extra, 6) >= graph_check.min_recall_percent);
    }
}

test "round 4, I-1: a graph over random vectors is used" {
    for ([_]Wrapper.DistanceMetric{ .l2, .cosine, .dot_product }) |metric| {
        const g = try Grouped.init(metric, 8, 4200, 300, null);
        defer g.deinit();
        var w = try Wrapper.init(testing.allocator, 8, metric);
        defer w.deinit();
        try w.batchInsert(g.ids, g.rows);
        try testing.expect(w.checkDue());
        try testing.expect(!w.graphInUse());
        w.checkGraph();
        std.debug.print("round 4, I-1: {s} graph used {any}, {d} distances for {d} vectors, worst {d}%\n", .{ @tagName(metric), w.graphInUse(), w.graph.compared, g.rows.len, w.graph.worst });
        try testing.expect(!w.checkDue());
        try testing.expect(w.graphInUse());
        // 400 exact answers, and the ranks around three places.
        try testing.expect(w.graph.compared < 512 * g.rows.len);
        try testing.expect(try g.recall(&w, 0, 80) >= graph_check.min_recall_percent);
    }
}

const Checking = struct {
    var held_up: std.atomic.Value(bool) = .init(false);
    /// Holds a check up until it is told to stop.
    fn untilStopped(w: *Wrapper) void {
        held_up.store(true, .release);
        while (!w.stop.load(.acquire)) fx.sleepMs(1);
    }
    /// Whether the graph of `key` is used, once it is judged.
    fn verdict(key: []const u8) !bool {
        for (0..60_000) |_| {
            if (mgr().vectorGraphInUse(key)) |used| return used;
            fx.sleepMs(1);
        }
        return error.NotJudged;
    }
    /// Wait until no check runs.
    fn ended() !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        for (0..60_000) |_| {
            mgr().rebuild_mutex.lockUncancelable(io);
            const busy = mgr().checking;
            mgr().rebuild_mutex.unlock(io);
            if (!busy) return;
            fx.sleepMs(1);
        }
        return error.StillChecking;
    }
};

fn insertRows(label: []const u8, g: Grouped) ![]u64 {
    const adapter = geode.graph_store.getGlobalAdapter().?;
    const store = geode.graph_store.getGlobalStore(testing.allocator);
    const ids = try testing.allocator.alloc(u64, g.rows.len);
    errdefer testing.allocator.free(ids);
    for (ids, g.rows, 0..) |*id, row, i| {
        id.* = store.reserveNodeId();
        _ = try adapter.bulkInsertNodeWithReservedId("default", id.*, &.{label}, &.{
            .{ .key = "k", .value = .{ .Int = @intCast(i) } },
            .{ .key = "e", .value = .{ .ExtValue = .{ .VectorF32 = .{ .dim = g.dim, .data = @constCast(row) } } } },
        });
    }
    return ids;
}

test "round 4, I-1: vector_knn finds the stored vectors around a dense group by their own value" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("r4g");
    const g = try Grouped.init(.l2, 4, 9000, 280, 0.001);
    defer g.deinit();
    try runs(ga, s, "CREATE INDEX r4g ON R4G (e) USING vector WITH (metric = 'l2')");
    const ids = try insertRows("R4G", g);
    defer testing.allocator.free(ids);
    // The graph depends on the order of the inserts alone. In this one the
    // graph finds 117 of the 200 below, and leads to all but 78 vectors.
    const order = try testing.allocator.alloc(usize, ids.len);
    defer testing.allocator.free(order);
    for (order, 0..) |*o, i| o.* = i;
    var prng = std.Random.DefaultPrng.init(2);
    prng.random().shuffle(usize, order);
    for (order) |i| try testing.expect(mgr().refreshCommittedPropertyInGraph(testing.allocator, "default", "R4G", "e", ids[i]));
    try testing.expectEqual(Held{ .live = ids.len, .retired = 0 }, try held("default\x1fr4g"));

    var line: [64 * 1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&line);
    logging.reset();
    logging.init(.{ .writer = &writer });
    defer logging.reset();
    const around = try g.near(g.rows[g.base]);
    defer testing.allocator.free(around);
    // Before the graph is judged, or while, and after.
    var found: [2]usize = @splat(0);
    var used = false;
    for (&found) |*n| {
        for (around[280..480]) |at| {
            const v = g.rows[at.i];
            const q = try std.fmt.allocPrint(ga, "MATCH (n:R4G {{k: {d}}}) WHERE id(n) IN vector_knn('e', vectorf32([{d}, {d}, {d}, {d}]), 10, 'l2') RETURN n", .{ at.i, v[0], v[1], v[2], v[3] });
            n.* += try rowsOf(ga, s, q);
        }
        used = try Checking.verdict("default\x1fr4g");
    }
    std.debug.print("round 4, I-1: {any} of 200 found by their own value, graph used {any}\n", .{ found, used });
    const least: usize = if (used) 2 * graph_check.min_own_percent else 200;
    for (found) |n| try testing.expect(n >= least);

    // The log says which of the two answers.
    try Checking.ended();
    const said = writer.buffered();
    std.debug.print("round 4, I-1: logged: {s}\n", .{said});
    try testing.expect(std.mem.indexOf(u8, said, if (used) "vector index graph accepted" else "vector index graph refused") != null);
    try testing.expect(std.mem.indexOf(u8, said, "r4g") != null);
}

/// Inserts rows while a check runs.
const Late = struct {
    var g: Grouped = undefined;
    var next: usize = 0;
    var chunks: usize = 0;
    var from_chunk: usize = 0;
    var each: usize = 0;
    var used = false;
    var failed: ?anyerror = null;

    fn insert(w: *Wrapper) void {
        chunks += 1;
        used = used or w.graphInUse();
        if (chunks != from_chunk) return;
        for (0..@min(each, g.rows.len - next)) |_| {
            w.insert(g.ids[next], .fromSlice(g.rows[next])) catch |err| {
                failed = err;
            };
            next += 1;
        }
    }
};

test "review 4, 1: vectors inserted while the graph is judged are not taken for judged" {
    // All of a group at once, or some more of it during each check.
    for ([_]usize{ 500, 100 }) |each| {
        // Fewer than the sixteenth that has the graph judged again anyway.
        Late.g = try Grouped.init(.l2, 4, 9000, 500, 0.001);
        defer Late.g.deinit();
        const g = Late.g;
        graph_check.test_before_chunk = &Late.insert;
        defer graph_check.test_before_chunk = null;
        // How long a check of the random vectors alone is, and that it finds
        // their graph good: only then does it matter what comes late.
        {
            var alone = try Wrapper.init(testing.allocator, 4, .l2);
            defer alone.deinit();
            try alone.batchInsert(g.ids[0..g.base], g.rows[0..g.base]);
            Late.from_chunk = 0;
            Late.chunks = 0;
            alone.checkGraph();
            try testing.expect(alone.graphInUse());
        }
        var w = try Wrapper.init(testing.allocator, 4, .l2);
        defer w.deinit();
        try w.batchInsert(g.ids[0..g.base], g.rows[0..g.base]);
        Late.failed = null;
        Late.from_chunk = Late.chunks * 95 / 100;
        Late.next = g.base;
        Late.each = each;
        var checks: usize = 0;
        while (checks == 0 or w.checkDue()) : (checks += 1) {
            try testing.expect(checks < 12);
            Late.chunks = 0;
            Late.used = false;
            w.checkGraph();
            // Compared exactly while a check runs again for them.
            try testing.expect(checks == 0 or !Late.used);
        }
        if (Late.failed) |err| return err;
        graph_check.test_before_chunk = null;
        const own = try ownFound(&w, g, Late.next - g.base);
        std.debug.print("review 4, 1: {d} during each check: {d} inserted, {d} checks, graph used {any}, {d} of 200 found by their own value\n", .{ each, Late.next - g.base, checks, w.graphInUse(), own });
        try testing.expect(checks > 1);
        try testing.expect(own >= 2 * graph_check.min_own_percent);
    }
}

const Steady = struct {
    var g: Grouped = undefined;
    var next: usize = 0;
    var chunks: usize = 0;
    var failed: ?anyerror = null;

    /// Some rows before each chunk, once the check knows how many nodes it
    /// judges: the older ones get links to the new ones.
    fn insert(w: *Wrapper) void {
        chunks += 1;
        if (chunks == 1) return;
        for (0..@min(5, g.rows.len - next)) |_| {
            w.insert(g.ids[next], .fromSlice(g.rows[next])) catch |err| {
                failed = err;
            };
            next += 1;
        }
    }
};

test "review 4: vectors inserted all through a check do not end the process" {
    Steady.g = try Grouped.init(.l2, 4, 9000, 500, 0.001);
    defer Steady.g.deinit();
    const g = Steady.g;
    var w = try Wrapper.init(testing.allocator, 4, .l2);
    defer w.deinit();
    try w.batchInsert(g.ids[0..g.base], g.rows[0..g.base]);
    Steady.next = g.base;
    Steady.chunks = 0;
    Steady.failed = null;
    graph_check.test_before_chunk = &Steady.insert;
    defer graph_check.test_before_chunk = null;
    var checks: usize = 0;
    while (checks == 0 or w.checkDue()) : (checks += 1) {
        try testing.expect(checks < 12);
        w.checkGraph();
    }
    if (Steady.failed) |err| return err;
    graph_check.test_before_chunk = null;
    try testing.expectEqual(g.rows.len, Steady.next);
    const own = try ownFound(&w, g, 500);
    std.debug.print("review 4: 5 before each chunk: {d} checks, graph used {any}, {d} of 200 found by their own value\n", .{ checks, w.graphInUse(), own });
    try testing.expect(own >= 2 * graph_check.min_own_percent);
}

const Asked = struct {
    var live: usize = 0;
    var retired: usize = 0;
    fn count(is_live: bool) void {
        if (is_live) live += 1 else retired += 1;
    }
};

test "review 4, 2: the graph is judged by live vectors only" {
    const g = try Grouped.init(.l2, 8, 4500, 0, null);
    defer g.deinit();
    var w = try Wrapper.init(testing.allocator, 8, .l2);
    defer w.deinit();
    try w.batchInsert(g.ids, g.rows);
    for (g.ids, 0..) |id, i| if (i % 3 != 0) {
        try testing.expect(w.remove(id));
    };
    Asked.live = 0;
    Asked.retired = 0;
    graph_check.test_on_query = &Asked.count;
    defer graph_check.test_on_query = null;
    w.checkGraph();
    std.debug.print("review 4, 2: {d} live and {d} retired vectors looked up\n", .{ Asked.live, Asked.retired });
    // Its random part at least, which has 1,500 live vectors to draw from.
    try testing.expect(Asked.live >= graph_check.own_queries);
    try testing.expectEqual(@as(usize, 0), Asked.retired);
}

/// How many of the 200 vectors past the `skip` nearest to the group's first
/// one are found by their own value.
fn ownFound(w: *Wrapper, g: Grouped, skip: usize) !usize {
    const near = try g.near(g.rows[g.base]);
    defer testing.allocator.free(near);
    var own: usize = 0;
    var asked: usize = 0;
    for (near[skip..]) |at| {
        if (!w.contains(g.ids[at.i])) continue;
        if (asked == 200) break;
        asked += 1;
        const found = try w.search(.fromSlice(g.rows[at.i]), 10, testing.allocator);
        defer testing.allocator.free(found);
        for (found) |f| own += @intFromBool(f.node_id == g.ids[at.i]);
    }
    return own;
}

test "round 4, I-1: a running check holds up no query and no write, and DROP INDEX ends it" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const ga = e.f.ga();
    const s = try e.f.session("r4c");
    const g = try Grouped.init(.l2, 4, 4200, 0, null);
    defer g.deinit();
    testing.allocator.free(try insertRows("R4C", g));
    try runs(ga, s, "CREATE INDEX r4c ON R4C (e) USING vector WITH (metric = 'l2')");
    // The transport's part of it.
    try testing.expectEqual(g.rows.len, try mgr().rebuildAdvancedVectorIndexNonBlocking(testing.allocator, "default", "default\x1fr4c"));
    Checking.held_up.store(false, .release);
    graph_check.test_before_chunk = &Checking.untilStopped;
    defer graph_check.test_before_chunk = null;
    const query = "MATCH (n:R4C {k: 5000}) WHERE id(n) IN vector_knn('e', vectorf32([7.0, 7.0, 7.0, 7.0]), 1, 'l2') RETURN n";
    // A knn is evaluated for a row that MATCH finds.
    try testing.expectEqual(@as(usize, 0), try rowsOf(ga, s, "MATCH (n:R4C {k: 0}) WHERE id(n) IN vector_knn('e', vectorf32([7.0, 7.0, 7.0, 7.0]), 1, 'l2') AND n.k = 1 RETURN n"));
    for (0..10_000) |_| {
        if (Checking.held_up.load(.acquire)) break;
        fx.sleepMs(1);
    }
    try testing.expect(Checking.held_up.load(.acquire));
    try runs(ga, s, "CREATE (:R4C {k: 5000, e: vectorf32([7.0, 7.0, 7.0, 7.0])})");
    try testing.expectEqual(@as(usize, 1), try rowsOf(ga, s, query));
    try runs(ga, s, "DROP INDEX r4c");
    try testing.expect(!mgr().hasAdvancedIndexNamed("default\x1fr4c"));
}

const Compared = struct {
    var chunks: usize = 0;
    var overwritten = false;
    /// Moves the entities nearest to the query away, once.
    fn overwrite(w: *Wrapper) void {
        chunks += 1;
        // A pass that held the locks to its end would not come back here.
        if (!w.map_lock.tryLock(gio())) return;
        w.map_lock.unlock(gio());
        if (chunks != 3 or overwritten) return;
        overwritten = true;
        for (0..40) |i| w.insert(i, .fromSlice(&.{ 1_000_000 + @as(f32, @floatFromInt(i)), 0 })) catch return;
    }
};

test "round 4: a comparison whose nearest were overwritten meanwhile is made again in chunks" {
    var w = try Wrapper.init(testing.allocator, 2, .l2);
    defer w.deinit();
    const n = 4000;
    const flat = try testing.allocator.alloc([2]f32, n);
    defer testing.allocator.free(flat);
    const rows = try testing.allocator.alloc([]const f32, n);
    defer testing.allocator.free(rows);
    const ids = try testing.allocator.alloc(u64, n);
    defer testing.allocator.free(ids);
    for (flat, rows, ids, 0..) |*v, *row, *id, i| {
        v.* = .{ @floatFromInt(i), 0 };
        row.* = v;
        id.* = i;
    }
    try w.batchInsert(ids, rows);
    Compared.chunks = 0;
    Compared.overwritten = false;
    ati.test_before_compare_chunk = &Compared.overwrite;
    defer ati.test_before_compare_chunk = null;
    const found = try w.search(.fromSlice(&.{ 0, 0 }), 5, testing.allocator);
    defer testing.allocator.free(found);
    try testing.expect(Compared.overwritten);
    try testing.expectEqual(@as(usize, 5), found.len);
    for (found, 40..) |f, id| try testing.expectEqual(@as(u64, id), f.node_id);
    std.debug.print("round 4: {d} chunks\n", .{Compared.chunks});
    try testing.expect(Compared.chunks >= 8);
}

test "round 4, I-1: a graph in use answers with the overwritten vectors' new places" {
    const g = try Grouped.init(.l2, 8, 4200, 300, null);
    defer g.deinit();
    var w = try Wrapper.init(testing.allocator, 8, .l2);
    defer w.deinit();
    try w.batchInsert(g.ids, g.rows);
    w.checkGraph();
    var prng = std.Random.DefaultPrng.init(9);
    for (0..200) |i| {
        for (g.flat[i * 8 ..][0..8]) |*x| x.* = prng.random().float(f32);
        try w.insert(g.ids[i], .fromSlice(g.rows[i]));
    }
    try testing.expectEqual(@as(usize, 200), w.retired());
    try testing.expect(w.graphInUse());
    const recall = try g.recall(&w, 0, 80);
    std.debug.print("round 4, I-1: recall@10 {d}% by the graph with 200 overwritten\n", .{recall});
    try testing.expect(recall >= graph_check.min_recall_percent);
}

test "round 4: a graph search ends on a cancel while it compares the vectors the graph lacks" {
    const rb = geode.read_budget;
    const g = try Grouped.init(.l2, 8, 4200, 100, null);
    defer g.deinit();
    var w = try Wrapper.init(testing.allocator, 8, .l2);
    defer w.deinit();
    try w.batchInsert(g.ids[0..4200], g.rows[0..4200]);
    w.checkGraph();
    for (g.ids[4200..], g.rows[4200..]) |id, row| try w.insert(id, .fromSlice(row));
    try testing.expect(w.graphInUse());
    const flag: std.atomic.Value(bool) = .init(true);
    var scope: rb.Scope = .{ .budget_bytes = 1 << 30, .cancel = &flag };
    rb.beginScope(&scope);
    defer rb.endScope(&scope);
    try testing.expectError(error.ReadQueryCancelled, w.search(.fromSlice(g.rows[0]), 10, testing.allocator));
}

test "round 4: overwrites that were announced and not made do not put the next compaction off" {
    var w = try Wrapper.init(testing.allocator, 2, .l2);
    defer w.deinit();
    try w.insert(1, .fromSlice(&.{ 0, 0 }));
    try testing.expect(w.takeCompactionDue(1_000_000));
    for (0..Wrapper.compaction_min_retired) |i| try w.insert(1, .fromSlice(&.{ @as(f32, @floatFromInt(i + 1)), 0 }));
    try testing.expect(w.takeCompactionDue(0));
}
