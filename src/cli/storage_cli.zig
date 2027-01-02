const std = @import("std");
const stdio_util = @import("../utils/stdio.zig");

// CANARY: REQ=REQ-QUALITY-GAP-406-005; FEATURE="SafeStdioHandles"; ASPECT=ErrorHandling; STATUS=TESTED; OWNER=quality; UPDATED=2026-01-30
fn getStdOut() error{StdioUnavailable}!std.Io.File {
    return stdio_util.getStdout() catch error.StdioUnavailable;
}

fn printTo(file: std.Io.File, comptime fmt: []const u8, args: anytype) !void {
    var buf: [4096]u8 = undefined;
    const slice = try std.fmt.bufPrint(&buf, fmt, args);
    try file.writeStreamingAll(std.Io.Threaded.global_single_threaded.io(), slice);
}

const geode = @import("geode");
const graph_store = geode.graph_store;
const cli_auth = @import("cli_auth_helpers.zig");
const data_dir_lock = @import("data_dir_lock");
// const commit_coord = @import("commit_coord"); // Not used directly in sanity check logic yet

pub const ExitCode = enum(u8) {
    success = 0,
    general_error = 1,
    usage_error = 2,
};

// ... (existing imports/setup)

pub fn cmdStorage(allocator: std.mem.Allocator, argv: [][:0]u8, start_idx: usize) !void {
    if (start_idx >= argv.len) {
        printStorageUsage();
        std.process.exit(@intFromEnum(ExitCode.usage_error));
    }

    const subcmd = argv[start_idx];

    if (std.mem.eql(u8, subcmd, "-h") or std.mem.eql(u8, subcmd, "--help")) {
        printStorageUsage();
        std.process.exit(@intFromEnum(ExitCode.success));
    } else if (std.mem.eql(u8, subcmd, "verify")) {
        try cmdStorageVerify(allocator, argv, start_idx + 1);
    } else if (std.mem.eql(u8, subcmd, "repair")) {
        try cmdStorageRepair(allocator, argv, start_idx + 1);
    } else {
        std.debug.print("Error: unknown storage subcommand '{s}'\n", .{subcmd});
        printStorageUsage();
        std.process.exit(@intFromEnum(ExitCode.usage_error));
    }
}

fn printStorageUsage() void {
    std.debug.print("geode storage - Storage engine management and verification\n" ++
        "\n" ++
        "Usage: geode storage <subcommand> [args...]\n" ++
        "\n" ++
        "Subcommands:\n" ++
        "  verify              Check that every graph can be read; changes nothing\n" ++
        "  repair              Repair a store (--dangling-relationships: relationships of deleted nodes;\n" ++
        "                      --tde-page-tail: pages written by graph_storage <= 0.4.11)\n" ++
        "\n" ++
        "Examples:\n" ++
        "  geode storage verify --data-dir /var/lib/geode\n" ++
        "  geode storage verify --check tde-page-tail --data-dir /var/lib/geode\n" ++
        "\n", .{});
}

const verify_usage =
    "Usage: geode storage verify [--data-dir <dir>] [--check <name>] [--work-dir <dir>] [--list-dangling]\n" ++
    "Checks that a server can open every graph in the data directory, those the\n" ++
    "registry does not name and __geode_security included, and that every record\n" ++
    "and page can be read. Names each graph and file that fails, and then exits 1.\n" ++
    "The data directory is not changed: verify works on a copy, which it makes\n" ++
    "beside it, or in --work-dir, and deletes. It needs as much free space as the\n" ++
    "store is large, except on a file system that can share blocks between files.\n" ++
    "The copy holds no key or password files. A verify that was killed leaves its\n" ++
    "copy (<data dir>.verify-<16 hex digits>); the next one in the same place\n" ++
    "deletes it.\n" ++
    "It also counts, per graph and type, the relationships whose start or end node\n" ++
    "was deleted without them, as older versions could do; queries that follow one\n" ++
    "fail. --list-dangling prints the id of each and of its nodes.\n" ++
    "--check graph_store prints the result as JSON.\n" ++
    "--check tde-page-tail reads the store files without opening the store and\n" ++
    "  reports, as JSON, the pages still in the page-encryption envelope of\n" ++
    "  graph_storage <= 0.4.11 (AES-GCM tag over the last 16 page bytes) and\n" ++
    "  the records they lost. Needs GEODE_TDE_KEY to list the records. Exit 1\n" ++
    "  while any record is damaged (see geode storage repair --tde-page-tail).\n" ++
    "The data directory is the one `geode serve` opens: --data-dir, else\n" ++
    "GEODE_DATA_DIR, else the per-user default. Stop the server first.\n";

fn cmdStorageVerify(allocator: std.mem.Allocator, argv: [][:0]u8, start_idx: usize) !void {
    var check_filter: ?[]const u8 = null;
    var data_dir_flag: ?[]const u8 = null;
    var work_dir: ?[]const u8 = null;
    var list_dangling = false;

    var i = start_idx;
    while (i < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "--check") and i + 1 < argv.len) {
            check_filter = argv[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, argv[i], "--work-dir") and i + 1 < argv.len) {
            work_dir = argv[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, argv[i], "--list-dangling")) {
            list_dangling = true;
        } else if (std.mem.eql(u8, argv[i], "--data-dir") and i + 1 < argv.len) {
            data_dir_flag = argv[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, argv[i], "-h") or std.mem.eql(u8, argv[i], "--help")) {
            std.debug.print(verify_usage, .{});
            std.process.exit(0);
        } else {
            std.debug.print("Error: unknown argument '{s}'\n{s}", .{ argv[i], verify_usage });
            std.process.exit(@intFromEnum(ExitCode.usage_error));
        }
    }

    // CANARY: REQ=REQ-SONNY-6430-STORAGE-VERIFY-DATA-DIR; FEATURE="Storage CLI"; ASPECT=VerifiesTheServersDataDir; STATUS=TESTED; TEST=tests/test_sonny6430_cli_fail_closed.zig; OWNER=storage; UPDATED=2026-11-12
    // SONNY-6430: the directory the server opens (the offline auth CLI's
    // resolver). It used `getGlobalStore`, an empty in-memory store with no
    // GEODE_DATA_DIR (--data-dir was not accepted), and reported PASS; the
    // verbose form also exited 0 when the check failed.
    const data_dir = cli_auth.resolveCliDataDir(allocator, data_dir_flag) catch |err| {
        std.debug.print("Error: cannot resolve the data directory ({s}); nothing was verified.\n", .{@errorName(err)});
        std.process.exit(@intFromEnum(ExitCode.general_error));
    };
    defer allocator.free(data_dir);
    std.debug.print("Verifying the data directory {s}\n", .{data_dir});
    std.Io.Dir.cwd().access(std.Io.Threaded.global_single_threaded.io(), data_dir, .{}) catch |err| {
        // A server starts an empty store there (SONNY-6422); verify makes none.
        if (err == error.FileNotFound and canBeCreated(data_dir) and check_filter != null and std.mem.eql(u8, check_filter.?, "graph_store")) {
            std.debug.print("Warning: {s} does not exist, so there is no graph to verify.\n", .{data_dir});
            writeStdout("{\"graph_store_ok\":true,\"node_count\":0,\"exists\":false}\n");
            std.process.exit(@intFromEnum(ExitCode.success));
        }
        std.debug.print("Error: cannot open the data directory {s} ({s}); nothing was verified.\n", .{ data_dir, @errorName(err) });
        std.process.exit(@intFromEnum(ExitCode.general_error));
    };

    var lock = data_dir_lock.DataDirLock.acquireReadOnly(allocator, data_dir, data_dir_lock.timeoutFromEnv()) catch |err| {
        if (err == error.DataDirLocked) {
            const holder = data_dir_lock.readHolderPid(allocator, data_dir) orelse -1;
            std.debug.print("Error: data directory is locked by pid {d} ({s}); stop the server and retry. Nothing was verified.\n", .{ holder, data_dir });
        } else {
            std.debug.print("Error: cannot lock the data directory {s} ({s}); nothing was verified.\n", .{ data_dir, @errorName(err) });
        }
        std.process.exit(@intFromEnum(ExitCode.general_error));
    };
    const ok = verifyStore(allocator, data_dir, check_filter, work_dir, list_dangling);
    if (lock) |*l| l.release();
    std.process.exit(if (ok) @intFromEnum(ExitCode.success) else @intFromEnum(ExitCode.general_error));
}

/// Whether the first directory above `path` that exists is one.
fn canBeCreated(path: []const u8) bool {
    var above = std.fs.path.dirname(path);
    while (above) |dir| : (above = std.fs.path.dirname(dir)) {
        const stat = std.Io.Dir.cwd().statFile(std.Io.Threaded.global_single_threaded.io(), dir, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return false,
        };
        return stat.kind == .directory;
    }
    return true;
}

/// The check `check` as JSON on stdout, or (null) the graphs as text.
fn verifyStore(allocator: std.mem.Allocator, data_dir: []const u8, check: ?[]const u8, work_dir: ?[]const u8, list_dangling: bool) bool {
    // SONNY-6452: reads the store files only.
    if (check) |name| {
        if (std.mem.eql(u8, name, "tde-page-tail")) return runTdePageTailCheck(allocator, data_dir);
        if (!std.mem.eql(u8, name, "graph_store")) {
            const stdout = getStdOut() catch return false;
            printTo(stdout, "{{\"{s}_ok\":false,\"error\":\"UnknownCheck\"}}\n", .{name}) catch {};
            return false;
        }
    }
    var report = geode.store_verify.verify(allocator, data_dir, .{ .work_parent = work_dir }) catch |err| {
        if (check != null) if (getStdOut()) |stdout| {
            printTo(stdout, "{{\"graph_store_ok\":false,\"error\":\"{s}\"}}\n", .{@errorName(err)}) catch {};
        } else |_| {};
        std.debug.print("Error: cannot verify the data directory {s} ({s}); nothing was verified.\n", .{ data_dir, @errorName(err) });
        return false;
    };
    defer report.deinit();
    report.list_dangling = list_dangling;
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    if (check != null) {
        report.writeJson(&aw.writer) catch return false;
    } else {
        report.writeText(&aw.writer) catch return false;
        aw.writer.print("{s}\n", .{if (report.ok()) "PASS" else "FAIL"}) catch return false;
    }
    writeStdout(aw.written());
    return report.ok();
}

const tde_page_tail = geode.tde_page_tail;

fn loadTdeKeyOrExit(allocator: std.mem.Allocator, what: []const u8) ?[32]u8 {
    return geode.tde_file_encryption.loadKey(allocator) catch |err| {
        std.debug.print("Error: GEODE_TDE_KEY is not a valid key ({s}); {s}\n", .{ @errorName(err), what });
        std.process.exit(@intFromEnum(ExitCode.general_error));
    };
}

fn writeStdout(bytes: []const u8) void {
    const stdout = getStdOut() catch return;
    stdout.writeStreamingAll(std.Io.Threaded.global_single_threaded.io(), bytes) catch {};
}

// CANARY: REQ=REQ-SONNY-6452-TDE-PAGE-TAIL-VERIFY; FEATURE="Storage CLI"; ASPECT=ReportsOldEnvelopePageDamage; STATUS=TESTED; TEST=tests/test_sonny6452_tde_page_tail_repair.zig; OWNER=storage; UPDATED=2026-11-13
/// `geode storage verify --check tde-page-tail`: the JSON report on stdout.
/// True when no record is damaged.
fn runTdePageTailCheck(allocator: std.mem.Allocator, data_dir: []const u8) bool {
    const key = loadTdeKeyOrExit(allocator, "nothing was verified.");
    var report = tde_page_tail.scan(allocator, data_dir, key) catch |err| {
        std.debug.print("Error: cannot read the store files in {s} ({s}); nothing was verified.\n", .{ data_dir, @errorName(err) });
        return false;
    };
    defer report.deinit();
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    report.writeJson(&aw.writer, data_dir) catch return false;
    aw.writer.writeByte('\n') catch return false;
    writeStdout(aw.written());
    if (report.needs_key) {
        std.debug.print("Error: pages in the graph_storage <= 0.4.11 envelope were found; set GEODE_TDE_KEY to list the records they lost.\n", .{});
    } else if (!report.ok()) {
        std.debug.print("Records were lost from pages written by graph_storage <= 0.4.11 (SONNY-6441); see geode storage repair --tde-page-tail.\n", .{});
    }
    return report.ok();
}

const repair_usage =
    "Usage: geode storage repair --dangling-relationships --target <new dir> --confirm\n" ++
    "         [--removed-file-not-encrypted] [--data-dir <dir>]\n" ++
    "       geode storage repair --tde-page-tail --i-have-a-backup [--data-dir <dir>]\n" ++
    "\n" ++
    "--dangling-relationships: for a store in which geode storage verify finds\n" ++
    "relationships that lead from or to deleted nodes. Writes a copy without them\n" ++
    "to --target, a new or empty directory. The data directory is not changed;\n" ++
    "keep it until you have checked the copy.\n" ++
    "  - The relationships are written, with all their properties, to the new file\n" ++
    "    <target>.removed-relationships.jsonl, which only its owner can read.\n" ++
    "  - That file is not encrypted. For an encrypted store the repair is refused\n" ++
    "    without --removed-file-not-encrypted. Fields under field-level encryption\n" ++
    "    stay encrypted in it.\n" ++
    "  - A relationship is left out only if the record of a node it names says that\n" ++
    "    the node was deleted. A node or property that cannot be read, or a node\n" ++
    "    without a record, is damage: then nothing is written.\n" ++
    "  - __geode_security and directories the registry does not name are copied as\n" ++
    "    they are.\n" ++
    "  - The copy is then checked as geode storage verify does, UNIQUE constraints\n" ++
    "    included. --target exists only if that passed.\n" ++
    "Stop the server cleanly first; a store with open transactions and that of a\n" ++
    "cluster member are refused. Needs free space beside --target for two copies of\n" ++
    "the store, except on a file system that can share blocks. backups/ is not\n" ++
    "copied. --confirm says that you want a store without these relationships.\n" ++
    "\n" ++
    "--tde-page-tail repairs, in place, a page-encrypted store written by graph_storage <= 0.4.11, whose\n" ++
    "pager wrote the AES-GCM tag over the last 16 bytes of every page:\n" ++
    "  - node records in the last slot of a page get their label count back\n" ++
    "    (from the node's label block) and their creation stamp; whether such a\n" ++
    "    node had been deleted is not recorded anywhere else, so it stays as the\n" ++
    "    engine reads it (present) and is listed as liveness unknown;\n" ++
    "  - a node whose whole record was the lost tail is listed as lost;\n" ++
    "  - the incoming-edge directory is rebuilt from the outgoing edges.\n" ++
    "Repaired pages are rewritten in the current envelope: a geode built on\n" ++
    "graph_storage <= 0.4.11 cannot read them. Offline: stop the server (repair\n" ++
    "takes the data directory's lock). Needs GEODE_TDE_KEY. Prints JSON: the\n" ++
    "report before, what was repaired, the report after. Keep that output.\n" ++
    "--i-have-a-backup confirms a backup of the data directory exists.\n";

// CANARY: REQ=REQ-SONNY-6452-TDE-PAGE-TAIL-REPAIR; FEATURE="Storage CLI"; ASPECT=RepairsDerivableOldEnvelopeDamage; STATUS=TESTED; TEST=tests/test_sonny6452_tde_page_tail_repair.zig; OWNER=storage; UPDATED=2026-11-13
fn cmdStorageRepair(allocator: std.mem.Allocator, argv: [][:0]u8, start_idx: usize) !void {
    var data_dir_flag: ?[]const u8 = null;
    var page_tail = false;
    var acknowledged = false;
    var dangling = false;
    var confirmed = false;
    var not_encrypted = false;
    var target: ?[]const u8 = null;
    var i = start_idx;
    while (i < argv.len) : (i += 1) {
        if (std.mem.eql(u8, argv[i], "--tde-page-tail")) {
            page_tail = true;
        } else if (std.mem.eql(u8, argv[i], "--i-have-a-backup")) {
            acknowledged = true;
        } else if (std.mem.eql(u8, argv[i], "--dangling-relationships")) {
            dangling = true;
        } else if (std.mem.eql(u8, argv[i], "--confirm")) {
            confirmed = true;
        } else if (std.mem.eql(u8, argv[i], "--removed-file-not-encrypted")) {
            not_encrypted = true;
        } else if (std.mem.eql(u8, argv[i], "--target") and i + 1 < argv.len) {
            target = argv[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, argv[i], "--data-dir") and i + 1 < argv.len) {
            data_dir_flag = argv[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, argv[i], "-h") or std.mem.eql(u8, argv[i], "--help")) {
            std.debug.print(repair_usage, .{});
            std.process.exit(0);
        } else {
            std.debug.print("Error: unknown argument '{s}'\n{s}", .{ argv[i], repair_usage });
            std.process.exit(@intFromEnum(ExitCode.usage_error));
        }
    }
    if (page_tail == dangling) {
        std.debug.print("Error: name one repair to run (--dangling-relationships or --tde-page-tail); nothing was changed.\n{s}", .{repair_usage});
        std.process.exit(@intFromEnum(ExitCode.usage_error));
    }
    if (dangling) {
        if (target == null or !confirmed) {
            std.debug.print("Error: --dangling-relationships needs --target <new dir> and --confirm. Nothing was written.\n", .{});
            std.process.exit(@intFromEnum(ExitCode.usage_error));
        }
        return repairDangling(allocator, data_dir_flag, target.?, not_encrypted);
    }
    if (target != null or confirmed or not_encrypted) {
        std.debug.print("Error: --target, --confirm and --removed-file-not-encrypted belong to --dangling-relationships; nothing was changed.\n", .{});
        std.process.exit(@intFromEnum(ExitCode.usage_error));
    }
    if (!acknowledged) {
        std.debug.print("Error: repair rewrites store pages; back up the data directory first and pass --i-have-a-backup. Nothing was changed.\n", .{});
        std.process.exit(@intFromEnum(ExitCode.usage_error));
    }

    const data_dir = cli_auth.resolveCliDataDir(allocator, data_dir_flag) catch |err| {
        std.debug.print("Error: cannot resolve the data directory ({s}); nothing was changed.\n", .{@errorName(err)});
        std.process.exit(@intFromEnum(ExitCode.general_error));
    };
    defer allocator.free(data_dir);
    const key = loadTdeKeyOrExit(allocator, "nothing was changed.") orelse {
        std.debug.print("Error: repair --tde-page-tail needs GEODE_TDE_KEY (the store's page-encryption key; a store without page encryption has nothing to repair). Nothing was changed.\n", .{});
        std.process.exit(@intFromEnum(ExitCode.general_error));
    };
    var lock = data_dir_lock.DataDirLock.acquireWithTimeout(allocator, data_dir, data_dir_lock.timeoutFromEnv()) catch |err| {
        if (err == error.DataDirLocked) {
            const holder = data_dir_lock.readHolderPid(allocator, data_dir) orelse -1;
            std.debug.print("Error: data directory is locked by pid {d} ({s}); stop the server and retry. Nothing was changed.\n", .{ holder, data_dir });
        } else {
            std.debug.print("Error: cannot lock the data directory {s} ({s}); nothing was changed.\n", .{ data_dir, @errorName(err) });
        }
        std.process.exit(@intFromEnum(ExitCode.general_error));
    };
    const ok = runTdePageTailRepair(allocator, data_dir, key);
    lock.release();
    std.process.exit(if (ok) @intFromEnum(ExitCode.success) else @intFromEnum(ExitCode.general_error));
}

/// `--dangling-relationships`: a copy in `target`.
fn repairDangling(allocator: std.mem.Allocator, data_dir_flag: ?[]const u8, target: []const u8, clear_text: bool) !void {
    const failure = @intFromEnum(ExitCode.general_error);
    const data_dir = cli_auth.resolveCliDataDir(allocator, data_dir_flag) catch |err| {
        std.debug.print("Error: cannot resolve the data directory ({s}); nothing was written.\n", .{@errorName(err)});
        std.process.exit(failure);
    };
    defer allocator.free(data_dir);
    std.Io.Dir.cwd().access(std.Io.Threaded.global_single_threaded.io(), data_dir, .{}) catch |err| {
        std.debug.print("Error: cannot open the data directory {s} ({s}); nothing was written.\n", .{ data_dir, @errorName(err) });
        std.process.exit(failure);
    };
    const key = loadTdeKeyOrExit(allocator, "nothing was written.");
    var lock = data_dir_lock.DataDirLock.acquireReadOnly(allocator, data_dir, data_dir_lock.timeoutFromEnv()) catch |err| {
        if (err == error.DataDirLocked) {
            const holder = data_dir_lock.readHolderPid(allocator, data_dir) orelse -1;
            std.debug.print("Error: data directory is locked by pid {d} ({s}); stop the server and retry. Nothing was written.\n", .{ holder, data_dir });
        } else {
            std.debug.print("Error: cannot lock the data directory {s} ({s}); nothing was written.\n", .{ data_dir, @errorName(err) });
        }
        std.process.exit(failure);
    };
    var outcome = geode.dangling_repair.repair(allocator, data_dir, target, .{ .key = key, .clear_text = clear_text }) catch |err| {
        const why = switch (err) {
            error.ClearTextNotAllowed => "the store is encrypted, and the file with the removed relationships would not be; --removed-file-not-encrypted allows that",
            error.ClusterMember => "it is the store of a cluster member",
            error.OpenTransactions => "it has open transactions; start the server on it and stop it cleanly first",
            error.RemovedFileExists => "<target>.removed-relationships.jsonl exists, and it is not overwritten",
            error.NodeRecordMissing => "a relationship leads to a node without a record, which is damage and no deleted node (geode storage verify names what is damaged)",
            error.TargetNotEmpty => "--target exists and is not an empty directory",
            error.TargetInsideStore => "--target and the data directory must not contain each other",
            error.TargetParentMissing => "the directory --target is to be made in does not exist",
            error.SourceUnreadable => "the file system cannot read the files named above",
            error.NoSpaceLeft => "not enough free space beside --target",
            else => @errorName(err),
        };
        std.debug.print("Error: nothing was written: {s}. The data directory {s} was not changed.\n", .{ why, data_dir });
        std.process.exit(failure);
    };
    if (lock) |*l| l.release();
    defer outcome.deinit();
    if (outcome.left_in_security > 0) std.debug.print("{d} relationships of __geode_security should be checked; that graph is copied as it is (geode storage verify names them).\n", .{outcome.left_in_security});
    if (outcome.written) {
        std.debug.print("The copy is in {s}, without {d} relationships that led from or to deleted nodes, and every record of it was read. Start the server on it, and keep {s} until you have checked it.\nThe removed relationships are in {s}\n", .{ target, outcome.removed, data_dir, outcome.file });
        std.process.exit(@intFromEnum(ExitCode.success));
    }
    if (outcome.check) |*check| {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        try check.writeText(&aw.writer);
        std.debug.print("Error: the store has other damage too:\n{s}", .{aw.written()});
    } else {
        std.debug.print("Error: no relationship of this store that this repair may remove leads from or to a deleted node.\n", .{});
    }
    std.debug.print("Nothing was written. The data directory {s} was not changed.\n", .{data_dir});
    std.process.exit(failure);
}

/// Scan (before opening anything), repair, scan again; print
/// {"before":..,"repaired":..,"after":..}. True when the after-scan is clean.
fn runTdePageTailRepair(allocator: std.mem.Allocator, data_dir: []const u8, key: [32]u8) bool {
    var before = tde_page_tail.scan(allocator, data_dir, key) catch |err| {
        std.debug.print("Error: cannot read the store files in {s} ({s}); nothing was changed.\n", .{ data_dir, @errorName(err) });
        return false;
    };
    defer before.deinit();
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;
    w.writeAll("{\"before\":") catch return false;
    before.writeJson(w, data_dir) catch return false;
    // Printed first, so the record of what was damaged survives a failure.
    writeStdout(aw.written());
    aw.clearRetainingCapacity();

    var summary: tde_page_tail.RepairSummary = .{};
    defer summary.deinit(allocator);
    var repair_err: ?anyerror = null;
    if (!before.ok()) {
        const adapter = graph_store.openDetachedAdapter(allocator, data_dir) catch |err| {
            std.debug.print("\nError: cannot open the store in {s} ({s}); nothing was repaired.\n", .{ data_dir, @errorName(err) });
            return false;
        };
        summary = tde_page_tail.repair(allocator, adapter, &before) catch |err| blk: {
            repair_err = err;
            break :blk summary;
        };
        adapter.checkpointAll() catch |err| {
            if (repair_err == null) repair_err = err;
        };
        adapter.deinit();
    }
    w.writeAll(",\"repaired\":") catch return false;
    summary.writeJson(w) catch return false;
    if (repair_err) |err| {
        w.print(",\"error\":\"{s}\"}}\n", .{@errorName(err)}) catch return false;
        writeStdout(aw.written());
        std.debug.print("Error: the repair failed ({s}); restore the backup.\n", .{@errorName(err)});
        return false;
    }
    var after = tde_page_tail.scan(allocator, data_dir, key) catch |err| {
        w.writeAll("}\n") catch {};
        writeStdout(aw.written());
        std.debug.print("Error: cannot re-read the store files in {s} ({s}).\n", .{ data_dir, @errorName(err) });
        return false;
    };
    defer after.deinit();
    w.writeAll(",\"after\":") catch return false;
    after.writeJson(w, data_dir) catch return false;
    w.writeAll("}\n") catch return false;
    writeStdout(aw.written());
    if (!after.ok()) std.debug.print("Some damage is not repairable (see \"after\").\n", .{});
    // LIVE-E: a store with a graph that cannot be read is not repaired.
    var report = geode.store_verify.verify(allocator, data_dir, .{}) catch |err| {
        std.debug.print("Error: the store could not be verified after the repair ({s}); run geode storage verify.\n", .{@errorName(err)});
        return false;
    };
    defer report.deinit();
    if (!report.ok()) {
        aw.clearRetainingCapacity();
        report.writeText(w) catch return false;
        std.debug.print("Error: this repair does not mend all of the store:\n{s}", .{aw.written()});
        return false;
    }
    return after.ok();
}
