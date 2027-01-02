const std = @import("std");

// Portable process-argv holder (captured from std.process.Args at startup).
// Replaces the Linux-only /proc/self/cmdline read so `geode serve` starts on
// every supported platform (notably macOS). Re-exported (`pub`) so tests that
// only link the standalone cli_args module can reach the SAME holder instance
// (and its setForTesting seam) that parseArgs uses — avoiding a duplicate
// module with a divergent global.
pub const process_args = @import("process_args.zig");

// Zig 0.16 compat: std.posix.getenv was removed; wrap std.c.getenv to return a slice.
fn posixGetenv(name: [*:0]const u8) ?[:0]const u8 {
    return if (std.c.getenv(name)) |p| std.mem.span(p) else null;
}

/// Return the inline value from `--name=value`, or null when `arg` is not the
/// requested option.  An empty value is returned as an empty slice so callers
/// still mark security-sensitive options such as `--cert=` as explicit; server
/// startup will then fail closed instead of silently generating a certificate.
fn inlineLongOptionValue(arg: []const u8, option: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, arg, option)) return null;
    if (arg.len <= option.len or arg[option.len] != '=') return null;
    return arg[option.len + 1 ..];
}

// CANARY: REQ=REQ-LIB-MIGRATION-CONFIG-001; FEATURE="External Library Migration"; ASPECT=ConfigManagement; STATUS=EXEMPT; OWNER=core; UPDATED=2026-01-24
// External configuration library - XDG compliant, multi-format support (YAML, TOML, JSON)
// Provides config file support with precedence: flags > env > project > user > system > defaults
const config_lib = @import("config");
// SONNY-6487: the shared host:port grammar (src/client/host_port.zig).
const host_port = @import("geode").host_port;

// CANARY: REQ=REQ-SERVER-REFACTOR-007; FEATURE="ServerRefactoring"; ASPECT=CLI_ARGS; STATUS=EXEMPT; OWNER=refactor; UPDATED=2025-11-14
// Phase 3 M3.2 - CLI Argument Parsing Module (Third Increment)
// Extracted from server/main.zig to improve modularity and testability

/// Server configuration parsed from CLI arguments
pub const ServerConfig = struct {
    // Network configuration
    listen_quic: ?[]const u8 = null,
    listen_grpc: ?[]const u8 = null,
    cert_path: ?[]const u8 = null,
    key_path: ?[]const u8 = null,

    // Storage configuration
    data_dir: ?[]const u8 = null,

    // Logging
    log_level_arg: ?[]const u8 = null,

    // Query behavior
    order_keys_mode_expr: bool = false, // ident-only by default; env/flag can enable

    // CANARY: REQ=REQ-GPS-PDP-007; FEATURE="GPS Decision Engine"; ASPECT=InsecureAllowAll; STATUS=TESTED; TEST=tests/test_gps_decide.zig; OWNER=security; UPDATED=2026-05-20
    // --insecure-allow-all: when true, gps.decide() returns allow for every
    // request regardless of principal or resource. Default false (fail-closed).
    // NOT FOR PRODUCTION — exists only to provide an explicit, observable
    // bypass replacing the implicit auth-disabled short-circuit.
    insecure_allow_all: bool = false,

    // CANARY: REQ=REQ-MULTI-TENANT-STRICT-001; FEATURE="StrictTenancyMode"; ASPECT=Config; STATUS=TESTED; TEST=tests/test_gap0840_strict_tenancy.zig; OWNER=security; UPDATED=2026-06-08
    // GAP-0840: --strict-tenancy (or GEODE_STRICT_TENANCY=1). When true, a
    // tenant-scoped operation whose resolved tenant_id is unset/empty/"default"
    // is REJECTED with error.TenantScopeRequired instead of being silently
    // treated as all-tenants. Default false (unchanged single-tenant behaviour).
    strict_tenancy: bool = false,

    // CANARY: REQ=REQ-SONNY-CAPABILITY-PROFILE-002; FEATURE="SonnyCapabilityProfile"; ASPECT=Config; STATUS=IMPL; TEST=tests/test_capability_gate.zig; OWNER=server; UPDATED=2026-09-08
    require_capability_profile: ?[]const u8 = null,
    _allocated_require_capability_profile: bool = false,

    // CANARY: REQ=REQ-SEC-RATE-LIMIT-008; FEATURE="AuthRateLimiting"; ASPECT=CLIConfig; STATUS=TESTED; TEST=tests/test_cli_args_cluster.zig; OWNER=security; UPDATED=2026-08-29
    // ENG-3954: operator-configurable per-source-IP brute-force lockout.
    // null = neither the option nor GEODE_AUTH_RATE_MAX_ATTEMPTS /
    // GEODE_AUTH_RATE_LOCKOUT_SECS was given: the built-in defaults (10
    // attempts / 60 s). A malformed value refuses the start.
    auth_lockout_attempts: ?u32 = null,
    auth_lockout_secs: ?u64 = null,
    // ENG-3954 RC-1c: coarse per-IP ceiling counted across ALL usernames, the
    // DoS backstop that bounds a username-rotating spray. null = neither the
    // option nor GEODE_AUTH_RATE_IP_MAX_ATTEMPTS was given: a default strictly
    // above the per-principal threshold. A value at/under that threshold, or
    // malformed, refuses the start.
    auth_lockout_ip_attempts: ?u32 = null,

    // GAP-0259: Configurable QUIC idle timeout (default 300s / 5 minutes)
    idle_timeout_ms: u64 = 300000,

    // CANARY: REQ=REQ-SONNY-3032-GRPC-SESSION-EXPIRY; FEATURE="GrpcSessionLifetime"; ASPECT=Config; STATUS=TESTED; TEST=tests/test_sonny3032_grpc_session_expiry.zig; OWNER=transport; UPDATED=2026-09-27
    // SONNY-3032: gRPC session lifetimes (grpc_server.SessionStore; the
    // defaults are grpc_server's default_* constants). A session idle in an
    // open transaction this long is closed and its transaction rolled back
    // (--idle-in-transaction-timeout <ms>, config `idle_in_transaction_timeout`;
    // over QUIC the transaction is rolled back and the session goes on);
    // any session idle this long is closed (--grpc-session-idle-timeout <ms>,
    // `grpc_session_idle_timeout`); one user holds at most this many sessions
    // (--grpc-max-sessions-per-principal <n>, `grpc_max_sessions_per_principal`).
    // 0 turns each off.
    grpc_idle_in_transaction_timeout_ms: u64 = 600000,
    // How long a transaction may be open, however busy its client is
    // (--transaction-timeout <ms>, config `transaction_timeout`), for QUIC and
    // gRPC. 0 = no limit.
    transaction_timeout_ms: u64 = 0,
    grpc_session_idle_timeout_ms: u64 = 1800000,
    grpc_max_sessions_per_principal: u32 = 1024,

    // GAP-0327: Configurable QUIC connection cap. 0 = use the transport
    // default (1000). A small value makes connection-pool-exhaustion
    // behaviour deterministically testable.
    max_connections: usize = 0,

    // GAP-0260: Deferred persistence interval (default 30s)
    // Longer interval reduces persistence thread race window with query threads
    persist_interval_ms: u64 = 30000,

    // Cluster bootstrap configuration.
    // Set --cluster-port (or GEODE_CLUSTER_PORT) and --peers (or GEODE_PEERS, comma-separated)
    // to participate in a Raft cluster. Activation also requires GEODE_CLUSTER_TOKEN.
    // CANARY: REQ=REQ-DIST-CLI-001; FEATURE="DistributedClusterCLI"; ASPECT=ServerConfig; STATUS=TESTED; TEST=tests/test_cli_args_cluster.zig; OWNER=core; UPDATED=2026-05-25
    cluster_port: ?u16 = null,

    // Owned list of peer addresses in "host:port" form (cluster ports, not client ports).
    // Empty list = no peers configured via CLI. Env var GEODE_PEERS may still apply
    // downstream when cluster_bootstrap.parseConfig sees an empty CLI list.
    peers: [][]const u8 = &.{},

    // Whether cert_path/key_path were EXPLICITLY supplied by the operator
    // (via --cert/--key or a config file) as opposed to auto-derived from
    // --data-dir / GEODE_CERT_DIR / the resolved data dir. An explicitly-provided
    // cert MUST be loaded as-is and never regenerated or replaced by a
    // throwaway self-signed cert. See
    // docs/bugs/2026-06-04-cluster-cert-provided-cert-discarded-containerized.md.
    // CANARY: REQ=REQ-CLUSTER-CERT-PROVIDED-HONORED; FEATURE="DistributedClusterTLS"; ASPECT=ExplicitCertTracking; STATUS=TESTED; TEST=tests/test_cert_provided_cert_honored.zig; OWNER=distributed; UPDATED=2026-06-04
    cert_explicit: bool = false,
    key_explicit: bool = false,

    // Track which fields were allocated (vs static strings)
    _allocated_listen_quic: bool = false,
    _allocated_listen_grpc: bool = false,
    _allocated_cert_path: bool = false,
    _allocated_key_path: bool = false,
    _allocated_data_dir: bool = false,
    _allocated_log_level_arg: bool = false,
    _allocated_peers: bool = false,

    /// Free all allocated memory
    pub fn deinit(self: *ServerConfig, allocator: std.mem.Allocator) void {
        if (self._allocated_require_capability_profile) if (self.require_capability_profile) |s| allocator.free(s);
        if (self._allocated_listen_quic) if (self.listen_quic) |s| allocator.free(s);
        if (self._allocated_listen_grpc) if (self.listen_grpc) |s| allocator.free(s);
        if (self._allocated_cert_path) if (self.cert_path) |s| allocator.free(s);
        if (self._allocated_key_path) if (self.key_path) |s| allocator.free(s);
        if (self._allocated_data_dir) if (self.data_dir) |s| allocator.free(s);
        if (self._allocated_log_level_arg) if (self.log_level_arg) |s| allocator.free(s);
        if (self._allocated_peers) {
            for (self.peers) |p| allocator.free(p);
            allocator.free(self.peers);
        }
    }
};

/// Get XDG-compliant config directory path for Geode
/// Returns ~/.config/geode on Linux/macOS, or %APPDATA%\geode on Windows
pub fn getConfigDir(allocator: std.mem.Allocator) ![]const u8 {
    var paths = try config_lib.getPaths(allocator);
    defer paths.deinit();
    // Append /geode to the config home
    return try std.fmt.allocPrint(allocator, "{s}/geode", .{paths.config_home});
}

/// Load configuration from file (supports YAML, TOML, JSON)
/// Searches in order: project (.geode/config.*), user (~/.config/geode/config.*), system
pub fn loadConfigFile(allocator: std.mem.Allocator) !?config_lib.Value {
    // Try project config first
    const project_paths = [_][]const u8{
        ".geode/config.yaml",
        ".geode/config.yml",
        ".geode/config.toml",
        ".geode/config.json",
    };

    for (project_paths) |path| {
        if (config_lib.parseFile(allocator, path)) |result| {
            return result;
        } else |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        }
    }

    // Try user config
    var paths = try config_lib.getPaths(allocator);
    defer paths.deinit();

    var user_path_buf: [512]u8 = undefined;
    const user_extensions = [_][]const u8{ "yaml", "yml", "toml", "json" };

    for (user_extensions) |ext| {
        const user_path = try std.fmt.bufPrint(&user_path_buf, "{s}/geode/config.{s}", .{ paths.config_home, ext });
        if (config_lib.parseFile(allocator, user_path)) |result| {
            return result;
        } else |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        }
    }

    return null;
}

/// Load configuration from a specific file path
pub fn loadConfigFromPath(allocator: std.mem.Allocator, path: []const u8) !config_lib.Value {
    return config_lib.parseFile(allocator, path);
}

/// Merge configuration from file into ServerConfig
/// File values are overridden by any explicitly set CLI arguments
pub fn mergeFileConfig(config: *ServerConfig, file_result: config_lib.Value) error{InvalidServeOptionValue}!void {
    // Extract values from loaded config using the unified Value API
    if (file_result.getString("listen_quic")) |v| {
        if (config.listen_quic == null) config.listen_quic = v;
    }
    if (file_result.getString("listen_grpc")) |v| {
        if (config.listen_grpc == null) config.listen_grpc = v;
    }
    if (file_result.getString("cert_path")) |v| {
        if (config.cert_path == null) {
            config.cert_path = v;
            // A cert supplied via the config file is just as "explicit" as one
            // supplied via --cert: it must be loaded as-is, never regenerated.
            config.cert_explicit = true;
        }
    }
    if (file_result.getString("key_path")) |v| {
        if (config.key_path == null) {
            config.key_path = v;
            config.key_explicit = true;
        }
    }
    if (file_result.getString("data_dir")) |v| {
        if (config.data_dir == null) config.data_dir = v;
    }
    if (file_result.getString("log_level")) |v| {
        if (config.log_level_arg == null) config.log_level_arg = v;
    }
    try fileNumber(u64, idle_timeout_range, file_result, "idle_timeout", &config.idle_timeout_ms);
    try fileNumber(u64, ms_range, file_result, "persist_interval", &config.persist_interval_ms);
    // SONNY-3032: gRPC session lifetimes.
    try fileNumber(u64, ms_range, file_result, "idle_in_transaction_timeout", &config.grpc_idle_in_transaction_timeout_ms);
    try fileNumber(u64, ms_range, file_result, "transaction_timeout", &config.transaction_timeout_ms);
    try fileNumber(u64, ms_range, file_result, "grpc_session_idle_timeout", &config.grpc_session_idle_timeout_ms);
    try fileNumber(u32, count_range, file_result, "grpc_max_sessions_per_principal", &config.grpc_max_sessions_per_principal);
}

// CANARY: REQ=REQ-AUDIT-2026-12-22-OPTION-NUMBERS; FEATURE="ServerCli"; ASPECT=MalformedNumberRefused; STATUS=TESTED; TEST=tests/test_sonny6442_serve_unknown_options.zig; OWNER=cli; UPDATED=2026-12-23
/// The numbers an option takes.
const Range = struct { min: u64 = 0, max: u64 };
/// Milliseconds whose nanoseconds fit an i64.
const ms_range: Range = .{ .max = std.math.maxInt(i64) / std.time.ns_per_ms };
/// `--idle-timeout`: the QUIC library keeps it in 32 bits.
const idle_timeout_range: Range = .{ .max = std.math.maxInt(u32) };
const count_range: Range = .{ .max = std.math.maxInt(u32) };
const attempts_range: Range = .{ .min = 1, .max = std.math.maxInt(u32) };
/// As `auth_rate_limiter.max_lockout_secs`.
const lockout_secs_range: Range = .{ .min = 1, .max = std.time.s_per_day };
const port_range: Range = .{ .max = std.math.maxInt(u16) };
const cluster_port_range: Range = .{ .min = 1, .max = std.math.maxInt(u16) };

/// The number of `option` (or of the config file key or environment variable of
/// that name). A malformed one (`10s`) or one out of range is refused, as an
/// unknown option is: it used to leave the default, which for
/// `--transaction-timeout` is never.
fn optionNumber(comptime T: type, comptime range: Range, option: []const u8, value: []const u8) error{InvalidServeOptionValue}!T {
    if (std.fmt.parseUnsigned(T, value, 10)) |n| {
        if (n >= range.min and n <= range.max) return n;
    } else |_| {}
    std.debug.print("Error: geode serve: '{s}' takes a whole number without a unit, {d} to {d}, not '{s}' (see geode serve --help)\n", .{ option, range.min, range.max, value });
    return error.InvalidServeOptionValue;
}

/// `optionNumber` for the config file's `key`, quoted or not; `out` stays as
/// it is without one.
fn fileNumber(comptime T: type, comptime range: Range, file: config_lib.Value, key: []const u8, out: *T) error{InvalidServeOptionValue}!void {
    if (!file.has(key)) return;
    var buf: [24]u8 = undefined;
    const text = file.getString(key) orelse if (file.getInt(key)) |n| std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable else "(another type)";
    out.* = try optionNumber(T, range, key, text);
}

/// `optionNumber` for an environment variable; null when unset or blank.
fn envNumber(comptime T: type, comptime range: Range, name: [:0]const u8) error{InvalidServeOptionValue}!?T {
    const text = std.mem.trim(u8, posixGetenv(name) orelse return null, " \t\r\n");
    return if (text.len == 0) null else try optionNumber(T, range, name, text);
}

/// The environment variables behind number options that were not given.
fn mergeEnvNumbers(config: *ServerConfig, lsp_port_given: bool) error{InvalidServeOptionValue}!void {
    if (config.max_connections == 0) config.max_connections = try envNumber(usize, count_range, "GEODE_QUIC_MAX_CONNECTIONS") orelse 0;
    if (config.auth_lockout_attempts == null) config.auth_lockout_attempts = try envNumber(u32, attempts_range, "GEODE_AUTH_RATE_MAX_ATTEMPTS");
    if (config.auth_lockout_secs == null) config.auth_lockout_secs = try envNumber(u64, lockout_secs_range, "GEODE_AUTH_RATE_LOCKOUT_SECS");
    if (config.auth_lockout_ip_attempts == null) config.auth_lockout_ip_attempts = try envNumber(u32, attempts_range, "GEODE_AUTH_RATE_IP_MAX_ATTEMPTS");
    // The port itself is read by server/main.zig.
    if (!lsp_port_given) _ = try envNumber(u16, port_range, "GEODE_LSP_PORT");

    const attempts = config.auth_lockout_attempts orelse default_lockout_attempts;
    if (config.auth_lockout_ip_attempts) |ceiling| if (ceiling <= attempts) {
        std.debug.print("Error: geode serve: '--auth-lockout-ip-attempts' (GEODE_AUTH_RATE_IP_MAX_ATTEMPTS) must be above '--auth-lockout-attempts' (GEODE_AUTH_RATE_MAX_ATTEMPTS), {d}, not {d} (see geode serve --help)\n", .{ attempts, ceiling });
        return error.InvalidServeOptionValue;
    };
}

/// As `auth_rate_limiter.AuthRateLimiter.default_max_attempts`.
const default_lockout_attempts: u32 = 10;

fn setCapabilityProfile(allocator: std.mem.Allocator, config: *ServerConfig, path: []const u8) !void {
    if (path.len == 0 or path.len > 4096 or std.mem.trim(u8, path, " \t\r\n").len == 0)
        return error.InvalidCapabilityProfilePath;
    for (path) |byte| if (byte < 0x20 or byte == 0x7f) return error.InvalidCapabilityProfilePath;
    const owned = try allocator.dupe(u8, path);
    if (config._allocated_require_capability_profile) if (config.require_capability_profile) |old| allocator.free(old);
    config.require_capability_profile = owned;
    config._allocated_require_capability_profile = true;
}

fn mergeFileCapabilityProfile(allocator: std.mem.Allocator, config: *ServerConfig, value: config_lib.Value) !void {
    if (value.has("require_capability_profile")) {
        const path = value.getString("require_capability_profile") orelse return error.InvalidCapabilityProfilePath;
        try setCapabilityProfile(allocator, config, path);
    }
}

/// Print help message to stdout
pub fn printHelp() void {
    const build_options = @import("build_options");
    std.debug.print("Geode Server " ++ build_options.version ++ "\n\n", .{});
    std.debug.print("Start the Geode graph database server.\n\n", .{});
    std.debug.print("Usage: geode serve [OPTIONS]\n\n", .{});
    std.debug.print("Options:\n", .{});
    std.debug.print("  -c, --config <path>          Path to config file (YAML, TOML, or JSON)\n", .{});
    std.debug.print("  --listen <addr:port>         Listen on QUIC/TLS (e.g., 0.0.0.0:3141). Also GEODE_PORT=<port> (binds 0.0.0.0:<port>)\n", .{});
    std.debug.print("  --listen-grpc <addr:port>    Listen on gRPC (e.g., 0.0.0.0:50051); IPv4 only; a port alone binds the --listen address (0.0.0.0 without --listen; refused when --listen is not IPv4)\n", .{});
    std.debug.print("  --lsp-port=<port>            Embedded LSP TCP listener port (default 3142; 0 disables it; also GEODE_LSP_PORT)\n", .{});
    std.debug.print("  --lsp-bind-all               Bind the embedded LSP listener on 0.0.0.0 instead of 127.0.0.1\n", .{});
    std.debug.print("  --cert <path>                Path to TLS certificate (default: auto-generate)\n", .{});
    std.debug.print("  --key <path>                 Path to TLS private key (default: auto-generate)\n", .{});
    std.debug.print("  --data_dir <path>            Data directory for storage and generated certs\n", .{});
    std.debug.print("  --data-dir <path>            Alias for --data_dir\n", .{});
    std.debug.print("  --order-keys expr            Allow expressions in ORDER BY\n", .{});
    std.debug.print("  --log-level <lvl>            Set log level trace|debug|info|warn|error|critical (default info)\n", .{});
    std.debug.print("  --idle-timeout <ms>          QUIC idle timeout in milliseconds (default: 300000; 0 = the default)\n", .{});
    std.debug.print("  --idle-in-transaction-timeout <ms>  Roll back a transaction whose client is idle this long; over gRPC the session is closed too (default: 600000; 0 = never)\n", .{});
    std.debug.print("  --transaction-timeout <ms>   Roll back a transaction open this long, however busy its client is; over gRPC the session is closed too (default: 0 = never)\n", .{});
    std.debug.print("  --grpc-session-idle-timeout <ms>    Close a gRPC session idle this long (default: 1800000; 0 = never)\n", .{});
    std.debug.print("  --grpc-max-sessions-per-principal <n>  Most gRPC sessions one user holds; past it the least recently used idle one is closed (default: 1024; 0 = no cap)\n", .{});
    std.debug.print("  --max-connections <n>        Cap concurrent QUIC connections (default: 10000)\n", .{});
    std.debug.print("  --persist-interval <ms>      Persistence tick: WAL sync + light checkpoint every <ms> (default: 30000)\n", .{});
    std.debug.print("  --cluster-port <port>        Raft cluster listen port (also requires GEODE_CLUSTER_TOKEN to activate)\n", .{});
    std.debug.print("  --peers <h:p,h:p,...>        Comma-separated list of cluster peers (cluster ports, not client ports)\n", .{});
    std.debug.print("  --insecure-allow-all         Bypass ALL authorization checks (NOT FOR PRODUCTION)\n", .{});
    std.debug.print("  --strict-tenancy             Reject tenant-scoped ops with no tenant scope (also GEODE_STRICT_TENANCY=1)\n", .{});
    std.debug.print("  --require-capability-profile <path>  Refuse startup unless the required capability profile is satisfied (also GEODE_REQUIRE_CAPABILITY_PROFILE)\n", .{});
    std.debug.print("  --auth-lockout-attempts <n>  Failed logins per source IP before lockout (default 10; also GEODE_AUTH_RATE_MAX_ATTEMPTS)\n", .{});
    std.debug.print("  --auth-lockout-secs <n>      Lockout window in seconds, 1-86400 (default 60; also GEODE_AUTH_RATE_LOCKOUT_SECS)\n", .{});
    std.debug.print("  --auth-lockout-ip-attempts <n>  Coarse per-source-IP failure ceiling across ALL usernames (default 50; must exceed --auth-lockout-attempts; also GEODE_AUTH_RATE_IP_MAX_ATTEMPTS)\n", .{});
    std.debug.print("  --help                       Show this help message\n", .{});
    std.debug.print("\nConfig File Locations (searched in order):\n", .{});
    std.debug.print("  1. .geode/config.{{yaml|toml|json}}    (project config)\n", .{});
    std.debug.print("  2. ~/.config/geode/config.*          (user config)\n", .{});
    std.debug.print("\nIf no listen option is specified, defaults to 0.0.0.0:3141 (QUIC/TLS).\n", .{});
    std.debug.print("Auto-generated certificates are placed in GEODE_CERT_DIR or the data directory.\n", .{});
}

/// Parse command line arguments into ServerConfig
/// Returns null if help was requested (caller should exit)
pub fn parseArgs(allocator: std.mem.Allocator) !?ServerConfig {
    // Zig 0.16 compat: std.process.argsAlloc (and std.os.argv) were removed.
    // The authoritative, CROSS-PLATFORM argv is the std.process.Args delivered
    // to main(); src/unified_entry.zig captures it into `process_args` at
    // startup. Reading from that holder works identically on Linux, macOS,
    // Windows, and the BSDs — unlike the prior /proc/self/cmdline read, which
    // is Linux-only and made `geode serve` die at startup on macOS
    // (FileNotFound -> StdioUnavailable -> NodeStartupTimeout in the
    // 3-node subprocess cluster test).
    const args = process_args.getArgs(allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StdioUnavailable => return error.StdioUnavailable,
    };
    defer allocator.free(args);

    return try parseArgsFromSlice(allocator, args);
}

/// Options of `geode serve` that take a value (the next argument).
const serve_value_options = [_][]const u8{
    "--listen",                          "--listen-quic",                 "--listen-grpc",
    "--cert",                            "--key",                         "--data_dir",
    "--data-dir",                        "--order-keys",                  "--log-level",
    "--idle-timeout",                    "--idle-in-transaction-timeout", "--grpc-session-idle-timeout",
    "--grpc-max-sessions-per-principal", "--max-connections",             "--persist-interval",
    "--cluster-port",                    "--peers",                       "--auth-lockout-attempts",
    "--auth-lockout-secs",               "--auth-lockout-ip-attempts",    "--tde-provider",
    "--config",                          "-c",                            "--require-capability-profile",
    "--transaction-timeout",
};

/// Index of the first `geode serve` option in `args`: the one after the
/// `serve` subcommand, or 1 when argv has none (the parser's unit tests).
fn serveOptionsStart(args: []const []const u8) usize {
    for (args[1..], 1..) |arg, i| {
        if (std.mem.eql(u8, arg, "serve")) return i + 1;
    }
    return 1;
}

/// SONNY-6442: refuse an argument `geode serve` does not accept. It used to
/// be skipped, so a misspelt option (`--data-dri /srv/geode`) or a removed
/// one started a server on the defaults. A known option without its value
/// is error.MissingArgument; anything else error.UnknownServeOption. The
/// caller (`geode serve`) exits 2 on both, as `geode backup create` does.
fn refuseServeArgument(arg: []const u8) error{ MissingArgument, UnknownServeOption } {
    for (serve_value_options) |opt| {
        if (std.mem.eql(u8, arg, opt)) {
            std.debug.print("Error: geode serve: option '{s}' requires a value (see geode serve --help)\n", .{arg});
            return error.MissingArgument;
        }
    }
    if (std.mem.startsWith(u8, arg, "-")) {
        std.debug.print("Error: geode serve: unknown option '{s}' (see geode serve --help)\n", .{arg});
    } else {
        std.debug.print("Error: geode serve: unexpected argument '{s}' (see geode serve --help)\n", .{arg});
    }
    return error.UnknownServeOption;
}

// CANARY: REQ=REQ-SONNY-1336-GRPC-BIND; FEATURE="GrpcListenAddress"; ASPECT=ResolveBind; STATUS=TESTED; TEST=tests/test_sonny1336_grpc_bind_address.zig; OWNER=transport; UPDATED=2026-11-13
/// SONNY-1336: the address and port the gRPC listener binds.
pub const GrpcBind = struct {
    /// An IPv4 literal (grpc-zig's `GrpcServer.initWithBind` parses IPv4 only).
    address: []const u8,
    port: u16,
};

pub const GrpcListenError = error{
    /// The port is missing, not a number, or out of range.
    InvalidGrpcListenPort,
    /// Not an IPv4 address (IPv6 or a host name): grpc-zig cannot bind it.
    GrpcListenAddressNotIpv4,
    /// A port alone binds the --listen address, and that is not IPv4 (an
    /// IPv6 address or a host name) (SONNY-6494).
    GrpcPortOnlyListenNotIpv4,
};

/// The IPv4 address a listen host names, or null when it names none.
/// "localhost" is 127.0.0.1, as for the QUIC listener.
fn ipv4ListenHost(host: []const u8) ?[]const u8 {
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return "127.0.0.1";
    _ = std.Io.net.Ip4Address.parse(host, 0) catch return null;
    return host;
}

/// The QUIC listener's default port (src/transport/quic.zig DEFAULT_PORT).
const default_quic_port: u16 = 3141;

pub const QuicListen = struct {
    /// What the QUIC transport binds: an IPv6 address keeps its brackets
    /// (`[::1]`), because the transport formats `"{address}:{port}"`.
    address: []const u8,
    port: u16,
};

pub const QuicListenError = error{
    /// The port is not 1-5 digits or is above 65535.
    InvalidQuicListenPort,
    /// Unterminated or misplaced brackets, brackets around something that is
    /// not an IPv6 address, or a bare (unbracketed) IPv6 address.
    InvalidQuicListenAddress,
};

fn isPortOnly(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// SONNY-6487: resolve `--listen` (docs/DSN.md grammar): `<port>` and
/// `:<port>` bind 0.0.0.0, a host without a port binds port 3141,
/// `[ipv6]:<port>` binds IPv6. A port that is not a port is refused; it used
/// to fall back to 3141, and a host without a port fell back to
/// 0.0.0.0:3141 (every interface).
pub fn resolveQuicListen(listen: []const u8) QuicListenError!QuicListen {
    if (isPortOnly(listen)) {
        return .{ .address = "0.0.0.0", .port = host_port.parsePort(listen) catch return error.InvalidQuicListenPort };
    }
    const hp = host_port.split(listen, default_quic_port) catch |err| return switch (err) {
        error.InvalidPort => error.InvalidQuicListenPort,
        error.InvalidAddress => error.InvalidQuicListenAddress,
    };
    return .{ .address = if (hp.host.len == 0) "0.0.0.0" else hp.host_literal, .port = hp.port };
}

/// The address a port-only --listen-grpc binds: the QUIC listener's, or
/// 0.0.0.0 -- QUIC's own port-only default -- with no --listen. SONNY-6494:
/// a --listen that is IPv6 or a host name is refused, not widened to
/// 0.0.0.0 (every IPv4 interface while QUIC listens on one address).
fn grpcPortOnlyHost(listen_quic: ?[]const u8) GrpcListenError![]const u8 {
    const quic = resolveQuicListen(listen_quic orelse return "0.0.0.0") catch return error.GrpcPortOnlyListenNotIpv4;
    return ipv4ListenHost(quic.address) orelse error.GrpcPortOnlyListenNotIpv4;
}

/// SONNY-1336: resolve `--listen-grpc` (`<ipv4>:<port>`, `localhost:<port>`
/// or `<port>`) to the address the gRPC listener binds. A port alone binds
/// the QUIC listener's address (`listen_quic`), or 0.0.0.0 -- the QUIC
/// port-only default -- when there is no `listen_quic`; it is refused when
/// that address is not IPv4 (SONNY-6494). An IPv6 address or a host name is
/// refused rather than replaced: grpc-zig binds IPv4 only.
/// SONNY-6487: parsed with the shared grammar, so `[::1]:50051` and
/// `::1:50051` are refused as IPv6 (not as a host named `[::1]`), and a port
/// is 1-5 digits (`+80` and `1_000` are refused).
pub fn resolveGrpcBind(listen_grpc: []const u8, listen_quic: ?[]const u8) GrpcListenError!GrpcBind {
    if (isPortOnly(listen_grpc)) {
        const port = host_port.parsePort(listen_grpc) catch return error.InvalidGrpcListenPort;
        return .{ .address = try grpcPortOnlyHost(listen_quic), .port = port };
    }
    const hp = host_port.split(listen_grpc, null) catch |err| return switch (err) {
        error.InvalidPort => error.InvalidGrpcListenPort,
        error.InvalidAddress => error.GrpcListenAddressNotIpv4,
    };
    if (hp.host.len == 0) return .{ .address = try grpcPortOnlyHost(listen_quic), .port = hp.port };
    const address = ipv4ListenHost(hp.host) orelse return error.GrpcListenAddressNotIpv4;
    return .{ .address = address, .port = hp.port };
}

/// Parse command line arguments from a caller-supplied slice.
/// This is the testable seam under parseArgs — unit tests construct an
/// argv slice in-memory and avoid /proc/self/cmdline.
/// Returns null if --help/-h was encountered (caller should exit).
pub fn parseArgsFromSlice(allocator: std.mem.Allocator, args: []const []const u8) !?ServerConfig {
    var config = ServerConfig{};
    errdefer config.deinit(allocator);
    var custom_config_path: ?[]const u8 = null;

    if (args.len == 0) return error.StdioUnavailable;

    // Check for help flag first
    if (args.len > 1) {
        for (args[1..]) |arg| {
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                printHelp();
                return null; // Signal to caller that help was shown
            }
        }
    }

    // First pass: look for --config flag to get custom config path
    var ai: usize = 1;
    while (ai < args.len) : (ai += 1) {
        if (std.mem.eql(u8, args[ai], "--config") or std.mem.eql(u8, args[ai], "-c")) {
            if (ai + 1 >= args.len) return refuseServeArgument(args[ai]);
            custom_config_path = args[ai + 1];
            break;
        }
    }

    // Load config file (custom path or search for defaults)
    if (custom_config_path) |path| {
        // Load from specified path
        if (loadConfigFromPath(allocator, path)) |result| {
            var mutable_result = result;
            defer mutable_result.deinit();
            try mergeFileConfig(&config, result);
            try mergeFileCapabilityProfile(allocator, &config, result);
        } else |err| {
            std.debug.print("[startup] config load failed; refusing to start: {s}\n", .{@errorName(err)});
            return err;
        }
    } else {
        // Search for config file in default locations
        if (loadConfigFile(allocator)) |maybe_result| {
            if (maybe_result) |result| {
                var mutable_result = result;
                defer mutable_result.deinit();
                try mergeFileConfig(&config, mutable_result);
                try mergeFileCapabilityProfile(allocator, &config, mutable_result);
            }
        } else |err| {
            std.debug.print("[startup] config discovery failed; refusing to start: {s}\n", .{@errorName(err)});
            return err;
        }
    }

    if (posixGetenv("GEODE_REQUIRE_CAPABILITY_PROFILE")) |path|
        try setCapabilityProfile(allocator, &config, path);

    // Parse all arguments (CLI flags override config file values).
    // SONNY-6442: the options are the arguments after the `serve`
    // subcommand (global CLI flags such as --audit may precede it); every
    // one must be known.
    var saw_capability_profile = false;
    var lsp_port_given = false;
    ai = serveOptionsStart(args);
    while (ai < args.len) : (ai += 1) {
        const arg = args[ai];

        if (std.mem.eql(u8, arg, "--require-capability-profile")) {
            if (saw_capability_profile) return error.DuplicateCapabilityProfileArgument;
            saw_capability_profile = true;
            if (ai + 1 >= args.len) return refuseServeArgument(arg);
            ai += 1;
            if (std.mem.startsWith(u8, args[ai], "-")) return error.InvalidCapabilityProfilePath;
            try setCapabilityProfile(allocator, &config, args[ai]);
        } else if (inlineLongOptionValue(arg, "--listen-quic") orelse inlineLongOptionValue(arg, "--listen")) |value| {
            config.listen_quic = try allocator.dupe(u8, value);
            config._allocated_listen_quic = true;
        } else if (inlineLongOptionValue(arg, "--listen-grpc")) |value| {
            config.listen_grpc = try allocator.dupe(u8, value);
            config._allocated_listen_grpc = true;
        } else if (inlineLongOptionValue(arg, "--cert")) |value| {
            // CANARY: REQ=REQ-CLI-TLS-EQUALS-001; FEATURE="TLS certificate CLI"; ASPECT=InlineCert; STATUS=TESTED; TEST=tests/test_cli_args_tls_equals.zig; OWNER=cli; UPDATED=2026-07-20
            config.cert_path = try allocator.dupe(u8, value);
            config._allocated_cert_path = true;
            config.cert_explicit = true;
        } else if (inlineLongOptionValue(arg, "--key")) |value| {
            // CANARY: REQ=REQ-CLI-TLS-EQUALS-001; FEATURE="TLS certificate CLI"; ASPECT=InlineKey; STATUS=TESTED; TEST=tests/test_cli_args_tls_equals.zig; OWNER=cli; UPDATED=2026-07-20
            config.key_path = try allocator.dupe(u8, value);
            config._allocated_key_path = true;
            config.key_explicit = true;
        } else if (inlineLongOptionValue(arg, "--data_dir") orelse inlineLongOptionValue(arg, "--data-dir")) |value| {
            config.data_dir = try allocator.dupe(u8, value);
            config._allocated_data_dir = true;
        } else if (inlineLongOptionValue(arg, "--log-level")) |value| {
            config.log_level_arg = try allocator.dupe(u8, value);
            config._allocated_log_level_arg = true;
        } else if ((std.mem.eql(u8, arg, "--listen-quic") or std.mem.eql(u8, arg, "--listen")) and ai + 1 < args.len) {
            config.listen_quic = try allocator.dupe(u8, args[ai + 1]);
            config._allocated_listen_quic = true;
            ai += 1;
        } else if (std.mem.eql(u8, arg, "--listen-grpc") and ai + 1 < args.len) {
            config.listen_grpc = try allocator.dupe(u8, args[ai + 1]);
            config._allocated_listen_grpc = true;
            ai += 1;
        } else if (std.mem.eql(u8, arg, "--cert") and ai + 1 < args.len) {
            config.cert_path = try allocator.dupe(u8, args[ai + 1]);
            config._allocated_cert_path = true;
            config.cert_explicit = true;
            ai += 1;
        } else if (std.mem.eql(u8, arg, "--key") and ai + 1 < args.len) {
            config.key_path = try allocator.dupe(u8, args[ai + 1]);
            config._allocated_key_path = true;
            config.key_explicit = true;
            ai += 1;
        } else if ((std.mem.eql(u8, arg, "--data_dir") or std.mem.eql(u8, arg, "--data-dir")) and ai + 1 < args.len) {
            config.data_dir = try allocator.dupe(u8, args[ai + 1]);
            config._allocated_data_dir = true;
            ai += 1;
        } else if (std.mem.eql(u8, arg, "--order-keys") and ai + 1 < args.len) {
            const mode = args[ai + 1];
            if (std.mem.eql(u8, mode, "expr")) {
                config.order_keys_mode_expr = true;
            } else if (std.mem.eql(u8, mode, "ident-only")) {
                config.order_keys_mode_expr = false;
            }
            ai += 1;
        } else if (std.mem.eql(u8, arg, "--log-level") and ai + 1 < args.len) {
            config.log_level_arg = try allocator.dupe(u8, args[ai + 1]);
            config._allocated_log_level_arg = true;
            ai += 1;
        } else if (std.mem.eql(u8, arg, "--idle-timeout") and ai + 1 < args.len) {
            config.idle_timeout_ms = try optionNumber(u64, idle_timeout_range, arg, args[ai + 1]);
            ai += 1;
        } else if (std.mem.eql(u8, arg, "--idle-in-transaction-timeout") and ai + 1 < args.len) {
            config.grpc_idle_in_transaction_timeout_ms = try optionNumber(u64, ms_range, arg, args[ai + 1]);
            ai += 1;
        } else if (std.mem.eql(u8, arg, "--transaction-timeout") and ai + 1 < args.len) {
            config.transaction_timeout_ms = try optionNumber(u64, ms_range, arg, args[ai + 1]);
            ai += 1;
        } else if (std.mem.eql(u8, arg, "--grpc-session-idle-timeout") and ai + 1 < args.len) {
            config.grpc_session_idle_timeout_ms = try optionNumber(u64, ms_range, arg, args[ai + 1]);
            ai += 1;
        } else if (std.mem.eql(u8, arg, "--grpc-max-sessions-per-principal") and ai + 1 < args.len) {
            config.grpc_max_sessions_per_principal = try optionNumber(u32, count_range, arg, args[ai + 1]);
            ai += 1;
        } else if (std.mem.eql(u8, arg, "--max-connections") and ai + 1 < args.len) {
            config.max_connections = try optionNumber(usize, count_range, arg, args[ai + 1]);
            ai += 1;
        } else if (std.mem.eql(u8, arg, "--persist-interval") and ai + 1 < args.len) {
            config.persist_interval_ms = try optionNumber(u64, ms_range, arg, args[ai + 1]);
            ai += 1;
        } else if (std.mem.eql(u8, arg, "--cluster-port") and ai + 1 < args.len) {
            // CANARY: REQ=REQ-DIST-CLI-001; FEATURE="DistributedClusterCLI"; ASPECT=ClusterPort; STATUS=TESTED; TEST=tests/test_cli_args_cluster.zig; OWNER=core; UPDATED=2026-05-25
            config.cluster_port = try optionNumber(u16, cluster_port_range, arg, args[ai + 1]);
            ai += 1;
        } else if (std.mem.eql(u8, arg, "--peers") and ai + 1 < args.len) {
            // CANARY: REQ=REQ-DIST-CLI-001; FEATURE="DistributedClusterCLI"; ASPECT=PeersList; STATUS=TESTED; TEST=tests/test_cli_args_cluster.zig; OWNER=core; UPDATED=2026-05-25
            const raw = args[ai + 1];
            // Count non-empty parts so we can size the destination slice exactly.
            var count: usize = 0;
            var probe = std.mem.splitScalar(u8, raw, ',');
            while (probe.next()) |part| {
                if (part.len > 0) count += 1;
            }
            // If a previous --peers run already allocated a list, free it so we don't leak.
            if (config._allocated_peers) {
                for (config.peers) |p| allocator.free(p);
                allocator.free(config.peers);
                config._allocated_peers = false;
                config.peers = &.{};
            }
            const list = try allocator.alloc([]const u8, count);
            var idx: usize = 0;
            var it = std.mem.splitScalar(u8, raw, ',');
            while (it.next()) |part| {
                if (part.len == 0) continue;
                list[idx] = try allocator.dupe(u8, part);
                idx += 1;
            }
            config.peers = list;
            config._allocated_peers = true;
            ai += 1;
        } else if (std.mem.eql(u8, arg, "--enable-auth")) {
            // Authentication is always on; accepted for old scripts.
        } else if (std.mem.eql(u8, arg, "--no-auth")) {
            // CANARY: REQ=REQ-SONNY-6329-NO-AUTH-REFUSED; FEATURE="ServerCli"; ASPECT=NoAuthFlagRefused; STATUS=TESTED; TEST=tests/test_sonny6329_user_cache_and_ddl_serialization.zig; OWNER=security; UPDATED=2026-11-12
            // SONNY-6329: `geode serve --no-auth` set a field nothing read and
            // logged "Authentication disabled" while authentication stayed
            // on (in a Debug build; other builds exited). A flag that claims
            // to disable authentication must not be accepted either way: it
            // fails at startup in every build mode.
            std.debug.print("Error: geode serve --no-auth is not supported: authentication cannot be disabled on a server. For local development, set GEODE_ADMIN_PASSWORD (or use the generated bootstrap credentials) and connect with them.\n", .{});
            return error.NoAuthUnsupported;
        } else if (std.mem.eql(u8, arg, "--insecure-allow-all")) {
            // CANARY: REQ=REQ-GPS-PDP-007; FEATURE="GPS Decision Engine"; ASPECT=InsecureAllowAll; STATUS=TESTED; TEST=tests/test_gps_decide.zig; OWNER=security; UPDATED=2026-05-20
            config.insecure_allow_all = true;
        } else if (std.mem.eql(u8, arg, "--strict-tenancy")) {
            // CANARY: REQ=REQ-MULTI-TENANT-STRICT-001; FEATURE="StrictTenancyMode"; ASPECT=CLIFlag; STATUS=TESTED; TEST=tests/test_gap0840_strict_tenancy.zig; OWNER=security; UPDATED=2026-06-08
            config.strict_tenancy = true;
        } else if (std.mem.eql(u8, arg, "--auth-lockout-attempts") and ai + 1 < args.len) {
            // CANARY: REQ=REQ-SEC-RATE-LIMIT-008; FEATURE="AuthRateLimiting"; ASPECT=CLIFlag; STATUS=TESTED; TEST=tests/test_cli_args_cluster.zig; OWNER=security; UPDATED=2026-08-29
            config.auth_lockout_attempts = try optionNumber(u32, attempts_range, arg, args[ai + 1]);
            ai += 1;
        } else if (std.mem.eql(u8, arg, "--auth-lockout-secs") and ai + 1 < args.len) {
            // CANARY: REQ=REQ-SEC-RATE-LIMIT-008; FEATURE="AuthRateLimiting"; ASPECT=CLIFlag; STATUS=TESTED; TEST=tests/test_cli_args_cluster.zig; OWNER=security; UPDATED=2026-08-29
            config.auth_lockout_secs = try optionNumber(u64, lockout_secs_range, arg, args[ai + 1]);
            ai += 1;
        } else if (std.mem.eql(u8, arg, "--auth-lockout-ip-attempts") and ai + 1 < args.len) {
            // CANARY: REQ=REQ-SEC-RATE-LIMIT-009; FEATURE="AuthRateLimiting"; ASPECT=CLIFlag; STATUS=TESTED; TEST=src/server/auth_rate_limiter.zig; OWNER=security; UPDATED=2026-08-31
            config.auth_lockout_ip_attempts = try optionNumber(u32, attempts_range, arg, args[ai + 1]);
            ai += 1;
        } else if (std.mem.eql(u8, arg, "--enable-fle") or std.mem.eql(u8, arg, "--enable-tde")) {
            // FLE/TDE are always available; flags accepted for compatibility
        } else if (std.mem.eql(u8, arg, "--tde-provider") and ai + 1 < args.len) {
            // TDE provider selection; accepted for compatibility (default provider used)
            ai += 1;
        } else if (std.mem.eql(u8, arg, "--config") or std.mem.eql(u8, arg, "-c")) {
            // Already processed in first pass, skip value
            if (ai + 1 < args.len) ai += 1;
        } else if (inlineLongOptionValue(arg, "--lsp-port")) |value| {
            // Read by server/main.zig (parseLspBootstrapConfig).
            _ = try optionNumber(u16, port_range, "--lsp-port", value);
            lsp_port_given = true;
        } else if (std.mem.eql(u8, arg, "--lsp-bind-all")) {
            // Likewise.
        } else {
            return refuseServeArgument(arg);
        }
    }

    try mergeEnvNumbers(&config, lsp_port_given);

    // CANARY: REQ=REQ-GAP-0929-GEODE-PORT-ENV; FEATURE="Config"; ASPECT=PortEnvVar; STATUS=TESTED; TEST=tests/test_gap0929_geode_port.zig; OWNER=config; UPDATED=2026-07-10
    // GAP-0929: GEODE_PORT used to have zero effect — only --listen set the
    // bind address. Honor it now (precedence: --listen flag > GEODE_PORT env >
    // default 3141). An out-of-range / non-numeric value is rejected loudly
    // rather than silently ignored.
    if (config.listen_quic == null and config.listen_grpc == null) {
        if (posixGetenv("GEODE_PORT")) |port_str| {
            const port = std.fmt.parseInt(u16, port_str, 10) catch {
                std.debug.print("[config] GEODE_PORT='{s}' is not a valid TCP port (1-65535); refusing to start\n", .{port_str});
                return error.InvalidGeodePort;
            };
            if (port == 0) {
                std.debug.print("[config] GEODE_PORT=0 is not a valid TCP port; refusing to start\n", .{});
                return error.InvalidGeodePort;
            }
            config.listen_quic = try std.fmt.allocPrint(allocator, "0.0.0.0:{d}", .{port});
            config._allocated_listen_quic = true;
        }
    }

    if (config.listen_quic == null and config.listen_grpc == null) {
        config.listen_quic = "0.0.0.0:3141";
    }

    // SONNY-6487: refuse a QUIC listen address that cannot be bound as given
    // (it used to fall back to port 3141, or to 0.0.0.0:3141 for a host with
    // no port).
    if (config.listen_quic) |quic_addr| {
        _ = resolveQuicListen(quic_addr) catch |err| {
            switch (err) {
                error.InvalidQuicListenPort => std.debug.print("Error: geode serve: --listen '{s}' has no valid port (expected <host>:<port>, [<ipv6>]:<port> or <port>, port 0-65535)\n", .{quic_addr}),
                error.InvalidQuicListenAddress => std.debug.print("Error: geode serve: --listen '{s}' is not a valid address (an IPv6 address must be bracketed: [::1]:3141)\n", .{quic_addr}),
            }
            return err;
        };
    }

    // SONNY-1336: refuse a gRPC listen address that cannot be bound as given,
    // instead of listening on loopback (or on port 3142) without saying so.
    if (config.listen_grpc) |grpc_addr| {
        _ = resolveGrpcBind(grpc_addr, config.listen_quic) catch |err| {
            switch (err) {
                error.InvalidGrpcListenPort => std.debug.print("Error: geode serve: --listen-grpc '{s}' has no valid port (expected <ipv4>:<port> or <port>, port 0-65535)\n", .{grpc_addr}),
                error.GrpcListenAddressNotIpv4 => std.debug.print("Error: geode serve: --listen-grpc '{s}' is not an IPv4 address; the gRPC listener binds IPv4 only (for example 0.0.0.0:50051 or 127.0.0.1:50051)\n", .{grpc_addr}),
                error.GrpcPortOnlyListenNotIpv4 => std.debug.print("Error: geode serve: --listen-grpc '{s}' has no address, and a port alone binds the --listen address '{s}', which is not IPv4; the gRPC listener binds IPv4 only, so give --listen-grpc an IPv4 address (for example 127.0.0.1:50051)\n", .{ grpc_addr, config.listen_quic orelse "" }),
            }
            return err;
        };
    }

    // CANARY: REQ=REQ-MULTI-TENANT-STRICT-001; FEATURE="StrictTenancyMode"; ASPECT=EnvVar; STATUS=TESTED; TEST=tests/test_gap0840_strict_tenancy.zig; OWNER=security; UPDATED=2026-06-08
    // GAP-0840: GEODE_STRICT_TENANCY=1 (truthy: "1"/"true"/"on", case-insensitive)
    // enables strict tenancy as an alternative to --strict-tenancy. Either source
    // turning it on wins (the CLI flag already set it above if present).
    if (!config.strict_tenancy) {
        if (posixGetenv("GEODE_STRICT_TENANCY")) |val| {
            if (std.mem.eql(u8, val, "1") or
                std.ascii.eqlIgnoreCase(val, "true") or
                std.ascii.eqlIgnoreCase(val, "on"))
            {
                config.strict_tenancy = true;
            }
        }
    }

    return config;
}

/// Resolve certificate paths based on configuration.
/// Precedence: CLI flags > GEODE_CERT_DIR env > the resolved data directory.
/// Returns the resolved cert_path/key_path plus whether each was EXPLICITLY
/// supplied by the operator (vs auto-derived). Callers must honor an explicit
/// cert by loading it as-is and failing loud if it cannot be read — never
/// regenerate or fall back. See
/// docs/bugs/2026-06-04-cluster-cert-provided-cert-discarded-containerized.md.
///
/// SONNY-6325: `data_dir` is the RESOLVED data directory (--data-dir,
/// GEODE_DATA_DIR or the per-user default), the one the server locks. With no
/// --data-dir the auto pair used to land at the fixed /tmp/geode-server.{crt,key},
/// and a gRPC-only server put it in ./certs of its working directory.
pub fn resolveCertPaths(allocator: std.mem.Allocator, config: *ServerConfig, data_dir: []const u8) !struct {
    cert_path: []const u8,
    key_path: []const u8,
    cert_explicit: bool,
    key_explicit: bool,
} {
    if (config.cert_path == null or config.key_path == null) {
        // GEODE_CERT_DIR first (set by the systemd unit: /etc/geode/certs,
        // 0755, so non-root processes can read the public cert for CA
        // verification); otherwise the data directory.
        const cert_dir: []const u8 = posixGetenv("GEODE_CERT_DIR") orelse data_dir;
        if (config.cert_path == null) {
            config.cert_path = try std.fmt.allocPrint(allocator, "{s}/server.crt", .{cert_dir});
            config._allocated_cert_path = true;
        }
        if (config.key_path == null) {
            config.key_path = try std.fmt.allocPrint(allocator, "{s}/server.key", .{cert_dir});
            config._allocated_key_path = true;
        }
    }

    return .{
        .cert_path = config.cert_path.?,
        .key_path = config.key_path.?,
        .cert_explicit = config.cert_explicit,
        .key_explicit = config.key_explicit,
    };
}
