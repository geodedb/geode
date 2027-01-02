//! Sorts that a statement's cancel or budget ends. std.sort's comparators
//! cannot fail and are not asked while a long sort runs.
// CANARY: REQ=REQ-AUDIT-E2-POLLED-SORT; FEATURE="Shutdown"; ASPECT=CancelInsideSort; STATUS=TESTED; TEST=src/execution/polled_sort.zig; OWNER=execution; UPDATED=2026-12-24

const std = @import("std");

const comparisons_per_check = 256;

/// The heap sort of std.sort, in the order it gives. On an error the items
/// are all there, in no order.
pub fn heap(items: []usize, context: anytype, comptime lessThan: fn (@TypeOf(context), usize, usize) bool, comptime check: anytype) !void {
    const Poll = struct {
        inner: @TypeOf(context),
        comparisons: usize = 0,
        err: ?anyerror = null,

        /// After an error everything is equal, so each heap step ends at once.
        fn less(self: *@This(), a: usize, b: usize) bool {
            if (self.err != null) return false;
            self.comparisons +%= 1;
            if (self.comparisons % comparisons_per_check == 0) check() catch |err| {
                self.err = err;
                return false;
            };
            return lessThan(self.inner, a, b);
        }
    };
    var poll: Poll = .{ .inner = context };
    std.sort.heap(usize, items, &poll, Poll.less);
    if (poll.err) |err| return err;
}

/// A stable sort. `buffer` is as long as `items`; on an error `items` may
/// hold only some of them.
pub fn stable(items: []usize, buffer: []usize, context: anytype, comptime lessThan: fn (@TypeOf(context), usize, usize) bool, comptime check: anytype) !void {
    var from = items;
    var to = buffer[0..items.len];
    var width: usize = 1;
    while (width < items.len) : (width *|= 2) {
        var start: usize = 0;
        while (start < items.len) {
            const middle = @min(start +| width, items.len);
            const end = @min(middle +| width, items.len);
            var left = start;
            var right = middle;
            for (to[start..end], start..) |*out, i| {
                if (i % comparisons_per_check == 0) try check();
                // The left one when they are equal.
                const take_right = left == middle or (right < end and lessThan(context, from[right], from[left]));
                out.* = from[if (take_right) right else left];
                if (take_right) right += 1 else left += 1;
            }
            start = end;
        }
        std.mem.swap([]usize, &from, &to);
    }
    if (from.ptr != items.ptr) @memcpy(items, from);
}

const testing = std.testing;

const Keys = struct {
    keys: []const u8,

    fn lessThan(self: Keys, a: usize, b: usize) bool {
        return self.keys[a] < self.keys[b];
    }
};

fn never() anyerror!void {}

var checks: usize = 0;
fn second() anyerror!void {
    checks += 1;
    if (checks == 2) return error.Cancelled;
}

test "polled sorts give the orders of std.sort" {
    var prng = std.Random.DefaultPrng.init(7);
    var keys: [600]u8 = undefined;
    for (&keys) |*k| k.* = prng.random().uintLessThan(u8, 20);
    const context: Keys = .{ .keys = &keys };
    for ([_]usize{ 0, 1, 2, 3, 7, 8, 9, 255, 256, 257, 600 }) |n| {
        var start: [600]usize = undefined;
        for (&start, 0..) |*s, i| s.* = i;
        var buffer: [600]usize = undefined;
        var got = start;
        var want = start;
        try stable(got[0..n], buffer[0..n], context, Keys.lessThan, never);
        std.sort.block(usize, want[0..n], context, Keys.lessThan);
        try testing.expectEqualSlices(usize, want[0..n], got[0..n]);
        got = start;
        want = start;
        try heap(got[0..n], context, Keys.lessThan, never);
        std.sort.heap(usize, want[0..n], context, Keys.lessThan);
        try testing.expectEqualSlices(usize, want[0..n], got[0..n]);
    }
}

test "an error of the check ends a sort" {
    const n = 20_000;
    const keys = try testing.allocator.alloc(u8, n);
    defer testing.allocator.free(keys);
    for (keys, 0..) |*k, i| k.* = @truncate(i *% 31);
    const items = try testing.allocator.alloc(usize, n * 2);
    defer testing.allocator.free(items);
    for (items[0..n], 0..) |*item, i| item.* = i;
    const context: Keys = .{ .keys = keys };
    checks = 0;
    try testing.expectError(error.Cancelled, heap(items[0..n], context, Keys.lessThan, second));
    try testing.expectEqual(@as(usize, 2), checks);
    var sum: usize = 0;
    for (items[0..n]) |item| sum += item;
    try testing.expectEqual(@as(usize, n * (n - 1) / 2), sum);
    checks = 0;
    try testing.expectError(error.Cancelled, stable(items[0..n], items[n..], context, Keys.lessThan, second));
    try testing.expectEqual(@as(usize, 2), checks);
}
