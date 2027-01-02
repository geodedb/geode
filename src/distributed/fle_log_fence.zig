// CANARY: REQ=REQ-AUDIT-GD2-FLE-LOG-FENCE; FEATURE="FieldLevelEncryption"; ASPECT=LabelsNotOlderThanLog; STATUS=TESTED; TEST=tests/test_audit_fle_cluster_log.zig; OWNER=security; UPDATED=2026-12-22
//! Audit GD-2: a leader seals the values it proposes by the labels its local
//! store holds, and a write is answered once committed, possibly before it is
//! applied. So a leader that evaluates a write to a protected field or label
//!   1. waits, with no graph lock held, until its store has applied its log
//!      (`statement_proposals.prepareFleWrite`): a snapshot holds the applies
//!      until it had every graph's lock;
//!   2. takes a `Basis` under its graph's lock: the end of its log, in its
//!      term, once every protected entry up to there is applied, and only
//!      then reads;
//!   3. proposes with a `Claim`: under `inner_mutex`, in one step with the
//!      append, the write is refused (`ClusterFleStateNotCurrent`, 40001) when
//!      the term is not the basis' or another such entry of the same node
//!      went into the log after the basis.
//! An entry appended in term T is preceded, in every log that ever holds it,
//! by exactly the entries this leader had: a later leader cannot commit it
//! after other ones. Every field is guarded by the Raft `inner_mutex`.

const std = @import("std");

/// The end of the log when a statement began to read, and the last entry up
/// to there that touched a protected field or that this leader does not know.
pub const Basis = struct { term: u64, index: u64, protected: u64 };

/// What an entry does to protected fields. `labels`: it adds or removes a
/// label that encrypts a field; `values`: it writes a key some type encrypts.
pub const Claim = struct {
    basis: ?Basis,
    ids: []const u64,
    labels: bool,
    values: bool,
};

const Entry = struct { index: u64, node_id: u64, labels: bool };

/// Entries remembered; above it, the older ones are only a `floor`.
const max_entries = 16 * 1024;

pub const Fence = struct {
    term: u64 = 0,
    /// The last protected entry, or the end of the log when the term began.
    last: u64 = 0,
    /// Nothing is known about the nodes of entries up to here.
    floor: u64 = 0,
    entries: std.ArrayListUnmanaged(Entry) = .empty,

    pub fn deinit(self: *Fence, allocator: std.mem.Allocator) void {
        self.entries.deinit(allocator);
    }

    /// `term` and `log_last`: the node's term and last log index now.
    pub fn begin(self: *Fence, term: u64, log_last: u64) Basis {
        self.enter(term, log_last);
        return .{ .term = term, .index = log_last, .protected = self.last };
    }

    pub fn check(self: *Fence, term: u64, log_last: u64, claim: Claim) error{ClusterFleStateNotCurrent}!void {
        self.enter(term, log_last);
        const basis = claim.basis orelse return error.ClusterFleStateNotCurrent;
        if (basis.term != term or self.floor > basis.index) return error.ClusterFleStateNotCurrent;
        var i = self.entries.items.len;
        while (i > 0) : (i -= 1) {
            const e = self.entries.items[i - 1];
            if (e.index <= basis.index) return;
            // Two writes of values under unchanged labels do not conflict.
            if (!claim.labels and !e.labels) continue;
            if (std.mem.indexOfScalar(u64, claim.ids, e.node_id) != null) return error.ClusterFleStateNotCurrent;
        }
    }

    /// The claim's entry went into the log at `index`.
    pub fn note(self: *Fence, allocator: std.mem.Allocator, claim: Claim, index: u64) void {
        if (self.entries.items.len + claim.ids.len > max_entries) self.forget();
        self.last = index;
        for (claim.ids) |id| self.entries.append(allocator, .{ .index = index, .node_id = id, .labels = claim.labels }) catch {
            self.forget();
            return;
        };
    }

    fn forget(self: *Fence) void {
        self.entries.clearRetainingCapacity();
        self.floor = self.last;
    }

    /// A new term: what other leaders put into the log is not known here.
    fn enter(self: *Fence, term: u64, log_last: u64) void {
        if (term == self.term) return;
        self.term = term;
        self.last = log_last;
        self.forget();
    }
};

test "a claim conflicts with a later entry of the same node, a new term and forgotten entries" {
    const a = std.testing.allocator;
    var f: Fence = .{};
    defer f.deinit(a);
    const b1 = f.begin(1, 10);
    try std.testing.expectEqual(@as(u64, 10), b1.index);
    const label: Claim = .{ .basis = b1, .ids = &.{7}, .labels = true, .values = false };
    try f.check(1, 10, label);
    f.note(a, label, 11);
    const stale: Claim = .{ .basis = b1, .ids = &.{7}, .labels = false, .values = true };
    try std.testing.expectError(error.ClusterFleStateNotCurrent, f.check(1, 11, stale));
    const other: Claim = .{ .basis = b1, .ids = &.{8}, .labels = false, .values = true };
    try f.check(1, 11, other);
    const b2 = f.begin(1, 12);
    try std.testing.expectEqual(@as(u64, 12), b2.index);
    try std.testing.expectEqual(@as(u64, 11), b2.protected);
    const v2: Claim = .{ .basis = b2, .ids = &.{7}, .labels = false, .values = true };
    try f.check(1, 12, v2);
    f.note(a, v2, 13);
    try f.check(1, 13, v2); // two values
    try std.testing.expectError(error.ClusterFleStateNotCurrent, f.check(1, 13, .{ .basis = b2, .ids = &.{7}, .labels = true, .values = false }));
    try std.testing.expectError(error.ClusterFleStateNotCurrent, f.check(2, 13, v2));
    try std.testing.expectError(error.ClusterFleStateNotCurrent, f.check(2, 13, .{ .basis = null, .ids = &.{}, .labels = true, .values = false }));
    const b3 = f.begin(2, 13);
    var ids: [max_entries]u64 = undefined;
    for (&ids, 0..) |*id, i| id.* = 100 + i;
    f.note(a, .{ .basis = b3, .ids = &ids, .labels = true, .values = false }, 14);
    f.note(a, .{ .basis = b3, .ids = &.{1}, .labels = true, .values = false }, 15);
    try std.testing.expectError(error.ClusterFleStateNotCurrent, f.check(2, 15, .{ .basis = b3, .ids = &.{2}, .labels = true, .values = false }));
}
