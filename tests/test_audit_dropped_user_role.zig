// DROP USER left the user's HAS_ROLE edge in the store, without its user. No
// user created later may get that edge, and with it the role: not live, and not
// after a clean stop, a SIGKILL, or a restart that rebuilds the id maps from the
// engine.
//
// CANARY: REQ=REQ-NODE-DELETE-ENGINE-EDGES; FEATURE="AuthDDLPersistence"; ASPECT=DroppedUserRoleNotInherited; STATUS=TESTED; TEST=tests/test_audit_dropped_user_role.zig; OWNER=security; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const util = @import("proto_test_util.zig");

const A = testing.allocator;
const binary_path = @import("geode_test_bin").geode_exe;
const password = "Correct Horse Battery Staple Seven";
const io = std.Io.Threaded.global_single_threaded.io();

const rounds = 3;
/// Past the 16 shards' ids several times over.
const users_per_round = 24;

const End = enum { clean, sigkill, sigkill_without_snapshots };

const Server = struct {
    proc: util.ServerHandle,
    addr: []const u8,

    fn start(aa: std.mem.Allocator, data_dir: []const u8) !Server {
        const addr = try util.formatAddr(aa, try util.getRandomPort());
        var proc = try util.spawnServer(A, &.{ binary_path, "serve", "--listen", addr, "--data-dir", data_dir }, null);
        errdefer proc.deinit();
        util.waitForServerReady(A, addr, 180_000) catch |err| {
            proc.reportStartupFailure(err);
            return err;
        };
        return .{ .proc = proc, .addr = addr };
    }

    fn stop(self: *Server, how: End) void {
        if (how == .clean) _ = self.proc.stopGracefully(60_000) else self.proc.deinit();
    }

    fn run(self: *const Server, user: []const u8, pw: []const u8, query: []const u8) !util.ExecResult {
        var c = try util.QuicProtoClient.connect(A, self.addr);
        defer c.deinit();
        var h = try c.hello(A, user, pw);
        defer h.deinit(A);
        if (!h.success) return error.HelloRefused;
        return c.executeAndCollect(A, query, util.emptyParams(), 10);
    }

    fn admin(self: *const Server, query: []const u8) !void {
        var r = try self.run(util.defaultUsername(), util.defaultPassword(), query);
        defer r.deinit(A);
        if (r.error_code) |c| {
            std.debug.print("`{s}`: {s} {?s}\n", .{ query, c, r.error_message });
            return error.QueryRefused;
        }
    }

    /// Every user but the first admin is readonly, in SHOW USERS and in what a
    /// login may do. `want` of them.
    fn expectReadOnly(self: *const Server, aa: std.mem.Allocator, when: []const u8, want: usize) !void {
        var r = try self.run(util.defaultUsername(), util.defaultPassword(), "SHOW USERS");
        defer r.deinit(A);
        try testing.expect(r.error_code == null);
        const name_at = column(r, "username") orelse return error.NoUsernameColumn;
        const role_at = column(r, "role") orelse return error.NoRoleColumn;
        var seen: usize = 0;
        var wrong: usize = 0;
        for (r.rows) |row| {
            const name = row[name_at].string;
            if (std.mem.eql(u8, name, util.defaultUsername())) continue;
            seen += 1;
            if (!std.ascii.eqlIgnoreCase(row[role_at].string, "readonly")) {
                wrong += 1;
                std.debug.print("{s}: SHOW USERS says {s} is {s}\n", .{ when, name, row[role_at].string });
            }
            for ([_][]const u8{ "SHOW USERS", "CREATE (:Written)" }) |q| {
                var got = try self.run(try aa.dupe(u8, name), password, q);
                defer got.deinit(A);
                const code = got.error_code orelse "none";
                if (std.mem.eql(u8, code, "42501")) continue;
                wrong += 1;
                std.debug.print("{s}: `{s}` as {s} answered {s}\n", .{ when, q, name, code });
            }
        }
        try testing.expectEqual(want, seen);
        if (wrong > 0) return error.RoleInherited;
    }

    fn column(r: util.ExecResult, name: []const u8) ?usize {
        for (r.columns, 0..) |c, i| if (std.mem.eql(u8, c, name)) return i;
        return null;
    }
};

/// Delete what a start would load instead of reading the engine.
fn deleteSnapshots(aa: std.mem.Allocator, data_dir: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, data_dir, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(aa);
    defer walker.deinit();
    var paths: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |e| {
        const name = std.fs.path.basename(e.path);
        if (std.mem.startsWith(u8, name, "idmap") or std.mem.startsWith(u8, name, "id_map") or std.mem.startsWith(u8, name, "hydration_")) try paths.append(aa, try aa.dupe(u8, e.path));
    }
    var id_maps: usize = 0;
    for (paths.items) |p| {
        std.debug.print("deleted {s}\n", .{p});
        if (std.mem.startsWith(u8, std.fs.path.basename(p), "id")) id_maps += 1;
        try dir.deleteFile(io, p);
    }
    try testing.expect(id_maps > 0);
}

test "no user inherits the role of a dropped user" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    std.Io.Dir.cwd().access(io, binary_path, .{}) catch return error.GeodeBinaryMissing;
    var arena = std.heap.ArenaAllocator.init(A);
    defer arena.deinit();
    const aa = arena.allocator();
    const data_dir = try std.fmt.allocPrint(aa, "/tmp/geode-dropped-role-{d}", .{try util.getRandomPort()});
    std.Io.Dir.cwd().deleteTree(io, data_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, data_dir);
    defer std.Io.Dir.cwd().deleteTree(io, data_dir) catch {};

    var made: usize = 0;
    for ([_]End{ .clean, .sigkill, .sigkill_without_snapshots }) |end| {
        var s = try Server.start(aa, data_dir);
        for (0..rounds) |_| {
            made += 1;
            const boss = try std.fmt.allocPrint(aa, "boss{d}", .{made});
            try s.admin(try std.fmt.allocPrint(aa, "CREATE USER {s} SET PASSWORD '{s}' ROLE admin", .{ boss, password }));
            try s.admin(try std.fmt.allocPrint(aa, "DROP USER {s}", .{boss}));
        }
        // Their ids go unused once more: the server comes back before others
        // are created.
        s.stop(end);
        if (end == .sigkill_without_snapshots) try deleteSnapshots(aa, data_dir);
        s = try Server.start(aa, data_dir);
        for (0..users_per_round) |i| {
            try s.admin(try std.fmt.allocPrint(aa, "CREATE USER {s}{d} SET PASSWORD '{s}' ROLE readonly", .{ @tagName(end), i, password }));
        }
        const want = (@as(usize, @intFromEnum(end)) + 1) * users_per_round;
        try s.expectReadOnly(aa, "live", want);
        s.stop(end);
        if (end == .sigkill_without_snapshots) try deleteSnapshots(aa, data_dir);
        s = try Server.start(aa, data_dir);
        defer s.stop(.clean);
        try s.expectReadOnly(aa, @tagName(end), want);
    }
}
