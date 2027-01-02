# Geode Server Features Documentation

## Overview

Geode is a single-tenant graph database server with strong ISO GQL alignment. This document provides comprehensive technical details on the server's core features, architecture, and capabilities.

**Status**: Development Ready (single-tenant). Multi-tenant and distributed deployments require operator review of [Known Limitations](../CLAUDE.md#known-limitations) before production. Canonical status: [GAP_ANALYSIS.md](GAP_ANALYSIS.md) + [KNOWN_TEST_ISSUES.md](KNOWN_TEST_ISSUES.md).
**ISO Conformance Suite**: 106/106 named cases in `tests/gql_iso_conformance.zig` (`zig build test-iso-conformance`; parse-only scope — see [GQL_COMPLIANCE.md](GQL_COMPLIANCE.md))
**Test Baseline**: local per-step baseline in [KNOWN_TEST_ISSUES.md](KNOWN_TEST_ISSUES.md) (canonical); a fresh geodetestlab harness run is owed — the prior ~97% (1644/1688) is a dated historical snapshot
**CANARY Markers**: 5,937 governance markers (257 IMPL / 4.3%, 2026-11-11; run `make status-generate`)

---

## Table of Contents

1. [Storage Engine Architecture](#storage-engine-architecture)
2. [Transaction Management](#2-transaction-management)
3. [Index Types & Optimization](#index-types--optimization)
4. [Query Planning & Cost-Based Optimization](#query-planning--cost-based-optimization)
5. [CDC & Replication Features](#cdc--replication-features)
6. [Network Transport Layer](#network-transport-layer)
7. [Security & Encryption](#security--encryption)
8. [Performance Characteristics](#performance-characteristics)

---

## 1. Storage Engine Architecture

### 1.1 Page Management

**Implementation**: `/src/storage/page_manager.zig`

Geode uses a slotted page architecture optimized for graph storage:

**Page Layout** (4096 bytes default):

```
[Header (16 bytes)][Slot Directory (growing up)][Free Space][Records (growing down)]
```

**Header Structure**:

- `[0..8)`: u64 page LSN (Log Sequence Number for recovery)
- `[8..10)`: u16 slot count
- `[10..12)`: u16 free_end pointer
- `[12..16)`: u32 Adler32 checksum

**Key Features**:

- **Memory-Mapped I/O**: the id map and hydration snapshot are memory-mapped (`src/storage/id_map.zig`, `hydration_snapshot.zig`). The "13.18x improvement" is unmeasured: the figure came from `src/performance/memory_mapped_io.zig`, which no server path uses (despite its name it reads a file into a heap buffer; only a benchmark test runs it), and no measurement backs it for the server (SONNY-6511)
- **Checksumming**: Adler32 over entire page for corruption detection
- **Slot-Based Storage**: Each slot tracks offset and size for variable-length records
- **LSN Tracking**: Every page tracks last modification for WAL recovery

**Performance**:

- <1% overhead for checksumming
- Efficient space reclamation with slot compaction

### 1.2 Write-Ahead Logging (WAL)

**Implementation**: `/src/wal/wal.zig`
**CANARY**: `REQ-GQL-027`, `REQ-GQL-028`

Geode implements ARIES-style write-ahead logging with advanced features:

**WAL Record Structure**:

```
[Type (1)][TxnId (8)][PayloadLen (4)][LSN (8)][PrevLSN (8)][Checksum (4)][Payload][Sentinel (4)]
```

**Record Types**:

- `Begin`: Transaction start
- `Insert`: Node/edge insertion with payload
- `Delete`: Tombstone deletion with before-image
- `Commit`: Transaction commit
- `Abort`: Transaction rollback
- `CLR`: Compensation Log Record for undo operations
- `Checkpoint`: Recovery checkpoint marker
- `PageCompact`: Page-level compaction metadata

**Advanced Features**:

1. **Segmented WAL Files**:
   - Automatic segment rollover at configurable thresholds (default 1MB)
   - Format: `{base_path}.wal.{segment_index}`
   - Enables parallel recovery and efficient archival

2. **WAL Encryption** (AES-256-GCM):
   - Per-record encryption with derived nonces
   - Nonce derivation: `LSN (8 bytes) + WyHash(payload_len) (4 bytes)`
   - Overhead: 28 bytes per record (12-byte nonce + 16-byte tag)
   - <1% performance impact

3. **Automatic Compaction**:
   - Cadence-based: checkpoint every N commits (default 10)
   - Compaction every M checkpoints (default 5)
   - Segment-level: removes segments below durable LSN
   - Background compaction support

4. **Recovery Optimization**:
   - Sparse page LSN indexing for fast-seek during redo
   - Binary search to skip records before last relevant LSN
   - Checkpoint-based redo starting point
   - Typical skip ratio: 60-80% for large logs

5. **Group Commit**:
   - Three flush modes: `always`, `every_n`, `time_window_ms`
   - Configurable batch sizes and time windows
   - Reduces fsync overhead by 10-100x for write-heavy workloads

**Recovery Process** (ARIES):

1. **Analysis Phase**: Build transaction table and dirty page list
2. **Redo Phase**: Apply all committed changes from checkpoint
3. **Undo Phase**: Rollback uncommitted transactions using CLRs

**Performance Characteristics**:

- Append-only writes: ~100-200μs per record
- Group commit: reduces latency to ~10-50μs per transaction
- Recovery speed: 10,000-50,000 records/second
- Compaction: removes 70-90% of log segments post-checkpoint

### 1.3 Disk Storage

**Implementation**: the vendored `graph_storage` engine (pager, WAL,
checkpoints), opened per graph by `src/storage/graph_storage_adapter.zig`;
the key is loaded by `src/storage/tde_file_encryption.zig` (`loadKey`).

**Transparent Data Encryption (TDE)**:

- AES-256-GCM per page (12-byte nonce, 16-byte tag); the storage-engine
  WAL is encrypted with the same key
- Enabled by `GEODE_TDE_KEY`; see [TDE_FILE_LEVEL_ENCRYPTION.md](TDE_FILE_LEVEL_ENCRYPTION.md)

**Key Management** (corrected 2026-11-12, SONNY-6430):

- One key from the environment: `GEODE_TDE_KEY`, exactly 64 hex characters
  (32 bytes). A set but malformed value refuses startup. There is no
  `GEODE_DISK_KEY_HEX` and no separate WAL key (`GEODE_WAL_KEY` refuses
  startup).
- No hierarchy of data, WAL and backup keys: the pages and the WAL use the
  key itself, and a server with it set writes encrypted backups under it
  (SONNY-6355).
- No HashiCorp Vault or AWS KMS integration in the server: the Vault
  provider code in `src/security/vault_kms_provider.zig` is not wired into
  any server path. The key comes only from `GEODE_TDE_KEY`.
- No automatic key rotation. Changing `GEODE_TDE_KEY` makes an existing
  store unreadable; the offline `key_rotate` tool re-encrypts single
  file-level-TDE files, not the storage engine's pages.

**File Permissions**:

- All database files created with mode 0o600 (owner-only access)
- Parent directory fsync for durability guarantees

**Shard label dictionaries** (SONNY-6524): each of a graph's 16 shards keeps
a `labels.dict`. A graph whose shards disagree on what a label id used by
its records means is not opened: its reads and writes fail with 58000
`LabelDictionaryDiverged`, the server and its other graphs keep serving,
and the server log (ERROR, scope `storage`) names the graph and the shape.
For the shape geode's old ORDER BY path left (shard 0 names every label the
other shards name, in the same order), `GEODE_LABEL_DICT_ADOPT_SHARD0=<graph>[,<graph>...]`
rewrites shards 1..15 from shard 0 at the next open. Do not set it for a
store that ran graph-storage 0.4.13 or older and had a checkpoint of shard 0
fail before a crash. A graph in which a shard names a label shard 0 lacks,
or orders two labels differently, is refused even then and needs a manual
repair.

**Graph write-ahead log damaged mid-log** (SONNY-6642): a graph whose
shard WAL holds a damaged record with valid records after it (not a torn
tail, which is truncated) is not opened: graph-storage leaves the log as it
is, and the graph's reads and writes fail with 58000 `WalCorrupted` (it was
the generic `GraphQuarantined`). The server and its other graphs keep
serving; the server log names the graph and the byte offset of the damaged
record. Restore the graph's directory from a backup, or drop the graph.

### 1.4 Backup (local files only)

**Status (2026-11-12, SONNY-6422):** there is no S3 / DigitalOcean Spaces
backup. This section used to describe `src/storage/s3_backup.zig` (multipart
upload, retries, Raft-snapshot backups, incremental and point-in-time
recovery, upload throughput) as a working backup target; no command reaches
that code or any object storage (SONNY-6290). Real object-storage support is
story SONNY-6356.

What exists: `geode backup create` writes a local backup file (an `s3://` or
`http(s)://` `--output` is refused), with `none` or `gzip` payload
compression (GAP-0880; `zstd`/`lz4`/`snappy` are rejected with
`UnsupportedCompression`) and encryption under `GEODE_TDE_KEY` when it is set
(SONNY-6355). `geode restore` restores a local backup file offline into a new
or empty directory. Copy backup files to object storage with your own tool
(see [USAGE.md](USAGE.md)).

---

### 1.5 Stopping the Server

`SIGTERM` or `SIGINT` stops the server cleanly: it accepts no new connection,
gives open ones time to finish, writes every changed page to the data files and
empties the write-ahead log. Check both the exit code and the output:

| Exit code | Output | Meaning |
|---|---|---|
| 0 | `[shutdown] data flush complete` | Clean stop |
| 74 | `[shutdown] ERROR: the data flush failed` | The data files could not be written (disk full, no write permission), nor in the retries over the next 10 seconds. The log line `clean-shutdown flush failed` names the cause. Also when a statement does not end after it was cancelled: the server waits for it for at most `GEODE_SHUTDOWN_DRAIN_TIMEOUT_MS` and 12 seconds (42 by default), then leaves the graphs it uses out of the flush (`a statement that does not end still holds a graph's lock`); the log names them |
| 75 | `[shutdown] ERROR: durability flush exceeded` | The flush did not end within `GEODE_CLEAN_SHUTDOWN_FLUSH_TIMEOUT_MS` |
| 70 | `ACCEPTOR WEDGE` | The server ended itself because it took no more packets; nothing was flushed |
| 137 | none | Killed from outside (`SIGKILL`), for example at the end of a grace period |

After 70, 74, 75 or 137 the next start recovers from the write-ahead log. With
the default `GEODE_WAL_SYNC=each_commit` committed writes are in that log. Remove
the cause of a 74 first, and never delete the log. Before 2026-12-23 a stop could
exit 0 after a failed or unfinished flush.

**Grace period.** `docker stop` kills after 10 seconds and Kubernetes after 30
unless told otherwise. A stop has three parts:

| Part | Longest | With the default |
|---|---|---|
| Waits for connections, statements and LSP sessions, all together | `GEODE_SHUTDOWN_DRAIN_TIMEOUT_MS` + 12 s | 42 s |
| Flush | `GEODE_CLEAN_SHUTDOWN_FLUSH_TIMEOUT_MS`, counted from its start | 30 min |
| Teardown, after the data is saved | `GEODE_SHUTDOWN_DRAIN_TIMEOUT_MS`, at least 5 s | 30 s |

A write to the disk that is in progress when the stop begins is ended first; on
an overloaded disk that alone can take seconds, on top of the first part.

A statement that does not end, whatever it does, delays a stop by the first
part at most: the server then writes its data and exits without waiting for it
(`handler(s) were still running`). The graphs whose locks it still holds are not
written (exit code 74); the next start replays their committed writes from the
write-ahead log. An open transaction of such a session is not
committed; the next start undoes it.

So allow twice the drain limit, plus 12 s, plus the flush, which grows with the
graphs and with what changed since the last checkpoint. The figure in `data flush
complete (<n>ms, ...)` shows what your store needs; take the longest you have
seen. A cluster member first stops its Raft threads, normally within a second.
Five minutes leaves 228 s for the flush with the default drain limit. It is a
starting point, not a limit that was measured:

- Docker: `docker stop -t 300 <container>`
- Compose: `stop_grace_period: 5m`
- Kubernetes: `terminationGracePeriodSeconds: 300`

## 2. Transaction Management

**Status (2026-11-11, SONNY-6298):** the server has no selectable isolation
levels, no Serializable Snapshot Isolation, no predicate-lock phantom-read
prevention and no deadlock detector. This section used to describe them from
`src/server/txn/enhanced_isolation.zig`, which was never compiled into any
executable or test and was removed. See
[ENHANCED_TRANSACTION_ISOLATION.md](ENHANCED_TRANSACTION_ISOLATION.md) for what
the server does:

- `START TRANSACTION` takes no isolation clause; explicit transactions roll
  back through the thread's undo log (`src/txn_undo_log.zig`).
- Mutating statements run while the connection handler holds the graph's write
  lock (`graph_store.acquireGraphWriteLock`).
- Each read statement runs against one snapshot taken under the graph's shared
  lock (`graph_store.snapshotUnderReadLock`) or on a storage-native path.

`src/transactions/manager.zig` (MVCC lock manager, phantom range tracker,
write-skew detection) is compiled only by its tests
(`zig build test-canary-txn-phantom-anomaly`, `test-canary-txn-phantom-range`,
`test-canary-txn-write-skew`); no server path calls it.

---

## 3. Index Types & Optimization

### 3.1 B-Tree Index

**Implementation**: `/src/index/btree.zig`

**Structure**:

- Order: Configurable (default 32)
- Keys per node: 2*order - 1
- Children per node: 2*order
- Balanced tree guarantees O(log n) operations

**Features**:

- In-place updates
- Node splitting/merging
- Range scans
- Prefix compression

**Performance**:

- Point lookup: ~100ns for in-memory
- Range scan: 1-2μs per 100 keys
- Insert: ~200ns amortized

### 3.2 HNSW Vector Index

**Implementation**: `/src/index/hnsw.zig`
**CANARY**: Vector operations REQs

**Algorithm**: Hierarchical Navigable Small World graphs

**Distance Metrics** (6 supported):

1. **L2 (Euclidean)**: Standard distance
2. **Cosine**: Normalized similarity
3. **Dot Product**: Raw dot product
4. **Manhattan (L1)**: Sum of absolute differences
5. **Hamming**: Bit difference count
6. **Jaccard**: Set similarity

**Parameters**:

- `M`: Max connections per layer (default 16)
- `ef_construction`: Search width during build (default 200)
- `ef_search`: Search width during query (default 50)
- `max_level`: Maximum hierarchy depth (auto-computed)

**SIMD Acceleration**:

- Enabled for vectors ≥8 dimensions
- 8x speedup for L2 distance calculation
- Platform-specific optimizations (AVX2, NEON)

**Performance**:

- 8D L2 distance: <50ns
- 10k vector search: ~1-5ms at 90% recall
- Build time: ~100-500μs per vector
- Supports up to 65,535 dimensions

**Persistence**: Binary format with compressed neighbor lists

### 3.3 R-Tree Spatial Index

**Implementation**: `/src/index/spatial_index.zig`, `/src/index/rtree.zig`

**Geometry Types**:

- Point: (x, y) coordinates
- LineString: Ordered point sequence
- Polygon: Closed ring with holes

**Operations**:

- Spatial queries: intersects, contains, within
- Bounding box optimization
- Hilbert curve ordering for better clustering

**Performance**:

- Point query: ~500ns
- Range query: 1-2μs per 100 results
- Insert: ~1-2μs with rebalancing

### 3.4 Full-Text Search Index

**Implementation**: `/src/index/fulltext.zig`, `/src/fts/bm25.zig`
**CANARY**: `REQ-GQL-077`

**Inverted Index Structure**:

```
Term → [(DocId, Position, Frequency), ...]
```

**BM25 Ranking**:

```
score(D,Q) = Σ IDF(qi) · [f(qi,D) · (k1+1)] / [f(qi,D) + k1·(1-b+b·|D|/avgdl)]
```

**Parameters**:

- `k1`: Term frequency saturation (default 1.2)
- `b`: Length normalization (default 0.75)

**Features**:

- Stemming: none (terms are indexed as tokenized, normalized with the
  partial NFC subset `geode_unicode.nfcNormalize` and case-folded)
- Stop words: a fixed 24-word English list (`src/index/fts_tokenizer.zig`),
  not configurable
- Phrase and proximity queries: positional postings
  (`CALL geode.fts.phrase` / `geode.fts.proximity`)
- Fuzzy matching, synonyms, phonetic matching and per-language analyzers:
  not implemented (the unreachable, non-compiling `src/fts/advanced.zig`
  that sketched them was removed, SONNY-6499)

**Performance**:

- Single-term query: ~10-50μs
- Phrase query: ~50-200μs
- Boolean query: ~100-500μs
- Index build: ~1-2ms per 1000 documents

**Index choice**: full-text search runs only when the query calls
`geode.fts.*` explicitly; there is no automatic choice between a full-text
index and a scan (the IndexOptimizer was never compiled and was removed,
SONNY-6298).

### 3.5 Specialized Indexes

**Interval Tree Index** (`/src/index/interval_tree.zig`):

- Efficient range overlap queries
- O(log n + k) query time (k = results)
- Used for temporal ranges, network CIDR blocks

**JSONB Inverted Index** (`/src/index/jsonb_inverted.zig`):

- Path-based indexing: `$.user.address.city`
- GIN-style inverted index
- Supports existence, equality, range queries

**Domain Trie Index** (`/src/index/domain_trie.zig`):

- Reverse domain indexing (com.example.www)
- Efficient subdomain queries
- URL canonicalization support

**Patricia Trie** (`/src/index/patricia.zig`):

- Compressed prefix tree
- Efficient string prefix matching
- Used for autocomplete, pattern matching

---

## 4. Query Planning & Cost-Based Optimization

**Status (2026-11-11, SONNY-6298):** no cost-based plan choice reaches query
execution: no plans are enumerated, costed or chosen, joins are not reordered
and nothing is re-planned. `src/planner/cbo.zig` is compiled, but its only
callers are tests (`zig build test-gap0867`), and no query's plan is chosen by it
(`src/planner/cost_model.zig`, which nothing imported, was removed 2026-12-23;
`src/planner/pipeline.zig` and `cost_calibration.zig`,
reached only by tests, were removed in SONNY-6555;
`src/distributed/query_planner.zig` in SONNY-6563).
Index use is rule-based (see 4.3).

### 4.1 Query Planner

**Implementation**: `/src/planner.zig`
**CANARY**: `REQ-GQL-021`

**Planning Phases**:

1. **Parse**: GQL → AST (106/106 named ISO conformance-suite cases; parse-only scope)
2. **Validate**: Type checking, schema validation
3. **Rewrite**: Predicate pushdown, constant folding

Phases 4 to 6 (enumerate alternative plans, estimate their cost, choose the
cheapest) are not implemented; see 4.2.

**Path expansion** (SONNY-6540 item 6): variable-length patterns
(`(a)-[*1..5]->(b)`) are expanded by the executor (the planned read's
`VarLengthExpand` operator, as EXPLAIN and PROFILE name it, and
`src/execution/match_operations.zig`). The planner's `PathExpand` operator, which this section described
(BFS with a (length, start_id, end_id) tie-break), was reached by no query
and has been removed.

### 4.2 Cost-Based Optimizer (CBO)

**Status:** not implemented. No plan of a query is chosen by cost.

**Implementation**: `/src/planner/cbo.zig` (statistics only)
**CANARY**: `REQ-GQL-075`

**Cost Model Components**: not implemented. `src/planner/cost_model.zig`, which
held the cardinality, I/O, CPU and network formulas once listed here, was
imported by nothing and was removed 2026-12-23. EXPLAIN shows the fixed
per-operator costs of `src/planner/cost_explain.zig`.

**Index Selection**: by rule, not by cost (4.3). `cbo.StatsRegistry`, which
collects statistics, and `index_catalog.chooseIndexForPredicate` are run by
`zig build test-gap0867` only; no query path calls them.

**Join Ordering**: not implemented. There is no enumeration of join orders, and
no code compares two orders by cost.

**`GEODE_ENABLE_QUERY_OPTIMIZER`** turns on a cache of plans
(`query_plan_cache.SharedQueryOptimizer`). Its hints are passed to the executor
(`ExecutionContext.optimizer_hints`), which does not read them.

**Adaptive Re-planning**: not implemented. `src/planner/adaptive_replan.zig`
(a threshold counter driven only by the synthetic `pipeline.runPipeline`) did
not compile on Zig 0.16, no build reached it, and it was removed
(SONNY-6511).

### 4.3 IndexOptimizer

**Status:** not implemented. `src/server/index_optimizer.zig` was never
compiled into any executable or test and was removed (SONNY-6298). Index use
is rule-based: a pattern with a UNIQUE-indexed literal-equality property is
seeked through the merge index (`src/execution/match_operations.zig`,
`zig build test-multi-pattern-index-seek`), otherwise the label is scanned.
`EXPLAIN` checks the index catalog for an index on the pattern's label and
property and reports fixed per-operator costs
(`src/execution/statement_handlers.zig`).

### 4.4 Selectivity Estimator

**Implementation**: `/src/optimizer/selectivity_estimator.zig`
**CANARY**: `REQ-GQL-084`

**Frequency Sampling**:

- Reservoir sampling for value distribution
- Hash-based deduplication
- Configurable sample size (default 1000)

**Adaptive Estimation**:

```zig
pub const AdaptiveEstimator = struct {
    sampler: FrequencySampler,
    bias_alpha: f64 = 0.2,      // Learning rate
    correction: f64 = 1.0,       // Multiplicative correction

    pub fn feedback(actual: f64) void {
        // Update correction based on prediction error
        target = actual / predicted;
        correction += bias_alpha × (target - correction);
    }
};
```

**Predicate Selectivity**:

- Equality: frequency-based
- Range: histogram estimation
- LIKE: pattern length heuristic
- NULL: dedicated null bitmap

### 4.5 PathCache

**Status (2026-11-13, SONNY-6511): not implemented.** `src/planner/path_cache.zig`
(an LRU of strings keyed by a structural hash) was driven only by the
synthetic `pipeline.runPipeline` and `plannerPathCacheLookup`, which did not
compile on Zig 0.16; no executable or running test reached it, and it was
removed. No path query result is cached. What remains is the structural key
derivation (`src/planner/structural_key.zig`), exercised by tests and the
`bench_pathcache_degree_util` benchmark only. The design below was never
built.

**Cache Key**: Structural hash of path pattern

- Start node label
- Edge type sequence
- End node label
- Path length bounds

**Cache Entry**:

```zig
struct PathCacheEntry {
    pattern_hash: u64,
    results: []PathResult,
    hit_count: u64,
    last_access: i64,
    validity_marker: u64,
}
```

**Eviction Policy**:

- LRU with frequency weighting
- Invalidation on schema changes
- Configurable size limit

**Performance**:

- Cache hit: <100ns
- Cache miss + population: ~1-10ms
- Hit rate: 60-90% for typical workloads

---

## 5. CDC & Replication Features

### 5.1 Change Data Capture (CDC) Engine

**Implementation**: `/src/streaming/cdc_enhanced.zig`
**CANARY**: `REQ-GQL-042` (47 CDC markers - highest count)

> **Status (2026-12-22).** On a standalone server, committed changes are
> captured into a tenant-bound stream read with `CALL cdc.get_events()`
> (SONNY-7111; see "Change capture and tenancy" below). In cluster mode
> change data capture is refused. The engine library beside the stream is fed
> by nothing: its own event counters stay 0 and nothing reaches a sink
> (SONNY-6572). The features below describe that engine
> library (`CDCEngine.captureChange` / `ingestChangeRecord`, exercised by its
> unit tests), not what a running server delivers.

#### CDC procedures (`CALL cdc.*`)

Every `cdc.*` procedure is **Admin only** (42501 for any other role, as the
CDC_DIAGNOSTICS / CDC_CONTROL frames), on QUIC and gRPC. `enable`, `disable`,
`start`, `stop` and `reset_guardrails`, and an attempt to run a refused
configuration procedure, write an audit record (action = the procedure name,
result success or failure); a CDC_CONTROL frame writes one with action
`CDC_CONTROL`, and a refused frame an `access_denied` record.

| Procedure | Answer |
| --- | --- |
| `cdc.enable()` | Starts the engine (idempotent). `status = 'enabled'`. 0A000 `CdcUnavailableInCluster` on a cluster member. |
| `cdc.disable()` | Stops and frees the engine (idempotent). `status = 'disabled'`. |
| `cdc.status()` | `enabled` (an engine exists), `streaming` (it runs), `event_count` (the retained change events the session may read: its tenant's, or every tenant's for an unscoped session in permissive mode; SONNY-7111). |
| `cdc.subscribe([tenant])` | SONNY-7111: binds a consumer to the session's verified tenant: `tenant`, `resume_token` (the sequence the next committed change will get). Naming another tenant is refused 42501. 55000 when CDC is not enabled. |
| `cdc.get_events([since [, tenant]])` | SONNY-7111: the retained change events of the session's tenant with `sequence >= since`, oldest first, at most 10000 per call: `sequence`, `tenant`, `graph`, `change_type` (`insert` / `update` / `delete`), `entity_type` (`node` / `edge` / `graph` / `tenant`), `entity_id`, `timestamp` (ms). `since` 0, or none, reads from the oldest retained event. Any other `since` the stream cannot continue from is refused 55000 `CdcResumeGap`. Naming another tenant is refused 42501. 55000 when CDC is not enabled. |
| `cdc.export_diagnostics()` | `event_count`, `malformed_count`, `last_seq_id` (the last sequence number assigned; 0 when none). The full engine diagnostics are the CDC_DIAGNOSTICS frame. |
| `cdc.get_guardrail_status()` | `current_epoch` (the guardrail epoch), `warn_threshold` / `abort_threshold` (the engine's malformed-record ratios, `GEODE_CDC_MALFORMED_WARN_PCT` / `_ABORT_PCT`, default 0.05 / 0.50; null with no engine), `pending_events` (buffered events: 0). |
| `cdc.reset_guardrails()` | Clears the guardrail latches; `new_epoch` is the epoch after. 55000 when CDC is not enabled. |
| `cdc.stop()` / `cdc.start()` | Stop / start the engine's worker; 55000 when CDC is not enabled. |
| `cdc.get_ordered_events`, `get_pending_events`, `check_duplicates`, `get_change_status`, `get_watermark`, `get_flush_metrics`, `get_telemetry_metrics`, `get_performance_alerts`, `get_malformed_records`, `get_corruption_analysis`, `pause`, `resume`, `set_guardrail`, `configure_adaptive_flush`, `configure_change_stream`, `set_retention_policy`, `cleanup_expired_events` | **0A000** (feature not supported): the message names the procedure, "change capture is not implemented (see SONNY-6572)" and why. Before SONNY-6570 these returned an invented event, fixed rows or fixed numbers, or changed nothing and reported success. |

**Change capture and tenancy (SONNY-7111).** While the engine runs, every
statement's committed changes are captured from its undo record (inside a
transaction at COMMIT; a ROLLBACK, or ROLLBACK TO SAVEPOINT, drops the changes
it undid) into a tenant-bound stream of the newest `GEODE_CDC_STREAM_RETAIN`
events (100000). Each event carries the tenant tag of the node or edge it
changed. While CDC captures, the QUIC write fast paths (which skip the undo
record) decline and the executor serves the write. A consumer reads only its
session's tenant's events. Under strict tenancy a session with no tenant is
refused (42501), and so are the process-wide procedures (`enable`, `disable`,
`start`, `stop`, `reset_guardrails`, `export_diagnostics`,
`get_guardrail_status`, the refused ones above) and the CDC_DIAGNOSTICS /
CDC_CONTROL frames: one tenant may not stop or inspect every tenant's capture.
`GEODE_CDC_ENABLE=1` starts the engine under strict tenancy too.

**Resuming.** To resume, pass the last `sequence` read plus 1, or a
`resume_token`. The stream is in memory and does not survive a restart.
Reading from a position is refused with 55000 `CdcResumeGap`, instead of
skipping changes, when:

- events of the session's tenant after it were evicted (more than
  `GEODE_CDC_STREAM_RETAIN` events came since);
- it is from before a server restart, or before capture was stopped or
  disabled and started again;
- a committed change could not be captured (out of memory; also logged);
- one transaction made more changes than `GEODE_CDC_STREAM_RETAIN`: none of
  them is in the stream.

Re-read the data then, and resume from a new `cdc.subscribe()` token.
Sequence numbers rise within a run but are not consecutive for a tenant. A run
starts numbering at the wall clock in microseconds since 1970, so that numbers
of an earlier run are lower. If the host's clock was set back between two runs,
a token of the earlier run can be accepted by the later one.

**Dropping a graph.** `DROP GRAPH` and `CREATE OR REPLACE GRAPH` produce one
event for each tenant that had data in the graph: `change_type` `delete`,
`entity_type` `graph`, `entity_id` 0, with the graph's name in `graph`. It
stands for the deletion of all that tenant's nodes and edges in the graph; they
get no events of their own. A graph with no data gives one event with an empty
`tenant`, which only an unscoped session reads.

**Dropping a tenant.** `CALL geode.tenant.drop` follows the same model: one
event for each tenant dropped (a cascade's children included), `change_type`
`delete`, `entity_type` `tenant`, `entity_id` 0, an empty `graph`, and the
tenant's name in `tenant`. Only an unscoped session reads it. The dropped
tenant's earlier events also stay for unscoped sessions only: a tenant created
again under the name reads none of them, and a resume position of the old tenant
is refused with 55000 `CdcResumeGap`.

**Not captured:** the data of a backup restore.

**Cluster mode.** A cluster member refuses change data capture: it does not
start with `GEODE_CDC_ENABLE=1`, `cdc.enable()`, `cdc.disable()`, `cdc.start()`,
`cdc.stop()` and `cdc.reset_guardrails()` answer 0A000 `CdcUnavailableInCluster`, and `cdc.status()` reports `enabled` and `streaming`
false. A member applies its writes from the Raft log, which does not pass
through the capture, and applies the entries after its last snapshot again when
it restarts, with nothing durable to tell them from new ones. A server with
`GEODE_CLUSTER_TOKEN` alone (client authentication, no node id and no peers) is
not a cluster member.

The gRPC service serves the CDC frames under the names `src/proto/geode.proto`
declares, `/geode.GeodeService/GetCdcDiagnostics` and
`/geode.GeodeService/ControlCdc`. The undeclared `/CdcDiag` / `/CdcCtrl`
aliases are no longer served (SONNY-6593; they answer UNIMPLEMENTED).

**Core Features** (engine library; see the status note above):

- Real-time change event streaming
- Multiple sink support: Kafka, Webhook, File (plus an in-memory sink for testing). Kinesis and Pub/Sub are **planned, not implemented** — configuring them fails loud at startup with `error.SinkNotImplemented` (GAP-0872)
- Adaptive batching and backpressure
- Guaranteed ordering per entity
- Resume token support for fault tolerance

**Change Event Structure**:

```zig
pub const ChangeEvent = struct {
    timestamp: i64,
    transaction_id: u64,
    sequence: u64,              // Global monotonic
    change_type: ChangeType,    // insert/update/delete
    entity_type: EntityType,    // node/edge/property/label
    entity_id: u64,
    before: ?[]const u8,        // JSON before-image
    after: ?[]const u8,         // JSON after-image
    metadata: StringHashMap([]const u8),
};
```

**CDC Configuration**:

```zig
pub const CDCConfig = struct {
    enabled: bool = false,
    sinks: []CDCSink,
    retention_period_ms: i64 = 7 * 24 * 60 * 60 * 1000, // 7 days

    // Batching
    batch_size: u32 = 1000,
    flush_interval_ms: u32 = 1000,

    // Adaptive flush
    adaptive_flush: bool = false,
    min_batch_size: u32 = 256,
    max_batch_size: u32 = 32_000,
    adapt_window_events: u32 = 4_000,

    // Backpressure
    pending_backpressure_watermark: u64 = 0,  // 0 = disabled
    adaptive_backpressure: bool = false,
    backpressure_high_pct: f64 = 0.85,
    backpressure_low_pct: f64 = 0.30,

    // Filters
    filter_patterns: ?[]const u8 = null,
    include_before_image: bool = true,
    include_metadata: bool = true,
};
```

**Adaptive Batching Algorithm**:

1. Monitor event rate over window (e.g., 4000 events)
2. If rate > threshold: increase batch size (up to max)
3. If rate < threshold: decrease batch size (down to min)
4. Step size: 25% multiplicative adjustment

**Backpressure Management**:

- Watermark-based: trigger when pending > watermark
- Adaptive watermark adjustment: shrink at 85%, grow at 30%
- Range: 1,000 to 512,000 events
- Prevents memory exhaustion under load

**WAL Tail Optimization**:

- Direct WAL tail reading (bypass page manager)
- Malformed record detection with diagnostics
- Snapshot interval for debugging (default every 100 malformed)
- Hash retention for first N malformed payloads

**Ordering Guarantees**:

- Per-entity ordering: events for same entity are ordered
- Transaction boundary markers
- Global sequence numbers for external ordering

**Resume Token Format**:

```
{lsn}:{sequence}:{timestamp}
```

**Performance**:

- Event capture: none — no write is captured (SONNY-6570 / SONNY-6572), so
  there is no per-write overhead to report and no server-side sink
  throughput. The library's own benchmarks (`tests/benchmark_cdc_*.zig`)
  measure the engine fed directly, not a server.

### 5.2 Kafka Integration

**Configuration**:

```zig
pub const KafkaConfig = struct {
    brokers: []const u8,
    topic: []const u8,
    compression: enum { none, gzip, snappy, lz4, zstd } = .snappy,
    batch_size: u32 = 16384,
    linger_ms: u32 = 100,
    acks: enum { none, leader, all } = .all,
};
```

**Features**:

- Automatic partitioning by entity_id
- Compression: snappy (best balance), zstd (best ratio)
- Delivery guarantees: at-least-once (acks=all)
- Idempotent producer support

### 5.3 Kinesis / Pub/Sub (planned — fail-loud)

AWS Kinesis and Google Pub/Sub sinks are **not implemented**. A `KinesisConfig`
type exists for the planned surface, but there is no authenticated client
behind it. As of GAP-0872, configuring a `kinesis` or `pubsub` CDC sink fails
at engine construction with `error.SinkNotImplemented` (previously these sinks
accepted events and silently discarded them). Regression:
`tests/test_gap0872_cdc_sinks.zig` (`zig build test-gap0872`).

### 5.4 Webhook Sink

**Configuration**:

```zig
pub const WebhookConfig = struct {
    url: []const u8,
    method: enum { POST, PUT } = .POST,
    headers: StringHashMap([]const u8),
    retry_count: u32 = 3,
    timeout_ms: u32 = 5000,
};
```

**Features**:

- Custom HTTP headers
- Automatic retry with exponential backoff
- Timeout handling
- Batched events in single payload

---

## 6. Network Transport Layer

### 6.1 QUIC Protocol

**Implementation**: `/src/transport/quic.zig`
**CANARY**: `REQ-GQL-074` (35 transport markers)

**Why QUIC?**

- Built-in TLS 1.3 encryption (mandatory)
- Multiplexed streams (no head-of-line blocking)
- 0-RTT connection resumption
- Connection migration (WiFi → cellular)
- Congestion control improvements

**Transport Configuration**:

```zig
pub const Config = struct {
    address: []const u8 = "0.0.0.0",
    port: u16 = 7567,
    max_connections: usize = 10000,
    idle_timeout_ms: u64 = 30000,
    max_stream_data: u64 = 10 * 1024 * 1024,  // 10MB per stream
    max_data: u64 = 100 * 1024 * 1024,        // 100MB per connection
    cert_path: []const u8 = "certs/server.crt",
    key_path: []const u8 = "certs/server.key",
    ca_path: ?[]const u8 = null,
};
```

**Auto-Generated Certificates**:

- Self-signed certificate generation via OpenSSL
- Fallback to insecure mode if OpenSSL unavailable (dev only)
- Production requires valid certificates

**Stream Management**:

- Bidirectional streams for request-response
- Unidirectional streams for push notifications
- Stream prioritization

**Flow Control**:

- Per-stream and per-connection limits
- Automatic window scaling
- Backpressure signaling

**Security**:

- TLS 1.3 mandatory (no plaintext mode)
- Certificate validation
- Perfect forward secrecy
- ALPN negotiation: "geode/1.0"

**Performance**:

- Connection setup: ~1-2 RTT (0-RTT for resumed)
- Throughput: 100-500 MB/s (network limited)
- Latency: <1ms for local, 10-100ms cross-region
- Max connections: 10,000+ per server

### 6.2 Binary Protocol

**Frame Format**:

```
[Magic (4)][Version (2)][Type (1)][Flags (1)][Length (4)][Payload]
```

**Magic**: `0x47454F44` ("GEOD" in ASCII)

**Frame Types**:

- `0x01`: HELLO (capability negotiation)
- `0x02`: QUERY (GQL query execution)
- `0x03`: RESPONSE (query results)
- `0x04`: ERROR (error response)
- `0x05`: PING/PONG (keepalive)
- `0x06`: GOODBYE (graceful shutdown)

**Flags**:

- `0x01`: Compressed (reserved — no frame-level compression is implemented;
  backup payload compression is gzip-only, see GAP-0880)
- `0x02`: Encrypted (additional layer beyond TLS)
- `0x04`: Fragmented (multi-frame message)
- `0x08`: Priority (high-priority frame)

**Payload Encoding**:

- Values: MessagePack format
- Graphs: Custom compact format
- Binaries: Length-prefixed

---

## 7. Security & Encryption

### 7.1 Transparent Data Encryption (TDE)

**Implementation**: page and WAL encryption are the storage engine's
(`graph_storage`, `PageEncryption`), keyed by `GEODE_TDE_KEY` in
`graph_store.initGlobalAdapter`; `/src/security/tde.zig` holds the `tde.*`
procedures (gated by `GEODE_ENABLE_TDE`), not the page encryption.
**CANARY**: `REQ-GQL-TDE-*`

**Encryption Modes**:

- **Page-Level**: AES-256-GCM per page, the nonce derived from the page id, file id and a per-page write count (SONNY-6435: was described as XTS-AES-256)
- **WAL-Level**: AES-256-GCM for log records
- **Backup-Level**: AES-256-GCM over the whole backup payload under `GEODE_TDE_KEY` when it is set (no envelope or derived backup key; an unusable key fails the backup). Without `GEODE_TDE_KEY` backups are unencrypted (SONNY-6355)

**Keys**: one 256-bit key, `GEODE_TDE_KEY`, used for pages, WAL and
backups alike. There is no hierarchy of derived data, WAL and backup keys in
the server (`src/security/tde_hierarchy.zig` is compiled only by a test).

**Performance Overhead** (measured, `zig build test-sonny6435-tde-overhead`,
[TDE_FILE_LEVEL_ENCRYPTION.md](TDE_FILE_LEVEL_ENCRYPTION.md#measured-overhead)):

- With the default per-commit WAL fsync: about +1% (fsync-bound on the measuring host)
- On the commit path without fsync (`GEODE_WAL_SYNC=deferred`): about +29%
- On reads that miss the buffer pool: about +60%

### 7.2 Key Management System (KMS)

**Implementation**: `/src/security/kms.zig` (`KMSProvider`),
`/src/security/kms_remote.zig` (a remote KMS prototype over QUIC). Neither
supplies a key to the server: the page and WAL key is `GEODE_TDE_KEY`, the FLE
master key `GEODE_MASTER_KEY`, both from the environment
([KMS_PROVIDER_SYSTEM.md](KMS_PROVIDER_SYSTEM.md), "TDE-KMS Integration — Not
Implemented").

**Providers** (`KMSProvider`, corrected SONNY-6435):

1. **External** (`external_kms`): an in-process deterministic stand-in, compiled into test builds only (SONNY-6442)
2. HashiCorp Vault, AWS KMS and Azure Key Vault configurations are refused (`error.UnsupportedProvider`); there is no GCP provider, and no `local_dev` provider (removed in SONNY-6448: its wrapping key was derived from the key id)

**Remote KMS prototype** (`kms_remote.zig`): `Generate`, `Unwrap` and
`PrivUnwrap` of AES-256-GCM envelopes, and an Ed25519 attestation the client
verifies under a pinned key over its own nonce (SONNY-6435) and the TLS
channel's RFC 8446 exporter value (SONNY-6442). The client verifies the
server's certificate against a CA bundle (`Options.ca_cert_path`) and
refuses to connect without one; unconnected, it refuses every operation. The
attested hash is the KEK identifier HKDF-SHA256(KEK, salt
`GEODE-KMS-KEK-ID-V1`). No server path uses it. There is no key rotation with re-encryption and no audit
integration.

### 7.3 Row-Level Security (RLS)

**Implementation**: `/src/security/rls_core.zig` (the `rls` module: policies, expression bytecode, temporal and IPv4 CIDR conditions, policy cache), wired into the MATCH loop through `passesRLSExprFilter` (`src/execution/match_operations.zig`); label-level post-result filter in `/src/server/rls_filter.zig`. The struct and function below are illustrative, not the source.

**Policy Types**:

1. **Attribute-Based**: Rules on node/edge properties
2. **Role-Based**: User role membership
3. **Temporal**: Time-based access windows
4. **Contextual**: Request context (IP, location)

**Policy Example**:

```zig
pub const SecurityPolicy = struct {
    name: []const u8,
    entity_type: EntityType,  // node/edge
    label: []const u8,
    operation: Operation,     // SELECT/INSERT/UPDATE/DELETE
    predicate: Expression,

    // Advanced features
    temporal_constraint: ?TemporalConstraint,
    ip_whitelist: ?[][]const u8,
    data_classification: ?DataClassification,
};
```

**Policy Evaluation**:

```zig
pub fn evaluatePolicy(
    policy: *SecurityPolicy,
    user: *User,
    entity: *Entity,
    context: *RequestContext
) bool {
    // 1. Check operation permission
    if (!user.hasPermission(policy.operation)) return false;

    // 2. Evaluate predicate expression
    if (!evaluateExpression(policy.predicate, entity)) return false;

    // 3. Check temporal constraints
    if (policy.temporal_constraint) |tc| {
        if (!isWithinTimeWindow(tc, context.timestamp)) return false;
    }

    // 4. Check IP whitelist
    if (policy.ip_whitelist) |whitelist| {
        if (!isIPAllowed(context.client_ip, whitelist)) return false;
    }

    return true;
}
```

**Performance**:

- Policy evaluation: <10μs per policy
- Expression compilation: JIT to bytecode
- Policy cache: a row-level decision is not cached (the verdict depends on
  the row, and the cache key has none; SONNY-6377)
- Minimal query overhead (<5%)

### 7.4 Multi-Factor Authentication (MFA)

**Implementation**: `/src/security/mfa.zig`

**MFA is not enforced at login (SONNY-6602).** HELLO (QUIC and gRPC)
never asks for a TOTP code or a recovery code, and
`SecurityManager.authenticateWithMFA` has no production caller. The
methods below are enrolled and checked on request by the
`geode.auth.mfa_*` procedures (whose results carry a `warning` column
saying so); wiring them into login is story SONNY-6604. See
[USER_AUTH.md](USER_AUTH.md#mfa-is-not-enforced-at-login).

**Supported Methods** (library and procedures; not at login):

1. **TOTP**: Time-based one-time passwords (RFC 6238) — implemented (`src/security/mfa.zig`)
2. **Recovery codes**: one-time backup codes — issued by `mfa_setup` and
   redeemable only through `SecurityManager.authenticateWithMFA`, which
   nothing calls yet

Planned (not implemented): SMS codes, email codes, hardware tokens (U2F/FIDO2).

**Step-Up MFA** (GAP-0884):

- `SecurityManager.requireStepUp` decides elevation from an explicit
  operation classification (read / write / admin / security_admin) of real
  procedure and auth-DDL identifiers — `classifyOperation` in
  `src/security/geode_auth_lib.zig`; unknown operations fail closed.
- Note: this is a library-level policy API; wiring it into the statement /
  procedure dispatch path as an enforcement gate is planned, not yet done.
- Regression: `zig build test-gap0884`.

**Risk-Based MFA** (scaffold only): `src/security/mfa_risk.zig` computes a
risk score from deterministic placeholder factors. Real signals (login
location, device fingerprint, behavioral history) are planned, not wired.

**Recovery Codes** (no login redeems them yet, SONNY-6604):

- One-time use backup codes (in `SecurityManager.authenticateWithMFA`)
- Secure generation; held as SHA-256 digests (SONNY-6600)
- `geode.auth.mfa_verify` is rate limited (five failures, five-minute
  lockout) and fails closed: an attempt that cannot be counted is refused
  with 53000 without checking the code (SONNY-6602)

### 7.5 Audit Logging

**Implementation**: `src/security/audit.zig`, `src/server/query_audit.zig`;
reference: [AUDIT_LOGGING.md](AUDIT_LOGGING.md)

What is recorded:

- Always: security events (user, role, grant and policy changes, TDE and
  tenant administration, backup and restore) in the `__geode_security`
  graph's log, `<data dir>/<graph uuid>/audit.jsonl`.
- When `GEODE_AUDIT_GRAPHS` lists the graph: every statement run on it, in
  that graph's log, with the end of each transaction. Off by default. A record
  names the user, tenant, session, graph, kind of statement, result and row
  count, never the statement's text or a hash of it.

Each log is a local JSON Lines file with a hash chain and Ed25519-signed
digests, checked with `geode audit verify`. The server sends audit records
nowhere else (no syslog, Elasticsearch, Splunk or CloudWatch), writes them on
the thread that serves the statement, and rotates the files without deleting any.

---

## 8. Performance Characteristics

### 8.1 Query Performance

**Simple Queries** (indexed):

- Point lookup: <1ms (typically 100-500μs)
- Short path (1-2 hops): 1-5ms
- Aggregation (10k rows): 5-20ms

**Complex Queries**:

- Multi-hop path (3-5 hops): 10-100ms
- Large aggregation (1M rows): 100-500ms
- Graph algorithm (PageRank 10k nodes): 500ms-2s

**Vector Similarity**:

- HNSW vs sequential scan: 10-100x faster
- 10k vectors, 10-NN: 1-5ms
- 1M vectors, 10-NN: 10-50ms

**Full-Text Search**:

- Single term: 10-50μs
- Multi-term boolean: 100-500μs
- Phrase query: 200-1000μs

### 8.2 Write Performance

**Single Writes**:

- Node insert: 100-500μs (with WAL)
- Edge insert: 200-800μs (with index updates)
- Property update: 50-300μs

**Bulk Writes** (batched):

- Throughput: 50,000-200,000 writes/sec
- Latency: 20-50μs per write (group commit)

**Transaction Throughput**:

- Read-only: 100,000 txn/sec
- Read-write: 10,000-50,000 txn/sec
- Write-heavy: 5,000-20,000 txn/sec

### 8.3 Scalability

**Vertical Scaling**:

- CPU cores: Linear scaling to 64 cores
- Memory: Tested up to 512GB
- Disk: 10-50TB single instance

**Horizontal Scaling**: not implemented. A cluster (`GEODE_CLUSTER_TOKEN`)
replicates the documented write slice to every node through Raft; it does
not shard data, route queries to shards, or promote shard replicas (nothing
in production fills the coordinator's shard table; SONNY-6459), and its
membership is the static `--peers` list. See
[DISTRIBUTED_QUERY_COORDINATION.md](DISTRIBUTED_QUERY_COORDINATION.md).

**Concurrent Users**:

- 10,000+ connections supported
- Connection pooling recommended
- Resource limits per user

### 8.4 Resource Utilization

**Memory**:

- Page cache: 50-80% of RAM
- Index cache: 10-20% of RAM
- Transaction metadata: <1% of RAM
- Security overhead: <2% of RAM

**CPU**:

- Query execution: 60-80%
- Index maintenance: 10-20%
- WAL/checkpointing: 5-10%
- Security/encryption: <5%

**Disk I/O**:

- Sequential write (WAL): 100-500 MB/s
- Random read (pages): 10-50k IOPS
- Sequential scan: 500-2000 MB/s

**Shutdown** (see [Stopping the Server](#15-stopping-the-server)):

- `GEODE_SHUTDOWN_DRAIN_TIMEOUT_MS` (default 30000): how long a stop waits for open connections
- `GEODE_CLEAN_SHUTDOWN_FLUSH_TIMEOUT_MS` (default 1800000, at least 5000): how long the flush may take before the server exits with 75

**Network**:

- QUIC overhead: <5% of bandwidth
- Compression: 3-5x reduction for graphs
- Throughput: Network-limited (1-10 Gbps typical)

### 8.5 Benchmark Results

**TPC-H Adapted** (graph equivalent):

- Q1 (aggregation): 50-200ms
- Q2 (join): 100-500ms
- Q3 (complex): 200-1000ms

**LDBC SNB** (social network):

- Short reads: <10ms (99th percentile)
- Complex reads: <100ms (99th percentile)
- Writes: <5ms (99th percentile)

**Custom Graph Workloads**:

- 2-hop friends: 5-20ms
- Recommendation (collaborative filtering): 50-200ms
- PageRank (10k nodes): 500ms-1s
- Connected components: 100ms-2s

---

## Appendix A: CANARY Marker Summary

Total CANARY markers: 1284 tracking governance compliance

**Top 10 Features by CANARY Count**:

1. **CDC Engine** (47 markers): the CDC engine library (adaptive backpressure); a standalone server captures committed changes into a separate tenant-bound stream (section 5.1)
2. **Network Transport** (35 markers): QUIC protocol implementation
3. **Query Planner** (27 markers): Cost-based query optimization
4. **Governance** (25 markers): CANARY system itself
5. **PathCache**: not implemented (structural key only; see 4.5)
6. **Cost-Based Optimizer** (20 markers): Query plan cost estimation
7. **Authentication** (18 markers): RBAC/ABAC (MFA library and procedures; not enforced at login, SONNY-6604)
8. **Full-Text Search** (15 markers): BM25 ranking with inverted index
9. **Storage Constraints** (13 markers): Schema validation engine
10. **Transaction Management** (12 markers): markers on `src/transactions/manager.zig`, which only tests compile (no isolation levels or SSI in the server)

**Status Distribution**:

- TESTED: 85% (with automated test evidence)
- BENCHED: 10% (with performance benchmarks)
- IMPL: 5% (implemented, pending test coverage)

---

## Appendix B: Configuration Reference

### Environment Variables

**Storage**:

- `GEODE_DATA_DIR`: Data directory path (default, per-user: `$XDG_STATE_HOME/geode`, else `$HOME/.local/state/geode`, else `$TMPDIR/geode-<uid>` (TMPDIR when absolute, else `/tmp`), which must be a 0700 directory of this user; SONNY-6325)
- `GEODE_TDE_KEY`: Page and WAL encryption key (exactly 64 hex characters); unset runs without page encryption
- `GEODE_MASTER_KEY` / `GEODE_MASTER_KEY_FORMAT`: Field-level encryption master key and its format ([FIELD_LEVEL_ENCRYPTION.md](FIELD_LEVEL_ENCRYPTION.md))

The server reads none of `GEODE_PAGE_SIZE`, `GEODE_DISK_ENCRYPTION`,
`GEODE_DISK_KEY_HEX` (corrected 2026-11-12, SONNY-6430).

**WAL**:

- `GEODE_WAL_SYNC`: `each_commit` (default, fsync per commit) or `deferred` (durable at the next checkpoint; replayable bulk loads only)

**Checkpoints** (SONNY-6523 item 6):

- `--persist-interval <ms>` (default 30000): the persistence tick. Every tick
  syncs the WAL and runs a light (O(dirty)) checkpoint, which flushes the
  dirty pages and truncates the WAL. It goes through the graph's 16 shards one
  after the other and lets waiting writers in between two of them once it has
  held the graph for 10 ms, so a write waits for a shard or two, not for the
  whole checkpoint. This is the checkpoint cadence; nothing
  else turns it off. A tick that cannot checkpoint is counted
  (`adapter_checkpoint_failures_total` in the runtime metrics) and logged at
  ERROR once per distinct cause, again at most every 10 minutes while the
  same cause repeats, and once when checkpoints succeed again. A checkpoint
  runs only on a shard with something to write, so after a crash restart a
  shard nothing has made dirty keeps the WAL that recovery replayed, through
  every tick and the clean shutdown, until its next checkpoint runs. Its
  records lie below the checkpoint frontier recovery advanced (the data is in
  the flushed pages) and the next recovery skips them: disk use, not lost
  data (graph-storage; SONNY-6595 item 5, docs/KNOWN_TEST_ISSUES.md).
- `GEODE_CHECKPOINT_OPS` (default 50000) and `GEODE_CHECKPOINT_INTERVAL_MS`
  (default 60000): extra triggers for bulk ingest (the fast paths and group
  commit), which a tick may not keep up with: a light checkpoint as soon as
  that many bulk operations are pending, or when that long has passed since
  the last checkpoint (or since the server opened its data directory) with
  bulk operations pending. They add checkpoints; they do not delay or stop
  the tick's. To run without checkpoints until shutdown (tests that need a
  crash to replay the WAL), give a long `--persist-interval`.

The server reads none of `GEODE_WAL_ENCRYPTION`, `GEODE_WAL_SEGMENT_SIZE`,
`GEODE_WAL_FLUSH_MODE`, `GEODE_WAL_FLUSH_EVERY_N`, `GEODE_WAL_FLUSH_WINDOW_MS`
(corrected 2026-11-12, SONNY-6430): the WAL is encrypted with
`GEODE_TDE_KEY`, and its segmenting and flushing are the storage engine's own.

**Network**:

- `GEODE_PORT`: QUIC port when `--listen` is not given (binds `0.0.0.0:<port>`; default 3141; an invalid value refuses startup)
- `GEODE_METRICS_PORT` / `GEODE_METRICS_BIND`: Prometheus `/metrics` and `/health` listener (off when the port is unset or empty; an invalid value refuses startup). In Kubernetes a service named `geode-metrics` makes the kubelet set `GEODE_METRICS_PORT=tcp://<address>:<port>` in every pod of its namespace: set `enableServiceLinks: false` in the pod spec, or set the variable there yourself
- `GEODE_QUIC_HELLO_READ_TIMEOUT_MS` (default 5000; 1000 before 2026-12-22): from the opening of a connection's first stream until a HELLO authenticates it, not counting the server's own password check; PINGs and refused logins do not extend it, and a HELLO that had arrived by then is still answered. Until it has authenticated a connection holds one of `GEODE_QUIC_CONNECTION_ADMISSION_THREADS` admission threads (default 4096); past that number new connections are refused
- `GEODE_QUIC_MAX_LOGINS_PER_IP` (default: a quarter of `GEODE_QUIC_CONNECTION_ADMISSION_THREADS`, at least 64, so 1024 unless changed): connections of one client address that have not logged in yet (the addresses of an IPv6 /64 count as one, except in `fe80::/64` and `64:ff9b::/96`, where each counts by itself); one more is closed at once, with one warning in the log. A connection that has logged in is not counted. A login takes well under a second, so clients behind one NAT address or proxy reach it only when about a thousand of them connect at the same moment, after a network failure for example; those refused must try again. When more users than that share an address, set it to the number that may reconnect at once, and `GEODE_QUIC_CONNECTION_ADMISSION_THREADS` to several times that; at or above the number of admission threads it has no effect. A value that is not a positive integer refuses startup
- QUIC key updates have no variable: a connection whose client updates its keys far more often than its packets need is closed within seconds. One that has not opened a stream yet is not looked at. An update costs the server about 2 microseconds and the client one packet, so such a client needs some 500,000 packets a second to keep one core busy: limit packet floods in front of the server
- `GEODE_GRPC_MAX_CONNS_PER_IP`, `GEODE_GRPC_HANDSHAKE_TIMEOUT_MS`, `GEODE_GRPC_LOGIN_TIMEOUT_MS`, `GEODE_GRPC_WRITE_TIMEOUT_MS`: see [GRPC_TRANSPORT.md](GRPC_TRANSPORT.md#connection-limits)

The listen address and the TLS certificate are options, not variables:
`--listen <host:port>`, `--cert <path>`, `--key <path>`.

**Security**:

- `GEODE_AUDIT_GRAPHS`: the graphs whose statements are audited, comma separated, `*` for every user graph; unset or empty: none (see [AUDIT_LOGGING.md](AUDIT_LOGGING.md#statement-auditing-geode_audit_graphs))
- `GEODE_AUDIT_ROTATE_BYTES` (default 104857600; 0: never), `GEODE_AUDIT_MAX_BYTES` (default 0: no limit): size at which an audit log is rotated, and the most one user graph's log may take before the graph's statements are refused; a rotation size of 0 or above the limit refuses startup (see [AUDIT_LOGGING.md](AUDIT_LOGGING.md#limiting-the-size-geode_audit_max_bytes))
- `GEODE_AUDIT_LOG_PATH`: Audit log file (default `<data dir>/audit.jsonl`)
- `GEODE_ENABLE_MFA`: MFA feature flag (`src/util/feature_flags.zig`)

Corrected 2026-11-12 (SONNY-6435): the server reads none of `CDC_ENABLED`,
`CDC_SINKS`, `CDC_BATCH_SIZE`, `CDC_ADAPTIVE_FLUSH`, `GEODE_LISTEN_ADDR`,
`GEODE_LISTEN_PORT`, `GEODE_TLS_CERT`, `GEODE_TLS_KEY`, `GEODE_MFA_ENABLED`
or `GEODE_KMS_PROVIDER`; it has no KMS provider setting (section 7.2).

### Number Variables

These settings are environment variables only. Each takes a whole number without
a unit; a name ending in `_MS` is in milliseconds. `geode serve` refuses to start
(exit 2) on any other value, such as `10s` or `10`, and on one outside the
range, and names the variable. Out of a range marked "adjusted" it takes the
nearest value in it and prints a warning that says which. An empty variable
counts as unset. The defaults are those of a release build.

| Variable | Default | Range | Meaning |
| ---------- | --------- | ------- | --------- |
| `GEODE_METRICS_PORT` | unset | 1 to 65535 | port of the Prometheus `/metrics` and `/health` listener (`GEODE_METRICS_BIND` is its address); unset, there is none |
| `GEODE_QUIC_POLL_WORKERS` | 16 | 1 to 64 | threads that poll the QUIC endpoint |
| `GEODE_QUIC_STREAM_WORKERS` | 64 | 2 to 64 | stream worker threads |
| `GEODE_QUIC_STREAM_QUEUE_CAPACITY` | 8192 | 64 to 65536 | streams that wait for a worker |
| `GEODE_QUIC_STREAM_IDLE_REAP_MS` | 0 | 0 to 3600000 | an idle stream is closed after this time; 0 = with its connection (`--idle-timeout`) |
| `GEODE_QUIC_ACCEPTOR_WORKERS` | 64 | 2 to 64 | threads that accept connections |
| `GEODE_QUIC_CONNECTION_WORKERS` | 64 | 2 to 64 | connection worker threads |
| `GEODE_QUIC_CONNECTION_ADMISSION_THREADS` | 4096 | 2 to 4096 | threads that admit connections (HELLO) |
| `GEODE_QUIC_ADMISSION_STACK_MB` | 8 | 8 to 536870912, adjusted | stack of an admission thread, MiB |
| `GEODE_QUIC_MAX_GLOBAL_STREAM_THREADS` | 1024 | 1 to 65536 | stream threads in all |
| `GEODE_QUIC_DETACHED_FIRST_STREAM_THREADS` | 256 | 1 to 65536 | threads for the first streams of connections |
| `GEODE_QUIC_COOPERATIVE_FIRST_STREAM_WORKERS` | 512 | 1 to 512, adjusted | workers of the cooperative first-stream scheduler |
| `GEODE_QUIC_MUTATION_ADMISSION_CAP` | 80 | 1 to 512 | shard-parallel `MERGE` statements admitted at once |
| `GEODE_QUIC_STALL_CANCEL_MS` | 60000 | 1000 to 3600000, adjusted | the reads of a connection that has read no message for this long are cancelled (57014) |
| `GEODE_QUIC_HELLO_READ_TIMEOUT_MS` | 5000 | 1 to 9223372036854 | time from a QUIC stream's opening to its login |
| `GEODE_QUIC_DESTROY_BATCH` | 64 | 0 to 1000000 | closed connections freed per poll cycle; 0 = the QUIC library's own rule |
| `GEODE_QUIC_DRAIN_PACKETS` | 0 | 0 to 1000000 | packets read from the socket per poll cycle; 0 = the QUIC library's own rule |
| `GEODE_QUIC_INITIAL_BUDGET` | 0 | 0 to 1000000 | new connections handled per poll cycle; 0 = the QUIC library's own rule |
| `GEODE_QUIC_PARALLEL_WORKERS` | 0 | 0 to 64 | threads that serialize results; 0 = none |
| `GEODE_QUIC_PARALLEL_QUEUE_CAPACITY` | 4096 | 64 to 4294967295 | queue of those threads |
| `GEODE_ACCEPTOR_WATCHDOG_RX_BYTES` | 1 | 1 to 18446744073709551615 | bytes waiting in the UDP socket at which the watchdog suspects a stuck acceptor |
| `GEODE_ACCEPTOR_WATCHDOG_DEADLINE_MS` | 30000 | 1000 to 600000, adjusted | time without progress after which it ends the process |
| `GEODE_LSP_LOGIN_TIMEOUT_MS` | 30000 | 100 to 3600000 | a connection to the LSP listener that has not logged in by then is closed |
| `GEODE_LSP_IDLE_TIMEOUT_MS` | 28800000 | 0 to 9223372036854 | an LSP session that sends no message for this long is closed; 0 = none is |
| `GEODE_LSP_MAX_LOGINS` | 32 | 1 to 1024 | LSP connections that have not logged in; one more closes one of the address that has most, the oldest that sent no password first, never one whose password is being checked |
| `GEODE_LSP_MAX_SESSIONS` | 256 | 1 to 4096 | logged-in LSP sessions; more connections are closed, and a login beyond it is refused |
| `GEODE_LSP_MAX_SESSIONS_PER_USER` | 64 | 1 to 4096 | logged-in LSP sessions of one user; a login beyond it is refused |
| `GEODE_DATA_DIR_LOCK_TIMEOUT_MS` | 15000 | 0 to 600000 | wait for another process to release the data directory; 0 = do not wait |
| `GEODE_SHUTDOWN_DRAIN_TIMEOUT_MS` | 30000 | 0 to 86400000 | a stopping server waits this long for running requests |
| `GEODE_CLEAN_SHUTDOWN_FLUSH_TIMEOUT_MS` | 1800000 | 5000 to 86400000 | a stopping server that has not written its data by then exits |
| `GEODE_SCAN_QUERY_TIMEOUT_MS` | 300000 | 0 to 9223372036854 | time limit of a read over QUIC or gRPC, its waits and the fetching of its pages included (57014); 0 = none |
| `GEODE_SCAN_SNAPSHOT_MAX_BYTES` | 67108864 | 1 to 18446744073709551615 | bytes of changed nodes kept for one running read, four times that for all (53200) |
| `GEODE_SCAN_CURSOR_IDLE_SECONDS` | 60 | 1 to 9223372036 | a streamed read whose next page is not fetched for this long ends (24000), seconds |
| `GEODE_SCAN_CURSORS_PER_USER` | 256 | 1 to 4294967295 | streamed reads of one user that may wait for a fetch |
| `GEODE_SCAN_CURSORS_PER_GRAPH` | 1024 | 1 to 4294967295 | streamed reads of one graph that may |
| `GEODE_GRAPH_WRITE_LOCK_TIMEOUT_MS` | 120000 | 0 to 9223372036854 | wait of a write for the statements that run on its graph (40001) |
| `GEODE_INLINE_RESULTS_MAX_ROWS` | 1000 | 0 to 4294967295 | rows per page sent with the answer to a query; 0 = 1000 |
| `GEODE_MATCH_MAX_RESULTS` | unset | 1 to 18446744073709551615 | most rows of one MATCH; unset = no limit |
| `GEODE_MATCH_MAX_FRONTIER` | unset | 1 to 18446744073709551615 | most paths a MATCH keeps while it expands; unset = no limit |
| `GEODE_READ_EXECUTOR_BUDGET_MB` | 8192 | 0 to 17592186044415 | memory of one read, MiB; 0 = no limit |
| `GEODE_WRITE_EXECUTOR_BUDGET_MB` | 8192 | 0 to 17592186044415 | memory of one write statement, with what the transaction it runs in holds already, and of all sessions' open transactions and running write statements together (a transaction whose changes need no more than 1 MiB to undo is not refused for the others), MiB; past it 53200; 0 = no limit |
| `GEODE_AST_CACHE_SIZE` | 2048 | 0 to 4294967295 | parsed statements kept; 0 = none |
| `GEODE_AST_CACHE_BYTES` | 268435456 | 0 to 18446744073709551615 | memory of those statements, bytes; 0 = no limit |
| `GEODE_PLAN_CACHE_SIZE` | 512 | 0 to 4294967295 | plans kept; 0 = none |
| `GEODE_BUFFER_POOL_PAGES` | 1024 | 1 to 4294967295 | buffer pool pages per shard |
| `GEODE_NODE_CACHE_ENTRIES` | 1000000 | 0 to 18446744073709551615 | nodes cached |
| `GEODE_ADJ_CACHE_ENTRIES` | 1000000 | 0 to 18446744073709551615 | adjacency lists cached |
| `GEODE_EDGE_CACHE_ENTRIES` | 1000000 | 0 to 18446744073709551615 | edges cached |
| `GEODE_CHECKPOINT_OPS` | 50000 | 0 to 18446744073709551615 | bulk operations that start a checkpoint (see Checkpoints) |
| `GEODE_CHECKPOINT_INTERVAL_MS` | 60000 | 0 to 9223372036854 | time that starts one (see Checkpoints) |
| `GEODE_CHECKPOINT_MAX_PENDING` | 4 x `GEODE_CHECKPOINT_OPS` | 0 to 18446744073709551615 | bulk operations pending at which writers wait for a checkpoint |
| `GEODE_GROUP_COMMIT_COALESCE_US` | 500 | 0 to 5000, adjusted | a group commit waits this long for more writes, microseconds |
| `GEODE_GROUP_COMMIT_ACTIVE_SHARDS` | 16 | 1 to 16 | shards that group commit writes to at once |
| `GEODE_HYDRATION_SCAN_WORKERS` | CPUs, at most 16 | 1 to 16 | threads that read a graph when it is opened |
| `GEODE_HYDRATION_MERGE_WORKERS` | CPUs, at most 4 | 1 to 4294967295 | threads that build its indexes; 1 = one after another |
| `GEODE_HYDRATION_INFLIGHT_SHARDS` | 3 | 1 to 4294967295 | shards in work at once while a graph is opened |
| `GEODE_TS_RETENTION_DAYS` | 0 | 0 to 106751991167 | time-series points older than this are dropped; 0 = none are |
| `GEODE_CDC_STREAM_RETAIN` | 100000 | 1 to 4294967295 | events kept per change stream |
| `GEODE_CDC_MALFORMED_SNAPSHOT_INTERVAL` | 100 | 1 to 10000 | one in this many malformed records is kept for diagnosis |
| `GEODE_AUTH_CACHE_SIZE` | 256 | 0 to 4294967295 | verified logins cached; 0 = none |
| `GEODE_PASSWORD_MIN_LENGTH` | 20 | 20 to 256, adjusted | shortest password ([USER_AUTH.md](USER_AUTH.md)) |
| `GEODE_PASSWORD_MIN_WORDS` | 3 | 2 to 128, adjusted | fewest words of a passphrase |
| `GEODE_RAFT_SNAPSHOT_ENTRIES` | 10000 | 0 to 18446744073709551615 | Raft log entries that start a snapshot |
| `GEODE_RAFT_SNAPSHOT_BYTES` | 67108864 | 0 to 18446744073709551615 | Raft log bytes that start a snapshot |
| `GEODE_RAFT_DEAD_CONN_REAP_MS` | 30000 | 0 to 9223372036854 | a silent peer connection is dropped after this time |
| `GEODE_CLUSTER_INBOUND_IDLE_MS` | 30000 | 1 to 9223372036854 | an idle incoming peer connection is closed after this time |
| `GEODE_CDC_MALFORMED_WARN_PCT` | 0.05 | above 0, below 1 | share of malformed change records at which a warning is logged |
| `GEODE_CDC_MALFORMED_ABORT_PCT` | 0.5 | above the one before, below 1 | share at which capture stops |

The variables behind an option (`GEODE_PORT`, `GEODE_LSP_PORT`,
`GEODE_CLUSTER_PORT`, `GEODE_QUIC_MAX_CONNECTIONS`, `GEODE_AUTH_RATE_*`) are
refused in the same way; `geode serve --help` lists the options. A
`--persist-interval` under 100 ms is 100 ms, with a warning.

### Configuration File

`geode serve` reads the file `--config <path>` names, else the first of
`.geode/config.{yaml,yml,toml,json}` and `config.{yaml,yml,toml,json}` in
the user configuration directory (`geode/` under `$XDG_CONFIG_HOME`, else
`~/.config`). It takes flat keys, each the counterpart of a command-line
option, values as strings, durations in milliseconds; an option given on
the command line wins (`src/server/cli_args.zig`):

```toml
listen_quic = "0.0.0.0:3141"
cert_path = "/etc/geode/server.crt"
key_path = "/etc/geode/server.key"
data_dir = "/var/lib/geode"
log_level = "info"
idle_timeout = "300000"  # milliseconds
```

Also read: `listen_grpc`, `persist_interval`, `idle_in_transaction_timeout`,
`transaction_timeout` (milliseconds a transaction may be open in all, QUIC and
gRPC; `"0"`, the default, is no limit),
`grpc_session_idle_timeout`, `grpc_max_sessions_per_principal` and
`require_capability_profile`. Numbers may be quoted or not. A timeout or limit
that is not a whole number (`"10s"`) stops the start with exit 2, as it does on
the command line. There are no `[server]`, `[storage]`, `[wal]`,
`[cdc]` or `[security]` sections (corrected 2026-11-12, SONNY-6435).

---

## Appendix C: Glossary

**AST**: Abstract Syntax Tree - parsed representation of GQL query
**CANARY**: Governance marker for requirement tracking
**CDC**: Change Data Capture - streaming database changes (not implemented in the server: no write is captured, SONNY-6570)
**CBO**: Cost-Based Optimizer - query plan cost estimation
**GQL**: Graph Query Language (ISO/IEC 39075:2024)
**HNSW**: Hierarchical Navigable Small World - vector index algorithm
**LDBC**: Linked Data Benchmark Council - graph database benchmarks
**LSN**: Log Sequence Number - WAL record identifier
**MVCC**: Multi-Version Concurrency Control - transaction isolation
**QUIC**: Quick UDP Internet Connections - modern transport protocol
**RLS**: Row-Level Security - fine-grained access control
**SSI**: Serializable Snapshot Isolation - a transaction isolation level Geode does not implement
**TDE**: Transparent Data Encryption - automatic encryption
**WAL**: Write-Ahead Logging - durability mechanism

---

**Document Version**: 1.1
**Last Updated**: 2026-06-11 (GAP-0864 claim rebaseline)
**Maintainer**: Geode Core Team
**Status**: Development Ready (single-tenant) — see [Known Limitations](../CLAUDE.md#known-limitations) and [GAP_ANALYSIS.md](GAP_ANALYSIS.md)
