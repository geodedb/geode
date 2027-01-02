//! Held by a change that takes a tenant or a graph away, and by a time-series
//! copy around each check of its target and the write that follows. Its own
//! file, so that the tenant registry stays buildable on its own.
const std = @import("std");

var mutex: std.Io.Mutex = .init;

/// Taken after the graph lock, before `graphs_mutex` and the registry mutex.
pub fn lock() void {
    mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
}

pub fn unlock() void {
    mutex.unlock(std.Io.Threaded.global_single_threaded.io());
}
