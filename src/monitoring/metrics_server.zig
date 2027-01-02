const std = @import("std");

// Zig 0.16 compat: std.process.getEnvVarOwned was removed.
fn getEnvVarOwned(allocator: std.mem.Allocator, name: []const u8) error{ EnvironmentVariableNotFound, OutOfMemory }![]u8 {
    const name_z = allocator.dupeZ(u8, name) catch return error.OutOfMemory;
    defer allocator.free(name_z);
    const ptr = std.c.getenv(name_z) orelse return error.EnvironmentVariableNotFound;
    return allocator.dupe(u8, std.mem.span(ptr));
}

const Allocator = std.mem.Allocator;
const posix = std.posix;
const prometheus = @import("prometheus.zig");
const pooled = @import("transport/thread_pool");

pub const RuntimeSnapshotCallback = *const fn (allocator: Allocator, ctx: *anyopaque) anyerror![]u8;

var g_runtime_snapshot_mu: std.Io.Mutex = std.Io.Mutex.init;
var g_runtime_snapshot_callback: ?RuntimeSnapshotCallback = null;
var g_runtime_snapshot_ctx: ?*anyopaque = null;

// CANARY: REQ=REQ-QUIC-HC-172; FEATURE="High-Concurrency Diagnostics"; ASPECT=RuntimeMetricsScrape; STATUS=IMPL; TEST=test_metrics_server_lifecycle; OWNER=monitoring; UPDATED=2026-05-29
//
// The QUIC high-concurrency ceiling work uses the lightweight
// runtime_metrics registry for transport and storage counters. Expose an
// optional append hook so /metrics can include those counters without making
// this monitoring module depend on the server module or duplicating the
// registry singleton.
pub fn setRuntimeSnapshotCallback(callback: ?RuntimeSnapshotCallback, ctx: ?*anyopaque) void {
    const io = std.Io.Threaded.global_single_threaded.io();
    g_runtime_snapshot_mu.lockUncancelable(io);
    defer g_runtime_snapshot_mu.unlock(io);
    g_runtime_snapshot_callback = callback;
    g_runtime_snapshot_ctx = ctx;
}

// CANARY: REQ=REQ-PROMETHEUS-WIRE-001; FEATURE="Prometheus Metrics Endpoint"; ASPECT=HTTPServer; STATUS=TESTED; TEST=geodetestlab/specs/gap_0166_prometheus_metrics.yml; OWNER=monitoring; UPDATED=2026-04-16
// GAP-0166 / GitLab #749: Wire Prometheus metrics exporter to a real HTTP
// listener at /metrics, with a /health probe and a catch-all 404. This file
// intentionally implements the minimum viable HTTP/1.0-style responder — no
// keep-alive, no body parsing, no chunked encoding. Prometheus scrapers only
// need GET /metrics with a plain-text body every ~15s.

/// Connections held at once; one more replaces the oldest still sending its
/// request.
const max_clients = 64;
/// From accept to the last byte of the answer.
const request_deadline_ns = 10 * std.time.ns_per_s;
const text_plain = "text/plain; charset=utf-8";

fn monoNs() u64 {
    var ts: posix.timespec = .{ .sec = 0, .nsec = 0 };
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn pause() void {
    // error-policy: A — a pause cut short: the caller tries again.
    std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(50), .awake) catch {};
}

fn setNonBlocking(fd: posix.fd_t) !void {
    const flags = std.c.fcntl(fd, posix.F.GETFL);
    if (flags < 0) return error.FcntlFailed;
    const nonblock: c_int = @bitCast(posix.O{ .NONBLOCK = true });
    if (std.c.fcntl(fd, posix.F.SETFL, flags | nonblock) < 0) return error.FcntlFailed;
}

fn evictOldest(clients: *std.ArrayList(*Client)) void {
    const victim = for (clients.items, 0..) |client, i| {
        if (!client.answered) break i;
    } else 0;
    clients.items[victim].destroy();
    _ = clients.orderedRemove(victim);
}

/// One connection: its request as far as it has arrived, then its answer.
const Client = struct {
    allocator: Allocator,
    fd: posix.fd_t,
    deadline_ns: u64,
    request: [8192]u8 = undefined,
    request_len: usize = 0,
    answered: bool = false,
    answer: std.ArrayList(u8) = .empty,
    sent: usize = 0,

    /// Takes `fd` over, unless it fails.
    fn create(allocator: Allocator, fd: posix.fd_t) !*Client {
        try setNonBlocking(fd);
        if (std.c.fcntl(fd, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC)) < 0) return error.FcntlFailed;
        const client = try allocator.create(Client);
        client.* = .{ .allocator = allocator, .fd = fd, .deadline_ns = monoNs() + request_deadline_ns };
        return client;
    }

    fn destroy(self: *Client) void {
        _ = std.c.close(self.fd);
        self.answer.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Read once; whether the request is complete: its blank line, the end
    /// of the stream, or as much as the buffer holds.
    fn receive(self: *Client) !bool {
        const room = self.request[self.request_len..];
        const n = std.c.recv(self.fd, room.ptr, room.len, 0);
        if (n < 0) return switch (posix.errno(n)) {
            .AGAIN, .INTR => false,
            else => error.ReceiveFailed,
        };
        if (n == 0) return true;
        self.request_len += @intCast(n);
        const got = self.request[0..self.request_len];
        return got.len == self.request.len or
            std.mem.indexOf(u8, got, "\n\r\n") != null or std.mem.indexOf(u8, got, "\n\n") != null;
    }

    /// Send what the socket takes; whether that was the last of it.
    fn send(self: *Client) !bool {
        while (self.sent < self.answer.items.len) {
            const rest = self.answer.items[self.sent..];
            const n = std.c.send(self.fd, rest.ptr, rest.len, posix.MSG.NOSIGNAL);
            if (n < 0) switch (posix.errno(n)) {
                .AGAIN => return false,
                .INTR => continue,
                else => return error.SendFailed,
            };
            self.sent += @intCast(n);
        }
        return true;
    }

    fn respond(self: *Client, status: []const u8, content_type: []const u8, body: []const u8) !void {
        try self.answer.print(self.allocator, "HTTP/1.1 {s}\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status, content_type, body.len, body });
    }
};

/// MetricsServer provides an HTTP endpoint for Prometheus metrics scraping.
pub const MetricsServer = struct {
    allocator: Allocator,
    collector: *prometheus.MetricsCollector,
    port: u16,
    /// Io backend used for all socket operations. Owned by this struct and
    /// torn down in `stop()`. Pattern mirrors `src/tools/cert_gen.zig:17-18`
    /// — we must NOT use `std.Io.Threaded.global_single_threaded` because
    /// that ships with `.allocator = .failing` in 0.16 and OOMs inside the
    /// net vtable.
    threaded: ?std.Io.Threaded,
    server: ?std.Io.net.Server,
    running: std.atomic.Value(bool),
    /// Accept-loop thread handle. `start()` spawns, `stop()` joins.
    accept_thread: ?std.Thread,
    /// Legacy field kept for ABI stability with callers constructing via
    /// `init`; unused now that we spawn a bare `std.Thread` instead of
    /// routing through the shared thread pool.
    accept_pool: ?*pooled.ThreadPool,

    pub fn init(allocator: Allocator, collector: *prometheus.MetricsCollector, port: u16) MetricsServer {
        return .{
            .allocator = allocator,
            .collector = collector,
            .port = port,
            .threaded = null,
            .server = null,
            .running = std.atomic.Value(bool).init(false),
            .accept_thread = null,
            .accept_pool = null,
        };
    }

    pub fn deinit(self: *MetricsServer) void {
        self.stop();
    }

    /// Start the metrics HTTP server.
    /// SECURITY (S10): Binds to 127.0.0.1 by default to prevent unauthenticated
    /// metrics scraping from the network. Override with GEODE_METRICS_BIND env
    /// var (e.g. "0.0.0.0" to restore the old behavior behind a firewall).
    pub fn start(self: *MetricsServer) !void {
        // Reset idempotent state — a prior stop() may have left stale handles.
        if (self.accept_thread != null or self.server != null or self.threaded != null) {
            self.stop();
        }

        const bytes = resolveMetricsBindAddress();
        var ip_buf: [16]u8 = undefined;
        const ip_str = try std.fmt.bufPrint(&ip_buf, "{d}.{d}.{d}.{d}", .{ bytes[0], bytes[1], bytes[2], bytes[3] });

        const addr = try std.Io.net.IpAddress.parseIp4(ip_str, self.port);

        // Local Threaded backend. `smp_allocator` is the governance-approved
        // choice here (page_allocator is forbidden in src/).
        self.threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
        errdefer {
            if (self.threaded) |*t| t.deinit();
            self.threaded = null;
        }

        const io = self.threaded.?.io();

        self.server = std.Io.net.IpAddress.listen(&addr, io, .{ .reuse_address = true }) catch |err| {
            return err;
        };
        errdefer {
            if (self.server) |*s| s.deinit(io);
            self.server = null;
        }

        self.running.store(true, .release);

        self.accept_thread = std.Thread.spawn(.{}, runAcceptLoop, .{self}) catch |err| {
            self.running.store(false, .release);
            return err;
        };
    }

    /// Stop the metrics HTTP server: wake the accept loop, join it, close
    /// the listener.
    pub fn stop(self: *MetricsServer) void {
        const should_wake_accept = self.server != null;
        self.running.store(false, .release);
        if (should_wake_accept) wakeAcceptLoop(self.port);

        if (self.accept_thread) |thread| {
            thread.join();
            self.accept_thread = null;
        }

        // Closed only once the thread that polls it is gone.
        if (self.server) |*s| {
            if (self.threaded) |*t| {
                s.deinit(t.io());
            }
            self.server = null;
        }

        if (self.threaded) |*t| {
            t.deinit();
            self.threaded = null;
        }

        // Legacy pool field is never populated anymore, but defensively drain
        // it in case a future caller wires it up.
        if (self.accept_pool) |pool| {
            pool.deinit();
            self.accept_pool = null;
        }
    }

    /// Build the answer to the request in `client.request` into `client.answer`.
    fn answerRequest(self: *MetricsServer, client: *Client) !void {
        const request = client.request[0..client.request_len];
        const nl = std.mem.indexOfScalar(u8, request, '\n') orelse return client.respond("400 Bad Request", text_plain, "Bad Request\n");
        const line = std.mem.trimEnd(u8, request[0..nl], "\r\n");

        // Request line: `METHOD SP PATH SP HTTP/VERSION\r\n`.
        const sp1 = std.mem.indexOfScalar(u8, line, ' ') orelse return client.respond("400 Bad Request", text_plain, "Bad Request\n");
        const rest = line[sp1 + 1 ..];
        const sp2 = std.mem.indexOfScalar(u8, rest, ' ') orelse return client.respond("400 Bad Request", text_plain, "Bad Request\n");
        const path = rest[0..sp2];

        // Only GET is served; everything else → 404 per spec.
        if (!std.mem.eql(u8, line[0..sp1], "GET")) return client.respond("404 Not Found", text_plain, "Not Found\n");

        // Strip any query string for path matching.
        const path_only = if (std.mem.indexOfScalar(u8, path, '?')) |q| path[0..q] else path;

        if (std.mem.eql(u8, path_only, "/metrics")) return self.serveMetrics(client);
        if (std.mem.eql(u8, path_only, "/health")) return client.respond("200 OK", "application/json", "{\"status\":\"ok\"}");
        return client.respond("404 Not Found", text_plain, "Not Found\n");
    }

    /// Serve `GET /metrics` — Prometheus text exposition format 0.0.4.
    ///
    /// When the OTel MeterProvider is initialised, renders via the OTel
    /// Prometheus exporter AND appends the legacy MetricsCollector output so
    /// that pre-OTel metric names (geode_queries_total, geode_connections_active,
    /// etc.) remain visible for backward-compatible scrapers and test specs.
    /// Falls back to the legacy collector only when OTel rendering fails or
    /// the provider is not yet initialised.
    fn serveMetrics(self: *MetricsServer, client: *Client) !void {
        const io = self.threaded.?.io();
        const otel_resp = @import("otel_prometheus_responder");

        var body: std.Io.Writer.Allocating = try .initCapacity(self.allocator, 4096);
        defer body.deinit();

        if (otel_resp.isAvailable()) {
            otel_resp.renderInto(self.allocator, &body.writer) catch |err| {
                std.log.warn("OTel /metrics render failed, falling back to legacy collector: {s}", .{@errorName(err)});
                // Deinit the partially-written buffer and reinit so we don't
                // mix partial OTel output with the full legacy payload.
                // std.Io.Writer.Allocating has no clearRetainingCapacity, so
                // deinit+reinit is the safest reset pattern.
                body.deinit();
                body = try .initCapacity(self.allocator, 2048);
                try self.collector.exportMetrics(&body.writer);
            };
            // Append legacy metrics after OTel output for backward compatibility.
            // This ensures pre-OTel metric names (geode_queries_total,
            // geode_connections_active) are always present for scrapers and
            // test specs that pre-date the OTel migration. Prometheus scrapers
            // tolerate multiple metric families with distinct names in one payload.
            try self.collector.exportMetrics(&body.writer);
        } else {
            try self.collector.exportMetrics(&body.writer);
        }
        g_runtime_snapshot_mu.lockUncancelable(io);
        defer g_runtime_snapshot_mu.unlock(io);
        if (g_runtime_snapshot_callback) |callback| {
            if (g_runtime_snapshot_ctx) |ctx| {
                const runtime_body_opt: ?[]u8 = callback(self.allocator, ctx) catch |err| blk: {
                    std.log.warn("runtime /metrics snapshot failed: {s}", .{@errorName(err)});
                    break :blk null;
                };
                if (runtime_body_opt) |runtime_body| {
                    defer self.allocator.free(runtime_body);
                    if (runtime_body.len != 0) {
                        try body.writer.writeByte('\n');
                        try body.writer.writeAll(runtime_body);
                    }
                }
            }
        }
        return client.respond("200 OK", "text/plain; version=0.0.4", body.written());
    }

    // CANARY: REQ=REQ-AUDIT-SI6-METRICS-SLOW-CLIENTS; FEATURE="Prometheus Metrics Endpoint"; ASPECT=WholeRequestDeadline; STATUS=TESTED; TEST=tests/test_audit_transport.zig; OWNER=monitoring; UPDATED=2026-12-22
    /// Serve every connection from this one thread without blocking on any:
    /// a client that is slow to send its request or read its answer costs
    /// the others nothing, is closed at `request_deadline_ns`, and makes room
    /// for a new one when `max_clients` are open. Returns once `stop()`
    /// clears `running`.
    pub fn acceptLoop(self: *MetricsServer) void {
        const listen_fd = (self.server orelse return).socket.handle;
        setNonBlocking(listen_fd) catch |err| {
            std.log.err("metrics listener unusable: {s}", .{@errorName(err)});
            return;
        };
        // Oldest first.
        var client_buf: [max_clients]*Client = undefined;
        var clients = std.ArrayList(*Client).initBuffer(&client_buf);
        defer for (clients.items) |client| client.destroy();

        while (self.running.load(.acquire)) {
            var fds: [max_clients + 1]posix.pollfd = undefined;
            fds[0] = .{ .fd = listen_fd, .events = posix.POLL.IN, .revents = 0 };
            // Bounded, so that `stop()` never depends on its wake-up connect.
            var wait_ns: u64 = std.time.ns_per_s;
            const now = monoNs();
            for (clients.items, fds[1..][0..clients.items.len]) |client, *pfd| {
                pfd.* = .{ .fd = client.fd, .events = if (client.answered) posix.POLL.OUT else posix.POLL.IN, .revents = 0 };
                wait_ns = @min(wait_ns, client.deadline_ns -| now);
            }
            _ = posix.poll(fds[0 .. clients.items.len + 1], @intCast(wait_ns / std.time.ns_per_ms + 1)) catch pause();

            // Backwards, so that a removal moves only clients already served.
            var i = clients.items.len;
            while (i > 0) {
                i -= 1;
                const client = clients.items[i];
                const open = fds[i + 1].revents == 0 or self.advance(client);
                if (open and monoNs() < client.deadline_ns) continue;
                client.destroy();
                _ = clients.orderedRemove(i);
            }
            if (fds[0].revents != 0) self.acceptPending(listen_fd, &clients);
        }
    }

    fn acceptPending(self: *MetricsServer, listen_fd: posix.fd_t, clients: *std.ArrayList(*Client)) void {
        for (0..max_clients) |_| {
            const fd = std.c.accept(listen_fd, null, null);
            if (fd < 0) switch (posix.errno(fd)) {
                .INTR, .CONNABORTED => continue,
                .AGAIN => return,
                // Out of descriptors or memory: the connection stays queued.
                else => return pause(),
            };
            const client = Client.create(self.allocator, fd) catch {
                _ = std.c.close(fd);
                continue;
            };
            // A request usually arrives with its connection.
            if (!self.advance(client)) {
                client.destroy();
                continue;
            }
            if (clients.items.len == max_clients) evictOldest(clients);
            clients.appendAssumeCapacity(client);
        }
    }

    /// Read what `client` has sent and, once its request is in, send what it
    /// will take of the answer. False when the connection is done with.
    fn advance(self: *MetricsServer, client: *Client) bool {
        if (!client.answered) {
            const complete = client.receive() catch return false;
            if (!complete) return true;
            self.answerRequest(client) catch |err| {
                std.log.warn("metrics request failed: {s}", .{@errorName(err)});
                return false;
            };
            client.answered = true;
        }
        const sent_all = client.send() catch return false;
        return !sent_all;
    }

    fn runAcceptLoop(self: *MetricsServer) void {
        self.acceptLoop();
    }
};

fn wakeAcceptLoop(port: u16) void {
    // CANARY: REQ=REQ-QUIC-HC-172; FEATURE="High-Concurrency Diagnostics"; ASPECT=MetricsAcceptWake; STATUS=IMPL; TEST=test_metrics_server_lifecycle; OWNER=monitoring; UPDATED=2026-05-29
    //
    // Closing a listening socket from another thread does not reliably
    // interrupt a blocking accept4 on Linux after the endpoint has handled a
    // real scrape. A best-effort self-connect wakes acceptLoop so it observes
    // running=false and exits before stop() joins the thread.
    // Use the target's socket ABI. Raw Linux syscalls raise SIGSYS on macOS.
    const fd = std.c.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, std.posix.IPPROTO.TCP);
    if (fd < 0) return;
    defer _ = std.c.close(fd);
    if (std.c.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) < 0) return;

    const sa = std.posix.sockaddr.in{
        .family = std.posix.AF.INET,
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, 0x7F000001),
        .zero = .{0} ** 8,
    };
    _ = std.c.connect(fd, @ptrCast(&sa), @sizeOf(std.posix.sockaddr.in));
}

/// Resolve the metrics bind address from GEODE_METRICS_BIND env var,
/// defaulting to 127.0.0.1 (localhost only).
fn resolveMetricsBindAddress() [4]u8 {
    var gpa_alloc = std.heap.DebugAllocator(.{}){};
    defer _ = gpa_alloc.deinit();
    const alloc = gpa_alloc.allocator();
    const env_val = getEnvVarOwned(alloc, "GEODE_METRICS_BIND") catch null;
    defer if (env_val) |v| alloc.free(v);
    if (env_val) |val| {
        return parseIp4Addr(val) orelse .{ 127, 0, 0, 1 };
    }
    return .{ 127, 0, 0, 1 };
}

/// Parse a dotted-quad IPv4 string into a 4-byte array, or null on failure.
fn parseIp4Addr(s: []const u8) ?[4]u8 {
    var result: [4]u8 = undefined;
    var octet_idx: usize = 0;
    var seg_start: usize = 0;
    for (s, 0..) |c, i| {
        if (c == '.') {
            if (octet_idx >= 3) return null;
            result[octet_idx] = std.fmt.parseInt(u8, s[seg_start..i], 10) catch return null;
            octet_idx += 1;
            seg_start = i + 1;
        }
    }
    if (octet_idx != 3) return null;
    result[3] = std.fmt.parseInt(u8, s[seg_start..], 10) catch return null;
    return result;
}

// CANARY: REQ=REQ-PROMETHEUS-WIRE-002; FEATURE="Prometheus Metrics Endpoint"; ASPECT=GlobalCollector; STATUS=TESTED; TEST=geodetestlab/specs/gap_0166_prometheus_metrics.yml; OWNER=monitoring; UPDATED=2026-01-14
// Global metrics collector for the server
var g_metrics_collector: ?*prometheus.MetricsCollector = null;
var g_metrics_server: ?*MetricsServer = null;

/// Initialize global metrics with a collector and optional HTTP server
pub fn initGlobalMetrics(allocator: Allocator, port: ?u16) !*prometheus.MetricsCollector {
    if (g_metrics_collector != null) return g_metrics_collector.?;

    const collector = try allocator.create(prometheus.MetricsCollector);
    collector.* = try prometheus.MetricsCollector.init(allocator);
    g_metrics_collector = collector;

    // Start HTTP server if port specified
    if (port) |p| {
        const server = try allocator.create(MetricsServer);
        server.* = MetricsServer.init(allocator, collector, p);
        try server.start();
        g_metrics_server = server;
    }

    return collector;
}

/// Get the global metrics collector (may be null if not initialized)
pub fn getGlobalMetrics() ?*prometheus.MetricsCollector {
    return g_metrics_collector;
}

/// Shutdown global metrics
pub fn shutdownGlobalMetrics(allocator: Allocator) void {
    if (g_metrics_server) |server| {
        server.deinit();
        allocator.destroy(server);
        g_metrics_server = null;
    }
    if (g_metrics_collector) |collector| {
        collector.deinit();
        allocator.destroy(collector);
        g_metrics_collector = null;
    }
}

// Unit tests
test "MetricsServer initialization" {
    const allocator = std.testing.allocator;

    var collector = try prometheus.MetricsCollector.init(allocator);
    defer collector.deinit();

    var server = MetricsServer.init(allocator, &collector, 9091);
    defer server.deinit();

    // Just test initialization, not actual network operations
    try std.testing.expect(server.port == 9091);
    try std.testing.expect(server.running.load(.acquire) == false);
}
