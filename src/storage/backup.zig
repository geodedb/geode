const std = @import("std");
const builtin = @import("builtin");
const cb = @import("crypto_backend");

// Zig 0.16 compat: std.crypto.random removed. Use getrandom syscall.
fn compat_fillRandom(buf: []u8) void {
    if (comptime @import("builtin").os.tag == .linux) {
        _ = std.os.linux.getrandom(buf.ptr, buf.len, 0);
    } else {
        std.c.arc4random_buf(buf.ptr, buf.len);
    }
}

// Zig 0.16 compat: std.time.milliTimestamp/timestamp/microTimestamp removed.
fn compat_milliTimestamp() i64 {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    if (comptime @import("builtin").os.tag == .linux) {
        const rc = std.os.linux.clock_gettime(.REALTIME, &ts);
        if (rc != 0) return 0;
    } else {
        const rc = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
        if (rc != 0) return 0;
    }
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}
fn compat_timestamp() i64 {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    if (comptime @import("builtin").os.tag == .linux) {
        const rc = std.os.linux.clock_gettime(.REALTIME, &ts);
        if (rc != 0) return 0;
    } else {
        const rc = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
        if (rc != 0) return 0;
    }
    return @as(i64, ts.sec);
}
fn compat_microTimestamp() i64 {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    if (comptime @import("builtin").os.tag == .linux) {
        const rc = std.os.linux.clock_gettime(.REALTIME, &ts);
        if (rc != 0) return 0;
    } else {
        const rc = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
        if (rc != 0) return 0;
    }
    return @as(i64, ts.sec) * 1_000_000 + @divTrunc(@as(i64, ts.nsec), 1_000);
}

// Zig 0.16 compat: std.process.getEnvVarOwned was removed.
fn getEnvVarOwned(allocator: std.mem.Allocator, name: []const u8) error{ EnvironmentVariableNotFound, OutOfMemory }![]u8 {
    const name_z = allocator.dupeZ(u8, name) catch return error.OutOfMemory;
    defer allocator.free(name_z);
    const ptr = std.c.getenv(name_z) orelse return error.EnvironmentVariableNotFound;
    return allocator.dupe(u8, std.mem.span(ptr));
}

const geode = @import("geode");
const request_check = geode.security.request_check;
// SONNY-6636: the archive code lives in the geode module (the storage
// adapter and the Raft layer use it; this file is its own module).
pub const graph_archive = geode.graph_archive;
const backup_capture = @import("backup_capture.zig");
pub const Capture = backup_capture.Capture;
const backup_output = @import("backup_output.zig");
const backup_input = @import("backup_input.zig");
const backup_damage = @import("backup_damage.zig");
pub const memory_limit = @import("memory_limit.zig");
pub const PageCheck = @import("backup_pages.zig").Check;
const graph_store = geode.graph_store;
pub const registry = @import("backup_registry.zig");

// CANARY: REQ=REQ-LIB-MIGRATION-SLOG-003; FEATURE="Structured Logging"; ASPECT=Storage; STATUS=EXEMPT; OWNER=storage; UPDATED=2026-01-24
const logging = @import("logging");
const log = logging.scoped("storage");
const Attr = logging.Attr;

// CANARY: REQ=REQ-BACKUP-HEX-001; FEATURE="SecureHexKeyParsing"; ASPECT=SECURITY; STATUS=TESTED; TEST=geodetestlab/specs/geode_tde_security.yml; OWNER=storage; UPDATED=2026-01-13
// GAP-0148 SECURITY FIX: Proper error handling for hex key parsing instead of silent catch 0

/// Parse a 64-character hex string into a 32-byte key with proper error handling.
/// GAP-0148: Replaces unsafe `catch 0` pattern that could corrupt encryption keys.
fn parseHexKey(hex_str: []const u8) ![32]u8 {
    if (hex_str.len != 64) {
        log.err("SECURITY: GEODE_TDE_KEY must be exactly 64 hex characters", &.{
            Attr.uint("expected_len", 64),
            Attr.uint("actual_len", @intCast(hex_str.len)),
        });
        return error.InvalidTdeKeyLength;
    }

    var key: [32]u8 = undefined;
    var i: usize = 0;
    while (i < 32) : (i += 1) {
        const hi = std.fmt.charToDigit(hex_str[i * 2], 16) catch {
            log.err("SECURITY: Invalid hex character in GEODE_TDE_KEY", &.{
                Attr.uint("position", i * 2),
            });
            return error.InvalidTdeKeyHex;
        };
        const lo = std.fmt.charToDigit(hex_str[i * 2 + 1], 16) catch {
            log.err("SECURITY: Invalid hex character in GEODE_TDE_KEY", &.{
                Attr.uint("position", i * 2 + 1),
            });
            return error.InvalidTdeKeyHex;
        };
        key[i] = @as(u8, @intCast(hi * 16 + lo));
    }
    return key;
}

/// Backup configuration
pub const BackupConfig = struct {
    /// Compression for backup files. Only `.none` and `.gzip` have encoders
    /// wired in this release; requesting `.zstd`/`.lz4` fails with
    /// `error.UnsupportedCompression` (GAP-0880: never record a codec that
    /// was not actually applied). Default is `.none`; callers opt into
    /// `.gzip` explicitly (the server maps the wire `compress=true` flag to
    /// `.gzip`).
    compression: CompressionType = .none,

    /// Encrypt the backup payload with AES-256-GCM under GEODE_TDE_KEY.
    /// Callers set it from `encryptionFromEnv()` (SONNY-6355): a store whose
    /// pages are encrypted under GEODE_TDE_KEY must not be backed up in
    /// plaintext. `init` refuses a missing or unusable key when it is set.
    encryption: bool = false,

    /// Back up a store with damaged graphs too, as they are. Otherwise such a
    /// backup fails (error.BackupStoreDamaged): it would be taken for a good
    /// one, and the older ones deleted.
    allow_damaged: bool = false,

    // SONNY-6355: `retention_days` was removed; nothing applied it after
    // the dead runRetention went (SONNY-6323).
};

/// Whether backups are to be encrypted: GEODE_TDE_KEY is set (to anything
/// non-empty). An unusable value is not ignored: `BackupManager.init` then
/// fails, so no backup is written in plaintext by mistake (SONNY-6355).
pub fn encryptionFromEnv() bool {
    const raw = std.c.getenv("GEODE_TDE_KEY") orelse return false;
    return std.mem.span(raw).len != 0;
}

pub const CompressionType = enum(u32) {
    none = 0,
    zstd = 1,
    lz4 = 2,
    gzip = 3,
};

/// Backup metadata
pub const BackupMetadata = struct {
    backup_id: u64,
    timestamp: i64,
    backup_type: BackupType,
    size_bytes: u64,
    compression: CompressionType,
    encrypted: bool,
    checksum: u64,

    pub fn toJSON(self: BackupMetadata, writer: anytype) !void {
        try std.json.stringify(self, .{}, writer);
    }

    pub fn fromJSON(reader: anytype, allocator: std.mem.Allocator) !BackupMetadata {
        const json_str = try reader.readAllAlloc(allocator, 1024 * 1024);
        defer allocator.free(json_str);

        const parsed = try std.json.parseFromSlice(BackupMetadata, allocator, json_str, .{});
        defer parsed.deinit();

        return parsed.value;
    }
};

pub const BackupType = enum(u32) {
    full = 0,
};

pub const BACKUP_MAGIC: u32 = 0x47454F42; // "GEOB"
pub const BACKUP_VERSION: u16 = 4;

/// Mode for backup files and their metadata: a backup holds every graph's
/// data, so only the owner may read it (SONNY-6299; was 0664).
const backup_file_perms: std.Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else std.Io.File.Permissions.fromMode(0o600);

// CANARY: REQ=REQ-BACKUP-SECRETS-001; FEATURE="Backup Restore"; ASPECT=ExcludeKeyMaterialAndLock; STATUS=TESTED; TEST=tests/test_sonny6299_backup_excludes_secrets.zig; OWNER=storage; UPDATED=2026-11-11
/// Top-level data-directory files a backup never holds (SONNY-6299):
/// `.geode.lock` is the running process's data-directory lock;
/// `.geode_hmac_key` authenticates the `__geode_security` chain (whoever
/// holds it beside a backup can re-seal forged auth records);
/// `.geode_admin_password` is the generated first-boot admin password;
/// `server.key`/`server.crt` are the server's auto-generated TLS identity
/// (the certificate goes with its key: a server regenerates the pair only
/// when the certificate is missing). A restore of auth state takes the HMAC
/// key from the operator instead.
pub const excluded_data_dir_files = [_][]const u8{ lock_file_name, hmac_key_file_name, ".geode_admin_password", "server.key", "server.crt" };
pub const lock_file_name = graph_archive.lock_file_name;
pub const hmac_key_file_name = ".geode_hmac_key";

// CANARY: REQ=REQ-SONNY-6322-AUDIT-KEY-EPOCH; FEATURE="Backup Restore"; ASPECT=ExcludeAuditSeed; STATUS=TESTED; TEST=tests/test_sonny6322_audit_seed_and_hmac_startup.zig; OWNER=storage; UPDATED=2026-11-11
/// SONNY-6322: the Ed25519 seed that signs an audit log (`<graph
/// uuid>/audit.jsonl.key`, or `audit.jsonl.key` beside the process-global
/// log): never archived, at any depth. Whoever read a backup could sign
/// forged audit entries with it. The log and its public keys (`.pub`,
/// `.pub.<n>`) stay in the backup; a restored store starts a new audit key
/// epoch (security/audit.zig `key_epoch_resource_type`).
pub const audit_seed_file_name = graph_archive.audit_seed_file_name;

/// Whether a file at any depth of the data directory stays out of a backup
/// by its name (the audit signing seed).
pub const isExcludedNestedFile = graph_archive.isExcludedNestedFile;

/// The server's backup directory inside its data directory (SONNY-6299).
/// Never archived, so a backup does not hold the previous backups.
pub const server_backup_dir_name = "backups";

/// Whether the top-level data-directory entry `name` stays out of a backup.
pub fn isExcludedFromBackup(name: []const u8, kind: std.Io.File.Kind) bool {
    switch (kind) {
        .file => {
            for (excluded_data_dir_files) |f| {
                if (std.mem.eql(u8, name, f)) return true;
            }
            if (isExcludedNestedFile(name)) return true;
            return std.mem.endsWith(u8, name, ".backup") or std.mem.eql(u8, name, "backup_metadata.log");
        },
        .directory => return std.mem.eql(u8, name, server_backup_dir_name),
        else => return true,
    }
}

/// Which of the excluded files an archive holds: an archive written before
/// SONNY-6299 holds them all. A restore still writes the key files (0600)
/// so such a backup restores as before, warns, and never writes the lock.
pub const KeyMaterial = struct {
    hmac_key: bool = false,
    tls_key: bool = false,
    tls_cert: bool = false,
    admin_password: bool = false,
    lock: bool = false,
    /// SONNY-6322: an audit signing seed (`audit.jsonl.key`, any depth).
    audit_seed: bool = false,

    pub fn any(self: KeyMaterial) bool {
        return self.hmac_key or self.tls_key or self.tls_cert or self.admin_password or self.audit_seed;
    }

    /// The key-material file names present, comma separated, into `buf`.
    pub fn names(self: KeyMaterial, buf: []u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        var first = true;
        const items = [_]struct { bool, []const u8 }{
            .{ self.hmac_key, hmac_key_file_name },
            .{ self.tls_key, "server.key" },
            .{ self.tls_cert, "server.crt" },
            .{ self.admin_password, ".geode_admin_password" },
            .{ self.audit_seed, audit_seed_file_name },
        };
        for (items) |it| {
            if (!it[0]) continue;
            w.print("{s}{s}", .{ if (first) "" else ", ", it[1] }) catch break;
            first = false;
        }
        return w.buffered();
    }
};

/// The excluded files present at the top level of a backup.
pub fn archiveKeyMaterial(entries: []const backup_input.Entry) KeyMaterial {
    var km: KeyMaterial = .{};
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.name, hmac_key_file_name)) km.hmac_key = true;
        if (std.mem.eql(u8, entry.name, "server.key")) km.tls_key = true;
        if (std.mem.eql(u8, entry.name, "server.crt")) km.tls_cert = true;
        if (std.mem.eql(u8, entry.name, ".geode_admin_password")) km.admin_password = true;
        if (std.mem.eql(u8, entry.name, lock_file_name)) km.lock = true;
        if (isExcludedNestedFile(std.fs.path.basename(entry.name))) km.audit_seed = true;
    }
    return km;
}

// CANARY: REQ=REQ-SONNY-6325-NO-FIXED-TMP; FEATURE="Secret File Hygiene"; ASPECT=BackupNeedsDataDir; STATUS=TESTED; TEST=tests/test_sonny6325_no_fixed_tmp_paths.zig; OWNER=security; UPDATED=2026-11-11
/// The data directory a backup archives: the store's data-directory override
/// (set by the server and the CLI), else GEODE_DATA_DIR. With neither it is
/// error.BackupDataDirUnknown. SONNY-6325: it used to fall back to /tmp,
/// so a backup archived every top-level entry of the shared temp directory.
/// Caller frees.
pub fn backupSourceDataDir(allocator: std.mem.Allocator) ![]u8 {
    if (graph_store.getDataDirOverride()) |ov| return allocator.dupe(u8, ov);
    if (getEnvVarOwned(allocator, "GEODE_DATA_DIR")) |dir| {
        if (dir.len > 0) return dir;
        allocator.free(dir);
    } else |_| {}
    log.err("backup refused: no data directory is configured (no --data-dir and no GEODE_DATA_DIR)", &.{});
    return error.BackupDataDirUnknown;
}

// CANARY: REQ=REQ-SONNY-6325-NO-FIXED-TMP; FEATURE="Secret File Hygiene"; ASPECT=PrivateTempDir; STATUS=TESTED; TEST=tests/test_sonny6325_no_fixed_tmp_paths.zig; OWNER=security; UPDATED=2026-11-11
/// SONNY-6325: create a private temporary directory
/// `<parent>/.<tag>-<random>`, mode 0700, exclusively (a name that exists is
/// never reused), and return its path (caller frees and removes it). `parent`
/// must be a real directory, not a symbolic link. Replaces fixed or
/// predictable temp paths such as S3 restore's /tmp/geode_s3_restore_<id>.
pub fn makePrivateTempDir(allocator: std.mem.Allocator, parent: []const u8, tag: []const u8) ![]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const pst = try std.Io.Dir.cwd().statFile(io, parent, .{ .follow_symlinks = false });
    if (pst.kind != .directory) return error.TempDirParentNotDirectory;
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        var rnd: [8]u8 = undefined;
        if (comptime builtin.os.tag == .linux) {
            _ = std.os.linux.getrandom(&rnd, rnd.len, 0);
        } else {
            std.c.arc4random_buf(&rnd, rnd.len);
        }
        const path = try std.fmt.allocPrint(allocator, "{s}/.{s}-{x:0>16}", .{ std.mem.trimEnd(u8, parent, "/"), tag, std.mem.readInt(u64, &rnd, .little) });
        std.Io.Dir.cwd().createDir(io, path, std.Io.File.Permissions.fromMode(0o700)) catch |err| {
            allocator.free(path);
            if (err == error.PathAlreadyExists and attempt < 8) continue;
            return err;
        };
        errdefer allocator.free(path);
        if (comptime builtin.os.tag == .linux) {
            // The umask may have narrowed 0700; a new directory of ours is set exactly.
            var zbuf: [std.fs.max_path_bytes]u8 = undefined;
            const z = try std.fmt.bufPrintZ(&zbuf, "{s}", .{path});
            if (std.os.linux.errno(std.os.linux.fchmodat(std.os.linux.AT.FDCWD, z, 0o700)) != .SUCCESS) return error.AccessDenied;
        }
        return path;
    }
}

pub const damaged_note = "this backup was made with --allow-damaged: some files of the store were damaged then and are in it as they were";

/// Backup header with payload length for GraphStore snapshots.
pub const BackupHeader = extern struct {
    magic: u32,
    version: u16,
    backup_type: BackupType,
    timestamp: i64,
    compression: CompressionType,
    encrypted: bool = false,
    // CANARY: REQ=REQ-AUDIT-BACKUP-DAMAGE-FLAG; FEATURE="Backup Restore"; ASPECT=DamageRecordedInHeader; STATUS=TESTED; TEST=tests/test_audit_backup_limits.zig; OWNER=storage; UPDATED=2026-12-24
    /// Not 0: damaged files were backed up as they were (`allow_damaged`).
    /// Always 0 in backups of older versions, which do not look at it either.
    damaged: u8 = 0,
    _padding: u8 = 0,
    payload_len: u64 = 0,
    checksum: u64 = 0,
};

/// Backup manager for managing database backups (GraphStore-only)
pub const BackupManager = struct {
    allocator: std.mem.Allocator,
    config: BackupConfig,
    backup_dir: []const u8,
    metadata_log: std.ArrayList(BackupMetadata),
    store: *graph_store.GraphStore,
    enc_key: [32]u8,
    /// The graphs that cannot be read, as the last backup copied them.
    damage: ?backup_damage.Report = null,

    pub fn damaged(self: *const BackupManager) []const DamagedGraph {
        return if (self.damage) |*d| d.graphs.items else &.{};
    }

    /// Initialize backup manager with directory and configuration
    pub fn init(
        allocator: std.mem.Allocator,
        backup_dir: []const u8,
        config: BackupConfig,
        store: *graph_store.GraphStore,
    ) !BackupManager {
        // Ensure backup directory exists
        std.Io.Dir.cwd().createDirPath(std.Io.Threaded.global_single_threaded.io(), backup_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };

        var enc_key: [32]u8 = [_]u8{0} ** 32;
        if (config.encryption) {
            if (getEnvVarOwned(allocator, "GEODE_TDE_KEY")) |raw| {
                defer allocator.free(raw);
                enc_key = try parseHexKey(raw);
            } else |err| {
                log.err("SECURITY: Backup encryption enabled but GEODE_TDE_KEY missing", &.{
                    Attr.string("error", @errorName(err)),
                });
                return error.MissingEncryptionKey;
            }
        }

        return .{
            .allocator = allocator,
            .config = config,
            .backup_dir = try allocator.dupe(u8, backup_dir),
            .metadata_log = .empty,
            .store = store,
            .enc_key = enc_key,
        };
    }

    /// Clean up backup manager resources
    pub fn deinit(self: *BackupManager) void {
        cb.secureZero(&self.enc_key);
        if (self.damage) |*d| d.deinit();
        self.metadata_log.deinit(self.allocator);
        self.allocator.free(self.backup_dir);
    }

    /// Create a full backup in this manager's backup directory
    /// (`full_<id>.backup`), register it in metadata.json and return its
    /// metadata.
    ///
    /// For a request: asked before it is made (the caller waited for the store)
    /// and again before it is registered; a refusal leaves no file.
    pub fn createFullBackup(self: *BackupManager) !BackupMetadata {
        request_check.testPause("backup-locked");
        try request_check.again();
        var own = try registry.reserve(self.allocator, self.backup_dir);
        defer own.deinit();
        const metadata = try self.writeFullBackup(own.path, own.id);
        request_check.testPause("backup-written");
        request_check.again() catch |err| {
            try own.drop();
            return err;
        };
        try own.list(metadata);
        return metadata;
    }

    /// Delete a registered backup whose request lost its access.
    pub fn discard(self: *BackupManager, backup_id: u64) !void {
        return registry.discard(self.allocator, self.backup_dir, backup_id);
    }

    // CANARY: REQ=REQ-SONNY-6323-LOCAL-BACKUP-ONCE; FEATURE="Local Directory Backup"; ASPECT=WrittenOnceAtOutput; STATUS=TESTED; TEST=tests/test_sonny6323_local_backup_written_once.zig; OWNER=storage; UPDATED=2026-11-12
    /// Write a full backup of the data directory to `path` and return its
    /// metadata. Nothing goes into this manager's backup directory or
    /// metadata.json: `geode backup create --local` writes its --output this
    /// way, once (SONNY-6323: it wrote full_<id>.backup and metadata.json
    /// beside --output and then copied the file). The file is written as a
    /// private temporary file beside `path` (0600, created exclusively),
    /// synced, and renamed onto `path`, so `path` never holds a partial
    /// backup.
    pub fn writeFullBackupFile(self: *BackupManager, path: []const u8) !BackupMetadata {
        return self.writeFullBackup(path, try registry.randomId());
    }

    // CANARY: REQ=REQ-AUDIT-BACKUP-MEMORY; FEATURE="Backup Restore"; ASPECT=MemoryIndependentOfStoreSize; STATUS=TESTED; TEST=tests/test_audit_backup_capture.zig; OWNER=storage; UPDATED=2026-12-23
    /// The data directory goes into an unnamed copy beside `path`, that is
    /// compressed and encrypted block by block into the temporary file, and
    /// that is synced and renamed onto `path`: memory does not depend on the
    /// store's size, and a failure leaves nothing. What a killed process left
    /// is removed by the next backup there (`removeLeftovers`).
    fn writeFullBackup(self: *BackupManager, path: []const u8, backup_id: u64) !BackupMetadata {
        return self.writeFullBackupInner(path, backup_id) catch |err| switch (err) {
            error.NoSpaceLeft, error.DiskQuota => {
                log.err("backup failed: the backup directory has no space left", &.{Attr.string("path", path)});
                return error.BackupNoSpace;
            },
            else => return err,
        };
    }

    fn writeFullBackupInner(self: *BackupManager, path: []const u8, backup_id: u64) !BackupMetadata {
        const io = std.Io.Threaded.global_single_threaded.io();
        const cwd = std.Io.Dir.cwd();
        const timestamp = compat_milliTimestamp();
        const compression = self.config.compression;
        if (compression != .none and compression != .gzip) {
            // GAP-0880: never a file that is labelled as what it is not.
            log.err("requested compression codec has no encoder", &.{
                Attr.string("requested", @tagName(compression)),
                Attr.string("supported", "none, gzip"),
            });
            return error.UnsupportedCompression;
        }

        // CANARY: REQ=REQ-AUDIT-BACKUP-NO-CHECKPOINT; FEATURE="Backup Restore"; ASPECT=NoCheckpoint; STATUS=TESTED; TEST=tests/test_audit_backup_limits.zig; OWNER=storage; UPDATED=2026-12-24
        // No checkpoint: it takes every graph's lock exclusively, for as long
        // as writing the graph takes. The logs are a part of the copy, and what
        // they hold is applied when the restored store starts, as after a crash.
        const data_dir = try backupSourceDataDir(self.allocator);
        defer self.allocator.free(data_dir);
        const dir = std.fs.path.dirname(path) orelse ".";
        removeLeftovers(self.allocator, dir);

        var capture = try Capture.init(self.allocator, data_dir, dir, isExcludedFromBackup);
        defer capture.deinit();
        try requireSpace(dir, try capture.dataBytes(), compression == .none);
        const adapter = graph_store.getGlobalAdapter();
        var check: ?PageCheck = if (adapter) |ad| try .init(self.allocator, ad.config) else null;
        defer if (check) |*c| c.deinit();
        if (check) |*c| capture.page_check = c;
        try captureDataDir(self.allocator, data_dir, &capture);

        var rnd: [8]u8 = undefined;
        compat_fillRandom(&rnd);
        const tmp = try std.fmt.allocPrint(self.allocator, "{s}/.{s}" ++ leftover_infix ++ "{x}", .{ dir, std.fs.path.basename(path), std.mem.readInt(u64, &rnd, .little) });
        defer self.allocator.free(tmp);
        // Locked: not a leftover while this runs.
        const file = try cwd.createFile(io, tmp, .{ .read = true, .exclusive = true, .lock = .exclusive, .permissions = backup_file_perms });
        var renamed = false;
        // error-policy: A — best-effort removal of our own partial file.
        defer if (!renamed) cwd.deleteFile(io, tmp) catch {};
        defer file.close(io);

        if (self.damage) |*d| d.deinit();
        self.damage = .init(self.allocator);
        const damage = &self.damage.?;
        if (adapter) |ad| try closedFilesDamage(self.allocator, ad, &capture, damage, tmp);

        var out = try backup_output.Output.init(self.allocator, file, @sizeOf(BackupHeader), if (self.config.encryption) self.enc_key else null);
        defer out.deinit();
        writeArchive(self.allocator, &capture, &out.interface, compression, if (check) |*c| c else null) catch |err|
            return if (err == error.WriteFailed) out.failure orelse err else err;
        const payload = try out.finish();

        if (check) |*c| try pagesDamage(self.allocator, adapter.?, c, damage);
        const header = BackupHeader{
            .magic = BACKUP_MAGIC,
            .version = BACKUP_VERSION,
            .backup_type = .full,
            .timestamp = timestamp,
            .compression = compression,
            .encrypted = self.config.encryption,
            .damaged = @intFromBool(damage.graphs.items.len > 0),
            .payload_len = payload.payload_len,
            .checksum = payload.checksum,
        };
        try file.writePositionalAll(io, std.mem.asBytes(&header), 0);
        // SONNY-6355
        try file.sync(io);

        for (damage.graphs.items) |g| for (g.files.items) |f| log.err("backup: a file of a graph is damaged", &.{
            Attr.string("graph", g.name),
            Attr.string("file", f.path),
            Attr.string("reason", f.what),
        });
        if (damage.graphs.items.len > 0 and !self.config.allow_damaged) return error.BackupStoreDamaged;

        try cwd.rename(tmp, cwd, path, io);
        renamed = true;
        syncDir(dir) catch |err| {
            log.err("the directory of a backup cannot be synced", &.{ Attr.string("dir", dir), Attr.string("error", @errorName(err)) });
            return error.BackupDirSyncFailed;
        };

        return BackupMetadata{
            .backup_id = backup_id,
            .timestamp = timestamp,
            .backup_type = .full,
            .size_bytes = @sizeOf(BackupHeader) + payload.payload_len,
            .compression = compression,
            .encrypted = self.config.encryption,
            .checksum = payload.checksum,
        };
    }

    /// Ingest an uploaded backup artifact (the complete bytes of a
    /// `full_*.backup` file: BackupHeader + payload) into this manager's
    /// backup_dir and register it durably in the metadata log so it becomes
    /// restorable (`restoreInto`, the server restore).
    ///
    /// Verification BEFORE anything is written (GAP-0880: no empty-file
    /// fake-success path):
    ///   - header magic / version / backup_type must match this engine
    ///   - header.payload_len must equal the actual payload byte count
    ///   - header.checksum must match a recomputed CRC32 of the payload
    ///   - if `expected_checksum` is provided (client-asserted, from the
    ///     original BackupResponse), it must match the header checksum
    // CANARY: REQ=REQ-BACKUP-UPLOAD-001; FEATURE="BackupUploadIngestion"; ASPECT=Storage; STATUS=TESTED; TEST=tests/test_gap0880_backup_upload.zig; OWNER=storage; UPDATED=2026-06-10
    pub fn ingestUploadedBackup(self: *BackupManager, file_bytes: []const u8, expected_checksum: ?u64) !BackupMetadata {
        if (file_bytes.len < @sizeOf(BackupHeader)) return error.InvalidBackupFile;

        const header = try decodeBackupHeader(file_bytes[0..@sizeOf(BackupHeader)]);

        const payload = file_bytes[@sizeOf(BackupHeader)..];
        if (header.payload_len != payload.len) return error.InvalidBackupFile;
        if (computeChecksum(payload) != header.checksum) return error.BackupChecksumMismatch;
        if (expected_checksum) |expected| {
            if (expected != header.checksum) return error.BackupChecksumMismatch;
        }

        try request_check.again();

        var own = try registry.reserve(self.allocator, self.backup_dir);
        defer own.deinit();

        const io_ub = std.Io.Threaded.global_single_threaded.io();
        const file = try std.Io.Dir.cwd().openFile(io_ub, own.path, .{ .mode = .write_only });
        defer file.close(io_ub);
        try file.writeStreamingAll(io_ub, file_bytes);
        try file.sync(io_ub);
        request_check.testPause("upload-written");
        request_check.again() catch |err| {
            try own.drop();
            return err;
        };

        const metadata = BackupMetadata{
            .backup_id = own.id,
            .timestamp = header.timestamp,
            .backup_type = header.backup_type,
            .size_bytes = file_bytes.len,
            .compression = header.compression,
            .encrypted = header.encrypted,
            .checksum = header.checksum,
        };
        try own.list(metadata);
        return metadata;
    }

    // CANARY: REQ=REQ-SONNY-6300-STAGED-RESTORE-ONLY; FEATURE="Backup Restore"; ASPECT=ManagerRestoreIsStaged; STATUS=TESTED; TEST=tests/test_sonny6300_staged_restore_paths.zig; OWNER=storage; UPDATED=2026-11-12
    /// Restore the newest full backup in this manager's backup directory
    /// taken at or before `target_time` (epoch ms) into `target_dir`, which
    /// must not exist or be empty (`restoreBackupInto`: staged, verified,
    /// renamed into place). SONNY-6300: this replaced restoreToPointInTime,
    /// which wrote the backup over whatever directory it was given, the live
    /// data directory included, and then reopened the process-global adapter
    /// there (whose shutdown checkpoint wrote the old in-memory state back
    /// over the restore). A running store is never restored over.
    pub fn restoreInto(self: *BackupManager, target_dir: []const u8, target_time: i64, opts: RestoreOptions) !SideRestore {
        var o = opts;
        if (o.enc_key == null and self.config.encryption) o.enc_key = self.enc_key;
        var passed_over: PassedOver = .empty;
        defer passed_over.deinit(self.allocator);
        return restoreNewest(self.allocator, &.{self.backup_dir}, target_time, .{ .at = target_dir }, o, &passed_over);
    }

    /// Load metadata log from disk.
    pub fn loadMetadata(self: *BackupManager) ![]BackupMetadata {
        const io = std.Io.Threaded.global_single_threaded.io();
        var dir = try std.Io.Dir.cwd().openDir(io, self.backup_dir, .{});
        defer dir.close(io);
        const parsed = registry.read(self.allocator, dir) catch |err| switch (err) {
            error.FileNotFound => return self.metadata_log.items,
            else => return err,
        };
        defer parsed.deinit();
        self.metadata_log.clearRetainingCapacity();
        try self.metadata_log.appendSlice(self.allocator, parsed.value);
        return self.metadata_log.items;
    }
};

/// The remote `geode backup create` names its own, which nothing locks, `.tmp-`.
const leftover_infix = ".partial-";
/// A directory beside the temporary file of this name, gone before that is.
const leftover_dir_suffix = ".d";

/// Removes the temporary files of backups to `dir` whose process was killed:
/// each holds a lock on its own for as long as it runs. Best effort.
pub fn removeLeftovers(allocator: std.mem.Allocator, dir: []const u8) void {
    sweepLeftovers(allocator, dir) catch |err| log.warn("cannot look for the temporary files of killed backups", &.{
        Attr.string("dir", dir),
        Attr.string("error", @errorName(err)),
    });
}

fn sweepLeftovers(allocator: std.mem.Allocator, path: []const u8) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| return if (err == error.FileNotFound) {} else err;
    defer dir.close(io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| allocator.free(n);
        names.deinit(allocator);
    }
    var dirs: std.ArrayList([]u8) = .empty;
    defer {
        for (dirs.items) |n| allocator.free(n);
        dirs.deinit(allocator);
    }
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        const list = switch (e.kind) {
            .file => &names,
            .directory => if (std.mem.endsWith(u8, e.name, leftover_dir_suffix)) &dirs else continue,
            else => continue,
        };
        const reserved = e.kind == .file and isBackupName(e.name);
        if (!reserved and !isLeftoverName(if (e.kind == .file) e.name else e.name[0 .. e.name.len - leftover_dir_suffix.len])) continue;
        try list.ensureUnusedCapacity(allocator, 1);
        list.appendAssumeCapacity(try allocator.dupe(u8, e.name));
    }
    for (names.items) |name| {
        const file = dir.openFile(io, name, .{ .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
            error.WouldBlock, error.FileNotFound => continue,
            else => return err,
        };
        defer file.close(io);
        // Made this second: its maker may not have locked it yet.
        const st = try file.stat(io);
        const age = std.Io.Clock.real.now(io).nanoseconds - st.ctime.nanoseconds;
        if (age >= 0 and age < std.time.ns_per_s) continue;
        // A name reserved by a backup that was killed, or still runs and then
        // writes over it (`backup_registry.reserve`).
        if (isBackupName(name) and (st.size > 0 or age < std.time.ns_per_day)) continue;
        try dir.deleteFile(io, name);
        log.info("removed the temporary file of a killed backup", &.{Attr.string("file", name)});
    }
    for (dirs.items) |name| {
        // A running backup has the file.
        if (dir.access(io, name[0 .. name.len - leftover_dir_suffix.len], .{})) |_| continue else |err| if (err != error.FileNotFound) return err;
        try dir.deleteTree(io, name);
    }
}

fn isBackupName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "full_") and std.mem.endsWith(u8, name, ".backup");
}

/// `.<name>.partial-<hex>`
fn isLeftoverName(name: []const u8) bool {
    if (name.len == 0 or name[0] != '.') return false;
    const at = std.mem.lastIndexOf(u8, name, leftover_infix) orelse return false;
    const tail = name[at + leftover_infix.len ..];
    if (tail.len == 0 or tail.len > 16) return false;
    for (tail) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// Room in `dir` for the copy of `data` bytes, and, uncompressed, for the
/// backup too. A compressed one's size is not known before.
fn requireSpace(dir: []const u8, data: u64, uncompressed: bool) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var d = try std.Io.Dir.cwd().openDir(io, dir, .{});
    defer d.close(io);
    const free = backup_output.freeSpace(d) orelse return;
    const needed = if (uncompressed) data *| 2 else data;
    if (needed <= free) return;
    log.err("backup refused: not enough free space in the backup directory", &.{
        Attr.string("dir", dir),
        Attr.uint("needed_bytes", needed),
        Attr.uint("free_bytes", free),
    });
    return error.BackupNoSpace;
}

fn writeArchive(allocator: std.mem.Allocator, capture: *Capture, w: *std.Io.Writer, compression: CompressionType, check: ?*PageCheck) !void {
    if (compression == .none) return capture.writeTo(w, check);
    // CANARY: REQ=REQ-BACKUP-COMPRESS-001; FEATURE="BackupGzipCompression"; ASPECT=Storage; STATUS=TESTED; TEST=tests/test_gap0880_backup_upload.zig; OWNER=storage; UPDATED=2026-12-23
    const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window);
    const compress = try allocator.create(std.compress.flate.Compress);
    defer allocator.destroy(compress);
    compress.* = try .init(w, window, .gzip, .default);
    try capture.writeTo(&compress.writer, check);
    try compress.finish();
}

pub const DamagedGraph = backup_damage.Graph;

/// The files not made of pages of every graph in `capture`, each taken out of
/// it into a directory beside the backup's temporary file `tmp`.
fn closedFilesDamage(allocator: std.mem.Allocator, adapter: *geode.graph_storage_adapter.StorageAdapter, capture: *Capture, damage: *backup_damage.Report, tmp: []const u8) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    const work = try std.fmt.allocPrint(allocator, "{s}" ++ leftover_dir_suffix, .{tmp});
    defer allocator.free(work);
    const perms: std.Io.File.Permissions = if (comptime builtin.os.tag == .windows) .default_dir else .fromMode(0o700);
    try std.Io.Dir.cwd().createDir(io, work, perms);
    // error-policy: A — best-effort removal of our own directory.
    defer std.Io.Dir.cwd().deleteTree(io, work) catch {};
    const names = try adapter.registeredGraphNames(allocator);
    defer {
        for (names) |n| allocator.free(n);
        allocator.free(names);
    }
    for (names) |name| {
        const uuid = adapter.registeredGraphUuid(name) orelse continue;
        if (!try hasFiles(allocator, capture, uuid)) continue;
        try damage.addClosed(allocator, capture, adapter, name, uuid, work);
    }
}

/// Dropped since the copy was made, or made since, if not.
fn hasFiles(allocator: std.mem.Allocator, capture: *const Capture, uuid: [16]u8) !bool {
    const dir = try std.fmt.allocPrint(allocator, "{s}/", .{&std.fmt.bytesToHex(uuid, .lower)});
    defer allocator.free(dir);
    for (capture.copies.keys()) |name| if (std.mem.startsWith(u8, name, dir)) return true;
    return false;
}

fn pagesDamage(allocator: std.mem.Allocator, adapter: *geode.graph_storage_adapter.StorageAdapter, check: *const PageCheck, damage: *backup_damage.Report) !void {
    const names = try adapter.registeredGraphNames(allocator);
    defer {
        for (names) |n| allocator.free(n);
        allocator.free(names);
    }
    for (names) |name| try damage.addPages(name, adapter.registeredGraphUuid(name) orelse continue, check);
}

pub const max_hold_env = "GEODE_BACKUP_MAX_HOLD_MS";

/// How long a backup may hold writers off while it copies what changed last.
fn maxHoldNs() !u64 {
    const raw = std.c.getenv(max_hold_env) orelse return 5 * std.time.ns_per_s;
    // error-policy: A — not a number: refused below, as 0 is.
    const ms = std.fmt.parseInt(u64, std.mem.span(raw), 10) catch 0;
    if (ms > 0) return ms *| std.time.ns_per_ms;
    log.err("backup refused: the longest pause for writes is not a positive number of milliseconds", &.{Attr.string("variable", max_hold_env)});
    return error.InvalidBackupMaxHold;
}

/// Copy the data directory as it is
/// at one moment, a running server's too: files are copied while it works, then
/// every writer is held off (`geode.store_hold`) while the ones that changed
/// meanwhile are copied again (`backup_capture`).
// CANARY: REQ=REQ-BACKUP-PER-GRAPH-001; FEATURE="PerGraphBackup"; ASPECT=Storage; STATUS=TESTED; OWNER=storage; UPDATED=2026-12-22
pub fn captureDataDir(allocator: std.mem.Allocator, data_dir: []const u8, capture: *Capture) !void {
    if (graph_store.getGlobalAdapter()) |adapter| {
        const max_hold = try maxHoldNs();
        capture.key = adapter.config.encryption_key;
        var stall: geode.store_hold.Stall = .{};
        const logs = try allocator.create(geode.retired_logs.Collector);
        defer allocator.destroy(logs);
        logs.* = .{};
        logs.start();
        defer logs.stop();
        capture.logs = logs;
        defer capture.logs = null;
        for (0..max_captures) |again| {
            if (captureOnce(allocator, data_dir, capture, adapter, max_hold, &stall)) break else |err| {
                if (err != error.BackupShardNotCovered) return err;
                // Its files were written by something else than a checkpoint, or
                // its checkpoints came faster than their logs were read.
                if (again + 1 == max_captures) {
                    log.err("backup failed: a store file was changed again and again while it was copied, and not all of its changes are known; try again when less is written", &.{Attr.string("file", capture.not_covered orelse "")});
                    return error.BackupStoreBusy;
                }
                capture.writers_held = false;
            }
        }
        log.info("backup: the data directory is copied", &.{
            Attr.uint("writes_held_ms", stall.total_ns / std.time.ns_per_ms),
            Attr.uint("longest_hold_ms", stall.longest_ns / std.time.ns_per_ms),
            Attr.uint("holds", stall.holds),
            Attr.uint("held_bytes_read", capture.held_bytes),
        });
    } else try capture.settle();
}

const max_captures = 5;

fn captureOnce(allocator: std.mem.Allocator, data_dir: []const u8, capture: *Capture, adapter: *geode.graph_storage_adapter.StorageAdapter, max_hold: u64, stall: *geode.store_hold.Stall) !void {
    const StoreHold = geode.store_hold.StoreHold;
    var left: u64 = std.math.maxInt(u64);
    var held: ?StoreHold = null;
    defer if (held) |*h| h.release();
    for (0..backup_capture.max_passes_before_hold + 1) |i| {
        // No write is in progress while everything is held.
        held = StoreHold.acquireCounted(allocator, adapter, stall) catch |err| return storeBusy(err);
        try capture.mark();
        const pending = capture.pendingBytes();
        // Writes that come faster than they are copied: more passes do not help.
        const enough: u64 = if (pending >= left) backup_capture.large_change else backup_capture.small_change;
        if (i == backup_capture.max_passes_before_hold or (i > 0 and pending <= enough)) break;
        left = pending;
        held.?.release();
        held = null;
        _ = try capture.pass();
    }
    const hold = &held.?;
    capture.hold_ends = hold.since_ns.? +| max_hold;
    try capture.noteOpen(adapter);
    capture.settle() catch |err| {
        if (err == error.BackupHoldTooLong) log.err("backup failed: too much changed while it copied the data directory; writes were held off up to the limit and go on", &.{
            Attr.uint("limit_ms", max_hold / std.time.ns_per_ms),
            Attr.uint("held_bytes_read", capture.held_bytes),
            Attr.string("limit_set_by", max_hold_env),
        });
        return err;
    };
    // No CREATE or DROP GRAPH is running now, so this is the store's state.
    try requireGraphsAgree(allocator, data_dir, adapter, null);
    if (!hold.intact()) {
        log.err("backup refused: this cluster member ran out of memory while it held committed writes back; try again", &.{});
        return error.BackupStoreBusy;
    }
}

fn storeBusy(err: anyerror) anyerror {
    if (err == error.BackupStoreBusy) log.err("backup refused: statements kept the store busy for the whole wait; try again when the longest of them has ended", &.{});
    return err;
}

// CANARY: REQ=REQ-AUDIT-RESTORE-GRAPHS-AGREE; FEATURE="Backup Restore"; ASPECT=RegistryCatalogDirectories; STATUS=TESTED; TEST=tests/test_audit_backup_consistency.zig; OWNER=storage; UPDATED=2026-12-22
/// The schema catalog in `dir` lists no graph that the graph registry
/// (`adapter`'s, open on `dir`) does not have, and every graph in the registry
/// has a directory of its own. Otherwise error.GraphsDisagree, with the graph
/// in the log: statements on it would fail. A directory no registry entry
/// names is not an error (a graph dropped or half made).
///
/// The registry's id is the one that finds a graph's files. A catalog that has
/// another one is only warned about: a cluster member that installed a Raft
/// snapshot has the leader's ids in its registry and may have its own in the
/// catalog, and serves the graph. The id of such a graph is added to `older` when the store
/// is not such a member's. An id the registry gives another graph is refused:
/// one of the two names is wrong.
fn requireGraphsAgree(allocator: std.mem.Allocator, dir: []const u8, adapter: *geode.graph_storage_adapter.StorageAdapter, older: ?*std.ArrayList([16]u8)) !void {
    const Catalog = geode.catalog.Catalog;
    const listed = try Catalog.readListedGraphs(allocator, dir);
    defer Catalog.freeListedGraphs(allocator, listed);
    const names = try adapter.registeredGraphNames(allocator);
    defer {
        for (names) |n| allocator.free(n);
        allocator.free(names);
    }
    for (listed) |g| {
        const uuid = adapter.registeredGraphUuid(g.name) orelse {
            // Made by its first use.
            if (std.mem.eql(u8, g.name, graph_store.DEFAULT_GRAPH_NAME)) continue;
            return graphsDisagree(g.name, "the schema catalog lists it and the graph registry does not", remove_leftovers);
        };
        if (std.mem.eql(u8, &uuid, &g.uuid)) continue;
        for (names) |name| {
            const other = adapter.registeredGraphUuid(name) orelse continue;
            if (std.mem.eql(u8, &other, &g.uuid)) return graphsDisagree(g.name, "the schema catalog has it under the id the graph registry gives another graph", restore_an_older_backup);
        }
        log.warn("the schema catalog and the graph registry have different ids for a graph; the registry's is the one used", &.{Attr.string("graph", g.name)});
        if (older) |o| if (!try installedSnapshot(allocator, dir)) try o.append(allocator, uuid);
    }
    const io = std.Io.Threaded.global_single_threaded.io();
    for (names, 0..) |name, i| {
        const uuid = adapter.registeredGraphUuid(name) orelse continue;
        for (names[0..i]) |before| {
            const other = adapter.registeredGraphUuid(before) orelse continue;
            if (std.mem.eql(u8, &other, &uuid)) return graphsDisagree(name, "the graph registry lists it and another graph under one id", restore_an_older_backup);
        }
        const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, std.fmt.bytesToHex(uuid, .lower) });
        defer allocator.free(path);
        std.Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return graphsDisagree(name, "the graph registry lists it and its directory is missing", remove_leftovers),
            else => return err,
        };
    }
}

/// Whether the store in `dir` was a cluster member that installed a Raft
/// snapshot, or took one.
fn installedSnapshot(allocator: std.mem.Allocator, dir: []const u8) !bool {
    const path = try std.fs.path.join(allocator, &.{ dir, raft_index_file_name });
    defer allocator.free(path);
    std.Io.Dir.cwd().access(std.Io.Threaded.global_single_threaded.io(), path, .{}) catch |err| return if (err == error.FileNotFound) false else err;
    return true;
}

const raft_index_file_name = "raft_store.index";

/// So that a rename in it survives a power loss.
fn syncDir(path: []const u8) !void {
    if (comptime builtin.os.tag != .linux) return;
    const io = std.Io.Threaded.global_single_threaded.io();
    // An O_PATH descriptor, without `.iterate`, cannot be synced.
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    if (std.os.linux.errno(std.os.linux.fsync(dir.handle)) != .SUCCESS) return error.SyncFailed;
}

const remove_leftovers = "it has no data left: DROP GRAPH, on the store it was backed up from, removes the rest of it";
const restore_an_older_backup = "drop nothing: restore a backup from before the graphs were mixed up";

fn graphsDisagree(name: []const u8, what: []const u8, todo: []const u8) error{GraphsDisagree} {
    log.err("the graphs of the data directory do not agree", &.{
        Attr.string("graph", name),
        Attr.string("reason", what),
        Attr.string("what_to_do", todo),
    });
    return error.GraphsDisagree;
}

/// A backup file read from disk and verified: its header, and the GEODBAK1
/// archive it carries (decrypted and decompressed, structure and entry names
/// checked). `archive` is owned.
pub const DecodedBackup = struct {
    header: BackupHeader,
    archive: []u8,
    stats: ArchiveStats,

    pub fn deinit(self: *DecodedBackup, allocator: std.mem.Allocator) void {
        allocator.free(self.archive);
        self.* = undefined;
    }
};

/// Number of files and data bytes in a GEODBAK1 archive.
pub const ArchiveStats = graph_archive.ArchiveStats;

// CANARY: REQ=REQ-BACKUP-HEADER-001; FEATURE="Backup Restore"; ASPECT=RangeCheckedHeaderDecode; STATUS=TESTED; TEST=tests/test_sonny6289_backup_cleanup_info.zig; OWNER=storage; UPDATED=2026-11-11
/// Decode a backup header from its raw bytes, checking every field before
/// it is typed: magic and version, and the enum and bool fields in range (a
/// damaged header must never put an out-of-range value into an enum or a
/// bool, which is illegal behaviour and crashed `backup info` and `backup
/// list`, SONNY-6289). The one header decode for restore, upload, info,
/// list and cleanup.
pub fn decodeBackupHeader(header_buf: *const [@sizeOf(BackupHeader)]u8) !BackupHeader {
    const endian = builtin.cpu.arch.endian();
    if (std.mem.readInt(u32, header_buf[@offsetOf(BackupHeader, "magic")..][0..4], endian) != BACKUP_MAGIC) return error.InvalidBackupFile;
    if (std.mem.readInt(u16, header_buf[@offsetOf(BackupHeader, "version")..][0..2], endian) != BACKUP_VERSION) return error.InvalidBackupFile;
    if (header_buf[@offsetOf(BackupHeader, "encrypted")] > 1) return error.InvalidBackupFile;
    const raw_compression = std.mem.readInt(u32, header_buf[@offsetOf(BackupHeader, "compression")..][0..4], endian);
    if (std.enums.fromInt(CompressionType, raw_compression) == null) return error.InvalidBackupFile;
    const raw_type = std.mem.readInt(u32, header_buf[@offsetOf(BackupHeader, "backup_type")..][0..4], endian);
    if (std.enums.fromInt(BackupType, raw_type) == null) return error.InvalidBackupFile;
    return @bitCast(header_buf.*);
}

/// A backup file's decoded header and its size on disk.
pub const BackupFileHeader = struct {
    header: BackupHeader,
    file_size: u64,
};

/// Read and decode only the header of the backup file `sub_path` in `dir`
/// (`decodeBackupHeader`), and check the payload it declares fits in the
/// file. Reads 48 bytes; no checksum, decryption or archive check (that is
/// `readBackupFile`). With `follow_symlinks = false` a symbolic link is
/// refused, never followed.
pub fn readBackupHeaderAt(dir: std.Io.Dir, sub_path: []const u8, follow_symlinks: bool) !BackupFileHeader {
    const io = std.Io.Threaded.global_single_threaded.io();
    const file = dir.openFile(io, sub_path, .{ .mode = .read_only, .follow_symlinks = follow_symlinks }) catch |err| switch (err) {
        error.FileNotFound => return error.BackupFileNotFound,
        else => return err,
    };
    defer file.close(io);
    const st = try file.stat(io);
    if (st.kind != .file) return error.InvalidBackupFile;
    var header_buf: [@sizeOf(BackupHeader)]u8 = undefined;
    const n = try file.readPositionalAll(io, &header_buf, 0);
    if (n != header_buf.len) return error.InvalidBackupFile;
    const header = try decodeBackupHeader(&header_buf);
    if (header.payload_len > st.size -| header_buf.len) return error.InvalidBackupFile;
    return .{ .header = header, .file_size = st.size };
}

/// `readBackupHeaderAt` for a path relative to the working directory.
pub fn readBackupHeader(path: []const u8) !BackupFileHeader {
    return readBackupHeaderAt(std.Io.Dir.cwd(), path, true);
}

/// A backup file whose content was read once and is sound; what it holds is
/// read from the file again when it is written out (`backup_input`).
pub const OpenedBackup = struct {
    header: BackupHeader,
    content: backup_input.Backup,

    pub fn deinit(self: *OpenedBackup) void {
        self.content.deinit();
        self.* = undefined;
    }

    pub fn stats(self: *const OpenedBackup) ArchiveStats {
        return self.content.stats;
    }
};

/// Open and verify the backup file at `path`: header magic, version and
/// type, payload length, CRC32, decryption, decompression, and the archive
/// structure and entry names. Nothing is written. `enc_key` decrypts an
/// encrypted payload; when null, the key comes from GEODE_TDE_KEY (never
/// logged). The one decode path for the server restore and `geode restore`.
///
/// It may unpack to what the file system of `target_dir` has room for twice
/// (the restore and the copy that is checked), or to
/// GEODE_BACKUP_MAX_UNPACKED_BYTES if that is less. The memory it takes does
/// not depend on it.
// CANARY: REQ=REQ-BACKUP-RESTORE-002; FEATURE="Backup Restore"; ASPECT=SharedBackupDecode; STATUS=TESTED; TEST=tests/test_audit_backup_limits.zig; OWNER=storage; UPDATED=2026-12-23
pub fn openBackupFile(allocator: std.mem.Allocator, path: []const u8, enc_key: ?[32]u8, target_dir: []const u8) !OpenedBackup {
    return openWithin(allocator, path, enc_key, .{
        .unpacked = try maxUnpackedBytes() orelse std.math.maxInt(u64),
        .room = if (roomFor(target_dir)) |room| room / 2 else null,
        .memory = memory_limit.available() / 2,
    });
}

/// Bytes free where `target_dir` is to be; null if that is not known.
fn roomFor(target_dir: []const u8) ?u64 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const parent = std.fs.path.dirname(std.mem.trimEnd(u8, target_dir, "/")) orelse ".";
    // Its absence is `stageRestore`'s to report.
    var dir = std.Io.Dir.cwd().openDir(io, parent, .{}) catch return null;
    defer dir.close(io);
    return backup_output.freeSpace(dir);
}

fn openWithin(allocator: std.mem.Allocator, path: []const u8, enc_key: ?[32]u8, limits: backup_input.Limits) !OpenedBackup {
    const io = std.Io.Threaded.global_single_threaded.io();
    const file = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only }) catch |err| switch (err) {
        error.FileNotFound => return error.BackupFileNotFound,
        else => return err,
    };
    const header, const payload = payload: {
        errdefer file.close(io);
        var header_buf: [@sizeOf(BackupHeader)]u8 = undefined;
        if (try file.readPositionalAll(io, &header_buf, 0) != header_buf.len) return error.InvalidBackupFile;
        const header = try decodeBackupHeader(&header_buf);
        if (header.payload_len > (try file.stat(io)).size -| header_buf.len) return error.InvalidBackupFile;
        const compression: backup_input.Compression = switch (header.compression) {
            .none => .none,
            .gzip => .gzip,
            // Read only: no encoder for it exists in this toolchain, but a
            // backup that honestly records it is restored.
            .zstd => .zstd,
            .lz4 => return error.UnsupportedCompression,
        };
        const key: ?[32]u8 = if (!header.encrypted) null else enc_key orelse key: {
            const raw = getEnvVarOwned(allocator, "GEODE_TDE_KEY") catch return error.MissingEncryptionKey;
            defer allocator.free(raw);
            break :key try parseHexKey(raw);
        };
        break :payload .{ header, backup_input.Payload{
            .file = file,
            .start = header_buf.len,
            .len = header.payload_len,
            .checksum = header.checksum,
            .key = key,
            .compression = compression,
        } };
    };
    const content = backup_input.Backup.open(allocator, payload, limits) catch |err| {
        switch (err) {
            error.BackupUnpackedTooLarge => log.err("the backup unpacks to more than it records, or than is allowed; it is refused", &.{
                Attr.uint("limit_bytes", limits.unpacked),
                Attr.string("raise_with", max_unpacked_env),
            }),
            error.RestoreNoSpace => log.err("the backup unpacks to more than there is room for: a restore needs its size twice, once for the copy that is checked", &.{
                Attr.uint("room_bytes", limits.room orelse 0),
            }),
            error.UnsafeArchiveEntryName => log.err("backup archive entry name is not a safe relative path; restore refused", &.{}),
            else => {},
        }
        return err;
    };
    return .{ .header = header, .content = content };
}

/// `openBackupFile`, and the whole unpacked archive in memory: at most half of
/// what this process may use, or GEODE_BACKUP_MAX_UNPACKED_BYTES. For a small
/// backup that is looked into; a restore does not need it.
pub fn readBackupFile(allocator: std.mem.Allocator, path: []const u8, enc_key: ?[32]u8) !DecodedBackup {
    const memory = memory_limit.available() / 2;
    var opened = try openWithin(allocator, path, enc_key, .{
        .unpacked = try maxUnpackedBytes() orelse memory,
        .memory = memory,
    });
    defer opened.deinit();
    const archive = try allocator.alloc(u8, std.math.cast(usize, opened.content.unpacked) orelse return error.OutOfMemory);
    errdefer allocator.free(archive);
    try opened.content.readAll(archive);
    return .{ .header = opened.header, .archive = archive, .stats = opened.stats() };
}

/// A restore written into a private staging directory next to the target,
/// verified file by file against the archive. `commit` renames it onto the
/// target (absent or empty); `discard` deletes it. Nothing appears at the
/// target path until `commit`, so a failed restore leaves no store there.
pub const StagedRestore = struct {
    allocator: std.mem.Allocator,
    staging_dir: []u8,
    target_dir: []u8,
    stats: ArchiveStats,
    committed: bool = false,
    /// Sync calls made to put the restore on disk (SONNY-6956: one per file
    /// and directory, after the writes, on several threads, on Linux).
    syncs: u32 = 0,

    /// Rename the staging directory onto the target, then sync the parent
    /// directory so the rename itself is durable.
    pub fn commit(self: *StagedRestore) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        std.Io.Dir.cwd().rename(self.staging_dir, std.Io.Dir.cwd(), self.target_dir, io) catch |err| switch (err) {
            error.DirNotEmpty => return error.RestoreTargetNotEmpty,
            else => return err,
        };
        self.committed = true;
        if (comptime builtin.os.tag == .linux) {
            const parent = std.fs.path.dirname(self.target_dir) orelse ".";
            var d = try std.Io.Dir.cwd().openDir(io, parent, .{ .iterate = true });
            defer d.close(io);
            if (std.os.linux.errno(std.os.linux.fsync(d.handle)) != .SUCCESS) return error.RestoreSyncFailed;
            self.syncs += 1;
        }
    }

    /// Deletes the staging directory unless committed, and frees.
    pub fn deinit(self: *StagedRestore) void {
        if (!self.committed) {
            // error-policy: A — best-effort removal of our own staging dir;
            // the caller already reports the restore as failed.
            std.Io.Dir.cwd().deleteTree(std.Io.Threaded.global_single_threaded.io(), self.staging_dir) catch {};
        }
        self.allocator.free(self.staging_dir);
        self.allocator.free(self.target_dir);
        self.* = undefined;
    }
};

/// Write `backup` into a fresh mode-0700 staging
/// directory beside `target_dir` and verify it. `target_dir` must not exist
/// or be an empty directory (error.RestoreTargetNotEmpty otherwise); its
/// parent must exist. Never merges into or overwrites an existing store.
// CANARY: REQ=REQ-BACKUP-RESTORE-002; FEATURE="Backup Restore"; ASPECT=StagedRestoreIntoEmptyTarget; STATUS=TESTED; TEST=tests/test_sonny6280_cli_restore_writes_data.zig; OWNER=storage; UPDATED=2026-11-11
pub fn stageRestore(allocator: std.mem.Allocator, backup: *const OpenedBackup, target_dir: []const u8) !StagedRestore {
    const io = std.Io.Threaded.global_single_threaded.io();
    const target = std.mem.trimEnd(u8, target_dir, "/");
    if (target.len == 0) return error.InvalidRestoreTarget;

    if (std.Io.Dir.cwd().openDir(io, target, .{ .iterate = true })) |dir_const| {
        var dir = dir_const;
        defer dir.close(io);
        var dir_it = dir.iterate();
        if (try dir_it.next(io) != null) return error.RestoreTargetNotEmpty;
    } else |err| switch (err) {
        error.FileNotFound => {},
        error.NotDir => return error.RestoreTargetNotEmpty,
        else => return err,
    }

    var rnd: [8]u8 = undefined;
    compat_fillRandom(&rnd);
    const staging = try std.fmt.allocPrint(allocator, "{s}.restore-{x}", .{ target, std.mem.readInt(u64, &rnd, .little) });
    errdefer allocator.free(staging);
    const target_owned = try allocator.dupe(u8, target);
    errdefer allocator.free(target_owned);

    const dir_perms: std.Io.File.Permissions = if (comptime builtin.os.tag == .windows) .default_dir else std.Io.File.Permissions.fromMode(0o700);
    try std.Io.Dir.cwd().createDir(io, staging, dir_perms);
    // error-policy: A — best-effort removal of our own staging dir on failure.
    errdefer std.Io.Dir.cwd().deleteTree(io, staging) catch {};

    // SONNY-6300, SONNY-6956: on disk before this returns, every file and
    // directory synced once after all are written. Files are created 0600: the
    // archive keeps no modes, and one written before SONNY-6299 holds key
    // material.
    const syncs = try backup.content.extract(staging, true);
    try backup.content.verify(staging);

    return .{ .allocator = allocator, .staging_dir = staging, .target_dir = target_owned, .stats = backup.stats(), .syncs = syncs };
}

// CANARY: REQ=REQ-SONNY-6348-READONLY-RESTORE-CHECKS; FEATURE="Backup Restore"; ASPECT=ChecksOnThrowawayCopy; STATUS=TESTED; TEST=tests/test_sonny6348_readonly_restore_checks_registry.zig; OWNER=storage; UPDATED=2026-11-12
/// A throwaway copy of an archive for the checks that open a restored store
/// (graph counts, the auth-chain verifier). SONNY-6348: opening a store
/// writes to it — WAL replay checkpoints, manifests, store files, and on
/// __geode_security a new audit key epoch (a new seed and public key file
/// and a KEY_EPOCH record) — and the storage engine has no read-only open.
/// Those checks ran on the staged copy, so the directory a restore committed
/// was no longer the backup and its audit epoch had been started by the
/// check. They now run here, and the staged copy that is committed is never
/// opened. Not synced; `deinit` deletes it. It costs the archive's size again
/// in disk space while the restore runs.
pub const ProbeCopy = struct {
    allocator: std.mem.Allocator,
    dir: []u8,

    pub fn deinit(self: *ProbeCopy) void {
        // error-policy: A — best-effort removal of our own throwaway copy.
        std.Io.Dir.cwd().deleteTree(std.Io.Threaded.global_single_threaded.io(), self.dir) catch {};
        self.allocator.free(self.dir);
        self.* = undefined;
    }
};

/// Write `backup` into a new mode-0700 directory `<target_dir>.probe-<random>`
/// beside the restore target (`ProbeCopy`).
pub fn writeProbeCopy(allocator: std.mem.Allocator, backup: *const OpenedBackup, target_dir: []const u8) !ProbeCopy {
    const io = std.Io.Threaded.global_single_threaded.io();
    const target = std.mem.trimEnd(u8, target_dir, "/");
    var rnd: [8]u8 = undefined;
    compat_fillRandom(&rnd);
    const dir = try std.fmt.allocPrint(allocator, "{s}.probe-{x}", .{ target, std.mem.readInt(u64, &rnd, .little) });
    errdefer allocator.free(dir);
    const dir_perms: std.Io.File.Permissions = if (comptime builtin.os.tag == .windows) .default_dir else std.Io.File.Permissions.fromMode(0o700);
    try std.Io.Dir.cwd().createDir(io, dir, dir_perms);
    // error-policy: A — best-effort removal of our own throwaway copy on failure.
    errdefer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    _ = try backup.content.extract(dir, false);
    return .{ .allocator = allocator, .dir = dir };
}

/// Node and edge count of one graph in a restored store.
pub const RestoredGraph = struct {
    name: []u8,
    nodes: u64,
    edges: u64,
    /// Its pages that cannot be read: what they held is lost.
    damaged_pages: u64 = 0,
    /// Why the storage engine refuses to open it; the counts are then 0.
    refused: ?anyerror = null,
    /// The schema catalog knows another graph of this name, so it is from
    /// before this one was made.
    older_catalog: bool = false,

    pub fn isDamaged(self: RestoredGraph) bool {
        return self.damaged_pages > 0 or self.refused != null;
    }

    /// `graph 'g': 3 nodes, 2 edges`, or that it is damaged and how.
    pub fn format(self: RestoredGraph, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.refused) |err|
            try w.print("graph '{s}' is damaged and cannot be opened ({t})", .{ self.name, err })
        else if (self.damaged_pages > 0)
            try w.print("graph '{s}' is damaged: {d} of its pages cannot be read ({d} nodes, {d} edges)", .{ self.name, self.damaged_pages, self.nodes, self.edges })
        else
            try w.print("graph '{s}': {d} nodes, {d} edges", .{ self.name, self.nodes, self.edges });
        if (self.older_catalog) try w.writeAll(" (WARNING: the backup's schema catalog is older than this graph and knows another one of its name: check its indexes and constraints)");
    }
};

pub fn freeRestoredGraphs(allocator: std.mem.Allocator, graphs: []RestoredGraph) void {
    for (graphs) |g| allocator.free(g.name);
    allocator.free(graphs);
}

/// Open the restored store in `dir` as a server would (its own storage
/// adapter, never the process-global one, so a running server can call it)
/// and count every graph's nodes and edges from its storage engine, then check
/// the pages it left (`backup_pages`; after the open, so that a page a crash
/// tore is repaired). A damaged graph is reported, not refused: the others are
/// whole. Only `__geode_security` must be sound. Shared by `geode restore` and
/// the server restore (SONNY-6280, SONNY-6288).
// CANARY: REQ=REQ-BACKUP-RESTORE-003; FEATURE="Backup Restore"; ASPECT=OpenAndCountRestoredStore; STATUS=TESTED; TEST=tests/test_sonny6288_server_restore_target.zig; OWNER=storage; UPDATED=2026-12-23
pub fn countRestoredStore(allocator: std.mem.Allocator, dir: []const u8) ![]RestoredGraph {
    var out: std.ArrayList(RestoredGraph) = .empty;
    errdefer {
        for (out.items) |g| allocator.free(g.name);
        out.deinit(allocator);
    }
    var uuids: std.ArrayList(?[16]u8) = .empty;
    defer uuids.deinit(allocator);
    var check = blk: {
        const adapter = try graph_store.openDetachedAdapter(allocator, dir);
        defer adapter.deinit();
        try countGraphs(allocator, dir, adapter, &out, &uuids);
        break :blk try PageCheck.init(allocator, adapter.config);
    };
    defer check.deinit();
    try check.directory(dir);
    for (out.items, uuids.items) |*g, uuid| {
        if (uuid) |id| g.damaged_pages = check.pagesOf(id);
        if (!g.isDamaged()) continue;
        log.err("restored graph is damaged", &.{
            Attr.string("graph", g.name),
            Attr.uint("pages", g.damaged_pages),
            Attr.string("error", if (g.refused) |err| @errorName(err) else ""),
        });
        // Users, grants and policies: nothing may be missing from them.
        if (std.mem.eql(u8, g.name, graph_store.SECURITY_GRAPH_NAME)) return error.RestoredSecurityGraphDamaged;
    }
    return out.toOwnedSlice(allocator);
}

fn countGraphs(allocator: std.mem.Allocator, dir: []const u8, adapter: *geode.graph_storage_adapter.StorageAdapter, out: *std.ArrayList(RestoredGraph), uuids: *std.ArrayList(?[16]u8)) !void {
    var older: std.ArrayList([16]u8) = .empty;
    defer older.deinit(allocator);
    requireGraphsAgree(allocator, dir, adapter, &older) catch |err| return if (err == error.GraphsDisagree) error.RestoredGraphsDisagree else err;
    const names = try adapter.listGraphNames(allocator);
    defer {
        for (names) |n| allocator.free(n);
        allocator.free(names);
    }
    try out.ensureUnusedCapacity(allocator, names.len);
    try uuids.ensureUnusedCapacity(allocator, names.len);
    for (names) |name| {
        var g: RestoredGraph = .{ .name = try allocator.dupe(u8, name), .nodes = 0, .edges = 0 };
        errdefer allocator.free(g.name);
        if (adapter.nodeCount(name)) |nodes| {
            g.nodes = nodes;
            g.edges = try adapter.edgeCount(name);
        } else |err| switch (err) {
            // Of this machine, not of the graph.
            error.OutOfMemory, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.ThreadQuotaExceeded, error.NoSpaceLeft, error.DiskQuota => return err,
            else => g.refused = err,
        }
        if (adapter.registeredGraphUuid(name)) |uuid| for (older.items) |id| if (std.mem.eql(u8, &id, &uuid)) {
            g.older_catalog = true;
        };
        out.appendAssumeCapacity(g);
        uuids.appendAssumeCapacity(adapter.registeredGraphUuid(name));
    }
}

/// The newest full backup in `backup_dir/metadata.json` taken at or before
/// `target_time` (epoch ms). Reads only. Caller owns the returned path.
// CANARY: REQ=REQ-PITR-GS-001; FEATURE="Point-in-Time Recovery"; ASPECT=SnapshotSelection; STATUS=TESTED; TEST=tests/test_sonny6280_cli_restore_writes_data.zig; OWNER=backup; UPDATED=2026-11-11
pub fn selectPointInTimeBackup(allocator: std.mem.Allocator, backup_dir: []const u8, target_time: i64) ![]u8 {
    var passed_over: PassedOver = .empty;
    defer passed_over.deinit(allocator);
    return selectPointInTimeBackupIn(allocator, &.{backup_dir}, target_time, &passed_over);
}

/// `selectPointInTimeBackup` across several backup directories (a server's
/// own and the pre-SONNY-6299 ./server_backups): the newest full backup at
/// or before `target_time` in any of them. A directory without
/// metadata.json is skipped; with none at all, error.BackupMetadataNotFound.
/// Newer entries whose file is gone are passed over and named.
pub fn selectPointInTimeBackupIn(allocator: std.mem.Allocator, backup_dirs: []const []const u8, target_time: i64, passed_over: *PassedOver) ![]u8 {
    const paths = try pointInTimeBackupsIn(allocator, backup_dirs, target_time);
    defer freePaths(allocator, paths);
    for (paths) |path| {
        std.Io.Dir.cwd().access(std.Io.Threaded.global_single_threaded.io(), path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                try passOver(allocator, passed_over, path, error.BackupFileNotFound);
                continue;
            },
            else => return err,
        };
        return allocator.dupe(u8, path);
    }
    return error.BackupNotFound;
}

/// The listed backups newer than the one restored, each with why it was not
/// taken, as text for the answer.
pub const PassedOver = std.ArrayList(u8);

fn passOver(allocator: std.mem.Allocator, into: *PassedOver, path: []const u8, why: anyerror) !void {
    const reason = if (why == error.BackupFileNotFound) "its file is missing" else "this server's key does not open it, or it was changed or damaged";
    log.warn("a restore passed over a newer backup", &.{
        Attr.string("backup", path),
        Attr.string("reason", reason),
        Attr.string("error", @errorName(why)),
    });
    try into.print(allocator, "{s}{s} ({s})", .{ if (into.items.len == 0) "" else ", ", std.fs.path.basename(path), reason });
}

fn freePaths(allocator: std.mem.Allocator, paths: []const []u8) void {
    for (paths) |p| allocator.free(p);
    allocator.free(paths);
}

/// What `selectPointInTimeBackupIn` chooses from, newest first and never empty.
/// Another program, or another server that shares the directory, may have
/// deleted the file of an entry.
fn pointInTimeBackupsIn(allocator: std.mem.Allocator, backup_dirs: []const []const u8, target_time: i64) ![][]u8 {
    const Found = struct {
        entry: BackupMetadata,
        dir: []const u8,

        fn newer(_: void, x: @This(), y: @This()) bool {
            return x.entry.timestamp > y.entry.timestamp;
        }
    };
    var found: std.ArrayList(Found) = .empty;
    defer found.deinit(allocator);
    var any_metadata = false;
    for (backup_dirs) |backup_dir| {
        const io_pt = std.Io.Threaded.global_single_threaded.io();
        var dir = std.Io.Dir.cwd().openDir(io_pt, backup_dir, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer dir.close(io_pt);
        const parsed = registry.read(allocator, dir) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer parsed.deinit();
        any_metadata = true;

        for (parsed.value) |entry| {
            if (entry.backup_type != .full) continue;
            if (entry.timestamp > target_time) continue;
            try found.append(allocator, .{ .entry = entry, .dir = backup_dir });
        }
    }
    if (!any_metadata) return error.BackupMetadataNotFound;
    if (found.items.len == 0) return error.BackupNotFound;
    std.mem.sort(Found, found.items, {}, Found.newer);

    var paths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (paths.items) |p| allocator.free(p);
        paths.deinit(allocator);
    }
    try paths.ensureTotalCapacity(allocator, found.items.len);
    for (found.items) |f| {
        var name: [32]u8 = undefined;
        paths.appendAssumeCapacity(try std.fmt.allocPrint(allocator, "{s}/{s}", .{ f.dir, registry.fileName(&name, f.entry.backup_id) }));
    }
    return paths.toOwnedSlice(allocator);
}

/// Where a restore goes: `at`, or a new directory beside a data directory,
/// named after the backup and the time.
pub const RestorePlace = union(enum) { at: []const u8, beside: []const u8 };

// CANARY: REQ=REQ-AUDIT-BACKUP-OPENABLE; FEATURE="Backup Restore"; ASPECT=NewestThisServerOpens; STATUS=TESTED; TEST=tests/test_audit_access_backup.zig; OWNER=storage; UPDATED=2026-12-23
/// `restoreBackupInto` of the newest backup taken at or before `target_time`
/// that is there and that `opts` can open. One whose file is missing, or that
/// is sealed or encrypted under another key (another server's in a shared
/// directory), is passed over; `passed_over` names each, also when the restore
/// fails. A backup whose sealed or encrypted part was changed looks the same.
/// Any other failure ends the restore. When none can be opened, the first
/// one's error.
pub fn restoreNewest(allocator: std.mem.Allocator, backup_dirs: []const []const u8, target_time: i64, place: RestorePlace, opts: RestoreOptions, passed_over: *PassedOver) !SideRestore {
    const paths = try pointInTimeBackupsIn(allocator, backup_dirs, target_time);
    defer freePaths(allocator, paths);
    var first: ?anyerror = null;
    for (paths) |path| {
        try request_check.again();
        const name = std.fs.path.basename(path);
        const target = switch (place) {
            .at => |dir| try allocator.dupe(u8, dir),
            .beside => |live| try std.fmt.allocPrint(allocator, "{s}.restored-{s}-{d}", .{ live, name["full_".len .. name.len - ".backup".len], compat_milliTimestamp() }),
        };
        defer allocator.free(target);
        if (place == .beside) {
            if (std.Io.Dir.cwd().access(std.Io.Threaded.global_single_threaded.io(), target, .{})) |_| return error.RestoreTargetNotEmpty else |_| {}
        }
        return restoreBackupInto(allocator, path, target, opts) catch |err| switch (err) {
            error.BackupFileNotFound, error.AuthChainVerificationFailed, error.DecryptionFailed, error.MissingEncryptionKey => {
                if (first == null and err != error.BackupFileNotFound) first = err;
                try passOver(allocator, passed_over, path, err);
                continue;
            },
            else => return err,
        };
    }
    return first orelse error.BackupNotFound;
}

/// A restore written into a new (or empty) directory and verified
/// (`restoreBackupInto`; the server restore, `BackupManager.restoreInto`,
/// S3 restore). Owns its strings.
pub const SideRestore = struct {
    allocator: std.mem.Allocator,
    /// The new directory holding the restored store.
    target_dir: []u8,
    /// The backup file restored.
    backup_path: []u8,
    stats: ArchiveStats,
    graphs: []RestoredGraph,
    /// Key material the archive held (an archive from before SONNY-6299).
    key_material: KeyMaterial = .{},
    /// The backup says that it was made of damaged files.
    of_damaged: bool = false,
    /// `RestoreOptions.hmac_key_from`'s `.geode_hmac_key` was copied in.
    copied_hmac_key: bool = false,

    pub fn deinit(self: *SideRestore) void {
        self.allocator.free(self.target_dir);
        self.allocator.free(self.backup_path);
        freeRestoredGraphs(self.allocator, self.graphs);
        self.* = undefined;
    }
};

/// Copy `<from_dir>/.geode_hmac_key` into `to_dir` (a fresh staging
/// directory), mode 0600, never overwriting. Returns false when `from_dir`
/// has no key file (the key comes from GEODE_AUTH_HMAC_KEY/GEODE_TDE_KEY).
/// The key bytes are never logged.
fn copyHmacKeyFile(allocator: std.mem.Allocator, from_dir: []const u8, to_dir: []const u8) !bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    const src = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ from_dir, hmac_key_file_name });
    defer allocator.free(src);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, src, allocator, .limited(256)) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer {
        std.crypto.secureZero(u8, bytes);
        allocator.free(bytes);
    }
    const dst = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ to_dir, hmac_key_file_name });
    defer allocator.free(dst);
    const out = try std.Io.Dir.cwd().createFile(io, dst, .{ .exclusive = true, .permissions = backup_file_perms });
    defer out.close(io);
    try out.writeStreamingAll(io, bytes);
    try out.sync(io);
    return true;
}

/// SONNY-6322: verifies the `__geode_security` HMAC chain of a restored
/// store in the given directory the way a server starting on it would.
pub const StagedAuthVerifier = *const fn (allocator: std.mem.Allocator, dir: []const u8) anyerror!void;

/// How `restoreBackupInto` treats keys.
/// Progress describes work in the current phase, never a success receipt.
/// Observers run on the restore worker; they must not mutate the live store.
pub const RestorePhase = enum { reading, decoding, extracting, verifying_files, verifying_store, syncing, publishing, completed };
pub const RestoreProgress = struct {
    phase: RestorePhase,
    completed_files: u64 = 0,
    total_files: u64 = 0,
};
pub const RestoreObserver = struct {
    context: *anyopaque,
    update: *const fn (*anyopaque, RestoreProgress) void,

    fn report(self: ?RestoreObserver, progress: RestoreProgress) void {
        if (self) |observer| observer.update(observer.context, progress);
    }
};

pub const RestoreOptions = struct {
    observer: ?RestoreObserver = null,
    /// Decrypts an encrypted backup; null takes GEODE_TDE_KEY.
    enc_key: ?[32]u8 = null,
    /// Copy this directory's `.geode_hmac_key` into the restore when the
    /// archive holds none (a server restoring its own backup).
    hmac_key_from: ?[]const u8 = null,
    /// Verifies the restored `__geode_security` chain. A restored store with
    /// auth records and no verifier is refused (error.AuthChainVerifierRequired):
    /// never commit auth state nobody checked.
    verify_auth: ?StagedAuthVerifier = null,
};

fn hasAuthRecords(graphs: []const RestoredGraph) bool {
    for (graphs) |g| {
        if (std.mem.eql(u8, g.name, graph_store.SECURITY_GRAPH_NAME) and g.nodes > 0) return true;
    }
    return false;
}

// CANARY: REQ=REQ-BACKUP-RESTORE-003; FEATURE="Backup Restore"; ASPECT=StagedVerifiedRestore; STATUS=TESTED; TEST=tests/test_sonny6300_staged_restore_paths.zig; OWNER=storage; UPDATED=2026-11-12
/// Restore the backup file `backup_path` into `target_dir`, which must not
/// exist or be empty. Same sequence as `geode restore` (SONNY-6280): decode
/// and verify the backup (`openBackupFile`), write it into a mode-0700
/// staging directory beside the target, synced, and compare it byte for byte
/// with the archive (`stageRestore`); open a throwaway copy of it as a store
/// and count every graph (`writeProbeCopy`, `countRestoredStore`), verify its
/// auth chain when it has auth records (SONNY-6322), then rename the staging
/// directory into place. The committed directory holds exactly the archive's
/// files plus the copied HMAC key file (SONNY-6348). Any failure leaves
/// neither the target nor the staging or check copies behind.
pub fn restoreBackupInto(allocator: std.mem.Allocator, backup_path: []const u8, target_dir: []const u8, opts: RestoreOptions) !SideRestore {
    var opened = try openBackupFile(allocator, backup_path, opts.enc_key, target_dir);
    defer opened.deinit();
    const key_material = archiveKeyMaterial(opened.content.entries);

    RestoreObserver.report(opts.observer, .{ .phase = .extracting, .total_files = opened.stats().files });
    var staged = try stageRestore(allocator, &opened, target_dir);
    RestoreObserver.report(opts.observer, .{ .phase = .verifying_store, .completed_files = staged.stats.files, .total_files = staged.stats.files });
    defer staged.deinit();
    var probe = try writeProbeCopy(allocator, &opened, staged.target_dir);
    defer probe.deinit();

    // SONNY-6299: backups no longer hold `.geode_hmac_key`. A server
    // restores its own backups, so its key file (when it has one) goes into
    // the restore, and into the check copy for the verifier.
    var copied_hmac_key = false;
    if (!key_material.hmac_key) {
        if (opts.hmac_key_from) |from| {
            copied_hmac_key = try copyHmacKeyFile(allocator, from, staged.staging_dir);
            if (copied_hmac_key) _ = try copyHmacKeyFile(allocator, from, probe.dir);
        }
    }

    const graphs = try countRestoredStore(allocator, probe.dir);
    errdefer freeRestoredGraphs(allocator, graphs);

    // CANARY: REQ=REQ-SONNY-6322-SERVER-RESTORE-CHAIN; FEATURE="Backup Restore"; ASPECT=VerifyStagedAuthChain; STATUS=TESTED; TEST=tests/test_sonny6322_audit_seed_and_hmac_startup.zig; OWNER=storage; UPDATED=2026-11-12
    // SONNY-6322: a restored store with auth records must verify before it
    // is committed: a backup sealed under another key used to restore
    // "successfully" and then fail AuthChainTampered at the next startup.
    if (hasAuthRecords(graphs)) {
        const verify_auth = opts.verify_auth orelse {
            log.err("restored store holds __geode_security auth records and no verifier was given; restore refused, nothing kept", &.{});
            return error.AuthChainVerifierRequired;
        };
        verify_auth(allocator, probe.dir) catch |err| {
            log.err("restored __geode_security chain does not verify; restore refused, nothing kept", &.{
                Attr.string("error", @errorName(err)),
            });
            return error.AuthChainVerificationFailed;
        };
    }

    const target_owned = try allocator.dupe(u8, staged.target_dir);
    errdefer allocator.free(target_owned);
    const path_owned = try allocator.dupe(u8, backup_path);
    errdefer allocator.free(path_owned);

    RestoreObserver.report(opts.observer, .{ .phase = .syncing, .completed_files = staged.stats.files, .total_files = staged.stats.files });
    request_check.testPause("restore-staged");
    try request_check.again(); // the staged copy goes with `staged`
    try staged.commit();
    RestoreObserver.report(opts.observer, .{ .phase = .completed, .completed_files = staged.stats.files, .total_files = staged.stats.files });

    return .{
        .allocator = allocator,
        .target_dir = target_owned,
        .backup_path = path_owned,
        .stats = staged.stats,
        .graphs = graphs,
        .key_material = key_material,
        .of_damaged = opened.header.damaged != 0,
        .copied_hmac_key = copied_hmac_key,
    };
}

// CANARY: REQ=REQ-BACKUP-RESTORE-003; FEATURE="Backup Restore"; ASPECT=ServerRestoreBesideDataDir; STATUS=TESTED; TEST=tests/test_sonny6288_server_restore_target.zig; OWNER=storage; UPDATED=2026-11-12
/// Restore the newest backup in `backup_dirs` taken at or before
/// `target_time` that this server can open (`restoreNewest`) into a NEW directory beside `live_data_dir`, named
/// `<live_data_dir>.restored-<backup id>-<ms>` (SONNY-6288), through
/// `restoreBackupInto` with the live directory's HMAC key file and
/// `verify_auth`. The live data directory is never written: a running server
/// cannot swap its store under open engines, so the caller tells the
/// operator to restart on the result. A backup sealed under another key
/// fails (error.AuthChainVerificationFailed) and leaves nothing behind.
pub fn restoreBesideDataDir(allocator: std.mem.Allocator, backup_dirs: []const []const u8, live_data_dir: []const u8, target_time: i64, verify_auth: StagedAuthVerifier, passed_over: *PassedOver) !SideRestore {
    const live = std.mem.trimEnd(u8, live_data_dir, "/");
    const base = std.fs.path.basename(live);
    if (live.len == 0 or base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) {
        return error.InvalidRestoreTarget;
    }
    return restoreNewest(allocator, backup_dirs, target_time, .{ .beside = live }, .{ .hmac_key_from = live, .verify_auth = verify_auth }, passed_over);
}

pub const max_unpacked_env = "GEODE_BACKUP_MAX_UNPACKED_BYTES";

/// ST-7: the most a backup may unpack to, as the operator says; null when
/// nothing is said.
fn maxUnpackedBytes() !?u64 {
    const raw = std.c.getenv(max_unpacked_env) orelse return null;
    return std.fmt.parseInt(u64, std.mem.span(raw), 10) catch error.InvalidBackupMaxUnpackedBytes;
}

fn computeChecksum(data: []const u8) u64 {
    return std.hash.crc.Crc32.hash(data);
}

// ============================================================================
// Unit Tests for GAP-0148: Secure Hex Key Parsing
// CANARY: REQ=REQ-BACKUP-HEX-001; FEATURE="SecureHexKeyParsing"; ASPECT=TEST; STATUS=TESTED; OWNER=storage; UPDATED=2026-01-13
// ============================================================================

test "parseHexKey: valid 64-char hex string" {
    const valid_hex = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const key = try parseHexKey(valid_hex);

    // Verify first and last bytes
    try std.testing.expectEqual(@as(u8, 0x01), key[0]);
    try std.testing.expectEqual(@as(u8, 0x23), key[1]);
    try std.testing.expectEqual(@as(u8, 0xef), key[31]);
}

test "parseHexKey: uppercase hex is valid" {
    const valid_hex = "0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF";
    const key = try parseHexKey(valid_hex);

    try std.testing.expectEqual(@as(u8, 0xAB), key[5]);
    try std.testing.expectEqual(@as(u8, 0xCD), key[6]);
}
