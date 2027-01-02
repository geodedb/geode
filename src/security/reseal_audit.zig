// CANARY: REQ=REQ-AUDIT-SECWC-RESEAL-CONFIRMED; FEATURE="AuditDurability"; ASPECT=ResealRecordRequired; STATUS=TESTED; TEST=tests/test_audit_security_ddl_concurrency.zig; OWNER=security; UPDATED=2026-12-23
//! The audit log of a recovery reseal (`geode auth reseal`, or
//! GEODE_AUTH_RESEAL_CHAIN=1 at a start), which signs security records that do
//! not verify. The record of what was accepted is written before anything is
//! signed, also where the server's own auditing is off (the default), or the
//! reseal does not happen. Only GEODE_DISABLE_AUDIT does without it.
const std = @import("std");
const audit = @import("audit.zig");
const getEnvVarOwned = audit.getEnvVarOwned;

pub const ResealAudit = struct {
    /// Null with GEODE_DISABLE_AUDIT.
    logger: ?*audit.AuditLogger,
    /// Opened here, not the process's own.
    owned: bool,

    /// GEODE_AUDIT_LOG_PATH, else `<data_dir>/audit.jsonl`.
    pub fn open(allocator: std.mem.Allocator, data_dir: []const u8) !ResealAudit {
        if (getEnvVarOwned(allocator, "GEODE_DISABLE_AUDIT")) |v| {
            defer allocator.free(v);
            if (std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "true")) {
                std.debug.print("Note: GEODE_DISABLE_AUDIT is set; the reseal is not recorded in the audit log.\n", .{});
                return .{ .logger = null, .owned = false };
            }
        } else |_| {}
        if (audit.global_audit_logger) |l| if (l.enabled) return .{ .logger = l, .owned = false };
        const path = getEnvVarOwned(allocator, "GEODE_AUDIT_LOG_PATH") catch
            try std.fmt.allocPrint(allocator, "{s}/audit.jsonl", .{data_dir});
        errdefer allocator.free(path);
        const logger = try audit.AuditLogger.createHeap(allocator, .{ .enabled = true, .file_path = path });
        logger.owned_path = path;
        std.debug.print("Recording it in the audit log {s}\n", .{path});
        audit.setGlobalAuditLogger(logger);
        return .{ .logger = logger, .owned = true };
    }

    /// What does not verify and is about to be signed as it is.
    pub fn accepted(self: ResealAudit, allocator: std.mem.Allocator, diagnosis: []const u8) error{AuditNotWritten}!void {
        return self.intent(allocator, "AUTH_CHAIN_RESEAL_ACCEPTED", diagnosis);
    }

    /// Another recovery step, before it is done.
    pub fn intent(self: ResealAudit, allocator: std.mem.Allocator, action: []const u8, details: []const u8) error{AuditNotWritten}!void {
        const seq = if (self.logger) |l| l.last_seq else 0;
        audit.logSecurityGraphEvent(allocator, .{ .action = action, .details = details });
        if (self.logger) |l| if (l.last_seq == seq) return error.AuditNotWritten;
    }

    pub fn ended(self: ResealAudit, allocator: std.mem.Allocator, diagnosis: []const u8, failure: ?anyerror) void {
        self.done(allocator, "AUTH_CHAIN_RESEALED", diagnosis, failure);
    }

    pub fn done(_: ResealAudit, allocator: std.mem.Allocator, action: []const u8, diagnosis: []const u8, failure: ?anyerror) void {
        audit.logSecurityGraphEvent(allocator, .{
            .action = action,
            .details = if (failure) |err| @errorName(err) else diagnosis,
            .result_error = failure != null,
        });
    }

    pub fn close(self: ResealAudit, allocator: std.mem.Allocator) void {
        if (!self.owned) return;
        audit.setGlobalAuditLogger(null);
        self.logger.?.deinit();
        allocator.destroy(self.logger.?);
    }
};
