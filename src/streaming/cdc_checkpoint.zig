//! Durable metadata for the server's single ordered CDC stream.
//! One frame per committed batch or consumer update. Compaction replaces
//! the journal with the current bounded rings and checkpoint table.
// CANARY: REQ=REQ-SONNY-CDC-ORDERED-RESUMABLE-001; FEATURE="CDC"; ASPECT=Journal; STATUS=TESTED; TEST=tests/test_cdc_ordered_resumable.zig; OWNER=streaming; UPDATED=2026-12-30
const std = @import("std");
const fs = @import("graph_storage").side_file_crypto;
const syncDir = @import("../storage/graph_restore_intent.zig").syncDir;
const Allocator = std.mem.Allocator;
fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}
const cwd = std.Io.Dir.cwd;
const kind = fs.Kind.consumer(5);
const magic = "GCDC0001";
pub const filename = "tenant_cdc.wal";
const header = magic.len + 8;
const max_bytes = 256 * 1024 * 1024;
const max_frame = max_bytes / 2;
pub const Cipher = fs.Cipher;
const crc = std.hash.Crc32;
const Record = @import("cdc_tenant_stream.zig").Record;

pub const Journal = struct {
    a: Allocator,
    path: []u8,
    gap_path: []u8,
    cipher: ?Cipher,
    end: u64 = 0,
    compacted: u64 = 0,

    pub fn init(a: Allocator, dir: []const u8, cipher: ?Cipher) !Journal {
        const path = try std.fs.path.join(a, &.{ dir, filename });
        errdefer a.free(path);
        return .{ .a = a, .path = path, .gap_path = try std.fs.path.join(a, &.{ dir, filename ++ ".gap" }), .cipher = cipher };
    }
    pub fn deinit(self: *Journal) void {
        if (self.cipher) |*c| c.deinit();
        self.a.free(self.path);
        self.a.free(self.gap_path);
    }
    fn configured(self: *Journal) ?*const Cipher {
        return if (self.cipher) |*c| c else null;
    }

    /// If a committed change was lost before a journal frame could be
    /// written, leave a durable, empty marker beside the last good frame.
    /// Recovery requires an operator to reconcile a new source snapshot.
    pub fn reportGap(self: *Journal) !void {
        const f = try cwd().createFile(io(), self.gap_path, .{ .permissions = std.Io.File.Permissions.fromMode(0o600) });
        defer f.close(io());
        try f.sync(io());
        try syncDir(std.fs.path.dirname(self.gap_path) orelse ".");
    }

    pub fn checkContinuity(self: *Journal) !void {
        const f = cwd().openFile(io(), self.gap_path, .{}) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        f.close(io());
        return error.CdcCaptureUnavailable;
    }

    /// An incomplete, unreadable or out-of-order frame prevents service.
    /// Truncated history must never be reported as an empty, healthy stream.
    pub fn restore(self: *Journal, stream: anytype) !void {
        const raw = cwd().readFileAlloc(io(), self.path, self.a, .limited(max_bytes)) catch |err| switch (err) {
            error.FileNotFound => return,
            error.StreamTooLong => return error.CdcJournalCorrupt,
            else => return err,
        };
        defer self.a.free(raw);
        if (raw.len == 0) return error.CdcJournalCorrupt;
        var start: usize = 0;
        var first = true;
        while (start < raw.len) {
            const frame = raw[start..];
            if (frame.len < header or !std.mem.eql(u8, frame[0..magic.len], magic)) return error.CdcJournalCorrupt;
            const len = std.mem.readInt(u32, frame[8..12], .little);
            const sum = std.mem.readInt(u32, frame[12..16], .little);
            if (len == 0 or len > max_frame or len > frame.len - header) return error.CdcJournalCorrupt;
            const body = frame[header..][0..len];
            if (sum != crc.hash(body)) return error.CdcJournalCorrupt;
            var memory = std.heap.ArenaAllocator.init(self.a);
            defer memory.deinit();
            const scratch = memory.allocator();
            const c = self.configured();
            const decoded = try fs.decode(scratch, .{ .cipher = c, .require_sealed = c != null }, kind, filename, body);
            defer std.crypto.secureZero(u8, decoded.bytes);
            const r = std.json.parseFromSliceLeaky(Record, scratch, decoded.bytes, .{}) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return error.CdcJournalCorrupt,
            };
            if (first != (r.kind == .snapshot)) return error.CdcJournalCorrupt;
            try stream.restoreRecord(r);
            start += header + len;
            if (first) self.compacted = start;
            first = false;
        }
        self.end = raw.len;
    }

    fn frameFor(self: *Journal, r: Record) ![]u8 {
        const plain = try std.json.Stringify.valueAlloc(self.a, r, .{});
        defer {
            std.crypto.secureZero(u8, plain);
            self.a.free(plain);
        }
        if (plain.len > max_frame) return error.CdcBatchTooLarge;
        const body = try fs.encode(self.a, self.configured(), kind, filename, plain);
        defer self.a.free(body);
        if (body.len > max_frame) return error.CdcBatchTooLarge;
        const frame = try self.a.alloc(u8, header + body.len);
        @memcpy(frame[0..magic.len], magic);
        std.mem.writeInt(u32, frame[8..12], @intCast(body.len), .little);
        std.mem.writeInt(u32, frame[12..16], crc.hash(body), .little);
        @memcpy(frame[header..], body);
        return frame;
    }

    pub fn due(self: Journal) bool {
        return self.end == 0 or self.end >= max_frame or self.end - self.compacted >= @max(4 * 1024 * 1024, self.compacted);
    }

    pub fn append(self: *Journal, r: Record) !void {
        const buf = try self.frameFor(r);
        defer self.a.free(buf);
        if (self.end == 0 or self.end + buf.len > max_bytes) return error.CdcBatchTooLarge;
        const f = try cwd().openFile(io(), self.path, .{ .mode = .read_write });
        defer f.close(io());
        if (try f.length(io()) != self.end) return error.CdcJournalCorrupt;
        errdefer f.setLength(io(), self.end) catch {};
        try f.writePositionalAll(io(), buf, self.end);
        try f.sync(io());
        self.end += buf.len;
    }

    pub fn replace(self: *Journal, r: Record) !void {
        const buf = try self.frameFor(r);
        defer self.a.free(buf);
        const temp = try std.fmt.allocPrint(self.a, "{s}.tmp", .{self.path});
        defer self.a.free(temp);
        {
            const out = try cwd().createFile(io(), temp, .{ .truncate = true, .permissions = std.Io.File.Permissions.fromMode(0o600) });
            defer out.close(io());
            try out.writeStreamingAll(io(), buf);
            try out.sync(io());
        }
        try cwd().rename(temp, cwd(), self.path, io());
        try syncDir(std.fs.path.dirname(self.path) orelse ".");
        self.end = buf.len;
        self.compacted = buf.len;
    }
};
