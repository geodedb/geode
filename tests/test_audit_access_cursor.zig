//! Audit 2026-12-22, access control, the third security review (I-3), against a
//! real `geode serve`: what hides rows also hides those of a result that is
//! still being made or fetched.
//!   A label deny added while a read runs: none of the label's rows is sent.
//!   A later PULL, after a label deny, an attribute policy, a GPS policy or a
//!   change of a user's attribute: 42501 and no row.
//!
//! Red until the reads branch's authorization epoch
//! (`security/authorization_epoch.zig`) is merged: the step is in
//! `not_in_aggregate_steps`, and joins the aggregate (`shardDep`) with it.
//!
//! CANARY: REQ=REQ-AUDIT-2026-12-22-ACCESS-CURSOR; FEATURE="AccessControl"; ASPECT=RedReproduction; STATUS=IMPL; OWNER=security; UPDATED=2026-12-23
const std = @import("std");
const builtin = @import("builtin");
const kit = @import("audit_access_harness.zig");

const util = kit.util;
const a = kit.a;
const pw = kit.pw;
const must = kit.must;

fn pull(c: *util.QuicProtoClient, final: *bool) ![]u8 {
    try c.writeMessage(.{ .pull = .{ .request_id = 1, .page_size = 50, .session_id = "" } });
    while (true) {
        var pkt = try c.readPacketWait(a, .{ .while_server_alive_ms = 120_000 });
        defer pkt.deinit(a);
        const response = switch (pkt.quic orelse return error.UnexpectedReply) {
            .execute => |r| r,
            .pull => |r| r.response orelse return error.UnexpectedReply,
            else => continue,
        };
        return kit.Conn.part(response, final);
    }
}

const sorted = "MATCH (x:S), (y:S) WHERE x.k + y.k < 38 RETURN x.k AS i, y.k AS j ORDER BY i, j";

test "I-3: a change that hides rows ends a result that is being made or fetched" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    // The pages of a plain scan are asked for; those of a sorted result are
    // sent without.
    var srv = try kit.Server.start(.{ .env = &.{"GEODE_INLINE_RESULTS=0"}, .args = &.{ "--persist-interval", "3600000" } });
    defer srv.deinit();
    errdefer |err| if (err == error.ServerExited) srv.printLog();
    var t = kit.Tally{};
    var admin = try kit.adminQuic(&srv);
    defer admin.deinit();
    try must(&admin, "CREATE GRAPH big");
    try must(&admin, "CREATE USER rita SET PASSWORD '" ++ pw ++ "' ROLE readonly");
    try must(&admin, "GRANT READ ON GRAPH big TO rita");
    var owner = (try kit.quicOn(&srv, util.defaultUsername(), util.defaultPassword(), "big", null)).?;
    defer owner.deinit();
    var rita = (try kit.quicOn(&srv, "rita", pw, "big", null)).?;
    defer rita.deinit();
    const conn = kit.Conn{ .quic = &rita };

    // As many nodes as make the query run for seconds on this host.
    var nodes: usize = 0;
    var took: i64 = 0;
    while (took < 4_000) {
        const more = if (nodes == 0) 200 else nodes / 2;
        const q = try std.fmt.allocPrint(a, "FOR x IN range({d}, {d}) CREATE (:S {{k: x, owner: 'x'}})", .{ nodes, nodes + more - 1 });
        defer a.free(q);
        try must(&owner, q);
        nodes += more;
        const from = kit.nowMs();
        const sid = try conn.execute(sorted);
        var final = false;
        while (!final) a.free(try conn.next(sid, &final));
        took = kit.nowMs() - from;
        if (nodes > 20_000) return error.QueryTooFast;
    }

    const Change = struct { what: []const u8, make: []const u8, undo: ?[]const u8 };
    const changes = [_]Change{
        .{ .what = "a label deny", .make = "CALL geode.rls.add_deny_policy('big', 'S', 'rita')", .undo = "CALL geode.rls.remove_deny_policy('big', 'S', 'rita')" },
        .{ .what = "an attribute policy", .make = "CALL geode.rls.add_attribute_policy('big', 'S', 'owner', 'team')", .undo = "CALL geode.rls.remove_attribute_policy('big', 'S', 'owner', 'team')" },
        .{ .what = "a GPS policy", .make = "CREATE POLICY p_read ON GRAPH big FOR READ USING (current_user() = 'nobody')", .undo = "DROP POLICY p_read" },
        .{ .what = "a user's attribute", .make = "CALL geode.auth.user_set_attribute('rita', 'team', 'red')", .undo = null },
    };
    for (changes) |change| {
        // While it runs.
        var final = false;
        const sid = try conn.execute(sorted);
        kit.sleepMs(400);
        try must(&admin, change.make);
        const first = try conn.next(sid, &final);
        const running = if (final) first else blk: {
            a.free(first);
            break :blk try conn.next(sid, &final);
        };
        while (!final) a.free(try conn.next(sid, &final));
        const what = try std.fmt.allocPrint(a, "{s} during the read", .{change.what});
        defer a.free(what);
        t.owned(what, running, "42501");
        if (change.undo) |undo| try must(&admin, undo);

        // Between two pages.
        const again = try conn.execute("MATCH (n:S) RETURN n.k");
        a.free(try conn.next(again, &final));
        const page = try pull(&rita, &final);
        t.owned("the first page", page, "50 rows");
        try must(&admin, change.make);
        const late = try std.fmt.allocPrint(a, "a PULL after {s}", .{change.what});
        defer a.free(late);
        t.owned(late, try pull(&rita, &final), "42501");
        while (!final) a.free(try pull(&rita, &final));
        if (change.undo) |undo| try must(&admin, undo);
    }
    try t.done();
}
