// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros
//
// CANARY: REQ=REQ-AUDIT-I3-INBOUND-GATE; FEATURE="DistributedCluster"; ASPECT=UnauthenticatedConnectionsHoldNoWorker; STATUS=TESTED; TEST=tests/test_audit_raft_cluster.zig; OWNER=distributed; UPDATED=2026-12-22
//! I3, I6: the inbound cluster connections that have not presented the
//! cluster token yet. The accept loop keeps them here and polls them; a
//! connection gets a connection worker only once the token of its first frame
//! has been checked, so any number of silent ones cannot keep a peer from
//! being served. Of a frame no more than `token_window` bytes are held, and
//! nothing is decoded, before that check.

const std = @import("std");
const Allocator = std.mem.Allocator;
const quic = @import("transport/quic");
const cluster_auth = @import("cluster_auth.zig");
const raft_schema = @import("raft_schema");

/// The first byte of a cluster RPC frame; a Raft frame starts with the high
/// byte of a length of at most `max_frame`.
pub const rpc_magic: u8 = 0xC1;
pub const rpc_token_field: u32 = 5;
pub const max_frame: u32 = 16 * 1024 * 1024;

/// The token must end within this many bytes of a connection's first frame.
/// A Raft frame carries it before the message.
pub const token_window: usize = 64 * 1024;
/// How many unauthenticated connections are kept, in all and per address. One
/// more closes the oldest rather than be refused: a peer behind the address
/// of a flood sends its token at once and is through before its turn comes.
pub const max_pending: usize = 128;
pub const max_pending_per_address: usize = 8;

/// ST-4: how long (ms) an inbound connection may take to present the cluster
/// token (GEODE_CLUSTER_INBOUND_AUTH_MS). A peer connects to send, so its
/// first frame follows the handshake at once.
pub const default_auth_ms: i64 = 5_000;

pub const Verdict = enum { more, accept, refuse, refuse_rpc };

/// What the first bytes of a connection's first frame say.
pub fn judge(bytes: []const u8, rpc_without_token: bool) Verdict {
    if (bytes.len == 0) return .more;
    const rpc = bytes[0] == rpc_magic;
    if (rpc and rpc_without_token) return .accept;
    const refused: Verdict = if (rpc) .refuse_rpc else .refuse;
    const head: usize = if (rpc) 5 else 4;
    if (bytes.len < head) return .more;
    const len = std.mem.readInt(u32, bytes[head - 4 ..][0..4], .big);
    if (len == 0 or len > max_frame) return refused;
    const field = if (rpc) rpc_token_field else raft_schema.RaftEnvelope.auth_token_field;
    return switch (cluster_auth.findToken(bytes[head..@min(bytes.len, head + len)], len, field)) {
        .token => |t| if (cluster_auth.validateClusterToken(t)) .accept else refused,
        .absent => refused,
        .more => if (bytes.len >= token_window) refused else .more,
    };
}

pub const Pending = struct {
    conn: *quic.QuicConnection,
    address: u64,
    deadline_ns: i96,
    /// The stream of the first frame and what has been read of it.
    stream: ?*quic.QuicStream = null,
    bytes: std.ArrayList(u8) = .empty,

    pub const Step = enum { wait, gone, expired, accept, refuse, refuse_rpc };

    /// Read what has arrived; never waits.
    fn step(self: *Pending, allocator: Allocator, rpc_without_token: bool) Step {
        // Bounded: one connection that sends fast must not hold up the rest.
        for (0..token_window / 512) |_| {
            const stream = self.stream orelse {
                self.stream = self.conn.acceptStream() catch |err| return self.quiet(err);
                continue;
            };
            self.bytes.ensureUnusedCapacity(allocator, 512) catch return .gone;
            const room = self.bytes.unusedCapacitySlice();
            const n = stream.read(room[0..@min(room.len, 512)]) catch |err| return self.quiet(err);
            if (n == 0) {
                if (self.bytes.items.len > 0) return .gone;
                self.conn.destroyStream(stream);
                self.stream = null;
                continue;
            }
            self.bytes.items.len += n;
            switch (judge(self.bytes.items, rpc_without_token)) {
                .more => {},
                .accept => return .accept,
                .refuse => return .refuse,
                .refuse_rpc => return .refuse_rpc,
            }
        }
        return self.quiet(error.WouldBlock);
    }

    fn quiet(self: *const Pending, err: anyerror) Step {
        if (err != error.WouldBlock or self.conn.isDrained()) return .gone;
        return if (nowNs() > self.deadline_ns) .expired else .wait;
    }

    pub fn deinit(self: *Pending, allocator: Allocator) void {
        self.bytes.deinit(allocator);
        self.* = undefined;
    }
};

/// The accept loop's only, but for `count`.
pub const InboundGate = struct {
    allocator: Allocator,
    auth_ms: i64,
    rpc_without_token: bool,
    pending: std.ArrayList(Pending) = .empty,
    count: *std.atomic.Value(u32),

    /// Returns the connection to close in its place, if any: the oldest of
    /// the same address, or of all, when there are too many.
    pub fn add(self: *InboundGate, conn: *quic.QuicConnection) Allocator.Error!?Pending {
        const address = addressOf(conn);
        var same: usize = 0;
        var oldest_same: usize = 0;
        for (self.pending.items, 0..) |p, i| {
            if (p.address != address) continue;
            if (same == 0) oldest_same = i;
            same += 1;
        }
        try self.pending.ensureUnusedCapacity(self.allocator, 1);
        const evicted: ?Pending = if (same >= max_pending_per_address)
            self.pending.orderedRemove(oldest_same)
        else if (self.pending.items.len >= max_pending)
            self.pending.orderedRemove(0)
        else
            null;
        self.pending.appendAssumeCapacity(.{
            .conn = conn,
            .address = address,
            .deadline_ns = nowNs() + @as(i96, self.auth_ms) * std.time.ns_per_ms,
        });
        self.publish();
        return evicted;
    }

    pub const Ready = struct { pending: Pending, step: Pending.Step };

    /// The next connection that is no longer waiting, taken off the list.
    /// `cursor` starts at 0 for a pass over all of them.
    pub fn next(self: *InboundGate, cursor: *usize) ?Ready {
        while (cursor.* < self.pending.items.len) {
            const step = self.pending.items[cursor.*].step(self.allocator, self.rpc_without_token);
            if (step == .wait) {
                cursor.* += 1;
                continue;
            }
            const p = self.pending.orderedRemove(cursor.*);
            self.publish();
            return .{ .pending = p, .step = step };
        }
        return null;
    }

    pub fn pop(self: *InboundGate) ?Pending {
        defer self.publish();
        return self.pending.pop();
    }

    pub fn deinit(self: *InboundGate) void {
        self.pending.deinit(self.allocator);
        self.* = undefined;
    }

    fn publish(self: *InboundGate) void {
        self.count.store(@intCast(self.pending.items.len), .release);
    }
};

/// The monotonic clock: a wall clock set back or forward must neither keep a
/// silent connection nor cut off a peer.
fn nowNs() i96 {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds;
}

fn addressOf(conn: *quic.QuicConnection) u64 {
    var buf: [64]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    return std.hash.Wyhash.hash(0, conn.getPeerAddressString(fba.allocator()));
}
