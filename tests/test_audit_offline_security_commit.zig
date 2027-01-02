// Audit 2026-12-22, SEC-WC review: an offline `geode user`, `role`, `grant` or
// `auth init` committed every write by itself and sealed the chain last, so a
// command killed in the middle left records the chain did not cover: the next
// command and the server's start were refused (AUTH TAMPER DETECTED). `geode
// auth verify` after a server killed between two engine commits reported the
// same mismatch, which the server's own start undoes.
//
// Each command is killed (SIGKILL, the Debug build's hook) before each record
// it seals and before each engine commit, on the built executable. No answer
// is simulated: the store is read back with `geode auth verify`, `geode user
// list` and a server's start.
//
// CANARY: REQ=REQ-AUDIT-SECWC-OFFLINE-UNIT; FEATURE="OfflineAuthStoreSafety"; ASPECT=KilledCommand; STATUS=TESTED; TEST=tests/test_audit_offline_security_commit.zig; OWNER=security; UPDATED=2026-12-23

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const test_scratch = @import("test_scratch.zig");
const util = @import("proto_test_util.zig");
const hang_watch = @import("hang_watch.zig");
const exe = @import("geode_test_bin").geode_exe;

const pw = "Correct Horse Battery Staple 1";
/// What the hook counts: records sealed, and engine commits.
const kill_keys = [_][]const u8{ "hmac", "$commit" };
const max_kills = 60;
/// A command that writes nothing for longer hangs.
const idle_limit_ms = 60_000;

const Ran = struct { code: ?u8, text: []u8 };

/// Runs geode with `args`; `code` is null when it was killed.
fn geodeRun(t: std.mem.Allocator, args: []const []const u8, kill: ?struct { key: []const u8, after: usize }) !Ran {
    var env = try std.Io.Threaded.global_single_threaded.environ.process_environ.createMap(t);
    try env.put("GEODE_ADMIN_USERNAME", util.defaultUsername());
    try env.put("GEODE_ADMIN_PASSWORD", util.defaultPassword());
    if (kill) |k| {
        try env.put("GEODE_TEST_STATEMENT_KILL_KEY", k.key);
        try env.put("GEODE_TEST_STATEMENT_KILL_AFTER", try std.fmt.allocPrint(t, "{d}", .{k.after}));
    }
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(t, exe);
    try argv.appendSlice(t, args);
    // Every call ends with the store's directory; the output goes beside it.
    const out = try std.fmt.allocPrint(t, "{s}.out", .{args[args.len - 1]});
    const r = try hang_watch.run(t, argv.items, &env, out, idle_limit_ms);
    std.debug.print("{d} ms: {s} {s}, kill at {s} {d}: {any}\n", .{ r.ms, args[0], args[1], if (kill) |k| k.key else "-", if (kill) |k| k.after else 0, r.code });
    return .{ .code = r.code, .text = r.text };
}

fn ok(t: std.mem.Allocator, args: []const []const u8) ![]u8 {
    const r = try geodeRun(t, args, null);
    if (r.code == 0) return r.text;
    std.debug.print("geode {s} {s}: {any}\n{s}\n", .{ args[0], args[1], r.code, r.text });
    return error.CommandFailed;
}

fn has(text: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, text, needle) != null;
}

/// What the store says of what `cmd` changes.
fn stateOf(t: std.mem.Allocator, data: []const u8, cmd: Command) ![]u8 {
    const what = cmd.args[0];
    const of_kept = std.mem.eql(u8, cmd.args[1], "assign-role") or std.mem.eql(u8, cmd.args[1], "disable");
    const text = try ok(t, if (std.mem.eql(u8, what, "role"))
        &.{ "role", "list", "--data-dir", data }
    else if (!std.mem.eql(u8, what, "user"))
        &.{ "user", "permissions", "kept", "--data-dir", data }
    else if (of_kept)
        &.{ "user", "show", "kept", "--data-dir", data }
    else
        &.{ "user", "list", "--data-dir", data });
    var all: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |l| for ([_][]const u8{ "- ", "Email:", "Role:", "Status:", "  g:" }) |p| {
        if (std.mem.startsWith(u8, l, p)) try all.print(t, "{s}\n", .{l});
    };
    return all.items;
}

/// One command's kills: about 30 of them, three processes each.
const time_limit_s = 12 * 60;

const Command = struct { args: []const []const u8, says: []const u8 };

/// `cmd` killed at each point in turn; then it runs to its end.
/// Returns the kills between two engine commits.
fn killEverywhere(a: std.mem.Allocator, data: []const u8, cmd: Command, wrong: *usize, started: std.Io.Timestamp) !usize {
    var kills: usize = 0;
    var commit_kills: usize = 0;
    const clock = std.Io.Threaded.global_single_threaded.io();
    var unchanged: std.ArrayList(u8) = .empty;
    defer unchanged.deinit(a);
    for (kill_keys) |key| {
        var after: usize = 1;
        while (after < max_kills) : (after += 1) {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const t = arena.allocator();
            const seconds = started.untilNow(clock, .awake).toSeconds();
            if (seconds > time_limit_s) {
                std.debug.print("{d} s, at {s} {s}, {d} x {s}\n", .{ seconds, cmd.args[0], cmd.args[1], after, key });
                return error.TooSlow;
            }
            const before = if (after > 1) unchanged.items else try stateOf(t, data, cmd);
            if (after == 1) {
                unchanged.clearRetainingCapacity();
                try unchanged.appendSlice(a, before);
            }
            var args: std.ArrayList([]const u8) = .empty;
            try args.appendSlice(t, cmd.args);
            try args.appendSlice(t, &.{ "--data-dir", data });
            const r = try geodeRun(t, args.items, .{ .key = key, .after = after });
            if (r.code) |code| {
                // The other key's round starts from the changed store.
                if (code != 0) {
                    std.debug.print("{s} {s}: exit {d}\n{s}\n", .{ cmd.args[0], cmd.args[1], code, r.text });
                    return error.CommandFailed;
                }
                try testing.expect(has(r.text, cmd.says));
                break;
            }
            kills += 1;
            if (std.mem.eql(u8, key, "$commit")) commit_kills += 1;
            const verified = try geodeRun(t, &.{ "auth", "verify", "--data-dir", data }, null);
            if (verified.code != 0) {
                wrong.* += 1;
                std.debug.print("{s} {s} killed after {d} x {s}: geode auth verify: {s}\n", .{ cmd.args[0], cmd.args[1], after, key, verified.text });
                return error.ChainDamaged;
            }
            const now = try stateOf(t, data, cmd);
            const said = has(r.text, cmd.says);
            if (!std.mem.eql(u8, before, now)) {
                // Whole, then: running it again must be possible from here on.
                std.debug.print("{s} {s} killed after {d} x {s}: stored\n", .{ cmd.args[0], cmd.args[1], after, key });
                break;
            }
            if (said) {
                wrong.* += 1;
                std.debug.print("{s} {s} killed after {d} x {s}: said it was done; it is not stored\n", .{ cmd.args[0], cmd.args[1], after, key });
            }
        }
        try testing.expect(after < max_kills);
        // Once more from the start for the commits: the command is repeatable.
        if (std.mem.eql(u8, key, kill_keys[0]) and !repeatable(cmd)) {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            for (undoOf(cmd)) |u| {
                var args: std.ArrayList([]const u8) = .empty;
                try args.appendSlice(arena.allocator(), u);
                try args.appendSlice(arena.allocator(), &.{ "--data-dir", data });
                _ = try ok(arena.allocator(), args.items);
            }
        }
    }
    try testing.expect(kills > 0);
    return commit_kills;
}

fn repeatable(cmd: Command) bool {
    return undoOf(cmd).len == 0;
}

/// The commands that take `cmd` back.
fn undoOf(cmd: Command) []const []const []const u8 {
    const name = cmd.args[1];
    if (std.mem.eql(u8, cmd.args[0], "grant")) return &.{&.{ "revoke", "ALL", "--graph", "g", "--from", "kept" }};
    if (std.mem.eql(u8, cmd.args[0], "revoke")) return &.{&.{ "grant", "ALL", "--graph", "g", "--to", "kept" }};
    if (std.mem.eql(u8, cmd.args[0], "role")) return &.{&.{ "role", "delete", "auditors" }};
    if (std.mem.eql(u8, name, "create")) return &.{&.{ "user", "delete", "fresh", "--yes" }};
    if (std.mem.eql(u8, name, "disable")) return &.{&.{ "user", "enable", "kept" }};
    if (std.mem.eql(u8, name, "assign-role")) return &.{&.{ "user", "assign-role", "kept", "readonly" }};
    if (std.mem.eql(u8, name, "delete")) return &.{&.{ "user", "create", "fresh", "f@example.com", "--password", pw, "--role", "readonly" }};
    return &.{};
}

const commands = [_]Command{
    .{ .args = &.{ "user", "create", "fresh", "f@example.com", "--password", pw, "--role", "readonly" }, .says = "created successfully" },
    .{ .args = &.{ "user", "delete", "fresh", "--yes" }, .says = "deleted" },
    .{ .args = &.{ "user", "assign-role", "kept", "admin" }, .says = "Assigned role" },
    .{ .args = &.{ "user", "disable", "kept" }, .says = "disabled" },
    .{ .args = &.{ "role", "create", "auditors", "audit" }, .says = "created successfully" },
    .{ .args = &.{ "grant", "ALL", "--graph", "g", "--to", "kept" }, .says = "Granted" },
    .{ .args = &.{ "revoke", "ALL", "--graph", "g", "--from", "kept" }, .says = "Revoked" },
};

/// One command on a store of its own; all of them run at once.
const CommandRun = struct {
    a: std.mem.Allocator,
    cmd: Command,
    data: []const u8,
    commit_kills: usize = 0,
    failed: ?anyerror = null,

    fn go(self: *CommandRun) void {
        self.run() catch |err| {
            std.debug.print("{s} {s}: {t}\n", .{ self.cmd.args[0], self.cmd.args[1], err });
            self.failed = err;
        };
    }

    fn run(self: *CommandRun) !void {
        var arena = std.heap.ArenaAllocator.init(self.a);
        defer arena.deinit();
        const t = arena.allocator();
        const started = std.Io.Timestamp.now(std.Io.Threaded.global_single_threaded.io(), .awake);
        _ = try ok(t, &.{ "auth", "init", "--data-dir", self.data });
        try createdByServer(self.a, t, self.data, &.{ "early1", "early2", "kept" });
        _ = try ok(t, &.{ "user", "assign-role", "kept", "readonly", "--data-dir", self.data });
        // What the command takes away has to be there.
        const name = self.cmd.args[1];
        const takes = std.mem.eql(u8, name, "delete") or std.mem.eql(u8, self.cmd.args[0], "revoke");
        if (takes) for (undoOf(self.cmd)) |make| {
            _ = try ok(t, try std.mem.concat(t, []const u8, &.{ make, &.{ "--data-dir", self.data } }));
        };
        var wrong: usize = 0;
        self.commit_kills = try killEverywhere(self.a, self.data, self.cmd, &wrong, started);
        try testing.expectEqual(@as(usize, 0), wrong);
    }
};

test "SEC-WC: an offline security command killed anywhere leaves its change whole or absent and a chain that verifies" {
    if (builtin.os.tag != .linux or builtin.mode != .Debug) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("audit-offline-commit");
    defer scratch.remove();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const t = arena.allocator();
    var runs: [commands.len]CommandRun = undefined;
    var threads: [commands.len]std.Thread = undefined;
    for (&runs, &threads, commands, 0..) |*run, *thread, cmd, i| {
        run.* = .{ .a = a, .cmd = cmd, .data = try std.fmt.allocPrint(t, "{s}/data{d}", .{ scratch.path(), i }) };
        thread.* = try std.Thread.spawn(.{}, CommandRun.go, .{run});
    }
    for (threads) |thread| thread.join();
    var commit_kills: usize = 0;
    for (runs) |run| {
        if (run.failed) |err| return err;
        commit_kills += run.commit_kills;
    }
    try testing.expect(commit_kills > 0);
    const data = runs[0].data;

    // The server's start finds the store of a killed command sound too.
    const killed = try geodeRun(t, &.{ "user", "create", "late", "l@example.com", "--password", pw, "--data-dir", data }, .{ .key = "hmac", .after = 1 });
    try testing.expectEqual(@as(?u8, null), killed.code);
    const quic = try util.formatAddr(t, try util.getRandomPort());
    var handle = try util.spawnServer(a, &.{ exe, "serve", "--listen", quic, "--data-dir", data }, null);
    util.waitForServerReady(a, quic, 60000) catch |err| {
        handle.deinit();
        return err;
    };
    try testing.expectEqual(.exited, handle.stopGracefully(60000));
}

test "SEC-WC: a first geode auth init killed anywhere can be run again" {
    if (builtin.os.tag != .linux or builtin.mode != .Debug) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("audit-offline-init");
    defer scratch.remove();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const t = arena.allocator();
    for (kill_keys) |key| {
        const data = try std.fmt.allocPrint(t, "{s}/{s}", .{ scratch.path(), key });
        var after: usize = 1;
        var kills: usize = 0;
        while (after < max_kills) : (after += 1) {
            const r = try geodeRun(t, &.{ "auth", "init", "--data-dir", data }, .{ .key = key, .after = after });
            if (r.code) |code| {
                try testing.expectEqual(@as(u8, 0), code);
                break;
            }
            kills += 1;
            // Whole, or nothing of it; then the check says that there is no chain.
            const checked = try geodeRun(t, &.{ "auth", "verify", "--data-dir", data }, null);
            if (checked.code != 0) {
                try testing.expectEqual(@as(?u8, 1), checked.code);
                try testing.expect(has(checked.text, "NOT verified: 0 records") and has(checked.text, "was interrupted"));
            }
            // Stored whole before the kill: a second init would be refused.
            if (has(try ok(t, &.{ "user", "list", "--data-dir", data }), "- ")) break;
        }
        try testing.expect(kills > 0 and after < max_kills);
        _ = try ok(t, &.{ "auth", "verify", "--data-dir", data });
    }
}

test "SEC-WC: geode auth verify after a server killed between two engine commits of a security change" {
    if (builtin.os.tag != .linux or builtin.mode != .Debug) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("audit-server-commit");
    defer scratch.remove();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const t = arena.allocator();
    const data = try std.fmt.allocPrint(t, "{s}/data", .{scratch.path()});
    _ = try ok(t, &.{ "auth", "init", "--data-dir", data });
    var kills: usize = 0;
    for (1..16) |after| {
        if (try serverKilled(a, t, data, after)) kills += 1;
        const r = try geodeRun(t, &.{ "auth", "verify", "--data-dir", data }, null);
        if (r.code != 0) {
            std.debug.print("killed after {d} commits: {s}\n", .{ after, r.text });
            return error.ChainDamaged;
        }
    }
    try testing.expect(kills > 1);
}

/// A server creates `names` and stops. The first change of every process
/// writes on the engine shard where `auth init` put its records; the later
/// ones of a server go to other shards, so that a change to them takes
/// several engine commits.
fn createdByServer(a: std.mem.Allocator, t: std.mem.Allocator, data: []const u8, names: []const []const u8) !void {
    const quic = try util.formatAddr(t, try util.getRandomPort());
    var handle = try util.spawnServer(a, &.{ exe, "serve", "--listen", quic, "--data-dir", data }, null);
    errdefer handle.deinit();
    try util.waitForServerReady(a, quic, 60000);
    for (names) |name| try createUser(a, quic, try std.fmt.allocPrint(t, "CREATE USER {s} SET PASSWORD '{s}'", .{ name, pw }));
    try testing.expectEqual(.exited, handle.stopGracefully(60000));
}

/// A server that kills itself after `after` engine commits, asked to create
/// users; it is gone at the end. Did it kill itself?
fn serverKilled(a: std.mem.Allocator, t: std.mem.Allocator, data: []const u8, after: usize) !bool {
    const quic = try util.formatAddr(t, try util.getRandomPort());
    var handle = try util.spawnServer(a, &.{ exe, "serve", "--listen", quic, "--data-dir", data }, &.{
        "GEODE_TEST_STATEMENT_KILL_KEY=$commit",
        try std.fmt.allocPrint(t, "GEODE_TEST_STATEMENT_KILL_AFTER={d}", .{after}),
    });
    defer handle.deinit(); // SIGKILL
    const pid = handle.child.id.?;
    var tries: usize = 0;
    while (util.processAlive(pid)) : (tries += 1) {
        var probe = util.QuicProtoClient.connect(a, quic) catch |err| {
            if (tries >= 300) return err;
            try std.Io.sleep(std.Io.Threaded.global_single_threaded.io(), .fromMilliseconds(200), .awake);
            continue;
        };
        probe.deinit();
        for (0..3) |i| {
            const q = try std.fmt.allocPrint(t, "CREATE USER made{d}_{d} SET PASSWORD '{s}'", .{ after, i, pw });
            createUser(a, quic, q) catch |err| {
                if (util.processAlive(pid)) return err;
                break;
            };
        }
        break;
    }
    return !util.processAlive(pid);
}

fn createUser(a: std.mem.Allocator, quic: []const u8, q: []const u8) !void {
    var c = try util.QuicProtoClient.connect(a, quic);
    defer c.deinit();
    var h = try c.hello(a, util.defaultUsername(), util.defaultPassword());
    defer h.deinit(a);
    if (!h.success) return error.HelloRefused;
    var r = try c.executeAndCollect(a, q, util.emptyParams(), 100);
    defer r.deinit(a);
    if (r.error_code) |code| {
        std.debug.print("{s}: {s} {s}\n", .{ q, code, r.error_message orelse "" });
        return error.StatementFailed;
    }
}
