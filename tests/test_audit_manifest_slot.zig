// Audit 2026-12-22, second review: graph-storage takes a manifest slot it
// cannot read for one that is not there, and opens the shard from the other
// slot, which is a checkpoint older; the log between them has been dropped.
// The adapter reads the slots first and refuses the graph when one exists and
// cannot be used while the other can.
//
// CANARY: REQ=REQ-AUDIT-R2-MANIFEST-SLOT; FEATURE="StorageIntegrity"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_manifest_slot.zig; OWNER=storage; UPDATED=2026-12-22

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const gs = @import("graph_storage");
const logging = @import("logging");
const test_scratch = @import("test_scratch.zig");

const adapter_mod = geode.graph_storage_adapter;
const graph_store = geode.graph_store;
const io = std.Io.Threaded.global_single_threaded.io();
const G = "slots";

/// A graph whose shards went through several checkpoints, closed.
fn build(a: std.mem.Allocator, dir: []const u8) !void {
    const store = try graph_store.initGlobalStore(a, dir);
    defer {
        geode.execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
    }
    try store.loadFromFile();
    try store.createGraph(G);
    const adapter = graph_store.getGlobalAdapter().?;
    for (0..3) |_| {
        for (0..32) |_| _ = try store.createNodeWithGraph(&.{"N"}, G);
        try adapter.checkpointGraph(G);
    }
}

/// The newer slot of a shard that has two of different age.
fn newerSlot(aa: std.mem.Allocator, dir: []const u8) ![]const u8 {
    var root = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    defer root.close(io);
    var walker = try root.walk(aa);
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.eql(u8, entry.basename, "manifest.a")) continue;
        const path_a = try std.fs.path.join(aa, &.{ dir, entry.path });
        const path_b = try aa.dupe(u8, path_a);
        path_b[path_b.len - 1] = 'b';
        const m_a = try gs.manifest.Manifest.readFromFile(aa, path_a) orelse continue;
        const m_b = try gs.manifest.Manifest.readFromFile(aa, path_b) orelse continue;
        if (m_a.counter == m_b.counter or m_a.node_count == m_b.node_count) continue;
        return if (m_a.counter > m_b.counter) path_a else path_b;
    }
    return error.NoShardWithTwoSlots;
}

/// Open the graph in a new adapter: the ids it holds.
fn openAndCount(a: std.mem.Allocator, dir: []const u8) !usize {
    const adapter = try adapter_mod.StorageAdapter.init(a, dir, .{ .data_dir = dir });
    defer adapter.deinit();
    const nodes = try adapter.scanAllNodes(G, a);
    defer a.free(nodes);
    return nodes.len;
}

test "R2: a manifest slot that exists and cannot be used refuses the graph instead of opening it from the older one" {
    logging.init(.{ .level = .fatal });
    logging.setLevel(.fatal);
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var scratch = try test_scratch.ScratchDir.create("audit-manifest-slot");
    defer scratch.remove();
    const dir = try std.fmt.allocPrint(aa, "{s}/data", .{scratch.path()});
    try std.Io.Dir.cwd().createDirPath(io, dir);
    try build(a, dir);
    const slot = try newerSlot(aa, dir);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, slot, aa, .limited(1 << 16));

    // A read error: a directory in its place cannot be read as a file, for
    // any user. It passes, and nothing was written meanwhile.
    try std.Io.Dir.cwd().deleteFile(io, slot);
    try std.Io.Dir.cwd().createDir(io, slot, .default_dir);
    if (openAndCount(a, dir)) |n| {
        std.debug.print("an unreadable newer slot: opened from the older one, {d} nodes\n", .{n});
        return error.OpenedFromOlderSlot;
    } else |err| try testing.expect(err != error.NoManifest);
    try std.Io.Dir.cwd().deleteDir(io, slot);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = slot, .data = bytes });
    try testing.expectEqual(@as(usize, 96), try openAndCount(a, dir));

    // Damage: slots are written aside, synced and renamed, so a crash leaves
    // none.
    const again = try newerSlot(aa, dir);
    const whole = try std.Io.Dir.cwd().readFileAlloc(io, again, aa, .limited(1 << 16));
    const damaged = try aa.dupe(u8, whole);
    damaged[40] ^= 0xff;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = again, .data = damaged });
    try testing.expectError(error.ManifestSlotDamaged, openAndCount(a, dir));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = again, .data = whole });
    try testing.expectEqual(@as(usize, 96), try openAndCount(a, dir));

    // A slot that is not there is normal: a shard has one until its second
    // checkpoint.
    const other = try aa.dupe(u8, again);
    other[other.len - 1] = if (again[again.len - 1] == 'a') 'b' else 'a';
    try std.Io.Dir.cwd().deleteFile(io, other);
    try testing.expectEqual(@as(usize, 96), try openAndCount(a, dir));
}
