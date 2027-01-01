// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2026 CodePros
//
// CANARY: REQ=SONNY-668; FEATURE="QUIC"; ASPECT=StatementCancellationLifetime; STATUS=TESTED; TEST=tests/test_sonny668_statement_cancel.zig; OWNER=transport; UPDATED=2026-12-30

const std = @import("std");
const testing = std.testing;
const handler = @import("reader_root").quic_connection_handler;
const metrics = @import("reader_root").reader_metrics;
const budget = @import("geode").read_budget;
const transport = @import("transport/quic");
const Registry = @TypeOf(handler.getProtoReaderRegistry().*);

test "SONNY-668 a cancelled execution cannot poison the next statement on the same reader" {
    var closed = std.atomic.Value(bool).init(false);
    var stream: transport.QuicStream = undefined;
    stream.stream_id = 4;
    stream.shutdown_requested = &closed;
    var reader: handler.BufferedProtoReader = .{
        .allocator = testing.allocator,
        .transport = undefined, // No network read in this callback contract.
        .stream = &stream,
        .buffer = .empty,
        .conn_id = 5,
    };
    defer reader.deinit();
    var registry = Registry.init();
    defer registry.deinit(testing.allocator);
    try registry.register(testing.allocator, reader.registryHandle());
    defer registry.unregister(&reader);

    // Exercise the transport registry and actual executor budget on a
    // sequence of packets. Only the disconnect applies to the entire stream.
    for (0..4) |round| {
        reader.beginStatement();
        defer handler.BufferedProtoReader.endStatement();
        var scope = budget.Scope.init();
        budget.beginScope(&scope);
        defer budget.endScope(&scope);
        try budget.check();
        switch (round) {
            0 => try testing.expectEqual(@as(usize, 1), registry.cancelConnection(5)),
            1 => try testing.expectEqual(@as(usize, 1), registry.requestCancelByStreamId(4)),
            2 => try testing.expectEqual(@as(usize, 1), registry.cancelAll()),
            else => closed.store(true, .release),
        }
        try testing.expectError(error.ReadQueryCancelled, budget.check());
    }
    try testing.expect(budget.streamCancelSource() == null);
    try testing.expect(budget.watchdogCancelSource() == null);
    reader.beginStatement();
    defer handler.BufferedProtoReader.endStatement();
    var scope = budget.Scope.init();
    budget.beginScope(&scope);
    defer budget.endScope(&scope);
    try testing.expectError(error.ReadQueryCancelled, budget.check());
}

test "SONNY-668 completed batches refresh just this reader and never reset cancellation" {
    var closed = std.atomic.Value(bool).init(false);
    var stream: transport.QuicStream = undefined;
    stream.stream_id = 4;
    stream.shutdown_requested = &closed;
    var reader: handler.BufferedProtoReader = .{
        .allocator = testing.allocator,
        .transport = undefined, // No network read in this callback contract.
        .stream = &stream,
        .buffer = .empty,
        .conn_id = 5,
    };
    defer reader.deinit();
    var registry = Registry.init();
    defer registry.deinit(testing.allocator);
    try registry.register(testing.allocator, reader.registryHandle());
    defer registry.unregister(&reader);

    {
        reader.beginStatement();
        defer handler.BufferedProtoReader.endStatement();
        var scope = budget.Scope.init();
        budget.beginScope(&scope);
        defer budget.endScope(&scope);
        const threshold = std.time.ns_per_s;
        const saved = metrics.last_activity_ns.swap(1, .acq_rel);
        defer metrics.last_activity_ns.store(saved, .release);
        // Backdate a registered reader. Merely polling a blocked operation
        // cannot count as new input or as processing a row.
        reader.last_activity_ns.store(1, .release);
        try budget.check();
        try testing.expectEqual(@as(u64, 1), metrics.last_activity_ns.load(.acquire));
        try testing.expect(registry.connectionLevelStall(threshold + 1, threshold) != null);
        budget.completedBatch();
        const active = reader.last_activity_ns.load(.acquire);
        try testing.expect(active > 1);
        // The process-wide watchdog also cancels this statement if this
        // is the only active reader and its batch isn't visible globally.
        try testing.expect(metrics.last_activity_ns.load(.acquire) > 1);
        try testing.expect(registry.connectionLevelStall(active, threshold) == null);
        try testing.expect(registry.connectionLevelStall(active + threshold, threshold) != null);
        try testing.expectEqual(@as(usize, 1), registry.cancelConnection(5));
        budget.completedBatch();
        try testing.expectError(error.ReadQueryCancelled, budget.check());
    }
    reader.last_activity_ns.store(1, .release);
    budget.completedBatch();
    try testing.expectEqual(@as(u64, 1), reader.last_activity_ns.load(.acquire));
}
