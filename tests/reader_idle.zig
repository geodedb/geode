//! Linux process sampling shared by the QUIC cancellation tests.
//! SONNY-6487. Under parallel test load, background polling alone can
//! exceed 30 ticks/s per process. The join runs on one worker. Check it
//! stopped, without treating starvation or a missed sample as success.
// CANARY: REQ=REQ-SONNY-3368-BOUNDED-JOIN; FEATURE="MultiChainRelationshipMatch"; ASPECT=WorkerIdle; STATUS=TESTED; TEST=tests/test_sonny_write_allowlist_r4_transport.zig; OWNER=engine; UPDATED=2026-12-30
const std = @import("std");

pub fn nowMillis() i64 {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
}

pub fn sleepMillis(ms: u64) void {
    std.Io.Threaded.global_single_threaded.io().sleep(.fromNanoseconds(@as(i96, ms) * std.time.ns_per_ms), .awake) catch {};
}

/// Process `pid`'s CPU time so far (user + system), in clock ticks (1/100 s).
pub fn procCpuTicks(pid: std.posix.pid_t) u64 {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buf, "/proc/{d}/stat", .{pid}) catch return 0;
    var buf: [1024]u8 = undefined;
    const fd = std.c.open(path, .{});
    if (fd < 0) return 0;
    defer _ = std.c.close(fd);
    const got = std.c.read(fd, &buf, buf.len);
    if (got <= 0) return 0;
    const text = buf[0..@intCast(got)];
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return 0;
    var fields = std.mem.tokenizeScalar(u8, text[close + 1 ..], ' ');
    var i: usize = 3;
    var total: u64 = 0;
    while (fields.next()) |f| : (i += 1) {
        if (i == 14 or i == 15) total += std.fmt.parseInt(u64, f, 10) catch 0;
        if (i == 15) break;
    }
    return total;
}

const ThreadSample = struct { tid: u32, ticks: u64, runnable: bool };
const max_threads = 1024;

/// One thread's CPU ticks so far and whether it is runnable (state R).
fn threadStat(pid: std.posix.pid_t, tid: u32) ?ThreadSample {
    var path_buf: [96]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buf, "/proc/{d}/task/{d}/stat", .{ pid, tid }) catch return null;
    var buf: [1024]u8 = undefined;
    const fd = std.c.open(path, .{});
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    const got = std.c.read(fd, &buf, buf.len);
    if (got <= 0) return null;
    const text = buf[0..@intCast(got)];
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, text[close + 1 ..], ' ');
    const state = fields.next() orelse return null;
    var i: usize = 4;
    var total: u64 = 0;
    while (fields.next()) |f| : (i += 1) {
        if (i == 14 or i == 15) total += std.fmt.parseInt(u64, f, 10) catch 0;
        if (i == 15) break;
    }
    return .{ .tid = tid, .ticks = total, .runnable = state[0] == 'R' };
}

/// Every thread of `pid` (up to `max_threads`).
fn sampleThreads(pid: std.posix.pid_t, out: *[max_threads]ThreadSample) []ThreadSample {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buf, "/proc/{d}/task", .{pid}) catch return out[0..0];
    const dir = std.c.opendir(path) orelse return out[0..0];
    defer _ = std.c.closedir(dir);
    var n: usize = 0;
    while (std.c.readdir(dir)) |ent| {
        if (n == out.len) break;
        const tid = std.fmt.parseInt(u32, std.mem.sliceTo(&ent.name, 0), 10) catch continue;
        out[n] = threadStat(pid, tid) orelse continue;
        n += 1;
    }
    return out[0..n];
}

fn ticksOf(samples: []const ThreadSample, tid: u32) ?ThreadSample {
    for (samples) |s| if (s.tid == tid) return s;
    return null;
}

const Busiest = struct { tid: u32, ticks: u64 };

/// The thread that spent the most ticks between two samples, and how many.
fn busiest(before: []const ThreadSample, after: []const ThreadSample) Busiest {
    var best: Busiest = .{ .tid = 0, .ticks = 0 };
    for (after) |a| {
        const b = if (ticksOf(before, a.tid)) |s| s.ticks else 0;
        const d = a.ticks -| b;
        if (d > best.ticks) best = .{ .tid = a.tid, .ticks = d };
    }
    return best;
}

/// Milliseconds from `from_ms` until a one-second window in which no server
/// thread spent 30 ticks (a running join spends 80-110 on its one thread;
/// an idle server's threads 0-4 each) and `hot_tid` -- the thread that ran
/// the join, if any -- is not runnable; null if that did not happen within
/// `limit_ms`.
pub fn idleAfter(pid: std.posix.pid_t, hot_tid: ?u32, from_ms: i64, limit_ms: i64) ?i64 {
    var a: [max_threads]ThreadSample = undefined;
    var b: [max_threads]ThreadSample = undefined;
    var prev = sampleThreads(pid, &a);
    var use_b = true;
    while (nowMillis() - from_ms < limit_ms) {
        sleepMillis(1_000);
        const now = sampleThreads(pid, if (use_b) &b else &a);
        const at = nowMillis() - from_ms;
        if (at > limit_ms) return null;
        if (idleWindow(prev, now, hot_tid)) return at;
        prev = now;
        use_b = !use_b;
    }
    return null;
}

/// Seed 400 :KP nodes and wait for the server to go idle afterwards.
/// A small aggregate CPU delta can also mean a starved reader. Count a
/// window only when the join worker is no longer runnable and no individual
/// thread was busy. Never accept an empty sample or a truncated task list.
fn idleWindow(before: []const ThreadSample, after: []const ThreadSample, hot_tid: ?u32) bool {
    if (before.len == 0 or after.len == 0 or before.len >= max_threads or after.len >= max_threads) return false;
    if (hot_tid) |tid| if (ticksOf(after, tid)) |s| {
        if (s.runnable) return false;
    };
    return busiest(before, after).ticks < 30;
}

pub const Window = struct {
    samples: [max_threads]ThreadSample = undefined,
    len: usize = 0,
    pub fn capture(self: *Window, pid: std.posix.pid_t) !void {
        self.len = sampleThreads(pid, &self.samples).len;
        if (self.len == 0 or self.len == max_threads) return error.InvalidThreadSample;
    }
    pub fn worker(self: *const Window, pid: std.posix.pid_t) !u32 {
        var samples: [max_threads]ThreadSample = undefined;
        const now = sampleThreads(pid, &samples);
        if (now.len == 0 or now.len == max_threads) return error.InvalidThreadSample;
        const top = busiest(self.samples[0..self.len], now);
        const hot = ticksOf(now, top.tid) orelse return error.JoinNotRunning;
        if (top.ticks < 30 and !hot.runnable) return error.JoinNotRunning;
        return hot.tid;
    }
};

test "idle requires the busy reader to stop, even under load" {
    var first: [12]ThreadSample = undefined;
    for (&first, 1..) |*s, i| s.* = .{ .tid = @intCast(i), .ticks = 5, .runnable = false };
    var next = first;
    for (&next) |*s| s.ticks += 4;
    try std.testing.expect(idleWindow(&first, &next, 1));
    next[0].runnable = true;
    try std.testing.expect(!idleWindow(&first, &next, 1));
    next[0].runnable = false;
    next[1].ticks += 26;
    try std.testing.expect(!idleWindow(&first, &next, 1));
    try std.testing.expect(!idleWindow(&first, &.{}, 1));
}
