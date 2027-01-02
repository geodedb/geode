// `geode storage repair --dangling-relationships`: a copy of a store without the
// relationships that lead from or to deleted nodes, and a file with all of them.
//
// Real stores, damaged as older versions did it (see
// test_audit_live_dangling_edges.zig), the built executable, and a store opened
// on the copy afterwards.
//
// CANARY: REQ=REQ-AUDIT-LIVE-DANGLING-REPAIR; FEATURE="Storage CLI"; ASPECT=DanglingRelationshipsMovedToFile; STATUS=TESTED; TEST=tests/test_audit_live_dangling_repair.zig; OWNER=storage; UPDATED=2026-12-24
const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const geode_test_bin = @import("geode_test_bin");

const graph_store = geode.graph_store;
const G = graph_store.DEFAULT_GRAPH_NAME;
const SECURITY = graph_store.SECURITY_GRAPH_NAME;
const gpa = testing.allocator;
const cwd = std.Io.Dir.cwd;
const page_size = 8192;
const nodes_per_page = (page_size - 32) / 48;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
const tde_key = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";

const Edge = struct { id: u64, from: u64, to: u64 };

const World = struct {
    tmp: testing.TmpDir,
    path: []u8,
    store: *graph_store.GraphStore,
    key: bool,

    fn init(self: *World, key: bool) !void {
        if (key) _ = setenv("GEODE_TDE_KEY", tde_key, 1) else _ = unsetenv("GEODE_TDE_KEY");
        self.key = key;
        self.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer self.tmp.cleanup();
        self.path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/data", .{&self.tmp.sub_path});
        errdefer gpa.free(self.path);
        try cwd().createDirPath(testing.io, self.path);
        graph_store.deinitGlobalStore();
        self.store = try graph_store.initGlobalStore(gpa, self.path);
    }

    fn deinit(self: *World) void {
        graph_store.deinitGlobalStore();
        graph_store.setDataDirOverride(gpa, null);
        gpa.free(self.path);
        self.tmp.cleanup();
        _ = unsetenv("GEODE_TDE_KEY");
    }

    fn node(self: *World, tenant: []const u8) !u64 {
        return self.store.createNodeWithGraphAndTenant(&.{"N"}, G, tenant);
    }

    fn pair(self: *World, label: []const u8, tenants: [2][]const u8) !Edge {
        const from = try self.node(tenants[0]);
        const to = try self.node(tenants[1]);
        return .{ .id = try self.store.createEdgeWithGraph(from, to, label, G), .from = from, .to = to };
    }

    fn slot(self: *World, id: u64) u64 {
        return self.store.nodeSlotOf(G, id).?;
    }

    fn deleteAlone(self: *World, id: u64) !void {
        try graph_store.getGlobalAdapter().?.deleteNode(G, self.slot(id));
    }

    /// A clean stop, so that the data files hold everything.
    fn stop(_: *World) !void {
        try graph_store.getGlobalAdapter().?.checkpointAll();
        graph_store.deinitGlobalStore();
    }

    fn geodeStorage(self: *World, args: []const []const u8) !Run {
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("HOME", "/nonexistent");
        if (self.key) try env.put("GEODE_TDE_KEY", tde_key);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.appendSlice(gpa, &.{ geode_test_bin.geode_exe, "storage" });
        try argv.appendSlice(gpa, args);
        const r = try std.process.run(gpa, testing.io, .{ .argv = argv.items, .environ_map = &env, .stdout_limit = .limited(1 << 22), .stderr_limit = .limited(1 << 22) });
        defer gpa.free(r.stderr);
        defer gpa.free(r.stdout);
        if (r.term != .exited or r.term.exited > 2) {
            std.debug.print("{any}\n{s}{s}\n", .{ r.term, r.stdout, r.stderr });
            return error.CommandFailed;
        }
        return .{ .passed = r.term.exited == 0, .out = try std.mem.concat(gpa, u8, &.{ r.stdout, "\n", r.stderr }) };
    }
};

const Run = struct {
    passed: bool,
    out: []u8,

    fn expect(self: Run, passed: bool, says: []const []const u8, not: []const []const u8) !void {
        defer gpa.free(self.out);
        var good = self.passed == passed;
        for (says) |s| if (std.mem.indexOf(u8, self.out, s) == null) {
            std.debug.print("missing: {s}\n", .{s});
            good = false;
        };
        for (not) |s| if (std.mem.indexOf(u8, self.out, s) != null) {
            std.debug.print("not expected: {s}\n", .{s});
            good = false;
        };
        if (good) return;
        std.debug.print("passed: {}\n{s}\n", .{ self.passed, self.out });
        return error.TestUnexpectedResult;
    }
};

const default = graph_store.DEFAULT_TENANT_ID;
const own = [2][]const u8{ default, default };

/// Paths beside the store.
const Paths = struct {
    target: []const u8,
    file: []const u8,

    fn of(arena: std.mem.Allocator, w: *World) !Paths {
        const target = try std.fmt.allocPrint(arena, "{s}-repaired", .{w.path});
        return .{ .target = target, .file = try std.fmt.allocPrint(arena, "{s}.removed-relationships.jsonl", .{target}) };
    }

    fn none(self: Paths, w: *World) !void {
        var dir = try cwd().openDir(testing.io, std.fs.path.dirname(w.path).?, .{ .iterate = true });
        defer dir.close(testing.io);
        var it = dir.iterate();
        while (try it.next(testing.io)) |e| if (!std.mem.eql(u8, e.name, "data")) {
            std.debug.print("left behind: {s} (target {s})\n", .{ e.name, self.target });
            return error.TestUnexpectedResult;
        };
    }
};

fn fingerprint(arena: std.mem.Allocator, path: []const u8) !u64 {
    var dir = try cwd().openDir(testing.io, path, .{ .iterate = true });
    defer dir.close(testing.io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    var sum: u64 = 0;
    while (try walker.next(testing.io)) |e| {
        const st = try e.dir.statFile(testing.io, e.basename, .{});
        var h = std.hash.Wyhash.init(0);
        h.update(e.path);
        h.update(std.mem.asBytes(&st.mtime.nanoseconds));
        if (e.kind == .file) h.update(try e.dir.readFileAlloc(testing.io, e.basename, arena, .unlimited));
        sum +%= h.final();
    }
    return sum;
}

fn repairArgs(w: *World, p: Paths) [7][]const u8 {
    return .{ "repair", "--dangling-relationships", "--data-dir", w.path, "--target", p.target, "--confirm" };
}

fn repairsStore(key: bool) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var w: World = undefined;
    try w.init(key);
    defer w.deinit();
    const adapter = graph_store.getGlobalAdapter().?;

    const to_gone = try w.pair("TO_GONE", own);
    try w.store.setEdgeProperty(to_gone.id, "whole", .{ .Int = 9007199254740993 });
    try w.store.setEdgeProperty(to_gone.id, "part", .{ .Float = 0.1 });
    try w.store.setEdgeProperty(to_gone.id, "text", .{ .String = "a \"b\"\n" });
    try w.store.setEdgeProperty(to_gone.id, "long", .{ .String = "x" ** 20_000 });
    try w.store.setEdgeProperty(to_gone.id, "yes", .{ .Bool = true });
    try w.deleteAlone(to_gone.to);
    const from_gone = try w.pair("FROM_GONE", .{ "a", "b" });
    try w.store.setEdgeProperty(from_gone.id, "whole", .{ .Int = -1 });
    // A second one of the same deleted node, to a deleted node.
    const other = try w.node("a");
    const both: Edge = .{ .id = try w.store.createEdgeWithGraph(from_gone.from, other, "TO_GONE", G), .from = from_gone.from, .to = other };
    try w.deleteAlone(from_gone.from);
    try w.deleteAlone(other);
    const sound = try w.pair("TO_GONE", own);
    try w.store.setEdgeProperty(sound.id, "whole", .{ .Int = 7 });
    _ = try adapter.getOrCreateGraph(SECURITY);
    const user = try adapter.createNode(SECURITY, &.{"User"});
    const role = try adapter.createNode(SECURITY, &.{"Role"});
    _ = try adapter.createEdge(SECURITY, user, role, "HAS_ROLE");
    try adapter.deleteNode(SECURITY, user);
    try w.stop();
    const before = try fingerprint(arena, w.path);

    const p = try Paths.of(arena, &w);
    const args = repairArgs(&w, p);
    try (try w.geodeStorage(args[0..6])).expect(false, &.{"--confirm"}, &.{});
    try p.none(&w);
    if (key) {
        try (try w.geodeStorage(&args)).expect(false, &.{"--removed-file-not-encrypted"}, &.{});
        try p.none(&w);
    }
    // A file or a directory that is there stays as it is.
    try cwd().writeFile(testing.io, .{ .sub_path = p.file, .data = "mine" });
    const all: []const []const u8 = if (key) &(args ++ .{"--removed-file-not-encrypted"}) else &args;
    try (try w.geodeStorage(all)).expect(false, &.{"it is not overwritten"}, &.{});
    try testing.expectEqualStrings("mine", try cwd().readFileAlloc(testing.io, p.file, arena, .unlimited));
    try cwd().deleteFile(testing.io, p.file);

    try (try w.geodeStorage(all)).expect(true, &.{ "without 3 relationships", "1 relationships of __geode_security should be checked", p.file }, &.{});
    try testing.expectEqual(before, try fingerprint(arena, w.path));
    try testing.expectEqual(0o600, @as(u32, @intFromEnum((try cwd().statFile(testing.io, p.file, .{})).permissions)) & 0o777);

    // Everything the removed ones had.
    const text = try cwd().readFileAlloc(testing.io, p.file, arena, .unlimited);
    try testing.expectEqual(3, std.mem.count(u8, text, "\n"));
    var seen: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const e = try std.json.parseFromSliceLeaky(struct { graph: []const u8, type: []const u8, id: u64, start: u64, end: u64, start_deleted: bool, end_deleted: bool, properties: []const struct { name: []const u8, type: []const u8, value: std.json.Value } }, arena, line, .{});
        try testing.expectEqualStrings(G, e.graph);
        const was, const props: usize = if (e.id == to_gone.id) .{ to_gone, 5 } else if (e.id == from_gone.id) .{ from_gone, 1 } else .{ both, 0 };
        try testing.expectEqual(was, Edge{ .id = e.id, .from = e.start, .to = e.end });
        try testing.expectEqual(e.id != to_gone.id, e.start_deleted);
        try testing.expectEqual(e.id != from_gone.id, e.end_deleted);
        var named: usize = 0;
        for (e.properties) |x| {
            const want: []const u8 = if (std.mem.eql(u8, x.name, "whole")) (if (e.id == to_gone.id) "9007199254740993" else "-1") else if (std.mem.eql(u8, x.name, "part")) "0.1" else if (std.mem.eql(u8, x.name, "text")) "a \"b\"\n" else if (std.mem.eql(u8, x.name, "long")) "x" ** 20_000 else if (std.mem.eql(u8, x.name, "yes")) {
                try testing.expect(x.value.bool);
                named += 1;
                continue;
            } else continue; // of the store itself
            try testing.expectEqualStrings(want, x.value.string);
            named += 1;
        }
        try testing.expectEqual(props, named);
        seen += 1;
    }
    try testing.expectEqual(3, seen);

    // The copy has the rest, and takes new ones.
    try (try w.geodeStorage(&.{ "verify", "--data-dir", p.target })).expect(true, &.{ "HAS_ROLE should be checked", "PASS\n" }, &.{"lead from or to deleted nodes"});
    w.store = try graph_store.initGlobalStore(gpa, p.target);
    try w.store.requireGraphHydrated(G);
    try testing.expectEqual(1, w.store.getIdMap(G).?.edgeCount());
    try testing.expectEqual(1, (try w.store.getIncomingEdgeIdsChecked(sound.to)).len);
    try testing.expectEqual(0, (try w.store.getIncomingEdgeIdsChecked(from_gone.to)).len);
    try testing.expectEqual(7, (try w.store.getEdgeHydratedChecked(sound.id)).?.properties.get("whole").?.Int);
    _ = try w.store.createEdgeWithGraph(to_gone.from, from_gone.to, "TO_GONE", G);
    try testing.expectEqual(1, (try w.store.getIncomingEdgeIdsChecked(from_gone.to)).len);
    try w.stop();
    try (try w.geodeStorage(&.{ "verify", "--data-dir", p.target })).expect(true, &.{"PASS\n"}, &.{});

    // Not over the copy, and there is nothing left to do in it.
    try (try w.geodeStorage(all)).expect(false, &.{"is not an empty directory"}, &.{});
}

test "the copy lacks the dangling relationships and the file has all they had" {
    try repairsStore(false);
}

test "the same for an encrypted store, once its option is given" {
    try repairsStore(true);
}

test "the copy's count of relationships is right after more than one deleted start on a shard" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var w: World = undefined;
    try w.init(false);
    defer w.deinit();
    // More than there are shards.
    var gone: [40]Edge = undefined;
    for (&gone) |*e| {
        e.* = try w.pair("R", own);
        _ = try w.store.createEdgeWithGraph(e.from, e.to, "R", G);
    }
    _ = try w.pair("R", own);
    for (gone) |e| try w.deleteAlone(e.from);
    try w.stop();
    // As in a store that did not save its indexes: the repair builds that of
    // relationships anew, which then lacks those of deleted nodes.
    {
        var dir = try cwd().openDir(testing.io, w.path, .{ .iterate = true });
        defer dir.close(testing.io);
        var walker = try dir.walk(arena);
        defer walker.deinit();
        var saved: usize = 0;
        while (try walker.next(testing.io)) |e| if (std.mem.eql(u8, e.basename, "edges.idx")) {
            try e.dir.writeFile(testing.io, .{ .sub_path = e.basename, .data = "" });
            saved += 1;
        };
        try testing.expect(saved > 0);
    }
    const p = try Paths.of(arena, &w);
    try (try w.geodeStorage(&repairArgs(&w, p))).expect(true, &.{"without 80 relationships"}, &.{});
    w.store = try graph_store.initGlobalStore(gpa, p.target);
    const adapter = graph_store.getGlobalAdapter().?;
    _ = try adapter.getOrCreateGraph(G);
    try testing.expectEqual(1, adapter.getGraphStats(G).?.edge_count);
}

test "a lost or unreadable node page, a cluster member's store and one with nothing to repair are refused" {
    for ([_]enum { zeroed, flipped, member, sound }{ .zeroed, .flipped, .member, .sound }) |how| {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var w: World = undefined;
        try w.init(false);
        defer w.deinit();
        const p = try Paths.of(arena, &w);
        if (how != .sound) {
            const gone = try w.pair("R", own);
            try w.deleteAlone(gone.to);
        }
        const e = try w.pair("R", own);
        const slot = w.slot(e.to);
        const engine = (try graph_store.getGlobalAdapter().?.getOrCreateGraph(G)).engine;
        const shard = engine.shards[slot % engine.shards.len].graph_uuid;
        try w.stop();
        if (how == .member) try cwd().createDirPath(testing.io, try std.fmt.allocPrint(arena, "{s}/raft", .{w.path}));
        if (how == .zeroed or how == .flipped) {
            const file = try find(w.tmp.dir, try std.fmt.allocPrint(arena, "graphs/{s}/nodes.store", .{&std.fmt.bytesToHex(shard, .lower)}));
            defer file.close(testing.io);
            const at = slot / nodes_per_page * page_size;
            var page: [page_size]u8 = undefined;
            if (try file.readPositionalAll(testing.io, &page, at) != page.len) return error.PageNotThere;
            if (how == .zeroed) @memset(&page, 0) else page[page_size / 2] ^= 0xff;
            try file.writePositionalAll(testing.io, &page, at);
        }
        const before = try fingerprint(arena, w.path);
        try (try w.geodeStorage(&repairArgs(&w, p))).expect(false, &.{switch (how) {
            .zeroed => "a node without a record",
            .flipped => "Error: nothing was written: ",
            .member => "cluster member",
            .sound => "no relationship of this store",
        }}, &.{});
        try p.none(&w);
        try testing.expectEqual(before, try fingerprint(arena, w.path));
    }
}

/// The file whose path ends in `end`.
fn find(dir: std.Io.Dir, end: []const u8) !std.Io.File {
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (try walker.next(testing.io)) |e| {
        if (e.kind == .file and std.mem.endsWith(u8, e.path, end)) return e.dir.openFile(testing.io, e.basename, .{ .mode = .read_write });
    }
    return error.FileNotFound;
}
