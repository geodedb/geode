// Every procedure, and the node and edge ids it returns.
//
// The transports no longer take a column named `nodeId` for node ids when a
// YIELD or RETURN made it, so each procedure must return only ids the session
// may see. The walk reads the registry the dispatch uses. It runs every
// procedure; the ids are found by value (they are 64-bit and time-based, so
// no count or score equals one) in every column, list and map, and by column
// name.
//
// CANARY: REQ=REQ-AUDIT-ROWSEC-PROCEDURE-IDS; FEATURE="RLS Algorithm Filtering"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_rowsec_procedure_ids.zig; OWNER=security; UPDATED=2026-12-23

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const h = @import("rls_session_harness.zig");

const execution = geode.execution;
const graph_store = geode.graph_store;
const procedure_ids = execution.procedure_ids;
const registry = execution.procedure_registry;
const Value = h.Value;
const rls = @import("rls");
const rls_types = @import("rls_types");
const policy_catalog = geode.security.policy_catalog;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
const user_mgmt = geode.user_management;
const auth_graph_manager = @import("auth_graph_manager");
const AuthGraphManager = auth_graph_manager.AuthGraphManager;

/// Arguments for the procedures that need some: {a} and {h} are the ids of a
/// visible and of the hidden node. The walk calls these first, in this order
/// (a user is created before it is shown), then the others with none.
const arguments = [_]struct { []const u8, []const u8 }{
    .{ "algo.bfs.stream", "{a}, {maxDepth: 2}" },
    .{ "bfs", "{a}, {maxDepth: 2}" },
    .{ "algo.dfs.stream", "{a}, {maxDepth: 2}" },
    .{ "dfs", "{a}, {maxDepth: 2}" },
    .{ "algo.dijkstra.stream", "{a}, {h}, 'w'" },
    .{ "algo.shortestpath.dijkstra", "{a}, {h}, 'w'" },
    .{ "dijkstra", "{a}, {h}, 'w'" },
    .{ "geode.fts.search", "'docs', 'apple'" },
    .{ "geode.fts.phrase", "'docs', 'apple pie'" },
    .{ "geode.fts.proximity", "'docs', 'apple pie', 3" },
    .{ "geode.fts.rebuild", "'docs'" },
    .{ "geode.ts.insert", "1, 'm', 1000, 5" },
    .{ "geode.ts.insert_many", "1, 'm', [[2000, 6], [3000, 7]]" },
    .{ "geode.ts.range", "1, 'm', 0, 9000" },
    .{ "geode.ts.last", "1, 'm'" },
    .{ "geode.ts.bucket_avg", "1, 'm', 0, 9000, 1" },
    .{ "geode.ts.sample_by", "1, 'm', 1000, 0, 9000, 'avg'" },
    .{ "geode.tenant.create", "'t9'" },
    .{ "geode.tenant.show", "'t9'" },
    .{ "geode.tenant.set_quota", "'t9', 5, 5, 5, 5" },
    .{ "geode.tenant.backfill_edge_tags", "true" },
    .{ "geode.rls.add_deny_policy", "'other', 'L', 'u9'" },
    .{ "geode.rls.remove_deny_policy", "'other', 'L', 'u9'" },
    .{ "geode.rls.add_attribute_policy", "'other', 'L', 'cls', 'team'" },
    .{ "geode.rls.remove_attribute_policy", "'other', 'L', 'cls', 'team'" },
    .{ "geode.auth.user_create", "'u9', '" ++ password ++ "', 'u9@example.invalid', 'user'" },
    .{ "geode.auth.user_show", "'u9'" },
    .{ "geode.auth.user_disable", "'u9'" },
    .{ "geode.auth.user_enable", "'u9'" },
    .{ "geode.tenant.grant", "'u9', 't9'" },
    .{ "geode.tenant.revoke", "'u9', 't9'" },
    .{ "geode.auth.user_assign_role", "'u9', 'readonly'" },
    .{ "geode.auth.user_set_attribute", "'u9', 'team', 'x'" },
    .{ "geode.auth.user_remove_attribute", "'u9', 'team'" },
    .{ "geode.auth.user_permissions", "'u9'" },
    .{ "geode.auth.user_change_password", "'u9', '" ++ password ++ "', '" ++ password ++ " Two'" },
    .{ "geode.auth.user_reset_password", "'u9', '" ++ password ++ " Three'" },
    .{ "geode.auth.mfa_setup", "'u9'" },
    .{ "geode.auth.role_create", "'r9', 'text'" },
    .{ "geode.auth.policy_create", "'p9', 'other', 'true'" },
    .{ "geode.auth.policy_delete", "'p9'" },
    .{ "geode.auth.grant_list", "'u9'" },
    .{ "geode.fle.configurefield", "'Other', 'f'" },
    .{ "geode.fle.grantplaintext", "'Other', 'f', 'r9'" },
    .{ "geode.fle.revokeplaintext", "'Other', 'f', 'r9'" },
    .{ "geode.fle.grantrole", "'u9', 'r9'" },
    .{ "geode.fle.revokerole", "'u9', 'r9'" },
    .{ "geode.fle.getfieldconfig", "'Other', 'f'" },
    .{ "geode.fle.migrateencrypt", "'Other', 'f'" },
    .{ "geode.tenant.drop", "'t9'" },
    .{ "geode.auth.role_delete", "'r9'" },
    .{ "geode.auth.user_delete", "'u9'" },
    .{ "cdc.enable", "" },
    .{ "cdc.start", "" },
    .{ "cdc.subscribe", "" },
    .{ "cdc.status", "" },
    .{ "cdc.export_diagnostics", "" },
    .{ "cdc.get_guardrail_status", "" },
    .{ "cdc.reset_guardrails", "" },
    .{ "cdc.stop", "" },
    .{ "cdc.disable", "" },
};

fn argumentsOf(name: []const u8) ?[]const u8 {
    for (arguments) |a| if (std.mem.eql(u8, a[0], name)) return a[1];
    return null;
}

/// Every registered name once, those of `arguments` first.
fn walkOrder(aa: std.mem.Allocator) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (arguments) |a| try out.append(aa, a[0]);
    for (registry.registered) |group| for (group) |name| {
        if (argumentsOf(name) == null) try out.append(aa, name);
    };
    return out.items;
}

const password = "Correct Horse Battery Staple Nine";

/// Procedures this process cannot run, whose columns were read in the source.
const not_run = std.StaticStringMap([]const u8).initComptime(.{
    .{ "audit.get_merkle_digests", "needs a server's audit log: root_hash, leaf_count, tree_height" },
    .{ "audit.cleanup_log_files", "needs a server's audit log: success, files_deleted, space_freed_bytes" },
    .{ "geode.auth.apikey_create", "always refused (no key store)" },
    .{ "geode.auth.apikey_list", "always refused (no key store)" },
    .{ "geode.auth.apikey_revoke", "always refused (no key store)" },
    .{ "geode.auth.apikey_check_scope", "always refused (no key store)" },
    .{ "geode.auth.grant", "needs a server's security graph: status" },
    .{ "geode.auth.revoke", "needs a server's security graph: status" },
    .{ "geode.auth.mfa_verify", "needs a TOTP code: status" },
    .{ "geode.auth.mfa_enable", "needs a TOTP code: status, username" },
    .{ "geode.auth.mfa_disable", "needs a TOTP code: status, username" },
    .{ "geode.auth.user_import", "needs a password hash: status" },
});

/// Is `column` the name of a node or edge id, or of what holds some?
fn namesIds(column: []const u8) bool {
    for ([_][]const u8{ "tenant_id", "page_id", "backup_id", "user_id", "last_seq_id" }) |other| if (std.ascii.eqlIgnoreCase(column, other)) return false;
    for ([_][]const u8{ "_id", "_ids", "Id", "Ids" }) |end| if (std.mem.endsWith(u8, column, end)) return true;
    for ([_][]const u8{ "id", "ids", "node", "nodes", "edge", "edges", "relationship", "relationships", "source", "target", "from", "to", "start", "end", "path", "paths", "neighbor", "neighbors", "neighbour", "neighbours", "vertex", "vertices", "entity", "entities", "hit", "hits", "member", "members" }) |name| {
        if (std.ascii.eqlIgnoreCase(column, name)) return true;
    }
    return false;
}

/// Does `v` hold one of `ids`, alone, in a list, a map, a path or a text?
fn holdsId(v: Value, ids: []const u64) bool {
    switch (v) {
        .Int, .BigInt => |n| for (ids) |id| {
            if (n == @as(i64, @bitCast(id))) return true;
        },
        .Node => |n| return std.mem.indexOfScalar(u64, ids, n.id) != null,
        .Edge => |e| return std.mem.indexOfScalar(u64, ids, e.id) != null,
        .List => |items| for (items) |item| {
            if (holdsId(item, ids)) return true;
        },
        .Map => |map| {
            var it = map.valueIterator();
            while (it.next()) |item| if (holdsId(item.*, ids)) return true;
        },
        .Path => |p| {
            for (p.nodes) |n| if (std.mem.indexOfScalar(u64, ids, n.id) != null) return true;
            for (p.edges) |e| if (std.mem.indexOfScalar(u64, ids, e.id) != null) return true;
        },
        .Str, .Text, .Json, .Bytea => |text| for (ids) |id| {
            var buf: [20]u8 = undefined;
            if (std.mem.indexOf(u8, text, std.fmt.bufPrint(&buf, "{d}", .{id}) catch unreachable) != null) return true;
        },
        else => {},
    }
    return false;
}

fn rowsHoldId(r: execution.ExecutionResult, ids: []const u64) bool {
    for (r.rows) |row| for (row) |v| if (holdsId(v, ids)) return true;
    return false;
}

/// The `geode.rls` callbacks, as the server's: on the engine.
const Denies = struct {
    fn of(ctx: ?*anyopaque) *rls_types.RLSFilterEngine {
        return @ptrCast(@alignCast(ctx.?));
    }
    fn add(ctx: ?*anyopaque, graph: []const u8, label: []const u8, username: []const u8) anyerror!void {
        try of(ctx).addDenyPolicy(graph, label, username);
    }
    fn remove(ctx: ?*anyopaque, graph: []const u8, label: []const u8, username: []const u8) usize {
        const before = of(ctx).policyCount();
        of(ctx).removeDenyPolicy(graph, label, username);
        return before - of(ctx).policyCount();
    }
    fn list(ctx: ?*anyopaque, allocator: std.mem.Allocator) anyerror![]execution.rls_dispatch.ListedPolicy {
        const out = try allocator.alloc(execution.rls_dispatch.ListedPolicy, of(ctx).policies.items.len);
        for (of(ctx).policies.items, out) |p, *o| o.* = .{
            .graph = try allocator.dupe(u8, p.graph),
            .label = try allocator.dupe(u8, p.label),
            .username = try allocator.dupe(u8, p.username),
        };
        return out;
    }
    fn count(ctx: ?*anyopaque) usize {
        return of(ctx).policyCount();
    }
};

/// The user store, the security graph and the tenant registry a server has.
const Admin = struct {
    store: graph_store.GraphStore,
    agm: AuthGraphManager,
    tenants: geode.tenant_registry.TenantRegistry,

    fn init(self: *Admin) !void {
        self.store = try graph_store.GraphStore.init(testing.allocator);
        self.agm = try AuthGraphManager.init(testing.allocator, &self.store);
        self.agm.hmac_key = [_]u8{0x67} ** 32;
        AuthGraphManager.setGlobal(&self.agm);
        user_mgmt.deinitUserStore();
        try user_mgmt.initUserStore(testing.allocator);
        self.tenants = .init(testing.allocator);
        geode.tenant_registry.setGlobalRegistry(&self.tenants);
    }

    fn deinit(self: *Admin) void {
        geode.tenant_registry.setGlobalRegistry(null);
        self.tenants.deinit();
        user_mgmt.deinitUserStore();
        AuthGraphManager.setGlobal(null);
        self.agm.deinit();
        self.store.deinit();
    }
};

const Graph = struct { a: u64, hidden: u64, all: []const u64 };

/// a -> h -> b and a -> c -> b, `h` a :Doc that is also :Hidden, all in the
/// fulltext index; two pairs that hang on `h` alone, so that there are
/// bridges and articulation points.
fn seed(s: *h.Session) !Graph {
    try s.execAs(null, "CREATE (:Doc {s: 'a', t: 'apple pie'})-[:E {w: 1}]->(:Doc:Hidden {s: 'h', t: 'apple pie'})-[:E {w: 1}]->(:Doc {s: 'b', t: 'apple pie'})");
    try s.execAs(null, "CREATE (:Doc {s: 'd', t: 'pie'})");
    try s.execAs(null, "MATCH (x:Doc {s: 'h'}), (y:Doc {s: 'd'}) CREATE (x)-[:E {w: 1}]->(y)");
    try s.execAs(null, "MATCH (x:Doc {s: 'b'}), (y:Doc {s: 'a'}) CREATE (x)-[:E {w: 1}]->(y)");
    try s.execAs(null, "CREATE INDEX docs FOR (n:Doc) ON (n.t) USING fulltext");
    const aa = s.arena.allocator();
    var all: std.ArrayList(u64) = .empty;
    const store = graph_store.getGlobalStore(testing.allocator);
    var nodes = store.nodes.iterator();
    while (nodes.next()) |e| try all.append(aa, e.key_ptr.*);
    var edges = store.edges.iterator();
    while (edges.next()) |e| try all.append(aa, e.key_ptr.*);
    // By value an id must be no count.
    for (all.items) |id| if (id < 1_000_000_000) return error.SmallId;
    return .{ .a = try s.idOf("a"), .hidden = try s.idOf("h"), .all = all.items };
}

fn fill(aa: std.mem.Allocator, template: []const u8, g: Graph) ![]const u8 {
    const with_a = try std.mem.replaceOwned(u8, aa, template, "{a}", try std.fmt.allocPrint(aa, "{d}", .{g.a}));
    return std.mem.replaceOwned(u8, aa, with_a, "{h}", try std.fmt.allocPrint(aa, "{d}", .{g.hidden}));
}

fn call(aa: std.mem.Allocator, name: []const u8, g: Graph) ![]const u8 {
    return std.fmt.allocPrint(aa, "CALL {s}({s})", .{ name, try fill(aa, argumentsOf(name) orelse "", g) });
}

test "every registered procedure is classified, and its documented id columns are checked ones" {
    var failures: usize = 0;
    for (registry.registered ++ registry.registered_refused) |group| for (group) |name| {
        if (procedure_ids.classify(name) != null) continue;
        failures += 1;
        std.debug.print("{s} is not classified in src/execution/procedure_ids.zig\n", .{name});
    };
    for (arguments) |a| if (procedure_ids.classify(a[0]) == null) {
        failures += 1;
        std.debug.print("arguments for {s}, which is not a procedure\n", .{a[0]});
    };
    for (procedure_ids.names) |name| {
        const found = outer: for (registry.registered ++ registry.registered_refused) |group| {
            for (group) |n| if (std.mem.eql(u8, n, name)) break :outer true;
        } else false;
        if (found) continue;
        failures += 1;
        std.debug.print("{s} is classified, but no dispatcher has it\n", .{name});
    }
    for (geode.language_metadata.procedures) |p| {
        var buf: [128]u8 = undefined;
        const class = procedure_ids.classify(std.ascii.lowerString(&buf, p.name));
        for (p.columns) |c| if (namesIds(c.name) and class != .checked) {
            failures += 1;
            std.debug.print("{s}: the documented column {s} holds ids, the procedure is {?}\n", .{ p.name, c.name, class });
        };
    }
    try testing.expectEqual(@as(usize, 0), failures);
}

test "a procedure classified as without ids returns none, by value and by column name" {
    var s = try h.Session.init(.no_policy);
    defer s.deinit();
    const g = try seed(&s);
    const aa = s.arena.allocator();
    s.ctx.role = .Admin;
    s.ctx.user = "operator";
    var admin: Admin = undefined;
    try admin.init();
    defer admin.deinit();
    // What a server has: the policy engines and catalog, a time-series store.
    var engine = rls_types.RLSFilterEngine.init(testing.allocator);
    defer engine.deinit();
    rls_types.setGlobalRLSFilterEngine(&engine);
    defer rls_types.setGlobalRLSFilterEngine(null);
    execution.rls_dispatch.setCallbacks(.{
        .ctx = &engine,
        .add_deny_fn = Denies.add,
        .remove_deny_fn = Denies.remove,
        .list_deny_fn = Denies.list,
        .policy_count_fn = Denies.count,
    });
    defer execution.rls_dispatch.resetCallbacks();
    var expressions = try rls.RLSEngine.init(testing.allocator);
    defer expressions.deinit();
    rls_types.setGlobalExprRLSEngine(@ptrCast(&expressions));
    defer rls_types.setGlobalExprRLSEngine(null);
    var catalog = policy_catalog.PolicyCatalog.init(testing.allocator);
    defer catalog.deinit();
    policy_catalog.setGlobalCatalog(&catalog);
    defer policy_catalog.clearGlobalCatalog();
    var series = geode.timeseries.Store.init(testing.allocator);
    defer series.deinit();
    geode.eval.setGlobalTimeseriesStore(&series);
    defer geode.eval.setGlobalTimeseriesStore(null);
    const flags = geode.util_feature_flags.global();
    flags.mfa.enableForTests();
    defer flags.mfa.disableForTests();

    var failures: usize = 0;
    for (try walkOrder(aa)) |name| {
        if (procedure_ids.classify(name) != .no_ids or not_run.has(name)) continue;
        const q = try call(aa, name, g);
        // The key is for the self-tests of encryption only: the store is open.
        const tde = std.mem.startsWith(u8, name, "tde.");
        if (tde) {
            flags.tde.enableForTests();
            _ = setenv("GEODE_TDE_KEY", "42" ** 32, 1);
        }
        defer if (tde) {
            _ = unsetenv("GEODE_TDE_KEY");
            flags.tde.disableForTests();
        };
        const r = s.run(q) catch |err| {
            failures += 1;
            std.debug.print("{s}: {s}; not run, so not shown to return no ids\n", .{ q, @errorName(err) });
            continue;
        };
        for (r.columns) |c| if (namesIds(c)) {
            failures += 1;
            std.debug.print("{s}: the column {s} is named as one of ids\n", .{ q, c });
        };
        if (rowsHoldId(r, g.all)) {
            failures += 1;
            std.debug.print("{s}: a row holds a node or edge id\n", .{q});
        }
    }
    // The refused ones return nothing.
    for (registry.registered_refused) |group| for (group) |name| {
        if (s.run(try call(aa, name, g))) |_| {
            failures += 1;
            std.debug.print("{s} is listed as refused and ran\n", .{name});
        } else |_| {}
    };
    try testing.expectEqual(@as(usize, 0), failures);
}

test "a checked procedure returns no id of a hidden node, also when its walk saw the node" {
    var s = try h.Session.init(.label_policy);
    defer s.deinit();
    const g = try seed(&s);
    const aa = s.arena.allocator();
    var before: std.StringHashMap(bool) = .init(aa);
    for (try walkOrder(aa)) |name| {
        if (procedure_ids.classify(name) != .checked) continue;
        try before.put(name, rowsHoldId(try s.run(try call(aa, name, g)), &.{g.hidden}));
    }
    try s.restrict("Hidden");
    var failures: usize = 0;
    for (try walkOrder(aa)) |name| {
        if (procedure_ids.classify(name) != .checked) continue;
        const q = try call(aa, name, g);
        if (!before.get(name).?) {
            failures += 1;
            std.debug.print("{s}: no row held the node's id before the policy, so this shows nothing\n", .{q});
        }
        execution.algo_scope.test_walk_sees_all = true;
        const r = s.run(q);
        execution.algo_scope.test_walk_sees_all = false;
        if (rowsHoldId(try r, &.{g.hidden})) {
            failures += 1;
            std.debug.print("{s}: a row holds the id of a hidden node\n", .{q});
        }
    }
    try testing.expectEqual(@as(usize, 0), failures);
}

test "a hidden id does not get out through a longer statement, a subquery, a UNION arm, a list or a map" {
    var s = try h.Session.init(.label_policy);
    defer s.deinit();
    const g = try seed(&s);
    const aa = s.arena.allocator();
    const queries = [_][]const u8{
        "MATCH (x:Doc {s: 'a'}) CALL algo.bfs.stream(x, {maxDepth: 2}) YIELD path RETURN x.s AS s, path AS p",
        "MATCH (x:Doc {s: 'a'}) CALL algo.degree.stream() YIELD nodeId RETURN collect(nodeId) AS ids",
        "MATCH (x:Doc {s: 'a'}) CALL algo.degree.stream() YIELD nodeId AS y RETURN {k: y} AS map",
        "MATCH (x:Doc {s: 'a'}) CALL geode.fts.search('docs', 'apple') YIELD node RETURN collect(node) AS ids",
        "CALL { MATCH (x:Doc {s: 'a'}) CALL algo.degree.stream() YIELD nodeId RETURN nodeId AS y } RETURN y",
        "CALL { MATCH (x:Doc {s: 'a'}) CALL algo.degree.stream() YIELD nodeId RETURN nodeId AS y } WITH collect(y) AS ids RETURN ids",
        "MATCH (x:Doc {s: 'a'}) RETURN 1 AS y UNION ALL MATCH (x:Doc {s: 'a'}) CALL algo.degree.stream() YIELD nodeId RETURN nodeId AS y",
        "CALL algo.degree.stream() YIELD nodeId RETURN collect(nodeId) AS ids",
        "CALL algo.degree.stream() YIELD nodeId RETURN {k: [nodeId]} AS map",
        "CALL algo.dfs.stream({a}, {maxDepth: 2}) YIELD path RETURN collect(path) AS ids",
        "CALL algo.bridges.stream() YIELD sourceId, targetId RETURN sourceId AS x, [targetId] AS y",
        "CALL geode.fts.phrase('docs', 'apple pie') YIELD node RETURN {k: node} AS map",
    };
    var failures: usize = 0;
    for (queries) |template| {
        const q = try fill(aa, template, g);
        const r = s.run(q) catch |err| {
            failures += 1;
            std.debug.print("{s}: {s}\n", .{ q, @errorName(err) });
            continue;
        };
        if (!rowsHoldId(r, &.{g.hidden})) {
            failures += 1;
            std.debug.print("{s}: without a policy no row holds the id, so this shows nothing\n", .{q});
        }
    }
    try s.restrict("Hidden");
    execution.algo_scope.test_walk_sees_all = true;
    defer execution.algo_scope.test_walk_sees_all = false;
    for (queries) |template| {
        const q = try fill(aa, template, g);
        const r = s.run(q) catch continue; // reported above
        if (rowsHoldId(r, &.{g.hidden})) {
            failures += 1;
            std.debug.print("{s}: a row holds the id of a hidden node\n", .{q});
        }
    }
    try testing.expectEqual(@as(usize, 0), failures);
}

test "a procedure that is not classified, or does not check its ids, is refused under a row policy" {
    // Without the Admin gate that both of the unchecked ones have.
    const auth_was = user_mgmt.isAuthEnabled();
    user_mgmt.setAuthEnabled(false);
    defer user_mgmt.setAuthEnabled(auth_was);
    for ([_]h.Mode{ .label_policy, .expr_policy }) |mode| {
        var s = try h.Session.init(mode);
        defer s.deinit();
        const g = try seed(&s);
        const aa = s.arena.allocator();
        s.ctx.user = h.session_user;
        try procedure_ids.requireChecked("algo.new.stream", true, &s.ctx);
        _ = try s.run(try call(aa, "geode.tenant.backfill_edge_tags", g));
        try s.restrict("Hidden");
        try testing.expectError(error.ProcedureIdsNotChecked, procedure_ids.requireChecked("algo.new.stream", true, &s.ctx));
        try testing.expectError(error.ProcedureIdsNotChecked, s.run(try call(aa, "geode.tenant.backfill_edge_tags", g)));
        try testing.expectError(error.ProcedureIdsNotChecked, s.run("CALL cdc.get_events()"));
        try testing.expectError(error.UnknownProcedure, s.run("CALL algo.nosuch.stream()"));
        _ = try s.run("CALL algo.density()");
        // A label deny holds for an Admin, an expression policy does not.
        s.ctx.role = .Admin;
        if (mode == .label_policy) {
            try testing.expectError(error.ProcedureIdsNotChecked, s.run("CALL cdc.get_events()"));
        } else {
            _ = try s.run(try call(aa, "geode.tenant.backfill_edge_tags", g));
        }
    }
}
