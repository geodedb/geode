//! Directories for the stores of tests that write a lot: under the build's
//! own cache, on disk. /tmp can be a tmpfs, where a store takes memory from
//! everything else on the machine.

const std = @import("std");
const linux = std.os.linux;

const parent = ".zig-cache/tmp";

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// A new, empty directory `<name>-<pid>-<tag>`. First removes what runs that
/// were cut off left under the same name.
pub fn make(buf: []u8, comptime name: []const u8, tag: []const u8) ![]const u8 {
    try std.Io.Dir.cwd().createDirPath(io(), parent);
    try removeLeftovers(name ++ "-");
    const dir = try std.fmt.bufPrint(buf, parent ++ "/" ++ name ++ "-{d}-{s}", .{ linux.getpid(), tag });
    std.Io.Dir.cwd().deleteTree(io(), dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io(), dir);
    return dir;
}

pub fn remove(dir: []const u8) void {
    std.Io.Dir.cwd().deleteTree(io(), dir) catch |err| std.debug.print("cannot remove {s}: {t}\n", .{ dir, err });
}

fn removeLeftovers(prefix: []const u8) !void {
    var d = try std.Io.Dir.cwd().openDir(io(), parent, .{ .iterate = true });
    defer d.close(io());
    var it = d.iterate();
    while (try it.next(io())) |e| {
        if (e.kind != .directory or !std.mem.startsWith(u8, e.name, prefix)) continue;
        const rest = e.name[prefix.len..];
        const digits = rest[0 .. std.mem.indexOfScalar(u8, rest, '-') orelse continue];
        const pid = std.fmt.parseInt(linux.pid_t, digits, 10) catch continue;
        if (pid <= 0 or linux.errno(linux.kill(pid, @enumFromInt(0))) != .SRCH) continue;
        d.deleteTree(io(), e.name) catch |err| std.debug.print("cannot remove the leftover {s}: {t}\n", .{ e.name, err });
    }
}

test "the directory of a dead process is removed, that of a live one stays" {
    // No process has the largest pid Linux could give out.
    const dead = parent ++ "/geode-disk-store-dir-4194305-x";
    var live_buf: [96]u8 = undefined;
    const live = try std.fmt.bufPrint(&live_buf, parent ++ "/geode-disk-store-dir-{d}-other", .{linux.getpid()});
    try std.Io.Dir.cwd().createDirPath(io(), dead ++ "/sub");
    try std.Io.Dir.cwd().createDirPath(io(), live);
    defer remove(live);
    var buf: [96]u8 = undefined;
    const made = try make(&buf, "geode-disk-store-dir", "1");
    defer remove(made);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io(), dead, .{}));
    try std.Io.Dir.cwd().access(io(), live, .{});
    try std.Io.Dir.cwd().access(io(), made, .{});
}
