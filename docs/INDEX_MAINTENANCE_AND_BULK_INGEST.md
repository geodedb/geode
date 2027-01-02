# Index Maintenance and Bulk Ingest

*Last updated: 2026-12-22*

This page is the operator-facing truth about how Geode's **advanced indexes**
(HNSW vector, spatial, network, signature, interval, JSONB, domain-trie) are
built and maintained, what `CREATE INDEX` costs you while it runs, and how to
load a large dataset without paying that cost on every row.

It is deliberately blunt about the gaps. Where a behaviour is a known
architectural limitation rather than a bug, it says so and names the ticket.

---

## TL;DR for bulk loading

**Drop the index, load, then create the index.**

```gql
DROP INDEX my_vec_idx;

-- … bulk load here (CSV import, client batch inserts, MERGE loops, …) …

CREATE INDEX my_vec_idx ON Doc (embedding) USING vector WITH (metric = 'cosine');
```

Why this and not "just load with the index in place":

* A **vector** index takes an incremental HNSW insert for each auto-commit node
  write (geode#875), an **overwrite** included (audit PS-8), so a plain append
  or re-embedding load is no longer quadratic. But a COMMIT that changed a
  vector, a write to an indexed **edge** property, and **every** write to a
  non-vector advanced index still triggers `rebuildAdvancedIndexesForProperty`
  — which **re-creates the index from a scan of the whole label**. That is
  O(rows) work per COMMIT or written row, i.e. O(n²) over such a load. See
  [Incremental maintenance](#incremental-maintenance-partly-closed-partly-still-a-gap).
* Even on the incremental path, a single `CREATE INDEX` at the end does exactly
  one full scan and builds the graph in one batch, which is cheaper than N
  individual inserts.

If you cannot drop the index (e.g. queries must keep running against it),
an auto-commit vector load, first-time or re-embedding, is viable; many small
transactions, or a non-vector advanced index, will still be dramatically slower
— plan accordingly.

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

1. arm a rebuild window for the index (one per index: a statement or COMMIT
   that owes another rebuild of it waits, with no lock held, until the running
   one ends, and rebuilds if that one had already read the store; DROP INDEX, a
   cancel or disconnect of its client and a server shutdown end the wait, and
   the running rebuild then reads the store again for it),
2. take the shared graph lock only long enough to **copy out** every
   `(entity id, vector)` pair — a hydrating scan plus an `N x dim` memcpy — and
   release it,
3. build a **shadow** `VectorIndexWrapper` from the copies with **no graph lock
   held** (`Hnsw.batchInsert` takes the HNSW write lock once for the batch),
4. swap the shadow in under `rebuild_mutex`, and
5. disarm the window and re-apply the writes it captured since the shadow was
   last brought up to date (most are applied to it before the swap).

A shadow whose snapshot was superseded while it was built (an in-place rebuild
after a rollback) is not swapped in: steps 2 and 3 run again,
again with no graph lock held during the build. After eight superseded passes
the index is built in place under the shared graph lock, which stops the
writers of that graph for the build.

Two consequences worth knowing: readers keep seeing the **old, fully populated**
index right up to the swap (it is no longer dropped-then-empty for the whole
build), and writes that land mid-build go to the old index at once and are
queued into the window for the new one.

**Still true, plan for it:**

* The **creating session** still waits for the backfill: the statement does not
  respond until the queued rebuild has been drained.
* Only **vector** indexes take the shadow path. The other advanced index types
  (spatial, network, interval, jsonb, domain) keep the in-place rebuild under
  the shared graph lock — they are cheap to build, but a very large one will
  still hold that lock for its scan.
* The snapshot pass itself still takes the shared graph lock, so a writer on the
  **same graph** can be delayed by that pass. It is a scan plus a memcpy, not an
  HNSW build.
* The backfill is not restartable or cancellable. A client disconnect does not
  stop it.
* Swapping the shadow in deinits the old wrapper while a concurrent `knn` reader
  may still hold a pointer to it. This hazard is **unchanged** from the previous
  drop-and-recreate shape (readers and the rebuild both hold the graph lock
  SHARED, which does not exclude them from each other); closing it needs
  refcounted index handles, as `fts_storage_adapter` has.
* There is no progress reporting. `SHOW INDEXES` lists the index as soon as the
  catalog row exists, which is **before** the backfill completes — presence in
  `SHOW INDEXES` is not a statement about the index being populated.

Operational advice: run `CREATE INDEX` on large labels during a maintenance
window, or on a graph that is not taking concurrent writes.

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
insert, or, when the index cannot take it, a non-blocking rebuild from the store
(`rebuildAdvancedVectorIndexNonBlocking`). gRPC has no such fast path.

**Overwrites and removals (audit PS-8, 2026-12-22).** The HNSW library cannot
update or remove a vector, so the index gives each vector an internal id and
keeps which entity owns it. An overwrite inserts the new vector under a new
internal id and *retires* the old one; `REMOVE n.prop` and a `SET` to a value
that is no vector retire it, and so does a `DELETE` or `DETACH DELETE` of the
node. A search drops retired ids and asks for more until it has `k` live
results, comparing every live vector if the graph does not lead to enough of
them. Writing the vector a node already has does nothing.

**How exact a search is.** An index of up to 4,096 vectors, retired ones
included, is searched by comparing each, which is exact. A larger one may be
searched through its HNSW graph, and then **the answer is approximate**: it can
miss some of the nearest vectors, and nothing in it says so. The pinned library
(hnsw 0.1.20) links a vector to its nearest neighbours only. Clustered vectors
then fall into parts that no link joins, and a search near a dense group of
almost equal vectors looks at the group and little else: in the worst case
measured, it found 2% of the ten nearest.

Geode therefore judges the graph by searching it, on a thread of its own, when a
`knn` first uses the index after a build, a compaction or a restart
(`src/index/vector_graph_check.zig`). It looks up stored vectors as a query does,
in four parts: 300 taken at random, and, for each of the three densest places it
finds, up to 300 in and around it. The graph is used only while **each part**

* finds its queries' **own vector, or one as near, at least 99%** of the time
  (`min_own_percent`), and
* finds **at least 95% of the ten nearest** (`min_recall_percent`), compared
  with the exact answers of 100 of its queries.

Otherwise, and until the graph is judged, a `knn` **compares every vector**,
which is exact. Before it gives up, the check tries wider searches (beams of 400,
800, 1,600 and 3,200 instead of 200), as long as such a search looks at no more
vectors than there are; queries then use the beam that passed.

*Which of the two is used* is in the server log, one line for each verdict, from
the scope `index`: `vector index graph accepted` (info; the search is
approximate) or `vector index graph refused` (warning; every vector is compared),
with the index, its graph, the beam and the lowest shares found. `SHOW INDEXES`
does not tell.

*Which data keeps its graph.* Measured with hnsw 0.1.20 on 10,000 to 100,000
vectors: uniform random vectors of 64 dimensions under `l2` and `cosine` mostly
do. **Clustered vectors (100 clusters), normalised vectors like those of an
embedding model, and random vectors of 384 and 768 dimensions did not**, nor did
any data under `dot_product`: expect every vector to be compared there. A wider
search does not help clusters, whose parts no link joins.

*What the limits do not say.*

* With 3 misses in 300 allowed, a part that really finds 95% of its own vectors
  passes once in about 6,000 checks, one that finds 97% once in 50. The ten
  nearest are judged on fewer queries: a part whose recall is really 90% can pass
  about once in 17, if its misses come together in a few queries.
* A sample proves nothing about the queries it does not hold. A fourth dense
  place, a query far from every stored vector, or a `k` above 10 can fare worse
  than the limits.
* Vectors the graph's bottom layer does not lead to (up to a quarter of them, or
  4,096), and those inserted since the graph was judged, are compared beside
  each graph search.
* The graph is judged again when the index has grown by a sixteenth. Until that
  is done the last verdict holds.
* A vector inserted where the others lie at less than a quarter of the usual
  distance counts as one in a dense place. At 64 of them (or 1 in 512 of the
  vectors, if that is more), and each time their number has doubled, a `knn`
  compares every vector until the graph is judged again. Fewer can hide a
  neighbour meanwhile. Those inserted while the graph is being judged are counted
  at its end; if they are that many, it is judged once more, and every vector is
  compared until then.
  Their number starts anew only with a rebuild. After a large burst, twice as
  many can be more than the sixteenth above, and then only that growth has the
  graph judged again.
* The check holds no lock for more than 1,024 distances or one search, no write
  or COMMIT waits for it, and `DROP INDEX` ends it.
* One index is checked at a time. After a server start no graph is judged: the
  first `knn` on an index asks for its check, and while another index's runs, the
  next `knn` asks again. With several large indexes the checks therefore run one
  after the other, and until its turn has come each index compares every vector.

Comparing every vector takes time in proportion to the vectors and their
dimension. In a release build, on one core of a workstation: 0.5 to 0.8 ms for
20,000 vectors of 64 dimensions, 2.5 to 4.2 ms for 100,000; 14 ms for 20,000 of
768 dimensions, 96 ms for 100,000. A graph search takes 0.4 to 4 ms with the usual
beam, and with the widest as long as comparing 100,000 vectors of 64 dimensions,
or longer. A check costs at most as much as about 450 such comparisons, and much
less for a graph that fails early. On a machine busy with other builds it took 7 s
for 30,000 vectors of 64 dimensions and 26 to 74 s for 100,000, where building
those graphs took 97 s and 8 minutes.

What it means for a server, measured in a safety-checked build on a workstation
busy with other builds: 76,000 vectors of 768 dimensions, the ten nearest, the
usual beam. "Writer" takes the locks of an insert every 5 ms.

| Clients | Comparing every vector: ms p50 / p95, queries/s | Graph: ms p50 / p95, queries/s |
|---|---|---|
| 1 | 73 / 97, 13 | 9.0 / 10.7, 111 |
| 4 | 85 / 105, 48 | 8.9 / 11.8, 442 |
| 16 | 114 / 217, 129 | 10.9 / 26.6, 1,230 |
| 16 and a writer | 312 / 681, 43 | 26 / 48, 558 |

A `knn` of a session that may not see every row (a tenant, a row-level security
policy) asks for more until it has `k` rows it may see. When every vector is
compared, the first request that falls short is followed by one for the nearest
65,536 at once, and only a session that sees fewer than `k` of those costs another
comparison, for each doubling beyond.

A comparison ends on a cancel and on the query's memory budget, and lets writers
in between chunks of 1,024 vectors.

Retired vectors keep their memory and slow searches down, so the write that
brings them to 1,024, or to a quarter of the live ones if that is more, queues
one non-blocking rebuild, which runs after that statement and starts without
any. A sustained overwrite load of `W` writes therefore costs about
`W / max(1024, live / 4)` rebuilds, instead of `W`. A `MATCH ... SET` whose rows
alone pass that limit queues the rebuild first and leaves the index alone
meanwhile, so it does not hold the graph's write lock for inserts the rebuild
throws away. Where no transport runs queued rebuilds (a program that embeds
Geode), the write that is due runs the rebuild itself.

Vector indexes are held in memory only: nothing about retired ids is written to
disk, and the first `knn` after a restart builds the index from the store.

**Freshness.** `knn` scans while an index waits for its first build (`CREATE
INDEX` over existing rows). After that it does not check that the index is
current: it answers from any non-empty index whose label is the only one
carrying the property in the session's graph and tenant
(`GraphStore.labelSolelyCarriesProperty`), and scans otherwise (no index, an empty one, or a second label carrying the property).
Every node write path therefore has to maintain the index; an omitted path
shows up as a node `knn` does not rank, not as an error.

While an auto-commit `SET` that overwrites many vectors (enough to make the index
due for its rebuild, see above) waits for that rebuild, its new values are
already visible to `MATCH` in every session, but `knn` in **other sessions**
ranks the nodes by their old vectors until the new index is in place: for the
whole build, which takes minutes for 100,000 vectors. A transaction's own `knn`
scans while the transaction owes the index a rebuild, so it answers from what the
transaction wrote; so does a statement's own.

RC-1b is the part that matters operationally: the deferral guard
(`advancedIndexRebuildIsDeferred`) used to short-circuit on the mere **presence**
of the transport's per-statement `pending_index_rebuilds` map — which the QUIC
and gRPC handlers install for *every* statement — so the incremental path was
unreachable on any real connection and every single write queued a full `O(N)`
rebuild (measured 100 s for ONE write at 3 000 x 256 dims, versus 1 s for the
same write on an unindexed label). The guard now defers only when the map
actually holds a rebuild for an index covering *this* `(label, property)`.

**Still a full rebuild, by design or by gap:**

* The **writer's own open transaction** (another session's open transaction
  defers nothing). Its COMMIT runs the rebuild, with no graph lock held on
  QUIC and gRPC, before it answers. The deferred rebuild is the only
  rollback-safe path: a retired vector is not brought back. See
  [When a rebuild fails](#when-a-rebuild-fails).
* An **edge** property write, `REMOVE n:Label` and a `SET n = {...}` that
  replaces all properties.
* A write **replicated through Raft** (cluster mode) maintains no vector index,
  on any member: `knn` there does not find a node created, and ranks by its old
  place a vector replaced, after that member built its index. It does not return
  deleted nodes.
* An index whose catalog row names **no graph** (made by an older binary) covers
  the rows of every graph. Its rebuild holds the lock of one graph only, so it
  can read a row of another graph, one that is not cached, while a statement
  there writes it, and then indexes a value that is not the committed one or
  fails. Drop such an index and create it again.
* Every **non-vector** advanced index type (spatial, network, interval, jsonb,
  domain). Those still do `dropAdvancedIndex` → `createAdvanced…Index` → full
  scan (`populateAdvancedIndex`) per write.

### When a rebuild fails

The statement or transaction stays committed; only the index is affected. The
server log names the index and the cause, and what follows depends on when the
rebuild failed:

| It failed | The index | Finding on the statement's result | Recovery |
|---|---|---|---|
| before the build began (no memory to start it) | is as it was: `knn` still answers from it, **without the statement's changes** | `IndexRebuildPending` | the next COMMIT of any session, or the next write to an indexed property of the index, rebuilds it |
| later (a stored entity could not be read, no memory for the new index) | is taken out: `knn` scans, or builds it again from the catalog | `IndexBackfillFailed` | the next `knn` that needs it builds it; `DROP INDEX` and `CREATE INDEX` do too |

A workload that never opens a transaction sends no COMMIT, so the next write
is what runs its pending rebuild. Until then a pending index is stale and
nothing in a `knn` answer says so.

The answer to a **COMMIT message** (the QUIC `CommitResponse`, the gRPC
`Commit`) carries no such finding: it reports success, because the transaction
is committed, and a failed rebuild is reported **only in the server log**.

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

Insert (geode#875 RC-1/RC-1b), overwrite and property removal (PS-8) are closed
for auto-commit node writes, and readers keep a consistent view across a
backfill (RC-2b's shadow swap). Node deletes, edges and transactions remain as
listed above.

---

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
