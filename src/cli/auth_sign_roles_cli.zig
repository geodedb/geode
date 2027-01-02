// CANARY: REQ=REQ-AUDIT-AZ06-SIGNED-ROLES; FEATURE="AuthInitCLI"; ASPECT=SignRolesShowsAndAsks; STATUS=TESTED; TEST=tests/test_audit_signed_roles.zig; OWNER=cli; UPDATED=2026-12-24
//! `geode auth sign-roles --data-dir <path> [--accept-roles]`: every user with
//! its role and, only when the operator accepts the list, a chain that covers
//! the roles from then on. Offline.
const std = @import("std");
const geode = @import("geode");
const cli_auth = @import("cli_auth_helpers.zig");
const record_list = @import("auth_record_list.zig");
const AuthGraphManager = cli_auth.AuthGraphManager;
const ResealAudit = geode.security.reseal_audit.ResealAudit;

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("Error: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

fn printUsage() void {
    std.debug.print(
        "geode auth sign-roles - Have the HMAC chain cover the users' roles (offline)\n" ++
            "\n" ++
            "Usage: geode auth sign-roles [options]\n" ++
            "\n" ++
            "Options:\n" ++
            "  --data-dir <path>    Data directory (default: GEODE_DATA_DIR, else the server's default: $XDG_STATE_HOME/geode or ~/.local/state/geode)\n" ++
            "  --accept-roles       Sign the roles listed; without it nothing is changed\n" ++
            "  -h, --help           Show this help\n" ++
            "\n" ++
            "In a store made by an earlier version a role changed in the data files is not\n" ++
            "noticed. The command cannot tell whether that has happened: compare the list\n" ++
            "with the roles you gave, because what it lists is what it signs.\n" ++
            "Copy the data directory first: an earlier version does not start on the store\n" ++
            "afterwards unless its own 'geode auth reseal' signs it again. What was signed\n" ++
            "is recorded in the audit log (GEODE_AUDIT_LOG_PATH, else <data dir>/audit.jsonl).\n",
        .{},
    );
}

pub fn cmdAuthSignRoles(allocator: std.mem.Allocator, argv: [][:0]u8, start_idx: usize) !void {
    var data_dir: ?[]const u8 = null;
    var accepted = false;
    var i = start_idx;
    while (i < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "--help") or std.mem.eql(u8, argv[i], "-h")) return printUsage();
        if (std.mem.eql(u8, argv[i], "--accept-roles")) accepted = true;
        if (!std.mem.eql(u8, argv[i], "--data-dir")) continue;
        i += 1;
        if (i == argv.len) fail("--data-dir needs a value", .{});
        data_dir = argv[i];
    }

    var mgr = cli_auth.initCliAuthManager(allocator, data_dir) catch |err| fail("Failed to initialize auth store: {s}", .{@errorName(err)});
    defer cli_auth.deinitCliAuthWithoutSaving(allocator, &mgr);
    const kr = AuthGraphManager.resolveExistingHmacKey(allocator, cli_auth.resolvedDataDir()) catch |err|
        fail("no HMAC key ({s}), so the records cannot be checked; nothing was changed. Set GEODE_AUTH_HMAC_KEY or GEODE_TDE_KEY as the server has it.", .{@errorName(err)});
    mgr.verifyChain(&kr.key) catch |err|
        fail("the HMAC chain does not verify ({s}), so no role is signed; nothing was changed. See 'geode auth reseal'.", .{@errorName(err)});
    if (mgr.storage.roles_signed) {
        std.debug.print("The HMAC chain verifies and covers the roles already; nothing to do.\n", .{});
        return;
    }

    var list: std.Io.Writer.Allocating = .init(allocator);
    defer list.deinit();
    record_list.writeRoles(&mgr, allocator, &list.writer) catch |err| fail("the roles could not be read ({s}); nothing was changed.", .{@errorName(err)});
    std.debug.print("The roles to be signed, right or wrong:\n{s}", .{list.written()});
    if (!accepted) {
        std.debug.print("Nothing was changed. Compare the list with the roles you gave, and copy the data directory: an earlier version does not start on it afterwards.\n" ++
            "Then sign the roles with --accept-roles.\n", .{});
        std.process.exit(1);
    }

    const record = ResealAudit.open(allocator, cli_auth.resolvedDataDir() orelse ".") catch |err|
        fail("the audit log cannot be opened ({s}), so the roles cannot be recorded; nothing was changed.", .{@errorName(err)});
    defer record.close(allocator);
    record.intent(allocator, "AUTH_ROLES_ACCEPTED", list.written()) catch
        fail("the roles could not be recorded in the audit log; nothing was changed.", .{});
    mgr.signRoles(&kr.key) catch |err| {
        record.done(allocator, "AUTH_ROLES_SIGNED", list.written(), err);
        fail("the roles could not be signed ({s}); nothing was changed.", .{@errorName(err)});
    };
    mgr.storage.store.saveIfDirty();
    mgr.verifyChain(&kr.key) catch |err| {
        record.done(allocator, "AUTH_ROLES_SIGNED", list.written(), err);
        fail("the new chain does not verify ({s}); restore the copy of the data directory.", .{@errorName(err)});
    };
    record.done(allocator, "AUTH_ROLES_SIGNED", list.written(), null);
    std.debug.print("The HMAC chain covers the roles of {d} users now.\n", .{mgr.storage.cachedUserCount()});
}
