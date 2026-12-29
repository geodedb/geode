//! Which QUIC handler threads use the store, for the shutdown: the stream
//! threads are detached or pooled, and one can still be in a statement when
//! the connection drain ends. As the gRPC in-flight count, but in two steps:
//! new requests are refused from the signal on, a session's teardown (which
//! rolls its transaction back) only once the store is about to be flushed.
// CANARY: REQ=REQ-AUDIT-R3-10-QUIC-SHUTDOWN-UAF; FEATURE="QuicServerLifecycle"; ASPECT=HandlerDrain; STATUS=TESTED; TEST=tests/test_audit_shutdown.zig; OWNER=transport; UPDATED=2026-12-22

const std = @import("std");

const Gate = struct {
    running: std.atomic.Value(u32) = .init(0),
    refuse_requests: std.atomic.Value(bool) = .init(false),
    closed: std.atomic.Value(bool) = .init(false),

    /// Counted before the flag is read, and the closer reads the count after
    /// it set the flag: one of the two sees the other.
    fn enter(self: *Gate, flag: *const std.atomic.Value(bool)) bool {
        _ = self.running.fetchAdd(1, .seq_cst);
        if (!flag.load(.seq_cst)) return true;
        self.leave();
        return false;
    }

    fn leave(self: *Gate) void {
        _ = self.running.fetchSub(1, .seq_cst);
    }
};

var gate: Gate = .{};

/// A client's request; false once the shutdown began. Pair with `leave`.
pub fn enterRequest() bool {
    return gate.enter(&gate.refuse_requests);
}

/// A session's teardown; false once the store is closed to it.
pub fn enterTeardown() bool {
    return gate.enter(&gate.closed);
}

pub fn leave() void {
    gate.leave();
}

pub fn refuseRequests() void {
    gate.refuse_requests.store(true, .seq_cst);
}

pub fn runningCount() u32 {
    return gate.running.load(.seq_cst);
}

/// Wait until no handler uses the store, at most `timeout_ms`, and close it
/// to the ones that come later. Returns how many still run.
pub fn drainAndClose(timeout_ms: u64) u32 {
    const io = std.Io.Threaded.global_single_threaded.io();
    var waited: u64 = 0;
    while (runningCount() != 0 and waited < timeout_ms) : (waited += 10) {
        // error-policy: A — the drain ends sooner and reports the handlers left.
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    gate.closed.store(true, .seq_cst);
    return runningCount();
}

test "a closed gate counts nobody and refuses everybody" {
    var g: Gate = .{};
    try std.testing.expect(g.enter(&g.closed));
    g.refuse_requests.store(true, .seq_cst);
    try std.testing.expect(!g.enter(&g.refuse_requests));
    try std.testing.expect(g.enter(&g.closed));
    g.leave();
    g.leave();
    g.closed.store(true, .seq_cst);
    try std.testing.expect(!g.enter(&g.closed));
    try std.testing.expectEqual(@as(u32, 0), g.running.load(.seq_cst));
}
