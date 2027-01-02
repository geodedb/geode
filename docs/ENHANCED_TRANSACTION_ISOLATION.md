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
  body and the access mode. `REPEATABLE` exists as a lexer keyword only.
- **One access mode.** `START TRANSACTION READ ONLY` or `READ WRITE` (the
  default). ISO/IEC 39075 allows a comma-separated list of transaction modes, for
  implementation-defined modes beside the access mode; Geode has none, so a list,
  a second mode, `READ` alone and a mode after `BEGIN` are syntax errors. The mode
  ends with the transaction.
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
  The end of a rollback is recorded in the durable undo log
  (`txn_undo.wal`). When that record cannot be written (a full disk), reads go
  on and every write is refused with 40000 (a REMOVE with 58000) until it is: a restart would undo
  the transaction again, over the later commits. Each refused write tries the
  record again, so writes resume by themselves.
  A rollback that could not undo every change (40003) is never recorded as
  done: its graph is quarantined (58000) until the restart that undoes it.
- **The undo at a restart can be killed at any step.** It starts again from the
  first change at the next start, and what was undone already stays so. A node
  is stored with its labels, id and tenant in one engine commit. Versions
  before 2026-12-23 wrote the id in a second one, and a kill between the two
  left a record without an id. Every read skips such a record and relationships
  to it (counts, scans, ordered and index reads agree). An ERROR at each start
  names the graph and the slots; `geode storage verify` lists what they hold
  and exits 1. They are kept, as one can be the last trace of a real node. The
  start deletes a record only when it undoes the DELETE of a node with the same
  labels, that node is there, and the record has no property and no
  relationship. A relationship cannot lack its id: it is part of its record.
- **When an engine commit fails** (a full disk, a failed WAL write), the
  statement or transaction fails, and reads and writes of the graph are
  refused with 58000 until the restart. The engine has taken back that commit;
  other commits of the same change may be on disk. They are not undone in the
  running server: the change stays in the undo log, and the restart undoes
  it.
- **First writer wins: a write that overlaps another open transaction's
  change is refused with 40001** (`src/undo_conflicts.zig`), before it changes
  anything. An explicit transaction claims what it changes, under the lock
  that covers the write, and holds the claims until it ends, also for a change
  a ROLLBACK TO has undone. Every write path checks them. Refused while
  session A's transaction is open:

  | A's change | What another session may not do |
  | --- | --- |
  | Creates a node | Change, delete or link it; MERGE that finds it |
  | Creates a relationship | Change or delete it (deleting one of its nodes too); MERGE that finds it |
  | Sets or removes a property | Set or remove the same property; delete the node or relationship |
  | Adds or removes a label | Add or remove the same label; delete the node |
  | Deletes a relationship | Delete one of its nodes |
  | Deletes a node | Everything on it |
  | Changes, unlabels or deletes a node under a UNIQUE or NODE KEY constraint | Take the key it gave up; change the constrained label or properties of that node |
  | Any change of a label or property | CREATE CONSTRAINT on that label or property |
  | Any delete in a tenant | DROP TENANT of it |
  | Any | On that graph: FLE migration (`migrateEncrypt`), the edge tenant tag backfill. DROP GRAPH answers 55006 |

  Different properties of one node, and new relationships between committed
  nodes, do not conflict. A transaction never conflicts with itself, and
  auto-commit statements never with each other: the graph's locks serialize
  them.
- **What to retry after 40001.** Nothing of the refused statement was applied.
  An auto-commit statement can be repeated as it is. In a transaction, a failed
  statement rolls the whole transaction back (its claims end at once, and the
  session answers 25P02 until ROLLBACK, or a COMMIT that fails): repeat the
  whole transaction. The retry succeeds once the other transaction has ended.
- **A UNIQUE key another open transaction holds or gave up answers 40001**, not
  23505: whether it is a duplicate is only known when that transaction ends.
  23505 means that committed data, or the statement's own transaction, holds
  the key.
- **An open transaction makes others fail for as long as it stays open.** A
  transaction whose client is idle for `--idle-in-transaction-timeout` (10
  minutes; 0 = never) is rolled back. Over QUIC the session goes on and answers
  25P02 until the client ends the transaction; over gRPC it is closed. The end
  of the session, a lost connection, DROP USER and a changed password or role
  end the transaction too. Revoking a grant on a graph does not.
- **A busy client can keep a transaction open.** Each of its messages renews the
  idle timeout. `--transaction-timeout <ms>` (0, the default = never) limits how
  long a transaction may be open in all, over QUIC and gRPC. It ends as after
  the idle timeout. A statement that is running is not ended: the transaction
  ends before the client's next request, so a COMMIT that comes too late fails.
  An acknowledged COMMIT stays. A result the client has not finished pulling
  does not keep the transaction open past either timeout: its next page answers
  25P02 and the result is dropped. Over gRPC the session is closed, and its next
  request answers 28000 with the timeout that closed it.
- **Claims are limited.** A claim takes about 100 bytes. One transaction can
  hold 4,000,000, the open transactions of one user together 4,000,000, and all
  open transactions 8,000,000. A statement that would pass a limit fails with
  53200, which says whose limit it was, and rolls back its own transaction and
  no other. Every transaction may hold 1,000 whatever the others hold: these
  count for its user but not for the server's 8,000,000. So the most memory is
  800 MB and 100 KB for each open transaction: 1.1 GB for all QUIC sessions (the
  default `--max-connections` of 10,000, and 1,024 additional streams) and
  100 MB for each gRPC user (1,024 sessions by default). Auto-commit statements
  hold no claims. Users are told apart by name; without authentication all
  sessions are one user.
- **Memory is limited.** What a transaction needs to undo its changes, and the
  page images its running statement holds in the storage engine, count against
  `GEODE_WRITE_EXECUTOR_BUDGET_MB` (8192 by default). The statement that would
  pass it fails with 53200. Many changes of the same nodes hold one image of
  each page, however many they are. All sessions share the budget: what their
  open transactions and running statements hold together stays within it. A
  small change is taken whatever the others hold: one whose transaction needs
  no more than 1 MiB to undo all its changes (about 250 bytes for a SET of a
  number, so some 4,000 of them) while its page images take no more than
  32 MiB. So the most is the budget, 1 MiB for each open transaction and 32 MiB
  for each running write statement. A statement that passes the budget by
  itself is refused, however small its undo is: a budget below 64 MB refuses
  statements that change about a thousand nodes. Not counted: the second copy of a statement's entries while its transaction
  takes them over, and the earlier versions of the nodes it changed, which are
  freed at the next checkpoint (up to about 1 KB for each SET of a small node;
  a graph with a large open rollback or statement gets no checkpoint).
- **Sizing.** An open transaction takes more than what is counted: its session,
  its result buffers and the copies above. 60 open transactions with less than
  1 MiB of changes each took 3.8 MB each (measured with a debug build). Plan
  for: the budget, 4 MB for each transaction that may be open at once
  (`--max-connections` is the most over QUIC), 32 MB for each graph written at
  once, the buffer pools and the node cache. With 1,000 open transactions and
  the default budget of 8 GB that is 12 GB before the pools and the cache. On a
  smaller server lower the budget first, then the connections: the budget alone
  does not limit many small transactions.
- **A failed statement answers its own code.** In a transaction the client gets
  the statement's error (53200, 40001, 22012, ...) before the rollback has run,
  so it does not say whether the rollback was complete. Every later statement
  answers 25P02 until ROLLBACK. That answers 40003 when a change could not be
  undone: the graph is quarantined, and the restart undoes the rest. A client
  that retries after an error should look at the answer to its ROLLBACK.
- **A large ROLLBACK is slow, and its graph waits.** It undoes one change at a
  time, each in an engine transaction of its own, and holds the graph's write
  lock until it is done. Each waits for the disk (one fsync): 0.35 ms on a fast
  one, so 112,000 changes take about 40 s, and up to 45 ms on a very busy one.
  The client gets no answer before that and may run into its own
  timeout; the rollback goes on. Other statements on the graph wait, and fail
  with 57014 after their own limit, and no checkpoint runs, so the WAL grows. A
  lower budget limits how long that can take.
- **Reads take no part in this.** Sessions see each other's uncommitted
  changes, so a value a transaction writes can be derived from a value another
  one then rolls back: `MATCH (a:A), (b:B) SET b.x = a.x` commits what it read.
  A MERGE that finds nothing because another open transaction changed or
  deleted the node creates a second one, unless a UNIQUE constraint covers the
  key.
- **Recovery of an older log.** Before this rule a second session could change
  what an open transaction had changed. A restart on a `txn_undo.wal` such a
  version wrote does not undo a change under one that a later explicit
  transaction committed, and never deletes a node that a committed relationship
  uses: that node stays as its transaction left it. **It can undo an
  acknowledged auto-commit statement**, because the log does not hold one that
  changed a single shard: a transaction set `x = 2` and stayed open, another
  session set `x = 3`, the server was killed; after the restart `x` has the
  value from before the transaction. Two more things such a log does not show:
  a value that lay under a change undone with ROLLBACK TO can stay, and a
  committed statement that changed nothing (it set the value the open
  transaction had set) does not keep that value. To avoid all this, **end all
  transactions and stop the server cleanly before you upgrade**; the log is
  then empty. A start that finds an earlier version's open transactions logs a
  warning that names their graphs: check the data of those graphs. An entry that
  cannot be undone keeps the log for the next start, and its graph refuses reads
  and writes (58000) until then.
- **A read-only transaction refuses changes.** After `START TRANSACTION READ
  ONLY`, or a BEGIN message with `read_only` set (QUIC and gRPC), a statement
  that changes data, schema, users, roles, grants or policies, or calls a
  mutating procedure, answers 25G03 (invalid transaction state, read-only
  GQL-transaction); a read-only request (`ExecuteRequest.read_only`) answers
  42501. The transaction stays open. The code 25G03 is taken from secondary
  sources: the text of ISO/IEC 39075 is not in this repository, so confirm it
  against clause 23.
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
