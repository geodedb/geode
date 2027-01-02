// Review of 2026-12-23: a request a cluster peer forwards for a user ran with
// two identities. The gates before the statement, the match loop, the
// algorithms and full-text search took the forwarded user; the label filters
// on the finished result, field encryption, the tenant scope and the role
// checks of procedures took the peer.
//
// A real `geode serve`, first alone to store the users, a label denied to one
// of them and one denied to the peer, an encrypted field and two tenants, then as one node of a cluster,
// over QUIC (results fetched by PULL, two rows a page) and gRPC. A peer reads
// by MATCH, by procedures and by an algorithm, for one user, for another and
// for itself in turn on one connection, and each gets its own answer.
//
// CANARY: REQ=REQ-AUDIT-FORWARDED-IDENTITY; FEATURE="EnvelopeTrustGate"; ASPECT=EffectiveIdentity; STATUS=TESTED; TEST=tests/test_audit_forwarded_reads.zig; OWNER=security; UPDATED=2026-12-23
const std = @import("std");
const builtin = @import("builtin");
const geode = @import("geode");
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const forwarded = @import("forwarded_fixture.zig");
const scratch = @import("test_scratch.zig");
const fixture = @import("audit_fle_server_fixture.zig");

const testing = std.testing;
const a = testing.allocator;
const envelope = geode.distributed.principal_envelope;

const token = "forwarded-identity-token-0123456789abcdef";
const secret = "forwarded 123-45-6789";
const secrets = 5; // three pages
const barred = 2;
const others = 1 + secrets + 2; // :Open, :Sealed, :Owned

/// Whom the peer asks for; `peer`: itself, no envelope.
const Who = enum { peer, denied, holder, acme };

const Case = struct {
    query: []const u8,
    /// Rows by `Who`.
    rows: [4]usize,
    /// The first column of every row, by `Who`.
    text: ?[4][]const u8 = null,
    /// What it is refused with, by `Who`.
    code: [4]?[]const u8 = @splat(null),
};

const cases = [_]Case{
    .{ .query = "MATCH (n:Hidden) RETURN n", .rows = .{ secrets, 0, secrets, 0 } },
    .{ .query = "MATCH (n:Hidden) RETURN n.k AS k ORDER BY k", .rows = .{ secrets, 0, secrets, 0 } },
    .{ .query = "MATCH (o:Open)-[:TO]->(n:Hidden) RETURN n", .rows = .{ secrets, 0, secrets, 0 } },
    .{ .query = "MATCH (n:Hidden) RETURN count(n) AS c", .rows = .{ 1, 1, 1, 1 } },
    .{ .query = "CALL geode.fts.search('hidden_text', 'needle')", .rows = .{ secrets, 0, secrets, 0 } },
    .{ .query = "CALL algo.degree.stream()", .rows = .{ others + secrets, others + barred, others + secrets + barred, 1 } },
    .{ .query = "MATCH (n:Barred) RETURN n", .rows = .{ 0, barred, barred, 0 } },
    .{
        .query = "MATCH (n:Sealed) RETURN n.ssn AS ssn",
        .rows = .{ secrets, secrets, secrets, 0 },
        .text = .{ fixture.redacted, fixture.redacted, secret, "" },
    },
    // A right of the role: neither the peer nor the reader is an Admin.
    .{ .query = "SHOW GRANTS FOR fwddenied", .rows = .{ 0, 0, 0, 0 }, .code = .{ "42501", null, null, null } },
    .{ .query = "MATCH (n:Owned) RETURN n.k AS k", .rows = .{ 2, 2, 2, 1 } },
};

fn envelopeOf(user: []const u8, role: []const u8, tenant: ?[]const u8) ![]u8 {
    return envelope.serialize(a, .{
        .user_id = null,
        .username = user,
        .roles = &.{role},
        .custom_roles = &.{},
        .tenant_id = tenant,
        .active_graph = null,
        .auth_version = 0,
        .policy_version = 0,
        .source = .distributed_coordinator,
    });
}

const Peer = union(enum) {
    quic: util.QuicProtoClient,
    grpc: util.GrpcProtoClient,

    fn deinit(self: *Peer) void {
        switch (self.*) {
            inline else => |*c| c.deinit(),
        }
    }

    fn ask(self: *Peer, query: []const u8, bytes: ?[]const u8) !util.ExecResult {
        switch (self.*) {
            inline else => |*c| {
                c.principal_envelope_bytes = bytes;
                return c.executeAndCollect(a, query, util.emptyParams(), 2);
            },
        }
    }
};

/// How `r` differs from what `who` should get; false: not at all.
fn differs(lane: []const u8, who: Who, case: *const Case, r: *const util.ExecResult) bool {
    const w = @intFromEnum(who);
    if (case.code[w]) |code| {
        if (r.error_code) |c| if (std.mem.eql(u8, c, code)) return false;
        std.debug.print("{s}, as {t}, {s}: {?s}, not {s}\n", .{ lane, who, case.query, r.error_code, code });
        return true;
    }
    if (r.error_code) |c| {
        std.debug.print("{s}, as {t}, {s}: {s} {?s}\n", .{ lane, who, case.query, c, r.error_message });
        return true;
    }
    if (r.rows.len != case.rows[w]) {
        std.debug.print("{s}, as {t}, {s}: {d} rows, not {d}\n", .{ lane, who, case.query, r.rows.len, case.rows[w] });
        return true;
    }
    const text = case.text orelse return false;
    for (r.rows, 0..) |row, i| {
        if (row[0] == .string and std.mem.eql(u8, row[0].string, text[w])) continue;
        std.debug.print("{s}, as {t}, {s}: row {d} is {any}\n", .{ lane, who, case.query, i, row[0] });
        return true;
    }
    return false;
}

fn seed(data: []const u8) !void {
    var server = try fixture.Server.startWith(data, &.{});
    {
        errdefer server.stop();
        var admin = try server.as(util.defaultUsername(), util.defaultPassword());
        defer admin.deinit();
        for ([_][]const u8{
            "CREATE USER fwddenied SET PASSWORD 'A Passphrase For Fwd 1' ROLE readonly",
            "CREATE USER fwdholder SET PASSWORD 'A Passphrase For Fwd 2' ROLE admin",
            "CALL geode.fle.configureField('Sealed', 'ssn', {visibility: ['pii']})",
            "CALL geode.fle.grantRole('fwdholder', 'pii')",
            "CREATE INDEX hidden_text FOR (n:Hidden) ON (n.text) USING fulltext",
            "CREATE (:Open {k: 0})",
            "CREATE (:Barred {k: 1})",
            "CREATE (:Barred {k: 2})",
        }) |q| try fixture.quicOk(&admin, q);
        for (0..secrets) |i| {
            var buf: [200]u8 = undefined;
            try fixture.quicOk(&admin, try std.fmt.bufPrint(&buf, "MATCH (o:Open {{k: 0}}) CREATE (o)-[:TO]->(:Hidden {{k: {d}, text: 'needle'}})", .{i}));
            try fixture.quicOk(&admin, try std.fmt.bufPrint(&buf, "CREATE (:Sealed {{k: {d}, ssn: '{s}'}})", .{ i, secret }));
        }
        for ([_][]const u8{ "acme", "other" }) |tenant| {
            var c = try util.QuicProtoClient.connect(a, server.addr);
            defer c.deinit();
            var h = try c.helloWith(a, util.defaultUsername(), util.defaultPassword(), null, tenant);
            defer h.deinit(a);
            try testing.expect(h.success);
            try fixture.quicOk(&c, "CREATE (:Owned {k: 1})");
        }
        try fixture.quicOk(&admin, "CALL geode.rls.add_deny_policy('default', 'Hidden', 'fwddenied')");
        try fixture.quicOk(&admin, "CALL geode.rls.add_deny_policy('default', 'Barred', 'geode-cluster')");
    }
    try server.stopClean();
}

test "a forwarded user reads as itself, and only for its own request" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir = try scratch.ScratchDir.create("audit-forwarded-reads");
    defer dir.remove();
    const data = try std.fs.path.join(a, &.{ dir.path(), "data" });
    defer a.free(data);
    try seed(data);

    const addr = try util.formatAddr(a, try util.getRandomPort());
    defer a.free(addr);
    const grpc_addr = try util.formatAddr(a, try util.getRandomTcpPort());
    defer a.free(grpc_addr);
    var port_buf: [40]u8 = undefined;
    var handle = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--listen-grpc", grpc_addr, "--data-dir", data }, &.{
        "GEODE_MASTER_KEY=" ++ fixture.master_key,
        "GEODE_CLUSTER_TOKEN=" ++ token,
        "GEODE_NODE_ID=1",
        "GEODE_CLUSTER_LISTEN_ADDRESS=127.0.0.1",
        try std.fmt.bufPrint(&port_buf, "GEODE_CLUSTER_PORT={d}", .{try util.getRandomTcpPort()}),
        "GEODE_GRPC_ALLOW_PLAINTEXT_FALLBACK=1",
        "GEODE_INLINE_RESULTS=0",
        "GEODE_INLINE_RESULTS_MAX_ROWS=2",
    });
    defer handle.deinit();
    try forwarded.waitReady(&handle, addr);

    const denied = try envelopeOf("fwddenied", "ReadOnly", null);
    defer a.free(denied);
    const holder = try envelopeOf("fwdholder", "Admin", null);
    defer a.free(holder);
    const acme = try envelopeOf("fwdholder", "Admin", "acme");
    defer a.free(acme);

    var wrong: usize = 0;
    const lanes: []const []const u8 = if (util.grpc_plaintext_served) &.{ "quic", "grpc" } else &.{"quic"};
    for (lanes) |lane| {
        var peer: Peer = if (std.mem.eql(u8, lane, "grpc"))
            .{ .grpc = try util.GrpcProtoClient.connect(a, grpc_addr) }
        else
            .{ .quic = try util.QuicProtoClient.connect(a, addr) };
        defer peer.deinit();
        // The peer names the FLE role; only a user who holds it reads by it.
        var hello = switch (peer) {
            .quic => |*c| try c.helloAs(a, "geode-cluster", token, "pii"),
            .grpc => |*c| blk: {
                c.fle_role = "pii";
                break :blk try c.helloWithTenant(a, "geode-cluster", token, null);
            },
        };
        defer hello.deinit(a);
        try testing.expect(hello.success);

        for (&cases) |*case| {
            for ([_]Who{ .peer, .denied, .peer, .holder, .denied, .acme, .peer }) |who| {
                var r = try peer.ask(case.query, switch (who) {
                    .peer => null,
                    .denied => denied,
                    .holder => holder,
                    .acme => acme,
                });
                defer r.deinit(a);
                if (differs(lane, who, case, &r)) wrong += 1;
            }
        }
        // A request that fails, or is refused before it runs, leaves nothing
        // of its user either.
        for ([_][]const u8{ "MATCH (n:Hidden RETURN n", "CREATE (:Hidden {k: 9})", "ALTER USER fwddenied SET PASSWORD 'Another Passphrase For Fwd 3'" }) |q| {
            var refused = try peer.ask(q, denied);
            defer refused.deinit(a);
            try testing.expect(refused.error_code != null);
            var own = try peer.ask(cases[0].query, null);
            defer own.deinit(a);
            if (differs(lane, .peer, &cases[0], &own)) wrong += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}
