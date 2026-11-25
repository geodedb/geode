# Edge-Ingest Architecture: Engine-Direct Adjacency + Low-Contention Apply

**Status:** DESIGN ONLY (no implementation). Read-only investigation complete.
**Date:** 2026-06-24
**Repos investigated (read-only):**
- geode `main` @ `830c0c45`
- graph-storage `0.2.7` vendored at `geode/zig-pkg/graph_storage-0.2.7-9UyJS5_cEgBtBmM4JoKt7_JO1IiG8QCbx-GgrqBWt-A-/src/`

**Mindset:** evidence over guesses. Every architectural claim below is cited `file:line`. Where the prompt's diagnosis was imprecise, it is **corrected** with code evidence (this materially shrinks part of the fix and re-points the rest).

---

## TL;DR (what changed vs. the brief)

1. **Adjacency is ALREADY engine-backed and evictable.** graph-storage has a complete, durable, page/buffer-pool-backed adjacency store (`adj_store.zig`, `edge.zig`) with WAL logging and recovery. geode writes to it on every edge create via the vtable. The durability/on-disk design work is essentially **already done** — we do not need to invent a new on-disk adjacency format.

2. **The unbounded-RSS driver for edges is NOT node hydration in the apply.** It is geode's **fully-resident, unbounded mirror** of edges and adjacency in `GraphStore`: `edges`, `outgoing_edges`, `incoming_edges`, `edge_type_index` (all `ShardedStore`/`StringHashMap`, no cap). These are rebuilt in full from the engine on every startup. THIS is what forces the whole edge working set resident.

3. **The `getPtr` claim in the brief is literally wrong but morally right.** `store.nodes.getPtr(source_id)` in the apply inner (`graph_storage_adapter.zig:2564-2565`) is the **non-hydrating** cache `getPtr` (`node_cache.zig:202`) — it returns null on a miss, it does NOT materialize. The real full-node hydration is in the **endpoint-resolution phase** that runs *before* the apply: `lookupPublicNodeIdByLabelAndAllProps` → `store.getNodeProperty` → `nodes.getOrHydratePtr` → `materializeNodeFromEngine` (reads ALL properties of the candidate). The gdb stack (`materializeNodeFromEngine→getNodeProperty→PropertyChain.hasKey`) lands here. The fix for Problem #1 therefore targets **endpoint resolution**, not the apply's existence check.

4. **Problem #2 (shard-lock contention) is confirmed exactly as described** — and it is structural: the coordinator routes by `source_id` AND the apply takes the source's shard lock EXCLUSIVE AND the resident adjacency list for that source lives in that same shard. A popular parent serializes on one lock through all three.

---

## A. CURRENT ARCHITECTURE MAP

### A.0 The dual-store reality (this frames everything)

geode is disk-backed. Every node/edge is **dual-written**: once to the durable graph-storage engine (page/buffer-pool/WAL/checkpoint), and once to an **in-memory `GraphStore` mirror**. Nodes were un-bounded until the `BoundedNodeCache` (`node_cache.zig`) capped them with hydrate-on-miss. **Edges and adjacency were never bounded** — they remain a full resident mirror.

- Node header: `BoundedNodeCache(u64, Node)` — bounded, evictable (`graph_store.zig:460`, `:1136`, `:1296`).
- **Edges: `edges: sharded_store.ShardedStore(u64, Edge)` — UNBOUNDED, fully resident** (`graph_store.zig:1137`).
- **Outgoing adjacency: `outgoing_edges: ShardedStore(u64, std.ArrayList(u64))` — UNBOUNDED** (`graph_store.zig:1261`).
- **Incoming adjacency: `incoming_edges: ShardedStore(u64, std.ArrayList(u64))` — UNBOUNDED** (`graph_store.zig:1262`).
- **Edge-type postings: `edge_type_index: StringHashMap(ArrayList(u64))` — UNBOUNDED** (`graph_store.zig:1258`).

### A.1 How adjacency is stored TODAY

**Two layers, mirrored.**

**Layer 1 — Durable engine (graph-storage), page-backed + evictable.** This is the canonical store of record.
- On-disk edge record `EdgeEntry` is `extern struct { neighbor: u64, edge_id: u64, rel_type: u32, prop_head: u32 }` = **24 bytes** (`edge.zig:10-18`).
- A node's adjacency is a **singly-linked chain of edge blocks**, NOT CSR. Block header `EdgeBlockHeader` is `extern struct { next_block: u64, count: u16, kind: u8, _reserved: u8, payload_size: u16, checksum: u16 }` = **16 bytes** (`edge.zig:22-32`).
- Page layout: `[32B page header][16B EdgeBlockHeader][EdgeEntry × count][pad]`. Entries/block: `(page_size - 32 - 16) / 24` → 169 @ 4 KiB, 339 @ 8 KiB (`edge.zig:37-39`).
- The node record `NodeRec` holds adjacency **heads only** (PageIds), not the lists: `out_head: u64`, `in_head: u64` (plus `prop_head`, `label_head`, …) = 48 bytes (`node.zig:16-28`). Nodes are property/label-bearing; adjacency hangs off the heads.
- Outgoing and incoming lists are two separate files: `adj_out.store`, `adj_in.store` (`AdjStore.file_id`, `adj_store.zig:31-46`; also named in geode at `graph_storage_adapter.zig:51-52`).
- `AdjStore.addEdge(head_page, entry) -> PageId` is **O(1) head-insert** (insert into head block, allocate+chain a new head when full) (`adj_store.zig:53-116`).
- Iteration: `AdjStore.expand(head_page, rel_type_filter) -> AdjEdgeIterator` walks the chain, with an optional rel-type filter applied per entry (`adj_store.zig:155-214`). Exposed via engine `expandOut/expandIn/expandOutIter/expandInIter` (`engine.zig:818-862`) and the storage vtable (`interface.zig:121-206`).
- Per-node count: `AdjStore.edgeCount(head_page)` sums block counts (`adj_store.zig:254-274`).
- **Eviction**: every read/write goes through `BufferPool.pin/unpin`; pages are evicted by a CLOCK/second-chance policy bounded by pool capacity (`buffer_pool.zig:331-394` pin fast-path, `:644-675` unpin, `:1041-1088` evict). So **engine adjacency is already RAM-bounded and durable.**

**Layer 2 — geode resident mirror (the problem).** `outgoing_edges`/`incoming_edges` are `ArrayList(u64)` of edge ids per node, **fully resident, unbounded**, maintained by `addToAdjacencyIndex` on every create (`graph_store.zig:5641-5655`). Plus the full `Edge` struct (id, from, to, label, props, graph_name, tenant_id) is resident in `edges` (`graph_store.zig:5465-5475`).

### A.2 The exact edge-apply write path

Two entry points converge on `createEdge...`:

1. **Dispatcher** `executeBulkMatchMergeEdge` (`quic_connection_handler.zig:873-1023`):
   - **Phase 1 — endpoint resolution** under a SHARED read lock (`:939-940`): `adapter.lookupPublicNodeIdByLabelAndAllProps(...)` for source (`:949`) and target (`:953`). **THIS is the hydration hot path (Problem #1).**
   - **Phase 2 — apply**: either submit to the group-commit coordinator (`:972-992`) or call `adapter.bulkMergeEdgeWithIdsShardLocked` directly (`:993-1014`).

2. **Apply** `bulkMergeEdgeWithIdsShardLockedForTenant` (`graph_storage_adapter.zig:2497-2549`):
   - `exclusiveWaitingBackoff(mg)` to yield to a pending exclusive (`:2517`).
   - graph `rwlock` SHARED (`:2519`).
   - endpoint shard locks **EXCLUSIVE** in ascending order: one lock if co-resident (`:2534-2537`), else both `shard_locks[min]` + `shard_locks[max]` (`:2538-2548`).
   - Inner `bulkMergeEdgeInnerShardLocked` (`:2551-2599`):
     - **existence check** `store.nodes.getPtr(source_id)/getPtr(target_id)` (`:2564-2565`) — **non-hydrating** cache `getPtr` (`node_cache.zig:202`), returns null → orphan-skip. **It does NOT materialize.** (Brief correction.)
     - **MERGE dedup probe** `store.getOutgoingEdgeIds(source_id)` (`:2574`) → iterates the **resident** `outgoing_edges` ArrayList, dereferencing each `store.edges.getPtr(edge_id)` to compare `to_id`/`graph_name`/`label`/`tenant_id` (`:2575-2587`). O(degree) per probe — and degree is in the **millions** for a popular parent.
     - on miss, `store.createEdgeForRequestTenant(...)` (`:2592`), then optional edge props.
   - `createEdgeForRequestTenant` → `createEdgeWithGraphAndTenant` dual-writes: resolve slots + engine `vt.createEdgeFn` (→ engine `addEdge`, durable adjacency) (`graph_store.zig:5398-5458`); then resident `self.edges.put` (`:5475`), `addToAdjacencyIndex` (`:5479`, mutates resident `outgoing_edges`/`incoming_edges`), `addToEdgeTypeIndex` (`:5481`), `bumpEdgeTypeCount` (`:5483`).
   - Engine `addEdge` itself reads endpoint **engine records** via `node_store.getNode(from/to)` (`engine.zig:892,904`; cross-shard `sharded_engine.zig:425,449`) — **engine page reads, evictable**, not resident `Node` materialize. WAL-logs the dirty adj/node pages (`engine.zig:909-917`).

**Why the apply "needs `getPtr`":** purely an existence/orphan check (skip an edge whose endpoint was deleted in a prior batch). It does NOT need the full node. The dedup probe needs the *resident adjacency list* — that is the real resident dependency in the apply.

### A.3 The traversal / read path

- `MATCH (a)-[r]->(b)` / parent→child hop / `count(r)` read the **resident** mirror: `getOutgoingEdgeIds` / `getIncomingEdgeIds` return `ArrayList(u64).items` (`graph_store.zig:4868-4873`); BFS/var-length/path expansions all iterate `self.outgoing_edges.get(current)` (`:5036,:5105,:5194,:5252,:5278`); per-source out-degree `getOutDegree` reads `outgoing_edges.get(node_id).items.len` (`:4938`). Edge bodies come from resident `self.edges.get(edge_id)` (`:4880` etc.).
- The engine `expandOut/expandIn` API exists and is durable, but the **GQL read path uses the resident maps**, not the engine iterators. (Engine `expand*` is used during startup load and some adapter paths, not steady-state GQL traversal.)

### A.4 The dedup logic in MERGE (why it scans)

MERGE must be idempotent: re-ingesting the same `(src,dst,type,tenant,graph)` edge must NOT create a duplicate. The probe lives in `bulkMergeEdgeInnerShardLocked` (`graph_storage_adapter.zig:2574-2587`): scan source's resident outgoing list, compare each edge's `to_id/graph_name/label/tenant_id`. Correctness relies on holding the source shard lock EXCLUSIVE across probe+create so two same-source MERGEs cannot both miss-then-create (`:2567-2573` comment). **Cost = O(out-degree of source)** — quadratic for a kingdom/genus with millions of children (each new child re-scans all prior children). This is a *second* contributor to the popular-parent slowdown, on top of lock serialization, and it matches the gdb `CompactPropertyMap.search` + long lock holds.

### A.5 The per-shard lock model (Problem #2 mechanics)

- `ManagedGraph.shard_locks: [SHARD_COUNT]std.Io.RwLock` (`graph_storage_adapter.zig:770-784`), `SHARD_COUNT = 16` (`sharded_store.zig` re-export; splitmix64 `shardIndex`).
- Edge apply takes `shard_locks[shardIndex(source_id)]` (and target's) **EXCLUSIVE** (`graph_storage_adapter.zig:2535/2541-2542`).
- The group-commit coordinator routes `bulk_merge_edge` by `shardKey() = source_id` (`group_commit.zig:282-290`), so all of a parent's edges land on **one** shard worker (`group_commit.zig:517`), drained serially in batches under that one lock (`group_commit.zig:622-670`, `:672-850`).
- The resident `outgoing_edges` ArrayList for that source also lives in `shardIndex(source_id)` (`graph_store.zig:1261`). So one popular parent collides on: (a) one coordinator queue, (b) one shard rwlock EXCLUSIVE, (c) one resident adjacency list — **fully serialized**, ~313/s.
- Nodes don't have this problem: node ids are spread by splitmix64 across all 16 shards, so node MERGE parallelizes (~3,300/s).

### A.6 Engine machinery available to reuse (it's a lot)

- **Adjacency store**: `adj_store.zig` (already does O(1) append, chain, expand, count, WAL via the engine).
- **Buffer pool**: `BufferPool.pin/pinNew/unpin/frameIndex/flushAll` (`buffer_pool.zig:331,558,644,693`), lock-free pin fast-path + CLOCK eviction, bounded by pool capacity.
- **Free space**: `FreeSpaceManager.allocPage/freePage` (`free_space.zig:47-98`).
- **WAL**: `WalManager.appendRecord/beginBatch/flushBatch` (`wal.zig:125,...`), record type `page_update=1` (`wal_record.zig:8-17`); replay `forEachFromStrict` (`wal.zig`).
- **Checkpoint**: `Checkpointer.doCheckpoint/needsCheckpoint` (`checkpoint.zig`) flushes dirty pages → fsync dirty files → manifest A/B → truncate WAL.
- **Reference pattern for a node-id-keyed paged structure**: `prop_store.zig` (overflow page chains keyed off a head PageId, per-page directory for O(1) lookup, `PageChainCursor`). An adjacency-degree index would mirror this.
- **Edge id index**: engine keeps an in-memory `edge_index: AutoHashMap(EdgeId, EdgeIndexEntry)` (`engine.zig:113`) rebuilt on recovery (`engine.zig:468-469`). (This is engine-side and O(edges) RAM — out of scope here, but note it for billion-edge futures.)

---

## B. ROOT-CAUSE CONFIRMATION

### Problem #1 — "edge-apply requires resident endpoints; hydrates both endpoints per edge"
**Partially confirmed, re-pointed.**
- TRUE: at cache << dataset, edge ingest does full-node materializes that read ALL properties (`materializeNodeFromEngine`, `graph_store.zig:1863-1956`; properties via `getAllNodeProperties`/`getNodeProperty` → engine `PropertyChain`). The gdb stack is real.
- CORRECTION: the materialize is NOT triggered by `store.nodes.getPtr(endpoint_id)` in the apply inner (that is the non-hydrating `getPtr`, `node_cache.zig:202`, returns null on miss; `graph_storage_adapter.zig:2564-2565`). It is triggered in **endpoint resolution** before the apply: `lookupPublicNodeIdByLabelAndAllProps` calls `store.getNodeProperty(node_id, f.key)` (`graph_storage_adapter.zig:4244,4272`) which calls `self.nodes.getOrHydratePtr` (`graph_store.zig:4344`) which materializes the full node. The `{source, source_id}` composite key forces verifying `source_id` (a non-indexed-as-unique property in the general case) per candidate, so each endpoint resolution hydrates the full candidate node just to read one property.
- ADDITIONAL root cause the brief missed: even with endpoints resident, the **resident edge mirror is unbounded** (`edges`, `outgoing_edges`, `incoming_edges`, `edge_type_index`) and is **fully rebuilt on startup** (`loadOneGraphFromAdapter`, `graph_store.zig:7439-7442`). This is an independent hard RSS floor proportional to edge count — it must be addressed for "bounded RSS at 14.27M+ with edges," regardless of the hydration fix.

### Problem #2 — "edge throughput is shard-lock bound (~313/s); popular parents serialize"
**Confirmed, exactly.** Coordinator routes by `source_id` (`group_commit.zig:282-290,517`) → one worker; apply takes `shard_locks[shardIndex(source_id)]` EXCLUSIVE (`graph_storage_adapter.zig:2535,2541`); resident `outgoing_edges` for that source is in the same shard (`graph_store.zig:1261`); dedup probe is O(out-degree) under that lock (`graph_storage_adapter.zig:2574-2587`). All three serialize the same popular parent. The gdb evidence (`Io.Mutex.lockUncancelable`, CAS spins, `CompactPropertyMap.search`) is consistent: lock wait + per-candidate property compares + long holds from the O(degree) probe.

---

## C. DESIGN (smallest change achieving BOTH goals)

Two largely independent workstreams. Each is individually shippable and individually validatable. **Neither requires a new on-disk format** — the engine adjacency store already exists.

### C.1 ENGINE-DIRECT ADJACENCY (bounded RSS at scale)

**Goal:** stop holding the entire edge/adjacency working set resident; make edge apply + traversal go through the engine's already-durable, already-evictable adjacency store, with a bounded cache.

Three sub-parts, in dependency order:

#### C.1.a Bound the resident edge mirror (the actual RSS floor) — biggest RSS win, lowest risk
Replace the three unbounded resident edge structures with bounded/eliminated equivalents:

- **`outgoing_edges`/`incoming_edges`**: STOP mirroring full adjacency resident. The engine already has it (`adj_out`/`adj_in`, evictable). Two options, smallest first:
  - **Option A (preferred, smallest):** delete the resident adjacency maps; serve `getOutgoingEdgeIds`/`getIncomingEdgeIds`/`getOutDegree`/BFS expansions from the engine via `expandOutIter`/`expandInIter`/`edgeCount` (`engine.zig:818-862`, `adj_store.zig:254`), behind a small **bounded adjacency cache** keyed by node id (mirror `BoundedNodeCache`: cap ~500K hot nodes' adjacency, hydrate-on-miss from `adj_store.expand`, evict cold). Edge ids → resolve to edge bodies via a bounded edge cache (next bullet).
  - **Option B (even smaller, if Option A's read rewrite is too big for one release):** keep the maps but make them a `BoundedNodeCache`-style evictable structure (cap + hydrate-on-miss from `adj_store.expand`). Reuses the exact eviction/retire/reclaim machinery already proven for nodes (`node_cache.zig`).
- **`edges` (full Edge structs resident)**: wrap in a `BoundedNodeCache(u64, Edge)` with hydrate-on-miss that rebuilds an `Edge` from the engine: endpoints + rel-type from `engine.getEdge(edge_id)` (`engine.zig:796-812`, O(1) via `edge_index`), properties from `getAllEdgeProperties(prop_head)` (already used at load, `graph_store.zig:7419`). Same retire/reclaim grace-point discipline as nodes.
- **`edge_type_index` (StringHashMap → ArrayList postings)**: this is a global posting list per type — for taxonomy, two types (`PARENT_OF`, `ACCEPTED_AS`) each with ~14M entries. Resident postings are the worst offender per-type. Replace with engine-backed type filtering: `adj_store.expand(head, rel_type)` already filters by type at iteration (`adj_store.zig:187-193`), and the engine has a label/type dictionary (`label_dict.zig`, `label_index.zig`). Serve `getEdgesByType`/type counts from the engine; keep only small bounded counters resident if needed for LSP introspection.

**Why this is the real RSS fix:** even with perfect endpoint resolution, the resident edge mirror is O(edges) and rebuilt on startup (`graph_store.zig:7439-7442`). Bounding it is what makes "small cache at 14.27M+ → bounded RSS" true for an edge-heavy graph.

#### C.1.b Make MERGE-dedup work against the engine (idempotent re-ingest) — the durable dedup
The dedup probe must not require the resident outgoing list. Replace the O(degree) resident scan with a **bounded, engine-backed existence check**:

- **Primary (correctness):** add an engine-side **edge-existence index keyed by `(from_slot, rel_type, to_slot[, tenant])`**. Mirror `prop_store.zig`'s pattern: a paged, buffer-pool-backed, node-id-keyed structure. The natural home is graph-storage: a small B-tree or hash index (`btree.zig` exists; `index_catalog.zig` already manages secondary indexes) mapping the tuple → edge_id, page-backed and evictable, WAL-logged via `page_update`, checkpointed. `addEdge` populates it; a MERGE probe is then **O(1) on the tuple** instead of O(degree).
  - This also **kills the quadratic dedup** (A.4) — the second cause of popular-parent slowness — independent of locking.
- **Idempotency:** re-ingesting the same tuple finds the existing edge_id and upserts props (matches current MERGE semantics, `graph_storage_adapter.zig:2581-2585`). The index makes idempotency O(1) and degree-independent.
- **Smaller interim (if the engine index is too big for the first release):** bound the dedup to the engine `expandOut(source, rel_type)` iterator (degree-filtered by type) instead of the resident list — still O(degree-of-type) but no resident dependency and no full-graph resident postings. Use this only as a stepping stone; the tuple index is the target.

#### C.1.c Fix endpoint resolution to not full-materialize (the gdb hot path) — direct Problem #1 fix
`lookupPublicNodeIdByLabelAndAllProps` hydrates the full candidate node to read one property (`graph_storage_adapter.zig:4244,4272` → `getNodeProperty` → `getOrHydratePtr`). Two fixes, both small:

- **Index the from-dump endpoint key.** The from-dump edge phase keys endpoints on `{source, source_id}` and `source_id` is unique (commit f107968 indexed `Taxon(source_id)`). Ensure `source_id` is registered as an indexed merge key (`registerMergeIndexKey`, `graph_storage_adapter.zig:2664`; `shouldIndexProperty`, `:4207`) so the **O(1) merge-index seek** path (`:4219-4231`, `store.lookupMergeCandidate`) resolves the endpoint to a public id **without** hydrating the node. `lookupMergeCandidate` reads the merge index (`graph_store.zig:3742`), not the node body.
- **Add a property-only engine read for verification.** When verification of a remaining filter is unavoidable, read the single property directly from the engine by slot (`adapter.getNodeProperty(graph_name, slot, key)` exists, `graph_storage_adapter.zig:3806`) instead of `store.getNodeProperty` (which hydrates the whole node into the resident cache). This reads one `PropertyChain` key, not all properties, and does not insert into the bounded cache.

**Net for C.1:** edge apply needs only ids (endpoint slots) + an O(1) tuple existence check + an engine adjacency append. No full-node materialize, no resident adjacency/edge mirror. A 500K-entry adjacency/edge cache bounds RSS at 14.27M+; the engine buffer pool bounds the rest.

#### Durability / checkpoint story (C.1)
Unchanged and already correct: engine adjacency (`adj_out`/`adj_in`) and the new tuple index are WAL-logged (`page_update`, `wal_record.zig:8-17`; `engine.logPage`, `engine.zig:699-705`) and checkpointed (`checkpoint.zig`). geode's existing checkpoint cadence / `pending_bulk_ops` signal (`graph_storage_adapter.zig:2597`) and the grace-point reclaim discipline for bounded caches (`node_cache.zig:359-400`, driven from the per-graph exclusive checkpoint window) extend verbatim to the new bounded edge/adjacency caches.

### C.2 LOW-CONTENTION APPLY (remove popular-parent serialization)

**Goal:** a kingdom/genus with millions of children must not serialize all its edge writes on one lock.

**Root of the serialization:** writes to a single source's adjacency are serialized because (1) they route to one coordinator queue, (2) they take one endpoint shard lock EXCLUSIVE, (3) they append to one resident list. C.1.a removes (3). Address (1) and (2):

- **Shard the apply by EDGE, not by endpoint node.** Change `bulk_merge_edge.shardKey()` (`group_commit.zig:282-290`) to hash the **edge tuple** `(source_id, target_id, rel_type)` (or just `target_id`, which for `PARENT_OF` is the unique child and spreads across all 16 shards) instead of `source_id`. This spreads one parent's edges across all coordinator workers.
- **Lock granularity:** with engine-backed adjacency (C.1.a/b), the apply no longer needs the *source endpoint's* shard lock to protect a resident list. It needs:
  - existence/orphan check on endpoints (read-only; can be a SHARED check or an engine `getNode` slot probe),
  - the O(1) tuple existence index probe + insert (make this index **internally fine-grained**: stripe its buckets by the tuple hash, or rely on the buffer pool's per-page lock-free pin + a short per-bucket latch — mirror `prop_store` page-level concurrency). Two different tuples touch different buckets/pages → no contention. Two identical tuples (true MERGE race) serialize on one bucket → correct and idempotent.
  - engine `adj_out.addEdge(source.out_head)` + `adj_in.addEdge(target.in_head)`: the source's `out_head` chain is the one remaining per-source serialization point for the **append itself**. Mitigate with **per-source batching**: because edges are now sharded by tuple/target across workers, batch all same-source appends that land in a commit window and apply them under a single short `out_head` update (append N entries, allocate overflow once). The engine append is O(1) head-insert; batching amortizes the head-page pin/unpin. This keeps the popular-parent append bounded without a global lock.
- **Concurrent-read correctness:** readers traverse via the engine `expand*` iterators (C.1.a Option A) or the bounded adjacency cache. Appends are head-inserts into a new/!full block with the block `count`/`checksum` updated last; the buffer pool's pin/seqlock discipline (`buffer_pool.zig:239-252` table-gen seqlock, `:346-394` pin fast-path re-check) prevents torn reads. The per-bucket latch on the tuple index prevents a reader from seeing a half-inserted tuple. No torn reads, idempotent under concurrent same-tuple MERGE.

**Result:** one popular parent's edges fan out across all 16 workers; the only residual per-source point is the `out_head` append, amortized by batching. Target throughput: same order as node ingest (thousands/s).

### C.3 What must be preserved (regression budget)
- 14.27M node ingest at ~3,300/s + bounded RSS — untouched (node path, `BoundedNodeCache`).
- The dangling-endpoint O(1) fast-negative (`830c0c45`): keep the authoritative-miss short-circuit in `lookupPublicNodeIdByLabelAndAllProps` (`graph_storage_adapter.zig:4204-4214`); C.1.c only changes how a *hit* is verified, not the miss.
- Per-shard node MERGE, checkpoint/WAL cadence, query cancellation — untouched.
- MERGE-edge correctness (the f107968/830c0c45 commit fix that made the edge phase commit non-zero edges): preserve the public-id resolution contract; C.1.c keeps resolving to public ids, just without hydration.

### C.4 Where it lands + migration
- **graph-storage (new release, e.g. 0.2.8/0.3.0):** the edge-existence tuple index (new secondary index via `index_catalog.zig`/`btree.zig`), any new public API to probe it and to batch-append adjacency, plus surfacing degree/type counts from `adj_store`. On-disk adjacency format is unchanged (reuse `adj_store`/`edge.zig`); the tuple index is a **new, additive** index file — old graphs simply lack it.
- **geode (adapter rewire):** bound the resident edge mirror (C.1.a), route dedup through the engine index (C.1.b), de-hydrate endpoint resolution (C.1.c), re-shard the coordinator + adjust locking (C.2). Bump the graph-storage pin.
- **Backward-compat / migration:** existing on-disk graphs already have `adj_out`/`adj_in` populated (geode has always dual-written) — traversal-from-engine works immediately. The **new tuple index must be built for existing graphs**: build it lazily on first edge-MERGE per graph, or as a one-time background pass during the existing startup edge scan (`loadOneGraphFromAdapter` already walks every edge via `adj_store.expand`, `graph_store.zig:7400-7447` — populate the index there instead of `addToAdjacencyIndex`). No data migration of node/edge bytes; only an additive secondary index. A version flag in the manifest gates "index present."

---

## D. RISK + VALIDATION PLAN (TDD, RED first)

### Riskiest parts (rank-ordered)
1. **Dedup idempotency** under the new engine index (must never create a duplicate on re-ingest, must survive crash mid-MERGE). Highest correctness risk.
2. **Concurrent-read correctness** of engine-backed adjacency during concurrent append (torn reads, half-inserted tuple visibility).
3. **Durability** of the new tuple index across crash/recovery (WAL replay must rebuild it; checkpoint must persist it).
4. **Migration** of existing graphs (index absent → built correctly and completely; no double-count).
5. **Read-path perf regression** (engine `expand*` per traversal vs. resident ArrayList — the bounded adjacency cache must absorb hot reads or traversal-heavy queries regress).

### Tests to write (RED before any code)
- **Dedup idempotency (unit, graph-storage):** insert `(a,R,b)`; MERGE-probe returns existing; second insert is a no-op; crash (drop buffer pool, replay WAL) → still exactly one edge. RED until the tuple index exists.
- **Concurrent same-tuple MERGE (stress):** N threads MERGE the same `(a,R,b)` → exactly one edge, others find it. RED until per-bucket latch.
- **Concurrent append + traverse (stress):** one thread appends to `a`'s out-adjacency while another `expandOut(a)` → reader never sees a torn EdgeEntry or a half-tuple; final count exact.
- **Bounded RSS at scale with a SMALL cache (repro/integration):** ingest a synthetic graph with one parent of K children (K large, e.g. 2–5M) + edges, adjacency/edge cache cap set tiny (e.g. 50K). Assert: RSS plateaus (does not grow ~linearly with K); `residentCount()`/`retiredCount()` of the adjacency+edge caches stay bounded; engine buffer pool stays at its cap. This is the direct repro for "bounded RSS with a small cache at 14.27M+." RED until C.1.a + C.1.b land.
- **Enterprise edge throughput (bench, native-benchmarks A/B):** the popular-parent edge ingest (one parent, millions of children, `PARENT_OF`/`ACCEPTED_AS`) target = same order as node ingest (thousands/s vs. the 313/s baseline). Measure with the coordinator on. RED until C.2.
- **Endpoint resolution does not hydrate (unit/instrumented):** MERGE-edge with cache << dataset; assert `hydrations_total` (`node_cache.zig:122`) does NOT increment per edge (it does today via `getNodeProperty`). RED until C.1.c.
- **Migration (integration):** open an existing 0.2.7 on-disk graph (no tuple index); first MERGE builds the index; dedup works; counts match a full re-scan. RED until C.4 lazy-build.
- **Regression guards (must stay GREEN):** node ingest 3,300/s + bounded RSS; `test_bounded_node_cache.zig`; the dangling-endpoint O(1) miss; the edge-phase-commits-non-zero-edges test from `830c0c45`; existing edge durability churn (`test_edge_durability_churn_repro.zig`).

---

## E. EFFORT ESTIMATE + PHASING (ordered, independently validatable)

**Phase 0 — Smallest proof of approach (de-risk, ~2–3 days).**
Prove engine-backed adjacency append + traversal at small scale with a tiny cache shows bounded RSS, WITHOUT touching dedup or locking yet.
- Add the **bounded adjacency cache** (Option B: `BoundedNodeCache`-style wrapper over `outgoing_edges`/`incoming_edges` with hydrate-on-miss from `adj_store.expand`). Read paths unchanged (still ArrayList semantics), but evictable.
- Validate: bounded-RSS repro (small cache, one big-degree parent) plateaus. This alone proves the RSS thesis with minimal blast radius. GREEN here = approach confirmed.

**Phase 1 — Bound the resident edge mirror (biggest RSS win, ~1 week).**
- C.1.a: bound `edges` (`BoundedNodeCache(u64, Edge)` + engine hydrate via `getEdge`+`getAllEdgeProperties`); replace `edge_type_index` resident postings with engine type filtering. Keep adjacency from Phase 0.
- Validate: full bounded-RSS repro at scale; node ingest + traversal regression suite GREEN.

**Phase 2 — De-hydrate endpoint resolution (direct Problem #1, ~2–3 days).**
- C.1.c: index the `source_id` endpoint key → O(1) merge-seek; property-only engine verification.
- Validate: `hydrations_total` flat per edge; edge-phase still commits all edges; throughput improves (no per-edge materialize). This is independently shippable and likely a large immediate win on its own.

**Phase 3 — Engine edge-existence tuple index + idempotent dedup (~1.5–2 weeks, graph-storage + geode).**
- C.1.b: new additive secondary index in graph-storage (release); rewire MERGE dedup to it; kills the O(degree) probe.
- Validate: dedup idempotency + crash-recovery + concurrent same-tuple stress; migration (lazy build) tests.

**Phase 4 — Low-contention apply (Problem #2, ~1 week).**
- C.2: re-shard coordinator by edge tuple/target; fine-grained tuple-index buckets; per-source append batching.
- Validate: enterprise-throughput bench A/B (target thousands/s on the popular-parent workload); concurrent-read correctness stress.

**Phase 5 — Cleanup + migration hardening (~3–5 days).**
- Remove dead resident structures; manifest version flag; background index build for existing graphs; finalize docs + 20x stress follow-up on the affected suites.

**Independently shippable milestones:** Phase 2 (de-hydration) and Phase 4 (contention) each deliver standalone wins. Phase 0→1 deliver the bounded-RSS guarantee. Phase 3 is the durability/correctness backbone for both dedup speed and contention.

---

## Appendix — Key citations (file:line)

geode (`830c0c45`):
- Resident edge mirror (unbounded): `src/graph_store.zig:1137` (edges), `:1261-1262` (adjacency), `:1258` (edge_type_index).
- `addToAdjacencyIndex`: `src/graph_store.zig:5641-5655`. Edge create dual-write: `:5398-5494`.
- Startup full rebuild of resident edges/adjacency: `src/graph_store.zig:7400-7447`.
- `getNodeProperty` hydrates full node: `src/graph_store.zig:4338-4399` (→ `getOrHydratePtr` `:4344`). `materializeNodeFromEngine` (props-only, no adjacency): `:1863-1956`. `hydrateNodeCb`: `:1850-1855`.
- Traversal reads resident adjacency: `src/graph_store.zig:4868-4873,4938,5036,5105,5194,5252,5278`.
- BoundedNodeCache: `src/storage/node_cache.zig` (getPtr non-hydrating `:202`; getOrHydratePtr `:222`; retire/reclaim `:359-400`).
- Edge apply + locks: `src/storage/graph_storage_adapter.zig:2497-2599` (shard locks `:2535,2541-2542`; existence check `:2564-2565`; dedup probe `:2574-2587`).
- Endpoint resolution (hydration hot path): `src/storage/graph_storage_adapter.zig:4190-4256` (`getNodeProperty` `:4244,4272`; O(1) merge-seek `:4219-4231`; authoritative-miss `:4204-4214`).
- Adapter `createEdge` → engine, same-shard fast path: `src/storage/graph_storage_adapter.zig:3461-3505`.
- Dispatcher: `src/server/quic_connection_handler.zig:873-1023` (resolve `:949,953`; apply `:993-1014`).
- Coordinator routing by source_id: `src/storage/group_commit.zig:282-290,517`; shard loop `:622-670`; batch apply `:672-850`.

graph-storage (`0.2.7`):
- `EdgeEntry`/`EdgeBlockHeader`: `src/edge.zig:10-39`. `NodeRec` heads: `src/node.zig:16-28`.
- `AdjStore` (addEdge/expand/edgeCount/removeEdge): `src/adj_store.zig:31-46,53-116,120-153,155-214,254-274`.
- Engine edge API: `src/engine.zig:796-812` (getEdge), `:818-862` (expand*), `:875-933` (addEdgeTxn, WAL `:909-917`), `:936-991`. `edge_index`: `:113`. Recovery rebuild: `:468-469`.
- Cross-shard add: `src/sharded_engine.zig:351-490`.
- Buffer pool: `src/buffer_pool.zig:331-394,558-630,644-675,693-705,1041-1088`; seqlock `:239-252`.
- Free space: `src/free_space.zig:47-98`. WAL: `src/wal_record.zig:8-46`, `src/wal.zig:125-161`. Checkpoint: `src/checkpoint.zig`.
- Reference paged node-id-keyed structure: `src/prop_store.zig:22-53,101-230`. Secondary index machinery: `src/index_catalog.zig`, `src/btree.zig`.
- Storage vtable edge surface: `src/interface.zig:121-206`.
