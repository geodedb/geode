// CANARY: REQ=REQ-AUDIT-QR3-UNDO-CONFLICTS; FEATURE="TransactionManagement"; ASPECT=WriteClaims; STATUS=TESTED; TEST=tests/test_audit_txn_claims.zig; OWNER=storage; UPDATED=2026-12-22
//! First writer wins: what the open transactions have changed, and no one
//! else may change before they end.
//!
//! Sessions see each other's uncommitted changes, and writes are serialized
//! statement by statement, so another session could change data an open
//! transaction had changed, and that transaction's undo then met the later
//! change. Now a change inside an explicit transaction CLAIMS what its undo
//! needs, and every change is checked against the claims of the other open
//! transactions: an overlap fails its statement with
//! `error.TransactionConflict` (40001), before anything is written. So an undo
//! (ROLLBACK, a savepoint's, a restart's) never meets another session's change
//! and is simply its transaction's entries, newest first.
//!
//! A claim lasts until its transaction ENDS, also when the change was undone
//! since (ROLLBACK TO, a failed statement): the durable undo log still has its
//! entry, and a restart would undo it over a later commit. An auto-commit
//! statement claims nothing: it holds its graph's lock from its first change
//! to its commit. A transaction never conflicts with itself.
//!
//! What conflicts:
//!   * the same property of a node or relationship, the same label of a node;
//!   * the delete of a node or relationship that has a claim;
//!   * any use of a node or relationship another open transaction created or
//!     deleted: a change, a delete, a relationship to it, a MERGE that finds
//!     it;
//!   * the delete of an end node of a relationship it deleted;
//!   * a UNIQUE key it has given up, and a change of a constrained label or
//!     property of a node on which it changed one (`unique_constraints`).
//! Two properties of one node do not.
//!
//! Lock order: `mutex` is a leaf. The check and the claim are made under the
//! graph lock the write holds; the write fast paths, which record nothing,
//! decline a graph with claims (`openIn`) under theirs.

const std = @import("std");
const builtin = @import("builtin");
const graph_store = @import("graph_store.zig");
const statement_undo = @import("statement_undo.zig");
const txn_undo_log = @import("txn_undo_log.zig");

const UndoEntry = txn_undo_log.UndoEntry;

const Kind = enum(u8) {
    /// Created or deleted: nobody else may use it.
    node,
    edge,
    /// Changed, or an end of a deleted relationship: it must not be deleted.
    node_kept,
    edge_kept,
    node_property,
    node_label,
    edge_property,
    /// A node on which a label or property of constraint `name` changed.
    node_rule,
    /// A key of a UNIQUE constraint (`id` its hash).
    unique_key,
    /// Tenant `id` (a hash), of which a node or relationship was deleted.
    tenant,
};

const Key = struct { kind: Kind, id: u64, name: u64 = 0 };

pub fn nameHash(name: []const u8) u64 {
    return std.hash.Wyhash.hash(0, name);
}

/// A change about to be made.
pub const Change = union(enum) {
    create_node: u64,
    create_edge: struct { id: u64, from: u64, to: u64 },
    delete_node: u64,
    delete_edge: struct { id: u64, from: u64, to: u64 },
    node_property: struct { id: u64, key: []const u8 },
    node_label: struct { id: u64, label: []const u8 },
    edge_property: struct { id: u64, key: []const u8 },
    /// Of constraint `rule` (a hash) on node `id`.
    node_rule: struct { id: u64, rule: u64 },
    unique_key: u64,
    /// The deleted node or relationship is this tenant's: its undo gives it
    /// back.
    tenant_row: []const u8,
    drop_tenant: []const u8,

    /// Whose claim by another transaction the change must not meet.
    fn meets(self: Change) Keys {
        return switch (self) {
            .create_node, .tenant_row => .{},
            .drop_tenant => |t| .of(&.{.{ .kind = .tenant, .id = nameHash(t) }}),
            .create_edge => |e| .of(&.{ .{ .kind = .node, .id = e.from }, .{ .kind = .node, .id = e.to } }),
            .delete_node => |id| .of(&.{ .{ .kind = .node, .id = id }, .{ .kind = .node_kept, .id = id } }),
            .delete_edge => |e| .of(&.{ .{ .kind = .edge, .id = e.id }, .{ .kind = .edge_kept, .id = e.id } }),
            .node_property => |p| .of(&.{ .{ .kind = .node_property, .id = p.id, .name = nameHash(p.key) }, .{ .kind = .node, .id = p.id } }),
            .node_label => |l| .of(&.{ .{ .kind = .node_label, .id = l.id, .name = nameHash(l.label) }, .{ .kind = .node, .id = l.id } }),
            .edge_property => |p| .of(&.{ .{ .kind = .edge_property, .id = p.id, .name = nameHash(p.key) }, .{ .kind = .edge, .id = p.id } }),
            .node_rule => |r| .of(&.{.{ .kind = .node_rule, .id = r.id, .name = r.rule }}),
            .unique_key => |h| .of(&.{.{ .kind = .unique_key, .id = h }}),
        };
    }

    /// What undoing the change needs as it left it.
    fn claims(self: Change) Keys {
        return switch (self) {
            .create_node, .delete_node => |id| .of(&.{.{ .kind = .node, .id = id }}),
            .create_edge => |e| .of(&.{.{ .kind = .edge, .id = e.id }}),
            .delete_edge => |e| .of(&.{ .{ .kind = .edge, .id = e.id }, .{ .kind = .node_kept, .id = e.from }, .{ .kind = .node_kept, .id = e.to } }),
            .node_property => |p| .of(&.{ .{ .kind = .node_property, .id = p.id, .name = nameHash(p.key) }, .{ .kind = .node_kept, .id = p.id } }),
            .node_label => |l| .of(&.{ .{ .kind = .node_label, .id = l.id, .name = nameHash(l.label) }, .{ .kind = .node_kept, .id = l.id } }),
            .edge_property => |p| .of(&.{ .{ .kind = .edge_property, .id = p.id, .name = nameHash(p.key) }, .{ .kind = .edge_kept, .id = p.id } }),
            .node_rule, .unique_key => self.meets(),
            .tenant_row => |t| .of(&.{.{ .kind = .tenant, .id = nameHash(t) }}),
            .drop_tenant => .{},
        };
    }

    /// The change a log entry undoes; a created relationship's ends are not
    /// in its entry.
    fn undoneBy(entry: UndoEntry, ends: *const Ends) Change {
        return switch (entry) {
            .CreateNode => |e| .{ .create_node = e.node_id },
            .DeleteNode => |e| .{ .delete_node = e.node_id },
            .CreateEdge => |e| blk: {
                const pair = ends.get(e.edge_id) orelse [2]u64{ 0, 0 };
                break :blk .{ .create_edge = .{ .id = e.edge_id, .from = pair[0], .to = pair[1] } };
            },
            .DeleteEdge => |e| .{ .delete_edge = .{ .id = e.edge_id, .from = e.from_id, .to = e.to_id } },
            .SetNodeProperty => |e| .{ .node_property = .{ .id = e.node_id, .key = e.key } },
            .RemoveNodeProperty => |e| .{ .node_property = .{ .id = e.node_id, .key = e.old_value.key } },
            inline .AddNodeLabel, .RemoveNodeLabel => |e| .{ .node_label = .{ .id = e.node_id, .label = e.label } },
            .SetEdgeProperty => |e| .{ .edge_property = .{ .id = e.edge_id, .key = e.key } },
            .RemoveEdgeProperty => |e| .{ .edge_property = .{ .id = e.edge_id, .key = e.old_value.key } },
        };
    }
};

const Keys = struct {
    buf: [3]Key = undefined,
    len: usize = 0,

    fn of(keys: []const Key) Keys {
        var k: Keys = .{ .len = keys.len };
        @memcpy(k.buf[0..keys.len], keys);
        return k;
    }

    fn slice(self: *const Keys) []const Key {
        return self.buf[0..self.len];
    }
};

pub const Error = error{
    /// 40001: another open transaction has a claim on it.
    TransactionConflict,
    /// 53200, all three: the transaction has `max_claims` already,
    TransactionTooLarge,
    /// its user's open transactions together have `max_user_claims`,
    UserTransactionsTooLarge,
    /// or all open transactions together have `max_open_claims`.
    OpenTransactionsTooLarge,
    OutOfMemory,
};

/// Claims one transaction may hold, about 100 bytes each: one for a node or
/// relationship it creates, two or three for any other change. Its next
/// change is refused then; none goes unclaimed.
pub var max_claims: usize = 4_000_000;

/// Claims every transaction may hold whatever the others hold (about 100 KB):
/// past them it needs room under the two limits below. A statement that would
/// pass a limit fails, and rolls its own transaction back.
pub var min_claims: usize = 1_000;

/// Claims the open transactions of one user may hold together, their first
/// `min_claims` too: half of `max_open_claims`, so no user can take it all.
pub var max_user_claims: usize = 4_000_000;

/// Claims past their first `min_claims` that all open transactions may hold
/// together, about 800 MB. With the first ones the most is
/// `max_open_claims + min_claims * open transactions`: a QUIC server has at
/// most 10,000 connections (`--max-connections`), each with a session on its
/// first stream, and 1,024 more on additional streams
/// (`active_stream_registry`): 1.1 GB; a gRPC user at most 1,024 sessions
/// (`--grpc-max-sessions-per-principal`): 100 MB each.
pub var max_open_claims: usize = 8_000_000;

/// Claims released in one hold of the mutex, which every write takes while a
/// transaction is open.
pub const release_chunk = 4096;

/// Several transactions can need one node kept; everything else has one.
const Holder = struct {
    txn: u64,
    next: ?*Holder = null,
    /// A node `txn` created: its `Txn.savepoints` then. Otherwise 0.
    created: u32 = 0,
};

/// A label or property of `graph` (all hashes).
const Name = struct { kind: enum { label, property }, name: u64, graph: u64 };

const Txn = struct {
    /// `statement_undo.userId` of its first change.
    user: u64,
    /// `min_claims` then.
    floor: usize,
    /// Counts from 1, one more at each savepoint.
    savepoints: u32 = 1,
    /// What an undo of it could give or take a node that stays (`undoTouches`).
    touched: std.AutoHashMapUnmanaged(Name, void) = .empty,
    keys: std.ArrayListUnmanaged(Key) = .empty,
    /// The graphs it changed.
    graphs: std.ArrayListUnmanaged([]u8) = .empty,
    /// The memory its undo entries hold (`statement_undo`).
    undo_bytes: u64 = 0,

    fn in(self: *const Txn, graph: []const u8) bool {
        for (self.graphs.items) |g| if (std.mem.eql(u8, g, graph)) return true;
        return false;
    }
};

pub const Claims = struct {
    allocator: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    txns: std.AutoHashMapUnmanaged(u64, *Txn) = .empty,
    held: std.AutoHashMapUnmanaged(Key, Holder) = .empty,
    /// Every transaction's `keys`; those past its `floor`; each user's.
    count: usize = 0,
    shared: usize = 0,
    users: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    /// Every transaction's `undo_bytes`.
    undo_total: std.atomic.Value(u64) = .init(0),
    /// `txns.count()`, read without the mutex: the one check of a write while
    /// no transaction holds a change.
    open: std.atomic.Value(u32) = .init(0),

    fn lock(self: *Claims) void {
        self.mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    }

    fn unlock(self: *Claims) void {
        self.mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    }

    /// Transactions with claims.
    pub fn openTxns(self: *const Claims) usize {
        return self.open.load(.acquire);
    }

    /// Transaction `txn` (0: an auto-commit statement) is about to make
    /// `change` in `graph`, whose lock it holds.
    pub fn claim(self: *Claims, txn: u64, graph: []const u8, change: Change) Error!void {
        if (txn == 0 and self.openTxns() == 0) return;
        self.lock();
        defer self.unlock();
        const meets = change.meets();
        for (meets.slice()) |key| if (self.heldByOther(key, txn)) return error.TransactionConflict;
        if (txn == 0) return;
        const t = try self.txnLocked(txn, graph);
        // A node or relationship of its own is claimed whole.
        const own: ?*const Holder = switch (change) {
            inline .node_property, .node_label, .node_rule => |c| self.holder(.{ .kind = .node, .id = c.id }, txn),
            .edge_property => |c| self.holder(.{ .kind = .edge, .id = c.id }, txn),
            else => null,
        };
        // Undoing a change of a node created since the last savepoint takes
        // the node too.
        if (own == null or own.?.created != t.savepoints) switch (change) {
            .node_property => |c| try t.touched.put(self.allocator, .{ .kind = .property, .name = nameHash(c.key), .graph = nameHash(graph) }, {}),
            .node_label => |c| try t.touched.put(self.allocator, .{ .kind = .label, .name = nameHash(c.label), .graph = nameHash(graph) }, {}),
            else => {},
        };
        if (own != null) return;
        const claims = change.claims();
        var more: usize = 0;
        for (claims.slice()) |key| if (!self.holds(key, txn)) {
            more += 1;
        };
        const had = t.keys.items.len;
        if (had + more > max_claims) return error.TransactionTooLarge;
        if (more > 0 and had + more > t.floor) {
            if ((self.users.get(t.user) orelse 0) + more > max_user_claims) return error.UserTransactionsTooLarge;
            if (self.shared + had + more - @max(had, t.floor) > max_open_claims) return error.OpenTransactionsTooLarge;
        }
        for (claims.slice()) |key| try self.holdLocked(t, txn, key, if (change == .create_node) t.savepoints else 0);
    }

    /// A statement of transaction `txn` left `bytes` of undo entries with it.
    pub fn chargeUndo(self: *Claims, txn: u64, bytes: u64) void {
        self.lock();
        defer self.unlock();
        const t = self.txns.get(txn) orelse return;
        t.undo_bytes += bytes;
        _ = self.undo_total.fetchAdd(bytes, .monotonic);
    }

    /// A savepoint's rollback undid `bytes` of them.
    pub fn refundUndo(self: *Claims, txn: u64, bytes: u64) void {
        self.lock();
        defer self.unlock();
        const t = self.txns.get(txn) orelse return;
        const less = @min(bytes, t.undo_bytes);
        t.undo_bytes -= less;
        _ = self.undo_total.fetchSub(less, .monotonic);
    }

    pub fn undoBytes(self: *Claims, txn: u64) u64 {
        if (txn == 0 or self.openTxns() == 0) return 0;
        self.lock();
        defer self.unlock();
        return if (self.txns.get(txn)) |t| t.undo_bytes else 0;
    }

    /// Transaction `txn` set a savepoint.
    pub fn savepoint(self: *Claims, txn: u64) void {
        if (self.openTxns() == 0) return;
        self.lock();
        defer self.unlock();
        if (self.txns.get(txn)) |t| t.savepoints += 1;
    }

    /// Would `change` meet another transaction's claim? For what is not a
    /// change: a write that finds what it would leave, a MERGE that matches.
    pub fn check(self: *Claims, txn: u64, change: Change) error{TransactionConflict}!void {
        if (self.openTxns() == 0) return;
        const meets = change.meets();
        self.lock();
        defer self.unlock();
        for (meets.slice()) |key| if (self.heldByOther(key, txn)) return error.TransactionConflict;
    }

    /// Does an open transaction hold changes in `graph`?
    pub fn openIn(self: *Claims, graph: []const u8) bool {
        return self.othersIn(0, graph);
    }

    /// Does an open transaction other than `txn`?
    pub fn othersIn(self: *Claims, txn: u64, graph: []const u8) bool {
        if (self.openTxns() == 0) return false;
        self.lock();
        defer self.unlock();
        var it = self.txns.iterator();
        while (it.next()) |t| if (t.key_ptr.* != txn and t.value_ptr.*.in(graph)) return true;
        return false;
    }

    /// For a write that records nothing, with the graph's lock held: refuse
    /// while an open transaction holds changes in `graph`.
    pub fn refuseIn(self: *Claims, graph: []const u8) error{TransactionConflict}!void {
        if (self.openIn(graph)) return error.TransactionConflict;
    }

    /// An open transaction whose undo (a savepoint's too) could give or take a
    /// node of `graph` label `label` or one of `props`.
    pub fn undoTouches(self: *Claims, graph: []const u8, label: []const u8, props: []const []const u8) ?u64 {
        if (self.openTxns() == 0) return null;
        const in = nameHash(graph);
        self.lock();
        defer self.unlock();
        var it = self.txns.iterator();
        while (it.next()) |t| {
            const touched = &t.value_ptr.*.touched;
            if (touched.contains(.{ .kind = .label, .name = nameHash(label), .graph = in })) return t.key_ptr.*;
            for (props) |p| if (touched.contains(.{ .kind = .property, .name = nameHash(p), .graph = in })) return t.key_ptr.*;
        }
        return null;
    }

    /// Calls `each(ctx, name)` for the graphs `txn` changed, with the mutex
    /// free: `each` may take other locks.
    pub fn forGraphs(self: *Claims, txn: u64, ctx: anytype, comptime each: fn (@TypeOf(ctx), []const u8) void) error{OutOfMemory}!void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const names = blk: {
            self.lock();
            defer self.unlock();
            const t = self.txns.get(txn) orelse return;
            const names = try arena.allocator().alloc([]const u8, t.graphs.items.len);
            for (names, t.graphs.items) |*n, g| n.* = try arena.allocator().dupe(u8, g);
            break :blk names;
        };
        for (names) |n| each(ctx, n);
    }

    /// Transaction `txn` is over. Its claims go in chunks, and hold until then.
    pub fn end(self: *Claims, txn: u64) void {
        if (self.openTxns() == 0) return;
        while (self.releaseSome(txn)) {}
    }

    pub fn clear(self: *Claims) void {
        while (true) {
            const txn = blk: {
                self.lock();
                defer self.unlock();
                var it = self.txns.keyIterator();
                break :blk (it.next() orelse return).*;
            };
            self.end(txn);
        }
    }

    fn heldByOther(self: *const Claims, key: Key, txn: u64) bool {
        if (builtin.is_test and test_overlaps) return false;
        const first = self.held.getPtr(key) orelse return false;
        return first.txn != txn or first.next != null;
    }

    fn holds(self: *const Claims, key: Key, txn: u64) bool {
        return self.holder(key, txn) != null;
    }

    fn holder(self: *const Claims, key: Key, txn: u64) ?*const Holder {
        var h: ?*const Holder = self.held.getPtr(key);
        while (h) |x| : (h = x.next) if (x.txn == txn) return x;
        return null;
    }

    fn txnLocked(self: *Claims, txn: u64, graph: []const u8) error{OutOfMemory}!*Txn {
        const a = self.allocator;
        const t = self.txns.get(txn) orelse blk: {
            try self.txns.ensureUnusedCapacity(a, 1);
            const t = try a.create(Txn);
            t.* = .{ .user = statement_undo.userId(), .floor = min_claims };
            self.txns.putAssumeCapacity(txn, t);
            self.open.store(self.txns.count(), .release);
            break :blk t;
        };
        if (!t.in(graph)) {
            try t.graphs.ensureUnusedCapacity(a, 1);
            t.graphs.appendAssumeCapacity(try a.dupe(u8, graph));
        }
        return t;
    }

    fn holdLocked(self: *Claims, t: *Txn, txn: u64, key: Key, created: u32) error{OutOfMemory}!void {
        if (self.holds(key, txn)) return;
        try t.keys.ensureUnusedCapacity(self.allocator, 1);
        try self.users.ensureUnusedCapacity(self.allocator, 1);
        const gop = try self.held.getOrPut(self.allocator, key);
        if (gop.found_existing) {
            const more = try self.allocator.create(Holder);
            more.* = .{ .txn = txn, .next = gop.value_ptr.next, .created = created };
            gop.value_ptr.next = more;
        } else gop.value_ptr.* = .{ .txn = txn, .created = created };
        t.keys.appendAssumeCapacity(key);
        self.count += 1;
        if (t.keys.items.len > t.floor) self.shared += 1;
        const of_user = self.users.getOrPutAssumeCapacity(t.user);
        of_user.value_ptr.* = if (of_user.found_existing) of_user.value_ptr.* + 1 else 1;
    }

    /// Release `release_chunk` claims of `txn`; false when it has none left, and
    /// is forgotten.
    pub fn releaseSome(self: *Claims, txn: u64) bool {
        const a = self.allocator;
        self.lock();
        defer self.unlock();
        const t = self.txns.get(txn) orelse return false;
        for (0..@min(release_chunk, t.keys.items.len)) |_| self.releaseLocked(t, txn);
        if (t.keys.items.len > 0) return true;
        _ = self.txns.remove(txn);
        _ = self.undo_total.fetchSub(t.undo_bytes, .monotonic);
        for (t.graphs.items) |g| a.free(g);
        t.graphs.deinit(a);
        t.keys.deinit(a);
        t.touched.deinit(a);
        a.destroy(t);
        // The maps are kept only while a transaction is open.
        if (self.txns.count() == 0) {
            self.txns.clearAndFree(a);
            self.held.clearAndFree(a);
            self.users.clearAndFree(a);
        }
        self.open.store(self.txns.count(), .release);
        return false;
    }

    /// Release the newest claim of `t`, transaction `txn`.
    fn releaseLocked(self: *Claims, t: *Txn, txn: u64) void {
        const a = self.allocator;
        if (t.keys.items.len > t.floor) self.shared -= 1;
        const key = t.keys.pop().?;
        self.count -= 1;
        const of_user = self.users.getPtr(t.user).?;
        of_user.* -= 1;
        if (of_user.* == 0) _ = self.users.remove(t.user);
        const first = self.held.getPtr(key).?;
        if (first.txn == txn) {
            const next = first.next orelse {
                _ = self.held.remove(key);
                return;
            };
            first.* = next.*;
            a.destroy(next);
            return;
        }
        var prev = first;
        while (prev.next.?.txn != txn) prev = prev.next.?;
        const mine = prev.next.?;
        prev.next = mine.next;
        a.destroy(mine);
    }
};

/// A test's: no change conflicts, as before claims, to leave a log like an
/// earlier version's.
pub var test_overlaps = false;

/// The running sessions' claims.
pub var live: Claims = .{ .allocator = statement_undo.allocator };

/// `live.claim` for the statement this thread works for. A conflict is also
/// recorded as the statement's failure: some callers cannot return it.
pub fn claim(graph: []const u8, change: Change) Error!void {
    live.claim(statement_undo.txnId(), graph, change) catch |err| return failed(err);
}

/// Does the statement's transaction, if it has one, hold what `entry` created?
pub fn createdIsClaimed(entry: UndoEntry) bool {
    const txn = statement_undo.txnId();
    if (txn == 0) return true;
    live.lock();
    defer live.unlock();
    return switch (entry) {
        .CreateNode => |e| live.holds(.{ .kind = .node, .id = e.node_id }, txn),
        .CreateEdge => |e| live.holds(.{ .kind = .edge, .id = e.edge_id }, txn),
        else => unreachable,
    };
}

/// `live.check` for the statement this thread works for.
pub fn check(change: Change) error{TransactionConflict}!void {
    live.check(statement_undo.txnId(), change) catch |err| return failed(err);
}

/// `check` for something a MERGE found by `labels` and `keys` (`edge`: a
/// relationship): not when another transaction created or deleted it, or
/// changed what it was found by.
pub fn checkFound(id: u64, edge: bool, labels: []const []const u8, keys: anytype) error{TransactionConflict}!void {
    if (live.openTxns() == 0) return;
    // Any property's change needs the whole of it.
    try check(if (edge) .{ .edge_property = .{ .id = id, .key = "" } } else .{ .node_property = .{ .id = id, .key = "" } });
    if (!edge) for (labels) |l| try check(.{ .node_label = .{ .id = id, .label = l } });
    for (keys) |p| try check(if (edge) .{ .edge_property = .{ .id = id, .key = p.key } } else .{ .node_property = .{ .id = id, .key = p.key } });
}

fn failed(err: anytype) @TypeOf(err) {
    @import("eval.zig").recordLimitError(err);
    return err;
}

/// Each relationship's end nodes.
const Ends = std.AutoHashMapUnmanaged(u64, [2]u64);

/// Startup recovery of a log an earlier version wrote, where a committed
/// change can follow a lost transaction's change of the same data: which of
/// `records` (oldest first) must not be undone. A lost node that a committed
/// relationship uses is kept, as its transaction left it, and so is a lost
/// relationship or node that a committed change needs. Empty for a log
/// written with claims. `ended(record)` answers whether its transaction
/// committed (true), rolled back (false), or was lost (null).
pub fn overwritten(a: std.mem.Allocator, store: *graph_store.GraphStore, records: anytype, ctx: anytype, comptime ended: anytype) !std.AutoHashMapUnmanaged(usize, void) {
    // The ends of a relationship deleted since are only in the log.
    var ends: Ends = .empty;
    for (records) |r| if (r.entry) |entry| if (entry == .DeleteEdge) {
        const e = entry.DeleteEdge;
        try ends.put(a, e.edge_id, .{ e.from_id, e.to_id });
    };
    for (records) |r| if (r.entry) |entry| if (entry == .CreateEdge) {
        const id = entry.CreateEdge.edge_id;
        if (ends.contains(id) or !(try store.edgeExistsForUndo(id))) continue;
        const edge = (try store.getEdgeHydratedChecked(id)) orelse continue;
        try ends.put(a, id, .{ edge.from_id, edge.to_id });
    };
    var out: std.AutoHashMapUnmanaged(usize, void) = .empty;
    var over: std.AutoHashMapUnmanaged(Key, void) = .empty;
    var i = records.len;
    while (i > 0) {
        i -= 1;
        const entry = records[i].entry orelse continue;
        const change: Change = .undoneBy(entry, &ends);
        const committed: bool = ended(ctx, records[i]) orelse {
            const claims = change.claims();
            for (claims.slice()) |key| if (over.contains(key)) try out.put(a, i, {});
            continue;
        };
        if (!committed) continue;
        const meets = change.meets();
        for (meets.slice()) |key| try over.put(a, key, {});
    }
    // The nodes and relationships to keep, and the relationships that go.
    var kept: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var kept_edges: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var lost_edges: std.AutoHashMapUnmanaged(u64, void) = .empty;
    for (records, 0..) |r, n| if (r.entry) |entry| {
        if (entry != .CreateEdge or ended(ctx, r) == true) continue;
        try (if (out.contains(n)) &kept_edges else &lost_edges).put(a, entry.CreateEdge.edge_id, {});
    };
    for (records, 0..) |r, n| if (r.entry) |entry| if (entry == .CreateNode and ended(ctx, r) == null) {
        const id = entry.CreateNode.node_id;
        if (!out.contains(n)) {
            if (!(try store.nodeExistsForUndo(id))) continue;
            const used = for ([_][]const u64{ try store.getOutgoingEdgeIdsChecked(id), try store.getIncomingEdgeIdsChecked(id) }) |ids| {
                if (for (ids) |e| {
                    if (!lost_edges.contains(e)) break true;
                } else false) break true;
            } else false;
            if (!used) continue;
            try out.put(a, n, {});
        }
        try kept.put(a, id, {});
    };
    for (records, 0..) |r, n| if (r.entry) |entry| switch (entry) {
        inline .SetNodeProperty, .RemoveNodeProperty, .AddNodeLabel, .RemoveNodeLabel => |e| if (ended(ctx, r) == null and kept.contains(e.node_id)) try out.put(a, n, {}),
        inline .SetEdgeProperty, .RemoveEdgeProperty => |e| if (ended(ctx, r) == null and kept_edges.contains(e.edge_id)) try out.put(a, n, {}),
        else => {},
    };
    return out;
}
