// CANARY: REQ=REQ-AUDIT-RESTORE-MEMORY; FEATURE="Backup Restore"; ASPECT=StreamedInput; STATUS=TESTED; TEST=tests/test_audit_backup_limits.zig; OWNER=storage; UPDATED=2026-12-23
//! Reads a backup file block by block: decrypted, unpacked and taken apart as
//! it comes, so that a restore of any size, or of a small file made to unpack
//! to any size, takes the memory of the blocks and of the list of files.
//!
//! `Backup.open` checks the whole file before anything is made of it: first
//! its checksum and, encrypted, its authentication tag, then that it unpacks
//! to a well-formed archive of an allowed size. `extract` reads it again, and
//! checks the same: another file by then is refused.

const std = @import("std");
const cb = @import("crypto_backend");
const geode = @import("geode");
const graph_archive = geode.graph_archive;
const Gcm = @import("backup_output.zig").Gcm;
const envelope_len = @import("backup_output.zig").envelope_len;
const max_fips = @import("backup_output.zig").max_fips;
const Pace = geode.disk_space.Pace;

const Allocator = std.mem.Allocator;
const io = std.Io.Threaded.global_single_threaded.io();
const flate = std.compress.flate;
const zstd = std.compress.zstd;

pub const Compression = enum { none, gzip, zstd };

/// Where the payload is and what it should be.
pub const Payload = struct {
    file: std.Io.File,
    start: u64,
    len: u64,
    /// CRC32 of it.
    checksum: u64,
    key: ?[32]u8 = null,
    compression: Compression,
};

pub const Limits = struct {
    /// Bytes of the unpacked archive: more is error.BackupUnpackedTooLarge.
    unpacked: u64,
    /// The same, for want of room: more is error.RestoreNoSpace.
    room: ?u64 = null,
    /// What may be in memory at once, where it cannot be read in blocks.
    memory: u64,
};

pub const Entry = struct {
    name: []u8,
    len: u64,
    hash: u64,
};

/// The payload, decrypted.
const Source = struct {
    payload: Payload,
    at: u64 = 0,
    crc: std.hash.crc.Crc32 = .init(),
    gcm: ?Gcm = null,
    tag: [16]u8 = undefined,
    block: []u8,
    pos: usize = 0,
    filled: usize = 0,
    /// FIPS: the payload, which was opened in one call before.
    plain: ?[]const u8 = null,
    // CANARY: REQ=REQ-AUDIT-BACKUP-CUT-GZIP; FEATURE="Backup Restore"; ASPECT=CutGzipRefused; STATUS=TESTED; TEST=tests/test_audit_backup_limits.zig; OWNER=storage; UPDATED=2026-12-24
    /// The end is an error. std's inflate asserts that it does not go past the
    /// end of a stream that ends too early; a whole gzip stream has 8 bytes
    /// behind its last code, so it never asks for more.
    whole: bool = false,
    failure: ?anyerror = null,
    interface: std.Io.Reader,

    fn init(payload: Payload, block: []u8, buffer: []u8) !Source {
        var self: Source = .{
            .payload = payload,
            .block = block,
            .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 },
        };
        const key = payload.key orelse return self;
        if (payload.len < envelope_len) return error.InvalidEncryptedData;
        if (cb.fips_enabled) return self;
        var head: [envelope_len]u8 = undefined;
        if (try payload.file.readPositionalAll(io, &head, payload.start) != head.len) return error.InvalidBackupFile;
        self.crc.update(&head);
        self.at = head.len;
        self.tag = head[12..].*;
        self.gcm = .init(key, head[0..12].*);
        return self;
    }

    fn deinit(self: *Source) void {
        if (self.gcm) |*g| g.deinit();
        cb.secureZero(self.block);
        self.* = undefined;
    }

    fn fill(self: *Source) !void {
        const bytes = self.block[0..@intCast(@min(self.block.len, self.payload.len - self.at))];
        if (try self.payload.file.readPositionalAll(io, bytes, self.payload.start + self.at) != bytes.len) return error.InvalidBackupFile;
        self.at += bytes.len;
        self.crc.update(bytes);
        if (self.gcm) |*g| g.decrypt(bytes);
        self.pos = 0;
        self.filled = bytes.len;
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *Source = @alignCast(@fieldParentPtr("interface", r));
        if (self.plain) |bytes| {
            if (bytes.len == 0) return self.end();
            const n = try w.write(limit.sliceConst(bytes));
            self.plain = bytes[n..];
            return n;
        }
        if (self.pos == self.filled) {
            if (self.at == self.payload.len) return self.end();
            self.fill() catch |err| {
                self.failure = err;
                return error.ReadFailed;
            };
        }
        const n = try w.write(limit.slice(self.block[self.pos..self.filled]));
        self.pos += n;
        return n;
    }

    fn end(self: *Source) std.Io.Reader.StreamError {
        if (!self.whole) return error.EndOfStream;
        self.failure = error.InvalidBackupFile;
        return error.ReadFailed;
    }

    /// Reads what is left and checks the whole.
    fn finish(self: *Source) !void {
        while (self.at < self.payload.len) try self.fill();
        if (self.crc.final() != self.payload.checksum) return error.BackupChecksumMismatch;
        if (self.gcm) |*g| if (!std.crypto.timing_safe.eql([16]u8, g.tag(), self.tag)) return error.DecryptionFailed;
    }
};

/// The archive in the payload, from its beginning.
const Archive = struct {
    allocator: Allocator,
    source: Source,
    gzip: flate.Decompress = undefined,
    zstd: zstd.Decompress = undefined,
    in: *std.Io.Reader = undefined,
    buffers: [3][]u8 = @splat(&.{}),
    limits: Limits,
    /// What a gzip stream records as its size.
    recorded: ?u64 = null,
    taken: u64 = 0,
    left: u32 = 0,

    /// On the heap: the decoders keep pointers into it.
    fn open(allocator: Allocator, payload: Payload, plain: ?[]const u8, limits: Limits) !*Archive {
        const self = try allocator.create(Archive);
        self.* = .{ .allocator = allocator, .source = undefined, .limits = limits };
        errdefer {
            for (self.buffers) |b| allocator.free(b);
            allocator.destroy(self);
        }
        self.buffers[0] = try allocator.alloc(u8, block_size);
        self.buffers[1] = try allocator.alloc(u8, 64 << 10);
        self.source = try .init(payload, self.buffers[0], self.buffers[1]);
        errdefer self.source.deinit();
        self.source.plain = plain;
        self.source.whole = payload.compression == .gzip;
        const in = &self.source.interface;
        switch (payload.compression) {
            .none => self.in = in,
            .gzip => {
                self.buffers[2] = try allocator.alloc(u8, 2 * flate.max_window_len);
                self.gzip = .init(in, .gzip, self.buffers[2]);
                self.in = &self.gzip.reader;
            },
            .zstd => {
                self.buffers[2] = try allocator.alloc(u8, zstd.default_window_len + 2 * zstd.block_size_max);
                self.zstd = .init(in, self.buffers[2], .{});
                self.in = &self.zstd.reader;
            },
        }
        return self;
    }

    fn close(self: *Archive) void {
        self.source.deinit();
        for (self.buffers) |b| self.allocator.free(b);
        self.allocator.destroy(self);
    }

    fn why(self: *const Archive, err: anyerror) anyerror {
        return switch (err) {
            error.ReadFailed => self.source.failure orelse error.InvalidBackupFile,
            error.EndOfStream => error.InvalidBackupFile,
            else => err,
        };
    }

    /// Counts `n` more bytes, before they are read.
    fn count(self: *Archive, n: u64) !void {
        self.taken +|= n;
        if (self.taken > self.limits.unpacked) return error.BackupUnpackedTooLarge;
        if (self.recorded) |r| if (self.taken > r) return error.BackupUnpackedTooLarge;
        if (self.limits.room) |r| if (self.taken > r) return error.RestoreNoSpace;
    }

    fn take(self: *Archive, into: []u8) !void {
        try self.count(into.len);
        self.in.readSliceAll(into) catch |err| return self.why(err);
    }

    fn number(self: *Archive, comptime T: type) !T {
        var b: [@sizeOf(T)]u8 = undefined;
        try self.take(&b);
        return std.mem.readInt(T, &b, .little);
    }

    fn head(self: *Archive) !void {
        var magic: [graph_archive.magic.len]u8 = undefined;
        self.take(&magic) catch |err| return if (err == error.InvalidBackupFile and self.source.failure == null) error.UnsupportedBackupFormat else err;
        if (!std.mem.eql(u8, &magic, graph_archive.magic)) {
            // Too much of anything is said first.
            _ = try self.rest();
            return error.UnsupportedBackupFormat;
        }
        _ = try self.number(u32); // version
        self.left = try self.number(u32);
    }

    /// The next file's name, into `buf`, and its size; its bytes follow.
    fn next(self: *Archive, buf: *[max_name]u8) !?struct { name: []u8, len: u64 } {
        if (self.left == 0) {
            if (try self.rest() > 0) return error.InvalidBackupFile;
            try self.source.finish();
            return null;
        }
        self.left -= 1;
        const len = try self.number(u32);
        if (len > max_name) return error.InvalidBackupFile;
        try self.take(buf[0..len]);
        if (!graph_archive.isSafeArchiveEntryName(buf[0..len])) return error.UnsafeArchiveEntryName;
        const size = try self.number(u64);
        return .{ .name = buf[0..len], .len = size };
    }

    /// Reads to the end; how much there was.
    fn rest(self: *Archive) !u64 {
        const before = self.taken;
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = self.in.readSliceShort(&buf) catch |err| return self.why(err);
            try self.count(n);
            if (n < buf.len) return self.taken - before;
        }
    }
};

const block_size = 256 << 10;
/// No path a store has is longer (`std.fs.max_path_bytes`).
const max_name = 4096;
/// What a file costs in the list, about.
const per_entry = 128;

pub const Backup = struct {
    allocator: Allocator,
    payload: Payload,
    limits: Limits,
    recorded: ?u64,
    entries: []Entry,
    /// Bytes of the unpacked archive.
    unpacked: u64,
    stats: graph_archive.ArchiveStats,
    plain: ?[]u8,

    /// Reads and checks all of `payload`. Takes over its file.
    pub fn open(allocator: Allocator, payload: Payload, limits: Limits) !Backup {
        errdefer payload.file.close(io);
        const overhead: u64 = if (payload.key != null) envelope_len else 0;
        if (payload.compression == .none) {
            if (payload.len -| overhead > limits.unpacked) return error.BackupUnpackedTooLarge;
            if (limits.room) |r| if (payload.len -| overhead > r) return error.RestoreNoSpace;
        }
        var buffers = try allocator.alloc(u8, block_size + 64);
        defer allocator.free(buffers);
        {
            var all = try Source.init(payload, buffers[0..block_size], buffers[block_size..]);
            defer all.deinit();
            try all.finish();
        }
        const plain: ?[]u8 = if (payload.key != null and cb.fips_enabled) try openWhole(allocator, payload, limits) else null;
        errdefer if (plain) |p| freeSecret(allocator, p);
        var self: Backup = .{
            .allocator = allocator,
            .payload = payload,
            .limits = limits,
            .recorded = if (payload.compression == .gzip) try gzipSize(payload, plain) else null,
            .entries = &.{},
            .unpacked = 0,
            .stats = .{},
            .plain = plain,
        };
        if (self.recorded) |r| {
            if (r > limits.unpacked) return error.BackupUnpackedTooLarge;
        }
        try self.list();
        return self;
    }

    pub fn deinit(self: *Backup) void {
        for (self.entries) |e| self.allocator.free(e.name);
        self.allocator.free(self.entries);
        if (self.plain) |p| freeSecret(self.allocator, p);
        if (self.payload.key) |*k| cb.secureZero(k);
        self.payload.file.close(io);
        self.* = undefined;
    }

    fn reader(self: *const Backup) !*Archive {
        const a = try Archive.open(self.allocator, self.payload, self.plain, self.limits);
        a.recorded = self.recorded;
        return a;
    }

    fn list(self: *Backup) !void {
        const archive = try self.reader();
        defer archive.close();
        var found: std.ArrayList(Entry) = .empty;
        errdefer {
            for (found.items) |e| self.allocator.free(e.name);
            found.deinit(self.allocator);
        }
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(self.allocator);
        var name_buf: [max_name]u8 = undefined;
        const block = try self.allocator.alloc(u8, block_size);
        defer self.allocator.free(block);
        var listed: u64 = 0;
        try archive.head();
        while (try archive.next(&name_buf)) |e| {
            try found.ensureUnusedCapacity(self.allocator, 1);
            try seen.ensureUnusedCapacity(self.allocator, 1);
            // Names can come as fast as zeros do.
            listed += e.name.len + per_entry;
            if (listed > self.limits.memory / 4) return error.BackupUnpackedTooLarge;
            const name = try self.allocator.dupe(u8, e.name);
            found.appendAssumeCapacity(.{ .name = name, .len = e.len, .hash = 0 });
            if (seen.getOrPutAssumeCapacity(name).found_existing) return error.InvalidBackupFile;
            var hash: std.hash.XxHash3 = .init(0);
            var left = e.len;
            while (left > 0) {
                const bytes = block[0..@intCast(@min(left, block.len))];
                try archive.take(bytes);
                hash.update(bytes);
                left -= bytes.len;
            }
            found.items[found.items.len - 1].hash = hash.final();
            if (std.mem.eql(u8, name, graph_archive.lock_file_name)) continue;
            self.stats.files += 1;
            self.stats.bytes += e.len;
        }
        self.unpacked = archive.taken;
        self.entries = try found.toOwnedSlice(self.allocator);
    }

    /// The archive as it is, for `unpacked` bytes.
    pub fn readAll(self: *const Backup, into: []u8) !void {
        const archive = try self.reader();
        defer archive.close();
        try archive.take(into);
        if (try archive.rest() > 0) return error.InvalidBackupFile;
        try archive.source.finish();
    }

    /// Writes the files into the directory `dir`, as `graph_archive.writeTree`.
    /// How many sync calls it made.
    pub fn extract(self: *const Backup, dir: []const u8, durable: bool) !u32 {
        var tree = try graph_archive.TreeWriter.init(self.allocator, dir, durable);
        defer tree.deinit();
        const block = try self.allocator.alloc(u8, block_size);
        defer self.allocator.free(block);
        {
            const archive = try self.reader();
            defer archive.close();
            var name_buf: [max_name]u8 = undefined;
            try archive.head();
            var i: usize = 0;
            while (try archive.next(&name_buf)) |e| : (i += 1) {
                // Not the file it was.
                if (i >= self.entries.len or self.entries[i].len != e.len or !std.mem.eql(u8, self.entries[i].name, e.name)) return error.InvalidBackupFile;
                const keep = !std.mem.eql(u8, e.name, graph_archive.lock_file_name);
                const out: ?std.Io.File = if (keep) try tree.create(e.name) else null;
                defer if (out) |f| f.close(io);
                var at: u64 = 0;
                var pace: Pace = .{};
                while (at < e.len) {
                    const bytes = block[0..@intCast(@min(e.len - at, block.len))];
                    try archive.take(bytes);
                    if (out) |f| {
                        try f.writePositionalAll(io, bytes, at);
                        try pace.wrote(f, bytes.len);
                    }
                    at += bytes.len;
                }
                if (out) |f| try tree.written(f, e.name);
            }
        }
        return tree.finish();
    }

    /// Reads every file under `dir` again and compares it with the archive.
    pub fn verify(self: *const Backup, dir: []const u8) !void {
        const block = try self.allocator.alloc(u8, block_size);
        defer self.allocator.free(block);
        for (self.entries) |e| {
            if (!std.mem.eql(u8, e.name, graph_archive.lock_file_name)) try verifyFile(self.allocator, dir, e, block);
        }
    }
};

fn verifyFile(allocator: Allocator, dir: []const u8, e: Entry, block: []u8) !void {
    const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, e.name });
    defer allocator.free(path);
    const f = try std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only });
    defer f.close(io);
    if ((try f.stat(io)).size != e.len) return error.RestoreVerificationFailed;
    var hash: std.hash.XxHash3 = .init(0);
    var at: u64 = 0;
    while (at < e.len) {
        const bytes = block[0..@intCast(@min(e.len - at, block.len))];
        if (try f.readPositionalAll(io, bytes, at) != bytes.len) return error.RestoreVerificationFailed;
        hash.update(bytes);
        at += bytes.len;
    }
    if (hash.final() != e.hash) return error.RestoreVerificationFailed;
}

fn freeSecret(allocator: Allocator, bytes: []u8) void {
    cb.secureZero(bytes);
    allocator.free(bytes);
}

/// The FIPS provider opens one buffer in one call.
fn openWhole(allocator: Allocator, payload: Payload, limits: Limits) ![]u8 {
    const len = payload.len - envelope_len;
    if (len > max_fips or 2 *| len > limits.memory) return error.BackupTooLargeToDecrypt;
    const sealed = try allocator.alloc(u8, @intCast(payload.len));
    defer allocator.free(sealed);
    if (try payload.file.readPositionalAll(io, sealed, payload.start) != sealed.len) return error.InvalidBackupFile;
    const plain = try allocator.alloc(u8, @intCast(len));
    errdefer freeSecret(allocator, plain);
    cb.Aead.open(.aes_256_gcm, &payload.key.?, sealed[0..12], "", sealed[envelope_len..], sealed[12..28], plain) catch return error.DecryptionFailed;
    return plain;
}

/// ST-7: how much the gzip stream may unpack to. DEFLATE is at most 1032:1, so
/// for a payload that cannot reach 4 GiB it is the size gzip records in its
/// trailer, which is modulo 2^32; null for a larger one.
fn gzipSize(payload: Payload, plain: ?[]const u8) !?u64 {
    const overhead: u64 = if (payload.key != null) envelope_len else 0;
    const len = payload.len - overhead;
    if (len < 18) return error.InvalidBackupFile;
    if (len * 1032 >= 1 << 32) return null;
    var last: [4]u8 = undefined;
    if (plain) |p| {
        last = p[p.len - 4 ..][0..4].*;
    } else {
        // Decrypted from the block it is in.
        const from = (len - 4) / 16 * 16;
        var tail: [32]u8 = undefined;
        const bytes = tail[0..@intCast(len - from)];
        if (try payload.file.readPositionalAll(io, bytes, payload.start + overhead + from) != bytes.len) return error.InvalidBackupFile;
        if (payload.key) |key| {
            var nonce: [12]u8 = undefined;
            if (try payload.file.readPositionalAll(io, &nonce, payload.start) != nonce.len) return error.InvalidBackupFile;
            var g: Gcm = .init(key, nonce);
            defer g.deinit();
            g.len = from;
            g.decrypt(bytes);
        }
        last = bytes[bytes.len - 4 ..][0..4].*;
    }
    return std.mem.readInt(u32, &last, .little);
}
