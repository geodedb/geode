// A stored policy that cannot be used must not widen what a user sees.
//
// - A READ or MATCH policy whose USING text does not compile (stored before a
//   grammar change, by another writer, or cut) was skipped by the row filter:
//   an allow such as `owner = current_user()` stopped restricting and every
//   user read every row. It now hides every row in its scope from everyone
//   but an Admin, as an allow and as a deny.
// - A :Policy record with a missing or mistyped property, an unknown kind, no
//   id, an id another record has, or a name or graph longer than its field,
//   and a damaged geode.rls restriction, was left out with a warning, so the
//   restriction it held was gone. It now closes the graph it belongs to to
//   non-Admins (every graph when the graph is unknown).
//
// Both are listed by SHOW POLICIES and geode.auth.policy_list with
// `valid = false` and the `reason`, reported as an ERROR and in the audit log
// at startup, and DROP POLICY takes them away.
//
// CANARY: REQ=REQ-AUDIT-ROWSEC-UNUSABLE-POLICIES; FEATURE="GPS Policy Evaluation"; ASPECT=UnusablePolicyFailsClosed; STATUS=TESTED; TEST=tests/test_audit_rowsec_unusable_policies.zig; OWNER=security; UPDATED=2026-12-23

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const harness = @import("node_scan_stream_harness.zig");
const auth_graph_manager = @import("auth_graph_manager");
const policy_persistence = @import("policy_persistence");

const execution = geode.execution;
const graph_store = geode.graph_store;
const policy_catalog = geode.security.policy_catalog;
const policy_expression = geode.security.policy_expression;
const gps = geode.security.gps;
const principal_mod = geode.security.principal;
const audit = geode.security.audit;
const AuthGraphManager = auth_graph_manager.AuthGraphManager;
const Value = geode.value_types.Value;

const HMAC_KEY = [_]u8{0x37} ** 32;

const PolicyHooks = struct {
    var agm: ?*AuthGraphManager = null;

    fn persist(_: *anyopaque, spec: policy_catalog.PolicySpec) anyerror!void {
        const am = agm orelse return;
        try policy_persistence.persistPolicy(am, &HMAC_KEY, spec);
    }
    fn drop(_: *anyopaque, name: []const u8) anyerror!void {
        const am = agm orelse return;
        try policy_persistence.dropPolicy(am, &HMAC_KEY, name);
    }
    fn alter(_: *anyopaque, name: []const u8, set_enabled: ?bool, rename_to: ?[]const u8) anyerror!void {
        const am = agm orelse return;
        try policy_persistence.alterPolicy(am, &HMAC_KEY, name, set_enabled, rename_to);
    }
};

const Session = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    data_dir: []u8,
    ctx: execution.ExecutionContext,
    cat: policy_catalog.PolicyCatalog,
    failures: usize,

    fn init(self: *Session) !void {
        const allocator = testing.allocator;
        harness.silenceEngineLogs();
        execution.initEvaluator();
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        graph_store.setDataDirOverride(allocator, null);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const data_dir = try harness.tmpDirRealpathAlloc(allocator, &tmp.sub_path);
        errdefer allocator.free(data_dir);
        graph_store.setDataDirOverride(allocator, data_dir);
        _ = graph_store.getGlobalStore(allocator);
        if (graph_store.getGlobalAdapter() == null) return error.WrongDeployment;
        const catalog = try execution.ensureCatalogInstance(allocator);
        self.* = .{
            .arena = std.heap.ArenaAllocator.init(allocator),
            .tmp = tmp,
            .data_dir = data_dir,
            .ctx = .{ .catalog = catalog, .role = .Admin, .user = "admin" },
            .cat = policy_catalog.PolicyCatalog.init(allocator),
            .failures = 0,
        };
        policy_catalog.setGlobalCatalog(&self.cat);
        for ([_][]const u8{
            "CREATE (:Doc {s: 'a', owner: 'alice'})-[:R]->(:Doc {s: 'b', owner: 'bob'})",
            "CREATE (:Doc {s: 'c'})",
        }) |q| {
            var r = try self.run(q);
            r.deinit(self.arena.allocator());
        }
    }

    fn deinit(self: *Session) void {
        policy_catalog.clearGlobalCatalog();
        self.cat.deinit();
        self.arena.deinit();
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        graph_store.setDataDirOverride(testing.allocator, null);
        testing.allocator.free(self.data_dir);
        self.tmp.cleanup();
    }

    fn resetCatalog(self: *Session) void {
        self.cat.deinit();
        self.cat = policy_catalog.PolicyCatalog.init(testing.allocator);
    }

    fn run(self: *Session, query: []const u8) !execution.ExecutionResult {
        const aa = self.arena.allocator();
        const prev = execution.pushActiveContext(&self.ctx);
        defer execution.popActiveContext(prev);
        var parsed = try geode.parseGql(query, aa);
        defer parsed.deinit();
        return execution.executeStatementWithContext(aa, parsed.program.statements[0], self.ctx);
    }

    fn as(self: *Session, user: []const u8) void {
        self.ctx.user = user;
        self.ctx.role = if (std.mem.eql(u8, user, "admin")) .Admin else .ReadWrite;
        self.ctx.principal = null;
    }

    fn fail(self: *Session, comptime fmt: []const u8, args: anytype) void {
        self.failures += 1;
        std.debug.print("  " ++ fmt ++ "\n", args);
    }

    fn check(self: *const Session) !void {
        if (self.failures != 0) {
            std.debug.print("{d} failed check(s)\n", .{self.failures});
            return error.ChecksFailed;
        }
    }

    /// What `user` reads: the nodes by label, all nodes counted, the hop's end.
    fn expectReads(self: *Session, what: []const u8, user: []const u8, want: [3]i64) void {
        self.as(user);
        defer self.as("admin");
        const queries = [_][]const u8{
            "MATCH (n:Doc) RETURN n.s",
            "MATCH (n) RETURN count(n)",
            "MATCH (a:Doc {s: 'a'})-[:R]->(b) RETURN b.s",
        };
        for (queries, want, 0..) |q, w, i| {
            const r = self.run(q) catch |err| {
                self.fail("{s}: {s} as {s}: {s}", .{ what, q, user, @errorName(err) });
                continue;
            };
            const got: i64 = if (i == 1) r.rows[0][0].Int else @intCast(r.rows.len);
            if (got != w) self.fail("{s}: {s} as {s}: {d}, expected {d}", .{ what, q, user, got, w });
        }
    }
};

const all_rows = [3]i64{ 3, 3, 1 };
const no_rows = [3]i64{ 0, 0, 0 };

fn principal(name: []const u8, roles: []const []const u8) principal_mod.Principal {
    return .{
        .user_id = 7,
        .username = name,
        .session_id = null,
        .tenant_id = null,
        .active_graph = null,
        .roles = roles,
        .custom_roles = &.{},
        .auth_method = .password,
        .auth_version = 0,
        .mfa_state = .none,
        .elevation_until = null,
        .api_key_id = null,
        .certificate_subject = null,
        .risk_context = principal_mod.RiskContext.unknown,
        .attributes = principal_mod.AttributeMap.emptySentinel(),
        .source = .test_harness,
    };
}

fn column(r: *const execution.ExecutionResult, name: []const u8) ?usize {
    for (r.columns, 0..) |c, i| {
        if (std.mem.eql(u8, c, name)) return i;
    }
    return null;
}

const bad_text = "owner = banana()";

fn badPolicy(effect: policy_catalog.Effect, scope: []const u8, actions: []const policy_catalog.Action, enabled: bool) policy_catalog.PolicySpec {
    return .{ .name = "p_bad", .scope_graph = scope, .actions = actions, .effect = effect, .expression_source = bad_text, .enabled = enabled };
}

const read_only = [_]policy_catalog.Action{.read};
const match_only = [_]policy_catalog.Action{.match_};
const write_only = [_]policy_catalog.Action{.write};

test "a policy whose USING text does not compile hides every row in its scope from everyone but an Admin" {
    var s: Session = undefined;
    try s.init();
    defer s.deinit();
    s.expectReads("no policy", "alice", all_rows);

    const Case = struct { what: []const u8, spec: policy_catalog.PolicySpec, alice: [3]i64 };
    const cases = [_]Case{
        .{ .what = "allow FOR READ on *", .spec = badPolicy(.allow, "*", &read_only, true), .alice = no_rows },
        .{ .what = "allow FOR READ on default", .spec = badPolicy(.allow, "default", &read_only, true), .alice = no_rows },
        .{ .what = "allow FOR MATCH on default", .spec = badPolicy(.allow, "default", &match_only, true), .alice = no_rows },
        .{ .what = "deny FOR READ on default", .spec = badPolicy(.deny, "default", &read_only, true), .alice = no_rows },
        .{ .what = "allow FOR READ on another graph", .spec = badPolicy(.allow, "other", &read_only, true), .alice = all_rows },
        .{ .what = "deny FOR READ on another graph", .spec = badPolicy(.deny, "other", &read_only, true), .alice = all_rows },
        .{ .what = "a disabled allow", .spec = badPolicy(.allow, "*", &read_only, false), .alice = all_rows },
        .{ .what = "allow FOR WRITE", .spec = badPolicy(.allow, "*", &write_only, true), .alice = all_rows },
    };
    for (cases) |c| {
        s.resetCatalog();
        try s.cat.addPolicy(c.spec);
        s.expectReads(c.what, "alice", c.alice);
        s.expectReads(c.what, "admin", all_rows);
        // The transports send a read to the executor that filters rows.
        const hides = c.alice[0] == 0;
        if (hides and !gps.rowPoliciesConfigured()) s.fail("{s}: the read path is told there is no row policy", .{c.what});
    }

    // An allow that admits the row does not outweigh it: what the unusable
    // one was written to keep back is not known.
    s.resetCatalog();
    try s.cat.addPolicy(badPolicy(.allow, "*", &read_only, true));
    try s.cat.addPolicy(.{ .name = "own_rows", .scope_graph = "*", .actions = &read_only, .effect = .allow, .expression_source = "owner = current_user()", .enabled = true });
    s.expectReads("beside a usable row policy", "alice", no_rows);

    // Disabled, enabled again, dropped.
    try s.cat.removePolicy("own_rows");
    try s.cat.alterPolicy("p_bad", false, null);
    s.expectReads("after DISABLE", "alice", all_rows);
    try s.cat.alterPolicy("p_bad", true, null);
    s.expectReads("after ENABLE", "alice", no_rows);
    try s.cat.removePolicy("p_bad");
    s.expectReads("after DROP", "alice", all_rows);
    try testing.expectEqual(@as(usize, 0), s.cat.row_condition_policies);
    try s.check();
}

test "SHOW POLICIES and geode.auth.policy_list say why a policy is not usable, in a last column `reason`" {
    var s: Session = undefined;
    try s.init();
    defer s.deinit();
    try s.cat.addPolicy(badPolicy(.allow, "default", &read_only, true));
    try s.cat.addPolicy(.{ .name = "p_good", .scope_graph = "default", .actions = &read_only, .effect = .allow, .expression_source = "true", .enabled = true });

    const Listing = struct { q: []const u8, columns: []const []const u8 };
    for ([_]Listing{
        .{ .q = "SHOW POLICIES", .columns = &.{ "name", "graph", "actions", "enabled", "valid", "using", "reason" } },
        .{ .q = "CALL geode.auth.policy_list()", .columns = &.{ "name", "scope_graph", "valid", "condition", "reason" } },
    }) |l| {
        const r = try s.run(l.q);
        try testing.expectEqual(l.columns.len, r.columns.len);
        for (l.columns, r.columns) |want, got| try testing.expectEqualStrings(want, got);
        try testing.expectEqual(@as(usize, 2), r.rows.len);
        const reason = column(&r, "reason").?;
        const valid = column(&r, "valid").?;
        for (r.rows) |row| {
            try testing.expectEqual(l.columns.len, row.len);
            if (std.mem.eql(u8, row[0].Str, "p_good")) {
                try testing.expect(row[valid].Bool);
                try testing.expect(row[reason] == .Null);
            } else {
                try testing.expect(!row[valid].Bool);
                try testing.expect(std.mem.indexOf(u8, row[reason].Str, "USING") != null);
                // The cause and the place, not the text itself.
                try testing.expect(std.mem.indexOf(u8, row[reason].Str, "banana") == null);
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Damaged records
// ---------------------------------------------------------------------------

const Closes = enum { nothing, its_graph, every_graph };

const Edit = *const fn (*graph_store.GraphStore, u64) anyerror!void;

fn without(comptime key: []const u8) Edit {
    return struct {
        fn edit(store: *graph_store.GraphStore, node: u64) anyerror!void {
            store.removeNodeProperty(node, key);
        }
    }.edit;
}

fn with(comptime key: []const u8, comptime value: graph_store.PropertyValue) Edit {
    return struct {
        fn edit(store: *graph_store.GraphStore, node: u64) anyerror!void {
            try store.setNodeProperty(node, key, value);
        }
    }.edit;
}

fn both(comptime a: Edit, comptime b: Edit) Edit {
    return struct {
        fn edit(store: *graph_store.GraphStore, node: u64) anyerror!void {
            try a(store, node);
            try b(store, node);
        }
    }.edit;
}

const Record = enum { gps, label_deny, attribute };

const DamageCase = struct {
    what: []const u8,
    record: Record = .gps,
    edit: Edit,
    closes: Closes,
    /// What `reason` names; null: the record is not listed as unusable.
    names: ?[]const u8,
};

const damage_cases = [_]DamageCase{
    .{ .what = "an intact record", .edit = with("name", .{ .String = "p_rec" }), .closes = .nothing, .names = null },
    .{ .what = "no `enabled`", .edit = without("enabled"), .closes = .its_graph, .names = "enabled" },
    .{ .what = "`enabled` is a string", .edit = with("enabled", .{ .String = "yes" }), .closes = .its_graph, .names = "enabled" },
    .{ .what = "no `using_clause`", .edit = without("using_clause"), .closes = .its_graph, .names = "using_clause" },
    .{ .what = "no `permissive`", .edit = without("permissive"), .closes = .its_graph, .names = "permissive" },
    .{ .what = "no `operation`", .edit = without("operation"), .closes = .its_graph, .names = "operation" },
    .{ .what = "`operation` out of range", .edit = with("operation", .{ .Int = 4096 }), .closes = .its_graph, .names = "operation" },
    .{ .what = "`audit_level` out of range", .edit = with("audit_level", .{ .Int = -1 }), .closes = .its_graph, .names = "audit_level" },
    .{ .what = "no `name`", .edit = without("name"), .closes = .its_graph, .names = "name" },
    .{ .what = "an overlong name", .edit = with("name", .{ .String = "n" ** 65 }), .closes = .its_graph, .names = "name" },
    .{ .what = "no `graph`", .edit = without("graph"), .closes = .every_graph, .names = "graph" },
    .{ .what = "`graph` is a number", .edit = with("graph", .{ .Int = 3 }), .closes = .every_graph, .names = "graph" },
    .{ .what = "an overlong graph", .edit = with("graph", .{ .String = "default" ++ "g" ** 60 }), .closes = .every_graph, .names = "graph" },
    .{ .what = "an unknown kind", .edit = with("kind", .{ .String = "GPS" }), .closes = .its_graph, .names = "kind" },
    .{ .what = "a number as the kind", .edit = with("kind", .{ .Int = 1 }), .closes = .its_graph, .names = "kind" },
    .{ .what = "no kind and no description", .edit = both(without("kind"), without("description")), .closes = .its_graph, .names = "kind" },
    .{ .what = "no `id`", .edit = without("id"), .closes = .its_graph, .names = "id" },
    .{ .what = "a negative id", .edit = with("id", .{ .Int = -4 }), .closes = .its_graph, .names = "id" },
    .{ .what = "a disabled record with no `using_clause`", .edit = both(with("enabled", .{ .Bool = false }), without("using_clause")), .closes = .nothing, .names = "using_clause" },
    // The geode-auth CLI's RLS records are not GPS policies, as before.
    .{ .what = "an RLS record of the geode-auth CLI", .edit = with("kind", .{ .String = "rls" }), .closes = .nothing, .names = null },

    .{ .what = "a label deny with no label", .record = .label_deny, .edit = without("table"), .closes = .its_graph, .names = "table" },
    .{ .what = "a label deny with an overlong user", .record = .label_deny, .edit = with("using_clause", .{ .String = "u" ** 513 }), .closes = .its_graph, .names = "using_clause" },
    .{ .what = "a label deny with an overlong label", .record = .label_deny, .edit = with("table", .{ .String = "L" ** 65 }), .closes = .its_graph, .names = "table" },
    .{ .what = "a label deny with no graph", .record = .label_deny, .edit = without("graph"), .closes = .every_graph, .names = "graph" },
    .{ .what = "an attribute policy with no attribute key", .record = .attribute, .edit = without("check_clause"), .closes = .its_graph, .names = "check_clause" },
    .{ .what = "an attribute policy with no row property", .record = .attribute, .edit = without("using_clause"), .closes = .its_graph, .names = "using_clause" },
};

fn noProperties(_: *const anyopaque, _: []const u8) policy_expression.RowValue {
    return .missing;
}

fn rowVisible(user: []const u8, graph: []const u8) !bool {
    const none: u8 = 0;
    return gps.rowPoliciesAllow(testing.allocator, .{ .username = user, .tenant_id = null, .active_graph = null }, graph, .{ .ctx = &none, .getFn = noProperties });
}

/// The graph is open to a ReadWrite user (statement gates and rows), or
/// closed; an Admin always reads and writes it.
fn expectGraph(s: *Session, what: []const u8, graph: []const u8, open: bool) !void {
    const bob = principal("bob", &.{"ReadWrite"});
    const root = principal("root", &.{"Admin"});
    const a = testing.allocator;
    const got = [_]bool{
        gps.graphReadPermitted(a, &bob, graph),
        gps.writePermittedOn(a, &bob, graph),
        gps.procedurePermitted(a, &bob, .read, "algo.pageRank", graph) catch false,
        try rowVisible("bob", graph),
    };
    const names = [_][]const u8{ "read", "write", "procedure read", "row" };
    for (got, names) |g, n| {
        if (g != open) s.fail("{s}: {s} on '{s}' as bob: {}, expected {}", .{ what, n, graph, g, open });
    }
    if (!gps.graphReadPermitted(a, &root, graph) or !gps.writePermittedOn(a, &root, graph)) s.fail("{s}: an Admin is refused on '{s}'", .{ what, graph });
}

fn unusableRow(s: *Session, r: *const execution.ExecutionResult, what: []const u8) ?[]Value {
    const valid = column(r, "valid") orelse {
        s.fail("{s}: no `valid` column", .{what});
        return null;
    };
    for (r.rows) |row| if (!row[valid].Bool) return row;
    return null;
}

test "a stored policy record that cannot be read closes its graph to non-Admins, is listed, and DROP POLICY reopens it" {
    var s: Session = undefined;
    try s.init();
    defer s.deinit();
    const insecure = gps.isInsecureAllowAll();
    gps.setInsecureAllowAll(false);
    defer gps.setInsecureAllowAll(insecure);
    defer {
        policy_catalog.setWriteThroughHooks(null);
        PolicyHooks.agm = null;
    }

    for (damage_cases) |c| {
        s.resetCatalog();
        var store = try graph_store.GraphStore.init(testing.allocator);
        defer store.deinit();
        {
            var agm = try AuthGraphManager.init(testing.allocator, &store);
            defer agm.deinit();
            switch (c.record) {
                .gps => try policy_persistence.persistPolicy(&agm, &HMAC_KEY, .{ .name = "p_rec", .scope_graph = "default", .actions = &read_only, .effect = .allow, .expression_source = "true", .enabled = true }),
                .label_deny => try agm.persistRlsRestriction(&HMAC_KEY, .{ .kind = .rls_deny, .graph = "default", .label = "Doc", .subject = "bob" }),
                .attribute => try agm.persistRlsRestriction(&HMAC_KEY, .{ .kind = .rls_attribute, .graph = "default", .label = "Doc", .subject = "dept", .attribute = "department" }),
            }
            var nodes = agm.storage.policy_nodes.valueIterator();
            try c.edit(&store, nodes.next().?.*);
        }
        // The next start.
        var agm = try AuthGraphManager.init(testing.allocator, &store);
        defer agm.deinit();
        PolicyHooks.agm = &agm;
        policy_catalog.setWriteThroughHooks(.{ .ctx = @ptrCast(&agm), .persist = PolicyHooks.persist, .drop = PolicyHooks.drop, .alter = PolicyHooks.alter });
        try policy_persistence.hydrateCatalog(testing.allocator, &agm, &s.cat);

        try expectGraph(&s, c.what, "default", c.closes == .nothing);
        try expectGraph(&s, c.what, "other", c.closes != .every_graph);
        s.expectReads(c.what, "bob", if (c.closes == .nothing) all_rows else no_rows);
        s.expectReads(c.what, "admin", all_rows);

        for ([_][]const u8{ "SHOW POLICIES", "CALL geode.auth.policy_list()" }) |q| {
            const r = try s.run(q);
            const row = unusableRow(&s, &r, c.what);
            if ((row != null) != (c.names != null)) {
                s.fail("{s}: {s} lists an unusable policy: {}, expected {}", .{ c.what, q, row != null, c.names != null });
                continue;
            }
            const names = c.names orelse continue;
            const reason_col = column(&r, "reason") orelse continue;
            const reason: []const u8 = if (row.?[reason_col] == .Str) row.?[reason_col].Str else "";
            const quoted = try std.fmt.allocPrint(s.arena.allocator(), "'{s}'", .{names});
            if (std.mem.indexOf(u8, reason, quoted) == null) s.fail("{s}: {s}: the reason does not name {s}: `{s}`", .{ c.what, q, quoted, reason });
        }

        // DROP POLICY by the listed name.
        if (c.names != null) {
            const r = try s.run("SHOW POLICIES");
            if (unusableRow(&s, &r, c.what)) |row| {
                const q = try std.fmt.allocPrint(s.arena.allocator(), "DROP POLICY {s}", .{row[0].Str});
                if (s.run(q)) |_| {} else |err| s.fail("{s}: {s}: {s}", .{ c.what, q, @errorName(err) });
                try expectGraph(&s, c.what, "default", true);
                try expectGraph(&s, c.what, "other", true);
                // Gone from the store too, under a chain that verifies.
                try agm.verifyChain(&HMAC_KEY);
                var again = try AuthGraphManager.init(testing.allocator, &store);
                defer again.deinit();
                try again.verifyChain(&HMAC_KEY);
                s.resetCatalog();
                try policy_persistence.hydrateCatalog(testing.allocator, &again, &s.cat);
                try expectGraph(&s, c.what, "default", true);
            }
        }
    }
    try s.check();
}

test "two stored records with one id, or with one name and different contents: the one that is not loaded closes its graph" {
    var s: Session = undefined;
    try s.init();
    defer s.deinit();
    const insecure = gps.isInsecureAllowAll();
    gps.setInsecureAllowAll(false);
    defer gps.setInsecureAllowAll(insecure);

    for ([_]bool{ true, false }) |same_id| {
        const what: []const u8 = if (same_id) "one id" else "one name";
        s.resetCatalog();
        var store = try graph_store.GraphStore.init(testing.allocator);
        defer store.deinit();
        {
            var agm = try AuthGraphManager.init(testing.allocator, &store);
            defer agm.deinit();
            try policy_persistence.persistPolicy(&agm, &HMAC_KEY, .{ .name = "p_one", .scope_graph = "default", .actions = &read_only, .effect = .allow, .expression_source = "true", .enabled = true });
            try policy_persistence.persistPolicy(&agm, &HMAC_KEY, .{ .name = "p_two", .scope_graph = "default", .actions = &read_only, .effect = .deny, .expression_source = "current_user() = 'bob'", .enabled = true });
            var it = agm.storage.policyIterator();
            var first: u64 = std.math.maxInt(u64);
            var last: u64 = 0;
            while (it.next()) |r| {
                first = @min(first, r.id);
                last = @max(last, r.id);
            }
            const node = agm.storage.policy_nodes.get(last).?;
            if (same_id)
                try store.setNodeProperty(node, "id", .{ .Int = @intCast(first) })
            else
                try store.setNodeProperty(node, "name", .{ .String = "p_one" });
        }
        var agm = try AuthGraphManager.init(testing.allocator, &store);
        defer agm.deinit();
        try policy_persistence.hydrateCatalog(testing.allocator, &agm, &s.cat);
        try expectGraph(&s, what, "default", false);
        const r = try s.run("SHOW POLICIES");
        if (r.rows.len != 2 or unusableRow(&s, &r, what) == null) s.fail("{s}: {d} policies listed, one of them unusable expected", .{ what, r.rows.len });
    }
    try s.check();
}

fn cannotApply(r: AuthGraphManager.RlsRestriction) anyerror!void {
    if (r.kind == .rls_attribute) return error.InvalidPolicyIdentifier;
}

test "a stored geode.rls restriction that cannot be put in force closes its graph; the others are in force" {
    var s: Session = undefined;
    try s.init();
    defer s.deinit();
    const insecure = gps.isInsecureAllowAll();
    gps.setInsecureAllowAll(false);
    defer gps.setInsecureAllowAll(insecure);
    var store = try graph_store.GraphStore.init(testing.allocator);
    defer store.deinit();
    var agm = try AuthGraphManager.init(testing.allocator, &store);
    defer agm.deinit();
    try agm.persistRlsRestriction(&HMAC_KEY, .{ .kind = .rls_deny, .graph = "other", .label = "Doc", .subject = "bob" });
    // Stored by a version that did not check the property's name.
    try agm.persistRlsRestriction(&HMAC_KEY, .{ .kind = .rls_attribute, .graph = "default", .label = "Doc", .subject = "not an identifier", .attribute = "department" });
    try testing.expectEqual(@as(usize, 1), try policy_persistence.hydrateRlsRestrictions(testing.allocator, &agm, &s.cat, cannotApply));
    try expectGraph(&s, "not applied", "default", false);
    try expectGraph(&s, "applied", "other", true);
    const r = try s.run("SHOW POLICIES");
    try testing.expectEqual(@as(usize, 1), r.rows.len);
    try testing.expect(std.mem.indexOf(u8, r.rows[0][6].Str, "geode.rls") != null);
    try policy_persistence.dropPolicy(&agm, &HMAC_KEY, r.rows[0][0].Str);
    try agm.verifyChain(&HMAC_KEY);
    try s.check();
}

test "each unusable policy is an audit event at startup, by name and cause" {
    var s: Session = undefined;
    try s.init();
    defer s.deinit();
    const aa = s.arena.allocator();
    const sink_path = try std.fmt.allocPrint(aa, "{s}/audit.jsonl", .{s.data_dir});
    const logger = try audit.AuditLogger.createHeap(testing.allocator, .{ .enabled = true, .file_path = sink_path });
    defer {
        audit.setGlobalAuditLogger(null);
        logger.deinit();
        testing.allocator.destroy(logger);
    }

    var store = try graph_store.GraphStore.init(testing.allocator);
    defer store.deinit();
    {
        var agm = try AuthGraphManager.init(testing.allocator, &store);
        defer agm.deinit();
        for ([_][]const u8{ "p_text", "p_damaged" }) |name| {
            // The store takes any text; CREATE POLICY refuses this one.
            try policy_persistence.persistPolicy(&agm, &HMAC_KEY, .{ .name = name, .scope_graph = "default", .actions = &read_only, .effect = .allow, .expression_source = if (std.mem.eql(u8, name, "p_text")) bad_text else "true", .enabled = true });
        }
        var it = agm.storage.policyIterator();
        while (it.next()) |r| {
            if (std.mem.eql(u8, r.getName(), "p_damaged")) store.removeNodeProperty(agm.storage.policy_nodes.get(r.id).?, "permissive");
        }
    }
    var agm = try AuthGraphManager.init(testing.allocator, &store);
    defer agm.deinit();
    audit.setGlobalAuditLogger(logger);
    try policy_persistence.hydrateCatalog(testing.allocator, &agm, &s.cat);
    audit.setGlobalAuditLogger(null);

    const sink = try std.Io.Dir.cwd().readFileAlloc(std.Io.Threaded.global_single_threaded.io(), sink_path, aa, .limited(1 << 20));
    for ([_][2][]const u8{ .{ "p_text", "USING" }, .{ "p_damaged", "permissive" } }) |want| {
        var found = false;
        var lines = std.mem.splitScalar(u8, sink, '\n');
        while (lines.next()) |line| {
            if (std.mem.indexOf(u8, line, want[0]) != null and std.mem.indexOf(u8, line, want[1]) != null) found = true;
        }
        if (!found) s.fail("no audit event names {s} and {s}", .{ want[0], want[1] });
    }
    try s.check();
}
