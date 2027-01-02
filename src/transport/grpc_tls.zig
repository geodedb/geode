const std = @import("std");
const grpc_zig = @import("grpc_server");
const TlsIo = grpc_zig.TlsIo;

const logging = @import("logging");
const log = logging.scoped("grpc-tls");
const Attr = logging.Attr;
const peer_conn_limit = @import("peer_conn_limit.zig");

/// OpenSSL is only available on native non-Windows builds where the system
/// library is linked. For cross-compilation targets we provide stub
/// implementations so the code compiles but TLS is not functional.
pub const has_openssl = @import("openssl_config").enable_openssl;

/// Initialize the global TLS context with the given certificate and key files.
pub const initTlsContext = if (has_openssl) ssl_impl.initTlsContext else stubInitTlsContext;

/// Returns true if a TLS context has been successfully initialized.
pub const hasTlsContext = if (has_openssl) ssl_impl.hasTlsContext else stubHasTlsContext;

/// Free the global TLS context.
pub const deinitTlsContext = if (has_openssl) ssl_impl.deinitTlsContext else stubDeinitTlsContext;

// CANARY: REQ=REQ-AUDIT-SI3-GRPC-ADMISSION; FEATURE="GrpcTransport"; ASPECT=HandshakeDeadlineAndPeerCeiling; STATUS=TESTED; TEST=tests/test_audit_transport.zig; OWNER=transport; UPDATED=2026-12-22
/// What one client may hold of the TLS listener. grpc-zig caps the
/// connections of all clients together (GRPC_ZIG_MAX_CONNS) and gives one its
/// permit before it has sent a byte.
pub const Limits = struct {
    /// From accept until the client's HTTP/2 preface and SETTINGS are in.
    handshake_timeout_ms: u32 = 10_000,
    max_conns_per_ip: usize = 256,
    /// From accept until a login on the connection, or a call with the
    /// session of one.
    login_timeout_ms: u32 = 30_000,
    /// How long the client may take none of what is being sent to it.
    write_timeout_ms: u32 = 30_000,
    /// From the GOAWAY at the login deadline until the close: a call that was
    /// on its way is still answered.
    goaway_grace_ms: u32 = 1_000,
    /// TLS key updates of the client per `key_update_window_ms`. Each costs
    /// the server two key derivations and an answer; a client needs one in
    /// millions of records.
    max_key_updates: u32 = 100,
    /// What is read from a client before it has shown a login: one request of
    /// grpc-zig's largest size (4 MiB, `DEFAULT_MAX_RECV_MESSAGE_BYTES`; the
    /// first call may be one with the session of an earlier connection) and
    /// its framing. The rest waits in the socket: grpc-zig would queue 64.
    max_bytes_before_login: u64 = (4 * 1024 + 64) * 1024,

    pub const key_update_window_ms = 10_000;

    /// GEODE_GRPC_HANDSHAKE_TIMEOUT_MS, GEODE_GRPC_MAX_CONNS_PER_IP (by
    /// default a quarter of `max_conns`), GEODE_GRPC_LOGIN_TIMEOUT_MS and
    /// GEODE_GRPC_WRITE_TIMEOUT_MS. A malformed or zero value is refused, not
    /// replaced by the default.
    pub fn fromEnv(max_conns: usize) !Limits {
        const defaults = Limits{ .max_conns_per_ip = @max(max_conns / 4, 1) };
        return .{
            .handshake_timeout_ms = try envPositive(u32, "GEODE_GRPC_HANDSHAKE_TIMEOUT_MS", defaults.handshake_timeout_ms),
            .max_conns_per_ip = try envPositive(usize, "GEODE_GRPC_MAX_CONNS_PER_IP", defaults.max_conns_per_ip),
            .login_timeout_ms = try envPositive(u32, "GEODE_GRPC_LOGIN_TIMEOUT_MS", defaults.login_timeout_ms),
            .write_timeout_ms = try envPositive(u32, "GEODE_GRPC_WRITE_TIMEOUT_MS", defaults.write_timeout_ms),
        };
    }
};

fn envPositive(comptime T: type, name: [:0]const u8, default: T) !T {
    const raw = std.mem.span(std.c.getenv(name) orelse return default);
    if (raw.len == 0) return default;
    const value = std.fmt.parseInt(T, raw, 10) catch 0;
    if (value == 0) {
        std.debug.print("[startup] {s}='{s}' is not a positive integer. Refusing to start (docs/GRPC_TRANSPORT.md).\n", .{ name, raw });
        return error.InvalidGrpcLimit;
    }
    return value;
}

var g_limits: Limits = .{};
var g_peer_conns = peer_conn_limit.PeerConnLimit{ .allocator = std.heap.c_allocator };

/// Set before the listener accepts.
pub fn setLimits(limits: Limits) void {
    g_limits = limits;
}

/// `ssl_impl.sslLoggedIn` once there is a TLS context. A pointer, because the
/// gRPC handlers also go into binaries that do not link OpenSSL.
var g_logged_in: ?*const fn (TlsIo) void = null;

/// The client of this connection has logged in: it may stay.
pub fn loggedIn(tls_io: ?TlsIo) void {
    const tio = tls_io orelse return;
    if (g_logged_in) |f| f(tio);
}

/// Accept a TLS connection on the given stream.
pub const tlsAccept = if (has_openssl) ssl_impl.tlsAccept else stubTlsAccept;

/// Accept a plaintext connection and wrap it with write-all semantics.
/// Issue #479: grpc-zig's writeFrame ignores partial write return values from
/// ioWrite, which on aarch64 under load corrupts HTTP/2 framing. This wrapper
/// ensures all bytes are written before returning, preventing frame corruption.
pub fn rawAccept(stream: std.Io.net.Stream) anyerror!TlsIo {
    const conn = std.heap.c_allocator.create(RawConn) catch return error.OutOfMemory;
    conn.* = .{ .stream = stream };
    return TlsIo{
        .ctx = @ptrCast(conn),
        .read_fn = rawRead,
        .write_fn = rawWriteAll,
        .close_fn = rawClose,
    };
}

const RawConn = struct {
    stream: std.Io.net.Stream,
};

/// Unbuffered read honouring the read(2)-shaped `TlsIo.read_fn` contract:
/// consume at most `buf.len` bytes from the socket and return how many were
/// actually stored, or 0 on peer FIN (grpc-zig's `readExact` maps that to
/// `ConnectionClosed`).
///
/// This must NOT go through a buffered `std.Io.Reader`: `Reader.readVec`
/// hands readv(2) both the caller's buffer *and* its own internal buffer, so
/// any bytes past `buf.len` land in the internal buffer. A per-call reader
/// puts that buffer on the stack, silently discarding those bytes on return.
/// HTTP/2 peers routinely coalesce writes (preface+SETTINGS, HEADERS+DATA),
/// so the discarded tail desynchronises framing and `readFrame` blocks
/// forever. Mirror grpc-zig's own non-TLS `Transport.ioRead`: a single-iovec
/// `netRead` straight through the Io vtable.
fn rawRead(ctx_ptr: *anyopaque, buf: []u8) anyerror!usize {
    const conn: *RawConn = @ptrCast(@alignCast(ctx_ptr));
    const io_r = std.Io.Threaded.global_single_threaded.io();
    var bufs = [_][]u8{buf};
    return try io_r.vtable.netRead(io_r.userdata, conn.stream.socket.handle, &bufs);
}

/// Write all bytes to the stream, looping on partial writes.
///
/// Like `rawRead` this bypasses the buffered `std.Io.Writer` so no state has
/// to survive between calls; the loop provides the write-all semantics that
/// grpc-zig's `writeFrame` depends on (issue #479).
fn rawWriteAll(ctx_ptr: *anyopaque, data: []const u8) anyerror!usize {
    const conn: *RawConn = @ptrCast(@alignCast(ctx_ptr));
    const io_w = std.Io.Threaded.global_single_threaded.io();
    var total: usize = 0;
    while (total < data.len) {
        // `std.Io.Threaded.netWritePosix` indexes `data[data.len - 1]`
        // unconditionally, so the trailing-buffers slice must be non-empty.
        // Pass the remaining chunk as the sole trailing buffer with splat=1
        // and an empty header: it is written exactly once.
        const trailing = [_][]const u8{data[total..]};
        const n = try io_w.vtable.netWrite(io_w.userdata, conn.stream.socket.handle, "", &trailing, 1);
        if (n == 0) return error.ConnectionResetByPeer;
        total += n;
    }
    return total;
}

fn rawClose(ctx_ptr: *anyopaque) void {
    const conn: *RawConn = @ptrCast(@alignCast(ctx_ptr));
    // Don't close the stream fd here — Transport.ioClose() calls
    // stream.close() separately after calling our close_fn.
    std.heap.c_allocator.destroy(conn);
}

// --- Stub implementations for non-OpenSSL builds ---

fn stubInitTlsContext(_: [:0]const u8, _: [:0]const u8) !void {
    log.warn("gRPC TLS not available (OpenSSL not linked)", &.{});
    return error.TlsNotAvailable;
}

fn stubHasTlsContext() bool {
    return false;
}

fn stubDeinitTlsContext() void {}

fn stubTlsAccept(_: std.Io.net.Stream) anyerror!TlsIo {
    return error.TlsNotAvailable;
}

// --- Real OpenSSL implementation (only compiled on native non-Windows) ---

const ssl_impl = if (has_openssl) struct {
    pub const c = @cImport({
        @cInclude("openssl/ssl.h");
        @cInclude("openssl/err.h");
    });

    pub var g_ssl_ctx: ?*c.SSL_CTX = null;

    /// Server-side ALPN selection callback. Selects "h2" if the client offers it.
    fn alpnSelectCb(
        _: ?*c.SSL,
        out: [*c][*c]const u8,
        outlen: [*c]u8,
        in_buf: [*c]const u8,
        inlen: c_uint,
        _: ?*anyopaque,
    ) callconv(.c) c_int {
        const client_protos: [*]const u8 = @ptrCast(in_buf);
        var pos: usize = 0;
        while (pos < inlen) {
            const proto_len = client_protos[pos];
            pos += 1;
            if (pos + proto_len > inlen) break;
            if (proto_len == 2 and client_protos[pos] == 'h' and client_protos[pos + 1] == '2') {
                out.* = @ptrCast(client_protos + pos);
                outlen.* = 2;
                return c.SSL_TLSEXT_ERR_OK;
            }
            pos += proto_len;
        }
        return c.SSL_TLSEXT_ERR_NOACK;
    }

    pub fn initTlsContext(cert_path: [:0]const u8, key_path: [:0]const u8) !void {
        const method = c.TLS_server_method() orelse return error.TlsMethodFailed;
        const ctx = c.SSL_CTX_new(method) orelse return error.TlsCtxFailed;
        errdefer c.SSL_CTX_free(ctx);

        if (c.SSL_CTX_set_min_proto_version(ctx, c.TLS1_3_VERSION) != 1) {
            return error.TlsVersionFailed;
        }

        if (c.SSL_CTX_use_certificate_file(ctx, cert_path.ptr, c.SSL_FILETYPE_PEM) != 1) {
            log.err("Failed to load TLS certificate", &.{Attr.string("path", cert_path)});
            return error.TlsCertFailed;
        }

        if (c.SSL_CTX_use_PrivateKey_file(ctx, key_path.ptr, c.SSL_FILETYPE_PEM) != 1) {
            log.err("Failed to load TLS private key", &.{Attr.string("path", key_path)});
            return error.TlsKeyFailed;
        }

        if (c.SSL_CTX_check_private_key(ctx) != 1) {
            return error.TlsKeyMismatch;
        }

        c.SSL_CTX_set_alpn_select_cb(ctx, alpnSelectCb, null);

        install(ctx);
        log.info("gRPC TLS context initialized", &.{
            Attr.string("cert", cert_path),
        });
    }

    /// Without SSL_MODE_AUTO_RETRY, a default: with it one SSL_read goes on
    /// for as long as the client sends records that hold no data, answering
    /// each key update, and `SslConn.run` gets no turn to apply its limits.
    fn install(ctx: *c.SSL_CTX) void {
        _ = c.SSL_CTX_ctrl(ctx, c.SSL_CTRL_CLEAR_MODE, c.SSL_MODE_AUTO_RETRY, null);
        g_logged_in = sslLoggedIn;
        g_ssl_ctx = ctx;
    }

    pub fn hasTlsContext() bool {
        return g_ssl_ctx != null;
    }

    pub fn deinitTlsContext() void {
        if (g_ssl_ctx) |ctx| {
            c.SSL_CTX_free(ctx);
            g_ssl_ctx = null;
        }
    }

    fn monoNs() u64 {
        var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.c.clock_gettime(.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
    }

    // CANARY: REQ=REQ-AUDIT-T7-SSL-SERIALIZED; FEATURE="GrpcTransport"; ASPECT=NonBlockingSerializedSsl; STATUS=TESTED; TEST=test-grpc-raw-io; OWNER=transport; UPDATED=2026-12-22
    /// grpc-zig reads a connection on one thread while another writes it, and
    /// OpenSSL does not allow two threads in one SSL object
    /// (openssl-threads(7)). So the socket is non-blocking, `mutex` is held
    /// for each SSL call and the error it left, and never while waiting for
    /// the socket: a read with nothing to read does not hold up a write.
    ///
    /// OpenSSL writes its records to memory (`out`), and `sendPending` sends
    /// them. Were OpenSSL to write to the socket, a record could be left half
    /// sent, and SSL_read, which answers a peer's key update request itself,
    /// then fails the connection (SSL_R_BAD_LENGTH in ssl3_write_bytes).
    pub const SslConn = struct {
        ssl: *c.SSL,
        /// Owned by `ssl`.
        out: *c.BIO,
        fd: c_int,
        peer: ?peer_conn_limit.PeerKey,
        /// Until the server's first write, its SETTINGS answering the
        /// client's: 0 from then on. Only the connection's own thread runs
        /// until then.
        setup_deadline_ns: u64,
        /// Until the client has logged in (`loggedIn`), however much it
        /// sends before that; 0 from then on.
        login_deadline_ns: std.atomic.Value(u64),
        goaway_grace_ns: u64,
        write_timeout_ms: i32,
        max_key_updates: u32,
        /// What may still be read before a login. The reader's own.
        left_before_login: u64,
        // Under `mutex`, as the SSL calls that lead to them.
        key_updates: u32 = 0,
        key_window_ns: u64 = 0,
        goaway_sent: bool = false,
        /// A write OpenSSL wants repeated with the same bytes.
        write_unfinished: bool = false,
        frames: FrameCursor = .{},
        mutex: std.Io.Mutex = .init,
        closed: bool = false,

        const Op = union(enum) { accept, read: []u8, write: []const u8 };

        /// One write's plaintext, so that `out` holds about one record.
        const max_write = 16 * 1024;
        /// Read no more while this much is unsent: a peer that asks for key
        /// updates and never reads the answers would grow `out`.
        const max_unsent_for_read = 64 * 1024;
        /// SSL_write wants input only inside a key update the peer has half
        /// sent. The reader may take the rest first, so do not wait for it.
        const write_wants_read_ms = 20;
        /// How often a held read looks whether the login is there.
        const held_poll_ms = 5;

        /// Run `op` to its end, a write to its last byte sent. The bytes
        /// moved (1 for a handshake), or 0 when the peer closed the TLS
        /// session.
        fn run(self: *SslConn, op: Op, failure: anyerror) !usize {
            const io = std.Io.Threaded.global_single_threaded.io();
            var result: ?usize = null;
            while (true) {
                const deadline_ns = try self.nextDeadline(op);
                var ssl_error: c_int = c.SSL_ERROR_WANT_READ;
                var paused = false;
                const unsent = blk: {
                    self.mutex.lockUncancelable(io);
                    defer self.mutex.unlock(io);
                    paused = op == .read and c.BIO_ctrl_pending(self.out) > max_unsent_for_read;
                    if (result == null and !paused) {
                        c.ERR_clear_error();
                        const n = switch (op) {
                            .accept => c.SSL_accept(self.ssl),
                            .read => |buf| c.SSL_read(self.ssl, buf.ptr, @intCast(@min(buf.len, std.math.maxInt(c_int)))),
                            .write => |data| c.SSL_write(self.ssl, data.ptr, @intCast(data.len)),
                        };
                        ssl_error = c.SSL_get_error(self.ssl, n);
                        if (n > 0) result = @intCast(n);
                        if (op == .write) {
                            self.write_unfinished = n <= 0;
                            if (n > 0) self.frames.advance(op.write[0..@intCast(n)]);
                        }
                        if (self.key_updates > self.max_key_updates) return self.floods(failure);
                    }
                    break :blk self.sendPending() catch return failure;
                };
                // A read leaves what the socket did not take to the next read
                // or write.
                if (result) |n| if (!unsent or op == .read) return n;
                if (result != null or paused) {
                    // A paused read may find its bytes in the SSL object, not
                    // in the socket: with everything sent, read them now.
                    if (unsent and !try self.waitFor(std.posix.POLL.OUT, self.write_timeout_ms, deadline_ns)) return self.stalled(failure);
                    continue;
                }
                switch (ssl_error) {
                    c.SSL_ERROR_WANT_READ => _ = try self.waitFor(
                        std.posix.POLL.IN | if (unsent) std.posix.POLL.OUT else @as(i16, 0),
                        if (op == .write) write_wants_read_ms else -1,
                        deadline_ns,
                    ),
                    c.SSL_ERROR_ZERO_RETURN => return 0,
                    else => {
                        if (op == .accept) log.err("TLS handshake failed", &.{Attr.int("ssl_error", ssl_error)});
                        return failure;
                    },
                }
            }
        }

        // CANARY: REQ=REQ-AUDIT-LOGIN-CEILING; FEATURE="GrpcTransport"; ASPECT=BytesBeforeLogin; STATUS=TESTED; TEST=test-grpc-raw-io; OWNER=transport; UPDATED=2026-12-24
        /// A read that takes no more than `left_before_login` until the login,
        /// then waits for it, for its deadline, or for the connection's end.
        fn read(self: *SslConn, buf: []u8) !usize {
            while (self.login_deadline_ns.load(.acquire) != 0) {
                if (self.left_before_login > 0) {
                    const n = try self.run(.{ .read = buf[0..@intCast(@min(buf.len, self.left_before_login))] }, error.TlsReadFailed);
                    self.left_before_login -= n;
                    return n;
                }
                _ = try self.nextDeadline(.{ .read = buf });
                // No events: poll reports only that the connection is over.
                var fds = [_]std.posix.pollfd{.{ .fd = self.fd, .events = 0, .revents = 0 }};
                if (try std.posix.poll(&fds, held_poll_ms) != 0) return 0;
            }
            return self.run(.{ .read = buf }, error.TlsReadFailed);
        }

        /// The nearer of the deadlines still running, or 0; an error once one
        /// has passed. Asked for each operation, not only when one has to
        /// wait: a client that keeps sending never makes a read wait.
        /// The login deadline of a write is later by the grace period: the
        /// reader sends the GOAWAY.
        fn nextDeadline(self: *SslConn, op: Op) !u64 {
            const setup = self.setup_deadline_ns;
            var login = self.login_deadline_ns.load(.acquire);
            if (login != 0 and op == .write and !@atomicLoad(bool, &self.goaway_sent, .acquire)) login += self.goaway_grace_ns;
            if (setup == 0 and login == 0) return 0;
            const now = monoNs();
            if (setup != 0 and now >= setup) return error.TlsSetupTimeout;
            if (login != 0 and now >= login) return error.LoginTimeout;
            if (setup == 0 or login == 0) return setup | login;
            return @min(setup, login);
        }

        /// The client took nothing for `write_timeout_ms`. End the
        /// connection for the other thread too: grpc-zig would go on to
        /// write to it, and wait as long again.
        fn stalled(self: *SslConn, failure: anyerror) anyerror {
            log.warn("gRPC client does not read what it is sent; closing the connection (GEODE_GRPC_WRITE_TIMEOUT_MS)", &.{
                Attr.int("timeout_ms", self.write_timeout_ms),
            });
            _ = std.c.shutdown(self.fd, 2);
            return failure;
        }

        // CANARY: REQ=REQ-AUDIT-SI3-GRPC-ADMISSION; FEATURE="GrpcTransport"; ASPECT=KeyUpdateRate; STATUS=TESTED; TEST=test-grpc-raw-io; OWNER=transport; UPDATED=2026-12-22
        /// OpenSSL's message callback: a KeyUpdate of the client's arrived.
        fn onMessage(write_p: c_int, _: c_int, content_type: c_int, data: ?*const anyopaque, len: usize, _: ?*c.SSL, arg: ?*anyopaque) callconv(.c) void {
            if (write_p != 0 or content_type != c.SSL3_RT_HANDSHAKE or len == 0) return;
            const bytes: [*]const u8 = @ptrCast(data orelse return);
            if (bytes[0] != c.SSL3_MT_KEY_UPDATE) return;
            const self: *SslConn = @ptrCast(@alignCast(arg orelse return));
            const now = monoNs();
            if (now -| self.key_window_ns >= Limits.key_update_window_ms * std.time.ns_per_ms) {
                self.key_window_ns = now;
                self.key_updates = 0;
            }
            self.key_updates +|= 1;
        }

        /// The client sends key updates without end. As in `stalled`.
        fn floods(self: *SslConn, failure: anyerror) anyerror {
            log.warn("gRPC client floods TLS key updates; closing the connection", &.{
                Attr.int("max", self.max_key_updates),
                Attr.int("window_ms", Limits.key_update_window_ms),
            });
            _ = std.c.shutdown(self.fd, 2);
            return failure;
        }

        /// Send what the socket takes of `out`; whether some is left. Under
        /// `mutex`, which keeps the records in order; it does not wait.
        fn sendPending(self: *SslConn) !bool {
            while (true) {
                var ptr: [*c]u8 = null;
                const len = c.BIO_ctrl(self.out, c.BIO_CTRL_INFO, 0, @ptrCast(&ptr));
                if (len <= 0) return false;
                const sent = std.c.send(self.fd, ptr, @intCast(len), std.posix.MSG.NOSIGNAL);
                if (sent < 0) switch (std.posix.errno(sent)) {
                    .AGAIN => return true,
                    .INTR => continue,
                    else => return error.TlsWriteFailed,
                };
                var taken: usize = @intCast(sent);
                var scratch: [4096]u8 = undefined;
                // A BIO gives up its bytes by copying them out, or all at once.
                if (sent == len and taken > scratch.len) {
                    if (c.BIO_ctrl(self.out, c.BIO_CTRL_RESET, 0, null) != 1) return error.TlsWriteFailed;
                    return false;
                }
                while (taken > 0) {
                    const n = c.BIO_read(self.out, &scratch, @intCast(@min(taken, scratch.len)));
                    if (n <= 0) return error.TlsWriteFailed;
                    taken -= @intCast(n);
                }
            }
        }

        /// Wait until the socket is ready, until `deadline_ns` (0: none), or
        /// for `max_ms` (-1: no limit); false if it was `max_ms` that ended
        /// the wait. grpc-zig shuts the socket down to end a connection,
        /// which ends the wait too.
        fn waitFor(self: *SslConn, events: i16, max_ms: i32, deadline_ns: u64) !bool {
            var timeout_ms = max_ms;
            if (deadline_ns != 0) {
                const left = std.math.cast(i32, (deadline_ns -| monoNs()) / std.time.ns_per_ms + 1) orelse std.math.maxInt(i32);
                if (max_ms < 0 or left < max_ms) timeout_ms = left;
            }
            var fds = [_]std.posix.pollfd{.{ .fd = self.fd, .events = events, .revents = 0 }};
            return try std.posix.poll(&fds, timeout_ms) != 0 or timeout_ms != max_ms;
        }

        /// The login deadline has passed. First a GOAWAY without an error
        /// (RFC 9113 6.8): the client opens its next call on a new
        /// connection, and `goaway_grace_ns` are left for a call, or a login,
        /// that was already on its way.
        fn loginOver(self: *SslConn) enum { over, in_grace, busy } {
            const io = std.Io.Threaded.global_single_threaded.io();
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const old = self.login_deadline_ns.load(.acquire);
            if (old == 0) return .in_grace;
            if (self.goaway_sent) return .over;
            const now = monoNs();
            if (self.write_unfinished or !self.frames.between()) {
                // Another thread is inside a frame.
                return if (now >= old + self.goaway_grace_ns) .over else .busy;
            }
            const debug = "no login";
            const frame = [_]u8{ 0, 0, 8 + debug.len, 7, 0, 0, 0, 0, 0, 0x7f, 0xff, 0xff, 0xff, 0, 0, 0, 0 } ++ debug.*;
            c.ERR_clear_error();
            if (c.SSL_write(self.ssl, &frame, frame.len) <= 0) return .over;
            _ = self.sendPending() catch return .over;
            @atomicStore(bool, &self.goaway_sent, true, .release);
            // Unless the login has succeeded meanwhile.
            _ = self.login_deadline_ns.cmpxchgStrong(old, now + self.goaway_grace_ns, .acq_rel, .acquire);
            return .in_grace;
        }
    };

    /// Where the server's HTTP/2 frames begin and end in what it writes.
    const FrameCursor = struct {
        header: [9]u8 = undefined,
        have: usize = 0,
        payload_left: usize = 0,

        fn between(self: *const FrameCursor) bool {
            return self.have == 0 and self.payload_left == 0;
        }

        fn advance(self: *FrameCursor, written: []const u8) void {
            var rest = written;
            while (rest.len > 0) {
                if (self.payload_left > 0) {
                    const n = @min(rest.len, self.payload_left);
                    self.payload_left -= n;
                    rest = rest[n..];
                    continue;
                }
                const n = @min(rest.len, self.header.len - self.have);
                @memcpy(self.header[self.have..][0..n], rest[0..n]);
                self.have += n;
                rest = rest[n..];
                if (self.have < self.header.len) return;
                self.have = 0;
                self.payload_left = std.mem.readInt(u24, self.header[0..3], .big);
            }
        }
    };

    fn setNonBlocking(fd: c_int) !void {
        const flags = std.c.fcntl(fd, std.posix.F.GETFL);
        if (flags < 0) return error.TlsSetFdFailed;
        const nonblock: c_int = @bitCast(std.posix.O{ .NONBLOCK = true });
        if (std.c.fcntl(fd, std.posix.F.SETFL, flags | nonblock) < 0) return error.TlsSetFdFailed;
    }

    /// Count the connection against its address's ceiling.
    fn admitPeer(key: peer_conn_limit.PeerKey) !void {
        switch (try g_peer_conns.acquire(key, g_limits.max_conns_per_ip)) {
            .admitted => {},
            .refused => return error.TooManyConnectionsFromPeer,
            .refused_first => {
                log.warn("gRPC connections from one address are at their ceiling; refusing more (GEODE_GRPC_MAX_CONNS_PER_IP)", &.{
                    Attr.int("max", @intCast(g_limits.max_conns_per_ip)),
                });
                return error.TooManyConnectionsFromPeer;
            },
        }
    }

    /// Runs on the connection's own thread, which already holds one of
    /// grpc-zig's permits; an error gives it back.
    pub fn tlsAccept(stream: std.Io.net.Stream) anyerror!TlsIo {
        const ctx = g_ssl_ctx orelse return error.TlsNotInitialized;
        const fd: c_int = stream.socket.handle;

        const peer = try peer_conn_limit.peerKey(fd);
        if (peer) |key| try admitPeer(key);
        errdefer if (peer) |key| g_peer_conns.release(key);

        const ssl_ptr = c.SSL_new(ctx) orelse return error.TlsSslNewFailed;
        errdefer c.SSL_free(ssl_ptr);
        const out = c.BIO_new(c.BIO_s_mem()) orelse return error.OutOfMemory;
        c.SSL_set0_wbio(ssl_ptr, out);
        if (c.SSL_set_rfd(ssl_ptr, fd) != 1) {
            return error.TlsSetFdFailed;
        }
        try setNonBlocking(fd);

        const conn = std.heap.c_allocator.create(SslConn) catch return error.OutOfMemory;
        errdefer std.heap.c_allocator.destroy(conn);
        conn.* = .{
            .ssl = ssl_ptr,
            .out = out,
            .fd = fd,
            .peer = peer,
            .setup_deadline_ns = monoNs() + @as(u64, g_limits.handshake_timeout_ms) * std.time.ns_per_ms,
            .login_deadline_ns = .init(monoNs() + @as(u64, g_limits.login_timeout_ms) * std.time.ns_per_ms),
            .goaway_grace_ns = @as(u64, g_limits.goaway_grace_ms) * std.time.ns_per_ms,
            .write_timeout_ms = std.math.cast(i32, g_limits.write_timeout_ms) orelse std.math.maxInt(i32),
            .max_key_updates = g_limits.max_key_updates,
            .left_before_login = g_limits.max_bytes_before_login,
        };
        c.SSL_set_msg_callback(ssl_ptr, SslConn.onMessage);
        _ = c.SSL_ctrl(ssl_ptr, c.SSL_CTRL_SET_MSG_CALLBACK_ARG, 0, conn);
        if (try conn.run(.accept, error.TlsHandshakeFailed) == 0) return error.TlsHandshakeFailed;

        return TlsIo{
            .ctx = @ptrCast(conn),
            .read_fn = sslRead,
            .write_fn = sslWrite,
            .close_fn = sslClose,
        };
    }

    fn sslLoggedIn(tio: TlsIo) void {
        if (tio.read_fn != sslRead) return; // the plaintext listener's
        const conn: *SslConn = @ptrCast(@alignCast(tio.ctx));
        conn.login_deadline_ns.store(0, .release);
    }

    fn sslRead(ctx_ptr: *anyopaque, buf: []u8) anyerror!usize {
        const conn: *SslConn = @ptrCast(@alignCast(ctx_ptr));
        while (true) {
            return conn.read(buf) catch |err| {
                if (err != error.LoginTimeout) return err;
                switch (conn.loginOver()) {
                    .over => return 0,
                    .in_grace => {},
                    .busy => std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(5), .awake) catch {},
                }
                continue;
            };
        }
    }

    /// Write all bytes through TLS, a record at a time.
    /// Issue #479: SSL_write can return fewer bytes than requested on aarch64
    /// under load. Without looping, writeFrame sends partial HTTP/2 frames,
    /// corrupting the connection and causing segfaults.
    fn sslWrite(ctx_ptr: *anyopaque, data: []const u8) anyerror!usize {
        const conn: *SslConn = @ptrCast(@alignCast(ctx_ptr));
        var total: usize = 0;
        while (total < data.len) {
            const rest = data[total..];
            const n = try conn.run(.{ .write = rest[0..@min(rest.len, SslConn.max_write)] }, error.TlsWriteFailed);
            if (n == 0) return error.TlsWriteFailed;
            total += n;
        }
        if (conn.setup_deadline_ns != 0) conn.setup_deadline_ns = 0;
        return total;
    }

    fn sslClose(ctx_ptr: *anyopaque) void {
        const conn: *SslConn = @ptrCast(@alignCast(ctx_ptr));
        if (conn.closed) return;
        conn.closed = true;
        // Skip SSL_shutdown — on aarch64, calling it when the peer has
        // disconnected abruptly (e.g. TLS cert probe) causes a segfault
        // in OpenSSL. SSL_shutdown only sends a courtesy close_notify
        // alert; SSL_free handles all resource cleanup and is always safe.
        c.SSL_free(conn.ssl);
        if (conn.peer) |key| g_peer_conns.release(key);
        std.heap.c_allocator.destroy(conn);
    }
} else struct {};

// =============================================================================
// Tests for writeAll behavior (#479)
// =============================================================================

/// Mock stream that simulates partial writes, returning at most `chunk_size`
/// bytes per write call. Used to verify the writeAll loop logic.
const MockPartialStream = struct {
    allocator: std.mem.Allocator,
    written: std.ArrayList(u8),
    chunk_size: usize,
    write_count: usize = 0,
    fail_after: ?usize = null, // Fail after N writes

    fn init(allocator: std.mem.Allocator, chunk_size: usize) MockPartialStream {
        return .{
            .allocator = allocator,
            .written = .empty,
            .chunk_size = chunk_size,
        };
    }

    fn initFailAfter(allocator: std.mem.Allocator, chunk_size: usize, fail_after: usize) MockPartialStream {
        return .{
            .allocator = allocator,
            .written = .empty,
            .chunk_size = chunk_size,
            .fail_after = fail_after,
        };
    }

    fn deinit(self: *MockPartialStream) void {
        self.written.deinit(self.allocator);
    }

    fn write(self: *MockPartialStream, data: []const u8) !usize {
        if (self.fail_after) |limit| {
            if (self.write_count >= limit) return error.BrokenPipe;
        }
        self.write_count += 1;
        const to_write = @min(data.len, self.chunk_size);
        try self.written.appendSlice(self.allocator, data[0..to_write]);
        return to_write;
    }
};

/// Standalone writeAll implementation matching rawWriteAll's logic,
/// operating on a MockPartialStream for testability.
fn testWriteAll(mock: *MockPartialStream, data: []const u8) !usize {
    var total: usize = 0;
    while (total < data.len) {
        const n = mock.write(data[total..]) catch |err| return err;
        if (n == 0) return error.ConnectionClosed;
        total += n;
    }
    return total;
}

test "writeAll: complete write in single call" {
    var mock = MockPartialStream.init(std.testing.allocator, 1024);
    defer mock.deinit();
    const data = "Hello, world!";
    const n = try testWriteAll(&mock, data);
    try std.testing.expectEqual(data.len, n);
    try std.testing.expectEqualStrings(data, mock.written.items);
    try std.testing.expectEqual(@as(usize, 1), mock.write_count);
}

test "writeAll: partial writes are retried" {
    var mock = MockPartialStream.init(std.testing.allocator, 3);
    defer mock.deinit();
    const data = "Hello, world!";
    const n = try testWriteAll(&mock, data);
    try std.testing.expectEqual(data.len, n);
    try std.testing.expectEqualStrings(data, mock.written.items);
    // 13 bytes / 3 bytes per write = 5 writes (3+3+3+3+1)
    try std.testing.expectEqual(@as(usize, 5), mock.write_count);
}

test "writeAll: single byte chunks" {
    var mock = MockPartialStream.init(std.testing.allocator, 1);
    defer mock.deinit();
    const data = "ABCDEF";
    const n = try testWriteAll(&mock, data);
    try std.testing.expectEqual(data.len, n);
    try std.testing.expectEqualStrings(data, mock.written.items);
    try std.testing.expectEqual(@as(usize, 6), mock.write_count);
}

test "writeAll: empty data is no-op" {
    var mock = MockPartialStream.init(std.testing.allocator, 1024);
    defer mock.deinit();
    const n = try testWriteAll(&mock, "");
    try std.testing.expectEqual(@as(usize, 0), n);
    try std.testing.expectEqual(@as(usize, 0), mock.write_count);
}

test "writeAll: write error propagated" {
    var mock = MockPartialStream.initFailAfter(std.testing.allocator, 3, 0);
    defer mock.deinit();
    const result = testWriteAll(&mock, "Hello");
    try std.testing.expectError(error.BrokenPipe, result);
}

test "writeAll: error after partial progress" {
    var mock = MockPartialStream.initFailAfter(std.testing.allocator, 3, 2);
    defer mock.deinit();
    // Writes 3 + 3 = 6 bytes, then fails on the 3rd write
    const result = testWriteAll(&mock, "Hello, world!");
    try std.testing.expectError(error.BrokenPipe, result);
    // First 6 bytes were written before the error
    try std.testing.expectEqualStrings("Hello,", mock.written.items);
}

test "writeAll: large buffer with small chunks" {
    var mock = MockPartialStream.init(std.testing.allocator, 7);
    defer mock.deinit();
    // Simulate a 9-byte HTTP/2 frame header being written in partial chunks
    const frame_header = [_]u8{ 0x00, 0x00, 0x05, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01 };
    const n = try testWriteAll(&mock, &frame_header);
    try std.testing.expectEqual(@as(usize, 9), n);
    try std.testing.expectEqualSlices(u8, &frame_header, mock.written.items);
    // 9 bytes / 7 bytes per write = 2 writes (7+2)
    try std.testing.expectEqual(@as(usize, 2), mock.write_count);
}

test "writeAll: simulated rapid sequential writes" {
    // Simulates the #479 scenario: many rapid sequential writes with partial completions
    var mock = MockPartialStream.init(std.testing.allocator, 5);
    defer mock.deinit();
    const messages = [_][]const u8{
        "MERGE (a:Node {id: 1})",
        "MERGE (b:Node {id: 2})",
        "CREATE (a)-[:REL]->(b)",
        "MERGE (c:Node {id: 3})",
        "MERGE (d:Node {id: 4})",
        "CREATE (c)-[:REL]->(d)",
    };
    var total_written: usize = 0;
    for (messages) |msg| {
        const n = try testWriteAll(&mock, msg);
        try std.testing.expectEqual(msg.len, n);
        total_written += n;
    }
    try std.testing.expectEqual(total_written, mock.written.items.len);
}

/// Connected AF_UNIX stream pair for the raw-I/O regressions below. Zig 0.16's
/// `std.posix` no longer re-exports `socketpair`, so go through libc directly
/// (`link_libc` is already required by this module for OpenSSL).
fn testSocketPair() ![2]std.posix.socket_t {
    var fds: [2]std.posix.fd_t = undefined;
    const rc = std.c.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM, 0, &fds);
    switch (std.posix.errno(rc)) {
        .SUCCESS => {},
        else => |err| return std.posix.unexpectedErrno(err),
    }
    // A regression in `rawRead` shows up as a read that never completes: the
    // swallowed tail is simply gone and the socket has nothing left to give.
    // Bound the receive side so the suite fails fast instead of wedging CI.
    const timeout = std.posix.timeval{ .sec = 5, .usec = 0 };
    try std.posix.setsockopt(fds[0], std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&timeout));
    return fds;
}

/// Zig 0.16's `std.posix` dropped `write`/`close` too; keep the test-only libc
/// shims next to `testSocketPair` rather than sprinkling `std.c` calls around.
fn testClose(fd: std.posix.fd_t) void {
    _ = std.c.close(fd);
}

fn testWrite(fd: std.posix.fd_t, data: []const u8) !usize {
    const rc = std.c.write(fd, data.ptr, data.len);
    switch (std.posix.errno(rc)) {
        .SUCCESS => return @intCast(rc),
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

/// Build a `Stream` around an existing fd. Only `socket.handle` is read by the
/// `netRead`/`netWrite` vtable entries these tests exercise; the address is
/// never inspected, so a zeroed loopback placeholder is sufficient (a
/// `socketpair` has no IP address to report).
fn testStreamFromFd(fd: std.posix.socket_t) std.Io.net.Stream {
    return .{ .socket = .{
        .handle = fd,
        .address = .{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 0 } },
    } };
}

test "rawAccept: creates valid TlsIo" {
    // We can't test with a real stream in unit tests, but we can verify the
    // function constructs a valid TlsIo with non-null function pointers.
    // Use a dummy fd that won't be used (we'll destroy immediately).
    const dummy_stream = testStreamFromFd(-1);
    const tls_io = try rawAccept(dummy_stream);
    try std.testing.expect(tls_io.read_fn == rawRead);
    try std.testing.expect(tls_io.write_fn == rawWriteAll);
    try std.testing.expect(tls_io.close_fn == rawClose);
    // Clean up the allocated RawConn
    tls_io.close_fn(tls_io.ctx);
}

// CANARY: REQ=REQ-ENG-3907-GRPC-TRANSPORT; FEATURE="GrpcTransport"; ASPECT=RawReadCoalescedFrames; STATUS=TESTED; TEST=test-grpc-raw-io; OWNER=transport; UPDATED=2026-08-25
//
// Regression for the gRPC plaintext frame-loss hang. `rawRead` used to build a
// fresh `[4096]u8` stack buffer + fresh `Stream.Reader` on every call;
// `Reader.readVec` hands readv(2) BOTH the caller's buffer and that internal
// buffer, so everything past `buf.len` landed in the stack-local and died with
// the frame. HTTP/2 peers coalesce writes (preface+SETTINGS, HEADERS+DATA), so
// the server silently dropped the tail of every coalesced write and `readFrame`
// blocked forever.
//
// A `socketpair` reproduces the shape exactly and deterministically: one write
// far larger than the first read buffer, then drain in small reads. Every byte
// must survive.
test "rawRead: coalesced peer write survives small reads (no buffered-reader tail loss)" {
    const fds = try testSocketPair();
    defer testClose(fds[1]);

    const tls_io = try rawAccept(testStreamFromFd(fds[0]));
    defer {
        tls_io.close_fn(tls_io.ctx);
        testClose(fds[0]);
    }

    // One coalesced write, far larger than the first read buffer below.
    var payload: [512]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @truncate(i);
    try std.testing.expectEqual(payload.len, try testWrite(fds[1], &payload));

    // First read takes only a 9-byte HTTP/2 frame header's worth. The old
    // implementation swallowed the other 503 bytes into a stack buffer here.
    var head: [9]u8 = undefined;
    try std.testing.expectEqual(@as(usize, head.len), try tls_io.read_fn(tls_io.ctx, &head));
    try std.testing.expectEqualSlices(u8, payload[0..9], &head);

    // The remainder must still be readable from the socket.
    var rest: [payload.len - 9]u8 = undefined;
    var total: usize = 0;
    while (total < rest.len) {
        const n = try tls_io.read_fn(tls_io.ctx, rest[total..]);
        try std.testing.expect(n != 0); // 0 would mean the tail was lost to FIN
        total += n;
    }
    try std.testing.expectEqualSlices(u8, payload[9..], &rest);
}

test "rawRead: peer FIN reports 0 so readExact maps to ConnectionClosed" {
    const fds = try testSocketPair();

    const tls_io = try rawAccept(testStreamFromFd(fds[0]));
    defer {
        tls_io.close_fn(tls_io.ctx);
        testClose(fds[0]);
    }

    testClose(fds[1]);

    var buf: [16]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), try tls_io.read_fn(tls_io.ctx, &buf));
}

test "rawWriteAll: round-trips a full buffer through the socket" {
    const fds = try testSocketPair();
    defer testClose(fds[1]);

    const tls_io = try rawAccept(testStreamFromFd(fds[0]));
    defer {
        tls_io.close_fn(tls_io.ctx);
        testClose(fds[0]);
    }

    var payload: [1024]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @truncate(i *% 7);

    try std.testing.expectEqual(payload.len, try tls_io.write_fn(tls_io.ctx, &payload));

    var got: [payload.len]u8 = undefined;
    var total: usize = 0;
    while (total < got.len) {
        const n = try std.posix.read(fds[1], got[total..]);
        try std.testing.expect(n != 0);
        total += n;
    }
    try std.testing.expectEqualSlices(u8, &payload, &got);
}

/// A TLS 1.3 server context with a throwaway self-signed P-256 certificate,
/// installed as `g_ssl_ctx`.
fn testInstallContext() !void {
    const c = ssl_impl.c;
    const pkey = c.EVP_PKEY_Q_keygen(null, null, "EC", "P-256") orelse return error.KeygenFailed;
    defer c.EVP_PKEY_free(pkey);
    const cert = c.X509_new() orelse return error.CertFailed;
    defer c.X509_free(cert);
    _ = c.ASN1_INTEGER_set(c.X509_get_serialNumber(cert), 1);
    _ = c.X509_gmtime_adj(c.X509_getm_notBefore(cert), -60);
    _ = c.X509_gmtime_adj(c.X509_getm_notAfter(cert), 3600);
    if (c.X509_set_pubkey(cert, pkey) != 1) return error.CertFailed;
    const name = c.X509_get_subject_name(cert);
    _ = c.X509_NAME_add_entry_by_txt(name, "CN", c.MBSTRING_ASC, "localhost", -1, -1, 0);
    _ = c.X509_set_issuer_name(cert, name);
    if (c.X509_sign(cert, pkey, c.EVP_sha256()) == 0) return error.CertFailed;
    const ctx = c.SSL_CTX_new(c.TLS_server_method()) orelse return error.TlsCtxFailed;
    errdefer c.SSL_CTX_free(ctx);
    _ = c.SSL_CTX_set_min_proto_version(ctx, c.TLS1_3_VERSION);
    if (c.SSL_CTX_use_certificate(ctx, cert) != 1) return error.TlsCertFailed;
    if (c.SSL_CTX_use_PrivateKey(ctx, pkey) != 1) return error.TlsKeyFailed;
    ssl_impl.install(ctx);
}

fn testMonoMs() i64 {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

/// The server end of one connection, used as grpc-zig uses it: one thread
/// reads while another writes.
const TestDuplex = struct {
    const chunk = 1024;
    const chunks = 4000;
    const c = ssl_impl.c;

    fd: std.posix.fd_t,
    tio: ?TlsIo = null,
    expect_in: usize = 0,
    got_in: std.atomic.Value(usize) = .init(0),
    read_err: ?anyerror = null,
    write_err: ?anyerror = null,
    accepted: std.atomic.Value(bool) = .init(false),

    fn accept(self: *TestDuplex) void {
        self.tio = tlsAccept(testStreamFromFd(self.fd)) catch null;
        self.accepted.store(true, .release);
    }

    fn read(self: *TestDuplex) void {
        var buf: [chunk]u8 = undefined;
        while (self.got_in.load(.acquire) < self.expect_in) {
            const n = self.tio.?.read_fn(self.tio.?.ctx, &buf) catch |err| {
                self.read_err = err;
                return;
            };
            if (n == 0) return;
            for (buf[0..n]) |b| if (b != 'c') {
                self.read_err = error.CorruptRead;
                return;
            };
            _ = self.got_in.fetchAdd(n, .acq_rel);
        }
    }

    fn write(self: *TestDuplex) void {
        const data = [_]u8{'s'} ** chunk;
        for (0..chunks) |_| {
            _ = self.tio.?.write_fn(self.tio.?.ctx, &data) catch |err| {
                self.write_err = err;
                return;
            };
        }
    }

    /// Handshake a client over `client_fd` against `self`.
    fn connect(self: *TestDuplex, ctx: *c.SSL_CTX, client_fd: std.posix.fd_t) !*c.SSL {
        const t = try std.Thread.spawn(.{}, accept, .{self});
        defer t.join();
        errdefer _ = std.c.shutdown(client_fd, 2);
        const ssl = c.SSL_new(ctx) orelse return error.TlsSslNewFailed;
        errdefer c.SSL_free(ssl);
        _ = c.SSL_set_fd(ssl, client_fd);
        if (c.SSL_connect(ssl) != 1) return error.TlsHandshakeFailed;
        return ssl;
    }
};

// CANARY: REQ=REQ-AUDIT-T7-SSL-SERIALIZED; FEATURE="GrpcTransport"; ASPECT=ConcurrentReadWrite; STATUS=TESTED; TEST=test-grpc-raw-io; OWNER=transport; UPDATED=2026-12-22
//
// grpc-zig reads a connection on its reader thread while the handler thread
// writes it, and an SSL object is not safe for that. A client that asks for
// key updates makes it show: SSL_read records the request in the object, and
// SSL_write and SSL_read both then run its handshake state machine.
test "tls: a read and a write at once survive the client's key updates" {
    if (comptime !has_openssl) return error.SkipZigTest;
    const c = ssl_impl.c;
    const limits = g_limits;
    g_limits.max_key_updates = std.math.maxInt(u32);
    defer g_limits = limits;
    try testInstallContext();
    defer deinitTlsContext();
    const cctx = c.SSL_CTX_new(c.TLS_client_method()) orelse return error.TlsCtxFailed;
    defer c.SSL_CTX_free(cctx);

    const fds = try testSocketPair();
    defer for (fds) |fd| testClose(fd);
    var srv = TestDuplex{ .fd = fds[1], .expect_in = 100 * TestDuplex.chunks };
    const ssl = try srv.connect(cctx, fds[0]);
    defer c.SSL_free(ssl);
    const tio = srv.tio orelse return error.AcceptFailed;
    defer tio.close_fn(tio.ctx);

    const flags = std.c.fcntl(fds[0], std.posix.F.GETFL);
    _ = std.c.fcntl(fds[0], std.posix.F.SETFL, flags | @as(c_int, @bitCast(std.posix.O{ .NONBLOCK = true })));
    const reader = try std.Thread.spawn(.{}, TestDuplex.read, .{&srv});
    const writer = try std.Thread.spawn(.{}, TestDuplex.write, .{&srv});

    const msg = [_]u8{'c'} ** 100;
    var sent: usize = 0;
    var got: usize = 0;
    var pending = false;
    var failed: ?anyerror = null;
    const deadline = testMonoMs() + 60_000;
    while (failed == null and (sent < srv.expect_in or got < TestDuplex.chunk * TestDuplex.chunks)) {
        if (testMonoMs() > deadline) failed = error.Stalled;
        var progress = false;
        if (sent < srv.expect_in) {
            // Not while a write is pending: OpenSSL refuses that.
            if (!pending and sent % 300 == 0 and c.SSL_key_update(ssl, c.SSL_KEY_UPDATE_REQUESTED) != 1) failed = error.ClientKeyUpdateFailed;
            c.ERR_clear_error();
            const n = c.SSL_write(ssl, &msg, msg.len);
            pending = n <= 0;
            if (n > 0) {
                sent += @intCast(n);
                progress = true;
            } else switch (c.SSL_get_error(ssl, n)) {
                c.SSL_ERROR_WANT_READ, c.SSL_ERROR_WANT_WRITE => {},
                else => failed = error.ClientWriteFailed,
            }
        }
        var buf: [4096]u8 = undefined;
        c.ERR_clear_error();
        const n = c.SSL_read(ssl, &buf, buf.len);
        if (n > 0) {
            for (buf[0..@intCast(n)]) |b| if (b != 's') {
                failed = error.CorruptWrite;
            };
            got += @intCast(n);
            progress = true;
        } else switch (c.SSL_get_error(ssl, n)) {
            c.SSL_ERROR_WANT_READ, c.SSL_ERROR_WANT_WRITE => {},
            else => failed = error.ClientReadFailed,
        }
        if (!progress) {
            var pfd = [_]std.posix.pollfd{.{ .fd = fds[0], .events = std.posix.POLL.IN, .revents = 0 }};
            _ = std.posix.poll(&pfd, 5) catch 0;
        }
    }
    if (failed != null) _ = std.c.shutdown(fds[0], 2);
    writer.join();
    if (failed == null) {
        const end = testMonoMs() + 10_000;
        while (srv.got_in.load(.acquire) < srv.expect_in and testMonoMs() < end) std.Thread.yield() catch {};
        _ = std.c.shutdown(fds[0], 2);
    }
    reader.join();
    if (failed != null or srv.read_err != null or srv.write_err != null)
        std.debug.print("tls duplex: client {?}, server read {?}, server write {?}; sent {d}, got {d}\n", .{ failed, srv.read_err, srv.write_err, sent, got });
    if (failed) |err| return err;
    try std.testing.expectEqual(@as(?anyerror, null), srv.write_err);
    try std.testing.expectEqual(@as(?anyerror, null), srv.read_err);
    try std.testing.expectEqual(srv.expect_in, srv.got_in.load(.acquire));
}

test "tls: a read waiting for the client does not hold up a write" {
    if (comptime !has_openssl) return error.SkipZigTest;
    const c = ssl_impl.c;
    try testInstallContext();
    defer deinitTlsContext();
    const cctx = c.SSL_CTX_new(c.TLS_client_method()) orelse return error.TlsCtxFailed;
    defer c.SSL_CTX_free(cctx);
    const fds = try testSocketPair();
    defer for (fds) |fd| testClose(fd);
    var srv = TestDuplex{ .fd = fds[1], .expect_in = 1 };
    const ssl = try srv.connect(cctx, fds[0]);
    defer c.SSL_free(ssl);
    const tio = srv.tio orelse return error.AcceptFailed;
    defer tio.close_fn(tio.ctx);

    const reader = try std.Thread.spawn(.{}, TestDuplex.read, .{&srv});
    std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(200), .awake) catch {};
    // The client's read has the 5 s receive timeout `testSocketPair` sets.
    const writer = try std.Thread.spawn(.{}, TestDuplex.write, .{&srv});
    var got: usize = 0;
    var buf: [4096]u8 = undefined;
    while (got < TestDuplex.chunk * TestDuplex.chunks) {
        const n = c.SSL_read(ssl, &buf, buf.len);
        if (n <= 0) break;
        got += @intCast(n);
    }
    _ = std.c.shutdown(fds[0], 2);
    writer.join();
    reader.join();
    try std.testing.expectEqual(@as(usize, TestDuplex.chunk * TestDuplex.chunks), got);
}

/// One TLS connection between a client whose socket does not block and the
/// server end `tio`, accepted under `limits`.
const TestConn = struct {
    const c = ssl_impl.c;

    cctx: *c.SSL_CTX,
    fds: [2]std.posix.socket_t,
    ssl: *c.SSL,
    tio: TlsIo,
    stop: std.atomic.Value(bool) = .init(false),

    fn init(limits: Limits) !TestConn {
        const before = g_limits;
        g_limits = limits;
        defer g_limits = before;
        try testInstallContext();
        errdefer deinitTlsContext();
        const cctx = c.SSL_CTX_new(c.TLS_client_method()) orelse return error.TlsCtxFailed;
        errdefer c.SSL_CTX_free(cctx);
        const fds = try testSocketPair();
        errdefer for (fds) |fd| testClose(fd);
        var srv = TestDuplex{ .fd = fds[1] };
        const ssl = try srv.connect(cctx, fds[0]);
        errdefer c.SSL_free(ssl);
        const flags = std.c.fcntl(fds[0], std.posix.F.GETFL);
        _ = std.c.fcntl(fds[0], std.posix.F.SETFL, flags | @as(c_int, @bitCast(std.posix.O{ .NONBLOCK = true })));
        return .{ .cctx = cctx, .fds = fds, .ssl = ssl, .tio = srv.tio orelse return error.AcceptFailed };
    }

    fn deinit(self: *TestConn) void {
        self.tio.close_fn(self.tio.ctx);
        c.SSL_free(self.ssl);
        for (self.fds) |fd| testClose(fd);
        c.SSL_CTX_free(self.cctx);
        deinitTlsContext();
    }

    fn server(self: *TestConn) *ssl_impl.SslConn {
        return @ptrCast(@alignCast(self.tio.ctx));
    }

    /// Bytes OpenSSL has written and the socket has not taken; null if one
    /// SSL call keeps the connection's mutex for a second.
    fn unsent(self: *TestConn) ?usize {
        const io = std.Io.Threaded.global_single_threaded.io();
        const until = testMonoMs() + 1_000;
        while (!self.server().mutex.tryLock()) {
            if (testMonoMs() > until) return null;
            io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        defer self.server().mutex.unlock(io);
        return c.BIO_ctrl_pending(self.server().out);
    }

    /// No thread of a test goes on for longer, whatever the test finds.
    const flood_limit_ms = 15_000;

    /// Ask for key updates as fast as the socket takes them. With
    /// `read_answers` false the client reads nothing.
    fn floodKeyUpdates(self: *TestConn, read_answers: bool, got: *std.atomic.Value(usize)) void {
        const until = testMonoMs() + flood_limit_ms;
        var buf: [4096]u8 = undefined;
        while (!self.stop.load(.acquire) and testMonoMs() < until) {
            c.ERR_clear_error();
            _ = c.SSL_key_update(self.ssl, c.SSL_KEY_UPDATE_REQUESTED);
            if (c.SSL_do_handshake(self.ssl) != 1) std.Thread.yield() catch {};
            if (!read_answers) continue;
            c.ERR_clear_error();
            const n = c.SSL_read(self.ssl, &buf, buf.len);
            if (n > 0) _ = got.fetchAdd(@intCast(n), .release);
        }
    }

    /// Send application data as fast as the socket takes it.
    fn floodData(self: *TestConn) void {
        const until = testMonoMs() + flood_limit_ms;
        const data = [_]u8{'c'} ** 100;
        while (!self.stop.load(.acquire) and testMonoMs() < until) {
            c.ERR_clear_error();
            if (c.SSL_write(self.ssl, &data, data.len) <= 0) std.Thread.yield() catch {};
        }
    }

    const Ended = struct { err: ?anyerror = null, ms: i64 = -1 };

    /// Read, as grpc-zig's reader does, until the connection ends.
    fn readToEnd(self: *TestConn, out: *Ended) void {
        const t0 = testMonoMs();
        var buf: [9]u8 = undefined;
        while (true) {
            const n = self.tio.read_fn(self.tio.ctx, &buf) catch |err| {
                out.err = err;
                break;
            };
            if (n == 0) break;
        }
        @atomicStore(i64, &out.ms, testMonoMs() - t0, .release);
    }

    fn ended(out: *Ended, wait_ms: i64) ?i64 {
        const until = testMonoMs() + wait_ms;
        while (testMonoMs() < until) {
            const ms = @atomicLoad(i64, &out.ms, .acquire);
            if (ms >= 0) return ms;
            std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(10), .awake) catch {};
        }
        return null;
    }
};

// CANARY: REQ=REQ-AUDIT-SI3-GRPC-ADMISSION; FEATURE="GrpcTransport"; ASPECT=KeyUpdateFloodBounded; STATUS=TESTED; TEST=test-grpc-raw-io; OWNER=transport; UPDATED=2026-12-22
test "tls: a flood of key updates outlasts neither the setup deadline nor the unsent bound" {
    if (comptime !has_openssl) return error.SkipZigTest;
    for ([_]bool{ true, false }) |in_setup| {
        var conn = try TestConn.init(.{ .handshake_timeout_ms = 1500, .write_timeout_ms = 1500, .max_key_updates = std.math.maxInt(u32) });
        defer conn.deinit();
        if (!in_setup) {
            // The server's first write ends the setup.
            _ = try conn.tio.write_fn(conn.tio.ctx, "s");
            loggedIn(conn.tio);
        }
        var out = TestConn.Ended{};
        var got = std.atomic.Value(usize).init(0);
        const flood = try std.Thread.spawn(.{}, TestConn.floodKeyUpdates, .{ &conn, false, &got });
        const reader = try std.Thread.spawn(.{}, TestConn.readToEnd, .{ &conn, &out });
        const took = TestConn.ended(&out, 8_000);
        const left = conn.unsent();
        conn.stop.store(true, .release);
        flood.join();
        _ = std.c.shutdown(conn.fds[0], 2);
        reader.join();
        // Null: one SSL_read went on for as long as the flood did.
        std.debug.print("key update flood ({s}): the read ended after {?d} ms with {?d} bytes unsent\n", .{ if (in_setup) "in setup" else "after setup", took, left });
        try std.testing.expect(took != null and took.? < 4_000);
        try std.testing.expect(left != null and left.? <= 65 * 1024);
    }
}

// CANARY: REQ=REQ-AUDIT-SI3-GRPC-ADMISSION; FEATURE="GrpcTransport"; ASPECT=KeyUpdateFloodLetsWritesThrough; STATUS=TESTED; TEST=test-grpc-raw-io; OWNER=transport; UPDATED=2026-12-22
test "tls: a flood of key updates does not keep a write waiting" {
    if (comptime !has_openssl) return error.SkipZigTest;
    var conn = try TestConn.init(.{ .max_key_updates = std.math.maxInt(u32) });
    defer conn.deinit();
    _ = try conn.tio.write_fn(conn.tio.ctx, "s");
    loggedIn(conn.tio);
    var out = TestConn.Ended{};
    var got = std.atomic.Value(usize).init(0);
    const flood = try std.Thread.spawn(.{}, TestConn.floodKeyUpdates, .{ &conn, true, &got });
    const reader = try std.Thread.spawn(.{}, TestConn.readToEnd, .{ &conn, &out });
    std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(500), .awake) catch {};
    const Writer = struct {
        fn run(tio: TlsIo, end: *TestConn.Ended) void {
            const t0 = testMonoMs();
            const data = [_]u8{'s'} ** 1024;
            for (0..64) |_| _ = tio.write_fn(tio.ctx, &data) catch |err| {
                end.err = err;
                break;
            };
            @atomicStore(i64, &end.ms, testMonoMs() - t0, .release);
        }
    };
    var wrote = TestConn.Ended{};
    const writer = try std.Thread.spawn(.{}, Writer.run, .{ conn.tio, &wrote });
    const took = TestConn.ended(&wrote, 5_000);
    conn.stop.store(true, .release);
    flood.join();
    _ = std.c.shutdown(conn.fds[0], 2);
    writer.join();
    reader.join();
    std.debug.print("64 KiB written under a key update flood in {?d} ms\n", .{took});
    try std.testing.expect(took != null);
    try std.testing.expectEqual(@as(?anyerror, null), wrote.err);
}

// CANARY: REQ=REQ-AUDIT-SI3-GRPC-ADMISSION; FEATURE="GrpcTransport"; ASPECT=GoawayGrace; STATUS=TESTED; TEST=test-grpc-raw-io; OWNER=transport; UPDATED=2026-12-22
test "tls: a login on its way at the deadline still arrives, and the GOAWAY splits no frame" {
    if (comptime !has_openssl) return error.SkipZigTest;
    const c = ssl_impl.c;
    var conn = try TestConn.init(.{ .login_timeout_ms = 500 });
    defer conn.deinit();
    // The head of a frame of 4 bytes; the rest comes after the deadline.
    const head = [_]u8{ 0, 0, 4, 0, 0, 0, 0, 0, 1 };
    _ = try conn.tio.write_fn(conn.tio.ctx, &head);
    var out = TestConn.Ended{};
    const reader = try std.Thread.spawn(.{}, TestConn.readToEnd, .{ &conn, &out });
    const io = std.Io.Threaded.global_single_threaded.io();
    io.sleep(.fromMilliseconds(700), .awake) catch {};
    const wrote = conn.tio.write_fn(conn.tio.ctx, "body");
    io.sleep(.fromMilliseconds(300), .awake) catch {};
    const early = @atomicLoad(i64, &out.ms, .acquire);
    loggedIn(conn.tio);
    const took = TestConn.ended(&out, 2_000);
    var got: [128]u8 = undefined;
    var len: usize = 0;
    while (len < got.len) {
        const n = c.SSL_read(conn.ssl, got[len..].ptr, @intCast(got.len - len));
        if (n <= 0) break;
        len += @intCast(n);
    }
    _ = std.c.shutdown(conn.fds[0], 2);
    reader.join();
    std.debug.print("login in the grace period: ended after {?d} ms; sent {x}\n", .{ took, got[0..len] });
    _ = try wrote;
    try std.testing.expectEqual(@as(i64, -1), early);
    try std.testing.expectEqual(@as(?i64, null), took);
    try std.testing.expectEqualSlices(u8, head ++ "body", got[0..13]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 16, 7 }, got[13..17]);
}

// CANARY: REQ=REQ-AUDIT-SI3-GRPC-ADMISSION; FEATURE="GrpcTransport"; ASPECT=KeyUpdateRate; STATUS=TESTED; TEST=test-grpc-raw-io; OWNER=transport; UPDATED=2026-12-22
test "tls: a client that floods key updates is cut off, logged in or not" {
    if (comptime !has_openssl) return error.SkipZigTest;
    for ([_]bool{ false, true }) |logs_in| {
        var conn = try TestConn.init(.{});
        defer conn.deinit();
        _ = try conn.tio.write_fn(conn.tio.ctx, "s");
        if (logs_in) loggedIn(conn.tio);
        var out = TestConn.Ended{};
        var got = std.atomic.Value(usize).init(0);
        // It reads the answers: nothing piles up at the server.
        const flood = try std.Thread.spawn(.{}, TestConn.floodKeyUpdates, .{ &conn, true, &got });
        const reader = try std.Thread.spawn(.{}, TestConn.readToEnd, .{ &conn, &out });
        const took = TestConn.ended(&out, 5_000);
        conn.stop.store(true, .release);
        flood.join();
        _ = std.c.shutdown(conn.fds[0], 2);
        reader.join();
        std.debug.print("key update flood ({s}): cut off after {?d} ms\n", .{ if (logs_in) "logged in" else "not logged in", took });
        try std.testing.expect(took != null);
        try std.testing.expect(out.err != null);
    }
}

// CANARY: REQ=REQ-AUDIT-T7-SSL-SERIALIZED; FEATURE="GrpcTransport"; ASPECT=PausedReadResumes; STATUS=TESTED; TEST=test-grpc-raw-io; OWNER=transport; UPDATED=2026-12-22
test "tls: a paused read goes on once everything is sent" {
    if (comptime !has_openssl) return error.SkipZigTest;
    const c = ssl_impl.c;
    var conn = try TestConn.init(.{});
    defer conn.deinit();
    loggedIn(conn.tio);
    _ = try conn.tio.write_fn(conn.tio.ctx, "s");

    // The second half of this record is in the SSL object, not in the socket.
    try std.testing.expectEqual(@as(c_int, 20), c.SSL_write(conn.ssl, "0123456789abcdefghij", 20));
    var buf: [10]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 10), try conn.tio.read_fn(conn.tio.ctx, &buf));

    // More unsent than a read tolerates, all of which the socket will take.
    const filler = [_]u8{0} ** 1024;
    for (0..70) |_| try std.testing.expectEqual(@as(c_int, filler.len), c.BIO_write(conn.server().out, &filler, filler.len));
    var out = TestConn.Ended{};
    const reader = try std.Thread.spawn(.{}, struct {
        fn run(tio: TlsIo, into: *[10]u8, end: *TestConn.Ended) void {
            const t0 = testMonoMs();
            const n = tio.read_fn(tio.ctx, into) catch 0;
            if (n != into.len) end.err = error.ShortRead;
            @atomicStore(i64, &end.ms, testMonoMs() - t0, .release);
        }
    }.run, .{ conn.tio, &buf, &out });
    const took = TestConn.ended(&out, 3_000);
    _ = std.c.shutdown(conn.fds[0], 2);
    reader.join();
    try std.testing.expect(took != null);
    try std.testing.expectEqual(@as(?anyerror, null), out.err);
    try std.testing.expectEqualStrings("abcdefghij", &buf);
}

// CANARY: REQ=REQ-AUDIT-SI3-GRPC-ADMISSION; FEATURE="GrpcTransport"; ASPECT=WriteStallBounded; STATUS=TESTED; TEST=test-grpc-raw-io; OWNER=transport; UPDATED=2026-12-22
test "tls: a write to a client that never reads fails, and ends the connection's read" {
    if (comptime !has_openssl) return error.SkipZigTest;
    var conn = try TestConn.init(.{ .write_timeout_ms = 1000 });
    defer conn.deinit();
    loggedIn(conn.tio);
    _ = try conn.tio.write_fn(conn.tio.ctx, "s");
    const Writer = struct {
        fn run(tio: TlsIo, end: *TestConn.Ended) void {
            const t0 = testMonoMs();
            const data = [_]u8{'s'} ** 4096;
            for (0..2048) |_| _ = tio.write_fn(tio.ctx, &data) catch |err| {
                end.err = err;
                break;
            };
            @atomicStore(i64, &end.ms, testMonoMs() - t0, .release);
        }
    };
    var wrote = TestConn.Ended{};
    var read = TestConn.Ended{};
    const reader = try std.Thread.spawn(.{}, TestConn.readToEnd, .{ &conn, &read });
    const writer = try std.Thread.spawn(.{}, Writer.run, .{ conn.tio, &wrote });
    const write_ms = TestConn.ended(&wrote, 5_000);
    const read_ms = TestConn.ended(&read, 2_000);
    _ = std.c.shutdown(conn.fds[0], 2);
    writer.join();
    reader.join();
    std.debug.print("a write nobody reads ended after {?d} ms, the read after {?d} ms\n", .{ write_ms, read_ms });
    try std.testing.expect(write_ms != null and write_ms.? >= 900);
    try std.testing.expectEqual(@as(?anyerror, error.TlsWriteFailed), wrote.err);
    try std.testing.expect(read_ms != null);
}

// CANARY: REQ=REQ-AUDIT-SI3-GRPC-ADMISSION; FEATURE="GrpcTransport"; ASPECT=LoginDeadline; STATUS=TESTED; TEST=test-grpc-raw-io; OWNER=transport; UPDATED=2026-12-22
test "tls: traffic does not extend the login deadline, a login ends it" {
    if (comptime !has_openssl) return error.SkipZigTest;
    const c = ssl_impl.c;
    for ([_]bool{ false, true }) |logs_in| {
        var conn = try TestConn.init(.{ .login_timeout_ms = 1000 });
        defer conn.deinit();
        // A whole frame: the GOAWAY goes between frames.
        const settings = [_]u8{ 0, 0, 0, 4, 0, 0, 0, 0, 0 };
        _ = try conn.tio.write_fn(conn.tio.ctx, &settings);
        if (logs_in) loggedIn(conn.tio);
        var out = TestConn.Ended{};
        const flood = try std.Thread.spawn(.{}, TestConn.floodData, .{&conn});
        const reader = try std.Thread.spawn(.{}, TestConn.readToEnd, .{ &conn, &out });
        const took = TestConn.ended(&out, 3_000);
        conn.stop.store(true, .release);
        flood.join();
        var buf: [64]u8 = undefined;
        const n = c.SSL_read(conn.ssl, &buf, buf.len);
        const m = c.SSL_read(conn.ssl, &buf, buf.len);
        _ = std.c.shutdown(conn.fds[0], 2);
        reader.join();
        std.debug.print("login deadline, {s}: the read ended after {?d} ms\n", .{ if (logs_in) "logged in" else "not logged in", took });
        if (logs_in) {
            try std.testing.expectEqual(@as(?i64, null), took);
            continue;
        }
        try std.testing.expect(took != null and took.? >= 500);
        // An end, not an error, after a GOAWAY without one.
        try std.testing.expectEqual(@as(?anyerror, null), out.err);
        try std.testing.expectEqual(@as(c_int, settings.len), n);
        try std.testing.expect(m >= 25);
        try std.testing.expectEqualSlices(u8, &.{ 0, 0, 16, 7, 0, 0, 0, 0, 0, 0x7f, 0xff, 0xff, 0xff, 0, 0, 0, 0 }, buf[0..17]);
    }
}

// CANARY: REQ=REQ-AUDIT-LOGIN-CEILING; FEATURE="GrpcTransport"; ASPECT=BytesBeforeLogin; STATUS=TESTED; TEST=test-grpc-raw-io; OWNER=transport; UPDATED=2026-12-24
test "tls: a client is read up to a limit before its login, and in full after it" {
    if (comptime !has_openssl) return error.SkipZigTest;
    const io = std.Io.Threaded.global_single_threaded.io();
    const limit = 100_000;
    const Reader = struct {
        fn run(tio: TlsIo, got: *std.atomic.Value(usize), out: *TestConn.Ended) void {
            var buf: [4096]u8 = undefined;
            while (true) {
                const n = tio.read_fn(tio.ctx, &buf) catch break;
                if (n == 0) break;
                _ = got.fetchAdd(n, .release);
            }
            @atomicStore(i64, &out.ms, testMonoMs(), .release);
        }
    };
    for ([_]bool{ true, false }) |logs_in| {
        var conn = try TestConn.init(.{ .max_bytes_before_login = limit });
        defer conn.deinit();
        _ = try conn.tio.write_fn(conn.tio.ctx, "s");
        var got = std.atomic.Value(usize).init(0);
        var out = TestConn.Ended{};
        const flood = try std.Thread.spawn(.{}, TestConn.floodData, .{&conn});
        const reader = try std.Thread.spawn(.{}, Reader.run, .{ conn.tio, &got, &out });
        const until = testMonoMs() + 10_000;
        while (got.load(.acquire) < limit and testMonoMs() < until) io.sleep(.fromMilliseconds(5), .awake) catch {};
        io.sleep(.fromMilliseconds(300), .awake) catch {};
        const before = got.load(.acquire);
        if (logs_in) loggedIn(conn.tio);
        while (logs_in and got.load(.acquire) < 4 * limit and testMonoMs() < until) io.sleep(.fromMilliseconds(5), .awake) catch {};
        const after = got.load(.acquire);
        conn.stop.store(true, .release);
        flood.join();
        // grpc-zig ends a connection like this; a held read must see it.
        _ = std.c.shutdown(conn.server().fd, 2);
        const over = TestConn.ended(&out, 2_000);
        reader.join();
        try std.testing.expectEqual(@as(usize, limit), before);
        if (logs_in) try std.testing.expect(after >= 4 * limit) else try std.testing.expectEqual(before, after);
        try std.testing.expect(over != null);
    }
}

// Measures, and checks only that every byte arrives: the figure depends on the
// machine and its load. To compare two versions, alternate them in one run:
// `sendPending`'s reset took 256 MiB from a median of 79 ms to 75 (20 runs of
// each), while separate runs of the same code differed by more than twice.
test "tls: write throughput" {
    if (comptime !has_openssl) return error.SkipZigTest;
    const c = ssl_impl.c;
    const total: usize = 256 << 20;
    const Writer = struct {
        fn run(tio: TlsIo, end: *TestConn.Ended) void {
            const t0 = testMonoMs();
            const data = [_]u8{'s'} ** (16 * 1024);
            for (0..total / data.len) |_| _ = tio.write_fn(tio.ctx, &data) catch |err| {
                end.err = err;
                break;
            };
            @atomicStore(i64, &end.ms, testMonoMs() - t0, .release);
        }
    };
    var best: i64 = std.math.maxInt(i64);
    for (0..10) |_| {
        var conn = try TestConn.init(.{});
        defer conn.deinit();
        loggedIn(conn.tio);
        var wrote = TestConn.Ended{};
        const writer = try std.Thread.spawn(.{}, Writer.run, .{ conn.tio, &wrote });
        var got: usize = 0;
        var buf: [64 * 1024]u8 = undefined;
        while (got < total) {
            c.ERR_clear_error();
            const n = c.SSL_read(conn.ssl, &buf, buf.len);
            if (n > 0) {
                got += @intCast(n);
                continue;
            }
            if (c.SSL_get_error(conn.ssl, n) != c.SSL_ERROR_WANT_READ) break;
            var fds = [_]std.posix.pollfd{.{ .fd = conn.fds[0], .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&fds, 5_000) == 0) break;
        }
        _ = std.c.shutdown(conn.fds[0], 2);
        writer.join();
        try std.testing.expectEqual(total, got);
        try std.testing.expectEqual(@as(?anyerror, null), wrote.err);
        best = @min(best, wrote.ms);
    }
    std.debug.print("tls write: {d} MiB in {d} ms (best of 10)\n", .{ total >> 20, best });
}

test {
    _ = peer_conn_limit;
}
