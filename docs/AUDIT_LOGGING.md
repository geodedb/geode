# Audit Logging

Geode writes audit records to local, append-only JSON Lines files with a hash
chain and Ed25519-signed digests. There are three separate logs:

| Log | Records | Default |
| --- | ------- | ------- |
| `<data dir>/<graph uuid>/audit.jsonl` of `__geode_security` | security changes: users, roles, grants, policies, tenants, TDE, backup and restore | on |
| `<data dir>/<graph uuid>/audit.jsonl` of a user graph | the statements run on it ([below](#statement-auditing-geode_audit_graphs)) | off: `GEODE_AUDIT_GRAPHS` |
| Command audit | the start and end of `geode` commands ([below](#command-audit-geode---audit-geode_audit_)) | off: `GEODE_AUDIT_*` |

The server writes its records on the thread that serves the request, to the
file only: it sends them to no syslog or SIEM and does not trace them. It
[rotates](#file-rotation) the files and deletes none. Ship and archive them
with your own tools.

## Statement auditing (`GEODE_AUDIT_GRAPHS`)

`GEODE_AUDIT_GRAPHS=orders,customers` audits every statement run on those
graphs, over QUIC and gRPC alike; `*` means every user graph, those created
later included. Names are case sensitive. The variable is read at startup, and
a listed name that no graph has is logged then (the graph is audited if it is
created later). Unset or empty, nothing is audited and a statement pays for one
check.

A record holds:

| Field | Content |
| ----- | ------- |
| `event_type` | `data_access`, `data_modification`, `schema_change` or `configuration_change` (users, roles, policies) |
| `action` | the kind of each statement in the program, such as `Query` (a read, or a change of what `MATCH` found: see `details.changes`), `Create` or `CreateUser`; `Unparsed` when it does not parse |
| `resource.graph` | the graph the record is about |
| `result` | `success`; `failure` for a refusal for lack of permission or a login (SQLSTATE 42501, 28xxx); `error_` for any other error; `partial` for the record written before a change |
| `tenant`, `session` | the session's tenant; the first 16 hex digits of the SHA-256 of its id (the id itself gives access to a gRPC session) |
| `ip_address` | the client's address |
| `details.username` | the authenticated user |
| `details.phase` | `started` or `finished` |
| `details.changes` | what the statement can do: `create`, `update`, `delete`, `schema`, `write`, `security`; empty for a read |
| `details.sqlstate` | the error answered, if any (58000 for one the server did not expect) |
| `details.statement` | a number shared by the records of one statement |
| `details.transaction` | the number of the explicit transaction the statement ran in; absent outside one |
| `details.rows` | the rows the statement produced; absent when it failed, and for a scan whose rows the client pulls page by page |

**The statement's text, its literals and its parameters are never recorded,
nor anything derived from the text.** (A hash of it, recorded for a short time
in development builds, let a reader of the log recover short literals and
mistyped password statements by guessing.)

Where a statement is recorded:

- in the log of each listed graph it reads or writes;
- `USE GRAPH g` and `SESSION SET GRAPH g` also in the log of `g`, whatever
  graph the session was on;
- a statement of a user who has no access to `g`, a refused `USE GRAPH g` for
  one, in the log of `__geode_security` instead: a user who may not use `g` can
  neither fill its log nor use up its limit (see
  [Refusals in large numbers](#refusals-in-large-numbers)). Whoever may use it
  can, by using it. A request that did something on another graph before it was
  refused is recorded in that graph's log too, whatever it was refused for: a
  read is not hidden by the refused `USE GRAPH` after it;
- `CREATE GRAPH g` and `DROP GRAPH g` also in the session graph's log, and,
  when `g` is audited, in the log of `__geode_security`;
- `CALL geode.fts.*` in the session graph's log, the graph it works on;
- `CALL geode.ts.*` also in the log of `default`, whose store holds every time
  series;
- `CALL geode.tenant.drop` and `geode.tenant.backfill_edge_tags`, which change
  rows in every graph, in the log of `__geode_security` and of every audited
  graph;
- one refused before its graphs are known (a syntax error) in the session
  graph's log.

The MCP server is a client of a server, which records its statements.

### Refusals in large numbers

A client can repeat a refused request as often as it likes. In the log of
`__geode_security` and in the server's own log, refusals of one kind are
therefore recorded one by one only up to 10 a minute. The rest are counted, and
a further record says how many in `details.suppressed`, at the end of the minute
and at shutdown. While it goes on the interval doubles, up to an hour. A crash
loses the count of the current interval, not the record that refusals were being
suppressed. Successful changes are always recorded, and so are failed logins,
whose number the login rate limit bounds.

What makes a kind, and the limits:

| | |
| - | - |
| user | the authenticated user; clients without a login are one user, with no name |
| client address | the addresses of an IPv6 /64 are one, except link-local (`fe80::/64`), NAT64 (`64:ff9b::/96`) and IPv4-mapped ones |
| graph | the graph refused, by name; all graphs that do not exist are one, `(no such graph)` |
| action | what was asked of the graph: `UseGraph`, `SessionSet`, `CreateGraph`, `DropGraph`, `CallProcedure` or `Statement`, whatever else the request holds; in the server's own log the procedure or the kind of change refused |
| recorded in full | the first 10 of a kind in an interval, then one record with `suppressed` 1; these name the request's statements and graph in full |
| kinds of one user | 64 in each of the two logs. Past them the user's kinds differ only by graph: address and action are left out, and the action reads `(several)` |
| names | compared by their first 256 bytes |

A user's kinds take no room from another's, so a flood hides neither what
others do nor which graph is asked for: the first refusals on each graph are
recorded with its name. Clients without a login share their 64.

### Transactions

An explicit transaction has records of its own in the log of every audited
graph it touched, whether it is run by messages or by statements:

| `action` | Written |
| -------- | ------- |
| `TransactionBegin` | when it first touches the graph |
| `TransactionCommit` | `partial` before it commits, if it could have changed the graph; `success` once it has |
| `TransactionRollback` | `success` with `details.reason` `rollback` when the client asked; otherwise `error_` with the reason |
| `TransactionSavepoint`, `TransactionRollbackToSavepoint` | `details.savepoint` numbers the savepoint; its name is not recorded |

The other reasons are `disconnect`, `session_timeout` (its session was closed
for a timeout), `transaction_timeout` (`--transaction-timeout` or
`--idle-in-transaction-timeout`, the session stays), `access_lost`,
`statement_failed`, `commit_not_recorded` and `aborted`. A `success` record of
a statement with a `details.transaction` says that the statement ran. Whether
its changes were kept is what the transaction's last record says.

### When a record cannot be written

- **The log cannot be opened**: the graph does not open. Its statements fail
  until the log can be opened, as `__geode_security` refuses to open unaudited.
- **Before a change**: a statement that can change something writes a `started`
  record before it runs. When that fails the statement is refused with 58000
  and changes nothing.
- **Before a COMMIT**: the `partial` record is written first. When that fails
  the transaction is rolled back and the COMMIT answered with 58000.
- **A read** is answered; the failure is logged (`AUDIT WRITE FAILED`).
- **After a change**: the statement has already run, so its answer stands. The
  failure is logged, and its `started` record shows that it ran.
- **A graph is dropped or replaced**: its log is moved first (below). When the
  log cannot be moved, or the statement not be recorded, the graph is not
  dropped (58030, 58000).

So a `started` record without a `finished` one, or a `partial` commit without
its `success`, means a crash or a full disk in between, and that the outcome is
unknown.

### Limiting the size (`GEODE_AUDIT_MAX_BYTES`)

A full disk stops writes on every graph. `GEODE_AUDIT_MAX_BYTES` (default 0:
none) bounds the bytes that one user graph's log, rotated files included, may
take. The server warns at 80 % of it. At the limit it refuses the graph's
statements with 58000, **reads too**, because it could not record them; other
graphs are not affected. An eighth is kept back for the records that end what
has begun, so a request that is only `COMMIT` or `ROLLBACK` still ends an open
transaction; one with anything else in it is refused.

No record is ever deleted to make room. When the limit is reached the server
rotates the log, so that everything in it can be archived: move the rotated
files (`audit.jsonl.<ms>`) elsewhere, and the graph is served again within a
second, without a restart. Moving `audit.jsonl` itself helps too: the server
then goes on in a new one. Move it with a rename within the file system; a copy
followed by a delete loses the records written in between. A running server
continues the chain after either; verify what is left with
`--allow-missing-start` (a new file has no DIGEST yet, which the verifier
reports, until its 100th record or a shutdown).

**Leave the newest file in place**, live or rotated. A server that starts takes
the last number and hash from the files it finds. With none left it begins a new
chain at 1, which verifies without an error and does not show that anything is
missing. Keep the last `seq_no` and `event_hash` of what you archive somewhere
else, and check that the log goes on from them.

`GEODE_AUDIT_ROTATE_BYTES` must fit in the limit. The server does not start when
both are set and the rotation size is 0 or larger than the limit. When only the
limit is set, the rotation size is a quarter of it, at most 100 MiB.

The limit does not apply to `__geode_security`, whose log takes logins and
grants.

Whoever may read the graph can use up its limit by reading, and so stop the
graph for everybody until files are archived. Alert on the warning at 80 %
(`the audit log is near GEODE_AUDIT_MAX_BYTES`), archive on a schedule, and set
the limit to several times what the graph writes between two runs.

### The log of a dropped graph

`DROP GRAPH`, `CREATE OR REPLACE GRAPH` and the graphs dropped with a tenant
keep the log. It is moved, with its rotated files and keys, to
`<data dir>/dropped_audit/<graph uuid>/` (directory 0700, files 0600). The uuid
is the graph's own, so a later graph with the same name does not collide with
it. The records in it name the graph. Nothing deletes these directories; the
size limit does not count them.

### What it does not cover

- An error while later pages of a result are fetched is not recorded.
- Records are not synced to disk one by one: a power failure can lose the last
  ones, and with them the `started` record of a change that did reach the disk.
- The log is not encrypted, `GEODE_TDE_KEY` or not.
- In a cluster the member that served the statement records it; members that
  only apply it do not. A member that restores a graph from a Raft snapshot
  replaces the graph's directory, its log included.
- Refused logins, and requests refused before a session exists, are not
  statements.

## Hash Chain & Verification

Geode's audit stream is a canonical JSON Lines (JSONL) append-only log. Each record carries seq_no, a hash chain, and periodic Merkle digests signed with Ed25519 (default ON).

### Record Structure

- **Canonical keys** (order): `stream`, `hash_v`, `seq_no`, `timestamp`,
  `event_type`, `tenant`?, `actor`, `origin`, `resource` (`type`, `id`,
  `graph`?), `action`, `result` (these three not in a DIGEST), `session`?,
  `reason`?, `policy_id`?, `ip_address`?, `query_hash`?, `details`,
  `prev_hash`, `event_hash`, `signature`. `?` marks a field written only
  when it is set; `details` keys are sorted.
- **Hash algorithm**: SHA-256.
- **Chain**: `prev_hash` of record i equals `SHA-256(event_hash of i-1)`. First `prev_hash` is `SHA-256` of 32 zero bytes
- **Digest**: Every 100 events (configurable), a DIGEST record is appended containing the Merkle root over the event_hashes written since the last DIGEST (since the logger opened, after a restart) and an Ed25519 signature over its own event_hash. A clean close and a rotation also append one when records were written since the last DIGEST.

### What `event_hash` covers (hash format 2, SONNY-3147)

Every record the writer emits carries `"hash_v":2` and

```text
event_hash = SHA-256( "geode.audit.event_hash.v2" 0x00
                      || kind || 0x00
                      || prev_hash (32 raw bytes)
                      || body )
```

- `kind` is `event`, `digest` (`event_type` `DIGEST`) or `key_epoch`
  (`resource.type` `audit_key_epoch` and `action` `KEY_EPOCH`), so one kind
  of record cannot be passed off as another.
- `body` is the record line's exact bytes from `{` up to and including the
  `,` before `"prev_hash"`: every field the record carries, in the order
  above. The writer has one encoding: strings are JSON-escaped one way
  (`writeJsonString`), numbers are decimal without sign or exponent, the
  timestamp is `YYYY-MM-DDTHH:MM:SS.mmmZ`, `details` keys are sorted, an
  absent optional field is omitted and an empty one is written (`""`,
  `null` details vs `{}`), so absent and empty hash differently. The line
  ends `"prev_hash":"<64 hex>","event_hash":"<64 hex>","signature":null}` or
  `...,"signature":"<128 hex>"}`; a verifier splits a line from that fixed
  tail, never by searching for the field names.
- A change to any field of a record (the timestamp, actor, tenant, session,
  client address, reason, policy id, query hash, result, resource type, id
  or graph, action, event type, details) changes its event_hash.

**Format 1 (before SONNY-3147).** Records without `hash_v` were hashed as
`SHA-256(prev_hash || event_type || resource.id || action)` (for a DIGEST,
`"digest"` and `"EMIT_DIGEST"`). Their timestamp, actor, tenant, session,
client address, reason, result, resource type and details are **not
tamper-evident**. `geode audit verify` checks such records with the format-1
rule, counts them (`hash_v1=<n>`) and prints a `NOTICE` saying so. The first
record a new binary appends to an old log is format 2; a format-1 record
after a format-2 record fails verification (`HASH_VERSION_DOWNGRADE`).

**What a pass attests, and what it cannot.** The hashes are keyless: whoever
can rewrite the log can recompute a changed record's event_hash and every
later record's. What stops that is the signed DIGEST after it: its
event_hash depends on the whole chain before it and its signature needs the
seed. So, with the trusted `--pubkey` values:

- a changed field, a deleted, inserted or reordered record fails, at the
  record itself (event_hash, prev_hash, seq_no) when the attacker did not
  recompute, and at the next signed DIGEST when they did;
- records after the last signed DIGEST can be changed and re-hashed, or
  removed, without detection. A running server keeps up to
  `digest_interval - 1` (99 by default) such records; a cleanly closed or
  rotated log ends with a DIGEST. **Truncating the log back to an earlier
  DIGEST is never detectable from the log alone**: keep an external anchor
  (the last `seq_no` and `event_hash`, e.g. shipped to a SIEM) to detect it;
- without `--pubkey`, only consistency is checked (chain, record hashes,
  `seq_no`): a log rewritten from scratch passes.

### Signing Configuration

- Signing enabled by default
- Keys from environment: `GEODE_AUDIT_SEC`, the Ed25519 seed (64 hex
  characters; the legacy 128-character secret key is accepted), and
  `GEODE_AUDIT_PUB`, the public key of that seed (64 hex characters)
- Set both or neither (an empty value counts as unset). With neither, the
  log uses file-backed keys (below). Only one of them set, a malformed value,
  or a `GEODE_AUDIT_PUB` that is not the seed's public key is an error
  (SONNY-6422): `geode serve` refuses to start before it creates the data
  directory (`[startup] GEODE_AUDIT_PUB / GEODE_AUDIT_SEC unusable
  (AuditKeyPairIncomplete | AuditKeyInvalid | AuditKeyMismatch) ...`, no
  value printed), and the `__geode_security` graph does not open without
  its audit logger. One of the pair alone used to fall back silently to
  file-backed keys.

### File-Backed Keys and Key Epochs (SONNY-6322)

Without `GEODE_AUDIT_PUB`/`GEODE_AUDIT_SEC`, a log `F` (for example
`<data dir>/<graph uuid>/audit.jsonl` of the `__geode_security` graph) keeps
its keys beside it, created exclusive and no-follow, mode 0600:

- `F.key`: the Ed25519 seed that signs DIGEST records. **Backups never hold
  it** (at any depth): whoever reads a backup must not be able to sign
  forged audit entries.
- `F.pub`: the public key of epoch 0; `F.pub.<n>`: the public key of epoch n.

A log that has a public key but no seed (a restored store) starts a **new key
epoch** n+1 the first time it is opened: a new pair, the new public key in
`F.pub.<n+1>`, and a `KEY_EPOCH` record appended to the chain
(`event_type` `system_event`, `resource` `{"type":"audit_key_epoch",
"id":"epoch-<n>:<public key hex>"}`, both covered by `event_hash`, `action`
`KEY_EPOCH`, signed by the NEW key). The old public key files are never
changed, so the restored entries still verify. Old backups that still hold the
seed restore with a warning naming `audit.jsonl.key` (written 0600) and keep
signing in the same epoch.

What a verifier can and cannot attest across an epoch boundary:

- It can attest that every DIGEST before the boundary was signed by the
  previous epoch's key, every DIGEST after it by the new key, that the
  `KEY_EPOCH` record names exactly the trusted new key and is signed by it,
  and that the hash chain and `seq_no` run unbroken through the boundary.
- It cannot attest that the holder of the previous key handed over to the new
  one: the previous seed is not in the backup, so it cannot sign the hand-over.
  That the new epoch continues the same store is attested by the operator who
  restored it. Keep each epoch's public key in a trusted place (not only beside
  the log, where whoever can rewrite the log can rewrite the key file too).

### File Rotation

The server rotates each of its logs `F` when the next record would take it past
`GEODE_AUDIT_ROTATE_BYTES` (default 104857600, 100 MiB; 0: never). It ends the
file with a signed DIGEST, renames it to `F.<ms>` (the time in milliseconds, or
one more than the newest file's when the clock was set back) and goes on in a new `F` (0600). The chain, `seq_no` and the keys continue, and no
record is lost: a crash between the two steps leaves a rotated file without a
new one, and the next start continues from it. When `F` itself is moved away the
server notices with a record written at least a second later, whether a limit is
set or not, and goes on in a new `F`; until then it writes to the moved file.
If there is another file at `F` by then, the server continues the chain in it
only when it is empty, a regular file with one name, owned by the server's user
and of mode 0600. Anything else (a symbolic link, a file with content, another
owner or mode) is neither written nor renamed: the server logs an error once a
minute, with the reason, and goes on in the moved file without rotating it until
the other file is removed.

The server's own rotation needs no logrotate. To use logrotate instead, set
`GEODE_AUDIT_ROTATE_BYTES=0` (not possible together with
`GEODE_AUDIT_MAX_BYTES`) and use for example:

```text
/var/lib/geode/data/*/audit.jsonl {
    su geode geode
    daily
    rotate 3650
    nocreate
    missingok
    notifempty
    compress
    delaycompress
}
```

- `nocreate` lets the server make the file. `create 0600 geode geode`, with the
  server's own user, works too.
- Never `copytruncate`: it loses the records written during the copy.
- `delaycompress` is needed. The server may still write to the file for a
  moment, and a server that starts with an empty `F` continues the chain from
  the newest uncompressed file.
- logrotate deletes what is beyond `rotate`; archive the files before. To
  verify, uncompress them: `geode audit verify` reads `F.<number>`.

`CALL audit.cleanup_log_files()`
deletes the rotated files of the process log (`GEODE_AUDIT_LOG_PATH`), older
than the logger's `retention_days`; nothing deletes those of a graph's log.

SONNY-6340 had removed an earlier rotation that only
`audit.configure_rotation` and `audit.test_rotation_continuity` reached; those
procedures stay refused.

## Verification CLI

Use the unified `geode audit verify` subcommand to validate an audit file:

```bash
# Note: GAP-0159 - Updated to use unified CLI (geode audit verify)
zig build
./zig-out/bin/geode audit verify --file /var/log/geode/audit.jsonl --algo sha256 --pubkey $GEODE_AUDIT_PUB
# A log with key epochs: one --pubkey per epoch, in order
./zig-out/bin/geode audit verify --file <graph dir>/audit.jsonl \
  --pubkey "$(cat trusted/audit.jsonl.pub)" --pubkey "$(cat trusted/audit.jsonl.pub.1)"
```

With `--pubkey`, every DIGEST must verify with its epoch's key and every
`KEY_EPOCH` record must name the next trusted key; **any signature that does
not verify makes the command fail** (it used to report `signatures_failed=N`
and exit 0; an invalid `--pubkey` used to be ignored silently). A log with more
epochs than keys given fails (`UntrustedKeyEpoch`).

### Verification Outputs

One verdict: `OK chain ✅ ...` is printed only when everything verified
(chain, every record's hash, sequence, signatures); a failure prints the
first failing record and its class, then `FAILED ❌ ...`, and exits non-zero
(3 for a broken chain link, 1 for anything else). Until SONNY-3147 a
signature failure printed `OK chain` first. No record contents are printed.

- `OK chain` - records=N digests=D algo=sha256 record_hashes=verified hash_v2=N hash_v1=M (signatures_verified=S, or signatures=not_checked without `--pubkey`)
- `NOTICE` - M records use hash format 1 (see above)
- `TAMPER chain` - at_record=r reason=PREV_HASH_MISMATCH
- `TAMPER record` - at_record=r reason=EVENT_HASH_MISMATCH hash_v=v (a covered field changed, or the stored hash replaced)
- `TAMPER sequence` - at_record=r reason=SEQ_NO_MONOTONICITY
- `TAMPER hash_format` - at_record=r reason=HASH_VERSION_DOWNGRADE
- `SCHEMA_ERROR` - at_record=r field=name or reason (not one JSON object, a duplicate key, not the fixed record tail, an unknown `hash_v`)
- `KEY_EPOCH` - at_record=r epoch=n key=hex... (a key-epoch boundary; see above)
- `UNTRUSTED key_epoch` / `TAMPER key_epoch` - the epoch record names a key not
  given with `--pubkey`, epochs do not increase, or its `event_hash` does not
  match the record
- `SIGNATURE_ERROR` - a signature did not verify (the command fails)

The Merkle root in a DIGEST's `details` is covered by its event_hash and
signature but is not recomputed by the verifier (after a restart it covers
only the records since the logger opened). The server-side
`CALL audit.verify_hash_chain()` is not supported (SONNY-3147): it returned
`valid=true` for any log without comparing anything; verify with
`geode audit verify` and trusted keys.

A rotated file (`audit.jsonl.<ms>`) continues the chain of the file before it.
`geode audit verify --file audit.jsonl` therefore reads the rotated files beside
the log first, in the order of their record numbers, and then the log, as one
chain. When the oldest
ones were archived elsewhere the chain does not start at record 1 and the
command fails; `--allow-missing-start` accepts that and verifies what is there
from its first record on.

### Audit Procedures (`CALL audit.*`)

What the server-side procedures do (SONNY-6340):

- `audit.get_merkle_digests()`: a Merkle root over the lines of the server's
  audit log (the process-global log, `GEODE_AUDIT_LOG_PATH` or
  `<data dir>/audit.jsonl`): SHA-256 of each non-empty line as the leaves,
  pairs hashed level by level, an odd node paired with itself. It is not an
  attestation (the log's signatures are checked only by `geode audit
  verify`). Refused (`0A000`) when the server writes no audit log
  (`GEODE_AUDIT_ENABLED` unset).
- `audit.cleanup_log_files()`: deletes the server audit log's rotated files
  older than its retention. Refused when the server writes no audit log.
- `audit.test_signature_verification()`: an Ed25519 sign/verify self-test
  with a fresh key pair; it does not read the log.
- `audit.test_file_output()`, `audit.test_auth_categories()`,
  `audit.cleanup_test_artifacts()`: write and remove private files in
  `<data dir>/audit-diagnostics/` only, never the server's log.

Every other `audit.*` procedure fails with `0A000` (unsupported). They
reported results they did not produce: `compliant`/`passed`/`valid` with no
check, export, report and forensic-package files under `/tmp` that were never
written, `logged=true` without logging, hard-coded "anomalies", "threat
indicators", SIEM alerts and privilege escalations, constant disk and memory
figures, synthetic events written into the server's real audit log, or a
"configuration" of a logger of their own that the server never used:
`configure`, `log_auth_event`, `log_lifecycle_event`, `get_recent_events`,
`verify_hash_chain`, `comprehensive_integrity_check`,
`test_command_categories`, `test_data_access_categories`,
`configure_rotation`, `configure_retention`, `simulate_windows_eventlog`,
`simulate_syslog_output`, `test_combined_output`, `test_siem_correlation`,
`test_siem_alerts`, `generate_compliance_report`,
`test_powershell_compatibility`, `test_rotation_continuity`,
`detect_anomalies`, `extract_threat_indicators`,
`detect_privilege_escalation`, `performance_test`, `memory_usage_test`,
`concurrent_access_test`, `test_disk_space_handling`,
`test_corruption_handling`, `test_invalid_config`, `export_for_verification`,
`prepare_forensic_package`, `compliance_verification`.

## Operational Notes

- Files are opened 0600, append-only
- On startup, tail scan resumes last_seq/last_hash and tolerates one trailing partial line (WARN)

## Command audit (`geode --audit*`, `GEODE_AUDIT_*`)

The file given to `--audit-file` is appended to: a command adds its records
after those of earlier commands, and commands running together do not write
over each other. A symbolic link is refused, `/dev/stdout` included. A new
file is created 0600. The records are plain JSON lines
with no hash chain, so the file is not tamper-evident; the server's audit
chain above is.

Every `geode` command (including `geode serve`) can log its own start and
dispatch events, separately from the server's audit chain above. A command
that succeeds and returns to the dispatcher also logs
`{"category":"command","action":"<command>","outcome":"success"}`
(SONNY-6559); a command that fails exits with its code without that record.
`--audit-file` and `--audit-syslog` given without a value are refused
(exit 2, SONNY-6560). The sinks
come from the global flags `--audit`, `--audit-file <path>`,
`--audit-syslog <host>[:<port>]` and `--audit-eventlog [<source>]`, or from
the environment:

| Variable | Meaning |
| -------- | ------- |
| `GEODE_AUDIT_ENABLED` | turns command audit on. Every `GEODE_AUDIT_*_ENABLED` switch takes `1`/`0`, `true`/`false` or `yes`/`no` in any case; any other value is refused (SONNY-6511) |
| `GEODE_AUDIT_FILE_ENABLED`, `GEODE_AUDIT_FILE_PATH` | append JSON lines to the file (default `/var/log/geode/cli-audit.log`) |
| `GEODE_AUDIT_SYSLOG_ENABLED`, `GEODE_AUDIT_SYSLOG_HOST`, `GEODE_AUDIT_SYSLOG_PORT` | send RFC 5424 datagrams over UDP; the host is an IPv4 address, a bracketed IPv6 address (`[::1]`) or `localhost`, optionally with `:<port>`; the port defaults to 514 |
| `GEODE_AUDIT_WINDOWS_EVENTLOG_ENABLED`, `..._SOURCE`, `..._LOG` | Windows Event Log (Windows only) |

Command audit **fails closed** (SONNY-6494): a `GEODE_AUDIT_SYSLOG_PORT`
that is not a port, a `GEODE_AUDIT_SYSLOG_HOST` the sender cannot send to (a
host name, a bare IPv6 address), or a sink that cannot be opened (an audit
file whose directory or file cannot be created) makes the command exit
non-zero with a message naming the setting, before it does anything. A
`geode serve` asked to audit does not start, as it does when the server's
own audit file cannot be opened. These used to print a warning (or nothing:
a bad port became 514 and a host name dropped every message) and run
unaudited. The `--audit-syslog` flag is validated the same way (SONNY-6487).
