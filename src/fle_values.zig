// CANARY: REQ=REQ-AUDIT-GS1-FLE-TYPED-VALUES; FEATURE="FieldLevelEncryption"; ASPECT=TypedValueEnvelopes; STATUS=TESTED; TEST=tests/test_audit_fle_types_labels.zig; OWNER=security; UPDATED=2026-12-22
// CANARY: REQ=REQ-AUDIT-GS2-FLE-GOVERNING-LABEL; FEATURE="FieldLevelEncryption"; ASPECT=GoverningLabel; STATUS=TESTED; TEST=tests/test_audit_fle_types_labels.zig; OWNER=security; UPDATED=2026-12-22
//! Field-level encryption of a stored property value, whatever its type and
//! whatever labels its node carries (audit 2026-12-22, GS-1 and GS-2). The
//! one place that decides how a value is sealed and who reads it; the keys,
//! the AEAD and the catalog are `fle_integration`'s.
//!
//! Which label governs, that is, whose readers may read the value.
//!   1. The label a stored value was sealed under governs it for as long as
//!      the node has that label and the label configures the field, also when
//!      the value is rewritten. Labels added or removed later change neither
//!      who may read the stored value nor whether it can be read: adding one
//!      never hands a value to other readers.
//!   2. The first value of a property (or one written when the governing
//!      label is gone) is sealed under the bytewise-smallest of the node's
//!      labels that configures the field (an edge: its type), so the order
//!      the labels were written in does not matter.
//!   3. A value stored in plaintext when a label arrives that configures the
//!      field is sealed under a configured label the node already had, by
//!      rule 2, and only without one under the arriving label.
//! When the governing label is removed the stored value stays sealed under it
//! and readable by its roles alone; the next value written follows rule 2
//! over the labels the node still has. With none that configures the field
//! left, that next value is not protected and is stored as written.
//!
//! How it is stored. A string's envelope is the one it always was
//! (`recordIdentity`, the label as the schema). Any other type is encoded
//! with the property codec, sealed under the record id "<id>;typed"
//! ("edge_<id>;typed"), which no string envelope uses, and stored as a string
//! property holding the envelope; it is decoded to its own type for a role
//! that may read it. NULL is not sealed (a null property is absent).
//!
//! How it is read. The envelope does not name its label, so a reader tries
//! the types that encrypt the field, the record's own labels first; the AEAD
//! tells which one sealed it.

const std = @import("std");
const fle_integration = @import("fle_integration.zig");
const graph_store = @import("graph_store.zig");
const graph_storage_adapter = @import("storage/graph_storage_adapter.zig");
const property_codec = @import("property_value_codec.zig");
const value_types = @import("value_types.zig");

const PropertyValue = graph_store.PropertyValue;
const Value = value_types.Value;
pub const ReadError = fle_integration.FleReadError;

pub const redacted = "[REDACTED]";

/// The most bytes one envelope seals (`fle_aead`): a string's bytes, or
/// another value's encoding.
pub const max_value_bytes = 64 * 1024;

/// Whose property a value is.
pub const Owner = struct {
    kind: fle_integration.EntityKind,
    /// A node's labels, or an edge's type alone.
    labels: []const []const u8,
    id: u64,
    tenant: []const u8,
    /// Labels the node takes with the write (rule 3).
    arriving: []const []const u8 = &.{},
    /// A node's stored properties: which label governs the value replaced
    /// (rule 1). Null: not known, no value is replaced.
    stored: ?*const graph_store.CompactPropertyMap = null,
};

pub fn nodeOwner(node: *const graph_store.Node) Owner {
    return .{ .kind = .node, .labels = node.labels, .id = node.id, .tenant = node.tenant_id, .stored = &node.properties };
}

/// Borrows `edge.label`'s slot: `edge` must outlive the owner.
pub fn edgeOwner(edge: *const graph_store.Edge) Owner {
    return .{ .kind = .edge, .labels = (&edge.label)[0..1], .id = edge.id, .tenant = edge.tenant_id };
}

// CANARY: REQ=REQ-AUDIT-FLE-SCAN-TENANT; FEATURE="FieldLevelEncryption"; ASPECT=EngineDirectOwnerTenant; STATUS=TESTED; TEST=tests/test_audit_fle_migrate_graph.zig; OWNER=security; UPDATED=2026-12-24
/// The tenant of the node at `slot_id`, for a read that builds the node from
/// the engine: its sealed values open under that tenant only. Owned by
/// `allocator`, or the static default (`freeTenant` tells them apart), which
/// it is without a read while no field is encrypted.
pub fn engineNodeTenant(allocator: std.mem.Allocator, adapter: *graph_storage_adapter.StorageAdapter, graph_name: []const u8, slot_id: u64) ![]const u8 {
    if (!fle_integration.hasEncryptedFields()) return graph_store.DEFAULT_TENANT_ID;
    return ownedTenant(allocator, try adapter.getNodeProperty(graph_name, slot_id, graph_store.INTERNAL_TENANT_ID_PROPERTY_KEY, allocator));
}

/// `engineNodeTenant` of a relationship, by its source node's slot.
pub fn engineEdgeTenant(allocator: std.mem.Allocator, adapter: *graph_storage_adapter.StorageAdapter, graph_name: []const u8, from_slot: u64, edge_slot: u64) ![]const u8 {
    if (!fle_integration.hasEncryptedFields()) return graph_store.DEFAULT_TENANT_ID;
    return ownedTenant(allocator, try adapter.getEdgeProperty(graph_name, from_slot, edge_slot, graph_store.INTERNAL_TENANT_ID_PROPERTY_KEY, allocator));
}

fn ownedTenant(allocator: std.mem.Allocator, tag: anytype) ![]const u8 {
    const stored = tag orelse return graph_store.DEFAULT_TENANT_ID;
    defer graph_storage_adapter.freeOwnedStorageProperty(allocator, stored);
    if (stored != .string or std.mem.eql(u8, stored.string, graph_store.DEFAULT_TENANT_ID)) return graph_store.DEFAULT_TENANT_ID;
    return allocator.dupe(u8, stored.string);
}

pub fn freeTenant(allocator: std.mem.Allocator, tenant: []const u8) void {
    if (tenant.ptr != graph_store.DEFAULT_TENANT_ID.ptr) allocator.free(tenant);
}

/// The bytewise-smallest of `labels` that configures `field` (rule 2), or
/// null when none does. A catalog that cannot be read configures every
/// field of every label (fail-secure).
pub fn governingLabel(labels: []const []const u8, field: []const u8) ?[]const u8 {
    if (!fle_integration.hasEncryptedFields()) return null;
    var best: ?[]const u8 = null;
    for (labels) |label| {
        if (best) |b| if (!std.mem.lessThan(u8, label, b)) continue;
        if (fle_integration.fieldRequiresEncryption(label, field)) best = label;
    }
    return best;
}

/// A value as it is to be stored; `owned` is the envelope, when one was made.
pub const Sealed = struct {
    value: PropertyValue,
    owned: ?[]const u8 = null,

    pub fn deinit(self: Sealed, allocator: std.mem.Allocator) void {
        if (self.owned) |buf| allocator.free(buf);
    }
};

/// The label the next value of `field` is sealed under, or null: it is not
/// protected. A value replaced is opened only when two labels compete.
fn sealingLabel(owner: Owner, allocator: std.mem.Allocator, field: []const u8) !?[]const u8 {
    const smallest = governingLabel(owner.labels, field) orelse return governingLabel(owner.arriving, field);
    const competing = for (owner.labels) |l| {
        if (!std.mem.eql(u8, l, smallest) and fle_integration.fieldRequiresEncryption(l, field)) break true;
    } else false;
    if (!competing) return smallest;
    const old = (owner.stored orelse return smallest).get(field) orelse return smallest;
    if (old != .String or !looksSealed(old.String)) return smallest;
    var types: Types = undefined;
    try types.load(allocator, field);
    defer types.deinit(allocator);
    // One that does not decrypt has no readers to keep.
    const opened = (open(allocator, owner, field, old.String, &types) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FleDecryptionFailed => return smallest,
    }) orelse return smallest;
    defer opened.deinit(allocator);
    for (owner.labels) |l| if (std.mem.eql(u8, l, opened.type_name)) return l;
    return smallest;
}

/// What is stored for `value`: `value` itself when no label of the record
/// configures the field, or when it is this record's envelope already
/// (authenticated, not judged by shape: the executor sealed it, or an undo,
/// a replay or a migration writes stored bytes back); else its envelope under
/// the label that governs (see above). An error means the value must not be
/// stored.
pub fn seal(allocator: std.mem.Allocator, owner: Owner, field: []const u8, value: PropertyValue) !Sealed {
    if (value == .Null) return .{ .value = value };
    if (governingLabel(owner.labels, field) == null and governingLabel(owner.arriving, field) == null) return .{ .value = value };
    if (try isSealed(allocator, owner, field, value)) return .{ .value = value };
    const label = (try sealingLabel(owner, allocator, field)) orelse return .{ .value = value };
    const envelope = switch (value) {
        .String => |s| blk: {
            if (s.len > max_value_bytes) return error.FleValueTooLarge;
            break :blk try fle_integration.encryptStoredString(allocator, owner.kind, label, field, s, owner.id, owner.tenant);
        },
        else => blk: {
            const encoded = try encodeTyped(allocator, value);
            defer wipe(allocator, encoded);
            if (encoded.len > max_value_bytes) return error.FleValueTooLarge;
            var buf: [record_id_len]u8 = undefined;
            const ident = typedIdentity(&buf, owner, label);
            const out = try fle_integration.encryptFieldIfNeeded(.{
                .tenant_id = ident.tenant_id,
                .schema_name = ident.schema_name,
                .allocator = allocator,
            }, label, field, encoded, ident.record_id);
            // The field was unconfigured meanwhile.
            if (out.ptr == encoded.ptr) return .{ .value = value };
            break :blk out;
        },
    };
    if (value == .String and envelope.ptr == value.String.ptr) return .{ .value = value };
    justSealed(owner, field, envelope);
    return .{ .value = .{ .String = envelope }, .owned = envelope };
}

/// Envelopes this thread made, by a keyed digest: the store's setter gets
/// what the executor sealed a moment ago and need not decrypt it to know it.
threadlocal var t_sealed: [8]?[16]u8 = @splat(null);
threadlocal var t_sealed_next: usize = 0;
var digest_key: [16]u8 = undefined;
var digest_key_state: std.atomic.Value(u8) = .init(0);

fn sealedDigest(owner: Owner, field: []const u8, envelope: []const u8) ?[16]u8 {
    if (digest_key_state.load(.acquire) != 2) {
        if (digest_key_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) != null) return null;
        std.Io.Threaded.global_single_threaded.io().random(&digest_key);
        digest_key_state.store(2, .release);
    }
    var h = std.crypto.auth.siphash.SipHash128(2, 4).init(&digest_key);
    var head: [17]u8 = undefined;
    head[0] = @intFromEnum(owner.kind);
    std.mem.writeInt(u64, head[1..9], owner.id, .little);
    std.mem.writeInt(u64, head[9..17], fle_integration.catalogGeneration(), .little);
    h.update(&head);
    for ([_][]const u8{ owner.tenant, field, envelope }) |part| {
        h.update(&std.mem.toBytes(part.len));
        h.update(part);
    }
    var out: [16]u8 = undefined;
    h.final(&out);
    return out;
}

fn justSealed(owner: Owner, field: []const u8, envelope: []const u8) void {
    t_sealed[t_sealed_next] = sealedDigest(owner, field, envelope) orelse return;
    t_sealed_next = (t_sealed_next + 1) % t_sealed.len;
}

/// Is `value` this record's sealed `field`, under any type that encrypts it?
pub fn isSealed(allocator: std.mem.Allocator, owner: Owner, field: []const u8, value: PropertyValue) !bool {
    if (value != .String or !looksSealed(value.String)) return false;
    // Exactly the envelope: bytes after it would be stored in the clear.
    if (value.String.len != envelopeLen(value.String)) return false;
    if (sealedDigest(owner, field, value.String)) |d| {
        for (t_sealed) |known| if (known) |k| if (std.mem.eql(u8, &k, &d)) return true;
    }
    const opened = try openStored(allocator, owner, field, value.String) orelse return false;
    opened.deinit(allocator);
    return true;
}

/// Does `envelope`, this record's sealed `field`, hold `value`? Null when it
/// cannot be opened as this record's.
pub fn envelopeHolds(allocator: std.mem.Allocator, owner: Owner, field: []const u8, envelope: []const u8, value: PropertyValue) !?bool {
    const opened = try openStored(allocator, owner, field, envelope) orelse return null;
    defer opened.deinit(allocator);
    if (!opened.typed) return value == .String and std.mem.eql(u8, value.String, opened.plain);
    if (value == .String or value == .Null) return false;
    const encoded = encodeTyped(allocator, value) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return false,
    };
    defer wipe(allocator, encoded);
    return std.mem.eql(u8, encoded, opened.plain);
}

/// `openStored`'s value of an envelope that holds this record's envelope of
/// the field again: an older build's `migrateEncrypt` sealed the ones it did
/// not know as strings. The caller frees it.
pub fn innerEnvelope(allocator: std.mem.Allocator, owner: Owner, field: []const u8, value: PropertyValue) !?[]u8 {
    if (value != .String or !looksSealed(value.String)) return null;
    const outer = try openStored(allocator, owner, field, value.String) orelse return null;
    if (!outer.typed and try isSealed(allocator, owner, field, .{ .String = outer.plain })) return @constCast(outer.plain);
    outer.deinit(allocator);
    return null;
}

// CANARY: REQ=REQ-AUDIT-FLE-REMOVE-NEEDS-ROLE; FEATURE="FieldLevelEncryption"; ASPECT=RemovalAuthorization; STATUS=TESTED; TEST=tests/test_audit_fle_label_removal.zig; OWNER=security; UPDATED=2026-12-22
/// May the requesting principal take the stored value of `field` away from
/// the node? Afterwards the next value follows rule 2, so it may be stored in
/// plaintext or go to another label's readers: only a role from the visibility
/// list of the present value's field decides that (`FleRemovalNotPermitted`).
/// GPS decrypt_field is not asked: a removal reveals nothing. A value no label
/// protects is free.
pub fn checkRemoval(allocator: std.mem.Allocator, owner: Owner, field: []const u8, stored: PropertyValue) (ReadError || error{FleRemovalNotPermitted})!void {
    if (!fle_integration.hasEncryptedFields() or stored == .Null) return;
    if (!fle_integration.catalogReadable()) return error.FleCatalogUnavailable;
    if (stored == .String and looksSealed(stored.String)) sealed: {
        var types: Types = undefined;
        try types.load(allocator, field);
        defer types.deinit(allocator);
        const opened = open(allocator, owner, field, stored.String, &types) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Undecided which type it is: the node's own label decides.
            error.FleDecryptionFailed => break :sealed,
        } orelse break :sealed;
        defer opened.deinit(allocator);
        if (!fle_integration.roleListed(opened.type_name, field)) return error.FleRemovalNotPermitted;
        return;
    }
    const governing = governingLabel(owner.labels, field) orelse return;
    if (!fle_integration.roleListed(governing, field)) return error.FleRemovalNotPermitted;
}

/// May the requesting principal take `label` away from the node? That ends the
/// protection of every field the label encrypts, whether or not the node holds
/// a value: the next one may be stored in plaintext, for everybody. So it needs
/// what reading them all needs, GPS decrypt_field included (`checkRemoval`
/// does not). A label the node does not have is free.
pub fn checkLabelRemoval(node: *const graph_store.Node, label: []const u8) error{ FleCatalogUnavailable, FleRemovalNotPermitted }!void {
    if (!fle_integration.hasEncryptedFields()) return;
    for (node.labels) |l| {
        if (std.mem.eql(u8, l, label)) break;
    } else return;
    if (!fle_integration.catalogReadable()) return error.FleCatalogUnavailable;
    if (!fle_integration.mayReadType(label)) return error.FleRemovalNotPermitted;
}

/// `checkRemoval` of the node's `key`, if it has one.
pub fn checkValueRemoval(allocator: std.mem.Allocator, node: *const graph_store.Node, key: []const u8) !void {
    if (!fle_integration.fieldEncryptedInAnyType(key)) return;
    if (node.properties.get(key)) |stored| try checkRemoval(allocator, nodeOwner(node), key, stored);
}

/// Fields `warnUnprotected` named, by hash.
var warned_fields: [128]std.atomic.Value(u64) = @splat(.init(0));

/// A value of `field`, which some label encrypts, is stored as written: no
/// label of its node configures it. Said once per field.
pub fn warnUnprotected(field: []const u8) void {
    const h = std.hash.Wyhash.hash(0, field) | 1;
    for (&warned_fields) |*slot| {
        const seen = slot.load(.monotonic);
        if (seen == h) return;
        if (seen != 0) continue;
        const raced = slot.cmpxchgStrong(0, h, .monotonic, .monotonic) orelse {
            std.log.warn("SECURITY: a value of property '{s}', which is FLE-encrypted for some labels, was stored unencrypted: no label of its node configures it (said once per property)", .{field});
            return;
        };
        if (raced == h) return;
    }
}

/// The value `data` seals, or null: it is not this record's, or it cannot be
/// decided (no key; the caller seals it, or fails to).
fn openStored(allocator: std.mem.Allocator, owner: Owner, field: []const u8, data: []const u8) !?OpenedOwned {
    var types: Types = undefined;
    try types.load(allocator, field);
    defer types.deinit(allocator);
    const opened = open(allocator, owner, field, data, &types) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FleDecryptionFailed => return null,
    } orelse return null;
    return .{ .plain = opened.plain, .typed = opened.typed };
}

/// `Opened` without the type, which the candidates own.
const OpenedOwned = struct {
    plain: []const u8,
    typed: bool,

    fn deinit(self: OpenedOwned, allocator: std.mem.Allocator) void {
        wipe(allocator, self.plain);
    }
};

/// A property as the requesting principal may see it. `owned`: `value` was
/// allocated by the read (a decrypted value, or "[REDACTED]"); otherwise it
/// is the stored value itself.
pub const Read = struct {
    value: PropertyValue,
    owned: bool = false,

    pub fn deinit(self: Read, allocator: std.mem.Allocator) void {
        if (self.owned) property_codec.freePropertyValue(allocator, self.value);
    }
};

/// The one read policy of a stored property (SONNY-6327, for every type):
///   * no FLE field configured: the stored value, lock-free;
///   * a value no type protects: the stored value;
///   * sealed: decrypted, with its own type, for a role that may read the
///     field of the type it was sealed under; bytes that should decrypt and
///     do not are `FleDecryptionFailed`;
///   * stored in plaintext though a label of the record configures the field
///     (written before that; `migrateEncrypt` seals it): the value, for a role
///     that may read it;
///   * otherwise "[REDACTED]", or `SearchNotPermitted` for a searchable field.
pub fn read(allocator: std.mem.Allocator, owner: Owner, field: []const u8, stored: PropertyValue) ReadError!Read {
    if (!fle_integration.hasEncryptedFields() or stored == .Null) return .{ .value = stored };
    if (!fle_integration.catalogReadable()) return error.FleCatalogUnavailable;

    const governing = governingLabel(owner.labels, field);
    const sealed = stored == .String and looksSealed(stored.String);
    if (!sealed) {
        const label = governing orelse return .{ .value = stored };
        if (fle_integration.mayReadPlaintext(label, field)) return .{ .value = stored };
        return refuse(allocator, label, field);
    }

    var types: Types = undefined;
    try types.load(allocator, field);
    defer types.deinit(allocator);
    // A role none of the types admits needs no key to be refused.
    var any_allowed = false;
    for (0..types.len) |i| any_allowed = any_allowed or fle_integration.mayReadPlaintext(types.name(i), field);
    if (!any_allowed) if (governing) |label| return refuse(allocator, label, field);

    const opened = try open(allocator, owner, field, stored.String, &types) orelse {
        // Bytes that only look like an envelope.
        const label = governing orelse return .{ .value = stored };
        if (!fle_integration.mayReadPlaintext(label, field)) return refuse(allocator, label, field);
        std.log.warn("SECURITY: FLE field {s}.{s} could not be decrypted; the read is refused", .{ label, field });
        return error.FleDecryptionFailed;
    };
    if (!fle_integration.mayReadPlaintext(opened.type_name, field)) {
        opened.deinit(allocator);
        return refuse(allocator, opened.type_name, field);
    }
    if (!opened.typed) return .{ .value = .{ .String = opened.plain }, .owned = true };
    defer wipe(allocator, opened.plain);
    const value = property_codec.decodePropertyValue(allocator, opened.plain) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.FleDecryptionFailed,
    };
    return .{ .value = value, .owned = true };
}

/// `read` for a whole-entity encoding (RETURN n, a path, `properties()`, map
/// projection, JSON): a field the principal may not read is "[REDACTED]"
/// there, searchable or not.
pub fn readForEntity(allocator: std.mem.Allocator, owner: Owner, field: []const u8, stored: PropertyValue) ReadError!Read {
    return read(allocator, owner, field, stored) catch |err| switch (err) {
        error.SearchNotPermitted => .{ .value = .{ .String = try allocator.dupe(u8, redacted) }, .owned = true },
        else => err,
    };
}

/// `read` as an evaluator value. A stored string is borrowed; everything else
/// is allocated from `allocator`.
pub fn readValueView(allocator: std.mem.Allocator, owner: Owner, field: []const u8, stored: PropertyValue) ReadError!Value {
    const r = try read(allocator, owner, field, stored);
    return toValue(allocator, r, false);
}

/// `readForEntity` as an evaluator value `allocator` owns.
pub fn readEntityValue(allocator: std.mem.Allocator, owner: Owner, field: []const u8, stored: PropertyValue) ReadError!Value {
    const r = try readForEntity(allocator, owner, field, stored);
    return toValue(allocator, r, true);
}

fn toValue(allocator: std.mem.Allocator, r: Read, own: bool) error{OutOfMemory}!Value {
    if (r.value == .String and (r.owned or !own)) return .{ .Str = r.value.String };
    defer r.deinit(allocator);
    return property_codec.propertyValueToProjectedValue(allocator, r.value) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // A stored array the codec cannot project reads as null, as a member
        // read of one always did.
        else => .{ .Null = {} },
    };
}

fn refuse(allocator: std.mem.Allocator, type_name: []const u8, field: []const u8) ReadError!Read {
    if (fle_integration.fieldSearchable(type_name, field)) return error.SearchNotPermitted;
    return .{ .value = .{ .String = try allocator.dupe(u8, redacted) }, .owned = true };
}

fn wipe(allocator: std.mem.Allocator, buf: []const u8) void {
    std.crypto.secureZero(u8, @constCast(buf));
    allocator.free(buf);
}

/// Envelope-shaped (`fle_aead.EnvelopeV1`: a 35-byte header that ends in the
/// ciphertext's length; no key): only such a string can be sealed.
pub fn looksSealed(data: []const u8) bool {
    return data.len >= 35 and envelopeLen(data) <= data.len;
}

fn envelopeLen(data: []const u8) usize {
    return 35 + @as(usize, std.mem.readInt(u32, data[31..35], .little));
}

/// The property codec's bytes of a non-string value, refused unless they
/// decode to the same value: what is sealed must come back.
fn encodeTyped(allocator: std.mem.Allocator, value: PropertyValue) ![]u8 {
    const encoded = try property_codec.encodePropertyValue(allocator, value);
    errdefer wipe(allocator, encoded);
    const back = property_codec.decodePropertyValue(allocator, encoded) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.FleValueNotEncodable,
    };
    defer property_codec.freePropertyValue(allocator, back);
    if (std.meta.activeTag(back) != std.meta.activeTag(value)) return error.FleValueNotEncodable;
    if (value == .ExtValue and std.meta.activeTag(back.ExtValue) != std.meta.activeTag(value.ExtValue)) return error.FleValueNotEncodable;
    const again = try property_codec.encodePropertyValue(allocator, back);
    defer wipe(allocator, again);
    if (!std.mem.eql(u8, encoded, again)) return error.FleValueNotEncodable;
    return encoded;
}

/// "edge_" + a u64 + ";typed".
const record_id_len = 32;

fn typedIdentity(buf: *[record_id_len]u8, owner: Owner, type_name: []const u8) fle_integration.Identity {
    return .{
        .tenant_id = owner.tenant,
        .schema_name = type_name,
        .record_id = switch (owner.kind) {
            .node => std.fmt.bufPrint(buf, "{d};typed", .{owner.id}),
            .edge => std.fmt.bufPrint(buf, "edge_{d};typed", .{owner.id}),
        } catch unreachable, // error-policy: D — 31 bytes at most.
    };
}

/// The types that encrypt a field, bytewise sorted, as the catalog has them
/// now. Kept per thread until the catalog changes, so a read of a sealed
/// value neither takes the list from the catalog again nor allocates; more
/// types, or longer names, than fit are copied for each read.
const Types = struct {
    len: usize,
    ends: [max]u16,
    bytes: [768]u8,
    /// Set when they do not fit.
    copied: ?[][]u8,

    const max = 16;
    const Cache = struct {
        generation: u64 = 0,
        valid: bool = false,
        field: [128]u8 = undefined,
        field_len: usize = 0,
        types: Types = undefined,
    };
    threadlocal var cache: Cache = .{};

    fn load(self: *Types, allocator: std.mem.Allocator, field: []const u8) ReadError!void {
        const c = &cache;
        // Before the list is read: a change after it is seen by the next load.
        const generation = fle_integration.catalogGeneration();
        if (c.valid and c.generation == generation and std.mem.eql(u8, c.field[0..c.field_len], field)) {
            self.* = c.types;
            return;
        }
        const list = try fle_integration.typesEncryptingField(allocator, field);
        std.mem.sort([]u8, list, {}, struct {
            fn lt(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        self.copied = list;
        self.len = list.len;
        var total: usize = 0;
        for (list) |t| total += t.len;
        if (list.len > max or total > self.bytes.len) return;
        var at: usize = 0;
        for (list, 0..) |t, i| {
            @memcpy(self.bytes[at..][0..t.len], t);
            at += t.len;
            self.ends[i] = @intCast(at);
        }
        self.deinit(allocator);
        self.copied = null;
        if (field.len > c.field.len) return;
        @memcpy(c.field[0..field.len], field);
        c.field_len = field.len;
        c.types = self.*;
        c.generation = generation;
        c.valid = true;
    }

    fn name(self: *const Types, i: usize) []const u8 {
        if (self.copied) |list| return list[i];
        return self.bytes[if (i == 0) 0 else self.ends[i - 1]..self.ends[i]];
    }

    fn deinit(self: *Types, allocator: std.mem.Allocator) void {
        const list = self.copied orelse return;
        for (list) |t| allocator.free(t);
        allocator.free(list);
    }
};

const Opened = struct {
    /// Borrowed from the candidates.
    type_name: []const u8,
    plain: []const u8,
    typed: bool,

    fn deinit(self: Opened, allocator: std.mem.Allocator) void {
        wipe(allocator, self.plain);
    }
};

/// Decrypt `data` as this record's `field` under the type that sealed it (the
/// record's own labels are tried first), or null when none of `types` did. No
/// role is checked. `FleDecryptionFailed`: it could not be decided (no key).
fn open(allocator: std.mem.Allocator, owner: Owner, field: []const u8, data: []const u8, types: *const Types) error{ OutOfMemory, FleDecryptionFailed }!?Opened {
    var undecided = false;
    for ([_]bool{ true, false }) |own| for (0..types.len) |ti| {
        const t = types.name(ti);
        const is_own = for (owner.labels) |l| {
            if (std.mem.eql(u8, l, t)) break true;
        } else false;
        if (own != is_own) continue;
        var bufs: [3][record_id_len]u8 = undefined;
        var idents: [3]fle_integration.Identity = undefined;
        idents[0] = fle_integration.recordIdentity(&bufs[0], owner.kind, t, owner.id, owner.tenant);
        idents[1] = typedIdentity(&bufs[1], owner, t);
        var n: usize = 2;
        if (fle_integration.requestTenantIdentity(&bufs[n], owner.kind, t, owner.id, owner.tenant)) |ident| {
            idents[n] = ident;
            n += 1;
        }
        for (idents[0..n], 0..) |ident, i| {
            if (try openAs(allocator, ident, t, field, data, &undecided)) |plain| return .{ .type_name = t, .plain = plain, .typed = i == 1 };
        }
    };
    // The graph store's identity before SONNY-6335 names no type: the value
    // was sealed because the record's first label configured the field.
    if (types.len > 0) {
        var buf: [record_id_len]u8 = undefined;
        const ident = fle_integration.legacyStoreIdentity(&buf, owner.kind, owner.id);
        const first = if (owner.labels.len > 0) owner.labels[0] else "";
        const t = for (0..types.len) |i| {
            if (std.mem.eql(u8, types.name(i), first)) break types.name(i);
        } else types.name(0);
        if (try openAs(allocator, ident, t, field, data, &undecided)) |plain| return .{ .type_name = t, .plain = plain, .typed = false };
    }
    if (undecided) return error.FleDecryptionFailed;
    return null;
}

fn openAs(allocator: std.mem.Allocator, ident: fle_integration.Identity, type_name: []const u8, field: []const u8, data: []const u8, undecided: *bool) error{OutOfMemory}!?[]const u8 {
    const ctx = fle_integration.EncryptionContext{ .tenant_id = ident.tenant_id, .schema_name = ident.schema_name, .allocator = allocator };
    const plain = fle_integration.decryptFieldIfNeeded(ctx, type_name, field, data, ident.record_id, false) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.AEADAuthFailed, error.InvalidAlg => return null,
        else => {
            undecided.* = true;
            return null;
        },
    };
    if (plain.ptr == data.ptr and plain.len == data.len) return null;
    return plain;
}
