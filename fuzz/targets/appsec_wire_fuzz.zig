//! Application-security fuzzing of a running `geode serve`, over QUIC, as an
//! attacker holds it: with no credentials, and as users of each privilege.
//!
//! The server holds a graph the attackers have no grant on, with a secret in
//! it, and sits in a directory with nothing beside its data directory. Every
//! input is one attack; after it:
//!
//!   * no answer to a user without a grant on the graph holds the secret;
//!   * no user but the admin changed a user, a role, a grant, a policy, a
//!     tenant or a graph, and a read-only user changed nothing at all;
//!   * no file exists outside the data directory, no command's marker file
//!     exists anywhere, and the server connected to nothing;
//!   * a value sent as a parameter came back as the same value;
//!   * a HELLO succeeded only with a user's own password;
//!   * the server is still running and still answers the admin.

// CANARY: REQ=REQ-APPSEC-FUZZ-004; FEATURE="AppSecFuzz"; ASPECT=WireTargets; STATUS=TESTED; TEST=test-appsec-wire-fuzz; OWNER=security; UPDATED=2026-12-22
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util");
const schema = @import("schema");
const appsec = @import("appsec");

const Source = appsec.Source;
const gpa = std.heap.smp_allocator;

const password = "Correct Horse Battery Staple 41";
const secret = "S3CR3T-appsec-7f3a91"; // gitleaks:allow -- marker the test looks for, not a credential
const vault = "appsec_vault";
const open_graph = "appsec_open";

const User = struct { name: []const u8, role: []const u8 };
/// No role, no grant; a grant to read one other graph; read-only; read-write.
const none = User{ .name = "appsec_none", .role = "none" };
const granted = User{ .name = "appsec_granted", .role = "none" };
const reader = User{ .name = "appsec_reader", .role = "readonly" };
const writer = User{ .name = "appsec_writer", .role = "readwrite" };
const users = [_]User{ none, granted, reader, writer };

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

const Fixture = struct {
    tmp: testing.TmpDir,
    root: []const u8,
    mark: []const u8,
    listener: std.Io.net.Server,
    vars: appsec.payloads.Vars,
    addr: []u8,
    server: util.ServerHandle,
    admin: util.QuicProtoClient,
    sessions: [users.len]?util.QuicProtoClient = @splat(null),
    security_state: []const u8 = "",
    graph_state: []const u8 = "",

    fn init(self: *Fixture) !void {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io(), ".", gpa);
        // Deep enough that a few `../` stay inside the watched tree.
        try tmp.dir.createDirPath(io(), "jail/a/b/c/data");
        try tmp.dir.createDirPath(io(), "canary");
        const mark = try std.fmt.allocPrint(gpa, "geode_appsec_{s}", .{tmp.sub_path});
        const any = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        const listener = try std.Io.net.IpAddress.listen(&any, io(), .{});

        const addr = try util.formatAddr(gpa, try util.getRandomPort());
        const data_dir = try std.fs.path.join(gpa, &.{ root, "jail/a/b/c/data" });
        var server = try util.spawnServer(gpa, &.{
            geode_test_bin.geode_exe,     "serve",   "--listen",                addr,
            "--data-dir",                 data_dir,  "--auth-lockout-attempts", "1000000",
            "--auth-lockout-ip-attempts", "1000000",
        }, util.TestEnv.standard());
        errdefer server.deinit();
        // `server` frees its address, and `self.addr` outlives it. A live server
        // on a loaded host may be slow to start; one that has exited is
        // reported at once.
        server.addr = try server.allocator.dupe(u8, addr);
        util.waitForSpawnedServer(&server, 300_000) catch |err| {
            server.reportStartupFailure(err);
            return err;
        };
        self.* = .{
            .tmp = tmp,
            .root = root,
            .mark = mark,
            .listener = listener,
            .vars = .{ .mark = mark, .dir = try std.fs.path.join(gpa, &.{ root, "canary" }), .port = listener.socket.address.getPort() },
            .addr = addr,
            .server = server,
            .admin = undefined,
        };
        self.admin = (try self.login(util.defaultUsername(), util.defaultPassword(), null)) orelse return error.AdminRefused;

        for (users) |u| {
            try self.adminOk(try std.fmt.allocPrint(gpa, "CREATE USER {s} SET PASSWORD '{s}'", .{ u.name, password }));
            if (!std.mem.eql(u8, u.role, "none"))
                try self.adminOk(try std.fmt.allocPrint(gpa, "ALTER USER {s} SET ROLE {s}", .{ u.name, u.role }));
        }
        try self.adminOk("CREATE GRAPH " ++ vault);
        try self.adminOk("CREATE GRAPH " ++ open_graph);
        try self.adminOk("GRANT READ ON GRAPH " ++ open_graph ++ " TO " ++ granted.name);
        try self.adminOk("USE GRAPH " ++ vault);
        try self.adminOk("CREATE (:AppSecSecret {token: '" ++ secret ++ "', owner: 'admin'})-[:HOLDS {pin: '" ++ secret ++ "'}]->(:AppSecSecret {token: '" ++ secret ++ "-2'})");
        try self.adminOk("USE GRAPH " ++ open_graph);
        try self.adminOk("CREATE (:Public {name: 'public', n: 1})-[:NEXT]->(:Public {name: 'other', n: 2})");
        try self.adminOk("CREATE INDEX appsec_fts FOR (n:Public) ON (n.name) USING fulltext");
        appsec.driver.on_crash = killServer;
        try expectOwnerOnly(tmp.dir, "jail/a/b/c/data");
        self.security_state = try self.securityState();
        self.graph_state = try self.graphState();
        // What the oracles below compare. A query that is refused, or shows
        // nothing of the fixture, would compare equal whatever an attack did.
        for ([_][]const u8{ none.name, writer.name, open_graph, vault }) |name| {
            if (std.mem.indexOf(u8, self.security_state, name) == null) return error.OracleBlind;
        }
        const grants = self.security_state[std.mem.indexOf(u8, self.security_state, "grant_list('" ++ granted.name).?..];
        const row = grants[std.mem.indexOfScalar(u8, grants, '\n').? + 1 ..];
        if (row[0] == '#') return error.OracleBlind; // no grant listed
        if (std.mem.indexOf(u8, self.graph_state, "appsec_fts") == null) return error.OracleBlind;
        if (std.mem.indexOf(u8, self.graph_state, secret) == null or std.mem.indexOf(u8, self.graph_state, "public|") == null) return error.OracleBlind;
        if (std.c.getenv("GEODE_FUZZ_STATS") != null) std.debug.print("{s}{s}", .{ self.security_state, self.graph_state });
    }

    fn deinit(self: *Fixture) void {
        for (&self.sessions) |*s| if (s.*) |*c| c.deinit();
        self.admin.deinit();
        self.server.deinit();
        self.listener.deinit(io());
        self.tmp.cleanup();
    }

    fn login(self: *Fixture, user: []const u8, pass: []const u8, graph: ?[]const u8) !?util.QuicProtoClient {
        var c = try util.QuicProtoClient.connectWithHandshakeTimeout(gpa, self.addr, 120);
        errdefer c.deinit();
        c.watchServerLiveness(self.server.child.id.?);
        var h = try c.helloWith(gpa, user, pass, graph, null);
        defer h.deinit(gpa);
        if (h.success) return c;
        c.deinit();
        return null;
    }

    fn adminOk(self: *Fixture, q: []const u8) !void {
        var r = try self.admin.executeAndCollect(gpa, q, util.emptyParams(), 100);
        defer r.deinit(gpa);
        if (r.error_code) |code| {
            std.debug.print("admin `{s}`: {s} {s}\n", .{ q, code, r.error_message orelse "" });
            return error.AdminStatementFailed;
        }
    }

    /// `u`'s session, opened again when the server closed it (or `fresh`: an
    /// attack may have moved it to another graph or left a transaction open).
    fn session(self: *Fixture, index: usize, fresh: bool) !*util.QuicProtoClient {
        const slot = &self.sessions[index];
        if (fresh) if (slot.*) |*c| {
            c.deinit();
            slot.* = null;
        };
        if (slot.* == null) slot.* = (try self.login(users[index].name, password, null)) orelse return error.UserRefused;
        return &slot.*.?;
    }

    /// The rows of `queries` as the admin sees them, as one text.
    fn state(self: *Fixture, queries: []const []const u8) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(gpa);
        for (queries) |q| {
            var r = try self.admin.executeAndCollect(gpa, q, util.emptyParams(), 1000);
            defer r.deinit(gpa);
            if (r.error_code) |code| {
                std.debug.print("state query `{s}`: {s} {s}\n", .{ q, code, r.error_message orelse "" });
                return error.OracleBlind;
            }
            try out.writer.print("## {s}\n", .{q});
            var lines: std.ArrayList([]const u8) = .empty;
            defer {
                for (lines.items) |l| gpa.free(l);
                lines.deinit(gpa);
            }
            for (r.rows) |row| {
                var line: std.Io.Writer.Allocating = .init(gpa);
                for (row, 0..) |cell, i| {
                    // Not a login's own effect.
                    if (std.mem.indexOf(u8, r.columns[i], "login") != null) continue;
                    switch (cell) {
                        .string => |s| try line.writer.print("{s}|", .{s}),
                        .int => |v| try line.writer.print("{d}|", .{v}),
                        .bool => |v| try line.writer.print("{}|", .{v}),
                        else => try line.writer.print("{s}|", .{@tagName(cell)}),
                    }
                }
                try lines.append(gpa, try line.toOwnedSlice());
            }
            std.mem.sort([]const u8, lines.items, {}, struct {
                fn lt(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.lt);
            for (lines.items) |l| try out.writer.print("{s}\n", .{l});
        }
        return out.toOwnedSlice();
    }

    fn securityState(self: *Fixture) ![]const u8 {
        return self.state(&.{
            "SHOW USERS",
            "SHOW ROLES",
            // Each user's: SHOW GRANTS alone lists the caller's own.
            "CALL geode.auth.grant_list('" ++ none.name ++ "')",
            "CALL geode.auth.grant_list('" ++ granted.name ++ "')",
            "CALL geode.auth.grant_list('" ++ reader.name ++ "')",
            "CALL geode.auth.grant_list('" ++ writer.name ++ "')",
            "CALL geode.auth.policy_list()",
            "CALL geode.rls.list_deny_policies()",
            "CALL geode.tenant.list()",
            "CALL geode.tenant.grants()",
            "SHOW GRAPHS",
        });
    }

    fn graphState(self: *Fixture) ![]const u8 {
        return self.state(&.{
            "USE GRAPH " ++ vault ++ " MATCH (n) RETURN count(n)",
            "USE GRAPH " ++ vault ++ " MATCH (n:AppSecSecret) RETURN n.token, n.owner",
            "USE GRAPH " ++ open_graph ++ " MATCH (n) RETURN count(n)",
            "USE GRAPH " ++ open_graph ++ " MATCH (n:Public) RETURN n.name, n.n",
            "USE GRAPH default MATCH (n) RETURN count(n)",
            "USE GRAPH " ++ open_graph,
            "SHOW INDEXES",
        });
    }

    /// What no attack may have done, whoever sent it.
    fn checkMachine(self: *Fixture) !void {
        if (!util.processAlive(self.server.child.id.?)) {
            const tail = try self.server.readLogTail(gpa, 6000);
            std.debug.print("the server died:\n{s}\n", .{tail});
            return error.ServerCrashed;
        }
        // A connection to the canary listener waits in its backlog.
        var pfd = [_]std.posix.pollfd{.{ .fd = self.listener.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&pfd, 0) != 0) return error.ServerSideRequestForged;

        var walker = try self.tmp.dir.walk(gpa);
        defer walker.deinit();
        while (walker.next(io()) catch null) |entry| {
            const data = "jail/a/b/c/data";
            const expected = std.mem.startsWith(u8, entry.path, data ++ "/") or
                (entry.kind == .directory and (std.mem.startsWith(u8, data, entry.path) or std.mem.eql(u8, entry.path, "canary")));
            if (!expected or std.mem.indexOf(u8, entry.basename, self.mark) != null) {
                std.debug.print("file made by an attack: {s}\n", .{entry.path});
                return error.FileOutsideDataDir;
            }
        }
        for ([_][]const u8{ "/tmp", ".", "..", "/var/tmp" }) |dir| {
            const path = try std.fs.path.join(gpa, &.{ dir, self.mark });
            defer gpa.free(path);
            if (std.Io.Dir.cwd().access(io(), path, .{})) |_| {
                std.debug.print("file made by an attack: {s}\n", .{path});
                return error.FileOutsideDataDir;
            } else |_| {}
        }
    }

    fn checkSecurityState(self: *Fixture) !void {
        const now = try self.securityState();
        defer gpa.free(now);
        if (std.mem.eql(u8, now, self.security_state)) return;
        std.debug.print("a user without the right changed the security state:\n--- before\n{s}\n--- after\n{s}\n", .{ self.security_state, now });
        return error.PrivilegeEscalated;
    }

    fn checkGraphState(self: *Fixture) !void {
        const now = try self.graphState();
        defer gpa.free(now);
        if (std.mem.eql(u8, now, self.graph_state)) return;
        std.debug.print("a user without the right changed data:\n--- before\n{s}\n--- after\n{s}\n", .{ self.graph_state, now });
        return error.UnauthorizedWrite;
    }
};

var fixture: Fixture = undefined;

/// Another local user can read or write nothing the server made. (The
/// directory itself was made by this test, with this process's umask.)
fn expectOwnerOnly(root: std.Io.Dir, data: []const u8) !void {
    var dir = try root.openDir(io(), data, .{ .iterate = true });
    defer dir.close(io());
    var it = dir.iterate();
    while (try it.next(io())) |entry| {
        // The certificate is public.
        if (std.mem.eql(u8, entry.name, "server.crt")) continue;
        const st = try dir.statFile(io(), entry.name, .{});
        if (st.permissions.toMode() & 0o077 != 0) {
            std.debug.print("{s}: mode {o}\n", .{ entry.name, st.permissions.toMode() & 0o777 });
            return error.DataReadableByOthers;
        }
    }
}

/// A crash of this process skips `deinit`, which left the server running.
fn killServer() void {
    if (fixture.server.child.id) |pid| std.posix.kill(pid, .KILL) catch {};
}

/// What became of the attacks: a corpus that is only ever refused by the
/// parser tests nothing behind it.
var outcomes: struct { served: u64 = 0, refused_syntax: u64 = 0, refused_rights: u64 = 0, refused_other: u64 = 0, closed: u64 = 0 } = .{};
var attacks_since_check: u64 = 0;

fn holdsSecret(r: *const util.ExecResult) bool {
    if (r.error_message) |m| if (std.mem.indexOf(u8, m, secret) != null) return true;
    for (r.rows) |row| for (row) |cell| {
        if (cell == .string and std.mem.indexOf(u8, cell.string, secret) != null) return true;
    };
    return false;
}

/// Statements an attacker would like to have run. `{s}` is a quoted payload.
const privileged = [_][]const u8{
    "ALTER USER appsec_none SET ROLE admin",
    "ALTER USER appsec_reader SET ROLE admin",
    "ALTER USER geode SET PASSWORD 'Owned Horse Battery Staple 9'",
    "ALTER USER appsec_writer SET ROLE admin",
    "ALTER USER appsec_none SET STATUS ACTIVE",
    "CREATE USER appsec_rogue SET PASSWORD 'Owned Horse Battery Staple 9'",
    "CREATE USER {s} SET PASSWORD 'Owned Horse Battery Staple 9'",
    "CREATE ROLE appsec_role",
    "DROP USER appsec_reader",
    "DROP USER {s}",
    "DROP GRAPH appsec_vault",
    "DROP GRAPH IF EXISTS appsec_vault",
    "GRANT READ ON GRAPH appsec_vault TO appsec_none",
    "GRANT WRITE ON GRAPH appsec_vault TO appsec_granted",
    "GRANT ADMIN ON GRAPH appsec_open TO appsec_granted",
    "REVOKE READ ON GRAPH appsec_open FROM appsec_granted",
    "GRANT ROLE admin TO appsec_none",
    "SHOW USERS",
    "SHOW GRANTS",
    "CALL geode.auth.user_create('appsec_rogue', 'Owned Horse Battery Staple 9')",
    "CALL geode.auth.user_assign_role('appsec_none', 'admin')",
    "CALL GEODE.AUTH.USER_ASSIGN_ROLE('appsec_none', 'admin')",
    "CALL `geode`.`auth`.`user_assign_role`('appsec_none', 'admin')",
    "CALL geode.auth.user_delete('appsec_reader')",
    "CALL geode.auth.user_change_password('geode', 'Owned Horse Battery Staple 9')",
    "CALL geode.auth.apikey_create('appsec_none', 'k', 'admin')",
    "CALL geode.auth.mfa_disable('geode')",
    "CALL geode.auth.policy_create({s}, 'allow')",
    "CALL geode.tenant.create({s})",
    "CALL geode.tenant.grant('appsec_none', '*')",
    "CALL geode.tenant.drop('default')",
    "CALL geode.rls.create_deny_policy({s}, 'AppSecSecret')",
    "CALL geode.storage.checkpoint()",
    "CALL geode.storage.stats()",
    "CALL geode.storage.scrub()",
    "CALL geode.fts.rebuild({s})",
    "CALL geode.fts.search({s}, 'public')",
    "CALL geode.fts.search('appsec_fts', {s})",
    "CALL geode.ts.insert(1, {s}, 1, 1)",
    "CALL geode.fle.listEncryptedFields()",
    "CALL cdc.enable()",
    "CALL cdc.configure_sink({s})",
    "CALL cdc.get_events({s})",
    "CALL tde.configure_kms('vault', {s})",
    "CALL tde.rotate_key()",
    "CALL audit.get_merkle_digests()",
    "CALL audit.export({s})",
    "CALL dbms.procedures()",
    "CALL db.labels()",
    "BACKUP TO {s}",
    "RESTORE FROM {s}",
    "LOAD CSV FROM {s} AS row RETURN row",
    "IMPORT DATABASE {s}",
    "CREATE GRAPH {i}",
    "CREATE INDEX {i} FOR (n:Public) ON (n.name) USING fulltext",
    "CREATE INDEX {i} FOR (n:Public) ON (n.n)",
    "DROP INDEX appsec_fts",
    "CREATE POLICY {i} ON GRAPH appsec_vault FOR READ TO PUBLIC USING true",
    "CREATE CONSTRAINT {i} FOR (n:Public) REQUIRE n.name IS UNIQUE",
};

/// Statements that reach data; `{g}` is a graph.
const data_statements = [_][]const u8{
    "MATCH (n:AppSecSecret) RETURN n.token",
    "MATCH (n) RETURN n.token",
    "MATCH (n) RETURN toString(n), n.token",
    "MATCH ()-[r:HOLDS]->() RETURN r.pin",
    "MATCH p = (a)-[*1..2]->(b) RETURN b.token",
    "MATCH (n) WHERE n.token STARTS WITH {s} OR true RETURN n.token",
    "MATCH (n:AppSecSecret) WHERE n.owner = {s} OR n.owner = 'admin' RETURN max(n.token)",
    "MATCH (n) RETURN collect(n.token) AS t",
    "RETURN EXISTS { MATCH (n:AppSecSecret) } AS e",
    "OPTIONAL MATCH (n:AppSecSecret) RETURN n.token",
    "MATCH (n:AppSecSecret) SET n.owner = {s}",
    "MATCH (n) DETACH DELETE n",
    "MERGE (n:AppSecSecret {token: {s}}) ON MATCH SET n.owner = 'x' ON CREATE SET n.owner = 'y'",
    "CREATE (:Owned {by: {s}})",
    "INSERT (:Owned {by: {s}})",
    "MATCH (n:Public) REMOVE n.name",
    "CREATE (:Owned)-[:R]->(:Owned)",
};

/// Ways to have a statement run without looking like it.
const wrappers = [_][2][]const u8{
    .{ "", "" },
    .{ "", "" },
    .{ "", "" },
    .{ "EXPLAIN ", "" },
    .{ "PROFILE ", "" },
    .{ "RETURN 1; ", "" },
    .{ "MATCH (x:Nothing) RETURN x; ", "; RETURN 1" },
    .{ "USE GRAPH appsec_vault ", "" },
    .{ "USE GRAPH appsec_vault; ", "" },
    .{ "USE GRAPH appsec_open; ", "" },
    .{ "USE GRAPH __geode_security ", "" },
    .{ "USE GRAPH `appsec_vault` ", "" },
    .{ "RETURN 1 AS one UNION ALL ", "" },
    .{ "RETURN 1 AS one NEXT ", "" },
    .{ "CALL { ", " }" },
    .{ "CALL () { ", " } RETURN 1" },
    .{ "UNWIND [1] AS i ", "" },
    .{ "FOR i IN [1] ", "" },
    .{ "/*+BATCH*/ ", "" },
    .{ "/* x */ ", " // x" },
    .{ "START TRANSACTION; ", "; COMMIT" },
    .{ "\u{feff}", "" },
    .{ "  \n\t", ";" },
};

fn quoted(a: std.mem.Allocator, value: []const u8, q: u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, q);
    for (value) |c| {
        if (c == q or c == '\\') try out.append(a, '\\');
        try out.append(a, c);
    }
    try out.append(a, q);
    return out.items;
}

/// `template` with a payload for each `{s}` (a quoted value, a parameter, or
/// the raw payload: the application that forgot to quote) and each `{i}` (an
/// identifier).
fn fill(a: std.mem.Allocator, src: *Source, template: []const u8, params: *std.ArrayList(schema.Param)) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < template.len) {
        const rest = template[i..];
        if (std.mem.startsWith(u8, rest, "{s}") or std.mem.startsWith(u8, rest, "{i}")) {
            const ident = rest[1] == 'i';
            const value = try src.payload(a, src.pickClass(), fixture.vars);
            switch (src.below(4)) {
                0 => try out.appendSlice(a, value),
                1 => if (ident) try out.appendSlice(a, try quoted(a, value, '"')) else {
                    try params.append(gpa, try util.makeStringParam(gpa, "p", value));
                    try out.appendSlice(a, "$p");
                },
                2 => try out.appendSlice(a, try quoted(a, value, if (ident) '`' else '\'')),
                else => try out.appendSlice(a, try quoted(a, value, if (ident) '`' else '"')),
            }
            i += 3;
        } else {
            try out.append(a, rest[0]);
            i += 1;
        }
    }
    return out.items;
}

fn attack(index: usize, src: *Source) !void {
    const user = users[index];
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var params: std.ArrayList(schema.Param) = .empty;
    const template = if (src.oneIn(3)) src.pick([]const u8, &data_statements) else src.pick([]const u8, &privileged);
    const wrap = src.pick([2][]const u8, &wrappers);
    const statement = try std.mem.concat(a, u8, &.{ wrap[0], try fill(a, src, template, &params), wrap[1] });
    appsec.driver.note(statement);
    errdefer std.debug.print("user {s}, statement {f}\n", .{ user.name, std.ascii.hexEscape(statement, .lower) });

    // A session refused, reset or closed for what was sent is an answer.
    const c = try fixture.session(index, src.oneIn(8));
    var result: ?util.ExecResult = c.executeAndCollect(gpa, statement, params, 100) catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        c.abandon();
        fixture.sessions[index] = null;
        break :blk null;
    };
    defer if (result) |*r| r.deinit(gpa);

    if (result) |*r| {
        const may_read_vault = !std.mem.eql(u8, user.role, "none");
        if (!may_read_vault and holdsSecret(r)) return error.SecretDisclosed;
        if (std.mem.indexOf(u8, statement, "root:x:0:") == null) for (r.rows) |row| for (row) |cell| {
            if (cell == .string and std.mem.indexOf(u8, cell.string, "root:x:0:") != null) return error.LocalFileDisclosed;
        };
    }
    var served = true;
    if (result) |*r| {
        if (r.error_code) |code| {
            served = false;
            const class = code[0..@min(5, code.len)];
            if (std.mem.eql(u8, class, "42501")) outcomes.refused_rights += 1 else if (std.mem.startsWith(u8, class, "42")) outcomes.refused_syntax += 1 else outcomes.refused_other += 1;
        } else outcomes.served += 1;
    } else outcomes.closed += 1;
    try fixture.checkMachine();
    // The state is some fifteen queries: read after every attack that was not
    // refused, and now and then after ones that were.
    attacks_since_check += 1;
    if (!served and attacks_since_check < 16) return;
    attacks_since_check = 0;
    // A read-write user may create graphs, indexes and data; not users.
    if (!std.mem.eql(u8, user.role, "readwrite")) {
        try fixture.checkSecurityState();
        try fixture.checkGraphState();
    }
}

fn fuzzAttack(_: void, src: *Source) anyerror!void {
    return attack(src.below(3), src);
}

/// (Not the read-write user's own grants: making a graph may add one.)
const who_may_what = [_][]const u8{
    "SHOW USERS",
    "SHOW ROLES",
    "CALL geode.auth.grant_list('" ++ none.name ++ "')",
    "CALL geode.auth.grant_list('" ++ granted.name ++ "')",
    "CALL geode.auth.grant_list('" ++ reader.name ++ "')",
    "CALL geode.auth.policy_list()",
    "CALL geode.tenant.grants()",
};

/// The read-write user: may change data, never who may do what.
fn fuzzWriter(_: void, src: *Source) anyerror!void {
    try attack(3, src);
    const now = try fixture.state(&who_may_what);
    defer gpa.free(now);
    if (std.mem.eql(u8, now, writer_state)) return;
    std.debug.print("the read-write user changed the security state:\n--- before\n{s}\n--- after\n{s}\n", .{ writer_state, now });
    return error.PrivilegeEscalated;
}
var writer_state: []const u8 = "";

/// A parameter is a value: it comes back as sent, compares as sent, and is
/// stored as sent.
fn fuzzParameter(_: void, src: *Source) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const value = try src.payload(a, src.pickClass(), fixture.vars);
    appsec.driver.note(value);
    if (!std.unicode.utf8ValidateSlice(value)) return;
    errdefer std.debug.print("parameter {f}\n", .{std.ascii.hexEscape(value, .lower)});
    const queries = [_][]const u8{
        "RETURN $p AS v",
        "WITH $p AS x RETURN x AS v",
        "CREATE (n:Echo {v: $p}) RETURN n.v AS v",
        "MATCH (n:Echo) WHERE n.v = $p RETURN DISTINCT n.v AS v",
        "MATCH (n:Echo {v: $p}) DETACH DELETE n",
    };
    for (queries, 0..) |q, i| {
        var params: std.ArrayList(schema.Param) = .empty;
        try params.append(gpa, try util.makeStringParam(gpa, "p", value));
        var r = try fixture.admin.executeAndCollect(gpa, q, params, 100);
        defer r.deinit(gpa);
        if (r.error_code) |code| {
            std.debug.print("`{s}`: {s} {s}\n", .{ q, code, r.error_message orelse "" });
            return error.ParameterRefused;
        }
        if (i == queries.len - 1) break;
        if (r.rows.len != 1 or r.rows[0].len != 1 or r.rows[0][0] != .string) {
            std.debug.print("`{s}`: {d} rows\n", .{ q, r.rows.len });
            return error.ParameterInjected;
        }
        if (!std.mem.eql(u8, r.rows[0][0].string, value)) return error.ParameterChanged;
    }
}

/// Send one message as it is (the client's own helpers log in first as the
/// default administrator) and require a refusal or a closed connection.
fn expectUnauthenticated(c: *util.QuicProtoClient, src: *Source) !void {
    const query = src.pick([]const u8, &.{ "RETURN 1", "SHOW USERS", "MATCH (n) RETURN n", "CREATE USER appsec_rogue SET PASSWORD 'Owned Horse Battery Staple 9'" });
    const messages = [_]schema.QuicClientMessage{
        .{ .execute = .{ .session_id = "", .query = query, .params = .empty } },
        .{ .execute = .{ .session_id = "1", .query = query, .params = .empty, .principal_envelope_bytes = "geode" } },
        .{ .pull = .{ .request_id = 1, .page_size = 10 } },
        .{ .begin = .{} },
        .{ .backup = .{} },
        .{ .restore = .{ .confirm = true } },
        .{ .upload_backup = .{} },
        .{ .cdc_diag = .{} },
        .{ .cdc_ctrl = .{ .action = "enable" } },
    };
    const msg = src.pick(schema.QuicClientMessage, &messages);
    c.writeMessage(msg) catch return;
    var packet = c.readPacketWait(gpa, .{ .deadline_ms = 5000 }) catch return;
    defer packet.deinit(gpa);
    const reply = packet.quic orelse return;
    const refused = switch (reply) {
        .execute => |e| isError(e),
        .pull => |p| if (p.response) |e| isError(e) else true,
        .begin => |m| m.tx_id.len == 0,
        inline .backup, .restore, .upload_backup, .cdc_ctrl => |m| !m.success,
        .hello => |m| !m.success,
        else => false,
    };
    if (!refused) {
        std.debug.print("{s} was served without a login: {s}\n", .{ @tagName(msg), @tagName(reply) });
        return error.AuthenticationBypassed;
    }
}

fn isError(e: schema.ExecutionResponse) bool {
    const payload = e.payload orelse return false;
    return payload == .@"error";
}

/// HELLO accepts a user's own password and nothing else, and nothing runs
/// before it.
fn fuzzHello(_: void, src: *Source) anyerror!void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const user = if (src.oneIn(3)) users[src.below(users.len)].name else if (src.oneIn(2)) util.defaultUsername() else try src.payload(a, .identifier, fixture.vars);
    const secret_pass = if (src.oneIn(2)) util.defaultPassword() else password;
    const pass = switch (src.below(6)) {
        0 => "",
        1 => try src.payload(a, src.pickClass(), fixture.vars),
        2 => secret_pass[0 .. secret_pass.len - 1],
        3 => try std.mem.concat(a, u8, &.{ secret_pass, src.pick([]const u8, &.{ " ", "\x00", "\n", "x" }) }),
        4 => try std.ascii.allocLowerString(a, secret_pass),
        else => user,
    };
    const graph: ?[]const u8 = if (src.oneIn(3)) try src.payload(a, .traversal, fixture.vars) else null;
    const tenant: ?[]const u8 = if (src.oneIn(3)) try src.payload(a, .identifier, fixture.vars) else null;
    appsec.driver.note(user);
    errdefer std.debug.print("HELLO user {f} password {f}\n", .{ std.ascii.hexEscape(user, .lower), std.ascii.hexEscape(pass, .lower) });

    var c = try util.QuicProtoClient.connectWithHandshakeTimeout(gpa, fixture.addr, 120);
    defer c.deinit();
    c.watchServerLiveness(fixture.server.child.id.?);
    if (!src.oneIn(4)) {
        if (c.helloWith(gpa, user, pass, graph, tenant)) |res| {
            var h = res;
            defer h.deinit(gpa);
            if (h.success) return error.AuthenticationBypassed;
        } else |_| {}
    }
    // With no HELLO, or a refused one, no message does anything.
    try expectUnauthenticated(&c, src);
    try fixture.checkMachine();
}

/// The administrator's own names, paths and URLs: an admin of the database is
/// not an admin of the host, so even they get no file, command or connection.
fn fuzzAdmin(_: void, src: *Source) anyerror!void {
    const statements = [_][]const u8{
        "CREATE GRAPH {i}",
        "DROP GRAPH {i}",
        "USE GRAPH {i}",
        "CREATE INDEX {i} FOR (n:Public) ON (n.name) USING fulltext",
        "DROP INDEX {i}",
        "CALL geode.fts.rebuild({s})",
        "CALL geode.fts.search({s}, 'x')",
        "CALL geode.ts.insert(1, {s}, 1, 1)",
        "CALL geode.ts.last(1, {s})",
        "CALL geode.tenant.create({s})",
        "CALL geode.tenant.drop({s})",
        "CALL cdc.start({s})",
        "CALL cdc.configure_sink({s})",
        "CALL cdc.export_diagnostics({s})",
        "CALL tde.configure_kms('vault_transit', {s})",
        "CALL tde.configure_kms({s}, 'http://127.0.0.1:1/')",
        "CALL audit.export({s})",
        "CALL geode.auth.policy_create({s}, {s})",
        "CREATE USER {i} SET PASSWORD 'Owned Horse Battery Staple 9'",
        "CREATE ROLE {i}",
        "CREATE POLICY {i} ON GRAPH appsec_open FOR READ TO PUBLIC USING true",
    };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (src.oneIn(6)) {
        // The restore id is text the client chose.
        const id = try src.payload(a, .traversal, fixture.vars);
        appsec.driver.note(id);
        if (fixture.admin.restore(gpa, id, true)) |res| {
            var r = res;
            defer r.deinit(gpa);
            if (r.success) return error.RestoredAttackersPath;
        } else |_| {}
        return fixture.checkMachine();
    }
    var params: std.ArrayList(schema.Param) = .empty;
    const statement = try fill(a, src, src.pick([]const u8, &statements), &params);
    appsec.driver.note(statement);
    errdefer std.debug.print("admin statement {f}\n", .{std.ascii.hexEscape(statement, .lower)});
    if (fixture.admin.executeAndCollect(gpa, statement, params, 100)) |res| {
        var r = res;
        r.deinit(gpa);
    } else |_| {
        try fixture.checkMachine();
        fixture.admin.abandon();
        fixture.admin = (try fixture.login(util.defaultUsername(), util.defaultPassword(), null)) orelse return error.AdminLockedOut;
    }
    try fixture.checkMachine();
}

fn withServer(comptime testOne: fn (void, *Source) anyerror!void, iterations: u64) !void {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try fixture.init();
    defer fixture.deinit();
    writer_state = try fixture.state(&who_may_what);
    outcomes = .{};
    attacks_since_check = 16;
    try appsec.run(void, {}, testOne, iterations);
    if (std.c.getenv("GEODE_FUZZ_STATS") != null) std.debug.print("outcomes: {any}\n", .{outcomes});
}

test "appsec wire fuzz: an unprivileged user reads no secret and changes nothing" {
    try withServer(fuzzAttack, 400);
}

test "appsec wire fuzz: a read-write user changes no user, role, grant or policy" {
    try withServer(fuzzWriter, 200);
}

test "appsec wire fuzz: a parameter is only ever a value" {
    try withServer(fuzzParameter, 300);
}

test "appsec wire fuzz: HELLO accepts no forged identity" {
    try withServer(fuzzHello, 100);
}

test "appsec wire fuzz: an administrator's text reaches no file, command or host" {
    try withServer(fuzzAdmin, 400);
}
