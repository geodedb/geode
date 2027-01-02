//! Which saved value-ordered indexes may be served.
//!
//! A build that failed used to leave a partial tree that the engine called
//! fresh and saved at the next close, so the file of an older version cannot
//! be told from a whole one. After a full checkpoint or a clean close that
//! succeeded, Geode writes `ordered_index.whole` into the graph's directory:
//! one line per shard with a hash of its `ordered_propidx.snap`, or zeros for
//! a shard whose index that checkpoint or close did not write. An index
//! read from a file that this does not name is not served; the next full
//! checkpoint or close rebuilds it from the nodes. An older version ignores
//! the mark, and what it writes no longer matches it.
//!
//! CANARY: REQ=REQ-AUDIT-LIVE-ORDERED-INDEX-MARK; FEATURE="OrderedIndex"; ASPECT=OldPartialTreeNotServed; STATUS=TESTED; TEST=tests/test_audit_live_ordered_build.zig; OWNER=storage; UPDATED=2026-12-23

const std = @import("std");
const gs = @import("graph_storage");

pub const file_name = "ordered_index.whole";
const tmp_name = file_name ++ ".tmp";
const header = "geode ordered index 1\n";
const shard_count = gs.sharded_engine.SHARD_COUNT;
const line_len = 16 + 1; // the hash in hex, a newline
const mark_len = header.len + shard_count * line_len;

fn sysIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// The hash of the index file in `shard_dir`; null when there is none.
fn hashOf(shard_dir: []const u8) !?u64 {
    const io = sysIo();
    var dir = try std.Io.Dir.cwd().openDir(io, shard_dir, .{});
    defer dir.close(io);
    var file = dir.openFile(io, gs.ordered_property_index.SNAPSHOT_FILE_NAME, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io);
    var hash = std.hash.XxHash64.init(0);
    var buf: [64 * 1024]u8 = undefined;
    var at: u64 = 0;
    while (true) {
        const n = try file.readPositionalAll(io, &buf, at);
        hash.update(buf[0..n]);
        at += n;
        if (n < buf.len) return hash.final();
    }
}

/// The directories of a graph that has a value-ordered index, kept so that
/// the mark can be written once the engine is closed.
pub const Pending = struct {
    allocator: std.mem.Allocator,
    root: []u8,
    shards: [shard_count][]u8,
    /// The index file is known to be whole. Never that of a shard without an
    /// index: the engine writes none there, so a file is an older one that it
    /// could not read when it opened.
    whole: [shard_count]bool,

    /// Null when the graph has no such index.
    pub fn of(allocator: std.mem.Allocator, engine: *gs.ShardedGraphEngine) !?Pending {
        for (engine.shards) |shard| {
            if (shard.ordered_property_index.count() > 0) break;
        } else return null;
        const root = try allocator.dupe(u8, engine.graph_root);
        errdefer allocator.free(root);
        var shards: [shard_count][]u8 = undefined;
        var have: usize = 0;
        errdefer for (shards[0..have]) |s| allocator.free(s);
        for (engine.shards, 0..) |shard, i| {
            shards[i] = try allocator.dupe(u8, shard.graph_dir.path);
            have += 1;
        }
        var whole: [shard_count]bool = undefined;
        for (engine.shards, &whole) |shard, *w| w.* = shard.ordered_property_index.count() > 0;
        return .{ .allocator = allocator, .root = root, .shards = shards, .whole = whole };
    }

    /// After a checkpoint: the engine leaves out a shard with no change, and
    /// every shard with an open transaction, and still reports success. The
    /// file of such a shard is the one that was there before.
    pub fn onlyWritten(self: *Pending, engine: *gs.ShardedGraphEngine) void {
        for (engine.shards, &self.whole) |shard, *whole| {
            if (shard.ordered_index_stale or shard.ordered_index_dirty) whole.* = false;
        }
    }

    pub fn deinit(self: *Pending) void {
        for (self.shards) |s| self.allocator.free(s);
        self.allocator.free(self.root);
    }

    /// Names the index files that are `whole`, as they are now. The checkpoint
    /// or close that wrote them succeeded.
    pub fn write(self: *const Pending) !void {
        var text: [mark_len]u8 = undefined;
        @memcpy(text[0..header.len], header);
        for (self.shards, 0..) |shard, i| {
            const hex = std.fmt.hex(if (self.whole[i]) (try hashOf(shard)) orelse 0 else 0);
            const line = text[header.len + i * line_len ..][0..line_len];
            line[0..16].* = hex;
            line[16] = '\n';
        }
        const io = sysIo();
        var dir = try std.Io.Dir.cwd().openDir(io, self.root, .{});
        defer dir.close(io);
        // Not synced: a lost or torn mark costs one rebuild.
        try dir.writeFile(io, .{ .sub_path = tmp_name, .data = &text });
        try dir.rename(tmp_name, dir, file_name, io);
    }
};

/// Called once after the engine opened: an index that was read from a file
/// the mark does not name is stale. One the engine rebuilt while it opened
/// is whole.
pub fn distrustUnmarked(engine: *gs.ShardedGraphEngine) usize {
    var distrusted: usize = 0;
    var text: [mark_len + 1]u8 = undefined;
    var known: ?[]const u8 = null;
    for (engine.shards, 0..) |shard, i| {
        if (shard.ordered_property_index.count() == 0 or shard.metrics.ordered_index_loads == 0) continue;
        if (known == null) known = readMark(engine.graph_root, &text);
        if (named(known.?, i, shard.graph_dir.path)) continue;
        shard.ordered_index_stale = true;
        distrusted += 1;
    }
    return distrusted;
}

/// The mark, or an empty text when it is missing or not one.
fn readMark(root: []const u8, buf: *[mark_len + 1]u8) []const u8 {
    const io = sysIo();
    var dir = std.Io.Dir.cwd().openDir(io, root, .{}) catch return "";
    defer dir.close(io);
    var file = dir.openFile(io, file_name, .{}) catch return "";
    defer file.close(io);
    const n = file.readPositionalAll(io, buf, 0) catch return "";
    if (n != mark_len or !std.mem.startsWith(u8, buf[0..n], header)) return "";
    return buf[0..n];
}

fn named(mark: []const u8, shard: usize, shard_dir: []const u8) bool {
    if (mark.len != mark_len) return false;
    const hash = (hashOf(shard_dir) catch return false) orelse return false;
    return std.mem.eql(u8, mark[header.len + shard * line_len ..][0..16], &std.fmt.hex(hash));
}
