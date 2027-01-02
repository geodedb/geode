// Audit 2026-12-22, round 5, I1: a node whose log is whole got one append past
// its end from a new leader, which then died for good. After 30 s of silence it
// took its log for lost, drew a join number and refused a candidate that had
// everything: two of three nodes were healthy and elected nobody.
//
// Three real Raft nodes with their membership exchange geode frames through
// `encodeRaftFrame`, `decodeRaftFrame` and `handleFrame`, as over QUIC.
//
// CANARY: REQ=REQ-AUDIT-R5-LOG-GAP; FEATURE="DistributedCluster"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_raft_log_gap.zig; OWNER=distributed; UPDATED=2026-12-23

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const logging = @import("logging");

const raft_consensus = geode.distributed.raft_consensus;
const raft_membership = geode.distributed.raft_membership;
const Membership = raft_membership.Membership;
const RaftNode = raft_consensus.RaftNode;
const Transport = raft_consensus.Transport;
const Peer = raft_consensus.Peer;
const Message = raft_consensus.Message;

const io = std.Io.Threaded.global_single_threaded.io();
const MAX_ROUNDS: usize = 4000;

fn quiet() void {
    logging.init(.{ .level = .fatal });
    logging.setLevel(.fatal);
}

fn sleepMs(ms: u64) void {
    io.sleep(.fromNanoseconds(ms * std.time.ns_per_ms), .awake) catch {};
}

fn peersOf(comptime id: u64) [2]Peer {
    var out: [2]Peer = undefined;
    var n: usize = 0;
    inline for (1..4) |j| if (j != id) {
        out[n] = .{ .id = j, .endpoint = "127.0.0.1", .port = 22790 + j, .last_contact = 0 };
        n += 1;
    };
    return out;
}

const Net = struct {
    const Frame = struct { to: u64, bytes: []u8 };

    a: std.mem.Allocator,
    peers: [3][2]Peer = .{ peersOf(1), peersOf(2), peersOf(3) },
    nodes: [3]*RaftNode = undefined,
    members: [3]Membership = undefined,
    transports: [3]Transport = undefined,
    queue: std.ArrayList(Frame) = .empty,
    cut: [4]bool = .{false} ** 4,
    /// Node 2 is gone once node 3 has got an append past its end from it.
    lose_2_at_gap: bool = false,

    fn send(t: *Transport, peer: Peer, from: u64, term: u64, msg: Message) anyerror!void {
        const self: *Net = @ptrCast(@alignCast(t.send_override_ctx orelse return error.MissingCtx));
        raft_membership.setCurrent(&self.members[from - 1]);
        defer raft_membership.setCurrent(null);
        const bytes = try raft_consensus.encodeRaftFrame(self.a, from, term, msg);
        errdefer self.a.free(bytes);
        try self.queue.append(self.a, .{ .to = peer.id, .bytes = bytes });
    }

    fn deliver(self: *Net) !void {
        var i: usize = 0;
        while (i < self.queue.items.len) : (i += 1) {
            const f = self.queue.items[i];
            defer self.a.free(f.bytes);
            var frame = try raft_consensus.decodeRaftFrame(self.a, f.bytes);
            defer frame.deinit(self.a);
            if (self.cut[frame.from] or self.cut[f.to]) continue;
            const node = self.nodes[f.to - 1];
            const gap = f.to == 3 and frame.from == 2 and frame.body == .append_entries and
                frame.body.append_entries.prev_log_index > lastIndex(node);
            node.notePeerCommandVersion(frame.from, frame.command_version);
            try node.handleFrame(frame.from, frame.says, frame.body);
            if (gap and self.lose_2_at_gap) self.cut[2] = true;
        }
        self.queue.clearRetainingCapacity();
    }

    fn round(self: *Net) !void {
        for (self.nodes, 1..) |n, id| if (!self.cut[id]) try n.tick();
        try self.deliver();
    }

    fn start(self: *Net) !void {
        quiet();
        for (0..3) |i| {
            self.transports[i] = Transport.init(self.a);
            self.transports[i].send_override = send;
            self.transports[i].send_override_ctx = @ptrCast(self);
            self.members[i] = try Membership.load(self.a, i + 1, null);
            self.nodes[i] = try RaftNode.init(self.a, i + 1, &self.peers[i], 250);
            self.nodes[i].membership = &self.members[i];
            self.nodes[i].setTransport(&self.transports[i]);
        }
    }

    fn leads(self: *Net, id: u64) !void {
        for (0..MAX_ROUNDS) |_| {
            if (self.nodes[id - 1].role() == .leader) return;
            try self.round();
        }
        return error.NoLeader;
    }

    /// `n` writes of the leader `id`, applied by it and by `also`.
    fn commit(self: *Net, id: u64, also: u64, n: usize) !void {
        var last: u64 = 0;
        for (0..n) |_| last = try self.nodes[id - 1].proposeCommand(.{ .write = "x" });
        for (0..MAX_ROUNDS) |_| {
            if (self.nodes[id - 1].appliedIndex() >= last and self.nodes[also - 1].appliedIndex() >= last) return;
            try self.round();
        }
        return error.NotCommitted;
    }

    fn deinit(self: *Net) void {
        for (self.queue.items) |f| self.a.free(f.bytes);
        self.queue.deinit(self.a);
        for (0..3) |i| {
            self.nodes[i].deinit();
            self.a.destroy(self.nodes[i]);
            self.members[i].deinit();
            self.transports[i].deinit();
        }
    }
};

fn errorOf(n: *RaftNode) []const u8 {
    const at = n.pausedAt() orelse return "none";
    return at.error_name orelse "null";
}

fn lastIndex(n: *RaftNode) u64 {
    n.inner_mutex.lockUncancelable(io);
    defer n.inner_mutex.unlock(io);
    return n.inner.log.lastIndex();
}

test "I1: a node that heard one append past its end, and then nothing, still elects the node that has everything" {
    var net: Net = .{ .a = testing.allocator };
    try net.start();
    defer net.deinit();
    // Only node 1's clock runs until it leads.
    for (0..MAX_ROUNDS) |_| {
        if (net.nodes[0].role() == .leader) break;
        try net.nodes[0].tick();
        try net.deliver();
    }
    try net.commit(1, 3, 2);
    for (0..20) |_| try net.round();
    // Nodes 1 and 2 go on without node 3; then node 2 leads nodes 2 and 3, and
    // is lost for good after its first append to node 3.
    net.cut[3] = true;
    try net.commit(1, 2, 5);
    net.cut[1] = true;
    net.cut[3] = false;
    net.lose_2_at_gap = true;
    const had = lastIndex(net.nodes[2]);
    net.nodes[2].log_gap_limit_ms = 100;
    for (0..MAX_ROUNDS) |_| {
        if (net.cut[2]) break;
        try net.round();
    }
    try testing.expect(net.cut[2]);
    try testing.expectEqual(had, lastIndex(net.nodes[2]));
    for (0..15) |_| {
        sleepMs(10);
        try net.round();
    }
    // Node 1, which has every entry, comes back.
    net.cut[1] = false;
    try net.leads(1);
    try net.commit(1, 3, 1);
    try testing.expectEqual(@as(u64, 0), net.members[2].says().join);
    try testing.expectEqualStrings("none", errorOf(net.nodes[2]));
}

const One = struct {
    peers: [2]Peer = peersOf(3),
    m: Membership,
    node: *RaftNode = undefined,

    fn start(self: *One) !void {
        quiet();
        self.m.state.cluster = 7;
        self.node = try RaftNode.init(testing.allocator, 3, &self.peers, 250);
        self.node.membership = &self.m;
        var entries = [_]raft_consensus.LogEntry{.{ .index = 1, .term = 1, .command = .{ .write = "x" }, .timestamp = 0, .client_id = null, .serial_number = null }};
        try self.append(1, 0, &entries);
        // It has its log now, and was admitted.
        self.m.state.join = 0;
    }

    fn append(self: *One, term: u64, prev: u64, entries: []raft_consensus.LogEntry) !void {
        try self.node.handleFrame(1, .{ .cluster = 7 }, .{ .append_entries = .{ .term = term, .leader_id = 1, .prev_log_index = prev, .prev_log_term = if (prev == 0) 0 else 1, .entries = entries, .leader_commit = 1 } });
    }

    fn deinit(self: *One) void {
        self.node.deinit();
        testing.allocator.destroy(self.node);
        self.m.deinit();
    }
};

test "I1: only appends past the end that go on for the whole time, from one leader, mean a lost log" {
    var one: One = .{ .m = try Membership.load(testing.allocator, 3, null) };
    try one.start();
    defer one.deinit();
    const node = one.node;
    node.log_gap_limit_ms = 300;

    // Two of them with a pause between, whatever ended it.
    try one.append(1, 9, &.{});
    sleepMs(350);
    try one.append(1, 9, &.{});
    try testing.expectEqualStrings("none", errorOf(node));
    // Another leader begins anew.
    sleepMs(50);
    try one.append(2, 9, &.{});
    const second = node.log_gap_since_ms.load(.acquire);
    try testing.expect(second != 0);
    try testing.expectEqualStrings("none", errorOf(node));
    // An earlier leader's late frame says nothing.
    try one.append(1, 0, &.{});
    try testing.expectEqual(second, node.log_gap_since_ms.load(.acquire));
    // An election timeout ends it.
    for (0..200) |_| try node.tick();
    try testing.expectEqual(@as(i64, 0), node.log_gap_since_ms.load(.acquire));
    try testing.expectEqual(@as(u64, 0), one.m.says().join);

    // A leader that goes on: what it counts on is gone.
    const term = node.currentTerm() + 1;
    const from = std.Io.Clock.awake.now(io);
    while (one.m.says().join == 0) : (sleepMs(5)) {
        try one.append(term, 9, &.{});
        try node.tick();
        if (from.durationTo(std.Io.Clock.awake.now(io)).nanoseconds > 20 * std.time.ns_per_s) return error.NeverFoundOut;
    }
    try testing.expect(from.durationTo(std.Io.Clock.awake.now(io)).nanoseconds > 290 * std.time.ns_per_ms);
    try testing.expectEqualStrings("RaftLogLost", errorOf(node));
    // The appends reach the log again.
    try one.append(term, 1, &.{});
    try testing.expectEqualStrings("RaftNotAdmitted", errorOf(node));
}
