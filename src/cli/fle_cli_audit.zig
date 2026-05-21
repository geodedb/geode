// FLE CLI audit-event emitter.
//
// The FLE CLI is offline — it mutates the on-disk schema catalog without
// going through the running server. The spec
// (../geode-test-harness/geodetestlab-cli/specs/fle_field_encryption_audit.yml,
// limitation #3) documents that this leaves admin actions (grant/revoke
// plaintext, key rotations, migrations) outside the server's normal audit
// pipeline.
//
// This module fills that gap: every FLE CLI mutation appends a record to a
// dedicated `<audit_dir>/fle_cli_audit.jsonl` file using the same
// AuditLogger machinery the server uses for its main audit log. We keep
// the CLI events in a separate file to avoid cross-process HMAC chain
// corruption when both the server and the CLI mutate audit state at the
// same time.
//
// Audit dir resolution order:
//   1. $GEODE_AUDIT_DIR (explicit override)
//   2. $GEODE_DATA_DIR (server data dir)
//   3. ./.geode-cli-audit (cwd fallback)
//
// If the directory cannot be created the emitter falls back to a no-op
// and surfaces the error to the caller. CLI commands must not abort on
// audit failure — privilege has already been changed in the catalog.

const std = @import("std");
const geode = @import("geode");
const audit_mod = geode.security.audit;

pub const FleCliAction = enum {
    grant_plaintext,
    revoke_plaintext,
    rotate_fek,
    rotate_sk,
    rotate_trk,
    migrate_encrypt,
    register_encrypted_type,

    pub fn actionString(self: FleCliAction) []const u8 {
        return switch (self) {
            .grant_plaintext => "FLE_GRANT_PLAINTEXT",
            .revoke_plaintext => "FLE_REVOKE_PLAINTEXT",
            .rotate_fek => "FLE_ROTATE_FEK",
            .rotate_sk => "FLE_ROTATE_SK",
            .rotate_trk => "FLE_ROTATE_TRK",
            .migrate_encrypt => "FLE_MIGRATE_ENCRYPT",
            .register_encrypted_type => "FLE_REGISTER_ENCRYPTED_TYPE",
        };
    }
};

// Zig 0.16 compat helpers (mirror audit.zig).
fn getEnvVarOwned(allocator: std.mem.Allocator, name: []const u8) ?[]u8 {
    const name_z = allocator.dupeZ(u8, name) catch return null;
    defer allocator.free(name_z);
    const ptr = std.c.getenv(name_z) orelse return null;
    return allocator.dupe(u8, std.mem.span(ptr)) catch null;
}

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

fn resolveAuditDir(allocator: std.mem.Allocator) ![]u8 {
    if (getEnvVarOwned(allocator, "GEODE_AUDIT_DIR")) |dir| {
        return dir;
    }
    if (getEnvVarOwned(allocator, "GEODE_DATA_DIR")) |dir| {
        return dir;
    }
    return allocator.dupe(u8, ".geode-cli-audit");
}

/// Append a single FLE CLI audit event. `role` is optional (key-rotation
/// commands have no role parameter). `details` is an optional free-form
/// JSON-safe string (currently used only by migrate-encrypt for batch size).
pub fn emit(
    allocator: std.mem.Allocator,
    action: FleCliAction,
    schema: []const u8,
    field: []const u8,
    role: ?[]const u8,
    details: ?[]const u8,
) !void {
    const dir = try resolveAuditDir(allocator);
    defer allocator.free(dir);

    const file_path = try std.fmt.allocPrint(allocator, "{s}/fle_cli_audit.jsonl", .{dir});
    defer allocator.free(file_path);

    std.Io.Dir.cwd().createDirPath(std.Io.Threaded.global_single_threaded.io(), dir) catch |err| {
        return err;
    };

    var cfg = audit_mod.AuditLogger.Config{
        .enabled = true,
        .file_path = file_path,
    };
    _ = &cfg;

    var logger = try audit_mod.AuditLogger.init(allocator, cfg);
    defer logger.deinit();

    var detail_map = std.StringHashMap([]const u8).init(allocator);
    defer {
        var it = detail_map.iterator();
        while (it.next()) |entry| allocator.free(entry.value_ptr.*);
        detail_map.deinit();
    }

    try detail_map.put("schema", try allocator.dupe(u8, schema));
    try detail_map.put("field", try allocator.dupe(u8, field));
    if (role) |r| {
        try detail_map.put("role", try allocator.dupe(u8, r));
    }
    if (details) |d| {
        try detail_map.put("details", try allocator.dupe(u8, d));
    }

    var ev = audit_mod.AuditEvent{
        .timestamp = compat_milliTimestamp(),
        .event_type = .configuration_change,
        .severity = .info,
        .tenant_id = null,
        .user_id = 0,
        .session_id = "fle-cli",
        .resource = .{
            .type = "fle_schema",
            .id = schema,
            .name = schema,
            .graph = "__fle_catalog",
            .table = field,
        },
        .action = action.actionString(),
        .result = .success,
        .details = detail_map,
    };

    try logger.appendAuditEvent(&ev);
}
