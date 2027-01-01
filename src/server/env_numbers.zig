//! The numbers `geode serve` takes from its options, its config file and the
//! environment. One that is malformed or out of range stops the startup (exit
//! 2); it used to leave the default, or to be moved into range, unsaid.

const std = @import("std");

pub const Error = error{InvalidServeOptionValue};

/// The numbers a setting takes.
pub const Range = struct { min: u64 = 0, max: u64 };

const any: Range = .{ .max = std.math.maxInt(u64) };
/// Milliseconds whose nanoseconds fit an i64.
pub const ms_range: Range = .{ .max = std.math.maxInt(i64) / std.time.ns_per_ms };
pub const count_range: Range = .{ .max = std.math.maxInt(u32) };
const mb_range: Range = .{ .max = std.math.maxInt(u64) >> 20 };

const Setting = struct {
    name: [:0]const u8,
    range: Range,
    /// Out of range, the setting takes the nearest value it can (documented),
    /// and says so.
    adjusted: bool = false,
};

// CANARY: REQ=REQ-AUDIT-2026-12-22-ENV-NUMBERS; FEATURE="ServerCli"; ASPECT=EnvironmentNumberRefused; STATUS=TESTED; TEST=tests/test_sonny6442_serve_unknown_options.zig; OWNER=cli; UPDATED=2026-12-23
/// The number variables that have no option. The code that uses one reads it
/// itself and may keep a fallback for callers other than `geode serve`; each is
/// listed in docs/SERVER_FEATURES.md, Appendix B, with the same range.
const settings = [_]Setting{
    // Network.
    .{ .name = "GEODE_METRICS_PORT", .range = .{ .min = 1, .max = std.math.maxInt(u16) } },
    .{ .name = "GEODE_QUIC_POLL_WORKERS", .range = .{ .min = 1, .max = 64 } },
    .{ .name = "GEODE_QUIC_STREAM_WORKERS", .range = .{ .min = 2, .max = 64 } },
    .{ .name = "GEODE_QUIC_STREAM_QUEUE_CAPACITY", .range = .{ .min = 64, .max = 65536 } },
    .{ .name = "GEODE_QUIC_STREAM_IDLE_REAP_MS", .range = .{ .max = 3_600_000 } },
    .{ .name = "GEODE_QUIC_ACCEPTOR_WORKERS", .range = .{ .min = 2, .max = 64 } },
    .{ .name = "GEODE_QUIC_CONNECTION_WORKERS", .range = .{ .min = 2, .max = 64 } },
    .{ .name = "GEODE_QUIC_CONNECTION_ADMISSION_THREADS", .range = .{ .min = 2, .max = 4096 } },
    .{ .name = "GEODE_QUIC_ADMISSION_STACK_MB", .range = .{ .min = 8, .max = 512 * 1024 * 1024 }, .adjusted = true },
    .{ .name = "GEODE_QUIC_MAX_GLOBAL_STREAM_THREADS", .range = .{ .min = 1, .max = 65536 } },
    .{ .name = "GEODE_QUIC_DETACHED_FIRST_STREAM_THREADS", .range = .{ .min = 1, .max = 65536 } },
    .{ .name = "GEODE_QUIC_COOPERATIVE_FIRST_STREAM_WORKERS", .range = .{ .min = 1, .max = 512 }, .adjusted = true },
    .{ .name = "GEODE_QUIC_MUTATION_ADMISSION_CAP", .range = .{ .min = 1, .max = 512 } },
    .{ .name = "GEODE_QUIC_STALL_CANCEL_MS", .range = .{ .min = 1_000, .max = 3_600_000 }, .adjusted = true },
    .{ .name = "GEODE_QUIC_HELLO_READ_TIMEOUT_MS", .range = .{ .min = 1, .max = ms_range.max } },
    .{ .name = "GEODE_QUIC_DESTROY_BATCH", .range = .{ .max = 1_000_000 } },
    .{ .name = "GEODE_QUIC_DRAIN_PACKETS", .range = .{ .max = 1_000_000 } },
    .{ .name = "GEODE_QUIC_INITIAL_BUDGET", .range = .{ .max = 1_000_000 } },
    .{ .name = "GEODE_QUIC_PARALLEL_WORKERS", .range = .{ .max = 64 } },
    .{ .name = "GEODE_QUIC_PARALLEL_QUEUE_CAPACITY", .range = .{ .min = 64, .max = count_range.max } },
    .{ .name = "GEODE_ACCEPTOR_WATCHDOG_RX_BYTES", .range = .{ .min = 1, .max = any.max } },
    .{ .name = "GEODE_ACCEPTOR_WATCHDOG_DEADLINE_MS", .range = .{ .min = 1_000, .max = 600_000 }, .adjusted = true },
    .{ .name = "GEODE_LSP_LOGIN_TIMEOUT_MS", .range = .{ .min = 100, .max = 3_600_000 } },
    .{ .name = "GEODE_LSP_IDLE_TIMEOUT_MS", .range = ms_range },
    .{ .name = "GEODE_LSP_MAX_LOGINS", .range = .{ .min = 1, .max = 1024 } },
    .{ .name = "GEODE_LSP_MAX_SESSIONS", .range = .{ .min = 1, .max = 4096 } },
    .{ .name = "GEODE_LSP_MAX_SESSIONS_PER_USER", .range = .{ .min = 1, .max = 4096 } },
    // Startup and shutdown.
    .{ .name = "GEODE_DATA_DIR_LOCK_TIMEOUT_MS", .range = .{ .max = 600_000 } },
    .{ .name = "GEODE_SHUTDOWN_DRAIN_TIMEOUT_MS", .range = .{ .max = 86_400_000 } },
    .{ .name = "GEODE_CLEAN_SHUTDOWN_FLUSH_TIMEOUT_MS", .range = .{ .min = 5_000, .max = 86_400_000 } },
    // Queries.
    .{ .name = "GEODE_SCAN_QUERY_TIMEOUT_MS", .range = ms_range },
    .{ .name = "GEODE_SCAN_SNAPSHOT_MAX_BYTES", .range = .{ .min = 1, .max = any.max } },
    .{ .name = "GEODE_SCAN_CURSOR_IDLE_SECONDS", .range = .{ .min = 1, .max = std.math.maxInt(i64) / std.time.ns_per_s } },
    .{ .name = "GEODE_SCAN_CURSORS_PER_USER", .range = .{ .min = 1, .max = count_range.max } },
    .{ .name = "GEODE_SCAN_CURSORS_PER_GRAPH", .range = .{ .min = 1, .max = count_range.max } },
    .{ .name = "GEODE_GRAPH_WRITE_LOCK_TIMEOUT_MS", .range = ms_range },
    .{ .name = "GEODE_INLINE_RESULTS_MAX_ROWS", .range = count_range },
    .{ .name = "GEODE_MATCH_MAX_RESULTS", .range = .{ .min = 1, .max = any.max } },
    .{ .name = "GEODE_MATCH_MAX_FRONTIER", .range = .{ .min = 1, .max = any.max } },
    .{ .name = "GEODE_READ_EXECUTOR_BUDGET_MB", .range = mb_range },
    .{ .name = "GEODE_WRITE_EXECUTOR_BUDGET_MB", .range = mb_range },
    .{ .name = "GEODE_USER_MEMORY_MB", .range = mb_range },
    .{ .name = "GEODE_AST_CACHE_SIZE", .range = count_range },
    .{ .name = "GEODE_AST_CACHE_BYTES", .range = any },
    .{ .name = "GEODE_PLAN_CACHE_SIZE", .range = count_range },
    // Storage.
    .{ .name = "GEODE_BUFFER_POOL_PAGES", .range = .{ .min = 1, .max = count_range.max } },
    .{ .name = "GEODE_NODE_CACHE_ENTRIES", .range = any },
    .{ .name = "GEODE_ADJ_CACHE_ENTRIES", .range = any },
    .{ .name = "GEODE_EDGE_CACHE_ENTRIES", .range = any },
    .{ .name = "GEODE_CHECKPOINT_OPS", .range = any },
    .{ .name = "GEODE_CHECKPOINT_INTERVAL_MS", .range = ms_range },
    .{ .name = "GEODE_CHECKPOINT_MAX_PENDING", .range = any },
    .{ .name = "GEODE_GROUP_COMMIT_COALESCE_US", .range = .{ .max = 5_000 }, .adjusted = true },
    .{ .name = "GEODE_GROUP_COMMIT_ACTIVE_SHARDS", .range = .{ .min = 1, .max = 16 } },
    .{ .name = "GEODE_HYDRATION_SCAN_WORKERS", .range = .{ .min = 1, .max = 16 } },
    .{ .name = "GEODE_HYDRATION_MERGE_WORKERS", .range = .{ .min = 1, .max = count_range.max } },
    .{ .name = "GEODE_HYDRATION_INFLIGHT_SHARDS", .range = .{ .min = 1, .max = count_range.max } },
    .{ .name = "GEODE_TS_RETENTION_DAYS", .range = .{ .max = std.math.maxInt(i64) / std.time.ms_per_day } },
    // Change data capture.
    .{ .name = "GEODE_CDC_STREAM_RETAIN", .range = .{ .min = 1, .max = count_range.max } },
    .{ .name = "GEODE_CDC_MALFORMED_SNAPSHOT_INTERVAL", .range = .{ .min = 1, .max = 10_000 } },
    // Users.
    .{ .name = "GEODE_AUTH_CACHE_SIZE", .range = count_range },
    .{ .name = "GEODE_PASSWORD_MIN_LENGTH", .range = .{ .min = 20, .max = 256 }, .adjusted = true },
    .{ .name = "GEODE_PASSWORD_MIN_WORDS", .range = .{ .min = 2, .max = 128 }, .adjusted = true },
    // Cluster.
    .{ .name = "GEODE_RAFT_SNAPSHOT_ENTRIES", .range = any },
    .{ .name = "GEODE_RAFT_SNAPSHOT_BYTES", .range = any },
    .{ .name = "GEODE_RAFT_DEAD_CONN_REAP_MS", .range = ms_range },
    .{ .name = "GEODE_CLUSTER_INBOUND_IDLE_MS", .range = .{ .min = 1, .max = ms_range.max } },
    // Fault injection for tests.
    .{ .name = "GEODE_TEST_RAFT_DROP_SNAPSHOT_CHUNKS", .range = .{ .max = 1_000_000 } },
    .{ .name = "GEODE_TEST_AUTH_KDF_FAULT_COUNT", .range = .{ .max = 1_000_000 } },
    .{ .name = "GEODE_TEST_SCAN_FAULT_AFTER", .range = .{ .max = 1_000_000 } },
    .{ .name = "GEODE_TEST_CHECKPOINT_STEP_MS", .range = .{ .max = 60_000 } },
    .{ .name = "GEODE_TEST_READ_STALL_MS", .range = .{ .max = 86_400_000 } },
    .{ .name = "GEODE_TEST_STATEMENT_STALL_MS", .range = .{ .max = 86_400_000 } },
    .{ .name = "GEODE_TEST_STATEMENT_KILL_AFTER", .range = .{ .max = 1_000_000 } },
    .{ .name = "GEODE_TEST_SHUTDOWN_FLUSH_STALL_MS", .range = .{ .max = 86_400_000 } },
};

/// The value of `name`; null when it is unset or blank.
fn get(name: [:0]const u8) ?[]const u8 {
    const text = std.mem.span(std.c.getenv(name) orelse return null);
    return if (std.mem.trim(u8, text, " \t\r\n").len == 0) null else text;
}

/// The number of `setting`: an option, a config file key or a variable.
pub fn number(comptime T: type, range: Range, setting: []const u8, value: []const u8) Error!T {
    if (std.fmt.parseUnsigned(T, value, 10)) |n| {
        if (n >= range.min and n <= range.max) return n;
    } else |_| {} // error-policy: A — refused right below.
    std.debug.print("Error: geode serve: '{s}' takes a whole number without a unit, {d} to {d}, not '{s}' (see geode serve --help)\n", .{ setting, range.min, range.max, value });
    if (std.mem.startsWith(u8, value, "tcp://")) {
        std.debug.print("Kubernetes set it: a service of that name in the pod's namespace gives every pod <NAME>_PORT=tcp://<address>:<port>. Set enableServiceLinks: false in the pod spec, or give '{s}' a value there.\n", .{setting});
    }
    return error.InvalidServeOptionValue;
}

/// `number` for the variable behind an option.
pub fn env(comptime T: type, range: Range, name: [:0]const u8) Error!?T {
    const text = get(name) orelse return null;
    return try number(T, range, name, std.mem.trim(u8, text, " \t\r\n"));
}

/// Refuses the first variable of `settings` that is not a number in its range.
pub fn check() Error!void {
    for (settings) |s| {
        // Not trimmed: not every reader does.
        const text = get(s.name) orelse continue;
        if (s.adjusted) if (std.fmt.parseUnsigned(u64, text, 10)) |n| {
            const used = std.math.clamp(n, s.range.min, s.range.max);
            if (used != n) std.debug.print("Warning: geode serve: '{s}' is {d}, outside {d} to {d}: {d} is used\n", .{ s.name, n, s.range.min, s.range.max, used });
            continue;
        } else |_| {}; // error-policy: A — `number` refuses it.
        _ = try number(u64, s.range, s.name, text);
    }
    try checkCdcRatios();
}

/// The shares of malformed records at which change data capture warns and
/// stops.
fn checkCdcRatios() Error!void {
    const warn = try ratio("GEODE_CDC_MALFORMED_WARN_PCT") orelse 0.05;
    const abort = try ratio("GEODE_CDC_MALFORMED_ABORT_PCT") orelse 0.5;
    if (abort > warn) return;
    std.debug.print("Error: geode serve: 'GEODE_CDC_MALFORMED_ABORT_PCT' must be above 'GEODE_CDC_MALFORMED_WARN_PCT', {d}, not {d}\n", .{ warn, abort });
    return error.InvalidServeOptionValue;
}

fn ratio(name: [:0]const u8) Error!?f64 {
    const text = get(name) orelse return null;
    if (std.fmt.parseFloat(f64, text)) |r| {
        if (r > 0 and r < 1) return r;
    } else |_| {} // error-policy: A — refused right below.
    std.debug.print("Error: geode serve: '{s}' takes a number above 0 and below 1, not '{s}'\n", .{ name, text });
    return error.InvalidServeOptionValue;
}
