// Shared by the tests of readers that used a cached node without holding its
// graph (tests/test_audit_fts_hook_copy.zig, test_audit_grant_readers.zig):
// a store with a small node cache, and a second party that evicts the node
// and checkpoints its graph while the reader stands in a test hook with a
// string of that node in hand. `std.mem.Allocator.free` fills freed memory
// with 0xAA in Debug, so a string of a freed node reads as 0xAA.

const std = @import("std");
const geode = @import("geode");

const graph_store = geode.graph_store;
const adapter_mod = geode.graph_storage_adapter;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

pub fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Nodes the cache keeps; a filler round writes many times as many.
const CACHE_ENTRIES = "64";
const FILLERS: usize = 500;

pub const Env = struct {
    tmp: std.testing.TmpDir,
    data_dir: []u8,
    store: *graph_store.GraphStore,

    pub fn init(allocator: std.mem.Allocator) !Env {
        geode.execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        try std.testing.expectEqual(@as(c_int, 0), setenv("GEODE_NODE_CACHE_ENTRIES", CACHE_ENTRIES, 1));
        errdefer _ = unsetenv("GEODE_NODE_CACHE_ENTRIES");
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const cwd_len = try std.process.currentPath(io(), &cwd_buf);
        const data_dir = try std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/{s}", .{ std.mem.trimEnd(u8, cwd_buf[0..cwd_len], "\x00"), tmp.sub_path });
        errdefer allocator.free(data_dir);
        return .{ .tmp = tmp, .data_dir = data_dir, .store = try graph_store.initGlobalStore(allocator, data_dir) };
    }

    pub fn deinit(self: *Env, allocator: std.mem.Allocator) void {
        geode.execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        graph_store.setDataDirOverride(allocator, null);
        allocator.free(self.data_dir);
        self.tmp.cleanup();
        _ = unsetenv("GEODE_NODE_CACHE_ENTRIES");
    }
};

/// Write a node into the default graph as a bulk statement does.
pub fn writeNode(label: []const u8, key: i64, body: []const u8) !u64 {
    const adapter = graph_store.getGlobalAdapter() orelse return error.NoAdapter;
    const store = graph_store.getCurrentGlobalStore() orelse return error.NoStore;
    const props = [_]adapter_mod.StorageAdapter.PropKV{.{ .key = "body", .value = .{ .String = body } }};
    return (try adapter.bulkMergeNodeWithReservedId(graph_store.DEFAULT_GRAPH_NAME, store.reserveNodeId(), label, "k", .{ .Int = key }, &props, false)).id;
}

/// Write nodes until the cache has evicted every node that was in it.
pub fn evictAll() !void {
    const S = struct {
        var next: i64 = 0;
    };
    for (0..FILLERS) |_| {
        S.next += 1;
        _ = try writeNode("Filler", S.next, "x");
    }
}

/// The second party: one eviction and one checkpoint of `graph`, started by
/// the reader's hook.
pub const Race = struct {
    var armed = std.atomic.Value(bool).init(false);
    var go = std.atomic.Value(bool).init(false);
    var done = std.atomic.Value(bool).init(false);
    var failed = std.atomic.Value(bool).init(false);
    var done_in_hook = false;
    var fired = false;
    var intact = false;
    var window_ms: i64 = 0;
    var expected: []const u8 = "";
    var graph: []const u8 = "";
    var thread: ?std.Thread = null;

    /// `expected_text`: the borrowed string the hook waits for. `wait_ms`: how
    /// long the reader stands in the hook when the checkpoint does not finish.
    pub fn arm(expected_text: []const u8, graph_name: []const u8, wait_ms: i64) !void {
        window_ms = wait_ms;
        expected = expected_text;
        graph = graph_name;
        done_in_hook = false;
        fired = false;
        intact = false;
        go.store(false, .release);
        done.store(false, .release);
        failed.store(false, .release);
        thread = try std.Thread.spawn(.{}, other, .{});
        armed.store(true, .release);
    }

    pub fn hook(text: []const u8) void {
        if (!armed.load(.acquire) or !std.mem.eql(u8, text, expected)) return;
        armed.store(false, .release);
        fired = true;
        go.store(true, .release);
        var waited: i64 = 0;
        while (!done.load(.acquire) and waited < window_ms) : (waited += 2) {
            io().sleep(.fromMilliseconds(2), .awake) catch {};
        }
        done_in_hook = done.load(.acquire);
        intact = std.mem.eql(u8, text, expected);
    }

    fn other() void {
        while (!go.load(.acquire)) io().sleep(.fromMilliseconds(1), .awake) catch {};
        run() catch |err| {
            std.debug.print("second party failed: {s}\n", .{@errorName(err)});
            failed.store(true, .release);
        };
        done.store(true, .release);
    }

    fn run() !void {
        try evictAll();
        const adapter = graph_store.getGlobalAdapter() orelse return error.NoAdapter;
        // A checkpoint gives up after some seconds behind a reader; this one
        // comes back until the reader lets go.
        for (0..20) |_| return adapter.checkpointGraph(graph) catch |err| switch (err) {
            error.CheckpointLockBusy => continue,
            else => err,
        };
        return error.CheckpointLockBusy;
    }

    pub const Outcome = struct { fired: bool, done_in_hook: bool, intact: bool, failed: bool };

    /// Join the second party (started even if the hook never ran).
    pub fn finish() Outcome {
        armed.store(false, .release);
        go.store(true, .release);
        if (thread) |t| t.join();
        thread = null;
        return .{ .fired = fired, .done_in_hook = done_in_hook, .intact = intact, .failed = failed.load(.acquire) };
    }
};
