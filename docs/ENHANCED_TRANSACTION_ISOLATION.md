# Enhanced Transaction Isolation — Status: Not Implemented

**Status (2026-11-11, SONNY-6298):** Geode has no selectable transaction
isolation levels, no Serializable Snapshot Isolation (SSI), no predicate-lock
phantom-read prevention and no deadlock detector in the server. This document
used to describe an "Enhanced Isolation Manager" in
`src/server/txn/enhanced_isolation.zig` and an integration layer in
`src/server/txn/isolation_integration.zig`. Neither file was reachable from any
executable or test in `build.zig`; they were never compiled and were removed,
together with the two uncompiled tests that exercised them
(`tests/test_enhanced_transaction_isolation.zig`,
`tests/test_enhanced_transaction_isolation_integration.zig`).

## What the server does

- **No isolation clause.** `START TRANSACTION` takes no isolation level:
  `StartTransactionStatement` in `src/gql/ast.zig` carries only an optional
  body. `REPEATABLE` exists as a lexer keyword only.
- **Writes are serialized per graph.** Mutating statements run while the
  connection handler holds the graph's write lock
  (`graph_store.acquireGraphWriteLock`, held through execution). The bulk-MERGE
  fast paths use striped tuple locks under a shared hold instead (see the lock
  ordering table in `CLAUDE.md`).
- **Each read statement sees one version of a graph.** A statement that only
  reads returns the data as it was at one point between two writes, over QUIC
  and gRPC (GAP-0959). There are two ways:
  - *A result built whole* (relationship patterns, `OPTIONAL MATCH`,
    variable-length paths, `WITH`, `EXISTS`, `UNION`, `ORDER BY`, aggregates,
    ...) is built while the connection holds the graph's shared lock
    (`src/server/read_regime.zig`), so writes to that graph wait for it. The
    lock is let go before anything is sent, so a slow client never holds it,
    and waiting for it and building under it both end on cancel or
    disconnect, and with 57014 `ReadQueryTimeout` after
    `GEODE_SCAN_QUERY_TIMEOUT_MS`. A read over several graphs holds the lock of each. The bulk
    write paths, which take the lock shared, are kept out by a gate that lets
    readers and writers go in turn (`src/storage/read_gate.zig`). A Raft apply
    takes no graph lock: a read that one ran into is run again, the third time
    with the applies kept waiting for up to 400 ms (then they go on, whatever
    the read is doing), and one that cannot finish so fails with 40001 `ReadSnapshotLost`. So does one that runs when a
    Raft restore replaces the graphs. `zig build test-audit-read-versions`.
  - *A streamed node scan* (`src/server/node_scan_stream.zig`: one node
    pattern, returned in pages) lets the graph lock go every 512 nodes and
    between pages, so that it does not hold up writers. From its start, a
    write first keeps the node as it was (`src/storage/scan_snapshot.zig`),
    and the scan reads that copy, in every page. Scans that need the same
    version share the copy, so a write makes one of each node at most
    (`zig build test-audit-scan-images`).
    `zig build test-audit-read-snapshot`.
- **What a streamed scan may keep.** Only changed nodes it has yet to return,
  up to `GEODE_SCAN_SNAPSHOT_MAX_BYTES` (default 64 MiB) per read and four
  times that for all reads together, where a shared copy counts once. A node
  costs its text plus 64 bytes per property, 16 per label and 100 more:
  about 240 bytes with two integer properties, so the default keeps about
  270,000 such nodes per read. A read that needs more fails with 53200
  `ReadSnapshotTooOld`. When all reads together need more, the user with the
  largest share gives way (the reads that share a copy split its cost), idle
  cursors before running scans and the largest first; the others go on. A
  cursor nobody has fetched from for `GEODE_SCAN_CURSOR_IDLE_SECONDS` (default
  60) ends with 24000 `ReadCursorExpired`; so does the one that waited longest
  when a user has more than `GEODE_SCAN_CURSORS_PER_USER` (default 256) waiting
  for a fetch, or a graph more than `GEODE_SCAN_CURSORS_PER_GRAPH` (default
  1024). One whose graph is dropped, restored or rolled back under it ends with
  40001 `ReadSnapshotLost`. None of them returns a mixed result, and writers
  are never refused.
- **How long reads and writes wait for each other.** A new read queues behind
  a waiting write for 1 s at most and then runs beside the reads that run, so
  one long read and one write do not hold up the others. When no waiting write
  got in for 30 s, new reads queue for up to 10 s more, so overlapping reads
  do not shut writes out. So a read waits up to about 11 s for its turn; a write
  gets in when the reads running as it came have ended, if reads take less
  than 1 s, and within about 40 s, if they take less than 10 s. Behind longer
  reads it waits for them, and after `GEODE_GRAPH_WRITE_LOCK_TIMEOUT_MS`
  (default 120000) it fails with 40001, nothing written, on every write path of
  QUIC and gRPC. A read of one graph keeps nobody from another graph.
  `zig build test-audit-read-holds`.
- **What this does not cover.** Fulltext and vector results (`geode.fts.*`,
  `knn`) may be of another version than the nodes: the bulk write paths bring
  those indexes up to date after the write, when reads may run again, so a
  read just after a write may miss the new node, or find it by its old text or
  vector. Two statements of one explicit transaction may
  see different versions: the guarantee is per statement. So may the reads
  inside a statement that also writes its own changes, which it sees.
- **A streamed scan is whole or an error.** A scan that cannot be finished
  never ends with a short last page: past `GEODE_SCAN_QUERY_TIMEOUT_MS`
  (default 300000, its pages included; 0 turns it off) it fails with 57014
  `ReadQueryTimeout`, when cancelled with 57014 `ReadQueryCancelled`, when its
  graph is dropped with 40001, and on a record that cannot be read with 58000.
  An explicit transaction it ran in is rolled back.
- **A change of rights ends open results.** A page of a result is served only
  while no row policy, graph grant, user attribute, FLE role grant, FLE field
  configuration or tenant hierarchy has changed, for any user, and no policy's
  time window has opened or passed, since its statement began (a statement's
  own change does not count); otherwise the next page answers 42501
  `CursorAuthorizationChanged`, and an explicit transaction it ran in is
  rolled back (SEC-011).
- **Explicit transactions roll back through an undo log.** `START TRANSACTION`
  opens the thread's undo log (`src/txn_undo_log.zig`); `ROLLBACK` replays it.
  See [TRANSACTION_MANAGEMENT.md](TRANSACTION_MANAGEMENT.md).

## Code that exists but no server path calls

- `src/transactions/manager.zig` (lock manager, `range_tracker.zig` phantom
  range tracking, write-skew detection, `mvcc_adv/`) is compiled only by its
  tests: `zig build test-canary-txn-phantom-anomaly`,
  `test-canary-txn-phantom-range`, `test-canary-txn-write-skew`,
  `test-canary-mvcc-adv-integration`, `test-sonny6484-inline` (its inline
  tests), plus a fuzz target (`mvcc_adv/` alone is also compiled by
  `test-canary-mvcc-advanced`). Until SONNY-6484 every QUIC and gRPC
  connection state (`ServerState.txn_manager`, `active_txn`) carried a
  `Manager` that was initialised and freed but never called; the fields
  were removed. SONNY-6484 also fixed two defects its inline tests found:
  `commit` aborted a lock holder whose refused waiter was still active
  (the write-write check was symmetric; only the refused requester is
  doomed now), and a transaction's wait-for list leaked at commit and
  rollback.
- `src/server/txn/mvcc.zig` and `src/server/txn/phantom_read_prevention.zig`
  were named only by an export in `src/lib.zig` that nothing used, and did
  not compile on Zig 0.16 (`deinit` of their lock, transaction and manager
  types, `PhantomReadPrevention.init`). Until SONNY-6487
  `src/server/server_state.zig` also carried two fields of their types
  (`mvcc_manager`, `current_mvcc_txn`) that nothing set or read. Both files
  and the two uncompiled tests that used them were removed (SONNY-6511).
- The `geode.transaction.isolation_level` metric label
  (`otel_metrics.IsolationLevel`, six values) is recorded only by
  `src/transactions/manager.zig`, so the server never emits it.

## Phantom prevention overhead

`src/transactions/manager.zig` phantom prevention (prefix predicates and the
`range_tracker.zig` ranges, checked at commit) is not cheap relative to the
synthetic transactions its benchmarks run, and no server path pays it (see
above). The benchmarks used to claim an overhead of at most 5% per
transaction; corrected for methodology (SONNY-2439: batched samples,
interleaved arms, medians, the production allocator) they measure, on a
shared dev host (SONNY-6386):

| Benchmark | ReleaseFast | Debug | Bound (ReleaseFast / Debug) |
| --- | --- | --- | --- |
| `zig build test-canary-txn-phantom-anomaly` (5 predicate reads, 10 writes, commit; prevention on vs off) | 27-36% (349-361 ns vs 457-474 ns) | 61-63% | 50% / 90% |
| `zig build test-canary-txn-phantom-range` (predicate plus two range reads vs two predicate reads, prevention on in both) | 84-96% (116-123 ns vs 224-231 ns) | 54-61% | 125% / 80% |

The cost is the tracking itself: for each transaction a hash-map entry and a
list allocation per tracking structure and a heap copy of every prefix and
range bound, released at commit, plus the commit-time scan of the
transaction's writes (about 100-125 ns in ReleaseFast). The baseline
transactions do no storage work, so the ratio is large; it is not an
accidental scan or lock. The bounds are about 1.3-1.4x the highest median
measured (ten ReleaseFast and three Debug runs), per build mode, because the thresholds are not yet calibrated on the
quiet CI runner (SONNY-2439); a change that doubled the tracking cost would
still exceed them. The scheduled `test-perf-gates-enforced` job enforces them
in ReleaseFast. Regression: `zig build test-sonny6386-phantom-overhead-claims`.
