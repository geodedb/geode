// Values and messages no client of ours sends. Each of these killed or hung
// the server for every client, and most needed only a login with no role:
//
//   - `=~`, which recursed once per pattern item and tried every way to split
//     the text between them;
//   - CAST of a far DATE to TIMESTAMP, ORDER BY the negation of the smallest
//     integer, and decimal_sub reaching the smallest i128;
//   - binary parameters whose bytes are not a value of their type (an ARRAY
//     cut in an element, a TIME outside the day, JSONB nested without limit, a
//     polygon that says it has 2^28 points);
//   - an empty list element is two bytes on the wire, so a message of a few MB
//     decoded to gigabytes;
//   - each request had its own limits, so one user's requests together took
//     any amount of memory.
//
// Also: domain_labels answered memory it had not written.
//
// CANARY: REQ=REQ-APPSEC-HOSTILE-VALUES; FEATURE="AppSecFuzz"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_appsec_hostile_values.zig; OWNER=security; UPDATED=2026-12-29
const std = @import("std");
const builtin = @import("builtin");
const geode = @import("geode");
const geode_test_bin = @import("geode_test_bin");
const schema = @import("schema");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");
const protobuf = @import("protobuf");
const wire = geode.grpc_query_transport;
const Session = @import("appsec_session.zig").Session;

const testing = std.testing;
const gpa = testing.allocator;
const password = "Hostile Passphrase 2026";
const min_int = "-9223372036854775807 - 1";

/// A statement, its `$p` when it has one (an extended value with these
/// bytes), and the answer; `!` is any error.
const Case = struct { q: []const u8, type_name: []const u8 = "", bytes: []const u8 = "", want: []const u8 };

const label_cases = [_]Case{
    .{ .q = "RETURN array_length(domain_labels(Domain('a.bcd.com'))) AS n", .want = "3;" },
};

test "appsec: domain_labels answers the labels, not unwritten memory" {
    const functions = geode.types.evaluator_functions;
    const domain = try functions.Domain(gpa, "a.bcd.com");
    defer domain.Domain.deinit(gpa);
    const labels = try functions.domain_labels(gpa, domain);
    defer labels.Array.deinit(gpa);
    try testing.expectEqual(geode.types.arrays.DynamicArray.ElemType.text, labels.Array.elem_type);
    try testing.expectEqualStrings("\x01\x00\x00\x00a\x03\x00\x00\x00bcd\x03\x00\x00\x00com", labels.Array.data);
}
const regex_cases = [_]Case{
    .{ .q = "RETURN '' =~ '^" ++ "a?" ** 2000 ++ "$' AS n", .want = "true;" },
    .{ .q = "RETURN '" ++ "a" ** 90 ++ "' =~ '^" ++ ".*" ** 30 ++ "b$' AS n", .want = "false;" },
    .{ .q = "RETURN 'a' =~ '" ++ "a?" ** 20000 ++ "' AS n", .want = "!22023" },
};

fn matches(s: []const u8, pattern: []const u8) !bool {
    const answer = try geode.eval.evalBinary(gpa, .RegexMatch, .{ .Str = s }, .{ .Str = pattern });
    return answer.Bool;
}

test "appsec: =~ matches what it says" {
    const M = struct { s: []const u8, p: []const u8, want: bool };
    var wrong: usize = 0;
    for ([_]M{
        .{ .s = "", .p = "", .want = true },
        .{ .s = "a", .p = "", .want = false },
        .{ .s = "", .p = "^$", .want = true },
        .{ .s = "a", .p = "^$", .want = false },
        .{ .s = "xay", .p = "a", .want = true },
        .{ .s = "xay", .p = "^a", .want = false },
        .{ .s = "xay", .p = "a$", .want = false },
        .{ .s = "xay", .p = "^x.y$", .want = true },
        .{ .s = "xy", .p = "^x.y$", .want = false },
        .{ .s = "xy", .p = "^x.?y$", .want = true },
        .{ .s = "xay", .p = "^x.?y$", .want = true },
        .{ .s = "xaay", .p = "^x.?y$", .want = false },
        .{ .s = "xy", .p = "^x.*y$", .want = true },
        .{ .s = "color", .p = "^colou?r$", .want = true },
        .{ .s = "colour", .p = "^colou?r$", .want = true },
        .{ .s = "colouur", .p = "^colou?r$", .want = false },
        .{ .s = "b", .p = "^[a]?b$", .want = true },
        .{ .s = "ab", .p = "^[a]?b$", .want = true },
        .{ .s = "ab", .p = "^ab[c]?$", .want = true },
        .{ .s = "a1b22", .p = "^[a-z][0-9]+[a-z][0-9]+$", .want = true },
        .{ .s = "ab22", .p = "^[a-z][0-9]+[a-z][0-9]+$", .want = false },
        .{ .s = "ab22", .p = "^[a-z][0-9]*[a-z][0-9]*$", .want = true },
        .{ .s = "7" ** 80, .p = "^" ++ "[0-9]+" ** 40 ++ "$", .want = true },
        .{ .s = "7" ** 39, .p = "^" ++ "[0-9]+" ** 40 ++ "$", .want = false },
        .{ .s = "xyz", .p = "^[^a-c]+$", .want = true },
        .{ .s = "xbz", .p = "^[^a-c]+$", .want = false },
        .{ .s = "a.b", .p = "^a\\.b$", .want = true },
        .{ .s = "axb", .p = "^a\\.b$", .want = false },
        .{ .s = "ab", .p = "[a", .want = false },
        .{ .s = "ab", .p = "?", .want = false },
        .{ .s = "ab", .p = "b\\", .want = false },
        .{ .s = "a*", .p = "^a*$", .want = true },
        .{ .s = "\xff\x00", .p = "^[\xfe-\xff]\x00$", .want = true },
    }) |m| {
        const got = try matches(m.s, m.p);
        if (got == m.want) continue;
        std.debug.print("'{s}' =~ '{s}': {}\n", .{ m.s, m.p, got });
        wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "appsec: =~ takes a pattern of 4096 bytes and refuses a longer one" {
    try testing.expect(!try matches("a", "a" ** 4096));
    try testing.expectError(error.InvalidArgs, matches("a", "a" ** 4097));
}
const far_date = "\x28\xff\xff\xff\x7f";
const temporal_cases = [_]Case{
    .{ .q = "RETURN toString(CAST(DATE '1970-01-02' AS TIMESTAMP)) AS n", .want = "1970-01-02T00:00:00;" },
    .{ .q = "RETURN CAST($p AS TIMESTAMP) AS n", .type_name = "DATE", .bytes = far_date, .want = "!22008" },
};
const no_points = "\x01\x03\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x10" ++ "\x00" ** 32;
const geometry_cases = [_]Case{
    .{ .q = "RETURN st_astext($p) AS n", .type_name = "GEOMETRY", .bytes = no_points, .want = "!" },
    .{ .q = "RETURN st_asgeojson($p) AS n", .type_name = "GEOMETRY", .bytes = no_points, .want = "!" },
    .{ .q = "RETURN st_area($p) AS n", .type_name = "GEOMETRY", .bytes = no_points, .want = "!" },
};
const negation_cases = [_]Case{
    .{ .q = "FOR x IN [3, 1] RETURN x ORDER BY -x", .want = "3;1;" },
    .{ .q = "FOR x IN [" ++ min_int ++ ", 1] RETURN x ORDER BY -x", .want = "!22003" },
    .{ .q = "RETURN decimal_sub(Decimal('-170141183460469231731687303715884105727'), Decimal('1')) AS n", .want = "!22003" },
};
fn i64le(v: i64) [8]u8 {
    var b: [8]u8 = undefined;
    std.mem.writeInt(i64, &b, v, .little);
    return b;
}

/// A JSONB value `{"a":[[...]]}`.
fn jsonb(comptime depth: usize) []const u8 {
    const text = "{\"a\":" ++ "[" ** depth ++ "]" ** depth ++ "}";
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, text.len, .little);
    const l = len;
    return "\x30" ++ l ++ text;
}

const text_array = "\x36\x21\x00\x01\x00\x00\x00";
const param_cases = [_]Case{
    .{ .q = "RETURN array_length($p) AS n", .type_name = "ARRAY", .bytes = text_array ++ "\x01\x00\x00\x00a", .want = "1;" },
    .{ .q = "RETURN array_length($p) AS n", .type_name = "ARRAY", .bytes = text_array ++ "\xff\xff", .want = "!22023" },
    .{ .q = "RETURN $p AS n", .type_name = "ARRAY", .bytes = text_array ++ "\xff\xff\xff\xff", .want = "!22023" },
    .{ .q = "RETURN size($p) AS n", .type_name = "ARRAY", .bytes = text_array ++ "\x01\x00\x00\x00a\x02\x00\x00\x00b", .want = "!22023" },
    .{ .q = "RETURN time_part('hour', $p) AS n", .type_name = "TIME", .bytes = "\x29" ++ i64le(3_600_000_000), .want = "1;" },
    .{ .q = "RETURN time_part('hour', $p) AS n", .type_name = "TIME", .bytes = "\x29" ++ i64le(std.math.maxInt(i64)), .want = "!22023" },
    .{ .q = "RETURN toString($p) AS n", .type_name = "TIME", .bytes = "\x29" ++ i64le(-1), .want = "!22023" },
    .{ .q = "RETURN toString([$p]) AS n", .type_name = "TIMETZ", .bytes = "\x2a" ++ i64le(std.math.minInt(i64)) ++ "\x00\x00\x00\x80", .want = "!22023" },
    .{ .q = "RETURN jsonb_get($p, '$.a') IS NULL AS n", .type_name = "JSONB", .bytes = jsonb(10), .want = "false;" },
    .{ .q = "RETURN jsonb_get($p, '$.a') AS n", .type_name = "JSONB", .bytes = jsonb(200_000), .want = "!22023" },
};

// A member of a JSON text is converted level by level, by recursion.
const deep_json = "{\"a\":" ++ "[" ** 100 ++ "]" ** 100 ++ "}";
const json_cases = [_]Case{
    .{ .q = "LET j = Json('{\"a\":1}') RETURN j.a AS n", .want = "1;" },
    .{ .q = "LET j = Json('" ++ deep_json ++ "') RETURN j.a IS NULL AS n", .want = "true;" },
};

const all_cases = json_cases ++ label_cases ++ regex_cases ++ temporal_cases ++ geometry_cases ++ negation_cases ++ param_cases;

/// A server and a login with the readonly role. A statement that ends or
/// hangs the server is counted and the server started again, so one run
/// names every such statement.
const Rig = struct {
    data_dir: []const u8,
    addr: []u8 = &.{},
    server: util.ServerHandle = undefined,
    session: Session = undefined,
    failures: usize = 0,

    fn start(self: *Rig, first: bool) !void {
        self.addr = try util.formatAddr(gpa, try util.getRandomPort());
        errdefer gpa.free(self.addr);
        self.server = try util.spawnServer(gpa, &.{ geode_test_bin.geode_exe, "serve", "--listen", self.addr, "--data-dir", self.data_dir, "--lsp-port=0" }, util.TestEnv.standard());
        errdefer self.server.deinit();
        try util.waitForServerReady(gpa, self.addr, 120_000);
        if (first) {
            var admin = try Session.open(self.addr, util.defaultUsername(), util.defaultPassword(), null, &self.failures);
            defer admin.close();
            try admin.does("CREATE USER ro SET PASSWORD '" ++ password ++ "' ROLE readonly");
        }
        self.session = try Session.open(self.addr, "ro", password, null, &self.failures);
    }

    fn stop(self: *Rig) void {
        self.session.close();
        self.server.deinit();
        gpa.free(self.addr);
    }

    fn check(self: *Rig, c: Case) !void {
        var params = util.emptyParams();
        if (c.type_name.len > 0) try params.append(gpa, .{ .name = try gpa.dupe(u8, "p"), .value = .{ .kind = .{ .ext_val = .{
            .type_name = try gpa.dupe(u8, c.type_name),
            .data = .{ .bytes = try gpa.dupe(u8, c.bytes) },
        } } } });
        const shown = c.q[0..@min(c.q.len, 120)];
        var buf: [16384]u8 = undefined;
        const got = self.session.answerWith(c.q, params, &buf) catch |err| {
            std.debug.print("{s} ({s})\n  got no answer: {s}\n", .{ shown, c.type_name, @errorName(err) });
            self.failures += 1;
            self.stop();
            return self.start(false);
        };
        const ok = if (std.mem.eql(u8, c.want, "!")) got.len > 0 and got[0] == '!' else std.mem.eql(u8, got, c.want);
        if (ok) return;
        std.debug.print("{s} ({s})\n  answers  {s}\n  expected {s}\n", .{ shown, c.type_name, got, c.want });
        self.failures += 1;
    }
};

test "appsec: hostile values are refused, and the server lives" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var dir = try scratch.ScratchDir.create("appsec-values");
    defer dir.remove();
    const data_dir = try std.fs.path.join(gpa, &.{ dir.path(), "data" });
    defer gpa.free(data_dir);
    try std.Io.Dir.cwd().createDirPath(testing.io, data_dir);
    var rig: Rig = .{ .data_dir = data_dir };
    try rig.start(true);
    defer rig.stop();

    for (all_cases) |c| try rig.check(c);
    try rig.check(.{ .q = "RETURN 1 AS n", .want = "1;" });
    try testing.expectEqual(@as(usize, 0), rig.failures);
}

/// An ExecuteRequest of `query` with `maps` parameters, each a map of 240 093
/// empty entries: 0.46 MiB on the wire, 35.7 MiB decoded (the decoder's list has
/// just grown by half to hold them).
fn hugeWhenDecoded(session_id: []const u8, query: []const u8, maps: usize) ![]u8 {
    const entries = try gpa.alloc(schema.MapEntry, 240_093);
    defer gpa.free(entries);
    @memset(entries, .{});
    var param = [_]schema.Param{.{ .name = "p", .value = .{ .kind = .{ .map_val = .{ .entries = .{ .items = entries, .capacity = entries.len } } } } }};
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try protobuf.encode(&out.writer, gpa, schema.ExecuteRequest{ .session_id = session_id, .query = query, .params = .empty });
    var one: std.Io.Writer.Allocating = .init(gpa);
    defer one.deinit();
    try protobuf.encode(&one.writer, gpa, schema.ExecuteRequest{ .params = .{ .items = &param, .capacity = 1 } });
    for (0..maps) |_| try out.writer.writeAll(one.written());
    return out.toOwnedSlice();
}

test "appsec: a message that decodes to more than 256 MiB is refused" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var dir = try scratch.ScratchDir.create("appsec-decode");
    defer dir.remove();
    const data_dir = try std.fs.path.join(gpa, &.{ dir.path(), "data" });
    defer gpa.free(data_dir);
    try std.Io.Dir.cwd().createDirPath(testing.io, data_dir);
    const quic_addr = try util.formatAddr(gpa, try util.getRandomPort());
    defer gpa.free(quic_addr);
    const grpc_addr = try util.formatAddr(gpa, try util.getRandomTcpPort());
    defer gpa.free(grpc_addr);
    var server = try util.spawnServer(gpa, &.{ geode_test_bin.geode_exe, "serve", "--listen", quic_addr, "--listen-grpc", grpc_addr, "--data-dir", data_dir, "--lsp-port=0" }, util.TestEnv.grpcPlaintext());
    defer server.deinit();
    try util.waitForServerReady(gpa, quic_addr, 120_000);
    try util.waitForGrpcServerReady(gpa, grpc_addr, 120_000);
    var failures: usize = 0;

    {
        const body = try hugeWhenDecoded("", "RETURN 1 AS n", 24);
        defer gpa.free(body);
        try testing.expect(body.len < 16 << 20);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try out.writer.writeAll(&.{ 0, 0, 0, 0, 0x12 }); // the frame's length, ClientPacket.execute
        try out.writer.writeUleb128(body.len);
        try out.writer.writeAll(body);
        std.mem.writeInt(u32, out.written()[0..4], @intCast(out.written().len - 4), .big);

        var s = try Session.open(quic_addr, util.defaultUsername(), util.defaultPassword(), null, &failures);
        defer s.close();
        try s.client.stream.writeAll(out.written());
        // As for a message over the size limit (SONNY-3232): the server closes
        // the connection, and its answer may not get there first.
        if (s.client.readPacketWait(gpa, .{ .while_server_alive_ms = 60_000 })) |answer| {
            var packet = answer;
            defer packet.deinit(gpa);
            try expectTooComplex(packet.quic.?.execute);
        } else |err| if (err != error.ConnectionClosed) return err;
    }
    {
        var c = try util.GrpcProtoClient.connect(gpa, grpc_addr);
        defer c.deinit();
        var hello = try c.hello(gpa, util.defaultUsername(), util.defaultPassword());
        defer hello.deinit(gpa);
        try testing.expect(hello.success);
        const body = try hugeWhenDecoded(c.session_id, "RETURN 1 AS n", 8);
        defer gpa.free(body);
        try testing.expect(body.len < 4 << 20); // what gRPC takes
        const id = try c.stream_ids.take();
        try wire.sendRequest(gpa, c.stream, wire.execute_method_path, body, id);
        const bytes = try wire.readResponseOn(gpa, c.stream, id, .{}) orelse return error.NoReply;
        defer gpa.free(bytes);
        var reader: std.Io.Reader = .fixed(bytes);
        var reply = try protobuf.decode(schema.ExecutionResponse, &reader, gpa);
        defer reply.deinit(gpa);
        try expectTooComplex(reply);
    }
    var s = try Session.open(quic_addr, util.defaultUsername(), util.defaultPassword(), null, &failures);
    defer s.close();
    try s.is("RETURN 1 AS n", "1;");
    try testing.expectEqual(@as(usize, 0), failures);
}

fn expectTooComplex(reply: schema.ExecutionResponse) !void {
    switch (reply.payload orelse return error.NoPayload) {
        .@"error" => |e| try testing.expectEqualStrings("54000", e.code),
        else => return error.ExpectedTooComplex,
    }
}

fn varint(w: *std.Io.Writer, value: usize) !void {
    var v = value;
    while (v >= 0x80) : (v >>= 7) try w.writeByte(@as(u8, @truncate(v)) | 0x80);
    try w.writeByte(@intCast(v));
}

/// A framed EXECUTE of `RETURN 1` with `n` empty parameters, two bytes each.
fn emptyParamsFrame(n: usize) ![]u8 {
    var body: std.Io.Writer.Allocating = .init(gpa);
    defer body.deinit();
    try body.writer.writeAll("\x12\x08RETURN 1");
    for (0..n) |_| try body.writer.writeAll("\x1a\x00");
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try out.writer.writeAll(&.{ 0, 0, 0, 0, 0x12 }); // ClientPacket.execute
    try varint(&out.writer, body.written().len);
    try out.writer.writeAll(body.written());
    const frame = try out.toOwnedSlice();
    std.mem.writeInt(u32, frame[0..4], @intCast(frame.len - 4), .big);
    return frame;
}

fn expectTooLarge(client: *util.QuicProtoClient, n: usize, code: []const u8) !void {
    const frame = try emptyParamsFrame(n);
    defer gpa.free(frame);
    client.stream.writeAll(frame) catch {}; // refused before it is all read
    var packet = client.readPacketWait(gpa, .{ .while_server_alive_ms = 60_000 }) catch |err| {
        // The answer is best effort: the server closes the connection with it.
        if (err == error.ConnectionClosed or err == error.EndOfStream) return;
        std.debug.print("{d} empty parameters: {s}\n", .{ n, @errorName(err) });
        return err;
    };
    defer packet.deinit(gpa);
    try testing.expectEqualStrings(code, packet.quic.?.execute.payload.?.@"error".code);
}

test "appsec: the requests of a user share one memory limit" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var dir = try scratch.ScratchDir.create("appsec-user-memory");
    defer dir.remove();
    const data_dir = try std.fs.path.join(gpa, &.{ dir.path(), "data" });
    defer gpa.free(data_dir);
    try std.Io.Dir.cwd().createDirPath(testing.io, data_dir);
    const addr = try util.formatAddr(gpa, try util.getRandomPort());
    defer gpa.free(addr);
    const cmd = try std.fmt.allocPrint(gpa, "GEODE_USER_MEMORY_MB=16 exec '{s}' serve --listen {s} --data-dir '{s}' --lsp-port=0", .{ geode_test_bin.geode_exe, addr, data_dir });
    defer gpa.free(cmd);
    var server = try util.spawnServer(gpa, &.{ "/bin/sh", "-c", cmd }, util.TestEnv.standard());
    defer server.deinit();
    try util.waitForServerReady(gpa, addr, 120_000);

    var failures: usize = 0;
    var s = try Session.open(addr, util.defaultUsername(), util.defaultPassword(), null, &failures);
    defer s.close();
    {
        var seed: std.ArrayList(u8) = .empty;
        defer seed.deinit(gpa);
        try seed.appendSlice(gpa, "CREATE ");
        for (0..400) |i| try seed.print(gpa, "{s}(:N {{i: {d}}})", .{ if (i == 0) "" else ", ", i });
        try s.does(seed.items);
    }
    // One statement and one message over the limit, then neither holds any of it.
    try s.is("MATCH (a:N), (b:N) RETURN a.i AS x, b.i AS y ORDER BY y, x", "!53200");
    {
        var c = try Session.open(addr, util.defaultUsername(), util.defaultPassword(), null, &failures);
        defer c.close();
        try expectTooLarge(&c.client, (32 << 20) / @sizeOf(schema.Param), "53200");
    }
    try s.is("MATCH (a:N) RETURN count(a) AS n", "400;");
    try testing.expectEqual(@as(usize, 0), failures);
}
