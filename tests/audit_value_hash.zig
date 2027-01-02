// Audit 2026-12-22, QR-3: `value_equality.hashValue` against `valuesEqual`,
// over every type a property can have: equal values always hash alike, and the
// values of one type do not all hash alike.

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");

const codec = geode.property_value_codec;
const PropertyValue = geode.graph_store.PropertyValue;
const ExtValue = geode.eval_ext.ExtValue;
const eq = geode.value_equality;

fn hash(v: PropertyValue) !u64 {
    var h = std.hash.Wyhash.init(0);
    try eq.hashValue(&h, codec.propertyValueToValue(v));
    return h.final();
}

/// Bytes that neither repeat nor stay equal between two calls.
const Gen = struct {
    a: std.mem.Allocator,
    r: std.Random,

    fn text(g: Gen) ![]const u8 {
        const long = [_]usize{ 0, 1, 3, 1023, 1024, 1025, 5000 };
        // The same letters composed and decomposed.
        const parts = [_][]const u8{ "a", "b", "caf\u{e9}", "cafe\u{301}", "\u{212b}", "A\u{30a}", "\xff" };
        var out: std.ArrayList(u8) = .empty;
        try out.appendNTimes(g.a, 'x', long[g.r.uintLessThan(usize, long.len)]);
        for (0..g.r.uintLessThan(usize, 3)) |_| try out.appendSlice(g.a, parts[g.r.uintLessThan(usize, parts.len)]);
        return out.items;
    }

    fn int(g: Gen, comptime T: type) T {
        return switch (g.r.uintLessThan(u8, 4)) {
            0 => std.math.maxInt(T),
            1 => std.math.minInt(T),
            else => @intCast(g.r.uintLessThan(u8, 5)),
        };
    }

    fn float(g: Gen, comptime T: type) T {
        const some = [_]T{ 0.0, -0.0, 1.0, 2.0, 1.5, 0.1, std.math.nan(T), std.math.inf(T), -std.math.inf(T), 9007199254740992.0 };
        return some[g.r.uintLessThan(usize, some.len)];
    }

    /// A value of `T` from the generator's few: fields by type.
    fn any(g: Gen, comptime T: type) error{OutOfMemory}!T {
        if (T == []const u8) return g.text();
        if (T == ExtValue) return g.ext(false);
        if (T == std.mem.Allocator) return g.a;
        return switch (@typeInfo(T)) {
            .void => {},
            .bool => g.r.boolean(),
            .int => g.int(T),
            .float => g.float(T),
            .optional => |o| if (g.r.boolean()) null else try g.any(o.child),
            .@"enum" => g.r.enumValue(T),
            .array => |x| blk: {
                var out: T = undefined;
                for (&out) |*v| v.* = try g.any(x.child);
                break :blk out;
            },
            .pointer => |p| blk: {
                const out = try g.a.alloc(p.child, g.r.uintLessThan(usize, 3));
                for (out) |*v| v.* = try g.any(p.child);
                break :blk out;
            },
            .@"struct" => |s| blk: {
                var out: T = undefined;
                inline for (s.fields) |f| @field(out, f.name) = try g.any(f.type);
                break :blk out;
            },
            .@"union" => |u| blk: {
                const n = g.r.uintLessThan(usize, u.fields.len);
                inline for (u.fields, 0..) |f, i| if (i == n) break :blk @unionInit(T, f.name, try g.any(f.type));
                unreachable;
            },
            else => @compileError("no value for " ++ @typeName(T)),
        };
    }

    fn ext(g: Gen, lists: bool) error{OutOfMemory}!ExtValue {
        while (true) {
            const tag = g.r.enumValue(std.meta.Tag(ExtValue));
            if (!lists and tag == .List) continue;
            return g.ofTag(tag);
        }
    }

    fn ofTag(g: Gen, tag: std.meta.Tag(ExtValue)) error{OutOfMemory}!ExtValue {
        switch (tag) {
            inline else => |t| return @unionInit(ExtValue, @tagName(t), try g.any(@FieldType(ExtValue, @tagName(t)))),
        }
    }
};

/// Every pair of `values`: how many are equal.
fn compare(values: []const PropertyValue) !usize {
    var equal: usize = 0;
    for (values, 0..) |x, i| for (values[i + 1 ..]) |y| {
        if (!eq.valuesEqual(codec.propertyValueToValue(x), codec.propertyValueToValue(y))) continue;
        equal += 1;
        if (try hash(x) == try hash(y)) continue;
        std.debug.print("equal, and hash apart: {any} and {any}\n", .{ x, y });
        return error.EqualValuesHashApart;
    };
    return equal;
}

pub fn run() !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var seed: u64 = undefined;
    std.Io.Threaded.global_single_threaded.io().random(std.mem.asBytes(&seed));
    errdefer std.debug.print("seed {d}\n", .{seed});
    var prng = std.Random.DefaultPrng.init(seed);
    const g: Gen = .{ .a = a, .r = prng.random() };

    // Numbers of every type that stand for the same few values.
    var numbers: std.ArrayList(PropertyValue) = .empty;
    for ([_]i64{ 0, 1, 2, -3, 100, std.math.maxInt(i64), std.math.minInt(i64), 9007199254740993 }) |i| {
        try numbers.append(a, .{ .Int = i });
        try numbers.append(a, .{ .Float = @floatFromInt(i) });
        for (0..4) |s| try numbers.append(a, .{ .Decimal = .{ .coeff = @as(i128, i) * std.math.pow(i128, 10, @intCast(s)), .scale = @intCast(s) } });
        try numbers.append(a, .{ .ExtValue = .{ .BigInt = i } });
        if (std.math.cast(i16, i)) |x| try numbers.append(a, .{ .ExtValue = .{ .SmallInt = x } });
        try numbers.append(a, .{ .ExtValue = .{ .Real = @floatFromInt(i) } });
    }
    for ([_]f64{ -0.0, 0.5, 0.1, 1.5, std.math.nan(f64), std.math.inf(f64), 1e300, 1e-300 }) |x| try numbers.append(a, .{ .Float = x });
    for ([_]i128{ 5, 50, 500, 1, 15, 150 }) |c| for (0..4) |s| try numbers.append(a, .{ .Decimal = .{ .coeff = c, .scale = @intCast(s) } });
    try testing.expect(try compare(numbers.items) > numbers.items.len);

    // Each type by itself, then all together.
    var all: std.ArrayList(PropertyValue) = .empty;
    try all.appendSlice(a, numbers.items);
    for (std.enums.values(std.meta.Tag(ExtValue))) |tag| {
        if (tag == .Null) continue;
        const values = try a.alloc(PropertyValue, 120);
        var hashes: std.AutoHashMapUnmanaged(u64, void) = .empty;
        for (values) |*v| {
            v.* = .{ .ExtValue = try g.ofTag(tag) };
            try hashes.put(a, try hash(v.*), {});
        }
        _ = try compare(values);
        if (hashes.count() < 2) {
            std.debug.print("every {s} hashes alike\n", .{@tagName(tag)});
            return error.OneHash;
        }
        try all.appendSlice(a, values[0..25]);
    }
    for (0..60) |_| try all.append(a, .{ .String = try g.text() });
    _ = try compare(all.items);

    // Two that differ far past any buffer.
    const long = try a.alloc(u8, 100_000);
    @memset(long, 'y');
    const other = try a.dupe(u8, long);
    other[99_999] = 'z';
    try testing.expect(try hash(.{ .String = long }) != try hash(.{ .String = other }));
    try testing.expectEqual(try hash(.{ .String = long }), try hash(.{ .String = try a.dupe(u8, long) }));

    // Lists compare the addresses of URLs without their paths.
    var urls: [2]ExtValue = undefined;
    for (&urls, [_][]const u8{ "/a", "/b" }) |*u, path| {
        u.* = try g.ofTag(.Url);
        u.Url = .{ .scheme = "https", .host = "h", .port = null, .path = path, .query = null, .fragment = null };
    }
    try testing.expect(try hash(.{ .ExtValue = urls[0] }) != try hash(.{ .ExtValue = urls[1] }));
    try testing.expectEqual(@as(usize, 1), try compare(&.{ .{ .ExtValue = .{ .List = urls[0..1] } }, .{ .ExtValue = .{ .List = urls[1..2] } } }));
}
