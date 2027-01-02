//! GAP (write-path OOM): working-set budget for the LEGACY write-carrying
//! MATCH executor.
//!
//! Incident (2026-07-04): ONE single-node `MATCH (n:Taxon) WHERE
//! n.source_id='X' SET n.p='v'` on the 14.27M store ran 50+ minutes
//! materializing O(graph) on the legacy executor (detached scan boxes +
//! per-candidate env/eval allocations), RSS 82 -> 86.4 G, available -> 0, and
//! the OOM killer took the server AND the operator session. The write path had
//! NO memory bound of its own — the OOM killer was the arbiter.
//!
//! This module provides that bound. A `Scope` is installed (thread-local) by
//! the query executor around the LEGACY dispatch of any write-carrying MATCH
//! shape (SET / REMOVE / DELETE / MATCH..CREATE / MATCH..MERGE). While active:
//!
//!   * every allocation routed through the scope's `MeteredAllocator` (the
//!     per-query executor allocator: candidate lists, env arrays, eval scratch,
//!     result rows) is charged/credited NET-LIVE against the budget;
//!   * the graph store charges each DETACHED scan-box adoption
//!     (`getNodePtrForScan` hydrate-on-miss — the O(graph) resident-growth
//!     family from the incident) via `chargeStoreBytes`;
//!   * once live > budget the scope trips `exceeded`:
//!       - the executor's candidate loops poll `check()` and abort the query
//!         with `error.WriteQueryBudgetExceeded` (clean, client-visible);
//!       - as a hard backstop, the metered allocator REFUSES further
//!         allocations (null -> error.OutOfMemory), which the installing
//!         boundary translates to `error.WriteQueryBudgetExceeded`, so even an
//!         un-instrumented allocation-heavy path cannot run away.
//!
//! PRECISION (intentionally coarse — page granularity is fine): the query-side
//! meter is exact for everything routed through the metered allocator; the
//! store-side meter approximates each detached box as
//! `@sizeOf(Node) + graph_name + labels + per-property entry overhead + string
//! payload bytes`. Memory the store hydrates into the bounded node cache is NOT
//! charged (it is bounded by the cache cap and evictable). The budget is a
//! working-set tripwire, not an accounting ledger.
//!
//! ATOMICITY at abort: the budget is polled BETWEEN candidates, before a
//! candidate's mutation is applied — a node's SET/REMOVE is never left
//! half-applied. SONNY-3348: the statement then fails, and its undo record
//! (`statement_undo`) undoes the writes it made before the trip.
//!
//! SONNY-3348 (round 19): the same budget bounds that undo record, on every
//! executor: the record's before-images plus the active scope's working set
//! stay under `budgetBytes()`. A write whose image does not fit is not made,
//! and the statement fails with `error.WriteQueryBudgetExceeded` (53200).
//!
//! Configuration: `GEODE_WRITE_EXECUTOR_BUDGET_MB` (default 8192 MB).
//! `0` disables the budget (unlimited). Parsed once, cached; tests override via
//! `setBudgetBytesForTest`.

const std = @import("std");
// SONNY-1841: the WRITE scope captures the SAME per-stream / watchdog cancel
// flags the transport installs for the READ scope (the QUIC CANCEL message maps
// a stream id → that reader's `cancel_requested` atomic, wired through
// `read_budget.setWatchdogCancelSource`). Capturing them here lets the write
// executor's poll sites observe an abandoned-mutation cancel and release the
// per-graph write lock instead of holding it to the ~120 s deadline.
const read_budget = @import("read_budget.zig");

pub const env_var_name = "GEODE_WRITE_EXECUTOR_BUDGET_MB";
pub const default_budget_mb: u64 = 8192;

/// Sentinel for "no budget" (env set to 0): never trips.
pub const unlimited: u64 = std.math.maxInt(u64);

/// The write executor's two abort identities: working-set budget exceeded, or
/// the client/stream was cancelled (SONNY-1841). Mapped to SQLSTATE 53200 /
/// 57014 in proto_util.
pub const CheckError = error{ WriteQueryBudgetExceeded, WriteQueryCancelled };

var g_env_parsed = std.atomic.Value(bool).init(false);
var g_env_bytes = std.atomic.Value(u64).init(0);
/// Test override; 0 = unset. Takes precedence over the env value.
var g_test_override_bytes = std.atomic.Value(u64).init(0);

threadlocal var t_active: ?*Scope = null;

/// Resolve the configured budget in BYTES. Env parsed once and cached.
pub fn budgetBytes() u64 {
    const override = g_test_override_bytes.load(.acquire);
    if (override != 0) return override;
    if (g_env_parsed.load(.acquire)) return g_env_bytes.load(.acquire);
    const bytes: u64 = blk: {
        // Zig 0.16 compat: std.posix.getenv was removed; use libc getenv
        // (env_var_name is a comptime literal, so the Z-variant is free).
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

/// One active write-query budget window. Owned by the installing frame
/// (stack), accessed only from the installing thread — no internal locking.
pub const Scope = struct {
    budget_bytes: u64,
    live_bytes: u64 = 0,
    peak_bytes: u64 = 0,
    exceeded: bool = false,
    /// SONNY-1841: per-stream (connection close) cancel flag captured at install.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// SONNY-1841: per-reader stall watchdog cancel flag.
    watchdog_cancel: ?*const std.atomic.Value(bool) = null,
    /// Client CANCEL of this statement.
    statement_cancel: ?*const read_budget.StatementCancel = null,
    prev: ?*Scope = null,
    wrapper: ?*MeteredAllocator = null,

    pub fn init() Scope {
        return .{
            .budget_bytes = budgetBytes(),
            .cancel = read_budget.streamCancelSource(),
            .watchdog_cancel = read_budget.watchdogCancelSource(),
            .statement_cancel = read_budget.statementCancelSource(),
        };
    }
};

/// Install `s` as the current thread's active scope (LIFO; a nested
/// write query — a chain's, a subquery's — counts against the same budget).
pub fn beginScope(s: *Scope) void {
    s.prev = t_active;
    // CANARY: REQ=REQ-AUDIT-ONE-STATEMENT-BUDGET; FEATURE="WriteExecutorBudget"; ASPECT=NestedScopeSharesBudget; STATUS=TESTED; TEST=tests/test_audit_unwind_removed.zig; OWNER=execution; UPDATED=2026-12-23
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

pub fn activeScope() ?*Scope {
    return t_active;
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

/// Store-side charge for a DETACHED scan-box adoption (graph_store
/// `getNodePtrForScan` hydrate-on-miss). Same accounting as `charge`; separate
/// name so grep finds the store call sites.
pub fn chargeStoreBytes(n: u64) void {
    charge(n);
}

pub fn exceeded() bool {
    const s = t_active orelse return false;
    return s.exceeded;
}

/// SONNY-1841: true when either captured cancel source has been set
/// (cross-thread safe; no-op without an installed scope).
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

/// Poll site for the executor's candidate/apply loops: aborts the write query
/// with a clean, client-mappable error once the working set crossed the budget
/// (SQLSTATE 53200) OR the stream was cancelled (SONNY-1841, SQLSTATE 57014).
/// Polled BETWEEN candidates, before a candidate's mutation is applied, so the
/// abort unwinds and RELEASES the per-graph write lock at a safe boundary with
/// per-node atomicity (no statement-level rollback on the autocommit path).
/// No-op without an installed scope.
pub fn check() CheckError!void {
    const s = t_active orelse return;
    if (s.exceeded) return error.WriteQueryBudgetExceeded;
    if (s.cancel) |flag| {
        if (flag.load(.acquire)) return error.WriteQueryCancelled;
    }
    if (s.watchdog_cancel) |flag| {
        if (flag.load(.acquire)) return error.WriteQueryCancelled;
    }
    if (s.statement_cancel) |state| {
        if (state.load(.acquire) == .cancelled) return error.WriteQueryCancelled;
    }
}

/// Pass-through observer allocator. Forwards every call to `inner` unchanged
/// (returned memory IS `inner` memory — freeing it later via `inner` directly
/// is legal), adjusting the active scope's net-live counter. HARD BACKSTOP:
/// once the active scope is exceeded, `alloc`/growing-`remap` refuse (null),
/// so an un-instrumented runaway path degrades to error.OutOfMemory instead of
/// eating the box; the installing boundary translates that to
/// `error.WriteQueryBudgetExceeded` when the scope tripped.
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
    try std.testing.expect(!exceeded());
    charge(30);
    try std.testing.expect(!exceeded());
    credit(50);
    charge(80); // live 120 > 100
    try std.testing.expect(exceeded());
    try std.testing.expectError(error.WriteQueryBudgetExceeded, check());
    // Trip is sticky: a later credit does not un-exceed.
    credit(120);
    try std.testing.expect(exceeded());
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

test "no active scope: charge/check are no-ops" {
    try std.testing.expect(t_active == null);
    charge(1 << 40);
    try check();
    try std.testing.expect(!exceeded());
}

test "SONNY-1841: a set cancel flag aborts check() with WriteQueryCancelled" {
    var flag = std.atomic.Value(bool).init(false);
    read_budget.setWatchdogCancelSource(&flag);
    defer read_budget.setWatchdogCancelSource(null);

    var s = Scope.init();
    try std.testing.expect(s.watchdog_cancel != null);
    beginScope(&s);
    defer endScope(&s);

    try check(); // not cancelled yet
    flag.store(true, .release); // QUIC CANCEL / watchdog: abandoned mutation
    try std.testing.expect(cancelled());
    try std.testing.expectError(error.WriteQueryCancelled, check());
}

test "SONNY-1841: budget trip takes precedence over cancel; no scope = no-op" {
    var flag = std.atomic.Value(bool).init(true);
    read_budget.setStreamCancelSource(&flag);
    defer read_budget.setStreamCancelSource(null);

    var s = Scope.init();
    s.budget_bytes = 10;
    beginScope(&s);
    charge(11);
    try std.testing.expectError(error.WriteQueryBudgetExceeded, check());
    endScope(&s);

    // No active scope: check() is a no-op even with the flag set.
    try check();
    try std.testing.expect(!cancelled());
}
