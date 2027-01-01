const std = @import("std");
const ast = @import("../gql/ast.zig");

pub const ProcedureAccess = enum {
    read_only,
    mutating,
};

pub const ResolvedProcedureName = struct {
    name: []const u8,
    owned: bool = false,

    pub fn deinit(self: *ResolvedProcedureName, allocator: std.mem.Allocator) void {
        if (self.owned) allocator.free(self.name);
        self.* = .{ .name = &.{}, .owned = false };
    }
};

// CANARY: REQ=REQ-GRAPH-STORAGE-CALL-001; FEATURE="ProcedureAccessClassification"; ASPECT=Execution; STATUS=IMPL; OWNER=execution; UPDATED=2026-04-01
pub const read_only_procedure_names = [_][]const u8{
    "algo.degree.stream",
    "degree",
    "algo.betweenness.stream",
    "betweenness",
    "algo.closeness.stream",
    "closeness",
    "algo.eigenvector.stream",
    "eigenvector",
    "algo.pagerank.stream",
    "algo.pageRank.stream",
    "pagerank",
    "algo.louvain.stream",
    "louvain",
    "algo.labelPropagation.stream",
    "labelPropagation",
    "algo.unionFind.stream",
    "unionFind",
    "algo.scc.stream",
    "scc",
    "algo.harmonic.stream",
    "harmonic",
    "algo.bridgeLeverage.stream",
    "bridgeLeverage",
    "algo.greyCardinal.stream",
    "greyCardinal",
    "algo.leiden.stream",
    "leiden",
    "algo.articulationPoints.stream",
    "articulationPoints",
    "algo.bridges.stream",
    "bridges",
    "algo.biconnectedComponents.stream",
    "biconnected",
    "algo.bfs.stream",
    "bfs",
    "algo.dfs.stream",
    "dfs",
    "algo.dijkstra.stream",
    "algo.shortestPath.dijkstra",
    "dijkstra",
    "geode.storage.stats",
    "geode.storage.integrity",
    "geode.fle.getFieldConfig",
    "geode.fle.listEncryptedFields",
    "geode.auth.user_list",
    "geode.auth.user_show",
    "geode.auth.user_permissions",
    "geode.auth.role_list",
    "geode.auth.policy_list",
    // CANARY: REQ=REQ-SONNY-2751-READ-ONLY-SECURITY-DDL; FEATURE="ReadOnlyExecute"; ASPECT=GrantListReadOnly; STATUS=TESTED; TEST=tests/test_sonny2751_readonly_security_ddl.zig; OWNER=security; UPDATED=2026-11-11
    // SONNY-2751: SHOW GRANTS' procedure (SONNY-1333) only reads; it was
    // missing here, so a CALL of it counted as a change (refused on a
    // read-only request, and gated as a write). auth_dispatch checks at
    // compile time that its read-only set and this list agree.
    "geode.auth.grant_list",
    "geode.auth.apikey_list",
    "geode.auth.apikey_check_scope",
    // CANARY: REQ=REQ-RLS-DDL-001; FEATURE="RLS deny-policy procedure"; ASPECT=ReadOnlyClassification; STATUS=TESTED; TEST=geode-test-harness/geodetestlab-cli/specs/rls_cross_tenant_query_shapes.yml; OWNER=security; UPDATED=2026-05-22
    // CANARY: REQ=REQ-SONNY-6313-TENANT-LIST-READ-ONLY; FEATURE="PerTenantIsolation"; ASPECT=ReadOnlyClassification; STATUS=TESTED; TEST=tests/test_sonny6313_explain_policy_gates.zig; OWNER=security; UPDATED=2026-11-12
    // SONNY-6313: the tenant listings only read the registry; unlisted, they
    // counted as changes (a read-only request could not list tenants). They
    // still need admin_tenant (tenant_dispatch.requireAdminTenant).
    "geode.tenant.list",
    "geode.tenant.show",
    // SONNY-7102: the tenant-binding grant listing only reads the registry.
    "geode.tenant.grants",
    "geode.rls.list_deny_policies",
    "geode.rls.policy_count",
    // CANARY: REQ=REQ-GQL-FTS-PROC-001; FEATURE="CALL geode.fts.search YIELD node,score"; ASPECT=ReadOnlyClassification; STATUS=TESTED; TEST=tests/test_fts_e2e.zig; OWNER=index; UPDATED=2026-05-31
    "geode.fts.search",
    "geode.retrieval.ready",
    "geode.retrieval.coverage",
    "geode.index.build_status",
    "geode.vector.generations",
    // CANARY: REQ=REQ-GQL-FTS-ADV-001; FEATURE="Advanced FTS"; ASPECT=ReadOnlyClassification; STATUS=TESTED; TEST=tests/test_gap0869_fts_advanced.zig; OWNER=index; UPDATED=2026-06-10
    "geode.fts.phrase",
    "geode.fts.proximity",
    // CANARY: REQ=REQ-GQL-TS-PROC-001; FEATURE="CALL geode.ts.* read procedures"; ASPECT=ReadOnlyClassification; STATUS=TESTED; TEST=tests/ts_ingest_roundtrip.zig; OWNER=timeseries; UPDATED=2026-05-31
    // Read-only timeseries queries. The write verbs (geode.ts.insert /
    // geode.ts.insert_many) are intentionally NOT listed here so they default to
    // .mutating (the fail-closed write classification → GPS .write action).
    "geode.ts.range",
    "geode.ts.last",
    "geode.ts.bucket_avg",
    "geode.ts.sample_by",
    // CANARY: REQ=REQ-FTS-REBUILD-001; FEATURE="CALL geode.fts.rebuild"; ASPECT=MutatingClassification; STATUS=TESTED; TEST=tests/test_fts_rebuild.zig; OWNER=index; UPDATED=2026-08-28
    // geode.fts.rebuild is deliberately NOT listed: it drops and rebuilds a
    // fulltext engine (a write) and must classify .mutating (fail-closed).
    "cdc.status",
    "cdc.export_diagnostics",
    "cdc.get_events",
    // SONNY-7111: a tenant-bound consumer's resume token; reads the stream.
    "cdc.subscribe",
    "cdc.get_checkpoint",
    "cdc.get_dlq",
    "cdc.get_guardrail_status",
    "cdc.get_watermark",
    "cdc.get_pending_events",
    "cdc.get_flush_metrics",
    "cdc.get_malformed_records",
    "cdc.get_corruption_analysis",
    "cdc.get_ordered_events",
    "cdc.check_duplicates",
    "cdc.get_change_status",
    "cdc.get_telemetry_metrics",
    "cdc.get_performance_alerts",
    // SONNY-6348: audit.get_recent_events, audit.verify_hash_chain,
    // audit.comprehensive_integrity_check, tde.get_encryption_status,
    // tde.verify_encrypted_state, tde.get_rotation_state and
    // tde.audit_plaintext_keys were listed here after the server stopped
    // serving them (SONNY-6340 / SONNY-6342 refuse them); they classify
    // .mutating by omission, like any name the server does not know.
    // SONNY-6442: so is tde.measure_overhead, refused since.
    "audit.get_merkle_digests",
    // CANARY: REQ=REQ-GPS-PROC-003; FEATURE="GPS Phase 5 Procedure"; ASPECT=MetadataReadOnly; STATUS=TESTED; TEST=geode-test-harness/geodetestlab-cli/specs/gps_phase5_procedure_fle.yml; OWNER=security; UPDATED=2026-05-21
    // db.* / dbms.* introspection procedures are inherently read-only — they
    // enumerate labels, edge types, property keys, indexes, constraints, and
    // procedure/function catalogues. The Phase 5 dispatch gate would otherwise
    // classify them as .mutating (default for unlisted) and deny readonly users.
    "db.labels",
    "db.relationshipTypes",
    "db.propertyKeys",
    "db.indexes",
    "db.constraints",
    "dbms.procedures",
    "dbms.functions",
};

pub fn resolveProcedureName(allocator: std.mem.Allocator, call_stmt: ast.CallProcedure) !ResolvedProcedureName {
    return switch (call_stmt.procedure) {
        .Call => |call| resolveProcedureCalleeName(allocator, call.callee),
        else => .{ .name = "unknown" },
    };
}

fn bareProcedure(proc: ast.CallProcedure) bool {
    return proc.yield_items == null and proc.filter == null and proc.return_clause == null and
        proc.group_by == null and proc.having == null and proc.order_by == null and
        proc.limit == null and proc.offset == null and proc.limit_param == null and proc.offset_param == null;
}

/// Only a bounded source-to-target lookup can hold the graph read lock
/// through traversal. These are eligibility ceilings, not query limits.
/// The executor still parses every option, checks visibility and enforces
/// all four budgets (including the deadline inside the adjacency loop).
pub fn isBudgetedPath(proc: ast.CallProcedure) bool {
    if (!bareProcedure(proc) or !callProcedureMatchesName(proc, "algo.dijkstra.stream")) return false;
    const args = proc.procedure.Call.args;
    if (args.len != 3) return false;
    for (args[0..2]) |endpoint| {
        if (endpoint.* != .Param and endpoint.* != .Int) return false;
    }
    const options = @import("execution_helpers.zig").extractMapParameter(args, 2) orelse return false;
    if (options.len > 16) return false;
    const limits = [_]struct { key: []const u8, ceiling: i64 }{
        .{ .key = "maxDepth", .ceiling = 8 },
        .{ .key = "maxNeighbors", .ceiling = 32 },
        .{ .key = "maxNodes", .ceiling = 256 },
        .{ .key = "maxTimeMs", .ceiling = 5000 },
    };
    for (limits) |limit| {
        var found = false;
        for (options) |option| {
            if (!std.mem.eql(u8, option.key, limit.key)) continue;
            if (found or option.value.* != .Int or
                option.value.Int < 1 or option.value.Int > limit.ceiling) return false;
            found = true;
        }
        if (!found) return false;
    }
    return true;
}

/// Only a direct, short keyword lookup with an explicit cap. A zero cap
/// means unlimited results. A projection, filter or companion clause may
/// read other data and must retain the general snapshot path.
/// Resolve a parameter only when the current request's bindings are
/// available. Use the same resolver as the search itself. Index and cap
/// must remain literals and a missing or invalid value stays on the
/// general path, where the executor reports the usual query error.
pub fn isBoundedFulltextLookup(proc: ast.CallProcedure, context: ?@import("../execution.zig").ExecutionContext) bool {
    if (!bareProcedure(proc)) return false;
    if (!callProcedureMatchesName(proc, "geode.fts.search")) return false;
    const args = proc.procedure.Call.args;
    if (args.len != 3 or args[0].* != .String or args[2].* != .Int or
        args[2].Int <= 0 or args[2].Int > 100) return false;
    const words = switch (args[1].*) {
        .String => |literal| literal,
        .Param => @import("execution_helpers.zig").extractTraversalString(args[1], context orelse return false) catch return false,
        else => return false,
    };
    return words.len <= 256;
}

pub fn classifyCallProcedure(call_stmt: ast.CallProcedure) ProcedureAccess {
    for (read_only_procedure_names) |name| {
        if (callProcedureMatchesName(call_stmt, name)) return .read_only;
    }
    return .mutating;
}

pub fn classifyProcedureName(proc_name: []const u8) ProcedureAccess {
    for (read_only_procedure_names) |name| {
        if (std.ascii.eqlIgnoreCase(proc_name, name)) return .read_only;
    }
    return .mutating;
}

// CANARY: REQ=REQ-SONNY-2733-BACKFILL-LOCKING; FEATURE="PerTenantIsolation"; ASPECT=SelfLockingProcedures; STATUS=TESTED; TEST=tests/test_sonny2733_backfill_locking.zig; OWNER=security; UPDATED=2026-09-25
/// SONNY-2733: procedures that take each graph's lock themselves, one graph
/// at a time, and so must run with no graph lock held. See
/// `query_traits.isSelfLockingProgram`.
const self_locking_procedure_names = [_][]const u8{
    "geode.tenant.backfill_edge_tags",
    // SONNY-6700: scrubs every graph, one graph's lock after another.
    "geode.storage.scrub",
};

/// SONNY-2733: does `call_stmt` call a procedure that takes each graph's lock
/// itself?
pub fn isSelfLockingProcedure(call_stmt: ast.CallProcedure) bool {
    for (self_locking_procedure_names) |name| {
        if (callProcedureMatchesName(call_stmt, name)) return true;
    }
    return false;
}

fn resolveProcedureCalleeName(allocator: std.mem.Allocator, callee: *const ast.Expr) !ResolvedProcedureName {
    return switch (callee.*) {
        .Ident => |ident| .{ .name = ident.orig },
        .Member => blk: {
            var name_parts = std.ArrayList(u8).empty;
            defer name_parts.deinit(allocator);

            try appendMemberPath(allocator, callee, &name_parts);
            break :blk .{
                .name = try name_parts.toOwnedSlice(allocator),
                .owned = true,
            };
        },
        else => .{ .name = "unknown" },
    };
}

fn callProcedureMatchesName(call_stmt: ast.CallProcedure, expected_name: []const u8) bool {
    return switch (call_stmt.procedure) {
        .Call => |call| calleeMatchesName(call.callee, expected_name),
        else => false,
    };
}

fn calleeMatchesName(callee: *const ast.Expr, expected_name: []const u8) bool {
    return switch (callee.*) {
        .Ident => |ident| std.ascii.eqlIgnoreCase(ident.orig, expected_name),
        .Member => |member| blk: {
            const dot_index = std.mem.lastIndexOfScalar(u8, expected_name, '.') orelse break :blk false;
            if (!std.ascii.eqlIgnoreCase(member.field, expected_name[dot_index + 1 ..])) break :blk false;
            break :blk calleeMatchesName(member.target, expected_name[0..dot_index]);
        },
        else => false,
    };
}

fn appendMemberPath(allocator: std.mem.Allocator, expr: *const ast.Expr, result: *std.ArrayList(u8)) !void {
    switch (expr.*) {
        .Member => |member| {
            try appendMemberPath(allocator, member.target, result);
            try result.append(allocator, '.');
            try result.appendSlice(allocator, member.field);
        },
        .Ident => |ident| try result.appendSlice(allocator, ident.orig),
        else => try result.appendSlice(allocator, "unknown"),
    }
}
