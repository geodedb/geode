// CANARY: REQ=REQ-MULTI-GRAPH-SECURITY-TEST; FEATURE="MultiGraphSecurityTests"; ASPECT=Security; STATUS=IMPL; OWNER=testing; UPDATED=2025-12-20
// SONNY-6516: replace tests of removed, unreachable role/context wrappers with
// the explicit grant manager used by the server. Wire tests: test-per-graph-grants.
const std = @import("std");
const security = @import("geode").multi_graph_security;

pub fn main() !void {}

test "explicit grants isolate users graphs and actions" {
    var policy = security.GraphRBACPolicy.init(std.testing.allocator);
    defer policy.deinit();
    try policy.grantGraphPermission(1, "sales", 0);
    try policy.grantGraphPermission(1, "sales", 1);
    try policy.grantGraphPermission(2, "hr", 0);
    try std.testing.expect(policy.hasGraphGrant(1, "sales", 0));
    try std.testing.expect(policy.hasGraphGrant(1, "sales", 1));
    try std.testing.expect(!policy.hasGraphGrant(1, "sales", 2));
    try std.testing.expect(!policy.hasGraphGrant(1, "hr", 0));
    try std.testing.expect(!policy.hasGraphGrant(2, "sales", 0));
    try std.testing.expect(policy.hasGraphGrant(2, "hr", 0));
    try std.testing.expect(!policy.hasGraphGrant(2, "hr", 1));
    try std.testing.expect(!policy.hasGraphGrant(3, "sales", 0));
}

test "hydrated grants support idempotent grant and isolated revoke" {
    var policy = security.GraphRBACPolicy.init(std.testing.allocator);
    defer policy.deinit();
    try policy.loadGraphGrants(&.{
        .{ .user_id = 1, .graph_name = "sales", .action = 0 },
        .{ .user_id = 1, .graph_name = "sales", .action = 1 },
        .{ .user_id = 2, .graph_name = "sales", .action = 0 },
    });
    try policy.grantGraphPermission(1, "sales", 0);
    try std.testing.expect(policy.revokeGraphPermission(1, "sales", 0));
    try std.testing.expect(!policy.revokeGraphPermission(1, "sales", 0));
    try std.testing.expect(!policy.hasGraphGrant(1, "sales", 0));
    try std.testing.expect(policy.hasGraphGrant(1, "sales", 1));
    try std.testing.expect(policy.hasGraphGrant(2, "sales", 0));
}
