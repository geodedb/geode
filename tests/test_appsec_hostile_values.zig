// Values and messages no client of ours sends. Each of these killed the
// server, for every client, and most needed only a login with no role:
//
//   - a message is decoded before its sender has logged in, and an empty list
//     element is two bytes on the wire: six 16 MiB frames took all memory;
//   - binary parameters whose bytes are not a value of their type (an ARRAY
//     cut in an element, a TIME outside the day, JSONB nested without limit, a
//     polygon that says it has 2^28 points);
//   - CAST of a far DATE to TIMESTAMP, ORDER BY the negation of the smallest
//     integer, and decimal_sub reaching the smallest i128;
//   - `=~`, which recursed once per pattern item and tried every way to split
//     the text between them.
//
// Also: domain_labels answered memory it had not written.
//
// CANARY: REQ=REQ-APPSEC-HOSTILE-VALUES; FEATURE="AppSecFuzz"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_appsec_hostile_values.zig; OWNER=security; UPDATED=2026-12-22
const std = @import("std");
const builtin = @import("builtin");
const geode = @import("geode");
const geode_test_bin = @import("geode_test_bin");
const schema = @import("schema");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");
const Session = @import("appsec_session.zig").Session;

const testing = std.testing;
const gpa = testing.allocator;
const password = "Hostile Passphrase 2026";
const min_int = "-9223372036854775807 - 1";

fn i64le(v: i64) [8]u8 {
    var b: [8]u8 = undefined;
    std.mem.writeInt(i64, &b, v, .little);
    return b;
}

fn jsonb(comptime depth: usize) []const u8 {
    const text = "{\"a\":" ++ "[" ** depth ++ "]" ** depth ++ "}";
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, text.len, .little);
    const l = len;
    return "\x30" ++ l ++ text;
}

const text_array = "\x36\x21\x00\x01\x00\x00\x00";
const no_points = "\x01\x03\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x10" ++ "\x00" ** 32;

/// A statement whose `$p` is an extended value with these bytes.
const Bound = struct { q: []const u8, type_name: []const u8, bytes: []const u8, want: []const u8 };

const bound = [_]Bound{
    .{ .q = "RETURN array_length($p) AS n", .type_name = "ARRAY", .bytes = text_array ++ "\x01\x00\x00\x00a", .want = "1;" },
    .{ .q = "RETURN array_length($p) AS n", .type_name = "ARRAY", .bytes = text_array ++ "\xff\xff", .want = "!22023" },
    .{ .q = "RETURN $p AS n", .type_name = "ARRAY", .bytes = text_array ++ "\xff\xff\xff\xff", .want = "!22023" },
    .{ .q = "RETURN size($p) AS n", .type_name = "ARRAY", .bytes = text_array ++ "\x01\x00\x00\x00a\x02\x00\x00\x00b", .want = "!22023" },
    .{ .q = "RETURN time_part('hour', $p) AS n", .type_name = "TIME", .bytes = "\x29" ++ i64le(3_600_000_000), .want = "1;" },
    .{ .q = "RETURN time_part('hour', $p) AS n", .type_name = "TIME", .bytes = "\x29" ++ i64le(std.math.maxInt(i64)), .want = "!22023" },
    .{ .q = "RETURN toString($p) AS n", .type_name = "TIME", .bytes = "\x29" ++ i64le(-1), .want = "!22023" },
    .{ .q = "RETURN toString([$p]) AS n", .type_name = "TIMETZ", .bytes = "\x2a" ++ i64le(std.math.minInt(i64)) ++ "\x00\x00\x00\x80", .want = "!22023" },
    .{ .q = "RETURN jsonb_get($p, '$.a') IS NULL AS n", .type_name = "JSONB", .bytes = jsonb(10), .want = "false;" },
    .{ .q = "RETURN jsonb_get($p, '$.a') AS n", .type_name = "JSONB", .bytes = jsonb(4000), .want = "!22023" },
    .{ .q = "RETURN st_astext($p) AS n", .type_name = "GEOMETRY", .bytes = no_points, .want = "!" },
    .{ .q = "RETURN st_asgeojson($p) AS n", .type_name = "GEOMETRY", .bytes = no_points, .want = "!" },
};

const plain = [_][2][]const u8{
    .{ "RETURN toString(CAST(DATE '1970-01-02' AS TIMESTAMP)) AS n", "1970-01-02T00:00:00;" },
    .{ "RETURN CAST($d AS TIMESTAMP) AS n", "!22008" },
    .{ "FOR x IN [3, 1] RETURN x ORDER BY -x", "3;1;" },
    .{ "FOR x IN [" ++ min_int ++ ", 1] RETURN x ORDER BY -x", "!22003" },
    .{ "RETURN decimal_sub(Decimal('-170141183460469231731687303715884105727'), Decimal('1')) AS n", "!22003" },
    .{ "RETURN array_length(domain_labels(Domain('a.bcd.com'))) AS n", "3;" },
    .{ "RETURN '' =~ '^" ++ "a?" ** 2000 ++ "$' AS n", "true;" },
    .{ "RETURN '" ++ "a" ** 90 ++ "' =~ '^" ++ ".*" ** 30 ++ "b$' AS n", "false;" },
    .{ "RETURN 'a' =~ '" ++ "a?" ** 20000 ++ "' AS n", "!22023" },
    .{ "RETURN timeseries.dtw_shape([1,2], [1,2], 9223372036854775807) IS NULL AS n", "false;" },
};

test "appsec: =~ matches what it says, in linear time" {
    const M = struct { s: []const u8, p: []const u8, want: bool };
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
        const got = try geode.eval.matchSimplePattern(gpa, m.s, m.p);
        if (got != m.want) {
            std.debug.print("'{s}' =~ '{s}': {}\n", .{ m.s, m.p, got });
            return error.WrongMatch;
        }
    }
    try testing.expectError(error.InvalidArgs, geode.eval.matchSimplePattern(gpa, "a", "a" ** 4097));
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

test "appsec: hostile values and messages are refused, and the server lives" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    var dir = try scratch.ScratchDir.create("appsec-values");
    defer dir.remove();
    const data_dir = try std.fs.path.join(gpa, &.{ dir.path(), "data" });
    defer gpa.free(data_dir);
    try std.Io.Dir.cwd().createDirPath(testing.io, data_dir);
    const addr = try util.formatAddr(gpa, try util.getRandomPort());
    defer gpa.free(addr);
    var server = try util.spawnServer(gpa, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir, "--lsp-port=0" }, util.TestEnv.standard());
    defer server.deinit();
    try util.waitForServerReady(gpa, addr, 120_000);

    var failures: usize = 0;
    var admin = try Session.open(addr, util.defaultUsername(), util.defaultPassword(), null, &failures);
    defer admin.close();
    try admin.does("CREATE USER ro SET PASSWORD '" ++ password ++ "' ROLE readonly");

    var s = try Session.open(addr, "ro", password, null, &failures);
    defer s.close();
    for (bound) |b| {
        try check(&s, b.q, try param("p", b.type_name, b.bytes), b.want);
    }
    for (plain) |p| {
        const uses = std.mem.indexOf(u8, p[0], "$d") != null;
        try check(&s, p[0], if (uses) try param("d", "DATE", "\x28\xff\xff\xff\x7f") else util.emptyParams(), p[1]);
    }

    // Before login: 100 kB is over what a HELLO needs.
    {
        var c = try util.QuicProtoClient.connectWithHandshakeTimeout(gpa, addr, 60);
        defer c.deinit();
        try expectTooLarge(&c, 50_000, "54000");
    }
    // After it: a message of a few MB that decodes to more than 256 MiB.
    {
        var c = try Session.open(addr, "ro", password, null, &failures);
        defer c.close();
        try expectTooLarge(&c.client, (256 << 20) / @sizeOf(schema.Param) + 1, "54000");
    }
    try admin.is("RETURN 1 AS n", "1;");
    try testing.expectEqual(@as(usize, 0), failures);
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

/// One extended parameter; the statement that carries it frees it.
fn param(name: []const u8, type_name: []const u8, bytes: []const u8) !std.ArrayList(schema.Param) {
    var list = util.emptyParams();
    try list.append(gpa, .{ .name = try gpa.dupe(u8, name), .value = .{ .kind = .{ .ext_val = .{
        .type_name = try gpa.dupe(u8, type_name),
        .data = .{ .bytes = try gpa.dupe(u8, bytes) },
    } } } });
    return list;
}

/// `want` of "!" is any error.
fn check(s: *Session, q: []const u8, params: std.ArrayList(schema.Param), want: []const u8) !void {
    var buf: [16384]u8 = undefined;
    const got = s.answerWith(q, params, &buf) catch |err| {
        std.debug.print("{s}\n  took the connection down: {s}\n", .{ q[0..@min(q.len, 200)], @errorName(err) });
        return err;
    };
    if (if (std.mem.eql(u8, want, "!")) got.len > 0 and got[0] == '!' else std.mem.eql(u8, got, want)) return;
    std.debug.print("{s}\n  answers  {s}\n  expected {s}\n", .{ q[0..@min(q.len, 200)], got, want });
    s.failures.* += 1;
}
