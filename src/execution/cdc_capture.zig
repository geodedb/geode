// CANARY: REQ=REQ-SONNY-7111-CDC-TENANT-BOUND; FEATURE="CDC Engine"; ASPECT=TenantCapture; STATUS=TESTED; TEST=tests/test_sonny7111_cdc_tenant_binding.zig; OWNER=streaming; UPDATED=2026-12-04
//! SONNY-7111: change capture, with each change attributed to its tenant.
//!
//! A statement's committed changes are its undo record (`statement_undo`):
//! every graph-store write records what it changes there, on every executor.
//! When a statement succeeds outside a transaction its record is turned into
//! change events and published to the tenant-bound stream
//! (`streaming/cdc_tenant_stream.zig`); inside an explicit transaction the
//! events are staged until COMMIT, and a ROLLBACK (TO SAVEPOINT) drops the
//! ones it undid. The hooks are `txn_undo_log.CdcHooks`, installed once the
//! CDC engine is enabled; capture runs only while the engine runs.
//!
//! An event's tenant is the tenant tag of the node or edge it changed (the
//! store's copy, read at the end of the statement under the statement's
//! graph lock, or the tag a delete recorded). Never the session's claim: a
//! change is delivered to the tenant that owns the data. An event whose
//! entity cannot be found is attributed to no tenant ("") and is read by no
//! tenant-bound consumer (fail closed).

const std = @import("std");
const builtin = @import("builtin");
const graph_store = @import("../graph_store.zig");
const txn_undo_log = @import("../txn_undo_log.zig");
const tenant_stream = @import("../streaming/cdc_tenant_stream.zig");

const logging = @import("logging");
const log = logging.scoped("cdc_capture");
const Attr = logging.Attr;

pub const Event = tenant_stream.Event;
pub const Stream = tenant_stream.Stream;
pub const freeEvents = tenant_stream.freeEvents;
const UndoEntry = txn_undo_log.UndoEntry;

fn nowUs() i64 {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    if (comptime builtin.os.tag == .linux) {
        if (std.os.linux.clock_gettime(.REALTIME, &ts) != 0) return 0;
    } else {
        if (std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts) != 0) return 0;
    }
    return @as(i64, ts.sec) * 1_000_000 + @divTrunc(@as(i64, ts.nsec), 1000);
}

fn nowMs() i64 {
    return @divTrunc(nowUs(), 1000);
}

fn allocator() std.mem.Allocator {
    return std.heap.smp_allocator;
}

var g_capturing: std.atomic.Value(bool) = .init(false);
var g_stream_mutex: std.Io.Mutex = std.Io.Mutex.init;
var g_stream: ?*Stream = null;

/// Capture on or off (the CDC engine started or stopped). Turning it on
/// marks a gap: what was committed while it was off is not in the stream.
pub fn setCapturing(on: bool) void {
    if (on) installHooks();
    const was_on = g_capturing.swap(on, .acq_rel);
    if (on and !was_on) if (streamIfPresent()) |s| s.markGap();
}

pub fn isCapturing() bool {
    return g_capturing.load(.acquire);
}

fn retainCapacity() usize {
    const raw = std.c.getenv("GEODE_CDC_STREAM_RETAIN") orelse return tenant_stream.default_capacity;
    const n = std.fmt.parseInt(usize, std.mem.span(raw), 10) catch return tenant_stream.default_capacity;
    return if (n == 0) tenant_stream.default_capacity else n;
}

/// The process's tenant-bound stream (made on first use; it lives as long
/// as the process).
pub fn stream() !*Stream {
    const io = std.Io.Threaded.global_single_threaded.io();
    g_stream_mutex.lockUncancelable(io);
    defer g_stream_mutex.unlock(io);
    if (g_stream) |s| return s;
    const s = try allocator().create(Stream);
    errdefer allocator().destroy(s);
    s.* = try Stream.init(allocator(), retainCapacity());
    // GS-4: numbered from the wall clock in microseconds (below 2^53, so a
    // client's double holds it), above anything an earlier run gave out.
    s.startAt(@max(1, @as(u64, @intCast(@max(0, nowUs())))));
    g_stream = s;
    return s;
}

/// The stream if it was ever made.
pub fn streamIfPresent() ?*Stream {
    const io = std.Io.Threaded.global_single_threaded.io();
    g_stream_mutex.lockUncancelable(io);
    defer g_stream_mutex.unlock(io);
    return g_stream;
}

const hooks: txn_undo_log.CdcHooks = .{
    .statement_committed = onStatementCommitted,
    .txn_committed = onTxnCommitted,
    .txn_truncated = onTxnTruncated,
};

fn installHooks() void {
    txn_undo_log.setCdcHooks(&hooks);
}

const EntityRef = struct { tenant: []const u8, graph: []const u8 };

fn nodeRef(store: ?*graph_store.GraphStore, entries: []const UndoEntry, id: u64) EntityRef {
    if (store) |s| {
        if (s.getNodePtrHydratedChecked(id) catch null) |n| return .{ .tenant = n.tenant_id, .graph = n.graph_name };
    }
    // Deleted later in the same batch: the delete recorded its tenant.
    for (entries) |e| switch (e) {
        .DeleteNode => |d| if (d.node_id == id) return .{ .tenant = tagOrDefault(d.tenant_id), .graph = d.graph_name },
        else => {},
    };
    return .{ .tenant = "", .graph = "" };
}

fn edgeRef(store: ?*graph_store.GraphStore, entries: []const UndoEntry, id: u64) EntityRef {
    if (store) |s| {
        if (s.getEdgePtrHydratedChecked(id) catch null) |e| return .{ .tenant = e.tenant_id, .graph = e.graph_name };
    }
    for (entries) |e| switch (e) {
        .DeleteEdge => |d| if (d.edge_id == id) return .{ .tenant = tagOrDefault(d.tenant_id), .graph = d.graph_name },
        else => {},
    };
    return .{ .tenant = "", .graph = "" };
}

/// A delete's recorded tenant: empty is the default tenant.
fn tagOrDefault(t: []const u8) []const u8 {
    return if (t.len == 0) graph_store.DEFAULT_TENANT_ID else t;
}

/// The change events of `entries` (one statement's committed record, oldest
/// first). The events borrow the store's and the entries' strings: copy
/// them (publish / stage) before the statement's lock is released. A node or
/// edge the batch created gets one insert event (no update events for the
/// properties and labels set on it then); any other node or edge changed gets
/// one update event; a delete gets a delete event.
pub fn eventsOf(a: std.mem.Allocator, store: ?*graph_store.GraphStore, entries: []const UndoEntry) ![]Event {
    var out: std.ArrayListUnmanaged(Event) = .empty;
    errdefer out.deinit(a);
    var created_nodes: std.AutoHashMapUnmanaged(u64, void) = .{};
    defer created_nodes.deinit(a);
    var created_edges: std.AutoHashMapUnmanaged(u64, void) = .{};
    defer created_edges.deinit(a);
    var updated_nodes: std.AutoHashMapUnmanaged(u64, void) = .{};
    defer updated_nodes.deinit(a);
    var updated_edges: std.AutoHashMapUnmanaged(u64, void) = .{};
    defer updated_edges.deinit(a);

    for (entries) |e| switch (e) {
        .CreateNode => |c| try created_nodes.put(a, c.node_id, {}),
        .CreateEdge => |c| try created_edges.put(a, c.edge_id, {}),
        else => {},
    };

    for (entries) |e| {
        switch (e) {
            .CreateNode => |c| {
                const r = nodeRef(store, entries, c.node_id);
                try out.append(a, .{ .tenant = r.tenant, .graph = r.graph, .change_type = .insert, .entity_type = .node, .entity_id = c.node_id });
            },
            .CreateEdge => |c| {
                const r = edgeRef(store, entries, c.edge_id);
                try out.append(a, .{ .tenant = r.tenant, .graph = r.graph, .change_type = .insert, .entity_type = .edge, .entity_id = c.edge_id });
            },
            .SetNodeProperty, .RemoveNodeProperty, .AddNodeLabel, .RemoveNodeLabel => {
                const id = switch (e) {
                    .SetNodeProperty => |x| x.node_id,
                    .RemoveNodeProperty => |x| x.node_id,
                    .AddNodeLabel => |x| x.node_id,
                    .RemoveNodeLabel => |x| x.node_id,
                    else => unreachable,
                };
                if (created_nodes.contains(id)) continue;
                const gop = try updated_nodes.getOrPut(a, id);
                if (gop.found_existing) continue;
                const r = nodeRef(store, entries, id);
                try out.append(a, .{ .tenant = r.tenant, .graph = r.graph, .change_type = .update, .entity_type = .node, .entity_id = id });
            },
            .SetEdgeProperty, .RemoveEdgeProperty => {
                const id = switch (e) {
                    .SetEdgeProperty => |x| x.edge_id,
                    .RemoveEdgeProperty => |x| x.edge_id,
                    else => unreachable,
                };
                if (created_edges.contains(id)) continue;
                const gop = try updated_edges.getOrPut(a, id);
                if (gop.found_existing) continue;
                const r = edgeRef(store, entries, id);
                try out.append(a, .{ .tenant = r.tenant, .graph = r.graph, .change_type = .update, .entity_type = .edge, .entity_id = id });
            },
            .DeleteNode => |d| try out.append(a, .{ .tenant = tagOrDefault(d.tenant_id), .graph = d.graph_name, .change_type = .delete, .entity_type = .node, .entity_id = d.node_id }),
            .DeleteEdge => |d| try out.append(a, .{ .tenant = tagOrDefault(d.tenant_id), .graph = d.graph_name, .change_type = .delete, .entity_type = .edge, .entity_id = d.edge_id }),
        }
    }
    return out.toOwnedSlice(a);
}

/// A statement committed (`txn_id` 0) or succeeded inside transaction
/// `txn_id` (its events wait for the COMMIT). Never fails the statement: a
/// capture that cannot be made is logged and counted.
fn onStatementCommitted(store: ?*graph_store.GraphStore, entries: []const UndoEntry, txn_id: u64, txn_pos: usize) void {
    if (!isCapturing() or entries.len == 0) return;
    const a = allocator();
    const events = eventsOf(a, store, entries) catch |err| return captureFailed(err);
    defer a.free(events);
    const s = stream() catch |err| return captureFailed(err);
    if (txn_id == 0) {
        _ = s.publish(events, nowMs()) catch |err| return captureFailed(err);
    } else {
        s.stage(txn_id, txn_pos, events) catch |err| return captureFailed(err);
    }
}

fn onTxnCommitted(txn_id: u64) void {
    const s = streamIfPresent() orelse return;
    s.commitStaged(txn_id, nowMs());
}

fn onTxnTruncated(txn_id: u64, keep_pos: usize) void {
    const s = streamIfPresent() orelse return;
    s.truncateStaged(txn_id, keep_pos);
}

// CANARY: REQ=REQ-AUDIT-GS5-CDC-DROP-GRAPH; FEATURE="CDC Engine"; ASPECT=DropGraphEvent; STATUS=TESTED; TEST=tests/test_audit_cdc.zig; OWNER=streaming; UPDATED=2026-12-22
/// GS-5: the change events of a graph drop: one `delete` of the `graph` per
/// tenant with data in it, not one per node and edge. Made before the drop
/// (`init`), while the data can still be attributed; published once it
/// succeeded. A graph with no data gets one event of no tenant, which only an
/// unscoped reader sees. Never fails the statement (`captureFailed`).
pub const GraphDrop = struct {
    tenants: ?[][]u8 = null,

    pub fn init(store: *graph_store.GraphStore, graph_name: []const u8) GraphDrop {
        if (!isCapturing() or !store.graphExists(graph_name)) return .{};
        return .{ .tenants = store.tenantsOfGraph(allocator(), graph_name) catch |err| {
            captureFailed(err);
            return .{};
        } };
    }

    pub fn deinit(self: GraphDrop) void {
        const tenants = self.tenants orelse return;
        graph_store.GraphStore.freeTenants(allocator(), tenants);
    }

    pub fn publish(self: GraphDrop, graph_name: []const u8) void {
        const tenants = self.tenants orelse return;
        const s = stream() catch |err| return captureFailed(err);
        if (tenants.len == 0) {
            _ = s.publish(&.{graphDeleted("", graph_name)}, nowMs()) catch |err| return captureFailed(err);
            return;
        }
        const events = allocator().alloc(Event, tenants.len) catch |err| return captureFailed(err);
        defer allocator().free(events);
        for (tenants, events) |t, *e| e.* = graphDeleted(t, graph_name);
        _ = s.publish(events, nowMs()) catch |err| return captureFailed(err);
    }

    fn graphDeleted(tenant: []const u8, graph_name: []const u8) Event {
        return .{ .tenant = tenant, .graph = graph_name, .change_type = .delete, .entity_type = .graph, .entity_id = 0 };
    }
};

/// SR-3: `tenant` is dropped with its data (`Stream.retireTenant`), the
/// tenant's counterpart of `GraphDrop`. Once its registry record is gone, and
/// before it can be created again (`TenantRegistry.dropThen`): a drop that
/// failed leaves its events. The events retained from before capture stopped
/// are retired too.
pub fn tenantDropped(tenant: []const u8) void {
    const s = streamIfPresent() orelse return;
    s.retireTenant(tenant, nowMs()) catch |err| {
        // Its events must not stay readable under the name.
        s.clear();
        captureFailed(err);
    };
}

/// Changes committed whose events could not be captured (out of memory).
pub var capture_failures_total: std.atomic.Value(u64) = .init(0);

fn captureFailed(err: anyerror) void {
    _ = capture_failures_total.fetchAdd(1, .monotonic);
    if (streamIfPresent()) |s| s.markGap();
    log.err("CDC: a committed change could not be captured; its change events are missing from the stream", &.{Attr.string("error", @errorName(err))});
}
