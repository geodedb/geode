// SPDX-License-Identifier: Apache-2.0
//! Which series a session means by `(device_id, metric)`, and whether it may
//! read or write it. A series belongs to a tenant and a graph; neither comes
//! from the client's arguments.
//!
//! The default tenant's series on the default graph keep the engine id derived
//! from `(device_id, metric)`, which is what stored data has. Every other scope
//! has an id in a range reserved by its top 32 bits, derived with SHA-256. The
//! derivation names the tenant's registration time and the graph's uuid, so a
//! tenant or graph recreated under the same name has new ids: what the dropped
//! one wrote stays on disk and nothing can address it.

const std = @import("std");
const cb = @import("crypto_backend");

const ts = @import("../timeseries/timeseries.zig");
const graph_store = @import("../graph_store.zig");
const execution = @import("../execution.zig");
const session_graph = @import("session_graph.zig");
const tenancy = @import("tenancy.zig");
const tenant_registry = @import("../security/tenant_registry.zig");
const gps = @import("../security/gps.zig");

pub const Access = enum { read, write };
pub const Error = error{ Unauthorized, TenantScopeRequired, InvalidArgs, OutOfMemory, Unsupported };

// CANARY: REQ=REQ-TS-SCOPE-001; FEATURE="TimeSeriesScope"; ASPECT=TenantAndGraphBoundary; STATUS=TESTED; TEST=tests/test_audit_ts_wire.zig; OWNER=security; UPDATED=2026-12-22
/// The key of `(device_id, metric)` in the tenant and graph of `context`.
pub fn seriesKey(
    allocator: std.mem.Allocator,
    context: execution.ExecutionContext,
    access: Access,
    device_id: i64,
    metric: []const u8,
) Error!ts.SeriesKey {
    const graph = session_graph.current(context);
    if (context.principal) |principal| {
        const permitted = switch (access) {
            .read => gps.graphReadPermitted(allocator, principal, graph),
            .write => gps.writePermittedOn(allocator, principal, graph),
        };
        if (!permitted) return error.Unauthorized;
    }
    return keyIn(allocator, try tenancy.resolveTenantFilter(context.tenant_id), graph, device_id, metric);
}

/// The key of `(device_id, metric)` in `graph` of `tenant` (null: the default
/// tenant). `Unauthorized` when there is no such graph.
pub fn keyIn(
    allocator: std.mem.Allocator,
    tenant: ?[]const u8,
    graph: []const u8,
    device_id: i64,
    metric: []const u8,
) Error!ts.SeriesKey {
    const default_graph = std.mem.eql(u8, graph, graph_store.DEFAULT_GRAPH_NAME);

    var key = ts.SeriesKey{ .device_id = device_id, .metric = metric };
    if (tenant == null and default_graph) {
        // A metric name whose id falls in the reserved range would address
        // another scope's series.
        var store: ts.Store = undefined;
        if (ts.isScopedId(store.hashKey(key))) return error.InvalidArgs;
        return key;
    }

    const graph_uuid: [16]u8 = if (default_graph)
        @splat(0)
    else
        graph_store.GraphStore.getGraphUuid(graph) orelse return error.Unauthorized;
    key.id = try scopedId(allocator, tenant orelse "", try tenantRegisteredAt(allocator, tenant), graph_uuid, device_id, metric);
    return key;
}

/// 0 for a tenant the registry does not hold, which cannot be dropped.
fn tenantRegisteredAt(allocator: std.mem.Allocator, tenant: ?[]const u8) Error!i64 {
    const tid = tenant orelse return 0;
    const registry = tenant_registry.getGlobalRegistry() orelse return 0;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const record = registry.get(arena.allocator(), tid) catch |err| return switch (err) {
        error.TenantNotFound => 0,
        else => error.OutOfMemory,
    };
    return record.created_at_ms;
}

/// Every field before the metric has a fixed or a prefixed length, so no two
/// scopes encode alike whatever the metric is.
fn scopedId(
    allocator: std.mem.Allocator,
    tenant: []const u8,
    registered_at: i64,
    graph_uuid: [16]u8,
    device_id: i64,
    metric: []const u8,
) Error!u128 {
    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(allocator);
    var fixed: [8]u8 = undefined;
    try msg.appendSlice(allocator, "geode.ts.series.v1\x00");
    std.mem.writeInt(u64, &fixed, tenant.len, .little);
    try msg.appendSlice(allocator, &fixed);
    try msg.appendSlice(allocator, tenant);
    std.mem.writeInt(i64, &fixed, registered_at, .little);
    try msg.appendSlice(allocator, &fixed);
    try msg.appendSlice(allocator, &graph_uuid);
    std.mem.writeInt(i64, &fixed, device_id, .little);
    try msg.appendSlice(allocator, &fixed);
    try msg.appendSlice(allocator, metric);

    var digest: [32]u8 = undefined;
    _ = cb.Hash.digest(.sha256, msg.items, &digest) catch return error.Unsupported;
    return ts.scoped_id_tag | (std.mem.readInt(u128, digest[0..16], .little) & ~ts.scoped_id_tag_mask);
}
