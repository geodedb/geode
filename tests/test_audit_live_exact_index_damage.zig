// A damaged exact property index is rebuilt, never trusted.
//
// `prop_exact.idx` and `prop_rev.idx` were written in place, not synced, and
// carried no checksum: a file whose header matched the store was loaded
// whatever its entries said. The UNIQUE check, MERGE on several properties
// and MERGE on a fractional number take a value the index lacks as proof that
// no node holds it, so one changed byte let a second node in.
//
// Real on-disk store and restart, really damaged files, no mocks.
//
// CANARY: REQ=REQ-AUDIT-LIVE-EXACT-INDEX-DAMAGE; FEATURE="ExactPropertyIndex"; ASPECT=DamagedFileRebuilt; STATUS=TESTED; TEST=tests/test_audit_live_exact_index_damage.zig; OWNER=storage; UPDATED=2026-12-24

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const gsa = geode.graph_storage_adapter;
const execution = geode.execution;
const graph_store = geode.graph_store;
const index_manager = geode.index_manager;
const PropKV = gsa.StorageAdapter.PropKV;

const G = graph_store.DEFAULT_GRAPH_NAME;
const nodes = 300;

const Damage = enum {
    none,
    /// One byte of the hash of the property `id`'s first value.
    flipped_byte,
    /// Everything from the second page on, as blocks never written.
    zeroed_tail,
};

const Session = struct {
    tmp: testing.TmpDir,
    path: []u8,
    arena: std.heap.ArenaAllocator,
    state: execution.SessionState,
    ctx: execution.ExecutionContext,

    fn init(self: *Session) !void {
        self.tmp = testing.tmpDir(.{ .iterate = true });
        self.path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{&self.tmp.sub_path});
        self.arena = .init(testing.allocator);
        shut();
        try self.open();
        _ = try graph_store.getGlobalAdapter().?.getOrCreateGraph(G);
    }

    fn open(self: *Session) !void {
        _ = try graph_store.initGlobalStore(testing.allocator, self.path);
        self.state = .init(testing.allocator);
        self.ctx = .{ .catalog = try execution.ensureCatalogInstance(testing.allocator) };
    }

    fn shut() void {
        execution.cleanupCatalogInstance();
        index_manager.cleanupGlobalIndexManager();
        graph_store.deinitGlobalStore();
    }

    fn deinit(self: *Session) void {
        self.state.deinit();
        shut();
        graph_store.setDataDirOverride(testing.allocator, null);
        self.arena.deinit();
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    /// Stops cleanly, damages `file` of the graph and starts again. The
    /// control must have loaded the file, or a test shows nothing.
    fn restart(self: *Session, file: []const u8, damage: Damage) !void {
        self.state.deinit();
        shut();
        try harm(self.tmp.dir, file, damage);
        gsa.resetExactIndexPersistCountersForTesting();
        try self.open();
        _ = try graph_store.getGlobalAdapter().?.getOrCreateGraph(G);
        const loaded = gsa.getExactIndexReloadedForTesting() != 0;
        if (damage == .none) try testing.expect(loaded);
        if (damage != .none and loaded) std.debug.print("{s} ({s}) was loaded\n", .{ file, @tagName(damage) });
        // As any server has read before its first write.
        try testing.expectEqual(@as(i64, nodes), try self.int("MATCH (n:T) RETURN count(n)"));
    }

    fn exec(self: *Session, query: []const u8) !execution.ExecutionResult {
        const adapter = graph_store.getGlobalAdapter().?;
        const mg = try adapter.acquireGraphWriteLock(G);
        defer adapter.releaseGraphWriteLock(mg);
        self.ctx.session_state = &self.state;
        const aa = self.arena.allocator();
        var parsed = try geode.parseGql(query, aa);
        defer parsed.deinit();
        const prev = execution.pushActiveContext(&self.ctx);
        defer execution.popActiveContext(prev);
        return execution.executeStatementWithContext(aa, parsed.program.statements[0], self.ctx);
    }

    fn int(self: *Session, query: []const u8) !i64 {
        const r = try self.exec(query);
        if (r.rows.len != 1) return error.UnexpectedRows;
        return switch (r.rows[0][0]) {
            .Int => |i| i,
            else => error.UnexpectedValue,
        };
    }

    fn fmt(self: *Session, comptime f: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), f, args);
    }

    /// `nodes` nodes, each value of `id`, of `r` and of the pair `a`, `b` once.
    fn fill(self: *Session) !void {
        for (0..nodes) |i| _ = try self.exec(try self.fmt("CREATE (:T {{id: {d}, r: {d}.5, a: {d}, b: 'b{d}'}})", .{ i, i, i % 10, i }));
    }
};

/// Damages the largest file named `name` below `dir`.
fn harm(dir: std.Io.Dir, name: []const u8, damage: Damage) !void {
    const io = testing.io;
    var walker = try dir.walk(testing.allocator);
    defer walker.deinit();
    var best: ?[]u8 = null;
    defer if (best) |b| testing.allocator.free(b);
    var size: u64 = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.eql(u8, entry.basename, name)) continue;
        const st = try dir.statFile(io, entry.path, .{});
        if (st.size <= size) continue;
        size = st.size;
        if (best) |b| testing.allocator.free(b);
        best = try testing.allocator.dupe(u8, entry.path);
    }
    if (size <= 2 * 4096) return error.IndexFileTooSmall;
    const bytes = try dir.readFileAlloc(io, best.?, testing.allocator, .unlimited);
    defer testing.allocator.free(bytes);
    switch (damage) {
        .none => return,
        .flipped_byte => {
            const key = [_]u8{ 2, 0, 0, 0, 'i', 'd' };
            const at = std.mem.indexOf(u8, bytes, &key) orelse return error.KeyNotInFile;
            bytes[at + key.len] ^= 0x10;
        },
        .zeroed_tail => @memset(bytes[4096..], 0),
    }
    var f = try dir.openFile(io, best.?, .{ .mode = .read_write });
    defer f.close(io);
    try f.writePositionalAll(io, bytes, 0);
}

fn uniqueHolds(damage: Damage) !void {
    var s: Session = undefined;
    try s.init();
    defer s.deinit();
    _ = try s.exec("CREATE CONSTRAINT t_id FOR (n:T) REQUIRE n.id IS UNIQUE");
    try s.fill();
    try s.restart("prop_exact.idx", damage);
    var second: usize = 0;
    for (0..nodes) |i| {
        if (s.exec(try s.fmt("CREATE (:T {{id: {d}}})", .{i}))) |_| second += 1 else |err| try testing.expectEqual(error.UniqueConstraintViolation, err);
    }
    try testing.expectEqual(@as(usize, 0), second);
    try testing.expectEqual(@as(i64, nodes), try s.int("MATCH (n:T) RETURN count(n)"));
}

test "UNIQUE refuses every taken value after a restart" {
    try uniqueHolds(.none);
}
test "UNIQUE refuses every taken value after a byte of the exact index changed" {
    try uniqueHolds(.flipped_byte);
}
test "UNIQUE refuses every taken value after blocks of the exact index were lost" {
    try uniqueHolds(.zeroed_tail);
}

/// The server's MERGE path (`bulkMergeNodeWithReservedIdMultiProp`) and the
/// executor's, for every node: on a pair of properties, on a fraction.
fn mergeFinds(comptime by: enum { pair, fraction }, through: enum { server, executor }, damage: Damage) !void {
    var s: Session = undefined;
    try s.init();
    defer s.deinit();
    try s.fill();
    try s.restart("prop_exact.idx", damage);
    const adapter = graph_store.getGlobalAdapter().?;
    for (0..nodes) |i| switch (through) {
        .executor => _ = try s.exec(switch (by) {
            .pair => try s.fmt("MERGE (n:T {{a: {d}, b: 'b{d}'}})", .{ i % 10, i }),
            .fraction => try s.fmt("MERGE (n:T {{r: {d}.5}})", .{i}),
        }),
        .server => {
            const frac = @as(f64, @floatFromInt(i)) + 0.5;
            const id = graph_store.getCurrentGlobalStore().?.reserveNodeId();
            _ = switch (by) {
                .pair => try adapter.bulkMergeNodeWithReservedIdMultiProp(G, id, "T", &[_]PropKV{
                    .{ .key = "a", .value = .{ .Int = @intCast(i % 10) } },
                    .{ .key = "b", .value = .{ .String = try s.fmt("b{d}", .{i}) } },
                }, &.{}, false),
                .fraction => try adapter.bulkMergeNodeWithReservedId(G, id, "T", "r", .{ .Float = frac }, &.{}, false),
            };
        },
    };
    try testing.expectEqual(@as(i64, nodes), try s.int("MATCH (n:T) RETURN count(n)"));
}

test "the server's MERGE finds every node after a restart" {
    try mergeFinds(.pair, .server, .none);
    try mergeFinds(.fraction, .server, .none);
}
test "the server's MERGE on two properties finds every node after blocks of the exact index were lost" {
    try mergeFinds(.pair, .server, .zeroed_tail);
}
test "the server's MERGE on a fraction finds every node after blocks of the exact index were lost" {
    try mergeFinds(.fraction, .server, .zeroed_tail);
}
test "the executor's MERGE on two properties finds every node after blocks of the exact index were lost" {
    try mergeFinds(.pair, .executor, .zeroed_tail);
}
test "the executor's MERGE on a fraction finds every node after blocks of the exact index were lost" {
    try mergeFinds(.fraction, .executor, .zeroed_tail);
}

fn readsFind(damage: Damage) !void {
    var s: Session = undefined;
    try s.init();
    defer s.deinit();
    try s.fill();
    try s.restart("prop_exact.idx", damage);
    var missed: usize = 0;
    for (0..nodes) |i| {
        if (try s.int(try s.fmt("MATCH (n:T {{r: {d}.5}}) RETURN count(n)", .{i})) != 1) missed += 1;
    }
    try testing.expectEqual(@as(usize, 0), missed);
    try testing.expectEqual(@as(i64, nodes), try s.int("MATCH (n:T) RETURN count(DISTINCT n.id)"));
}

test "reads find every value after a restart" {
    try readsFind(.none);
}
test "reads find every value after blocks of the exact index were lost" {
    try readsFind(.zeroed_tail);
}

/// How many nodes the index lists per value of `grp`, as GROUP BY and
/// DISTINCT read it: sorted counts.
fn groupSizes(adapter: *gsa.StorageAdapter) ![]u64 {
    const sums = while (true) {
        break adapter.collectPropertyPostingSummaries("rev", "T", "grp", testing.allocator) catch |err| switch (err) {
            error.ExactIndexBusy => {
                testing.io.sleep(.fromMilliseconds(5), .awake) catch {};
                continue;
            },
            else => return err,
        };
    };
    defer testing.allocator.free(sums);
    const sizes = try testing.allocator.alloc(u64, sums.len);
    for (sums, sizes) |s, *out| out.* = s.count;
    std.mem.sort(u64, sizes, {}, std.sort.asc(u64));
    return sizes;
}

fn groupsAfterCrash(damage: Damage) !void {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer testing.allocator.free(path);
    {
        const adapter = try gsa.StorageAdapter.init(testing.allocator, path, .{ .page_size = 4096, .buffer_pool_pages = 64 });
        var ids: [nodes]u64 = undefined;
        for (&ids) |*id| {
            id.* = try adapter.createNode("rev", &.{"T"});
            try adapter.setNodeProperty("rev", id.*, "grp", .{ .Int = 1 });
        }
        try adapter.checkpointAll();
        // Committed after the index was saved: every node changes its group.
        for (ids) |id| try adapter.setNodeProperty("rev", id, "grp", .{ .Int = 2 });
        adapter.simulateCrashForTesting();
    }
    try harm(tmp.dir, "prop_rev.idx", damage);
    gsa.resetExactIndexReconcileCountersForTesting();
    const adapter = try gsa.StorageAdapter.init(testing.allocator, path, .{ .page_size = 4096, .buffer_pool_pages = 64 });
    defer adapter.deinit();
    _ = try adapter.getOrCreateGraph("rev");
    const reconciled = gsa.getExactIndexReconciledForTesting();
    if (damage == .none) try testing.expectEqual(@as(u64, 1), reconciled);
    if (damage != .none and reconciled != 0) std.debug.print("prop_rev.idx ({s}) was used\n", .{@tagName(damage)});
    const sizes = try groupSizes(adapter);
    defer testing.allocator.free(sizes);
    try testing.expectEqualSlices(u64, &.{nodes}, sizes);
}

test "groups are right after a crash" {
    try groupsAfterCrash(.none);
}
test "groups are right after a crash that lost blocks of the reverse index" {
    try groupsAfterCrash(.zeroed_tail);
}
