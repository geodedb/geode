//! Which file is at an audit log's path: the one the server has open, or one
//! that somebody put there after moving the log away (logrotate's `create`).

const std = @import("std");
const builtin = @import("builtin");

pub const Id = struct { dev: u64, ino: u64, mode: u32, uid: u32, nlink: u64, size: u64 };

/// The file at `path`, a symbolic link followed or not.
pub fn ofPath(path: []const u8, follow: bool) !Id {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    return stat(std.posix.AT.FDCWD, try std.fmt.bufPrintZ(&buf, "{s}", .{path}), if (follow) 0 else std.posix.AT.SYMLINK_NOFOLLOW);
}

pub fn ofFile(file: std.Io.File) !Id {
    if (comptime builtin.os.tag == .linux) return stat(file.handle, "", std.os.linux.AT.EMPTY_PATH);
    var st: std.c.Stat = undefined;
    if (std.c.fstat(file.handle, &st) != 0) return error.StatFailed;
    return fromC(st);
}

fn stat(dir: std.posix.fd_t, path: [:0]const u8, flags: u32) !Id {
    if (comptime builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        return switch (linux.errno(linux.statx(dir, path, flags, .{ .TYPE = true, .MODE = true, .UID = true, .INO = true, .NLINK = true, .SIZE = true }, &st))) {
            .SUCCESS => .{ .dev = @as(u64, st.dev_major) << 32 | st.dev_minor, .ino = st.ino, .mode = st.mode, .uid = st.uid, .nlink = st.nlink, .size = st.size },
            .NOENT => error.FileNotFound,
            else => error.StatFailed,
        };
    }
    var st: std.c.Stat = undefined;
    if (std.c.fstatat(dir, path, &st, flags) != 0) {
        return if (std.c.errno(@as(c_int, -1)) == .NOENT) error.FileNotFound else error.StatFailed;
    }
    return fromC(st);
}

fn fromC(st: std.c.Stat) Id {
    return .{ .dev = @bitCast(@as(i64, st.dev)), .ino = @intCast(st.ino), .mode = st.mode, .uid = st.uid, .nlink = st.nlink, .size = @intCast(st.size) };
}

pub fn same(a: Id, b: Id) bool {
    return a.dev == b.dev and a.ino == b.ino;
}

pub fn isRegular(id: Id) bool {
    return id.mode & 0o170000 == 0o100000;
}

/// Why the log may not go on in `id`; null: it may.
pub fn objection(id: Id, uid: u32) ?[]const u8 {
    if (!isRegular(id)) return "it is not a regular file";
    if (id.uid != uid) return "it belongs to another user";
    if (id.mode & 0o7777 != 0o600) return "its mode is not 0600";
    if (id.nlink != 1) return "it has another name (a hard link)";
    if (id.size != 0) return "it is not empty";
    return null;
}

/// Open the file at `path` to go on in it, unless there is an objection
/// (`why`). Judged once more when it is open: it can change in between.
pub fn adopt(io: std.Io, path: []const u8, why: *[]const u8) !std.Io.File {
    const uid: u32 = std.c.geteuid();
    why.* = objection(try ofPath(path, false), uid) orelse "";
    if (why.len > 0) return error.NotOurs;
    const file = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write, .follow_symlinks = false });
    errdefer file.close(io);
    why.* = objection(try ofFile(file), uid) orelse return file;
    return error.NotOurs;
}

test "only an empty private regular file of the server's own is taken" {
    const good = Id{ .dev = 1, .ino = 2, .mode = 0o100600, .uid = 1000, .nlink = 1, .size = 0 };
    try std.testing.expectEqual(null, objection(good, 1000));
    try std.testing.expect(objection(good, 0) != null); // another user's
    inline for (.{ .{ "size", 1 }, .{ "nlink", 2 }, .{ "mode", 0o100640 }, .{ "mode", 0o120600 }, .{ "mode", 0o010600 }, .{ "mode", 0o040600 } }) |change| {
        var bad = good;
        @field(bad, change[0]) = change[1];
        try std.testing.expect(objection(bad, 1000) != null);
    }
}
