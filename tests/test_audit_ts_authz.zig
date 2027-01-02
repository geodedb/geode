// SPDX-License-Identifier: Apache-2.0
//! SR-1: a time-series read needs read access to the session graph and a write
//! needs write access. A principal with no role and a deny policy cannot be
//! made over the wire, so this runs the real gRPC Execute handler in process.
//!
//! CANARY: REQ=REQ-TS-SCOPE-001; FEATURE="TimeSeriesScope"; ASPECT=Authorization; STATUS=TESTED; TEST=tests/test_audit_ts_authz.zig; OWNER=security; UPDATED=2026-12-22

const std = @import("std");
const geode = @import("geode");
const wd = @import("sonny2753_gps_world.zig");

const A = wd.policy_catalog.Action;
const range = "CALL geode.ts.range(1, 'revenue', 0, 1000)";
const value = "RETURN timeseries.value(1, 'revenue', 100) AS v";
const insert = "CALL geode.ts.insert(1, 'revenue', 100, 7)";

const Env = struct {
    w: wd.World,
    store: geode.timeseries.Store,

    fn init(self: *Env) !void {
        try self.w.init();
        self.store = geode.timeseries.Store.init(std.testing.allocator);
        geode.eval.setGlobalTimeseriesStore(&self.store);
    }

    fn deinit(self: *Env) void {
        geode.eval.setGlobalTimeseriesStore(null);
        self.store.deinit();
        self.w.deinit();
    }
};

test "SR-1: a user with no role reaches only the graph it is granted" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const w = &env.w;
    const none = try w.session("nora", .None, null);
    for ([_][]const u8{ range, value, insert }) |q| try wd.expectDenied(w.ga(), none, q);
    try w.grant("nora", "g1", wd.READ);
    const granted = try w.session("nora", .None, "g1");
    try wd.expectRuns(w.ga(), granted, value);
    // A procedure needs a role, whatever the grant.
    try wd.expectDenied(w.ga(), granted, range);
    try wd.expectDenied(w.ga(), granted, insert);
    const other = try w.session("nora", .None, null);
    try wd.expectDenied(w.ga(), other, value);
}

test "SR-1: a deny policy on a graph stops its series and nothing elsewhere" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const w = &env.w;
    try w.policy("no_reads_g1", "g1", &[_]A{.read}, .deny);
    try w.policy("no_writes_g2", "g2", &[_]A{.write}, .deny);
    const g1 = try w.session("rita", .ReadWrite, "g1");
    try wd.expectDenied(w.ga(), g1, range);
    try wd.expectDenied(w.ga(), g1, value);
    const g2 = try w.session("rita", .ReadWrite, "g2");
    try wd.expectRuns(w.ga(), g2, range);
    try wd.expectDenied(w.ga(), g2, insert);
    try wd.expectRuns(w.ga(), try w.session("rita", .ReadWrite, null), insert);
}

test "SR-1: the series a session names depends on its tenant and graph" {
    var env: Env = undefined;
    try env.init();
    defer env.deinit();
    const catalog = try geode.execution.ensureCatalogInstance(std.testing.allocator);
    defer geode.execution.cleanupCatalogInstance();

    var ids: [3]?u128 = undefined;
    for ([_]?[]const u8{ null, "acme", "globex" }, &ids) |tenant, *id| {
        const context = geode.execution.ExecutionContext{ .catalog = catalog, .tenant_id = tenant };
        const key = try geode.ts_scope.seriesKey(std.testing.allocator, context, .read, 1, "revenue");
        try std.testing.expectEqual(@as(i64, 1), key.device_id);
        id.* = key.id;
    }
    try std.testing.expectEqual(@as(?u128, null), ids[0]);
    try std.testing.expect(ids[1] != null and ids[2] != null);
    try std.testing.expect(ids[1].? != ids[2].?);
}
