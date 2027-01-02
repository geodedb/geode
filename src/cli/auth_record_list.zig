//! What `geode auth reseal` signs, for the operator to compare.
const std = @import("std");
const geode = @import("geode");
const AuthGraphManager = @import("cli_auth_helpers.zig").AuthGraphManager;

// CANARY: REQ=REQ-AUDIT-SECWC-RESEAL-LISTS; FEATURE="AuthInitCLI"; ASPECT=ResealListsRights; STATUS=TESTED; TEST=tests/test_audit_security_ddl_concurrency.zig; OWNER=cli; UPDATED=2026-12-24
/// Every user with its role, per-graph grants and FLE roles, every custom
/// role, the grants of no user, and the number of the other records. Names
/// come from the store: control characters are shown as '?'.
pub fn write(allocator: std.mem.Allocator, mgr: *AuthGraphManager, w: *std.Io.Writer) !void {
    const hold = try mgr.holdRecordsForRead();
    defer hold.release();
    const grants = try mgr.listGraphGrants(allocator);
    defer allocator.free(grants);
    const fle = try mgr.listFleRoleGrants(allocator);
    defer allocator.free(fle);
    const roles = try mgr.listRoles(allocator);
    defer allocator.free(roles);
    var ids: std.ArrayList(u64) = .empty;
    defer ids.deinit(allocator);

    var it = mgr.storage.userIterator();
    while (it.next()) |u| {
        try ids.append(allocator, u.id);
        try w.writeAll("user ");
        try name(w, u.getUsername());
        try w.print(": role {s}{s}\n", .{ geode.security.role_resolver.resolveRoleFromGraph(mgr.storage.store, u.*).toString(), if (u.is_active) "" else ", disabled" });
        for (grants) |*g| if (g.user_id == u.id) try grant(w, g);
        for (fle) |*g| if (g.user_id == u.id) try fleRole(w, g);
    }
    for (grants) |*g| if (std.mem.indexOfScalar(u64, ids.items, g.user_id) == null) {
        try w.print("no user has the id {d}:\n", .{g.user_id});
        try grant(w, g);
    };
    for (fle) |*g| if (std.mem.indexOfScalar(u64, ids.items, g.user_id) == null) {
        try w.print("no user has the id {d}:\n", .{g.user_id});
        try fleRole(w, g);
    };
    for (roles) |r| {
        try w.writeAll("role record ");
        try name(w, r.name);
        try w.writeByte('\n');
    }
    const listed = ids.items.len + grants.len + fle.len + roles.len;
    try w.print("other records (policies, tenant bindings, MFA and others): {d}\n", .{mgr.countAuthRecords() -| listed});
}

/// Every user with its role, as `geode auth sign-roles` signs it.
pub fn writeRoles(mgr: *AuthGraphManager, allocator: std.mem.Allocator, w: *std.Io.Writer) !void {
    const hold = try mgr.holdRecordsForRead();
    defer hold.release();
    var it = mgr.storage.userIterator();
    while (it.next()) |u| {
        try w.writeAll("user ");
        try name(w, u.getUsername());
        try w.print(": role {s}{s}\n", .{ geode.security.role_resolver.resolveRoleFromGraph(mgr.storage.store, u.*).toString(), if (u.is_active) "" else ", disabled" });
        // Other role records take effect as names, and one planted has no id.
        var ids: std.ArrayList(i64) = .empty;
        defer ids.deinit(allocator);
        _ = try geode.security.role_resolver.builtinRoleOfNode(mgr.storage.store, mgr.storage.user_nodes.get(u.id) orelse continue, allocator, &ids);
        if (ids.items.len < 2 and std.mem.indexOfScalar(i64, ids.items, -1) == null) continue;
        try w.writeAll("  leads to several or unknown role records:");
        for (ids.items) |id| {
            try w.writeByte(' ');
            const r = if (id >= 0) mgr.storage.role_cache.get(@intCast(id)) else null;
            if (r) |*role| try name(w, role.getName()) else try w.writeAll("(no role record)");
        }
        try w.writeByte('\n');
    }
}

fn grant(w: *std.Io.Writer, g: anytype) !void {
    try w.writeAll("  grant ");
    switch (g.action) {
        0 => try w.writeAll("READ"),
        1 => try w.writeAll("WRITE"),
        2 => try w.writeAll("SCHEMA"),
        else => |a| try w.print("of an unknown kind ({d})", .{a}),
    }
    try w.writeAll(" on graph ");
    try name(w, g.getGraphName());
    try ending(w, g.in_force);
}

fn fleRole(w: *std.Io.Writer, g: anytype) !void {
    try w.writeAll("  FLE role ");
    try name(w, g.role);
    try ending(w, g.in_force);
}

fn ending(w: *std.Io.Writer, in_force: bool) !void {
    try w.writeAll(if (in_force) "\n" else " (not in force: older than the user)\n");
}

fn name(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeByte('\'');
    for (text) |c| try w.writeByte(if (std.ascii.isPrint(c)) c else '?');
    try w.writeByte('\'');
}
