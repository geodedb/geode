// What a long query costs before it runs (audit 2026-12-22): the parser holds
// at most `max_parse_arena_bytes`, refused where it is taken, and a text twice
// as long takes about twice as long to parse and check.
//
// `LET z = 1, a0 = z, a1 = z, ... RETURN z` became one chain part per
// definition, each with a copy of the ones before it: 34 KB of text held
// 839 MB, past the 64 MiB limit, which was looked at only now and then. The
// variables of a MATCH before a LET or FOR were compared each with each, and
// the scope check copied the list of names for each name.
//
// CANARY: REQ=REQ-AUDIT-PARSE-COST; FEATURE="ParseLimits"; ASPECT=NearLinearCost; STATUS=TESTED; TEST=tests/test_audit_parse_cost.zig; OWNER=parser; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const geode = @import("geode");
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");

const testing = std.testing;

/// `#` in `unit` and `unit2`, each repeated n times, is its number.
const Shape = struct {
    pre: []const u8 = "",
    unit: []const u8,
    mid: []const u8 = "",
    unit2: []const u8 = "",
    post: []const u8 = "",

    fn text(self: Shape, a: std.mem.Allocator, n: usize) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, self.pre);
        try repeat(a, &out, self.unit, n);
        try out.appendSlice(a, self.mid);
        if (self.unit2.len > 0) try repeat(a, &out, self.unit2, n);
        try out.appendSlice(a, self.post);
        return out.items;
    }

    fn repeat(a: std.mem.Allocator, out: *std.ArrayList(u8), unit: []const u8, n: usize) !void {
        for (0..n) |i| {
            var parts = std.mem.splitScalar(u8, unit, '#');
            try out.appendSlice(a, parts.first());
            while (parts.next()) |part| {
                try out.print(a, "{d}", .{i});
                try out.appendSlice(a, part);
            }
        }
    }
};

const shapes = [_]Shape{
    // LET
    .{ .pre = "LET z = 1", .unit = ", a# = z", .post = " RETURN z" },
    .{ .pre = "LET z = 1", .unit = ", a# = z", .post = " RETURN *" },
    .{ .pre = "LET z = 1", .unit = ", a# = z", .post = " MATCH (n) RETURN n, z" },
    .{ .pre = "LET z = 1", .unit = ", a# = 1", .post = " RETURN z" },
    .{ .pre = "LET z = 1", .unit = ", a# = {k: [z, 1]}", .post = " RETURN z" },
    .{ .pre = "LET $z = 1", .unit = ", $a# = $z", .post = " RETURN $z" },
    .{ .pre = "MATCH (z) LET y = z.x", .unit = ", a# = y", .post = " RETURN y" },
    .{ .pre = "MATCH (z)", .unit = " LET a# = z.x", .post = " RETURN z" },
    .{ .pre = "RETURN 1 AS z NEXT LET y = z", .unit = ", a# = y", .post = " RETURN y" },
    .{ .pre = "CALL { LET z = 1", .unit = ", a# = z", .post = " RETURN z } RETURN z" },
    .{ .pre = "MATCH (n) WHERE n.x IN (LET z = 1", .unit = ", a# = z", .post = " RETURN z) RETURN n" },
    // MATCH, and what copies its variables
    .{ .pre = "MATCH (z)", .unit = ", (a#)", .post = " LET q = 1 RETURN q" },
    .{ .pre = "MATCH (z)", .unit = ", (a#)", .post = " LET q = z.x, r = q RETURN r" },
    .{ .pre = "MATCH (z)", .unit = ", (a#)", .post = " FOR q IN [1] RETURN q" },
    .{ .pre = "MATCH (z)", .unit = ", (a#)", .post = " WITH * RETURN z" },
    .{ .pre = "MATCH (z)", .unit = ", (a#)", .post = " RETURN *" },
    .{ .pre = "MATCH (z)", .unit = ", (a#)", .post = " DELETE z" },
    .{ .pre = "MATCH (z)", .unit = ", p# = (a#)", .post = " RETURN 1 AS o ORDER BY z.x" },
    .{ .pre = "MATCH (z)", .unit = "-[r#:T]->(a#)", .post = " RETURN 1" },
    .{ .unit = "MATCH (n#) ", .post = "RETURN 1" },
    .{ .unit = "MATCH (n#) WHERE n#.x = 1 ", .post = "RETURN 1" },
    .{ .pre = "MATCH (n) ", .unit = "OPTIONAL MATCH (n#) ", .post = "RETURN 1" },
    .{ .pre = "MATCH (n", .unit = ":A#", .post = ") RETURN n" },
    .{ .pre = "MATCH (n)-[:A", .unit = "|A#", .post = "]->() RETURN n" },
    .{ .pre = "MATCH (n) WHERE n.x = 1", .unit = " OR n.x = #", .post = " RETURN n" },
    .{ .pre = "MATCH (n) WHERE n.x IN [1", .unit = ", #", .post = "] RETURN n" },
    // WITH, FOR, RETURN, ORDER BY, GROUP BY, NEXT
    .{ .pre = "WITH 1 AS z", .unit = ", 1 AS a#", .post = " RETURN z" },
    .{ .pre = "WITH 1 AS z", .unit = ", 1 AS a#", .post = " ORDER BY z RETURN z" },
    .{ .pre = "WITH 1 AS z", .unit = ", 1 AS a#", .post = " WITH * RETURN z" },
    .{ .pre = "MATCH (n) WITH n.x AS z", .unit = ", n.a# AS a#", .post = " WHERE z = 1 RETURN z" },
    .{ .pre = "FOR x IN [1] ", .unit = "FOR x# IN [1] ", .post = "RETURN x" },
    .{ .pre = "RETURN 1 AS z", .unit = ", 1 AS a#" },
    .{ .pre = "RETURN 1 AS z", .unit = ", 1 AS a#", .post = " NEXT RETURN z" },
    .{ .pre = "RETURN 1 AS z", .unit = ", 1 AS a#", .post = " NEXT YIELD z RETURN z" },
    .{ .pre = "RETURN 1 AS z", .unit = ", 1 AS a#", .post = " ORDER BY z" },
    .{ .pre = "RETURN 1 AS z", .unit = ", 1 AS a#", .post = " UNION RETURN 1 AS z" },
    .{ .pre = "RETURN 1 AS a", .unit = " NEXT RETURN a" },
    .{ .pre = "MATCH (n) RETURN n.x", .unit = ", n.a#", .post = " ORDER BY n.x" },
    .{ .pre = "MATCH (n) RETURN n.x AS x ORDER BY n.x", .unit = ", n.a#" },
    .{ .pre = "MATCH (n) RETURN n.x", .unit = ", count(n.a#)", .post = " GROUP BY n.x" },
    .{ .pre = "MATCH (n) RETURN count(*) AS c GROUP BY n.x", .unit = ", n.a#" },
    .{ .pre = "MATCH (n) WITH n.x AS x, count(*) AS c GROUP BY n.x", .unit = ", n.a#", .post = " RETURN x" },
    // Writes
    .{ .pre = "MATCH (n) SET n.x = 1", .unit = ", n.a# = 1" },
    .{ .pre = "MATCH (n) SET n.x = 1", .unit = " SET n.a# = 1" },
    .{ .pre = "MATCH (n) REMOVE n.x", .unit = ", n.a#" },
    .{ .pre = "MATCH (z) DELETE z", .unit = ", z" },
    .{ .pre = "CREATE (z)", .unit = ", (a#:L {x: #})" },
    .{ .pre = "CREATE (z)", .unit = " CREATE (a#:L {x: #})" },
    .{ .pre = "INSERT (z)", .unit = ", (a#:L {x: #})" },
    .{ .pre = "CREATE (z {q: 1", .unit = ", a#: #", .post = "})" },
    .{ .pre = "MERGE (n:A {x: 1", .unit = ", a#: 1", .post = "})" },
    .{ .pre = "MERGE (n:A {x: 1}) ON CREATE SET n.y = 1", .unit = ", n.a# = 1" },
    // Expressions
    .{ .pre = "RETURN {q: 1", .unit = ", a#: #", .post = "}" },
    .{ .pre = "RETURN {q: 1}", .unit = ", {a#: [#, {b: #}]}" },
    .{ .pre = "RETURN [1", .unit = ", #", .post = "]" },
    .{ .pre = "RETURN f(1", .unit = ", #", .post = ")" },
    .{ .pre = "RETURN CASE", .unit = " WHEN # = 1 THEN 1", .post = " END" },
    .{ .pre = "RETURN '", .unit = "''", .post = "'" },
    .{ .pre = "RETURN 1", .unit = " /* x */" },
    .{ .pre = "RETURN ", .unit = "(" },
    .{ .pre = "RETURN ", .unit = "[" },
    .{ .pre = "RETURN ", .unit = "{a:" },
    .{ .pre = "RETURN ", .unit = "NOT " },
    .{ .pre = "RETURN ", .unit = "- " },
    // Two long lists, each looked up in the other
    .{ .pre = "MATCH (n) RETURN DISTINCT n.x", .unit = ", n.a#", .mid = " ORDER BY n.x", .unit2 = ", n.a#" },
    .{ .pre = "MATCH (n) RETURN DISTINCT 1 + n.x AS x", .unit = ", 1 + n.a# AS a#", .mid = " ORDER BY 1 + n.x", .unit2 = ", 1 + n.a#" },
    .{ .pre = "MATCH (n) RETURN count(*) AS c", .unit = ", n.a#", .mid = " GROUP BY n.x", .unit2 = ", n.a#" },
    .{ .pre = "MATCH (z)", .unit = ", (a#)", .mid = " RETURN 1 AS o", .unit2 = ", a#.x AS x#" },
    .{ .pre = "MATCH (z)", .unit = ", (a#)", .mid = " CREATE (y)", .unit2 = ", (b#:L)" },
    .{ .pre = "MATCH (z)", .unit = ", (a#)", .mid = " WITH z", .unit2 = ", a# AS b#", .post = " MATCH (b7) RETURN z" },
    .{ .pre = "MATCH (z)", .unit = ", (a#)", .mid = " SET z.q = 1", .unit2 = ", a#.x = 1" },
    .{ .pre = "MATCH (z)", .unit = ", (a#)", .mid = " DELETE z", .unit2 = ", a#" },
    .{ .pre = "LET $z = 1", .unit = ", $a# = $z", .mid = " RETURN $z", .unit2 = ", $a#" },
    .{ .pre = "LET z = 1", .unit = ", a# = z", .mid = " RETURN z", .unit2 = ", a#" },
    // Statements and the rest
    .{ .unit = "RETURN 1;" },
    .{ .pre = "RETURN 1", .unit = " UNION RETURN 1" },
    .{ .pre = "WITH c0 AS (RETURN 1 AS x)", .unit = ", d# AS (RETURN 1 AS x)", .post = " RETURN 1" },
    .{ .pre = "WITH a(", .unit = "b#, ", .post = "c) AS (RETURN 1) RETURN 1" },
    .{ .pre = "VALUES (1)", .unit = ", (#)" },
    .{ .pre = "CALL db.labels() YIELD label", .unit = ", a#" },
    .{ .pre = "CREATE GRAPH TYPE t AS { a STRING", .unit = ", a# STRING", .post = " }" },
};

/// Counts what is held; the memory is `child`'s.
const Counting = struct {
    child: std.mem.Allocator,
    used: usize = 0,
    peak: usize = 0,

    fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn hold(self: *Counting, old: usize, new: usize) void {
        self.used = self.used + new - old;
        self.peak = @max(self.peak, self.used);
    }
    fn alloc(ctx: *anyopaque, len: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const out = self.child.rawAlloc(len, al, ra) orelse return null;
        self.hold(0, len);
        return out;
    }
    fn resize(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(mem, al, len, ra)) return false;
        self.hold(mem.len, len);
        return true;
    }
    fn remap(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        const out = self.child.rawRemap(mem, al, len, ra) orelse return null;
        self.hold(mem.len, len);
        return out;
    }
    fn free(ctx: *anyopaque, mem: []u8, al: std.mem.Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(ctx));
        self.child.rawFree(mem, al, ra);
        self.used -= mem.len;
    }
};

/// The CPU time of this thread in microseconds: another build's load does not
/// count.
fn cpuMicros() i64 {
    const io = std.Io.Threaded.global_single_threaded.io();
    return @intCast(@divTrunc(std.Io.Clock.cpu_thread.now(io).nanoseconds, 1000));
}

const max_parse_bytes = 64 * 1024 * 1024;

const Cost = struct { parse_us: i64, check_us: i64, peak: usize, answer: []const u8 };

fn costOf(text: []const u8) !Cost {
    var best: Cost = undefined;
    for (0..3) |round| {
        var counting = Counting{ .child = std.heap.smp_allocator };
        const a = counting.allocator();
        const t0 = cpuMicros();
        var outcome = try geode.parseGqlOutcome(text, a, .{});
        defer outcome.deinit();
        const t1 = cpuMicros();
        // The parser's arena; its error message is a few bytes.
        const peak = counting.peak;
        const answer: []const u8 = switch (outcome) {
            .Ok => |*ok| if (geode.execution.param_check.checkProgram(&ok.program, &.{}, &.{})) |_| "ran" else |err| @errorName(err),
            .Err => |e| e.code,
        };
        const t2 = cpuMicros();
        if (round == 0 or t2 - t0 < best.parse_us + best.check_us) best = .{ .parse_us = t1 - t0, .check_us = t2 - t1, .peak = peak, .answer = answer };
        // Not worth a second look.
        if (t2 - t0 < 20_000) break;
    }
    return best;
}

const show_all = false;

fn tooSlow(cost: Cost, before_us: i64) bool {
    const total = cost.parse_us + cost.check_us;
    return total > 100_000 and total > 3 * before_us;
}

test "a query twice as long takes about twice as long, and never more than 64 MiB" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    geode.execution.initEvaluator();
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    var wrong: usize = 0;
    for (shapes) |shape| {
        var last: ?Cost = null;
        var n: usize = 256;
        while (n <= 65_536) : (n *= 2) {
            _ = arena.reset(.retain_capacity);
            const text = try shape.text(arena.allocator(), n);
            var cost = try costOf(text);
            var before: i64 = if (last) |l| l.parse_us + l.check_us else cost.parse_us + cost.check_us;
            // Below 100 ms the noise is as large as the growth; past it one
            // measurement may still be off. The half is measured again with
            // it: a loaded host does not run at one speed, and a half timed
            // in a fast moment makes the growth look larger than it is.
            var tries: usize = 1;
            while (tries < 3 and tooSlow(cost, before)) : (tries += 1) {
                if (last != null) {
                    const half = try costOf(try shape.text(arena.allocator(), n / 2));
                    before = half.parse_us + half.check_us;
                }
                cost = try costOf(text);
            }
            const total = cost.parse_us + cost.check_us;
            const slow = tooSlow(cost, before);
            const large = cost.peak > max_parse_bytes + 64 * 1024;
            if (slow or large or show_all) std.debug.print("{s}{s}..{s}{s}{s} x {d} ({d} KB): parsed in {d} ms, checked in {d} ms, {d} KB held, {s}; half of it {d} ms{s}\n", .{ shape.pre, shape.unit, shape.mid, shape.unit2, shape.post, n, text.len / 1024, @divTrunc(cost.parse_us, 1000), @divTrunc(cost.check_us, 1000), cost.peak / 1024, cost.answer, @divTrunc(before, 1000), if (slow or large) "  WRONG" else "" });
            if (slow or large) wrong += 1;
            if (total > 1_500_000) break; // enough to see the growth
            last = cost;
        }
    }
    try testing.expectEqual(0, wrong);
}

test "many parameters are looked up by name" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = try a.alloc([]const u8, 40_000);
    for (names, 0..) |*name, i| name.* = try std.fmt.allocPrint(a, "a{d}", .{i});
    var outcome = try geode.parseGqlOutcome(try (Shape{ .pre = "RETURN 1 AS o", .unit = ", $a# AS b#" }).text(a, names.len), a, .{});
    defer outcome.deinit();
    const began = cpuMicros();
    try geode.execution.param_check.checkProgram(&outcome.Ok.program, names, &.{});
    const took = cpuMicros() - began;
    std.debug.print("{d} parameters: {d} ms\n", .{ names.len, @divTrunc(took, 1000) });
    try testing.expect(took < 3_000_000);
    try testing.expectError(error.MissingParameter, geode.execution.param_check.checkProgram(&outcome.Ok.program, names[1..], &.{}));
}

test "the parser's memory limit is the arena's, whatever it held before, and ends with the parse" {
    // Every allocation past the limit is refused as the limit, not as the
    // host's memory running out.
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const text = try (Shape{ .pre = "RETURN {q: 1", .unit = ", a#: [#, #, #]", .post = "}" }).text(arena.allocator(), 400_000);
    var counting = Counting{ .child = std.heap.smp_allocator };
    var outcome = try geode.parseGqlOutcome(text, counting.allocator(), .{});
    defer outcome.deinit();
    try testing.expectEqualStrings("54000", outcome.Err.code);
    try testing.expectEqualStrings("parsing the request needs more than 64 MiB", outcome.Err.msg);
    try testing.expect(counting.peak <= max_parse_bytes + 64 * 1024);
    // The host's own refusal is still an error of its own.
    var none = testing.FailingAllocator.init(std.heap.smp_allocator, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, geode.parseGqlOutcome("LET a = 1, b = a RETURN b", none.allocator(), .{}));
}

const Client = union(enum) {
    quic: *util.QuicProtoClient,
    grpc: *util.GrpcProtoClient,

    fn run(self: Client, query: []const u8) !util.ExecResult {
        return switch (self) {
            .quic => |c| c.executeAndCollectWithTimeout(testing.allocator, query, util.emptyParams(), 100, 120),
            .grpc => |c| c.executeAndCollect(testing.allocator, query, util.emptyParams(), 100),
        };
    }
};

/// Of `/proc/<pid>/status`, in KB.
fn statusKb(pid: std.posix.pid_t, field: []const u8) !usize {
    var path: [64]u8 = undefined;
    var buf: [8192]u8 = undefined;
    const text = try std.Io.Dir.cwd().readFile(std.Io.Threaded.global_single_threaded.io(), try std.fmt.bufPrint(&path, "/proc/{d}/status", .{pid}), &buf);
    const at = std.mem.indexOf(u8, text, field) orelse return error.NoField;
    var words = std.mem.tokenizeAny(u8, text[at + field.len ..], ": \t");
    return std.fmt.parseInt(usize, words.next().?, 10);
}

fn nowMs() i64 {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
}

test "a server answers a long LET and a LET after a long MATCH quickly, in little memory" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var root = try scratch.ScratchDir.create("audit-parse-cost");
    defer root.remove();
    const addr = try util.formatAddr(a, try util.getRandomPort());
    defer a.free(addr);
    const listen = try util.formatAddr(a, try util.getRandomTcpPort());
    defer a.free(listen);
    const with_grpc = util.grpc_plaintext_served;
    const args = [_][]const u8{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", root.path(), "--listen-grpc", listen };
    var server = try util.spawnServer(a, args[0..if (with_grpc) 8 else 6], &.{"GEODE_GRPC_ALLOW_PLAINTEXT_FALLBACK=1"});
    defer server.deinit();
    try util.waitForServerReady(a, addr, 120_000);
    const pid = server.child.id orelse return error.ServerEnded;

    var quic = try util.QuicProtoClient.connect(a, addr);
    defer quic.deinit();
    var hello = try quic.hello(a, util.defaultUsername(), util.defaultPassword());
    defer hello.deinit(a);
    var rpc: util.GrpcProtoClient = undefined;
    if (with_grpc) {
        rpc = try util.GrpcProtoClient.connect(a, listen);
        var h = try rpc.hello(a, util.defaultUsername(), util.defaultPassword());
        defer h.deinit(a);
    }
    defer if (with_grpc) rpc.deinit();
    const both = [_]Client{ .{ .quic = &quic }, .{ .grpc = &rpc } };

    const Case = struct { shape: Shape, n: usize, code: ?[]const u8 = null, value: ?i64 = null };
    const dependent = Shape{ .pre = "LET z = 7", .unit = ", a# = z", .post = " RETURN z" };
    const linked = Shape{ .pre = "LET a0 = 0, b = 0", .unit = ", c# = b + #", .post = " RETURN c100 AS c" };
    const summed = Shape{ .pre = "LET z = 1", .unit = ", a# = sum(z)", .post = " RETURN a7 AS c" };
    const grouped = Shape{ .pre = "FOR x IN [5, 5] LET z = x", .unit = ", a# = z", .post = ", n = count(*), m = n RETURN m" };
    const cases = [_]Case{
        .{ .shape = dependent, .n = 1000, .value = 7 },
        .{ .shape = dependent, .n = 2000, .value = 7 },
        .{ .shape = dependent, .n = 4000, .value = 7 },
        .{ .shape = linked, .n = 4000, .value = 100 },
        .{ .shape = summed, .n = 4000, .value = 1 },
        .{ .shape = grouped, .n = 4000, .value = 2 },
        // Past the most definitions one such LET holds.
        .{ .shape = dependent, .n = 4096, .code = "54000" },
        .{ .shape = dependent, .n = 100_000, .code = "54000" },
        .{ .shape = .{ .pre = "MATCH (z:None)", .unit = ", (a#)", .post = " LET q = 1 RETURN q" }, .n = 8000 },
        .{ .shape = .{ .pre = "MATCH (z:None)", .unit = ", (a#)", .post = " FOR q IN [1] RETURN q" }, .n = 8000 },
    };
    var texts = std.heap.ArenaAllocator.init(a);
    defer texts.deinit();
    // The thread pools, the caches.
    for (both[0..if (with_grpc) 2 else 1]) |c| {
        var r = try c.run("LET a = 1, b = a RETURN b");
        r.deinit(a);
    }
    const base = try statusKb(pid, "VmHWM");
    var wrong: usize = 0;
    for (cases) |case| for (both[0..if (with_grpc) 2 else 1]) |c| {
        _ = texts.reset(.retain_capacity);
        const text = try case.shape.text(texts.allocator(), case.n);
        const began = nowMs();
        var r = try c.run(text);
        defer r.deinit(a);
        const ms = nowMs() - began;
        const grown = try statusKb(pid, "VmHWM") - base;
        const code_ok = if (case.code) |want| r.error_code != null and std.mem.eql(u8, want, r.error_code.?) else r.error_code == null;
        const value_ok = if (case.value) |want| r.rows.len == 1 and util.testValueEqual(.{ .int = want }, r.rows[0][0]) else true;
        std.debug.print("{t}: {s}{s} x {d} ({d} KB): {s}, {d} ms, peak +{d} MB\n", .{ c, case.shape.pre, case.shape.unit, case.n, text.len / 1024, r.error_code orelse "ran", ms, grown / 1024 });
        if (!code_ok or !value_ok or ms > 10_000 or grown > 400 * 1024) {
            std.debug.print("  WRONG: {s}\n", .{r.error_message orelse ""});
            wrong += 1;
        }
    };
    try testing.expectEqual(0, wrong);
    try testing.expect(util.processAlive(pid));
}

/// Memory from an allocator that never grows a block where it lies, as when
/// what follows the block is taken; it counts what is held.
const Pinned = struct {
    held: usize = 0,
    peak: usize = 0,

    fn allocator(self: *Pinned) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Pinned = @ptrCast(@alignCast(ctx));
        const out = std.heap.smp_allocator.rawAlloc(len, alignment, ra) orelse return null;
        self.held += len;
        self.peak = @max(self.peak, self.held);
        return out;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Pinned = @ptrCast(@alignCast(ctx));
        self.held -= memory.len;
        std.heap.smp_allocator.rawFree(memory, alignment, ra);
    }
};

/// `k` items of a chain of 4088 additions each.
fn wideReturn(a: std.mem.Allocator, k: usize) ![]const u8 {
    var q: std.ArrayList(u8) = .empty;
    try q.appendSlice(a, "MATCH (n:C) RETURN ");
    for (0..k) |i| {
        if (i > 0) try q.appendSlice(a, ", ");
        try q.appendSlice(a, "n.v");
        for (0..4088) |_| try q.appendSlice(a, " + 0");
        try q.print(a, " AS x{d}", .{i});
    }
    return q.items;
}

test "whether the memory limit refuses a text does not depend on where its blocks lie" {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    // Under the limit, but not in blocks that grow by half each time. A long
    // text has its block at once; `retry` takes the same text the way a short
    // one goes, refused first.
    const Parser = geode.gql.parser.Parser;
    defer Parser.test_reserve_from_text_bytes = null;
    var pinned: Pinned = .{};
    const under = try wideReturn(arena.allocator(), 80);
    const over = try wideReturn(arena.allocator(), 128);
    for ([_]bool{ false, true }) |retry| {
        Parser.test_reserve_from_text_bytes = if (retry) std.math.maxInt(usize) else null;
        var parsed = try geode.parseGql(under, pinned.allocator());
        parsed.deinit();
        try testing.expectEqual(0, pinned.held);
        // Over it: still refused, and no more held either way.
        try testing.expectError(error.ParseMemoryLimit, geode.parseGql(over, pinned.allocator()));
        try testing.expectEqual(0, pinned.held);
    }
    try testing.expect(pinned.peak <= max_parse_bytes + 64 * 1024);
}
