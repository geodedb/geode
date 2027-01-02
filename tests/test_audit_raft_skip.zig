// Audit 2026-12-22, I2: `GEODE_RAFT_SKIP_INDEX`. A Raft node paused at a
// committed entry it cannot apply skips exactly that entry when an operator
// names it, records it before it goes on, and skips it again after a restart,
// also where the entry would apply by then.
//
// CANARY: REQ=REQ-AUDIT-I2-SKIP-ENTRY; FEATURE="Raft Consensus Apply"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_raft_skip.zig; OWNER=distributed; UPDATED=2026-12-22

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const logging = @import("logging");
const test_scratch = @import("test_scratch.zig");

const raft_consensus = geode.distributed.raft_consensus;
const raft_skip = geode.distributed.raft_skip;
const raft_lib = geode.distributed.raft;
const RaftNode = raft_consensus.RaftNode;
const Peer = raft_consensus.Peer;
const io = std.Io.Threaded.global_single_threaded.io();

var g_applied: [16]u64 = undefined;
var g_applied_len: usize = 0;
var g_fail_index: u64 = 0;
var g_fail_error: anyerror = error.AuditUnclassified;

fn apply(allocator: std.mem.Allocator, _: raft_consensus.Command, index: u64) anyerror![]u8 {
    if (index == g_fail_index) return g_fail_error;
    g_applied[g_applied_len] = index;
    g_applied_len += 1;
    return allocator.alloc(u8, 0);
}

fn expectApplied(want: []const u64) !void {
    try testing.expectEqualSlices(u64, want, g_applied[0..g_applied_len]);
}

const Node = struct {
    peers: [1]Peer = .{.{ .id = 2, .endpoint = "127.0.0.1", .port = 1, .last_contact = 0 }},
    raft: *RaftNode = undefined,

    fn start(self: *Node, dir: ?[]const u8) !void {
        logging.init(.{ .level = .fatal });
        logging.setLevel(.fatal);
        g_applied_len = 0;
        self.raft = try RaftNode.initWithStorageDir(testing.allocator, 1, &self.peers, 60_000, dir);
        self.raft.apply_callback = apply;
        self.raft.snapshot_policy = raft_consensus.SnapshotPolicy.disabled;
    }

    fn stop(self: *Node) void {
        self.raft.deinit();
        testing.allocator.destroy(self.raft);
    }

    /// The leader's entries 1 to `last`, all committed; those the node's log
    /// has already only commit.
    fn lead(self: *Node, last: u64) !void {
        var buf: [8]raft_lib.Entry = undefined;
        for (buf[0..last], 1..) |*e, i| e.* = .{ .index = i, .term = 1, .kind = .normal, .data = &.{ 1, 'x' } };
        try self.raft.stepInner(2, .{ .append_entries = .{ .term = 1, .leader_id = 2, .prev_log_index = 0, .prev_log_term = 0, .entries = buf[0..last], .leader_commit = last } });
        for (0..200) |_| try self.raft.tick();
    }
};

test "I2: the named entry is skipped once, recorded, and skipped again after every restart" {
    var scratch = try test_scratch.ScratchDir.create("audit-raft-skip");
    defer scratch.remove();
    const dir = try std.fmt.allocPrint(testing.allocator, "{s}/raft", .{scratch.path()});
    defer testing.allocator.free(dir);
    g_fail_index = 2;
    g_fail_error = error.AuditUnclassified;
    {
        var n: Node = .{};
        try n.start(dir);
        defer n.stop();
        try n.lead(4);
        try expectApplied(&.{1});
        try testing.expectEqual(@as(?u64, 2), n.raft.pausedAt().?.entry_index);
    }
    {
        var n: Node = .{};
        try n.start(dir);
        defer n.stop();
        try n.raft.requestSkip(2);
        try n.lead(4);
        try expectApplied(&.{ 1, 3, 4 });
        try testing.expectEqual(@as(u64, 4), n.raft.appliedIndex());
        try testing.expect(n.raft.pausedAt() == null);
    }
    // The cause is gone, and the entry stays skipped: with the setting still
    // there, and without it.
    g_fail_index = 0;
    for ([_]bool{ true, false }) |still_set| {
        var n: Node = .{};
        try n.start(dir);
        defer n.stop();
        if (still_set) try n.raft.requestSkip(2);
        try testing.expectEqual(@as(u64, 1), n.raft.skips.count.load(.monotonic));
        try n.lead(5);
        try expectApplied(&.{ 1, 3, 4, 5 });
    }
    // A record that cannot be read refuses the start.
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ dir, raft_skip.file_name });
    defer testing.allocator.free(path);
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, testing.allocator, .limited(4096));
    defer testing.allocator.free(text);
    text[std.mem.indexOf(u8, text, "\n2 ").? + 1] = '3';
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });
    var n: Node = .{};
    try testing.expectError(error.RaftSkipRecordDamaged, n.start(dir));
}

test "I2: a node paused at another entry, one that can apply the entry, and one whose applies are halted skip nothing" {
    const Case = struct { fail_index: u64, fail_error: anyerror, named: u64, applied: []const u64 };
    for ([_]Case{
        .{ .fail_index = 2, .fail_error = error.AuditUnclassified, .named = 3, .applied = &.{1} },
        .{ .fail_index = 0, .fail_error = error.AuditUnclassified, .named = 2, .applied = &.{ 1, 2, 3, 4 } },
        .{ .fail_index = 2, .fail_error = error.ReplicatedApplyHalted, .named = 2, .applied = &.{1} },
    }) |c| {
        var scratch = try test_scratch.ScratchDir.create("audit-raft-skip-refused");
        defer scratch.remove();
        const dir = try std.fmt.allocPrint(testing.allocator, "{s}/raft", .{scratch.path()});
        defer testing.allocator.free(dir);
        g_fail_index = c.fail_index;
        g_fail_error = c.fail_error;
        var n: Node = .{};
        try n.start(dir);
        defer n.stop();
        try n.raft.requestSkip(c.named);
        try n.lead(4);
        try expectApplied(c.applied);
        // The pause ends later: the setting is used up, entry 3 is applied.
        g_fail_index = 0;
        for (0..200) |_| try n.raft.tick();
        try expectApplied(&.{ 1, 2, 3, 4 });
        const path = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ dir, raft_skip.file_name });
        defer testing.allocator.free(path);
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, path, .{}));
    }
}

test "I2: only an index is taken for the setting, and only with Raft storage on disk" {
    try testing.expectEqual(@as(?u64, 17), try raft_skip.parseIndex(" 17\n"));
    try testing.expectEqual(@as(?u64, null), try raft_skip.parseIndex(""));
    for ([_][]const u8{ "0", "-1", "17x", "17,18" }) |bad| {
        try testing.expectError(error.RaftSkipIndexInvalid, raft_skip.parseIndex(bad));
    }
    g_fail_index = 0;
    var n: Node = .{};
    try n.start(null);
    defer n.stop();
    try testing.expectError(error.RaftSkipNeedsDurableStorage, n.raft.requestSkip(1));
}

test "I7: the raft-log check names the entries this build would not apply" {
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("audit-raft-log-check");
    defer scratch.remove();
    const dir = try std.fmt.allocPrint(a, "{s}/raft", .{scratch.path()});
    defer a.free(dir);
    const check = geode.distributed.raft_log_check;
    // Not a cluster member.
    try testing.expect((try check.scan(a, dir)).ok());

    const good = try raft_consensus.serializeCommand(a, .{ .graph_mutation = .{ .graph = "g", .mutation_type = .delete, .data = "d", .txn_id = null } });
    defer a.free(good);
    const newer = try raft_consensus.versionedCommand(a, raft_consensus.COMMAND_VERSION + 1, good);
    defer a.free(newer);
    g_fail_index = 0;
    {
        var n: Node = .{};
        try n.start(dir);
        defer n.stop();
        const entries = [_]raft_lib.Entry{
            .{ .index = 1, .term = 1, .kind = .normal, .data = "" }, // a leader's no-op
            .{ .index = 2, .term = 1, .kind = .normal, .data = good },
            .{ .index = 3, .term = 1, .kind = .normal, .data = &.{ 1, 2, 200 } }, // rewritten
            .{ .index = 4, .term = 1, .kind = .normal, .data = &.{ 2, 200 } },
            .{ .index = 5, .term = 1, .kind = .normal, .data = newer },
        };
        try n.raft.stepInner(2, .{ .append_entries = .{ .term = 1, .leader_id = 2, .prev_log_index = 0, .prev_log_term = 0, .entries = &entries, .leader_commit = 0 } });
    }
    const report = try check.scan(a, dir);
    try testing.expect(!report.ok());
    try testing.expectEqual(@as(u64, 5), report.entries);
    try testing.expectEqualSlices(u64, &.{3}, report.rewritten.indexes());
    try testing.expectEqualSlices(u64, &.{4}, report.undecodable.indexes());
    try testing.expectEqualSlices(u64, &.{5}, report.newer_version.indexes());
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    try report.writeJson(&aw.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, aw.written(), .{});
    defer parsed.deinit();
    try testing.expectEqual(false, parsed.value.object.get("raft_log_ok").?.bool);
}

// Round 5, I2: the proof that a cluster that was never formed holds nothing.
test "I2: the raft-log check says whether a log holds nothing but a cluster's own entries" {
    const a = testing.allocator;
    const check = geode.distributed.raft_log_check;
    const membership = geode.distributed.raft_membership;
    var id: [22]u8 = undefined;
    var admit: [22]u8 = undefined;
    const good = try raft_consensus.serializeCommand(a, .{ .graph_mutation = .{ .graph = "g", .mutation_type = .delete, .data = "d", .txn_id = null } });
    defer a.free(good);
    const own = [_][]const u8{ "", membership.encode(.{ .cluster_id = 7 }, &id), membership.encode(.{ .admit = .{ .node = 2, .number = 9 } }, &admit) };
    const Case = struct { data: []const []const u8, snapshot: bool = false, only: bool };
    for ([_]Case{
        .{ .data = &own, .only = true },
        .{ .data = &.{ "", good }, .only = false },
        .{ .data = &.{ "", &.{ 2, 200 } }, .only = false },
        .{ .data = &own, .snapshot = true, .only = false }, // what it covers cannot be seen
    }) |case| {
        var scratch = try test_scratch.ScratchDir.create("audit-raft-log-own");
        defer scratch.remove();
        const dir = try std.fmt.allocPrint(a, "{s}/raft", .{scratch.path()});
        defer a.free(dir);
        // No log is no proof: it may have been emptied.
        try testing.expect(!(try check.scan(a, dir)).only_cluster_entries);
        {
            g_fail_index = 0;
            var n: Node = .{};
            try n.start(dir);
            defer n.stop();
            var entries: [3]raft_lib.Entry = undefined;
            for (case.data, 1..) |d, i| entries[i - 1] = .{ .index = i, .term = 1, .kind = .normal, .data = d };
            try n.raft.stepInner(2, .{ .append_entries = .{ .term = 1, .leader_id = 2, .prev_log_index = 0, .prev_log_term = 0, .entries = entries[0..case.data.len], .leader_commit = if (case.snapshot) 2 else 0 } });
            if (case.snapshot) try n.raft.inner.reportSnapshot("s");
        }
        const report = try check.scan(a, dir);
        try testing.expectEqual(case.only, report.only_cluster_entries);
        var aw: std.Io.Writer.Allocating = .init(a);
        defer aw.deinit();
        try report.writeJson(&aw.writer);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, aw.written(), .{});
        defer parsed.deinit();
        try testing.expectEqual(case.only, parsed.value.object.get("only_cluster_entries").?.bool);
    }
}

test "R2: a record of another term does not skip the entry now at its index" {
    var scratch = try test_scratch.ScratchDir.create("audit-raft-skip-term");
    defer scratch.remove();
    const dir = try std.fmt.allocPrint(testing.allocator, "{s}/raft", .{scratch.path()});
    defer testing.allocator.free(dir);
    try std.Io.Dir.cwd().createDirPath(io, dir);
    {
        var other = try raft_skip.SkippedEntries.load(testing.allocator, dir);
        defer other.deinit();
        try other.record(.{ .index = 2, .term = 7 });
    }
    g_fail_index = 0;
    var n: Node = .{};
    try n.start(dir);
    defer n.stop();
    try n.lead(3);
    try expectApplied(&.{ 1, 2, 3 });
}

test "R2: an entry held during a snapshot is skipped by its own term" {
    var scratch = try test_scratch.ScratchDir.create("audit-raft-skip-held");
    defer scratch.remove();
    const dir = try std.fmt.allocPrint(testing.allocator, "{s}/raft", .{scratch.path()});
    defer testing.allocator.free(dir);
    try std.Io.Dir.cwd().createDirPath(io, dir);
    {
        var other = try raft_skip.SkippedEntries.load(testing.allocator, dir);
        defer other.deinit();
        try other.record(.{ .index = 2, .term = 7 });
        try other.record(.{ .index = 3, .term = 1 });
    }
    g_fail_index = 0;
    var n: Node = .{};
    try n.start(dir);
    defer n.stop();
    n.raft.applies_held = true;
    try n.lead(4);
    try expectApplied(&.{});
    n.raft.applies_held = false;
    for (0..50) |_| try n.raft.tick();
    try expectApplied(&.{ 1, 2, 4 });
}
