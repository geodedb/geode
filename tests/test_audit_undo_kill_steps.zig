// CANARY: REQ=REQ-AUDIT-NODE-WITHOUT-ID; FEATURE="StorageIntegrity"; ASPECT=KillAtEveryEngineWrite; STATUS=TESTED; TEST=tests/test_audit_undo_kill_steps.zig; OWNER=storage; UPDATED=2026-12-23
//
// A node was created with its labels in one engine commit and got its id in
// the next. A kill between the two (while the start undid a DELETE, or in a
// CREATE of several nodes) left a labelled record that names no node: every
// later start kept it, and an ordered read of the label failed with
// `58000 NodeNotFound` while a count passed.
//
// Here the data directory is copied before every engine write
// (`engine_write_hook`): what a kill at that step leaves, since every commit
// before it is on disk. Each copy is started, and must hold exactly the
// committed graph and no record without an id. Then the undo is killed again
// and again, at a later step each time. With and without TDE.

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const fx = @import("sonny738_r12_grpc_fixture.zig");
const undo = @import("audit_txn_undo_fixture.zig");
const geode_exe = @import("geode_test_bin").geode_exe;

const graph_store = geode.graph_store;
const gsa = geode.graph_storage_adapter;
const durable = geode.txn_durable_undo;
const txn_undo_log = geode.txn_undo_log;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn copyTree(from: []const u8, to: []const u8) !void {
    const a = testing.allocator;
    try std.Io.Dir.cwd().createDirPath(io(), to);
    var src = try std.Io.Dir.cwd().openDir(io(), from, .{ .iterate = true });
    defer src.close(io());
    var dst = try std.Io.Dir.cwd().openDir(io(), to, .{});
    defer dst.close(io());
    var walker = try src.walk(a);
    defer walker.deinit();
    while (try walker.next(io())) |e| switch (e.kind) {
        .directory => try dst.createDirPath(io(), e.path),
        .file => try src.copyFile(e.path, dst, e.path, io(), .{}),
        else => {},
    };
}

/// Copies the data directory before each engine write while armed.
const Kills = struct {
    var data_dir: []const u8 = "";
    var out: []const u8 = "";
    /// The step to copy at, or null for every step.
    var only: ?usize = null;
    var step: usize = 0;
    var failed: ?anyerror = null;

    fn arm(dir: []const u8, to: []const u8, at: ?usize) void {
        data_dir = dir;
        out = to;
        only = at;
        step = 0;
        failed = null;
        gsa.engine_write_hook = hook;
    }

    fn disarm() !usize {
        gsa.engine_write_hook = null;
        if (failed) |err| return err;
        return step;
    }

    fn hook() void {
        defer step += 1;
        if (only) |n| if (n != step) return;
        var buf: [512]u8 = undefined;
        const to = std.fmt.bufPrint(&buf, "{s}/{d}", .{ out, step }) catch unreachable;
        copyTree(data_dir, to) catch |err| {
            failed = err;
        };
    }
};

const Bench = struct {
    f: fx.Fixture,
    log: *durable.Log,
    data_dir: []const u8,
    work: []const u8,
    names: usize = 0,
    /// Whether the next clean stop must save, or must not, the id map and the
    /// property index of the graph `default`.
    saves_index: ?bool = null,

    fn init(self: *Bench) !void {
        try self.f.init();
        errdefer self.f.deinit();
        const adapter = graph_store.getGlobalAdapter().?;
        self.data_dir = try testing.allocator.dupe(u8, adapter.data_dir);
        self.work = try std.fmt.allocPrint(testing.allocator, "{s}-kills", .{self.data_dir});
        self.names = 0;
        self.saves_index = null;
        try std.Io.Dir.cwd().createDirPath(io(), self.work);
        self.log = try durable.Log.open(testing.allocator, self.data_dir, adapter.config.encryption_key);
        durable.install(self.log);
    }

    fn deinit(self: *Bench) void {
        _ = durable.uninstall();
        self.log.close();
        self.f.deinit();
        std.Io.Dir.cwd().deleteTree(io(), self.work) catch {};
        testing.allocator.free(self.work);
        testing.allocator.free(self.data_dir);
    }

    fn path(self: *Bench, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.f.ga(), "{s}/" ++ fmt, .{self.work} ++ args);
    }

    /// Start on a copy of `image` (or on the data directory itself, stopped
    /// cleanly), as `geode serve` does. `kill`: copy the
    /// directory before the undo's engine writes (`Kills`) to the path given.
    fn start(self: *Bench, image: []const u8, kill: ?struct { to: []const u8, at: ?usize }) !usize {
        const f = &self.f;
        const in_place = std.mem.eql(u8, image, self.data_dir);
        if (in_place) f.st.saveToFile() catch {};
        const uuid = std.fmt.bytesToHex((try graph_store.getGlobalAdapter().?.lookupManagedGraph("default")).uuid, .lower);
        _ = durable.uninstall();
        self.log.close();
        var it = f.sessions.sessions.valueIterator();
        while (it.next()) |e| e.*.state.endTransaction();
        txn_undo_log.getGlobalUndoLog(testing.allocator).clear();
        txn_undo_log.getGlobalUndoLog(testing.allocator).clearSavepoints();
        geode.execution.cleanupCatalogInstance();
        geode.index_manager.cleanupGlobalIndexManager();
        graph_store.deinitGlobalStore();
        var wrong = false;
        if (in_place) if (self.saves_index) |want| inline for ([_][]const u8{ "{s}/{s}/idmap.snapshot", "{s}/{s}/prop_exact.idx", "{s}/{s}/prop_rev.idx" }) |name| {
            const file = try std.fmt.allocPrint(f.ga(), name, .{ self.data_dir, uuid });
            const saved = if (std.Io.Dir.cwd().access(io(), file, .{})) |_| true else |_| false;
            if (saved != want) {
                std.debug.print("{s} after a clean stop: saved {}\n", .{ file, saved });
                wrong = true;
            }
        };
        self.saves_index = null;
        if (!in_place) {
            try std.Io.Dir.cwd().deleteTree(io(), self.data_dir);
            try copyTree(image, self.data_dir);
        }
        f.st = graph_store.getGlobalStore(testing.allocator);
        _ = txn_undo_log.getGlobalUndoLog(testing.allocator);
        _ = try geode.index_manager.ensureGlobalIndexManager(testing.allocator);
        self.log = try durable.Log.open(testing.allocator, self.data_dir, graph_store.getGlobalAdapter().?.config.encryption_key);
        defer durable.install(self.log);
        if (kill) |k| Kills.arm(self.data_dir, k.to, k.at);
        const report = durable.recoverAtStartup(self.log, f.st);
        const steps = if (kill != null) try Kills.disarm() else 0;
        try testing.expectEqual(@as(usize, 0), (try report).failed_entries);
        return if (wrong) error.WrongSidecar else steps;
    }

    /// A record as versions before 2026-12-23 could leave it: no id.
    fn addStray(labels: []const []const u8, property: bool) !u64 {
        const adapter = graph_store.getGlobalAdapter().?;
        const slot = try adapter.createNode("default", labels);
        if (property) try adapter.setNodeProperty("default", slot, "a", .{ .Int = 10 });
        return slot;
    }

    fn expectUnnamed(want: []const u64) !void {
        const found = try graph_store.getGlobalAdapter().?.unnamedNodes("default", testing.allocator);
        defer {
            for (found) |f| f.deinit(testing.allocator);
            testing.allocator.free(found);
        }
        var got: std.ArrayList(u64) = .empty;
        defer got.deinit(testing.allocator);
        for (found) |f| try got.append(testing.allocator, f.slot);
        const sorted = try testing.allocator.dupe(u64, want);
        defer testing.allocator.free(sorted);
        std.mem.sort(u64, sorted, {}, std.sort.asc(u64));
        try testing.expectEqualSlices(u64, sorted, got.items);
    }

    const reads = [_][]const u8{
        "MATCH (n) RETURN n.i, n.a, n.b ORDER BY n.i",
        "MATCH (n:P) RETURN n.i ORDER BY n.i",
        "MATCH (n:P) RETURN n.i, n.a ORDER BY n.a, n.i LIMIT 5",
        "MATCH (n:Q) RETURN n.i ORDER BY n.i",
        "MATCH (n:P {i: 2}) RETURN n.a, n.b",
        "MATCH (n:P {a: 10}) RETURN n.i",
        "MATCH (n:P) WHERE n.a = 10 RETURN count(n)",
        "MATCH (n:P) RETURN n.a ORDER BY n.a DESC LIMIT 9",
        "MATCH (n:P) RETURN DISTINCT n.b",
        "MATCH (x:P)-[:R]->(y)-[:R]->(z) RETURN x.i, y.i, z.i ORDER BY x.i, y.i, z.i",
        "MATCH (x:P)-[r]-(y) RETURN count(y)",
        "MATCH (n) RETURN count(n)",
        "MATCH (n:P) RETURN count(n), sum(n.i)",
        "MATCH (x)-[r:R]->(y) RETURN x.i, y.i, r.w ORDER BY x.i, y.i",
        "MATCH (y)<-[r:R]-(x) RETURN y.i, x.i, r.w ORDER BY y.i, x.i",
        "MATCH (x:P)-[r]->() RETURN count(r)",
    };

    fn dump(self: *Bench) ![]const u8 {
        self.names += 1;
        const s = try self.f.session(try std.fmt.allocPrint(self.f.ga(), "dump{d}", .{self.names}));
        var all: std.ArrayList(u8) = .empty;
        for (reads) |q| try all.print(self.f.ga(), "{s}: {s}\n", .{ q, try undo.rows(self.f.ga(), s, q) });
        return all.items;
    }

    /// No live record of the graph lacks an id, and no two have the same.
    fn expectNoStray(self: *Bench) !void {
        const adapter = graph_store.getGlobalAdapter().?;
        const entries = try adapter.scanNodeRecords("default", testing.allocator);
        defer testing.allocator.free(entries);
        var ids: std.StringHashMapUnmanaged(void) = .empty;
        for (entries) |e| {
            const v = try adapter.getNodeProperty("default", e.slot_id, graph_store.INTERNAL_NODE_ID_PROPERTY_KEY, testing.allocator) orelse {
                std.debug.print("the record in slot {d} has no id\n", .{e.slot_id});
                return error.NodeWithoutId;
            };
            defer gsa.freeOwnedStorageProperty(testing.allocator, v);
            if ((try ids.getOrPut(self.f.ga(), try self.f.ga().dupe(u8, v.string))).found_existing) {
                std.debug.print("the node in slot {d} is stored twice\n", .{e.slot_id});
                return error.NodeStoredTwice;
            }
        }
    }

    fn expectGraph(self: *Bench, want: []const []const u8) !void {
        try self.expectNoStray();
        const got = try self.dump();
        for (want) |w| if (std.mem.eql(u8, w, got)) return;
        std.debug.print("got:\n{s}\nwant:\n{s}\n", .{ got, want[0] });
        return error.WrongGraph;
    }

    fn seed(self: *Bench) !void {
        const s = try self.f.session("seed");
        const ga = self.f.ga();
        try fx.expectRuns(ga, s, "FOR i IN range(1, 7) CREATE (:P {i: i, a: i * 10, b: 'x'})");
        try fx.expectRuns(ga, s, "MATCH (n:P) WHERE n.i <= 2 SET n:Q");
        try fx.expectRuns(ga, s, "MERGE (n:P {i: 7})"); // builds the key index
        try fx.expectRuns(ga, s, "MATCH (x:P {i: 1}), (y:P {i: 2}) CREATE (x)-[:R {w: 1}]->(y)");
        try fx.expectRuns(ga, s, "MATCH (x:P {i: 2}), (y:P {i: 3}) CREATE (x)-[:R {w: 2}]->(y)");
        try fx.expectRuns(ga, s, "MATCH (x:P {i: 3}), (y:P {i: 1}) CREATE (x)-[:R {w: 3}]->(y)");
    }

    /// Every kind of change, in a transaction left open.
    fn openTransaction(self: *Bench) !void {
        const ga = self.f.ga();
        const t = try self.f.session("open");
        try fx.begin(ga, t);
        for ([_][]const u8{
            "MATCH (n:P {i: 1}) SET n.a = 0, n.c = 5",
            "MATCH (n:P {i: 1}) REMOVE n.b",
            "MATCH (n:P {i: 4}) SET n:Q",
            "MATCH (n:P {i: 1}) REMOVE n:Q",
            "MATCH (:P {i: 1})-[r:R]->() SET r.w = 9, r.z = 1",
            "CREATE (:P {i: 50, a: 1}), (:P {i: 51, a: 1}), (:P {i: 52, a: 1})",
            "MATCH (x:P {i: 50}), (y:P {i: 3}) CREATE (x)-[:R {w: 7}]->(y)",
            "MATCH (n:P {i: 2}) DETACH DELETE n",
            "MATCH (:P {i: 3})-[r:R]->() DELETE r",
            "MATCH (n:P {i: 3}) DETACH DELETE n",
            "MATCH (n:P {i: 5}) DELETE n",
        }) |q| try fx.expectRuns(ga, t, q);
    }
};

fn killTheUndo(tde: bool) !void {
    if (tde) _ = setenv("GEODE_TDE_KEY", "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff", 1); // gitleaks:allow (test key)
    defer if (tde) {
        _ = unsetenv("GEODE_TDE_KEY");
    };
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.seed();
    const want = try b.dump();
    try b.openTransaction();
    const crash = try b.path("crash", .{});
    try copyTree(b.data_dir, crash);

    // Killed once, at every step.
    const every = try b.path("every", .{});
    const steps = try b.start(crash, .{ .to = every, .at = null });
    try b.expectGraph(&.{want});
    try testing.expect(steps > 20);
    var wrong: usize = 0;
    for (0..steps) |n| {
        _ = try b.start(try b.path("every/{d}", .{n}), null);
        b.expectGraph(&.{want}) catch |err| {
            wrong += 1;
            std.debug.print("killed before engine write {d} of {d} of the undo: {s}\n", .{ n, steps, @errorName(err) });
        };
    }
    try testing.expectEqual(@as(usize, 0), wrong);

    // Killed in every start, at another step each time.
    var image = crash;
    for ([_]usize{ 1, 5, 2, 9, 14, 3, 20, 11 }, 0..) |at, nth| {
        const to = try b.path("again{d}", .{nth});
        const n = try b.start(image, .{ .to = to, .at = at });
        if (n <= at) break;
        image = try b.path("again{d}/{d}", .{ nth, at });
    }
    _ = try b.start(image, null);
    try b.expectGraph(&.{want});
}

test "AUDIT: a start killed before any engine write of its undo loses nothing and leaves no node without an id" {
    try killTheUndo(false);
}

test "AUDIT: the same with TDE" {
    try killTheUndo(true);
}

test "AUDIT: a CREATE killed before any of its engine writes leaves no node without an id" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.seed();
    const ga = b.f.ga();
    for ([_][]const u8{
        "CREATE (:P {i: 60, a: 1})",
        "CREATE (:P), (:P), (:P), (:P), (:P), (:P), (:P), (:P), (:P), (:P)",
        "CREATE (:P {i: 61})-[:R {w: 4}]->(:Q {i: 62})",
        "MERGE (n:P {i: 63}) SET n.a = 2",
        "FOR i IN range(70, 73) CREATE (:P {i: i})",
    }, 0..) |q, nth| for ([_]bool{ false, true }) |in_txn| {
        const before = try b.dump();
        const base = try b.path("base{d}-{}", .{ nth, in_txn });
        // A clean copy to go back to: the directory of a started store.
        try copyTree(b.data_dir, base);
        const s = try b.f.session(try std.fmt.allocPrint(ga, "create{d}{}", .{ nth, in_txn }));
        if (in_txn) try fx.begin(ga, s);
        const to = try b.path("create{d}-{}", .{ nth, in_txn });
        Kills.arm(b.data_dir, to, null);
        const ran = fx.expectRuns(ga, s, q);
        const steps = try Kills.disarm();
        try ran;
        if (in_txn) try testing.expect(try fx.commit(ga, s));
        const after = try b.dump();
        var wrong: usize = 0;
        for (0..steps) |n| {
            _ = try b.start(try std.fmt.allocPrint(ga, "{s}/{d}", .{ to, n }), null);
            b.expectGraph(&.{ before, after }) catch |err| {
                wrong += 1;
                std.debug.print("{s} (in a transaction: {}), killed before engine write {d} of {d}: {s}\n", .{ q, in_txn, n, steps, @errorName(err) });
            };
        }
        try testing.expectEqual(@as(usize, 0), wrong);
        _ = try b.start(base, null);
    };
}

/// `geode storage verify --check graph_store` of `dir`: its exit code and
/// standard output.
fn verify(a: std.mem.Allocator, dir: []const u8) !struct { u8, []const u8 } {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    inline for (.{ "PATH", "LD_LIBRARY_PATH" }) |name| {
        if (std.c.getenv(name)) |v| try env.put(name, std.mem.span(v));
    }
    try env.put("HOME", dir);
    const r = try std.process.run(a, threaded.io(), .{
        .argv = &.{ geode_exe, "storage", "verify", "--data-dir", dir, "--check", "graph_store" },
        .environ_map = &env,
        .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromSeconds(180), .clock = .awake } },
    });
    return .{ if (r.term == .exited) r.term.exited else 255, r.stdout };
}

test "AUDIT: every read skips a record without an id, which is kept and named at every start" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.seed();
    const want = try b.dump();
    const clean = try b.path("clean", .{});
    try copyTree(b.data_dir, clean);
    const adapter = graph_store.getGlobalAdapter().?;
    const bare = try Bench.addStray(&.{"P"}, false);
    const with_property = try Bench.addStray(&.{ "P", "Q" }, true);
    const unlabeled = try Bench.addStray(&.{}, false);
    // One a relationship leads to, as a damaged store can hold.
    const linked = try Bench.addStray(&.{"P"}, false);
    const records = try adapter.scanAllNodes("default", b.f.ga());
    _ = try adapter.createEdgeWithPublicId("default", records[0].slot_id, linked, "R", 99);
    const strays = [_]u64{ bare, with_property, unlabeled, linked };
    const image = try b.path("strays", .{});
    try copyTree(b.data_dir, image);

    // The first start rebuilds from the records; after its checkpoint the
    // next ones take the snapshots.
    var from = image;
    for (0..3) |n| {
        _ = try b.start(from, null);
        const got = try b.dump();
        try testing.expectEqualStrings(want, got);
        try Bench.expectUnnamed(&strays);
        try b.f.st.saveToFile();
        from = try b.path("next{d}", .{n});
        try copyTree(b.data_dir, from);
    }

    const code, const out = try verify(b.f.ga(), from);
    errdefer std.debug.print("{d}: {s}\n", .{ code, out });
    try testing.expectEqual(@as(u8, 1), code);
    try testing.expect(std.mem.indexOf(u8, out, "NodesWithoutId") != null);
    for (strays) |slot| try testing.expect(std.mem.indexOf(u8, out, try std.fmt.allocPrint(b.f.ga(), "\"slot\":{d},", .{slot})) != null);
    const clean_code, const clean_out = try verify(b.f.ga(), clean);
    errdefer std.debug.print("{d}: {s}\n", .{ clean_code, clean_out });
    try testing.expectEqual(@as(u8, 0), clean_code);
}

test "AUDIT: the undo deletes only what an undo cut short is proven to have left" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.seed();
    const want = try b.dump();
    // Node 5, whose DELETE the start undoes, has label P alone.
    _ = try Bench.addStray(&.{"P"}, false);
    _ = try Bench.addStray(&.{"P"}, false);
    const with_property = try Bench.addStray(&.{"P"}, true);
    const other_labels = try Bench.addStray(&.{ "P", "Z" }, false);
    const no_labels = try Bench.addStray(&.{}, false);
    const kept = [_]u64{ with_property, other_labels, no_labels };
    const t = try b.f.session("open");
    try fx.begin(b.f.ga(), t);
    try fx.expectRuns(b.f.ga(), t, "MATCH (n:P {i: 5}) DELETE n");
    const crash = try b.path("crash", .{});
    try copyTree(b.data_dir, crash);
    _ = try b.start(crash, null);
    try Bench.expectUnnamed(&kept);
    try testing.expectEqualStrings(want, try b.dump());
    // And with nothing to undo, none.
    const after = try b.path("after", .{});
    try copyTree(b.data_dir, after);
    _ = try b.start(after, null);
    try testing.expectEqualStrings(want, try b.dump()); // builds the graph
    try Bench.expectUnnamed(&kept);
}

/// After a restart the store is `want`; a DELETE then deletes for good.
fn expectWholeAndDeletable(b: *Bench, want: []const u8, name: []const u8) !void {
    try b.expectGraph(&.{want});
    const s = try b.f.session(name);
    for (1..8) |i| try fx.expectRuns(b.f.ga(), s, try std.fmt.allocPrint(b.f.ga(), "MERGE (n:P {{i: {d}}})", .{i}));
    try b.expectGraph(&.{want}); // found by key, none created
    try fx.expectRuns(b.f.ga(), s, "MATCH (n:P) DETACH DELETE n");
    for (0..2) |_| {
        _ = try b.start(b.data_dir, null);
        try b.expectNoStray();
        const left = try undo.rows(b.f.ga(), try b.f.session(try std.fmt.allocPrint(b.f.ga(), "{s}-{d}", .{ name, b.names })), "MATCH (n) RETURN count(n)");
        b.names += 1;
        try testing.expectEqualStrings("0", std.mem.trim(u8, left, " |;\n"));
    }
}

const changes = [_][]const u8{
    "MATCH (n:P) DETACH DELETE n",
    "MATCH (n:P) DETACH DELETE n; FOR i IN range(80, 99) CREATE (:P {i: i, a: 3})",
    "MATCH (n:P) SET n.a = 0, n.z = 1",
    "MATCH (n:P) REMOVE n.b",
    "MATCH (n:P) SET n:Z",
    "MATCH (x:P)-[r:R]->(y) DELETE r",
};

// The engine takes a transaction whose commit failed back itself. Undoing the
// same changes there again stored a deleted node a second time: the count was
// too high, and after a DELETE one of the two came back.
test "AUDIT: a statement whose engine commit fails is undone once, whichever commit it is" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.seed();
    const want = try b.dump();
    const clean = try b.path("clean", .{});
    try copyTree(b.data_dir, clean);
    b.saves_index = true;
    _ = try b.start(b.data_dir, null);
    defer gsa.auto_shard_commit_fault_countdown.store(0, .monotonic);
    var wrong: usize = 0;
    for (changes, 0..) |q, c| {
        if (std.mem.indexOfScalar(u8, q, ';') != null) continue; // one statement
        var nth: u32 = 1;
        while (true) : (nth += 1) {
            _ = try b.start(clean, null);
            const s = try b.f.session(try std.fmt.allocPrint(b.f.ga(), "commit{d}-{d}", .{ c, nth }));
            gsa.auto_shard_commit_fault_countdown.store(nth, .monotonic);
            const code = try fx.outcome(b.f.ga(), s, q);
            if (gsa.auto_shard_commit_fault_countdown.swap(0, .monotonic) != 0) {
                try testing.expectEqual(null, code);
                break;
            }
            try testing.expectEqualStrings("40000", code orelse return error.CommitFaultNotReported);
            for ([_][]const u8{ "MATCH (n) RETURN count(n)", "CREATE (:P {i: 70})" }) |refused| {
                const e = try fx.expectRefused(b.f.ga(), s, refused, "58000");
                try testing.expect(std.mem.indexOf(u8, e.message, "restart the server") != null);
            }
            // The other graphs go on.
            try fx.expectRuns(b.f.ga(), s, "USE GRAPH g1; CREATE (:Other {i: 1}); MATCH (n:Other) RETURN count(n)");
            b.saves_index = false;
            const killed = try b.path("killed{d}-{d}", .{ c, nth });
            try copyTree(b.data_dir, killed);
            for ([_][]const u8{ b.data_dir, killed }, [_][]const u8{ "stopped", "killed" }) |from, how| {
                _ = try b.start(from, null);
                const other = try b.f.session(try std.fmt.allocPrint(b.f.ga(), "other-{s}{d}-{d}", .{ how, c, nth }));
                try fx.expectRuns(b.f.ga(), other, "USE GRAPH g1");
                try testing.expectEqualStrings("1", try undo.rows(b.f.ga(), other, "MATCH (n:Other) RETURN n.i"));
                expectWholeAndDeletable(&b, want, try std.fmt.allocPrint(b.f.ga(), "{s}{d}-{d}", .{ how, c, nth })) catch |err| {
                    wrong += 1;
                    std.debug.print("{s}: commit {d} failed, then the server was {s}: {s}\n", .{ q, nth, how, @errorName(err) });
                };
            }
        }
        try testing.expect(nth > 1);
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "AUDIT: the ROLLBACK after a failed engine commit undoes each change once" {
    var b: Bench = undefined;
    try b.init();
    defer b.deinit();
    try b.seed();
    const want = try b.dump();
    const clean = try b.path("clean", .{});
    try copyTree(b.data_dir, clean);
    defer gsa.session_commit_fault_injections.store(0, .monotonic);
    var wrong: usize = 0;
    for (changes, 0..) |q, c| {
        _ = try b.start(clean, null);
        const ga = b.f.ga();
        const s = try b.f.session(try std.fmt.allocPrint(ga, "txn{d}", .{c}));
        try fx.begin(ga, s);
        // Committed in the engine by an earlier request.
        try fx.expectRuns(ga, s, "CREATE (:P {i: 50, a: 1})");
        try fx.expectRuns(ga, s, "MATCH (n:P {i: 2}) SET n.a = 7");
        gsa.session_commit_fault_injections.store(1, .monotonic);
        // The CREATE opens the program's engine transaction; the changes on
        // its shard join it, the others commit.
        try testing.expect(try fx.outcome(ga, s, try std.fmt.allocPrint(ga, "CREATE (:P {{i: 60, a: 1}}); {s}", .{q})) != null);
        try testing.expectEqual(@as(u32, 0), gsa.session_commit_fault_injections.load(.monotonic));
        _ = fx.rollback(ga, s) catch false;
        const killed = try b.path("killed{d}", .{c});
        try copyTree(b.data_dir, killed);
        for ([_][]const u8{ b.data_dir, killed }, [_][]const u8{ "stopped", "killed" }) |from, how| {
            _ = try b.start(from, null);
            expectWholeAndDeletable(&b, want, try std.fmt.allocPrint(b.f.ga(), "{s}{d}", .{ how, c })) catch |err| {
                wrong += 1;
                std.debug.print("{s}: its commit failed in a transaction, then the server was {s}: {s}\n", .{ q, how, @errorName(err) });
            };
        }
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}
