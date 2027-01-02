// A full checkpoint kept the graphs it was to write in arrays of 64 and left
// out the rest without a word: a clean stop or a backup of a server with more
// graphs reported success, with the changes of those graphs in the log only.
//
// CANARY: REQ=REQ-AUDIT-M4-CHECKPOINT-EVERY-GRAPH; FEATURE="StorageAdapter"; ASPECT=NoGraphLimit; STATUS=TESTED; TEST=tests/test_audit_checkpoint_many_graphs.zig; OWNER=storage; UPDATED=2026-12-23

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const backup = @import("storage/backup");
const gs = @import("graph_storage");
const adapter_mod = geode.graph_storage_adapter;
const StorageAdapter = adapter_mod.StorageAdapter;

/// Past the old limit of 64, by more than a few.
const graph_count = 80;

fn epochOf(adapter: *StorageAdapter, name: []const u8) !u64 {
    const mg = adapter.pinGraph(name) orelse return error.GraphMissing;
    defer adapter.unpinGraph(mg);
    var epoch: u64 = 0;
    for (mg.engine.shards) |shard| epoch += shard.manifest.checkpoint_epoch;
    return epoch;
}

test "a full checkpoint writes every graph, however many there are" {
    const a = testing.allocator;
    // Some 180 descriptors a graph.
    const limit = try std.posix.getrlimit(.NOFILE);
    if (limit.max < graph_count * 200) return error.SkipZigTest;
    try std.posix.setrlimit(.NOFILE, .{ .cur = limit.max, .max = limit.max });

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer a.free(path);
    const config: gs.GraphConfig = .{ .page_size = 4096, .buffer_pool_pages = 64 };
    var name_buf: [16]u8 = undefined;
    {
        const adapter = try StorageAdapter.init(a, path, config);
        defer adapter.deinit();
        var before: [graph_count]u64 = undefined;
        for (&before, 0..) |*epoch, i| {
            const name = try std.fmt.bufPrint(&name_buf, "g{d}", .{i});
            _ = try adapter.createNode(name, &.{"P"});
            epoch.* = try epochOf(adapter, name);
        }
        try adapter.checkpointAll();
        var left_out: usize = 0;
        for (before, 0..) |epoch, i| {
            const name = try std.fmt.bufPrint(&name_buf, "g{d}", .{i});
            if (try epochOf(adapter, name) == epoch) left_out += 1;
        }
        std.debug.print("M4: {d} of {d} open graphs were not checkpointed\n", .{ left_out, graph_count });
        try testing.expectEqual(@as(usize, 0), left_out);
    }
    // The graphs that are not open are loaded for it, all of them.
    const adapter = try StorageAdapter.init(a, path, config);
    defer adapter.deinit();
    adapter_mod.resetFullCheckpointForcedLoadsForTesting();
    try adapter.checkpointAll();
    try testing.expectEqual(@as(u64, graph_count), adapter_mod.getFullCheckpointForcedLoadsForTesting());
}

fn openDescriptors() !usize {
    const io = std.Io.Threaded.global_single_threaded.io();
    var dir = try std.Io.Dir.cwd().openDir(io, "/proc/self/fd", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(io)) |_| n += 1;
    return n - 1; // the directory itself
}

/// `total` graphs with a node each, created a few at a time and closed.
fn makeGraphs(path: []const u8, config: gs.GraphConfig, total: usize) !void {
    var name_buf: [16]u8 = undefined;
    var i: usize = 0;
    while (i < total) {
        const adapter = try StorageAdapter.init(testing.allocator, path, config);
        defer adapter.deinit();
        const end = @min(total, i + 20);
        while (i < end) : (i += 1) _ = try adapter.createNode(try std.fmt.bufPrint(&name_buf, "g{d}", .{i}), &.{"P"});
    }
}

// CANARY: REQ=REQ-AUDIT-CHECKPOINT-DESCRIPTORS; FEATURE="StorageAdapter"; ASPECT=FullCheckpointClosesWhatItOpens; STATUS=TESTED; TEST=tests/test_audit_checkpoint_many_graphs.zig; OWNER=storage; UPDATED=2026-12-24
// A full checkpoint opened every graph at once and left them open. With more
// graphs than descriptors the changed ones, checkpointed last, had none left
// for their files, and nothing else could open a file afterwards.
test "a full checkpoint of many graphs needs the descriptors of one" {
    if (comptime @import("builtin").os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    const graphs = 24;
    const before_limit = try std.posix.getrlimit(.NOFILE);
    if (before_limit.max < 8192) return error.SkipZigTest;
    try std.posix.setrlimit(.NOFILE, .{ .cur = before_limit.max, .max = before_limit.max });
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer a.free(path);
    const config: gs.GraphConfig = .{ .page_size = 4096, .buffer_pool_pages = 64 };
    try makeGraphs(path, config, graphs);

    const adapter = try StorageAdapter.init(a, path, config);
    defer adapter.deinit();
    const none_open = try openDescriptors();
    _ = try adapter.createNode("g3", &.{"P"});
    const one_open = try openDescriptors();
    const epoch = try epochOf(adapter, "g3");
    const room = one_open + 2 * (one_open - none_open);
    try std.posix.setrlimit(.NOFILE, .{ .cur = room, .max = before_limit.max });
    defer std.posix.setrlimit(.NOFILE, .{ .cur = before_limit.max, .max = before_limit.max }) catch {};

    adapter_mod.resetFullCheckpointForcedLoadsForTesting();
    const result = adapter.checkpointAll();
    const loads = adapter_mod.getFullCheckpointForcedLoadsForTesting();
    const after = try openDescriptors();
    const saved = try epochOf(adapter, "g3") > epoch;
    std.debug.print("descriptors: {d} with no graph open, {d} with one, limit {d}, {d} after the checkpoint; {d} of {d} graphs loaded; {any}, changed graph saved {}\n", .{ none_open, one_open, room, after, loads, graphs - 1, result, saved });
    try result;
    try testing.expect(saved);
    try testing.expectEqual(@as(u64, graphs - 1), loads);
    try testing.expect(after <= one_open + 16);

    // The next one has nothing to write for the graphs nobody opened since.
    adapter_mod.resetFullCheckpointForcedLoadsForTesting();
    try adapter.checkpointAll();
    try testing.expectEqual(@as(u64, 0), adapter_mod.getFullCheckpointForcedLoadsForTesting());
}

const Writer = struct {
    adapter: *StorageAdapter,
    graphs: usize,
    failed: ?anyerror = null,

    fn run(self: *Writer) void {
        var name_buf: [16]u8 = undefined;
        for (0..self.graphs) |i| {
            // From the last, so it meets the checkpoint on its way.
            const name = std.fmt.bufPrint(&name_buf, "g{d}", .{self.graphs - 1 - i}) catch unreachable;
            _ = self.adapter.createNode(name, &.{"P"}) catch |err| {
                std.debug.print("write to {s} during a checkpoint: {t}\n", .{ name, err });
                self.failed = err;
            };
        }
    }
};

test "a graph that a full checkpoint has open can be used and dropped" {
    const a = testing.allocator;
    const graphs = 16;
    const limit = try std.posix.getrlimit(.NOFILE);
    if (limit.max < graphs * 250) return error.SkipZigTest;
    try std.posix.setrlimit(.NOFILE, .{ .cur = limit.max, .max = limit.max });
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer a.free(path);
    const config: gs.GraphConfig = .{ .page_size = 4096, .buffer_pool_pages = 64 };
    try makeGraphs(path, config, graphs + 1);
    {
        const adapter = try StorageAdapter.init(a, path, config);
        defer adapter.deinit();
        var writer: Writer = .{ .adapter = adapter, .graphs = graphs };
        const thread = try std.Thread.spawn(.{}, Writer.run, .{&writer});
        const result = adapter.checkpointAll();
        const dropped = adapter.dropGraph("g16");
        thread.join();
        try result;
        try dropped;
        try testing.expectEqual(null, writer.failed);
        try testing.expect(!adapter.graphExists("g16"));
    }
    const adapter = try StorageAdapter.init(a, path, config);
    defer adapter.deinit();
    var name_buf: [16]u8 = undefined;
    for (0..graphs) |i| {
        const mg = try adapter.openExistingGraph(try std.fmt.bufPrint(&name_buf, "g{d}", .{i}));
        var nodes: u64 = 0;
        for (mg.engine.shards) |shard| nodes += shard.manifest.node_count;
        try testing.expectEqual(@as(u64, 2), nodes);
    }
}

/// Counts the nodes of the graph a checkpoint has open, whichever that is,
/// until it is stopped.
const Reader = struct {
    stop: std.atomic.Value(bool) = .init(false),
    met: usize = 0,
    failed: ?anyerror = null,

    fn run(self: *Reader) void {
        self.runQueries() catch |err| {
            self.failed = err;
        };
    }

    fn runQueries(self: *Reader) !void {
        const adapter = geode.graph_store.getGlobalAdapter() orelse return error.NoAdapter;
        var session = geode.execution.SessionState.init(testing.allocator);
        defer session.deinit();
        var name_buf: [16]u8 = undefined;
        var query_buf: [96]u8 = undefined;
        while (!self.stop.load(.acquire)) {
            const name = adapter.privatelyOpenForTesting(&name_buf) orelse {
                std.Thread.yield() catch {};
                continue;
            };
            const nodes = try count(&session, try std.fmt.bufPrint(&query_buf, "USE GRAPH {s}; MATCH (n:P) RETURN count(n) AS c", .{name}));
            if (nodes != 1) {
                std.debug.print("{s} has {d} nodes during a checkpoint\n", .{ name, nodes });
                return error.WrongCount;
            }
            self.met += 1;
        }
    }
};

fn count(session: *geode.execution.SessionState, text: []const u8) !i64 {
    const a = testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const before = geode.query_arena.pushScratchAllocator(scratch.allocator());
    defer geode.query_arena.popScratchAllocator(before);
    var parsed = try geode.parseGql(text, a);
    defer parsed.deinit();
    const catalog = try geode.execution.ensureCatalogInstance(a);
    var result = try geode.execution.executeProgramWithContext(a, &parsed.program, .{ .catalog = catalog, .session_state = session });
    defer result.deinit(a);
    if (result.rows.len != 1 or result.rows[0].len != 1) return error.WrongShape;
    return switch (result.rows[0][0]) {
        .Int => |n| n,
        else => error.WrongShape,
    };
}

test "a query on a graph that a full checkpoint has open is answered" {
    const a = testing.allocator;
    const graph_store = geode.graph_store;
    const graphs = 16;
    const limit = try std.posix.getrlimit(.NOFILE);
    if (limit.max < graphs * 250) return error.SkipZigTest;
    try std.posix.setrlimit(.NOFILE, .{ .cur = limit.max, .max = limit.max });
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer a.free(path);
    graph_store.deinitGlobalStore();
    graph_store.setDataDirOverride(a, path);
    defer graph_store.setDataDirOverride(a, null);
    {
        const store = graph_store.getGlobalStore(a);
        defer graph_store.deinitGlobalStore();
        var name_buf: [16]u8 = undefined;
        for (0..graphs) |i| _ = try store.createNodeWithGraph(&.{"P"}, try std.fmt.bufPrint(&name_buf, "g{d}", .{i}));
        try store.saveToFile();
    }
    const store = graph_store.getGlobalStore(a);
    defer graph_store.deinitGlobalStore();
    var reader: Reader = .{};
    const thread = try std.Thread.spawn(.{}, Reader.run, .{&reader});
    const result = store.saveToFile();
    reader.stop.store(true, .release);
    thread.join();
    std.debug.print("{d} queries met the graph a checkpoint had open\n", .{reader.met});
    try result;
    try testing.expectEqual(null, reader.failed);
    try testing.expect(reader.met > 0);
}

test "a Raft snapshot holds a graph that a full checkpoint closed" {
    const a = testing.allocator;
    const graph_store = geode.graph_store;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer a.free(path);
    graph_store.deinitGlobalStore();
    graph_store.setDataDirOverride(a, path);
    defer graph_store.setDataDirOverride(a, null);
    {
        const store = graph_store.getGlobalStore(a);
        defer graph_store.deinitGlobalStore();
        _ = try store.createNodeWithGraph(&.{"P"}, "held");
        try store.saveToFile();
    }
    const store = graph_store.getGlobalStore(a);
    defer graph_store.deinitGlobalStore();
    const adapter = graph_store.getGlobalAdapter().?;
    // Not checkpointed by this adapter: its files are not known to be whole.
    try testing.expectError(error.GraphNotFound, adapter.holdGraphForSnapshot("held"));
    try store.saveToFile();
    var hold = try adapter.holdGraphForSnapshot("held");
    const StoreWriter = struct {
        done: std.atomic.Value(bool) = .init(false),
        failed: ?anyerror = null,

        fn run(self: *@This(), s: *graph_store.GraphStore) void {
            _ = s.createNodeWithGraph(&.{"P"}, "held") catch |err| {
                self.failed = err;
            };
            self.done.store(true, .release);
        }
    };
    var writer: StoreWriter = .{};
    const thread = std.Thread.spawn(.{}, StoreWriter.run, .{ &writer, store }) catch |err| {
        hold.release();
        return err;
    };
    std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(300), .awake) catch {};
    const early = writer.done.load(.acquire);
    hold.release();
    thread.join();
    try testing.expect(!early);
    try testing.expectEqual(null, writer.failed);
    try testing.expectEqual(@as(usize, 2), store.countNodesByLabel("held", "P", null));
    // Open now: held by its locks.
    var open_hold = try adapter.holdGraphForSnapshot("held");
    open_hold.release();
}

/// The bytes of the write-ahead logs of `name`'s shards.
fn logBytes(adapter: *StorageAdapter, name: []const u8) !u64 {
    const a = testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const uuid = blk: {
        const mg = adapter.pinGraph(name) orelse return error.GraphMissing;
        defer adapter.unpinGraph(mg);
        break :blk mg.uuid;
    };
    const path = try adapter.graphDirFor(a, uuid);
    defer a.free(path);
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    var bytes: u64 = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind == .file and std.mem.eql(u8, entry.basename, "graph.wal")) bytes += (try dir.statFile(io, entry.path, .{})).size;
    }
    return bytes;
}

// Each way to checkpoint a store of more than 64 graphs empties the log of
// each: the ones left out kept a log that grew until the next start.
test "the periodic and the full checkpoint, a backup and the final flush empty the log of every graph" {
    const a = testing.allocator;
    const graph_store = geode.graph_store;
    const limit = try std.posix.getrlimit(.NOFILE);
    if (limit.max < graph_count * 250) return error.SkipZigTest;
    try std.posix.setrlimit(.NOFILE, .{ .cur = limit.max, .max = limit.max });
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/data", .{&tmp.sub_path});
    defer a.free(path);
    const backups = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/backups", .{&tmp.sub_path});
    defer a.free(backups);
    graph_store.deinitGlobalStore();
    graph_store.setDataDirOverride(a, path);
    defer graph_store.setDataDirOverride(a, null);
    const store = graph_store.getGlobalStore(a);
    defer graph_store.deinitGlobalStore();
    const adapter = graph_store.getGlobalAdapter().?;

    var name_buf: [16]u8 = undefined;
    for ([_]enum { periodic, full, backup, final_flush }{ .periodic, .full, .backup, .final_flush }) |way| {
        var before: [graph_count]u64 = undefined;
        for (&before, 0..) |*bytes, i| {
            const name = try std.fmt.bufPrint(&name_buf, "g{d}", .{i});
            for (0..3) |_| _ = try store.createNodeWithGraph(&.{"P"}, name);
            bytes.* = try logBytes(adapter, name);
        }
        switch (way) {
            .periodic => try store.saveToFileEx(true),
            .full => try store.saveToFile(),
            .backup => {
                var manager = try backup.BackupManager.init(a, backups, .{}, store);
                defer manager.deinit();
                _ = try manager.createFullBackup();
            },
            .final_flush => graph_store.flushForCleanShutdown(),
        }
        var left_out: usize = 0;
        var most: u64 = 0;
        for (before, 0..) |bytes, i| {
            const after = try logBytes(adapter, try std.fmt.bufPrint(&name_buf, "g{d}", .{i}));
            most = @max(most, after);
            if (after >= bytes) left_out += 1;
        }
        std.debug.print("{t}: {d} of {d} logs did not shrink; g0 had {d} bytes, the largest has {d}\n", .{ way, left_out, graph_count, before[0], most });
        try testing.expectEqual(@as(usize, 0), left_out);
    }
}
