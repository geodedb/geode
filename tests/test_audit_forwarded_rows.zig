// Review of 2026-12-24: what a forwarded user is shown under expression
// policies, on both transports, and what a gRPC client that pulls for itself
// gets after a forwarded request (Execute, then Pull: two requests, of which
// only the first carries the envelope).
//
// The policies: a real `geode serve`, a cluster of one, over QUIC and gRPC.
// The Pull: the gRPC handlers in process, as no gRPC method reaches Pull (the
// server pushes the pages of an Execute).
//
// CANARY: REQ=REQ-AUDIT-FORWARDED-IDENTITY; FEATURE="EnvelopeTrustGate"; ASPECT=ForwardedRowsAndPull; STATUS=TESTED; TEST=tests/test_audit_forwarded_rows.zig; OWNER=security; UPDATED=2026-12-24
const std = @import("std");
const builtin = @import("builtin");
const geode = @import("geode");
const schema = @import("schema");
const grpc = @import("grpc_impl").impl;
const fx = @import("sonny738_r12_grpc_fixture.zig");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");
const fixture = @import("audit_fle_server_fixture.zig");
const forwarded = @import("forwarded_fixture.zig");

const testing = std.testing;
const a = testing.allocator;
const password = "A Passphrase For Fwd Rows";

/// :Owned nodes by owner; the peer owns none. Two rows a page.
const owned = [_]struct { user: ?forwarded.User, rows: usize }{
    .{ .user = .{ .name = "fwdalice" }, .rows = 3 },
    .{ .user = .{ .name = "fwdbob" }, .rows = 5 },
    .{ .user = null, .rows = 0 },
};

test "an expression policy is decided for the forwarded user" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir = try scratch.ScratchDir.create("audit-forwarded-rows");
    defer dir.remove();
    const data = try std.fs.path.join(a, &.{ dir.path(), "data" });
    defer a.free(data);
    {
        var server = try fixture.Server.startWith(data, &.{});
        {
            errdefer server.stop();
            var admin = try server.as(util.defaultUsername(), util.defaultPassword());
            defer admin.deinit();
            for (owned) |o| {
                const user = o.user orelse continue;
                const create_user = try std.fmt.allocPrint(a, "CREATE USER {s} SET PASSWORD '" ++ password ++ "' ROLE readonly", .{user.name});
                defer a.free(create_user);
                try fixture.quicOk(&admin, create_user);
                const create = try std.fmt.allocPrint(a, "CREATE (:Owned {{owner: '{s}'}})", .{user.name});
                defer a.free(create);
                for (0..o.rows) |_| try fixture.quicOk(&admin, create);
            }
            try fixture.quicOk(&admin, "CREATE POLICY fwdown ON GRAPH * FOR READ USING owner = current_user()");
        }
        try server.stopClean();
    }
    var node = try forwarded.Node.start(data, &.{});
    defer node.stop();

    var wrong: usize = 0;
    for (forwarded.lanes) |lane| {
        var peer = try node.peer(lane, null);
        defer peer.deinit();
        // Twice in turn: nobody's rows stay for the next.
        for (0..2) |_| for (owned) |o| {
            const name = if (o.user) |u| u.name else "the peer";
            for ([_][]const u8{ "MATCH (n:Owned) RETURN n.owner AS o", "MATCH (n:Owned) RETURN n", "MATCH (n:Owned) WHERE n.owner <> '' RETURN n.owner AS o ORDER BY o" }) |q| {
                var answer = try peer.ask(q, o.user);
                defer answer.deinit();
                if (answer.result.error_code == null and answer.rows() == o.rows) continue;
                wrong += 1;
                std.debug.print("{t}, {s}: {s}: {s}, {d} rows; expected {d}\n", .{ lane, name, q, answer.code(), answer.rows(), o.rows });
            }
            var count = try peer.ask("MATCH (n:Owned) RETURN count(n) AS c", o.user);
            defer count.deinit();
            try testing.expectEqual(@as(usize, 1), count.rows());
            const got = count.result.rows[0][0].int;
            if (got == o.rows) continue;
            wrong += 1;
            std.debug.print("{t}, {s}: count(n) is {d}; expected {d}\n", .{ lane, name, got, o.rows });
        };
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const secret = "SSN-FWD-SECRET";
const redacted = "[REDACTED]";

/// The next page of `session`, one row: its single value, or its SQLSTATE.
fn pull(ga: std.mem.Allocator, session: []const u8) ![]const u8 {
    const req = try fx.encodeProto(ga, schema.PullRequest{ .session_id = session, .page_size = 1 });
    const answer = try fx.decodeProto(schema.PullResponse, ga, try grpc.handlePull(req, ga));
    return switch (answer.response.?.payload.?) {
        .page => |p| p.rows.items[0].values.items[0].kind.?.string_val.value,
        .@"error" => |e| e.code,
        else => error.UnexpectedPayload,
    };
}

fn execute(ga: std.mem.Allocator, session: []const u8, query: []const u8, user: ?forwarded.User) ![]const u8 {
    const bytes = if (user) |u| try u.sealed() else null;
    defer if (bytes) |b| a.free(b);
    const req = try fx.encodeProto(ga, schema.ExecuteRequest{ .session_id = session, .query = query, .params = .empty, .principal_envelope_bytes = bytes });
    const answer = try fx.decodeProto(schema.ExecutionResponse, ga, try grpc.handleExecute(req, ga, null));
    return switch (answer.payload.?) {
        .@"error" => |e| e.code,
        else => "ok",
    };
}

test "a gRPC client that pulls after a forwarded request gets that user's page, and its own after its own" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    const fle = geode.fle_integration;
    const grants = geode.security.fle_role_grants;
    const users = geode.user_management;
    const catalog = geode.security.policy_catalog;

    _ = setenv("GEODE_MASTER_KEY", fixture.master_key, 1);
    defer _ = unsetenv("GEODE_MASTER_KEY");
    fle.resetGlobalKeyStateForTesting();
    defer fle.resetGlobalKeyStateForTesting();
    fle.catalog_mod.resetGlobalCatalog(a);
    defer {
        fle.clearCurrentThreadState();
        fle.catalog_mod.resetGlobalCatalog(a);
        fle.setHasEncryptedFields(false);
    }
    grants.resetForTesting();
    defer grants.resetForTesting();
    try users.initUserStore(std.heap.c_allocator);
    for ([_]struct { []const u8, users.Role }{ .{ "fwdadmin", .Admin }, .{ "fwdalice", .ReadOnly }, .{ "fwdbob", .ReadOnly } }) |u| {
        try users.createUser(std.heap.c_allocator, u[0], password, "", u[1], false);
    }
    defer for ([_][]const u8{ "fwdadmin", "fwdalice", "fwdbob" }) |u| users.deleteUser(u) catch |err| std.debug.print("{s} stays: {t}\n", .{ u, err });
    users.setAuthEnabled(true);
    geode.security.gps.setInsecureAllowAll(false);
    // The policy lets everyone decrypt: who does is a matter of the FLE role.
    var policies = catalog.PolicyCatalog.init(a);
    defer policies.deinit();
    catalog.setGlobalCatalog(&policies);
    defer catalog.clearGlobalCatalog();
    try policies.addPolicyStrict(.{ .name = "fwd-decrypt", .scope_graph = "*", .actions = &.{.decrypt_field}, .effect = .allow, .expression_source = "true", .enabled = true });

    const admin = try f.sessions.createSession("fwdadmin", "", .Admin, null, null, false, 0);
    for ([_][]const u8{
        "CALL geode.fle.configureField('Sealed', 'ssn', {visibility: ['pii']})",
        "CALL geode.fle.grantRole('fwdalice', 'pii')",
        "CREATE (:Sealed {ssn: '" ++ secret ++ "'})",
        "CREATE (:Sealed {ssn: '" ++ secret ++ "'})",
    }) |q| try fx.expectRuns(ga, admin, q);

    const peer = try f.sessions.createSession("geode-cluster", "", .ReadWrite, null, null, false, 0);
    try f.sessions.setSessionFleRole(peer, "pii");
    const query = "MATCH (n:Sealed) RETURN n.ssn AS v";
    // Only Alice holds the role. Both pages of each result are pulled.
    for (0..2) |_| for ([_]struct { ?forwarded.User, []const u8 }{
        .{ .{ .name = "fwdalice" }, secret },
        .{ null, redacted },
        .{ .{ .name = "fwdbob" }, redacted },
        .{ .{ .name = "fwdalice" }, secret },
        .{ .{ .name = "fwdbob" }, redacted },
    }) |case| {
        try testing.expectEqualStrings("ok", try execute(ga, peer, query, case[0]));
        for (0..2) |_| try testing.expectEqualStrings(case[1], try pull(ga, peer));
    };

    // Within the peer's own transaction Alice's page waits; after it, it is hers.
    try testing.expectEqualStrings("ok", try execute(ga, peer, query, .{ .name = "fwdalice" }));
    try testing.expectEqualStrings(secret, try pull(ga, peer));
    try fx.begin(ga, peer);
    try testing.expectEqualStrings("25000", try pull(ga, peer));
    try testing.expect(try fx.rollback(ga, peer));
    try testing.expectEqualStrings(secret, try pull(ga, peer));

    // A refused statement leaves the page it found.
    try testing.expectEqualStrings("ok", try execute(ga, peer, "START TRANSACTION", .{ .name = "fwdalice" }));
    try testing.expectEqualStrings("ok", try execute(ga, peer, query, .{ .name = "fwdalice" }));
    try testing.expectEqualStrings("25000", try execute(ga, peer, query, .{ .name = "fwdbob" }));
    try testing.expectEqualStrings("25000", try execute(ga, peer, query, null));
    try testing.expect(!try fx.commit(ga, peer));
    for (0..2) |_| try testing.expectEqualStrings(secret, try pull(ga, peer));
    try testing.expectEqualStrings("ok", try execute(ga, peer, "ROLLBACK", .{ .name = "fwdalice" }));
}
