// Audit 2026-12-22, second review, MINOR 1: a user without a protected
// field's role could make its later values readable: after `REMOVE n:P` the
// next value is stored in plaintext, and `SET n:A REMOVE n.ssn` moves the next
// one to the readers of A. Removing a protected value needs a role from the
// field's visibility list; it reveals nothing, so the role is enough. Removing
// a label that configures a protected field ends the protection, whether or
// not the node has a value, and needs what reading needs: the role on every
// such field and GPS decrypt_field, which only an Admin has today. This holds
// whatever the form of the statement; deleting the node, overwriting the value
// and removing any other label or property need neither.
//
// A real `geode serve` over QUIC, standalone and as a one-node cluster.
// No mocks.
//
// CANARY: REQ=REQ-AUDIT-FLE-REMOVE-NEEDS-ROLE; FEATURE="FieldLevelEncryption"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_fle_label_removal.zig; OWNER=security; UPDATED=2026-12-22

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const fixture = @import("audit_fle_server_fixture.zig");
const util = @import("proto_test_util.zig");

const quicOk = fixture.quicOk;
const quicAll = fixture.quicAll;
const quicSoon = fixture.quicSoon;

const writer = "fleremovewriter";
const writer_password = "Writer Fle Remove Passphrase 1";
/// A service account: readwrite, and holds the FLE role pii.
const holder = "fleremoveholder";
const holder_password = "Holder Fle Remove Passphrase 1";

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn freshDir(buf: []u8, comptime name: []const u8) ![]const u8 {
    const data_dir = try std.fmt.bufPrint(buf, "/tmp/geode-fle-" ++ name ++ "-{d}", .{std.os.linux.getpid()});
    std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io(), data_dir);
    return data_dir;
}

/// PRm and ARm configure ssn for different roles; the writer has neither.
fn configure(a: *util.QuicProtoClient) !void {
    try quicOk(a, "CREATE USER " ++ writer ++ " SET PASSWORD '" ++ writer_password ++ "' ROLE readwrite");
    try quicOk(a, "CALL geode.fle.configureField('PRm', 'ssn', {visibility: ['pii']})");
    try quicOk(a, "CALL geode.fle.configureField('ARm', 'ssn', {visibility: ['support']})");
    try quicOk(a, "CALL geode.fle.grantRole('geode', 'pii')");
    try quicOk(a, "CREATE USER " ++ holder ++ " SET PASSWORD '" ++ holder_password ++ "' ROLE readwrite");
    try quicOk(a, "CALL geode.fle.grantRole('" ++ holder ++ "', 'pii')");
}

fn refusals(w: *util.QuicProtoClient, queries: []const []const u8) !void {
    var failed = false;
    for (queries) |q| fixture.quicRefused(w, q, "42501") catch {
        failed = true;
    };
    try testing.expect(!failed);
}

test "audit: removing a protected value or the label that governs it needs the field's role, in every form of the statement" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir_buf: [64]u8 = undefined;
    const data_dir = try freshDir(&dir_buf, "remove");
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    var server = try fixture.Server.start(data_dir);
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    // Written before the field was configured, and never migrated.
    try quicOk(&a, "CREATE (:PRm:KRm {k: 9, ssn: 'old plaintext'})");
    try configure(&a);
    try quicOk(&a, "CREATE (:PRm:KRm {k: 1, z: 1, ssn: 'SECRET-1'})-[:RRm]->(:KRm {k: 2})");
    try quicOk(&a, "CREATE (:PRm:KRm {k: 3, ssn: 77})");
    var w = try server.as(writer, writer_password);
    defer w.deinit();

    try refusals(&w, &.{
        "MATCH (n:KRm {k: 1}) REMOVE n:PRm",
        "MATCH (n:KRm {k: 1}) REMOVE n.ssn",
        "MATCH (n:KRm {k: 1}) SET n.ssn = null",
        "MATCH (n:KRm {k: 1}) SET n = {k: 1}",
        "MATCH (n:KRm {k: 1}) SET n = {k: 1, ssn: null}",
        "MATCH (n:KRm {k: 1}), (m:KRm {k: 2}) SET n = m",
        "MATCH (n:KRm {k: 1}) SET n:ARm REMOVE n.ssn",
        "MATCH (n:KRm {k: 1}) SET n:ARm REMOVE n:PRm",
        "MATCH (n:KRm {k: 1}) REMOVE n.ssn RETURN count(*)",
        "MATCH (n:KRm {k: 1})-[:RRm]->(m) REMOVE n.ssn",
        "MATCH (n:KRm {k: 1})-[:RRm]->(m) REMOVE n:PRm",
        "MATCH (n:KRm {k: 1}), (m:KRm {k: 2}) REMOVE n.ssn, n:PRm",
        "MERGE (n:KRm {k: 1}) ON MATCH SET n.ssn = null",
        "FOR x IN [1] MATCH (n:KRm {k: x}) REMOVE n.ssn",
        "MATCH (n:KRm {k: 3}) REMOVE n.ssn",
        "MATCH (n:KRm {k: 9}) REMOVE n:PRm",
        "MATCH (n:KRm {k: 9}) REMOVE n.ssn",
        // Every node of the statement, or none.
        "MATCH (n:KRm) REMOVE n:PRm",
    });
    // Nothing of a refused statement stayed.
    try quicAll(&a, "MATCH (n:PRm:KRm {k: 1}) RETURN n.ssn", 1, "SECRET-1");
    try quicAll(&a, "MATCH (n:PRm:KRm {k: 9}) RETURN n.ssn", 1, "old plaintext");
    var gone = try a.executeAndCollect(testing.allocator, "MATCH (n:ARm) RETURN n.k", util.emptyParams(), 10);
    defer gone.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), gone.rows.len);

    // What needs no role: another property, a label that configures nothing,
    // overwriting (the value stays governed by PRm), deleting the node.
    try quicOk(&w, "MATCH (n:KRm {k: 1}) REMOVE n.z");
    try quicOk(&w, "MATCH (n:KRm {k: 1}) SET n:ARm");
    try fixture.quicRefused(&w, "MATCH (n:KRm {k: 1}) REMOVE n:ARm", "42501"); // it configures ssn too
    try quicOk(&w, "MATCH (n:KRm {k: 1}) SET n:FreeRm");
    try quicOk(&w, "MATCH (n:KRm {k: 1}) REMOVE n:FreeRm");
    try quicOk(&w, "MATCH (n:KRm {k: 1}) SET n.ssn = 'SECRET-BY-WRITER'");
    try quicOk(&w, "MATCH (n:KRm {k: 1}) SET n = {k: 1, ssn: 'SECRET-REPLACED'}");
    try quicAll(&a, "MATCH (n:PRm {k: 1}) RETURN n.ssn", 1, "SECRET-REPLACED");
    try quicAll(&w, "MATCH (n:PRm {k: 1}) RETURN n.ssn", 1, fixture.redacted);
    try quicOk(&w, "MATCH (n:KRm {k: 3}) DELETE n");
    try quicOk(&w, "MATCH (n:KRm {k: 1}) DETACH DELETE n");
    // The role's holder may.
    try quicOk(&a, "CREATE (:PRm:KRm {k: 4, ssn: 'SECRET-4'}), (:PRm:KRm {k: 5, ssn: 'SECRET-5'})");
    try quicOk(&a, "MATCH (n:KRm {k: 4}) REMOVE n.ssn");
    try quicOk(&a, "MATCH (n:KRm {k: 5}) REMOVE n:PRm");
    // Its value gone, the label still decides how the next one is stored.
    try fixture.quicRefused(&w, "MATCH (n:KRm {k: 4}) REMOVE n:PRm", "42501");
    try quicOk(&a, "MATCH (n:KRm {k: 4}) REMOVE n:PRm");

    // The next value of a configured key on a node without the label is
    // stored as written: said once per field.
    try quicOk(&w, "MATCH (n:KRm {k: 4}) SET n.ssn = 'open 1'");
    try quicOk(&w, "MATCH (n:KRm {k: 4}) SET n.ssn = 'open 2'");
    const out = try server.handle.readLogTail(testing.allocator, 1 << 26);
    defer testing.allocator.free(out);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "stored unencrypted"));
    try testing.expect(std.mem.indexOf(u8, out, "open 1") == null);
}

test "audit: a cluster leader refuses the same removals before it proposes them" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir_buf: [64]u8 = undefined;
    const data_dir = try freshDir(&dir_buf, "removecluster");
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    {
        // The FLE procedures are refused in cluster mode.
        var server = try fixture.Server.start(data_dir);
        var stopped = false;
        defer if (!stopped) server.stop();
        {
            var a = try server.admin("pii");
            defer a.deinit();
            try configure(&a);
        }
        stopped = true;
        try server.stopClean();
    }
    var server = try fixture.Server.startCluster(data_dir, &.{});
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    try fixture.firstClusterWrite(&a, "CREATE (:PRm:KRm {k: 1})");
    try quicOk(&a, "MATCH (n:KRm {k: 1}) SET n.ssn = 'SECRET-C'");
    var w = try server.as(writer, writer_password);
    defer w.deinit();
    try refusals(&w, &.{
        "MATCH (n:KRm {k: 1}) REMOVE n:PRm",
        "MATCH (n:KRm {k: 1}) REMOVE n.ssn",
        "MATCH (n:KRm {k: 1}) SET n.ssn = null",
        "MATCH (n:KRm {k: 1}) SET n:ARm REMOVE n:PRm",
        "MATCH (n:KRm {k: 1}) SET n:ARm REMOVE n.ssn",
        "MERGE (n:KRm {k: 1}) ON MATCH SET n.ssn = null",
    });
    try quicSoon(&a, "MATCH (n:PRm {k: 1}) RETURN n.ssn", "SECRET-C");
    try quicOk(&w, "MATCH (n:KRm {k: 1}) SET n.ssn = 'SECRET-D'");
    try quicSoon(&a, "MATCH (n:PRm {k: 1}) RETURN n.ssn", "SECRET-D");
    try quicOk(&a, "MATCH (n:KRm {k: 1}) REMOVE n.ssn");
    // No value: the label is still its readers' to remove.
    try quicOk(&a, "CREATE (:PRm:KRm {k: 2})");
    try fixture.quicSoon(&a, "MATCH (n:KRm {k: 2}) RETURN 'there'", "there");
    try refusals(&w, &.{
        "MATCH (n:KRm {k: 1}) REMOVE n:PRm",
        "MATCH (n:KRm {k: 2}) REMOVE n:PRm",
        "MATCH (n:KRm {k: 2}) SET n:ARm REMOVE n:PRm",
    });
    var h = try server.asRole(holder, holder_password, "pii");
    defer h.deinit();
    // The holder of the role may take the value, not end the protection.
    try quicOk(&a, "MATCH (n:KRm {k: 2}) SET n.ssn = 'SECRET-E'");
    try quicSoon(&a, "MATCH (n:PRm {k: 2}) RETURN n.ssn", "SECRET-E");
    try refusals(&h, &.{
        "MATCH (n:KRm {k: 1}) REMOVE n:PRm",
        "MATCH (n:KRm {k: 2}) REMOVE n:PRm",
        "MATCH (n:KRm {k: 2}) REMOVE n:PRm, n.ssn",
        "MATCH (n:KRm {k: 2}) SET n:ARm REMOVE n:PRm",
    });
    try quicOk(&h, "MATCH (n:KRm {k: 2}) REMOVE n.ssn");
    try quicOk(&a, "MATCH (n:KRm {k: 1}) REMOVE n:PRm");
}

test "audit third review 1: a role from the visibility list is enough to remove a value, for a user who is not an Admin and may not read the value; without it an Admin may not either, and an empty list lets nobody" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir_buf: [64]u8 = undefined;
    const data_dir = try freshDir(&dir_buf, "removerole");
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    var server = try fixture.Server.start(data_dir);
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    try configure(&a);
    for (1..7) |k| {
        var buf: [96]u8 = undefined;
        try quicOk(&a, try std.fmt.bufPrint(&buf, "CREATE (:PRm:KRm {{k: {d}, ssn: 'SECRET-{d}'}})", .{ k, k }));
    }
    var h = try server.asRole(holder, holder_password, "pii");
    defer h.deinit();
    // Reading also needs GPS decrypt_field, which only an Admin has today.
    try quicAll(&h, "MATCH (n:PRm {k: 1}) RETURN n.ssn", 1, fixture.redacted);
    try quicAll(&a, "MATCH (n:PRm {k: 1}) RETURN n.ssn", 1, "SECRET-1");
    var refused = false;
    for ([_][]const u8{
        "MATCH (n:KRm {k: 1}) REMOVE n.ssn",
        "MATCH (n:KRm {k: 2}) SET n.ssn = null",
        "MATCH (n:KRm {k: 3}) SET n = {k: 3}",
        "MERGE (n:KRm {k: 5}) ON MATCH SET n.ssn = null",
    }) |q| quicOk(&h, q) catch {
        refused = true;
    };
    try testing.expect(!refused);
    // It took the value; what the owner sets next is as protected as before.
    try quicOk(&a, "MATCH (n:KRm {k: 1}) SET n.ssn = 'SECRET-NEXT'");
    try quicAll(&h, "MATCH (n:KRm {k: 1}) RETURN n.ssn", 1, fixture.redacted);
    try quicAll(&h, "MATCH (n:KRm {k: 4}) RETURN n.ssn", 1, fixture.redacted);

    // The same user, its HELLO naming no role or one it does not hold; an
    // Admin without the role.
    inline for (.{ "", "support" }) |role| {
        var other = try server.asRole(holder, holder_password, role);
        defer other.deinit();
        try refusals(&other, &.{ "MATCH (n:KRm {k: 6}) REMOVE n.ssn", "MATCH (n:KRm {k: 6}) REMOVE n:PRm" });
        var plain_admin = try server.admin(role);
        defer plain_admin.deinit();
        try refusals(&plain_admin, &.{ "MATCH (n:KRm {k: 6}) REMOVE n.ssn", "MATCH (n:KRm {k: 6}) REMOVE n:PRm" });
    }

    // An empty list: nobody, until an Admin puts a role on it.
    try quicOk(&a, "CALL geode.fle.configureField('NRm', 'ssn', {visibility: []})");
    try quicOk(&a, "CREATE (:NRm:LRm {k: 1, ssn: 'SECRET-N'}), (:NRm:LRm {k: 2})");
    const nobody = [_][]const u8{ "MATCH (n:LRm {k: 1}) REMOVE n.ssn", "MATCH (n:LRm {k: 1}) REMOVE n:NRm", "MATCH (n:LRm {k: 2}) REMOVE n:NRm" };
    try refusals(&a, &nobody);
    try refusals(&h, &nobody);
    // The way out: a role made for this, so that no present holder of a role
    // reads the value meanwhile. A non-Admin account takes the value away; an
    // Admin the labels.
    try quicOk(&a, "CALL geode.fle.grantPlaintext('NRm', 'ssn', 'unlock')");
    try quicOk(&a, "CALL geode.fle.grantRole('" ++ holder ++ "', 'unlock')");
    try quicOk(&a, "CALL geode.fle.grantRole('geode', 'unlock')");
    try quicAll(&a, "MATCH (n:LRm {k: 1}) RETURN n.ssn", 1, fixture.redacted); // acts as pii
    {
        var u = try server.asRole(holder, holder_password, "unlock");
        defer u.deinit();
        try quicAll(&u, "MATCH (n:LRm {k: 1}) RETURN n.ssn", 1, fixture.redacted);
        try quicOk(&u, nobody[0]);
        try refusals(&u, nobody[1..]);
        var ua = try server.admin("unlock");
        defer ua.deinit();
        for (nobody[1..]) |q| try quicOk(&ua, q);
        try quicOk(&a, "CREATE (:NRm:LRm {k: 3, ssn: 'SECRET-N3'})");
        try quicAll(&ua, "MATCH (n:LRm {k: 3}) RETURN n.ssn", 1, "SECRET-N3");
        try quicOk(&a, "CALL geode.fle.revokePlaintext('NRm', 'ssn', 'unlock')");
        try quicOk(&a, "CALL geode.fle.revokeRole('" ++ holder ++ "', 'unlock')");
        try quicOk(&a, "CALL geode.fle.revokeRole('geode', 'unlock')");
        try quicAll(&ua, "MATCH (n:LRm {k: 3}) RETURN n.ssn", 1, fixture.redacted);
    }
    try refusals(&a, &.{ "MATCH (n:LRm {k: 3}) REMOVE n.ssn", "MATCH (n:LRm {k: 3}) REMOVE n:NRm" });
}

test "audit fourth review 1: the holder of a role who may not read cannot take the label away and have the next value stored in plaintext" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir_buf: [64]u8 = undefined;
    const data_dir = try freshDir(&dir_buf, "removeholder");
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    var server = try fixture.Server.start(data_dir);
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    try configure(&a);
    try quicOk(&a, "CREATE (:PRm:KRm {k: 1, ssn: 'SECRET-OLD'})-[:RRm]->(:KRm {k: 2}), (:PRm:KRm {k: 3}), (:PRm:KRm {k: 4, ssn: 'SECRET-4'})");
    var h = try server.asRole(holder, holder_password, "pii");
    defer h.deinit();
    try quicAll(&h, "MATCH (n:KRm {k: 1}) RETURN n.ssn", 1, fixture.redacted);
    var refused = true;
    for ([_][]const u8{
        "MATCH (n:KRm {k: 1}) REMOVE n:PRm, n.ssn",
        "MATCH (n:KRm {k: 1}) REMOVE n:PRm",
        "MATCH (n:KRm {k: 3}) REMOVE n:PRm",
        "MATCH (n:KRm {k: 1}) SET n:ARm REMOVE n:PRm",
        "MATCH (n:KRm {k: 1}) REMOVE n:PRm RETURN count(*)",
        "MATCH (n:KRm {k: 1})-[:RRm]->(m) REMOVE n:PRm",
        "MATCH (n:KRm) REMOVE n:PRm",
        "FOR x IN [1, 3] MATCH (n:KRm {k: x}) REMOVE n:PRm",
    }) |q| fixture.quicRefused(&h, q, "42501") catch {
        refused = false;
    };
    try quicOk(&a, "MATCH (n:KRm {k: 1}) SET n.ssn = 'SECRET-NEXT'");
    try quicAll(&h, "MATCH (n:KRm {k: 1}) RETURN n.ssn", 1, fixture.redacted);
    try testing.expect(refused);
    try fixture.expectNoneOnDisk(data_dir, "after the refused removals");
    // The value alone, a label that protects nothing, and the whole node.
    try quicOk(&h, "MATCH (n:KRm {k: 1}) REMOVE n.ssn");
    try quicOk(&h, "MATCH (n:KRm {k: 1}) SET n:FreeRm");
    try quicOk(&h, "MATCH (n:KRm {k: 1}) REMOVE n:FreeRm");
    try quicOk(&h, "MATCH (n:KRm {k: 4}) DELETE n");
    // An Admin who holds the role may.
    try quicOk(&a, "MATCH (n:KRm {k: 1}) REMOVE n:PRm");
}

test "audit third review 2: a label that configures a protected field is not removed without the role from a node that has no value yet" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir_buf: [64]u8 = undefined;
    const data_dir = try freshDir(&dir_buf, "removeempty");
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    var server = try fixture.Server.start(data_dir);
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    try configure(&a);
    try quicOk(&a, "CALL geode.fle.configureField('MRm', 'ssn', {visibility: ['pii']})");
    try quicOk(&a, "CALL geode.fle.configureField('MRm', 'pay', {visibility: ['hr']})");
    try quicOk(&a, "CREATE (:PRm:KRm {k: 1})-[:RRm]->(:KRm {k: 2}), (:PRm:KRm {k: 3}), (:MRm:TwoRm {k: 1})");
    var w = try server.as(writer, writer_password);
    defer w.deinit();
    try refusals(&w, &.{
        "MATCH (n:KRm {k: 1}) REMOVE n:PRm",
        "MATCH (n:KRm {k: 1}) SET n:ARm REMOVE n:PRm",
        "MATCH (n:KRm {k: 1}) REMOVE n:PRm RETURN count(*)",
        "MATCH (n:KRm {k: 1})-[:RRm]->(m) REMOVE n:PRm",
        "MATCH (n:KRm {k: 1}), (m:KRm {k: 2}) REMOVE n:PRm",
        "MATCH (n:KRm) REMOVE n:PRm",
        "FOR x IN [1, 3] MATCH (n:KRm {k: x}) REMOVE n:PRm",
        "MATCH (n:TwoRm) REMOVE n:MRm",
    });
    // What the owner sets afterwards is sealed.
    try quicOk(&a, "MATCH (n:KRm {k: 1}) SET n.ssn = 'SECRET-AFTER'");
    try quicAll(&w, "MATCH (n:KRm {k: 1}) RETURN n.ssn", 1, fixture.redacted);
    try fixture.expectNoneOnDisk(data_dir, "after the refused removals");
    // A label the node does not have, and one that configures nothing.
    try quicOk(&w, "MATCH (n:KRm {k: 2}) REMOVE n:PRm");
    try quicOk(&w, "MATCH (n:KRm {k: 3}) SET n:FreeRm");
    try quicOk(&w, "MATCH (n:KRm {k: 3}) REMOVE n:FreeRm");
    // Every field the label configures counts.
    try fixture.quicRefused(&a, "MATCH (n:TwoRm) REMOVE n:MRm", "42501");
    try quicOk(&a, "CALL geode.fle.grantPlaintext('MRm', 'pay', 'pii')");
    try quicOk(&a, "MATCH (n:TwoRm) REMOVE n:MRm");
    try quicOk(&a, "MATCH (n:KRm {k: 3}) REMOVE n:PRm");
}
