//! Taking a lock only until a deadline. `std.Io`'s locks have no timed
//! acquire, and a waiter parked in one cannot give up.

const std = @import("std");

const io = std.Io.Threaded.global_single_threaded.io();

/// Monotonic nanoseconds.
pub fn now() u64 {
    return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
}

pub fn sleep(ns: u64) void {
    // error-policy: A — a canceled sleep is a shorter one; the caller asks again.
    io.sleep(.fromNanoseconds(ns), .awake) catch {};
}

/// Tries `tryFn(ctx)` until it holds or `deadline_ns` (from `now`) passes.
pub fn until(deadline_ns: u64, ctx: anytype, comptime tryFn: fn (@TypeOf(ctx)) bool) bool {
    var nap: u64 = 20 * std.time.ns_per_us;
    while (!tryFn(ctx)) {
        if (now() >= deadline_ns) return false;
        sleep(nap);
        nap = @min(nap * 2, 200 * std.time.ns_per_us);
    }
    return true;
}

pub fn mutex(m: *std.Io.Mutex, deadline_ns: u64) bool {
    return until(deadline_ns, m, struct {
        fn f(x: *std.Io.Mutex) bool {
            return x.tryLock();
        }
    }.f);
}

pub fn shared(l: *std.Io.RwLock, deadline_ns: u64) bool {
    return until(deadline_ns, l, struct {
        fn f(x: *std.Io.RwLock) bool {
            return x.tryLockShared(io);
        }
    }.f);
}

pub fn exclusive(l: *std.Io.RwLock, deadline_ns: u64) bool {
    return until(deadline_ns, l, struct {
        fn f(x: *std.Io.RwLock) bool {
            return x.tryLock(io);
        }
    }.f);
}
