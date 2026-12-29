//! GAP-0959: what a read statement holds while its whole result is built, for
//! the QUIC and the gRPC handler.
//!
//! A result shows one version of the data because nothing writes to the
//! graphs it reads until it is complete:
//!   - an executor statement changes a graph under its `rwlock` EXCLUSIVE,
//!     and the read holds it SHARED;
//!   - the bulk paths hold it SHARED too, one node at a time, and stay out of
//!     the graph's `read_gate`;
//!   - a Raft apply takes neither: the read is built between two applies
//!     (`ManagedGraph.replicated_apply_seq` even and unchanged), again if one
//!     ran meanwhile, and at last with `replicated_apply_mutex` held.
//! The handler lets go of all of it before it sends anything.
//!
//! A node scan served by `node_scan_stream` has a snapshot of its own instead.
//!
//! Lock order: store lock (shared), then graph by graph in name order the
//! gate and the graph lock, then `replicated_apply_mutex`. The store lock goes
//! once the graphs are locked (`graph_store.letStoreLockGo`).
//!
//! Every wait and the read itself end with an error when the client is gone or
//! its statement is cancelled, after GEODE_SCAN_QUERY_TIMEOUT_MS
//! (`read_budget.read_timeout_ns`), and when a restore replaces the graphs.

const std = @import("std");
const builtin = @import("builtin");
const ast = @import("../gql/ast.zig");
const execution = @import("../execution.zig");
const query_execution = @import("../execution/query_execution.zig");
const planned_read_runtime = @import("../execution/planned_read_runtime.zig");
const Value = @import("../value_types.zig").Value;
const graph_store = @import("../graph_store.zig");
const graph_storage_adapter = @import("../storage/graph_storage_adapter.zig");
const read_budget = @import("../read_budget.zig");
const session_graph = @import("../execution/session_graph.zig");

/// How long a read may keep Raft applies waiting. They wait under the Raft
/// mutex, which heartbeats need too, and a follower that hears nothing calls
/// an election after 1 s at the earliest (100 ticks of 10 ms). The read ends
/// itself then at its next poll, and an apply does not wait for that: it takes
/// the lock over (`lockForReplicatedApply`). One read at a time holds them,
/// and the applies then have twice as long as it did before the next one, so
/// holds never add up.
const apply_hold_ns: u64 = 400 * std.time.ns_per_ms;
var g_apply_hold: std.Io.Mutex = .init;
var g_next_apply_hold_ns: std.atomic.Value(u64) = .init(0);
const optimistic_tries = 2;

/// Test builds only: called when a read has let go of its locks, on its thread.
pub var test_on_release: ?*const fn () void = null;

/// Debug builds only (GEODE_TEST_READ_STALL_MS): how long a read of the graph
/// `stalled` keeps its locks without looking whether it was cancelled.
pub const stall_hook_available = builtin.mode == .Debug;
pub var test_stall_ms: u64 = 0;

pub const Source = enum {
    /// The executor reads a copy of the graphs, taken under the locks; what
    /// it reads straight from the engine is of the same version.
    copy,
    /// The executor reads the store itself.
    live,
};

const Hold = struct { acq: graph_storage_adapter.ReadLockAcquisition, seq: u64 = 0 };

pub const ReadHold = struct {
    allocator: std.mem.Allocator,
    graphs: []const []const u8,
    source: Source,
    /// A failure to copy fails the statement, rather than having it read the
    /// store itself.
    copy_or_fail: bool,
    tag: graph_store.LockSiteTag,
    holds: std.ArrayList(Hold) = .empty,
    locked: bool = false,
    session: ?graph_store.QueryReadSession = null,
    pushed: bool = false,
    prev_store: ?*graph_store.GraphStore = null,
    /// When the read has to be over; 0: never.
    until_ns: u64 = 0,
    limited: bool = false,
    applies_held_since: u64 = 0, // CLOCK_MONOTONIC

    // CANARY: REQ=REQ-GAP-0959-READ-REGIME; FEATURE="StatementIsolation"; ASPECT=OneVersionPerResult; STATUS=TESTED; TEST=tests/test_audit_read_versions.zig; OWNER=transport; UPDATED=2026-12-22
    /// Hold `graph` for a read of it. In place, since the thread's active
    /// store points into it; on an error there is nothing to `deinit`.
    pub fn begin(self: *ReadHold, allocator: std.mem.Allocator, graph: []const u8, source: Source, tag: graph_store.LockSiteTag) !void {
        const graphs = try allocator.dupe([]const u8, &.{graph});
        self.* = .{ .allocator = allocator, .graphs = graphs, .source = source, .copy_or_fail = false, .tag = tag };
        try self.start();
    }

    /// Hold every graph of `graphs` (sorted by name, no repeats) for a read
    /// of several, `context`'s access to each checked before any is touched
    /// (SONNY-3312, SONNY-3350).
    pub fn beginSeveral(self: *ReadHold, allocator: std.mem.Allocator, graphs: []const []const u8, context: *const execution.ExecutionContext) !void {
        for (graphs) |g| try session_graph.authorizeSnapshotRead(context.*, g);
        const store = graph_store.getPrimaryGlobalStore(allocator);
        for (graphs) |g| try store.requireGraphHydrated(g);
        self.* = .{ .allocator = allocator, .graphs = try allocator.dupe([]const u8, graphs), .source = .copy, .copy_or_fail = true, .tag = .snapshot };
        try self.start();
    }

    fn start(self: *ReadHold) !void {
        errdefer self.deinit();
        const now = read_budget.monoNs();
        const timeout_ns = read_budget.read_timeout_ns.load(.monotonic);
        self.until_ns = if (timeout_ns == 0) 0 else now +| timeout_ns;
        self.limited = true;
        read_budget.setReadUntil(self.until_ns);
        self.hold(now) catch |err| return self.reason(err);
    }

    fn hold(self: *ReadHold, since: u64) !void {
        // Hydration takes no graph lock and may be long: before ours. A graph
        // that cannot be hydrated is refused by the executor.
        const store = graph_store.getPrimaryGlobalStore(self.allocator);
        for (self.graphs) |g| store.ensureGraphHydrated(g);
        try self.lock(since);
        try self.waitForApplies();
        try self.openSource();
    }

    /// Why a read that `read_budget` ended with `err` ended.
    fn reason(self: *const ReadHold, err: anyerror) anyerror {
        if (err != error.ReadQueryCancelled or read_budget.requestCancelFlags().requestTripped()) return err;
        if (self.until_ns != 0 and read_budget.monoNs() >= self.until_ns) return error.ReadQueryTimeout;
        // A restore, or Raft applies that could be kept waiting no longer.
        return error.ReadSnapshotLost;
    }

    fn lock(self: *ReadHold, since: u64) !void {
        try self.holds.ensureTotalCapacity(self.allocator, self.graphs.len);
        try graph_store.acquireStoreLockCancelable(read_budget.requestCancelFlags());
        self.locked = true;
        read_budget.setReadInterrupt(&graph_store.g_store_replacing);
        const cancel = read_budget.requestCancelFlags();
        const adapter = graph_store.getGlobalAdapter() orelse return;
        for (self.graphs) |g| {
            const acq = adapter.beginMaterializedRead(g, cancel, since) catch |err| switch (err) {
                // Nothing to lock; the executor reports the graph.
                error.GraphNotFound => continue,
                else => return err,
            };
            self.holds.appendAssumeCapacity(.{ .acq = acq });
            if (comptime stall_hook_available) {
                if (test_stall_ms > 0 and std.mem.eql(u8, g, "stalled"))
                    // error-policy: A — a test hook of Debug builds.
                    std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(@intCast(test_stall_ms)), .awake) catch {};
            }
        }
        if (self.holds.items.len == self.graphs.len) graph_store.letStoreLockGo();
    }

    /// Let writers go on. The copy, if any, stays until `deinit`.
    pub fn releaseLocks(self: *ReadHold) void {
        if (self.limited) {
            read_budget.setReadUntil(0);
            read_budget.setReadInterrupt(null);
            self.limited = false;
        }
        if (!self.locked) return;
        self.locked = false;
        if (graph_store.getGlobalAdapter()) |adapter| {
            while (self.holds.pop()) |h| adapter.endMaterializedRead(h.acq, self.tag);
        }
        graph_store.releaseStoreLock();
        if (comptime builtin.is_test) {
            if (test_on_release) |hook| hook();
        }
    }

    pub fn deinit(self: *ReadHold) void {
        self.closeSource();
        self.releaseLocks();
        self.holds.deinit(self.allocator);
        self.allocator.free(self.graphs);
    }

    fn openSource(self: *ReadHold) !void {
        const store = graph_store.getPrimaryGlobalStore(self.allocator);
        if (self.source == .copy) {
            self.session = graph_store.QueryReadSession.initScoped(self.allocator, store, self.graphs) catch |err| blk: {
                if (self.copy_or_fail or err == error.ReadQueryCancelled) return err;
                break :blk null;
            };
            if (self.session == null and self.copy_or_fail) return error.SnapshotUnavailable;
        }
        const active = if (self.session) |*s| s.store() else store;
        self.prev_store = graph_store.pushActiveQueryReadStore(active);
        self.pushed = true;
    }

    fn closeSource(self: *ReadHold) void {
        if (self.pushed) graph_store.popActiveQueryReadStore(self.prev_store);
        self.pushed = false;
        if (self.session) |*s| s.deinit();
        self.session = null;
    }

    /// Wait until no Raft apply writes to the graphs, and note where each is.
    fn waitForApplies(self: *ReadHold) !void {
        const cancel = read_budget.requestCancelFlags();
        for (self.holds.items) |*h| {
            while (true) {
                h.seq = h.acq.mg.replicated_apply_seq.load(.seq_cst);
                if (h.seq & 1 == 0) break;
                if (cancel.tripped()) return error.ReadQueryCancelled;
                // error-policy: A — the loop looks again, only sooner.
                std.Io.Threaded.global_single_threaded.io().sleep(.fromMicroseconds(50), .awake) catch {};
            }
        }
    }

    fn unchanged(self: *const ReadHold) bool {
        for (self.holds.items) |h| {
            if (h.acq.mg.replicated_apply_seq.load(.seq_cst) != h.seq) return false;
        }
        return true;
    }

    /// `job.run()` with its result of one version. `job` is run again, on a
    /// new copy, when a Raft apply wrote to a graph meanwhile and
    /// `repeatable`; `job.discard(result)` drops a result not returned.
    pub fn run(self: *ReadHold, job: anytype, repeatable: bool) !@TypeOf(job).Result {
        return self.runTries(job, repeatable) catch |err| self.reason(err);
    }

    fn runTries(self: *ReadHold, job: anytype, repeatable: bool) !@TypeOf(job).Result {
        var tries: usize = 0;
        while (true) {
            if (tries > 0) {
                self.closeSource();
                try self.waitForApplies();
            }
            const last = tries == optimistic_tries;
            if (last) try self.holdApplies();
            defer if (last) self.letApplies();
            if (tries > 0) try self.openSource();
            const result = job.run() catch |err| {
                if (err == error.ReadQueryCancelled) return err;
                // What a half-written graph made it fail with is no answer.
                if (self.unchanged() or !repeatable) return err;
                if (last) return error.ReadSnapshotLost;
                tries += 1;
                continue;
            };
            if (self.unchanged()) return result;
            job.discard(result);
            if (!repeatable or last) return error.ReadSnapshotLost;
            tries += 1;
        }
    }

    fn holdApplies(self: *ReadHold) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        try waitLock(&g_apply_hold, &g_next_apply_hold_ns);
        errdefer g_apply_hold.unlock(io);
        errdefer read_budget.setReadUntil(self.until_ns);
        self.applies_held_since = read_budget.monoNs();
        for (self.holds.items, 0..) |*h, i| {
            waitLock(&h.acq.mg.replicated_apply_mutex, null) catch |err| {
                for (self.holds.items[0..i]) |held| letApply(held.acq.mg);
                return err;
            };
            h.seq = h.acq.mg.replicated_apply_seq.load(.seq_cst);
            // From the first on, waiting for the others included.
            if (i == 0) self.applies_held_since = read_budget.monoNs();
            const until = self.applies_held_since + apply_hold_ns;
            h.acq.mg.apply_read_hold_until.store(until, .seq_cst);
            if (i == 0) read_budget.setReadUntil(if (self.until_ns == 0) until else @min(until, self.until_ns));
        }
    }

    /// The mutex `holdApplies` took, unless an apply took it over.
    fn letApply(mg: *graph_storage_adapter.ManagedGraph) void {
        if (mg.apply_read_hold_until.swap(0, .seq_cst) == 0) return;
        mg.replicated_apply_mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    }

    fn letApplies(self: *ReadHold) void {
        read_budget.setReadUntil(self.until_ns);
        const io = std.Io.Threaded.global_single_threaded.io();
        for (self.holds.items) |h| letApply(h.acq.mg);
        const now = read_budget.monoNs();
        const held: u64 = @min(now -| self.applies_held_since, apply_hold_ns);
        g_next_apply_hold_ns.store(now + 2 * held, .release);
        g_apply_hold.unlock(io);
    }

    /// `mutex`, not before `not_before`, unless the read ends first.
    fn waitLock(mutex: *std.Io.Mutex, not_before: ?*const std.atomic.Value(u64)) !void {
        const cancel = read_budget.requestCancelFlags();
        while (true) {
            if (mutex.tryLock()) {
                const from = if (not_before) |t| t.load(.acquire) else 0;
                if (read_budget.monoNs() >= from) return;
                mutex.unlock(std.Io.Threaded.global_single_threaded.io());
            }
            if (cancel.tripped()) return error.ReadQueryCancelled;
            // error-policy: A — the loop looks again, only sooner.
            std.Io.Threaded.global_single_threaded.io().sleep(.fromMicroseconds(50), .awake) catch {};
        }
    }
};

// CANARY: REQ=REQ-RD-5-READ-CHECKPOINT; FEATURE="StatementIsolation"; ASPECT=ResultOutlivesLocks; STATUS=TESTED; TEST=tests/test_audit_read_checkpoint.zig; OWNER=transport; UPDATED=2026-12-22
/// RD-5: a result read from the store itself points into nodes, edges and
/// strings that a checkpoint may free as soon as the graph is let go of, and
/// it is filtered and sent after that. It gets copies of them here, whatever
/// it was read from: which store the calling thread reads does not say where
/// every row came from (an arm of a UNION runs on a thread of its own).
///
/// The copy of a read's result counts against the read's budget on top of the
/// result, and ends when the read does. That of a write must not fail for
/// either: the write is done.
fn ownResult(allocator: std.mem.Allocator, result: *execution.ExecutionResult, reads: bool) !void {
    if (!reads) return execution.ownResult(allocator, result);
    var scope = read_budget.Scope.init();
    scope.live_bytes = read_budget.endedBytes();
    read_budget.beginScope(&scope);
    defer read_budget.endScope(&scope);
    var metered = read_budget.MeteredAllocator{ .inner = allocator };
    defer query_execution.repointResultAllocators(result, allocator);
    execution.ownResult(metered.allocator(), result) catch |err| {
        return if (err == error.OutOfMemory and scope.exceeded) error.ReadQueryBudgetExceeded else err;
    };
    if (scope.exceeded) return error.ReadQueryBudgetExceeded;
}

/// A program run by the executor.
pub const ProgramJob = struct {
    pub const Result = execution.ExecutionResult;

    allocator: std.mem.Allocator,
    program: *const ast.Program,
    context: execution.ExecutionContext,
    /// Under a `ReadHold`: the statement only reads.
    reads: bool,

    pub fn run(self: ProgramJob) anyerror!Result {
        read_budget.resetEnded();
        var result = try execution.executeProgramWithContext(self.allocator, self.program, self.context);
        errdefer result.deinit(self.allocator);
        try ownResult(self.allocator, &result, self.reads);
        return result;
    }

    pub fn discard(self: ProgramJob, result: Result) void {
        var r = result;
        r.deinit(self.allocator);
    }
};

// CANARY: REQ=REQ-GAP-0959-READ-REGIME; FEATURE="StatementIsolation"; ASPECT=ProfiledRead; STATUS=TESTED; TEST=tests/test_audit_read_versions.zig; OWNER=transport; UPDATED=2026-12-22
/// The query a PROFILE wraps, by the planned runtime; null when it does not
/// serve the query.
pub const ProfileJob = struct {
    pub const Result = ?planned_read_runtime.ProfiledExecution;

    allocator: std.mem.Allocator,
    /// Planned in place, so each run starts from `source`.
    query: *ast.Query,
    source: ast.Query,
    context: execution.ExecutionContext,
    param_names: []const []const u8,
    param_values: []const Value,
    /// Under a `ReadHold`: the statement only reads.
    reads: bool,

    pub fn run(self: ProfileJob) anyerror!Result {
        self.query.* = self.source;
        read_budget.resetEnded();
        var profiled = try planned_read_runtime.executeProfiledIfSupported(self.allocator, self.query, self.context, self.param_names, self.param_values, true) orelse return null;
        errdefer self.discard(profiled);
        try ownResult(self.allocator, &profiled.result, self.reads);
        return profiled;
    }

    pub fn discard(self: ProfileJob, result: Result) void {
        var r = result orelse return;
        r.result.deinit(self.allocator);
        r.deinitMetadata(self.allocator);
    }
};

/// The statement a PROFILE wraps, by the executor.
pub const StatementJob = struct {
    pub const Result = execution.ExecutionResult;

    allocator: std.mem.Allocator,
    statement: *const ast.Statement,
    context: execution.ExecutionContext,
    /// Under a `ReadHold`: the statement only reads.
    reads: bool,

    pub fn run(self: StatementJob) anyerror!Result {
        read_budget.resetEnded();
        var result = try execution.executeStatementWithContext(self.allocator, self.statement.*, self.context);
        errdefer result.deinit(self.allocator);
        try ownResult(self.allocator, &result, self.reads);
        return result;
    }

    pub fn discard(self: StatementJob, result: Result) void {
        var r = result;
        r.deinit(self.allocator);
    }
};

/// The label count's fast path.
pub const LabelCountJob = struct {
    pub const Result = usize;

    allocator: std.mem.Allocator,
    graph: []const u8,
    label: []const u8,

    pub fn run(self: LabelCountJob) anyerror!Result {
        return graph_store.getGlobalStore(self.allocator).countNodesByLabel(self.graph, self.label, null);
    }

    pub fn discard(_: LabelCountJob, _: Result) void {}
};
