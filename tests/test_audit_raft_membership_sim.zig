// Audit 2026-12-22, round 4, C1: a randomized run of 3 and 5 Raft nodes (the
// raft library's own, over its in-memory storage) with lost, late and
// reordered messages, partitions, crashes, emptied nodes and nodes rebuilt
// from a copy of another's files. What each node takes, counts, proposes and
// asks for is decided by `raft_membership`, the code the server runs. A
// committed entry must never be replaced and a term must never have two
// leaders, unless a majority is blank at once, which the runs avoid. Under
// the old rules (no id, no admission) the same runs lose confirmed writes.
// Round 5 adds the reviewer's modes (`Mode`): repeated and cut frames,
// snapshots, older copies, a rolling upgrade, a node that keeps its id only.
//
// CANARY: REQ=REQ-AUDIT-C1-CLUSTER-ID; FEATURE="DistributedCluster"; ASPECT=ModelCheck; STATUS=TESTED; TEST=tests/test_audit_raft_membership_sim.zig; OWNER=distributed; UPDATED=2026-12-23

const std = @import("std");
const testing = std.testing;
const raft_lib = @import("raft");
const geode = @import("geode");
const logging = @import("logging");
const membership = geode.distributed.raft_membership;
const Membership = membership.Membership;

const alloc = std.heap.smp_allocator;

const Violation = error{ CommittedEntryReplaced, TwoLeadersInOneTerm };

const Mode = struct {
    /// Frames arrive twice, and with fewer entries than were sent.
    frames: bool = false,
    /// Logs are compacted; a node behind gets a snapshot.
    snapshots: bool = false,
    /// A node is put back to an older copy of its own files, its hard state
    /// deleted as the README says.
    older_copy: bool = false,
    /// Every node begins with a build without these rules. Nobody loses
    /// anything until all are upgraded and the id is committed.
    rolling: bool = false,
    /// Half of the emptied nodes lose only the Raft directory: the id beside
    /// the store is still there.
    id_kept: bool = false,
};

/// `src` as its files would be copied.
fn cloneDisk(src: *raft_lib.InMemoryStorage) !raft_lib.InMemoryStorage {
    var d = raft_lib.InMemoryStorage.init(alloc);
    if (src.snapshot_data) |sd| {
        try d.saveSnapshotImpl(sd);
        d.snapshot_index = src.snapshot_index;
        d.snapshot_term = src.snapshot_term;
    }
    const last = try src.lastIndexImpl();
    if (last > src.snapshot_index) {
        const es = try src.entriesImpl(src.snapshot_index + 1, last + 1);
        defer raft_lib.freeEntries(alloc, es);
        try d.appendEntriesImpl(es);
    }
    return d;
}

const Older = struct {
    disk: raft_lib.InMemoryStorage,
    saved: membership.State,
    admitted: std.ArrayListUnmanaged(membership.Admission),
    owes_section: bool,

    fn deinit(self: *Older) void {
        self.disk.deinit();
        self.admitted.deinit(alloc);
    }
};

const Packet = struct { from: u64, to: u64, says: membership.Says, msg: raft_lib.Message };

const Node = struct {
    sim: *Sim,
    id: u64,
    peers: [4]u64 = undefined,
    disk: raft_lib.InMemoryStorage,
    /// `Membership` as its files would hold it.
    saved: membership.State = .{},
    saved_admitted: std.ArrayListUnmanaged(membership.Admission) = .empty,
    /// Emptied or copied, and not started since.
    replaced: bool = false,
    /// Runs a build without these rules.
    old_build: bool = false,
    /// The snapshot on disk was not restored yet.
    owes_section: bool = false,
    older: ?Older = null,
    raft: ?raft_lib.RaftNode = null,
    m: Membership = undefined,

    const vtable = raft_lib.Transport.VTable{ .send = &sendImpl };

    fn sendImpl(ptr: *anyopaque, to: u64, msg: raft_lib.Message) void {
        const self: *Node = @ptrCast(@alignCast(ptr));
        self.send(to, msg);
    }

    fn rules(self: *Node) bool {
        return self.sim.rules and !self.old_build;
    }

    /// A snapshot is u64 index | u64 hash of what is committed up to it |
    /// the membership section.
    fn restore(self: *Node) !void {
        const sd = self.disk.snapshot_data orelse return;
        const index = std.mem.readInt(u64, sd.data[0..8], .big);
        const known = self.sim.prefixes.items;
        if (index > known.len or known[index - 1] != std.mem.readInt(u64, sd.data[8..16], .big)) return Violation.CommittedEntryReplaced;
        if (self.rules() and sd.data.len > 16) try self.m.takeSnapshotSection(sd.data[16..]);
        self.save();
        self.owes_section = false;
    }

    fn snapshot(self: *Node) !void {
        const r = &self.raft.?;
        const at = r.log.applied;
        if (at <= r.log.snapshot_index) return;
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(alloc);
        var head: [16]u8 = undefined;
        std.mem.writeInt(u64, head[0..8], at, .big);
        std.mem.writeInt(u64, head[8..16], self.sim.prefixes.items[at - 1], .big);
        try data.appendSlice(alloc, &head);
        if (self.rules()) try self.m.snapshotSection(&data, alloc);
        try r.reportSnapshot(data.items);
    }

    fn keepCopy(self: *Node) !void {
        if (self.older) |*o| o.deinit();
        self.older = null;
        var disk = try cloneDisk(&self.disk);
        errdefer disk.deinit();
        self.older = .{ .disk = disk, .saved = self.saved, .admitted = try self.saved_admitted.clone(alloc), .owes_section = self.owes_section };
    }

    fn putCopyBack(self: *Node) !void {
        const o = &self.older.?;
        self.wipe();
        self.disk.deinit();
        self.disk = try cloneDisk(&o.disk);
        self.saved = o.saved;
        self.owes_section = o.owes_section;
        try self.saved_admitted.appendSlice(alloc, o.admitted.items);
        self.sim.copies += 1;
    }

    fn send(self: *Node, to: u64, msg: raft_lib.Message) void {
        if (self.rules() and msg == .request_vote and !self.m.asksForVotes(&self.raft.?)) return;
        const copy: raft_lib.Message = switch (msg) {
            .append_entries => |ae| blk: {
                var c = ae;
                const cut = self.sim.mode.frames and ae.entries.len > 1 and !self.sim.chance(4);
                const n = if (cut) 1 + self.sim.rng.random().uintLessThan(usize, ae.entries.len) else ae.entries.len;
                c.entries = raft_lib.dupeEntries(alloc, ae.entries[0..n]) catch unreachable;
                break :blk .{ .append_entries = c };
            },
            .install_snapshot => |is| blk: {
                var c = is;
                const kept = self.sim.arena.allocator();
                c.data = kept.dupe(u8, is.data) catch unreachable;
                c.config.voters = kept.dupe(u64, is.config.voters) catch unreachable;
                c.config.voters_outgoing = &.{};
                break :blk .{ .install_snapshot = c };
            },
            else => msg,
        };
        const says: membership.Says = if (self.rules()) self.m.says() else .{};
        self.sim.net.append(alloc, .{ .from = self.id, .to = to, .says = says, .msg = copy }) catch unreachable;
    }

    fn save(self: *Node) void {
        self.saved = self.m.state;
        self.saved_admitted.clearRetainingCapacity();
        self.saved_admitted.appendSlice(alloc, self.m.admitted.items) catch unreachable;
    }

    fn start(self: *Node) !void {
        self.m = try Membership.load(alloc, self.id, null);
        self.m.state = self.saved;
        try self.m.admitted.appendSlice(alloc, self.saved_admitted.items);
        const st = self.disk.storage();
        if (self.rules()) {
            try self.m.drawIfLost(st);
            self.save();
        }
        if (self.owes_section) try self.restore();
        self.replaced = false;
        try raft_lib_voteAtMissingTerm(st, self.id);
        var n: usize = 0;
        for (self.sim.nodes) |*o| if (o.id != self.id) {
            self.peers[n] = o.id;
            n += 1;
        };
        self.raft = try raft_lib.RaftNode.init(alloc, .{ .id = self.id, .peers = self.peers[0..n], .election_tick = 10, .heartbeat_tick = 2, .rng_seed = self.sim.rng.next() }, st);
        self.raft.?.setTransport(.{ .ptr = @ptrCast(self), .vtable = &vtable });
    }

    /// Everything not on disk is gone.
    fn stop(self: *Node) void {
        if (self.raft) |*r| r.deinit() else return;
        self.raft = null;
        self.m.deinit();
    }

    fn wipe(self: *Node) void {
        self.stop();
        self.replaced = true;
        self.disk.deinit();
        self.disk = raft_lib.InMemoryStorage.init(alloc);
        self.owes_section = false;
        self.saved = .{ .cluster = if (self.sim.mode.id_kept and self.sim.chance(2)) self.saved.cluster else 0 };
        self.saved_admitted.clearRetainingCapacity();
    }

    /// The README's "Rebuild one node": another node's files but the votes.
    fn copyFrom(self: *Node, o: *Node) !void {
        self.wipe();
        self.disk.deinit();
        self.disk = try cloneDisk(&o.disk);
        self.owes_section = o.owes_section;
        self.saved = o.saved;
        try self.saved_admitted.appendSlice(alloc, o.saved_admitted.items);
    }

    /// It gives no vote yet, or was replaced and has not run since.
    fn waits(self: *Node) bool {
        return self.replaced or self.saved.join != 0;
    }

    fn blank(self: *Node) bool {
        return self.saved.cluster == 0 and (self.disk.lastIndexImpl() catch 0) == 0;
    }

    fn receive(self: *Node, p: Packet) !void {
        const r = if (self.raft) |*r| r else return;
        var msg = p.msg;
        if (self.rules()) {
            const before = self.m.state.join;
            const take = try self.m.receive(r, p.from, p.says, &msg);
            self.save();
            // A crash between the number on disk and its first use.
            if (self.m.state.join != before and self.sim.chance(4)) return self.stop();
            if (!take) return;
        }
        r.step(p.from, msg) catch {};
        try self.drain();
        if (self.raft == null) return;
        if (self.rules()) {
            try self.m.received(r, p.says, msg);
            self.save();
        }
    }

    fn drain(self: *Node) !void {
        const r = &self.raft.?;
        const rd = try r.ready();
        try r.advancePersist();
        if (r.role == .leader) try self.sim.noteLeader(r.current_term, self.id);
        if (rd.snapshot != null) {
            self.owes_section = true;
            self.sim.installs += 1;
            // Killed after Raft holds the snapshot, before it is restored.
            if (self.sim.chance(6)) return self.stop();
            try self.restore();
        }
        for (rd.messages) |out| self.send(out.to, out.msg);
        for (rd.committed_entries) |e| {
            try self.sim.noteCommitted(e);
            if (self.rules()) if (membership.decode(e.data)) |entry| {
                try self.m.apply(entry);
                self.save();
            };
        }
        try geode.distributed.raft_consensus.RaftNode.advanceInner(r);
    }

    fn propose(self: *Node) !void {
        const r = &self.raft.?;
        if (r.role != .leader) return;
        if (self.rules()) while (try self.m.nextEntry(r, if (self.sim.anyOld()) 1 else membership.command_version)) |entry| {
            var buf: [22]u8 = undefined;
            r.propose(membership.encode(entry, &buf)) catch break;
            try self.m.noteProposed(entry);
        };
        if (self.sim.chance(3) and (!self.rules() or self.m.takesWritesNow(r))) {
            self.sim.writes += 1;
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, self.sim.writes, .big);
            r.propose(&buf) catch {};
        }
        try self.drain();
    }

    fn tick(self: *Node) !void {
        const r = if (self.raft) |*r| r else return;
        try r.tick(null);
        try self.drain();
        if (self.raft == null) return;
        try self.propose();
        if (self.raft != null and self.sim.mode.snapshots and self.sim.chance(40)) try self.snapshot();
    }
};

fn raft_lib_voteAtMissingTerm(st: raft_lib.Storage, id: u64) !void {
    return geode.distributed.raft_consensus.RaftNode.voteAtMissingTerm(st, id);
}

const Sim = struct {
    rules: bool,
    /// The operator replaces a node only while a majority of the others votes.
    gentle: bool,
    mode: Mode,
    rng: std.Random.DefaultPrng,
    nodes: []Node,
    net: std.ArrayListUnmanaged(Packet) = .empty,
    /// Hash and term of the entry committed at each index, from 1.
    committed: std.ArrayListUnmanaged([2]u64) = .empty,
    leaders: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    /// Bit i: node i+1 cannot be reached.
    cut: u8 = 0,
    writes: u64 = 0,
    commits: u64 = 0,
    losses: u64 = 0,
    admissions: u64 = 0,
    /// The cluster's id was committed.
    formed: bool = false,
    /// What snapshots in flight hold.
    arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator),
    /// Hash of everything committed up to each index, from 1.
    prefixes: std.ArrayListUnmanaged(u64) = .empty,
    installs: u64 = 0,
    copies: u64 = 0,

    fn anyOld(self: *Sim) bool {
        for (self.nodes) |*n| if (n.old_build) return true;
        return false;
    }

    fn chance(self: *Sim, one_in: u32) bool {
        return self.rng.random().uintLessThan(u32, one_in) == 0;
    }

    fn noteLeader(self: *Sim, term: u64, id: u64) !void {
        const got = try self.leaders.getOrPut(alloc, term);
        if (got.found_existing and got.value_ptr.* != id) return Violation.TwoLeadersInOneTerm;
        got.value_ptr.* = id;
    }

    fn noteCommitted(self: *Sim, e: raft_lib.Entry) !void {
        const value = [2]u64{ std.hash.Wyhash.hash(@intFromEnum(e.kind), e.data), e.term };
        if (e.index <= self.committed.items.len) {
            if (!std.meta.eql(self.committed.items[e.index - 1], value)) return Violation.CommittedEntryReplaced;
            return;
        }
        try testing.expectEqual(self.committed.items.len + 1, e.index);
        try self.committed.append(alloc, value);
        const before = if (self.prefixes.items.len > 0) self.prefixes.items[self.prefixes.items.len - 1] else 0;
        try self.prefixes.append(alloc, std.hash.Wyhash.hash(before, std.mem.asBytes(&value)));
        if (membership.decode(e.data)) |entry| {
            if (entry == .admit) self.admissions += 1 else self.formed = true;
        } else if (e.data.len > 0) self.commits += 1;
    }

    fn mayLose(self: *Sim) bool {
        if (self.mode.rolling and (self.anyOld() or !self.formed)) return false;
        // Never a majority blank, the one to be emptied counted; in half of
        // the runs, none that gives no vote yet either.
        var out: usize = 1;
        for (self.nodes) |*n| out += @intFromBool(n.blank() or (self.gentle and n.waits()));
        return self.commits > 0 and out * 2 <= self.nodes.len;
    }

    fn deliver(self: *Sim) !void {
        if (self.net.items.len == 0) return;
        const r = self.rng.random();
        // Mostly in order, sometimes much later.
        const span = if (self.chance(8)) self.net.items.len else @min(3, self.net.items.len);
        const p = self.net.orderedRemove(r.uintLessThan(usize, span));
        defer if (p.msg == .append_entries) raft_lib.freeEntries(alloc, @constCast(p.msg.append_entries.entries));
        if (self.mode.frames and self.chance(8)) {
            var again = p;
            if (p.msg == .append_entries) again.msg.append_entries.entries = try raft_lib.dupeEntries(alloc, p.msg.append_entries.entries);
            try self.net.append(alloc, again);
        }
        const a = (self.cut >> @intCast(p.from - 1)) & 1;
        const b = (self.cut >> @intCast(p.to - 1)) & 1;
        if (a != b and !self.chance(50)) return;
        if (self.chance(40)) return;
        try self.nodes[p.to - 1].receive(p);
    }

    fn disturb(self: *Sim) !void {
        const r = self.rng.random();
        const n = &self.nodes[r.uintLessThan(usize, self.nodes.len)];
        switch (r.uintLessThan(u8, if (self.mode.older_copy) 11 else 8)) {
            0, 1 => n.stop(),
            2, 3, 4 => if (n.raft == null) {
                if (n.old_build and self.commits > 5 and self.chance(3)) n.old_build = false;
                try n.start();
            },
            8 => {
                n.stop();
                try n.keepCopy();
                try n.start();
            },
            9, 10 => if (n.older != null and self.mayLose()) {
                self.losses += 1;
                try n.putCopyBack();
            },
            5 => self.cut = if (self.chance(2)) 0 else r.int(u8),
            6 => if (self.mayLose()) {
                self.losses += 1;
                n.wipe();
            },
            else => {
                const o = &self.nodes[r.uintLessThan(usize, self.nodes.len)];
                if (o == n or o.blank() or !self.mayLose()) return;
                self.losses += 1;
                try n.copyFrom(o);
            },
        }
    }

    fn deinit(self: *Sim) void {
        for (self.nodes) |*n| {
            n.stop();
            n.disk.deinit();
            n.saved_admitted.deinit(alloc);
            if (n.older) |*o| o.deinit();
        }
        self.prefixes.deinit(alloc);
        self.arena.deinit();
        for (self.net.items) |p| if (p.msg == .append_entries) raft_lib.freeEntries(alloc, @constCast(p.msg.append_entries.entries));
        self.net.deinit(alloc);
        self.committed.deinit(alloc);
        self.leaders.deinit(alloc);
    }
};

const Totals = struct { commits: u64 = 0, losses: u64 = 0, admissions: u64 = 0, installs: u64 = 0, copies: u64 = 0, healed: u64 = 0, unformed: u64 = 0, violations: u64 = 0 };

fn run(seed: u64, count: usize, rules: bool, mode: Mode, steps: usize, totals: *Totals) !void {
    var nodes: [5]Node = undefined;
    var sim: Sim = .{ .rules = rules, .gentle = seed % 2 == 0, .mode = mode, .rng = .init(seed), .nodes = nodes[0..count] };
    for (sim.nodes, 1..) |*n, id| n.* = .{ .sim = &sim, .id = id, .disk = raft_lib.InMemoryStorage.init(alloc), .old_build = mode.rolling };
    defer sim.deinit();
    // The last one starts late, if at all.
    for (sim.nodes[0 .. count - 1]) |*n| try n.start();
    for (0..steps) |_| {
        for (sim.nodes) |*n| if (sim.chance(12)) try n.tick();
        try sim.deliver();
        if (sim.chance(60)) try sim.disturb();
    }
    totals.installs += sim.installs;
    totals.copies += sim.copies;
    totals.commits += sim.commits;
    totals.losses += sim.losses;
    totals.admissions += sim.admissions;
    if (!rules) return;

    // All nodes back and connected: the cluster takes writes again, and every
    // node is admitted, without a manual step.
    sim.cut = 0;
    for (sim.nodes) |*n| if (n.old_build) {
        n.stop();
        n.old_build = false;
    };
    for (sim.nodes) |*n| if (n.raft == null) try n.start();
    const before = sim.commits;
    for (0..60_000) |i| {
        // One may still crash after it has drawn its number.
        for (sim.nodes) |*n| if (n.raft == null) try n.start();
        for (sim.nodes) |*n| if (sim.chance(12)) try n.tick();
        while (sim.net.items.len > 0) try sim.deliver();
        if (i % 100 == 0 and sim.commits > before + 3) {
            const waiting = for (sim.nodes) |*n| {
                if (n.m.state.join != 0 or n.m.state.cluster == 0) break true;
            } else false;
            if (!waiting) break;
        }
    } else {
        // The first leader stopped before the id was committed: README, "What
        // the rules cannot tell". No write was confirmed.
        if (!sim.formed) {
            try testing.expectEqual(@as(u64, 0), sim.commits);
            totals.unformed += 1;
            return;
        }
        // A majority waits: nobody can admit it, and nothing was lost.
        var waiting: usize = 0;
        for (sim.nodes) |*n| waiting += @intFromBool(n.m.state.join != 0 or n.blank());
        if (sim.gentle or waiting * 2 < count) {
            for (sim.nodes) |*n| std.debug.print("  node {d}: {any} term {d} vote {?d} last {d} commit {d} cluster {d} join {d} seen {any}\n", .{ n.id, n.raft.?.role, n.raft.?.current_term, n.raft.?.voted_for, n.raft.?.log.lastIndex(), n.raft.?.log.committed, n.m.state.cluster, n.m.state.join, n.m.state });
            return error.StaysStuck;
        }
        return;
    }
    totals.healed += 1;
}

fn runs(rules: bool, mode: Mode, seeds: usize) !Totals {
    var t: Totals = .{};
    for (0..seeds) |seed| for ([_]usize{ 3, 5 }) |count| {
        run(seed, count, rules, mode, 6_000, &t) catch |err| switch (err) {
            Violation.CommittedEntryReplaced, Violation.TwoLeadersInOneTerm => {
                t.violations += 1;
                if (rules) {
                    std.debug.print("seed {d}, {d} nodes: {s}\n", .{ seed, count, @errorName(err) });
                    return err;
                }
            },
            else => {
                std.debug.print("seed {d}, {d} nodes: {s}\n", .{ seed, count, @errorName(err) });
                return err;
            },
        };
    };
    return t;
}

fn quiet() void {
    testing.log_level = .err;
    logging.init(.{ .level = .fatal });
    logging.setLevel(.fatal);
}

test "C1: no confirmed write is lost and no term has two leaders, whatever single nodes lose" {
    quiet();
    const t = try runs(true, .{}, 1_500);
    std.debug.print("{any}\n", .{t});
    try testing.expect(t.commits > 10_000);
    try testing.expect(t.losses > 1_000);
    try testing.expect(t.admissions > 1_000);
    // Every gentle run that formed a cluster, or `run` has failed.
    try testing.expect(t.healed + t.unformed >= 1_500);
    try testing.expect(t.unformed < 300);
}

test "C1: under the old rules the same runs lose confirmed writes" {
    quiet();
    const t = try runs(false, .{}, 300);
    std.debug.print("{any}\n", .{t});
    try testing.expect(t.violations > 0);
}

test "round 5: the same with repeated and cut frames, snapshots, older copies, a rolling upgrade and an id kept without its log" {
    quiet();
    const Case = struct { name: []const u8, mode: Mode, losses: u64 };
    for ([_]Case{
        .{ .name = "repeated and cut frames", .mode = .{ .frames = true }, .losses = 1_000 },
        .{ .name = "snapshots", .mode = .{ .frames = true, .snapshots = true }, .losses = 1_000 },
        .{ .name = "older copies", .mode = .{ .frames = true, .snapshots = true, .older_copy = true }, .losses = 1_000 },
        .{ .name = "id kept, log gone", .mode = .{ .frames = true, .snapshots = true, .id_kept = true }, .losses = 1_000 },
        .{ .name = "rolling upgrade", .mode = .{ .frames = true, .snapshots = true, .rolling = true, .id_kept = true }, .losses = 100 },
    }) |case| {
        const t = runs(true, case.mode, 1_500) catch |err| {
            std.debug.print("{s}: {s}\n", .{ case.name, @errorName(err) });
            return err;
        };
        std.debug.print("{s}: {any}\n", .{ case.name, t });
        try testing.expect(t.commits > 10_000 and t.losses > case.losses and t.admissions > case.losses / 10);
        if (case.mode.snapshots) try testing.expect(t.installs > 1_000);
        if (case.mode.older_copy) try testing.expect(t.copies > 1_000);
        try testing.expect(t.healed + t.unformed >= 1_500);
        try testing.expect(t.unformed < 300);
    }
}
