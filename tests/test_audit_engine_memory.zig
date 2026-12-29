// CANARY: REQ=REQ-AUDIT-MEM-ENG; FEATURE="TransactionManagement"; ASPECT=EngineTxnMemoryBounded; STATUS=TESTED; TEST=tests/test_audit_engine_memory.zig; OWNER=storage; UPDATED=2026-12-25
//
// The storage engine keeps, until a transaction commits, one 8 KiB image of a
// page for every write to it, in a buffer it never gives back. 100,000 SETs
// of one node took 3.7 GB, and every failed large CREATE left another shard's
// buffer behind. A transaction's undo entries were not limited either: the
// budget covered one statement.
//
// Contract, with and without TDE:
//  1. the images held are one per changed page, so many SETs of one node take
//     little memory, and what was acknowledged survives SIGKILL and restart;
//  2. a statement that fails gives its memory back;
//  3. an explicit transaction past the write budget is refused with 53200;
//     its ROLLBACK, or a crash, restores everything, and the server serves on.
//
// Real `geode serve`, real wire. A watcher kills the server when it passes
// `rss_cap_kb`, so a regression cannot take the machine's memory.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const disk_store_dir = @import("disk_store_dir.zig");

const a = testing.allocator;
const rss_cap_kb = 3 * 1024 * 1024;
const tde_env = "GEODE_TDE_KEY=00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"; // gitleaks:allow -- a counting pattern, no key in use

/// One statement that fills the budget changes about a million bytes. Each
/// change in an open transaction is synced to the undo log before it is made:
/// few large values keep the bytes and leave out most of the syncs.
const fill_changes = 143;
const fill_pad: [7000]u8 = @splat('p');

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// A field of /proc/<pid>/status in KiB.
fn statusKb(pid: std.posix.pid_t, field: []const u8) !u64 {
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/proc/{d}/status", .{pid});
    var buf: [8192]u8 = undefined;
    const text = try std.Io.Dir.cwd().readFile(io(), path, &buf);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, field)) continue;
        var words = std.mem.tokenizeAny(u8, line[field.len..], ": \tkB");
        return std.fmt.parseInt(u64, words.next() orelse return error.NoValue, 10);
    }
    return error.NoField;
}

const Watch = struct {
    pid: std.posix.pid_t,
    stop: std.atomic.Value(bool) = .init(false),
    killed: std.atomic.Value(bool) = .init(false),

    fn run(self: *Watch) void {
        while (!self.stop.load(.acquire)) {
            if ((statusKb(self.pid, "RssAnon") catch return) > rss_cap_kb) {
                self.killed.store(true, .release);
                std.posix.kill(self.pid, .KILL) catch {};
                return;
            }
            io().sleep(.fromMilliseconds(20), .awake) catch return;
        }
    }
};

const Server = struct {
    handle: util.ServerHandle,
    addr: []u8,
    watch: *Watch,
    thread: std.Thread,

    fn start(data_dir: []const u8, env: []const []const u8) !Server {
        const addr = try util.formatAddr(a, try util.getRandomPort());
        errdefer a.free(addr);
        var handle = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir }, env);
        errdefer handle.deinit();
        // Generous: startup undoes a large open transaction, on a shared disk.
        util.waitForServerReady(a, addr, 240_000) catch |err| {
            handle.reportStartupFailure(err);
            return err;
        };
        const watch = try a.create(Watch);
        errdefer a.destroy(watch);
        watch.* = .{ .pid = handle.child.id orelse return error.NoServerPid };
        return .{ .handle = handle, .addr = addr, .watch = watch, .thread = try std.Thread.spawn(.{}, Watch.run, .{watch}) };
    }

    /// SIGKILL: no clean shutdown, no checkpoint.
    fn kill(self: *Server) void {
        self.watch.stop.store(true, .release);
        self.thread.join();
        if (self.watch.killed.load(.acquire)) std.debug.print("the server passed {d} KiB and was killed\n", .{rss_cap_kb});
        a.destroy(self.watch);
        self.handle.deinit();
        a.free(self.addr);
    }

    fn connect(self: *Server) !util.QuicProtoClient {
        var c = try util.QuicProtoClient.connect(a, self.addr);
        errdefer c.deinit();
        c.watchServerLiveness(self.watch.pid);
        var h = try c.hello(a, util.defaultUsername(), util.defaultPassword());
        defer h.deinit(a);
        if (!h.success) return error.HelloFailed;
        return c;
    }

    fn anonKb(self: *Server) !u64 {
        return statusKb(self.watch.pid, "RssAnon");
    }
};

/// Two servers of one test process never share a directory.
var dirs: u32 = 0;

fn makeDir(buf: []u8) ![]const u8 {
    dirs += 1;
    var tag: [16]u8 = undefined;
    return disk_store_dir.make(buf, "geode-audit-engmem", try std.fmt.bufPrint(&tag, "{d}", .{dirs}));
}

const removeDir = disk_store_dir.remove;

test {
    _ = disk_store_dir;
}

/// The error code of `query` (owned), or null when it succeeded.
fn status(c: *util.QuicProtoClient, query: []const u8) !?[]u8 {
    var r = try c.executeAndCollectWithTimeout(a, query, util.emptyParams(), 1000, 300);
    defer r.deinit(a);
    if (r.error_code) |code| return try a.dupe(u8, code);
    return null;
}

fn ok(c: *util.QuicProtoClient, query: []const u8) !void {
    if (try status(c, query)) |code| {
        defer a.free(code);
        std.debug.print("{s}: {s}\n", .{ query[0..@min(query.len, 200)], code });
        return error.QueryFailed;
    }
}

/// Every row of the queries that show all the data, as text (owned).
fn dump(c: *util.QuicProtoClient) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for ([_][]const u8{
        "MATCH (n) RETURN count(n) AS c",
        "MATCH ()-[r]->() RETURN count(r) AS c",
        "MATCH (h:Hot) RETURN h.i, h.pad",
        "MATCH (n:N) RETURN n.i, n.v, n.w ORDER BY n.i",
        "MATCH (n:N:Odd) RETURN n.i ORDER BY n.i",
        "MATCH (x:N)-[r:R]->(y:N) RETURN x.i, y.i, r.k ORDER BY x.i, y.i",
        "MATCH (m:Made) RETURN m.i ORDER BY m.i",
    }) |q| {
        var r = try c.executeAndCollect(a, q, util.emptyParams(), 1000);
        defer r.deinit(a);
        if (r.error_code) |code| {
            std.debug.print("{s}: {s}\n", .{ q, code });
            return error.QueryFailed;
        }
        for (r.rows) |row| {
            for (row) |v| switch (v) {
                .int => |x| try out.print(a, "{d},", .{x}),
                .string => |s| try out.print(a, "{s},", .{s}),
                .null => try out.appendSlice(a, "-,"),
                else => return error.UnexpectedValue,
            };
            try out.append(a, '\n');
        }
        try out.append(a, '\n');
    }
    return out.toOwnedSlice(a);
}

fn expectDump(c: *util.QuicProtoClient, want: []const u8) !void {
    const got = try dump(c);
    defer a.free(got);
    try testing.expectEqualStrings(want, got);
}

const n_nodes = 200;

fn seed(c: *util.QuicProtoClient) !void {
    try ok(c, "CREATE (:Hot {i: 0, pad: 'first'})");
    try ok(c, std.fmt.comptimePrint("FOR i IN range(1, {d}) CREATE (:N {{i: i, v: i, w: 'w'}})", .{n_nodes}));
    try ok(c, "MATCH (x:N), (y:N) WHERE y.i = x.i + 1 CREATE (x)-[:R {k: 0}]->(y)");
}

fn manySets(tde: bool) !void {
    var buf: [96]u8 = undefined;
    const dir = try makeDir(&buf);
    defer removeDir(dir);
    const env: []const []const u8 = if (tde) &.{tde_env} else &.{};
    var want: []u8 = &.{};
    defer a.free(want);
    {
        var s = try Server.start(dir, env);
        defer s.kill();
        var c = try s.connect();
        defer c.deinit();
        try seed(&c);
        const before = try s.anonKb();
        try ok(&c, "FOR i IN range(1, 15000) MATCH (h:Hot) SET h.i = i");
        const peak = try statusKb(s.watch.pid, "VmHWM");
        std.debug.print("15,000 SETs of one node: {d} KiB before, peak {d} KiB, {d} KiB after\n", .{ before, peak, try s.anonKb() });
        // Every shard, node, label, relationship and a created-and-deleted
        // node, each page written many times in one transaction.
        try ok(&c, "FOR i IN range(1, 40) MATCH (n:N) SET n.v = i * 1000 + n.i");
        try ok(&c, "MATCH (n:N) WHERE n.i % 2 = 1 SET n:Odd, n.w = 'odd'");
        try ok(&c, "MATCH (x:N)-[r:R]->(y:N) SET r.k = x.i");
        try ok(&c, "MATCH (n:N) WHERE n.i % 7 = 0 DETACH DELETE n");
        try ok(&c, "FOR i IN range(1, 300) CREATE (:Made {i: i})");
        want = try dump(&c);
        // Refused past its budget only near it: the default is 8 GB.
        try testing.expect(peak < before + 300 * 1024);
    }
    var s = try Server.start(dir, env);
    defer s.kill();
    var c = try s.connect();
    defer c.deinit();
    try expectDump(&c, want);
}

fn failedCreates(tde: bool) !void {
    var buf: [96]u8 = undefined;
    const dir = try makeDir(&buf);
    defer removeDir(dir);
    // No room in the pool either for the delete that gives a slot back.
    const pool = [_][]const u8{ "GEODE_BUFFER_POOL_PAGES=1024", "GEODE_BUFFER_POOL_AUTO_SIZE=0" };
    const env: []const []const u8 = if (tde) &(pool ++ [_][]const u8{tde_env}) else &pool;
    var want: []u8 = &.{};
    defer a.free(want);
    try oversizedCreates(dir, env, &want);

    var s = try Server.start(dir, env);
    defer s.kill();
    var c = try s.connect();
    defer c.deinit();
    try expectDump(&c, want);
    try ok(&c, "MATCH (n) DETACH DELETE n");
}

fn oversizedCreates(dir: []const u8, env: []const []const u8, want: *[]u8) !void {
    var s = try Server.start(dir, env);
    defer s.kill();
    var c = try s.connect();
    defer c.deinit();
    try seed(&c);
    want.* = try dump(&c);
    const pad: [300]u8 = @splat('p');
    const q = "FOR i IN range(1, 20000) CREATE (:Made {i: i, pad: '" ++ pad ++ "'})";
    var first: u64 = 0;
    var last: u64 = 0;
    for (0..8) |attempt| {
        const code = (try status(&c, q)) orelse return error.OversizedStatementSucceeded;
        defer a.free(code);
        if (!std.mem.eql(u8, code, "53200")) {
            const log = try s.handle.readLogTail(a, 64 * 1024);
            defer a.free(log);
            std.debug.print("attempt {d}: {s}\n--- end of the server's output ---\n{s}\n", .{ attempt, code, log[log.len -| 5000..] });
            return error.WrongErrorCode;
        }
        last = try s.anonKb();
        if (attempt == 1) first = last;
    }
    std.debug.print("failed CREATE: {d} KiB held after the 2nd attempt, {d} KiB after the 8th\n", .{ first, last });
    try expectDump(&c, want.*);
    try testing.expect(last < first + 48 * 1024);
    try ok(&c, "CREATE (:Made {i: 1})");
    a.free(want.*);
    want.* = &.{};
    want.* = try dump(&c);
}

fn longTransaction(tde: bool) !void {
    var buf: [96]u8 = undefined;
    const dir = try makeDir(&buf);
    defer removeDir(dir);
    const budget = [_][]const u8{"GEODE_WRITE_EXECUTOR_BUDGET_MB=16"};
    const env: []const []const u8 = if (tde) &(budget ++ [_][]const u8{tde_env}) else &budget;
    var want: []u8 = &.{};
    defer a.free(want);
    const set = std.fmt.comptimePrint("FOR i IN range(0, {d}) MATCH (h:Hot) SET h.pad = '", .{fill_changes}) ++ fill_pad ++ "'";
    {
        var s = try Server.start(dir, env);
        defer s.kill();
        var c = try s.connect();
        defer c.deinit();
        try seed(&c);
        want = try dump(&c);
        // The undone work of a savepoint is not charged for ever.
        {
            var b = try c.begin(a);
            defer b.deinit(a);
            for (0..24) |_| {
                try testing.expect(try c.savepoint(a, "sp"));
                try ok(&c, set);
                try testing.expect(try c.rollbackTo(a, "sp"));
            }
            try testing.expect(try c.rollback(a));
        }
        try expectDump(&c, want);

        var b = try c.begin(a);
        defer b.deinit(a);
        try ok(&c, "MATCH (n:N) SET n.v = 0");
        try ok(&c, "MATCH (n:N) WHERE n.i % 3 = 0 DETACH DELETE n");
        try ok(&c, "FOR i IN range(1, 100) CREATE (:Made {i: i})");
        var requests: usize = 0;
        const refused = while (requests < 40) : (requests += 1) {
            if (try status(&c, set)) |code| break code;
        } else return error.TransactionNotBounded;
        defer a.free(refused);
        std.debug.print("explicit transaction refused after {d} requests: {s}\n", .{ requests, refused });
        try testing.expectEqualStrings("53200", refused);
        try testing.expect(requests >= 4); // not far below the budget
        try testing.expect(try c.rollback(a));
        try expectDump(&c, want);

        // A crash with the transaction open.
        var b2 = try c.begin(a);
        defer b2.deinit(a);
        try ok(&c, "MATCH (n:N) SET n.v = 0");
        try ok(&c, set);
        try ok(&c, "MATCH (n:N) WHERE n.i % 3 = 0 DETACH DELETE n");
    }
    var s = try Server.start(dir, env);
    defer s.kill();
    var c = try s.connect();
    defer c.deinit();
    try expectDump(&c, want);
}

test "MEM-ENG: many SETs of one node hold one image a page, and survive a kill" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try manySets(false);
}

test "MEM-ENG: many SETs of one node hold one image a page, and survive a kill (TDE)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try manySets(true);
}

test "MEM-ENG: a CREATE that fails for buffer pool room gives its memory back" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try failedCreates(false);
}

test "MEM-ENG: a CREATE that fails for buffer pool room gives its memory back (TDE)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try failedCreates(true);
}

test "MEM-ENG: an explicit transaction is refused past the write budget and undone whole" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try longTransaction(false);
}

test "MEM-ENG: an explicit transaction is refused past the write budget and undone whole (TDE)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try longTransaction(true);
}

/// Six sessions with an open transaction each: what they hold together stays
/// within the budget, a small write is taken whatever they hold, and a
/// transaction that ends makes room.
fn manySessions(tde: bool) !void {
    var buf: [96]u8 = undefined;
    const dir = try makeDir(&buf);
    defer removeDir(dir);
    const budget = [_][]const u8{"GEODE_WRITE_EXECUTOR_BUDGET_MB=16"};
    const env: []const []const u8 = if (tde) &(budget ++ [_][]const u8{tde_env}) else &budget;
    var s = try Server.start(dir, env);
    defer s.kill();
    var admin = try s.connect();
    defer admin.deinit();
    try ok(&admin, "FOR i IN range(0, 8) CREATE (:Hub {i: i, n: 0, pad: 'first'})");

    const n = 6;
    var sessions: [n]util.QuicProtoClient = undefined;
    var opened: usize = 0;
    defer for (sessions[0..opened]) |*c| c.deinit();
    for (&sessions) |*c| {
        c.* = try s.connect();
        opened += 1;
        var b = try c.begin(a);
        b.deinit(a);
    }
    // More than 1 MiB of undo entries each.
    var taken: usize = 0;
    // The refusal ends the transaction of the session that met it.
    const refused: usize = while (taken < 60) {
        const at = taken % n;
        const q = try std.fmt.allocPrint(a, "FOR i IN range(0, {d}) MATCH (h:Hub {{i: {d}}}) SET h.pad = '{s}'", .{ fill_changes, at, fill_pad });
        defer a.free(q);
        if (try status(&sessions[at], q)) |code| {
            defer a.free(code);
            try testing.expectEqualStrings("53200", code);
            break at;
        }
        taken += 1;
    } else return error.SessionsNotBoundedTogether;
    std.debug.print("{d} sessions: {d} statements of 1 MB taken before one was refused\n", .{ n, taken });
    try testing.expect(taken >= 8);
    try testing.expect(taken <= 18);

    // Small writes go on: auto-commit, and in a transaction of its own.
    try ok(&admin, "MATCH (h:Hub {i: 6}) SET h.n = 1");
    var b = try admin.begin(a);
    b.deinit(a);
    try ok(&admin, "FOR i IN range(1, 100) MATCH (h:Hub {i: 7}) SET h.n = i");
    try testing.expect(try admin.commit(a));

    // The others end but one, which has room again.
    const last = (refused + 1) % n;
    for (&sessions, 0..) |*c, k| {
        if (k != last and k != refused) try testing.expect(try c.rollback(a));
    }
    const q = try std.fmt.allocPrint(a, "FOR i IN range(0, {d}) MATCH (h:Hub {{i: {d}}}) SET h.pad = '{s}'", .{ fill_changes, last, fill_pad });
    defer a.free(q);
    for (0..5) |_| try ok(&sessions[last], q);
    try testing.expect(try sessions[last].rollback(a));

    var r = try admin.executeAndCollect(a, "MATCH (h:Hub) RETURN h.i, h.n, h.pad ORDER BY h.i", util.emptyParams(), 1000);
    defer r.deinit(a);
    try testing.expectEqual(@as(usize, 8), r.rows.len);
    for (r.rows, 0..) |row, i| {
        try testing.expectEqual(@as(i64, if (i == 6) 1 else if (i == 7) 99 else 0), row[1].int);
        try testing.expectEqualStrings("first", row[2].string);
    }
}

fn bigSet(c: *util.QuicProtoClient, node: usize, times: usize) !?[]u8 {
    const q = try std.fmt.allocPrint(a, "FOR i IN range(0, {d}) MATCH (h:Hub {{i: {d}}}) SET h.pad = '{s}'", .{ times, node, fill_pad });
    defer a.free(q);
    return status(c, q);
}

/// `c` opens a transaction and repeats a statement of `times` changes until
/// one is refused, or `most` are taken. The number taken; a refusal ends the
/// transaction.
fn fillUp(c: *util.QuicProtoClient, node: usize, times: usize, most: usize) !usize {
    for (0..most) |n| {
        const code = try bigSet(c, node, times) orelse continue;
        defer a.free(code);
        try testing.expectEqualStrings("53200", code);
        return n;
    }
    return most;
}

fn begin(c: *util.QuicProtoClient) !void {
    var b = try c.begin(a);
    b.deinit(a);
}

/// One transaction holds the whole budget: small changes of many nodes, whose
/// page images are larger than what they need to undo, are taken all the same.
fn smallWritesBesideFullBudget(tde: bool) !void {
    var buf: [96]u8 = undefined;
    const dir = try makeDir(&buf);
    defer removeDir(dir);
    const budget = [_][]const u8{"GEODE_WRITE_EXECUTOR_BUDGET_MB=16"};
    const env: []const []const u8 = if (tde) &(budget ++ [_][]const u8{tde_env}) else &budget;
    var s = try Server.start(dir, env);
    defer s.kill();

    // How much fits, then the same less one small statement, held open.
    var holder = try s.connect();
    defer holder.deinit();
    try ok(&holder, "FOR i IN range(0, 2) CREATE (:Hub {i: i, pad: 'first'})");
    try ok(&holder, "FOR i IN range(0, 100) CREATE (:Small {i: i, n: 0})");
    const began = std.Io.Clock.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .awake).raw.nanoseconds;
    try begin(&holder);
    const large = try fillUp(&holder, 0, fill_changes, 60);
    try testing.expect(large > 1 and large < 60);
    try testing.expect(try holder.rollback(a));
    try begin(&holder);
    try testing.expectEqual(large - 1, try fillUp(&holder, 0, fill_changes, large - 1));
    const small = try fillUp(&holder, 0, fill_changes / 10, 60);
    try testing.expect(small > 0 and small < 60);
    try testing.expect(try holder.rollback(a));
    try begin(&holder);
    try testing.expectEqual(large - 1, try fillUp(&holder, 0, fill_changes, large - 1));
    try testing.expectEqual(small - 1, try fillUp(&holder, 0, fill_changes / 10, small - 1));
    const took_ns = std.Io.Clock.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .awake).raw.nanoseconds - began;
    std.debug.print("held: {d} large statements and {d} small ones, after {d} s\n", .{ large - 1, small - 1, @divTrunc(took_ns, std.time.ns_per_s) });
    // Not before: the server closes a connection that is silent for 300 s,
    // and filling the budget can take long on a busy disk.
    var admin = try s.connect();
    defer admin.deinit();

    const rounds = 3;
    for (0..rounds) |r| {
        // The budget is full: a change that needs more than 1 MiB is refused.
        const code = try bigSet(&admin, 1, fill_changes) orelse return error.BudgetNotFull;
        defer a.free(code);
        try testing.expectEqualStrings("53200", code);
        const in_txn = r % 2 == 1;
        if (in_txn) try begin(&admin);
        try ok(&admin, "MATCH (x:Small) SET x.n = x.n + 1");
        try ok(&admin, "FOR i IN range(0, 50) CREATE (:Made {i: i})");
        try ok(&admin, "FOR i IN range(0, 200) MATCH (h:Hub {i: 1}) SET h.n = i");
        if (in_txn) try testing.expect(try admin.commit(a));
    }
    try testing.expect(try holder.rollback(a));
    for ([_]struct { q: []const u8, want: i64 }{
        .{ .q = "MATCH (x:Small) RETURN sum(x.n) AS s", .want = 100 * rounds },
        .{ .q = "MATCH (m:Made) RETURN count(m) AS s", .want = 50 * rounds },
        .{ .q = "MATCH (h:Hub {i: 1}) RETURN h.n AS s", .want = 199 },
        .{ .q = "MATCH (h:Hub {pad: 'first'}) RETURN count(h) AS s", .want = 2 },
    }) |x| {
        var res = try admin.executeAndCollect(a, x.q, util.emptyParams(), 10);
        defer res.deinit(a);
        try testing.expectEqual(@as(usize, 1), res.rows.len);
        try testing.expectEqual(x.want, res.rows[0][0].int);
    }
}

test "MEM-ENG: a small change is taken while another transaction holds the whole budget" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try smallWritesBesideFullBudget(false);
}

test "MEM-ENG: a small change is taken while another transaction holds the whole budget (TDE)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try smallWritesBesideFullBudget(true);
}

test "MEM-ENG: the open transactions of all sessions share the write budget" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try manySessions(false);
}

test "MEM-ENG: the open transactions of all sessions share the write budget (TDE)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try manySessions(true);
}
