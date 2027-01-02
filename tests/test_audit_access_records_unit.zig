//! Audit 2026-12-22, second security review of the access-control fixes, over
//! a real AuthGraphManager and store: the records of a dropped graph, policies
//! that name a dropped user, a removal that fails part way, and tenant-binding
//! grants kept by an upgrade.
//!
//! CANARY: REQ=REQ-AUDIT-2026-12-22-ACCESS-RECORDS; FEATURE="AuthDDLPersistence"; ASPECT=UnitRegression; STATUS=TESTED; TEST=tests/test_audit_access_records_unit.zig; OWNER=security; UPDATED=2026-12-22
const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const agm_mod = @import("auth_graph_manager");
const AuthGraphManager = agm_mod.AuthGraphManager;
const graph_store = geode.graph_store;
const px = geode.security.policy_expression;
const Backend = @TypeOf(@as(AuthGraphManager, undefined).storage);

const KEY = [_]u8{0x32} ** 32;

const World = struct {
    store: graph_store.GraphStore,
    agm: AuthGraphManager,

    fn init(self: *World) !void {
        self.store = try graph_store.GraphStore.init(testing.allocator);
        errdefer self.store.deinit();
        self.agm = try AuthGraphManager.init(testing.allocator, &self.store);
        self.agm.hmac_key = KEY;
    }

    fn restart(self: *World) !void {
        self.agm.deinit();
        self.agm = try AuthGraphManager.init(testing.allocator, &self.store);
        self.agm.hmac_key = KEY;
        try self.agm.verifyChain(&KEY);
    }

    fn deinit(self: *World) void {
        self.agm.deinit();
        self.store.deinit();
    }

    fn user(self: *World, name: []const u8) !u64 {
        return self.agm.createUser(&KEY, name, "", "not_a_real_hash", false);
    }

    fn policy(self: *World, name: []const u8, graph: []const u8, allow: bool, condition: []const u8) !void {
        _ = try self.agm.createPolicy(&KEY, name, graph, 0, allow, condition, true);
    }

    /// The USING text of a stored policy, or "gone".
    fn using(self: *World, name: []const u8) []const u8 {
        var it = self.agm.storage.policyIterator();
        while (it.next()) |r| {
            if (r.effectiveKind() == .gps and std.mem.eql(u8, r.getName(), name)) return r.getUsingClause() orelse "";
        }
        return "gone";
    }

    fn restrictions(self: *World) !usize {
        const r = try self.agm.listRlsRestrictions(testing.allocator);
        defer AuthGraphManager.freeRlsRestrictions(testing.allocator, r);
        return r.len;
    }

    fn grants(self: *World) !usize {
        const g = try self.agm.listGraphGrants(testing.allocator);
        defer testing.allocator.free(g);
        return g.len;
    }
};

fn expectWithout(source: []const u8, gone: px.Gone, want: []const u8) !void {
    const got = try px.withoutName(testing.allocator, source, gone);
    defer if (got == .source) testing.allocator.free(got.source);
    try testing.expectEqualStrings(want, switch (got) {
        .same => "same",
        .never => "never",
        .source => |s| s,
    });
    if (got == .source) {
        var again = try px.compileExpression(testing.allocator, got.source);
        again.deinit();
    }
}

test "an expression without the name of a user or a graph" {
    const bob = px.Gone{ .user = "bob" };
    try expectWithout("true", bob, "same");
    try expectWithout("current_user() = 'bobby'", bob, "same");
    try expectWithout("current_graph() = 'bob'", bob, "same");
    try expectWithout("owner = current_user()", bob, "same");
    try expectWithout("current_user() = 'bob'", bob, "never");
    try expectWithout("current_user() = 'bob' AND resource.label = 'A'", bob, "never");
    try expectWithout("current_user() = 'bob' OR current_user() = 'carol'", bob, "current_user() = 'carol'");
    // Never longer than it was: a stored expression has a length limit.
    try expectWithout("a=current_user() OR b=current_user() OR c=current_user() OR d=current_user() OR e=current_user() OR f=current_user() OR g=current_user() OR h=current_user() OR i=current_user() OR j=current_user() OR k=current_user() OR l=current_user() OR m=current_user() OR current_user()='bob'", bob, "a=current_user() OR b=current_user() OR c=current_user() OR d=current_user() OR e=current_user() OR f=current_user() OR g=current_user() OR h=current_user() OR i=current_user() OR j=current_user() OR k=current_user() OR l=current_user() OR m=current_user()");
    try expectWithout("(current_user() = 'bob' OR current_user() = 'carol' OR principal.attributes.team = 'ops') AND (current_tenant() = 't' OR owner <> current_user())", bob, "(current_user() = 'carol' OR principal.attributes.team = 'ops') AND (current_tenant() = 't' OR owner <> current_user())");
    try expectWithout("current_graph() = 'g' AND resource.label = 'A' OR true", .{ .graph = "g" }, "true");
    try testing.expectError(error.InvalidExpression, px.withoutName(testing.allocator, "nonsense(", bob));
}

test "a dropped user's name goes from the allow policies; denies stay" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    _ = try w.user("bob");
    _ = try w.user("carol");
    try w.policy("only_bob", "*", true, "current_user() = 'bob'");
    try w.policy("both", "*", true, "current_user() = 'bob' OR current_user() = 'carol'");
    try w.policy("deny_bob", "*", false, "current_user() = 'bob'");
    try w.policy("deny_both", "*", false, "current_user() = 'bob' OR current_user() = 'carol'");
    try w.policy("other", "*", true, "current_user() = 'carol'");
    try w.agm.persistRlsRestriction(&KEY, .{ .kind = .rls_deny, .graph = "g", .label = "L", .subject = "bob" });

    // The removal fails, at a policy (bob) or at the user (dave, whose policy
    // was rewritten already): the user and every policy are as they were.
    _ = try w.user("dave");
    try w.policy("dave_too", "*", true, "current_user() = 'dave' OR current_user() = 'carol'");
    for ([_][]const u8{ "bob", "dave" }) |name| {
        Backend.fail_deletes_for_testing.store(1, .release);
        defer Backend.fail_deletes_for_testing.store(0, .release);
        try testing.expectError(error.SecurityRecordDeleteFailed, w.agm.deleteUserAndPolicies(&KEY, name));
        try testing.expect((try w.agm.findUserIdByName(name)) != null);
        try testing.expectEqualStrings("current_user() = 'bob'", w.using("only_bob"));
        try testing.expectEqualStrings("current_user() = 'bob' OR current_user() = 'carol'", w.using("both"));
        try testing.expectEqualStrings("current_user() = 'dave' OR current_user() = 'carol'", w.using("dave_too"));
        try w.restart();
    }

    const edits = try w.agm.deleteUserAndPolicies(&KEY, "bob");
    defer w.agm.allocator.free(edits);
    try testing.expectEqual(@as(usize, 5), edits.len);
    const note = (try AuthGraphManager.describePolicyEdits(testing.allocator, edits)).?;
    defer testing.allocator.free(note);
    for ([_][]const u8{ "dropped policy only_bob", "took the name out of policy both", "KEPT deny deny_bob", "KEPT deny deny_both", "KEPT deny of geode.rls on g:L" }) |want| {
        testing.expect(std.mem.indexOf(u8, note, want) != null) catch |err| {
            std.debug.print("want {s} in: {s}\n", .{ want, note });
            return err;
        };
    }
    try w.restart();
    try testing.expectEqualStrings("gone", w.using("only_bob"));
    try testing.expectEqualStrings("current_user() = 'carol'", w.using("both"));
    try testing.expectEqualStrings("current_user() = 'bob'", w.using("deny_bob"));
    try testing.expectEqualStrings("current_user() = 'bob' OR current_user() = 'carol'", w.using("deny_both"));
    try testing.expectEqualStrings("current_user() = 'carol'", w.using("other"));
    try testing.expectEqual(@as(usize, 1), try w.restrictions());
}

test "a dropped graph's grants and policies go, and a call that failed can be repeated" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const bob = try w.user("bob");
    var live = geode.multi_graph_security.GraphRBACPolicy.init(testing.allocator);
    defer live.deinit();
    for ([_][]const u8{ "g", "h" }) |g| for ([_]u8{ 0, 1 }) |action| {
        try w.agm.grantGraphPermissionsWriteThrough(&KEY, &live, bob, g, &.{action});
    };
    try w.policy("on_g", "g", true, "true");
    try w.policy("deny_on_g", "g", false, "true");
    try w.policy("names_both", "*", true, "current_graph() = 'g' OR current_graph() = 'h'");
    try w.policy("on_h", "h", true, "true");
    try w.agm.persistRlsRestriction(&KEY, .{ .kind = .rls_deny, .graph = "g", .label = "L", .subject = "" });
    try w.agm.persistRlsRestriction(&KEY, .{ .kind = .rls_attribute, .graph = "g", .label = "L", .subject = "owner", .attribute = "team" });
    try w.agm.persistRlsRestriction(&KEY, .{ .kind = .rls_deny, .graph = "h", .label = "L", .subject = "" });

    Backend.fail_deletes_for_testing.store(1, .release);
    try testing.expectError(error.SecurityRecordDeleteFailed, w.agm.forgetGraph(&KEY, &live, "g"));
    Backend.fail_deletes_for_testing.store(0, .release);
    // Not in force any more, whatever is still stored.
    try testing.expect(!live.hasGraphGrant(bob, "g", 0));
    try testing.expect(live.hasGraphGrant(bob, "h", 0));
    try w.restart();

    const edits = try w.agm.forgetGraph(&KEY, &live, "g");
    defer w.agm.allocator.free(edits);
    try testing.expectEqual(@as(usize, 5), edits.len);
    try w.restart();
    try testing.expectEqual(@as(usize, 2), try w.grants());
    try testing.expectEqualStrings("gone", w.using("on_g"));
    try testing.expectEqualStrings("gone", w.using("deny_on_g"));
    try testing.expectEqualStrings("current_graph() = 'h'", w.using("names_both"));
    try testing.expectEqualStrings("true", w.using("on_h"));
    try testing.expectEqual(@as(usize, 1), try w.restrictions());

    // Startup: everything about the graphs known to have been dropped, and
    // nothing about a graph still to be created.
    for ([_][]const u8{ "left", "later" }) |g| {
        try w.agm.grantUserGraphPermission(&KEY, bob, g, 0);
        try w.agm.persistRlsRestriction(&KEY, .{ .kind = .rls_deny, .graph = g, .label = "L", .subject = "" });
    }
    try w.policy("on_left", "left", true, "true");
    try w.policy("on_later", "later", true, "true");
    try w.policy("names_left_and_later", "*", true, "current_graph() = 'left' OR current_graph() = 'later'");
    const dropped = [_][]const u8{ "g", "left" };
    try testing.expectEqual(@as(usize, 4), try w.agm.forgetDroppedGraphs(&KEY, &dropped, .everything));
    try testing.expectEqual(@as(usize, 0), try w.agm.forgetDroppedGraphs(&KEY, &dropped, .everything));
    try w.restart();
    try testing.expectEqual(@as(usize, 3), try w.grants());
    try testing.expectEqual(@as(usize, 2), try w.restrictions());
    try testing.expectEqualStrings("gone", w.using("on_left"));
    try testing.expectEqualStrings("true", w.using("on_later"));
    try testing.expectEqualStrings("current_graph() = 'later'", w.using("names_left_and_later"));

    // An earlier version's drop: what gives access goes, denies stay.
    try w.policy("deny_later", "later", false, "true");
    try w.policy("deny_names_later", "*", false, "current_graph() = 'later'");
    const old = [_][]const u8{"later"};
    try testing.expectEqual(@as(usize, 3), try w.agm.forgetDroppedGraphs(&KEY, &old, .access_given));
    try w.restart();
    try testing.expectEqual(@as(usize, 2), try w.grants());
    try testing.expectEqual(@as(usize, 2), try w.restrictions());
    for ([_][]const u8{ "on_later", "names_left_and_later" }) |name| try testing.expectEqualStrings("gone", w.using(name));
    try testing.expectEqualStrings("true", w.using("deny_later"));
    try testing.expectEqualStrings("current_graph() = 'later'", w.using("deny_names_later"));
}

test "a dropped tenant's name is taken out of what gives access" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.policy("for_acme", "g", true, "current_tenant() = 'acme'");
    try w.policy("for_both", "g", true, "current_tenant() = 'acme' OR current_tenant() = 'other'");
    try w.policy("deny_acme", "g", false, "current_tenant() = 'acme'");
    try w.policy("for_other", "g", true, "current_tenant() = 'other'");
    const edits = try w.agm.forgetTenant(&KEY, "acme");
    defer w.agm.allocator.free(edits);
    try testing.expectEqual(@as(usize, 3), edits.len);
    try w.restart();
    try testing.expectEqualStrings("gone", w.using("for_acme"));
    try testing.expectEqualStrings("current_tenant() = 'other'", w.using("for_both"));
    try testing.expectEqualStrings("current_tenant() = 'acme'", w.using("deny_acme"));
    try testing.expectEqualStrings("current_tenant() = 'other'", w.using("for_other"));
}

/// `GraphStore.finish_drop_hook`: what a server's does, failing on demand.
const Finish = struct {
    var fail = false;
    var calls: usize = 0;
    fn run(name: []const u8) anyerror!void {
        calls += 1;
        if (fail) return error.GraphAccessNotRemoved;
        try graph_store.getGlobalAdapter().?.clearForgetPending(name);
    }
};

test "a graph whose drop is not finished is not created again" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];
    defer graph_store.setDataDirOverride(testing.allocator, null);
    defer graph_store.GraphStore.finish_drop_hook = null;
    graph_store.GraphStore.finish_drop_hook = &Finish.run;
    {
        const store = try graph_store.initGlobalStore(testing.allocator, dir);
        defer graph_store.deinitGlobalStore();
        try store.loadFromFile();
        const adapter = graph_store.getGlobalAdapter().?;
        try testing.expect(!adapter.dropsLeaveMarks());
        // A rollback and a replace mark nothing.
        try store.createGraph("g");
        try store.dropGraph("g");
        try testing.expect(!adapter.dropUnfinished("g"));
        try store.createGraph("g");
        try store.dropGraphForRequest("g", .replace);
        try testing.expect(!adapter.dropUnfinished("g"));
        try store.createGraph("g");
        try testing.expectEqual(@as(usize, 0), Finish.calls);
        // A drop that is refused leaves no mark.
        try testing.expectError(error.CannotDropDefaultGraph, store.dropGraphForRequest(graph_store.DEFAULT_GRAPH_NAME, .drop));
        try testing.expect(!adapter.dropsLeaveMarks());
        try store.dropGraphForRequest("g", .drop);
        try testing.expect(adapter.dropUnfinished("g"));
        Finish.fail = true;
        try testing.expectError(error.GraphAccessNotRemoved, store.createGraph("g"));
        try testing.expect(!store.graphExists("g"));
    }
    // The mark survives the restart.
    const store = try graph_store.initGlobalStore(testing.allocator, dir);
    defer graph_store.deinitGlobalStore();
    try store.loadFromFile();
    const adapter = graph_store.getGlobalAdapter().?;
    try testing.expect(adapter.dropsLeaveMarks());
    try testing.expect(adapter.dropUnfinished("g"));
    try testing.expectError(error.GraphAccessNotRemoved, store.createGraph("g"));
    Finish.fail = false;
    try store.createGraph("g");
    try testing.expect(store.graphExists("g"));
    try testing.expect(!adapter.dropUnfinished("g"));
}

test "an upgrade keeps a grant to a tenant nobody registered" {
    const tr = geode.security.tenant_registry;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPathFile(io, ".", &buf)];
    try tmp.dir.createDirPath(io, "tenants");
    const bindings = "{\"username\":\"alice\",\"scope\":\"acme\"}\n";
    // A `default` row without `administered`: an earlier version wrote it.
    // With it, the server knows that acme was dropped.
    for ([_]struct { row: []const u8, kept: bool }{
        .{ .row = "{\"tenant_id\":\"default\"}\n", .kept = true },
        .{ .row = "{\"tenant_id\":\"default\",\"administered\":true}\n", .kept = false },
    }) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = "tenants/registry.jsonl", .data = case.row });
        try tmp.dir.writeFile(io, .{ .sub_path = "tenants/bindings.jsonl", .data = bindings });
        var reg = try tr.TenantRegistry.initWithDataDir(testing.allocator, dir);
        defer reg.deinit();
        const held = try reg.bindingsFor(testing.allocator, "alice");
        defer {
            for (held) |h| testing.allocator.free(h);
            testing.allocator.free(held);
        }
        try testing.expectEqual(@as(usize, if (case.kept) 1 else 0), held.len);
    }
}
