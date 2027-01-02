//! Names compared as the scope rules compare them: letters without case.

const std = @import("std");

pub const IgnoreCase = struct {
    pub fn hash(_: IgnoreCase, name: []const u8) u64 {
        var h = std.hash.Wyhash.init(0);
        var buf: [64]u8 = undefined;
        var rest = name;
        while (rest.len > 0) {
            const n = @min(rest.len, buf.len);
            h.update(std.ascii.lowerString(&buf, rest[0..n]));
            rest = rest[n..];
        }
        return h.final();
    }

    pub fn eql(_: IgnoreCase, a: []const u8, b: []const u8) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }
};

pub fn Map(comptime V: type) type {
    return std.HashMapUnmanaged([]const u8, V, IgnoreCase, std.hash_map.default_max_load_percentage);
}

/// The same comparison for the maps that keep their order.
pub const IgnoreCaseOrdered = struct {
    pub fn hash(_: IgnoreCaseOrdered, name: []const u8) u32 {
        return @truncate((IgnoreCase{}).hash(name));
    }

    pub fn eql(_: IgnoreCaseOrdered, a: []const u8, b: []const u8, _: usize) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }
};

/// The names visible at a point: every name (`open`: not known, so every
/// name), or those added on the way to it.
///
/// Audit 2026-12-22: a scope is the first `len` names of a table, so adding
/// a name to the newest scope of a table copies nothing (each name copied
/// the whole list: a MATCH of 16,384 variables took over 3 s). Another scope
/// grown from the same point has a table of its own, `parent` below it.
pub fn Scope(comptime Context: type) type {
    return struct {
        const Self = @This();

        open: bool = false,
        table: ?*Table = null,
        len: usize = 0,

        pub const any: Self = .{ .open = true };
        pub const empty: Self = .{};

        const Table = struct {
            parent: Self,
            names: std.ArrayHashMapUnmanaged([]const u8, void, Context, true) = .empty,
        };

        pub fn has(s: Self, name: []const u8) bool {
            var at = s;
            while (true) {
                if (at.open) return true;
                const table = at.table orelse return false;
                if (table.names.getIndex(name)) |i| if (i < at.len) return true;
                at = table.parent;
            }
        }

        /// `s` and `name`. The tables stay until `arena` ends.
        pub fn with(s: Self, arena: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error!Self {
            if (s.has(name)) return s;
            if (s.table) |table| {
                // The newest scope of its table, which does not hold the name.
                if (s.len == table.names.count()) {
                    try table.names.put(arena, name, {});
                    return .{ .table = table, .len = s.len + 1 };
                }
            }
            const table = try arena.create(Table);
            table.* = .{ .parent = s };
            try table.names.put(arena, name, {});
            return .{ .table = table, .len = 1 };
        }

        /// `s` and every name of `b`, a closed scope.
        pub fn withAll(s: Self, arena: std.mem.Allocator, b: Self) std.mem.Allocator.Error!Self {
            var out = s;
            var at = b;
            while (at.table) |table| : (at = table.parent) {
                // By index: `out` may grow the same table.
                for (0..at.len) |i| out = try out.with(arena, table.names.keys()[i]);
            }
            return out;
        }
    };
}
