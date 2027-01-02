# Distributed Module

This module implements Geode's cluster layer: Raft consensus, cluster
membership and health, and Raft-replicated writes within a documented slice.
Federated / scatter-gather query coordination is **not implemented**: the
code that described it (`federation.zig`, `query_coordinator.zig`,
`enhanced_query_coordinator.zig`, `query_transport.zig`, `mod.zig`, …) was
never compiled into any build artifact and was removed on 2026-11-11
(SONNY-6279).

> Distributed mode activates when `GEODE_CLUSTER_TOKEN` is set.
> All inter-node communication is authenticated and encrypted via QUIC+TLS.

## Cluster Token Rotation (SEC-INFRA-03)

The cluster bearer token supports zero-downtime rotation via a dual-token
overlap window (`src/distributed/cluster_auth.zig`):

- `GEODE_CLUSTER_TOKEN` — the **primary** token. Required to activate
  distributed mode; always the token **sent** on outbound inter-node
  traffic (Raft envelopes, 2PC messages, cluster RPC).
- `GEODE_CLUSTER_TOKEN_PREVIOUS` — optional **secondary** token. During a
  rotation overlap window, inbound validation accepts **either** token
  (both compared constant-time). It never authenticates on its own: if
  `GEODE_CLUSTER_TOKEN` is unset the node stays in standalone mode and
  rejects everything, regardless of `GEODE_CLUSTER_TOKEN_PREVIOUS`.

Token requirements (SONNY-6600):

- Each token that is set must be at least **16 bytes**; `geode serve`
  refuses to start otherwise (exit 1, naming the variable and its
  length). Set but empty is refused too. Use a random token, for example
  `openssl rand -hex 32` (64 characters, 256 bits); no other entropy check
  is made.
- Tokens are compared in full: both are hashed with SHA-256 and the
  digests compared in constant time, so the time taken depends only on
  the two lengths. Until SONNY-6600 only the first 256 bytes were
  compared, so a token longer than 256 bytes was accepted from a peer that
  knew its first 256 bytes. Regression: `zig build test-sonny6600-cluster-token`.

Rotation procedure (no flag-day, no quorum loss). A running process only
sees the env values it started with, so the accept-both phase must complete
on **every** node before any node starts *sending* the new token:

1. On every node set `GEODE_CLUSTER_TOKEN=<old-token>` (unchanged) and
   `GEODE_CLUSTER_TOKEN_PREVIOUS=<new-token>`, then rolling-restart.
   All nodes still send the old token; restarted nodes additionally
   accept the new one. No auth failures at any point during the roll.
2. On every node swap to `GEODE_CLUSTER_TOKEN=<new-token>` and
   `GEODE_CLUSTER_TOKEN_PREVIOUS=<old-token>`, then rolling-restart.
   Restarted nodes send the new token; every node (restarted or not)
   accepts both, so mixed-version traffic stays authenticated.
3. Once all nodes run with the new primary, remove
   `GEODE_CLUSTER_TOKEN_PREVIOUS` and rolling-restart again. The old token
   is now rejected cluster-wide.

Keep the overlap window short — while `GEODE_CLUSTER_TOKEN_PREVIOUS` is
set, the old (presumed compromised-or-stale) token still grants cluster
access. Validation applies uniformly to federation HELLOs (QUIC + gRPC
handlers), Raft frames, 2PC messages, and cluster RPC frames — all routes
go through `cluster_auth.validateClusterToken`. Regression:
`zig build test-sec-infra03` (`tests/test_sec_infra03_token_rotation.zig`).

An inbound cluster connection gets a connection worker only once the token of
its first frame has been checked (`inbound_gate.zig`). Until then the accept
loop holds it:

- a wrong token closes it at once; no token within
  `GEODE_CLUSTER_INBOUND_AUTH_MS` (milliseconds from accept, default 5000,
  monotonic clock) closes it then;
- at most 128 such connections are held, and at most 8 from one address; one
  more closes the oldest;
- the token is found in the raw frame before anything is decoded, and must end
  within the first 64 KiB. Every later Raft frame is checked the same way.

## What the live cluster path provides

```
 Client request (QUIC / gRPC listener, src/server, src/transport)
      |
      v
+------------------+
|   Cluster        |  cluster.zig (ClusterCoordinator, its QUIC peer
|   Management     |  listener and raft transport), cluster_auth.zig,
|                  |  cluster_health.zig, nonce_tracker.zig
+------------------+
      |
      v
+------------------+
|   Consensus      |  raft_consensus.zig over the pinned raft library
|   (Raft)         |  (FileStorage: term, vote, log), raft_snapshot_manager.zig
+------------------+
      |
      v
+------------------+
|   Apply          |  raft_apply.zig, cluster_replication.zig,
|                  |  statement_proposals.zig, txn_coordinator.zig
+------------------+
```

- Raft consensus (`raft_consensus.zig`) over the pinned raft library. With a
  data directory the node's hard state (term and vote, written together) and
  log live in the library's `FileStorage`; what the library sends is released
  to the network only after that state is fsynced (SONNY-6563). Committed
  entries are applied to the graph store by `raft_apply.zig`.
- `ClusterCoordinator` (`cluster.zig`): static membership, leader tracking,
  health (`cluster_health.zig`), token authentication (`cluster_auth.zig`,
  `nonce_tracker.zig`) and replication (`cluster_replication.zig`).
- Raft-replicated writes within the documented slice (`docs/CLUSTER_WRITES.md`:
  what replicates, what is refused); statements are proposed
  through `statement_proposals.zig`. Write surfaces with no replication slice
  fail closed (`ClusterNotLeader` / `ClusterWriteNotReplicable`).
- Principal envelopes (`principal_envelope.zig`). EXPLAIN/PROFILE are
  node-local; `distributed_explain.zig` defines the error that refuses a
  remote plan payload (no remote consumer remains to raise it).

Queries execute on the node that receives them. There is no cross-node
scatter-gather, federated query dispatch, distributed query planning,
distributed result merge, sharding or federation-aware query optimization.

## Files (every one is reached from the server binary)

| File | Purpose |
|------|---------|
| `raft_consensus.zig` | Cluster `RaftNode` over the raft library: storage backing, the transport bridge, the per-peer outbox |
| `raft_snapshot_manager.zig` | Snapshot creation and installation |
| `raft_apply.zig` | Applies committed Raft commands to the graph store |
| `cluster.zig` | `ClusterCoordinator`: node lifecycle, replication, cluster messaging |
| `cluster_auth.zig` | Cluster token validation (incl. rotation overlap) and the verified peer dial |
| `inbound_gate.zig` | Holds inbound connections until their token is checked |
| `cluster_metrics.zig` | Pause and apply gauges of the Raft node |
| `raft_skip.zig` | Entries an operator told the node to skip (`GEODE_RAFT_SKIP_INDEX`) |
| `raft_store_base.zig` | What a node's store held when its log began |
| `raft_membership.zig` | The cluster id, and which nodes vote and count |
| `raft_log_check.zig` | `geode storage verify --check raft-log` |
| `cluster_health.zig` | Node health monitoring and failure detection |
| `cluster_replication.zig` | Replication of the supported write slice |
| `statement_proposals.zig` | Proposes statement mutations through Raft |
| `write_gate.zig` | A write's lock on the leader: evaluated only on a store with every entry applied; its answer waits for its own apply |
| `txn_coordinator.zig` | Decodes and applies replicated two-phase-commit write sets (`txn_prepare` / `txn_decide` Raft commands) |
| `nonce_tracker.zig` | Replay prevention for cluster frames |
| `principal_envelope.zig` | Serialized principal carried with cluster requests |
| `distributed_explain.zig` | `DistributedExplainUnsupported` error and message (mapped in `proto_util.zig`) |

Removed because nothing in the server reached them (no reference chain from
the server root, no symbol in the Debug binary; SONNY-6563): the
`raft_persistent.zig` wrapper (it persisted the term and not the vote),
`raft_log_storage.zig` and `raft_consensus.PersistentStorage` (a second,
unused term/vote/log store), `twophase.zig` (a 2PC transport) and
`value_convert.zig`, `query_planner.zig` (`DistributedQueryPlanner`,
`FederationManager`), `network_transport.zig`,
`enhanced_query_transport.zig`, `node_registry.zig`, `sharding.zig`,
`consistent_hash.zig` and `federation_flag.zig`. The federation and
query-coordination files this README listed before were removed in
SONNY-6279.

## Current Status

- **Consensus:** Raft leader election and log replication are functional.
  With a data directory the term, vote and log survive a restart
  (`zig build test-raft-hardstate-durability`). `RaftNode.drainReady`
  persists each Ready (raft v0.2.0 `advancePersist()`) before it sends the
  votes and replies the Ready holds and before it applies committed entries:
  a vote is durable before the grant leaves the node
  (`test-sonny6563-vote-persist-before-send`), and an entry is durable
  before it is applied or acknowledged
  (`test-sonny6611-raft-persist-before-apply`). Leader AppendEntries,
  heartbeats and InstallSnapshot go out at once, each with its own copy of
  the entry and snapshot data. If the Raft storage write fails, the node
  pauses (no Raft input, nothing sent or applied, proposals refused with
  `RaftStoragePersistFailed`) and each tick retries the write with backoff
  until it succeeds (`test-sonny6617-raft-persist-failure`). A committed
  entry the store cannot take for a reason of the node's own (out of memory,
  a full disk, a halted apply, any error not known to be the same on every
  node) pauses the node at that entry in the same way (proposals refused with
  `RaftApplyFailed`), without a snapshot or a log compaction; an entry every
  node fails alike (`isDeterministicApplyError`: a payload that does not
  decode, a dropped graph, a fixed size limit) is skipped on every node
  (`test-audit-raft-cluster`). An error that is the same on every node and
  missing from that list pauses the whole cluster at its entry (see "A paused
  node" below). An entry's
  bytes are logged and forwarded as received, never re-encoded. raft v0.2.2:
  a snapshot a follower installs is restored into the store before it is
  persisted or anything after it applies (on a restore thread while the
  node stays paused, SONNY-6636), and a store that cannot take it pauses
  the node the same way. Every node snapshots its own store past a
  threshold and compacts its Raft log there (see below). A rejected
  AppendEntries carries the
  follower's `conflict_index` / `conflict_term`. A Raft log with a damaged
  record refuses startup (`RaftStorageLogCorrupted`, `...LogAuthFailed`,
  `...LogEncryptionMismatch`) and is left as it is
  (`test-sonny6622-raft-v022-adapt`). The graphs an entry's apply writes are
  hydrated when the entry enters the log or before a restarted node
  replays it, not under `inner_mutex`
  (`test-sonny6631-apply-hydration-off-mutex`). A label or relationship type
  new to a graph an entry writes is given its id (a durable label-dictionary
  write, two fsyncs per shard set) at the same point, under the graph's
  `replicated_apply_mutex`, not under `inner_mutex`; only into a graph
  already open, never creating one (SONNY-6633 item 4, SONNY-6636).
  InstallSnapshot
  carries its chunk data, BLAKE3 digest and configuration on the wire, and a
  refused snapshot reaches the leader as a refusal; a snapshot carries the
  idempotency-key table (`test-sonny6633-snapshot-wire`). raft v0.2.3: the
  leader re-sends a refused snapshot after 16, 32, 64 ... rounds (at most
  256), not at the next round; a successful install resets the backoff.

### A paused node

A node pauses at a committed entry its store cannot take. It then takes no
Raft input, sends and applies nothing, refuses writes with SQLSTATE 40001
(`ClusterNotLeader`: nothing was applied, retry on the leader) and retries the
entry with a backoff of at most 64 ticks. A leader that pauses stops sending
heartbeats, so the others elect a new one.

**Reads on a paused node are stale.** It goes on answering reads from its own
store, which stands at the entry before the paused one, and does not say so in
the result. Take a paused node out of the read rotation.

**See it.** `SHOW CLUSTER STATUS` (Admin only) on the node itself: `paused`,
`paused_entry_index`, `paused_error`, `applied_index`, `apply_errors` (entries
whose apply failed, not retries) and `decode_errors`; these are NULL in the
rows of the other members, whose state the node does not know. Metrics:
`cluster_raft_paused`, `cluster_raft_paused_entry_index`,
`cluster_raft_applied_index`, `cluster_raft_apply_errors_total`,
`cluster_raft_apply_retries_total`, `cluster_raft_decode_errors_total`,
`cluster_raft_skipped_entries_total`.

**One node is paused, the others are not.** The cause is that node's own: a
full disk, memory, a descriptor limit, a quarantined graph. Remove the cause
and it resumes by itself; a quarantined graph needs a restart. If its store is
damaged, rebuild it (below). Do not skip the entry: the others applied it.

**Every node is paused at the same entry.** Each of them fails the entry with
an error Geode does not know to be the same everywhere, so none may drop it.
`GEODE_RAFT_SKIP_INDEX=<index>` skips one entry:

1. Read `paused_entry_index` and `paused_error` on every node. They must agree.
2. Restart every node with the same `GEODE_RAFT_SKIP_INDEX`. A node skips the
   entry only when it is paused at exactly that index and the entry has failed
   again; otherwise it logs `REFUSED` and skips nothing.
3. Check that `applied_index` moves on every node, then unset the variable.

The skip is recorded in `<data dir>/raft/skipped_entries` before it happens, so
a restart skips the entry again; do not delete that file. A value that is not
an index, or a record that cannot be read, refuses startup. The risk: the
write is lost although a client may have been told that it committed; an entry
that writes several things may have been applied in part, and not the same part
on each node; and a node that is not given the setting, or whose apply
succeeds after all, differs from the others from then on. Compare the data the
entry wrote on all nodes afterwards, and rebuild a node that differs.

**A node that takes no entries.** `SHOW CLUSTER STATUS` shows `paused` with no
`paused_entry_index` and one of these errors:

- `RaftStoreNotThisLog`: the store in this data directory is not the one the
  cluster's log began with: the directory is empty, or another node's, or
  older than its log. The log only changes what was there before it, so on such
  a store it would leave data missing without an error. The node takes no entry,
  gives no vote and gets none. Rebuild it as below. (A leader that has
  compacted its log and has not yet counted entries on this node sends it a
  snapshot, which carries the store and frees it.)
- `RaftLogLost`: for 30 s without a pause one leader has sent only entries past
  the end of this node's log: the node lost entries it had acknowledged. (A few
  such entries and then silence mean nothing: a new leader begins there.) It
  asks to be admitted again, as a node that lost its directory does ("Cluster
  id"), and is sent what it lacks. That needs a leader and no manual step.
- `RaftNotAdmitted`, `RaftNodeWithoutLog`, `RaftOtherCluster`: see "Cluster id".

How it is told: when its log is empty, a node notes a fingerprint of its store
(graph names, node ids, edge counts, index and constraint definitions, fields
configured for encryption) in `<data dir>/raft_store.base` and
`<data dir>/raft/store_base`, and every Raft frame carries it. A node whose two
files disagree refuses to start. A log from before this build has none; such a
node says "unknown" and is not checked, except that a node without any log
takes no entries from it.

<a id="rebuild-one-node"></a>
**Rebuild one node** from the data directory of another, one node at a time.
With three nodes the cluster takes no writes while the source is stopped
(steps 3 to 5). Only a cluster whose nodes were all empty when it was formed
can fill an empty directory by itself; in any other, an empty directory ends
in `RaftStoreNotThisLog`.

**Never put back an older copy of a node's own data directory** (a file-system
snapshot, a virtual machine image, a backup of the files). The node would
forget entries it acknowledged and votes it gave, and could elect a leader
without confirmed writes; nothing can tell such a copy from the real one until
the leader's entries leave a gap (`RaftLogLost`, after 30 s), which may be too
late. If an older copy is all there is, and the other nodes are a majority,
delete `raft/hard_state` from it before the first start: the node then knows
that it lost votes and joins as described under "Cluster id".

**Replace or rebuild no node while the cluster runs two versions.** A node of
an older build does not know of admissions and counts the new node at once.

1. Stop the node and move its data directory aside. Keep it.
2. Stop all writes. Wait until every other node shows the leader's
   `applied_index` and none is paused.
3. Stop one of the followers cleanly (SIGTERM): the source.
4. Copy its whole data directory to the node, then delete from the copy what
   belongs to the source alone:
   - `raft/hard_state`: the source's term and vote. Do not put the node's own
     there. Without one the node knows that it is a copy, and gives no vote
     until the cluster has admitted it.
   - `raft/.lock` and `.geode.lock`: lock files.
   - `raft/peer_versions`: what the source knows of its peers.
   - `server.key` and `server.crt`: the source's TLS identity. Put the node's
     own there if it uses these files.
   - `.geode_hmac_key` and `.geode_admin_password`: secrets of the source. The
     copied `__geode_security` graph (users, grants, policies) is verified
     with the source's HMAC key, so give the node the same key by
     `GEODE_AUTH_HMAC_KEY` or `GEODE_TDE_KEY`, as every node should have it;
     otherwise it refuses to start.

   Keep the rest of `raft/` (log, snapshot, `store_base`, `skipped_entries`,
   `tde.marker`), `raft_store.base` and `raft_store.index`: the log and the
   store belong together.
5. Start the source. Wait until the cluster has a leader.
6. Start the node with its own node id, peers and token, and the same
   `GEODE_TDE_KEY`. Wait until `applied_index` is the leader's and `paused` is
   false, then compare what matters: counts, `SHOW CONSTRAINTS`, `SHOW INDEXES`,
   a full-text search. Allow writes again.

`test-audit-raft-rebuild` does this on real servers, compares data, a
constraint and a full-text index, and then makes the rebuilt node the leader.

**All nodes must start from identical stores.** Start every node empty, or
from a copy of the same directory. A node whose store differs in its graphs,
node ids, edge counts, indexes, constraints or encrypted fields shows
`RaftStoreNotThisLog`; a difference in properties only is not found.

### Cluster id

Raft counts on a node never to forget what it acknowledged and voted. A node
that lost its data directory has forgotten both. In a cluster that began empty
nothing in its store shows it, so three rules do (`raft_membership.zig`):

- **The cluster has an id.** The first leader writes a random number as an
  entry of the log; a node has it once that entry is committed, in
  `<data dir>/raft/membership` and `<data dir>/raft_store.cluster`, and every
  frame and snapshot carries it. Until it is committed (one round trip after
  the first election) the leader answers writes with 40001, to be retried. Two
  nodes with different ids exchange nothing. An id that is not committed
  refuses nobody.
- **A node without a log and without an id votes only for one like itself**,
  which is how a new cluster is formed, and for nobody once it has heard a node
  with an id.
- **A node that lost its log or its votes is admitted again.** That is a node
  without a log that is sent entries, one with an id and no log, one whose log
  is newer than its `hard_state` (a copied directory), and one that shows
  `RaftLogLost`. It draws a random number, durably, and says it in every frame.
  Until it is admitted it gives no vote, does not stand for election, and a
  leader counts its acknowledgements only for entries that are committed
  without it. The leader writes an admission of that node and number into the
  log; the node counts again once it has applied the entry. A second loss draws
  another number.

So a node that starts late, or whose directory was emptied in a cluster that
began empty, needs no manual step, as long as the others are a majority.

`SHOW CLUSTER STATUS` on the node, and its log, say what it waits for:

- `RaftNotAdmitted`: it waits for its admission: for a leader, and for a
  majority of the other nodes.
- `RaftNodeWithoutLog`: it has no log, a node that has one asked for its vote,
  and it gave none. It joins once the others elect a leader. If they cannot,
  start the node that is missing.
- `RaftOtherCluster`: a peer belongs to another cluster (the log names both
  ids). Put the right directory back on the node whose directory was replaced,
  or correct the peer list. Delete neither before you know which holds the data.

What the rules cannot tell:

- A majority of nodes that are empty at once form a new cluster. Never start a
  majority of nodes on empty directories in place of a cluster that has data.
  The node that is left then shows `RaftOtherCluster`, and its directory still
  holds the data: see the next section.
- If the first leader of a new cluster stops in its first moments, before the
  id is committed, the cluster may elect none, even when that node is back:
  nodes without a log do not vote for one that has it, and nodes that had
  received the first entries wait for their admission. The leader takes no
  write before the id is committed, so nothing is lost by forming the cluster
  again, **once it is proven on every node** that this is what happened:

  1. This build or a newer one has run on every node since the cluster was
     first started. A cluster formed by an older build has no id either, and
     holds data: this step is not for it.
  2. Stop all nodes. Every one's data directory must be at hand; if one is
     missing, stop here. None may hold a `raft_store.cluster`.
  3. On every node `geode storage verify --check raft-log --data-dir <data dir>`
     says `"only_cluster_entries":true` (a log that is there from its first
     entry and holds only leaders' no-ops, cluster ids and admissions), or
     `"entries":0` on a node whose directory was never emptied or replaced. If
     one says anything else, writes may have been confirmed: go no further,
     put the nodes back as they were and start them all.
  4. Move each data directory aside; delete none until the cluster holds what
     it should. Start all nodes on new directories, or, if the cluster was to
     begin with data, each on a fresh copy of the store it was given at first.

A cluster formed by an older build has no id. Its leader writes one once every
node has said that it runs a build with ids and holds the leader's log; until
then the nodes vote as before, and the second and third rule protect nothing.

### A majority is lost

Two of three nodes (three of five) are lost for good, and the ones that are
left cannot elect a leader. They may hold confirmed writes: **empty none of
them**, and start no new node on an empty directory.

1. Stop every node. Keep a copy of every data directory that is left.
2. Take the one that has seen most: `geode storage verify --check raft-log
   --data-dir <data dir>` reads each log offline. The highest `last_term`
   counts, and between equal ones the highest `last_index`. Writes that only
   the lost nodes had acknowledged are gone.
3. Copy its whole data directory to the lost nodes, **including**
   `raft/hard_state`, and delete from the copies `raft/.lock`, `.geode.lock`,
   `raft/peer_versions`, `server.key`, `server.crt` and the two secrets named
   under "Rebuild one node". Delete `raft/membership` from all of them, the
   source too (the id is also in `raft_store.cluster`). With the hard state the
   copies count as members at once; without it nobody would be left to admit
   them. This is safe only
   because every node that voted or acknowledged anything else is gone or
   replaced: do the same to every node, also to those that were left.
4. Start all nodes and compare the data as after a rebuild.

### What a cluster does not maintain yet

**Vector indexes.** An entry's apply updates the full-text and exact property
indexes and no vector index, on the leader neither. The first `knn` on a node
builds the index from the store, so it holds what was written before; a vector
created, changed or deleted after that is missing or stale in `knn` on every
node until the node restarts. The label's vector dimension is not recorded
either, so a leader accepts a vector of another dimension. The maintenance
belongs in `ftsApplyMaintenanceHook` (`src/execution/fts_index_ops.zig`), beside
the full-text call, with the property value passed in: the hook runs under the
Raft `inner_mutex`, so it must use the variant that takes no graph lock
(`IndexManager.tryIncrementalInsertForPropertyInGraph`).

**`CALL geode.fts.rebuild` is refused on a cluster node** (`ClusterNotLeader`,
`ClusterWriteNotReplicable`). To allow it per node, four things must change:
the rebuild must work on its own copy of the posting lists instead of one that
an apply changes meanwhile; it must not drop the ids that applies queue while
it runs; it must not swap its result over the index of a graph that a Raft
snapshot restore has replaced in between; and it needs an entry that runs it on
the node it is sent to, where `gateUnreplicatedWrite` now refuses it as a write
that would reach one node only.

### Mixed versions

- **Upgrading from a build before 2026-12-22.** The old build logs an entry it
  cannot decode as a `write` command and forwards it re-encoded; this build
  keeps the bytes as received and skips the entry. Nodes of both kinds agree
  as long as every entry decodes, which holds unless a newer node proposes a
  format the older one lacks. Finish the upgrade before using new features.
- **From this build on** every Raft frame carries the highest command version
  its sender understands (`COMMAND_VERSION` in `raft_consensus.zig`, now 2:
  the entries of "Cluster id"; a build that skips one instead of refusing it
  learns the id later from the leader's frames). A
  leader refuses to propose a newer command (`ClusterProposeFailed`, 40001,
  nothing proposed) until every configured peer has advertised that version; a
  peer never heard from counts as the oldest. (Snapshots with catalogs are
  gated apart, by whether the peer's frames carry `store_base`: a build that
  has the version but not GRS4 also says 1.) The version a peer last
  advertised is kept in `<data dir>/raft/peer_versions`, by peer id and
  endpoint: the newest frame counts, a lower version too. So a peer that is
  down while another node restarts does not hold the cluster back, and a peer
  replaced by an older build is known only once it has sent a frame. **Once
  every node runs this build, do not replace one with a build from before
  2026-12-22 under the same id and endpoint:** until it is heard the others
  propose what it cannot read, and it has no check that would pause it. A node
  that finds a newer command
  in its log pauses with `RaftCommandTooNew` instead of skipping it, and
  applies it once upgraded. A build before 2026-12-22 has no such check. Every
  new entry format must be proposed through `versionedCommand`.

**A log holding rewritten entries.** On a node that once met an entry it could
not decode, the old build left an entry whose first byte is `01` followed by
data, where the leader holds other bytes; its log then says `committed entry
decode failed`. Nothing in Geode proposes such a command. Stop the node and
check it offline:

    geode storage verify --check raft-log --data-dir <data dir>

It lists `rewritten`, `undecodable` and `newer_version` entries as JSON and
exits 1 if there are any. It cannot see entries that a snapshot has replaced.
A node with rewritten entries has not applied writes that others may have:
rebuild it from a node without any ("Rebuild one node"), one node at a time.

### Raft snapshots into the durable store (SONNY-6633 item 2, SONNY-6636)

**Works now:** every node (leader and followers) snapshots its durable
store once its log has grown past a threshold and compacts its Raft log
there, so the log is bounded; a follower behind the leader's compacted
log restores the leader's snapshot into its durable store. Shown in one
process and in a cluster of `geode serve` processes. See "Still open"
below for what is left.

- **Taking a snapshot (`RaftNode.maybeStartSnapshot`, SONNY-6636 (b)):**
  once `SnapshotPolicy.entries` entries (`GEODE_RAFT_SNAPSHOT_ENTRIES`,
  default 10000) or `SnapshotPolicy.bytes` bytes of entry data
  (`GEODE_RAFT_SNAPSHOT_BYTES`, default 64 MiB) were applied since the last
  snapshot (0 turns a criterion off, both 0 turn snapshots off), the node,
  under `inner_mutex` and with every committed entry applied, records the
  applied index I and *holds its applies*: from then on committed entries
  are copied into a queue (`held_entries`), in order, not applied. The
  store then reflects exactly I. The snapshot thread
  (`snapshot_create_callback` = `raft_apply.createSnapshotCallbackFn`)
  checkpoints the store and archives every user graph's files into a GRS4
  snapshot (`encodeDurableSnapshot`), each graph under its read lock and
  its `replicated_apply_mutex` (`StorageAdapter.holdGraphForSnapshot`), so
  no local writer, checkpoint or label interning writes the files while
  they are read. It never takes `inner_mutex`. Meanwhile the node keeps
  ticking, heartbeating, persisting, voting and committing; only the
  applies wait. When the thread ends, `tick` (under `inner_mutex`) saves
  the snapshot to the Raft storage and compacts the log at I (raft
  `reportSnapshot`'s steps, at I rather than `log.applied`), then applies
  the held entries, at most `SnapshotPolicy.apply_budget_ns` (10 ms) per
  tick. A failure backs off and retries; an in-memory store turns
  snapshots off (`RaftSnapshotNeedsDurableStore`).
- **What the held applies cost:** a write is answered when its entry (by index
  and term, `waitForProposalCommitted`, SONNY-6844) is committed and then
  applied on the leader (`waitForOwnApply`, after the statement released its
  graph lock), so a write on a snapshotting leader takes as long as the rest of
  the copy (about 4 s for a 4.4 MB store in a Debug build on a busy disk). It
  waits 10 s at most, or until the node pauses: then the write, which is
  committed, is answered as a success with the note `ClusterApplyPending` and a
  WARN, and a read on this node can miss it until the copy ends. The next write
  to the graph is evaluated on the store, so it waits for that apply too
  (`write_gate.zig`), without the graph's lock, which the copy needs: 30 s at
  most, then 40001 with nothing stored. A request of several statements holds
  the lock across them, so no snapshot starts meanwhile (`holdSnapshots`); one
  that is due starts when the last such request ends, and no new one is let in
  before it. Measured by
  `test-sonny6636-server-snapshot`: no tick or message delivery took more
  than 147 ms during a snapshot (budget: a quarter of the 1000 ms election
  timeout) while the copy took 3.7-4.2 s; the longest of them is the save
  and compaction under `inner_mutex` (141-167 ms for that store).
- **A restart replays from the snapshot:** the log starts at the node's
  last snapshot I, and the store (checkpointed at I before the log was
  compacted) reflects some J >= I. The entries after I are applied again;
  `test-sonny6636-replay-idempotency` shows that replaying any suffix of a
  log covering every apply kind onto a store that reflects it changes
  nothing (an update, MERGE or edge naming a node a later entry deleted
  skips that node and goes on). The idempotency table comes back from the
  node's own snapshot (`raft_apply.seedFromLocalSnapshot`, at
  `ClusterCoordinator.init`): the compacted entries no longer rebuild it.
- **Snapshot and restore exclude each other** (`state_machine_io_mutex`):
  a snapshot of the leader that arrives while the node copies its own
  waits for the copy; the copy is then dropped, and the held entries the
  restored snapshot covers are dropped with it.

- **Snapshot format (GRS4, `raft_snapshot_manager.encodeDurableSnapshot`):**
  the storage engine's own files of every graph except `__geode_security`
  (whose contents belong to each node), byte for byte (`storage/graph_archive.zig`,
  the GEODBAK1 archive that backups also use), with each graph's name
  and uuid, plus the idempotency table, what the store held when the log
  began, and the two catalog files as they are on disk: `geode_catalog.dat`
  (index and constraint definitions) and `geode_fle_catalog.dat` (names,
  algorithms and roles of encrypted fields; no key). A node without the first
  would accept duplicates as leader. The second is sealed under
  `GEODE_TDE_KEY` and never replaces another: only a node with neither encrypted
  fields nor data takes it, before the graphs. If a node's own differs in
  anything (also when the leader has none), it pauses with `FleCatalogDiffers`,
  or does not start, before any graph is installed; the log names the field.
  Replacing it could end a field's protection or bring a revoked role back.
  After the restore, and at every start (a crash can come between the two
  writes), the graph rows of `geode_catalog.dat` are made to name the uuids
  of this node's graph registry (`Catalog.followGraphRegistry`).
  GRS3, the format without the catalogs, is still restored, except into a
  store that began empty (`RaftSnapshotWithoutCatalog`: rebuild that node by
  copy); it says nothing about encrypted fields, so those are not compared. A
  node whose own snapshot is a GRS3 takes a new one as soon as every node runs
  a build that can restore it. A build from before
  GRS4 pauses on one, so a leader does not send it there and logs that the
  peer must be upgraded.
  Nothing is converted, so every
  property value (including `ExtValue`s), label, edge, tenant tag, empty
  graph and per-graph index (fulltext, exact property) arrives unchanged.
  The default graph is included. The receiver checks the whole snapshot
  before it writes anything: the CRC, the graph list (a snapshot that
  names `__geode_security` is refused with `SnapshotNamesSecurityGraph`),
  that every archive entry name is safe and under a listed graph, and the
  idempotency table. Under at-rest encryption the files stay sealed, so the
  nodes must share `GEODE_TDE_KEY`. A durable store refuses the old
  JSON-lines snapshot (GRS2, which wrote every `ExtValue` as `"<ext>"`
  and carried no empty graphs) is gone: its encoder
  (`GraphStore.serializeSnapshot`, `encodeRaftSnapshot`) and its installer
  (`installSnapshotData`, `installRaftSnapshot`) were deleted, with the
  shard replication path that sent it (`ClusterCoordinator.
  replicateShardToNode`). Any other payload is refused
  (`RaftSnapshotUnknownFormat`), and so is any snapshot for an in-memory
  store (`RaftSnapshotNeedsDurableStore`).
- **Restore off `inner_mutex`:** `drainReady` pauses the node with the
  Ready (`stalled_ready`, the SONNY-6617 machinery) and runs
  `snapshot_restore_callback` on a restore thread. `tick` waits for that
  thread. On success it persists the snapshot (`advancePersist`) and
  applies the entries after it. On failure it starts the restore again
  after a backoff. While paused, the node sends nothing, applies nothing
  and refuses proposals. `inner_mutex` is never held across the restore's
  file I/O or graph locks.
- **Restore steps (`raft_snapshot_manager.restoreDurableSnapshot`):**
  1. Each graph is staged under `<data_dir>/<uuid>.restore`
     (`StorageAdapter.beginGraphRestoreAt`). The intent (fsynced, sealed
     under at-rest encryption) records the snapshot's Raft index and term.
     Each graph is then written and verified byte for byte. Nothing a
     reader sees changes during this step.
  2. The store's write lock is taken, which keeps out the persistence
     thread's checkpoints but not requests: a statement takes no store
     lock. For each graph, `GraphStore.forgetGraphBeforeRestore` drops what
     is resident, leaves the graph unbuilt and marks it restoring
     (SONNY-6749). Until step 4 no first touch builds it: the read fails
     with WouldBlock instead of building the old graph, whose completion
     persist wrote its IdMap and hydration snapshots into the restored
     directory, stamped with the restored engine's checkpoint epoch, where
     step 4 adopted them.
  3. The swap is committed (`commitGraphRestore`, unchanged below). While
     it runs, nothing opens the graphs' engines (`WouldBlock`); an open
     during the rename failed with FileNotFound, which the adapter
     remembered for the uuid, so the restored graph never opened again.
  4. `resetGraphAfterRestore` registers each graph for a build from its
     new files: resident nodes and edges, label postings and counts, MERGE
     entries (resident or not), lean backfill marks and the IdMap are gone,
     and the restored uuid is recorded. The graph builds again on its next
     touch (`endGraphRestore` also clears the mark when the restore stops
     before this step).
  5. Each graph the snapshot does not carry is dropped. The default graph
     and `__geode_security` are never dropped.
  6. The idempotency table is replaced. The server's hook
     (`index_manager.rebuildVectorIndexesForRestoredGraph`) rebuilds the
     vector indexes, which are not per graph. Fulltext and exact-property
     indexes come with the files.
- **Applied index:** finishing a restore (in the running process, or in
  `StorageAdapter.init` after a crash past the commit point) writes
  `<data_dir>/raft_store.index` (index and term, CRC'd, fsynced) before the
  intent is removed. `raft_apply` loads it with the store and applies no
  entry at or below it. A node that restarts before its Raft log persisted
  the snapshot replays its older entries; those are skipped instead of
  being applied over the restored store. A damaged file halts the apply.
- **Swap (`StorageAdapter.beginGraphRestore` / `commitGraphRestore`):** a
  restored graph keeps the uuid its files were written under. graph-storage
  binds a graph's uuid into its manifest, WAL header (`UuidMismatch`),
  shard uuids and, under at-rest encryption, its keys, and it has no re-key,
  so files cannot move to another uuid. `commitGraphRestore` works in this
  order:
  1. It rewrites the intent as committed. This is the commit point.
  2. It detaches the old engines: they are dropped, drained under their
     whole-graph lock, and freed by the last unpin with no checkpoint.
  3. It renames each staged directory into place. A graph restored again
     under its own uuid first has its live directory renamed aside to
     `<uuid>.old`.
  4. It points the registry at the restored uuids.
  5. It deletes the old directories, records the Raft index and deletes the
     intent.

  A uuid that belongs to another graph here is refused
  (`GraphRestoreUuidInUse`).
- **Crash safety:** `StorageAdapter.init` reads the intent before any graph
  opens. If the intent is not committed, the staged directories are deleted
  and the old graphs stay. If it is committed, the swap is finished. A
  damaged intent refuses the open. A crash after the swap but before the
  drops (step 5 of the restore) leaves the graphs the snapshot lacks until
  the leader sends the snapshot again: the Raft snapshot is persisted only
  after the restore returns. Tests:
  - `test-sonny6636-graph-restore-swap`: the swap alone, stopped at every
    step, with and without at-rest encryption.
  - `test-sonny6636-resident-reset`: the store's resident state.
  - `test-sonny6636-durable-snapshot-restore`: three Raft nodes in one
    process. A follower behind a compacted log catches up into the durable
    store. `inner_mutex` is free during the restore. Covered entries are
    never applied again, including after a restart. Restores stopped at
    every swap step reopen on all-old or all-restored data. A damaged or
    `__geode_security`-naming snapshot changes nothing.
  - `test-sonny6636-server-snapshot`: three Raft nodes on FileStorage in
    one process; the leader, then a follower, snapshots a 1500-node store
    past the threshold and compacts its log; a follower cut off behind the
    leader's compaction installs the leader's snapshot; the timing above;
    after a restart the log starts at the snapshot and a retried key is not
    applied twice.
  - `test-sonny6636-cluster-snapshot`: three `geode serve` processes with
    `GEODE_RAFT_SNAPSHOT_ENTRIES=25`: every node snapshots under sustained
    writes; a follower SIGKILLed while the leader compacts past it restores
    the leader's snapshot when it restarts; killed again and restarted, it
    and every other node hold each row exactly once.
  - `test-sonny6622-raft-v022-adapt`, `test-sonny6633-snapshot-wire`,
    `test-sonny6636-snapshot-over-quic`: a durable follower takes a GRS3
    snapshot of a closed leader data directory (library messages, geode
    frames, real QUIC).
- **Still open (SONNY-6636):**
  - **The Raft library writes the snapshot under the caller's lock.**
    `FileStorage.saveSnapshot` writes and fsyncs the whole snapshot (and,
    under TDE, seals it) inside `inner_mutex`, and a leader reads it back
    from disk under `inner_mutex` each time it sends it to a lagging
    follower (`sendSnapshotTo`). Both grow with the store (141-167 ms for
    4.4 MB measured): for a store of gigabytes they delay heartbeats past
    the election timeout. A raft API that stages the data off the lock
    and commits it under it is owed.
  - **The Raft index is recorded only by a restore,** not at each
    checkpoint.
  - **Applies are held for the whole copy,** so a snapshotting node serves
    reads that lag its commits by the length of the copy.
  - **Catalog changes do not replicate.** Index, constraint and tenant DDL
    is refused in cluster mode (`gateUnreplicatedWrite`), so nodes
    bootstrapped alike hold the same rows. Only a snapshot carries the index
    and constraint rows to another node.
  - **A snapshot is built and held in memory whole** (the raft library
    takes a `[]const u8`), once on the node that takes it and again each
    time a leader sends it.

- **Cluster:** membership is the static `--peers` / `GEODE_PEERS` list read
  at startup; there is no dynamic join or leave (a JOIN_CLUSTER message is
  answered with ERR; the uncompilable, never-called `handleJoinCluster` and
  topology serializer were removed, SONNY-6459). `ClusterCoordinator` runs
  health checks (a peer is failed when it is not heard from for 5 s) and
  protobuf-based intra-cluster messaging.
- **Shards:** nothing in production fills `cluster_state.shards`, so shard
  forwarding (`forwardToShard`), replica promotion on node failure
  (`promoteReplica`) and the replication-factor repair
  (`ensureReplicationFactor`) never run outside tests; the shard data
  replication loop that sent a lossy JSON-lines copy of the whole store to
  a shard's replicas (`replicateShardToNode`) was deleted (SONNY-6636)
  (`zig build test-cluster-forward-to-shard` populates shards by hand). A
  failed node's raft role is taken over by raft leader election, not by
  shard failover.
- **Writes:** Replicated within the documented slice; other write surfaces
  fail closed in cluster mode.
- **Two-phase commit / distributed transactions:** not available. Nothing in
  the server proposes a `txn_prepare` or `txn_decide` entry (the only
  proposer, `statement_proposals.zig`, proposes `graph_mutation` entries), so
  the `TxnCoordinator` apply arms run only in tests; `twophase.zig` is not in
  the server binary (SONNY-6547).
- **DDL:** not replicated. Nothing proposes a `schema_change` entry; in
  cluster mode CREATE/DROP GRAPH, index, constraint, policy, auth and tenant
  DDL are refused by `cluster.gateUnreplicatedWrite()` (follower:
  `ClusterNotLeader`, leader: `ClusterWriteNotReplicable`). The
  `schema_change` apply arm in `raft_apply.zig` is the receiving side of a
  future replicated DDL, exercised only by tests (SONNY-6547).
- **Distributed / federated query coordination:** not implemented (removed
  2026-11-11, SONNY-6279; the code was never wired into a build artifact).
