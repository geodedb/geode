// Audit MEM-ENG: the readers of the stored graph grants hold the security
// graph.
//
// `canUserAccessGraph`, `listGraphGrants` and `listGraphGrantsForUser` read
// grant nodes through pointers into the node cache under `auth_ddl_lock`
// only. A checkpoint of `__geode_security` does not take that lock: once
// other nodes had evicted the grant from the cache, it freed the node under
// the reader, and the check denied a user who holds the grant, or the list
// showed a graph name of freed memory.
//
// Each test holds the reader with the grant's graph name in hand, evicts the
// node by writing others, and checkpoints the security graph. The checkpoint
// must wait for the reader. The last test holds the graph against the reader:
// it answers an error, not "no access" and not a short list.
//
// CANARY: REQ=REQ-MEM-ENG-GRANT-READERS; FEATURE="GQL Auth DDL Persistence"; ASPECT=GrantReadersHoldSecurityGraph; STATUS=TESTED; TEST=tests/test_audit_grant_readers.zig; OWNER=security; UPDATED=2026-12-24

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const agm_mod = @import("auth_graph_manager");
const user_storage = @import("user_storage");
const h = @import("borrowed_read_harness.zig");

const graph_store = geode.graph_store;
const SECURITY = graph_store.SECURITY_GRAPH_NAME;
const KEY = [_]u8{0xab} ** 32;
const GRAPH = "borrowed_grant_graph_name_longer_than_a_word";

const Fixture = struct {
    env: h.Env,
    mgr: agm_mod.AuthGraphManager,
    alice: u64,

    fn init(self: *Fixture) !void {
        const a = testing.allocator;
        self.env = try h.Env.init(a);
        errdefer self.env.deinit(a);
        self.mgr = try agm_mod.AuthGraphManager.init(a, self.env.store);
        errdefer self.mgr.deinit();
        const admin = try self.mgr.bootstrapDefaultAdmin(&KEY);
        a.free(admin.username);
        a.free(admin.password);
        // Nobody logs in here: the hash is only stored.
        self.alice = try self.mgr.createUser(&KEY, "alice", "alice@example.com", "unused-hash", false);
        try self.mgr.grantUserGraphPermission(&KEY, self.alice, GRAPH, 0);
        try h.evictAll();
    }

    fn deinit(self: *Fixture) void {
        self.mgr.deinit();
        self.env.deinit(testing.allocator);
    }
};

/// The checkpoint waited for the reader, and the name stayed whole.
fn expectHeld(o: h.Race.Outcome) !void {
    try testing.expect(o.fired and !o.failed);
    try testing.expect(o.intact);
    try testing.expect(!o.done_in_hook);
}

test "canUserAccessGraph keeps the grant it compares" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    user_storage.grant_name_read_hook = h.Race.hook;
    defer user_storage.grant_name_read_hook = null;
    try h.Race.arm(GRAPH, SECURITY, 15_000);
    const access = f.mgr.canUserAccessGraph("alice", GRAPH);
    const o = h.Race.finish();
    try testing.expect(try access);
    try expectHeld(o);
}

test "the grant listings keep the grants they copy" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    user_storage.grant_name_read_hook = h.Race.hook;
    defer user_storage.grant_name_read_hook = null;
    inline for (.{ true, false }) |for_user| {
        try h.evictAll();
        try h.Race.arm(GRAPH, SECURITY, 15_000);
        const list = if (for_user) f.mgr.listGraphGrantsForUser(testing.allocator, f.alice) else f.mgr.listGraphGrants(testing.allocator);
        const o = h.Race.finish();
        const grants = try list;
        defer testing.allocator.free(grants);
        try testing.expectEqual(@as(usize, 1), grants.len);
        try testing.expectEqualStrings(GRAPH, grants[0].graph_name[0..grants[0].graph_name_len]);
        try expectHeld(o);
    }
}

const Holder = struct {
    var held = std.atomic.Value(bool).init(false);
    var release = std.atomic.Value(bool).init(false);

    fn run() void {
        const adapter = graph_store.getGlobalAdapter().?;
        const mg = adapter.acquireGraphWriteLock(SECURITY) catch return;
        held.store(true, .release);
        while (!release.load(.acquire)) h.io().sleep(.fromMilliseconds(1), .awake) catch {};
        adapter.releaseGraphWriteLock(mg);
    }
};

test "a grant reader that cannot get the graph answers an error" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    agm_mod.security_read_wait_ns = 200 * std.time.ns_per_ms;
    defer agm_mod.security_read_wait_ns = agm_mod.SECURITY_READ_WAIT_NS;
    Holder.held.store(false, .release);
    Holder.release.store(false, .release);
    const t = try std.Thread.spawn(.{}, Holder.run, .{});
    {
        defer {
            Holder.release.store(true, .release);
            t.join();
        }
        while (!Holder.held.load(.acquire)) h.io().sleep(.fromMilliseconds(1), .awake) catch {};
        try testing.expectError(error.SecurityStoreUnavailable, f.mgr.canUserAccessGraph("alice", GRAPH));
        try testing.expectError(error.SecurityStoreUnavailable, f.mgr.listGraphGrants(testing.allocator));
        try testing.expectError(error.SecurityStoreUnavailable, f.mgr.listGraphGrantsForUser(testing.allocator, f.alice));
    }
    try testing.expect(try f.mgr.canUserAccessGraph("alice", GRAPH));
}
