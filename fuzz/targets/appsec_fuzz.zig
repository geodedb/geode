//! Application-security fuzzing of the code that interprets untrusted text,
//! in this process, so `--fuzz` is guided by its coverage. Each target states
//! what an attacker must not get, not what the output looks like:
//!
//!   * GQL injection: a value quoted into a statement is that value, and the
//!     statement is still one RETURN;
//!   * evaluation: no function call, whatever its arguments, ends the process,
//!     also when they are binary parameters that are no value of their type,
//!     time-series calls over a stored series, or patterns of `=~`;
//!   * path traversal: a name an archive accepts stays under the restore
//!     directory;
//!   * script injection: no value closes the string a diagram puts it in;
//!   * log injection: an audit event is one line and one JSON object;
//!   * terminal injection: no value reaches a terminal as a control sequence;
//!   * bind policy: only a loopback address is taken for one;
//!   * outbound requests: no host the resolver reads as a private address is
//!     taken for a public one.
//!
//! The server itself, over the wire, is `appsec_wire_fuzz.zig`.

// CANARY: REQ=REQ-APPSEC-FUZZ-003; FEATURE="AppSecFuzz"; ASPECT=InterpreterTargets; STATUS=TESTED; TEST=test-appsec-fuzz; OWNER=security; UPDATED=2026-12-22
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
const Quoting = enum { single_backslash, single_doubled, double_backslash, double_doubled };

fn quote(a: std.mem.Allocator, value: []const u8, how: Quoting) ![]u8 {
    const q: u8 = switch (how) {
        .single_backslash, .single_doubled => '\'',
        .double_backslash, .double_doubled => '"',
    };
    const escape: u8 = switch (how) {
        .single_backslash, .double_backslash => '\\',
        .single_doubled, .double_doubled => q,
    };
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, q);
    for (value) |c| {
        if (c == q) try out.append(a, escape);
        if (c == '\\') try out.append(a, '\\');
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

fn jsonCell(a: std.mem.Allocator, value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, value, .{});
}

/// Outside a double-quoted string a diagram line holds only its own syntax;
/// a value that closed its string would put its bytes there.
fn expectQuotedAway(text: []const u8, escape: ?u8) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var in_string = false;
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            const c = line[i];
            if (in_string and escape != null and c == escape.?) {
                i += 1;
            } else if (c == '"') {
                in_string = !in_string;
            } else if (!in_string and (c == '<' or c == '\'' or c == '(' or c == '`' or c == '\\' or c < 0x20 or c >= 0x7f)) {
                std.debug.print("byte 0x{x} of a value is outside its string: {f}\n", .{ c, std.ascii.hexEscape(line, .lower) });
                return error.DiagramInjected;
            }
        }
        if (in_string) {
            std.debug.print("a value broke its string over a line: {f}\n", .{std.ascii.hexEscape(line, .lower)});
            return error.DiagramInjected;
        }
    }
}

fn fuzzDiagram(_: void, src: *Source) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const label = try src.payload(a, src.pickClass(), vars);
    const name = try src.payload(a, src.pickClass(), vars);
    const kind = try src.payload(a, src.pickClass(), vars);
    appsec.driver.note(name);
    if (!std.unicode.utf8ValidateSlice(label) or !std.unicode.utf8ValidateSlice(name) or !std.unicode.utf8ValidateSlice(kind)) return;
    var row: std.ArrayList([]const u8) = .empty;
    try row.append(a, try jsonCell(a, .{ .id = 1, .labels = [_][]const u8{label}, .properties = .{ .name = name } }));
    try row.append(a, try jsonCell(a, .{ .id = 2, .from = 1, .to = 1, .label = kind }));
    const rows = [_]std.ArrayList([]const u8){row};

    var mermaid: std.Io.Writer.Allocating = .init(a);
    try geode.query_result_accumulator.outputMermaidFormatFromRows(a, &rows, &mermaid.writer);
    try expectQuotedAway(mermaid.written(), null);
    // Mermaid renders a label as HTML: no tag but its own line break.
    var rest: []const u8 = mermaid.written();
    while (std.mem.indexOfScalar(u8, rest, '<')) |at| {
        if (!std.mem.startsWith(u8, rest[at..], "<br/>")) {
            std.debug.print("a tag reaches the diagram: {f}\n", .{std.ascii.hexEscape(mermaid.written(), .lower)});
            return error.ScriptInjected;
        }
        rest = rest[at + "<br/>".len ..];
    }

    var dot: std.Io.Writer.Allocating = .init(a);
    try geode.query_result_accumulator.outputDotFormatFromRows(a, &rows, &dot.writer);
    try expectQuotedAway(dot.written(), '\\');
}

test "appsec fuzz: no value leaves its string in a DOT or Mermaid diagram" {
    try appsec.run(void, {}, fuzzDiagram, 10000);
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

/// The reference: what the resolver would connect to is in 127.0.0.0/8 or ::1.
fn fuzzLoopback(_: void, src: *Source) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hosts = [_][]const u8{ "127.0.0.1", "127.0.0.1.evil.example", "127.1", "[::1]", "::1", "localhost", "localhost.evil.example", "0.0.0.0", "::", "::ffff:10.0.0.1", "10.0.0.1", "127.0.0.1.", "]127.0.0.1[", "127.0.0.256", "127..1" };
    var host: []const u8 = src.pick([]const u8, &hosts);
    if (src.oneIn(2)) {
        const at = src.below(host.len + 1);
        host = try std.mem.concat(a, u8, &.{ host[0..at], src.pick([]const u8, &.{ ".", "0", "1", "%", "[", "]", "@", "x", " ", "\x00" }), host[at..] });
    }
    appsec.driver.note(host);
    if (!geode.net_policy.isLoopbackHost(host)) return;
    if (std.mem.eql(u8, host, "localhost")) return;
    const bare = if (host.len > 2 and host[0] == '[' and host[host.len - 1] == ']') host[1 .. host.len - 1] else host;
    const addr = std.Io.net.IpAddress.parse(bare, 0) catch {
        std.debug.print("taken for loopback, but not an address: {f}\n", .{std.ascii.hexEscape(host, .lower)});
        return error.NotLoopback;
    };
    switch (addr) {
        .ip4 => |v4| if (v4.bytes[0] != 127) return error.NotLoopback,
        .ip6 => |v6| if (!std.mem.eql(u8, &v6.bytes, &([_]u8{0} ** 15 ++ [_]u8{1}))) return error.NotLoopback,
    }
}

test "appsec fuzz: only a loopback address passes for one" {
    try appsec.run(void, {}, fuzzLoopback, 20000);
}

/// Collects what the shell writes, through the calls it makes on stdout.
const ShellOut = struct {
    writer: *std.Io.Writer,
    pub fn writeStreamingAll(self: ShellOut, _: std.Io, bytes: []const u8) !void {
        try self.writer.writeAll(bytes);
    }
    pub fn writeAll(self: ShellOut, bytes: []const u8) !void {
        try self.writer.writeAll(bytes);
    }
};

/// The reference, apart from the code under test: a decoded character that a
/// terminal acts on, other than a tab and the line break that ends a row.
fn expectInert(format: []const u8, out: []const u8) !void {
    const view = std.unicode.Utf8View.init(out) catch return error.TerminalBytesInvalid;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        // A tab only moves the cursor on; messages keep theirs.
        '\n', '\r', '\t' => {},
        0...8, 11, 12, 14...0x1f, 0x7f...0x9f => {
            std.debug.print("{s} output holds U+{x:0>4}: {f}\n", .{ format, cp, std.ascii.hexEscape(out, .lower) });
            return error.TerminalInjection;
        },
        else => {},
    };
}

/// The fields of one CSV record (RFC 4180) at the start of `text`, which is
/// moved past it.
fn readCsvRecord(a: std.mem.Allocator, text: *[]const u8) ![]const []const u8 {
    var fields: std.ArrayList([]const u8) = .empty;
    var field: std.ArrayList(u8) = .empty;
    var in_quotes = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text.*[i];
        if (in_quotes) {
            if (c != '"') try field.append(a, c) else if (i + 1 < text.len and text.*[i + 1] == '"') {
                try field.append(a, '"');
                i += 1;
            } else in_quotes = false;
        } else switch (c) {
            '"' => in_quotes = true,
            ',' => try fields.append(a, try field.toOwnedSlice(a)),
            '\r' => {},
            '\n' => break,
            else => try field.append(a, c),
        }
    }
    text.* = text.*[@min(i + 1, text.len)..];
    try fields.append(a, try field.toOwnedSlice(a));
    return fields.items;
}

fn fuzzTerminal(_: void, src: *Source) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const render = geode.cli_transport_response;
    var texts: [3][]const u8 = undefined;
    for (&texts) |*t| {
        t.* = try src.payload(a, if (src.oneIn(2)) .terminal else src.pickClass(), vars);
        if (!std.unicode.utf8ValidateSlice(t.*)) t.* = "\u{9b}2J\x1b]0;x\x07";
    }
    const value, const name, const message = texts;
    appsec.driver.note(value);

    var row: std.ArrayList([]const u8) = .empty;
    try row.appendSlice(a, &.{ value, "second" });
    var rows: std.ArrayList(std.ArrayList([]const u8)) = .empty;
    try rows.append(a, row);
    var json_row: std.ArrayList(std.json.Value) = .empty;
    try json_row.appendSlice(a, &.{ .{ .string = value }, .{ .string = "second" } });
    var json_rows: std.ArrayList(std.ArrayList(std.json.Value)) = .empty;
    try json_rows.append(a, json_row);
    const columns = [_]render.ColumnInfo{ .{ .name = name, .type = "STRING" }, .{ .name = "b", .type = "STRING" } };

    for ([_]bool{ false, true }) |failed| {
        const view: render.TransportResponseView = .{
            .columns = &columns,
            .ordered = false,
            .order_keys = &.{},
            .status_class = if (failed) "42000" else "00000",
            .status_subclass = "",
            .additional_statuses = &.{},
            .flagger_findings = &.{},
            .has_error = failed,
            .error_message = message,
            .error_status = "42000",
            .result_kind = .rows,
            .result_payload = null,
        };
        for ([_][]const u8{ "table", "csv", "json" }) |format| {
            var out: std.Io.Writer.Allocating = .init(a);
            try render.renderTransportResponse(a, &out.writer, format, &rows, &json_rows, view);
            const text = out.written();
            if (failed or !std.mem.eql(u8, format, "csv")) try expectInert(format, text);
            if (failed) continue;
            if (format[0] == 't') {
                // Three rules, the header, the row and the count.
                if (std.mem.count(u8, text, "\n") != 6) return error.TableRowForged;
            } else if (format[0] == 'c') {
                // Data for a program: every byte is kept, inside its field.
                var rest: []const u8 = text;
                const header = try readCsvRecord(a, &rest);
                const record = try readCsvRecord(a, &rest);
                if (header.len != 2 or record.len != 2 or rest.len != 0) return error.CsvFieldForged;
                if (!std.mem.eql(u8, record[0], value) or !std.mem.eql(u8, header[0], name)) return error.CsvValueChanged;
            } else {
                const doc = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
                const shown = doc.object.get("rows").?.array.items[0].object;
                const first = shown.get(name) orelse return error.JsonForged;
                const want = if (std.mem.eql(u8, name, "b")) "second" else value;
                if (!std.mem.eql(u8, first.string, want) and !std.mem.eql(u8, first.string, value)) return error.JsonValueChanged;
            }

            // The same answer in the interactive shell, which reads it as JSON.
            var response: std.Io.Writer.Allocating = .init(a);
            try render.renderTransportResponse(a, &response.writer, "json", &rows, &json_rows, view);
            var shown: std.Io.Writer.Allocating = .init(a);
            const sink = ShellOut{ .writer = &shown.writer };
            const Format = enum { table, csv, json };
            _ = try geode.repl.repl_dispatch.extractAndDisplayResult(a, response.written(), sink, sink, std.meta.stringToEnum(Format, format).?);
            if (failed or format[0] != 'c') try expectInert(format, shown.written());
        }
    }
}

test "appsec fuzz: no value reaches the terminal as a control sequence" {
    try appsec.run(void, {}, fuzzTerminal, 10000);
}

/// Calls with the arguments each one takes, so the numbers reach the code
/// behind the type checks. `d` series, `i` integer, `a` aggregation,
/// `m` interpolation method.
const series_calls = [_][2][]const u8{
    .{ "CALL geode.ts.insert(", "dii" },
    .{ "CALL geode.ts.range(", "dii" },
    .{ "CALL geode.ts.last(", "d" },
    .{ "CALL geode.ts.bucket_avg(", "diii" },
    .{ "CALL geode.ts.sample_by(", "diiia" },
    .{ "RETURN timeseries.value(", "di" },
    .{ "RETURN timeseries.last_value(", "d" },
    .{ "RETURN timeseries.value_at(", "di" },
    .{ "RETURN timeseries.sample_by(", "diiia" },
    .{ "RETURN timeseries.time_bucket(", "diii" },
    .{ "RETURN timeseries.interpolate(", "dim" },
    .{ "RETURN timeseries.moving_avg(", "dii" },
    .{ "RETURN timeseries.rate(", "di" },
    .{ "RETURN timeseries.derivative(", "di" },
    .{ "RETURN timeseries.change_points(", "diiii" },
    .{ "RETURN timeseries.extract_features(", "dii" },
    .{ "RETURN timeseries.matrix_profile(", "diii" },
    .{ "RETURN timeseries.z_normalize(", "dii" },
    .{ "RETURN timeseries.invariants(", "dii" },
};
const edge_ints = [_]i64{ 0, 1, -1, 2, 3, 7, 10, 60, 255, 256, 999, 1000, 1 << 31, 1 << 62, std.math.maxInt(i64), std.math.maxInt(i64) - 1, -std.math.maxInt(i64) };
var series_answered: u64 = 0;

fn fuzzTimeseries(ctx: *const Interp, src: *Source) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const call = src.pick([2][]const u8, &series_calls);
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, call[0]);
    for (call[1], 0..) |kind, i| {
        if (i > 0) try text.appendSlice(a, ", ");
        switch (kind) {
            'd' => try text.print(a, "{d}, 'm'", .{src.below(3)}),
            'a' => try text.print(a, "'{s}'", .{src.pick([]const u8, &.{ "avg", "sum", "min", "max", "count", "first", "last", "none" })}),
            'm' => try text.print(a, "'{s}'", .{src.pick([]const u8, &.{ "linear", "step", "nearest" })}),
            else => try text.print(a, "{d}", .{src.pick(i64, &edge_ints)}),
        }
    }
    try text.appendSlice(a, ")");
    appsec.driver.note(text.items);
    var parsed = try geode.parseGql(text.items, a);
    defer parsed.deinit();
    _ = ctx.exec(a, parsed.program.statements[0]) catch return;
    series_answered += 1;
}

test "appsec fuzz: no time-series call ends or stalls the process" {
    var ctx = try Interp.init();
    defer ctx.deinit();
    var store = geode.timeseries.Store.init(std.heap.smp_allocator);
    defer store.deinit();
    geode.eval.setGlobalTimeseriesStore(&store);
    defer geode.eval.setGlobalTimeseriesStore(null);
    const far = std.math.maxInt(i64);
    try store.insertMany(.{ .device_id = 1, .metric = "m" }, &.{ .{ .ts = -far, .value = -far }, .{ .ts = 0, .value = far }, .{ .ts = 10, .value = 3 }, .{ .ts = far, .value = far } });
    for (0..64) |i| try store.insertMany(.{ .device_id = 2, .metric = "m" }, &.{.{ .ts = @intCast(i * 10), .value = @intCast(i % 7) }});
    series_answered = 0;
    try appsec.run(*const Interp, &ctx, fuzzTimeseries, 5000);
    if (series_answered == 0) return error.EvaluatorNotReached;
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

/// The reference is the C library: whatever it reads `host` as (it takes
/// "127.1", "0x7f000001" and "2130706433") is where a request would go.
fn fuzzPublicHost(_: void, src: *Source) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host: []const u8 = undefined;
    if (src.oneIn(2)) {
        // One address in one of the forms inet_aton reads.
        const ip = src.pick(u32, &.{ 0x7f000001, 0x7fffffff, 0x0a000001, 0xac100001, 0xac1fffff, 0xc0a80101, 0xa9fea9fe, 0, 0x64400001, 0xffffffff, 0x08080808 });
        const b: [4]u8 = @bitCast(@byteSwap(ip));
        host = switch (src.below(8)) {
            0 => try std.fmt.allocPrint(a, "{d}", .{ip}),
            1 => try std.fmt.allocPrint(a, "0x{x}", .{ip}),
            2 => try std.fmt.allocPrint(a, "0{o}", .{ip}),
            3 => try std.fmt.allocPrint(a, "{d}.{d}", .{ b[0], ip & 0xffffff }),
            4 => try std.fmt.allocPrint(a, "{d}.{d}.{d}", .{ b[0], b[1], ip & 0xffff }),
            5 => try std.fmt.allocPrint(a, "0{o}.0x{x}.{d}.{d}", .{ b[0], b[1], b[2], b[3] }),
            6 => try std.fmt.allocPrint(a, "[::ffff:{d}.{d}.{d}.{d}]", .{ b[0], b[1], b[2], b[3] }),
            else => try std.fmt.allocPrint(a, "::ffff:{x}:{x}", .{ ip >> 16, ip & 0xffff }),
        };
    } else host = src.pick([]const u8, &.{ "localhost", "example.com", "[::1]", "[fe80::1]", "fd00::1", "127.0.0.1", "ff02::1", "2606:4700::1111", "metadata.google.internal" });
    if (src.oneIn(3)) {
        const at = src.below(host.len + 1);
        host = try std.mem.concat(a, u8, &.{ host[0..at], src.pick([]const u8, &.{ ".", "0", "x", "[", "]", "%", ":", " " }), host[at..] });
    }
    appsec.driver.note(host);
    if (!geode.net_policy.isPublicHost(host)) return;
    const bare = if (host.len > 2 and host[0] == '[' and host[host.len - 1] == ']') host[1 .. host.len - 1] else host;
    var hints = std.mem.zeroes(std.c.addrinfo);
    hints.flags.NUMERICHOST = true;
    var found: ?*std.c.addrinfo = null;
    if (@intFromEnum(std.c.getaddrinfo(try a.dupeZ(u8, bare), null, &hints, &found)) != 0) return;
    defer if (found) |f| std.c.freeaddrinfo(f);
    const sa = (found orelse return).addr orelse return;
    var v4: ?[4]u8 = null;
    var private = false;
    if (sa.family == std.posix.AF.INET) {
        v4 = @bitCast(@as(*const std.posix.sockaddr.in, @ptrCast(@alignCast(sa))).addr);
    } else {
        const v6 = @as(*const std.posix.sockaddr.in6, @ptrCast(@alignCast(sa))).addr;
        if (std.mem.allEqual(u8, v6[0..10], 0) and v6[10] == 0xff and v6[11] == 0xff) v4 = v6[12..16].* else private = v6[0] < 0x20 or v6[0] >= 0xfc;
    }
    if (v4) |b| private = b[0] == 0 or b[0] == 10 or b[0] == 127 or b[0] == 255 or (b[0] == 172 and b[1] >= 16 and b[1] < 32) or
        (b[0] == 192 and b[1] == 168) or (b[0] == 169 and b[1] == 254) or (b[0] == 100 and b[1] >= 64 and b[1] < 128);
    if (!private) return;
    std.debug.print("taken for a public host: {f}\n", .{std.ascii.hexEscape(host, .lower)});
    return error.ServerSideRequestForged;
}

test "appsec fuzz: no private address passes for a public host" {
    try appsec.run(void, {}, fuzzPublicHost, 20000);
}
