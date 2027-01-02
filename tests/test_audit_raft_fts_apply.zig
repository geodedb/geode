// Audit 2026-12-22, round 4, I1: a Raft entry whose full-text index write
// fails must not count as applied, and applying it again must leave the index
// as if nothing had failed. The hooks logged the error and went on, and
// geode.fts.rebuild is refused in a cluster, so the index differed for good.
//
// Real store, index engine and executor; the failures are the process's own:
// memory (an allocator that refuses the apply thread), file size and
// descriptor limits. Also the entries that write no index (schema, config).
//
// CANARY: REQ=REQ-AUDIT-I1-FTS-APPLY-ERRORS; FEATURE="DistributedCluster"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_raft_fts_apply.zig; OWNER=distributed; UPDATED=2026-12-23

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const logging = @import("logging");
const test_scratch = @import("test_scratch.zig");
const Fault = @import("fault_allocator.zig").Fault;

const execution = geode.execution;
const graph_store = geode.graph_store;
const GraphStore = graph_store.GraphStore;
const raft_apply = geode.distributed.raft_apply;
const cr = geode.distributed.cluster_replication;
const Command = geode.distributed.raft_consensus.Command;
const Mutation = @FieldType(geode.distributed.raft_consensus.GraphMutation, "mutation_type");

const G = graph_store.DEFAULT_GRAPH_NAME;

var fault: Fault = .{};

const How = union(enum) {
    none,
    /// One allocation refused, or that one and every later one.
    oom: usize,
    oom_from: usize,
    /// No file may grow; no descriptor; no thread.
    no_space,
    no_descriptors,
    no_threads,
};

const Env = struct {
    root: test_scratch.ScratchDir,
    dir: []u8,
    st: *GraphStore,
    index: u64 = 1_000,
    word: u64 = 0,

    fn init(self: *Env) !void {
        logging.init(.{ .level = .fatal });
        logging.setLevel(.fatal);
        fault = .{};
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        self.root = try test_scratch.ScratchDir.create("audit-raft-fts");
        errdefer self.root.remove();
        self.dir = try std.fmt.allocPrint(testing.allocator, "{s}/data", .{self.root.path()});
        graph_store.setDataDirOverride(testing.allocator, self.dir);
        self.index = 1_000;
        self.word = 0;
        try self.open();
    }

    fn open(self: *Env) !void {
        self.st = try graph_store.initGlobalStore(testing.allocator, self.dir);
        fault.use(self.st, graph_store.getGlobalAdapter().?);
        try self.st.loadFromFile();
        _ = try execution.ensureCatalogInstance(testing.allocator);
        raft_apply.setGlobalStore(self.st);
        execution.fts_index_ops.registerFtsApplyHook();
    }

    fn close() void {
        raft_apply.resetGlobalStore();
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
    }

    fn restart(self: *Env) !void {
        close();
        try self.open();
    }

    fn deinit(self: *Env) void {
        close();
        graph_store.setDataDirOverride(testing.allocator, null);
        testing.allocator.free(self.dir);
        self.root.remove();
    }

    fn query(_: *Env, a: std.mem.Allocator, gql: []const u8) !execution.ExecutionResult {
        var parsed = try geode.parseGql(gql, a);
        defer parsed.deinit();
        return execution.executeStatementWithContext(a, parsed.program.statements[0], .{ .catalog = try execution.ensureCatalogInstance(testing.allocator) });
    }

    fn run(self: *Env, gql: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        _ = try self.query(arena.allocator(), gql);
    }

    /// How often `word` is in the only document that has it, 0 when none has.
    fn times(self: *Env, word: []const u8) !usize {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const r = try self.query(a, try std.fmt.allocPrint(a, "CALL geode.fts.search('ix', '{s}')", .{word}));
        if (r.rows.len == 0) return 0;
        try testing.expectEqual(@as(usize, 1), r.rows.len);
        const fa = graph_store.getGlobalAdapter().?.engines.get(G).?.fts_adapter.?;
        const hits = try fa.searchPositions("ix", a, word);
        var n: usize = 0;
        for (hits) |h| n += h.positions.len;
        return n;
    }

    fn apply(self: *Env, kind: Mutation, data: []const u8, index: u64) !void {
        const a = fault.allocator();
        const cmd: Command = .{ .graph_mutation = .{ .graph = G, .mutation_type = kind, .data = data, .txn_id = null } };
        a.free(try raft_apply.applyCommand(a, self.st, cmd, index));
    }

    /// `apply`, with the process short of what `how` says until it returns.
    fn applyShort(self: *Env, kind: Mutation, data: []const u8, index: u64, how: How) !void {
        const lim: ?std.posix.rlimit_resource = switch (how) {
            .no_space => .FSIZE,
            .no_descriptors => .NOFILE,
            .no_threads => .NPROC,
            else => null,
        };
        switch (how) {
            .oom => |at| fault.arm(at, false),
            .oom_from => |at| fault.arm(at, true),
            else => {},
        }
        defer @atomicStore(bool, &fault.armed, false, .release);
        if (lim) |l| {
            const before = try std.posix.getrlimit(l);
            try std.posix.setrlimit(l, .{ .cur = 0, .max = before.max });
            defer std.posix.setrlimit(l, before) catch {};
            return self.apply(kind, data, index);
        }
        return self.apply(kind, data, index);
    }

    fn create(self: *Env, label: []const u8, body: []const u8) !u64 {
        const a = testing.allocator;
        const data = try cr.serializeMultiCreate(a, G, &.{.{ .labels = &.{label}, .props = &.{.{ .key = "body", .value = .{ .String = body } }} }}, &.{});
        defer a.free(data);
        self.index += 1;
        try self.apply(.create, data, self.index);
        return cr.deriveMultiNodeId(self.index, 0);
    }
};

const Kind = enum { create, node, link, set, remove, add_label, merge, delete, batch };

const Text = struct {
    buf: [48]u8 = undefined,
    len: usize = 0,
    fn make(comptime fmt: []const u8, n: u64) Text {
        var t: Text = .{};
        t.len = (std.fmt.bufPrint(&t.buf, fmt, .{n}) catch unreachable).len;
        return t;
    }
    fn s(t: *const Text) []const u8 {
        return t.buf[0..t.len];
    }
};

/// One entry of `kind`, applied short of `how`, then again (after a restart
/// when `restarts`) until it is applied. Returns whether the first attempt
/// failed. The index must then hold the new text once, and not the old one.
fn round(env: *Env, kind: Kind, how: How, restarts: bool) !bool {
    const a = testing.allocator;
    env.word += 1;
    const old = Text.make("oldw{d}x", env.word);
    const new = Text.make("neww{d}x", env.word);
    const control = Text.make("ctlw{d}x", env.word);
    const old_body = Text.make("oldw{d}x common", env.word);
    const new_body = Text.make("neww{d}x common", env.word);
    const control_body = Text.make("ctlw{d}x common", env.word);

    const target: ?u64 = switch (kind) {
        .create, .node => null,
        .add_label => try env.create("Plain", new_body.s()),
        else => try env.create("Doc", old_body.s()),
    };
    const new_props = [_]cr.Prop{.{ .key = "body", .value = .{ .String = new_body.s() } }};
    const set_data: ?[]u8 = if (kind == .set or kind == .batch) try cr.serializeUpdate(a, G, &.{.{ .node_id = target.?, .set_props = &new_props }}) else null;
    defer if (set_data) |d| a.free(d);
    const second = Text.make("neww{d}y common", env.word);
    const create_data = try cr.serializeNodeCreate(a, G, &.{"Doc"}, &.{.{ .key = "body", .value = .{ .String = if (kind == .batch) second.s() else new_body.s() } }});
    defer a.free(create_data);

    const mutation: Mutation, const data: []u8 = switch (kind) {
        .create => .{ .create, try cr.serializeMultiCreate(a, G, &.{.{ .labels = &.{"Doc"}, .props = &new_props }}, &.{}) },
        .node => .{ .create, try a.dupe(u8, create_data) },
        .link => .{ .create, try cr.serializeMultiCreate(a, G, &.{.{ .labels = &.{"Doc"}, .props = &new_props }}, &.{.{ .from = .{ .absolute_id = target.? }, .to = .{ .position = 0 }, .edge_type = "R", .props = &.{} }}) },
        .set => .{ .update, try a.dupe(u8, set_data.?) },
        .remove => .{ .update, try cr.serializeUpdate(a, G, &.{.{ .node_id = target.?, .remove_props = &.{"body"} }}) },
        .add_label => .{ .update, try cr.serializeUpdate(a, G, &.{.{ .node_id = target.?, .add_labels = &.{"Doc"} }}) },
        .merge => .{ .merge, try cr.serializeMerge(a, G, target.?, &new_props) },
        .delete => .{ .delete, try cr.serializeDelete(a, G, &.{}, &.{target.?}) },
        .batch => .{ .create, try cr.serializeBatch(a, null, &.{
            .{ .mutation = .update, .graph = G, .data = set_data.? },
            .{ .mutation = .create, .graph = G, .data = create_data },
        }) },
    };
    defer a.free(data);

    env.index += 1;
    const index = env.index;
    var failed = false;
    if (env.applyShort(mutation, data, index, how)) |_| {} else |_| {
        failed = true;
        if (restarts) try env.restart();
        if (env.apply(mutation, data, index)) |_| {} else |err| {
            // The storage engine could not undo its transaction: the graph is
            // refused until a restart, and nothing counts as applied.
            errdefer std.debug.print("{s}: the retry fails with {s}\n", .{ @tagName(kind), @errorName(err) });
            try testing.expect(graph_store.getGlobalAdapter().?.engines.get(G).?.quarantine.load(.acquire) != 0);
            try env.restart();
            try env.apply(mutation, data, index);
        }
    }

    const control_id = try env.create("Doc", control_body.s());
    errdefer std.debug.print("{s}, {any}, failed {}, restarted {}\n", .{ @tagName(kind), how, failed, restarts });
    try testing.expectEqual(@as(usize, 1), try env.times(control.s()));
    switch (kind) {
        .remove, .delete => {},
        .batch => {
            const y = Text.make("neww{d}y", env.word);
            try testing.expectEqual(@as(usize, 1), try env.times(y.s()));
            try testing.expectEqual(@as(usize, 1), try env.times(new.s()));
        },
        else => try testing.expectEqual(@as(usize, 1), try env.times(new.s())),
    }
    if (kind != .link) try testing.expectEqual(@as(usize, 0), try env.times(old.s()));

    // Keep the index, and so the next round, small.
    const wipe = try cr.serializeDelete(a, G, &.{}, &.{control_id});
    defer a.free(wipe);
    env.index += 1;
    try env.apply(.delete, wipe, env.index);
    if (kind == .link) {
        // By id, as an entry has them. When the undo of the failed create ran
        // out of memory too (SONNY-6268), the engine keeps the slot it made;
        // after a restart a scan finds that one under the new node's id, and
        // DETACH DELETE misses the relationship. That is the storage's to mend.
        const node = cr.deriveMultiNodeId(index, 0);
        const both = try cr.serializeDelete(a, G, &.{node + cr.MAX_MULTI_NODES}, &.{ target.?, node });
        defer a.free(both);
        env.index += 1;
        try env.apply(.delete, both, env.index);
        try testing.expect(!try env.st.edgeExistsForUndo(node + cr.MAX_MULTI_NODES));
    }
    try env.run("MATCH (d:Doc) DETACH DELETE d");
    return failed;
}

fn start(env: *Env) !void {
    try env.init();
    errdefer env.deinit();
    try env.run("CREATE INDEX ix FOR (d:Doc) ON (d.body) USING fulltext");
}

test "I1: short of memory at any point, an entry of any kind leaves the full-text index as if nothing had failed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var env: Env = undefined;
    try start(&env);
    defer env.deinit();
    var different: usize = 0;
    for (std.enums.values(Kind)) |kind| {
        var failures: usize = 0;
        for (0..2_000) |at| {
            if (round(&env, kind, .{ .oom = at }, false)) |failed| {
                failures += @intFromBool(failed);
            } else |err| {
                std.debug.print("{s}, allocation {d}: {s}\n", .{ @tagName(kind), at, @errorName(err) });
                different += 1;
            }
            if (!fault.hit) break;
        } else return error.NeverSucceeded;
        try testing.expect(failures > 0);
    }
    try testing.expectEqual(@as(usize, 0), different);
}

test "I1: the same when memory stays short until the entry has failed, and when the process ends instead of trying again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var env: Env = undefined;
    try start(&env);
    defer env.deinit();
    var different: usize = 0;
    for (std.enums.values(Kind)) |kind| {
        for ([_]bool{ false, true }) |restarts| {
            var at: usize = 0;
            while (true) : (at += 5) {
                if (round(&env, kind, .{ .oom_from = at }, restarts)) |_| {} else |err| {
                    std.debug.print("{s}, from allocation {d}, restarted {}: {s}\n", .{ @tagName(kind), at, restarts, @errorName(err) });
                    different += 1;
                }
                if (!fault.hit) break;
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), different);
}

test "I1: the same on a full disk, without descriptors and without threads" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // A write past the limit must fail, not end the process.
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    var before: std.posix.Sigaction = undefined;
    std.posix.sigaction(.XFSZ, &ignore, &before);
    defer std.posix.sigaction(.XFSZ, &before, null);

    var env: Env = undefined;
    try start(&env);
    defer env.deinit();
    var different: usize = 0;
    for (std.enums.values(Kind)) |kind| {
        // The first round has no earlier rebuild, the second has.
        for (0..2) |_| for ([_]How{ .no_space, .no_descriptors, .no_threads, .none }) |how| {
            for ([_]bool{ false, true }) |restarts| {
                if (round(&env, kind, how, restarts)) |_| {} else |err| {
                    std.debug.print("{s}, {s}, restarted {}: {s}\n", .{ @tagName(kind), @tagName(how), restarts, @errorName(err) });
                    different += 1;
                }
            }
        };
    }
    try testing.expectEqual(@as(usize, 0), different);
}

test "I1: schema and config entries short of memory are made by the retry" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var env: Env = undefined;
    try start(&env);
    defer env.deinit();
    var cfg = raft_apply.AppliedClusterConfig.init(fault.allocator());
    defer cfg.deinit();
    raft_apply.setGlobalClusterConfig(&cfg);
    defer raft_apply.resetGlobalClusterConfig();

    var at: usize = 0;
    var graphs: usize = 0;
    var refused: usize = 0;
    while (true) : (at += if (at < 24) 1 else 61) {
        errdefer std.debug.print("allocation {d}\n", .{at});
        graphs += 1;
        const name = Text.make("sg{d}", graphs);
        var hit = false;
        for ([_]Command{
            .{ .schema_change = .{ .graph = name.s(), .operation = .create_graph, .schema = "" } },
            .{ .schema_change = .{ .graph = name.s(), .operation = .drop_graph, .schema = "" } },
            .{ .config_change = .{ .change_type = .add_server, .server_id = at, .server_endpoint = "node", .server_port = 1 } },
        }, 0..) |cmd, i| {
            env.index += 1;
            fault.arm(at, false);
            const got = raft_apply.applyCommand(fault.allocator(), env.st, cmd, env.index);
            fault.armed = false;
            hit = hit or fault.hit;
            if (got) |r| fault.allocator().free(r) else |_| {
                refused += 1;
                fault.allocator().free(try raft_apply.applyCommand(fault.allocator(), env.st, cmd, env.index));
            }
            const body = try cr.serializeNodeCreate(a, name.s(), &.{"A"}, &.{});
            defer a.free(body);
            env.index += 1;
            const write: Command = .{ .graph_mutation = .{ .graph = name.s(), .mutation_type = .create, .data = body, .txn_id = null } };
            switch (i) {
                0 => a.free(try raft_apply.applyCommand(a, env.st, write, env.index)),
                1 => try testing.expectError(error.GraphNotFound, raft_apply.applyCommand(a, env.st, write, env.index)),
                else => try testing.expect(cfg.members.contains(at)),
            }
        }
        if (!hit) break;
    }
    try testing.expect(refused > 0);
}
