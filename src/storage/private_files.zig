// SPDX-License-Identifier: Apache-2.0
// CANARY: REQ=REQ-AUDIT-ST6-DATA-DIR-MODES; FEATURE="StorageEngine"; ASPECT=PrivateDataDirectory; STATUS=TESTED; TEST=tests/test_audit_storage_hardening.zig; OWNER=security; UPDATED=2026-12-22
//! ST-6: the data directory is created 0700 and every file in it 0600.
//!
//! Most of its files are created by the storage libraries, which pass 0666,
//! so the mode is set through the process umask by whoever opens a store.

const std = @import("std");
const builtin = @import("builtin");

/// Files this process creates from now on have no group or other permission.
/// A stricter umask stays as it is.
pub fn restrictUmask() void {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    const old = std.c.umask(0o077);
    if (old | 0o077 != 0o077) _ = std.c.umask(old | 0o077);
}

/// Create `path` 0700 when it does not exist (missing parents with the
/// caller's umask), then `restrictUmask`. An existing directory keeps its
/// mode; when group or others have access to it, that mode is returned.
pub fn createDataDir(path: []const u8) !?u32 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |parent| {
        cwd.createDirPath(io, parent) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
    restrictUmask();
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) {
        try cwd.createDirPath(io, path);
        return null;
    }
    cwd.createDir(io, path, .fromMode(0o700)) catch |err| switch (err) {
        error.PathAlreadyExists => {
            const st = try cwd.statFile(io, path, .{ .follow_symlinks = true });
            if (st.kind != .directory) return error.NotDir;
            const mode: u32 = @intCast(st.permissions.toMode() & 0o777);
            return if (mode & 0o077 != 0) mode else null;
        },
        else => return err,
    };
    return null;
}
