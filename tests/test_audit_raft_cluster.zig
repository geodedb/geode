// Audit 2026-12-22, round 1: Raft and cluster defects ST-1, ST-4, PR-7, PR-8.
//
// ST-1: an out-of-range enum byte in a replicated command aborted the
// process, before the frame's cluster token was looked at. A command that
// does not decode was also logged by a follower as a `.write` holding the
// original bytes, so its log differed from the leader's at that index and it
// applied an inert write where the leader skipped the entry and counted it.
//
// ST-4: a connection that presents a wrong cluster token, or never presents
// one, kept one of the listener's four connection workers.
//
// PR-7: a committed entry whose apply failed counted as applied.
// PR-8: a node that stopped applying still moved its applied index, took
// snapshots of a store missing those entries, and compacted the log that
// held them.
//
// CANARY: REQ=REQ-AUDIT-ST1-RAFT-DECODE; FEATURE="DistributedCluster"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_raft_cluster.zig; OWNER=distributed; UPDATED=2026-12-22

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const quic = @import("transport/quic");
const protobuf = @import("protobuf");
const raft_schema = @import("raft_schema");
const test_ports = @import("test_ports.zig");
const fx = @import("sonny738_r12_grpc_fixture.zig");

const raft_consensus = geode.distributed.raft_consensus;
const raft_lib = geode.distributed.raft;
const raft_apply = geode.distributed.raft_apply;
const graph_store = geode.graph_store;
const cluster_replication = geode.distributed.cluster_replication;
const ClusterCoordinator = geode.distributed.cluster.ClusterCoordinator;

const RaftNode = raft_consensus.RaftNode;
const Transport = raft_consensus.Transport;
const Peer = raft_consensus.Peer;
const Message = raft_consensus.Message;
const Command = raft_consensus.Command;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const io = std.Io.Threaded.global_single_threaded.io();
const token = "test-audit-raft-cluster-token"; // gitleaks:allow
const wrong_token = "test-audit-raft-cluster-wrong"; // gitleaks:allow

fn nowMs() i64 {
    return @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds, std.time.ns_per_ms));
}

fn sleepMs(ms: u64) void {
    io.sleep(.fromNanoseconds(ms * std.time.ns_per_ms), .awake) catch {};
}

fn setEnv(name: [*:0]const u8, value: [*:0]const u8) !void {
    if (setenv(name, value, 1) != 0) return error.SetEnvFailed;
}

fn peersOf(comptime id: u64) [1]Peer {
    return .{.{ .id = 3 - id, .endpoint = "127.0.0.1", .port = 1, .last_contact = 0 }};
}

fn appendOf(entries: []const raft_lib.Entry, commit: u64) raft_lib.Message {
    return .{ .append_entries = .{
        .term = 1,
        .leader_id = 2,
        .prev_log_index = entries[0].index - 1,
        .prev_log_term = if (entries[0].index == 1) 0 else 1,
        .entries = entries,
        .leader_commit = commit,
    } };
}

/// The bytes `node`'s storage holds at `index`. The caller frees them.
fn storedAt(node: *RaftNode, index: u64) ![]u8 {
    const s = switch (node.storage_backing) {
        inline else => |p| p.storage(),
    };
    const got = try s.entries(index, index + 1);
    defer raft_lib.freeEntries(testing.allocator, got);
    if (got.len != 1) return error.NoEntry;
    return testing.allocator.dupe(u8, got[0].data);
}

// ---------------------------------------------------------------------------
// ST-1
// ---------------------------------------------------------------------------

/// Two nodes exchanging real frames.
const FrameNet = struct {
    const Frame = struct { to: u64, bytes: []u8 };
    a: std.mem.Allocator,
    nodes: [2]*RaftNode = undefined,
    queue: std.ArrayList(Frame) = .empty,

    fn send(t: *Transport, peer: Peer, from: u64, term: u64, msg: Message) anyerror!void {
        const self: *FrameNet = @ptrCast(@alignCast(t.send_override_ctx orelse return error.MissingCtx));
        const bytes = try raft_consensus.encodeRaftFrame(self.a, from, term, msg);
        errdefer self.a.free(bytes);
        try self.queue.append(self.a, .{ .to = peer.id, .bytes = bytes });
    }

    fn deliver(self: *FrameNet) !void {
        var i: usize = 0;
        while (i < self.queue.items.len) : (i += 1) {
            const f = self.queue.items[i];
            var frame = try raft_consensus.decodeRaftFrame(self.a, f.bytes);
            defer frame.deinit(self.a);
            try self.nodes[f.to - 1].handleMessage(frame.from, frame.body);
        }
        for (self.queue.items) |f| self.a.free(f.bytes);
        self.queue.clearRetainingCapacity();
    }

    fn deinit(self: *FrameNet) void {
        for (self.queue.items) |f| self.a.free(f.bytes);
        self.queue.deinit(self.a);
    }
};

var g_applied_indexes: [64]u64 = undefined;
var g_applied_len: usize = 0;

fn recordApply(allocator: std.mem.Allocator, _: Command, raft_index: u64) anyerror![]u8 {
    g_applied_indexes[g_applied_len] = raft_index;
    g_applied_len += 1;
    return allocator.alloc(u8, 0);
}

test "ST-1: an entry that does not decode is logged byte for byte on leader and follower, applied on neither and counted on both" {
    const a = testing.allocator;
    try setEnv("GEODE_CLUSTER_TOKEN", token);
    defer _ = unsetenv("GEODE_CLUSTER_TOKEN");
    g_applied_len = 0;

    var net = FrameNet{ .a = a };
    defer net.deinit();
    var p1 = peersOf(1);
    var p2 = peersOf(2);
    var transports = [2]Transport{ Transport.init(a), Transport.init(a) };
    defer for (&transports) |*t| t.deinit();
    net.nodes[0] = try RaftNode.init(a, 1, &p1, 200);
    defer {
        net.nodes[0].deinit();
        a.destroy(net.nodes[0]);
    }
    net.nodes[1] = try RaftNode.init(a, 2, &p2, 200);
    defer {
        net.nodes[1].deinit();
        a.destroy(net.nodes[1]);
    }
    for (net.nodes, &transports) |n, *t| {
        t.send_override = FrameNet.send;
        t.send_override_ctx = @ptrCast(&net);
        n.setTransport(t);
        n.apply_callback = recordApply;
    }

    // A command of a build this one does not know, in node 1's log. Node 1
    // then leads and replicates it.
    const unknown = [_]u8{ 99, 1, 2, 3 };
    try net.nodes[0].stepInner(2, appendOf(&.{.{ .index = 1, .term = 1, .kind = .normal, .data = &unknown }}, 0));
    var r: usize = 0;
    while (net.nodes[1].appliedIndex() < 2 or net.nodes[0].appliedIndex() < 2) : (r += 1) {
        if (r > 20_000) return error.Timeout;
        // Only node 1 can win: the refusals of node 2's shorter log bring
        // node 2 to node 1's term.
        for (net.nodes) |n| try n.tick();
        try net.deliver();
    }
    try testing.expectEqual(raft_consensus.State.leader, net.nodes[0].role());

    for (net.nodes) |n| {
        const got = try storedAt(n, 1);
        defer a.free(got);
        try testing.expectEqualSlices(u8, &unknown, got);
    }
    // The leader's own no-op entry carries no bytes on either node.
    for (net.nodes) |n| {
        const got = try storedAt(n, 2);
        defer a.free(got);
        try testing.expectEqual(@as(usize, 0), got.len);
    }
    try testing.expectEqual(@as(usize, 0), g_applied_len);
    for (net.nodes) |n| {
        try testing.expectEqual(@as(u64, 1), n.stats.decode_errors);
        try testing.expect(!n.persistStalled());
    }
}

const every_command = [_]Command{
    .noop,
    .{ .write = "w" },
    .{ .graph_mutation = .{ .graph = "g", .mutation_type = .merge, .data = "d", .txn_id = 7 } },
    .{ .schema_change = .{ .operation = .drop_graph, .graph = "g", .schema = "s" } },
    .{ .config_change = .{ .change_type = .update_server, .server_id = 4, .server_endpoint = "h", .server_port = 9 } },
    .{ .snapshot_pointer = .{ .last_included_index = 1, .last_included_term = 2, .size_bytes = 3, .checksum = 4 } },
    .{ .txn_prepare = .{ .xid = 1, .shard_id = 2, .write_set = "ws", .metadata = "md" } },
    .{ .txn_decide = .{ .xid = 1, .commit = true } },
};

test "ST-1: a command of every type reaches a follower's log byte for byte" {
    const a = testing.allocator;
    try setEnv("GEODE_CLUSTER_TOKEN", token);
    defer _ = unsetenv("GEODE_CLUSTER_TOKEN");
    comptime std.debug.assert(every_command.len == @typeInfo(Command).@"union".fields.len);

    var peers = peersOf(1);
    const node = try RaftNode.init(a, 1, &peers, 200);
    defer {
        node.deinit();
        a.destroy(node);
    }
    var entries: [every_command.len]raft_consensus.LogEntry = undefined;
    for (every_command, 1.., &entries) |cmd, i, *e| e.* = .{ .term = 1, .index = i, .command = cmd, .timestamp = 0, .client_id = null, .serial_number = null };
    const bytes = try raft_consensus.encodeRaftFrame(a, 2, 1, .{ .append_entries = .{
        .term = 1,
        .leader_id = 2,
        .prev_log_index = 0,
        .prev_log_term = 0,
        .entries = &entries,
        .leader_commit = 0,
    } });
    defer a.free(bytes);
    var frame = try raft_consensus.decodeRaftFrame(a, bytes);
    defer frame.deinit(a);
    try node.handleMessage(2, frame.body);
    for (every_command, 1..) |cmd, i| {
        const want = try raft_consensus.serializeCommand(a, cmd);
        defer a.free(want);
        const got = try storedAt(node, i);
        defer a.free(got);
        try testing.expectEqualSlices(u8, want, got);
    }
}

/// A frame under `auth` holding one entry with these command bytes.
fn rawFrame(a: std.mem.Allocator, auth: []const u8, command_bytes: []const u8) ![]u8 {
    var entries = std.ArrayList(raft_schema.RaftLogEntry).empty;
    defer entries.deinit(a);
    try entries.append(a, .{ .term = 1, .index = 1, .timestamp = 0, .client_id = null, .serial_number = null, .command = null, .command_bytes = command_bytes });
    var aw: std.Io.Writer.Allocating = .init(a);
    defer aw.deinit();
    try protobuf.encode(&aw.writer, a, raft_schema.RaftEnvelope{
        .term = 1,
        .from = 2,
        .nonce = 12345,
        .auth_token = auth,
        .message = .{ .append_entries = .{ .term = 1, .leader_id = 2, .prev_log_index = 0, .prev_log_term = 0, .entries = entries, .leader_commit = 0 } },
    });
    return a.dupe(u8, aw.written());
}

test "ST-1: a frame with a wrong or missing cluster token is refused before its entries are decoded" {
    const a = testing.allocator;
    try setEnv("GEODE_CLUSTER_TOKEN", token);
    defer _ = unsetenv("GEODE_CLUSTER_TOKEN");
    const malformed = [_]u8{ 99, 200 };
    for ([_][]const u8{ wrong_token, "" }) |auth| {
        const bytes = try rawFrame(a, auth, &malformed);
        defer a.free(bytes);
        if (raft_consensus.decodeRaftFrame(a, bytes)) |frame| {
            frame.deinit(a);
            return error.WrongTokenAccepted;
        } else |err| try testing.expectEqual(error.InvalidClusterToken, err);
    }
    const good = try rawFrame(a, token, &malformed);
    defer a.free(good);
    const frame = try raft_consensus.decodeRaftFrame(a, good);
    frame.deinit(a);
}

// ---------------------------------------------------------------------------
// ST-4
// ---------------------------------------------------------------------------

const receiver_ip = "127.0.0.97";

/// The worker reads it for each connection, the sweeper when the node starts.
var g_idle_ms: [*:0]const u8 = "60000";

const Listener = struct {
    tmp: testing.TmpDir,
    dir: [:0]u8,
    cert: []u8,
    key: []u8,
    port: u16,
    coord: *ClusterCoordinator,

    fn start(auth_ms: [*:0]const u8) !Listener {
        return startAs(1, auth_ms, &.{ 2, 3 }, null);
    }

    fn startWith(auth_ms: [*:0]const u8, peer_ids: []const u64) !Listener {
        return startAs(1, auth_ms, peer_ids, null);
    }

    fn addressOf(id: u64) []const u8 {
        return switch (id) {
            1 => receiver_ip,
            2 => "127.0.0.98",
            else => "127.0.0.99",
        };
    }

    fn startAs(node: u64, auth_ms: [*:0]const u8, peer_ids: []const u64, on_port: ?u16) !Listener {
        const a = testing.allocator;
        try setEnv("GEODE_CLUSTER_INSECURE", "1");
        try setEnv("GEODE_CLUSTER_TOKEN", token);
        try setEnv("GEODE_CLUSTER_INBOUND_IDLE_MS", g_idle_ms);
        try setEnv("GEODE_CLUSTER_INBOUND_AUTH_MS", auth_ms);
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
        errdefer a.free(dir);
        const cert = try std.fmt.allocPrint(a, "{s}/cluster.crt", .{dir});
        errdefer a.free(cert);
        const key = try std.fmt.allocPrint(a, "{s}/cluster.key", .{dir});
        errdefer a.free(key);
        const port = on_port orelse try test_ports.freeUdpPort();
        const peers = try a.alloc(ClusterCoordinator.PeerConfig, peer_ids.len);
        defer a.free(peers);
        for (peers, peer_ids) |*p, id| p.* = .{ .id = id, .address = addressOf(id), .port = port };
        const coord = try a.create(ClusterCoordinator);
        errdefer a.destroy(coord);
        coord.* = try ClusterCoordinator.init(a, node, .{
            .peers = peers,
            .listen_address = addressOf(node),
            .cluster_port = port,
            .cluster_token = token,
            .cluster_name = "test-audit-raft-cluster",
            .election_timeout_ms = 120_000,
            .cert_path = cert,
            .key_path = key,
        });
        errdefer coord.deinit();
        try coord.start();
        sleepMs(300);
        return .{ .tmp = tmp, .dir = dir, .cert = cert, .key = key, .port = port, .coord = coord };
    }

    fn stop(self: *Listener) void {
        const a = testing.allocator;
        self.coord.deinit();
        a.destroy(self.coord);
        a.free(self.key);
        a.free(self.cert);
        a.free(self.dir);
        self.tmp.cleanup();
        _ = unsetenv("GEODE_CLUSTER_INBOUND_AUTH_MS");
        _ = unsetenv("GEODE_CLUSTER_INBOUND_IDLE_MS");
        _ = unsetenv("GEODE_CLUSTER_TOKEN");
        _ = unsetenv("GEODE_CLUSTER_INSECURE");
    }
};

const Client = struct {
    c: quic.QuicClient,
    s: *quic.QuicClientStream,

    fn connect(self: *Client, port: u16) !void {
        self.c = quic.QuicClient.init(testing.allocator);
        errdefer self.c.deinit();
        try self.c.connectInsecure(receiver_ip, port, true);
        try self.c.waitForHandshake(20);
        self.s = try self.c.openStream(true);
    }

    fn deinit(self: *Client) void {
        self.s.deinit();
        self.c.deinit();
    }

    fn pump(self: *Client) void {
        self.c.poll(1) catch {};
    }
};

fn heartbeat(c: *Client, term: u64, auth: [*:0]const u8) !void {
    return heartbeatFrom(c, 2, term, auth);
}

fn heartbeatFrom(c: *Client, from: u64, term: u64, auth: [*:0]const u8) !void {
    var none = [_]raft_consensus.LogEntry{};
    // The encoder takes the token from the environment.
    try setEnv("GEODE_CLUSTER_TOKEN", auth);
    const payload = blk: {
        defer _ = setenv("GEODE_CLUSTER_TOKEN", token, 1);
        break :blk try raft_consensus.encodeRaftFrame(testing.allocator, from, term, .{ .append_entries = .{
            .term = term,
            .leader_id = from,
            .prev_log_index = 0,
            .prev_log_term = 0,
            .entries = &none,
            .leader_commit = 0,
        } });
    };
    defer testing.allocator.free(payload);
    const framed = try testing.allocator.alloc(u8, payload.len + 4);
    defer testing.allocator.free(framed);
    std.mem.writeInt(u32, framed[0..4], @intCast(payload.len), .big);
    @memcpy(framed[4..], payload);
    try c.s.writeAll(framed);
}

/// Valid heartbeats at `term` until the receiver adopts it.
fn deliverValid(l: *Listener, c: *Client, others: []Client, term: u64, within_ms: i64) !void {
    const deadline = nowMs() + within_ms;
    var last: i64 = 0;
    while (l.coord.currentTerm() < term) {
        if (nowMs() > deadline) {
            std.debug.print("a valid peer's term {d} not adopted in {d} ms; {d} inbound handlers hold workers\n", .{ term, within_ms, l.coord.active_connections.load(.acquire) });
            return error.ValidPeerStarved;
        }
        if (nowMs() - last >= 200) {
            last = nowMs();
            try heartbeat(c, term, token);
        }
        c.pump();
        for (others) |*o| o.pump();
        sleepMs(2);
    }
}

fn untilNoHandlers(l: *Listener, clients: []Client, within_ms: i64) !void {
    const deadline = nowMs() + within_ms;
    while (l.coord.active_connections.load(.acquire) != 0) {
        if (nowMs() > deadline) {
            std.debug.print("{d} inbound handlers still hold workers after {d} ms\n", .{ l.coord.active_connections.load(.acquire), within_ms });
            return error.WorkersStillHeld;
        }
        for (clients) |*c| c.pump();
        sleepMs(5);
    }
}

test "ST-4: a connection that presents a wrong cluster token is closed at once" {
    if (comptime builtin.mode != .Debug) return error.SkipZigTest; // insecure peer TLS
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    // The unauthenticated deadline is far away: only the check closes them.
    var l = try Listener.start("120000");
    defer l.stop();

    var bad: [4]Client = undefined;
    var n: usize = 0;
    defer for (bad[0..n]) |*c| c.deinit();
    while (n < bad.len) {
        try bad[n].connect(l.port);
        n += 1;
        if (n == bad.len) {
            // A cluster RPC frame that does not carry the token.
            const rpc = [_]u8{ 0xC1, 0, 0, 0, 2, 0x08, 0x00 };
            try bad[n - 1].s.writeAll(&rpc);
        } else try heartbeat(&bad[n - 1], 5, wrong_token);
    }
    // Every bad connection is served and gone; none of them moved the term.
    const settle = nowMs() + 2000;
    while (nowMs() < settle) {
        for (&bad) |*c| c.pump();
        sleepMs(5);
    }
    try untilNoHandlers(&l, &bad, 15_000);
    try testing.expectEqual(@as(u64, 0), l.coord.currentTerm());

    var good: Client = undefined;
    try good.connect(l.port);
    defer good.deinit();
    try deliverValid(&l, &good, &bad, 9, 15_000);
}

test "ST-4: a connection that does not authenticate gives its worker back at the deadline; one that did keeps it" {
    if (comptime builtin.mode != .Debug) return error.SkipZigTest;
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var l = try Listener.start("1000");
    defer l.stop();

    // Silent after one byte, silent mid-frame, trickling, and sending frames
    // that decode to nothing.
    var bad: [4]Client = undefined;
    var n: usize = 0;
    defer for (bad[0..n]) |*c| c.deinit();
    while (n < bad.len) {
        try bad[n].connect(l.port);
        n += 1;
    }
    try bad[0].s.writeAll(&.{0});
    try bad[1].s.writeAll(&.{ 0, 0, 4, 0, 1, 2, 3 });
    try bad[2].s.writeAll(&.{ 0, 0, 4, 0 });
    try bad[3].s.writeAll(&.{ 0, 0, 0, 1, 0xff });

    // The trickler goes on until it is cut off.
    const start = nowMs();
    var last: i64 = 0;
    while (l.coord.active_connections.load(.acquire) != 0 or l.coord.unauthenticated_connections.load(.acquire) != 0 or nowMs() - start < 500) {
        if (nowMs() - start > 15_000) {
            std.debug.print("{d} unauthenticated connections still hold workers after 15 s, {d} the gate\n", .{ l.coord.active_connections.load(.acquire), l.coord.unauthenticated_connections.load(.acquire) });
            return error.WorkersStillHeld;
        }
        if (nowMs() - last >= 100) {
            last = nowMs();
            bad[2].s.writeAll(&.{0}) catch {};
        }
        for (&bad) |*c| c.pump();
        sleepMs(2);
    }

    var good: Client = undefined;
    try good.connect(l.port);
    defer good.deinit();
    try deliverValid(&l, &good, &.{}, 9, 15_000);
    // Quiet for longer than the deadline, then on the same stream again.
    const quiet = nowMs() + 2500;
    while (nowMs() < quiet) {
        good.pump();
        sleepMs(5);
    }
    try testing.expectEqual(@as(u32, 1), l.coord.active_connections.load(.acquire));
    try deliverValid(&l, &good, &.{}, 11, 15_000);
}

test "I3: silent connections, however many, do not keep a peer from being served" {
    if (comptime builtin.mode != .Debug) return error.SkipZigTest;
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    // The deadline is far away: only the gate can let the peer through.
    var l = try Listener.start("120000");
    defer l.stop();

    var bad: [14]Client = undefined;
    var n: usize = 0;
    defer for (bad[0..n]) |*c| c.deinit();
    while (n < 12) {
        try bad[n].connect(l.port);
        n += 1;
        // Half of them silent, half stopped in the middle of a frame.
        if (n % 2 == 0) try bad[n - 1].s.writeAll(&.{ 0, 0, 4, 0, 0x60 });
        for (bad[0..n]) |*c| c.pump();
    }
    var good: Client = undefined;
    try good.connect(l.port);
    defer good.deinit();
    try deliverValid(&l, &good, bad[0..n], 9, 10_000);
    // The flood goes on; the peer is still served, and by the only worker.
    while (n < bad.len) {
        try bad[n].connect(l.port);
        n += 1;
    }
    try deliverValid(&l, &good, bad[0..n], 11, 10_000);
    try testing.expectEqual(@as(u32, 1), l.coord.active_connections.load(.acquire));
    try testing.expect(l.coord.unauthenticated_connections.load(.acquire) <= geode.distributed.inbound_gate.max_pending_per_address);
}

fn contactOf(l: *Listener, id: u64) i64 {
    for (l.coord.raft.peers) |*p| if (p.id == id) return @atomicLoad(i64, &p.last_contact, .monotonic);
    return 0;
}

test "R2: every peer of a cluster of six is served at once" {
    if (comptime builtin.mode != .Debug) return error.SkipZigTest;
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const ids = [_]u64{ 2, 3, 4, 5, 6 };
    var l = try Listener.startWith("120000", &ids);
    defer l.stop();
    var peers: [ids.len]Client = undefined;
    var n: usize = 0;
    defer for (peers[0..n]) |*c| c.deinit();
    while (n < ids.len) : (n += 1) try peers[n].connect(l.port);
    // Each keeps its connection and its stream open, as a peer does.
    const start = nowMs();
    var last: i64 = 0;
    while (true) {
        var heard: usize = 0;
        for (ids) |id| heard += @intFromBool(contactOf(&l, id) != 0);
        if (heard == ids.len) break;
        if (nowMs() - start > 10_000) {
            std.debug.print("only {d} of {d} peers were heard in 10 s\n", .{ heard, ids.len });
            return error.PeerNotServed;
        }
        if (nowMs() - last >= 200) {
            last = nowMs();
            for (&peers, ids) |*c, id| try heartbeatFrom(c, id, 3, token);
        }
        for (&peers) |*c| c.pump();
        sleepMs(2);
    }
}

test "R2: a peer that restarted takes the place of its old connection; a late frame of the old one changes nothing" {
    if (comptime builtin.mode != .Debug) return error.SkipZigTest;
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    // Only the new connection can end the old one: the deadlines are far away.
    var l = try Listener.start("120000");
    defer l.stop();
    defer raft_consensus.setProcessIncarnationForTest(0);
    var c: [2]Client = undefined;
    try c[0].connect(l.port);
    defer c[0].deinit();
    raft_consensus.setProcessIncarnationForTest(11);
    try deliverValid(&l, &c[0], &.{}, 3, 15_000);
    try testing.expectEqual(@as(u32, 1), l.coord.active_connections.load(.acquire));

    try c[1].connect(l.port);
    defer c[1].deinit();
    raft_consensus.setProcessIncarnationForTest(12);
    try deliverValid(&l, &c[1], c[0..1], 5, 15_000);
    raft_consensus.setProcessIncarnationForTest(11);
    heartbeat(&c[0], 5, token) catch {};
    raft_consensus.setProcessIncarnationForTest(12);
    const deadline = nowMs() + 5_000;
    while (l.coord.active_connections.load(.acquire) != 1) {
        if (nowMs() > deadline) return error.OldConnectionKept;
        for (&c) |*x| x.pump();
        sleepMs(5);
    }
    // It is the new one that is still served.
    try deliverValid(&l, &c[1], c[0..1], 7, 5_000);
    try testing.expectEqual(@as(u32, 1), l.coord.active_connections.load(.acquire));
}

test "round 6, N3: a peer whose frame trickles gives its worker back at the frame's deadline" {
    if (comptime builtin.mode != .Debug) return error.SkipZigTest;
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    g_idle_ms = "1500";
    defer g_idle_ms = "60000";
    var l = try Listener.start("120000");
    defer l.stop();
    var c: [2]Client = undefined;
    var n: usize = 0;
    defer for (c[0..n]) |*x| x.deinit();
    var held: usize = 0;
    // A raft frame, then a cluster RPC (its magic byte first).
    for ([_]bool{ false, true }) |rpc| {
        try c[n].connect(l.port);
        n += 1;
        const me = &c[n - 1];
        try deliverValid(&l, me, &.{}, if (rpc) 7 else 5, 15_000);
        if (rpc) {
            // On a stream of its own: the handler reads one to its end.
            me.s.deinit();
            me.s = try me.c.openStream(true);
        }
        var head: [5]u8 = undefined;
        head[0] = geode.distributed.inbound_gate.rpc_magic;
        std.mem.writeInt(u32, head[1..5], 100_000, .big);
        try me.s.writeAll(if (rpc) &head else head[1..]);
        const t0 = nowMs();
        var last = t0;
        const gone: ?i64 = while (nowMs() - t0 < 12_000) : (sleepMs(5)) {
            if (nowMs() - last > 300) {
                last = nowMs();
                me.s.writeAll("x") catch {};
            }
            me.pump();
            if (nowMs() - t0 > 500 and l.coord.active_connections.load(.acquire) == 0) break nowMs() - t0;
        } else null;
        std.debug.print("a trickling {s}: its worker given back after {?d} ms, of a deadline of 1500\n", .{ if (rpc) "cluster RPC" else "raft frame", gone });
        if (gone == null) held += 1;
    }
    try testing.expectEqual(@as(usize, 0), held);
}

test "round 7, N3: a long frame on a slow link has the time its length needs" {
    if (comptime builtin.mode != .Debug) return error.SkipZigTest;
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    g_idle_ms = "1500";
    defer g_idle_ms = "60000";
    var l = try Listener.start("120000");
    defer l.stop();
    var c: [2]Client = undefined;
    var n: usize = 0;
    defer for (c[0..n]) |*x| x.deinit();
    var dropped: usize = 0;
    const len = 400_000;
    for ([_]bool{ false, true }) |rpc| {
        try c[n].connect(l.port);
        n += 1;
        const me = &c[n - 1];
        try deliverValid(&l, me, &.{}, if (rpc) 7 else 5, 15_000);
        if (rpc) {
            me.s.deinit();
            me.s = try me.c.openStream(true);
        }
        var head: [5]u8 = undefined;
        head[0] = geode.distributed.inbound_gate.rpc_magic;
        std.mem.writeInt(u32, head[1..5], len, .big);
        try me.s.writeAll(if (rpc) &head else head[1..]);
        // 100 KB a second: 4 s for the frame, of which the deadline alone is 1.5 s.
        const chunk: [5_000]u8 = @splat('x');
        const t0 = nowMs();
        var sent: i64 = 0;
        const gone: ?i64 = while (nowMs() - t0 < 3_500) : (sleepMs(5)) {
            if (nowMs() - t0 > sent * 50) {
                sent += 1;
                me.s.writeAll(&chunk) catch {};
            }
            me.pump();
            if (nowMs() - t0 > 500 and l.coord.active_connections.load(.acquire) == 0) break nowMs() - t0;
        } else null;
        std.debug.print("a slow long {s}: dropped after {?d} ms\n", .{ if (rpc) "cluster RPC" else "raft frame", gone });
        if (gone != null) dropped += 1;
        // The next round counts its own connection.
        while (nowMs() - t0 < 20_000 and l.coord.active_connections.load(.acquire) != 0) : (sleepMs(5)) me.pump();
    }
    try testing.expectEqual(@as(usize, 0), dropped);
}

test "round 5, M3: a peer that connects anew is served, however many of its connections it gave up" {
    if (comptime builtin.mode != .Debug) return error.SkipZigTest;
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    var l = try Listener.start("120000");
    defer l.stop();
    raft_consensus.setProcessIncarnationForTest(11);
    defer raft_consensus.setProcessIncarnationForTest(0);
    // More than the listener has workers; the ones given up stay open.
    var c: [6]Client = undefined;
    var n: usize = 0;
    defer for (c[0..n]) |*x| x.deinit();
    while (n < c.len) {
        try c[n].connect(l.port);
        n += 1;
        try deliverValid(&l, &c[n - 1], c[0 .. n - 1], 2 * n + 1, 10_000);
    }
}

fn builtAt(l: *Listener, peer: u64) ?i64 {
    const t = &l.coord.raft_transport;
    t.peers_mutex.lockUncancelable(io);
    defer t.peers_mutex.unlock(io);
    const pc = t.peers.get(peer) orelse return null;
    return pc.rebuilt_at_ms.load(.acquire);
}

test "round 5, M3: a node that never heard the old process of a peer still drops its connection to it" {
    if (comptime builtin.mode != .Debug) return error.SkipZigTest;
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    raft_consensus.useRealQuicInTests(true);
    defer raft_consensus.useRealQuicInTests(false);
    var one = try Listener.start("120000");
    defer one.stop();
    defer raft_consensus.setProcessIncarnationForTest(0);
    raft_consensus.setProcessIncarnationForTest(11);
    // Node 1 connects to node 2 and hears nothing from it.
    var two = try Listener.startAs(2, "120000", &.{ 1, 3 }, one.port);
    defer two.stop();
    const peer = for (one.coord.raft.peers) |p| {
        if (p.id == 2) break p;
    } else return error.NoPeer;
    try one.coord.raft_transport.send(peer, 1, 1, .{ .append_entries_response = .{ .term = 1, .success = true, .match_index = 0 } });
    const before = builtAt(&one, 2) orelse return error.NoConnection;
    sleepMs(50);

    // The first it hears is a request of node 2's next process: whether the
    // connection reaches that one cannot be known.
    var c: Client = undefined;
    try c.connect(one.port);
    defer c.deinit();
    raft_consensus.setProcessIncarnationForTest(12);
    try deliverValid(&one, &c, &.{}, 3, 15_000);
    const deadline = nowMs() + 5_000;
    const after = while (nowMs() < deadline) {
        if (builtAt(&one, 2)) |at| if (at != before) break at;
        heartbeat(&c, 3, token) catch {};
        c.pump();
        sleepMs(50);
    } else return error.ConnectionToOldProcessKept;

    // It is replaced once, not with every frame.
    for (0..20) |_| {
        heartbeat(&c, 3, token) catch {};
        c.pump();
        sleepMs(20);
    }
    try testing.expectEqual(@as(?i64, after), builtAt(&one, 2));
}

/// Passes datagrams between one client and node 2 until it is cut: then the
/// client sees what a killed process leaves behind, silence. Not on 127.0.0.1,
/// for which the QUIC library ignores a full congestion window.
const Relay = struct {
    front: c_int,
    back: c_int,
    port: u16,
    cut: std.atomic.Value(bool) = .init(false),
    stopped: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    const c = std.c;

    fn address(ip: [4]u8, port: u16) c.sockaddr.in {
        return .{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast(ip) };
    }

    fn open(to: u16) !Relay {
        const port = try test_ports.freeUdpPort();
        const front = c.socket(c.AF.INET, c.SOCK.DGRAM, 0);
        if (front < 0) return error.SocketFailed;
        errdefer _ = c.close(front);
        const here = address(.{ 127, 0, 0, 97 }, port);
        if (c.bind(front, @ptrCast(&here), @sizeOf(c.sockaddr.in)) != 0) return error.BindFailed;
        const back = c.socket(c.AF.INET, c.SOCK.DGRAM, 0);
        if (back < 0) return error.SocketFailed;
        errdefer _ = c.close(back);
        const there = address(.{ 127, 0, 0, 98 }, to);
        if (c.connect(back, @ptrCast(&there), @sizeOf(c.sockaddr.in)) != 0) return error.ConnectFailed;
        return .{ .front = front, .back = back, .port = port };
    }

    fn run(self: *Relay) void {
        var client: c.sockaddr.in = undefined;
        var client_len: c.socklen_t = 0;
        var buf: [65536]u8 = undefined;
        while (!self.stopped.load(.acquire)) {
            var fds = [_]c.pollfd{ .{ .fd = self.front, .events = c.POLL.IN, .revents = 0 }, .{ .fd = self.back, .events = c.POLL.IN, .revents = 0 } };
            if (c.poll(&fds, fds.len, 20) <= 0) continue;
            if (fds[0].revents != 0) {
                var len: c.socklen_t = @sizeOf(c.sockaddr.in);
                const n = c.recvfrom(self.front, &buf, buf.len, 0, @ptrCast(&client), &len);
                client_len = len;
                if (n > 0 and !self.cut.load(.acquire)) _ = c.send(self.back, &buf, @intCast(n), 0);
            }
            if (fds[1].revents != 0) {
                const n = c.recv(self.back, &buf, buf.len, 0);
                if (n > 0 and client_len > 0 and !self.cut.load(.acquire)) _ = c.sendto(self.front, &buf, @intCast(n), 0, @ptrCast(&client), client_len);
            }
        }
    }

    fn close(self: *Relay) void {
        self.stopped.store(true, .release);
        if (self.thread) |t| t.join();
        _ = c.close(self.front);
        _ = c.close(self.back);
    }
};

/// A snapshot chunk on its way to a peer that no longer answers.
const BlockedSend = struct {
    transport: Transport,
    peer: Peer,
    data: []u8,
    done: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn run(self: *BlockedSend) void {
        self.transport.send(self.peer, 1, 1, .{ .install_snapshot = .{
            .term = 1,
            .leader_id = 1,
            .last_included_index = 1,
            .last_included_term = 1,
            .offset = 0,
            .data = self.data,
            .done = true,
        } }) catch {};
        self.done.store(true, .release);
    }

    fn start(self: *BlockedSend, relay: *Relay) !void {
        try self.transport.startClientPoll();
        try self.transport.send(self.peer, 1, 1, .{ .append_entries_response = .{ .term = 1, .success = true, .match_index = 0 } });
        relay.cut.store(true, .release);
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        sleepMs(1_000);
        if (self.done.load(.acquire)) return error.SendNotBlocked;
    }

    fn stop(self: *BlockedSend) void {
        self.transport.evictPeerConnection(self.peer.id);
        if (self.thread) |t| t.join();
        self.transport.stopClientPoll();
        self.transport.deinit();
        testing.allocator.free(self.data);
    }
};

fn blockedSend(what: enum { evict, poll }) !i64 {
    raft_consensus.useRealQuicInTests(true);
    defer raft_consensus.useRealQuicInTests(false);
    var two = try Listener.startAs(2, "120000", &.{ 1, 3 }, null);
    defer two.stop();
    var relay = try Relay.open(two.port);
    defer relay.close();
    relay.thread = try std.Thread.spawn(.{}, Relay.run, .{&relay});
    const data = try testing.allocator.alloc(u8, 8 << 20);
    @memset(data, 1);
    var s: BlockedSend = .{ .transport = Transport.init(testing.allocator), .peer = .{ .id = 2, .endpoint = "127.0.0.97", .port = relay.port, .last_contact = 0 }, .data = data };
    defer s.stop();
    try s.start(&relay);
    const from = nowMs();
    switch (what) {
        .evict => {
            s.transport.evictPeerConnection(2);
            while (!s.done.load(.acquire)) sleepMs(5);
        },
        // Ends only once the loop comes round.
        .poll => s.transport.stopClientPoll(),
    }
    return nowMs() - from;
}

test "round 5, M3: a write that waits for a dead peer ends when its connection is dropped" {
    if (comptime builtin.mode != .Debug) return error.SkipZigTest;
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const ms = try blockedSend(.evict);
    std.debug.print("the write ended {d} ms after its connection was dropped\n", .{ms});
    try testing.expect(ms < 5_000);
}

test "round 5, M3: a write that waits for a dead peer does not stop the polls of the other peers" {
    if (comptime builtin.mode != .Debug) return error.SkipZigTest;
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const ms = try blockedSend(.poll);
    std.debug.print("the poll loop came round after {d} ms\n", .{ms});
    try testing.expect(ms < 5_000);
}

test "I6: a frame's token is found, and refused, before anything is decoded or allocated" {
    try setEnv("GEODE_CLUSTER_TOKEN", wrong_token);
    const big = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(big);
    @memset(big, 1);
    var entries = [_]raft_consensus.LogEntry{.{ .term = 1, .index = 1, .command = .{ .write = big }, .timestamp = 0, .client_id = null, .serial_number = null }};
    const frame = try raft_consensus.encodeRaftFrame(testing.allocator, 2, 1, .{ .append_entries = .{
        .term = 1,
        .leader_id = 2,
        .prev_log_index = 0,
        .prev_log_term = 0,
        .entries = &entries,
        .leader_commit = 0,
    } });
    defer testing.allocator.free(frame);
    try setEnv("GEODE_CLUSTER_TOKEN", token);
    defer _ = unsetenv("GEODE_CLUSTER_TOKEN");
    var none = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(error.InvalidClusterToken, raft_consensus.decodeRaftFrame(none.allocator(), frame));

    // The gate judges a connection by the first bytes of its first frame.
    const gate = geode.distributed.inbound_gate;
    var framed: [512]u8 = undefined;
    std.mem.writeInt(u32, framed[0..4], @intCast(frame.len), .big);
    @memcpy(framed[4..], frame[0 .. framed.len - 4]);
    try testing.expectEqual(gate.Verdict.more, gate.judge(framed[0..10], false));
    try testing.expectEqual(gate.Verdict.refuse, gate.judge(&framed, false));
    try setEnv("GEODE_CLUSTER_TOKEN", wrong_token);
    try testing.expectEqual(gate.Verdict.accept, gate.judge(&framed, false));
    // A frame that hides the token behind a large field is not read on.
    const window = big[0..gate.token_window];
    @memcpy(window[0..9], &[_]u8{ gate.rpc_magic, 0, 0xff, 0xff, 0xff, 0x22, 0xff, 0xff, 0x03 });
    try testing.expectEqual(gate.Verdict.more, gate.judge(window[0..4096], false));
    try testing.expectEqual(gate.Verdict.refuse_rpc, gate.judge(window, false));
    // Longer than any frame.
    try testing.expectEqual(gate.Verdict.refuse, gate.judge(&.{ 2, 0, 0, 0 }, false));
}

// ---------------------------------------------------------------------------
// PR-7, PR-8: a node whose state machine cannot take an entry
// ---------------------------------------------------------------------------

/// The index whose apply fails, with what, while set.
var g_fail_index: u64 = 0;
var g_fail_error: anyerror = error.OutOfMemory;
var g_attempts: usize = 0;

fn failingApply(allocator: std.mem.Allocator, cmd: Command, raft_index: u64) anyerror![]u8 {
    if (raft_index == g_fail_index) {
        g_attempts += 1;
        return g_fail_error;
    }
    return recordApply(allocator, cmd, raft_index);
}

var g_snapshots: std.atomic.Value(u32) = .init(0);
var g_snapshot_hold: std.atomic.Value(bool) = .init(false);

fn createSnapshot(allocator: std.mem.Allocator, _: u64, _: u64) anyerror![]u8 {
    _ = g_snapshots.fetchAdd(1, .acq_rel);
    while (g_snapshot_hold.load(.acquire)) sleepMs(1);
    return allocator.dupe(u8, "state");
}

var g_replies: usize = 0;

fn countReplies(_: *Transport, _: Peer, _: u64, _: u64, msg: Message) anyerror!void {
    if (msg == .append_entries_response) g_replies += 1;
}

fn writeEntry(index: u64) raft_lib.Entry {
    return .{ .index = index, .term = 1, .kind = .normal, .data = &.{ 1, 'x' } };
}

const Follower = struct {
    node: *RaftNode,
    transport: *Transport,

    fn init(self: *Follower, peers: []Peer) !void {
        const a = testing.allocator;
        g_applied_len = 0;
        g_attempts = 0;
        g_replies = 0;
        g_fail_index = 0;
        g_snapshots.store(0, .release);
        g_snapshot_hold.store(false, .release);
        self.transport = try a.create(Transport);
        self.transport.* = Transport.init(a);
        self.transport.send_override = countReplies;
        self.node = try RaftNode.init(a, 1, peers, 60_000);
        self.node.setTransport(self.transport);
        self.node.apply_callback = failingApply;
        self.node.snapshot_policy = raft_consensus.SnapshotPolicy.disabled;
    }

    fn deinit(self: *Follower) void {
        const a = testing.allocator;
        g_snapshot_hold.store(false, .release);
        self.node.deinit();
        a.destroy(self.node);
        self.transport.deinit();
        a.destroy(self.transport);
    }

    fn append(self: *Follower, first: u64, last: u64) !void {
        var buf: [16]raft_lib.Entry = undefined;
        var n: usize = 0;
        var i = first;
        while (i <= last) : (i += 1) {
            buf[n] = writeEntry(i);
            n += 1;
        }
        try self.node.stepInner(2, appendOf(buf[0..n], last));
    }

    fn tickUntilApplied(self: *Follower, index: u64) !void {
        var r: usize = 0;
        while (self.node.appliedIndex() < index) : (r += 1) {
            if (r > 2000) {
                std.debug.print("applied index {d} (want {d}) after {d} ticks\n", .{ self.node.appliedIndex(), index, r });
                return error.NeverApplied;
            }
            try self.node.tick();
            sleepMs(1);
        }
    }
};

fn expectApplied(want: []const u64) !void {
    try testing.expectEqualSlices(u64, want, g_applied_indexes[0..g_applied_len]);
}

test "PR-7: an entry that fails on this node only pauses it at that entry, and is applied once the failure clears" {
    // OutOfMemory and NoSpaceLeft are local; an error nobody classified is
    // taken to be.
    for ([_]anyerror{ error.OutOfMemory, error.NoSpaceLeft, error.AuditUnclassified }) |failure| {
        var peers = peersOf(1);
        var f: Follower = undefined;
        try f.init(&peers);
        defer f.deinit();
        f.node.snapshot_create_callback = createSnapshot;
        f.node.snapshot_policy = .{ .entries = 1, .bytes = 0 };
        g_fail_index = 3;
        g_fail_error = failure;

        try f.append(1, 5);
        try expectApplied(&.{ 1, 2 });
        try testing.expectEqual(@as(u64, 2), f.node.appliedIndex());
        try testing.expect(f.node.persistStalled());
        const replies = g_replies;
        try testing.expect(replies > 0);

        // Still failing: retried with backoff, no later entry applied, no
        // input taken, nothing snapshotted or compacted.
        for (0..40) |_| try f.node.tick();
        try testing.expect(g_attempts > 1 and g_attempts < 20);
        try expectApplied(&.{ 1, 2 });
        try testing.expectEqual(@as(u64, 2), f.node.appliedIndex());
        if (f.append(6, 6)) |_| return error.PausedNodeTookInput else |_| {}
        try testing.expectEqual(@as(u32, 0), g_snapshots.load(.acquire));
        try testing.expectEqual(@as(u64, 0), f.node.snapshotIndex());

        g_fail_index = 0;
        try f.tickUntilApplied(5);
        // Each entry once, in order; the reply was not sent again.
        try expectApplied(&.{ 1, 2, 3, 4, 5 });
        try testing.expectEqual(replies, g_replies);
        try testing.expect(!f.node.persistStalled());
        try f.append(6, 6);
        try f.tickUntilApplied(6);
        try expectApplied(&.{ 1, 2, 3, 4, 5, 6 });
    }
}

test "I1: a paused node names its entry and error, counts the entry once, and does not report itself leader" {
    var peers = [_]Peer{};
    var f: Follower = undefined;
    try f.init(&peers);
    defer f.deinit();
    // The only voter elects itself.
    var r: usize = 0;
    while (f.node.role() != .leader) : (r += 1) {
        if (r > 100_000) return error.NoLeader;
        try f.node.tick();
    }
    try testing.expectEqual(@as(?raft_consensus.PausedAt, null), f.node.pausedAt());
    g_fail_index = f.node.committedIndex() + 1;
    g_fail_error = error.NoSpaceLeft;
    _ = f.node.proposeCommandTracked(.{ .write = "x" }) catch {};
    for (0..40) |_| try f.node.tick();
    try testing.expect(g_attempts > 1);

    const at = f.node.pausedAt() orelse return error.NotPaused;
    try testing.expectEqual(@as(?u64, g_fail_index), at.entry_index);
    try testing.expectEqualStrings("NoSpaceLeft", at.error_name.?);
    // M4: one failed entry; its retries are counted apart.
    try testing.expectEqual(@as(u64, 1), f.node.applyErrors());
    try testing.expectEqual(@as(u64, g_attempts - 1), f.node.applyRetries());
    try testing.expect(f.node.role() != .leader);
    try testing.expectEqual(@as(?u64, null), f.node.leaderId());
    try testing.expectError(error.RaftApplyFailed, f.node.proposeCommandTracked(.{ .write = "y" }));

    g_fail_index = 0;
    try f.tickUntilApplied(at.entry_index.?);
    try testing.expectEqual(@as(?raft_consensus.PausedAt, null), f.node.pausedAt());
    try testing.expectEqual(raft_consensus.State.leader, f.node.role());
    try testing.expectEqual(@as(?u64, 1), f.node.leaderId());
}

test "PR-7: an entry every node fails alike is skipped and the node goes on" {
    for ([_]anyerror{ error.CorruptPayload, error.UnsupportedPropertyType, error.GraphNotFound, error.ReservedPropertyKey, error.PropertyKeyTooLong }) |failure| {
        var peers = peersOf(1);
        var f: Follower = undefined;
        try f.init(&peers);
        defer f.deinit();
        g_fail_index = 2;
        g_fail_error = failure;
        try f.append(1, 3);
        try expectApplied(&.{ 1, 3 });
        try testing.expectEqual(@as(usize, 1), g_attempts);
        try testing.expectEqual(@as(u64, 3), f.node.appliedIndex());
        try testing.expectEqual(@as(u64, 1), f.node.stats.apply_errors);
        try testing.expect(!f.node.persistStalled());
    }
}

test "PR-7: an entry held back during a snapshot that fails on this node only pauses it too" {
    var peers = peersOf(1);
    var f: Follower = undefined;
    try f.init(&peers);
    defer f.deinit();
    f.node.snapshot_create_callback = createSnapshot;
    f.node.snapshot_policy = .{ .entries = 2, .bytes = 0, .apply_budget_ns = std.time.ns_per_s };
    g_snapshot_hold.store(true, .release);
    try f.append(1, 2);
    try f.node.tick();
    try testing.expect(f.node.snapshotInProgress());
    g_fail_index = 4;
    g_fail_error = error.NoSpaceLeft;
    try f.append(3, 5);
    try expectApplied(&.{ 1, 2 });

    g_snapshot_hold.store(false, .release);
    try f.tickUntilApplied(3);
    for (0..40) |_| try f.node.tick();
    try expectApplied(&.{ 1, 2, 3 });
    try testing.expectEqual(@as(u64, 3), f.node.appliedIndex());
    try testing.expect(f.node.persistStalled());
    if (f.append(6, 6)) |_| return error.PausedNodeTookInput else |_| {}
    try testing.expectEqual(@as(u32, 1), g_snapshots.load(.acquire));

    g_fail_index = 0;
    try f.tickUntilApplied(5);
    try expectApplied(&.{ 1, 2, 3, 4, 5 });
    try testing.expect(!f.node.persistStalled());
    try f.append(6, 6);
    try f.tickUntilApplied(6);
}

// CANARY: REQ=REQ-AUDIT-R2-APPLIES-STOPPED; FEATURE="DistributedCluster"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_raft_cluster.zig; OWNER=distributed; UPDATED=2026-12-23
test "R2: while applies are stopped, a paused node's retry writes nothing" {
    // The entry it is paused at was held back before, or came with a Ready.
    for ([_]bool{ true, false }) |held_before| {
        var peers = peersOf(1);
        var f: Follower = undefined;
        try f.init(&peers);
        defer f.deinit();
        g_fail_index = 3;
        g_fail_error = error.NoSpaceLeft;
        if (held_before) {
            f.node.applies_held = true;
            try f.append(1, 5);
            try expectApplied(&.{});
            f.node.applies_held = false;
            f.node.snapshot_policy.apply_budget_ns = std.time.ns_per_s;
            try f.tickUntilApplied(2);
        } else try f.append(1, 5);
        try expectApplied(&.{ 1, 2 });
        try testing.expect(f.node.persistStalled());

        // The entry would apply now, but something copies the store.
        g_fail_index = 0;
        const attempts = g_attempts;
        f.node.applies_held = true;
        for (0..200) |_| try f.node.tick();
        try expectApplied(&.{ 1, 2 });
        try testing.expectEqual(attempts, g_attempts);
        try testing.expect(f.node.persistStalled());

        f.node.applies_held = false;
        try f.tickUntilApplied(5);
        try expectApplied(&.{ 1, 2, 3, 4, 5 });
        try testing.expect(!f.node.persistStalled());
    }
}

var g_fts_creates: usize = 0;

fn countFtsCreates(_: *graph_store.GraphStore, _: []const u8, _: u64, op: cluster_replication.FtsApplyOp) anyerror!void {
    if (op == .create) g_fts_creates += 1;
}

test "PR-7: a node create that runs out of memory part-way is a local failure, and its retry still indexes the node" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var fixture: fx.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    cluster_replication.setFtsApplyHook(countFtsCreates);
    defer cluster_replication.setFtsApplyHook(null);

    // The second property is decoded after the node was created.
    const near = [_]f32{ 1.0, 0.5 };
    const props = [_]cluster_replication.Prop{
        .{ .key = "title", .value = .{ .String = "audit" } },
        .{ .key = "emb", .value = .{ .ExtValue = .{ .VectorF32 = .{ .dim = 2, .data = &near } } } },
    };
    const payload = try cluster_replication.serializeNodeCreate(a, "g1", &.{"AuditPr7"}, &props);
    defer a.free(payload);

    g_fts_creates = 0;
    var failures: usize = 0;
    const node_id: u64 = 900_001;
    while (true) : (failures += 1) {
        var failing = testing.FailingAllocator.init(a, .{ .fail_index = failures });
        if (cluster_replication.applyNodeCreatePayload(failing.allocator(), fixture.st, payload, node_id)) |id| {
            try testing.expectEqual(node_id, id);
            break;
        } else |err| try testing.expectEqual(error.OutOfMemory, err);
    }
    try testing.expect(failures > 1);
    try testing.expectEqual(@as(usize, 1), g_fts_creates);
}

test "PR-8: a node that halted its applies neither advances nor snapshots nor compacts its log" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture: fx.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    defer raft_apply.resetGlobalStore();
    defer raft_apply.resetApplyHaltForTesting();

    // The real halt: the record of which entries the store reflects is
    // damaged.
    const index_path = try std.fmt.allocPrint(testing.allocator, "{s}/raft_store.index", .{fixture.h.data_dir});
    defer testing.allocator.free(index_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = index_path, .data = "damaged" });
    raft_apply.setGlobalStore(fixture.st);
    try testing.expect(raft_apply.applyHalted());

    if (raft_apply.createSnapshotCallbackFn(testing.allocator, 9, 1)) |data| {
        testing.allocator.free(data);
        return error.HaltedStoreSnapshotted;
    } else |err| try testing.expectEqual(error.ReplicatedApplyHalted, err);

    var peers = peersOf(1);
    var f: Follower = undefined;
    try f.init(&peers);
    defer f.deinit();
    f.node.apply_callback = &raft_apply.applyCallbackFn;
    f.node.snapshot_create_callback = &raft_apply.createSnapshotCallbackFn;
    f.node.snapshot_policy = .{ .entries = 1, .bytes = 0 };
    try f.append(1, 3);
    for (0..100) |_| {
        try f.node.tick();
        sleepMs(1);
    }
    try testing.expectEqual(@as(u64, 0), f.node.appliedIndex());
    try testing.expectEqual(@as(u64, 0), f.node.snapshotIndex());
    try testing.expect(f.node.persistStalled());

    // What a restart does: the entries are still in the log and apply.
    raft_apply.resetApplyHaltForTesting();
    try f.tickUntilApplied(3);
}

// ---------------------------------------------------------------------------
// ST-1, last: it aborted the test process.
// ---------------------------------------------------------------------------

test "M3: a replicated DROP GRAPH refused because the graph is in use is retried, and applies once it is free" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture: fx.Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    raft_apply.setGlobalStore(fixture.st);
    defer raft_apply.resetGlobalStore();
    defer raft_apply.resetApplyHaltForTesting();
    const drop = raft_consensus.Command{ .schema_change = .{ .operation = .drop_graph, .graph = "g1", .schema = "" } };
    {
        const lock = graph_store.acquireGraphReadLock("g1");
        defer graph_store.releaseGraphLock(lock);
        try testing.expectError(error.ObjectInUse, raft_apply.applyCommand(testing.allocator, fixture.st, drop, 7));
    }
    try testing.expect(!raft_apply.applyHalted());
    testing.allocator.free(try raft_apply.applyCommand(testing.allocator, fixture.st, drop, 7));
    try testing.expect(!fixture.st.graphExists("g1"));
}

test "ST-1: out-of-range enum bytes are refused, not a panic" {
    const a = testing.allocator;
    const mutation = [_]u8{ 2, 0, 0, 0, 0, 200, 0 };
    const schema = [_]u8{ 3, 200, 0, 0, 0, 0 };
    const config = [_]u8{ 4, 200 } ++ [_]u8{0} ** 13;
    for ([_][]const u8{ &mutation, &schema, &config }) |bytes| {
        try testing.expectError(error.InvalidData, raft_consensus.deserializeCommand(bytes));
    }
    // And through a frame, whose sender has the token.
    try setEnv("GEODE_CLUSTER_TOKEN", token);
    defer _ = unsetenv("GEODE_CLUSTER_TOKEN");
    const framed = try rawFrame(a, token, &mutation);
    defer a.free(framed);
    const frame = try raft_consensus.decodeRaftFrame(a, framed);
    frame.deinit(a);
}
