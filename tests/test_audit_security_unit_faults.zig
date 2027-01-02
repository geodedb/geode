// Audit 2026-12-22, SEC-WC review: a security change whose engine call fails.
//
// `security_unit.Unit.close` committed again after a commit that had failed,
// so a user, role, grant or policy change that was stored in part was sealed
// as committed: the next start was refused (AUTH TAMPER DETECTED). A drop, a
// revoke, a password or an enable / disable answered as failed was stored, and
// the audit log called failed changes successes. A unit that does not commit
// is now rolled back.
//
// Every kind of change runs with each of its engine calls (a write, the start
// or commit of an engine transaction, an undo log record) failing once, and
// with that call and every one after it failing. After the next start the
// store holds the change if it was answered as done and nothing of it if not,
// the chain verifies, the running manager agreed unless the graph was
// quarantined, and the audit log says the same.
//
// CANARY: REQ=REQ-AUDIT-SECWC-UNIT-ROLLBACK; FEATURE="GQL Auth DDL Persistence"; ASPECT=EveryEngineCallFails; STATUS=TESTED; TEST=tests/test_audit_security_unit_faults.zig; OWNER=security; UPDATED=2026-12-23

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const Agm = @import("auth_graph_manager").AuthGraphManager;
const test_scratch = @import("test_scratch.zig");
const graph_store = geode.graph_store;
const execution = geode.execution;
const audit = geode.security.audit;
const undo = geode.txn_durable_undo;
const faults = geode.statement_undo.test_unit_faults;
const io = std.Io.Threaded.global_single_threaded.io();
const a = testing.allocator;

const KEY = [_]u8{0x5c} ** 32;
const builtins = [_][]const u8{ "admin", "readwrite", "readonly" };
const for_good = std.math.maxInt(u32);

const Kind = enum { create_role, drop_role, create_policy, alter_policy, drop_policy, add_rls, remove_rls, create_user, drop_user, password, disable, enable, set_role, grant, revoke, fle_grant, fle_revoke };

fn deny(label: []const u8) Agm.RlsRestriction {
    return .{ .kind = .rls_deny, .graph = "default", .label = label, .subject = "u" };
}

fn setup(m: *Agm) !void {
    _ = try m.createUserWithRole(&KEY, "u", "", "hash-old-000000", false, "readwrite");
    _ = try m.createUserWithRole(&KEY, "off", "", "hash-off-000000", false, "readonly");
    try m.setActiveWriteThrough(&KEY, "off", false);
    _ = try m.createRole(&KEY, "r", "");
    _ = try m.createPolicy(&KEY, "p", "default", 0, true, "true", true);
    try m.persistRlsRestriction(&KEY, deny("Old"));
    const uid = (try m.findUserIdByName("u")).?;
    try m.grantGraphPermissionsWriteThrough(&KEY, null, uid, "g", &.{ 0, 1 });
    try m.grantUserFleRole(&KEY, uid, "pii");
}

fn change(m: *Agm, kind: Kind) !void {
    const uid = (try m.findUserIdByName("u")).?;
    switch (kind) {
        .create_role => _ = try m.createRole(&KEY, "newrole", ""),
        .drop_role => try m.removeRole(&KEY, (try m.findRoleIdByName("r")).?),
        .create_policy => _ = try m.createPolicy(&KEY, "newp", "default", 0, true, "true", true),
        .alter_policy => try m.alterPolicy(&KEY, "p", false, "renamed"),
        .drop_policy => try m.dropPolicy(&KEY, "p"),
        .add_rls => try m.persistRlsRestriction(&KEY, deny("New")),
        .remove_rls => try m.removeRlsRestriction(&KEY, deny("Old")),
        .create_user => _ = try m.createUserWithRole(&KEY, "new", "", "hash-new-000000", false, "readonly"),
        .drop_user => try m.deleteUserWriteThrough(&KEY, "u"),
        .password => try m.updatePasswordWriteThrough(&KEY, "u", "hash-changed-11"),
        .disable => try m.setActiveWriteThrough(&KEY, "u", false),
        .enable => try m.setActiveWriteThrough(&KEY, "off", true),
        .set_role => try m.setBuiltinRoleWriteThrough(&KEY, "u", "readonly", &builtins),
        .grant => try m.grantGraphPermissionsWriteThrough(&KEY, null, uid, "h", &.{ 0, 2 }),
        .revoke => _ = try m.revokeGraphPermissionWriteThrough(&KEY, null, uid, "g", 1),
        .fle_grant => try m.grantUserFleRole(&KEY, uid, "phi"),
        .fle_revoke => _ = try m.revokeUserFleRole(&KEY, uid, "pii"),
    }
}

fn lessStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

/// What the security records say, one per line, sorted.
fn records(m: *Agm) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const t = arena.allocator();
    var lines: std.ArrayList([]const u8) = .empty;
    for (try m.storage.cachedUserIds(t)) |uid| {
        const u = m.storage.getUser(uid).?;
        try lines.append(t, try std.fmt.allocPrint(t, "user {s} active={} hash={s} version={d}", .{ u.getUsername(), u.is_active, u.getPasswordHash(), u.auth_version }));
        for (try m.storage.listUserRoleIds(t, uid)) |rid| try lines.append(t, try std.fmt.allocPrint(t, "has {s} {d}", .{ u.getUsername(), rid }));
    }
    var roles = m.storage.roleIterator();
    while (roles.next()) |r| try lines.append(t, try std.fmt.allocPrint(t, "role {d} {s}", .{ r.id, r.getName() }));
    var policies = m.storage.policyIterator();
    while (policies.next()) |p| try lines.append(t, try std.fmt.allocPrint(t, "policy {s} enabled={} table={s}", .{ p.getName(), p.enabled, p.getTable() }));
    for (try m.storage.listGraphGrants(t)) |g| try lines.append(t, try std.fmt.allocPrint(t, "grant {d} {s} {d}", .{ g.user_id, g.getGraphName(), g.action }));
    for (try m.storage.listFleRoleGrants(t)) |g| try lines.append(t, try std.fmt.allocPrint(t, "fle {d} {s}", .{ g.user_id, g.role }));
    std.mem.sort([]const u8, lines.items, {}, lessStr);
    return std.mem.join(a, "\n", lines.items);
}

const World = struct {
    scratch: test_scratch.ScratchDir,
    data: []u8,
    log_no: u32 = 0,
    m: ?Agm = null,

    fn create() !World {
        var scratch = try test_scratch.ScratchDir.create("secunit-faults");
        errdefer scratch.remove();
        const data = try std.fmt.allocPrint(a, "{s}/data", .{scratch.path()});
        errdefer a.free(data);
        try std.Io.Dir.cwd().createDirPath(io, data);
        return .{ .scratch = scratch, .data = data };
    }

    fn remove(self: *World) void {
        a.free(self.data);
        self.scratch.remove();
    }

    /// As a server's start: the undo log's recovery, then the manager.
    fn open(self: *World) !void {
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        const store = try graph_store.initGlobalStore(a, self.data);
        const l = try undo.Log.open(a, self.data, null);
        const recovered = try undo.recoverAtStartup(l, store);
        undo.install(l);
        try testing.expectEqual(@as(usize, 0), recovered.failed_entries);
        _ = try execution.ensureCatalogInstance(a);
        self.m = try Agm.init(std.heap.smp_allocator, store);
    }

    fn renew(self: *World) !void {
        self.close();
        self.remove();
        self.* = try World.create();
        try self.open();
        try setup(&self.m.?);
    }

    fn close(self: *World) void {
        if (self.m) |*m| m.deinit();
        self.m = null;
        if (undo.uninstall()) |l| l.close();
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        graph_store.setDataDirOverride(a, null);
    }
};

fn quarantined() bool {
    const mg = graph_store.getGlobalAdapter().?.engines.get(graph_store.SECURITY_GRAPH_NAME).?;
    return mg.quarantine.load(.acquire) != 0;
}

const Case = struct { stored: bool, reached: bool };

/// `kind` with `count` engine calls from the `at`th on failing, then a restart.
fn runCase(w: *World, kind: Kind, at: u32, count: u32) !Case {
    const before = try records(&w.m.?);
    defer a.free(before);
    w.log_no += 1;
    const audit_path = try std.fmt.allocPrint(a, "{s}/audit-{d}.jsonl", .{ w.scratch.path(), w.log_no });
    defer a.free(audit_path);
    const logger = try audit.AuditLogger.createHeap(a, .{ .enabled = true, .file_path = audit_path });
    audit.setGlobalAuditLogger(logger);
    faults.arm(at, count);
    const answer = change(&w.m.?, kind);
    const reached = at != 0 and faults.seen.load(.acquire) >= at;
    faults.arm(0, 0);
    audit.setGlobalAuditLogger(null);
    logger.deinit();
    a.destroy(logger);
    const done = if (answer) |_| true else |_| false;

    const refused = quarantined();
    // A quarantined graph answers no reader, also not with "no records".
    if (refused) try testing.expect(std.meta.isError(w.m.?.storage.listGraphGrants(a)));
    const live = if (refused) try a.dupe(u8, "") else try records(&w.m.?);
    defer a.free(live);
    if (!refused) try w.m.?.verifyChain(&KEY);
    const audited = try std.Io.Dir.cwd().readFileAlloc(io, audit_path, a, .limited(1 << 20));
    defer a.free(audited);

    w.close();
    try w.open();
    const after = try records(&w.m.?);
    defer a.free(after);
    w.m.?.verifyChain(&KEY) catch |err| {
        std.debug.print("answered {s}: the next start finds a chain that does not verify: {t}\n", .{ if (done) "done" else "failed", err });
        return err;
    };
    if (!done) try testing.expectEqualStrings(before, after) else try testing.expect(!std.mem.eql(u8, before, after));
    if (!refused) try testing.expectEqualStrings(after, live);

    var entries: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, audited, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "__geode_security") == null) continue;
        entries += 1;
        if ((std.mem.indexOf(u8, line, "success") != null) != done) {
            std.debug.print("answered {s}, audited: {s}\n", .{ if (done) "done" else "failed", line });
            return error.AuditContradictsAnswer;
        }
    }
    try testing.expect(entries > 0);
    return .{ .stored = done, .reached = reached };
}

fn everyCallFails(kinds: []const Kind) !void {
    var wrong: usize = 0;
    for (kinds) |kind| {
        var w = try World.create();
        defer w.remove();
        try w.open();
        defer w.close();
        try setup(&w.m.?);
        var cases: u32 = 0;
        for ([_]u32{ 1, for_good }) |count| {
            var at: u32 = 1;
            while (true) : (at += 1) {
                const case = runCase(&w, kind, at, count) catch |err| {
                    std.debug.print("{t}: engine call {d} failing ({s}): {t}\n", .{ kind, at, if (count == 1) "once" else "and all after it", err });
                    wrong += 1;
                    cases += 1;
                    if (wrong >= 40) return error.WrongAnswers;
                    try w.renew();
                    continue;
                };
                if (!case.reached) break;
                cases += 1;
                // No kind survives a failing engine call.
                try testing.expect(!case.stored);
            }
            // Without a fault the change was made: take the store anew.
            try w.renew();
        }
        std.debug.print("{t}: {d} faults\n", .{ kind, cases });
        try testing.expect(cases > 10);
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "SEC-WC: roles and policies: whichever engine call fails, the answer is true, the chain verifies and the next start works" {
    try everyCallFails(&.{ .create_role, .drop_role, .create_policy, .alter_policy, .drop_policy, .add_rls, .remove_rls });
}

test "SEC-WC: users: whichever engine call fails, the answer is true, the chain verifies and the next start works" {
    try everyCallFails(&.{ .create_user, .drop_user, .password, .disable, .enable, .set_role });
}

test "SEC-WC: grants: whichever engine call fails, the answer is true, the chain verifies and the next start works" {
    try everyCallFails(&.{ .grant, .revoke, .fle_grant, .fle_revoke });
}
