// Audit 2026-12-22 GD-2: the fence between a leader's reads and its Raft log
// (src/distributed/fle_log_fence.zig) as a statement passes it: basis,
// submit, claim, coordinator, `RaftNode`. A statement that read the node
// before another session's entry added the protected label must not get its
// value into the log. It fails when any link of that way is lost, a merge
// that proposes without the claim included.
//
// The real leader of an in-process three-node cluster. No mocks.
//
// CANARY: REQ=REQ-AUDIT-GD2-FLE-LOG-FENCE; FEATURE="FieldLevelEncryption"; ASPECT=FenceNotLost; STATUS=TESTED; TEST=tests/test_audit_fle_fence.zig; OWNER=security; UPDATED=2026-12-22

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const c = @import("sonny3348_cluster_harness.zig");
const BodyFault = @import("sonny6594_body_fault.zig").BodyFault;

const fle_integration = geode.fle_integration;
const fle_catalog = fle_integration.catalog_mod;
const proposals = geode.distributed.statement_proposals;
const replication = geode.distributed.cluster_replication;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

fn configure() !void {
    _ = setenv("GEODE_MASTER_KEY", "a0d17a0d17a0d17a0d17a0d17a0d17a0d17a0d17a0d17a0d17a0d17a0d17a0d1", 1);
    fle_integration.resetGlobalKeyStateForTesting();
    fle_catalog.resetGlobalCatalog(testing.allocator);
    const catalog = try fle_catalog.globalCatalog(testing.allocator);
    var roles = [_][]const u8{"pii"};
    try catalog.configureField("PFz", .{ .field_name = "ssn", .encryption = .{ .enabled = true }, .visibility = .{ .to_roles = &roles } });
    fle_integration.setHasEncryptedFields(true);
}

fn unconfigure() void {
    fle_integration.clearCurrentThreadState();
    fle_catalog.resetGlobalCatalog(testing.allocator);
    fle_integration.setHasEncryptedFields(false);
    fle_integration.resetGlobalKeyStateForTesting();
    _ = unsetenv("GEODE_MASTER_KEY");
}

fn onlyNode(h: *c.Harness, label: []const u8) !u64 {
    const ids = h.f.st.getNodesByLabel("default", label) orelse return error.NoNode;
    try testing.expectEqual(@as(usize, 1), ids.len);
    return ids[0];
}

/// One write of `update`, as a statement of its own.
const Statement = struct {
    update: replication.NodeUpdate,
    query: []const u8,
    err: ?anyerror = null,

    fn open(self: *Statement, a: std.mem.Allocator) !void {
        proposals.begin(true);
        errdefer proposals.finishFailed(true);
        var parsed = try geode.parseGqlOptions(self.query, a, .{});
        defer parsed.deinit();
        const q = parsed.program.statements[0].Query;
        try proposals.requireFleState(q.set_clauses, q.remove_clauses);
        const data = try replication.serializeUpdate(a, "default", &.{self.update});
        defer a.free(data);
        try proposals.submit(.update, "default", data, null);
    }

    fn whole(self: *Statement) void {
        self.open(std.heap.c_allocator) catch |err| {
            self.err = err;
            return;
        };
        proposals.flush(true) catch |err| {
            self.err = err;
        };
    }
};

test "audit GD-2: a value evaluated before another session's entry added the protected label is refused, and nothing of it is in the log" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: c.Harness = .{};
    try h.init(&.{"CREATE (:Fz {k: 1})"});
    defer h.deinit();
    try configure();
    defer unconfigure();
    const id = try onlyNode(&h, "Fz");
    const a = testing.allocator;

    // Unprotected when this statement read it.
    var value: Statement = .{
        .query = "MATCH (n:Fz) SET n.ssn = 'x'",
        .update = .{ .node_id = id, .set_props = &.{.{ .key = "ssn", .value = .{ .String = "PLAIN-FENCED" } }} },
    };
    try value.open(a);
    var label: Statement = .{ .query = "MATCH (n:Fz) SET n:PFz", .update = .{ .node_id = id, .add_labels = &.{"PFz"} } };
    const t = try std.Thread.spawn(.{}, Statement.whole, .{&label});
    t.join();
    if (label.err) |err| return err;
    const before = try h.cl.settle();
    try testing.expectError(error.ClusterFleStateNotCurrent, proposals.flush(true));
    try testing.expectEqual(before, try h.cl.settle());
    try testing.expect((try h.f.st.getNodePropertyOrError(id, "ssn")) == null);

    // One that reads the present state is proposed.
    var next: Statement = .{ .query = value.query, .update = .{ .node_id = id, .set_props = &.{.{ .key = "ssn", .value = .{ .String = "sealed by each node" } }} } };
    next.whole();
    if (next.err) |err| return err;
    try testing.expect(try h.cl.settle() > before);
}

// CANARY: REQ=REQ-AUDIT-GS2-FLE-LABEL-ARRIVES; FEATURE="FieldLevelEncryption"; ASPECT=ColdNode; STATUS=TESTED; TEST=tests/test_audit_fle_fence.zig; OWNER=security; UPDATED=2026-12-22
test "audit GS-2: a node that is not in memory has its values sealed when the protected label is added to it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var h: c.Harness = .{};
    try h.init(&.{"CREATE (:Fz {k: 1, ssn: 'PLAIN-COLD'})"});
    defer h.deinit();
    try configure();
    defer unconfigure();
    const id = try onlyNode(&h, "Fz");
    // As a server does: a body that is not in memory is read from the engine.
    h.f.st.installNodeCacheHydrate();
    h.f.st.installAdjCacheHydrate();
    h.f.st.installEdgeCacheHydrate();
    var fault: BodyFault = undefined;
    fault.st = h.f.st;
    try fault.evictAll();
    try testing.expect(h.f.st.nodes.get(id) == null);
    // As a Raft apply adds it.
    try h.f.st.addNodeLabel(id, "PFz");
    const stored = (try h.f.st.getNodePropertyOrError(id, "ssn")) orelse return error.NoProperty;
    try testing.expect(stored == .String and std.mem.indexOf(u8, stored.String, "PLAIN-COLD") == null);
    try testing.expect(stored.String.len > 35);
}
