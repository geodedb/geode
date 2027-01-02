// CANARY: REQ=REQ-AUDIT-BACKUP-REFUSES-DAMAGE; FEATURE="Backup Restore"; ASPECT=ManifestLogLabelCheck; STATUS=TESTED; TEST=tests/test_audit_backup_limits.zig; OWNER=storage; UPDATED=2026-12-23
//! What is wrong with the files of a graph's shard that are not made of pages:
//! its manifests, log, label names and list of free pages. What makes the
//! engine refuse to open the shard is found here, in a copy of its files.

const std = @import("std");
const gs = @import("graph_storage");

const Allocator = std.mem.Allocator;

/// Files `checkShard` reads, in the shard's directory.
pub const read_files = [_][]const u8{ "manifest.a", "manifest.b", "labels.dict", "free.store", "wal/graph.uuid", "wal/graph.wal", "wal/graph.wal.ckpt" };
/// Files that only have to be there. Those made of pages are judged page by
/// page, elsewhere.
pub const present_files = [_][]const u8{ "nodes.store", "adj_out.store", "adj_in.store", "props.store", "var.store", "labels.idx", "props.idx", "edges.idx" };

/// Checks the shard `uuid` of the graph whose directory is `root`, and calls
/// `found(ctx, file, what)` for each thing that is wrong; `file` is relative to
/// the shard's directory, and empty for all of it. `pages` are how many each
/// store file has, in `FreeStore.store_order`. `log_ends`: the log must end with
/// a whole record, as that of an open graph does while no write goes on. The directory is a copy: this
/// writes into it. An error says that it could not be checked.
pub fn checkShard(gpa: Allocator, root: []const u8, uuid: [16]u8, key: ?[32]u8, pages: Pages, log_ends: bool, ctx: anytype, comptime found: fn (@TypeOf(ctx), []const u8, []const u8) anyerror!void) !void {
    var buf: [256]u8 = undefined;
    var dir = gs.graph_dir.GraphDir.open(gpa, root, uuid) catch |err| {
        if (ofThisMachine(@errorName(err))) |e| return e;
        return found(ctx, "", try std.fmt.bufPrint(&buf, "the shard's directory cannot be opened ({t})", .{err}));
    };
    defer dir.deinit();
    // First: everything else that opens the log may cut it too.
    if (log_ends and try logIsCut(gpa, dir.path, uuid, key)) try found(ctx, "wal/graph.wal", "it ends within a record");
    var tool = gs.verify.VerifyTool.init(gpa);
    tool.encryption_key = key;
    var result = tool.verifyGraph(&dir, (gs.GraphConfig{ .data_dir = root }).page_size) catch |err| {
        if (ofThisMachine(@errorName(err))) |e| return e;
        return found(ctx, "", try std.fmt.bufPrint(&buf, "it cannot be read ({t})", .{err}));
    };
    defer result.deinit();
    for (result.errors.items) |msg| {
        // "<file>: <what>"
        const colon = std.mem.indexOf(u8, msg, ": ") orelse continue;
        const file = msg[0..colon];
        const what = msg[colon + 2 ..];
        // It knows neither encrypted pages nor the format of free.store.
        if (std.mem.endsWith(u8, file, ".store") and !std.mem.eql(u8, what, "missing")) continue;
        // A new graph has one manifest.
        if (result.manifest_valid and std.mem.startsWith(u8, file, "manifest.") and !try exists(gpa, dir.path, file)) continue;
        if (std.mem.lastIndexOfScalar(u8, what, '(')) |open| {
            if (std.mem.endsWith(u8, what, ")")) if (ofThisMachine(what[open + 1 .. what.len - 1])) |e| return e;
        }
        try found(ctx, file, what);
    }
    checkFreeStore(gpa, dir.path, uuid, key, pages) catch |err| {
        if (ofThisMachine(@errorName(err))) |e| return e;
        try found(ctx, "free.store", try std.fmt.bufPrint(&buf, "invalid ({t})", .{err}));
    };
}

/// The log's own `init` cuts a last record that is not whole, and says nothing.
fn logIsCut(gpa: Allocator, dir: []const u8, uuid: [16]u8, key: ?[32]u8) !bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = try std.fs.path.join(gpa, &.{ dir, "wal" });
    defer gpa.free(path);
    var wal_dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch |err| return if (err == error.FileNotFound) false else err;
    defer wal_dir.close(io);
    const before = wal_dir.statFile(io, "graph.wal", .{}) catch |err| return if (err == error.FileNotFound) false else err;
    // Another error has been found already.
    var log = gs.wal.WalManager.init(gpa, wal_dir, uuid, 0, .{ .encryption_key = key }) catch |err| return if (ofThisMachine(@errorName(err))) |e| e else false;
    log.deinit();
    return (try wal_dir.statFile(io, "graph.wal", .{})).size < before.size;
}

pub const store_order = gs.free_space.FreeStore.store_order;
pub const Pages = [store_order.len]u64;

/// As the engine reads `free.store` when it opens a shard (`loadFreeStore`):
/// not at all when it applied something from the log, since it makes a new one
/// then.
fn checkFreeStore(gpa: Allocator, dir: []const u8, uuid: [16]u8, key: ?[32]u8, pages: Pages) !void {
    if (!gs.free_space.host_layout_supported) return;
    const io = std.Io.Threaded.global_single_threaded.io();
    const path = try std.fs.path.join(gpa, &.{ dir, "free.store" });
    defer gpa.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited) catch |err| return if (err == error.FileNotFound) {} else err;
    defer gpa.free(bytes);
    if (bytes.len == 0) return;
    // A log or manifest that cannot be read has been found already.
    if (appliesLog(gpa, dir, uuid, key) catch |err| return if (ofThisMachine(@errorName(err))) |e| e else {}) return;
    var at: usize = 0;
    for (store_order, pages, 0..) |file, count, i| {
        // Files from before the last two were added end here.
        if (i >= 5 and at >= bytes.len) return;
        var free = try gs.free_space.FreeSpaceManager.initDetached(gpa, file);
        defer free.deinit();
        at += try free.deserializeBounded(bytes[at..], @max(64, count *| 2));
    }
}

/// Whether the shard's log has pages of a committed transaction since the last
/// checkpoint.
fn appliesLog(gpa: Allocator, dir: []const u8, uuid: [16]u8, key: ?[32]u8) !bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    const a = try std.fs.path.join(gpa, &.{ dir, "manifest.a" });
    defer gpa.free(a);
    const b = try std.fs.path.join(gpa, &.{ dir, "manifest.b" });
    defer gpa.free(b);
    const manifest = try gs.manifest.Manifest.readSelected(gpa, a, b, key);
    const wal_path = try std.fs.path.join(gpa, &.{ dir, "wal" });
    defer gpa.free(wal_path);
    var wal_dir = try std.Io.Dir.cwd().openDir(io, wal_path, .{});
    defer wal_dir.close(io);
    var log = try gs.wal.WalManager.init(gpa, wal_dir, uuid, manifest.last_checkpoint_lsn, .{ .encryption_key = key });
    defer log.deinit();
    const Seen = struct {
        gpa: Allocator,
        /// Transactions with pages.
        txns: std.AutoHashMapUnmanaged(u64, void) = .empty,

        fn visit(self: *@This(), rec: *const gs.wal_record.WalRecord) anyerror!void {
            switch (rec.record_type) {
                .page_update => try self.txns.put(self.gpa, rec.txn_id, {}),
                .commit_txn => if (self.txns.contains(rec.txn_id)) return error.Committed,
                else => {},
            }
        }
    };
    var seen: Seen = .{ .gpa = gpa };
    defer seen.txns.deinit(gpa);
    var failure: ?gs.wal.ReplayFailure = null;
    log.forEachFromStrict(manifest.last_checkpoint_lsn + 1, gpa, &failure, &seen, Seen.visit) catch |err| return if (err == error.Committed) true else err;
    return false;
}

/// Errors that say nothing about the files.
fn ofThisMachine(name: []const u8) ?anyerror {
    inline for (.{ error.OutOfMemory, error.NoSpaceLeft, error.DiskQuota, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded }) |err| {
        if (std.mem.eql(u8, name, @errorName(err))) return err;
    }
    return null;
}

fn exists(gpa: Allocator, dir: []const u8, file: []const u8) !bool {
    const path = try std.fs.path.join(gpa, &.{ dir, file });
    defer gpa.free(path);
    std.Io.Dir.cwd().access(std.Io.Threaded.global_single_threaded.io(), path, .{}) catch |err| return if (err == error.FileNotFound) false else err;
    return true;
}
