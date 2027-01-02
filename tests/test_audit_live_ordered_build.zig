// A value-ordered index whose build or refresh failed is not served.
//
// The build empties every ordered tree of a shard, reads the nodes and stops
// at the first that cannot be read. The engine kept calling the partial trees
// fresh, so `ORDER BY n.k LIMIT n` answered NULL for each node they lacked:
// when the failing shard was the last one (the pair is then registered on
// all), and on any shard for an index that was complete before another key's
// build failed there. A full checkpoint that failed in its own rebuild did
// the same.
//
// None of that needs a damaged store: a build that runs out of memory fails
// the same way. And with a sound index, a node created while the query ran
// was counted and not indexed: one more NULL row.
//
// Real on-disk engine, a really damaged page, an allocator that refuses; no
// mocks.
//
// CANARY: REQ=REQ-AUDIT-LIVE-ORDERED-BUILD-FAILED; FEATURE="OrderedIndex"; ASPECT=FailedBuildNotServed; STATUS=TESTED; TEST=tests/test_audit_live_ordered_build.zig; OWNER=storage; UPDATED=2026-12-23

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const gs = @import("graph_storage");
/// `sweep`: refuse memory to every kind of write (minutes), not to one.
const options = @import("ordered_build_options");
const StorageAdapter = geode.graph_storage_adapter.StorageAdapter;
const execution = geode.execution;
const graph_store = geode.graph_store;
const index_manager = geode.index_manager;

const graph = "g";
const mark = "ordered_index.whole";
const page_size = 4096;
const nodes = 640;

fn open(path: []const u8) !*StorageAdapter {
    return StorageAdapter.init(testing.allocator, path, .{ .page_size = page_size, .buffer_pool_pages = 256, .sync_mode = .deferred });
}

/// What the ORDER BY fast path asks before it serves from the index.
fn served(adapter: *StorageAdapter, key: []const u8) bool {
    return adapter.isOrderedIndexRegistered(graph, "T", key) and
        adapter.isOrderedIndexEligible(graph, "T", key) and
        adapter.isOrderedIndexFresh(graph, "T", key);
}

/// Flips bytes in every written page of the shard's property file.
fn damageProps(shard_dir: []const u8) !void {
    const io = testing.io;
    const path = try std.fs.path.join(testing.allocator, &.{ shard_dir, "props.store" });
    defer testing.allocator.free(path);
    var f = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write });
    defer f.close(io);
    const pages = (try f.stat(io)).size / page_size;
    var hit: usize = 0;
    for (0..pages) |page| {
        var bytes: [page_size]u8 = undefined;
        if (try f.readPositionalAll(io, &bytes, page * page_size) != page_size) break;
        if (std.mem.allEqual(u8, &bytes, 0)) continue;
        for (bytes[64..80]) |*b| b.* ^= 0xff;
        try f.writePositionalAll(io, bytes[64..80], page * page_size + 64);
        hit += 1;
    }
    if (hit == 0) return error.NothingToDamage;
}

const Store = struct {
    tmp: testing.TmpDir,
    path: []u8,
    adapter: *StorageAdapter,

    /// A store of `nodes` nodes with the properties `k` and `j`, `k` indexed
    /// when asked, closed, shard `bad` damaged, and opened again.
    fn damaged(index_k: bool, bad: usize) !Store {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
        errdefer testing.allocator.free(path);
        const shard_dir = blk: {
            const adapter = try open(path);
            defer adapter.deinit();
            for (0..nodes) |i| {
                const id = try adapter.createNode(graph, &.{"T"});
                try adapter.setNodeProperty(graph, id, "k", .{ .Int = @intCast(i) });
                try adapter.setNodeProperty(graph, id, "j", .{ .Int = @intCast(i) });
            }
            if (index_k) try adapter.createOrderedIndex(graph, "T", "k");
            try adapter.checkpointGraph(graph);
            const mg = try adapter.lookupManagedGraph(graph);
            break :blk try testing.allocator.dupe(u8, mg.engine.shards[bad].graph_dir.path);
        };
        defer testing.allocator.free(shard_dir);
        try damageProps(shard_dir);
        return .{ .tmp = tmp, .path = path, .adapter = try open(path) };
    }

    /// The same store, not damaged.
    fn whole() !Store {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
        errdefer testing.allocator.free(path);
        const adapter = try open(path);
        errdefer adapter.deinit();
        for (0..nodes) |i| {
            const id = try adapter.createNode(graph, &.{"T"});
            try adapter.setNodeProperty(graph, id, "k", .{ .Int = @intCast(i) });
        }
        try adapter.createOrderedIndex(graph, "T", "k");
        try adapter.checkpointGraph(graph);
        return .{ .tmp = tmp, .path = path, .adapter = adapter };
    }

    fn deinit(self: *Store) void {
        self.adapter.deinit();
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }
};

test "an ordered index whose build failed on the last shard is not served" {
    var s = try Store.damaged(false, 15);
    defer s.deinit();
    try testing.expectError(error.ChecksumMismatch, s.adapter.createOrderedIndex(graph, "T", "k"));
    try testing.expect(!served(s.adapter, "k"));
    // Nothing of it is left on the shard, so checkpoints do not fail for it.
    const mg = try s.adapter.lookupManagedGraph(graph);
    try testing.expectEqual(@as(usize, 0), mg.engine.shards[15].ordered_property_index.count());
}

test "a failed build of one ordered index does not leave another one served with rows missing" {
    var s = try Store.damaged(true, 7);
    defer s.deinit();
    _ = try s.adapter.getOrCreateGraph(graph);
    try testing.expect(served(s.adapter, "k")); // loaded whole from its file
    try testing.expectError(error.ChecksumMismatch, s.adapter.createOrderedIndex(graph, "T", "j"));
    const column = s.adapter.orderedIndexColumn(graph, "T", "k").?;
    try testing.expect(column.entries < nodes);
    try testing.expect(!served(s.adapter, "k"));
    try testing.expect(!served(s.adapter, "j"));
}

test "an ordered index is not served after a full checkpoint failed to refresh it" {
    var s = try Store.damaged(true, 7);
    defer s.deinit();
    const mg = try s.adapter.getOrCreateGraph(graph);
    try testing.expect(served(s.adapter, "k"));
    for (mg.engine.shards) |shard| shard.ordered_index_dirty = true; // a full checkpoint has work to do
    if (s.adapter.checkpointGraph(graph)) |_| return error.CheckpointDidNotFail else |_| {}
    try testing.expect(s.adapter.orderedIndexColumn(graph, "T", "k").?.entries < nodes);
    try testing.expect(!served(s.adapter, "k"));
}

test "a sound ordered index is still served after a build, a checkpoint and a restart" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer testing.allocator.free(path);
    {
        const adapter = try open(path);
        defer adapter.deinit();
        for (0..nodes) |i| {
            const id = try adapter.createNode(graph, &.{"T"});
            try adapter.setNodeProperty(graph, id, "k", .{ .Int = @intCast(i) });
        }
        try adapter.createOrderedIndex(graph, "T", "k");
        try testing.expect(served(adapter, "k"));
        try adapter.checkpointGraph(graph);
        try testing.expect(served(adapter, "k"));
    }
    const adapter = try open(path);
    defer adapter.deinit();
    _ = try adapter.getOrCreateGraph(graph);
    try testing.expect(served(adapter, "k"));
    try testing.expectEqual(@as(usize, nodes), adapter.orderedIndexColumn(graph, "T", "k").?.entries);
}

/// Refuses every allocation once `left` more were granted, while armed.
const Refusing = struct {
    var armed: std.atomic.Value(bool) = .init(false);
    var left: std.atomic.Value(i64) = .init(0);
    var refused: std.atomic.Value(u64) = .init(0);
    /// Refuse only the first of them.
    var once: bool = false;
    var backing: std.mem.Allocator = testing.allocator;

    const allocator: std.mem.Allocator = .{ .ptr = undefined, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };

    fn arm(after: i64) void {
        refused.store(0, .seq_cst);
        left.store(after, .seq_cst);
        armed.store(true, .seq_cst);
    }
    fn disarm() bool {
        armed.store(false, .seq_cst);
        return refused.load(.seq_cst) != 0;
    }
    fn refuse() bool {
        if (!armed.load(.seq_cst)) return false;
        const granted = left.fetchSub(1, .seq_cst);
        if (granted > 0 or (once and granted < 0)) return false;
        _ = refused.fetchAdd(1, .seq_cst);
        return true;
    }
    fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        if (refuse()) return null;
        return backing.rawAlloc(len, alignment, ra);
    }
    fn resize(_: *anyopaque, m: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        return backing.rawResize(m, alignment, new_len, ra);
    }
    fn remap(_: *anyopaque, m: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return backing.rawRemap(m, alignment, new_len, ra);
    }
    fn free(_: *anyopaque, m: []u8, alignment: std.mem.Alignment, ra: usize) void {
        backing.rawFree(m, alignment, ra);
    }
};

/// The real parser, planner and executor over a store whose memory can be
/// refused; the queries' own memory cannot. Leaks are not checked here: a
/// refused statement may keep memory until the store is closed.
const Session = struct {
    tmp: testing.TmpDir,
    path: []u8,
    ctx: execution.ExecutionContext,
    arena: std.heap.ArenaAllocator,

    fn init() !Session {
        closeStore();
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
        errdefer testing.allocator.free(path);
        graph_store.setDataDirOverride(testing.allocator, path);
        return .{ .tmp = tmp, .path = path, .ctx = try openStore(path), .arena = .init(testing.allocator) };
    }

    fn openStore(path: []const u8) !execution.ExecutionContext {
        // The catalog may open the store: the allocator is set before it.
        Refusing.backing = std.heap.smp_allocator;
        graph_store.setTestGlobalStoreAllocator(Refusing.allocator);
        _ = try graph_store.initGlobalAdapter(Refusing.allocator, path);
        // Made here as in a server: a test build makes it with the allocator of
        // the statement that first asks for it, which is an arena.
        _ = geode.txn_undo_log.getGlobalUndoLog(Refusing.allocator);
        const catalog = try execution.ensureCatalogInstance(testing.allocator);
        _ = try graph_store.initGlobalStore(testing.allocator, path);
        return .{ .catalog = catalog };
    }

    /// A clean stop, or an end without any save as after SIGKILL, and a start.
    fn restart(self: *Session, how: enum { clean, killed }) !void {
        execution.cleanupCatalogInstance();
        index_manager.cleanupGlobalIndexManager();
        if (how == .clean) graph_store.deinitGlobalStore() else graph_store.deinitGlobalStoreForTestCrash();
        try self.start();
    }

    fn start(self: *Session) !void {
        self.ctx = try openStore(self.path);
        _ = try graph_store.getGlobalAdapter().?.getOrCreateGraph(G);
    }

    fn closeStore() void {
        execution.cleanupCatalogInstance();
        index_manager.cleanupGlobalIndexManager();
        graph_store.deinitGlobalStore();
    }

    fn deinit(self: *Session) void {
        closeStore();
        graph_store.setTestGlobalStoreAllocator(null);
        Refusing.backing = testing.allocator;
        self.arena.deinit();
        graph_store.setDataDirOverride(testing.allocator, null);
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    /// The rows, one value each, as text; under the graph lock, as the
    /// server runs a statement: an index build starts a checkpoint, which
    /// frees what only that lock protects.
    fn ask(self: *Session, query: []const u8) ![]const u8 {
        const adapter = graph_store.getGlobalAdapter().?;
        _ = try adapter.getOrCreateGraph(G);
        const mg = try adapter.acquireGraphWriteLock(G);
        defer adapter.releaseGraphWriteLock(mg);
        return self.askUnlocked(query);
    }

    fn askUnlocked(self: *Session, query: []const u8) ![]const u8 {
        const aa = self.arena.allocator();
        var parsed = try geode.parseGql(query, aa);
        defer parsed.deinit();
        const prev = execution.pushActiveContext(&self.ctx);
        defer execution.popActiveContext(prev);
        const r = try execution.executeStatementWithContext(aa, parsed.program.statements[0], self.ctx);
        var out: std.ArrayList(u8) = .empty;
        for (r.rows) |row| for (row) |v| switch (v) {
            .Int => |i| try out.print(aa, "{d} ", .{i}),
            .Null => try out.appendSlice(aa, "NULL "),
            else => try out.print(aa, "{s} ", .{@tagName(v)}),
        };
        return out.items;
    }
};

const G = graph_store.DEFAULT_GRAPH_NAME;
const few = 96;

fn seedSession(s: *Session) !void {
    for (0..few) |i| {
        _ = try s.ask(try std.fmt.allocPrint(s.arena.allocator(), "CREATE (:T {{k: {d}, j: {d}}})", .{ i, i }));
    }
}

test "a build that runs out of memory at any point leaves every ORDER BY right" {
    var s = try Session.init();
    defer s.deinit();
    try seedSession(&s);
    const adapter = graph_store.getGlobalAdapter().?;
    const by_k = "MATCH (n:T) RETURN n.k ORDER BY n.k DESC LIMIT 200";
    const by_j = "MATCH (n:T) RETURN n.j ORDER BY n.j DESC LIMIT 200";
    const want = try s.ask("MATCH (n:T) RETURN n.k ORDER BY n.k DESC");
    try testing.expect(std.mem.indexOf(u8, want, "NULL") == null);
    var failed: usize = 0;
    var after: i64 = 0;
    while (true) : (after += 1 + @divTrunc(after, 32)) {
        // `j` is whole and served; the build of `k` empties and refills it.
        try adapter.createOrderedIndex(G, "T", "j");
        const hits = execution.getOrderedScanFastPathHits();
        try testing.expectEqualStrings(want, try s.ask(by_j));
        try testing.expect(execution.getOrderedScanFastPathHits() > hits);
        Refusing.arm(after);
        const built = adapter.createOrderedIndex(G, "T", "k");
        const refused = Refusing.disarm();
        testing.expectEqualStrings(want, try s.ask(by_j)) catch |err| {
            std.debug.print("ORDER BY j, after a build of k refused at allocation {d}\n", .{after});
            return err;
        };
        testing.expectEqualStrings(want, try s.ask(by_k)) catch |err| {
            std.debug.print("ORDER BY k, after its build was refused at allocation {d}\n", .{after});
            return err;
        };
        if (built) |_| {
            if (!refused) break;
        } else |_| failed += 1;
    }
    try testing.expect(failed > 16); // refused in many places, not only the first
    const hits = execution.getOrderedScanFastPathHits();
    try testing.expectEqualStrings(want, try s.ask(by_k));
    try testing.expect(execution.getOrderedScanFastPathHits() > hits);
}

var hook_session: *Session = undefined;
var hook_err: ?anyerror = null;
fn createDuringScan(stage: execution.OrderedScanStage) void {
    if (stage != .sized) return;
    execution.setOrderedScanHookForTest(null);
    _ = hook_session.askUnlocked("CREATE (:T {k: 1000, j: 1000})") catch |err| {
        hook_err = err;
    };
}

/// A value changes and the trees are rebuilt: fresh again, the same size.
fn changeAndRebuildDuringScan(stage: execution.OrderedScanStage) void {
    if (stage != .scanned) return;
    execution.setOrderedScanHookForTest(null);
    _ = hook_session.askUnlocked("MATCH (n:T {k: 5}) SET n.k = 500") catch |err| {
        hook_err = err;
        return;
    };
    graph_store.getGlobalAdapter().?.createOrderedIndex(G, "T", "k") catch |err| {
        hook_err = err;
    };
}

test "a value changed while ORDER BY reads the index is in its place, also when the index was rebuilt since" {
    var s = try Session.init();
    defer s.deinit();
    try seedSession(&s);
    try graph_store.getGlobalAdapter().?.createOrderedIndex(G, "T", "k");
    const before = try s.ask("MATCH (n:T) RETURN n.k ORDER BY n.k");
    hook_session = &s;
    hook_err = null;
    execution.setOrderedScanHookForTest(changeAndRebuildDuringScan);
    defer execution.setOrderedScanHookForTest(null);
    const got = try s.askUnlocked("MATCH (n:T) RETURN n.k ORDER BY n.k LIMIT 200");
    if (hook_err) |err| return err;
    const after = try s.ask("MATCH (n:T) RETURN n.k ORDER BY n.k");
    try testing.expect(!std.mem.eql(u8, before, after));
    if (!std.mem.eql(u8, got, before)) try testing.expectEqualStrings(after, got);
}

test "a node created while ORDER BY reads the index is not a NULL row" {
    var s = try Session.init();
    defer s.deinit();
    try seedSession(&s);
    try graph_store.getGlobalAdapter().?.createOrderedIndex(G, "T", "k");
    hook_session = &s;
    hook_err = null;
    execution.setOrderedScanHookForTest(createDuringScan);
    defer execution.setOrderedScanHookForTest(null);
    const got = try s.askUnlocked("MATCH (n:T) RETURN n.k ORDER BY n.k LIMIT 200");
    if (hook_err) |err| return err;
    try testing.expect(std.mem.indexOf(u8, got, "NULL") == null);
    try testing.expectEqualStrings("97 ", try s.ask("MATCH (n:T) RETURN count(n)"));
}

test "after an exact-index build that ran out of memory, every read is right and MERGE makes no duplicate" {
    var s = try Session.init();
    defer s.deinit();
    try seedSession(&s);
    const adapter = graph_store.getGlobalAdapter().?;
    const mg = try adapter.lookupManagedGraph(G);
    const aa = s.arena.allocator();
    var failed: usize = 0;
    var after: i64 = 0;
    var refused_any = true;
    while (refused_any) : (after += 1 + @divTrunc(after, 16)) {
        refused_any = false;
        const i: usize = @intCast(@mod(after, few));
        const seek = try std.fmt.allocPrint(aa, "MATCH (n:T {{k: {d}}}) RETURN n.j", .{i});
        const merge = try std.fmt.allocPrint(aa, "MERGE (n:T {{k: {d}}}) RETURN n.j", .{i});
        const one = try std.fmt.allocPrint(aa, "{d} ", .{i});
        for ([_][]const u8{ seek, merge }) |q| {
            mg.exact_index_built.store(false, .release); // as after a restart: built by the first that needs it
            Refusing.arm(after);
            const got = s.ask(q);
            if (Refusing.disarm()) {
                failed += 1;
                refused_any = true;
            }
            errdefer std.debug.print("refused at allocation {d}: {s}\n", .{ after, q });
            // Refused is allowed; a wrong answer is not.
            if (got) |rows| try testing.expectEqualStrings(one, rows) else |_| {}
            try testing.expectEqualStrings(one, try s.ask(seek));
            try testing.expectEqualStrings(one, try s.ask(merge));
        }
        try testing.expectEqualStrings("96 ", try s.ask("MATCH (n:T) RETURN count(n)"));
    }
    try testing.expect(failed > 16);
    try testing.expectEqualStrings("96 ", try s.ask("MATCH (n:T) RETURN count(DISTINCT n.k)"));
    try testing.expectEqualStrings("10 ", try s.ask("MATCH (n:T) WHERE n.k >= 5 AND n.k < 15 RETURN count(n)"));
    try testing.expectEqualStrings("0 95 ", try s.ask("MATCH (n:T) RETURN min(n.k), max(n.k)"));
}

/// The file that says which saved indexes are whole; an older version writes none.
fn removeMark(adapter_path: []const u8) !usize {
    var root = try std.Io.Dir.cwd().openDir(testing.io, adapter_path, .{ .iterate = true });
    defer root.close(testing.io);
    var removed: usize = 0;
    var it = root.iterate();
    while (try it.next(testing.io)) |e| {
        if (e.kind != .directory) continue;
        var d = try root.openDir(testing.io, e.name, .{});
        defer d.close(testing.io);
        d.deleteFile(testing.io, mark) catch continue;
        removed += 1;
    }
    return removed;
}

/// What an older version did: the engine's own build fails on the last shard,
/// nothing is taken back, and the close saves the rest.
fn loseLastShard(adapter: *StorageAdapter, name: []const u8) !void {
    const mg = try adapter.lookupManagedGraph(name);
    Refusing.arm(60);
    const built = mg.engine.shards[15].createOrderedIndex(mg.label_dict.getId("T").?, "k");
    try testing.expect(Refusing.disarm());
    try testing.expectError(error.OutOfMemory, built);
    try testing.expect(adapter.orderedIndexColumn(name, "T", "k").?.entries < nodes);
}

/// A store whose saved index lacks nodes of the last shard, as an older version
/// left it.
fn savePartial(path: []const u8, config: gs.GraphConfig) !void {
    {
        const adapter = try StorageAdapter.init(Refusing.allocator, path, config);
        defer adapter.deinit();
        for (0..nodes) |i| {
            const id = try adapter.createNode(graph, &.{"T"});
            try adapter.setNodeProperty(graph, id, "k", .{ .Int = @intCast(i) });
        }
        try adapter.createOrderedIndex(graph, "T", "k");
        try adapter.checkpointGraph(graph);
        try loseLastShard(adapter, graph);
    }
    // The stop marked what it saved; the older version would not have.
    try testing.expect(try removeMark(path) != 0);
}

test "a partial ordered index saved by an older version is not served, and is whole again after a clean stop" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer testing.allocator.free(path);
    const config: gs.GraphConfig = .{ .page_size = page_size, .buffer_pool_pages = 256, .sync_mode = .deferred };
    try savePartial(path, config);
    {
        const adapter = try open(path);
        defer adapter.deinit();
        _ = try adapter.getOrCreateGraph(graph);
        const column = adapter.orderedIndexColumn(graph, "T", "k").?;
        try testing.expect(column.entries < nodes); // the file is the partial one
        try testing.expect(!served(adapter, "k"));
    }
    const adapter = try open(path);
    defer adapter.deinit();
    _ = try adapter.getOrCreateGraph(graph);
    try testing.expectEqual(@as(usize, nodes), adapter.orderedIndexColumn(graph, "T", "k").?.entries);
    try testing.expect(served(adapter, "k"));
}

test "a checkpoint does not vouch for a partial index it did not write, killed after it" {
    const Before = enum { idle, idle_all, write_on_another_shard, open_transaction };
    for ([_]?[32]u8{ null, @splat(0x5a) }) |key| for (std.enums.values(Before)) |before| {
        errdefer std.debug.print("before the checkpoint: {t}, encrypted: {}\n", .{ before, key != null });
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
        defer testing.allocator.free(path);
        const config: gs.GraphConfig = .{ .page_size = page_size, .buffer_pool_pages = 256, .sync_mode = .deferred, .encryption_key = key };
        try savePartial(path, config);
        {
            const adapter = try StorageAdapter.init(testing.allocator, path, config);
            defer adapter.simulateCrashForTesting();
            const mg = try adapter.getOrCreateGraph(graph);
            try testing.expect(adapter.orderedIndexColumn(graph, "T", "k").?.entries < nodes);
            try testing.expect(!served(adapter, "k"));
            switch (before) {
                .idle, .idle_all => {},
                .write_on_another_shard => {
                    const ids = try adapter.getNodesByLabel(graph, "T", testing.allocator);
                    defer testing.allocator.free(ids);
                    const id = for (ids) |id| {
                        if (id % mg.engine.shards.len == 3) break id;
                    } else return error.NoSuchNode;
                    try adapter.setNodeProperty(graph, id, "j", .{ .Int = 1 });
                },
                // The engine puts the checkpoint of this shard off.
                .open_transaction => _ = try mg.engine.shards[15].beginTxn(),
            }
            if (before == .idle_all) try adapter.checkpointAll() else try adapter.checkpointGraph(graph);
        }
        const adapter = try StorageAdapter.init(testing.allocator, path, config);
        defer adapter.deinit();
        _ = try adapter.getOrCreateGraph(graph);
        const entries = adapter.orderedIndexColumn(graph, "T", "k").?.entries;
        if (served(adapter, "k")) try testing.expectEqual(@as(usize, nodes), entries);
        // The checkpoint that did run made it whole.
        if (before != .open_transaction) try testing.expect(served(adapter, "k"));
    };
}

test "neither a checkpoint nor a stop vouches for an index file that could not be read" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest; // modes do not bind root
    for ([_]?[32]u8{ null, @splat(0x5a) }) |key| for ([_]bool{ false, true }) |clean| {
        errdefer std.debug.print("clean stop: {}, encrypted: {}\n", .{ clean, key != null });
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
        defer testing.allocator.free(path);
        const config: gs.GraphConfig = .{ .page_size = page_size, .buffer_pool_pages = 256, .sync_mode = .deferred, .encryption_key = key };
        try savePartial(path, config);
        const file = blk: {
            const adapter = try StorageAdapter.init(testing.allocator, path, config);
            defer adapter.simulateCrashForTesting();
            const mg = try adapter.getOrCreateGraph(graph);
            break :blk try std.fs.path.join(testing.allocator, &.{ mg.engine.shards[15].graph_dir.path, gs.ordered_property_index.SNAPSHOT_FILE_NAME });
        };
        defer testing.allocator.free(file);
        {
            // As when no file descriptor is left: the engine goes on without.
            try std.Io.Dir.cwd().setFilePermissions(testing.io, file, .fromMode(0), .{});
            const adapter = try StorageAdapter.init(testing.allocator, path, config);
            defer if (clean) adapter.deinit() else adapter.simulateCrashForTesting();
            const mg = try adapter.getOrCreateGraph(graph);
            try std.Io.Dir.cwd().setFilePermissions(testing.io, file, .fromMode(0o600), .{});
            try testing.expectEqual(@as(usize, 0), mg.engine.shards[15].ordered_property_index.count());
            try testing.expect(mg.engine.shards[0].ordered_property_index.count() > 0);
            if (!clean) try adapter.checkpointGraph(graph);
        }
        {
            const adapter = try StorageAdapter.init(testing.allocator, path, config);
            defer adapter.deinit();
            _ = try adapter.getOrCreateGraph(graph);
            const entries = adapter.orderedIndexColumn(graph, "T", "k").?.entries;
            if (served(adapter, "k")) try testing.expectEqual(@as(usize, nodes), entries);
        }
        // That stop rebuilt it.
        const adapter = try StorageAdapter.init(testing.allocator, path, config);
        defer adapter.deinit();
        _ = try adapter.getOrCreateGraph(graph);
        try testing.expect(served(adapter, "k"));
        try testing.expectEqual(@as(usize, nodes), adapter.orderedIndexColumn(graph, "T", "k").?.entries);
    };
}

const checkpointed = struct {
    fn idle(s: *Session) !void {
        try s.start();
        const adapter = graph_store.getGlobalAdapter().?;
        try testing.expect(!adapter.isOrderedIndexFresh(G, "T", "k"));
        try adapter.checkpointGraph(G);
    }
    fn written(s: *Session) !void {
        try s.start();
        _ = try s.ask("MATCH (n:T {k: 5}) SET n.j = 1");
        try graph_store.getGlobalAdapter().?.checkpointGraph(G);
    }
};

/// `ORDER BY ... LIMIT` over a store with the partial index of an older
/// version, after a start, a checkpoint, SIGKILL and another start.
fn orderAfterKill(comptime before: fn (*Session) anyerror!void) !void {
    var s = try Session.init();
    defer s.deinit();
    {
        const adapter = graph_store.getGlobalAdapter().?;
        const mg = try adapter.getOrCreateGraph(G);
        try testing.expectEqual(std.c.getenv("GEODE_TDE_KEY") != null, mg.engine.shards[0].config.encryption_key != null);
        for (0..nodes) |i| _ = try s.ask(try std.fmt.allocPrint(s.arena.allocator(), "CREATE (:T {{k: {d}}})", .{i}));
        try adapter.createOrderedIndex(G, "T", "k");
        try adapter.checkpointGraph(G);
        try loseLastShard(adapter, G);
    }
    Session.closeStore();
    try testing.expect(try removeMark(s.path) != 0);
    try killAfter(&s, before);
    try s.start();
    var want: std.ArrayList(u8) = .empty;
    for (0..40) |i| try want.print(s.arena.allocator(), "{d} ", .{nodes - 1 - i});
    const hits = execution.getOrderedScanFastPathHits();
    try testing.expectEqualStrings(want.items, try s.ask("MATCH (n:T) RETURN n.k ORDER BY n.k DESC LIMIT 40"));
    // The checkpoint made the index whole, so it answers again.
    try testing.expect(execution.getOrderedScanFastPathHits() > hits);
}

test "ORDER BY over a partial index of an older version is right after a checkpoint, SIGKILL and a start" {
    try orderAfterKill(checkpointed.idle);
    try orderAfterKill(checkpointed.written);
}

test "ORDER BY over a partial index is right after a checkpoint, SIGKILL and a start, encrypted" {
    try testing.expectEqual(0, setenv("GEODE_TDE_KEY", "7a" ** 32, 1));
    defer _ = unsetenv("GEODE_TDE_KEY");
    try orderAfterKill(checkpointed.idle);
    try orderAfterKill(checkpointed.written);
}

test "a mark does not vouch for an index file written after it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer testing.allocator.free(path);
    var shard_dir: []u8 = undefined;
    {
        const adapter = try open(path);
        defer adapter.deinit();
        for (0..nodes) |i| {
            const id = try adapter.createNode(graph, &.{"T"});
            try adapter.setNodeProperty(graph, id, "k", .{ .Int = @intCast(i) });
        }
        try adapter.createOrderedIndex(graph, "T", "k");
        try adapter.checkpointGraph(graph);
        try testing.expect(served(adapter, "k"));
        const mg = try adapter.lookupManagedGraph(graph);
        shard_dir = try testing.allocator.dupe(u8, mg.engine.shards[15].graph_dir.path);
    }
    defer testing.allocator.free(shard_dir);
    {
        const adapter = try open(path);
        defer adapter.deinit();
        _ = try adapter.getOrCreateGraph(graph);
        try testing.expect(served(adapter, "k")); // marked whole, served from the start
    }
    // An older version saves a partial tree with the same stamp.
    {
        var index = gs.ordered_property_index.OrderedPropertyIndex.init(testing.allocator);
        defer index.deinit();
        const stamp = (try index.loadFromFile(shard_dir)).?;
        index.clearTrees();
        try index.saveToFile(shard_dir, stamp.epoch, stamp.covered_lsn);
    }
    const adapter = try open(path);
    defer adapter.deinit();
    _ = try adapter.getOrCreateGraph(graph);
    try testing.expect(adapter.orderedIndexColumn(graph, "T", "k").?.entries < nodes);
    try testing.expect(!served(adapter, "k"));
}

test "a missing, short, long, foreign or outdated mark, or a directory in its place, only means a full sort" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer testing.allocator.free(path);
    var root: []u8 = undefined;
    {
        const adapter = try open(path);
        defer adapter.deinit();
        for ([_][]const u8{ graph, "other" }, [_]usize{ nodes, nodes / 2 }) |g, n| {
            for (0..n) |i| {
                const id = try adapter.createNode(g, &.{"T"});
                try adapter.setNodeProperty(g, id, "k", .{ .Int = @intCast(i) });
            }
            try adapter.createOrderedIndex(g, "T", "k");
        }
        try adapter.checkpointGraph(graph);
        const mg = try adapter.lookupManagedGraph(graph);
        root = try testing.allocator.dupe(u8, mg.engine.graph_root);
    }
    defer testing.allocator.free(root);
    var dir = try std.Io.Dir.cwd().openDir(testing.io, root, .{});
    defer dir.close(testing.io);
    var whole_buf: [4096]u8 = undefined;
    const whole = try dir.readFile(testing.io, mark, &whole_buf);
    const foreign = blk: {
        const adapter = try open(path);
        defer adapter.deinit();
        const mg = try adapter.getOrCreateGraph("other");
        const p = try std.fs.path.join(testing.allocator, &.{ mg.engine.graph_root, mark });
        defer testing.allocator.free(p);
        break :blk try std.Io.Dir.cwd().readFileAlloc(testing.io, p, testing.allocator, .limited(4096));
    };
    defer testing.allocator.free(foreign);
    try testing.expect(!std.mem.eql(u8, whole, foreign));
    const longer = try std.mem.concat(testing.allocator, u8, &.{ whole, "x" });
    defer testing.allocator.free(longer);
    // What an earlier state of the graph was marked with (a mark left over by
    // a restored backup or a Raft snapshot): one shard's hash differs.
    const outdated = try testing.allocator.dupe(u8, whole);
    defer testing.allocator.free(outdated);
    const digit = &outdated[outdated.len - 2];
    digit.* = if (digit.* == '0') '1' else '0';

    const Bad = union(enum) { none, directory, text: []const u8 };
    const cases = [_]Bad{ .none, .directory, .{ .text = "" }, .{ .text = whole[0 .. whole.len - 1] }, .{ .text = longer }, .{ .text = foreign }, .{ .text = outdated }, .{ .text = "not a mark\n" } };
    for (cases, 0..) |case, n| {
        dir.deleteFile(testing.io, mark) catch {};
        switch (case) {
            .none => {},
            .directory => try dir.createDir(testing.io, mark, .default_dir),
            .text => |t| try dir.writeFile(testing.io, .{ .sub_path = mark, .data = t }),
        }
        {
            const adapter = try open(path);
            defer adapter.deinit();
            _ = try adapter.getOrCreateGraph(graph);
            errdefer std.debug.print("case {d}\n", .{n});
            try testing.expect(adapter.isOrderedIndexRegistered(graph, "T", "k"));
            try testing.expect(!served(adapter, "k"));
        }
        // The stop rebuilt it. A mark that cannot be written costs the next
        // start one more rebuild, nothing else.
        if (case == .directory) try dir.deleteTree(testing.io, mark);
        const adapter = try open(path);
        defer adapter.deinit();
        _ = try adapter.getOrCreateGraph(graph);
        try testing.expectEqual(@as(usize, nodes), adapter.orderedIndexColumn(graph, "T", "k").?.entries);
        try testing.expectEqual(case != .directory, served(adapter, "k"));
    }
}

test "a copy of a graph's files with the mark of another time is not served" {
    // As a restore or a Raft snapshot puts files in place: the whole
    // directory, copied; then only the index files of an earlier copy.
    var s = try Store.whole();
    defer s.deinit();
    const mg = try s.adapter.getOrCreateGraph(graph);
    try testing.expect(served(s.adapter, "k"));
    const shard_dir = try testing.allocator.dupe(u8, mg.engine.shards[15].graph_dir.path);
    defer testing.allocator.free(shard_dir);
    const file = try std.fs.path.join(testing.allocator, &.{ shard_dir, gs.ordered_property_index.SNAPSHOT_FILE_NAME });
    defer testing.allocator.free(file);
    const earlier = try std.Io.Dir.cwd().readFileAlloc(testing.io, file, testing.allocator, .limited(1 << 24));
    defer testing.allocator.free(earlier);
    for (nodes..2 * nodes) |i| {
        const id = try s.adapter.createNode(graph, &.{"T"});
        try s.adapter.setNodeProperty(graph, id, "k", .{ .Int = @intCast(i) });
    }
    s.adapter.deinit();
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = file, .data = earlier });
    s.adapter = try open(s.path);
    _ = try s.adapter.getOrCreateGraph(graph);
    // The engine sees the old stamp and rebuilds, or Geode the old hash.
    try testing.expect(!served(s.adapter, "k") or s.adapter.orderedIndexColumn(graph, "T", "k").?.entries == 2 * nodes);
}

/// One more key splits the root of an ordered tree filled in rising order:
/// 64 leaves of 32 keys and a full one of 64.
const before_split = 65 * 32 + 32;

/// A finished index whose tree stands before an inner split on every shard.
const Large = struct {
    s: Session,
    label: gs.LabelId,

    /// Shard 0 gets all the keys, the others a few.
    fn wanted(shard: usize) usize {
        return if (shard == 0) before_split else 40;
    }

    fn fillLocked() !void {
        const store = graph_store.getGlobalStore(testing.allocator);
        var have = [_]usize{0} ** gs.shard_count.SHARD_COUNT;
        var spare = false; // on the full shard: a node with `k`, not the label
        var other: u64 = 0; // on another shard
        var k: i64 = 0;
        while (!spare) : (k += 1) {
            const id = try store.createNodeWithGraph(&.{}, G);
            const shard = gs.shard_count.shardOfNode(store.nodeSlotOf(G, id).?);
            if (have[shard] == wanted(shard)) {
                if (shard == 0) {
                    try store.setNodeProperty(id, "k", .{ .Int = 1_000_000 });
                    try store.addNodeLabel(id, "U");
                    spare = true;
                }
                continue;
            }
            try store.setNodeProperty(id, "k", .{ .Int = k });
            try store.addNodeLabel(id, "T");
            have[shard] += 1;
            if (shard != 0) other = id;
        }
        try store.addNodeLabel(other, "V");
    }

    fn fill(self: *Large) !void {
        self.s = try Session.init();
        errdefer self.s.deinit();
        const adapter = graph_store.getGlobalAdapter().?;
        _ = try adapter.getOrCreateGraph(G);
        {
            const mg = try adapter.acquireGraphWriteLock(G);
            defer adapter.releaseGraphWriteLock(mg);
            try fillLocked();
            self.label = mg.label_dict.getId("T").?;
        }
        try adapter.createOrderedIndex(G, "T", "k");
        try adapter.checkpointGraph(G); // saved, and marked whole
        try self.s.restart(.clean);
        var rows: usize = 0;
        for (try self.sizes(), 0..) |n, shard| {
            try testing.expectEqual(wanted(shard), n);
            rows += n;
        }
        const count = try std.fmt.allocPrint(self.s.arena.allocator(), "{d} ", .{rows});
        try testing.expectEqualStrings(count, try self.s.ask("MATCH (n:T) RETURN count(n)"));
        const hits = execution.getOrderedScanFastPathHits();
        _ = try self.s.ask("MATCH (n:T) RETURN n.k ORDER BY n.k LIMIT 20");
        try testing.expect(execution.getOrderedScanFastPathHits() > hits); // served by the index
    }

    /// The keys a scan of each tree finds, the worse of its two directions
    /// (the tree's own length still counts keys that no scan reaches).
    fn sizes(self: *Large) ![gs.shard_count.SHARD_COUNT]usize {
        const mg = try graph_store.getGlobalAdapter().?.lookupManagedGraph(G);
        var out: [gs.shard_count.SHARD_COUNT]usize = undefined;
        for (mg.engine.shards, &out) |shard, *n| {
            n.* = std.math.maxInt(usize);
            inline for (.{ .asc, .desc }) |dir| {
                var found: usize = 0;
                if (shard.openOrderedCursor(self.label, "k", dir)) |opened| {
                    var cursor = opened;
                    while (cursor.next() != null) found += 1;
                }
                n.* = @min(n.*, found);
            }
        }
        return out;
    }

    /// Undoes what the last statement may have left, runs `before` and makes
    /// every tree whole.
    fn repair(self: *Large, before: ?[]const u8) !void {
        _ = self.s.arena.reset(.retain_capacity);
        _ = try self.s.ask("MATCH (n:U) REMOVE n:T");
        _ = try self.s.ask("MATCH (n:T) WHERE n.k = 2000000 DELETE n");
        _ = try self.s.ask("MATCH (n:D) DELETE n");
        _ = try self.s.ask("MATCH (n:V) SET n:T");
        if (before) |query| _ = try self.s.ask(query);
        const mg = try graph_store.getGlobalAdapter().?.lookupManagedGraph(G);
        for (mg.engine.shards) |shard| {
            if (shard.ordered_index_stale) try shard.createOrderedIndex(self.label, "k");
        }
        try testing.expect(graph_store.getGlobalAdapter().?.isOrderedIndexFresh(G, "T", "k"));
    }

    /// ORDER BY with a LIMIT answers as the full sort, from both ends.
    fn check(self: *Large, comptime where: []const u8, after: i64) !void {
        errdefer |err| std.debug.print("wrong " ++ where ++ ", refused at allocation {d}: {t}\n", .{ after, err });
        inline for (.{ "ASC", "DESC" }) |dir| {
            _ = self.s.arena.reset(.retain_capacity);
            const all = try self.s.ask("MATCH (n:T) RETURN n.k ORDER BY n.k " ++ dir);
            const top = try self.s.ask("MATCH (n:T) RETURN n.k ORDER BY n.k " ++ dir ++ " LIMIT 20");
            if (top.len == 0 or !std.mem.startsWith(u8, all, top)) {
                std.debug.print(dir ++ " LIMIT 20: {s}\nfull sort: {s}\n", .{ top, all[0..@min(all.len, 200)] });
                return error.WrongOrder;
            }
            const whole = try self.s.ask("MATCH (n:T) RETURN n.k ORDER BY n.k " ++ dir ++ " LIMIT 100000");
            if (!std.mem.eql(u8, all, whole)) {
                std.debug.print(dir ++ " LIMIT 100000: {d} bytes, full sort {d}\n", .{ whole.len, all.len });
                return error.WrongRows;
            }
        }
    }
};

const Write = struct {
    query: []const u8,
    before: ?[]const u8 = null,
    txn: bool = false,

    fn run(w: Write, s: *Session) !void {
        if (!w.txn) {
            _ = try s.ask(w.query);
            return;
        }
        _ = try s.ask("START TRANSACTION");
        s.ctx.transaction_state = .Active;
        defer s.ctx.transaction_state = .None;
        for ([_][]const u8{ w.query, "COMMIT" }) |query| _ = s.ask(query) catch |err| {
            s.ctx.transaction_state = .Failed;
            _ = s.ask("ROLLBACK") catch {}; // may be refused memory too
            return err;
        };
    }
};

const set_label: Write = .{ .query = "MATCH (n:U) SET n:T" };
const writes = [_]Write{
    .{ .query = "CREATE (:T {k: 2000000})" },
    .{ .query = "MATCH (n:V) SET n.k = 3000000" },
    .{ .query = "MATCH (n:V) REMOVE n:T" },
    .{ .query = "MATCH (n:D) DELETE n", .before = "CREATE (:T:D {k: 2500000})" },
    .{ .query = set_label.query, .txn = true },
};

/// Refuses each allocation of the write in turn: that one alone, or with `once`
/// false all that follow in the statement too, its undo included. Returns the
/// refusal that lost the most keys of a tree, null when none lost any.
fn refuseWrite(l: *Large, w: Write, once: bool) !?i64 {
    Refusing.once = once;
    defer Refusing.once = false;
    var worst: ?i64 = null;
    var most: usize = 1; // a statement may take one key out itself
    var lossy: usize = 0;
    var lossy_fresh: usize = 0;
    var quarantined: usize = 0;
    var kept: usize = 0; // rows of a failed CREATE found after a restart
    var after: i64 = 0;
    errdefer |err| std.debug.print("{s} (transaction: {}), refused at allocation {d} (once: {}): {t}\n", .{ w.query, w.txn, after, once, err });
    while (true) : (after += 1) {
        try l.repair(w.before);
        const before = try l.sizes();
        Refusing.arm(after);
        const result = w.run(&l.s);
        const refused = Refusing.disarm();
        var lost: usize = 0;
        for (before, try l.sizes()) |b, n| lost = @max(lost, b -| n);
        // Refused inside the engine's commit: nothing is served until a restart.
        if (graph_store.quarantineErrorForGraph(testing.allocator, G) != null) {
            try testing.expect(refused);
            try testing.expect(std.meta.isError(result));
            quarantined += 1;
            if (quarantined % 2 == 0) try l.s.restart(.clean) else try l.s.restart(.killed);
            if (!std.mem.eql(u8, "0 ", try l.s.ask("MATCH (n:T) WHERE n.k = 2000000 RETURN count(n)"))) kept += 1;
            try l.check("after a quarantine and a restart", after);
            continue;
        }
        if (lost > 1) {
            lossy += 1;
            if (graph_store.getGlobalAdapter().?.isOrderedIndexFresh(G, "T", "k")) lossy_fresh += 1;
            if (lost > most) worst = after;
            most = @max(most, lost);
            try l.check("live", after);
        } else if (@mod(after, 16) == 0) try l.check("live", after);
        if (!refused) {
            try result;
            break;
        }
    }
    std.debug.print("{s} (transaction: {}, once: {}): {d} refusals, {d} lost keys (at most {d}), {d} of them still served, {d} quarantined the graph ({d} left a new row)\n", .{ w.query, w.txn, once, after, lossy, most, lossy_fresh, quarantined, kept });
    try testing.expectEqual(@as(usize, 0), lossy_fresh);
    return worst;
}

/// In the child: the first refusal that leaves a tree without keys.
fn loseKeys(l: *Large) !void {
    try l.s.start();
    Refusing.once = true;
    var after: i64 = 0;
    while (true) : (after += 1) {
        try l.repair(null);
        const before = try l.sizes();
        Refusing.arm(after);
        const result = set_label.run(&l.s);
        const refused = Refusing.disarm();
        for (before, try l.sizes()) |b, n| if (b -| n > 1) {
            try testing.expect(refused);
            return;
        };
        if (!refused) {
            try result;
            return error.NoKeysLost;
        }
    }
}

/// Runs `work` in a process that is then killed with SIGKILL. The store is
/// closed here meanwhile.
fn killAfter(ctx: anytype, comptime work: fn (@TypeOf(ctx)) anyerror!void) !void {
    var fds: [2]c_int = undefined;
    if (std.c.pipe(&fds) != 0) return error.NoPipe;
    defer _ = std.c.close(fds[0]);
    const pid = std.c.fork();
    if (pid < 0) return error.NoFork;
    if (pid == 0) {
        work(ctx) catch |err| {
            std.debug.print("in the child: {t}\n", .{err});
            std.c._exit(1);
        };
        _ = std.c.write(fds[1], "L", 1);
        var none: [1]std.c.pollfd = undefined;
        while (true) _ = std.c.poll(&none, 0, 1000);
    }
    _ = std.c.close(fds[1]);
    var ready = [_]std.c.pollfd{.{ .fd = fds[0], .events = std.c.POLL.IN, .revents = 0 }};
    const answered = std.c.poll(&ready, 1, 300_000);
    var byte: [1]u8 = undefined;
    const done = answered == 1 and std.c.read(fds[0], &byte, 1) == 1;
    _ = std.c.kill(pid, .KILL);
    var status: c_int = 0;
    if (std.c.waitpid(pid, &status, 0) != pid) return error.NoChild;
    if (!done) return error.ChildFailed;
    try testing.expect(std.os.linux.W.IFSIGNALED(@bitCast(status)));
}

test "a write refused memory in a finished ordered index leaves every ORDER BY right, live and after a restart" {
    try refuseEveryWrite();
    if (options.sweep) {
        try testing.expectEqual(0, setenv("GEODE_TDE_KEY", "7a" ** 32, 1));
        defer _ = unsetenv("GEODE_TDE_KEY");
        try refuseEveryWrite();
    }
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

fn refuseEveryWrite() !void {
    var l: Large = undefined;
    try l.fill();
    defer l.s.deinit();
    const sealed = (try graph_store.getGlobalAdapter().?.lookupManagedGraph(G)).engine.shards[0].config.encryption_key != null;
    try testing.expectEqual(std.c.getenv("GEODE_TDE_KEY") != null, sealed);
    if (options.sweep) std.debug.print("encrypted store: {}\n", .{sealed});
    try l.check("before any refusal", -1);
    const worst = (try refuseWrite(&l, set_label, true)) orelse return error.NoKeysLost;
    if (options.sweep) {
        for (writes) |w| _ = try refuseWrite(&l, w, true);
        for (writes ++ [_]Write{set_label}) |w| _ = try refuseWrite(&l, w, false);
    }
    inline for (.{ .clean, .killed }) |how| {
        try l.repair(null);
        try graph_store.getGlobalAdapter().?.checkpointGraph(G);
        Refusing.once = true;
        Refusing.arm(worst);
        set_label.run(&l.s) catch {};
        try testing.expect(Refusing.disarm());
        Refusing.once = false;
        try l.s.restart(how);
        try l.check("after a restart (" ++ @tagName(how) ++ ")", worst);
    }
    try l.repair(null);
    try graph_store.getGlobalAdapter().?.checkpointGraph(G);
    Session.closeStore();
    try killAfter(&l, loseKeys);
    try l.s.start();
    try l.check("after SIGKILL", -1);
}
