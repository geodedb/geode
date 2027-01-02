// Audit 2026-12-22, round 4, C1: the cluster id and the join number on disk.
// Each is there before the frame that says it, whatever step a crash or a
// full disk comes at; a store beside another cluster's log and a damaged file
// are refused.
//
// CANARY: REQ=REQ-AUDIT-C1-CLUSTER-ID; FEATURE="DistributedCluster"; ASPECT=MembershipFiles; STATUS=TESTED; TEST=tests/test_audit_raft_membership_files.zig; OWNER=distributed; UPDATED=2026-12-23

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const logging = @import("logging");
const test_scratch = @import("test_scratch.zig");
const membership = geode.distributed.raft_membership;
const Membership = membership.Membership;

const a = testing.allocator;
const io = std.Io.Threaded.global_single_threaded.io();
const X: u64 = 0x1111;
const Y: u64 = 0x2222;

const Env = struct {
    root: test_scratch.ScratchDir,
    data: []u8,
    raft: []u8,

    fn init() !Env {
        logging.init(.{ .level = .fatal });
        logging.setLevel(.fatal);
        var root = try test_scratch.ScratchDir.create("audit-raft-membership");
        errdefer root.remove();
        const data = try std.fmt.allocPrint(a, "{s}/data", .{root.path()});
        const raft = try std.fmt.allocPrint(a, "{s}/raft", .{data});
        try std.Io.Dir.cwd().createDirPath(io, raft);
        return .{ .root = root, .data = data, .raft = raft };
    }
    fn deinit(self: *Env) void {
        a.free(self.data);
        a.free(self.raft);
        self.root.remove();
    }
    fn load(self: *Env) !Membership {
        return Membership.load(a, 3, .{ .raft = self.raft, .data = self.data });
    }
    fn delete(self: *Env, dir: []const u8, name: []const u8) !void {
        _ = self;
        const path = try std.fs.path.join(a, &.{ dir, name });
        defer a.free(path);
        try std.Io.Dir.cwd().deleteFile(io, path);
    }
};

test "C1: the id, the join number and the admissions outlast a restart" {
    var env = try Env.init();
    defer env.deinit();
    {
        var m = try env.load();
        defer m.deinit();
        try testing.expectEqual(membership.Says{}, m.says());
        try m.drawNumber(7, "test");
        try m.apply(.{ .cluster_id = X });
        try m.apply(.{ .admit = .{ .node = 2, .number = 9 } });
    }
    {
        var m = try env.load();
        defer m.deinit();
        try testing.expectEqual(membership.Says{ .cluster = X, .join = 7 }, m.says());
        try testing.expect(m.isAdmitted(.{ .node = 2, .number = 9 }));
        // Another node's admission, and an old one of its own, change nothing.
        try m.apply(.{ .admit = .{ .node = 3, .number = 6 } });
        try testing.expectEqual(@as(u64, 7), m.says().join);
        try m.apply(.{ .admit = .{ .node = 3, .number = 7 } });
        try testing.expectEqual(@as(u64, 0), m.says().join);
        // A new loss voids it.
        try m.drawNumber(8, "test");
        try testing.expect(!m.isAdmitted(.{ .node = 3, .number = 8 }));
        // A cluster has one id.
        try m.apply(.{ .cluster_id = Y });
        try testing.expectEqual(X, m.says().cluster);
    }
    var m = try env.load();
    defer m.deinit();
    try testing.expectEqual(membership.Says{ .cluster = X, .join = 8 }, m.says());
}

test "C1: what a node says is on disk first, whichever file a crash or a full disk leaves out" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var env = try Env.init();
    defer env.deinit();
    {
        var m = try env.load();
        defer m.deinit();
        const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
        std.posix.sigaction(.XFSZ, &ignore, null);
        const before = try std.posix.getrlimit(.FSIZE);
        try std.posix.setrlimit(.FSIZE, .{ .cur = 0, .max = before.max });
        const drawn = m.drawNumber(7, "test");
        const taken = m.apply(.{ .cluster_id = X });
        try std.posix.setrlimit(.FSIZE, before);
        try testing.expect(std.meta.isError(drawn));
        try testing.expect(std.meta.isError(taken));
        try testing.expectEqual(membership.Says{}, m.says());
        try m.apply(.{ .cluster_id = X });
    }
    // Ended between the two files: only the store's names the cluster.
    try env.delete(env.raft, Membership.raft_file);
    {
        var m = try env.load();
        defer m.deinit();
        try testing.expectEqual(X, m.says().cluster);
        try m.apply(.{ .admit = .{ .node = 2, .number = 9 } });
    }
    // The log's names it alone: the store was put back from before.
    try env.delete(env.data, Membership.data_file);
    var m = try env.load();
    defer m.deinit();
    try testing.expectEqual(X, m.says().cluster);
}

test "C1: a store beside another cluster's log, and a damaged file, are refused" {
    var env = try Env.init();
    defer env.deinit();
    var other = try Env.init();
    defer other.deinit();
    for ([_]*Env{ &env, &other }, [_]u64{ X, Y }) |e, id| {
        var m = try e.load();
        defer m.deinit();
        try m.apply(.{ .cluster_id = id });
    }
    try testing.expectError(error.RaftStoreNotThisLog, Membership.load(a, 3, .{ .raft = env.raft, .data = other.data }));
    const path = try std.fs.path.join(a, &.{ env.raft, Membership.raft_file });
    defer a.free(path);
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4096));
    defer a.free(text);
    text[text.len / 2] ^= 1;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });
    try testing.expectError(error.RaftStoreBaseDamaged, env.load());
}

test "C1: a snapshot carries the id and the admissions" {
    var from = try Membership.load(a, 1, null);
    defer from.deinit();
    try from.apply(.{ .cluster_id = X });
    try from.apply(.{ .admit = .{ .node = 3, .number = 7 } });
    var section: std.ArrayList(u8) = .empty;
    defer section.deinit(a);
    try from.snapshotSection(&section, a);
    try testing.expectEqual(section.items.len, membership.sectionLen(section.items).?);

    var env = try Env.init();
    defer env.deinit();
    {
        var m = try env.load();
        defer m.deinit();
        try m.drawNumber(7, "test");
        for (0..2) |_| try m.takeSnapshotSection(section.items);
        try testing.expectError(error.InvalidSnapshot, m.takeSnapshotSection(section.items[0 .. section.items.len - 1]));
    }
    var m = try env.load();
    defer m.deinit();
    try testing.expectEqual(membership.Says{ .cluster = X }, m.says());
    try testing.expect(m.isAdmitted(.{ .node = 3, .number = 7 }));
}
