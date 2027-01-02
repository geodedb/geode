// GAP-0959: a write copies a node it changes once, however many scan cursors
// are open. Each cursor used to get a copy of its own, made while the writer
// held the graph's locks, so a reader with 256 idle cursors made every write
// copy each node 256 times. Cursors that need the same version now share one
// image (`src/storage/scan_snapshot.zig`).
//
// CANARY: REQ=REQ-GAP-0959-SHARED-IMAGES; FEATURE="NodeScanStream"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_scan_images.zig; OWNER=storage; UPDATED=2026-12-23

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const harness = @import("node_scan_stream_harness.zig");

const graph_store = geode.graph_store;
const node_scan_stream = geode.node_scan_stream;
const snap = geode.graph_storage_adapter.scan_snapshot;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Nodes that have a version each, written as the storage adapter does: the
/// node is captured before it changes.
fn Nodes(comptime count: usize) type {
    return struct {
        const Self = @This();
        registry: *snap.Registry,
        version: [count]std.atomic.Value(i64) = @splat(.init(0)),
        /// Writers hold it shared, as they hold the graph's, and a cursor
        /// opens with it held exclusive (`beginScanSnapshot`).
        lock: std.Io.RwLock = .init,

        const Source = struct {
            nodes: *Self,
            pub fn read(self: @This(), slot: u64, node: *snap.NodeState, aa: std.mem.Allocator) !void {
                const v = self.nodes.version[@intCast(slot)].load(.seq_cst);
                node.present = true;
                node.public_id = slot;
                try node.props.put(aa, "v", .{ .int = v });
                try node.props.put(aa, "text", .{ .string = try std.fmt.allocPrint(aa, "{d}/{d}", .{ slot, v }) });
            }
        };

        fn write(self: *Self, slot: usize) void {
            self.registry.capture(slot, Source{ .nodes = self });
            _ = self.version[slot].fetchAdd(1, .seq_cst);
        }

        fn writeAll(self: *Self) void {
            for (0..count) |slot| self.write(slot);
        }

        fn versions(self: *Self) [count]i64 {
            var out: [count]i64 = undefined;
            for (&out, &self.version) |*v, *now| v.* = now.load(.seq_cst);
            return out;
        }

        /// The version of node `slot` that `s` reads, as a scan does it.
        fn readAt(self: *Self, s: *snap.Snapshot, slot: usize) !i64 {
            const now = self.version[slot].load(.seq_cst);
            const image = (try s.lockImage(slot)) orelse return now;
            defer s.unlockImage();
            const v = image.get("v").?.int;
            std.atomic.spinLoopHint();
            var buf: [48]u8 = undefined;
            try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "{d}/{d}", .{ slot, v }), image.get("text").?.string);
            return v;
        }
    };
}

test "GAP-0959: one write makes one image of a node for 1, 24 and 256 cursors, and each reads its own version" {
    const node_count = 40;
    const before = snap.totalBytes();
    for ([_]usize{ 1, 24, 256 }) |cursors| {
        const registry = try snap.Registry.create(testing.allocator);
        defer registry.unref();
        var nodes = Nodes(node_count){ .registry = registry };
        const open = try testing.allocator.alloc(*snap.Snapshot, cursors);
        defer testing.allocator.free(open);
        const want = try testing.allocator.alloc([node_count]i64, cursors);
        defer testing.allocator.free(want);
        var opened: usize = 0;
        defer for (open[0..opened]) |s| s.end();
        for (open, want, 0..) |*s, *w, k| {
            // Another node changes before each opens.
            nodes.write(k % node_count);
            s.* = try registry.begin(k % 3);
            opened += 1;
            w.* = nodes.versions();
        }
        const at = registry.epoch;
        nodes.writeAll();
        const made = registry.epoch - at;
        const kept = snap.totalBytes() - before;
        nodes.writeAll();
        std.testing.expect(made <= node_count and registry.epoch - at == made) catch |err| {
            std.debug.print("{d} cursors: {d} images for {d} nodes, {d} after a second write\n", .{ cursors, made, node_count, registry.epoch - at });
            return err;
        };
        // Charged once each: those of the writes above, and one for each
        // write between two cursors.
        try testing.expect(kept <= (node_count + cursors) * 400);
        for (open, want) |s, w| {
            for (w, 0..) |v, slot| try testing.expectEqual(v, try nodes.readAt(s, slot));
        }
        // They end in another order than they began; the rest still read
        // their own.
        var left = cursors;
        while (left > 0) {
            const k = left / 3;
            open[k].end();
            left -= 1;
            open[k] = open[left];
            want[k] = want[left];
            opened = left;
            if (left > 0) for (want[left / 2], 0..) |v, slot| try testing.expectEqual(v, try nodes.readAt(open[left / 2], slot));
        }
        try testing.expectEqual(before, snap.totalBytes());
    }
}

test "GAP-0959: a shared image is charged once, and the user with the largest share gives way" {
    const node_count = 50;
    const registry = try snap.Registry.create(testing.allocator);
    defer registry.unref();
    var nodes = Nodes(node_count){ .registry = registry };
    var sharing: [24]*snap.Snapshot = undefined;
    var opened: usize = 0;
    defer for (sharing[0..opened]) |s| s.end();
    for (&sharing) |*s| {
        s.* = try registry.begin(1);
        opened += 1;
        s.*.pause();
    }
    const one_set = blk: {
        const before = snap.totalBytes();
        const probe = try snap.Registry.create(testing.allocator);
        defer probe.unref();
        var other = Nodes(node_count){ .registry = probe };
        const s = try probe.begin(9);
        defer s.end();
        other.writeAll();
        break :blk snap.totalBytes() - before;
    };
    // Room for almost five sets.
    snap.setPerScanLimitForTest(one_set + one_set / 5);
    defer snap.setPerScanLimitForTest(0);
    nodes.writeAll();
    for (sharing) |s| try s.check();
    // User 2 opens four, each with a set of its own.
    var own: [4]*snap.Snapshot = undefined;
    var own_opened: usize = 0;
    defer for (own[0..own_opened]) |s| s.end();
    for (&own) |*s| {
        s.* = try registry.begin(2);
        own_opened += 1;
        nodes.writeAll();
    }
    for (sharing) |s| try s.check();
    var ended: usize = 0;
    for (own) |s| s.check() catch |err| {
        try testing.expectEqual(error.ReadSnapshotTooOld, err);
        ended += 1;
    };
    try testing.expectEqual(@as(usize, 1), ended);
}

test "GAP-0959: the cursors left take over the share of those that end" {
    const node_count = 20;
    const registry = try snap.Registry.create(testing.allocator);
    defer registry.unref();
    var nodes = Nodes(node_count){ .registry = registry };
    var open: [16]*snap.Snapshot = undefined;
    var left: usize = 0;
    defer for (open[0..left]) |s| s.end();
    for (&open) |*s| {
        s.* = try registry.begin(1);
        left += 1;
    }
    const before = snap.totalBytes();
    nodes.writeAll();
    const kept = snap.totalBytes() - before;
    while (true) {
        try testing.expectEqual(kept, snap.totalBytes() - before);
        var sum: usize = 0;
        for (open[0..left]) |s| sum += s.share.load(.monotonic);
        // At least half, and at most a byte per image and cursor too much.
        try testing.expect(sum >= kept / 2 and sum <= kept + node_count * left);
        if (left == 1) break;
        // Half by ending, half by being done with the nodes.
        left -= 1;
        if (left % 2 == 0) {
            const all = [_]u64{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19 };
            try open[left].finishCollecting(&.{0});
            open[left].release(&all);
        }
        open[left].end();
    }
    try testing.expectEqual(kept, open[0].share.load(.monotonic));
}

test "GAP-0959: cursors that end, expire or fail while writers add images use none after it is freed" {
    const node_count = 24;
    const Shared = struct {
        const N = Nodes(node_count);
        nodes: N,
        stop: std.atomic.Value(bool) = .init(false),
        failed: std.atomic.Value(bool) = .init(false),
        whole: std.atomic.Value(usize) = .init(0),
        ended: std.atomic.Value(usize) = .init(0),

        /// Two writers, each with its half of the nodes, as two shards have.
        fn writer(self: *@This(), first: usize) void {
            while (!self.stop.load(.monotonic)) {
                self.nodes.lock.lockSharedUncancelable(io());
                var slot = first;
                while (slot < node_count) : (slot += 2) self.nodes.write(slot);
                self.nodes.lock.unlockShared(io());
            }
        }

        fn reader(self: *@This(), seed: u64) void {
            var prng = std.Random.DefaultPrng.init(seed);
            for (0..400) |_| self.scan(prng.random(), seed) catch |err| switch (err) {
                error.ReadSnapshotTooOld, error.ReadCursorExpired => _ = self.ended.fetchAdd(1, .monotonic),
                else => {
                    std.debug.print("reader {d}: {s}\n", .{ seed, @errorName(err) });
                    self.failed.store(true, .monotonic);
                    return;
                },
            };
        }

        fn scan(self: *@This(), random: std.Random, owner: u64) !void {
            var want: [node_count]i64 = undefined;
            const s = blk: {
                self.nodes.lock.lockUncancelable(io());
                defer self.nodes.lock.unlock(io());
                want = self.nodes.versions();
                break :blk try self.nodes.registry.begin(owner);
            };
            defer s.end();
            var slots: [node_count]u64 = undefined;
            for (&slots, 0..) |*slot, i| slot.* = i;
            try s.finishCollecting(&slots);
            // Some are given up part way.
            const stop_at = if (random.uintLessThan(u8, 4) == 0) random.uintLessThan(usize, node_count) else node_count;
            for (0..stop_at) |slot| {
                if (slot % 6 == 5) {
                    s.pause();
                    if (random.uintLessThan(u8, 8) == 0) io().sleep(.fromMilliseconds(3), .awake) catch {};
                    try s.unpause();
                }
                try testing.expectEqual(want[slot], try self.nodes.readAt(s, slot));
                s.release(&.{slot});
            }
            if (stop_at == node_count) _ = self.whole.fetchAdd(1, .monotonic);
        }
    };
    const before = snap.totalBytes();
    snap.setIdleLimitForTest(2 * std.time.ns_per_ms);
    defer snap.setIdleLimitForTest(0);
    snap.setCursorLimitsForTest(3, 6);
    defer snap.setCursorLimitsForTest(0, 0);
    // Room for a scan's own nodes, not for those of all.
    snap.setPerScanLimitForTest(node_count * 260);
    defer snap.setPerScanLimitForTest(0);
    const registry = try snap.Registry.create(testing.allocator);
    {
        defer registry.unref();
        var shared = Shared{ .nodes = .{ .registry = registry } };
        var writers: [2]std.Thread = undefined;
        for (&writers, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Shared.writer, .{ &shared, i });
        var readers: [8]std.Thread = undefined;
        for (&readers, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Shared.reader, .{ &shared, i + 1 });
        for (readers) |t| t.join();
        shared.stop.store(true, .monotonic);
        for (writers) |t| t.join();
        try testing.expect(!shared.failed.load(.monotonic));
        try testing.expect(shared.whole.load(.monotonic) > 0);
        try testing.expect(shared.ended.load(.monotonic) > 0);
    }
    try testing.expectEqual(before, snap.totalBytes());
}

test "GAP-0959: an update of 1,000 nodes copies each once with 0, 1, 24 and 256 open cursors" {
    const node_count = 1000;
    snap.setCursorLimitsForTest(1000, 1000);
    defer snap.setCursorLimitsForTest(0, 0);
    // Not one may expire on a loaded host.
    snap.setIdleLimitForTest(3600 * std.time.ns_per_s);
    defer snap.setIdleLimitForTest(0);
    harness.silenceEngineLogs();
    for ([_]usize{ 0, 1, 24, 256 }) |cursors| {
        var h = try harness.Harness.init(testing.allocator);
        defer h.deinit();
        const aa = h.arena.allocator();
        var create = std.ArrayList(u8).empty;
        try create.appendSlice(aa, "CREATE ");
        for (0..node_count) |i| try create.appendSlice(aa, try std.fmt.allocPrint(aa, "{s}(:S {{i: {d}, v: 0}})", .{ if (i > 0) ", " else "", i }));
        try h.seed(&.{create.items});
        const mg = graph_store.getGlobalAdapter().?.pinGraph("default").?;
        defer graph_store.getGlobalAdapter().?.unpinGraph(mg);

        var qa = std.heap.ArenaAllocator.init(testing.allocator);
        defer qa.deinit();
        const open = try testing.allocator.alloc(node_scan_stream.NodeScanStream, cursors);
        defer testing.allocator.free(open);
        var opened: usize = 0;
        defer for (open[0..opened]) |*s| s.deinit();
        for (open, 0..) |*s, k| {
            // Node k changes before cursor k opens.
            try write(&h, try std.fmt.allocPrint(aa, "MATCH (n:S {{i: {d}}}) SET n.v = 1", .{k}));
            s.* = try harness.openStream(&h, testing.allocator, &qa, "MATCH (n:S) RETURN n.i, n.v");
            opened += 1;
        }
        const at = mg.scan_registry.epoch;
        try write(&h, "MATCH (n:S) SET n.v = 2");
        const made = mg.scan_registry.epoch - at;
        try testing.expect(made <= node_count);
        for (open, 0..) |*s, k| {
            var rows: usize = 0;
            while (true) {
                var page = try s.buildNextPage(testing.allocator, 400);
                defer page.result.deinit(testing.allocator);
                for (page.result.rows) |row| {
                    rows += 1;
                    try testing.expectEqual(@as(i64, if (row[0].Int <= k) 1 else 0), row[1].Int);
                }
                if (page.final) break;
            }
            try testing.expectEqual(@as(usize, node_count), rows);
        }
    }
    try testing.expectEqual(@as(usize, 0), snap.totalBytes());
}

fn write(h: *harness.Harness, query: []const u8) !void {
    const lock = graph_store.acquireGraphWriteLock("default");
    defer graph_store.releaseGraphLock(lock);
    try h.seed(&.{query});
}
