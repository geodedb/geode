// Audit 2026-12-22 over the wire, against a real `geode serve` (QUIC and
// gRPC) and a real `geode mcp --stdio`.
//
//   QR-8: BeginRequest.read_only was ignored on QUIC: the transaction wrote
//     and committed.
//   QR-9: an empty `MATCH (n:L) RETURN n` was declared NODE on QUIC and NULL
//     on gRPC.
//   QR-7: the MCP `query` tool opens a session per call, so `USE GRAPH g` and
//     `START TRANSACTION` reported success and did nothing: the next call
//     wrote to the default graph and committed at once.
//
// CANARY: REQ=REQ-AUDIT-QR7-MCP-SESSION-STATE; FEATURE="MCPBackendTools"; ASPECT=SessionStateRefused; STATUS=TESTED; TEST=tests/test_audit_txn_wire.zig; OWNER=mcp; UPDATED=2026-12-22

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const schema = @import("schema");
const geode_test_bin = @import("geode_test_bin");
const test_scratch = @import("test_scratch.zig");
const util = @import("proto_test_util.zig");

const linux = std.os.linux;
const Value = std.json.Value;
const exe = geode_test_bin.geode_exe;

/// Names each run's output files apart.
var run_seq = std.atomic.Value(u64).init(0);

fn fsIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const Run = struct {
    code: ?u8,
    out: []u8,
    err: []u8,

    fn deinit(self: Run) void {
        testing.allocator.free(self.out);
        testing.allocator.free(self.err);
    }

    fn dump(self: Run, what: []const u8) void {
        std.debug.print("\n{s}: exit={?d}\n--- stdout ---\n{s}\n--- stderr ---\n{s}\n--- end ---\n", .{ what, self.code, self.out, self.err });
    }
};

/// Run `geode <argv...>` with stdin `input`, HOME under `home`.
fn runGeode(home: []const u8, argv: []const []const u8, input: []const u8, timeout_s: u64) !Run {
    const a = testing.allocator;
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    inline for (.{ "PATH", "LD_LIBRARY_PATH" }) |name| {
        if (std.c.getenv(name)) |v| try env.put(name, std.mem.span(v));
    }
    try env.put("HOME", home);
    try env.put("GEODE_LSP_PORT", "0");
    // SONNY-6782: the CLI seed and the MCP endpoint DSN skip TLS verification, refused in a release build without this.
    try env.put("GEODE_ALLOW_INSECURE_TLS", "1");

    var full: std.ArrayList([]const u8) = .empty;
    defer full.deinit(a);
    try full.append(a, exe);
    try full.appendSlice(a, argv);

    const tag = run_seq.fetchAdd(1, .monotonic);
    const out_path = try std.fmt.allocPrint(a, "{s}/out-{x}", .{ home, tag });
    defer a.free(out_path);
    const err_path = try std.fmt.allocPrint(a, "{s}/err-{x}", .{ home, tag });
    defer a.free(err_path);
    const out = try std.Io.Dir.cwd().createFile(fsIo(), out_path, .{ .read = true, .truncate = true });
    defer out.close(fsIo());
    const errf = try std.Io.Dir.cwd().createFile(fsIo(), err_path, .{ .read = true, .truncate = true });
    defer errf.close(fsIo());

    var child = try std.process.spawn(io, .{
        .argv = full.items,
        .environ_map = &env,
        .cwd = .{ .path = home },
        .stdin = .pipe,
        .stdout = .{ .file = out },
        .stderr = .{ .file = errf },
    });
    if (child.stdin) |stdin| {
        stdin.writeStreamingAll(io, input) catch {};
        stdin.close(io);
        child.stdin = null;
    }
    const pid = child.id.?;
    var status: u32 = 0;
    var exited = false;
    var waited_ms: u64 = 0;
    while (true) {
        const rc = linux.waitpid(pid, &status, linux.W.NOHANG);
        if (rc == @as(usize, @intCast(pid))) {
            exited = true;
            break;
        }
        if (waited_ms >= timeout_s * 1000) {
            std.posix.kill(pid, .KILL) catch {};
            _ = linux.waitpid(pid, &status, 0);
            break;
        }
        fsIo().sleep(.fromNanoseconds(100 * std.time.ns_per_ms), .awake) catch {};
        waited_ms += 100;
    }
    const code: ?u8 = if (exited and linux.W.IFEXITED(status)) linux.W.EXITSTATUS(status) else null;
    const stdout = try std.Io.Dir.cwd().readFileAlloc(fsIo(), out_path, a, .limited(16 << 20));
    errdefer a.free(stdout);
    const stderr = try std.Io.Dir.cwd().readFileAlloc(fsIo(), err_path, a, .limited(16 << 20));
    return .{ .code = code, .out = stdout, .err = stderr };
}

const Responses = struct {
    parsed: std.ArrayList(std.json.Parsed(Value)) = .empty,

    fn deinit(self: *Responses) void {
        for (self.parsed.items) |*p| p.deinit();
        self.parsed.deinit(testing.allocator);
    }

    fn byId(self: *const Responses, id: i64) ?std.json.ObjectMap {
        for (self.parsed.items) |p| {
            if (p.value != .object) continue;
            const v = p.value.object.get("id") orelse continue;
            if (v == .integer and v.integer == id) return p.value.object;
        }
        return null;
    }
};

fn parseLines(stdout: []const u8) !Responses {
    var r: Responses = .{};
    errdefer r.deinit();
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const p = try std.json.parseFromSlice(Value, testing.allocator, line, .{});
        try r.parsed.append(testing.allocator, p);
    }
    return r;
}

fn beginReadOnly(c: *util.QuicProtoClient, a: std.mem.Allocator) !void {
    try c.writeMessage(.{ .begin = .{ .read_only = true, .session_id = "" } });
    var packet = try c.readPacketWait(a, .{ .while_server_alive_ms = 5000 });
    defer packet.deinit(a);
    const msg = packet.quic orelse return error.InvalidMessage;
    if (msg != .begin or msg.begin.tx_id.len == 0) return error.BeginRefused;
}

fn count(c: *util.QuicProtoClient, a: std.mem.Allocator, query: []const u8) !i64 {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 100);
    defer r.deinit(a);
    if (r.error_code) |code| {
        std.debug.print("{s}: {s} {s}\n", .{ query, code, r.error_message orelse "" });
        return error.QueryFailed;
    }
    return r.rows[0][0].int;
}

test "QR-8, QR-9: a read-only transaction over QUIC; an empty node column on both transports" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    const quic_addr = try util.formatAddr(a, try util.getRandomPort());
    defer a.free(quic_addr);
    const grpc_addr = try util.formatAddr(a, try util.getRandomTcpPort());
    defer a.free(grpc_addr);
    var server = try util.spawnServer(a, &.{ exe, "serve", "--listen", quic_addr, "--listen-grpc", grpc_addr }, util.TestEnv.grpcPlaintext());
    defer server.deinit();
    try util.waitForServerReady(a, quic_addr, 30000);
    var c = try util.QuicProtoClient.connect(a, quic_addr);
    defer c.deinit();
    var hello = try c.hello(a, util.defaultUsername(), util.defaultPassword());
    hello.deinit(a);

    try testing.expectEqual(@as(i64, 1), try count(&c, a, "CREATE (n:Ro {x: 1}) RETURN n.x"));

    var bad: usize = 0;
    try beginReadOnly(&c, a);
    var alter_buf: [256]u8 = undefined;
    for ([_][]const u8{
        "CREATE (:Ro {x: 2})",
        "MERGE (:Ro {x: 2})",
        "MATCH (n:Ro) SET n.x = 2",
        "MATCH (n:Ro) DETACH DELETE n",
        "CREATE INDEX ro_x FOR (n:Ro) ON (n.x)",
        "CREATE USER ro_u SET PASSWORD 'Read Only Passphrase 1'",
        // The password it has: a server that runs this keeps the login.
        try std.fmt.bufPrint(&alter_buf, "ALTER USER {s} SET PASSWORD '{s}'", .{ util.defaultUsername(), util.defaultPassword() }),
        "CALL geode.ts.insert(1, 'm', 1, 1)",
    }) |q| {
        var r = try c.executeAndCollect(a, q, util.emptyParams(), 100);
        defer r.deinit(a);
        const said = r.error_message orelse "";
        if (r.error_code == null or !std.mem.eql(u8, r.error_code.?, "25G03") or std.mem.indexOf(u8, said, "ead-only transaction") == null) {
            std.debug.print("read-only transaction: {s} answered {s} {s}\n", .{ q, r.error_code orelse "success", said });
            bad += 1;
        }
    }
    // Reads go on in it, and it ends as any other does.
    if (try count(&c, a, "MATCH (n:Ro) RETURN count(n)") != 1) bad += 1;
    if (!try c.commit(a)) bad += 1;
    var b = try c.begin(a);
    b.deinit(a);
    if (try count(&c, a, "CREATE (n:Ro {x: 3}) RETURN n.x") != 3) bad += 1;
    if (!try c.commit(a)) bad += 1;
    if (try count(&c, a, "MATCH (n:Ro) RETURN count(n)") != 2) bad += 1;

    const empty = "MATCH (n:NoSuchLabel) RETURN n";
    {
        var r = try c.executeAndCollect(a, empty, util.emptyParams(), 100);
        defer r.deinit(a);
        try testing.expectEqualStrings("NODE", r.column_types[0]);
    }
    if (util.grpc_plaintext_served) {
        var g = try util.GrpcProtoClient.connect(a, grpc_addr);
        defer g.deinit();
        var hg = try g.hello(a, util.defaultUsername(), util.defaultPassword());
        hg.deinit(a);
        var r = try g.executeAndCollect(a, empty, util.emptyParams(), 100);
        defer r.deinit(a);
        if (!std.mem.eql(u8, r.column_types[0], "NODE")) {
            std.debug.print("gRPC declares an empty node column {s}\n", .{r.column_types[0]});
            bad += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

fn codeOf(c: anytype, a: std.mem.Allocator, query: []const u8, buf: *[5]u8) ![]const u8 {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 100);
    defer r.deinit(a);
    const code = r.error_code orelse return "ran";
    return try std.fmt.bufPrint(buf, "{s}", .{code});
}

/// The access mode of START TRANSACTION as a statement; returns the number of
/// wrong answers.
fn accessModes(c: anytype, a: std.mem.Allocator, transport: []const u8) !usize {
    const Step = struct { []const u8, []const u8 };
    const change = "CREATE (:Mode {x: 1})";
    var buf: [5]u8 = undefined;
    var bad: usize = 0;
    for ([_]Step{
        .{ "START TRANSACTION READ ONLY", "ran" },
        .{ change, "25G03" },
        .{ "MERGE (:Mode {x: 1})", "25G03" },
        .{ "MATCH (n:Mode) RETURN count(n)", "ran" },
        // The mode ends with the transaction.
        .{ "ROLLBACK", "ran" },
        .{ change, "ran" },
        .{ "START TRANSACTION", "ran" },
        .{ change, "ran" },
        .{ "ROLLBACK", "ran" },
        .{ "START TRANSACTION READ ONLY", "ran" },
        .{ "COMMIT", "ran" },
        .{ change, "ran" },
        .{ "START TRANSACTION READ WRITE", "ran" },
        .{ change, "ran" },
        .{ "COMMIT", "ran" },
        // In one request.
        .{ "START TRANSACTION READ ONLY; ROLLBACK; " ++ change, "ran" },
        .{ "START TRANSACTION READ ONLY; ROLLBACK; START TRANSACTION READ WRITE; " ++ change ++ "; COMMIT", "ran" },
        .{ "START TRANSACTION READ WRITE; COMMIT; START TRANSACTION READ ONLY; " ++ change ++ "; COMMIT", "25G03" },
        // Not one access mode: ISO/IEC 39075 has READ ONLY and READ WRITE.
        .{ "START TRANSACTION READ", "42000" },
        .{ "START TRANSACTION READ; " ++ change ++ "; COMMIT", "42000" },
        .{ "START TRANSACTION READ { " ++ change ++ " }", "42000" },
        .{ "START TRANSACTION READ ONLY, READ WRITE", "42000" },
        .{ "START TRANSACTION READ WRITE, READ ONLY", "42000" },
        .{ "START TRANSACTION READ ONLY READ WRITE", "42000" },
        .{ "START TRANSACTION READ ONLY, READ ONLY", "42000" },
        .{ "START TRANSACTION READ ONLY,", "42000" },
        .{ "START TRANSACTION ONLY", "42000" },
        .{ "BEGIN TRANSACTION READ ONLY", "42000" },
        // And no transaction was started by those.
        .{ change, "ran" },
    }) |step| {
        const query, const want = step;
        const got = try codeOf(c, a, query, &buf);
        if (std.mem.eql(u8, got, want)) continue;
        std.debug.print("{s}: {s}: {s}, not {s}\n", .{ transport, query, got, want });
        bad += 1;
    }
    return bad;
}

// CANARY: REQ=REQ-AUDIT-QR8-ACCESS-MODE; FEATURE="TransactionManagement"; ASPECT=StartTransactionAccessMode; STATUS=TESTED; TEST=tests/test_audit_txn_wire.zig; OWNER=parser; UPDATED=2026-12-23
test "QR-8: START TRANSACTION takes one access mode, which ends with the transaction, over QUIC and gRPC" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    const quic_addr = try util.formatAddr(a, try util.getRandomPort());
    defer a.free(quic_addr);
    const grpc_addr = try util.formatAddr(a, try util.getRandomTcpPort());
    defer a.free(grpc_addr);
    var server = try util.spawnServer(a, &.{ exe, "serve", "--listen", quic_addr, "--listen-grpc", grpc_addr }, util.TestEnv.grpcPlaintext());
    defer server.deinit();
    try util.waitForServerReady(a, quic_addr, 30000);
    var bad: usize = 0;
    {
        var c = try util.QuicProtoClient.connect(a, quic_addr);
        defer c.deinit();
        var hello = try c.hello(a, util.defaultUsername(), util.defaultPassword());
        hello.deinit(a);
        bad += try accessModes(&c, a, "QUIC");
        // The protocol field, ended by a statement.
        try beginReadOnly(&c, a);
        var buf: [5]u8 = undefined;
        for ([_][2][]const u8{ .{ "CREATE (:Mode)", "25G03" }, .{ "ROLLBACK", "ran" }, .{ "CREATE (:Mode)", "ran" } }) |step| {
            const got = try codeOf(&c, a, step[0], &buf);
            if (std.mem.eql(u8, got, step[1])) continue;
            std.debug.print("BeginRequest.read_only: {s}: {s}, not {s}\n", .{ step[0], got, step[1] });
            bad += 1;
        }
    }
    if (util.grpc_plaintext_served) {
        var g = try util.GrpcProtoClient.connect(a, grpc_addr);
        defer g.deinit();
        var hello = try g.hello(a, util.defaultUsername(), util.defaultPassword());
        hello.deinit(a);
        bad += try accessModes(&g, a, "gRPC");
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

test "QR-7: the MCP query tool refuses a statement whose effect ends with the call" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var home = try test_scratch.ScratchDir.create("audit-qr7");
    defer home.remove();
    var server = try util.spawnServerRandom(a, util.TestEnv.standard());
    defer server.deinit();
    const addr = server.getAddr();

    // Whether the call is refused, in order.
    const calls = [_]struct { q: []const u8, refused: bool }{
        .{ .q = "CREATE GRAPH mcpg", .refused = false },
        .{ .q = "USE GRAPH mcpg", .refused = true },
        .{ .q = "SESSION SET GRAPH mcpg", .refused = true },
        .{ .q = "START TRANSACTION", .refused = true },
        .{ .q = "BEGIN", .refused = true },
        .{ .q = "START TRANSACTION; CREATE (:M7 {k: 0})", .refused = true },
        .{ .q = "COMMIT", .refused = true },
        .{ .q = "ROLLBACK", .refused = true },
        .{ .q = "USE GRAPH mcpg; CREATE (:M7 {k: 1})", .refused = false },
        .{ .q = "START TRANSACTION; CREATE (:M7 {k: 2}); COMMIT", .refused = false },
        .{ .q = "START TRANSACTION; CREATE (:M7 {k: 3}); ROLLBACK", .refused = false },
        .{ .q = "MATCH (n:M7) RETURN n.k", .refused = false },
        .{ .q = "USE GRAPH mcpg; MATCH (n:M7) RETURN n.k", .refused = false },
        // Work is done, whatever the program ends with.
        .{ .q = "CREATE (:M7 {k: 4}); USE GRAPH mcpg", .refused = false },
        .{ .q = "USE GRAPH mcpg; CREATE (:M7 {k: 5}); USE GRAPH default", .refused = false },
        .{ .q = "USE GRAPH mcpg; USE GRAPH default", .refused = true },
    };
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(a);
    try input.appendSlice(a,
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"audit-qr7","version":"1.0"}}}
        \\{"jsonrpc":"2.0","method":"notifications/initialized"}
        \\
    );
    for (calls, 0..) |call, i| {
        try input.print(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/call\",\"params\":{{\"name\":\"query\",\"arguments\":{{\"query\":\"{s}\"}}}}}}\n", .{ 100 + i, call.q });
    }
    const endpoint = try std.fmt.allocPrint(a, "quic://{s}?insecure=true&user={s}&pass=Geode%20Test%20Admin%20Passphrase", .{ addr, util.defaultUsername() });
    defer a.free(endpoint);
    const s = try runGeode(home.path(), &.{ "mcp", "--stdio", "--no-auth", "--endpoint", endpoint }, input.items, 180);
    defer s.deinit();
    errdefer s.dump("geode mcp --stdio");
    try testing.expectEqual(@as(?u8, 0), s.code);
    var responses = try parseLines(s.out);
    defer responses.deinit();

    var bad: usize = 0;
    for (calls, 0..) |call, i| {
        const result = responses.byId(@intCast(100 + i)).?.get("result").?.object;
        const is_error = if (result.get("isError")) |e| e == .bool and e.bool else false;
        const text = result.get("content").?.array.items[0].object.get("text").?.string;
        const ok = if (call.refused) is_error and std.mem.indexOf(u8, text, "between calls") != null else !is_error;
        if (!ok) {
            std.debug.print("{s}: isError={} {s}\n", .{ call.q, is_error, text });
            bad += 1;
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);

    // Each write landed where its query said.
    var c = try util.QuicProtoClient.connect(a, addr);
    defer c.deinit();
    var hello = try c.hello(a, util.defaultUsername(), util.defaultPassword());
    hello.deinit(a);
    try testing.expectEqual(@as(i64, 6), try count(&c, a, "MATCH (n:M7) RETURN sum(n.k)"));
    try testing.expectEqual(@as(i64, 6), try count(&c, a, "USE GRAPH mcpg; MATCH (n:M7) RETURN sum(n.k)"));
}

const Server = struct {
    handle: util.ServerHandle,
    addr: []u8,

    fn start(a: std.mem.Allocator, data_dir: []const u8) !Server {
        return startWith(a, data_dir, &.{}, null);
    }

    fn startWith(a: std.mem.Allocator, data_dir: []const u8, args: []const []const u8, env: ?[]const []const u8) !Server {
        const addr = try util.formatAddr(a, try util.getRandomPort());
        errdefer a.free(addr);
        const argv = try std.mem.concat(a, []const u8, &.{ &.{ exe, "serve", "--listen", addr, "--data-dir", data_dir }, args });
        defer a.free(argv);
        var handle = try util.spawnServer(a, argv, env);
        errdefer handle.deinit();
        try util.waitForServerReady(a, addr, 30000);
        return .{ .handle = handle, .addr = addr };
    }

    /// SIGKILL.
    fn kill(self: *Server, a: std.mem.Allocator) void {
        self.handle.deinit();
        a.free(self.addr);
    }

    fn connect(self: *Server, a: std.mem.Allocator) !util.QuicProtoClient {
        var c = try util.QuicProtoClient.connect(a, self.addr);
        errdefer c.deinit();
        var h = try c.hello(a, util.defaultUsername(), util.defaultPassword());
        defer h.deinit(a);
        if (!h.success) return error.HelloFailed;
        return c;
    }
};

fn runs(c: *util.QuicProtoClient, a: std.mem.Allocator, query: []const u8) !void {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 100);
    defer r.deinit(a);
    if (r.error_code) |code| {
        std.debug.print("{s}: {s} {s}\n", .{ query, code, r.error_message orelse "" });
        return error.QueryFailed;
    }
}

/// The statement answers `code`.
fn answers(c: *util.QuicProtoClient, a: std.mem.Allocator, query: []const u8, code: []const u8) !void {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 100);
    defer r.deinit(a);
    if (std.mem.eql(u8, r.error_code orelse "none", code)) return;
    std.debug.print("{s}: {s} {s}, want {s}\n", .{ query, r.error_code orelse "none", r.error_message orelse "", code });
    return error.UnexpectedAnswer;
}

// CANARY: REQ=REQ-AUDIT-QR3-UNDO-CONFLICTS; FEATURE="TransactionManagement"; ASPECT=QuicFastPathsAndKill; STATUS=TESTED; TEST=tests/test_audit_txn_wire.zig; OWNER=transport; UPDATED=2026-12-22
test "QR-3: the fast paths too refuse another session's uncommitted data, and what they commit survives a ROLLBACK and a SIGKILL" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var dir = try test_scratch.ScratchDir.create("audit-qr3");
    defer dir.remove();
    var bad: usize = 0;
    // The transaction rolls back and the server is killed, or it is killed
    // with the transaction open.
    for ([_]bool{ true, false }) |rolls_back| {
        const data_dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir.path(), if (rolls_back) "rollback" else "open" });
        defer a.free(data_dir);
        try std.Io.Dir.cwd().createDirPath(fsIo(), data_dir);
        {
            var server = try Server.start(a, data_dir);
            defer server.kill(a);
            var c = try server.connect(a);
            defer c.deinit();
            var t = try server.connect(a);
            defer t.deinit();
            for ([_][]const u8{
                "CREATE (:P {k: 1, x: 1, y: 1})",
                "CREATE (:P {k: 2, x: 1, y: 1})",
                "CREATE (:P {k: 3})",
                "MATCH (p:P {k: 1}), (q:P {k: 3}) CREATE (p)-[:Gone]->(q)",
            }) |q| try runs(&c, a, q);

            // A rolled back transaction, and commits after it.
            var b0 = try t.begin(a);
            b0.deinit(a);
            try runs(&t, a, "MATCH (n:P {k: 2}) SET n.y = 2");
            try testing.expect(try t.rollback(a));
            try runs(&c, a, "MATCH (n:P {k: 2}) SET n.y = 3");

            var b1 = try t.begin(a);
            b1.deinit(a);
            for ([_][]const u8{
                "MATCH (n:P) WHERE n.k < 3 SET n.x = 2",
                "CREATE (:N {k: 1})",
                "CREATE (:N {k: 2})",
                "CREATE (:N {k: 3})",
                "MATCH (:P {k: 1})-[r:Gone]->(:P {k: 3}) DELETE r",
            }) |q| try runs(&t, a, q);
            // Each is served by its fast path when no transaction is open:
            // MATCH ... CREATE and MATCH ... MERGE of a relationship, the node
            // MERGE on one key, on two, and in a batch.
            const conflicting = [_][]const u8{
                "MATCH (p:P {k: 1}), (n:N {k: 1}) CREATE (p)-[:L]->(n)",
                "MATCH (p:P {k: 1}), (n:N {k: 2}) MERGE (p)-[:L]->(n)",
                "MERGE (n:P {k: 1}) SET n.x = 7",
                "MERGE (n:P {k: 1, y: 1}) SET n.x = 7",
                "/*+BATCH*/MERGE (n:P {k: 2}) SET n.x = 8",
                "MERGE (n:N {k: 1})",
                "MATCH (n:P {k: 3}) DETACH DELETE n",
            };
            for (conflicting) |q| answers(&c, a, q, "40001") catch {
                bad += 1;
            };
            // The rest of the graph stays writable.
            for ([_][]const u8{
                "MATCH (p:P {k: 1}), (q:P {k: 2}) CREATE (p)-[:L]->(q)",
                "MATCH (p:P {k: 2}), (q:P {k: 1}) MERGE (p)-[:L]->(q)",
                "MERGE (n:P {k: 2}) SET n.z = 8",
                "MERGE (n:Q {k: 1, y: 1}) SET n.x = 7",
                "/*+BATCH*/MERGE (n:Q {k: 2}) SET n.x = 8",
                "CREATE (:Q {k: 3})",
            }) |q| try runs(&c, a, q);
            if (rolls_back) {
                if (!try t.rollback(a)) {
                    std.debug.print("ROLLBACK reported a failure\n", .{});
                    bad += 1;
                }
                // Repeated now, they run (and MATCH finds no :N).
                for (conflicting) |q| try runs(&c, a, q);
                try runs(&c, a, "CREATE (:After)");
            }
        }
        var server = try Server.start(a, data_dir);
        defer server.kill(a);
        var c = try server.connect(a);
        defer c.deinit();
        for ([_]struct { q: []const u8, n: i64 }{
            .{ .q = "MATCH (:P)-[r:L]->(:P) RETURN count(r)", .n = 2 },
            .{ .q = "MATCH (n:N) RETURN count(n)", .n = if (rolls_back) 1 else 0 },
            .{ .q = "MATCH (:P)-[r:Gone]->(:P) RETURN count(r)", .n = if (rolls_back) 0 else 1 },
            .{ .q = "MATCH (n:P {k: 1}) RETURN n.x", .n = if (rolls_back) 7 else 1 },
            .{ .q = "MATCH (n:P {k: 2}) RETURN n.x", .n = if (rolls_back) 8 else 1 },
            .{ .q = "MATCH (n:P {k: 2}) RETURN n.y", .n = 3 },
            .{ .q = "MATCH (n:P {k: 2}) RETURN n.z", .n = 8 },
            .{ .q = "MATCH (n:P) RETURN count(n)", .n = if (rolls_back) 2 else 3 },
            .{ .q = "MATCH (n:Q) RETURN count(n)", .n = 3 },
            .{ .q = "MATCH (n:After) RETURN count(n)", .n = if (rolls_back) 1 else 0 },
        }) |e| {
            const got = count(&c, a, e.q) catch -1;
            if (got != e.n) {
                std.debug.print("{s} (transaction {s}): {d}, want {d}\n", .{ e.q, if (rolls_back) "rolled back" else "open", got, e.n });
                bad += 1;
            }
        }
        try runs(&c, a, "CREATE (:After)");
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

// CANARY: REQ=REQ-AUDIT-2026-12-22-QUIC-IDLE-TXN; FEATURE="Transactions"; ASPECT=QuicIdleInTransactionTimeout; STATUS=TESTED; TEST=tests/test_audit_txn_wire.zig; OWNER=transport; UPDATED=2026-12-22
test "over QUIC a transaction its client leaves idle is rolled back, and so is a lost connection's" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    // The scheduler's sweep, and a stream with a thread of its own.
    for ([_]?[]const []const u8{ null, &.{"GEODE_QUIC_COOPERATIVE_FIRST_STREAMS=0"} }) |env| {
        var dir = try test_scratch.ScratchDir.create("audit-idle-txn");
        defer dir.remove();
        var server = try Server.startWith(a, dir.path(), &.{ "--idle-in-transaction-timeout", "1500" }, env);
        defer server.kill(a);
        var c = try server.connect(a);
        defer c.deinit();
        var t = try server.connect(a);
        defer t.deinit();
        try runs(&c, a, "CREATE (:P {k: 1, x: 1})");

        var b = try t.begin(a);
        b.deinit(a);
        // Busy past the timeout: not idle.
        for (0..5) |i| {
            if (i > 0) try fsIo().sleep(.fromMilliseconds(500), .awake);
            try runs(&t, a, "MATCH (n:P) SET n.x = 2, n.w = 2");
        }
        try answers(&c, a, "MATCH (n:P) SET n.x = 3", "40001");
        try eventuallyRuns(&c, a, "MATCH (n:P) SET n.x = 3");
        try testing.expectEqual(@as(i64, 0), try count(&c, a, "MATCH (n:P) WHERE n.w IS NOT NULL RETURN count(n)"));
        try testing.expectEqual(@as(i64, 3), try count(&c, a, "MATCH (n:P) RETURN n.x"));
        // As after a failed statement, until the client ends it.
        try answers(&t, a, "MATCH (n:P) SET n.x = 4", "25P02");
        try testing.expect(!(t.commit(a) catch false));
        try runs(&t, a, "MATCH (n:P) SET n.x = 5");
        // Outside a transaction a session may idle.
        try fsIo().sleep(.fromMilliseconds(2000), .awake);
        try runs(&t, a, "MATCH (n:P) SET n.x = 6");

        {
            var lost = try server.connect(a);
            defer lost.deinit();
            var b2 = try lost.begin(a);
            b2.deinit(a);
            try runs(&lost, a, "MATCH (n:P) SET n.x = 7");
        }
        try eventuallyRuns(&c, a, "MATCH (n:P) SET n.x = 8");
        try testing.expectEqual(@as(i64, 8), try count(&c, a, "MATCH (n:P) RETURN n.x"));

        // A dropped user's transaction does not wait for the timeout.
        try runs(&c, a, "CREATE USER leaver SET PASSWORD 'Leaver Test Passphrase 1' ROLE readwrite");
        var gone = try util.QuicProtoClient.connect(a, server.addr);
        defer gone.deinit();
        var h = try gone.hello(a, "leaver", "Leaver Test Passphrase 1");
        defer h.deinit(a);
        try testing.expect(h.success);
        var b3 = try gone.begin(a);
        b3.deinit(a);
        try runs(&gone, a, "MATCH (n:P) SET n.x = 9");
        try answers(&c, a, "MATCH (n:P) SET n.x = 10", "40001");
        try runs(&c, a, "DROP USER leaver");
        const dropped = std.Io.Clock.awake.now(fsIo()).toNanoseconds();
        try eventuallyRuns(&c, a, "MATCH (n:P) SET n.x = 10");
        try testing.expect(std.Io.Clock.awake.now(fsIo()).toNanoseconds() - dropped < 1000 * std.time.ns_per_ms);
    }
}

// CANARY: REQ=REQ-AUDIT-2026-12-22-TXN-TIMEOUT; FEATURE="Transactions"; ASPECT=QuicTransactionTimeout; STATUS=TESTED; TEST=tests/test_audit_txn_wire.zig; OWNER=transport; UPDATED=2026-12-22
test "over QUIC a transaction past --transaction-timeout is rolled back however busy its client is, but not a running statement or a COMMIT" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    for ([_]?[]const []const u8{ null, &.{"GEODE_QUIC_COOPERATIVE_FIRST_STREAMS=0"} }) |env| {
        var dir = try test_scratch.ScratchDir.create("audit-txn-timeout");
        defer dir.remove();
        var server = try Server.startWith(a, dir.path(), &.{ "--idle-in-transaction-timeout", "0", "--transaction-timeout", "1500" }, env);
        defer server.kill(a);
        var c = try server.connect(a);
        defer c.deinit();
        var t = try server.connect(a);
        defer t.deinit();
        try runs(&c, a, "CREATE (:P {k: 1, x: 1})");

        // Never idle.
        var b = try t.begin(a);
        b.deinit(a);
        const began = std.Io.Clock.awake.now(fsIo()).toNanoseconds();
        try runs(&t, a, "MATCH (n:P) SET n.x = 2");
        while (true) : (try fsIo().sleep(.fromMilliseconds(50), .awake)) {
            var r = try t.executeAndCollect(a, "MATCH (n:P) RETURN n.x", util.emptyParams(), 100);
            defer r.deinit(a);
            const ms = @divTrunc(std.Io.Clock.awake.now(fsIo()).toNanoseconds() - began, std.time.ns_per_ms);
            if (r.error_code) |code| {
                try testing.expectEqualStrings("25P02", code);
                try testing.expect(ms >= 1400);
                break;
            }
            try testing.expect(ms < 10_000);
        }
        try runs(&c, a, "MATCH (n:P) SET n.x = 3");
        try testing.expect(!(t.commit(a) catch false));

        // A COMMIT in time stays; the next transaction has its own time.
        var b2 = try t.begin(a);
        b2.deinit(a);
        try runs(&t, a, "MATCH (n:P) SET n.x = 4");
        try testing.expect(try t.commit(a));
        try fsIo().sleep(.fromMilliseconds(1700), .awake);
        try testing.expectEqual(@as(i64, 4), try count(&t, a, "MATCH (n:P) RETURN n.x"));

        // Idle, it ends too.
        var b3 = try t.begin(a);
        b3.deinit(a);
        try runs(&t, a, "MATCH (n:P) SET n.x = 5");
        try eventuallyRuns(&c, a, "MATCH (n:P) SET n.x = 6");
        try testing.expect(!(t.commit(a) catch false));

        // A statement that runs past the limit answers; what follows it does
        // not. The data grows until one runs that long.
        var buf: [64]u8 = undefined;
        for ([_]i64{ 20, 20, 30, 40, 50 }, 1..) |more, round| {
            const n = blk: {
                try runs(&c, a, try std.fmt.bufPrint(&buf, "FOR i IN range(1, {d}) CREATE (:B {{i: i}})", .{more}));
                break :blk try count(&c, a, "MATCH (b:B) RETURN count(b)");
            };
            var b4 = try t.begin(a);
            b4.deinit(a);
            const start = std.Io.Clock.awake.now(fsIo()).toNanoseconds();
            try testing.expectEqual(n * n * n, try count(&t, a, "MATCH (a:B), (b:B), (c:B) RETURN count(*)"));
            const took = @divTrunc(std.Io.Clock.awake.now(fsIo()).toNanoseconds() - start, std.time.ns_per_ms);
            if (took > 1600) {
                try answers(&t, a, "MATCH (n:P) SET n.x = 7", "25P02");
                break;
            }
            try testing.expect(round < 5);
            try testing.expect(try t.rollback(a));
        }
        _ = t.rollback(a) catch false;
        try testing.expectEqual(@as(i64, 6), try count(&c, a, "MATCH (n:P) RETURN n.x"));
    }
}

/// The next answer: an error's code, "page" or "last page".
fn nextPage(c: *util.QuicProtoClient, a: std.mem.Allocator) ![]const u8 {
    var p = try c.readPacketWait(a, .{ .while_server_alive_ms = 8000 });
    defer p.deinit(a);
    const resp = switch (p.quic orelse return error.NoMessage) {
        .execute => |e| e,
        .pull => |q| q.response orelse return error.NoResponse,
        else => return error.UnexpectedMessage,
    };
    return switch (resp.payload orelse return error.NoPayload) {
        .@"error" => |e| for ([_][]const u8{ "25P02", "02000" }) |code| {
            if (std.mem.eql(u8, code, e.code)) break code;
        } else blk: {
            std.debug.print("{s} {s}\n", .{ e.code, e.message });
            break :blk "another error";
        },
        .page => |d| if (d.final) "last page" else "page",
        else => "no rows yet",
    };
}

fn pull(c: *util.QuicProtoClient, a: std.mem.Allocator) ![]const u8 {
    try c.writeMessage(.{ .pull = .{ .request_id = 1, .page_size = 1000, .session_id = c.session_id } });
    return nextPage(c, a);
}

// CANARY: REQ=REQ-AUDIT-2026-12-22-PULL-AFTER-TIMEOUT; FEATURE="Transactions"; ASPECT=QuicPullOfEndedTransaction; STATUS=TESTED; TEST=tests/test_audit_txn_wire.zig; OWNER=transport; UPDATED=2026-12-23
test "over QUIC a timeout ends a transaction with an unpulled result, and the next page answers 25P02" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var bad: usize = 0;
    for ([_][]const []const u8{ &.{ "--idle-in-transaction-timeout", "1500" }, &.{ "--idle-in-transaction-timeout", "0", "--transaction-timeout", "1500" } }) |args| {
        for ([_][]const []const u8{ &.{"GEODE_INLINE_RESULTS=0"}, &.{ "GEODE_INLINE_RESULTS=0", "GEODE_QUIC_COOPERATIVE_FIRST_STREAMS=0" } }) |env| {
            var dir = try test_scratch.ScratchDir.create("audit-pull-timeout");
            defer dir.remove();
            var server = try Server.startWith(a, dir.path(), args, env);
            defer server.kill(a);
            var c = try server.connect(a);
            defer c.deinit();
            var t = try server.connect(a);
            defer t.deinit();
            for (0..3) |_| try runs(&c, a, "FOR i IN range(1, 1000) CREATE (:K {x: 1})");
            try runs(&c, a, "CREATE (:P {x: 1})");
            // Values, and a scan that reads the store page by page.
            for ([_][]const u8{ "MATCH (n:K) RETURN n.x", "MATCH (n:K) RETURN n" }) |q| {
                var b = try t.begin(a);
                b.deinit(a);
                try runs(&t, a, "MATCH (n:P) SET n.x = 2");
                try t.writeMessage(.{ .execute = .{ .session_id = t.session_id, .query = q, .params = .empty } });
                var got = try nextPage(&t, a);
                if (std.mem.eql(u8, got, "no rows yet")) got = try pull(&t, a);
                try testing.expectEqualStrings("page", got);
                eventuallyRuns(&c, a, "MATCH (n:P) SET n.x = 3") catch |err| {
                    std.debug.print("{s}: {s}: the transaction stays open: {s}\n", .{ args[args.len - 2], q, @errorName(err) });
                    bad += 1;
                };
                for ([_][]const u8{ "25P02", "25P02" }) |want| {
                    const p = try pull(&t, a);
                    if (std.mem.eql(u8, want, p)) continue;
                    std.debug.print("{s}: {s}: a page after the timeout answers {s}\n", .{ args[args.len - 2], q, p });
                    bad += 1;
                }
                try testing.expect(try t.rollback(a));
                const after = try pull(&t, a);
                if (!std.mem.eql(u8, "02000", after)) {
                    std.debug.print("{s}: {s}: a page after the ROLLBACK answers {s}\n", .{ args[args.len - 2], q, after });
                    bad += 1;
                    // The rest, so that the next round starts afresh.
                    while (std.mem.eql(u8, try pull(&t, a), "page")) {}
                }
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), bad);
}

/// The write runs once the transaction it conflicts with has ended (10 s).
fn eventuallyRuns(c: *util.QuicProtoClient, a: std.mem.Allocator, query: []const u8) !void {
    for (0..100) |_| {
        var r = try c.executeAndCollect(a, query, util.emptyParams(), 100);
        defer r.deinit(a);
        const code = r.error_code orelse return;
        if (!std.mem.eql(u8, code, "40001")) return error.QueryFailed;
        try fsIo().sleep(.fromMilliseconds(100), .awake);
    }
    return error.StillConflicts;
}
