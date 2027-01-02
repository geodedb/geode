//! GAP-ENT-0044/0045 (T5): working-set budget + cancellation for the READ
//! executor — the exact GAP-ENT-0040 write-budget discipline applied to the
//! read/aggregate/scan materialization path.
//!
//! Incident (2026-07-05): two abandoned `GROUP BY source count(*)` reads
//! (client timed out and disconnected) kept running server-side for ~50 min,
//! materializing one full node row per node with NO memory bound and NO
//! cancellation signal. RSS grew 27G -> 93.6G and the kernel OOM killer took
//! the whole server (and the operator's session). Two independent guards fix
//! the two failure modes:
//!
//!   BUDGET — a thread-local `Scope` is installed by the query executor around
//!   the READ dispatch of any MATCH-carrying non-write query. Every allocation
//!   routed through the scope's `MeteredAllocator` (planned-read row
//!   materialization, legacy binding arrays, aggregation scratch) is charged
//!   net-live; once live > `GEODE_READ_EXECUTOR_BUDGET_MB` (default 8192 MB,
//!   0 disables) the scope trips: poll sites abort with
//!   `error.ReadQueryBudgetExceeded` (mapped to SQLSTATE 53200) and the
//!   metered allocator REFUSES further memory as a hard backstop. The OOM
//!   killer is never the arbiter.
//!
//!   CANCEL — the transport layer publishes a per-stream atomic cancel flag
//!   (`setStreamCancelSource`) before dispatching a query on the handler
//!   thread; `Scope.init` captures it. Client stream close / connection
//!   teardown / the proto-reader stall watchdog set the flag; the executor's
//!   scan+aggregate loops poll `check()` at row/batch boundaries and abort
//!   with `error.ReadQueryCancelled` (mapped to SQLSTATE 57014) within one
//!   batch — a disconnected client can no longer pin CPU/RSS for minutes.
//!
//! Poll sites are the same candidate/slot loops that poll the write budget:
//! a thread-local load + two atomic loads per row at most, no-ops without an
//! installed scope (write paths, DDL, tests that don't install one).
//!
//! Configuration: `GEODE_READ_EXECUTOR_BUDGET_MB` (default 8192). `0` disables
//! the budget (cancel still works). Parsed once, cached; tests override via
//! `setBudgetBytesForTest`.

const std = @import("std");
const builtin = @import("builtin");

/// What a walk's partial paths are allocated from: freeing one returns the
/// memory, so the budget's credit for it is true. The statement's scratch
/// arena keeps what is freed into it.
pub const walk_heap: std.mem.Allocator = if (builtin.is_test) std.testing.allocator else std.heap.smp_allocator;

pub const env_var_name = "GEODE_READ_EXECUTOR_BUDGET_MB";
pub const default_budget_mb: u64 = 8192;

/// Sentinel for "no budget" (env set to 0): never trips.
pub const unlimited: u64 = std.math.maxInt(u64);

pub const CheckError = error{ ReadQueryBudgetExceeded, ReadQueryCancelled };

var g_env_parsed = std.atomic.Value(bool).init(false);
var g_env_bytes = std.atomic.Value(u64).init(0);
/// Test override; 0 = unset. Takes precedence over the env value.
var g_test_override_bytes = std.atomic.Value(u64).init(0);

threadlocal var t_active: ?*Scope = null;
/// Transport-installed per-stream cancel flag for the CURRENT handler thread.
/// Wired to `QuicStream.shutdown_requested` (→ `Connection.shutdown_requested`),
/// which the transport sets the instant the client connection is closed /
/// reset / idle-reaped — the same source the node-scan streaming cancel uses.
/// Captured by `Scope.init` so nested scopes (chained queries) all observe the
/// same stream's flag. Null on threads with no transport (tests, CLI).
threadlocal var t_stream_cancel: ?*const std.atomic.Value(bool) = null;
/// Watchdog-installed per-reader cancel flag (GAP-ENT-0045): the proto-reader
/// stall watchdog sets THIS flag (via the reader registry's requestCancel)
/// when it detects a wedged handler, aborting the executor instead of only
/// logging. Separate from the connection flag so a targeted watchdog abort
/// never tears down healthy sibling streams.
threadlocal var t_watchdog_cancel: ?*const std.atomic.Value(bool) = null;

/// The statement a QUIC stream is serving. A client CANCEL moves `running` to
/// `cancelled` and nothing else, so it cannot reach a later statement.
pub const StatementState = enum(u8) { idle, running, cancelled };
pub const StatementCancel = std.atomic.Value(StatementState);
threadlocal var t_statement_cancel: ?*const StatementCancel = null;

/// Resolve the configured budget in BYTES. Env parsed once and cached.
pub fn budgetBytes() u64 {
    const override = g_test_override_bytes.load(.acquire);
    if (override != 0) return override;
    if (g_env_parsed.load(.acquire)) return g_env_bytes.load(.acquire);
    const bytes: u64 = blk: {
        const ptr = std.c.getenv(env_var_name) orelse
            break :blk default_budget_mb * 1024 * 1024;
        const raw = std.mem.span(ptr);
        const mb = std.fmt.parseInt(u64, raw, 10) catch
            break :blk default_budget_mb * 1024 * 1024;
        if (mb == 0) break :blk unlimited; // 0 = disabled
        break :blk std.math.mul(u64, mb, 1024 * 1024) catch unlimited;
    };
    g_env_bytes.store(bytes, .release);
    g_env_parsed.store(true, .release);
    return bytes;
}

/// Test hook: force a budget (bytes). Pass 0 to clear the override.
pub fn setBudgetBytesForTest(bytes: u64) void {
    g_test_override_bytes.store(bytes, .release);
}

/// Install the CURRENT thread's stream cancel flag (transport handler entry).
/// Pass null to clear on handler exit. The pointee must outlive every query
/// dispatched while installed.
pub fn setStreamCancelSource(flag: ?*const std.atomic.Value(bool)) void {
    t_stream_cancel = flag;
}

pub fn streamCancelSource() ?*const std.atomic.Value(bool) {
    return t_stream_cancel;
}

/// Install the CURRENT thread's client CANCEL source (null to clear).
pub fn setStatementCancelSource(state: ?*const StatementCancel) void {
    t_statement_cancel = state;
}

pub fn statementCancelSource() ?*const StatementCancel {
    return t_statement_cancel;
}

/// SONNY-1841: expose the CURRENT thread's watchdog cancel flag (the per-reader
/// `cancel_requested` the stall watchdog sets) so the WRITE-path
/// budget scope can capture the SAME cancel sources the read scope does — a
/// write-carrying mutation must observe cancellation and release the per-graph
/// write lock, not run to its deadline. Null on threads with no transport.
pub fn watchdogCancelSource() ?*const std.atomic.Value(bool) {
    return t_watchdog_cancel;
}

/// Install the CURRENT thread's watchdog cancel flag (the per-reader
/// `cancel_requested` set by the stall watchdog via the reader registry).
pub fn setWatchdogCancelSource(flag: ?*const std.atomic.Value(bool)) void {
    t_watchdog_cancel = flag;
}

/// This thread's cancel sources, for a thread that runs part of its
/// statement to install (`installCancelSources`).
pub fn cancelSources() CancelFlags {
    return .{ .cancel = t_stream_cancel, .watchdog = t_watchdog_cancel, .statement = t_statement_cancel };
}

pub fn installCancelSources(sources: CancelFlags) void {
    t_stream_cancel = sources.cancel;
    t_watchdog_cancel = sources.watchdog;
    t_statement_cancel = sources.statement;
}

/// One active read-query budget/cancel window. Owned by the installing frame
/// (stack), accessed only from the installing thread — no internal locking
/// (the cancel flag itself is atomic and set cross-thread).
pub const Scope = struct {
    budget_bytes: u64,
    live_bytes: u64 = 0,
    peak_bytes: u64 = 0,
    exceeded: bool = false,
    /// Per-stream (connection close) cancel flag captured at install time.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Per-reader (watchdog abort) cancel flag captured at install time.
    watchdog_cancel: ?*const std.atomic.Value(bool) = null,
    /// Client CANCEL of this statement, captured at install time.
    statement_cancel: ?*const StatementCancel = null,
    prev: ?*Scope = null,
    wrapper: ?*MeteredAllocator = null,

    pub fn init() Scope {
        return .{
            .budget_bytes = budgetBytes(),
            .cancel = t_stream_cancel,
            .watchdog_cancel = t_watchdog_cancel,
            .statement_cancel = t_statement_cancel,
        };
    }
};

/// Install `s` as the current thread's active scope (LIFO; a nested
/// read query, a chain's or a subquery's, counts against the same budget).
pub fn beginScope(s: *Scope) void {
    s.prev = t_active;
    // CANARY: REQ=REQ-AUDIT-ONE-STATEMENT-BUDGET; FEATURE="ReadExecutorBudget"; ASPECT=NestedScopeSharesBudget; STATUS=TESTED; TEST=tests/test_audit_unwind_removed.zig; OWNER=execution; UPDATED=2026-12-23
    // A query run inside a statement (one per incoming row, a subquery) goes
    // on from what the statement holds: with a count of its own, no number of
    // rows reached the budget.
    if (s.prev) |outer| s.live_bytes +|= outer.live_bytes;
    t_active = s;
}

pub fn endScope(s: *Scope) void {
    t_active = s.prev;
    const outer = s.prev orelse return;
    outer.live_bytes = s.live_bytes -| (if (s.wrapper) |w| w.live_bytes else 0);
    outer.peak_bytes = @max(outer.peak_bytes, s.peak_bytes);
    if (s.exceeded) outer.exceeded = true;
}

/// The allocator a scope's query runs on: `inner` itself when the enclosing
/// scope's `MeteredAllocator` is behind it already (it was charged twice),
/// else `wrapper` over it. What is still held through `wrapper` when the scope
/// ends is freed through `inner`, so it is not left charged.
pub fn meter(s: *Scope, wrapper: *MeteredAllocator, inner: std.mem.Allocator) std.mem.Allocator {
    if (s.prev != null and inner.vtable == &MeteredAllocator.vtable) return inner;
    wrapper.* = .{ .inner = inner };
    if (s.prev != null) s.wrapper = wrapper;
    return wrapper.allocator();
}

/// Install `s` around a statement that writes nothing, unless it runs inside a
/// write or has neither a budget nor a cancel source. True when installed (the
/// caller then `endScope`s it).
pub fn beginStatementScope(s: *Scope) bool {
    if (inWriteWindow()) return false;
    if (s.budget_bytes == unlimited and s.cancel == null and s.watchdog_cancel == null and s.statement_cancel == null) return false;
    beginScope(s);
    return true;
}

pub fn activeScope() ?*Scope {
    return t_active;
}

/// SONNY-6747: depth of the write statements running on this thread.
threadlocal var t_write_depth: u32 = 0;

/// SONNY-6747: a write statement's exemption from the read budget. The read
/// scope is gated per QUERY (`!write_carrying`), but a write statement can run
/// a write-free query of its own: a DELETE statement resolves its targets with a
/// synthesized `MATCH ... RETURN n` through the read entry point, which then saw
/// a read, installed the read scope, and aborted the DELETE with 53200 (deleting
/// nothing). While a window is open no read scope is installed (`inWriteWindow`)
/// and any enclosing one is hidden, so `charge` / `check` never reach it: a write
/// runs under the write budget only.
pub const WriteWindow = struct { prev_active: ?*Scope };

pub fn beginWriteWindow() WriteWindow {
    const w: WriteWindow = .{ .prev_active = t_active };
    t_active = null;
    t_write_depth += 1;
    return w;
}

pub fn endWriteWindow(w: WriteWindow) void {
    t_write_depth -= 1;
    t_active = w.prev_active;
}

pub fn inWriteWindow() bool {
    return t_write_depth != 0;
}

/// Charge `n` live bytes to the active scope (no-op without one).
pub fn charge(n: u64) void {
    const s = t_active orelse return;
    s.live_bytes +|= n;
    if (s.live_bytes > s.peak_bytes) s.peak_bytes = s.live_bytes;
    if (s.live_bytes > s.budget_bytes) s.exceeded = true;
}

/// Credit `n` bytes back (freed) to the active scope (no-op without one).
/// Once `exceeded` trips it stays tripped — the abort must not be raced away
/// by a late free.
pub fn credit(n: u64) void {
    const s = t_active orelse return;
    s.live_bytes -|= n;
}

/// The bytes charged now, for `releaseTo`.
pub fn mark() u64 {
    const s = t_active orelse return 0;
    return s.live_bytes;
}

/// Credit what was charged since `mark` returned `bytes`: the caller has
/// freed all of it.
pub fn releaseTo(bytes: u64) void {
    const s = t_active orelse return;
    s.live_bytes = @min(s.live_bytes, bytes);
}

pub fn exceeded() bool {
    const s = t_active orelse return false;
    return s.exceeded;
}

pub fn cancelled() bool {
    const s = t_active orelse return false;
    if (s.cancel) |flag| {
        if (flag.load(.acquire)) return true;
    }
    if (s.watchdog_cancel) |flag| {
        if (flag.load(.acquire)) return true;
    }
    if (s.statement_cancel) |state| {
        if (state.load(.acquire) == .cancelled) return true;
    }
    return false;
}

/// Poll site for the executor's scan/aggregate loops: aborts the read query
/// with a clean, client-mappable error once the working set crossed the
/// budget (SQLSTATE 53200) or the client is gone / the watchdog aborted the
/// wedged executor (SQLSTATE 57014). No-op without an installed scope.
pub fn check() CheckError!void {
    const s = t_active orelse return;
    if (builtin.is_test) if (t_checks_left) |*left| {
        if (left.* == 0) return error.ReadQueryCancelled;
        left.* -= 1;
    };
    if (s.exceeded) return error.ReadQueryBudgetExceeded;
    if (s.cancel) |flag| {
        if (flag.load(.acquire)) return error.ReadQueryCancelled;
    }
    if (s.watchdog_cancel) |flag| {
        if (flag.load(.acquire)) return error.ReadQueryCancelled;
    }
    if (s.statement_cancel) |state| {
        if (state.load(.acquire) == .cancelled) return error.ReadQueryCancelled;
    }
}

threadlocal var t_checks_left: ?u64 = null;

/// Test hook: cancel this thread's statement at the poll after `n` more, so
/// that a test sees whether a loop polls at all. Pass null to clear it.
pub fn setCancelAfterChecksForTest(n: ?u64) void {
    t_checks_left = n;
}

/// GAP-ENT-0048 DEFECT B: a snapshot of the active read scope's cancel flag
/// pointers, so a worker on a DIFFERENT thread than the installing handler can
/// poll cancellation directly. The exact-index rebuild dispatches its per-shard
/// scans onto the shared thread pool, whose workers do NOT inherit the
/// handler's threadlocal `Scope` — so `check()` (which reads that threadlocal)
/// is a silent no-op on them. Capturing the raw atomic pointers here lets those
/// workers observe a client disconnect / stall-watchdog abort at a batch
/// boundary and free the wedged handler instead of running the whole O(graph)
/// rebuild to completion.
///
/// Empty (never trips) when no read scope is installed — so a WRITE-path rebuild
/// (writes never install a read scope) is never cancelled.
pub const CancelFlags = struct {
    cancel: ?*const std.atomic.Value(bool) = null,
    watchdog: ?*const std.atomic.Value(bool) = null,
    statement: ?*const StatementCancel = null,

    /// True once either captured cancel source has been set (cross-thread safe).
    pub fn tripped(self: CancelFlags) bool {
        if (self.cancel) |flag| {
            if (flag.load(.acquire)) return true;
        }
        if (self.watchdog) |flag| {
            if (flag.load(.acquire)) return true;
        }
        if (self.statement) |state| {
            if (state.load(.acquire) == .cancelled) return true;
        }
        return false;
    }

    /// GAP-ENT-0048 SECONDARY: true only when the STREAM (connection-close)
    /// cancel is set — i.e. the client is genuinely gone. Deliberately EXCLUDES
    /// the watchdog (proto-reader stall) flag: the stall watchdog fires because a
    /// long index-BUILD makes the handler look idle to the transport, but the
    /// build IS making progress and is NOT wedged. The deferred exact-index
    /// rebuild polls THIS (not `tripped`) so a stall abort cannot kill a
    /// progressing build (which would never latch -> the next query restarts the
    /// O(graph) rebuild -> forever wedge), while a real disconnect still frees the
    /// handler promptly. Normal executor reads keep polling `tripped`/`check` and
    /// still honour the watchdog (an abandoned GROUP BY is genuinely idle).
    pub fn streamTripped(self: CancelFlags) bool {
        if (self.cancel) |flag| {
            if (flag.load(.acquire)) return true;
        }
        return false;
    }
};

/// Snapshot the active read scope's cancel flag pointers (see `CancelFlags`).
/// Both null when no read scope is installed on the calling thread.
pub fn activeCancelFlags() CancelFlags {
    const s = t_active orelse return .{};
    return .{ .cancel = s.cancel, .watchdog = s.watchdog_cancel, .statement = s.statement_cancel };
}

// CANARY: REQ=REQ-AUDIT-WALK-LIMITS; FEATURE="VariableLengthPaths"; ASPECT=WalkLimits; STATUS=TESTED; TEST=tests/test_audit_query_review.zig; OWNER=execution; UPDATED=2026-12-22
/// The limits of one variable-length walk. They hold without any client
/// setting and in write statements too, where no read scope is installed.
/// A server sets them with `GEODE_TRAVERSAL_MAX_EXPANSIONS` (partial paths
/// expanded) and `GEODE_TRAVERSAL_MAX_QUEUE_MB` (partial paths held); zero or
/// an unreadable value keeps the default.
pub const default_walk_expansions: u64 = 1_000_000;
pub const default_walk_queue_mb: u64 = 256;

var g_test_walk_expansions = std.atomic.Value(u64).init(0);

/// Test hook: force an expansion limit. Pass 0 to clear it.
pub fn setWalkExpansionsForTest(expansions: u64) void {
    g_test_walk_expansions.store(expansions, .release);
}

fn envCount(name: [*:0]const u8, default: u64) u64 {
    const ptr = std.c.getenv(name) orelse return default;
    const n = std.fmt.parseInt(u64, std.mem.span(ptr), 10) catch return default;
    return if (n == 0) default else n;
}

var g_walk_expansions = std.atomic.Value(u64).init(0);
var g_walk_queue_bytes = std.atomic.Value(u64).init(0);

fn cached(slot: *std.atomic.Value(u64), name: [*:0]const u8, default: u64, unit: u64) u64 {
    const have = slot.load(.acquire);
    if (have != 0) return have;
    const value = envCount(name, default) *| unit;
    slot.store(value, .release);
    return value;
}

/// About what a statement's arena keeps for each path a walk hands out: the
/// scratch of looking at it (measured at some 300 bytes on a filtered count).
pub fn keptPerPath(edges: usize) u64 {
    return 256 + 16 * @as(u64, edges);
}

// The walk limits count over the whole statement, not per start node: the
// walks of this thread's statement add up.
threadlocal var t_statement_depth: u32 = 0;
threadlocal var t_statement_expansions: u64 = 0;
threadlocal var t_statement_queued: u64 = 0;

/// Around each statement; a statement run inside another counts with it.
pub fn beginStatementWalks() void {
    if (t_statement_depth == 0) {
        t_statement_expansions = 0;
        t_statement_queued = 0;
    }
    t_statement_depth += 1;
}

pub fn endStatementWalks() void {
    t_statement_depth -= 1;
}

/// What one walk has expanded and holds queued. The queued bytes are charged
/// to the active read scope; `deinit` credits them back.
pub const Walk = struct {
    expansions: u64 = 0,
    queued_bytes: u64 = 0,

    pub fn deinit(self: *Walk) void {
        self.release(self.queued_bytes);
    }

    /// Before a partial path is expanded: the limit and the cancel poll.
    pub fn expand(self: *Walk) CheckError!void {
        self.expansions += 1;
        const total = if (t_statement_depth == 0) self.expansions else blk: {
            t_statement_expansions += 1;
            break :blk t_statement_expansions;
        };
        const forced = g_test_walk_expansions.load(.acquire);
        const max = if (forced != 0) forced else cached(&g_walk_expansions, "GEODE_TRAVERSAL_MAX_EXPANSIONS", default_walk_expansions, 1);
        if (total > max) return error.ReadQueryBudgetExceeded;
        try check();
    }

    /// A partial path of `bytes` queued.
    pub fn hold(self: *Walk, bytes: u64) CheckError!void {
        self.queued_bytes +|= bytes;
        t_statement_queued +|= bytes;
        charge(bytes);
        const total = if (t_statement_depth == 0) self.queued_bytes else t_statement_queued;
        if (total > cached(&g_walk_queue_bytes, "GEODE_TRAVERSAL_MAX_QUEUE_MB", default_walk_queue_mb, 1024 * 1024)) {
            return error.ReadQueryBudgetExceeded;
        }
        try check();
    }

    pub fn release(self: *Walk, bytes: u64) void {
        self.queued_bytes -|= bytes;
        t_statement_queued -|= bytes;
        credit(bytes);
    }
};

/// Pass-through observer allocator. Forwards every call to `inner` unchanged
/// (returned memory IS `inner` memory — freeing it later via `inner` directly
/// is legal), adjusting the active scope's net-live counter. HARD BACKSTOP:
/// once the active scope is exceeded, `alloc`/growing-`remap` refuse (null),
/// so an un-instrumented runaway path degrades to error.OutOfMemory instead
/// of eating the box; the installing boundary translates that to
/// `error.ReadQueryBudgetExceeded` when the scope tripped.
pub const MeteredAllocator = struct {
    inner: std.mem.Allocator,
    live_bytes: u64 = 0,

    pub fn allocator(self: *MeteredAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = std.mem.Allocator.VTable{
        .alloc = allocImpl,
        .resize = resizeImpl,
        .remap = remapImpl,
        .free = freeImpl,
    };

    fn hold(self: *MeteredAllocator, n: u64) void {
        self.live_bytes +|= n;
        charge(n);
    }

    fn drop(self: *MeteredAllocator, n: u64) void {
        self.live_bytes -|= n;
        credit(n);
    }

    fn allocImpl(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *MeteredAllocator = @ptrCast(@alignCast(ctx));
        if (exceeded()) return null; // backstop: no new memory once tripped
        const p = self.inner.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.hold(len);
        return p;
    }

    fn resizeImpl(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *MeteredAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and exceeded()) return false;
        if (!self.inner.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len > memory.len) {
            self.hold(new_len - memory.len);
        } else {
            self.drop(memory.len - new_len);
        }
        return true;
    }

    fn remapImpl(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *MeteredAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and exceeded()) return null;
        const p = self.inner.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len > memory.len) {
            self.hold(new_len - memory.len);
        } else {
            self.drop(memory.len - new_len);
        }
        return p;
    }

    fn freeImpl(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *MeteredAllocator = @ptrCast(@alignCast(ctx));
        self.drop(memory.len);
        self.inner.rawFree(memory, alignment, ret_addr);
    }
};

test "scope charge/credit/exceeded lifecycle" {
    var s = Scope{ .budget_bytes = 100 };
    beginScope(&s);
    defer endScope(&s);
    charge(60);
    try check();
    charge(30);
    try check();
    credit(50);
    charge(80); // live 120 > 100
    try std.testing.expect(exceeded());
    try std.testing.expectError(error.ReadQueryBudgetExceeded, check());
    // Trip is sticky: a later credit does not un-exceed.
    credit(120);
    try std.testing.expect(exceeded());
}

test "cancel flag aborts check() within one poll" {
    var flag = std.atomic.Value(bool).init(false);
    setStreamCancelSource(&flag);
    defer setStreamCancelSource(null);

    var s = Scope.init();
    try std.testing.expect(s.cancel != null);
    beginScope(&s);
    defer endScope(&s);

    try check(); // not cancelled yet
    flag.store(true, .release); // transport: client gone / watchdog abort
    try std.testing.expectError(error.ReadQueryCancelled, check());
}

test "watchdog cancel source aborts independently of the connection flag" {
    var conn_flag = std.atomic.Value(bool).init(false);
    var wd_flag = std.atomic.Value(bool).init(false);
    setStreamCancelSource(&conn_flag);
    setWatchdogCancelSource(&wd_flag);
    defer setStreamCancelSource(null);
    defer setWatchdogCancelSource(null);

    var s = Scope.init();
    beginScope(&s);
    defer endScope(&s);

    try check();
    wd_flag.store(true, .release); // watchdog: abort the wedged executor
    try std.testing.expectError(error.ReadQueryCancelled, check());
}

test "activeCancelFlags snapshots the scope's cancel sources for cross-thread polling" {
    // No scope installed -> empty snapshot, never trips.
    try std.testing.expect(!activeCancelFlags().tripped());

    var conn = std.atomic.Value(bool).init(false);
    var wd = std.atomic.Value(bool).init(false);
    setStreamCancelSource(&conn);
    setWatchdogCancelSource(&wd);
    defer setStreamCancelSource(null);
    defer setWatchdogCancelSource(null);

    var s = Scope.init();
    beginScope(&s);
    defer endScope(&s);

    const flags = activeCancelFlags();
    try std.testing.expect(flags.cancel != null);
    try std.testing.expect(flags.watchdog != null);
    try std.testing.expect(!flags.tripped());
    // A cross-thread set on the connection flag is observed through the
    // captured pointer (the rebuild's pool workers rely on exactly this).
    conn.store(true, .release);
    try std.testing.expect(flags.tripped());
}

test "budget trip takes precedence over cancel; no scope = no-op" {
    var flag = std.atomic.Value(bool).init(true);
    setStreamCancelSource(&flag);
    defer setStreamCancelSource(null);

    var s = Scope.init();
    s.budget_bytes = 10;
    beginScope(&s);
    charge(11);
    try std.testing.expectError(error.ReadQueryBudgetExceeded, check());
    endScope(&s);

    // No active scope: check() is a no-op even with the flag set.
    try check();
    try std.testing.expect(!exceeded());
}

test "write window hides the read scope and restores it (SONNY-6747)" {
    var s = Scope{ .budget_bytes = 10 };
    beginScope(&s);
    defer endScope(&s);
    try std.testing.expect(!inWriteWindow());
    const w = beginWriteWindow();
    try std.testing.expect(inWriteWindow());
    try std.testing.expect(activeScope() == null);
    charge(1000); // a write's allocations never reach the read scope
    try check();
    const inner = beginWriteWindow(); // nested write statement
    endWriteWindow(inner);
    try std.testing.expect(inWriteWindow());
    endWriteWindow(w);
    try std.testing.expect(!inWriteWindow());
    try std.testing.expect(activeScope() == &s);
    try std.testing.expectEqual(@as(u64, 0), s.live_bytes);
}

test "metered allocator charges net-live and backstops after trip" {
    var s = Scope{ .budget_bytes = 1024 };
    beginScope(&s);
    defer endScope(&s);
    var metered = MeteredAllocator{ .inner = std.testing.allocator };
    const a = metered.allocator();

    const b1 = try a.alloc(u8, 512);
    try std.testing.expectEqual(@as(u64, 512), s.live_bytes);
    a.free(b1);
    try std.testing.expectEqual(@as(u64, 0), s.live_bytes);

    const b2 = try a.alloc(u8, 2048); // over budget -> tripped, memory still granted
    try std.testing.expect(s.exceeded);
    // Backstop: further allocation refused while tripped.
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 1));
    a.free(b2);
}
