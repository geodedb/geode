//! Whom a request acts as when a cluster peer forwards it for a user.
//!
//! Everything a request asks about its user (row policies, the label filters
//! on the finished result, field encryption, per-graph grants, tenant scope,
//! audit, the owner of its changes) reads the session's `ServerState`. So a
//! forwarded request does not pass a second identity along: for as long as the
//! `Scope` lives, the session's user, role, authorization version and tenant
//! ARE the forwarded user's, on QUIC and gRPC alike. `end` gives the peer's
//! back, on every exit of the request.
//!
//! The users of one connection share nothing of its session: each has their own
//! graph, schema, time zone and parameters (`Forwarded.sessions`), starts only
//! on a graph their own login could bind, and an open transaction is its
//! user's alone (`requireOwnTxn`). It keeps that of a bounded number of users
//! (`Forwarded.max_users`), each for as long as they could log in here (`admit`).
//!
//! A result fetched in pages keeps its user (`ServerState.result_identity`):
//! encrypted fields are decided as each page is encoded, in a later request
//! that carries no envelope.

const std = @import("std");
const logging = @import("logging");
const audit = @import("../security/audit.zig");
const server_state = @import("server_state.zig");
const statement_undo = @import("../statement_undo.zig");
const principal_mod = @import("../security/principal.zig");
const user_mgmt = @import("../security/user_management.zig");
const tenant_binding = @import("../security/tenant_binding.zig");
const tenancy = @import("../execution/tenancy.zig");
const principal_derive = @import("../security/principal_derive.zig");
const execution = @import("../execution.zig");
const session_graph = execution.session_graph;
const proto_util = @import("proto_util.zig");
const ServerState = server_state.ServerState;
const log = logging.scoped("acting_identity");

/// A user as a session holds one; the strings are owned.
pub const Identity = struct {
    user: []const u8,
    role: u8,
    auth_version: u64,
    /// The one this server decided on; null: none, as for a login that is bound
    /// to none.
    tenant: ?[]const u8,

    /// `p` is a forwarded principal, which has a name (`forwardedPrincipal`).
    /// Takes `tenant`.
    fn of(state: *const ServerState, p: *const principal_mod.Principal, tenant: ?[]const u8) !Identity {
        errdefer if (tenant) |t| state.allocator.free(t);
        return .{
            .user = try state.allocator.dupe(u8, p.username.?),
            .role = @intFromEnum(roleOf(p)),
            .auth_version = p.auth_version,
            .tenant = tenant,
        };
    }

    /// A user holds one built-in role; without one, none (fail closed).
    fn roleOf(p: *const principal_mod.Principal) user_mgmt.Role {
        return for (p.roles) |name| {
            if (user_mgmt.Role.fromString(name)) |r| break r;
        } else .None;
    }

    // CANARY: REQ=REQ-AUDIT-FORWARDED-IDENTITY; FEATURE="EnvelopeTrustGate"; ASPECT=ForwardedTenantDecided; STATUS=TESTED; TEST=tests/test_audit_forwarded_tenant.zig; OWNER=security; UPDATED=2026-12-24
    /// As at a login of their own (`tenant_binding`): the peer vouches for who
    /// the user is, not for what they may see. The tenant in the envelope is
    /// their claim. The connection's is not theirs; only where no isolation is
    /// promised (strict tenancy off) does it narrow a request that names none.
    /// The caller frees it.
    fn decideTenant(state: *const ServerState, p: *const principal_mod.Principal, asks_again: bool) !?[]const u8 {
        const connections = if (state.session_config) |cfg| cfg.tenant_id else null;
        return tenant_binding.bindSessionTenant(state.allocator, .{
            .principal = if (user_mgmt.isAuthEnabled()) p.username else null,
            .is_admin = roleOf(p) == .Admin,
            .claimed = p.tenant_id orelse if (tenancy.isStrictTenancy()) null else connections,
            .asks_again = asks_again,
        });
    }

    pub fn deinit(self: *const Identity, allocator: std.mem.Allocator) void {
        allocator.free(self.user);
        if (self.tenant) |t| allocator.free(t);
    }
};

/// Whose account a user's state was kept for.
const Login = struct {
    /// `user_mgmt.Standing.number`.
    here: u64 = 0,
    /// The id the peer named, if it did.
    peers: ?u64,
    /// `user_mgmt.authInvalidationEpoch` before `here` was looked up.
    epoch: u64,

    fn sameUser(self: Login, other: Login) bool {
        if (self.peers != null and other.peers != null and self.peers.? != other.peers.?) return false;
        return self.here == other.here;
    }
};

/// What one connection keeps of a user forwarded on it.
const Kept = struct {
    session: execution.SessionState,
    login: Login,
    /// Theirs at the last request that ran, so where their transaction is; owned.
    tenant: ?[]const u8 = null,
    /// `Forwarded.requests` at their last one.
    last_request: u64 = 0,
    /// Their transaction was undone by a time limit or a change to their
    /// account or rights, and they were not told or did not end it yet.
    lost_txn: ?struct { rollback_incomplete: bool } = null,
    /// What they had when the connection stopped keeping them, until an answer
    /// told them or a graph they named made up for it.
    untold: ?Left = null,

    fn deinit(self: *Kept) void {
        self.setTenant(null);
        self.session.deinit();
    }

    /// Takes `tenant`.
    fn setTenant(self: *Kept, tenant: ?[]const u8) void {
        if (self.tenant) |t| self.session.allocator.free(t);
        self.tenant = tenant;
    }

    fn leaves(self: *const Kept) ?Left {
        const s = &self.session;
        if (self.untold == .more or self.lost_txn != null or s.schema != null or s.timezone != null or s.parameters.count() > 0) return .more;
        return if (self.untold != null or s.graph_chosen) .graph else null;
    }
};

/// What a user leaves behind: no more than a graph, which their next request
/// can name, or more.
const Left = enum { graph, more };

/// How many users all connections together may have room to remember in `Away`,
/// and how many they have. Tests set the limit.
pub var away_limit: usize = 1 << 20;
var away_places: std.atomic.Value(usize) = .init(0);

pub fn awayPlaces() usize {
    return away_places.load(.monotonic);
}

/// The users a connection stopped keeping who had left something and are not
/// back: 128 bits of a hash of each. Past `max`, or `away_limit` with the other
/// connections', it names nobody any more, and stands for everybody who is not
/// kept: it may take a user for one who lost something, never the other way
/// round.
const Away = struct {
    users: std.AutoArrayHashMapUnmanaged(u128, Left) = .empty,
    max: usize = 1 << 16,
    full: bool = false,
    /// Its share of `away_places`.
    places: usize = 0,

    fn key(user: []const u8, login: Login) u128 {
        var h: std.crypto.hash.Blake3 = .init(.{});
        h.update(std.mem.asBytes(&login.here));
        h.update(user);
        var out: [16]u8 = undefined;
        h.final(&out);
        return @bitCast(out);
    }

    fn note(self: *Away, allocator: std.mem.Allocator, user: []const u8, login: Login, left: Left) !void {
        if (self.full) return;
        const k = key(user, login);
        if (!self.users.contains(k) and (self.users.count() >= self.max or !try self.makeRoom(allocator))) {
            self.deinit(allocator);
            self.full = true;
            return;
        }
        self.users.putAssumeCapacity(k, left);
    }

    /// False: the connections have taken all there is. A place stays taken when
    /// its user is back, as the memory does.
    fn makeRoom(self: *Away, allocator: std.mem.Allocator) !bool {
        try self.users.ensureUnusedCapacity(allocator, 1);
        const more = self.users.capacity() - self.places;
        self.places += more;
        return more == 0 or away_places.fetchAdd(more, .monotonic) + more <= away_limit;
    }

    fn deinit(self: *Away, allocator: std.mem.Allocator) void {
        _ = away_places.fetchSub(self.places, .monotonic);
        self.places = 0;
        self.users.clearAndFree(allocator);
    }

    /// `user` is kept again, and what they left is theirs to know (`Kept.untold`).
    fn take(self: *Away, user: []const u8, login: Login) ?Left {
        if (self.full) return .more;
        if (self.users.count() == 0) return null;
        return if (self.users.fetchSwapRemove(key(user, login))) |e| e.value else null;
    }
};

// CANARY: REQ=REQ-AUDIT-FORWARDED-IDENTITY; FEATURE="EnvelopeTrustGate"; ASPECT=EffectiveIdentity; STATUS=TESTED; TEST=tests/test_audit_forwarded_reads.zig; OWNER=security; UPDATED=2026-12-23
// CANARY: REQ=REQ-AUDIT-FORWARDED-IDENTITY; FEATURE="EnvelopeTrustGate"; ASPECT=ForwardedUsersBounded; STATUS=TESTED; TEST=tests/test_audit_forwarded_limits.zig; OWNER=security; UPDATED=2026-12-24
/// What a session holds of the users a peer forwards on it.
pub const Forwarded = struct {
    /// Whose the open or aborted transaction is; null: the session's own
    /// user's. Means nothing while there is none.
    txn_holder: ?[]const u8 = null,
    /// By user name. While a user is acted as, their place holds the peer's
    /// session.
    sessions: std.StringHashMapUnmanaged(Kept) = .empty,
    max_users: usize = 256,
    requests: u64 = 0,
    away: Away = .{},

    pub fn deinit(self: *Forwarded, allocator: std.mem.Allocator) void {
        self.setHolder(allocator, null);
        var it = self.sessions.iterator();
        while (it.next()) |e| {
            allocator.free(e.key_ptr.*);
            e.value_ptr.deinit();
        }
        self.sessions.deinit(allocator);
        self.away.deinit(allocator);
        const max_users = self.max_users;
        const max_away = self.away.max;
        self.* = .{ .max_users = max_users, .away = .{ .max = max_away } };
    }

    fn setHolder(self: *Forwarded, allocator: std.mem.Allocator, holder: ?[]const u8) void {
        if (self.txn_holder) |h| allocator.free(h);
        self.txn_holder = holder;
    }

    /// The transaction of `state` was undone: if it was a forwarded
    /// user's, they are told at their next statement and stand in nobody's way.
    /// False: it was the session's own.
    pub fn loseTransaction(self: *Forwarded, state: *ServerState) bool {
        const holder = self.txn_holder orelse return false;
        // Kept for as long as they hold one (`dropLongestIdle`).
        const kept = self.sessions.getPtr(holder) orelse return false;
        kept.lost_txn = .{ .rollback_incomplete = state.takeRollbackIncomplete() };
        self.setHolder(state.allocator, null);
        return true;
    }

    /// What is kept of `user`, who starts afresh if that is nothing.
    fn keep(self: *Forwarded, state: *const ServerState, user: []const u8, login: Login) !*Kept {
        const allocator = state.allocator;
        self.requests += 1;
        if (self.sessions.getPtr(user)) |kept| {
            kept.last_request = self.requests;
            return kept;
        }
        if (self.sessions.count() >= self.max_users) try self.dropLongestIdle(state);
        const key = try allocator.dupe(u8, user);
        errdefer allocator.free(key);
        try self.sessions.put(allocator, key, .{ .session = .init(allocator), .login = login, .last_request = self.requests });
        const kept = self.sessions.getPtr(user).?;
        kept.untold = self.away.take(user, login);
        return kept;
    }

    /// Not one with a transaction or a result to fetch.
    fn dropLongestIdle(self: *Forwarded, state: *const ServerState) !void {
        const reading = if (state.result_identity) |*id| id.user else "";
        var idlest: ?std.StringHashMapUnmanaged(Kept).Entry = null;
        var it = self.sessions.iterator();
        while (it.next()) |e| {
            const user = e.key_ptr.*;
            if (std.mem.eql(u8, user, self.txn_holder orelse "") or std.mem.eql(u8, user, reading)) continue;
            if (idlest == null or e.value_ptr.last_request < idlest.?.value_ptr.last_request) idlest = e;
        }
        const e = idlest orelse return error.TooManyForwardedUsers;
        if (e.value_ptr.leaves()) |left| try self.away.note(state.allocator, e.key_ptr.*, e.value_ptr.login, left);
        self.remove(state.allocator, e);
    }

    fn remove(self: *Forwarded, allocator: std.mem.Allocator, e: std.StringHashMapUnmanaged(Kept).Entry) void {
        const key = e.key_ptr.*;
        e.value_ptr.deinit();
        self.sessions.removeByPtr(e.key_ptr);
        allocator.free(key);
    }
};

/// The rule of a login of their own: a user who is disabled or was dropped on
/// this server is refused, whoever vouches for them (error.ForwardedUserRefused),
/// an open transaction undone and a result dropped. The rest waits, unseen, for
/// the same account to go on, which is then told of the transaction
/// (`Kept.lost_txn`); nothing stays for another account of the name. A user this
/// server never knew is whom the peer says. Looked up again only after a change to a user.
/// `peers_id`: the envelope's user id, if there is one.
fn admit(state: *ServerState, user: []const u8, peers_id: ?u64) !Login {
    const kept = state.forwarded.sessions.getPtr(user);
    const before: ?Login = if (kept) |k| k.login else null;
    var login: Login = .{ .peers = peers_id orelse if (before) |l| l.peers else null, .epoch = user_mgmt.authInvalidationEpoch() };
    if (before != null and before.?.epoch == login.epoch) {
        login.here = before.?.here;
    } else if (user_mgmt.isAuthEnabled()) {
        const standing = user_mgmt.standing(user) catch |err| {
            log.warn("could not look up a forwarded user", &.{logging.Attr.string("error", @errorName(err))});
            return error.AuthUnavailable;
        };
        login.here = standing.number();
        if (standing == .refused) {
            if (before != null and before.?.sameUser(login)) undo(state, user) else forget(state, user);
            return error.ForwardedUserRefused;
        }
    }
    if (kept) |k| {
        if (k.login.sameUser(login)) k.login = login else forget(state, user);
    }
    return login;
}

/// The transaction and the result of `user` end, whose name may be the holder's
/// or the result's own copy.
fn undo(state: *ServerState, user: []const u8) void {
    const holds = state.txnHeld() and std.mem.eql(u8, state.forwarded.txn_holder orelse "", user);
    const reads = if (state.result_identity) |*id| std.mem.eql(u8, id.user, user) else false;
    if (holds) {
        state.noteAbortReason("access_lost");
        state.undoTransaction();
    } else if (reads) state.resetResult();
}

/// Nothing of `user` stays, and nobody is left to be told.
fn forget(state: *ServerState, user: []const u8) void {
    const e = state.forwarded.sessions.getEntry(user) orelse return;
    undo(state, e.key_ptr.*);
    state.result_undone = false;
    state.forwarded.remove(state.allocator, e);
}

/// An open transaction whose forwarded user may no longer log in here is undone
/// now, not at a next request of theirs: it keeps the others out.
pub fn endRevokedTransaction(state: *ServerState) void {
    if (!state.txnHeld()) return;
    const holder = state.forwarded.txn_holder orelse return;
    _ = admit(state, holder, null) catch |err| {
        // Refused: it is undone. Not to be looked up: asked again next time.
        log.debug("the user of an open transaction may not go on", &.{logging.Attr.string("error", @errorName(err))});
    };
}

/// Refuse whoever is not the user of the session's open transaction, or of the
/// aborted one nobody ended yet. `user`: the forwarded one; null: the session's
/// own, as in a message that carries no envelope.
pub fn requireOwnTxn(state: *ServerState, user: ?[]const u8) error{TransactionOfAnotherUser}!void {
    if (!state.in_txn and !state.txn_aborted) return;
    const holder = state.forwarded.txn_holder;
    if (holder == null and user == null) return;
    if (holder == null or user == null or !std.mem.eql(u8, holder.?, user.?)) {
        state.request_refused = true;
        return error.TransactionOfAnotherUser;
    }
}

/// `ServerState.in_txn` was just set for the session's own user.
pub fn ownTxnBegan(state: *ServerState) void {
    state.forwarded.setHolder(state.allocator, null);
}

pub const Scope = struct {
    state: *ServerState,
    /// The peer's own; null: the request is not forwarded.
    peer: ?Peer = null,

    const Peer = struct {
        user: ?[]const u8,
        role: ?u8,
        auth_version: u64,
        auth_validation_epoch: u64,
        password_reset_required: bool,
        tenant: ?[]const u8,
        thread_user: u64,
        current_graph: ?[]const u8,
        /// Holds the peer's session until `end`.
        kept: *Kept,
        /// The user has yet to end a transaction that was undone.
        lost_txn: bool = false,
        /// For a statement: the user's name, for the transaction it may leave
        /// open, and the graph it started on, which their principal borrows.
        holder: ?[]const u8 = null,
        start_graph: ?[]const u8 = null,
    };

    /// The request, or a page of its result, is over. Whatever the statement
    /// did to the session's user meanwhile was the forwarded one's.
    pub fn end(self: *Scope) void {
        const state = self.state;
        state.noteTxnUse();
        const peer = self.peer orelse return;
        self.peer = null;
        if (state.authenticated_user) |u| state.allocator.free(u);
        state.authenticated_user = peer.user;
        state.authenticated_role = peer.role;
        state.authenticated_auth_version = peer.auth_version;
        state.authenticated_auth_validation_epoch = peer.auth_validation_epoch;
        state.password_reset_required = peer.password_reset_required;
        const cfg = &state.session_config.?;
        if (cfg.tenant_id) |t| state.allocator.free(t);
        cfg.tenant_id = peer.tenant;
        if (state.current_graph) |g| state.allocator.free(g);
        state.current_graph = peer.current_graph;
        state.acting = null;
        std.mem.swap(execution.SessionState, &state.exec_session.?, &peer.kept.session);
        if (peer.start_graph) |g| state.allocator.free(g);
        state.may_only_end_txn = false;
        if (peer.lost_txn and state.txn_aborted) {
            state.txn_aborted = false;
            peer.kept.lost_txn = .{ .rollback_incomplete = state.takeRollbackIncomplete() };
        }
        if (peer.holder) |h| {
            const holds = state.in_txn or state.txn_aborted;
            state.forwarded.setHolder(state.allocator, if (holds) h else null);
            if (!holds) state.allocator.free(h);
        }
        _ = statement_undo.swapThreadUser(peer.thread_user);
        state.installRequestThreadState();
    }
};

/// For an Execute, after the session was validated and before anything reads
/// its user: drop the last statement's result, act as `forwarded` (null: as the
/// session's own user), and keep it with the result the statement leaves.
/// `p.tenant_id` and `p.active_graph` become the tenant and the graph the
/// request runs in. They borrow from the scope: `p` must not outlive it.
/// On an error, `refusal`'s included, the session is as it was, but for what
/// `admit`, `requireTxnGraph` or `whereTheyAre` took from a user who may not go on.
pub fn begin(state: *ServerState, forwarded: ?*principal_mod.Principal) !Scope {
    errdefer state.request_refused = true;
    endRevokedTransaction(state);
    const p = forwarded orelse {
        try requireOwnTxn(state, null);
        ownTxnBegan(state); // Should the statement begin one.
        state.resetResult();
        state.result_undone = false;
        return .{ .state = state };
    };
    const allocator = state.allocator;
    const login = try admitRequest(state, p.username.?, p.user_id);
    try requireOwnTxn(state, p.username);
    try requireTxnGraph(state, p);
    var only_ends = false;
    var refused = false;
    const decided = Identity.decideTenant(state, p, false) catch |err| none: {
        if (err != error.TenantBindingRefused) return err;
        refused = true;
        break :none null;
    };
    const tenant = if (!refused and (hasChanges(state) or !leavesTenant(state, p, decided))) decided else theirs: {
        const place = whereTheyAre(state, p);
        if (place == .theirs and !refused) break :theirs decided;
        if (decided) |t| allocator.free(t);
        if (place != .lost_before) return error.TenantBindingRefused;
        only_ends = true;
        break :theirs null;
    };
    const id = try Identity.of(state, p, tenant);
    errdefer id.deinit(allocator);
    p.tenant_id = id.tenant;
    const kept = try state.forwarded.keep(state, id.user, login);
    if (kept.untold == .more or (kept.untold != null and p.active_graph == null)) {
        // This answer tells them. No other ends it: not a refusal above or below.
        kept.untold = null;
        return error.ForwardedStateDropped;
    }
    const session = &kept.session;
    const start = startingGraph(state, session, p) catch |err| theirs: {
        if (err != error.Unauthorized or whereTheyAre(state, p) != .lost_before) return err;
        only_ends = true;
        p.active_graph = null;
        break :theirs session.graph;
    };
    const start_graph = if (start) |g| try allocator.dupe(u8, g) else null;
    errdefer if (start_graph) |g| allocator.free(g);
    const chosen = session.graph_chosen or p.active_graph != null;
    try session_graph.set(session, start_graph);
    session.graph_chosen = chosen;
    kept.untold = null;
    const holder = try allocator.dupe(u8, id.user);
    errdefer allocator.free(holder);
    const runs_in = if (id.tenant) |t| try allocator.dupe(u8, t) else null;
    errdefer if (runs_in) |t| allocator.free(t);
    var scope = try actAs(state, &id, kept);
    scope.peer.?.holder = holder;
    scope.peer.?.start_graph = start_graph;
    if (only_ends) {
        if (runs_in) |t| allocator.free(t);
    } else kept.setTenant(runs_in);
    state.may_only_end_txn = only_ends;
    state.resetResult();
    state.result_undone = false;
    state.result_identity = id;
    if (kept.lost_txn) |lost| {
        // For this statement, as after a failed one: only the end of the
        // transaction runs.
        kept.lost_txn = null;
        scope.peer.?.lost_txn = true;
        state.txn_aborted = true;
        state.txn_rollback_incomplete = lost.rollback_incomplete;
    }
    p.tenant_id = state.session_config.?.tenant_id;
    p.active_graph = start_graph;
    return scope;
}

// CANARY: REQ=REQ-AUDIT-FORWARDED-IDENTITY; FEATURE="EnvelopeTrustGate"; ASPECT=ForwardedSessionPerUser; STATUS=TESTED; TEST=tests/test_audit_forwarded_session.zig; OWNER=security; UPDATED=2026-12-24
/// The graph the envelope names, else the one the user last chose on this
/// connection, else the connection's; checked as at a login of their own,
/// which never creates one here. Never another in place of a refused one.
fn startingGraph(state: *const ServerState, session: *const execution.SessionState, p: *const principal_mod.Principal) !?[]const u8 {
    const principal = session_graph.requestPrincipal(p);
    if (p.active_graph) |named| {
        const catalog = try execution.ensureCatalogInstance(state.allocator);
        try session_graph.requireWritable(principal, catalog, named);
        return named;
    }
    const connections = if (state.exec_session) |s| s.graph else state.current_graph;
    const graph = (if (session.graph_chosen) session.graph else connections) orelse return null;
    if (!session_graph.mayBind(principal, graph)) return error.Unauthorized;
    return graph;
}

// CANARY: REQ=REQ-AUDIT-FORWARDED-IDENTITY; FEATURE="EnvelopeTrustGate"; ASPECT=RevokedTransactionGraph; STATUS=TESTED; TEST=tests/test_audit_forwarded_limits.zig; OWNER=security; UPDATED=2026-12-24
/// `p`'s user holds the open transaction, if there is one. If they may no
/// longer bind the graph it changed, in every tenant it changed it in, it is
/// undone and the request refused, wherever that would run: a COMMIT would
/// store the changes. When that cannot be told the request is refused too, and
/// the transaction stays.
fn requireTxnGraph(state: *ServerState, p: *const principal_mod.Principal) !void {
    if (!state.in_txn) return;
    const graph = state.txn_graph orelse return;
    const kept = for (state.txn_tenants.items) |tenant| {
        var there = p.*;
        there.active_graph = null;
        there.tenant_id = if (tenant.len > 0) tenant else null;
        if (!try allowedTenant(state, &there)) break false;
        defer if (there.tenant_id) |t| state.allocator.free(t);
        if (!session_graph.mayBind(session_graph.requestPrincipal(&there), graph)) break false;
    } else true;
    if (kept) return;
    state.noteAbortReason("access_lost");
    state.undoTransaction();
    return error.TransactionGraphLost;
}

/// Whether `there`'s user may use the tenant it claims, which becomes the one
/// decided on; the caller frees it.
fn allowedTenant(state: *const ServerState, there: *principal_mod.Principal) !bool {
    there.tenant_id = Identity.decideTenant(state, there, true) catch |err| return if (err == error.TenantBindingRefused) false else err;
    return true;
}

// CANARY: REQ=REQ-AUDIT-FORWARDED-IDENTITY; FEATURE="EnvelopeTrustGate"; ASPECT=RevokedWhereTheirTransactionIs; STATUS=TESTED; TEST=tests/test_audit_forwarded_limits.zig; OWNER=security; UPDATED=2026-12-24
/// `p`'s request was refused for its graph or tenant, or is in another tenant
/// than their last. If its user may no longer go on where their transaction is,
/// whatever this request named, the transaction is undone now: they could not
/// end it, and it keeps the others out. One that changed something is in the
/// tenants it did so in (`requireTxnGraph` has just let it be), whatever tenant
/// they were in last; the graph they were last on still counts, as a request
/// that names none starts there.
fn whereTheyAre(state: *ServerState, p: *const principal_mod.Principal) Place {
    const kept = state.forwarded.sessions.getPtr(p.username.?) orelse return .theirs;
    if (kept.lost_txn == null and !state.txnHeld()) return .theirs;
    const stays = mayStay(state, p, kept) catch |err| {
        log.warn("could not tell whether a forwarded user may go on with their transaction", &.{logging.Attr.string("error", @errorName(err))});
        return .theirs;
    };
    if (stays) return .theirs;
    if (kept.lost_txn != null) return .lost_before;
    state.noteAbortReason("access_lost");
    state.undoTransaction();
    return .lost_now;
}

const Place = enum {
    /// Or they have no transaction.
    theirs,
    lost_now,
    /// The transaction was undone before: the request may run, only to tell them
    /// or to end it (`ServerState.may_only_end_txn`).
    lost_before,
};

/// The open transaction changed something: `requireTxnGraph` judges it, and a
/// request that may run where it says may go on with it.
fn hasChanges(state: *const ServerState) bool {
    return state.in_txn and state.txn_graph != null;
}

fn leavesTenant(state: *const ServerState, p: *const principal_mod.Principal, tenant: ?[]const u8) bool {
    const kept = state.forwarded.sessions.getPtr(p.username.?) orelse return false;
    const last = kept.tenant orelse return tenant != null;
    return !std.mem.eql(u8, last, tenant orelse return true);
}

/// A tenant the open transaction changed something in.
fn txnTenant(state: *const ServerState) ?[]const u8 {
    if (state.txn_tenants.items.len == 0) return null;
    const first = state.txn_tenants.items[0];
    return if (first.len > 0) first else null;
}

/// Whether `p`'s user may still use the tenant and the graph of `kept`; the
/// graph of their open transaction was asked for (`requireTxnGraph`).
fn mayStay(state: *const ServerState, p: *const principal_mod.Principal, kept: *const Kept) !bool {
    var there = p.*;
    there.active_graph = null;
    there.tenant_id = if (hasChanges(state)) txnTenant(state) else kept.tenant;
    if (!try allowedTenant(state, &there)) return false;
    defer if (there.tenant_id) |t| state.allocator.free(t);
    _ = startingGraph(state, &kept.session, &there) catch |err| return if (err == error.Unauthorized) false else err;
    return true;
}

pub const Refusal = struct { code: []const u8, message: []const u8 };

/// The answer to a request `begin` or `beginPage` refused with `err`; null: not
/// a refusal.
pub fn refusal(err: anyerror) ?Refusal {
    switch (err) {
        error.TenantBindingRefused, error.TenantBindingUnverified => return .{ .code = "42501", .message = tenant_binding.refusalMessage(err) },
        error.Unauthorized => return .{ .code = "42501", .message = "Access denied: the forwarded user may not bind the graph the request starts on" },
        error.TransactionGraphLost => return .{ .code = "42501", .message = "Access denied: the forwarded user may no longer bind the graph their open transaction changed, or a tenant it changed; the request was not run and the transaction was undone. End it with ROLLBACK" },
        error.ForwardedUserRefused => return .{ .code = "28000", .message = "The forwarded user is disabled or was dropped on this server; the request was not run" },
        error.ForwardedStateDropped => return .{ .code = "55000", .message = "The request was not run: this connection has forwarded too many users to keep them all, and dropped the graph, schema, time zone, parameters or undone transaction it held for this one. They start afresh at their next request; name the graph in it and set the rest again" },
        error.TooManyForwardedUsers => return .{ .code = "53300", .message = "This connection keeps too many forwarded users, each with an open transaction or result; use another connection" },
        error.TransactionOfAnotherUser, error.TransactionAborted, error.InternalGraph, error.GraphNotFound, error.AuthUnavailable => {},
        else => return null,
    }
    const info = proto_util.mapError(err);
    return .{ .code = info.code, .message = info.message };
}

/// For a page of the session's result, after the session was validated: act as
/// the user whose statement it is. Refused while another's transaction is open,
/// whose changes a scan would read; the result stays.
pub fn beginPage(state: *ServerState) !Scope {
    errdefer state.request_refused = true;
    endRevokedTransaction(state);
    if (state.result_undone) return error.TransactionAborted;
    if (state.result_identity) |*id| _ = try admitRequest(state, id.user, null);
    const identity = if (state.result_identity) |*id| id else null;
    try requireOwnTxn(state, if (identity) |id| id.user else null);
    const scope: Scope = if (identity) |id| scope: {
        // Kept for as long as there is a result of theirs.
        const kept = state.forwarded.sessions.getPtr(id.user) orelse return error.ForwardedStateDropped;
        const role = [_][]const u8{@tagName(@as(user_mgmt.Role, @enumFromInt(id.role)))};
        const p = principal_derive.derivePrincipal(.{
            .username = id.user,
            .role_names = &role,
            .tenant_id = id.tenant,
            .active_graph = null,
            .auth_version = id.auth_version,
            .auth_method = .password,
            .source = .internal_service,
        });
        try requireTxnGraph(state, &p);
        break :scope try actAs(state, id, kept);
    } else .{ .state = state };
    // A scan's context points at the user, principal and session state of the
    // request that began it, which is over. Without a principal, encrypted
    // fields are decided by the thread's request context, which is this one.
    if (state.active_node_scan_stream) |*stream| {
        const ctx = &stream.exec_context;
        ctx.principal = null;
        ctx.user = state.authenticated_user;
        ctx.role = if (state.authenticated_role) |r| @as(user_mgmt.Role, @enumFromInt(r)) else null;
        ctx.tenant_id = if (state.session_config) |cfg| cfg.tenant_id else null;
        ctx.fle_role = state.effectiveFleRole();
        ctx.session_state = if (state.exec_session) |*s| s else null;
    }
    return scope;
}

/// `admit`, with an audit record of a refusal, as of a refused login.
fn admitRequest(state: *ServerState, user: []const u8, peers_id: ?u64) !Login {
    // `user` may be the result's copy, which goes with the refusal.
    const name = try state.allocator.dupe(u8, user);
    defer state.allocator.free(name);
    return admit(state, name, peers_id) catch |err| {
        if (err == error.ForwardedUserRefused) audit.logSecurityGraphEvent(state.allocator, .{
            .event_type = .authentication_failure,
            .action = "FORWARDED_IDENTITY",
            .username = name,
            .details = "the user is disabled or was dropped here",
            .result_failure = true,
        });
        return err;
    };
}

/// The scope holds copies: `resetResult` frees `id` within it. `kept` is
/// `id`'s in `state.forwarded`, which stays as it is until `end`.
fn actAs(state: *ServerState, id: *const Identity, kept: *Kept) !Scope {
    const session = &kept.session;
    const user = try state.allocator.dupe(u8, id.user);
    errdefer state.allocator.free(user);
    const tenant = if (id.tenant) |t| try state.allocator.dupe(u8, t) else null;
    errdefer if (tenant) |t| state.allocator.free(t);
    const graph = if (session.graph) |g| try state.allocator.dupe(u8, g) else null;
    if (state.exec_session == null) state.exec_session = .init(state.allocator);
    if (state.session_config == null) state.session_config = server_state.SessionConfiguration.init(state.allocator);
    const cfg = &state.session_config.?;
    const peer: Scope.Peer = .{
        .user = state.authenticated_user,
        .role = state.authenticated_role,
        .auth_version = state.authenticated_auth_version,
        .auth_validation_epoch = state.authenticated_auth_validation_epoch,
        .password_reset_required = state.password_reset_required,
        .tenant = cfg.tenant_id,
        .thread_user = statement_undo.setThreadUser(user),
        .current_graph = state.current_graph,
        .kept = kept,
    };
    state.acting = .{
        .peer = .{ .user = peer.user, .role = peer.role, .account_id = state.authenticated_account_id, .auth_version = peer.auth_version, .tenant = peer.tenant },
        .account = kept.login.here,
    };
    state.authenticated_user = user;
    state.authenticated_role = id.role;
    state.authenticated_auth_version = id.auth_version;
    cfg.tenant_id = tenant;
    state.current_graph = graph;
    std.mem.swap(execution.SessionState, &state.exec_session.?, session);
    state.installRequestThreadState();
    return .{ .state = state, .peer = peer };
}
