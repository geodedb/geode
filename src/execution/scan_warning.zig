//! PS-10 (audit 2026-12-22): a MATCH that names no label scans its whole
//! graph, and said so with a WARN each time: a client that runs one per
//! request filled the log with it. The first is still logged at once; then at
//! most one a minute for each shape, with the number since the line before.
//
// CANARY: REQ=REQ-AUDIT-PS10-SCAN-WARNING; FEATURE="MATCH"; ASPECT=UnlabelledScanWarningRate; STATUS=TESTED; TEST=tests/test_audit_scan_warning.zig; OWNER=engine; UPDATED=2026-12-23

const std = @import("std");

const match_log = std.log.scoped(.match_ops);

pub const interval_ms: i64 = 60_000;

pub const Rate = struct {
    pending: std.atomic.Value(u64) = .init(0),
    next_ms: std.atomic.Value(i64) = .init(std.math.minInt(i64)),

    /// Counts one. How many to report now, or null: not yet.
    pub fn note(self: *Rate, now_ms: i64) ?u64 {
        _ = self.pending.fetchAdd(1, .monotonic);
        const next = self.next_ms.load(.monotonic);
        if (now_ms < next) return null;
        if (self.next_ms.cmpxchgStrong(next, now_ms + interval_ms, .monotonic, .monotonic) != null) return null;
        return self.pending.swap(0, .monotonic);
    }
};

pub const Shape = enum { multi_node, relationship, simple };

var rates: std.EnumArray(Shape, Rate) = .initFill(.{});

pub fn unlabelled(comptime shape: Shape) void {
    const now = std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .awake);
    const n = rates.getPtr(shape).note(now.toMilliseconds()) orelse return;
    match_log.warn(switch (shape) {
        .multi_node => "multi-node MATCH graph-scoped scan: no labels specified on node pattern",
        .relationship => "relationship MATCH graph-scoped scan: no labels or relationship type specified",
        .simple => "simple node-pattern MATCH graph-scoped scan: no labels specified",
    } ++ " ({d} since the last such line)", .{n});
}
