// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros
//
// CANARY: REQ=REQ-AUDIT-R2-SNAPSHOT-CATALOGS; FEATURE="Raft Snapshot Persistence"; ASPECT=CatalogsInSnapshot; STATUS=TESTED; TEST=tests/test_audit_raft_rebuild.zig; OWNER=distributed; UPDATED=2026-12-22
//! The catalog files a Raft snapshot carries beside the graphs: the index and
//! constraint definitions, and what is encrypted and who may read it (names,
//! algorithms, key scopes, search settings, roles; never a key or a value).
//! The second is sealed under GEODE_TDE_KEY like the engine files, and only a
//! node that has neither one nor data takes it: replacing one could end the
//! protection of a field or bring a revoked role back.

const std = @import("std");
const Allocator = std.mem.Allocator;
const execution = @import("../execution.zig");
const catalog_mod = @import("../schema/catalog.zig");
const fle_catalog = @import("../schema/fle_catalog.zig");
const graph_store = @import("../graph_store.zig");
const raft_store_base = @import("../distributed/raft_store_base.zig");
const StorageAdapter = @import("../storage/graph_storage_adapter.zig").StorageAdapter;
const tde = @import("../storage/tde_file_encryption.zig");
const unique_constraints = @import("unique_constraints.zig");
const syncDir = @import("../storage/graph_restore_intent.zig").syncDir;
const logging = @import("logging");
const Attr = logging.Attr;
const log = logging.scoped("snapshot_catalogs");

pub const Kind = enum(u8) {
    index = 1,
    fle = 2,

    fn fileName(self: Kind) []const u8 {
        return switch (self) {
            .index => "geode_catalog.dat",
            .fle => fle_catalog.catalog_file_name,
        };
    }
};

/// `bytes` null: the leader has no such file.
pub const File = struct { kind: Kind, bytes: ?[]const u8 };

const max_file_bytes = 1 << 30;

/// The process's catalog, if it is the one of `data_dir`.
fn liveCatalog(data_dir: []const u8) ?*catalog_mod.Catalog {
    const live = execution.getCatalogInstanceIfPresent() orelse return null;
    return if (std.mem.eql(u8, live.data_dir, data_dir)) live else null;
}

/// The catalog files of `data_dir`. The caller frees them (`freeAll`).
pub fn readAll(allocator: Allocator, data_dir: []const u8) ![2]File {
    const io = std.Io.Threaded.global_single_threaded.io();
    const index = blk: {
        const live = liveCatalog(data_dir);
        if (live) |c| c.rwlock.lockSharedUncancelable(io);
        defer if (live) |c| c.rwlock.unlockShared(io);
        break :blk try readFile(allocator, data_dir, .index);
    };
    errdefer if (index) |b| allocator.free(b);
    const fle = try readFile(allocator, data_dir, .fle);
    const sealed = if (fle) |b| blk: {
        // Written before the key was set: still in clear.
        if (tde.isEncrypted(b)) break :blk b;
        defer allocator.free(b);
        break :blk try tde.encrypt(allocator, b);
    } else null;
    return .{ .{ .kind = .index, .bytes = index }, .{ .kind = .fle, .bytes = sealed } };
}

// CANARY: REQ=REQ-AUDIT-R2-SNAPSHOT-CATALOGS; FEATURE="Raft Snapshot Persistence"; ASPECT=FleCatalogNeverReplaced; STATUS=TESTED; TEST=tests/test_audit_raft_snapshot_catalogs.zig; OWNER=distributed; UPDATED=2026-12-22
/// The leader's FLE catalog, decrypted, when this node has to install it;
/// null when both protect the same fields alike, or the snapshot (an older
/// build's) says nothing. `error.FleCatalogDiffers` otherwise, before
/// anything is changed: the node pauses. The caller frees it.
pub fn fleToInstall(allocator: Allocator, adapter: *StorageAdapter, files: []const File) !?[]u8 {
    const said = for (files) |f| {
        if (f.kind == .fle) break f;
    } else return null;
    const theirs = if (said.bytes) |b| try tde.decrypt(allocator, b) else try allocator.dupe(u8, "");
    var keep = false;
    defer if (!keep) allocator.free(theirs);
    const path = try std.fs.path.join(allocator, &.{ adapter.data_dir, fle_catalog.catalog_file_name });
    defer allocator.free(path);
    const mine = tde.readDecryptedFileNoFollow(allocator, path) catch |err| switch (err) {
        error.FileNotFound => try allocator.dupe(u8, ""),
        else => return err,
    };
    defer allocator.free(mine);

    const unsaved = fle_catalog.globalHasUnsavedRevoke();
    const field = try fle_catalog.differingField(allocator, mine, theirs);
    defer if (field) |name| allocator.free(name);
    if (field == null and !unsaved) return null;
    const own = try fle_catalog.differingField(allocator, mine, "");
    defer if (own) |name| allocator.free(name);
    if (own == null and !unsaved and try raft_store_base.fingerprint(allocator, adapter) == raft_store_base.empty) {
        keep = true;
        return theirs;
    }
    log.err("the field encryption catalog of this node is not the leader's: they differ in the field below, in how it is encrypted or searched or in the roles that may read it. The leader's snapshot is not restored. Find out which of the two is right, then rebuild the node that is wrong (src/distributed/README.md, \"Rebuild one node\")", &.{
        Attr.string("field", field orelse "(a revoked role this node could not save)"),
        Attr.string("path", path),
    });
    return error.FleCatalogDiffers;
}

// CANARY: REQ=REQ-AUDIT-C1-CLUSTER-ID; FEATURE="DistributedCluster"; ASPECT=CatalogsInStoreBase; STATUS=TESTED; TEST=tests/test_audit_raft_cluster_id.zig; OWNER=distributed; UPDATED=2026-12-23
/// Equal for stores with the same index and constraint definitions and the
/// same protected fields; 0 when there are none. The implicit indexes on `id`
/// and the dimension an index took from its vectors do not count.
pub fn fingerprint(allocator: Allocator, adapter: *StorageAdapter) !u64 {
    var sum: u64 = 0;
    const io = std.Io.Threaded.global_single_threaded.io();
    const live = liveCatalog(adapter.data_dir);
    const catalog = live orelse try catalog_mod.Catalog.init(allocator, adapter.data_dir);
    defer if (live == null) {
        catalog.deinit();
        allocator.destroy(catalog);
    };
    {
        catalog.rwlock.lockSharedUncancelable(io);
        defer catalog.rwlock.unlockShared(io);
        var indexes = catalog.indexes.valueIterator();
        while (indexes.next()) |i| {
            if (i.graph.len == 0 and catalog_mod.isAutoIndex(i.name)) continue;
            sum +%= hashOf("index", &.{ i.graph, i.name, i.index_type, i.table_name, i.metric orelse "l2" }, i.columns);
        }
        var constraints = catalog.constraints.valueIterator();
        while (constraints.next()) |c| {
            sum +%= hashOf("constraint", &.{ c.graph, c.name, @tagName(c.constraint_type), c.label, if (c.is_enforced) "1" else "0" }, c.properties);
        }
    }
    const path = try std.fs.path.join(allocator, &.{ adapter.data_dir, fle_catalog.catalog_file_name });
    defer allocator.free(path);
    const fields = tde.readDecryptedFileNoFollow(allocator, path) catch |err| switch (err) {
        error.FileNotFound => return sum,
        else => return err,
    };
    defer allocator.free(fields);
    return sum +% try fle_catalog.fingerprint(allocator, fields);
}

fn hashOf(kind: []const u8, parts: []const []const u8, more: []const []const u8) u64 {
    var h = std.hash.Wyhash.init(0);
    for ([_][]const []const u8{ &.{kind}, parts, more }) |list| for (list) |p| {
        h.update(std.mem.asBytes(&std.mem.nativeToBig(u64, p.len)));
        h.update(p);
    };
    return h.final();
}

pub fn freeAll(allocator: Allocator, files: []const File) void {
    for (files) |f| if (f.bytes) |b| allocator.free(b);
}

/// Put the leader's files in place, before the graphs are swapped: a node
/// that stops after the swap does not restore the snapshot again. `fle`:
/// what `fleToInstall` returned.
pub fn writeAll(allocator: Allocator, data_dir: []const u8, files: []const File, fle: ?[]const u8) !void {
    if (fle) |plain| {
        const path = try std.fs.path.join(allocator, &.{ data_dir, fle_catalog.catalog_file_name });
        defer allocator.free(path);
        try tde.writeEncryptedFilePrivate(allocator, path, plain);
    }
    for (files) |f| if (f.kind == .index) try writeIndexCatalog(allocator, data_dir, f.bytes);
    try syncDir(data_dir);
}

/// Make the running process use the leader's catalogs.
pub fn loadAll(allocator: Allocator, data_dir: []const u8, files: []const File) !void {
    for (files) |f| switch (f.kind) {
        .index => if (liveCatalog(data_dir)) |live| {
            while (!try takeOver(allocator, data_dir, live, f)) {}
            graph_store.resetUniqueFences();
            try unique_constraints.registerCatalogFences(live);
        },
        .fle => try fle_catalog.reloadGlobalCatalog(),
    };
    // Also when the snapshot carries no catalog: the registry changed.
    if (liveCatalog(data_dir)) |live| try live.followGraphRegistry(allocator);
}

/// The rows of the leader's file `f` for `live`. False when a save of the
/// old rows came between: the file is the old one again. Loading takes graph
/// locks, so it is done without the catalog's.
fn takeOver(allocator: Allocator, data_dir: []const u8, live: *catalog_mod.Catalog, f: File) !bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    {
        live.rwlock.lockUncancelable(io);
        defer live.rwlock.unlock(io);
        try writeIndexCatalog(allocator, data_dir, f.bytes);
        try syncDir(data_dir);
    }
    const fresh = try catalog_mod.Catalog.init(live.allocator, data_dir);
    live.rwlock.lockUncancelable(io);
    defer live.rwlock.unlock(io);
    const now = try readFile(allocator, data_dir, .index);
    defer if (now) |b| allocator.free(b);
    const same = if (now) |b| f.bytes != null and std.mem.eql(u8, b, f.bytes.?) else f.bytes == null;
    if (same) {
        live.takeRowsLocked(fresh);
        return true;
    }
    fresh.deinit();
    live.allocator.destroy(fresh);
    return false;
}

fn readFile(allocator: Allocator, data_dir: []const u8, kind: Kind) !?[]u8 {
    const path = try std.fs.path.join(allocator, &.{ data_dir, kind.fileName() });
    defer allocator.free(path);
    const io = std.Io.Threaded.global_single_threaded.io();
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_file_bytes)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

fn writeIndexCatalog(allocator: Allocator, data_dir: []const u8, contents: ?[]const u8) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const cwd = std.Io.Dir.cwd();
    const path = try std.fs.path.join(allocator, &.{ data_dir, Kind.index.fileName() });
    defer allocator.free(path);
    const bytes = contents orelse return cwd.deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    const tmp = try std.fmt.allocPrint(allocator, "{s}.restore", .{path});
    defer allocator.free(tmp);
    {
        var file = try cwd.createFile(io, tmp, .{ .permissions = std.Io.File.Permissions.fromMode(0o600) });
        defer file.close(io);
        try file.writeStreamingAll(io, bytes);
        try file.sync(io);
    }
    try cwd.rename(tmp, cwd, path, io);
}
