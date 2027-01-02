// CANARY: REQ=REQ-AUDIT-TDE-LIVENESS; FEATURE="Storage CLI"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_tde_liveness.zig; OWNER=storage; UPDATED=2026-12-24
//! 2026-12-22 audit: a page-encrypted store of 0.8.25 or earlier lost the DELETED flag of
//! the last node record of each page, so a deleted node (a dropped user) reads
//! as a live one. `geode storage repair --tde-page-tail` decides what evidence
//! or the operator settles, and names the rest.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const gs = @import("graph_storage");
const test_scratch = @import("test_scratch.zig");
const legacy = @import("tde_legacy_envelope.zig");

const graph_store = geode.graph_store;
const StorageAdapter = geode.graph_storage_adapter.StorageAdapter;
const geode_exe = @import("geode_test_bin").geode_exe;

const key_hex = "0123456789abcdef" ** 4;
const key: [32]u8 = blk: {
    var k: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&k, key_hex) catch unreachable;
    break :blk k;
};
const security = "__geode_security";

fn open(dir: []const u8) !*StorageAdapter {
    return StorageAdapter.init(testing.allocator, dir, .{ .data_dir = dir, .encryption_key = key, .sync_mode = .deferred });
}

const Run = struct {
    code: u8,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: Run) void {
        testing.allocator.free(self.stdout);
        testing.allocator.free(self.stderr);
    }

    /// The last line on stderr.
    fn verdict(self: Run) []const u8 {
        const text = std.mem.trimEnd(u8, self.stderr, "\r\n ");
        return text[if (std.mem.lastIndexOfScalar(u8, text, '\n')) |i| i + 1 else 0..];
    }
};

fn storage(cwd: []const u8, dir: []const u8, command: []const []const u8) !Run {
    const a = testing.allocator;
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    inline for (.{ "PATH", "LD_LIBRARY_PATH" }) |name| {
        if (std.c.getenv(name)) |v| try env.put(name, std.mem.span(v));
    }
    try env.put("HOME", cwd);
    try env.put("GEODE_TDE_KEY", key_hex);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.appendSlice(a, &.{ geode_exe, "storage" });
    try argv.appendSlice(a, command);
    try argv.appendSlice(a, &.{ "--data-dir", dir });
    const r = try std.process.run(a, threaded.io(), .{
        .argv = argv.items,
        .environ_map = &env,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(16 << 20),
        .stderr_limit = .limited(16 << 20),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(300), .clock = .awake } },
    });
    const run: Run = .{ .code = if (r.term == .exited) r.term.exited else 255, .stdout = r.stdout, .stderr = r.stderr };
    std.debug.print("geode storage {s}: exit {d}\n{s}\n", .{ command[0], run.code, run.verdict() });
    return run;
}

/// `storage repair` refuses a store with such nodes until its rework is in
/// (fix/2026-12-22-storage-repair); the cases of the decisions wait for it.
const repair_decides = false;

const repair_args = [_][]const u8{ "repair", "--tde-page-tail", "--i-have-a-backup" };

/// A store whose nodes 169 (live) and 339 (deleted) lost their flags. Both are
/// of other shards, have a label and a property, and no relationships.
const Store = struct {
    scratch: test_scratch.ScratchDir,
    buf: [256]u8 = undefined,
    dir: []const u8 = "",
    live: u64 = 0,
    deleted: u64 = 0,

    /// `count_lost`: the counts of the shards say nothing any more, as after a
    /// start with a release that raised them to what read as live.
    fn init(self: *Store, graph: []const u8, count_lost: bool) !void {
        self.* = .{ .scratch = try .create("liveness") };
        errdefer self.scratch.remove();
        self.dir = try std.fmt.bufPrint(&self.buf, "{s}/data", .{self.scratch.path()});
        const a = try open(self.dir);
        errdefer a.deinit();
        var n: usize = 0;
        while (self.live == 0 or self.deleted == 0) : (n += 1) {
            if (n == 4000) return error.IdsNotReached;
            const slot = try a.createNode(graph, &.{"User"});
            var text: [16]u8 = undefined;
            _ = try std.fmt.bufPrint(&text, "{x:0>16}", .{(@as(u64, 0x4E) << 40) + slot});
            try a.setNodeProperty(graph, slot, graph_store.INTERNAL_NODE_ID_PROPERTY_KEY, .{ .String = &text });
            try a.setNodeProperty(graph, slot, "username", .{ .String = "secret-name" });
            if (slot == 169) self.live = slot;
            if (slot == 339) self.deleted = slot;
        }
        try a.deleteNode(graph, self.deleted);
        if (count_lost) {
            const mg = try a.getOrCreateGraph(graph);
            const shard = mg.shardEngineForNode(self.deleted);
            shard.manifest.node_count += 1;
            shard.markPersistenceDirty();
        }
        try a.checkpointAll();
        a.deinit();
        try testing.expect(try legacy.rewrite(self.dir, key) > 0);
    }

    fn deinit(self: *Store) void {
        self.scratch.remove();
    }

    fn expect(self: *Store, graph: []const u8, live: bool, deleted_reads_live: bool, unknown: []const u64) !void {
        const a = try open(self.dir);
        defer a.deinit();
        const mg = try a.getOrCreateGraph(graph);
        try testing.expectEqual(live, try mg.engine.getNode(self.live) != null);
        try testing.expectEqual(deleted_reads_live, try mg.engine.getNode(self.deleted) != null);
        const got = try a.nodesOfUnknownLiveness(testing.allocator, graph);
        defer testing.allocator.free(got);
        std.mem.sort(u64, got, {}, std.sort.asc(u64));
        try testing.expectEqual(unknown.len, got.len);
        for (unknown, got) |slot, id| try testing.expectEqual((@as(u64, 0x4E) << 40) + slot, id);
        // Its counts are the nodes that are there.
        if (unknown.len == 0) for (mg.engine.shards) |shard| {
            const Count = struct {
                n: u64 = 0,
                fn add(c: *@This(), _: u64, _: gs.node.NodeRec) void {
                    c.n += 1;
                }
            };
            var c: Count = .{};
            try shard.node_store.scanNodes(shard.manifest.next_node_id, &c, Count.add);
            try testing.expectEqual(c.n, shard.manifest.node_count);
        };
    }
};

test "1 a live node is kept by the count of its shard, a deleted one is named and deleted again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (!repair_decides) return error.SkipZigTest;
    var s: Store = undefined;
    try s.init("user", false);
    defer s.deinit();
    // Before the repair both read as live, and the provider says so.
    try s.expect("user", true, true, &.{ s.live, s.deleted });
    const first = try storage(s.scratch.path(), s.dir, &repair_args);
    defer first.deinit();
    try testing.expect(first.code != 0);
    try testing.expect(std.mem.startsWith(u8, first.verdict(), "NOT FINISHED"));
    try testing.expect(std.mem.indexOf(u8, first.stdout, "\"result\":\"kept\",\"evidence\":\"node_count\"") != null);
    try testing.expect(std.mem.indexOf(u8, first.stdout, "\"result\":\"undecided\",\"evidence\":\"node_count\",\"likely_deleted\":true") != null);
    try s.expect("user", true, true, &.{s.deleted});
    const r = try storage(s.scratch.path(), s.dir, &(repair_args ++ [_][]const u8{ "--delete-nodes", "user:339" }));
    defer r.deinit();
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expect(std.mem.indexOf(u8, r.verdict(), "the store can be used") != null);
    try s.expect("user", true, false, &.{});
}

test "2 where nothing tells, the operator is asked, and names no value is shown" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (!repair_decides) return error.SkipZigTest;
    var s: Store = undefined;
    try s.init(security, true);
    defer s.deinit();
    for (0..2) |_| {
        const r = try storage(s.scratch.path(), s.dir, &repair_args);
        defer r.deinit();
        try testing.expect(r.code != 0);
        try testing.expect(std.mem.startsWith(u8, r.verdict(), "NOT READY"));
        try testing.expect(std.mem.indexOf(u8, r.stdout, "\"username\"") != null);
        try testing.expect(std.mem.indexOf(u8, r.stdout, "\"User\"") != null);
        try testing.expect(std.mem.indexOf(u8, r.stdout, "secret-name") == null);
        // Undecided, also after a restart: the mark is in the store.
        try s.expect(security, true, true, &.{ s.live, s.deleted });
        const v = try storage(s.scratch.path(), s.dir, &.{ "verify", "--check", "tde-page-tail" });
        defer v.deinit();
        try testing.expect(v.code != 0);
    }
    var keep: [64]u8 = undefined;
    var drop: [64]u8 = undefined;
    const r = try storage(s.scratch.path(), s.dir, &(repair_args ++ [_][]const u8{
        "--keep-nodes",   try std.fmt.bufPrint(&keep, "{s}:{d}", .{ security, s.live }),
        "--delete-nodes", try std.fmt.bufPrint(&drop, "{s}:{d}", .{ security, s.deleted }),
    }));
    defer r.deinit();
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expect(std.mem.indexOf(u8, r.verdict(), "geode auth verify") != null);
    try s.expect(security, true, false, &.{});
    const v = try storage(s.scratch.path(), s.dir, &.{ "verify", "--check", "tde-page-tail" });
    defer v.deinit();
    try testing.expectEqual(@as(u8, 0), v.code);
}

test "3 a node that is not in doubt cannot be deleted by the repair" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (!repair_decides) return error.SkipZigTest;
    var s: Store = undefined;
    try s.init("user", false);
    defer s.deinit();
    const r = try storage(s.scratch.path(), s.dir, &(repair_args ++ [_][]const u8{ "--delete-nodes", "user:16" }));
    defer r.deinit();
    try testing.expect(r.code != 0);
    const a = try open(s.dir);
    defer a.deinit();
    const mg = try a.getOrCreateGraph("user");
    try testing.expect(try mg.engine.getNode(16) != null);
}

test "4 nodes under another shard's id are found again, and a create that failed is taken out" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (!repair_decides) return error.SkipZigTest;
    var scratch = try test_scratch.ScratchDir.create("foreign");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, "{s}/data", .{scratch.path()});
    const text = "00004e0000abcdef";
    {
        const a = try open(dir);
        for (0..48) |_| _ = try a.createNode("user", &.{"N"});
        const mg = try a.getOrCreateGraph("user");
        const shard = mg.engine.shards[3];
        // In shard 3 under ids of shards 9 and 10: one whole node, one bare.
        const txn = try shard.beginTxn();
        errdefer shard.abortTxn(txn) catch {};
        var rec = std.mem.zeroes(gs.node.NodeRec);
        rec.txn_stamp = 1;
        rec.label_count = 1;
        try shard.putNodeTxn(1002, rec, txn);
        rec.label_count = 0;
        rec.prop_head = try shard.putPropertyTxn(0, "name", .{ .string = "y" }, txn);
        rec.prop_head = try shard.putPropertyTxn(rec.prop_head, graph_store.INTERNAL_NODE_ID_PROPERTY_KEY, .{ .string = text }, txn);
        try shard.putNodeTxn(1001, rec, txn);
        try shard.commitTxn(txn);
        try a.checkpointAll();
        a.deinit();
    }
    const v = try storage(scratch.path(), dir, &.{ "verify", "--check", "tde-page-tail" });
    defer v.deinit();
    try testing.expect(v.code != 0);
    try testing.expect(std.mem.indexOf(u8, v.stdout, "\"foreign_nodes\":[1001,1002]") != null);
    const r = try storage(scratch.path(), dir, &repair_args);
    defer r.deinit();
    try testing.expectEqual(@as(u8, 0), r.code);
    try testing.expect(std.mem.indexOf(u8, r.stdout, "\"foreign_moved\":1,\"foreign_removed\":1,\"foreign_left\":0") != null);
    const a = try open(dir);
    defer a.deinit();
    const mg = try a.getOrCreateGraph("user");
    var found: usize = 0;
    for (mg.engine.shards, 0..) |shard, class| {
        var id: u64 = class;
        while (id < shard.manifest.next_node_id) : (id += gs.sharded_engine.SHARD_COUNT) {
            if (try shard.getNode(id) == null) continue;
            const got = (try a.getNodeProperty("user", id, graph_store.INTERNAL_NODE_ID_PROPERTY_KEY, testing.allocator)) orelse continue;
            defer testing.allocator.free(got.string);
            if (std.mem.eql(u8, got.string, text)) found += 1;
        }
    }
    try testing.expectEqual(@as(usize, 1), found);
}

fn expectRefused(cwd: []const u8, dir: []const u8) !void {
    const r = try storage(cwd, dir, &repair_args);
    defer r.deinit();
    try testing.expectEqual(@as(u8, 1), r.code);
    try testing.expect(std.mem.indexOf(u8, r.verdict(), "Nothing was changed") != null);
    try testing.expect(std.mem.indexOf(u8, r.verdict(), "Do not start this release on it") != null);
    (try std.json.parseFromSlice(std.json.Value, testing.allocator, r.stdout, .{})).deinit();
}

test "the repair refuses a store whose security graph lost records, and repairs one of a user graph" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_][]const u8{ "user", security, "user" }, 0..) |graph, case| {
        var scratch = try test_scratch.ScratchDir.create("lost");
        defer scratch.remove();
        var buf: [256]u8 = undefined;
        const dir = try std.fmt.bufPrint(&buf, "{s}/data", .{scratch.path()});
        {
            // Node 169 has nothing but the bytes that are lost.
            const a = try open(dir);
            defer a.deinit();
            for (0..4000) |_| {
                if (try a.createNode(graph, &.{}) == 169) break;
            } else return error.IdsNotReached;
            if (case == 2) _ = try a.createNode(security, &.{"User"});
            try a.checkpointAll();
        }
        try testing.expect(try legacy.rewrite(dir, key) > 0);
        const v = try storage(scratch.path(), dir, &.{ "verify", "--check", "tde-page-tail" });
        defer v.deinit();
        try testing.expect(std.mem.indexOf(u8, v.stdout, "\"nodes_lost\":[169]") != null);
        try testing.expect(std.mem.indexOf(u8, v.stdout, "\"nodes_liveness_unknown\":[169]") == null);
        if (std.mem.eql(u8, graph, security)) {
            try expectRefused(scratch.path(), dir);
            continue;
        }
        const r = try storage(scratch.path(), dir, &repair_args);
        defer r.deinit();
        try testing.expectEqual(@as(u8, 0), r.code);
        // Users that were overwritten leave no trace here.
        try testing.expect(std.mem.indexOf(u8, r.verdict(), if (case == 2) "geode auth verify" else "the store can be used") != null);
    }
}

test "the repair changes nothing in a store where a deleted node could come back" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (repair_decides) return error.SkipZigTest;
    for ([_][]const u8{ "user", security }) |graph| {
        var s: Store = undefined;
        try s.init(graph, false);
        defer s.deinit();
        const before = try storage(s.scratch.path(), s.dir, &.{ "verify", "--check", "tde-page-tail" });
        defer before.deinit();
        try testing.expect(before.code != 0);
        try testing.expect(std.mem.indexOf(u8, before.verdict(), "do not start this release on it") != null);
        try expectRefused(s.scratch.path(), s.dir);
        // The operator's word comes with the repair that can use it.
        const word = try storage(s.scratch.path(), s.dir, &(repair_args ++ [_][]const u8{ "--keep-nodes", security ++ ":all" }));
        defer word.deinit();
        try testing.expectEqual(@as(u8, 2), word.code);
        const after = try storage(s.scratch.path(), s.dir, &.{ "verify", "--check", "tde-page-tail" });
        defer after.deinit();
        try testing.expectEqualStrings(before.stdout, after.stdout);
    }
}
