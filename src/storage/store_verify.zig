// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

// CANARY: REQ=REQ-AUDIT-LIVE-VERIFY; FEATURE="Storage CLI"; ASPECT=DamagedGraphFails; STATUS=TESTED; TEST=tests/test_audit_live_damaged_store.zig; OWNER=storage; UPDATED=2026-12-23
//! `geode storage verify`: can a server read all of every graph in a data
//! directory, and if not, which file is it?
//!
//! The store is only read. The storage engine has no read-only open (its open
//! replays the log, writes manifests and creates files), so the graphs are
//! opened in a copy beside the data directory, which is deleted afterwards.
//! There each graph is opened and loaded as a server does it, every record is
//! read, and every page of its files is checked. Pages are judged after the
//! open, which repairs the ones a crash cut short.
//!
//! Not judged: files a server makes again when they are damaged (the property
//! indexes, `*.snap`, `idmap.snapshot`).

const std = @import("std");
const builtin = @import("builtin");
const gs = @import("graph_storage");
const graph_store = @import("../graph_store.zig");
const adapter_mod = @import("graph_storage_adapter.zig");
const tde = @import("tde_file_encryption.zig");
const tde_page_tail = @import("tde_page_tail.zig");
const dangling_edges = @import("dangling_edges.zig");
const txn_durable_undo = @import("../txn_durable_undo.zig");
const store_copy = @import("store_copy.zig");
const backup = @import("storage/backup");
const catalog_mod = @import("../schema/catalog.zig");
const unique_constraints = @import("../execution/unique_constraints.zig");

const Allocator = std.mem.Allocator;
const io = std.Io.Threaded.global_single_threaded.io();

// CANARY: REQ=REQ-AUDIT-LIVE-VERIFY-COPY; FEATURE="Storage CLI"; ASPECT=NoSecretsNoLeftovers; STATUS=TESTED; TEST=tests/test_audit_live_verify_copy.zig; OWNER=storage; UPDATED=2026-12-24
/// Not copied: they hold no graph, backups can be larger than the store, and
/// no check needs a key or password file (GEODE_TDE_KEY comes from the
/// environment, and the seals of the auth records are not checked).
const not_the_store = [_][]const u8{ "backups", "raft" } ++ backup.excluded_data_dir_files;
const never_copied = [_][]const u8{backup.audit_seed_file_name};

/// In a working directory: says whose it is, and is locked while in use.
const owner_name = "geode-storage-verify";

const registry_name = "graph_registry.dat";
const catalog_name = "geode_catalog.dat";

/// Damage named per file at most; the rest is counted.
const max_named = 20;

/// The path is relative to the data directory.
pub const Finding = store_copy.Unread;

pub const Options = struct {
    /// Where the copy is made; null: beside the store.
    work_parent: ?[]const u8 = null,
    /// Check the UNIQUE and NODE KEY constraints too.
    constraints: bool = false,
};

pub const Graph = struct {
    /// Null: no registry entry names the directory.
    name: ?[]const u8,
    dir: []const u8,
    nodes: u64 = 0,
    edges: u64 = 0,
    err: ?anyerror = null,
    findings: std.ArrayList(Finding) = .empty,
    dangling: std.ArrayList(dangling_edges.Edge) = .empty,

    pub fn ok(self: *const Graph) bool {
        return self.err == null and self.findings.items.len == 0 and (self.dangling.items.len == 0 or self.isSecurity());
    }

    /// Its records of users and roles are left to an administrator: what looks
    /// wrong there is said, and is no failure.
    pub fn isSecurity(self: *const Graph) bool {
        return self.name != null and std.mem.eql(u8, self.name.?, graph_store.SECURITY_GRAPH_NAME);
    }
};

pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    graphs: []Graph = &.{},
    /// Print each dangling relationship, not only how many.
    list_dangling: bool = false,
    /// UNIQUE and NODE KEY constraints whose data was checked, once per graph.
    constraints: u64 = 0,
    /// Damage of files that belong to no graph.
    findings: std.ArrayList(Finding) = .empty,

    pub fn deinit(self: *Report) void {
        self.arena.deinit();
    }

    pub fn ok(self: *const Report) bool {
        if (self.findings.items.len > 0) return false;
        for (self.graphs) |*g| if (!g.ok()) return false;
        return true;
    }

    /// Nodes of the registered graphs, `__geode_security` excepted.
    pub fn nodeCount(self: *const Report) u64 {
        var n: u64 = 0;
        for (self.graphs) |g| {
            const name = g.name orelse continue;
            if (!std.mem.eql(u8, name, graph_store.SECURITY_GRAPH_NAME)) n += g.nodes;
        }
        return n;
    }

    pub fn writeText(self: *const Report, w: *std.Io.Writer) !void {
        for (self.findings.items) |f| try w.print("FAIL {s}: {s}\n", .{ f.path, f.what });
        for (self.graphs) |*g| {
            if (g.name) |name| try w.print("graph '{s}' ({s}): ", .{ name, g.dir }) else try w.print("graph directory {s} (in no registry entry): ", .{g.dir});
            if (g.ok()) {
                try w.print("PASS, {d} nodes, {d} relationships\n", .{ g.nodes, g.edges });
            } else if (g.err) |err| {
                try w.print("FAIL, a server cannot open it ({t})\n", .{err});
            } else try w.writeAll(if (g.findings.items.len > 0) "FAIL, some of its data cannot be read\n" else "FAIL, queries that follow some of its relationships fail\n");
            for (g.findings.items) |f| try w.print("  {s}: {s}\n", .{ f.path, f.what });
            for (try self.danglingTypes(g)) |t| try w.print("  {d} relationships of type {s} {s} (start node deleted: {d}, end node deleted: {d}, both: {d})\n", .{ t.start_deleted + t.end_deleted + t.both_deleted, t.type, if (g.isSecurity()) "should be checked, their nodes were deleted" else "lead from or to deleted nodes", t.start_deleted, t.end_deleted, t.both_deleted });
            if (self.list_dangling or g.isSecurity()) for (g.dangling.items) |e| {
                try w.print("    {s} relationship {?d}: from node {?d}{s} to node {?d}{s}\n", .{ e.type, e.id, e.start, if (e.start_deleted) " (deleted)" else "", e.end, if (e.end_deleted) " (deleted)" else "" });
            };
        }
    }

    const DanglingType = struct { type: []const u8, start_deleted: u64 = 0, end_deleted: u64 = 0, both_deleted: u64 = 0 };

    fn danglingTypes(self: *const Report, g: *const Graph) ![]DanglingType {
        var out: std.ArrayList(DanglingType) = .empty;
        const arena = @constCast(&self.arena).allocator();
        edges: for (g.dangling.items) |e| {
            const n: DanglingType = .{
                .type = e.type,
                .start_deleted = @intFromBool(e.start_deleted and !e.end_deleted),
                .end_deleted = @intFromBool(e.end_deleted and !e.start_deleted),
                .both_deleted = @intFromBool(e.start_deleted and e.end_deleted),
            };
            for (out.items) |*t| if (std.mem.eql(u8, t.type, e.type)) {
                t.start_deleted += n.start_deleted;
                t.end_deleted += n.end_deleted;
                t.both_deleted += n.both_deleted;
                continue :edges;
            };
            try out.append(arena, n);
        }
        return out.items;
    }

    pub fn writeJson(self: *const Report, w: *std.Io.Writer) !void {
        if (self.ok()) {
            try w.print("{{\"graph_store_ok\":true,\"node_count\":{d}", .{self.nodeCount()});
        } else {
            try w.print("{{\"graph_store_ok\":false,\"error\":\"{s}\"", .{self.firstError()});
        }
        if (self.constraints > 0) try w.print(",\"constraints\":{d}", .{self.constraints});
        try w.writeAll(",\"files\":");
        try std.json.Stringify.value(self.findings.items, .{}, w);
        try w.writeAll(",\"graphs\":[");
        for (self.graphs, 0..) |*g, i| {
            if (i > 0) try w.writeByte(',');
            try std.json.Stringify.value(.{
                .name = g.name,
                .directory = g.dir,
                .ok = g.ok(),
                .nodes = g.nodes,
                .relationships = g.edges,
                .@"error" = if (g.err) |err| @errorName(err) else null,
                .files = g.findings.items,
                .dangling = try self.danglingTypes(g),
                .dangling_relationships = if (self.list_dangling or g.isSecurity()) g.dangling.items else null,
            }, .{}, w);
        }
        try w.writeAll("]}\n");
    }

    fn firstError(self: *const Report) []const u8 {
        for (self.graphs) |g| if (g.err) |err| return @errorName(err);
        for (self.graphs) |g| if (g.findings.items.len > 0) return "DataCorruption";
        return if (self.findings.items.len > 0) "DataCorruption" else "DanglingRelationships";
    }
};

/// Verify the store in `data_dir`, which nothing else may write meanwhile, in
/// a copy. Uses the process's global graph store. Errors mean that nothing was verified.
pub fn verify(gpa: Allocator, data_dir: []const u8, options: Options) !Report {
    var report: Report = .{ .arena = .init(gpa) };
    errdefer report.deinit();
    const arena = report.arena.allocator();

    const data = try std.Io.Dir.cwd().realPathFileAlloc(io, data_dir, arena);
    var src = try std.Io.Dir.cwd().openDir(io, data, .{ .iterate = true });
    defer src.close(io);

    const parent = options.work_parent orelse std.fs.path.dirname(data) orelse return error.DataDirIsRoot;
    removeLeftovers(arena, parent, data) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => std.debug.print("Warning: could not look for the working copy of an earlier verify in {s} ({t})\n", .{ parent, err }),
    };
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const work_name = try std.fmt.allocPrint(arena, "{s}.verify-{x}", .{ std.fs.path.basename(data), &rnd });
    const work = try std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, parent, "/"), work_name });
    var parent_dir = std.Io.Dir.cwd().openDir(io, parent, .{}) catch return error.WorkDirNotWritable;
    defer parent_dir.close(io);
    parent_dir.createDir(io, work_name, .fromMode(0o700)) catch return error.WorkDirNotWritable;
    // Without the owner check of `openOwn`: some network file systems report
    // another owner for what this user makes.
    var work_dir = parent_dir.openDir(io, work_name, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
        parent_dir.deleteDir(io, work_name) catch {};
        return err;
    };
    defer work_dir.close(io);
    defer removeWork(parent_dir, work_dir, work_name);
    const owner = try lockOwner(work_dir, true);
    defer owner.close(io);
    try owner.writePositionalAll(io, data, 0);

    var v: Verifier = .{ .gpa = gpa, .arena = arena, .report = &report, .src = src, .work = work, .constraints = options.constraints };
    try v.run();
    return report;
}

/// The directory `name` itself, not what a link leads to, and only if it
/// belongs to this user. What is done to it afterwards goes through the
/// handle: in a directory that others can write to, the name can change.
fn openOwn(parent: std.Io.Dir, name: []const u8) !std.Io.Dir {
    var dir = try parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
    errdefer dir.close(io);
    if (comptime builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        const rc = linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true }, &st);
        if (linux.errno(rc) != .SUCCESS or st.uid != linux.geteuid()) return error.NotOwned;
    }
    return dir;
}

fn lockOwner(work: std.Io.Dir, create: bool) !std.Io.File {
    return if (create)
        work.createFile(io, owner_name, .{ .read = true, .exclusive = true, .permissions = .fromMode(0o600), .lock = .exclusive })
    else
        work.openFile(io, owner_name, .{ .mode = .read_write, .lock = .exclusive, .lock_nonblocking = true, .follow_symlinks = false });
}

/// Deletes the working directories in `parent` that a verify of `data` left
/// when it was killed: they have the name, are this user's, hold a file that
/// names `data`, and no process has that file locked. Anything else stays.
fn removeLeftovers(arena: Allocator, parent: []const u8, data: []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(io, parent, .{ .iterate = true });
    defer dir.close(io);
    const prefix = try std.fmt.allocPrint(arena, "{s}.verify-", .{std.fs.path.basename(data)});
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .directory or !std.mem.startsWith(u8, e.name, prefix)) continue;
        const digits = e.name[prefix.len..];
        if (digits.len != 16) continue;
        for (digits) |c| if (!std.ascii.isHex(c)) break else {} else try names.append(arena, try arena.dupe(u8, e.name));
    }
    for (names.items) |name| {
        var work = openOwn(dir, name) catch continue;
        defer work.close(io);
        const owner = lockOwner(work, false) catch continue;
        defer owner.close(io);
        const named = try arena.alloc(u8, data.len + 1);
        const n = owner.readPositionalAll(io, named, 0) catch continue;
        if (!std.mem.eql(u8, named[0..n], data)) continue;
        std.debug.print("Removing the working copy that a verify which was ended left behind: {s}/{s}\n", .{ parent, name });
        removeWork(dir, work, name);
    }
}

/// The file that says whose the directory is goes last, so that a removal cut
/// short can be done again.
fn removeWork(parent: std.Io.Dir, work: std.Io.Dir, name: []const u8) void {
    for ([_][]const u8{ "store", "closed", owner_name }) |entry| removeTree(work, entry);
    parent.deleteDir(io, name) catch |err| std.debug.print("Warning: could not delete the working copy {s} ({t})\n", .{ name, err });
}

/// Files the copy's store still makes can outrun one pass.
fn removeTree(dir: std.Io.Dir, name: []const u8) void {
    for (0..20) |_| {
        dir.deleteTree(io, name) catch {};
        dir.access(io, name, .{}) catch return;
        io.sleep(.fromMilliseconds(50), .awake) catch {};
    }
}

const Verifier = struct {
    gpa: Allocator,
    arena: Allocator,
    report: *Report,
    src: std.Io.Dir,
    work: []const u8,
    constraints: bool,

    fn copierOf(self: *Verifier) store_copy.Copier {
        return .{ .gpa = self.gpa, .arena = self.arena, .src = self.src, .work = self.work, .skip = &not_the_store, .skip_anywhere = &never_copied, .skip_audit_seeds = true, .elsewhere = "--work-dir <dir> names another place" };
    }

    fn run(self: *Verifier) !void {
        const copy = try std.fmt.allocPrint(self.arena, "{s}/store", .{self.work});
        try std.Io.Dir.cwd().createDir(io, copy, .fromMode(0o700));
        var dst = try std.Io.Dir.cwd().openDir(io, copy, .{});
        defer dst.close(io);
        var copier = self.copierOf();
        try copier.copyTree(self.src, dst, "");
        // Whatever asks for the process's store gets the copy, never the store
        // GEODE_DATA_DIR names.
        graph_store.setDataDirOverride(self.gpa, copy);

        const key = try tde.loadKey(self.arena);
        var registry = gs.registry.GraphRegistry.init(self.gpa);
        defer registry.deinit();
        const has_registry = if (self.src.access(io, registry_name, .{})) |_| true else |_| false;
        var registry_ok = has_registry;
        if (has_registry) adapter_mod.readRegistryOffline(self.gpa, &registry, copy, key) catch |err| {
            if (err == error.OutOfMemory) return err;
            registry_ok = false;
            try self.report.findings.append(self.arena, .{ .path = registry_name, .what = try std.fmt.allocPrint(self.arena, "it cannot be read ({t}), and without it a server does not start", .{err}) });
        };
        try self.checkUndoLog(copy, key);

        const graphs = try self.listGraphs(if (registry_ok) &registry else null, has_registry);
        self.report.graphs = graphs;
        for (copier.unread.items) |f| {
            const owner = for (graphs) |*g| {
                if (std.mem.startsWith(u8, f.path, g.dir)) break g;
            } else null;
            const list = if (owner) |g| &g.findings else &self.report.findings;
            try list.append(self.arena, f);
        }

        // Registered graphs as a server opens them.
        if (registry_ok) {
            // A background index build would only race the deletion of the copy.
            _ = setenv("GEODE_DISABLE_EAGER_EXACT_REBUILD_ON_REOPEN", "1", 1);
            // `initGlobalStore` ends the process when it cannot open one.
            if (graph_store.openDetachedAdapter(self.gpa, copy)) |probe| probe.deinit() else |err| {
                try self.report.findings.append(self.arena, .{ .path = ".", .what = try std.fmt.allocPrint(self.arena, "a server cannot open the data directory ({t})", .{err}) });
                return;
            }
            const store = try graph_store.initGlobalStore(self.gpa, copy);
            defer graph_store.deinitGlobalStore();
            const adapter = graph_store.getGlobalAdapter() orelse return error.StorageAdapterUnavailable;
            for (graphs) |*g| {
                const name = g.name orelse continue;
                self.openRegistered(store, adapter, g, name) catch |err| try self.failed(g, err);
            }
            // Loading it asks the store for its graphs.
            try self.checkCatalog(copy, store, graphs);
        }
        for (graphs) |*g| {
            if (registry_ok and g.name != null) continue;
            self.openByDirectory(copy, g, key) catch |err| try self.failed(g, err);
        }
        for (graphs) |*g| {
            try self.checkPages(copy, g, key);
            if (g.err != null) try self.checkClosedFiles(g, key);
            // The server's own load refused it: look at the records one by one.
            if (g.err != null and g.findings.items.len == 0) self.openByDirectory(copy, g, key) catch |err| try self.failed(g, err);
            if (g.err != null and g.findings.items.len == 0) try self.find(g, g.dir, "opening it fails, and no single file could be found at fault", .{});
        }
    }

    fn failed(_: *Verifier, g: *Graph, err: anyerror) !void {
        switch (err) {
            // Of this machine, not of the graph.
            error.OutOfMemory, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.ThreadQuotaExceeded, error.NoSpaceLeft, error.DiskQuota => return err,
            else => if (g.err == null) {
                g.err = err;
            },
        }
    }

    fn find(self: *Verifier, g: *Graph, path: []const u8, comptime fmt: []const u8, args: anytype) !void {
        const what = try std.fmt.allocPrint(self.arena, fmt, args);
        for (g.findings.items) |f| if (std.mem.eql(u8, f.path, path) and std.mem.eql(u8, f.what, what)) return;
        try g.findings.append(self.arena, .{ .path = try self.arena.dupe(u8, path), .what = what });
    }

    /// The registry's graphs, then the graph directories it does not name.
    fn listGraphs(self: *Verifier, registry: ?*const gs.registry.GraphRegistry, has_registry: bool) ![]Graph {
        var out: std.ArrayList(Graph) = .empty;
        if (registry) |r| for (r.entries.items) |e| {
            try out.append(self.arena, .{
                .name = try self.arena.dupe(u8, e.name),
                .dir = try self.arena.dupe(u8, &std.fmt.bytesToHex(e.uuid, .lower)),
            });
        };
        var it = self.src.iterate();
        entries: while (try it.next(io)) |e| {
            if (!store_copy.isGraphDir(e.name)) continue;
            if ((try self.src.statFile(io, e.name, .{})).kind != .directory) continue;
            for (out.items) |g| if (std.mem.eql(u8, g.dir, e.name)) continue :entries;
            try out.append(self.arena, .{ .name = null, .dir = try self.arena.dupe(u8, e.name) });
        }
        if (!has_registry and out.items.len > 0) {
            try self.report.findings.append(self.arena, .{ .path = registry_name, .what = "it is missing, so a server finds none of the graphs" });
        }
        return out.toOwnedSlice(self.arena);
    }

    fn openRegistered(self: *Verifier, store: *graph_store.GraphStore, adapter: *adapter_mod.StorageAdapter, g: *Graph, name: []const u8) !void {
        self.src.access(io, g.dir, .{}) catch |err| {
            try self.find(g, g.dir, "the graph's directory cannot be found ({t})", .{err});
            return err;
        };
        var uuid: [16]u8 = undefined;
        _ = try std.fmt.hexToBytes(&uuid, g.dir);
        const mg = try adapter.openGraphWithUuid(name, uuid);
        try store.requireGraphHydrated(name);
        try self.readRecords(g, mg.engine);
        if (mg.fts_adapter) |fts| try self.checkFulltext(g, fts);
    }

    /// Without the registry's help, or for a directory it does not name.
    fn openByDirectory(self: *Verifier, copy: []const u8, g: *Graph, key: ?[32]u8) !void {
        var uuid: [16]u8 = undefined;
        _ = try std.fmt.hexToBytes(&uuid, g.dir);
        const engine = try gs.ShardedGraphEngine.open(self.gpa, copy, uuid, .{ .data_dir = copy, .encryption_key = key });
        defer engine.close() catch {};
        try self.readRecords(g, engine);
    }

    /// Read every node with its labels, properties and outgoing relationships.
    fn readRecords(self: *Verifier, g: *Graph, engine: *gs.ShardedGraphEngine) !void {
        const Walk = struct {
            gpa: Allocator,
            arena: Allocator,
            engine: *gs.ShardedGraphEngine,
            shard: *gs.GraphEngine,
            dangling: *std.ArrayList(dangling_edges.Edge),
            nodes: u64 = 0,
            edges: u64 = 0,
            /// Nodes with a record that cannot be read.
            bad: u64 = 0,
            /// Relationships to a node that has no record, not even a deleted one.
            loose: u64 = 0,
            /// Sum over the relationships as read from their start, minus the
            /// same as read from their end: 0 when both name the same ones.
            unmatched: u64 = 0,
            incoming: u64 = 0,
            first: ?anyerror = null,

            fn visit(w: *@This(), slot: gs.NodeId, rec: gs.node.NodeRec) void {
                w.nodes += 1;
                w.node(slot, rec) catch |err| {
                    w.bad += 1;
                    if (w.first == null) w.first = err;
                };
            }

            fn deleted(w: *@This(), slot: u64, rec: gs.node.NodeRec) anyerror!void {
                w.loose += try dangling_edges.ofNode(w.arena, w.engine, slot, rec, w.dangling);
            }

            fn node(w: *@This(), slot: u64, rec: gs.node.NodeRec) !void {
                w.gpa.free(try w.shard.label_store.getLabels(rec.label_head, w.gpa));
                try w.properties(rec.prop_head);
                var in = try w.engine.expandInIter(slot, null);
                defer in.deinit();
                while (try in.next()) |e| {
                    w.incoming += 1;
                    w.unmatched -%= mark(e.neighbor, slot, e);
                }
                if (rec.out_head == 0) return;
                var it = w.shard.adj_out.expand(rec.out_head, null);
                defer it.deinit();
                while (try it.next()) |e| {
                    w.edges += 1;
                    w.unmatched +%= mark(slot, e.neighbor, e);
                    try w.properties(e.prop_head);
                }
                w.loose += try dangling_edges.ofNode(w.arena, w.engine, slot, rec, w.dangling);
            }

            fn mark(from: u64, to: u64, e: gs.edge.EdgeEntry) u64 {
                return std.hash.Wyhash.hash(e.rel_type, std.mem.asBytes(&[3]u64{ from, to, e.edge_id }));
            }

            fn properties(w: *@This(), head: u64) !void {
                if (head == 0) return;
                var it = w.shard.prop_store.getAllProperties(head);
                defer it.deinit();
                while (try it.next()) |_| {}
            }
        };
        var unmatched: u64 = 0;
        var incoming: u64 = 0;
        var complete = true;
        g.dangling.clearRetainingCapacity();
        for (engine.shards, 0..) |shard, index| {
            const path = try std.fmt.allocPrint(self.arena, "{s}/graphs/{s}", .{ g.dir, &std.fmt.bytesToHex(shard.graph_uuid, .lower) });
            var w: Walk = .{ .gpa = self.gpa, .arena = self.arena, .engine = engine, .shard = shard, .dangling = &g.dangling };
            shard.node_store.scanNodes(shard.manifest.next_node_id, &w, Walk.visit) catch |err| {
                try self.find(g, path, "its nodes cannot be read to the end ({t})", .{err});
            };
            dangling_edges.deletedNodes(engine, index, &w, Walk.deleted) catch |err| {
                if (err == error.OutOfMemory) return err;
                try self.find(g, path, "relationships of deleted nodes cannot be read ({t})", .{err});
            };
            // As the server's own scans: fewer records than the shard counts
            // means node pages that were lost or zeroed, which read as new ones.
            if (w.nodes < shard.manifest.node_count) {
                try self.find(g, try std.fmt.allocPrint(self.arena, "{s}/nodes.store", .{path}), "{d} nodes are there and the shard counts {d}; a server refuses to read the graph", .{ w.nodes, shard.manifest.node_count });
            }
            g.nodes += w.nodes;
            g.edges += w.edges;
            if (w.first) |err| {
                if (err == error.OutOfMemory) return err;
                try self.find(g, path, "labels, properties or relationships of {d} nodes cannot be read ({t})", .{ w.bad, err });
            }
            if (w.loose > 0) try self.find(g, path, "{d} relationships lead to nodes that have no record; that is damage, no node was deleted there", .{w.loose});
            unmatched +%= w.unmatched;
            incoming += w.incoming;
            if (w.first != null or w.loose > 0) complete = false;
        }
        if (complete and g.dangling.items.len == 0 and (unmatched != 0 or incoming != g.edges)) {
            try self.find(g, g.dir, "{d} relationships are found from their start and {d} from their end, or not the same ones", .{ g.edges, incoming });
        }
    }

    fn checkFulltext(self: *Verifier, g: *Graph, fts: anytype) !void {
        const path = try std.fmt.allocPrint(self.arena, "{s}/fts", .{g.dir});
        var dir = self.src.openDir(io, path, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            if (e.kind != .directory) continue;
            fts.openIndex(e.name) catch |err| switch (err) {
                error.IndexExists => {},
                error.OutOfMemory => return err,
                else => try self.find(g, try std.fmt.allocPrint(self.arena, "{s}/{s}", .{ path, e.name }), "the full-text index cannot be opened ({t}); CALL geode.fts.rebuild makes it again", .{err}),
            };
        }
    }

    /// Every page of the graph's files, as the engine reads one.
    fn checkPages(self: *Verifier, copy: []const u8, g: *Graph, key: ?[32]u8) !void {
        const shards = try std.fmt.allocPrint(self.arena, "{s}/graphs", .{g.dir});
        const page_size = (gs.GraphConfig{ .data_dir = copy }).page_size;
        const page = try self.gpa.alloc(u8, page_size);
        defer self.gpa.free(page);
        var root = try std.Io.Dir.cwd().openDir(io, copy, .{});
        defer root.close(io);
        var dir = root.openDir(io, shards, .{ .iterate = true }) catch return;
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |shard| {
            if (!store_copy.isGraphDir(shard.name)) continue;
            for (tde_page_tail.paged_files) |id| {
                const path = try std.fmt.allocPrint(self.arena, "{s}/{s}/{s}", .{ shards, shard.name, gs.file_manager.FILE_NAMES[@intFromEnum(id)] });
                const file = root.openFile(io, path, .{}) catch continue;
                defer file.close(io);
                const pager: gs.pager.Pager = .{ .file = file, .page_size = page_size, .file_id = id, .encryption = if (key) |k| .init(k) else null };
                const pages = try pager.pageCount();
                var bad: u64 = 0;
                for (0..pages) |n| pager.readPage(n, page) catch |err| {
                    bad += 1;
                    if (bad <= max_named) try self.find(g, path, "page {d} cannot be read ({t})", .{ n, err });
                };
                if (bad > max_named) try self.find(g, path, "{d} of its {d} pages cannot be read", .{ bad, pages });
            }
        }
    }

    /// What `checkPages` cannot see of a graph that does not open: missing
    /// files, the shard list, manifests, logs and label names. On a new copy of
    /// them, as they were before anything tried to open them.
    fn checkClosedFiles(self: *Verifier, g: *Graph, key: ?[32]u8) !void {
        self.src.access(io, g.dir, .{}) catch return;
        const again = try std.fmt.allocPrint(self.arena, "{s}/closed", .{self.work});
        const root = try std.fmt.allocPrint(self.arena, "{s}/{s}", .{ again, g.dir });
        var from = try self.src.openDir(io, g.dir, .{ .iterate = true });
        defer from.close(io);
        var to = try std.Io.Dir.cwd().createDirPathOpen(io, root, .{});
        defer to.close(io);
        defer std.Io.Dir.cwd().deleteTree(io, again) catch {};
        // Unreadable files were noted by the first copy.
        var copier = self.copierOf();
        try copier.copyTree(from, to, g.dir);

        const manifest = gs.shard_manifest.readFromDir(self.gpa, root) catch |err| {
            if (err == error.OutOfMemory) return err;
            return self.find(g, try std.fmt.allocPrint(self.arena, "{s}/shard_manifest.json", .{g.dir}), "it cannot be read ({t})", .{err});
        };
        for (manifest.per_shard_uuids) |uuid| {
            const shard = try std.fmt.allocPrint(self.arena, "{s}/graphs/{s}", .{ g.dir, &std.fmt.bytesToHex(uuid, .lower) });
            var gd = gs.graph_dir.GraphDir.open(self.gpa, root, uuid) catch |err| {
                if (err == error.OutOfMemory) return err;
                try self.find(g, shard, "the shard's directory cannot be opened ({t})", .{err});
                continue;
            };
            defer gd.deinit();
            var tool = gs.verify.VerifyTool.init(self.gpa);
            tool.encryption_key = key;
            var result = tool.verifyGraph(&gd, (gs.GraphConfig{ .data_dir = root }).page_size) catch |err| {
                if (err == error.OutOfMemory) return err;
                try self.find(g, shard, "it cannot be read ({t})", .{err});
                continue;
            };
            defer result.deinit();
            // "<file>: <what>". It knows neither encrypted pages nor the format
            // of free.store, so of the store files only a missing one counts.
            for (result.errors.items) |msg| {
                const colon = std.mem.indexOf(u8, msg, ": ") orelse continue;
                if (std.mem.endsWith(u8, msg[0..colon], ".store") and !std.mem.endsWith(u8, msg, ": missing")) continue;
                try self.find(g, try std.fmt.allocPrint(self.arena, "{s}/{s}", .{ shard, msg[0..colon] }), "{s}", .{msg[colon + 2 ..]});
            }
        }
    }

    fn checkCatalog(self: *Verifier, copy: []const u8, store: *graph_store.GraphStore, graphs: []Graph) !void {
        const catalog = catalog_mod.Catalog.init(self.gpa, copy) catch |err| {
            if (err == error.OutOfMemory) return err;
            try self.report.findings.append(self.arena, .{ .path = catalog_name, .what = try std.fmt.allocPrint(self.arena, "the schema catalog cannot be read ({t})", .{err}) });
            return;
        };
        defer {
            catalog.deinit();
            self.gpa.destroy(catalog);
        }
        if (!self.constraints) return;
        for (try catalog.copyEnforcedConstraints(self.arena)) |rule| {
            if (!catalog_mod.enforcesUnique(rule)) continue;
            for (graphs) |*g| {
                const name = g.name orelse continue;
                if (g.err != null or !catalog_mod.rowInGraph(rule.graph, name)) continue;
                const twice = unique_constraints.countDuplicateGroups(store, name, rule.label, rule.properties) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    try self.find(g, g.dir, "the constraint {s} cannot be checked ({t})", .{ rule.name, err });
                    continue;
                };
                self.report.constraints += 1;
                if (twice > 0) try self.find(g, g.dir, "{d} values occur more than once, against the constraint {s}", .{ twice, rule.name });
            }
        }
    }

    /// The log of open transactions. A record cut off at its end is what a
    /// crash leaves.
    fn checkUndoLog(self: *Verifier, copy: []const u8, key: ?[32]u8) !void {
        const path = try std.fs.path.join(self.arena, &.{ copy, txn_durable_undo.file_name });
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, self.gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer self.gpa.free(bytes);
        if (bytes.len == 0) return;
        self.parseUndoLog(copy, key, bytes) catch |err| {
            if (err == error.OutOfMemory) return err;
            try self.report.findings.append(self.arena, .{ .path = txn_durable_undo.file_name, .what = try std.fmt.allocPrint(self.arena, "the log of open transactions cannot be read ({t})", .{err}) });
        };
    }

    fn parseUndoLog(self: *Verifier, copy: []const u8, key: ?[32]u8, bytes: []const u8) !void {
        var cipher = try txn_durable_undo.cipherForDataDir(self.gpa, copy, key);
        defer if (cipher) |*c| c.deinit();
        var parsed = try txn_durable_undo.parse(self.gpa, if (cipher) |*c| c else null, bytes);
        parsed.deinit(self.gpa);
    }
};

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
