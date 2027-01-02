//! Per-thread CPU time of a spawned server (Linux /proc), for tests that wait
//! until a statement is running or has stopped.

const std = @import("std");

pub const ThreadSample = struct { tid: u32, ticks: u64, runnable: bool };
pub const max_threads = 1024;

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
pub fn sampleThreads(pid: std.posix.pid_t, out: *[max_threads]ThreadSample) []ThreadSample {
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

pub fn ticksOf(samples: []const ThreadSample, tid: u32) ?ThreadSample {
    for (samples) |s| if (s.tid == tid) return s;
    return null;
}

pub const Busiest = struct { tid: u32, ticks: u64 };

/// The thread that spent the most ticks between two samples, and how many.
pub fn busiest(before: []const ThreadSample, after: []const ThreadSample) Busiest {
    var best: Busiest = .{ .tid = 0, .ticks = 0 };
    for (after) |a| {
        const b = if (ticksOf(before, a.tid)) |s| s.ticks else 0;
        const d = a.ticks -| b;
        if (d > best.ticks) best = .{ .tid = a.tid, .ticks = d };
    }
    return best;
}

/// Wait, up to 60 s, until one thread of `pid` has spent a second of CPU since
/// `before` was sampled, and return it. A total rather than a rate, so a host
/// that schedules the server slowly only takes longer.
pub fn waitForBusyThread(pid: std.posix.pid_t, before: []const ThreadSample) !u32 {
    var samples: [max_threads]ThreadSample = undefined;
    for (0..600) |_| {
        const top = busiest(before, sampleThreads(pid, &samples));
        if (top.ticks >= 100) return top.tid;
        std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(100), .awake) catch {};
    }
    return error.NoBusyThread;
}
