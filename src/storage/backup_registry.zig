// CANARY: REQ=REQ-AUDIT-BACKUP-REGISTRY; FEATURE="Backup Restore"; ASPECT=OwnNameAndSharedList; STATUS=TESTED; TEST=tests/test_audit_access_backup.zig; OWNER=storage; UPDATED=2026-12-23
//! The names (`full_<id>.backup`) and the list (`metadata.json`) of a backup
//! directory, for requests that run at once.
//!
//! An id was the current millisecond, so two backups at once shared one file,
//! and the refused one deleted the other's. And every server backup wrote the
//! list anew with itself alone in it, so a restore to an earlier time found
//! nothing. A name is now reserved by creating its file, and the list is only
//! changed whole, under the directory's lock.

const std = @import("std");
const builtin = @import("builtin");
const backup = @import("backup.zig");
const geode = @import("geode");
const request_check = geode.security.request_check;
const logging = @import("logging");
const log = logging.scoped("storage");
const Attr = logging.Attr;
const Entry = backup.BackupMetadata;

pub const list_name = "metadata.json";
const list_tmp_name = "metadata.json.tmp";
const lock_name = ".metadata.lock";
/// How long a change of the list waits for others to finish theirs. A backup
/// holds the store's lock, shared, meanwhile.
const lock_wait_ms = 5_000;
/// About 100,000 backups.
const max_list_bytes = 16 << 20;

const perms: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);

fn fs() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

// Nothing is acquired under `list_mutex` but `pending_mutex`, a leaf, and what
// the request's access check takes (the account caches).
var list_mutex: std.Io.Mutex = .init;
var pending_mutex: std.Io.Mutex = .init;
/// Ids of this process whose backup is not listed yet, so that another
/// request's `Lock.update` does not take the file for a forgotten one.
var pending: std.ArrayList(u64) = .empty;

pub fn randomId() !u64 {
    var bytes: [8]u8 = undefined;
    try fs().randomSecure(&bytes);
    return std.mem.readInt(u64, &bytes, .little);
}

pub fn fileName(buf: *[32]u8, id: u64) []const u8 {
    return std.fmt.bufPrint(buf, "full_{x}.backup", .{id}) catch unreachable;
}

/// Null unless `fileName` of the id is `name`: the list leads to a file by its
/// id, so a file under another spelling could not be found again.
pub fn idFromName(name: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, name, "full_") or !std.mem.endsWith(u8, name, ".backup")) return null;
    if (name.len <= "full_".len + ".backup".len) return null;
    const id = std.fmt.parseInt(u64, name["full_".len .. name.len - ".backup".len], 16) catch return null;
    var buf: [32]u8 = undefined;
    return if (std.mem.eql(u8, fileName(&buf, id), name)) id else null;
}

/// A new backup's name: the file `path` was created for it, empty, and is
/// the caller's to write or to rename its own file onto.
pub const Reserved = struct {
    allocator: std.mem.Allocator,
    dir: []const u8,
    id: u64,
    path: []u8,
    settled: bool = false,
    /// Refused, and its file could not be deleted: never listed.
    stuck: bool = false,

    /// List the finished backup, unless its request lost its access while it
    /// waited for the list.
    pub fn list(self: *Reserved, entry: Entry) !void {
        var lock = try Lock.take(self.dir);
        defer lock.release();
        request_check.again() catch |err| {
            try self.drop();
            return err;
        };
        try lock.update(self.allocator, entry, &.{});
        self.settled = true;
    }

    /// Delete it. The caller hears when that fails: a backup nobody may have
    /// is not left behind unnoticed.
    pub fn drop(self: *Reserved) !void {
        self.settled = true;
        errdefer self.stuck = true;
        try deleteFile(self.path);
    }

    pub fn deinit(self: *Reserved) void {
        // error-policy: A — deleteFile logs it; the failure that led here is the one reported.
        if (!self.settled) self.drop() catch {};
        if (!self.stuck) forget(self.id);
        self.allocator.free(self.path);
    }
};

/// `dir` must outlive the result.
pub fn reserve(allocator: std.mem.Allocator, dir: []const u8) !Reserved {
    while (true) {
        const id = try randomId();
        var name: [32]u8 = undefined;
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, fileName(&name, id) });
        errdefer allocator.free(path);
        {
            pending_mutex.lockUncancelable(fs());
            defer pending_mutex.unlock(fs());
            try pending.append(std.heap.smp_allocator, id);
        }
        const file = std.Io.Dir.cwd().createFile(fs(), path, .{ .exclusive = true, .permissions = perms }) catch |err| {
            forget(id);
            if (err != error.PathAlreadyExists) return err;
            allocator.free(path);
            continue;
        };
        file.close(fs());
        return .{ .allocator = allocator, .dir = dir, .id = id, .path = path };
    }
}

fn forget(id: u64) void {
    pending_mutex.lockUncancelable(fs());
    defer pending_mutex.unlock(fs());
    if (std.mem.indexOfScalar(u64, pending.items, id)) |at| _ = pending.swapRemove(at);
}

fn isPending(id: u64) bool {
    pending_mutex.lockUncancelable(fs());
    defer pending_mutex.unlock(fs());
    return std.mem.indexOfScalar(u64, pending.items, id) != null;
}

fn deleteFile(path: []const u8) !void {
    std.Io.Dir.cwd().deleteFile(fs(), path) catch |err| {
        if (err == error.FileNotFound) return;
        log.err("the backup of a failed request could not be deleted; delete it by hand", &.{
            Attr.string("path", path),
            Attr.string("error", @errorName(err)),
        });
        return error.BackupNotDeleted;
    };
}

/// Delete a listed backup: the file first, whatever becomes of the list. An
/// entry without a file is passed over by a restore and goes with the next
/// change of the list.
pub fn discard(allocator: std.mem.Allocator, dir: []const u8, id: u64) !void {
    var name: [32]u8 = undefined;
    const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, fileName(&name, id) });
    defer allocator.free(path);
    try deleteFile(path);
    var lock = Lock.take(dir) catch |err| {
        // error-policy: B — nobody can have the backup any more, which is what the caller asked for.
        log.warn("the list of backups still names a deleted one", &.{ Attr.string("path", path), Attr.string("error", @errorName(err)) });
        return;
    };
    defer lock.release();
    try lock.update(allocator, null, &.{id});
}

/// The list as it is. error.FileNotFound without one; error.BackupListUnreadable
/// when it does not parse.
pub fn read(allocator: std.mem.Allocator, dir: std.Io.Dir) !std.json.Parsed([]Entry) {
    const data = try dir.readFileAlloc(fs(), list_name, allocator, .limited(max_list_bytes));
    defer allocator.free(data);
    return std.json.parseFromSlice([]Entry, allocator, data, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BackupListUnreadable,
    };
}

/// The right to change a directory's list: one holder in this process and,
/// where the filesystem has locks, among all.
pub const Lock = struct {
    dir: std.Io.Dir,
    file: std.Io.File,

    /// error.BackupListBusy when others hold it for `lock_wait_ms`.
    pub fn take(path: []const u8) !Lock {
        const io = fs();
        const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + lock_wait_ms;
        while (!list_mutex.tryLock()) try napUntil(deadline);
        errdefer list_mutex.unlock(io);
        var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        errdefer dir.close(io);
        while (true) {
            const file = dir.createFile(io, lock_name, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true, .permissions = perms }) catch |err| switch (err) {
                error.WouldBlock => {
                    try napUntil(deadline);
                    continue;
                },
                error.FileLocksUnsupported => try dir.createFile(io, lock_name, .{ .truncate = false, .permissions = perms }),
                else => return err,
            };
            return .{ .dir = dir, .file = file };
        }
    }

    fn napUntil(deadline_ms: i64) error{BackupListBusy}!void {
        const io = fs();
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline_ms) return error.BackupListBusy;
        io.sleep(.fromMilliseconds(10), .awake) catch {}; // error-policy: A — an early wake only asks again sooner.
    }

    pub fn release(self: *Lock) void {
        const io = fs();
        self.file.close(io);
        self.dir.close(io);
        list_mutex.unlock(io);
    }

    /// Read the list, take out `gone`, whatever has no file any more and what
    /// is there twice, add `new` and every whole backup file the list does not
    /// name, and replace the list. One that does not parse is kept beside the
    /// new one.
    pub fn update(self: *Lock, allocator: std.mem.Allocator, new: ?Entry, gone: []const u64) !void {
        const io = fs();
        var entries: std.ArrayList(Entry) = .empty;
        defer entries.deinit(allocator);
        var known: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer known.deinit(allocator);
        for (gone) |id| try known.put(allocator, id, {});
        if (new) |e| try known.put(allocator, e.backup_id, {});
        if (read(allocator, self.dir)) |parsed| {
            defer parsed.deinit();
            for (parsed.value) |e| {
                if ((try known.getOrPut(allocator, e.backup_id)).found_existing) continue;
                if (try self.hasFile(e.backup_id)) try entries.append(allocator, e);
            }
        } else |err| switch (err) {
            error.FileNotFound => {},
            error.BackupListUnreadable => try self.keepAside(),
            else => return err,
        }
        if (new) |e| try entries.append(allocator, e);
        try self.addForgotten(allocator, &entries, &known);

        const json = try std.json.Stringify.valueAlloc(allocator, entries.items, .{});
        defer allocator.free(json);
        {
            const f = try self.dir.createFile(io, list_tmp_name, .{ .permissions = perms });
            defer f.close(io);
            try f.writeStreamingAll(io, json);
            try f.sync(io);
        }
        try self.dir.rename(list_tmp_name, self.dir, list_name, io);
        if (comptime builtin.os.tag == .linux) {
            // error-policy: C — the list is in place; only a power failure now could bring the old one back.
            if (std.os.linux.errno(std.os.linux.fsync(self.dir.handle)) != .SUCCESS) log.warn("the backup directory could not be synced", &.{});
        }
    }

    fn hasFile(self: *Lock, id: u64) !bool {
        var name: [32]u8 = undefined;
        self.dir.access(fs(), fileName(&name, id), .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }

    fn keepAside(self: *Lock) !void {
        var buf: [64]u8 = undefined;
        const aside = try std.fmt.bufPrint(&buf, list_name ++ ".unreadable-{x}", .{try randomId()});
        try self.dir.rename(list_name, self.dir, aside, fs());
        log.err("the list of backups cannot be read; it is kept aside and a new one is made from the backup files", &.{
            Attr.string("kept_as", aside),
        });
    }

    /// Only the 48 bytes of the header are read of each; a restore checks the
    /// rest.
    fn addForgotten(self: *Lock, allocator: std.mem.Allocator, entries: *std.ArrayList(Entry), known: *const std.AutoHashMapUnmanaged(u64, void)) !void {
        var it = self.dir.iterate();
        while (try it.next(fs())) |file| {
            if (file.kind != .file) continue;
            const id = idFromName(file.name) orelse {
                if (std.mem.startsWith(u8, file.name, "full_") and std.mem.endsWith(u8, file.name, ".backup")) log.warn("a backup file that was renamed is not listed; restore it by its path", &.{Attr.string("file", file.name)});
                continue;
            };
            if (known.contains(id) or isPending(id)) continue;
            const got = backup.readBackupHeaderAt(self.dir, file.name, false) catch |err| switch (err) {
                error.InvalidBackupFile, error.BackupFileNotFound => continue,
                else => {
                    log.warn("a backup file is not in the list and cannot be read", &.{
                        Attr.string("file", file.name),
                        Attr.string("error", @errorName(err)),
                    });
                    continue;
                },
            };
            if (got.header.payload_len +| @sizeOf(backup.BackupHeader) != got.file_size) continue;
            try entries.append(allocator, .{
                .backup_id = id,
                .timestamp = got.header.timestamp,
                .backup_type = got.header.backup_type,
                .size_bytes = got.file_size,
                .compression = got.header.compression,
                .encrypted = got.header.encrypted,
                .checksum = got.header.checksum,
            });
            log.info("a backup file that was not in the list is in it again", &.{Attr.string("file", file.name)});
        }
    }
};
