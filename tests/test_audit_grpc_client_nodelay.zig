//! Audit 2026-12-22: a small request of Geode's own gRPC client took 40 to
//! 48 ms. It writes a frame's header and payload one by one, and its socket
//! had Nagle's algorithm on: the kernel held the second write back until the
//! server's delayed ACK for the first: 100 requests took over 4 s, not 0.2 s.
//!
//! CANARY: REQ=REQ-AUDIT-GRPC-CLIENT-NODELAY; FEATURE="GrpcTransport"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_grpc_client_nodelay.zig; OWNER=transport; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");

test "the gRPC client's socket sends each write at once" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    // SONNY-6782: plaintext gRPC is served in Debug only.
    if (!util.grpc_plaintext_served) return error.SkipZigTest;
    const a = testing.allocator;
    var root = try scratch.ScratchDir.create("grpc-nodelay");
    defer root.remove();
    const data = try std.fs.path.join(a, &.{ root.path(), "data" });
    defer a.free(data);
    const quic_addr = try util.formatAddr(a, try util.getRandomPort());
    defer a.free(quic_addr);
    const grpc_addr = try util.formatAddr(a, try util.getRandomTcpPort());
    defer a.free(grpc_addr);
    var server = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", quic_addr, "--listen-grpc", grpc_addr, "--data-dir", data }, util.TestEnv.grpcPlaintext());
    defer server.deinit();
    try util.waitForServerReady(a, quic_addr, 30_000);

    // `connect` is `grpc_query_transport.connectPlaintext`, the CLI's too.
    var c = try util.GrpcProtoClient.connect(a, grpc_addr);
    defer c.deinit();
    var on: c_int = 0;
    var len: std.posix.socklen_t = @sizeOf(c_int);
    try testing.expectEqual(@as(c_int, 0), std.c.getsockopt(c.stream.socket.handle, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, @ptrCast(&on), &len));
    try testing.expect(on != 0);

    var h = try c.hello(a, util.defaultUsername(), util.defaultPassword());
    defer h.deinit(a);
    try testing.expect(h.success);
    const io = std.Io.Threaded.global_single_threaded.io();
    const t0 = std.Io.Clock.awake.now(io);
    for (0..100) |_| {
        var r = try c.executeAndCollect(a, "RETURN 1 AS x", util.emptyParams(), 10);
        defer r.deinit(a);
        try testing.expectEqual(@as(usize, 1), r.rows.len);
    }
    const took_ms = t0.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    std.debug.print("100 requests took {d} ms\n", .{took_ms});
    try testing.expect(took_ms < 2_000);
}
