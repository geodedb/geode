// Audit 2026-12-22: `CALL geode.fle.migrateEncrypt` works on the graph its
// request runs on, over a real `geode serve`.
//
// The request locks the session's graph; the procedure read and wrote the
// graph of its last argument, or `default` without one. From another graph it
// wrote every value without that graph's lock and only then failed. It is now
// refused (0A000) before it writes. Also: migrations of two graphs run at the
// same time; a server killed in the middle of one loses no value, leaves no
// journal and returns no plaintext to a role without access, and a second run
// finishes it, the full-text indexes on other labels included; a session
// without a tenant reads every tenant's sealed values.
//
// CANARY: REQ=REQ-AUDIT-FLE-MIGRATE-OWN-GRAPH; FEATURE="FieldLevelEncryption"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_fle_migrate_graph.zig; OWNER=security; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode_test_bin = @import("geode_test_bin");
const fixture = @import("audit_fle_server_fixture.zig");
const util = @import("proto_test_util.zig");
const quicOk = fixture.quicOk;
const quicAll = fixture.quicAll;
const freshDir = fixture.freshDir;
const dirBytes = fixture.dirBytes;
const waitForWrites = fixture.waitForWrites;
const Counts = fixture.Counts;
const migrate = fixture.migrate;
const rowCount = fixture.rowCount;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Refused with 0A000, and the text says what to send first.
fn refusedOther(c: *util.QuicProtoClient, query: []const u8) !void {
    var r = try c.executeAndCollect(testing.allocator, query, util.emptyParams(), 100);
    defer r.deinit(testing.allocator);
    const msg = r.error_message orelse "";
    if (!std.mem.eql(u8, r.error_code orelse "accepted", "0A000") or std.mem.indexOf(u8, msg, "USE GRAPH") == null) {
        std.debug.print("{s}: {?s} {s}; expected 0A000 naming USE GRAPH\n", .{ query, r.error_code, msg });
        return error.UnexpectedStatus;
    }
}

fn cliMigrate(extra: []const []const u8) !bool {
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    var env = try std.Io.Threaded.global_single_threaded.environ.process_environ.createMap(testing.allocator);
    defer env.deinit();
    try env.put("GEODE_ALLOW_INSECURE_TLS", "1");
    const argv = try std.mem.concat(testing.allocator, []const u8, &.{
        &.{ geode_test_bin.geode_exe, "fle", "migrate-encrypt", "default", "MgCli", "ssn", "10", "--insecure" },
        extra,
        &.{ "--user", util.defaultUsername(), "--password", util.defaultPassword() },
    });
    defer testing.allocator.free(argv);
    const res = try std.process.run(testing.allocator, threaded.io(), .{ .environ_map = &env, .argv = argv, .stdout_limit = .limited(1 << 20), .stderr_limit = .limited(1 << 20) });
    defer testing.allocator.free(res.stdout);
    defer testing.allocator.free(res.stderr);
    const ok = res.term == .exited and res.term.exited == 0;
    if (!ok) std.debug.print("geode fle migrate-encrypt: {any}\n{s}\n{s}\n", .{ res.term, res.stdout, res.stderr });
    return ok;
}

test "audit: migrateEncrypt of a graph the request does not run on, named or the implied default, is refused with 0A000 and writes nothing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir_buf: [64]u8 = undefined;
    const data_dir = try freshDir(&dir_buf, "migrategraph");
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    var server = try fixture.Server.start(data_dir);
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    try quicOk(&a, "CREATE GRAPH mgother");
    try quicOk(&a, "CREATE (:Mg {k: 1, ssn: 'SECRET-D1'}), (:Mg {k: 2, ssn: 'SECRET-D2'})");
    try quicOk(&a, "CREATE (:MgCli {k: 1, ssn: 'SECRET-DC'})");
    try quicOk(&a, "USE GRAPH mgother");
    try quicOk(&a, "CREATE (:Mg {k: 1, ssn: 'SECRET-O1'}), (:Mg {k: 2, ssn: 'SECRET-O2'}), (:Mg {k: 3, ssn: 'SECRET-O3'})");
    try quicOk(&a, "CREATE (:MgCli {k: 1, ssn: 'SECRET-OC'})");
    try quicOk(&a, "CALL geode.fle.configureField('Mg', 'ssn', {visibility: ['pii']})");
    try quicOk(&a, "CALL geode.fle.configureField('MgCli', 'ssn', {visibility: ['pii']})");
    try quicOk(&a, "CALL geode.fle.grantRole('geode', 'pii')");

    // On mgother: `default` named, and implied.
    try refusedOther(&a, "CALL geode.fle.migrateEncrypt('Mg', 'ssn', 1, null, 'default')");
    try refusedOther(&a, "CALL geode.fle.migrateEncrypt('Mg', 'ssn', 1)");
    try refusedOther(&a, "CALL geode.fle.migrateEncrypt('Mg', 'ssn')");
    // On the default graph: mgother named.
    try quicOk(&a, "USE GRAPH default");
    try refusedOther(&a, "CALL geode.fle.migrateEncrypt('Mg', 'ssn', 1, null, 'mgother')");
    // The other answers stay: no such graph, an internal one.
    try fixture.quicRefused(&a, "CALL geode.fle.migrateEncrypt('Mg', 'ssn', 1, null, 'mgnone')", "3F000");
    try fixture.quicRefused(&a, "CALL geode.fle.migrateEncrypt('Mg', 'ssn', 1, null, '__geode_security')", "42501");

    // Nothing was written: each graph's own run finds every value plaintext.
    const d = try migrate(&a, "CALL geode.fle.migrateEncrypt('Mg', 'ssn')");
    try testing.expectEqual(Counts{ .encrypted = 2, .already = 0, .complete = true }, d);
    const o = try migrate(&a, "USE GRAPH mgother; CALL geode.fle.migrateEncrypt('Mg', 'ssn', 2, null, 'mgother')");
    try testing.expectEqual(Counts{ .encrypted = 3, .already = 0, .complete = true }, o);

    // The CLI names the graph its connection is on.
    try testing.expect(try cliMigrate(&.{ "--server", server.addr, "--graph", "mgother" }));
    const cli_other = try migrate(&a, "CALL geode.fle.migrateEncrypt('MgCli', 'ssn', 1, null, 'mgother')");
    try testing.expectEqual(Counts{ .encrypted = 0, .already = 1, .complete = true }, cli_other);
    try quicOk(&a, "USE GRAPH default");
    const cli_default = try migrate(&a, "CALL geode.fle.migrateEncrypt('MgCli', 'ssn')");
    try testing.expectEqual(Counts{ .encrypted = 1, .already = 0, .complete = true }, cli_default);
    const dsn = try std.fmt.allocPrint(testing.allocator, "quic://{s}?graph=mgother", .{server.addr});
    defer testing.allocator.free(dsn);
    try testing.expect(try cliMigrate(&.{ "--dsn", dsn }));
    try fixture.expectNoneOnDisk(data_dir, "after each graph's own migration");
}

fn seedMany(a: *util.QuicProtoClient, total: usize) !void {
    var i: usize = 0;
    while (i < total) : (i += 100) {
        var q: std.Io.Writer.Allocating = .init(testing.allocator);
        defer q.deinit();
        for (i..i + 100) |k| try q.writer.print("{s}(:MgKill {{k: {d}, ssn: 'SECRET-KILL'}})", .{ if (k == i) "CREATE " else ", ", k });
        try quicOk(a, q.written());
    }
}

fn exists(path: []const u8) bool {
    std.Io.Dir.cwd().access(io(), path, .{}) catch return false;
    return true;
}

/// Start `call` on a server of `data_dir` and SIGKILL it `more_ms` after its
/// first writes. Nothing is left to repair: no journal.
fn killDuring(data_dir: []const u8, call: []const u8, more_ms: u64) !void {
    var server = try fixture.Server.start(data_dir);
    var stopped = false;
    defer if (!stopped) server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    const before = try dirBytes(data_dir);
    var doomed: Doomed = .{ .client = &a, .call = call };
    const t = try std.Thread.spawn(.{}, Doomed.run, .{&doomed});
    defer t.join();
    const wrote = waitForWrites(data_dir, before);
    std.Io.sleep(io(), .{ .nanoseconds = @intCast(more_ms * std.time.ns_per_ms) }, .awake) catch {};
    stopped = true;
    server.stop(); // SIGKILL
    try testing.expect(try wrote);
    const journal = try std.fmt.allocPrint(testing.allocator, "{s}/fle_migration.journal", .{data_dir});
    defer testing.allocator.free(journal);
    if (exists(journal)) {
        std.debug.print("a journal is left: a value may be out of the store\n", .{});
        return error.JournalLeft;
    }
}

/// Where in the migration a kill came, by what the second run had left to do.
const Kill = enum { in_the_middle, too_early, too_late };

/// Run `attempt` on fresh directories, changing how long after the first
/// writes it kills, until `wanted` kills came in the middle.
fn killInTheMiddle(comptime name: []const u8, wanted: usize, attempt: *const fn ([]const u8, u64) anyerror!Kill) !void {
    var dir_buf: [64]u8 = undefined;
    const data_dir = try freshDir(&dir_buf, name);
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    var delay_ms: u64 = 0;
    var got: usize = 0;
    for (0..40) |_| {
        _ = try freshDir(&dir_buf, name);
        switch (try attempt(data_dir, delay_ms)) {
            .in_the_middle => {
                got += 1;
                if (got == wanted) return;
                delay_ms += delay_ms / 16 + 1;
            },
            .too_early => delay_ms = if (got == 0) @max(50, delay_ms * 2) else delay_ms * 5 / 4,
            .too_late => delay_ms = delay_ms * 3 / 4,
        }
    }
    return error.NotKilledInTheMiddle;
}

fn killAt(delay_ms: u64, rest: Counts, first: i64) Kill {
    std.debug.print("killed {d} ms after the first writes; second run: {d} encrypted, {d} already\n", .{ delay_ms, rest.encrypted, rest.already });
    if (rest.already < first) return .too_early;
    return if (rest.encrypted == 0) .too_late else .in_the_middle;
}

const Doomed = struct {
    client: *util.QuicProtoClient,
    call: []const u8 = "CALL geode.fle.migrateEncrypt('MgKill', 'ssn', 5)",

    fn run(self: *Doomed) void {
        var r = self.client.executeAndCollectWithTimeout(std.heap.smp_allocator, self.call, util.emptyParams(), 100, 120) catch return;
        r.deinit(std.heap.smp_allocator);
    }
};

test "audit: migrations of two graphs at the same time both finish" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir_buf: [64]u8 = undefined;
    const data_dir = try freshDir(&dir_buf, "migratetwo");
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    var server = try fixture.Server.start(data_dir);
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    var b = try server.admin("pii");
    defer b.deinit();
    const total = 1200;
    try seedMany(&a, total);
    try quicOk(&b, "CREATE GRAPH mgother");
    try quicOk(&b, "USE GRAPH mgother");
    try seedMany(&b, 200);
    try quicOk(&a, "CALL geode.fle.configureField('MgKill', 'ssn', {visibility: ['pii']})");
    try quicOk(&a, "CALL geode.fle.grantRole('geode', 'pii')");
    const before = try dirBytes(data_dir);
    var first: Doomed = .{ .client = &a };
    const own = own: {
        const t = try std.Thread.spawn(.{}, Doomed.run, .{&first});
        defer t.join();
        try testing.expect(try waitForWrites(data_dir, before));
        break :own migrate(&b, "CALL geode.fle.migrateEncrypt('MgKill', 'ssn', 10, null, 'mgother')");
    };
    try testing.expectEqual(Counts{ .encrypted = 200, .already = 0, .complete = true }, try own);
    try testing.expectEqual(Counts{ .encrypted = 0, .already = total, .complete = true }, try migrate(&a, "CALL geode.fle.migrateEncrypt('MgKill', 'ssn')"));
    try quicAll(&a, "MATCH (n:MgKill {k: 7}) RETURN n.ssn", 1, "SECRET-KILL");
    try quicAll(&b, "MATCH (n:MgKill {k: 7}) RETURN n.ssn", 1, "SECRET-KILL");
}

test "audit: a server killed in the middle of migrateEncrypt loses no value and returns no plaintext to a role without access; a second run finishes it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try killInTheMiddle("migratekill", 2, killNodes);
}

fn killNodes(data_dir: []const u8, delay_ms: u64) !Kill {
    const total = 1200;
    {
        var server = try fixture.Server.start(data_dir);
        defer server.stop();
        var a = try server.admin("pii");
        defer a.deinit();
        try seedMany(&a, total);
        try quicOk(&a, "CALL geode.fle.configureField('MgKill', 'ssn', {visibility: ['pii']})");
        try quicOk(&a, "CALL geode.fle.grantRole('geode', 'pii')");
    }
    try killDuring(data_dir, "CALL geode.fle.migrateEncrypt('MgKill', 'ssn', 5)", delay_ms);
    var server = try fixture.Server.start(data_dir);
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    var other = try server.admin("support");
    defer other.deinit();
    var q_buf: [128]u8 = undefined;
    var k: usize = 0;
    while (k < total) : (k += 100) {
        const q = try std.fmt.bufPrint(&q_buf, "MATCH (n:MgKill) WHERE n.k >= {d} AND n.k < {d} RETURN n.ssn", .{ k, k + 100 });
        try quicAll(&a, q, 100, "SECRET-KILL");
        try quicAll(&other, q, 100, fixture.redacted);
    }
    const rest = try migrate(&a, "CALL geode.fle.migrateEncrypt('MgKill', 'ssn')");
    try testing.expectEqual(@as(i64, total), rest.encrypted + rest.already);
    try testing.expect(rest.complete);
    try fixture.expectNoneOnDisk(data_dir, "after the second run");
    try quicAll(&a, "MATCH (n:MgKill {k: 7}) RETURN n.ssn", 1, "SECRET-KILL");
    return killAt(delay_ms, rest, 1);
}

/// Every value of the relationships' field that is missing: its record's k.
fn missingNotes(c: *util.QuicProtoClient, buf: []i64) ![]i64 {
    var r = try c.executeAndCollectWithTimeout(testing.allocator, "MATCH ()-[r:RKill]->() WHERE r.note IS NULL RETURN r.k", util.emptyParams(), 1000, 60);
    defer r.deinit(testing.allocator);
    if (r.error_code) |code| {
        std.debug.print("{s} {?s}\n", .{ code, r.error_message });
        return error.UnexpectedStatus;
    }
    if (r.rows.len > buf.len) return error.TooManyMissing;
    for (r.rows, buf[0..r.rows.len]) |row, *out| out.* = row[0].int;
    return buf[0..r.rows.len];
}

/// Say which files hold the lost value `k` in plaintext.
fn findLost(data_dir: []const u8, k: i64, when: []const u8) !void {
    var needle_buf: [32]u8 = undefined;
    const needle = try std.fmt.bufPrint(&needle_buf, "NOTE-{d:0>5}-END", .{@as(u64, @intCast(k))});
    std.debug.print("lost value of k={d}, {s}: in plaintext on disk: {}\n", .{ k, when, try fixture.dirContains(data_dir, needle) });
}

test "audit: a server killed in the middle of migrateEncrypt loses no relationship's value" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try killInTheMiddle("migratekilledge", 4, killEdges);
}

fn killEdges(data_dir: []const u8, delay_ms: u64) !Kill {
    const total = 2000;
    {
        var server = try fixture.Server.start(data_dir);
        defer server.stop();
        var a = try server.admin("pii");
        defer a.deinit();
        var i: u32 = 0;
        while (i < total) : (i += 50) {
            var q: std.Io.Writer.Allocating = .init(testing.allocator);
            defer q.deinit();
            for (i..i + 50) |k| try q.writer.print("{s}(:RFrom {{k: {d}}})-[:RKill {{k: {d}, note: 'NOTE-{d:0>5}-END'}}]->(:RTo {{k: {d}}})", .{ if (k == i) "CREATE " else ", ", k, k, k, k });
            try quicOk(&a, q.written());
        }
        try quicOk(&a, "CALL geode.fle.configureField('RKill', 'note', {visibility: ['pii']})");
        try quicOk(&a, "CALL geode.fle.grantRole('geode', 'pii')");
    }
    try killDuring(data_dir, "CALL geode.fle.migrateEncrypt('RKill', 'note', 10)", delay_ms);
    var server = try fixture.Server.start(data_dir);
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    var lost_buf: [64]i64 = undefined;
    const lost = try missingNotes(&a, &lost_buf);
    if (lost.len > 0) {
        try findLost(data_dir, lost[0], "after the start");
        return error.ValueLost;
    }
    const rest = try migrate(&a, "CALL geode.fle.migrateEncrypt('RKill', 'note')");
    try testing.expect(rest.complete);
    try testing.expectEqual(@as(i64, total), rest.encrypted + rest.already);
    try testing.expectEqual(@as(usize, 0), (try missingNotes(&a, &lost_buf)).len);
    return killAt(delay_ms, rest, 1);
}

test "audit: after a kill, migrateEncrypt reports complete only once the full-text indexes over the field on other labels hold none of its values" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try killInTheMiddle("migratekillfts", 1, killIndexed);
}

/// Kill a migration `delay_ms` after its first writes and run it again. When
/// the kill came after the indexed nodes were done and before the rest was,
/// the second run rewrites none of the indexed ones: check what it leaves.
fn killIndexed(data_dir: []const u8, delay_ms: u64) !Kill {
    const search = "CALL geode.fts.search('mg_ft', 'zebraone')";
    const indexed = 5; // the first nodes the migration comes to
    const total = 1200 + indexed;
    {
        var server = try fixture.Server.start(data_dir);
        defer server.stop();
        var a = try server.admin("pii");
        defer a.deinit();
        try quicOk(&a, "CREATE INDEX mg_ft FOR (n:MgFt) ON (n.ssn) USING fulltext");
        for (0..indexed) |_| try quicOk(&a, "CREATE (:MgKill:MgFt {k: -1, ssn: 'zebraone secretalpha'})");
        try seedMany(&a, total - indexed);
        try quicOk(&a, "CALL geode.fle.configureField('MgKill', 'ssn', {visibility: ['pii']})");
        try quicOk(&a, "CALL geode.fle.grantRole('geode', 'pii')");
        try testing.expectEqual(@as(usize, indexed), try rowCount(&a, search));
    }
    try killDuring(data_dir, "CALL geode.fle.migrateEncrypt('MgKill', 'ssn')", delay_ms);
    var server = try fixture.Server.start(data_dir);
    var stopped = false;
    defer if (!stopped) server.stop();
    {
        var a = try server.admin("pii");
        defer a.deinit();
        var other = try server.admin("support");
        defer other.deinit();
        const rest = try migrate(&a, "CALL geode.fle.migrateEncrypt('MgKill', 'ssn')");
        const at = killAt(delay_ms, rest, indexed);
        try testing.expect(rest.complete);
        try testing.expectEqual(@as(i64, total), rest.encrypted + rest.already);
        try testing.expectEqual(@as(usize, 0), try rowCount(&other, search));
        try testing.expect(!try fixture.dirContains(data_dir, "secretalpha"));
        if (at != .in_the_middle) return at;
        // The index works on: a node its field is not protected on.
        try quicOk(&a, "CREATE (:MgFt {ssn: 'zebraone public'})");
        try testing.expectEqual(@as(usize, 1), try rowCount(&other, search));
    }
    stopped = true;
    try server.stopClean();
    try testing.expect(!try fixture.dirContains(data_dir, "secretalpha"));
    return .in_the_middle;
}

test "audit: a session without a tenant reads the sealed values of a tenant's records, as it reads their other values" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir_buf: [64]u8 = undefined;
    const data_dir = try freshDir(&dir_buf, "unscoped");
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    var server = try fixture.Server.start(data_dir);
    defer server.stop();
    var all = try server.admin("pii");
    defer all.deinit();
    var other = try server.admin("support");
    defer other.deinit();
    try quicOk(&all, "CALL geode.fle.configureField('TnS', 'ssn', {visibility: ['pii']})");
    try quicOk(&all, "CALL geode.fle.configureField('TnR', 'note', {visibility: ['pii']})");
    try quicOk(&all, "CALL geode.fle.grantRole('geode', 'pii')");
    {
        var acme = try util.QuicProtoClient.connect(testing.allocator, server.addr);
        defer acme.deinit();
        var h = try acme.helloFull(testing.allocator, util.defaultUsername(), util.defaultPassword(), null, "acme", "pii");
        defer h.deinit(testing.allocator);
        try testing.expect(h.success);
        try quicOk(&acme, "CREATE (:TnS {k: 1, ssn: 'SECRET-T'})-[:TnR {note: 'SECRET-T'}]->(:TnS {k: 2, ssn: 'SECRET-T'})");
        try quicAll(&acme, "MATCH (n:TnS) RETURN n.ssn", 2, "SECRET-T");
    }
    const queries = [_]struct { q: []const u8, rows: usize }{
        .{ .q = "MATCH (n:TnS) RETURN n.ssn", .rows = 2 },
        .{ .q = "MATCH (n:TnS) WHERE n.ssn IS NOT NULL RETURN n.ssn", .rows = 2 },
        .{ .q = "MATCH (n:TnS {k: 1}) RETURN n.ssn", .rows = 1 },
        .{ .q = "MATCH (n:TnS)-[r:TnR]->(m:TnS) RETURN r.note", .rows = 1 },
        .{ .q = "MATCH (n:TnS)-[r:TnR]->(m:TnS) RETURN m.ssn", .rows = 1 },
        .{ .q = "MATCH (n:TnS) RETURN n.ssn ORDER BY n.k", .rows = 2 },
    };
    var bad: usize = 0;
    for (queries) |c| {
        quicAll(&all, c.q, c.rows, "SECRET-T") catch |err| {
            std.debug.print("{s}: {s}\n", .{ c.q, @errorName(err) });
            bad += 1;
        };
        try quicAll(&other, c.q, c.rows, fixture.redacted);
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

// CANARY: REQ=REQ-AUDIT-FLE-SNAPSHOT-TENANT; FEATURE="FieldLevelEncryption"; ASPECT=ImageKeepsTenant; STATUS=TESTED; TEST=tests/test_audit_fle_migrate_graph.zig; OWNER=security; UPDATED=2026-12-24
test "audit: a scan reads a tenant's sealed values of nodes changed since it began" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const total = 1200;
    var dir_buf: [64]u8 = undefined;
    const data_dir = try freshDir(&dir_buf, "tenantimage");
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    var server = try fixture.Server.startWith(data_dir, &.{"GEODE_INLINE_RESULTS=0"});
    defer server.stop();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var all = try server.admin("pii");
    defer all.deinit();
    try quicOk(&all, "CALL geode.fle.configureField('TnI', 'ssn', {visibility: ['pii']})");
    try quicOk(&all, "CALL geode.fle.grantRole('geode', 'pii')");
    var acme = try util.QuicProtoClient.connect(testing.allocator, server.addr);
    defer acme.deinit();
    var h = try acme.helloFull(testing.allocator, util.defaultUsername(), util.defaultPassword(), null, "acme", "pii");
    defer h.deinit(testing.allocator);
    try testing.expect(h.success);
    var at: usize = 0;
    while (at < total) : (at += 100) {
        var q: std.Io.Writer.Allocating = .init(aa);
        for (at..at + 100) |k| try q.writer.print("{s}(:TnI {{k: {d}, v: 0, ssn: 'SECRET-T'}})", .{ if (k == at) "CREATE " else ", ", k });
        try quicOk(&acme, q.written());
    }
    try all.writeMessage(.{ .execute = .{ .session_id = "", .query = "MATCH (n:TnI) RETURN n.ssn, n.v", .params = .empty } });
    try testing.expect((try all.readPacket(aa, 60_000)).quic.?.execute.payload.? == .schema);
    var rows: usize = 0;
    var bad: usize = 0;
    var pages: usize = 0;
    while (true) : (pages += 1) {
        try all.writeMessage(.{ .pull = .{ .request_id = 1, .page_size = 100, .session_id = "" } });
        const reply = (try all.readPacket(aa, 60_000)).quic.?.pull.response.?;
        const page = switch (reply.payload.?) {
            .page => |p| p,
            else => {
                std.debug.print("page {d}: {s}\n", .{ pages, reply.status.?.status_class });
                return error.UnexpectedPayload;
            },
        };
        for (page.rows.items) |row| {
            rows += 1;
            const ssn = row.values.items[0].kind orelse return error.NullValue;
            const v = row.values.items[1].kind orelse return error.NullValue;
            if (ssn != .string_val or !std.mem.eql(u8, ssn.string_val.value, "SECRET-T") or v.int_val.value != 0) bad += 1;
        }
        if (page.final) break;
        if (pages == 0) try quicOk(&acme, "MATCH (n:TnI) SET n.v = 1");
    }
    try testing.expectEqual(@as(usize, total), rows);
    try testing.expectEqual(@as(usize, 0), bad);
}
