//! Audit 2026-12-22, access control, the security review of the first fixes,
//! against real `geode serve` processes:
//!
//!   I-1  a dropped tenant's bindings and sessions go with it, also after a
//!        restart, and are not there again when the name is.
//!   I-2  a session keeps no graph its user may not bind: after a REVOKE, or
//!        through a re-HELLO (QUIC, gRPC, LSP).
//!   I-3  a dropped user's grants go with it and its id is never used again
//!        (DROP USER and the offline `geode user delete`).
//!   I-4  a result being sent stops when the user loses access (QUIC, gRPC).
//!   M-1  audit targets and results are fields of their own.
//!   M-2  REMOVE_USER names the user; auth DDL a cluster refuses is audited.
//!   M-3  an unknown role is 22023 in ALTER USER and GRANT ROLE too.
//!   M-4  a refused HELLO on one stream leaves its siblings alone.
//!
//! CANARY: REQ=REQ-AUDIT-2026-12-22-ACCESS-REVIEW; FEATURE="AccessControl"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_access_review.zig; OWNER=security; UPDATED=2026-12-22
const std = @import("std");
const builtin = @import("builtin");
const geode_test_bin = @import("geode_test_bin");
const kit = @import("audit_access_harness.zig");

const gq = kit.gq;
const schema = kit.schema;
const util = kit.util;
const a = kit.a;
const pw = kit.pw;
const pw2 = kit.pw2;
const Tally = kit.Tally;
const Server = kit.Server;
const Lsp = kit.Lsp;
const io = kit.io;
const run = kit.run;
const status = kit.status;
const must = kit.must;
const quicAs = kit.quicAs;
const quicOn = kit.quicOn;
const quic = kit.quic;
const adminQuic = kit.adminQuic;
const rehello = kit.rehello;
const audited = kit.audited;

/// "ok" or "refused" for a QUIC HELLO.
fn hello(srv: *const Server, user: []const u8, password: []const u8, graph: ?[]const u8, tenant: ?[]const u8) ![]const u8 {
    var c = (try quicOn(srv, user, password, graph, tenant)) orelse return "refused";
    c.deinit();
    return "ok";
}

fn writeFile(srv: *const Server, name: []const u8, text: []const u8) !void {
    const path = try std.fs.path.join(a, &.{ srv.data_dir, "tenants", name });
    defer a.free(path);
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = path, .data = text });
}

test "I-1: a dropped tenant's bindings and sessions go with it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{});
    defer srv.deinit();
    var t = Tally{};
    {
        var admin = try adminQuic(&srv);
        defer admin.deinit();
        inline for (.{ "alice", "bob", "zoe" }) |u| try must(&admin, "CREATE USER " ++ u ++ " SET PASSWORD '" ++ pw ++ "' ROLE readwrite");

        // No tenant was ever created: any tenant a client names is served.
        var solo = try quic(&srv, "alice", pw, "solo");
        defer solo.deinit();
        t.owned("a tenant claimed on a server that never had one", try status(&solo, "MATCH (n) RETURN count(n)"), "ok");
        // A binding granted before the first tenant exists survives a restart.
        try must(&admin, "CALL geode.tenant.grant('alice', 'acme')");
    }
    try srv.stop();
    try srv.startAgain();
    {
        var admin = try adminQuic(&srv);
        defer admin.deinit();
        try must(&admin, "CALL geode.tenant.create('acme')");
        try must(&admin, "CALL geode.tenant.create('acme_eu', 'acme')");
        try must(&admin, "CALL geode.tenant.grant('bob', 'acme_eu')");
        t.owned("a grant for a tenant that is not registered", try status(&admin, "CALL geode.tenant.grant('bob', 'nosuch')"), "error:42704");

        var alice = try quic(&srv, "alice", pw, "acme");
        defer alice.deinit();
        var bob = try quic(&srv, "bob", pw, "acme_eu");
        defer bob.deinit();
        t.owned("alice in acme", try status(&alice, "CREATE (:T {k: 1})"), "ok");
        t.owned("bob in acme_eu", try status(&bob, "CREATE (:T {k: 2})"), "ok");

        try must(&admin, "CALL geode.tenant.drop('acme', true)");
        t.owned("alice after the drop of the only tenants", try status(&alice, "CREATE (:T {k: 3})"), "error:28000");
        t.owned("bob after the cascade", try status(&bob, "CREATE (:T {k: 4})"), "error:28000");
        t.owned("bindings left", try run(&admin, "CALL geode.tenant.grants()"), "none");
        // An administrator's session too: it needs no binding.
        var root = (try quicAs(&srv, util.defaultUsername(), util.defaultPassword(), null)).?;
        defer root.deinit();

        try must(&admin, "CALL geode.tenant.create('acme')");
        try must(&admin, "CALL geode.tenant.grant('zoe', 'acme')");
        var zoe = try quic(&srv, "zoe", pw, "acme");
        defer zoe.deinit();
        t.owned("the new acme starts empty", try run(&zoe, "MATCH (n:T) RETURN count(n)"), "0");
        try must(&zoe, "CREATE (:T {k: 5})");
        t.owned("alice's old session in the new acme", try status(&alice, "MATCH (n:T) RETURN n.k"), "error:28000");
        t.expect("alice's new session in the new acme", try hello(&srv, "alice", pw, null, "acme"), "refused");

        var in_acme = try quic(&srv, util.defaultUsername(), util.defaultPassword(), "acme");
        defer in_acme.deinit();
        t.owned("an administrator in acme", try status(&in_acme, "MATCH (n:T) RETURN n.k"), "ok");
        try must(&admin, "CALL geode.tenant.drop('acme', true)");
        t.owned("an administrator in the dropped acme", try status(&in_acme, "CREATE (:T {k: 6})"), "error:42501");
    }
    // The last tenant is dropped: still not a server that never had one.
    try srv.stop();
    try srv.startAgain();
    {
        var c = (try quicAs(&srv, "alice", pw, "acme"));
        if (c) |*alice| {
            defer alice.deinit();
            t.owned("a dropped tenant claimed after a restart", try status(alice, "CREATE (:T {k: 7})"), "error:42501");
        }
    }
    // Bindings an earlier version left for a tenant it had dropped.
    try srv.stop();
    try writeFile(&srv, "bindings.jsonl", "{\"username\":\"alice\",\"scope\":\"acme\"}\n{\"username\":\"bob\",\"scope\":\"*\"}\n");
    try srv.startAgain();
    {
        var admin = try adminQuic(&srv);
        defer admin.deinit();
        try must(&admin, "CALL geode.tenant.create('acme')");
        t.expect("a binding left by an earlier version", try hello(&srv, "alice", pw, null, "acme"), "refused");
        t.expect("a binding to any tenant is kept", try hello(&srv, "bob", pw, null, "acme"), "ok");
    }
    try t.done();
}

test "I-2: a session keeps no graph its user may not bind" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{});
    defer srv.deinit();
    var t = Tally{};
    var admin = try adminQuic(&srv);
    defer admin.deinit();
    try must(&admin, "CREATE GRAPH g2");
    {
        var on_g2 = (try quicOn(&srv, util.defaultUsername(), util.defaultPassword(), "g2", null)).?;
        defer on_g2.deinit();
        try must(&on_g2, "FOR x IN range(1, 3000) CREATE (:OnG2 {k: x})");
    }
    try must(&admin, "CREATE (:OnDefault {k: 1})");
    // A readonly user binds g2 only by a grant.
    try must(&admin, "CREATE USER gina SET PASSWORD '" ++ pw ++ "' ROLE readonly");
    try must(&admin, "GRANT READ ON GRAPH g2 TO gina");
    try must(&admin, "GRANT WRITE ON GRAPH g2 TO gina");

    const one = "MATCH (n:OnG2 {k: 1}) RETURN n.k";
    const default_one = "MATCH (n:OnDefault) RETURN n.k";
    var live = (try quicOn(&srv, "gina", pw, "g2", null)).?;
    defer live.deinit();
    var moved = try quic(&srv, "gina", pw, null);
    defer moved.deinit();
    try must(&moved, "USE GRAPH g2");
    var again = (try quicOn(&srv, "gina", pw, "g2", null)).?;
    defer again.deinit();
    var g = try kit.grpcOn(&srv, "gina", pw, "g2");
    defer if (g) |*c| c.deinit();
    var lsp = (try Lsp.openOn(srv.lsp_port, "gina", pw, null, "g2")).?;
    defer lsp.close();

    t.owned("gina reads g2", try run(&live, one), "1");
    t.owned("gina writes g2", try status(&live, "CREATE (:ByGina {k: 1})"), "ok");
    t.owned("gina moved to g2", try run(&moved, one), "1");
    if (g) |*c| t.owned("gina reads g2 on gRPC", try run(c, one), "1");
    t.expect("the LSP offers g2's labels", if (try lsp.offers(2, "MATCH (n:", "OnG2")) "yes" else "no", "yes");
    // A re-HELLO of the same user that names no graph stays on g2.
    t.expect("re-HELLO", if (try rehello(&again, "gina", pw, null, null)) "ok" else "refused", "ok");
    t.owned("the graph is kept", try run(&again, one), "1");

    try must(&admin, "REVOKE READ ON GRAPH g2 FROM gina");
    try must(&admin, "REVOKE WRITE ON GRAPH g2 FROM gina");
    t.owned("a new HELLO on g2", try a.dupe(u8, try hello(&srv, "gina", pw, "g2", null)), "refused");
    t.owned("QUIC: a read after the revoke", try status(&live, one), "error:42501");
    t.owned("QUIC: a write after the revoke", try status(&live, "CREATE (:ByGina {k: 2})"), "error:42501");
    t.owned("QUIC: db.labels after the revoke", try status(&live, "CALL db.labels() YIELD label"), "error:42501");
    t.owned("QUIC: a read of the graph USE GRAPH chose", try status(&moved, one), "error:42501");
    t.owned("QUIC: the session may go to another graph", try status(&moved, "USE GRAPH default"), "ok");
    t.owned("QUIC: and reads it", try run(&moved, default_one), "1");
    if (g) |*c| {
        t.owned("gRPC: a read after the revoke", try status(c, one), "error:42501");
        t.owned("gRPC: a write after the revoke", try status(c, "CREATE (:ByGina {k: 3})"), "error:42501");
    }
    t.expect("the LSP after the revoke", if (try lsp.offers(3, "MATCH (n:", "OnG2")) "yes" else "no", "no");
    t.expect("re-HELLO after the revoke", if (try rehello(&again, "gina", pw, null, null)) "ok" else "refused", "ok");
    t.owned("re-HELLO falls back to the default graph", try run(&again, default_one), "1");

    try must(&admin, "GRANT READ ON GRAPH g2 TO gina");
    t.owned("QUIC: a read after a new grant", try run(&live, one), "1");
    if (g) |*c| t.owned("gRPC: a read after a new grant", try run(c, one), "1");

    // The same name, another account: it starts where every session does.
    try must(&admin, "DROP USER gina");
    try must(&admin, "CREATE USER gina SET PASSWORD '" ++ pw ++ "' ROLE readonly");
    t.expect("a new gina holds no grant", try hello(&srv, "gina", pw, "g2", null), "refused");
    try must(&admin, "GRANT READ ON GRAPH g2 TO gina");
    t.expect("re-HELLO of the new gina", if (try rehello(&live, "gina", pw, null, null)) "ok" else "refused", "ok");
    t.owned("the new gina is on the default graph", try run(&live, default_one), "1");
    try t.done();
}

/// "rows", or "error:<SQLSTATE>", for a query's schema and first PULL.
fn firstPage(c: *util.QuicProtoClient, query: []const u8) ![]u8 {
    try c.writeMessage(.{ .execute = .{ .query = query, .session_id = c.session_id, .params = util.emptyParams() } });
    const first = try answer(c);
    if (first != .schema) return error.UnexpectedReply;
    return pull(c);
}

fn pull(c: *util.QuicProtoClient) ![]u8 {
    try c.writeMessage(.{ .pull = .{ .page_size = 50 } });
    return switch (try answer(c)) {
        .rows => a.dupe(u8, "rows"),
        .code => |code| std.fmt.allocPrint(a, "error:{s}", .{code}),
        .schema => error.UnexpectedReply,
    };
}

const Answer = union(enum) { schema, rows: struct { n: usize, final: bool }, code: [5]u8 };

fn answerOf(r: schema.ExecutionResponse) !Answer {
    const payload = r.payload orelse return error.UnexpectedReply;
    return switch (payload) {
        .schema => .schema,
        .page => |p| .{ .rows = .{ .n = p.rows.items.len, .final = p.final } },
        .@"error" => |e| .{ .code = if (e.code.len == 5) e.code[0..5].* else return error.UnexpectedReply },
        else => error.UnexpectedReply,
    };
}

/// The next answer to an EXECUTE or a PULL.
fn answer(c: *util.QuicProtoClient) !Answer {
    var pkt = try c.readPacketWait(a, .{ .while_server_alive_ms = 30_000 });
    defer pkt.deinit(a);
    return switch (pkt.quic orelse return error.UnexpectedReply) {
        .execute => |r| answerOf(r),
        .pull => |r| answerOf(r.response orelse return error.UnexpectedReply),
        else => error.UnexpectedReply,
    };
}

test "I-3: a dropped user's grants go with it, and no user id is used twice" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{});
    defer srv.deinit();
    var t = Tally{};
    {
        var admin = try adminQuic(&srv);
        defer admin.deinit();
        try must(&admin, "CREATE GRAPH g2");
        inline for (.{ "zz", "off" }) |u| {
            try must(&admin, "CREATE USER " ++ u ++ " SET PASSWORD '" ++ pw ++ "' ROLE readonly");
            try must(&admin, "GRANT READ ON GRAPH g2 TO " ++ u);
            try must(&admin, "CALL geode.tenant.grant('" ++ u ++ "', 'acme')");
        }
        // In the same process: the live grant goes too.
        try must(&admin, "CREATE USER live SET PASSWORD '" ++ pw ++ "' ROLE readonly");
        try must(&admin, "GRANT READ ON GRAPH g2 TO live");
        try must(&admin, "DROP USER live");
        try must(&admin, "CREATE USER live SET PASSWORD '" ++ pw ++ "' ROLE readonly");
        t.expect("a new user in the same process", try hello(&srv, "live", pw, "g2", null), "refused");
        try must(&admin, "DROP USER live");
    }
    // `off` is now the user with the highest id: it is deleted offline.
    try srv.stop();
    {
        var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
        defer threaded.deinit();
        const r = try std.process.run(a, threaded.io(), .{ .argv = &.{ geode_test_bin.geode_exe, "user", "delete", "off", "--data-dir", srv.data_dir } });
        defer a.free(r.stdout);
        defer a.free(r.stderr);
        if (r.term != .exited or r.term.exited != 0) {
            std.debug.print("geode user delete: {s}{s}\n", .{ r.stdout, r.stderr });
            return error.OfflineDeleteFailed;
        }
    }
    try srv.startAgain();
    {
        var admin = try adminQuic(&srv);
        defer admin.deinit();
        try must(&admin, "CREATE USER heir1 SET PASSWORD '" ++ pw ++ "' ROLE readonly");
        t.owned("the heir of `off`", try run(&admin, "SHOW GRANTS FOR heir1"), "none");
        t.expect("the heir of `off` on g2", try hello(&srv, "heir1", pw, "g2", null), "refused");
        t.owned("the tenant bindings of `off`", try run(&admin, "CALL geode.tenant.grants('off')"), "none");
        try must(&admin, "DROP USER heir1");
        try must(&admin, "DROP USER zz");
    }
    try srv.stop();
    try srv.startAgain();
    {
        var admin = try adminQuic(&srv);
        defer admin.deinit();
        inline for (.{ "heir2", "heir3" }) |u| {
            try must(&admin, "CREATE USER " ++ u ++ " SET PASSWORD '" ++ pw ++ "' ROLE readonly");
            t.owned(u, try run(&admin, "SHOW GRANTS FOR " ++ u), "none");
            t.expect(u ++ " on g2", try hello(&srv, u, pw, "g2", null), "refused");
        }
    }
    try t.done();
}

// ---------------------------------------------------------------------------
// I-4
// ---------------------------------------------------------------------------

const big_rows = 7_000;

/// How the rest of a pushed result ended, its first page having been read
/// before `change` ran: "<code>" with rows withheld, "all rows" when every
/// row came, "code after all rows".
fn pushed(admin: *util.QuicProtoClient, reader: anytype, query: []const u8, change: []const []const u8) ![]u8 {
    try reader.start(query);
    var rows: usize = 0;
    while (rows == 0) switch (try reader.next()) {
        .schema => {},
        .rows => |r| rows += r.n,
        .code => |code| return std.fmt.allocPrint(a, "{s} at once", .{code}),
    };
    for (change) |stmt| try must(admin, stmt);
    while (true) switch (try reader.next()) {
        .schema => return error.UnexpectedReply,
        .rows => |r| {
            rows += r.n;
            if (r.final) return if (rows == big_rows) a.dupe(u8, "all rows") else std.fmt.allocPrint(a, "final after {d} rows", .{rows});
        },
        .code => |code| return if (rows < big_rows) a.dupe(u8, &code) else a.dupe(u8, "code after all rows"),
    };
}

const QuicReader = struct {
    c: *util.QuicProtoClient,

    fn start(self: *QuicReader, query: []const u8) !void {
        try self.c.writeMessage(.{ .execute = .{ .query = query, .session_id = self.c.session_id, .params = util.emptyParams() } });
    }

    fn next(self: *QuicReader) !Answer {
        return answer(self.c);
    }
};

const GrpcReader = struct {
    c: *util.GrpcProtoClient,
    sid: u31 = 0,

    fn start(self: *GrpcReader, query: []const u8) !void {
        // A small receive buffer: what the server cannot send, it has not
        // built yet.
        const size: c_int = 64 * 1024;
        _ = std.c.setsockopt(self.c.stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.RCVBUF, &size, @sizeOf(c_int));
        const bytes = try gq.encodeMessage(a, schema.ExecuteRequest{ .query = query, .session_id = self.c.session_id, .params = util.emptyParams() });
        defer a.free(bytes);
        self.sid = try self.c.stream_ids.take();
        try gq.sendRequest(a, self.c.stream, "/geode.GeodeService/Execute", bytes, self.sid);
    }

    fn next(self: *GrpcReader) !Answer {
        const bytes = (try gq.readResponseOn(a, self.c.stream, self.sid, .{})) orelse return error.EndOfStream;
        defer a.free(bytes);
        var reader: std.Io.Reader = .fixed(bytes);
        var resp = try @import("protobuf").decode(schema.ExecutionResponse, &reader, a);
        defer resp.deinit(a);
        return answerOf(resp);
    }
};

test "I-4: a result being sent stops when the user loses access" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{});
    defer srv.deinit();
    var t = Tally{};
    var admin = try adminQuic(&srv);
    defer admin.deinit();
    try must(&admin, "CREATE GRAPH big");
    var owner = (try quicOn(&srv, util.defaultUsername(), util.defaultPassword(), "big", null)).?;
    defer owner.deinit();
    // About 14 MB, more than the connections buffer.
    const text = "x" ** 2_000;
    for (0..big_rows / 500) |i| {
        const q = try std.fmt.allocPrint(a, "FOR x IN range({d}, {d}) CREATE (:T {{k: x, s: '{s}'}})", .{ i * 500, i * 500 + 500, text });
        defer a.free(q);
        try must(&owner, q);
    }
    t.owned("the nodes", try run(&owner, "MATCH (n:T) RETURN count(n)"), std.fmt.comptimePrint("{d}", .{big_rows}));
    const scan = "MATCH (n:T) RETURN n.s";
    const sorted = "MATCH (n:T) RETURN n.s, n.k ORDER BY n.k";

    inline for (.{ .{ "scan", scan }, .{ "sorted", sorted } }) |case| {
        inline for (.{
            .{ "DROP USER", "DROP USER rita", "28000" },
            .{ "REVOKE", "REVOKE READ ON GRAPH big FROM rita", "42501" },
        }) |end| {
            const what = case[0] ++ ", " ++ end[0];
            {
                try must(&admin, "CREATE USER rita SET PASSWORD '" ++ pw ++ "' ROLE readonly");
                try must(&admin, "GRANT READ ON GRAPH big TO rita");
                var c = (try quicOn(&srv, "rita", pw, "big", null)).?;
                defer c.deinit();
                var reader = QuicReader{ .c = &c };
                t.owned("QUIC " ++ what, try pushed(&admin, &reader, case[1], &.{end[1]}), end[2]);
                if (comptime std.mem.eql(u8, end[0], "REVOKE")) try must(&admin, "DROP USER rita");
            }
            if (util.grpc_plaintext_served) {
                try must(&admin, "CREATE USER rita SET PASSWORD '" ++ pw ++ "' ROLE readonly");
                try must(&admin, "GRANT READ ON GRAPH big TO rita");
                var c = (try kit.grpcOn(&srv, "rita", pw, "big")).?;
                defer c.deinit();
                var reader = GrpcReader{ .c = &c };
                t.owned("gRPC " ++ what, try pushed(&admin, &reader, case[1], &.{end[1]}), end[2]);
                if (comptime std.mem.eql(u8, end[0], "REVOKE")) try must(&admin, "DROP USER rita");
            }
        }
    }

    // The transaction the result was read in is rolled back.
    try must(&admin, "CREATE USER wes SET PASSWORD '" ++ pw ++ "' ROLE readwrite");
    {
        var c = (try quicOn(&srv, "wes", pw, "big", null)).?;
        defer c.deinit();
        var b = try c.begin(a);
        defer b.deinit(a);
        try must(&c, "CREATE (:ByWes {k: 1})");
        var reader = QuicReader{ .c = &c };
        t.owned("in a transaction", try pushed(&admin, &reader, sorted, &.{"DROP USER wes"}), "28000");
        t.owned("the transaction's write", try run(&owner, "MATCH (n:ByWes) RETURN count(n)"), "0");
        t.owned("the session after it", try status(&c, "RETURN 1"), "error:28000");
    }
    // Another user's change does not stop a result.
    try must(&admin, "CREATE USER rita SET PASSWORD '" ++ pw ++ "' ROLE readwrite");
    {
        var c = (try quicOn(&srv, "rita", pw, "big", null)).?;
        defer c.deinit();
        var reader = QuicReader{ .c = &c };
        t.owned("another user's change", try pushed(&admin, &reader, scan, &.{ "CREATE USER other SET PASSWORD '" ++ pw ++ "' ROLE readonly", "DROP USER other" }), "all rows");
    }
    try t.done();
}

test "I-4: a result fetched with PULL stops when the user loses access" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{ .env = &.{"GEODE_INLINE_RESULTS=false"} });
    defer srv.deinit();
    var t = Tally{};
    var admin = try adminQuic(&srv);
    defer admin.deinit();
    try must(&admin, "CREATE GRAPH g2");
    {
        var on_g2 = (try quicOn(&srv, util.defaultUsername(), util.defaultPassword(), "g2", null)).?;
        defer on_g2.deinit();
        try must(&on_g2, "FOR x IN range(1, 3000) CREATE (:OnG2 {k: x})");
    }
    inline for (.{ .{ "REVOKE READ ON GRAPH g2 FROM rita", "error:42501" }, .{ "DROP USER rita", "error:28000" } }) |end| {
        try must(&admin, "CREATE USER rita SET PASSWORD '" ++ pw ++ "' ROLE readonly");
        try must(&admin, "GRANT READ ON GRAPH g2 TO rita");
        var c = (try quicOn(&srv, "rita", pw, "g2", null)).?;
        defer c.deinit();
        t.owned("the first page", try firstPage(&c, "MATCH (n:OnG2) RETURN n.k"), "rows");
        try must(&admin, end[0]);
        t.owned("the next page after " ++ end[0], try pull(&c), end[1]);
        if (comptime std.mem.startsWith(u8, end[0], "REVOKE")) try must(&admin, "DROP USER rita");
    }
    try t.done();
}

test "M-1, M-2, M-3: audit fields, removed users and unknown roles" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{});
    defer srv.deinit();
    var t = Tally{};
    var admin = try adminQuic(&srv);
    defer admin.deinit();
    try must(&admin, "CREATE USER sam SET PASSWORD '" ++ pw ++ "' ROLE readonly");

    // M-3
    t.owned("ALTER USER SET ROLE of an unknown role", try status(&admin, "ALTER USER sam SET ROLE raedonly"), "error:22023");
    t.owned("GRANT ROLE of an unknown role", try status(&admin, "GRANT ROLE raedonly TO sam"), "error:22023");

    // M-1: a user name that looks like the audit text.
    const forged = "eve target=geode target_id=1 result=success";
    try must(&admin, "CALL geode.auth.user_create('" ++ forged ++ "', '" ++ pw ++ "', '', 'readonly')");
    try must(&admin, "CALL geode.auth.user_delete('" ++ forged ++ "')");
    try must(&admin, "GRANT READ ON GRAPH g TO sam");
    try must(&admin, "DROP USER sam");

    const Want = struct { []const u8, []const []const u8 };
    for ([_]Want{
        .{ "M-1: the target of a removal", &.{ "\"action\":\"REMOVE_USER\"", "\"target\":\"" ++ forged ++ "\"" } },
        .{ "M-1: a refused role change", &.{ "geode.auth.user_assign_role", "\"target_user\":\"sam\"", "\"role\":\"raedonly\"", "\"error\":\"UnknownRole\"" } },
        .{ "M-1: a grant", &.{ "geode.auth.grant", "\"target_user\":\"sam\"", "\"permission\":\"READ\"", "\"resource\":\"g\"" } },
        .{ "M-2: a removed user is named", &.{ "\"action\":\"REMOVE_USER\"", "\"target\":\"sam\"" } },
    }) |w| t.expect(w[0], if (try audited(&srv, w[1])) "recorded" else "missing", "recorded");
    t.expect("M-1: no target in free text", if (try audited(&srv, &.{"\"details\":\"target="})) "found" else "none", "none");
    try t.done();
}

test "M-2: auth and policy DDL a cluster refuses is audited" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // A member whose peer is not there: it has no leader, so it changes nothing.
    var port_buf: [32]u8 = undefined;
    const port = try std.fmt.bufPrint(&port_buf, "GEODE_CLUSTER_PORT={d}", .{try @import("test_ports.zig").freeUdpPortExcept(&.{})});
    const port_arg = port["GEODE_CLUSTER_PORT=".len..];
    var peers_buf: [128]u8 = undefined;
    const peers = try std.fmt.bufPrint(&peers_buf, "GEODE_PEERS=127.0.0.96:{0s},127.0.0.97:{0s},127.0.0.98:{0s}", .{port_arg});
    var srv = try Server.start(.{
        .env = &.{ "GEODE_CLUSTER_TOKEN=audit-access-review-cluster-token-1222", "GEODE_NODE_ID=1", port, peers, "GEODE_CLUSTER_LISTEN_ADDRESS=127.0.0.96" },
        .args = &.{ "--cluster-port", port_arg, "--peers", peers["GEODE_PEERS=".len..] },
    });
    defer srv.deinit();
    var t = Tally{};
    var admin = try adminQuic(&srv);
    defer admin.deinit();
    const Case = struct { []const u8, []const []const u8 };
    for ([_]Case{
        .{ "CREATE USER sue SET PASSWORD '" ++ pw ++ "' ROLE readonly", &.{ "geode.auth.user_create", "\"target_user\":\"sue\"", "\"error\":\"ClusterNotLeader\"" } },
        .{ "ALTER USER sue SET ROLE admin", &.{ "geode.auth.user_assign_role", "\"target_user\":\"sue\"", "ClusterNotLeader" } },
        .{ "DROP USER sue", &.{ "geode.auth.user_delete", "\"target_user\":\"sue\"", "ClusterNotLeader" } },
        .{ "CREATE ROLE auditors", &.{ "geode.auth.role_create", "auditors", "ClusterNotLeader" } },
        .{ "GRANT READ ON GRAPH g TO sue", &.{ "geode.auth.grant", "\"target_user\":\"sue\"", "ClusterNotLeader" } },
        .{ "REVOKE READ ON GRAPH g FROM sue", &.{ "geode.auth.revoke", "\"target_user\":\"sue\"", "ClusterNotLeader" } },
        .{ "CREATE POLICY p1 ON GRAPH * FOR READ", &.{ "POLICY", "p1", "ClusterNotLeader" } },
        .{ "DROP POLICY p2", &.{ "POLICY", "p2", "ClusterNotLeader" } },
    }) |case| {
        const got = try status(&admin, case[0]);
        defer a.free(got);
        t.expect(case[0], if (std.mem.startsWith(u8, got, "error:")) "refused" else got, "refused");
        t.expect(case[0], if (try audited(&srv, case[1])) "recorded" else "missing", "recorded");
    }
    try t.done();
}

test "M-4: a refused HELLO on one stream leaves its siblings alone" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{});
    defer srv.deinit();
    var t = Tally{};
    var admin = try adminQuic(&srv);
    defer admin.deinit();
    try must(&admin, "CREATE GRAPH g2");
    try must(&admin, "CREATE USER sam SET PASSWORD '" ++ pw ++ "' ROLE readwrite");
    var first = (try quicOn(&srv, "sam", pw, "g2", null)).?;
    defer first.deinit();

    var s1 = try sibling(&first);
    defer release(&s1);
    t.owned("a sibling inherits the login", try status(&s1, "RETURN 1"), "ok");
    var s2 = try sibling(&first);
    defer release(&s2);
    t.expect("a wrong password", if (try rehello(&s2, "sam", pw2, null, null)) "ok" else "refused", "refused");
    t.owned("the stream it was sent on", try status(&s2, "RETURN 1"), "error:28000");
    var s3 = try sibling(&first);
    defer release(&s3);
    t.owned("the next sibling", try status(&s3, "RETURN 1"), "ok");
    t.owned("the first stream", try status(&first, "RETURN 1"), "ok");

    // What the siblings inherit does not outlive the user.
    try must(&admin, "DROP USER sam");
    t.owned("the first stream after DROP USER", try status(&first, "RETURN 1"), "error:28000");
    var s4 = try sibling(&first);
    defer release(&s4);
    t.owned("a new sibling after DROP USER", try status(&s4, "RETURN 1"), "error:28000");
    try must(&admin, "CREATE USER sam SET PASSWORD '" ++ pw2 ++ "' ROLE admin");
    var s5 = try sibling(&first);
    defer release(&s5);
    t.owned("a new sibling after the name is made again", try status(&s5, "RETURN 1"), "error:28000");
    try t.done();
}

/// Another stream of `c`'s connection, with no HELLO of its own.
fn sibling(c: *util.QuicProtoClient) !util.QuicProtoClient {
    return .{ .allocator = a, .client = c.client, .stream = try c.client.openStream(true), .session_id = try a.dupe(u8, "inherited") };
}

fn release(c: *util.QuicProtoClient) void {
    c.stream.deinit();
    if (c.session_id.len > 0) a.free(c.session_id);
}
