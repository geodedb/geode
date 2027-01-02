// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros
//
// CANARY: REQ=REQ-AUDIT-C1-CLUSTER-ID; FEATURE="DistributedCluster"; ASPECT=ClusterIdAndAdmission; STATUS=TESTED; TEST=tests/test_audit_raft_membership_sim.zig; OWNER=distributed; UPDATED=2026-12-23
//! Which nodes may elect a leader and whose acknowledgements commit.
//!
//! Raft relies on what a node acknowledged or voted never being lost. A node
//! whose Raft directory was emptied or replaced breaks that, and a majority
//! that counts it can lose confirmed writes. So:
//!
//! - The first leader gives the cluster a random id, as a log entry. A node
//!   has the id once that entry is committed. Nodes with different ids
//!   exchange nothing. An id that is not committed refuses nobody.
//! - A node with no log, no snapshot and no id is blank. It votes only for a
//!   blank candidate, and for none once it has heard a node with an id.
//! - A blank node that gets entries from a leader it did not vote for, and a
//!   node that knows it lost entries or its votes, draws a random join
//!   number, durably, before anything else. Its frames carry the number. Until
//!   it is admitted it gives no vote and does not stand, and a leader counts
//!   its acknowledgements only up to what is committed without them.
//! - The leader admits it with a log entry that names the number. The node
//!   votes again once it has applied that entry: proposed after the loss and
//!   committed without this node, the entry is on a majority, so no vote or
//!   acknowledgement from before the loss can win or be missed any more.
//!
//! The decisions are functions of `State` and what a frame says, used by
//! `RaftNode` and by the simulation alike.

const std = @import("std");
const Allocator = std.mem.Allocator;
const raft_lib = @import("raft");
const raft_skip = @import("raft_skip.zig");
const logging = @import("logging");
const Attr = logging.Attr;
const log = logging.scoped("raft_membership");

/// What a frame says of its sender. Zeros from a build older than this.
pub const Says = struct {
    /// The committed cluster id (0: none).
    cluster: u64 = 0,
    /// The number the sender waits to be admitted with (0: it need not).
    join: u64 = 0,
};

pub const Admission = struct { node: u64, number: u64 };

/// The version the entries below need (`raft_consensus.COMMAND_VERSION`).
pub const command_version: u32 = 2;

pub const Entry = union(enum) {
    cluster_id: u64,
    admit: Admission,
};

const tag_cluster_id: u8 = 9;
const tag_admit: u8 = 10;
const tag_versioned: u8 = 8;

/// tag 8 | version 2 | tag | u64 (BE), as `raft_consensus.versionedCommand`.
pub fn encode(entry: Entry, buf: *[22]u8) []const u8 {
    buf[0] = tag_versioned;
    std.mem.writeInt(u32, buf[1..5], command_version, .big);
    switch (entry) {
        .cluster_id => |id| {
            buf[5] = tag_cluster_id;
            std.mem.writeInt(u64, buf[6..14], id, .big);
            return buf[0..14];
        },
        .admit => |a| {
            buf[5] = tag_admit;
            std.mem.writeInt(u64, buf[6..14], a.node, .big);
            std.mem.writeInt(u64, buf[14..22], a.number, .big);
            return buf[0..22];
        },
    }
}

/// Null: a command of another kind.
pub fn decode(data: []const u8) ?Entry {
    if (data.len < 14 or data[0] != tag_versioned) return null;
    switch (data[5]) {
        tag_cluster_id => return if (data.len == 14) .{ .cluster_id = std.mem.readInt(u64, data[6..14], .big) } else null,
        tag_admit => return if (data.len == 22) .{ .admit = .{
            .node = std.mem.readInt(u64, data[6..14], .big),
            .number = std.mem.readInt(u64, data[14..22], .big),
        } } else null,
        else => return null,
    }
}

pub const State = struct {
    cluster: u64 = 0,
    join: u64 = 0,

    pub fn says(self: State) Says {
        return .{ .cluster = self.cluster, .join = self.join };
    }
};

/// Two committed ids that differ.
pub fn otherCluster(own: State, sender: Says) bool {
    return own.cluster != 0 and sender.cluster != 0 and own.cluster != sender.cluster;
}

/// `last_index`: of the log, a snapshot's index if it is compacted to it.
pub fn blank(own: State, last_index: u64) bool {
    return own.cluster == 0 and last_index == 0;
}

/// Whether a (pre-)vote request is given to Raft, which may still refuse it.
pub fn mayVote(own: State, last_index: u64, heard_cluster: bool, candidate: Says, candidate_last_index: u64) bool {
    if (otherCluster(own, candidate) or own.join != 0 or candidate.join != 0) return false;
    if (!blank(own, last_index)) return true;
    return !heard_cluster and candidate.cluster == 0 and candidate_last_index == 0;
}

/// Whether this node asks for votes.
pub fn mayStand(own: State, last_index: u64, heard_cluster: bool) bool {
    return own.join == 0 and !(blank(own, last_index) and heard_cluster);
}

pub const FromLeader = enum {
    take,
    /// `drawNumber` first: this node may have been part of the cluster.
    draw_number,
    refuse,
};

/// What to do with entries or a snapshot from `leader`. `voted_for_it`: this
/// node's vote of the leader's term, which it still has, is the leader's: then
/// it lost nothing since.
pub fn onLeader(own: State, last_index: u64, leader: Says, voted_for_it: bool) FromLeader {
    if (otherCluster(own, leader) or leader.join != 0) return .refuse;
    if (own.join != 0 or last_index != 0) return .take;
    return if (own.cluster == 0 and voted_for_it) .take else .draw_number;
}

/// How far the leader counts an acknowledgement up to `match`.
pub fn countedMatch(sender: Says, match: u64, committed: u64) u64 {
    return if (sender.join != 0) @min(match, committed) else match;
}

/// A leader's log, as far as it matters whether the cluster has an id.
pub const LogKind = enum {
    /// Nothing but what a new leader writes: a cluster is being formed.
    forming,
    /// The same with an id that is not committed.
    forming_with_id,
    /// Entries, and no id: the cluster is older than ids.
    older,
    older_with_id,
};

/// Whether the leader proposes an id. In a cluster older than ids, only once
/// every node understands the entry.
pub fn proposesId(own: State, kind: LogKind, cluster_version: u32) bool {
    if (own.cluster != 0) return false;
    return switch (kind) {
        .forming => true,
        .forming_with_id, .older_with_id => false,
        .older => cluster_version >= command_version,
    };
}

/// The id an older cluster's leader proposes, taken from one peer after the
/// other: `known` so far (0: none, so a new one), `said` by this peer. Null:
/// not now. This node may be the one that missed the entry, in a build that
/// skipped it, and a second id would split the cluster; so every peer is
/// asked, and one with an id must hold this log.
pub fn idForOlder(known: u64, said: u64, match: u64, committed: u64) ?u64 {
    if (said == 0) return known;
    if (known != 0 and known != said) return null;
    return if (committed > 0 and match >= committed) said else null;
}

/// Whether the leader takes writes. Not before the id is committed, or a
/// node that lost them could not tell.
pub fn takesWrites(own: State, kind: LogKind) bool {
    return own.cluster != 0 or kind == .older or kind == .older_with_id;
}

/// Never 0.
pub fn randomNumber() u64 {
    while (true) {
        var bytes: [8]u8 = undefined;
        std.Io.Threaded.global_single_threaded.io().random(&bytes);
        const n = std.mem.readInt(u64, &bytes, .big);
        if (n != 0) return n;
    }
}

/// `State` with the admissions of all nodes, on disk: in the Raft directory
/// and, the id only, beside the store. Under the Raft node's `inner_mutex`;
/// `says` and `snapshotSection` from any thread.
pub const Membership = struct {
    allocator: Allocator,
    node_id: u64,
    dirs: ?Dirs,
    mutex: std.Io.Mutex = .init,
    state: State = .{},
    /// The last admission of each node.
    admitted: std.ArrayListUnmanaged(Admission) = .empty,
    /// What each peer's last frame said. Under the Raft node's `inner_mutex`,
    /// like the rest below.
    peers: std.ArrayListUnmanaged(struct { id: u64, says: Says }) = .empty,
    /// The other cluster a frame named (0: none since the last good one).
    other_cluster: std.atomic.Value(u64) = .init(0),
    other_cluster_from: u64 = 0,
    /// This node is blank and a peer with a log asked for its vote.
    waits_for_leader: std.atomic.Value(bool) = .init(false),
    /// The term this node leads in, and what its log was at the last look.
    led_term: u64 = 0,
    led_kind: LogKind = .forming,
    /// Admissions proposed in `led_term`.
    proposed: std.ArrayListUnmanaged(Admission) = .empty,

    pub const Dirs = struct { raft: []const u8, data: []const u8 };
    pub const raft_file = "membership";
    pub const data_file = "raft_store.cluster";
    const header = "geode-raft-membership 1";

    /// `dirs` null: nothing is kept (tests).
    pub fn load(allocator: Allocator, node_id: u64, dirs: ?Dirs) !Membership {
        var self: Membership = .{ .allocator = allocator, .node_id = node_id, .dirs = null };
        errdefer self.deinit();
        const d = dirs orelse return self;
        try self.read(d.raft, raft_file);
        var with_store: Membership = .{ .allocator = allocator, .node_id = node_id, .dirs = null };
        defer with_store.deinit();
        try with_store.read(d.data, data_file);
        const stores = with_store.state.cluster;
        if (self.state.cluster == 0) {
            // Stopped between the two files, or a Raft directory that was
            // emptied (`drawIfLost`).
            self.state.cluster = stores;
        } else if (stores != 0 and stores != self.state.cluster) {
            log.err("raft: the store in this data directory belongs to another cluster than its Raft log", &.{
                Attr.uint("log_cluster", self.state.cluster),
                Attr.uint("store_cluster", stores),
            });
            return error.RaftStoreNotThisLog;
        }
        const raft = try allocator.dupe(u8, d.raft);
        errdefer allocator.free(raft);
        self.dirs = .{ .raft = raft, .data = try allocator.dupe(u8, d.data) };
        return self;
    }

    pub fn deinit(self: *Membership) void {
        if (self.dirs) |d| {
            self.allocator.free(d.raft);
            self.allocator.free(d.data);
        }
        self.admitted.deinit(self.allocator);
        self.peers.deinit(self.allocator);
        self.proposed.deinit(self.allocator);
        self.* = undefined;
    }

    fn lock(self: *Membership) void {
        self.mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
    }

    fn unlock(self: *Membership) void {
        self.mutex.unlock(std.Io.Threaded.global_single_threaded.io());
    }

    pub fn says(self: *Membership) Says {
        self.lock();
        defer self.unlock();
        return self.state.says();
    }

    /// Draw a join number, on disk before it is used. A new loss voids an
    /// earlier admission. `why` is for the log.
    pub fn drawNumber(self: *Membership, number: u64, why: []const u8) !void {
        self.lock();
        defer self.unlock();
        try self.change(.{ .cluster = self.state.cluster, .join = number }, null);
        log.warn("raft: this node gives no vote and does not stand for election until the cluster has admitted it again; that needs a majority of the other nodes and no manual step", &.{
            Attr.uint("node_id", self.node_id),
            Attr.string("why", why),
        });
    }

    /// The effect of a committed `entry`, on disk when it returns.
    pub fn apply(self: *Membership, entry: Entry) !void {
        self.lock();
        defer self.unlock();
        switch (entry) {
            .cluster_id => |id| try self.takeCluster(id),
            .admit => |a| {
                const mine = a.node == self.node_id and a.number == self.state.join;
                if (self.admissionOf(a.node) != a.number or mine)
                    try self.change(.{ .cluster = self.state.cluster, .join = if (mine) 0 else self.state.join }, a);
                if (mine) log.info("raft: this node is admitted: it votes again", &.{Attr.uint("node_id", self.node_id)});
            },
        }
    }

    /// The id a leader's frame names, when this node has all the leader has
    /// committed and yet none: an older build skipped the entry.
    pub fn learnCluster(self: *Membership, id: u64) !void {
        self.lock();
        defer self.unlock();
        try self.takeCluster(id);
    }

    /// The first id counts: a cluster has one.
    fn takeCluster(self: *Membership, id: u64) !void {
        if (self.state.cluster != 0 or id == 0) return;
        try self.change(.{ .cluster = id, .join = self.state.join }, null);
        log.info("raft: this node belongs to the cluster", &.{ Attr.uint("node_id", self.node_id), Attr.uint("cluster_id", id) });
    }

    pub fn isAdmitted(self: *Membership, a: Admission) bool {
        self.lock();
        defer self.unlock();
        return self.admissionOf(a.node) == a.number;
    }

    fn admissionOf(self: *const Membership, node: u64) u64 {
        for (self.admitted.items) |a| if (a.node == node) return a.number;
        return 0;
    }

    /// Nothing changes in memory unless the files are written.
    fn change(self: *Membership, state: State, admission: ?Admission) !void {
        var next: std.ArrayListUnmanaged(Admission) = .empty;
        errdefer next.deinit(self.allocator);
        try next.ensureTotalCapacity(self.allocator, self.admitted.items.len + 1);
        for (self.admitted.items) |a| if (admission == null or a.node != admission.?.node) next.appendAssumeCapacity(a);
        if (admission) |a| next.appendAssumeCapacity(a);
        try self.write(state, next.items);
        self.admitted.deinit(self.allocator);
        self.admitted = next;
        self.state = state;
    }

    fn write(self: *Membership, state: State, admitted: []const Admission) !void {
        const d = self.dirs orelse return;
        var text: std.ArrayListUnmanaged(u8) = .empty;
        defer text.deinit(self.allocator);
        // The store's copy first: a log that names a cluster has a store
        // that does.
        if (state.cluster != self.state.cluster) {
            try text.print(self.allocator, header ++ "\n{x} 0\n", .{state.cluster});
            try self.seal(&text);
            try raft_skip.writeDurable(d.data, data_file, text.items);
            text.clearRetainingCapacity();
        }
        try text.print(self.allocator, header ++ "\n{x} {x}\n", .{ state.cluster, state.join });
        for (admitted) |a| try text.print(self.allocator, "{x} {x}\n", .{ a.node, a.number });
        try self.seal(&text);
        try raft_skip.writeDurable(d.raft, raft_file, text.items);
    }

    fn seal(self: *Membership, text: *std.ArrayListUnmanaged(u8)) !void {
        try text.print(self.allocator, "crc {x:0>8}\n", .{std.hash.Crc32.hash(text.items)});
    }

    fn read(self: *Membership, dir: []const u8, name: []const u8) !void {
        const path = try std.fs.path.join(self.allocator, &.{ dir, name });
        defer self.allocator.free(path);
        const io = std.Io.Threaded.global_single_threaded.io();
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, self.allocator, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer self.allocator.free(text);
        self.parse(text) catch |err| {
            if (err == error.OutOfMemory) return err;
            log.err("raft: the file that says which cluster this node belongs to is damaged", &.{Attr.string("path", path)});
            return error.RaftStoreBaseDamaged;
        };
    }

    fn parse(self: *Membership, text: []const u8) !void {
        const crc_at = std.mem.lastIndexOf(u8, text, "crc ") orelse return error.Damaged;
        if (try std.fmt.parseInt(u32, std.mem.trimEnd(u8, text[crc_at + 4 ..], "\n"), 16) != std.hash.Crc32.hash(text[0..crc_at])) return error.Damaged;
        var lines = std.mem.tokenizeScalar(u8, text[0..crc_at], '\n');
        if (!std.mem.eql(u8, lines.next() orelse "", header)) return error.Damaged;
        const first = try pair(lines.next() orelse return error.Damaged);
        self.state = .{ .cluster = first[0], .join = first[1] };
        while (lines.next()) |line| {
            const p = try pair(line);
            try self.admitted.append(self.allocator, .{ .node = p[0], .number = p[1] });
        }
    }

    fn pair(line: []const u8) ![2]u64 {
        var fields = std.mem.splitScalar(u8, line, ' ');
        const a = try std.fmt.parseInt(u64, fields.next() orelse "", 16);
        const b = try std.fmt.parseInt(u64, fields.next() orelse "", 16);
        return .{ a, b };
    }

    /// Before the Raft node is made: a node that lost its log, or whose log
    /// is newer than its hard state (files copied from another node, or the
    /// hard state removed on purpose), draws a number.
    pub fn drawIfLost(self: *Membership, storage: raft_lib.Storage) !void {
        const last = try storage.lastIndex();
        const state = self.currentState();
        if (last == 0) {
            if (state.cluster != 0 and state.join == 0) try self.drawNumber(randomNumber(), "its Raft log is gone");
            return;
        }
        if ((try storage.loadHardState()).current_term < try storage.term(last)) try self.drawNumber(randomNumber(), "its Raft directory is a copy without the votes that belong to it");
    }

    fn currentState(self: *Membership) State {
        self.lock();
        defer self.unlock();
        return self.state;
    }

    fn heardCluster(self: *const Membership) bool {
        for (self.peers.items) |p| if (p.says.cluster != 0) return true;
        return false;
    }

    /// Whether `msg`, whose frame said `sender`, is stepped into `raft`; an
    /// acknowledgement that does not count is cut. An error: nothing may be
    /// stepped, the sender repeats it.
    pub fn receive(self: *Membership, raft: *raft_lib.RaftNode, from: u64, sender: Says, msg: *raft_lib.Message) !bool {
        const peer = for (self.peers.items) |*p| {
            if (p.id == from) break p;
        } else blk: {
            const p = try self.peers.addOne(self.allocator);
            p.id = from;
            break :blk p;
        };
        peer.says = sender;
        const own = self.currentState();
        if (otherCluster(own, sender)) {
            self.other_cluster_from = from;
            if (self.other_cluster.swap(sender.cluster, .acq_rel) != sender.cluster) log.err("raft: a node of ANOTHER cluster is configured as a peer: the two exchange no votes and no entries. If this node's data directory was replaced or restored from elsewhere, put the right one back; otherwise correct the peer list. Delete neither directory before you know which one holds your data (src/distributed/README.md, \"Cluster id\")", &.{
                Attr.uint("node_id", self.node_id),
                Attr.uint("cluster_id", own.cluster),
                Attr.uint("peer", from),
                Attr.uint("peer_cluster_id", sender.cluster),
            });
            return false;
        }
        if (self.other_cluster_from == from) self.other_cluster.store(0, .release);
        const last = raft.log.lastIndex();
        switch (msg.*) {
            .request_vote => |rv| {
                if (mayVote(own, last, self.heardCluster(), sender, rv.last_log_index)) return true;
                if (blank(own, last) and !self.waits_for_leader.swap(true, .acq_rel)) log.warn("raft: this node has no log and gives no vote to a node that has one, because it cannot tell whether it was emptied. It joins by itself once the others elect a leader. If they cannot, start the node that is missing; if that one is lost for good, follow \"A majority is lost\" in src/distributed/README.md. Empty no node", &.{
                    Attr.uint("node_id", self.node_id),
                    Attr.uint("candidate", from),
                });
                return false;
            },
            .request_vote_response => return sender.join == 0 and mayStand(own, last, self.heardCluster()),
            .append_entries => |ae| return self.receiveFromLeader(raft, own, last, ae.leader_id, ae.term, sender),
            .install_snapshot => |is| return self.receiveFromLeader(raft, own, last, is.leader_id, is.term, sender),
            .append_entries_response => |*r| {
                if (sender.join == 0) return true;
                if (r.success) {
                    r.match_index = countedMatch(sender, r.match_index, raft.log.committed);
                } else if (raft.replication_state) |*rs| if (rs.peers.getPtr(from)) |progress| {
                    // It may have lost what it once acknowledged.
                    progress.match_index = 0;
                };
                return true;
            },
            else => return true,
        }
    }

    /// For the status: why this node has no part in elections, or null.
    pub fn trouble(self: *Membership) ?[]const u8 {
        if (self.other_cluster.load(.acquire) != 0) return "RaftOtherCluster";
        if (self.says().join != 0) return "RaftNotAdmitted";
        if (self.waits_for_leader.load(.acquire)) return "RaftNodeWithoutLog";
        return null;
    }

    fn receiveFromLeader(self: *Membership, raft: *raft_lib.RaftNode, own: State, last: u64, leader: u64, term: u64, sender: Says) !bool {
        // Raft answers with its term.
        if (term < raft.current_term) return !blank(own, last);
        self.waits_for_leader.store(false, .release);
        switch (onLeader(own, last, sender, raft.current_term == term and raft.voted_for == leader)) {
            .take => return true,
            .refuse => return false,
            .draw_number => {
                try self.drawNumber(randomNumber(), "it has no log, and the cluster it is configured in has one");
                return true;
            },
        }
    }

    /// After `raft` took a leader's append: this node has everything the
    /// leader had committed, the id too.
    pub fn received(self: *Membership, raft: *raft_lib.RaftNode, sender: Says, msg: raft_lib.Message) !void {
        if (msg != .append_entries) return;
        const ae = msg.append_entries;
        if (sender.cluster == 0 or ae.leader_commit == 0 or ae.term != raft.current_term or raft.leader_id != ae.leader_id) return;
        if (raft.log.applied < ae.leader_commit or !raft.log.matchTerm(ae.prev_log_index, ae.prev_log_term)) return;
        if (self.currentState().cluster == 0) try self.learnCluster(sender.cluster);
    }

    /// Whether a (pre-)vote request of this node goes out.
    pub fn asksForVotes(self: *Membership, raft: *raft_lib.RaftNode) bool {
        return mayStand(self.currentState(), raft.log.lastIndex(), self.heardCluster());
    }

    /// The entry the leader `raft` has to propose next, or null.
    /// `cluster_version`: what every peer understands.
    pub fn nextEntry(self: *Membership, raft: *raft_lib.RaftNode, cluster_version: u32) !?Entry {
        if (raft.role != .leader) return null;
        const own = self.currentState();
        if (self.led_term != raft.current_term) {
            self.led_kind = if (own.cluster != 0) .older_with_id else try logKind(raft);
            self.proposed.clearRetainingCapacity();
            self.led_term = raft.current_term;
        }
        if (own.cluster == 0) {
            if (!proposesId(own, self.led_kind, cluster_version)) return null;
            if (self.led_kind == .forming) return .{ .cluster_id = randomNumber() };
            const progress = if (raft.replication_state) |*rs| &rs.peers else return null;
            var known: u64 = 0;
            var it = progress.iterator();
            while (it.next()) |kv| {
                const said = for (self.peers.items) |p| {
                    if (p.id == kv.key_ptr.*) break p.says.cluster;
                } else return null;
                known = idForOlder(known, said, kv.value_ptr.match_index, raft.log.committed) orelse return null;
            }
            return .{ .cluster_id = if (known != 0) known else randomNumber() };
        }
        for (self.peers.items) |p| {
            const a: Admission = .{ .node = p.id, .number = p.says.join };
            if (a.number == 0 or self.isAdmitted(a)) continue;
            const already = for (self.proposed.items) |o| {
                if (std.meta.eql(o, a)) break true;
            } else false;
            if (!already) return .{ .admit = a };
        }
        return null;
    }

    /// `entry`, from `nextEntry`, is in the leader's log.
    pub fn noteProposed(self: *Membership, entry: Entry) !void {
        switch (entry) {
            .cluster_id => self.led_kind = if (self.led_kind == .older) .older_with_id else .forming_with_id,
            // Proposed twice at worst.
            .admit => |a| try self.proposed.append(self.allocator, a),
        }
    }

    /// Whether the leader `raft` takes client writes: `nextEntry` has looked
    /// at its log in this term.
    pub fn takesWritesNow(self: *Membership, raft: *const raft_lib.RaftNode) bool {
        const own = self.currentState();
        return own.cluster != 0 or (self.led_term == raft.current_term and takesWrites(own, self.led_kind));
    }

    fn logKind(raft: *raft_lib.RaftNode) !LogKind {
        const l = &raft.log;
        var kind: LogKind = if (l.snapshot_index > 0) .older else .forming;
        var next = l.snapshot_index + 1;
        const last = l.lastIndex();
        while (next <= last) {
            // An applied id would be known.
            if (kind == .older) next = @max(next, l.applied + 1);
            if (next > last) break;
            const hi = @min(last + 1, next + 64);
            const entries = try l.slice(next, hi);
            defer raft_lib.freeEntries(raft.allocator, entries);
            for (entries) |e| {
                if (e.kind != .normal) continue;
                const entry = decode(e.data) orelse {
                    kind = .older;
                    continue;
                };
                if (entry == .cluster_id) return if (kind == .older) .older_with_id else .forming_with_id;
            }
            next = hi;
        }
        return kind;
    }

    /// What a snapshot carries: u64 id | u16 count | (u64 node, u64 number)*,
    /// big-endian.
    pub fn snapshotSection(self: *Membership, out: *std.ArrayList(u8), allocator: Allocator) !void {
        self.lock();
        defer self.unlock();
        var b8: [8]u8 = undefined;
        std.mem.writeInt(u64, &b8, self.state.cluster, .big);
        try out.appendSlice(allocator, &b8);
        var b2: [2]u8 = undefined;
        std.mem.writeInt(u16, &b2, @intCast(self.admitted.items.len), .big);
        try out.appendSlice(allocator, &b2);
        for (self.admitted.items) |a| {
            std.mem.writeInt(u64, &b8, a.node, .big);
            try out.appendSlice(allocator, &b8);
            std.mem.writeInt(u64, &b8, a.number, .big);
            try out.appendSlice(allocator, &b8);
        }
    }

    /// Take what a restored snapshot carries: it stands for the entries it
    /// covers. Can be repeated.
    pub fn takeSnapshotSection(self: *Membership, section: []const u8) !void {
        if (sectionLen(section) != section.len) return error.InvalidSnapshot;
        try self.apply(.{ .cluster_id = std.mem.readInt(u64, section[0..8], .big) });
        var pos: usize = 10;
        while (pos < section.len) : (pos += 16) try self.apply(.{ .admit = .{
            .node = std.mem.readInt(u64, section[pos..][0..8], .big),
            .number = std.mem.readInt(u64, section[pos + 8 ..][0..8], .big),
        } });
    }
};

/// The length of the membership section `bytes` begins with, or null.
pub fn sectionLen(bytes: []const u8) ?usize {
    if (bytes.len < 10) return null;
    const len = 10 + 16 * @as(usize, std.mem.readInt(u16, bytes[8..10], .big));
    return if (len <= bytes.len) len else null;
}

/// This process's, for the frames and snapshots it makes. Set while the
/// cluster runs.
var process: std.atomic.Value(?*Membership) = .init(null);

pub fn current() ?*Membership {
    return process.load(.acquire);
}

pub fn setCurrent(m: ?*Membership) void {
    process.store(m, .release);
}

pub fn currentSays() Says {
    return if (current()) |m| m.says() else .{};
}
