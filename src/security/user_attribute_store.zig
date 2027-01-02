// CANARY: REQ=GAP-0284; FEATURE="ABAC user attribute store"; ASPECT=GlobalStore; STATUS=TESTED; TEST=geode-test-harness/geodetestlab-cli/specs/abac_attribute_policies.yml; OWNER=security; UPDATED=2026-05-22
//
// Process-global ABAC attribute side-table. Lives in security/ so that
// principal_derive.zig (also in security/) can populate Principal.attributes
// without depending on the execution layer.
//
// Writer: src/execution/auth_dispatch.zig (ALTER USER ... SET/REMOVE ATTRIBUTE).
// Readers: src/security/principal_derive.zig (derivePrincipal()) and
//          src/security/rls_core.zig (RLS expression VM `load_attr` opcode).
//
// GAP-0284 lifetime fix: the store MUST own its memory with a process-stable
// allocator, never a request-scoped one. The previous design dup'd keys and
// values with whatever allocator the caller (an auth-dispatch request) handed
// in and initialized the global map with it; once that request's arena was
// freed the entire ABAC side-table was freed/corrupted, so a later query by a
// different connection saw zero attributes and every restrictive ABAC RLS
// policy denied all rows. The store now ignores the caller-supplied allocator
// for storage and uses `std.heap.c_allocator`, which is valid for the whole
// process lifetime.
const std = @import("std");

// Process-stable allocator. `std.heap.c_allocator` is backed by libc malloc and
// is valid for the entire process lifetime — exactly the contract a global
// side-table needs.
var store_alloc: std.mem.Allocator = std.heap.c_allocator;

var g_attrs: std.StringHashMap(std.StringHashMap([]const u8)) = undefined;
var g_attrs_init: bool = false;

/// SEC-011: counts every change (`security/authorization_epoch.zig`).
pub var changes: std.atomic.Value(u64) = .init(0);
/// How many of them this thread made (`authorization_epoch.ofRequest`).
pub threadlocal var own_changes: u64 = 0;

fn changed() void {
    own_changes +%= 1;
    _ = changes.fetchAdd(1, .acq_rel);
}
var g_attrs_mu: std.Io.Mutex = std.Io.Mutex.init;

// CANARY: REQ=REQ-AUDIT-AZ-02-ATTRIBUTE-GENERATION; FEATURE="ABAC user attribute store"; ASPECT=Generation; STATUS=TESTED; TEST=tests/test_audit_access_unit.zig; OWNER=security; UPDATED=2026-12-22
/// AZ-02: moves with every change, before the store is unlocked, so that a
/// decision computed from the old attributes is not cached under the new
/// value (part of the decision cache key, `gps.decide`).
pub fn generation() u64 {
    return changes.load(.acquire);
}

fn ensureInit() void {
    if (!g_attrs_init) {
        g_attrs = std.StringHashMap(std.StringHashMap([]const u8)).init(store_alloc);
        g_attrs_init = true;
    }
}

/// Set attribute key=value for username. Replaces existing value if present.
/// The `allocator` parameter is accepted for source-compatibility but ignored;
/// storage uses a process-stable allocator (see file header).
pub fn setAttribute(
    allocator: std.mem.Allocator,
    username: []const u8,
    key: []const u8,
    value: []const u8,
) !void {
    _ = allocator;
    g_attrs_mu.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer g_attrs_mu.unlock(std.Io.Threaded.global_single_threaded.io());
    defer changed();
    ensureInit();
    // CANARY: REQ=REQ-SONNY-6377-ATTR-STORE-OOM; FEATURE="ABAC user attribute store"; ASPECT=AllOrNothingSet; STATUS=TESTED; TEST=tests/test_sonny6377_security_residuals.zig; OWNER=security; UPDATED=2026-11-12
    // SONNY-6377: every allocation that can fail happens before the store
    // changes. An allocation failure after a new user's entry was inserted
    // left it with the caller's (borrowed) username as its key and an
    // undefined attribute map; one after the old value was removed lost it.
    const key_copy = try store_alloc.dupe(u8, key);
    errdefer store_alloc.free(key_copy);
    const value_copy = try store_alloc.dupe(u8, value);
    errdefer store_alloc.free(value_copy);

    const entry = try g_attrs.getOrPut(username);
    if (!entry.found_existing) {
        const username_copy = store_alloc.dupe(u8, username) catch |err| {
            g_attrs.removeByPtr(entry.key_ptr);
            return err;
        };
        entry.key_ptr.* = username_copy;
        entry.value_ptr.* = std.StringHashMap([]const u8).init(store_alloc);
    }
    // A failure here leaves the user's entry whole (possibly empty).
    const attr = try entry.value_ptr.getOrPut(key);
    if (attr.found_existing) {
        store_alloc.free(attr.key_ptr.*);
        store_alloc.free(attr.value_ptr.*);
    }
    attr.key_ptr.* = key_copy;
    attr.value_ptr.* = value_copy;
}

/// Remove attribute key from username. Returns true if removed.
/// The `allocator` parameter is accepted for source-compatibility but ignored.
pub fn removeAttribute(username: []const u8, key: []const u8, allocator: std.mem.Allocator) bool {
    _ = allocator;
    g_attrs_mu.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer g_attrs_mu.unlock(std.Io.Threaded.global_single_threaded.io());
    defer changed();
    if (!g_attrs_init) return false;
    if (g_attrs.getPtr(username)) |attrs| {
        if (attrs.fetchRemove(key)) |old| {
            store_alloc.free(old.key);
            store_alloc.free(old.value);
            return true;
        }
    }
    return false;
}

fn freeAttributes(a: std.mem.Allocator, attrs: *std.StringHashMap([]const u8)) void {
    var it = attrs.iterator();
    while (it.next()) |kv| {
        a.free(kv.key_ptr.*);
        a.free(kv.value_ptr.*);
    }
    attrs.deinit();
}

// CANARY: REQ=REQ-AUDIT-AZ-05-DROP-FORGETS-ATTRIBUTES; FEATURE="ABAC user attribute store"; ASPECT=ForgetUser; STATUS=TESTED; TEST=tests/test_audit_access.zig; OWNER=security; UPDATED=2026-12-22
/// AZ-05: `username` was dropped: whoever is created under the name next
/// does not inherit its attributes.
pub fn forgetUser(username: []const u8) void {
    g_attrs_mu.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer g_attrs_mu.unlock(std.Io.Threaded.global_single_threaded.io());
    if (!g_attrs_init) return;
    var old = g_attrs.fetchRemove(username) orelse return;
    freeAttributes(store_alloc, &old.value);
    store_alloc.free(old.key);
    changed();
}

// CANARY: REQ=REQ-AUDIT-AZ-08-ATTRIBUTE-COPY; FEATURE="ABAC user attribute store"; ASPECT=CopyUnderLock; STATUS=TESTED; TEST=tests/test_audit_access_unit.zig; OWNER=security; UPDATED=2026-12-22
/// AZ-08: a copy of `username`'s attribute `key` (free with `allocator`), or
/// null. The store used to hand out a pointer to its map, which a change on
/// another connection frees.
pub fn copyValue(allocator: std.mem.Allocator, username: []const u8, key: []const u8) std.mem.Allocator.Error!?[]u8 {
    g_attrs_mu.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer g_attrs_mu.unlock(std.Io.Threaded.global_single_threaded.io());
    if (!g_attrs_init) return null;
    const attrs = g_attrs.getPtr(username) orelse return null;
    const value = attrs.get(key) orelse return null;
    return try allocator.dupe(u8, value);
}

/// Snapshot the current attribute set for `username` into an allocator-owned
/// slice that can live as long as a Principal does (one request). Returns
/// an empty slice if no attributes are set. The returned slice and its
/// element strings are all heap-allocated; callers free them.
pub fn snapshotEntries(
    allocator: std.mem.Allocator,
    username: []const u8,
    Entry: type,
) ![]Entry {
    g_attrs_mu.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer g_attrs_mu.unlock(std.Io.Threaded.global_single_threaded.io());
    if (!g_attrs_init) return try allocator.alloc(Entry, 0);
    const attrs = g_attrs.getPtr(username) orelse return try allocator.alloc(Entry, 0);
    const n = attrs.count();
    if (n == 0) return try allocator.alloc(Entry, 0);
    const out = try allocator.alloc(Entry, n);
    var i: usize = 0;
    errdefer {
        for (out[0..i]) |e| {
            allocator.free(e.key);
            allocator.free(e.value);
        }
        allocator.free(out);
    }
    var it = attrs.iterator();
    while (it.next()) |kv| : (i += 1) {
        const key = try allocator.dupe(u8, kv.key_ptr.*);
        errdefer allocator.free(key);
        out[i] = .{ .key = key, .value = try allocator.dupe(u8, kv.value_ptr.*) };
    }
    return out;
}

/// Tests only (SONNY-6377): route the store's allocations through `a`, e.g.
/// a `std.testing.FailingAllocator`. Production never calls this.
pub fn setAllocatorForTesting(a: std.mem.Allocator) void {
    g_attrs_mu.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer g_attrs_mu.unlock(std.Io.Threaded.global_single_threaded.io());
    store_alloc = a;
}

/// Tests only (SONNY-6377): free every entry with `a` (the allocator the
/// entries came from, or the one under it) and empty the store; `a` stays
/// the store's allocator.
pub fn resetForTesting(a: std.mem.Allocator) void {
    g_attrs_mu.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    defer g_attrs_mu.unlock(std.Io.Threaded.global_single_threaded.io());
    store_alloc = a;
    if (!g_attrs_init) return;
    var it = g_attrs.iterator();
    while (it.next()) |entry| {
        freeAttributes(a, entry.value_ptr);
        a.free(entry.key_ptr.*);
    }
    g_attrs.deinit();
    g_attrs_init = false;
    changed();
}
