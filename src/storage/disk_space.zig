const std = @import("std");
const builtin = @import("builtin");

/// Bytes this process may still write in the file system `dir` is on; null
/// where the system does not say.
pub fn free(dir: std.Io.Dir) ?u64 {
    if (comptime builtin.os.tag != .linux or @bitSizeOf(usize) != 64) return null;
    // struct statfs, 64-bit.
    const Statfs = extern struct {
        type: isize,
        bsize: isize,
        blocks: u64,
        bfree: u64,
        bavail: u64,
        files: u64,
        ffree: u64,
        fsid: [2]i32,
        namelen: isize,
        frsize: isize,
        flags: isize,
        spare: [4]isize,
    };
    const linux = std.os.linux;
    var st: Statfs = undefined;
    if (linux.errno(linux.syscall2(.fstatfs, @bitCast(@as(isize, dir.handle)), @intFromPtr(&st))) != .SUCCESS) return null;
    const unit = if (st.frsize > 0) st.frsize else st.bsize;
    // error-policy: A — more than can be counted: not known, as documented.
    return std.math.mul(u64, st.bavail, std.math.cast(u64, unit) orelse return null) catch null;
}

// CANARY: REQ=REQ-AUDIT-BACKUP-WRITE-PAUSE; FEATURE="Backup Restore"; ASPECT=FlushedInSteps; STATUS=TESTED; TEST=tests/test_audit_backup_limits.zig; OWNER=storage; UPDATED=2026-12-24
/// Flushes a large file in small steps while it is written. Gigabytes that the
/// system holds back go to the disk at once, and until they are there every
/// fsync on it waits, also that of a commit: 5 to 8 s beside a copy of 2 GB.
pub const Pace = struct {
    pub const step: u64 = 16 << 20;
    since: u64 = 0,

    /// To be called after `n` bytes were written to `file`.
    pub fn wrote(self: *Pace, file: std.Io.File, n: u64) !void {
        self.since += n;
        if (self.since < step) return;
        self.since = 0;
        try file.sync(std.Io.Threaded.global_single_threaded.io());
    }
};
