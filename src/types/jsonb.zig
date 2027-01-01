const std = @import("std");

/// Maximum allowed nesting depth for JSONB documents.
/// Protects against stack-overflow DoS from deeply nested input (GAP-0436).
// CANARY: REQ=GAP-0436; FEATURE="JsonbDepthGuard"; ASPECT=SECURITY; STATUS=TESTED; OWNER=security; UPDATED=2026-02-18
pub const MAX_JSONB_DEPTH: u32 = 64;

/// Whether `text` is JSON nested no deeper than a JSONB document may be.
pub fn isUsable(allocator: std.mem.Allocator, text: []const u8) error{OutOfMemory}!bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else false;
    defer parsed.deinit();
    checkDepth(parsed.value, 0) catch return false;
    return true;
}

pub fn checkDepth(value: std.json.Value, depth: u32) error{TooDeep}!void {
    if (depth > MAX_JSONB_DEPTH) return error.TooDeep;
    switch (value) {
        .object => |obj| {
            var it = obj.iterator();
            while (it.next()) |entry| {
                try checkDepth(entry.value_ptr.*, depth + 1);
            }
        },
        .array => |arr| {
            for (arr.items) |item| {
                try checkDepth(item, depth + 1);
            }
        },
        else => {},
    }
}

pub const JsonbValue = union(enum) {
    null: void,
    bool: bool,
    number: f64,
    string: []const u8,
    array: []JsonbValue,
    object: []JsonbKeyValue,

    pub const JsonbKeyValue = struct {
        key: []const u8,
        value: JsonbValue,
    };
};

/// Freed with the allocator it was made with, as a string is. It does not keep
/// that allocator: a copy outlives the one it was made through.
pub const JsonbDocument = struct {
    data: []const u8,

    pub const Error = error{
        InvalidJson,
        OutOfMemory,
    };

    pub fn fromString(allocator: std.mem.Allocator, json_str: []const u8) Error!JsonbDocument {
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch return Error.InvalidJson;
        defer parsed.deinit();

        // GAP-0436: Reject deeply nested documents to prevent stack-overflow DoS
        checkDepth(parsed.value, 0) catch return Error.InvalidJson;

        const canonical = try canonicalize(allocator, parsed.value);
        return JsonbDocument{ .data = canonical };
    }

    /// The value at `path` (`$.a.b.0`) within a parsed document, or null.
    fn walk(root: *std.json.Value, path: []const u8) ?*std.json.Value {
        if (!std.mem.startsWith(u8, path, "$.")) return null;

        var current = root;
        var path_parts = std.mem.splitScalar(u8, path[2..], '.');

        while (path_parts.next()) |part| {
            switch (current.*) {
                .object => |*obj| {
                    current = obj.getPtr(part) orelse return null;
                },
                .array => |*arr| {
                    const index = std.fmt.parseInt(usize, part, 10) catch return null;
                    if (index >= arr.items.len) return null;
                    current = &arr.items[index];
                },
                else => return null,
            }
        }
        return current;
    }

    pub fn get(self: JsonbDocument, allocator: std.mem.Allocator, path: []const u8) ?JsonbValue {
        if (!std.mem.startsWith(u8, path, "$.")) return null;

        var parsed = std.json.parseFromSlice(std.json.Value, allocator, self.data, .{}) catch return null;
        defer parsed.deinit();
        checkDepth(parsed.value, 0) catch return null; // walked with recursion below

        const current = walk(&parsed.value, path) orelse return null;

        // P2-3: Pass allocator to jsonValueToJsonb
        return jsonValueToJsonb(allocator, current.*);
    }

    /// SONNY-6733: the value at `path` as JSON text in `allocator` (owned by
    /// the caller), or null when the path names nothing. `get` hands back
    /// strings that point into the parse it frees, so it cannot answer the
    /// objects and arrays (or a string) the evaluator returns.
    pub fn getText(self: JsonbDocument, allocator: std.mem.Allocator, path: []const u8) ?[]u8 {
        if (!std.mem.startsWith(u8, path, "$.")) return null;

        var parsed = std.json.parseFromSlice(std.json.Value, allocator, self.data, .{}) catch return null;
        defer parsed.deinit();
        checkDepth(parsed.value, 0) catch return null; // walked with recursion below

        const current = walk(&parsed.value, path) orelse return null;
        return std.json.Stringify.valueAlloc(allocator, current.*, .{}) catch null;
    }

    pub fn exists(self: JsonbDocument, allocator: std.mem.Allocator, key: []const u8) bool {
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, self.data, .{}) catch return false;
        defer parsed.deinit();

        switch (parsed.value) {
            .object => |obj| return obj.get(key) != null,
            else => return false,
        }
    }

    pub fn set(self: JsonbDocument, allocator: std.mem.Allocator, path: []const u8, value: JsonbValue) Error!JsonbDocument {
        var parsed = std.json.parseFromSlice(std.json.Value, allocator, self.data, .{}) catch return Error.InvalidJson;
        defer parsed.deinit();

        try setAtPath(&parsed.value, path, value);
        const new_canonical = try canonicalize(allocator, parsed.value);
        return JsonbDocument{ .data = new_canonical };
    }

    fn setAtPath(json_val: *std.json.Value, path: []const u8, value: JsonbValue) Error!void {
        _ = json_val;
        _ = path;
        _ = value;
        return Error.InvalidJson;
    }

    fn canonicalize(allocator: std.mem.Allocator, value: std.json.Value) Error![]u8 {
        var result = std.ArrayList(u8).initCapacity(allocator, 256) catch return Error.OutOfMemory;
        errdefer result.deinit(allocator);

        // P2-3: Pass allocator to canonicalizeValue for temporary allocations
        try canonicalizeValue(allocator, &result, value);
        return result.toOwnedSlice(allocator);
    }

    /// P2-3: Now accepts allocator parameter for temporary allocations
    fn canonicalizeValue(allocator: std.mem.Allocator, result: *std.ArrayList(u8), value: std.json.Value) Error!void {
        switch (value) {
            .null => result.appendSlice(allocator, "null") catch return Error.OutOfMemory,
            .bool => |b| result.appendSlice(allocator, if (b) "true" else "false") catch return Error.OutOfMemory,
            .integer => |i| result.print(allocator, "{d}", .{i}) catch return Error.OutOfMemory,
            .float => |f| result.print(allocator, "{d}", .{f}) catch return Error.OutOfMemory,
            .number_string => |ns| result.appendSlice(allocator, ns) catch return Error.OutOfMemory,
            .string => |s| {
                result.append(allocator, '"') catch return Error.OutOfMemory;
                for (s) |c| {
                    switch (c) {
                        '"' => result.appendSlice(allocator, "\\\"") catch return Error.OutOfMemory,
                        '\\' => result.appendSlice(allocator, "\\\\") catch return Error.OutOfMemory,
                        '\n' => result.appendSlice(allocator, "\\n") catch return Error.OutOfMemory,
                        '\r' => result.appendSlice(allocator, "\\r") catch return Error.OutOfMemory,
                        '\t' => result.appendSlice(allocator, "\\t") catch return Error.OutOfMemory,
                        else => result.append(allocator, c) catch return Error.OutOfMemory,
                    }
                }
                result.append(allocator, '"') catch return Error.OutOfMemory;
            },
            .array => |arr| {
                result.append(allocator, '[') catch return Error.OutOfMemory;
                for (arr.items, 0..) |item, i| {
                    if (i > 0) result.append(allocator, ',') catch return Error.OutOfMemory;
                    try canonicalizeValue(allocator, result, item);
                }
                result.append(allocator, ']') catch return Error.OutOfMemory;
            },
            .object => |obj| {
                result.append(allocator, '{') catch return Error.OutOfMemory;
                // P2-3: Use provided allocator instead of page_allocator
                var keys = std.ArrayList([]const u8).empty;
                defer keys.deinit(allocator);

                var iter = obj.iterator();
                while (iter.next()) |entry| {
                    keys.append(allocator, entry.key_ptr.*) catch return Error.OutOfMemory;
                }

                std.sort.insertion([]const u8, keys.items, {}, struct {
                    fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                        return std.mem.lessThan(u8, a, b);
                    }
                }.lessThan);

                for (keys.items, 0..) |key, i| {
                    if (i > 0) result.append(allocator, ',') catch return Error.OutOfMemory;
                    result.append(allocator, '"') catch return Error.OutOfMemory;
                    result.appendSlice(allocator, key) catch return Error.OutOfMemory;
                    result.appendSlice(allocator, "\":") catch return Error.OutOfMemory;
                    try canonicalizeValue(allocator, result, obj.get(key).?);
                }
                result.append(allocator, '}') catch return Error.OutOfMemory;
            },
        }
    }

    /// P2-3: Now accepts allocator parameter for owned slice allocations
    fn jsonValueToJsonb(allocator: std.mem.Allocator, value: std.json.Value) JsonbValue {
        return switch (value) {
            .null => .null,
            .bool => |b| .{ .bool = b },
            .integer => |i| .{ .number = @floatFromInt(i) },
            .float => |f| .{ .number = f },
            .number_string => |ns| .{ .number = std.fmt.parseFloat(f64, ns) catch 0.0 },
            .string => |s| .{ .string = s },
            .array => |arr| {
                // P2-3: Use provided allocator instead of page_allocator
                var jsonb_arr = std.ArrayList(JsonbValue).empty;
                for (arr.items) |item| {
                    jsonb_arr.append(allocator, jsonValueToJsonb(allocator, item)) catch {};
                }
                return .{ .array = jsonb_arr.toOwnedSlice(allocator) catch &.{} };
            },
            .object => |obj| {
                // P2-3: Use provided allocator instead of page_allocator
                var jsonb_obj = std.ArrayList(JsonbValue.JsonbKeyValue).empty;
                var iter = obj.iterator();
                while (iter.next()) |entry| {
                    jsonb_obj.append(allocator, .{
                        .key = entry.key_ptr.*,
                        .value = jsonValueToJsonb(allocator, entry.value_ptr.*),
                    }) catch {};
                }
                return .{ .object = jsonb_obj.toOwnedSlice(allocator) catch &.{} };
            },
        };
    }

    pub fn deinit(self: JsonbDocument, allocator: std.mem.Allocator) void {
        allocator.free(self.data);
    }
};

test "jsonb canonicalization" {
    const allocator = std.testing.allocator;
    const doc1 = try JsonbDocument.fromString(allocator, "{\"b\":[2,3],\"a\":1}");
    defer doc1.deinit(allocator);
    const doc2 = try JsonbDocument.fromString(allocator, "{\"a\":1,\"b\":[2,3]}");
    defer doc2.deinit(allocator);

    std.testing.expectEqualSlices(u8, doc1.data, doc2.data) catch unreachable;
}
