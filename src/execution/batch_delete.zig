// CANARY: REQ=REQ-SONNY-779-BATCH-DELETE; FEATURE="BatchDelete"; ASPECT=AtomicRetry; STATUS=TESTED; TEST=tests/test_sonny779_batch_delete.zig; OWNER=execution; UPDATED=2026-12-30
// Only group exact, homogeneous MATCH (n:L {key: $v}) DELETE n
// statements. No part of the original program escapes normal validation.
// An unfamiliar clause, relationship or result projection takes the
// ordinary statement path, preserving its predicates and result shape.
const std = @import("std");
const ast = @import("../gql/ast.zig");
const shape = @import("write_shape.zig");

const Shape = struct { label: []const u8, key: []const u8 };

fn candidate(statement: *const ast.Statement) ?Shape {
    const d = switch (statement.*) {
        .Delete => |*del| del,
        else => return null,
    };
    if (!shape.onlyFieldsOf(ast.DeleteStatement, d.*, &.{ "match_clause", "items" }) or d.items.len != 1) return null;
    const variable = switch (d.items[0]) {
        .Variable => |v| v,
        else => return null,
    };
    const pattern = d.match_clause orelse return null;
    if (!shape.onlyFieldsOf(ast.GraphPattern, pattern, &.{"chains"}) or pattern.chains.len != 1) return null;
    const chain = pattern.chains[0];
    if (!shape.onlyFieldsOf(ast.Chain, chain, &.{ "head", "path_mode" }) or chain.path_mode != .walk) return null;
    const node = chain.head orelse return null;
    if (!shape.onlyFieldsOf(ast.NodePattern, node, &.{ "name", "labels", "props" })) return null;
    if (variable.len == 0 or !std.mem.eql(u8, node.name orelse return null, variable) or node.labels.len != 1) return null;
    const properties = node.props orelse return null;
    if (properties.len != 1) return null;
    const property = properties[0];
    switch (property.value.*) {
        .String, .Int, .Param => {},
        else => return null,
    }
    return .{ .label = node.labels[0], .key = property.key };
}

pub fn eligible(statements: []const ast.Statement) bool {
    if (statements.len < 2) return false;
    const first = candidate(&statements[0]) orelse return false;
    for (statements[1..]) |*statement| {
        const other = candidate(statement) orelse return false;
        if (!std.mem.eql(u8, first.label, other.label) or !std.mem.eql(u8, first.key, other.key)) return false;
    }
    return true;
}
