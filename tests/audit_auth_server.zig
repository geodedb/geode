//! The built geode as a server and as offline commands, for the audit
//! 2026-12-22 tests of `__geode_security` records.
const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const util = @import("proto_test_util.zig");
const AuthGraphManager = @import("auth_graph_manager").AuthGraphManager;
pub const exe = @import("geode_test_bin").geode_exe;
const graph_store = geode.graph_store;
const io = std.Io.Threaded.global_single_threaded.io();

pub const pw = "Correct Horse Battery Staple 1";

pub const Ran = struct {
    code: ?u8,
    text: []const u8,

    pub fn expect(self: Ran, code: u8, says: []const []const u8) !void {
        var wrong = self.code != code;
        for (says) |s| if (std.mem.indexOf(u8, self.text, s) == null) {
            std.debug.print("it does not say \"{s}\"\n", .{s});
            wrong = true;
        };
        if (!wrong) return;
        std.debug.print("exit {any}, expected {d}:\n{s}\n", .{ self.code, code, self.text });
        return error.WrongAnswer;
    }
};

pub fn cli(t: std.mem.Allocator, args: []const []const u8) !Ran {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(t, exe);
    try argv.appendSlice(t, args);
    const r = try std.process.run(t, threaded.io(), .{ .argv = argv.items });
    return .{ .code = if (r.term == .exited) r.term.exited else null, .text = try std.mem.concat(t, u8, &.{ r.stdout, r.stderr }) };
}

pub const Server = struct {
    quic: []u8,
    handle: util.ServerHandle,

    pub fn start(t: std.mem.Allocator, data: []const u8) !Server {
        return startWith(t, data, &.{}, &.{});
    }

    pub fn startWith(t: std.mem.Allocator, data: []const u8, more: []const []const u8, env: []const []const u8) !Server {
        const quic = try util.formatAddr(t, try util.getRandomPort());
        const argv = try std.mem.concat(t, []const u8, &.{ &.{ exe, "serve", "--listen", quic, "--data-dir", data }, more });
        var handle = try util.spawnServer(testing.allocator, argv, env);
        errdefer handle.deinit();
        util.waitForServerReady(t, quic, 60000) catch |err| {
            std.debug.print("the server did not start:\n{s}\n", .{try handle.readLogTail(t, 4096)});
            return err;
        };
        return .{ .quic = quic, .handle = handle };
    }

    pub fn stop(self: *Server) void {
        _ = self.handle.stopGracefully(60000);
    }

    /// Runs `queries` as `user`; the last answer's error code, or null.
    pub fn run(self: *Server, user: []const u8, password: []const u8, queries: []const []const u8) !?[]const u8 {
        const a = testing.allocator;
        var c = try util.QuicProtoClient.connect(a, self.quic);
        defer c.deinit();
        var h = try c.helloWithGraph(a, user, password, null);
        defer h.deinit(a);
        if (!h.success) return error.HelloRefused;
        var code: ?[]const u8 = null;
        for (queries) |q| {
            var r = try c.executeAndCollect(a, q, util.emptyParams(), 100);
            defer r.deinit(a);
            code = if (r.error_code) |e| intern(e) else null;
        }
        return code;
    }

    pub fn admin(self: *Server, queries: []const []const u8) !void {
        for (queries) |q| if (try self.run(util.defaultUsername(), util.defaultPassword(), &.{q})) |code| {
            std.debug.print("{s}: {s}\n", .{ q, code });
            return error.QueryFailed;
        };
    }

    /// The number of rows `query` answers `user`.
    pub fn rows(self: *Server, user: []const u8, password: []const u8, query: []const u8) !usize {
        const a = testing.allocator;
        var c = try util.QuicProtoClient.connect(a, self.quic);
        defer c.deinit();
        var h = try c.helloWithGraph(a, user, password, null);
        defer h.deinit(a);
        if (!h.success) return error.HelloRefused;
        var r = try c.executeAndCollect(a, query, util.emptyParams(), 100);
        defer r.deinit(a);
        if (r.error_code != null) return error.QueryFailed;
        return r.rows.len;
    }

    var code_buf: [16]u8 = undefined;
    fn intern(code: []const u8) []const u8 {
        const n = @min(code.len, code_buf.len);
        @memcpy(code_buf[0..n], code[0..n]);
        return code_buf[0..n];
    }
};

/// The error of `query` on an open connection: its code, or why there is no
/// answer; null when it ran.
pub fn answer(c: *util.QuicProtoClient, query: []const u8) !?[]const u8 {
    var r = c.executeAndCollect(testing.allocator, query, util.emptyParams(), 100) catch |err| return @errorName(err);
    defer r.deinit(testing.allocator);
    return if (r.error_code) |e| Server.intern(e) else null;
}

/// A start that must be refused, saying every one of `says`.
pub fn expectStartRefused(t: std.mem.Allocator, data: []const u8, env: []const []const u8, says: []const []const u8) !void {
    const quic = try util.formatAddr(t, try util.getRandomPort());
    var handle = try util.spawnServer(testing.allocator, &.{ exe, "serve", "--listen", quic, "--data-dir", data }, env);
    defer handle.deinit();
    var waited: usize = 0;
    while (util.processAlive(handle.child.id.?) and waited < 60_000) : (waited += 20) try io.sleep(.fromMilliseconds(20), .awake);
    if (util.processAlive(handle.child.id.?)) return error.ServerStarted;
    try (Ran{ .code = 0, .text = try handle.readLogTail(t, 1 << 20) }).expect(0, says);
}

/// The stopped store, opened in this process.
pub const Store = struct {
    store: *graph_store.GraphStore,
    agm: AuthGraphManager,
    data: []const u8,

    pub fn open(data: []const u8) !Store {
        geode.execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        const store = try graph_store.initGlobalStore(testing.allocator, data);
        return .{ .store = store, .agm = try AuthGraphManager.init(testing.allocator, store), .data = data };
    }

    pub fn close(self: *Store) void {
        self.agm.deinit();
        self.store.saveIfDirty();
        geode.execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        graph_store.setDataDirOverride(testing.allocator, null);
    }

    pub const Prop = struct { key: []const u8, value: graph_store.PropertyValue };

    pub fn properties(self: *Store, t: std.mem.Allocator, node: u64) ![]Prop {
        var out: std.ArrayList(Prop) = .empty;
        const n = (try self.store.getNodePtrHydratedChecked(node)) orelse return error.NoNode;
        var it = n.properties.iterator();
        while (it.next()) |e| try out.append(t, .{
            .key = try t.dupe(u8, e.key_ptr.*),
            .value = if (e.value_ptr.* == .String) .{ .String = try t.dupe(u8, e.value_ptr.String) } else e.value_ptr.*,
        });
        return out.items;
    }

    pub fn plant(self: *Store, label: []const u8, props: []const Prop) !u64 {
        const labels = [_][]const u8{label};
        const node = try self.store.createNodeWithGraph(@constCast(&labels), graph_store.SECURITY_GRAPH_NAME);
        for (props) |p| try self.store.setNodeProperty(node, p.key, p.value);
        return node;
    }

    pub fn user(self: *Store, name: []const u8) !u64 {
        const id = (try self.agm.findUserIdByName(name)) orelse return error.NoUser;
        return self.agm.storage.user_nodes.get(id).?;
    }
};
