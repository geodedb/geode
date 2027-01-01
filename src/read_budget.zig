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
const user_memory = @import("user_memory.zig");
const builtin = @import("builtin");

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

/// Whether the CURRENT thread's request is to end: the client went away or
/// cancelled, its time is over, the server shuts down. For a wait outside any
/// read or write scope.
pub fn cancelRequested() bool {
    return requestCancelFlags().tripped();
}

/// Install the CURRENT thread's watchdog cancel flag (the per-reader
/// `cancel_requested` set by the stall watchdog via the reader registry).
pub fn setWatchdogCancelSource(flag: ?*const std.atomic.Value(bool)) void {
    t_watchdog_cancel = flag;
}

/// One active read-query budget/cancel window. Owned by the installing frame
/// (stack), accessed only from the installing thread — no internal locking
/// (the cancel flag itself is atomic and set cross-thread).
pub const Scope = struct {
    budget_bytes: u64,
    live_bytes: u64 = 0,
    peak_bytes: u64 = 0,
    exceeded: bool = false,
    /// The user whose account this statement is also charged to.
    user: user_memory.Charge = .{},
    /// Per-stream (connection close) cancel flag captured at install time.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Per-reader (watchdog abort) cancel flag captured at install time.
    watchdog_cancel: ?*const std.atomic.Value(bool) = null,
    /// Client CANCEL of this statement, captured at install time.
    statement_cancel: ?*const StatementCancel = null,
    prev: ?*Scope = null,

    pub fn init() Scope {
        return .{
            .budget_bytes = budgetBytes(),
            .cancel = t_stream_cancel,
            .watchdog_cancel = t_watchdog_cancel,
            .statement_cancel = t_statement_cancel,
        };
    }
};

/// Install `s` as the current thread's active scope (LIFO; nested read
/// queries — chains/subqueries — each meter independently).
pub fn beginScope(s: *Scope) void {
    s.prev = t_active;
    t_active = s;
}

pub fn endScope(s: *Scope) void {
    s.user.release();
    t_active = s.prev;
    if (s.prev == null) t_ended_bytes = @max(t_ended_bytes, s.live_bytes);
}

/// GAP-0959: what the largest query this thread ran since `resetEnded` still
/// held when it ended: its result, which the copy of it is charged on top of.
threadlocal var t_ended_bytes: u64 = 0;

pub fn resetEnded() void {
    t_ended_bytes = 0;
}

pub fn endedBytes() u64 {
    return t_ended_bytes;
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
    if (s.live_bytes > s.budget_bytes or !s.user.cover(s.live_bytes)) s.exceeded = true;
}

/// Credit `n` bytes back (freed) to the active scope (no-op without one).
/// Once `exceeded` trips it stays tripped — the abort must not be raced away
/// by a late free.
pub fn credit(n: u64) void {
    const s = t_active orelse return;
    s.live_bytes -|= n;
    _ = s.user.cover(s.live_bytes);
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

pub fn monoNs() u64 {
    return @import("graph_store.zig").monoNanosNowPub();
}

/// GAP-0959: how long a read may take, its waits included
/// (GEODE_SCAN_QUERY_TIMEOUT_MS, which node scans go by too). 0: no limit.
pub var read_timeout_ns: std.atomic.Value(u64) = .init(300 * std.time.ns_per_s);

/// GAP-0959: what else ends the read this thread runs, at the next `check` or
/// in a wait: a time (CLOCK_MONOTONIC, 0: none) and a flag others set.
/// `server/read_regime.zig` sets them and names the reason.
threadlocal var t_until_ns: u64 = 0;
threadlocal var t_interrupt: ?*const std.atomic.Value(bool) = null;

pub fn setReadUntil(mono_ns: u64) void {
    t_until_ns = mono_ns;
}

pub fn setReadInterrupt(flag: ?*const std.atomic.Value(bool)) void {
    t_interrupt = flag;
}

fn readEnds() bool {
    return requestReadLimits().tripped();
}

fn requestReadLimits() CancelFlags {
    return .{ .interrupt = t_interrupt, .until_ns = t_until_ns };
}

/// GAP-0959: what a thread that a read starts and joins goes by, as the
/// read's own thread does.
pub const ThreadState = struct {
    cancel: CancelFlags,

    pub fn ofThread() ThreadState {
        return .{ .cancel = requestCancelFlags() };
    }

    pub fn adopt(self: ThreadState) void {
        t_stream_cancel = self.cancel.cancel;
        t_watchdog_cancel = self.cancel.watchdog;
        t_statement_cancel = self.cancel.statement;
        t_interrupt = self.cancel.interrupt;
        t_until_ns = self.cancel.until_ns;
    }
};

/// Test builds only: called at every poll of `check`, on the reading thread.
pub var test_on_check: ?*const fn () void = null;

/// Poll site for the executor's scan/aggregate loops: aborts the read query
/// with a clean, client-mappable error once the working set crossed the
/// budget (SQLSTATE 53200) or the client is gone / the watchdog aborted the
/// wedged executor (SQLSTATE 57014). No-op without an installed scope.
pub fn check() CheckError!void {
    if (comptime builtin.is_test) {
        if (test_on_check) |hook| hook();
    }
    if (readEnds()) return error.ReadQueryCancelled;
    const s = t_active orelse return;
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
    /// GAP-0959: see `setReadUntil` and `setReadInterrupt`.
    interrupt: ?*const std.atomic.Value(bool) = null,
    until_ns: u64 = 0,

    /// True once a captured cancel source has been set, or the time is over
    /// (cross-thread safe).
    pub fn tripped(self: CancelFlags) bool {
        if (self.interrupt) |flag| {
            if (flag.load(.acquire)) return true;
        }
        if (self.until_ns != 0 and monoNs() >= self.until_ns) return true;
        return self.requestTripped();
    }

    /// The client is gone or its statement was cancelled.
    pub fn requestTripped(self: CancelFlags) bool {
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

/// GAP-0959: the request's cancel sources, read scope or not: for a wait
/// before the statement runs.
pub fn requestCancelFlags() CancelFlags {
    return .{ .cancel = t_stream_cancel, .watchdog = t_watchdog_cancel, .statement = t_statement_cancel, .interrupt = t_interrupt, .until_ns = t_until_ns };
}

/// Snapshot the active read scope's cancel flag pointers (see `CancelFlags`).
/// Both null when no read scope is installed on the calling thread.
pub fn activeCancelFlags() CancelFlags {
    const s = t_active orelse return .{};
    return .{ .cancel = s.cancel, .watchdog = s.watchdog_cancel, .statement = s.statement_cancel, .interrupt = t_interrupt, .until_ns = t_until_ns };
}

/// Pass-through observer allocator. Forwards every call to `inner` unchanged
/// (returned memory IS `inner` memory — freeing it later via `inner` directly
/// is legal), adjusting the active scope's net-live counter. HARD BACKSTOP:
/// once the active scope is exceeded, `alloc`/growing-`remap` refuse (null),
/// so an un-instrumented runaway path degrades to error.OutOfMemory instead
/// of eating the box; the installing boundary translates that to
/// `error.ReadQueryBudgetExceeded` when the scope tripped.
pub const MeteredAllocator = struct {
    inner: std.mem.Allocator,

    pub fn allocator(self: *MeteredAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = std.mem.Allocator.VTable{
        .alloc = allocImpl,
        .resize = resizeImpl,
        .remap = remapImpl,
        .free = freeImpl,
    };

    fn allocImpl(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *MeteredAllocator = @ptrCast(@alignCast(ctx));
        if (exceeded()) return null; // backstop: no new memory once tripped
        const p = self.inner.rawAlloc(len, alignment, ret_addr) orelse return null;
        charge(len);
        return p;
    }

    fn resizeImpl(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *MeteredAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and exceeded()) return false;
        if (!self.inner.rawResize(memory, alignment, new_len, ret_addr)) return false;
        if (new_len > memory.len) {
            charge(new_len - memory.len);
        } else {
            credit(memory.len - new_len);
        }
        return true;
    }

    fn remapImpl(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *MeteredAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and exceeded()) return null;
        const p = self.inner.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len > memory.len) {
            charge(new_len - memory.len);
        } else {
            credit(memory.len - new_len);
        }
        return p;
    }

    fn freeImpl(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *MeteredAllocator = @ptrCast(@alignCast(ctx));
        credit(memory.len);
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
