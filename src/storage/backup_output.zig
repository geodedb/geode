// CANARY: REQ=REQ-AUDIT-BACKUP-MEMORY; FEATURE="Backup Restore"; ASPECT=StreamedOutput; STATUS=TESTED; TEST=tests/test_audit_backup_capture.zig; OWNER=storage; UPDATED=2026-12-23
//! A backup file's payload, written as it is produced: what is given to
//! `Output.interface` is encrypted (optionally) and written block by block, so
//! no more than the blocks is in memory, whatever the size of the store.

const std = @import("std");
const builtin = @import("builtin");
const cb = @import("crypto_backend");

const Allocator = std.mem.Allocator;
const io = std.Io.Threaded.global_single_threaded.io();

const nonce_len = 12;
const tag_len = 16;
/// nonce | tag | ciphertext
pub const envelope_len = nonce_len + tag_len;

/// What one AES-GCM nonce may encrypt: 2^32 - 2 blocks (SP 800-38D).
pub const max_encrypted: u64 = ((1 << 32) - 2) * 16;
/// The FIPS provider seals one buffer in one call; it refuses more than this.
pub const max_fips: u64 = 1 << 31;

pub const Summary = struct {
    payload_len: u64,
    /// CRC32 of the payload.
    checksum: u64,
};

pub const Output = struct {
    allocator: Allocator,
    file: std.Io.File,
    /// Where the payload starts in the file.
    start: u64,
    /// Bytes written behind `start` (and the envelope).
    written: u64 = 0,
    seal: Seal,
    crc: std.hash.crc.Crc32 = .init(),
    block: []u8,
    filled: usize = 0,
    pace: Pace = .{},
    failure: ?anyerror = null,
    interface: std.Io.Writer,

    const Seal = union(enum) {
        none,
        stream: Gcm,
        /// A FIPS build has the provider's one-call AES-GCM only.
        fips: struct { key: [32]u8, plain: std.ArrayList(u8) = .empty },
    };

    /// The payload goes to `file` from `start` on.
    pub fn init(allocator: Allocator, file: std.Io.File, start: u64, key: ?[32]u8) !Output {
        const buffer = try allocator.alloc(u8, 64 << 10);
        errdefer allocator.free(buffer);
        const block = try allocator.alloc(u8, 256 << 10);
        errdefer allocator.free(block);
        return .{
            .allocator = allocator,
            .file = file,
            .start = start,
            .seal = if (key) |k| (if (cb.fips_enabled) .{ .fips = .{ .key = k } } else .{ .stream = try .fresh(k) }) else .none,
            .block = block,
            .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer },
        };
    }

    pub fn deinit(self: *Output) void {
        switch (self.seal) {
            .none => {},
            .stream => |*g| g.deinit(),
            .fips => |*f| {
                cb.secureZero(&f.key);
                f.plain.deinit(self.allocator);
            },
        }
        self.allocator.free(self.block);
        self.allocator.free(self.interface.buffer);
        self.* = undefined;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Output = @alignCast(@fieldParentPtr("interface", w));
        try self.put(w.buffered());
        w.end = 0;
        for (data[0 .. data.len - 1]) |bytes| try self.put(bytes);
        for (0..splat) |_| try self.put(data[data.len - 1]);
        return std.Io.Writer.countSplat(data, splat);
    }

    fn put(self: *Output, bytes: []const u8) std.Io.Writer.Error!void {
        var rest = bytes;
        while (rest.len > 0) {
            const n = @min(rest.len, self.block.len - self.filled);
            @memcpy(self.block[self.filled..][0..n], rest[0..n]);
            self.filled += n;
            rest = rest[n..];
            if (self.filled == self.block.len) self.writeBlock() catch |err| {
                self.failure = err;
                return error.WriteFailed;
            };
        }
    }

    fn writeBlock(self: *Output) !void {
        const bytes = self.block[0..self.filled];
        self.filled = 0;
        switch (self.seal) {
            .none => {
                self.crc.update(bytes);
                try self.file.writePositionalAll(io, bytes, self.start + self.written);
            },
            .stream => |*g| {
                if (self.written + bytes.len > max_encrypted) return error.BackupTooLargeToEncrypt;
                g.encrypt(bytes);
                try self.file.writePositionalAll(io, bytes, self.start + envelope_len + self.written);
            },
            .fips => |*f| {
                if (self.written + bytes.len > max_fips) return error.BackupTooLargeToEncrypt;
                try f.plain.appendSlice(self.allocator, bytes);
            },
        }
        self.written += bytes.len;
        if (self.seal != .fips) try self.pace.wrote(self.file, bytes.len);
    }

    /// Writes what is left. Nothing may be written to `interface` after it.
    pub fn finish(self: *Output) !Summary {
        self.interface.flush() catch return self.failure orelse error.WriteFailed;
        try self.writeBlock();
        var head: [envelope_len]u8 = undefined;
        switch (self.seal) {
            .none => return .{ .payload_len = self.written, .checksum = self.crc.final() },
            .stream => |*g| {
                head[0..nonce_len].* = g.nonce;
                head[nonce_len..].* = g.tag();
            },
            .fips => |*f| {
                const sealed = try self.allocator.alloc(u8, f.plain.items.len);
                defer self.allocator.free(sealed);
                try cb.Csprng.bytes(head[0..nonce_len]);
                try cb.Aead.seal(.aes_256_gcm, &f.key, head[0..nonce_len], "", f.plain.items, sealed, head[nonce_len..]);
                try self.file.writePositionalAll(io, sealed, self.start + envelope_len);
            },
        }
        try self.file.writePositionalAll(io, &head, self.start);
        // The checksum covers the tag, which comes first and is known last.
        const len = envelope_len + self.written;
        var at: u64 = 0;
        while (at < len) {
            const part = self.block[0..@intCast(@min(len - at, self.block.len))];
            if (try self.file.readPositionalAll(io, part, self.start + at) != part.len) return error.UnexpectedEndOfFile;
            self.crc.update(part);
            at += part.len;
        }
        return .{ .payload_len = len, .checksum = self.crc.final() };
    }
};

/// AES-256-GCM over a message that comes in blocks, composed of the standard
/// library's CTR and GHASH as its own one-call GCM is. No associated data.
pub const Gcm = struct {
    const Aes = std.crypto.core.aes.Aes256;
    const Ctx = std.crypto.core.aes.AesEncryptCtx(Aes);
    const Ghash = std.crypto.onetimeauth.Ghash;

    aes: Ctx,
    nonce: [nonce_len]u8,
    ghash: Ghash,
    len: u64 = 0,

    /// To encrypt one message, under a nonce of its own.
    fn fresh(key: [32]u8) !Gcm {
        var nonce: [nonce_len]u8 = undefined;
        try cb.Csprng.bytes(&nonce);
        return init(key, nonce);
    }

    pub fn init(key: [32]u8, nonce: [nonce_len]u8) Gcm {
        const aes = Aes.initEnc(key);
        var h: [16]u8 = undefined;
        aes.encrypt(&h, &@splat(0));
        defer cb.secureZero(&h);
        return .{ .aes = aes, .nonce = nonce, .ghash = .init(&h) };
    }

    pub fn deinit(self: *Gcm) void {
        cb.secureZero(std.mem.asBytes(self));
    }

    fn counter(self: *const Gcm, n: u32) [16]u8 {
        var block: [16]u8 = undefined;
        block[0..nonce_len].* = self.nonce;
        std.mem.writeInt(u32, block[nonce_len..], n, .big);
        return block;
    }

    /// In place. Only the last part may be no multiple of 16 bytes long.
    fn encrypt(self: *Gcm, bytes: []u8) void {
        std.debug.assert(self.len % 16 == 0);
        std.crypto.core.modes.ctr(Ctx, self.aes, bytes, bytes, self.counter(@intCast(2 + self.len / 16)), .big);
        self.ghash.update(bytes);
        self.len += bytes.len;
    }

    /// `encrypt`, back. What it gives is not to be believed before `tag` is
    /// the message's.
    pub fn decrypt(self: *Gcm, bytes: []u8) void {
        std.debug.assert(self.len % 16 == 0);
        self.ghash.update(bytes);
        std.crypto.core.modes.ctr(Ctx, self.aes, bytes, bytes, self.counter(@intCast(2 + self.len / 16)), .big);
        self.len += bytes.len;
    }

    pub fn tag(self: *Gcm) [tag_len]u8 {
        self.ghash.pad();
        var lengths: [16]u8 = @splat(0);
        std.mem.writeInt(u64, lengths[8..], self.len * 8, .big);
        self.ghash.update(&lengths);
        var out: [tag_len]u8 = undefined;
        self.ghash.final(&out);
        var mask: [16]u8 = undefined;
        self.aes.encrypt(&mask, &self.counter(1));
        for (&out, mask) |*o, m| o.* ^= m;
        return out;
    }
};

pub const freeSpace = @import("geode").disk_space.free;
pub const Pace = @import("geode").disk_space.Pace;
