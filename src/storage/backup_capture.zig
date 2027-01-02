// CANARY: REQ=REQ-AUDIT-BACKUP-ONE-POINT; FEATURE="Backup Restore"; ASPECT=OnePointCopy; STATUS=TESTED; TEST=tests/test_audit_backup_consistency.zig; OWNER=storage; UPDATED=2026-12-22
//! Copies a data directory as it is at one moment, holding its writers off only
//! briefly, and writes the copy as an archive (`graph_archive` layout). The
//! copy is in an unnamed file, so what it takes in memory grows with the number
//! of files and not with their size.
//!
//! `pass` copies every file whose copy is not known to be right, and drops the
//! ones that are gone. A backup makes passes while the store works, then holds
//! the store (`StoreHold`) and repeats them until one finds nothing changed
//! (`settle`). Every file then is as it was when that last pass began, so the
//! archive is what a crash at that moment would have left.
//!
//! What a file's inode, size and times say about a copy: Linux stamps a file
//! before `write` copies the data into it, so a write in progress shows an old
//! stamp and goes on changing the file, for as long as it takes. A copy made
//! while the store works is therefore kept (`Copy.sure`) only if
//!   - a `mark` came first: at a moment when no write was in progress (a brief
//!     `StoreHold`) the file had the inode, size and times it still has; and
//!   - its stamps were older than that moment by more than their resolution,
//!     so a write that began later changed them.
//! Everything else is read again under the hold. Whatever leaves a doubt (a
//! stamp from the future, a clock that was set back, whole-second stamps, a
//! file system whose clock is behind) only makes that more.
//!
//! What is read again is what may have changed, not the whole file, for the two
//! kinds that make up a store (`Kind`): the pause must not grow with the store.
//!   - The WALs and the audit log only grow. What a file held at a `mark` stays
//!     (`Copy.solid`): a failed append is cut off again at its own beginning,
//!     which is behind that, and a checkpoint writes a new file (another inode).
//!     A file emptied, or cut by crash recovery, and written further than before
//!     shows by its bytes just before that point, which are compared.
//!   - The store files are made of pages. What changed on them since they were
//!     copied is in the log that is copied with them, as images of whole pages,
//!     and applied when the restored graph is opened, as after a crash. Only a
//!     checkpoint takes it out of there: the pages in the log as it was before
//!     are then copied again, wherever that is (`Shard`, `retired_logs`), and
//!     what the file grew by. Nothing else of a store file is read twice. An
//!     image takes the place of the whole page, so an older or newer page in
//!     the copy does no harm, but a page read while it was written might: it
//!     may be one that needs no image. So every page is checked when it is read
//!     (`soundPages`).

const std = @import("std");
const graph_archive = @import("geode").graph_archive;
const poll_lock = @import("geode").poll_lock;
const retired_logs = @import("geode").retired_logs;
const gs = @import("graph_storage");
const backup_pages = @import("backup_pages.zig");
const Check = backup_pages.Check;

const io = std.Io.Threaded.global_single_threaded.io();
const Allocator = std.mem.Allocator;

/// Time stamps advance in steps of the kernel's tick (at most 10 ms).
const stamp_step_ns: i96 = 20 * std.time.ns_per_ms;
/// On a file system that keeps whole seconds.
const coarse_stamp_step_ns: i96 = 2 * std.time.ns_per_s;
/// More bytes to read under the hold than this are worth another pass.
pub const small_change: u64 = 1 << 20;
/// So are more than this even if the last pass left no less: a checkpoint
/// writes files anew, and the next pass has them.
pub const large_change: u64 = 8 << 20;
/// A page file that grew by more is copied outside the hold.
const max_growth_under_hold: u64 = 8 << 20;
pub const max_passes_before_hold = 10;
const max_passes_under_hold = 200;

/// What tells one state of a file from another.
const Stamp = struct {
    inode: std.Io.File.INode,
    size: u64,
    mtime: i96,
    ctime: i96,

    fn of(st: std.Io.File.Stat) Stamp {
        return .{ .inode = st.inode, .size = st.size, .mtime = st.mtime.nanoseconds, .ctime = st.ctime.nanoseconds };
    }

    fn latest(self: Stamp) i96 {
        return @max(self.mtime, self.ctime);
    }

    /// Whether a write that began at `moment` or later changed the times.
    fn olderThan(self: Stamp, moment: i96) bool {
        const coarse = @mod(self.mtime, std.time.ns_per_s) == 0 or @mod(self.ctime, std.time.ns_per_s) == 0;
        return self.latest() + (if (coarse) coarse_stamp_step_ns else stamp_step_ns) <= moment;
    }
};

const Copy = struct {
    stamp: Stamp,
    /// The spill file's chunks with its bytes, in order.
    chunks: std.ArrayList(u32) = .empty,
    size: u64 = 0,
    /// Right as long as the file has `stamp`.
    sure: bool = false,
    /// `Kind.grows`: right up to here as long as the file is the same one.
    solid: u64 = 0,
    seen: u32,

    fn deinit(self: *Copy, allocator: Allocator) void {
        self.chunks.deinit(allocator);
    }
};

const Kind = union(enum) {
    whole,
    grows,
    pages: gs.FileId,
};

/// Compared before `Copy.solid`: more than one record of any of the logs, each
/// of which has a sequence number.
const overlap = 64 << 10;
/// How often a page that is no page is read again, and how many of them: more
/// are damaged and not in the middle of a write.
const max_page_reads = 50;
const max_waits_for_pages = 1000;

/// Of a graph, by the name of its directory's path.
const Shard = struct {
    /// The checkpoints up to this manifest counter are in the copies.
    copied: u64,
    /// The pages to copy again are in here; from the logs with these counters.
    changed: retired_logs.Pages = .empty,
    counters: std.ArrayList(u64) = .empty,
    /// This pass copies the files as a whole.
    whole: bool = true,
    /// The last pass over it came to its end, so `copied` holds.
    finished: bool = false,
    /// The pages that this pass copies.
    now: retired_logs.Pages = .empty,

    fn deinit(self: *Shard, allocator: Allocator) void {
        self.changed.deinit(allocator);
        self.now.deinit(allocator);
        self.counters.deinit(allocator);
    }

    /// Whether the log of every checkpoint between the counters was read.
    fn covers(self: *const Shard, from: u64, to: u64) bool {
        if (to < from) return false;
        var c = from;
        while (c < to) : (c += 1) if (std.mem.indexOfScalar(u64, self.counters.items, c) == null) return false;
        return true;
    }
};

const chunk_size = 1 << 20;

/// The copies' bytes: a file that has no name (it is unlinked as soon as it is
/// made, mode 0600), so it is gone when it is closed, however that happens.
/// The unused end of a chunk is a hole.
const Spill = struct {
    file: std.Io.File,
    chunks: u32 = 0,
    free: std.ArrayList(u32) = .empty,

    fn create(allocator: Allocator, dir: []const u8) !Spill {
        var random: [8]u8 = undefined;
        try @import("crypto_backend").Csprng.bytes(&random);
        const path = try std.fmt.allocPrint(allocator, "{s}/.spill.partial-{x}", .{ dir, std.mem.readInt(u64, &random, .little) });
        defer allocator.free(path);
        const file = try std.Io.Dir.cwd().createFile(io, path, .{ .read = true, .exclusive = true, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) });
        errdefer file.close(io);
        try std.Io.Dir.cwd().deleteFile(io, path);
        return .{ .file = file };
    }

    fn take(self: *Spill) !u32 {
        if (self.free.pop()) |chunk| return chunk;
        self.chunks = try std.math.add(u32, self.chunks, 1);
        return self.chunks - 1;
    }

    fn write(self: *Spill, chunk: u32, within: u64, bytes: []const u8) !void {
        try self.file.writePositionalAll(io, bytes, @as(u64, chunk) * chunk_size + within);
    }

    fn read(self: *Spill, chunk: u32, within: u64, into: []u8) !void {
        if (try self.file.readPositionalAll(io, into, @as(u64, chunk) * chunk_size + within) != into.len) return error.UnexpectedEndOfFile;
    }
};

pub const Change = struct {
    files: usize = 0,
    /// Whose copies are not `sure`: the next pass reads them again.
    unsure_files: usize = 0,
};

/// Whether a top-level entry of the data directory stays out.
pub const ExcludeFn = *const fn (name: []const u8, kind: std.Io.File.Kind) bool;

pub const Capture = struct {
    allocator: Allocator,
    data_dir: []const u8,
    exclude: ExcludeFn,
    spill: Spill,
    /// One chunk each: of a file, and of the copy there is of it.
    block: []u8,
    other: []u8,
    copies: std.StringArrayHashMapUnmanaged(Copy) = .empty,
    generation: u32 = 0,
    change: Change = .{},
    marks: std.StringHashMapUnmanaged(Stamp) = .empty,
    marked_at: i96 = 0,
    writers_held: bool = false,
    /// Checks a page read while the store works; without it store files are
    /// read again as a whole.
    page_check: ?*Check = null,
    /// The key of the store.
    key: ?[32]u8 = null,
    logs: ?*retired_logs.Collector = null,
    /// The file of the last error.BackupShardNotCovered. Owned.
    not_covered: ?[]const u8 = null,
    /// The graphs that were open when the last hold began: their logs end with a
    /// whole record. What a crash left of a record is cut off by the opening.
    open: std.StringHashMapUnmanaged(void) = .empty,
    shards: std.StringArrayHashMapUnmanaged(Shard) = .empty,
    page_waits: u32 = 0,
    /// When `settle` gives up (`poll_lock.now`).
    hold_ends: ?u64 = null,
    /// Bytes `settle` read of the store.
    held_bytes: u64 = 0,
    /// Of these, in logs that a checkpoint had replaced.
    held_log_bytes: u64 = 0,

    /// The copy goes to `spill_dir`, which must not be a part of `data_dir`
    /// that is copied, and must have room for it (`dataBytes`).
    pub fn init(allocator: Allocator, data_dir: []const u8, spill_dir: []const u8, exclude: ExcludeFn) !Capture {
        const block = try allocator.alloc(u8, chunk_size);
        errdefer allocator.free(block);
        const other = try allocator.alloc(u8, chunk_size);
        errdefer allocator.free(other);
        return .{
            .allocator = allocator,
            .data_dir = data_dir,
            .exclude = exclude,
            .spill = try .create(allocator, spill_dir),
            .block = block,
            .other = other,
        };
    }

    pub fn deinit(self: *Capture) void {
        for (self.copies.keys()) |k| self.allocator.free(k);
        for (self.copies.values()) |*c| c.deinit(self.allocator);
        self.copies.deinit(self.allocator);
        for (self.shards.keys()) |k| self.allocator.free(k);
        for (self.shards.values()) |*x| x.deinit(self.allocator);
        self.shards.deinit(self.allocator);
        if (self.not_covered) |n| self.allocator.free(n);
        self.clearOpen();
        self.open.deinit(self.allocator);
        self.clearMarks();
        self.marks.deinit(self.allocator);
        self.spill.free.deinit(self.allocator);
        self.spill.file.close(io);
        self.allocator.free(self.block);
        self.allocator.free(self.other);
        self.* = undefined;
    }

    fn clearOpen(self: *Capture) void {
        var it = self.open.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.open.clearRetainingCapacity();
    }

    /// To be called under the hold, before `settle`.
    pub fn noteOpen(self: *Capture, adapter: *@import("geode").graph_storage_adapter.StorageAdapter) !void {
        self.clearOpen();
        const names = try adapter.registeredGraphNames(self.allocator);
        defer {
            for (names) |n| self.allocator.free(n);
            self.allocator.free(names);
        }
        for (names) |n| {
            if (!adapter.hasOpenGraph(n)) continue;
            const name = try self.allocator.dupe(u8, n);
            errdefer self.allocator.free(name);
            try self.open.put(self.allocator, name, {});
        }
    }

    /// About how many bytes there are to copy.
    pub fn dataBytes(self: *Capture) !u64 {
        defer self.clearMarks();
        var newest: i96 = 0;
        try self.markDir(self.data_dir, "", &newest);
        var total: u64 = 0;
        var it = self.marks.valueIterator();
        while (it.next()) |stamp| total +|= stamp.size;
        return total;
    }

    /// Notes every file's stamps. To be called while no write is in progress
    /// (`StoreHold`), and followed by a `pass`.
    pub fn mark(self: *Capture) !void {
        self.clearMarks();
        const now = std.Io.Clock.real.now(io).nanoseconds;
        var newest: i96 = std.math.minInt(i96);
        try self.markDir(self.data_dir, "", &newest);
        // The clock of another machine's file system may be behind this one's.
        self.marked_at = @min(now, newest);
    }

    fn clearMarks(self: *Capture) void {
        var it = self.marks.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.marks.clearRetainingCapacity();
    }

    fn markDir(self: *Capture, path: []const u8, prefix: []const u8, newest: *i96) !void {
        var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (prefix.len == 0 and self.exclude(entry.name, entry.kind)) continue;
            const name = try joined(self.allocator, prefix, entry.name);
            var kept = false;
            defer if (!kept) self.allocator.free(name);
            switch (entry.kind) {
                .file => {
                    const st = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                        error.FileNotFound => continue,
                        else => return err,
                    };
                    const stamp: Stamp = .of(st);
                    newest.* = @max(newest.*, stamp.latest());
                    try self.marks.put(self.allocator, name, stamp);
                    kept = true;
                },
                .directory => {
                    const child = try joined(self.allocator, path, entry.name);
                    defer self.allocator.free(child);
                    try self.markDir(child, name, newest);
                },
                else => {},
            }
        }
    }

    /// A pass with no `mark` before it: `settle` reads every file again.
    pub fn beforeHold(self: *Capture) !void {
        _ = try self.pass();
    }

    /// Passes under the hold, until one finds the directory as copied.
    /// error.BackupShardNotCovered: a store file must be copied as a whole.
    pub fn settle(self: *Capture) !void {
        self.writers_held = true;
        // What was written until now is then known by its stamps.
        poll_lock.sleep(stamp_step_ns);
        for (0..max_passes_under_hold) |_| {
            const c = try self.pass();
            if (c.files == 0 and c.unsure_files == 0) return;
            if (c.files == 0) poll_lock.sleep(2 * std.time.ns_per_ms);
        }
        return error.BackupStoreBusy;
    }

    /// About what `settle` would read. To be called after `mark`, under the
    /// same hold.
    pub fn pendingBytes(self: *Capture) u64 {
        var total: u64 = if (self.logs) |logs| logs.waitingBytes() else 0;
        if (self.page_check) |check| for (self.shards.values()) |*shard| {
            total +|= @as(u64, shard.changed.count()) * check.page.len;
        };
        var it = self.marks.iterator();
        while (it.next()) |mark_| {
            const now = mark_.value_ptr.*;
            const copy = self.copies.getPtr(mark_.key_ptr.*) orelse {
                total +|= now.size;
                continue;
            };
            total +|= switch (self.kindOf(mark_.key_ptr.*)) {
                .pages => now.size -| copy.size,
                .whole => if (copy.sure and std.meta.eql(copy.stamp, now)) 0 else now.size,
                .grows => if (copy.sure and std.meta.eql(copy.stamp, now))
                    0
                else if (copy.stamp.inode == now.inode)
                    now.size -| copy.solid
                else
                    now.size,
            };
        }
        return total;
    }

    pub fn pass(self: *Capture) !Change {
        self.generation += 1;
        self.change = .{};
        try self.copyDir(self.data_dir, "");
        var i: usize = 0;
        while (i < self.copies.count()) {
            if (self.copies.values()[i].seen == self.generation) {
                i += 1;
                continue;
            }
            const name = self.copies.keys()[i];
            if (!changesAnyTime(name)) self.change.files += 1;
            var copy = self.copies.values()[i];
            defer copy.deinit(self.allocator);
            try self.spill.free.appendSlice(self.allocator, copy.chunks.items);
            self.copies.swapRemoveAt(i);
            self.allocator.free(name);
        }
        if (self.page_check != null) try self.readLogs(null);
        return self.change;
    }

    fn copyDir(self: *Capture, path: []const u8, prefix: []const u8) !void {
        var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
            // Gone since it was listed: the next pass sees whether that is all.
            error.FileNotFound => {
                if (prefix.len > 0) self.change.files += 1;
                return;
            },
            else => return err,
        };
        defer dir.close(io);
        const shard = self.page_check != null and isShard(prefix);
        if (shard) try self.beginShard(path, prefix);
        errdefer if (shard) self.shardFailed(prefix);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (prefix.len == 0 and self.exclude(entry.name, entry.kind)) continue;
            const name = try joined(self.allocator, prefix, entry.name);
            defer self.allocator.free(name);
            switch (entry.kind) {
                .file => if (!graph_archive.isExcludedNestedFile(entry.name)) try self.copyFile(dir, entry.name, name),
                .directory => {
                    const child = try joined(self.allocator, path, entry.name);
                    defer self.allocator.free(child);
                    try self.copyDir(child, name);
                },
                else => {},
            }
        }
    }

    /// What to copy again of the store files in `path`. The manifest is read
    /// first: the logs of the checkpoints it counts have all been collected.
    fn beginShard(self: *Capture, path: []const u8, prefix: []const u8) !void {
        const counter = try self.manifestCounter(path);
        var id: [16]u8 = undefined;
        const seen: ?retired_logs.Collector.Seen = if (counter) |c|
            // error-policy: A — not a shard's name: no log was collected under it.
            if (std.fmt.hexToBytes(&id, std.fs.path.basename(prefix))) |_| .{ .shard = id, .counter = c } else |_| null
        else
            null;
        try self.readLogs(seen);
        const gop = try self.shards.getOrPut(self.allocator, prefix);
        if (!gop.found_existing) {
            errdefer self.shards.swapRemoveAt(gop.index);
            gop.key_ptr.* = try self.allocator.dupe(u8, prefix);
            gop.value_ptr.* = .{ .copied = 0 };
        }
        const shard = gop.value_ptr;
        // Damaged, and copied to say so (`backup_damage`). No counter covers this
        // one but itself: every checkpoint writes a manifest that can be read.
        const now = counter orelse std.math.maxInt(u64);
        shard.whole = !shard.finished or !shard.covers(shard.copied, now);
        shard.finished = true;
        shard.copied = now;
        shard.now.deinit(self.allocator);
        shard.now = shard.changed;
        shard.changed = .empty;
        // Of a checkpoint that goes on: its pages may not all be in the files.
        var i: usize = 0;
        while (i < shard.counters.items.len) {
            if (shard.counters.items[i] < now) _ = shard.counters.swapRemove(i) else i += 1;
        }
        if (shard.counters.items.len > 0) shard.changed = try shard.now.clone(self.allocator);
    }

    fn shardFailed(self: *Capture, prefix: []const u8) void {
        if (self.shards.getPtr(prefix)) |shard| shard.finished = false;
    }

    /// Null for a shard without one that can be read.
    fn manifestCounter(self: *Capture, path: []const u8) !?u64 {
        const a = try joined(self.allocator, path, "manifest.a");
        defer self.allocator.free(a);
        const b = try joined(self.allocator, path, "manifest.b");
        defer self.allocator.free(b);
        var newest: ?u64 = null;
        for ([_][]const u8{ a, b }) |file| {
            const m = gs.manifest.Manifest.readFromFileWithKey(self.allocator, file, self.key) catch |err| switch (err) {
                // error-policy: A — what the file holds: it is damaged, and
                // `backup_damage` names it. Any other error says nothing
                // about the file and fails the backup.
                error.ChecksumMismatch, error.FileTooLarge, error.InvalidData, error.InvalidMagic, error.ManifestAuthFailed, error.UnexpectedEndOfFile => continue,
                else => return err,
            } orelse continue;
            newest = @max(newest orelse 0, m.counter);
        }
        return newest;
    }

    /// The pages in the logs that checkpoints have emptied since.
    fn readLogs(self: *Capture, seen: ?retired_logs.Collector.Seen) !void {
        const logs = self.logs orelse return;
        if (logs.outOfRoom()) return error.BackupLogsNoSpace;
        while (logs.take(seen)) |old| {
            defer if (old.file) |f| f.close(io);
            const id = std.fmt.bytesToHex(old.shard, .lower);
            const shard = for (self.shards.keys(), self.shards.values()) |k, *v| {
                if (std.mem.endsWith(u8, k, &id)) break v;
            } else continue; // Not copied yet.
            // One that cannot be read is missed by `Shard.covers`.
            if (old.file) |f| {
                const n = retired_logs.readPages(self.allocator, f, self.key, &shard.changed) catch |err| if (err == error.OutOfMemory) return err else continue;
                if (self.writers_held) {
                    self.held_bytes += n;
                    self.held_log_bytes += n;
                }
            }
            if (std.mem.indexOfScalar(u64, shard.counters.items, old.counter) == null) try shard.counters.append(self.allocator, old.counter);
        }
    }

    fn copyFile(self: *Capture, dir: std.Io.Dir, base: []const u8, name: []const u8) !void {
        const known = self.copies.getPtr(name);
        if (known) |copy| copy.seen = self.generation;
        const vanished = struct {
            fn is(err: anyerror) bool {
                return err == error.FileNotFound;
            }
        }.is;
        const kind = self.kindOf(name);
        if (known) |copy| if (copy.sure and kind != .pages) {
            const st = dir.statFile(io, base, .{ .follow_symlinks = false }) catch |err| {
                if (!vanished(err)) return err;
                self.change.files += 1;
                return;
            };
            if (std.meta.eql(copy.stamp, Stamp.of(st))) return;
        };
        const file = dir.openFile(io, base, .{ .mode = .read_only }) catch |err| {
            if (!vanished(err)) return err;
            self.change.files += 1;
            return;
        };
        defer file.close(io);
        const read_at = std.Io.Clock.real.now(io).nanoseconds;
        const st = try file.stat(io);
        const stamp: Stamp = .of(st);
        const gop = try self.copies.getOrPut(self.allocator, name);
        if (!gop.found_existing) {
            errdefer self.copies.swapRemoveAt(gop.index);
            gop.key_ptr.* = try self.allocator.dupe(u8, name);
            gop.value_ptr.* = .{ .stamp = stamp, .seen = self.generation };
        }
        const copy = gop.value_ptr;
        // Under the hold: unless a write in the same tick, by whoever does not
        // honour the hold, would not show.
        var sure = if (self.writers_held)
            @abs(read_at - stamp.latest()) >= stamp_step_ns
        else if (self.marks.get(name)) |m| std.meta.eql(m, stamp) and stamp.olderThan(self.marked_at) else false;

        const same_file = gop.found_existing and copy.stamp.inode == stamp.inode;
        var read: Read = .{ .same = gop.found_existing and copy.size == st.size };
        switch (kind) {
            .whole => try self.copyRange(file, copy, 0, st.size, &read),
            .grows => {
                const from = if (same_file and st.size >= copy.solid and try self.sameBefore(file, copy)) copy.solid else 0;
                try self.copyRange(file, copy, from, st.size, &read);
                copy.solid = if (read.cut) 0 else if (self.writers_held) st.size else if (self.marks.get(name)) |m|
                    if (m.inode == stamp.inode) @max(from, @min(m.size, st.size)) else from
                else
                    from;
            },
            .pages => |id| {
                const shard = self.shards.getPtr(std.fs.path.dirname(name) orelse "");
                self.copyPages(file, copy, id, st.size, if (same_file) shard else null, &read) catch |err| {
                    if (err == error.BackupShardNotCovered) {
                        const owned = try self.allocator.dupe(u8, name);
                        if (self.not_covered) |n| self.allocator.free(n);
                        self.not_covered = owned;
                    }
                    return err;
                };
                sure = true;
                if (read.cut) self.shardFailed(std.fs.path.dirname(name) orelse "");
            },
        }
        if (read.cut) sure = false;
        const chunks = std.math.divCeil(u64, st.size, chunk_size) catch unreachable;
        try self.spill.free.appendSlice(self.allocator, copy.chunks.items[@intCast(chunks)..]);
        copy.chunks.shrinkRetainingCapacity(@intCast(chunks));
        copy.stamp = stamp;
        copy.size = st.size;
        copy.sure = sure;

        const anytime = changesAnyTime(name);
        if (!sure and !anytime) self.change.unsure_files += 1;
        if (read.same) return;
        if (!anytime) self.change.files += 1;
        if (graph_archive.file_copied_hook) |hook| hook(name);
    }

    /// What reading a file showed.
    const Read = struct {
        /// The copy is as it was.
        same: bool,
        /// Cut while it was read: the next pass copies it again.
        cut: bool = false,
    };

    fn kindOf(self: *const Capture, name: []const u8) Kind {
        if (self.page_check != null) if (backup_pages.pagedFile(name)) |id| return .{ .pages = id };
        return if (onlyGrows(name)) .grows else .whole;
    }

    fn checkTime(self: *const Capture) !void {
        if (!self.writers_held) return;
        if (poll_lock.now() >= self.hold_ends orelse return) return error.BackupHoldTooLong;
    }

    fn readFile(self: *Capture, file: std.Io.File, into: []u8, at: u64) !usize {
        if (self.writers_held) self.held_bytes += into.len;
        return file.readPositionalAll(io, into, at);
    }

    fn copyRange(self: *Capture, file: std.Io.File, copy: *Copy, from: u64, to: u64, read: *Read) !void {
        var at = from;
        while (at < to) at += (try self.copyPart(file, copy, at, to, read)).len;
    }

    /// Copies from `at` to `to` or the end of the chunk; the bytes.
    fn copyPart(self: *Capture, file: std.Io.File, copy: *Copy, at: u64, to: u64, read: *Read) ![]u8 {
        try self.checkTime();
        const i: usize = @intCast(at / chunk_size);
        const within = at % chunk_size;
        const bytes = self.block[0..@intCast(@min(to - at, chunk_size - within))];
        const n = try self.readFile(file, bytes, at);
        if (n != bytes.len) {
            @memset(bytes[n..], 0);
            read.cut = true;
        }
        if (i == copy.chunks.items.len) {
            try copy.chunks.ensureUnusedCapacity(self.allocator, 1);
            copy.chunks.appendAssumeCapacity(try self.spill.take());
        } else if (copy.size >= at + bytes.len) {
            const was = self.other[0..bytes.len];
            try self.spill.read(copy.chunks.items[i], within, was);
            if (std.mem.eql(u8, was, bytes)) return bytes;
        }
        read.same = false;
        try self.spill.write(copy.chunks.items[i], within, bytes);
        return bytes;
    }

    /// Whether the file has the copy's bytes just before `copy.solid`.
    fn sameBefore(self: *Capture, file: std.Io.File, copy: *const Copy) !bool {
        var at = copy.solid -| overlap;
        while (at < copy.solid) {
            const within = at % chunk_size;
            const len: usize = @intCast(@min(copy.solid - at, chunk_size - within));
            if (try self.readFile(file, self.block[0..len], at) != len) return false;
            try self.spill.read(copy.chunks.items[@intCast(at / chunk_size)], within, self.other[0..len]);
            if (!std.mem.eql(u8, self.block[0..len], self.other[0..len])) return false;
            at += len;
        }
        return true;
    }

    /// Copies the pages of `shard.now` and those the file grew by, or all.
    fn copyPages(self: *Capture, file: std.Io.File, copy: *Copy, id: gs.FileId, size: u64, shard: ?*const Shard, read: *Read) !void {
        const page_size = self.page_check.?.page.len;
        var from: u64 = 0;
        if (shard) |s| if (!s.whole and size >= copy.size) {
            from = copy.size - copy.size % page_size;
            var it = s.now.keyIterator();
            while (it.next()) |p| {
                const at = @as(u64, p.id) *| page_size;
                if (p.file != @intFromEnum(id) or at >= from) continue;
                try self.soundPages(file, copy, id, at, at + page_size, read);
            }
        };
        if (self.writers_held and size - from > max_growth_under_hold) return error.BackupShardNotCovered;
        while (from < size) {
            const end = @min(size, (from / chunk_size + 1) * chunk_size);
            try self.soundPages(file, copy, id, from, end, read);
            from = end;
            // So that few logs wait.
            if (!self.writers_held) try self.readLogs(null);
        }
    }

    /// Copies whole pages, within a chunk, and reads one that is being written
    /// again. One that stays as it is and is no page is damaged: `writeTo` says
    /// so.
    fn soundPages(self: *Capture, file: std.Io.File, copy: *Copy, id: gs.FileId, from: u64, to: u64, read: *Read) !void {
        const check = self.page_check.?;
        const page_size = check.page.len;
        const bytes = try self.copyPart(file, copy, from, to, read);
        const again = try self.allocator.alloc(u8, page_size);
        defer self.allocator.free(again);
        var at: usize = 0;
        while (at + page_size <= bytes.len) : (at += page_size) {
            const page = bytes[at..][0..page_size];
            const number = (from + at) / page_size;
            if (check.sound(id, number, page)) continue;
            var changing = false;
            read.same = false;
            const waits = self.page_waits;
            const sound = for (0..max_page_reads) |_| {
                if (self.page_waits >= max_waits_for_pages) break false;
                self.page_waits += 1;
                try self.checkTime();
                poll_lock.sleep(std.time.ns_per_ms);
                if (try self.readFile(file, again, from + at) != page_size) {
                    read.cut = true;
                    break false;
                }
                changing = !std.mem.eql(u8, page, again);
                @memcpy(page, again);
                if (check.sound(id, number, page)) break true;
            } else false;
            if (sound) self.page_waits = waits else if (changing and !read.cut) return error.BackupStoreBusy;
            try self.spill.write(copy.chunks.items[@intCast(from / chunk_size)], from % chunk_size + at, page);
        }
    }

    pub fn has(self: *const Capture, name: []const u8) bool {
        return self.copies.contains(name);
    }

    pub fn sizeOf(self: *const Capture, name: []const u8) ?u64 {
        return if (self.copies.getPtr(name)) |copy| copy.size else null;
    }

    /// Writes the copy of the file `name` into `file`.
    pub fn extract(self: *Capture, name: []const u8, file: std.Io.File) !void {
        const copy = self.copies.getPtr(name) orelse return error.FileNotFound;
        var offset: u64 = 0;
        for (copy.chunks.items) |chunk| {
            const bytes = self.block[0..@intCast(@min(copy.size - offset, chunk_size))];
            try self.spill.read(chunk, 0, bytes);
            try file.writePositionalAll(io, bytes, offset);
            offset += bytes.len;
        }
    }

    /// Writes the archive. `check` sees every file's bytes.
    pub fn writeTo(self: *Capture, w: *std.Io.Writer, check: ?*Check) !void {
        try w.writeAll(graph_archive.magic);
        try w.writeInt(u32, 1, .little);
        try w.writeInt(u32, @intCast(self.copies.count()), .little);
        for (self.copies.keys(), self.copies.values()) |name, copy| {
            try w.writeInt(u32, @intCast(name.len), .little);
            try w.writeAll(name);
            try w.writeInt(u64, copy.size, .little);
            var offset: u64 = 0;
            for (copy.chunks.items) |chunk| {
                const bytes = self.block[0..@intCast(@min(copy.size - offset, chunk_size))];
                try self.spill.read(chunk, 0, bytes);
                if (check) |c| try c.bytesOf(name, offset, bytes);
                try w.writeAll(bytes);
                offset += bytes.len;
            }
        }
    }
};

fn joined(allocator: Allocator, prefix: []const u8, name: []const u8) ![]u8 {
    if (prefix.len == 0) return allocator.dupe(u8, name);
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ prefix, name });
}

/// `<graph id>/graphs/<shard id>`
fn isShard(prefix: []const u8) bool {
    const parent = std.fs.path.dirname(prefix) orelse return false;
    return prefix.len == 72 and std.mem.eql(u8, std.fs.path.basename(parent), "graphs");
}

/// Files that change whatever a backup holds: readers add to the audit logs,
/// and a cluster member's Raft log goes on (its entries are not applied
/// meanwhile, and a restart applies again what the store does not have).
fn changesAnyTime(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "raft/") or
        std.mem.startsWith(u8, std.fs.path.basename(name), "audit.jsonl");
}

/// Files that are only added to. The WALs of the graph shards, the time-series
/// stores and the full-text indexes, and the audit log.
fn onlyGrows(name: []const u8) bool {
    const base = std.fs.path.basename(name);
    for ([_][]const u8{ "graph.wal", "ts.wal", "fts.wal", "audit.jsonl" }) |log| if (std.mem.eql(u8, base, log)) return true;
    return false;
}
