// A sort whose comparison is no consistent order aborts the server
// (std.mem.sort reaches past its blocks). `WITH n.k AS s ORDER BY s` compared
// values of two types as equal, so any reader could do it with a property that
// holds numbers and strings.
//
// - `compareValuesWithNullsPolicy`, the order of every ORDER BY, min and max,
//   is a total order over every type a value can have: antisymmetric and
//   transitive over every triple.
// - WITH .. ORDER BY uses it: over mixed types it gives RETURN's order.
// - The rows of knn(): a distance that is NaN is after every number.
//
// CANARY: REQ=REQ-AUDIT-SORT-TOTAL-ORDER; FEATURE="ValueOrdering"; ASPECT=TotalOrder; STATUS=TESTED; TEST=tests/test_audit_sort_total_order.zig; OWNER=execution; UPDATED=2026-12-23

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");

const execution = geode.execution;
const Value = geode.value_types.Value;
const NullsPolicy = geode.ast.OrderBy.NullsPolicy;
const compare = execution.compareValuesWithNullsPolicy;

fn dec(coeff: i128, scale: u8) Value {
    return .{ .Decimal = .{ .coeff = coeff, .scale = scale } };
}

/// Several values of each type whose values compare, and two of every other.
fn sampleValues(a: std.mem.Allocator) ![]const Value {
    const nan = std.math.nan(f64);
    const inf = std.math.inf(f64);
    const max = std.math.maxInt(i64);
    const min = std.math.minInt(i64);
    var out: std.ArrayList(Value) = .empty;
    try out.appendSlice(a, &.{
        .Null,
        .{ .Bool = false },
        .{ .Bool = true },
        .{ .Int = min },
        .{ .Int = -1 },
        .{ .Int = 0 },
        .{ .Int = 1 },
        .{ .Int = (1 << 53) + 1 },
        .{ .Int = max - 1 },
        .{ .Int = max },
        .{ .SmallInt = -1 },
        .{ .SmallInt = 2 },
        .{ .BigInt = 1 << 53 },
        .{ .BigInt = max },
        .{ .Real = 0.1 },
        .{ .Real = -0.0 },
        .{ .Real = std.math.nan(f32) },
        .{ .Double = nan },
        .{ .Double = -nan },
        .{ .Double = -inf },
        .{ .Double = inf },
        .{ .Double = -0.0 },
        .{ .Double = 0.0 },
        .{ .Double = 0.1 },
        .{ .Double = 1.0 },
        .{ .Double = 5e-324 },
        .{ .Double = 1e308 },
        .{ .Double = 9007199254740992.0 },
        .{ .Double = 9223372036854775807.0 },
        .{ .Double = 9223372036854774784.0 },
        dec(1, 1),
        dec(100, 3),
        dec(0, 200),
        dec(1, 255),
        dec(-1, 255),
        dec(std.math.maxInt(i128), 0),
        dec(std.math.maxInt(i128), 38),
        dec(std.math.minInt(i128), 0),
        dec(10000000000000000, 17),
        .{ .Str = "" },
        .{ .Str = "a" },
        .{ .Str = "10" },
        .{ .Str = "9" },
        .{ .Str = "\u{e9}" },
        .{ .Text = "e\u{301}" },
        .{ .Text = "f" },
        .{ .Str = "\xff\xfe" },
        .{ .Str = "\u{ff}" },
        .{ .Char = .{ .data = "a", .n = 1 } },
        .{ .Varchar = .{ .data = "b", .n = 4 } },
        .{ .Date = .{ .days_since_epoch = -1 } },
        .{ .Date = .{ .days_since_epoch = 1 } },
        .{ .UUID = .{ .bytes = @splat(0) } },
        .{ .UUID = .{ .bytes = @splat(1) } },
        .{ .UUID = .{ .bytes = @splat(255) } },
        .{ .Bytea = "a" },
        .{ .Bytea = "b" },
    });
    for ([_]i64{ min, -1, 0, 86_399_999_999, max }) |micros| {
        try out.append(a, .{ .Time = .{ .micros_since_midnight = micros } });
        try out.append(a, .{ .Timestamp = .{ .micros_since_epoch = micros } });
    }
    for ([_]u64{ 1, 2, 2 }) |id| {
        const node = try a.create(geode.graph_store.Node);
        node.id = id;
        const edge = try a.create(geode.graph_store.Edge);
        edge.id = id;
        try out.append(a, .{ .Node = node });
        try out.append(a, .{ .Edge = edge });
    }
    const items = try a.dupe(Value, &.{ .{ .Int = 1 }, .{ .Str = "a" } });
    try out.append(a, .{ .List = items });
    try out.append(a, .{ .List = items[0..1] });
    try out.append(a, .{ .List = items[0..0] });
    try out.append(a, .{ .Path = .{ .nodes = &.{}, .edges = &.{} } });
    try out.append(a, .{ .Path = .{ .nodes = &.{}, .edges = &.{} } });
    try out.append(a, .{ .ExtValue = .{ .Int = 1 } });
    try out.append(a, .{ .ExtValue = .{ .Str = "a" } });
    try out.append(a, .{ .ExtValue = .{ .Double = nan } });
    inline for (.{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 30, 0 }, .{ 0, 0, max }, .{ 0, 1, 0 }, .{ 0, 0, 86_400_000_000 } }) |v| {
        try out.append(a, .{ .Interval = .{ .months = v[0], .days = v[1], .micros = v[2] } });
    }
    // Every type is here; one whose values all rank equal needs no more.
    inline for (std.meta.fields(Value)) |f| {
        const tag = @field(std.meta.Tag(Value), f.name);
        const known = for (out.items) |v| {
            if (v == tag) break true;
        } else false;
        if (!known) for (0..2) |_| {
            const payload = try a.create(f.type);
            @memset(std.mem.asBytes(payload), 0);
            try out.append(a, @unionInit(Value, f.name, payload.*));
        };
    }
    return out.items;
}

test "the order of values is total over every triple of every type" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const values = try sampleValues(arena.allocator());
    var failed: usize = 0;
    for ([_]NullsPolicy{ .default, .first, .last }) |policy| {
        const n = values.len;
        const order = try arena.allocator().alloc(i8, n * n);
        for (values, 0..) |x, i| for (values, 0..) |y, j| {
            order[i * n + j] = compare(x, y, policy);
        };
        for (0..n) |i| for (0..n) |j| {
            if (order[i * n + j] != -order[j * n + i]) {
                if (failed < 20) std.debug.print("  not antisymmetric: {s} #{d}, {s} #{d}\n", .{ @tagName(values[i]), i, @tagName(values[j]), j });
                failed += 1;
            }
            if (order[i * n + j] > 0) continue;
            for (0..n) |k| {
                if (order[j * n + k] > 0) continue;
                // i <= j <= k: i <= k, and equal only when all three are.
                const ik = order[i * n + k];
                const both_equal = order[i * n + j] == 0 and order[j * n + k] == 0;
                if (ik > 0 or (ik == 0) != both_equal) {
                    if (failed < 20) std.debug.print("  not transitive: {s} #{d}, {s} #{d}, {s} #{d}\n", .{ @tagName(values[i]), i, @tagName(values[j]), j, @tagName(values[k]), k });
                    failed += 1;
                }
            }
        };
    }
    try testing.expectEqual(@as(usize, 0), failed);
}

fn run(allocator: std.mem.Allocator, query: []const u8) !execution.ExecutionResult {
    var parsed = try geode.parseGql(query, allocator);
    defer parsed.deinit();
    const catalog = try execution.ensureCatalogInstance(testing.allocator);
    const ctx = execution.ExecutionContext{ .catalog = catalog };
    return execution.executeStatementWithContext(allocator, parsed.program.statements[0], ctx);
}

/// `std.mem.sort` ends the process on an inconsistent order from about this
/// many rows on; with fewer the rows only come out in a wrong order.
const node_count = 2000;

/// CREATE statements for `node_count` nodes `:So` whose `k` is of eight kinds,
/// one of them a missing key, in no order.
fn mixedNodes(a: std.mem.Allocator) ![]const []const u8 {
    var statements: std.ArrayList([]const u8) = .empty;
    var prng = std.Random.DefaultPrng.init(20261223);
    const random = prng.random();
    var i: usize = 0;
    while (i < node_count) {
        var w: std.Io.Writer.Allocating = .init(a);
        try w.writer.writeAll("CREATE ");
        for (0..50) |at| {
            if (at != 0) try w.writer.writeAll(", ");
            const v = random.intRangeAtMost(i64, -40, 40);
            switch (random.uintLessThan(u8, 8)) {
                0 => try w.writer.print("(:So {{i: {d}, k: {d}}})", .{ i, v }),
                1 => try w.writer.print("(:So {{i: {d}, k: {d}.5}})", .{ i, v }),
                2 => try w.writer.print("(:So {{i: {d}, k: 's{d}'}})", .{ i, v }),
                3 => try w.writer.print("(:So {{i: {d}, k: {}}})", .{ i, v > 0 }),
                4 => try w.writer.print("(:So {{i: {d}, k: DATE '2026-01-{d:0>2}'}})", .{ i, @abs(v) % 28 + 1 }),
                5 => try w.writer.print("(:So {{i: {d}, k: [{d}, 'x']}})", .{ i, v }),
                6 => try w.writer.print("(:So {{i: {d}, k: {d}}})", .{ i, std.math.maxInt(i64) - @as(i64, @intCast(@abs(v))) }),
                else => try w.writer.print("(:So {{i: {d}}})", .{i}),
            }
            i += 1;
        }
        try statements.append(a, w.written());
    }
    return statements.items;
}

test "WITH .. ORDER BY over mixed types is RETURN's order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    defer execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    for (try mixedNodes(a)) |s| _ = try run(a, s);

    inline for (.{ "", " DESC" }) |direction| {
        const with = (try run(a, "MATCH (n:So) WITH n.k AS s ORDER BY s" ++ direction ++ " RETURN s")).rows;
        const returned = (try run(a, "MATCH (n:So) WHERE n.k IS NOT NULL RETURN n.k AS s ORDER BY s" ++ direction)).rows;
        try testing.expectEqual(@as(usize, node_count), with.len);
        // NULLs are first in both directions, as in RETURN.
        const nulls = with.len - returned.len;
        const null_rows, const values = .{ with[0..nulls], with[nulls..] };
        try testing.expect(nulls > 0);
        for (null_rows) |row| try testing.expect(row[0] == .Null);
        for (values, returned) |x, y| try testing.expectEqual(@as(i8, 0), compare(x[0], y[0], .default));
        const all = (try run(a, "MATCH (n:So) RETURN n.k AS s ORDER BY s" ++ direction)).rows;
        try testing.expectEqual(@as(usize, node_count), all.len);
        for (with, all) |x, y| try testing.expectEqual(@as(i8, 0), compare(x[0], y[0], .default));
        const page = (try run(a, "MATCH (n:So) WITH n.k AS s ORDER BY s" ++ direction ++ " SKIP 100 LIMIT 200 RETURN s")).rows;
        try testing.expectEqual(@as(usize, 200), page.len);
        for (page, with[100..300]) |x, y| try testing.expectEqual(@as(i8, 0), compare(x[0], y[0], .default));
    }
    // Elements, and a second key that decides between equal ones.
    for ([_][]const u8{
        "MATCH (n:So) WITH n ORDER BY n RETURN count(n) AS c",
        "MATCH (n:So) WITH n.k AS s, n.i AS i ORDER BY s, i DESC RETURN count(i) AS c",
        "MATCH (n:So) WITH n, n.k AS s ORDER BY s NULLS FIRST RETURN count(n) AS c",
    }) |q| try testing.expectEqual(@as(i64, node_count), (try run(a, q)).rows[0][0].Int);
}

test "knn() ranks a distance that is NaN after every number" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    defer execution.cleanupCatalogInstance();
    defer geode.graph_store.deinitGlobalStore();
    var prng = std.Random.DefaultPrng.init(7);
    var w: std.Io.Writer.Allocating = .init(a);
    try w.writer.writeAll("CREATE (:Sv {bad: false, sv: [1.0, 0.0]})");
    var finite: usize = 1;
    for (0..399) |i| {
        // Past the largest 32-bit float: infinite, so its cosine is NaN.
        const bad = prng.random().boolean();
        if (!bad) finite += 1;
        try w.writer.print(", (:Sv {{bad: {}, sv: [{s}, {d}.0]}})", .{ bad, if (bad) "1e200" else "1.0", (i * 37) % 101 });
    }
    _ = try run(a, w.written());
    const ids = (try run(a, "RETURN knn('sv', vectorf32([1.0, 0.5]), 400, 'cosine') AS ids")).rows[0][0].List;
    try testing.expectEqual(@as(usize, 400), ids.len);
    var good = std.AutoHashMap(i64, void).init(a);
    for ((try run(a, "MATCH (n:Sv) WHERE n.bad = false RETURN id(n) AS i")).rows) |row| try good.put(row[0].Int, {});
    try testing.expectEqual(finite, good.count());
    for (ids, 0..) |id, i| try testing.expectEqual(i < finite, good.contains(id.Int));
}

test "over QUIC: a WITH that sorts mixed types answers, and the server lives" {
    const allocator = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.Io.Threaded.global_single_threaded.io();
    const port = try util.getRandomPort();
    const addr = try util.formatAddr(a, port);
    const data_dir = try std.fmt.allocPrint(a, "/tmp/geode-sort-order-{d}", .{port});
    try std.Io.Dir.cwd().createDirPath(io, data_dir);
    defer std.Io.Dir.cwd().deleteTree(io, data_dir) catch {};
    var handle = try util.spawnServer(allocator, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir }, util.TestEnv.standard());
    defer handle.deinit();
    try util.waitForServerReady(allocator, addr, 30000);
    var client = try util.QuicProtoClient.connect(allocator, addr);
    defer client.deinit();
    client.watchServerLiveness(handle.child.id orelse return error.NoServerPid);
    var hello = try client.hello(allocator, util.defaultUsername(), util.defaultPassword());
    defer hello.deinit(allocator);
    try testing.expect(hello.success);
    for (try mixedNodes(a)) |s| {
        var r = try client.executeAndCollect(allocator, s, util.emptyParams(), 10);
        defer r.deinit(allocator);
        try testing.expectEqual(@as(?[]const u8, null), r.error_code);
    }
    for ([_][]const u8{ "MATCH (n) WITH n.k AS s ORDER BY s SKIP 1 LIMIT 2 RETURN s", "MATCH (n) WITH n.k AS s ORDER BY s DESC SKIP 1 LIMIT 2 RETURN s" }) |q| {
        var r = try client.executeAndCollect(allocator, q, util.emptyParams(), 10);
        defer r.deinit(allocator);
        try testing.expectEqual(@as(?[]const u8, null), r.error_code);
        try testing.expectEqual(@as(usize, 2), r.rows.len);
    }
}
