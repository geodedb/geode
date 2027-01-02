//! SONNY-6452: find and repair the records that graph_storage <= 0.4.11 lost
//! from page-encrypted stores (SONNY-6441, fixed in graph_storage 0.4.12).
//!
//! The old pager wrote the 16-byte AES-GCM tag over the LAST 16 bytes of
//! every encrypted page body (the "legacy envelope"); whatever a layout kept
//! there never reached the disk. 0.4.12 writes the tag into the page header
//! and sets `PageFlags.encrypted` on the page; it still reads a legacy page
//! (flag clear) and zeroes its last 16 body bytes. A legacy page therefore
//! stays recognisable on disk, without the key, until its next write: the
//! flag is clear and its header checksum does not match its body (a
//! plaintext page always carries the CRC32C of its body).
//!
//! What the tail held, per store file:
//!   - nodes: the record in each slot whose bytes reach the tail (slot 169
//!     of 170 at 8 KiB pages): `label_count`, `flags`, `_pad`, `txn_stamp`.
//!     After 0.4.12 it reads live (flags 0) with label_count 0, or as an
//!     empty slot when the rest of its record (heads) is zero too.
//!   - in_dir (`adj_in_dir.store`): the last two incoming-chain heads of a
//!     page (dst 1018/1019 of 1020 at 8 KiB) read as "no head".
//!   - adj_out / adj_in / in_idx chain blocks (v1/v2/v3 entry formats): the
//!     last entry of a full block, for the (page size, format) pairs
//!     graph_storage's `edge.legacyTailLoss` names (at 8 KiB: v1, losing
//!     rel_type and prop_head). Slab blocks, props and var reserve the tail.
//!
//! `scan` reads the store files directly (never opens the store, so it
//! writes nothing and cannot move a page to the new envelope before it has
//! been reported). `repair` opens the store through a `StorageAdapter` and
//! uses only graph_storage's public engine API: `repairAdjTailEntries`
//! (graph_storage 0.4.13: restores a damaged adjacency entry from the same
//! edge's entry in the other direction's chain), `getNode`/`putNodeTxn`, the
//! label block (`label_store.getLabels`), and `migrateColocateInEdges`, the
//! library's rebuild of a shard's incoming-edge directory from its outgoing
//! edges, in the order graph_storage's operations guide gives.

const std = @import("std");
const gs = @import("graph_storage");
const graph_storage_adapter = @import("graph_storage_adapter.zig");
const graph_store = @import("../graph_store.zig");

const Allocator = std.mem.Allocator;
const slog = @import("logging").scoped("storage");
const PAGE_HEADER_SIZE: usize = gs.page.PAGE_HEADER_SIZE;
const TAG_SIZE: usize = gs.encryption.TAG_SIZE;
const NodeRec = gs.node.NodeRec;

/// The creation stamp geode writes into every node record
/// (`StorageAdapter.createNode`); graph_storage reads it only to tell a
/// written slot from an empty one.
pub const geode_node_txn_stamp: u64 = 1;

fn fsIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// The store files whose pages go through the (encrypting) pager.
pub const paged_files = [_]gs.FileId{ .nodes, .adj_out, .adj_in, .props, .var_store, .in_idx, .in_dir };
const paged_names = [_][]const u8{ "nodes", "adj_out", "adj_in", "props", "var", "in_idx", "in_dir" };

fn pagedIndex(fid: gs.FileId) usize {
    for (paged_files, 0..) |f, i| if (f == fid) return i;
    unreachable;
}

pub const Envelope = enum { unwritten, plaintext, header_tag, legacy };

/// How a page read straight from disk was written. Needs no key.
pub fn classify(page: []const u8) Envelope {
    const header = page[0..PAGE_HEADER_SIZE];
    const body = page[PAGE_HEADER_SIZE..];
    if (std.mem.allEqual(u8, header, 0) and std.mem.allEqual(u8, body, 0)) return .unwritten;
    if (page[gs.page.FLAGS_OFFSET] & gs.page.FLAG_HEADER_TAG != 0) return .header_tag;
    const stored = std.mem.readInt(u32, page[16..20], .little);
    if (stored == gs.page.computeChecksum(body)) return .plaintext;
    return .legacy;
}

pub const AdjEntry = struct {
    file: gs.FileId,
    page: u64,
    slot: u32,
    edge_id: u64,
    neighbor: u64,
};

pub const ShardReport = struct {
    uuid: [16]u8,
    /// The shard's index, which is the class (`id % 16`) of the ids it gives out.
    class: u64,
    page_size: u32,
    /// What the manifest says; null when it could not be read.
    node_count: ?u64,
    /// Pages per store file still in the legacy envelope.
    old_pages: [paged_files.len]u64 = [_]u64{0} ** paged_files.len,
    /// Pages per store file in the header-tag envelope.
    new_pages: [paged_files.len]u64 = [_]u64{0} ** paged_files.len,
    /// Node records that lost label_count/flags/txn_stamp, and with the flags
    /// whether the node had been deleted. A record keeps its zero stamp, which
    /// geode never writes, until that is decided.
    nodes_liveness_unknown: std.ArrayList(u64) = .empty,
    /// Allocated node ids whose whole record was the lost tail: they read
    /// as empty slots, and whether they existed is not derivable.
    nodes_lost: std.ArrayList(u64) = .empty,
    /// Live records under an id of another shard's class: written while the
    /// shard's counter was there (`healSecurityEngineCounters` before 0.8.28).
    /// An id is looked up in the shard it names, so no query finds them.
    foreign_nodes: std.ArrayList(u64) = .empty,
    /// Destination ids whose incoming-chain head was in the lost tail.
    in_dir_lost_heads: std.ArrayList(u64) = .empty,
    /// Chain-block entries whose bytes reached the lost tail.
    adjacency: std.ArrayList(AdjEntry) = .empty,

    fn deinit(self: *ShardReport, allocator: Allocator) void {
        self.nodes_liveness_unknown.deinit(allocator);
        self.nodes_lost.deinit(allocator);
        self.foreign_nodes.deinit(allocator);
        self.in_dir_lost_heads.deinit(allocator);
        self.adjacency.deinit(allocator);
    }

    pub fn damaged(self: *const ShardReport) bool {
        return self.nodes_liveness_unknown.items.len != 0 or self.nodes_lost.items.len != 0 or
            self.foreign_nodes.items.len != 0 or self.in_dir_lost_heads.items.len != 0 or self.adjacency.items.len != 0;
    }

    fn adjacencyIn(self: *const ShardReport, fid: gs.FileId) usize {
        var n: usize = 0;
        for (self.adjacency.items) |e| {
            if (e.file == fid) n += 1;
        }
        return n;
    }
};

pub const GraphReport = struct {
    uuid: [16]u8,
    /// The registry's name for the graph; null when the registry has none.
    name: ?[]u8,
    shards: std.ArrayList(ShardReport) = .empty,
};

pub const Report = struct {
    allocator: Allocator,
    key_supplied: bool,
    /// Legacy pages hold records but no key was given to read them.
    needs_key: bool = false,
    graphs: std.ArrayList(GraphReport) = .empty,

    pub fn deinit(self: *Report) void {
        for (self.graphs.items) |*g| {
            for (g.shards.items) |*s| s.deinit(self.allocator);
            g.shards.deinit(self.allocator);
            if (g.name) |n| self.allocator.free(n);
        }
        self.graphs.deinit(self.allocator);
    }

    pub fn ok(self: *const Report) bool {
        if (self.needs_key) return false;
        for (self.graphs.items) |g| {
            for (g.shards.items) |*s| if (s.damaged()) return false;
        }
        return true;
    }

    // CANARY: REQ=REQ-AUDIT-TDE-LIVENESS; FEATURE="Storage CLI"; ASPECT=RepairRefusedWhereNodesMayComeBack; STATUS=TESTED; TEST=tests/test_audit_tde_liveness.zig; OWNER=storage; UPDATED=2026-12-24
    /// Whether a repair would have to tell deleted nodes from live ones, or
    /// would leave the security graph without records that were in it.
    pub fn needsDecisions(self: *const Report) bool {
        for (self.graphs.items) |g| {
            const security = if (g.name) |n| std.mem.eql(u8, n, "__geode_security") else true;
            for (g.shards.items) |s| if (s.nodes_liveness_unknown.items.len != 0 or s.foreign_nodes.items.len != 0 or (security and s.nodes_lost.items.len != 0)) return true;
        }
        return false;
    }

    fn sumPages(self: *const Report, comptime field: []const u8) u64 {
        var n: u64 = 0;
        for (self.graphs.items) |g| {
            for (g.shards.items) |s| {
                for (@field(s, field)) |p| n += p;
            }
        }
        return n;
    }

    /// One JSON object (no trailing newline).
    pub fn writeJson(self: *const Report, w: *std.Io.Writer, data_dir: []const u8) !void {
        try w.writeAll("{\"check\":\"tde-page-tail\",\"data_dir\":");
        try std.json.Stringify.encodeJsonString(data_dir, .{}, w);
        try w.print(",\"tde_page_tail_ok\":{s},\"key_supplied\":{s},\"needs_key\":{s},\"old_format_pages\":{d},\"header_tag_pages\":{d},\"graphs\":[", .{ jsonBool(self.ok()), jsonBool(self.key_supplied), jsonBool(self.needs_key), self.sumPages("old_pages"), self.sumPages("new_pages") });
        for (self.graphs.items, 0..) |g, gi| {
            if (gi != 0) try w.writeByte(',');
            try w.writeAll("{\"graph\":");
            if (g.name) |n| try std.json.Stringify.encodeJsonString(n, .{}, w) else try w.writeAll("null");
            try w.print(",\"uuid\":\"{s}\",\"shards\":[", .{&std.fmt.bytesToHex(g.uuid, .lower)});
            for (g.shards.items, 0..) |s, si| {
                if (si != 0) try w.writeByte(',');
                try w.print("{{\"shard\":\"{s}\",\"page_size\":{d},\"old_format_pages\":{{", .{ &std.fmt.bytesToHex(s.uuid, .lower), s.page_size });
                for (paged_names, 0..) |name, i| {
                    if (i != 0) try w.writeByte(',');
                    try w.print("\"{s}\":{d}", .{ name, s.old_pages[i] });
                }
                try w.writeAll("},\"nodes_liveness_unknown\":");
                try writeIds(w, s.nodes_liveness_unknown.items);
                try w.writeAll(",\"nodes_lost\":");
                try writeIds(w, s.nodes_lost.items);
                try w.writeAll(",\"foreign_nodes\":");
                try writeIds(w, s.foreign_nodes.items);
                try w.writeAll(",\"in_dir_lost_heads\":");
                try writeIds(w, s.in_dir_lost_heads.items);
                try w.writeAll(",\"adjacency_entries\":[");
                for (s.adjacency.items, 0..) |e, ei| {
                    if (ei != 0) try w.writeByte(',');
                    try w.print("{{\"file\":\"{s}\",\"page\":{d},\"slot\":{d},\"edge_id\":{d},\"neighbor\":{d}}}", .{ paged_names[pagedIndex(e.file)], e.page, e.slot, e.edge_id, e.neighbor });
                }
                try w.writeAll("]}");
            }
            try w.writeAll("]}");
        }
        try w.writeAll("]}");
    }
};

fn jsonBool(b: bool) []const u8 {
    return if (b) "true" else "false";
}

fn writeIds(w: *std.Io.Writer, ids: []const u64) !void {
    try w.writeByte('[');
    for (ids, 0..) |id, i| {
        if (i != 0) try w.writeByte(',');
        try w.print("{d}", .{id});
    }
    try w.writeByte(']');
}

fn writeNames(w: *std.Io.Writer, names: []const []const u8) !void {
    try w.writeByte('[');
    for (names, 0..) |name, i| {
        if (i != 0) try w.writeByte(',');
        try std.json.Stringify.encodeJsonString(name, .{}, w);
    }
    try w.writeByte(']');
}

fn parseUuidDir(name: []const u8) ?[16]u8 {
    if (name.len != 32) return null;
    var out: [16]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, name) catch return null;
    return out;
}

/// Sorted uuid-named subdirectories of `path` (a missing dir has none).
fn uuidDirs(allocator: Allocator, path: []const u8) ![][16]u8 {
    var list: std.ArrayList([16]u8) = .empty;
    errdefer list.deinit(allocator);
    var dir = std.Io.Dir.cwd().openDir(fsIo(), path, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound, error.NotDir => return list.toOwnedSlice(allocator),
        else => return e,
    };
    defer dir.close(fsIo());
    var it = dir.iterate();
    while (try it.next(fsIo())) |entry| {
        if (entry.kind != .directory) continue;
        if (parseUuidDir(entry.name)) |u| try list.append(allocator, u);
    }
    std.mem.sort([16]u8, list.items, {}, struct {
        fn lt(_: void, a: [16]u8, b: [16]u8) bool {
            return std.mem.order(u8, &a, &b) == .lt;
        }
    }.lt);
    return list.toOwnedSlice(allocator);
}

fn pathExists(path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(fsIo(), path, .{}) catch return false;
    return true;
}

const ShardMeta = struct { page_size: u32, next_node_id: u64, class: u64 = 0, node_count: ?u64 = null };
/// `next_node_id` when no manifest could be read: lost slots are not
/// reported (an empty slot cannot be told from a never-allocated one).
const unknown_next = std.math.maxInt(u64);

fn readShardMeta(allocator: Allocator, shard_dir: []const u8, key: ?[32]u8) ShardMeta {
    const fallback: ShardMeta = .{ .page_size = 8192, .next_node_id = unknown_next };
    var picked: [2]?gs.manifest.Manifest = .{ null, null };
    for ([_][]const u8{ "manifest.a", "manifest.b" }, 0..) |name, i| {
        const path = std.fmt.allocPrint(allocator, "{s}/{s}", .{ shard_dir, name }) catch return fallback;
        defer allocator.free(path);
        picked[i] = gs.manifest.Manifest.readFromFileWithKey(allocator, path, key) catch
            (gs.manifest.Manifest.readFromFileWithKey(allocator, path, null) catch null);
    }
    const m = gs.manifest.Manifest.selectManifest(picked[0], picked[1]) catch return fallback;
    return .{ .page_size = m.page_size, .next_node_id = m.next_node_id, .node_count = m.node_count };
}

/// Read the store files under `data_dir` (`<graph uuid>/graphs/<shard uuid>/`)
/// and report every legacy-envelope page and the records it damaged.
/// Writes nothing. `key` is needed only to read the records of legacy pages.
pub fn scan(allocator: Allocator, data_dir: []const u8, key: ?[32]u8) !Report {
    var report: Report = .{ .allocator = allocator, .key_supplied = key != null };
    errdefer report.deinit();

    var registry = gs.registry.GraphRegistry.init(allocator);
    defer registry.deinit();
    {
        const reg_path = try std.fmt.allocPrint(allocator, "{s}/graph_registry.dat", .{data_dir});
        defer allocator.free(reg_path);
        // SONNY-6616: the registry is sealed under the at-rest key. It only
        // names the graphs in the report; without the key the scan goes on
        // with uuids and reports that it needs the key. SONNY-6635: read
        // under the data directory's identity, as the adapter reads it.
        if (pathExists(reg_path)) {
            graph_storage_adapter.readRegistryOffline(allocator, &registry, data_dir, key) catch |err| switch (err) {
                error.SideFileEncrypted => report.needs_key = true,
                else => return err,
            };
        }
    }

    const graph_uuids = try uuidDirs(allocator, data_dir);
    defer allocator.free(graph_uuids);
    for (graph_uuids) |guuid| {
        const ghex = std.fmt.bytesToHex(guuid, .lower);
        const shards_root = try std.fmt.allocPrint(allocator, "{s}/{s}/graphs", .{ data_dir, &ghex });
        defer allocator.free(shards_root);
        const shard_uuids = try uuidDirs(allocator, shards_root);
        defer allocator.free(shard_uuids);

        // Shard directories that hold a store; the graph's highest node id
        // bounds the directory heads worth reporting.
        var metas: std.ArrayList(ShardMeta) = .empty;
        defer metas.deinit(allocator);
        var dirs: std.ArrayList([]u8) = .empty;
        defer {
            for (dirs.items) |d| allocator.free(d);
            dirs.deinit(allocator);
        }
        var uuids: std.ArrayList([16]u8) = .empty;
        defer uuids.deinit(allocator);
        var graph_next: u64 = 0;
        for (shard_uuids) |suuid| {
            const shard_dir = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ shards_root, &std.fmt.bytesToHex(suuid, .lower) });
            errdefer allocator.free(shard_dir);
            const nodes_path = try std.fmt.allocPrint(allocator, "{s}/nodes.store", .{shard_dir});
            defer allocator.free(nodes_path);
            if (!pathExists(nodes_path)) {
                allocator.free(shard_dir);
                continue;
            }
            var meta = readShardMeta(allocator, shard_dir, key);
            meta.class = for (0..gs.sharded_store.SHARD_COUNT) |i| {
                if (std.mem.eql(u8, &gs.shard_uuid.deriveShardUuid(guuid, i), &suuid)) break i;
            } else meta.next_node_id % gs.sharded_store.SHARD_COUNT;
            if (meta.next_node_id != unknown_next) graph_next = @max(graph_next, meta.next_node_id);
            try dirs.append(allocator, shard_dir);
            try metas.append(allocator, meta);
            try uuids.append(allocator, suuid);
        }
        if (dirs.items.len == 0) continue;
        if (graph_next == 0) graph_next = unknown_next;

        var g: GraphReport = .{ .uuid = guuid, .name = null };
        errdefer {
            for (g.shards.items) |*s| s.deinit(allocator);
            g.shards.deinit(allocator);
            if (g.name) |n| allocator.free(n);
        }
        if (registry.findByUuid(guuid)) |entry| g.name = try allocator.dupe(u8, entry.name);
        for (dirs.items, metas.items, uuids.items) |shard_dir, meta, suuid| {
            var s: ShardReport = .{ .uuid = suuid, .class = meta.class, .page_size = meta.page_size, .node_count = meta.node_count };
            errdefer s.deinit(allocator);
            try scanShard(allocator, &report, &s, shard_dir, meta, graph_next, key);
            try g.shards.append(allocator, s);
        }
        try report.graphs.append(allocator, g);
    }
    return report;
}

fn scanShard(allocator: Allocator, report: *Report, s: *ShardReport, shard_dir: []const u8, meta: ShardMeta, graph_next: u64, key: ?[32]u8) !void {
    const ps: usize = meta.page_size;
    if (ps <= PAGE_HEADER_SIZE + TAG_SIZE) return error.InvalidPageSize;
    const raw = try allocator.alloc(u8, ps);
    defer allocator.free(raw);
    const frame = try allocator.alloc(u8, ps);
    defer allocator.free(frame);
    const tail_start = ps - TAG_SIZE;
    // A sharded store allocates node ids at a fixed stride in one residue
    // class per shard (graph_storage `allocNode`).
    const stride: u64 = gs.sharded_store.SHARD_COUNT;

    for (paged_files, 0..) |fid, fi| {
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ shard_dir, gs.file_manager.FILE_NAMES[@intFromEnum(fid)] });
        defer allocator.free(path);
        const file = std.Io.Dir.cwd().openFile(fsIo(), path, .{}) catch |e| switch (e) {
            error.FileNotFound => continue,
            else => return e,
        };
        defer file.close(fsIo());
        var pager = gs.pager.Pager.init(file, meta.page_size);
        if (key) |k| pager.encryption = gs.encryption.PageEncryption.init(k);
        pager.file_id = fid;
        const pages = (try file.length(fsIo())) / ps;
        var pid: u64 = 0;
        while (pid < pages) : (pid += 1) {
            if (try file.readPositionalAll(fsIo(), raw, pid * ps) != ps) break;
            switch (classify(raw)) {
                .unwritten, .plaintext => continue,
                .header_tag => {
                    s.new_pages[fi] += 1;
                    if (fid != .nodes or key == null) continue;
                },
                .legacy => s.old_pages[fi] += 1,
            }
            // props and var reserve the tail; nothing there to lose.
            if (fid == .props or fid == .var_store) continue;
            if (key == null) {
                report.needs_key = true;
                continue;
            }
            // The library's own read of the page (legacy envelope: the
            // tail comes back zero), i.e. exactly what the engine sees.
            try pager.readPage(pid, frame);
            switch (fid) {
                .nodes => {
                    const npp: u64 = gs.node.nodesPerPage(meta.page_size);
                    var slot: u64 = 0;
                    while (slot < npp) : (slot += 1) {
                        const off = PAGE_HEADER_SIZE + slot * @sizeOf(NodeRec);
                        const id = pid * npp + slot;
                        const own = id % stride == meta.class;
                        const rec = std.mem.bytesToValue(NodeRec, frame[off..][0..@sizeOf(NodeRec)]);
                        if (gs.node.isEmpty(&rec)) {
                            const lost = classify(raw) == .legacy and off + @sizeOf(NodeRec) > tail_start;
                            if (lost and own and meta.next_node_id != unknown_next and id < meta.next_node_id) try s.nodes_lost.append(allocator, id);
                        } else if (gs.node.isDeleted(&rec)) {
                            continue;
                        } else if (!own) {
                            try s.foreign_nodes.append(allocator, id);
                        } else if (graph_storage_adapter.livenessUnknown(id, npp, rec)) {
                            try s.nodes_liveness_unknown.append(allocator, id);
                        }
                    }
                },
                .in_dir => {
                    const hpp: u64 = gs.in_head_dir.headsPerPage(meta.page_size);
                    var slot: u64 = 0;
                    while (slot < hpp) : (slot += 1) {
                        if (PAGE_HEADER_SIZE + (slot + 1) * 8 <= tail_start) continue;
                        const dst = pid * hpp + slot;
                        if (dst < graph_next) try s.in_dir_lost_heads.append(allocator, dst);
                    }
                },
                .adj_out, .adj_in, .in_idx => try scanChainBlock(allocator, s, fid, pid, frame, meta.page_size),
                else => {},
            }
        }
    }
}

/// A chain block: report its entry in the slot graph_storage's loss table
/// (`edge.legacyTailLoss`, a pure function of page size and entry format)
/// names, when the block is full. Slab blocks reserve the tail.
fn scanChainBlock(allocator: Allocator, s: *ShardReport, fid: gs.FileId, pid: u64, frame: []const u8, page_size: u32) !void {
    const hdr_size = @sizeOf(gs.edge.EdgeBlockHeader);
    const bh = std.mem.bytesToValue(gs.edge.EdgeBlockHeader, frame[PAGE_HEADER_SIZE..][0..hdr_size]);
    const loss = gs.edge.legacyTailLoss(page_size, bh.entry_format) orelse return;
    if (bh.count != loss.slot + 1) return;
    const esz: usize = gs.edge.entrySize(bh.entry_format);
    const off = PAGE_HEADER_SIZE + hdr_size + @as(usize, loss.slot) * esz;
    const e = gs.edge.decodeEntry(frame[off..][0..esz], bh.entry_format);
    try s.adjacency.append(allocator, .{ .file = fid, .page = pid, .slot = loss.slot, .edge_id = e.edge_id, .neighbor = e.neighbor });
}

/// What the operator says about nodes whose liveness is unknown.
pub const Choice = struct {
    graph: []const u8,
    /// Null for every such node of the graph.
    node: ?u64,
    keep: bool,
    used: bool = false,
};

/// What became of a node whose DELETED flag was lost, and why.
pub const Decision = struct {
    graph: []const u8,
    node: u64,
    /// What `id(n)` answers; null for a record that never got one.
    public_id: ?u64,
    result: enum { kept, deleted, undecided },
    evidence: enum { operator, relationship, node_count, none },
    /// Undecided, but the count of its shard speaks for a deleted node.
    likely_deleted: bool = false,
    labels: []const []const u8,
    /// Names only.
    properties: []const []const u8,
};

pub const RepairSummary = struct {
    /// Records that lost their flags and are live: given back their
    /// label_count (from the label block) and txn_stamp.
    nodes_repaired: u64 = 0,
    /// Such records that had been deleted, and are again.
    nodes_deleted: u64 = 0,
    /// Such records of which neither is known. They read as live nodes, and
    /// keep the mark that `StorageAdapter.nodesOfUnknownLiveness` finds.
    nodes_undecided: u64 = 0,
    /// The undecided ones in `__geode_security`.
    security_undecided: u64 = 0,
    /// Records under another shard's id: given an id of their own shard ...
    foreign_moved: u64 = 0,
    /// ... or taken out: a create that failed half way, never seen by a query.
    foreign_removed: u64 = 0,
    /// ... or left, because they have relationships.
    foreign_left: u64 = 0,
    /// Pages holding a lost record moved to the current envelope (the lost
    /// record stays absent).
    lost_pages_rewritten: u64 = 0,
    /// Graphs whose records of `__geode_security` changed in number.
    security_changed: bool = false,
    /// Shards whose incoming-edge directory was rebuilt from outgoing edges.
    in_dir_rebuilt_shards: u64 = 0,
    /// Shards whose directory was NOT rebuilt because an outgoing adjacency
    /// entry is still damaged (a rebuild would copy the damage over the
    /// incoming side's intact copy).
    in_dir_blocked_shards: u64 = 0,
    /// Lost fields of chain entries rewritten from the same edge's entry in
    /// the other direction's chain (`GraphEngine.repairAdjTailEntries`).
    adjacency_entries_repaired: u64 = 0,
    /// Damaged chain entries left as they are; each is listed, with the
    /// library's reason, in `adjacency_unrepaired`.
    adjacency_entries_unrepaired: u64 = 0,
    /// Co-located incoming entries (`in_idx`) whose `prop_head` was set from
    /// the edge index before the adjacency repair, because geode had left it
    /// stale (see `realignInMirrorPropHeads`).
    adjacency_mirrors_realigned: u64 = 0,
    /// By how much the live-node counts of the shards were wrong. A count
    /// that is too high keeps the graph from loading (hydration refuses a
    /// shard with fewer live records than its count, REQ-GQL-028).
    node_count_corrected: u64 = 0,
    /// Graph directories on disk the registry does not name (not opened).
    graphs_skipped: u64 = 0,
    /// The entries counted in `adjacency_entries_unrepaired`.
    adjacency_unrepaired: std.ArrayList(gs.engine.AdjTailIssue) = .empty,
    decisions: std.ArrayList(Decision) = .empty,
    /// Owns what `decisions` points to.
    names: ?std.heap.ArenaAllocator = null,

    pub fn deinit(self: *RepairSummary, allocator: Allocator) void {
        self.adjacency_unrepaired.deinit(allocator);
        self.decisions.deinit(allocator);
        if (self.names) |*n| n.deinit();
    }

    pub fn writeJson(self: RepairSummary, w: *std.Io.Writer) !void {
        try w.writeByte('{');
        inline for (.{ "nodes_repaired", "nodes_deleted", "nodes_undecided", "foreign_moved", "foreign_removed", "foreign_left", "lost_pages_rewritten", "node_count_corrected", "in_dir_rebuilt_shards", "in_dir_blocked_shards", "adjacency_entries_repaired", "adjacency_entries_unrepaired", "adjacency_mirrors_realigned", "graphs_skipped" }) |field| {
            try w.print("\"{s}\":{d},", .{ field, @field(self, field) });
        }
        try w.writeAll("\"decisions\":[");
        for (self.decisions.items, 0..) |d, i| {
            if (i != 0) try w.writeByte(',');
            try w.writeAll("{\"graph\":");
            try std.json.Stringify.encodeJsonString(d.graph, .{}, w);
            try w.print(",\"node\":{d},\"id\":{?d},\"result\":\"{t}\",\"evidence\":\"{t}\",\"likely_deleted\":{},\"labels\":", .{ d.node, d.public_id, d.result, d.evidence, d.likely_deleted });
            try writeNames(w, d.labels);
            try w.writeAll(",\"properties\":");
            try writeNames(w, d.properties);
            try w.writeByte('}');
        }
        try w.writeAll("],\"adjacency_unrepaired\":[");
        for (self.adjacency_unrepaired.items, 0..) |is, i| {
            if (i != 0) try w.writeByte(',');
            try w.print("{{\"file\":\"{s}\",\"page\":{d},\"slot\":{d},\"owner\":{d},\"edge_id\":{d},\"neighbor\":{d},\"reason\":\"{s}\"}}", .{
                paged_names[pagedIndex(is.file)], is.page, is.slot, is.owner, is.edge_id, is.neighbor, @tagName(is.reason),
            });
        }
        try w.writeAll("]}");
    }
};

/// Repair what `report` (a `scan` taken BEFORE the store was opened) found,
/// through `adapter` (the same data directory, opened with the key). The
/// caller holds the data-directory lock and checkpoints afterwards.
///
/// Every graph is looked at, also where the scan found nothing: a repair by an
/// earlier release left the counts and the ids of a shard as they were.
pub fn repair(allocator: Allocator, adapter: *graph_storage_adapter.StorageAdapter, report: *const Report, choices: []Choice) !RepairSummary {
    var summary: RepairSummary = .{ .names = .init(allocator) };
    errdefer summary.deinit(allocator);
    for (report.graphs.items) |*g| {
        const name = g.name orelse {
            for (g.shards.items) |*s| if (s.damaged()) {
                summary.graphs_skipped += 1;
                break;
            };
            continue;
        };
        try repairGraph(allocator, adapter, name, g, choices, &summary);
    }
    return summary;
}

fn repairGraph(allocator: Allocator, adapter: *graph_storage_adapter.StorageAdapter, name: []const u8, g: *const GraphReport, choices: []Choice, summary: *RepairSummary) !void {
    const mg = try adapter.getOrCreateGraph(name);
    if (!std.mem.eql(u8, &mg.uuid, &g.uuid)) return error.GraphUuidMismatch;
    const shards = &mg.engine.shards;
    var counts: [gs.sharded_store.SHARD_COUNT]u64 = undefined;
    var live: [gs.sharded_store.SHARD_COUNT]u64 = undefined;
    for (shards, &counts, &live) |shard, *count, *n| {
        count.* = shard.manifest.node_count;
        n.* = try liveRecords(shard);
    }
    for (g.shards.items) |*s| {
        if (!std.mem.eql(u8, &shards[s.class].graph_dir.graph_uuid, &s.uuid)) return error.ShardNotFound;
        try repairShard(allocator, shards[s.class], s, summary);
    }

    // The nodes, once every relationship can be seen from both ends.
    var changed: u64 = 0;
    for (g.shards.items) |*s| {
        if (s.foreign_nodes.items.len != 0) changed += try repairForeignNodes(allocator, adapter, name, mg, s, summary);
        var unknown: std.ArrayList(u64) = .empty;
        defer unknown.deinit(allocator);
        try graph_storage_adapter.unknownLivenessInShard(allocator, shards[s.class], s.class, &unknown);
        const security = std.mem.eql(u8, name, "__geode_security");
        const count = counts[s.class];
        const known = live[s.class] - unknown.items.len;
        // What the shard counted as live tells only when it leaves no choice.
        // A count can be too low (a release counted a second delete of a node),
        // never too high: hydration refuses that. So it proves a node live; that
        // a node had been deleted it only makes likely.
        // The count of `__geode_security` is raised at each start to what
        // reads as live: there it proves nothing but that all are deleted,
        // and that only as it was before this start.
        const by_count: ?bool = if (count == known and (!security or s.node_count == known)) false else if (count == live[s.class] and s.nodes_lost.items.len == 0 and !security) true else null;
        for (unknown.items) |id| {
            if (try decide(allocator, adapter, name, mg, id, by_count, choices, summary) == .deleted) changed += 1;
        }
    }
    if (std.mem.eql(u8, name, "__geode_security") and changed != 0) summary.security_changed = true;
    for (shards, counts) |shard, count| {
        const n = try liveRecords(shard);
        summary.node_count_corrected += @max(n, count) - @min(n, count);
        if (shard.manifest.node_count == n) continue;
        shard.manifest.node_count = n;
        shard.markPersistenceDirty();
    }
    try mg.engine.checkpoint();
}

fn liveRecords(shard: *gs.GraphEngine) !u64 {
    const Count = struct {
        n: u64 = 0,
        fn add(self: *@This(), _: u64, _: NodeRec) void {
            self.n += 1;
        }
    };
    var live: Count = .{};
    const pages = try shard.file_manager.getPager(.nodes).?.pageCount();
    try shard.node_store.scanNodes(pages * shard.node_store.nodes_per_page, &live, Count.add);
    return live.n;
}

/// Whether the node has a relationship: deleting a node takes them all.
fn hasRelationship(mg: *graph_storage_adapter.ManagedGraph, id: u64) !bool {
    var out = try mg.engine.expandOutIter(id, null);
    defer out.deinit();
    if (try out.next() != null) return true;
    var in = try mg.engine.expandInIter(id, null);
    defer in.deinit();
    return try in.next() != null;
}

const Names = struct { public_id: ?u64 = null, labels: []const []const u8, properties: []const []const u8 };

fn namesOf(arena: Allocator, mg: *graph_storage_adapter.ManagedGraph, shard: *gs.GraphEngine, rec: NodeRec) !Names {
    const ids = try shard.label_store.getLabels(rec.label_head, arena);
    const labels = try arena.alloc([]const u8, ids.len);
    for (ids, labels) |id, *l| l.* = try arena.dupe(u8, mg.label_dict.getString(id) orelse "?");
    var props: std.StringHashMap(gs.PropertyValue) = .init(arena);
    if (rec.prop_head != 0) {
        var it = try shard.getAllProperties(rec.prop_head);
        defer it.deinit();
        while (try it.next()) |e| try graph_storage_adapter.putDecodedProperty(arena, &props, e.key, e.encoded_value);
    }
    var names: std.ArrayList([]const u8) = .empty;
    var it = props.keyIterator();
    while (it.next()) |k| {
        if (graph_storage_adapter.shouldExposePropertyKey(k.*)) try names.append(arena, k.*);
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    const id = props.get(graph_store.INTERNAL_NODE_ID_PROPERTY_KEY);
    return .{
        .public_id = if (id != null and id.? == .string) graph_store.parsePersistedPublicId(id.?.string) else null,
        .labels = labels,
        .properties = names.items,
    };
}

// CANARY: REQ=REQ-AUDIT-TDE-LIVENESS; FEATURE="Storage CLI"; ASPECT=LostDeletedFlagDecided; STATUS=IMPL; TEST=tests/test_audit_tde_liveness.zig; OWNER=storage; UPDATED=2026-12-24
/// Settle whether a node that lost its flags is live. `by_count`: what the
/// count of its shard says, if anything: live, or likely deleted. The operator's word goes first, but
/// a node with relationships is not deleted here.
fn decide(allocator: Allocator, adapter: *graph_storage_adapter.StorageAdapter, graph: []const u8, mg: *graph_storage_adapter.ManagedGraph, id: u64, by_count: ?bool, choices: []Choice, summary: *RepairSummary) !@FieldType(Decision, "result") {
    const shard = mg.shardEngineForNode(id);
    var rec = (try shard.getNode(id)) orelse return error.NodeNotFound;
    const arena = summary.names.?.allocator();
    const names = try namesOf(arena, mg, shard, rec);
    var d: Decision = .{
        .graph = try arena.dupe(u8, graph),
        .node = id,
        .public_id = names.public_id,
        .result = .undecided,
        .evidence = .none,
        .labels = names.labels,
        .properties = names.properties,
    };
    for (choices) |*c| {
        if (!std.mem.eql(u8, c.graph, graph) or (c.node != null and c.node.? != id)) continue;
        c.used = true;
        d.evidence = .operator;
        d.result = if (c.keep) .kept else .deleted;
    }
    if (d.result != .kept and try hasRelationship(mg, id)) {
        d.result = .kept;
        d.evidence = .relationship;
    } else if (d.evidence == .none) if (by_count) |live| {
        if (live) d.result = .kept else d.likely_deleted = true;
        d.evidence = .node_count;
    };
    if (d.result == .deleted) {
        try adapter.deleteNode(graph, id);
        summary.nodes_deleted += 1;
    } else {
        rec.label_count = @intCast(names.labels.len);
        if (d.result == .kept) rec.txn_stamp = geode_node_txn_stamp;
        const txn = try shard.beginTxn();
        errdefer abortRepairTxn(shard, txn);
        try shard.putNodeTxn(id, rec, txn);
        try shard.commitTxn(txn);
        if (d.result == .kept) {
            summary.nodes_repaired += 1;
        } else {
            summary.nodes_undecided += 1;
            if (std.mem.eql(u8, graph, "__geode_security")) summary.security_undecided += 1;
        }
    }
    try summary.decisions.append(allocator, d);
    return d.result;
}

/// Records under an id that names another shard. A node gets its id for
/// queries as a property right after it is created, and that write went to the
/// other shard: a record without it is a create that failed. One that has it
/// is written again as a node of its own, which keeps that id.
fn repairForeignNodes(allocator: Allocator, adapter: *graph_storage_adapter.StorageAdapter, graph: []const u8, mg: *graph_storage_adapter.ManagedGraph, s: *const ShardReport, summary: *RepairSummary) !u64 {
    const shard = mg.engine.shards[s.class];
    var changed: u64 = 0;
    for (s.foreign_nodes.items) |id| {
        const rec = (try shard.getNode(id)) orelse continue;
        if (rec.out_head != 0 or rec.in_head != 0) {
            summary.foreign_left += 1;
            continue;
        }
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const names = try namesOf(a, mg, shard, rec);
        if (names.public_id != null) {
            const new = try adapter.createNode(graph, names.labels);
            var it = try shard.getAllProperties(rec.prop_head);
            defer it.deinit();
            var props: std.StringHashMap(gs.PropertyValue) = .init(a);
            while (try it.next()) |e| try graph_storage_adapter.putDecodedProperty(a, &props, e.key, e.encoded_value);
            var p = props.iterator();
            while (p.next()) |e| try adapter.setNodeProperty(graph, new, e.key_ptr.*, try graph_storage_adapter.fromStorageProperty(a, e.value_ptr.*));
            summary.foreign_moved += 1;
        } else {
            summary.foreign_removed += 1;
        }
        const txn = try shard.beginTxn();
        errdefer abortRepairTxn(shard, txn);
        // Without its properties: a scrub of deleted nodes must not take what
        // another record may have by now.
        var gone = rec;
        gone.prop_head = 0;
        try shard.putNodeTxn(id, gone, txn);
        try shard.deleteNodeTxn(id, txn);
        try shard.commitTxn(txn);
        changed += 1;
    }
    if (changed != 0) graph_storage_adapter.discardExactIndex(mg);
    return changed;
}

/// SONNY-6529: abort a repair transaction after the repair failed. The
/// repair's writes are ones graph-storage's undo journal cannot undo (a node
/// record rewritten with another `label_count`, an incoming entry rewritten
/// through `logPagePublic`). From v0.4.24 (SONNY-6657) graph-storage
/// completes such an abort by discarding the transaction's pages and redoing
/// the committed state (the repair runs one transaction at a time, so none
/// overlaps it), and the shard stays writable. Where it cannot discard, the
/// abort fails with `AbortNotUndone` and the shard refuses every later
/// write, commit and checkpoint: the repair's error is returned either way,
/// the offline repair's adapter closes the store without a checkpoint, and
/// the next open recovers the committed state. Logged, not ignored.
fn abortRepairTxn(shard: *gs.GraphEngine, txn: u64) void {
    shard.abortTxn(txn) catch |err| slog.err("TDE page-tail repair: aborting the failed repair transaction left the shard refusing writes until the store is reopened; nothing uncommitted was made durable (SONNY-6529)", &.{
        @import("logging").Attr.err("error", err),
    });
}

// CANARY: REQ=REQ-SONNY-6452-TDE-PAGE-TAIL-REPAIR; FEATURE="Storage CLI"; ASPECT=RestoresAdjacencyEntriesFromMirror; STATUS=TESTED; TEST=tests/test_sonny6452_tde_page_tail_repair.zig; OWNER=storage; UPDATED=2026-11-13
fn repairShard(allocator: Allocator, shard: *gs.GraphEngine, s: *const ShardReport, summary: *RepairSummary) !void {
    // 1. Adjacency entries, first: graph_storage's operations guide asks for
    //    `repairAdjTailEntries` before any other write (a later removeEdge in
    //    a damaged block moves the damaged entry out of the slot that marks
    //    it). The realignment before it rewrites only the prop_head of intact
    //    incoming entries, which moves nothing.
    summary.adjacency_mirrors_realigned += try realignInMirrorPropHeads(shard, s);
    var out_damaged = false;
    {
        var adj = try shard.repairAdjTailEntries(allocator);
        defer adj.deinit(allocator);
        summary.adjacency_entries_repaired += adj.repaired;
        summary.adjacency_entries_unrepaired += adj.unrepairable.items.len;
        try summary.adjacency_unrepaired.appendSlice(allocator, adj.unrepairable.items);
        for (adj.unrepairable.items) |is| out_damaged = out_damaged or is.file == .adj_out;
    }
    // 2. Pages with a lost record: nothing to restore. The page is written
    //    again as the engine reads it, in the current envelope.
    const npp: u64 = shard.node_store.nodes_per_page;
    for (s.nodes_lost.items) |lost| {
        const page = lost / npp;
        const txn = try shard.beginTxn();
        errdefer abortRepairTxn(shard, txn);
        const frame = try shard.buffer_pool.pin(.nodes, page);
        shard.buffer_pool.unpin(shard.buffer_pool.frameIndex(frame), true);
        try shard.logPagePublic(txn, .nodes, page);
        try shard.commitTxn(txn);
        summary.lost_pages_rewritten += 1;
    }
    // 3. The incoming-edge directory and chains (in_dir + in_idx): rebuilt
    //    from this shard's outgoing edges, the authoritative copy (repaired
    //    in step 1), rewriting every directory page. Not when an outgoing
    //    entry is still damaged: the rebuild would copy that damage over the
    //    incoming side's copy of the entry.
    if (s.in_dir_lost_heads.items.len != 0 or s.old_pages[pagedIndex(.in_dir)] != 0 or s.adjacencyIn(.in_idx) != 0) {
        if (out_damaged) {
            summary.in_dir_blocked_shards += 1;
        } else {
            try shard.migrateColocateInEdges();
            summary.in_dir_rebuilt_shards += 1;
        }
    }
    try shard.checkpoint();
}

/// Set the `prop_head` of a damaged outgoing entry's co-located incoming
/// copy (`adj_in_remote`) from the edge index, so that
/// `repairAdjTailEntries` restores the outgoing entry's lost prop_head from a
/// current copy. geode's `StorageAdapter.setEdgeProperty` updates the
/// outgoing entry, the legacy `adj_in` chain and the edge index, but not the
/// co-located incoming copy, so for an edge whose properties were set after
/// it was created (every pre-inline-id edge: its public id is a property)
/// that copy still holds the head the edge was created with, usually 0.
/// Copying it back would detach the edge from its properties and its public
/// id.
///
/// The edge index is used only when it can be shown not to derive from the
/// damaged bytes: it agrees with the intact incoming copy on the edge's type
/// and differs from the damaged entry on a lost field. On a cleanly closed
/// store it is the snapshot the old binary wrote from its intact in-memory
/// entries. Returns the number of incoming entries rewritten.
fn realignInMirrorPropHeads(shard: *gs.GraphEngine, s: *const ShardReport) !u64 {
    if (s.adjacencyIn(.adj_out) == 0) return 0;
    try shard.ensureDerivedHydrated();
    var txn: ?u64 = null;
    errdefer if (txn) |t| abortRepairTxn(shard, t);
    var rewritten: u64 = 0;
    for (s.adjacency.items) |e| {
        if (e.file != .adj_out) continue;
        const ix = (try shard.edge_index.get(e.edge_id)) orelse continue;
        if (ix.neighbor != e.neighbor) continue;
        const src = (try shard.getNode(ix.from)) orelse continue;
        const out = (try shard.adj_out.locateEntry(src.out_head, e.edge_id)) orelse continue;
        const lost_from = out.tail_lost_from orelse continue;
        if (out.page != e.page or out.slot != e.slot) continue;
        const in_head = try shard.in_head_dir.getHead(e.neighbor);
        const mirror = (try shard.adj_in_remote.locateEntry(in_head, e.edge_id)) orelse continue;
        if (mirror.tail_lost_from != null or mirror.entry.neighbor != ix.from) continue;
        if (ix.rel_type != mirror.entry.rel_type or ix.prop_head == mirror.entry.prop_head) continue;
        var from_index = out.entry;
        from_index.rel_type = ix.rel_type;
        from_index.prop_head = ix.prop_head;
        if (!gs.edge.formatHasWideHead(out.entry_format) and (ix.prop_head >> 32) != 0) continue;
        if (gs.edge.lostFieldsEqual(out.entry, from_index, lost_from, out.entry_format)) continue;
        const t = txn orelse try shard.beginTxn();
        txn = t;
        const page = (shard.adj_in_remote.updateEdgePropHead(in_head, e.edge_id, ix.prop_head) catch |err| switch (err) {
            error.WideHeadInLegacyChainBlock => continue,
            else => return err,
        }) orelse continue;
        try shard.logPagePublic(t, .in_idx, page);
        rewritten += 1;
    }
    if (txn) |t| {
        txn = null;
        try shard.commitTxn(t);
    }
    return rewritten;
}
