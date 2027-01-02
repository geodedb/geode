// The working copy of `geode storage verify` (2026-12-22 audit): the server's
// key and password files were in it, and a verify that was killed left it, with
// them, beside the data directory for good.
//
// CANARY: REQ=REQ-AUDIT-LIVE-VERIFY-COPY; FEATURE="Storage CLI"; ASPECT=NoSecretsNoLeftovers; STATUS=TESTED; TEST=tests/test_audit_live_verify_copy.zig; OWNER=storage; UPDATED=2026-12-24
const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const geode_test_bin = @import("geode_test_bin");

const graph_store = geode.graph_store;
const G = graph_store.DEFAULT_GRAPH_NAME;
const gpa = testing.allocator;
const io = testing.io;
const Dir = std.Io.Dir;

const secrets = [_][]const u8{ "server.key", "server.crt", ".geode_hmac_key", ".geode_admin_password" };
const seed = "audit.jsonl.key";
/// That of a log which GEODE_AUDIT_LOG_PATH names.
const other_seed = "trail.log.key";
const owner = "geode-storage-verify";

const World = struct {
    tmp: testing.TmpDir,
    /// Absolute.
    root: []u8,
    data: []u8,

    fn init() !World {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const rel = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
        defer gpa.free(rel);
        const real = try Dir.cwd().realPathFileAlloc(io, rel, gpa);
        defer gpa.free(real);
        const root = try gpa.dupe(u8, real);
        errdefer gpa.free(root);
        const data = try std.fs.path.join(gpa, &.{ root, "data" });
        errdefer gpa.free(data);
        try Dir.cwd().createDirPath(io, data);
        graph_store.deinitGlobalStore();
        const store = try graph_store.initGlobalStore(gpa, data);
        for (0..200) |_| _ = try store.createNodeWithGraphAndTenant(&.{"N"}, G, graph_store.DEFAULT_TENANT_ID);
        try graph_store.getGlobalAdapter().?.checkpointAll();
        graph_store.deinitGlobalStore();
        graph_store.setDataDirOverride(gpa, null);
        var d = try Dir.cwd().openDir(io, data, .{});
        defer d.close(io);
        for (secrets) |s| try d.writeFile(io, .{ .sub_path = s, .data = "secret" });
        try d.createDir(io, "audit", .default_dir);
        try d.writeFile(io, .{ .sub_path = "audit/" ++ seed, .data = "secret" });
        try d.writeFile(io, .{ .sub_path = "audit/" ++ other_seed, .data = "secret" });
        try d.writeFile(io, .{ .sub_path = "audit/trail.log.pub", .data = "public" });
        return .{ .tmp = tmp, .root = root, .data = data };
    }

    fn deinit(self: *World) void {
        gpa.free(self.data);
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn env(_: *World) !std.process.Environ.Map {
        var map = std.process.Environ.Map.init(gpa);
        try map.put("HOME", "/nonexistent");
        return map;
    }

    fn verify(self: *World) !void {
        var map = try self.env();
        defer map.deinit();
        const r = try std.process.run(gpa, io, .{ .argv = &.{ geode_test_bin.geode_exe, "storage", "verify", "--data-dir", self.data }, .environ_map = &map, .stdout_limit = .limited(1 << 22), .stderr_limit = .limited(1 << 22) });
        defer gpa.free(r.stdout);
        defer gpa.free(r.stderr);
        if (r.term == .exited and r.term.exited == 0) return;
        std.debug.print("{any}\n{s}{s}\n", .{ r.term, r.stdout, r.stderr });
        return error.VerifyFailed;
    }

    fn isWork(name: []const u8) bool {
        return std.mem.startsWith(u8, name, "data.verify-");
    }

    fn works(self: *World) !usize {
        var n: usize = 0;
        var it = self.tmp.dir.iterate();
        while (try it.next(io)) |e| n += @intFromBool(isWork(e.name));
        return n;
    }

    /// Kills a verify once its copy is made, and returns the directory it
    /// left. Null when it was too fast.
    fn killedVerify(self: *World) !?[]u8 {
        var map = try self.env();
        defer map.deinit();
        var child = try std.process.spawn(io, .{ .argv = &.{ geode_test_bin.geode_exe, "storage", "verify", "--data-dir", self.data }, .environ_map = &map, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
        const pid = child.id.?;
        for (0..60_000) |_| {
            if (try self.copied()) break;
            var status: u32 = 0;
            if (std.os.linux.wait4(pid, &status, std.os.linux.W.NOHANG, null) == @as(usize, @intCast(pid))) {
                child.id = null;
                return null;
            }
            io.sleep(.fromMicroseconds(200), .awake) catch {};
        }
        child.kill(io);
        var it = self.tmp.dir.iterate();
        while (try it.next(io)) |e| if (isWork(e.name) and e.kind == .directory) return try gpa.dupe(u8, e.name);
        return null;
    }

    /// The copy has every entry of the data directory that belongs in it.
    fn copied(self: *World) !bool {
        var it = self.tmp.dir.iterate();
        while (try it.next(io)) |e| {
            if (!isWork(e.name)) continue;
            var work = self.tmp.dir.openDir(io, e.name, .{}) catch continue;
            defer work.close(io);
            var store = work.openDir(io, "store", .{}) catch continue;
            defer store.close(io);
            var src = try Dir.cwd().openDir(io, self.data, .{ .iterate = true });
            defer src.close(io);
            var in = src.iterate();
            const whole = while (try in.next(io)) |f| {
                const left_out = for (secrets ++ [_][]const u8{ "backups", "raft", ".geode.lock" }) |s| {
                    if (std.mem.eql(u8, s, f.name)) break true;
                } else false;
                if (!left_out) store.access(io, f.name, .{}) catch break false;
            } else true;
            if (whole) return true;
        }
        return false;
    }
};

fn hasSecret(dir: Dir) !bool {
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |e| {
        for (secrets ++ [_][]const u8{ seed, other_seed }) |s| if (std.mem.eql(u8, s, e.basename)) {
            std.debug.print("in the copy: {s}\n", .{e.path});
            return true;
        };
    }
    return false;
}

test "verify reads no key, password or audit seed file" {
    if (std.os.linux.geteuid() == 0) return error.SkipZigTest; // modes do not bind root
    var w = try World.init();
    defer w.deinit();
    var d = try Dir.cwd().openDir(io, w.data, .{});
    defer d.close(io);
    // Reading one would be named as a file that cannot be read.
    for (secrets ++ [_][]const u8{ "audit/" ++ seed, "audit/" ++ other_seed }) |s| try d.setFilePermissions(io, s, .fromMode(0), .{});
    try w.verify();
    try testing.expectEqual(@as(usize, 0), try w.works());
}

test "the next verify deletes what a killed one left, and nothing else" {
    var w = try World.init();
    defer w.deinit();
    const left = for (0..20) |_| {
        if (try w.killedVerify()) |name| break name;
    } else return error.VerifyAlwaysTooFast;
    defer gpa.free(left);
    const tmp = w.tmp.dir;
    {
        var work = try tmp.openDir(io, left, .{ .iterate = true });
        defer work.close(io);
        try testing.expect(!try hasSecret(work));
    }
    // Not ours: no owner, another store's, one in use, other names, and a link.
    const stays = [_][]const u8{ "data.verify-0000000000000001", "data.verify-0000000000000002", "data.verify-0000000000000003", "data.verify-1", "data.verify-000000000000000g", "other.verify-0000000000000001" };
    for (stays, 0..) |name, i| {
        try tmp.createDir(io, name, .default_dir);
        const path = try std.fs.path.join(gpa, &.{ name, owner });
        defer gpa.free(path);
        const longer = try std.fmt.allocPrint(gpa, "{s}2", .{w.data});
        defer gpa.free(longer);
        if (i != 0) try tmp.writeFile(io, .{ .sub_path = path, .data = if (i == 1) longer else w.data });
    }
    const used = try tmp.openFile(io, stays[2] ++ "/" ++ owner, .{ .mode = .read_write, .lock = .exclusive });
    defer used.close(io);
    try tmp.writeFile(io, .{ .sub_path = "data.verify-0000000000000004", .data = "a file" });
    try tmp.symLink(io, stays[4], "data.verify-0000000000000005", .{ .is_directory = true });

    try w.verify();
    try testing.expectError(error.FileNotFound, tmp.access(io, left, .{}));
    for (stays ++ [_][]const u8{ "data.verify-0000000000000004", "data.verify-0000000000000005" }) |name| {
        errdefer std.debug.print("gone: {s}\n", .{name});
        try tmp.access(io, name, .{});
    }
}
