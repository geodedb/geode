// Audit 2026-12-22, SEC-WC: a security graph that cannot be read is not an
// empty one.
//
// `getNodesByLabel` answers null for a damaged graph as for one without the
// label. A server whose `__geode_security` was damaged started with no users
// and without its policies, `geode auth verify` said "0 records, integrity
// OK", and a login used a record no chain check had seen.
//
// The damage is made on disk: every written page of the security graph's
// nodes.store is zeroed after a clean stop, on a plain and on an encrypted
// store.
//
// CANARY: REQ=REQ-AUDIT-SECWC-UNREADABLE; FEATURE="AuthGraphManager Integration"; ASPECT=UnreadableIsNotEmpty; STATUS=TESTED; TEST=tests/test_audit_auth_unreadable.zig; OWNER=security; UPDATED=2026-12-24
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const test_scratch = @import("test_scratch.zig");
const util = @import("proto_test_util.zig");
const srv = @import("audit_auth_server.zig");
const pw = srv.pw;
const io = std.Io.Threaded.global_single_threaded.io();
const page_size = 8192;
const read = "USE GRAPH g2; MATCH (n) RETURN count(n) AS c";

/// `geode args` with `env`, ended after 30 s (exit code 124).
fn geode(t: std.mem.Allocator, env: []const []const u8, args: []const []const u8) !srv.Ran {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(t, "/usr/bin/env");
    try argv.appendSlice(t, env);
    try argv.appendSlice(t, &.{ "timeout", "30", srv.exe });
    try argv.appendSlice(t, args);
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const r = try std.process.run(t, threaded.io(), .{ .argv = argv.items });
    return .{ .code = if (r.term == .exited) r.term.exited else null, .text = try std.mem.concat(t, u8, &.{ r.stdout, r.stderr }) };
}

/// Zero every written page of the security graph's node stores (its root has
/// the audit log) and take away what a start could rebuild it from.
fn damage(t: std.mem.Allocator, data: []const u8) !void {
    var root = try std.Io.Dir.cwd().openDir(io, data, .{ .iterate = true });
    defer root.close(io);
    var zeroed: usize = 0;
    var it = root.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .directory) continue;
        _ = root.statFile(io, try std.fmt.allocPrint(t, "{s}/audit.jsonl", .{e.name}), .{}) catch continue;
        var dir = try root.openDir(io, e.name, .{ .iterate = true });
        defer dir.close(io);
        var walker = try dir.walk(t);
        defer walker.deinit();
        while (try walker.next(io)) |f| {
            if (f.kind != .file) continue;
            if (std.mem.startsWith(u8, f.basename, "hydration_") and std.mem.endsWith(u8, f.basename, ".snap")) {
                try f.dir.deleteFile(io, f.basename);
                continue;
            }
            const labels = std.mem.eql(u8, f.basename, "labels.idx");
            if (!labels and !std.mem.eql(u8, f.basename, "nodes.store")) continue;
            var file = try f.dir.openFile(io, f.basename, .{ .mode = .read_write });
            defer file.close(io);
            if (labels) {
                try file.setLength(io, 0);
                continue;
            }
            const len = try file.length(io);
            var page: u64 = 0;
            while ((page + 1) * page_size <= len) : (page += 1) {
                var header: [32]u8 = undefined;
                _ = try file.readPositionalAll(io, &header, page * page_size);
                if (std.mem.allEqual(u8, &header, 0)) continue;
                try file.writePositionalAll(io, &(@as([page_size]u8, @splat(0))), page * page_size);
                zeroed += 1;
            }
        }
    }
    try testing.expect(zeroed > 0);
}

fn damagedStore(t: std.mem.Allocator, scratch: []const u8, env: []const []const u8) !void {
    const data = try std.fmt.allocPrint(t, "{s}/data", .{scratch});
    const file = try std.fmt.allocPrint(t, "{s}/b.geode", .{scratch});
    {
        var s = try srv.Server.startWith(t, data, &.{}, env);
        defer s.stop();
        try s.admin(&.{ "CREATE GRAPH g2", "CREATE USER reader SET PASSWORD '" ++ pw ++ "'", "GRANT READ ON GRAPH g2 TO reader" });
    }
    try (try geode(t, env, &.{ "backup", "create", "--local", "--data-dir", data, "--output", file })).expect(0, &.{});
    try (try geode(t, env, &.{ "auth", "verify", "--data-dir", data })).expect(0, &.{"integrity OK"});
    try damage(t, data);

    var wrong: usize = 0;
    const listen = try util.formatAddr(t, try util.getRandomPort());
    const Do = struct { args: []const []const u8, code: u8 };
    for ([_]Do{
        .{ .args = &.{ "serve", "--listen", listen, "--data-dir", data }, .code = 65 },
        .{ .args = &.{ "auth", "verify", "--data-dir", data }, .code = 1 },
        .{ .args = &.{ "user", "list", "--data-dir", data }, .code = 1 },
        .{ .args = &.{ "auth", "init", "--data-dir", data }, .code = 1 },
    }) |do| {
        const r = try geode(t, env, do.args);
        std.debug.print("geode {s} {s}: exit {any}\n", .{ do.args[0], do.args[1], r.code });
        r.expect(do.code, &.{ "cannot be read", "Copy the whole data directory first", "geode storage verify" }) catch {
            wrong += 1;
        };
        if (std.mem.indexOf(u8, r.text, "integrity OK") != null) wrong += 1;
    }
    try testing.expectEqual(@as(usize, 0), wrong);
    // The way out it names: the check finds the damage, the backup works.
    const verify = try geode(t, env, &.{ "storage", "verify", "--data-dir", data });
    try verify.expect(1, &.{"graph __geode_security cannot be read"});
    const restored = try std.fmt.allocPrint(t, "{s}/restored", .{scratch});
    const key_file: []const []const u8 = if (env.len > 0) &.{} else &.{ "--hmac-key-file", try std.fmt.allocPrint(t, "{s}/.geode_hmac_key", .{data}) };
    try (try geode(t, env, try std.mem.concat(t, []const u8, &.{ &.{ "restore", file, "--data-dir", restored, "--yes" }, key_file }))).expect(0, &.{});
    var s = try srv.Server.startWith(t, restored, &.{}, env);
    defer s.stop();
    try testing.expectEqual(@as(?[]const u8, null), try s.run("reader", pw, &.{read}));
}

test "SEC-WC: a damaged security graph refuses the start and the offline commands, and names the way out" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const key = "GEODE_TDE_KEY=" ++ ("5a" ** 32);
    var failed: usize = 0;
    for ([_][]const []const u8{ &.{}, &.{key} }, [_][]const u8{ "plain", "encrypted" }) |env, name| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var scratch = try test_scratch.ScratchDir.create("audit-auth-unreadable");
        defer scratch.remove();
        damagedStore(arena.allocator(), scratch.path(), env) catch |err| {
            std.debug.print("{s} store: {s}\n", .{ name, @errorName(err) });
            failed += 1;
        };
    }
    try testing.expectEqual(@as(usize, 0), failed);
}

test "SEC-WC: geode auth verify does not call a store intact whose records are all gone" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = arena.allocator();
    var scratch = try test_scratch.ScratchDir.create("audit-auth-emptied");
    defer scratch.remove();
    const data = try std.fmt.allocPrint(t, "{s}/data", .{scratch.path()});
    {
        var s = try srv.Server.start(t, data);
        s.stop();
    }
    {
        var st = try srv.Store.open(data);
        defer st.close();
        for ([_][]const u8{ "User", "Role", "Permission", "AuthChainRoot" }) |label| {
            const nodes = try t.dupe(u64, st.store.getNodesByLabel("__geode_security", label) orelse &.{});
            for (nodes) |n| st.store.deleteNode(n);
        }
    }
    const r = try geode(t, &.{}, &.{ "auth", "verify", "--data-dir", data });
    try r.expect(1, &.{ "NOT verified", "once had an auth chain" });
}
