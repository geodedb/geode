// SONNY-2739: a float or a decimal narrowed to an integer no longer aborts
// the server.
//
// `@intFromFloat` of an infinity or of a value whose integer part does not fit
// the target, and `@intCast` of an integer that does not fit, are
// safety-checked: they abort a Debug or ReleaseSafe process, the server with
// every session on it. NaN slips past the check and yields a garbage integer.
// A read-only user reached these conversions with a literal, a parameter or a
// stored value:
//   * a GROUP BY or DISTINCT key of 2^63 (`count(DISTINCT
//     9223372036854775808.0)`): the key guard compared with
//     `@floatFromInt(maxInt(i64))`, which rounds up to 2^63 and so admits it;
//   * the power operator: `2 ^ 63` passed the same guard, and `10 ^ 40`,
//     `10 ^ 400` and `0 ^ -1` went into a Decimal coefficient unguarded.
// Every such conversion is checked now: a value that does not fit is refused
// with a typed error (22003), and every boundary below is tested at +-2^63 and
// +-2^127, NaN and the infinities. Each case aborted a ReleaseSafe build before
// the fix (the round-3 report has the probe runs).
//
// The GROUP BY and DISTINCT checks run in the three legacy sessions and on
// the persisted deployments (the planned read and the GROUP BY fast paths),
// with the node cache bounded and unbounded.
//
// CANARY: REQ=REQ-SONNY-2739-FLOAT-NARROWING; FEATURE="NumericNarrowing"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_sonny2739_float_narrowing.zig; OWNER=engine; UPDATED=2026-09-25

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const rls_types = @import("rls_types");
const harness = @import("node_scan_stream_harness.zig");

const execution = geode.execution;
const graph_store = geode.graph_store;
const Value = geode.value_types.Value;
const narrowing = geode.types.narrowing;

/// Which executor serves the session's reads.
const Mode = enum {
    /// No storage adapter: the legacy executor.
    in_memory,
    /// Persisted, with an RLS policy: the legacy executor.
    rls_policy,
    /// Persisted, tenant-scoped: the legacy executor and the tenant-filtered
    /// fast paths.
    tenant_scoped,
    /// Persisted, no policy, no tenant: the planned read and the fast paths,
    /// which read the storage engine directly (the node cache is bounded).
    persisted,
    /// The same with an unbounded node cache (`GEODE_NODE_CACHE_ENTRIES=0`):
    /// the fast paths read the resident nodes instead.
    unbounded_cache,
};

const modes = [_]Mode{ .in_memory, .rls_policy, .tenant_scoped, .persisted, .unbounded_cache };

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const Param = struct { name: []const u8, value: Value };

const two63: f64 = 0x1p63;

const Session = struct {
    mode: Mode,
    arena: std.heap.ArenaAllocator,
    tmp: ?std.testing.TmpDir,
    data_dir: ?[]u8,
    ctx: execution.ExecutionContext,
    rls: ?*rls_types.RLSFilterEngine = null,

    fn init(mode: Mode) !Session {
        const allocator = testing.allocator;
        if (mode == .unbounded_cache) {
            if (setenv("GEODE_NODE_CACHE_ENTRIES", "0", 1) != 0) return error.SetEnvFailed;
        }
        errdefer _ = unsetenv("GEODE_NODE_CACHE_ENTRIES");
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        graph_store.setDataDirOverride(allocator, null);
        var tmp: ?std.testing.TmpDir = null;
        var data_dir: ?[]u8 = null;
        errdefer {
            if (data_dir) |d| allocator.free(d);
            if (tmp) |*t| t.cleanup();
        }
        const persisted = mode != .in_memory;
        if (persisted) {
            tmp = std.testing.tmpDir(.{});
            data_dir = try harness.tmpDirRealpathAlloc(allocator, &tmp.?.sub_path);
            graph_store.setDataDirOverride(allocator, data_dir.?);
        }
        _ = graph_store.getGlobalStore(allocator);
        if (persisted != (graph_store.getGlobalAdapter() != null)) return error.WrongDeployment;
        const catalog = try execution.ensureCatalogInstance(allocator);
        var ctx: execution.ExecutionContext = .{ .catalog = catalog };
        if (mode == .tenant_scoped) ctx.tenant_id = "tenant_a";
        return .{ .mode = mode, .arena = std.heap.ArenaAllocator.init(allocator), .tmp = tmp, .data_dir = data_dir, .ctx = ctx };
    }

    fn deinit(self: *Session) void {
        if (self.rls) |engine| {
            rls_types.setGlobalRLSFilterEngine(null);
            engine.deinit();
            testing.allocator.destroy(engine);
        }
        self.arena.deinit();
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        graph_store.setDataDirOverride(testing.allocator, null);
        if (self.data_dir) |d| testing.allocator.free(d);
        if (self.tmp) |*t| t.cleanup();
        _ = unsetenv("GEODE_NODE_CACHE_ENTRIES");
    }

    fn run(self: *Session, query: []const u8, params: []const Param) !execution.ExecutionResult {
        const aa = self.arena.allocator();
        var parsed = try geode.parseGql(query, aa);
        defer parsed.deinit();
        const names = try aa.alloc([]const u8, params.len);
        const values = try aa.alloc(Value, params.len);
        for (params, names, values) |p, *n, *v| {
            n.* = p.name;
            v.* = p.value;
        }
        var ctx = self.ctx;
        ctx.query_param_names = names;
        ctx.query_param_values = values;
        return execution.executeStatementWithContext(aa, parsed.program.statements[0], ctx);
    }

    fn exec(self: *Session, query: []const u8, params: []const Param) !void {
        const prev = execution.pushActiveContext(&self.ctx);
        defer execution.popActiveContext(prev);
        var r = try self.run(query, params);
        r.deinit(self.arena.allocator());
    }

    fn double(self: *Session, query: []const u8, v: f64) !void {
        try self.exec(query, &.{.{ .name = "v", .value = .{ .Double = v } }});
    }

    /// Nodes :F whose x is at the i64 boundary, as a decimal, a double and an
    /// integer; in memory also NaN and the infinities (the storage engine
    /// refuses a non-finite double: FloatNaN). A tenant-scoped session also
    /// gets decoys in another tenant; an RLS session a hidden node.
    fn seed(self: *Session) !void {
        if (self.mode == .tenant_scoped) {
            self.ctx.tenant_id = "tenant_b";
            try self.exec("CREATE (:F {x: 9223372036854775808.0})", &.{});
            try self.exec("CREATE (:F {x: 5})", &.{});
            self.ctx.tenant_id = "tenant_a";
        }
        // 2^63 twice: a decimal and a double.
        try self.exec("CREATE (:F {x: 9223372036854775808.0})", &.{});
        try self.double("CREATE (:F {x: $v})", two63);
        // -2^63 three times: a decimal, a double and an integer.
        try self.exec("CREATE (:F {x: -9223372036854775808.0})", &.{});
        try self.double("CREATE (:F {x: $v})", -two63);
        try self.exec("CREATE (:F {x: $v})", &.{.{ .name = "v", .value = .{ .Int = std.math.minInt(i64) } }});
        try self.exec("CREATE (:F {x: 9223372036854775807})", &.{});
        if (self.mode == .in_memory) {
            try self.double("CREATE (:F {x: $v})", std.math.nan(f64));
            try self.double("CREATE (:F {x: $v})", std.math.inf(f64));
            try self.double("CREATE (:F {x: $v})", -std.math.inf(f64));
        }
        if (self.mode == .rls_policy) {
            try self.exec("CREATE (:Hidden:F {x: 1})", &.{});
            const engine = try testing.allocator.create(rls_types.RLSFilterEngine);
            engine.* = rls_types.RLSFilterEngine.init(testing.allocator);
            self.rls = engine;
            try engine.addDenyPolicy(graph_store.DEFAULT_GRAPH_NAME, "Hidden", "bob");
            rls_types.setGlobalRLSFilterEngine(engine);
            self.ctx.user = "bob";
        }
    }
};

/// A cell, with its type visible: 'text' for a string, `1.5d` for a double,
/// `1.25m` for a decimal, `null`.
fn renderCell(aa: std.mem.Allocator, cell: Value) ![]const u8 {
    var buf: [64]u8 = undefined;
    return switch (cell) {
        .Str => |s| try std.fmt.allocPrint(aa, "'{s}'", .{s}),
        .Int => |n| try std.fmt.allocPrint(aa, "{d}", .{n}),
        .Double => |d| if (@abs(d) >= 1e21)
            try std.fmt.allocPrint(aa, "{e}d", .{d})
        else
            try std.fmt.allocPrint(aa, "{d}d", .{d}),
        .Decimal => try std.fmt.allocPrint(aa, "{s}m", .{try geode.value_types.stringify(cell, &buf)}),
        .Bool => |b| if (b) "true" else "false",
        .Null => "null",
        .List => |items| blk: {
            var out: std.ArrayList(u8) = .empty;
            try out.append(aa, '[');
            for (items, 0..) |item, i| {
                if (i > 0) try out.appendSlice(aa, ", ");
                try out.appendSlice(aa, try renderCell(aa, item));
            }
            try out.append(aa, ']');
            break :blk try out.toOwnedSlice(aa);
        },
        else => try std.fmt.allocPrint(aa, "<{s}>", .{@tagName(cell)}),
    };
}

fn renderRow(aa: std.mem.Allocator, row: []const Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (row, 0..) |cell, c| {
        if (c > 0) try out.appendSlice(aa, ", ");
        try out.appendSlice(aa, try renderCell(aa, cell));
    }
    return out.toOwnedSlice(aa);
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Every failed check, reported together.
const Failures = struct {
    items: std.ArrayList([]const u8) = .empty,

    fn add(self: *Failures, comptime fmt: []const u8, args: anytype) !void {
        try self.items.append(testing.allocator, try std.fmt.allocPrint(testing.allocator, fmt, args));
    }

    fn deinit(self: *Failures) void {
        for (self.items.items) |msg| testing.allocator.free(msg);
        self.items.deinit(testing.allocator);
    }

    fn check(self: *Failures, name: []const u8) !void {
        if (self.items.items.len == 0) return;
        std.debug.print("\n{s}: {d} failed check(s):\n", .{ name, self.items.items.len });
        for (self.items.items) |msg| std.debug.print("  {s}\n", .{msg});
        return error.NarrowingWrong;
    }
};

/// `query` returns exactly `want` (rows rendered by `renderRow`, in any order).
fn expectRows(s: *Session, f: *Failures, query: []const u8, params: []const Param, want: []const []const u8) !void {
    const aa = s.arena.allocator();
    var result = s.run(query, params) catch |err| {
        try f.add("[{s}] {s}: error {s}", .{ @tagName(s.mode), query, @errorName(err) });
        return;
    };
    defer result.deinit(aa);
    const got = try aa.alloc([]const u8, result.rows.len);
    for (result.rows, got) |row, *g| g.* = try renderRow(aa, row);
    std.mem.sort([]const u8, got, {}, lessThan);
    const exp = try aa.dupe([]const u8, want);
    std.mem.sort([]const u8, exp, {}, lessThan);
    const same = got.len == exp.len and for (got, exp) |g, w| {
        if (!std.mem.eql(u8, g, w)) break false;
    } else true;
    if (!same) {
        const want_text = try std.mem.join(aa, " | ", exp);
        const got_text = try std.mem.join(aa, " | ", got);
        try f.add("[{s}] {s}: expected {d} rows {{{s}}}, got {d} {{{s}}}", .{ @tagName(s.mode), query, exp.len, want_text, got.len, got_text });
    }
}

/// `query` returns the single cell `want`.
fn expectValue(s: *Session, f: *Failures, query: []const u8, want: []const u8) !void {
    return expectRows(s, f, query, &.{}, &.{want});
}

/// `query` fails with `want`.
fn expectFail(s: *Session, f: *Failures, query: []const u8, params: []const Param, want: anyerror) !void {
    const aa = s.arena.allocator();
    if (s.run(query, params)) |ok| {
        var result = ok;
        defer result.deinit(aa);
        const first = if (result.rows.len > 0) try renderRow(aa, result.rows[0]) else "";
        try f.add("[{s}] {s}: expected error {s}, got {d} rows {{{s}}}", .{ @tagName(s.mode), query, @errorName(want), result.rows.len, first });
    } else |err| {
        if (err != want) try f.add("[{s}] {s}: expected error {s}, got {s}", .{ @tagName(s.mode), query, @errorName(want), @errorName(err) });
    }
}

/// Run `checks` in a fresh, seeded session of each of `which`.
fn inModes(name: []const u8, which: []const Mode, comptime checks: fn (*Session, *Failures) anyerror!void) !void {
    harness.silenceEngineLogs();
    var f: Failures = .{};
    defer f.deinit();
    for (which) |mode| {
        var s = try Session.init(mode);
        defer s.deinit();
        try s.seed();
        try checks(&s, &f);
    }
    try f.check(name);
}

/// The evaluator checks do not depend on the executor; they run on a legacy
/// session and on the planned read.
const eval_modes = [_]Mode{ .in_memory, .persisted };

// ---------------------------------------------------------------------------
// The checked conversions themselves
// ---------------------------------------------------------------------------

/// A runtime copy: a comptime-known operand would make the conversion a
/// compile-time check.
fn rt(x: f64) f64 {
    var y = x;
    _ = &y;
    return y;
}

test "SONNY-2739: the checked float conversions hold at +-2^63, +-2^127, NaN and the infinities" {
    const nan = std.math.nan(f64);
    const inf = std.math.inf(f64);
    try testing.expectEqual(@as(i64, std.math.minInt(i64)), try narrowing.floatToInt(i64, rt(-two63)));
    try testing.expectError(error.IntegerOverflow, narrowing.floatToInt(i64, rt(two63)));
    try testing.expectEqual(@as(i64, 9223372036854774784), try narrowing.floatToInt(i64, rt(std.math.nextAfter(f64, two63, 0))));
    try testing.expectError(error.IntegerOverflow, narrowing.floatToInt(i64, rt(std.math.nextAfter(f64, -two63, -inf))));
    try testing.expectEqual(@as(i128, std.math.minInt(i128)), try narrowing.floatToInt(i128, rt(-0x1p127)));
    try testing.expectError(error.IntegerOverflow, narrowing.floatToInt(i128, rt(0x1p127)));
    for ([_]f64{ nan, inf, -inf }) |bad| {
        try testing.expectError(error.IntegerOverflow, narrowing.floatToInt(i64, rt(bad)));
        try testing.expectError(error.IntegerOverflow, narrowing.floatToInt(i128, rt(bad)));
        try testing.expectError(error.DecimalOverflow, geode.types.decimal128.checkedScaledCoeff(rt(bad), 1_000_000.0));
    }
    try testing.expectEqual(@as(i64, 0), narrowing.floatToIntSaturating(i64, rt(nan)));
    try testing.expectEqual(@as(i64, std.math.maxInt(i64)), narrowing.floatToIntSaturating(i64, rt(two63)));
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), narrowing.floatToIntSaturating(u64, rt(inf)));
    // 2^127 scaled to a Decimal coefficient does not fit its 38 digits.
    try testing.expectError(error.DecimalOverflow, geode.types.decimal128.checkedScaledCoeff(rt(0x1p127), 1.0));
    try testing.expectError(error.DecimalOverflow, geode.types.decimal128.checkedScaledCoeff(rt(-0x1p127), 1.0));
}

test "SONNY-2739: the exact decimal-to-integer rounding refuses what does not fit i64" {
    // 9223372036854775807.5 rounds down into i64 and up out of it.
    try testing.expectEqual(@as(i64, std.math.maxInt(i64)), try narrowing.decimalToInt(92233720368547758075, 1, .floor));
    try testing.expectError(error.IntegerOverflow, narrowing.decimalToInt(92233720368547758075, 1, .ceil));
    try testing.expectError(error.IntegerOverflow, narrowing.decimalToInt(92233720368547758075, 1, .half_away_from_zero));
    try testing.expectEqual(@as(i64, std.math.minInt(i64)), try narrowing.decimalToInt(-92233720368547758080, 1, .ceil));
    try testing.expectError(error.IntegerOverflow, narrowing.decimalToInt(-92233720368547758081, 1, .floor));
    // A scale past 10^38, where `std.math.pow(i128, 10, scale)` panics.
    try testing.expectEqual(@as(i64, 0), try narrowing.decimalToInt(1, 60, .floor));
    try testing.expectEqual(@as(i64, -1), try narrowing.decimalToInt(-1, 60, .floor));
    try testing.expectEqual(@as(i64, 1), try narrowing.decimalToInt(1, 255, .ceil));
}

// ---------------------------------------------------------------------------
// Group and DISTINCT keys at the i64 boundary
// ---------------------------------------------------------------------------

fn checkBoundaryKeys(s: *Session, f: *Failures) !void {
    // A literal 2^63 and -2^63 (decimals), and doubles at the boundary, NaN
    // and the infinities (parameters), under count(DISTINCT). (An RLS session
    // does not aggregate a RETURN without a MATCH at all: UnknownFunction.)
    if (s.mode != .rls_policy) {
        try expectValue(s, f, "RETURN count(DISTINCT 9223372036854775808.0) AS c", "1");
        try expectValue(s, f, "RETURN count(DISTINCT -9223372036854775808.0) AS c", "1");
        for ([_]f64{ two63, -two63, std.math.nan(f64), std.math.inf(f64), -std.math.inf(f64) }) |v| {
            try expectRows(s, f, "RETURN count(DISTINCT $v) AS c", &.{.{ .name = "v", .value = .{ .Double = v } }}, &.{"1"});
        }
    }
    // The stored boundary values: 2^63 (a decimal and a double) is one value,
    // -2^63 (a decimal, a double, an integer) is one value, maxInt(i64) is
    // one; in memory NaN, +Inf and -Inf are one each.
    const stored: []const []const u8 = &.{ "2", "3", "1" };
    const in_memory: []const []const u8 = &.{ "2", "3", "1", "1", "1", "1" };
    const groups = if (s.mode == .in_memory) in_memory else stored;
    try expectRows(s, f, "MATCH (n:F) RETURN count(*) AS c GROUP BY n.x", &.{}, groups);
    try expectRows(s, f, "MATCH (n:F) RETURN count(*) AS c GROUP BY n.x HAVING count(*) > 0", &.{}, groups);
    try expectRows(s, f, "MATCH (n:F) WITH n.x AS x, count(*) AS c GROUP BY n.x RETURN c", &.{}, groups);
    try expectValue(s, f, "MATCH (n:F) RETURN count(DISTINCT n.x) AS c", if (s.mode == .in_memory) "6" else "3");
    try expectValue(s, f, "MATCH (n:F) RETURN count(*) AS c", if (s.mode == .in_memory) "9" else "6");
}

test "SONNY-2739: a group or DISTINCT key at +-2^63, NaN or an infinity does not abort" {
    try inModes("boundary keys", &modes, checkBoundaryKeys);
}

// ---------------------------------------------------------------------------
// The power operator
// ---------------------------------------------------------------------------

fn checkPower(s: *Session, f: *Failures) !void {
    try expectValue(s, f, "RETURN 2 ^ 62 AS p", "4611686018427387904");
    try expectValue(s, f, "RETURN (-2) ^ 63 AS p", "-9223372036854775808");
    // Past i64: an exact scale-6 decimal, as before, while it fits.
    try expectValue(s, f, "RETURN 2 ^ 63 AS p", "9223372036854775808.000000m");
    try expectValue(s, f, "RETURN (-2) ^ 65 AS p", "-36893488147419103232.000000m");
    try expectValue(s, f, "RETURN 10 ^ 31 AS p", "10000000000000000000000000000000.000000m");
    // Exact past 2^53 (f64 gave 4052555153018976256).
    try expectValue(s, f, "RETURN 3 ^ 39 AS p", "4052555153018976267");
    // Too large for the decimal: 22003.
    try expectFail(s, f, "RETURN 10 ^ 32 AS p", &.{}, error.DecimalOverflow);
    try expectFail(s, f, "RETURN 10 ^ 40 AS p", &.{}, error.DecimalOverflow);
    try expectFail(s, f, "RETURN 10 ^ 400 AS p", &.{}, error.DecimalOverflow);
    try expectFail(s, f, "RETURN 2 ^ 9223372036854775807 AS p", &.{}, error.DecimalOverflow);
    // Negative exponents: a fraction, or an integer for +-1; zero is 22012.
    try expectValue(s, f, "RETURN 2 ^ -1 AS p", "0.500000m");
    try expectValue(s, f, "RETURN 1 ^ -3 AS p", "1");
    try expectValue(s, f, "RETURN (-1) ^ -3 AS p", "-1");
    try expectFail(s, f, "RETURN 0 ^ -1 AS p", &.{}, error.DivisionByZero);
    // A decimal base.
    try expectValue(s, f, "RETURN 2.0 ^ 3 AS p", "8");
    try expectValue(s, f, "RETURN 1.5 ^ 2 AS p", "2.250000m");
    try expectValue(s, f, "RETURN 2.0 ^ 63 AS p", "9223372036854775808.000000m");
    try expectValue(s, f, "RETURN (-2.0) ^ 63 AS p", "-9223372036854775808");
    try expectFail(s, f, "RETURN 10.0 ^ 400 AS p", &.{}, error.DecimalOverflow);
    try expectFail(s, f, "RETURN 0.0 ^ -1 AS p", &.{}, error.DivisionByZero);
}

test "SONNY-2739: the power operator refuses a result that does not fit" {
    try inModes("power", &eval_modes, checkPower);
}

// ---------------------------------------------------------------------------
// Casts, conversions and rounding
// ---------------------------------------------------------------------------

/// 0.000...01 with 60 and 40 fraction digits: past 10^38, where
/// `std.math.pow(i128, 10, scale)` panicked.
const scale60 = "0." ++ "0" ** 59 ++ "1";
const scale40 = "0." ++ "0" ** 39 ++ "1";

fn checkConversions(s: *Session, f: *Failures) !void {
    // SONNY-6518 item 2: toFloat is CAST(x AS FLOAT), a DOUBLE (it was a
    // scale-6 decimal): 1e400 no double holds (22003), NaN and an infinity
    // are no numeric literal (22018), 1e33 fits.
    for ([_][]const u8{ "1e400", "-1e400" }) |text| {
        try expectFail(s, f, try std.fmt.allocPrint(s.arena.allocator(), "RETURN toFloat('{s}') AS x", .{text}), &.{}, error.NumericOutOfRange);
    }
    for ([_][]const u8{ "nan", "inf" }) |text| {
        try expectFail(s, f, try std.fmt.allocPrint(s.arena.allocator(), "RETURN toFloat('{s}') AS x", .{text}), &.{}, error.InvalidCast);
    }
    try expectValue(s, f, "RETURN toFloat('1e33') AS x", "1e33d");
    try expectValue(s, f, "RETURN toFloat('4503599627370496') AS x", "4503599627370496d");
    try expectValue(s, f, "RETURN toFloat('2.5') AS x", "2.5d");
    // SONNY-6499: an approximate CAST target gives a DOUBLE; 'nan' and
    // 'inf' are no numeric literal (22018); 1e400 no double holds (22003).
    try expectFail(s, f, "RETURN CAST('nan' AS DOUBLE) AS x", &.{}, error.InvalidCast);
    try expectFail(s, f, "RETURN CAST('1e400' AS FLOAT) AS x", &.{}, error.NumericOutOfRange);
    try expectFail(s, f, "RETURN CAST('-inf' AS REAL) AS x", &.{}, error.InvalidCast);
    try expectValue(s, f, "RETURN CAST('2.5' AS DOUBLE) AS x", "2.5d");
    // SONNY-6538: degrees and radians return approximate numeric values,
    // not DECIMAL; large finite results must not hit the decimal range limit.
    try expectValue(s, f, "RETURN degrees(1e33) AS x", "5.729577951308232e34d");
    try expectValue(s, f, "RETURN radians(1e35) AS x", "1.7453292519943295e33d");
    try expectValue(s, f, "RETURN radians(180) AS x", "3.141592653589793d");
    // A JSON number past the decimal is its double.
    try expectValue(s, f, "RETURN json('{\"a\": 1e300}').a AS x", "1e300d");
    try expectValue(s, f, "RETURN json('{\"a\": 1.5}').a AS x", "1.500000m");
    // ceil, floor, round and toInteger over a decimal: exact, 22003 past i64.
    try expectFail(s, f, "RETURN ceil(9223372036854775807.5) AS x", &.{}, error.IntegerOverflow);
    try expectValue(s, f, "RETURN floor(9223372036854775807.5) AS x", "9223372036854775807");
    try expectValue(s, f, "RETURN ceil(-9223372036854775808.5) AS x", "-9223372036854775808");
    try expectFail(s, f, "RETURN floor(-9223372036854775808.5) AS x", &.{}, error.IntegerOverflow);
    // SONNY-6596: `1e30` is an approximate literal (a DOUBLE) and floors to a
    // DOUBLE (20.22 GR 12 b ii); the exact 10^30 is past i64.
    try expectFail(s, f, "RETURN floor(1000000000000000000000000000000.0) AS x", &.{}, error.IntegerOverflow);
    try expectFail(s, f, "RETURN round(1000000000000000000000000000000.0) AS x", &.{}, error.IntegerOverflow);
    try expectValue(s, f, "RETURN floor(1e30) AS x", "1e30d");
    try expectValue(s, f, "RETURN round(2.5E0) AS x", "3d");
    try expectValue(s, f, "RETURN round(2.5) AS x", "3");
    try expectValue(s, f, "RETURN round(-2.5) AS x", "-3");
    try expectValue(s, f, "RETURN round(" ++ scale60 ++ ") AS x", "0");
    try expectValue(s, f, "RETURN ceil(" ++ scale60 ++ ") AS x", "1");
    try expectValue(s, f, "RETURN floor(-" ++ scale60 ++ ") AS x", "-1");
    try expectValue(s, f, "RETURN round(" ++ scale60 ++ ", 2) AS x", "0.00m");
    try expectValue(s, f, "RETURN round(1.2345, 2) AS x", "1.23m");
    try expectValue(s, f, "RETURN round(1234, -2) AS x", "1200");
    try expectValue(s, f, "RETURN round(5, -19) AS x", "0");
    try expectFail(s, f, "RETURN round(5000000000000000000, -19) AS x", &.{}, error.IntegerOverflow);
    try expectValue(s, f, "RETURN round(1250.5, -2) AS x", "1300");
    try expectValue(s, f, "RETURN round(1.5, -300) AS x", "0");
    try expectFail(s, f, "RETURN toInteger(9223372036854775808.0) AS x", &.{}, error.IntegerOverflow);
    try expectValue(s, f, "RETURN toInteger(9223372036854775807.9) AS x", "9223372036854775807");
    try expectValue(s, f, "RETURN toInteger(" ++ scale40 ++ ") AS x", "0");
    // SONNY-6518 item 2: CAST(x AS INTEGER) truncates (IA005); toInteger
    // floored to -1.
    try expectValue(s, f, "RETURN toInteger(-" ++ scale40 ++ ") AS x", "0");
    // sum() and avg() of a list (a scalar function, in WHERE or a list
    // comprehension): a decimal narrowed to its floor, and the sum, checked.
    // The overflow fails the query in every mode: since SONNY-6296 the
    // planned read raises a WHERE that errors instead of dropping the row
    // (ISO/IEC 39075:2024 19.1 GR 1).
    for ([_][]const u8{
        "MATCH (n:F) WHERE sum([9223372036854775808.0]) > 0 RETURN count(*) AS c",
        "MATCH (n:F) WHERE sum([9223372036854775807, 1]) > 0 RETURN count(*) AS c",
        "MATCH (n:F) WHERE avg([9223372036854775808.0]) > 0 RETURN count(*) AS c",
    }) |q| {
        try expectFail(s, f, q, &.{}, error.IntegerOverflow);
    }
    try expectValue(s, f, "RETURN [x IN [1] | sum([1.5, 2])] AS s", "[3]");
    try expectValue(s, f, "RETURN [x IN [1] | avg([2.5, 4])] AS s", "[3]");
    // A decimal literal with more than 255 fraction digits is out of range.
    try expectFail(s, f, "RETURN 0." ++ "0" ** 299 ++ "1 AS x", &.{}, error.Overflow);
}

test "SONNY-2739: casts, conversions and rounding refuse a value that does not fit" {
    try inModes("conversions", &eval_modes, checkConversions);
}

/// 0.999... with 37 and 38 nines, and 0.0999... (scale 39, 38 nines), and
/// 9.999... (38 digits, scale 37); a scale-255 decimal, the parser's largest.
const nines37 = "0." ++ "9" ** 37;
const nines38 = "0." ++ "9" ** 38;
const nines38_scale39 = "0.0" ++ "9" ** 38;
const nine_nines37 = "9." ++ "9" ** 37;
const scale255 = "0." ++ "0" ** 254 ++ "5";

fn checkRoundAtScale38(s: *Session, f: *Failures) !void {
    // Round 4 (C1'): rounding at an effective scale of 38 doubled a remainder
    // near 10^38 and overflowed i128, which aborted the server.
    try expectValue(s, f, "RETURN round(" ++ nines37 ++ ") AS x", "1");
    try expectValue(s, f, "RETURN round(" ++ nines38 ++ ") AS x", "1");
    try expectValue(s, f, "RETURN round(-" ++ nines38 ++ ") AS x", "-1");
    // precision > 0: 39 - 1 = 38 digits dropped.
    try expectValue(s, f, "RETURN round(" ++ nines38_scale39 ++ ", 1) AS x", "0.1m");
    try expectValue(s, f, "RETURN round(" ++ nines38 ++ ", 1) AS x", "1.0m");
    // precision < 0: scale 37 + 1 = 38.
    try expectValue(s, f, "RETURN round(" ++ nine_nines37 ++ ", -1) AS x", "10");
    try expectValue(s, f, "RETURN round(" ++ nines37 ++ ", -1) AS x", "0");
    // The parser's largest scale.
    try expectValue(s, f, "RETURN round(" ++ scale255 ++ ") AS x", "0");
    try expectValue(s, f, "RETURN round(" ++ scale255 ++ ", 1) AS x", "0.0m");
    try expectValue(s, f, "RETURN round(" ++ scale255 ++ ", -1) AS x", "0");
    try expectValue(s, f, "RETURN ceil(" ++ scale255 ++ ") AS x", "1");
}

test "SONNY-2739: round() at an effective scale of 38 does not abort" {
    try inModes("round at scale 38", &eval_modes, checkRoundAtScale38);
}

test "SONNY-2739: the heap rounding functions refuse a value past i64" {
    const ef = geode.types.evaluator_functions;
    const D = geode.types.decimal128.Decimal128;
    const HeapValue = geode.heap.Value;
    const big = HeapValue{ .Decimal128 = D{ .coeff = 92233720368547758075, .scale = 1 } };
    try testing.expectError(error.Overflow, ef.ceil_val(big));
    try testing.expectEqual(@as(i64, std.math.maxInt(i64)), (try ef.floor_val(big)).Int);
    try testing.expectEqual(@as(i64, std.math.maxInt(i64)), (try ef.toInteger_val(big)).Int);
    try testing.expectEqual(@as(i64, 5), (try ef.ceil_val(.{ .Decimal128 = D{ .coeff = 45, .scale = 1 } })).Int);
    try testing.expectEqual(@as(i64, -5), (try ef.floor_val(.{ .Decimal128 = D{ .coeff = -45, .scale = 1 } })).Int);
    try testing.expectEqual(@as(i64, 500), (try ef.ceil_val(.{ .Decimal128 = D{ .coeff = 5, .scale = -2 } })).Int);
    try testing.expectError(error.Overflow, ef.toInteger_val(.{ .Decimal128 = D{ .coeff = 92233720368547758080, .scale = 1 } }));
    try testing.expectError(error.Overflow, ef.toInteger_val(.{ .Double = rt(two63) }));
    try testing.expectError(error.Overflow, ef.toInteger_val(.{ .Double = rt(std.math.nan(f64)) }));
    try testing.expectError(error.Overflow, ef.toInteger_val(.{ .Double = rt(std.math.inf(f64)) }));
    try testing.expectError(error.Overflow, ef.toInteger_val(.{ .Real = @floatCast(rt(two63)) }));
    try testing.expectEqual(@as(i64, std.math.minInt(i64)), (try ef.toInteger_val(.{ .Double = rt(-two63) })).Int);
}

test "SONNY-2739: a typed ARRAY parameter past the decimal is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const codec = geode.property_value_codec;
    try testing.expectError(error.DecimalOverflow, codec.protoExtendedToHeapValue(a, .{ .type_name = "ARRAY", .data = .{ .text = "[1e300]" } }));
    try testing.expectError(error.DecimalOverflow, codec.protoExtendedToHeapValue(a, .{ .type_name = "ARRAY", .data = .{ .text = "[-1e33]" } }));
    // An integer past i64 / 10^6 after a float: was an i64 overflow.
    _ = try codec.protoExtendedToHeapValue(a, .{ .type_name = "ARRAY", .data = .{ .text = "[1.5, 10000000000000]" } });
    _ = try codec.protoExtendedToHeapValue(a, .{ .type_name = "ARRAY", .data = .{ .text = "[1.5, 2.25]" } });
}

// ---------------------------------------------------------------------------
// Geography, geometry, extended builtins, time series
// ---------------------------------------------------------------------------

fn checkGeo(s: *Session, f: *Failures) !void {
    // A NaN coordinate is no longer a valid LatLon (it passed both range
    // checks), so latitude() and friends no longer answer a garbage decimal
    // (2^127 - 1) or a garbage distance (minInt(i64)). SONNY-6518 item 1:
    // latlon('nan,0') raises its own error (InvalidLatitude / Longitude,
    // 22023); it degraded to NULL, which the outer function refused (22G03).
    for ([_][]const u8{
        "RETURN latitude(latlon('nan,0')) AS x",
        "RETURN longitude(latlon('0,nan')) AS x",
        "RETURN geo_lat(latlon('nan,0')) AS x",
        "RETURN geo_lon(latlon('0,nan')) AS x",
        "RETURN geo_bearing(latlon('nan,0'), latlon('0,0')) AS x",
        "RETURN distance_haversine(latlon('nan,0'), latlon('0,0')) AS x",
    }) |q| try expectFail(s, f, q, &.{}, error.InvalidArgs);
    try expectFail(s, f, "RETURN altitude(latlonalt('0,0,nan')) AS x", &.{}, error.TypeMismatch);
    try expectValue(s, f, "RETURN latitude(latlon('45.5,10')) AS x", "45.500000m");
    try expectValue(s, f, "RETURN distance_haversine(latlon('0,0'), latlon('0,90')) AS x", "10007543");
    // An altitude or a coordinate past the decimal is 22003.
    try expectFail(s, f, "RETURN altitude(latlonalt('0,0,1e300')) AS x", &.{}, error.DecimalOverflow);
    try expectValue(s, f, "RETURN altitude(latlonalt('0,0,1500.25')) AS x", "1500.250m");
    try expectFail(s, f, "RETURN st_x(st_point(1e35, 0)) AS x", &.{}, error.DecimalOverflow);
    try expectFail(s, f, "RETURN st_y(st_point(0, 1e35)) AS x", &.{}, error.DecimalOverflow);
    try expectFail(s, f, "RETURN st_distance(st_point(1e35, 0), st_point(-1e35, 0)) AS x", &.{}, error.DecimalOverflow);
    try expectFail(s, f, "RETURN st_area(geometryfromtext('POLYGON((0 0, 1e200 0, 1e200 1e200, 0 1e200, 0 0))')) AS x", &.{}, error.DecimalOverflow);
    try expectValue(s, f, "RETURN st_x(st_point(1.5, 2)) AS x", "1.500000m");
    try expectValue(s, f, "RETURN st_distance(st_point(0, 0), st_point(3, 4)) AS x", "5.000000m");
    try expectValue(s, f, "RETURN st_area(geometryfromtext('POLYGON((0 0, 2 0, 2 2, 0 2, 0 0))')) AS x", "4.000000m");
}

test "SONNY-2739: geography and geometry refuse a value that does not fit" {
    try inModes("geo", &eval_modes, checkGeo);
}

test "SONNY-2739: the extended builtins refuse an area or a similarity past the decimal" {
    const extf = geode.types.extended_functions;
    const Point = geode.ext_types.Point;
    var reg = try extf.initRegistry(testing.allocator);
    defer reg.deinit();
    const area = reg.get("polygon_area").?;
    const huge = [_]Point{ .{ .x = 0, .y = 0 }, .{ .x = 1e200, .y = 0 }, .{ .x = 1e200, .y = 1e200 }, .{ .x = 0, .y = 1e200 } };
    try testing.expectError(error.DecimalOverflow, area(testing.allocator, &.{extf.makeGeoPolygon(&huge)}));
    const square = [_]Point{ .{ .x = 0, .y = 0 }, .{ .x = 2, .y = 0 }, .{ .x = 2, .y = 2 }, .{ .x = 0, .y = 2 } };
    try testing.expectEqual(@as(i128, 4_000_000), (try area(testing.allocator, &.{extf.makeGeoPolygon(&square)})).Decimal.coeff);
    // [1e200, 1e200] with itself: the dot product overflows to +inf and the
    // similarity is NaN.
    const cosine = reg.get("vector_cosine").?;
    const v = [_]f64{ 1e200, 1e200 };
    try testing.expectError(error.DecimalOverflow, cosine(testing.allocator, &.{ try extf.makeVector(&v), try extf.makeVector(&v) }));
    const w = [_]f64{ 3, 4 };
    try testing.expectEqual(@as(i128, 1_000_000), (try cosine(testing.allocator, &.{ try extf.makeVector(&w), try extf.makeVector(&w) })).Decimal.coeff);
}

test "SONNY-2739: a linear interpolation between far-apart points does not abort" {
    harness.silenceEngineLogs();
    var s = try Session.init(.in_memory);
    defer s.deinit();
    var store = geode.timeseries.Store.init(testing.allocator);
    defer store.deinit();
    // The span of the first series overflows i64; the second series' f64
    // estimate rounds to 2^63.
    try store.insertMany(.{ .device_id = 1, .metric = "m" }, &.{
        .{ .ts = 100, .value = -std.math.maxInt(i64) },
        .{ .ts = 200, .value = std.math.maxInt(i64) },
    });
    try store.insertMany(.{ .device_id = 2, .metric = "m" }, &.{
        .{ .ts = 100, .value = std.math.maxInt(i64) - 1 },
        .{ .ts = 200, .value = std.math.maxInt(i64) },
    });
    geode.eval.setGlobalTimeseriesStore(&store);
    defer geode.eval.setGlobalTimeseriesStore(null);
    var f: Failures = .{};
    defer f.deinit();
    try expectValue(&s, &f, "WITH timeseries.interpolate(1, 'm', 150, 'linear') AS p RETURN p.value AS v", "0");
    try expectValue(&s, &f, "WITH timeseries.interpolate(2, 'm', 199, 'linear') AS p RETURN p.value AS v", "9223372036854775807");
    try f.check("interpolation");
}
