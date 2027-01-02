# USAGE.md - Geode User Guide

## Quick Start

### Starting the Server

```bash
# Default configuration (QUIC/TLS on port 3141)
./geode serve

# With custom data directory
./geode serve --data_dir /path/to/data

# With custom certificates
./geode serve --cert /path/to/cert.pem --key /path/to/key.pem
```

### Connecting with Client

```bash
# Interactive REPL
./geode query

# Execute single query
./geode query "MATCH (n) RETURN n LIMIT 10"

# Execute from file (max 16 MiB / 16777216 bytes; split larger files, or
# stream them with `--batch`, one statement per line).  Files over ~16 KB are
# executed in chunks: a statement the server rejects is retried on its own so
# only that statement is lost, and the process exits non-zero.  A chunk that
# was sent and got no answer (a `--timeout` expiry, a dropped connection) is
# never sent again: the run stops there and exits non-zero (4 for a timeout),
# since the server may still be applying it.
./geode query -f queries.gql

# JSON output (default)
./geode query --format json "RETURN 1 AS x"

# Plain text output
./geode query --format txt "RETURN 1 AS x"
```

## Feature Overview (Current State)

### Single node, or a Raft cluster

`geode serve` runs a single node. Setting `GEODE_CLUSTER_TOKEN` turns on
cluster mode (Raft replication between the nodes that share the token; see
[DISTRIBUTED_QUERY_COORDINATION.md](DISTRIBUTED_QUERY_COORDINATION.md)).
There is no shard federation configured from a config file, and no
federation status procedure (SONNY-6593).

```bash
# The plan of a query
./geode query "EXPLAIN MATCH (n) RETURN n ORDER BY n.id"
```

### Backups and object storage

A backup of a running server is the store as it was at one moment. The server
copies its files while it works, then holds writes off while it copies again
what changed since. The server log reports how long that was in all
(`writes_held_ms`) and the longest single pause (`longest_hold_ms`). An open
transaction does not delay a backup: what it had written is undone when the
restored store starts. A statement that keeps the store busy for more than 60
seconds fails the backup with `BackupStoreBusy`.

A backup loads the disk like a copy of that many bytes, and commits wait for
the disk. It brings its file to the disk every 16 MiB, so that less piles up;
still, on a busy disk the slowest write beside a backup of 2 GB took 6 to 15
seconds, and beside a plain copy of the same size 6 to 7 seconds. Put
`GEODE_BACKUP_DIR` on another disk, or make backups at a quiet time.

Time-series points (`geode.ts.insert`, `geode.ts.insert_many`) are the exception:
points inserted while the time-series store flushes may be missing from a backup
made before its next flush. The fault is in the time-series library.

A backup does not checkpoint the store first. It holds the write-ahead logs since
the last checkpoint too, so after many writes it can be several times larger than
the store's data, and the first start on a restored store takes longer: the logs
are applied then, as after a crash. For a small backup use `--compress`, or make
it when little was written for a minute: the server checkpoints by itself
(`GEODE_CHECKPOINT_INTERVAL_MS`, 60000, and `GEODE_CHECKPOINT_OPS`, 50000). No
command makes a running server checkpoint; `--local` on the data directory of a
server that was stopped normally gives a small one.

Logs that checkpoints replace while the backup copies are kept until it has read
them. If they need more than the free space of the data directory's disk, the
backup gives them up and fails with `BackupLogsNoSpace`.

While writes are held off, a backup reads only what was appended to the logs
and the pages that the logs name as changed, so the pause depends on how much is
written at the time and not on the size of the store. It is at most 5 seconds
(`GEODE_BACKUP_MAX_HOLD_MS`, in milliseconds; an invalid value fails the
backup). Past that the backup fails with `BackupHoldTooLong`, and writes go on.

A backup needs free space in the directory it is written to
(`<data dir>/backups` or `GEODE_BACKUP_DIR` on a server, the directory of
`--output` with `--local`): the size of the data directory for its working
copy, and as much again for the backup file. With `--compress` the file is
smaller, by how much depends on the data. The space of the working copy is
free again when the backup ends, also when the server is killed. Without room
for it a backup fails at once with `BackupNoSpace`. The memory a backup takes
does not depend on the size of the store. An encrypted backup holds at most
64 GiB (2 GiB with FIPS cryptography, which also keeps it in memory).

A restore unpacks to disk as it reads, so its memory does not depend on the
size of the backup either (except with FIPS cryptography). It needs room for
the unpacked store twice, the second time for the copy it checks, and refuses
a backup that unpacks to more with `RestoreNoSpace`.
`GEODE_BACKUP_MAX_UNPACKED_BYTES` sets a lower limit, for any backup:
compressed, encrypted or neither (`BackupUnpackedTooLarge`).

A backup of a store with a damaged graph fails with `BackupStoreDamaged` and
names the graph and its files (pages, log, manifests, label names and the lists
of free pages are checked): it would otherwise be taken for a good one and the older ones
deleted. `geode backup create --allow-damaged` backs such a store up as it is,
with a warning in the answer. The backup keeps that note: `geode backup list`,
`geode backup info` and a restore show it. A restore names a damaged graph and restores the
others; what the damaged files held is lost, so keep the older backups. Damage
in the users and grants (`__geode_security`) refuses a restore. A restore also
names a graph for which the backup holds an older schema catalog: its indexes
and constraints need a check.

Backups are local files. geode has no object-storage (S3, Spaces, MinIO)
path: `geode backup create` writes a local file (an `s3://` or `http(s)://`
`--output` is refused) and `geode restore` reads one (an `s3://` or
`http(s)://` source is refused). Only full backups exist (no incremental
chains). To keep backups in object storage, copy the files there with your
own tool, and download one before restoring it (SONNY-6290: these docs used
to show a `geode backup --dest s3://... --mode ...` form the binary never had):

```bash
# Full backup from a running server into a local file
geode backup create --output ./full.backup --compress

# Copy it to object storage with your own tool, e.g.
aws s3 cp ./full.backup s3://my-bucket/backups/full.backup

# Restore: download the file, then restore it offline into a new or empty
# data directory. Backups do not hold the auth-chain HMAC key: give the source
# server's key file (or set GEODE_AUTH_HMAC_KEY / GEODE_TDE_KEY as it had it).
# --hmac-key-file cannot be combined with GEODE_TDE_KEY: a backup taken with
# GEODE_TDE_KEY set is restored with that key alone (it decrypts the backup and
# the HMAC key is derived from it)
aws s3 cp s3://my-bucket/backups/full.backup ./full.backup
geode restore ./full.backup --data-dir /data --yes --hmac-key-file /secure/geode_hmac_key
```

A server restore (`geode restore --server <addr>`) writes into a new
directory beside the server's data directory and the server is restarted on
it; geode cannot restore into a running server's live store. The CLI waits
up to 300 s for the server's answer to a server restore, and up to an hour for
the server to make a backup. It then receives the backup however long that takes,
and gives up after 300 s without any byte. `--timeout <seconds>` sets another
limit: for a backup, for all of it. When the CLI gives up on a backup, the server may
still be making it, and keeps it in its backup directory. The QUIC handshake waits at most
30 s, or `--timeout` when that is shorter (SONNY-6606, SONNY-6769), so a
server that does not answer is reported after 30 s, not after the whole
`--timeout`.

If a server restore times out after returning a job ID, it continues in the
background. Run `geode restore --server <addr> --job <id>` with the same
authentication and TLS options to check progress without starting a second
restore. The server retains up to eight jobs in memory. Job IDs expire on
eviction or server restart. A completed job reports the staged directory
to use when restarting the server.

### CDC

Change capture is not implemented (SONNY-6570; the capture feature is
SONNY-6572): no write is captured, so nothing reaches a webhook or any other
sink. The server reads no `cdc-config.yaml`. `CALL cdc.enable()` (Admin only)
starts the CDC engine and `CALL cdc.status()` reports its state; see
[SERVER_FEATURES.md](SERVER_FEATURES.md#51-change-data-capture-cdc-engine) for
which `cdc.*` procedures answer and which are refused with 0A000.

### Cost-Based Optimizer (Always On)

The optimizer runs by default; `EXPLAIN <statement>` shows its plan and
`PROFILE <statement>` runs it and reports what each operator did (`EXPLAIN`
takes no options):

```bash
./geode query "EXPLAIN MATCH (n) RETURN n"
./geode query "PROFILE MATCH (n) RETURN n"
```

## Query Language (GQL)

### Basic Queries

```gql
-- Simple match
MATCH (n:Person)
RETURN n.name, n.age

-- Pattern matching
MATCH (p:Person)-[:KNOWS]->(f:Person)
WHERE p.age > 30
RETURN p.name AS person, f.name AS friend

-- Optional match
MATCH (p:Person)
OPTIONAL MATCH (p)-[:WORKS_AT]->(c:Company)
RETURN p.name, c.name

-- Aggregation
MATCH (p:Person)
RETURN p.city, COUNT(*) AS population
GROUP BY p.city
ORDER BY population DESC
```

### Advanced Queries

```gql
-- Variable-length paths
MATCH (p1:Person)-[:KNOWS*1..3]->(p2:Person)
WHERE p1.name = 'Alice'
RETURN p2.name

-- Shortest path
MATCH route = shortestPath((s:City {name: 'Seattle'})-[*]-(t:City {name: 'Boston'}))
RETURN route

-- PageRank (a procedure; there is no pageRank() function)
CALL algo.pageRank.stream({iterations: 20}) YIELD nodeId, score
RETURN nodeId, score
ORDER BY score DESC
LIMIT 10
```

### Data Modification (DML)

```gql
-- Insert node
INSERT (p:Person {name: 'Alice', age: 30})

-- Insert edge (MATCH ... INSERT, ISO/IEC 39075 13.2, is not supported yet:
-- after a MATCH, write the edge with Geode's CREATE)
MATCH (p1:Person {name: 'Alice'})
MATCH (p2:Person {name: 'Bob'})
CREATE (p1)-[:KNOWS {since: 2024}]->(p2)

-- Update properties
MATCH (p:Person {name: 'Alice'})
SET p.age = 31, p.city = 'Seattle'

-- Delete edge
MATCH (p1:Person)-[k:KNOWS]->(p2:Person)
WHERE k.since < 2020
DELETE k

-- Delete node (must have no edges)
MATCH (p:Person {name: 'Alice'})
DELETE p
```

## Configuration

### Server Configuration

`geode serve --config <path>` reads these top-level keys (YAML, TOML or
JSON); a command-line option overrides the file. No other key is read: the
`server:`, `tls:`, `storage:`, `federation:` and `optimizer:` sections this
page used to show were never read (SONNY-6593).

```yaml
# geode.yaml
listen_quic: '0.0.0.0:3141'
listen_grpc: '0.0.0.0:50051'
data_dir: '/var/lib/geode'
cert_path: '/etc/geode/cert.pem'
key_path: '/etc/geode/key.pem'
log_level: 'info'
```

The others are `idle_timeout`, `persist_interval`,
`idle_in_transaction_timeout`, `transaction_timeout` (how long a transaction may
be open in all; `--transaction-timeout`, 0 = never), `grpc_session_idle_timeout`,
`grpc_max_sessions_per_principal` and `require_capability_profile`
(`src/server/cli_args.zig` `mergeFileConfig`). Timeouts and limits are whole
numbers, quoted or not, times in milliseconds; `geode serve` refuses to start
(exit 2) on any other value, such as `10s`, and on one past the option's maximum,
which the error names, here and on the command line.

### Environment Variables (Updated Set)

The log level is the `geode serve --log-level` option (there is no log
level or log format variable, SONNY-6448).

```bash
# Core settings
GEODE_DATA_DIR=/var/lib/geode

# Transparent Data Encryption
GEODE_TDE_KEY=<64 hex chars>   # Encrypts pages and the WAL of new data
```

The number variables, with their defaults and ranges, are listed in
[SERVER_FEATURES.md](SERVER_FEATURES.md#number-variables). `geode serve` refuses
to start (exit 2) on a value that is malformed or out of range.

## Monitoring

### Metrics Endpoints

The metrics listener runs only when `GEODE_METRICS_PORT` is set, on that
port, bound to `GEODE_METRICS_BIND` (default `127.0.0.1`). It serves two
paths; there is no `/ready`. A value that is not a port (1 to 65535) refuses
startup. A connection has 10 s to send its request and read the answer, and
slow ones do not delay the others:

```bash
# Prometheus metrics
curl http://localhost:$GEODE_METRICS_PORT/metrics

# Liveness ({"status":"ok"}, answered off the query path)
curl http://localhost:$GEODE_METRICS_PORT/health
```

### Key Metrics

`/metrics` carries geode's OpenTelemetry metrics
([OBSERVABILITY_ARCHITECTURE.md](OBSERVABILITY_ARCHITECTURE.md)) and these
counters and gauges (`src/monitoring/prometheus.zig`):

```
geode_queries_total
geode_queries_failed_total
geode_query_duration_seconds
geode_connections_active
geode_connections_total
geode_transactions_total
geode_transactions_failed_total
geode_nodes_total
geode_edges_total
geode_memory_bytes
```

The `geode_federation_*`, `geode_storage_*` and `geode_backup_*` names this
page used to list do not exist (SONNY-6593).

## Troubleshooting

### Common Issues

#### Cluster Troubleshooting

There is no cluster or federation status procedure (`system.federation.status()`
does not exist). A write refused on a follower answers `ClusterNotLeader`.

#### Performance Problems

```bash
# The plan, and what each operator did
geode query "PROFILE <your-query>"

# Node, edge and label counts, page size and WAL position
geode query "CALL geode.storage.stats()"
```

There is no `system.resources()` procedure; process memory is the
`geode_memory_bytes` metric.

### Log Locations

`geode serve` writes no log file of its own and has no log-file option:
read its output with `journalctl -u geode` (systemd) or `docker logs`. The
audit log is `<data-dir>/audit.jsonl`, or `GEODE_AUDIT_LOG_PATH`.

## Best Practices

### Query Optimization

1. **Always use ORDER BY with LIMIT/OFFSET** - Required for deterministic results
2. **Create indexes on frequently filtered properties** - Improves query performance
3. **Use EXPLAIN to understand query plans** - Identify bottlenecks
4. **Limit path expansion depth** - Prevents combinatorial explosion

### Cluster mode

1. **Test failover** - stop the leader and check a follower takes over
2. **Use appropriate timeouts** - `--timeout` on clients, so a query
   waiting on an election does not hang

### Backups

1. **Schedule regular full backups** - Weekly recommended
2. **Test restore procedures** - Verify backup integrity
3. **Keep the HMAC key apart from the backups** - Backups never hold
   `.geode_hmac_key`, `server.key` or `.geode_admin_password`; restoring
   auth records needs the HMAC key, so store it with your other key material
4. **Copy backups off the host** - geode writes local files only; copy them
   to object storage or another machine with your own tool

## Migration Guide

### Migration Guide

```bash
# 1. Backup existing data
geode backup create --output /backup/previous/full.backup

# 2. Stop old server
systemctl stop geode serve

# 3. Install new binaries
tar -xzf geode-v0.1.0.tar.gz
cp geode/bin/* /usr/local/bin/

# 4. Start new server
systemctl start geode serve

# 5. Verify functionality
geode query "MATCH (n) RETURN COUNT(*)"
```

### Breaking Changes

See [CHANGELOG.md](CHANGELOG.md) for the breaking changes of each release.

## Support

- Documentation: <https://docs.geode.io>
- GitLab Issues: <https://gitlab.com/devnw/codepros/geode/geode/-/issues>
- Discord: <https://discord.gg/geode>
- Email: [email protected]
