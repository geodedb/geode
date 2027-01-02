//! Audit 2026-12-22, C-1: `request_check`, and the changes that ask it under
//! `auth_ddl_lock`.
//!
//! CANARY: REQ=REQ-AUDIT-C-1-CHECK-AFTER-WAIT; FEATURE="StatementAuthorization"; ASPECT=SecurityChange; STATUS=TESTED; TEST=tests/test_audit_access_waiting_unit.zig; OWNER=security; UPDATED=2026-12-23
const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const request_check = geode.security.request_check;
const auth_ddl_lock = geode.security.auth_ddl_lock;

/// A request whose user is gone, or not, counting who asks.
const Request = struct {
    check: request_check.Check = .{ .judge = judge },
    gone: bool = false,
    asked: usize = 0,
    afresh: usize = 0,
    lock_held: bool = false,

    fn judge(check: *request_check.Check, how: request_check.How) anyerror!void {
        const self: *Request = @fieldParentPtr("check", check);
        self.asked += 1;
        if (how == .afresh) {
            self.afresh += 1;
            self.lock_held = auth_ddl_lock.heldByThisThread();
        }
        if (self.gone) return error.SessionInvalidated;
    }
};

test "without a request nothing is asked" {
    try request_check.again();
    const guard = try request_check.beginSecurityChange();
    guard.release();
    try testing.expect(!auth_ddl_lock.heldByThisThread());
}

test "a security change asks afresh under the lock, once" {
    var req = Request{};
    const prev = request_check.install(&req.check);
    defer request_check.restore(prev);
    {
        const outer = try request_check.beginSecurityChange();
        defer outer.release();
        // DROP USER of oneself goes on to edit the policies.
        req.gone = true;
        const inner = try request_check.beginSecurityChange();
        defer inner.release();
    }
    try testing.expectEqual(1, req.afresh);
    try testing.expect(req.lock_held);
    try testing.expectError(error.SessionInvalidated, request_check.beginSecurityChange());
    try testing.expect(!auth_ddl_lock.heldByThisThread());
    // A refused request stays refused, without another look.
    req.gone = false;
    const asked = req.asked;
    try testing.expectError(error.SessionInvalidated, request_check.again());
    try testing.expectEqual(asked, req.asked);
}

test "M-5: a change whose transaction cannot be noted fails its statement" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var lx = geode.gql.lexer.Lexer{ .src = "CREATE (:A)" };
    var p = geode.gql.parser.Parser{ .lx = &lx, .arena = &arena, .cur = lx.next() };
    const program = try p.parseProgram();
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    var state = geode.server_state.ServerState{ .allocator = failing.allocator(), .in_txn = true };
    defer state.endTransaction();
    try testing.expectError(error.OutOfMemory, state.settleProgram(&program, "big"));
    // Noted, the graph is held against DROP GRAPH.
    failing.fail_index = std.math.maxInt(usize);
    try state.settleProgram(&program, "big");
    try testing.expectEqualStrings("big", state.txn_graph.?);
}
