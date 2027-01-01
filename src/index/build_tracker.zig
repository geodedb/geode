//! Build observations live with the index registry. No data values or
//! user names are recorded. Table is a leaf lock. Never hold it while
//! calling the metrics SDK, a graph, the catalog or the index registry.
// CANARY: REQ=REQ-SONNY-INDEX-BUILD-TELEMETRY-001; FEATURE="IndexBuild"; ASPECT=Progress; STATUS=TESTED; TEST=tests/test_index_build_telemetry.zig; OWNER=index; UPDATED=2026-12-30
const std = @import("std");
const metrics = @import("otel_metrics");
const Allocator = std.mem.Allocator;
const Timer = metrics.DurationTimer;

const progress_data = @import("../storage/index_build_progress.zig");
pub const Snapshot = progress_data.Snapshot;
pub const Table = progress_data.Table;

fn milliseconds(clock: Timer) i64 {
    return @intFromFloat(clock.seconds() * 1000);
}

pub const Job = struct {
    table: *Table,
    kind: metrics.IndexType,
    key: []const u8,
    ticket: ?u64,
    started: Timer,
    phase: metrics.IndexBuildPhase = .snapshot,
    entered: Timer,
    sample: Snapshot = .{ .state = .snapshotting },

    pub fn begin(table: *Table, a: Allocator, key: []const u8, kind: metrics.IndexType) Job {
        const timer = Timer.start();
        const ticket = table.put(a, key, timer.started_ns);
        metrics.recordIndexBuild(kind, .start);
        return .{ .table = table, .kind = kind, .key = key, .ticket = ticket, .started = timer, .entered = timer };
    }

    pub fn progress(self: *Job, done: usize, expected: usize, peak: usize) void {
        if (done > self.sample.done) metrics.recordIndexBuild(self.kind, .{ .processed = done - self.sample.done });
        self.sample.done = done;
        self.sample.expected = expected;
        self.sample.peak = @max(self.sample.peak, peak);
        if (self.ticket) |id| self.table.publish(self.key, id, self.sample);
    }

    pub fn blocked(self: *Job, start: Timer) void {
        metrics.recordIndexBuild(self.kind, .{ .blocked_ms = start.seconds() * 1000 });
    }

    fn reportPhase(self: *Job) void {
        metrics.recordIndexBuild(self.kind, .{ .phase = .{ .phase = self.phase, .seconds = self.entered.seconds() } });
    }

    pub fn enter(self: *Job, phase: metrics.IndexBuildPhase) void {
        if (self.phase == phase) return;
        self.reportPhase();
        self.phase = phase;
        self.entered = Timer.start();
        self.sample.state = switch (phase) {
            .snapshot => .snapshotting,
            .build => .building,
            .swap => .swapping,
        };
        if (self.ticket) |id| self.table.publish(self.key, id, self.sample);
    }

    pub fn finish(self: *Job, success: bool, peak: usize) void {
        self.reportPhase();
        self.sample.state = if (success) .idle else .failed;
        self.sample.elapsed_ms = milliseconds(self.started);
        self.sample.peak = @max(self.sample.peak, peak);
        if (self.ticket) |id| self.table.publish(self.key, id, self.sample);
        metrics.recordIndexBuild(self.kind, .{ .finish = self.sample.peak });
    }
};
