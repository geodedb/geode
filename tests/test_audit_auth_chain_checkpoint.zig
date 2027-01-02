// Audit SEC-WC: the auth chain is verified and sealed under the security
// graph's lock.
//
// `verifyChain` and the seal read stored records through pointers into the
// node cache under `auth_ddl_lock` (and, in the periodic check, the store
// lock). A checkpoint of `__geode_security` takes neither: once other nodes
// had evicted a record from the cache, it freed the record under the reader.
// The verification then reported RecordHmacMismatch, "possible tampering",
// for a chain nobody touched, and the seal stored a hash of freed memory,
// which the next start refuses.
//
// Each case holds the reader with a stored text in hand, evicts its node by
// writing others, and checkpoints the security graph; the checkpoint must
// wait. The last test holds the graph against the reader: it answers an error
// of its own, not a verdict.
//
// CANARY: REQ=REQ-AUDIT-SECWC-CHAIN-HOLDS-GRAPH; FEATURE="GQL Auth DDL Persistence"; ASPECT=ChainHoldsSecurityGraph; STATUS=TESTED; TEST=tests/test_audit_auth_chain_checkpoint.zig; OWNER=security; UPDATED=2026-12-24

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const agm_mod = @import("auth_graph_manager");
const h = @import("borrowed_read_harness.zig");

const graph_store = geode.graph_store;
const SECURITY = graph_store.SECURITY_GRAPH_NAME;
const Manager = agm_mod.AuthGraphManager;
const KEY = [_]u8{0xab} ** 32;
const GRAPH = "chain_grant_graph_name_longer_than_a_word";
const ROLE = "chain_fle_role_name_longer_than_a_word";
const DIGEST = [_]u8{0x5c} ** 32;
const WAIT_MS: i64 = 3_000;

const Fixture = struct {
    env: h.Env,
    mgr: Manager,
    alice: u64,

    fn init(self: *Fixture) !void {
        const a = testing.allocator;
        self.env = try h.Env.init(a);
        errdefer self.env.deinit(a);
        self.mgr = try Manager.init(a, self.env.store);
        errdefer self.mgr.deinit();
        self.mgr.hmac_key = KEY;
        const admin = try self.mgr.bootstrapDefaultAdmin(&KEY);
        a.free(admin.username);
        a.free(admin.password);
        // Nobody logs in here: the hash is only stored.
        self.alice = try self.mgr.createUser(&KEY, "alice", "alice@example.com", "unused-hash", false);
        try self.mgr.grantUserGraphPermission(&KEY, self.alice, GRAPH, 0);
        try self.mgr.grantUserFleRole(&KEY, self.alice, ROLE);
        try self.mgr.enrollMfaWriteThrough(&KEY, "alice", "JBSWY3DPEHPK3PXP", &.{DIGEST});
        try self.mgr.verifyChain(&KEY);
        agm_mod.record_text_read_hook = h.Race.hook;
    }

    fn deinit(self: *Fixture) void {
        agm_mod.record_text_read_hook = null;
        self.mgr.deinit();
        self.env.deinit(testing.allocator);
    }

    /// The HMAC stored on alice's user record.
    fn aliceHmac(self: *Fixture, buf: *[64]u8) ![]const u8 {
        const prop = (try self.env.store.getNodePropertyOrError(self.mgr.storage.user_nodes.get(self.alice).?, "hmac")).?;
        @memcpy(buf, prop.String);
        return buf;
    }
};

const Race = struct {
    fn run(f: *Fixture, text: []const u8, seal: bool) !void {
        try h.evictAll();
        try h.Race.arm(text, SECURITY, WAIT_MS);
        const result = if (seal) f.mgr.sealChain(&KEY) else f.mgr.verifyChain(&KEY);
        const o = h.Race.finish();
        try testing.expect(o.fired and !o.failed);
        try result;
        try testing.expect(o.intact);
        try testing.expect(!o.done_in_hook);
        // The hash a seal stored is the records'.
        try f.mgr.verifyChain(&KEY);
    }
};

const digest_hex = std.fmt.bytesToHex(DIGEST, .lower);

test "a verification keeps the records it reads" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var buf: [64]u8 = undefined;
    for ([_][]const u8{ GRAPH, ROLE, &digest_hex, try f.aliceHmac(&buf) }) |text| {
        Race.run(&f, text, false) catch |err| {
            std.debug.print("verify, reading '{s}': {s}\n", .{ text, @errorName(err) });
            return err;
        };
    }
}

test "a seal signs the records as they are" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    for ([_][]const u8{ GRAPH, ROLE, &digest_hex }) |text| {
        Race.run(&f, text, true) catch |err| {
            std.debug.print("seal, reading '{s}': {s}\n", .{ text, @errorName(err) });
            return err;
        };
    }
}

const Holder = struct {
    var held = std.atomic.Value(bool).init(false);
    var release = std.atomic.Value(bool).init(false);
    var thread: std.Thread = undefined;

    fn start() !void {
        held.store(false, .release);
        release.store(false, .release);
        thread = try std.Thread.spawn(.{}, run, .{});
        while (!held.load(.acquire)) h.io().sleep(.fromMilliseconds(1), .awake) catch {};
    }

    fn stop() void {
        release.store(true, .release);
        thread.join();
    }

    fn run() void {
        const adapter = graph_store.getGlobalAdapter().?;
        const mg = adapter.acquireGraphWriteLock(SECURITY) catch unreachable;
        held.store(true, .release);
        while (!release.load(.acquire)) h.io().sleep(.fromMilliseconds(1), .awake) catch {};
        adapter.releaseGraphWriteLock(mg);
    }
};

test "a verification that cannot get the graph is no verdict" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    agm_mod.security_read_wait_ns = 200 * std.time.ns_per_ms;
    defer agm_mod.security_read_wait_ns = agm_mod.SECURITY_READ_WAIT_NS;
    {
        try Holder.start();
        defer Holder.stop();
        const err = if (f.mgr.verifyChain(&KEY)) |_| return error.VerifiedABusyGraph else |e| e;
        try testing.expectEqual(error.SecurityStoreUnavailable, err);
        try testing.expect(!Manager.isChainTamperVerdict(err));
        try testing.expectError(error.SecurityStoreUnavailable, f.mgr.diagnoseChain(&KEY));
        // The periodic check gives up too, and lets the store lock go.
        f.mgr.runVerifyRound();
        try testing.expect(graph_store.tryAcquireStoreLock());
        graph_store.releaseStoreLock();
    }
    try f.mgr.verifyChain(&KEY);
}
