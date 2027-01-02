// CANARY: REQ=REQ-AUDIT-BACKUP-CHANGED-PAGES; FEATURE="Backup Restore"; ASPECT=ChangedPagesFromLog; STATUS=TESTED; TEST=tests/test_audit_backup_limits.zig; OWNER=storage; UPDATED=2026-12-24
//! Which pages of a shard changed while a backup copies its store files.
//!
//! Every change to a page is logged as an image of it before the page can
//! reach its file, and a checkpoint is what empties the log. So a copy of a
//! store file is made right by the log that is copied with it, unless there was
//! a checkpoint since: then the pages in the log as it was before that
//! checkpoint must be copied again. Such a log is replaced by a new file, so an
//! open descriptor keeps it: `beforeCheckpoint` opens it, for every
//! `Collector`, and whoever copies reads the page numbers from it (`readPages`).
//!
//! The copier compares the manifests' counters, which every checkpoint that
//! writes something advances, with those of the logs it got. A checkpoint it got
//! no log of (made while a graph is opened, or there was no place or descriptor
//! left) shows by that. So a log is only given out once the counter it goes with
//! was advanced: before that more changes can be written to it.

const std = @import("std");
const builtin = @import("builtin");
const gs = @import("graph_storage");
const wal = @import("wal");

const io = std.Io.Threaded.global_single_threaded.io();
const Allocator = std.mem.Allocator;

pub const Page = packed struct(u64) { id: u56, file: u8 };
pub const Pages = std.AutoHashMapUnmanaged(Page, void);

pub const Log = struct {
    shard: [16]u8,
    /// Of the manifest the log goes with.
    counter: u64,
    /// Null for a log that had no records.
    file: ?std.Io.File,
    size: u64 = 0,
    /// Its checkpoint has ended, and advanced the counter.
    replaced: bool = false,

    fn close(self: Log) void {
        if (self.file) |f| f.close(io);
    }
};

/// One descriptor each. A copier that is this far behind copies the shard again.
const max_waiting = 256;

/// The disk space of a replaced log is not free before it is closed, and the
/// store's writers need it: the logs that wait never take more than what is
/// left. Past that they are all given up (`Collector.no_room`).
/// A lower limit, for tests.
pub var max_kept_bytes: u64 = std.math.maxInt(u64);

pub const Collector = struct {
    waiting: [max_waiting]Log = undefined,
    len: usize = 0,
    /// Of the logs in `waiting`.
    bytes: u64 = 0,
    no_room: bool = false,
    next: ?*Collector = null,

    /// `self` must not move until `stop`.
    pub fn start(self: *Collector) void {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        self.next = first;
        first = self;
        _ = active.fetchAdd(1, .release);
    }

    pub fn stop(self: *Collector) void {
        {
            mutex.lockUncancelable(io);
            defer mutex.unlock(io);
            var at = &first;
            while (at.*.? != self) at = &at.*.?.next;
            at.* = self.next;
            _ = active.fetchSub(1, .release);
        }
        for (self.waiting[0..self.len]) |log| log.close();
        self.len = 0;
        self.bytes = 0;
    }

    /// What the manifest file of a shard says: every checkpoint before this
    /// counter has written it, even if it has not ended yet.
    pub const Seen = struct { shard: [16]u8, counter: u64 };

    /// The caller closes its file.
    pub fn take(self: *Collector, seen: ?Seen) ?Log {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        for (self.waiting[0..self.len], 0..) |log, i| {
            if (log.replaced) return self.remove(i);
            const s = seen orelse continue;
            if (log.counter < s.counter and std.mem.eql(u8, &log.shard, &s.shard)) return self.remove(i);
        }
        return null;
    }

    fn remove(self: *Collector, i: usize) Log {
        const log = self.waiting[i];
        self.len -= 1;
        self.bytes -= log.size;
        self.waiting[i] = self.waiting[self.len];
        return log;
    }

    pub fn waitingBytes(self: *Collector) u64 {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        return self.bytes;
    }

    pub fn outOfRoom(self: *Collector) bool {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        return self.no_room;
    }
};

var mutex: std.Io.Mutex = .init;
var first: ?*Collector = null;
var active: std.atomic.Value(u32) = .init(0);

/// To be called before a checkpoint of `engine`, with its writers held off.
pub fn beforeCheckpoint(engine: *gs.ShardedGraphEngine) void {
    if (active.load(.acquire) == 0) return;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const room = @min(max_kept_bytes, freeSpace(engine) orelse std.math.maxInt(u64));
    for (engine.shards) |shard| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/wal/graph.wal", .{shard.graph_dir.path}) catch continue;
        var at = first;
        while (at) |c| : (at = c.next) {
            if (c.len == max_waiting or c.no_room) continue;
            const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch continue;
            const size = file.length(io) catch 1;
            if (size == 0) {
                file.close(io);
                c.waiting[c.len] = .{ .shard = shard.graph_dir.graph_uuid, .counter = shard.manifest.counter, .file = null };
                c.len += 1;
                continue;
            }
            c.waiting[c.len] = .{ .shard = shard.graph_dir.graph_uuid, .counter = shard.manifest.counter, .file = file, .size = size };
            c.len += 1;
            c.bytes +|= size;
            if (c.bytes <= room) continue;
            c.no_room = true;
            for (c.waiting[0..c.len]) |log| log.close();
            c.len = 0;
            c.bytes = 0;
        }
    }
}

fn freeSpace(engine: *gs.ShardedGraphEngine) ?u64 {
    if (engine.shards.len == 0) return null;
    var dir = std.Io.Dir.cwd().openDir(io, engine.shards[0].graph_dir.path, .{}) catch return null;
    defer dir.close(io);
    return @import("disk_space.zig").free(dir);
}

/// To be called after it. A shard that had nothing to write has its log still,
/// and that one must not count as the log of the next checkpoint, which may find
/// no place.
pub fn afterCheckpoint(engine: *gs.ShardedGraphEngine) void {
    if (active.load(.acquire) == 0) return;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    for (engine.shards) |shard| {
        var at = first;
        while (at) |c| : (at = c.next) {
            var i: usize = 0;
            while (i < c.len) {
                const log = &c.waiting[i];
                if (log.replaced or !std.mem.eql(u8, &log.shard, &shard.graph_dir.graph_uuid)) {
                    i += 1;
                } else if (log.counter != shard.manifest.counter) {
                    log.replaced = true;
                    i += 1;
                } else c.remove(i).close();
            }
        }
    }
}

/// Adds the pages that `file`, a shard's log, has images of; the bytes read.
/// An error if it is not made of records from the beginning to the end.
pub fn readPages(allocator: Allocator, file: std.Io.File, key: ?[32]u8, pages: *Pages) !u64 {
    const buffer = try allocator.alloc(u8, 256 << 10);
    defer allocator.free(buffer);
    var file_reader = file.reader(io, buffer);
    const Source = struct {
        r: *std.Io.Reader,

        pub fn readPositionalAll(self: @This(), _: std.Io, into: []u8, _: u64) !usize {
            return self.r.readSliceShort(into);
        }
    };
    const source: Source = .{ .r = &file_reader.interface };
    var blob: ?[]u8 = null;
    defer if (blob) |b| {
        std.crypto.secureZero(u8, b);
        allocator.free(b);
    };
    const size = try file.length(io);
    var at: u64 = 0;
    while (at < size) {
        var head: [wal.RECORD_HEADER_SIZE]u8 = undefined;
        if (try source.r.readSliceShort(&head) != head.len) return error.InvalidLog;
        if (key) |k| {
            if (!wal.encryption.isEncrypted(&head)) return error.InvalidLog;
            const record = try wal.encryption.readEncryptedBlobReuse(allocator, source, &head, &blob) orelse return error.InvalidLog;
            const plain = try wal.encryption.decryptRecordInPlace(&k, record.blob);
            if (plain.len < wal.RECORD_HEADER_SIZE) return error.InvalidLog;
            try addPage(allocator, plain[wal.RECORD_HEADER_SIZE..], pages);
            at += record.total_on_disk;
        } else {
            const len = std.mem.readInt(u32, head[8..12], .little);
            var start: [record_head]u8 = undefined;
            const part = start[0..@min(len, start.len)];
            if (try source.r.readSliceShort(part) != part.len) return error.InvalidLog;
            try addPage(allocator, part, pages);
            const rest = @as(usize, len) - part.len + wal.RECORD_CRC_SIZE;
            if (try source.r.discardShort(rest) != rest) return error.InvalidLog;
            at += wal.RECORD_HEADER_SIZE + @as(u64, len) + wal.RECORD_CRC_SIZE;
        }
    }
    return at;
}

/// LSN, transaction, type, file, page: `gs.wal_record.WalRecord.deserialize`.
const record_head = 26;

fn addPage(allocator: Allocator, record: []const u8, pages: *Pages) !void {
    if (record.len < record_head) return error.InvalidLog;
    if (record[16] != @intFromEnum(gs.wal_record.WalRecordType.page_update)) return;
    const id = std.math.cast(u56, std.mem.readInt(u64, record[18..26], .little)) orelse return error.InvalidLog;
    try pages.put(allocator, .{ .file = record[17], .id = id }, {});
}
