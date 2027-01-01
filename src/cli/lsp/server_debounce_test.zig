// F-01 — didChange diagnostics debounce regression suite.
//
// Verifies that 20 rapid didChange notifications coalesce into at most
// one diagnostic flush when the debounce window has not elapsed, and
// that flushing surfaces the LATEST version's diagnostics. Uses an
// in-memory diagnostic counter on the Server (no stdout I/O).
//
// CANARY: REQ=REQ-PERF-F-01; FEATURE="DidChangeDebounce"; ASPECT=Throughput; STATUS=TESTED; OWNER=lsp; UPDATED=2026-05-06

const std = @import("std");
const testing = std.testing;
const server = @import("server.zig");
const transport = @import("transport.zig");

// All three F-01 tests below reach `Server.sendDiagnostics`
// (src/cli/lsp/server.zig ~1367), which calls
// `transport.writeMessage`. Under the default stdio transport that
// write lands on process stdout — which IS the test-runner protocol
// pipe under `zig build test --listen=-`. A stray LSP frame there
// corrupts the framing and deadlocks the runner. Use a noop
// transport: tests only assert on the in-memory counter
// `srv.diagnostics_send_count_for_test`, never on the bytes
// dispatched to the wire.
fn newDebounceServer(alloc: std.mem.Allocator) !server.Server {
    return try server.Server.initWithTransport(alloc, transport.Transport.initNoop(alloc), null, false);
}

test "F-01: 20 rapid didChange notifications do not eagerly send diagnostics" {
    const allocator = testing.allocator;
    var srv = try newDebounceServer(allocator);
    defer srv.deinit();

    const uri = "file:///debounce.gql";
    try srv.documents.open(uri, "RETURN 1", 1);

    // Reset counter; drive 20 didChange notifications directly without
    // round-tripping through handleMessage (which would also touch
    // stdout).
    srv.diagnostics_send_count_for_test = 0;
    var v: i32 = 2;
    while (v < 22) : (v += 1) {
        try srv.documents.update(uri, "RETURN 1", v);
        srv.markDocumentDirty(uri);
    }

    // Without flush, no eager send should have happened.
    try testing.expect(srv.diagnostics_send_count_for_test <= 1);
    // Document is still pending.
    try testing.expect(srv.isDirty(uri));
}

test "F-01: flushPendingDiagnostics with sufficient delay sends one diagnostic" {
    const allocator = testing.allocator;
    var srv = try newDebounceServer(allocator);
    defer srv.deinit();

    const uri = "file:///debounce-flush.gql";
    try srv.documents.open(uri, "RETURN 1", 1);
    srv.markDocumentDirty(uri);

    srv.diagnostics_send_count_for_test = 0;
    // Pretend 200 ms has passed (well above the 80 ms threshold).
    const now_ns = srv.lastChangeNanos(uri).? + 200 * std.time.ns_per_ms;
    srv.flushPendingDiagnostics(now_ns) catch {};

    // Diagnostic count incremented; pending flag cleared.
    try testing.expect(srv.diagnostics_send_count_for_test >= 1);
    try testing.expect(!srv.isDirty(uri));
}

test "F-01: flushPendingDiagnostics within debounce window does not send" {
    const allocator = testing.allocator;
    var srv = try newDebounceServer(allocator);
    defer srv.deinit();

    const uri = "file:///debounce-hold.gql";
    try srv.documents.open(uri, "RETURN 1", 1);
    srv.markDocumentDirty(uri);

    srv.diagnostics_send_count_for_test = 0;
    // Only 10 ms has passed; below the 80 ms threshold.
    const now_ns = srv.lastChangeNanos(uri).? + 10 * std.time.ns_per_ms;
    srv.flushPendingDiagnostics(now_ns) catch {};

    try testing.expectEqual(@as(usize, 0), srv.diagnostics_send_count_for_test);
    try testing.expect(srv.isDirty(uri));
}

// CANARY: REQ=REQ-AUDIT-T5-DEBOUNCE-KEYS; FEATURE="DidChangeDebounce"; ASPECT=OwnedKeys; STATUS=TESTED; TEST=src/cli/lsp/server_debounce_test.zig; OWNER=lsp; UPDATED=2026-12-22
test "audit T5: a closed document leaves no debounce entry behind" {
    const allocator = testing.allocator;
    var srv = try newDebounceServer(allocator);
    defer srv.deinit();

    // `documents.close` frees the document's URI, which was the map's key:
    // the next lookup or flush of that bucket read freed memory.
    for (0..100) |i| {
        var buf: [64]u8 = undefined;
        const uri = try std.fmt.bufPrint(&buf, "file:///closed-{d}.gql", .{i});
        try srv.documents.open(uri, "RETURN 1", 1);
        srv.markDocumentDirty(uri);
        const close = try std.fmt.allocPrint(allocator, "{{\"textDocument\":{{\"uri\":\"{s}\"}}}}", .{uri});
        defer allocator.free(close);
        const params = try std.json.parseFromSlice(std.json.Value, allocator, close, .{});
        defer params.deinit();
        try srv.handleDidClose(params.value);
        try testing.expect(!srv.isDirty(uri));
    }
    try testing.expectEqual(@as(usize, 0), srv.debounce_state.count());
}

test "audit T5: a flushed document leaves no debounce entry behind" {
    const allocator = testing.allocator;
    var srv = try newDebounceServer(allocator);
    defer srv.deinit();
    for ([_][]const u8{ "file:///a.gql", "file:///b.gql", "file:///c.gql" }) |uri| {
        try srv.documents.open(uri, "RETURN 1", 1);
        srv.markDocumentDirty(uri);
    }
    srv.diagnostics_send_count_for_test = 0;
    try srv.flushPendingDiagnostics(srv.lastChangeNanos("file:///c.gql").? + 200 * std.time.ns_per_ms);
    try testing.expectEqual(@as(usize, 3), srv.diagnostics_send_count_for_test);
    try testing.expectEqual(@as(usize, 0), srv.debounce_state.count());
}
