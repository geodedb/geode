// Audit 2026-12-22, second review: the field-encryption catalog in a Raft
// snapshot. A node takes the leader's only if it has neither one nor data. If
// its own differs in anything, the roles included, the restore fails before a
// graph is installed, and the node pauses: taking the leader's could end the
// protection of a field, taking either could bring a revoked role back.
//
// Real stores and catalog files; the snapshot is the one a leader makes and
// is restored by the callback the Raft node calls.
//
// CANARY: REQ=REQ-AUDIT-R2-SNAPSHOT-CATALOGS; FEATURE="Raft Snapshot Persistence"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_raft_snapshot_catalogs.zig; OWNER=distributed; UPDATED=2026-12-22

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const logging = @import("logging");
const test_scratch = @import("test_scratch.zig");

const graph_store = geode.graph_store;
const raft_apply = geode.distributed.raft_apply;
const snapshot_manager = geode.distributed.raft_snapshot_manager;
const fle_catalog = geode.fle_integration.catalog_mod;
const tde = geode.tde_file_encryption;
const FieldMetadata = @typeInfo(@TypeOf(fle_catalog.SchemaCatalog.configureField)).@"fn".params[2].type.?;

const io = std.Io.Threaded.global_single_threaded.io();
const G = "g";

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const Field = struct { name: []const u8, roles: []const []const u8 = &.{}, search: bool = false };

/// Write the catalog file of `dir`.
fn protect(a: std.mem.Allocator, dir: []const u8, fields: []const Field) !void {
    if (fields.len == 0) return;
    fle_catalog.setDataDirOverride(dir);
    var catalog = fle_catalog.SchemaCatalog.init(a);
    defer catalog.deinit();
    for (fields) |f| {
        var meta: FieldMetadata = .{ .field_name = f.name };
        meta.encryption.enabled = true;
        meta.search.enabled = f.search;
        try catalog.configureField("Person", meta);
        for (f.roles) |role| try catalog.grantPlaintextAccess("Person", f.name, role);
    }
    try fle_catalog.saveCatalog(&catalog);
}

fn readCatalog(a: std.mem.Allocator, dir: []const u8) !?[]u8 {
    const path = try std.fs.path.join(a, &.{ dir, fle_catalog.catalog_file_name });
    defer a.free(path);
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

fn open(a: std.mem.Allocator, dir: []const u8) !*graph_store.GraphStore {
    fle_catalog.setDataDirOverride(dir);
    fle_catalog.resetGlobalCatalog(a);
    const store = try graph_store.initGlobalStore(a, dir);
    try store.loadFromFile();
    return store;
}

fn close() void {
    geode.execution.cleanupCatalogInstance();
    graph_store.deinitGlobalStore();
}

fn snapshotWith(a: std.mem.Allocator, dir: []const u8, fields: []const Field) ![]u8 {
    try std.Io.Dir.cwd().createDirPath(io, dir);
    try protect(a, dir, fields);
    const store = try open(a, dir);
    defer close();
    try store.createGraph(G);
    _ = try store.createNodeWithGraph(&.{"Leader"}, G);
    return snapshot_manager.encodeDurableSnapshot(a, graph_store.getGlobalAdapter().?, null);
}

const Outcome = enum { restored, refused };

fn check(a: std.mem.Allocator, root: []const u8, what: []const u8, leader: []const Field, member: []const Field, data: bool, want: Outcome) !void {
    errdefer std.debug.print("case: {s}\n", .{what});
    const leader_dir = try std.fmt.allocPrint(a, "{s}/{s}-leader", .{ root, what });
    defer a.free(leader_dir);
    const dir = try std.fmt.allocPrint(a, "{s}/{s}-member", .{ root, what });
    defer a.free(dir);
    const payload = try snapshotWith(a, leader_dir, leader);
    defer a.free(payload);
    try std.Io.Dir.cwd().createDirPath(io, dir);
    try protect(a, dir, member);
    const before = try readCatalog(a, dir);
    defer if (before) |b| a.free(b);

    const store = try open(a, dir);
    defer close();
    // Loaded, as in a server.
    _ = try fle_catalog.globalCatalog(a);
    if (data) {
        try store.createGraph(G);
        _ = try store.createNodeWithGraph(&.{"Member"}, G);
    }
    raft_apply.setGlobalStore(store);
    defer raft_apply.resetGlobalStore();
    const result = raft_apply.restoreSnapshotCallbackFn(a, payload, 40, 2);
    switch (want) {
        .restored => try result,
        .refused => try testing.expectError(error.FleCatalogDiffers, result),
    }

    const restored = want == .restored;
    try testing.expectEqual(@as(usize, if (restored) 1 else 0), store.countNodesByLabel(G, "Leader", null));
    try testing.expectEqual(@as(usize, if (data and !restored) 1 else 0), store.countNodesByLabel(G, "Member", null));
    try testing.expectEqual(@as(u64, if (restored) 40 else 0), raft_apply.storeRaftIndex());
    const after = try readCatalog(a, dir);
    defer if (after) |b| a.free(b);
    if (!restored or member.len > 0) {
        // Its own file, byte for byte.
        try testing.expectEqual(before == null, after == null);
        if (before) |b| try testing.expectEqualSlices(u8, b, after.?);
    }
    const live = try fle_catalog.globalCatalog(a);
    for (if (restored) leader else member) |f| {
        try testing.expect(live.isFieldEncrypted("Person", f.name));
        for (f.roles) |role| try testing.expect(live.hasVisibilityRole("Person", f.name, role));
    }
}

fn cases(a: std.mem.Allocator, root: []const u8) !void {
    const ssn: []const Field = &.{.{ .name = "ssn", .roles = &.{ "auditor", "doctor" } }};
    const both: []const Field = &.{ .{ .name = "ssn", .roles = &.{ "auditor", "doctor" } }, .{ .name = "phone" } };
    try check(a, root, "equal", ssn, &.{.{ .name = "ssn", .roles = &.{ "doctor", "auditor" } }}, true, .restored);
    try check(a, root, "neither", &.{}, &.{}, true, .restored);
    try check(a, root, "new-node", ssn, &.{}, false, .restored);
    try check(a, root, "field-only-here", ssn, both, true, .refused);
    try check(a, root, "field-only-there", both, ssn, true, .refused);
    try check(a, root, "role-revoked-there", &.{.{ .name = "ssn", .roles = &.{"auditor"} }}, ssn, true, .refused);
    try check(a, root, "role-revoked-here", ssn, &.{.{ .name = "ssn", .roles = &.{"auditor"} }}, true, .refused);
    try check(a, root, "search", &.{.{ .name = "ssn", .search = true }}, &.{.{ .name = "ssn" }}, true, .refused);
    try check(a, root, "leader-without", &.{}, ssn, true, .refused);
    try check(a, root, "leader-without-empty-node", &.{}, ssn, false, .refused);
    try check(a, root, "data-without-catalog", ssn, &.{}, true, .refused);
}

test "R2: a snapshot never replaces the field-encryption catalog of a node that has one" {
    const a = testing.allocator;
    logging.init(.{ .level = .fatal });
    logging.setLevel(.fatal);
    var scratch = try test_scratch.ScratchDir.create("audit-snapshot-catalogs");
    defer scratch.remove();
    const saved = fle_catalog.saveDataDirOverride();
    defer {
        saved.restore();
        fle_catalog.resetGlobalCatalog(a);
        graph_store.setDataDirOverride(a, null);
    }
    try cases(a, scratch.path());
}

test "R2: the field-encryption catalog is sealed in the snapshot and on the node that takes it" {
    const a = testing.allocator;
    logging.init(.{ .level = .fatal });
    logging.setLevel(.fatal);
    var scratch = try test_scratch.ScratchDir.create("audit-snapshot-catalogs-tde");
    defer scratch.remove();
    const saved = fle_catalog.saveDataDirOverride();
    defer {
        saved.restore();
        fle_catalog.resetGlobalCatalog(a);
        graph_store.setDataDirOverride(a, null);
        _ = unsetenv("GEODE_TDE_KEY");
    }
    const leader_dir = try std.fmt.allocPrint(a, "{s}/leader", .{scratch.path()});
    defer a.free(leader_dir);
    // Saved before the key was set: in clear on the leader's disk.
    try std.Io.Dir.cwd().createDirPath(io, leader_dir);
    try protect(a, leader_dir, &.{.{ .name = "distinctive_field" }});
    _ = setenv("GEODE_TDE_KEY", "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff", 1);
    {
        const clear = (try readCatalog(a, leader_dir)).?;
        defer a.free(clear);
        try testing.expect(!tde.isEncrypted(clear));
    }
    const catalogs = geode.snapshot_catalogs;
    const files = try catalogs.readAll(a, leader_dir);
    defer catalogs.freeAll(a, &files);
    try testing.expect(tde.isEncrypted(files[1].bytes.?));
    try testing.expect(std.mem.indexOf(u8, files[1].bytes.?, "distinctive_field") == null);

    const dir = try std.fmt.allocPrint(a, "{s}/member", .{scratch.path()});
    defer a.free(dir);
    try std.Io.Dir.cwd().createDirPath(io, dir);
    const plain = try tde.decrypt(a, files[1].bytes.?);
    defer a.free(plain);
    try catalogs.writeAll(a, dir, &.{}, plain);
    const written = (try readCatalog(a, dir)).?;
    defer a.free(written);
    try testing.expect(tde.isEncrypted(written));
}

// CANARY: REQ=REQ-AUDIT-R2-CATALOG-UUIDS; FEATURE="Raft Snapshot Persistence"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_raft_snapshot_catalogs.zig; OWNER=distributed; UPDATED=2026-12-23
const adapter_mod = geode.graph_storage_adapter;
const Uuid = [16]u8;

/// What a HELLO that creates its graph does.
fn helloCreates(a: std.mem.Allocator, store: *graph_store.GraphStore, graph: []const u8) !void {
    const cat = try geode.execution.ensureCatalogInstance(a);
    try store.createGraph(graph);
    try cat.addGraphWithUuid(graph, graph_store.GraphStore.getGraphUuid(graph).?);
}

/// Every row of the catalog, in memory and in the file, names the uuid this
/// node's registry has, and each graph of `listed` has a row.
fn expectCatalogFollowsRegistry(a: std.mem.Allocator, dir: []const u8, listed: []const []const u8) !void {
    const adapter = graph_store.getGlobalAdapter().?;
    const cat = try geode.execution.ensureCatalogInstance(a);
    {
        var it = cat.graphs.iterator();
        while (it.next()) |e| {
            errdefer std.debug.print("catalog row of graph {s}\n", .{e.key_ptr.*});
            const registered = adapter.getGraphUuid(e.key_ptr.*) orelse return error.CatalogGraphNotRegistered;
            try testing.expectEqualSlices(u8, &registered, e.value_ptr);
        }
    }
    for (listed) |name| try testing.expect(cat.hasGraph(name));
    const path = try std.fs.path.join(a, &.{ dir, "geode_catalog.dat" });
    defer a.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
    defer a.free(bytes);
    try testing.expectEqual(@as(usize, cat.graphs.count()), std.mem.readInt(u32, bytes[4..8], .little));
    for (listed) |name| {
        const registered = adapter.getGraphUuid(name).?;
        try testing.expect(std.mem.indexOf(u8, bytes, &registered) != null);
    }
}

const Leader = enum {
    /// Its catalog names its registry's uuids.
    agrees,
    /// Its catalog names another uuid: an earlier build restored a snapshot there.
    stale,
    /// An earlier build: the snapshot carries no catalog.
    without_catalog,
};

fn uuidCase(a: std.mem.Allocator, root: []const u8, leader: Leader, crash: ?adapter_mod.StorageAdapter.GraphRestoreStep) !void {
    const what = if (crash) |c| @tagName(c) else "whole";
    errdefer std.debug.print("case: leader {s}, {s}\n", .{ @tagName(leader), what });
    const leader_dir = try std.fmt.allocPrint(a, "{s}/{s}-{s}-leader", .{ root, @tagName(leader), what });
    defer a.free(leader_dir);
    const dir = try std.fmt.allocPrint(a, "{s}/{s}-{s}-member", .{ root, @tagName(leader), what });
    defer a.free(dir);
    try std.Io.Dir.cwd().createDirPath(io, leader_dir);
    try std.Io.Dir.cwd().createDirPath(io, dir);

    var leaders: Uuid = undefined;
    const payload = blk: {
        const store = try open(a, leader_dir);
        defer close();
        try helloCreates(a, store, G);
        _ = try store.createNodeWithGraph(&.{"Leader"}, G);
        leaders = graph_store.GraphStore.getGraphUuid(G).?;
        const cat = try geode.execution.ensureCatalogInstance(a);
        if (leader == .stale) try cat.updateGraphUuid(G, .{0x5a} ** 16);
        const adapter = graph_store.getGlobalAdapter().?;
        const full = try snapshot_manager.encodeDurableSnapshot(a, adapter, null);
        if (leader != .without_catalog) break :blk full;
        defer a.free(full);
        break :blk try withoutCatalogs(a, full);
    };
    defer a.free(payload);

    {
        const store = try open(a, dir);
        defer close();
        // The same name with a uuid of its own, and a graph only it has.
        try helloCreates(a, store, G);
        try helloCreates(a, store, "only_here");
        try testing.expect(!std.mem.eql(u8, &leaders, &graph_store.GraphStore.getGraphUuid(G).?));
        raft_apply.setGlobalStore(store);
        defer raft_apply.resetGlobalStore();
        adapter_mod.setGraphRestoreCrashForTesting(crash);
        defer adapter_mod.setGraphRestoreCrashForTesting(null);
        const result = raft_apply.restoreSnapshotCallbackFn(a, payload, 40, 2);
        if (crash != null) {
            try testing.expectError(error.InjectedGraphRestoreCrash, result);
        } else {
            try result;
            try testing.expectEqualSlices(u8, &leaders, &graph_store.GraphStore.getGraphUuid(G).?);
            try testing.expectEqual(@as(usize, 1), store.countNodesByLabel(G, "Leader", null));
            try expectCatalogFollowsRegistry(a, dir, &.{G});
            try testing.expect(graph_store.GraphStore.getGraphUuid("only_here") == null);
            // One made after the restore is this node's own again.
            try helloCreates(a, store, "later");
            try expectCatalogFollowsRegistry(a, dir, &.{ G, "later" });
        }
    }
    for (0..2) |_| {
        _ = try open(a, dir);
        defer close();
        try expectCatalogFollowsRegistry(a, dir, if (crash == null) &.{ G, "later" } else &.{G});
    }
}

/// `payload` as a node whose build knows no catalogs in snapshots takes it.
fn withoutCatalogs(a: std.mem.Allocator, payload: []const u8) ![]u8 {
    const adapter = graph_store.getGlobalAdapter().?;
    const graphs = try adapter.snapshotGraphs(a);
    defer adapter_mod.StorageAdapter.freeRestoreSources(a, graphs);
    // magic, CRC, count, then name length, name and uuid of each graph.
    var pos: usize = 12;
    for (graphs) |g| pos += 2 + g.name.len + 16;
    const len: usize = @intCast(std.mem.readInt(u64, payload[pos..][0..8], .big));
    return snapshot_manager.assembleDurableSnapshot(a, graphs, payload[pos + 8 ..][0..len], null);
}

test "R2: after a snapshot restore the catalog names the graph uuids of this node's registry" {
    const a = testing.allocator;
    logging.init(.{ .level = .fatal });
    logging.setLevel(.fatal);
    var scratch = try test_scratch.ScratchDir.create("audit-snapshot-catalog-uuids");
    defer scratch.remove();
    const saved = fle_catalog.saveDataDirOverride();
    defer {
        saved.restore();
        fle_catalog.resetGlobalCatalog(a);
        graph_store.setDataDirOverride(a, null);
    }
    var failed: usize = 0;
    for ([_]Leader{ .agrees, .stale, .without_catalog }) |leader| {
        for ([_]?adapter_mod.StorageAdapter.GraphRestoreStep{ null, .intent_written, .committed, .renamed, .registry_saved, .old_deleted }) |crash| {
            uuidCase(a, scratch.path(), leader, crash) catch |err| {
                std.debug.print("failed: {s}\n", .{@errorName(err)});
                failed += 1;
            };
        }
    }
    try testing.expectEqual(@as(usize, 0), failed);
}
