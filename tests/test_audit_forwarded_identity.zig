// Review of 2026-12-23: a cluster peer names the user it asks for in ExecuteRequest
// field 4. When that envelope was cut short or damaged the server ran the
// request with the peer's own rights, so the write of a ReadOnly user was
// accepted; the gRPC handler never read the field at all.
//
// A real `geode serve`, one node of a cluster, over QUIC and gRPC: a read, a
// write and two statements that never reach the query parser's executor, each
// with an envelope cut at every length, damaged, or without a name. All are
// refused with 28000 and audited; whole envelopes decide by their user, and a
// request without the field is the peer's own.
//
// CANARY: REQ=REQ-AUDIT-FORWARDED-IDENTITY; FEATURE="EnvelopeTrustGate"; ASPECT=DamagedEnvelopeRefused; STATUS=TESTED; TEST=tests/test_audit_forwarded_identity.zig; OWNER=security; UPDATED=2026-12-23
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
const grpc_transport = geode.grpc_query_transport;

const token = "forwarded-identity-token-0123456789abcdef";
const read = "MATCH (n:Fwd) RETURN n.k AS k";
const write = "CREATE (:Fwd {k: 2})";
const statements = [_][]const u8{
    read,
    write,
    "CREATE USER fwdnew SET PASSWORD 'A Passphrase For Fwd 1' ROLE admin",
    "ALTER USER fwdreader SET PASSWORD 'Another Passphrase For Fwd 2'",
};

fn envelopeOf(user: ?[]const u8, roles: []const []const u8) ![]u8 {
    return envelope.serialize(a, .{
        .user_id = null,
        .username = user,
        .roles = roles,
        .custom_roles = &.{},
        .tenant_id = null,
        .active_graph = null,
        .auth_version = 0,
        .policy_version = 0,
        .source = .distributed_coordinator,
    });
}

/// The code `query` is answered with, "ok" when it ran.
const Peer = union(enum) {
    quic: util.QuicProtoClient,
    grpc: util.GrpcProtoClient,

    fn deinit(self: *Peer) void {
        switch (self.*) {
            inline else => |*c| c.deinit(),
        }
    }

    fn ask(self: *Peer, query: []const u8, bytes: ?[]const u8, buf: []u8) ![]const u8 {
        switch (self.*) {
            .quic => |*c| {
                c.principal_envelope_bytes = bytes;
                defer c.principal_envelope_bytes = null;
                var r = try c.executeAndCollect(a, query, util.emptyParams(), 100);
                defer r.deinit(a);
                return std.fmt.bufPrint(buf, "{s}", .{r.error_code orelse "ok"});
            },
            .grpc => |*c| {
                var adapter: grpc_transport.StreamingQueryAdapter = .{ .stream = c.stream, .stream_ids = &c.stream_ids };
                var transport = adapter.asTransport();
                var r = try geode.query_runner.collectQueryWithTransport(a, &transport, .{
                    .session_id = c.session_id,
                    .query_text = query,
                    .format = "json",
                    .timeout_secs = 60,
                    .page_size = 100,
                    .params = util.emptyParams(),
                    .principal_envelope_bytes = bytes,
                });
                defer r.deinit();
                return std.fmt.bufPrint(buf, "{s}", .{if (r.has_error) r.error_status else "ok"});
            },
        }
    }
};

test "a damaged forwarded identity is refused, over QUIC and gRPC" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir = try scratch.ScratchDir.create("audit-forwarded");
    defer dir.remove();
    const data = try std.fs.path.join(a, &.{ dir.path(), "data" });
    defer a.free(data);
    const addr = try util.formatAddr(a, try util.getRandomPort());
    defer a.free(addr);
    const grpc_addr = try util.formatAddr(a, try util.getRandomTcpPort());
    defer a.free(grpc_addr);
    var port_buf: [40]u8 = undefined;
    var handle = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--listen-grpc", grpc_addr, "--data-dir", data }, &.{
        "GEODE_CLUSTER_TOKEN=" ++ token,
        "GEODE_NODE_ID=1",
        "GEODE_CLUSTER_LISTEN_ADDRESS=127.0.0.1",
        try std.fmt.bufPrint(&port_buf, "GEODE_CLUSTER_PORT={d}", .{try util.getRandomTcpPort()}),
        "GEODE_AUDIT_ENABLED=1",
        "GEODE_GRPC_ALLOW_PLAINTEXT_FALLBACK=1",
    });
    defer handle.deinit();
    try forwarded.waitReady(&handle, addr);

    var admin = try util.QuicProtoClient.connect(a, addr);
    defer admin.deinit();
    var h = try admin.hello(a, util.defaultUsername(), util.defaultPassword());
    defer h.deinit(a);
    try testing.expect(h.success);
    try fixture.firstClusterWrite(&admin, "MERGE (:Fwd {k: 1})");

    const reader = try envelopeOf("fwdreader", &.{"ReadOnly"});
    defer a.free(reader);
    const nameless = try envelopeOf(null, &.{"ReadOnly"});
    defer a.free(nameless);
    const empty_name = try envelopeOf("", &.{"ReadOnly"});
    defer a.free(empty_name);
    const trailing = try std.mem.concat(a, u8, &.{ reader, "x" });
    defer a.free(trailing);
    const flagged = try a.dupe(u8, reader);
    defer a.free(flagged);
    flagged[5] |= 0x80; // after the magic and the version
    const at_limit = "n" ** 255;
    const longest = try envelopeOf(at_limit, &.{"ReadOnly"});
    defer a.free(longest);
    var too_long: [4][]u8 = undefined;
    for (&too_long, 0..) |*bytes, i| {
        const long = at_limit ++ "n";
        bytes.* = envelope.serialize(a, .{
            .user_id = null,
            .username = if (i == 0) long else "fwdreader",
            .roles = if (i == 1) &.{long} else &.{"ReadOnly"},
            .custom_roles = &.{},
            .tenant_id = if (i == 2) long else null,
            .active_graph = if (i == 3) long else null,
            .auth_version = 0,
            .policy_version = 0,
            .source = .distributed_worker,
        }) catch |err| {
            for (too_long[0..i]) |b| a.free(b);
            return err;
        };
    }
    defer for (too_long) |bytes| a.free(bytes);
    const administrator = try envelopeOf(util.defaultUsername(), &.{"Admin"});
    defer a.free(administrator);

    var wrong: usize = 0;
    var written: usize = 1;
    const lanes: []const []const u8 = if (util.grpc_plaintext_served) &.{ "quic", "grpc" } else &.{"quic"};
    for (lanes) |lane| {
        const over_grpc = std.mem.eql(u8, lane, "grpc");
        var peer: Peer = if (over_grpc)
            .{ .grpc = try util.GrpcProtoClient.connect(a, grpc_addr) }
        else
            .{ .quic = try util.QuicProtoClient.connect(a, addr) };
        defer peer.deinit();
        switch (peer) {
            inline else => |*c| {
                var hello = try c.hello(a, "geode-cluster", token);
                defer hello.deinit(a);
                try testing.expect(hello.success);
            },
        }
        var buf: [64]u8 = undefined;
        for (statements, 0..) |query, q| {
            var refused: usize = 0;
            var tried: usize = 0;
            for (0..reader.len) |len| {
                // The write at every length, the others at a few.
                if (q != 1 and len % 16 != 0) continue;
                tried += 1;
                const got = try peer.ask(query, reader[0..len], &buf);
                if (std.mem.eql(u8, got, "28000")) refused += 1 else if (len % 16 == 0) std.debug.print("{s}, {d} of {d} bytes, {s}: {s}\n", .{ lane, len, reader.len, query, got });
            }
            wrong += tried - refused;
            for ([_][]const u8{ "\xff\xfe not an envelope", trailing, flagged, nameless, empty_name, too_long[0], too_long[1], too_long[2], too_long[3] }, [_][]const u8{ "garbage", "a byte more", "an unknown flag", "no name", "an empty name", "a long user name", "a long role", "a long tenant", "a long graph" }) |bytes, what| {
                const got = try peer.ask(query, bytes, &buf);
                if (std.mem.eql(u8, got, "28000")) continue;
                std.debug.print("{s}, {s}, {s}: {s}\n", .{ lane, what, query, got });
                wrong += 1;
            }
        }
        try testing.expectEqualStrings("ok", try peer.ask(read, longest, &buf));
        // Whole ones: their user decides.
        try testing.expectEqualStrings("ok", try peer.ask(read, reader, &buf));
        const as_reader = try peer.ask(write, reader, &buf);
        if (!std.mem.eql(u8, as_reader, "42501")) {
            std.debug.print("{s}, a ReadOnly user's write: {s}\n", .{ lane, as_reader });
            wrong += 1;
        }
        try testing.expectEqualStrings("ok", try peer.ask(write, administrator, &buf));
        // Without the field, the peer's own.
        try testing.expectEqualStrings("ok", try peer.ask(write, null, &buf));
        written += 2;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
    // Nothing of a refused request was done.
    for (0..100) |_| {
        var r = try admin.executeAndCollect(a, read, util.emptyParams(), 1000);
        defer r.deinit(a);
        if (r.rows.len == written) break;
        try testing.expect(r.rows.len < written);
        std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(100), .awake) catch {};
    } else return error.WritesMissing;
    // Each kind of damage is in the audit log.
    const log_path = try std.fs.path.join(a, &.{ data, "audit.jsonl" });
    defer a.free(log_path);
    const log = try std.Io.Dir.cwd().readFileAlloc(std.Io.Threaded.global_single_threaded.io(), log_path, a, .limited(1 << 26));
    defer a.free(log);
    for ([_][]const u8{ "FORWARDED_IDENTITY", "TruncatedEnvelope", "InvalidMagic", "TrailingBytes", "UnknownFlags", "MissingIdentity", "NameTooLong" }) |what| {
        if (std.mem.indexOf(u8, log, what) != null) continue;
        std.debug.print("{s} is not in the audit log\n", .{what});
        return error.NotAudited;
    }
}
