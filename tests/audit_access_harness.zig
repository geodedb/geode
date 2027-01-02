//! Shared by tests/test_audit_access.zig and tests/test_audit_access_review.zig:
//! a real `geode serve` with QUIC, gRPC and LSP clients.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
pub const geode = @import("geode");
const geode_test_bin = @import("geode_test_bin");
pub const schema = @import("schema");
const protobuf = @import("protobuf");
pub const util = @import("proto_test_util.zig");
const test_ports = @import("test_ports.zig");
const scratch = @import("test_scratch.zig");

pub const gq = geode.grpc_query_transport;
pub const a = testing.allocator;
pub const pw0 = "First Horse Battery Staple 1222";
pub const pw = "Correct Horse Battery Staple 1222";
pub const pw2 = "Another Horse Battery Staple 1222";

pub const Tally = struct {
    failed: usize = 0,

    pub fn expect(self: *Tally, what: []const u8, got: []const u8, want: []const u8) void {
        if (std.mem.eql(u8, got, want)) return;
        self.failed += 1;
        std.debug.print("FAIL {s}: want {s}, got {s}\n", .{ what, want, got });
    }

    /// Takes `got` over.
    pub fn owned(self: *Tally, what: []const u8, got: []u8, want: []const u8) void {
        defer a.free(got);
        self.expect(what, got, want);
    }

    pub fn done(self: *const Tally) !void {
        if (self.failed != 0) return error.AccessChecksFailed;
    }
};

/// The servers that run now. A test that panics runs no `defer`; its server
/// outlived it (2026-12-22). SIGABRT, which every panic ends in, kills them.
const running_servers = struct {
    var pids: [16]std.atomic.Value(i32) = @splat(.init(0));

    fn add(pid: i32) void {
        const act = std.posix.Sigaction{ .handler = .{ .handler = &onAbort }, .mask = std.posix.sigemptyset(), .flags = std.posix.SA.RESETHAND };
        std.posix.sigaction(.ABRT, &act, null);
        for (&pids) |*slot| if (slot.cmpxchgStrong(0, pid, .acq_rel, .acquire) == null) return;
    }

    /// Before the pid is reaped: afterwards it can be another process's.
    fn remove(pid: i32) void {
        for (&pids) |*slot| _ = slot.cmpxchgStrong(pid, 0, .acq_rel, .acquire);
    }

    fn onAbort(_: std.posix.SIG) callconv(.c) void {
        for (&pids) |*slot| {
            const pid = slot.swap(0, .acq_rel);
            if (pid > 0) _ = std.c.kill(pid, .KILL);
        }
    }
};

pub const Server = struct {
    dir: scratch.ScratchDir,
    handle: util.ServerHandle,
    quic_addr: []u8,
    grpc_addr: []u8,
    data_dir: []u8,
    audit_path: []u8,
    lsp_port: u16,
    opts: Options,
    running: bool = false,

    pub const Options = struct {
        strict: bool = false,
        /// No admin password in the environment: the server generates one and
        /// requires it to be changed.
        generated_password: bool = false,
        /// More `NAME=value` pairs for its environment.
        env: []const []const u8 = &.{},
        /// More arguments for `geode serve`.
        args: []const []const u8 = &.{},
    };

    pub fn start(opts: Options) !Server {
        var dir = try scratch.ScratchDir.create("audit-access");
        errdefer dir.remove();
        const data_dir = try std.fs.path.join(a, &.{ dir.path(), "data" });
        errdefer a.free(data_dir);
        try std.Io.Dir.cwd().createDirPath(io(), data_dir);
        const audit_path = try std.fs.path.join(a, &.{ dir.path(), "audit.jsonl" });
        errdefer a.free(audit_path);
        const lsp_port = try test_ports.freeTcpPort();
        const quic_port = try test_ports.freeUdpPortExcept(&.{lsp_port});
        var grpc_port = try util.getRandomTcpPort();
        while (grpc_port == quic_port or grpc_port == lsp_port) grpc_port = try util.getRandomTcpPort();
        const quic_addr = try util.formatAddr(a, quic_port);
        errdefer a.free(quic_addr);
        const grpc_addr = try util.formatAddr(a, grpc_port);
        errdefer a.free(grpc_addr);

        var self = Server{ .dir = dir, .handle = undefined, .quic_addr = quic_addr, .grpc_addr = grpc_addr, .data_dir = data_dir, .audit_path = audit_path, .lsp_port = lsp_port, .opts = opts };
        try self.boot();
        return self;
    }

    fn boot(self: *Server) !void {
        const audit_env = try std.fmt.allocPrint(a, "GEODE_AUDIT_LOG_PATH={s}", .{self.audit_path});
        defer a.free(audit_env);
        var lsp_buf: [32]u8 = undefined;
        const lsp_env = try std.fmt.bufPrint(&lsp_buf, "GEODE_LSP_PORT={d}", .{self.lsp_port});
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(a);
        if (self.opts.generated_password) try argv.appendSlice(a, &.{ "/usr/bin/env", "-u", "GEODE_ADMIN_PASSWORD", "-u", "GEODE_DEFAULT_PASSWORD" });
        try argv.appendSlice(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", self.quic_addr, "--listen-grpc", self.grpc_addr, "--data-dir", self.data_dir });
        if (self.opts.strict) try argv.append(a, "--strict-tenancy");
        try argv.appendSlice(a, self.opts.args);
        const plaintext = util.TestEnv.grpcPlaintext();
        var env: std.ArrayList([]const u8) = .empty;
        defer env.deinit(a);
        try env.appendSlice(a, plaintext);
        try env.appendSlice(a, &.{ "GEODE_AUDIT_ENABLED=1", audit_env, lsp_env });
        try env.appendSlice(a, self.opts.env);

        self.handle = try util.spawnServer(a, argv.items, env.items);
        const pid = self.handle.child.id.?;
        running_servers.add(pid);
        errdefer {
            running_servers.remove(pid);
            self.handle.deinit();
        }
        util.waitForServerReady(a, self.quic_addr, 120_000) catch |err| {
            self.handle.reportStartupFailure(err);
            return err;
        };
        if (util.grpc_plaintext_served) try util.waitForGrpcServerReady(a, self.grpc_addr, 60_000);
        self.running = true;
    }

    /// Stop the server cleanly; `startAgain` runs it on the same data.
    pub fn stop(self: *Server) !void {
        self.running = false;
        if (self.handle.child.id) |pid| running_servers.remove(pid);
        if (self.handle.stopGracefully(60_000) != .exited) return error.ServerDidNotStop;
    }

    pub fn startAgain(self: *Server) !void {
        try self.boot();
    }

    /// The end of the server's log, for a test that fails because it died.
    pub fn printLog(self: *Server) void {
        const tail = self.handle.readLogTail(a, 12_000) catch return;
        defer a.free(tail);
        std.debug.print("server log:\n{s}\n", .{tail});
    }

    pub fn deinit(self: *Server) void {
        if (self.running) {
            if (self.handle.child.id) |pid| running_servers.remove(pid);
            self.handle.deinit();
        }
        self.dir.remove();
        a.free(self.quic_addr);
        a.free(self.grpc_addr);
        a.free(self.data_dir);
        a.free(self.audit_path);
    }
};

pub fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub fn cell(v: util.TestValue) ![]u8 {
    return switch (v) {
        .int => |i| std.fmt.allocPrint(a, "{d}", .{i}),
        .string => |s| a.dupe(u8, s),
        .bool => |b| std.fmt.allocPrint(a, "{}", .{b}),
        .null => a.dupe(u8, "null"),
        else => a.dupe(u8, "?"),
    };
}

/// "error:<SQLSTATE>", the first cell, or "none". `c` is a QUIC or a gRPC
/// client.
pub fn run(c: anytype, query: []const u8) ![]u8 {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 100);
    defer r.deinit(a);
    if (r.error_code) |code| return std.fmt.allocPrint(a, "error:{s}", .{code});
    if (r.rows.len == 0 or r.rows[0].len == 0) return a.dupe(u8, "none");
    return cell(r.rows[0][0]);
}

/// Like `run`, but only whether the statement was refused, and how.
pub fn status(c: anytype, query: []const u8) ![]u8 {
    const got = try run(c, query);
    if (std.mem.startsWith(u8, got, "error:")) return got;
    a.free(got);
    return a.dupe(u8, "ok");
}

pub fn must(c: anytype, query: []const u8) !void {
    const got = try status(c, query);
    defer a.free(got);
    if (!std.mem.eql(u8, got, "ok")) {
        std.debug.print("setup `{s}`: {s}\n", .{ query, got });
        return error.SetupFailed;
    }
}

/// null when HELLO is refused.
pub fn quicAs(srv: *const Server, user: []const u8, password: []const u8, tenant: ?[]const u8) !?util.QuicProtoClient {
    return quicOn(srv, user, password, null, tenant);
}

pub fn quic(srv: *const Server, user: []const u8, password: []const u8, tenant: ?[]const u8) !util.QuicProtoClient {
    return (try quicAs(srv, user, password, tenant)) orelse error.HelloRefused;
}

pub fn adminQuic(srv: *const Server) !util.QuicProtoClient {
    return quic(srv, util.defaultUsername(), util.defaultPassword(), null);
}

/// null when HELLO is refused. A HELLO that names a graph.
pub fn quicOn(srv: *const Server, user: []const u8, password: []const u8, graph: ?[]const u8, tenant: ?[]const u8) !?util.QuicProtoClient {
    var c = try util.QuicProtoClient.connect(a, srv.quic_addr);
    errdefer c.deinit();
    c.watchServerLiveness(srv.handle.child.id.?);
    var h = try c.helloWith(a, user, password, graph, tenant);
    defer h.deinit(a);
    if (h.success) return c;
    c.deinit();
    return null;
}

/// null in a release build, or when HELLO is refused. A gRPC HELLO that names
/// a graph.
pub fn grpcOn(srv: *const Server, user: []const u8, password: []const u8, graph: []const u8) !?util.GrpcProtoClient {
    if (!util.grpc_plaintext_served) return null;
    var c = try util.GrpcProtoClient.connect(a, srv.grpc_addr);
    errdefer c.deinit();
    var h = try c.helloWithGraph(a, user, password, graph);
    defer h.deinit(a);
    if (h.success) return c;
    c.deinit();
    return null;
}

/// null in a release build, which serves no plaintext gRPC.
pub fn grpc(srv: *const Server, user: []const u8, password: []const u8, tenant: ?[]const u8) !?util.GrpcProtoClient {
    if (!util.grpc_plaintext_served) return null;
    var c = try util.GrpcProtoClient.connect(a, srv.grpc_addr);
    errdefer c.deinit();
    var h = try c.helloWithTenant(a, user, password, tenant);
    defer h.deinit(a);
    if (!h.success) return error.HelloRefused;
    return c;
}

/// HELLO again on an open stream; the client keeps its session id, so its
/// next statement is sent as it is.
pub fn rehello(c: *util.QuicProtoClient, user: []const u8, password: []const u8, graph: ?[]const u8, tenant: ?[]const u8) !bool {
    var h = try c.helloWith(a, user, password, graph, tenant);
    defer h.deinit(a);
    if (c.session_id.len == 0) c.session_id = try a.dupe(u8, "kept");
    return h.success;
}

pub fn nowMs() i64 {
    return std.Io.Clock.awake.now(io()).toMilliseconds();
}

pub fn sleepMs(ms: i64) void {
    io().sleep(.fromMilliseconds(ms), .awake) catch {};
}

/// A client of either transport: a statement is sent, and its answer read
/// later.
pub const Conn = union(enum) {
    quic: *util.QuicProtoClient,
    grpc: *util.GrpcProtoClient,

    pub fn execute(self: Conn, query: []const u8) !u31 {
        switch (self) {
            .quic => |c| {
                try c.writeMessage(.{ .execute = .{ .query = query, .session_id = c.session_id, .params = util.emptyParams() } });
                return 0;
            },
            .grpc => |c| {
                const bytes = try gq.encodeMessage(a, schema.ExecuteRequest{ .query = query, .session_id = c.session_id, .params = util.emptyParams() });
                defer a.free(bytes);
                const sid = try c.stream_ids.take();
                try gq.sendRequest(a, c.stream, "/geode.GeodeService/Execute", bytes, sid);
                return sid;
            },
        }
    }

    /// The next part of the answer: "schema", "<n> rows", "profile",
    /// "<code>", "<code>, stored" or "<code>, not undone".
    pub fn next(self: Conn, sid: u31, final: *bool) ![]u8 {
        switch (self) {
            .quic => |c| {
                var pkt = try c.readPacketWait(a, .{ .while_server_alive_ms = 120_000 });
                defer pkt.deinit(a);
                const msg = pkt.quic orelse return error.UnexpectedReply;
                if (msg != .execute) return error.UnexpectedReply;
                return part(msg.execute, final);
            },
            .grpc => |c| {
                const bytes = (try gq.readResponseOn(a, c.stream, sid, .{})) orelse return error.EndOfStream;
                defer a.free(bytes);
                var reader: std.Io.Reader = .fixed(bytes);
                var resp = try protobuf.decode(schema.ExecutionResponse, &reader, a);
                defer resp.deinit(a);
                return part(resp, final);
            },
        }
    }

    pub fn part(r: schema.ExecutionResponse, final: *bool) ![]u8 {
        final.* = true;
        return switch (r.payload orelse return error.UnexpectedReply) {
            .schema => blk: {
                final.* = false;
                break :blk a.dupe(u8, "schema");
            },
            .page => |p| blk: {
                final.* = p.final;
                break :blk std.fmt.allocPrint(a, "{d} rows", .{p.rows.items.len});
            },
            .profile => a.dupe(u8, "profile"),
            .@"error" => |e| std.fmt.allocPrint(a, "{s}{s}", .{ e.code, if (std.mem.indexOf(u8, e.message, "is stored") != null) ", stored" else if (std.mem.indexOf(u8, e.message, "not undone") != null) ", not undone" else "" }),
            else => error.UnexpectedReply,
        };
    }

    /// "ok" or the SQLSTATE of the COMMIT message.
    pub fn commit(self: Conn) ![]u8 {
        return self.committed(try self.sendCommit());
    }

    pub fn sendCommit(self: Conn) !u31 {
        switch (self) {
            .quic => |c| {
                try c.writeMessage(.{ .commit = .{ .session_id = "" } });
                return 0;
            },
            .grpc => |c| {
                const bytes = try gq.encodeMessage(a, schema.CommitRequest{ .session_id = c.session_id });
                defer a.free(bytes);
                const sid = try c.stream_ids.take();
                try gq.sendRequest(a, c.stream, "/geode.GeodeService/Commit", bytes, sid);
                return sid;
            },
        }
    }

    pub fn committed(self: Conn, sid: u31) ![]u8 {
        switch (self) {
            .quic => |c| {
                var pkt = try c.readPacketWait(a, .{ .while_server_alive_ms = 120_000 });
                defer pkt.deinit(a);
                const msg = pkt.quic orelse return error.UnexpectedReply;
                if (msg != .commit) return error.UnexpectedReply;
                return ended(msg.commit);
            },
            .grpc => |c| {
                const answer = (try gq.readResponseOn(a, c.stream, sid, .{})) orelse return error.EndOfStream;
                defer a.free(answer);
                var reader: std.Io.Reader = .fixed(answer);
                var resp = try protobuf.decode(schema.CommitResponse, &reader, a);
                defer resp.deinit(a);
                return ended(resp);
            },
        }
    }

    /// "<code>: <message>" of an answer that is an error at once, else "ok".
    pub fn refusal(self: Conn, sid: u31) ![]u8 {
        switch (self) {
            .quic => |c| {
                var pkt = try c.readPacketWait(a, .{ .while_server_alive_ms = 120_000 });
                defer pkt.deinit(a);
                const msg = pkt.quic orelse return error.UnexpectedReply;
                if (msg != .execute) return error.UnexpectedReply;
                return refused(msg.execute);
            },
            .grpc => |c| {
                const bytes = (try gq.readResponseOn(a, c.stream, sid, .{})) orelse return error.EndOfStream;
                defer a.free(bytes);
                var reader: std.Io.Reader = .fixed(bytes);
                var resp = try protobuf.decode(schema.ExecutionResponse, &reader, a);
                defer resp.deinit(a);
                return refused(resp);
            },
        }
    }

    fn refused(r: schema.ExecutionResponse) ![]u8 {
        const payload = r.payload orelse return error.UnexpectedReply;
        if (payload != .@"error") return a.dupe(u8, "ok");
        return std.fmt.allocPrint(a, "{s}: {s}", .{ payload.@"error".code, payload.@"error".message });
    }

    /// "ok" or the SQLSTATE of the BEGIN message. An empty transaction id
    /// without an error is "error:none".
    pub fn begin(self: Conn) ![]u8 {
        switch (self) {
            .quic => |c| {
                try c.writeMessage(.{ .begin = .{ .read_only = false, .session_id = "" } });
                var pkt = try c.readPacketWait(a, .{ .while_server_alive_ms = 120_000 });
                defer pkt.deinit(a);
                const msg = pkt.quic orelse return error.UnexpectedReply;
                if (msg != .begin) return error.UnexpectedReply;
                return begun(msg.begin);
            },
            .grpc => |c| {
                const bytes = try gq.encodeMessage(a, schema.BeginRequest{ .read_only = false, .session_id = c.session_id });
                defer a.free(bytes);
                const sid = try c.stream_ids.take();
                try gq.sendRequest(a, c.stream, "/geode.GeodeService/Begin", bytes, sid);
                const answer = (try gq.readResponseOn(a, c.stream, sid, .{})) orelse return error.EndOfStream;
                defer a.free(answer);
                var reader: std.Io.Reader = .fixed(answer);
                var resp = try protobuf.decode(schema.BeginResponse, &reader, a);
                defer resp.deinit(a);
                return begun(resp);
            },
        }
    }

    fn begun(r: schema.BeginResponse) ![]u8 {
        if (r.@"error") |e| return std.fmt.allocPrint(a, "error:{s}", .{e.code});
        return a.dupe(u8, if (r.tx_id.len == 0) "error:none" else "ok");
    }

    /// "ok" or the SQLSTATE of the ROLLBACK message.
    pub fn rollback(self: Conn) ![]u8 {
        switch (self) {
            .quic => |c| {
                try c.writeMessage(.{ .rollback = .{ .session_id = "" } });
                var pkt = try c.readPacketWait(a, .{ .while_server_alive_ms = 120_000 });
                defer pkt.deinit(a);
                const msg = pkt.quic orelse return error.UnexpectedReply;
                if (msg != .rollback) return error.UnexpectedReply;
                return ended(msg.rollback);
            },
            .grpc => |c| {
                const bytes = try gq.encodeMessage(a, schema.RollbackRequest{ .session_id = c.session_id });
                defer a.free(bytes);
                const sid = try c.stream_ids.take();
                try gq.sendRequest(a, c.stream, "/geode.GeodeService/Rollback", bytes, sid);
                const answer = (try gq.readResponseOn(a, c.stream, sid, .{})) orelse return error.EndOfStream;
                defer a.free(answer);
                var reader: std.Io.Reader = .fixed(answer);
                var resp = try protobuf.decode(schema.RollbackResponse, &reader, a);
                defer resp.deinit(a);
                return ended(resp);
            },
        }
    }

    /// The whole answer to `execute`: "ok" or its error.
    pub fn outcome(self: Conn, sid: u31) ![]u8 {
        var final = false;
        while (true) {
            const got = try self.next(sid, &final);
            if (!final) {
                a.free(got);
                continue;
            }
            if (!std.mem.endsWith(u8, got, " rows") and !std.mem.eql(u8, got, "profile")) return got;
            a.free(got);
            return a.dupe(u8, "ok");
        }
    }

    fn ended(r: anytype) ![]u8 {
        if (r.success) return a.dupe(u8, "ok");
        return std.fmt.allocPrint(a, "error:{s}", .{if (r.@"error") |e| e.code else "?"});
    }
};

// ---------------------------------------------------------------------------
// LSP over TCP
// ---------------------------------------------------------------------------

pub const Lsp = struct {
    fd: std.c.fd_t,
    buf: std.ArrayList(u8) = .empty,

    pub fn open(port: u16, user: []const u8, password: []const u8) !Lsp {
        return (try openAs(port, user, password, null)) orelse error.LspInitializeRefused;
    }

    /// null when `initialize` is refused.
    pub fn openAs(port: u16, user: []const u8, password: []const u8, tenant: ?[]const u8) !?Lsp {
        return openOn(port, user, password, tenant, "default");
    }

    pub fn openOn(port: u16, user: []const u8, password: []const u8, tenant: ?[]const u8, graph: []const u8) !?Lsp {
        const fd = std.c.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
        if (fd < 0) return error.SocketFailed;
        var self = Lsp{ .fd = fd };
        errdefer self.close();
        const sa = std.posix.sockaddr.in{
            .family = std.posix.AF.INET,
            .port = std.mem.nativeToBig(u16, port),
            .addr = std.mem.nativeToBig(u32, 0x7F000001),
            .zero = .{0} ** 8,
        };
        var tries: usize = 0;
        while (std.posix.errno(std.c.connect(fd, @ptrCast(&sa), @sizeOf(std.posix.sockaddr.in))) != .SUCCESS) : (tries += 1) {
            if (tries == 300) return error.ConnectFailed;
            io().sleep(.fromMilliseconds(100), .awake) catch {};
        }
        var tb: [64]u8 = undefined;
        const claim = if (tenant) |name| try std.fmt.bufPrint(&tb, ",\"tenant\":\"{s}\"", .{name}) else "";
        const init = try std.fmt.allocPrint(a,
            \\{{"jsonrpc":"2.0","id":1,"method":"initialize","params":{{"processId":null,"rootUri":null,"capabilities":{{}},"initializationOptions":{{"geode":{{"username":"{s}","password":"{s}","graph":"{s}"{s}}}}}}}}}
        , .{ user, password, graph, claim });
        defer a.free(init);
        try self.send(init);
        const resp = (try self.reply(1)) orelse return error.LspClosed;
        defer a.free(resp);
        if (std.mem.indexOf(u8, resp, "\"capabilities\"") == null) {
            self.close();
            return null;
        }
        try self.send("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
        return self;
    }

    pub fn close(self: *Lsp) void {
        self.buf.deinit(a);
        _ = std.c.close(self.fd);
    }

    pub fn send(self: *Lsp, body: []const u8) !void {
        const packet = try std.fmt.allocPrint(a, "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
        defer a.free(packet);
        var off: usize = 0;
        while (off < packet.len) {
            const rc = std.c.send(self.fd, packet[off..].ptr, packet.len - off, std.posix.MSG.NOSIGNAL);
            if (rc <= 0) return error.WriteFailed;
            off += @intCast(rc);
        }
    }

    /// The response to request `id`, or null when the server closed.
    pub fn reply(self: *Lsp, id: u32) !?[]u8 {
        var nb: [32]u8 = undefined;
        const needle = try std.fmt.bufPrint(&nb, "\"id\":{d}", .{id});
        while (true) {
            while (std.mem.indexOf(u8, self.buf.items, "\r\n\r\n")) |end| {
                const key = "Content-Length: ";
                const at = (std.mem.indexOf(u8, self.buf.items[0..end], key) orelse return error.BadFrame) + key.len;
                var stop = at;
                while (stop < end and std.ascii.isDigit(self.buf.items[stop])) stop += 1;
                const total = end + 4 + try std.fmt.parseUnsigned(usize, self.buf.items[at..stop], 10);
                if (self.buf.items.len < total) break;
                const body = try a.dupe(u8, self.buf.items[end + 4 .. total]);
                try self.buf.replaceRange(a, 0, total, &.{});
                if (std.mem.indexOf(u8, body, needle) != null and std.mem.indexOf(u8, body, "\"method\"") == null) return body;
                a.free(body);
            }
            var pfd = [_]std.posix.pollfd{.{ .fd = self.fd, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&pfd, 60_000) == 0) return error.LspTimeout;
            var chunk: [8192]u8 = undefined;
            const n = std.c.read(self.fd, &chunk, chunk.len);
            if (n <= 0) return null;
            try self.buf.appendSlice(a, chunk[0..@intCast(n)]);
        }
    }

    /// The whole answer to a completion at the end of `text`, or null when
    /// the server closed.
    pub fn complete(self: *Lsp, id: u32, text: []const u8) !?[]u8 {
        const doc = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/didOpen\",\"params\":{{\"textDocument\":{{\"uri\":\"file:///x{d}.gql\",\"languageId\":\"gql\",\"version\":1,\"text\":\"{s}\"}}}}}}", .{ id, text });
        defer a.free(doc);
        self.send(doc) catch return null;
        const req = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"textDocument/completion\",\"params\":{{\"textDocument\":{{\"uri\":\"file:///x{d}.gql\"}},\"position\":{{\"line\":0,\"character\":{d}}}}}}}", .{ id, id, text.len });
        defer a.free(req);
        self.send(req) catch return null;
        return self.reply(id);
    }

    /// "answered", "refused" (a JSON-RPC error) or "closed" for a completion.
    pub fn completion(self: *Lsp, id: u32) ![]u8 {
        const resp = (try self.complete(id, "MATCH (n:")) orelse return a.dupe(u8, "closed");
        defer a.free(resp);
        return a.dupe(u8, if (std.mem.indexOf(u8, resp, "\"error\"") != null) "refused" else "answered");
    }

    /// Does a completion at the end of `text` offer `name`?
    pub fn offers(self: *Lsp, id: u32, text: []const u8, name: []const u8) !bool {
        const resp = (try self.complete(id, text)) orelse return false;
        defer a.free(resp);
        return std.mem.indexOf(u8, resp, name) != null;
    }
};

/// Is there an audit record holding every one of `needles`?
pub fn audited(srv: *const Server, needles: []const []const u8) !bool {
    const text = try std.Io.Dir.cwd().readFileAlloc(io(), srv.audit_path, a, .limited(64 << 20));
    defer a.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    next: while (lines.next()) |line| {
        for (needles) |n| if (std.mem.indexOf(u8, line, n) == null) continue :next;
        if (line.len != 0) return true;
    }
    return false;
}
