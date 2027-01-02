// Audit 2026-12-22, second review: a Raft log belongs to the store it began
// on. A node with another store takes no entry of it, gives no vote, says so,
// and is freed by a snapshot. A snapshot with catalogs is not sent to a build
// that cannot restore it. A copied log without its hard state gives no second
// vote in its last term.
//
// Three real Raft nodes exchange geode frames through `encodeRaftFrame`,
// `decodeRaftFrame` and `handleMessage`, as over QUIC.
//
// CANARY: REQ=REQ-AUDIT-R2-STORE-BASE; FEATURE="DistributedCluster"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_raft_store_base.zig; OWNER=distributed; UPDATED=2026-12-22

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const logging = @import("logging");
const test_scratch = @import("test_scratch.zig");

const raft_consensus = geode.distributed.raft_consensus;
const raft_store_base = geode.distributed.raft_store_base;
const graph_store = geode.graph_store;
const RaftNode = raft_consensus.RaftNode;
const Transport = raft_consensus.Transport;
const Peer = raft_consensus.Peer;
const Message = raft_consensus.Message;

const io = std.Io.Threaded.global_single_threaded.io();
const MAX_ROUNDS: usize = 4000;
const A_STORE: u64 = 0xabcdef;

fn quiet() void {
    logging.init(.{ .level = .fatal });
    logging.setLevel(.fatal);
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
    /// What each node's frames say; its own check uses the same.
    bases: [3]u64,
    peers: [3][2]Peer = .{ peersOf(1), peersOf(2), peersOf(3) },
    nodes: [3]*RaftNode = undefined,
    transports: [3]Transport = undefined,
    queue: std.ArrayList(Frame) = .empty,
    cut: [4]bool = .{false} ** 4,
    chunks_to_3: usize = 0,
    votes_from_3: usize = 0,

    fn send(t: *Transport, peer: Peer, from: u64, term: u64, msg: Message) anyerror!void {
        const self: *Net = @ptrCast(@alignCast(t.send_override_ctx orelse return error.MissingCtx));
        raft_store_base.setCurrent(self.bases[from - 1]);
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
            if (f.to == 3 and frame.body == .install_snapshot) self.chunks_to_3 += 1;
            if (frame.from == 3 and frame.body == .request_vote_response and frame.body.request_vote_response.vote_granted) self.votes_from_3 += 1;
            const node = self.nodes[f.to - 1];
            node.notePeerStoreBase(frame.from, frame.store_base);
            node.notePeerCommandVersion(frame.from, frame.command_version);
            try node.handleMessage(frame.from, frame.body);
        }
        self.queue.clearRetainingCapacity();
    }

    fn round(self: *Net) !void {
        for (self.nodes, 1..) |n, id| if (!self.cut[id]) try n.tick();
        try self.deliver();
    }

    fn rounds(self: *Net, n: usize) !void {
        for (0..n) |_| try self.round();
    }

    fn start(self: *Net) !void {
        quiet();
        for (0..3) |i| {
            self.transports[i] = Transport.init(self.a);
            self.transports[i].send_override = send;
            self.transports[i].send_override_ctx = @ptrCast(self);
            self.nodes[i] = try RaftNode.init(self.a, i + 1, &self.peers[i], 250);
            self.nodes[i].store_base = self.bases[i];
            self.nodes[i].setTransport(&self.transports[i]);
        }
    }

    /// Node 1 leads: only its clock runs until then.
    fn elect(self: *Net) !void {
        for (0..MAX_ROUNDS) |_| {
            if (self.nodes[0].role() == .leader) return;
            try self.nodes[0].tick();
            try self.deliver();
        }
        return error.NoLeader;
    }

    fn commit(self: *Net, n: usize) !u64 {
        var last: u64 = 0;
        for (0..n) |_| last = try self.nodes[0].proposeCommand(.{ .write = "x" });
        for (0..MAX_ROUNDS) |_| {
            if (self.nodes[0].appliedIndex() >= last and self.nodes[1].appliedIndex() >= last) return last;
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
            self.transports[i].deinit();
        }
        raft_store_base.setCurrent(raft_store_base.unsaid);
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

test "R2: a node whose store is not the log's takes no entry and gives no vote, and says why" {
    var net: Net = .{ .a = testing.allocator, .bases = .{ A_STORE, A_STORE, raft_store_base.empty } };
    try net.start();
    defer net.deinit();
    try net.elect();
    _ = try net.commit(3);
    try net.rounds(50);
    try testing.expectEqualStrings("RaftStoreNotThisLog", errorOf(net.nodes[2]));
    try testing.expectEqualStrings("none", errorOf(net.nodes[0]));
    try testing.expectEqualStrings("none", errorOf(net.nodes[1]));
    try testing.expectEqual(@as(u64, 0), lastIndex(net.nodes[2]));
    try testing.expectEqual(@as(u64, 0), net.nodes[2].appliedIndex());

    // Without the leader, node 2 and the new node are a majority, but node 3
    // may once have acknowledged an entry that node 2 has not seen.
    net.cut[1] = true;
    try net.rounds(300);
    try testing.expectEqual(@as(usize, 0), net.votes_from_3);
    try testing.expect(net.nodes[1].role() != .leader);
    try testing.expect(net.nodes[2].role() != .leader);
}

test "R2: a cluster with an older node, or upgraded with its log in place, takes entries as before" {
    const Case = struct { leader: u64, own: u64, refused: bool };
    for ([_]Case{
        .{ .leader = raft_store_base.unsaid, .own = A_STORE, .refused = false }, // an older leader
        .{ .leader = A_STORE, .own = raft_store_base.unknown, .refused = false }, // upgraded here
        .{ .leader = A_STORE, .own = raft_store_base.unsaid, .refused = false }, // in memory here
        .{ .leader = raft_store_base.unknown, .own = raft_store_base.empty, .refused = true }, // new here
    }) |case| {
        var net: Net = .{ .a = testing.allocator, .bases = .{ case.leader, case.leader, case.own } };
        try net.start();
        defer net.deinit();
        try net.elect();
        const last = try net.commit(2);
        try net.rounds(20);
        try testing.expectEqual(if (case.refused) 0 else last, net.nodes[2].appliedIndex());
        try testing.expectEqualStrings(if (case.refused) "RaftStoreNotThisLog" else "none", errorOf(net.nodes[2]));
    }
    // A node that took entries from an older leader goes on when that one is
    // upgraded and cannot tell what its log began with.
    var net: Net = .{ .a = testing.allocator, .bases = .{ raft_store_base.unsaid, raft_store_base.unsaid, raft_store_base.empty } };
    try net.start();
    defer net.deinit();
    try net.elect();
    _ = try net.commit(2);
    net.bases[0] = raft_store_base.unknown;
    const last = try net.commit(2);
    try net.rounds(20);
    try testing.expectEqual(last, net.nodes[2].appliedIndex());
    try testing.expectEqualStrings("none", errorOf(net.nodes[2]));
}

test "R2: a snapshot replaces the store a node was refused for; one with catalogs is not sent to a build that cannot restore it" {
    const a = testing.allocator;
    var net: Net = .{ .a = a, .bases = .{ A_STORE, A_STORE, raft_store_base.unsaid } };
    try net.start();
    defer net.deinit();
    net.cut[3] = true;
    try net.elect();
    const last = try net.commit(5);
    {
        const leader = net.nodes[0];
        leader.inner_mutex.lockUncancelable(io);
        defer leader.inner_mutex.unlock(io);
        try leader.inner.reportSnapshot("GRS4 and what follows");
    }
    // Node 3's frames say no base: an older build.
    net.cut[3] = false;
    net.nodes[0].notePeerStoreBase(3, raft_store_base.unsaid);
    try net.rounds(400);
    try testing.expectEqual(@as(usize, 0), net.chunks_to_3);
    try testing.expectEqual(@as(u64, 0), net.nodes[2].appliedIndex());

    // The same node upgraded, its store empty.
    net.bases[2] = raft_store_base.empty;
    net.nodes[2].store_base = raft_store_base.empty;
    for (0..MAX_ROUNDS) |_| {
        if (net.nodes[2].appliedIndex() >= last) break;
        try net.round();
    }
    try testing.expect(net.chunks_to_3 > 0);
    const after = try net.commit(2);
    try net.rounds(20);
    try testing.expectEqual(after, net.nodes[2].appliedIndex());
    try testing.expectEqualStrings("none", errorOf(net.nodes[2]));
}

test "R2: a node that lost entries the leader counts on says so" {
    var peers = peersOf(3);
    quiet();
    const node = try RaftNode.init(testing.allocator, 3, &peers, 250);
    defer {
        node.deinit();
        testing.allocator.destroy(node);
    }
    const past: Message = .{ .append_entries = .{ .term = 1, .leader_id = 1, .prev_log_index = 9, .prev_log_term = 1, .entries = &.{}, .leader_commit = 9 } };
    try node.handleMessage(1, past);
    try testing.expectEqualStrings("none", errorOf(node)); // it may be catching up
    node.log_gap_limit_ms = -1;
    try node.handleMessage(1, past);
    try testing.expectEqualStrings("RaftLogLost", errorOf(node));
    try node.handleMessage(1, .{ .append_entries = .{ .term = 1, .leader_id = 1, .prev_log_index = 0, .prev_log_term = 0, .entries = &.{}, .leader_commit = 0 } });
    try testing.expectEqualStrings("none", errorOf(node));
}

// CANARY: REQ=REQ-AUDIT-R2-REBUILD-NODE; FEATURE="DistributedCluster"; ASPECT=NoVoteInCopiedTerm; STATUS=TESTED; TEST=tests/test_audit_raft_store_base.zig; OWNER=distributed; UPDATED=2026-12-22
test "R2: a copied log without its hard state counts as a vote in its last term" {
    const a = testing.allocator;
    quiet();
    var scratch = try test_scratch.ScratchDir.create("audit-raft-copied-log");
    defer scratch.remove();
    const dir = try std.fmt.allocPrint(a, "{s}/raft", .{scratch.path()});
    defer a.free(dir);
    var peers = peersOf(3);
    {
        const node = try RaftNode.initWithStorageDir(a, 3, &peers, 250, dir);
        defer {
            node.deinit();
            a.destroy(node);
        }
        const cmd: raft_consensus.Command = .{ .write = "x" };
        var entries = [_]raft_consensus.LogEntry{.{ .index = 1, .term = 7, .command = cmd, .timestamp = 0, .client_id = null, .serial_number = null }};
        try node.handleMessage(1, .{ .append_entries = .{ .term = 7, .leader_id = 1, .prev_log_index = 0, .prev_log_term = 0, .entries = &entries, .leader_commit = 0 } });
        try testing.expectEqual(@as(u64, 1), lastIndex(node));
    }
    const hard_state = try std.fmt.allocPrint(a, "{s}/hard_state", .{dir});
    defer a.free(hard_state);
    try std.Io.Dir.cwd().deleteFile(io, hard_state);
    const node = try RaftNode.initWithStorageDir(a, 3, &peers, 250, dir);
    defer {
        node.deinit();
        a.destroy(node);
    }
    try testing.expectEqual(@as(u64, 7), node.currentTerm());
    try testing.expectEqual(@as(?u64, 3), node.inner.voted_for);
}

test "R2: what a store held is told from its content, kept with the log and with the store, and both must agree" {
    const a = testing.allocator;
    quiet();
    var scratch = try test_scratch.ScratchDir.create("audit-raft-store-base");
    defer scratch.remove();
    const dir = try std.fmt.allocPrint(a, "{s}/data", .{scratch.path()});
    defer a.free(dir);
    const raft_dir = try std.fmt.allocPrint(a, "{s}/raft", .{dir});
    defer a.free(raft_dir);
    try std.Io.Dir.cwd().createDirPath(io, raft_dir);
    const store = try graph_store.initGlobalStore(a, dir);
    defer graph_store.setDataDirOverride(a, null);
    defer {
        geode.execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
    }
    try store.loadFromFile();
    const adapter = graph_store.getGlobalAdapter().?;

    try testing.expectEqual(raft_store_base.empty, try raft_store_base.settle(a, dir, raft_dir, adapter, 0, null));
    _ = try store.createNodeWithGraph(&.{"N"}, graph_store.DEFAULT_GRAPH_NAME);
    const one = try raft_store_base.settle(a, dir, raft_dir, adapter, 0, null);
    try testing.expect(one > raft_store_base.empty);
    // The store changes with the log; the base stays.
    _ = try store.createNodeWithGraph(&.{"N"}, graph_store.DEFAULT_GRAPH_NAME);
    try testing.expectEqual(one, try raft_store_base.settle(a, dir, raft_dir, adapter, 5, null));
    try testing.expect(one != try raft_store_base.fingerprint(a, adapter));
    try store.createGraph("other");
    const two_graphs = try raft_store_base.fingerprint(a, adapter);
    try testing.expectEqual(two_graphs, try raft_store_base.fingerprint(a, adapter));

    // The log's directory beside another store.
    const kept = try std.fs.path.join(a, &.{ dir, raft_store_base.data_file });
    defer a.free(kept);
    try std.Io.Dir.cwd().deleteFile(io, kept);
    try testing.expectError(error.RaftStoreNotThisLog, raft_store_base.settle(a, dir, raft_dir, adapter, 5, null));
    // A log from before this build.
    const with_log = try std.fs.path.join(a, &.{ raft_dir, raft_store_base.raft_file });
    defer a.free(with_log);
    try std.Io.Dir.cwd().deleteFile(io, with_log);
    try testing.expectEqual(raft_store_base.unknown, try raft_store_base.settle(a, dir, raft_dir, adapter, 5, null));
    // A snapshot names its own.
    try testing.expectEqual(one, try raft_store_base.settle(a, dir, raft_dir, adapter, 5, one));
    try testing.expectEqual(one, try raft_store_base.settle(a, dir, raft_dir, adapter, 6, null));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = with_log, .data = "geode-raft-store-base 1\n5\ncrc 00000000\n" });
    try testing.expectError(error.RaftStoreBaseDamaged, raft_store_base.settle(a, dir, raft_dir, adapter, 6, null));
}

// CANARY: REQ=REQ-AUDIT-M1-STORE-MISMATCH-STATUS; FEATURE="DistributedCluster"; ASPECT=OnlyFromALeader; STATUS=TESTED; TEST=tests/test_audit_raft_store_base.zig; OWNER=distributed; UPDATED=2026-12-23
test "minor 1: a node calls its own store wrong only when a leader's log is refused, and not while it leads" {
    var net: Net = .{ .a = testing.allocator, .bases = .{ A_STORE, A_STORE, raft_store_base.empty } };
    try net.start();
    defer net.deinit();
    // The foreign node asks for votes first.
    for (0..600) |_| {
        try net.nodes[2].tick();
        try net.deliver();
    }
    try testing.expect(net.nodes[2].role() != .leader);
    try testing.expectEqualStrings("none", errorOf(net.nodes[0]));
    try testing.expectEqualStrings("none", errorOf(net.nodes[1]));

    // Node 2 refuses the log of a leader that forms a majority with node 3.
    const append: Message = .{ .append_entries = .{ .term = net.nodes[1].currentTerm() + 1, .leader_id = 3, .prev_log_index = 0, .prev_log_term = 0, .entries = &.{}, .leader_commit = 0 } };
    net.nodes[1].notePeerStoreBase(3, raft_store_base.empty);
    try net.nodes[1].handleMessage(3, append);
    try testing.expectEqualStrings("RaftStoreNotThisLog", errorOf(net.nodes[1]));
    for (0..MAX_ROUNDS) |_| {
        if (net.nodes[1].role() == .leader) break;
        try net.nodes[1].tick();
        try net.deliver();
    } else return error.NoLeader;
    try net.nodes[1].tick();
    try testing.expectEqualStrings("none", errorOf(net.nodes[1]));
}

fn newerSnapshot(a: std.mem.Allocator, _: u64, _: u64) anyerror![]u8 {
    return a.dupe(u8, "GRS4 of this build");
}

// CANARY: REQ=REQ-AUDIT-M4-OLD-SNAPSHOT; FEATURE="Raft Snapshot Persistence"; ASPECT=Renewed; STATUS=TESTED; TEST=tests/test_audit_raft_store_base.zig; OWNER=distributed; UPDATED=2026-12-23
test "minor 4: a node replaces a snapshot without catalogs once every node can restore the new kind" {
    var net: Net = .{ .a = testing.allocator, .bases = .{ A_STORE, A_STORE, A_STORE } };
    try net.start();
    defer net.deinit();
    net.cut[3] = true; // not heard yet: may be an older build
    try net.elect();
    const leader = net.nodes[0];
    leader.snapshot_create_callback = &newerSnapshot;
    leader.snapshot_policy = .{ .entries = 1_000_000, .bytes = 0 };
    leader.snapshot_outdated.store(true, .release);
    _ = try net.commit(3);
    try net.rounds(50);
    try testing.expectEqual(@as(u64, 0), leader.stats.snapshots_taken);
    net.cut[3] = false;
    for (0..MAX_ROUNDS) |_| {
        if (leader.stats.snapshots_taken > 0) break;
        try net.round();
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    try testing.expectEqual(@as(u64, 1), leader.stats.snapshots_taken);
    const kept = (try leader.localSnapshotData(testing.allocator)).?;
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("GRS4 of this build", kept);
    // Once: the policy decides from here on.
    _ = try net.commit(3);
    try net.rounds(50);
    try testing.expectEqual(@as(u64, 1), leader.stats.snapshots_taken);
}
