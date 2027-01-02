// Audit 2026-12-22 (PROTO-LEAK): what a client message's decoding leaves.
//
// The protobuf library frees the earlier value of a string field that comes
// twice only when the field has a default other than null: HELLO's tenant_id,
// graph and role have none, and each copy but the last stayed for the life of
// the server. HELLO is read before anybody is logged in. A message that ends in
// the middle left what was decoded before.
//
// CANARY: REQ=REQ-AUDIT-PROTO-LEAK; FEATURE="WireProtocol"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_message_leak.zig; OWNER=transport; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode_test_bin = @import("geode_test_bin");
const geode = @import("geode");
const grpc = @import("grpc_impl").impl;
const protobuf = @import("protobuf");
const schema = @import("schema");
const util = @import("proto_test_util.zig");
const harness = @import("node_scan_stream_harness.zig");
const wire = geode.grpc_query_transport;

const A = std.heap.smp_allocator;
// 56 KiB of copies, under the largest message before a login (64 KiB).
const copy_bytes = 4000;
const copies = 15;
/// What each message leaves when every copy but the last does.
const lost_bytes = (copies - 1) * copy_bytes;
const window = 500;

fn residentKib(pid: std.posix.pid_t) !u64 {
    var path: [64]u8 = undefined;
    var buf: [8192]u8 = undefined;
    const io = std.Io.Threaded.global_single_threaded.io();
    const text = try std.Io.Dir.cwd().readFile(io, try std.fmt.bufPrint(&path, "/proc/{d}/status", .{pid}), &buf);
    const at = std.mem.indexOf(u8, text, "VmRSS:") orelse return error.NoVmRss;
    var words = std.mem.tokenizeAny(u8, text[at + "VmRSS:".len ..], " \t\n");
    return std.fmt.parseInt(u64, words.next().?, 10);
}

/// A HelloRequest with its tenant_id (field 3) `copies` times over; `cut_off`:
/// with one more field that ends in the middle.
fn helloBytes(a: std.mem.Allocator, cut_off: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const tenant = try a.alloc(u8, copy_bytes);
    @memset(tenant, 't');
    for (0..copies) |_| {
        try out.writer.writeByte(3 << 3 | 2);
        try out.writer.writeUleb128(@as(u32, copy_bytes));
        try out.writer.writeAll(tenant);
    }
    if (cut_off) try out.writer.writeAll("\x22\x40ab");
    return out.written();
}

/// `hello` in a ClientPacket (tag as the encoder writes it) and its frame.
fn framed(a: std.mem.Allocator, hello: []const u8) ![]u8 {
    var sample: std.Io.Writer.Allocating = .init(a);
    try protobuf.encode(&sample.writer, a, schema.ClientPacket{ .quic = .{ .hello = .{ .username = "x" } } });
    var packet: std.Io.Writer.Allocating = .init(a);
    try packet.writer.writeAll(&.{ 0, 0, 0, 0 });
    try packet.writer.writeByte(sample.written()[0]);
    try packet.writer.writeUleb128(@as(u32, @intCast(hello.len)));
    try packet.writer.writeAll(hello);
    std.mem.writeInt(u32, packet.written()[0..4], @intCast(packet.written().len - 4), .big);
    return packet.written();
}

const Case = enum { quic_repeated, grpc_repeated, grpc_cut_off };

/// `n` HELLOs on one connection, none of which logs in.
fn send(addr: []const u8, case: Case, message: []const u8, n: usize) !void {
    if (case == .quic_repeated) {
        var c = try util.QuicProtoClient.connect(A, addr);
        defer c.deinit();
        for (0..n) |_| {
            try c.stream.writeAll(message);
            var reply = try c.readPacketWait(A, .{ .while_server_alive_ms = 60_000 });
            defer reply.deinit(A);
            try testing.expect(!reply.quic.?.hello.success);
        }
        return;
    }
    var c = try util.GrpcProtoClient.connect(A, addr);
    defer c.deinit();
    for (0..n) |_| {
        const id = try c.stream_ids.take();
        try wire.sendRequest(A, c.stream, wire.handshake_method_path, message, id);
        const bytes = try wire.readResponseOn(A, c.stream, id, .{}) orelse return error.NoReply;
        defer A.free(bytes);
        wire.drainUnaryStream(A, c.stream, .{});
        var reader: std.Io.Reader = .fixed(bytes);
        var reply = try protobuf.decode(schema.HelloResponse, &reader, A);
        defer reply.deinit(A);
        try testing.expect(!reply.success);
    }
}

test "PROTO-LEAK: HELLOs nobody logs in with leave no memory behind, over QUIC and gRPC" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(A);
    defer arena.deinit();
    const aa = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const quic_addr = try util.formatAddr(aa, try util.getRandomPort());
    const grpc_addr = try util.formatAddr(aa, try util.getRandomTcpPort());
    // Time for a window of HELLOs on one connection.
    const env = try std.mem.concat(aa, []const u8, &.{ util.TestEnv.grpcPlaintext(), &.{"GEODE_QUIC_HELLO_READ_TIMEOUT_MS=600000"} });
    var server = try util.spawnServer(A, &.{ geode_test_bin.geode_exe, "serve", "--listen", quic_addr, "--listen-grpc", grpc_addr, "--data-dir", try harness.tmpDirRealpathAlloc(aa, &tmp.sub_path) }, env);
    defer server.deinit();
    try util.waitForServerReady(A, quic_addr, 180_000);

    var failed = false;
    for (std.enums.values(Case)) |case| {
        if (case != .quic_repeated and !util.grpc_plaintext_served) continue;
        const hello = try helloBytes(aa, case == .grpc_cut_off);
        const message = if (case == .quic_repeated) try framed(aa, hello) else hello;
        const addr = if (case == .quic_repeated) quic_addr else grpc_addr;
        // What each message leaves: a cut-off one all its copies.
        const lost_kib = window * @as(u64, lost_bytes) / 1024;
        var at: [4]u64 = undefined;
        for (&at) |*kib| {
            try send(addr, case, message, window);
            kib.* = try residentKib(server.child.id.?);
        }
        std.debug.print("{t}: {any} KiB after each {d} messages; the copies of {d} messages are {d} KiB\n", .{ case, at, window, window, lost_kib });
        // The first window warms the server up. Over the last two it levels off.
        if (at[3] > at[1] + 2 * lost_kib / 4) failed = true;
    }
    try testing.expect(!failed);
}

test "PROTO-LEAK: a gRPC request and a Raft frame that end in the middle leave no memory behind" {
    // session_id (field 2) whole, then a second one that is cut off.
    const begin = "\x12\x04abcd\x12\x40ab";
    const reply = try grpc.handleBegin(begin, testing.allocator);
    testing.allocator.free(reply);

    // auth_token whole, then a field cut off.
    const raft = geode.distributed.raft_consensus;
    var frame: std.Io.Writer.Allocating = .init(testing.allocator);
    defer frame.deinit();
    try protobuf.encode(&frame.writer, testing.allocator, @import("raft_schema").RaftEnvelope{ .auth_token = "a token" });
    try frame.writer.writeAll("\x7a\x40ab");
    try testing.expectError(error.EndOfStream, raft.decodeRaftFrame(testing.allocator, frame.written()));
}
