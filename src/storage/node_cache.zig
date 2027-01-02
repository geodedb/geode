// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros
//
//! BoundedNodeCache — a bounded, evict-freely cache over `ShardedStore(K, V)`.
//!
//! geode is DISK-BACKED: the storage engine is the durable store of record and
//! every write is dual-written (write-through) to BOTH the engine and the
//! in-memory `GraphStore.nodes` map. That map used to be an UNBOUNDED mirror —
//! a full `Node` resident for every node forever (~8 KB/node) — which made a
//! large bulk ingest OOM (14.27M nodes → ~114 GB resident).
//!
//! This type bounds the resident set: it keeps at most `cap` entries and,
//! because the engine can rebuild any node by id, evicts cold entries past the
//! cap. A lookup miss is served by HYDRATE-ON-MISS (rebuild from the engine via
//! a caller-supplied callback) so the read sites stay transparent.
//!
//! ## Pointer-lifetime safety (THE critical invariant)
//!
//! `getPtr` returns `*V` that callers store and use across an extended span,
//! all under an enclosing read lock held by the caller (geode's per-graph /
//! global SHARED store lock for the whole query). Eviction must therefore NOT
//! free an entry's heap while a caller could still hold a pointer into it.
//!
//! Eviction is split into two phases:
//!   1. UNLINK (cheap, frequent): remove the entry from the map. Future lookups
//!      miss → hydrate-on-miss. The value's heap is NOT freed; it is pushed onto
//!      the `retired` list.
//!   2. RECLAIM (`reclaimRetired`, called at a GRACE boundary): free every
//!      retired value via `free_fn`. The caller must only call this when no
//!      reader can hold a pointer to a retired value — geode calls it inside the
//!      per-graph EXCLUSIVE checkpoint window and at deinit, which drains all
//!      SHARED holders.
//!
//! Between grace points, evicted entries are only unlinked, never freed, so
//! outstanding `*V` pointers remain valid. RSS is bounded by
//! `cap + retire_backlog`; the backlog is bounded by the checkpoint cadence,
//! not the total node count, so RSS plateaus.
//!
//! This type is NOT internally synchronized — like `ShardedStore`, the consumer
//! provides the locking. geode mutates it (put/evict/remove/reclaim) under the
//! same locks that already serialize `GraphStore.nodes` writes, and reads under
//! the shared store lock.
//!
//! CANARY: REQ=REQ-NODE-CACHE-001; FEATURE="BoundedNodeMirror"; ASPECT=Eviction; STATUS=TESTED; TEST=tests/test_bounded_node_cache.zig; OWNER=storage; UPDATED=2026-06-22

const std = @import("std");
const builtin = @import("builtin");
const sharded_store = @import("graph_storage").sharded_store;

pub const SHARD_COUNT = sharded_store.SHARD_COUNT;

/// The shard `key` lives in (tests: keys that share a shard's cap).
pub fn shardOf(key: u64) usize {
    return sharded_store.shardIndex(key);
}

/// Default resident cap when `GEODE_NODE_CACHE_ENTRIES` is unset.
pub const DEFAULT_CAP: usize = 1_000_000;

/// Test builds only, called with no lock of the cache held: after every lookup
/// and `put` of a key, and between a rebuild from the engine and its insert.
pub var test_after_lookup: ?*const fn (key: u64) void = null;
pub var test_after_build: ?*const fn (key: u64) void = null;

inline fn testHook(hook: *const ?*const fn (key: u64) void, key: u64) void {
    if (builtin.is_test) if (hook.*) |f| f(key);
}

// ───────────────────────────────────────────────────────────────────────────
// SONNY-1330: READ-ONLY HYDRATION MODE (parallel UNION arm threads)
//
// `getOrHydratePtr` / `getOrHydrate` MUTATE this cache on a miss: they insert
// the freshly-built value into the shard's AutoHashMap and, past the cap,
// evict (UNLINK + RETIRE) cold entries from that shard. Both are correct for a
// single reader — the per-shard `map_lock` makes the map op
// itself atomic — but they are NOT safe to run from a `set_operations
// .tryParallelUnion` ARM THREAD, for a reason the locks cannot fix:
//
//   * an insert that GROWS a shard REHASHES it and MOVES every value slot;
//   * an eviction UNLINKs a live entry, copying the value out to `retired`.
//
// Sibling arms hold raw `*V` pointers returned by earlier `getOrHydratePtr`
// calls (bindings, `base_nodes`, `Value{ .Node = ptr }` in result rows) and
// keep dereferencing them for the whole arm. One arm's hydrate-on-miss
// therefore invalidates another arm's live pointers — a cross-thread
// use-after-move that no amount of per-shard locking prevents, because the
// pointer escapes the lock by design.
//
// The fix is to make an arm thread's hydration path READ-ONLY: while this mode
// is active on a thread, a MISS never hydrates and never touches the map. It
// records that it declined and returns `error.CacheHydrationSuppressed`, and
// `tryParallelUnion` discards every arm result and re-runs the whole UNION on
// the serial (connection-thread) path, where hydration is legal again. Results
// are therefore always the SERIAL path's results, by construction.
//
// This is a THREAD-scoped, nesting-safe flag: a thread that never opens a scope
// (every connection thread, every startup/CLI path) is completely unaffected.
//
// Limitation, tracked for SONNY-1332: the flag does not propagate to threads an
// arm itself spawns (e.g. a nested `parallelForEach` fan-out). Those workers
// start with the mode OFF and would hydrate normally.
// ───────────────────────────────────────────────────────────────────────────

/// Nesting depth of the read-only-hydration scope on THIS thread. 0 = normal
/// (hydrating) behaviour, which is every non-arm thread.
threadlocal var t_read_only_depth: u32 = 0;

/// Sticky within the innermost scope: set when a lookup was declined because
/// serving it would have mutated the shared cache.
threadlocal var t_hydration_declined: bool = false;

/// Saved state for one read-only-hydration scope. Nesting-safe: `end` restores
/// exactly what `begin` observed.
pub const ReadOnlyHydrationScope = struct {
    prev_depth: u32,
    prev_declined: bool,
};

/// Enter read-only-hydration mode on this thread. Pair with `endReadOnly`.
pub fn beginReadOnlyHydration() ReadOnlyHydrationScope {
    const saved = ReadOnlyHydrationScope{
        .prev_depth = t_read_only_depth,
        .prev_declined = t_hydration_declined,
    };
    t_read_only_depth += 1;
    t_hydration_declined = false;
    return saved;
}

/// Leave read-only-hydration mode, restoring the enclosing scope's state.
/// Returns TRUE when at least one lookup was declined inside this scope — the
/// caller must then treat everything the scope produced as unusable.
pub fn endReadOnlyHydration(saved: ReadOnlyHydrationScope) bool {
    const declined = t_hydration_declined;
    t_read_only_depth = saved.prev_depth;
    // An enclosing scope inherits the decline: a nested scope that could not be
    // served means the outer scope's output is equally untrustworthy.
    t_hydration_declined = saved.prev_declined or (declined and saved.prev_depth > 0);
    return declined;
}

/// Is this thread currently forbidden from mutating the shared caches?
pub inline fn readOnlyHydrationActive() bool {
    return t_read_only_depth > 0;
}

/// Has a lookup been declined inside the CURRENT scope on this thread?
pub inline fn hydrationDeclined() bool {
    return t_hydration_declined;
}

/// Returned by `getOrHydratePtr` / `getOrHydrate` on a miss taken while
/// read-only-hydration mode is active. Callers that `catch null` degrade to a
/// plain miss; the scope owner sees `endReadOnlyHydration() == true` either way
/// and throws the whole computation away.
pub const HydrationSuppressedError = error{CacheHydrationSuppressed};

/// Record a declined lookup and produce the sentinel error. `inline` so the
/// non-arm fast path stays a single threadlocal load.
/// Process-wide count of declined hydrations, across every cache
/// instantiation. Monotonic, and only ever touched on the (rare) decline path,
/// so it costs nothing on the hit path. Read by metrics and by the SONNY-1330
/// regression to prove the arm-thread refusal actually fired.
pub var declined_hydrations_total: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

inline fn declineHydration() HydrationSuppressedError {
    noteHydrationDeclined();
    return error.CacheHydrationSuppressed;
}

/// Record a declined shared-state read WITHOUT producing an error, for the
/// call sites whose signature is a plain `bool` and that therefore cannot
/// propagate `error.CacheHydrationSuppressed`.
///
/// SONNY-1330: the tenancy predicates in `execution/tenant_visibility.zig` are
/// the motivating case. Their non-resident fallback
/// (`GraphStore.dupeNodeTenantForRead`) does NOT go through this cache at all —
/// it uses the resident-only `nodes.get`, then on a miss walks the store's
/// `id_maps` WITHOUT A LOCK (`GraphStore.resolveNodeGraphSlot`,
/// `graph_store.zig:2554`) and reads the STORAGE ADAPTER
/// (`adapter.getNodeProperty`) directly from the arm thread. That is a second,
/// distinct arm-thread hazard from the insert/evict race above: not a cache
/// mutation, but an unlocked engine/adapter read on a spawned arm.
///
/// CORRECTION (review, 2026-09-14): this note previously blamed the "SHARED
/// `store.allocator`". That was wrong — `store.allocator` is
/// `graph_store.global_allocator()` == `std.heap.smp_allocator`, a sharded
/// per-core allocator that IS thread-safe. Sharing it across arms is not a
/// hazard; the unlocked `id_maps` iteration and the adapter read are.
///
/// Those predicates call this and then answer fail-closed (`false`). The
/// answer is deliberately wrong-but-safe: the scope owner sees the decline,
/// throws the arm's whole result away, and re-runs the UNION serially, where
/// the fallback is legal again.
pub inline fn noteHydrationDeclined() void {
    _ = declined_hydrations_total.fetchAdd(1, .monotonic);
    t_hydration_declined = true;
}

/// Bounded cache over `ShardedStore(K, V)`.
///
/// `K` must be an unsigned integer (enforced by `ShardedStore`). `V` is the
/// cached value type whose heap is freed by `free_fn`.
pub fn BoundedNodeCache(comptime K: type, comptime V: type) type {
    return struct {
        const Self = @This();
        // CANARY: REQ=REQ-RD-5-STABLE-CACHE-POINTERS; FEATURE="BoundedNodeCache"; ASPECT=BoxedValues; STATUS=TESTED; TEST=tests/test_bounded_node_cache.zig; OWNER=storage; UPDATED=2026-12-22
        /// RD-5: each value has an allocation of its own, so that a `*V` handed
        /// out stays what it was until the grace boundary. With the values in
        /// the map, an insert that grew the shard (it is every graph's) freed
        /// them under a reader, and an eviction gave their place to another
        /// value: a row then had another relationship in it.
        pub const Store = sharded_store.ShardedStore(K, *V);
        pub const GetOrPutResult = struct { value_ptr: *V, found_existing: bool };
        pub const KV = struct { key: K, value: V };
        pub const Iterator = struct {
            pub const Entry = struct { key_ptr: *K, value_ptr: *V };

            inner: Store.Iterator,

            pub fn next(self: *Iterator) ?Entry {
                const entry = self.inner.next() orelse return null;
                return .{ .key_ptr = entry.key_ptr, .value_ptr = entry.value_ptr.* };
            }
        };
        pub const KeyIterator = Store.KeyIterator;

        /// Caller-supplied per-value free function (custom for `Node`).
        pub const FreeFn = *const fn (allocator: std.mem.Allocator, value: *V) void;
        /// Caller-supplied hydrate-on-miss callback. Returns a freshly-built `V`
        /// (its heap owned by the cache) rebuilt from the durable engine, or
        /// null if the id does not exist there.
        pub const HydrateFn = *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, key: K) anyerror!?V;

        pub const Options = struct {
            /// Max resident entries. 0 = unbounded (legacy mirror behaviour).
            cap: usize,
            free_fn: FreeFn,
            /// Optional — when null, `getOrHydrate` behaves like `getPtr`
            /// (no rehydration; used by isolated tests / pre-adapter startup).
            hydrate_fn: ?HydrateFn = null,
            hydrate_ctx: ?*anyopaque = null,
        };

        /// Per-shard eviction state. The cache is partitioned by the SAME
        /// `shardIndex(key)` as the backing `ShardedStore`, so a `put(key)`
        /// evicts ONLY within `shardIndex(key)`'s shard. The consumer holds that
        /// shard's lock EXCLUSIVE around the write (geode: ManagedGraph
        /// `shard_locks[idx]`), so eviction's map mutation is serialised against
        /// concurrent point reads of the same shard exactly like a normal insert
        /// — eviction adds no new cross-shard race.
        const Shard = struct {
            /// FIFO insertion-order queue of this shard's keys. A key may appear
            /// stale (already removed/re-inserted); eviction validates residence
            /// before unlinking, so stale entries are skipped cheaply.
            fifo: std.Deque(K) = .empty,
            /// Values unlinked from the map but not yet freed (reclaim phase).
            retired: std.ArrayList(*V) = .empty,
            /// Keys a write works on, with how many pins each has.
            pins: std.AutoHashMapUnmanaged(K, u32) = .empty,
            /// Keys being rebuilt from the engine, with the writes since.
            hydrating: std.AutoHashMapUnmanaged(K, struct { running: u32 = 0, writes: u32 = 0 }) = .empty,
            /// PHASE 4 (edge-engine-direct): per-shard structural RwLock guarding
            /// the backing AutoHashMap partition against the resize/move race.
            ///
            /// THE RACE this closes (root-caused via the torn-read test): the
            /// bounded EDGE-BODY cache is written (`put`) under the writer's
            /// SOURCE/TARGET node shard locks — but an edge's public id is a
            /// UUIDv7 (`generateTimeBasedId`), so `shardIndex(edge_id)` is
            /// UNRELATED to those node shards. The `put` therefore mutates (and
            /// on growth RESIZES) the edge cache's AutoHashMap partition with NO
            /// lock excluding a concurrent SHARED reader's `getPtr` lookup —
            /// AutoHashMap lookup racing an insert-resize is UB (returns null for
            /// a present key → the traverse undercounts → the torn-read
            /// monotonicity assertion fails; at worst a dangling probe). The
            /// caller's node-shard lock cannot serialise this because it is the
            /// WRONG shard. This RwLock makes every map op on a shard atomic
            /// w.r.t. that shard's resize, regardless of which external lock the
            /// caller holds: point reads take it SHARED, structural writes
            /// (getOrPut/insert/evict/remove) take it EXCLUSIVE. It is a LEAF lock
            /// (held only across the AutoHashMap call), so it adds no ordering
            /// constraint against the graph rwlock or the engine shard locks.
            map_lock: std.Io.RwLock = std.Io.RwLock.init,
        };

        inline fn io() std.Io {
            return std.Io.Threaded.global_single_threaded.io();
        }

        allocator: std.mem.Allocator,
        store: Store,
        /// Effective TOTAL cap currently in force (0 = unbounded). Forced to 0
        /// while no hydrate hook is installed (see init / setHydrate).
        cap: usize,
        /// Cap requested by config, applied once a hydrate hook is installed.
        requested_cap: usize,
        free_fn: FreeFn,
        hydrate_fn: ?HydrateFn,
        hydrate_ctx: ?*anyopaque,

        shards: [SHARD_COUNT]Shard,

        // Observability counters (monotonic; read for metrics/tests).
        evictions_total: u64 = 0,
        hydrations_total: u64 = 0,
        reclaimed_total: u64 = 0,

        pub fn init(allocator: std.mem.Allocator, opts: Options) !Self {
            // SAFETY: eviction is only correct when evicted entries can be
            // rebuilt. Without a hydrate callback an evicted node would be lost,
            // so a cache with no hydrate_fn is forced UNBOUNDED regardless of
            // the requested cap. The consumer enables bounding by installing the
            // hydrate hook (setHydrate) once the durable engine is available.
            const effective_cap: usize = if (opts.hydrate_fn == null) 0 else opts.cap;
            return .{
                .allocator = allocator,
                .store = try Store.init(allocator),
                .cap = effective_cap,
                .requested_cap = opts.cap,
                .free_fn = opts.free_fn,
                .hydrate_fn = opts.hydrate_fn,
                .hydrate_ctx = opts.hydrate_ctx,
                .shards = [_]Shard{.{}} ** SHARD_COUNT,
            };
        }

        /// Per-shard resident cap (ceil(cap / SHARD_COUNT)). 0 = unbounded.
        inline fn perShardCap(self: *const Self) usize {
            if (self.cap == 0) return 0;
            return (self.cap + SHARD_COUNT - 1) / SHARD_COUNT;
        }

        pub fn deinit(self: *Self) void {
            // Free retired values first, then every resident value.
            self.reclaimRetired();
            var it = self.store.iterator();
            while (it.next()) |entry| self.freeBox(entry.value_ptr.*);
            self.store.deinit();
            for (&self.shards) |*sh| {
                sh.fifo.deinit(self.allocator);
                sh.retired.deinit(self.allocator);
                sh.pins.deinit(self.allocator);
                sh.hydrating.deinit(self.allocator);
            }
        }

        fn freeBox(self: *Self, box: *V) void {
            self.free_fn(self.allocator, box);
            self.allocator.destroy(box);
        }

        /// Take `key` out of the map, and the value out of its box.
        fn takeOut(self: *Self, key: K) ?KV {
            self.noteWrittenLocked(key);
            const kv = self.store.fetchRemove(key) orelse return null;
            defer self.allocator.destroy(kv.value);
            return .{ .key = key, .value = kv.value.* };
        }

        fn getOrPutBox(self: *Self, key: K) !GetOrPutResult {
            if (self.store.getPtr(key)) |p| return .{ .value_ptr = p.*, .found_existing = true };
            const box = try self.allocator.create(V);
            errdefer self.allocator.destroy(box);
            try self.store.put(key, box);
            return .{ .value_ptr = box, .found_existing = false };
        }

        /// Number of entries currently resident in the map.
        pub fn residentCount(self: *const Self) usize {
            return self.store.count();
        }

        /// Alias for residentCount — mirrors `ShardedStore.count` so the cache
        /// can drop in for the old `GraphStore.nodes`.
        pub fn count(self: *const Self) usize {
            return self.store.count();
        }

        pub fn retiredCount(self: *const Self) usize {
            var total: usize = 0;
            for (&self.shards) |*sh| total += sh.retired.items.len;
            return total;
        }

        /// Install the hydrate-on-miss hook and activate the configured cap.
        /// Called by the consumer once the durable engine (storage adapter) is
        /// available, so eviction becomes safe (evicted entries can be rebuilt).
        /// Idempotent.
        pub fn setHydrate(self: *Self, hydrate_fn: HydrateFn, hydrate_ctx: *anyopaque) void {
            self.hydrate_fn = hydrate_fn;
            self.hydrate_ctx = hydrate_ctx;
            self.cap = self.requested_cap;
        }

        /// Rebuild the value of `key` for the caller, who owns it; the cache
        /// is neither read nor changed. Null without a hydrate function.
        pub fn rebuildBody(self: *const Self, key: K) !?V {
            const hydrate = self.hydrate_fn orelse return null;
            const ctx = self.hydrate_ctx orelse return null;
            return hydrate(ctx, self.allocator, key);
        }

        /// Current effective cap (0 = unbounded). For diagnostics/metrics.
        pub fn effectiveCap(self: *const Self) usize {
            return self.cap;
        }

        // ---- Read API (pure cache; no hydration) ----------------------------

        pub fn get(self: *const Self, key: K) ?V {
            defer testHook(&test_after_lookup, key);
            const idx = sharded_store.shardIndex(@as(u64, key));
            const sh: *Shard = @constCast(&self.shards[idx]);
            sh.map_lock.lockSharedUncancelable(io());
            defer sh.map_lock.unlockShared(io());
            return if (self.store.get(key)) |box| box.* else null;
        }

        pub fn getPtr(self: *const Self, key: K) ?*V {
            defer testHook(&test_after_lookup, key);
            const idx = sharded_store.shardIndex(@as(u64, key));
            const sh: *Shard = @constCast(&self.shards[idx]);
            sh.map_lock.lockSharedUncancelable(io());
            defer sh.map_lock.unlockShared(io());
            return self.store.get(key);
        }

        pub fn contains(self: *const Self, key: K) bool {
            defer testHook(&test_after_lookup, key);
            const idx = sharded_store.shardIndex(@as(u64, key));
            const sh: *Shard = @constCast(&self.shards[idx]);
            sh.map_lock.lockSharedUncancelable(io());
            defer sh.map_lock.unlockShared(io());
            return self.store.contains(key);
        }

        // ---- Read API with hydrate-on-miss ----------------------------------

        /// Cache hit → return the resident pointer. Miss → hydrate from the
        /// engine, insert (evicting if over cap), and return the pointer. Null
        /// only if the id exists in neither the cache nor the engine.
        ///
        /// NOTE: on a miss this MUTATES the cache (insert + maybe evict), so the
        /// caller must hold whatever lock serializes cache writes — NOT merely a
        /// shared read lock. geode routes shared-lock read sites that may miss
        /// through this only where it already holds (or can take) the write-side
        /// guarantee; pure shared readers use `getPtr` and tolerate a null on a
        /// not-yet-hydrated id (then retry under the write path).
        pub fn getOrHydratePtr(self: *Self, key: K) !?*V {
            defer testHook(&test_after_lookup, key);
            const idx = sharded_store.shardIndex(@as(u64, key));
            // Fast path: resident hit. Take the per-shard map lock SHARED so the
            // AutoHashMap lookup cannot race a concurrent insert-resize on this
            // shard (the edge-body torn-read race).
            {
                self.shards[idx].map_lock.lockSharedUncancelable(io());
                defer self.shards[idx].map_lock.unlockShared(io());
                if (self.store.get(key)) |p| return p;
            }
            // SONNY-1330: a miss from a parallel-UNION arm thread must NOT
            // insert/evict — see the READ-ONLY HYDRATION MODE note above.
            if (t_read_only_depth > 0) return declineHydration();
            return self.hydrateMiss(key, false);
        }

        /// By-value variant of `getOrHydratePtr`. CONCURRENCY-SAFE for readers
        /// that race a writer's insert/resize on this shard: the resident-hit COPY
        /// is taken while the per-shard map lock is held SHARED, so the value is
        /// snapshotted atomically w.r.t. a concurrent resize that would MOVE the
        /// in-map value storage. (The returned V's sub-slices, if any, point into
        /// cache-owned heap freed only at the grace window, so they stay valid for
        /// the caller's read span.) Use this — not `getOrHydratePtr` — on any read
        /// path that runs concurrently with shard-locked writers.
        pub fn getOrHydrate(self: *Self, key: K) !?V {
            defer testHook(&test_after_lookup, key);
            const idx = sharded_store.shardIndex(@as(u64, key));
            {
                self.shards[idx].map_lock.lockSharedUncancelable(io());
                defer self.shards[idx].map_lock.unlockShared(io());
                if (self.store.get(key)) |p| return p.*; // copy under SHARED
            }
            // SONNY-1330: same rule for the by-value variant — its miss path
            // inserts into the shard map exactly like `getOrHydratePtr`.
            if (t_read_only_depth > 0) return declineHydration();
            return ((try self.hydrateMiss(key, false)) orelse return null).*;
        }

        /// Rebuild `key` from the engine, outside every lock (slow, and the
        /// callback must not re-enter this cache), and insert it. A value that
        /// a write may have overtaken since is not kept as the key's: the
        /// caller gets it, and the retire list owns it. `writer`: the caller
        /// holds the pin itself, before its first engine write.
        fn hydrateMiss(self: *Self, key: K, writer: bool) !?*V {
            const hydrate = self.hydrate_fn orelse return null;
            const ctx = self.hydrate_ctx orelse return null;
            const sh = &self.shards[sharded_store.shardIndex(@as(u64, key))];
            while (true) {
                const writes_before = before: {
                    sh.map_lock.lockUncancelable(io());
                    defer sh.map_lock.unlock(io());
                    if (self.store.get(key)) |p| return p;
                    const gop = try sh.hydrating.getOrPut(self.allocator, key);
                    if (!gop.found_existing) gop.value_ptr.* = .{};
                    gop.value_ptr.running += 1;
                    break :before gop.value_ptr.writes;
                };
                const built = hydrate(ctx, self.allocator, key);
                testHook(&test_after_build, key);

                sh.map_lock.lockUncancelable(io());
                defer sh.map_lock.unlock(io());
                const state = sh.hydrating.getPtr(key).?;
                const overtaken = state.writes != writes_before;
                state.running -= 1;
                if (state.running == 0) _ = sh.hydrating.remove(key);

                var value = (try built) orelse return null;
                errdefer self.free_fn(self.allocator, &value);
                if (self.store.get(key)) |p| {
                    self.free_fn(self.allocator, &value);
                    return p;
                }
                if (writer and overtaken) {
                    self.free_fn(self.allocator, &value);
                    continue;
                }
                if (overtaken or (!writer and sh.pins.contains(key))) {
                    try sh.retired.ensureUnusedCapacity(self.allocator, 1);
                    const box = try self.allocator.create(V);
                    box.* = value;
                    sh.retired.appendAssumeCapacity(box);
                    return box;
                }
                try self.insertEvicting(key, value);
                self.hydrations_total += 1;
                return self.store.get(key);
            }
        }

        // ---- Pins -----------------------------------------------------------

        // CANARY: REQ=REQ-NODE-CACHE-WRITE-PIN; FEATURE="BoundedNodeMirror"; ASPECT=WritePins; STATUS=TESTED; TEST=tests/test_audit_node_cache_eviction.zig; OWNER=storage; UPDATED=2026-12-23
        /// A write's hold on the entry it changes: from before its first
        /// engine write to after its last in-memory one. The entry is resident
        /// and is not evicted: a graph's lock keeps out that graph's writers,
        /// not the inserts of others, which share the shard.
        pub const Pin = struct {
            cache: *Self,
            key: K,
            ptr: *V,

            pub fn release(self: Pin) void {
                self.cache.unpinKey(self.key);
            }
        };

        /// Null when `key` exists in neither the cache nor the engine.
        pub fn pin(self: *Self, key: K) !?Pin {
            defer testHook(&test_after_lookup, key);
            if (t_read_only_depth > 0) return declineHydration();
            {
                self.lockShardExclusive(key);
                defer self.unlockShardExclusive(key);
                try self.pinLocked(key);
                if (self.store.get(key)) |ptr| return .{ .cache = self, .key = key, .ptr = ptr };
            }
            errdefer self.unpinKey(key);
            if (try self.hydrateMiss(key, true)) |ptr| return .{ .cache = self, .key = key, .ptr = ptr };
            self.unpinKey(key);
            return null;
        }

        /// `pin` without the entry: for a key about to be inserted, or one
        /// that is changed only if it is resident.
        pub fn pinKey(self: *Self, key: K) !void {
            self.lockShardExclusive(key);
            defer self.unlockShardExclusive(key);
            try self.pinLocked(key);
        }

        fn pinLocked(self: *Self, key: K) !void {
            const gop = try self.shards[sharded_store.shardIndex(@as(u64, key))].pins.getOrPut(self.allocator, key);
            gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
        }

        pub fn unpinKey(self: *Self, key: K) void {
            self.lockShardExclusive(key);
            defer self.unlockShardExclusive(key);
            const pins = &self.shards[sharded_store.shardIndex(@as(u64, key))].pins;
            const count_ptr = pins.getPtr(key).?;
            count_ptr.* -= 1;
            if (count_ptr.* == 0) _ = pins.remove(key);
            self.noteWrittenLocked(key);
        }

        /// The engine's `key` changed: a rebuild that began before is not to
        /// be cached. The caller holds `key`'s shard lock exclusively.
        pub fn noteWrittenLocked(self: *Self, key: K) void {
            if (self.shards[sharded_store.shardIndex(@as(u64, key))].hydrating.getPtr(key)) |state| state.writes +%= 1;
        }

        // ---- Write API ------------------------------------------------------

        /// Insert/overwrite. Self-bounding: if inserting a NEW key pushes the
        /// resident set past `cap`, cold entries are evicted (unlinked + retired)
        /// to make room. An overwrite of an existing key frees the OLD value via
        /// the retire list (its heap may still be referenced by a reader).
        ///
        /// OWNERSHIP (SONNY-6268):
        ///   * success: the cache owns `value` (frees it via `free_fn` when it
        ///     is overwritten, evicted, removed or the cache is torn down);
        ///   * error: NOTHING changed (map, FIFO, retire lists, counters) and
        ///     the CALLER still owns `value` and must free it. The cache never
        ///     frees a value it did not store.
        ///   * evictions this put triggers only unlink and RETIRE their victims
        ///     (freed at the next grace-point reclaim), never free them inline,
        ///     and never touch `key`'s new entry; a pointer the caller holds
        ///     into another resident value stays valid until that reclaim.
        pub fn put(self: *Self, key: K, value: V) !void {
            defer testHook(&test_after_lookup, key);
            const idx = sharded_store.shardIndex(@as(u64, key));
            self.shards[idx].map_lock.lockUncancelable(io());
            defer self.shards[idx].map_lock.unlock(io());
            try self.insertEvicting(key, value);
            self.noteWrittenLocked(key);
        }

        /// Mirror of `ShardedStore.getOrPut`. The caller writes
        /// `result.value_ptr.*`. When this creates a NEW entry the caller is
        /// responsible for recording it for eviction via `noteInserted(key)`
        /// (we cannot evict mid-getOrPut because the value isn't written yet).
        pub fn getOrPut(self: *Self, key: K) !GetOrPutResult {
            return self.getOrPutBox(key);
        }

        /// Record that `key` was just inserted via `getOrPut` so it participates
        /// in eviction, then evict its shard down to cap if needed. Safe to call
        /// for an existing key (it just refreshes FIFO position).
        ///
        /// SONNY-6268: on error nothing changed (the key is not queued, nothing
        /// was evicted); the caller's `getOrPut` entry stays as it wrote it,
        /// and the caller removes it (`fetchRemove`) if it gives up the insert.
        pub fn noteInserted(self: *Self, key: K) !void {
            const idx = sharded_store.shardIndex(@as(u64, key));
            const sh = &self.shards[idx];
            try sh.fifo.ensureUnusedCapacity(self.allocator, 1);
            const per_shard = self.perShardCap();
            const len = self.store.shardLen(idx);
            if (per_shard != 0 and len > per_shard) {
                try sh.retired.ensureUnusedCapacity(self.allocator, len - per_shard);
            }
            sh.fifo.pushBackAssumeCapacity(key);
            self.evictShardToCapAssumeCapacity(idx, key);
        }

        /// Remove `key`. The removed value is retired (freed at the next
        /// `reclaimRetired`), never freed inline, to protect outstanding
        /// pointers.
        pub fn remove(self: *Self, key: K) void {
            const idx = sharded_store.shardIndex(@as(u64, key));
            self.shards[idx].map_lock.lockUncancelable(io());
            defer self.shards[idx].map_lock.unlock(io());
            self.noteWrittenLocked(key);
            if (self.store.fetchRemove(key)) |kv| {
                self.shards[idx].retired.append(self.allocator, kv.value) catch {
                    // OOM on the retire list: fall back to inline free. This is
                    // only reached under memory pressure; the caller holds the
                    // exclusive write path for `remove`, so no shared reader is
                    // mid-use of this specific entry on THIS thread's op.
                    self.freeBox(kv.value);
                };
            }
        }

        /// SONNY-3233 (round 15, F5): `remove` for a caller that already holds
        /// `key`'s shard lock exclusively (`lockShardExclusive`).
        pub fn removeLocked(self: *Self, key: K) void {
            const idx = sharded_store.shardIndex(@as(u64, key));
            self.noteWrittenLocked(key);
            if (self.store.fetchRemove(key)) |kv| {
                self.shards[idx].retired.append(self.allocator, kv.value) catch {
                    self.freeBox(kv.value);
                };
            }
        }

        /// SONNY-3233 (round 15, F5): `getOrPut` and `noteInserted` for a
        /// caller that holds `key`'s shard lock exclusively.
        pub fn getOrPutLocked(self: *Self, key: K) !GetOrPutResult {
            return self.getOrPutBox(key);
        }

        /// Mirror of `ShardedStore.fetchRemove` for callers that must inspect
        /// the removed value (e.g. to free sub-objects themselves). The caller
        /// then owns the value and must free it; it is NOT retired here.
        pub fn fetchRemove(self: *Self, key: K) ?KV {
            const idx = sharded_store.shardIndex(@as(u64, key));
            self.shards[idx].map_lock.lockUncancelable(io());
            defer self.shards[idx].map_lock.unlock(io());
            return self.takeOut(key);
        }

        /// `fetchRemove` for a caller that holds `key`'s shard lock exclusively.
        pub fn fetchRemoveLocked(self: *Self, key: K) ?KV {
            return self.takeOut(key);
        }

        /// Unlink `key` from the map WITHOUT retiring or freeing its value. For
        /// callers that have ALREADY freed (or will free) the value's heap
        /// themselves — e.g. the explicit delete path, which frees inline under
        /// the exclusive write lock exactly as the pre-cache mirror did. Using
        /// `remove` there would double-free (retire + caller free). Returns true
        /// if an entry was present. A stale FIFO entry, if any, is skipped at
        /// eviction time.
        pub fn unlink(self: *Self, key: K) bool {
            const idx = sharded_store.shardIndex(@as(u64, key));
            self.shards[idx].map_lock.lockUncancelable(io());
            defer self.shards[idx].map_lock.unlock(io());
            return self.takeOut(key) != null;
        }

        // CANARY: REQ=REQ-SONNY-3233-CACHE-LOCKING; FEATURE="BoundedNodeCache"; ASPECT=ShardLockedReservation; STATUS=TESTED; TEST=tests/test_sonny3233_cache_graph_locking.zig; OWNER=storage; UPDATED=2026-09-28
        /// SONNY-3233 (round 15, F3): each shard's reservation under that
        /// shard's `map_lock`, exclusive. `Store.ensureTotalCapacity` grows
        /// every shard's map, and the map is every graph's: a batch CREATE
        /// (or a hydration) of one graph resized a shard while a single
        /// CREATE of another graph inserted into it, and the insert panicked
        /// (`insertEvicting`) within seconds in ReleaseSafe (the review's F3).
        pub fn ensureTotalCapacity(self: *Self, total_capacity: u32) !void {
            // Cap the pre-reservation at the resident cap so a huge ingest hint
            // doesn't pre-allocate the very table we're trying to bound.
            const want: u32 = if (self.cap == 0)
                total_capacity
            else
                @min(total_capacity, @as(u32, @intCast(@min(self.cap, std.math.maxInt(u32)))));
            const per_shard: u32 = @intCast((@as(u64, want) + SHARD_COUNT - 1) / SHARD_COUNT);
            for (&self.store.shards, &self.shards) |*map, *sh| {
                sh.map_lock.lockUncancelable(io());
                defer sh.map_lock.unlock(io());
                try map.ensureTotalCapacity(per_shard);
            }
        }

        /// SONNY-3233 (round 15, F3): as `ensureTotalCapacity`, each shard's
        /// reservation under its `map_lock`, exclusive.
        pub fn ensureUnusedCapacity(self: *Self, additional: u32) !void {
            const want: u32 = if (self.cap == 0)
                additional
            else
                @min(additional, @as(u32, @intCast(@min(self.cap, std.math.maxInt(u32)))));
            const per_shard: u32 = @intCast((@as(u64, want) + SHARD_COUNT - 1) / SHARD_COUNT);
            for (&self.store.shards, &self.shards) |*map, *sh| {
                sh.map_lock.lockUncancelable(io());
                defer sh.map_lock.unlock(io());
                try map.ensureUnusedCapacity(per_shard);
            }
        }

        /// Clear all resident entries (freeing their values) and every shard's
        /// retire list + FIFO. Used by snapshot-restore / reset paths.
        pub fn clearRetainingCapacity(self: *Self) void {
            // CANARY: REQ=REQ-SONNY-3317-CACHE-CLEAR-LOCKED; FEATURE="BoundedNodeCache"; ASPECT=ClearUnderShardLocks; STATUS=TESTED; TEST=tests/test_sonny3317_round15_minors.zig; OWNER=storage; UPDATED=2026-09-28
            // SONNY-3317 (round 16, M7; pre-existing): every shard's map lock,
            // exclusively, in shard order, across the clear. A reload or a
            // Raft snapshot install (`GraphStore.clearNodes`) freed every
            // entry while a reader of any graph could be walking a shard.
            for (&self.shards) |*sh| sh.map_lock.lockUncancelable(io());
            defer for (&self.shards) |*sh| sh.map_lock.unlock(io());
            self.reclaimRetired();
            var it = self.store.iterator();
            while (it.next()) |entry| self.freeBox(entry.value_ptr.*);
            self.store.clearRetainingCapacity();
            for (&self.shards) |*sh| {
                while (sh.fifo.popFront()) |_| {}
            }
        }

        // ---- Iteration ------------------------------------------------------

        /// Iterate resident entries. NOTE: this visits only what is currently
        /// resident — NOT every node in the engine. Callers that need every
        /// node must stream from the engine instead.
        pub fn iterator(self: *const Self) Iterator {
            return .{ .inner = self.store.iterator() };
        }

        pub fn keyIterator(self: *const Self) KeyIterator {
            return self.store.keyIterator();
        }

        // CANARY: REQ=REQ-SONNY-3180-IDMAP-CONTENTS; FEATURE="BoundedNodeCache"; ASPECT=LockedResidentWalk; STATUS=TESTED; TEST=tests/test_sonny3180_idmap_contents_race.zig; OWNER=storage; UPDATED=2026-09-28
        /// SONNY-3180 (round 15, F2): visit every resident entry, holding each
        /// shard's `map_lock` SHARED across that shard's visit, so a writer
        /// (of any graph: the map is every graph's) cannot grow or move the
        /// shard, or change an entry in place (its `lockShardExclusive`),
        /// under the walk. `visit(context, key, value)` must not call back into
        /// this cache (the lock is not re-entrant) and must copy what it keeps.
        pub fn forEachResident(self: *const Self, context: anytype, comptime visit: anytype) !void {
            for (0..SHARD_COUNT) |idx| {
                const sh: *Shard = @constCast(&self.shards[idx]);
                sh.map_lock.lockSharedUncancelable(io());
                defer sh.map_lock.unlockShared(io());
                var it = self.store.shards[idx].iterator();
                while (it.next()) |entry| try visit(context, entry.key_ptr.*, entry.value_ptr.*);
            }
        }

        /// Snapshot every resident KEY into a caller-owned slice, holding each
        /// shard's `map_lock` SHARED for the duration of that shard's traversal.
        ///
        /// ENG-3954 / #874: `iterator()` / `keyIterator()` take NO lock, so a
        /// scan that walks them races a concurrent insert-resize of the backing
        /// AutoHashMap partition (UB: skipped keys, dangling probes) — the same
        /// class of defect the per-shard `map_lock` was added to close for the
        /// point-read API. Whole-store scans must snapshot ids here and then
        /// re-read each entry through the locked by-value accessors (`get` /
        /// `getOrHydrate`) instead of holding iterator-derived pointers.
        ///
        /// Only KEYS escape the lock: keys are plain integers, so nothing in the
        /// result can dangle. An id removed between the snapshot and the re-read
        /// simply resolves to null and is skipped by the caller.
        /// CANARY: REQ=REQ-CONCURRENCY-KNN-SCAN-RACE; FEATURE="KnnScanRaceSafety"; ASPECT=LockedKeySnapshot; STATUS=TESTED; TEST=tests/test_knn_scan_race.zig; OWNER=storage; UPDATED=2026-08-28
        pub fn snapshotKeys(self: *const Self, allocator: std.mem.Allocator) ![]K {
            var out = std.ArrayList(K).empty;
            errdefer out.deinit(allocator);
            const store_ptr: *Store = @constCast(&self.store);
            for (0..SHARD_COUNT) |idx| {
                const sh: *Shard = @constCast(&self.shards[idx]);
                sh.map_lock.lockSharedUncancelable(io());
                defer sh.map_lock.unlockShared(io());
                try out.ensureUnusedCapacity(allocator, store_ptr.shardLen(idx));
                var it = store_ptr.shards[idx].keyIterator();
                while (it.next()) |k| out.appendAssumeCapacity(k.*);
            }
            return out.toOwnedSlice(allocator);
        }

        // ---- Grace-point reclamation ----------------------------------------

        /// Free every retired value across all shards. MUST be called only at a
        /// grace boundary where no reader can hold a pointer to ANY retired value
        /// (geode: a GLOBAL exclusive window, or deinit). For the per-graph
        /// checkpoint window use `reclaimRetiredWhere` so only the checkpointed
        /// graph's nodes — whose readers the per-graph exclusive lock drained —
        /// are freed.
        pub fn reclaimRetired(self: *Self) void {
            for (&self.shards) |*sh| {
                if (sh.retired.items.len == 0) continue;
                for (sh.retired.items) |v| self.freeBox(v);
                self.reclaimed_total += sh.retired.items.len;
                sh.retired.clearRetainingCapacity();
            }
        }

        pub const RetirePredicate = *const fn (ctx: *anyopaque, value: *const V) bool;

        /// Free only the retired values for which `pred` returns true, compacting
        /// each shard's retire list in place. Used at the per-graph EXCLUSIVE
        /// checkpoint window: the predicate matches the checkpointed graph, so
        /// only nodes whose readers that lock drained are freed; nodes of other
        /// graphs stay retired until their own grace window. Safe: a non-matching
        /// entry is neither freed nor moved out of the retire list.
        ///
        /// LOCKING (14.27M SEGV fix, bomb #2b): each shard's `map_lock` is held
        /// across that shard's compaction. The retire lists are GLOBAL across
        /// graphs, so a writer of a DIFFERENT graph (put/evict/remove under its
        /// shard's map_lock) can append retirees concurrently with a checkpoint
        /// reclaiming graph A — an unlocked iterate-and-compact raced those
        /// appends (ArrayList realloc => dangling element reads). The caller's
        /// per-graph rwlock only quiesces ONE graph's readers, never the list.
        pub fn reclaimRetiredWhere(self: *Self, ctx: *anyopaque, pred: RetirePredicate) void {
            for (&self.shards) |*sh| {
                sh.map_lock.lockUncancelable(io());
                defer sh.map_lock.unlock(io());
                if (sh.retired.items.len == 0) continue;
                var w: usize = 0;
                for (sh.retired.items) |v| {
                    if (pred(ctx, v)) {
                        self.freeBox(v);
                        self.reclaimed_total += 1;
                    } else {
                        // keep: compact toward the front
                        sh.retired.items[w] = v;
                        w += 1;
                    }
                }
                sh.retired.shrinkRetainingCapacity(w);
            }
        }

        /// Retire a RAW value (not tied to a key removal) onto the grace list so
        /// it is freed at the next `reclaimRetired`/`reclaimRetiredWhere` instead
        /// of inline. Used by the in-place-grow safety path: when a RESIDENT
        /// value's heap is replaced under the exclusive write lock but a concurrent
        /// SHARED reader may still hold a pointer/slice into the OLD heap (e.g. an
        /// adjacency id-list backing array that must grow), the caller swaps in a
        /// fresh copy and hands the OLD value here. `idx_key` selects the shard
        /// retire list (use the same key the value is stored under, so the
        /// per-graph reclaim predicate scans it in the right shard). On OOM the
        /// caller must NOT inline-free (a reader may hold it) — this returns the
        /// error so the caller can fall back to NOT growing (keep the old buffer).
        pub fn retireValue(self: *Self, idx_key: K, value: V) !void {
            const idx = sharded_store.shardIndex(@as(u64, idx_key));
            const box = try self.allocator.create(V);
            errdefer self.allocator.destroy(box);
            box.* = value;
            try self.shards[idx].retired.append(self.allocator, box);
        }

        /// Take the per-shard map lock EXCLUSIVE for `key`'s shard. For callers
        /// that look up a RESIDENT entry and then MUTATE it in place (e.g. the
        /// borrowed-slice-safe adjacency append): holding this across the lookup +
        /// mutation excludes both a concurrent SHARED reader's lookup and a
        /// concurrent resize that could MOVE the entry. Must be released via
        /// `unlockShardExclusive`. Re-entrant cache calls are NOT permitted while
        /// held (use the bare `store`/`getPtrUnlocked`).
        pub fn lockShardExclusive(self: *Self, key: K) void {
            const idx = sharded_store.shardIndex(@as(u64, key));
            self.shards[idx].map_lock.lockUncancelable(io());
        }

        pub fn unlockShardExclusive(self: *Self, key: K) void {
            const idx = sharded_store.shardIndex(@as(u64, key));
            self.shards[idx].map_lock.unlock(io());
        }

        /// SHARED counterpart of `lockShardExclusive` (ENG-3954 / #874).
        ///
        /// `get` / `getPtr` release the shard lock before they return, so they
        /// make only the MAP LOOKUP atomic — they do NOT protect the value's
        /// interior for the caller's read span. A resident node's
        /// `CompactPropertyMap.getOrPut` reallocs-and-FREES its `entries` slice
        /// inline on every new key, so a scan that dereferences the value after
        /// the lookup faults inside `CompactPropertyMap.search`. Readers that
        /// dereference a resident value (rather than just copying the struct)
        /// must hold this across the whole access; the in-place mutators hold
        /// `lockShardExclusive` across theirs. Same leaf-lock contract: no
        /// re-entrant cache calls while held — use `getPtrUnlocked`.
        /// CANARY: REQ=REQ-CONCURRENCY-KNN-SCAN-RACE; FEATURE="KnnScanRaceSafety"; ASPECT=ShardSharedRead; STATUS=TESTED; TEST=tests/test_knn_scan_race.zig; OWNER=storage; UPDATED=2026-08-28
        pub fn lockShardShared(self: *Self, key: K) void {
            const idx = sharded_store.shardIndex(@as(u64, key));
            self.shards[idx].map_lock.lockSharedUncancelable(io());
        }

        pub fn unlockShardShared(self: *Self, key: K) void {
            const idx = sharded_store.shardIndex(@as(u64, key));
            self.shards[idx].map_lock.unlockShared(io());
        }

        /// Bare resident lookup WITHOUT taking the map lock — for callers that
        /// already hold the shard lock (via `lockShardExclusive`).
        pub fn getPtrUnlocked(self: *const Self, key: K) ?*V {
            return self.store.get(key);
        }

        // ---- Internals ------------------------------------------------------

        /// SONNY-6268: failure-atomic. Every allocation the insert can need
        /// (the map slot, the FIFO slot, retire-list room for the old value
        /// or for the evictions this insert triggers) is reserved first; the
        /// commit after it cannot fail. On error nothing changed and the
        /// caller still owns `value` (see `put`). Before, a failed FIFO append
        /// freed `value` here while the caller's own error path freed it
        /// again, and a failed eviction append left the new entry inserted
        /// behind an error (the caller then freed a value the map held).
        fn insertEvicting(self: *Self, key: K, value: V) !void {
            const idx = sharded_store.shardIndex(@as(u64, key));
            const sh = &self.shards[idx];
            const map = &self.store.shards[idx];
            // Room for: the slot, its FIFO entry, and on the retire list the
            // overwritten value or every eviction this insert triggers. All
            // amortised (the containers keep their capacity).
            try map.ensureUnusedCapacity(1);
            try sh.fifo.ensureUnusedCapacity(self.allocator, 1);
            const per_shard = self.perShardCap();
            const len_after = map.count() + 1;
            const evictions = if (per_shard != 0 and len_after > per_shard) len_after - per_shard else 0;
            try sh.retired.ensureUnusedCapacity(self.allocator, @max(evictions, 1));
            const box = try self.allocator.create(V);
            box.* = value;
            // Commit: nothing below can fail.
            const gop = map.getOrPutAssumeCapacity(key);
            if (gop.found_existing) {
                // Overwrite: retire the OLD value (a reader may hold a pointer
                // to it) and store the new one. Don't re-queue in FIFO — the key
                // is already tracked.
                sh.retired.appendAssumeCapacity(gop.value_ptr.*);
                gop.value_ptr.* = box;
                return;
            }
            gop.value_ptr.* = box;
            sh.fifo.pushBackAssumeCapacity(key);
            self.evictShardToCapAssumeCapacity(idx, key);
        }

        /// Evict (unlink + retire) cold entries from shard `idx` until that
        /// shard's resident count <= the per-shard cap. cap==0 disables
        /// eviction. SAFETY: only mutates shard `idx`'s map partition, FIFO, and
        /// retire list — the consumer holds shard `idx`'s lock EXCLUSIVE, so this
        /// never touches a partition another thread could be reading.
        ///
        /// SONNY-6268: the caller reserved retire-list room for every eviction,
        /// so nothing here can fail. (An unreserved append that failed after
        /// `fetchRemove` lost the victim: unlinked, never retired, never freed.)
        ///
        /// A pinned key stays, so a shard can be over its cap until the next
        /// insert after the pin.
        ///
        /// SONNY-6567 (2): `keep` (the key just inserted) is never evicted. A
        /// key `remove`d and inserted again (an undo restoring a deleted
        /// node) leaves a stale FIFO entry ahead of its new one; popping it
        /// evicted the live key, and when that happened during the key's own
        /// insert, `getOrHydratePtr` returned null: an existing body read as
        /// absent. Its entry goes back to the end instead (the pass is bounded
        /// by the queue's length, so a shard of stale entries cannot spin).
        fn evictShardToCapAssumeCapacity(self: *Self, idx: usize, keep: K) void {
            const per_shard = self.perShardCap();
            if (per_shard == 0) return;
            var budget = self.shards[idx].fifo.len;
            while (self.store.shardLen(idx) > per_shard and budget > 0) : (budget -= 1) {
                const victim_key = self.shards[idx].fifo.popFront() orelse return;
                if (victim_key == keep or self.shards[idx].pins.contains(victim_key)) {
                    self.shards[idx].fifo.pushBackAssumeCapacity(victim_key);
                    continue;
                }
                if (self.store.fetchRemove(victim_key)) |kv| {
                    self.shards[idx].retired.appendAssumeCapacity(kv.value);
                    self.evictions_total += 1;
                }
                // else: stale FIFO entry (already removed/overwritten) — skip.
            }
        }
    };
}

// ============================================================================
// Inline unit tests (the comprehensive suite is tests/test_bounded_node_cache.zig)
// ============================================================================

test "node_cache: SHARD_COUNT re-exported" {
    try std.testing.expect(SHARD_COUNT >= 1);
}
