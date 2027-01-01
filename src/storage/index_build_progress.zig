//! Progress owned by the storage registry, independent of metrics exporters.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const State = enum { snapshotting, building, swapping, idle, failed };
pub const Snapshot = struct {
    state: State,
    done: usize = 0,
    expected: usize = 0,
    elapsed_ms: i64 = 0,
    peak: usize = 0,
};

const Entry = struct {
    ticket: u64,
    clock: i96,
    sample: Snapshot,
};

/// Bound retained diagnostics independently of churn in catalog names.
/// When full, evict only a finished job. A missing record means the
/// process has no observation for that catalog entry.
pub const Table = struct {
    mutex: std.Io.Mutex = .init,
    last_ticket: u64 = 0,
    slots: std.StringHashMapUnmanaged(Entry) = .{},
    const max_reports = 4096;

    pub fn deinit(self: *Table, a: Allocator) void {
        var it = self.slots.keyIterator();
        while (it.next()) |key| a.free(key.*);
        self.slots.deinit(a);
    }

    pub fn forget(self: *Table, a: Allocator, key: []const u8) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.slots.fetchRemove(key)) |entry| a.free(entry.key);
    }

    fn evict(self: *Table, a: Allocator) void {
        if (self.slots.count() < max_reports) return;
        var oldest: ?[]const u8 = null;
        var ticket: u64 = std.math.maxInt(u64);
        var it = self.slots.iterator();
        while (it.next()) |entry| {
            const e = entry.value_ptr;
            if (e.sample.state != .idle and e.sample.state != .failed) continue;
            if (e.ticket < ticket) {
                oldest = entry.key_ptr.*;
                ticket = e.ticket;
            }
        }
        if (oldest) |key| if (self.slots.fetchRemove(key)) |e| a.free(e.key);
    }

    pub fn put(self: *Table, a: Allocator, key: []const u8, clock: i96) ?u64 {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.last_ticket +%= 1;
        const entry = Entry{ .ticket = self.last_ticket, .clock = clock, .sample = .{ .state = .snapshotting } };
        if (self.slots.getPtr(key)) |found| {
            found.* = entry;
        } else {
            self.evict(a);
            if (self.slots.count() >= max_reports) return null;
            const owned = a.dupe(u8, key) catch return null;
            self.slots.putNoClobber(a, owned, entry) catch {
                a.free(owned);
                return null;
            };
        }
        return entry.ticket;
    }

    pub fn publish(self: *Table, key: []const u8, ticket: u64, data: Snapshot) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const current = self.slots.getPtr(key) orelse return;
        if (current.ticket == ticket) current.sample = data;
    }

    pub fn read(self: *Table, key: []const u8) ?Snapshot {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const record = self.slots.get(key) orelse return null;
        var data = record.sample;
        if (data.state != .idle and data.state != .failed) data.elapsed_ms = @intCast(@divFloor(@max(std.Io.Clock.awake.now(io).nanoseconds -| record.clock, 0), std.time.ns_per_ms));
        return data;
    }
};
