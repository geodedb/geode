// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros

// CANARY: REQ=REQ-AUDIT-LIVE-DANGLING-REPAIR; FEATURE="Storage CLI"; ASPECT=DanglingRelationshipsMovedToFile; STATUS=TESTED; TEST=tests/test_audit_live_dangling_repair.zig; OWNER=storage; UPDATED=2026-12-24
//! `geode storage repair --dangling-relationships`: a new copy of a store
//! without the relationships that `dangling_edges` proves to lead from or to a
//! deleted node. Each is first written, with its properties, to a file beside
//! the copy. `__geode_security` is copied as it is.

const std = @import("std");
const builtin = @import("builtin");
const gs = @import("graph_storage");
const graph_store = @import("../graph_store.zig");
const adapter_mod = @import("graph_storage_adapter.zig");
const dangling_edges = @import("dangling_edges.zig");
const graph_archive = @import("graph_archive.zig");
const store_copy = @import("store_copy.zig");
const store_verify = @import("store_verify.zig");
const txn_durable_undo = @import("../txn_durable_undo.zig");

const Allocator = std.mem.Allocator;
const io = std.Io.Threaded.global_single_threaded.io();
const cwd = std.Io.Dir.cwd;

/// Not copied: backups can be larger than the store, the lock is the source's.
const not_copied = [_][]const u8{ "backups", ".geode.lock" };

pub const Outcome = struct {
    arena: std.heap.ArenaAllocator,
    /// Left out of the copy, and in `file`.
    removed: u64 = 0,
    file: []const u8 = "",
    /// Found in `__geode_security` and left there.
    left_in_security: u64 = 0,
    /// What was read in the finished copy; null when none was made.
    check: ?store_verify.Report = null,
    /// The copy is at the target.
    written: bool = false,

    pub fn deinit(self: *Outcome) void {
        if (self.check) |*c| c.deinit();
        self.arena.deinit();
    }
};

pub const Options = struct {
    key: ?[32]u8,
    /// The removed relationships of an encrypted store may be written to a
    /// file that is not encrypted.
    clear_text: bool,
};

/// Write a copy of the store in `data_dir`, which nothing may write meanwhile,
/// to the new or empty directory `target`. `data_dir` is only read. Neither
/// the copy nor the file is there unless `Outcome.written`.
pub fn repair(gpa: Allocator, data_dir: []const u8, target_arg: []const u8, options: Options) !Outcome {
    if (options.key != null and !options.clear_text) return error.ClearTextNotAllowed;
    var out: Outcome = .{ .arena = .init(gpa) };
    errdefer out.deinit();
    const arena = out.arena.allocator();

    const data = try cwd().realPathFileAlloc(io, data_dir, arena);
    var src = try cwd().openDir(io, data, .{ .iterate = true });
    defer src.close(io);
    // A member's store is one with the other members' and with the Raft log.
    if (src.access(io, "raft", .{})) |_| return error.ClusterMember else |_| {}
    const target = try store_copy.newTarget(arena, data, target_arg);
    try refuseOpenTransactions(gpa, data, options.key);
    out.file = try std.fmt.allocPrint(arena, "{s}.removed-relationships.jsonl", .{target});
    const file = cwd().createFile(io, out.file, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch |err| return if (err == error.PathAlreadyExists) error.RemovedFileExists else err;
    defer if (!out.written) cwd().deleteFile(io, out.file) catch {};
    defer file.close(io);

    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const staging = try std.fmt.allocPrint(arena, "{s}.repair-{x}", .{ target, &rnd });
    try cwd().createDir(io, staging, .fromMode(0o700));
    defer if (!out.written) cwd().deleteTree(io, staging) catch {};
    {
        var dst = try cwd().openDir(io, staging, .{});
        defer dst.close(io);
        // The check afterwards works on a second copy.
        var copier: store_copy.Copier = .{ .gpa = gpa, .arena = arena, .src = src, .work = staging, .skip = &not_copied, .elsewhere = "name a --target on another file system", .copies = 2 };
        try copier.copyTree(src, dst, "");
        if (copier.unread.items.len > 0) {
            for (copier.unread.items) |f| std.debug.print("{s}: {s}\n", .{ f.path, f.what });
            return error.SourceUnreadable;
        }
    }

    var buf: [8192]u8 = undefined;
    var writer = file.writerStreaming(io, &buf);
    var registry = gs.registry.GraphRegistry.init(gpa);
    defer registry.deinit();
    try adapter_mod.readRegistryOffline(gpa, &registry, staging, options.key);
    for (registry.entries.items) |e| {
        const engine = try gs.ShardedGraphEngine.open(gpa, staging, e.uuid, .{ .data_dir = staging, .encryption_key = options.key });
        var open = true;
        defer if (open) engine.deinit();
        const edges = try find(arena, engine);
        if (std.mem.eql(u8, e.name, graph_store.SECURITY_GRAPH_NAME)) {
            out.left_in_security = edges.len;
            continue;
        }
        if (edges.len == 0) continue;
        for (edges) |edge| try writeEdge(&writer.interface, gpa, engine, e.name, edge);
        // On disk before the copy is without them.
        try writer.interface.flush();
        try file.sync(io);
        for (edges) |edge| try remove(engine, edge);
        try engine.checkpoint();
        open = false;
        try engine.close();
        out.removed += edges.len;
    }
    if (out.removed == 0) return out;
    if (comptime builtin.os.tag == .linux) try graph_archive.syncTree(gpa, staging);

    out.check = try store_verify.verify(gpa, staging, .{ .constraints = true });
    if (!out.check.?.ok()) return out;

    cwd().rename(staging, cwd(), target, io) catch |err| return if (err == error.DirNotEmpty) error.TargetNotEmpty else err;
    out.written = true;
    if (comptime builtin.os.tag == .linux) store_copy.syncDir(std.fs.path.dirname(target).?) catch |err|
        std.debug.print("Warning: the directory {s} could not be synced ({t}); a power loss now could undo its creation.\n", .{ target, err });
    return out;
}

/// The next start undoes them, by what it finds under their ids.
fn refuseOpenTransactions(gpa: Allocator, data: []const u8, key: ?[32]u8) !void {
    const path = try std.fs.path.join(gpa, &.{ data, txn_durable_undo.file_name });
    defer gpa.free(path);
    const bytes = cwd().readFileAlloc(io, path, gpa, .unlimited) catch |err| return if (err == error.FileNotFound) {} else err;
    defer gpa.free(bytes);
    if (bytes.len == 0) return;
    var cipher = try txn_durable_undo.cipherForDataDir(gpa, data, key);
    defer if (cipher) |*c| c.deinit();
    var parsed = try txn_durable_undo.parse(gpa, if (cipher) |*c| c else null, bytes);
    defer parsed.deinit(gpa);
    const open = try txn_durable_undo.losersNewestFirst(gpa, &parsed);
    defer gpa.free(open);
    if (open.len > 0) return error.OpenTransactions;
}

/// The dangling relationships of a graph, each of whose node records and
/// lists of relationships can be read.
fn find(arena: Allocator, engine: *gs.ShardedGraphEngine) ![]dangling_edges.Edge {
    const Walk = struct {
        arena: Allocator,
        engine: *gs.ShardedGraphEngine,
        out: std.ArrayList(dangling_edges.Edge) = .empty,
        err: ?anyerror = null,

        fn live(w: *@This(), slot: u64, rec: gs.node.NodeRec) void {
            if (w.err == null) w.any(slot, rec) catch |err| {
                w.err = err;
            };
        }
        fn any(w: *@This(), slot: u64, rec: gs.node.NodeRec) anyerror!void {
            if (try dangling_edges.ofNode(w.arena, w.engine, slot, rec, &w.out) > 0) return error.NodeRecordMissing;
        }
    };
    var w: Walk = .{ .arena = arena, .engine = engine };
    for (engine.shards, 0..) |shard, i| {
        try shard.node_store.scanNodes(shard.manifest.next_node_id, &w, Walk.live);
        if (w.err) |err| return err;
        try dangling_edges.deletedNodes(engine, i, &w, Walk.any);
    }
    return w.out.items;
}

/// One line of JSON. Values are written as text, so that none loses a digit,
/// and as they are stored: an encrypted field stays encrypted.
fn writeEdge(w: *std.Io.Writer, gpa: Allocator, engine: *gs.ShardedGraphEngine, graph: []const u8, e: dangling_edges.Edge) !void {
    var js: std.json.Stringify = .{ .writer = w };
    try js.beginObject();
    try js.objectField("graph");
    try js.write(graph);
    try e.writeFields(&js);
    try js.objectField("properties");
    try js.beginArray();
    if (e.slots.prop_head != 0) {
        const shard = engine.shards[gs.shard_count.shardOfNode(e.slots.start)];
        var it = shard.prop_store.getAllProperties(e.slots.prop_head);
        defer it.deinit();
        while (try it.next()) |p| {
            if (std.mem.eql(u8, p.key, graph_store.INTERNAL_EDGE_ID_PROPERTY_KEY)) continue;
            try js.beginObject();
            try js.objectField("name");
            try js.write(p.key);
            try writeValue(&js, gpa, (try gs.property.decodeView(p.encoded_value)).value);
            try js.endObject();
        }
    }
    try js.endArray();
    try js.endObject();
    try w.writeByte('\n');
}

fn writeValue(js: *std.json.Stringify, gpa: Allocator, value: gs.PropertyValue) !void {
    try js.objectField("type");
    switch (value) {
        .string => |s| if (std.unicode.utf8ValidateSlice(s)) {
            try js.write("string");
            try js.objectField("value");
            try js.write(s);
        } else {
            try js.write("string, base64");
            try writeBase64(js, gpa, s);
        },
        .int => |i| {
            try js.write("integer");
            try js.objectField("value");
            try js.print("\"{d}\"", .{i});
        },
        .float => |f| {
            try js.write("float");
            try js.objectField("value");
            try js.print("\"{d}\"", .{f});
        },
        .bool => |b| {
            try js.write("boolean");
            try js.objectField("value");
            try js.write(b);
        },
        .null => {
            try js.write("null");
            try js.objectField("value");
            try js.write(null);
        },
        .decimal => |d| {
            try js.write("decimal");
            try js.objectField("value");
            try js.print("\"{d}e-{d}\"", .{ d.coeff, d.scale });
        },
        .ext => |x| {
            try js.write("stored form, base64");
            try js.objectField("tag");
            try js.write(x.type_tag);
            try writeBase64(js, gpa, x.data);
        },
    }
}

fn writeBase64(js: *std.json.Stringify, gpa: Allocator, bytes: []const u8) !void {
    const enc = std.base64.standard.Encoder;
    const buf = try gpa.alloc(u8, enc.calcSize(bytes.len));
    defer gpa.free(buf);
    try js.objectField("value");
    try js.write(enc.encode(buf, bytes));
}

fn remove(engine: *gs.ShardedGraphEngine, e: dangling_edges.Edge) !void {
    const shard = engine.shards[gs.shard_count.shardOfNode(e.slots.start)];
    const txn = try shard.beginTxn();
    errdefer shard.abortTxn(txn) catch {};
    // The engine removes a relationship only from a node that is there.
    if (e.start_deleted) try setDeleted(shard, e.slots.start, false);
    const count = shard.manifest.edge_count;
    try shard.removeEdgeTxn(e.slots.start, e.slots.end, e.slots.edge, txn);
    // The engine counts only what is in its index of relationships, which it
    // builds without those of deleted nodes.
    shard.manifest.edge_count = count -| 1;
    if (e.start_deleted) try setDeleted(shard, e.slots.start, true);
    try shard.commitTxn(txn);
}

/// Leaves the rest of the record, whose list head a removal moves.
fn setDeleted(shard: anytype, slot: u64, deleted: bool) !void {
    var rec = try shard.node_store.getRawSlot(slot) orelse return error.NodeRecordMissing;
    rec.flags = if (deleted) rec.flags | gs.node.NODE_FLAG_DELETED else rec.flags & ~gs.node.NODE_FLAG_DELETED;
    try shard.node_store.putNode(slot, rec);
}
