// CANARY: REQ=REQ-AUDIT-SECWC-RECORD-COPIES; FEATURE="AuthInitCLI"; ASPECT=DuplicatesShowsAndAsks; STATUS=TESTED; TEST=tests/test_audit_auth_record_copies.zig; OWNER=cli; UPDATED=2026-12-24
//! `geode auth duplicates --data-dir <path> [--keep <node>]...
//! [--delete-others]`: the security
//! records that are stored in versions that differ, side by side, and, only
//! for the versions the operator names, their removal. Offline.
const std = @import("std");
const cli_auth = @import("cli_auth_helpers.zig");
const auth_graph_manager = @import("auth_graph_manager");
const geode = @import("geode");
const AuthGraphManager = cli_auth.AuthGraphManager;
const record_copies = auth_graph_manager.record_copies;
const ResealAudit = geode.security.reseal_audit.ResealAudit;

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("Error: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

fn printUsage() void {
    std.debug.print(
        "geode auth duplicates - List security records stored in versions that differ (offline)\n" ++
            "\n" ++
            "Usage: geode auth duplicates [options]\n" ++
            "\n" ++
            "Options:\n" ++
            "  --data-dir <path>    Data directory (default: GEODE_DATA_DIR, else the server's default: $XDG_STATE_HOME/geode or ~/.local/state/geode)\n" ++
            "  --keep <node>        Keep this version and delete the others of its record.\n" ++
            "                       Name one version of every record listed\n" ++
            "  --delete-others      Confirm that the other versions are deleted; without it\n" ++
            "                       --keep changes nothing\n" ++
            "  -h, --help           Show this help\n" ++
            "\n" ++
            "A server refuses to start on such a store. The command shows every version and\n" ++
            "changes nothing without --delete-others. That a version is signed does not make it the right\n" ++
            "one: an old signed copy brings back an old password or a removed right. Compare\n" ++
            "them with the server's log and its audit log, and copy the data directory first.\n" ++
            "The command signs nothing; what was kept is recorded in the audit log\n" ++
            "(GEODE_AUDIT_LOG_PATH, else <data dir>/audit.jsonl).\n",
        .{},
    );
}

pub fn cmdAuthDuplicates(allocator: std.mem.Allocator, argv: [][:0]u8, start_idx: usize) !void {
    var data_dir: ?[]const u8 = null;
    var keep: std.ArrayList(u64) = .empty;
    defer keep.deinit(allocator);
    var confirmed = false;
    var i = start_idx;
    while (i < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "--help") or std.mem.eql(u8, argv[i], "-h")) return printUsage();
        if (std.mem.eql(u8, argv[i], "--delete-others")) confirmed = true;
        const is_keep = std.mem.eql(u8, argv[i], "--keep");
        if (!is_keep and !std.mem.eql(u8, argv[i], "--data-dir")) continue;
        i += 1;
        if (i == argv.len) fail("{s} needs a value", .{argv[i - 1]});
        if (!is_keep) {
            data_dir = argv[i];
            continue;
        }
        const node = std.fmt.parseInt(u64, argv[i], 10) catch fail("--keep takes the number of a node, not '{s}'", .{argv[i]});
        if (std.mem.indexOfScalar(u64, keep.items, node) == null) try keep.append(allocator, node);
    }

    var mgr = cli_auth.initCliAuthManager(allocator, data_dir) catch |err| fail("Failed to initialize auth store: {s}", .{@errorName(err)});
    if (keep.items.len == 0 or !confirmed) {
        defer cli_auth.deinitCliAuthWithoutSaving(allocator, &mgr);
        return list(allocator, &mgr, false);
    }
    defer cli_auth.deinitAndSaveCliAuth(allocator, &mgr);
    try list(allocator, &mgr, true);

    const record = ResealAudit.open(allocator, cli_auth.resolvedDataDir() orelse ".") catch |err|
        fail("the audit log cannot be opened ({s}), so the choice cannot be recorded; nothing was changed.", .{@errorName(err)});
    defer record.close(allocator);
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    var groups = try record_copies.find(allocator, mgr.storage.store);
    defer groups.deinit(allocator);
    try groups.write(&text.writer);
    try text.writer.writeAll("kept:");
    for (keep.items) |node| try text.writer.print(" {d}", .{node});
    record.intent(allocator, "AUTH_RECORD_COPIES_REMOVED", text.written()) catch
        fail("the choice could not be recorded in the audit log; nothing was changed.", .{});
    mgr.keepRecordCopies(keep.items) catch |err| switch (err) {
        error.CopyNotDecided => fail("name exactly one version of every record listed with --keep; nothing was changed.", .{}),
        else => fail("the other versions could not be removed ({s}); nothing was changed.", .{@errorName(err)}),
    };
    std.debug.print("Kept the named versions and deleted the others.\n", .{});

    const kr = AuthGraphManager.resolveExistingHmacKey(allocator, cli_auth.resolvedDataDir()) catch |err| {
        std.debug.print("The HMAC chain was not checked: no key ({s}).\n", .{@errorName(err)});
        return;
    };
    if (mgr.verifyChain(&kr.key)) |_| {
        std.debug.print("The HMAC chain verifies; the server can start.\n", .{});
    } else |err| std.debug.print("The HMAC chain does not verify yet ({s}): see what does not with 'geode auth reseal', which signs it only when you accept it.\n", .{@errorName(err)});
}

/// Exits 1 when there is something to decide and `deciding` is false.
fn list(allocator: std.mem.Allocator, mgr: *AuthGraphManager, deciding: bool) !void {
    var groups = record_copies.find(allocator, mgr.storage.store) catch |err| fail("the records could not be read ({s}); nothing was changed.", .{@errorName(err)});
    defer groups.deinit(allocator);
    if (groups.conflicts() == 0) {
        std.debug.print("No security record is stored in versions that differ.\n", .{});
        if (deciding) fail("nothing to keep; nothing was changed.", .{});
        return;
    }
    const key: ?[32]u8 = if (AuthGraphManager.resolveExistingHmacKey(allocator, cli_auth.resolvedDataDir())) |kr| kr.key else |_| null; // error-policy: A — the next line says that nothing could be checked.
    if (key == null) std.debug.print("There is no HMAC key, so no version could be checked: all are shown as not signed.\n", .{});
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    for (groups.items.items) |*g| {
        if (!g.conflict) continue;
        if (g.same_name) {
            try text.writer.print("{d} user records share one name; a login names a user, not a record:\n", .{g.nodes.items.len});
        } else try text.writer.print("{s} record {d}, {d} versions:\n", .{ g.label, g.id, g.nodes.items.len });
        const signed = try allocator.alloc(bool, g.nodes.items.len);
        defer allocator.free(signed);
        for (g.nodes.items, signed) |node, *s| s.* = if (key) |*k| try mgr.nodeVerifies(k, node) else false;
        try record_copies.describe(mgr.storage.store, g, &text.writer, signed);
    }
    std.debug.print("{s}", .{text.written()});
    if (deciding) return;
    std.debug.print("Nothing was changed. That a version is signed does not make it the right one: an old signed copy brings back an old password or a removed right.\nCopy the data directory, compare the versions with the server's log and its audit log, then name the one to keep of every record: --keep <node>, and confirm with --delete-others.\n", .{});
    std.process.exit(1);
}
