// CANARY: REQ=REQ-SONNY-7102-CDC-STRICT-REFUSED; FEATURE="CDCProcedures"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_sonny7102_tenant_scope_fail_closed.zig; OWNER=security; UPDATED=2026-12-04
//
// SONNY-7102: every read surface fails closed without a tenant scope under
// strict tenancy.
//
// `tenancy.resolveTenantFilter` already failed closed for MATCH, planned
// reads, FTS, `CALL algo.*` and knn(), but:
//
//   * no test pinned knn() with no tenant scope under strict tenancy, on the
//     scan path or the vector-index path;
//   * change data capture is not tenant-scoped at all (its events, counters
//     and malformed-record snapshots are the whole process's). Under strict
//     tenancy it is now refused: every `CALL cdc.*`, starting the engine,
//     and the CDC_DIAGNOSTICS / CDC_CONTROL frames (`cdcTenancyRefusal`, the
//     check both transports make after the Admin check).
const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const th = @import("sonny6338_tenant_harness.zig");

const tenancy = geode.tenancy;
const storage_dispatch = geode.storage_dispatch;
const Harness = th.Harness;

const knn_q = "RETURN knn('emb', vectorf32([0.0, 1.0]), 10, 'l2') AS ids";

fn checkKnnUnscoped(index: bool) !void {
    // Permissive while seeding (the harness's admin reads turn strict off
    // only for a harness built strict).
    var h = try Harness.init(testing.allocator, false);
    defer h.deinit();
    try h.exec(th.U, "CREATE (:V {who: 'u', emb: vectorf32([0.0, 1.0])})");
    try h.exec(th.P, "CREATE (:V {who: 'p', emb: vectorf32([0.0, 1.2])})");
    if (index) try h.exec(null, "CREATE INDEX v_emb ON V (emb) USING vector");
    const u = try h.nodeId("V", "u");

    tenancy.setStrictTenancy(true);
    defer tenancy.setStrictTenancy(false);

    // No scope, an empty one and "default": refused, never widened to every tenant.
    try testing.expectError(error.TenantScopeRequired, h.run(null, knn_q));
    try testing.expectError(error.TenantScopeRequired, h.run("", knn_q));
    try testing.expectError(error.TenantScopeRequired, h.run("default", knn_q));
    // Inside a larger statement too.
    try testing.expectError(error.TenantScopeRequired, h.run(null, "MATCH (n:V) WHERE id(n) IN knn('emb', vectorf32([0.0, 1.0]), 10, 'l2') RETURN count(n)"));

    // A scoped session still answers, with its own tenant's rows only.
    const ids = try h.ids(th.U, knn_q);
    try testing.expectEqual(@as(usize, 1), ids.len);
    try testing.expectEqual(u, ids[0]);
}

test "SONNY-7102 knn() with no tenant scope under strict tenancy is refused (scan path)" {
    try checkKnnUnscoped(false);
}

test "SONNY-7102 knn() with no tenant scope under strict tenancy is refused (vector index path)" {
    try checkKnnUnscoped(true);
}

test "SONNY-7102 every CALL cdc.* is refused under strict tenancy, and answers without it" {
    var h = try Harness.init(testing.allocator, false);
    defer h.deinit();
    // CDC administration is Admin only (SONNY-6570): run as the admin.
    h.ctx.role = .Admin;
    h.ctx.user = "admin";

    // Permissive: the CDC procedures answer for the admin.
    _ = try h.run(null, "CALL cdc.status()");

    tenancy.setStrictTenancy(true);
    defer tenancy.setStrictTenancy(false);
    const procs = [_][]const u8{
        "CALL cdc.status()",
        "CALL cdc.enable()",
        "CALL cdc.get_events()",
        "CALL cdc.export_diagnostics()",
        "CALL cdc.reset_guardrails()",
    };
    for (procs) |q| {
        // Unscoped and tenant-scoped sessions alike: CDC is not tenant-scoped.
        try testing.expectError(error.CdcRefusedStrictTenancy, h.run(null, q));
        try testing.expectError(error.CdcRefusedStrictTenancy, h.run(th.P, q));
    }
}

test "SONNY-7102 starting the CDC engine is refused under strict tenancy" {
    tenancy.setStrictTenancy(true);
    defer tenancy.setStrictTenancy(false);
    try testing.expectError(error.CdcRefusedStrictTenancy, storage_dispatch.enableCdc());
    try testing.expectError(error.CdcRefusedStrictTenancy, storage_dispatch.refuseCdcUnderStrictTenancy());
}

test "SONNY-7102 the CDC frames' shared refusal is strict_tenancy (42501) under strict tenancy only" {
    tenancy.setStrictTenancy(false);
    try testing.expect(storage_dispatch.cdcTenancyRefusal() == null);
    tenancy.setStrictTenancy(true);
    defer tenancy.setStrictTenancy(false);
    const r = storage_dispatch.cdcTenancyRefusal() orelse return error.NotRefused;
    try testing.expectEqual(storage_dispatch.CdcRefusal.strict_tenancy, r);
    try testing.expectEqualStrings("42501", r.sqlstate());
}

test "SONNY-7102 a CDC refusal maps to SQLSTATE 42501 on the wire" {
    const info = geode.proto_util.mapError(error.CdcRefusedStrictTenancy);
    try testing.expectEqualStrings("42501", info.code);
}
