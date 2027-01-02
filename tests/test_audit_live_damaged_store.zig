// LIVE-E and the silent zero of the 2026-12-22 audit: a store with a graph that
// cannot be opened, or that has a page nobody can read.
//
// 1. `geode storage verify` answered PASS and exit 0 on it, and wrote to the
//    store it was asked about (recovery, a checkpoint, .geode.lock).
// 2. A server on it must answer an error, or what the undamaged graph answers,
//    never fewer rows, on QUIC and gRPC and after a restart, and must not start
//    a new graph in the place of the damaged one.
//
// The stores are made by a real server and damaged on disk.
//
// CANARY: REQ=REQ-AUDIT-LIVE-VERIFY; FEATURE="Storage CLI"; ASPECT=DamagedGraphFails; STATUS=TESTED; TEST=tests/test_audit_live_damaged_store.zig; OWNER=storage; UPDATED=2026-12-23
// CANARY: REQ=REQ-AUDIT-LIVE-NO-SILENT-ZERO; FEATURE="StorageIntegrity"; ASPECT=DamagedGraphNeverAnswersLess; STATUS=TESTED; TEST=tests/test_audit_live_damaged_store.zig; OWNER=storage; UPDATED=2026-12-23
const std = @import("std");
const builtin = @import("builtin");
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const scratch = @import("test_scratch.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = std.Io.Threaded.global_single_threaded.io();
const cwd = std.Io.Dir.cwd;

const page_size = 8192;
const nodes_per_graph = 120;
const tde_key = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff";

// ---------------------------------------------------------------- the store

const Stop = enum { cleanly, kill };

const Server = struct {
    handle: util.ServerHandle,
    grpc: []u8,

    fn start(data_dir: []const u8, sealed: bool) !Server {
        const port = try util.getRandomPort();
        const addr = try util.formatAddr(gpa, port);
        const grpc = try util.formatAddr(gpa, try util.getRandomTcpPort());
        errdefer gpa.free(grpc);
        // A store the caller's environment names is never opened.
        const named = try std.fmt.allocPrint(gpa, "GEODE_DATA_DIR={s}", .{data_dir});
        defer gpa.free(named);
        var handle = util.spawnServer(gpa, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--listen-grpc", grpc, "--data-dir", data_dir }, if (sealed) &.{ named, "GEODE_GRPC_ALLOW_PLAINTEXT_FALLBACK=1", "GEODE_LSP_PORT=0", "GEODE_TDE_KEY=" ++ tde_key } else &.{ named, "GEODE_GRPC_ALLOW_PLAINTEXT_FALLBACK=1", "GEODE_LSP_PORT=0" }) catch |err| {
            gpa.free(addr);
            return err;
        };
        handle.port = port;
        handle.addr = addr;
        errdefer handle.deinit();
        util.waitForSpawnedServer(&handle, 90_000) catch |err| {
            handle.reportStartupFailure(err);
            return err;
        };
        return .{ .handle = handle, .grpc = grpc };
    }

    /// SIGTERM, or SIGKILL so that the WALs stay full.
    fn stop(self: *Server, how: Stop) !void {
        defer gpa.free(self.grpc);
        switch (how) {
            .kill => self.handle.deinit(),
            .cleanly => if (self.handle.stopGracefully(60_000) != .exited) return error.ServerDidNotStop,
        }
    }
};

const Client = union(enum) {
    quic: util.QuicProtoClient,
    grpc: util.GrpcProtoClient,

    fn connect(server: *const Server, which: enum { quic, grpc }) !Client {
        switch (which) {
            .quic => {
                var c = try util.QuicProtoClient.connect(gpa, server.handle.getAddr());
                errdefer c.deinit();
                var h = try c.hello(gpa, util.defaultUsername(), util.defaultPassword());
                defer h.deinit(gpa);
                if (!h.success) return error.HelloFailed;
                return .{ .quic = c };
            },
            .grpc => {
                var c = try util.GrpcProtoClient.connect(gpa, server.grpc);
                errdefer c.deinit();
                var h = try c.hello(gpa, util.defaultUsername(), util.defaultPassword());
                defer h.deinit(gpa);
                if (!h.success) return error.HelloFailed;
                return .{ .grpc = c };
            },
        }
    }

    fn deinit(self: *Client) void {
        switch (self.*) {
            inline else => |*c| c.deinit(),
        }
    }

    /// The rows of `q` as text, or `error: ...`; `late: ...` when the client
    /// was left waiting. Caller frees.
    fn ask(self: *Client, q: []const u8) ![]u8 {
        const start = std.Io.Clock.awake.now(std.testing.io);
        const a = try self.answer(q);
        const ms = start.untilNow(std.testing.io, .awake).toMilliseconds();
        if (ms < 30_000) return a;
        defer gpa.free(a);
        return std.fmt.allocPrint(gpa, "late: after {d} ms: {s}", .{ ms, a });
    }

    fn answer(self: *Client, q: []const u8) ![]u8 {
        var r = (switch (self.*) {
            inline else => |*c| c.executeAndCollect(gpa, q, util.emptyParams(), 1000),
        }) catch |err| return std.fmt.allocPrint(gpa, "error: {t}", .{err});
        defer r.deinit(gpa);
        if (r.error_code) |code| return std.fmt.allocPrint(gpa, "error: {s} {s}", .{ code, r.error_message orelse "" });
        // Order is not promised: rows are sorted.
        var rows: std.ArrayList([]u8) = .empty;
        defer {
            for (rows.items) |x| gpa.free(x);
            rows.deinit(gpa);
        }
        for (r.rows) |row| {
            var out: std.Io.Writer.Allocating = .init(gpa);
            defer out.deinit();
            for (row) |cell| switch (cell) {
                .string => |s| try out.writer.print("|{s}", .{s}),
                .int => |i| try out.writer.print("|{d}", .{i}),
                .null => try out.writer.writeAll("|null"),
                .node => |n| try out.writer.print("|node {d} {d}", .{ n.label_count, n.property_count }),
                .edge => |e| try out.writer.print("|edge {s}", .{e.label}),
                else => try out.writer.writeAll("|other"),
            };
            const line = try out.toOwnedSlice();
            errdefer gpa.free(line);
            try rows.append(gpa, line);
        }
        std.mem.sort([]u8, rows.items, {}, struct {
            fn less(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        const body = try std.mem.join(gpa, "\n", rows.items);
        defer gpa.free(body);
        return std.fmt.allocPrint(gpa, "{d} rows\n{s}", .{ r.rows.len, body });
    }

    fn ok(self: *Client, q: []const u8) !void {
        const a = try self.ask(q);
        defer gpa.free(a);
        if (!isError(a)) return;
        std.debug.print("setup: '{s}' answered {s}\n", .{ q, a });
        return error.SetupFailed;
    }
};

fn isError(answer: []const u8) bool {
    return std.mem.startsWith(u8, answer, "error: ");
}

/// `default` and `g1` will be damaged; `sound` never is.
const graphs = [_][]const u8{ "default", "g1", "sound" };

fn seed(client: *Client) !void {
    var buf: [256]u8 = undefined;
    for (graphs) |g| {
        if (!std.mem.eql(u8, g, "default")) try client.ok(try std.fmt.bufPrint(&buf, "CREATE GRAPH {s}", .{g}));
        try client.ok(try std.fmt.bufPrint(&buf, "USE GRAPH {s}", .{g}));
        for (0..nodes_per_graph) |i| try client.ok(try std.fmt.bufPrint(&buf, "CREATE (:P {{i: {d}, name: 'name-{d}'}})", .{ i, i }));
        for (0..nodes_per_graph / 2) |i| try client.ok(try std.fmt.bufPrint(&buf, "MATCH (a:P {{i: {d}}}), (b:P {{i: {d}}}) CREATE (a)-[:R {{w: {d}}}]->(b)", .{ i, i + 1, i }));
    }
    try client.ok("USE GRAPH default");
}

/// A store made by a server, stopped as told.
fn makeStore(dir: []const u8, how: Stop, sealed: bool) !void {
    try cwd().createDirPath(io, dir);
    var server = try Server.start(dir, sealed);
    {
        errdefer server.stop(.kill) catch {};
        var client = try Client.connect(&server, .quic);
        defer client.deinit();
        try seed(&client);
    }
    try server.stop(how);
}

// --------------------------------------------------------------- the damage

const Damage = enum {
    /// The graph's list of shards.
    manifest,
    /// A record in the middle of a shard's log.
    wal,
    /// The directory is gone.
    directory,
    nodes,
    /// Zeros in place of a page: it reads as one never written.
    zeroed,
    props,
    adj_out,
    vars,

    /// The graph cannot be opened at all: nothing of it may be answered.
    fn closes(self: Damage) bool {
        return switch (self) {
            .manifest, .wal, .directory => true,
            else => false,
        };
    }

    fn file(self: Damage) []const u8 {
        return switch (self) {
            .manifest => "shard_manifest.json",
            .wal => "graph.wal",
            .directory => "",
            .nodes, .zeroed => "nodes.store",
            .props => "props.store",
            .adj_out => "adj_out.store",
            .vars => "var.store",
        };
    }
};

/// Damages the graph `dir` (its path) and returns the path of the damaged
/// file relative to it. Caller frees.
fn damage(dir: []const u8, what: Damage) ![]u8 {
    if (what == .directory) {
        try cwd().deleteTree(io, dir);
        return gpa.dupe(u8, "");
    }
    var d = try cwd().openDir(io, dir, .{ .iterate = true });
    defer d.close(io);
    if (what == .manifest) {
        try d.writeFile(io, .{ .sub_path = what.file(), .data = "not a manifest" });
        return gpa.dupe(u8, what.file());
    }
    // The largest file of the name: one that holds something.
    var best: ?[]u8 = null;
    errdefer if (best) |b| gpa.free(b);
    var best_len: u64 = 0;
    var walker = try d.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |e| {
        if (e.kind != .file or !std.mem.eql(u8, e.basename, what.file())) continue;
        const len = (try e.dir.statFile(io, e.basename, .{})).size;
        if (len <= best_len) continue;
        best_len = len;
        if (best) |b| gpa.free(b);
        best = null;
        best = try gpa.dupe(u8, e.path);
    }
    const path = best orelse return error.NothingToDamage;
    var f = try d.openFile(io, path, .{ .mode = .read_write });
    defer f.close(io);
    var at: u64 = undefined;
    if (what == .wal) {
        if (best_len < 4 * page_size) return error.WalTooShort;
        at = best_len / 2;
    } else {
        // A written page, in its body.
        var page = best_len / page_size;
        while (page > 0) {
            page -= 1;
            var header: [32]u8 = undefined;
            _ = try f.readPositionalAll(io, &header, page * page_size);
            if (!std.mem.allEqual(u8, &header, 0)) break;
        } else return error.NothingToDamage;
        if (what == .zeroed) {
            try f.writePositionalAll(io, &@as([page_size]u8, @splat(0)), page * page_size);
            return path;
        }
        at = page * page_size + 64;
    }
    var bytes: [16]u8 = undefined;
    _ = try f.readPositionalAll(io, &bytes, at);
    for (&bytes) |*b| b.* ^= 0xff;
    try f.writePositionalAll(io, &bytes, at);
    return path;
}

fn copyTree(from: []const u8, to: []const u8) !void {
    const r = try std.process.run(gpa, std.testing.io, .{ .argv = &.{ "cp", "-a", from, to } });
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    if (r.term != .exited or r.term.exited != 0) return error.CopyFailed;
}

fn joined(parts: []const []const u8) ![]u8 {
    return std.fs.path.join(gpa, parts);
}

/// The directory of graph `name` in `data`, found by the registry file.
fn graphDir(data: []const u8, name: []const u8) ![]u8 {
    const path = try joined(&.{ data, "graph_registry.dat" });
    defer gpa.free(path);
    const raw = try cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
    defer gpa.free(raw);
    // Each entry holds the name and the 16 bytes of the id: the id is the one
    // that names a directory and is nearest to the name.
    const at = std.mem.indexOf(u8, raw, name) orelse return error.GraphNotRegistered;
    var best: ?[32]u8 = null;
    var best_gap: usize = std.math.maxInt(usize);
    for (0..raw.len -| 15) |i| {
        const hex = std.fmt.bytesToHex(raw[i..][0..16].*, .lower);
        const dir = try joined(&.{ data, &hex });
        defer gpa.free(dir);
        cwd().access(io, dir, .{}) catch continue;
        const gap = if (i >= at + name.len) i - at - name.len else continue;
        if (gap < best_gap) {
            best_gap = gap;
            best = hex;
        }
    }
    return joined(&.{ data, &(best orelse return error.GraphDirNotFound) });
}

/// Every entry below `dir` with its size, mode, times and contents.
fn fingerprint(dir: []const u8) ![]u8 {
    var lines: std.ArrayList([]u8) = .empty;
    defer {
        for (lines.items) |l| gpa.free(l);
        lines.deinit(gpa);
    }
    var d = try cwd().openDir(io, dir, .{ .iterate = true });
    defer d.close(io);
    var walker = try d.walk(gpa);
    defer walker.deinit();
    while (try walker.next(io)) |e| {
        const st = try e.dir.statFile(io, e.basename, .{});
        var hash: [32]u8 = @splat(0);
        if (e.kind == .file) {
            const bytes = try e.dir.readFileAlloc(io, e.basename, gpa, .limited(1 << 30));
            defer gpa.free(bytes);
            std.crypto.hash.Blake3.hash(bytes, &hash, .{});
        }
        const line = try std.fmt.allocPrint(gpa, "{s} {d} {any} {d} {x}", .{ e.path, st.size, st.permissions, st.mtime.nanoseconds, &hash });
        errdefer gpa.free(line);
        try lines.append(gpa, line);
    }
    std.mem.sort([]u8, lines.items, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return std.mem.join(gpa, "\n", lines.items);
}

// --------------------------------------------------------------- 1. verify

const Run = struct {
    code: ?u8,
    out: []u8,

    fn deinit(self: Run) void {
        gpa.free(self.out);
    }
    fn says(self: Run, what: []const u8) bool {
        return std.mem.indexOf(u8, self.out, what) != null;
    }
};

fn geode(args: []const []const u8, sealed: bool) !Run {
    return geodeWith(args, sealed, null);
}

fn geodeWith(args: []const []const u8, sealed: bool, env_data_dir: ?[]const u8) !Run {
    // Nothing is taken from the caller's environment: no command may find a
    // real store through GEODE_DATA_DIR or the home directory.
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HOME", "/nonexistent");
    if (env_data_dir) |dir| try env.put("GEODE_DATA_DIR", dir);
    if (sealed) try env.put("GEODE_TDE_KEY", tde_key);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, geode_test_bin.geode_exe);
    try argv.appendSlice(gpa, args);
    const r = try std.process.run(gpa, std.testing.io, .{ .argv = argv.items, .environ_map = &env, .stdout_limit = .limited(1 << 22), .stderr_limit = .limited(1 << 22) });
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    return .{
        .code = switch (r.term) {
            .exited => |c| c,
            else => null,
        },
        .out = try std.mem.concat(gpa, u8, &.{ r.stdout, "\n", r.stderr }),
    };
}

/// Runs `geode storage verify` in both forms on `data`, named by
/// GEODE_DATA_DIR (text) and by --data-dir (JSON), checks that it changes
/// nothing there and leaves nothing beside it, and that it fails naming every
/// string of `names` (none: that it passes).
fn expectVerify(what: []const u8, parent: []const u8, data: []const u8, names: []const []const u8, sealed: bool) !void {
    const before = try fingerprint(data);
    defer gpa.free(before);
    const beside = try entries(parent);
    for ([_][]const []const u8{
        &.{ "storage", "verify" },
        &.{ "storage", "verify", "--check", "graph_store", "--data-dir", data },
    }, 0..) |args, json| {
        const r = try geodeWith(args, sealed, if (json == 0) data else null);
        defer r.deinit();
        var good = r.code != null and (r.code.? == 0) == (names.len == 0);
        if (names.len > 0 and (r.says("PASS\n") or r.says("\"graph_store_ok\":true"))) good = false;
        if (names.len == 0 and json == 1 and !r.says("\"graph_store_ok\":true")) good = false;
        for (names) |n| if (!r.says(n)) {
            std.debug.print("{s}: '{s}' is not named\n", .{ what, n });
            good = false;
        };
        const after = try fingerprint(data);
        defer gpa.free(after);
        if (!std.mem.eql(u8, before, after)) {
            std.debug.print("{s}: verify changed the store\n", .{what});
            good = false;
        }
        if (try entries(parent) != beside) {
            std.debug.print("{s}: verify left something beside the store\n", .{what});
            good = false;
        }
        if (!good) {
            std.debug.print("{s} (form {d}): exit {?d}\n{s}\n", .{ what, json, r.code, r.out });
            return error.TestUnexpectedResult;
        }
    }
}

fn entries(dir: []const u8) !usize {
    var d = try cwd().openDir(io, dir, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    var n: usize = 0;
    while (try it.next(io)) |_| n += 1;
    return n;
}

test "LIVE-E: storage verify fails on every graph that cannot be read, names it and its file, and writes nothing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var root = try scratch.ScratchDir.create("audit-live-verify");
    defer root.remove();
    const clean = try joined(&.{ root.path(), "clean" });
    defer gpa.free(clean);
    const killed = try joined(&.{ root.path(), "killed" });
    defer gpa.free(killed);
    try makeStore(clean, .cleanly, false);
    try makeStore(killed, .kill, false);
    const work = try joined(&.{ root.path(), "work" });
    defer gpa.free(work);

    var failed = false;
    try copyTree(clean, work);
    expectVerify("a sound store", root.path(), work, &.{}, false) catch {
        failed = true;
    };
    try cwd().deleteTree(io, work);
    try copyTree(killed, work);
    expectVerify("a store whose server was killed", root.path(), work, &.{}, false) catch {
        failed = true;
    };
    try cwd().deleteTree(io, work);

    for (std.enums.values(Damage)) |what| {
        for ([_][]const u8{ "default", "g1", "__geode_security" }) |g| {
            // The security graph has no relationships.
            if (what == .adj_out and std.mem.eql(u8, g, "__geode_security")) continue;
            try copyTree(if (what == .wal) killed else clean, work);
            defer cwd().deleteTree(io, work) catch {};
            const dir = try graphDir(work, g);
            defer gpa.free(dir);
            const file = damage(dir, what) catch |err| switch (err) {
                error.WalTooShort, error.NothingToDamage => {
                    // Only the security graph may be too small for it.
                    try testing.expectEqualStrings("__geode_security", g);
                    continue;
                },
                else => return err,
            };
            defer gpa.free(file);
            const title = try std.fmt.allocPrint(gpa, "{t} of {s}", .{ what, g });
            defer gpa.free(title);
            const rel = try joined(&.{ std.fs.path.basename(dir), file });
            defer gpa.free(rel);
            expectVerify(title, root.path(), work, &.{ g, rel }, false) catch {
                failed = true;
            };
        }
    }

    // A graph no registry entry names: a sound copy passes, a damaged one fails.
    {
        try copyTree(clean, work);
        defer cwd().deleteTree(io, work) catch {};
        const dir = try graphDir(work, "g1");
        defer gpa.free(dir);
        const stray = "0123456789abcdef0123456789abcdef";
        const other = try joined(&.{ work, stray });
        defer gpa.free(other);
        try copyTree(dir, other);
        expectVerify("a sound unregistered graph", root.path(), work, &.{}, false) catch {
            failed = true;
        };
        gpa.free(try damage(other, .nodes));
        expectVerify("a damaged unregistered graph", root.path(), work, &.{ stray, "nodes.store" }, false) catch {
            failed = true;
        };
    }
    // The registry itself.
    {
        try copyTree(clean, work);
        defer cwd().deleteTree(io, work) catch {};
        const reg = try joined(&.{ work, "graph_registry.dat" });
        defer gpa.free(reg);
        try cwd().writeFile(io, .{ .sub_path = reg, .data = "not a registry" });
        expectVerify("a damaged registry", root.path(), work, &.{"graph_registry.dat"}, false) catch {
            failed = true;
        };
    }
    // Nothing there: an error, and nothing is made.
    {
        const none = try joined(&.{ root.path(), "none" });
        defer gpa.free(none);
        const r = try geode(&.{ "storage", "verify", "--data-dir", none }, false);
        defer r.deinit();
        const made = if (cwd().access(io, none, .{})) |_| true else |_| false;
        if (r.code == null or r.code.? == 0 or made) {
            std.debug.print("a missing data directory: exit {?d}, made {}\n{s}\n", .{ r.code, made, r.out });
            failed = true;
        }
    }
    // With page encryption; and repair says nothing better of a damaged store.
    const encrypted = try joined(&.{ root.path(), "encrypted" });
    defer gpa.free(encrypted);
    try makeStore(encrypted, .cleanly, true);
    const repair = [_][]const u8{ "storage", "repair", "--tde-page-tail", "--i-have-a-backup", "--data-dir", work };
    {
        try copyTree(encrypted, work);
        defer cwd().deleteTree(io, work) catch {};
        expectVerify("a sound encrypted store", root.path(), work, &.{}, true) catch {
            failed = true;
        };
        const r = try geode(&repair, true);
        defer r.deinit();
        if (r.code != @as(?u8, 0)) {
            std.debug.print("repair of a sound store: exit {?d}\n{s}\n", .{ r.code, r.out });
            failed = true;
        }
    }
    for ([_]Damage{ .manifest, .nodes }) |what| {
        try copyTree(encrypted, work);
        defer cwd().deleteTree(io, work) catch {};
        // The registry is sealed; verify names the directory.
        const list = try geode(&.{ "storage", "verify", "--data-dir", work }, true);
        defer list.deinit();
        const line = "graph 'g1' (";
        const at = std.mem.indexOf(u8, list.out, line) orelse return error.GraphNotListed;
        const dir = try joined(&.{ work, list.out[at + line.len ..][0..32] });
        defer gpa.free(dir);
        gpa.free(try damage(dir, what));
        expectVerify("an encrypted store with a damaged graph", root.path(), work, &.{ "g1", what.file() }, true) catch {
            failed = true;
        };
        const r = try geode(&repair, true);
        defer r.deinit();
        if (r.code == null or r.code.? == 0) {
            std.debug.print("repair of a store with a damaged graph ({t}): exit {?d}\n{s}\n", .{ what, r.code, r.out });
            failed = true;
        }
    }
    try testing.expect(!failed);
}

// --------------------------------------------------------- 2. the silent zero

const reads = [_][]const u8{
    "MATCH (n) RETURN count(n) AS c",
    "MATCH (n:P) RETURN count(n) AS c",
    "MATCH (n:P) RETURN n.i",
    "MATCH (n:P) RETURN n.name ORDER BY n.i LIMIT 5",
    "MATCH (n:P {i: 7}) RETURN n.name",
    "MATCH (n:P) WHERE n.i < 5 RETURN n",
    "MATCH (n:P) RETURN sum(n.i) AS s",
    "MATCH (n:P) RETURN avg(n.i) AS s",
    "MATCH (n:P) RETURN min(n.i) AS s",
    "MATCH (n:P) RETURN max(n.i) AS s",
    "MATCH (n:P) RETURN count(n.i) AS s",
    "MATCH (n:P) RETURN count(DISTINCT n.i) AS s",
    "MATCH (n:P) WHERE n.i >= 0 RETURN count(n) AS s",
    "MATCH (n:P) WHERE n.i >= 0 RETURN sum(n.i) AS s",
    "MATCH (n:P) RETURN n.i % 3 AS k, count(n) AS s GROUP BY k ORDER BY k",
    "MATCH (n:P) RETURN DISTINCT n.i AS k ORDER BY k",
    "MATCH (n:P) RETURN n.i ORDER BY n.i DESC LIMIT 200",
    "MATCH ()-[r]->() RETURN count(r) AS c",
    "MATCH ()-[r:R]->() RETURN count(r) AS c",
    "MATCH (a:P)-[r:R]->(b:P) RETURN a.i, r.w, b.i",
    "MATCH (a:P {i: 3})-[:R]->(b) RETURN b.name",
    "SHOW TABLES",
    "CALL db.labels()",
    "CALL db.relationshipTypes()",
    "CALL db.propertyKeys()",
};

/// Statements that change nothing on the sound graph's own data twice over:
/// every one is refused when the graph cannot be opened.
const writes = [_][]const u8{
    "CREATE (:P {i: 1000001})",
    "INSERT (:P {i: 1000002})",
    "CREATE (:Fresh {i: 1})",
    "MERGE (n:P {i: 7})",
    "MERGE (n:P {i: 7}) SET n.seen = 1",
    "MERGE (n:P {i: 1000003}) RETURN n.i",
    "FOR x IN [7, 1000004] MERGE (n:P {i: x})",
    "FOR x IN [1000005, 1000006] CREATE (:P {i: x})",
    "MATCH (n:P {i: 7}) SET n.seen = 2",
    "MATCH (n:P {i: 7}) DETACH DELETE n",
    "MATCH (a:P {i: 1}), (b:P {i: 2}) CREATE (a)-[:R {w: 1000}]->(b)",
    "MATCH (a:P {i: 1}), (b:P {i: 2}) MERGE (a)-[:Q]->(b)",
};

/// The graph directories in `data`, sorted.
fn graphDirs(data: []const u8) ![]u8 {
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |n| gpa.free(n);
        names.deinit(gpa);
    }
    var d = try cwd().openDir(io, data, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .directory or e.name.len != 32) continue;
        const copy = try gpa.dupe(u8, e.name);
        errdefer gpa.free(copy);
        try names.append(gpa, copy);
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return std.mem.join(gpa, " ", names.items);
}

test "the silent zero: a graph that cannot be read answers an error or its whole data, on both transports and after a restart" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var root = try scratch.ScratchDir.create("audit-live-zero");
    defer root.remove();
    const clean = try joined(&.{ root.path(), "clean" });
    defer gpa.free(clean);
    const killed = try joined(&.{ root.path(), "killed" });
    defer gpa.free(killed);
    try makeStore(clean, .cleanly, false);
    try makeStore(killed, .kill, false);

    // What the sound store answers.
    var want: [reads.len][]u8 = undefined;
    var have: usize = 0;
    defer for (want[0..have]) |w| gpa.free(w);
    {
        const work = try joined(&.{ root.path(), "sound-run" });
        defer gpa.free(work);
        try copyTree(clean, work);
        defer cwd().deleteTree(io, work) catch {};
        var server = try Server.start(work, false);
        defer server.stop(.kill) catch {};
        var client = try Client.connect(&server, .quic);
        defer client.deinit();
        for (reads) |q| {
            want[have] = try client.ask(q);
            have += 1;
            if (isError(want[have - 1]) or std.mem.startsWith(u8, want[have - 1], "0 rows")) {
                std.debug.print("sound store: '{s}' answered {s}\n", .{ q, want[have - 1] });
                return error.SetupFailed;
            }
        }
        // Asked again, it answers the same, also from an index built since.
        for (0..2) |round| for (reads, want) |q, w| {
            const a = try client.ask(q);
            defer gpa.free(a);
            if (std.mem.eql(u8, a, w)) continue;
            const at = @min(std.mem.indexOfDiff(u8, a, w) orelse 0, @min(a.len, w.len));
            std.debug.print("sound store, round {d}: '{s}' from byte {d}: {s}\nat first: {s}\n", .{ round, q, at, a[at..@min(a.len, at + 60)], w[at..@min(w.len, at + 60)] });
            return error.SoundStoreAnswersDiffer;
        };
    }

    var failures: usize = 0;
    for (std.enums.values(Damage)) |what| {
        const work = try joined(&.{ root.path(), "work" });
        defer gpa.free(work);
        try copyTree(if (what == .wal) killed else clean, work);
        defer cwd().deleteTree(io, work) catch {};
        for ([_][]const u8{ "default", "g1" }) |g| {
            const dir = try graphDir(work, g);
            defer gpa.free(dir);
            gpa.free(try damage(dir, what));
        }
        const dirs = try graphDirs(work);
        defer gpa.free(dirs);

        for (0..2) |boot| {
            var server = try Server.start(work, false);
            var stopped = false;
            defer if (!stopped) server.stop(.kill) catch {};
            // The first statement to touch the graph differs between boots.
            for ([_]bool{ boot == 0, boot != 0 }) |quic| {
                var client = try Client.connect(&server, if (quic) .quic else .grpc);
                defer client.deinit();
                for ([_][]const u8{ "default", "g1" }) |g| {
                    var buf: [64]u8 = undefined;
                    const bound = try client.ask(try std.fmt.bufPrint(&buf, "USE GRAPH {s}", .{g}));
                    defer gpa.free(bound);
                    // A graph that cannot be bound answers nothing.
                    if (isError(bound)) continue;
                    for ([_]bool{ boot != 0, boot == 0 }) |do_reads| {
                        if (do_reads) {
                            for (reads, want) |q, w| {
                                const a = try client.ask(q);
                                defer gpa.free(a);
                                if (isError(a)) continue;
                                if (!what.closes() and std.mem.eql(u8, a, w)) continue;
                                const at = @min(std.mem.indexOfDiff(u8, a, w) orelse 0, @min(a.len, w.len));
                                std.debug.print("{t}, {s}, boot {d}, quic {}: '{s}' answered {s}\nfrom byte {d}: {s}\nthe sound store: {s}\n", .{ what, g, boot, quic, q, a[0..@min(a.len, 160)], at, a[at..@min(a.len, at + 60)], w[at..@min(w.len, at + 60)] });
                                failures += 1;
                            }
                        } else if (what.closes()) {
                            for (writes) |q| {
                                const a = try client.ask(q);
                                defer gpa.free(a);
                                if (isError(a)) continue;
                                std.debug.print("{t}, {s}, boot {d}, quic {}: '{s}' was accepted: {s}\n", .{ what, g, boot, quic, q, a[0..@min(a.len, 160)] });
                                failures += 1;
                            }
                        }
                    }
                }
                // The others are served.
                try client.ok("USE GRAPH sound");
                const a = try client.ask(reads[1]);
                defer gpa.free(a);
                if (!std.mem.eql(u8, a, want[1])) {
                    std.debug.print("{t}, boot {d}, quic {}: the sound graph answered {s}\n", .{ what, boot, quic, a });
                    failures += 1;
                }
            }
            stopped = true;
            try server.stop(.cleanly);
            const now = try graphDirs(work);
            defer gpa.free(now);
            if (!std.mem.eql(u8, dirs, now)) {
                std.debug.print("{t}, boot {d}: the graph directories changed from {s} to {s}\n", .{ what, boot, dirs, now });
                failures += 1;
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), failures);
}
