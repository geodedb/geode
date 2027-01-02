// CANARY: REQ=REQ-SONNY-6442-SERVE-UNKNOWN-OPTION; FEATURE="ServerCli"; ASPECT=UnknownOptionRefused; STATUS=TESTED; TEST=tests/test_sonny6442_serve_unknown_options.zig; OWNER=cli; UPDATED=2026-11-12
//
// SONNY-6442 (4): `geode serve` silently ignored any option it did not know
// (src/server/cli_args.zig), so a misspelt `--data-dri /srv/geode` or a
// removed flag started a server with the defaults instead. `geode backup
// create` / `geode restore` already refuse unknown options (exit 2).
//
// The contract:
//   - an unknown option, a stray positional argument, or a known option
//     given without its value is refused by the parser
//     (error.UnknownServeOption / error.MissingArgument);
//   - every option `geode serve --help` documents still parses;
//   - the built `geode serve` with an unknown option exits 2, names the
//     option, and never starts listening.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const cli_args = @import("cli_args");
const options = @import("sonny6442_serve_options");
const geode_test_bin = @import("geode_test_bin");
const test_scratch = @import("test_scratch.zig");
const test_ports = @import("test_ports.zig");

const linux = std.os.linux;
const posix = std.posix;

fn fsIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn parse(argv: []const []const u8) !void {
    var cfg = (try cli_args.parseArgsFromSlice(testing.allocator, argv)) orelse return;
    cfg.deinit(testing.allocator);
}

test "SONNY-6442 (4) the serve parser refuses an unknown option, a positional argument and a value option without its value" {
    try testing.expectError(error.UnknownServeOption, parse(&.{ "geode", "serve", "--data-dri", "/tmp/x" }));
    try testing.expectError(error.UnknownServeOption, parse(&.{ "geode", "serve", "--gpu-acceleration" }));
    try testing.expectError(error.UnknownServeOption, parse(&.{ "geode", "serve", "--listen", "127.0.0.1:0", "--insecure" }));
    try testing.expectError(error.UnknownServeOption, parse(&.{ "geode", "serve", "stray" }));
    try testing.expectError(error.UnknownServeOption, parse(&.{ "geode", "--bogus" }));
    try testing.expectError(error.MissingArgument, parse(&.{ "geode", "serve", "--data-dir" }));
    try testing.expectError(error.MissingArgument, parse(&.{ "geode", "serve", "--listen" }));
    try testing.expectError(error.MissingArgument, parse(&.{ "geode", "serve", "--peers" }));
}

// CANARY: REQ=REQ-AUDIT-2026-12-22-OPTION-NUMBERS; FEATURE="ServerCli"; ASPECT=MalformedNumberRefused; STATUS=TESTED; TEST=tests/test_sonny6442_serve_unknown_options.zig; OWNER=cli; UPDATED=2026-12-23
/// The options that take a number: config file key, environment variable, and
/// the smallest and largest value.
const Number = struct {
    flag: []const u8,
    key: ?[]const u8 = null,
    env: ?[:0]const u8 = null,
    field: ?[]const u8,
    min: u64 = 0,
    max: u64 = max_ms,
};
/// In nanoseconds the largest i64.
const max_ms: u64 = 9_223_372_036_854;
const max_u32: u64 = std.math.maxInt(u32);
const numbers = [_]Number{
    .{ .flag = "--idle-timeout", .key = "idle_timeout", .field = "idle_timeout_ms", .max = max_u32 },
    .{ .flag = "--idle-in-transaction-timeout", .key = "idle_in_transaction_timeout", .field = "grpc_idle_in_transaction_timeout_ms" },
    .{ .flag = "--transaction-timeout", .key = "transaction_timeout", .field = "transaction_timeout_ms" },
    .{ .flag = "--grpc-session-idle-timeout", .key = "grpc_session_idle_timeout", .field = "grpc_session_idle_timeout_ms" },
    .{ .flag = "--grpc-max-sessions-per-principal", .key = "grpc_max_sessions_per_principal", .field = "grpc_max_sessions_per_principal", .max = max_u32 },
    .{ .flag = "--persist-interval", .key = "persist_interval", .field = "persist_interval_ms" },
    .{ .flag = "--max-connections", .env = "GEODE_QUIC_MAX_CONNECTIONS", .field = "max_connections", .max = max_u32 },
    .{ .flag = "--cluster-port", .field = "cluster_port", .min = 1, .max = 65535 },
    .{ .flag = "--auth-lockout-attempts", .env = "GEODE_AUTH_RATE_MAX_ATTEMPTS", .field = "auth_lockout_attempts", .min = 1, .max = max_u32 },
    .{ .flag = "--auth-lockout-secs", .env = "GEODE_AUTH_RATE_LOCKOUT_SECS", .field = "auth_lockout_secs", .min = 1, .max = 86400 },
    .{ .flag = "--auth-lockout-ip-attempts", .env = "GEODE_AUTH_RATE_IP_MAX_ATTEMPTS", .field = "auth_lockout_ip_attempts", .min = 11, .max = max_u32 },
    // Read again by server/main.zig: no field.
    .{ .flag = "--lsp-port", .env = "GEODE_LSP_PORT", .field = null, .max = 65535 },
};

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

inline fn print(comptime n: u64) []const u8 {
    return std.fmt.comptimePrint("{d}", .{n});
}

inline fn below(comptime min: u64) []const u8 {
    return if (min == 0) "-1" else print(min - 1);
}

/// Is a server with this option (or none) refused for a number?
fn refused(a: std.mem.Allocator, flag: ?[]const u8, value: []const u8) bool {
    const f = flag orelse {
        parse(&.{ "geode", "serve" }) catch |err| return isNumberError(err);
        return false;
    };
    if (std.mem.eql(u8, f, "--lsp-port")) {
        const arg = std.fmt.allocPrint(a, "{s}={s}", .{ f, value }) catch unreachable;
        defer a.free(arg);
        parse(&.{ "geode", "serve", arg }) catch |err| return isNumberError(err);
    } else parse(&.{ "geode", "serve", f, value }) catch |err| return isNumberError(err);
    return false;
}

fn isNumberError(err: anyerror) bool {
    if (std.mem.eql(u8, @errorName(err), "InvalidServeOptionValue")) return true;
    std.debug.panic("another error: {s}", .{@errorName(err)});
}

test "a timeout or limit that is not a number in its range is refused, from the command line, the environment and the config file, and a number is taken" {
    const a = testing.allocator;
    var dir = try test_scratch.ScratchDir.create("serve-numbers");
    defer dir.remove();
    var bad: usize = 0;
    @setEvalBranchQuota(100_000);
    inline for (numbers) |n| {
        for ([_][]const u8{ "10s", "-5", "", "1.5", "99999999999999999999999", below(n.min), print(n.max + 1) }) |v| {
            if (refused(a, n.flag, v)) continue;
            std.debug.print("{s} '{s}' was taken\n", .{ n.flag, v });
            bad += 1;
        }
        inline for (.{ n.min, n.max }) |v| {
            if (n.field) |field| {
                var cfg = (try cli_args.parseArgsFromSlice(a, &.{ "geode", "serve", n.flag, print(v) })).?;
                defer cfg.deinit(a);
                try testing.expectEqual(@as(@TypeOf(@field(cfg, field)), v), @field(cfg, field));
            } else try testing.expect(!refused(a, n.flag, print(v)));
        }
        if (n.env) |env| {
            const was = std.c.getenv(env);
            defer _ = if (was) |w| setenv(env, w, 1) else unsetenv(env);
            // The option wins; an empty variable counts as none.
            for ([_][]const u8{ "10s", "-5", print(n.max + 1), print(n.max), "" }, 0..) |v, i| {
                const z = try a.dupeZ(u8, v);
                defer a.free(z);
                _ = setenv(env, z, 1);
                const got = refused(a, null, "");
                if (got != (i < 3) or refused(a, n.flag, print(n.max))) {
                    std.debug.print("{s}='{s}': refused is {}\n", .{ env, v, got });
                    bad += 1;
                }
            }
        }
        if (n.key) |key| {
            // A quoted value, and a plain number.
            for ([_][]const u8{ "\"10s\"", "\"-5\"", "-5", "true", "\"1234\"", "1234", print(n.max + 1) }, 0..) |v, i| {
                const path = try std.fmt.allocPrint(a, "{s}/{s}{d}.toml", .{ dir.path(), key, i });
                defer a.free(path);
                const text = try std.fmt.allocPrint(a, "{s} = {s}\n", .{ key, v });
                defer a.free(text);
                try std.Io.Dir.cwd().writeFile(fsIo(), .{ .sub_path = path, .data = text });
                const want_refused = i < 4 or i == 6;
                var taken = false;
                if (cli_args.parseArgsFromSlice(a, &.{ "geode", "serve", "--config", path })) |got| {
                    var cfg = got.?;
                    defer cfg.deinit(a);
                    taken = @field(cfg, n.field.?) == 1234;
                    if (!want_refused and taken) continue;
                } else |err| {
                    if (!std.mem.eql(u8, @errorName(err), "InvalidServeOptionValue")) return err;
                    if (want_refused) continue;
                }
                std.debug.print("config {s} = {s}: refused must be {}\n", .{ key, v, want_refused });
                bad += 1;
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

test "the ceiling of failed logins per address must be above the limit per user" {
    const ip = "--auth-lockout-ip-attempts";
    for ([_]struct { []const []const u8, bool }{
        .{ &.{ "geode", "serve", "--auth-lockout-attempts", "50", ip, "50" }, true },
        .{ &.{ "geode", "serve", ip, "20", "--auth-lockout-attempts", "50" }, true },
        .{ &.{ "geode", "serve", "--auth-lockout-attempts", "50", ip, "51" }, false },
        .{ &.{ "geode", "serve", "--auth-lockout-attempts", "50" }, false },
    }) |case| {
        const argv, const want = case;
        const got = if (parse(argv)) |_| false else |err| isNumberError(err);
        if (got != want) std.debug.print("{s} {s}: refused is {}\n", .{ argv[3], argv[argv.len - 1], got });
        try testing.expectEqual(want, got);
    }
}

test "geode serve runs with every timeout and limit at the maximum" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    @setEvalBranchQuota(100_000);
    inline for (numbers) |n| {
        if (n.field != null and !std.mem.eql(u8, n.flag, "--cluster-port") and !std.mem.eql(u8, n.flag, "--auth-lockout-attempts")) try argv.appendSlice(testing.allocator, &.{ n.flag, print(n.max) });
    }
    const r = try runServe(argv.items);
    defer testing.allocator.free(r.text);
    if (!r.started) std.debug.print("exit={?d}\n{s}\n", .{ r.code, r.text });
    try testing.expect(r.started);
}

test "geode serve with a malformed timeout exits 2 and names the option and the value" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const r = try runServe(&.{ "--transaction-timeout", "10s" });
    defer testing.allocator.free(r.text);
    try testing.expect(!r.started);
    try testing.expectEqual(@as(?u8, 2), r.code);
    try testing.expect(std.mem.indexOf(u8, r.text, "'--transaction-timeout'") != null);
    try testing.expect(std.mem.indexOf(u8, r.text, "'10s'") != null);
}

// CANARY: REQ=REQ-AUDIT-2026-12-22-ENV-NUMBERS; FEATURE="ServerCli"; ASPECT=EnvironmentNumberRefused; STATUS=TESTED; TEST=tests/test_sonny6442_serve_unknown_options.zig; OWNER=cli; UPDATED=2026-12-23
/// A row of the number variables in docs/SERVER_FEATURES.md, Appendix B:
/// | `NAME` | default | MIN to MAX | meaning |, with "MIN to MAX, adjusted"
/// for one that takes the nearest value.
const Documented = struct { name: []const u8, min: u64, max: u64, adjusted: bool };

fn readRepo(path: []const u8) ![]u8 {
    const full = try std.fs.path.join(testing.allocator, &.{ options.repo_root, path });
    defer testing.allocator.free(full);
    return std.Io.Dir.cwd().readFileAlloc(fsIo(), full, testing.allocator, .limited(16 << 20));
}

fn documentedNumbers(doc: []const u8, out: *std.ArrayListUnmanaged(Documented)) !void {
    const start = std.mem.indexOf(u8, doc, "### Number Variables\n") orelse return error.NoNumberVariables;
    const end = std.mem.indexOfPos(u8, doc, start + 4, "\n### ") orelse doc.len;
    var lines = std.mem.splitScalar(u8, doc[start..end], '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "| `GEODE_")) continue;
        var cells = std.mem.splitScalar(u8, line, '|');
        _ = cells.next();
        const name = std.mem.trim(u8, cells.next().?, " `");
        _ = cells.next();
        const range = std.mem.trim(u8, cells.next().?, " ");
        const to = std.mem.indexOf(u8, range, " to ") orelse continue; // a ratio
        const max = range[to + 4 ..];
        const comma = std.mem.indexOfScalar(u8, max, ',') orelse max.len;
        try out.append(testing.allocator, .{
            .name = name,
            .min = try std.fmt.parseUnsigned(u64, range[0..to], 10),
            .max = try std.fmt.parseUnsigned(u64, max[0..comma], 10),
            .adjusted = std.mem.eql(u8, max[comma..], ", adjusted"),
        });
    }
}

/// Is a server with `name` set to `value` refused for a number?
fn envRefused(a: std.mem.Allocator, name: []const u8, value: []const u8) !bool {
    const n = try a.dupeZ(u8, name);
    defer a.free(n);
    const v = try a.dupeZ(u8, value);
    defer a.free(v);
    const was = std.c.getenv(n);
    const old: ?[:0]u8 = if (was) |w| try a.dupeZ(u8, std.mem.span(w)) else null;
    defer if (old) |o| a.free(o);
    _ = setenv(n, v, 1);
    defer _ = if (old) |o| setenv(n, o, 1) else unsetenv(n);
    return refused(a, null, "");
}

test "a number variable that is malformed or out of the range its documentation gives is refused, and one in range is taken" {
    const a = testing.allocator;
    const doc = try readRepo("docs/SERVER_FEATURES.md");
    defer a.free(doc);
    var rows: std.ArrayListUnmanaged(Documented) = .empty;
    defer rows.deinit(a);
    try documentedNumbers(doc, &rows);
    try testing.expect(rows.items.len > 50);
    var bad: usize = 0;
    for (rows.items) |r| {
        var buf: [4][24]u8 = undefined;
        const Case = struct { value: []const u8, refuse: bool };
        const below_min = if (r.min == 0) "-1" else try std.fmt.bufPrint(&buf[0], "{d}", .{r.min - 1});
        const above_max = try std.fmt.bufPrint(&buf[1], "{d}", .{@as(u128, r.max) + 1});
        for ([_]Case{
            .{ .value = "10s", .refuse = true },
            .{ .value = "-5", .refuse = true },
            .{ .value = "1.5", .refuse = true },
            .{ .value = "99999999999999999999999", .refuse = true },
            .{ .value = below_min, .refuse = !r.adjusted or r.min == 0 },
            .{ .value = above_max, .refuse = !r.adjusted },
            .{ .value = try std.fmt.bufPrint(&buf[2], "{d}", .{r.min}), .refuse = false },
            .{ .value = try std.fmt.bufPrint(&buf[3], "{d}", .{r.max}), .refuse = false },
            .{ .value = "", .refuse = false },
        }) |c| {
            if (try envRefused(a, r.name, c.value) == c.refuse) continue;
            std.debug.print("{s}='{s}': refused is {}\n", .{ r.name, c.value, !c.refuse });
            bad += 1;
        }
    }
    for ([_][2][]const u8{
        .{ "GEODE_CDC_MALFORMED_WARN_PCT", "5%" },
        .{ "GEODE_CDC_MALFORMED_WARN_PCT", "0" },
        .{ "GEODE_CDC_MALFORMED_WARN_PCT", "nan" },
        .{ "GEODE_CDC_MALFORMED_ABORT_PCT", "1" },
        .{ "GEODE_CDC_MALFORMED_ABORT_PCT", "0.01" }, // not above the 0.05 that warns
    }) |v| if (!try envRefused(a, v[0], v[1])) {
        std.debug.print("{s}='{s}' was taken\n", .{ v[0], v[1] });
        bad += 1;
    };
    if (try envRefused(a, "GEODE_CDC_MALFORMED_WARN_PCT", "0.2")) bad += 1;
    try testing.expectEqual(@as(usize, 0), bad);
}

test "every variable the server reads as a number is documented as one" {
    const a = testing.allocator;
    const doc = try readRepo("docs/SERVER_FEATURES.md");
    defer a.free(doc);
    var rows: std.ArrayListUnmanaged(Documented) = .empty;
    defer rows.deinit(a);
    try documentedNumbers(doc, &rows);
    var bad: usize = 0;
    var seen: usize = 0;
    for ([_][]const u8{ "src/server/main.zig", "src/graph_store.zig", "src/transport/quic_parallel_serial.zig", "src/distributed/raft_consensus.zig" }) |path| {
        const src = try readRepo(path);
        defer a.free(src);
        for ([_][]const u8{ "envUsize(", "envU64(" }) |call| {
            var at: usize = 0;
            while (std.mem.indexOfPos(u8, src, at, call)) |i| {
                at = i + call.len;
                const args = src[at..@min(src.len, at + 120)];
                const q = std.mem.indexOf(u8, args, "\"GEODE_") orelse continue;
                if (std.mem.indexOfAny(u8, args[0..q], ");{") != null) continue;
                const name = std.mem.sliceTo(args[q + 1 ..], '"');
                seen += 1;
                // GEODE_QUIC_MAX_CONNECTIONS is --max-connections; the
                // GEODE_TEST_ ones inject faults and are refused too, but are
                // not documented.
                var found = std.mem.eql(u8, name, "GEODE_QUIC_MAX_CONNECTIONS") or
                    (std.mem.startsWith(u8, name, "GEODE_TEST_") and try envRefused(a, name, "10s"));
                for (rows.items) |r| found = found or std.mem.eql(u8, r.name, name);
                if (found) continue;
                std.debug.print("{s} reads {s}, which has no row\n", .{ path, name });
                bad += 1;
            }
        }
    }
    try testing.expect(seen > 25);
    try testing.expectEqual(@as(usize, 0), bad);
}

test "geode serve with a malformed number variable exits 2 and names it, and says which value it uses for one it adjusts" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // The second is read only at shutdown.
    for ([_][2][]const u8{ .{ "GEODE_METRICS_PORT", "909O" }, .{ "GEODE_CLEAN_SHUTDOWN_FLUSH_TIMEOUT_MS", "30m" } }) |v| {
        const r = try runServeEnv(&.{}, &.{v});
        defer testing.allocator.free(r.text);
        if (r.code != 2) std.debug.print("{s}={s}: exit={?d} started={}\n", .{ v[0], v[1], r.code, r.started });
        try testing.expectEqual(@as(?u8, 2), r.code);
        try testing.expect(std.mem.indexOf(u8, r.text, v[0]) != null);
        try testing.expect(std.mem.indexOf(u8, r.text, v[1]) != null);
    }
    const r = try runServeEnv(&.{ "--persist-interval", "5" }, &.{.{ "GEODE_QUIC_STALL_CANCEL_MS", "10" }});
    defer testing.allocator.free(r.text);
    try testing.expect(r.started);
    try testing.expect(std.mem.indexOf(u8, r.text, "'GEODE_QUIC_STALL_CANCEL_MS' is 10, outside 1000 to 3600000: 1000 is used") != null);
    try testing.expect(std.mem.indexOf(u8, r.text, "'--persist-interval' is 5, below 100: 100 is used") != null);
}

/// Every option `geode serve --help` lists, with a value where it takes one.
/// (SONNY-6836: listen ports are 0; only the parser sees them, and the
/// SONNY-6332 check flags literal listen ports in a file that spawns geode.)
const documented = [_]struct { flag: []const u8, argv: []const []const u8 }{
    .{ .flag = "--listen", .argv = &.{ "--listen", "127.0.0.1:0" } },
    .{ .flag = "--listen-grpc", .argv = &.{ "--listen-grpc", "127.0.0.1:0" } },
    .{ .flag = "--lsp-port", .argv = &.{"--lsp-port=0"} },
    .{ .flag = "--lsp-bind-all", .argv = &.{"--lsp-bind-all"} },
    .{ .flag = "--cert", .argv = &.{ "--cert", "/tls/tls.crt" } },
    .{ .flag = "--key", .argv = &.{ "--key", "/tls/tls.key" } },
    .{ .flag = "--data_dir", .argv = &.{ "--data_dir", "/srv/geode" } },
    .{ .flag = "--data-dir", .argv = &.{ "--data-dir", "/srv/geode" } },
    .{ .flag = "--order-keys", .argv = &.{ "--order-keys", "expr" } },
    .{ .flag = "--log-level", .argv = &.{ "--log-level", "warn" } },
    .{ .flag = "--idle-timeout", .argv = &.{ "--idle-timeout", "1000" } },
    .{ .flag = "--idle-in-transaction-timeout", .argv = &.{ "--idle-in-transaction-timeout", "1000" } },
    .{ .flag = "--transaction-timeout", .argv = &.{ "--transaction-timeout", "1000" } },
    .{ .flag = "--grpc-session-idle-timeout", .argv = &.{ "--grpc-session-idle-timeout", "1000" } },
    .{ .flag = "--grpc-max-sessions-per-principal", .argv = &.{ "--grpc-max-sessions-per-principal", "8" } },
    .{ .flag = "--max-connections", .argv = &.{ "--max-connections", "10" } },
    .{ .flag = "--persist-interval", .argv = &.{ "--persist-interval", "100" } },
    .{ .flag = "--cluster-port", .argv = &.{ "--cluster-port", "8300" } },
    .{ .flag = "--peers", .argv = &.{ "--peers", "a:1,b:2" } },
    .{ .flag = "--insecure-allow-all", .argv = &.{"--insecure-allow-all"} },
    .{ .flag = "--strict-tenancy", .argv = &.{"--strict-tenancy"} },
    .{ .flag = "--require-capability-profile", .argv = &.{ "--require-capability-profile", "/etc/geode/profile.json" } },
    .{ .flag = "--auth-lockout-attempts", .argv = &.{ "--auth-lockout-attempts", "5" } },
    .{ .flag = "--auth-lockout-secs", .argv = &.{ "--auth-lockout-secs", "60" } },
    .{ .flag = "--auth-lockout-ip-attempts", .argv = &.{ "--auth-lockout-ip-attempts", "50" } },
    // `--config` (it loads the file) and `--help` (it prints) are covered
    // by test-capability-gate and the help path; listed so the scan below
    // accounts for them.
    .{ .flag = "--config", .argv = &.{} },
    .{ .flag = "--help", .argv = &.{} },
};

test "SONNY-6442 (4) every option geode serve --help documents still parses" {
    for (documented) |d| {
        if (d.argv.len == 0) continue;
        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(testing.allocator);
        try argv.appendSlice(testing.allocator, &.{ "geode", "serve" });
        try argv.appendSlice(testing.allocator, d.argv);
        parse(argv.items) catch |err| {
            std.debug.print("SONNY-6442 (4): documented option {s} does not parse: {s}\n", .{ d.flag, @errorName(err) });
            return err;
        };
    }
    // `--name=value` spellings, and every documented option together.
    try parse(&.{ "geode", "serve", "--listen=127.0.0.1:3141", "--data-dir=/srv/geode", "--log-level=info", "--cert=/a.crt", "--key=/a.key" });
    // Compatibility no-ops stay accepted.
    try parse(&.{ "geode", "serve", "--enable-auth", "--enable-fle", "--enable-tde", "--tde-provider", "default" });
}

test "SONNY-6442 (4) the documented-option table matches geode serve --help" {
    const path = try std.fs.path.join(testing.allocator, &.{ options.repo_root, "src/server/cli_args.zig" });
    defer testing.allocator.free(path);
    const src = try std.Io.Dir.cwd().readFileAlloc(fsIo(), path, testing.allocator, .limited(4 << 20));
    defer testing.allocator.free(src);
    const start = std.mem.indexOf(u8, src, "pub fn printHelp() void {") orelse return error.PrintHelpMissing;
    const end = std.mem.indexOfPos(u8, src, start, "\n}\n") orelse return error.PrintHelpMissing;
    var lines = std.mem.splitScalar(u8, src[start..end], '\n');
    var bad: usize = 0;
    while (lines.next()) |line| {
        const at = std.mem.indexOf(u8, line, "print(\"  -") orelse continue;
        const text = line[at + "print(\"  ".len ..];
        var words = std.mem.tokenizeAny(u8, text, " ,");
        while (words.next()) |w| {
            if (!std.mem.startsWith(u8, w, "--")) break;
            const flag = w[0 .. std.mem.indexOfScalar(u8, w, '=') orelse w.len];
            var found = false;
            for (documented) |d| found = found or std.mem.eql(u8, d.flag, flag);
            if (!found) {
                std.debug.print("SONNY-6442 (4): geode serve --help documents {s}, which this test does not parse\n", .{flag});
                bad += 1;
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

const Run = struct { code: ?u8, started: bool, text: []u8 };

/// Run the built `geode serve` with `extra` arguments; a server still running
/// after 30 s is stopped and reported as `started`.
fn runServe(extra: []const []const u8) !Run {
    return runServeEnv(extra, &.{});
}

fn runServeEnv(extra: []const []const u8, vars: []const [2][]const u8) !Run {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    var root = try test_scratch.ScratchDir.create("sonny6442-serve");
    defer root.remove();
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    inline for (.{ "PATH", "HOME", "LD_LIBRARY_PATH" }) |name| {
        if (std.c.getenv(name)) |v| try env.put(name, std.mem.span(v));
    }
    try env.put("GEODE_ADMIN_PASSWORD", "Sonny6442-Admin-pw1");
    try env.put("GEODE_LSP_PORT", "0");
    for (vars) |v| try env.put(v[0], v[1]);
    const data_dir = try std.fmt.allocPrint(testing.allocator, "{s}/data", .{root.path()});
    defer testing.allocator.free(data_dir);
    const out_path = try std.fmt.allocPrint(testing.allocator, "{s}/serve.out", .{root.path()});
    defer testing.allocator.free(out_path);
    const out = try std.Io.Dir.cwd().createFile(fsIo(), out_path, .{ .read = true, .exclusive = true });
    defer out.close(fsIo());

    var addr_buf: [32]u8 = undefined;
    const addr = try std.fmt.bufPrint(&addr_buf, "127.0.0.1:{d}", .{try test_ports.freeUdpPort()});
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir });
    try argv.appendSlice(testing.allocator, extra);
    const child = try std.process.spawn(threaded.io(), .{
        .argv = argv.items,
        .environ_map = &env,
        .cwd = .{ .path = root.path() },
        .stdin = .ignore,
        .stdout = .{ .file = out },
        .stderr = .{ .file = out },
    });
    const pid = child.id.?;
    var status: u32 = 0;
    var exited = false;
    var waited_ms: u32 = 0;
    while (waited_ms < 30_000) : (waited_ms += 100) {
        if (linux.waitpid(pid, &status, linux.W.NOHANG) == @as(usize, @intCast(pid))) {
            exited = true;
            break;
        }
        fsIo().sleep(.fromNanoseconds(100 * std.time.ns_per_ms), .awake) catch {};
    }
    if (!exited) {
        posix.kill(pid, .KILL) catch {};
        _ = linux.waitpid(pid, &status, 0);
    }
    const code: ?u8 = if (exited and (status & 0x7f) == 0) @intCast((status >> 8) & 0xff) else null;
    const text = try std.Io.Dir.cwd().readFileAlloc(fsIo(), out_path, testing.allocator, .limited(8 << 20));
    return .{ .code = code, .started = !exited, .text = text };
}

test "SONNY-6442 (4) geode serve with an unknown option exits 2 and names it" {
    // SONNY-6770: raw Linux syscalls (SIGSYS on macOS).
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const r = try runServe(&.{"--data-dri"});
    defer testing.allocator.free(r.text);
    if (r.code != 2) std.debug.print("SONNY-6442 (4): exit={?d} started={}\n{s}\n", .{ r.code, r.started, r.text });
    try testing.expect(!r.started);
    try testing.expectEqual(@as(?u8, 2), r.code);
    try testing.expect(std.mem.indexOf(u8, r.text, "unknown option '--data-dri'") != null);
    try testing.expect(std.mem.indexOf(u8, r.text, "QUIC transport listening") == null);
}

test "SONNY-6442 (4) geode serve with an option missing its value exits 2" {
    // SONNY-6770: raw Linux syscalls (SIGSYS on macOS).
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const r = try runServe(&.{"--log-level"});
    defer testing.allocator.free(r.text);
    if (r.code != 2) std.debug.print("SONNY-6442 (4): exit={?d} started={}\n{s}\n", .{ r.code, r.started, r.text });
    try testing.expect(!r.started);
    try testing.expectEqual(@as(?u8, 2), r.code);
    try testing.expect(std.mem.indexOf(u8, r.text, "'--log-level' requires a value") != null);
}
