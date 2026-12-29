# Audit Round 1: Remote Denial-of-Service Fixes Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Close the three remotely reachable denial-of-service defects confirmed in audit round 1: cross-connection CANCEL (SI-1), unchecked Raft enum bytes (ST-1), and time-series overflow, runaway loops and use-after-free (PS-1, PS-5, TSQ-1, TSQ-2).

**Architecture:** Each defect is fixed where the untrusted value enters. CANCEL is scoped by connection identity and the flag becomes per statement. Raft bytes are range-checked and the cluster token is checked before entries are decoded. Time-series work is bounded before looping, and readers use a copy taken under the store lock.

**Tech Stack:** Zig 0.16.0, `zig build` named steps.

## Global Constraints

- Tests first: run each new test and see it fail for the stated reason before changing product code.
- Every regression test is a named step registered through `shardDep` (CLAUDE.md, "Zig Test Conventions"). A named step outside the aggregate must be listed in `not_in_aggregate_steps`.
- No mock data and no simulated server responses. Never weaken or delete an existing assertion to get green.
- Follow the mutex lock ordering table in CLAUDE.md. The time-series `store_mutex` is a leaf lock.
- New behaviour carries a CANARY marker in the style of the neighbouring code, STATUS=TESTED only when the cited test runs.
- Comments are minimal and state constraints, not history.
- Builds use `nice -n 10 zig build <named step> -j4`. Never run the full aggregate `zig build test` or `test-compile`.
- `zig fmt --check src tests build.zig` passes before every commit.
- Commit locally with `fix:` or `test:` messages. Do not push. Do not skip hooks.

---

### Task 1: Scope QUIC CANCEL to its own connection and statement (SI-1)

**Files:**
- Modify: `src/server/proto_reader_registry.zig:258-280` and its test at `:357-388`
- Modify: `src/server/quic_connection_handler.zig` (pre-auth comment near `:7163`; dispatch sites `:4105`, `:4770`, `:6194`; `.cancel` arm near `:9932`; `registryRequestCancel` near `:2199`)
- Test: registry unit tests in place; create `tests/test_audit_si1_cancel_scope.zig`; register in `build.zig`

**Interfaces:**
- Produces: `Registry.requestCancelStream(self: *Registry, conn_id: usize, stream_id: u64) usize`, replacing `requestCancelByStreamId`, which is removed.
- Produces: `BufferedProtoReader.beginStatement(self: *BufferedProtoReader, msg: schema.QuicClientMessage) void`.

- [ ] **Step 1: Write the failing registry test.** Every connection's first stream has id 0, which the existing test (distinct ids) misses. Name it so the existing step's `"Registry "` filter runs it:

```zig
test "Registry cancel by stream id stays on its own connection" {
    var reg = Registry.init();
    defer reg.deinit(testing.allocator);

    var victim = FakeReader{ .activity = 10, .stream_id = 0, .peer = "10.0.0.1", .conn = 1 };
    var attacker = FakeReader{ .activity = 20, .stream_id = 0, .peer = "10.0.0.2", .conn = 2 };
    try reg.register(testing.allocator, victim.handle());
    try reg.register(testing.allocator, attacker.handle());

    try testing.expectEqual(@as(usize, 1), reg.requestCancelStream(2, 0));
    try testing.expect(attacker.cancel_requested.load(.acquire));
    try testing.expect(!victim.cancel_requested.load(.acquire));
}
```

- [ ] **Step 2: Write the failing server test** in `tests/test_audit_si1_cancel_scope.zig`. Spawn this build's server (`spawnsBuiltGeode`, `@import("geode_test_bin").geode_exe`), following an existing QUIC server test such as `tests/test_sonny2805_txn_sessions.zig` for start-up, login and teardown. Three cases:
  1. Connection A logs in and runs `RETURN 1`. Connection B sends CANCEL for stream 0 without HELLO. A's next three `RETURN 1` statements succeed.
  2. A connection cancels its own running statement from a second stream: that statement ends with SQLSTATE 57014, and the next statement on the cancelled stream succeeds.
  3. CANCEL sent while the target stream is idle does not fail that stream's next statement.

- [ ] **Step 3: Run both and record the failures.** Before the rename, call the old function in the registry test to see the assertion on `victim` fail. Case 1 must fail with 57014.

- [ ] **Step 4: Scope the registry lookup.**

```zig
    /// Request cancellation of the reader driving `stream_id` on connection
    /// `conn_id`. Stream ids repeat on every QUIC connection, so the id alone
    /// names a stream of every client. Returns the number of readers cancelled.
    pub fn requestCancelStream(self: *Registry, conn_id: usize, stream_id: u64) usize {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        var n: usize = 0;
        for (self.entries.items) |entry| {
            if (entry.getConnId(entry.self) != conn_id) continue;
            if (entry.getStreamId(entry.self) != stream_id) continue;
            const cb = entry.requestCancel orelse continue;
            cb(entry.self);
            n += 1;
        }
        return n;
    }
```

In the `.cancel` arm: `const n = g_proto_reader_registry.requestCancelStream(@intFromPtr(stream.connection), target);`. This is the identity `BufferedProtoReader.init` stores in `conn_id`. Update the existing sonny1841 test to pass `FakeReader.connIdOf(peer)`; keep all its assertions.

- [ ] **Step 5: Make the flag per statement.** On `BufferedProtoReader`:

```zig
    /// A cancel applies to the statement in flight. Clear it when the next one
    /// starts, or one CANCEL ends every later statement on this stream. PULL
    /// keeps it: it continues the cancelled statement.
    pub fn beginStatement(self: *BufferedProtoReader, msg: schema.QuicClientMessage) void {
        if (msg == .execute) self.cancel_requested.store(false, .release);
    }
```

Call `line_reader.beginStatement(msg);` immediately before each of the three `handleClientMessage(...)` calls. Check the tag name of the execute message in the schema and use the real one. Check whether BEGIN, COMMIT and ROLLBACK poll the flag: a ROLLBACK refused because of an earlier CANCEL would be a new defect, so clear it there too if they do.

- [ ] **Step 6: Correct the pre-auth comment.** CANCEL stays allowed before authentication, because it now reaches only the sender's own connection:

```zig
            // CANCEL reaches only streams of this same connection
            // (`requestCancelStream`), so before authentication there is no
            // statement it could stop.
```

- [ ] **Step 7: Register and run.** Add `test-audit-si1-cancel-scope` to `build.zig` with `shardDep`. Run it, `test-sonny-quic-stream-semantics` and `test-sonny1841-write-lock-cancel`. All pass.

- [ ] **Step 8: Commit** the tests, then the fix.

---

### Task 2: Reject invalid Raft bytes before trusting them (ST-1)

**Files:**
- Modify: `src/distributed/raft_consensus.zig:2419` (`decodeRaftFrame`), `:2613` (`protoToMessage`), `:2986-3065` (`deserializeCommand`)
- Modify: `src/distributed/cluster.zig:2064-2085`
- Test: unit tests beside `test "deserializeCommand: unknown tag fails loud (GAP-0870)"`; find the named step that compiles them, or register `test-audit-st1-raft-decode`

**Interfaces:**
- Produces: `deserializeCommand` returns `error.InvalidData` for an out-of-range `operation`, `mutation_type` or `change_type`.
- Produces: `decodeRaftFrame` returns `error.InvalidClusterToken` before decoding any entry when the frame's token is wrong.

- [ ] **Step 1: Write the failing tests.** An out-of-range enum byte aborts the process today, so the failure is a crash of the test binary:

```zig
test "deserializeCommand: out-of-range enum bytes are refused, not a panic (ST-1)" {
    const bad_mutation = [_]u8{ CMD_TAG_GRAPH_MUTATION, 0, 0, 0, 0, 200, 0 };
    try std.testing.expectError(error.InvalidData, deserializeCommand(&bad_mutation));

    const bad_schema = [_]u8{ CMD_TAG_SCHEMA_CHANGE, 200, 0, 0, 0, 0 };
    try std.testing.expectError(error.InvalidData, deserializeCommand(&bad_schema));

    const bad_config = [_]u8{ CMD_TAG_CONFIG_CHANGE, 200 } ++ [_]u8{0} ** 8 ++ [_]u8{0} ** 4 ++ [_]u8{0};
    try std.testing.expectError(error.InvalidData, deserializeCommand(&bad_config));
}
```

Add a second test: an encoded AppendEntries frame with a wrong token and one malformed entry returns `error.InvalidClusterToken` from `decodeRaftFrame`. Build it with the module's own encoder.

- [ ] **Step 2: Run and record the panic.** Expected: `panic: invalid enum value`.

- [ ] **Step 3: Range-check all three conversions:**

```zig
                .operation = std.enums.fromInt(@FieldType(SchemaChange, "operation"), op_byte) orelse return error.InvalidData,
```
```zig
            const mtype = std.enums.fromInt(@FieldType(GraphMutation, "mutation_type"), payload[pos]) orelse return error.InvalidData;
```
```zig
            const change_type = std.enums.fromInt(@FieldType(ConfigChange, "change_type"), payload[0]) orelse return error.InvalidData;
```

Use the real struct name for the schema change. Confirm the helper exists in Zig 0.16 by compiling.

- [ ] **Step 4: Check the token before decoding entries.** In `decodeRaftFrame`, once the protobuf envelope is decoded and before `protoToMessage`, call `cluster_auth.validateClusterToken(msg.auth_token)` and return `error.InvalidClusterToken` on failure. Keep the check in `applyDecodedRaftFrame`. Do not log the token. If the import would be circular, pass the validator in as a parameter.

- [ ] **Step 5: Trace the other callers.** `protoToMessage` (`:2666`) and entry replay (`:2973`, `:4759`, `:4883`) catch decode errors with a fallback. Establish what each does with `error.InvalidData` for an entry already in the log: an entry that cannot be decoded must never be applied as a different command, nor skipped silently on one node. Report what you find. If a fallback applies it as `.write`, stop and report BLOCKED with the code, because changing replay semantics needs a decision.

- [ ] **Step 6: Run** the new tests and the named steps covering `raft_consensus.zig` that run in process. All pass. Commit the tests, then the fix.

---

### Task 3: Bound time-series work and copy points under the lock (PS-1, PS-5, TSQ-1, TSQ-2)

**Files:**
- Modify: `src/timeseries/timeseries.zig` (`getSeries` near `:625`, `timeBucketAvg` near `:668`, `sampleBy` near `:712`)
- Modify: `src/timeseries/gql_functions.zig` (every `store.getSeries` use: `:84`, `:114`, `:238`, `:313`, `:395`, `:452`, `:614`)
- Modify: `src/eval/ts_call_handlers.zig:107` and `:318`; `src/execution/ts_dispatch.zig:307` and `:345`
- Test: create `tests/test_audit_ps1_timeseries_bounds.zig`; register `test-audit-ps1-timeseries-bounds`

**Interfaces:**
- Produces in `timeseries.zig`: `pub const max_result_rows: usize = 1_000_000;`, `pub const BoundsError = error{ InvalidInterval, TooManyRows, ValueOutOfRange };`, `pub fn stepCount(start_ts: i64, end_ts: i64, width: i64) BoundsError!usize`, and `Store.copyPoints(self: *Store, key: SeriesKey, allocator: std.mem.Allocator) ![]Point`.

- [ ] **Step 1: Write the failing tests** with `runQuery` as in `tests/ts_ingest_roundtrip.zig`. Each of these must return `error.InvalidArgs`, for both the CALL form and the `RETURN timeseries.*` form where both exist:

```zig
const refused = [_][]const u8{
    "CALL geode.ts.bucket_avg(1, 'm', 0, 10, 0)",
    "CALL geode.ts.bucket_avg(1, 'm', 0, 10, -1)",
    "CALL geode.ts.bucket_avg(1, 'm', 0, 9223372036854775807, 1)",
    "CALL geode.ts.sample_by(1, 'm', 0, 0, 10, 'avg')",
    "CALL geode.ts.sample_by(1, 'm', -1, 0, 10, 'avg')",
    "CALL geode.ts.sample_by(1, 'm', 1, 0, 9223372036854775807, 'avg')",
};
```

And these must succeed with correct values, because they are legal but overflow today:
  - `bucket_avg` over `[9223372036854775800, 9223372036854775807)` with width 5 gives two buckets.
  - `sample_by(..., 'sum')` over two points of value 9223372036854775807 returns `error.InvalidArgs` (the sum does not fit an i64), not a crash.
  - `moving_avg`, `rate`, `derivative` and `interpolate` over points at timestamps and values near both i64 limits return without a crash.
  - A read of a series that does not exist returns nothing and adds no entry to `series_cache`.

Add a concurrency case: one thread inserting into a series 20,000 times while another calls `extractF64FromSeries` and `executeFunction(.value_at)` on it, under `std.testing.allocator`.

- [ ] **Step 2: Run and record the failures.** The zero-width case never ends, so bound it: assert on `stepCount(0, 10, 0)` directly in the red run and enable the query form with the fix.

- [ ] **Step 3: Add the bound.**

```zig
/// Rows one query may produce. Width and range come from the client, so the
/// row count is checked before the loop, not discovered by it.
pub const max_result_rows: usize = 1_000_000;

pub const BoundsError = error{ InvalidInterval, TooManyRows, ValueOutOfRange };

/// Steps of `width` needed to cover `[start_ts, end_ts)`.
pub fn stepCount(start_ts: i64, end_ts: i64, width: i64) BoundsError!usize {
    if (width <= 0) return error.InvalidInterval;
    if (end_ts <= start_ts) return 0;
    const span = @as(i128, end_ts) - start_ts;
    const steps = @divTrunc(span + width - 1, width);
    if (steps > max_result_rows) return error.TooManyRows;
    return @intCast(steps);
}
```

In both functions, call it before `queryRangeUnlocked`, then loop `for (0..steps) |i|` with

```zig
            const bucket_start: i64 = @intCast(@as(i128, start_ts) + @as(i128, @intCast(i)) * width);
            const bucket_end: i128 = @as(i128, bucket_start) + width;
```

comparing `@as(i128, points[pt_idx].ts) < bucket_end`. `bucket_start` is below `end_ts`, so it fits. Replace the sum's `@intCast` with `std.math.cast(i64, sum) orelse return error.ValueOutOfRange`; an average of i64 values always fits. Preserve current behaviour for the point at exactly `end_ts`.

- [ ] **Step 4: Copy points under the lock.**

```zig
    /// The points of `key`, oldest first, copied under `store_mutex`. A
    /// `*Series` must not leave the lock: a concurrent insert reallocates its
    /// points. A missing series is empty and is not added to the cache.
    pub fn copyPoints(self: *Store, key: SeriesKey, allocator: std.mem.Allocator) ![]Point {
        self.lockHere();
        defer self.unlockHere();
        return self.queryRangeUnlocked(key, std.math.minInt(i64), std.math.maxInt(i64), allocator);
    }
```

Replace every `getSeries` use in `src/` with it and free the copy. An empty copy takes the branch a missing series took. Once `src/` has no caller, make `getSeries` private or remove it, moving `tests/e2e_timeseries.zig:442` to `copyPoints`. Do the same for the public `getOrCreateSeries` if nothing else calls it. Verify that the engine returns points at negative timestamps from this range; if it does not, report it.

- [ ] **Step 5: Widen the remaining arithmetic** in `gql_functions.zig`: compute timestamp and value differences in i128 before converting to f64 (`interpolate`, `rate`, `derivative`, nearest-neighbour distance). In `moving_avg`, take the step count from `stepCount` over the series' span plus one for the inclusive end, and compute `current_ts`, `lo` and `hi` in i128.

- [ ] **Step 6: Report the right error.** In `ts_dispatch.zig` and `ts_call_handlers.zig`, map `InvalidInterval`, `TooManyRows` and `ValueOutOfRange` to `InvalidArgs` (22023). Keep the existing mapping for everything else, except that `OutOfMemory` must stay `OutOfMemory`.

- [ ] **Step 7: Document the limit** in `docs/TIMESERIES.md`: a positive width is required, and a query that would produce more than 1,000,000 rows is refused with 22023.

- [ ] **Step 8: Run** `test-audit-ps1-timeseries-bounds`, `test-ts-ingest`, `test-ts-durability`, and the step that runs the unit tests in `gql_functions.zig`. All pass. Commit the tests, then the fix.
