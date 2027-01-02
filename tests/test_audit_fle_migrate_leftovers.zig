// Audit 2026-12-22: after `CALL geode.fle.migrateEncrypt` answers
// `complete = true`, no copy of the old values is left beside the store, over
// a real `geode serve`:
//
//   * full-text files: DROP INDEX as the first use of an index since a restart
//     removed only its catalog row, and its files kept the text. They are
//     deleted, a delete that fails is reported (58030), and a migration
//     deletes those an older version left, also when a new index took them
//     over. After a failed rebuild the next call works, without a restart. A
//     full-text directory that could not be opened blocks `complete`;
//   * the transaction undo log: a transaction open on the graph refuses the
//     migration (55006); one open on another graph kept the records of ended
//     transactions in the file;
//   * DROP GRAPH, first thing after a restart, deletes the graph's files; a
//     migration removes what a tenant's drop, which deletes only its records,
//     left of their values;
//   * a CANCEL sent while it runs loses no value and shows none, and the same
//     stream can run it again.
//
// CANARY: REQ=REQ-AUDIT-FLE-MIGRATE-LEFTOVERS; FEATURE="FieldLevelEncryption"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_fle_migrate_leftovers.zig; OWNER=security; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const fixture = @import("audit_fle_server_fixture.zig");
const util = @import("proto_test_util.zig");
const quicOk = fixture.quicOk;
const quicRefused = fixture.quicRefused;
const migrate = fixture.migrate;
const rowCount = fixture.rowCount;
const Server = fixture.Server;

const call = "CALL geode.fle.migrateEncrypt('Lf', 'ssn')";
/// Lower case: in a full-text index the same bytes as in the store.
const secret = "secretalpha";

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn cwd() std.Io.Dir {
    return std.Io.Dir.cwd();
}

/// A data directory of its own, and one beside it.
const Dirs = struct {
    buf: [96]u8 = undefined,
    aside_buf: [96]u8 = undefined,
    data: []const u8 = undefined,
    aside: []const u8 = undefined,

    fn init(self: *Dirs, comptime name: []const u8) !void {
        self.data = try fixture.freshDir(&self.buf, name);
        self.aside = try fixture.freshDir(&self.aside_buf, name ++ "-aside");
    }

    fn deinit(self: *Dirs) void {
        cwd().deleteTree(io(), self.data) catch {};
        cwd().deleteTree(io(), self.aside) catch {};
    }

    /// The path of the directory `suffix` (as "fts/lf_ix") names in the data
    /// directory, or null.
    fn find(self: *Dirs, a: std.mem.Allocator, suffix: []const u8) !?[]const u8 {
        var dir = try cwd().openDir(io(), self.data, .{ .iterate = true });
        defer dir.close(io());
        var walker = try dir.walk(a);
        while (try walker.next(io())) |entry| {
            if (entry.kind == .directory and std.mem.endsWith(u8, entry.path, suffix)) return try std.fs.path.join(a, &.{ self.data, entry.path });
        }
        return null;
    }

    fn holds(self: *Dirs, a: std.mem.Allocator, suffix: []const u8, text: []const u8) !bool {
        return fixture.dirContains(try self.find(a, suffix) orelse return false, text);
    }

    fn expectClean(self: *Dirs) !void {
        try testing.expect(!try fixture.dirContains(self.data, secret));
    }
};

fn chmod(a: std.mem.Allocator, path: []const u8, mode: u32) !void {
    if (std.os.linux.errno(std.os.linux.chmod(try a.dupeZ(u8, path), mode)) != .SUCCESS) return error.ChmodFailed;
}

fn unsuited() bool {
    return builtin.os.tag != .linux;
}

/// Files a mode does not protect from root.
fn asRoot() bool {
    return std.os.linux.geteuid() == 0;
}

const nodes = 20;

/// `nodes` nodes :Lf:LfIx with the secret and a body, and the full-text index
/// `lf_ix` over the secret on :LfIx.
fn seed(server: *Server) !void {
    var a = try server.admin("pii");
    defer a.deinit();
    try quicOk(&a, "CREATE INDEX lf_ix FOR (n:LfIx) ON (n.ssn) USING fulltext");
    for (0..nodes) |_| try quicOk(&a, "CREATE (:Lf:LfIx {ssn: 'zebraone secretalpha', body: 'publicword'})");
    try testing.expectEqual(@as(usize, nodes), try rowCount(&a, "CALL geode.fts.search('lf_ix', 'zebraone')"));
}

fn protect(c: *util.QuicProtoClient) !void {
    try quicOk(c, "CALL geode.fle.configureField('Lf', 'ssn', {visibility: ['pii']})");
    try quicOk(c, "CALL geode.fle.grantRole('geode', 'pii')");
}

fn expectComplete(c: *util.QuicProtoClient, encrypted: i64, already: i64) !void {
    try testing.expectEqual(fixture.Counts{ .encrypted = encrypted, .already = already, .complete = true }, try migrate(c, call));
}

test "audit: DROP INDEX of a full-text index, its first use since a restart, deletes its files" {
    if (unsuited()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var dirs: Dirs = .{};
    try dirs.init("lfdrop");
    defer dirs.deinit();
    {
        var server = try Server.start(dirs.data);
        try seed(&server);
        try server.stopClean();
    }
    var server = try Server.start(dirs.data);
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    try testing.expect(try dirs.holds(arena.allocator(), "fts/lf_ix", secret));
    try quicOk(&a, "DROP INDEX lf_ix");
    try testing.expect(try dirs.find(arena.allocator(), "fts/lf_ix") == null);
    try protect(&a);
    try expectComplete(&a, nodes, 0);
    try dirs.expectClean();
}

/// Leave the files of `lf_ix` in the data directory with no index of the name,
/// as 0.8.27 did.
fn leaveFiles(a: std.mem.Allocator, dirs: *Dirs) !void {
    {
        var server = try Server.start(dirs.data);
        try seed(&server);
        try server.stopClean();
    }
    const at = (try dirs.find(a, "fts/lf_ix")).?;
    const kept = try std.fs.path.join(a, &.{ dirs.aside, "lf_ix" });
    try cwd().rename(at, cwd(), kept, io());
    {
        var server = try Server.start(dirs.data);
        var c = try server.admin("pii");
        try quicOk(&c, "DROP INDEX lf_ix");
        c.deinit();
        try server.stopClean();
    }
    try cwd().rename(kept, cwd(), at, io());
    try testing.expect(try dirs.holds(a, "fts/lf_ix", secret));
}

test "audit: migrateEncrypt deletes the files a dropped full-text index of an older version left" {
    if (unsuited()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var dirs: Dirs = .{};
    try dirs.init("lfstray");
    defer dirs.deinit();
    try leaveFiles(arena.allocator(), &dirs);
    var server = try Server.start(dirs.data);
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    try quicOk(&a, "CREATE INDEX lf_other FOR (n:LfIx) ON (n.body) USING fulltext");
    try protect(&a);
    try expectComplete(&a, nodes, 0);
    try testing.expect(try dirs.find(arena.allocator(), "fts/lf_ix") == null);
    try dirs.expectClean();
    try testing.expectEqual(@as(usize, nodes), try rowCount(&a, "CALL geode.fts.search('lf_other', 'publicword')"));
}

test "audit: a full-text index created over the files of a dropped one of its name starts empty" {
    if (unsuited()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var dirs: Dirs = .{};
    try dirs.init("lfreuse");
    defer dirs.deinit();
    try leaveFiles(arena.allocator(), &dirs);
    var server = try Server.start(dirs.data);
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    try quicOk(&a, "CREATE INDEX lf_ix FOR (n:LfIx) ON (n.body) USING fulltext");
    try testing.expectEqual(@as(usize, 0), try rowCount(&a, "CALL geode.fts.search('lf_ix', 'zebraone')"));
    try testing.expectEqual(@as(usize, nodes), try rowCount(&a, "CALL geode.fts.search('lf_ix', 'publicword')"));
    try protect(&a);
    try expectComplete(&a, nodes, 0);
    try dirs.expectClean();
}

test "audit: migrateEncrypt cleans a full-text index over another property that an older version created over a dropped one's files" {
    if (unsuited()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var dirs: Dirs = .{};
    try dirs.init("lfadopt");
    defer dirs.deinit();
    try leaveFiles(arena.allocator(), &dirs);
    const at = (try dirs.find(arena.allocator(), "fts/lf_ix")).?;
    const kept = try std.fs.path.join(arena.allocator(), &.{ dirs.aside, "lf_ix" });
    try cwd().rename(at, cwd(), kept, io());
    {
        var server = try Server.start(dirs.data);
        var a = try server.admin("pii");
        try quicOk(&a, "CREATE INDEX lf_ix FOR (n:LfIx) ON (n.body) USING fulltext");
        a.deinit();
        try server.stopClean();
    }
    try cwd().deleteTree(io(), at);
    try cwd().rename(kept, cwd(), at, io());
    var server = try Server.start(dirs.data);
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    try protect(&a);
    try expectComplete(&a, nodes, 0);
    try dirs.expectClean();
    try testing.expectEqual(@as(usize, nodes), try rowCount(&a, "CALL geode.fts.search('lf_ix', 'publicword')"));
}

test "audit: files of a full-text index that cannot be deleted fail DROP INDEX, and migrateEncrypt until it can delete them" {
    if (unsuited() or asRoot()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var dirs: Dirs = .{};
    try dirs.init("lfkeep");
    defer dirs.deinit();
    var server = try Server.start(dirs.data);
    defer server.stop();
    try seed(&server);
    const at = (try dirs.find(arena.allocator(), "fts/lf_ix")).?;
    try chmod(arena.allocator(), at, 0o555);
    defer chmod(arena.allocator(), at, 0o755) catch {};
    var a = try server.admin("pii");
    defer a.deinit();
    try quicRefused(&a, "DROP INDEX lf_ix", "58030");
    try protect(&a);
    try quicRefused(&a, call, "58030");
    try chmod(arena.allocator(), at, 0o755);
    try expectComplete(&a, 0, nodes);
    try testing.expect(try dirs.find(arena.allocator(), "fts/lf_ix") == null);
    try dirs.expectClean();
}

test "audit: after migrateEncrypt could not rebuild a full-text index, the next call does, without a restart" {
    if (unsuited() or asRoot()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var dirs: Dirs = .{};
    try dirs.init("lfretry");
    defer dirs.deinit();
    var server = try Server.start(dirs.data);
    defer server.stop();
    try seed(&server);
    const at = (try dirs.find(arena.allocator(), "fts/lf_ix")).?;
    try chmod(arena.allocator(), at, 0o555);
    defer chmod(arena.allocator(), at, 0o755) catch {};
    var a = try server.admin("pii");
    defer a.deinit();
    try protect(&a);
    try quicRefused(&a, call, "58030");
    try quicRefused(&a, call, "58030");
    try chmod(arena.allocator(), at, 0o755);
    try expectComplete(&a, 0, nodes);
    try dirs.expectClean();
    try quicOk(&a, "CREATE (:LfIx {ssn: 'zebraone public'})");
    try testing.expectEqual(@as(usize, 1), try rowCount(&a, "CALL geode.fts.search('lf_ix', 'zebraone')"));
}

test "audit: migrateEncrypt is not complete while the graph's full-text directory could not be opened" {
    if (unsuited()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var dirs: Dirs = .{};
    try dirs.init("lfclosed");
    defer dirs.deinit();
    {
        var server = try Server.start(dirs.data);
        try seed(&server);
        try server.stopClean();
    }
    const index = (try dirs.find(arena.allocator(), "fts/lf_ix")).?;
    const fts = std.fs.path.dirname(index).?;
    const kept = try std.fs.path.join(arena.allocator(), &.{ dirs.aside, "fts" });
    try cwd().rename(fts, cwd(), kept, io());
    try cwd().writeFile(io(), .{ .sub_path = fts, .data = "" });
    {
        var server = try Server.start(dirs.data);
        var a = try server.admin("pii");
        try protect(&a);
        try quicRefused(&a, call, "58030");
        a.deinit();
        try server.stopClean();
    }
    try cwd().deleteFile(io(), fts);
    try cwd().rename(kept, cwd(), fts, io());
    var server = try Server.start(dirs.data);
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    try expectComplete(&a, 0, nodes);
    try dirs.expectClean();
}

test "audit: a transaction open on the graph refuses migrateEncrypt with 55006 and nothing is written; it runs once the transaction has ended" {
    if (unsuited()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var dirs: Dirs = .{};
    try dirs.init("lftxn");
    defer dirs.deinit();
    var server = try Server.start(dirs.data);
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    var b = try server.admin("pii");
    defer b.deinit();
    // The change each open transaction made (a label of its own), how it ends,
    // and the values it leaves in plaintext.
    const cases = [_]struct { change: []const u8, end: []const u8, left: i64 }{
        .{ .change = "MATCH (n:LfT0 {k: 1}) SET n.ssn = 'secretalpha new'", .end = "ROLLBACK", .left = 1 },
        .{ .change = "MATCH (n:LfT1 {k: 1}) REMOVE n.ssn", .end = "ROLLBACK", .left = 1 },
        .{ .change = "MATCH (n:LfT2 {k: 1}) DETACH DELETE n", .end = "COMMIT", .left = 1 },
        .{ .change = "CREATE (:LfT3 {k: 9, ssn: 'secretalpha 9'})", .end = "COMMIT", .left = 3 },
    };
    for (cases, 0..) |c, i| {
        errdefer std.debug.print("case: {s}, {s}\n", .{ c.change, c.end });
        const seeded = try std.fmt.allocPrint(arena.allocator(), "CREATE (:LfT{d} {{k: 1, ssn: 'secretalpha 1'}}), (:LfT{d} {{k: 2, ssn: 'secretalpha 2'}})", .{ i, i });
        const conf = try std.fmt.allocPrint(arena.allocator(), "CALL geode.fle.configureField('LfT{d}', 'ssn', {{visibility: ['pii']}})", .{i});
        const run = try std.fmt.allocPrint(arena.allocator(), "CALL geode.fle.migrateEncrypt('LfT{d}', 'ssn')", .{i});
        try quicOk(&a, seeded);
        try quicOk(&b, "START TRANSACTION");
        try quicOk(&b, c.change);
        try quicOk(&a, conf);
        try quicRefused(&a, run, "55006");
        try quicOk(&b, c.end);
        // A ROLLBACK writes the old value back, encrypted: k: 2 is what the
        // refused call would have converted.
        const r = try migrate(&a, run);
        try testing.expectEqual(c.left, r.encrypted);
        try testing.expect(r.complete);
        try dirs.expectClean();
    }
}

test "audit: a transaction open on another graph keeps no ended transaction's values in the undo log, and is still undone after a kill" {
    if (unsuited()) return error.SkipZigTest;
    var dirs: Dirs = .{};
    try dirs.init("lfothertxn");
    defer dirs.deinit();
    {
        var server = try Server.start(dirs.data);
        defer server.stop();
        var b = try server.admin("pii");
        defer b.deinit();
        try quicOk(&b, "CREATE GRAPH lfother");
        try quicOk(&b, "USE GRAPH lfother");
        try quicOk(&b, "CREATE (:Zz {k: 1, v: 'before'})");
        try quicOk(&b, "START TRANSACTION");
        try quicOk(&b, "MATCH (n:Zz {k: 1}) SET n.v = 'after'");
        try quicOk(&b, "CREATE (:Zz {k: 2})");
        var a = try server.admin("pii");
        defer a.deinit();
        try quicOk(&a, "CREATE (:Lf {k: 1, ssn: 'secretalpha 1'})");
        try quicOk(&a, "START TRANSACTION");
        try quicOk(&a, "MATCH (n:Lf) SET n.ssn = 'other'");
        try quicOk(&a, "COMMIT");
        try testing.expect(try fixture.dirContains(dirs.data, "secretalpha"));
        try protect(&a);
        try expectComplete(&a, 1, 0);
        try dirs.expectClean();
        // The open transaction goes on in the new file.
        try quicOk(&b, "CREATE (:Zz {k: 3})");
    }
    var server = try Server.start(dirs.data);
    defer server.stop();
    var b = try server.admin("pii");
    defer b.deinit();
    try quicOk(&b, "USE GRAPH lfother");
    try fixture.quicAll(&b, "MATCH (n:Zz) RETURN n.v", 1, "before");
}

test "audit: DROP GRAPH, first thing after a restart, deletes the graph's files, and migrateEncrypt removes a dropped tenant's text" {
    if (unsuited()) return error.SkipZigTest;
    var dirs: Dirs = .{};
    try dirs.init("lfgraph");
    defer dirs.deinit();
    {
        var server = try Server.start(dirs.data);
        var a = try server.admin("pii");
        try quicOk(&a, "CALL geode.tenant.create('lfacme')");
        for ([_][]const u8{ "CREATE GRAPH lfgone", "USE GRAPH lfgone" }) |q| try quicOk(&a, q);
        try quicOk(&a, "CREATE INDEX lf_g FOR (n:LfIx) ON (n.ssn) USING fulltext");
        try quicOk(&a, "CREATE (:LfIx {ssn: 'zebraone secretalpha'})");
        var t = try util.QuicProtoClient.connect(testing.allocator, server.addr);
        var h = try t.helloFull(testing.allocator, util.defaultUsername(), util.defaultPassword(), null, "lfacme", "pii");
        try testing.expect(h.success);
        h.deinit(testing.allocator);
        try quicOk(&a, "USE GRAPH default");
        try quicOk(&a, "CREATE INDEX lf_t FOR (n:LfIx) ON (n.ssn) USING fulltext");
        try quicOk(&t, "CREATE (:Lf:LfIx {ssn: 'zebraone secretbeta'})");
        t.deinit();
        a.deinit();
        try server.stopClean();
    }
    try testing.expect(try fixture.dirContains(dirs.data, secret));
    var server = try Server.start(dirs.data);
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    try quicOk(&a, "DROP GRAPH lfgone");
    try dirs.expectClean();
    try quicOk(&a, "CALL geode.tenant.drop('lfacme', true)");
    try protect(&a);
    try expectComplete(&a, 0, 0);
    try testing.expect(!try fixture.dirContains(dirs.data, "secretbeta"));
}

test "audit: a dropped tenant's text is found by no search, also when new nodes come after a restart, and geode.fts.rebuild deletes it" {
    if (unsuited()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var dirs: Dirs = .{};
    try dirs.init("lftenant");
    defer dirs.deinit();
    {
        var server = try Server.start(dirs.data);
        errdefer server.stop();
        var a = try server.admin("pii");
        defer a.deinit();
        try quicOk(&a, "CALL geode.tenant.create('lfacme')");
        try quicOk(&a, "CREATE INDEX lf_t FOR (n:LfIx) ON (n.body) USING fulltext");
        {
            var t = try util.QuicProtoClient.connect(testing.allocator, server.addr);
            defer t.deinit();
            var h = try t.helloFull(testing.allocator, util.defaultUsername(), util.defaultPassword(), null, "lfacme", "pii");
            defer h.deinit(testing.allocator);
            try testing.expect(h.success);
            // The last nodes made: a store that numbered from its highest
            // node would give their ids out again.
            for (0..3) |_| try quicOk(&t, "CREATE (:LfIx {body: 'tenantword'})");
            try testing.expectEqual(@as(usize, 3), try rowCount(&t, "CALL geode.fts.search('lf_t', 'tenantword')"));
        }
        // With no tenant left the next start is not strict: a session without
        // a tenant searches everything there.
        try quicOk(&a, "CALL geode.tenant.drop('lfacme', true)");
        try server.stopClean();
    }
    // The same after an ordinary DELETE.
    for ([_][]const u8{ "tenantword", "freshword" }, [_][]const u8{ "freshword", "thirdword" }) |old, new| {
        var server = try Server.start(dirs.data);
        errdefer server.stop();
        var a = try server.admin("pii");
        defer a.deinit();
        var buf: [96]u8 = undefined;
        for (0..3) |_| try quicOk(&a, try std.fmt.bufPrint(&buf, "CREATE (:LfIx {{body: '{s}'}})", .{new}));
        try testing.expectEqual(@as(usize, 0), try rowCount(&a, try std.fmt.bufPrint(&buf, "CALL geode.fts.search('lf_t', '{s}')", .{old})));
        try testing.expectEqual(@as(usize, 3), try rowCount(&a, try std.fmt.bufPrint(&buf, "CALL geode.fts.search('lf_t', '{s}')", .{new})));
        // Only the drop's or the DELETE's records went; the files keep the
        // words until a rebuild.
        try testing.expect(try dirs.holds(arena.allocator(), "fts/lf_t", old));
        try quicOk(&a, "CALL geode.fts.rebuild('lf_t')");
        try testing.expect(!try dirs.holds(arena.allocator(), "fts/lf_t", old));
        try testing.expectEqual(@as(usize, 3), try rowCount(&a, try std.fmt.bufPrint(&buf, "CALL geode.fts.search('lf_t', '{s}')", .{new})));
        try quicOk(&a, "MATCH (n:LfIx) DELETE n");
        try server.stopClean();
    }
}

test "audit: migrateEncrypt canceled while it runs answers 57014, loses no value, shows none to a role without access, and the next run finishes it" {
    if (unsuited()) return error.SkipZigTest;
    const total = 2000;
    var dirs: Dirs = .{};
    try dirs.init("lfcancel");
    defer dirs.deinit();
    var server = try Server.start(dirs.data);
    defer server.stop();
    var w = try server.admin("pii");
    defer w.deinit();
    var i: usize = 0;
    while (i < total) : (i += 100) {
        var q: std.Io.Writer.Allocating = .init(testing.allocator);
        defer q.deinit();
        for (i..i + 100) |k| try q.writer.print("{s}(:Lf {{k: {d}, ssn: 'secretalpha'}})", .{ if (k == i) "CREATE " else ", ", k });
        try quicOk(&w, q.written());
    }
    try protect(&w);
    // A CANCEL reaches only streams of its own connection, and stream 0 names
    // the sender's: the migration runs on a second one.
    var a: util.QuicProtoClient = .{ .allocator = testing.allocator, .client = w.client, .stream = try w.client.openStream(true) };
    defer {
        a.stream.deinit();
        if (a.session_id.len > 0) testing.allocator.free(a.session_id);
    }
    var hello = try a.helloFull(testing.allocator, util.defaultUsername(), util.defaultPassword(), null, null, "pii");
    defer hello.deinit(testing.allocator);
    try testing.expect(hello.success);
    const before = try fixture.dirBytes(dirs.data);
    try a.writeMessage(.{ .execute = .{ .session_id = a.session_id, .query = "CALL geode.fle.migrateEncrypt('Lf', 'ssn', 5)", .params = .empty } });
    try testing.expect(try fixture.waitForWrites(dirs.data, before));
    try w.writeMessage(.{ .cancel = .{ .stream_id = a.stream.stream_id } });
    {
        var answer = try w.readPacketWait(testing.allocator, .{ .while_server_alive_ms = 30_000 });
        defer answer.deinit(testing.allocator);
        try testing.expect(answer.quic.?.cancel.cancelled);
        var ended = try a.readPacketWait(testing.allocator, .{ .while_server_alive_ms = 120_000 });
        defer ended.deinit(testing.allocator);
        try testing.expectEqualStrings("57014", ended.quic.?.execute.status.?.status_class);
    }
    // The CANCEL ended that statement only: its stream goes on.
    try fixture.quicAll(&a, "MATCH (n:Lf) RETURN n.ssn LIMIT 5000", total, "secretalpha");
    {
        var c = try server.admin("nobody");
        defer c.deinit();
        try fixture.quicAll(&c, "MATCH (n:Lf) RETURN n.ssn LIMIT 5000", total, fixture.redacted);
    }
    const rest = try migrate(&a, call);
    std.debug.print("canceled; the next run: {d} encrypted, {d} already\n", .{ rest.encrypted, rest.already });
    try testing.expect(rest.complete and rest.encrypted > 0 and rest.already > 0);
    try testing.expectEqual(@as(i64, total), rest.encrypted + rest.already);
    try dirs.expectClean();
}
