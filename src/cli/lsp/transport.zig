// Module implementation
// LSP transport layer using Content-Length headers over stdio
// Spec: specs/lsp/language-server-protocol/_specifications/base/0.9/specification.md

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const framer_mod = @import("framer.zig");

// Import Windows-specific types when needed
const windows = if (builtin.os.tag == .windows) std.os.windows else struct {};

pub const TransportError = error{
    InvalidHeader,
    MissingContentLength,
    InvalidContentLength,
    ReadFailed,
    WriteFailed,
    EndOfStream,
    StdioUnavailable,
};

// CANARY: REQ=REQ-LSP-SEC-001; FEATURE="ContentLengthCap"; ASPECT=DoSGuard; STATUS=TESTED; OWNER=lsp; UPDATED=2026-05-06
// LSP-SEC-001: Maximum LSP message size. The JSON-RPC framing layer rejects
// any Content-Length header above this value before allocating the body
// buffer. This bounds the worst-case memory request from a malicious or
// misbehaving client to 16 MiB (well above any realistic LSP payload).
pub const MAX_LSP_MESSAGE: usize = 16 * 1024 * 1024;

/// Parse a Content-Length header value, applying the LSP-SEC-001 cap.
/// Returns `TransportError.InvalidContentLength` for non-numeric input or
/// values strictly greater than `MAX_LSP_MESSAGE`.
pub fn parseContentLength(value: []const u8) TransportError!usize {
    const parsed = std.fmt.parseInt(usize, value, 10) catch {
        return TransportError.InvalidContentLength;
    };
    if (parsed > MAX_LSP_MESSAGE) {
        return TransportError.InvalidContentLength;
    }
    return parsed;
}

// CANARY: REQ=REQ-QUALITY-GAP-406-003; FEATURE="SafeStdioHandles"; ASPECT=ErrorHandling; STATUS=TESTED; OWNER=quality; UPDATED=2026-01-30
// Cross-platform file handle helpers with proper error handling
fn getStdinHandle() TransportError!std.Io.File.Handle {
    if (builtin.os.tag == .windows) {
        const handle = windows.GetStdHandle(windows.STD_INPUT_HANDLE) catch return error.StdioUnavailable;
        if (handle == windows.INVALID_HANDLE_VALUE) return error.StdioUnavailable;
        return handle;
    } else {
        return std.posix.STDIN_FILENO;
    }
}

fn getStdoutHandle() TransportError!std.Io.File.Handle {
    if (builtin.os.tag == .windows) {
        const handle = windows.GetStdHandle(windows.STD_OUTPUT_HANDLE) catch return error.StdioUnavailable;
        if (handle == windows.INVALID_HANDLE_VALUE) return error.StdioUnavailable;
        return handle;
    } else {
        return std.posix.STDOUT_FILENO;
    }
}

fn getStderrHandle() TransportError!std.Io.File.Handle {
    if (builtin.os.tag == .windows) {
        const handle = windows.GetStdHandle(windows.STD_ERROR_HANDLE) catch return error.StdioUnavailable;
        if (handle == windows.INVALID_HANDLE_VALUE) return error.StdioUnavailable;
        return handle;
    } else {
        return 2;
    }
}

/// Task 25: `Transport` is now a tagged union so Task 26 can plug in a
/// TCP variant for the embedded `geode serve` LSP listener. The stdio
/// behavior is byte-for-byte identical to the previous concrete-struct
/// implementation — every field and method just lives on
/// `StdioTransport` now.
pub const Transport = union(enum) {
    stdio: StdioTransport,
    tcp: TcpTransport,
    noop: NoopTransport,

    pub fn initStdio(allocator: Allocator) TransportError!Transport {
        return .{ .stdio = try StdioTransport.init(allocator) };
    }

    /// Task 26: wrap an already-connected `std.Io.net.Stream` in the
    /// Transport union. The caller owns the socket lifecycle until
    /// `deinit` runs (we close on deinit). `io` is the same Io vtable
    /// the listener / connector used so reads/writes use the same
    /// scheduler. `framing` is byte-for-byte identical to the stdio
    /// path — Content-Length headers honoring the
    /// `MAX_LSP_MESSAGE` cap.
    pub fn initTcp(allocator: Allocator, io: std.Io, stream: std.Io.net.Stream) TransportError!Transport {
        return .{ .tcp = try TcpTransport.init(allocator, io, stream) };
    }

    /// Test-only: a transport that discards every write and returns
    /// `EndOfStream` on every read. Lets unit tests drive
    /// `Server.handleMessage` without polluting real stdout — which
    /// matters specifically under `zig build test --listen=-`, where
    /// the binary's stdout IS the test runner protocol pipe and any
    /// stray byte corrupts the framing and deadlocks the runner. See
    /// `server_auth_test.zig` for the call site.
    pub fn initNoop(allocator: Allocator) Transport {
        return .{ .noop = NoopTransport.init(allocator) };
    }

    /// GAP-0816: Noop transport that records the most recent written frame so
    /// a test can assert on the exact JSON-RPC response body the server emits
    /// (e.g. a -32800 RequestCancelled error). `deinit` frees the buffer.
    pub fn initNoopCapturing(allocator: Allocator) Transport {
        return .{ .noop = NoopTransport.initCapturing(allocator) };
    }

    pub fn deinit(self: *Transport) void {
        switch (self.*) {
            .stdio => |*s| if (@hasDecl(StdioTransport, "deinit")) s.deinit(),
            .tcp => |*t| t.deinit(),
            .noop => |*n| n.deinit(),
        }
    }

    pub fn readMessage(self: *Transport) ![]const u8 {
        return switch (self.*) {
            .stdio => |*s| s.readMessage(),
            .tcp => |*t| t.readMessage(),
            .noop => |*n| n.readMessage(),
        };
    }

    pub fn writeMessage(self: *Transport, msg: []const u8) !void {
        return switch (self.*) {
            .stdio => |*s| s.writeMessage(msg),
            .tcp => |*t| t.writeMessage(msg),
            .noop => |*n| n.writeMessage(msg),
        };
    }

    pub fn logMessage(self: *Transport, level: []const u8, msg: []const u8) void {
        switch (self.*) {
            .stdio => |*s| s.logMessage(level, msg),
            .tcp => |*t| t.logMessage(level, msg),
            .noop => |*n| n.logMessage(level, msg),
        }
    }
};

pub const StdioTransport = struct {
    allocator: Allocator,
    stdin: std.Io.File,
    stdout: std.Io.File,
    stderr: std.Io.File,
    io: std.Io,
    /// GAP-0344: persistent framer state. The original implementation
    /// stack-allocated a fresh `Framer` on every `readMessage` call,
    /// silently discarding any bytes already pulled into the framer's
    /// 4 KiB look-ahead buffer that belonged to the *next* message. When
    /// a client pipelined multiple frames in one write (initialize +
    /// initialized + didOpen + completion is the canonical sequence),
    /// the second-and-later messages were lost and the read loop blocked
    /// forever waiting for already-delivered bytes. Lazily initialised
    /// in `readMessage` because the framer's `read_ctx` must point at
    /// the *final* address of this StdioTransport, which is only known
    /// after the value is moved into its owning Server / Transport
    /// union.
    framer: framer_mod.Framer = .{
        .read_fn = readStreamingAdapter,
        .read_ctx = undefined,
    },
    framer_bound: bool = false,

    pub fn init(allocator: Allocator) TransportError!StdioTransport {
        return .{
            .allocator = allocator,
            .stdin = std.Io.File{ .handle = try getStdinHandle(), .flags = .{ .nonblocking = false } },
            .stdout = std.Io.File{ .handle = try getStdoutHandle(), .flags = .{ .nonblocking = false } },
            .stderr = std.Io.File{ .handle = try getStderrHandle(), .flags = .{ .nonblocking = false } },
            .io = std.Io.Threaded.global_single_threaded.io(),
        };
    }

    /// F-04: ReadFn adapter — bridges the framer's single-buffer
    /// callback signature to std.Io.File.readStreaming's multi-buffer
    /// signature. The framer hands us a destination slice; we forward
    /// it as a single-element [][]u8 vector.
    fn readStreamingAdapter(ctx: *anyopaque, dest: []u8) framer_mod.FramerError!usize {
        const self: *StdioTransport = @ptrCast(@alignCast(ctx));
        const n = self.stdin.readStreaming(self.io, &.{dest}) catch {
            return framer_mod.FramerError.ReadFailed;
        };
        return n;
    }

    pub fn readMessage(self: *StdioTransport) ![]const u8 {
        // GAP-0344: bind the framer's context pointer the first time we
        // read — at this moment `self` is at its final address.
        if (!self.framer_bound) {
            self.framer.read_ctx = self;
            self.framer_bound = true;
        }
        const body = self.framer.readMessage(MAX_LSP_MESSAGE, self.allocator) catch |err| switch (err) {
            framer_mod.FramerError.EndOfStream => return TransportError.EndOfStream,
            framer_mod.FramerError.MissingContentLength => return TransportError.MissingContentLength,
            framer_mod.FramerError.InvalidContentLength => return TransportError.InvalidContentLength,
            framer_mod.FramerError.InvalidHeader => return TransportError.InvalidHeader,
            framer_mod.FramerError.ReadFailed => return TransportError.ReadFailed,
            framer_mod.FramerError.OutOfMemory => return error.OutOfMemory,
        };
        return body;
    }

    pub fn writeMessage(self: *StdioTransport, message: []const u8) !void {
        // Write headers
        const header = try std.fmt.allocPrint(
            self.allocator,
            "Content-Length: {d}\r\n\r\n",
            .{message.len},
        );
        defer self.allocator.free(header);

        try self.stdout.writeStreamingAll(self.io, header);
        try self.stdout.writeStreamingAll(self.io, message);
    }

    pub fn logMessage(self: *StdioTransport, level: []const u8, message: []const u8) void {
        const msg = std.fmt.allocPrint(self.allocator, "[{s}] {s}\n", .{ level, message }) catch return;
        defer self.allocator.free(msg);
        self.stderr.writeStreamingAll(self.io, msg) catch {};
    }
};

/// Task 26: TCP-backed LSP transport. Same Content-Length framing as the
/// stdio path; only the underlying byte source changes from a stdio
/// FD pair to a single full-duplex `std.Io.net.Stream`. Used by the
/// `geode lsp --listen tcp://…` entry point (Task 27) and the embedded
/// LSP listener inside `geode serve` (Task 28). The `MAX_LSP_MESSAGE`
/// cap is honored exactly as in stdio — the framer rejects oversize
/// Content-Length headers before allocating a body buffer.
pub const TcpTransport = struct {
    allocator: Allocator,
    io: std.Io,
    stream: std.Io.net.Stream,
    /// GAP-0344: persistent framer state. See StdioTransport.framer for
    /// the full rationale — short version: pipelined messages were lost
    /// when the framer's 4 KiB look-ahead buffer was rebuilt every
    /// readMessage call.
    framer: framer_mod.Framer = .{
        .read_fn = readAdapter,
        .read_ctx = undefined,
    },
    framer_bound: bool = false,
    /// SI-7: less until the session has logged in.
    max_message: usize = MAX_LSP_MESSAGE,

    pub fn init(allocator: Allocator, io: std.Io, stream: std.Io.net.Stream) TransportError!TcpTransport {
        return .{ .allocator = allocator, .io = io, .stream = stream };
    }

    pub fn deinit(self: *TcpTransport) void {
        self.stream.close(self.io);
    }

    /// Framer adapter — Zig 0.16 has no `std.net.Stream.read(dest)`;
    /// the canonical socket-read path goes through
    /// `io.vtable.netRead(..., handle, [][]u8)`. We pass the framer's
    /// single-buffer destination as a one-element iovec so the framer's
    /// 4 KiB read-ahead semantics are identical to the stdio path
    /// (which uses `std.Io.File.readStreaming`'s identically-shaped
    /// multi-buffer signature).
    fn readAdapter(ctx: *anyopaque, dest: []u8) framer_mod.FramerError!usize {
        const self: *TcpTransport = @ptrCast(@alignCast(ctx));
        var data: [1][]u8 = .{dest};
        const n = self.io.vtable.netRead(self.io.userdata, self.stream.socket.handle, &data) catch {
            return framer_mod.FramerError.ReadFailed;
        };
        return n;
    }

    pub fn readMessage(self: *TcpTransport) ![]const u8 {
        // GAP-0344: bind the framer's context pointer the first time we
        // read — at this moment `self` is at its final address.
        if (!self.framer_bound) {
            self.framer.read_ctx = self;
            self.framer_bound = true;
        }
        return self.framer.readMessage(self.max_message, self.allocator) catch |e| switch (e) {
            framer_mod.FramerError.EndOfStream => return TransportError.EndOfStream,
            framer_mod.FramerError.MissingContentLength => return TransportError.MissingContentLength,
            framer_mod.FramerError.InvalidContentLength => return TransportError.InvalidContentLength,
            framer_mod.FramerError.InvalidHeader => return TransportError.InvalidHeader,
            framer_mod.FramerError.ReadFailed => return TransportError.ReadFailed,
            framer_mod.FramerError.OutOfMemory => return error.OutOfMemory,
        };
    }

    pub fn writeMessage(self: *TcpTransport, message: []const u8) !void {
        const header = try std.fmt.allocPrint(
            self.allocator,
            "Content-Length: {d}\r\n\r\n",
            .{message.len},
        );
        defer self.allocator.free(header);

        // std.Io.net.Stream has no `writeAll` convenience method — the
        // canonical full-write path is the buffered `Writer` interface.
        // We use a stack buffer just large enough to hold the LSP header
        // plus a small body; the buffer is flushed inside `writeAll`
        // when the framer demands progress, so the 1 KiB cap does not
        // bound message size.
        var write_buf: [1024]u8 = undefined;
        var w = self.stream.writer(self.io, &write_buf);
        try w.interface.writeAll(header);
        try w.interface.writeAll(message);
        try w.interface.flush();
    }

    pub fn logMessage(_: *TcpTransport, _: []const u8, _: []const u8) void {
        // TCP transport: no separate stderr channel. LSP clients
        // already receive structured diagnostics over the JSON-RPC
        // channel; silently dropping plain log lines is the
        // spec-compliant choice (vs. polluting the protocol stream).
    }
};

/// Test-only transport that discards every write and returns
/// `EndOfStream` on every read. Used by tests that exercise
/// `Server.handleMessage` end-to-end without touching the process's
/// real stdout. Under `zig build test --listen=-` the test binary's
/// stdout is the test-runner protocol pipe; an LSP test writing a
/// Content-Length response there corrupts the framing and deadlocks
/// the runner (zig polls for protocol messages it will never see,
/// child blocks on stdin for instructions it can no longer parse).
pub const NoopTransport = struct {
    allocator: Allocator,
    /// GAP-0816: optional capture buffer for the last frame written. Off by
    /// default (`init`) so the historical "drop on the floor" behavior is
    /// unchanged for every existing caller. `initCapturing` turns it on so a
    /// test can inspect the exact JSON-RPC response the server emitted
    /// (e.g. assert a `$/cancelRequest`-cancelled request answers with
    /// error code -32800). The buffer is owned by the transport and freed in
    /// `deinit`; each `writeMessage` overwrites it with the newest frame.
    capture: ?std.ArrayList(u8) = null,

    pub fn init(allocator: Allocator) NoopTransport {
        return .{ .allocator = allocator };
    }

    /// GAP-0816: construct a Noop transport that records the most recent
    /// written frame into `capture`, so tests can assert on response content
    /// without a live socket. The recorded frame is the raw JSON-RPC body
    /// (no Content-Length header — `writeMessage` receives the body only).
    pub fn initCapturing(allocator: Allocator) NoopTransport {
        return .{ .allocator = allocator, .capture = std.ArrayList(u8).empty };
    }

    pub fn deinit(self: *NoopTransport) void {
        if (self.capture) |*buf| buf.deinit(self.allocator);
    }

    pub fn readMessage(_: *NoopTransport) TransportError![]const u8 {
        return TransportError.EndOfStream;
    }

    pub fn writeMessage(self: *NoopTransport, msg: []const u8) TransportError!void {
        // Drop the message on the floor unless capture is enabled. Tests that
        // need to inspect the response either reach into Server state directly
        // (see `server_auth_test.zig`) or use `initCapturing` + `lastMessage`.
        if (self.capture) |*buf| {
            buf.clearRetainingCapacity();
            buf.appendSlice(self.allocator, msg) catch return TransportError.WriteFailed;
        }
    }

    /// GAP-0816: the most recent frame written, or null when capture is off
    /// or nothing has been written yet. Borrows the transport's buffer.
    pub fn lastMessage(self: *const NoopTransport) ?[]const u8 {
        const buf = self.capture orelse return null;
        if (buf.items.len == 0) return null;
        return buf.items;
    }

    pub fn logMessage(_: *NoopTransport, _: []const u8, _: []const u8) void {
        // Drop log lines on the floor.
    }
};
