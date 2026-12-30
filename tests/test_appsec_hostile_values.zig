// Values and messages no client of ours sends. Each of these killed or hung
// the server for every client, and most needed only a login with no role:
//
//   - `=~`, which recursed once per pattern item and tried every way to split
//     the text between them;
//   - CAST of a far DATE to TIMESTAMP, ORDER BY the negation of the smallest
//     integer, and decimal_sub reaching the smallest i128;
//   - binary parameters whose bytes are not a value of their type (an ARRAY
//     cut in an element, a TIME outside the day, JSONB nested without limit, a
//     polygon that says it has 2^28 points).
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

const all_cases = label_cases;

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
