// Reproduction tests for the RBAC GRANT → restart HMAC chain corruption bug.
//
// Symptom:
//   1. Operator runs `GRANT <action> ON GRAPH <g> TO <u>` (any action).
//   2. Live server continues serving requests normally.
//   3. On next server restart, `verifyChain` returns `RecordHmacMismatch`,
//      which `src/server/server_init.zig:400` wraps in `error.AuthChainTampered`.
//      All authentications then time out.
//
// Suspected root cause (working hypothesis, to be confirmed by the failing
// test):
//   `verifyGraphGrantRecords` (auth_graph_manager.zig:1145) recomputes the
//   per-grant HMAC from properties read off the graph node and compares it to
//   the `hmac` property stored at seal time. If any of the property values
//   reconstruct differently after a WAL replay (e.g. type widening, missing
//   default, or sealing order vs. the chain root persisted by
//   `persistChainRoot`), the comparison fails.
//
// Spec pin: ../geode-test-harness/geodetestlab-cli/specs/rbac_grant_write_chain_corruption_pin.yml
//
// These tests MUST fail today; they pin the bug. They will start passing
// once the fix in `auth_graph_manager.zig` (seal/verify symmetry) lands.

const std = @import("std");
const testing = std.testing;

const geode = @import("geode");
const graph_store = geode.graph_store;

const auth_graph_manager = @import("auth_graph_manager");
const geode_auth = @import("geode_auth");
const user_storage = @import("user_storage");
const cli_auth = @import("cli_auth_helpers");

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const ADMIN_PASSWORD_ENV = "GEODE_ADMIN_PASSWORD";
const DEFAULT_PASSWORD_ENV = "GEODE_DEFAULT_PASSWORD";

fn setEnv(name: [:0]const u8, value: [:0]const u8) !void {
    if (setenv(name.ptr, value.ptr, 1) != 0) return error.SetEnvFailed;
}

fn unsetEnv(name: [:0]const u8) void {
    _ = unsetenv(name.ptr);
}

fn clearAdminPasswordEnv() void {
    unsetEnv(ADMIN_PASSWORD_ENV);
    unsetEnv(DEFAULT_PASSWORD_ENV);
}

// -- Test 1: GRANT READ + restart ----------------------------------------
//
// READ is the safe baseline per the canonical spec, but the reported bug
// claims ANY GRANT triggers chain corruption on restart. This test pins
// READ specifically so we can tell whether the bug is action-specific
// (only WRITE/SCHEMA/ALL) or universal.
test "GRANT READ survives data-dir reload (verifyChain must succeed)" {
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const data_dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer allocator.free(data_dir);

    clearAdminPasswordEnv();
    try setEnv(ADMIN_PASSWORD_ENV, "initialpass1");
    defer unsetEnv(ADMIN_PASSWORD_ENV);

    const hmac_key = [_]u8{0x11} ** 32;

    // Step 1: bootstrap admin, create a non-superuser, grant READ.
    {
        var mgr = try cli_auth.initCliAuthManager(allocator, data_dir);
        const bootstrap = try mgr.bootstrapDefaultAdmin(&hmac_key);
        allocator.free(bootstrap.username);
        allocator.free(bootstrap.password);

        const pw_hash = try geode_auth.hashPasswordArgon2id(allocator, "alicepass1234");
        defer allocator.free(pw_hash);
        const alice_id = try mgr.createUser(&hmac_key, "alice", "alice@example.com", pw_hash, false);
        try mgr.grantUserGraphPermission(&hmac_key, alice_id, "trade", 0); // 0 = READ

        // Chain must verify in-process immediately after seal.
        try mgr.verifyChain(&hmac_key);

        cli_auth.deinitAndSaveCliAuth(allocator, &mgr);
        graph_store.deinitGlobalStore();
    }

    // Step 2: re-open the data dir as `serve` would.
    {
        const store = try graph_store.initGlobalStore(allocator, data_dir);
        defer graph_store.deinitGlobalStore();

        var mgr = try auth_graph_manager.AuthGraphManager.init(allocator, store);
        defer mgr.deinit();

        // Bug: returns error.RecordHmacMismatch -> wrapped to AuthChainTampered
        // by server_init.zig:400.
        try mgr.verifyChain(&hmac_key);
    }
}

// -- Test 2: GRANT WRITE + restart ---------------------------------------
//
// The canonical spec rbac_grant_write_chain_corruption_pin.yml claims WRITE
// specifically corrupts. This test pins WRITE so we can characterize the
// bug surface alongside READ above.
test "GRANT WRITE survives data-dir reload (verifyChain must succeed)" {
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const data_dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer allocator.free(data_dir);

    clearAdminPasswordEnv();
    try setEnv(ADMIN_PASSWORD_ENV, "initialpass1");
    defer unsetEnv(ADMIN_PASSWORD_ENV);

    const hmac_key = [_]u8{0x22} ** 32;

    {
        var mgr = try cli_auth.initCliAuthManager(allocator, data_dir);
        const bootstrap = try mgr.bootstrapDefaultAdmin(&hmac_key);
        allocator.free(bootstrap.username);
        allocator.free(bootstrap.password);

        const pw_hash = try geode_auth.hashPasswordArgon2id(allocator, "evepass-12345");
        defer allocator.free(pw_hash);
        const eve_id = try mgr.createUser(&hmac_key, "eve", "eve@example.com", pw_hash, false);
        try mgr.grantUserGraphPermission(&hmac_key, eve_id, "trade", 1); // 1 = WRITE

        try mgr.verifyChain(&hmac_key);

        cli_auth.deinitAndSaveCliAuth(allocator, &mgr);
        graph_store.deinitGlobalStore();
    }

    {
        const store = try graph_store.initGlobalStore(allocator, data_dir);
        defer graph_store.deinitGlobalStore();

        var mgr = try auth_graph_manager.AuthGraphManager.init(allocator, store);
        defer mgr.deinit();

        try mgr.verifyChain(&hmac_key);
    }
}

// -- Test 3: GRANT SCHEMA + restart --------------------------------------
test "GRANT SCHEMA survives data-dir reload (verifyChain must succeed)" {
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const data_dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer allocator.free(data_dir);

    clearAdminPasswordEnv();
    try setEnv(ADMIN_PASSWORD_ENV, "initialpass1");
    defer unsetEnv(ADMIN_PASSWORD_ENV);

    const hmac_key = [_]u8{0x33} ** 32;

    {
        var mgr = try cli_auth.initCliAuthManager(allocator, data_dir);
        const bootstrap = try mgr.bootstrapDefaultAdmin(&hmac_key);
        allocator.free(bootstrap.username);
        allocator.free(bootstrap.password);

        const pw_hash = try geode_auth.hashPasswordArgon2id(allocator, "schemaadmin-12");
        defer allocator.free(pw_hash);
        const dba_id = try mgr.createUser(&hmac_key, "dba", "dba@example.com", pw_hash, false);
        try mgr.grantUserGraphPermission(&hmac_key, dba_id, "trade", 2); // 2 = SCHEMA

        try mgr.verifyChain(&hmac_key);

        cli_auth.deinitAndSaveCliAuth(allocator, &mgr);
        graph_store.deinitGlobalStore();
    }

    {
        const store = try graph_store.initGlobalStore(allocator, data_dir);
        defer graph_store.deinitGlobalStore();

        var mgr = try auth_graph_manager.AuthGraphManager.init(allocator, store);
        defer mgr.deinit();

        try mgr.verifyChain(&hmac_key);
    }
}

// -- Test 4: multiple grants survive restart ----------------------------
//
// Real workloads layer many grants. Pin the multi-grant case so a partial
// fix that only addresses single-record sealing is caught.
test "multiple grants across users survive data-dir reload" {
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const data_dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    defer allocator.free(data_dir);

    clearAdminPasswordEnv();
    try setEnv(ADMIN_PASSWORD_ENV, "initialpass1");
    defer unsetEnv(ADMIN_PASSWORD_ENV);

    const hmac_key = [_]u8{0x44} ** 32;

    {
        var mgr = try cli_auth.initCliAuthManager(allocator, data_dir);
        const bootstrap = try mgr.bootstrapDefaultAdmin(&hmac_key);
        allocator.free(bootstrap.username);
        allocator.free(bootstrap.password);

        const pw_hash = try geode_auth.hashPasswordArgon2id(allocator, "userpass-12345");
        defer allocator.free(pw_hash);

        const a_id = try mgr.createUser(&hmac_key, "a", "a@example.com", pw_hash, false);
        const b_id = try mgr.createUser(&hmac_key, "b", "b@example.com", pw_hash, false);
        const c_id = try mgr.createUser(&hmac_key, "c", "c@example.com", pw_hash, false);

        try mgr.grantUserGraphPermission(&hmac_key, a_id, "g1", 0);
        try mgr.grantUserGraphPermission(&hmac_key, a_id, "g1", 1);
        try mgr.grantUserGraphPermission(&hmac_key, b_id, "g2", 0);
        try mgr.grantUserGraphPermission(&hmac_key, c_id, "g3", 2);

        try mgr.verifyChain(&hmac_key);

        cli_auth.deinitAndSaveCliAuth(allocator, &mgr);
        graph_store.deinitGlobalStore();
    }

    {
        const store = try graph_store.initGlobalStore(allocator, data_dir);
        defer graph_store.deinitGlobalStore();

        var mgr = try auth_graph_manager.AuthGraphManager.init(allocator, store);
        defer mgr.deinit();

        try mgr.verifyChain(&hmac_key);
    }
}
