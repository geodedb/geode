//! Audit 2026-12-22, access control, against real `geode serve` processes:
//!
//!   AZ-01  a dropped user's open session stays dead when the name is made
//!          again (QUIC, gRPC, LSP): a session is bound to the account
//!          (user_id), not only to a per-account version.
//!   AZ-03  a live session's tenant is decided again after a binding is
//!          revoked or strict tenancy turns on (QUIC, gRPC).
//!   AZ-04  (T8) a refused re-HELLO leaves the stream unauthenticated.
//!   AZ-05  DROP USER forgets the user's attributes.
//!   AZ-07  every mutating geode.auth.* call is audited: actor, target, result.
//!   AZ-09  an unknown role is refused with 22023 and creates nothing.
//!   SI-4   (T4) password_reset_required also blocks backup, restore, upload
//!          and CDC, on QUIC and gRPC, until the user changes the password.
//!
//! Each test tallies its failures, so one run names all of them.
//!
//! CANARY: REQ=REQ-AUDIT-2026-12-22-ACCESS; FEATURE="AccessControl"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_access.zig; OWNER=security; UPDATED=2026-12-22
const std = @import("std");
const builtin = @import("builtin");
const kit = @import("audit_access_harness.zig");
const geode = kit.geode;

const gq = kit.gq;
const schema = kit.schema;
const util = kit.util;
const a = kit.a;
const pw0 = kit.pw0;
const pw = kit.pw;
const pw2 = kit.pw2;
const Tally = kit.Tally;
const Server = kit.Server;
const Lsp = kit.Lsp;
const io = kit.io;
const run = kit.run;
const status = kit.status;
const must = kit.must;
const quic = kit.quic;
const adminQuic = kit.adminQuic;
const grpc = kit.grpc;
const rehello = kit.rehello;
const audited = kit.audited;

test "AZ-01: a dropped user's sessions stay invalid when the name is made again (QUIC, gRPC, LSP)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{});
    defer srv.deinit();
    var t = Tally{};

    var admin = try adminQuic(&srv);
    defer admin.deinit();
    try must(&admin, "CREATE USER other SET PASSWORD '" ++ pw ++ "' ROLE admin");
    var other = try quic(&srv, "other", pw, null);
    defer other.deinit();

    // A name dropped and made again gets the auth_version it had when both
    // accounts saw as many changes: an admin made as such starts one behind a
    // readonly user, and a password change makes up for it.
    inline for (.{ "mgr0", "mgr1" }, 0..) |mgr, changes| {
        const first = if (changes == 0) pw else pw0;
        try must(&admin, "CREATE USER " ++ mgr ++ " SET PASSWORD '" ++ first ++ "' ROLE admin");
        if (changes == 1) {
            var self_change = try quic(&srv, mgr, pw0, null);
            defer self_change.deinit();
            try must(&self_change, "ALTER USER " ++ mgr ++ " SET PASSWORD '" ++ pw ++ "'");
        }
        var old_quic = try quic(&srv, mgr, pw, null);
        defer old_quic.deinit();
        var old_grpc = try grpc(&srv, mgr, pw, null);
        defer if (old_grpc) |*c| c.deinit();
        var old_lsp = try Lsp.open(srv.lsp_port, mgr, pw);
        defer old_lsp.close();
        t.owned(mgr ++ "'s session before the drop", try status(&old_quic, "SHOW USERS"), "ok");
        t.owned(mgr ++ "'s LSP before the drop", try old_lsp.completion(2), "answered");

        try must(&admin, "DROP USER " ++ mgr);
        try must(&admin, "CREATE USER " ++ mgr ++ " SET PASSWORD '" ++ pw2 ++ "' ROLE readonly");
        // The new account's login refreshes the server's user cache.
        var fresh = try quic(&srv, mgr, pw2, null);
        defer fresh.deinit();
        t.owned("the new " ++ mgr ++ " is readonly", try status(&fresh, "SHOW USERS"), "error:42501");

        t.owned("AZ-01 QUIC: the dropped " ++ mgr ++ "'s session", try status(&old_quic, "SHOW USERS"), "error:28000");
        if (old_grpc) |*c| t.owned("AZ-01 gRPC: the dropped " ++ mgr ++ "'s session", try status(c, "SHOW USERS"), "error:28000");
        const lsp = try old_lsp.completion(3);
        defer a.free(lsp);
        if (std.mem.eql(u8, lsp, "answered")) t.expect("AZ-01 LSP: the dropped " ++ mgr ++ "'s session", lsp, "refused");
        t.owned("the new " ++ mgr ++ "'s own session", try status(&fresh, "RETURN 1"), "ok");
    }

    // The accounts that were not dropped keep their sessions.
    t.owned("another user's session", try status(&other, "SHOW USERS"), "ok");
    t.owned("the admin's session", try status(&admin, "SHOW USERS"), "ok");
    try t.done();
}

test "AZ-05, AZ-07, AZ-09: attributes go with the user, auth changes are audited, an unknown role is refused" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{});
    defer srv.deinit();
    var t = Tally{};
    var admin = try adminQuic(&srv);
    defer admin.deinit();

    // AZ-05 (and AZ-02: attribute removal reaches a cached decision).
    try must(&admin, "CREATE POLICY ops_write ON GRAPH * FOR WRITE, CREATE USING (principal.attributes.team = 'ops')");
    try must(&admin, "CREATE USER frank SET PASSWORD '" ++ pw ++ "' ROLE readonly");
    try must(&admin, "ALTER USER frank SET ATTRIBUTE team = 'ops'");
    {
        var frank = try quic(&srv, "frank", pw, null);
        defer frank.deinit();
        t.owned("frank with team=ops writes", try status(&frank, "CREATE (:F {k: 1})"), "ok");
    }
    try must(&admin, "CALL geode.auth.user_remove_attribute('frank', 'team')");
    {
        var frank = try quic(&srv, "frank", pw, null);
        defer frank.deinit();
        t.owned("AZ-02: frank without the attribute", try status(&frank, "CREATE (:F {k: 2})"), "error:42501");
    }
    try must(&admin, "ALTER USER frank SET ATTRIBUTE team = 'ops'");
    try must(&admin, "DROP USER frank");
    try must(&admin, "CREATE USER frank SET PASSWORD '" ++ pw2 ++ "' ROLE readonly");
    {
        var frank = try quic(&srv, "frank", pw2, null);
        defer frank.deinit();
        t.owned("AZ-05: a new frank has no attributes", try status(&frank, "CREATE (:F {k: 3})"), "error:42501");
    }

    // AZ-09.
    t.owned("AZ-09: CREATE USER with an unknown role", try status(&admin, "CREATE USER typo SET PASSWORD '" ++ pw ++ "' ROLE raedonly"), "error:22023");
    t.owned("AZ-09: user_create with an unknown role", try status(&admin, "CALL geode.auth.user_create('typo', '" ++ pw ++ "', '', 'raedonly')"), "error:22023");
    t.owned("AZ-09: user_create with a role that is no string", try status(&admin, "CALL geode.auth.user_create('typo', '" ++ pw ++ "', '', 7)"), "error:22023");
    const hash = try geode.user_management.hashPassword(a, pw);
    defer a.free(hash);
    const import_bad = try std.fmt.allocPrint(a, "CALL geode.auth.user_import('typo', '{s}', 'argon2id', '', 'raedonly')", .{hash});
    defer a.free(import_bad);
    t.owned("AZ-09: user_import with an unknown role", try status(&admin, import_bad), "error:22023");
    t.owned("AZ-09: the refusals made no user", try status(&admin, "DROP USER typo"), "error:42002");
    try must(&admin, "CREATE USER plain SET PASSWORD '" ++ pw ++ "'");
    t.owned("AZ-09: an omitted role keeps the documented default", try run(&admin, "CALL geode.auth.user_show('plain') YIELD role RETURN role"), "user");

    // AZ-07.
    try must(&admin, "CREATE USER sue SET PASSWORD '" ++ pw ++ "'");
    try must(&admin, "ALTER USER sue SET ROLE readwrite");
    try must(&admin, "ALTER USER sue SET PASSWORD '" ++ pw2 ++ "'");
    try must(&admin, "ALTER USER sue SET ATTRIBUTE team = 'x'");
    try must(&admin, "CALL geode.auth.user_remove_attribute('sue', 'team')");
    try must(&admin, "GRANT READ ON GRAPH default TO sue");
    try must(&admin, "REVOKE READ ON GRAPH default FROM sue");
    try must(&admin, "ALTER USER sue DISABLE");
    try must(&admin, "ALTER USER sue ENABLE");
    t.owned("a duplicate CREATE USER", try status(&admin, "CREATE USER sue SET PASSWORD '" ++ pw ++ "'"), "error:42710");
    {
        var sue = try quic(&srv, "sue", pw2, null);
        defer sue.deinit();
        try must(&sue, "ALTER USER sue SET PASSWORD '" ++ pw ++ "'");
    }
    if (try grpc(&srv, "sue", pw, null)) |opened| {
        var sue = opened;
        defer sue.deinit();
        try must(&sue, "ALTER USER sue SET PASSWORD '" ++ pw2 ++ "'");
    }
    try must(&admin, "CREATE ROLE auditors");
    try must(&admin, "DROP ROLE auditors");
    try must(&admin, "DROP USER sue");

    const actor = "\"username\":\"" ++ util.DefaultAuth.username ++ "\"";
    const sue_target = "\"target_user\":\"sue\"";
    const ok = "\"result\":\"success\"";
    const Want = struct { what: []const u8, needles: []const []const u8 };
    for ([_]Want{
        .{ .what = "user_create", .needles = &.{ "\"geode.auth.user_create\"", actor, sue_target, ok } },
        .{ .what = "a refused user_create", .needles = &.{ "\"geode.auth.user_create\"", actor, sue_target, "\"result\":\"failure\"", "UserAlreadyExists" } },
        .{ .what = "user_assign_role", .needles = &.{ "\"geode.auth.user_assign_role\"", actor, sue_target, ok } },
        .{ .what = "user_reset_password", .needles = &.{ "\"geode.auth.user_reset_password\"", actor, sue_target, ok } },
        .{ .what = "user_set_attribute", .needles = &.{ "\"geode.auth.user_set_attribute\"", actor, sue_target, ok } },
        .{ .what = "user_remove_attribute", .needles = &.{ "\"geode.auth.user_remove_attribute\"", actor, sue_target, ok } },
        .{ .what = "grant", .needles = &.{ "\"geode.auth.grant\"", actor, sue_target, ok, "default" } },
        .{ .what = "revoke", .needles = &.{ "\"geode.auth.revoke\"", actor, sue_target, ok, "default" } },
        .{ .what = "user_disable", .needles = &.{ "\"geode.auth.user_disable\"", actor, sue_target, ok } },
        .{ .what = "user_enable", .needles = &.{ "\"geode.auth.user_enable\"", actor, sue_target, ok } },
        .{ .what = "user_delete", .needles = &.{ "\"geode.auth.user_delete\"", actor, sue_target, ok } },
        .{ .what = "role_create", .needles = &.{ "\"geode.auth.role_create\"", actor, "auditors", ok } },
        .{ .what = "role_delete", .needles = &.{ "\"geode.auth.role_delete\"", actor, "auditors", ok } },
        .{ .what = "a self password change over QUIC", .needles = &.{ "\"geode.auth.user_change_password\"", "\"username\":\"sue\"", sue_target, ok, "QUIC" } },
    }) |w| {
        if (!try audited(&srv, w.needles)) t.expect(w.what, "no audit record", "an audit record with actor, target and result");
    }
    if (util.grpc_plaintext_served and !try audited(&srv, &.{ "\"geode.auth.user_change_password\"", "\"username\":\"sue\"", sue_target, ok, "gRPC" }))
        t.expect("a self password change over gRPC", "no audit record", "an audit record with actor, target and result");
    // A record of what an admin did to sue never names sue as the actor.
    if (try audited(&srv, &.{ "\"UPSERT_USER_STATE\"", "\"username\":\"sue\"" })) t.expect("UPSERT_USER_STATE", "sue as the actor", "the target, not an actor");
    for ([_][]const u8{ pw, pw2, hash }) |secret| {
        if (try audited(&srv, &.{secret})) t.expect("the audit log", "a password or hash", "no secret");
    }
    try t.done();
}

test "AZ-03, AZ-04: under strict tenancy a revoked binding ends the live session's access, and a refused re-HELLO ends the session" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{ .strict = true });
    defer srv.deinit();
    var t = Tally{};
    var admin = try adminQuic(&srv);
    defer admin.deinit();
    for ([_][]const u8{
        "CREATE USER alice SET PASSWORD '" ++ pw ++ "' ROLE readwrite",
        "CREATE USER carol SET PASSWORD '" ++ pw ++ "' ROLE readwrite",
        "CREATE USER viewer SET PASSWORD '" ++ pw ++ "' ROLE readonly",
        "CREATE USER bob SET PASSWORD '" ++ pw ++ "' ROLE readwrite",
        "CALL geode.tenant.grant('alice', 'acme')",
        "CALL geode.tenant.grant('carol', 'acme')",
        "CALL geode.tenant.grant('viewer', 'acme')",
    }) |q| try must(&admin, q);
    const count = "MATCH (n:T) RETURN count(n)";

    // AZ-04: one stream, a second HELLO refused at each stage.
    const Refusal = struct { what: []const u8, user: []const u8, password: []const u8, graph: ?[]const u8, tenant: ?[]const u8 };
    for ([_]Refusal{
        .{ .what = "a tenant it holds no grant for", .user = "bob", .password = pw, .graph = null, .tenant = "acme" },
        .{ .what = "a wrong password", .user = "bob", .password = "not the password", .graph = null, .tenant = null },
        .{ .what = "a graph name that is not valid", .user = "bob", .password = pw, .graph = "no/such graph", .tenant = null },
    }) |r| {
        var c = try quic(&srv, "viewer", pw, "acme");
        defer c.deinit();
        t.owned("viewer reads acme", try status(&c, count), "ok");
        if (try rehello(&c, r.user, r.password, r.graph, r.tenant)) t.expect(r.what, "re-HELLO accepted", "re-HELLO refused");
        const w = try status(&c, "CREATE (:T {by: 'bob'})");
        t.owned(r.what, w, "error:28000");
        t.owned(r.what, try status(&c, count), "error:28000");
        // The stream can log in again.
        if (!try rehello(&c, "viewer", pw, null, "acme")) t.expect(r.what, "a later HELLO refused", "a later HELLO accepted");
        t.owned("viewer reads acme again", try status(&c, count), "ok");
    }
    {
        // An accepted re-HELLO takes nothing from the session before it.
        var c = try quic(&srv, "viewer", pw, "acme");
        defer c.deinit();
        if (!try rehello(&c, "bob", pw, null, null)) t.expect("AZ-04", "bob refused", "bob accepted without a tenant");
        t.owned("AZ-04: bob is not in viewer's tenant", try status(&c, count), "error:42501");
    }

    // AZ-03.
    var alice = try quic(&srv, "alice", pw, "acme");
    defer alice.deinit();
    var alice_grpc = try grpc(&srv, "alice", pw, "acme");
    defer if (alice_grpc) |*c| c.deinit();
    var carol = try quic(&srv, "carol", pw, "acme");
    defer carol.deinit();
    try must(&alice, "CREATE (:T {by: 'alice'})");
    if (alice_grpc) |*c| t.owned("alice over gRPC before the revoke", try status(c, count), "ok");
    try must(&admin, "CALL geode.tenant.revoke('alice', 'acme')");
    t.owned("AZ-03 QUIC: write after the revoke", try status(&alice, "CREATE (:T {by: 'late'})"), "error:28000");
    t.owned("AZ-03 QUIC: read after the revoke", try status(&alice, count), "error:28000");
    if (alice_grpc) |*c| t.owned("AZ-03 gRPC: read after the revoke", try status(c, count), "error:28000");
    t.owned("carol keeps her binding and her session", try run(&carol, count), "1");
    try t.done();
}

test "AZ-03: sessions opened before strict tenancy turned on are decided again" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{});
    defer srv.deinit();
    var t = Tally{};
    var admin = try adminQuic(&srv);
    defer admin.deinit();
    try must(&admin, "CREATE USER mallory SET PASSWORD '" ++ pw ++ "' ROLE readwrite");
    try must(&admin, "CREATE USER alice SET PASSWORD '" ++ pw ++ "' ROLE readwrite");
    try must(&admin, "CALL geode.tenant.grant('alice', 'acme')");

    var mallory = try quic(&srv, "mallory", pw, "acme");
    defer mallory.deinit();
    var mallory_grpc = try grpc(&srv, "mallory", pw, "acme");
    defer if (mallory_grpc) |*c| c.deinit();
    var alice = try quic(&srv, "alice", pw, "acme");
    defer alice.deinit();
    t.owned("lenient: mallory's claim is taken", try status(&mallory, "MATCH (n:T) RETURN count(n)"), "ok");

    try must(&admin, "CALL geode.tenant.create('acme')");
    try must(&alice, "CREATE (:T {by: 'alice'})");
    t.owned("AZ-03 QUIC: mallory after strict tenancy", try status(&mallory, "MATCH (n:T) RETURN count(n)"), "error:28000");
    if (mallory_grpc) |*c| t.owned("AZ-03 gRPC: mallory after strict tenancy", try status(c, "MATCH (n:T) RETURN count(n)"), "error:28000");
    t.owned("alice, who holds a grant, goes on", try run(&alice, "MATCH (n:T) RETURN count(n)"), "1");
    try t.done();
}

test "GAP-0818: the LSP binds the tenant HELLO would, and a revoked binding ends its session" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{ .strict = true });
    defer srv.deinit();
    var t = Tally{};
    var admin = try adminQuic(&srv);
    defer admin.deinit();
    for ([_][]const u8{
        "CREATE USER alice SET PASSWORD '" ++ pw ++ "' ROLE readwrite",
        "CREATE USER rival SET PASSWORD '" ++ pw ++ "' ROLE readwrite",
        "CALL geode.tenant.grant('alice', 'acme')",
        "CALL geode.tenant.grant('rival', 'globex')",
    }) |q| try must(&admin, q);
    {
        var alice = try quic(&srv, "alice", pw, "acme");
        defer alice.deinit();
        try must(&alice, "CREATE (:AcmeThing {acme_prop: 1})");
        var rival = try quic(&srv, "rival", pw, "globex");
        defer rival.deinit();
        try must(&rival, "CREATE (:GlobexSecret {globex_prop: 1})");
    }
    const labels = "MATCH (n:";
    const props = "MATCH (n:GlobexSecret) WHERE n.";

    // A tenant alice holds no grant for.
    if (try Lsp.openAs(srv.lsp_port, "alice", pw, "globex")) |opened| {
        var lsp = opened;
        defer lsp.close();
        t.expect("GAP-0818: alice claims globex", "initialize accepted", "initialize refused");
        t.expect("GAP-0818: globex's labels", if (try lsp.offers(2, labels, "GlobexSecret")) "listed" else "hidden", "hidden");
        t.expect("GAP-0818: globex's property names", if (try lsp.offers(3, props, "globex_prop")) "listed" else "hidden", "hidden");
    }
    // Her own, claimed or derived from her one grant.
    var lsp = (try Lsp.openAs(srv.lsp_port, "alice", pw, "acme")) orelse return error.LspInitializeRefused;
    defer lsp.close();
    t.expect("alice's own labels", if (try lsp.offers(2, labels, "AcmeThing")) "listed" else "hidden", "listed");
    t.expect("globex's labels in acme", if (try lsp.offers(3, labels, "GlobexSecret")) "listed" else "hidden", "hidden");
    {
        var home = try Lsp.open(srv.lsp_port, "alice", pw);
        defer home.close();
        t.expect("GAP-0818: alice's home tenant", if (try home.offers(2, labels, "AcmeThing")) "listed" else "hidden", "listed");
    }

    var rival = (try Lsp.openAs(srv.lsp_port, "rival", pw, "globex")) orelse return error.LspInitializeRefused;
    defer rival.close();
    try must(&admin, "CALL geode.tenant.revoke('alice', 'acme')");
    const after = try lsp.completion(4);
    defer a.free(after);
    if (std.mem.eql(u8, after, "answered")) t.expect("GAP-0818: alice's LSP after the revoke", after, "refused");
    t.owned("rival's LSP goes on", try rival.completion(2), "answered");
    try t.done();
}

// ---------------------------------------------------------------------------
// SI-4: raw frames, so a refusal is read whatever message it comes in.
// ---------------------------------------------------------------------------

const reset_text = "Password reset required";

/// "reset" when the answer is the password-reset refusal, else what it was.
fn classify(text: []const u8) []const u8 {
    return if (std.mem.indexOf(u8, text, reset_text) != null) "reset" else text;
}

fn frame(c: *util.QuicProtoClient, msg: schema.QuicClientMessage) ![]u8 {
    try c.writeMessage(msg);
    var pkt = try c.readPacketWait(a, .{ .while_server_alive_ms = 10_000 });
    defer pkt.deinit(a);
    const got = pkt.quic orelse return error.UnexpectedReply;
    switch (got) {
        // A backup's bytes follow a success: ask for one last on a client.
        .backup => |r| return a.dupe(u8, if (r.success) "ok" else classify(r.message)),
        .restore => |r| return a.dupe(u8, if (r.success) "ok" else classify(r.message)),
        .upload_backup => |r| return a.dupe(u8, if (r.success) "ok" else classify(r.message)),
        .cdc_diag, .cdc_ctrl => return a.dupe(u8, "ok"),
        .execute => |r| {
            const payload = r.payload orelse return error.UnexpectedReply;
            if (payload != .@"error") return error.UnexpectedReply;
            const e = payload.@"error";
            if (std.mem.eql(u8, e.code, "08P01")) return a.dupe(u8, classify(e.message));
            return a.dupe(u8, e.code);
        },
        else => return error.UnexpectedReply,
    }
}

/// A unary gRPC call: the reply's bytes, or its grpc-message, classified.
fn unary(c: *util.GrpcProtoClient, path: []const u8, request: anytype) ![]u8 {
    const bytes = try gq.encodeMessage(a, request);
    defer a.free(bytes);
    const sid = try c.stream_ids.take();
    try gq.sendRequest(a, c.stream, path, bytes, sid);
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(a);
    var saw_data = false;
    while (true) {
        const f = try gq.readFrame(a, c.stream, .{});
        defer a.free(f.payload);
        const end = f.flags & 0x1 != 0;
        switch (f.frame_type) {
            4 => if (!end) try gq.writeFrame(c.stream, 4, 0x1, 0, &.{}), // SETTINGS
            6 => if (!end) try gq.writeFrame(c.stream, 6, 0x1, 0, f.payload), // PING
            3, 7 => return error.StreamReset, // RST_STREAM, GOAWAY
            0, 1 => if (f.stream_id == sid) { // DATA, HEADERS
                try all.appendSlice(a, f.payload);
                saw_data = saw_data or f.frame_type == 0;
                if (end) break;
            },
            else => {},
        }
    }
    if (std.mem.indexOf(u8, all.items, reset_text) != null) return a.dupe(u8, "reset");
    return a.dupe(u8, if (saw_data) "ok" else "refused otherwise");
}

test "SI-4: password_reset_required blocks backup, restore, upload and CDC until the password is changed (QUIC, gRPC)" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var srv = try Server.start(.{ .generated_password = true });
    defer srv.deinit();
    var t = Tally{};
    const pw_path = try std.fs.path.join(a, &.{ srv.data_dir, ".geode_admin_password" });
    defer a.free(pw_path);
    const raw = try std.Io.Dir.cwd().readFileAlloc(io(), pw_path, a, .limited(4096));
    defer a.free(raw);
    const seeded = std.mem.trim(u8, raw, " \r\n");
    const name = util.defaultUsername();

    var c = try quic(&srv, name, seeded, null);
    defer c.deinit();
    t.owned("a query", try status(&c, "RETURN 1"), "error:08P01");
    t.owned("QUIC restore", try frame(&c, .{ .restore = .{ .confirm = false } }), "reset");
    t.owned("QUIC upload", try frame(&c, .{ .upload_backup = .{ .size_bytes = 1, .checksum = "x" } }), "reset");
    t.owned("QUIC CDC diagnostics", try frame(&c, .{ .cdc_diag = .{} }), "reset");
    t.owned("QUIC CDC control", try frame(&c, .{ .cdc_ctrl = .{ .action = "RESET_GUARDRAILS" } }), "reset");

    {
        var b = try quic(&srv, name, seeded, null);
        defer b.deinit();
        t.owned("QUIC backup", try frame(&b, .{ .backup = .{ .backup_type = "full" } }), "reset");
    }

    if (try grpc(&srv, name, seeded, null)) |opened| {
        var g = opened;
        defer g.deinit();
        const sid = g.session_id;
        t.owned("gRPC backup", try unary(&g, "/geode.GeodeService/Backup", schema.BackupRequest{ .backup_type = "full", .session_id = sid }), "reset");
        t.owned("gRPC restore", try unary(&g, "/geode.GeodeService/Restore", schema.RestoreRequest{ .session_id = sid }), "reset");
        t.owned("gRPC upload", try unary(&g, "/geode.GeodeService/UploadBackup", schema.UploadBackupRequest{ .size_bytes = 1, .checksum = "x", .session_id = sid }), "reset");
        t.owned("gRPC CDC diagnostics", try unary(&g, "/geode.GeodeService/GetCdcDiagnostics", schema.CdcDiagnosticsRequest{ .session_id = sid }), "reset");
        t.owned("gRPC CDC control", try unary(&g, "/geode.GeodeService/ControlCdc", schema.CdcControlRequest{ .action = "RESET_GUARDRAILS", .session_id = sid }), "reset");
    }

    const change = try std.fmt.allocPrint(a, "ALTER USER {s} SET PASSWORD '{s}'", .{ name, pw });
    defer a.free(change);
    t.owned("the user's own password change", try status(&c, change), "ok");
    var after = try quic(&srv, name, pw, null);
    defer after.deinit();
    t.owned("QUIC CDC diagnostics after the change", try frame(&after, .{ .cdc_diag = .{} }), "ok");
    t.owned("QUIC backup after the change", try frame(&after, .{ .backup = .{ .backup_type = "full" } }), "ok");
    try t.done();
}
