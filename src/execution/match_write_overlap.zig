//! Whether what a writing FOR body writes for one row could change what its own
//! MATCH reads for the next.
//!
//! CANARY: REQ=REQ-AUDIT-FOR-MATCH-WRITE; FEATURE="ForStatement"; ASPECT=ClusterOverlap; STATUS=TESTED; TEST=tests/test_cluster_replicable_mutations.zig; OWNER=engine; UPDATED=2026-12-22

const std = @import("std");
const ast = @import("../gql/ast.zig");
const subquery_cache = @import("subquery_cache.zig");

/// Compares the labels, types and property keys the body writes with every
/// text in the part of it that reads, so a name that only happens to be equal
/// counts too: the answer is never a wrong no.
pub fn writesReachMatch(allocator: std.mem.Allocator, body: ast.Query) !bool {
    if (body.next_query != null or body.delete_items.len != 0) return true;
    var read = body;
    read.create_pattern = null;
    read.merge_statement = null;
    read.set_clauses = &.{};
    read.remove_clauses = &.{};
    read.ret = .{ .items = &.{}, .distinct = false };
    var names = try subquery_cache.mentionedNames(allocator, &read);
    defer names.deinit(allocator);

    if (body.create_pattern) |p| if (patternReaches(p, &names)) return true;
    if (body.merge_statement) |m| {
        if (patternReaches(m.pattern, &names)) return true;
        if (setsReach(m.on_create, &names) or setsReach(m.on_match, &names)) return true;
    }
    if (setsReach(body.set_clauses, &names)) return true;
    for (body.remove_clauses) |rc| switch (rc) {
        .Property => |p| if (keyReaches(p.property, &names)) return true,
        .Labels => |l| if (labelsReach(l.labels, &names)) return true,
    };
    return false;
}

fn patternReaches(p: ast.GraphPattern, names: *const subquery_cache.Names) bool {
    // An element with no label or type matches whatever is created.
    if (names.any_element) return true;
    for (p.chains) |chain| {
        if (chain.head) |h| if (labelsReach(h.labels, names)) return true;
        for (chain.hops) |hop| {
            if (labelsReach(hop.left.labels, names) or labelsReach(hop.rel.types, names) or labelsReach(hop.right.labels, names)) return true;
        }
    }
    return false;
}

fn setsReach(clauses: []const ast.SetClause, names: *const subquery_cache.Names) bool {
    for (clauses) |sc| switch (sc) {
        .Property => |p| if (keyReaches(p.target.property, names)) return true,
        .Labels => |l| if (labelsReach(l.labels, names)) return true,
        .AllProperties => return true,
    };
    return false;
}

fn keyReaches(key: []const u8, names: *const subquery_cache.Names) bool {
    return names.has(key) or names.has("keys") or names.has("properties");
}

fn labelsReach(labels: []const []const u8, names: *const subquery_cache.Names) bool {
    for (labels) |l| if (names.has(l)) return true;
    return names.has("labels") and labels.len != 0;
}
