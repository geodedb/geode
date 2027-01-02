// CANARY: REQ=REQ-AUDIT-ST-SLOT; FEATURE="StorageIntegrity"; ASPECT=FailedCreateUndoOutOfMemory; STATUS=TESTED; TEST=tests/test_audit_stray_slot.zig; OWNER=storage; UPDATED=2026-12-23
//
// A CREATE runs out of memory after its engine slot was written, and so does
// the delete that gives the slot back. That was only logged: the statement's
// engine transaction committed with the slot in it, a node without an id.
// After a restart it was counted, and DETACH DELETE failed on it.
//
// The storage allocator fails for real, from allocation k on, for a few
// allocations or for the rest of the statement. Contract, for every k: after
// a restart the graph holds the nodes of the statements that succeeded and no
// other record, and every node can be deleted. While the server runs the graph
// serves, or refuses with a quarantine error; it never shows another count.

const std = @import("std");
const geode = @import("geode");

const testing = std.testing;
const graph_store = geode.graph_store;
const execution = geode.execution;
const query_arena = geode.query_arena;

const G = "gstray";
const SEED: usize = 4;

/// Fails the arming thread's allocations number `from` to `until`.
const Faulty = struct {
    child: std.mem.Allocator,
    thread: std.atomic.Value(std.Thread.Id) = .init(0),
    count: usize = 0,
    failed: usize = 0,
    from: usize = 0,
    until: usize = 0,

    fn arm(self: *Faulty, from: usize, until: usize) void {
        self.count = 0;
        self.failed = 0;
        self.from = from;
        self.until = until;
        self.thread.store(std.Thread.getCurrentId(), .release);
    }

    fn disarm(self: *Faulty) void {
        self.thread.store(0, .release);
    }

    fn refuse(self: *Faulty) bool {
        if (self.thread.load(.acquire) != std.Thread.getCurrentId()) return false;
        defer self.count += 1;
        if (self.count < self.from or self.count >= self.until) return false;
        self.failed += 1;
        return true;
    }

    fn allocator(self: *Faulty) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Faulty = @ptrCast(@alignCast(ctx));
        return if (self.refuse()) null else self.child.rawAlloc(len, alignment, ra);
    }

    fn resize(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *Faulty = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(mem, alignment, new_len, ra);
    }

    fn remap(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *Faulty = @ptrCast(@alignCast(ctx));
        return self.child.rawRemap(mem, alignment, new_len, ra);
    }

    fn free(ctx: *anyopaque, mem: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Faulty = @ptrCast(@alignCast(ctx));
        self.child.rawFree(mem, alignment, ra);
    }
};

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn tmpDirRealpathAlloc(allocator: std.mem.Allocator, tmp_sub_path: []const u8) ![]u8 {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = std.process.currentPath(io(), &cwd_buf) catch return error.GetCwdFailed;
    var actual_len = cwd_len;
    while (actual_len > 0 and cwd_buf[actual_len - 1] == 0) : (actual_len -= 1) {}
    return std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/{s}", .{ cwd_buf[0..actual_len], tmp_sub_path });
}

/// Every live node record of G (the live-count check runs in the scan).
fn scanCount(allocator: std.mem.Allocator) !usize {
    const adapter = graph_store.getGlobalAdapter() orelse return error.NoAdapter;
    const entries = try adapter.scanAllNodes(G, allocator);
    defer allocator.free(entries);
    return entries.len;
}

fn queryCount(allocator: std.mem.Allocator, session: *execution.SessionState, q: []const u8) !i64 {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const prev_scratch = query_arena.pushScratchAllocator(scratch.allocator());
    defer query_arena.popScratchAllocator(prev_scratch);
    var parsed = try geode.parseGql(q, allocator);
    defer parsed.deinit();
    const catalog = try execution.ensureCatalogInstance(allocator);
    var result = try execution.executeProgramWithContext(allocator, &parsed.program, .{ .catalog = catalog, .session_state = session });
    defer result.deinit(allocator);
    if (result.rows.len != 1 or result.rows[0].len != 1) return error.UnexpectedRows;
    return switch (result.rows[0][0]) {
        .Int => |v| v,
        else => error.UnexpectedValue,
    };
}

fn runQuery(allocator: std.mem.Allocator, session: *execution.SessionState, q: []const u8) !void {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const prev_scratch = query_arena.pushScratchAllocator(scratch.allocator());
    defer query_arena.popScratchAllocator(prev_scratch);
    var parsed = try geode.parseGql(q, allocator);
    defer parsed.deinit();
    const catalog = try execution.ensureCatalogInstance(allocator);
    var result = try execution.executeProgramWithContext(allocator, &parsed.program, .{ .catalog = catalog, .session_state = session });
    result.deinit(allocator);
}

const create = "USE GRAPH " ++ G ++ "; CREATE (:A {k: 1}), (:B {k: 2})";
const delete_some = "USE GRAPH " ++ G ++ "; MATCH (a:A) DETACH DELETE a";
const count_all = "USE GRAPH " ++ G ++ "; MATCH (n) RETURN count(n) AS c";
const delete_all = "USE GRAPH " ++ G ++ "; MATCH (n) DETACH DELETE n";

fn isQuarantine(err: anyerror) bool {
    return switch (err) {
        error.GraphQuarantined, error.AbortNotUndone, error.CommitFailed => true,
        else => false,
    };
}

/// One store, one statement with the allocations `from`..`until` failing, one
/// restart. Returns the allocations the statement made; `bad` counts what
/// was wrong.
fn round(statement: []const u8, from: usize, until: usize, bad: *usize, failed: *usize) !usize {
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data_dir = try tmpDirRealpathAlloc(a, &tmp.sub_path);
    defer a.free(data_dir);
    defer graph_store.setDataDirOverride(a, null);

    var want: i64 = SEED;
    var allocations: usize = 0;
    var faulty: Faulty = .{ .child = std.heap.smp_allocator };
    {
        const store = try graph_store.initGlobalStore(a, data_dir);
        defer graph_store.deinitGlobalStore();
        defer execution.cleanupCatalogInstance();
        // The engines opened from here on allocate through `faulty`.
        const adapter = graph_store.getGlobalAdapter() orelse return error.NoAdapter;
        const adapter_allocator = adapter.allocator;
        adapter.allocator = faulty.allocator();
        defer adapter.allocator = adapter_allocator;
        var session = execution.SessionState.init(a);
        defer session.deinit();
        try store.createGraph(G);
        for (0..SEED) |_| _ = try store.createNodeWithGraph(&.{"A"}, G);

        faulty.arm(from, until);
        const r = runQuery(a, &session, statement);
        faulty.disarm();
        allocations = faulty.count;
        if (r) |_| {
            want = if (statement.ptr == create.ptr) SEED + 2 else 0;
        } else |_| failed.* += 1;
        // Documented (40003): out of memory for the undo too, a DELETE says it
        // may be partly applied, and the server's durable undo log, which is
        // not open here, undoes the rest at the next start. The nodes that
        // are left must still be counted right.
        const partly = statement.ptr == delete_some.ptr and if (r) |_| false else |err| err == error.StatementUndoIncomplete;

        if (queryCount(a, &session, count_all)) |n| {
            if (partly) want = n;
            if (n != want) {
                bad.* += 1;
                std.debug.print("ST-SLOT {d}..{d}: count(n) {d} after the statement, want {d}\n", .{ from, until, n, want });
            }
        } else |err| if (!isQuarantine(err)) return err;
    }
    const store = try graph_store.initGlobalStore(a, data_dir);
    defer graph_store.deinitGlobalStore();
    defer execution.cleanupCatalogInstance();
    try store.loadFromFile();
    var session = execution.SessionState.init(a);
    defer session.deinit();
    const live = scanCount(a) catch |err| {
        bad.* += 1;
        std.debug.print("ST-SLOT {d}..{d}: the scan after the restart: {s}\n", .{ from, until, @errorName(err) });
        return allocations;
    };
    const n = try queryCount(a, &session, count_all);
    if (live != want or n != want) {
        bad.* += 1;
        std.debug.print("ST-SLOT {d}..{d}: after the restart {d} records, count(n) {d}, want {d}\n", .{ from, until, live, n, want });
    }
    runQuery(a, &session, delete_all) catch |err| {
        bad.* += 1;
        std.debug.print("ST-SLOT {d}..{d}: DETACH DELETE after the restart: {s}\n", .{ from, until, @errorName(err) });
        return allocations;
    };
    const left = try queryCount(a, &session, count_all);
    if (left != 0) {
        bad.* += 1;
        std.debug.print("ST-SLOT {d}..{d}: {d} nodes left by DETACH DELETE\n", .{ from, until, left });
    }
    return allocations;
}

fn sweep(statement: []const u8, steps: usize) !void {
    var bad: usize = 0;
    var failed: usize = 0;
    const total = try round(statement, std.math.maxInt(usize), std.math.maxInt(usize), &bad, &failed);
    try testing.expect(total > 0);
    try testing.expectEqual(@as(usize, 0), bad + failed);
    const step = @max(1, total / steps);
    var k: usize = 0;
    while (k < total) : (k += step) {
        _ = try round(statement, k, k + 8, &bad, &failed);
        _ = try round(statement, k, std.math.maxInt(usize), &bad, &failed);
    }
    std.debug.print("ST-SLOT: {d} allocations, {d} failed statements, {d} wrong\n", .{ total, failed, bad });
    try testing.expect(failed > 10);
    try testing.expectEqual(@as(usize, 0), bad);
}

test "ST-SLOT: a CREATE and its undo that both run out of memory leave no node without an id" {
    try sweep(create, 40);
}

test "ST-SLOT: a DELETE that runs out of memory leaves the count of the nodes that are there" {
    try sweep(delete_some, 30);
}
