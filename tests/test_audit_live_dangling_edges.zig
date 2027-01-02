// Relationships whose start or end node was deleted without them.
//
// Older versions could leave one: DROP USER kept the HAS_ROLE relationship, a
// tenant drop kept those from another tenant's nodes, and a delete that failed
// half way. A query that follows one fails with 58000 NodeNotFound, and
// `geode storage verify` could neither count nor name them.
//
// Real stores, damaged as those versions did it: the storage engine deletes the
// node, and nothing deletes its relationships.
//
// CANARY: REQ=REQ-AUDIT-LIVE-DANGLING-EDGES; FEATURE="Storage CLI"; ASPECT=DanglingRelationshipsNamed; STATUS=TESTED; TEST=tests/test_audit_live_dangling_edges.zig; OWNER=storage; UPDATED=2026-12-24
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

const Edge = struct { id: u64, from: u64, to: u64 };

const World = struct {
    tmp: testing.TmpDir,
    path: []u8,
    store: *graph_store.GraphStore,

    fn init(self: *World) !void {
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

    fn verify(self: *World, args: []const []const u8) !Run {
        var env = std.process.Environ.Map.init(gpa);
        defer env.deinit();
        try env.put("HOME", "/nonexistent");
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.appendSlice(gpa, &.{ geode_test_bin.geode_exe, "storage", "verify", "--data-dir", self.path });
        try argv.appendSlice(gpa, args);
        const r = try std.process.run(gpa, testing.io, .{ .argv = argv.items, .environ_map = &env, .stdout_limit = .limited(1 << 22), .stderr_limit = .limited(1 << 22) });
        defer gpa.free(r.stderr);
        errdefer gpa.free(r.stdout);
        if (r.term != .exited or r.term.exited > 1) {
            std.debug.print("{any}\n{s}{s}\n", .{ r.term, r.stdout, r.stderr });
            return error.VerifyFailed;
        }
        return .{ .passed = r.term.exited == 0, .out = r.stdout };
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

test "verify counts dangling relationships per type and which end is gone, and names them on request" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    var gone_end: [3]Edge = undefined;
    for (&gone_end) |*e| {
        e.* = try w.pair("TO_GONE", own);
        try w.deleteAlone(e.to);
    }
    const gone_start = try w.pair("FROM_GONE", own);
    try w.deleteAlone(gone_start.from);
    const gone_both = try w.pair("TO_GONE", own);
    try w.deleteAlone(gone_both.from);
    try w.deleteAlone(gone_both.to);
    // A tenant drop deleted the nodes of `b`; `a` still points at one.
    const across = try w.pair("ACROSS", .{ "a", "b" });
    try w.deleteAlone(across.to);
    const sound = try w.pair("TO_GONE", own);
    try w.stop();

    const says = [_][]const u8{
        "4 relationships of type TO_GONE lead from or to deleted nodes (start node deleted: 0, end node deleted: 3, both: 1)",
        "1 relationships of type FROM_GONE lead from or to deleted nodes (start node deleted: 1, end node deleted: 0, both: 0)",
        "1 relationships of type ACROSS lead from or to deleted nodes (start node deleted: 0, end node deleted: 1, both: 0)",
    };
    var one: [32]u8 = undefined;
    const id = try std.fmt.bufPrint(&one, "{d}", .{gone_end[0].id});
    try (try w.verify(&.{})).expect(false, &says, &.{ id, "PASS", "cannot be read" });

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.appendSlice(a, &says);
    for (gone_end) |e| try lines.append(a, try std.fmt.allocPrint(a, "TO_GONE relationship {d}: from node {d} to node {d} (deleted)\n", .{ e.id, e.from, e.to }));
    try lines.append(a, try std.fmt.allocPrint(a, "FROM_GONE relationship {d}: from node {d} (deleted) to node {d}\n", .{ gone_start.id, gone_start.from, gone_start.to }));
    try lines.append(a, try std.fmt.allocPrint(a, "TO_GONE relationship {d}: from node {d} (deleted) to node {d} (deleted)\n", .{ gone_both.id, gone_both.from, gone_both.to }));
    try lines.append(a, try std.fmt.allocPrint(a, "ACROSS relationship {d}: from node {d} to node {d} (deleted)\n", .{ across.id, across.from, across.to }));
    const not = [_][]const u8{try std.fmt.allocPrint(a, "{d}", .{sound.id})};
    try (try w.verify(&.{"--list-dangling"})).expect(false, lines.items, &not);

    try (try w.verify(&.{ "--check", "graph_store" })).expect(false, &.{ "\"error\":\"DanglingRelationships\"", "{\"type\":\"TO_GONE\",\"start_deleted\":0,\"end_deleted\":3,\"both_deleted\":1}", "\"dangling_relationships\":null" }, &.{id});
}

test "nodes deleted with their relationships leave nothing to report" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    for (0..3) |end| {
        const e = try w.pair("R", own);
        // In the order of DETACH DELETE (`deleteElements`): the relationship,
        // then its nodes. `deleteNodeChecked` alone leaves the relationship
        // in the store.
        try w.store.deleteEdgeChecked(e.id);
        if (end != 1) try w.store.deleteNodeChecked(e.from);
        if (end != 0) try w.store.deleteNodeChecked(e.to);
    }
    _ = try w.pair("R", own);
    try w.stop();
    try (try w.verify(&.{"--list-dangling"})).expect(true, &.{ "PASS, 4 nodes, 1 relationships", "PASS\n" }, &.{"deleted"});
}

test "a node whose page was lost or cannot be read is damage, not a deleted node" {
    for ([_]bool{ true, false }) |zeroed| {
        var w: World = undefined;
        try w.init();
        defer w.deinit();
        const e = try w.pair("R", own);
        const slot = w.slot(e.to);
        const engine = (try graph_store.getGlobalAdapter().?.getOrCreateGraph(G)).engine;
        const shard = engine.shards[slot % engine.shards.len].graph_uuid;
        try w.stop();

        const name = try std.fmt.allocPrint(gpa, "graphs/{s}/nodes.store", .{&std.fmt.bytesToHex(shard, .lower)});
        defer gpa.free(name);
        const file = try find(w.tmp.dir, name);
        defer file.close(testing.io);
        const at = slot / nodes_per_page * page_size;
        var page: [page_size]u8 = undefined;
        if (try file.readPositionalAll(testing.io, &page, at) != page.len) return error.PageNotThere;
        if (zeroed) @memset(&page, 0) else page[page_size / 2] ^= 0xff;
        try file.writePositionalAll(testing.io, &page, at);

        try (try w.verify(&.{"--list-dangling"})).expect(false, &.{if (zeroed) "that have no record; that is damage" else "nodes.store: page "}, &.{ "(deleted)", "deleted nodes (start" });
    }
}

test "in the security graph they are said, not judged" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const adapter = graph_store.getGlobalAdapter().?;
    _ = try adapter.getOrCreateGraph(SECURITY);
    const user = try adapter.createNode(SECURITY, &.{"User"});
    const role = try adapter.createNode(SECURITY, &.{"Role"});
    _ = try adapter.createEdge(SECURITY, user, role, "HAS_ROLE");
    try adapter.deleteNode(SECURITY, user);
    try w.stop();
    try (try w.verify(&.{})).expect(true, &.{ "1 relationships of type HAS_ROLE should be checked, their nodes were deleted (start node deleted: 1, end node deleted: 0, both: 0)", "    HAS_ROLE relationship ", "PASS\n" }, &.{"FAIL"});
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
