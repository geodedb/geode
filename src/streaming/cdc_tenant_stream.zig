// CANARY: REQ=REQ-SONNY-7111-CDC-TENANT-BOUND; FEATURE="CDC Engine"; ASPECT=TenantStream; STATUS=TESTED; TEST=tests/test_sonny7111_cdc_tenant_binding.zig; OWNER=streaming; UPDATED=2026-12-04
// CANARY: REQ=REQ-SONNY-CDC-ORDERED-RESUMABLE-001; FEATURE="CDC"; ASPECT=Retention; STATUS=TESTED; TEST=tests/test_cdc_ordered_resumable.zig; OWNER=streaming; UPDATED=2026-12-30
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
//! The stream keeps the newest `capacity` events (GEODE_CDC_MAX_PENDING,
//! 100000 by default); a reader resumes from a sequence number, and one that
//! fell behind gets CdcCursorExpired. Zero explicitly starts at the oldest retained event.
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

const journal_mod = @import("cdc_checkpoint.zig");
const Journal = journal_mod.Journal;
const Allocator = std.mem.Allocator;
const metrics = @import("otel_metrics");
const reads = @import("../read_budget.zig");

pub const Options = struct { capacity: usize = default_capacity, dead_capacity: usize = 10000 };
pub const RetainedStats = struct { event_count: u64 = 0, last_seq_id: u64 = 0 };
pub const Watermark = struct {
    current_watermark: u64 = 0,
    pending_events: usize = 0,
    pending_capacity: usize = 0,
    backpressure_active: bool = false,
    dlq_depth: usize = 0,
};
pub const Checkpoint = struct { seq: u64, updated_ms: i64 };
pub const Dropped = struct { event: Event, dropped_at_ms: i64 };
pub fn freeDropped(a: Allocator, events: []Dropped) void {
    for (events) |e| e.event.deinit(a);
    a.free(events);
}
fn sameTenant(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |x| return if (b) |y| std.mem.eql(u8, x, y) else false;
    return b == null;
}
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.') return false;
    return true;
}
/// Each scope stores the slowest consumer's acknowledged event. Keys
/// borrow the cursor table's owned strings. Roll-forward and replay both
/// update this index, so eviction does not scan 4096 consumers per row.
const ScopeKey = struct { tenant: ?[]const u8, graph: []const u8 };
const ScopeContext = struct {
    pub fn hash(_: ScopeContext, k: ScopeKey) u64 {
        return std.hash.Wyhash.hash(std.hash.Wyhash.hash(@intFromBool(k.tenant != null), k.tenant orelse ""), k.graph);
    }
    pub fn eql(_: ScopeContext, x: ScopeKey, y: ScopeKey) bool {
        return sameTenant(x.tenant, y.tenant) and std.mem.eql(u8, x.graph, y.graph);
    }
};
const FloorMap = std.HashMapUnmanaged(ScopeKey, u64, ScopeContext, 80);
const max_consumers = 4096;
const Cursor = struct {
    tenant: ?[]const u8,
    graph: []const u8,
    consumer: []const u8,
    checkpoint: Checkpoint,
    fn matches(self: Cursor, tenant: ?[]const u8, graph: []const u8) bool {
        return sameTenant(tenant, self.tenant) and std.mem.eql(u8, graph, self.graph);
    }
    fn dupe(self: Cursor, a: Allocator) !Cursor {
        const g = try a.dupe(u8, self.graph);
        errdefer a.free(g);
        const c = try a.dupe(u8, self.consumer);
        errdefer a.free(c);
        return .{ .tenant = if (self.tenant) |v| try a.dupe(u8, v) else null, .graph = g, .consumer = c, .checkpoint = self.checkpoint };
    }
    fn deinit(self: Cursor, a: Allocator) void {
        if (self.tenant) |v| a.free(v);
        a.free(self.graph);
        a.free(self.consumer);
    }
};
pub const Record = struct {
    kind: enum { snapshot, batch, cursor },
    // Replay against the retention bounds under which the records were
    // committed. Apply a new configuration exactly once, after all acks.
    limits: ?Options = null,
    next: u64,
    events: []const Event = &.{},
    dead: []const Dropped = &.{},
    cursors: []const Cursor = &.{},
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

    journal: ?Journal = null,
    dead: []Dropped = &.{},
    dead_head: usize = 0,
    dead_len: usize = 0,
    consumers: std.ArrayList(Cursor) = .empty,
    floors: FloorMap = .empty,
    failed: bool = false,
    staged_count: usize = 0,
    dropped_count: u64 = 0,

    fn validLimits(opts: Options) bool {
        return opts.capacity > 0 and opts.dead_capacity > 0 and opts.capacity <= 1_000_000 and opts.dead_capacity <= 100_000;
    }

    pub fn create(a: Allocator, opts: Options) !Stream {
        if (!validLimits(opts)) return error.InvalidArgs;
        const events = try a.alloc(Event, opts.capacity);
        errdefer a.free(events);
        return .{ .allocator = a, .ring = events, .dead = try a.alloc(Dropped, opts.dead_capacity) };
    }

    pub fn open(a: Allocator, opts: Options, dir: []const u8, cipher: ?journal_mod.Cipher) !Stream {
        var s = try create(a, opts);
        errdefer s.deinit();
        s.journal = try Journal.init(a, dir, cipher);
        try s.journal.?.restore(&s);
        try s.journal.?.checkContinuity();
        const resized = try s.resizeLocked(opts);
        if (resized or s.journal.?.end == 0) try s.compactLocked();
        return s;
    }

    /// Called only at startup. Transfer ownership once, preserving both
    /// rings' order. Shrinking may move unacknowledged rows to the DLQ.
    fn resizeLocked(self: *Stream, opts: Options) !bool {
        if (opts.capacity == self.ring.len and opts.dead_capacity == self.dead.len) return false;
        const old = self.ring;
        const dead = self.dead;
        const events = try self.allocator.alloc(Event, opts.capacity);
        errdefer self.allocator.free(events);
        self.dead = try self.allocator.alloc(Dropped, opts.dead_capacity);
        self.ring = events;
        const count = self.dead_len;
        const first = self.dead_head;
        self.dead_head = 0;
        self.dead_len = 0;
        const dropped = self.dropped_count;
        for (0..count) |i| self.dropOwned(dead[(first + i) % dead.len], false);
        self.dropped_count = dropped;
        const keep = @min(self.len, events.len);
        const evict = self.len - keep;
        const now_ms = std.Io.Clock.real.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
        for (0..self.len) |i| {
            const e = old[(self.head + i) % old.len];
            if (i >= evict) {
                events[i - evict] = e;
            } else if (self.deliverable(e)) {
                self.dropOwned(.{ .event = e, .dropped_at_ms = now_ms }, false);
            } else e.deinit(self.allocator);
        }
        self.head = 0;
        self.len = keep;
        self.allocator.free(old);
        self.allocator.free(dead);
        return true;
    }

    fn findCursor(self: *Stream, tenant: ?[]const u8, graph: []const u8, name: []const u8) ?*Cursor {
        for (self.consumers.items) |*cursor| {
            if (cursor.matches(tenant, graph) and std.mem.eql(u8, name, cursor.consumer)) return cursor;
        }
        return null;
    }
    fn restoreCursor(self: *Stream, c: Cursor) !void {
        if (!validName(c.consumer) or c.checkpoint.seq == 0 or c.checkpoint.seq >= self.next_sequence or c.graph.len == 0) return error.CdcJournalCorrupt;
        if (self.findCursor(c.tenant, c.graph, c.consumer)) |previous| {
            if (c.checkpoint.seq < previous.checkpoint.seq) return error.CdcJournalCorrupt;
            previous.checkpoint = c.checkpoint;
            self.refreshFloor(previous.*);
            return;
        }
        if (self.consumers.items.len >= max_consumers) return error.CdcJournalCorrupt;
        try self.consumers.ensureUnusedCapacity(self.allocator, 1);
        try self.floors.ensureUnusedCapacity(self.allocator, 1);
        const owned = try c.dupe(self.allocator);
        self.consumers.appendAssumeCapacity(owned);
        self.refreshFloor(owned);
    }

    pub fn restoreRecord(self: *Stream, r: Record) !void {
        if (r.next == 0 or r.next > std.math.maxInt(i64)) return error.CdcJournalCorrupt;
        if (r.kind != .snapshot and r.limits != null) return error.CdcJournalCorrupt;
        switch (r.kind) {
            .snapshot => {
                const bounds = r.limits orelse return error.CdcJournalCorrupt;
                if (!validLimits(bounds) or r.events.len > bounds.capacity or r.dead.len > bounds.dead_capacity) return error.CdcJournalCorrupt;
                _ = try self.resizeLocked(bounds);
                if (r.next <= r.events.len or r.cursors.len > max_consumers) return error.CdcJournalCorrupt;
                // Install the snapshot's checkpoints before replaying deltas.
                self.next_sequence = r.next;
                for (r.cursors) |c| try self.restoreCursor(c);
                self.next_sequence = r.next - r.events.len;
                var last: u64 = 0;
                for (r.dead) |d| {
                    if (d.event.sequence <= last or d.event.sequence >= self.next_sequence) return error.CdcJournalCorrupt;
                    self.dropOwned(.{ .event = try d.event.dupe(self.allocator), .dropped_at_ms = d.dropped_at_ms }, false);
                    last = d.event.sequence;
                }
            },
            .batch => if (r.events.len == 0 or r.next != self.next_sequence +| r.events.len or r.cursors.len != 0 or r.dead.len != 0) return error.CdcJournalCorrupt,
            .cursor => {
                if (r.events.len != 0 or r.next != self.next_sequence or r.cursors.len != 1 or r.dead.len != 0) return error.CdcJournalCorrupt;
                return self.restoreCursor(r.cursors[0]);
            },
        }
        for (r.events) |event| {
            if (event.sequence != self.next_sequence or event.graph.len == 0) return error.CdcJournalCorrupt;
            self.appendOwnedLocked(try event.dupe(self.allocator), false);
        }
        if (self.next_sequence != r.next) return error.CdcJournalCorrupt;
    }

    fn compactLocked(self: *Stream) !void {
        const journal = if (self.journal) |*j| j else return;
        const a = self.allocator;
        const events = try a.alloc(Event, self.len);
        defer a.free(events);
        for (events, 0..) |*e, i| e.* = self.ring[(self.head + i) % self.ring.len];
        const dropped = try a.alloc(Dropped, self.dead_len);
        defer a.free(dropped);
        for (dropped, 0..) |*d, i| d.* = self.dead[(self.dead_head + i) % self.dead.len];
        try journal.replace(.{ .kind = .snapshot, .limits = .{ .capacity = self.ring.len, .dead_capacity = self.dead.len }, .next = self.next_sequence, .events = events, .dead = dropped, .cursors = self.consumers.items });
    }
    pub fn compact(self: *Stream) !void {
        self.lock();
        defer self.unlock();
        if (self.failed) return error.CdcCaptureUnavailable;
        errdefer self.failLocked();
        try self.compactLocked();
    }
    fn persist(self: *Stream, r: Record) !void {
        if (self.failed) return error.CdcCaptureUnavailable;
        if (self.journal) |*j| {
            if (j.due()) try self.compactLocked();
            j.append(r) catch |err| {
                self.failLocked();
                return err;
            };
        }
    }

    fn clearDeadLocked(self: *Stream) void {
        for (0..self.dead_len) |i| self.dead[(self.dead_head + i) % self.dead.len].event.deinit(self.allocator);
        self.dead_len = 0;
        self.dead_head = 0;
    }

    fn dropOwned(self: *Stream, d: Dropped, record: bool) void {
        self.dropped_count +|= 1;
        if (record) metrics.recordCdcEventDropped(.queue_full);
        if (self.dead_len == self.dead.len) {
            self.dead[self.dead_head].event.deinit(self.allocator);
            self.dead[self.dead_head] = d;
            self.dead_head = (self.dead_head + 1) % self.dead.len;
        } else {
            self.dead[(self.dead_head + self.dead_len) % self.dead.len] = d;
            self.dead_len += 1;
        }
    }
    fn refreshFloor(self: *Stream, c: Cursor) void {
        var floor = c.checkpoint.seq;
        for (self.consumers.items) |other| {
            if (other.matches(c.tenant, c.graph)) floor = @min(floor, other.checkpoint.seq);
        }
        self.floors.putAssumeCapacity(.{ .tenant = c.tenant, .graph = c.graph }, floor);
    }
    fn deliverable(self: *Stream, e: Event) bool {
        const bound = self.floors.get(.{ .tenant = e.tenant, .graph = e.graph });
        const all = self.floors.get(.{ .tenant = null, .graph = e.graph });
        const oldest = if (bound) |n| @min(n, all orelse n) else all orelse 0;
        return e.sequence > oldest;
    }
    fn appendOwnedLocked(self: *Stream, e: Event, record: bool) void {
        self.next_sequence += 1;
        if (self.len == self.ring.len) {
            const old = self.ring[self.head];
            if (self.deliverable(old)) {
                self.dropOwned(.{ .event = old, .dropped_at_ms = e.timestamp_ms }, record);
            } else old.deinit(self.allocator);
            self.ring[self.head] = e;
            self.head = (self.head + 1) % self.ring.len;
        } else {
            self.ring[(self.head + self.len) % self.ring.len] = e;
            self.len += 1;
        }
        if (record) metrics.recordCdcEvent(if (e.entity_type == .node) .node_change else .edge_change, .success);
    }

    fn publishLocked(self: *Stream, copies: []Event, now_ms: i64) !u64 {
        if (copies.len == 0) return 0;
        if (self.failed) return error.CdcCaptureUnavailable;
        for (copies) |e| if (e.graph.len == 0) return error.CdcMissingScope;
        const first = self.next_sequence;
        if (copies.len > std.math.maxInt(i64) - first) return error.CdcSequenceExhausted;
        for (copies, 0..) |*event, i| {
            event.sequence = first + i;
            event.timestamp_ms = now_ms;
        }
        try self.persist(.{ .kind = .batch, .next = first + copies.len, .events = copies });
        for (copies) |event| self.appendOwnedLocked(event, true);
        return first;
    }

    pub fn init(allocator: std.mem.Allocator, capacity: usize) !Stream {
        return create(allocator, .{ .capacity = @max(capacity, 1), .dead_capacity = @max(@min(capacity, 10000), 1) });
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
        self.clearDeadLocked();
        self.allocator.free(self.dead);
        for (self.consumers.items) |c| c.deinit(self.allocator);
        self.floors.deinit(self.allocator);
        self.consumers.deinit(self.allocator);
        if (self.journal) |*j| j.deinit();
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
        errdefer self.failLocked();
        return self.publishLocked(copies, now_ms);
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
        if (self.failed) return error.CdcCaptureUnavailable;
        // A small retention ring must not turn ordinary multi-row
        // transactions into capture gaps. Staging is independently bounded.
        if (events.len > @max(self.ring.len, default_capacity) -| self.staged_count) return error.CdcStagingLimit;
        const gop = try self.staged.getOrPut(self.allocator, txn);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        errdefer if (!gop.found_existing) {
            _ = self.staged.remove(txn);
        };
        try gop.value_ptr.appendSlice(self.allocator, copies.items);
        self.staged_count += events.len;
        copies.clearRetainingCapacity();
    }

    /// Transaction `txn` committed: its staged events join the stream.
    fn transferStaged(self: *Stream, items: []const Staged, now_ms: i64) !void {
        const batch = try self.allocator.alloc(Event, items.len);
        defer self.allocator.free(batch);
        for (batch, items) |*dest, src| dest.* = src.event;
        _ = try self.publishLocked(batch, now_ms);
    }
    pub fn commitStagedChecked(self: *Stream, txn: u64, now_ms: i64) !void {
        self.lock();
        defer self.unlock();
        var kv = self.staged.fetchRemove(txn) orelse return;
        defer kv.value.deinit(self.allocator);
        self.staged_count -= kv.value.items.len;
        self.transferStaged(kv.value.items, now_ms) catch |err| {
            for (kv.value.items) |s| s.event.deinit(self.allocator);
            self.failLocked();
            return err;
        };
    }

    pub fn commitStaged(self: *Stream, txn: u64, now_ms: i64) void {
        self.commitStagedChecked(txn, now_ms) catch {
            metrics.recordCdcEventDropped(.io_error);
        };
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
            self.staged_count -= 1;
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
        self.staged_count = 0;
        self.clearDeadLocked();
        for (self.consumers.items) |c| c.deinit(self.allocator);
        self.floors.clearRetainingCapacity();
        self.consumers.clearRetainingCapacity();
        self.compactLocked() catch {
            self.failLocked();
        };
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

    pub fn checkpointFor(self: *Stream, tenant: ?[]const u8, graph: []const u8, name: []const u8) ?Checkpoint {
        return self.loadCheckpoint(tenant, graph, name) catch null;
    }
    pub fn loadCheckpoint(self: *Stream, tenant: ?[]const u8, graph: []const u8, name: []const u8) !?Checkpoint {
        self.lock();
        defer self.unlock();
        if (self.failed) return error.CdcCaptureUnavailable;
        const c = self.findCursor(tenant, graph, name) orelse return null;
        return c.checkpoint;
    }
    pub fn ensureAvailable(self: *Stream) !void {
        self.lock();
        defer self.unlock();
        if (self.failed) return error.CdcCaptureUnavailable;
    }
    /// Acknowledge only committed events that belong to this precise scope.
    /// An exact retry is safe even after retention has moved past the event.
    pub fn saveCheckpoint(self: *Stream, tenant: ?[]const u8, graph: []const u8, name: []const u8, seq: u64, now_ms: i64) !Checkpoint {
        if (!validName(name) or graph.len == 0 or seq == 0) return error.InvalidArgs;
        self.lock();
        defer self.unlock();
        if (self.failed) return error.CdcCaptureUnavailable;
        const previous = self.findCursor(tenant, graph, name);
        if (previous) |p| {
            if (p.checkpoint.seq > seq) return error.CdcCheckpointRegression;
            if (p.checkpoint.seq == seq) return p.checkpoint;
        }
        if (seq >= self.next_sequence) return error.InvalidArgs;
        const first = self.next_sequence - self.len;
        if (seq < first) return error.CdcCursorExpired;
        const event = self.ring[(self.head + @as(usize, @intCast(seq - first))) % self.ring.len];
        if (!matchesScope(event, tenant, graph)) return error.InvalidArgs;
        const cp = Checkpoint{ .seq = seq, .updated_ms = now_ms };
        const c = Cursor{ .tenant = tenant, .graph = graph, .consumer = name, .checkpoint = cp };
        if (previous) |p| {
            try self.persist(.{ .kind = .cursor, .next = self.next_sequence, .cursors = &.{c} });
            p.checkpoint = cp;
            self.refreshFloor(p.*);
        } else {
            if (self.consumers.items.len >= max_consumers) return error.CdcConsumerLimit;
            try self.consumers.ensureUnusedCapacity(self.allocator, 1);
            try self.floors.ensureUnusedCapacity(self.allocator, 1);
            const owned = try c.dupe(self.allocator);
            errdefer owned.deinit(self.allocator);
            try self.persist(.{ .kind = .cursor, .next = self.next_sequence, .cursors = &.{c} });
            self.consumers.appendAssumeCapacity(owned);
            self.refreshFloor(owned);
        }
        return cp;
    }
    fn failLocked(self: *Stream) void {
        if (self.failed) return;
        self.failed = true;
        if (self.journal) |*j| j.reportGap() catch |err| {
            const logging = @import("logging");
            logging.scoped("cdc_capture").err("CDC gap marker could not be stored. Reconcile a current snapshot before restarting.", &.{logging.Attr.string("error", @errorName(err))});
        };
    }

    pub fn markFailed(self: *Stream) void {
        self.lock();
        defer self.unlock();
        self.failLocked();
    }

    fn matchesScope(e: Event, tenant: ?[]const u8, graph: ?[]const u8) bool {
        if (!visible(e, tenant)) return false;
        return if (graph) |g| std.mem.eql(u8, g, e.graph) else true;
    }

    pub fn deadLetters(self: *Stream, a: Allocator, tenant: ?[]const u8, graph: []const u8, limit: usize) ![]Dropped {
        self.lock();
        defer self.unlock();
        if (self.failed) return error.CdcCaptureUnavailable;
        var out: std.ArrayList(Dropped) = .empty;
        errdefer {
            for (out.items) |d| d.event.deinit(a);
            out.deinit(a);
        }
        for (0..self.dead_len) |i| {
            if (out.items.len == limit) break;
            if (i % 256 == 0) try reads.check();
            const d = self.dead[(self.dead_head + i) % self.dead.len];
            if (!matchesScope(d.event, tenant, graph)) continue;
            try out.ensureUnusedCapacity(a, 1);
            out.appendAssumeCapacity(.{ .event = try d.event.dupe(a), .dropped_at_ms = d.dropped_at_ms });
        }
        return out.toOwnedSlice(a);
    }

    pub fn watermark(self: *Stream, tenant: ?[]const u8, graph: []const u8) !Watermark {
        self.lock();
        defer self.unlock();
        if (self.failed) return error.CdcCaptureUnavailable;
        var mark = Watermark{ .current_watermark = self.next_sequence - 1, .pending_capacity = self.ring.len };
        var floor: ?u64 = null;
        for (self.consumers.items) |c| {
            if (c.matches(tenant, graph)) floor = @min(floor orelse c.checkpoint.seq, c.checkpoint.seq);
        }
        for (0..self.len) |i| {
            if (i % 256 == 0) try reads.check();
            const event = self.ring[(self.head + i) % self.ring.len];
            if (event.sequence > (floor orelse 0) and matchesScope(event, tenant, graph)) mark.pending_events += 1;
        }
        for (0..self.dead_len) |i| {
            if (i % 256 == 0) try reads.check();
            const d = self.dead[(self.dead_head + i) % self.dead.len];
            if (matchesScope(d.event, tenant, graph)) {
                mark.dlq_depth += 1;
                if (d.event.sequence > (floor orelse 0)) mark.backpressure_active = true;
            }
        }
        mark.backpressure_active = mark.backpressure_active or mark.pending_events == mark.pending_capacity;
        return mark;
    }

    pub fn metricsSnapshot(self: *Stream, now_ms: i64) struct { depth: i64, lag: f64 } {
        self.lock();
        defer self.unlock();
        var age: i64 = 0;
        var pending: i64 = 0;
        for (0..self.len) |i| {
            const event = self.ring[(self.head + i) % self.ring.len];
            if (!self.deliverable(event)) continue;
            if (pending == 0) age = @max(0, now_ms -| event.timestamp_ms);
            pending += 1;
        }
        return .{ .depth = pending, .lag = @as(f64, @floatFromInt(age)) / 1000 };
    }

    pub fn read(self: *Stream, a: Allocator, tenant: ?[]const u8, since: u64, limit: usize) ![]Event {
        return self.readScoped(a, tenant, null, since, limit);
    }
    /// Copies of the retained events of `tenant` (null: every tenant, only
    /// for an unscoped session in permissive mode) with sequence >=
    /// `since`, oldest first, at most `limit`. Free with `freeEvents`.
    pub fn readScoped(self: *Stream, allocator: std.mem.Allocator, tenant: ?[]const u8, graph: ?[]const u8, since: u64, limit: usize) ![]Event {
        var out: std.ArrayListUnmanaged(Event) = .empty;
        errdefer {
            for (out.items) |e| e.deinit(allocator);
            out.deinit(allocator);
        }
        self.lock();
        defer self.unlock();
        if (self.failed) return error.CdcCaptureUnavailable;
        const first = self.next_sequence - self.len;
        if (since != 0 and since < first) return error.CdcCursorExpired;
        var i: usize = @intCast(@min(self.len, since -| first));
        while (i < self.len and out.items.len < limit) : (i += 1) {
            const e = self.ring[(self.head + i) % self.ring.len];
            if (i % 256 == 0) try reads.check();
            if (!matchesScope(e, tenant, graph)) continue;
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
        return self.countScoped(tenant, null);
    }

    /// Counts and sequences describe the same page source as readScoped.
    /// A global sequence can belong to a different graph or tenant. The last
    /// retained sequence is zero when the scope is empty, including after clear.
    pub fn retainedStats(self: *Stream, tenant: ?[]const u8, graph: ?[]const u8) !RetainedStats {
        self.lock();
        defer self.unlock();
        if (self.failed) return error.CdcCaptureUnavailable;
        var stats: RetainedStats = .{};
        for (0..self.len) |i| {
            if (i % 256 == 0) try reads.check();
            self.observeLocked(&stats, i, tenant, graph);
        }
        return stats;
    }

    fn observeLocked(self: *const Stream, stats: *RetainedStats, i: usize, tenant: ?[]const u8, graph: ?[]const u8) void {
        const event = self.ring[(self.head + i) % self.ring.len];
        if (matchesScope(event, tenant, graph)) {
            stats.event_count += 1;
            stats.last_seq_id = event.sequence;
        }
    }

    /// Unchecked local count for callers that do not need read availability.
    /// Query procedures use retainedStats so a failed stream cannot look empty.
    pub fn countScoped(self: *Stream, tenant: ?[]const u8, graph: ?[]const u8) u64 {
        self.lock();
        defer self.unlock();
        var stats: RetainedStats = .{};
        for (0..self.len) |i| self.observeLocked(&stats, i, tenant, graph);
        return stats.event_count;
    }
};
