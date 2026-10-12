# Geode advancement notes

## SONNY-4778 — isolate hook Git environments

Tool-managed Git operations must not inherit the invoking hook's repository
or index overrides. Wrap local tool hooks with the shared environment guard
and verify it through local hooks and a required CI regression job.

## SONNY-4877 — fail-closed legacy grant retirement

Before retiring legacy grant-migrated policies, disable every legacy allow in
the live catalog and invalidate cached decisions. Allocation or persistence
failures cannot leave a revoked grant active; the next startup retries durable
cleanup. Fault-injection coverage in `test-gps-grant-migration` verifies denied
GPS decisions for every legacy row and successful cleanup after retry.

## SONNY-4878 — fail-closed unknown row DENY comparisons

Unknown row or session values cannot bypass a DENY row condition. ALLOW
conditions retain their false-on-unknown behavior. Known comparisons retain
normal equality and inequality; AND and OR compose conservatively for DENY.
The row-policy regression step covers missing, null, non-string and empty
identity values, competing ALLOW policies, known values and boolean composition.

## SONNY-4848 — complete release source archives

The Zig package now includes scripts required by the default installed generators,
along with registered client and fuzz sources. A required CI job extracts the
actual filtered package, builds its default artifacts and clients, and runs the
security regressions from that archive. The previous archive failed four default
generator compilations with missing script source files.

## SONNY-4885 — load the release FIPS provider in the runtime image

The actual Zig FIPS builder's OpenSSL 3.6.2 libcrypto requires GLIBC_2.38.
The same FIPS executable and provider fail to load on the old bookworm runtime
and succeed on the pinned trixie runtime. Pin CI provisioning and both FIPS
Dockerfiles to the same provider image digest; require provider loading and the
actual executable's version command to succeed as the unprivileged image user
during each image build. The ordinary release image remains compatible with
bookworm, as verified separately with its actual executable.
