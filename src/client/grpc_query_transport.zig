// gRPC HTTP/2 query transport — used by distributed coordination and gRPC fallback paths.
// The primary CLI transport is QUIC via zig_quic_bridge → geode-client-zig.
// Keep this file's QueryTransport interface in sync with quic_query_runner.zig.
const std = @import("std");
const builtin = @import("builtin");
const protobuf = @import("protobuf");
const schema = @import("schema");
const query_runner = @import("query_runner.zig");

pub const handshake_stream_id: u31 = 1;
/// The stream of the first Execute after a HELLO on `handshake_stream_id`.
/// Later RPCs on the same connection take later ids (`StreamIds`).
pub const execute_stream_id: u31 = 3;
pub const handshake_method_path = "/geode.GeodeService/Handshake";
pub const execute_method_path = "/geode.GeodeService/Execute";

const H2_DATA: u8 = 0x0;
const H2_HEADERS: u8 = 0x1;
const H2_RST_STREAM: u8 = 0x3;
const H2_SETTINGS: u8 = 0x4;
const H2_PING: u8 = 0x6;
const H2_GOAWAY: u8 = 0x7;
const H2_WINDOW_UPDATE: u8 = 0x8;

// HTTP/2 SETTINGS identifiers (RFC 7540 §6.5.2).
const H2_SETTINGS_INITIAL_WINDOW_SIZE: u16 = 0x04;
const H2_SETTINGS_MAX_FRAME_SIZE: u16 = 0x05;

/// RFC 7540 §6.5.2: the default AND minimum legal SETTINGS_MAX_FRAME_SIZE. A
/// peer may advertise a larger value but never a smaller one, so splitting an
/// outbound request into <= this many payload bytes per DATA frame is always
/// accepted even before the peer's SETTINGS are parsed.
const h2_default_max_frame_size: usize = 16384;

/// Window we advertise for our receive side so a large streamed response is not
/// throttled by the 65535-byte default. Paired with per-frame WINDOW_UPDATE
/// replenishment in `readResponse` for the connection-level (stream 0) window.
const h2_client_initial_window: u32 = 16 * 1024 * 1024;

/// RFC 9113 §6.9.2: every flow-control window starts at 65,535 octets.
const h2_default_window: u32 = 65_535;

// CANARY: REQ=REQ-SONNY-6607-GRPC-FRAME-SIZE; FEATURE="GrpcTransport"; ASPECT=PerConnectionMaxFrameSize; STATUS=TESTED; TEST=tests/test_sonny6607_grpc_frame_size.zig; OWNER=transport; UPDATED=2026-11-15
/// Peer's SETTINGS_MAX_FRAME_SIZE per connection (keyed by its socket),
/// learned in `drainInitialSettings` / `readResponse` and read by
/// `sendRequest` to cap outbound DATA-frame fragmentation. SONNY-6607 (5): it
/// was a thread-local, so two connections used from one thread shared it,
/// and a request on one went out in frames sized by the other's peer (a
/// FRAME_SIZE_ERROR). A connection with no entry (none learned, or the
/// entry could not be stored) uses the default every peer accepts.
var peer_frame_sizes: std.AutoHashMapUnmanaged(std.posix.socket_t, usize) = .empty;
var peer_frame_sizes_mutex: std.Io.Mutex = .init;

fn frameSizesIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn peerMaxFrameSize(stream: std.Io.net.Stream) usize {
    peer_frame_sizes_mutex.lockUncancelable(frameSizesIo());
    defer peer_frame_sizes_mutex.unlock(frameSizesIo());
    return peer_frame_sizes.get(stream.socket.handle) orelse h2_default_max_frame_size;
}

fn setPeerMaxFrameSize(stream: std.Io.net.Stream, size: ?usize) void {
    peer_frame_sizes_mutex.lockUncancelable(frameSizesIo());
    defer peer_frame_sizes_mutex.unlock(frameSizesIo());
    const v = size orelse {
        _ = peer_frame_sizes.remove(stream.socket.handle);
        return;
    };
    // Process-lifetime map (one small entry per open socket handle, reused
    // with the handle). Out of memory: the default, which is always safe.
    peer_frame_sizes.put(std.heap.smp_allocator, stream.socket.handle, v) catch {
        _ = peer_frame_sizes.remove(stream.socket.handle);
    };
}

// CANARY: REQ=REQ-SONNY-6567-GRPC-STREAM-IDS; FEATURE="GrpcTransport"; ASPECT=StreamIdAllocation; STATUS=TESTED; TEST=tests/test_sonny6567_grpc_stream_ids.zig; OWNER=transport; UPDATED=2026-11-14
/// SONNY-6567 (1): the client stream ids of ONE connection. RFC 9113 §5.1.1:
/// a client opens streams with odd ids that only increase, and never reuses
/// one. Every Execute rode stream 3, so the second Execute on a connection
/// reused a closed stream and the server refused it (the client saw
/// `IncompleteResponse`). Keep one `StreamIds` per connection and take an id
/// for every RPC. Ids run out after 2^30 RPCs: `take` then fails with
/// `StreamIdsExhausted` (it never wraps), and the caller opens a new
/// connection.
pub const StreamIds = struct {
    /// The next id to hand out; > maxInt(u31) once they are exhausted.
    next: u32 = handshake_stream_id,

    pub fn take(self: *StreamIds) error{StreamIdsExhausted}!u31 {
        if (self.next > std.math.maxInt(u31)) return error.StreamIdsExhausted;
        const id: u31 = @intCast(self.next);
        self.next += 2;
        return id;
    }
};

pub const ProgressHooks = struct {
    on_progress: ?*const fn () void = null,
};

pub const HelloOptions = struct {
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    graph: ?[]const u8 = null,
    /// The tenant the session asks to be bound to (SONNY-7102: the server
    /// binds it only as the user's tenant-binding grants allow).
    tenant_id: ?[]const u8 = null,
    /// The FLE role the session asks to act under (SONNY-6341: the server
    /// takes it only when the user holds it).
    role: ?[]const u8 = null,
};

const H2Frame = struct {
    frame_type: u8,
    flags: u8,
    stream_id: u31,
    payload: []u8,
};

fn notifyProgress(hooks: ProgressHooks) void {
    if (hooks.on_progress) |callback| callback();
}

fn writeAll(stream: std.Io.net.Stream, bytes: []const u8) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var write_buf: [8192]u8 = undefined;
    var sw = stream.writer(io, &write_buf);
    try sw.interface.writeAll(bytes);
    try sw.interface.flush();
}

pub fn setSocketTimeouts(stream: std.Io.net.Stream, timeout_secs: u32) void {
    if (builtin.os.tag == .windows) return;
    const tv = std.posix.timeval{
        .sec = @intCast(timeout_secs),
        .usec = 0,
    };
    const tv_bytes = std.mem.asBytes(&tv);
    std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, tv_bytes) catch {};
    std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, tv_bytes) catch {};
}

// CANARY: REQ=REQ-AUDIT-GRPC-CLIENT-NODELAY; FEATURE="GrpcTransport"; ASPECT=NoDelay; STATUS=TESTED; TEST=tests/test_audit_grpc_client_nodelay.zig; OWNER=transport; UPDATED=2026-12-24
/// Send every write at once. `writeFrame` writes a frame's header and its
/// payload apart; with Nagle's algorithm on, the second one waited for the
/// server's delayed ACK of the first, about 45 ms in every request. Best
/// effort: without the option the client is slow, not wrong.
fn setNoDelay(stream: std.Io.net.Stream) void {
    if (builtin.os.tag == .windows) return;
    const one = std.mem.toBytes(@as(c_int, 1));
    // error-policy: A — without the option the client is slow, not wrong
    std.posix.setsockopt(stream.socket.handle, std.posix.IPPROTO.TCP, std.posix.TCP.NODELAY, &one) catch {};
}

pub fn connectPlaintext(
    allocator: std.mem.Allocator,
    host: []const u8,
    port: u16,
    timeout_secs: u32,
    hooks: ProgressHooks,
) !std.Io.net.Stream {
    const io = std.Io.Threaded.global_single_threaded.io();
    var addr = std.Io.net.IpAddress.parse(host, port) catch
        std.Io.net.IpAddress.parseIp4(host, port) catch
        try std.Io.net.IpAddress.parseIp6(host, port);
    const stream = try std.Io.net.IpAddress.connect(&addr, io, .{ .mode = .stream });
    errdefer stream.close(io);

    setSocketTimeouts(stream, timeout_secs);
    setNoDelay(stream);
    // A new connection (on a socket handle an earlier one may have used)
    // starts at the default; refined when the peer's SETTINGS arrive.
    setPeerMaxFrameSize(stream, null);
    try writeAll(stream, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n");
    // Advertise a large receive window so a big streamed response is not stalled
    // by the 65535-byte default per-stream window (RFC 7540 §6.9.2). Connection-
    // level (stream 0) flow control is replenished incrementally in readResponse.
    var settings_payload: [6]u8 = undefined;
    writeSetting(&settings_payload, H2_SETTINGS_INITIAL_WINDOW_SIZE, h2_client_initial_window);
    try writeFrame(stream, H2_SETTINGS, 0, 0, &settings_payload);
    // SONNY-6567 (1): SETTINGS_INITIAL_WINDOW_SIZE raises the STREAM windows
    // only; the CONNECTION window stays at 65,535 until a WINDOW_UPDATE on
    // stream 0 (RFC 9113 §6.9.2). The server cannot read the WINDOW_UPDATEs
    // `readResponse` sends while it pushes a result (grpc-zig reads only
    // between RPCs, SONNY-1560), so a result over 64 KiB was refused after
    // its first pages. Raise it to the stream window up front.
    try sendWindowUpdate(stream, 0, h2_client_initial_window - h2_default_window);
    try drainInitialSettings(allocator, stream, hooks);
    return stream;
}

/// Encode one HTTP/2 SETTINGS entry (2-byte id + 4-byte value, big-endian).
fn writeSetting(dest: *[6]u8, id: u16, value: u32) void {
    dest[0] = @intCast((id >> 8) & 0xFF);
    dest[1] = @intCast(id & 0xFF);
    dest[2] = @intCast((value >> 24) & 0xFF);
    dest[3] = @intCast((value >> 16) & 0xFF);
    dest[4] = @intCast((value >> 8) & 0xFF);
    dest[5] = @intCast(value & 0xFF);
}

/// Parse a SETTINGS frame payload and apply the peer's SETTINGS_MAX_FRAME_SIZE
/// to this connection (`stream`), so `sendRequest` can split an oversized
/// request into frames the peer will accept. Malformed/partial payloads are
/// ignored (the default stays in effect).
fn applyPeerSettings(stream: std.Io.net.Stream, payload: []const u8) void {
    var i: usize = 0;
    while (i + 6 <= payload.len) : (i += 6) {
        const id = (@as(u16, payload[i]) << 8) | @as(u16, payload[i + 1]);
        const value = (@as(u32, payload[i + 2]) << 24) |
            (@as(u32, payload[i + 3]) << 16) |
            (@as(u32, payload[i + 4]) << 8) |
            @as(u32, payload[i + 5]);
        if (id == H2_SETTINGS_MAX_FRAME_SIZE) {
            // Clamp to the RFC-legal range [16384, 16777215]; never go below the
            // default (a smaller value would be a peer protocol violation, and a
            // smaller split gains nothing).
            const clamped = @max(@as(usize, value), h2_default_max_frame_size);
            setPeerMaxFrameSize(stream, @min(clamped, @as(usize, 16_777_215)));
        }
    }
}

pub fn drainInitialSettings(
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    hooks: ProgressHooks,
) !void {
    var got_settings_ack = false;
    var iterations: usize = 0;
    while (!got_settings_ack and iterations < 10) : (iterations += 1) {
        const frame = try readFrame(allocator, stream, hooks);
        defer allocator.free(frame.payload);

        if (frame.frame_type != H2_SETTINGS) continue;
        if ((frame.flags & 0x1) != 0) {
            got_settings_ack = true;
        } else {
            // The peer's own SETTINGS: learn its MAX_FRAME_SIZE, then ACK.
            applyPeerSettings(stream, frame.payload);
            try writeFrame(stream, H2_SETTINGS, 0x1, 0, &.{});
        }
    }
}

pub fn writeFrame(
    stream: std.Io.net.Stream,
    frame_type: u8,
    flags: u8,
    stream_id: u31,
    payload: []const u8,
) !void {
    // A single HTTP/2 frame length is a u24; a payload of 16 MiB or more cannot
    // be expressed. Callers that can produce large payloads (DATA) fragment
    // before calling here; guard so an out-of-range @intCast can never wrap.
    if (payload.len > std.math.maxInt(u24)) return error.FrameTooLarge;
    const length: u24 = @intCast(payload.len);
    var header: [9]u8 = undefined;
    header[0] = @intCast((length >> 16) & 0xFF);
    header[1] = @intCast((length >> 8) & 0xFF);
    header[2] = @intCast(length & 0xFF);
    header[3] = frame_type;
    header[4] = flags;
    header[5] = @intCast((@as(u32, stream_id) >> 24) & 0x7F);
    header[6] = @intCast((@as(u32, stream_id) >> 16) & 0xFF);
    header[7] = @intCast((@as(u32, stream_id) >> 8) & 0xFF);
    header[8] = @intCast(@as(u32, stream_id) & 0xFF);

    try writeAll(stream, &header);
    if (payload.len > 0) {
        try writeAll(stream, payload);
    }
}

// CANARY: REQ=REQ-ENG-3907-GRPC-TRANSPORT; FEATURE="GrpcTransport"; ASPECT=ClientFrameReadTimeout; STATUS=TESTED; TEST=test-transport-parity; OWNER=transport; UPDATED=2026-08-24
//
// ENG-3907: read EXACTLY `dest.len` bytes straight off the socket.
//
// `readFrame` used to build a fresh `std.Io.Reader` over an 8 KiB stack buffer
// on every call, which carried two defects:
//
//   * `setSocketTimeouts` puts SO_RCVTIMEO on this socket, so a read that
//     outlives `--timeout` returns EAGAIN — and Zig 0.16's
//     `Io.Threaded.netReadPosix` classifies EAGAIN on a blocking fd as a
//     programmer bug and PANICS ("programmer bug caused syscall error: AGAIN")
//     instead of surfacing an error. Reproduced by the QUIC-vs-gRPC
//     transport-parity smoke the moment it got past the TLS handshake.
//   * the buffered reader was free to read AHEAD of the requested bytes into a
//     stack buffer that died with the call, silently dropping the head of the
//     next HTTP/2 frame.
//
// Reading the fd directly fixes both: no read-ahead is possible, and the
// timeout becomes an ordinary `error.ReadTimeout` the caller can report.
fn readExact(stream: std.Io.net.Stream, dest: []u8, hooks: ProgressHooks) !void {
    var total: usize = 0;
    while (total < dest.len) {
        const n = std.posix.read(stream.socket.handle, dest[total..]) catch |err| switch (err) {
            error.WouldBlock => return error.ReadTimeout,
            else => |e| return e,
        };
        if (n == 0) return error.ConnectionClosed;
        notifyProgress(hooks);
        total += n;
    }
}

pub fn readFrame(
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    hooks: ProgressHooks,
) !H2Frame {
    var header: [9]u8 = undefined;
    try readExact(stream, &header, hooks);

    const length: u24 = (@as(u24, header[0]) << 16) | (@as(u24, header[1]) << 8) | @as(u24, header[2]);
    const payload = try allocator.alloc(u8, length);
    errdefer allocator.free(payload);
    try readExact(stream, payload, hooks);

    return .{
        .frame_type = header[3],
        .flags = header[4],
        .stream_id = @intCast(
            (@as(u32, header[5] & 0x7F) << 24) |
                (@as(u32, header[6]) << 16) |
                (@as(u32, header[7]) << 8) |
                @as(u32, header[8]),
        ),
        .payload = payload,
    };
}

pub fn sendRequest(
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    method_path: []const u8,
    message: []const u8,
    stream_id: u31,
) !void {
    var headers = try std.ArrayList(u8).initCapacity(allocator, 128);
    defer headers.deinit(allocator);

    try headers.append(allocator, 0x83); // :method POST
    try headers.append(allocator, 0x86); // :scheme http
    try headers.append(allocator, 0x04); // :path literal without indexing, name index 4
    try headers.append(allocator, @intCast(method_path.len));
    try headers.appendSlice(allocator, method_path);
    try headers.append(allocator, 0x40 | 31); // content-type with incremental indexing
    try headers.append(allocator, 16);
    try headers.appendSlice(allocator, "application/grpc");

    try writeFrame(stream, H2_HEADERS, 0x4, stream_id, headers.items);

    const message_len: u32 = @intCast(message.len);
    const grpc_frame = try allocator.alloc(u8, 5 + message.len);
    defer allocator.free(grpc_frame);
    grpc_frame[0] = 0;
    grpc_frame[1] = @intCast((message_len >> 24) & 0xFF);
    grpc_frame[2] = @intCast((message_len >> 16) & 0xFF);
    grpc_frame[3] = @intCast((message_len >> 8) & 0xFF);
    grpc_frame[4] = @intCast(message_len & 0xFF);
    @memcpy(grpc_frame[5..], message);

    // Split the length-prefixed gRPC message across as many DATA frames as the
    // peer's SETTINGS_MAX_FRAME_SIZE requires (HTTP/2 default 16384). Emitting it
    // as one oversized frame drew a spec-correct FRAME_SIZE_ERROR from the server
    // and looked like a bogus TLS reset to the caller. END_STREAM rides ONLY the
    // final frame; the gRPC message boundary is the whole reassembled byte run.
    const chunk_size = @max(peerMaxFrameSize(stream), @as(usize, 1));
    var offset: usize = 0;
    if (grpc_frame.len == 0) {
        // Degenerate: still send an empty END_STREAM DATA frame.
        try writeFrame(stream, H2_DATA, 0x1, stream_id, grpc_frame);
        return;
    }
    while (offset < grpc_frame.len) {
        const end = @min(offset + chunk_size, grpc_frame.len);
        const is_last = end == grpc_frame.len;
        const flags: u8 = if (is_last) 0x1 else 0x0;
        try writeFrame(stream, H2_DATA, flags, stream_id, grpc_frame[offset..end]);
        offset = end;
    }
}

/// Emit a WINDOW_UPDATE with `increment` credit on `stream_id` (0 = connection).
/// Best-effort: a write failure here just means the peer may throttle, not that
/// the response is lost, so callers ignore the error.
fn sendWindowUpdate(stream: std.Io.net.Stream, stream_id: u31, increment: u32) !void {
    if (increment == 0) return;
    var payload: [4]u8 = .{
        @intCast((increment >> 24) & 0x7F),
        @intCast((increment >> 16) & 0xFF),
        @intCast((increment >> 8) & 0xFF),
        @intCast(increment & 0xFF),
    };
    try writeFrame(stream, H2_WINDOW_UPDATE, 0, stream_id, &payload);
}

/// Read ONE complete gRPC message off the HTTP/2 stream, reassembling it from
/// however many DATA frames the peer fragmented it into (a reply larger than its
/// SETTINGS_MAX_FRAME_SIZE MUST span multiple frames). Returns the message
/// payload WITHOUT its 5-byte gRPC length prefix, or null at end of stream.
///
/// The peer sends each gRPC message as its own DATA-frame run (it never packs
/// two messages into one frame), so a run of DATA frames accumulates to exactly
/// one message with no trailing bytes to carry over between calls.
pub fn readResponse(
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    hooks: ProgressHooks,
) !?[]u8 {
    return readResponseOn(allocator, stream, null, hooks);
}

/// `readResponse` for the RPC on stream `stream_id`: a DATA, HEADERS or
/// RST_STREAM frame of any other stream (a late frame of an RPC already
/// answered) is skipped, never taken for this RPC's. Null `stream_id`
/// accepts every stream.
pub fn readResponseOn(
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    stream_id: ?u31,
    hooks: ProgressHooks,
) !?[]u8 {
    var msg_buf: std.ArrayList(u8) = .empty;
    defer msg_buf.deinit(allocator);

    while (true) {
        const frame = readFrame(allocator, stream, hooks) catch |err| {
            if (err == error.ConnectionClosed) return null;
            return err;
        };
        const frame_type = frame.frame_type;
        const flags = frame.flags;
        const payload = frame.payload;

        if (stream_id) |want| {
            const per_stream = frame_type == H2_DATA or frame_type == H2_HEADERS or frame_type == H2_RST_STREAM;
            if (per_stream and frame.stream_id != want) {
                // Connection-level credit is still owed for DATA bytes.
                if (frame_type == H2_DATA and payload.len > 0) sendWindowUpdate(stream, 0, @intCast(payload.len)) catch {};
                allocator.free(payload);
                continue;
            }
        }

        if (frame_type == H2_DATA) {
            if (payload.len > 0) {
                // Replenish flow-control credit for the bytes just received so a
                // large streamed response is not stalled by the connection-level
                // (stream 0) window default of 65535.
                sendWindowUpdate(stream, 0, @intCast(payload.len)) catch {};
                sendWindowUpdate(stream, frame.stream_id, @intCast(payload.len)) catch {};
                msg_buf.appendSlice(allocator, payload) catch {
                    allocator.free(payload);
                    return error.OutOfMemory;
                };
            }
            const end_stream = (flags & 0x1) != 0;
            allocator.free(payload);

            if (msg_buf.items.len >= 5) {
                const msg_len: usize = (@as(usize, msg_buf.items[1]) << 24) |
                    (@as(usize, msg_buf.items[2]) << 16) |
                    (@as(usize, msg_buf.items[3]) << 8) |
                    @as(usize, msg_buf.items[4]);
                if (msg_buf.items.len >= 5 + msg_len) {
                    const result = try allocator.alloc(u8, msg_len);
                    @memcpy(result, msg_buf.items[5 .. 5 + msg_len]);
                    return result;
                }
            }
            // Message not complete yet; keep accumulating unless the stream ends.
            if (end_stream) return null;
            continue;
        }

        if (frame_type == H2_HEADERS) {
            const end_stream = (flags & 0x1) != 0;
            allocator.free(payload);
            // Trailers (END_STREAM HEADERS) close the stream. Any partially
            // accumulated message was truncated — surface end of stream.
            if (end_stream) return null;
            continue;
        }

        if (frame_type == H2_SETTINGS) {
            if ((flags & 0x1) == 0) {
                applyPeerSettings(stream, payload);
                try writeFrame(stream, H2_SETTINGS, 0x1, 0, &.{});
            }
            allocator.free(payload);
            continue;
        }

        if (frame_type == H2_WINDOW_UPDATE) {
            allocator.free(payload);
            continue;
        }

        if (frame_type == H2_PING) {
            if ((flags & 0x1) == 0) {
                try writeFrame(stream, H2_PING, 0x1, 0, payload);
            }
            allocator.free(payload);
            continue;
        }

        if (frame_type == H2_RST_STREAM or frame_type == H2_GOAWAY) {
            allocator.free(payload);
            return null;
        }

        allocator.free(payload);
    }
}

pub fn drainUnaryStream(
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    hooks: ProgressHooks,
) void {
    while (true) {
        const extra = readResponse(allocator, stream, hooks) catch break;
        if (extra) |data| {
            allocator.free(data);
        } else {
            break;
        }
    }
}

pub fn encodeMessage(allocator: std.mem.Allocator, msg: anytype) ![]u8 {
    var aw: std.Io.Writer.Allocating = try std.Io.Writer.Allocating.initCapacity(allocator, 4096);
    defer aw.deinit();
    try protobuf.encode(&aw.writer, allocator, msg);
    return allocator.dupe(u8, aw.writer.buffer[0..aw.writer.end]);
}

pub fn hello(
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    options: HelloOptions,
    hooks: ProgressHooks,
) !schema.HelloResponse {
    return helloOn(allocator, stream, handshake_stream_id, options, hooks);
}

/// `hello` on stream `stream_id` (taken from the connection's `StreamIds`),
/// for a connection that runs more than one HELLO.
pub fn helloOn(
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    stream_id: u31,
    options: HelloOptions,
    hooks: ProgressHooks,
) !schema.HelloResponse {
    const hello_req = schema.HelloRequest{
        .username = options.username orelse "",
        .password = options.password orelse "",
        .tenant_id = options.tenant_id,
        .graph = options.graph,
        .role = options.role,
    };
    const hello_bytes = try encodeMessage(allocator, hello_req);
    defer allocator.free(hello_bytes);
    try sendRequest(allocator, stream, handshake_method_path, hello_bytes, stream_id);

    const hello_resp_bytes = try readResponseOn(allocator, stream, stream_id, hooks) orelse return error.EmptyHandshakeResponse;
    defer allocator.free(hello_resp_bytes);

    var reader: std.Io.Reader = .fixed(hello_resp_bytes);
    return protobuf.decode(schema.HelloResponse, &reader, allocator);
}

pub const StreamingQueryAdapter = struct {
    stream: std.Io.net.Stream,
    hooks: ProgressHooks = .{},
    /// The connection's stream ids (SONNY-6567 (1)). Null: the adapter keeps
    /// its own, starting at `execute_stream_id`, for a connection whose only
    /// other RPC is one HELLO on `handshake_stream_id` (the CLI).
    stream_ids: ?*StreamIds = null,
    own_stream_ids: StreamIds = .{ .next = execute_stream_id },
    /// The stream of the Execute in flight.
    current_stream_id: u31 = execute_stream_id,

    pub fn asTransport(self: *@This()) query_runner.QueryTransport {
        return .{
            .context = self,
            .beginQueryFn = beginQuery,
            .nextEventFn = nextEvent,
        };
    }

    fn beginQuery(
        query_transport: *query_runner.QueryTransport,
        allocator: std.mem.Allocator,
        opts: query_runner.QueryOptions,
    ) !void {
        const self: *@This() = @ptrCast(@alignCast(query_transport.context));
        const exec_req = schema.ExecuteRequest{
            .session_id = opts.session_id,
            .query = opts.query_text,
            .params = opts.params,
            .principal_envelope_bytes = opts.principal_envelope_bytes,
            .read_only = opts.read_only,
        };
        const exec_bytes = try encodeMessage(allocator, exec_req);
        defer allocator.free(exec_bytes);
        const ids = self.stream_ids orelse &self.own_stream_ids;
        self.current_stream_id = try ids.take();
        try sendRequest(allocator, self.stream, execute_method_path, exec_bytes, self.current_stream_id);
    }

    fn nextEvent(
        query_transport: *query_runner.QueryTransport,
        allocator: std.mem.Allocator,
        timeout_secs: u32,
    ) !?query_runner.QueryEvent {
        _ = timeout_secs;
        const self: *@This() = @ptrCast(@alignCast(query_transport.context));
        const resp_bytes = try readResponseOn(allocator, self.stream, self.current_stream_id, self.hooks) orelse return null;
        defer allocator.free(resp_bytes);
        var reader: std.Io.Reader = .fixed(resp_bytes);
        const exec_resp = try protobuf.decode(schema.ExecutionResponse, &reader, allocator);
        return .{ .execute = exec_resp };
    }
};
