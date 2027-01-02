// Audit 2026-12-22, ST-1c: the command version gate. A leader proposes a
// command of a newer version only once every configured peer has advertised
// that version, and a node that finds a newer one in its log pauses there
// rather than skip it.
//
// CANARY: REQ=REQ-AUDIT-ST1C-COMMAND-VERSION; FEATURE="DistributedCluster"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_raft_version_gate.zig; OWNER=distributed; UPDATED=2026-12-22

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const logging = @import("logging");
const protobuf = @import("protobuf");
const raft_schema = @import("raft_schema");
const test_scratch = @import("test_scratch.zig");

const raft_consensus = geode.distributed.raft_consensus;
const raft_lib = geode.distributed.raft;
const RaftNode = raft_consensus.RaftNode;
const Peer = raft_consensus.Peer;

var g_applied: usize = 0;

fn apply(allocator: std.mem.Allocator, cmd: raft_consensus.Command, _: u64) anyerror![]u8 {
    if (cmd == .write) g_applied += 1;
    return allocator.alloc(u8, 0);
}

fn start(peers: []Peer) !*RaftNode {
    logging.init(.{ .level = .fatal });
    logging.setLevel(.fatal);
    g_applied = 0;
    const node = try RaftNode.initWithStorageDir(testing.allocator, 1, peers, 1_000, null);
    node.apply_callback = apply;
    node.snapshot_policy = raft_consensus.SnapshotPolicy.disabled;
    return node;
}

fn stop(node: *RaftNode) void {
    node.deinit();
    testing.allocator.destroy(node);
}

test "ST-1c: a leader proposes a newer command only when every configured peer understands it" {
    const a = testing.allocator;
    var peers = [_]Peer{
        .{ .id = 2, .endpoint = "127.0.0.1", .port = 1, .last_contact = 0 },
        .{ .id = 3, .endpoint = "127.0.0.1", .port = 1, .last_contact = 0 },
    };
    const node = try start(&peers);
    defer stop(node);
    // Elected by peer 2: a pre-vote, then the vote.
    for (0..100_000) |_| {
        if (node.role() == .leader) break;
        try node.tick();
        node.stepInner(2, .{ .request_vote_response = .{ .term = node.currentTerm(), .vote_granted = true, .pre_vote = true } }) catch {};
        node.stepInner(2, .{ .request_vote_response = .{ .term = node.currentTerm(), .vote_granted = true, .pre_vote = false } }) catch {};
    }
    try testing.expectEqual(raft_consensus.State.leader, node.role());

    // This build's own formats need nobody's word.
    const today = try raft_consensus.serializeCommand(a, .{ .write = "x" });
    defer a.free(today);
    _ = try node.proposeSerialized(today);

    node.command_version = 2;
    const newer = try raft_consensus.versionedCommand(a, 2, today);
    defer a.free(newer);
    const Step = struct { from: u64, version: u32, allowed: bool };
    for ([_]Step{
        .{ .from = 9, .version = 2, .allowed = false }, // not a member
        .{ .from = 2, .version = 2, .allowed = false }, // 3 has not been heard from
        .{ .from = 3, .version = 0, .allowed = false }, // older than the field
        .{ .from = 3, .version = 2, .allowed = true },
        .{ .from = 2, .version = 1, .allowed = false }, // downgraded
    }) |s| {
        node.notePeerCommandVersion(s.from, s.version);
        if (s.allowed) {
            _ = try node.proposeSerialized(newer);
        } else try testing.expectError(error.ClusterCommandVersionTooOld, node.proposeSerialized(newer));
    }
}

test "ST-1c: a node that finds a newer command in its log pauses at it, and applies it once upgraded" {
    const a = testing.allocator;
    var peers = [_]Peer{.{ .id = 2, .endpoint = "127.0.0.1", .port = 1, .last_contact = 0 }};
    const node = try start(&peers);
    defer stop(node);
    const too_new = raft_consensus.COMMAND_VERSION + 1;
    const plain = try raft_consensus.serializeCommand(a, .{ .write = "x" });
    defer a.free(plain);
    const newer = try raft_consensus.versionedCommand(a, too_new, plain);
    defer a.free(newer);
    const entries = [_]raft_lib.Entry{
        .{ .index = 1, .term = 1, .kind = .normal, .data = plain },
        .{ .index = 2, .term = 1, .kind = .normal, .data = newer },
        .{ .index = 3, .term = 1, .kind = .normal, .data = plain },
    };
    try node.stepInner(2, .{ .append_entries = .{ .term = 1, .leader_id = 2, .prev_log_index = 0, .prev_log_term = 0, .entries = &entries, .leader_commit = 3 } });
    try testing.expectEqual(@as(usize, 1), g_applied);
    try testing.expectEqualStrings("RaftCommandTooNew", node.pausedAt().?.error_name.?);
    try testing.expectEqual(@as(?u64, 2), node.pausedAt().?.entry_index);

    node.command_version = too_new;
    for (0..200) |_| try node.tick();
    try testing.expectEqual(@as(usize, 3), g_applied);
    try testing.expect(node.pausedAt() == null);
}

test "ST-1c: a frame advertises the version, and a node older than the field reads the frame" {
    const a = testing.allocator;
    const bytes = try raft_consensus.encodeRaftFrame(a, 2, 7, .{ .request_vote_response = .{ .term = 7, .vote_granted = true, .voter_id = 2 } });
    defer a.free(bytes);
    const frame = try raft_consensus.decodeRaftFrame(a, bytes);
    defer frame.deinit(a);
    try testing.expectEqual(raft_consensus.COMMAND_VERSION, frame.command_version);

    // The envelope as it was before the field.
    const Old = struct {
        term: u64 = 0,
        from: u64 = 0,
        nonce: u64 = 0,
        auth_token: []const u8 = "",
        message: ?raft_schema.RaftMessage = null,

        pub const _desc_table = .{
            .term = protobuf.fd(12, .{ .scalar = .uint64 }),
            .from = protobuf.fd(13, .{ .scalar = .uint64 }),
            .nonce = protobuf.fd(10, .{ .scalar = .uint64 }),
            .auth_token = protobuf.fd(11, .{ .scalar = .string }),
            .message = protobuf.fd(null, .{ .oneof = raft_schema.RaftMessage }),
        };
    };
    var reader: std.Io.Reader = .fixed(bytes);
    var old = try protobuf.decode(Old, &reader, a);
    defer protobuf.deinit(a, &old);
    try testing.expectEqual(@as(u64, 7), old.term);
    try testing.expect(old.message.?.request_vote_response.vote_granted);

    // And a frame without it says 0: the oldest.
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    try protobuf.encode(&aw.writer, a, old);
    const from_old = try raft_consensus.decodeRaftFrame(a, aw.written());
    defer from_old.deinit(a);
    try testing.expectEqual(@as(u32, 0), from_old.command_version);
    try testing.expectEqual(@as(u64, 0), from_old.incarnation);
    try testing.expectEqual(@as(u64, 0), from_old.store_base);
}

test "R2: the newer fields of a frame leave the version gate as it was, both ways with a node older than they are" {
    const a = testing.allocator;
    // The envelope of the build that brought the gate: version, nothing newer.
    const Gated = struct {
        term: u64 = 0,
        from: u64 = 0,
        nonce: u64 = 0,
        auth_token: []const u8 = "",
        command_version: u32 = 0,
        message: ?raft_schema.RaftMessage = null,

        pub const _desc_table = .{
            .term = protobuf.fd(12, .{ .scalar = .uint64 }),
            .from = protobuf.fd(13, .{ .scalar = .uint64 }),
            .nonce = protobuf.fd(10, .{ .scalar = .uint64 }),
            .auth_token = protobuf.fd(11, .{ .scalar = .string }),
            .command_version = protobuf.fd(14, .{ .scalar = .uint32 }),
            .message = protobuf.fd(null, .{ .oneof = raft_schema.RaftMessage }),
        };
    };
    const bytes = try raft_consensus.encodeRaftFrame(a, 2, 7, .{ .request_vote_response = .{ .term = 7, .vote_granted = true, .voter_id = 2 } });
    defer a.free(bytes);
    var reader: std.Io.Reader = .fixed(bytes);
    var old = try protobuf.decode(Gated, &reader, a);
    defer protobuf.deinit(a, &old);
    try testing.expectEqual(raft_consensus.COMMAND_VERSION, old.command_version);
    try testing.expectEqual(@as(u64, 7), old.term);
    try testing.expect(old.message.?.request_vote_response.vote_granted);

    // What that build sends still counts, at the version it says.
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    old.command_version = 2;
    try protobuf.encode(&aw.writer, a, old);
    const frame = try raft_consensus.decodeRaftFrame(a, aw.written());
    defer frame.deinit(a);
    try testing.expectEqual(@as(u64, 0), frame.incarnation);
    try testing.expectEqual(@as(u64, 0), frame.store_base);
    var peers = [_]Peer{.{ .id = 2, .endpoint = "127.0.0.1", .port = 1, .last_contact = 0 }};
    const node = try start(&peers);
    defer stop(node);
    node.command_version = 3;
    node.notePeerCommandVersion(frame.from, frame.command_version);
    try testing.expectEqual(@as(u32, 2), node.clusterCommandVersion());
}

// CANARY: REQ=REQ-AUDIT-R2-PEER-VERSIONS; FEATURE="DistributedCluster"; ASPECT=PeerVersionsPersisted; STATUS=TESTED; TEST=tests/test_audit_raft_version_gate.zig; OWNER=distributed; UPDATED=2026-12-22
test "R2: a node remembers across a restart what version each peer last advertised, also a lower one" {
    const a = testing.allocator;
    logging.init(.{ .level = .fatal });
    logging.setLevel(.fatal);
    var scratch = try test_scratch.ScratchDir.create("audit-raft-peer-versions");
    defer scratch.remove();
    const dir = try std.fmt.allocPrint(a, "{s}/raft", .{scratch.path()});
    defer a.free(dir);
    const Step = struct { port3: u16 = 7003, before: u32, notes: []const [2]u32 = &.{}, after: u32 };
    for ([_]Step{
        .{ .before = 1, .notes = &.{ .{ 2, 3 }, .{ 3, 3 } }, .after = 3 },
        // Nobody was heard since the restart.
        .{ .before = 3, .notes = &.{.{ 3, 2 }}, .after = 2 },
        .{ .before = 2, .after = 2 },
        // Another node took id 3's place.
        .{ .port3 = 7004, .before = 1, .after = 1 },
        .{ .before = 2, .notes = &.{.{ 2, 0 }}, .after = 1 },
        .{ .before = 1, .notes = &.{.{ 2, 3 }}, .after = 2 },
        .{ .before = 2, .after = 2 },
    }) |s| {
        var peers = [_]Peer{
            .{ .id = 2, .endpoint = "127.0.0.1", .port = 7002, .last_contact = 0 },
            .{ .id = 3, .endpoint = "127.0.0.1", .port = s.port3, .last_contact = 0 },
        };
        const node = try RaftNode.initWithStorageDir(a, 1, &peers, 1_000, dir);
        defer stop(node);
        node.command_version = 3;
        try testing.expectEqual(s.before, node.clusterCommandVersion());
        for (s.notes) |n| node.notePeerCommandVersion(n[0], n[1]);
        try testing.expectEqual(s.after, node.clusterCommandVersion());
    }
    // A record that cannot be read counts for nothing.
    const path = try std.fmt.allocPrint(a, "{s}/peer_versions", .{dir});
    defer a.free(path);
    const io = std.Io.Threaded.global_single_threaded.io();
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "geode-raft-peer-versions 1\n2 3 127.0.0.1:7002\n" });
    var peers = [_]Peer{.{ .id = 2, .endpoint = "127.0.0.1", .port = 7002, .last_contact = 0 }};
    const node = try RaftNode.initWithStorageDir(a, 1, &peers, 1_000, dir);
    defer stop(node);
    node.command_version = 3;
    try testing.expectEqual(@as(u32, 1), node.clusterCommandVersion());
}
