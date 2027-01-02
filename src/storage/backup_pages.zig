// CANARY: REQ=REQ-AUDIT-BACKUP-DAMAGE; FEATURE="Backup Restore"; ASPECT=DamagedGraphNamed; STATUS=TESTED; TEST=tests/test_audit_backup_capture.zig; OWNER=storage; UPDATED=2026-12-23
//! Which graphs have pages the storage engine will refuse: every page of the
//! store files a backup copies, or a restore wrote, is checked as
//! `graph_storage`'s pager checks it when it reads one. A copy of a damaged
//! page is as damaged as the page, and until now nothing said so.

const std = @import("std");
const gs = @import("graph_storage");

const Allocator = std.mem.Allocator;
const io = std.Io.Threaded.global_single_threaded.io();
const page = gs.page;
const header_size = gs.encryption.PAGE_HEADER_SIZE;

pub const Check = struct {
    allocator: Allocator,
    encryption: ?gs.encryption.PageEncryption,
    /// One page, decrypted here.
    page: []u8,
    /// Damaged pages by file, relative to the data directory. Owned keys.
    damaged: std.StringArrayHashMapUnmanaged(u64) = .empty,

    pub fn init(allocator: Allocator, config: gs.GraphConfig) !Check {
        return .{
            .allocator = allocator,
            .encryption = if (config.encryption_key) |k| .init(k) else null,
            .page = try allocator.alloc(u8, config.page_size),
        };
    }

    pub fn deinit(self: *Check) void {
        if (self.encryption) |*e| e.deinit();
        for (self.damaged.keys()) |k| self.allocator.free(k);
        self.damaged.deinit(self.allocator);
        self.allocator.free(self.page);
        self.* = undefined;
    }

    /// Damaged pages of the graph whose directory is `uuid`'s.
    pub fn pagesOf(self: *const Check, uuid: [16]u8) u64 {
        const dir = std.fmt.bytesToHex(uuid, .lower);
        var n: u64 = 0;
        for (self.damaged.keys(), self.damaged.values()) |name, pages| {
            if (std.mem.startsWith(u8, name, &dir)) n += pages;
        }
        return n;
    }

    /// `bytes` are at `offset`, a multiple of the page size, of the file
    /// `name` (relative to the data directory). A part of a page at the end is
    /// no page yet: the engine never reads it.
    pub fn bytesOf(self: *Check, name: []const u8, offset: u64, bytes: []const u8) !void {
        const file = pagedFile(name) orelse return;
        const size = self.page.len;
        var bad: u64 = 0;
        var at: usize = 0;
        while (at + size <= bytes.len) : (at += size) {
            if (!self.sound(file, (offset + at) / size, bytes[at..][0..size])) bad += 1;
        }
        if (bad == 0) return;
        if (self.damaged.getPtr(name)) |n| {
            n.* += bad;
            return;
        }
        const key = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(key);
        try self.damaged.put(self.allocator, key, bad);
    }

    /// `Pager.readPage`'s checks.
    pub fn sound(self: *Check, file: gs.FileId, id: u64, bytes: []const u8) bool {
        const body = bytes[header_size..];
        if (std.mem.allEqual(u8, bytes[0..header_size], 0)) {
            if (std.mem.allEqual(u8, body, 0)) return true;
            return self.encryption == null and page.computeChecksum(body) == 0;
        }
        const enc = if (self.encryption) |*e| e else return page.computeChecksum(body) == std.mem.readInt(u32, bytes[16..20], .little);
        @memcpy(self.page, bytes);
        const count = page.readWriteCount(self.page);
        if (self.page[page.FLAGS_OFFSET] & page.FLAG_HEADER_TAG != 0) {
            enc.decryptPageHeaderTag(self.page, id, @intFromEnum(file), count) catch return false;
        } else {
            enc.decryptPage(self.page, id, @intFromEnum(file), count) catch return false;
        }
        return true;
    }

    /// Every store file under the data directory `dir`.
    pub fn directory(self: *Check, dir: []const u8) !void {
        // A multiple of any page size.
        const block = try self.allocator.alloc(u8, 1 << 20);
        defer self.allocator.free(block);
        var root = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
        defer root.close(io);
        var walker = try root.walk(self.allocator);
        defer walker.deinit();
        while (try walker.next(io)) |e| {
            if (e.kind != .file or pagedFile(e.path) == null) continue;
            const file = try e.dir.openFile(io, e.basename, .{});
            defer file.close(io);
            var offset: u64 = 0;
            while (true) {
                const n = try file.readPositionalAll(io, block, offset);
                try self.bytesOf(e.path, offset, block[0..n]);
                if (n < block.len) break;
                offset += n;
            }
        }
    }
};

const graph_dir_len = 32;

/// The files the pager writes, in the layout `<graph id>/graphs/<shard id>/`.
pub fn pagedFile(name: []const u8) ?gs.FileId {
    if (name.len <= graph_dir_len or name[graph_dir_len] != '/') return null;
    for (name[0..graph_dir_len]) |c| if (!std.ascii.isHex(c)) return null;
    const base = std.fs.path.basename(name);
    for (@import("geode").tde_page_tail.paged_files) |id| {
        if (std.mem.eql(u8, base, gs.file_manager.FILE_NAMES[@intFromEnum(id)])) return id;
    }
    return null;
}
