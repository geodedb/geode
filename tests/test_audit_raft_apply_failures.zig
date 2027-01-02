// Audit 2026-12-22, round 2: a committed Raft entry that one node cannot
// write must fail its apply (the node then pauses at it), never pass for
// applied. Every case goes through the real `raft_apply.applyCommand` on a
// store with a data directory.
//
// C1: a property REMOVE whose engine write failed was only logged.
// C2: "not found" also meant "could not look": a node not read back since a
//     restart, and every node of a quarantined or unbuilt graph, passed for
//     deleted, so deletes, label changes, SETs and edge creates were skipped.
// I4: an idempotency key that could not be tracked was freed while the table
//     still held it.
// I5: a graph open that failed for a passing reason was refused until a
//     restart.
// M2: a create replayed after a restart wrote its edge a second time.
//
// CANARY: REQ=REQ-AUDIT-C1-APPLY-WRITE-FAILS; FEATURE="DistributedCluster"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_raft_apply_failures.zig; OWNER=distributed; UPDATED=2026-12-22

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const logging = @import("logging");
const test_scratch = @import("test_scratch.zig");
const Fault = @import("fault_allocator.zig").Fault;

const graph_store = geode.graph_store;
const GraphStore = graph_store.GraphStore;
const PropertyValue = graph_store.PropertyValue;
const raft_apply = geode.distributed.raft_apply;
const cr = geode.distributed.cluster_replication;
const Command = geode.distributed.raft_consensus.Command;

const G = "gapply";
const H = "gother";

var fault: Fault = .{};

/// A node's store, restartable on its data directory.
const Env = struct {
    root: test_scratch.ScratchDir,
    dir: []u8,
    st: *GraphStore,
    index: u64 = 100,

    fn init(self: *Env) !void {
        logging.init(.{ .level = .fatal });
        logging.setLevel(.fatal);
        self.root = try test_scratch.ScratchDir.create("audit-raft-apply");
        errdefer self.root.remove();
        self.dir = try std.fmt.allocPrint(testing.allocator, "{s}/data", .{self.root.path()});
        self.index = 100;
        try self.open();
        try self.st.createGraph(G);
        try self.st.createGraph(H);
    }

    fn open(self: *Env) !void {
        self.st = try graph_store.initGlobalStore(testing.allocator, self.dir);
        fault.use(self.st, graph_store.getGlobalAdapter().?);
        try self.st.loadFromFile();
        raft_apply.setGlobalStore(self.st);
    }

    fn close() void {
        raft_apply.resetGlobalStore();
        geode.execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
    }

    fn restart(self: *Env) !void {
        try self.st.saveToFile();
        close();
        try self.open();
    }

    fn deinit(self: *Env) void {
        graph_store.setAdapterWriteFaultForTesting(.none, 0);
        close();
        graph_store.setDataDirOverride(testing.allocator, null);
        testing.allocator.free(self.dir);
        self.root.remove();
    }

    fn applyAt(self: *Env, kind: @FieldType(geode.distributed.raft_consensus.GraphMutation, "mutation_type"), data: []const u8, index: u64) !void {
        const cmd: Command = .{ .graph_mutation = .{ .graph = G, .mutation_type = kind, .data = data, .txn_id = null } };
        testing.allocator.free(try raft_apply.applyCommand(testing.allocator, self.st, cmd, index));
    }

    /// Two linked nodes, each `:A {k: 1, t: 'x'}`; their ids and the edge's.
    fn seed(self: *Env, graph: []const u8) !Seeded {
        const a = testing.allocator;
        const props = [_]cr.Prop{ .{ .key = "k", .value = .{ .Int = 1 } }, .{ .key = "t", .value = .{ .String = "x" } } };
        const data = try cr.serializeMultiCreate(a, graph, &.{
            .{ .labels = &.{"A"}, .props = &props },
            .{ .labels = &.{"A"}, .props = &props },
        }, &.{.{ .from = .{ .position = 0 }, .to = .{ .position = 1 }, .edge_type = "R", .props = &.{} }});
        defer a.free(data);
        self.index += 1;
        try self.applyAt(.create, data, self.index);
        const first = cr.deriveMultiNodeId(self.index, 0);
        return .{ .a = first, .b = first + 1, .e = first + cr.MAX_MULTI_NODES };
    }
};

const Seeded = struct { a: u64, b: u64, e: u64 };

const Op = enum { set, remove, add_label, remove_label, delete, link, merge };

fn mutationOf(op: Op) @FieldType(geode.distributed.raft_consensus.GraphMutation, "mutation_type") {
    return switch (op) {
        .set, .remove, .add_label, .remove_label => .update,
        .delete => .delete,
        .link => .create,
        .merge => .merge,
    };
}

/// `op` on node `s.a` (a delete also takes its edge; a link adds an edge b -> a).
fn payload(op: Op, graph: []const u8, s: Seeded) ![]u8 {
    const a = testing.allocator;
    return switch (op) {
        .set => cr.serializeUpdate(a, graph, &.{.{ .node_id = s.a, .set_props = &.{.{ .key = "k", .value = .{ .Int = 2 } }} }}),
        .remove => cr.serializeUpdate(a, graph, &.{.{ .node_id = s.a, .remove_props = &.{"k"} }}),
        .add_label => cr.serializeUpdate(a, graph, &.{.{ .node_id = s.a, .add_labels = &.{"B"} }}),
        .remove_label => cr.serializeUpdate(a, graph, &.{.{ .node_id = s.a, .remove_labels = &.{"A"} }}),
        .delete => cr.serializeDelete(a, graph, &.{s.e}, &.{s.a}),
        .link => cr.serializeMultiCreate(a, graph, &.{}, &.{.{ .from = .{ .absolute_id = s.b }, .to = .{ .absolute_id = s.a }, .edge_type = "R2", .props = &.{} }}),
        .merge => cr.serializeMerge(a, graph, s.a, &.{.{ .key = "k", .value = .{ .Int = 2 } }}),
    };
}

/// Is `op`'s effect on `s.a` in the store?
fn done(st: *GraphStore, op: Op, graph: []const u8, s: Seeded) !bool {
    st.ensureGraphHydrated(graph);
    if (op == .delete) return !(try st.nodeExistsForUndo(s.a)) and !(try st.edgeExistsForUndo(s.e));
    const node = (try st.getNodePtrHydratedChecked(s.a)) orelse return error.NodeMissing;
    switch (op) {
        .set, .merge => return (node.properties.get("k") orelse return false).Int == 2,
        .remove => return node.properties.get("k") == null,
        .add_label => return hasLabel(node.labels, "B"),
        .remove_label => return !hasLabel(node.labels, "A"),
        .link => return (try st.getOutgoingEdgeIdsChecked(s.b)).len == 1,
        .delete => unreachable,
    }
}

fn hasLabel(labels: []const []const u8, want: []const u8) bool {
    for (labels) |l| if (std.mem.eql(u8, l, want)) return true;
    return false;
}

test "C1: a write the storage engine refuses fails the entry, and its retry makes it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const Case = struct { op: Op, fault: graph_store.AdapterWriteFault };
    var silent: usize = 0;
    for ([_]Case{
        .{ .op = .remove, .fault = .remove_node_property },
        .{ .op = .set, .fault = .set_node_property },
        .{ .op = .merge, .fault = .set_node_property },
        .{ .op = .add_label, .fault = .add_node_label },
        .{ .op = .remove_label, .fault = .remove_node_label },
        .{ .op = .delete, .fault = .delete_edge },
        .{ .op = .delete, .fault = .delete_node },
        .{ .op = .link, .fault = .create_edge },
    }) |c| {
        errdefer std.debug.print("case {s} with fault {s}\n", .{ @tagName(c.op), @tagName(c.fault) });
        const s = try env.seed(G);
        const data = try payload(c.op, G, s);
        defer testing.allocator.free(data);
        env.index += 1;
        graph_store.setAdapterWriteFaultForTesting(c.fault, 0);
        if (env.applyAt(mutationOf(c.op), data, env.index)) |_| {
            std.debug.print("{s}: the engine refused the write and the entry counts as applied\n", .{@tagName(c.op)});
            silent += 1;
        } else |err| try testing.expectEqual(error.InjectedAdapterFault, err);
        graph_store.setAdapterWriteFaultForTesting(.none, 0);
        try testing.expect(!try done(env.st, c.op, G, s));
        // The nodes of a delete are not touched while one of its edges stays:
        // a node deleted under its edge leaves the edge at the other end, and
        // the retry finds neither to delete.
        if (c.fault == .delete_edge) {
            try testing.expect(try env.st.nodeExistsForUndo(s.a));
            try testing.expect(try env.st.edgeExistsForUndo(s.e));
        }
        try env.applyAt(mutationOf(c.op), data, env.index);
        try testing.expect(try done(env.st, c.op, G, s));
        if (c.op == .delete) try testing.expectEqual(@as(usize, 0), (try env.st.getIncomingEdgeIdsChecked(s.b)).len);
    }
    try testing.expectEqual(@as(usize, 0), silent);
}

test "C2 (third review): a delete that runs out of memory at any point leaves no edge without its node" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    var dangling: usize = 0;
    var failed: usize = 0;
    var s: Seeded = undefined;
    for (0..64) |at| {
        s = try env.seed(G);
        const data = try payload(.delete, G, s);
        defer a.free(data);
        env.index += 1;
        fault.arm(at, false);
        const got = env.applyAt(.delete, data, env.index);
        fault.armed = false;
        if (got) |_| {} else |err| {
            errdefer std.debug.print("allocation {d}: {s}\n", .{ at, @errorName(err) });
            failed += 1;
            // An entry that failed may have deleted the edge, never the node alone.
            if (!try env.st.nodeExistsForUndo(s.a)) try testing.expect(!try env.st.edgeExistsForUndo(s.e));
            try env.applyAt(.delete, data, env.index);
        }
        if (!try done(env.st, .delete, G, s) or (try env.st.getIncomingEdgeIdsChecked(s.b)).len != 0) {
            std.debug.print("allocation {d}: the retry left the edge at the other end\n", .{at});
            dangling += 1;
        }
        if (!fault.hit) break;
    } else return error.NeverSucceeded;
    try testing.expect(failed > 0);
    try testing.expectEqual(@as(usize, 0), dangling);
}

test "C2 (third review): a decided transaction whose write failed is written by the retry" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    const txn = geode.distributed.txn_coordinator;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const s = try env.seed(G);
    var coord = try txn.TxnCoordinator.init(a, env.st);
    defer coord.deinit();
    raft_apply.setGlobalTxnCoordinator(&coord);
    defer raft_apply.resetGlobalTxnCoordinator();
    const write_set = try txn.serializeWriteSet(a, &.{.{ .node_op = .{ .op_type = .update, .node_id = s.a, .graph = G, .props = &.{.{ .key = "k", .value = .{ .Int = 2 } }} } }});
    defer a.free(write_set);
    a.free(try raft_apply.applyCommand(a, env.st, .{ .txn_prepare = .{ .xid = 5, .shard_id = 0, .write_set = write_set, .metadata = "" } }, 900));
    const decide: Command = .{ .txn_decide = .{ .xid = 5, .commit = true } };
    graph_store.setAdapterWriteFaultForTesting(.set_node_property, 0);
    try testing.expectError(error.InjectedAdapterFault, raft_apply.applyCommand(a, env.st, decide, 901));
    graph_store.setAdapterWriteFaultForTesting(.none, 0);
    a.free(try raft_apply.applyCommand(a, env.st, decide, 901));
    try testing.expect(try done(env.st, .set, G, s));
    try testing.expect(!coord.prepared_txns.contains(5));
}

test "C2: an entry on a node not read back since the restart is applied" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    var skipped: usize = 0;
    for (std.enums.values(Op)) |op| {
        const s = try env.seed(G);
        try env.restart();
        env.st.ensureGraphHydrated(G);
        // Cold: known to the IdMap, its body not resident.
        try testing.expect(env.st.nodeSlotOf(G, s.a) != null);
        try testing.expect(env.st.getNodePtr(s.a) == null);
        const data = try payload(op, G, s);
        defer testing.allocator.free(data);
        env.index += 1;
        try env.applyAt(mutationOf(op), data, env.index);
        if (!try done(env.st, op, G, s)) {
            std.debug.print("{s}: skipped on a cold node\n", .{@tagName(op)});
            skipped += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), skipped);
}

const io = std.Io.Threaded.global_single_threaded.io();
const PAGE_SIZE: u64 = 8192;

fn copyTree(src: []const u8, dst: []const u8) !void {
    const a = testing.allocator;
    var d = try std.Io.Dir.cwd().openDir(io, src, .{ .iterate = true });
    defer d.close(io);
    try std.Io.Dir.cwd().createDirPath(io, dst);
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (std.mem.eql(u8, e.name, ".geode.lock")) continue;
        const s = try std.fmt.allocPrint(a, "{s}/{s}", .{ src, e.name });
        defer a.free(s);
        const t = try std.fmt.allocPrint(a, "{s}/{s}", .{ dst, e.name });
        defer a.free(t);
        switch (e.kind) {
            .directory => try copyTree(s, t),
            .file => try std.Io.Dir.copyFile(std.Io.Dir.cwd(), s, std.Io.Dir.cwd(), t, io, .{}),
            else => {},
        }
    }
}

/// Zero every written node page of the graph in `graph_dir` and remove its
/// derived files, so that its next first touch finds the damage
/// (test_sonny6528_quarantine_in_process.zig).
fn damage(graph_dir: []const u8) !usize {
    var dir = try std.Io.Dir.cwd().openDir(io, graph_dir, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(testing.allocator);
    defer walker.deinit();
    var zeroed: usize = 0;
    var derived: std.ArrayList([]u8) = .empty;
    defer {
        for (derived.items) |p| testing.allocator.free(p);
        derived.deinit(testing.allocator);
    }
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.eql(u8, entry.basename, "labels.idx")) {
            var file = try entry.dir.openFile(io, entry.basename, .{ .mode = .read_write });
            defer file.close(io);
            try file.setLength(io, 0);
        } else if (std.mem.endsWith(u8, entry.basename, ".snap") or std.mem.eql(u8, entry.basename, "idmap.snapshot")) {
            try derived.append(testing.allocator, try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ graph_dir, entry.path }));
        } else if (std.mem.eql(u8, entry.basename, "nodes.store")) {
            var file = try entry.dir.openFile(io, entry.basename, .{ .mode = .read_write });
            defer file.close(io);
            const len = try file.length(io);
            var page: u64 = 0;
            while ((page + 1) * PAGE_SIZE <= len) : (page += 1) {
                var header: [32]u8 = undefined;
                _ = try file.readPositionalAll(io, &header, page * PAGE_SIZE);
                if (std.mem.allEqual(u8, &header, 0)) continue;
                const zeros = [_]u8{0} ** PAGE_SIZE;
                try file.writePositionalAll(io, &zeros, page * PAGE_SIZE);
                zeroed += 1;
            }
        }
    }
    for (derived.items) |p| try std.Io.Dir.cwd().deleteFile(io, p);
    return zeroed;
}

test "C2: an entry on a quarantined graph fails, alone or in a batch, and is applied by a restart on a sound store" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const seeded = [_]Seeded{ try env.seed(G), try env.seed(H) };
    const uuids = [_][16]u8{ GraphStore.getGraphUuid(G).?, GraphStore.getGraphUuid(H).? };
    try env.st.saveToFile();
    Env.close();
    const sound = env.dir;
    defer {
        a.free(env.dir);
        env.dir = sound;
    }
    env.dir = try a.dupe(u8, sound);

    var passed: usize = 0;
    var round: usize = 0;
    for ([_][]const u8{ G, H }, seeded, uuids) |graph, s, uuid| {
        for (std.enums.values(Op)) |op| {
            const data = try payload(op, graph, s);
            defer a.free(data);
            // A batch for G: its first entry is good, its second writes `graph`.
            const good = try cr.serializeNodeCreate(a, G, &.{"Good"}, &.{});
            defer a.free(good);
            const batch = try cr.serializeBatch(a, null, &.{
                .{ .mutation = .create, .graph = G, .data = good },
                .{ .mutation = @enumFromInt(@intFromEnum(mutationOf(op))), .graph = graph, .data = data },
            });
            defer a.free(batch);

            for ([_]bool{ true, false }) |damaged| {
                round += 1;
                a.free(env.dir);
                env.dir = try std.fmt.allocPrint(a, "{s}-{d}", .{ sound, round });
                try copyTree(sound, env.dir);
                if (damaged) {
                    const graph_dir = try std.fmt.allocPrint(a, "{s}/{x}", .{ env.dir, uuid });
                    defer a.free(graph_dir);
                    try testing.expect(try damage(graph_dir) > 0);
                }
                try env.open();
                defer Env.close();
                if (!damaged) {
                    try env.applyAt(.create, batch, 5_001);
                    try testing.expect(try done(env.st, op, graph, s));
                    continue;
                }
                if (std.mem.eql(u8, graph, G)) {
                    if (env.applyAt(mutationOf(op), data, 5_000)) |_| {
                        std.debug.print("{s}: a quarantined graph, and the entry counts as applied\n", .{@tagName(op)});
                        passed += 1;
                    } else |_| {}
                }
                if (env.applyAt(.create, batch, 5_001)) |_| {
                    std.debug.print("{s} on {s} in a batch: a quarantined graph, and the entry counts as applied\n", .{ @tagName(op), graph });
                    passed += 1;
                } else |_| {}
                // Nothing of the batch was applied.
                if (std.mem.eql(u8, graph, H)) try testing.expectEqual(@as(usize, 0), env.st.countNodesByLabel(G, "Good", null));
            }
        }
    }
    try env.open(); // for `deinit`
    try testing.expectEqual(@as(usize, 0), passed);
}

test "C2: a batch entry whose graph cannot be built now fails the entry" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const s = try env.seed(H);
    try env.restart();
    try env.st.markPendingHydrationForTest(H);
    const entry = env.st.pending_hydration.get(H).?;
    entry.done.store(false, .release);
    entry.restoring.store(true, .release);

    const data = try payload(.delete, H, s);
    defer testing.allocator.free(data);
    const batch = try cr.serializeBatch(testing.allocator, null, &.{.{ .mutation = .delete, .graph = H, .data = data }});
    defer testing.allocator.free(batch);
    env.index += 1;
    const got = env.applyAt(.create, batch, env.index);
    entry.restoring.store(false, .release);
    try testing.expectError(error.WouldBlock, got);
    try env.applyAt(.create, batch, env.index);
    try testing.expect(try done(env.st, .delete, H, s));
}

test "C2: an entry on a node the graph really does not hold is skipped, and the rest of the entry applied" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const gone = try env.seed(G);
    const kept = try env.seed(G);
    {
        const data = try payload(.delete, G, gone);
        defer testing.allocator.free(data);
        env.index += 1;
        try env.applyAt(.delete, data, env.index);
        // Replayed: nothing left to do.
        try env.applyAt(.delete, data, env.index);
    }
    try env.restart();
    const a = testing.allocator;
    const data = try cr.serializeUpdate(a, G, &.{
        .{ .node_id = gone.a, .set_props = &.{.{ .key = "k", .value = .{ .Int = 2 } }}, .remove_props = &.{"t"}, .add_labels = &.{"B"}, .remove_labels = &.{"A"} },
        .{ .node_id = kept.a, .set_props = &.{.{ .key = "k", .value = .{ .Int = 2 } }} },
    });
    defer a.free(data);
    env.index += 1;
    try env.applyAt(.update, data, env.index);
    try testing.expect(try done(env.st, .set, G, kept));
    const link = try payload(.link, G, gone);
    defer a.free(link);
    env.index += 1;
    try env.applyAt(.create, link, env.index);
    try testing.expectEqual(@as(usize, 0), (try env.st.getOutgoingEdgeIdsChecked(gone.b)).len);
}

test "M2: a create entry replayed after a restart does not write its edge twice" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const s = try env.seed(G);
    try env.restart();
    env.index -= 1;
    const again = try env.seed(G);
    try testing.expectEqual(s.e, again.e);
    env.st.ensureGraphHydrated(G);
    try testing.expectEqual(@as(usize, 1), (try env.st.getOutgoingEdgeIdsChecked(s.a)).len);
    try env.restart();
    env.st.ensureGraphHydrated(G);
    try testing.expectEqual(@as(usize, 1), (try env.st.getOutgoingEdgeIdsChecked(s.a)).len);
}

test "I4: an idempotency key that cannot be tracked is not in the table" {
    const a = testing.allocator;
    var i: usize = 0;
    while (i < 16) : (i += 1) {
        var failing = testing.FailingAllocator.init(a, .{ .fail_index = i });
        var dedup = cr.IdempotencyDedup.init(failing.allocator());
        if (dedup.record("key-1", 7)) |_| {
            try testing.expect(i > 0);
            try testing.expectEqual(@as(?u64, 7), dedup.lookup("key-1"));
            dedup.deinit();
            return;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            // Not `deinit` first: it would free the key again.
            try testing.expectEqual(@as(usize, 0), dedup.map.count());
            failing.fail_index = std.math.maxInt(usize);
            try dedup.record("key-1", 7);
            try testing.expectEqual(@as(?u64, 7), dedup.lookup("key-1"));
            dedup.deinit();
        }
    }
    return error.NeverSucceeded;
}

test "I5: a graph open that ran out of descriptors is tried again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const s = try env.seed(G);
    try env.st.saveToFile();
    Env.close();

    const adapter_mod = geode.graph_storage_adapter;
    {
        const ad = try adapter_mod.StorageAdapter.init(testing.allocator, env.dir, .{ .data_dir = env.dir });
        defer ad.deinit();
        const before = try std.posix.getrlimit(.NOFILE);
        // Room for a few more files, not for a graph's 16 shards.
        const probe = try std.Io.Dir.cwd().openDir(io, env.dir, .{});
        const next_fd: u64 = @intCast(probe.handle);
        probe.close(io);
        try std.posix.setrlimit(.NOFILE, .{ .cur = next_fd + 4, .max = before.max });
        const first = ad.getOrCreateGraph(G);
        try std.posix.setrlimit(.NOFILE, before);
        if (first) |_| return error.OpenedWithoutDescriptors else |err| {
            errdefer std.debug.print("the open failed with {s}\n", .{@errorName(err)});
            try testing.expect(adapter_mod.transientStorageError(err) != null);
        }
        _ = try ad.getOrCreateGraph(G);
    }
    try env.open();
    try testing.expect(try env.st.nodeExistsForUndo(s.a));
}

/// Every node id of every posting of an unencrypted `prop_exact.idx`, twice,
/// and one that is not the value's any more, under the format edition of a
/// build from before CL-1. Returns the postings changed.
fn doctorPostings(path: []const u8) !usize {
    const a = testing.allocator;
    const old = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 26));
    defer a.free(old);
    var new: std.ArrayList(u8) = .empty;
    defer new.deinit(a);
    // magic, epoch, covered LSN, key configuration; then the count.
    try new.appendSlice(a, "GENPIDX6");
    try new.appendSlice(a, old[8..40]);
    const count = std.mem.readInt(u64, old[32..40], .little);
    var every: std.ArrayList([8]u8) = .empty;
    defer every.deinit(a);
    for (0..2) |pass| {
        var at: usize = 40;
        for (0..@intCast(count)) |_| {
            const key_end = at + 4 + std.mem.readInt(u32, old[at..][0..4], .little);
            const ids: usize = @intCast(std.mem.readInt(u64, old[key_end..][0..8], .little));
            const list = old[key_end + 8 ..][0 .. ids * 8];
            if (pass == 0) {
                for (0..ids) |k| try every.append(a, list[k * 8 ..][0..8].*);
            } else {
                try new.appendSlice(a, old[at..key_end]);
                const stale: ?[8]u8 = for (every.items) |id| {
                    const have = for (0..ids) |k| {
                        if (std.mem.eql(u8, list[k * 8 ..][0..8], &id)) break true;
                    } else false;
                    if (!have) break id;
                } else null;
                var n: [8]u8 = undefined;
                std.mem.writeInt(u64, &n, ids * 2 + @intFromBool(stale != null), .little);
                try new.appendSlice(a, &n);
                for (0..2) |_| try new.appendSlice(a, list);
                if (stale) |id| try new.appendSlice(a, &id);
            }
            at = key_end + 8 + ids * 8;
        }
        try testing.expectEqual(old.len, at);
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = new.items });
    return @intCast(count);
}

fn candidates(label: []const u8, k: i64) !usize {
    // The rebuild may run in the background, and a read does not wait for it.
    const ids = for (0..3_000) |_| {
        break graph_store.getGlobalAdapter().?.getCandidateNodesByLabelAndProperty(G, label, "k", .{ .Int = k }, testing.allocator) catch |err| {
            if (err != error.ExactIndexBusy) return err;
            io.sleep(.fromMilliseconds(10), .awake) catch {};
            continue;
        };
    } else return error.ExactIndexBusy;
    defer testing.allocator.free(ids);
    return ids.len;
}

test "CL-1: the saved property index of an earlier build, with repeated and stale nodes, is rebuilt on open" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    // Postings of 2 and 38 nodes.
    for (0..20) |i| {
        const s = try env.seed(G);
        if (i == 0) try env.st.setNodeProperty(s.a, "k", .{ .Int = 9 });
        if (i == 0) try env.st.setNodeProperty(s.b, "k", .{ .Int = 9 });
    }
    try testing.expectEqual(@as(usize, 2), try candidates("A", 9));
    try testing.expectEqual(@as(usize, 38), try candidates("A", 1));
    try env.st.saveToFile();
    Env.close();

    var doubled: usize = 0;
    var dir = try std.Io.Dir.cwd().openDir(io, env.dir, .{ .iterate = true });
    var walker = try dir.walk(a);
    while (try walker.next(io)) |e| {
        if (std.mem.eql(u8, e.basename, "prop_rev.idx")) {
            const rev = try dir.openFile(io, e.path, .{ .mode = .read_write });
            defer rev.close(io);
            try rev.writePositionalAll(io, "GENRVIX3", 0);
        }
        if (!std.mem.eql(u8, e.basename, "prop_exact.idx")) continue;
        const path = try std.fs.path.join(a, &.{ env.dir, e.path });
        defer a.free(path);
        doubled += try doctorPostings(path);
    }
    walker.deinit();
    dir.close(io);
    try testing.expect(doubled > 0);

    try env.open();
    env.st.ensureGraphHydrated(G);
    try testing.expectEqual(@as(usize, 2), try candidates("A", 9));
    try testing.expectEqual(@as(usize, 38), try candidates("A", 1));
}
