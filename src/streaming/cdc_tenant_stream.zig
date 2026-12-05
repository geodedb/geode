// CANARY: REQ=REQ-SONNY-7111-CDC-TENANT-BOUND; FEATURE="CDC Engine"; ASPECT=TenantStream; STATUS=TESTED; TEST=tests/test_sonny7111_cdc_tenant_binding.zig; OWNER=streaming; UPDATED=2026-12-04
//! SONNY-7111: the tenant-bound change stream.
//!
//! Every committed change the CDC capture sees (`execution/cdc_capture.zig`)
//! is retained here as an `Event` that names its tenant: the tenant tag of
//! the node or edge the change touched. A reader names the one tenant whose
//! events it may read (`read`, `countFor`); the procedures that read the
//! stream (`CALL cdc.subscribe()`, `CALL cdc.get_events()`) pass the
//! session's verified tenant, so a consumer only ever receives its own
//! tenant's events. An event whose tenant could not be resolved is kept
//! under the empty tenant, which no concrete scope reads (fail closed).
//!
//! The stream keeps the newest `capacity` events (GEODE_CDC_STREAM_RETAIN,
//! 100000 by default); a reader resumes from a sequence number, and one that
//! fell behind the oldest retained event sees the stream from there.
//!
//! A transaction's events are held per transaction (`stage`) until it
//! commits (`commitStaged`); a ROLLBACK or a ROLLBACK TO SAVEPOINT drops the
//! events of the statements it undid (`truncateStaged`).

const std = @import("std");

pub const ChangeType = enum {
    insert,
    update,
    delete,

    pub fn name(self: ChangeType) []const u8 {
        return @tagName(self);
    }
};

pub const EntityType = enum {
    node,
    edge,

    pub fn name(self: EntityType) []const u8 {
        return @tagName(self);
    }
};

/// One change event. `tenant` and `graph` are owned by whoever holds the
/// event (the stream, or the caller of `read`).
pub const Event = struct {
    sequence: u64 = 0,
    timestamp_ms: i64 = 0,
    tenant: []const u8,
    graph: []const u8,
    change_type: ChangeType,
    entity_type: EntityType,
    entity_id: u64,

    fn dupe(self: Event, allocator: std.mem.Allocator) !Event {
        const tenant = try allocator.dupe(u8, self.tenant);
        errdefer allocator.free(tenant);
        const graph = try allocator.dupe(u8, self.graph);
        var out = self;
        out.tenant = tenant;
        out.graph = graph;
        return out;
    }

    pub fn deinit(self: Event, allocator: std.mem.Allocator) void {
        allocator.free(self.tenant);
        allocator.free(self.graph);
    }
};

pub fn freeEvents(allocator: std.mem.Allocator, events: []Event) void {
    for (events) |e| e.deinit(allocator);
    allocator.free(events);
}

pub const default_capacity: usize = 100_000;

const Staged = struct {
    /// The transaction's undo-log entry count before the statement whose
    /// event this is (`truncateStaged` keeps the events below a position).
    pos: usize,
    event: Event,
};

/// The process's tenant-bound stream.
pub const Stream = struct {
    allocator: std.mem.Allocator,
    mutex: std.Io.Mutex = std.Io.Mutex.init,
    /// Ring of retained events, oldest at `head`.
    ring: []Event = &.{},
    head: usize = 0,
    len: usize = 0,
    next_sequence: u64 = 1,
    /// Events of open transactions, by transaction id.
    staged: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(Staged)) = .{},

    pub fn init(allocator: std.mem.Allocator, capacity: usize) !Stream {
        return .{ .allocator = allocator, .ring = try allocator.alloc(Event, @max(capacity, 1)) };
    }

    pub fn deinit(self: *Stream) void {
        self.clearLocked();
        var it = self.staged.valueIterator();
        while (it.next()) |list| {
            for (list.items) |s| s.event.deinit(self.allocator);
            list.deinit(self.allocator);
        }
        self.staged.deinit(self.allocator);
        self.allocator.free(self.ring);
    }

    fn lock(self: *Stream) void {
        self.mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    }

    fn unlock(self: *Stream) void {
        self.mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    }

    fn clearLocked(self: *Stream) void {
        var i: usize = 0;
        while (i < self.len) : (i += 1) self.ring[(self.head + i) % self.ring.len].deinit(self.allocator);
        self.head = 0;
        self.len = 0;
    }

    /// Append an owned event (its strings become the stream's). Locked.
    fn appendOwnedLocked(self: *Stream, ev: Event, now_ms: i64) u64 {
        var e = ev;
        e.sequence = self.next_sequence;
        e.timestamp_ms = now_ms;
        self.next_sequence += 1;
        if (self.len == self.ring.len) {
            self.ring[self.head].deinit(self.allocator);
            self.ring[self.head] = e;
            self.head = (self.head + 1) % self.ring.len;
        } else {
            self.ring[(self.head + self.len) % self.ring.len] = e;
            self.len += 1;
        }
        return e.sequence;
    }

    /// Publish committed events (copied). Returns the first sequence given,
    /// or 0 when `events` is empty.
    pub fn publish(self: *Stream, events: []const Event, now_ms: i64) !u64 {
        if (events.len == 0) return 0;
        // Copy first, so the stream never holds part of a batch.
        const copies = try self.allocator.alloc(Event, events.len);
        defer self.allocator.free(copies);
        var made: usize = 0;
        errdefer for (copies[0..made]) |c| c.deinit(self.allocator);
        for (events, 0..) |e, i| {
            copies[i] = try e.dupe(self.allocator);
            made += 1;
        }
        self.lock();
        defer self.unlock();
        var first: u64 = 0;
        for (copies) |c| {
            const seq = self.appendOwnedLocked(c, now_ms);
            if (first == 0) first = seq;
        }
        return first;
    }

    /// Hold `events` (copied) for transaction `txn` until it commits.
    pub fn stage(self: *Stream, txn: u64, pos: usize, events: []const Event) !void {
        if (events.len == 0) return;
        var copies: std.ArrayListUnmanaged(Staged) = .empty;
        defer copies.deinit(self.allocator);
        errdefer for (copies.items) |c| c.event.deinit(self.allocator);
        try copies.ensureTotalCapacity(self.allocator, events.len);
        for (events) |e| copies.appendAssumeCapacity(.{ .pos = pos, .event = try e.dupe(self.allocator) });

        self.lock();
        defer self.unlock();
        const gop = try self.staged.getOrPut(self.allocator, txn);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.appendSlice(self.allocator, copies.items);
        copies.clearRetainingCapacity();
    }

    /// Transaction `txn` committed: its staged events join the stream.
    pub fn commitStaged(self: *Stream, txn: u64, now_ms: i64) void {
        self.lock();
        defer self.unlock();
        var kv = self.staged.fetchRemove(txn) orelse return;
        defer kv.value.deinit(self.allocator);
        for (kv.value.items) |s| _ = self.appendOwnedLocked(s.event, now_ms);
    }

    /// Transaction `txn` undid every change from undo position `keep_pos`
    /// on (0: the whole transaction): its staged events from there are
    /// dropped.
    pub fn truncateStaged(self: *Stream, txn: u64, keep_pos: usize) void {
        self.lock();
        defer self.unlock();
        const list = self.staged.getPtr(txn) orelse return;
        var i: usize = list.items.len;
        while (i > 0) {
            i -= 1;
            if (list.items[i].pos < keep_pos) continue;
            list.items[i].event.deinit(self.allocator);
            _ = list.orderedRemove(i);
        }
        if (list.items.len == 0) {
            list.deinit(self.allocator);
            _ = self.staged.remove(txn);
        }
    }

    /// Drop every retained and staged event (the engine was disabled).
    pub fn clear(self: *Stream) void {
        self.lock();
        defer self.unlock();
        self.clearLocked();
        var it = self.staged.valueIterator();
        while (it.next()) |list| {
            for (list.items) |s| s.event.deinit(self.allocator);
            list.deinit(self.allocator);
        }
        self.staged.clearRetainingCapacity();
    }

    /// The sequence the next event will get: a resume token that reads only
    /// events committed after now.
    pub fn resumeToken(self: *Stream) u64 {
        self.lock();
        defer self.unlock();
        return self.next_sequence;
    }

    fn visible(e: Event, tenant: ?[]const u8) bool {
        const t = tenant orelse return true;
        return std.mem.eql(u8, e.tenant, t);
    }

    /// Copies of the retained events of `tenant` (null: every tenant, only
    /// for an unscoped session in permissive mode) with sequence >=
    /// `since`, oldest first, at most `limit`. Free with `freeEvents`.
    pub fn read(self: *Stream, allocator: std.mem.Allocator, tenant: ?[]const u8, since: u64, limit: usize) ![]Event {
        var out: std.ArrayListUnmanaged(Event) = .empty;
        errdefer {
            for (out.items) |e| e.deinit(allocator);
            out.deinit(allocator);
        }
        self.lock();
        defer self.unlock();
        var i: usize = 0;
        while (i < self.len and out.items.len < limit) : (i += 1) {
            const e = self.ring[(self.head + i) % self.ring.len];
            if (e.sequence < since or !visible(e, tenant)) continue;
            const copy = try e.dupe(allocator);
            out.append(allocator, copy) catch |err| {
                copy.deinit(allocator);
                return err;
            };
        }
        return out.toOwnedSlice(allocator);
    }

    /// How many retained events `tenant` (null: every tenant) can read.
    pub fn countFor(self: *Stream, tenant: ?[]const u8) u64 {
        self.lock();
        defer self.unlock();
        var n: u64 = 0;
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            if (visible(self.ring[(self.head + i) % self.ring.len], tenant)) n += 1;
        }
        return n;
    }
};
