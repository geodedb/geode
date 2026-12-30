# Reading graph changes

Use this stream for an incremental projection of statement changes on
one Geode server. Enable capture before the source writes begin. A graph
restore, replica apply and an external sink have separate lifecycles.
Rebuild from a consistent source snapshot after replacement or failover.
The sequence describes capture order on this server. It does not describe
a cluster log position or guarantee one atomic commit with the graph WAL.

## Set the retention window

Set `GEODE_CDC_ENABLE=1` at server startup. In permissive mode an
administrator can also call `cdc.enable()`. Strict tenancy reserves global
controls and diagnostics for the deployment. Bind the administrator session
to the intended tenant and select the graph before reading or acknowledging.

| Variable | Default | Valid range | Purpose |
| --- | ---: | ---: | --- |
| `GEODE_CDC_MAX_PENDING` | 100000 | 1 to 1000000 | Retained events in the shared stream |
| `GEODE_CDC_DLQ_CAPACITY` | 10000 | 1 to 100000 | Retained dead letters |

`GEODE_CDC_STREAM_RETAIN` is the older name. An explicit
`GEODE_CDC_MAX_PENDING` takes precedence. Restarting with new bounds first
replays the old window and acknowledgements, then resizes and saves it.
Growing a window never recovers discarded entries. A transaction can
span more rows than a small window. Open transactions share a staging
limit of the larger of 100000 and the configured event capacity.

An event carries its sequence, tenant, graph, operation, entity type and
number, and timestamp in milliseconds. Data values stay in the graph. A
committed batch receives consecutive positions. Rolled-back changes and
statements undone at a savepoint are excluded. A reader can see gaps
between numbers because other graphs and tenants share the sequence.
Never use a timestamp to decide which event comes next.

## Resume a consumer

```sql
CALL cdc.subscribe();
CALL cdc.get_checkpoint('sonny-projector');
CALL cdc.get_events(42, 250);
CALL cdc.checkpoint('sonny-projector', 87);
CALL cdc.get_watermark();
CALL cdc.get_dlq(25);
```

1. Choose a stable consumer name per tenant and graph. Use up to 128
   letters or digits from ASCII, periods, underscores or hyphens. The
   shared checkpoint table holds at most 4096 entries.
2. Read the saved checkpoint. No row means this consumer has not
   acknowledged any work. For a new projection take the subscription's
   `resume_token` **before** taking a consistent snapshot. Install the
   snapshot and replay from that token. Make application idempotent so
   overlap with the initial snapshot is safe.
3. For an existing checkpoint resume at its sequence plus one. Reads are
   inclusive. For example, if the saved sequence is 41, read from 42.
   An omitted limit requests up to 10000 rows. A numeric second argument
   limits the page. A string in that position retains the historical
   tenant check. Zero as a starting sequence explicitly requests the
   oldest retained event and cannot establish complete history.
4. Make the page durable in the projection before acknowledging the
   last **visible** position, such as 87. Use a separate autocommit
   request. Repeating the same checkpoint returns its original receipt.
   A checkpoint cannot move backwards or acknowledge another scope's
   event. A lost response can be reconciled with `get_checkpoint`.
5. SQLSTATE `72000` means a position has expired. Stop incremental
   delivery and rebuild from a fresh source snapshot. Do not silently
   switch to zero. A new subscription gives the next future position.

## Overload and recovery

`get_watermark` reports the global high position and capacity, pending
work for the selected scope, pressure and dead-letter depth. The retained
ring discards its oldest entry on overflow. An entry still needed by any
registered reader in scope (or with no checkpoint yet) goes to the bounded
dead-letter ring. A full dead-letter ring discards its oldest entry.
`get_dlq` reports the original position, tenant, graph, entity, reason
and drop time. It is a diagnostic aid. Rebuild an incomplete projection
from its authoritative source. See [CDC metrics](geode-metrics-instrumentation.md#change-capture).

Persistent stores keep `tenant_cdc.wal` beside graph data. The framed
journal preserves the high position, retained changes, dead letters and
checkpoints. It uses the existing data-directory sealing policy. It is
compacted by atomic replacement. Individual encoded records or a compacted
snapshot must fit in 128 MiB and the journal in 256 MiB. Size the queues to
the graph names and write volume, with space for both files during replacement.
An in-memory store has no recovery across processes.

On a capture failure the graph write can already be committed. Capture
stops serving results and tries to persist an empty `tenant_cdc.wal.gap`
marker so a restart also refuses an incomplete stream. If the disk cannot
accept the marker, the operator must still treat the stream as incomplete.
Retain the evidence, stop consumers, repair storage and reconcile a
consistent source backup and fresh projection before resuming. Never clear
a marker to suppress the error. Start a new consumer baseline after a
capture pause, disabling the stream, a journal failure or an unverified
restore. A checkpoint alone cannot prove that changes committed while
capture was offline were recorded.
