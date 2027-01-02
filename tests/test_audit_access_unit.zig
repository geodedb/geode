//! Audit 2026-12-22, in process: AZ-02 (every input of a cached GPS decision
//! is in its key) and AZ-08 (the attribute store hands out copies).
//!
//! CANARY: REQ=REQ-AUDIT-2026-12-22-DECISION-KEY; FEATURE="GPS Decision Cache"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_access_unit.zig; OWNER=security; UPDATED=2026-12-22
const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const store = @import("user_attr_store");
const gps = geode.security.gps;
const dc = geode.security.decision_cache;
const principal_mod = geode.security.principal;
const policy_catalog = geode.security.policy_catalog;
const tenancy = geode.tenancy;

fn principal(username: []const u8, roles: []const []const u8) principal_mod.Principal {
    return .{
        .user_id = 1,
        .username = username,
        .session_id = null,
        .tenant_id = null,
        .active_graph = null,
        .roles = roles,
        .custom_roles = &.{},
        .auth_method = .password,
        .auth_version = 2,
        .mfa_state = .none,
        .elevation_until = null,
        .api_key_id = null,
        .certificate_subject = null,
        .risk_context = principal_mod.RiskContext.unknown,
        .attributes = principal_mod.AttributeMap.emptySentinel(),
        .source = .test_harness,
    };
}

fn decide(p: *const principal_mod.Principal, action: gps.Action, resource: gps.ResourceRef) !gps.PolicyDecisionKind {
    const req = gps.DecisionRequest{ .principal = p, .action = action, .resource = resource };
    return (try gps.decide(testing.allocator, &req)).kind;
}

const World = struct {
    cache: dc.DecisionCache,
    catalog: policy_catalog.PolicyCatalog,

    fn init(self: *World) void {
        self.* = .{ .cache = dc.DecisionCache.init(testing.allocator, 64), .catalog = policy_catalog.PolicyCatalog.init(testing.allocator) };
        dc.setGlobalCache(&self.cache);
        policy_catalog.setGlobalCatalog(&self.catalog);
    }

    fn deinit(self: *World) void {
        policy_catalog.clearGlobalCatalog();
        dc.clearGlobalCache();
        self.catalog.deinit();
        self.cache.deinit();
    }
};

test "AZ-02: a cached decision is not served to the same name and version under another role" {
    var w: World = undefined;
    w.init();
    defer w.deinit();
    const before = principal("erin", &.{"ReadWrite"});
    try testing.expectEqual(.allow, try decide(&before, .write, .{ .graph = "g1" }));
    const after = principal("erin", &.{"ReadOnly"});
    try testing.expectEqual(.unauthorized, try decide(&after, .write, .{ .graph = "g1" }));
    // The cache still caches.
    const hits = w.cache.getHits();
    try testing.expectEqual(.unauthorized, try decide(&after, .write, .{ .graph = "g1" }));
    try testing.expectEqual(hits + 1, w.cache.getHits());
}

test "AZ-02: a decision cached before strict tenancy turned on is not served after" {
    var w: World = undefined;
    w.init();
    defer w.deinit();
    const was = tenancy.isStrictTenancy();
    defer tenancy.setStrictTenancy(was);
    tenancy.setStrictTenancy(false);
    const p = principal("erin", &.{"ReadWrite"});
    try testing.expectEqual(.allow, try decide(&p, .bind_graph, .{ .graph = "g2" }));
    tenancy.setStrictTenancy(true);
    try testing.expectEqual(.unauthorized, try decide(&p, .bind_graph, .{ .graph = "g2" }));
}

test "AZ-02: setting and removing an attribute reach the next decision, for allow and deny policies" {
    var w: World = undefined;
    w.init();
    defer w.deinit();
    const write = [_]policy_catalog.Action{.write};
    const read = [_]policy_catalog.Action{.read};
    try w.catalog.addPolicy(.{ .name = "ops", .scope_graph = "*", .actions = &write, .effect = .allow, .expression_source = "principal.attributes.team = 'ops'", .enabled = true });
    try w.catalog.addPolicy(.{ .name = "left", .scope_graph = "*", .actions = &read, .effect = .deny, .expression_source = "principal.attributes.left = 'yes'", .enabled = true });
    const p = principal("erin1222", &.{"ReadOnly"});
    try testing.expectEqual(.unauthorized, try decide(&p, .write, .{ .graph = "g1" }));
    try testing.expectEqual(.allow, try decide(&p, .read, .{ .graph = "g1" }));
    try store.setAttribute(testing.allocator, "erin1222", "team", "ops");
    defer _ = store.removeAttribute("erin1222", "team", testing.allocator);
    try testing.expectEqual(.allow, try decide(&p, .write, .{ .graph = "g1" }));
    try testing.expect(store.removeAttribute("erin1222", "team", testing.allocator));
    try testing.expectEqual(.unauthorized, try decide(&p, .write, .{ .graph = "g1" }));
    try store.setAttribute(testing.allocator, "erin1222", "left", "yes");
    defer _ = store.removeAttribute("erin1222", "left", testing.allocator);
    try testing.expectEqual(.deny, try decide(&p, .read, .{ .graph = "g1" }));
}

test "AZ-08: an attribute read while it is changed is a whole copy" {
    // `get` returned a pointer into the live map after unlocking.
    try testing.expect(!@hasDecl(store, "get"));
    if (!@hasDecl(store, "copyValue")) return error.NoCopyingAccessor;

    const values = [_][]const u8{ "a" ** 64, "b" ** 48, "c" ** 80 };
    try store.setAttribute(testing.allocator, "race1222", "team", values[0]);
    const Writer = struct {
        fn run(stop: *std.atomic.Value(bool), vs: []const []const u8) void {
            var i: usize = 0;
            while (!stop.load(.acquire)) : (i += 1) {
                store.setAttribute(std.heap.c_allocator, "race1222", "team", vs[i % vs.len]) catch {};
                if (i % 7 == 0) _ = store.removeAttribute("race1222", "team", std.heap.c_allocator);
            }
        }
    };
    var stop = std.atomic.Value(bool).init(false);
    const writer = try std.Thread.spawn(.{}, Writer.run, .{ &stop, &values });
    defer _ = store.removeAttribute("race1222", "team", testing.allocator);
    defer {
        stop.store(true, .release);
        writer.join();
    }
    for (0..20_000) |_| {
        const got = (try store.copyValue(testing.allocator, "race1222", "team")) orelse continue;
        defer testing.allocator.free(got);
        var whole = false;
        for (values) |v| whole = whole or std.mem.eql(u8, v, got);
        try testing.expect(whole);
    }
    try testing.expect((try store.copyValue(testing.allocator, "race1222", "none")) == null);
}

test "AZ-08: a snapshot that runs out of memory frees what it copied" {
    const Entry = struct { key: []const u8, value: []const u8 };
    try store.setAttribute(testing.allocator, "oom1222", "a", "1");
    try store.setAttribute(testing.allocator, "oom1222", "b", "2");
    defer _ = store.removeAttribute("oom1222", "a", testing.allocator);
    defer _ = store.removeAttribute("oom1222", "b", testing.allocator);
    // testing.allocator reports a leaked partial copy.
    for (0..5) |n| {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = n });
        try testing.expectError(error.OutOfMemory, store.snapshotEntries(failing.allocator(), "oom1222", Entry));
    }
}
