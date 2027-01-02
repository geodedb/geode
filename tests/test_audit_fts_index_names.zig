// A full-text procedure opens an index the catalog names, never a path.
//
// CALL geode.fts.search / phrase / proximity took the index name from the
// query and opened the directory of that name under the graph's fts/. '..'
// opened an engine in the graph's own directory, an absolute path one in any
// directory the server can write to, and a path to another graph's index
// opened that index a second time beside its owner.
//
// Pinned over QUIC and gRPC, as an administrator, a read-only user and a user
// with READ on one graph only:
//   1. every name that is no full-text index of the session's graph gets the
//      answer of a name that exists nowhere, code and text, whether or not
//      there are files of that name;
//   2. no call makes or changes a file, in the data directory or outside;
//   3. the graph's own index, and the other graph's, answer as before, also
//      after a restart;
//   4. CREATE INDEX with a name that cannot be a directory's is refused
//      (22023) and leaves nothing; the row an older version left goes with
//      DROP INDEX and does not hold up geode.fle.migrateEncrypt.
//
// CANARY: REQ=REQ-AUDIT-FTS-INDEX-NAME-IS-NO-PATH; FEATURE="FullText"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_fts_index_names.zig; OWNER=fts; UPDATED=2026-12-24

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const util = @import("proto_test_util.zig");
const fixture = @import("audit_fle_server_fixture.zig");
const geode_test_bin = @import("geode_test_bin");
const geode = @import("geode");
const fx = @import("sonny738_r12_grpc_fixture.zig");
const execution = geode.execution;
const fle_integration = geode.fle_integration;
const fle_catalog = fle_integration.catalog_mod;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const password = "Meadow Copper 82 Sunset Violin!";

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const Transport = enum { quic, grpc };

const Server = struct {
    handle: util.ServerHandle,
    quic_addr: []u8,
    grpc_addr: []u8,

    fn start(data_dir: []const u8) !Server {
        const a = testing.allocator;
        const quic_addr = try util.formatAddr(a, try util.getRandomPort());
        errdefer a.free(quic_addr);
        const grpc_addr = try util.formatAddr(a, try util.getRandomTcpPort());
        errdefer a.free(grpc_addr);
        const args: []const []const u8 = &.{ geode_test_bin.geode_exe, "serve", "--listen", quic_addr, "--data-dir", data_dir, "--persist-interval", "300", "--listen-grpc", grpc_addr };
        var handle = try fixture.spawnBound(if (util.grpc_plaintext_served) args else args[0 .. args.len - 2], util.TestEnv.grpcPlaintext());
        errdefer handle.deinit();
        try util.waitForServerReady(a, quic_addr, 60000);
        return .{ .handle = handle, .quic_addr = quic_addr, .grpc_addr = grpc_addr };
    }

    fn stop(self: *Server) !void {
        const outcome = self.handle.stopGracefully(60_000);
        testing.allocator.free(self.quic_addr);
        testing.allocator.free(self.grpc_addr);
        if (outcome != .exited) return error.ServerDidNotStopCleanly;
    }
};

const Client = union(Transport) {
    quic: util.QuicProtoClient,
    grpc: util.GrpcProtoClient,

    /// Bound to `graph`, or free to USE any.
    fn connect(server: *Server, t: Transport, user: []const u8, pw: []const u8, graph: ?[]const u8) !Client {
        const a = testing.allocator;
        switch (t) {
            .quic => {
                var c = try util.QuicProtoClient.connect(a, server.quic_addr);
                errdefer c.deinit();
                c.watchServerLiveness(server.handle.child.id orelse return error.NoServerPid);
                var h = if (graph) |g| try c.helloWithGraph(a, user, pw, g) else try c.hello(a, user, pw);
                defer h.deinit(a);
                if (!h.success) return error.HelloRefused;
                return .{ .quic = c };
            },
            .grpc => {
                var c = try util.GrpcProtoClient.connect(a, server.grpc_addr);
                errdefer c.deinit();
                var h = if (graph) |g| try c.helloWithGraph(a, user, pw, g) else try c.hello(a, user, pw);
                defer h.deinit(a);
                if (!h.success) return error.HelloRefused;
                return .{ .grpc = c };
            },
        }
    }

    fn deinit(self: *Client) void {
        switch (self.*) {
            inline else => |*c| c.deinit(),
        }
    }

    /// The answer as one line: the rows' count, or the code and the text.
    fn answer(self: *Client, a: std.mem.Allocator, q: []const u8) ![]const u8 {
        var r = switch (self.*) {
            inline else => |*c| try c.executeAndCollect(testing.allocator, q, util.emptyParams(), 1000),
        };
        defer r.deinit(testing.allocator);
        if (r.error_code) |code| return std.fmt.allocPrint(a, "{s} {s}", .{ code, r.error_message orelse "" });
        return std.fmt.allocPrint(a, "{d} rows", .{r.rows.len});
    }
};

/// Every path under `root`, those below a full-text directory with their
/// size, sorted, one a line.
fn listing(a: std.mem.Allocator, root: []const u8) ![]const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io(), root, .{ .iterate = true });
    defer dir.close(io());
    var walker = try dir.walk(a);
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    while (try walker.next(io())) |e| {
        // The server's own rewrite of the registry, there for a moment.
        if (std.mem.eql(u8, e.basename, "graph_registry.dat.tmp")) continue;
        // The other files' sizes change with a login and its audit record.
        const in_fts = std.mem.indexOf(u8, e.path, "/fts/") != null;
        const size: u64 = if (e.kind == .file and in_fts) (try dir.statFile(io(), e.path, .{})).size else 0;
        try lines.append(a, try std.fmt.allocPrint(a, "{s} {d}", .{ e.path, size }));
    }
    std.mem.sort([]const u8, lines.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return std.mem.join(a, "\n", lines.items);
}

fn printChanges(before: []const u8, after: []const u8) void {
    inline for (.{ .{ "new or changed", after, before }, .{ "gone or changed", before, after } }) |x| {
        var it = std.mem.splitScalar(u8, x[1], '\n');
        while (it.next()) |l| if (std.mem.indexOf(u8, x[2], l) == null) std.debug.print("  {s}: {s}\n", .{ x[0], l });
    }
}

/// The directory of the full-text index `name`, below `data`.
fn indexDir(a: std.mem.Allocator, data: []const u8, name: []const u8) ![]const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io(), data, .{ .iterate = true });
    defer dir.close(io());
    var walker = try dir.walk(a);
    const suffix = try std.fmt.allocPrint(a, "fts/{s}", .{name});
    while (try walker.next(io())) |e| {
        if (e.kind == .directory and std.mem.endsWith(u8, e.path, suffix)) return a.dupe(u8, e.path);
    }
    return error.IndexDirectoryNotFound;
}

const calls = [_][]const u8{
    "CALL geode.fts.search('{s}', 'zebraone')",
    "CALL geode.fts.phrase('{s}', 'zebraone secretalpha')",
    "CALL geode.fts.proximity('{s}', 'zebraone secretalpha', 3)",
    "CALL geode.fts.rebuild('{s}')",
};

fn callWith(a: std.mem.Allocator, template: []const u8, name: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, a, template, "{s}", name);
}

fn expectAnswer(a: std.mem.Allocator, c: *Client, q: []const u8, want: []const u8) !void {
    try testing.expectEqualStrings(want, try c.answer(a, q));
}

fn seed(a: std.mem.Allocator, server: *Server) !void {
    var c = try Client.connect(server, .quic, util.defaultUsername(), util.defaultPassword(), null);
    defer c.deinit();
    for ([_][]const u8{
        "CREATE INDEX dflt_ix FOR (n:Doc) ON (n.body) USING fulltext",
        "CREATE (:Doc {body: 'zebraone secretalpha'})",
        "CREATE GRAPH g1",
        "CREATE GRAPH g2",
        "USE GRAPH g1",
        "CREATE INDEX g1_ix FOR (n:Doc) ON (n.body) USING fulltext",
        "CREATE (:Doc {body: 'zebraone secretalpha'})",
        "CREATE (:Doc {num: 1})",
        "CREATE INDEX plain_ix FOR (n:Doc) ON (n.num)",
        "USE GRAPH g2",
        "CREATE INDEX g2_ix FOR (n:Doc) ON (n.body) USING fulltext",
        "CREATE (:Doc {body: 'zebraone secretalpha'})",
        "CREATE (:Doc {body: 'zebraone secretalpha'})",
        "CREATE USER names_ro SET PASSWORD '" ++ password ++ "' ROLE readonly",
        "CREATE USER names_one SET PASSWORD '" ++ password ++ "'",
        "GRANT READ ON GRAPH g1 TO names_one",
        "GRANT READ ON GRAPH g1 TO names_ro",
    }) |q| {
        const got = try c.answer(a, q);
        if (!std.mem.endsWith(u8, got, "rows")) {
            std.debug.print("{s}: {s}\n", .{ q, got });
            return error.UnexpectedStatus;
        }
    }
}

const users = [_]struct { name: []const u8, pw: []const u8 }{
    .{ .name = "", .pw = "" }, // the administrator
    .{ .name = "names_ro", .pw = password },
    .{ .name = "names_one", .pw = password },
};

/// Run every name through every procedure. The number of answers that differ
/// from the one for a name that exists nowhere, and of changes on disk.
fn tryNames(a: std.mem.Allocator, server: *Server, t: Transport, root: []const u8, data: []const u8, outside: []const u8) !usize {
    const g2_dir = try indexDir(a, data, "g2_ix");
    const names = [_][]const u8{
        // Paths.
        "",
        ".",
        "..",
        "/",
        "../..",
        "../../..",
        "../fts",
        "./g1_ix",
        "g1_ix/",
        "g1_ix/../g1_ix",
        "g1_ix\\\\..\\\\g1_ix",
        "..\\\\..",
        "%2e%2e",
        "%2e%2e/%2e%2e",
        "g1_ix\x00",
        "g1_ix\x00/../..",
        "n" ** 300,
        outside,
        try std.fmt.allocPrint(a, "../../{s}", .{g2_dir}),
        try std.fmt.allocPrint(a, "{s}/{s}", .{ data, g2_dir }),
        // Another graph's index, files no index has, an index of another kind.
        "g2_ix",
        "dflt_ix",
        "leftover_ix",
        "plain_ix",
    };
    var bad: usize = 0;
    for (users) |u| {
        const admin = u.name.len == 0;
        var c = try Client.connect(server, t, if (admin) util.defaultUsername() else u.name, if (admin) util.defaultPassword() else u.pw, "g1");
        defer c.deinit();
        const who = if (admin) "administrator" else u.name;
        for (calls) |template| {
            const unknown = try c.answer(a, try callWith(a, template, "nowhere_ix"));
            if (std.mem.endsWith(u8, unknown, "rows")) {
                std.debug.print("{s} {s} {s} on an unknown index: {s}\n", .{ @tagName(t), who, template, unknown });
                bad += 1;
            }
            for (names) |name| {
                const before = try listing(a, root);
                const got = try c.answer(a, try callWith(a, template, name));
                if (!std.mem.eql(u8, unknown, got)) {
                    std.debug.print("{s} {s} {s} name '{s}': {s}; an unknown name: {s}\n", .{ @tagName(t), who, template, name, got, unknown });
                    bad += 1;
                }
                const after = try listing(a, root);
                if (!std.mem.eql(u8, before, after)) {
                    std.debug.print("{s} {s} {s} name '{s}' changed files:\n", .{ @tagName(t), who, template, name });
                    printChanges(before, after);
                    bad += 1;
                }
            }
        }
        // Its own index answers.
        for (calls[0..3]) |template| try expectAnswer(a, &c, try callWith(a, template, "g1_ix"), "1 rows");
    }
    return bad;
}

fn expectBothAnswer(a: std.mem.Allocator, server: *Server, t: Transport) !void {
    for ([_][]const u8{ "g1", "g2" }, [_][]const u8{ "g1_ix", "g2_ix" }, [_][]const u8{ "1 rows", "2 rows" }) |graph, ix, want| {
        var c = try Client.connect(server, t, util.defaultUsername(), util.defaultPassword(), graph);
        defer c.deinit();
        for (calls[0..3]) |template| try expectAnswer(a, &c, try callWith(a, template, ix), want);
    }
}

fn run(comptime t: Transport) !void {
    // Raw Linux syscalls (SIGSYS on macOS).
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The paths tried below stay in `root`.
    var root_buf: [96]u8 = undefined;
    const root = try fixture.freshDir(&root_buf, "ftsnames-" ++ @tagName(t));
    defer std.Io.Dir.cwd().deleteTree(io(), root) catch {};
    const data = try std.fmt.allocPrint(a, "{s}/data", .{root});
    const outside = try std.fmt.allocPrint(a, "{s}/outside", .{root});
    for ([_][]const u8{ data, outside }) |d| try std.Io.Dir.cwd().createDirPath(io(), d);

    var server = try Server.start(data);
    {
        errdefer server.stop() catch {};
        try seed(a, &server);
        // Files of an index the catalog does not have.
        const g1_dir = try indexDir(a, data, "g1_ix");
        const leftover = try std.fmt.allocPrint(a, "{s}/{s}/leftover_ix", .{ data, std.fs.path.dirname(g1_dir).? });
        try std.Io.Dir.cwd().createDirPath(io(), leftover);
        const bad = try tryNames(a, &server, t, root, data, outside);
        try testing.expectEqual(@as(usize, 0), bad);
        try expectBothAnswer(a, &server, t);
    }
    try server.stop();
    // The engines are closed now: the first name after a restart opens one.
    server = try Server.start(data);
    {
        errdefer server.stop() catch {};
        const bad = try tryNames(a, &server, t, root, data, outside);
        try testing.expectEqual(@as(usize, 0), bad);
        try expectBothAnswer(a, &server, t);
    }
    try server.stop();
}

test "audit: a full-text procedure opens only a full-text index of the session's graph, never a path (QUIC)" {
    try run(.quic);
}

test "audit: a full-text procedure opens only a full-text index of the session's graph, never a path (gRPC)" {
    // Plaintext gRPC is served in Debug only.
    if (!util.grpc_plaintext_served) return error.SkipZigTest;
    try run(.grpc);
}

/// The store in this process, with `ssn` of :Nm configured for encryption
/// after a value was written.
const Store = struct {
    f: fx.Fixture,
    session: execution.SessionState,

    fn init(self: *Store) !void {
        try self.f.init();
        errdefer self.f.deinit();
        _ = setenv("GEODE_MASTER_KEY", "ab" ** 32, 1);
        fle_integration.resetGlobalKeyStateForTesting();
        fle_catalog.resetGlobalCatalog(testing.allocator);
        fle_integration.setHasEncryptedFields(false);
        self.session = execution.SessionState.init(testing.allocator);
        _ = try self.exec("CREATE (:Nm {ssn: 'secretalpha', body: 'zebraone'})");
        const catalog = try fle_catalog.globalCatalog(testing.allocator);
        var roles = [_][]const u8{"pii"};
        try catalog.configureField("Nm", .{ .field_name = "ssn", .encryption = .{ .enabled = true }, .visibility = .{ .to_roles = &roles } });
        fle_integration.setHasEncryptedFields(true);
    }

    fn deinit(self: *Store) void {
        fle_integration.clearCurrentThreadState();
        self.session.deinit();
        fle_catalog.resetGlobalCatalog(testing.allocator);
        fle_integration.setHasEncryptedFields(false);
        fle_integration.resetGlobalKeyStateForTesting();
        _ = unsetenv("GEODE_MASTER_KEY");
        self.f.deinit();
    }

    fn exec(self: *Store, query: []const u8) !execution.ExecutionResult {
        const ctx = execution.ExecutionContext{ .catalog = try execution.ensureCatalogInstance(testing.allocator), .session_state = &self.session, .fle_role = "pii" };
        var parsed = try geode.parseGqlOptions(query, self.f.ga(), .{});
        defer parsed.deinit();
        return execution.executeStatementWithContext(self.f.ga(), parsed.program.statements[0], ctx);
    }

    fn expectRuns(self: *Store, query: []const u8) !void {
        _ = self.exec(query) catch |err| {
            std.debug.print("{s}: {s}\n", .{ query, @errorName(err) });
            return err;
        };
    }

    fn expectMigrates(self: *Store) !void {
        const res = self.exec("CALL geode.fle.migrateEncrypt('Nm', 'ssn')") catch |err| {
            std.debug.print("migrateEncrypt: {s} {s}\n", .{ geode.proto_util.mapError(err).code, @errorName(err) });
            return err;
        };
        for (res.columns, res.rows[0]) |name, v| if (std.mem.eql(u8, name, "complete")) return testing.expect(v.Bool);
        return error.NoCompleteColumn;
    }

    /// How many indexes the catalog has.
    fn indexes(_: *Store) !usize {
        return (try execution.ensureCatalogInstance(testing.allocator)).indexes.count();
    }
};

const long = "n" ** 300;

test "audit: CREATE INDEX with a name no directory can have is refused and leaves nothing that stops migrateEncrypt" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var s: Store = undefined;
    try s.init();
    defer s.deinit();
    const none = try s.indexes();
    var bad: usize = 0;
    for ([_][]const u8{
        "CREATE INDEX " ++ long ++ " FOR (n:Nm) ON (n.body) USING fulltext",
        "CREATE INDEX IF NOT EXISTS " ++ long ++ " FOR (n:Nm) ON (n.body) USING fulltext",
        // Its name is made from these: idx_<label>_<property>.
        "CREATE INDEX FOR (n:" ++ "L" ** 130 ++ ") ON (n." ++ "p" ** 130 ++ ") USING fulltext",
    }) |q| {
        const code = if (s.exec(q)) |_| "00000" else |err| geode.proto_util.mapError(err).code;
        const rows = try s.indexes();
        if (std.mem.eql(u8, code, "22023") and rows == none) continue;
        std.debug.print("{s}...: {s}, {d} rows left\n", .{ q[0..@min(q.len, 40)], code, rows - none });
        bad += 1;
    }
    s.expectMigrates() catch {
        bad += 1;
    };
    try testing.expectEqual(@as(usize, 0), bad);
    // The longest name works.
    const longest = "m" ** 255;
    try s.expectRuns("CREATE INDEX " ++ longest ++ " FOR (n:Nm) ON (n.body) USING fulltext");
    const found = try s.exec("CALL geode.fts.search('" ++ longest ++ "', 'zebraone')");
    try testing.expectEqual(@as(usize, 1), found.rows.len);
    try s.expectMigrates();
    try s.expectRuns("DROP INDEX " ++ longest);
}

test "audit: the row an older version left of such an index stops no migrateEncrypt, and DROP INDEX removes it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var s: Store = undefined;
    try s.init();
    defer s.deinit();
    const none = try s.indexes();
    const catalog = try execution.ensureCatalogInstance(testing.allocator);
    var columns = [_][]const u8{"body"};
    try catalog.addIndex(.{ .name = long, .index_type = "fulltext", .table_name = "Nm", .columns = &columns, .graph = "default" });
    try s.expectRuns("CREATE (:Nm {body: 'zebraone'})");
    try s.expectMigrates();
    try testing.expectEqual(none + 1, try s.indexes());
    try s.expectRuns("DROP INDEX " ++ long);
    try testing.expectEqual(none, try s.indexes());
}
