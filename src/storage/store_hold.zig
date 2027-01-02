// CANARY: REQ=REQ-AUDIT-BACKUP-ONE-POINT; FEATURE="Backup Restore"; ASPECT=WholeStoreHold; STATUS=TESTED; TEST=tests/test_audit_backup_consistency.zig; OWNER=storage; UPDATED=2026-12-22
//! Holds every writer of the data directory off for a moment, so that a
//! backup copies the whole store as it was at one point: every graph, the
//! schema catalog, the graph registry, the full-text and time-series data and
//! the undo log of open transactions (`txn_undo.wal`).
//!
//! That point is what a crash would leave, so it needs no transaction to end:
//! an explicit transaction holds no lock between its statements, and what an
//! open one wrote is undone from the undo log when the restored store starts,
//! exactly as after a crash.
//!
//! Every step only tries its lock until a deadline and never waits while it
//! blocks others for longer than an attempt's budget: a statement running on
//! one graph must not stop the other graphs for as long as it runs. A failed
//! attempt lets everything go, waits for what was busy holding nothing, and
//! starts again.
//!
//! Order: the store lock SHARED, so that a Raft snapshot does not swap graphs
//! meanwhile; every user graph's `rwlock` SHARED (one the caller waited for
//! first); the Raft node's applies (a leader's request holds its graph's lock
//! until its entry is applied, so the graphs come first); the graph layout lock
//! EXCLUSIVE; the auth DDL lock; `__geode_security`'s `rwlock` SHARED; each
//! graph's `replicated_apply_mutex` and shard locks; the leaf locks of the
//! full-text indexes, the time-series stores and the undo log. Up to
//! `__geode_security` this is the order the statements use: a security change
//! and a DROP GRAPH hold a user graph's lock, then the layout lock, then the
//! auth DDL lock, then `__geode_security`. With the user graphs held no new
//! one starts, and one that has started finds the next lock it needs free.
//!
//! The threads of the storage libraries take none of these locks. A
//! time-series store flushes and compacts on a pool of its own, so its hold
//! (`Store.holdUntil`) also waits until none of them is at work. The full-text
//! engines flush and merge on the writing thread, under the lock held here.

const std = @import("std");
const graph_store = @import("../graph_store.zig");
const adapter_mod = @import("graph_storage_adapter.zig");
const fts_mod = @import("fts_storage_adapter.zig");
const ts_mod = @import("../timeseries/timeseries.zig");
const eval = @import("../eval.zig");
const cluster = @import("../distributed/cluster.zig");
const auth_ddl_lock = @import("../security/auth_ddl_lock.zig");
const txn_durable_undo = @import("../txn_durable_undo.zig");
const graph_layout = @import("graph_layout_lock.zig");
const poll = @import("poll_lock.zig");

const Allocator = std.mem.Allocator;
const StorageAdapter = adapter_mod.StorageAdapter;
const RaftNode = @import("../distributed/raft_consensus.zig").RaftNode;

/// How long a backup keeps trying before it gives up (`error.BackupStoreBusy`).
pub var max_wait_ns: u64 = 60 * std.time.ns_per_s;

/// The longest an attempt holds writers off while it waits for a lock; doubled
/// each time, since a lock may be free only seldom.
const first_budget_ns: u64 = 100 * std.time.ns_per_ms;
const max_budget_ns: u64 = 2 * std.time.ns_per_s;

/// How long writers were held off, over every attempt.
pub const Stall = struct {
    total_ns: u64 = 0,
    longest_ns: u64 = 0,
    holds: u32 = 0,

    fn add(self: *Stall, ns: u64) void {
        self.total_ns += ns;
        self.longest_ns = @max(self.longest_ns, ns);
        self.holds += 1;
    }
};

pub const StoreHold = struct {
    allocator: Allocator,
    adapter: *StorageAdapter,
    graphs: std.ArrayList(StorageAdapter.HeldGraph) = .empty,
    names: std.StringHashMapUnmanaged(void) = .empty,
    store: bool = false,
    raft: ?*RaftNode = null,
    auth: ?auth_ddl_lock.Guard = null,
    layout: bool = false,
    fts: std.ArrayList(FtsHold) = .empty,
    ts: std.ArrayList(*ts_mod.Store) = .empty,
    undo: ?*txn_durable_undo.Log = null,
    since_ns: ?u64 = null,
    stall: ?*Stall = null,

    /// What an attempt found locked.
    const Busy = union(enum) {
        nothing,
        store,
        /// A user graph; the name is owned.
        graph: []u8,
        /// A graph whose time-series store is flushing or compacting; owned.
        timeseries: []u8,
        security_graph,
        raft: *RaftNode,
        layout,
        auth,

        fn deinit(self: *Busy, allocator: Allocator) void {
            switch (self.*) {
                .graph, .timeseries => |n| allocator.free(n),
                else => {},
            }
            self.* = .nothing;
        }
    };

    const FtsHold = struct { adapter: *fts_mod.FtsStorageAdapter, hold: fts_mod.FtsStorageAdapter.WriteHold };

    /// Hold the store `adapter` has open.
    pub fn acquire(allocator: Allocator, adapter: *StorageAdapter) !StoreHold {
        return acquireCounted(allocator, adapter, null);
    }

    /// `acquire`; `stall` is told how long each attempt and the hold itself
    /// kept writers off.
    pub fn acquireCounted(allocator: Allocator, adapter: *StorageAdapter, stall: ?*Stall) !StoreHold {
        const limit = poll.now() +| max_wait_ns;
        var budget = first_budget_ns;
        var busy: Busy = .nothing;
        defer busy.deinit(allocator);
        while (true) {
            var self: StoreHold = .{ .allocator = allocator, .adapter = adapter, .stall = stall };
            if (self.attempt(&busy, budget, limit)) |held| {
                if (held) return self;
            } else |err| {
                self.release();
                return err;
            }
            self.release();
            if (poll.now() >= limit) return error.BackupStoreBusy;
            poll.sleep(5 * std.time.ns_per_ms);
            budget = @min(budget * 2, max_budget_ns);
        }
    }

    /// Wait for what was busy last time, holding nothing. A user graph is kept,
    /// since it comes first anyway. False at `limit`.
    fn waitFor(self: *StoreHold, busy: *Busy, limit: u64) !bool {
        switch (busy.*) {
            .nothing => {},
            .store => {
                if (!graph_store.tryAcquireStoreLockUntil(limit)) return false;
                graph_store.releaseStoreLock();
            },
            .graph => |name| {
                if (try self.adapter.holdGraphShared(name, limit)) |h| {
                    try self.keep(h);
                } else if (self.adapter.hasOpenGraph(name)) return false;
            },
            .security_graph => if (try self.adapter.holdGraphShared(graph_store.SECURITY_GRAPH_NAME, limit)) |held| {
                var h = held;
                h.release();
            },
            .timeseries => |name| while (try self.adapter.holdGraphShared(name, limit)) |held| {
                var h = held;
                const idle = if (h.mg.ts_store) |store| store.workersIdle() else true;
                h.release();
                if (idle) break;
                if (poll.now() >= limit) return false;
                poll.sleep(5 * std.time.ns_per_ms);
            },
            .raft => |node| {
                if (!node.pauseApplies(limit)) return false;
                node.resumeApplies();
            },
            .layout => {
                if (!graph_layout.tryExclusiveUntil(limit)) return false;
                graph_layout.releaseExclusive();
            },
            .auth => (auth_ddl_lock.tryAcquireUntil(limit) orelse return false).release(),
        }
        busy.deinit(self.allocator);
        return true;
    }

    /// Whether everything is held. False: something was locked past the budget
    /// (`busy`), or the set of graphs changed meanwhile.
    fn attempt(self: *StoreHold, busy: *Busy, budget: u64, limit: u64) !bool {
        if (!try self.waitFor(busy, limit)) return false;
        const since = poll.now();
        self.since_ns = since;
        const deadline = @min(since +| budget, limit);
        if (!graph_store.tryAcquireStoreLockUntil(deadline)) {
            busy.* = .store;
            return false;
        }
        self.store = true;
        const names = try self.adapter.registeredGraphNames(self.allocator);
        defer {
            for (names) |n| self.allocator.free(n);
            self.allocator.free(names);
        }
        var security = false;
        for (names) |name| {
            if (std.mem.eql(u8, name, graph_store.SECURITY_GRAPH_NAME)) {
                security = true;
                continue;
            }
            if (self.holds(name)) continue;
            if (try self.adapter.holdGraphShared(name, deadline)) |h| {
                try self.keep(h);
            } else if (self.adapter.hasOpenGraph(name)) {
                busy.* = .{ .graph = try self.allocator.dupe(u8, name) };
                return false;
            }
        }
        if (cluster.getGlobalClusterCoordinator()) |c| {
            if (!c.raft.pauseApplies(deadline)) {
                busy.* = .{ .raft = c.raft };
                return false;
            }
            self.raft = c.raft;
        }
        if (!graph_layout.tryExclusiveUntil(deadline)) {
            busy.* = .layout;
            return false;
        }
        self.layout = true;
        self.auth = auth_ddl_lock.tryAcquireUntil(deadline) orelse {
            busy.* = .auth;
            return false;
        };
        if (security) {
            if (try self.adapter.holdGraphShared(graph_store.SECURITY_GRAPH_NAME, deadline)) |h| {
                try self.keep(h);
            } else if (self.adapter.hasOpenGraph(graph_store.SECURITY_GRAPH_NAME)) {
                busy.* = .security_graph;
                return false;
            }
        }
        for (self.graphs.items) |*h| {
            if (!h.holdWriters(deadline)) return false;
        }
        // Every graph there is now, is held: none is made or dropped any more.
        if (!try self.holdsEveryGraph()) return false;

        for (self.graphs.items) |h| {
            if (h.mg.fts_adapter) |fa| {
                const hold = (try fa.holdWrites(self.allocator, deadline)) orelse return false;
                self.fts.append(self.allocator, .{ .adapter = fa, .hold = hold }) catch |err| {
                    var held = hold;
                    fa.releaseWrites(self.allocator, &held);
                    return err;
                };
            }
            if (h.mg.ts_store) |store| if (!try self.holdTimeseries(store, deadline)) {
                busy.* = .{ .timeseries = try self.allocator.dupe(u8, h.mg.name) };
                return false;
            };
        }
        if (eval.getGlobalTimeseriesStore()) |store| if (!try self.holdTimeseries(store, deadline)) return false;
        if (txn_durable_undo.current()) |log| {
            if (!log.holdUntil(deadline)) return false;
            self.undo = log;
        }
        return true;
    }

    fn keep(self: *StoreHold, held: StorageAdapter.HeldGraph) !void {
        errdefer {
            var h = held;
            h.release();
        }
        try self.graphs.ensureUnusedCapacity(self.allocator, 1);
        try self.names.put(self.allocator, held.mg.name, {});
        self.graphs.appendAssumeCapacity(held);
    }

    fn holds(self: *const StoreHold, name: []const u8) bool {
        return self.names.contains(name);
    }

    fn holdsEveryGraph(self: *StoreHold) !bool {
        const names = try self.adapter.registeredGraphNames(self.allocator);
        defer {
            for (names) |n| self.allocator.free(n);
            self.allocator.free(names);
        }
        for (names) |name| {
            if (!self.holds(name) and self.adapter.hasOpenGraph(name)) return false;
        }
        return true;
    }

    fn holdTimeseries(self: *StoreHold, store: *ts_mod.Store, deadline: u64) !bool {
        for (self.ts.items) |held| if (held == store) return true;
        try self.ts.ensureUnusedCapacity(self.allocator, 1);
        if (!store.holdUntil(deadline)) return false;
        self.ts.appendAssumeCapacity(store);
        return true;
    }

    /// Whether nothing wrote since `acquire`: false when the Raft node could
    /// not hold a committed entry back.
    pub fn intact(self: *const StoreHold) bool {
        const node = self.raft orelse return true;
        return node.pauseHeld();
    }

    pub fn release(self: *StoreHold) void {
        if (self.undo) |log| log.releaseHold();
        for (self.ts.items) |store| store.releaseHold();
        for (self.fts.items) |*f| f.adapter.releaseWrites(self.allocator, &f.hold);
        if (self.auth) |guard| guard.release();
        if (self.layout) graph_layout.releaseExclusive();
        self.names.deinit(self.allocator); // its keys are the graphs'
        var i = self.graphs.items.len;
        while (i > 0) {
            i -= 1;
            self.graphs.items[i].release();
        }
        if (self.store) graph_store.releaseStoreLock();
        // Last: a resumed apply must find no graph held.
        if (self.raft) |node| node.resumeApplies();
        if (self.stall) |stall| if (self.since_ns) |since| stall.add(poll.now() -| since);
        self.ts.deinit(self.allocator);
        self.fts.deinit(self.allocator);
        self.graphs.deinit(self.allocator);
        self.* = undefined;
    }
};
