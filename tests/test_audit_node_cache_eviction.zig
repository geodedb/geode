// A write must not lose the node it works on to the node cache's bound.
//
// The cache is one for all graphs, and a graph's write lock does not keep
// another graph's insert from evicting the node that a write of this graph
// has just looked up. The write then answered NodeNotFound (CREATE USER:
// 58030), or did nothing and reported success.
//
// `node_cache.test_after_lookup` puts that insert after the k-th lookup of a
// statement, for every k: real nodes of another graph are read into the shard.
//
// CANARY: REQ=REQ-NODE-CACHE-WRITE-PIN; FEATURE="BoundedNodeMirror"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_node_cache_eviction.zig; OWNER=storage; UPDATED=2026-12-23

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const auth_graph_manager = @import("auth_graph_manager");

const graph_store = geode.graph_store;
const adapter_mod = geode.graph_storage_adapter;
const statement_undo = geode.statement_undo;
const node_cache = graph_store.node_cache_mod;
const execution = geode.execution;
const query_arena = geode.query_arena;
const user_mgmt = geode.user_management;

const HMAC_KEY = [_]u8{0x59} ** 32;
const G = graph_store.DEFAULT_GRAPH_NAME;
const OTHER = "other_graph";
const SHARDS = node_cache.SHARD_COUNT;
/// One resident entry a shard.
const CAP = std.fmt.comptimePrint("{d}", .{SHARDS});

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// The store's memory: refuses this thread's `left`-th allocation from `arm`,
/// alone or with all after it.
const Refusing = struct {
    threadlocal var left: ?usize = null;
    threadlocal var and_after = false;
    threadlocal var refused = false;

    const allocator: std.mem.Allocator = .{ .ptr = undefined, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };

    fn arm(n: usize, all_after: bool) void {
        left = n;
        and_after = all_after;
        refused = false;
    }
    fn disarm() bool {
        left = null;
        return refused;
    }
    fn refuse() bool {
        const n = left orelse return false;
        if (n > 0) {
            left = n - 1;
            return false;
        }
        if (refused and !and_after) return false;
        refused = true;
        return true;
    }
    fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        if (refuse()) return null;
        return testing.allocator.rawAlloc(len, alignment, ra);
    }
    fn resize(_: *anyopaque, m: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        return testing.allocator.rawResize(m, alignment, new_len, ra);
    }
    fn remap(_: *anyopaque, m: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return testing.allocator.rawRemap(m, alignment, new_len, ra);
    }
    fn free(_: *anyopaque, m: []u8, alignment: std.mem.Alignment, ra: usize) void {
        testing.allocator.rawFree(m, alignment, ra);
    }
};

/// `Refusing` for the storage adapter, over the allocator that it has.
const RefusingAdapter = struct {
    var base: std.mem.Allocator = undefined;

    const allocator: std.mem.Allocator = .{ .ptr = undefined, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };

    fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        if (Refusing.refuse()) return null;
        return base.rawAlloc(len, alignment, ra);
    }
    fn resize(_: *anyopaque, m: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        return base.rawResize(m, alignment, new_len, ra);
    }
    fn remap(_: *anyopaque, m: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return base.rawRemap(m, alignment, new_len, ra);
    }
    fn free(_: *anyopaque, m: []u8, alignment: std.mem.Alignment, ra: usize) void {
        base.rawFree(m, alignment, ra);
    }
};

const World = struct {
    tmp: std.testing.TmpDir,
    data_dir: []u8,
    store: *graph_store.GraphStore,
    auth_was: bool,

    fn init(self: *World) !void {
        for ([_][*:0]const u8{ "GEODE_NODE_CACHE_ENTRIES", "GEODE_EDGE_CACHE_ENTRIES", "GEODE_ADJ_CACHE_ENTRIES" }) |name| {
            if (setenv(name, CAP, 1) != 0) return error.SetEnvFailed;
        }
        execution.initEvaluator();
        self.auth_was = user_mgmt.isAuthEnabled();
        user_mgmt.setAuthEnabled(false);
        self.tmp = std.testing.tmpDir(.{});
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = try std.process.currentPath(io(), &cwd_buf);
        self.data_dir = try std.fmt.allocPrint(testing.allocator, "{s}/.zig-cache/tmp/{s}", .{ std.mem.trimEnd(u8, cwd_buf[0..n], "\x00"), &self.tmp.sub_path });
        self.store = try graph_store.initGlobalStore(testing.allocator, self.data_dir);
        try Evict.init(self.store);
    }

    fn restart(self: *World) !void {
        Evict.off();
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        self.store = try graph_store.initGlobalStore(testing.allocator, self.data_dir);
        try self.store.loadFromFile();
        Evict.store = self.store;
    }

    fn deinit(self: *World) void {
        Evict.off();
        execution.cleanupCatalogInstance();
        geode.index_manager.cleanupGlobalIndexManager();
        graph_store.deinitGlobalStore();
        graph_store.setDataDirOverride(testing.allocator, null);
        testing.allocator.free(self.data_dir);
        self.tmp.cleanup();
        user_mgmt.setAuthEnabled(self.auth_was);
        for ([_][*:0]const u8{ "GEODE_NODE_CACHE_ENTRIES", "GEODE_EDGE_CACHE_ENTRIES", "GEODE_ADJ_CACHE_ENTRIES" }) |name| _ = unsetenv(name);
    }
};

/// The other graph's reads.
const Evict = struct {
    var store: *graph_store.GraphStore = undefined;
    var nodes: [SHARDS][2]u64 = undefined;
    var edges: [SHARDS][2]u64 = undefined;
    var at: ?usize = null;
    var seen: usize = 0;
    var busy = false;

    fn init(s: *graph_store.GraphStore) !void {
        store = s;
        s.createGraph(OTHER) catch |err| if (err != error.GraphAlreadyExists) return err;
        var node_n = [_]usize{0} ** SHARDS;
        var edge_n = [_]usize{0} ** SHARDS;
        const hub = try s.createNodeWithGraph(&.{"Other"}, OTHER);
        var left: usize = SHARDS * 4;
        while (left > 0) {
            const id = try s.createNodeWithGraph(&.{"Other"}, OTHER);
            const e = try s.createEdgeWithGraph(hub, id, "OTHER", OTHER);
            for ([_]u64{ id, e }, [_]*[SHARDS][2]u64{ &nodes, &edges }, [_]*[SHARDS]usize{ &node_n, &edge_n }) |key, ids, n| {
                const shard = node_cache.shardOf(key);
                if (n[shard] == 2) continue;
                ids[shard][n[shard]] = key;
                n[shard] += 1;
                left -= 1;
            }
        }
    }

    fn shardFor(key: u64) void {
        busy = true;
        defer busy = false;
        const shard = node_cache.shardOf(key);
        for (nodes[shard]) |id| _ = store.nodes.getOrHydratePtr(id) catch unreachable;
        for (edges[shard]) |id| _ = store.edges.getOrHydratePtr(id) catch unreachable;
    }

    fn all() void {
        busy = true;
        defer busy = false;
        for (nodes) |pair| for (pair) |id| {
            _ = store.nodes.getOrHydratePtr(id) catch unreachable;
            _ = store.outgoing_edges.getOrHydratePtr(id) catch unreachable;
            _ = store.incoming_edges.getOrHydratePtr(id) catch unreachable;
        };
        for (edges) |pair| for (pair) |id| {
            _ = store.edges.getOrHydratePtr(id) catch unreachable;
        };
    }

    fn on(k: usize) void {
        at = k;
        seen = 0;
        node_cache.test_after_lookup = &hook;
    }

    /// Whether the k-th lookup happened.
    fn off() void {
        node_cache.test_after_lookup = null;
        node_cache.test_after_build = null;
        at = null;
    }

    fn hook(key: u64) void {
        if (busy) return;
        defer seen += 1;
        if (seen == at) shardFor(key);
    }
};

/// The tenant of the statements run.
var tenant: ?[]const u8 = null;

fn rowCount(q: []const u8) !usize {
    const a = testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const prev = query_arena.pushScratchAllocator(scratch.allocator());
    defer query_arena.popScratchAllocator(prev);
    var parsed = try geode.parseGql(q, a);
    defer parsed.deinit();
    const catalog = try execution.ensureCatalogInstance(a);
    var result = try execution.executeProgramWithContext(a, &parsed.program, .{ .catalog = catalog, .tenant_id = tenant });
    defer result.deinit(a);
    return result.rows.len;
}

fn run(comptime want_value: bool, q: []const u8) !if (want_value) i64 else void {
    const a = testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const prev = query_arena.pushScratchAllocator(scratch.allocator());
    defer query_arena.popScratchAllocator(prev);
    var parsed = try geode.parseGql(q, a);
    defer parsed.deinit();
    const catalog = try execution.ensureCatalogInstance(a);
    var result = try execution.executeProgramWithContext(a, &parsed.program, .{ .catalog = catalog, .tenant_id = tenant });
    defer result.deinit(a);
    if (!want_value) return;
    if (result.rows.len != 1) return error.NotOneRow;
    return switch (result.rows[0][0]) {
        .Int => |v| v,
        else => error.NotAnInt,
    };
}

/// `$` is the case's number in every text.
const Op = struct {
    name: []const u8,
    setup: []const []const u8 = &.{"CREATE (:T {k: $, v: 1, gone: 'x'})"},
    write: []const u8,
    /// Answers 1 when the write is there.
    check: []const u8,
    /// Answers 0 when it is.
    gone: ?[]const u8 = null,
    /// Run between the write and `check`.
    then: ?[]const u8 = null,
};

const with_edge = [_][]const u8{ "CREATE (:T {k: $, v: 1})-[:R {w: 1, gone: 1}]->(:U {k: $})", "CREATE (:V {k: $})" };

const ops = [_]Op{
    .{ .name = "SET", .write = "MATCH (n:T {k: $}) SET n.v = 2", .check = "MATCH (n:T {k: $}) WHERE n.v = 2 RETURN count(n)" },
    .{ .name = "SET string", .write = "MATCH (n:T {k: $}) SET n.gone = 'y'", .check = "MATCH (n:T {k: $}) WHERE n.gone = 'y' RETURN count(n)" },
    .{ .name = "SET, MERGE finds it", .write = "MATCH (n:T {k: $}) SET n.m = $", .then = "MERGE (:T {m: $})", .check = "MATCH (n:T {m: $}) RETURN count(n)" },
    .{ .name = "SET twice", .write = "MATCH (n:T {k: $}) SET n.v = n.v + 1 SET n.v = n.v + 1", .check = "MATCH (n:T {k: $}) WHERE n.v = 3 RETURN count(n)" },
    .{ .name = "SET all", .write = "MATCH (n:T {k: $}) SET n = {k: $, v: 7}", .check = "MATCH (n:T {k: $}) WHERE n.v = 7 AND n.gone IS NULL RETURN count(n)" },
    .{ .name = "REMOVE", .write = "MATCH (n:T {k: $}) REMOVE n.gone", .check = "MATCH (n:T {k: $}) WHERE n.gone IS NULL RETURN count(n)" },
    .{ .name = "SET null", .write = "MATCH (n:T {k: $}) SET n.gone = NULL", .check = "MATCH (n:T {k: $}) WHERE n.gone IS NULL RETURN count(n)" },
    .{ .name = "SET label", .write = "MATCH (n:T {k: $}) SET n:Extra", .then = "MERGE (:Extra {k: $})", .check = "MATCH (n:Extra {k: $}) RETURN count(n)" },
    .{ .name = "SET label it has", .setup = &.{"CREATE (:T:Extra {k: $, v: 1})"}, .write = "MATCH (n:T {k: $}) SET n:Extra", .check = "MATCH (n:Extra {k: $, v: 1}) RETURN n.v" },
    .{ .name = "REMOVE label", .setup = &.{"CREATE (:T:Extra2 {k: $})"}, .write = "MATCH (n:T {k: $}) REMOVE n:Extra2", .check = "MATCH (n:T {k: $}) RETURN count(n)", .gone = "MATCH (n:Extra2 {k: $}) RETURN count(n)" },
    .{ .name = "CREATE", .setup = &.{}, .write = "CREATE (:C {k: $, a: 1, b: 'x'})", .then = "MERGE (:C {k: $})", .check = "MATCH (n:C {k: $}) WHERE n.a = 1 AND n.b = 'x' RETURN count(n)" },
    .{ .name = "MERGE creates", .setup = &.{}, .write = "MERGE (n:M {k: $}) ON CREATE SET n.a = 1", .then = "MERGE (:M {k: $})", .check = "MATCH (n:M {k: $}) WHERE n.a = 1 RETURN count(n)" },
    .{ .name = "MERGE matches", .write = "MERGE (n:T {k: $}) ON MATCH SET n.a = 1", .check = "MATCH (n:T {k: $}) WHERE n.a = 1 RETURN count(n)" },
    .{ .name = "DELETE", .setup = &with_edge, .write = "MATCH (n:T {k: $}) DETACH DELETE n", .then = "MERGE (:T {k: $})", .check = "MATCH (n:T {k: $}) WHERE n.v IS NULL RETURN count(n)", .gone = "MATCH (u:U {k: $})<-[r]-() RETURN count(r)" },
    .{ .name = "CREATE edge", .setup = &with_edge, .write = "MATCH (a:T {k: $}), (b:V {k: $}) CREATE (a)-[:S {w: 1}]->(b)", .check = "MATCH (:T {k: $})-[r:S]->(:V) WHERE r.w = 1 RETURN count(r)" },
    .{ .name = "SET edge", .setup = &with_edge, .write = "MATCH (:T {k: $})-[r:R]->() SET r.w = 2", .check = "MATCH (:T {k: $})-[r:R]->() WHERE r.w = 2 RETURN count(r)" },
    .{ .name = "REMOVE edge property", .setup = &with_edge, .write = "MATCH (:T {k: $})-[r:R]->() REMOVE r.gone", .check = "MATCH (:T {k: $})-[r:R]->() WHERE r.gone IS NULL RETURN count(r)" },
};

fn text(buf: []u8, template: []const u8, n: usize) []const u8 {
    var w: usize = 0;
    for (template) |c| {
        if (c == '$') {
            w += (std.fmt.bufPrint(buf[w..], "{d}", .{n}) catch unreachable).len;
        } else {
            buf[w] = c;
            w += 1;
        }
    }
    return buf[0..w];
}

const Tally = struct {
    failures: usize = 0,

    fn note(self: *Tally, what: []const u8, k: usize, outcome: []const u8) void {
        self.failures += 1;
        std.debug.print("  {s}, at {d}: {s}\n", .{ what, k, outcome });
    }

    fn check(self: *Tally, op: Op, k: usize, case: usize, when: []const u8) void {
        self.expect(op, op.check, 1, k, case, when);
        if (op.gone) |q| self.expect(op, q, 0, k, case, when);
    }

    fn expect(self: *Tally, op: Op, q: []const u8, want: i64, k: usize, case: usize, when: []const u8) void {
        var buf: [512]u8 = undefined;
        const got = run(true, text(&buf, q, case)) catch |err| return self.note(op.name, k, @errorName(err));
        if (got == want) return;
        var out: [96]u8 = undefined;
        self.note(op.name, k, std.fmt.bufPrint(&out, "reported success, {s} the check counts {d}, not {d}", .{ when, got, want }) catch "?");
    }
};

test "a statement keeps the node it writes, whichever lookup another graph's insert follows" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const Done = struct { op: Op, k: usize, case: usize };
    var done: std.ArrayList(Done) = .empty;
    defer done.deinit(testing.allocator);
    var tally = Tally{};
    var case: usize = 1000;
    for (ops) |op| {
        var k: usize = 0;
        while (true) : (k += 1) {
            case += 1;
            var buf: [512]u8 = undefined;
            for (op.setup) |q| try run(false, text(&buf, q, case));
            Evict.all();
            Evict.on(k);
            const result = run(false, text(&buf, op.write, case));
            Evict.off();
            const last = Evict.seen <= k;
            if (result) |_| {
                if (op.then) |q| try run(false, text(&buf, q, case));
                tally.check(op, k, case, "at once");
                Evict.all();
                tally.check(op, k, case, "from the engine");
                try done.append(testing.allocator, .{ .op = op, .k = k, .case = case });
            } else |err| tally.note(op.name, k, @errorName(err));
            if (last) break;
        }
        std.debug.print("{s}: {d} lookups\n", .{ op.name, k });
    }
    try w.restart();
    for (done.items) |d| tally.check(d.op, d.k, d.case, "after a restart");
    try testing.expectEqual(0, tally.failures);
}

test "an index saved with a node twice under a label is loaded with it once" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const find = "MATCH (n:Extra {k: 7}) RETURN n.v";
    try run(false, "CREATE (:T:Extra {k: 7, v: 1})");
    try run(false, "CREATE (:T:Extra {k: 7, v: 2})");
    adapter_mod.setRepeatLabelPostingsForTest(true);
    defer adapter_mod.setRepeatLabelPostingsForTest(false);
    try run(false, "MATCH (n:T {k: 7}) SET n:Extra");
    adapter_mod.setRepeatLabelPostingsForTest(false);
    try testing.expectEqual(4, try rowCount(find));
    adapter_mod.resetExactIndexReloadCountersForTesting();
    try w.restart();
    try testing.expectEqual(2, try rowCount(find));
    try testing.expect(adapter_mod.getExactIndexReloadedForTesting() > 0);
}

test "a node whose load is refused memory is not taken for absent" {
    graph_store.setTestGlobalStoreAllocator(Refusing.allocator);
    defer graph_store.setTestGlobalStoreAllocator(null);
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const id = try w.store.createNodeWithGraph(&.{ "M", "M2" }, G);
    try w.store.setNodeProperty(id, "k", .{ .Int = 1 });
    try w.store.setNodeProperty(id, "s", .{ .String = "some text" });
    try w.store.setNodeProperty(id, "v", .{ .Int = 0 });
    var tally = Tally{};
    const Load = enum { scan, resident_scan, hydrate, pin };
    for ([_]bool{ false, true }) |all_after| for (std.enums.values(Load)) |load| {
        var n: usize = 0;
        while (true) : (n += 1) {
            Evict.all();
            if (load == .resident_scan) _ = try w.store.nodes.getOrHydratePtr(id);
            Refusing.arm(n, all_after);
            const got: anyerror!bool = switch (load) {
                .scan, .resident_scan => if (w.store.getNodePtrForScan(id)) |p| p != null else |err| err,
                .hydrate => if (w.store.nodes.getOrHydratePtr(id)) |p| p != null else |err| err,
                .pin => if (w.store.nodes.pin(id)) |p| pinned: {
                    if (p) |held| held.release();
                    break :pinned p != null;
                } else |err| err,
            };
            const refused = Refusing.disarm();
            if (got) |found| {
                if (!found) tally.note(@tagName(load), n, "the node was reported absent");
            } else |err| if (err != error.OutOfMemory) tally.note(@tagName(load), n, @errorName(err));
            if (((try w.store.getNodePtrForScan(id)) orelse return error.LostForGood).properties.count() != 3) tally.note(@tagName(load), n, "a part of the node is missing afterwards");
            if (!refused) break;
        }
        std.debug.print("{s}: {d} allocations\n", .{ @tagName(load), n });
        try testing.expect(n > 0);
        if (load != .resident_scan) continue;
        // A read keeps its copy in a list that grows now and then: only that
        // growth comes after the other `n` allocations.
        var grew: usize = 0;
        for (0..1000) |_| {
            Refusing.arm(n, all_after);
            const got = w.store.getNodePtrForScan(id);
            if (!Refusing.disarm()) continue;
            grew += 1;
            if (got) |p| {
                if (p == null) tally.note("the list of read copies", n, "the node was reported absent");
            } else |err| if (err != error.OutOfMemory) tally.note("the list of read copies", n, @errorName(err));
            _ = try w.store.getNodePtrForScan(id);
        }
        try testing.expect(grew > 0);
    };

    const writes = [_][]const u8{
        "MATCH (n:M {k: 1}) SET n.v = $",
        "MERGE (n:M {k: 1}) SET n.v = $",
        "MERGE (n:M {k: 1, s: 'some text'}) ON MATCH SET n.v = $",
    };
    var v: usize = 0;
    var before: i64 = 0;
    for ([_]bool{ false, true }) |all_after| for (writes) |write| {
        var n: usize = 0;
        while (true) : (n += 1) {
            v += 1;
            var buf: [256]u8 = undefined;
            Evict.all();
            const lock = graph_store.acquireGraphWriteLock(G);
            Refusing.arm(n, all_after);
            const result = run(false, text(&buf, write, v));
            const refused = Refusing.disarm();
            graph_store.releaseGraphLock(lock);
            Evict.all();
            const now = try run(true, "MATCH (n:M) RETURN sum(n.v)");
            if (result) |_| {
                if (now != v) tally.note(write, n, "reported success, value not stored");
            } else |err| {
                // With no memory at all the undo can fail too, and says so.
                if (err != error.OutOfMemory and !(all_after and err == error.StatementUndoIncomplete)) tally.note(write, n, @errorName(err));
                if (now != v and now != before) tally.note(write, n, "failed, and neither value is there");
            }
            before = now;
            // With memory again: the same node, and no second one.
            v += 1;
            const again = graph_store.acquireGraphWriteLock(G);
            defer graph_store.releaseGraphLock(again);
            run(false, text(&buf, write, v)) catch |err| tally.note(write, n, @errorName(err));
            if (try run(true, "MATCH (n:M) RETURN count(n)") != 1) return error.SecondNode;
            before = try run(true, "MATCH (n:M {k: 1}) RETURN n.v");
            if (before != v) tally.note(write, n, "the next write is not stored");
            if (!refused) break;
        }
        std.debug.print("{s}: {d} allocations\n", .{ write, n });
        try testing.expect(n > 0);
    };
    try testing.expectEqual(0, tally.failures);
}

test "CREATE USER and SET PASSWORD keep the user's record" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var agm = try auth_graph_manager.AuthGraphManager.init(testing.allocator, w.store);
    defer agm.deinit();
    var tally = Tally{};
    var k: usize = 0;
    while (true) : (k += 1) {
        var name: [32]u8 = undefined;
        const user = try std.fmt.bufPrint(&name, "u{d}", .{k});
        Evict.all();
        Evict.on(k);
        const created = agm.createUser(&HMAC_KEY, user, "u@example.com", "not_a_real_hash", false);
        const seen = Evict.seen;
        Evict.off();
        if (created) |id| {
            Evict.on(k);
            const changed = agm.updateUserPassword(&HMAC_KEY, id, "not_a_real_hash_2");
            Evict.off();
            if (changed) |_| {} else |err| tally.note("SET PASSWORD", k, @errorName(err));
            agm.verifyChain(&HMAC_KEY) catch |err| tally.note("the auth chain", k, @errorName(err));
        } else |err| tally.note("CREATE USER", k, @errorName(err));
        // Each user makes the chain longer, so the lookups do not run out.
        if (seen <= k or k == 80) break;
    }
    std.debug.print("CREATE USER: {d} runs\n", .{k + 1});
    try testing.expectEqual(0, tally.failures);
}

test "the bulk writers keep the node they insert and see evicted endpoints" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const adapter = graph_store.getGlobalAdapter() orelse return error.NoAdapter;
    var tally = Tally{};
    var k: usize = 0;
    while (true) : (k += 1) {
        const id = w.store.reserveNodeId();
        const n: i64 = @intCast(k);
        Evict.on(k);
        const inserted = adapter.bulkInsertNodeWithReservedId(G, id, &.{"B"}, &.{ .{ .key = "k", .value = .{ .Int = n } }, .{ .key = "p", .value = .{ .Int = 1 } } });
        const last = Evict.seen <= k;
        Evict.off();
        if (inserted) |_| {
            Evict.all();
            const again = try adapter.bulkMergeNodeWithReservedId(G, w.store.reserveNodeId(), "B", "k", .{ .Int = n }, &.{.{ .key = "p", .value = .{ .Int = 2 } }}, true);
            if (again.id != id) tally.note("bulk insert", k, "MERGE of its key made a second node");
        } else |err| tally.note("bulk insert", k, @errorName(err));
        if (last) break;
    }
    const a = try w.store.createNodeWithGraph(&.{"E"}, G);
    const b = try w.store.createNodeWithGraph(&.{"E"}, G);
    Evict.all();
    if (adapter.bulkInsertEdgeWithIds(G, a, b, "BR", &.{}, null)) |_| {} else |err| tally.note("bulk edge", 0, @errorName(err));
    try testing.expectEqual(0, tally.failures);
}

/// A write between a reader's rebuild of what it writes and the insert of it.
const Overtake = struct {
    var store: *graph_store.GraphStore = undefined;
    var target: u64 = 0;
    var other: u64 = 0;
    var edge: bool = false;

    fn hook(key: u64) void {
        if (key != target) return;
        node_cache.test_after_build = null;
        if (edge) {
            store.createEdgeWithId(store.reserveNodeId(), target, other, "LATE", G) catch unreachable;
        } else {
            store.setNodeProperty(target, "v", .{ .Int = 2 }) catch unreachable;
            Evict.all();
        }
    }
};

test "a rebuild that a write overtakes is not kept as the node's or its edges' state" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const s = w.store;
    const a = try s.createNodeWithGraph(&.{"N"}, G);
    const b = try s.createNodeWithGraph(&.{"N"}, G);
    try s.setNodeProperty(a, "v", .{ .Int = 1 });

    Overtake.store = s;
    Overtake.target = a;
    Overtake.other = b;
    Overtake.edge = false;
    Evict.all();
    node_cache.test_after_build = &Overtake.hook;
    _ = try s.nodes.getOrHydratePtr(a);
    const v = (try s.getNodePropertyOrError(a, "v")).?.Int;
    std.debug.print("v after SET v = 2: {d}\n", .{v});

    Overtake.edge = true;
    Evict.all();
    node_cache.test_after_build = &Overtake.hook;
    _ = try s.getOutgoingEdgeIdsChecked(a);
    const out = (try s.getOutgoingEdgeIdsChecked(a)).len;
    std.debug.print("edges out after CREATE of one: {d}\n", .{out});
    try testing.expectEqual(2, v);
    try testing.expectEqual(1, out);
}

/// Another graph's reads evict the edge and its endpoints' lists as well.
fn edgesOut(id: u64) !usize {
    Evict.all();
    return (try Evict.store.getOutgoingEdgeIdsChecked(id)).len;
}

test "a create with an id that an edge has is refused, whether or not the cache holds the edge" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var tally = Tally{};
    const a = try w.store.createNodeWithGraph(&.{"N"}, G);
    const b = try w.store.createNodeWithGraph(&.{"N"}, G);
    const e = w.store.reserveNodeId();
    try w.store.createEdgeWithId(e, a, b, "R", G);
    for ([_][]const u8{ "resident", "evicted", "after a restart" }, 0..) |when, i| {
        if (i == 1) Evict.all();
        if (i == 2) try w.restart();
        if (w.store.createEdgeWithId(e, a, b, "R", G)) |_| tally.note(when, i, "the replayed create made an edge") else |err| {
            if (err != error.EdgeAlreadyExists) tally.note(when, i, @errorName(err));
        }
        if (try edgesOut(a) != 1) tally.note(when, i, "not one edge in the node's list");
        if (try run(true, "MATCH (:N)-[r:R]->() RETURN count(r)") != 1) tally.note(when, i, "not one edge matched");
        // An undo that finds the edge still there does not add one.
        Evict.all();
        if (w.store.restoreDeletedEdge(e, a, b, "R", G, "default")) |_| tally.note(when, i, "the undo made a second edge") else |err| {
            if (err != error.EdgeAlreadyExists) tally.note(when, i, @errorName(err));
        }
        if (try edgesOut(a) != 1) tally.note(when, i, "not one edge after the undo");
    }
    // Deleted, it is gone, and its id can be created again: ROLLBACK does.
    for ([_]bool{ false, true }) |restarted| {
        Evict.all();
        try w.store.deleteEdgeChecked(e);
        if (try edgesOut(a) != 0) tally.note("DELETE", 0, "an edge is left");
        if (restarted) try w.restart();
        if (try edgesOut(a) != 0) tally.note("DELETE", 1, "an edge is left");
        try w.store.restoreDeletedEdge(e, a, b, "R", G, "default");
        if (try edgesOut(a) != 1) tally.note("the undo of DELETE", 0, "not one edge");
    }
    try testing.expectEqual(0, tally.failures);
}

fn pairWithEdge(w: *World) ![3]u64 {
    const a = try w.store.createNodeWithGraph(&.{"N"}, G);
    const b = try w.store.createNodeWithGraph(&.{"N"}, G);
    const e = w.store.reserveNodeId();
    try w.store.createEdgeWithId(e, a, b, "R", G);
    return .{ a, b, e };
}

/// The one edge of `p` is there once, from both its ends and to MATCH.
fn checkPair(w: *World, tally: *Tally, what: []const u8, at: usize, p: [3]u64, edges: i64) !void {
    if (try edgesOut(p[0]) != 1) tally.note(what, at, "not one edge out");
    if ((try w.store.getIncomingEdgeIdsChecked(p[1])).len != 1) tally.note(what, at, "not one edge in");
    if ((try w.store.getEdgeHydratedChecked(p[2])) == null) tally.note(what, at, "the edge cannot be read");
    const n = try run(true, "MATCH (:N)-[r:R]->(:N) RETURN count(r)");
    if (n != edges) tally.note(what, at, "MATCH counts the edges wrong");
}

test "an edge that was deleted with a node can be created again" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var tally = Tally{};
    var edges: i64 = 0;
    for ([_]bool{ false, true }) |restarted| for (0..2) |end| {
        const what = if (restarted) "deleted after a restart" else "deleted live";
        const p = try pairWithEdge(&w);
        edges += 1;
        if (restarted) try w.restart();
        try w.store.deleteNodeChecked(p[end]);
        if (try run(true, "MATCH (:N)-[r:R]->(:N) RETURN count(r)") != edges - 1) tally.note(what, end, "the edge is left");
        if (@as(i64, w.store.getIdMap(G).?.edgeCount()) != edges - 1) tally.note(what, end, "the id map has the edge");
        if (restarted) try w.restart();
        if (@as(i64, w.store.getIdMap(G).?.edgeCount()) != edges - 1) tally.note(what, end, "the id map has the edge again");
        try w.store.createNodeWithId(p[end], &.{"N"}, G);
        if (w.store.restoreDeletedEdge(p[2], p[0], p[1], "R", G, "default")) |_| {} else |err| {
            tally.note(what, end, @errorName(err));
            edges -= 1;
            continue;
        }
        try checkPair(&w, &tally, what, end, p, edges);
        try w.restart();
        try checkPair(&w, &tally, "after the restart that follows", end, p, edges);
    };
    try testing.expectEqual(0, tally.failures);
}

test "an id map entry whose edge is gone does not refuse the edge's create" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var tally = Tally{};
    var edges: i64 = 0;
    for (0..2) |end| {
        const p = try pairWithEdge(&w);
        _ = try deleteEndOnly(&w, p, end);
        try w.restart();
        try testing.expect(w.store.getIdMap(G).?.edgeSlot(@as(u128, p[2])) != null);
        // No node created later gets the edge.
        for (0..64) |_| {
            const id = try w.store.createNodeWithGraph(&.{"Later"}, G);
            if (try edgesOut(id) != 0 or (try w.store.getIncomingEdgeIdsChecked(id)).len != 0) tally.note("a stale entry", end, "a new node got the edge");
        }
        try w.store.createNodeWithId(p[end], &.{"N"}, G);
        if (w.store.createEdgeWithId(p[2], p[0], p[1], "R", G)) |_| {} else |err| {
            tally.note("a stale entry", end, @errorName(err));
            continue;
        }
        edges += 1;
        try checkPair(&w, &tally, "a stale entry", end, p, edges);
        try w.restart();
        try checkPair(&w, &tally, "a stale entry, after a restart", end, p, edges);
        if (w.store.createEdgeWithId(p[2], p[0], p[1], "R", G)) |_| tally.note("a stale entry", end, "a second edge") else |err| {
            if (err != error.EdgeAlreadyExists) tally.note("a stale entry", end, @errorName(err));
        }
    }
    try testing.expectEqual(0, tally.failures);
}

test "a delete that is refused memory for the id map deletes nothing" {
    graph_store.setTestGlobalStoreAllocator(Refusing.allocator);
    defer graph_store.setTestGlobalStoreAllocator(null);
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var tally = Tally{};
    const p = try pairWithEdge(&w);
    for ([_]bool{ false, true }) |all_after| for ([_]bool{ false, true }) |node| {
        const what = if (node) "a node's delete" else "an edge's delete";
        var refusals: usize = 0;
        for (0..200) |k| {
            // The id map is read from its file: a removal is an entry of its own.
            try w.restart();
            _ = try w.store.getEdgeHydratedChecked(p[2]);
            const im = w.store.getIdMap(G).?;
            try testing.expect(im.mode == .mmap_backed);
            _ = try w.store.nodes.getOrHydrate(p[0]);
            _ = try w.store.getOutgoingEdgeIdsChecked(p[0]);
            _ = try w.store.getIncomingEdgeIdsChecked(p[0]);
            Refusing.arm(k, all_after);
            const got = if (node) w.store.deleteNodeChecked(p[0]) else w.store.deleteEdgeChecked(p[2]);
            const refused = Refusing.disarm();
            if (refused) refusals += 1;
            const gone = if (got) |_| true else |_| false;
            if (gone != (im.edgeSlot(@as(u128, p[2])) == null)) tally.note(what, k, if (gone) "deleted, and the id map has the edge" else "refused, and the id map lost the edge");
            if (node and gone != (im.nodeSlot(@as(u128, p[0])) == null)) tally.note(what, k, "the id map and the delete differ on the node");
            if (gone) {
                if (node) w.store.createNodeWithId(p[0], &.{"N"}, G) catch |err| tally.note(what, k, @errorName(err));
                w.store.restoreDeletedEdge(p[2], p[0], p[1], "R", G, "default") catch |err| tally.note(what, k, @errorName(err));
            }
            if (try edgesOut(p[0]) != 1) tally.note(what, k, "not one edge");
            if (!refused) break;
        } else return error.SweepDidNotConverge;
        std.debug.print("{s}: {d} refusals\n", .{ what, refusals });
    };
    try testing.expectEqual(0, tally.failures);
}

test "a tenant's read that is refused memory fails, and never answers with fewer rows" {
    graph_store.setTestGlobalStoreAllocator(Refusing.allocator);
    defer graph_store.setTestGlobalStoreAllocator(null);
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    tenant = "acme";
    defer tenant = null;
    try run(false, "CREATE (:RA:RC {k: 1})-[:R {v: 1}]->(:RB {k: 2})");
    var tally = Tally{};
    // The rows, or the one number, each answers.
    const Read = struct { q: []const u8, value: bool = false };
    for ([_]Read{
        .{ .q = "MATCH (n:RA) RETURN n.k" },
        .{ .q = "MATCH (n:RA:RC) RETURN n.k" },
        .{ .q = "MATCH (n) WHERE n.k > 0 RETURN n.k" },
        .{ .q = "MATCH (a:RA)-[r:R]->(b) RETURN b.k" },
        .{ .q = "MATCH ()-[r:R]->() RETURN r.v" },
        .{ .q = "MATCH (b:RB)<-[r]-(a) RETURN a.k" },
        .{ .q = "MATCH (n:RA) RETURN count(n)", .value = true },
        .{ .q = "MATCH (a:RA), (b:RB) RETURN length(shortestPath((a)-[:R*1..3]->(b)))", .value = true },
        .{ .q = "MATCH (a:RA) RETURN COUNT { (a)-[:R*1..3]->(x) }", .value = true },
        .{ .q = "MATCH (a:RA) RETURN COUNT { (a)-[:R]->(x) }", .value = true },
    }) |read| {
        const answer = struct {
            fn of(r: Read) !i64 {
                return if (r.value) run(true, r.q) else @intCast(try rowCount(r.q));
            }
        }.of;
        const want = try answer(read);
        try testing.expect(want > 0);
        var refusals: usize = 0;
        for ([_]bool{ false, true }) |all_after| {
            var n: usize = 0;
            while (true) : (n += 1) {
                Evict.all();
                Refusing.arm(n, all_after);
                const got = answer(read);
                const refused = Refusing.disarm();
                if (got) |v| {
                    if (v != want) tally.note(read.q, n, "answered without the row, and no error");
                } else |err| if (err != error.OutOfMemory) tally.note(read.q, n, @errorName(err));
                if (!refused) break;
                refusals += 1;
            }
        }
        std.debug.print("{s}: {d} refusals\n", .{ read.q, refusals });
        try testing.expect(refusals > 0);
    }
    try testing.expectEqual(0, tally.failures);
}

test "an edge whose stored id cannot be read is not left out, and MERGE makes no second one" {
    graph_store.setTestGlobalStoreAllocator(Refusing.allocator);
    defer graph_store.setTestGlobalStoreAllocator(null);
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const a = try w.store.createNodeWithGraph(&.{"L"}, G);
    const b = try w.store.createNodeWithGraph(&.{"L"}, G);
    // An edge as graph-storage 0.2.23 and older wrote it: its id is a
    // property, not in the adjacency record.
    const id = w.store.reserveNodeId();
    {
        const adapter = graph_store.getGlobalAdapter() orelse return error.NoAdapter;
        const map = w.store.getIdMap(G) orelse return error.NoIdMap;
        const from = map.nodeSlot(a) orelse return error.NoSlot;
        const to = map.nodeSlot(b) orelse return error.NoSlot;
        const slot = try adapter.createEdge(G, from, to, "OLD");
        var buf: [16]u8 = undefined;
        try adapter.setEdgeProperty(G, from, to, slot, graph_store.INTERNAL_EDGE_ID_PROPERTY_KEY, .{ .String = try std.fmt.bufPrint(&buf, "{x}", .{id}) });
        try map.insertEdgeWithSlot(id, slot);
    }
    try w.restart();
    const adapter = graph_store.getGlobalAdapter() orelse return error.NoAdapter;
    var tally = Tally{};
    RefusingAdapter.base = adapter.allocator;
    adapter.allocator = RefusingAdapter.allocator;
    defer adapter.allocator = RefusingAdapter.base;
    const Read = enum { out, in, by_type, merge };
    const Count = struct {
        fn of(s: *graph_store.GraphStore, r: Read, from: u64, to: u64) !usize {
            switch (r) {
                .out => return (try s.getOutgoingEdgeIdsChecked(from)).len,
                .in => return (try s.getIncomingEdgeIdsChecked(to)).len,
                .by_type => {
                    const edges = try s.getEdgesByType(Refusing.allocator, "OLD", null, G);
                    defer Refusing.allocator.free(edges);
                    return edges.len;
                },
                .merge => unreachable,
            }
        }
    };
    for (std.enums.values(Read)) |read| {
        var refusals: usize = 0;
        for ([_]bool{ false, true }) |all_after| {
            var n: usize = 0;
            while (true) : (n += 1) {
                Evict.all();
                Refusing.arm(n, all_after);
                if (read == .merge) {
                    const got = adapter.bulkMergeEdgeWithIdsShardLocked(G, a, b, "OLD", &.{});
                    const refused = Refusing.disarm();
                    if (got) |found| {
                        if (found != id) tally.note("MERGE", n, "answered another edge");
                    } else |err| if (err != error.OutOfMemory) tally.note("MERGE", n, @errorName(err));
                    if (!refused) break;
                } else {
                    const got = Count.of(w.store, read, a, b);
                    const refused = Refusing.disarm();
                    if (got) |count| {
                        if (count != 1) tally.note(@tagName(read), n, "answered without the edge, and no error");
                    } else |err| if (err != error.OutOfMemory) tally.note(@tagName(read), n, @errorName(err));
                    // What was kept of the refused read.
                    if (try Count.of(w.store, read, a, b) != 1) tally.note(@tagName(read), n, "the next read is short too");
                    if (!refused) break;
                }
                refusals += 1;
            }
        }
        std.debug.print("{s}: {d} refusals\n", .{ @tagName(read), refusals });
        try testing.expect(refusals > 0);
        if (try edgesOut(a) != 1) tally.note(@tagName(read), 0, "not one edge there");
    }
    try testing.expectEqual(0, tally.failures);
}

test "a node that a scan returned stays readable when the cache evicts and frees the node" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const x = try w.store.createNodeWithGraph(&.{"L"}, G);
    try w.store.setNodeProperty(x, "s", .{ .String = "some text" });
    const resident = @intFromPtr((try w.store.nodes.getOrHydratePtr(x)).?);
    const p = (try w.store.getNodePtrForScan(x)) orelse return error.NoNode;
    try testing.expect(@intFromPtr(p) != resident);
    Evict.all();
    try testing.expect(w.store.nodes.getPtr(x) == null);
    // What a checkpoint does with the evicted nodes: this one is freed.
    var freed: usize = 0;
    w.store.nodes.reclaimRetiredWhere(@ptrCast(&freed), struct {
        fn pred(ctx: *anyopaque, node: *const graph_store.Node) bool {
            if (!std.mem.eql(u8, node.graph_name, G)) return false;
            @as(*usize, @ptrCast(@alignCast(ctx))).* += 1;
            return true;
        }
    }.pred);
    try testing.expect(freed > 0);
    try testing.expectEqual(x, p.id);
    try testing.expectEqualStrings("L", p.labels[0]);
    try testing.expectEqualStrings(G, p.graph_name);
    try testing.expectEqualStrings("some text", p.properties.get("s").?.String);
}

/// Delete end `end` of `p` as earlier versions did: the engine's record of the
/// node and its id map entry, not those of its edges. Returns its slot.
fn deleteEndOnly(w: *World, p: [3]u64, end: usize) !u64 {
    const slot = w.store.nodeSlotOf(G, p[end]).?;
    try graph_store.getGlobalAdapter().?.deleteNode(G, slot);
    try testing.expect(w.store.getIdMap(G).?.removeNode(@as(u128, p[end])));
    try w.store.deleteNodeNoSaveChecked(p[end]);
    return slot;
}

const Start = enum { live, clean, crashed, rebuilt };

/// Reopen the store. `crashed`: from a copy of its files as they were, without
/// the close; `rebuilt`: without the files that a start loads instead of
/// reading the nodes.
fn reopen(w: *World, how: Start) !void {
    const a = testing.allocator;
    if (how == .crashed) {
        const copy = try std.fmt.allocPrint(a, "{s}/crashed-{d}", .{ std.fs.path.dirname(w.data_dir).?, w.store.reserveNodeId() });
        defer a.free(copy);
        try copyTree(w.data_dir, copy);
        Evict.off();
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        var cwd = std.Io.Dir.cwd();
        try cwd.deleteTree(io(), w.data_dir);
        try copyTree(copy, w.data_dir);
        try cwd.deleteTree(io(), copy);
    }
    if (how == .rebuilt) {
        Evict.off();
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        var gone: usize = 0;
        var dir = try std.Io.Dir.cwd().openDir(io(), w.data_dir, .{ .iterate = true });
        defer dir.close(io());
        var walker = try dir.walk(a);
        defer walker.deinit();
        while (try walker.next(io())) |e| {
            const name = std.fs.path.basename(e.path);
            if (!std.mem.startsWith(u8, name, "idmap") and !std.mem.startsWith(u8, name, "hydration_")) continue;
            const path = try a.dupe(u8, e.path);
            defer a.free(path);
            try dir.deleteFile(io(), path);
            gone += 1;
        }
        try testing.expect(gone > 0);
    }
    if (how == .clean) return w.restart();
    try testing.expect(how != .live);
    w.store = try graph_store.initGlobalStore(a, w.data_dir);
    try w.store.loadFromFile();
    Evict.store = w.store;
}

fn copyTree(from: []const u8, to: []const u8) !void {
    const a = testing.allocator;
    var cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io(), to);
    var src = try cwd.openDir(io(), from, .{ .iterate = true });
    defer src.close(io());
    var dst = try cwd.openDir(io(), to, .{});
    defer dst.close(io());
    var walker = try src.walk(a);
    defer walker.deinit();
    while (try walker.next(io())) |e| switch (e.kind) {
        .directory => try dst.createDirPath(io(), e.path),
        .file => try src.copyFile(e.path, dst, e.path, io(), .{}),
        else => {},
    };
}

/// The edges that G's indexes hold: by id, and by their ends.
fn indexedEdges() !struct { usize, usize } {
    const mg = graph_store.getGlobalAdapter().?.engines.get(G).?;
    var by_id: usize = 0;
    var by_ends: usize = 0;
    for (0..SHARDS) |s| {
        const shard = mg.shardEngineForNode(s);
        try shard.ensureDerivedHydrated();
        by_id += shard.edge_index.count();
        by_ends += shard.edge_exist_index.recordCount();
    }
    return .{ by_id, by_ends };
}

test "DETACH DELETE takes an edge whose other end was deleted without it" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var tally = Tally{};
    var case: usize = 0;
    // An edge that stays: the indexes hold it alone afterwards.
    _ = try pairWithEdge(&w);
    for ([_]Start{ .live, .clean, .rebuilt }) |how| for (0..2) |end| {
        const start = @tagName(how);
        case += 1;
        const p = try pairWithEdge(&w);
        const kept = p[1 - end];
        var buf: [96]u8 = undefined;
        try w.store.setNodeProperty(kept, "stale", .{ .Int = @intCast(case) });
        _ = try w.store.createEdgeWithGraph(p[1 - end], try w.store.createNodeWithGraph(&.{"N"}, G), "R", G);
        _ = try deleteEndOnly(&w, p, end);
        if (how == .live) Evict.all() else try reopen(&w, how);
        // Loads the graph, as the statement does.
        if (try run(true, text(&buf, "MATCH (n {stale: $}) RETURN count(n)", case)) != 1) tally.note(start, end, "the node is not there to begin with");
        const incident = (try w.store.getOutgoingEdgeIdsChecked(kept)).len + (try w.store.getIncomingEdgeIdsChecked(kept)).len;
        if (incident != 2) tally.note(start, end, "the stale edge is not there to begin with");
        run(false, text(&buf, "MATCH (n {stale: $}) DETACH DELETE n", case)) catch |err| {
            tally.note(start, end, @errorName(err));
            continue;
        };
        for ([_][]const u8{ "live", "after a crash", "after a restart" }, 0..) |when, i| {
            if (i > 0) try reopen(&w, if (i == 1) .crashed else .clean);
            if (try run(true, text(&buf, "MATCH (n {stale: $}) RETURN count(n)", case)) != 0) tally.note(start, end, when);
            if (try run(true, "MATCH (:N)-[r:R]->(:N) RETURN count(r)") != 1) tally.note(start, end, "MATCH counts the edges wrong");
            const by_id, const by_ends = try indexedEdges();
            if (by_id != 1 or by_ends != 1) {
                var out: [96]u8 = undefined;
                tally.note(start, end, try std.fmt.bufPrint(&out, "{s} the indexes hold {d} and {d} edges, not 1", .{ when, by_id, by_ends }));
            }
        }
    };
    // Damage is no proof: the other end's record is empty.
    const p = try pairWithEdge(&w);
    try w.store.setNodeProperty(p[0], "stale", .{ .Int = 99 });
    const slot = try deleteEndOnly(&w, p, 1);
    const nodes = &graph_store.getGlobalAdapter().?.engines.get(G).?.shardEngineForNode(slot).node_store;
    try nodes.putNode(slot, std.mem.zeroes(@TypeOf((try nodes.getRawSlot(slot)).?)));
    Evict.all();
    try testing.expectError(error.IncidentEdgeUnresolvable, run(false, "MATCH (n {stale: 99}) DETACH DELETE n"));
    try testing.expectEqual(1, try run(true, "MATCH (n {stale: 99}) RETURN count(n)"));
    try testing.expectEqual(0, tally.failures);
}

test "an aborted delete of an edge without its source leaves the edge" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const p = try pairWithEdge(&w);
    const from = try deleteEndOnly(&w, p, 0);
    try w.restart();
    const adapter = graph_store.getGlobalAdapter().?;
    const slot = w.store.getIdMap(G).?.edgeSlot(@as(u128, p[2])).?;
    const to = w.store.nodeSlotOf(G, p[1]).?;
    var txn: adapter_mod.StatementTxn = undefined;
    try adapter.beginStatementTxnForShard(G, from % SHARDS, &txn);
    try adapter.deleteEdgeWithoutEnd(G, slot);
    txn.discard();
    const in = try adapter.getIncomingEdges(G, to, testing.allocator);
    defer testing.allocator.free(in);
    try testing.expectEqual(1, in.len);
    const by_id, const by_ends = try indexedEdges();
    try testing.expectEqual(by_id, by_ends);
    // The graph still takes writes.
    try run(false, "CREATE (:After)");
}

/// Cancels the statement at its k-th lookup or deleted edge.
const Cancel = struct {
    var flag: std.atomic.Value(bool) = .init(false);
    var left: usize = 0;
    var store: *graph_store.GraphStore = undefined;
    var edges_before: usize = 0;
    /// The delete had taken edges when it was cancelled.
    var midway = false;
    var lookups: usize = 0;

    fn on(s: *graph_store.GraphStore, k: usize) void {
        store = s;
        edges_before = s.getIdMap(G).?.edgeCount();
        left = k;
        midway = false;
        lookups = 0;
        flag.store(false, .release);
        node_cache.test_after_lookup = &hook;
        statement_undo.test_after_edge_delete = &hook;
    }

    fn off() void {
        node_cache.test_after_lookup = null;
        statement_undo.test_after_edge_delete = null;
    }

    fn hook(_: u64) void {
        lookups += 1;
        if (flag.load(.acquire)) return;
        if (left > 0) {
            left -= 1;
            return;
        }
        midway = store.getIdMap(G).?.edgeCount() < edges_before;
        flag.store(true, .release);
    }
};

fn hubWithEdges(w: *World, id: u64, label: []const u8, spokes: usize) !void {
    try w.store.createNodeWithId(id, &.{label}, G);
    for (0..spokes) |i| {
        const other = try w.store.createNodeWithGraph(&.{"N"}, G);
        _ = try w.store.createEdgeWithGraph(if (i % 2 == 0) id else other, if (i % 2 == 0) other else id, "R", G);
    }
    _ = try w.store.createEdgeWithGraph(id, id, "R", G);
}

/// `node`'s delete as a statement: by its text, or the store's own.
fn deleteAsStatement(w: *World, node: u64, query: ?[]const u8) anyerror!void {
    if (query) |q| return run(false, q);
    execution.beginStatementScope(true);
    var scope = geode.write_budget.Scope.init();
    geode.write_budget.beginScope(&scope);
    const r = w.store.deleteNodeChecked(node);
    geode.write_budget.endScope(&scope);
    const catalog = try execution.ensureCatalogInstance(testing.allocator);
    return if (r) |_| execution.endStatementSucceeded(true, catalog) else |err| execution.endStatementFailed(true, err);
}

test "a cancelled delete of a node with edges stops, and leaves the node and its edges" {
    const read_budget = geode.read_budget;
    const write_budget = geode.write_budget;
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var tally = Tally{};
    const spokes = 16;
    const hub = w.store.reserveNodeId();
    try hubWithEdges(&w, hub, "Hub", spokes);
    const edges = spokes + 1;
    read_budget.setWatchdogCancelSource(&Cancel.flag);
    defer read_budget.setWatchdogCancelSource(null);
    for ([_][]const u8{ "MATCH (n:Hub) DETACH DELETE n", "the store's delete in a statement" }, 0..) |what, i| {
        var cancelled: usize = 0;
        var midway: usize = 0;
        // How many lookups an uncancelled delete of such a node makes.
        const twin = w.store.reserveNodeId();
        try hubWithEdges(&w, twin, "Twin", spokes);
        Cancel.on(w.store, std.math.maxInt(usize));
        try deleteAsStatement(&w, twin, if (i == 0) "MATCH (n:Twin) DETACH DELETE n" else null);
        Cancel.off();
        const lookups = Cancel.lookups;
        var k: usize = 0;
        while (k < 2 * lookups) : (k += @max(1, lookups / 24)) {
            Cancel.on(w.store, k);
            const got = deleteAsStatement(&w, hub, if (i == 0) what else null);
            Cancel.off();
            const fired = Cancel.flag.load(.acquire);
            Cancel.flag.store(false, .release);
            if (got) |_| {
                if (!fired) break;
                if (Cancel.midway) {
                    // Only a flag set after the last edge may come too late.
                    if (w.store.getIdMap(G).?.edgeCount() != 0) return error.DeletedWithoutItsEdges;
                }
                if (cancelled == 0 and k > 0) {
                    tally.note(what, k, "cancelled, and ran to its end");
                    return error.NotCancellable;
                }
                break;
            } else |err| if (err != error.WriteQueryCancelled) tally.note(what, k, @errorName(err));
            cancelled += 1;
            if (Cancel.midway) midway += 1;
            if (try run(true, "MATCH (n:Hub) RETURN count(n)") != 1) tally.note(what, k, "the node is gone");
            if (try run(true, "MATCH (:Hub)-[r:R]->() RETURN count(r)") != spokes / 2 + 1) tally.note(what, k, "edges out are gone");
            if (try run(true, "MATCH (:Hub)<-[r:R]-() RETURN count(r)") != spokes / 2 + 1) tally.note(what, k, "edges in are gone");
            if (w.store.getIdMap(G).?.edgeCount() != edges) tally.note(what, k, "the id map differs");
        }
        std.debug.print("{s}: cancelled {d} times, {d} of them after an edge was deleted\n", .{ what, cancelled, midway });
        if (midway == 0) tally.note(what, 0, "never cancelled between two edges");
        if (i == 0) {
            // Whole again for the second round.
            try hubWithEdges(&w, hub, "Hub", spokes);
            try w.restart();
        }
    }
    // Without an undo there is nothing to go back to: it is not cancelled.
    const p = try pairWithEdge(&w);
    Cancel.flag.store(true, .release);
    var scope = write_budget.Scope.init();
    write_budget.beginScope(&scope);
    const got = w.store.deleteNodeChecked(p[0]);
    write_budget.endScope(&scope);
    Cancel.flag.store(false, .release);
    try got;
    try testing.expect(w.store.getNodePtr(p[0]) == null);
    try testing.expectEqual(0, tally.failures);
}
