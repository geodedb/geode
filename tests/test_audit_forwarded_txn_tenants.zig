// Review of 2026-12-24, round 7: a forwarded user changes something in one
// tenant and then in another, within one transaction. Whichever of the two is
// taken from them, nothing of the transaction may be stored, whatever tenant
// the COMMIT names; the server remembered only the first.
//
// Real `geode serve` processes under strict tenancy, over QUIC and gRPC.
//
// CANARY: REQ=REQ-AUDIT-FORWARDED-IDENTITY; FEATURE="EnvelopeTrustGate"; ASPECT=RevokedTransactionTenants; STATUS=TESTED; TEST=tests/test_audit_forwarded_txn_tenants.zig; OWNER=security; UPDATED=2026-12-24
const std = @import("std");
const builtin = @import("builtin");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");
const geode = @import("geode");
const forwarded = @import("forwarded_fixture.zig");

const testing = std.testing;
const a = testing.allocator;
const ServerState = geode.server_state.ServerState;
const User = forwarded.User;
const Client = forwarded.Client;
const password = "A Passphrase For Fwd Tenants";
const tenants = [_][]const u8{ "acme", "beta", "gamma" };

/// Wrong answers, counted, so one run shows them all.
const Checks = struct {
    about: []const u8 = "",
    taken: []const u8 = "",
    lane: forwarded.Lane = .quic,
    wrong: usize = 0,

    fn says(self: *Checks, c: *Client, user: ?User, query: []const u8, code: []const u8) !void {
        var answer = try c.ask(query, user);
        defer answer.deinit();
        if (std.mem.eql(u8, answer.code(), code)) return;
        self.wrong += 1;
        std.debug.print("{s} ({s} taken) {t}, {?s}: {s}: {s}; expected {s}\n", .{ self.about, self.taken, self.lane, if (user) |u| u.tenant else null, query, answer.code(), code });
    }

    /// How many nodes with `label` each tenant holds.
    fn holds(self: *Checks, c: *Client, label: []const u8, rows: [tenants.len]usize) !void {
        const query = try std.fmt.allocPrint(a, "MATCH (n:{s}) RETURN n.k AS k", .{label});
        defer a.free(query);
        for (tenants, rows) |t, want| {
            var answer = try c.ask(query, boss(t));
            defer answer.deinit();
            if (answer.result.error_code == null and answer.rows() == want) continue;
            self.wrong += 1;
            std.debug.print("{s} ({s} taken) {t}: {s} holds {d} {s} ({s}); expected {d}\n", .{ self.about, self.taken, self.lane, t, answer.rows(), label, answer.code(), want });
        }
    }
};

fn boss(tenant: []const u8) User {
    return .{ .name = "txnboss", .role = "Admin", .tenant = tenant };
}

fn call(checks: *Checks, admin: *Client, comptime verb: []const u8, name: []const u8, tenant: []const u8) !void {
    const q = try std.fmt.allocPrint(a, "CALL geode.tenant." ++ verb ++ "('{s}', '{s}')", .{ name, tenant });
    defer a.free(q);
    try checks.says(admin, null, q, "ok");
}

fn create(checks: *Checks, admin: *Client, tenant: []const u8) !void {
    const q = try std.fmt.allocPrint(a, "CALL geode.tenant.create('{s}')", .{tenant});
    defer a.free(q);
    try checks.says(admin, null, q, "ok");
}

fn login(node: *const forwarded.Node) !Client {
    var c = try node.connect(.quic);
    errdefer c.deinit();
    if (!try c.login(util.defaultUsername(), util.defaultPassword(), null)) return error.HelloRefused;
    return c;
}

/// What the second change does.
const Second = enum { stores, fails, changes_nothing };

test "every tenant a transaction changed counts, not only the first" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir = try scratch.ScratchDir.create("audit-forwarded-txn-tenants");
    defer dir.remove();
    const data = try std.fs.path.join(a, &.{ dir.path(), "data" });
    defer a.free(data);
    var checks: Checks = .{};
    // Rows stored by the lanes: in acme, beta, gamma.
    var stored: [forwarded.lanes.len][tenants.len]usize = @splat(@splat(0));
    {
        var node = try forwarded.Node.startAlone(data, &.{}, &.{"GEODE_STRICT_TENANCY=1"});
        defer node.stop();
        var admin = try login(&node);
        defer admin.deinit();
        for (tenants) |t| try create(&checks, &admin, t);
        inline for (forwarded.lanes, 0..) |lane, l| {
            checks.lane = lane;
            const name = "txntwo" ++ @tagName(lane);
            const label = "Two" ++ @tagName(lane);
            const row = "CREATE (:" ++ label ++ " {k: 1})";
            const one = "RETURN 1 AS x";
            try checks.says(&admin, null, "CREATE USER " ++ name ++ " SET PASSWORD '" ++ password ++ "' ROLE readwrite", "ok");
            for (tenants) |t| try call(&checks, &admin, "grant", name, t);
            var peer = try node.peer(lane, null);
            defer peer.deinit();
            const at = struct {
                fn at(tenant: []const u8) User {
                    return .{ .name = name, .role = "ReadWrite", .tenant = tenant };
                }
            }.at;

            // Changes in acme, then beta, then a request in acme; gamma is
            // only read in.
            for ([_]Second{ .stores, .fails, .changes_nothing }) |second| for (tenants) |taken| {
                checks.about = @tagName(second);
                checks.taken = taken;
                const names = if (std.mem.eql(u8, taken, "acme")) at("beta") else at("acme");
                try checks.says(&peer, at("acme"), "START TRANSACTION", "ok");
                try checks.says(&peer, at("acme"), row, "ok");
                switch (second) {
                    .stores => try checks.says(&peer, at("beta"), row, "ok"),
                    .fails => try checks.says(&peer, at("beta"), "CREATE (:" ++ label ++ " {k: 1 / 0})", "22012"),
                    .changes_nothing => try checks.says(&peer, at("beta"), "MATCH (n:Nobody) SET n.k = 2", "ok"),
                }
                const goes_on = if (second == .fails) "25P02" else "ok";
                try checks.says(&peer, at("gamma"), one, goes_on);
                try checks.says(&peer, names, one, goes_on);
                try call(&checks, &admin, "revoke", name, taken);
                if (second == .fails) {
                    // It is over already, and has nothing to store.
                    try checks.says(&peer, names, "COMMIT", "40000");
                } else if (std.mem.eql(u8, taken, "gamma")) {
                    try checks.says(&peer, names, "COMMIT", "ok");
                    stored[l][0] += 1;
                    if (second == .stores) stored[l][1] += 1;
                } else {
                    try checks.says(&peer, names, "COMMIT", "42501");
                    // The connection is free, and they are told.
                    try checks.says(&peer, boss("gamma"), one, "ok");
                    try checks.says(&peer, names, "COMMIT", "40000");
                }
                try checks.holds(&peer, label, stored[l]);
                try call(&checks, &admin, "grant", name, taken);
            };

            // What a transaction changed ends with it.
            checks.about = "rolled back before";
            checks.taken = "beta";
            try checks.says(&peer, at("acme"), "START TRANSACTION", "ok");
            try checks.says(&peer, at("beta"), row, "ok");
            try checks.says(&peer, at("acme"), "ROLLBACK", "ok");
            try checks.says(&peer, at("acme"), "START TRANSACTION", "ok");
            try checks.says(&peer, at("acme"), row, "ok");
            try call(&checks, &admin, "revoke", name, "beta");
            try checks.says(&peer, at("acme"), "COMMIT", "ok");
            stored[l][0] += 1;
            try checks.holds(&peer, label, stored[l]);

            // Where they only read last does not count, nor does being
            // refused there.
            checks.taken = "gamma";
            for ([_][]const u8{ "last read there", "refused there" }) |how| {
                checks.about = how;
                try checks.says(&peer, at("acme"), "START TRANSACTION", "ok");
                try checks.says(&peer, at("acme"), row, "ok");
                try checks.says(&peer, at("gamma"), one, "ok");
                try call(&checks, &admin, "revoke", name, "gamma");
                if (std.mem.eql(u8, how, "refused there")) try checks.says(&peer, at("gamma"), one, "42501");
                try checks.says(&peer, at("acme"), "COMMIT", "ok");
                stored[l][0] += 1;
                try checks.holds(&peer, label, stored[l]);
                try call(&checks, &admin, "grant", name, "gamma");
            }

            // They read on a graph they then lost. A request that names no
            // graph has nowhere to run: the transaction must not keep the
            // connection. One that names a good graph ends it as they like.
            checks.taken = "graph other";
            if (l == 0) try checks.says(&peer, boss("acme"), "CREATE GRAPH other", "ok");
            var named = at("acme");
            named.graph = "default";
            for ([_][]const u8{ "graph named", "no graph named" }) |how| {
                const is_named = std.mem.eql(u8, how, "graph named");
                checks.about = how;
                try checks.says(&admin, null, "GRANT ALL ON GRAPH other TO " ++ name, "ok");
                try checks.says(&peer, named, "START TRANSACTION", "ok");
                try checks.says(&peer, named, row, "ok");
                try checks.says(&peer, at("acme"), "USE GRAPH other", "ok");
                try checks.says(&peer, at("acme"), "MATCH (n) RETURN n.k AS k", "ok");
                try checks.says(&admin, null, "REVOKE ALL ON GRAPH other FROM " ++ name, "ok");
                if (is_named) {
                    try checks.says(&peer, named, "COMMIT", "ok");
                    stored[l][0] += 1;
                } else {
                    try checks.says(&peer, at("acme"), "COMMIT", "42501");
                    try checks.says(&peer, boss("gamma"), one, "ok");
                    try checks.says(&peer, at("acme"), "ROLLBACK", "ok");
                }
                try checks.holds(&peer, label, stored[l]);
            }
        }
    }
    // Killed and started again.
    checks.about = "after a restart";
    checks.taken = "";
    var node = try forwarded.Node.startAlone(data, &.{}, &.{"GEODE_STRICT_TENANCY=1"});
    defer node.stop();
    var peer = try node.peer(.quic, null);
    defer peer.deinit();
    inline for (forwarded.lanes, 0..) |lane, l| try checks.holds(&peer, "Two" ++ @tagName(lane), stored[l]);
    try testing.expectEqual(@as(usize, 0), checks.wrong);
}

const most_tenants = ServerState.max_txn_tenants;

fn auditedBinds(data: []const u8, name: []const u8) !usize {
    const path = try std.fs.path.join(a, &.{ data, "audit.jsonl" });
    defer a.free(path);
    const log = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(1 << 26));
    defer a.free(log);
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "TENANT_BIND") != null and std.mem.indexOf(u8, line, name) != null) n += 1;
    }
    return n;
}

test "a transaction that changes too many tenants is undone, and checking them is not audited" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir = try scratch.ScratchDir.create("audit-forwarded-many-tenants");
    defer dir.remove();
    const data = try std.fs.path.join(a, &.{ dir.path(), "data" });
    defer a.free(data);
    var node = try forwarded.Node.startAlone(data, &.{}, &.{ "GEODE_STRICT_TENANCY=1", "GEODE_AUDIT_ENABLED=1" });
    defer node.stop();
    var admin = try login(&node);
    defer admin.deinit();
    var checks: Checks = .{ .about = "many" };
    var names: [most_tenants + 1][8]u8 = undefined;
    for (&names, 0..) |*n, i| {
        _ = try std.fmt.bufPrint(n, "many{d:0>4}", .{i});
        try create(&checks, &admin, n);
    }
    inline for (forwarded.lanes) |lane| {
        checks.lane = lane;
        const name = "txnmany" ++ @tagName(lane);
        const row = "CREATE (:Many" ++ @tagName(lane) ++ " {k: 1})";
        try checks.says(&admin, null, "CREATE USER " ++ name ++ " SET PASSWORD '" ++ password ++ "' ROLE readwrite", "ok");
        try call(&checks, &admin, "grant", name, "*");
        var peer = try node.peer(lane, null);
        defer peer.deinit();
        const before = try auditedBinds(data, name);
        var asked: usize = 0;
        for ([_][]const u8{ "COMMIT", "" }) |end| {
            var who: User = .{ .name = name, .role = "ReadWrite", .tenant = &names[0] };
            try checks.says(&peer, who, "START TRANSACTION", "ok");
            asked += 1;
            // Each twice: one that is known takes no place.
            for (names[0..most_tenants]) |*n| for (0..2) |_| {
                who.tenant = n;
                try checks.says(&peer, who, row, "ok");
                asked += 1;
            };
            if (end.len == 0) {
                who.tenant = &names[most_tenants];
                try checks.says(&peer, who, row, "54000");
                try checks.says(&peer, who, "COMMIT", "40000");
                asked += 2;
            } else {
                try checks.says(&peer, who, end, "ok");
                asked += 1;
            }
        }
        // Stored by the first alone.
        var rows = try peer.ask("MATCH (n:Many" ++ @tagName(lane) ++ ") RETURN n.k AS k", .{ .name = name, .role = "ReadWrite", .tenant = &names[0] });
        defer rows.deinit();
        asked += 1;
        try testing.expectEqual(@as(usize, 2), rows.rows());
        // One record a request.
        try testing.expectEqual(asked, try auditedBinds(data, name) - before);
    }
    try testing.expectEqual(@as(usize, 0), checks.wrong);
}

fn changeTwoTenants(allocator: std.mem.Allocator) !void {
    var state: ServerState = .{ .allocator = allocator, .in_txn = true };
    state.session_config = .init(allocator);
    defer state.session_config.?.deinit();
    defer state.clearTxnGraph();
    for ([_][]const u8{ "acme", "beta", "acme" }) |tenant| {
        const cfg = &state.session_config.?;
        const next = try allocator.dupe(u8, tenant);
        if (cfg.tenant_id) |t| allocator.free(t);
        cfg.tenant_id = next;
        try state.noteTxnWrite("default", .{ .create = true });
    }
    try testing.expectEqual(@as(usize, 2), state.txn_tenants.items.len);
    try testing.expectEqualStrings("acme", state.txn_tenants.items[0]);
    try testing.expectEqualStrings("beta", state.txn_tenants.items[1]);
}

test "a change that cannot be remembered for want of memory is an error" {
    try testing.checkAllAllocationFailures(a, changeTwoTenants, .{});
}
