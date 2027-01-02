// CANARY: REQ=REQ-AUDIT-GS4-CDC-RESUME-GAP; FEATURE="CDC Engine"; ASPECT=ExplicitResumeGap; STATUS=TESTED; TEST=tests/test_audit_cdc.zig; OWNER=streaming; UPDATED=2026-12-22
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
//! 100000 by default); a reader resumes from a sequence number, and one whose
//! position the stream can no longer continue from is refused
//! (`error.CdcResumeGap`): events of its tenant from there on were evicted,
//! or the position is from before a server restart or a pause in capture.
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
    /// A whole graph (DROP GRAPH): one delete event per tenant that had data
    /// in it, `entity_id` 0, in place of one per node and edge.
    graph,
    /// A whole tenant (`geode.tenant.drop`), in place of one event per node
    /// and edge (`retireTenant`); `graph` "" and `entity_id` 0.
    tenant,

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
    /// The tenant was dropped: only an unscoped reader sees the event, never
    /// a tenant created again under the name.
    retired: bool = false,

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

/// Tenants whose lost events are remembered one by one (`Stream.evicted`).
pub const max_evicted_tenants: usize = 16_384;

const Staged = struct {
    /// The transaction's undo-log entry count before the statement whose
    /// event this is (`truncateStaged` keeps the events below a position).
    pos: usize,
    event: Event,
};

/// The tenants of a transaction whose events were too many to stage.
const Touched = struct {
    /// Keys owned.
    tenants: std.StringHashMapUnmanaged(void) = .empty,
    /// Too many to list, or no memory for one: taken to be all of them.
    all: bool = false,

    fn add(self: *Touched, allocator: std.mem.Allocator, tenant: []const u8) void {
        if (self.all or self.tenants.contains(tenant)) return;
        if (self.tenants.count() < max_evicted_tenants) put: {
            const key = allocator.dupe(u8, tenant) catch break :put;
            self.tenants.put(allocator, key, {}) catch {
                allocator.free(key);
                break :put;
            };
            return;
        }
        self.all = true;
    }

    fn deinit(self: *Touched, allocator: std.mem.Allocator) void {
        var it = self.tenants.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        self.tenants.deinit(allocator);
    }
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
    /// Positions below this cannot be continued from (`markGap`).
    floor: u64 = 1,
    /// The newest sequence evicted from the ring, of any tenant and per
    /// tenant (keys owned).
    evicted_max: u64 = 0,
    evicted: std.StringHashMapUnmanaged(u64) = .empty,
    /// Events of open transactions, by transaction id: at most as many each
    /// as the ring retains. A transaction with more is in `overflowed`
    /// instead, and its COMMIT is a gap for the tenants it touched.
    staged: std.AutoHashMapUnmanaged(u64, std.ArrayListUnmanaged(Staged)) = .{},
    overflowed: std.AutoHashMapUnmanaged(u64, Touched) = .{},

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
        self.forgetOverflowedLocked();
        self.overflowed.deinit(self.allocator);
        self.forgetEvictedLocked();
        self.evicted.deinit(self.allocator);
        self.allocator.free(self.ring);
    }

    /// Number events from `first` on: a process starts above every sequence
    /// an earlier run gave out, so an earlier run's token is below the floor.
    /// Before the first event only.
    pub fn startAt(self: *Stream, first: u64) void {
        self.lock();
        defer self.unlock();
        self.next_sequence = first;
        self.floor = first;
    }

    /// Changes were, or may have been, missed here: no position given out so
    /// far can be continued from.
    pub fn markGap(self: *Stream) void {
        self.lock();
        defer self.unlock();
        self.markGapLocked();
    }

    fn markGapLocked(self: *Stream) void {
        self.next_sequence += 1;
        self.floor = self.next_sequence;
    }

    fn forgetOverflowedLocked(self: *Stream) void {
        var it = self.overflowed.valueIterator();
        while (it.next()) |t| t.deinit(self.allocator);
        self.overflowed.clearRetainingCapacity();
    }

    fn forgetEvictedLocked(self: *Stream) void {
        var it = self.evicted.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.evicted.clearRetainingCapacity();
    }

    /// `tenant` can no longer read its events up to `sequence`.
    fn noteLostLocked(self: *Stream, tenant: []const u8, sequence: u64) void {
        if (self.evicted.getPtr(tenant)) |seq| {
            seq.* = @max(seq.*, sequence);
            return;
        }
        // No room to record the tenant: every position at or below the
        // event is refused, whoever asks.
        if (self.evicted.count() >= max_evicted_tenants) {
            self.floor = @max(self.floor, sequence + 1);
            return;
        }
        const key = self.allocator.dupe(u8, tenant) catch {
            self.floor = @max(self.floor, sequence + 1);
            return;
        };
        self.evicted.put(self.allocator, key, sequence) catch {
            self.allocator.free(key);
            self.floor = @max(self.floor, sequence + 1);
        };
    }

    fn canContinueLocked(self: *const Stream, tenant: ?[]const u8, since: u64) bool {
        if (since < self.floor or since > self.next_sequence) return false;
        const lost = if (tenant) |t| self.evicted.get(t) orelse 0 else self.evicted_max;
        return since > lost;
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
            const lost = self.ring[self.head];
            self.evicted_max = @max(self.evicted_max, lost.sequence);
            if (!lost.retired) self.noteLostLocked(lost.tenant, lost.sequence);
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

    // CANARY: REQ=REQ-AUDIT-SR3-CDC-TENANT-DROP; FEATURE="CDC Engine"; ASPECT=RetireDroppedTenant; STATUS=TESTED; TEST=tests/test_audit_cdc.zig; OWNER=streaming; UPDATED=2026-12-22
    /// SR-3: `tenant` is being dropped with its data. Its events, retained or
    /// staged, stay for unscoped readers only, one `delete` of the `tenant`
    /// follows them, and no resume position given out so far continues a
    /// tenant created again under the name.
    pub fn retireTenant(self: *Stream, tenant: []const u8, now_ms: i64) !void {
        const dropped = try (Event{ .tenant = tenant, .graph = "", .change_type = .delete, .entity_type = .tenant, .entity_id = 0, .retired = true }).dupe(self.allocator);
        self.lock();
        defer self.unlock();
        var i: usize = 0;
        while (i < self.len) : (i += 1) {
            const e = &self.ring[(self.head + i) % self.ring.len];
            if (std.mem.eql(u8, e.tenant, tenant)) e.retired = true;
        }
        var it = self.staged.valueIterator();
        while (it.next()) |list| for (list.items) |*s| {
            if (std.mem.eql(u8, s.event.tenant, tenant)) s.event.retired = true;
        };
        const seq = self.appendOwnedLocked(dropped, now_ms);
        self.noteLostLocked(tenant, seq);
    }

    // CANARY: REQ=REQ-AUDIT-CDC-STAGED-LIMIT; FEATURE="CDC Engine"; ASPECT=StagedEventsBounded; STATUS=TESTED; TEST=tests/test_audit_cdc.zig; OWNER=streaming; UPDATED=2026-12-22
    /// Hold `events` (copied) for transaction `txn` until it commits.
    pub fn stage(self: *Stream, txn: u64, pos: usize, events: []const Event) !void {
        if (events.len == 0) return;
        {
            self.lock();
            defer self.unlock();
            if (self.overflowed.getPtr(txn)) |touched| {
                for (events) |e| touched.add(self.allocator, e.tenant);
                return;
            }
            const held = if (self.staged.getPtr(txn)) |list| list.items.len else 0;
            if (held + events.len > self.ring.len) {
                try self.overflowed.ensureUnusedCapacity(self.allocator, 1);
                var touched: Touched = .{};
                if (self.staged.getPtr(txn)) |list| for (list.items) |s| touched.add(self.allocator, s.event.tenant);
                for (events) |e| touched.add(self.allocator, e.tenant);
                self.overflowed.putAssumeCapacity(txn, touched);
                self.dropStagedLocked(txn);
                return;
            }
        }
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
        if (self.overflowed.fetchRemove(txn)) |kv| {
            var touched = kv.value;
            defer touched.deinit(self.allocator);
            return self.commitTouchedLocked(&touched);
        }
        var kv = self.staged.fetchRemove(txn) orelse return;
        defer kv.value.deinit(self.allocator);
        for (kv.value.items) |s| _ = self.appendOwnedLocked(s.event, now_ms);
    }

    // CANARY: REQ=REQ-AUDIT-CDC-TENANT-GAP; FEATURE="CDC Engine"; ASPECT=OversizedCommitGapPerTenant; STATUS=TESTED; TEST=tests/test_audit_backup_capture.zig; OWNER=streaming; UPDATED=2026-12-23
    /// A commit whose events are gone: it has a sequence number, and whoever
    /// may read one of its tenants cannot continue from a position before it.
    fn commitTouchedLocked(self: *Stream, touched: *const Touched) void {
        if (touched.all) return self.markGapLocked();
        const seq = self.next_sequence;
        self.next_sequence += 1;
        self.evicted_max = @max(self.evicted_max, seq);
        var it = touched.tenants.keyIterator();
        while (it.next()) |t| self.noteLostLocked(t.*, seq);
    }

    /// Transaction `txn` undid every change from undo position `keep_pos`
    /// on (0: the whole transaction): its staged events from there are
    /// dropped.
    pub fn truncateStaged(self: *Stream, txn: u64, keep_pos: usize) void {
        self.lock();
        defer self.unlock();
        if (keep_pos == 0) if (self.overflowed.fetchRemove(txn)) |kv| {
            var touched = kv.value;
            touched.deinit(self.allocator);
        };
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
        self.forgetEvictedLocked();
        self.markGapLocked();
        var it = self.staged.valueIterator();
        while (it.next()) |list| {
            for (list.items) |s| s.event.deinit(self.allocator);
            list.deinit(self.allocator);
        }
        self.staged.clearRetainingCapacity();
        self.forgetOverflowedLocked();
    }

    fn dropStagedLocked(self: *Stream, txn: u64) void {
        var kv = self.staged.fetchRemove(txn) orelse return;
        for (kv.value.items) |s| s.event.deinit(self.allocator);
        kv.value.deinit(self.allocator);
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
        return !e.retired and std.mem.eql(u8, e.tenant, t);
    }

    /// Copies of the retained events of `tenant` (null: every tenant, only
    /// for an unscoped session in permissive mode) with sequence >=
    /// `since`, oldest first, at most `limit`. Free with `freeEvents`.
    /// `since` 0 reads from the oldest retained event; any other position is
    /// a resume, refused with `error.CdcResumeGap` when events after it are
    /// gone or were never captured.
    pub fn read(self: *Stream, allocator: std.mem.Allocator, tenant: ?[]const u8, since: u64, limit: usize) ![]Event {
        var out: std.ArrayListUnmanaged(Event) = .empty;
        errdefer {
            for (out.items) |e| e.deinit(allocator);
            out.deinit(allocator);
        }
        self.lock();
        defer self.unlock();
        if (since != 0 and !self.canContinueLocked(tenant, since)) return error.CdcResumeGap;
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
