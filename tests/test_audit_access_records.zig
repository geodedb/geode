//! Audit 2026-12-22, second security review of the access-control fixes, on a
//! real server: what is stored about a graph or a user goes with it.
//!   Grants, policies and geode.rls restrictions of a dropped graph do not
//!   apply to a later graph of its name; CREATE OR REPLACE GRAPH and a drop
//!   that fails keep them. At startup a drop that was cut short is finished
//!   (I-2 of the third review), and what is stored for a graph still to be
//!   created stays.
//!   Policies that name a dropped user do not apply to a later user of its name.
//!
//! CANARY: REQ=REQ-AUDIT-2026-12-22-ACCESS-RECORDS; FEATURE="GQL Auth DDL"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_access_records.zig; OWNER=security; UPDATED=2026-12-22
const std = @import("std");
const builtin = @import("builtin");
const kit = @import("audit_access_harness.zig");
const util = kit.util;
const a = kit.a;
const pw = kit.pw;
const Server = kit.Server;
const Tally = kit.Tally;
const must = kit.must;
const status = kit.status;
const run = kit.run;

/// Column `col` of every row, sorted, comma-separated.
fn column(c: anytype, query: []const u8, col: usize) ![]u8 {
    var r = try c.executeAndCollect(a, query, util.emptyParams(), 100);
    defer r.deinit(a);
    if (r.error_code) |code| return std.fmt.allocPrint(a, "error:{s}", .{code});
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |n| a.free(n);
        names.deinit(a);
    }
    for (r.rows) |row| {
        const n = try kit.cell(row[col]);
        errdefer a.free(n);
        try names.append(a, n);
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return std.mem.join(a, ",", names.items);
}

fn mayUse(srv: *const Server, user: []const u8, graph: []const u8) !bool {
    var c = (try kit.quicOn(srv, user, pw, graph, null)) orelse return false;
    c.deinit();
    return true;
}

fn yes(b: bool) []const u8 {
    return if (b) "yes" else "no";
}

const policies = "CALL geode.auth.policy_list()";

test "what is stored about a dropped graph goes with it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{});
    defer srv.deinit();
    var t = Tally{};
    {
        var admin = try kit.adminQuic(&srv);
        defer admin.deinit();
        for ([_][]const u8{
            "CREATE USER gina SET PASSWORD '" ++ pw ++ "' ROLE readonly",
            "CREATE GRAPH g2",
            "CREATE GRAPH kept",
            "GRANT READ ON GRAPH g2 TO gina",
            "GRANT WRITE ON GRAPH g2 TO gina",
            "GRANT READ ON GRAPH kept TO gina",
            "CREATE POLICY on_g2 ON GRAPH g2 FOR READ",
            "CREATE POLICY names_g2 ON GRAPH * FOR CREATE USING (current_graph() = 'g2')",
            "CREATE POLICY names_both ON GRAPH * FOR CREATE USING (current_graph() = 'g2' OR current_graph() = 'kept')",
            "CREATE POLICY on_kept ON GRAPH kept FOR READ",
            "CALL geode.rls.add_deny_policy('g2', 'Secret', 'gina')",
            "CALL geode.rls.add_deny_policy('kept', 'Secret', 'gina')",
        }) |q| try must(&admin, q);
        t.expect("gina uses g2", yes(try mayUse(&srv, "gina", "g2")), "yes");

        // Replaced, not dropped.
        try must(&admin, "CREATE OR REPLACE GRAPH g2");
        t.expect("gina uses the replaced g2", yes(try mayUse(&srv, "gina", "g2")), "yes");
        t.owned("policies after the replace", try column(&admin, policies, 0), "names_both,names_g2,on_g2,on_kept");

        // A drop that is refused changes nothing.
        {
            var busy = (try kit.quicOn(&srv, util.defaultUsername(), util.defaultPassword(), "g2", null)).?;
            defer busy.deinit();
            try must(&busy, "START TRANSACTION");
            try must(&busy, "CREATE (:T {k: 1})");
            t.owned("a drop inside the transaction", try status(&busy, "DROP GRAPH g2"), "error:55006");
            t.owned("grants after the refused drop", try column(&admin, "CALL geode.auth.grant_list('gina')", 1), "g2,g2,kept");
            t.owned("policies after the refused drop", try column(&admin, policies, 0), "names_both,names_g2,on_g2,on_kept");
            _ = try busy.rollback(a);
        }

        try must(&admin, "DROP GRAPH g2");
        t.owned("grants after the drop", try column(&admin, "CALL geode.auth.grant_list('gina')", 1), "kept");
        t.owned("policies after the drop", try column(&admin, policies, 0), "names_both,on_kept");
        t.owned("restrictions after the drop", try column(&admin, "CALL geode.rls.list_deny_policies()", 0), "kept");
        try must(&admin, "CREATE GRAPH g2");
        t.expect("gina uses the new g2", yes(try mayUse(&srv, "gina", "g2")), "no");
        t.expect("gina uses the other graph", yes(try mayUse(&srv, "gina", "kept")), "yes");
        // A grant on the new graph is a grant.
        try must(&admin, "GRANT READ ON GRAPH g2 TO gina");
        t.expect("gina uses the new g2 once granted", yes(try mayUse(&srv, "gina", "g2")), "yes");
        try must(&admin, "REVOKE READ ON GRAPH g2 FROM gina");
        // Given before the graph is made.
        try must(&admin, "GRANT READ ON GRAPH later TO gina");
        try must(&admin, "GRANT SCHEMA ON GRAPH later TO gina");
        try must(&admin, "CREATE POLICY on_later ON GRAPH later FOR READ");
    }
    try srv.stop();
    try srv.startAgain();
    {
        var admin = try kit.adminQuic(&srv);
        defer admin.deinit();
        t.owned("grants after a restart", try column(&admin, "CALL geode.auth.grant_list('gina')", 1), "kept,later,later");
        t.owned("policies after a restart", try column(&admin, policies, 0), "names_both,on_kept,on_later");
        t.owned("restrictions after a restart", try column(&admin, "CALL geode.rls.list_deny_policies()", 0), "kept");
        t.expect("gina uses the new g2 after a restart", yes(try mayUse(&srv, "gina", "g2")), "no");
        try must(&admin, "CREATE GRAPH later");
        t.expect("gina uses the graph made later", yes(try mayUse(&srv, "gina", "later")), "yes");
        t.expect("gina uses the other graph after a restart", yes(try mayUse(&srv, "gina", "kept")), "yes");
    }
    for ([_][]const []const u8{
        &.{ "REMOVE_GRANTS_OF_DROPPED_GRAPH", "g2" },
        &.{ "DROP_POLICY", "on_g2", "its graph was dropped" },
        &.{ "ALTER_POLICY", "names_both", "its graph was dropped" },
    }) |w| t.expect(w[0], if (try kit.audited(&srv, w)) "recorded" else "missing", "recorded");
    try t.done();
}

/// Every graph `to` still has, as `from` has it. How many.
fn putGraphsBack(from: []const u8, to: []const u8) !usize {
    var source_dir = try std.Io.Dir.cwd().openDir(kit.io(), from, .{ .iterate = true });
    defer source_dir.close(kit.io());
    var n: usize = 0;
    var it = source_dir.iterate();
    while (try it.next(kit.io())) |e| {
        // A graph's directory is its uuid in hex.
        if (e.kind != .directory or e.name.len != 32) continue;
        const target = try std.fs.path.join(a, &.{ to, e.name });
        defer a.free(target);
        std.Io.Dir.cwd().access(kit.io(), target, .{}) catch continue;
        const source = try std.fs.path.join(a, &.{ from, e.name });
        defer a.free(source);
        try std.Io.Dir.cwd().deleteTree(kit.io(), target);
        try copyTree(source, target);
        n += 1;
    }
    return n;
}

fn copyTree(from: []const u8, to: []const u8) !void {
    var threaded = std.Io.Threaded.init(a, .{});
    defer threaded.deinit();
    const r = try std.process.run(a, threaded.io(), .{ .argv = &.{ "/bin/cp", "-a", from, to } });
    defer a.free(r.stdout);
    defer a.free(r.stderr);
    if (r.term != .exited or r.term.exited != 0) return error.CopyFailed;
}

/// `dropped_graphs.dat` ("GEODROP1") or `dropped_graph_access.dat`
/// ("GEODFGT1") with `names`, as a crash between two steps leaves it.
fn writeNames(srv: *const Server, comptime file: []const u8, magic: *const [8]u8, names: []const []const u8) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try out.appendSlice(a, magic);
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(names.len))));
    for (names) |n| {
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, @intCast(n.len))));
        try out.appendSlice(a, n);
    }
    const path = try std.fs.path.join(a, &.{ srv.data_dir, file });
    defer a.free(path);
    try std.Io.Dir.cwd().writeFile(kit.io(), .{ .sub_path = path, .data = out.items });
}

/// How many graphs are marked, or "no file".
fn marked(srv: *const Server) ![]u8 {
    const path = try std.fs.path.join(a, &.{ srv.data_dir, "dropped_graph_access.dat" });
    defer a.free(path);
    const data = std.Io.Dir.cwd().readFileAlloc(kit.io(), path, a, .limited(1 << 20)) catch |err| {
        if (err == error.FileNotFound) return a.dupe(u8, "no file");
        return err;
    };
    defer a.free(data);
    if (data.len < 12) return error.InvalidData;
    return std.fmt.allocPrint(a, "{d}", .{std.mem.readInt(u32, data[8..12], .little)});
}

test "at startup only a drop that was cut short is finished" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{});
    defer srv.deinit();
    var t = Tally{};
    const drops = "dropped_graphs.dat";
    const marks = "dropped_graph_access.dat";
    const State = struct {
        /// Restarted in the state a crash leaves; what is stored then.
        fn expect(server: *Server, tally: *Tally, comptime step: []const u8, grants: []const u8, pols: []const u8, denies: []const u8) !void {
            try server.startAgain();
            {
                var admin = try kit.adminQuic(server);
                defer admin.deinit();
                tally.owned(step ++ ": grants", try column(&admin, "CALL geode.auth.grant_list('gina')", 1), grants);
                tally.owned(step ++ ": policies", try column(&admin, policies, 0), pols);
                tally.owned(step ++ ": restrictions", try column(&admin, "CALL geode.rls.list_deny_policies()", 0), denies);
            }
            try server.stop();
            tally.owned(step ++ ": marks", try marked(server), "0");
        }
    };
    {
        var admin = try kit.adminQuic(&srv);
        defer admin.deinit();
        for ([_][]const u8{
            "CREATE USER gina SET PASSWORD '" ++ pw ++ "' ROLE readonly",
            "CREATE GRAPH g2",
            "GRANT READ ON GRAPH g2 TO gina",
            "CREATE POLICY on_g2 ON GRAPH g2 FOR READ",
            "CREATE POLICY names_both ON GRAPH * FOR CREATE USING (current_graph() = 'g2' OR current_graph() = 'later')",
            "CALL geode.rls.add_deny_policy('g2', 'Secret', 'gina')",
            "GRANT READ ON GRAPH later TO gina",
            "CALL geode.rls.add_deny_policy('later', 'Secret', 'gina')",
        }) |q| try must(&admin, q);
    }
    try srv.stop();
    const before = try std.fs.path.join(a, &.{ srv.dir.path(), "before" });
    defer a.free(before);
    try copyTree(srv.data_dir, before);

    // The drop is marked, and recorded; g2 is still there.
    try writeNames(&srv, marks, "GEODFGT1", &.{"g2"});
    try State.expect(&srv, &t, "marked, not dropped", "g2,later", "names_both,on_g2", "g2,later");
    try writeNames(&srv, marks, "GEODFGT1", &.{"g2"});
    try writeNames(&srv, drops, "GEODROP1", &.{"g2"});
    try State.expect(&srv, &t, "recorded, not dropped", "g2,later", "names_both,on_g2", "g2,later");

    // Dropped, by CREATE OR REPLACE that got no further or the rollback of a
    // failed CREATE GRAPH: no mark, and the records stay for the next g2.
    try srv.startAgain();
    {
        var admin = try kit.adminQuic(&srv);
        defer admin.deinit();
        try must(&admin, "CREATE OR REPLACE GRAPH g2");
        t.owned("marks after a replace", try marked(&srv), "0");
        try must(&admin, "DROP GRAPH g2");
        t.owned("marks after a drop", try marked(&srv), "0");
        // For the next g2.
        try must(&admin, "GRANT READ ON GRAPH g2 TO gina");
        try must(&admin, "CALL geode.rls.add_deny_policy('g2', 'Hidden', 'gina')");
    }
    try srv.stop();
    try State.expect(&srv, &t, "given after the drop", "g2,later", "names_both", "g2,later");
    if (try putGraphsBack(before, srv.data_dir) < 2) return error.SecurityGraphNotFound;
    try State.expect(&srv, &t, "replace cut short", "g2,later", "names_both,on_g2", "g2,later");
    try srv.startAgain();
    {
        var admin = try kit.adminQuic(&srv);
        defer admin.deinit();
        try must(&admin, "CREATE GRAPH g2");
        t.expect("gina uses g2 after a replace that was cut short", yes(try mayUse(&srv, "gina", "g2")), "yes");
        try must(&admin, "DROP GRAPH g2");
    }
    try srv.stop();

    // Dropped, nothing cleaned up yet; and cleaned up, still marked.
    _ = try putGraphsBack(before, srv.data_dir);
    try writeNames(&srv, marks, "GEODFGT1", &.{"g2"});
    try State.expect(&srv, &t, "dropped, not cleaned up", "later", "names_both", "later");
    try writeNames(&srv, marks, "GEODFGT1", &.{"g2"});
    try State.expect(&srv, &t, "cleaned up, still marked", "later", "names_both", "later");

    // An earlier version's directory: no marks. Once, what gives access goes
    // and what takes it away stays.
    _ = try putGraphsBack(before, srv.data_dir);
    const marks_path = try std.fs.path.join(a, &.{ srv.data_dir, marks });
    defer a.free(marks_path);
    try std.Io.Dir.cwd().deleteFile(kit.io(), marks_path);
    try State.expect(&srv, &t, "an earlier version's", "later", "names_both", "g2,later");
    try srv.startAgain();
    {
        var admin = try kit.adminQuic(&srv);
        defer admin.deinit();
        try must(&admin, "GRANT READ ON GRAPH g2 TO gina");
    }
    try srv.stop();
    try State.expect(&srv, &t, "only once", "g2,later", "names_both", "g2,later");
    try srv.startAgain();
    for ([_][]const []const u8{
        &.{ "REMOVE_GRANTS_OF_DROPPED_GRAPH", "g2" },
        &.{ "DROP_POLICY", "on_g2", "its graph was dropped" },
    }) |w| t.expect(w[0], if (try kit.audited(&srv, w)) "recorded" else "missing", "recorded");
    try t.done();
}

test "a policy that names a dropped tenant does not apply to the next tenant of the name" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{});
    defer srv.deinit();
    var t = Tally{};
    {
        var admin = try kit.adminQuic(&srv);
        defer admin.deinit();
        for ([_][]const u8{
            "CREATE POLICY for_acme ON GRAPH default FOR WRITE USING (current_tenant() = 'acme')",
            "CREATE POLICY for_child ON GRAPH default FOR WRITE USING (current_tenant() = 'child')",
            "CREATE POLICY for_both ON GRAPH default FOR WRITE USING (current_tenant() = 'acme' OR current_tenant() = 'other')",
            "CALL geode.tenant.create('acme')",
            "CALL geode.tenant.create('child', 'acme')",
        }) |q| try must(&admin, q);
        try must(&admin, "CALL geode.tenant.drop('acme', true)");
        t.owned("policies after the drop", try column(&admin, policies, 0), "for_both");
    }
    try srv.stop();
    try srv.startAgain();
    var admin = try kit.adminQuic(&srv);
    defer admin.deinit();
    t.owned("policies after a restart", try column(&admin, policies, 0), "for_both");
    t.expect("the drop", if (try kit.audited(&srv, &.{ "ALTER_POLICY", "for_both", "the tenant it names was dropped" })) "recorded" else "missing", "recorded");
    try t.done();
}

test "a policy that names a dropped user does not apply to the next user of the name" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{});
    defer srv.deinit();
    var t = Tally{};
    const new_bob = "CREATE USER bob SET PASSWORD '" ++ pw ++ "' ROLE readonly";
    // What a readonly user may do only through a policy.
    const write = "CREATE (:T {k: 1})";
    {
        var admin = try kit.adminQuic(&srv);
        defer admin.deinit();
        for ([_][]const u8{
            new_bob,
            "CREATE USER carol SET PASSWORD '" ++ pw ++ "' ROLE readonly",
            "CREATE POLICY only_bob ON GRAPH default FOR WRITE, CREATE USING (current_user() = 'bob')",
            "CREATE POLICY both ON GRAPH default FOR WRITE, CREATE USING (current_user() = 'bob' OR current_user() = 'carol')",
            "CALL geode.rls.add_deny_policy('default', 'Secret', 'bob')",
        }) |q| try must(&admin, q);
        {
            var bob = try kit.quic(&srv, "bob", pw, null);
            defer bob.deinit();
            t.owned("bob writes", try status(&bob, write), "ok");
        }
        const answer = try run(&admin, "DROP USER bob");
        defer a.free(answer);
        for ([_][]const u8{ "deleted bob", "dropped policy only_bob", "took the name out of policy both", "KEPT deny of geode.rls on default:Secret" }) |want| {
            if (std.mem.indexOf(u8, answer, want) == null) t.expect("the answer to DROP USER", answer, want);
        }
        t.owned("policies after the drop", try column(&admin, policies, 0), "both");
        t.owned("SHOW GRANTS for the other user", try column(&admin, "SHOW GRANTS FOR carol", 0), "both");
        try must(&admin, new_bob);
        var bob = try kit.quic(&srv, "bob", pw, null);
        defer bob.deinit();
        t.owned("the new bob writes", try status(&bob, write), "error:42501");
        var carol = try kit.quic(&srv, "carol", pw, null);
        defer carol.deinit();
        t.owned("carol writes", try status(&carol, write), "ok");
        // A user no policy names: the answer is as it was.
        try must(&admin, "CREATE USER dan SET PASSWORD '" ++ pw ++ "'");
        t.owned("DROP USER of a user no policy names", try run(&admin, "DROP USER dan"), "deleted dan");
    }
    try srv.stop();
    try srv.startAgain();
    {
        var admin = try kit.adminQuic(&srv);
        defer admin.deinit();
        var bob = try kit.quic(&srv, "bob", pw, null);
        defer bob.deinit();
        t.owned("the new bob writes after a restart", try status(&bob, write), "error:42501");
        var carol = try kit.quic(&srv, "carol", pw, null);
        defer carol.deinit();
        t.owned("carol writes after a restart", try status(&carol, write), "ok");
        t.owned("the deny after a restart", try column(&admin, "CALL geode.rls.list_deny_policies()", 2), "bob");
    }
    try t.done();
}
