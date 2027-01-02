# Field-Level Encryption (FLE) for Geode

<!-- CANARY: FLE_DOCUMENTATION - Field-Level Encryption Design & Implementation -->
<!-- CANARY: REQ=REQ-FLE-DOC-001; FEATURE="FieldLevelEncryption"; ASPECT=DOCUMENTATION; STATUS=TESTED; TEST=geodetestlab/specs/fle_comprehensive_security.yml; OWNER=security; UPDATED=2025-10-15 -->

## Overview

Geode implements **native, application-level field-level encryption** that provides:

- **Transparent encryption/decryption** for authorized users
- **RBAC/ABAC-gated access** to plaintext values
- **Equality search** on encrypted fields via blind indexes: designed, **not
  available** (see "Searchable fields today" below); `MERGE` on an encrypted
  field is refused (SONNY-6362)
- **Every property type**: numbers, booleans, lists, temporals and vectors as
  well as strings (see "What is encrypted, and under which label")
- **Key rotation: not available.** No key (master, TRK, SK or FEK) can be
  rotated in this release, online or offline; `geode fle rotate-key` refuses
  (see "Key Rotation")
- **Hierarchical key management** (TRK → SK → FEK/BIK)
- **AEAD encryption** using Zig `std.crypto` (AES-256-GCM, ChaCha20-Poly1305)

This feature is implemented with regression testing and follows NIST cryptographic standards. (The 97.4% geodetestlab figure previously cited here is a dated historical snapshot — see [KNOWN_TEST_ISSUES.md](KNOWN_TEST_ISSUES.md) for the current canonical baseline.)

---

## Architecture

### 1. Key Hierarchy

```
Master Key (GEODE_MASTER_KEY)
 └─ TRK (Tenant Root Key) [KEK]
     └─ SK (Schema Key) [KEK], per (tenant, schema)
         ├─ FEK (Field Encryption Key) [DEK], per (tenant, schema, field, version)
         └─ BIK (Blind Index Key) [HMAC key], per searchable field
```

**Master key:** the first 32 bytes of `GEODE_MASTER_KEY`, used as raw bytes
(the value is not hex-decoded: a 64-character hex string contributes its
first 32 characters). It must be at least 32 bytes long (SONNY-6422): a
shorter value used to be hashed with SHA-256 into a key, so any short string
worked as the master key. Now `geode serve` refuses to start with
`[startup] GEODE_MASTER_KEY is set but unusable: it is N bytes and must be at
least 32 bytes` (the value is never printed) and the key loader returns
`MasterKeyTooShort`. An empty value counts as unset (`MasterKeyRequired`).
No KMS supplies the master key in this release.

#### Master key format

`GEODE_MASTER_KEY_FORMAT` says how `GEODE_MASTER_KEY` is read (SONNY-6430):

| `GEODE_MASTER_KEY_FORMAT` | `GEODE_MASTER_KEY` must be | Master key |
| --- | --- | --- |
| unset (or empty) | at least 32 bytes | its first 32 bytes, as raw bytes (the legacy reading) |
| `raw` | exactly 32 bytes | those bytes |
| `hex` | exactly 64 hex characters (either case) | the 32 bytes they encode |
| `base64` | standard, padded base64 of exactly 32 bytes (44 characters) | the 32 bytes it encodes |

For a new deployment use a full 256-bit key:

```bash
export GEODE_MASTER_KEY_FORMAT=hex
export GEODE_MASTER_KEY=$(openssl rand -hex 32)
```

Anything else refuses startup before the data directory is opened, naming
the variables and never printing the value: an unknown format, a value that
does not match its format (a 63- or 66-character hex value is never
truncated), or `GEODE_MASTER_KEY_FORMAT` without `GEODE_MASTER_KEY`.

**Existing deployments keep their key.** Before SONNY-6430 the value was
always read the legacy way, so a 64-character hex value (`openssl rand -hex
32`) gave a key of its first 32 characters, 128 bits of entropy, and the
rest was ignored. Reading that same value as hex would give a different key
and make every field encrypted under the old one unreadable, so the format
is never inferred from the value: with `GEODE_MASTER_KEY_FORMAT` unset the
key is exactly what it was. A value longer than 32 bytes now starts with a
warning (`[startup] WARNING: GEODE_MASTER_KEY is N bytes and
GEODE_MASTER_KEY_FORMAT is not set, so only its first 32 bytes are the FLE
master key ...`). To keep the same key and drop the warning, set
`GEODE_MASTER_KEY` to its first 32 characters and
`GEODE_MASTER_KEY_FORMAT=raw`. Moving encrypted data to a full-entropy key
(`hex` or `base64` of a new value) needs the fields re-encrypted; there is
no master-key rotation command in this release.

#### Master key check value

A data directory records which master key its encrypted fields use
(SONNY-6435). On the first `geode serve` start with a `GEODE_MASTER_KEY`, the
server writes `fle_master_key.kcv` beside the FLE catalog in the data
directory: one line holding the key's check value, an HMAC-SHA256 of a fixed
label under a key HKDF-derived from the master key. It identifies the key
and does not reveal it. Like the catalog, it is written mode 0600, never
through a symbolic link, and encrypted under `GEODE_TDE_KEY` when that is
set.

Every later start with a key compares it with the recorded value:

- the same key (in the same `GEODE_MASTER_KEY_FORMAT`) starts;
- another key, or the same characters read in another format, refuses to
  start (`[startup] GEODE_MASTER_KEY is not the key this data directory's
  encrypted fields were written with ...`), naming the file and never the
  key. Without the check that server started, could not read the old
  fields, and wrote new ones under the new key;
- a check file that cannot be read or is not a check file refuses to start;
- a data directory with no recorded value (created without a key, or by a
  server from before this check) records one and is checked from then on.

Without `GEODE_MASTER_KEY` nothing is read or written: a deployment that
does not use FLE is never blocked. If no field was ever encrypted and you
mean to change the key, remove `fle_master_key.kcv` and start with the new
key; otherwise re-encrypt the fields first. Back the file up with the data
directory.

The same check runs wherever a master key is used, not only at server start
(SONNY-6442): `geode fle migrate-encrypt` checks it before anything else
(`[geode fle] ... refusing to run`), and the in-process FLE key manager
checks it on first use (`[fle] ... refusing to use it`), against the data
directory the FLE catalog lives in (`--data-dir`, else `GEODE_DATA_DIR`).
Each records a value where none is. With no data directory the catalog is in
memory and nothing is checked. All three call one helper,
`src/keys/master_key_check.zig` `verifyOrRecord`.

**Derivation:** HKDF-SHA256 with context strings:

- TRK: `"geode/trk/{tenant_id}"`
- SK: `"geode/sk/{schema}"`
- FEK: `"geode/fek/{field}"`
- BIK: `"geode/bi/{field}"`

### 2. AEAD Encryption

**Algorithms:**

- **AES-256-GCM**: Default on AES-NI/ARM-CE hardware (NIST SP 800-38D)
- **ChaCha20-Poly1305**: Fallback for non-AES platforms; constant-time

**Additional Authenticated Data (AAD):**

```
tenant_id␟schema␟field␟record_id␟key_version
```

(␟ = 0x1F separator)

This cryptographically binds ciphertext to its context, preventing cross-record/field attacks.

### 3. Envelope Format (V1)

Binary serialization (little-endian):

```
[alg_id:u8][key_version:u16][nonce:12][tag:16][ciphertext_len:u32][ciphertext]
```

- `alg_id`: 1 = AES-256-GCM, 2 = ChaCha20-Poly1305
- `key_version`: For rotation tracking
- `nonce`: 96-bit unique per (key, record, write)
- `tag`: 128-bit authentication tag
- `ciphertext`: Encrypted field value

### 4. Blind Index for Equality Search

For fields marked `@searchable`, Geode maintains:

```
BI = HMAC-SHA256(BIK, normalize(plaintext))
```

**Normalization:** ASCII lowercase + trim whitespace

**Storage:** Index maps `BI → [record_ids]`

**Query Rewrite (not implemented):** `WHERE p.email = "alice@example.com"`
was meant to become a BI token lookup.

**Leakage:** Reveals equality patterns (same plaintext → same BI) and frequency. Document this risk.

#### Searchable fields today (SONNY-6342)

- A field cannot be made searchable through the supported surface:
  `CALL geode.fle.configureField` reads only `algorithm` and `visibility`
  from its config map, so every field it configures reports
  `searchable = false` in `getFieldConfig` / `listEncryptedFields`
  (SONNY-6335 item 5). A `searchable` key other than `false` is refused
  with `error.SearchableFieldsUnsupported` (SONNY-6348; it used to be
  dropped silently). The `@searchable` annotation belongs to the FLE DDL,
  which is not available.
- Query planning does not use blind indexes: no `WHERE` predicate on an
  encrypted field is rewritten to a blind-index lookup. The predicate rewrite
  that was meant to do it (`planner/rewrite.zig` `performFLERewrite`, with
  `fle_integration.computeBlindIndex`) had no caller and did not compile; it
  was removed. `fle_integration.lookupEncryptedField` /
  `matchesEncryptedField`, which no query path called, were removed too
  (SONNY-6348).
- So equality search through blind indexes is not available.

---

## GQL Schema Extensions (Geode-Only)

> **Note:** These annotations are **non-standard** ISO GQL extensions, clearly marked as Geode-specific.

### DDL Annotations

Not supported: Geode has no `CREATE NODE TYPE` statement (a syntax error), and
`CREATE GRAPH TYPE` with a field annotation is refused with 0A000
(`FieldAnnotationNotSupported`). Until the 2026-12-22 audit it answered OK and
encrypted nothing: check with `CALL geode.fle.listEncryptedFields('<label>')` that a field you
declared that way is configured. Declare an encrypted field with
`CALL geode.fle.configureField` (below). The block sketches the intended
schema form.

```text
CREATE NODE TYPE Person (
  id UUID PRIMARY KEY,
  name STRING,
  ssn STRING
    @encrypted(alg:"AES-256-GCM", key_scope:"field")
    @classify(tags:["PII","Restricted"])
    @visible(to_roles:["pii_reader"]),
  email STRING
    @encrypted(alg:"CHACHA20-POLY1305")
    @searchable(index:"blind-hmac-sha256")
);
```

**Annotations:**

- `@encrypted(alg, key_scope)`: Enable encryption
  - `alg`: "AES-256-GCM" or "CHACHA20-POLY1305"
  - `key_scope`: "field" (per-field FEK) or "schema" (shared SK)

- `@searchable(index)`: Enable equality search via blind index
  - `index`: "blind-hmac-sha256" (only supported option)

- `@visible(to_roles)`: RBAC gate for plaintext access
  - `to_roles`: List of roles permitted to see plaintext

- `@classify(tags)`: Sensitivity tags for audit/compliance
  - `tags`: e.g., ["PII", "PHI", "Restricted"]

### Query Helpers

Not supported: there is no `PLAINTEXT()` or `CIPHERTEXT()` function.

```text
-- Force plaintext projection (requires privilege)
RETURN PLAINTEXT(p.ssn)

-- Force ciphertext projection (always allowed)
RETURN CIPHERTEXT(p.ssn)
```

### Admin Commands

```bash
# Key rotation: not supported (`geode fle rotate-key` exits non-zero)

# Access control
geode policy grant plaintext S.F --role R
geode policy revoke plaintext S.F --role R

# Migration of values stored before the field was encrypted (SONNY-6688):
# runs in the server (Admin only, audited)
geode fle migrate-encrypt <tenant> <schema> <field> [batch_size] --server host:port [query options]
# or, in a session:  CALL geode.fle.migrateEncrypt('<schema>', '<field>' [, batch_size [, tenant [, graph]]])
# The graph must be the one the request runs on: USE GRAPH <graph> first (the command: --graph <graph>).
```

---

## Managing FLE Schema via `CALL geode.fle.*` (Supported, Stable Surface — GAP-0845)

<!-- CANARY: REQ=REQ-GAP-0845-FLE-CALL-DOC-001; FEATURE="FLECallProcedureSurface"; ASPECT=DOCUMENTATION; STATUS=TESTED; TEST=geode-test-harness/geodetestlab-cli/specs/fle_decrypt_denied_placeholder.yml; OWNER=security; UPDATED=2026-06-08 -->

> **The `CALL geode.fle.*` procedures are the supported, stable path for FLE
> schema management.** First-class GQL FLE DDL (declaring `@encrypted` /
> `@visible` / `@searchable` directly in `CREATE` / `ALTER` statements) is a
> **future enhancement** and is **not** currently available — see
> [`docs/GQL_AUTH_DDL.md`](GQL_AUTH_DDL.md) ("FLE DDL … not part of this
> surface"). Until that lands, configure encrypted fields **only** through the
> `CALL` procedures documented here. Downstream consumers (e.g. CaaST) should
> depend on this surface, not on annotation DDL.

These procedures use ISO/IEC 39075:2024 `CALL`-procedure form (the same shape as
`CALL geode.fts.search` / `CALL geode.ts.*`); they ride the generic GQL rows
wire protocol, so there is no client or proto change. Procedure names are
case-insensitive (normalized to lowercase per RQ-0022).
Implementation: [`src/execution/storage_dispatch.zig`](../src/execution/storage_dispatch.zig)
(`fle_table`); access policy: [`src/execution/procedure_access.zig`](../src/execution/procedure_access.zig).

### Administrative surface (GAP-0853)

**The `CALL geode.fle.*` procedures ARE the supported administrative surface for
FLE policy/catalog configuration. There is no GQL FLE DDL, and none is planned.**

Rationale: standard GQL (ISO/IEC 39075:2024) defines no FLE DDL, so any DDL form
would be a non-standard Geode extension to the grammar. Keeping FLE
administration on `CALL` procedures keeps the surface **versionable and additive**
(new keys/procedures can ship without grammar changes), routes every call —
read AND write — through the single GPS procedure gate (see authz below), and
matches the established admin surface for other subsystems
(`CALL geode.tenant.*`, `CALL geode.fts.*`, `CALL geode.ts.*`).

#### Authorization (who may call)

The mutating procedures are security administration (SONNY-6334): they
decide who reads which encrypted field in plaintext. They are **Admin
only**, checked in `procedure_registry.executeCallProcedure` before the GPS
procedure gate (`fle_admin.requireAdmin`, the same rule as the auth DDL):
any other role is refused with 42501 and an `access_denied` audit event,
and nothing changes in memory or on disk. With authentication off
(embedded use) every caller is an implicit admin; `--insecure-allow-all`
bypasses the check, as it bypasses all authorization. The read-only
procedures pass the GPS procedure gate (`.read`) and name no roles:
whether a field is encrypted is visible to any authenticated reader; who
may read it in plaintext is not exposed by any procedure.

| Procedure | Who may call |
|-----------|--------------|
| `geode.fle.configureField` | Admin. |
| `geode.fle.grantPlaintext` | Admin. |
| `geode.fle.revokePlaintext` | Admin (SONNY-6327). |
| `geode.fle.grantRole` | Admin (SONNY-6341). |
| `geode.fle.revokeRole` | Admin (SONNY-6341). |
| `geode.fle.getFieldConfig` | Any role/policy with `read` on the procedure. |
| `geode.fle.listEncryptedFields` | Any role/policy with `read` on the procedure. |

The key-affecting `tde.*` procedures (`initialize_key_hierarchy`,
`rotate_keys`, `configure_*`, `zeroize_keys`, `cleanup_key_hierarchy`,
`backup_encrypted`, `encrypt_backup`, `create_encrypted_backup`,
`restore_with_keys`, `restore_with_historical_keys`) are Admin only too.

Every `configureField`, `grantPlaintext`, `revokePlaintext`, `grantRole`
and `revokeRole` is an audit event (`configuration_change`; result `success` or `failure`, a failed
save included, with the error name): the caller, the procedure, the field
as `type.field`, and the role (grant, revoke) or the visibility roles
(configure); for `grantRole` / `revokeRole`, `user=<u> role=<r>`. No key
material is involved.

The offline `geode fle grant-plaintext` / `revoke-plaintext` commands work
on the data directory with the server stopped; whoever can run them owns
the files.

`configureField` declares **which** fields are encrypted; it does **not** grant
decryption. Reading decrypted plaintext is a separate, per-field authorization
(the `visibility` roles set on the field plus GPS `decrypt_field`, which only
an Admin has today: see [Read semantics](#read-semantics-sonny-6327)).

#### The internal security graph is never FLE-encrypted (GAP-0854)

FLE **never** applies to the internal `__geode_security` graph — the HMAC-chained
store that holds users, roles, policies, and grants. That graph is excluded from
FLE encrypt **and** decrypt at every node site
([`src/graph_store.zig`](../src/graph_store.zig) `isSecurityGraphName`), because
FLE-encrypting an admin record would corrupt the plaintext-computed audit HMAC
chain and trip `AuthChainTampered` on restart. So a `configureField('User', …)`
call cannot accidentally encrypt the security graph's own `User` records; it
configures FLE only for application-graph data. The security graph remains
protected at rest by TDE. See the GAP-0854 closure in
[`docs/GAP_ANALYSIS.md`](GAP_ANALYSIS.md) and regression
`tests/test_gap0854_fle_chain.zig`.

### Procedure reference

#### `CALL geode.fle.configureField(type_name, field_name [, config])`

Configures (creates or updates) a field as FLE-encrypted in the FLE catalog.
This is the write/declare path — the equivalent of an `@encrypted` annotation.

| Argument | Type | Required | Notes |
|----------|------|----------|-------|
| `type_name` | STRING | yes | Node/edge label the field belongs to (e.g. `'Person'`). |
| `field_name` | STRING | yes | Property name to encrypt (e.g. `'ssn'`). |
| `config` | MAP | no | `{ algorithm: <str>, visibility: [<role>, ...] }`. |

`config` keys actually read by the server:

- `algorithm` — `'AES-256-GCM'` (default) or `'CHACHA20-POLY1305'`. Unknown
  values fall back to `AES-256-GCM`.
- `visibility` — list of role names permitted to decrypt the field (e.g.
  `['admin']`). Other keys shown in older examples (`keyVersion`, etc.) are
  accepted/ignored for forward-compatibility.

Returns one row: `status` (STRING, `"configured"`).

```gql
CALL geode.fle.configureField('Person', 'ssn',
  { algorithm: 'AES-256-GCM', visibility: ['pii_reader'] })
RETURN 'configured' AS status;
```

#### `CALL geode.fle.revokePlaintext(type_name, field_name, role)`

The online equivalent of `geode fle revoke-plaintext` (SONNY-6327), the
mirror of `CALL geode.fle.grantPlaintext(type_name, field_name, role)`:
removes `role` from the field's visibility roles. Every read that starts
after the call returns sees the revoke (the catalog is the only decision
source; there is no decision cache). Revoking a role that has no access is a
no-op; an unknown type or field is an error. Refused in cluster mode. If the
catalog cannot be saved the revoke stays in effect in the running server
and the call fails with 58030 (`FleRevokeNotPersisted`): retry it, or the
role regains access at the next start.

Returns one row: `status` (STRING, `"revoked"`).

#### `CALL geode.fle.grantRole(user, role)` / `CALL geode.fle.revokeRole(user, role)`

SONNY-6341. An **FLE role** is a name in a field's `visibility` list (for
example `'pii'` or `'admin'`); it is not an auth role (`Admin`,
`ReadWrite`, `ReadOnly`) and not a custom role. A session names the FLE role
it wants in its HELLO (`role`; the CLI's `geode query --role <r>`). With authentication on, the session acts under
that role only if its authenticated user **holds** it: `grantRole` gives
`user` the role, `revokeRole` takes it away. Both are Admin only and audited,
refused in cluster mode, and stored as `FleRoleGrant` records in the
HMAC-chained `__geode_security` graph (loaded at startup; a dropped user's
grants go with it). A grant that cannot be saved is not applied (58030); a
revoke is in force at once and, if it cannot be saved, reports 58030 (retry
it). `user` must exist (42002); `role` is non-empty, letters, digits, `_`
and `-` only (22023). Returns one row: `status` (`granted`, `revoked` or
`not granted`).

A HELLO naming a role the user does not hold is not refused (clients that
always send a role keep connecting): the session has **no** FLE role, so
encrypted fields read as for a role not in their list, and the HELLO is an
`access_denied` audit event naming the user and the requested role. Grants
and revokes count from the next request of every live session. The Admin
builtin holds no FLE role implicitly; an Admin grants one to itself, which
leaves an audit record. With authentication off (embedded use) the named
role is used as before; `--insecure-allow-all` bypasses the check as it
bypasses all authorization.

**Upgrade (BREAKING):** after upgrading no user holds any FLE role, so
readers that saw plaintext read `[REDACTED]` until an Admin runs
`CALL geode.fle.grantRole('<user>', '<fle role>')` for each of them.

#### Read semantics (SONNY-6327)

Nodes and edges are read by the same policy, on every read surface
(`n.p` / `r.p` in RETURN, WHERE, ORDER BY and aggregates, `properties()`,
map projection, `RETURN n` / `RETURN r` / paths over QUIC and gRPC, JSON):

- a field that is not encrypted: the stored value;
- the request's FLE role is in the field's visibility roles AND GPS
  allows `decrypt_field` for the authenticated principal on the session's
  graph (SONNY-6334; see the limitation below): the decrypted value; a value
  that does not decrypt is refused (58030,
  `FleDecryptionFailed`), never shown as stored;
- any other principal (role not listed, or GPS refuses): `[REDACTED]`; an
  `n.p` / `r.p` read of a searchable
  (blind-indexed) field is refused (42501, `SearchNotPermitted`). A
  predicate on the plaintext therefore never matches for that principal;
- the FLE catalog cannot be loaded: refused (58030).

**Limitation: only Admins can read a protected value.** GPS allows
`decrypt_field` to the Admin builtin role, or by a policy with that action, and
no statement creates such a policy: `CREATE POLICY ... FOR` takes READ, WRITE,
MATCH, CREATE, UPDATE, DELETE and SCHEMA (`DECRYPT_FIELD` is a syntax error),
and neither `GRANT` nor a procedure gives the privilege. A user who is not an
Admin therefore reads `[REDACTED]` even when it holds a role on the field's
`visibility` list; the role lets it remove values (below), not read them, nor
remove the label. An Admin needs the role as well.

The FLE role is the one the session's HELLO named (`role`), when its user
holds it (`grantRole` above, SONNY-6341); GPS must also allow
`decrypt_field`. QUIC and gRPC install the same request context
(`ServerState.installRequestThreadState`: tenant, FLE role, GPS gate) for
every request that runs or encodes a statement, and clear it afterwards.
In-process callers with no principal and no request context (embedders,
background work) are decided by the role list alone.

An inline property map on an encrypted field (`MATCH (n:L {ssn: '...'})`,
`-[:R {p: '...'}]->`) matches exactly as the `WHERE` equality does (SONNY-6335
item 3): a role that may read the plaintext matches the plaintext, any other
role compares `"[REDACTED]"` (no match, nothing revealed), and bytes that do
not decrypt are the statement's error (58030), never a silent non-match. It
compared the stored envelope and matched for no one. The engine-direct reads
(the planned read and the streaming node scan, which compare stored bytes)
decline such a pattern to the executor. A `WHERE` over a value that does not
decrypt, counted or not (`RETURN count(r)`), fails with 58030 rather than
counting the row out (item 4). While any FLE field is configured the QUIC
write fast paths and the aggregate pushdowns decline to the executor.

`MERGE` whose pattern names a property that is FLE-encrypted in any type
(`MERGE (n:L {ssn: '...'})`, `MERGE (n {ssn: '...'})`, a relationship
property) is refused (0A000, SONNY-6362) before anything is written: the
stored value is randomized ciphertext, so the pattern value never matched
it and MERGE created a duplicate every time. Any type, because a value is
encrypted under a label of its node that the pattern may not name.
MERGE on an unencrypted key and set the encrypted field with `ON CREATE
SET` / `SET`. Matching on an encrypted value needs deterministic or
blind-index encryption (SONNY-6350). The internal `__geode_security` graph
is never encrypted and is exempt.

#### What is encrypted, and under which label

<!-- CANARY: REQ=REQ-AUDIT-GS1-GS2-FLE-DOC; FEATURE="FieldLevelEncryption"; ASPECT=DOCUMENTATION; STATUS=TESTED; TEST=tests/test_audit_fle_types_labels.zig; OWNER=security; UPDATED=2026-12-22 -->

A value written to a configured field is encrypted before it is stored or
logged (`src/fle_values.zig`), whatever its type. Until this change only
strings were: numbers, booleans, lists, temporals and vectors of a configured
field were stored in plaintext and returned to every role. NULL is not stored,
so there is nothing to encrypt. A value that is not a string is stored as an
envelope around its encoded form and comes back with its own type for a
permitted role; every other role reads the string `"[REDACTED]"`. A value that
would not come back unchanged is refused with `FleValueNotEncodable` rather
than stored; no type a GQL literal or constructor produces is. A protected
value holds at most 64 KiB (65536 bytes: a string's own, another type's stored
form); a larger one is refused with 22001 and nothing is written.

A node may carry several labels, in any order:

- The field is protected when **any** of the node's labels configures it (it
  was only when the first one did).
- **A value stays governed by the label it was encrypted under** (its key and
  its visibility roles) for as long as the node has that label and the label
  configures the field, also when the value is rewritten. Adding a label never
  moves a value to the added label's readers.
- The **first** value of a property is governed by the **bytewise-smallest** of
  the node's labels that configure the field. The order the labels were
  written in does not matter.
- A value already there **in plaintext** when a label arrives is encrypted
  under a configured label the node already had, and only without one under
  the arriving label.
- **Removing the governing label** (`REMOVE n:Person`) neither exposes the
  stored value nor makes it unreadable to the roles that could read it: it
  stays encrypted under that label. The next value written is a first value
  again, governed by the labels the node has then; when none of them
  configures the field, that value is **not protected** and is stored as
  written; the server logs a warning, once per property name.
- **Who may remove.** Removing a node's protected value needs an FLE role from
  the `visibility` list of its field, and nothing else: it reveals nothing, so
  an account that is not an Admin can do it although it reads `[REDACTED]`,
  and an Admin without the role cannot. **Removing a label that encrypts a
  field ends the protection**: the next value may be stored as written, for
  everybody, or go to another label's readers. It therefore needs what reading
  needs, a role from the list of **every** field the label encrypts and GPS
  `decrypt_field`: today an Admin acting under such a role, whether or not the
  node has a value. The session acts under a role when its HELLO names it and
  its user holds it (`grantRole`). Otherwise the statement answers 42501
  (`FleRemovalNotPermitted`) and writes nothing. This holds for every form:
  `REMOVE n.ssn`, `REMOVE n:Person`, `SET n.ssn = null`, `SET n = {...}` that
  leaves the property out, `MERGE ... ON MATCH SET`, and in cluster mode. It
  also covers a value still in plaintext that a label of the node protects. No
  role is needed to overwrite the value (it stays governed as it was), to
  remove another property or a label that encrypts nothing, or to delete the
  node. A relationship has one type for life, so removing its properties is not
  restricted.
  - **An empty `visibility` list** lets nobody remove (or read) the value or
    the label, Admins included. The way out is a **new role made for this
    purpose**, not one in use: every Admin who acts under a role on the list
    reads the locked values from then on. As an Admin:
    1. `CALL geode.fle.grantPlaintext('<label>', '<property>', '<new role>')`,
       for each field the label encrypts if the label is to go;
    2. `CALL geode.fle.grantRole('<user>', '<new role>')`: for a value, an
       account that is not an Admin will do, and it does not get to read the
       value; for a label it must be an Admin, who can read the values while
       the role lasts;
    3. connect as that user with that role in the HELLO and remove the value or
       the label;
    4. `CALL geode.fle.revokePlaintext('<label>', '<property>', '<new role>')`
       and `CALL geode.fle.revokeRole('<user>', '<new role>')`.

    The same serves a label whose fields have no role in common. In cluster mode
    these calls are refused: run them on each member started without the
    cluster.
  - **Adding a label is not restricted: any writer can.** Two consequences:
    - Whoever adds a label that encrypts the field before the first value is
      written may hand that value to the added label's readers (the
      bytewise-smallest label governs a first value). Set the label and the
      value in one statement, `CREATE (:Person {ssn: ...})` or
      `SET n:Person, n.ssn = ...`, so that no other writer comes in between, and
      check a node's labels before you write a first value to one that others
      may change.
    - A writer can add such a label to a node with public values. They are
      encrypted at once, and everybody without the role, their owner included,
      reads `[REDACTED]`. The owner can overwrite the value, but it stays
      encrypted; to make it public again the label must go first, which needs
      an Admin acting under a role of the label, and then the value must be
      written again (removing the label does not decrypt it).
- Adding a label (`SET n:Person`) encrypts the plaintext values the node
  already holds in fields that label configures, before the label is there.
  The old bytes are left in the store's free space and in the WAL until the
  next full checkpoint (a clean shutdown, or an explicit one), which
  overwrites them. After a crash in between, run `CALL geode.storage.scrub()`.

Consequences:

- A plaintext value written before its field was configured is not returned to
  a role without access: it reads `"[REDACTED]"` until `migrateEncrypt`
  encrypts it, whatever its type.
- `knn` skips a protected vector. On another, unprotected label of the node, a
  full-text or advanced (vector) index leaves the value out and an equality
  index holds the envelope. A UNIQUE / NODE KEY constraint there refuses the
  write, the label or the constraint itself (`IndexOnEncryptedField`, 0A000):
  ciphertext cannot be compared.
- Row-level policies that compare the property see the stored envelope.
- In cluster mode a value written to a node that has the protected label never
  enters the Raft log in plaintext. `MATCH ... SET` (and `MERGE ... ON MATCH
  SET`) is encrypted by the leader before it proposes, on labels as new as its
  log: a statement that writes a protected field or label first waits (up to
  5 s, without holding a lock of the graph) until the leader's store has applied
  the log, and is refused when its node changed its labels or protected values in between
  (`ClusterFleStateNotCurrent`, 40001: retry). A label change encrypts the
  values it protects in the same entry, or is refused before it is proposed. A
  `CREATE`, or a `MERGE` that creates, setting a protected field is refused
  (`EncryptedFieldNotReplicable`, 0A000): the record has no id to encrypt for
  before the entry commits.
- **A value written before its label arrived was not protected then**: the
  entry that wrote it holds it in plaintext and stays in the Raft log
  (`raft/entries.wal`) until the log is compacted past it by a snapshot
  (`GEODE_RAFT_SNAPSHOT_ENTRIES` / `GEODE_RAFT_SNAPSHOT_BYTES`). Entries an
  older build logged do too. Set the label first, or `GEODE_TDE_KEY`, which
  encrypts the log.
- **Upgrading is one-way.** A build from before this change
  - fails with 58030 on writing a value that is not a string and on every
    query that returns one this build encrypted;
  - returns the raw envelope bytes of a value governed by a label that is not
    the node's first;
  - encrypts both a second time in its `migrateEncrypt` and reports
    `complete = true`.

  Take a backup before upgrading; going back means restoring it. In a cluster,
  upgrade every node before writing a protected value. Never run an older
  build's `migrateEncrypt` on a store this build has written. If it was run,
  run this build's `migrateEncrypt` for the field: it unwraps such values and
  counts them as `repaired`. A single value can be repaired by a role that may
  read it: `MATCH (n:Person) WHERE ... SET n.ssn = n.ssn` (once per extra
  layer), which reads one layer off and writes the value back.

#### Encryption identity (SONNY-6335, SONNY-6347)

Every encrypted property is encrypted, and decrypted, under one identity
(`fle_integration.recordIdentity`): the record's stored tenant, the node's
governing label (above) or the edge's type, the field, and the record id
`<id>` (node) or `edge_<id>` (edge), with `;typed` appended for a value that
is not a string. The executor's FLE hook and the graph-store
write primitives (which encrypt a plaintext value that reaches them without
the hook: raft apply, internal callers) both use it. Because the tenant is
the record's, a parent tenant that the tenant hierarchy lets read a child
tenant's row (GAP-0846) decrypts it like the child does (SONNY-6347), and so
does a session without a tenant, which sees every tenant's records. The role
rules are the same for each of them.

A graph-store write primitive keeps a value as it is only when it
authenticates as this record's envelope for the field (AEAD under the field
key and one of the identities below), which is how the executor's
already-encrypted value, an undo, or a replay of stored bytes are not
encrypted twice. Any other value, including a plaintext that merely has the
shape of an envelope, is encrypted (SONNY-6347; the primitives used a shape
test, so a crafted string of that shape was stored in the clear).

Readers try, in order: the current identity; the writer's request tenant in
place of the record's (values written before SONNY-6347, when the identity
used the request tenant: such a value written by a parent tenant into a
child's row still decrypts only for the parent); and the identity the
graph-store primitives wrote before SONNY-6335 (tenant and schema `default`,
record id `node_<id>` / `edge_<id>`).

#### No index over an encrypted field (SONNY-6335)

An index holds the values it indexes in its own files. Over an encrypted
field it would hold ciphertext (a fulltext search, an equality or range seek
and a UNIQUE check would never match: the envelope has a fresh random nonce
per write) or, maintained from a decrypted value, the plaintext. So:

- `CREATE INDEX` of any type (btree, hash, fulltext, vector, ...) over an
  encrypted field, and `CREATE CONSTRAINT ... IS UNIQUE` / `NODE KEY` over
  one, are refused (0A000). `NOT NULL` / `EXISTS` constraints are allowed.
- `CALL geode.fle.configureField` on a field that has an index or a UNIQUE /
  NODE KEY constraint over it, in any graph, is refused (0A000): drop it
  first.
- The two checks do not race (SONNY-6347): an index or constraint DDL
  reserves its fields from its check until its catalog row is recorded, and
  `configureField` checks the rows and those reservations and encrypts the
  field under the same lock, so one of the two is refused.
- An index made over a field before the field was encrypted (an existing
  deployment) is named in a `SECURITY` error line when the catalog is opened
  (server start), and is not used: an equality seek, a posting count and an
  ordered scan over an encrypted field fall back to a scan or a sort
  (SONNY-6347; a seek over such an index returned no rows). A fulltext one
  refuses `geode.fts.search` / `phrase` / `proximity` (0A000) instead of
  matching nothing. Its files may hold values written before the field was
  encrypted: drop it (`DROP INDEX`).

Searchable (blind-index) fields exist only in the FLE catalog (a field a
catalog file marks `searchable`): no `CALL` procedure can declare one
(`configureField` refuses a `searchable` key), a write adds its blind-index
entry, and nothing reads the blind index, so there is no equality search on
an encrypted field (see "Searchable fields today" above; SONNY-6335 item 5).

#### `CALL geode.fle.getFieldConfig(type_name, field_name)`

Reads the FLE configuration of a single field.

Returns one row: `encrypted` (BOOL), `algorithm` (STRING, `"none"` when not
encrypted), `searchable` (BOOL).

```gql
CALL geode.fle.getFieldConfig('Person', 'ssn');
-- encrypted | algorithm   | searchable
-- true      | aes256_gcm  | false
```

#### `CALL geode.fle.listEncryptedFields(type_name)`

Lists all encrypted fields configured on a type.

Returns one row per encrypted field: `field_name` (STRING), `algorithm`
(STRING), `searchable` (BOOL).

```gql
CALL geode.fle.listEncryptedFields('Person');
```

### End-to-end example: declare → write → read with/without role

This mirrors the regression harness spec
[`fle_decrypt_denied_placeholder.yml`](../../geode-test-harness/geodetestlab-cli/specs/fle_decrypt_denied_placeholder.yml)
(GAP-0301), which is run in CI.

```gql
-- 1. Declare the encrypted field (admin). Only the 'admin' role may decrypt.
CALL geode.fle.configureField('Person', 'ssn',
  { algorithm: 'AES-256-GCM', visibility: ['admin'] })
RETURN 'configured' AS status;

-- 2. Create a readonly user that is NOT granted decrypt access.
CREATE USER pii_reader SET PASSWORD 'reader-pass-123' ROLE readonly;

-- 2b. Let the admin user act under the FLE role 'admin' (SONNY-6341: a
--     session acts under an FLE role only if its user holds it).
CALL geode.fle.grantRole('geode', 'admin');

-- 3. Write a row (admin). The engine encrypts ssn transparently on write;
--    the plaintext never lands on disk.
CREATE (p:Person { user_id: 'P001', ssn: 'SECRET-123-45-6789', city: 'Denver' })
RETURN p.user_id AS user_id;
```

```bash
# 4a. Admin reads under the FLE role 'admin' (--role sends it in HELLO):
#     plaintext (the Admin builtin passes GPS decrypt_field, and the user
#     holds the FLE role). Without --role, or before step 2b: [REDACTED].
geode query -U geode -P "$GEODE_ADMIN_PASSWORD" --role admin \
  "MATCH (p:Person {user_id:'P001'}) RETURN p.ssn AS ssn"
#   ssn
#   SECRET-123-45-6789

# 4b. Readonly user reads — the ROW is visible (row_count matches admin), but
#     the ssn field is [REDACTED], even naming --role admin: it does not hold
#     the FLE role (and GPS does not allow it decrypt_field).
#     Field visibility != row visibility.
geode query -U pii_reader -P reader-pass-123 --role admin \
  "MATCH (p:Person {user_id:'P001'}) RETURN p.ssn AS ssn, p.city AS city"
#   ssn          | city
#   [REDACTED]   | Denver
```

`tests/test_sonny6341_fle_role_binding.zig` runs this example as written.

The unauthorized reader gets a redacted placeholder for `ssn` (never raw
ciphertext, never plaintext) while still reading the non-encrypted `city`
field and seeing the same row count as the admin — the decrypt gate is
enforced per field, not per row.

### Future enhancement

First-class FLE DDL (honoring `@encrypted` / `@visible` / `@searchable` on
`CREATE` / `ALTER`) is planned but **not** currently implemented; `CREATE GRAPH
TYPE` with an annotation is refused (0A000). The `CALL
geode.fle.*` surface above is the stable contract; do not depend on annotation
DDL for encryption configuration.

---

## Implementation Details

### Module Structure

```
src/crypto/
  ├── aead.zig           # AEAD wrapper (AES-256-GCM, ChaCha20-Poly1305)
  ├── hkdf.zig           # HKDF-SHA256 key derivation
  └── hmac.zig           # HMAC-SHA256 for blind indexes

src/keys/
  ├── types.zig          # KeyIds, KeyMetadata, RotationStats
  └── manager.zig        # KeyManager with cache and rotation

src/index/
  └── blind_index.zig    # BlindIndex for searchable fields

src/schema/
  └── annotations.zig    # Parse @encrypted/@searchable/@visible/@classify

src/planner/
  └── rewrite.zig        # Predicate rewriting for encrypted fields

src/exec/
  └── projection.zig     # Decrypt-on-projection with RBAC gates
```

### Encrypt-on-Write Hook

**Location:** `src/storage/graph_store.zig:setNodeProperty()` and `setEdgeProperty()`

**Flow:**

1. Check if field is `@encrypted` via schema catalog
2. Get FEK from KeyManager for `(tenant, schema, field, version)`
3. Construct AAD: `tenant␟schema␟field␟record_id␟version`
4. Encrypt: `EnvelopeV1 ← AEAD.encrypt(FEK, plaintext, AAD)`
5. If `@searchable`: compute `BI ← HMAC(BIK, normalize(plaintext))` and update blind index
6. Store envelope bytes (or base64)

### Decrypt-on-Projection Hook

**Location:** `src/execution.zig:writeValue()` for Node/Edge properties

**Flow:**

1. Detect encrypted field via schema catalog
2. If user has `READ_PLAINTEXT(field)` privilege:
   - Parse envelope
   - Get FEK from KeyManager
   - Decrypt: `plaintext ← AEAD.decrypt(FEK, envelope, AAD)`
   - Return plaintext
3. Else: return `"[REDACTED]"` or ciphertext blob

### Predicate Rewrite Hook

**Location:** `src/planner/rewrite.zig` (called before execution)

**Flow:**

1. For `WHERE p.field = "literal"` on encrypted field:
   - If field not `@searchable`: **error SearchNotPermitted**
   - If user lacks `READ_PLAINTEXT(field)`: **error SearchNotPermitted**
   - Else: compute `BI ← HMAC(BIK, normalize("literal"))` and rewrite to BI lookup

---

## Key Rotation

Not available in this release, online or offline. `geode fle rotate-key`
exits non-zero (SONNY-6386), no procedure rotates a key, and nothing
re-encrypts stored values under another key. An envelope carries a key
version so that a later release can add rotation.

---

## RBAC/ABAC Enforcement

### Permissions

- `READ_PLAINTEXT(schema.field)`: View decrypted value
- `READ_CIPHERTEXT(schema.field)`: View ciphertext (always granted if node readable)
- `WRITE(schema.field)`: Set value (engine encrypts automatically)

### Enforcement

**Projection:**

```zig
if (!rbac.canReadPlaintext(user, schema, field)) {
    return "[REDACTED]"; // or ciphertext blob
}
```

**Filters:**

```zig
if (field.encrypted && !field.searchable) {
    return error.SearchNotPermitted;
}
if (field.encrypted && !rbac.canReadPlaintext(user, schema, field)) {
    return error.SearchNotPermitted;
}
```

**CLI Grants:**

```bash
GRANT READ_PLAINTEXT ON Person.ssn TO ROLE pii_reader;
REVOKE READ_PLAINTEXT ON Person.ssn FROM ROLE analyst;
```

---

## Performance

### Targets

- **Encryption:** Encrypt+BI for 2 KiB field ≤ 250 µs (x86-64 AES-NI)
- **Key cache hit:** ≤ 10 µs
- **Overhead:** 5-10% for read-heavy workloads with proper caching

### Optimization

1. **Key caching:** KeyManager maintains LRU cache with hit/miss tracking
2. **Batch operations:** Encrypt/decrypt multiple fields in parallel for graph traversals
3. **Selective encryption:** Only encrypt genuinely sensitive fields
4. **Hardware acceleration:** AES-NI auto-detected and used when available

### Monitoring

```zig
stats = KeyManager.cacheStats();
// { hits: 1234, misses: 56 }
// cache hit rate = 95.7%
```

---

## Security Considerations

### Threat Model

**Protected Against:**

- ✅ At-rest data compromise (without keys)
- ✅ Ciphertext tampering (authenticated encryption)
- ✅ Cross-record/field ciphertext swapping (AAD binding)
- ✅ Plaintext leakage in logs (never logged)
- ✅ Unauthorized plaintext access (RBAC gates)

**Not Protected Against:**

- ❌ Compromise of master/TRK keys
- ❌ Frequency analysis via blind indexes (document risk)
- ❌ Access pattern leakage (timing/volume)
- ❌ Spectre-class CPU vulnerabilities
- ❌ Physical memory attacks (cold boot)

### Mitigations

**Nonce reuse prevention:**

- Random 96-bit nonces via `std.crypto.random`
- Deterministic nonces only in tests

**Secure memory cleanup:**

```zig
defer std.crypto.secureZero(u8, &fek);
defer std.crypto.secureZero(u8, plaintext);
```

**Logging:**

- Never log plaintext or keys
- Audit by key IDs and operation counts
- Redact all sensitive values

**Limits:**

- Max plaintext: 64 KiB (configurable)
- AEAD usage limits enforced (track operations per key)

**The FLE catalog fails closed (SONNY-6324):**

The catalog (`geode_fle_catalog.dat` in the data directory) says which
fields are encrypted and who may read them in plaintext.

- A change whose save fails is an error (58030). `configureField` and a
  plaintext grant are undone. A revoke stays in effect in the running
  process and is reported as not saved (`FleRevokeNotPersisted`): retry it;
  any later saved change of the catalog also saves it. With no data
  directory the catalog is memory-only and nothing is saved.
- A catalog file that exists and cannot be loaded (corrupt, truncated,
  another or no `GEODE_TDE_KEY`, a symbolic link, unreadable) stops the
  server at startup with the file and the cause. An embedded or CLI session
  gets `FleCatalogUnavailable` (58030) from every use of the catalog, and
  every property write and property read is refused until
  it is restored. An absent file is an empty catalog.
- A value that must be encrypted and cannot be is refused
  (`EncryptionRequired`, 58030), never stored in plaintext.

---

## Testing

### Unit Tests

Located in module files:

- `src/crypto/aead.zig:test` - Round-trip, bad AAD, envelope serialization
- `src/crypto/hmac.zig:test` - RFC 4231 vector (Jefe), normalization
- `src/crypto/hkdf.zig:test` - Key hierarchy derivation
- `src/keys/manager.zig:test` - Cache, rotation, FEK/BIK
- `src/index/blind_index.zig:test` - Put, lookup, remove

Run: `zig build test -Doptimize=ReleaseSafe`

### Integration Tests

GeodeTestLab specs in `geodetestlab/specs/encryption/`:

- `encryption_basic.yml` - Encrypt-on-write, decrypt-on-projection, RBAC
- `encryption_blind_index.yml` - Equality search via BI
- `encryption_migration.yml` - Plaintext → encrypted backfill
- `encryption_rbac.yml` - Grant/revoke READ_PLAINTEXT

Run: `python3 extended_test_runner.py`

### Acceptance Criteria

1. **Correctness:** AEAD auth fails closed; AAD binds context
2. **Transparency:** Authorized users see plaintext; unauthorized see redaction
3. **Rotation:** not met: there is no key rotation (see "Key Rotation")
4. **Search:** Equality predicates on @searchable fields work (not met: see
   "Searchable fields today")
5. **Performance:** <250 µs encrypt+BI; <10 µs key cache hit

---

## Migration from Plaintext

### Process

1. **ALTER schema** to add `@encrypted` annotation (not supported as GQL:
   there is no `ALTER NODE TYPE`; use `CALL geode.fle.configureField`):

   ```text
   ALTER NODE TYPE Person ALTER PROPERTY ssn
     SET @encrypted(alg:"AES-256-GCM") @classify(tags:["PII"]);
   ```

2. **New writes:** Immediately encrypted

3. **Backfill existing data (SONNY-6688):**

   ```bash
   geode fle migrate-encrypt default Person ssn 1000 --server host:3141 --user admin --password ...
   ```

   It sends `CALL geode.fle.migrateEncrypt('Person', 'ssn', 1000,
   'default')` (Admin only, audited; refused in cluster mode and inside an
   explicit transaction). It works on the graph the request runs on. In
   another graph than `default`, name it as the fifth argument, after `USE
   GRAPH <graph>` (the command: `--graph <graph>`, or the graph of `--dsn`);
   a call without it means `default`. A call for any other graph is refused with
   0A000 and writes nothing. Migrations of different graphs may run at the
   same time. In that graph, every node carrying the type at any position among its
   labels and every relationship of the type that holds a plaintext value of
   any type in the field is rewritten encrypted, so a permitted role reads it
   as before, with its type, and any other role reads `"[REDACTED]"`.
   `non_string` counts values of a type that cannot be encrypted and
   `too_large` values over 64 KiB. They stay in plaintext, each is named in
   the server log (graph, record id, type, field, reason), and the others are
   encrypted all the same. `values_left` is the number of plaintext values
   the call left, including those it skipped (tenancy and row policies
   below); while it is not 0, `complete` is false. Shorten or remove a value
   that is too large, then run the call again.
   - Tenancy: only the session's tenant's records (a tenant argument must
     be the session's own; an unscoped session may name one). Another
     tenant's value that is still plaintext makes `complete` false. Row policies:
     a node the session may not see is skipped and counted
     (`skipped_rls`, `complete = false`).
   - Batched and crash-safe: each envelope is written over its value in one
     durable step, so after a crash or a failed call every value is there,
     encrypted or as it was (then readable by a permitted role only, but in
     the clear on disk), and a second call finishes the rest. The call holds
     one batch's values in memory at a time. The opt-in deferred WAL mode is
     refused. No journal is written; for one that an older version left, see
     "A journal that cannot be finished" below.
   - Indexes: before the call answers, it rebuilds every full-text index of
     that graph and every vector index over the field, whatever its label, also
     when it had nothing left to encrypt. All full-text indexes, because their
     files do not say which property a word came from. It also deletes the files
     of full-text indexes that no longer exist: up to 0.8.27 `DROP INDEX` left
     them, with their text, when it was the first use of the index since a
     restart. If an index cannot be rebuilt or a file not deleted, the call
     fails with 58030 and the server log names it: remove the cause (a
     directory the server may not write, a full disk) and run the call again; no
     restart is needed. Only if the log says that the graph's full-text
     directory could not be opened, restart the server after the repair.
   - Canceled (a CANCEL message, or the connection closes): the call ends after
     the batch it is in, with 57014, and keeps the batches done; run it again,
     on the same connection or on another. A CANCEL ends only the statement
     that is running.
     A cancel that comes after the last batch has no effect.
   - Resumable: values already sealed are recognized and skipped
     (`already_encrypted`); run it again after an interruption. A value an
     older build encrypted twice (see "Upgrading is one-way") is written back
     encrypted once and counted as `repaired`, not as `already_encrypted`.
   - At rest (SONNY-6692): when the call returns `complete = true`, no
     plaintext of the field is in any file of that graph (run it for each graph
     that uses the type). The old
     values leave the live records as their envelopes are written; then the graph's
     dead space is overwritten (graph-storage `scrubDeadSpace`: free
     property and var-store pages, including the spill pages of values
     larger than a page, and tombstoned slab blobs, including the copies
     an update before the migration left) and the graph is checkpointed in
     full, which writes the cleared pages and truncates the WAL, and its
     hydration snapshot of property values (`hydration_merge.snap`) is
     removed; one that cannot be removed fails the call. A call that failed
     or was killed leaves old values in the files until one completes.
     **Backups and copies made before keep the plaintext:** delete them, or
     protect them as you would the plaintext. The next start of
     that graph may be slower: it rebuilds the index from the store. This runs
     under the request's write lock on the graph. While a
     transaction that changed the graph is open in another session, the call is
     refused with 55006 and nothing is migrated, because the transaction undo
     log (`txn_undo.wal`) holds the values it may have to put back; run the
     call again once it has ended. Transactions open on other graphs do not
     hold it up: only their own records stay in that file, and those of ended
     transactions are removed before the call answers.
     `dead_pages_zeroed` and `dead_bytes_zeroed` report what was cleared.
     An administrator can overwrite every graph's dead space at any time
     with `CALL geode.storage.scrub()` (SONNY-6700; Admin only, audited,
     the only statement in its request): it also clears freed var-store
     slab runs and allocated pages no live record owns, and removes each
     graph's hydration snapshot of property values. It does not touch
     full-text files: words of deleted nodes, also those of a dropped tenant,
     stay in them until `CALL geode.fts.rebuild('<index>')`.
   - YIELDs `graph, scanned, encrypted, already_encrypted, non_string,
     skipped_tenant, skipped_rls, batches, complete, dead_pages_zeroed,
     dead_bytes_zeroed, repaired, too_large, values_left`.

   **Migrations run on 0.8.26 or 0.8.27.** After one of those answered
   `complete = true`, whether or not a run was interrupted, old values can
   remain in three places: in a full-text index over the field on another label
   of the nodes, readable by every user who may search it; on disk in the files
   of a full-text index that was dropped (`<graph directory>/fts/<index>`); and
   on disk in `hydration_merge.snap`, a start-up cache in each graph's
   directory.

   Upgrade and run the call once more for the field, in each graph that uses
   the type: it cleans all three, also when it has nothing left to encrypt.

   If you stay on 0.8.27:

   1. Run the call until it answers `complete = true`.
   2. `CALL geode.fts.rebuild('<index>')` for each full-text index over the
      field. This ends the search hits, but does not clean the cache.
   3. Stop the server cleanly.
   4. Delete the cache in every graph's directory, and a copy of it that a
      crash may have left half written:
      `find <data dir> -name 'hydration_merge.snap*' -delete`. The server
      builds it again from the store; that start may be slower.
   5. Move the directories of dropped full-text indexes out of the data
      directory. In 0.8.27 every full-text index, whatever graph it was created
      from, belongs to the default graph: `USE GRAPH default; SHOW INDEXES`
      (before step 3) lists those that exist. The directories are
      `<graph directory>/fts/<index>`, the last part being the index's name
      unchanged. List them from inside the data directory, exactly so:

      ```
      cd <data dir> && find . -mindepth 3 -maxdepth 3 -path './*/fts/*' -type d
      ```

      With the data directory's path in place of the dot, the command also
      lists directories of live graphs when that path has a part named `fts`.
      Move each directory whose name is not listed with type `fulltext`, and no
      other, to a place outside the data directory. Do not delete it yet.
   6. Start the server. Search each full-text index and read from each graph.
      An index that answers 0A000 was in use: `CALL geode.fts.rebuild('<index>')`
      makes its files again. Once all answer, delete what you moved: it holds
      the old text.

   Step 5 can also be done without a stop, for each such directory, in the
   default graph and in one run of the server, with any label and property that
   nothing uses:

   ```
   CREATE INDEX <index> FOR (n:Unused) ON (n.unused) USING fulltext
   CALL geode.fts.search('<index>', 'x')
   DROP INDEX <index>
   ```

   If `CREATE INDEX` is refused, stop there: the index is live, and the
   `DROP INDEX` would drop it. Do not add `IF NOT EXISTS`, which hides that.

   The search is needed: without it, or with `geode.fts.rebuild` in its place,
   `DROP INDEX` leaves the directory. For the same reason, on 0.8.27 search
   an index once right before you drop it.

   A restart without step 4 is not enough. What was tested: 0.8.27, one data
   directory with one graph, its server killed in the middle of a migration,
   cleaned both ways; and both ways of step 5 with the released 0.8.27. That
   0.8.26 behaves the same was only read in its code.
   Backups made before keep the plaintext.

   **A journal that cannot be finished.** Up to 0.8.27 a value was removed and
   then written back encrypted, and `<data dir>/fle_migration.journal` held the
   batch (record ids and envelopes, no plaintext) in between. The next start
   finishes such a journal: it writes back the missing value and those the
   batch had not reached, keeps a value written since, does not bring back one
   you removed since (unless it cannot be told from the interrupted one) and
   skips deleted records. If it cannot, it refuses to start and keeps the
   journal, because that may hold the only copy of one value. Then:

   1. Check that `GEODE_MASTER_KEY` is the key the data was written with. With
      `FleMigrationJournalUndecided` a wrong key is the likely reason, and the
      right one is all that is needed.
   2. With the server stopped, copy the whole data directory:
      `cp -a <data dir> <data dir>-copy`.
   3. Move the journal out of it and keep it:
      `mv <data dir>/fle_migration.journal <somewhere else>`. Do not delete it.
   4. Start the server.
   5. At most one value is missing. Look for it in the graph and type that were
      being migrated: `MATCH (n:Person) WHERE n.ssn IS NULL RETURN id(n)`, or
      for a relationship type `MATCH ()-[r:KNOWS]->() WHERE r.note IS NULL
      RETURN id(r)`. Records that never had the field are listed too.
   6. Set it again from a backup or another source, then run
      `geode.fle.migrateEncrypt` again.

4. **Access during migration:**
   - Authorized users: still see values (plaintext or decrypted)
   - Unauthorized users: redacted even if still plaintext in storage

5. **Verify completion:**
   - Ensure no version-0 values remain
   - All records have EnvelopeV1

---

## Compliance

### Standards

- **NIST SP 800-38D:** GCM mode specification
- **NIST SP 800-57:** Key management lifecycle
- **RFC 5869:** HKDF key derivation
- **ISO/IEC 39075:2024:** GQL baseline (extensions clearly marked)

### Regulatory Alignment

- **GDPR:** Encryption at rest, pseudonymization, right to erasure (key destruction)
- **HIPAA:** PHI encryption, access controls, audit logging
- **PCI-DSS:** Cardholder data encryption (its key-rotation requirement is not met: there is no key rotation)
- **SOC 2:** Confidentiality controls, security monitoring

---

## Future Work

### Planned Enhancements

1. **Post-Quantum Cryptography (PQC):**
   - Kyber for key wrapping
   - Dilithium for signatures
   - See `specs/security/field-level-enc-research-report-pqc-PR.md`

2. **External KMS Integration:**
   - AWS KMS, Azure Key Vault, GCP KMS
   - HSM support for TRK storage

3. **Advanced Searchable Encryption:**
   - Range queries (experimental)
   - Substring search (limited)
   - Order-preserving encryption (evaluate risks)

4. **Performance Improvements:**
   - SIMD acceleration for batch operations
   - GPU offload for high-volume encryption
   - Streaming encryption for large fields

### Research Areas

- Homomorphic encryption for computation on encrypted data
- Zero-knowledge proofs for search without decryption
- Secure multi-party computation for tenant isolation

---

## References

- [FLE Research Prompt](../specs/security/field-level-enc-research-PR.md)
- [FLE Design Report](../specs/security/field-level-enc-research-report.md)
- [FLE Implementation Spec](../specs/security/field-level-enc-research-report-code-PR.md)
- [FLE Geode Integration](../specs/security/field-level-enc-research-report-pqc-PR.md)
- [FLE Commit Plan](../specs/security/field-level-enc-research-report-pqc-commit-by-commit.md)
- [Zig std.crypto Documentation](https://ziglang.org/documentation/0.15.1/std/#std.crypto)

---

**Last Updated:** January 2026
**Status:** IMPLEMENTED - Core components complete
**Test Baseline:** see [KNOWN_TEST_ISSUES.md](KNOWN_TEST_ISSUES.md) (canonical); the prior 97.4% (1644/1688 geodetestlab) is a dated historical snapshot
**Security Review:** Pending external audit
