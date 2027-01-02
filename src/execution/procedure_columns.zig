//! The columns each procedure returns, known before it runs: a clause that
//! reads any other name is refused (42000) before the procedure changes
//! anything (`scope_check`, `procedure_registry.executeCallProcedure`).

const std = @import("std");
const ast = @import("../gql/ast.zig");

// CANARY: REQ=REQ-AUDIT-LET-SCOPE; FEATURE="ProcedureYield"; ASPECT=DeclaredColumns; STATUS=TESTED; TEST=tests/test_audit_let_scope.zig; OWNER=engine; UPDATED=2026-12-24
const declared = std.StaticStringMap([]const []const u8).initComptime(.{
    .{ "algo.degree.stream", &[_][]const u8{ "nodeId", "degree" } },
    .{ "algo.degreecentrality.stream", &[_][]const u8{ "nodeId", "degree" } },
    .{ "degree", &[_][]const u8{ "nodeId", "degree" } },
    .{ "algo.betweenness.stream", &[_][]const u8{ "nodeId", "betweenness" } },
    .{ "algo.betweennesscentrality.stream", &[_][]const u8{ "nodeId", "betweenness" } },
    .{ "betweenness", &[_][]const u8{ "nodeId", "betweenness" } },
    .{ "algo.closeness.stream", &[_][]const u8{ "nodeId", "closeness" } },
    .{ "algo.closenesscentrality.stream", &[_][]const u8{ "nodeId", "closeness" } },
    .{ "closeness", &[_][]const u8{ "nodeId", "closeness" } },
    .{ "algo.eigenvector.stream", &[_][]const u8{ "nodeId", "eigenvector" } },
    .{ "eigenvector", &[_][]const u8{ "nodeId", "eigenvector" } },
    .{ "algo.pagerank.stream", &[_][]const u8{ "nodeId", "score" } },
    .{ "pagerank", &[_][]const u8{ "nodeId", "score" } },
    .{ "algo.louvain.stream", &[_][]const u8{ "nodeId", "community" } },
    .{ "louvain", &[_][]const u8{ "nodeId", "community" } },
    .{ "algo.labelpropagation.stream", &[_][]const u8{ "nodeId", "label" } },
    .{ "labelpropagation", &[_][]const u8{ "nodeId", "label" } },
    .{ "algo.unionfind.stream", &[_][]const u8{ "nodeId", "setId" } },
    .{ "unionfind", &[_][]const u8{ "nodeId", "setId" } },
    .{ "algo.scc.stream", &[_][]const u8{ "nodeId", "componentId" } },
    .{ "scc", &[_][]const u8{ "nodeId", "componentId" } },
    .{ "algo.harmonic.stream", &[_][]const u8{ "nodeId", "harmonic" } },
    .{ "harmonic", &[_][]const u8{ "nodeId", "harmonic" } },
    .{ "algo.bridgeleverage.stream", &[_][]const u8{ "nodeId", "bridgeLeverage" } },
    .{ "bridgeleverage", &[_][]const u8{ "nodeId", "bridgeLeverage" } },
    .{ "algo.greycardinal.stream", &[_][]const u8{ "nodeId", "composite" } },
    .{ "greycardinal", &[_][]const u8{ "nodeId", "composite" } },
    .{ "algo.leiden.stream", &[_][]const u8{ "nodeId", "community" } },
    .{ "leiden", &[_][]const u8{ "nodeId", "community" } },
    .{ "algo.articulationpoints.stream", &[_][]const u8{"nodeId"} },
    .{ "articulationpoints", &[_][]const u8{"nodeId"} },
    .{ "algo.bridges.stream", &[_][]const u8{ "sourceId", "targetId" } },
    .{ "bridges", &[_][]const u8{ "sourceId", "targetId" } },
    .{ "algo.biconnectedcomponents.stream", &[_][]const u8{ "nodeId", "componentId" } },
    .{ "biconnected", &[_][]const u8{ "nodeId", "componentId" } },
    .{ "biconnectedcomponents", &[_][]const u8{ "nodeId", "componentId" } },
    .{ "algo.graphdensity", &[_][]const u8{"density"} },
    .{ "algo.graphdensity.stream", &[_][]const u8{"density"} },
    .{ "graphdensity", &[_][]const u8{"density"} },
    .{ "algo.density", &[_][]const u8{"density"} },
    .{ "algo.graphdiameter", &[_][]const u8{"diameter"} },
    .{ "algo.graphdiameter.stream", &[_][]const u8{"diameter"} },
    .{ "graphdiameter", &[_][]const u8{"diameter"} },
    .{ "algo.diameter", &[_][]const u8{"diameter"} },
    .{ "algo.meandistance", &[_][]const u8{"meanDistance"} },
    .{ "algo.meandistance.stream", &[_][]const u8{"meanDistance"} },
    .{ "meandistance", &[_][]const u8{"meanDistance"} },
    .{ "algo.globalclustering", &[_][]const u8{"coefficient"} },
    .{ "algo.globalclustering.stream", &[_][]const u8{"coefficient"} },
    .{ "globalclustering", &[_][]const u8{"coefficient"} },
    .{ "algo.globalclusteringcoefficient", &[_][]const u8{"coefficient"} },
    .{ "algo.katz.stream", &[_][]const u8{ "nodeId", "score" } },
    .{ "katz", &[_][]const u8{ "nodeId", "score" } },
    .{ "algo.katzcentrality.stream", &[_][]const u8{ "nodeId", "score" } },
    .{ "algo.hits.stream", &[_][]const u8{ "nodeId", "hub", "authority" } },
    .{ "hits", &[_][]const u8{ "nodeId", "hub", "authority" } },
    .{ "algo.trianglecount", &[_][]const u8{"triangleCount"} },
    .{ "algo.trianglecounting", &[_][]const u8{"triangleCount"} },
    .{ "algo.trianglecounting.stream", &[_][]const u8{"triangleCount"} },
    .{ "trianglecounting", &[_][]const u8{"triangleCount"} },
    .{ "algo.localclustering", &[_][]const u8{ "nodeId", "coefficient" } },
    .{ "algo.localclustering.stream", &[_][]const u8{ "nodeId", "coefficient" } },
    .{ "localclustering", &[_][]const u8{ "nodeId", "coefficient" } },
    .{ "algo.localclusteringcoefficient", &[_][]const u8{ "nodeId", "coefficient" } },
    .{ "algo.kcore.stream", &[_][]const u8{ "nodeId", "coreness" } },
    .{ "kcore", &[_][]const u8{ "nodeId", "coreness" } },
    .{ "algo.kshell.stream", &[_][]const u8{ "nodeId", "shell" } },
    .{ "kshell", &[_][]const u8{ "nodeId", "shell" } },
    .{ "algo.bfs.stream", &[_][]const u8{"path"} },
    .{ "bfs", &[_][]const u8{"path"} },
    .{ "algo.dfs.stream", &[_][]const u8{"path"} },
    .{ "dfs", &[_][]const u8{"path"} },
    .{ "algo.dijkstra.stream", &[_][]const u8{ "path", "cost" } },
    .{ "algo.shortestpath.dijkstra", &[_][]const u8{ "path", "cost" } },
    .{ "dijkstra", &[_][]const u8{ "path", "cost" } },
    .{ "geode.auth.user_import", &[_][]const u8{ "status", "username", "algorithm" } },
    .{ "geode.auth.user_list", &[_][]const u8{ "username", "email", "role", "active" } },
    .{ "geode.auth.user_delete", &[_][]const u8{ "status", "username" } },
    .{ "geode.auth.user_show", &[_][]const u8{ "username", "email", "role", "status" } },
    .{ "geode.auth.user_enable", &[_][]const u8{ "status", "username" } },
    .{ "geode.auth.user_disable", &[_][]const u8{ "status", "username" } },
    .{ "geode.auth.user_assign_role", &[_][]const u8{"status"} },
    .{ "geode.auth.user_set_attribute", &[_][]const u8{"status"} },
    .{ "geode.auth.user_remove_attribute", &[_][]const u8{"status"} },
    .{ "geode.auth.user_permissions", &[_][]const u8{ "username", "permission" } },
    .{ "geode.auth.user_change_password", &[_][]const u8{"status"} },
    .{ "geode.auth.user_reset_password", &[_][]const u8{"status"} },
    .{ "geode.auth.mfa_verify", &[_][]const u8{ "status", "username" } },
    .{ "geode.auth.role_create", &[_][]const u8{"status"} },
    .{ "geode.auth.role_delete", &[_][]const u8{"status"} },
    .{ "geode.auth.role_list", &[_][]const u8{"role_name"} },
    .{ "geode.auth.policy_create", &[_][]const u8{"status"} },
    .{ "geode.auth.policy_list", &[_][]const u8{ "name", "scope_graph", "valid", "condition" } },
    .{ "geode.auth.policy_delete", &[_][]const u8{"status"} },
    .{ "geode.auth.grant", &[_][]const u8{"status"} },
    .{ "geode.auth.revoke", &[_][]const u8{"status"} },
    .{ "geode.auth.grant_list", &[_][]const u8{ "username", "graph", "action" } },
    .{ "geode.rls.add_deny_policy", &[_][]const u8{"status"} },
    .{ "geode.rls.remove_deny_policy", &[_][]const u8{"status"} },
    .{ "geode.rls.list_deny_policies", &[_][]const u8{ "graph", "label", "username" } },
    .{ "geode.rls.policy_count", &[_][]const u8{"count"} },
    .{ "geode.rls.add_attribute_policy", &[_][]const u8{"status"} },
    .{ "geode.rls.remove_attribute_policy", &[_][]const u8{"status"} },
    .{ "tde.test_encryption", &[_][]const u8{ "success", "bytes_encrypted", "encryption_time_ms" } },
    .{ "tde.test_decryption", &[_][]const u8{ "success", "bytes_decrypted", "decryption_time_ms" } },
    .{ "tde.test_key_escrow", &[_][]const u8{ "escrow_successful", "recovery_tested", "shares_created", "threshold" } },
    .{ "tde.test_transparent_encryption", &[_][]const u8{ "types_tested", "all_transparent", "errors_encountered" } },
    .{ "tde.encrypt_page", &[_][]const u8{ "success", "page_id", "encrypted_size", "ciphertext" } },
    .{ "tde.encrypt_page_test", &[_][]const u8{ "page_id", "encryption_status", "page_size_encrypted", "integrity_check" } },
    .{ "tde.encrypt_backup_test", &[_][]const u8{ "backup_id", "encryption_status", "backup_size", "integrity_verified" } },
    .{ "tde.roundtrip_test", &[_][]const u8{ "original_data", "decrypted_data", "roundtrip_success" } },
    .{ "tde.simulate_oltp_workload", &[_][]const u8{ "avg_transaction_time_ms", "tps_with_encryption", "tps_without_encryption", "degradation_percentage", "concurrent_transactions", "transactions" } },
    .{ "tde.test_kms_wrap_unwrap", &[_][]const u8{ "wrap_success", "unwrap_success", "roundtrip_verified", "latency_ms" } },
    .{ "tde.test_kms_attestation", &[_][]const u8{ "attestation_valid", "signature_verified", "ed25519_verification", "tamper_detected" } },
    .{ "cdc.enable", &[_][]const u8{"status"} },
    .{ "cdc.disable", &[_][]const u8{ "status", "final_statistics" } },
    .{ "cdc.export_diagnostics", &[_][]const u8{ "event_count", "malformed_count", "last_seq_id" } },
    .{ "cdc.get_guardrail_status", &[_][]const u8{ "current_epoch", "warn_threshold", "abort_threshold", "pending_events" } },
    .{ "cdc.reset_guardrails", &[_][]const u8{ "status", "new_epoch" } },
    .{ "cdc.stop", &[_][]const u8{ "status", "final_event_count" } },
    .{ "cdc.start", &[_][]const u8{ "status", "event_count" } },
    .{ "geode.fle.configurefield", &[_][]const u8{"status"} },
    .{ "geode.fle.grantplaintext", &[_][]const u8{"status"} },
    .{ "geode.fle.revokeplaintext", &[_][]const u8{"status"} },
    .{ "geode.fle.grantrole", &[_][]const u8{"status"} },
    .{ "geode.fle.revokerole", &[_][]const u8{"status"} },
    .{ "geode.fle.getfieldconfig", &[_][]const u8{ "encrypted", "algorithm", "searchable" } },
    .{ "geode.fle.listencryptedfields", &[_][]const u8{ "field_name", "algorithm", "searchable" } },
    .{ "geode.storage.stats", &[_][]const u8{ "node_count", "edge_count", "label_count", "format_version", "page_size", "wal_lsn", "last_checkpoint_lsn", "free_pages_nodes", "free_pages_adj_out", "free_pages_adj_in", "free_pages_props", "free_pages_var" } },
    .{ "geode.storage.integrity", &[_][]const u8{ "node_count_consistent", "edge_count_consistent", "label_index_entries", "total_errors" } },
    .{ "db.labels", &[_][]const u8{"label"} },
    .{ "db.relationshiptypes", &[_][]const u8{"relationshipType"} },
    .{ "db.propertykeys", &[_][]const u8{"propertyKey"} },
    .{ "db.indexes", &[_][]const u8{ "name", "type", "label", "properties" } },
    .{ "db.constraints", &[_][]const u8{ "name", "type", "label", "properties", "enforced" } },
    .{ "dbms.procedures", &[_][]const u8{ "name", "signature", "description" } },
    .{ "dbms.functions", &[_][]const u8{ "name", "signature", "description", "category" } },
    .{ "audit.test_signature_verification", &[_][]const u8{ "verified", "signatures_checked", "failures" } },
    .{ "audit.get_merkle_digests", &[_][]const u8{ "root_hash", "leaf_count", "tree_height" } },
    .{ "audit.test_file_output", &[_][]const u8{ "success", "file_path", "events_written" } },
    .{ "audit.test_auth_categories", &[_][]const u8{ "category", "events_logged", "success" } },
    .{ "audit.cleanup_log_files", &[_][]const u8{ "success", "files_deleted", "space_freed_bytes" } },
    .{ "audit.cleanup_test_artifacts", &[_][]const u8{ "files_cleaned", "logs_archived", "test_data_removed" } },
    .{ "geode.auth.mfa_enable", &[_][]const u8{ "status", "username", "warning" } },
    .{ "geode.auth.mfa_disable", &[_][]const u8{ "status", "username" } },
    .{ "geode.fle.migrateencrypt", &[_][]const u8{ "graph", "scanned", "encrypted", "already_encrypted", "non_string", "skipped_tenant", "skipped_rls", "batches", "complete", "dead_pages_zeroed", "dead_bytes_zeroed" } },
    .{ "geode.storage.scrub", &[_][]const u8{ "graph", "free_pages_zeroed", "slab_bytes_zeroed", "var_slab_bytes_zeroed", "orphan_pages_freed", "error" } },
    .{ "geode.tenant.create", &[_][]const u8{ "tenant_id", "parent", "created" } },
    .{ "geode.tenant.list", &[_][]const u8{ "tenant_id", "parent", "active", "max_connections", "max_concurrent_queries" } },
    .{ "geode.tenant.show", &[_][]const u8{ "tenant_id", "parent", "active", "max_connections", "max_concurrent_queries" } },
    .{ "geode.tenant.drop", &[_][]const u8{ "tenant_id", "dropped", "nodes_deleted", "edges_deleted" } },
    .{ "geode.tenant.set_quota", &[_][]const u8{ "tenant_id", "updated" } },
    .{ "geode.tenant.backfill_edge_tags", &[_][]const u8{ "edge_id", "graph", "edge_type", "edge_tenant", "from_tenant", "to_tenant", "action", "reason" } },
    .{ "geode.tenant.grant", &[_][]const u8{ "username", "scope", "granted" } },
    .{ "geode.tenant.revoke", &[_][]const u8{ "username", "scope", "revoked" } },
    .{ "geode.tenant.grants", &[_][]const u8{ "username", "scope" } },
    .{ "geode.fts.search", &[_][]const u8{ "node", "score" } },
    .{ "geode.fts.phrase", &[_][]const u8{ "node", "score" } },
    .{ "geode.fts.proximity", &[_][]const u8{ "node", "score" } },
    .{ "geode.fts.rebuild", &[_][]const u8{ "index", "nodes_indexed" } },
    .{ "geode.ts.insert", &[_][]const u8{"inserted"} },
    .{ "geode.ts.insert_many", &[_][]const u8{"inserted"} },
    .{ "geode.ts.range", &[_][]const u8{ "ts", "value" } },
    .{ "geode.ts.last", &[_][]const u8{ "ts", "value" } },
    .{ "geode.ts.bucket_avg", &[_][]const u8{ "bucket_ts", "avg" } },
    .{ "geode.ts.sample_by", &[_][]const u8{ "bucket_ts", "value" } },
});

/// The columns `name` (lowercase) returns for `args`; null for a procedure
/// that does not exist or is refused whatever it is called with.
pub fn of(name: []const u8, args: []const *ast.Expr) ?[]const []const u8 {
    // These two read their arguments from string literals only.
    if (std.mem.eql(u8, name, "geode.auth.user_create")) {
        const generated = std.mem.eql(u8, literal(args, 1), "auto_generated_password_placeholder");
        const columns: []const []const u8 = &.{ "status", "username", "generated_password" };
        return if (generated) columns else columns[0..2];
    }
    if (std.mem.eql(u8, name, "geode.auth.mfa_setup")) {
        return if (std.mem.indexOf(u8, literal(args, 1), "show-uri") != null)
            &.{ "provisioning_uri", "secret", "warning" }
        else
            &.{ "mfa_secret", "recovery_codes", "warning" };
    }
    return declared.get(name);
}

fn literal(args: []const *ast.Expr, i: usize) []const u8 {
    return if (i < args.len and args[i].* == .String) args[i].String else "";
}

/// Each dispatch table calls this at compile time: a procedure without its
/// columns here could answer NULL for a name it does not return.
pub fn requireDeclared(comptime names: []const []const u8) void {
    @setEvalBranchQuota(1_000_000);
    for (names) |name| {
        if (std.mem.startsWith(u8, name, "geode.auth.apikey_")) continue; // refused
        if (of(name, &.{}) == null) @compileError("procedure_columns.zig does not declare the columns of " ++ name);
    }
}
