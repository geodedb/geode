// CANARY: REQ=REQ-AUDIT-BACKUP-REFUSES-DAMAGE; FEATURE="Backup Restore"; ASPECT=DamagedFilesNamed; STATUS=TESTED; TEST=tests/test_audit_backup_limits.zig; OWNER=storage; UPDATED=2026-12-23
//! Which graphs of what a backup copied cannot be read, and which of their
//! files is at fault: the pages (`backup_pages`, as they are written to the
//! archive), and the manifests, logs, label names and lists of free pages, which
//! are taken out of the copy for it one shard at a time (`graph_files_check`).
//! The shards' label names are also compared with each other.

const std = @import("std");
const gs = @import("graph_storage");
const geode = @import("geode");
const Capture = @import("backup_capture.zig").Capture;
const Check = @import("backup_pages.zig").Check;
const files_check = geode.graph_files_check;
const divergence = geode.label_dict_divergence;

const Allocator = std.mem.Allocator;
const io = std.Io.Threaded.global_single_threaded.io();

pub const File = struct {
    /// Relative to the data directory.
    path: []const u8,
    what: []const u8,
};

pub const Graph = struct {
    name: []const u8,
    /// Pages that cannot be read.
    pages: u64 = 0,
    files: std.ArrayList(File) = .empty,

    /// `graph 'g' is damaged: <file>: <what>; <file>: ...`
    pub fn format(self: Graph, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const named = 5;
        try w.print("graph '{s}' is damaged: ", .{self.name});
        for (self.files.items[0..@min(named, self.files.items.len)], 0..) |f, i| {
            try w.print("{s}{s}: {s}", .{ if (i == 0) "" else "; ", f.path, f.what });
        }
        if (self.files.items.len > named) try w.print("; and {d} more files", .{self.files.items.len - named});
    }
};

pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    graphs: std.ArrayList(Graph) = .empty,

    pub fn init(allocator: Allocator) Report {
        return .{ .arena = .init(allocator) };
    }

    pub fn deinit(self: *Report) void {
        self.arena.deinit();
        self.* = undefined;
    }

    fn add(self: *Report, name: []const u8, path: []const u8, what: []const u8, pages: u64) !void {
        const a = self.arena.allocator();
        const graph = for (self.graphs.items) |*g| {
            if (std.mem.eql(u8, g.name, name)) break g;
        } else graph: {
            const owned = try a.dupe(u8, name);
            const g = try self.graphs.addOne(a);
            g.* = .{ .name = owned };
            break :graph g;
        };
        graph.pages += pages;
        try graph.files.append(a, .{ .path = try a.dupe(u8, path), .what = try a.dupe(u8, what) });
    }

    /// What `check` found of the graph `name`, whose directory is `uuid`'s.
    pub fn addPages(self: *Report, name: []const u8, uuid: [16]u8, check: *const Check) !void {
        const dir = std.fmt.bytesToHex(uuid, .lower);
        for (check.damaged.keys(), check.damaged.values()) |path, pages| {
            if (!std.mem.startsWith(u8, path, &dir)) continue;
            var buf: [64]u8 = undefined;
            const what = std.fmt.bufPrint(&buf, "{d} {s} cannot be read", .{ pages, if (pages == 1) "page" else "pages" }) catch unreachable;
            try self.add(name, path, what, pages);
        }
    }

    /// The files of the graph `name` in `capture` that are not made of pages.
    /// `work` is an empty directory for them.
    pub fn addClosed(self: *Report, allocator: Allocator, capture: *Capture, adapter: *geode.graph_storage_adapter.StorageAdapter, name: []const u8, uuid: [16]u8, work: []const u8) !void {
        const key = adapter.config.encryption_key;
        const before = self.graphs.items.len;
        const hex = std.fmt.bytesToHex(uuid, .lower);
        const root = try std.fs.path.join(allocator, &.{ work, &hex });
        defer allocator.free(root);
        try std.Io.Dir.cwd().createDirPath(io, root);
        // error-policy: A — our own copy; the work directory around it is removed too.
        defer std.Io.Dir.cwd().deleteTree(io, root) catch {};

        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const list = try std.fmt.bufPrint(&path_buf, "{s}/shard_manifest.json", .{&hex});
        if (!try take(allocator, capture, work, list, .all)) return self.add(name, list, "missing", 0);
        const manifest = gs.shard_manifest.readFromDir(allocator, root) catch |err| {
            if (err == error.OutOfMemory) return err;
            var buf: [128]u8 = undefined;
            return self.add(name, list, try std.fmt.bufPrint(&buf, "it cannot be read ({t})", .{err}), 0);
        };
        const open = capture.open.contains(name);
        // The first shard's label names are what every record means.
        var labels: ?gs.label_dict.LabelDictionary = null;
        defer if (labels) |*l| l.deinit();
        for (manifest.per_shard_uuids) |shard_uuid| {
            const shard = try std.fmt.allocPrint(allocator, "{s}/graphs/{s}", .{ &hex, &std.fmt.bytesToHex(shard_uuid, .lower) });
            defer allocator.free(shard);
            const shard_dir = try std.fs.path.join(allocator, &.{ work, shard });
            defer allocator.free(shard_dir);
            // error-policy: A — our own copy; the work directory around it is removed too.
            defer std.Io.Dir.cwd().deleteTree(io, shard_dir) catch {};
            for (files_check.read_files) |f| _ = try take(allocator, capture, work, try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ shard, f }), .all);
            for (files_check.present_files) |f| _ = try take(allocator, capture, work, try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ shard, f }), .none);
            const Ctx = struct {
                report: *Report,
                graph: []const u8,
                shard: []const u8,

                fn found(ctx: @This(), file: []const u8, what: []const u8) anyerror!void {
                    var buf: [std.fs.max_path_bytes]u8 = undefined;
                    const path = if (file.len == 0) ctx.shard else try std.fmt.bufPrint(&buf, "{s}/{s}", .{ ctx.shard, file });
                    try ctx.report.add(ctx.graph, path, what, 0);
                }
            };
            var pages: files_check.Pages = undefined;
            for (files_check.store_order, &pages) |id, *n| {
                const size = capture.sizeOf(try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ shard, gs.file_manager.FILE_NAMES[@intFromEnum(id)] })) orelse 0;
                n.* = size / adapter.config.page_size;
            }
            const ctx: Ctx = .{ .report = self, .graph = name, .shard = shard };
            try files_check.checkShard(allocator, root, shard_uuid, key, pages, open, ctx, Ctx.found);

            // One that cannot be read has been found just now.
            var own = divergence.loadShardDict(allocator, root, shard_uuid, key) catch |err| if (err == error.OutOfMemory) return err else continue;
            if (labels) |*first| {
                defer own.deinit();
                var it = own.id_to_name.iterator();
                const differs = while (it.next()) |e| {
                    const meant = first.getName(e.key_ptr.*) orelse break true;
                    if (!std.mem.eql(u8, meant, e.value_ptr.*)) break true;
                } else false;
                // Opening the graph repairs that if no record is concerned.
                if (differs and (open or divergence.adoptRequested(name) or adapter.openError(name) != null))
                    try ctx.found("labels.dict", "it gives a label id another name than the graph's first shard (LabelDictionaryDiverged)");
            } else labels = own;
        }
        // Whatever else it was.
        if (self.graphs.items.len == before) if (adapter.knownOpenError(name)) |err| {
            var buf: [128]u8 = undefined;
            try self.add(name, &hex, try std.fmt.bufPrint(&buf, "the server cannot open the graph ({t})", .{err}), 0);
        };
    }
};

/// Makes the file `name` of `capture` in `work`; false when there is none.
fn take(allocator: Allocator, capture: *Capture, work: []const u8, name: []const u8, bytes: enum { all, none }) !bool {
    if (!capture.has(name)) return false;
    const path = try std.fs.path.join(allocator, &.{ work, name });
    defer allocator.free(path);
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) });
    defer file.close(io);
    if (bytes == .all) try capture.extract(name, file);
    return true;
}
