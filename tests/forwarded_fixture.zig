// One node of a cluster and a peer on it, over QUIC and gRPC, for the tests of
// requests forwarded for a user (test_audit_forwarded_*.zig).

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const schema = @import("schema");
const protobuf = @import("protobuf");
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const fixture = @import("audit_fle_server_fixture.zig");

const a = testing.allocator;
const envelope = geode.distributed.principal_envelope;
const grpc = geode.grpc_query_transport;

pub const token = "forwarded-identity-token-0123456789abcdef";

pub const Lane = enum { quic, grpc };
pub const lanes: []const Lane = if (util.grpc_plaintext_served) &.{ .quic, .grpc } else &.{.quic};

pub const User = struct {
    name: []const u8,
    role: []const u8 = "ReadOnly",
    tenant: ?[]const u8 = null,
    graph: ?[]const u8 = null,

    pub fn sealed(self: User) ![]u8 {
        return envelope.serialize(a, .{
            .user_id = null,
            .username = self.name,
            .roles = &.{self.role},
            .custom_roles = &.{},
            .tenant_id = self.tenant,
            .active_graph = self.graph,
            .auth_version = 0,
            .policy_version = 0,
            .source = .distributed_coordinator,
        });
    }
};

/// Wait until the server in `handle` answers on `addr`. One that exited is
/// reported at once, and either failure prints the end of its output.
pub fn waitReady(handle: *util.ServerHandle, addr: []const u8) !void {
    handle.addr = try a.dupe(u8, addr); // freed by its deinit
    util.waitForSpawnedServer(handle, util.SPAWN_STARTUP_TIMEOUT_MS) catch |err| {
        handle.reportStartupFailure(err);
        return err;
    };
}

/// `geode serve` on `data`, on both transports, taking peers.
pub const Node = struct {
    handle: util.ServerHandle,
    addr: []u8,
    grpc_addr: []u8,

    /// A cluster of one.
    pub fn start(data: []const u8, env: []const []const u8) !Node {
        var port_buf: [40]u8 = undefined;
        const all = try std.mem.concat(a, []const u8, &.{ &.{
            "GEODE_NODE_ID=1",
            "GEODE_CLUSTER_LISTEN_ADDRESS=127.0.0.1",
            try std.fmt.bufPrint(&port_buf, "GEODE_CLUSTER_PORT={d}", .{try util.getRandomTcpPort()}),
            "GEODE_INLINE_RESULTS_MAX_ROWS=2",
        }, env });
        defer a.free(all);
        return launch(data, &.{}, all);
    }

    /// Standing alone with the cluster's token: users can be changed on it, as
    /// they cannot in a cluster.
    pub fn startAlone(data: []const u8, args: []const []const u8, env: []const []const u8) !Node {
        const all = try std.mem.concat(a, []const u8, &.{ &.{"GEODE_INLINE_RESULTS_MAX_ROWS=2"}, env });
        defer a.free(all);
        return launch(data, args, all);
    }

    fn launch(data: []const u8, args: []const []const u8, env: []const []const u8) !Node {
        const addr = try util.formatAddr(a, try util.getRandomPort());
        errdefer a.free(addr);
        const grpc_addr = try util.formatAddr(a, try util.getRandomTcpPort());
        errdefer a.free(grpc_addr);
        const all = try std.mem.concat(a, []const u8, &.{ &.{
            "GEODE_MASTER_KEY=" ++ fixture.master_key,
            "GEODE_CLUSTER_TOKEN=" ++ token,
            "GEODE_GRPC_ALLOW_PLAINTEXT_FALLBACK=1",
        }, env });
        defer a.free(all);
        const argv = try std.mem.concat(a, []const u8, &.{ &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--listen-grpc", grpc_addr, "--data-dir", data }, args });
        defer a.free(argv);
        var handle = try util.spawnServer(a, argv, all);
        errdefer handle.deinit();
        try waitReady(&handle, addr);
        return .{ .handle = handle, .addr = addr, .grpc_addr = grpc_addr };
    }

    pub fn stop(self: *Node) void {
        self.handle.deinit();
        a.free(self.addr);
        a.free(self.grpc_addr);
    }

    /// A client that has not logged in.
    pub fn connect(self: *const Node, lane: Lane) !Client {
        return switch (lane) {
            .quic => .{ .quic = try util.QuicProtoClient.connect(a, self.addr) },
            .grpc => .{ .grpc = try util.GrpcProtoClient.connect(a, self.grpc_addr) },
        };
    }

    /// The cluster peer, whose HELLO names `tenant`.
    pub fn peer(self: *const Node, lane: Lane, tenant: ?[]const u8) !Client {
        var c = try self.connect(lane);
        errdefer c.deinit();
        if (!try c.login("geode-cluster", token, tenant)) return error.HelloRefused;
        return c;
    }
};

/// What a query was answered with.
pub const Answer = struct {
    result: util.ExecResult,

    pub fn deinit(self: *Answer) void {
        self.result.deinit(a);
    }

    /// "ok" when it ran.
    pub fn code(self: *const Answer) []const u8 {
        return self.result.error_code orelse "ok";
    }

    pub fn rows(self: *const Answer) usize {
        return self.result.rows.len;
    }
};

pub const Client = union(Lane) {
    quic: util.QuicProtoClient,
    grpc: util.GrpcProtoClient,

    pub fn deinit(self: *Client) void {
        switch (self.*) {
            inline else => |*c| c.deinit(),
        }
    }

    pub fn login(self: *Client, user: []const u8, password: []const u8, tenant: ?[]const u8) !bool {
        var h = switch (self.*) {
            .quic => |*c| try c.helloWith(a, user, password, null, tenant),
            .grpc => |*c| try c.helloWithTenant(a, user, password, tenant),
        };
        defer h.deinit(a);
        return h.success;
    }

    /// `query` for `user`, or as the connection's own; the server pushes its
    /// pages.
    pub fn ask(self: *Client, query: []const u8, user: ?User) !Answer {
        const bytes = if (user) |u| try u.sealed() else null;
        defer if (bytes) |b| a.free(b);
        return self.askSealed(query, bytes);
    }

    /// With `bytes` as the envelope, whatever they are.
    pub fn askSealed(self: *Client, query: []const u8, bytes: ?[]const u8) !Answer {
        switch (self.*) {
            inline else => |*c| {
                c.principal_envelope_bytes = bytes;
                defer c.principal_envelope_bytes = null;
                return .{ .result = try c.executeAndCollect(a, query, util.emptyParams(), 2) };
            },
        }
    }

    /// A lone node scan whose rows are left to `pull`, on a server with
    /// GEODE_INLINE_RESULTS=0; QUIC only, as no gRPC method pulls. Its code,
    /// "ok" when it ran.
    pub fn begin(self: *Client, query: []const u8, user: ?User) ![]const u8 {
        const bytes = if (user) |u| try u.sealed() else null;
        defer if (bytes) |b| a.free(b);
        try self.quic.writeMessage(.{ .execute = .{ .query = query, .params = util.emptyParams(), .principal_envelope_bytes = bytes } });
        return (try self.readPage()).code;
    }

    pub const Page = struct { code: []const u8, rows: usize };

    pub fn pull(self: *Client, page_size: u32) !Page {
        try self.quic.writeMessage(.{ .pull = .{ .request_id = 1, .page_size = page_size } });
        return self.readPage();
    }

    fn readPage(self: *Client) !Page {
        var packet = try self.quic.readPacketWait(a, .{ .while_server_alive_ms = 30_000 });
        defer packet.deinit(a);
        const response = switch (packet.quic orelse return error.InvalidMessage) {
            .execute => |r| r,
            .pull => |r| r.response orelse return error.InvalidMessage,
            else => return error.InvalidMessage,
        };
        return switch (response.payload orelse return error.InvalidMessage) {
            .@"error" => |e| .{ .code = try std.fmt.bufPrint(&code_buf, "{s}", .{e.code}), .rows = 0 },
            .page => |p| .{ .code = "ok", .rows = p.rows.items.len },
            else => .{ .code = "ok", .rows = 0 },
        };
    }

    pub const Verb = enum { Begin, Commit, Rollback, Savepoint, RollbackTo };

    /// A transaction message, which carries no envelope: the connection's own.
    /// Null when it succeeded, else the code, empty where the answer has none.
    pub fn txn(self: *Client, comptime verb: Verb) !?[]const u8 {
        const Request = @field(schema, @tagName(verb) ++ "Request");
        const Response = @field(schema, @tagName(verb) ++ "Response");
        var req = Request{};
        if (@hasField(Request, "name")) req.name = "sp";
        var answer: Response = undefined;
        switch (self.*) {
            .quic => |*c| {
                const tag = switch (verb) {
                    .Begin => "begin",
                    .Commit => "commit",
                    .Rollback => "rollback",
                    .Savepoint => "savepoint",
                    .RollbackTo => "rollback_to",
                };
                try c.writeMessage(@unionInit(schema.QuicClientMessage, tag, req));
                var packet = try c.readPacketWait(a, .{ .while_server_alive_ms = 30_000 });
                defer packet.deinit(a);
                const msg = packet.quic orelse return error.InvalidMessage;
                if (!std.mem.eql(u8, @tagName(msg), tag)) return error.InvalidMessage;
                return outcome(@field(msg, tag));
            },
            .grpc => |*c| {
                req.session_id = c.session_id;
                const bytes = try grpc.encodeMessage(a, req);
                defer a.free(bytes);
                const id = try c.stream_ids.take();
                try grpc.sendRequest(a, c.stream, "/geode.GeodeService/" ++ @tagName(verb), bytes, id);
                const got = try grpc.readResponseOn(a, c.stream, id, .{}) orelse return error.NoAnswer;
                defer a.free(got);
                grpc.drainUnaryStream(a, c.stream, .{});
                var reader: std.Io.Reader = .fixed(got);
                answer = try protobuf.decode(Response, &reader, a);
                defer answer.deinit(a);
                return outcome(answer);
            },
        }
    }

    var code_buf: [16]u8 = undefined;

    fn outcome(answer: anytype) !?[]const u8 {
        const T = @TypeOf(answer);
        if (if (@hasField(T, "success")) answer.success else answer.tx_id.len > 0) return null;
        if (@hasField(T, "error")) if (answer.@"error") |e| return try std.fmt.bufPrint(&code_buf, "{s}", .{e.code});
        return "";
    }
};
