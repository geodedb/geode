# Index Maintenance and Bulk Ingest

*Last updated: 2026-12-30*

This page is the operator-facing truth about how Geode's **advanced indexes**
(HNSW vector, spatial, network, signature, interval, JSONB, domain-trie) are
built and maintained, what `CREATE INDEX` costs you while it runs, and how to
load a large dataset without paying that cost on every row.

It is deliberately blunt about the gaps. Where a behaviour is a known
architectural limitation rather than a bug, it says so and names the ticket.

---

## Upgrading a full-text index

New full-text indexes use version 2 of the analyzer. A search for café
also finds the same word typed with a separate accent. The same rules
apply to imported text, later edits and queries after a restart.

Older indexes keep version 1 on both reads and writes. Opening a graph
does not convert its stored terms. To upgrade an existing index, plan a
maintenance window for a full scan. Back up the graph and check that
the backup can be restored. Run the following command in the graph
that owns the index, replacing `documents` with its name.

```gql
CALL geode.fts.rebuild('documents')
```

Check the reported coverage and repeat a representative search. If a
rebuild fails, correct the underlying error and rebuild again before
resuming searches. A rebuild replaces the old index.

The `analyzer.version` file selects the matching rules. A legacy index
without a marker uses version 1. Geode refuses an unreadable, malformed
or unsupported marker. Keep the marker with the index during backup or
restore. Never change it by hand, because that would leave the index
with terms from a different analyzer.

## TL;DR for bulk loading

**Drop the index, load, then create the index.**

```gql
DROP INDEX my_vec_idx;

-- … bulk load here (CSV import, client batch inserts, MERGE loops, …) …

CREATE INDEX my_vec_idx ON Doc (embedding) USING vector WITH (metric = 'cosine');
```

Why this and not "just load with the index in place":

* A **vector** index takes an incremental HNSW insert for a first-time write of
  an id (geode#875), so a plain append load is no longer quadratic. But an
  **overwrite** of an already-indexed vector, and **every** write to a
  non-vector advanced index, still triggers `rebuildAdvancedIndexesForProperty`
  — which **drops and re-creates the index and then re-scans the whole label**.
  That is O(rows) work *per written row*, i.e. O(n²) over such a load. See
  [Incremental maintenance](#incremental-maintenance-partly-closed-partly-still-a-gap).
* Even on the incremental path, a single `CREATE INDEX` at the end does exactly
  one full scan and builds the graph in one batch, which is cheaper than N
  individual inserts.

If you cannot drop the index (e.g. queries must keep running against it),
a first-time-write vector load is now viable; a re-embedding (overwrite) load or
a non-vector advanced index will still be dramatically slower — plan
accordingly.

### Vector dimensions and bulk loads

The vector dimension guard establishes the dimension from the first vector
**committed** under a `(label, property)` and refuses any later vector of a
different dimension (SQLSTATE 22000, `VectorDimensionMismatch`).

* **An index is not required (ENG-3922, 2026-08-29).** Mixed dimensions under
  one `(label, property)` are a data-integrity defect in their own right —
  `vector_cosine` over a dim-4/dim-3 pair yields NULL and a knn scan silently
  drops the non-conforming rows, index or no index — so the guard covers an
  **unindexed** property too.
* A **refused** statement does not establish anything — a rejected mixed-
  dimension `CREATE` leaves the property unpinned (ENG-3912).
* `DROP INDEX` **does not release** the pin (policy change, ENG-3922; it used
  to). The pin belongs to the `(graph, label, property)`, not to the index, and
  it is derived from committed data. To change a property's dimension, delete
  the rows that establish it — dropping the index is not enough, and never was
  the guarantee it looked like.
* After a restart the pin is re-derived from the first vector already stored
  under that `(label, property)`; it is not persisted in the catalog.
* **Scope depends on whether an index exists.**
  * An **indexed** pin is **process-wide, not per graph**: a dimension
    established in graph A is enforced for the same `(label, property)` in
    graph B. That is correct as the engine stands, because the HNSW index
    itself is a process-global object — index population selects nodes by
    label + property with **no graph filter**, so graph B's vectors land in
    graph A's index. Making vector indexes graph-scoped (the way fulltext
    indexes already are, one engine per graph directory) is design work; the
    pin should be scoped in the same change.
  * An **unindexed** pin is **per graph**: with no shared index object behind
    it, the same label + property in another graph is a separate property with
    its own dimension. `DROP GRAPH` releases that graph's pins.
* The pin is cached process state. Deleting every row that establishes a
  dimension does **not** release the pin until the process restarts (or the
  graph is dropped) — re-deriving it from data on every write would cost a
  label scan per vector write. Known residual, not a defect.
* The **QUIC node write fast paths** (the simple `CREATE`, the bulk MERGE and
  the `/*+BATCH*/` MERGE) enforce the same guard, armed from the catalog as the
  chokepoint arms it. They bypass the regular property-write chokepoint, and a
  vector *can* reach them as a bound wire parameter, so the check runs there
  too — before any op is submitted, so a refusal leaves the whole batch
  unapplied, with the executor's error. (SONNY-6595: the CREATE fast path ran
  none and stored the vector; on an indexed property every `knn` on it then
  failed with 22023 after the next restart.)

A vector literal above **65535 dimensions** is a separate refusal: SQLSTATE
54000 (`program_limit_exceeded`, `VectorTooLarge`), because the stored `dim` is
a `u16`. Both the string form (`vectorf32('[…]')`) and the array-literal form
(`vectorf32([…])`) enforce it; before ENG-3922 the array form had no check at
all and panicked the server.

---

## What `CREATE INDEX` blocks

`CREATE INDEX` is a mutating statement, so the transport handler holds the
**per-graph exclusive write lock** for its duration.

**Fixed (2026-08-25):** the index *backfill* — the full label scan that
populates the new index — no longer runs inside that exclusive lock. It is
queued onto the same `pending_index_rebuilds` path the incremental rebuilds
use, which both the QUIC and gRPC handlers drain **after** releasing the
exclusive lock, under a shared lock. Before this, a `CREATE INDEX` over a large
label blocked *every* write in the database — any label, any session — for the
whole scan (measured at >150 s).

**Fixed (geode#875 RC-2b, 2026-09-01):** moving the scan out of the *exclusive*
lock did not stop it pinning a *shared* one for the whole build, and
`StorageAdapter.acquireGraphWriteLock` spins until readers drain — so an
unrelated `EXCLUSIVE` writer still stalled for the entire backfill (measured
~49 s against a 3 000 x 256-dim build). A **vector**-index backfill now runs as
a *shadow* build (`IndexManager.rebuildAdvancedVectorIndexNonBlocking`,
mirroring the `fts-storage` rebuild window):

1. arm a rebuild window for the index (a second concurrent rebuild of the same
   index is refused with `error.RebuildInProgress`),
2. copy identifiers under the graph read lock, then hold it only while
   loading each chunk of matching nodes or edges,
3. insert that chunk into a private index with the graph lock released,
   checking for cancellation between groups of at most 32 inserts,
4. swap the shadow in under `rebuild_mutex`, and
5. disarm the window and re-apply the writes it captured, skipping ids the
   shadow already carries.

Two consequences worth knowing: readers keep seeing the **old, fully populated**
index right up to the swap (it is no longer dropped-then-empty for the whole
build), and writes that land mid-build are queued into the window instead of
being lost against the pre-write snapshot.

**Still true, plan for it:**

* The **creating session** still waits for the backfill: the statement does not
  respond until the queued rebuild has been drained.
* Only **vector** indexes take the shadow path. The other advanced index types
  (spatial, network, interval, jsonb, domain) keep the in-place rebuild under
  the shared graph lock — they are cheap to build, but a very large one will
  still hold that lock for its scan.
* A writer can wait for the identifier scan or the current chunk. A
  synchronous repair or converging rebuild already holds its caller's
  lock and keeps it for the operation.
* The old wrapper stays alive until the last pinned reader releases it.
  A restart starts a new build from the catalog and stored rows.
* A listing in `SHOW INDEXES` confirms that a catalog entry exists.
  Check build progress and coverage before using a new index.

Operational advice: run `CREATE INDEX` on large labels during a maintenance
window, or on a graph that is not taking concurrent writes.

### Checking progress

Use a schema administrator on the graph where the build runs. For a large
index, use a separate session. Poll every few seconds while the build runs.

```gql
CALL geode.index.build_status()
  YIELD index, kind, state, entities_done, entities_expected, elapsed_ms, peak_bytes
```

| State | What to do |
| --- | --- |
| `snapshotting` | Geode is reading the source. More rows may still be discovered. |
| `building` | Entries are being added. A vector build alternates between reading and building by chunk. |
| `swapping` | Wait for publication and any writes queued during construction. |
| `idle` | The most recent observed build finished. Check current retrieval coverage before using it. |
| `failed` | Check the build error and memory limits. Repair the cause before retrying. |
| `unobserved` | This process has no progress record. Counts and timings are unknown. |

Counts describe a build pass, so an in-progress total can grow. A successful
build of zero eligible rows has zero counts. Elapsed time uses a monotonic
clock. Peak memory includes the replacement vector index and construction
scratch for vectors, or the temporary ID list and tokenization buffers for
full text. Resident graph storage and the full-text engine's own allocations
are separate. A foreground operation that holds the graph write lock can also
delay a status request. Use the build metrics for background monitoring.

The server keeps at most 4,096 progress records per registry, evicting finished
builds first. A restart clears the observations. If diagnostics cannot be
allocated, the build still runs and the operator must check coverage. These
observations never authorize promotion. Index names appear only in the
authorized local view.

### Vector index versions

A schema administrator can inspect and refresh a vector index by name in
the selected graph. Use a standalone request on a single server for
changes. A transaction cannot undo these operations and a replicated
cluster refuses them.

```gql
CALL geode.vector.generations('docs')
  YIELD generation, state, entity_count, expected_count, digest, built_at
```

The first row describes the live index. Its
counts include nodes and edges with an eligible vector. The previous
generation, if retained, follows as `retired`. A rejected administrative
build can add a `rejected` row with actual and expected counts. Its
placeholder digest has no data meaning. Build times are Unix milliseconds.
The hexadecimal digest helps compare sets of identifiers and vectors
across insertion orders. It is diagnostic and may change on a new write.

To refresh the current index, run this command on its own.

```gql
CALL geode.vector.rebuild('docs')
```

A refresh builds privately under the foreground statement's graph lock.
A dimension mismatch, incomplete coverage, cancellation or a memory limit
leaves the working version available. Recovery after a data mutation has
different requirements. If the old version may already be stale, the
runtime discards it and the next lookup can recover from the catalog.

To return to the previous version, check that it appears as `retired`
and then send a separate request.

```gql
CALL geode.vector.rollback('docs')
```

Before changing versions, read the desired generation from the listing.
For example, if the previous row is 123, run
`CALL geode.vector.promote('docs', 123)`. Repeating that exact request is
safe. Rollback exchanges the two versions, so repeating rollback would
switch back. After a lost reply, list the versions first. Both commands
verify identifiers and the actual bytes of each vector. They refuse a
different data set, even if counts are unchanged. Neither restores graph
data. A new build keeps only the previous version. Drop and restart
discard version history. On first use after restart, the index is rebuilt
from the catalog and durable graph under a new generation ID.

If the server reports 55P03, wait for the outstanding build and its
queued writes to finish. For 55000, check the vectors and refresh the
index before choosing a new version. For 42002, check the graph, index
name and available versions.

Plan space for the current and retained indexes plus a private build and
readers of an older version. Each replacement waits for any remaining
readers before freeing a version that leaves retention. A promotion that
requires joining vectors in different orders uses bounded scratch space.

Run `zig build test-vector-generation-promotion test-sonny6595-vector-write-paths`
for validation, rollback, interruption and both transports.

### Vector build limits

Each vector index build has a separate memory allowance.
`GEODE_VECTOR_BUILD_BUDGET_MB` defaults to 2048 MiB. Zero disables the
limit. `GEODE_VECTOR_BUILD_CHUNK` defaults to 65,536 identifiers, with
values limited to 1 through 65,536. Smaller chunks reduce temporary copies
and the time writers can wait for each snapshot.

The meter counts live allocations for identifier arrays, vector copies,
the replacement HNSW index, its worker pool allocations and construction
scratch. It does not reserve process memory or include the original or retained index,
thread stacks, resident graph or concurrent builds. Leave space for all
of them. A limit below the size of the replacement index cannot be fixed
by reducing chunk size alone.

A refused build (`VectorBuildBudgetExceeded`, SQLSTATE 53200) or a canceled
build (`VectorBuildCancelled`, 57014) discards private work. During repair
it also removes a potentially stale runtime index. If the creation statement has already
committed, its result includes an `IndexBackfillFailed` warning. Check
the server log for the specific reason. The catalog entry still exists.
A later search can retry from the durable rows. Under continued memory
pressure a search may use a slower scan subject to normal read limits.
A disconnected caller does not trigger a replacement scan.

Run `zig build test-sonny779-vector-budget test-sonny6607-index-backfill-warning`
to check cancellation during insertion, exact refusal and recovery, a
committed creation with insufficient memory, and the next search.

---

## Incremental maintenance: partly closed, partly still a gap

**Fixed (geode#875 RC-1 / RC-1b):** an ordinary node write into a **vector**-
indexed `(label, property)` is now an **incremental HNSW insert** of the one
changed node (`IndexManager.tryIncrementalInsertForProperty`, reached from the
single write chokepoint `execution/property_mutation.zig`
`setNodePropertyFromValue`), not a full drop-and-rescan.

**The QUIC node write fast paths (SONNY-6595).** The simple `CREATE`, bulk
MERGE and `/*+BATCH*/` MERGE fast paths write through the storage adapter, not
the chokepoint, and used to leave their nodes out of every vector index. They
now maintain the indexes on the node's labels themselves, on the connection
thread with no graph lock held, after the write commits: the same incremental
insert, or, when the index already holds the node (a replaced vector, or a
concurrent write that indexed it first), a non-blocking rebuild from the store
(`rebuildAdvancedVectorIndexNonBlocking`). gRPC has no such fast path.

**Freshness.** `knn` does not check that an index is current: it answers from
any non-empty index whose label is the only one carrying the property in the
session's graph and tenant (`GraphStore.labelSolelyCarriesProperty`), and scans
otherwise (no index, an empty one, or a second label carrying the property).
Every node write path therefore has to maintain the index; an omitted path
shows up as a node `knn` does not rank, not as an error.

RC-1b is the part that matters operationally: the deferral guard
(`advancedIndexRebuildIsDeferred`) used to short-circuit on the mere **presence**
of the transport's per-statement `pending_index_rebuilds` map — which the QUIC
and gRPC handlers install for *every* statement — so the incremental path was
unreachable on any real connection and every single write queued a full `O(N)`
rebuild (measured 100 s for ONE write at 3 000 x 256 dims, versus 1 s for the
same write on an unindexed label). The guard now defers only when the map
actually holds a rebuild for an index covering *this* `(label, property)`.

**Still a full rebuild, by design or by gap:**

* An **overwrite** of an already-indexed id. HNSW has no un-insert, so a second
  insert would leave a stale duplicate; the write falls back to the honest full
  rebuild. Sustained *re-embedding* of the same nodes is therefore still
  quadratic. A first insert for an id — the ingest case — is not.
* An open **transaction undo log**. The deferred rebuild is the only
  rollback-safe path, for the same un-insert reason.
* **Deletes.** There is no removal path; a deleted node's vector stays in the
  index until something triggers a rebuild.
* Every **non-vector** advanced index type (spatial, network, interval, jsonb,
  domain). Those still do `dropAdvancedIndex` → `createAdvanced…Index` → full
  scan (`populateAdvancedIndex`) per write.

Consequences you will observe:

* A `knn` query issued while a rebuild is in flight contends with the rebuild's
  write locks on the HNSW structure; long rebuilds can starve readers for the
  duration. (A *backfill* no longer does this to unrelated writers — see the
  shadow-build section above.)
* `vector_knn` / `knn` fall back to a brute-force scan (`scanVectorKnn`) when no
  runtime index is registered for the property. Results stay correct, so a
  missing index is silent — measure, don't assume.
* Advanced indexes are **not rebuilt at startup**: the first `knn` on an
  indexed property after a restart rebuilds its vector index from the store
  (`statement_dispatcher.ensureAdvancedVectorIndexForProperty`,
  ADVANCED-INDEX-RESTART), so that query pays the build. Writes before it
  are not lost: the rebuild reads them from the store. (The vector
  *dimension guard* is re-armed on catalog reload — ENG-3912 — but that is
  the validator, not the index.)

Insert is closed (geode#875 RC-1/RC-1b) and readers now keep a consistent view
across a backfill (RC-2b's shadow swap). **Update and delete against the live
HNSW structure remain open** — they need an un-insert the library does not have,
so they stay a design change rather than a patch, tracked as follow-up work
alongside ENG-3914 / ENG-3915 and deliberately **not** attempted piecemeal: a
partial implementation that leaves the index inconsistent with the store is
worse than the honest full rebuild.

---

## Checking bulk ingestion

| Write | Immediate checks | Repeat after restart |
| --- | --- | --- |
| Bulk CREATE, MERGE and `/*+BATCH*/` MERGE | Search for the new text and ask for the nearest neighbor of the written vector | Repeat both queries against the same graph |

`zig build test-sonny6591-fts-write-paths test-sonny6595-vector-write-paths`
runs these checks over QUIC and gRPC. `test-sonny779-fts-ingest` also
checks multi-node CREATE with a shared text parameter across graphs and
after an explicit rebuild. A passing result establishes index maintenance.
It makes no guarantee about how long a rebuild can take.

## Deleting a batch

On a standalone server, submit an autocommit batch over QUIC or gRPC with
the marker at the start of the statement text. Supply each reference as a
query parameter.

```sql
/*+BATCH*/ MATCH (a:Doc {ref: $one}) DELETE a;
MATCH (b:Doc {ref: $two}) DELETE b
```

Use one label and the same key throughout. Each statement matches one
node pattern, tests one property and deletes the named variable. Keys may
also be integer or string literals. All matches count, even if a key has
multiple rows. The executor checks the entire program and looks up each
match under the caller's normal graph and row rules. It keeps one set of
matched node IDs, checks for attached edges and deletes the group in one
statement undo scope. A linked target refuses the whole group.

Read `update_counts.nodes_deleted`. Duplicates count once and absent keys
count zero. Replaying a successful deletion returns zero if no matching
nodes were created in the meantime. Use immutable generation keys if a
later writer could reuse a reference. Memory for the staged union grows
with the number of distinct matches. `GEODE_WRITE_EXECUTOR_BUDGET_MB`
covers the retained ID set and the per-statement query memory. A budget
refusal leaves the group unapplied. Run `zig build test-sonny779-batch-delete
test-sonny779-delete-controls` to check both transports, tenant isolation,
cancellation, budget refusal and restart.

Other statements, including `DETACH`, relationships, additional predicates
and return projections, follow their original execution paths. Use an
explicit transaction for mixed statements that need to succeed together.
The marker does not change the rules of an open transaction or a cluster.

## Choosing an index type

| GQL spelling | Runtime index | Notes |
|---|---|---|
| `USING vector` | HNSW | Same runtime index as `vector_f32`. |
| `USING HNSW` | HNSW | Alias of `USING vector`. |
| `USING vector_f32` | HNSW | Explicit spelling; identical behaviour. |
| `USING fulltext` | fts-storage engine | Per-graph, on-disk, incrementally maintained. Not covered by this page — see [FULLTEXT_SEARCH.md](FULLTEXT_SEARCH.md). |

All three vector spellings honour `WITH (metric = …)`; supported metrics are
`l2` / `euclidean`, `cosine`, and `dot` / `dot_product` / `inner_product`. An
unknown metric is refused at DDL time (SQLSTATE 42704). Omitting the metric
selects `l2`.

> Historical note: `USING vector` and `USING HNSW` used to record a catalog row
> and build **no index at all**, and the validated metric was discarded in
> favour of a hardcoded `l2`. Both were fixed on 2026-08-25. If you have an
> index created before that date, `DROP` and re-`CREATE` it to get a real index
> built with the metric you asked for.

---

## Documentation follow-up

The same guidance belongs on geodedb.com (bulk-ingest guide + vector search
page): drop-index/load/create-index, the `CREATE INDEX` blocking envelope, and
the incremental-maintenance gap. Tracked as a docs follow-up.
