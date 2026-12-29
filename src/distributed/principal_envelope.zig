// CANARY: REQ=REQ-GPS-DIST-002; FEATURE="GPS Distributed Envelope"; ASPECT=Serialization; STATUS=TESTED; TEST=tests/test_gps_distributed_envelope.zig; OWNER=security; UPDATED=2026-05-20
//
// principal_envelope.zig — serializes/deserializes the identity-bearing fields
// from a Principal plus the current policy_version for cluster RPCs.
//
// Design goals (GPS Phase 6, Task 6-3):
//  1. Coordinator attaches an envelope to every outbound shard request so the
//     receiving worker can reconstruct an ExecutionContext with the caller's
//     identity rather than the generic "geode-coordinator" internal principal.
//  2. The envelope is self-describing with a magic header + version byte so
//     future format extensions can be detected without breakage.
//  3. Intentionally narrow scope: only the fields that are meaningful across
//     the cluster wire (identity + policy_version). Local-only fields like
//     session_id, risk_context.ip_address, and elevation_until are NOT
//     forwarded — workers must not act on session-local context.
//
// Wire format (version 1) — little-endian throughout:
//   [4]u8   magic       "GPSP"
//   u8      version     = 1
//   u8      flags       bit 0 = has_user_id
//                       bit 1 = has_username
//                       bit 2 = has_tenant_id
//                       bit 3 = has_active_graph
//   u64     user_id     (only if has_user_id)
//   u32     username_len + []u8 username  (only if has_username)
//   u32     roles_count
//     for each role: u32 len + []u8 name
//   u32     custom_roles_count
//     for each custom_role: u32 len + []u8 name
//   u32     tenant_id_len + []u8 tenant_id  (only if has_tenant_id)
//   u32     active_graph_len + []u8 active_graph  (only if has_active_graph)
//   u64     auth_version
//   u64     policy_version
//   u8      source_tag_ordinal  (PrincipalSource enum ordinal)
//
// No shard RPC carries it: the inter-node query transports
// (query_transport.zig, enhanced_query_transport.zig) were reached by nothing
// in the server and were removed (SONNY-6279, SONNY-6563). A future
// cross-node query path would serialize() it on the coordinator and
// deserialize() it into the worker's ExecutionContext.

const std = @import("std");
const principal_mod = @import("../security/principal.zig");
const logging = @import("logging");
const log = logging.scoped("security");

// Magic bytes that identify a GPS principal envelope blob.
pub const MAGIC: [4]u8 = "GPSP".*;
// Current serialization format version.
pub const FORMAT_VERSION: u8 = 1;
/// The longest user, role, tenant or graph name in an envelope: a server keeps
/// them for the connection's life and in audit records.
pub const max_name_bytes = 255;

/// The subset of Principal fields that are meaningful across the cluster wire.
/// Workers reconstruct an ExecutionContext principal from this.
pub const PrincipalEnvelope = struct {
    user_id: ?u64,
    username: ?[]const u8,
    roles: []const []const u8,
    custom_roles: []const []const u8,
    tenant_id: ?[]const u8,
    active_graph: ?[]const u8,
    auth_version: u64,
    policy_version: u64,
    source: principal_mod.PrincipalSource,
};

/// Errors returned by deserialize().
pub const EnvelopeError = error{
    InvalidMagic,
    UnsupportedVersion,
    TruncatedEnvelope,
    InvalidSourceOrdinal,
    /// A flag bit no version-1 sender sets.
    UnknownFlags,
    /// Bytes after the last field.
    TrailingBytes,
    /// No user name, or a name of no length.
    MissingIdentity,
    /// A name of more than `max_name_bytes`.
    NameTooLong,
};

// ---------------------------------------------------------------------------
// Serialization
// ---------------------------------------------------------------------------

/// Serialize `env` into a heap-allocated byte slice owned by the caller.
/// The caller must free the slice with `allocator.free(slice)`.
pub fn serialize(allocator: std.mem.Allocator, env: PrincipalEnvelope) ![]u8 {
    // Zig 0.16: ArrayList is unmanaged; allocator is passed per-operation.
    var buf = std.ArrayList(u8){ .items = &.{}, .capacity = 0 };
    errdefer buf.deinit(allocator);

    // Magic + version
    try buf.appendSlice(allocator, &MAGIC);
    try buf.append(allocator, FORMAT_VERSION);

    // Flags byte
    var flags: u8 = 0;
    if (env.user_id != null) flags |= 0b0001;
    if (env.username != null) flags |= 0b0010;
    if (env.tenant_id != null) flags |= 0b0100;
    if (env.active_graph != null) flags |= 0b1000;
    try buf.append(allocator, flags);

    // Optional user_id
    if (env.user_id) |uid| {
        try appendU64(allocator, &buf, uid);
    }

    // Optional username
    if (env.username) |name| {
        try appendLenPrefixedSlice(allocator, &buf, name);
    }

    // roles[]
    try appendU32(allocator, &buf, @intCast(env.roles.len));
    for (env.roles) |role| {
        try appendLenPrefixedSlice(allocator, &buf, role);
    }

    // custom_roles[]
    try appendU32(allocator, &buf, @intCast(env.custom_roles.len));
    for (env.custom_roles) |role| {
        try appendLenPrefixedSlice(allocator, &buf, role);
    }

    // Optional tenant_id
    if (env.tenant_id) |tid| {
        try appendLenPrefixedSlice(allocator, &buf, tid);
    }

    // Optional active_graph
    if (env.active_graph) |graph| {
        try appendLenPrefixedSlice(allocator, &buf, graph);
    }

    // auth_version + policy_version
    try appendU64(allocator, &buf, env.auth_version);
    try appendU64(allocator, &buf, env.policy_version);

    // source ordinal
    try buf.append(allocator, @intFromEnum(env.source));

    return buf.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Deserialization
// ---------------------------------------------------------------------------

/// Deserialize a PrincipalEnvelope from `bytes`.
/// String slices inside the returned envelope are sub-slices of `bytes` — the
/// caller must keep `bytes` alive as long as the envelope is used.
/// If you need to own the strings independently, dupe them before freeing `bytes`.
pub fn deserialize(bytes: []const u8) EnvelopeError!PrincipalEnvelope {
    return deserializeInto(bytes, &static_role_buf);
}

/// `deserialize` with the caller's storage for the role names, which the
/// envelope then borrows too.
pub fn deserializeInto(bytes: []const u8, role_buf: *RoleBuffer) EnvelopeError!PrincipalEnvelope {
    var used: usize = 0;
    var r = Reader.init(bytes);

    // Magic
    const magic = try r.readBytes(4);
    if (!std.mem.eql(u8, magic, &MAGIC)) return EnvelopeError.InvalidMagic;

    // Version
    const version = try r.readByte();
    if (version != 1) return EnvelopeError.UnsupportedVersion;

    // Flags
    const flags = try r.readByte();
    if (flags & 0b1111_0000 != 0) return EnvelopeError.UnknownFlags;
    const has_user_id = (flags & 0b0001) != 0;
    const has_username = (flags & 0b0010) != 0;
    const has_tenant_id = (flags & 0b0100) != 0;
    const has_active_graph = (flags & 0b1000) != 0;

    // Optional user_id
    const user_id: ?u64 = if (has_user_id) try r.readU64() else null;

    // Optional username
    const username: ?[]const u8 = if (has_username) try r.readLenPrefixedSlice() else null;

    const roles = try readRoles(&r, role_buf, &used);
    const custom_roles = try readRoles(&r, role_buf, &used);

    // Optional tenant_id
    const tenant_id: ?[]const u8 = if (has_tenant_id) try r.readLenPrefixedSlice() else null;

    // Optional active_graph
    const active_graph: ?[]const u8 = if (has_active_graph) try r.readLenPrefixedSlice() else null;

    // auth_version + policy_version
    const auth_version = try r.readU64();
    const policy_version = try r.readU64();

    // source ordinal — safe conversion: iterate enum values instead of using
    // std.meta.intToEnum which was removed in Zig 0.16.
    const source_ord = try r.readByte();
    const source = sourceFromOrdinal(source_ord) orelse
        return EnvelopeError.InvalidSourceOrdinal;
    if (r.pos != bytes.len) return EnvelopeError.TrailingBytes;

    return .{
        .user_id = user_id,
        .username = username,
        .roles = roles,
        .custom_roles = custom_roles,
        .tenant_id = tenant_id,
        .active_graph = active_graph,
        .auth_version = auth_version,
        .policy_version = policy_version,
        .source = source,
    };
}

fn readRoles(r: *Reader, role_buf: *RoleBuffer, used: *usize) EnvelopeError![]const []const u8 {
    const start = used.*;
    const count = try r.readU32();
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        if (used.* >= role_buf.len) return EnvelopeError.TruncatedEnvelope;
        role_buf[used.*] = try r.readLenPrefixedSlice();
        used.* += 1;
    }
    return role_buf[start..used.*];
}

/// Safe byte → PrincipalSource conversion.
/// Zig 0.16 removed std.meta.intToEnum; `@enumFromInt` on an out-of-range byte
/// is undefined behaviour in ReleaseFast. This explicit switch is fail-closed.
fn sourceFromOrdinal(ord: u8) ?principal_mod.PrincipalSource {
    return switch (ord) {
        @intFromEnum(principal_mod.PrincipalSource.unattributed) => .unattributed,
        @intFromEnum(principal_mod.PrincipalSource.quic_handler) => .quic_handler,
        @intFromEnum(principal_mod.PrincipalSource.grpc_handler) => .grpc_handler,
        @intFromEnum(principal_mod.PrincipalSource.distributed_coordinator) => .distributed_coordinator,
        @intFromEnum(principal_mod.PrincipalSource.distributed_worker) => .distributed_worker,
        @intFromEnum(principal_mod.PrincipalSource.mcp_handler) => .mcp_handler,
        @intFromEnum(principal_mod.PrincipalSource.repl) => .repl,
        @intFromEnum(principal_mod.PrincipalSource.internal_service) => .internal_service,
        @intFromEnum(principal_mod.PrincipalSource.test_harness) => .test_harness,
        else => null,
    };
}

// ---------------------------------------------------------------------------
// NEW-8 / #860 — Envelope trust gate
// ---------------------------------------------------------------------------

/// Returns true ONLY when the connection was authenticated as the federation
/// cluster identity ("geode-cluster"), meaning the other end proved possession
/// of GEODE_CLUSTER_TOKEN through validateFederationAuth().
///
/// On ANY other connection — including ReadWrite or Admin users — field 4
/// (principal_envelope_bytes) MUST be ignored entirely; the handler falls
/// through to derivePrincipal() from the session-authenticated identity.
///
/// The "geode-cluster" username is RESERVED in user_management.zig (returns
/// error.ReservedUsername on CREATE USER attempts) so a regular user cannot
/// claim this identity through normal authentication paths. That reservation
/// is the security invariant that makes this name check sufficient.
///
/// The envelope carries no MAC of its own. It needs none: it travels inside a
/// TLS connection whose HELLO proved the cluster token, so nobody else can
/// change it on the way, and whoever holds the token could sign any envelope
/// (docs/CLUSTER_WRITES.md, "Requests forwarded for a user").
// CANARY: REQ=REQ-NEW8-ENVELOPE-TRUST; FEATURE="EnvelopeTrustGate"; ASPECT=PureFunction; STATUS=TESTED; TEST=tests/test_new8_envelope_trust.zig; OWNER=security; UPDATED=2026-06-26
pub fn shouldTrustEnvelope(authenticated_user: ?[]const u8) bool {
    const u = authenticated_user orelse return false;
    return std.mem.eql(u8, u, "geode-cluster");
}

// CANARY: REQ=REQ-AUDIT-FORWARDED-IDENTITY; FEATURE="EnvelopeTrustGate"; ASPECT=DamagedEnvelopeRefused; STATUS=TESTED; TEST=tests/test_audit_forwarded_identity.zig; OWNER=security; UPDATED=2026-12-23
/// Whom a request on `connection_user`'s connection runs as, by ExecuteRequest
/// field 4 (`bytes`): null for the connection's own user, else the user a
/// cluster peer forwards. The QUIC and the gRPC handler both ask here, before
/// anything of the request runs.
///
/// Only a request without the field is the peer's own. With the field present,
/// empty bytes included, it is a forwarded user's, and an envelope that is not
/// whole is an error: the request must be refused, never run with the peer's
/// rights. On any other connection the field is not read (NEW-8).
///
/// The result borrows from `bytes` and `role_buf`.
pub fn forwardedPrincipal(connection_user: ?[]const u8, bytes: ?[]const u8, role_buf: *RoleBuffer) EnvelopeError!?principal_mod.Principal {
    if (!shouldTrustEnvelope(connection_user)) return null;
    const env = try deserializeInto(bytes orelse return null, role_buf);
    // A principal without a name would count as the connection's user in places
    // (`match_operations.rlsUsername`).
    const username = env.username orelse return EnvelopeError.MissingIdentity;
    if (username.len == 0) return EnvelopeError.MissingIdentity;
    if (env.tenant_id) |t| if (t.len == 0) return EnvelopeError.MissingIdentity;
    if (env.active_graph) |g| if (g.len == 0) return EnvelopeError.MissingIdentity;
    var p = toPrincipal(&env);
    // GPS rules can tell a forwarded request from a direct one.
    p.source = .distributed_worker;
    return p;
}

pub const refused_code = "28000";
pub const refused_message = "The forwarded identity is damaged, incomplete or has a name of over 255 bytes; the request was not run";

/// The audit record of a request refused for `err`.
pub fn auditRefusal(allocator: std.mem.Allocator, connection_user: ?[]const u8, err: EnvelopeError) void {
    log.warn("A cluster peer's request was refused: its forwarded identity is not whole", &.{logging.Attr.string("error", @errorName(err))});
    @import("../security/audit.zig").logSecurityGraphEvent(allocator, .{
        .event_type = .authentication_failure,
        .action = "FORWARDED_IDENTITY",
        .username = connection_user orelse "",
        .details = @errorName(err),
        .result_failure = true,
    });
}

// ---------------------------------------------------------------------------
// Conversion helpers: Principal → PrincipalEnvelope and back
// ---------------------------------------------------------------------------

/// Build an envelope from a live Principal and the current policy_version.
/// All slice fields are borrowed from `p` — the envelope is only valid while
/// `p` is alive.
pub fn fromPrincipal(p: *const principal_mod.Principal, policy_version: u64) PrincipalEnvelope {
    return .{
        .user_id = p.user_id,
        .username = p.username,
        .roles = p.roles,
        .custom_roles = p.custom_roles,
        .tenant_id = p.tenant_id,
        .active_graph = p.active_graph,
        .auth_version = p.auth_version,
        .policy_version = policy_version,
        .source = p.source,
    };
}

/// Reconstruct a Principal from an envelope on the worker side.
/// All slice fields are borrowed from `env` (which in turn borrows from the
/// raw bytes passed to deserialize()). The caller must not free `env`'s
/// backing buffer while the returned Principal is in use.
pub fn toPrincipal(env: *const PrincipalEnvelope) principal_mod.Principal {
    return .{
        .user_id = env.user_id,
        .username = env.username,
        .session_id = null, // session-local, not forwarded
        .tenant_id = env.tenant_id,
        .active_graph = env.active_graph,
        .roles = env.roles,
        .custom_roles = env.custom_roles,
        .auth_method = .anonymous, // not forwarded; worker only needs identity
        .auth_version = env.auth_version,
        .mfa_state = .none, // session-local
        .elevation_until = null, // session-local
        .api_key_id = null, // not forwarded
        .certificate_subject = null, // not forwarded
        .risk_context = principal_mod.RiskContext.unknown,
        .attributes = principal_mod.AttributeMap.emptySentinel(),
        .source = env.source,
    };
}

// ---------------------------------------------------------------------------
// Internal helpers
// ---------------------------------------------------------------------------

fn appendU32(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), v: u32) !void {
    var tmp: [4]u8 = undefined;
    std.mem.writeInt(u32, &tmp, v, .little);
    try buf.appendSlice(allocator, &tmp);
}

fn appendU64(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), v: u64) !void {
    var tmp: [8]u8 = undefined;
    std.mem.writeInt(u64, &tmp, v, .little);
    try buf.appendSlice(allocator, &tmp);
}

fn appendLenPrefixedSlice(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), s: []const u8) !void {
    try appendU32(allocator, buf, @intCast(s.len));
    try buf.appendSlice(allocator, s);
}

/// Cursor-based reader over a byte slice. Returns TruncatedEnvelope on short reads.
const Reader = struct {
    data: []const u8,
    pos: usize,

    fn init(data: []const u8) Reader {
        return .{ .data = data, .pos = 0 };
    }

    fn readBytes(self: *Reader, n: usize) EnvelopeError![]const u8 {
        if (n > self.data.len - self.pos) return EnvelopeError.TruncatedEnvelope;
        const slice = self.data[self.pos .. self.pos + n];
        self.pos += n;
        return slice;
    }

    fn readByte(self: *Reader) EnvelopeError!u8 {
        const b = try self.readBytes(1);
        return b[0];
    }

    fn readU32(self: *Reader) EnvelopeError!u32 {
        const b = try self.readBytes(4);
        return std.mem.readInt(u32, b[0..4], .little);
    }

    fn readU64(self: *Reader) EnvelopeError!u64 {
        const b = try self.readBytes(8);
        return std.mem.readInt(u64, b[0..8], .little);
    }

    fn readLenPrefixedSlice(self: *Reader) EnvelopeError![]const u8 {
        const name = try self.readBytes(try self.readU32());
        return if (name.len > max_name_bytes) EnvelopeError.NameTooLong else name;
    }
};

// Far more roles than a principal has; an envelope with more is refused.
const MAX_ROLES_STATIC = 64;
pub const RoleBuffer = [MAX_ROLES_STATIC][]const u8;
/// `deserialize`'s: the roles it returns are valid until the thread's next call.
threadlocal var static_role_buf: RoleBuffer = undefined;

/// Nothing to do since `deserialize` keeps no state between calls; tests call it.
pub fn resetStaticRoleBuffer() void {}
