# gRPC Transport — Availability and Runtime Requirements

Geode serves two transports:

- **QUIC** (`geode serve --listen <addr>`) — always available on every published
  binary. No external runtime dependency.
- **gRPC over HTTP/2** (`geode serve --listen-grpc <addr>`) — requires OpenSSL
  3.x, both at build time (to compile `src/transport/grpc_tls.zig`'s OpenSSL
  binding) and at run time (`libssl.so.3`).

## Listen address

`--listen-grpc` takes `<ipv4>:<port>`, `localhost:<port>` or a port alone, and
the listener binds exactly that address (SONNY-1336; before it the address
reached only a log line and the vendored grpc-zig bound `127.0.0.1`, so a
published container port reached nothing):

| `--listen-grpc` | Binds |
|---|---|
| `0.0.0.0:50051` | every IPv4 interface |
| `127.0.0.1:50051` / `localhost:50051` | loopback only |
| `50051` | the `--listen` (QUIC) address when it is IPv4 (`localhost` is `127.0.0.1`), or `0.0.0.0` when there is no `--listen` or it is a port alone (QUIC's own port-only default). When `--listen` is IPv6 or a host name it is refused (SONNY-6494): gRPC cannot bind that address, and `0.0.0.0` would listen more widely than QUIC |

The gRPC listener binds **IPv4 only**: grpc-zig's `GrpcServer.initWithBind`
parses an IPv4 literal. An IPv6 address (`[::]:50051`), a host name, or a
missing or out-of-range port is refused at startup with exit status 2 and a
message naming `--listen-grpc`; it is never replaced by another address.
`GRPC_ZIG_BIND_ADDR` no longer decides the bind (setting it, as older driver
harnesses did, is harmless). On startup the server prints a JSON banner on
stderr with the address and port bound, for example
`{"component":"transport","transport":"grpc","address":"0.0.0.0","port":50051,"status":"listening"}`.
The listener is TLS-only outside Debug builds (see Fail-closed behaviour below).

## RPCs

The listener serves exactly the RPCs `service GeodeService` in
`src/proto/geode.proto` declares (the clients ship that file and generate
their stubs from it): `Handshake`, `Execute`, `Ping`, `Begin`, `Commit`,
`Rollback`, `GetCdcDiagnostics`, `ControlCdc`, `Savepoint`, `RollbackTo`,
`Backup`, `Restore` and `UploadBackup`, each at
`/geode.GeodeService/<name>`. Any other path answers grpc-status 12
(UNIMPLEMENTED). The list the server registers is
`src/transport/grpc_service_methods.zig`;
`zig build test-sonny6593-grpc-service-contract` checks it against the
.proto and probes a running server.

Before SONNY-6593 the server also served `Savepoint`, `RollbackTo`,
`Backup`, `Restore` and `UploadBackup`, which the .proto did not declare
(they are declared now, with the request and response messages the QUIC
transport already used, so existing clients are unaffected), and
`CdcDiag` / `CdcCtrl`, undeclared aliases of `GetCdcDiagnostics` /
`ControlCdc` that no client used (no longer served).

## Runtime requirement (new)

Prior to this change every cross-compiled release binary shipped **without**
OpenSSL: Zig does not search host system library paths for a non-native target,
so `ssl`/`crypto` resolved to "searched paths: none" and the build fell back to
`grpc_tls.zig`'s stub. The listener then refused to start with
`error.TlsRequired`, and nothing in the shipped artifact said why.

The Linux glibc and musl release tarballs now link `libssl.so.3`. **Install your
distribution's OpenSSL 3 runtime before starting a gRPC listener:**

| Platform | Package |
|---|---|
| Debian / Ubuntu | `libssl3` |
| Alpine | `libssl3` |
| RHEL / Fedora | `openssl-libs` |

The `.deb` / `.rpm` / `.apk` packages and the Docker images
(`Dockerfile.release` installs `libssl3`) already cover this. Only raw-tarball
users need to act.

The glibc tarballs additionally require **glibc 2.38 or newer**. Without that
floor the link fails against the Debian `libssl.so` with
`undefined version: pthread_*@GLIBC_2.34`.

## Availability by target

Authoritative source: `target_capabilities` in `release/target_manifest.json`,
enforced against the target list by `tools/release_target_manifest.py`.

| Target | QUIC | gRPC |
|---|---|---|
| `x86_64-linux-gnu` | yes | yes — needs `libssl.so.3`, glibc >= 2.38 |
| `aarch64-linux-gnu` | yes | yes — needs `libssl.so.3`, glibc >= 2.38 |
| `x86_64-linux-musl` | yes | yes — needs `libssl.so.3` |
| `aarch64-linux-musl` | yes | yes — needs `libssl.so.3` |
| `riscv64-linux-gnu` | yes | **no** — QUIC only; gRPC transport unavailable (Zig toolchain limitation) |
| `x86_64-macos` | yes | **no** in the cross-built tarball |
| `aarch64-macos` | yes | **no** in the cross-built tarball |

### Why riscv64 has no gRPC

A hard toolchain blocker, not a packaging gap. Under Zig 0.16 **any** `@cImport`
of libc headers for `riscv64-linux` fails with an "unsupported FLEN" error, so
the `@cInclude("openssl/ssl.h")` in `grpc_tls.zig` cannot be compiled for that
target no matter which OpenSSL prefix is supplied. It needs an upstream Zig fix.
`-Dopenssl-sysroot` deliberately no-ops there, and the build prints the standard
"building WITHOUT OpenSSL" warning.

### Why macOS has no gRPC in the tarballs

The published macOS archives are cross-built on Linux, and provisioning OpenSSL
for a cross-compiled macOS target (Homebrew bottles) is untested. Rather than
guess, it is left off and reported honestly. This is tracked as follow-up work.
The Homebrew formula declares an `openssl@3` dependency, and a **native** macOS
build with OpenSSL present links it normally.

## Fail-closed behaviour

Where gRPC TLS is not compiled in, `serve --listen-grpc` exits with
`error.TlsRequired`. It never silently downgrades to plaintext. The
Debug-only `GEODE_GRPC_ALLOW_PLAINTEXT_FALLBACK=1` escape hatch exists for tests
and is ignored outside Debug builds.

## Connection limits

| Variable | Default | Effect |
|---|---|---|
| `GRPC_ZIG_MAX_CONNS` | 1024 | Open connections of all clients together |
| `GEODE_GRPC_MAX_CONNS_PER_IP` | a quarter of `GRPC_ZIG_MAX_CONNS` | Open connections of one client address (the addresses of an IPv6 /64 count as one, except in `fe80::/64` and `64:ff9b::/96`, where each counts by itself); one more is closed at once |
| `GEODE_GRPC_HANDSHAKE_TIMEOUT_MS` | 10000 | From accept until the TLS handshake and the client's HTTP/2 preface and SETTINGS are complete, however slowly bytes arrive |
| `GEODE_GRPC_LOGIN_TIMEOUT_MS` | 30000 | Also from accept, so it includes the setup, until a login succeeds or a call arrives with a valid session. Nothing else extends it: not PINGs, not `Ping` calls, not refused logins |
| `GEODE_GRPC_WRITE_TIMEOUT_MS` | 30000 | How long one wait for a client that does not read what it is sent may last |

Two limits have no variable. A message over 64 KiB is taken only with the id of
a session that is logged in: a larger `Handshake` or `Execute` is refused with
"message before login exceeds the maximum of 65536 bytes; log in first"
(`Execute` with SQLSTATE 28000), and any other call is answered as one without a
session. The refusal is the same for an id that never was a session and for one
whose session expired or lost its login. And of a connection that has shown no
login the server reads 4160 KiB in all, one message of the largest size (4 MiB),
calls that wait their turn included; the rest waits for the login or the login
timeout.

A zero or malformed value of a `GEODE_` variable refuses startup.
Clients behind one proxy or NAT share its address: raise
`GEODE_GRPC_MAX_CONNS_PER_IP` for them (at or above `GRPC_ZIG_MAX_CONNS` it
has no effect). Link-local clients (`fe80::/64`) are different hosts of one link,
and those of a NAT64 gateway (`64:ff9b::/96`) different IPv4 hosts, so each
address counts by itself; a host on the server's own link can therefore take
many link-local addresses. None of these limits applies to the Debug-only plaintext
listener.

Only `Handshake` and `Ping` are answered without a login. A connection that
makes no other call, a load balancer's health check for one, is closed at the
login deadline with an HTTP/2 GOAWAY (`NO_ERROR`, last stream 2^31-1): a call
in flight is not reported as refused, and an HTTP/2 client opens a new
connection for its next call without an error. The connection stays open for one
more second, so a login already on its way is answered (and then keeps the
connection). A check that connects each time
notices nothing. `grpc.health.v1` is not served (`UNIMPLEMENTED`); check
`/health` on `GEODE_METRICS_PORT`, or the TCP port.

A client may ask for at most 100 TLS key updates in 10 s, before and after its
login; one that asks for more is closed. TLS libraries ask for one after some
2^24 records, if at all.

A connection that has logged in has no idle limit; the per-address ceiling
bounds how many one address holds.

A streamed result ends with status 0 only when it is complete. A scan, encoding
or write that fails ends it with an error page and a status that is not 0, and a
transaction that was open is aborted:

| Status | SQLSTATE | Cause |
|---|---|---|
| 7 `PERMISSION_DENIED` | 42501 | rights changed while the result was sent |
| 8 `RESOURCE_EXHAUSTED` | 53..., 54... | a resource limit |
| 10 `ABORTED` | 40... | a transaction conflict; run it again |
| 13 `INTERNAL` | 40003, others | the outcome is not known, a change is stored, or a server error |
| 16 `UNAUTHENTICATED` | 28... | the session ended (closed, dropped user, login no longer valid) |

 One `Execute` sends at most 1000 pages of 128 rows (128,000 rows); a
larger result ends with 54000 and status 8. A statement that changes data and
answers more than that is undone, and its error is the whole answer (status 0,
as for any statement that fails before it has a result). When a change was
stored all the same (an earlier statement of the same request, or any error
after the commit), the message ends with "do not repeat it", the status message
says the same, a 40001 becomes 40003, and no part of the answer advises to run the
statement again. The answer to a later `Pull` of that result says so too.

## Building with gRPC TLS yourself

`scripts/ci/fetch-openssl-prefix.sh` materializes a per-target OpenSSL prefix
from the distro's own prebuilt packages (Debian trixie for glibc, Alpine v3.22
for musl), with pinned versions and sha256 checksums:

```bash
# One prefix per target, laid out as <root>/<zig-triple>/{include,lib}
scripts/ci/fetch-openssl-prefix.sh aarch64-linux-gnu /tmp/openssl/aarch64-linux-gnu

# build.zig derives <root>/<triple> from the resolved target, applies the
# GLIBC_2.38 floor for linux-gnu, and turns -Denable-openssl on.
zig build -Doptimize=ReleaseSafe -Dtarget=aarch64-linux-gnu \
    -Dopenssl-sysroot=/tmp/openssl

# Verify:
readelf -d zig-out/bin/geode | grep libssl
#   0x0000000000000001 (NEEDED)  Shared library: [libssl.so.3]
```

A native build needs none of this — `-Denable-openssl` auto-detects on native
non-Windows targets.

The release pipeline does exactly the above: `.goreleaser.yaml` provisions the
four prefixes in its `before:` hooks and passes `-Dopenssl-sysroot=dist/openssl`
to the `geode` build. The `test-cross-build` CI gate mirrors it and asserts the
`NEEDED libssl.so.3` entry is present, so a regression to a TLS-less binary
fails the pipeline instead of shipping.
