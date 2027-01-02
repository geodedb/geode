// CANARY: REQ=REQ-AUDIT-R6-WRITE-GATE; FEATURE="DistributedCluster"; ASPECT=EvaluatedOnAppliedStore; STATUS=TESTED; TEST=tests/test_audit_cluster_write_gate.zig; OWNER=distributed; UPDATED=2026-12-24
//! Audit 2026-12-22, round 6 (N1): the write lock of a program that changes a
//! graph, taken so that the program is evaluated on a store that lacks no
//! entry.
//!
//! A cluster leader evaluates a write (does MERGE's node exist, what is
//! `v + 1`) against its own store and proposes the result. That store lacks
//! what is committed and not applied yet: for a moment after every commit,
//! and for the length of a copy while a snapshot holds the applies. A write
//! evaluated then made a node twice, or lost an increment.
//!
//! `acquire` waits until, under the lock, the store has
//!   * an entry of this leader's own term (its no-op: with it, everything
//!     the leaders before it left), and
//!   * the last entry proposed for the graph (noted on it under this lock,
//!     also when its commit was not confirmed in time).
//! The apply is nearly always under way, so the lock is kept for a moment
//! and the writers stay in order. Otherwise, and always while a snapshot is
//! taken (it copies the graph under its read lock, and the applies wait for
//! it), the lock is given back for the wait. A proposal is accepted only in
//! the term the store was checked in (`RaftNode.proposeSerializedIn`).
//!
//! A request of several statements holds the lock across all of them, so a
//! later one waits under it (`beforeStatement`); a snapshot does not start
//! meanwhile (`RaftNode.holdSnapshots`).
//!
//! Lock order: nothing here takes a lock under the graph's but Raft's
//! `inner_mutex`, by `lockInnerForRequest`.

const std = @import("std");
const cluster_mod = @import("cluster.zig");
const raft_consensus = @import("raft_consensus.zig");
const graph_store = @import("../graph_store.zig");
const graph_storage_adapter = @import("../storage/graph_storage_adapter.zig");
const read_budget = @import("../read_budget.zig");
const txn_undo_log = @import("../txn_undo_log.zig");

/// How long a write waits for the applies before it is refused
/// (`error.ClusterApplyPending`), and a request's later statement for the
/// earlier one's. A client's own timeout is rarely longer. The wait for the
/// graph's lock is not counted: `deadline_mono_ns` limits it.
const gate_wait_ms = 30_000;
/// How long of it at a time under the graph's lock, which readers wait for.
const locked_wait_ms = 50;
/// How long an answer waits for the apply of its write: longer than a commit
/// may take; a snapshot of a large store can take longer still.
const answer_wait_ms = 10_000;

const Entry = struct { index: u64, term: u64 };

const Gate = struct {
    coord: *cluster_mod.ClusterCoordinator,
    /// The term the store was checked in. 0: this node did not lead, and
    /// proposes nothing.
    term: u64,
    graph: ?*graph_storage_adapter.ManagedGraph,
    holds_snapshots: bool,
};

/// What this thread's write lock was taken for; null: not by `acquire`.
threadlocal var t_gate: ?Gate = null;
/// The last entry this thread proposed under the lock it holds.
threadlocal var t_unapplied: ?struct { coord: *cluster_mod.ClusterCoordinator, entry: Entry } = null;
threadlocal var t_answer: Answer = .applied;

/// What the answer to a write says of its apply on this node.
pub const Answer = enum {
    /// Applied, or nothing was proposed.
    applied,
    /// Committed; not applied here in time. A success with a note.
    pending,
    /// Committed; the client cancelled the wait, or the server stops.
    interrupted,
};

pub const pending_flag = "ClusterApplyPending: the write is stored (committed by a quorum), but this node has not applied it yet; until it has, a read here can miss it. Do not write it again";

/// `graph_store.acquireProgramWriteLockCancelable` for a program of
/// `statements` statements. `mutation`: it may write the graph (false: it
/// only ends a transaction, which waits for nothing).
///
/// Also: `error.ClusterApplyPending`, `error.WriteQueryCancelled`; nothing of
/// the program is stored then. `error.EarlierStatementStored` for a lock not
/// taken in time in a transaction with stored statements.
pub fn acquire(lock_graph: []const u8, session_graph: []const u8, deadline_mono_ns: u64, mutation: bool, statements: usize) !graph_store.GraphLockHandle {
    forget();
    t_answer = .applied;
    const coord = cluster_mod.getGlobalClusterCoordinator() orelse
        return graph_store.acquireProgramWriteLockCancelable(lock_graph, session_graph, deadline_mono_ns);
    var left_ms: i64 = gate_wait_ms;
    while (true) {
        const handle = graph_store.acquireProgramWriteLockCancelable(lock_graph, session_graph, deadline_mono_ns) catch |err|
            return if (err == error.Deadline and txn_undo_log.threadTxnStored().stored > 0) error.EarlierStatementStored else err;
        if (!mutation) return handle;
        const graph = handle.managed_graph;
        switch (settle(coord, graph, statements > 1, &left_ms)) {
            .ready => |r| {
                t_gate = .{ .coord = coord, .term = r.term, .graph = graph, .holds_snapshots = r.holds_snapshots };
                graph_store.t_after_write_release = &afterRelease;
                return handle;
            },
            .wait_for => |want| {
                graph_store.releaseGraphLock(handle);
                const begin_ms = nowMs();
                while (!unlockedReady(coord, want)) {
                    if (interrupted(coord)) return error.WriteQueryCancelled;
                    if (nowMs() - begin_ms >= left_ms) return error.ClusterApplyPending;
                    sleepNs(2 * std.time.ns_per_ms);
                }
                left_ms -= nowMs() - begin_ms;
            },
            .cancelled => {
                graph_store.releaseGraphLock(handle);
                return error.WriteQueryCancelled;
            },
            .late => {
                graph_store.releaseGraphLock(handle);
                return error.ClusterApplyPending;
            },
        }
    }
}

const Settled = union(enum) {
    ready: struct { term: u64, holds_snapshots: bool },
    /// Wait without the lock: for this entry, and for a snapshot to end.
    wait_for: ?Entry,
    cancelled,
    late,
};

/// Under the graph's lock: is its store up to date, or in a moment? What it
/// waits is taken off `left_ms`.
fn settle(coord: *cluster_mod.ClusterCoordinator, graph: ?*graph_storage_adapter.ManagedGraph, several: bool, left_ms: *i64) Settled {
    const locked_ms = nowMs();
    defer left_ms.* -= nowMs() - locked_ms;
    while (true) {
        const at = coord.raft.leaderTerm() orelse return .{ .ready = .{ .term = 0, .holds_snapshots = false } };
        const last: ?Entry = if (graph) |g| lastProposed(g) else .{ .index = coord.raft.committedIndex(), .term = at };
        if (applied(coord, at, last)) {
            if (!several) return .{ .ready = .{ .term = at, .holds_snapshots = false } };
            if (coord.raft.holdSnapshots()) return .{ .ready = .{ .term = at, .holds_snapshots = true } };
            return .{ .wait_for = last };
        }
        if (interrupted(coord)) return .cancelled;
        const now = nowMs();
        if (now - locked_ms >= left_ms.*) return .late;
        if (coord.raft.snapshotInProgress() or now - locked_ms >= locked_wait_ms or
            graph_storage_adapter.threadMustYieldToReplicatedApply()) return .{ .wait_for = last };
        sleepNs(100 * std.time.ns_per_us);
    }
}

/// The store has an entry of the term `at` this node leads in, and `last`.
/// One of an earlier term lies before that entry, or is not in the log.
fn applied(coord: *cluster_mod.ClusterCoordinator, at: u64, last: ?Entry) bool {
    if (coord.raft.appliedTerm() < at) return false;
    const e = last orelse return true;
    return e.term != at or coord.raft.appliedIndex() >= e.index;
}

fn unlockedReady(coord: *cluster_mod.ClusterCoordinator, last: ?Entry) bool {
    const at = coord.raft.leaderTerm() orelse return true;
    return applied(coord, at, last) and !coord.raft.snapshotsWanted();
}

fn lastProposed(g: *graph_storage_adapter.ManagedGraph) ?Entry {
    const index = g.raft_proposed_index.load(.acquire);
    return if (index == 0) null else .{ .index = index, .term = g.raft_proposed_term.load(.acquire) };
}

/// The term this thread's proposals must be made in; null: any
/// (`statement_proposals` outside a transport's request).
pub fn proposeTerm() ?u64 {
    return if (t_gate) |g| g.term else null;
}

/// This thread's entry is in the log. Before the wait for its commit: one
/// not confirmed in time may still commit.
pub fn noteProposed(proposal: raft_consensus.Proposal) void {
    const g = t_gate orelse return;
    const mg = g.graph orelse return;
    mg.raft_proposed_term.store(proposal.term, .release);
    mg.raft_proposed_index.store(proposal.index, .release);
}

/// This thread's entry is committed: its answer waits for the apply.
pub fn noteCommitted(coord: *cluster_mod.ClusterCoordinator, proposal: raft_consensus.Proposal) void {
    t_unapplied = .{ .coord = coord, .entry = .{ .index = proposal.index, .term = proposal.term } };
    graph_store.t_after_write_release = &afterRelease;
}

/// Before a later statement of a request: it reads what the earlier ones
/// wrote. `error.EarlierStatementStored`: it did not run, and they stay.
pub fn beforeStatement() error{EarlierStatementStored}!void {
    const last = t_unapplied orelse return;
    // Only under a lock taken by `acquire` for several statements is no
    // snapshot waiting for this thread.
    if (t_gate == null or !t_gate.?.holds_snapshots) return;
    const begin_ms = nowMs();
    while (last.coord.raft.appliedIndex() < last.entry.index) {
        if (interrupted(last.coord) or last.coord.raft.persistStalled() or nowMs() - begin_ms >= gate_wait_ms or
            graph_storage_adapter.threadMustYieldToReplicatedApply()) return error.EarlierStatementStored;
        sleepNs(100 * std.time.ns_per_us);
    }
}

fn forget() void {
    if (t_gate) |g| if (g.holds_snapshots) g.coord.raft.releaseSnapshots();
    t_gate = null;
    t_unapplied = null;
}

// CANARY: REQ=REQ-AUDIT-R5-READ-OWN-WRITE; FEATURE="DistributedCluster"; ASPECT=AnswerAfterApply; STATUS=TESTED; TEST=tests/test_audit_cluster_read_own_write.zig; OWNER=distributed; UPDATED=2026-12-24
/// The graph's lock is released: a write is answered after its apply on this
/// node, so that every later read here sees it. Not under the lock: a
/// snapshot holds the applies back while it waits for that lock.
fn afterRelease() void {
    const last = t_unapplied;
    forget();
    const u = last orelse return;
    if (cluster_mod.getGlobalClusterCoordinator() != u.coord) return;
    t_answer = u.coord.waitForOwnApply(u.entry.index, answer_wait_ms, &interrupted);
}

/// What the answer to this thread's write must say. Once.
pub fn takeAnswer() Answer {
    defer t_answer = .applied;
    return t_answer;
}

/// The client gave the statement up (CANCEL, a closed connection), or the
/// server stops.
fn interrupted(coord: *cluster_mod.ClusterCoordinator) bool {
    if (coord.shutdown.load(.acquire)) return true;
    for ([_]?*const std.atomic.Value(bool){ read_budget.streamCancelSource(), read_budget.watchdogCancelSource() }) |source| {
        if (source) |flag| if (flag.load(.acquire)) return true;
    }
    return false;
}

fn nowMs() i64 {
    const io = std.Io.Threaded.global_single_threaded.io();
    return @intCast(@divTrunc(std.Io.Clock.now(.awake, io).nanoseconds, std.time.ns_per_ms));
}

fn sleepNs(ns: u64) void {
    std.Io.Threaded.global_single_threaded.io().sleep(.fromNanoseconds(ns), .awake) catch {};
}
