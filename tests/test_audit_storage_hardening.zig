// CANARY: REQ=REQ-AUDIT-STORAGE-HARDENING; FEATURE="StorageEngine"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_storage_hardening.zig; OWNER=storage; UPDATED=2026-12-22
//
// The storage findings of the 2026-12-22 audit:
//
//   PC-1  a checkpoint covers every graph, not the first 64, and leaves no
//         graph pinned, also when it runs out of memory;
//   ST-2  under GEODE_TDE_KEY a fulltext index is refused unless the operator
//         accepts its plaintext write-ahead log, and its segments are encrypted;
//   ST-3  a CLI command adds to the CLI audit log of the commands before it;
//   ST-6  the data directory is created 0700 and its files 0600; an existing
//         directory keeps its mode and is reported;
//   ST-7  a backup cannot unpack to more than its limit;
//   SR-4  a backup taken while writers and checkpoints run holds a consistent
//         image of each graph, and one asked for over gRPC finishes.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const gs = @import("graph_storage");
const backup = @import("storage/backup");
const schema = @import("schema");
const protobuf = @import("protobuf");
const geode_test_bin = @import("geode_test_bin");
const test_scratch = @import("test_scratch.zig");
const util = @import("proto_test_util.zig");

const StorageAdapter = geode.graph_storage_adapter.StorageAdapter;

fn fsIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

// ---------------------------------------------------------------------------
// PC-1
// ---------------------------------------------------------------------------

/// One more than the 64 graphs a checkpoint used to stop at: an open graph is
/// expensive (about 225 descriptors).
const graph_count = 65;

const ThreadPool = std.meta.Child(std.meta.Child(@FieldType(gs.GraphConfig, "external_thread_pool")));

/// One worker pool for every graph (by default each open graph has its own).
fn smallConfig(pool: *ThreadPool) gs.GraphConfig {
    return .{ .page_size = 4096, .buffer_pool_pages = 64, .external_thread_pool = pool };
}

fn openGraph(adapter: *StorageAdapter, i: usize) !*geode.graph_storage_adapter.ManagedGraph {
    var buf: [32]u8 = undefined;
    return adapter.getOrCreateGraph(try std.fmt.bufPrint(&buf, "pc1_{d}", .{i}));
}

/// The checkpoint LSNs of a graph's shards, summed: grows with a checkpoint
/// that covered new writes.
fn checkpointedLsn(adapter: *StorageAdapter, i: usize) !u64 {
    const mg = try openGraph(adapter, i);
    var sum: u64 = 0;
    for (mg.engine.shards) |shard| sum += shard.manifest.last_checkpoint_lsn;
    return sum;
}

fn expectNoPins(adapter: *StorageAdapter) !void {
    var it = adapter.engines.valueIterator();
    while (it.next()) |mg| try testing.expectEqual(@as(u32, 0), mg.*.pins.load(.acquire));
}

test "PC-1 a checkpoint covers every graph and leaves none pinned" {
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("pc1");
    defer scratch.remove();
    var pool = try ThreadPool.init(a, .{ .max_threads = 2 });
    defer {
        pool.shutdown(.drain, 5 * std.time.ns_per_s) catch {};
        pool.deinit();
    }
    var missed: usize = 0;
    {
        const adapter = try StorageAdapter.init(a, scratch.path(), smallConfig(&pool));
        defer adapter.deinit();
        var before: [graph_count]u64 = undefined;
        for (&before, 0..) |*b, i| {
            _ = try adapter.createNode((try openGraph(adapter, i)).name, &.{"P"});
            b.* = try checkpointedLsn(adapter, i);
        }
        try adapter.checkpointAllLight();
        for (before, 0..) |b, i| {
            if (try checkpointedLsn(adapter, i) <= b) missed += 1;
        }
        try expectNoPins(adapter);
    }
    var opened: usize = 0;
    {
        // None open yet: a full checkpoint opens and covers them all.
        const adapter = try StorageAdapter.init(a, scratch.path(), smallConfig(&pool));
        defer adapter.deinit();
        try adapter.checkpointAll();
        opened = adapter.engines.count();
        try expectNoPins(adapter);
    }
    if (missed != 0 or opened != graph_count) {
        std.debug.print("of {d} graphs, a light checkpoint missed {d} and a full one opened {d}\n", .{ graph_count, missed, opened });
        return error.GraphsNotCheckpointed;
    }
}

test "PC-1 a checkpoint that runs out of memory leaves no graph pinned" {
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("pc1-oom");
    defer scratch.remove();
    var pool = try ThreadPool.init(a, .{ .max_threads = 2 });
    defer {
        pool.shutdown(.drain, 5 * std.time.ns_per_s) catch {};
        pool.deinit();
    }
    const adapter = try StorageAdapter.init(a, scratch.path(), smallConfig(&pool));
    defer adapter.deinit();
    for (0..2) |i| _ = try adapter.createNode((try openGraph(adapter, i)).name, &.{"P"});
    const real = adapter.allocator;
    defer adapter.allocator = real;
    for (0..4) |fail_at| {
        var failing = std.testing.FailingAllocator.init(real, .{ .fail_index = fail_at });
        adapter.allocator = failing.allocator();
        adapter.checkpointAllLight() catch |err| try testing.expectEqual(error.OutOfMemory, err);
        adapter.allocator = real;
        try expectNoPins(adapter);
    }
}

// ---------------------------------------------------------------------------
// Servers and commands
// ---------------------------------------------------------------------------

const Server = struct {
    handle: util.ServerHandle,
    addr: []u8,

    fn start(a: std.mem.Allocator, data_dir: []const u8, env: []const []const u8) !Server {
        const addr = try util.formatAddr(a, try util.getRandomPort());
        errdefer a.free(addr);
        var handle = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir }, env);
        errdefer handle.deinit();
        try util.waitForServerReady(a, addr, 30000);
        return .{ .handle = handle, .addr = addr };
    }

    /// SIGTERM, then wait for the exit (its shutdown checkpoint).
    fn stop(self: *Server, a: std.mem.Allocator) void {
        if (self.handle.child.id) |pid| {
            std.posix.kill(pid, .TERM) catch {};
            var waited: usize = 0;
            while (util.processAlive(pid) and waited < 600) : (waited += 1) {
                fsIo().sleep(.fromNanoseconds(100 * std.time.ns_per_ms), .awake) catch {};
            }
        }
        self.handle.deinit();
        a.free(self.addr);
    }

    fn admin(self: *const Server, a: std.mem.Allocator) !util.QuicProtoClient {
        var c = try util.QuicProtoClient.connect(a, self.addr);
        errdefer c.deinit();
        var hello = try c.helloWith(a, util.defaultUsername(), util.defaultPassword(), null, null);
        defer hello.deinit(a);
        if (!hello.success) return error.HelloRefused;
        return c;
    }
};

/// Runs `query`; its error code, or "none". Prints a code not expected.
fn expectCode(a: std.mem.Allocator, c: *util.QuicProtoClient, query: []const u8, code: []const u8) !void {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 100);
    defer r.deinit(a);
    const got = r.error_code orelse "none";
    if (!std.mem.eql(u8, got, code)) {
        std.debug.print("`{s}`: expected {s}, got {s} {?s}\n", .{ query, code, got, r.error_message });
        return error.UnexpectedAnswer;
    }
}

fn expectRows(a: std.mem.Allocator, c: *util.QuicProtoClient, query: []const u8, want: usize) !void {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 100);
    defer r.deinit(a);
    if (r.error_code) |code| {
        std.debug.print("`{s}`: {s} {?s}\n", .{ query, code, r.error_message });
        return error.QueryFailed;
    }
    try testing.expectEqual(want, r.rows.len);
}

fn dataDir(buf: []u8, scratch: *const test_scratch.ScratchDir) ![]const u8 {
    return std.fmt.bufPrint(buf, "{s}/data", .{scratch.path()});
}

// ---------------------------------------------------------------------------
// ST-2
// ---------------------------------------------------------------------------

const tde_env = "GEODE_TDE_KEY=" ++ "5e" ** 32;
const tde_opt_in_env = "GEODE_TDE_ALLOW_PLAINTEXT_FULLTEXT=1";
const canary_word = "zyzzyvaquokka";
const create_index = "CREATE INDEX docs_ft FOR (n:Doc) ON (n.body) USING fulltext";
const search_word = "CALL geode.fts.search('docs_ft', '" ++ canary_word ++ "') YIELD node RETURN node";

test "ST-2 a fulltext index is refused under TDE without the opt-in" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("st2-refused");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    var srv = try Server.start(a, try dataDir(&buf, &scratch), &.{tde_env});
    defer srv.stop(a);
    var c = try srv.admin(a);
    defer c.deinit();
    try expectCode(a, &c, "CREATE (:Doc {body: '" ++ canary_word ++ " one'})", "none");
    try expectCode(a, &c, create_index, "0A000");
    // Nothing was created: the name is free for another kind of index.
    try expectCode(a, &c, "CREATE INDEX docs_ft FOR (n:Doc) ON (n.body)", "none");
}

const FulltextFiles = struct { wal: usize = 0, segments: usize = 0, plaintext_segments: usize = 0 };

/// The fulltext files under `data_dir`, and those of them (the write-ahead
/// log apart) that hold the canary word.
fn scanFulltextFiles(a: std.mem.Allocator, data_dir: []const u8) !FulltextFiles {
    var out: FulltextFiles = .{};
    var dir = try std.Io.Dir.cwd().openDir(fsIo(), data_dir, .{ .iterate = true });
    defer dir.close(fsIo());
    var walker = try dir.walk(a);
    defer walker.deinit();
    while (try walker.next(fsIo())) |entry| {
        if (entry.kind != .file or std.mem.indexOf(u8, entry.path, "fts/docs_ft/") == null) continue;
        if (std.mem.endsWith(u8, entry.path, ".wal")) {
            out.wal += 1;
            continue;
        }
        const bytes = try dir.readFileAlloc(fsIo(), entry.path, a, .limited(64 << 20));
        defer a.free(bytes);
        if (std.mem.indexOf(u8, entry.path, "seg_") != null) out.segments += 1;
        if (std.mem.indexOf(u8, bytes, canary_word) != null) {
            std.debug.print("{s} holds the indexed word in plaintext\n", .{entry.path});
            out.plaintext_segments += 1;
        }
    }
    return out;
}

test "ST-2 with the opt-in the segments are encrypted, and the index survives a restart" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("st2-opt-in");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    const data_dir = try dataDir(&buf, &scratch);
    var warned = false;
    {
        var srv = try Server.start(a, data_dir, &.{ tde_env, tde_opt_in_env });
        defer srv.stop(a);
        var c = try srv.admin(a);
        defer c.deinit();
        try expectCode(a, &c, "CREATE (:Doc {body: '" ++ canary_word ++ " one'})", "none");
        try expectCode(a, &c, create_index, "none");
        try expectRows(a, &c, search_word, 1);
        const log = try srv.handle.readLogTail(a, 4 << 20);
        defer a.free(log);
        warned = std.mem.indexOf(u8, log, "fts.wal") != null;
    }
    const files = try scanFulltextFiles(a, data_dir);
    try testing.expect(files.segments > 0);
    try testing.expectEqual(@as(usize, 0), files.plaintext_segments);
    try testing.expect(warned);
    {
        // An existing index opens without the opt-in.
        var srv = try Server.start(a, data_dir, &.{tde_env});
        defer srv.stop(a);
        var c = try srv.admin(a);
        defer c.deinit();
        try expectRows(a, &c, search_word, 1);
        try expectCode(a, &c, "CREATE (:Doc {body: '" ++ canary_word ++ " two'})", "none");
        try expectRows(a, &c, search_word, 2);
    }
}

fn indexDir(a: std.mem.Allocator, data_dir: []const u8, index: []const u8) ![]u8 {
    var dir = try std.Io.Dir.cwd().openDir(fsIo(), data_dir, .{ .iterate = true });
    defer dir.close(fsIo());
    var walker = try dir.walk(a);
    defer walker.deinit();
    while (try walker.next(fsIo())) |entry| {
        if (entry.kind == .directory and std.mem.endsWith(u8, std.fs.path.dirname(entry.path) orelse "", "fts") and std.mem.eql(u8, std.fs.path.basename(entry.path), index)) {
            return std.fmt.allocPrint(a, "{s}/{s}", .{ data_dir, entry.path });
        }
    }
    return error.NoIndexDirectory;
}

fn expectDamaged(a: std.mem.Allocator, c: *util.QuicProtoClient, query: []const u8) !void {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 100);
    defer r.deinit(a);
    if (!std.mem.eql(u8, r.error_code orelse "none", "58000") or std.mem.indexOf(u8, r.error_message orelse "", "geode.fts.rebuild") == null) {
        std.debug.print("`{s}`: expected 58000 naming geode.fts.rebuild, got {?s} {?s} and {d} rows\n", .{ query, r.error_code, r.error_message, r.rows.len });
        return error.DamagedIndexServed;
    }
}

test "I-3 a search of an index with a damaged segment names the rebuild, which repairs it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("i3");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    const data_dir = try dataDir(&buf, &scratch);
    {
        var srv = try Server.start(a, data_dir, &.{ tde_env, tde_opt_in_env });
        defer srv.stop(a);
        var c = try srv.admin(a);
        defer c.deinit();
        try expectCode(a, &c, "CREATE (:Doc {body: '" ++ canary_word ++ " one'})", "none");
        try expectCode(a, &c, create_index, "none");
        try expectRows(a, &c, search_word, 1);
    }
    {
        const path = try indexDir(a, data_dir, "docs_ft");
        defer a.free(path);
        var dir = try std.Io.Dir.cwd().openDir(fsIo(), path, .{ .iterate = true });
        defer dir.close(fsIo());
        var walker = try dir.walk(a);
        defer walker.deinit();
        var flipped: usize = 0;
        while (try walker.next(fsIo())) |entry| {
            if (!std.mem.eql(u8, std.fs.path.basename(entry.path), "postings.bin")) continue;
            const bytes = try dir.readFileAlloc(fsIo(), entry.path, a, .limited(64 << 20));
            defer a.free(bytes);
            bytes[bytes.len / 2] ^= 1;
            try dir.writeFile(fsIo(), .{ .sub_path = entry.path, .data = bytes });
            flipped += 1;
        }
        try testing.expect(flipped > 0);
    }
    for (0..2) |_| {
        var srv = try Server.start(a, data_dir, &.{ tde_env, tde_opt_in_env });
        defer srv.stop(a);
        var c = try srv.admin(a);
        defer c.deinit();
        for (0..2) |_| try expectDamaged(a, &c, search_word);
        // The graph works, and a write does not bring the index back.
        try expectCode(a, &c, "CREATE (:Doc {body: '" ++ canary_word ++ " more'})", "none");
        try expectDamaged(a, &c, search_word);
    }
    var srv = try Server.start(a, data_dir, &.{ tde_env, tde_opt_in_env });
    defer srv.stop(a);
    var c = try srv.admin(a);
    defer c.deinit();
    try expectCode(a, &c, "CALL geode.fts.rebuild('docs_ft') YIELD nodes_indexed RETURN nodes_indexed", "none");
    try expectRows(a, &c, search_word, 3);
    try expectCode(a, &c, "CREATE (:Doc {body: '" ++ canary_word ++ " last'})", "none");
    try expectRows(a, &c, search_word, 4);
}

test "I-4 an index does not answer from another index's segments" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("i4");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    const data_dir = try dataDir(&buf, &scratch);
    const search_note = "CALL geode.fts.search('notes_ft', '" ++ canary_word ++ "') YIELD node RETURN node";
    {
        var srv = try Server.start(a, data_dir, &.{ tde_env, tde_opt_in_env });
        defer srv.stop(a);
        var c = try srv.admin(a);
        defer c.deinit();
        try expectCode(a, &c, "CREATE (:Doc {body: '" ++ canary_word ++ " one'})", "none");
        try expectCode(a, &c, "CREATE (:Note {body: 'nothing to see'})", "none");
        try expectCode(a, &c, create_index, "none");
        try expectCode(a, &c, "CREATE INDEX notes_ft FOR (n:Note) ON (n.body) USING fulltext", "none");
        try expectRows(a, &c, search_word, 1);
        try expectRows(a, &c, search_note, 0);
    }
    {
        const docs = try indexDir(a, data_dir, "docs_ft");
        defer a.free(docs);
        const notes = try indexDir(a, data_dir, "notes_ft");
        defer a.free(notes);
        var d = try std.Io.Dir.cwd().openDir(fsIo(), docs, .{});
        defer d.close(fsIo());
        var n = try std.Io.Dir.cwd().openDir(fsIo(), notes, .{});
        defer n.close(fsIo());
        try d.rename("segments", d, "aside", fsIo());
        try n.rename("segments", d, "segments", fsIo());
        try d.rename("aside", n, "segments", fsIo());
    }
    var srv = try Server.start(a, data_dir, &.{ tde_env, tde_opt_in_env });
    defer srv.stop(a);
    var c = try srv.admin(a);
    defer c.deinit();
    try expectDamaged(a, &c, search_note);
    try expectDamaged(a, &c, search_word);
}

// ---------------------------------------------------------------------------
// ST-3
// ---------------------------------------------------------------------------

fn runCompletion(a: std.mem.Allocator, root: []const u8, audit_file: []const u8) !void {
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    inline for (.{ "PATH", "LD_LIBRARY_PATH" }) |name| {
        if (std.c.getenv(name)) |v| try env.put(name, std.mem.span(v));
    }
    try env.put("HOME", root);
    const res = try std.process.run(a, threaded.io(), .{
        .argv = &.{ geode_test_bin.geode_exe, "--audit-file", audit_file, "completion", "--shell", "bash" },
        .environ_map = &env,
        .stdout_limit = .limited(4 << 20),
        .stderr_limit = .limited(4 << 20),
    });
    defer a.free(res.stdout);
    defer a.free(res.stderr);
    if (res.term != .exited or res.term.exited != 0) {
        std.debug.print("completion: {any}\n{s}\n", .{ res.term, res.stderr });
        return error.CommandFailed;
    }
}

test "ST-3 a CLI command adds to the audit log of the commands before it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("st3");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}/cli-audit.log", .{scratch.path()});
    const old = std.c.umask(0o022);
    defer _ = std.c.umask(old);

    try runCompletion(a, scratch.path(), path);
    const first = try std.Io.Dir.cwd().readFileAlloc(fsIo(), path, a, .limited(1 << 20));
    defer a.free(first);
    try testing.expect(first.len > 0);

    try runCompletion(a, scratch.path(), path);
    const both = try std.Io.Dir.cwd().readFileAlloc(fsIo(), path, a, .limited(1 << 20));
    defer a.free(both);
    const n = std.mem.count(u8, first, "\n");
    try testing.expect(n > 0);
    try testing.expectEqual(2 * n, std.mem.count(u8, both, "\n"));
    try testing.expect(std.mem.startsWith(u8, both, first));

    try testing.expectEqual(@as(u32, 0o600), try modeOf(std.Io.Dir.cwd(), path));
}

test "M-2 the CLI audit log is not written through a symbolic link" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("m2");
    defer scratch.remove();
    var bufs: [2][256]u8 = undefined;
    const target = try std.fmt.bufPrint(&bufs[0], "{s}/victim", .{scratch.path()});
    const link = try std.fmt.bufPrint(&bufs[1], "{s}/cli-audit.log", .{scratch.path()});
    try std.Io.Dir.cwd().writeFile(fsIo(), .{ .sub_path = target, .data = "as it was" });
    try std.Io.Dir.cwd().symLink(fsIo(), target, link, .{});
    try testing.expectError(error.CommandFailed, runCompletion(a, scratch.path(), link));
    const after = try std.Io.Dir.cwd().readFileAlloc(fsIo(), target, a, .limited(1 << 20));
    defer a.free(after);
    try testing.expectEqualStrings("as it was", after);
}

test "M-2 a CLI audit line is escaped and whole" {
    const a = testing.allocator;
    const action = "a\"b\\c\n{\"x\":1}" ++ "z" ** 5000;
    const text = try geode.cli_audit_record.line(a, 5, "command", action, "started");
    defer a.free(text);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\n"));
    const parsed = try std.json.parseFromSlice(struct { timestamp: i64, category: []const u8, action: []const u8, outcome: []const u8, actor: []const u8 }, a, text, .{});
    defer parsed.deinit();
    try testing.expectEqualStrings(action, parsed.value.action);
}

// ---------------------------------------------------------------------------
// ST-6
// ---------------------------------------------------------------------------

fn modeOf(dir: std.Io.Dir, path: []const u8) !u32 {
    const st = try dir.statFile(fsIo(), path, .{});
    return @intCast(st.permissions.toMode() & 0o777);
}

test "ST-6 a new data directory is 0700 and its files 0600; an existing one keeps its mode" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("st6");
    defer scratch.remove();
    const old = std.c.umask(0o022);
    defer _ = std.c.umask(old);

    var buf: [256]u8 = undefined;
    const fresh = try std.fmt.bufPrint(&buf, "{s}/new/data", .{scratch.path()});
    {
        var srv = try Server.start(a, fresh, &.{});
        defer srv.stop(a);
        var c = try srv.admin(a);
        defer c.deinit();
        try expectCode(a, &c, "CREATE (:P {k: 'v'})", "none");
        try expectCode(a, &c, "CREATE INDEX p_k FOR (n:P) ON (n.k)", "none");
    }
    try testing.expectEqual(@as(u32, 0o700), try modeOf(std.Io.Dir.cwd(), fresh));
    var open_to_others: usize = 0;
    {
        var dir = try std.Io.Dir.cwd().openDir(fsIo(), fresh, .{ .iterate = true });
        defer dir.close(fsIo());
        var walker = try dir.walk(a);
        defer walker.deinit();
        while (try walker.next(fsIo())) |entry| {
            if (entry.kind != .file and entry.kind != .directory) continue;
            // The certificate is public.
            if (std.mem.eql(u8, entry.path, "server.crt")) continue;
            const mode = try modeOf(dir, entry.path);
            if (mode & 0o077 == 0) continue;
            open_to_others += 1;
            if (open_to_others <= 5) std.debug.print("{s} is 0{o}\n", .{ entry.path, mode });
        }
    }
    try testing.expectEqual(@as(usize, 0), open_to_others);

    var buf2: [256]u8 = undefined;
    const existing = try std.fmt.bufPrint(&buf2, "{s}/existing", .{scratch.path()});
    try std.Io.Dir.cwd().createDir(fsIo(), existing, .fromMode(0o755));
    {
        var srv = try Server.start(a, existing, &.{});
        defer srv.stop(a);
        const log = try srv.handle.readLogTail(a, 4 << 20);
        defer a.free(log);
        try testing.expect(std.mem.indexOf(u8, log, "accessible to other users") != null);
    }
    try testing.expectEqual(@as(u32, 0o755), try modeOf(std.Io.Dir.cwd(), existing));
}

// ---------------------------------------------------------------------------
// ST-7
// ---------------------------------------------------------------------------

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const unpacked_len = 48 * 1024;

/// A gzip stream of `unpacked_len` zeros (one stored block) that records
/// `isize_field` as its size.
fn gzipOfZeros(a: std.mem.Allocator, isize_field: u32) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const zeros = [_]u8{0} ** unpacked_len;
    try out.appendSlice(a, &.{ 0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff });
    try out.append(a, 1);
    var u2b: [2]u8 = undefined;
    std.mem.writeInt(u16, &u2b, unpacked_len, .little);
    try out.appendSlice(a, &u2b);
    std.mem.writeInt(u16, &u2b, ~@as(u16, unpacked_len), .little);
    try out.appendSlice(a, &u2b);
    try out.appendSlice(a, &zeros);
    var u4b: [4]u8 = undefined;
    std.mem.writeInt(u32, &u4b, std.hash.crc.Crc32.hash(&zeros), .little);
    try out.appendSlice(a, &u4b);
    std.mem.writeInt(u32, &u4b, isize_field, .little);
    try out.appendSlice(a, &u4b);
    return out.toOwnedSlice(a);
}

fn readGzipBackup(a: std.mem.Allocator, path: []const u8, isize_field: u32) anyerror!void {
    const payload = try gzipOfZeros(a, isize_field);
    defer a.free(payload);
    var header = std.mem.zeroes(backup.BackupHeader);
    header.magic = 0x47454F42;
    header.version = 4;
    header.compression = .gzip;
    header.payload_len = payload.len;
    header.checksum = std.hash.crc.Crc32.hash(payload);
    const bytes = try std.mem.concat(a, u8, &.{ std.mem.asBytes(&header), payload });
    defer a.free(bytes);
    try std.Io.Dir.cwd().writeFile(fsIo(), .{ .sub_path = path, .data = bytes });
    var decoded = try backup.readBackupFile(a, path, null);
    decoded.deinit(a);
}

test "ST-7 a backup cannot unpack to more than its limit" {
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("st7");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}/bomb.backup", .{scratch.path()});
    defer _ = unsetenv("GEODE_BACKUP_MAX_UNPACKED_BYTES");

    _ = setenv("GEODE_BACKUP_MAX_UNPACKED_BYTES", "1024", 1);
    try testing.expectError(error.BackupUnpackedTooLarge, readGzipBackup(a, path, unpacked_len));
    // The recorded size does not get a larger stream through.
    try testing.expectError(error.BackupUnpackedTooLarge, readGzipBackup(a, path, 10));
    _ = unsetenv("GEODE_BACKUP_MAX_UNPACKED_BYTES");
    try testing.expectError(error.BackupUnpackedTooLarge, readGzipBackup(a, path, 10));

    // Exactly the limit is unpacked: whatever is said about the content, it
    // is not its size.
    _ = setenv("GEODE_BACKUP_MAX_UNPACKED_BYTES", std.fmt.comptimePrint("{d}", .{unpacked_len}), 1);
    readGzipBackup(a, path, unpacked_len) catch |err| try testing.expect(err != error.BackupUnpackedTooLarge);
}

// ---------------------------------------------------------------------------
// SR-4
// ---------------------------------------------------------------------------

const graph_store = geode.graph_store;
const execution = geode.execution;
const gq = geode.grpc_query_transport;

fn openStore(a: std.mem.Allocator, data_dir: []const u8) !void {
    execution.cleanupCatalogInstance();
    graph_store.deinitGlobalStore();
    _ = try graph_store.initGlobalStore(a, data_dir);
    _ = try execution.ensureCatalogInstance(a);
}

fn closeStore(a: std.mem.Allocator) void {
    execution.cleanupCatalogInstance();
    graph_store.deinitGlobalStore();
    graph_store.setDataDirOverride(a, null);
}

/// Runs `query` on the default graph under its write lock, as a transport
/// does; the integer in the first column of the first row, or 0.
fn execLocked(a: std.mem.Allocator, query: []const u8) !i64 {
    const lock = graph_store.acquireGraphWriteLock(graph_store.DEFAULT_GRAPH_NAME);
    defer graph_store.releaseGraphLock(lock);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();
    var session = execution.SessionState.init(a);
    defer session.deinit();
    var parsed = try geode.parseGqlOptions(query, aa, .{});
    defer parsed.deinit();
    const ctx: execution.ExecutionContext = .{ .catalog = try execution.ensureCatalogInstance(a), .session_state = &session };
    var r = try execution.executeStatementWithContext(aa, parsed.program.statements[0], ctx);
    defer r.deinit(aa);
    if (r.rows.len == 0) return 0;
    return switch (r.rows[0][0]) {
        .Int => |v| v,
        else => 0,
    };
}

fn writePairs(a: std.mem.Allocator, from: usize, n: usize) !void {
    var buf: [96]u8 = undefined;
    for (from..from + n) |k| {
        _ = try execLocked(a, try std.fmt.bufPrint(&buf, "CREATE (:A {{k: {d}}})-[:E]->(:B {{k: {d}}})", .{ k, k }));
    }
}

/// Lands writes and a full checkpoint between two files of the graph being
/// copied, or finds it cannot until the copy is over.
const MidCopy = struct {
    var thread: ?std.Thread = null;
    var finished: std.atomic.Value(bool) = .init(false);
    var failed: std.atomic.Value(bool) = .init(false);

    fn onFile(name: []const u8) void {
        if (thread != null or !std.mem.endsWith(u8, name, "/nodes.store")) return;
        thread = std.Thread.spawn(.{}, write, .{}) catch return;
        var waited: usize = 0;
        while (!finished.load(.acquire) and waited < 80) : (waited += 1) {
            fsIo().sleep(.fromNanoseconds(100 * std.time.ns_per_ms), .awake) catch {};
        }
    }

    fn write() void {
        defer finished.store(true, .release);
        writePairs(testing.allocator, 100, 24) catch return failed.store(true, .release);
        graph_store.getGlobalAdapter().?.checkpointAll() catch failed.store(true, .release);
    }
};

test "SR-4 writes and a checkpoint during a backup do not tear it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("sr4");
    defer scratch.remove();
    var bufs: [3][256]u8 = undefined;
    const data_dir = try dataDir(&bufs[0], &scratch);
    const restored_dir = try std.fmt.bufPrint(&bufs[1], "{s}/restored", .{scratch.path()});
    const backup_dir = try std.fmt.bufPrint(&bufs[2], "{s}/backups", .{scratch.path()});
    {
        try openStore(a, data_dir);
        defer closeStore(a);
        try writePairs(a, 0, 24);
        var mgr = try backup.BackupManager.init(a, backup_dir, .{ .compression = .none }, graph_store.getGlobalStore(a));
        defer mgr.deinit();
        backup.graph_archive.file_copied_hook = MidCopy.onFile;
        const meta = blk: {
            defer {
                backup.graph_archive.file_copied_hook = null;
                if (MidCopy.thread) |t| t.join();
            }
            // The lock a transport takes around a backup.
            graph_store.acquireStoreLock();
            defer graph_store.releaseStoreLock();
            break :blk try mgr.createFullBackup();
        };
        try testing.expect(MidCopy.thread != null);
        try testing.expect(!MidCopy.failed.load(.acquire));
        try testing.expectEqual(@as(i64, 48), try execLocked(a, "MATCH (n:A) RETURN count(n) AS c"));
        var side = try mgr.restoreInto(restored_dir, meta.timestamp + 60_000, .{});
        side.deinit();
    }
    try openStore(a, restored_dir);
    defer closeStore(a);
    const nodes_a = try execLocked(a, "MATCH (n:A) RETURN count(n) AS c");
    const nodes_b = try execLocked(a, "MATCH (n:B) RETURN count(n) AS c");
    const pairs = try execLocked(a, "MATCH (x:A)-[:E]->(y:B) WHERE x.k = y.k RETURN count(x) AS c");
    // The pairs were committed in the order of `k`: a backup may end at any of
    // them, and holds every one before the last it holds.
    const last = try execLocked(a, "MATCH (n:A) RETURN max(n.k) AS k");
    const want = if (last < 100) 24 else 24 + last - 99;
    if (nodes_a != want or nodes_a != nodes_b or nodes_a != pairs) {
        std.debug.print("restored {d} A, {d} B and {d} whole pairs up to k = {d}: {d} were committed by then\n", .{ nodes_a, nodes_b, pairs, last, want });
        return error.TornBackup;
    }
}

test "SR-4 a backup over gRPC finishes with the default graph open" {
    if (builtin.os.tag != .linux or !util.grpc_plaintext_served) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("sr4-grpc");
    defer scratch.remove();
    var buf: [256]u8 = undefined;
    const data_dir = try dataDir(&buf, &scratch);
    const addr = try util.formatAddr(a, try util.getRandomPort());
    defer a.free(addr);
    const grpc_addr = try util.formatAddr(a, try util.getRandomTcpPort());
    defer a.free(grpc_addr);
    var handle = try util.spawnServer(a, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--listen-grpc", grpc_addr, "--data-dir", data_dir }, util.TestEnv.grpcPlaintext());
    defer handle.deinit();
    try util.waitForServerReady(a, addr, 30000);
    try util.waitForGrpcServerReady(a, grpc_addr, 30000);
    {
        var c = try util.QuicProtoClient.connect(a, addr);
        defer c.deinit();
        var hello = try c.helloWith(a, util.defaultUsername(), util.defaultPassword(), null, null);
        defer hello.deinit(a);
        try expectCode(a, &c, "CREATE (:Doc {k: 1})", "none");
    }
    var g = try util.GrpcProtoClient.connect(a, grpc_addr);
    defer g.deinit();
    var hello = try g.hello(a, util.defaultUsername(), util.defaultPassword());
    defer hello.deinit(a);
    try testing.expect(hello.success);

    // The answer, or a minute without one.
    const Call = struct {
        var done: std.atomic.Value(bool) = .init(false);
        fn run(client: *util.GrpcProtoClient, ok: *bool) void {
            defer done.store(true, .release);
            ok.* = request(client) catch |err| blk: {
                std.debug.print("gRPC Backup: {t}\n", .{err});
                break :blk false;
            };
        }
        fn request(client: *util.GrpcProtoClient) !bool {
            const al = testing.allocator;
            var out: std.Io.Writer.Allocating = .init(al);
            defer out.deinit();
            try protobuf.encode(&out.writer, al, schema.BackupRequest{ .backup_type = "full", .session_id = client.session_id });
            const sid = try client.stream_ids.take();
            try gq.sendRequest(al, client.stream, "/geode.GeodeService/Backup", out.written(), sid);
            const bytes = try gq.readResponseOn(al, client.stream, sid, .{}) orelse return error.EmptyResponse;
            defer al.free(bytes);
            var reader: std.Io.Reader = .fixed(bytes);
            var resp = try protobuf.decode(schema.BackupResponse, &reader, al);
            defer resp.deinit(al);
            if (!resp.success) std.debug.print("gRPC Backup refused: {s}\n", .{resp.message});
            return resp.success;
        }
    };
    var ok = false;
    const t = try std.Thread.spawn(.{}, Call.run, .{ &g, &ok });
    var waited: usize = 0;
    while (!Call.done.load(.acquire) and waited < 600) : (waited += 1) {
        fsIo().sleep(.fromNanoseconds(100 * std.time.ns_per_ms), .awake) catch {};
    }
    const answered = Call.done.load(.acquire);
    // Unanswered: the server never will; its end closes the connection.
    if (!answered) if (handle.child.id) |pid| std.posix.kill(pid, .KILL) catch {};
    t.join();
    if (!answered) std.debug.print("no answer to a gRPC Backup in 60 s\n", .{});
    try testing.expect(answered);
    try testing.expect(ok);
}
