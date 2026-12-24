# Geode Fuzz Suite

Fuzz targets, seed corpora and dictionaries for Geode (Zig 0.16).

## Application-security targets

| Step | Target | What it attacks |
|------|--------|-----------------|
| `zig build test-appsec-fuzz` | `targets/appsec_fuzz.zig` | The code that interprets untrusted text, in process: GQL literals, expressions and statements, binary parameters that are no value of their type, time-series calls, `=~` patterns, archive entry names, DOT, Mermaid and terminal output, audit lines, the bind and outbound host checks |
| `zig build test-appsec-wire-fuzz` | `targets/appsec_wire_fuzz.zig` | A real `geode serve` over QUIC: with no login, and as a user with no role, with one grant, read-only, read-write, and as the admin |

Both send real attack strings (`security/payloads.zig`: GQL/SQL injection,
script injection, command injection, path traversal, SSRF, log and terminal
injection, look-alike identifiers, numeric edges), as written and mutated.
They check for damage, not for messages: a secret in an answer, a changed user,
role, grant or graph, a file outside the data directory, a command's marker
file, a connection to the canary listener, a HELLO without the password, a dead
server.

Both run in the aggregate `zig build test` with a fixed seed, so a failure
there repeats. To look further:

```bash
# More inputs, or other ones
GEODE_FUZZ_ITERS=200000 zig build test-appsec-fuzz
GEODE_FUZZ_ITERS=5000 GEODE_FUZZ_SEED=random zig build test-appsec-wire-fuzz

# One input again, as a failure prints it
GEODE_FUZZ_SEED=<seed> GEODE_FUZZ_ITERS=<n> GEODE_FUZZ_ONLY=<i> zig build test-appsec-fuzz

# Zig's coverage-guided fuzzer (in-process targets; the wire target's coverage
# would be the client's)
# needs ReleaseSafe: a Debug build has no coverage instrumentation. The first
# build takes about half an hour.
zig build test-appsec-fuzz -Doptimize=ReleaseSafe --fuzz=100K
```

To add an attack, add its string to the class's table in
`security/payloads.zig`; every target that draws from the class sends it. To
add a statement to the wire target, add a template to `privileged` or
`data_statements` there.

## Other targets

`targets/*_fuzz.zig` (parser, HELLO decoding, transactions, caches, codecs)
run in the end-to-end lane, `zig build test-e2e`.

Scaffold for a new target mapped to a CANARY:

```bash
zig build gen-fuzz -- --canary REQ-GQL-068
```
