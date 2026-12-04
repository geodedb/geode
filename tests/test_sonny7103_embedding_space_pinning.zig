// SONNY-7103 (embedding_space_pinning): a vector index's embedding dimension
// is pinned when the index is created (declared, or taken from the vectors it
// covers), or by its first vector, and recorded in the schema catalog; every
// write path refuses a vector of another dimension, before and after a
// restart, whatever the store holds.
//
// The metric was persisted (ADVANCED-INDEX-RESTART), the dimension was not:
// it was learned from the first stored vector and re-derived after a restart
// from the vectors then stored (ENG-3912(d)). An index whose vectors were all
// deleted came back from a restart with no pin, and its next write, of any
// dimension, set a new one: two embedding spaces under one index, and knn()
// answering the wrong space's neighbours with no error.
//
// The contract pinned here:
//   1. `CREATE INDEX ... USING vector WITH (dimension = N)` pins N and records
//      it; N outside 1..8192, or not an integer, is refused (22023); a
//      declared N that the vectors the index would cover do not all have is
//      refused (22000).
//   2. An index created over existing vectors records their dimension; one
//      created with none records the dimension of its first vector.
//   3. The recorded dimension survives a restart and the deletion of every
//      vector, and the executor write paths (CREATE, MERGE property map,
//      MERGE ON CREATE SET, MATCH ... SET n.p, SET n = {...}, UNWIND ...
//      CREATE, and a numeric list literal, which the index and knn() take as
//      a vector) refuse another dimension, store nothing, and accept the
//      pinned one.
//   4. The catalog file carries the dimensions (DIMENSION_TRAILER_MAGIC); a
//      file written before them loads with none, and such an index (a
//      pre-upgrade catalog) is pinned from its existing vectors on first use
//      and the pin is recorded, so a later restart with no vectors still
//      refuses another dimension.
//   5. Vectors of more than one dimension pin nothing: CREATE INDEX over
//      them is refused, and a pre-upgrade index holding them refuses every
//      vector write and knn() (22000, a message naming the way out: DROP
//      INDEX, remove the off-dimension vectors, CREATE INDEX ... WITH
//      (dimension = N)) instead of pinning whichever vector it read first.
//
// The QUIC node fast paths and the /*+BATCH*/ bulk MERGE are pinned over the
// wire by tests/test_sonny7103_embedding_pin_wire.zig.
//
// Real gRPC handlers in process, a persisted store, no mocks.
//
// CANARY: REQ=REQ-SONNY-7103-EMBEDDING-SPACE-PINNING; FEATURE="VectorIndex"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_sonny7103_embedding_space_pinning.zig; OWNER=index; UPDATED=2026-12-04

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const t7 = @import("sonny7103_fixture.zig");
const fx = t7.fx;

const graph_store = geode.graph_store;
const execution = geode.execution;
const default_graph = graph_store.DEFAULT_GRAPH_NAME;

const runs = t7.runs;
const refused = t7.refused;
const expectRows = t7.expectRows;

/// The dimension the catalog row `name` of `graph` records.
fn recordedDim(f: *fx.Fixture, graph: []const u8, name: []const u8) !u16 {
    const cat = execution.getCatalogInstanceIfPresent() orelse return error.NoCatalog;
    _ = f;
    const rows = try cat.listIndexesForGraph(testing.allocator, graph);
    defer testing.allocator.free(rows);
    for (rows) |row| if (std.mem.eql(u8, row.name, name)) return row.dimension;
    return error.IndexNotFound;
}

/// Every executor write path, with a vector of `dim_text` (a vectorf32 or a
/// list literal body), on (:PE7103).emb under key `k`. The SET paths write to
/// the existing node `k = 0`.
const WritePath = struct { name: []const u8, q: []const u8 };
const write_paths = [_]WritePath{
    .{ .name = "CREATE", .q = "CREATE (:PE7103 {k: {k}, emb: vectorf32({v})})" },
    .{ .name = "CREATE ... RETURN", .q = "CREATE (n:PE7103 {k: {k}, emb: vectorf32({v})}) RETURN n.k" },
    .{ .name = "CREATE, list literal", .q = "CREATE (:PE7103 {k: {k}, emb: {v}})" },
    .{ .name = "MERGE property map", .q = "MERGE (n:PE7103 {k: {k}, emb: vectorf32({v})})" },
    .{ .name = "MERGE ON CREATE SET", .q = "MERGE (n:PE7103 {k: {k}}) ON CREATE SET n.emb = vectorf32({v})" },
    .{ .name = "UNWIND ... CREATE", .q = "UNWIND [1, 2] AS i CREATE (:PE7103 {k: {k} + i * 1000, emb: vectorf32({v})})" },
    .{ .name = "MATCH ... SET n.p", .q = "MATCH (n:PE7103) WHERE n.k = 0 SET n.emb = vectorf32({v}), n.w = {k}" },
    .{ .name = "MATCH ... SET n = {...}", .q = "MATCH (n:PE7103) WHERE n.k = 0 SET n = {k: 0, w: {k}, emb: vectorf32({v})}" },
    .{ .name = "MATCH ... SET n.p, list", .q = "MATCH (n:PE7103) WHERE n.k = 0 SET n.emb = {v}, n.w = {k}" },
};

fn fill(buf: []u8, q: []const u8, k: i64, v: []const u8) ![]const u8 {
    var kb: [24]u8 = undefined;
    const ks = try std.fmt.bufPrint(&kb, "{d}", .{k});
    var tmp: [512]u8 = undefined;
    const n1 = std.mem.replacementSize(u8, q, "{k}", ks);
    _ = std.mem.replace(u8, q, "{k}", ks, tmp[0..n1]);
    const n2 = std.mem.replacementSize(u8, tmp[0..n1], "{v}", v);
    _ = std.mem.replace(u8, tmp[0..n1], "{v}", v, buf[0..n2]);
    return buf[0..n2];
}

/// Every path refuses a `wrong` vector and leaves nothing behind; every path
/// accepts a `right` one.
fn expectPinned(ga: std.mem.Allocator, s: []const u8, what: []const u8, wrong: []const u8, right: []const u8, key_base: i64) !void {
    var failures: usize = 0;
    // The node the SET paths write to (k = 0), with no vector.
    try runs(ga, s, "MERGE (n:PE7103 {k: 0})");
    try runs(ga, s, "MATCH (n:PE7103) WHERE n.k = 0 REMOVE n.emb");
    for (write_paths, 0..) |p, i| {
        const k = key_base + @as(i64, @intCast(i));
        var qb: [512]u8 = undefined;
        const q = try fill(&qb, p.q, k, wrong);
        const o = try t7.run(ga, s, q);
        var cb: [160]u8 = undefined;
        const stored_q = try std.fmt.bufPrint(&cb, "MATCH (n:PE7103) WHERE n.emb IS NOT NULL AND (n.k = {d} OR n.k = {d} OR n.k = {d} OR n.w = {d}) RETURN n.k", .{ k, k + 1000, k + 2000, k });
        const stored = try t7.rows(ga, s, stored_q);
        if (o.code == null or stored != 0) {
            std.debug.print("SONNY-7103 | {s} | {s:<26} | wrong dimension: {s} stored {d} | FAIL\n", .{ what, p.name, o.code orelse "accepted", stored });
            failures += 1;
        } else if (!std.mem.eql(u8, o.code.?, "22000")) {
            std.debug.print("SONNY-7103 | {s} | {s:<26} | wrong dimension refused {s} {s}; expected 22000 | FAIL\n", .{ what, p.name, o.code.?, o.message });
            failures += 1;
        }
    }
    for (write_paths, 0..) |p, i| {
        const k = key_base + 100 + @as(i64, @intCast(i));
        var qb: [512]u8 = undefined;
        const q = try fill(&qb, p.q, k, right);
        const o = try t7.run(ga, s, q);
        if (o.code) |c| {
            std.debug.print("SONNY-7103 | {s} | {s:<26} | pinned dimension refused: {s} {s} | FAIL\n", .{ what, p.name, c, o.message });
            failures += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), failures);
}

const v2 = "[1.0, 2.0]";
const v3 = "[1.0, 2.0, 3.0]";
const v4 = "[1.0, 2.0, 3.0, 4.0]";

test "SONNY-7103: a declared dimension is pinned and recorded at CREATE INDEX, and bad declarations are refused" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    const s = try f.session("pin7103d");

    try refused(ga, s, "CREATE INDEX pz ON PE7103 (emb) USING vector WITH (dimension = 0)", "22023");
    try refused(ga, s, "CREATE INDEX pz ON PE7103 (emb) USING vector WITH (dimension = 8193)", "22023");
    try refused(ga, s, "CREATE INDEX pz ON PE7103 (emb) USING vector WITH (dimension = 'three')", "22023");
    try refused(ga, s, "CREATE INDEX pz ON PE7103 (emb) USING vector WITH (dimension = -3)", "22023");

    try runs(ga, s, "CREATE INDEX pe7103 ON PE7103 (emb) USING vector WITH (metric = 'l2', dimension = 3)");
    try testing.expectEqual(@as(u16, 3), try recordedDim(&f, default_graph, "pe7103"));
    // No vector is stored: the declared dimension alone is the pin.
    try expectPinned(ga, s, "declared, no data", v2, v3, 10);

    // Vectors that disagree with a declared dimension: refused.
    try runs(ga, s, "CREATE (:QE7103 {emb: vectorf32([1.0, 2.0, 3.0, 4.0])})");
    try refused(ga, s, "CREATE INDEX qe7103 ON QE7103 (emb) USING vector WITH (dimension = 3)", "22000");
    // Created over them with no declaration: their dimension is recorded.
    try runs(ga, s, "CREATE INDEX qe7103 ON QE7103 (emb) USING vector");
    try testing.expectEqual(@as(u16, 4), try recordedDim(&f, default_graph, "qe7103"));
    try refused(ga, s, "CREATE (:QE7103 {emb: vectorf32([1.0, 2.0, 3.0])})", "22000");
}

test "SONNY-7103: the dimension survives a restart with every vector deleted, on every executor write path" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    {
        const s = try f.session("pin7103a");
        // Undeclared, over no data: pinned by the first vector, and recorded.
        try runs(ga, s, "CREATE INDEX pe7103 ON PE7103 (emb) USING vector WITH (metric = 'l2')");
        try testing.expectEqual(@as(u16, 0), try recordedDim(&f, default_graph, "pe7103"));
        try runs(ga, s, "CREATE (:PE7103 {k: -1, emb: vectorf32([1.0, 2.0, 3.0])})");
        try testing.expectEqual(@as(u16, 3), try recordedDim(&f, default_graph, "pe7103"));
        // Every vector deleted: the pin stays.
        try runs(ga, s, "MATCH (n:PE7103) DETACH DELETE n");
        try refused(ga, s, "CREATE (:PE7103 {k: -2, emb: vectorf32([1.0, 2.0])})", "22000");
    }

    try t7.restart(&f);
    {
        const s = try f.session("pin7103b");
        try testing.expectEqual(@as(u16, 3), try recordedDim(&f, default_graph, "pe7103"));
        try expectRows(ga, s, "no vectors", "MATCH (n:PE7103) WHERE n.emb IS NOT NULL RETURN n", 0);
        try expectPinned(ga, s, "restart, no vectors", v2, v3, 10);
        try expectPinned(ga, s, "restart, no vectors (wider)", v4, v3, 300);
        try runs(ga, s, "MATCH (n:PE7103) DETACH DELETE n");
    }

    try t7.restart(&f);
    {
        const s = try f.session("pin7103c");
        try expectPinned(ga, s, "second restart", v2, v3, 600);
        // DROP INDEX clears the pin with the row: a new index may take
        // another space.
        try runs(ga, s, "DROP INDEX pe7103");
        try runs(ga, s, "MATCH (n:PE7103) DETACH DELETE n");
        try runs(ga, s, "CREATE INDEX pe7103 ON PE7103 (emb) USING vector WITH (dimension = 2)");
        try testing.expectEqual(@as(u16, 2), try recordedDim(&f, default_graph, "pe7103"));
        try expectPinned(ga, s, "recreated at 2", v3, v2, 900);
    }
}

test "SONNY-7103: a pre-upgrade index (no recorded dimension) is pinned from its vectors on first use, and the pin is recorded" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    {
        const s = try f.session("pin7103u");
        try runs(ga, s, "CREATE (:PE7103 {k: -1, emb: vectorf32([1.0, 2.0, 3.0])})");
        try runs(ga, s, "CREATE INDEX pe7103 ON PE7103 (emb) USING vector WITH (metric = 'l2')");
        try testing.expectEqual(@as(u16, 3), try recordedDim(&f, default_graph, "pe7103"));
        // Make it a row a catalog written before SONNY-7103 holds: no
        // dimension (a file without the dimension trailer loads so).
        try forgetDimension(default_graph, "pe7103");
    }

    try t7.restart(&f);
    {
        try testing.expectEqual(@as(u16, 0), try recordedDim(&f, default_graph, "pe7103"));
        const s = try f.session("pin7103v");
        // First use after the upgrade: a knn() rebuilds the index and pins it
        // from the stored vectors, and the pin is recorded.
        try runs(ga, s, "RETURN knn('emb', vectorf32([1.0, 2.0, 3.0]), 1, 'l2') AS ids");
        try testing.expectEqual(@as(u16, 3), try recordedDim(&f, default_graph, "pe7103"));
        try refused(ga, s, "CREATE (:PE7103 {k: -2, emb: vectorf32([1.0, 2.0])})", "22000");
        try runs(ga, s, "MATCH (n:PE7103) DETACH DELETE n");
    }

    try t7.restart(&f);
    {
        const s = try f.session("pin7103w");
        try testing.expectEqual(@as(u16, 3), try recordedDim(&f, default_graph, "pe7103"));
        try expectPinned(ga, s, "upgraded, then no vectors", v2, v3, 10);
    }
}

test "SONNY-7103: the catalog file carries index dimensions, and one without them loads with none" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    const s = try f.session("pin7103f");
    try runs(ga, s, "CREATE INDEX pe7103 ON PE7103 (emb) USING vector WITH (dimension = 5)");
    try runs(ga, s, "CREATE INDEX pb7103 FOR (n:PE7103) ON (n.k)");
    try runs(ga, s, "USE GRAPH g1");
    try runs(ga, s, "CREATE INDEX pe7103 ON PE7103 (emb) USING vector WITH (dimension = 7)");

    // Reload from the file the catalog wrote.
    try t7.restart(&f);
    try testing.expectEqual(@as(u16, 5), try recordedDim(&f, default_graph, "pe7103"));
    try testing.expectEqual(@as(u16, 7), try recordedDim(&f, "g1", "pe7103"));
    try testing.expectEqual(@as(u16, 0), try recordedDim(&f, default_graph, "pb7103"));

    // The same file cut before the dimension trailer (the layout every
    // catalog had before SONNY-7103): it loads, every dimension 0.
    const cat = execution.getCatalogInstanceIfPresent().?;
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/geode_catalog.dat", .{cat.data_dir});
    defer testing.allocator.free(path);
    const tde = geode.tde_file_encryption;
    const data = try tde.readDecryptedFile(testing.allocator, path);
    defer testing.allocator.free(data);
    const at = std.mem.lastIndexOf(u8, data, "GSD1") orelse return error.NoDimensionTrailer;
    try tde.writeEncryptedFile(testing.allocator, path, data[0..at]);
    try t7.restart(&f);
    try testing.expectEqual(@as(u16, 0), try recordedDim(&f, default_graph, "pe7103"));
    try testing.expectEqual(@as(u16, 0), try recordedDim(&f, "g1", "pe7103"));
}

/// Set the catalog row `name` of `graph` back to no recorded dimension and
/// save, as a catalog written before SONNY-7103 holds it.
fn forgetDimension(graph: []const u8, name: []const u8) !void {
    const cat = execution.getCatalogInstanceIfPresent() orelse return error.NoCatalog;
    const io = std.Io.Threaded.global_single_threaded.io();
    cat.rwlock.lockUncancelable(io);
    defer cat.rwlock.unlock(io);
    var it = cat.indexes.valueIterator();
    while (it.next()) |row| {
        if (std.mem.eql(u8, row.graph, graph) and std.mem.eql(u8, row.name, name)) row.dimension = 0;
    }
    try cat.save();
}

/// `query` must be refused with the ambiguous-dimension message.
fn refusedAmbiguous(ga: std.mem.Allocator, s: []const u8, query: []const u8) !void {
    const o = try t7.run(ga, s, query);
    const code = o.code orelse {
        std.debug.print("{s}: ran; expected the ambiguous-dimension refusal\n", .{query});
        return error.ExpectedRefusal;
    };
    if (!std.mem.eql(u8, code, "22000") or std.mem.indexOf(u8, o.message, "more than one dimension") == null) {
        std.debug.print("{s}: refused {s} {s}; expected 22000 (more than one dimension)\n", .{ query, code, o.message });
        return error.WrongRefusal;
    }
}

test "SONNY-7103: vectors of more than one dimension pin nothing: CREATE INDEX over them and a pre-upgrade index holding them refuse, with a clear message" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    const st = graph_store.getGlobalStore(graph_store.global_allocator());
    {
        const s = try f.session("pin7103m");
        // A list literal is judged by no unindexed guard: two spaces stored.
        try runs(ga, s, "CREATE (:PM7103 {k: 1, emb: vectorf32([1.0, 2.0, 3.0])})");
        try runs(ga, s, "CREATE (:PM7103 {k: 2, emb: [1.0, 2.0]})");
        try refusedAmbiguous(ga, s, "CREATE INDEX pm7103 ON PM7103 (emb) USING vector");
        try refusedAmbiguous(ga, s, "CREATE INDEX pm7103 ON PM7103 (emb) USING vector WITH (dimension = 3)");
        try runs(ga, s, "MATCH (n:PM7103) WHERE n.k = 2 REMOVE n.emb");
        try runs(ga, s, "CREATE INDEX pm7103 ON PM7103 (emb) USING vector WITH (metric = 'l2')");
        try testing.expectEqual(@as(u16, 3), try recordedDim(&f, default_graph, "pm7103"));
        // A pre-upgrade store: a second space under the index, put there by
        // no write path that judges it, and a catalog row with no dimension.
        const ids = t7.nodesOf(default_graph, "PM7103");
        for (ids) |id| {
            const node = (try st.nodes.getOrHydratePtr(id)) orelse continue;
            const kv = node.properties.get("k") orelse continue;
            if (kv == .Int and kv.Int == 2) {
                const two = [_]f32{ 0.5, 0.5 };
                try st.setNodeProperty(id, "emb", .{ .ExtValue = .{ .VectorF32 = .{ .dim = 2, .data = &two } } });
            }
        }
        try forgetDimension(default_graph, "pm7103");
    }

    try t7.restart(&f);
    {
        const s = try f.session("pin7103n");
        try testing.expectEqual(@as(u16, 0), try recordedDim(&f, default_graph, "pm7103"));
        // No dimension is chosen from the disagreeing vectors: writes of
        // either and knn() are refused, and nothing is recorded.
        try refusedAmbiguous(ga, s, "CREATE (:PM7103 {k: 3, emb: vectorf32([1.0, 2.0, 3.0])})");
        try refusedAmbiguous(ga, s, "CREATE (:PM7103 {k: 4, emb: vectorf32([1.0, 2.0])})");
        try refusedAmbiguous(ga, s, "RETURN knn('emb', vectorf32([1.0, 2.0, 3.0]), 1, 'l2') AS ids");
        try testing.expectEqual(@as(u16, 0), try recordedDim(&f, default_graph, "pm7103"));
        try expectRows(ga, s, "ambiguous: nothing stored", "MATCH (n:PM7103) WHERE n.k >= 3 RETURN n.k", 0);
        // The way out the message names.
        try runs(ga, s, "DROP INDEX pm7103");
        try runs(ga, s, "MATCH (n:PM7103) WHERE n.k = 2 REMOVE n.emb");
        try runs(ga, s, "CREATE INDEX pm7103 ON PM7103 (emb) USING vector WITH (dimension = 3)");
        try testing.expectEqual(@as(u16, 3), try recordedDim(&f, default_graph, "pm7103"));
        try runs(ga, s, "CREATE (:PM7103 {k: 3, emb: vectorf32([1.0, 2.0, 3.0])})");
        try refused(ga, s, "CREATE (:PM7103 {k: 4, emb: vectorf32([1.0, 2.0])})", "22000");
    }
}
