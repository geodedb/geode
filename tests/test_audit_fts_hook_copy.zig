// Audit MEM-ENG: the full-text hook reads a node that left the cache from a
// copy of its own.
//
// The bulk node statements run `fts_index_ops.maintainFulltextOnWrite` after
// their commit, with no graph lock. For a node the bounded cache had already
// evicted the hook took a pointer into the cache (`getNodePropertyValue`) and
// copied the text from it. Between the two, other writers could evict the
// node again and a checkpoint of the graph, which only waits for holders of
// the graph's lock, could free it: the hook indexed freed memory.
//
// The test holds the hook between reading the text and copying it, evicts the
// node by writing others, and checkpoints the graph.
//
// CANARY: REQ=REQ-MEM-ENG-FTS-HOOK-COPY; FEATURE="FullText"; ASPECT=NonResidentPrivateCopy; STATUS=TESTED; TEST=tests/test_audit_fts_hook_copy.zig; OWNER=fts; UPDATED=2026-12-24

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const h = @import("borrowed_read_harness.zig");

const execution = geode.execution;
const graph_store = geode.graph_store;

test "a checkpoint does not free the text the full-text hook is indexing" {
    const allocator = testing.allocator;
    var env = try h.Env.init(allocator);
    defer env.deinit(allocator);
    const catalog = try execution.ensureCatalogInstance(allocator);
    const graph = graph_store.DEFAULT_GRAPH_NAME;
    try execution.fts_index_ops.createFulltextIndex(allocator, graph, "borrowed_idx", "Doc", &.{"body"});

    const text = "zanzibar cinnamon harbour lighthouse";
    const id = try h.writeNode("Doc", 1, text);
    try h.evictAll();
    // The hook's fallback is what is under test: the node is not resident.
    try testing.expect(env.store.nodes.getPtrUnlocked(id) == null);

    execution.fts_index_ops.document_text_read_hook = h.Race.hook;
    defer execution.fts_index_ops.document_text_read_hook = null;
    try h.Race.arm(text, graph, 60_000);
    const indexed = execution.fts_index_ops.maintainFulltextOnWrite(allocator, graph, id, &.{"Doc"}, .create);
    const outcome = h.Race.finish();
    try indexed;

    try testing.expect(outcome.fired and !outcome.failed);
    // The checkpoint ran while the hook held the text, and left it alone.
    try testing.expect(outcome.done_in_hook);
    try testing.expect(outcome.intact);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var parsed = try geode.parseGql("CALL geode.fts.search('borrowed_idx', 'cinnamon')", aa);
    defer parsed.deinit();
    const res = try execution.executeStatementWithContext(aa, parsed.program.statements[0], .{ .catalog = catalog });
    try testing.expectEqual(@as(usize, 1), res.rows.len);
    try testing.expectEqual(@as(i64, @intCast(id)), res.rows[0][0].Int);
}
