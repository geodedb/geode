// CANARY: REQ=REQ-AUDIT-RESTORE-MEMORY; FEATURE="Backup Restore"; ASPECT=CgroupMemoryLimit; STATUS=TESTED; TEST=tests/test_audit_backup_limits.zig; OWNER=storage; UPDATED=2026-12-23
//! How much memory this process may use: the host's, or less where a control
//! group (a container, a systemd unit) says so.

const std = @import("std");
const builtin = @import("builtin");

/// In bytes; everything when that is not known.
pub fn available() u64 {
    const host: u64 = std.process.totalSystemMemory() catch std.math.maxInt(u64);
    if (comptime builtin.os.tag != .linux) return host;
    var buf: [16 << 10]u8 = undefined;
    const groups = readSmall("/proc/self/cgroup", &buf) orelse return host;
    const limit = cgroupLimit(groups, "/sys/fs/cgroup") orelse return host;
    return @min(host, limit);
}

/// The lowest limit on the groups that `groups` (the text of
/// /proc/self/cgroup) names, and on all that these are in; `root` is where the
/// hierarchies are mounted. Null without one. A container may see its own
/// group as the root one, and have no directory for the path it reads.
pub fn cgroupLimit(groups: []const u8, root: []const u8) ?u64 {
    var lowest: ?u64 = null;
    var lines = std.mem.tokenizeScalar(u8, groups, '\n');
    while (lines.next()) |line| {
        // hierarchy:controllers:path
        var parts = std.mem.splitScalar(u8, line, ':');
        const hierarchy = parts.next() orelse continue;
        const controllers = parts.next() orelse continue;
        var path = parts.rest();
        const v2 = std.mem.eql(u8, hierarchy, "0") and controllers.len == 0;
        if (!v2) {
            var names = std.mem.splitScalar(u8, controllers, ',');
            while (names.next()) |name| {
                if (std.mem.eql(u8, name, "memory")) break;
            } else continue;
        }
        while (true) {
            path = std.mem.trimEnd(u8, path, "/");
            var name_buf: [std.fs.max_path_bytes]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buf, "{s}{s}{s}/{s}", .{
                root,
                if (v2) "" else "/memory",
                path,
                if (v2) "memory.max" else "memory.limit_in_bytes",
                // error-policy: A — a path too long to ask for has no limit we can read.
            }) catch break;
            var buf: [64]u8 = undefined;
            if (readSmall(name, &buf)) |text| {
                // "max" is no limit.
                if (std.fmt.parseInt(u64, std.mem.trim(u8, text, " \n"), 10)) |limit| {
                    lowest = @min(lowest orelse limit, limit);
                } else |_| {}
            }
            if (path.len == 0) break;
            path = path[0 .. std.mem.lastIndexOfScalar(u8, path, '/') orelse 0];
        }
    }
    return lowest;
}

fn readSmall(path: []const u8, buf: []u8) ?[]const u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const file = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only }) catch return null;
    defer file.close(io);
    // These files have no size and are read from their beginning on.
    const n = file.readStreaming(io, &.{buf}) catch return null;
    return buf[0..n];
}
