//! The audit records of a statement on an audited graph (GEODE_AUDIT_GRAPHS),
//! written for the QUIC and gRPC handlers alike.
//!
//! A statement that changes something is recorded before it runs (result
//! `partial`, details.phase `started`) and refused when that record cannot be
//! written, so nothing changes an audited graph without a trace. Every
//! statement is recorded when it has been answered, refusals and failures
//! included. That record can no longer refuse anything: when it cannot be
//! written the log is marked degraded and the server logs an error.
//!
//! The log of a graph is for those who have access to it. What a user without
//! any asks of it, or a client that has not logged in, is recorded in the log
//! of `__geode_security`, and limited there (`audit_refusals.zig`): refusals
//! can neither use up the graph's size limit nor fill a log.
//!
//! A record never holds the statement's text, its literals or its parameters.
//! docs/AUDIT_LOGGING.md, "Statement auditing".

const std = @import("std");
const cb = @import("crypto_backend");
const ast = @import("../gql/ast.zig");
const audit_mod = @import("../security/audit.zig");
const audit_refusals = @import("../security/audit_refusals.zig");
const gps = @import("../security/gps.zig");
const principal_derive = @import("../security/principal_derive.zig");
const user_mgmt = @import("../security/user_management.zig");
const graph_gate = @import("../execution/session_graph.zig");
const graph_store = @import("../graph_store.zig");
const query_traits = @import("../query/query_traits.zig");
const write_walk = @import("../execution/write_walk.zig");
const server_state = @import("server_state.zig");
const logging = @import("logging");
const log = logging.scoped("audit");
const Attr = logging.Attr;

const Actions = @FieldType(query_traits.StatementPlan, "actions");

/// The statement this thread is serving, for `noteError`.
threadlocal var t_statement: ?*Statement = null;

/// How records name a session: 16 hex characters of its id's SHA-256. The id
/// itself opens the session to whoever knows it (gRPC).
pub fn sessionTag(session_id: []const u8) [16]u8 {
    var digest: [32]u8 = undefined;
    _ = cb.Hash.digest(.sha256, session_id, &digest) catch return @splat(0);
    return std.fmt.bytesToHex(digest[0..8].*, .lower);
}

/// Statements and transactions are numbered from the clock, so a number is
/// not used again after a restart.
var next_number: std.atomic.Value(u64) = .init(0);

fn newNumber() [16]u8 {
    if (next_number.load(.monotonic) == 0) {
        _ = next_number.cmpxchgStrong(0, @as(u64, @intCast(@max(nowMs(), 1))) << 20, .monotonic, .monotonic);
    }
    var out: [16]u8 = undefined;
    std.mem.writeInt(u64, out[0..8], next_number.fetchAdd(1, .monotonic), .big);
    return std.fmt.bytesToHex(out[0..8].*, .lower);
}

/// An error answer with SQLSTATE `code` is being built on this thread.
pub fn noteError(code: []const u8) void {
    const s = t_statement orelse return;
    if (code.len == 5) s.code = code[0..5].*;
}

/// The statement this thread serves produced `n` rows.
pub fn noteRows(n: usize) void {
    const s = t_statement orelse return;
    s.rows = n;
}

// CANARY: REQ=REQ-AUDIT-SI2-GRPC-QUERY-AUDIT; FEATURE="Audit"; ASPECT=StatementRecord; STATUS=TESTED; TEST=tests/test_audit_transport.zig; OWNER=security; UPDATED=2026-12-22
/// One statement's records. The handlers keep it on the stack:
///
///     var audited: Statement = undefined;
///     audited.begin(gpa, state, graph);
///     defer audited.end();
///
/// With no audited graph `begin` reads one field, and the rest return at once.
pub const Statement = struct {
    /// null: nothing is audited.
    arena: ?std.heap.ArenaAllocator,
    state: *server_state.ServerState,
    /// Pairs the records of one statement.
    number: [16]u8 = @splat('0'),
    /// The transaction it runs in; null outside one.
    txn: ?[16]u8 = null,
    rows: ?usize = null,
    user: []const u8 = "",
    tenant: ?[]const u8 = null,
    session: [16]u8 = @splat(0),
    targets: std.ArrayList(Target) = .empty,
    kind: []const u8 = "Unparsed",
    actions: Actions = .{},
    code: ?[5]u8 = null,
    /// A record cannot be written, or the log has reached its size limit.
    unavailable: bool = false,
    /// START TRANSACTION, COMMIT.
    starts_txn: bool = false,
    commits: bool = false,
    /// It moves to graphs and does nothing on the one it begins on.
    only_moves: bool = false,
    /// It is a COMMIT or ROLLBACK and nothing else.
    only_ends_txn: bool = false,
    /// The transaction was rolled back because its COMMIT cannot be recorded.
    commit_refused: bool = false,
    /// Refusals like this one that are counted and not recorded.
    suppressed: u64 = 0,

    const Target = struct {
        /// The graph whose log takes the records.
        log_of: []const u8,
        /// The graph they are about.
        graph: []const u8,
        logger: ?*audit_mod.AuditLogger = null,
        /// Works on the graph's store without a right on the graph.
        acts: bool = false,
        /// Named by the statement, not a graph whose data its session works
        /// on: a role that reads every graph does not make it the user's.
        named: bool = false,
        /// What the statement asks of it: one of the few words set here, for
        /// the limit on refusals.
        asked: []const u8 = "Statement",
        /// The statement was let through to work on it.
        ran: bool = false,
        /// The user may record in the graph's log; null: not decided yet.
        has_access: ?bool = null,
    };

    /// `graph` is the session's graph: a statement refused before its own
    /// graphs are known is recorded there.
    pub fn begin(self: *Statement, gpa: std.mem.Allocator, state: *server_state.ServerState, graph: []const u8) void {
        self.* = .{ .arena = null, .state = state };
        const adapter = graph_store.getGlobalAdapter() orelse return;
        if (adapter.audit_graphs.len == 0) return;
        self.arena = .init(gpa);
        self.number = newNumber();
        self.session = state.audit_session;
        self.copyRequest(state, graph) catch {
            self.unavailable = true;
        };
        t_statement = self;
    }

    /// Copies: the statement can free the session's strings.
    fn copyRequest(self: *Statement, state: *const server_state.ServerState, graph: []const u8) !void {
        const a = self.arena.?.allocator();
        self.user = try a.dupe(u8, state.authenticated_user orelse "");
        if (state.session_config) |cfg| if (cfg.tenant_id) |tid| {
            self.tenant = try a.dupe(u8, tid);
        };
        try self.addTarget(graph, graph);
    }

    // CANARY: REQ=REQ-AUDIT-FORWARDED-IDENTITY; FEATURE="Audit"; ASPECT=ForwardedStatementRecord; STATUS=TESTED; TEST=tests/test_audit_forwarded_records.zig; OWNER=security; UPDATED=2026-12-24
    /// A cluster peer sends the statement for `user`: until it is let through
    /// (`acting`), it is one of somebody without a right on the graph.
    pub fn forwardedFor(self: *Statement, user: []const u8) void {
        if (self.arena == null) return;
        self.tenant = null;
        for (self.targets.items) |*t| t.has_access = false;
        self.user = self.arena.?.allocator().dupe(u8, user) catch {
            self.unavailable = true;
            return;
        };
    }

    /// The session now acts as the user of `forwardedFor`, on `graph`.
    pub fn acting(self: *Statement, graph: []const u8) void {
        if (self.arena == null) return;
        self.targets.clearRetainingCapacity();
        self.copyRequest(self.state, graph) catch {
            self.unavailable = true;
        };
    }

    /// Before the session is the peer's again, whose rights are not the user's.
    pub fn decideAccess(self: *Statement) void {
        if (self.arena == null) return;
        for (self.targets.items) |*t| if (t.has_access == null) {
            t.has_access = self.hasAccess(t);
        };
    }

    fn addTarget(self: *Statement, log_of: []const u8, graph: []const u8) !void {
        for (self.targets.items) |t| {
            if (std.mem.eql(u8, t.log_of, log_of) and std.mem.eql(u8, t.graph, graph)) return;
        }
        const a = self.arena.?.allocator();
        try self.targets.append(a, .{ .log_of = try a.dupe(u8, log_of), .graph = try a.dupe(u8, graph) });
    }

    /// The statement is `program`, under `plan`, on `lock_graph`.
    pub fn parsed(
        self: *Statement,
        program: *const ast.Program,
        plan: *const query_traits.StatementPlan,
        lock_graph: []const u8,
        session_graph: []const u8,
        home_graph: []const u8,
    ) void {
        if (self.arena == null) return;
        self.describe(program, plan, lock_graph, session_graph, home_graph) catch {
            self.unavailable = true;
        };
    }

    fn describe(
        self: *Statement,
        program: *const ast.Program,
        plan: *const query_traits.StatementPlan,
        lock_graph: []const u8,
        session_graph: []const u8,
        home_graph: []const u8,
    ) !void {
        const a = self.arena.?.allocator();
        self.actions = plan.actions;
        var kind: std.ArrayList(u8) = .empty;
        for (program.statements, 0..) |*stmt, i| {
            if (i == max_kinds) {
                try kind.appendSlice(a, ", ...");
                break;
            }
            if (i > 0) try kind.appendSlice(a, ", ");
            try kind.appendSlice(a, @tagName(stmt.*));
        }
        self.kind = kind.items;
        const control = query_traits.transactionControl(program);
        self.starts_txn = control.starts;
        self.only_ends_txn = control.ends and program.statements.len == 1;
        self.targets.clearRetainingCapacity();
        if (plan.reads_several_graphs) {
            for (try query_traits.programDataGraphList(a, program, session_graph, home_graph)) |g| try self.addTarget(g, g);
        } else {
            try self.addTarget(lock_graph, lock_graph);
            if (plan.lock_graph_may_be_missing) try self.addTarget(session_graph, session_graph);
        }
        self.only_moves = program.statements.len > 0;
        for (program.statements) |*stmt| {
            self.only_moves = self.only_moves and movesOnly(stmt);
            try self.describeStatement(stmt, home_graph);
        }
    }

    fn movesOnly(stmt: *const ast.Statement) bool {
        return switch (stmt.*) {
            .UseGraph => true,
            .SessionSet => |ss| ss.clause_type == .Graph,
            else => false,
        };
    }

    fn describeStatement(self: *Statement, stmt: *const ast.Statement, home_graph: []const u8) !void {
        const a = self.arena.?.allocator();
        switch (stmt.*) {
            .Commit => self.commits = true,
            // Moving to a graph is recorded there, granted or not.
            .UseGraph => |ug| try self.addMovedTo(ug.graph_name, home_graph, "UseGraph"),
            .SessionSet => |ss| switch (ss.clause_type) {
                .Graph => |g| try self.addMovedTo(g.expression, home_graph, "SessionSet"),
                else => {},
            },
            // The log of a dropped or replaced graph is moved aside
            // (`StorageAdapter.dropGraph`): the security graph's says why.
            .CreateGraph => |cg| try self.addGraphDdl(cg.name, "CreateGraph"),
            .DropGraph => |dg| try self.addGraphDdl(dg.name, "DropGraph"),
            else => {},
        }
        const names = try write_walk.procedureNames(a, stmt);
        for (names) |name| {
            // The time-series store is the default graph's (`ts_dispatch.zig`).
            if (std.ascii.startsWithIgnoreCase(name, "geode.ts.")) {
                try self.addTarget(graph_store.DEFAULT_GRAPH_NAME, graph_store.DEFAULT_GRAPH_NAME);
                for (self.targets.items) |*t| {
                    if (std.mem.eql(u8, t.log_of, graph_store.DEFAULT_GRAPH_NAME)) t.acts = true;
                }
            }
            // These change rows in every graph.
            for ([_][]const u8{ "geode.tenant.drop", "geode.tenant.backfill_edge_tags" }) |every| {
                if (!std.ascii.eqlIgnoreCase(name, every)) continue;
                try self.addNamed(graph_store.SECURITY_GRAPH_NAME, "CallProcedure");
                const adapter = graph_store.getGlobalAdapter() orelse return;
                for (try adapter.auditedGraphNames(a)) |g| try self.addNamed(g, "CallProcedure");
            }
        }
    }

    fn addMovedTo(self: *Statement, name: []const u8, home_graph: []const u8, asked: []const u8) !void {
        switch (query_traits.graphTarget(name)) {
            .current => {},
            .home => try self.addNamed(home_graph, asked),
            .named => |g| try self.addNamed(g, asked),
        }
    }

    fn addNamed(self: *Statement, graph: []const u8, asked: []const u8) !void {
        try self.addTarget(graph, graph);
        for (self.targets.items) |*t| {
            if (!std.mem.eql(u8, t.log_of, graph) or !std.mem.eql(u8, t.graph, graph)) continue;
            if (!t.named) t.asked = asked;
            t.named = true;
        }
    }

    fn addGraphDdl(self: *Statement, name: []const u8, asked: []const u8) !void {
        const adapter = graph_store.getGlobalAdapter() orelse return;
        if (!adapter.auditsGraph(name)) return;
        try self.addTarget(graph_store.SECURITY_GRAPH_NAME, name);
        for (self.targets.items) |*t| {
            if (!std.mem.eql(u8, t.log_of, t.graph) and std.mem.eql(u8, t.graph, name)) t.asked = asked;
        }
    }

    const max_kinds = 8;

    /// The user's own ALTER USER ... SET PASSWORD, which the handlers serve
    /// before the parser.
    pub fn passwordChange(self: *Statement) void {
        self.kind = "AlterUser";
        self.actions = .{ .security = true };
    }

    /// Before the statement runs, with no graph lock held. An error: the
    /// statement changes something and its record cannot be written; the
    /// caller refuses it (`refusal`).
    pub fn start(self: *Statement) error{AuditUnavailable}!void {
        if (self.arena == null) return;
        const writes = self.actions.changesState();
        for (self.targets.items) |*t| {
            // Past every gate: it runs.
            if (t.has_access == null) t.has_access = t.acts or self.hasAccess(t);
            if (t.has_access.?) self.open(t, writes);
        }
        if (self.state.in_txn or self.starts_txn) self.joinTransaction(writes);
        // CANARY: REQ=REQ-AUDIT-R4-I2-LIMIT-EXEMPTION; FEATURE="Audit"; ASPECT=OnlyTheEndOfATransaction; STATUS=TESTED; TEST=tests/test_audit_transport.zig; OWNER=security; UPDATED=2026-12-23
        // A COMMIT or ROLLBACK is let through to end what has begun; not a
        // program that does more.
        var at_limit = false;
        if (!(self.only_ends_txn and self.state.in_txn)) for (self.targets.items) |t| {
            const logger = t.logger orelse continue;
            at_limit = at_limit or logger.atSizeLimit();
        };
        self.unavailable = self.unavailable or at_limit;
        if (writes and !self.unavailable) for (self.targets.items) |*t| {
            const logger = t.logger orelse continue;
            self.record(t.graph, logger, .partial, "started") catch {
                self.unavailable = true;
            };
        };
        // Decided here: once committed, nothing can be taken back.
        if (self.commits and self.state.in_txn and self.state.refuseUnrecordedCommit()) {
            self.commit_refused = true;
            return error.AuditUnavailable;
        }
        if (self.unavailable and (writes or at_limit)) return error.AuditUnavailable;
        // CANARY: REQ=REQ-AUDIT-R5-IA-READ-BEFORE-REFUSAL; FEATURE="Audit"; ASPECT=WhatRanIsRecorded; STATUS=TESTED; TEST=tests/test_audit_transport.zig; OWNER=security; UPDATED=2026-12-23
        // A move is refused when the program reaches it: what comes before it
        // has read by then.
        for (self.targets.items) |*t| t.ran = t.has_access.? and (t.named or !self.only_moves);
    }

    fn joinTransaction(self: *Statement, writes: bool) void {
        const txn = self.state.audit_txn orelse blk: {
            const new = Transaction.create(self.state) catch {
                self.unavailable = true;
                return;
            };
            self.state.audit_txn = new;
            break :blk new;
        };
        self.txn = txn.number;
        for (self.targets.items) |t| {
            // An outsider's logger is not open.
            const logger = t.logger orelse continue;
            txn.join(t.graph, logger, writes) catch {
                self.unavailable = true;
            };
        }
    }

    pub const refusal_code = "58000";

    /// What the handler answers when `start` fails.
    pub fn refusal(self: *const Statement) []const u8 {
        return if (self.commit_refused) commit_refusal else statement_refusal;
    }

    const statement_refusal = "The graph is audited and the audit record of this statement cannot be written: its log cannot be written or has reached GEODE_AUDIT_MAX_BYTES; nothing was changed (docs/AUDIT_LOGGING.md)";
    pub const commit_refusal = "The transaction changed an audited graph and its COMMIT cannot be recorded; it was rolled back (docs/AUDIT_LOGGING.md)";

    fn open(self: *Statement, t: *Target, for_write: bool) void {
        if (t.logger != null) return;
        const adapter = graph_store.getGlobalAdapter() orelse return;
        t.logger = adapter.acquireAuditLogger(t.log_of, for_write) catch |err| {
            log.err("cannot open the audit log of a graph in GEODE_AUDIT_GRAPHS", &.{ Attr.string("graph", t.log_of), Attr.string("error", @errorName(err)) });
            self.unavailable = true;
            return;
        };
    }

    /// The handler returns an error: its caller answers 58000, or the
    /// connection ends.
    pub fn failUnanswered(self: *Statement) void {
        if (self.code == null) self.code = "58000".*;
    }

    /// The statement has been answered.
    pub fn end(self: *Statement) void {
        if (self.arena == null) return;
        t_statement = null;
        var outside = false;
        for (self.targets.items) |*t| {
            // A graph the statement created, or one not reached by `start`.
            if (t.has_access == null) t.has_access = self.hasAccess(t);
            outside = outside or !t.has_access.?;
        }
        for (self.targets.items, 0..) |*t, i| {
            if (!t.has_access.?) {
                if (!self.toldBefore(i)) self.recordOutsider(t.graph, t.asked);
                continue;
            }
            // Refused for another graph before anything ran on this one.
            if (outside and self.result() == .failure and !t.ran) {
                if (t.logger) |logger| logger.release();
                continue;
            }
            self.open(t, false);
            const logger = t.logger orelse continue;
            defer logger.release();
            // The statement is over.
            self.record(t.graph, logger, self.result(), "finished") catch |err| logLost(t.graph, err);
        }
        // One the program began and did not leave open.
        if (!self.state.in_txn) self.state.endAuditTxn();
        self.arena.?.deinit();
        self.arena = null;
        tellSuppressed(false);
    }

    // CANARY: REQ=REQ-AUDIT-R4-I1-REFUSAL-FLOOD; FEATURE="Audit"; ASPECT=OutsidersNotInGraphLog; STATUS=TESTED; TEST=tests/test_audit_transport.zig; OWNER=security; UPDATED=2026-12-23
    /// Whether the user has any right on the target's graph. HELLO and USE
    /// GRAPH let everybody onto the default graph: that is not one.
    fn hasAccess(self: *Statement, t: *const Target) bool {
        if (!user_mgmt.isAuthEnabled()) return true;
        const state = self.state;
        const username = state.authenticated_user orelse return false;
        const role: ?user_mgmt.Role = if (state.authenticated_role) |r| @enumFromInt(r) else null;
        const role_names: []const []const u8 = if (role) |r| &.{@tagName(r)} else &.{};
        const p = principal_derive.derivePrincipal(.{
            .username = username,
            .role_names = role_names,
            .tenant_id = if (state.session_config) |cfg| cfg.tenant_id else null,
            .active_graph = state.sessionGraph(),
            .auth_version = state.authenticated_auth_version,
            .auth_method = .password,
            .source = .internal_service,
        });
        if (!std.mem.eql(u8, t.log_of, t.graph)) return graph_gate.maySchema(&p, t.graph);
        const a = self.arena.?.allocator();
        if (!std.mem.eql(u8, t.graph, graph_store.DEFAULT_GRAPH_NAME)) {
            if (graph_gate.mayBind(&p, t.graph)) return true;
            if (t.named) return false;
        }
        return gps.graphReadPermitted(a, &p, t.graph) or
            (self.actions.changesState() and gps.changePermittedOn(a, &p, t.graph, self.actions));
    }

    /// Whether `recordOutsider` was called for the graph of target `i`.
    fn toldBefore(self: *const Statement, i: usize) bool {
        for (self.targets.items[0..i]) |t| {
            if (t.has_access == false and std.mem.eql(u8, t.graph, self.targets.items[i].graph)) return true;
        }
        return false;
    }

    // CANARY: REQ=REQ-AUDIT-R5-IB-REFUSAL-KINDS; FEATURE="Audit"; ASPECT=GraphAlwaysNamed; STATUS=TESTED; TEST=tests/test_audit_transport.zig; OWNER=security; UPDATED=2026-12-23
    fn recordOutsider(self: *Statement, graph: []const u8, asked: []const u8) void {
        const adapter = graph_store.getGlobalAdapter() orelse return;
        if (!adapter.auditsGraph(graph)) return;
        var suppressed: u64 = 0;
        // A change that was made is recorded, however many there are.
        if (self.result() != .success or !self.actions.changesState()) {
            var buf: [48]u8 = undefined;
            switch (audit_refusals.limiter.admit(.{
                .sink = .security_graph,
                .user = self.user,
                .peer = audit_refusals.peerOf(&buf, audit_refusals.request_peer),
                .graph = if (adapter.graphExists(graph)) graph else audit_refusals.no_such_graph,
                .what = asked,
            }, audit_refusals.monotonicMs())) {
                .record => {},
                .notice => suppressed = 1,
                .counted => return,
            }
        }
        const logger = (adapter.acquireAuditLogger(graph_store.SECURITY_GRAPH_NAME, false) catch |err| {
            log.err("cannot open the audit log of the security graph", &.{Attr.string("error", @errorName(err))});
            return;
        }) orelse return;
        defer logger.release();
        self.suppressed = suppressed;
        defer self.suppressed = 0;
        self.record(graph, logger, self.result(), "finished") catch |err| logLost(graph, err);
    }

    fn result(self: *const Statement) audit_mod.AuditEvent.Result {
        const code = self.code orelse return .success;
        return if (std.mem.eql(u8, &code, "42501") or std.mem.startsWith(u8, &code, "28")) .failure else .error_;
    }

    fn eventType(self: *const Statement) audit_mod.AuditEventType {
        if (self.actions.security) return .configuration_change;
        if (self.actions.schema) return .schema_change;
        return if (self.actions.changesState()) .data_modification else .data_access;
    }

    fn record(self: *Statement, graph: []const u8, logger: *audit_mod.AuditLogger, outcome: audit_mod.AuditEvent.Result, phase: []const u8) !void {
        const a = self.arena.?.allocator();
        var details = std.StringHashMap([]const u8).init(a);
        try details.put("username", self.user);
        try details.put("phase", phase);
        var changes: std.ArrayList(u8) = .empty;
        inline for (.{ "create", "update", "delete", "schema", "write", "security" }) |name| {
            if (@field(self.actions, name)) {
                if (changes.items.len > 0) try changes.append(a, ',');
                try changes.appendSlice(a, name);
            }
        }
        try details.put("changes", changes.items);
        if (outcome != .partial) if (self.code) |*code| try details.put("sqlstate", code);
        try details.put("statement", &self.number);
        if (self.txn) |*t| try details.put("transaction", t);
        if (self.suppressed > 0) try details.put("suppressed", try std.fmt.allocPrint(a, "{d}", .{self.suppressed}));
        if (outcome != .partial) if (self.rows) |n| try details.put("rows", try std.fmt.allocPrint(a, "{d}", .{n}));
        var ev = audit_mod.AuditEvent{
            .timestamp = nowMs(),
            .event_type = self.eventType(),
            .severity = if (outcome == .failure or outcome == .error_) .warning else .info,
            .tenant_id = self.tenant,
            .user_id = 0,
            .session_id = if (self.session[0] == 0) null else &self.session,
            .resource = .{ .type = "graph", .id = graph, .name = graph, .graph = graph, .table = null },
            .action = self.kind,
            .ip_address = if (audit_refusals.request_peer.len == 0) null else audit_refusals.request_peer,
            .result = outcome,
            .details = details,
        };
        try logger.appendAuditEvent(&ev);
    }
};

/// Record how many refusals were suppressed since they were last told: those of
/// the windows that are over, or all (`last`: the server stops). With no graph
/// lock held.
pub fn tellSuppressed(last: bool) void {
    audit_refusals.limiter.sweep(audit_refusals.monotonicMs(), last, {}, tellOne);
}

/// A record that failed for want of memory: nothing else tells of it.
fn logLost(graph: []const u8, err: anyerror) void {
    if (audit_mod.loggedByLogger(err)) return;
    log.err("an audit record may be missing", &.{ Attr.string("graph", graph), Attr.string("error", @errorName(err)) });
}

fn tellOne(_: void, kind: audit_refusals.Kind, n: u64) bool {
    const what = "counted, not recorded, since the last record of its kind";
    if (kind.sink == .process) {
        audit_mod.appendSecurityGraphEvent(std.heap.smp_allocator, .{
            .event_type = .access_denied,
            .action = kind.what,
            .username = kind.user,
            .details = what,
            .result_failure = true,
            .resource_graph = if (kind.graph.len == 0) null else kind.graph,
            .suppressed = n,
            .peer = kind.peer,
        }) catch return false;
        return true;
    }
    const adapter = graph_store.getGlobalAdapter() orelse return false;
    const logger = (adapter.acquireAuditLogger(graph_store.SECURITY_GRAPH_NAME, false) catch return false) orelse return false;
    defer logger.release();
    var number: [20]u8 = undefined;
    var details = std.StringHashMap([]const u8).init(std.heap.smp_allocator);
    defer details.deinit();
    details.put("username", kind.user) catch return false;
    details.put("suppressed", std.fmt.bufPrint(&number, "{d}", .{n}) catch unreachable) catch return false;
    details.put("details", what) catch return false;
    var ev = audit_mod.AuditEvent{
        .timestamp = nowMs(),
        .event_type = .access_denied,
        .severity = .warning,
        .user_id = 0,
        .session_id = null,
        .resource = .{ .type = "graph", .id = kind.graph, .name = kind.graph, .graph = kind.graph, .table = null },
        .action = kind.what,
        .ip_address = if (kind.peer.len == 0) null else kind.peer,
        .result = .failure,
        .details = details,
    };
    logger.appendAuditEvent(&ev) catch return false;
    return true;
}

// CANARY: REQ=REQ-AUDIT-SI2-TXN-RECORDS; FEATURE="Audit"; ASPECT=TransactionRecords; STATUS=TESTED; TEST=tests/test_audit_transport.zig; OWNER=security; UPDATED=2026-12-22
/// An explicit transaction in the logs of the audited graphs it touched. Each
/// log gets TransactionBegin when the transaction first touches its graph,
/// and TransactionCommit or TransactionRollback when it ends, whoever ends
/// it. A log whose graph it changed gets TransactionCommit with result
/// `partial` before the commit, and a commit that cannot be recorded so does
/// not happen. The loggers are held, so its end takes no adapter lock and may
/// run under a graph lock.
pub const Transaction = struct {
    allocator: std.mem.Allocator,
    number: [16]u8,
    session: [16]u8,
    user: []const u8,
    tenant: ?[]const u8,
    logs: std.ArrayList(Log) = .empty,
    savepoints: std.ArrayList(Savepoint) = .empty,
    /// Why it is rolled back.
    reason: []const u8 = "aborted",

    /// The client's ROLLBACK, as a `reason`.
    pub const by_client = "rollback";

    const Log = struct { graph: []const u8, logger: *audit_mod.AuditLogger, changed: bool };
    /// Records name a savepoint by number: its name is the client's text.
    const Savepoint = struct { name: []const u8, number: [16]u8 };

    fn create(state: *const server_state.ServerState) !*Transaction {
        const gpa = state.allocator;
        const self = try gpa.create(Transaction);
        errdefer gpa.destroy(self);
        const user = try gpa.dupe(u8, state.authenticated_user orelse "");
        errdefer gpa.free(user);
        const tenant: ?[]const u8 = if (state.session_config) |cfg| if (cfg.tenant_id) |t| try gpa.dupe(u8, t) else null else null;
        self.* = .{ .allocator = gpa, .number = newNumber(), .session = state.audit_session, .user = user, .tenant = tenant };
        return self;
    }

    /// The BEGIN message. A statement's START TRANSACTION begins in `Statement.start`.
    pub fn begin(state: *server_state.ServerState, graph: []const u8) void {
        const adapter = graph_store.getGlobalAdapter() orelse return;
        if (adapter.audit_graphs.len == 0 or state.audit_txn != null) return;
        const self = create(state) catch return; // The first statement tries again.
        state.audit_txn = self;
        var asked: Statement = .{ .arena = .init(state.allocator), .state = state };
        defer asked.arena.?.deinit();
        if (!asked.hasAccess(&.{ .log_of = graph, .graph = graph })) return;
        // error-policy: A — BEGIN changes nothing, and a statement that does is
        // refused while the log cannot be opened.
        const logger = (adapter.acquireAuditLogger(graph, false) catch null) orelse return;
        defer logger.release();
        self.join(graph, logger, false) catch |err| logLost(graph, err);
    }

    fn join(self: *Transaction, graph: []const u8, logger: *audit_mod.AuditLogger, changes: bool) !void {
        for (self.logs.items) |*l| {
            if (l.logger != logger) continue;
            l.changed = l.changed or changes;
            return;
        }
        try self.logs.ensureUnusedCapacity(self.allocator, 1);
        const name = try self.allocator.dupe(u8, graph);
        logger.retain();
        self.logs.appendAssumeCapacity(.{ .graph = name, .logger = logger, .changed = changes });
        try self.record(self.logs.items[self.logs.items.len - 1], "TransactionBegin", .success, null, null);
    }

    /// Before the transaction commits. An error: it must not.
    pub fn prepareCommit(self: *Transaction) error{AuditUnavailable}!void {
        for (self.logs.items) |l| {
            if (l.changed) self.record(l, "TransactionCommit", .partial, null, null) catch return error.AuditUnavailable;
        }
    }

    pub fn savepoint(self: *Transaction, name: []const u8) void {
        const new: Savepoint = .{ .name = self.allocator.dupe(u8, name) catch return, .number = newNumber() };
        self.savepoints.append(self.allocator, new) catch return self.allocator.free(new.name);
        self.recordAll("TransactionSavepoint", new.number);
    }

    pub fn rolledBackTo(self: *Transaction, name: []const u8) void {
        var i = self.savepoints.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.savepoints.items[i].name, name)) break;
        } else return self.recordAll("TransactionRollbackToSavepoint", null);
        self.recordAll("TransactionRollbackToSavepoint", self.savepoints.items[i].number);
    }

    fn recordAll(self: *const Transaction, action: []const u8, number: ?[16]u8) void {
        for (self.logs.items) |l| self.record(l, action, .success, null, number) catch |err| logLost(l.graph, err);
    }

    pub const Ended = enum { committed, rolled_back, aborted };

    pub fn end(self: *Transaction, how: Ended) void {
        for (self.logs.items) |l| {
            // It is over: a record that fails is only logged.
            const asked = how == .rolled_back or std.mem.eql(u8, self.reason, by_client);
            (if (how == .committed)
                self.record(l, "TransactionCommit", .success, null, null)
            else if (asked)
                self.record(l, "TransactionRollback", .success, by_client, null)
            else
                self.record(l, "TransactionRollback", .error_, self.reason, null)) catch |err| logLost(l.graph, err);
            l.logger.release();
            self.allocator.free(l.graph);
        }
        self.logs.deinit(self.allocator);
        for (self.savepoints.items) |sp| self.allocator.free(sp.name);
        self.savepoints.deinit(self.allocator);
        self.allocator.free(self.user);
        if (self.tenant) |t| self.allocator.free(t);
        self.allocator.destroy(self);
    }

    fn record(self: *const Transaction, l: Log, action: []const u8, outcome: audit_mod.AuditEvent.Result, reason: ?[]const u8, savepoint_number: ?[16]u8) !void {
        var details = std.StringHashMap([]const u8).init(self.allocator);
        defer details.deinit();
        try details.put("username", self.user);
        try details.put("transaction", &self.number);
        try details.put("phase", if (outcome == .partial) "started" else "finished");
        if (reason) |r| try details.put("reason", r);
        if (savepoint_number) |*n| try details.put("savepoint", n);
        var ev = audit_mod.AuditEvent{
            .timestamp = nowMs(),
            .event_type = if (l.changed) .data_modification else .data_access,
            .severity = if (outcome == .error_) .warning else .info,
            .tenant_id = self.tenant,
            .user_id = 0,
            .session_id = if (self.session[0] == 0) null else &self.session,
            .resource = .{ .type = "graph", .id = l.graph, .name = l.graph, .graph = l.graph, .table = null },
            .action = action,
            .result = outcome,
            .details = details,
        };
        try l.logger.appendAuditEvent(&ev);
    }
};

fn nowMs() i64 {
    var ts: std.posix.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &ts) != 0) return 0;
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}
