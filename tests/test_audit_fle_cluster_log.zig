// Audit 2026-12-22 GD-2 (review, critical 1): a cluster leader seals a value
// by the labels of its local store, but answers a write once it is COMMITTED,
// possibly before it is applied there. A SET that followed the SET of the
// protected label was so proposed in plaintext, into raft/entries.wal on
// every node. A write that touches a protected field or label now waits until
// the store reflects every such entry before it, and is refused when another
// one of the same node is proposed in between (`fle_log_fence.zig`).
//
// A real one-node cluster (`geode serve`), its real Raft log. No mocks.
//
// CANARY: REQ=REQ-AUDIT-GD2-FLE-LOG-FENCE; FEATURE="FieldLevelEncryption"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_fle_cluster_log.zig; OWNER=security; UPDATED=2026-12-22

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const util = @import("proto_test_util.zig");
const fixture = @import("audit_fle_server_fixture.zig");
const Server = fixture.Server;
const quicOk = fixture.quicOk;
const quicAll = fixture.quicAll;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const reader = "fencereader";
const reader_password = "Reader Fence Passphrase 1";

/// `reader` reads as nobody: no FLE role. Fields are configured before the
/// cluster starts (the FLE procedures are refused in cluster mode).
fn prepare(data_dir: []const u8, setup: []const []const u8) !void {
    std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io(), data_dir);
    var server = try Server.start(data_dir);
    var stopped = false;
    defer if (!stopped) server.stop();
    {
        var a = try server.admin("pii");
        defer a.deinit();
        try quicOk(&a, "CREATE USER " ++ reader ++ " SET PASSWORD '" ++ reader_password ++ "' ROLE readonly");
        for (setup) |q| try quicOk(&a, q);
    }
    stopped = true;
    try server.stopClean();
}

const configure_p = [_][]const u8{
    "CALL geode.fle.configureField('P', 'ssn', {visibility: ['pii']})",
    "CALL geode.fle.grantRole('geode', 'pii')",
};

fn raftLog(data_dir: []const u8) ![]u8 {
    const path = try std.fs.path.join(testing.allocator, &.{ data_dir, "raft", "entries.wal" });
    defer testing.allocator.free(path);
    return std.Io.Dir.cwd().readFileAlloc(io(), path, testing.allocator, .limited(1 << 30));
}

fn fmtOk(client: *util.QuicProtoClient, comptime fmt: []const u8, args: anytype) !void {
    var buf: [512]u8 = undefined;
    try quicOk(client, try std.fmt.bufPrint(&buf, fmt, args));
}

const Shape = enum { request, txn, separate, merge, merge_txn };

test "GD-2: a value set right after its node took the protected label is never in the Raft log in plaintext (one request, a transaction, separate requests; MATCH SET and MERGE)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir_buf: [64]u8 = undefined;
    const data_dir = try std.fmt.bufPrint(&dir_buf, "/tmp/geode-gd2f-{d}", .{std.os.linux.getpid()});
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    try prepare(data_dir, &configure_p);
    var server = try Server.startCluster(data_dir, &.{});
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    try fixture.firstClusterWrite(&a, "CREATE (:Z {k: 1})");

    const rounds = 20;
    inline for (std.meta.fields(Shape)) |f| for (0..rounds) |i| try fmtOk(&a, "CREATE (:L_{s}_{d} {{k: 1}})", .{ f.name, i });
    inline for (std.meta.fields(Shape)) |f| for (0..rounds) |i| {
        const n = f.name;
        const label = "MATCH (n:L_{s}_{d}) SET n:P";
        const set = "MATCH (n:L_{s}_{d}) SET n.ssn = 'MK_{s}_{d}_x'";
        const merge = "MERGE (n:L_{s}_{d} {{k: 1}}) ON MATCH SET n.ssn = 'MK_{s}_{d}_x'";
        switch (@as(Shape, @enumFromInt(f.value))) {
            .request => try fmtOk(&a, label ++ "; " ++ set, .{ n, i, n, i, n, i }),
            .merge => try fmtOk(&a, label ++ "; " ++ merge, .{ n, i, n, i, n, i }),
            .txn, .merge_txn => |s| {
                try quicOk(&a, "START TRANSACTION");
                try fmtOk(&a, label, .{ n, i });
                if (s == .txn) try fmtOk(&a, set, .{ n, i, n, i }) else try fmtOk(&a, merge, .{ n, i, n, i });
                try quicOk(&a, "COMMIT");
            },
            .separate => {
                try fmtOk(&a, label, .{ n, i });
                try fmtOk(&a, set, .{ n, i, n, i });
            },
        }
    };

    const log = try raftLog(data_dir);
    defer testing.allocator.free(log);
    var leaked: usize = 0;
    inline for (std.meta.fields(Shape)) |f| {
        var hits: usize = 0;
        for (0..rounds) |i| {
            var buf: [64]u8 = undefined;
            if (std.mem.indexOf(u8, log, try std.fmt.bufPrint(&buf, "MK_{s}_{d}_x", .{ f.name, i })) != null) hits += 1;
        }
        if (hits > 0) std.debug.print("{s}: {d} of {d} values are in raft/entries.wal in plaintext\n", .{ f.name, hits, rounds });
        leaked += hits;
    }
    try testing.expectEqual(@as(usize, 0), leaked);
    // They are there, and only for the role.
    var r = try server.as(reader, reader_password);
    defer r.deinit();
    try quicAll(&a, "MATCH (n:L_merge_txn_7) RETURN n.ssn", 1, "MK_merge_txn_7_x");
    try quicAll(&a, "MATCH (n:L_request_7) RETURN n.ssn", 1, "MK_request_7_x");
    try quicAll(&r, "MATCH (n:L_merge_txn_7) RETURN n.ssn", 1, fixture.redacted);
    try quicAll(&r, "MATCH (n:L_request_7) RETURN n.ssn", 1, fixture.redacted);
}

const race_rounds = 25;

/// The session that writes n.ssn while another adds the protected label.
const Writer = struct {
    server: *Server,
    round: std.atomic.Value(usize) = .init(0),
    done: std.atomic.Value(usize) = .init(0),
    failed: ?anyerror = null,
    /// The last value of each round the server accepted.
    last: [race_rounds]usize = @splat(0),
    accepted: usize = 0,
    refused: usize = 0,

    const values = 6;

    fn run(self: *Writer) void {
        self.loop() catch |err| {
            self.failed = err;
        };
        self.done.store(race_rounds + 1, .release);
    }

    fn loop(self: *Writer) !void {
        var c = try self.server.admin("pii");
        defer c.deinit();
        for (1..race_rounds + 1) |round| {
            while (self.round.load(.acquire) < round) std.atomic.spinLoopHint();
            for (1..values + 1) |v| {
                var buf: [160]u8 = undefined;
                const q = if (v % 2 == 0)
                    try std.fmt.bufPrint(&buf, "MATCH (n:R{d}) SET n.ssn = 'MKR_{d}_{d}_x'", .{ round, round, v })
                else
                    try std.fmt.bufPrint(&buf, "MERGE (n:R{d} {{k: 1}}) ON MATCH SET n.ssn = 'MKR_{d}_{d}_x'", .{ round, round, v });
                var r = try c.executeAndCollect(testing.allocator, q, util.emptyParams(), 100);
                defer r.deinit(testing.allocator);
                if (r.error_code) |code| {
                    if (!std.mem.eql(u8, code, "40001")) {
                        std.debug.print("{s}: {s} {?s}\n", .{ q, code, r.error_message });
                        return error.UnexpectedStatus;
                    }
                    self.refused += 1;
                } else {
                    self.last[round - 1] = v;
                    self.accepted += 1;
                }
            }
            self.done.store(round, .release);
        }
    }
};

test "GD-2: two sessions, one adding the protected label while the other writes the value: no plaintext follows the label in the Raft log, and no accepted write is lost" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir_buf: [64]u8 = undefined;
    const data_dir = try std.fmt.bufPrint(&dir_buf, "/tmp/geode-gd2r-{d}", .{std.os.linux.getpid()});
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    try prepare(data_dir, &configure_p);
    var server = try Server.startCluster(data_dir, &.{});
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    try fixture.firstClusterWrite(&a, "CREATE (:Z {k: 1})");
    for (1..race_rounds + 1) |i| try fmtOk(&a, "CREATE (:R{d} {{k: 1, ssn: 'first'}})", .{i});

    var w: Writer = .{ .server = &server };
    const t = try std.Thread.spawn(.{}, Writer.run, .{&w});
    var labelled: usize = 0;
    for (1..race_rounds + 1) |i| {
        w.round.store(i, .release);
        std.Io.sleep(io(), .{ .nanoseconds = (i % 5) * 7 * std.time.ns_per_ms }, .awake) catch {};
        var buf: [96]u8 = undefined;
        const q = try std.fmt.bufPrint(&buf, "MATCH (n:R{d}) SET n:P, n.tag = 'TAG_{d}_x'", .{ i, i });
        // A refused label change (40001) is retried, as a client does.
        for (0..200) |_| {
            var r = try a.executeAndCollect(testing.allocator, q, util.emptyParams(), 100);
            defer r.deinit(testing.allocator);
            const code = r.error_code orelse {
                labelled += 1;
                break;
            };
            if (!std.mem.eql(u8, code, "40001")) {
                std.debug.print("{s}: {s} {?s}\n", .{ q, code, r.error_message });
                break;
            }
        }
        while (w.done.load(.acquire) < i) std.Io.sleep(io(), .{ .nanoseconds = std.time.ns_per_ms }, .awake) catch {};
    }
    t.join();
    if (w.failed) |err| return err;
    try testing.expectEqual(@as(usize, race_rounds), labelled);
    if (w.accepted == 0) std.debug.print("two sessions: {d} writes accepted, {d} refused with 40001\n", .{ w.accepted, w.refused });

    // The last write is applied within this.
    std.Io.sleep(io(), .{ .nanoseconds = 500 * std.time.ns_per_ms }, .awake) catch {};
    const log = try raftLog(data_dir);
    defer testing.allocator.free(log);
    var leaked: usize = 0;
    var lost: usize = 0;
    for (1..race_rounds + 1) |i| {
        var buf: [96]u8 = undefined;
        const tag_at = std.mem.indexOf(u8, log, try std.fmt.bufPrint(&buf, "TAG_{d}_x", .{i})) orelse return error.LabelEntryNotInLog;
        // Before the label the property is not protected.
        if (std.mem.indexOf(u8, log[tag_at..], try std.fmt.bufPrint(&buf, "MKR_{d}_", .{i})) != null) leaked += 1;
        var want_buf: [64]u8 = undefined;
        const want = try std.fmt.bufPrint(&want_buf, "MKR_{d}_{d}_x", .{ i, w.last[i - 1] });
        quicAll(&a, try std.fmt.bufPrint(&buf, "MATCH (n:R{d}) RETURN n.ssn", .{i}), 1, want) catch {
            lost += 1;
        };
    }
    if (leaked > 0 or lost > 0) std.debug.print("{d} of {d} rounds hold plaintext after the label; {d} lost the last accepted value\n", .{ leaked, race_rounds, lost });
    try testing.expectEqual(@as(usize, 0), leaked);
    try testing.expectEqual(@as(usize, 0), lost);
}

test "GD-2: a label change whose values cannot be sealed is refused before it is proposed, and the cluster goes on" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir_buf: [64]u8 = undefined;
    const data_dir = try std.fmt.bufPrint(&dir_buf, "/tmp/geode-gd2u-{d}", .{std.os.linux.getpid()});
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    try prepare(data_dir, &configure_p);
    // No master key: nothing can be sealed.
    var server = try Server.startCluster(data_dir, &.{"GEODE_MASTER_KEY="});
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    try fixture.firstClusterWrite(&a, "CREATE (:U {k: 1, ssn: 'plain before the label'})");
    try fixture.quicRefused(&a, "MATCH (n:U) SET n:P, n.tag = 'TAG_REFUSED'", "58030");
    const log = try raftLog(data_dir);
    defer testing.allocator.free(log);
    try testing.expect(std.mem.indexOf(u8, log, "plain before the label") != null);
    try testing.expect(std.mem.indexOf(u8, log, "TAG_REFUSED") == null);
    try quicOk(&a, "CREATE (:U {k: 2})");
    try quicOk(&a, "MATCH (n:U {k: 2}) SET n:P"); // nothing to seal
    std.Io.sleep(io(), .{ .nanoseconds = 300 * std.time.ns_per_ms }, .awake) catch {};
    try quicOk(&a, "MATCH (n:P {k: 2}) SET n.k = 3");
    try quicAll(&a, "MATCH (n:U {k: 1}) RETURN n.ssn", 1, "plain before the label");
}

/// A session that writes nodes of its own, one request after the other.
const Busy = struct {
    const sessions = 6;
    const writes = 25;
    /// What the whole run may take; the sessions stop there.
    const run_ms = 90_000;
    /// A write that waited for the FLE state while it held the graph lock
    /// blocked the snapshot's copy until its own 5 s limit.
    const slow_ms = 4_000;

    server: *Server,
    id: usize,
    fmt: enum { unprotected, value, label },
    start: i64,
    done: usize = 0,
    refused: usize = 0,
    slowest_ms: i64 = 0,
    failed: ?anyerror = null,

    fn nowMs() i64 {
        var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
        _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
        return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
    }

    fn run(self: *Busy) void {
        self.loop() catch |err| {
            self.failed = err;
        };
    }

    fn loop(self: *Busy) !void {
        var c = try self.server.admin("pii");
        defer c.deinit();
        for (0..writes) |i| {
            if (nowMs() - self.start > run_ms) return;
            var buf: [160]u8 = undefined;
            const q = switch (self.fmt) {
                .unprotected => try std.fmt.bufPrint(&buf, "MATCH (n:B{d}) SET n.w = {d}", .{ self.id, i }),
                .value => try std.fmt.bufPrint(&buf, "MATCH (n:B{d}) SET n.ssn = 'MKB_{d}_{d}_x'", .{ self.id, self.id, i }),
                .label => if (i % 2 == 0)
                    try std.fmt.bufPrint(&buf, "MATCH (n:B{d}) SET n:P, n.ssn = 'MKB_{d}_{d}_x'", .{ self.id, self.id, i })
                else
                    try std.fmt.bufPrint(&buf, "MATCH (n:B{d}) SET n:P; MATCH (n:B{d}) SET n.ssn = 'MKB_{d}_{d}_x'", .{ self.id, self.id, self.id, i }),
            };
            const t = nowMs();
            var r = try c.executeAndCollect(testing.allocator, q, util.emptyParams(), 100);
            defer r.deinit(testing.allocator);
            self.slowest_ms = @max(self.slowest_ms, nowMs() - t);
            if (r.error_code) |code| {
                self.refused += 1;
                if (self.refused == 1) std.debug.print("{s}: {s} {?s}\n", .{ q, code, r.error_message });
            } else self.done += 1;
        }
    }
};

test "audit second review 1: concurrent writers and Raft snapshots do not wait for each other (no write refused, none slow), and protected values stay sealed" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir_buf: [64]u8 = undefined;
    const data_dir = try std.fmt.bufPrint(&dir_buf, "/tmp/geode-gd2s-{d}", .{std.os.linux.getpid()});
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    try prepare(data_dir, &configure_p);
    var server = try Server.startCluster(data_dir, &.{"GEODE_RAFT_SNAPSHOT_ENTRIES=20"});
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    try fixture.firstClusterWrite(&a, "CREATE (:Z {k: 1})");
    var bad = false;
    inline for (.{ .unprotected, .value, .label }) |kind| {
        const base: usize = 10 * @as(usize, @intFromEnum(@as(@FieldType(Busy, "fmt"), kind)));
        for (0..Busy.sessions) |i| {
            if (kind == .value) try fmtOk(&a, "CREATE (:B{d}:P {{k: 1}})", .{base + i}) else try fmtOk(&a, "CREATE (:B{d} {{k: 1}})", .{base + i});
        }
        const start = Busy.nowMs();
        var busy: [Busy.sessions]Busy = undefined;
        var threads: [Busy.sessions]std.Thread = undefined;
        for (&busy, &threads, 0..) |*b, *t, i| {
            b.* = .{ .server = &server, .id = base + i, .fmt = kind, .start = start };
            t.* = try std.Thread.spawn(.{}, Busy.run, .{b});
        }
        for (threads) |t| t.join();
        var done: usize = 0;
        var refused: usize = 0;
        var slowest: i64 = 0;
        for (busy) |b| {
            if (b.failed) |err| return err;
            done += b.done;
            refused += b.refused;
            slowest = @max(slowest, b.slowest_ms);
        }
        if (done != Busy.sessions * Busy.writes or slowest > Busy.slow_ms) {
            std.debug.print("{s}: {d} of {d} writes done, {d} refused, the slowest took {d} ms, all {d} ms\n", .{ @tagName(kind), done, Busy.sessions * Busy.writes, refused, slowest, Busy.nowMs() - start });
            bad = true;
        }
    }
    // Snapshots were taken, or the run proves nothing.
    const out = try server.handle.readLogTail(testing.allocator, 1 << 26);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.count(u8, out, "snapshot taken") >= 3);
    try testing.expect(!bad);
    try testing.expect(!try fixture.dirContains(data_dir, "MKB_"));
}
