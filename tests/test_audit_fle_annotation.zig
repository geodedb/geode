// Audit 2026-12-22: `CREATE GRAPH TYPE gt AS { ssn text @encrypted(...) }`
// answered OK and did nothing: a graph type is parsed, not stored, so the
// field stayed in plaintext while its owner believed it encrypted. A graph
// type with a field annotation is refused (0A000) with a message that names
// `geode.fle.configureField`; one without annotations is accepted as before.
//
// A real `geode serve` over QUIC. No mocks.
//
// CANARY: REQ=REQ-AUDIT-FLE-ANNOTATION-REFUSED; FEATURE="FieldLevelEncryption"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_fle_annotation.zig; OWNER=security; UPDATED=2026-12-22

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const fixture = @import("audit_fle_server_fixture.zig");
const util = @import("proto_test_util.zig");

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

test "audit: a graph type with a field annotation is refused and names the way to encrypt a field; one without is accepted" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir_buf: [64]u8 = undefined;
    const data_dir = try std.fmt.bufPrint(&dir_buf, "/tmp/geode-fle-annotation-{d}", .{std.os.linux.getpid()});
    std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io(), data_dir);
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    var server = try fixture.Server.start(data_dir);
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();

    var failed = false;
    for ([_][]const u8{
        "CREATE GRAPH TYPE Gt AS { ssn text @encrypted(alg:\"AES-256-GCM\", key_scope:\"field\") }",
        "CREATE GRAPH TYPE Gt AS { id int, email text @searchable(index:\"blind-hmac-sha256\") }",
        "CREATE GRAPH TYPE Gt AS { ssn text @visible(to_roles:[\"pii\"]), id int }",
        "CREATE GRAPH TYPE Gt AS { ssn text @classify(tags:[\"PII\"]) }",
        "CREATE GRAPH TYPE IF NOT EXISTS Gt AS { ssn text @encrypted(alg:\"AES-256-GCM\", key_scope:\"field\") }",
    }) |query| {
        var r = try a.executeAndCollect(testing.allocator, query, util.emptyParams(), 10);
        defer r.deinit(testing.allocator);
        const named = if (r.error_message) |m| std.mem.indexOf(u8, m, "CALL geode.fle.configureField(") != null else false;
        if (!std.mem.eql(u8, r.error_code orelse "accepted", "0A000") or !named) {
            std.debug.print("{s}: {s} {?s}\n", .{ query, r.error_code orelse "accepted", r.error_message });
            failed = true;
        }
    }
    try testing.expect(!failed);
    try fixture.quicOk(&a, "CREATE GRAPH TYPE Gt AS { ssn text, id int }");

    // The way the message names protects the field.
    try fixture.quicOk(&a, "CALL geode.fle.configureField('Gt', 'ssn', {visibility: ['pii']})");
    try fixture.quicOk(&a, "CREATE (:Gt {ssn: 'SECRET-CONFIGURED'})");
    try fixture.expectNoneOnDisk(data_dir, "after configureField");
}
