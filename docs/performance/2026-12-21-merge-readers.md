# Repeated MERGE endpoint lookups

This is the follow-up to the [shelved snapshot experiment](2026-04-24-rcu-verification/branch-shelved.md)
on the sharded index (SONNY-3241, SONNY-2806). A reader keeps one positive
entry by value, including its exact key up to 128 bytes. A write invalidates
all such copies for its shard. Longer keys and misses go to the existing
locked map. No map pointers survive a lookup. Graph resets get a new
instance ID. The shared graph lock and tenant-specific scan still apply.

For unscoped edge endpoints, a live candidate and its shared flag answer the
uniqueness question in one probe. An unresolved entry still needs repair
and a fresh read because a concurrent writer can prevent settlement.

## Local measurement

Run `zig build bench-merge` with Zig 0.16.0. For the baseline at `69d7e05f8`,
apply the same benchmark and build imports. In the worker call
`lookupMergeCandidate` followed by `lookupOnlyMergeHolder`, checking that
both return a match, as in the previous storage adapter.

These are medians in nanoseconds per operation from seven runs of each
ReleaseFast binary on the same shared Linux host, alternating run order.
Each endpoint worker verifies 50,000 results. Time includes starting and
joining the workers. Lower values mean higher aggregate throughput.

| Operation | Readers | Before | After |
| --- | ---: | ---: | ---: |
| Bulk insert | 1 | 3597 | 3511 |
| Bulk update | 1 | 277 | 277 |
| One endpoint | 1 | 370 | 153 |
| One endpoint | 4 | 461 | 244 |
| One endpoint | 16 | 549 | 242 |
| Rotate 2048 endpoints | 1 | 447 | 253 |
| Rotate 2048 endpoints | 4 | 436 | 272 |
| Rotate 2048 endpoints | 16 | 490 | 233 |

Host load varied during these runs. The benchmark exercises the in-memory
lookup and excludes transport and query planning. Use the concurrency,
merge race, wire parity and tenant scope tests for correctness.
