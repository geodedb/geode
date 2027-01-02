# Cluster writes: what a leader replicates, what it refuses

In cluster mode (`GEODE_CLUSTER_TOKEN` set) a write is evaluated on the leader,
serialized into a Raft entry and applied on every node. A follower answers
`ClusterNotLeader` (SQLSTATE `40001`); a shape the leader cannot serialize
answers `ClusterWriteNotReplicable` (`40001`) and writes nothing. Standalone
mode is unaffected. Reference for the codecs: `src/distributed/cluster_replication.zig`.

## Replicated (SONNY-6718 and earlier)

| Write | Notes |
|---|---|
| `CREATE` / `INSERT` of nodes and relationships | One chain or several (`CREATE (a:A), (b:B), (a)-[:R]->(b)`): one entry. A variable a later chain names is the node the first mention made. At most 32 nodes and 32 relationships per entry. |
| `MERGE (n:L {..})` of one node | Matched: nothing is proposed, or `SET` / `ON MATCH SET` is. Not matched: created with its `ON CREATE SET` / `SET`. |
| `MATCH ... SET` / `REMOVE`, label add / remove | The leader resolves the match and evaluates the expressions; followers apply concrete values by node id. |
| `MATCH ... DELETE` / `DETACH DELETE` | By node / relationship id. |
| `MATCH ... CREATE` between matched nodes | Head-only named chains, each variable resolving to exactly one node. |

Property values that replicate: null, integer, float, boolean, string,
**DECIMAL** (an exact numeric literal such as `3.5`: coefficient and scale
travel, so `1.50` stays `1.50` on every node), and the extended values the
property store holds (lists, dates and times, ...), in their property-store
encoding. A statement that writes once per row is held and proposed as one
entry (or none).

## Refused (deliberate residuals, `40001`, nothing written)

* A relationship `MERGE` (`MERGE (a)-[:R]->(b)`) and a `MERGE` with a `RETURN`:
  the created id (the Raft index) is unknown before commit.
* A `CREATE` that mints a NEW node inside a pattern that also names a
  MATCHed one (`MATCH (a) CREATE (a)-[:R]->(:New)`): a follower would have to
  re-resolve the match. Create the node first, then `MATCH ... CREATE` the
  relationship.
* A property value the property store cannot hold (a map, a node, a path).
* A `CREATE`, or a `MERGE` that creates, setting a field-level encrypted
  property (0A000 `EncryptedFieldNotReplicable`, audit GD-2): the Raft log
  would hold its plaintext, and the envelope is bound to an id the record only
  gets when the entry commits. Create the node without the property and set it
  with `MATCH ... SET`, which replicates the envelope. A relationship property
  has no such form: set it before enabling cluster mode.
* With a field-level encrypted field configured: a `SET` or `MERGE` on a node
  whose labels or protected values another entry changed after the leader read
  them, or while the leader's store is more than 5 s behind its log
  (`ClusterFleStateNotCurrent`). Retry it. The leader waits for its store
  before the statement reads, with the graph's lock released, so the wait
  delays neither other writers nor a Raft snapshot; a statement that writes no
  protected property and no label that has one does not wait.
* More than 32 nodes or 32 relationships in one entry, or an entry over the
  batch byte cap.
* `MERGE` / `SET` / `DELETE` whose match a statement's own held earlier write
  could change (the leader cannot tell what the MERGE would have matched).
* Surfaces with no replication slice at all: `CREATE`/`DROP GRAPH`, indexes,
  constraints, auth / policy / tenant DDL, `geode.ts.*` writes, mutating
  TDE / CDC / FLE procedures (`cluster.gateUnreplicatedWrite()`).

## Requests forwarded for a user

A client that logs in as `geode-cluster` with the cluster token is a peer. It
may name in ExecuteRequest field 4 (the principal envelope) the user a request
is for; `geode query --forward-principal` does.

* For that request the forwarded user's name, role and tenant replace the
  peer's everywhere: row policies, denied labels (also in the results of
  procedures and algorithms), encrypted fields, per-graph grants, the audit
  records that name a user (refusals and security changes), and every later page
  of the result, which a PULL fetches without an envelope.
  The connection's next request is the peer's own again, unless it names a user
  too.
* The server decides the user's tenant as at their own login: under strict
  tenancy a tenant the envelope names needs a tenant-binding grant of the user
  (an Admin may name any registered one), else 42501; without one they get their
  home tenant, or none. The tenant of the peer's connection is not theirs. With
  strict tenancy off nothing is checked, as at a login, and the connection's
  tenant stands where the envelope names none.
* An envelope without a built-in role gives its user none.
* Encrypted fields: the FLE role the peer's HELLO named counts if the forwarded
  user holds it.
* Users forwarded on one connection share nothing of its session. Each has
  their own graph, schema, time zone and session parameters there, and the
  peer has its own.
* The request starts on the graph the envelope names, else on the one its user
  last chose on this connection (`USE GRAPH`, or an earlier envelope), else on
  the connection's. The user must be able to bind it, as at a login of their
  own: else 42501 (3F000 for a graph that does not exist), never another graph
  instead. A user who may not bind the connection's graph needs one in the
  envelope.
* A user who may no longer bind the graph their open transaction is on, or lost
  the grant of the tenant it is in, cannot go on with it: their next request,
  whatever graph and tenant it names, is refused (42501) and the transaction
  undone at once, so that a `COMMIT` stores nothing and neither the graph nor the
  connection waits for them. Their next statements answer as after a time
  limit (25P02 until `ROLLBACK` or `COMMIT`), then 42501 again until they name a
  graph and tenant they may use. A request that only names a wrong graph or
  tenant ends nothing, nor does a smaller role that may still bind the graph: a
  write is refused (42501), and the user can still commit or roll back.
* A transaction may change several tenants, one request after another; the rule
  above holds for each of them, and not for one they only read in. Counted is
  every statement that writes and succeeds, also one that matched nothing. At
  most 64: the change in one more is refused (54000) and the transaction undone.
* An open transaction is its user's, and so is one a failure aborted until they
  end it. Any request of somebody else on the connection, the peer included, is
  refused meanwhile (25000) and changes nothing. BEGIN, COMMIT, ROLLBACK,
  SAVEPOINT and ROLLBACK TO messages carry no envelope: they are the peer's own.
  A forwarded user begins and ends a transaction with statements (`START
  TRANSACTION`, `COMMIT`, `ROLLBACK`). A peer that serves several users at once
  should give a transaction a connection of its own.
* `--idle-in-transaction-timeout` (10 minutes by default) and
  `--transaction-timeout` end a transaction a forwarded user abandoned, also one
  a failure aborted. It is rolled back and the connection is free for the others,
  with the peer's session as it was. Its user's next statements answer 25P02
  until they send `ROLLBACK`, or `COMMIT`, which fails (40000). A request refused
  before it runs (28000, 25000, a graph or tenant the user may not use) does not
  count as use of the transaction. It does keep the connection from being idle
  (`--grpc-session-idle-timeout`). The peer's own transaction
  ends as any client's: over QUIC it is aborted until the peer ends it, over gRPC
  its session is closed.
* A user who is disabled on this server, or was dropped there, is refused (28000,
  audited), as at a login of their own, and an open transaction of theirs is
  undone at once, a result not fetched to its end dropped. Once they are enabled
  again they go on with their graph and settings, and are told of the
  transaction as after a time limit (25P02 until `ROLLBACK` or `COMMIT`). A user
  made again under the name of a dropped one inherits nothing: no graph,
  parameter, transaction or result, and no word of them. A user first created
  here while a peer already speaks of them goes on, an open transaction
  included. Each request has the role in its envelope and the grants stored here
  at that time. A user this server never
  knew is whom the peer says, with the role in the envelope. The server
  remembers whom it dropped until it restarts: after that they are unknown to it,
  so drop them where the peer gets its users from too. Role and password are not
  compared with this server's.
* A connection (over QUIC, each stream) keeps the session of at most 256
  forwarded users. For one more it drops the one who has not asked for longest,
  and never one with an open transaction or a result to fetch; if there is no
  other, the request is refused (53300).
* A dropped user who had chosen a graph and whose next request names none, or who
  had set a schema, time zone or parameter or not yet ended an undone
  transaction, is told once (55000, nothing ran) and starts afresh. A request
  refused for another reason does not count as telling them.
* The connection remembers 65,536 users it dropped and who are not back, by 128
  bits of a hash each, and all connections of the server together have room for
  1,048,576. Up to there nobody else is told: none of 20,000 users in
  `test-audit-forwarded-limits` (2026-12-24). Past either, every user it does not
  keep is told once, also one who lost nothing, until the connection ends:
  repeat the request, or use another connection.
* A peer that logs in again over gRPC, or as somebody else on a QUIC stream, has
  a new connection as far as its users go: nothing of theirs is kept, and
  nobody tells them.
* The audit records of a statement (`GEODE_AUDIT_GRAPHS`) name the forwarded user
  and their tenant. One refused before it ran as them (28000, 25000, a graph or
  tenant they may not use) is in the security graph's log under their name.
* An envelope that is cut, damaged, without a user name, or with a user, role,
  tenant or graph name of over 255 bytes is refused (28000) and audited. From
  any other login the field is ignored.

The envelope has no MAC or signature of its own. The channel protects it: it
travels inside TLS, on a connection whose login proved the cluster token.
Nobody without the token can put an envelope where it counts or change one on
its way, and whoever has the token could sign any envelope. So the token is
worth as much as every user's password together: keep it, and rotate it, like
one. Peers have to verify the server's certificate (`--ca-cert`); without that,
someone in between can read the token itself.

`zig build test-audit-forwarded-identity`, `test-audit-forwarded-reads`,
`test-audit-forwarded-tenant`, `test-audit-forwarded-session`,
`test-audit-forwarded-rows`, `test-audit-forwarded-limits`,
`test-audit-forwarded-txn-tenants`.

## Rolling upgrade

A DECIMAL or extended property travels as property tag 5 / 6 of the existing
payload magics (`GNC1`, `GNC2`, `GMRG`, `GUPD`, `GBAT`). A node running a binary
older than SONNY-6718 cannot apply such an entry (`CorruptPayload`): upgrade
every node before the first write that carries a decimal, or list, date, ...
