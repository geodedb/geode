// SONNY-7103 (knn_delete_liveness): knn() never answers a node that is no
// longer a row of the vector index that answered it.
//
// knn() answers from an HNSW index when the index is authoritative for the
// property (its label is the property's sole carrier in the session's graph
// and tenant). Every executor and fast-path write keeps the index current,
// but a label or property can go by a path that does no index maintenance
// (a replicated apply, an undo). The index path checked only that a hit's
// node still existed and was visible, so a node whose index label was
// removed, or whose vector was removed or replaced by a non-vector, kept its
// slot and its id in knn()'s answer.
//
// The contract pinned here, on the HNSW path (asserted: the brute-force scan
// never runs):
//   1. DELETE and DETACH DELETE take the node out of knn()'s answer.
//   2. REMOVE n:L and REMOVE n.p by GQL take it out.
//   3. The same changes made by the store with no index maintenance (as a
//      replicated apply or an undo makes them) take it out: label removed,
//      vector removed, vector replaced by a string, vector replaced by one of
//      another dimension.
//   4. A vector replaced with no index maintenance ranks by its live value.
//   5. All of it holds after a restart (the index is rebuilt from the store)
//      and for deletes made after the restart.
//
// Real gRPC handlers in process, a persisted store, no mocks.
//
// CANARY: REQ=REQ-SONNY-7103-KNN-DELETE-LIVENESS; FEATURE="VectorKnn"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_sonny7103_knn_delete_liveness.zig; OWNER=eval; UPDATED=2026-12-04

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const t7 = @import("sonny7103_fixture.zig");
const fx = t7.fx;

const graph_store = geode.graph_store;
const eval = geode.eval;
const default_graph = graph_store.DEFAULT_GRAPH_NAME;

const runs = t7.runs;

const knn_all = "UNWIND knn('emb7103', vectorf32([0.0, 0.0, 0.0]), 50, 'l2') AS id RETURN id";

/// The node of (:KV7103 {k: k}), or of any label once it lost KV7103.
fn idOf(k: i64) !u64 {
    const st = graph_store.getGlobalStore(graph_store.global_allocator());
    const ids = try st.getAllNodes(testing.allocator);
    defer testing.allocator.free(ids);
    for (ids) |id| {
        const node = (try st.nodes.getOrHydratePtr(id)) orelse continue;
        if (!std.mem.eql(u8, node.graph_name, default_graph)) continue;
        const v = node.properties.get("k") orelse continue;
        if (v == .Int and v.Int == k) return id;
    }
    return error.NodeNotFound;
}

/// knn()'s answer, which must come from the index (no scan ran).
fn knnFromIndex(ga: std.mem.Allocator, s: []const u8, what: []const u8) ![]?i64 {
    eval.resetKnnScanInvocations();
    const got = try t7.ints(ga, s, knn_all);
    const scans = eval.knnScanInvocationCount();
    if (scans != 0) std.debug.print("{s}: knn() scanned ({d}); the index path was not taken\n", .{ what, scans });
    try testing.expectEqual(@as(u64, 0), scans);
    return got;
}

fn expectAbsent(got: []const ?i64, id: u64, what: []const u8) !void {
    if (t7.holds(got, id)) {
        std.debug.print("{s}: knn() answered node {d}, which is no longer a row of the index\n", .{ what, id });
        return error.StaleKnnHit;
    }
}

fn expectPresent(got: []const ?i64, id: u64, what: []const u8) !void {
    if (!t7.holds(got, id)) {
        std.debug.print("{s}: knn() did not answer node {d}\n", .{ what, id });
        return error.MissingKnnHit;
    }
}

/// k = 1..10 at (k, 0, 0); k = 9 has an edge, k = 10's (:KV7103) is reached
/// by DETACH DELETE.
fn seed(ga: std.mem.Allocator, s: []const u8) !void {
    try runs(ga, s, "CREATE INDEX kv7103 ON KV7103 (emb7103) USING vector WITH (metric = 'l2')");
    var k: i64 = 1;
    while (k <= 10) : (k += 1) {
        var qb: [160]u8 = undefined;
        try runs(ga, s, try std.fmt.bufPrint(&qb, "CREATE (:KV7103 {{k: {d}, emb7103: vectorf32([{d}.0, 0.0, 0.0])}})", .{ k, k }));
    }
    try runs(ga, s, "MATCH (n:KV7103) WHERE n.k = 9 CREATE (n)-[:R7103]->(:Other7103 {o: 1})");
}

test "SONNY-7103: knn() on the HNSW path never answers a deleted, unlabelled or devectored node" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    const s = try f.session("knn7103");
    try seed(ga, s);
    const st = graph_store.getGlobalStore(graph_store.global_allocator());

    const base = try knnFromIndex(ga, s, "seeded");
    try testing.expectEqual(@as(usize, 10), base.len);

    // 1. DELETE and DETACH DELETE.
    const id1 = try idOf(1);
    try runs(ga, s, "MATCH (n:KV7103) WHERE n.k = 1 DELETE n");
    try expectAbsent(try knnFromIndex(ga, s, "DELETE"), id1, "DELETE");
    const id9 = try idOf(9);
    try runs(ga, s, "MATCH (n:KV7103) WHERE n.k = 9 DETACH DELETE n");
    try expectAbsent(try knnFromIndex(ga, s, "DETACH DELETE"), id9, "DETACH DELETE");

    // 2. REMOVE by GQL.
    const id7 = try idOf(7);
    try runs(ga, s, "MATCH (n:KV7103) WHERE n.k = 7 REMOVE n.emb7103");
    try expectAbsent(try knnFromIndex(ga, s, "REMOVE n.p"), id7, "REMOVE n.p");
    const id8 = try idOf(8);
    try runs(ga, s, "MATCH (n:KV7103) WHERE n.k = 8 REMOVE n:KV7103");
    // k = 8 still carries emb7103 with no label, so the index may no longer
    // be the property's sole carrier; take the vector away too, as a full
    // un-indexing would, so the index path stays the one under test.
    st.removeNodeProperty(id8, "emb7103");
    try expectAbsent(try knnFromIndex(ga, s, "REMOVE n:L"), id8, "REMOVE n:L");

    // 3. The store's own changes: no index maintenance runs (as for a
    //    replicated apply or an undo). The index still holds every one.
    const id2 = try idOf(2);
    try st.removeNodeLabel(id2, "KV7103");
    const id3 = try idOf(3);
    st.removeNodeProperty(id3, "emb7103");
    const id4 = try idOf(4);
    try st.setNodeProperty(id4, "emb7103", .{ .String = "not a vector" });
    const id5 = try idOf(5);
    const two = [_]f32{ 0.5, 0.5 };
    try st.setNodeProperty(id5, "emb7103", .{ .ExtValue = .{ .VectorF32 = .{ .dim = 2, .data = &two } } });
    // 4. A vector replaced with no maintenance: ranked by what it holds.
    const id6 = try idOf(6);
    const far = [_]f32{ 1000.0, 0.0, 0.0 };
    try st.setNodeProperty(id6, "emb7103", .{ .ExtValue = .{ .VectorF32 = .{ .dim = 3, .data = &far } } });

    const got = try knnFromIndex(ga, s, "store-level changes");
    try expectAbsent(got, id2, "label removed without maintenance");
    try expectAbsent(got, id3, "vector removed without maintenance");
    try expectAbsent(got, id4, "vector replaced by a string without maintenance");
    try expectAbsent(got, id5, "vector of another dimension without maintenance");
    try expectPresent(got, id6, "vector replaced without maintenance");
    try expectPresent(got, try idOf(10), "untouched");
    // Survivors: k = 6 and 10. k = 6 now lies at 1000: it ranks last.
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqual(@as(?i64, @intCast(id6)), got[got.len - 1]);

    // k = 1 for the nearest: never a removed row, whatever the index ranks.
    eval.resetKnnScanInvocations();
    const nearest = try t7.ints(ga, s, "UNWIND knn('emb7103', vectorf32([2.0, 0.0, 0.0]), 1, 'l2') AS id RETURN id");
    try testing.expectEqual(@as(usize, 1), nearest.len);
    try testing.expectEqual(@as(?i64, @intCast(try idOf(10))), nearest[0]);
}

test "SONNY-7103: knn() liveness holds after a restart, for deletes before and after it" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    var id1: u64 = 0;
    var id2: u64 = 0;
    var id3: u64 = 0;
    {
        const s = try f.session("knn7103r");
        try seed(ga, s);
        _ = try knnFromIndex(ga, s, "seeded");
        id1 = try idOf(1);
        try runs(ga, s, "MATCH (n:KV7103) WHERE n.k = 1 DELETE n");
        id2 = try idOf(2);
        try runs(ga, s, "MATCH (n:KV7103) WHERE n.k = 2 DETACH DELETE n");
        id3 = try idOf(3);
        try runs(ga, s, "MATCH (n:KV7103) WHERE n.k = 3 REMOVE n.emb7103");
    }

    try t7.restart(&f);
    const s = try f.session("knn7103q");
    const got = try knnFromIndex(ga, s, "after the restart");
    try expectAbsent(got, id1, "DELETE before the restart");
    try expectAbsent(got, id2, "DETACH DELETE before the restart");
    try expectAbsent(got, id3, "REMOVE n.p before the restart");
    try testing.expectEqual(@as(usize, 7), got.len);

    // Deletes and store-level changes after the restart, on the rebuilt index.
    const id4 = try idOf(4);
    try runs(ga, s, "MATCH (n:KV7103) WHERE n.k = 4 DELETE n");
    const id9 = try idOf(9);
    try runs(ga, s, "MATCH (n:KV7103) WHERE n.k = 9 DETACH DELETE n");
    const st = graph_store.getGlobalStore(graph_store.global_allocator());
    const id5 = try idOf(5);
    try st.removeNodeLabel(id5, "KV7103");
    const id6 = try idOf(6);
    st.removeNodeProperty(id6, "emb7103");
    const after = try knnFromIndex(ga, s, "changes after the restart");
    try expectAbsent(after, id4, "DELETE after the restart");
    try expectAbsent(after, id9, "DETACH DELETE after the restart");
    try expectAbsent(after, id5, "label removed without maintenance after the restart");
    try expectAbsent(after, id6, "vector removed without maintenance after the restart");
    try testing.expectEqual(@as(usize, 3), after.len);
}

/// knn()'s answer, which must come from the brute-force scan.
fn knnFromScan(ga: std.mem.Allocator, s: []const u8, q: []const u8, what: []const u8) ![]?i64 {
    eval.resetKnnScanInvocations();
    const got = try t7.ints(ga, s, q);
    const scans = eval.knnScanInvocationCount();
    if (scans == 0) std.debug.print("{s}: knn() did not scan; the scan path was not taken\n", .{what});
    try testing.expect(scans > 0);
    return got;
}

test "SONNY-7103: knn() on the scan path never answers a deleted or devectored node, and a label-scoped knn() never one that lost its label" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    const s = try f.session("knn7103s");
    try seed(ga, s);
    // A second label carries the property: the index is no longer the
    // property's sole carrier, so knn() answers by a scan.
    try runs(ga, s, "CREATE (:Other7103 {k: 100, emb7103: vectorf32([100.0, 0.0, 0.0])})");
    const st = graph_store.getGlobalStore(graph_store.global_allocator());
    const scoped = "MATCH (n:KV7103) WHERE id(n) IN knn('emb7103', vectorf32([0.0, 0.0, 0.0]), 50, 'l2') RETURN id(n)";

    const base = try knnFromScan(ga, s, knn_all, "seeded");
    try testing.expectEqual(@as(usize, 11), base.len);

    const id1 = try idOf(1);
    try runs(ga, s, "MATCH (n:KV7103) WHERE n.k = 1 DELETE n");
    const id9 = try idOf(9);
    try runs(ga, s, "MATCH (n:KV7103) WHERE n.k = 9 DETACH DELETE n");
    const id7 = try idOf(7);
    try runs(ga, s, "MATCH (n:KV7103) WHERE n.k = 7 REMOVE n.emb7103");
    const id8 = try idOf(8);
    try runs(ga, s, "MATCH (n:KV7103) WHERE n.k = 8 REMOVE n:KV7103");
    // The store's own changes (no index maintenance).
    const id2 = try idOf(2);
    try st.removeNodeLabel(id2, "KV7103");
    const id3 = try idOf(3);
    st.removeNodeProperty(id3, "emb7103");
    const id4 = try idOf(4);
    try st.setNodeProperty(id4, "emb7103", .{ .String = "not a vector" });
    const id6 = try idOf(6);
    const far = [_]f32{ 1000.0, 0.0, 0.0 };
    try st.setNodeProperty(id6, "emb7103", .{ .ExtValue = .{ .VectorF32 = .{ .dim = 3, .data = &far } } });

    const got = try knnFromScan(ga, s, knn_all, "after the changes");
    try expectAbsent(got, id1, "DELETE (scan)");
    try expectAbsent(got, id9, "DETACH DELETE (scan)");
    try expectAbsent(got, id7, "REMOVE n.p (scan)");
    try expectAbsent(got, id3, "vector removed without maintenance (scan)");
    try expectAbsent(got, id4, "vector replaced by a string without maintenance (scan)");
    // k = 6 now lies at 1000: it ranks last.
    try testing.expectEqual(@as(?i64, @intCast(id6)), got[got.len - 1]);

    // Label-scoped: a node that lost the index's label is not answered.
    const scoped_got = try knnFromScan(ga, s, scoped, "label-scoped");
    try expectAbsent(scoped_got, id8, "REMOVE n:L (label-scoped scan)");
    try expectAbsent(scoped_got, id2, "label removed without maintenance (label-scoped scan)");
    try expectAbsent(scoped_got, id1, "DELETE (label-scoped scan)");
    try expectPresent(scoped_got, try idOf(10), "untouched (label-scoped scan)");
    // k = 5, 6, 10 keep the label and a vector.
    try testing.expectEqual(@as(usize, 3), scoped_got.len);
}
