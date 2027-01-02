// Audit 2026-12-22, found by the membership simulation of round 4: a node whose
// log's end a leader replaced by fewer entries kept the old last index. There
// is no entry at that index, so its last term read as 0 and it voted for a
// candidate that lacks a committed entry; the entry was then replaced.
//
// The real node over FileStorage and in memory; the test is the other two nodes.
//
// CANARY: REQ=REQ-AUDIT-R3-LOG-END; FEATURE="DistributedCluster"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_raft_log_end.zig; OWNER=distributed; UPDATED=2026-12-23

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const logging = @import("logging");
const test_scratch = @import("test_scratch.zig");

const raft_consensus = geode.distributed.raft_consensus;
const RaftNode = raft_consensus.RaftNode;
const LogEntry = raft_consensus.LogEntry;
const Message = raft_consensus.Message;

fn entry(term: u64, index: u64) LogEntry {
    return .{ .term = term, .index = index, .command = .{ .write = "x" }, .timestamp = 0, .client_id = null, .serial_number = null };
}

var votes: std.ArrayList(bool) = .empty;

fn send(_: *raft_consensus.Transport, _: raft_consensus.Peer, _: u64, _: u64, msg: Message) anyerror!void {
    if (msg == .request_vote_response) try votes.append(testing.allocator, msg.request_vote_response.vote_granted);
}

fn check(node: *RaftNode) !void {
    votes = .empty;
    defer votes.deinit(testing.allocator);
    var transport = raft_consensus.Transport.init(testing.allocator);
    defer transport.deinit();
    transport.send_override = send;
    node.setTransport(&transport);

    // Node 2 leads term 1 and fails with entries 2 to 5 on this node only.
    var first = [_]LogEntry{ entry(1, 1), entry(1, 2), entry(1, 3), entry(1, 4), entry(1, 5) };
    try node.handleMessage(2, .{ .append_entries = .{ .term = 1, .leader_id = 2, .prev_log_index = 0, .prev_log_term = 0, .entries = &first, .leader_commit = 1 } });
    // Node 3 leads term 2 and commits entry 2 with this node.
    var second = [_]LogEntry{entry(2, 2)};
    try node.handleMessage(3, .{ .append_entries = .{ .term = 2, .leader_id = 3, .prev_log_index = 1, .prev_log_term = 1, .entries = &second, .leader_commit = 2 } });
    try testing.expectEqual(@as(u64, 2), node.appliedIndex());
    try testing.expectEqual(@as(u64, 2), node.inner.log.lastIndex());
    try testing.expectEqual(@as(u64, 2), node.inner.log.lastTerm());

    // Node 2 comes back without entry 2 of term 2, and asks for votes. The
    // clock runs first: a node that hears its leader answers no.
    for (0..100) |_| try node.tick();
    votes.clearRetainingCapacity();
    const term = node.currentTerm() + 1;
    try node.handleMessage(2, .{ .request_vote = .{ .term = term, .candidate_id = 2, .last_log_index = 5, .last_log_term = 1, .pre_vote = false } });
    try testing.expectEqualSlices(bool, &.{false}, votes.items);
}

fn peers() [2]raft_consensus.Peer {
    var out: [2]raft_consensus.Peer = undefined;
    for (&out, 2..) |*p, id| p.* = .{ .id = id, .endpoint = "127.0.0.1", .port = 1, .last_contact = 0 };
    return out;
}

test "a node whose log's end was replaced by fewer entries gives no vote to a candidate without a committed one" {
    logging.init(.{ .level = .fatal });
    logging.setLevel(.fatal);
    var ps = peers();
    {
        const node = try RaftNode.init(testing.allocator, 1, &ps, 250);
        defer {
            node.deinit();
            testing.allocator.destroy(node);
        }
        try check(node);
    }
    var scratch = try test_scratch.ScratchDir.create("audit-raft-log-end");
    defer scratch.remove();
    const node = try RaftNode.initWithStorageDirKey(testing.allocator, 1, &ps, 250, scratch.path(), null);
    defer {
        node.deinit();
        testing.allocator.destroy(node);
    }
    try check(node);
}

// Round 5, M1: `drainReady` syncs a received snapshot without `inner_mutex`, so
// another frame can install the next one meanwhile.
test "a snapshot installed while the one before it is made durable leaves the log's end where it is" {
    const raft_lib = geode.distributed.raft;
    const a = testing.allocator;
    const S = struct {
        fn install(index: u64) raft_lib.Message {
            var sum: [32]u8 = undefined;
            std.crypto.hash.Blake3.hash("snap", &sum, .{});
            return .{ .install_snapshot = .{ .term = 5, .leader_id = 2, .last_included_index = index, .last_included_term = 5, .offset = 0, .data = "snap", .done = true, .checksum = sum, .config = .{ .voters = &.{ 1, 2, 3 }, .voters_outgoing = &.{}, .is_joint = false } } };
        }
    };
    var disk = raft_lib.InMemoryStorage.init(a);
    defer disk.deinit();
    var raft = try raft_lib.RaftNode.init(a, .{ .id = 1, .peers = &.{ 2, 3 }, .election_tick = 10, .heartbeat_tick = 2, .rng_seed = 1 }, disk.storage());
    defer raft.deinit();
    try raft.step(2, S.install(10));
    _ = try raft.ready();
    try raft.step(2, S.install(20));
    try raft.advancePersist();
    try RaftNode.advanceInner(&raft);
    try testing.expectEqual(@as(u64, 20), raft.log.lastIndex());
    try testing.expectEqual(@as(u64, 5), raft.log.lastTerm());
    // Node 3 has nothing.
    try raft.step(3, .{ .request_vote = .{ .term = 6, .candidate_id = 3, .last_log_index = 1, .last_log_term = 1, .pre_vote = false } });
    const ready = try raft.ready();
    for (ready.messages) |m| if (m.msg == .request_vote_response) try testing.expect(!m.msg.request_vote_response.vote_granted);
    try raft.advancePersist();
    try RaftNode.advanceInner(&raft);
}
