// FLE DDL executor wiring reproduction test.
//
// Pre-fix, the .CreateGraphType branch in src/execution.zig was a no-op:
// the parser accepted `CREATE GRAPH TYPE Foo { ssn STRING @encrypted(...) }`
// but the executor discarded the annotation, leaving the FLE catalog empty
// and blocking every downstream FLE workflow (grant-plaintext, migrate-
// encrypt) — see the catalog of gaps in
// ../geode-test-harness/geodetestlab-cli/specs/fle_field_encryption_audit.yml
//
// Post-fix, the executor walks the parsed FieldDefinitions, parses each
// field's annotations via src/schema/annotations.zig, and registers any
// encrypted/searchable/visible fields through SchemaCatalog.configureField.
// These tests assert that round-trip.

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");

const execution = geode.execution;
const graph_store = geode.graph_store;
const fle_integration = geode.fle_integration;

// Mirror the harness used by tests/e2e_multi_graph.zig so the test runs
// against the same global-state lifecycle the production executor sees.
fn tmpDirRealpathAlloc(allocator: std.mem.Allocator, tmp_sub_path: []const u8) ![]u8 {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rc = std.os.linux.getcwd(&cwd_buf, cwd_buf.len);
    const cwd_len = if (@as(isize, @bitCast(rc)) < 0) return error.GetCwdFailed else rc;
    var actual_len = cwd_len;
    while (actual_len > 0 and cwd_buf[actual_len - 1] == 0) : (actual_len -= 1) {}
    return std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/{s}", .{ cwd_buf[0..actual_len], tmp_sub_path });
}

const Harness = struct {
    allocator: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    data_dir: []u8,
    session: execution.SessionState,
    ctx: execution.ExecutionContext,

    pub fn init(allocator: std.mem.Allocator) !Harness {
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        fle_integration.catalog_mod.resetGlobalCatalog(allocator);

        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();

        const data_dir = try tmpDirRealpathAlloc(allocator, &tmp.sub_path);
        errdefer allocator.free(data_dir);

        graph_store.setDataDirOverride(allocator, data_dir);
        _ = graph_store.getGlobalStore(allocator);

        const cat = try execution.ensureCatalogInstance(allocator);
        var session = execution.SessionState.init(allocator);

        return .{
            .allocator = allocator,
            .tmp = tmp,
            .data_dir = data_dir,
            .session = session,
            .ctx = execution.ExecutionContext{
                .catalog = cat,
                .session_state = &session,
            },
        };
    }

    pub fn deinit(self: *Harness) void {
        self.session.deinit();
        fle_integration.catalog_mod.resetGlobalCatalog(self.allocator);
        execution.cleanupCatalogInstance();
        graph_store.deinitGlobalStore();
        graph_store.setDataDirOverride(self.allocator, null);
        self.allocator.free(self.data_dir);
        self.tmp.cleanup();
    }

    pub fn runQuery(self: *Harness, query: []const u8) !execution.ExecutionResult {
        var parsed = try geode.parseGql(query, self.allocator);
        defer parsed.deinit();
        return execution.executeStatementWithContext(self.allocator, parsed.program.statements[0], self.ctx);
    }
};

test "CREATE GRAPH TYPE with @encrypted registers field in FLE catalog" {
    const allocator = testing.allocator;
    var h = try Harness.init(allocator);
    defer h.deinit();

    // Use the exact syntax called out in the harness spec's limitation #1.
    var res = try h.runQuery(
        \\CREATE GRAPH TYPE Person AS { ssn STRING @encrypted(alg:"AES-256-GCM", key_scope:"field") }
    );
    res.deinit(allocator);

    const catalog = try fle_integration.catalog_mod.globalCatalog(allocator);
    try testing.expect(catalog.isFieldEncrypted("Person", "ssn"));

    const field_meta = catalog.getFieldMetadata("Person", "ssn") orelse return error.FieldMetadataMissing;
    try testing.expect(field_meta.encryption.enabled);
    try testing.expectEqual(@as(?@TypeOf(field_meta.encryption.algorithm), .aes256_gcm), field_meta.encryption.algorithm);
}

test "CREATE GRAPH TYPE without annotations does not touch FLE catalog" {
    const allocator = testing.allocator;
    var h = try Harness.init(allocator);
    defer h.deinit();

    var res = try h.runQuery("CREATE GRAPH TYPE Plain AS { name STRING, age INT }");
    res.deinit(allocator);

    const catalog = try fle_integration.catalog_mod.globalCatalog(allocator);
    // Unannotated CREATE GRAPH TYPE must NOT register the type with the FLE
    // catalog; isFieldEncrypted should return false on every probe.
    try testing.expect(!catalog.isFieldEncrypted("Plain", "name"));
    try testing.expect(!catalog.isFieldEncrypted("Plain", "age"));
}

test "CREATE GRAPH TYPE with multiple annotated fields registers each" {
    const allocator = testing.allocator;
    var h = try Harness.init(allocator);
    defer h.deinit();

    var res = try h.runQuery(
        \\CREATE GRAPH TYPE Patient AS { ssn STRING @encrypted(alg:"AES-256-GCM"), email STRING @encrypted(alg:"CHACHA20-POLY1305") }
    );
    res.deinit(allocator);

    const catalog = try fle_integration.catalog_mod.globalCatalog(allocator);

    try testing.expect(catalog.isFieldEncrypted("Patient", "ssn"));
    try testing.expect(catalog.isFieldEncrypted("Patient", "email"));

    const ssn_meta = catalog.getFieldMetadata("Patient", "ssn") orelse return error.FieldMetadataMissing;
    try testing.expectEqual(@as(?@TypeOf(ssn_meta.encryption.algorithm), .aes256_gcm), ssn_meta.encryption.algorithm);

    const email_meta = catalog.getFieldMetadata("Patient", "email") orelse return error.FieldMetadataMissing;
    try testing.expectEqual(@as(?@TypeOf(email_meta.encryption.algorithm), .chacha20_poly1305), email_meta.encryption.algorithm);
}

test "CREATE GRAPH TYPE with @encrypted unblocks migrate-encrypt (item #4)" {
    // After the schema is registered via GQL DDL, the offline migrate path
    // (src/admin/fle_commands.zig::migrateEncrypt) finds the type in the
    // catalog instead of failing with SchemaNotFound. The harness spec's
    // limitation #4 is "migrate-encrypt requires a pre-registered schema;
    // without #1 above we have no schema to migrate."
    const allocator = testing.allocator;
    var h = try Harness.init(allocator);
    defer h.deinit();

    var res = try h.runQuery(
        \\CREATE GRAPH TYPE Account AS { card_number STRING @encrypted(alg:"AES-256-GCM") }
    );
    res.deinit(allocator);

    const catalog = try fle_integration.catalog_mod.globalCatalog(allocator);
    const meta = catalog.getFieldMetadata("Account", "card_number") orelse return error.FieldMetadataMissing;
    try testing.expect(meta.encryption.enabled);
    // The presence of the field in the catalog is the pre-condition
    // migrate-encrypt checks for via fle_commands.migrateEncrypt. Once
    // present, item #4 is unblocked.
}
