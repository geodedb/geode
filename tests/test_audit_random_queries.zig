//! Random queries over small graphs, each against the answer an evaluator of
//! its own gives (tests/gen_audit_random_queries.py, fixed seed), in every
//! mode of the read-semantics harness.

const std = @import("std");
const testing = std.testing;
const harness = @import("read_semantics_batch_harness.zig");

// CANARY: REQ=REQ-AUDIT-QUERY-ENGINE; FEATURE="GqlExecution"; ASPECT=RandomQueries; STATUS=TESTED; TEST=tests/test_audit_random_queries.zig; OWNER=engine; UPDATED=2026-12-23
/// The machine is shared: this thread, and those it starts, run on at most four
/// CPUs.
fn onFourCpus() void {
    if (@import("builtin").os.tag != .linux) return;
    const linux = std.os.linux;
    var set: linux.cpu_set_t = @splat(0);
    if (linux.sched_getaffinity(0, @sizeOf(linux.cpu_set_t), &set) != 0) return;
    var kept: u32 = 0;
    for (&set) |*word| {
        var rest = word.*;
        word.* = 0;
        while (rest != 0 and kept < 4) : (kept += 1) {
            const low = rest & (~rest +% 1);
            word.* |= low;
            rest ^= low;
        }
    }
    linux.sched_setaffinity(0, &set) catch {};
}

test "random queries answer as the reference does" {
    onFourCpus();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var cases: std.ArrayList(harness.Case) = .empty;
    var lines = std.mem.tokenizeScalar(u8, @embedFile("audit_random_queries.txt"), '\n');
    while (lines.next()) |line| {
        var parts = std.mem.splitScalar(u8, line, '\t');
        const kind = parts.next().?;
        const q = parts.next().?;
        const rows = parts.next() orelse "";
        var want: std.ArrayList([]const u8) = .empty;
        if (rows.len != 0) {
            var it = std.mem.splitScalar(u8, rows, '|');
            while (it.next()) |row| try want.append(aa, row);
        }
        try cases.append(aa, .{ .q = q, .want = want.items, .any_rows = std.mem.eql(u8, kind, "S") });
    }
    try harness.inEveryMode("random queries", cases.items);
}
