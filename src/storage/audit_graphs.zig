//! The graphs whose statements are audited: GEODE_AUDIT_GRAPHS, a comma
//! separated list of graph names, or `*` for every user graph. Unset or empty
//! audits none. `__geode_security` has its log whatever this says.
//! docs/AUDIT_LOGGING.md, "Statement auditing".

const std = @import("std");

/// The variable's value; "" when unset.
pub fn fromEnv() []const u8 {
    return std.mem.span(std.c.getenv("GEODE_AUDIT_GRAPHS") orelse return "");
}

pub fn names(list: []const u8) std.mem.TokenIterator(u8, .any) {
    return std.mem.tokenizeAny(u8, list, ", \t\r\n");
}

/// Whether `list` names `graph`.
pub fn contains(list: []const u8, graph: []const u8) bool {
    if (list.len == 0) return false;
    var it = names(list);
    while (it.next()) |name| {
        if (std.mem.eql(u8, name, graph)) return true;
        if (std.mem.eql(u8, name, "*") and !std.mem.startsWith(u8, graph, "__geode_")) return true;
    }
    return false;
}

test "GEODE_AUDIT_GRAPHS names graphs exactly, and * every user graph" {
    try std.testing.expect(!contains("", "default"));
    try std.testing.expect(contains("a, default ,b", "default"));
    try std.testing.expect(!contains("defaults,Default", "default"));
    try std.testing.expect(contains("*", "default"));
    try std.testing.expect(!contains("*", "__geode_security"));
}
