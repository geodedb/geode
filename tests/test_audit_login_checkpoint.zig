// RD-6: the login lookup (`src/server/persistent_auth_resolver.zig`) reads the
// users, roles and edges of `__geode_security` by pointer into the store's
// caches. It held only the store lock, and a checkpoint, which frees what those
// caches evicted, excludes readers by the graph's own lock.
//
// CANARY: REQ=REQ-RD-6-LOGIN-CHECKPOINT; FEATURE="GQLAuthDDL"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_login_checkpoint.zig; OWNER=security; UPDATED=2026-12-23

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const user_storage = @import("user_storage");
const resolver = @import("persistent_auth_resolver");
const graph_store = geode.graph_store;

extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern fn unsetenv(name: [*:0]const u8) c_int;
const cache_caps = [_][*:0]const u8{ "GEODE_NODE_CACHE_ENTRIES", "GEODE_EDGE_CACHE_ENTRIES", "GEODE_ADJ_CACHE_ENTRIES" };

const SEC = graph_store.SECURITY_GRAPH_NAME;
const n_users = 200;

fn nap(ms: i64) void {
    std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(ms), .awake) catch {};
}

/// `n_users` persisted users, u0 .., each with the role ReadOnly, and caches
/// of one entry a shard.
const Deployment = struct {
    tmp: testing.TmpDir,
    dir: []u8,

    fn init() !Deployment {
        for (cache_caps) |name| _ = setenv(name, "1", 1);
        graph_store.deinitGlobalStore();
        var self: Deployment = .{ .tmp = testing.tmpDir(.{}), .dir = undefined };
        errdefer self.tmp.cleanup();
        var cwd: [std.fs.max_path_bytes]u8 = undefined;
        const n = try std.process.currentPath(std.Io.Threaded.global_single_threaded.io(), &cwd);
        self.dir = try std.fmt.allocPrint(testing.allocator, "{s}/.zig-cache/tmp/{s}", .{ std.mem.trimEnd(u8, cwd[0..n], "\x00"), self.tmp.sub_path });
        errdefer testing.allocator.free(self.dir);
        // The testing allocator overwrites what is freed.
        const store = try graph_store.initGlobalStore(testing.allocator, self.dir);
        var backend = try user_storage.UserStorageBackend.init(testing.allocator, store);
        defer backend.deinit();
        try backend.persistRole(9000, "readonly", "", 0, 0, false);
        for (0..n_users) |i| {
            var name: [16]u8 = undefined;
            const id = 1000 + i;
            _ = try backend.upsertManagedUser(.{
                .user_id = id,
                .username = try std.fmt.bufPrint(&name, "u{d}", .{i}),
                .email = "user@localhost",
                .password_hash = "$argon2id$v=19$m=19456,t=2,p=1$" ++ ("0" ** 32) ++ "$" ++ ("0" ** 64),
                .is_active = true,
            });
            _ = try backend.assignUserRole(id, 9000);
        }
        return self;
    }

    fn deinit(self: *Deployment) void {
        graph_store.deinitGlobalStore();
        graph_store.setDataDirOverride(testing.allocator, null);
        testing.allocator.free(self.dir);
        self.tmp.cleanup();
        for (cache_caps) |name| _ = unsetenv(name);
    }
};

/// One login lookup: the user, with its role.
fn lookUp(i: usize) !void {
    var buf: [16]u8 = undefined;
    const name = try std.fmt.bufPrint(&buf, "u{d}", .{i});
    var user = (try resolver.lookupPersistentAuthUser(null, std.heap.smp_allocator, name)) orelse return error.UserNotFound;
    defer user.deinit(std.heap.smp_allocator);
    try testing.expectEqualStrings(name, user.username);
    try testing.expectEqual(geode.user_management.Role.ReadOnly, user.role);
}

const Lookups = struct {
    done: std.atomic.Value(u32) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(u32) = .init(0),

    fn one(self: *Lookups) void {
        lookUp(7) catch |err| self.fail(err);
        _ = self.done.fetchAdd(1, .release);
    }

    fn many(self: *Lookups, seed: usize) void {
        var i = seed;
        while (!self.stop.load(.acquire)) : (i += 37) {
            lookUp(i % n_users) catch |err| self.fail(err);
            _ = self.done.fetchAdd(1, .release);
        }
    }

    fn fail(self: *Lookups, err: anyerror) void {
        if (self.failed.fetchAdd(1, .monotonic) == 0) std.debug.print("lookup: {s}\n", .{@errorName(err)});
    }
};

test "RD-6: a login lookup waits for whoever holds the security graph, as a checkpoint does" {
    var d = try Deployment.init();
    defer d.deinit();
    const adapter = graph_store.getGlobalAdapter().?;
    var l: Lookups = .{};
    const mg = try adapter.acquireGraphWriteLock(SEC);
    const t = std.Thread.spawn(.{}, Lookups.one, .{&l}) catch |err| {
        adapter.releaseGraphWriteLock(mg);
        return err;
    };
    nap(1500);
    const early = l.done.load(.acquire);
    adapter.releaseGraphWriteLock(mg);
    t.join();
    try testing.expectEqual(@as(u32, 0), early);
    try testing.expectEqual(@as(u32, 1), l.done.load(.acquire));
    try testing.expectEqual(@as(u32, 0), l.failed.load(.acquire));
}

test "RD-6: a thread that holds the security graph itself can look up a user" {
    var d = try Deployment.init();
    defer d.deinit();
    const adapter = graph_store.getGlobalAdapter().?;
    {
        const mg = try adapter.acquireGraphWriteLock(SEC);
        defer adapter.releaseGraphWriteLock(mg);
        try lookUp(1);
    }
    {
        const held = graph_store.acquireGraphReadLock(SEC);
        defer graph_store.releaseGraphLock(held);
        try lookUp(2);
    }
    // Everything the lookups took is free again.
    adapter.releaseGraphWriteLock(try adapter.acquireGraphWriteLock(SEC));
    try testing.expect(!graph_store.storeLockHeldByCurrentThread());
}

test "RD-6: login lookups while checkpoints of the security graph run" {
    var d = try Deployment.init();
    defer d.deinit();
    const adapter = graph_store.getGlobalAdapter().?;
    var l: Lookups = .{};
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    defer for (threads[0..started]) |t| t.join();
    defer l.stop.store(true, .release);
    for (&threads, 0..) |*t, i| {
        t.* = try std.Thread.spawn(.{}, Lookups.many, .{ &l, i * 11 });
        started += 1;
    }
    var checkpoints: usize = 0;
    for (0..60) |_| {
        nap(100);
        adapter.checkpointGraph(SEC) catch |err| if (err == error.CheckpointLockBusy) continue else return err;
        checkpoints += 1;
    }
    try testing.expect(checkpoints > 10);
    try testing.expectEqual(@as(u32, 0), l.failed.load(.acquire));
    try testing.expect(l.done.load(.acquire) > 60);
}
