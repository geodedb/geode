//! Application-security fuzzing of the code that interprets untrusted text,
//! in this process, so `--fuzz` is guided by its coverage. Each target states
//! what an attacker must not get, not what the output looks like:
//!
//!   * GQL injection: a value quoted into a statement is that value, and the
//!     statement is still one RETURN;
//!   * evaluation: no function call, whatever its arguments, ends the process,
//!     also when they are binary parameters that are no value of their type, or
//!     patterns of `=~`;
//!   * path traversal: a name an archive accepts stays under the restore
//!     directory;
//!   * log injection: an audit event is one line and one JSON object.
//!
//! The server itself, over the wire, is `appsec_wire_fuzz.zig`.

// CANARY: REQ=REQ-APPSEC-FUZZ-003; FEATURE="AppSecFuzz"; ASPECT=InterpreterTargets; STATUS=TESTED; TEST=test-appsec-fuzz; OWNER=security; UPDATED=2026-12-29
const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const appsec = @import("appsec");
const schema = @import("schema");

const Source = appsec.Source;
const execution = geode.execution;
const graph_store = geode.graph_store;

const vars: appsec.payloads.Vars = .{ .mark = "geode_appsec_mark", .dir = "/nonexistent/geode_appsec", .port = 9 };

const Interp = struct {
    tmp: testing.TmpDir,
    data_dir: []u8,
    ctx: execution.ExecutionContext,

    fn init() !Interp {
        execution.initEvaluator();
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const data_dir = try tmp.dir.realPathFileAlloc(std.Io.Threaded.global_single_threaded.io(), ".", std.heap.smp_allocator);
        graph_store.setDataDirOverride(std.heap.smp_allocator, data_dir);
        _ = graph_store.getGlobalStore(std.heap.smp_allocator);
        return .{
            .tmp = tmp,
            .data_dir = data_dir,
            .ctx = .{ .catalog = try execution.ensureCatalogInstance(std.heap.smp_allocator) },
        };
    }

    fn deinit(self: *Interp) void {
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        graph_store.setDataDirOverride(std.heap.smp_allocator, null);
        self.tmp.cleanup();
    }

    fn exec(self: *const Interp, a: std.mem.Allocator, stmt: geode.ast.Statement) !execution.ExecutionResult {
        const prev = geode.query_arena.pushScratchAllocator(a);
        defer geode.query_arena.popScratchAllocator(prev);
        const prev_ctx = execution.pushActiveContext(&self.ctx);
        defer execution.popActiveContext(prev_ctx);
        return execution.executeStatementWithContext(a, stmt, self.ctx);
    }
};

/// How a client may write a string literal; each must round-trip any value.
const Quoting = enum(u8) { single = '\'', double = '"' };

fn quote(a: std.mem.Allocator, value: []const u8, how: Quoting) ![]u8 {
    const q = @intFromEnum(how);
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, q);
    for (value) |c| {
        if (c == q or c == '\\') try out.append(a, '\\');
        try out.append(a, c);
    }
    try out.append(a, q);
    return out.items;
}

fn fuzzLiteral(ctx: *const Interp, src: *Source) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = try src.payload(a, src.pickClass(), vars);
    // A doubled quote is read as one, also when it is not the literal's own.
    for ([_][]const u8{ "''", "\"\"" }) |doubled| if (std.mem.indexOf(u8, value, doubled) != null) return;
    const how = src.pick(Quoting, std.enums.values(Quoting));
    const text = try std.fmt.allocPrint(a, "RETURN {s} AS v", .{try quote(a, value, how)});
    appsec.driver.note(text);

    var parsed = geode.parseGql(text, a) catch |err| {
        std.debug.print("a quoted value ({s}) does not parse: {s}\n  statement: {f}\n", .{ @tagName(how), @errorName(err), std.ascii.hexEscape(text, .lower) });
        return error.QuotedValueNotParsed;
    };
    defer parsed.deinit();
    if (parsed.program.statements.len != 1) {
        std.debug.print("a quoted value made {d} statements: {f}\n", .{ parsed.program.statements.len, std.ascii.hexEscape(text, .lower) });
        return error.StatementInjected;
    }
    const res = try ctx.exec(a, parsed.program.statements[0]);
    if (res.rows.len != 1 or res.rows[0].len != 1 or res.rows[0][0] != .Str) return error.ShapeInjected;
    if (!std.mem.eql(u8, res.rows[0][0].Str, value)) {
        std.debug.print("a quoted value ({s}) changed:\n  sent {f}\n  got  {f}\n", .{ @tagName(how), std.ascii.hexEscape(value, .lower), std.ascii.hexEscape(res.rows[0][0].Str, .lower) });
        return error.QuotedValueChanged;
    }
}

test "appsec fuzz: a value quoted into a statement stays a value" {
    var ctx = try Interp.init();
    defer ctx.deinit();
    try appsec.run(*const Interp, &ctx, fuzzLiteral, 4000);
}

const operators = [_][]const u8{ "+", "-", "*", "/", "%", "||", "=", "<>", "<", ">=", "AND", "OR", "IN", "STARTS WITH", "CONTAINS", "^" };

const odd_arguments = [_][]const u8{
    "date('9999-12-31')",                                 "date('0001-01-01')",       "datetime('9999-12-31T23:59:59Z')",
    "duration('P9999999999Y')",                           "duration('-P1D')",         "duration('PT9223372036854775807S')",
    "'P1Y'",                                              "'\u{1F600}\u{301}'",       "'192.168.0.1/33'",
    "'::ffff:0:0/129'",                                   "'POINT(1e308 -1e308)'",    "'[1,2'",
    "'{\"a\":'",                                          "[1, 2, 3]",                "[1.5, NULL, 'x']",
    "{a: 1}",                                             "'%_%_%_%_%_%_%_%_%_%_%b'", "'(a+)+$'",
    "'aaaaaaaaaaaaaaaaaaaaaaaa'",                         "decimal('1e999')",         "decimal('0.0000000000000000001')",
    "decimal('170141183460469231731687303715884105727')", "1.7976931348623157e308",   "VectorF32([1.0, 2.0])",
    "'sha256'",                                           "'day'",
};

/// An expression: a call of a real function, an operator, or a leaf at the
/// edge of what the types hold.
fn expression(a: std.mem.Allocator, src: *Source, depth: usize, out: *std.ArrayList(u8)) !void {
    switch (if (depth == 0) 0 else src.below(6)) {
        0 => try out.appendSlice(a, src.pick([]const u8, appsec.payloads.table(.overflow))),
        1 => try out.appendSlice(a, src.pick([]const u8, &odd_arguments)),
        2 => {
            try out.append(a, '(');
            try expression(a, src, depth - 1, out);
            try out.print(a, " {s} ", .{src.pick([]const u8, &operators)});
            try expression(a, src, depth - 1, out);
            try out.append(a, ')');
        },
        else => {
            const f = geode.function_arity.entries[src.below(geode.function_arity.entries.len)];
            const max: usize = f.max orelse f.min + 3;
            const n = f.min + src.below(max - f.min + 1);
            try out.print(a, "{s}(", .{f.name});
            for (0..n) |i| {
                if (i > 0) try out.appendSlice(a, ", ");
                try expression(a, src, depth - 1, out);
            }
            try out.append(a, ')');
        },
    }
}

fn fuzzExpression(ctx: *const Interp, src: *Source) anyerror!void {
    // Bounded, so a small argument that asks for gigabytes is an error here
    // rather than the machine's problem.
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "RETURN ");
    try expression(a, src, 1 + src.below(3), &text);
    try text.appendSlice(a, " AS v");
    appsec.driver.note(text.items);
    expressions.tried += 1;
    var parsed = geode.parseGql(text.items, a) catch return;
    defer parsed.deinit();
    expressions.parsed += 1;
    _ = ctx.exec(a, parsed.program.statements[0]) catch return;
    expressions.evaluated += 1;
}

/// How far the generated expressions get: a target whose inputs all stop at
/// the parser passes without testing the evaluator.
var expressions: struct { tried: u64 = 0, parsed: u64 = 0, evaluated: u64 = 0 } = .{};

test "appsec fuzz: no expression ends the process" {
    var ctx = try Interp.init();
    defer ctx.deinit();
    try appsec.run(*const Interp, &ctx, fuzzExpression, 20000);
    if (expressions.tried > 1000 and (expressions.parsed < expressions.tried / 4 or expressions.evaluated < expressions.tried / 20)) {
        std.debug.print("{d} expressions: {d} parsed, {d} evaluated\n", .{ expressions.tried, expressions.parsed, expressions.evaluated });
        return error.EvaluatorNotReached;
    }
    if (std.c.getenv("GEODE_FUZZ_STATS") != null) std.debug.print("{d} expressions: {d} parsed, {d} evaluated\n", .{ expressions.tried, expressions.parsed, expressions.evaluated });
}

fn fuzzStatementText(_: void, src: *Source) anyerror!void {
    const templates = [_][2][]const u8{
        .{ "MATCH (n:A {k: '", "'}) RETURN n" },
        .{ "MATCH (n) WHERE n.x = ", " RETURN n.x ORDER BY n.x LIMIT 5" },
        .{ "CALL geode.fts.search('", "', 'x') YIELD node, score RETURN node" },
        .{ "CREATE USER ", " SET PASSWORD 'x'" },
        .{ "MATCH (`", "`) RETURN 1" },
        .{ "RETURN 1 AS \"", "\"" },
        .{ "MATCH p = (a)-[:R*1..3]->(b", ") RETURN p" },
        .{ "", "" },
    };
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = src.pick([2][]const u8, &templates);
    const text = try std.mem.concat(a, u8, &.{ t[0], try src.payload(a, src.pickClass(), vars), t[1] });
    appsec.driver.note(text);
    var outcome = try geode.parseGqlOutcome(text, a, .{});
    outcome.deinit();
}

test "appsec fuzz: no statement text ends the parser" {
    try appsec.run(void, {}, fuzzStatementText, 20000);
}

fn fuzzArchiveName(_: void, src: *Source) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const name = try src.payload(a, .traversal, vars);
    appsec.driver.note(name);
    if (!geode.graph_archive.isSafeArchiveEntryName(name)) return;
    const base = "/restore/target";
    const resolved = try std.fs.path.resolvePosix(a, &.{ base, name });
    if (!std.mem.startsWith(u8, resolved, base ++ "/") or std.mem.indexOfScalar(u8, name, 0) != null) {
        std.debug.print("accepted archive entry {f} is {s}\n", .{ std.ascii.hexEscape(name, .lower), resolved });
        return error.PathEscaped;
    }
}

test "appsec fuzz: an accepted archive entry stays under the restore directory" {
    try appsec.run(void, {}, fuzzArchiveName, 20000);
}

fn fuzzAudit(_: void, src: *Source) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Event = geode.security.audit.AuditEvent;
    var details = std.StringHashMap([]const u8).init(a);
    const key = try src.payload(a, .log, vars);
    const value = try src.payload(a, src.pickClass(), vars);
    try details.put(key, value);
    const action = try src.payload(a, .log, vars);
    var ev = Event{
        .timestamp = 1790436718780,
        .event_type = .access_denied,
        .severity = .warning,
        .tenant_id = try src.payload(a, .log, vars),
        .user_id = 7,
        .session_id = try src.payload(a, .log, vars),
        .resource = .{ .type = "graph", .id = "g", .name = "g", .graph = "g", .table = null },
        .action = action,
        .result = .failure,
        .reason = try src.payload(a, .log, vars),
        .ip_address = "127.0.0.1",
        .details = details,
    };
    appsec.driver.note(action);
    var out: std.Io.Writer.Allocating = .init(a);
    try Event.writeCanonicalJson(&out.writer, "geode", &ev);
    const line = std.mem.trimEnd(u8, out.written(), "\n");
    if (std.mem.indexOfAny(u8, line, "\r\n") != null) return error.AuditLineSplit;
    const doc = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{ .duplicate_field_behavior = .@"error" }) catch |err| {
        std.debug.print("audit line is not one JSON object ({s}): {s}\n", .{ @errorName(err), line });
        return error.AuditForged;
    };
    const kind = (doc.object.get("event_type") orelse return error.AuditForged).string;
    if (!std.mem.eql(u8, kind, "access_denied")) return error.AuditForged;
}

test "appsec fuzz: an audit event is one line and one object" {
    try appsec.run(void, {}, fuzzAudit, 10000);
}

const wire_types = [_][]const u8{
    "ARRAY",     "BIT",  "BYTEA",   "CHAR",  "CIDR",  "DATE", "DECIMAL", "DOMAIN", "GEOMETRY",  "HASH",        "INET", "INTERVAL", "JSON",
    "JSONB",     "LIST", "MACADDR", "MONEY", "POINT", "REAL", "TIME",    "TIMETZ", "TIMESTAMP", "TIMESTAMPTZ", "UUID", "VARCHAR",  "VECTORF32",
    "VECTORI32", "x",
};

/// Lengths and numbers a binary value may claim to have.
const claims = [_]u64{ 0, 1, 2, 7, 0x7f, 0xff, 0xffff, 0x1000_0000, 0x7fff_ffff, 0xffff_ffff, 0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000, 0xffff_ffff_ffff_ffff, 3_600_000_000, 86_400_000_000 };

/// The bytes of a value: a type tag, then fields that are plausible one by one.
fn wireBytes(a: std.mem.Allocator, src: *Source) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    switch (src.below(8)) {
        // Well-known binary geometry: byte order, kind, counts, coordinates.
        0 => {
            try out.appendSlice(a, &.{ src.byte() % 3, 1 + src.byte() % 7, 0, 0, 0 });
            for (0..src.below(3)) |_| try out.print(a, "{s}", .{std.mem.asBytes(&@as(u32, @truncate(src.pick(u64, &claims))))});
        },
        // JSONB, nested.
        1 => {
            var doc: std.ArrayList(u8) = .empty;
            const depth = src.pick(usize, &.{ 0, 1, 63, 64, 65, 300, 20000 });
            try doc.appendSlice(a, "{\"a\":");
            try doc.appendNTimes(a, '[', depth);
            try doc.appendNTimes(a, ']', depth);
            try doc.append(a, '}');
            try out.append(a, 0x30);
            try out.appendSlice(a, std.mem.asBytes(&@as(u32, @intCast(doc.items.len))));
            try out.appendSlice(a, doc.items);
        },
        // An array: tag, element tag, dimensions, count, elements.
        2 => {
            try out.appendSlice(a, &.{ 0x36, 0x20 + src.byte() % 0x20, src.byte() % 3 });
            try out.appendSlice(a, std.mem.asBytes(&@as(u32, @intCast(src.below(9)))));
        },
        else => try out.append(a, if (src.oneIn(4)) src.byte() else 0x01 + src.byte() % 0x3f),
    }
    for (0..src.below(5)) |_| switch (src.below(4)) {
        0 => try out.appendSlice(a, std.mem.asBytes(&src.pick(u64, &claims))),
        1 => try out.appendSlice(a, std.mem.asBytes(&@as(u32, @truncate(src.pick(u64, &claims))))),
        2 => try out.appendSlice(a, src.pick([]const u8, &.{ "a", "$.a", "\x01\x00\x00\x00a", "{}", "[1]" })),
        else => for (0..src.below(9)) |_| try out.append(a, src.byte()),
    };
    return out.items;
}

fn wireValue(a: std.mem.Allocator, src: *Source, depth: usize) !schema.Value {
    if (depth > 0 and src.oneIn(5)) {
        var list: std.ArrayList(schema.Value) = .empty;
        for (0..src.below(4)) |_| try list.append(a, try wireValue(a, src, depth - 1));
        return .{ .kind = .{ .list_val = .{ .values = list } } };
    }
    const type_name = src.pick([]const u8, &wire_types);
    return .{ .kind = .{ .ext_val = .{
        .type_name = type_name,
        .data = if (src.oneIn(4)) .{ .text = try src.payload(a, .overflow, vars) } else .{ .bytes = try wireBytes(a, src) },
    } } };
}

/// Call real functions on parameters as a client could frame them: the bytes
/// name a type and need not be a value of it.
fn fuzzWireValue(ctx: *const Interp, src: *Source) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sent: std.ArrayList(schema.Param) = .empty;
    var text: std.ArrayList(u8) = .empty;
    const shapes = [_][2][]const u8{
        .{ "RETURN ", " AS v" },
        .{ "FOR x IN [$p0, $p0, 1] RETURN x ORDER BY -x", "" },
        .{ "FOR x IN [$p0, $p0] RETURN DISTINCT x, count(*) AS n", "" },
        .{ "RETURN $p0 AS v", "" },
        .{ "RETURN toString($p0) AS v", "" },
        .{ "RETURN CAST($p0 AS TIMESTAMP) AS v", "" },
        .{ "RETURN $p0 = $p0 AS v", "" },
    };
    const shape = shapes[if (src.oneIn(3)) src.below(shapes.len) else 0];
    try text.appendSlice(a, shape[0]);
    var used: usize = 1;
    if (shape[1].len > 0) {
        const f = geode.function_arity.entries[src.below(geode.function_arity.entries.len)];
        used = f.min + src.below((f.max orelse f.min + 3) - f.min + 1);
        try text.print(a, "{s}(", .{f.name});
        for (0..used) |i| {
            if (i > 0) try text.appendSlice(a, ", ");
            if (i > 0 and src.oneIn(2)) try expression(a, src, 0, &text) else try text.print(a, "$p{d}", .{i});
        }
        try text.print(a, "){s}", .{shape[1]});
    }
    for (0..used) |i| try sent.append(a, .{ .name = try std.fmt.allocPrint(a, "p{d}", .{i}), .value = try wireValue(a, src, 2) });
    appsec.driver.note(text.items);
    errdefer std.debug.print("{s}\n", .{text.items});
    const bound = geode.proto_util.parseParams(a, sent.items) catch return;
    wire_bound += 1;
    var parsed = geode.parseGql(text.items, a) catch return;
    defer parsed.deinit();
    var with = ctx.*;
    with.ctx.query_param_names = bound.names;
    with.ctx.query_param_values = bound.values;
    _ = with.exec(a, parsed.program.statements[0]) catch return;
    wire_evaluated += 1;
}
var wire_bound: u64 = 0;
var wire_evaluated: u64 = 0;

test "appsec fuzz: no binary parameter ends the process" {
    var ctx = try Interp.init();
    defer ctx.deinit();
    wire_bound = 0;
    wire_evaluated = 0;
    try appsec.run(*const Interp, &ctx, fuzzWireValue, 20000);
    if (std.c.getenv("GEODE_FUZZ_STATS") != null) std.debug.print("{d} parameter sets bound, {d} evaluated\n", .{ wire_bound, wire_evaluated });
    if (wire_bound == 0 or wire_evaluated == 0) return error.EvaluatorNotReached;
}

/// `=~` on any text and pattern ends, in time that is linear in each.
fn fuzzPattern(_: void, src: *Source) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var pattern: std.ArrayList(u8) = .empty;
    if (src.oneIn(2)) try pattern.append(a, '^');
    const items = [_][]const u8{ "a", "b", ".", "[ab]", "[^a]", "[a-", "\\.", "\\", "*", "+", "?", ".*", "a?", "[ab]+", "$", "(", "|" };
    for (0..1 + src.below(12)) |_| {
        const item = src.pick([]const u8, &items);
        for (0..if (src.oneIn(4)) 1 + src.below(200) else 1) |_| try pattern.appendSlice(a, item);
    }
    if (src.oneIn(2)) try pattern.append(a, '$');
    var text: std.ArrayList(u8) = .empty;
    try text.appendNTimes(a, 'a', src.pick(usize, &.{ 0, 1, 3, 30, 3000 }));
    if (src.oneIn(2)) try text.append(a, src.byte());
    appsec.driver.note(pattern.items);
    _ = geode.eval.matchSimplePattern(a, text.items, pattern.items) catch |err| switch (err) {
        error.InvalidArgs => return,
        else => return err,
    };
}

test "appsec fuzz: every pattern match ends" {
    try appsec.run(void, {}, fuzzPattern, 5000);
}
