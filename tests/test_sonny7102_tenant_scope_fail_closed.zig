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
//   * change data capture was not tenant-scoped at all. SONNY-7111 made it
//     tenant-bound (tests/test_sonny7111_cdc_tenant_binding.zig); under
//     strict tenancy what stays refused is a CDC consumer with no tenant,
//     and the process-wide surface: the engine's control and diagnostics
//     procedures and the CDC_DIAGNOSTICS / CDC_CONTROL frames
//     (`cdcTenancyRefusal`, the check both transports make after the Admin
//     check).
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

test "SONNY-7102 / SONNY-7111 under strict tenancy CALL cdc.* is refused unscoped, and the process-wide ones always" {
    var h = try Harness.init(testing.allocator, false);
    defer h.deinit();
    // CDC administration is Admin only (SONNY-6570): run as the admin.
    h.ctx.role = .Admin;
    h.ctx.user = "admin";

    // Permissive: the CDC procedures answer for the admin.
    _ = try h.run(null, "CALL cdc.status()");

    tenancy.setStrictTenancy(true);
    defer tenancy.setStrictTenancy(false);
    // Process-wide control and diagnostics: refused, scoped or not.
    const process_wide = [_][]const u8{
        "CALL cdc.enable()",
        "CALL cdc.disable()",
        "CALL cdc.export_diagnostics()",
        "CALL cdc.reset_guardrails()",
    };
    for (process_wide) |q| {
        try testing.expectError(error.CdcRefusedStrictTenancy, h.run(null, q));
        try testing.expectError(error.CdcRefusedStrictTenancy, h.run(th.P, q));
    }
    // SONNY-7111: the tenant-bound consumers: refused with no tenant; a
    // tenant-scoped session is answered (no engine here: 55000, or the
    // status of none).
    const tenant_bound = [_][]const u8{
        "CALL cdc.status()",
        "CALL cdc.subscribe()",
        "CALL cdc.get_events()",
        "CALL cdc.get_watermark()",
        "CALL cdc.get_dlq(10)",
        "CALL cdc.get_checkpoint('projector')",
        "CALL cdc.checkpoint('projector', 1)",
    };
    for (tenant_bound) |q| try testing.expectError(error.CdcRefusedStrictTenancy, h.run(null, q));
    _ = try h.run(th.P, "CALL cdc.status()");
    for (tenant_bound[1..]) |q| try testing.expectError(error.CdcNotEnabled, h.run(th.P, q));
    // Naming another tenant's stream is refused.
    try testing.expectError(error.CdcCrossTenant, h.run(th.P, "CALL cdc.subscribe('" ++ th.U ++ "')"));
}

test "SONNY-7102 / SONNY-7111 the process-wide CDC refusal holds under strict tenancy only" {
    // SONNY-7111: starting the engine (GEODE_CDC_ENABLE) is no longer
    // refused, its capture being tenant-bound; `CALL cdc.enable()` from a
    // session still is (above).
    try storage_dispatch.refuseCdcUnderStrictTenancy();
    tenancy.setStrictTenancy(true);
    defer tenancy.setStrictTenancy(false);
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
