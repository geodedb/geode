// SONNY-779. Execute the parameterized batch through the gRPC handler.
// All checks use a real catalog, graph adapter and on-disk full-text engines.
const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const schema = @import("schema");
const grpc = @import("grpc_impl").impl;
const t7 = @import("sonny7103_fixture.zig");
const fx = t7.fx;

fn workspace(f: *fx.Fixture, name: []const u8, graph: []const u8) ![]const u8 {
    const s = try f.session(name);
    try t7.runs(f.ga(), s, try std.fmt.allocPrint(f.ga(), "USE GRAPH {s}", .{graph}));
    return s;
}

fn batch(ga: std.mem.Allocator, session: []const u8, text: []const u8) !void {
    var params: std.ArrayList(schema.Param) = .empty;
    try params.append(ga, .{
        .name = try ga.dupe(u8, "body"),
        .value = .{ .kind = .{ .string_val = .{ .value = try ga.dupe(u8, text), .kind = .STRING } } },
    });
    const query = "CREATE (:Doc {body: $body}), (:Doc {body: $body}), (:Doc {body: $body}), (:Doc {body: $body})";
    const request = try fx.encodeProto(ga, schema.ExecuteRequest{ .session_id = session, .query = query, .params = params });
    const before = geode.execution.batchCreateInvocations();
    const response = try fx.decodeProto(schema.ExecutionResponse, ga, try grpc.handleExecute(request, ga, null));
    switch (response.payload orelse return error.NoResponse) {
        .@"error" => |e| {
            std.debug.print("batch CREATE returned {s}\n", .{e.code});
            return error.BatchRefused;
        },
        else => {},
    }
    // Equal counts through a slower, per-row path would not prove the
    // batch-maintenance claim.
    try testing.expectEqual(before + 1, geode.execution.batchCreateInvocations());
}

fn expectRebuilt(ga: std.mem.Allocator, session: []const u8, want: i64) !void {
    const response = try fx.execute(ga, session, "CALL geode.fts.rebuild('documents')");
    switch (response.payload orelse return error.NoResponse) {
        .schema => {},
        else => return error.NoRebuildReport,
    }
    const request = try fx.encodeProto(ga, schema.PullRequest{ .session_id = session, .page_size = 16 });
    const pulled = try fx.decodeProto(schema.PullResponse, ga, try grpc.handlePull(request, ga));
    const result = pulled.response orelse return error.NoResponse;
    const page = switch (result.payload orelse return error.NoResponse) {
        .page => |p| p,
        else => return error.NoRebuildReport,
    };
    try testing.expect(page.final);
    try testing.expectEqual(@as(usize, 1), page.rows.items.len);
    const cells = page.rows.items[0].values.items;
    try testing.expectEqual(@as(usize, 2), cells.len);
    // CALL returns the index name followed by nodes_indexed.
    switch (cells[1].kind orelse return error.MissingCoverage) {
        .int_val => |v| try testing.expectEqual(want, v.value),
        else => return error.MissingCoverage,
    }
}

fn checkIndex(ga: std.mem.Allocator, a: []const u8, b: []const u8, count: usize) !void {
    try t7.expectRows(ga, a, "first graph", "CALL geode.fts.search('documents', 'orchard')", count);
    try t7.expectRows(ga, a, "first graph", "CALL geode.fts.search('documents', 'meadow')", 0);
    try t7.expectRows(ga, b, "second graph", "CALL geode.fts.search('documents', 'orchard')", 0);
    try t7.expectRows(ga, b, "second graph", "CALL geode.fts.search('documents', 'meadow')", 4);
}

// CANARY: REQ=REQ-SONNY-779-FTS-INGEST; FEATURE="FullText"; ASPECT=ParameterizedBatchCreate; STATUS=TESTED; TEST=tests/test_sonny779_fts_ingest.zig; OWNER=fts; UPDATED=2026-12-30
test "SONNY-779 parameterized batch CREATE keeps both graphs searchable across rebuild and restart" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    {
        const a = try workspace(&f, "writer-a", "g1");
        const b = try workspace(&f, "writer-b", "g2");
        const ddl = "CREATE INDEX documents FOR (n:Doc) ON (n.body) USING fulltext";
        try t7.runs(ga, a, ddl);
        try t7.runs(ga, b, ddl);
        try batch(ga, a, "orchard harvest");
        try batch(ga, b, "meadow flowers");
        try checkIndex(ga, a, b, 4);
        // Repeat the rebuild. Neither search results nor coverage may grow.
        for (0..2) |_| {
            try expectRebuilt(ga, a, 4);
            try checkIndex(ga, a, b, 4);
        }
    }

    try t7.restart(&f);
    const a = try workspace(&f, "after-a", "g1");
    const b = try workspace(&f, "after-b", "g2");
    try checkIndex(ga, a, b, 4);
    try batch(ga, a, "orchard shipment");
    try checkIndex(ga, a, b, 8);
}

// CANARY: REQ=REQ-SONNY-6500-FTS-PERSIST; FEATURE="FullText"; ASPECT=UnicodeRestart; STATUS=TESTED; TEST=tests/test_sonny779_fts_ingest.zig; OWNER=fts; UPDATED=2026-12-30
test "SONNY-6500 canonical terms survive a real batch, restart, rebuild and new writes" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    const search = "CALL geode.fts.search('documents', '\u{ac00}')";
    const decomposed = "CALL geode.fts.search('documents', '\u{1100}\u{1161}')";
    {
        const s = try workspace(&f, "before", "g1");
        try t7.runs(ga, s, "CREATE INDEX documents FOR (n:Doc) ON (n.body) USING fulltext");
        try batch(ga, s, "garden \u{1100}\u{1161}");
        try t7.expectRows(ga, s, "before restart", search, 4);
    }
    try t7.restart(&f);
    const s = try workspace(&f, "after", "g1");
    try t7.expectRows(ga, s, "after restart", search, 4);
    try expectRebuilt(ga, s, 4);
    try batch(ga, s, "garden \u{ac00}");
    try t7.expectRows(ga, s, "mixed input", search, 8);
    try t7.expectRows(ga, s, "mixed input", decomposed, 8);
}
