// A real `geode serve` with an FLE master key, for the field-level encryption
// audit tests (test_audit_fle_types_labels.zig, test_audit_fle_cluster_log.zig).

const std = @import("std");
const testing = std.testing;
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");

pub const master_key = "a0d17a0d17a0d17a0d17a0d17a0d17a0d17a0d17a0d17a0d17a0d17a0d17a0d1";
pub const redacted = "[REDACTED]";

/// An integer secret and its stored bytes.
pub const secret_int: i64 = 0x5EC2E7A11D17C0DE;
pub const secret_int_text = std.fmt.comptimePrint("{d}", .{secret_int});
pub const secret_int_bytes = std.mem.toBytes(secret_int);

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Does any file under `dir_path` contain `needle`?
pub fn dirContains(dir_path: []const u8, needle: []const u8) !bool {
    const allocator = testing.allocator;
    var dir = try std.Io.Dir.cwd().openDir(io(), dir_path, .{ .iterate = true });
    defer dir.close(io());
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io())) |entry| {
        if (entry.kind != .file) continue;
        const data = dir.readFileAlloc(io(), entry.path, allocator, .limited(1 << 30)) catch continue;
        defer allocator.free(data);
        if (std.mem.indexOf(u8, data, needle) != null) {
            std.debug.print("'{s}' is in {s}\n", .{ needle, entry.path });
            return true;
        }
    }
    return false;
}

pub fn quicOk(client: *util.QuicProtoClient, query: []const u8) !void {
    var r = try client.executeAndCollect(testing.allocator, query, util.emptyParams(), 100);
    defer r.deinit(testing.allocator);
    if (r.error_code) |c| {
        std.debug.print("{s}: {s} {?s}\n", .{ query, c, r.error_message });
        return error.UnexpectedStatus;
    }
}

/// Every row's first column is the string `want`; there are `rows` rows.
pub fn quicAll(client: *util.QuicProtoClient, query: []const u8, rows: usize, want: []const u8) !void {
    var r = try client.executeAndCollect(testing.allocator, query, util.emptyParams(), 100);
    defer r.deinit(testing.allocator);
    if (r.error_code) |c| {
        std.debug.print("{s}: {s} {?s}\n", .{ query, c, r.error_message });
        return error.UnexpectedStatus;
    }
    try testing.expectEqual(rows, r.rows.len);
    var bad: usize = 0;
    for (r.rows) |row| switch (row[0]) {
        .string => |s| if (!std.mem.eql(u8, s, want)) {
            std.debug.print("{s}: '{s}'\n", .{ query, s });
            bad += 1;
        },
        else => {
            std.debug.print("{s}: {any}\n", .{ query, row[0] });
            bad += 1;
        },
    };
    try testing.expectEqual(@as(usize, 0), bad);
}

/// `quicAll` in a cluster, which answers a write at commit, before it is
/// applied: read until the first column of the one row is `want`, or fail.
pub fn quicSoon(client: *util.QuicProtoClient, query: []const u8, want: []const u8) !void {
    for (0..100) |_| {
        var r = try client.executeAndCollect(testing.allocator, query, util.emptyParams(), 100);
        defer r.deinit(testing.allocator);
        if (r.error_code == null and r.rows.len == 1 and r.rows[0][0] == .string and std.mem.eql(u8, r.rows[0][0].string, want)) return;
        std.Io.sleep(io(), .{ .nanoseconds = 100 * std.time.ns_per_ms }, .awake) catch {};
    }
    return quicAll(client, query, 1, want);
}

/// `util.spawnServer`, the server killed by the kernel when this process
/// ends: a test that fails or aborts leaves none running.
pub fn spawnBound(args: []const []const u8, env: []const []const u8) !util.ServerHandle {
    const setpriv = "/usr/bin/setpriv";
    std.Io.Dir.cwd().access(io(), setpriv, .{}) catch return util.spawnServer(testing.allocator, args, env);
    const bound = try std.mem.concat(testing.allocator, []const u8, &.{ &.{ setpriv, "--pdeathsig", "KILL", "--" }, args });
    defer testing.allocator.free(bound);
    return util.spawnServer(testing.allocator, bound, env);
}

pub const Server = struct {
    handle: util.ServerHandle,
    addr: []u8,

    pub fn start(data_dir: []const u8) !Server {
        return startWith(data_dir, &.{});
    }

    pub fn startWith(data_dir: []const u8, env: []const []const u8) !Server {
        const allocator = testing.allocator;
        const all_env = try std.mem.concat(allocator, []const u8, &.{ &.{"GEODE_MASTER_KEY=" ++ master_key}, env });
        defer allocator.free(all_env);
        const port = try util.getRandomPort();
        const addr = try util.formatAddr(allocator, port);
        errdefer allocator.free(addr);
        var handle = try spawnBound(&.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir }, all_env);
        errdefer handle.deinit();
        try util.waitForServerReady(allocator, addr, 30000);
        return .{ .handle = handle, .addr = addr };
    }

    /// A one-node cluster: the leader of itself, on loopback.
    pub fn startCluster(data_dir: []const u8, env: []const []const u8) !Server {
        const allocator = testing.allocator;
        var port_buf: [40]u8 = undefined;
        const cluster_port = try std.fmt.bufPrint(&port_buf, "GEODE_CLUSTER_PORT={d}", .{try util.getRandomPort()});
        const all = try std.mem.concat(allocator, []const u8, &.{ &.{
            "GEODE_CLUSTER_TOKEN=gd2-test-cluster-token-0123456789abcdef",
            "GEODE_NODE_ID=1",
            "GEODE_CLUSTER_LISTEN_ADDRESS=127.0.0.1",
            cluster_port,
        }, env });
        defer allocator.free(all);
        return startWith(data_dir, all);
    }

    pub fn stop(self: *Server) void {
        self.handle.deinit();
        testing.allocator.free(self.addr);
    }

    pub fn as(self: *Server, user: []const u8, password: []const u8) !util.QuicProtoClient {
        var c = try util.QuicProtoClient.connect(testing.allocator, self.addr);
        errdefer c.deinit();
        var h = try c.hello(testing.allocator, user, password);
        defer h.deinit(testing.allocator);
        if (!h.success) return error.HelloRefused;
        return c;
    }

    /// `as`, its HELLO naming an FLE role.
    pub fn asRole(self: *Server, user: []const u8, password: []const u8, fle_role: []const u8) !util.QuicProtoClient {
        var c = try util.QuicProtoClient.connect(testing.allocator, self.addr);
        errdefer c.deinit();
        var h = try c.helloAs(testing.allocator, user, password, fle_role);
        defer h.deinit(testing.allocator);
        if (!h.success) return error.HelloRefused;
        return c;
    }

    /// SIGTERM: the server's own shutdown, whose checkpoint writes the
    /// pages and truncates the WAL.
    pub fn stopClean(self: *Server) !void {
        const outcome = self.handle.stopGracefully(60_000);
        testing.allocator.free(self.addr);
        if (outcome != .exited) return error.ServerDidNotStopCleanly;
    }

    pub fn admin(self: *Server, fle_role: []const u8) !util.QuicProtoClient {
        return self.asRole(util.defaultUsername(), util.defaultPassword(), fle_role);
    }
};

pub fn expectNoneOnDisk(data_dir: []const u8, when: []const u8) !void {
    for ([_][]const u8{ "SECRET-", &secret_int_bytes, secret_int_text }) |s| {
        if (try dirContains(data_dir, s)) {
            std.debug.print("'{s}' ({x}) is in the data directory {s}\n", .{ s, s, when });
            return error.PlaintextAtRest;
        }
    }
}

pub fn quicRefused(client: *util.QuicProtoClient, query: []const u8, code: []const u8) !void {
    var r = try client.executeAndCollect(testing.allocator, query, util.emptyParams(), 100);
    defer r.deinit(testing.allocator);
    const got = r.error_code orelse "accepted";
    if (!std.mem.eql(u8, got, code)) {
        std.debug.print("{s}: {s} {?s}; expected {s}\n", .{ query, got, r.error_message, code });
        return error.UnexpectedStatus;
    }
}

/// The first write a cluster answers: it has elected its leader.
pub fn firstClusterWrite(client: *util.QuicProtoClient, query: []const u8) !void {
    var tries: usize = 0;
    while (true) : (tries += 1) {
        quicOk(client, query) catch |err| {
            if (tries == 60) return err;
            std.Io.sleep(io(), .{ .nanoseconds = 500 * std.time.ns_per_ms }, .awake) catch {};
            continue;
        };
        return;
    }
}

pub fn freshDir(buf: []u8, comptime name: []const u8) ![]const u8 {
    const data_dir = try std.fmt.bufPrint(buf, "/tmp/geode-fle-" ++ name ++ "-{d}", .{std.os.linux.getpid()});
    std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io(), data_dir);
    return data_dir;
}

pub const Counts = struct { encrypted: i64 = -1, already: i64 = -1, complete: bool = false };

pub fn migrate(c: *util.QuicProtoClient, query: []const u8) !Counts {
    var r = try c.executeAndCollectWithTimeout(testing.allocator, query, util.emptyParams(), 100, 300);
    defer r.deinit(testing.allocator);
    if (r.error_code) |code| {
        std.debug.print("{s}: {s} {?s}\n", .{ query, code, r.error_message });
        return error.UnexpectedStatus;
    }
    if (r.rows.len != 1) return error.UnexpectedRows;
    var out: Counts = .{};
    for (r.columns, r.rows[0]) |name, v| {
        if (std.mem.eql(u8, name, "encrypted")) out.encrypted = v.int;
        if (std.mem.eql(u8, name, "already_encrypted")) out.already = v.int;
        if (std.mem.eql(u8, name, "complete")) out.complete = v.bool;
    }
    return out;
}

pub fn rowCount(c: *util.QuicProtoClient, query: []const u8) !usize {
    var r = try c.executeAndCollectWithTimeout(testing.allocator, query, util.emptyParams(), 2000, 60);
    defer r.deinit(testing.allocator);
    if (r.error_code) |code| {
        std.debug.print("{s}: {s} {?s}\n", .{ query, code, r.error_message });
        return error.UnexpectedStatus;
    }
    return r.rows.len;
}

pub fn dirBytes(path: []const u8) !u64 {
    var dir = try std.Io.Dir.cwd().openDir(io(), path, .{ .iterate = true });
    defer dir.close(io());
    var walker = try dir.walk(testing.allocator);
    defer walker.deinit();
    var sum: u64 = 0;
    while (walker.next(io()) catch return sum) |entry| {
        if (entry.kind != .file) continue;
        sum += (dir.statFile(io(), entry.path, .{}) catch continue).size;
    }
    return sum;
}

/// Its commits grow the log: has the migration written since `before`, within 30 s?
pub fn waitForWrites(data_dir: []const u8, before: u64) !bool {
    var low = before; // a checkpoint may still shorten the log
    for (0..3000) |_| {
        const now = try dirBytes(data_dir);
        low = @min(low, now);
        if (now > low + 32 * 1024) return true;
        std.Io.sleep(io(), .{ .nanoseconds = 10 * std.time.ns_per_ms }, .awake) catch {};
    }
    return false;
}
