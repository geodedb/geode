// A fulltext index name is a name, never a path.
//
// `CALL geode.fts.search('<name>', ...)` is open to a read-only user, and the
// name reached the file system as `{graph}/fts/<name>`: `../..` or an absolute
// path opened an engine in any directory the server could write, and created
// its WAL there. `./docs` opened a second engine over the index `docs`, whose
// flush reset the WAL under the first: writes acknowledged after it were gone
// from the index after a crash.
//
// Real gRPC handlers in process, a persisted store.
//
// CANARY: REQ=REQ-APPSEC-FTS-INDEX-PATH; FEATURE="AppSecFuzz"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_appsec_fts_index_name.zig; OWNER=security; UPDATED=2026-12-22

const std = @import("std");
const testing = std.testing;
const t7 = @import("sonny7103_fixture.zig");
const fx = t7.fx;

fn expectEmpty(dir: std.Io.Dir) !void {
    var it = dir.iterate();
    while (try it.next(testing.io)) |entry| {
        std.debug.print("made outside the graph's directory: {s}\n", .{entry.name});
        return error.WroteOutsideDataDir;
    }
}

test "appsec: a fulltext procedure opens no directory but its own graph's index" {
    var f: fx.Fixture = undefined;
    try f.init();
    defer f.deinit();
    const ga = f.ga();
    const s = try f.session("path");
    try t7.runs(ga, s, "CREATE INDEX docs FOR (n:Doc) ON (n.body) USING fulltext");
    try t7.runs(ga, s, "CREATE (:Doc {body: 'alpha'})");

    var victim = testing.tmpDir(.{ .iterate = true });
    defer victim.cleanup();
    const outside = try victim.dir.realPathFileAlloc(testing.io, ".", ga);

    const names = [_][]const u8{ outside, "../../../../..", "..", ".", "./docs", "docs/", "docs/.", "docs/../docs", "docs/wal", "/", "DOCS", "" };
    for (names) |name| {
        for ([_][]const u8{ "search('{s}', 'alpha')", "phrase('{s}', 'alpha beta')", "proximity('{s}', 'alpha beta', 3)", "rebuild('{s}')" }) |call| {
            const at = std.mem.indexOf(u8, call, "{s}").?;
            const q = try std.mem.concat(ga, u8, &.{ "CALL geode.fts.", call[0..at], name, call[at + 3 ..] });
            try t7.refused(ga, s, q, null);
        }
    }
    try expectEmpty(victim.dir);

    // The index is untouched, and a name is not limited to ASCII.
    try t7.expectRows(ga, s, "after", "CALL geode.fts.search('docs', 'alpha')", 1);
    try t7.runs(ga, s, "CREATE INDEX Straße_日本 FOR (n:Doc) ON (n.body) USING fulltext");
    try t7.expectRows(ga, s, "unicode", "CALL geode.fts.search('Straße_日本', 'alpha')", 1);
}
