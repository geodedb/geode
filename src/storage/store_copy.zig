// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

//! Copies of a store's files that leave the store as it is (`geode storage
//! verify` and `repair`).

const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const io = std.Io.Threaded.global_single_threaded.io();
const cwd = std.Io.Dir.cwd;

pub const Unread = struct {
    /// Relative to the store.
    path: []const u8,
    what: []const u8,
};

pub const Copier = struct {
    gpa: Allocator,
    arena: Allocator,
    /// The whole store, whatever part of it is copied.
    src: std.Io.Dir,
    /// The directory the copies are made in.
    work: []const u8,
    /// Entries of the store itself that are left out.
    skip: []const []const u8,
    /// Files left out by their name, wherever they lie.
    skip_anywhere: []const []const u8 = &.{},
    /// Leave out the signing seed of an audit log, whatever the log is called.
    skip_audit_seeds: bool = false,
    /// Ends the message that there is no room: how to name another place.
    elsewhere: []const u8,
    /// How often the store has to fit there.
    copies: u64 = 1,
    /// Files that could not be read to their end; copied as far as they go.
    unread: std.ArrayList(Unread) = .empty,
    room_checked: bool = false,

    /// `prefix` is the path of `from` in the store.
    pub fn copyTree(self: *Copier, from: std.Io.Dir, to: std.Io.Dir, prefix: []const u8) anyerror!void {
        var it = from.iterate();
        while (try it.next(io)) |e| {
            if (prefix.len == 0 and isOneOf(e.name, self.skip) or isOneOf(e.name, self.skip_anywhere)) continue;
            if (self.skip_audit_seeds and try self.isAuditSeed(from, e.name)) continue;
            const path = if (prefix.len == 0) try self.arena.dupe(u8, e.name) else try std.fmt.allocPrint(self.arena, "{s}/{s}", .{ prefix, e.name });
            const kind = if (e.kind == .sym_link or e.kind == .unknown) (from.statFile(io, e.name, .{}) catch continue).kind else e.kind;
            switch (kind) {
                .directory => {
                    var in = from.openDir(io, e.name, .{ .iterate = true }) catch |err| {
                        try self.unreadable(path, err);
                        continue;
                    };
                    defer in.close(io);
                    try to.createDir(io, e.name, .fromMode(0o700));
                    var out = try to.openDir(io, e.name, .{});
                    defer out.close(io);
                    try self.copyTree(in, out, path);
                },
                .file => {
                    const in = from.openFile(io, e.name, .{}) catch |err| {
                        try self.unreadable(path, err);
                        continue;
                    };
                    defer in.close(io);
                    const out = try to.createFile(io, e.name, .{ .exclusive = true, .permissions = .fromMode(0o600) });
                    defer out.close(io);
                    if (try self.copyFile(in, out)) |err| try self.unreadable(path, err);
                },
                else => {},
            }
        }
    }

    /// `<log>.key`, beside the public key `<log>.pub`.
    fn isAuditSeed(self: *Copier, dir: std.Io.Dir, name: []const u8) !bool {
        if (!std.mem.endsWith(u8, name, ".key")) return false;
        const public = try std.fmt.allocPrint(self.arena, "{s}.pub", .{name[0 .. name.len - ".key".len]});
        dir.access(io, public, .{}) catch return false;
        return true;
    }

    fn unreadable(self: *Copier, path: []const u8, err: anyerror) !void {
        try self.unread.append(self.arena, .{ .path = path, .what = try std.fmt.allocPrint(self.arena, "the file system cannot read it ({t})", .{err}) });
    }

    /// Returns the error reading `in`, if there was one. Shares the blocks
    /// where the file system can, and leaves holes where only zeros are.
    fn copyFile(self: *Copier, in: std.Io.File, out: std.Io.File) !?anyerror {
        if (comptime builtin.os.tag == .linux) {
            const FICLONE = 0x40049409;
            if (std.os.linux.errno(std.os.linux.ioctl(out.handle, FICLONE, @intCast(in.handle))) == .SUCCESS) return null;
        }
        // Only a copy that shares no blocks needs room.
        if (!self.room_checked) try requireSpace(self.work, try treeSize(self.src, self.skip) *| self.copies, self.elsewhere);
        self.room_checked = true;
        const block = try self.gpa.alloc(u8, 1 << 20);
        defer self.gpa.free(block);
        var at: u64 = 0;
        while (true) {
            const n = in.readPositionalAll(io, block, at) catch |err| return err;
            if (n > 0 and !std.mem.allEqual(u8, block[0..n], 0)) try out.writePositionalAll(io, block[0..n], at);
            at += n;
            if (n < block.len) break;
        }
        try out.setLength(io, at);
        return null;
    }
};

/// `target` as an absolute path: absent or an empty directory, neither in the
/// store nor around it.
pub fn newTarget(arena: Allocator, data: []const u8, target: []const u8) ![]const u8 {
    const name = std.fs.path.basename(target);
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.InvalidTarget;
    const parent = cwd().realPathFileAlloc(io, std.fs.path.dirname(target) orelse ".", arena) catch return error.TargetParentMissing;
    const path = try std.fs.path.join(arena, &.{ parent, name });
    if (cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false })) |opened| {
        var dir = opened;
        defer dir.close(io);
        var it = dir.iterate();
        if (try it.next(io) != null) return error.TargetNotEmpty;
    } else |err| switch (err) {
        error.FileNotFound => {},
        error.NotDir, error.SymLinkLoop => return error.TargetNotEmpty,
        else => return err,
    }
    if (isInside(path, data) or isInside(data, path)) return error.TargetInsideStore;
    return path;
}

fn isInside(path: []const u8, dir: []const u8) bool {
    return std.mem.startsWith(u8, path, dir) and (path.len == dir.len or path[dir.len] == '/');
}

/// Linux only.
pub fn syncDir(path: []const u8) !void {
    var dir = try cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    if (std.os.linux.errno(std.os.linux.fsync(dir.handle)) != .SUCCESS) return error.SyncFailed;
}

fn isOneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// 32 hexadecimal digits: the directory of a graph or of a shard.
pub fn isGraphDir(name: []const u8) bool {
    if (name.len != 32) return false;
    for (name) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn treeSize(dir: std.Io.Dir, skip: []const []const u8) !u64 {
    var total: u64 = 0;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (isOneOf(e.name, skip)) continue;
        const st = dir.statFile(io, e.name, .{}) catch continue;
        switch (st.kind) {
            .file => total += st.size,
            .directory => {
                var sub = dir.openDir(io, e.name, .{ .iterate = true }) catch continue;
                defer sub.close(io);
                total += try treeSize(sub, skip);
            },
            else => {},
        }
    }
    return total;
}

/// Room in `work` for `bytes`, before anything is copied. The replay of a log
/// can need as much again as the log; that much is not asked for.
fn requireSpace(work: []const u8, bytes: u64, elsewhere: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, work, .{});
    defer dir.close(io);
    const free = freeSpace(dir) orelse return;
    if (bytes +| bytes / 10 <= free) return;
    std.debug.print("The copy of the store needs {d} bytes in {s}, and {d} are free ({s}).\n", .{ bytes +| bytes / 10, work, free, elsewhere });
    return error.NoSpaceLeft;
}

/// Bytes free for this process in the file system `dir` is on; null where the
/// system does not say.
fn freeSpace(dir: std.Io.Dir) ?u64 {
    if (comptime builtin.os.tag != .linux or @bitSizeOf(usize) != 64) return null;
    const Statfs = extern struct { type: isize, bsize: isize, blocks: u64, bfree: u64, bavail: u64, files: u64, ffree: u64, fsid: [2]i32, namelen: isize, frsize: isize, flags: isize, spare: [4]isize };
    const linux = std.os.linux;
    var st: Statfs = undefined;
    if (linux.errno(linux.syscall2(.fstatfs, @bitCast(@as(isize, dir.handle)), @intFromPtr(&st))) != .SUCCESS) return null;
    const unit = if (st.frsize > 0) st.frsize else st.bsize;
    return std.math.mul(u64, st.bavail, std.math.cast(u64, unit) orelse return null) catch null;
}
