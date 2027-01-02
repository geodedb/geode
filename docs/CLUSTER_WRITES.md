# Cluster writes: what a leader replicates, what it refuses

In cluster mode (`GEODE_CLUSTER_TOKEN` set) a write is evaluated on the leader,
serialized into a Raft entry and applied on every node. A follower answers
`ClusterNotLeader` (SQLSTATE `40001`); a shape the leader cannot serialize
answers `ClusterWriteNotReplicable` (`0A000`) and writes nothing. Standalone
mode is unaffected. Reference for the codecs: `src/distributed/cluster_replication.zig`.

## What a read sees

A write is answered after a quorum stored it AND the leader applied it: every
read on the leader that starts after the answer sees it, on any connection and
over either transport; the same holds after `COMMIT`. Exceptions, each logged
as a WARN on the leader ("answered before it is applied here"):

- The apply takes longer than 10 s (a snapshot of a large store holds applies
  back), or the node pauses in between. The answer is a success whose status
  carries the note `ClusterApplyPending`: the write is stored, a read on that
  node misses it until it is applied.
- The client cancels the statement, or the server stops, during that wait. The
  answer is `40003 WriteStoredNotApplied`: the write is stored too. Do not
  write it again.

A leader that was just elected answers reads before it has applied everything
its predecessor committed: for that moment a read can miss a write the old
leader answered. Writes wait for it (below).

A read on a FOLLOWER can miss a write that was answered: it is served from that
node's own store, which applies the entry a little later (much later when the
node is behind, paused, or copying its store for a snapshot). A node that was
deposed and does not know it yet answers reads the same way. Send reads that
must see a write to the leader.

## What a write is evaluated on

The leader decides what a write does (whether the node of a `MERGE` exists,
what `n.v + 1` is) on its own store. It does so only when that store has every
entry proposed for the graph before, and, on a new leader, everything the
leaders before it left. So writers side by side on one key count exactly, also
while the leader takes a snapshot and across a change of leader.

- While a snapshot copies the store, writes to a graph wait for the copy to
  end, after the first one. A write waits 30 s at most; then it answers
  `40001 ClusterApplyPending`: it was not run, nothing is stored, retry it.
  The time it queues for the graph's lock before that does not count.
- A later statement of the same request waits for the earlier ones the same
  way. If that takes longer than 30 s, or the request is cancelled meanwhile,
  the answer is `40003 EarlierStatementStored`: the earlier statements are
  stored, this one and the ones after it did not run.

## Several statements, and transactions

BREAKING for `ROLLBACK`. A leader commits every statement as an entry of its
own, when it runs, also inside `START TRANSACTION` ... `COMMIT`. Other clients
see it at once, and **`ROLLBACK` cannot undo it**. The answers say so:

- `40001` always means that nothing of the request or the transaction is
  stored: send all of it again. Where a statement would answer `40001` after
  an earlier one was stored (a change of leader between them, say), it answers
  `40003 EarlierStatementStored`, with the number of stored statements and the
  cause. Go on from the statement that failed, and do not repeat the ones
  before it.
- Any other error of a later statement (`0A000`, `22012`, ...) is about that
  statement alone: it wrote nothing, the earlier ones are stored.
- `ROLLBACK`, and the `COMMIT` of a transaction that failed, answer
  `40003 TransactionWritesStored` when statements of it are stored, with their
  number. The transaction is over, and statements after it in the same request
  did not run. Until this release `ROLLBACK` reported
  success and `COMMIT` answered `40000 ... was rolled back`, though the writes
  stayed. 40003 (statement completion unknown) is the code Geode answers for
  every end of a transaction that leaves a part of it; `40000` would say that
  nothing is left.
- A transaction with no stored statement is as on a single node: `ROLLBACK`
  succeeds, and the `COMMIT` of a failed one answers `40000`.
- The `ROLLBACK_TO` message (a savepoint) fails when a statement was stored
  after the savepoint. The transaction stays open and can be committed.
- A transaction the server ends itself (timeout, lost connection, lost access)
  has nobody to answer; the leader logs a WARN with the number of statements
  that stay: `its stored statements were not undone`.
- A statement whose commit was not confirmed in time counts as "may be stored"
  in these messages.

To write several things or none, put them in ONE statement: it is one entry.
`START TRANSACTION { ... }`, with the statements in the braces, is one
statement too, within the limits below.

## Replicated (SONNY-6718 and earlier)

| Write | Notes |
|---|---|
| `CREATE` / `INSERT` of nodes and relationships | One chain or several (`CREATE (a:A), (b:B), (a)-[:R]->(b)`): one entry. A variable a later chain names is the node the first mention made. At most 32 nodes and 32 relationships per entry. |
| `MERGE (n:L {..})` of one node | Matched: nothing is proposed, or `SET` / `ON MATCH SET` is. Not matched: created with its `ON CREATE SET` / `SET`. |
| `MATCH ... SET` / `REMOVE`, label add / remove | The leader resolves the match and evaluates the expressions; followers apply concrete values by node id. |
| `MATCH ... DELETE` / `DETACH DELETE` | By node / relationship id. |
| `MATCH ... CREATE` between matched nodes | Head-only named chains, each variable resolving to exactly one node; several are refused (below). |

Property values that replicate: null, integer, float, boolean, string,
**DECIMAL** (an exact numeric literal such as `3.5`: coefficient and scale
travel, so `1.50` stays `1.50` on every node), and the extended values the
property store holds (lists, dates and times, ...), in their property-store
encoding. A statement that writes once per row is held and proposed as one
entry (or none).

## Refused (deliberate residuals, `0A000`, the statement writes nothing)

A retry never cures one of these, so the leader answers `0A000`, on QUIC and
gRPC, in and outside a transaction; the message starts with
`ClusterWriteNotReplicable` and says what to do. `40001` is kept for what a
retry can cure: the wrong node or a change of leader (`ClusterNotLeader`, also
while the cluster is formed or no quorum took the entry), an entry that could
not be proposed (`ClusterProposeFailed`), and a store that is behind its log
(`ClusterApplyPending`). BREAKING: until this release the refusals below were
`40001`, which many clients retry on their own.

- A relationship `MERGE` (`MERGE (a)-[:R]->(b)`) and a `MERGE` with a `RETURN`:
  the created id (the Raft index) is unknown before commit.
- A `CREATE` that mints a NEW node inside a pattern that also names a
  MATCHed one (`MATCH (a) CREATE (a)-[:R]->(:New)`): a follower would have to
  re-resolve the match. Create the node first, then `MATCH ... CREATE` the
  relationship.
- A `MATCH ... CREATE` whose `MATCH` finds several nodes for one variable. The
  message says "finds several nodes". Match each node by a property that only
  it has, one statement for each relationship.
- A property value the property store cannot hold (a map, a node, a path).
- More than 32 nodes or 32 relationships in one entry, or an entry over the
  batch byte cap. Split the statement.
- `MERGE` / `SET` / `DELETE` whose match a statement's own held earlier write
  could change (the leader cannot tell what the MERGE would have matched).
- Every write except a delete to a graph that has a constraint (`UNIQUE`, NODE
  KEY, NOT NULL / EXISTS), whatever the values are. A constraint is checked on
  the statement's own changes, and a leader has none: they are applied from
  the Raft log, after the statement, where nothing is checked. Constraint DDL
  is refused in cluster mode, so this concerns a store that got its constraint
  as a single node. A retry does not help: keep such a graph on a single node.
  The same holds on 0.8.27. 0.8.23 has no such check.
- Surfaces with no replication slice at all: `CREATE`/`DROP GRAPH`, indexes,
  constraints, auth / policy / tenant DDL, `geode.ts.*` writes, mutating
  TDE / CDC / FLE procedures (`cluster.gateUnreplicatedWrite()`).

An error of the statement itself is not one of these: a division by zero, a
wrong type, an unknown function or a failed read of the store answers the code
a single node answers (`22012`, ...), also in a property of a `CREATE`.

## Rolling upgrade

A DECIMAL or extended property travels as property tag 5 / 6 of the existing
payload magics (`GNC1`, `GNC2`, `GMRG`, `GUPD`, `GBAT`). A node running a binary
older than SONNY-6718 cannot apply such an entry (`CorruptPayload`): upgrade
every node before the first write that carries a decimal, or list, date, ...
