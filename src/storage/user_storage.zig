const std = @import("std");

// Zig 0.16 compat: std.time.milliTimestamp/timestamp/microTimestamp removed.
fn compat_milliTimestamp() i64 {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    if (comptime @import("builtin").os.tag == .linux) {
        const rc = std.os.linux.clock_gettime(.REALTIME, &ts);
        if (rc != 0) return 0;
    } else {
        const rc = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
        if (rc != 0) return 0;
    }
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}
fn compat_timestamp() i64 {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    if (comptime @import("builtin").os.tag == .linux) {
        const rc = std.os.linux.clock_gettime(.REALTIME, &ts);
        if (rc != 0) return 0;
    } else {
        const rc = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
        if (rc != 0) return 0;
    }
    return @as(i64, ts.sec);
}
fn compat_microTimestamp() i64 {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    if (comptime @import("builtin").os.tag == .linux) {
        const rc = std.os.linux.clock_gettime(.REALTIME, &ts);
        if (rc != 0) return 0;
    } else {
        const rc = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
        if (rc != 0) return 0;
    }
    return @as(i64, ts.sec) * 1_000_000 + @divTrunc(@as(i64, ts.nsec), 1_000);
}
const Allocator = std.mem.Allocator;
const graph_store = @import("geode").graph_store;
/// SONNY-6329: the io `user_cache_lock` is taken with (as PolicyCatalog's).
const cache_lock_io = std.Io.Threaded.global_single_threaded.io();
const auth_hmac = @import("auth_lib").hmac;

// CANARY: REQ=REQ-GQL-202; FEATURE="UserStorage"; ASPECT=PersistentStorage; STATUS=TESTED; TEST=TestCANARY_REQ_GQL_202_UserStorage; OWNER=security; UPDATED=2026-02-24

const logging = @import("logging");
const log = logging.scoped("user_storage");
const Attr = logging.Attr;

// GAP-0854 follow-up: alias the lowest-layer constant (graph_store) so the
// security-graph name cannot drift across the FLE guard, auth manager, and
// user storage.
const SECURITY_GRAPH_NAME = graph_store.SECURITY_GRAPH_NAME;
pub const USER_LABEL = "User";
const ROLE_LABEL = "Role";
const PERMISSION_LABEL = "Permission";
const POLICY_LABEL = "Policy";
const AUTH_CHAIN_ROOT_LABEL = "AuthChainRoot";
const HAS_ROLE_EDGE = "HAS_ROLE";
pub const GRAPH_GRANT_LABEL = "GraphGrant";
/// SONNY-6341: a user's permission to act under one FLE role.
pub const FLE_ROLE_GRANT_LABEL = "FleRoleGrant";
/// SONNY-6608: a user's MFA recovery codes, as SHA-256 digests.
pub const MFA_RECOVERY_CODES_LABEL = "MfaRecoveryCodes";
/// SONNY-6614: a user's offline MFA verification attempts.
pub const MFA_ATTEMPTS_LABEL = "MfaAttempts";

fn computeRecordHmacChecked(hmac_key: *const [32]u8, props: []const auth_hmac.KeyValue) [32]u8 {
    // error-policy: D — computeRecordHmac's only error is TooManyProperties
    // (>128 props); every call site passes a fixed-size props array well under that.
    return auth_hmac.computeRecordHmac(hmac_key, props) catch unreachable;
}

/// The `__geode_security` HMAC of a user record: HMAC-SHA256 under
/// `hmac_key` over every persisted field, sorted by key name. A pure
/// function of (key, record) -- equal input gives an equal HMAC, which the
/// chain verification (`AuthGraphManager.verifyChain`) depends on. Used by
/// both `persistUserWithHmac` (writer) and the verifier.
pub fn userRecordHmac(hmac_key: *const [32]u8, record: *const UserStorageBackend.UserRecord) [32]u8 {
    var id_buf: [20]u8 = undefined;
    const id_str = std.fmt.bufPrint(&id_buf, "{d}", .{record.id}) catch "0";
    var created_buf: [20]u8 = undefined;
    const created_str = std.fmt.bufPrint(&created_buf, "{d}", .{record.created_at}) catch "0";
    var updated_buf: [20]u8 = undefined;
    const updated_str = std.fmt.bufPrint(&updated_buf, "{d}", .{record.updated_at}) catch "0";
    var pwd_changed_buf: [20]u8 = undefined;
    const pwd_changed_str = std.fmt.bufPrint(&pwd_changed_buf, "{d}", .{record.password_changed_at}) catch "0";
    var lockout_buf: [20]u8 = undefined;
    const lockout_str = std.fmt.bufPrint(&lockout_buf, "{d}", .{record.lockout_until}) catch "0";
    var last_login_buf: [20]u8 = undefined;
    const last_login_str = std.fmt.bufPrint(&last_login_buf, "{d}", .{record.last_login}) catch "0";
    var failed_buf: [10]u8 = undefined;
    const failed_str = std.fmt.bufPrint(&failed_buf, "{d}", .{record.failed_login_attempts}) catch "0";
    var auth_version_buf: [20]u8 = undefined;
    const auth_version_str = std.fmt.bufPrint(&auth_version_buf, "{d}", .{record.auth_version}) catch "0";

    const mfa_secret = record.getMFASecret() orelse "";
    const attributes_json = record.getAttributesJson() orelse "";

    const props = [_]auth_hmac.KeyValue{
        .{ .key = "attributes_json", .value = attributes_json },
        .{ .key = "auth_version", .value = auth_version_str },
        .{ .key = "created_at", .value = created_str },
        .{ .key = "email", .value = record.getEmail() },
        .{ .key = "failed_login_attempts", .value = failed_str },
        .{ .key = "hash_algorithm", .value = record.getHashAlgorithm() },
        .{ .key = "id", .value = id_str },
        .{ .key = "is_active", .value = if (record.is_active) "true" else "false" },
        .{ .key = "is_default_user", .value = if (record.is_default_user) "true" else "false" },
        .{ .key = "is_superuser", .value = if (record.is_superuser) "true" else "false" },
        .{ .key = "last_login", .value = last_login_str },
        .{ .key = "lockout_until", .value = lockout_str },
        .{ .key = "mfa_enabled", .value = if (record.mfa_enabled) "true" else "false" },
        .{ .key = "mfa_secret", .value = mfa_secret },
        .{ .key = "password_changed_at", .value = pwd_changed_str },
        .{ .key = "password_hash", .value = record.getPasswordHash() },
        .{ .key = "password_reset_required", .value = if (record.password_reset_required) "true" else "false" },
        .{ .key = "salt", .value = std.mem.sliceTo(&record.salt, 0) },
        .{ .key = "updated_at", .value = updated_str },
        .{ .key = "username", .value = record.getUsername() },
    };
    return computeRecordHmacChecked(hmac_key, &props);
}

pub const UserStorageBackend = struct {
    allocator: Allocator,
    store: *graph_store.GraphStore,

    // In-memory cache for fast lookups
    /// SONNY-6329: guarded by `user_cache_lock`; reach it through the
    /// methods below (`getUser`, `getUserByUsername`, `findUserIdByUsername`,
    /// `putCachedUser`, `removeCachedUser`, `cachedUserIds`, ...).
    user_cache: std.AutoHashMap(u64, UserRecord),
    // CANARY: REQ=REQ-SONNY-6329-USER-CACHE-LOCK; FEATURE="GQL Auth DDL Persistence"; ASPECT=UserCacheRwLock; STATUS=TESTED; TEST=tests/test_sonny6329_user_cache_and_ddl_serialization.zig; OWNER=security; UPDATED=2026-11-12
    /// SONNY-6329: guards `user_cache`. Lookups (`graphGrantCheck` resolving
    /// a user on every policy decision the decision cache misses, the grant
    /// procedures, LSP visibility) hold it shared and copy what they return;
    /// the user writers hold it exclusively for the map change alone. A leaf:
    /// held for the map operation only, never across a graph-store call,
    /// I/O, an allocation of anything but the map, or any other lock, so it
    /// may be taken under any lock (a graph lock, `user_store_mutex`,
    /// `PolicyCatalog.rwlock` shared inside `gps.decide`). Nothing is ever
    /// acquired while it is held, and no thread takes it twice. The map had
    /// no lock: a decision on one connection walked it while CREATE / DROP /
    /// ALTER USER on another rehashed it.
    user_cache_lock: std.Io.RwLock = .init,
    role_cache: std.AutoHashMap(u64, RoleRecord),
    permission_cache: std.AutoHashMap(u64, PermissionRecord),
    policy_cache: std.AutoHashMap(u64, PolicyRecord),

    // Map entity id -> GraphStore node id
    user_nodes: std.AutoHashMap(u64, u64),
    role_nodes: std.AutoHashMap(u64, u64),
    permission_nodes: std.AutoHashMap(u64, u64),
    policy_nodes: std.AutoHashMap(u64, u64),
    /// The stored policy records no loader may use (`RefusedPolicy`).
    refused_policies: std.ArrayList(RefusedPolicy) = .empty,
    graph_grant_nodes: std.AutoHashMap(u64, u64),
    /// SONNY-6341: FLE role grant id (`fleRoleGrantId`) -> node id.
    fle_role_grant_nodes: std.AutoHashMap(u64, u64),
    /// SONNY-6608: user id -> its MfaRecoveryCodes node id.
    mfa_recovery_nodes: std.AutoHashMap(u64, u64),
    /// SONNY-6614: user id -> its MfaAttempts node id.
    mfa_attempt_nodes: std.AutoHashMap(u64, u64),

    // AuthChainRoot singleton node ID (null if not yet created)
    chain_root_node: ?u64,

    const Self = @This();

    // Persistent record structures
    /// SONNY-6609: room for a sealed TOTP secret (it was 64, a plaintext
    /// base32 secret).
    pub const mfa_secret_field_len = 128;

    pub const UserRecord = extern struct {
        id: u64,
        username: [64]u8,
        username_len: u16,
        email: [128]u8,
        email_len: u16,
        password_hash: [256]u8,
        password_hash_len: u16,
        salt: [32]u8,
        is_active: bool,
        is_superuser: bool,
        mfa_enabled: bool,
        /// SONNY-6609: the TOTP secret sealed (`AuthGraphManager.sealMfaSecret`,
        /// "aesgcm1$" + base64url(nonce || ciphertext || tag)); a store
        /// written before holds it in plaintext until the server loads it.
        mfa_secret: [mfa_secret_field_len]u8,
        mfa_secret_len: u16,
        failed_login_attempts: u16,
        lockout_until: i64,
        last_login: i64,
        created_at: i64,
        updated_at: i64,
        // HMAC chain integrity fields (added for auth storage migration)
        password_changed_at: i64, // timestamp for password expiry policy
        hash_algorithm: [16]u8, // stores "argon2id" or "blake2b"
        hash_algorithm_len: u16,
        is_default_user: bool, // auto-created admin flag
        password_reset_required: bool, // force password change on next login
        auth_version: u64, // monotonic session invalidation version
        attributes_json: [2048]u8,
        attributes_json_len: u16,
        // Variable-length attributes section follows (unused in GraphStore backend)
        attributes_len: u32,

        pub fn getUsername(self: *const UserRecord) []const u8 {
            return self.username[0..self.username_len];
        }

        pub fn getEmail(self: *const UserRecord) []const u8 {
            return self.email[0..self.email_len];
        }

        pub fn getPasswordHash(self: *const UserRecord) []const u8 {
            return self.password_hash[0..self.password_hash_len];
        }

        pub fn getMFASecret(self: *const UserRecord) ?[]const u8 {
            if (self.mfa_secret_len == 0) return null;
            return self.mfa_secret[0..self.mfa_secret_len];
        }

        pub fn getHashAlgorithm(self: *const UserRecord) []const u8 {
            return self.hash_algorithm[0..self.hash_algorithm_len];
        }

        pub fn getAttributesJson(self: *const UserRecord) ?[]const u8 {
            if (self.attributes_json_len == 0) return null;
            return self.attributes_json[0..self.attributes_json_len];
        }
    };

    pub const RoleRecord = extern struct {
        id: u64,
        name: [64]u8,
        name_len: u16,
        description: [256]u8,
        description_len: u16,
        parent_role: u64, // 0 = no parent
        priority: u32,
        is_system: bool,
        created_at: i64,
        updated_at: i64,

        pub fn getName(self: *const RoleRecord) []const u8 {
            return self.name[0..self.name_len];
        }

        pub fn getDescription(self: *const RoleRecord) []const u8 {
            return self.description[0..self.description_len];
        }
    };

    pub const PermissionRecord = extern struct {
        id: u64,
        name: [64]u8,
        name_len: u16,
        resource: [128]u8,
        resource_len: u16,
        action: u8, // Encoded Action enum
        conditions: [512]u8,
        conditions_len: u16,
        created_at: i64,

        pub fn getName(self: *const PermissionRecord) []const u8 {
            return self.name[0..self.name_len];
        }

        pub fn getResource(self: *const PermissionRecord) []const u8 {
            return self.resource[0..self.resource_len];
        }

        pub fn getConditions(self: *const PermissionRecord) ?[]const u8 {
            if (self.conditions_len == 0) return null;
            return self.conditions[0..self.conditions_len];
        }
    };

    // CANARY: REQ=REQ-SONNY-2750-POLICY-RECORD-KIND; FEATURE="GPS Policy Persistence"; ASPECT=RecordKind; STATUS=TESTED; TEST=tests/test_sonny2750_policy_record_kind.zig; OWNER=security; UPDATED=2026-09-25
    /// SONNY-2750: which policy system a :Policy record in `__geode_security`
    /// belongs to. GPS (`policy_persistence`, CREATE POLICY) and RLS (the
    /// geode-auth CLI through `user_manager`, and `geode auth policy create`)
    /// write the same record type, with different meanings for `operation`,
    /// `permissive` and the USING text. GPS startup hydration loaded every
    /// record as a GPS policy, so an RLS `update` policy came back as a GPS
    /// "allow write on `default` for everyone". Stored as the `kind` property;
    /// see `fromProperty`.
    pub const PolicyKind = enum(u8) {
        /// No `kind` property: written before SONNY-2750. `effectiveKind`
        /// classifies it by shape.
        legacy = 0,
        gps = 1,
        rls = 2,
        /// A `kind` property that is neither "gps" nor "rls". No loader
        /// accepts it.
        invalid = 3,
        // CANARY: REQ=REQ-SONNY-3034-RLS-RESTRICTIONS-DURABLE; FEATURE="RLS deny-policy procedure"; ASPECT=RecordKinds; STATUS=TESTED; TEST=tests/test_sonny3034_rls_restrictions_durable.zig; OWNER=security; UPDATED=2026-11-12
        /// SONNY-3034: a `geode.rls.add_deny_policy` label deny: `graph`,
        /// `table` (the label), and the user in the USING text (none: every
        /// user). Loaded at startup into both label engines.
        rls_deny = 4,
        /// SONNY-3034: a `geode.rls.add_attribute_policy` restriction:
        /// `graph`, `table` (the label), the row property in the USING text
        /// and the ABAC attribute key in the CHECK text. Loaded at startup
        /// into the expression engine.
        rls_attribute = 5,

        /// Strict decoding of a stored `kind` property: exactly "gps" or
        /// "rls"; any other value, or another type, is `.invalid`; a missing
        /// property is `.legacy`.
        pub fn fromProperty(value: ?graph_store.PropertyValue) PolicyKind {
            const v = value orelse return .legacy;
            if (v != .String) return .invalid;
            if (std.mem.eql(u8, v.String, "gps")) return .gps;
            if (std.mem.eql(u8, v.String, "rls")) return .rls;
            if (std.mem.eql(u8, v.String, "rls_deny")) return .rls_deny;
            if (std.mem.eql(u8, v.String, "rls_attribute")) return .rls_attribute;
            return .invalid;
        }

        /// The stored form of a kind a writer may persist.
        pub fn property(self: PolicyKind) ?[]const u8 {
            return switch (self) {
                .gps => "gps",
                .rls => "rls",
                .rls_deny => "rls_deny",
                .rls_attribute => "rls_attribute",
                .legacy, .invalid => null,
            };
        }
    };

    // CANARY: REQ=REQ-AUDIT-ROWSEC-UNUSABLE-POLICIES; FEATURE="GPS Policy Persistence"; ASPECT=RefusedRecords; STATUS=TESTED; TEST=tests/test_audit_rowsec_unusable_policies.zig; OWNER=security; UPDATED=2026-12-23
    /// A stored :Policy record that cannot be used as it stands. What it was
    /// written to restrict is not known, so it is not skipped: startup puts
    /// it into the policy catalog, which closes `graph` to non-Admins.
    pub const RefusedPolicy = struct {
        node_id: u64,
        /// The id it is kept under in `policy_cache` and in the HMAC chain,
        /// or null when it is in neither.
        cached_id: ?u64,
        /// What the listings call it and DROP POLICY takes: the stored name,
        /// or `policy_record_<node id>` when it has none of its own.
        name: []u8,
        /// The stored graph, or "*" when it is not known.
        graph: []u8,
        /// False only when the record says so.
        enabled: bool,
        /// The cause and the property, never a stored value.
        reason: []const u8,

        fn deinit(self: RefusedPolicy, allocator: Allocator) void {
            allocator.free(self.name);
            allocator.free(self.graph);
        }
    };

    pub const PolicyRecord = extern struct {
        id: u64,
        name: [64]u8,
        name_len: u16,
        description: [256]u8,
        description_len: u16,
        graph: [64]u8,
        graph_len: u16,
        table: [64]u8,
        table_len: u16,
        operation: u8, // Encoded operation
        permissive: bool,
        enabled: bool,
        using_clause: [512]u8,
        using_clause_len: u16,
        check_clause: [512]u8,
        check_clause_len: u16,
        audit_level: u8,
        created_at: i64,
        updated_at: i64,
        created_by: u64,
        /// SONNY-2750: see `PolicyKind`.
        kind: PolicyKind,
        /// SONNY-2750: for a `.legacy` record, the writer its stored
        /// properties show (`legacyPolicyShape`), decided when it was
        /// loaded; `.invalid` otherwise.
        legacy_shape: PolicyKind,
        /// SONNY-2750: a property a policy needs was missing or of the wrong
        /// type when the record was loaded (`policyDefect`), or it conflicts
        /// with another record (`refuseConflictingNames`). The defaults stand
        /// in for what is missing, so no loader may use the record; it is in
        /// `refused_policies`.
        malformed: bool,

        pub fn getName(self: *const PolicyRecord) []const u8 {
            return self.name[0..self.name_len];
        }

        /// SONNY-2750: the record's kind; for a `.legacy` record (no `kind`
        /// property, written before SONNY-2750), the writer its stored
        /// properties show (`legacy_shape`), which is `.invalid` when a
        /// property that decides it is missing.
        pub fn effectiveKind(self: *const PolicyRecord) PolicyKind {
            return if (self.kind == .legacy) self.legacy_shape else self.kind;
        }

        pub fn getDescription(self: *const PolicyRecord) []const u8 {
            return self.description[0..self.description_len];
        }

        pub fn getGraph(self: *const PolicyRecord) []const u8 {
            return self.graph[0..self.graph_len];
        }

        pub fn getTable(self: *const PolicyRecord) []const u8 {
            return self.table[0..self.table_len];
        }

        pub fn getUsingClause(self: *const PolicyRecord) ?[]const u8 {
            if (self.using_clause_len == 0) return null;
            return self.using_clause[0..self.using_clause_len];
        }

        pub fn getCheckClause(self: *const PolicyRecord) ?[]const u8 {
            if (self.check_clause_len == 0) return null;
            return self.check_clause[0..self.check_clause_len];
        }
    };

    // CANARY: REQ=REQ-AUTH-GRANT-PERSIST-001; FEATURE="GQL Auth DDL Persistence"; ASPECT=Storage; STATUS=TESTED; TEST=geodetestlab/specs/geode_auth_ddl_persistence.yml; OWNER=security; UPDATED=2026-05-12
    pub const GraphGrantRecord = extern struct {
        id: u64,
        user_id: u64,
        graph_name: [128]u8,
        graph_name_len: u16,
        action: u8, // 0=Read, 1=Write, 2=Schema (mirrors PermissionRecord.action encoding)
        granted_at: i64,
        granted_by: u64,

        pub fn getGraphName(self: *const GraphGrantRecord) []const u8 {
            return self.graph_name[0..self.graph_name_len];
        }
    };

    pub fn init(allocator: Allocator, store: *graph_store.GraphStore) !Self {
        try ensureSecurityGraph(store);

        var self = Self{
            .allocator = allocator,
            .store = store,
            .user_cache = std.AutoHashMap(u64, UserRecord).init(allocator),
            .role_cache = std.AutoHashMap(u64, RoleRecord).init(allocator),
            .permission_cache = std.AutoHashMap(u64, PermissionRecord).init(allocator),
            .policy_cache = std.AutoHashMap(u64, PolicyRecord).init(allocator),
            .user_nodes = std.AutoHashMap(u64, u64).init(allocator),
            .role_nodes = std.AutoHashMap(u64, u64).init(allocator),
            .permission_nodes = std.AutoHashMap(u64, u64).init(allocator),
            .policy_nodes = std.AutoHashMap(u64, u64).init(allocator),
            .graph_grant_nodes = std.AutoHashMap(u64, u64).init(allocator),
            .fle_role_grant_nodes = std.AutoHashMap(u64, u64).init(allocator),
            .mfa_recovery_nodes = std.AutoHashMap(u64, u64).init(allocator),
            .mfa_attempt_nodes = std.AutoHashMap(u64, u64).init(allocator),
            .chain_root_node = null,
        };
        errdefer self.deinit();

        try self.loadCache();
        return self;
    }

    pub fn deinit(self: *Self) void {
        self.user_cache.deinit();
        self.role_cache.deinit();
        self.permission_cache.deinit();
        self.policy_cache.deinit();
        self.user_nodes.deinit();
        self.role_nodes.deinit();
        self.permission_nodes.deinit();
        self.policy_nodes.deinit();
        for (self.refused_policies.items) |r| r.deinit(self.allocator);
        self.refused_policies.deinit(self.allocator);
        self.graph_grant_nodes.deinit();
        self.fle_role_grant_nodes.deinit();
        self.mfa_recovery_nodes.deinit();
        self.mfa_attempt_nodes.deinit();
    }

    fn ensureSecurityGraph(store: *graph_store.GraphStore) !void {
        store.createGraph(SECURITY_GRAPH_NAME) catch |err| switch (err) {
            error.GraphAlreadyExists => {},
            else => return err,
        };
    }

    fn loadCache(self: *Self) !void {
        try self.loadUsersFromGraph();
        try self.loadRolesFromGraph();
        try self.loadPermissionsFromGraph();
        try self.loadPoliciesFromGraph();
        try self.loadGraphGrantsFromGraph();
        try self.loadFleRoleGrantsFromGraph();
        try self.loadMfaRecoveryCodesFromGraph();
        try self.loadMfaAttemptsFromGraph();
        // Hydrate `chain_root_node` from the persisted AuthChainRoot node so
        // a subsequent `persistChainRoot` call (e.g. during offline
        // reset-password rewriting the seal) updates the existing node
        // instead of creating a duplicate. Without this, repeated CLI
        // invocations against the same data dir leave multiple
        // AuthChainRoot nodes, and `verifyChain` on reload picks the
        // stale one and reports `ChainHashMismatch`.
        _ = try self.loadChainRoot();
    }

    fn loadUsersFromGraph(self: *Self) !void {
        const nodes_opt = self.store.getNodesByLabel(SECURITY_GRAPH_NAME, USER_LABEL);
        if (nodes_opt == null) return;

        for (nodes_opt.?) |node_id| {
            const record = (try loadUserRecordFromNode(self.store, node_id)) orelse continue;
            try self.putCachedUser(record.id, record);
            try self.user_nodes.put(record.id, node_id);
        }
    }

    fn loadUserRecordFromNode(store: *graph_store.GraphStore, node_id: u64) !?UserRecord {
        // Gap 0034 discipline, extended (merge interaction with the loop2
        // warm-hydration path): a snapshot-served reopen restores the label
        // postings WITHOUT materializing resident node bodies (engine scan
        // skipped — see loadOneGraphFromAdapterFull), so the raw `getNodePtr`
        // conflated "not yet resident" with "missing" and every persisted
        // security record became invisible after a clean-shutdown reopen
        // (admin login failed, bootstrap refused fail-closed). Read the body
        // HYDRATE-ON-MISS like loadChainRoot: null now really means the node
        // is absent from cache AND engine. SONNY-6594 (5): and a body that
        // cannot be read is the read's error: the user was left out of the
        // store loaded at start (and did not exist for the rest of the run).
        const node = (try store.getNodePtrHydratedChecked(node_id)) orelse return null;
        if (!std.mem.eql(u8, node.graph_name, SECURITY_GRAPH_NAME)) return null;

        const id_val = (try getIntProp(store, node_id, "id", -1));
        if (id_val < 0) return null;
        const user_id: u64 = @intCast(id_val);

        var record = blankUserRecord(user_id);
        record.username_len = copyIntoField(&record.username, (try getStringProp(store, node_id, "username", "")));
        record.email_len = copyIntoField(&record.email, (try getStringProp(store, node_id, "email", "")));
        record.password_hash_len = copyIntoField(&record.password_hash, (try getStringProp(store, node_id, "password_hash", "")));
        _ = copyIntoField(&record.salt, (try getStringProp(store, node_id, "salt", "")));
        record.is_active = (try getBoolProp(store, node_id, "is_active", true));
        record.is_superuser = (try getBoolProp(store, node_id, "is_superuser", false));
        record.mfa_enabled = (try getBoolProp(store, node_id, "mfa_enabled", false));
        record.mfa_secret_len = copyIntoField(&record.mfa_secret, (try getStringProp(store, node_id, "mfa_secret", "")));
        // SONNY-2757 (P29): out of range, the record is tampered: not loaded.
        record.failed_login_attempts = storedInt(u16, (try getIntProp(store, node_id, "failed_login_attempts", 0)), "failed_login_attempts", user_id) orelse return null;
        record.lockout_until = (try getIntProp(store, node_id, "lockout_until", 0));
        record.last_login = (try getIntProp(store, node_id, "last_login", 0));
        record.created_at = try getIntProp(store, node_id, "created_at", compat_milliTimestamp());
        record.updated_at = (try getIntProp(store, node_id, "updated_at", record.created_at));
        record.hash_algorithm_len = copyIntoField(&record.hash_algorithm, (try getStringProp(store, node_id, "hash_algorithm", "")));
        record.is_default_user = (try getBoolProp(store, node_id, "is_default_user", false));
        record.password_reset_required = (try getBoolProp(store, node_id, "password_reset_required", false));
        record.auth_version = @intCast(@max(1, (try getIntProp(store, node_id, "auth_version", 1))));
        record.attributes_json_len = copyIntoField(&record.attributes_json, (try getStringProp(store, node_id, "attributes_json", "")));
        record.password_changed_at = (try getIntProp(store, node_id, "password_changed_at", 0));
        return record;
    }

    // -----------------------------------------------------------------------
    // GAP-0061: engine-direct (slot-space) security-graph :User reads.
    //
    // The in-memory GraphStore hydration of `__geode_security` can QUARANTINE
    // the whole graph on a single unreadable node/edge blob: the streaming
    // slab reader raises `error.DataCorruption`, `loadOneGraphFromAdapterFull`
    // catches it and marks the graph done+failed. After that,
    // `store.getNodesByLabel(__geode_security, ...)` returns null even though
    // the storage ENGINE still holds intact, individually-readable :User
    // records. This locked admins out of a crash-reopened database: the server
    // login resolver (`findUserByUsernameInGraph`) returned null → every query
    // failed with "Authentication failed", while the admin-bootstrap guard
    // CORRECTLY refused to re-seed (the engine confirmed the persisted
    // credential still exists) — so the persisted credential could never load.
    //
    // These helpers read the label slots + node properties straight from the
    // storage engine (the EXACT reads the bootstrap guard's
    // `countCredentialBearingPersistedUsers` already proves succeed
    // post-crash), entirely independent of the GraphStore in-memory hydration
    // and IdMap. The static `*InGraph` lookups below fall back to them whenever
    // the in-memory path yields no match, so the persisted admin credential
    // always LOADS — even when hydration is degraded. This does NOT weaken the
    // persisted-credential-wins policy; it makes that credential reliably
    // loadable after a crash. `adapter` is passed as `anytype` (the same
    // pattern `auth_graph_manager.countCredentialBearingPersistedUsers` uses)
    // to avoid a circular `graph_storage` import in this module.
    // -----------------------------------------------------------------------

    fn edGetInt(allocator: Allocator, adapter: anytype, slot: u64, key: []const u8, default: i64) i64 {
        const maybe = adapter.getNodeProperty(SECURITY_GRAPH_NAME, slot, key, allocator) catch return default;
        const v = maybe orelse return default;
        switch (v) {
            .int => |i| return i,
            .string => |s| {
                allocator.free(s);
                return default;
            },
            .ext => |e| {
                allocator.free(e.data);
                return default;
            },
            else => return default,
        }
    }

    fn edGetBool(allocator: Allocator, adapter: anytype, slot: u64, key: []const u8, default: bool) bool {
        const maybe = adapter.getNodeProperty(SECURITY_GRAPH_NAME, slot, key, allocator) catch return default;
        const v = maybe orelse return default;
        switch (v) {
            .bool => |b| return b,
            .string => |s| {
                allocator.free(s);
                return default;
            },
            .ext => |e| {
                allocator.free(e.data);
                return default;
            },
            else => return default,
        }
    }

    /// Copy an engine string property into the fixed `dest` field, freeing the
    /// transient engine-owned string. Returns bytes written (0 when absent or
    /// not a string), leaving `dest` zeroed via `copyIntoField(dest, "")`.
    fn edCopyStr(allocator: Allocator, adapter: anytype, slot: u64, key: []const u8, dest: []u8) u16 {
        const maybe = adapter.getNodeProperty(SECURITY_GRAPH_NAME, slot, key, allocator) catch return copyIntoField(dest, "");
        const v = maybe orelse return copyIntoField(dest, "");
        switch (v) {
            .string => |s| {
                defer allocator.free(s);
                return copyIntoField(dest, s);
            },
            .ext => |e| {
                allocator.free(e.data);
                return copyIntoField(dest, "");
            },
            else => return copyIntoField(dest, ""),
        }
    }

    /// Rebuild one :User record from the engine by slot id (mirrors
    /// `loadUserRecordFromNode`, but reads engine-direct via the adapter rather
    /// than the in-memory GraphStore). Returns null when the slot carries no
    /// valid `id` property.
    fn loadUserRecordEngineDirect(allocator: Allocator, adapter: anytype, slot: u64) ?UserRecord {
        const id_val = edGetInt(allocator, adapter, slot, "id", -1);
        if (id_val < 0) return null;
        const user_id: u64 = @intCast(id_val);

        var record = blankUserRecord(user_id);
        record.username_len = edCopyStr(allocator, adapter, slot, "username", &record.username);
        record.email_len = edCopyStr(allocator, adapter, slot, "email", &record.email);
        record.password_hash_len = edCopyStr(allocator, adapter, slot, "password_hash", &record.password_hash);
        _ = edCopyStr(allocator, adapter, slot, "salt", &record.salt);
        record.is_active = edGetBool(allocator, adapter, slot, "is_active", true);
        record.is_superuser = edGetBool(allocator, adapter, slot, "is_superuser", false);
        record.mfa_enabled = edGetBool(allocator, adapter, slot, "mfa_enabled", false);
        record.mfa_secret_len = edCopyStr(allocator, adapter, slot, "mfa_secret", &record.mfa_secret);
        // SONNY-2757 (P29): out of range, the record is tampered: not loaded.
        record.failed_login_attempts = storedInt(u16, edGetInt(allocator, adapter, slot, "failed_login_attempts", 0), "failed_login_attempts", user_id) orelse return null;
        record.lockout_until = edGetInt(allocator, adapter, slot, "lockout_until", 0);
        record.last_login = edGetInt(allocator, adapter, slot, "last_login", 0);
        record.created_at = edGetInt(allocator, adapter, slot, "created_at", compat_milliTimestamp());
        record.updated_at = edGetInt(allocator, adapter, slot, "updated_at", record.created_at);
        record.hash_algorithm_len = edCopyStr(allocator, adapter, slot, "hash_algorithm", &record.hash_algorithm);
        record.is_default_user = edGetBool(allocator, adapter, slot, "is_default_user", false);
        record.password_reset_required = edGetBool(allocator, adapter, slot, "password_reset_required", false);
        record.auth_version = @intCast(@max(1, edGetInt(allocator, adapter, slot, "auth_version", 1)));
        record.attributes_json_len = edCopyStr(allocator, adapter, slot, "attributes_json", &record.attributes_json);
        record.password_changed_at = edGetInt(allocator, adapter, slot, "password_changed_at", 0);
        return record;
    }

    /// GAP-0061 fallback: engine-direct scan for a user by username, used when
    /// the in-memory security-graph hydration is quarantined/empty.
    ///
    /// ENG-3954: reports `error.SecurityStoreUnavailable` when the engine could
    /// not be scanned at all (no adapter, or the scan failed) so the auth path
    /// can tell that apart from a complete scan that found no match.
    fn findUserByUsernameEngineDirect(allocator: Allocator, username: []const u8) !?UserRecord {
        const adapter = graph_store.getGlobalAdapter() orelse return SecurityStoreUnavailable;
        const slots = adapter.getNodesByLabel(SECURITY_GRAPH_NAME, USER_LABEL, allocator) catch return SecurityStoreUnavailable;
        defer allocator.free(slots);
        for (slots) |slot| {
            const record = loadUserRecordEngineDirect(allocator, adapter, slot) orelse continue;
            if (std.mem.eql(u8, record.getUsername(), username)) return record;
        }
        return null;
    }

    /// GAP-0061 fallback: engine-direct list of every persisted :User record.
    fn listUsersEngineDirect(allocator: Allocator) ![]UserRecord {
        const adapter = graph_store.getGlobalAdapter() orelse return allocator.alloc(UserRecord, 0);
        const slots = adapter.getNodesByLabel(SECURITY_GRAPH_NAME, USER_LABEL, allocator) catch return allocator.alloc(UserRecord, 0);
        defer allocator.free(slots);
        var records = std.ArrayList(UserRecord).empty;
        defer records.deinit(allocator);
        for (slots) |slot| {
            const record = loadUserRecordEngineDirect(allocator, adapter, slot) orelse continue;
            try records.append(allocator, record);
        }
        return records.toOwnedSlice(allocator);
    }

    pub fn hasUserRecordsInGraph(store: *graph_store.GraphStore) bool {
        if (store.getNodesByLabel(SECURITY_GRAPH_NAME, USER_LABEL)) |nodes| {
            if (nodes.len > 0) return true;
        }
        // GAP-0061: the in-memory hydration may be quarantined (getNodesByLabel
        // returns null even though the engine holds records). Ask the engine.
        if (graph_store.getGlobalAdapter()) |adapter| {
            const n = adapter.countNodesByLabel(SECURITY_GRAPH_NAME, USER_LABEL) catch return false;
            return n > 0;
        }
        return false;
    }

    /// ENG-3954 / #874: the security store could not be consulted at all, so
    /// "no such user" is not a supportable answer. Callers on the auth path
    /// must surface this as "unavailable" rather than laundering it into a
    /// credential rejection that arms the per-IP brute-force lockout.
    pub const SecurityStoreUnavailable = error.SecurityStoreUnavailable;

    /// Locate a persisted `:User` record, distinguishing "definitively absent"
    /// (null) from "the store could not answer" (`error.SecurityStoreUnavailable`).
    ///
    /// Absent means the engine-direct scan RAN to completion and the username was
    /// not in it. Unavailable means it could not run at all: the engine adapter is
    /// absent or the slot scan failed.
    ///
    /// ENG-3954: an in-memory HIT still resolves without the engine (GAP-0061's
    /// healthy path), but a MISS on the in-memory postings is NOT evidence of
    /// absence. The posting is set by mere presence of a `__geode_security:User`
    /// label entry — true for an empty posting, for one whose node bodies are
    /// unreadable (`loadUserRecordFromNode ... orelse continue`), and for a
    /// partially-hydrated posting that is simply missing this principal. Those are
    /// exactly the degraded states the engine-direct fallback was added for, so
    /// letting the posting vouch for "no such user" is circular: it trusts the
    /// path we already decided not to trust, and the resulting `null` becomes
    /// `error.Unauthenticated` upstream, which the per-IP limiter COUNTS.
    /// CANARY: REQ=REQ-SEC-AUTH-UNAVAILABLE-002; FEATURE="AuthOutcomeClassification"; ASPECT=StorageLookup; STATUS=TESTED; TEST=tests/test_auth_unavailable_classification.zig; OWNER=security; UPDATED=2026-08-29
    pub fn findUserByUsernameInGraphChecked(store: *graph_store.GraphStore, username: []const u8) !?UserRecord {
        // SONNY-6594 (5): a body that cannot be read is not "no such user":
        // the engine-direct fallback below may still find the user; if it
        // does not, the read's error is the answer.
        var read_error: ?anyerror = null;
        if (store.getNodesByLabel(SECURITY_GRAPH_NAME, USER_LABEL)) |nodes| {
            for (nodes) |node_id| {
                const record = (loadUserRecordFromNode(store, node_id) catch |err| {
                    read_error = err;
                    continue;
                }) orelse continue;
                if (std.mem.eql(u8, record.getUsername(), username)) {
                    return record;
                }
            }
        }
        // GAP-0061: engine-direct fallback when the in-memory path had no match
        // (quarantined hydration, or an unreadable resident node body). Without
        // this the persisted admin credential is unloadable after a crash and
        // every query returns "Authentication failed". Its
        // `error.SecurityStoreUnavailable` propagates: with no trustworthy
        // enumeration, "no such user" is not a supportable answer. The verdict is
        // identical for every unresolvable principal, so this adds no
        // username-enumeration oracle (#829).
        if (try findUserByUsernameEngineDirect(store.allocator, username)) |record| return record;
        if (read_error) |err| return err;
        return null;
    }

    /// Legacy option-returning lookup, kept for the non-auth callers (bootstrap,
    /// password-reset tooling, durability tests) that only care about presence.
    /// Auth-path callers must use `findUserByUsernameInGraphChecked` instead:
    /// this one still collapses "could not answer" into "no such user".
    pub fn findUserByUsernameInGraph(store: *graph_store.GraphStore, username: []const u8) ?UserRecord {
        return findUserByUsernameInGraphChecked(store, username) catch null;
    }

    pub fn listUsersFromGraph(allocator: Allocator, store: *graph_store.GraphStore) ![]UserRecord {
        if (store.getNodesByLabel(SECURITY_GRAPH_NAME, USER_LABEL)) |nodes| {
            if (nodes.len > 0) {
                var records = std.ArrayList(UserRecord).empty;
                defer records.deinit(allocator);
                for (nodes) |node_id| {
                    const record = (try loadUserRecordFromNode(store, node_id)) orelse continue;
                    try records.append(allocator, record);
                }
                return records.toOwnedSlice(allocator);
            }
        }
        // GAP-0061: engine-direct fallback (quarantined/empty in-memory path).
        return listUsersEngineDirect(allocator);
    }

    pub fn findUserAuthVersionByUsernameInGraph(store: *graph_store.GraphStore, username: []const u8) ?u64 {
        const record = findUserByUsernameInGraph(store, username) orelse return null;
        return @max(@as(u64, 1), record.auth_version);
    }

    // SONNY-6567 (2): the security-graph loaders and listings below read
    // each record's body with the CHECKED getter: a body that cannot be read
    // fails the load / listing, instead of the record being skipped as if
    // absent (a role, permission, policy or grant silently missing).
    fn loadRolesFromGraph(self: *Self) !void {
        const nodes_opt = self.store.getNodesByLabel(SECURITY_GRAPH_NAME, ROLE_LABEL);
        if (nodes_opt == null) return;

        for (nodes_opt.?) |node_id| {
            // Gap 0034 discipline (see loadUserRecordFromNode): hydrate-on-miss
            // so a snapshot-served/evicted body still resolves from the engine.
            const node = (try self.store.getNodePtrHydratedChecked(node_id)) orelse continue;
            if (!std.mem.eql(u8, node.graph_name, SECURITY_GRAPH_NAME)) continue;

            const id_val = (try getIntProp(self.store, node_id, "id", -1));
            if (id_val < 0) continue;
            const role_id: u64 = @intCast(id_val);

            var record = blankRoleRecord(role_id);
            record.name_len = copyIntoField(&record.name, (try getStringProp(self.store, node_id, "name", "")));
            record.description_len = copyIntoField(&record.description, (try getStringProp(self.store, node_id, "description", "")));
            record.parent_role = @intCast(@max(0, (try getIntProp(self.store, node_id, "parent_role", 0))));
            // SONNY-2757 (P29): out of range, the record is tampered: not loaded.
            record.priority = storedInt(u32, (try getIntProp(self.store, node_id, "priority", 0)), "priority", role_id) orelse continue;
            record.is_system = (try getBoolProp(self.store, node_id, "is_system", false));
            record.created_at = try getIntProp(self.store, node_id, "created_at", compat_milliTimestamp());
            record.updated_at = (try getIntProp(self.store, node_id, "updated_at", record.created_at));

            try self.role_cache.put(role_id, record);
            try self.role_nodes.put(role_id, node_id);
        }
    }

    fn loadPermissionsFromGraph(self: *Self) !void {
        const nodes_opt = self.store.getNodesByLabel(SECURITY_GRAPH_NAME, PERMISSION_LABEL);
        if (nodes_opt == null) return;

        for (nodes_opt.?) |node_id| {
            // Gap 0034 discipline (see loadUserRecordFromNode): hydrate-on-miss
            // so a snapshot-served/evicted body still resolves from the engine.
            const node = (try self.store.getNodePtrHydratedChecked(node_id)) orelse continue;
            if (!std.mem.eql(u8, node.graph_name, SECURITY_GRAPH_NAME)) continue;

            const id_val = (try getIntProp(self.store, node_id, "id", -1));
            if (id_val < 0) continue;
            const perm_id: u64 = @intCast(id_val);

            var record = blankPermissionRecord(perm_id);
            record.name_len = copyIntoField(&record.name, (try getStringProp(self.store, node_id, "name", "")));
            record.resource_len = copyIntoField(&record.resource, (try getStringProp(self.store, node_id, "resource", "")));
            // SONNY-2757 (P29): out of range, the record is tampered: not loaded.
            record.action = storedInt(u8, (try getIntProp(self.store, node_id, "action", 0)), "action", perm_id) orelse continue;
            record.conditions_len = copyIntoField(&record.conditions, (try getStringProp(self.store, node_id, "conditions", "")));
            record.created_at = try getIntProp(self.store, node_id, "created_at", compat_milliTimestamp());

            try self.permission_cache.put(perm_id, record);
            try self.permission_nodes.put(perm_id, node_id);
        }
    }

    fn loadPoliciesFromGraph(self: *Self) !void {
        const nodes_opt = self.store.getNodesByLabel(SECURITY_GRAPH_NAME, POLICY_LABEL);
        if (nodes_opt == null) return;

        for (nodes_opt.?) |node_id| {
            // Gap 0034 discipline (see loadUserRecordFromNode): hydrate-on-miss
            // so a snapshot-served/evicted body still resolves from the engine.
            const node = (try self.store.getNodePtrHydratedChecked(node_id)) orelse continue;
            if (!std.mem.eql(u8, node.graph_name, SECURITY_GRAPH_NAME)) continue;

            const id_val = (try getIntProp(self.store, node_id, "id", -1));
            const policy_id: u64 = @intCast(@max(id_val, 0));

            var record = blankPolicyRecord(policy_id);
            const stored_name = (try getStringProp(self.store, node_id, "name", ""));
            const stored_graph = (try getStringProp(self.store, node_id, "graph", ""));
            const stored_using = (try getStringProp(self.store, node_id, "using_clause", ""));
            const stored_check = (try getStringProp(self.store, node_id, "check_clause", ""));
            record.name_len = copyIntoField(&record.name, stored_name);
            record.description_len = copyIntoField(&record.description, (try getStringProp(self.store, node_id, "description", "")));
            record.graph_len = copyIntoField(&record.graph, stored_graph);
            const stored_table = (try getStringProp(self.store, node_id, "table", ""));
            record.table_len = copyIntoField(&record.table, stored_table);
            // SONNY-2757 (P29): an operation or audit level out of range makes
            // the record malformed (below): it loads nowhere, and its HMAC no
            // longer verifies. It used to abort a safe build here, at
            // startup, before the chain was checked.
            const stored_operation = storedInt(u8, (try getIntProp(self.store, node_id, "operation", 0)), "operation", policy_id);
            record.operation = stored_operation orelse 0;
            record.permissive = (try getBoolProp(self.store, node_id, "permissive", false));
            record.enabled = (try getBoolProp(self.store, node_id, "enabled", true));
            // SONNY-2750: the kind, decoded strictly, and whether a property
            // the policy needs is missing: its default must not stand in for
            // it (an absent `enabled` read as true, an absent USING text as
            // "true").
            record.kind = PolicyKind.fromProperty((try self.store.getNodePropertyOrError(node_id, "kind")));
            if (record.kind == .legacy) record.legacy_shape = (try legacyPolicyShape(self.store, node_id));
            // CANARY: REQ=REQ-SONNY-2731-POLICY-TEXT-LIMITS; FEATURE="GPS Policy Persistence"; ASPECT=OverlongStoredPolicy; STATUS=TESTED; TEST=tests/test_gps_policy_persistence.zig; OWNER=security; UPDATED=2026-09-25
            // SONNY-2731: a stored name, graph or clause longer than its field
            // (persistPolicy never writes one; an older or foreign writer
            // could) used to be cut to fit, and the cut policy text compiled
            // at startup as a different policy. Such a policy is now loaded
            // with a USING text that never compiles, so the catalog keeps it
            // fail-closed (it grants nothing, and lists as invalid).
            const overlong = stored_name.len > record.name.len or stored_graph.len > record.graph.len or
                stored_using.len > record.using_clause.len or stored_check.len > record.check_clause.len;
            if (overlong) {
                log.warn("stored policy has a field longer than its record; loaded fail-closed", &.{
                    Attr.uint("policy_id", policy_id),
                    Attr.uint("using_len", @intCast(stored_using.len)),
                });
                record.using_clause_len = copyIntoField(&record.using_clause, overlong_policy_text);
                record.check_clause_len = 0;
            } else {
                record.using_clause_len = copyIntoField(&record.using_clause, stored_using);
                record.check_clause_len = copyIntoField(&record.check_clause, stored_check);
            }
            const stored_audit_level = storedInt(u8, (try getIntProp(self.store, node_id, "audit_level", 0)), "audit_level", policy_id);
            record.audit_level = stored_audit_level orelse 0;
            const defect = try self.policyDefect(node_id, &record, .{
                .id = id_val,
                .operation_ok = stored_operation != null,
                .audit_level_ok = stored_audit_level != null,
                .name_len = stored_name.len,
                .graph_len = stored_graph.len,
                .table_len = stored_table.len,
                .using_len = stored_using.len,
                .check_len = stored_check.len,
            });
            record.malformed = defect != null;
            record.created_at = try getIntProp(self.store, node_id, "created_at", compat_milliTimestamp());
            record.updated_at = (try getIntProp(self.store, node_id, "updated_at", record.created_at));
            record.created_by = @intCast(@max(0, (try getIntProp(self.store, node_id, "created_by", 0))));

            // A record with no id cannot be kept by one.
            if (id_val < 0) {
                if (defect) |reason| try self.refusePolicy(node_id, null, &record, reason);
                continue;
            }
            // Two records with one id: the later one is kept (and hashed), as
            // before; the earlier one used to be lost without a word.
            if (self.policy_nodes.get(policy_id)) |earlier| {
                const lost = self.policy_cache.get(policy_id).?;
                if (lost.malformed) {
                    for (self.refused_policies.items) |*r| {
                        if (r.node_id == earlier) r.cached_id = null;
                    }
                } else if (lost.effectiveKind() != .rls) {
                    try self.refusePolicy(earlier, null, &lost, "another stored record has the same 'id'");
                }
            }
            try self.policy_cache.put(policy_id, record);
            try self.policy_nodes.put(policy_id, node_id);
            if (defect) |reason| try self.refusePolicy(node_id, policy_id, &record, reason);
        }
        try self.refuseConflictingNames();
        try self.nameRefusedPolicies();
    }

    /// What `policyDefect` reads besides the record: the stored values the
    /// record's fields may have cut or replaced.
    const StoredPolicyShape = struct {
        id: i64,
        operation_ok: bool,
        audit_level_ok: bool,
        name_len: usize,
        graph_len: usize,
        table_len: usize,
        using_len: usize,
        check_len: usize,
    };

    fn defective(comptime key: []const u8) []const u8 {
        return "the stored record's '" ++ key ++ "' is missing or has the wrong type";
    }

    fn overlongField(comptime key: []const u8) []const u8 {
        return "the stored record's '" ++ key ++ "' is longer than a policy record holds";
    }

    /// Why no loader may use the record at `node_id`, or null when it is
    /// sound. The geode-auth CLI's RLS records are used by no loader and have
    /// no defect. A GPS policy whose USING text alone is too long is kept
    /// with a text that never compiles (`overlong_policy_text`).
    fn policyDefect(self: *Self, node_id: u64, record: *const PolicyRecord, stored: StoredPolicyShape) !?[]const u8 {
        const kind = record.effectiveKind();
        if (kind == .rls) return null;
        const store = self.store;
        if (!(try hasProp(store, node_id, "graph", .String))) return defective("graph");
        if (stored.graph_len == 0) return "the stored record's 'graph' is empty";
        if (stored.graph_len > record.graph.len) return overlongField("graph");
        if (record.kind == .invalid) return "the stored record's 'kind' is not one this version knows";
        if (kind == .invalid) return "the stored record has no 'kind', and what it has does not show which writer stored it";
        if (stored.id < 0) return "the stored record's 'id' is missing or is not a valid id";
        if (!(try hasProp(store, node_id, "name", .String))) return defective("name");
        if (stored.name_len > record.name.len) return overlongField("name");
        if (!(try hasProp(store, node_id, "operation", .Int))) return defective("operation");
        if (!stored.operation_ok) return "the stored record's 'operation' is out of range";
        if (!(try hasProp(store, node_id, "permissive", .Bool))) return defective("permissive");
        if (!(try hasProp(store, node_id, "enabled", .Bool))) return defective("enabled");
        if (!stored.audit_level_ok) return "the stored record's 'audit_level' is out of range";
        switch (record.kind) {
            // Since SONNY-2750 a GPS record stores its USING text even when
            // it is "true"; a legacy one omitted it for "true".
            .gps => if (!(try hasProp(store, node_id, "using_clause", .String))) return defective("using_clause"),
            .rls_deny, .rls_attribute => {
                if (stored.table_len == 0) return defective("table");
                if (stored.table_len > record.table.len) return overlongField("table");
                if (stored.using_len > record.using_clause.len) return overlongField("using_clause");
                if (stored.check_len > record.check_clause.len) return overlongField("check_clause");
                // A label deny without a user is for every user.
                if (record.kind == .rls_attribute) {
                    if (stored.using_len == 0) return defective("using_clause");
                    if (stored.check_len == 0) return defective("check_clause");
                }
            },
            .legacy, .rls, .invalid => {},
        }
        return null;
    }

    fn refusePolicy(self: *Self, node_id: u64, cached_id: ?u64, record: *const PolicyRecord, reason: []const u8) !void {
        const graph_known = record.graph_len > 0 and
            (try hasProp(self.store, node_id, "graph", .String)) and
            (try getStringProp(self.store, node_id, "graph", "")).len <= record.graph.len;
        const name_known = record.kind != .rls_deny and record.kind != .rls_attribute and record.name_len > 0 and
            (try getStringProp(self.store, node_id, "name", "")).len <= record.name.len;
        const name = try self.allocator.dupe(u8, if (name_known) record.getName() else "");
        errdefer self.allocator.free(name);
        const graph = try self.allocator.dupe(u8, if (graph_known) record.getGraph() else "*");
        errdefer self.allocator.free(graph);
        try self.refused_policies.append(self.allocator, .{
            .node_id = node_id,
            .cached_id = cached_id,
            .name = name,
            .graph = graph,
            // Absent or mistyped reads as true.
            .enabled = record.enabled,
            .reason = reason,
        });
    }

    fn isSoundGpsPolicy(record: *const PolicyRecord) bool {
        return !record.malformed and record.effectiveKind() == .gps;
    }

    /// Stores from before policy names were unique can hold several records
    /// of one name. Equal ones are one policy. Of different ones only one can
    /// be loaded under the name: the one with the lowest id. The others are
    /// refused, not dropped without a word.
    fn refuseConflictingNames(self: *Self) !void {
        var it = self.policy_cache.valueIterator();
        while (it.next()) |record| {
            if (!isSoundGpsPolicy(record)) continue;
            var others = self.policy_cache.valueIterator();
            const conflicts = while (others.next()) |other| {
                if (other.id < record.id and isSoundGpsPolicy(other) and
                    std.mem.eql(u8, other.getName(), record.getName()) and !samePolicy(other, record)) break true;
            } else false;
            if (!conflicts) continue;
            try self.refusePolicy(self.policy_nodes.get(record.id).?, record.id, record, "another stored policy has the same 'name' and says something else");
            record.malformed = true;
        }
    }

    fn samePolicy(a: *const PolicyRecord, b: *const PolicyRecord) bool {
        return a.operation == b.operation and a.permissive == b.permissive and a.enabled == b.enabled and
            std.mem.eql(u8, a.getGraph(), b.getGraph()) and
            std.mem.eql(u8, a.getUsingClause() orelse "true", b.getUsingClause() orelse "true");
    }

    /// Give each refused record a name of its own, one no usable policy has.
    fn nameRefusedPolicies(self: *Self) !void {
        for (self.refused_policies.items, 0..) |*refused, i| {
            if (refused.name.len > 0 and !self.policyNameTaken(refused.name, i)) continue;
            var name = try std.fmt.allocPrint(self.allocator, "policy_record_{d}", .{refused.node_id});
            errdefer self.allocator.free(name);
            while (self.policyNameTaken(name, i)) {
                const longer = try std.fmt.allocPrint(self.allocator, "{s}_", .{name});
                self.allocator.free(name);
                name = longer;
            }
            self.allocator.free(refused.name);
            refused.name = name;
        }
    }

    fn policyNameTaken(self: *Self, name: []const u8, refused_before: usize) bool {
        var it = self.policy_cache.valueIterator();
        while (it.next()) |record| {
            if (isSoundGpsPolicy(record) and std.mem.eql(u8, record.getName(), name)) return true;
        }
        for (self.refused_policies.items[0..refused_before]) |r| {
            if (std.mem.eql(u8, r.name, name)) return true;
        }
        return false;
    }

    /// Refuse the usable record `policy_id` after it was loaded: it could not
    /// be put in force.
    pub fn refuseLoadedPolicy(self: *Self, policy_id: u64, reason: []const u8) !RefusedPolicy {
        const record = self.policy_cache.getPtr(policy_id) orelse return error.PolicyNotFound;
        const node_id = self.policy_nodes.get(policy_id) orelse return error.PolicyNotFound;
        try self.refusePolicy(node_id, policy_id, record, reason);
        record.malformed = true;
        try self.nameRefusedPolicies();
        return self.refused_policies.items[self.refused_policies.items.len - 1];
    }

    pub fn findRefusedPolicy(self: *Self, name: []const u8) ?RefusedPolicy {
        for (self.refused_policies.items) |r| {
            if (std.mem.eql(u8, r.name, name)) return r;
        }
        return null;
    }

    /// Delete a refused record: its node, and what is cached of it.
    pub fn removeRefusedPolicy(self: *Self, node_id: u64) !void {
        for (self.refused_policies.items, 0..) |r, i| {
            if (r.node_id != node_id) continue;
            if (r.cached_id) |id| try self.removePolicy(id) else try self.deleteNodeChecked(node_id);
            self.refused_policies.orderedRemove(i).deinit(self.allocator);
            return;
        }
        return error.PolicyNotFound;
    }

    /// The id of a per-graph grant: a 64-bit hash of who, which graph and
    /// which action. The auth graph manager keys `graph_grant_nodes` and each
    /// grant's HMAC by it.
    pub fn graphGrantId(user_id: u64, graph_name: []const u8, action: u8) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&user_id));
        h.update(graph_name);
        h.update(&[_]u8{action});
        return h.final();
    }

    /// The id of the grant stored at `node_id`, derived from its fields, or
    /// null when they are missing or out of range.
    ///
    /// The id is a 64-bit hash, so about half of all grants have one above
    /// `maxInt(i64)`. It was written through `safeI64`, which clamped those to
    /// `maxInt(i64)`, and read back from that property. A revoke then removed
    /// the wrong `graph_grant_nodes` key and left the deleted node in the map,
    /// so resealing the chain failed with NodeNotFound (SQLSTATE 58030). At
    /// startup every clamped grant collapsed onto one key, and its HMAC (sealed
    /// under the real id) failed to verify. Deriving the id from the fields the
    /// HMAC already covers gives the real id for new and existing records.
    fn graphGrantIdFromNode(store: *graph_store.GraphStore, node_id: u64) !?u64 {
        const uid_val = (try getIntProp(store, node_id, "user_id", -1));
        if (uid_val < 0) return null;
        const action_val = (try getIntProp(store, node_id, "action", -1));
        if (action_val < 0 or action_val > std.math.maxInt(u8)) return null;
        const graph = (try getStringProp(store, node_id, "graph_name", ""));
        return graphGrantId(@intCast(uid_val), graph, @intCast(action_val));
    }

    fn loadGraphGrantsFromGraph(self: *Self) !void {
        const nodes_opt = self.store.getNodesByLabel(SECURITY_GRAPH_NAME, GRAPH_GRANT_LABEL);
        if (nodes_opt == null) return;

        for (nodes_opt.?) |node_id| {
            // Gap 0034 discipline (see loadUserRecordFromNode): hydrate-on-miss
            // so a snapshot-served/evicted body still resolves from the engine.
            const node = (try self.store.getNodePtrHydratedChecked(node_id)) orelse continue;
            if (!std.mem.eql(u8, node.graph_name, SECURITY_GRAPH_NAME)) continue;

            // A record whose fields do not give an id (tampered: SONNY-2757) is
            // still mapped, under its stored id, so the chain verification
            // sees it and its HMAC fails rather than the record being skipped.
            const grant_id = (try graphGrantIdFromNode(self.store, node_id)) orelse
                @as(u64, @bitCast((try getIntProp(self.store, node_id, "id", -1))));

            try self.graph_grant_nodes.put(grant_id, node_id);
        }
    }

    // GraphGrant operations
    pub fn persistGraphGrant(self: *Self, grant_id: u64, user_id: u64, graph_name: []const u8, action: u8) !void {
        if (graph_name.len > 127) {
            return error.FieldTooLong;
        }

        var record = blankGraphGrantRecord(grant_id);
        record.user_id = user_id;
        record.graph_name_len = copyIntoField(&record.graph_name, graph_name);
        record.action = action;
        record.granted_at = compat_timestamp();
        record.granted_by = 0;

        try self.upsertGraphGrantNode(record);
    }

    pub fn revokeGraphGrant(self: *Self, user_id: u64, graph_name: []const u8, action: u8) !bool {
        // Scan graph_grant_nodes to find the matching node by user_id, graph_name, action
        const nodes_opt = self.store.getNodesByLabel(SECURITY_GRAPH_NAME, GRAPH_GRANT_LABEL);
        if (nodes_opt == null) return false;

        for (nodes_opt.?) |node_id| {
            // Gap 0034 discipline (see loadUserRecordFromNode): hydrate-on-miss
            // so a snapshot-served/evicted body still resolves from the engine.
            const node = (try self.store.getNodePtrHydratedChecked(node_id)) orelse continue;
            if (!std.mem.eql(u8, node.graph_name, SECURITY_GRAPH_NAME)) continue;

            const grant_id = (try graphGrantIdFromNode(self.store, node_id)) orelse continue;

            const uid_val = (try getIntProp(self.store, node_id, "user_id", -1));
            if (uid_val < 0) continue;
            const stored_user_id: u64 = @intCast(uid_val);
            if (stored_user_id != user_id) continue;

            // SONNY-2757 (P29): an action out of range matches nothing.
            const stored_action = storedInt(u8, (try getIntProp(self.store, node_id, "action", -1)), "action", grant_id) orelse continue;
            if (stored_action != action) continue;

            const stored_graph = (try getStringProp(self.store, node_id, "graph_name", ""));
            if (!std.mem.eql(u8, stored_graph, graph_name)) continue;

            // Found the matching grant. SONNY-1333: the node goes first, and
            // the map entry only once it is gone, so a failed delete leaves
            // the grant stored and a retry finds it.
            try self.deleteNodeChecked(node_id);
            _ = self.graph_grant_nodes.remove(grant_id);
            return true;
        }
        return false;
    }

    // CANARY: REQ=REQ-SONNY-6359-GRANT-READERS-LOCKED; FEATURE="GQL Auth DDL Persistence"; ASPECT=HasGraphGrantLocked; STATUS=TESTED; TEST=tests/test_sonny6359_auth_residuals.zig; OWNER=security; UPDATED=2026-11-12
    /// SONNY-1333: is the grant (user_id, graph_name, action) stored?
    /// SONNY-6359: under `auth_ddl_lock` (re-entrant: the GRANT / REVOKE
    /// write-throughs call it holding the lock), under which GRANT / REVOKE
    /// change `graph_grant_nodes`; it read the map unlocked.
    pub fn hasGraphGrant(self: *Self, user_id: u64, graph_name: []const u8, action: u8) bool {
        const ddl_guard = @import("geode").security.auth_ddl_lock.acquire();
        defer ddl_guard.release();
        return self.graph_grant_nodes.contains(graphGrantId(user_id, graph_name, action));
    }

    // CANARY: REQ=REQ-SONNY-1333-GRANT-PERSIST-FAIL-CLOSED; FEATURE="GQL Auth DDL Persistence"; ASPECT=DiscardGraphGrant; STATUS=TESTED; TEST=tests/test_sonny1333_grant_persist_show_grants.zig; OWNER=security; UPDATED=2026-11-11
    /// SONNY-1333: take out the record of a grant a failed GRANT stored, found
    /// by its id, so a record whose fields were only partly written goes too.
    pub fn discardGraphGrant(self: *Self, user_id: u64, graph_name: []const u8, action: u8) !void {
        const grant_id = graphGrantId(user_id, graph_name, action);
        const node_id = self.graph_grant_nodes.get(grant_id) orelse return;
        try self.deleteNodeChecked(node_id);
        _ = self.graph_grant_nodes.remove(grant_id);
    }

    /// SONNY-1333: delete a record's node and confirm it is gone.
    /// `GraphStore.deleteNode` reports nothing: when it fails part way (an
    /// allocation, the storage adapter) the node stays, and a revoked grant
    /// would be loaded again at the next start. SONNY-6293: every record
    /// removal (policy, role, user, permission) goes through it.
    fn deleteNodeChecked(self: *Self, node_id: u64) !void {
        if (!takeDeleteFault()) self.store.deleteNode(node_id);
        if (try self.store.nodeExistsForUndo(node_id)) return error.SecurityRecordDeleteFailed;
    }

    /// SONNY-6293: a test-only fault hook. While non-zero, each checked
    /// delete (`deleteNodeChecked`, the HAS_ROLE edge delete) consumes one
    /// and skips the graph-store delete, as a delete that failed part way
    /// leaves the node or edge, so the existence check that follows fails
    /// it. Production code never sets it.
    pub var fail_deletes_for_testing: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

    fn takeDeleteFault() bool {
        var n = fail_deletes_for_testing.load(.acquire);
        while (n > 0) {
            n = fail_deletes_for_testing.cmpxchgWeak(n, n - 1, .acq_rel, .acquire) orelse return true;
        }
        return false;
    }

    pub fn listGraphGrants(self: *Self, allocator: Allocator) ![]GraphGrantRecord {
        const nodes_opt = self.store.getNodesByLabel(SECURITY_GRAPH_NAME, GRAPH_GRANT_LABEL);
        if (nodes_opt == null or nodes_opt.?.len == 0) {
            return allocator.alloc(GraphGrantRecord, 0);
        }

        var records = std.ArrayList(GraphGrantRecord).empty;
        defer records.deinit(allocator);

        for (nodes_opt.?) |node_id| {
            // Gap 0034 discipline (see loadUserRecordFromNode): hydrate-on-miss
            // so a snapshot-served/evicted body still resolves from the engine.
            const node = (try self.store.getNodePtrHydratedChecked(node_id)) orelse continue;
            if (!std.mem.eql(u8, node.graph_name, SECURITY_GRAPH_NAME)) continue;

            const grant_id = (try graphGrantIdFromNode(self.store, node_id)) orelse continue;

            var record = blankGraphGrantRecord(grant_id);
            const uid_val = (try getIntProp(self.store, node_id, "user_id", 0));
            record.user_id = if (uid_val >= 0) @intCast(uid_val) else 0;
            record.graph_name_len = copyIntoField(&record.graph_name, (try getStringProp(self.store, node_id, "graph_name", "")));
            // SONNY-2757 (P29): out of range, the record is tampered: not listed.
            record.action = storedInt(u8, (try getIntProp(self.store, node_id, "action", 0)), "action", grant_id) orelse continue;
            record.granted_at = try getIntProp(self.store, node_id, "granted_at", compat_timestamp());
            const gb_val = (try getIntProp(self.store, node_id, "granted_by", 0));
            record.granted_by = if (gb_val >= 0) @intCast(gb_val) else 0;

            try records.append(allocator, record);
        }
        return records.toOwnedSlice(allocator);
    }

    // CANARY: REQ=REQ-SONNY-6341-FLE-ROLE-GRANT-STORE; FEATURE="FieldLevelEncryption"; ASPECT=DurableFleRoleGrants; STATUS=TESTED; TEST=tests/test_sonny6341_fle_role_binding.zig; OWNER=security; UPDATED=2026-11-12
    /// SONNY-6341: one FLE role a user may act under. Stored as a
    /// (:FleRoleGrant {id, user_id, role, granted_at}) node in the security
    /// graph, counted in and sealed by the HMAC chain like a GraphGrant.
    pub const FleRoleGrantRecord = struct {
        id: u64,
        user_id: u64,
        role: []const u8, // borrowed from the store
    };

    /// The id of an FLE role grant: a hash of who and which role, so a
    /// repeated grant is the same record.
    pub fn fleRoleGrantId(user_id: u64, role: []const u8) u64 {
        var h = std.hash.Wyhash.init(0x6341);
        h.update(std.mem.asBytes(&user_id));
        h.update(role);
        return h.final();
    }

    fn fleRoleGrantIdFromNode(store: *graph_store.GraphStore, node_id: u64) !?u64 {
        const uid_val = (try getIntProp(store, node_id, "user_id", -1));
        if (uid_val < 0) return null;
        const role = (try getStringProp(store, node_id, "role", ""));
        if (role.len == 0) return null;
        return fleRoleGrantId(@intCast(uid_val), role);
    }

    fn loadFleRoleGrantsFromGraph(self: *Self) !void {
        const nodes_opt = self.store.getNodesByLabel(SECURITY_GRAPH_NAME, FLE_ROLE_GRANT_LABEL);
        if (nodes_opt == null) return;
        for (nodes_opt.?) |node_id| {
            const node = (try self.store.getNodePtrHydratedChecked(node_id)) orelse continue;
            if (!std.mem.eql(u8, node.graph_name, SECURITY_GRAPH_NAME)) continue;
            // As for GraphGrant: a record whose fields give no id is still
            // mapped (under its stored id) so the chain check sees it.
            const grant_id = (try fleRoleGrantIdFromNode(self.store, node_id)) orelse
                @as(u64, @bitCast((try getIntProp(self.store, node_id, "id", -1))));
            try self.fle_role_grant_nodes.put(grant_id, node_id);
        }
    }

    /// Store the grant (idempotent).
    pub fn persistFleRoleGrant(self: *Self, user_id: u64, role: []const u8) !u64 {
        if (role.len == 0 or role.len > 127) return error.FieldTooLong;
        const grant_id = fleRoleGrantId(user_id, role);
        if (self.fle_role_grant_nodes.contains(grant_id)) return grant_id;
        const node_id = try self.createEntityNode(FLE_ROLE_GRANT_LABEL);
        errdefer self.store.deleteNode(node_id);
        try self.store.setNodeProperty(node_id, "id", .{ .Int = @bitCast(grant_id) });
        try self.store.setNodeProperty(node_id, "user_id", .{ .Int = safeI64(user_id) });
        try self.store.setNodeProperty(node_id, "role", .{ .String = role });
        try self.store.setNodeProperty(node_id, "granted_at", .{ .Int = compat_timestamp() });
        try self.fle_role_grant_nodes.put(grant_id, node_id);
        return grant_id;
    }

    /// Remove the grant; false when there was none.
    pub fn revokeFleRoleGrant(self: *Self, user_id: u64, role: []const u8) bool {
        const kv = self.fle_role_grant_nodes.fetchRemove(fleRoleGrantId(user_id, role)) orelse return false;
        self.store.deleteNode(kv.value);
        return true;
    }

    /// Remove every grant of `user_id` (DROP USER); how many went.
    pub fn revokeAllFleRoleGrants(self: *Self, user_id: u64) !usize {
        var doomed: std.ArrayList(u64) = .empty;
        defer doomed.deinit(self.allocator);
        var it = self.fle_role_grant_nodes.iterator();
        while (it.next()) |e| {
            if ((try getIntProp(self.store, e.value_ptr.*, "user_id", -1)) == safeI64(user_id)) try doomed.append(self.allocator, e.key_ptr.*);
        }
        for (doomed.items) |id| {
            if (self.fle_role_grant_nodes.fetchRemove(id)) |kv| self.store.deleteNode(kv.value);
        }
        return doomed.items.len;
    }

    /// Every stored grant whose fields are intact. Roles borrow from the
    /// store; the slice is the caller's.
    pub fn listFleRoleGrants(self: *Self, allocator: Allocator) ![]FleRoleGrantRecord {
        var out: std.ArrayList(FleRoleGrantRecord) = .empty;
        errdefer out.deinit(allocator);
        var it = self.fle_role_grant_nodes.iterator();
        while (it.next()) |e| {
            const node_id = e.value_ptr.*;
            const id = (try fleRoleGrantIdFromNode(self.store, node_id)) orelse continue;
            if (id != e.key_ptr.*) continue;
            try out.append(allocator, .{
                .id = id,
                .user_id = @intCast((try getIntProp(self.store, node_id, "user_id", 0))),
                .role = (try getStringProp(self.store, node_id, "role", "")),
            });
        }
        return out.toOwnedSlice(allocator);
    }

    // CANARY: REQ=REQ-SONNY-6608-MFA-RECOVERY-STORE; FEATURE="MFA authentication"; ASPECT=DurableRecoveryDigests; STATUS=TESTED; TEST=tests/test_sonny6608_mfa_persist.zig; OWNER=security; UPDATED=2026-11-15
    /// SONNY-6608: a user's MFA recovery codes, held as SHA-256 digests
    /// (`mfa.hashRecoveryCode`, SONNY-6600), never in plaintext: one
    /// (:MfaRecoveryCodes {id, user_id, digests, created_at}) node per user
    /// in the security graph, counted in and sealed by the HMAC chain like a
    /// GraphGrant. `digests` is the digests in lower-case hex, comma
    /// separated, in the order the codes were issued.
    pub const max_mfa_recovery_codes = 32;

    /// The map key of a node whose `user_id` is unusable: still mapped (so
    /// the chain check sees it, and fails it), never equal to a user id.
    fn mfaRecoveryKeyFromNode(store: *graph_store.GraphStore, node_id: u64) !u64 {
        const uid = try getIntProp(store, node_id, "user_id", -1);
        if (uid < 0) return node_id | (@as(u64, 1) << 63);
        return @intCast(uid);
    }

    fn loadMfaRecoveryCodesFromGraph(self: *Self) !void {
        const nodes = self.store.getNodesByLabel(SECURITY_GRAPH_NAME, MFA_RECOVERY_CODES_LABEL) orelse return;
        for (nodes) |node_id| {
            const node = (try self.store.getNodePtrHydratedChecked(node_id)) orelse continue;
            if (!std.mem.eql(u8, node.graph_name, SECURITY_GRAPH_NAME)) continue;
            try self.mfa_recovery_nodes.put(try mfaRecoveryKeyFromNode(self.store, node_id), node_id);
        }
    }

    /// Store `digests` as `user_id`'s recovery codes, replacing any it had;
    /// none removes the record.
    pub fn setMfaRecoveryDigests(self: *Self, user_id: u64, digests: []const [32]u8) !void {
        if (digests.len == 0) {
            _ = self.removeMfaRecoveryDigests(user_id);
            return;
        }
        if (digests.len > max_mfa_recovery_codes) return error.FieldTooLong;
        var buf: [max_mfa_recovery_codes * 65]u8 = undefined;
        var n: usize = 0;
        for (digests, 0..) |d, i| {
            if (i > 0) {
                buf[n] = ',';
                n += 1;
            }
            const hex = std.fmt.bytesToHex(d, .lower);
            @memcpy(buf[n..][0..64], &hex);
            n += 64;
        }
        const joined = buf[0..n];
        if (self.mfa_recovery_nodes.get(user_id)) |node_id| {
            try self.store.setNodeProperty(node_id, "digests", .{ .String = joined });
            try self.store.setNodeProperty(node_id, "created_at", .{ .Int = compat_timestamp() });
            return;
        }
        const node_id = try self.createEntityNode(MFA_RECOVERY_CODES_LABEL);
        errdefer self.store.deleteNode(node_id);
        try self.store.setNodeProperty(node_id, "id", .{ .Int = safeI64(user_id) });
        try self.store.setNodeProperty(node_id, "user_id", .{ .Int = safeI64(user_id) });
        try self.store.setNodeProperty(node_id, "digests", .{ .String = joined });
        try self.store.setNodeProperty(node_id, "created_at", .{ .Int = compat_timestamp() });
        try self.mfa_recovery_nodes.put(user_id, node_id);
    }

    /// `user_id`'s stored recovery-code digests (the caller frees them), or
    /// null when it has none. `error.CorruptMfaRecoveryRecord` for a record
    /// that does not parse.
    pub fn mfaRecoveryDigests(self: *Self, allocator: Allocator, user_id: u64) !?[][32]u8 {
        const node_id = self.mfa_recovery_nodes.get(user_id) orelse return null;
        const joined = try getStringProp(self.store, node_id, "digests", "");
        if (joined.len == 0) return error.CorruptMfaRecoveryRecord;
        var out: std.ArrayList([32]u8) = .empty;
        errdefer out.deinit(allocator);
        var it = std.mem.splitScalar(u8, joined, ',');
        while (it.next()) |hex| {
            if (hex.len != 64) return error.CorruptMfaRecoveryRecord;
            var d: [32]u8 = undefined;
            _ = std.fmt.hexToBytes(&d, hex) catch return error.CorruptMfaRecoveryRecord;
            try out.append(allocator, d);
        }
        return try out.toOwnedSlice(allocator);
    }

    // CANARY: REQ=REQ-SONNY-6614-MFA-ATTEMPT-STORE; FEATURE="MFA authentication"; ASPECT=DurableAttemptRecord; STATUS=TESTED; TEST=tests/test_sonny6614_offline_verify.zig; OWNER=security; UPDATED=2026-11-15
    /// SONNY-6614: a user's MFA verification attempts as the offline
    /// `geode user mfa-verify` counts them (each run is a new process, so an
    /// in-memory count, as the server's, carries nothing from one run to the
    /// next): one (:MfaAttempts {id, user_id, fail_count, lockout_until_ms})
    /// node per user, sealed by the HMAC chain.
    pub const MfaAttemptState = struct {
        fail_count: u32 = 0,
        lockout_until_ms: i64 = 0,
    };

    fn loadMfaAttemptsFromGraph(self: *Self) !void {
        const nodes = self.store.getNodesByLabel(SECURITY_GRAPH_NAME, MFA_ATTEMPTS_LABEL) orelse return;
        for (nodes) |node_id| {
            const node = (try self.store.getNodePtrHydratedChecked(node_id)) orelse continue;
            if (!std.mem.eql(u8, node.graph_name, SECURITY_GRAPH_NAME)) continue;
            try self.mfa_attempt_nodes.put(try mfaRecoveryKeyFromNode(self.store, node_id), node_id);
        }
    }

    /// `user_id`'s stored attempts, or null when it has no record.
    pub fn getMfaAttempts(self: *Self, user_id: u64) !?MfaAttemptState {
        const node_id = self.mfa_attempt_nodes.get(user_id) orelse return null;
        const count = try getIntProp(self.store, node_id, "fail_count", 0);
        return .{
            .fail_count = std.math.cast(u32, count) orelse std.math.maxInt(u32),
            .lockout_until_ms = try getIntProp(self.store, node_id, "lockout_until_ms", 0),
        };
    }

    /// Store `user_id`'s attempts (the record made if it has none).
    pub fn setMfaAttempts(self: *Self, user_id: u64, state: MfaAttemptState) !void {
        if (self.mfa_attempt_nodes.get(user_id)) |node_id| {
            try self.store.setNodeProperty(node_id, "fail_count", .{ .Int = state.fail_count });
            try self.store.setNodeProperty(node_id, "lockout_until_ms", .{ .Int = state.lockout_until_ms });
            return;
        }
        const node_id = try self.createEntityNode(MFA_ATTEMPTS_LABEL);
        errdefer self.store.deleteNode(node_id);
        try self.store.setNodeProperty(node_id, "id", .{ .Int = safeI64(user_id) });
        try self.store.setNodeProperty(node_id, "user_id", .{ .Int = safeI64(user_id) });
        try self.store.setNodeProperty(node_id, "fail_count", .{ .Int = state.fail_count });
        try self.store.setNodeProperty(node_id, "lockout_until_ms", .{ .Int = state.lockout_until_ms });
        try self.mfa_attempt_nodes.put(user_id, node_id);
    }

    /// Remove `user_id`'s attempt record; false when it had none.
    pub fn removeMfaAttempts(self: *Self, user_id: u64) bool {
        const kv = self.mfa_attempt_nodes.fetchRemove(user_id) orelse return false;
        self.store.deleteNode(kv.value);
        return true;
    }

    /// Remove `user_id`'s recovery codes; false when it had none.
    pub fn removeMfaRecoveryDigests(self: *Self, user_id: u64) bool {
        const kv = self.mfa_recovery_nodes.fetchRemove(user_id) orelse return false;
        self.store.deleteNode(kv.value);
        return true;
    }

    // User operations
    pub fn persistUser(self: *Self, user_id: u64, username: []const u8, email: []const u8, password_hash: []const u8, salt: []const u8) !void {
        if (username.len > 63 or email.len > 127 or password_hash.len > 255 or salt.len > 31) {
            return error.FieldTooLong;
        }

        var record = blankUserRecord(user_id);
        record.username_len = copyIntoField(&record.username, username);
        record.email_len = copyIntoField(&record.email, email);
        record.password_hash_len = copyIntoField(&record.password_hash, password_hash);
        _ = copyIntoField(&record.salt, salt);
        record.created_at = compat_milliTimestamp();
        record.updated_at = record.created_at;
        record.auth_version = 1;

        // SONNY-1333: a new record whose node could not be written leaves the
        // cache again. The chain counts cache entries and seals mapped nodes:
        // a cached record with no node made the next seal panic
        // (RecordCountMismatch).
        const was_cached = self.hasCachedUser(user_id);
        try self.putCachedUser(user_id, record);
        errdefer if (!was_cached) {
            _ = self.removeCachedUser(user_id);
        };
        try self.upsertUserNode(record);
    }

    pub fn updateUser(self: *Self, user_id: u64, email: ?[]const u8, password_hash: ?[]const u8, is_active: ?bool, mfa_enabled: ?bool, mfa_secret: ?[]const u8) !void {
        var record = self.getUser(user_id) orelse return error.UserNotFound;
        var bump_auth_version = false;

        if (email) |e| {
            if (e.len > 127) return error.FieldTooLong;
            record.email_len = copyIntoField(&record.email, e);
        }

        if (password_hash) |ph| {
            if (ph.len > 127) return error.FieldTooLong;
            if (!std.mem.eql(u8, record.getPasswordHash(), ph)) {
                bump_auth_version = true;
                record.password_changed_at = compat_milliTimestamp();
            }
            record.password_hash_len = copyIntoField(&record.password_hash, ph);
        }

        if (is_active) |active| {
            if (record.is_active != active) bump_auth_version = true;
            record.is_active = active;
        }
        if (mfa_enabled) |enabled| {
            if (record.mfa_enabled != enabled) bump_auth_version = true;
            record.mfa_enabled = enabled;
        }

        if (mfa_secret) |secret| {
            if (secret.len > mfa_secret_field_len - 1) return error.FieldTooLong;
            if (record.getMFASecret()) |existing| {
                if (!std.mem.eql(u8, existing, secret)) bump_auth_version = true;
            } else {
                bump_auth_version = true;
            }
            record.mfa_secret_len = copyIntoField(&record.mfa_secret, secret);
        }

        record.updated_at = compat_milliTimestamp();
        if (bump_auth_version) {
            record.auth_version += 1;
        }

        try self.putCachedUser(user_id, record);
        try self.upsertUserNode(record);
    }

    pub const ManagedUserUpsert = struct {
        user_id: u64,
        username: []const u8,
        email: []const u8,
        password_hash: []const u8,
        is_active: bool = true,
        is_superuser: bool = false,
        mfa_enabled: bool = false,
        mfa_secret: ?[]const u8 = null,
        password_reset_required: bool = false,
        attributes_json: ?[]const u8 = null,
        bump_auth_version: bool = false,
    };

    pub fn upsertManagedUser(self: *Self, opts: ManagedUserUpsert) !u64 {
        if (opts.username.len > 63 or opts.email.len > 127 or opts.password_hash.len > 255) {
            return error.FieldTooLong;
        }
        if (opts.mfa_secret) |secret| {
            if (secret.len > mfa_secret_field_len - 1) return error.FieldTooLong;
        }
        if (opts.attributes_json) |attrs| {
            if (attrs.len > 2047) return error.FieldTooLong;
        }

        const cached = self.getUser(opts.user_id);
        var record = cached orelse blankUserRecord(opts.user_id);
        const is_new_record = cached == null;

        record.username_len = copyIntoField(&record.username, opts.username);
        record.email_len = copyIntoField(&record.email, opts.email);
        const password_hash_changed = !std.mem.eql(u8, record.getPasswordHash(), opts.password_hash);
        record.password_hash_len = copyIntoField(&record.password_hash, opts.password_hash);
        record.is_active = opts.is_active;
        record.is_superuser = opts.is_superuser;
        record.mfa_enabled = opts.mfa_enabled;
        record.password_reset_required = opts.password_reset_required;
        record.mfa_secret_len = if (opts.mfa_secret) |secret| copyIntoField(&record.mfa_secret, secret) else 0;
        if (opts.attributes_json) |attrs| {
            record.attributes_json_len = copyIntoField(&record.attributes_json, attrs);
        } else {
            @memset(record.attributes_json[0..], 0);
            record.attributes_json_len = 0;
        }

        const now = compat_milliTimestamp();
        if (is_new_record) {
            record.created_at = now;
            record.auth_version = 1;
        }
        if ((opts.bump_auth_version or password_hash_changed) and !is_new_record) {
            record.auth_version = record.auth_version + 1;
        }
        if (password_hash_changed) {
            record.password_changed_at = now;
        }
        record.updated_at = now;

        try self.putCachedUser(opts.user_id, record);
        try self.upsertUserNode(record);
        return record.auth_version;
    }

    pub fn bumpUserAuthVersion(self: *Self, user_id: u64) !u64 {
        var record = self.getUser(user_id) orelse return error.UserNotFound;
        record.auth_version += 1;
        record.updated_at = compat_milliTimestamp();
        try self.putCachedUser(user_id, record);
        try self.upsertUserNode(record);
        return record.auth_version;
    }

    pub fn assignUserRole(self: *Self, user_id: u64, role_id: u64) !bool {
        const user_node_id = self.user_nodes.get(user_id) orelse return error.UserNotFound;
        const role_node_id = self.role_nodes.get(role_id) orelse return error.RoleNotFound;

        if ((try self.store.getOutgoingEdgeIdsOrError(user_node_id))) |edge_ids| {
            for (edge_ids) |edge_id| {
                const edge = (try self.store.getEdgePtrHydratedChecked(edge_id)) orelse continue;
                if (!std.mem.eql(u8, edge.graph_name, SECURITY_GRAPH_NAME)) continue;
                if (!std.mem.eql(u8, edge.label, HAS_ROLE_EDGE)) continue;
                if (edge.to_id == role_node_id) return false;
            }
        }

        _ = try self.store.createEdgeWithGraph(user_node_id, role_node_id, HAS_ROLE_EDGE, SECURITY_GRAPH_NAME);
        return true;
    }

    pub fn revokeUserRole(self: *Self, user_id: u64, role_id: u64) !bool {
        const user_node_id = self.user_nodes.get(user_id) orelse return error.UserNotFound;
        const role_node_id = self.role_nodes.get(role_id) orelse return error.RoleNotFound;

        if ((try self.store.getOutgoingEdgeIdsOrError(user_node_id))) |edge_ids| {
            for (edge_ids) |edge_id| {
                const edge = (try self.store.getEdgePtrHydratedChecked(edge_id)) orelse continue;
                if (!std.mem.eql(u8, edge.graph_name, SECURITY_GRAPH_NAME)) continue;
                if (!std.mem.eql(u8, edge.label, HAS_ROLE_EDGE)) continue;
                if (edge.to_id == role_node_id) {
                    // SONNY-6293: checked, as a record's node delete.
                    if (!takeDeleteFault()) self.store.deleteEdge(edge_id);
                    if (try self.store.edgeExistsForUndo(edge_id)) return error.SecurityRecordDeleteFailed;
                    return true;
                }
            }
        }
        return false;
    }

    pub fn listUserRoleIds(self: *Self, allocator: Allocator, user_id: u64) ![]u64 {
        const user_node_id = self.user_nodes.get(user_id) orelse return allocator.alloc(u64, 0);
        var result = std.ArrayList(u64).empty;
        defer result.deinit(allocator);

        if ((try self.store.getOutgoingEdgeIdsOrError(user_node_id))) |edge_ids| {
            for (edge_ids) |edge_id| {
                const edge = (try self.store.getEdgePtrHydratedChecked(edge_id)) orelse continue;
                if (!std.mem.eql(u8, edge.graph_name, SECURITY_GRAPH_NAME)) continue;
                if (!std.mem.eql(u8, edge.label, HAS_ROLE_EDGE)) continue;

                var it = self.role_nodes.iterator();
                while (it.next()) |entry| {
                    if (entry.value_ptr.* == edge.to_id) {
                        try result.append(allocator, entry.key_ptr.*);
                        break;
                    }
                }
            }
        }

        return result.toOwnedSlice(allocator);
    }

    // CANARY: REQ=REQ-SONNY-6293-CHECKED-AUTH-DELETES; FEATURE="GQL Auth DDL Persistence"; ASPECT=CheckedRecordRemoval; STATUS=TESTED; TEST=tests/test_sonny6293_checked_auth_deletes.zig; OWNER=security; UPDATED=2026-11-12
    /// SONNY-6293: the node goes first (checked), and the cached record and
    /// node mapping only once it is gone. A delete that fails leaves the
    /// record in memory and in the store, so the chain still counts and
    /// seals it and the caller's error path runs. The record used to leave
    /// memory first and the delete went unchecked: a node left behind was
    /// loaded again at the next start, and the sealed count did not match.
    pub fn removeUser(self: *Self, user_id: u64) !void {
        if (self.user_nodes.get(user_id)) |node_id| {
            try self.deleteNodeChecked(node_id);
            _ = self.user_nodes.remove(user_id);
        }
        _ = self.removeCachedUser(user_id);
        // SONNY-6608: the user's MFA recovery codes go with it, SONNY-6614:
        // and its MFA attempt record.
        _ = self.removeMfaRecoveryDigests(user_id);
        _ = self.removeMfaAttempts(user_id);
    }

    /// A copy of the cached record (SONNY-6329: under `user_cache_lock`).
    pub fn getUser(self: *Self, user_id: u64) ?UserRecord {
        self.user_cache_lock.lockSharedUncancelable(cache_lock_io);
        defer self.user_cache_lock.unlockShared(cache_lock_io);
        return self.user_cache.get(user_id);
    }

    /// A copy of the cached record of `username` (SONNY-6329: under
    /// `user_cache_lock`).
    pub fn getUserByUsername(self: *Self, username: []const u8) ?UserRecord {
        self.user_cache_lock.lockSharedUncancelable(cache_lock_io);
        defer self.user_cache_lock.unlockShared(cache_lock_io);
        var it = self.user_cache.valueIterator();
        while (it.next()) |record| {
            if (std.mem.eql(u8, record.getUsername(), username)) {
                return record.*;
            }
        }
        return null;
    }

    /// SONNY-6329: the id of `username`'s cached record, the authorization
    /// hot path's lookup (`graphGrantCheck`): a shared hold for the scan, no
    /// copy of the record, no allocation.
    pub fn findUserIdByUsername(self: *Self, username: []const u8) ?u64 {
        self.user_cache_lock.lockSharedUncancelable(cache_lock_io);
        defer self.user_cache_lock.unlockShared(cache_lock_io);
        var it = self.user_cache.valueIterator();
        while (it.next()) |record| {
            if (std.mem.eql(u8, record.getUsername(), username)) return record.id;
        }
        return null;
    }

    /// SONNY-6329: put a record in the cache (exclusive `user_cache_lock`,
    /// for the map change alone).
    pub fn putCachedUser(self: *Self, user_id: u64, record: UserRecord) !void {
        self.user_cache_lock.lockUncancelable(cache_lock_io);
        defer self.user_cache_lock.unlock(cache_lock_io);
        try self.user_cache.put(user_id, record);
    }

    /// SONNY-6329: take a record out of the cache (exclusive
    /// `user_cache_lock`). Returns whether it was there.
    pub fn removeCachedUser(self: *Self, user_id: u64) bool {
        self.user_cache_lock.lockUncancelable(cache_lock_io);
        defer self.user_cache_lock.unlock(cache_lock_io);
        return self.user_cache.remove(user_id);
    }

    pub fn hasCachedUser(self: *Self, user_id: u64) bool {
        self.user_cache_lock.lockSharedUncancelable(cache_lock_io);
        defer self.user_cache_lock.unlockShared(cache_lock_io);
        return self.user_cache.contains(user_id);
    }

    pub fn cachedUserCount(self: *Self) usize {
        self.user_cache_lock.lockSharedUncancelable(cache_lock_io);
        defer self.user_cache_lock.unlockShared(cache_lock_io);
        return self.user_cache.count();
    }

    /// SONNY-6329: the cached users' ids, copied under a shared hold (the
    /// caller frees them), for a walk that does more than read the map (the
    /// chain seal and verification write and read graph nodes).
    pub fn cachedUserIds(self: *Self, allocator: Allocator) ![]u64 {
        self.user_cache_lock.lockSharedUncancelable(cache_lock_io);
        defer self.user_cache_lock.unlockShared(cache_lock_io);
        const ids = try allocator.alloc(u64, self.user_cache.count());
        var it = self.user_cache.keyIterator();
        var i: usize = 0;
        while (it.next()) |id| : (i += 1) ids[i] = id.*;
        return ids;
    }

    // HMAC-aware user persist
    pub fn persistUserWithHmac(self: *Self, user_id: u64, username: []const u8, email: []const u8, password_hash: []const u8, salt: []const u8, hmac_key: *const [32]u8) !void {
        // Persist the user record first (creates/updates node in graph)
        try self.persistUser(user_id, username, email, password_hash, salt);

        // SONNY-6484: the HMAC is computed from the STORED record, by the
        // function chain verification (auth_graph_manager.verifyUserRecords)
        // uses, so the writer and the verifier cannot disagree.
        const record = self.getUser(user_id) orelse return error.UserNotFound;
        const hmac_bytes = userRecordHmac(hmac_key, &record);
        const hmac_hex = auth_hmac.hmacToHex(&hmac_bytes);

        // Store the HMAC hex string as a node property
        const node_id = self.user_nodes.get(user_id) orelse return error.UserNotFound;
        try self.store.setNodeProperty(node_id, "hmac", .{ .String = &hmac_hex });
    }

    // ChainRootRecord for HMAC chain integrity
    pub const ChainRootRecord = struct {
        chain_hash: [64]u8, // hex string
        chain_hash_len: u16,
        record_count: u64,
        last_verified: i64,
        hmac_key_id: [64]u8,
        hmac_key_id_len: u16,
        node_id: ?u64, // graph store node ID, null if not yet created
    };

    pub fn loadChainRoot(self: *Self) !?ChainRootRecord {
        const nodes_opt = self.store.getNodesByLabel(SECURITY_GRAPH_NAME, AUTH_CHAIN_ROOT_LABEL);
        if (nodes_opt == null) return null;
        const nodes = nodes_opt.?;
        if (nodes.len == 0) return null;

        const node_id = nodes[0];
        // Gap 0034: read the root's node body HYDRATE-ON-MISS. The raw
        // `getNodePtr` conflated "evicted from the bounded resident node
        // cache" with "missing from the store": a bulk ingest evicts the
        // bootstrap-era AuthChainRoot body (FIFO-oldest), the raw lookup
        // returns null, and every periodic HMAC verify round then reports
        // MissingChainRoot — a false "POSSIBLE TAMPERING" alarm on a
        // perfectly healthy fresh store, every 5 minutes until restart.
        // Hydration rebuilds the body from the durable engine, so null here
        // now really means "no chain root exists" — the genuine tamper
        // signal (root deleted/corrupted on disk) stays loud. SONNY-6594 (5):
        // a root that cannot be READ is the read's error, not "no root" (which
        // `verifyChain` reports as MissingChainRoot, "POSSIBLE TAMPERING").
        const node = (try self.store.nodes.getOrHydrate(node_id)) orelse return null;
        if (!std.mem.eql(u8, node.graph_name, SECURITY_GRAPH_NAME)) return null;

        self.chain_root_node = node_id;

        var record = ChainRootRecord{
            .chain_hash = [_]u8{0} ** 64,
            .chain_hash_len = 0,
            .record_count = 0,
            .last_verified = 0,
            .hmac_key_id = [_]u8{0} ** 64,
            .hmac_key_id_len = 0,
            .node_id = node_id,
        };

        record.chain_hash_len = copyIntoField(&record.chain_hash, (try getStringProp(self.store, node_id, "chain_hash", "")));
        const count_val = (try getIntProp(self.store, node_id, "record_count", 0));
        record.record_count = if (count_val >= 0) @intCast(count_val) else 0;
        record.last_verified = (try getIntProp(self.store, node_id, "last_verified", 0));
        record.hmac_key_id_len = copyIntoField(&record.hmac_key_id, (try getStringProp(self.store, node_id, "hmac_key_id", "")));

        // Only return if we actually have a chain hash stored
        if (record.chain_hash_len == 0) return null;

        return record;
    }

    /// SONNY-6273: a test-only fault hook. While non-zero, each
    /// `persistChainRoot` consumes one and fails after writing the chain
    /// hash and before the record count, as a chain-root write that failed
    /// part way (the four properties are not written atomically). Production
    /// code never sets it.
    pub var fail_chain_root_writes_for_testing: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

    fn takeChainRootFault() bool {
        var n = fail_chain_root_writes_for_testing.load(.acquire);
        while (n > 0) {
            n = fail_chain_root_writes_for_testing.cmpxchgWeak(n, n - 1, .acq_rel, .acquire) orelse return true;
        }
        return false;
    }

    pub fn persistChainRoot(self: *Self, chain_hash_hex: []const u8, record_count: u64, hmac_key_id: []const u8) !void {
        const node_id = self.chain_root_node orelse blk: {
            const new_id = try self.createEntityNode(AUTH_CHAIN_ROOT_LABEL);
            self.chain_root_node = new_id;
            break :blk new_id;
        };

        try self.store.setNodeProperty(node_id, "chain_hash", .{ .String = chain_hash_hex });
        if (takeChainRootFault()) return error.ChainRootWriteFailed;
        try self.store.setNodeProperty(node_id, "record_count", .{ .Int = safeI64(record_count) });
        try self.store.setNodeProperty(node_id, "last_verified", .{ .Int = compat_milliTimestamp() });
        try self.store.setNodeProperty(node_id, "hmac_key_id", .{ .String = hmac_key_id });
    }

    // Role operations
    pub fn persistRole(self: *Self, role_id: u64, name: []const u8, description: []const u8, parent_role: u64, priority: u32, is_system: bool) !void {
        if (name.len > 63 or description.len > 255) {
            return error.FieldTooLong;
        }

        var record = blankRoleRecord(role_id);
        record.name_len = copyIntoField(&record.name, name);
        record.description_len = copyIntoField(&record.description, description);
        record.parent_role = parent_role;
        record.priority = priority;
        record.is_system = is_system;
        record.created_at = compat_milliTimestamp();
        record.updated_at = record.created_at;

        // SONNY-1333: as in persistUser.
        const was_cached = self.role_cache.contains(role_id);
        try self.role_cache.put(role_id, record);
        errdefer if (!was_cached) {
            _ = self.role_cache.remove(role_id);
        };
        try self.upsertRoleNode(record);
    }

    /// SONNY-6293: as `removeUser`.
    pub fn removeRole(self: *Self, role_id: u64) !void {
        if (self.role_nodes.get(role_id)) |node_id| {
            try self.deleteNodeChecked(node_id);
            _ = self.role_nodes.remove(role_id);
        }
        _ = self.role_cache.remove(role_id);
    }

    pub fn getRole(self: *Self, role_id: u64) ?RoleRecord {
        return self.role_cache.get(role_id);
    }

    pub fn getRoleByName(self: *Self, name: []const u8) ?RoleRecord {
        var it = self.role_cache.valueIterator();
        while (it.next()) |record| {
            if (std.mem.eql(u8, record.getName(), name)) {
                return record.*;
            }
        }
        return null;
    }

    // CANARY: REQ=REQ-GPS-CATALOG-002; FEATURE="GPS Policy Persistence"; ASPECT=GetPolicyByName; STATUS=TESTED; TEST=tests/test_gps_policy_persistence.zig; OWNER=security; UPDATED=2026-05-20
    pub fn getPolicyByName(self: *Self, name: []const u8) ?PolicyRecord {
        var it = self.policy_cache.valueIterator();
        while (it.next()) |record| {
            if (std.mem.eql(u8, record.getName(), name)) {
                return record.*;
            }
        }
        return null;
    }

    // Permission operations
    pub fn persistPermission(self: *Self, permission_id: u64, name: []const u8, resource: []const u8, action: u8, conditions: ?[]const u8) !void {
        if (name.len > 63 or resource.len > 127) {
            return error.FieldTooLong;
        }

        var record = blankPermissionRecord(permission_id);
        record.name_len = copyIntoField(&record.name, name);
        record.resource_len = copyIntoField(&record.resource, resource);
        record.action = action;
        if (conditions) |cond| {
            if (cond.len > 511) return error.FieldTooLong;
            record.conditions_len = copyIntoField(&record.conditions, cond);
        }
        record.created_at = compat_milliTimestamp();

        try self.permission_cache.put(permission_id, record);
        try self.upsertPermissionNode(record);
    }

    // CANARY: REQ=REQ-SONNY-3037-REVOKE-PRINCIPAL; FEATURE="OfflineAuthStoreSafety"; ASPECT=PermissionIdSequence; STATUS=TESTED; TEST=tests/test_sonny3037_revoke_principal.zig; OWNER=security; UPDATED=2026-09-27
    /// SONNY-3037: the id for a new permission record: one more than any
    /// permission record's, loaded or not (as `nextPolicyId`). `geode grant`
    /// took the next user id, the same in every run over one set of users,
    /// so each grant replaced the previous one.
    pub fn nextPermissionId(self: *Self) u64 {
        var max_id: u64 = 0;
        var cached = self.permission_cache.keyIterator();
        while (cached.next()) |id| max_id = @max(max_id, id.*);
        var nodes = self.permission_nodes.keyIterator();
        while (nodes.next()) |id| max_id = @max(max_id, id.*);
        return max_id + 1;
    }

    /// SONNY-6293: as `removeUser`.
    pub fn removePermission(self: *Self, permission_id: u64) !void {
        if (self.permission_nodes.get(permission_id)) |node_id| {
            try self.deleteNodeChecked(node_id);
            _ = self.permission_nodes.remove(permission_id);
        }
        _ = self.permission_cache.remove(permission_id);
    }

    pub fn getPermission(self: *Self, permission_id: u64) ?PermissionRecord {
        return self.permission_cache.get(permission_id);
    }

    // Policy operations
    pub const PolicyPersistOptions = struct {
        policy_id: u64,
        name: []const u8,
        description: []const u8,
        graph: []const u8,
        table: []const u8,
        operation: u8,
        permissive: bool,
        enabled: bool,
        using_clause: ?[]const u8,
        check_clause: ?[]const u8,
        audit_level: u8,
        created_by: u64,
        /// GAP-0858: creation timestamp. `null` (the default, used by the
        /// create path) stamps the current time. Update-path callers (e.g.
        /// AuthGraphManager.alterPolicy) pass the existing record's
        /// `created_at` so an enable/disable/rename does NOT falsify the
        /// original creation timestamp in the HMAC-chained security graph.
        created_at: ?i64 = null,
        /// SONNY-2750: which system the record belongs to: `.gps` or `.rls`.
        /// Required, with no default, so no writer can leave it out.
        kind: PolicyKind,
        /// SONNY-2777: whether the record is new or replaces one. Required,
        /// with no default.
        mode: PersistMode,
    };

    /// SONNY-2777: `.create` writes a record whose id no record has
    /// (`error.PolicyIdInUse` otherwise). `.replace` rewrites an existing
    /// record of the same kind (`error.PolicyNotFound`,
    /// `error.PolicyKindMismatch`). A create used to reuse the node of any
    /// record with its id: `geode auth policy create` took its id from the
    /// next *user* id, and overwrote a GPS policy that had it.
    pub const PersistMode = enum { create, replace };

    // CANARY: REQ=REQ-SONNY-2777-POLICY-IDS; FEATURE="GPS Policy Persistence"; ASPECT=PolicyIdSequence; STATUS=TESTED; TEST=tests/test_sonny2777_policy_ids.zig; OWNER=security; UPDATED=2026-09-26
    /// SONNY-2777: the id for a new policy record: one more than any policy
    /// record's, loaded or not. Every policy writer takes its id here (GPS,
    /// `geode auth policy create`, the geode-auth tool), so no two share one.
    pub fn nextPolicyId(self: *Self) u64 {
        var max_id: u64 = 0;
        var cached = self.policy_cache.keyIterator();
        while (cached.next()) |id| max_id = @max(max_id, id.*);
        var nodes = self.policy_nodes.keyIterator();
        while (nodes.next()) |id| max_id = @max(max_id, id.*);
        return max_id + 1;
    }

    pub fn persistPolicy(self: *Self, opts: PolicyPersistOptions) !void {
        if (opts.name.len > 63 or opts.description.len > 255 or opts.graph.len > 63 or opts.table.len > 63) {
            return error.FieldTooLong;
        }
        if (opts.kind.property() == null) return error.InvalidPolicyKind;
        switch (opts.mode) {
            .create => if (self.policy_cache.contains(opts.policy_id) or self.policy_nodes.contains(opts.policy_id)) return error.PolicyIdInUse,
            .replace => {
                const existing = self.policy_cache.get(opts.policy_id) orelse return error.PolicyNotFound;
                if (existing.effectiveKind() != opts.kind) return error.PolicyKindMismatch;
            },
        }

        var record = blankPolicyRecord(opts.policy_id);
        record.name_len = copyIntoField(&record.name, opts.name);
        record.description_len = copyIntoField(&record.description, opts.description);
        record.graph_len = copyIntoField(&record.graph, opts.graph);
        record.table_len = copyIntoField(&record.table, opts.table);
        record.operation = opts.operation;
        record.permissive = opts.permissive;
        record.enabled = opts.enabled;
        if (opts.using_clause) |uc| {
            if (uc.len > 511) return error.FieldTooLong;
            record.using_clause_len = copyIntoField(&record.using_clause, uc);
        }
        if (opts.check_clause) |cc| {
            if (cc.len > 511) return error.FieldTooLong;
            record.check_clause_len = copyIntoField(&record.check_clause, cc);
        }
        record.audit_level = opts.audit_level;
        const now = compat_milliTimestamp();
        // GAP-0858: preserve the original creation timestamp on the update
        // path (alterPolicy passes existing.created_at); only the create path
        // (created_at == null) stamps "now". updated_at always advances.
        record.created_at = opts.created_at orelse now;
        record.updated_at = now;
        record.created_by = opts.created_by;
        record.kind = opts.kind;

        try self.policy_cache.put(opts.policy_id, record);
        try self.upsertPolicyNode(record);
    }

    /// SONNY-3038: put a policy record back as it was (its cached record and
    /// node) after a change that failed part way. The caller recomputes its
    /// HMAC and seals the chain.
    pub fn restorePolicyRecord(self: *Self, record: PolicyRecord) !void {
        try self.policy_cache.put(record.id, record);
        try self.upsertPolicyNode(record);
    }

    /// SONNY-6293: as `removeUser`. DROP POLICY (`AuthGraphManager.dropPolicy`)
    /// then seals what is stored and fails, and the catalog keeps the policy.
    pub fn removePolicy(self: *Self, policy_id: u64) !void {
        if (self.policy_nodes.get(policy_id)) |node_id| {
            try self.deleteNodeChecked(node_id);
            _ = self.policy_nodes.remove(policy_id);
        }
        _ = self.policy_cache.remove(policy_id);
    }

    pub fn getPolicy(self: *Self, policy_id: u64) ?PolicyRecord {
        return self.policy_cache.get(policy_id);
    }

    /// SONNY-6329: unlocked; for a single-threaded owner only (startup
    /// hydration before the server serves, the offline CLI). A server path
    /// uses `cachedUserIds` + `getUser`.
    pub fn userIterator(self: *Self) std.AutoHashMap(u64, UserRecord).ValueIterator {
        return self.user_cache.valueIterator();
    }

    pub fn roleIterator(self: *Self) std.AutoHashMap(u64, RoleRecord).ValueIterator {
        return self.role_cache.valueIterator();
    }

    pub fn permissionIterator(self: *Self) std.AutoHashMap(u64, PermissionRecord).ValueIterator {
        return self.permission_cache.valueIterator();
    }

    pub fn policyIterator(self: *Self) std.AutoHashMap(u64, PolicyRecord).ValueIterator {
        return self.policy_cache.valueIterator();
    }

    pub fn blankUserRecord(user_id: u64) UserRecord {
        return UserRecord{
            .id = user_id,
            .username = [_]u8{0} ** 64,
            .username_len = 0,
            .email = [_]u8{0} ** 128,
            .email_len = 0,
            .password_hash = [_]u8{0} ** 256,
            .password_hash_len = 0,
            .salt = [_]u8{0} ** 32,
            .is_active = true,
            .is_superuser = false,
            .mfa_enabled = false,
            .mfa_secret = [_]u8{0} ** mfa_secret_field_len,
            .mfa_secret_len = 0,
            .failed_login_attempts = 0,
            .lockout_until = 0,
            .last_login = 0,
            .created_at = compat_milliTimestamp(),
            .updated_at = compat_milliTimestamp(),
            .password_changed_at = 0,
            .hash_algorithm = [_]u8{0} ** 16,
            .hash_algorithm_len = 0,
            .is_default_user = false,
            .password_reset_required = false,
            .auth_version = 1,
            .attributes_json = [_]u8{0} ** 2048,
            .attributes_json_len = 0,
            .attributes_len = 0,
        };
    }

    fn blankRoleRecord(role_id: u64) RoleRecord {
        return RoleRecord{
            .id = role_id,
            .name = [_]u8{0} ** 64,
            .name_len = 0,
            .description = [_]u8{0} ** 256,
            .description_len = 0,
            .parent_role = 0,
            .priority = 0,
            .is_system = false,
            .created_at = compat_milliTimestamp(),
            .updated_at = compat_milliTimestamp(),
        };
    }

    fn blankPermissionRecord(permission_id: u64) PermissionRecord {
        return PermissionRecord{
            .id = permission_id,
            .name = [_]u8{0} ** 64,
            .name_len = 0,
            .resource = [_]u8{0} ** 128,
            .resource_len = 0,
            .action = 0,
            .conditions = [_]u8{0} ** 512,
            .conditions_len = 0,
            .created_at = compat_milliTimestamp(),
        };
    }

    fn blankPolicyRecord(policy_id: u64) PolicyRecord {
        return PolicyRecord{
            .id = policy_id,
            .name = [_]u8{0} ** 64,
            .name_len = 0,
            .description = [_]u8{0} ** 256,
            .description_len = 0,
            .graph = [_]u8{0} ** 64,
            .graph_len = 0,
            .table = [_]u8{0} ** 64,
            .table_len = 0,
            .operation = 0,
            .permissive = false,
            .enabled = true,
            .using_clause = [_]u8{0} ** 512,
            .using_clause_len = 0,
            .check_clause = [_]u8{0} ** 512,
            .check_clause_len = 0,
            .audit_level = 0,
            .created_at = compat_milliTimestamp(),
            .updated_at = compat_milliTimestamp(),
            .created_by = 0,
            .kind = .legacy,
            .legacy_shape = .invalid,
            .malformed = false,
        };
    }

    fn blankGraphGrantRecord(grant_id: u64) GraphGrantRecord {
        return GraphGrantRecord{
            .id = grant_id,
            .user_id = 0,
            .graph_name = [_]u8{0} ** 128,
            .graph_name_len = 0,
            .action = 0,
            .granted_at = compat_timestamp(),
            .granted_by = 0,
        };
    }

    fn upsertGraphGrantNode(self: *Self, record: GraphGrantRecord) !void {
        const existing = self.graph_grant_nodes.get(record.id);
        const node_id = existing orelse try self.createEntityNode(GRAPH_GRANT_LABEL);
        // SONNY-1333: a node made here and left unmapped by a failed put could
        // not be found to undo; take it out again.
        errdefer if (existing == null and !self.graph_grant_nodes.contains(record.id)) self.store.deleteNode(node_id);
        try self.graph_grant_nodes.put(record.id, node_id);

        // The id is a 64-bit hash: store its bit pattern, not a clamped value.
        // Readers derive it from the fields (`graphGrantIdFromNode`).
        try self.store.setNodeProperty(node_id, "id", .{ .Int = @bitCast(record.id) });
        try self.store.setNodeProperty(node_id, "user_id", .{ .Int = safeI64(record.user_id) });
        try self.store.setNodeProperty(node_id, "graph_name", .{ .String = record.getGraphName() });
        try self.store.setNodeProperty(node_id, "action", .{ .Int = record.action });
        try self.store.setNodeProperty(node_id, "granted_at", .{ .Int = record.granted_at });
        try self.store.setNodeProperty(node_id, "granted_by", .{ .Int = safeI64(record.granted_by) });
    }

    /// SONNY-2731: the USING text a policy is loaded with when a stored field
    /// is longer than its record. No policy compiler accepts it, so the
    /// policy is kept fail-closed.
    pub const overlong_policy_text = "<stored policy text longer than the record holds>";

    pub fn copyIntoField(dest: []u8, src: []const u8) u16 {
        const max_len = dest.len;
        const len = @min(src.len, max_len);
        @memset(dest, 0);
        @memcpy(dest[0..len], src[0..len]);
        if (src.len > max_len) {
            log.warn("User storage field truncated", &.{
                Attr.uint("max", @intCast(max_len)),
                Attr.uint("actual", @intCast(src.len)),
            });
        }
        return @intCast(len);
    }

    fn getStringProp(store: *graph_store.GraphStore, node_id: u64, key: []const u8, default: []const u8) ![]const u8 {
        if ((try store.getNodePropertyOrError(node_id, key))) |val| {
            if (val == .String) return val.String;
        }
        return default;
    }

    // CANARY: REQ=REQ-SONNY-2757-STORED-INT-CAST; FEATURE="AuthDDLPersistence"; ASPECT=CheckedStoredCasts; STATUS=TESTED; TEST=tests/test_sonny2757_policy_hygiene.zig; OWNER=security; UPDATED=2026-09-26
    /// SONNY-2757 (P29): a stored integer read into a narrower field. Such values
    /// were `@intCast` (negatives clamped to 0 first), which aborts a safe build
    /// on a value out of range while the security graph loads, before any
    /// signature check. Null (logged) when the value does not fit: the caller
    /// treats the record as tampered.
    fn storedInt(comptime T: type, value: i64, field: []const u8, record_id: u64) ?T {
        return std.math.cast(T, value) orelse {
            log.warn("security record has an out-of-range value; treated as tampered", &.{
                Attr.uint("record_id", record_id),
                Attr.string("field", field),
                Attr.int("value", value),
            });
            return null;
        };
    }

    fn getIntProp(store: *graph_store.GraphStore, node_id: u64, key: []const u8, default: i64) !i64 {
        if ((try store.getNodePropertyOrError(node_id, key))) |val| {
            if (val == .Int) return val.Int;
        }
        return default;
    }

    /// SONNY-2750: does node `node_id` have property `key`, of type `tag`?
    fn hasProp(store: *graph_store.GraphStore, node_id: u64, key: []const u8, tag: std.meta.Tag(graph_store.PropertyValue)) !bool {
        const val = (try store.getNodePropertyOrError(node_id, key)) orelse return false;
        return val == tag;
    }

    /// SONNY-2750: which writer stored a :Policy record that has no `kind`
    /// (written before SONNY-2750), by the properties each one wrote. GPS
    /// (`AuthGraphManager.createPolicy`) wrote its scope graph (a name or
    /// "*"), an empty description and table, no CHECK clause, and a zero
    /// audit level and creator. The RLS writers do not: the geode-auth CLI
    /// (`user_manager`) writes the description "RLS policy" and a table, and
    /// `geode auth policy create` a table and an empty graph. A record that
    /// lacks a property this reads, or has one of another type, is
    /// `.invalid`: a missing property is never read as the value GPS wrote.
    fn legacyPolicyShape(store: *graph_store.GraphStore, node_id: u64) !PolicyKind {
        const description = (try exactStringProp(store, node_id, "description")) orelse return .invalid;
        const graph = (try exactStringProp(store, node_id, "graph")) orelse return .invalid;
        const table = (try exactStringProp(store, node_id, "table")) orelse return .invalid;
        const audit_level = (try exactIntProp(store, node_id, "audit_level")) orelse return .invalid;
        const created_by = (try exactIntProp(store, node_id, "created_by")) orelse return .invalid;
        const has_check = (try store.getNodePropertyOrError(node_id, "check_clause")) != null;
        const gps_shape = description.len == 0 and table.len == 0 and graph.len != 0 and !has_check and
            audit_level == 0 and created_by == 0;
        return if (gps_shape) .gps else .rls;
    }

    fn exactStringProp(store: *graph_store.GraphStore, node_id: u64, key: []const u8) !?[]const u8 {
        const val = (try store.getNodePropertyOrError(node_id, key)) orelse return null;
        return if (val == .String) val.String else null;
    }

    fn exactIntProp(store: *graph_store.GraphStore, node_id: u64, key: []const u8) !?i64 {
        const val = (try store.getNodePropertyOrError(node_id, key)) orelse return null;
        return if (val == .Int) val.Int else null;
    }

    fn getBoolProp(store: *graph_store.GraphStore, node_id: u64, key: []const u8, default: bool) !bool {
        if ((try store.getNodePropertyOrError(node_id, key))) |val| {
            if (val == .Bool) return val.Bool;
        }
        return default;
    }

    pub fn upsertUserNode(self: *Self, record: UserRecord) !void {
        const existing = self.user_nodes.get(record.id);
        const node_id = existing orelse try self.createEntityNode(USER_LABEL);
        // SONNY-1333: as in upsertGraphGrantNode.
        errdefer if (existing == null and !self.user_nodes.contains(record.id)) self.store.deleteNode(node_id);
        try self.user_nodes.put(record.id, node_id);

        // Build a batch of all property mutations so the underlying
        // StorageAdapter mutex is acquired only once instead of 17+ times.
        // This prevents the CLI from hanging when the server is
        // concurrently servicing queries against the same adapter.
        const Entry = graph_store.GraphStore.BatchPropertyEntry;
        const PV = graph_store.PropertyValue;

        // Maximum possible entries: 20 (all conditional branches taken).
        var buf: [20]Entry = undefined;
        var n: usize = 0;

        buf[n] = .{ .key = "id", .value = PV{ .Int = safeI64(record.id) } };
        n += 1;
        buf[n] = .{ .key = "username", .value = PV{ .String = record.getUsername() } };
        n += 1;
        buf[n] = .{ .key = "email", .value = PV{ .String = record.getEmail() } };
        n += 1;
        buf[n] = .{ .key = "password_hash", .value = PV{ .String = record.getPasswordHash() } };
        n += 1;
        if (sliceUntilZero(&record.salt)) |salt_str| {
            buf[n] = .{ .key = "salt", .value = PV{ .String = salt_str } };
            n += 1;
        }
        buf[n] = .{ .key = "is_active", .value = PV{ .Bool = record.is_active } };
        n += 1;
        buf[n] = .{ .key = "is_superuser", .value = PV{ .Bool = record.is_superuser } };
        n += 1;
        buf[n] = .{ .key = "mfa_enabled", .value = PV{ .Bool = record.mfa_enabled } };
        n += 1;
        if (record.getMFASecret()) |mfa| {
            buf[n] = .{ .key = "mfa_secret", .value = PV{ .String = mfa } };
        } else {
            buf[n] = .{ .key = "mfa_secret", .value = null }; // remove
        }
        n += 1;
        buf[n] = .{ .key = "failed_login_attempts", .value = PV{ .Int = record.failed_login_attempts } };
        n += 1;
        buf[n] = .{ .key = "lockout_until", .value = PV{ .Int = record.lockout_until } };
        n += 1;
        buf[n] = .{ .key = "last_login", .value = PV{ .Int = record.last_login } };
        n += 1;
        buf[n] = .{ .key = "created_at", .value = PV{ .Int = record.created_at } };
        n += 1;
        buf[n] = .{ .key = "updated_at", .value = PV{ .Int = record.updated_at } };
        n += 1;
        if (record.hash_algorithm_len > 0) {
            buf[n] = .{ .key = "hash_algorithm", .value = PV{ .String = record.getHashAlgorithm() } };
            n += 1;
        }
        buf[n] = .{ .key = "is_default_user", .value = PV{ .Bool = record.is_default_user } };
        n += 1;
        buf[n] = .{ .key = "password_reset_required", .value = PV{ .Bool = record.password_reset_required } };
        n += 1;
        buf[n] = .{ .key = "auth_version", .value = PV{ .Int = safeI64(record.auth_version) } };
        n += 1;
        if (record.getAttributesJson()) |attrs| {
            buf[n] = .{ .key = "attributes_json", .value = PV{ .String = attrs } };
        } else {
            buf[n] = .{ .key = "attributes_json", .value = null }; // remove
        }
        n += 1;
        buf[n] = .{ .key = "password_changed_at", .value = PV{ .Int = record.password_changed_at } };
        n += 1;

        try self.store.setNodePropertiesBatch(node_id, buf[0..n]);
    }

    fn upsertRoleNode(self: *Self, record: RoleRecord) !void {
        const existing = self.role_nodes.get(record.id);
        const node_id = existing orelse try self.createEntityNode(ROLE_LABEL);
        // SONNY-1333: as in upsertGraphGrantNode.
        errdefer if (existing == null and !self.role_nodes.contains(record.id)) self.store.deleteNode(node_id);
        try self.role_nodes.put(record.id, node_id);

        try self.store.setNodeProperty(node_id, "id", .{ .Int = safeI64(record.id) });
        try self.store.setNodeProperty(node_id, "name", .{ .String = record.getName() });
        try self.store.setNodeProperty(node_id, "description", .{ .String = record.getDescription() });
        try self.store.setNodeProperty(node_id, "parent_role", .{ .Int = safeI64(record.parent_role) });
        try self.store.setNodeProperty(node_id, "priority", .{ .Int = record.priority });
        try self.store.setNodeProperty(node_id, "is_system", .{ .Bool = record.is_system });
        try self.store.setNodeProperty(node_id, "created_at", .{ .Int = record.created_at });
        try self.store.setNodeProperty(node_id, "updated_at", .{ .Int = record.updated_at });
    }

    fn upsertPermissionNode(self: *Self, record: PermissionRecord) !void {
        const node_id = self.permission_nodes.get(record.id) orelse try self.createEntityNode(PERMISSION_LABEL);
        try self.permission_nodes.put(record.id, node_id);

        try self.store.setNodeProperty(node_id, "id", .{ .Int = safeI64(record.id) });
        try self.store.setNodeProperty(node_id, "name", .{ .String = record.getName() });
        try self.store.setNodeProperty(node_id, "resource", .{ .String = record.getResource() });
        try self.store.setNodeProperty(node_id, "action", .{ .Int = record.action });
        if (record.getConditions()) |cond| {
            try self.store.setNodeProperty(node_id, "conditions", .{ .String = cond });
        }
        try self.store.setNodeProperty(node_id, "created_at", .{ .Int = record.created_at });
    }

    fn upsertPolicyNode(self: *Self, record: PolicyRecord) !void {
        const node_id = self.policy_nodes.get(record.id) orelse try self.createEntityNode(POLICY_LABEL);
        try self.policy_nodes.put(record.id, node_id);

        try self.store.setNodeProperty(node_id, "id", .{ .Int = safeI64(record.id) });
        try self.store.setNodeProperty(node_id, "name", .{ .String = record.getName() });
        try self.store.setNodeProperty(node_id, "description", .{ .String = record.getDescription() });
        try self.store.setNodeProperty(node_id, "graph", .{ .String = record.getGraph() });
        try self.store.setNodeProperty(node_id, "table", .{ .String = record.getTable() });
        try self.store.setNodeProperty(node_id, "operation", .{ .Int = record.operation });
        try self.store.setNodeProperty(node_id, "permissive", .{ .Bool = record.permissive });
        try self.store.setNodeProperty(node_id, "enabled", .{ .Bool = record.enabled });
        if (record.getUsingClause()) |uc| {
            try self.store.setNodeProperty(node_id, "using_clause", .{ .String = uc });
        }
        if (record.getCheckClause()) |cc| {
            try self.store.setNodeProperty(node_id, "check_clause", .{ .String = cc });
        }
        try self.store.setNodeProperty(node_id, "audit_level", .{ .Int = record.audit_level });
        try self.store.setNodeProperty(node_id, "created_at", .{ .Int = record.created_at });
        try self.store.setNodeProperty(node_id, "updated_at", .{ .Int = record.updated_at });
        try self.store.setNodeProperty(node_id, "created_by", .{ .Int = safeI64(record.created_by) });
        // SONNY-2750: persistPolicy admits only a kind with a stored form.
        try self.store.setNodeProperty(node_id, "kind", .{ .String = record.kind.property() orelse return error.InvalidPolicyKind });
    }

    fn createEntityNode(self: *Self, label: []const u8) !u64 {
        const labels = [_][]const u8{label};
        return self.store.createNodeWithGraph(@constCast(&labels), SECURITY_GRAPH_NAME);
    }

    fn safeI64(value: u64) i64 {
        const max = std.math.maxInt(i64);
        if (value > @as(u64, @intCast(max))) {
            log.warn("User storage value truncated to i64", &.{Attr.uint("value", value)});
            return max;
        }
        return @intCast(value);
    }

    fn sliceUntilZero(bytes: []const u8) ?[]const u8 {
        var len: usize = 0;
        while (len < bytes.len) : (len += 1) {
            if (bytes[len] == 0) break;
        }
        if (len == 0) return null;
        return bytes[0..len];
    }
};

// ─── Tests ──────────────────────────────────────────────────────────────────

const testing = std.testing;

test "blankUserRecord initializes new HMAC fields correctly" {
    const record = UserStorageBackend.blankUserRecord(42);

    // Verify new fields are initialized to defaults
    try testing.expectEqual(@as(u16, 0), record.hash_algorithm_len);
    try testing.expect(std.mem.eql(u8, record.hash_algorithm[0..16], &([_]u8{0} ** 16)));
    try testing.expectEqual(false, record.is_default_user);
    try testing.expectEqual(false, record.password_reset_required);
    try testing.expectEqual(@as(i64, 0), record.password_changed_at);

    // Verify existing fields still initialized correctly
    try testing.expectEqual(@as(u64, 42), record.id);
    try testing.expectEqual(true, record.is_active);
    try testing.expectEqual(false, record.is_superuser);
    try testing.expectEqual(@as(u32, 0), record.attributes_len);
}

test "blankUserRecord getHashAlgorithm returns empty for default" {
    const record = UserStorageBackend.blankUserRecord(1);
    try testing.expectEqual(@as(usize, 0), record.getHashAlgorithm().len);
}

test "persistUserWithHmac stores hmac property on graph node" {
    var store = try graph_store.GraphStore.init(testing.allocator);
    defer store.deinit();

    var backend = try UserStorageBackend.init(testing.allocator, &store);
    defer backend.deinit();

    const hmac_key = [_]u8{0xab} ** 32;
    try backend.persistUserWithHmac(1, "alice", "alice@example.com", "hashed_pw", "salt123", &hmac_key);

    // Verify user was persisted
    const user = backend.getUser(1);
    try testing.expect(user != null);
    try testing.expect(std.mem.eql(u8, user.?.getUsername(), "alice"));

    // Verify the hmac property is stored on the graph node (64 hex chars)
    const node_id = backend.user_nodes.get(1);
    try testing.expect(node_id != null);
    const hmac_prop = (try store.getNodePropertyOrError(node_id.?, "hmac"));
    try testing.expect(hmac_prop != null);
    try testing.expect(hmac_prop.? == .String);
    try testing.expectEqual(@as(usize, 64), hmac_prop.?.String.len);

    // Verify all chars are valid hex
    for (hmac_prop.?.String) |c| {
        try testing.expect((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
    }
}

test "persistUserWithHmac produces deterministic HMAC" {
    // SONNY-6484: the HMAC covers created_at/updated_at (millisecond clock),
    // so two separately created records are different input; this test used
    // to compare two such records and passed only when both persists landed
    // in the same millisecond. Determinism is: equal (key, record) gives an
    // equal HMAC, and the stored HMAC is the one chain verification
    // recomputes from the stored record.
    var store1 = try graph_store.GraphStore.init(testing.allocator);
    defer store1.deinit();
    var backend1 = try UserStorageBackend.init(testing.allocator, &store1);
    defer backend1.deinit();

    var store2 = try graph_store.GraphStore.init(testing.allocator);
    defer store2.deinit();
    var backend2 = try UserStorageBackend.init(testing.allocator, &store2);
    defer backend2.deinit();

    const hmac_key = [_]u8{0x42} ** 32;

    try backend1.persistUserWithHmac(1, "bob", "bob@example.com", "pw_hash", "saltsalt", &hmac_key);
    try backend2.persistUserWithHmac(1, "bob", "bob@example.com", "pw_hash", "saltsalt", &hmac_key);

    const record1 = backend1.getUser(1).?;
    const record2 = backend2.getUser(1).?;
    const hmac1 = (try store1.getNodePropertyOrError(backend1.user_nodes.get(1).?, "hmac")).?.String;
    const hmac2 = (try store2.getNodePropertyOrError(backend2.user_nodes.get(1).?, "hmac")).?.String;

    // The stored HMAC is the verifier's recomputation over the stored record.
    try testing.expectEqualStrings(&auth_hmac.hmacToHex(&userRecordHmac(&hmac_key, &record1)), hmac1);
    try testing.expectEqualStrings(&auth_hmac.hmacToHex(&userRecordHmac(&hmac_key, &record2)), hmac2);

    // Equal input, equal HMAC: record2 with record1's timestamps is record1.
    var record2_same_time = record2;
    record2_same_time.created_at = record1.created_at;
    record2_same_time.updated_at = record1.updated_at;
    try testing.expectEqual(userRecordHmac(&hmac_key, &record1), userRecordHmac(&hmac_key, &record2_same_time));
    try testing.expectEqualStrings(hmac1, &auth_hmac.hmacToHex(&userRecordHmac(&hmac_key, &record2_same_time)));

    // Any covered field or the key changes it.
    var tampered = record1;
    tampered.is_superuser = !tampered.is_superuser;
    try testing.expect(!std.mem.eql(u8, &userRecordHmac(&hmac_key, &record1), &userRecordHmac(&hmac_key, &tampered)));
    const other_key = [_]u8{0x43} ** 32;
    try testing.expect(!std.mem.eql(u8, &userRecordHmac(&hmac_key, &record1), &userRecordHmac(&other_key, &record1)));
}

test "loadChainRoot returns null when no chain root exists" {
    var store = try graph_store.GraphStore.init(testing.allocator);
    defer store.deinit();

    var backend = try UserStorageBackend.init(testing.allocator, &store);
    defer backend.deinit();

    const root = try backend.loadChainRoot();
    try testing.expect(root == null);
}

test "persistChainRoot creates and loadChainRoot retrieves" {
    var store = try graph_store.GraphStore.init(testing.allocator);
    defer store.deinit();

    var backend = try UserStorageBackend.init(testing.allocator, &store);
    defer backend.deinit();

    // Persist a chain root
    const chain_hash_hex = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789";
    try backend.persistChainRoot(chain_hash_hex, 5, "key-id-001");

    // Load and verify
    const root = try backend.loadChainRoot();
    try testing.expect(root != null);
    const r = root.?;
    try testing.expectEqual(@as(u64, 5), r.record_count);
    try testing.expect(r.node_id != null);
    try testing.expect(r.last_verified > 0);
    try testing.expect(std.mem.eql(u8, r.chain_hash[0..r.chain_hash_len], chain_hash_hex));
    try testing.expect(std.mem.eql(u8, r.hmac_key_id[0..r.hmac_key_id_len], "key-id-001"));
}

test "persistChainRoot updates existing chain root" {
    var store = try graph_store.GraphStore.init(testing.allocator);
    defer store.deinit();

    var backend = try UserStorageBackend.init(testing.allocator, &store);
    defer backend.deinit();

    const hash1 = "1111111111111111111111111111111111111111111111111111111111111111";
    const hash2 = "2222222222222222222222222222222222222222222222222222222222222222";

    try backend.persistChainRoot(hash1, 3, "key-v1");
    try backend.persistChainRoot(hash2, 7, "key-v2");

    const root = try backend.loadChainRoot();
    try testing.expect(root != null);
    const r = root.?;
    try testing.expectEqual(@as(u64, 7), r.record_count);
    try testing.expect(std.mem.eql(u8, r.chain_hash[0..r.chain_hash_len], hash2));
    try testing.expect(std.mem.eql(u8, r.hmac_key_id[0..r.hmac_key_id_len], "key-v2"));
}

test "new UserRecord fields persist and reload from graph" {
    var store = try graph_store.GraphStore.init(testing.allocator);
    defer store.deinit();

    var backend = try UserStorageBackend.init(testing.allocator, &store);
    defer backend.deinit();

    // Create a user and manually set new fields
    try backend.persistUser(10, "admin", "admin@db.local", "argon2hash", "randomsalt");
    var record = backend.getUser(10).?;

    // Set the new HMAC-related fields
    record.hash_algorithm_len = UserStorageBackend.copyIntoField(&record.hash_algorithm, "argon2id");
    record.is_default_user = true;
    record.password_reset_required = true;
    record.password_changed_at = 1700000000;

    // Update cache and persist to graph
    try backend.user_cache.put(10, record);
    try backend.upsertUserNode(record);

    // Verify values in the graph node
    const node_id = backend.user_nodes.get(10).?;
    const algo = (try store.getNodePropertyOrError(node_id, "hash_algorithm"));
    try testing.expect(algo != null);
    try testing.expect(std.mem.eql(u8, algo.?.String, "argon2id"));

    const default_user = (try store.getNodePropertyOrError(node_id, "is_default_user"));
    try testing.expect(default_user != null);
    try testing.expect(default_user.?.Bool == true);

    const reset_req = (try store.getNodePropertyOrError(node_id, "password_reset_required"));
    try testing.expect(reset_req != null);
    try testing.expect(reset_req.?.Bool == true);

    const pwd_changed = (try store.getNodePropertyOrError(node_id, "password_changed_at"));
    try testing.expect(pwd_changed != null);
    try testing.expectEqual(@as(i64, 1700000000), pwd_changed.?.Int);
}

// CANARY: REQ=REQ-AUTH-HMAC-002; FEATURE="UserStorageHmac"; ASPECT=Integration; STATUS=TESTED; TEST=test_persistUserWithHmac_stores_hmac; OWNER=security; UPDATED=2026-02-24
