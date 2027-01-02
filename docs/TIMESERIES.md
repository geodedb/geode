# Time-Series (timeseries-storage-backed)

> **Geode extension.** The time-series GQL surface (`CALL geode.ts.insert(…)`,
> `CALL geode.ts.range(…)`, …) is a native Geode extension. It is
> ISO-GQL-compliant in form: it uses ISO GQL's `CALL` procedure (not a scalar
> function, and not Cypher's `UNWIND … YIELD`). This is the direct analog of the
> full-text-search surface (`CALL geode.fts.search(…)`).

**Status:** Implemented — backed by the external **`timeseries-storage`** LSM library
**Dependency:** `.timeseries_storage` in `build.zig.zon`
**Modules:**

- `src/timeseries/timeseries.zig` — geode's `Store` wrapper around the `timeseries-storage` engine
- `src/execution/ts_dispatch.zig` — the `geode.ts.*` procedure dispatcher (the analog of `fts_dispatch.zig`)

The `timeseries-storage` library was already the store layer for geode's
time-series data; what is **new** is the native GQL surface to **write** and
richly **query** that store over the wire. `CALL geode.ts.*` writes and range-queries series; the scalar `timeseries.*`
functions read them inside an expression.

---

## Overview

A time-series is identified by its tenant, graph, `device_id` and `metric`
(see [Scope](#scope-tenant-and-graph)), where `device_id` is an integer and
`metric` is a string. Each series is an append-friendly
sequence of `(ts, value)` points. Points are durable (the engine persists them)
and survive a server restart.

The row-returning queries (`range`, `last`, `bucket_avg`, `sample_by`) and the
ingest verbs (`insert`, `insert_many`) are exposed as **procedures** because ISO
GQL surfaces a row set only through `CALL … YIELD`. `YIELD` is optional — a bare
`CALL geode.ts.range(…)` auto-projects its result columns as rows (the same
behavior as `CALL geode.fts.search`).

### Key Capabilities

| Capability | Status | Notes |
|------------|--------|-------|
| LSM-backed store | ✅ | external `timeseries-storage` engine (durable) |
| Ingest over the wire | ✅ | `CALL geode.ts.insert` / `insert_many` (mutating) |
| Range / last queries | ✅ | `CALL geode.ts.range` / `last` (read-only) |
| Downsampling | ✅ | `CALL geode.ts.bucket_avg` / `sample_by` (read-only) |
| Durability | ✅ | WAL-first writes; survives restart AND hard kill; fail-closed open on corruption (GAP-0865) |
| Retention | ✅ | opt-in `GEODE_TS_RETENTION_DAYS`; expired segments deleted from disk (GAP-0865c) |
| TDE at rest | ✅ | on whenever `GEODE_TDE_KEY` is set (SONNY-6590; `GEODE_TS_TDE=0` opts out, logged); AES-256-GCM over WAL/segments/manifest (GAP-0865e) |
| Backup/restore | ✅ | timeseries trees included in backup artifacts; round-trip verified (GAP-0865d) |
| Inclusive range | ✅ | `range` is inclusive `[start_ts, end_ts]` in both in-memory and durable paths |
| Concurrent ingest | ✅ | Store is mutex-guarded for the QUIC worker pool (leaf-tier lock) |
| Value type | ⚠️ | **integer (`i64`) only** this release — float/decimal values are rejected |
| Wire protocol | ✅ | rides the generic GQL Execute+rows path — no client/proto change |

---

## Quick Start

```gql
-- Ingest a single point: device 1, metric 'cpu.load', ts 1000, value 72
CALL geode.ts.insert(1, 'cpu.load', 1000, 72);

-- Read every point in [0, 2000] (inclusive) — rows of (ts, value)
CALL geode.ts.range(1, 'cpu.load', 0, 2000);
```

Note the integer literals: `value` is `72`, **not** `72.0` (see
[Value Type](#value-type) below).

---

## GQL Surface

> `device_id` is an integer, `metric` is a string, and **all `ts` and `value`
> arguments are integers (`i64`)**. `YIELD` is optional on every procedure.

### Write (mutating)

A read-only user **cannot** run these — they are classified as mutating, so they
require write privilege.

```text
-- One point → YIELD inserted (count of points written)
CALL geode.ts.insert(device_id, metric, ts, value) YIELD inserted;

-- Many points in one batch (one sort + one durable append) → YIELD inserted
CALL geode.ts.insert_many(device_id, metric, [[ts1, value1], [ts2, value2], ...]) YIELD inserted;
```

One `insert_many` takes at most 16,384 points; a larger batch is refused with
22023 and nothing is written. A write the disk refuses is reported as
`StorageWriteFailed` (58000) and may have kept some of its points.

A timestamp must be between -2305843009213693951 and 2305843009213693951
(2^61 - 1 either side of zero). Outside that, `insert`, `insert_many` and `assign`
are refused with 22003 and nothing is written; the bounds of a read may be any
`i64`. The storage library subtracts timestamps in `i64` when it flushes, and a
server that holds two points too far apart to subtract exits at the flush.

The check is on new writes only. Replaying the write-ahead log and opening files
restored or copied from an earlier time do not pass through it, so an old copy of
the data directory brings such points back.

**A store that already holds such points is not repaired by this.** It needs a
fixed `timeseries-storage`. Until then the server starts and exits at the next
flush, again after every start. If the points are still in the write-ahead log (no
flush has succeeded since they were written), stopping the server and moving
`<data dir>/timeseries/ts.wal` aside lets it run. **That loses every point not yet
flushed, of every series, including points written normally.** Keep the file. If
the far points are already in a segment, compaction can hit the same subtraction,
and only moving the whole `timeseries` directory aside, which removes all
time-series data, avoids it.

Example:

```gql
CALL geode.ts.insert(1, 'cpu.load', 1000, 72);
CALL geode.ts.insert_many(1, 'cpu.load', [[1010, 73], [1020, 71], [1030, 75]]);
```

### Scope: tenant and graph

A series belongs to a tenant, a graph, a `device_id` and a `metric`. The tenant
and graph are the session's; no argument names them.

- A read needs read access to the session graph and a write needs write access
  (42501 otherwise). Under strict tenancy a session with no tenant scope is
  refused (42501). In permissive mode an unscoped session addresses the default
  tenant.
- A tenant sees exactly its own series; the tenant hierarchy does not extend to
  time-series.
- Points written for a tenant name before that tenant is registered stay with the
  unregistered name, not with the registered tenant.

#### Series written before this scoping

They belong to the default tenant and the default graph. Stored data is not
rewritten on upgrade.

- In permissive mode an unscoped session on the default graph reads them as
  before.
- **Under strict tenancy no tenant session can read them, an administrator's
  included**, because a session with no tenant scope is refused. The server
  logs `timeseries.series_without_tenant` with their number at every start.

An Admin assigns one series to a tenant and graph:

```text
CALL geode.ts.assign(device_id, metric, tenant, graph) YIELD copied;
```

`'default'` names the default tenant and graph; both `'default'` is refused
(22023), as is a tenant or graph that does not exist, a tenant that is being dropped
and an internal (`__geode_...`) graph. A graph is not owned by a tenant, so any
other graph can be named. The call is audited
when `GEODE_AUDIT_ENABLED=1` is set (auditing is off by default): the target,
the number of points, refusals and a copy that stopped part way. A read-only
user is refused by the transport before the statement runs, as for any write,
and that refusal has no `geode.ts.assign` entry. It is
refused in cluster mode, and works in strict mode from a session with no tenant
scope. It **copies**: the engine has no per-series delete, so the original stays
under the default tenant, where sessions in permissive mode can still read it
after the assignment; the startup warning stays, and retention removes the
original only when it is on. Running the call again, also after a failure or a
crash, copies only the points the target does not hold, and none at a timestamp
where the target has a value of its own, one the source does not have there. The call holds the
write lock of the session's graph until it ends, so other statements that need
that graph wait for it; sessions on other graphs read and write time series
meanwhile. The copy works through the series one time window at a time, and a
point written to the source during the call is copied by it, over the value
copied before. A point is compared with the target when it is copied, so a later
write to the target replaces it. The call fails (`SeriesReadFailed`, reported as an unsupported
operation) rather than report success when a damaged block, or a block it cannot
read back whole, keeps it from accounting for every point of the source. That check
can be lax while a compaction or a retention prune runs during the copy. A window holds
about 65,536 points, but points that share one timestamp, or that were written
out of time order so that their blocks overlap, are read together: a series
whose points all have one timestamp needs memory for all of them, within the
read budget. A second `assign` waits for the first and can be cancelled. If the
target tenant or graph is dropped during the call, the call fails with 22023,
and a drop waits for the window being written. A cancelled or failed call keeps
what it has copied. Series names are not
stored, so no command lists them: take the `(device_id, metric)` pairs from the
application that wrote them.

#### Dropped graphs and tenants are not erased

`DROP GRAPH` and a tenant drop make their series unreachable, including by a
graph or tenant later created with the same name. **Their points are not
erased.** `timeseries-storage` 0.2.27 has no per-series delete, so the points
stay on disk and in every backup taken afterwards. Retention is off by default,
so without it they are kept indefinitely; with it, they are removed by age like
all other points. Where erasure is required, this is a gap.

Closing it needs, upstream, an engine call that deletes a series from the
memtable, the WAL and the segments (a durable tombstone applied by compaction),
and in geode a catalog of the series of each graph and tenant, because a series
id is a hash that cannot be listed by owner.

A backup taken before a drop holds the points too, and restoring it brings
them back.

`ROLLBACK` does not undo a time-series write: `geode.ts.insert`, `insert_many`
and `assign` are durable when they return, inside a transaction or not.

### Read (read-only)

These classify read-only — a read-only user can query but not ingest.

```text
-- All points in [start_ts, end_ts] (inclusive) → rows of (ts, value)
CALL geode.ts.range(device_id, metric, start_ts, end_ts) YIELD ts, value;

-- The most recent point → 0 or 1 row of (ts, value)
CALL geode.ts.last(device_id, metric) YIELD ts, value;

-- Average per fixed-width bucket → rows of (bucket_ts, avg)
CALL geode.ts.bucket_avg(device_id, metric, start_ts, end_ts, bucket_seconds) YIELD bucket_ts, avg;

-- Downsample by interval with an aggregation → rows of (bucket_ts, value)
-- agg ∈ avg | sum | min | max | count | first | last
CALL geode.ts.sample_by(device_id, metric, interval_ms, start_ts, end_ts, agg) YIELD bucket_ts, value;
```

Example:

```gql
CALL geode.ts.range(1, 'cpu.load', 0, 2000);                          -- rows of (ts, value)
CALL geode.ts.last(1, 'cpu.load');                                    -- newest (ts, value)
CALL geode.ts.bucket_avg(1, 'cpu.load', 0, 3600, 60);                -- 60s buckets
CALL geode.ts.sample_by(1, 'cpu.load', 60000, 0, 3600000, 'max');    -- per-minute max
```

`last` on an empty/missing series returns 0 rows (not an error). For
`bucket_avg` / `sample_by`, an empty bucket yields a `NULL` value.

The bucket width (`bucket_seconds`, `interval_ms`, and the scalar `time_bucket` /
`sample_by` widths) and the `timeseries.rate` interval must be positive
(`timeseries.moving_avg` answers `NULL` for a window or step of zero or less).
`timeseries.time_bucket` takes its width in milliseconds over timestamps in
seconds; a width below 1000 is one second. A `CALL geode.ts.*` query that would
produce more than 1,000,000 rows is refused with 22023. The scalar forms
(`timeseries.sample_by`, `timeseries.time_bucket`, `timeseries.moving_avg`) return
all rows in one value and stop at 100,000, as do `timeseries.rate`,
`timeseries.derivative` and `timeseries.z_normalize`. A `sum` that does not fit an `i64` is
refused with 22023.

`dtw`, `dtw_derivative`, `dtw_open_end` and `dtw_shape` build a `len(a) * len(b)`
matrix (after differencing for `dtw_derivative`) and are refused with 22023 above
33,554,432 cells. They are also refused when a `window` above 0 is smaller than the
difference of the lengths, and for non-finite values or values whose accumulated
squared differences would overflow.

The quadratic functions are refused with 22023 above 100,000,000 inner-loop
steps: `dtw`, `dtw_derivative`, `dtw_open_end` and `dtw_soft` count
`len(a) * len(b)`, `dtw_shape` counts `len(a) * len(b) * reach` (and its `reach`
may not exceed the longer input), and `matrix_profile` and `change_points` count
the square of the number of points in the range.

An input an analytics function cannot use (a `matrix_profile` window above the
number of points, a `dtw_shape` reach of 0, a `dtw_soft` gamma that is not above
0) is refused with 22023. Too few points (none, or one for `rate`) is `NULL`.

A store backed by a data directory keeps no points in memory between queries:
every read comes from the storage engine. A write refused before it starts (the
batch limit) stores nothing; one that fails part way may have stored some points. The in-memory store (no data directory) holds every point.

---

## Points at One Timestamp

A series holds one value per timestamp: **the newest write wins**, in `range`,
`last`, every aggregate and after a restart or compaction.

This needs a `timeseries-storage` release after 0.2.27 for a store with a data
directory. With 0.2.27, reads return every write of a timestamp until a
compaction, which keeps one of them. In points written before the newer
release, writes of one timestamp that a flush put in one block are ordered by
value, so the larger is returned whichever came last.

## Value Type

**Integer (`i64`) only in this release.** Both `ts` and `value` arguments are
integers. A GQL float/decimal literal (e.g. `100.0`) for a `ts` or `value`
argument is **rejected with a clear error** — there is no wired float lane
through the Store, and accepting a Double would force a silent lossy choice. Use
`100`, not `100.0`.

A float (`f64`) value lane is a deferred, explicit follow-up.

---

## Concurrency & Durability

- **Concurrency:** the timeseries `Store` is mutex-guarded (`store_mutex`, a
  `std.Io.Mutex` in `src/timeseries/timeseries.zig`) so concurrent ingest from
  the QUIC worker pool is safe. It is a **leaf-tier lock** — it touches no other
  geode lock and is never held while acquiring another lock. See the Mutex Lock
  Ordering table in [CLAUDE.md](../CLAUDE.md).
- **Durability (GAP-0865):** points persist via the `timeseries-storage` LSM
  engine (WAL-first writes, immutable segments, double-slot manifest) and
  survive both a clean restart **and a hard kill** — `appendPoints` writes
  the CRC32C-checksummed WAL record through to the file before the in-memory
  insert, and WAL replay on open recovers un-flushed points. Regression:
  `zig build test-ts-durability` (`tests/ts_durability.zig`).
- **Fail-closed open (GAP-0865a):** a corrupt or unreadable timeseries
  directory (bad WAL checksum, corrupt/missing segment, wrong TDE key) FAILS
  the open — graph open / server start surfaces the error instead of silently
  continuing with an empty store. Opt back into the legacy degrade-to-memory
  behaviour with `GEODE_TS_DURABILITY=best_effort`.
- **fsync cadence:** the engine runs in `batch` durability mode with a
  background WAL syncer (started by geode's wrapper; fsync every ~100 ms).
  Accepted writes survive a process crash immediately (write-through); the
  power-loss window is bounded by the syncer interval.
- **Retention (GAP-0865c):** opt-in via `GEODE_TS_RETENTION_DAYS=<N>` (whole
  days, > 0). Expired data is ACTUALLY deleted: whole segments whose
  `max_ts` falls outside the window are removed from the manifest and
  unlinked from disk (engine `pruneExpired`). Passes run opportunistically on
  the ingest path (throttled to once/minute) and explicitly via
  `Store.runRetention()`. Granularity is whole segments — a segment that
  straddles the cutoff is kept until it fully expires. Default: retention
  disabled (nothing is ever deleted implicitly).
- **TDE (GAP-0865e, SONNY-6590):** on whenever `GEODE_TDE_KEY` is set (the
  same 64-hex-char key the rest of geode's TDE uses). Until SONNY-6590 it was
  opt-in (`GEODE_TS_TDE=1` as well), so a server with `GEODE_TDE_KEY` alone
  wrote time-series values in plaintext. `GEODE_TS_TDE=0` (or `false`) opts
  out, logged at ERROR on every start; it exists to read and export a store
  written in plaintext before. The engine encrypts every on-disk artefact
  with AES-256-GCM: WAL records, segment blocks (TSSEG003), and the manifest
  (TSMNF002), with per-context AAD domain separation. Reopening with a wrong
  or missing key fails closed. A plaintext store opened under the key is
  replaced by an encrypted one when it is empty; one holding data is
  refused (`TimeseriesNotEncrypted`, also under
  `GEODE_TS_DURABILITY=best_effort`) and left as it is: there is no
  in-place migration (the engine cannot list a store's series). The
  server-wide store then stops startup; a graph's store refuses the graph.
  See docs/TDE_FILE_LEVEL_ENCRYPTION.md ("Time-series") for the export
  steps. Setting `GEODE_TS_TDE=1` without a valid key, or `GEODE_TS_TDE` to
  anything but `1`/`true`/`0`/`false`, is an error (never silently
  plaintext).
- **Backup/restore (GAP-0865d):** the backup engine archives every top-level
  entry under the data dir recursively, which includes the server-wide
  `{data_dir}/timeseries/` tree and every per-graph
  `{graph_dir}/timeseries/` tree (WAL + segments + manifest + identity).
  Restore round-trips time-series points (verified by
  `tests/ts_durability.zig`). Residual: a backup taken during heavy live
  ingest copies the WAL file without quiescing the engine, equivalent to a
  crash snapshot at copy time — points accepted after the copy point are not
  in that artifact.
- **Inclusive range:** `range` returns points in `[start_ts, end_ts]` inclusive
  of **both** bounds, in both the in-memory and durable paths.

---

## Cluster Mode (2026-06-10)

Time-series ingest **fails closed in cluster mode** (`GEODE_CLUSTER_TOKEN` set):
there is no Raft replication slice for time-series points yet, so
`CALL geode.ts.insert` / `geode.ts.insert_many` are refused via
`cluster.gateUnreplicatedWrite()` — a follower returns `ClusterNotLeader`, the
leader returns `ClusterWriteNotReplicable` — rather than silently writing
node-local, never-replicated data. Standalone mode is unaffected.

The read procedures (`range`, `last`, `bucket_avg`, `sample_by`) are **not
gated**, but they serve **node-local** data only. Since cluster-mode ingest is
refused, in practice a cluster node can only return points that were ingested
before cluster mode was enabled (or placed in its data-dir via restore). A
replication slice for time-series ingest is follow-up work.

---

## Wire Protocol

Time-series ingest and queries are reachable over the QUIC wire protocol via the
`CALL geode.ts.*` procedures. Results ride the **generic GQL Execute+rows
protocol**, so **no client, proto, or transport changes** are needed to consume
them — any GQL client that can read result rows works.

---

## Verification

Time-series is held to graph-storage parity:

- **Unit tests:** `tests/ts_ingest_roundtrip.zig` (ingest / read / restart / exactness / multi-series / bounds / concurrency / float-rejection)
- **Durability suite:** `tests/ts_durability.zig` (`zig build test-ts-durability`) — fail-closed open on corruption, best_effort opt-out, hard-kill WAL crash recovery, retention prune (disk + queries), backup→wipe→restore round-trip, TDE key round-trip + fail-closed wrong-key (GAP-0865)
- **Benchmark:** a native VarianceEnvelope benchmark (added in a parallel commit)
- **Latency gate:** a CI-aware latency gate (added in a parallel commit)
- **Harness spec:** `geodetestlab-cli/specs/timeseries_basic.yml` (greenfield, forthcoming)

---

## Related

- [FULLTEXT_SEARCH.md](FULLTEXT_SEARCH.md) — the FTS surface this mirrors (`CALL geode.fts.search`)
- [optimizing-ts-storage.md](optimizing-ts-storage.md) — design/tuning notes for `timeseries-storage` against Geode's access patterns
- [API_REFERENCE.md](API_REFERENCE.md) — API reference
