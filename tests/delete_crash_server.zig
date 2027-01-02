// A real `geode serve` that kills itself (SIGKILL) right after its (n+1)th edge
// of a type was deleted in the engine (`statement_undo.testKillAfterEdgeDelete`).
//
// CANARY: REQ=REQ-NODE-DELETE-CRASH-ATOMIC; FEATURE="TransactionManagement"; ASPECT=KilledServerHarness; STATUS=TESTED; TEST=tests/test_audit_delete_crash.zig; OWNER=storage; UPDATED=2026-12-24

const std = @import("std");
const testing = std.testing;
const util = @import("proto_test_util.zig");

const A = testing.allocator;
const binary_path = @import("geode_test_bin").geode_exe;
pub const password = "Correct Horse Battery Staple Seven";
pub const io = std.Io.Threaded.global_single_threaded.io();

pub const Server = struct {
    proc: util.ServerHandle,
    addr: []const u8,

    pub fn start(aa: std.mem.Allocator, data_dir: []const u8, env: ?[]const []const u8) !Server {
        const addr = try util.formatAddr(aa, try util.getRandomPort());
        var proc = try util.spawnServer(A, &.{ binary_path, "serve", "--listen", addr, "--data-dir", data_dir }, env);
        errdefer proc.deinit();
        util.waitForServerReady(A, addr, 180_000) catch |err| {
            proc.reportStartupFailure(err);
            return err;
        };
        return .{ .proc = proc, .addr = addr };
    }

    pub fn exec(self: *Server, user: []const u8, pw: []const u8, query: []const u8) !util.ExecResult {
        var c = try util.QuicProtoClient.connect(A, self.addr);
        defer c.deinit();
        c.watchServerLiveness(self.proc.child.id orelse return error.NoServerPid);
        var h = try c.hello(A, user, pw);
        defer h.deinit(A);
        if (!h.success) return error.HelloRefused;
        return c.executeAndCollect(A, query, util.emptyParams(), 100);
    }

    pub fn ok(self: *Server, query: []const u8) !void {
        var r = try self.exec(util.defaultUsername(), util.defaultPassword(), query);
        defer r.deinit(A);
        if (r.error_code) |c| {
            std.debug.print("`{s}`: {s} {?s}\n", .{ query, c, r.error_message });
            return error.QueryRefused;
        }
    }

    pub fn count(self: *Server, query: []const u8) !i64 {
        var r = try self.exec(util.defaultUsername(), util.defaultPassword(), query);
        defer r.deinit(A);
        if (r.error_code) |c| {
            std.debug.print("`{s}`: {s} {?s}\n", .{ query, c, r.error_message });
            return error.QueryRefused;
        }
        return r.rows[0][0].int;
    }

    /// Runs `query`, which must end the server.
    pub fn dies(self: *Server, query: []const u8) !void {
        if (self.exec(util.defaultUsername(), util.defaultPassword(), query)) |res| {
            var r = res;
            defer r.deinit(A);
            std.debug.print("`{s}` answered ({s})\n", .{ query, r.error_code orelse "no error" });
            return error.CrashPointDidNotFire;
        } else |_| {}
        var path: [64]u8 = undefined;
        const stat_path = try std.fmt.bufPrint(&path, "/proc/{d}/stat", .{self.proc.child.id orelse return});
        for (0..400) |_| {
            var buf: [512]u8 = undefined;
            const stat = std.Io.Dir.cwd().readFile(io, stat_path, &buf) catch return;
            const paren = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return error.BadStat;
            if (stat.len > paren + 2 and stat[paren + 2] == 'Z') return;
            io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
        return error.CrashPointDidNotFire;
    }
};

pub fn dataDir(aa: std.mem.Allocator) ![]const u8 {
    const dir = try std.fmt.allocPrint(aa, "/tmp/geode-delete-crash-{d}", .{try util.getRandomPort()});
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);
    return dir;
}

pub fn armed(aa: std.mem.Allocator, edge_type: []const u8, after: usize) ![]const []const u8 {
    return aa.dupe([]const u8, &.{
        try std.fmt.allocPrint(aa, "GEODE_TEST_STATEMENT_KILL_KEY={s}", .{edge_type}),
        try std.fmt.allocPrint(aa, "GEODE_TEST_STATEMENT_KILL_AFTER={d}", .{after}),
    });
}
