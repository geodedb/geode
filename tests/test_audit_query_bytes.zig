// Audit 2026-12-22: no bytes a client sends as a query, a parameter or a name
// may end the server.
//
// A query with a byte that is not UTF-8 right after a letter of a word, as a
// client that sends Latin-1 writes it (`MATCH (n:Stra\xdfe)`), ended
// `geode serve`: the lexer read words with std.unicode.Utf8Iterator, which
// panics on such a byte. Any logged-in user could send it.
//
// `RETURN \u{663} AS x NEXT RETURN x` never ended: the lexer took a digit of
// another script as the start of a number and gave a token without any text,
// again and again, to a loop that reads tokens to the end of the text. One
// thread of the server ran on, also after the client had left.
//
// A name in quotes may hold any bytes, as it could before: data stored under
// such a name must stay in reach.
//
// CANARY: REQ=REQ-AUDIT-QUERY-BYTES; FEATURE="GQLLexer"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_query_bytes.zig; OWNER=parser; UPDATED=2026-12-24
const std = @import("std");
const builtin = @import("builtin");
const geode = @import("geode");
const schema = @import("schema");
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");

const testing = std.testing;
const Random = std.Random;

const queries = [_][]const u8{
    "MATCH (n:Strasse {name: 'x'}) WHERE n.größe > 1 RETURN n.name AS straße ORDER BY n.name LIMIT 5",
    "MATCH (a:Person)-[r:KNOWS]->(b) WHERE a.name = \"Zoë\" RETURN a, `r x`, b.age + 1.5e3 AS y",
    "FOR x IN [1, 2, 3] RETURN x, upper('ß'), DATE '2026-12-24' AS d",
    "LET é = 1 RETURN é, $größe",
    "CREATE (:Ort {`plz und ort`: 'Köln', n: 1})",
    "EXPLAIN MATCH (n) RETURN count(*)",
    "RETURN 1 AS x NEXT RETURN x",
    "WITH a(b, c) AS (MATCH (n) RETURN n.x, 1) RETURN b",
    "MATCH (n) RETURN n.a1 AS b, 2.5 AS c NEXT YIELD b, c RETURN b + 12 AS nextval",
};

/// Digits and numbers of all Unicode classes (Nd, Nl, No), and what a query
/// may have around them.
const digits = [_][]const u8{
    "\u{663}", "\u{6f5}", "\u{967}", "\u{9e8}", "\u{e53}", "\u{ff13}", "\u{1d7d9}", "\u{104a3}",
    "\u{2167}", "\u{3007}", "\u{3021}", "\u{10140}", // Nl
    "\u{b2}", "\u{bd}", "\u{2460}", "\u{2074}", "\u{1f100}", // No
    "7",      " NEXT ", "next",     "e",        ".",
};

/// One of `queries` with bytes put in, taken out or changed, or cut off.
fn mutate(a: std.mem.Allocator, r: Random) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, queries[r.uintLessThan(usize, queries.len)]);
    for (0..r.intRangeAtMost(u8, 1, 4)) |_| {
        const at = r.uintAtMost(usize, text.items.len);
        // Mostly bytes that begin or continue a UTF-8 sequence.
        const byte = if (r.uintLessThan(u8, 4) == 0) r.int(u8) else 0x80 | r.int(u8);
        switch (r.uintLessThan(u8, 9)) {
            6, 7, 8 => try text.insertSlice(a, at, digits[r.uintLessThan(usize, digits.len)]),
            0, 1, 2 => try text.insert(a, at, byte),
            3 => if (at < text.items.len) {
                text.items[at] = byte;
            },
            4 => if (at < text.items.len) {
                _ = text.orderedRemove(at);
            },
            else => text.items.len = at,
        }
    }
    return text.items;
}

test "a word ends before a byte that is not UTF-8, and the refusal names it" {
    const a = testing.allocator;
    const Case = struct { text: []const u8, message: []const u8 };
    for ([_]Case{
        .{ .text = "MATCH (n:Stra\xdfe) RETURN n", .message = "the query text is not UTF-8: byte 0xDF at line 1 col 14; the client must send its text in UTF-8" },
        .{ .text = "MATCH (n:P)\nRETURN n.gr\xf6\xdfe", .message = "the query text is not UTF-8: byte 0xF6 at line 2 col 12; the client must send its text in UTF-8" },
        // Cut off within a character.
        .{ .text = "MATCH (stra\xc3", .message = "the query text is not UTF-8: byte 0xC3 at line 1 col 12; the client must send its text in UTF-8" },
    }) |case| {
        var outcome = try geode.parseGqlOutcome(case.text, a, .{});
        switch (outcome) {
            .Ok => |*ok| {
                ok.deinit();
                return error.Parsed;
            },
            .Err => |e| {
                defer if (e.msg_allocator) |m| m.free(e.msg);
                try testing.expectEqualStrings(case.message, e.msg);
                try testing.expectEqualStrings("42000", e.code);
            },
        }
    }
    // A character no word holds is another error.
    switch (try geode.parseGqlOutcome("MATCH (n) RETURN \u{20ac}", a, .{})) {
        .Ok => return error.Parsed,
        .Err => |e| {
            defer if (e.msg_allocator) |m| m.free(e.msg);
            try testing.expect(std.mem.indexOf(u8, e.msg, "not UTF-8") == null);
        },
    }
}

/// Ends the test when a text takes more than ten seconds: nothing stops a
/// parser that runs on.
const Watch = struct {
    /// The text being read, and since when; 0: none.
    since_ms: std.atomic.Value(i64) = .init(0),
    text: []const u8 = "",
    done: std.atomic.Value(bool) = .init(false),
    slowest_ms: i64 = 0,

    fn begin(self: *Watch, text: []const u8) void {
        self.text = text;
        self.since_ms.store(nowMs(), .release);
    }

    fn end(self: *Watch) void {
        self.slowest_ms = @max(self.slowest_ms, nowMs() - self.since_ms.swap(0, .acq_rel));
    }

    fn run(self: *Watch) void {
        while (!self.done.load(.acquire)) {
            sleepMs(100);
            const since = self.since_ms.load(.acquire);
            if (since == 0 or nowMs() - since < 10_000) continue;
            std.debug.print("this text does not end: \"{f}\"\n", .{std.zig.fmtString(self.text)});
            std.process.exit(1);
        }
    }
};

fn nowMs() i64 {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
}

fn sleepMs(ms: u64) void {
    std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(@intCast(ms)), .awake) catch {};
}

test "every token takes some of the text, whatever character it begins with" {
    const Lexer = geode.gql.lexer.Lexer;
    var text: [64]u8 = undefined;
    var c: u21 = 0;
    while (c < 0x110000) : (c += 1) {
        if (c >= 0xD800 and c < 0xE000) continue;
        var seq: [4]u8 = undefined;
        const char = seq[0..try std.unicode.utf8Encode(c, &seq)];
        const src = try std.fmt.bufPrint(&text, "RETURN {s} AS x{s} NEXT 1{s}", .{ char, char, char });
        var lx = Lexer{ .src = src };
        while (true) {
            const before = lx.idx;
            const token = lx.next();
            if (token.kind == .eof) break;
            if (lx.idx <= before or (token.lexeme.len == 0 and token.kind != .string_lit)) {
                std.debug.print("U+{X:0>4}: an empty token at {d}\n", .{ c, before });
                return error.EmptyToken;
            }
            if (token.kind == .integer_lit or token.kind == .float_lit) {
                for (token.lexeme) |b| try testing.expect(b < 0x80);
            }
        }
    }
}

test "a digit of another script begins no number, and the refusal names it" {
    const a = testing.allocator;
    var watch: Watch = .{};
    const watcher = try std.Thread.spawn(.{}, Watch.run, .{&watch});
    defer {
        watch.done.store(true, .release);
        watcher.join();
    }
    for ([_][2][]const u8{
        .{ "RETURN \u{663} AS x", "unexpected character U+0663 at line 1 col 8; a number is written with the digits 0 to 9" },
        .{ "RETURN \u{663} AS x NEXT RETURN x", "unexpected character U+0663 at line 1 col 8; a number is written with the digits 0 to 9" },
        .{ "RETURN 1 AS x\nNEXT RETURN \u{ff13} AS nextval", "unexpected character U+FF13 at line 2 col 13; a number is written with the digits 0 to 9" },
        // The column counts characters.
        .{ "RETURN 'x' AS gr\u{f6}\u{df}e, \u{967}", "unexpected character U+0967 at line 1 col 22; a number is written with the digits 0 to 9" },
        .{ "RETURN 1\u{663}", "unexpected character U+0663 at line 1 col 9; a number is written with the digits 0 to 9" },
        .{ "WITH a(\u{663}", "unexpected character U+0663 at line 1 col 8; a number is written with the digits 0 to 9" },
        .{ "RETURN \u{bd} NEXT RETURN 1", "unexpected character U+00BD at line 1 col 8" },
        .{ "MATCH (n) RETURN \u{20ac}", "unexpected character U+20AC at line 1 col 18" },
    }) |case| {
        watch.begin(case[0]);
        var outcome = try geode.parseGqlOutcome(case[0], a, .{});
        watch.end();
        defer outcome.deinit();
        if (outcome == .Ok) return error.Parsed;
        try testing.expectEqualStrings(case[1], outcome.Err.msg);
        try testing.expectEqualStrings("42000", outcome.Err.code);
    }
    // An invalid token that is more, or less, than one character.
    for ([_][]const u8{ "RETURN DATE '\u{e9}t\u{e9} 2026'", "RETURN DATE '\u{e9}t'", "RETURN DATETIME '\u{663}\u{663}'", "RETURN TIME '\xe9'", "RETURN DATE '\xf0\x9f'", "RETURN DATE ''", "RETURN `\u{e9}t\u{e9}" }) |text| {
        watch.begin(text);
        var outcome = try geode.parseGqlOutcome(text, a, .{});
        watch.end();
        defer outcome.deinit();
        if (outcome == .Ok) return error.Parsed;
        try testing.expectEqualStrings("42000", outcome.Err.code);
        try testing.expect(std.unicode.utf8ValidateSlice(outcome.Err.msg));
    }
    // Within a word it is a part of the word.
    const text = "RETURN 1 AS x\u{663} NEXT RETURN x\u{663}";
    watch.begin(text);
    var outcome = try geode.parseGqlOutcome(text, a, .{});
    watch.end();
    defer outcome.deinit();
    try testing.expect(outcome == .Ok);
}

test "a refusal that quotes a name of any bytes is UTF-8" {
    const a = testing.allocator;
    var outcome = try geode.parseGqlOutcome("CREATE INDEX i FOR (n:L) ON (n.v) USING vector WITH (`gr\xf6\xdfe` = 1)", a, .{});
    defer outcome.deinit();
    if (outcome == .Ok) return error.Parsed;
    try testing.expect(std.mem.indexOf(u8, outcome.Err.msg, "unknown index parameter 'gr??e'") != null);
    try testing.expect(std.unicode.utf8ValidateSlice(outcome.Err.msg));

    const proto_util = geode.proto_util;
    defer proto_util.change_stored = false;
    for ([_]bool{ false, true }) |stored| {
        proto_util.change_stored = stored;
        const told = try proto_util.dupeErrorMessage(a, "no such name: gr\xf6\xdfe, gr\u{f6}\u{df}e");
        defer a.free(told);
        try testing.expect(std.mem.startsWith(u8, told, "no such name: gr??e, gr\u{f6}\u{df}e"));
        try testing.expectEqual(stored, told.len > 40);
    }
}

test "no bytes panic the parser, every text ends, and every refusal is UTF-8" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var prng = Random.DefaultPrng.init(0x20261224);
    const r = prng.random();
    var refused: usize = 0;
    var watch: Watch = .{};
    const watcher = try std.Thread.spawn(.{}, Watch.run, .{&watch});
    defer {
        watch.done.store(true, .release);
        watcher.join();
    }
    const rounds = 30_000;
    for (0..rounds) |round| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const text = try mutate(a, r);
        errdefer std.debug.print("round {d}: \"{f}\"\n", .{ round, std.zig.fmtString(text) });
        watch.begin(text);
        defer watch.end();
        switch (try geode.parseGqlOutcome(text, a, .{})) {
            .Ok => {},
            .Err => |e| {
                refused += 1;
                try testing.expect(std.unicode.utf8ValidateSlice(e.msg));
            },
        }
    }
    std.debug.print("{d} of {d} texts refused, the slowest read in {d} ms\n", .{ refused, rounds, watch.slowest_ms });
    try testing.expect(refused > rounds / 2 and refused < rounds);
}

test "a name that is not UTF-8 folds to an error, not a panic" {
    try testing.expectError(error.InvalidUtf8, geode.unicode_tables.caseFoldToUpper(testing.allocator, "a\xaa"));
    try testing.expectError(error.InvalidUtf8, geode.unicode_tables.caseFoldToUpper(testing.allocator, "a\xc3"));
}

/// Counted, so that one run names them all.
var wrong_answers: usize = 0;

const Client = union(enum) {
    quic: *util.QuicProtoClient,
    grpc: *util.GrpcProtoClient,

    /// The client frees the parameters.
    fn run(self: Client, query: []const u8, params: std.ArrayList(schema.Param)) !util.ExecResult {
        return switch (self) {
            .quic => |c| c.executeAndCollectWithTimeout(testing.allocator, query, params, 100, 60),
            .grpc => |c| c.executeAndCollect(testing.allocator, query, params, 100),
        };
    }

    /// The one value of the answer's one row, which must be there.
    fn expectOne(self: Client, query: []const u8, column: ?[]const u8, want: util.TestValue) void {
        self.checkOne(query, column, want) catch |err| {
            std.debug.print("{t}: \"{f}\": {t}\n", .{ self, std.zig.fmtString(query), err });
            wrong_answers += 1;
        };
    }

    /// The statement answers `want` (null: no error).
    fn expectCode(self: Client, query: []const u8, want: ?[]const u8) !void {
        const got = try self.code(query, null);
        if (if (want) |w| got != null and std.mem.eql(u8, &got.?, w) else got == null) return;
        std.debug.print("{t}: \"{f}\": {s}, not {s}\n", .{ self, std.zig.fmtString(query), if (got) |*g| g else "ran", want orelse "ran" });
        wrong_answers += 1;
    }

    fn checkOne(self: Client, query: []const u8, column: ?[]const u8, want: util.TestValue) !void {
        const a = testing.allocator;
        var r = try self.run(query, util.emptyParams());
        defer r.deinit(a);
        if (r.error_code) |c| {
            std.debug.print("{s} {s}\n", .{ c, r.error_message orelse "" });
            return error.Refused;
        }
        try testing.expectEqual(1, r.rows.len);
        if (column) |name| try testing.expectEqualStrings(name, r.columns[0]);
        errdefer std.debug.print("got {any}\n", .{r.rows[0][0]});
        try testing.expect(util.testValueEqual(want, r.rows[0][0]));
    }

    /// The answer's code; a message must be UTF-8.
    fn code(self: Client, query: []const u8, value: ?[]const u8) !?[5]u8 {
        const a = testing.allocator;
        errdefer std.debug.print("{t}: \"{f}\"\n", .{ self, std.zig.fmtString(query) });
        var params = util.emptyParams();
        if (value) |v| try params.append(a, try util.makeStringParam(a, "p", v));
        var r = try self.run(query, params);
        defer r.deinit(a);
        const got = r.error_code orelse return null;
        try testing.expect(std.unicode.utf8ValidateSlice(r.error_message orelse ""));
        return got[0..5].*;
    }
};

test "no bytes of a query, a value or a name end the server" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var root = try scratch.ScratchDir.create("audit-query-bytes");
    defer root.remove();
    const addr = try util.formatAddr(a, try util.getRandomPort());
    defer a.free(addr);
    const listen = try util.formatAddr(a, try util.getRandomTcpPort());
    defer a.free(listen);
    const with_grpc = util.grpc_plaintext_served;
    const args = [_][]const u8{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", root.path(), "--listen-grpc", listen };
    var server = try util.spawnServer(a, args[0..if (with_grpc) 8 else 6], &.{ "GEODE_GRPC_ALLOW_PLAINTEXT_FALLBACK=1", "GEODE_AUDIT_GRAPHS=default", "GEODE_SHUTDOWN_DRAIN_TIMEOUT_MS=2000" });
    var stopped = false;
    defer if (!stopped) server.deinit();
    try util.waitForServerReady(a, addr, 120_000);
    errdefer if (server.readLogTail(a, 4000)) |tail| {
        std.debug.print("server log:\n{s}\n", .{tail});
        a.free(tail);
    } else |_| {};

    // Before a login.
    {
        for ([_][2][]const u8{ .{ "ge\xaade", "x\xc3" }, .{ util.defaultUsername(), "\xff" } }) |who| {
            var c = try util.QuicProtoClient.connect(a, addr);
            defer c.deinit();
            var h = try c.hello(a, who[0], who[1]);
            defer h.deinit(a);
            try testing.expect(!h.success);
        }
        var c = try util.QuicProtoClient.connect(a, addr);
        defer c.deinit();
        try c.writeMessage(.{ .execute = .{ .session_id = "", .query = "RETURN na\xaa", .params = .empty } });
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const packet = try c.readPacket(arena.allocator(), 60_000);
        const answer = packet.quic orelse return error.NoAnswer;
        try testing.expect(answer == .execute and answer.execute.payload.? == .@"error");
        try testing.expectEqualStrings("28000", answer.execute.payload.?.@"error".code);
    }

    var quic = try util.QuicProtoClient.connect(a, addr);
    defer quic.deinit();
    var hello = try quic.hello(a, util.defaultUsername(), util.defaultPassword());
    defer hello.deinit(a);
    try testing.expect(hello.success);
    var rpc: util.GrpcProtoClient = undefined;
    if (with_grpc) {
        rpc = try util.GrpcProtoClient.connect(a, listen);
        var h = try rpc.hello(a, util.defaultUsername(), util.defaultPassword());
        defer h.deinit(a);
        try testing.expect(h.success);
    }
    defer if (with_grpc) rpc.deinit();
    const both = [_]Client{ .{ .quic = &quic }, .{ .grpc = &rpc } };
    const clients = both[0..if (with_grpc) 2 else 1];

    for (clients) |c| {
        // The query text.
        for ([_][]const u8{ "MATCH (n:Stra\xdfe) RETURN n", "RETURN na\xaa", "EXPLAIN MATCH (n:Stra\xdfe) RETURN n", "PROFILE RETURN gr\xf6", "MATCH (n) RETURN n.stra\xc3" }) |q| {
            try c.expectCode(q, "42000");
            // The session goes on.
            try c.expectCode("RETURN 1 AS x", null);
        }

        // A digit of another script begins no number.
        for ([_][]const u8{ "RETURN \u{663} AS x", "RETURN \u{663} AS x NEXT RETURN x", "RETURN \u{ff13} AS nextval", "EXPLAIN RETURN \u{967} AS x NEXT RETURN x", "WITH a(\u{663}" }) |q| {
            try c.expectCode(q, "42000");
            try c.expectCode("RETURN 1 AS x NEXT RETURN x", null);
        }

        // An error that quotes a name says so in UTF-8 (`code` checks it).
        for ([_][]const u8{ "RETURN `x\xdf`", "RETURN `x\xdf`(1)", "CALL `x\xdf`.y()", "RETURN CAST('1\xdf' AS INTEGER)", "DROP GRAPH `x\xdf`", "DROP INDEX `x\xdf`" }) |q| {
            if (try c.code(q, null) == null) {
                std.debug.print("ran: {t}: \"{f}\"\n", .{ c, std.zig.fmtString(q) });
                wrong_answers += 1;
            }
        }
        try namesInQuotes(c);

        // Values: in a literal, a parameter and a node.
        for ([_][]const u8{
            "CREATE INDEX bytes_exact FOR (n:Bytes) ON (n.s)",
            "CREATE INDEX bytes_text FOR (n:Bytes) ON (n.s) USING fulltext",
            "CREATE (:Bytes {s: 'Stra\xdfe na\xc3'})",
            "CREATE (:Bytes {s: 'Stra\u{df}e'}), (:Bytes {s: '\xff'})",
            "MERGE (:Bytes {s: 'k\xe2\x82'})",
            "CREATE (:Bytes {s: \"in double quotes \xdf\"})",
            "CALL geode.fts.search('bytes_text', 'na\xc3')",
            "CALL geode.fts.phrase('bytes_text', 'Stra\xdfe na\xc3')",
        }) |q| _ = try c.code(q, null);
        for ([_][]const u8{ "Stra\xdfe", "na\xc3", "\xff\xfe", "\xed\xa0\x80", "a\xf0\x9f\x98", "\xc3\xa9\xc3" }) |v| {
            for ([_][]const u8{
                "RETURN $p, upper($p), lower($p), reverse($p), trim($p), ltrim($p), rtrim($p)",
                "RETURN char_length($p), octet_length($p), size($p)",
                "RETURN substring($p, 0, 2), left($p, 2), right($p, 2)",
                "RETURN normalize($p)",
                "RETURN $p = 'Stra\u{df}e', $p < 'x', $p IN ['a', $p], $p || 'x'",
                "RETURN $p STARTS WITH 'S', $p ENDS WITH 'e', $p CONTAINS 'a'",
                "RETURN $p LIKE '%a%'",
                "RETURN replace($p, 'a', 'b'), split($p, 'a')",
                "RETURN CAST($p AS INTEGER)",
                "RETURN CAST($p AS DATE)",
                "CREATE (:Bytes {s: $p})",
                "MERGE (n:Bytes {s: $p}) RETURN n",
                "MATCH (n:Bytes {s: $p}) RETURN n",
                "MATCH (n:Bytes) WHERE n.s = $p RETURN n.s",
                "MATCH (n:Bytes) RETURN upper(n.s), lower(n.s), char_length(n.s) ORDER BY n.s",
                "MATCH (n:Bytes) RETURN DISTINCT n.s, count(*) AS c",
                "CALL geode.fts.search('bytes_text', $p)",
            }) |q| _ = try c.code(q, v);
        }
        for ([_][]const u8{ "CREATE GRAPH `g\xaa`", "USE GRAPH `g\xaa`", "USE GRAPH default", "CREATE USER `u\xaa` SET PASSWORD 'scratch harbor lantern velvet 9183 Quartz'", "SHOW USERS", "SHOW GRAPHS", "CALL db.labels()", "CALL db.propertyKeys()" }) |q| _ = try c.code(q, null);
        try c.expectCode("RETURN 1 AS x", null);
    }

    // Any bytes.
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var prng = Random.DefaultPrng.init(0x20261225);
    const r = prng.random();
    for (0..600) |i| {
        _ = arena.reset(.retain_capacity);
        _ = try clients[i % clients.len].code(try mutate(arena.allocator(), r), if (i % 3 == 0) "\xdf" else null);
    }
    for (clients) |c| try c.expectCode("MATCH (n:Bytes) RETURN count(n) AS c", null);

    try testing.expectEqual(0, wrong_answers);

    // The audit records are whole lines of JSON.
    try expectAudited(arena.allocator(), root.path());
    const pid = server.child.id orelse return error.ServerEnded;
    try testing.expect(util.processAlive(pid));

    // No thread runs on. Background work may take the first tries. By thread:
    // a release server's poll workers together use more than half a core while
    // a connection is open, each of them a little.
    const used = for (0..10) |_| {
        const ticks = try busiestThreadTicks(a, pid, 2000);
        std.debug.print("{d} CPU ticks in 2 s on the busiest thread\n", .{ticks});
        // One busy thread uses 200.
        if (ticks < 100) break ticks;
    } else 200;
    try testing.expect(used < 100);

    stopped = true;
    const began = nowMs();
    try testing.expectEqual(util.ServerHandle.StopOutcome.exited, server.stopGracefully(120_000));
    std.debug.print("stopped in {d} ms\n", .{nowMs() - began});
}

/// The most CPU time one thread of process `pid` uses in `ms`, in ticks of
/// 10 ms. A thread that starts in that time counts from nothing.
fn busiestThreadTicks(a: std.mem.Allocator, pid: std.posix.pid_t, ms: u64) !u64 {
    var before: std.AutoHashMapUnmanaged(std.posix.pid_t, u64) = .empty;
    defer before.deinit(a);
    var most: u64 = 0;
    for (0..2) |pass| {
        const io = std.Io.Threaded.global_single_threaded.io();
        var path_buf: [64]u8 = undefined;
        var tasks = try std.Io.Dir.cwd().openDir(io, try std.fmt.bufPrint(&path_buf, "/proc/{d}/task", .{pid}), .{ .iterate = true });
        defer tasks.close(io);
        var it = tasks.iterate();
        while (try it.next(io)) |entry| {
            const tid = try std.fmt.parseInt(std.posix.pid_t, entry.name, 10);
            // A thread may end between the listing and the read.
            const ticks = cpuTicks(pid, tid) catch continue;
            if (pass == 0) try before.put(a, tid, ticks) else most = @max(most, ticks -| (before.get(tid) orelse 0));
        }
        if (pass == 0) sleepMs(ms);
    }
    return most;
}

/// The CPU time of thread `tid` of process `pid`, in ticks of 10 ms.
fn cpuTicks(pid: std.posix.pid_t, tid: std.posix.pid_t) !u64 {
    var path_buf: [64]u8 = undefined;
    var buf: [1024]u8 = undefined;
    const stat = try std.Io.Dir.cwd().readFile(std.Io.Threaded.global_single_threaded.io(), try std.fmt.bufPrint(&path_buf, "/proc/{d}/task/{d}/stat", .{ pid, tid }), &buf);
    // utime and stime are the 12th and 13th field after the name.
    var fields = std.mem.tokenizeScalar(u8, stat[(std.mem.lastIndexOfScalar(u8, stat, ')') orelse return error.NoStat) + 1 ..], ' ');
    for (0..11) |_| _ = fields.next();
    return try std.fmt.parseInt(u64, fields.next() orelse return error.NoStat, 10) + try std.fmt.parseInt(u64, fields.next() orelse return error.NoStat, 10);
}

/// A label, a property key and a relationship type stored through quotes with
/// a Latin-1 byte are matched, read, and replaced by clean names.
fn namesInQuotes(c: Client) !void {
    // Both transports send the bytes as they are stored. They are not a valid
    // proto3 string: a client whose protobuf library checks that refuses the
    // whole message. This records today's answer; it is no promise.
    for ([_][]const u8{
        "CREATE (:`Stra\xdfe` {`gr\xf6\xdfe`: 7})-[:`f\xfchrt`]->(:Ziel)",
        "MATCH (n:\"Stra\xdfe\") SET n.`\xfc` = 'x\xdf'",
    }) |q| try c.expectCode(q, null);

    c.expectOne("MATCH (n:`Stra\xdfe`) RETURN n.`gr\xf6\xdfe` AS v", "v", .{ .int = 7 });
    c.expectOne("MATCH (n:\"Stra\xdfe\" {\"gr\xf6\xdfe\": 7}) RETURN n.\"gr\xf6\xdfe\" AS \"sp\xdf\"", "sp\xdf", .{ .int = 7 });
    c.expectOne("MATCH (`n\xdf`:`Stra\xdfe`) WHERE `n\xdf`.`gr\xf6\xdfe` > 6 WITH `n\xdf` AS `m\xdf` RETURN count(`m\xdf`) AS c", "c", .{ .int = 1 });
    c.expectOne("MATCH (n:`Stra\xdfe`) FOR l IN labels(n) RETURN l", "l", .{ .string = "Stra\xdfe" });
    c.expectOne("MATCH (n:`Stra\xdfe`) RETURN n.`\xfc` AS s", "s", .{ .string = "x\xdf" });
    c.expectOne("MATCH (:`Stra\xdfe`)-[r:`f\xfchrt`]->() RETURN type(r) AS t", "t", .{ .string = "f\xfchrt" });

    // Whole answers with the names in them.
    for ([_][]const u8{ "MATCH (n:`Stra\xdfe`) RETURN n", "MATCH p = (:`Stra\xdfe`)-[]->() RETURN p", "CALL db.labels()", "CALL db.propertyKeys()", "CALL db.relationshipTypes()", "EXPLAIN MATCH (n:`Stra\xdfe`) RETURN n.`gr\xf6\xdfe` AS `\xdf`" }) |q| {
        try c.expectCode(q, null);
    }

    for ([_][]const u8{
        "MATCH (n:`Stra\xdfe`) SET n:Strasse, n.groesse = n.`gr\xf6\xdfe`",
        "MATCH (n:Strasse) REMOVE n:`Stra\xdfe`, n.`gr\xf6\xdfe`, n.`\xfc`",
        "MATCH (n:Strasse)-[r:`f\xfchrt`]->(z) CREATE (n)-[:FUEHRT]->(z)",
        "MATCH (:Strasse)-[r:`f\xfchrt`]->() DELETE r",
    }) |q| try c.expectCode(q, null);
    c.expectOne("MATCH (n:`Stra\xdfe`) RETURN count(n) AS c", "c", .{ .int = 0 });
    c.expectOne("MATCH (n:Strasse)-[:FUEHRT]->() RETURN n.groesse AS v", "v", .{ .int = 7 });
    c.expectOne("MATCH (n:Strasse) WHERE n.`gr\xf6\xdfe` IS NULL RETURN count(n) AS c", "c", .{ .int = 1 });
    try c.expectCode("MATCH (n:Strasse) DETACH DELETE n", null);
}

fn expectAudited(a: std.mem.Allocator, data_dir: []const u8) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var dir = try std.Io.Dir.cwd().openDir(io, data_dir, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    var records: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or std.mem.indexOf(u8, entry.basename, "audit.jsonl") == null or std.mem.endsWith(u8, entry.basename, ".pub")) continue;
        const text = try dir.readFileAlloc(io, entry.path, a, .limited(64 << 20));
        // The last line may be on its way.
        var lines = std.mem.splitScalar(u8, text[0 .. std.mem.lastIndexOfScalar(u8, text, '\n') orelse 0], '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            _ = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch |err| {
                std.debug.print("{s}: {t}: {f}\n", .{ entry.path, err, std.zig.fmtString(line) });
                return err;
            };
            records += 1;
        }
    }
    std.debug.print("{d} audit records\n", .{records});
    try testing.expect(records > 100);
}
