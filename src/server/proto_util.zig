// CANARY: REQ=REQ-PERF-PROTO-ARENA-001; FEATURE="ArenaProtoSerialization"; ASPECT=DataPageSerialization; STATUS=TESTED; OWNER=engine; UPDATED=2026-02-17
const std = @import("std");
const schema = @import("schema");
// Use relative imports since this file is part of the geode module
const value_types = @import("../value_types.zig");
const execution = @import("../execution.zig");
const graph_store = @import("../graph_store.zig");
const heap = @import("../storage/heap.zig");
const type_helpers = @import("../eval/type_helpers.zig");
const eval_extended = @import("../eval_extended.zig");
const eval = @import("../eval.zig");
const property_codec = @import("../property_value_codec.zig");
const unique_constraints = @import("../execution/unique_constraints.zig");
const storage_dispatch = @import("../execution/storage_dispatch.zig");
const fle_values = @import("../fle_values.zig");
const unicode_tables = @import("../unicode/unicode_tables.zig");

pub const ParamBindings = struct {
    names: []const []const u8,
    values: []const value_types.Value,
};

pub const ErrorInfo = struct {
    code: []const u8,
    message: []const u8,
};

// CANARY: REQ=REQ-AUDIT-R3-8-STORED-CHANGE-TOLD; FEATURE="WireProtocol"; ASPECT=ErrorAfterCommit; STATUS=TESTED; TEST=tests/test_audit_transport.zig; OWNER=transport; UPDATED=2026-12-22
// CANARY: REQ=REQ-AUDIT-M2-STORED-NOT-REPEATED; FEATURE="WireProtocol"; ASPECT=NoAdviceToRepeat; STATUS=TESTED; TEST=tests/test_audit_read_snapshot.zig; OWNER=transport; UPDATED=2026-12-23
/// What an error answer says when a change of the request is stored all the
/// same.
pub const change_stored_note = "A change of this request is stored: do not repeat it";

/// The request this thread serves, or the one whose result it fetches, has
/// stored a change that no longer is undone.
pub threadlocal var change_stored: bool = false;

/// Called when a request begins: what the thread served before is no concern
/// of its answers.
pub fn beginRequest() void {
    change_stored = false;
    execution.program_stored = .{};
}

/// `message` as the client of this thread's request is told it: after a stored
/// change without the advice to repeat the request. Always UTF-8, with `?` for
/// other bytes: it may quote a name or a value, and a client whose protobuf
/// library checks strings would not see the error at all. Owned by the caller.
pub fn dupeErrorMessage(allocator: std.mem.Allocator, message: []const u8) ![]u8 {
    const told = try dupeAdvised(allocator, message);
    unicode_tables.replaceOutsideUtf8(told);
    return told;
}

fn dupeAdvised(allocator: std.mem.Allocator, message: []const u8) ![]u8 {
    if (!change_stored) return allocator.dupe(u8, message);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var sentences = std.mem.splitSequence(u8, std.mem.trimEnd(u8, message, "."), ". ");
    while (sentences.next()) |sentence| {
        const kept = withoutRepeatAdvice(sentence);
        if (kept.len == 0) continue;
        try out.appendSlice(allocator, kept);
        try out.appendSlice(allocator, ". ");
    }
    try out.appendSlice(allocator, change_stored_note);
    return out.toOwnedSlice(allocator);
}

/// `sentence` up to the clause that advises to repeat the statement, or that
/// says nothing has changed.
fn withoutRepeatAdvice(sentence: []const u8) []const u8 {
    const dropped = [_][]const u8{ "retry", "run it again", "run the read again", "run the statement again", "no data was modified", "nothing was applied" };
    var clause: usize = 0;
    var end: usize = 0;
    while (true) {
        for (dropped) |phrase| {
            const rest = sentence[clause..];
            if (!std.ascii.startsWithIgnoreCase(rest, phrase)) continue;
            if (rest.len == phrase.len or !std.ascii.isAlphanumeric(rest[phrase.len])) return sentence[0..end];
        }
        var next: ?usize = null;
        for ([_][]const u8{ ": ", "; ", ", ", " — " }) |mark| {
            const at = std.mem.indexOfPos(u8, sentence, clause, mark) orelse continue;
            if (next != null and at >= end) continue;
            end = at;
            next = at + mark.len;
        }
        clause = next orelse return sentence;
    }
}

/// The SQLSTATE the client is told. Drivers repeat a 40001 by themselves;
/// 40003 is the class's code for one that must not be.
pub fn toldCode(code: []const u8) []const u8 {
    return if (change_stored and std.mem.eql(u8, code, "40001")) "40003" else code;
}

/// Whether the program that just ran on this thread has stored a change.
/// `earlier_change`: the transaction open before it had changed something.
pub fn programStored(earlier_change: bool) bool {
    const stored = execution.program_stored;
    return stored.own or (stored.earlier_txn and earlier_change);
}

/// gRPC sends one result as at most 1000 pages of 128 rows.
pub const max_grpc_result_rows: usize = 128_000;

pub fn parseParams(allocator: std.mem.Allocator, params: []const schema.Param) !ParamBindings {
    if (params.len == 0) {
        return .{ .names = &.{}, .values = &.{} };
    }

    var names = try allocator.alloc([]const u8, params.len);
    errdefer allocator.free(names);
    var values = try allocator.alloc(value_types.Value, params.len);
    errdefer allocator.free(values);
    // SONNY-2727: a refused parameter frees what the ones before it decoded
    // (the refusals the checked narrowing adds reach this path on purpose).
    var decoded: usize = 0;
    errdefer for (names[0..decoded], values[0..decoded]) |name, value| {
        allocator.free(name);
        freeParamValue(allocator, value);
    };

    for (params, 0..) |param, i| {
        const name = try allocator.dupe(u8, param.name);
        errdefer allocator.free(name);
        values[i] = if (param.value) |val| try protoValueToValue(allocator, val, 0) else .Null;
        names[i] = name;
        decoded = i + 1;
    }

    return .{ .names = names, .values = values };
}

pub fn freeParamBindings(allocator: std.mem.Allocator, bindings: ParamBindings) void {
    for (bindings.names) |name| allocator.free(name);
    for (bindings.values) |val| freeParamValue(allocator, val);
    allocator.free(bindings.names);
    allocator.free(bindings.values);
}

// CANARY: REQ=REQ-SONNY-2727-PARAM-DECODER-NARROWING; FEATURE="WireParameters"; ASPECT=CheckedNarrowing; STATUS=TESTED; TEST=tests/test_sonny2727_param_decoder_narrowing.zig; OWNER=security; UPDATED=2026-09-26
/// A client's parameter as an engine value.
///
/// SONNY-2727: every narrowing is checked. A SMALLINT outside i16, a finite
/// REAL outside f32, a CHAR or VARCHAR longer than 65535 bytes, a decimal
/// `scale` or `orig_scale` outside u8, and a decimal coefficient of the
/// smallest i128 (which has no negation, and is outside every DECIMAL) are
/// refused with `error.InvalidParams`, which the transports send as 22023.
/// Each was an unchecked cast: one parameter aborted a ReleaseSafe server.
pub fn protoValueToValue(allocator: std.mem.Allocator, value: schema.Value, depth: usize) !value_types.Value {
    if (depth > 64) return error.ParamsTooDeep;
    const kind = value.kind orelse return .Null;
    return switch (kind) {
        .null_val => .Null,
        .bool_val => |b| .{ .Bool = b },
        .int_val => |iv| switch (iv.kind) {
            .INT => .{ .Int = iv.value },
            .SMALLINT => .{ .SmallInt = std.math.cast(i16, iv.value) orelse return error.InvalidParams },
            .BIGINT => .{ .BigInt = iv.value },
            else => .{ .Int = iv.value },
        },
        .double_val => |dv| switch (dv.kind) {
            .REAL => .{ .Real = try checkedReal(dv.value) },
            .DOUBLE => .{ .Double = dv.value },
            else => .{ .Double = dv.value },
        },
        .string_val => |sv| switch (sv.kind) {
            .CHAR => .{ .Char = .{ .n = try checkedCharLen(sv.value.len), .data = try allocator.dupe(u8, sv.value) } },
            .VARCHAR => .{ .Varchar = .{ .n = try checkedCharLen(sv.value.len), .data = try allocator.dupe(u8, sv.value) } },
            .TEXT => .{ .Text = try allocator.dupe(u8, sv.value) },
            else => .{ .Str = try allocator.dupe(u8, sv.value) },
        },
        .decimal_val => |dec| blk: {
            const coeff = std.fmt.parseInt(i128, dec.coeff, 10) catch return error.InvalidParams;
            if (coeff == std.math.minInt(i128)) return error.InvalidParams;
            const scale = std.math.cast(u8, dec.scale) orelse return error.InvalidParams;
            const orig_scale = std.math.cast(u8, dec.orig_scale) orelse return error.InvalidParams;
            const orig_repr = if (dec.orig_repr.len > 0)
                try allocator.dupe(u8, dec.orig_repr)
            else
                null;
            break :blk .{ .Decimal = .{
                .coeff = coeff,
                .scale = scale,
                .orig_scale = orig_scale,
                .orig_repr = orig_repr,
            } };
        },
        .bytes_val => |bv| .{ .Bytea = try allocator.dupe(u8, bv.value) },
        .list_val => |lv| blk: {
            const list = try allocator.alloc(value_types.Value, lv.values.items.len);
            // SONNY-2727: a refused item frees the list and the items before it.
            var decoded: usize = 0;
            errdefer {
                for (list[0..decoded]) |item| freeParamValue(allocator, item);
                allocator.free(list);
            }
            for (lv.values.items, 0..) |item, idx| {
                list[idx] = try protoValueToValue(allocator, item, depth + 1);
                decoded = idx + 1;
            }
            break :blk .{ .List = list };
        },
        .map_val => |mv| blk: {
            var map = std.StringHashMap(value_types.Value).init(allocator);
            // SONNY-2727: a refused entry frees the entries before it.
            errdefer {
                var it = map.iterator();
                while (it.next()) |e| {
                    allocator.free(e.key_ptr.*);
                    freeParamValue(allocator, e.value_ptr.*);
                }
                map.deinit();
            }
            // CANARY: REQ=REQ-SONNY-2818-PARAM-MAP-DUP-KEYS; FEATURE="WireParameters"; ASPECT=DuplicateMapKeys; STATUS=TESTED; TEST=tests/test_sonny2818_param_map_dup_keys.zig; OWNER=security; UPDATED=2026-09-27
            // SONNY-2818: a repeated key frees the duplicate key and the value
            // it replaces (the last value still wins). `put` kept the stored
            // key and dropped both, so a client grew the server's memory by
            // about the size of each request (the peer path's fix, 076a7ba1).
            for (mv.entries.items) |entry| {
                const key = try allocator.dupe(u8, entry.key);
                errdefer allocator.free(key);
                const val = if (entry.value) |v|
                    try protoValueToValue(allocator, v, depth + 1)
                else
                    value_types.Value.Null;
                errdefer freeParamValue(allocator, val);
                const slot = try map.getOrPut(key);
                if (slot.found_existing) {
                    allocator.free(key);
                    freeParamValue(allocator, slot.value_ptr.*);
                }
                slot.value_ptr.* = val;
            }
            break :blk .{ .Map = map };
        },
        .ext_val => |ev| try property_codec.extValueToProjectedValue(allocator, try property_codec.protoExtendedToExtValue(allocator, ev)),
        .node_val, .edge_val, .path_val => return error.UnsupportedParamType,
    };
}

fn freeParamValue(allocator: std.mem.Allocator, value: value_types.Value) void {
    property_codec.freeValue(allocator, value);
}

/// SONNY-2727: a REAL parameter as f32. A finite value outside f32 is
/// refused; infinities and NaN are f32 values and pass.
fn checkedReal(v: f64) error{InvalidParams}!f32 {
    if (std.math.isFinite(v) and @abs(v) > std.math.floatMax(f32)) return error.InvalidParams;
    return @floatCast(v);
}

/// SONNY-2727: a CHAR or VARCHAR length as the type's u16.
fn checkedCharLen(len: usize) error{InvalidParams}!u16 {
    return std.math.cast(u16, len) orelse error.InvalidParams;
}

// CANARY: REQ=REQ-SONNY-6359-ALTER-USER-OTHER-PASSWORD; FEATURE="GQL Auth DDL"; ASPECT=AdminResetOverWire; STATUS=TESTED; TEST=tests/test_sonny6359_auth_residuals.zig; OWNER=security; UPDATED=2026-11-12
/// SONNY-6359: whether the QUIC / gRPC password intercept handles `ALTER
/// USER <target> SET PASSWORD`: the session's own password (it also runs
/// during a forced reset), and any request with no authenticated user (the
/// intercept refuses it). Another user's goes to the parser, which runs it
/// as `geode.auth.user_reset_password` (Admin only, the password policy,
/// audited), as docs/GQL_AUTH_DDL.md maps it; the intercept refused it with
/// 42501 for everyone, Admin included.
pub fn passwordInterceptApplies(authenticated_user: ?[]const u8, target: []const u8) bool {
    const user = authenticated_user orelse return true;
    return std.mem.eql(u8, user, target);
}

/// SONNY-6600: the HELLO refusal messages of `auth_rate_limiter`
/// (`hello_unavailable_message`, `hello_credential_invalid_message`; that
/// module is the server executable's, so they are repeated here and kept
/// equal by a comptime check in quic_connection_handler.zig).
pub const auth_unavailable_message = "Authentication temporarily unavailable";
pub const auth_credential_invalid_message = "Authentication unavailable: the stored credential of this account cannot be used (server-side error; contact the administrator)";

/// A program that waited in vain for its graph.
pub const write_lock_timeout_message = "Write lock acquisition timed out: no statement of the request ran, and an open transaction was rolled back; run it again from its start";

pub fn mapError(err: anyerror) ErrorInfo {
    return switch (err) {
        // SONNY-2675: grouping_error (42803), the class every other grouping
        // refusal uses (a nested aggregate, an ungrouped HAVING reference, an
        // aggregate in a per-row filter); it was the generic 42000.
        error.GroupingError => .{ .code = "42803", .message = "grouping error: non-aggregated expression not in GROUP BY" },
        // GAP-0914: a GROUP BY key that resolves to no alias, variable, or
        // binding is rejected instead of collapsing rows into one null group.
        // CANARY: REQ=REQ-SONNY-6543-ISO-STATUS-CODES; FEATURE="GQLStatus"; ASPECT=Table8InvalidReference; STATUS=TESTED; TEST=tests/test_sonny6543_iso_status_codes.zig; OWNER=server; UPDATED=2026-11-15
        // SONNY-6543: an invalid reference is ISO/IEC 39075:2024 Table 8's
        // "syntax error or access rule violation - invalid reference", 42002
        // (here, for HAVING and for knn()'s property). It was 42703, the
        // PostgreSQL undefined_column code. BREAKING for a client matching it.
        error.UnknownGroupKey => .{ .code = "42002", .message = "GROUP BY key does not resolve to any RETURN alias, variable, or binding" },
        error.UnorderedPagination => .{ .code = "US001", .message = "OFFSET requires ORDER BY clause" },
        error.TransactionAlreadyActive => .{ .code = "25001", .message = "Transaction already active" },
        // GAP-0917: statement failed mid-transaction; everything until
        // ROLLBACK is rejected and COMMIT aborts. 25P02 = in_failed_sql_transaction.
        error.ResultTooLarge => .{ .code = "54000", .message = std.fmt.comptimePrint("gRPC sends at most {d} rows of one result; the statement that answers more is undone", .{max_grpc_result_rows}) },
        error.TransactionBeingUndone => .{ .code = "25P02", .message = "The session's last transaction was rolled back, and its changes are still being undone because the graph is busy; send ROLLBACK, then begin again" },
        error.LastTransactionNotUndone => .{ .code = "40001", .message = "Nothing of this request ran: the session's last transaction, which was rolled back, is still being undone because its graph is busy. No transaction is open; send the request again" },
        error.TransactionAborted => .{ .code = "25P02", .message = "Current transaction is aborted; statements are rejected until ROLLBACK or COMMIT ends it (COMMIT fails with 40000)" },
        // SONNY-3348 (round 19, m3): a failed statement's undo could not undo
        // every change it made: the statement is partly applied. 40003 =
        // statement_completion_unknown; do not retry it blindly.
        error.StatementUndoIncomplete => .{ .code = "40003", .message = "The statement failed and its changes could not all be undone; it may be partly applied. Check the data" },
        // SONNY-3348 (round 19, m3): ROLLBACK could not undo every change of
        // the transaction; it is over, and may be partly applied.
        error.RollbackIncomplete => .{ .code = "40003", .message = "ROLLBACK could not undo every change of the transaction; it ended, and may be partly applied" },
        // SONNY-3031: the storage engine could not commit the transaction's
        // changes; the transaction is rolled back.
        error.SessionCommitFailed => .{ .code = "40000", .message = "The transaction's changes could not be committed to storage; the transaction was rolled back. If its graph now answers 58000, restart the server: the restart completes the rollback" },
        // SONNY-6658: an auto-commit statement's undo could not be written
        // to the durable undo log before a change; the statement was undone.
        // An earlier rollback's end is not in that log yet; the change can
        // succeed once the log can be written.
        error.RollbackNotRecorded => .{ .code = "40000", .message = "The end of an earlier rollback could not be written to the durable undo log, and changes are refused until it is; the statement's changes were rolled back. Check the data directory's free space" },
        error.StatementUndoNotDurable => .{ .code = "40000", .message = "The statement's undo could not be written to the durable undo log; the statement's changes were rolled back. Check the data directory's free space" },
        error.StatementCommitFailed => .{ .code = "40000", .message = "The statement's changes could not be committed to storage; it was rolled back. Its graph answers 58000 until the server is restarted, which completes the rollback" },
        // A connection of a cluster peer carries several users' requests.
        error.TransactionOfAnotherUser => .{ .code = "25000", .message = "Another user's transaction is open on this connection; only they can use or end it" },
        error.NoActiveTransaction => .{ .code = "25000", .message = "No active transaction" },
        // SONNY-3348 (round 18, I2): COMMIT of a transaction a failed
        // statement aborted: it was rolled back, and it is over.
        error.TransactionRolledBack => .{ .code = "40000", .message = "The transaction failed and was rolled back; COMMIT did not commit it" },
        // SONNY-6543: a Syntax Rule refusal with no explicit condition is
        // 42000 (ISO/IEC 39075:2024 4.7.3 step 4 e); it was the PostgreSQL
        // 42601. BREAKING for a client matching it.
        // SONNY-6645: a tenant quota is a resource limit; Table 8 has no
        // class for one, so the implementation-defined class 53 (23.1: a
        // class code beginning with '5'), with Geode's other resource
        // limits. Both transports sent 42000. BREAKING.
        error.TenantConnectionQuotaExceeded => .{ .code = "53300", .message = "Connection quota exceeded for tenant" },
        error.TenantQueryQuotaExceeded => .{ .code = "53400", .message = "Query quota exceeded for tenant" },
        error.UnionColumnCountMismatch => .{ .code = "42000", .message = "UNION column count mismatch" },
        // SONNY-2755: `YIELD path, path` used to free that column twice.
        error.DuplicateYieldColumn => .{ .code = "42702", .message = "YIELD names the same column more than once; name each column once" },
        // SONNY-2791: the __geode_* graphs are the engine's own.
        // SONNY-2729: the RLS post-filter could not allocate what it needs;
        // it withheld the rows rather than return them unchecked.
        error.RowSecurityFilterUnavailable => .{ .code = "53200", .message = "Out of memory: the row-level security filter could not run, so no rows were returned" },
        error.InternalGraph => .{ .code = "42501", .message = "The __geode_* graphs are internal: a statement cannot select, create or drop one" },
        // SONNY-3191 (N-7): CREATE or DROP GRAPH of a current- or home-graph name.
        error.ReservedGraphName => .{ .code = "42939", .message = "CURRENT_GRAPH, CURRENT_PROPERTY_GRAPH, HOME_GRAPH and HOME_PROPERTY_GRAPH name the session's current and home graphs: no graph can be created or dropped by these names" },
        error.DuplicateGraph => .{ .code = "42P07", .message = "Duplicate graph name" },
        error.AuditLogNotKept => .{ .code = "58030", .message = "The graph's audit log could not be moved to dropped_audit, so the graph was not dropped (see the server log)" },
        error.GraphNotFound => .{ .code = "3F000", .message = "Graph does not exist" },
        // SONNY-3038: geode.auth.revoke could not save the revoke.
        // SONNY-1333: the privilege is taken away in memory first.
        // SONNY-6647: REVOKE of a privilege the user does not hold there.
        error.GrantNotHeld => .{ .code = "42704", .message = "The user holds no such privilege on that graph; nothing was revoked" },
        error.RevokeNotPersisted => .{ .code = "58030", .message = "The revoke could not be saved to the security graph: the privilege is removed now but returns at the next start. Retry it" },
        // CANARY: REQ=REQ-SONNY-6324-FLE-CATALOG-FAIL-CLOSED; FEATURE="FieldLevelEncryption"; ASPECT=SqlstateMapping; STATUS=TESTED; TEST=tests/test_sonny6324_fle_catalog_fail_closed.zig; OWNER=security; UPDATED=2026-11-11
        // SONNY-6324: the FLE catalog fails closed (58030 io_error, as the
        // other "could not be saved / read" refusals).
        error.FleCatalogNotPersisted => .{ .code = "58030", .message = "The FLE catalog could not be saved; the change was not applied. Retry it" },
        error.FleRevokeNotPersisted => .{ .code = "58030", .message = "The plaintext-access revoke is in effect but could not be saved to the FLE catalog; the role regains access at the next start unless the revoke is retried and saved. Retry it" },
        // CANARY: REQ=REQ-SONNY-6335-NO-INDEX-ON-ENCRYPTED-FIELD; FEATURE="FieldLevelEncryption"; ASPECT=SqlstateMapping; STATUS=TESTED; TEST=tests/test_sonny6335_fle_identity_and_indexes.zig; OWNER=security; UPDATED=2026-11-12
        // SONNY-6335: no index or UNIQUE constraint over an encrypted field.
        // SONNY-6362: MERGE cannot match a randomized FLE ciphertext.
        // SONNY-6433: a MERGE key property that is null can match nothing.
        error.NullMergeKey => .{ .code = "22004", .message = "null value not allowed: a MERGE pattern's property value is null. A null property is absent, and `k = null` is never true, so the pattern can match nothing and MERGE does not create an element without the key. Give the key a value, or use CREATE" },
        // SONNY-6688: geode.fle.migrateEncrypt.
        error.FieldNotEncrypted => .{ .code = "22023", .message = "The field is not configured for field-level encryption: configure it (CALL geode.fle.configureField) before migrating its values" },
        error.MigrationInTransaction => .{ .code = "25000", .message = "geode.fle.migrateEncrypt commits batch by batch and cannot run inside an explicit transaction" },
        error.MigrationNeedsDurableCommits => .{ .code = "55000", .message = "geode.fle.migrateEncrypt needs durable commits; the store runs with GEODE_WAL_SYNC=deferred" },
        // SONNY-6692: the post-migration scrub.
        error.TransactionsOpen => .{ .code = "55006", .message = "A transaction is open on the graph, so its dead space cannot be overwritten now: the values are migrated; run geode.fle.migrateEncrypt again when it has ended" },
        error.GraphLockOrder => .{ .code = "0A000", .message = "geode.fle.migrateEncrypt works only on the graph the request runs on (without a graph argument it means the graph default); nothing was written. Send USE GRAPH <graph> first" },
        error.MigrationTransactionOpen => .{ .code = "55006", .message = "Another session has an open transaction that changed the graph; its undo log may hold values of the field in plaintext. Nothing was migrated: run geode.fle.migrateEncrypt again when it has ended" },
        error.MigrationCancelled => .{ .code = "57014", .message = "The FLE migration was canceled; the batches done are kept. Run it again to finish" },
        error.FleUndoLogNotCleared => .{ .code = "58030", .message = "The values are encrypted, but old ones could not be removed from the transaction undo log (see the server log). Run geode.fle.migrateEncrypt again" },
        error.MigrationInterrupted => .{ .code = "58030", .message = "The FLE migration stopped part way; the batches done are kept. Run it again to finish" },
        error.FleIndexRebuildFailed => .{ .code = "58030", .message = "The values are encrypted, but an index of the graph could not be rebuilt, or the files of a dropped one not deleted (the server log names it), and may still hold values in plaintext. Remove the cause named there and run geode.fle.migrateEncrypt again" },
        error.MergeOnEncryptedField => .{ .code = "0A000", .message = "MERGE on an FLE-encrypted property is not supported: the stored value is randomized ciphertext, so a pattern value never matches it and MERGE would create a duplicate. MERGE on an unencrypted key and set the encrypted property with ON CREATE SET / SET" },
        error.EncryptedFieldNotReplicable => .{ .code = "0A000", .message = "In cluster mode a CREATE or MERGE cannot set an FLE-encrypted property: the Raft log would hold its plaintext. Nothing was written; create the node without it, then set it with MATCH ... SET (not available for a relationship)" },
        error.FleValueNotEncodable => .{ .code = "0A000", .message = "A value of this type cannot be stored in an FLE-encrypted property; nothing was written" },
        error.FieldAnnotationNotSupported => .{ .code = "0A000", .message = "Field annotations (@encrypted, @searchable, @visible, ...) are not supported and would protect nothing; the graph type was not created. To encrypt a property: CALL geode.fle.configureField('<label>', '<property>', {visibility: ['<role>']})" },
        error.FleRemovalNotPermitted => .{ .code = "42501", .message = "Removing an FLE-encrypted property value needs an FLE role on the visibility list of the property (an Admin too); removing a label that encrypts properties needs an Admin acting under a role on the list of each of them; nothing was written" },
        error.FleValueTooLarge => .{ .code = "22001", .message = "The value is too large for an FLE-encrypted property, which holds at most 64 KiB (65536 bytes); nothing was written" },
        error.IndexOnEncryptedField => .{ .code = "0A000", .message = "The field is FLE-encrypted: an index or UNIQUE / NODE KEY constraint over it would hold ciphertext (or plaintext); none can be created. Equality search over an encrypted field is not available; index or constrain an unencrypted property instead" },
        error.EncryptedFieldIndexed => .{ .code = "0A000", .message = "The field has an index or a UNIQUE / NODE KEY constraint over it; drop it before encrypting the field" },
        // SONNY-6341: CALL geode.fle.grantRole / revokeRole.
        error.FleRoleGrantNotPersisted => .{ .code = "58030", .message = "The FLE role grant could not be saved to the security graph; it was not applied. Retry it" },
        error.FleRoleRevokeNotPersisted => .{ .code = "58030", .message = "The FLE role revoke is in effect but could not be saved to the security graph; the role may return at the next start. Retry it" },
        error.FleRoleUserNotFound => .{ .code = "42002", .message = "User does not exist" },
        error.InvalidFleRole => .{ .code = "22023", .message = "An FLE role name is non-empty and uses only letters, digits, '_' and '-'" },
        error.FleCatalogUnavailable => .{ .code = "58030", .message = "The FLE catalog could not be loaded, so which fields are encrypted is unknown; property writes and property reads, of any type, are refused until it is restored (see the server log)" },
        // SONNY-6327: an encrypted value the principal may read does not
        // decrypt (damaged, or written under another key or identity).
        error.FleDecryptionFailed => .{ .code = "58030", .message = "An encrypted property value could not be decrypted (damaged, or written under another FLE key); the read is refused (see the server log)" },
        error.EncryptionRequired => .{ .code = "58030", .message = "The value must be stored encrypted and could not be encrypted (FLE catalog or keys unavailable); nothing was written" },
        // SONNY-1333: geode.auth.grant could not save the grant.
        error.TenantAccessNotRemoved => .{ .code = "58030", .message = "The policies that name the tenant could not all be changed, so it is not dropped. Call geode.tenant.drop again" },
        error.GraphAccessNotRemoved => .{ .code = "58030", .message = "The graph was dropped, but its grants and policies could not all be removed from the security graph and would apply to a new graph of the name. Until they are, no graph of the name is created: CREATE GRAPH tries again first, as DROP GRAPH IF EXISTS <name> does" },
        error.GrantNotPersisted => .{ .code = "58030", .message = "The grant could not be saved to the security graph; nothing was granted. Retry it" },
        // SONNY-3038: DROP USER, ALTER USER (password, role, ENABLE/DISABLE),
        // geode.auth.user_import could not save the change. The stored user
        // is unchanged; a delete, a disable, a password change or a role
        // downgrade locks the user out until a change to it is saved or the
        // next start.
        error.SecurityCheckNotInstalled => .{ .code = "58000", .message = "This process was started without the check that keeps a security change apart from other writers of the security graph; nothing was changed. Report this as a defect" },
        error.UserNotPersisted => .{ .code = "58030", .message = "The change to the user could not be saved to the security graph and was not made; a delete, disable, password change or role downgrade locks the user out until a change to it is saved. Retry it" },
        // SONNY-3038: CREATE ROLE (not created) or DROP ROLE (removed now,
        // but its stored record returns at the next start).
        // SONNY-6293: a security record's node could not be deleted (DROP
        // POLICY): nothing was removed, the record is still stored and in
        // force.
        error.SecurityRecordDeleteFailed => .{ .code = "58030", .message = "A record could not be deleted from the security graph; nothing was removed and it is still in force. Retry it" },
        // SONNY-3034: a geode.rls.* restriction change that could not be
        // stored in the security graph.
        // SONNY-6369: a geode.rls add / remove procedure in a process with no
        // RLS filter or expression engine (it answered 00000 "error:" rows).
        error.RlsEngineNotInitialized => .{ .code = "55000", .message = "The row-level security engine is not initialized in this process (the server was started without RLS support), so the restriction was not changed" },
        error.RlsRestrictionNotPersisted => .{ .code = "58030", .message = "The RLS restriction change could not be saved to the security graph and was not made (an add is taken out again; a removal leaves the restriction in force). Retry it" },
        error.RoleNotPersisted => .{ .code = "58030", .message = "The role change could not be saved to the security graph: CREATE ROLE created nothing; DROP ROLE removed the role now but it returns at the next start. Retry it" },
        // SONNY-3028: DROP GRAPH of the graph the session's transaction changed.
        // SONNY-3134: or another session's open transaction.
        error.ObjectInUse => .{ .code = "55006", .message = "Object in use: an open transaction (this session's or another's) changed the graph; it can be dropped or replaced once that transaction commits or rolls back" },
        // SONNY-3132: DROP GRAPH default, CREATE OR REPLACE GRAPH default.
        error.CannotDropDefaultGraph => .{ .code = "0A000", .message = "The default graph cannot be dropped or replaced" },
        // ENG-3903: a MERGE relationship endpoint that is neither bound by a
        // preceding clause nor describable by a label/property pattern is
        // rejected instead of committing an empty success (silent write loss).
        error.UnboundVariable => .{ .code = "42000", .message = "Unbound variable: the variable is not bound by a preceding clause and carries no label or property to match or create on" },
        // Task 12 (enterprise-ingest-throughput): bulk-ingest MATCH+CREATE
        // edge fast-path errors.  Map to GQL spec "graph node not found"
        // class (09000) so clients get a meaningful status rather than
        // the generic internal-error fallback.
        error.SourceNodeNotFound => .{ .code = "09000", .message = "Source node not found" },
        error.TargetNodeNotFound => .{ .code = "09000", .message = "Target node not found" },
        // CANARY: REQ=REQ-DSN-GRAPH-BIND-005; FEATURE="DSNGraphBinding"; ASPECT=GraphBoundError; STATUS=IMPL; OWNER=transport; UPDATED=2026-03-25
        error.GraphBound => .{ .code = "42000", .message = "USE GRAPH not allowed: session is bound to a graph via DSN connection string" },
        error.DuplicateSchema => .{ .code = "42P07", .message = "Duplicate schema name" },
        error.SchemaNotFound => .{ .code = "3F000", .message = "Schema does not exist" },
        error.DuplicateIndex => .{ .code = "42P07", .message = "Duplicate index name: an index of this name exists in the graph (index names are unique per graph, across labels)" },
        error.IndexAlreadyExists => .{ .code = "42P07", .message = "Duplicate index name" },
        // CANARY: REQ=REQ-SONNY-6294-DROP-INDEX-RULES; FEATURE="SchemaCatalog"; ASPECT=SqlstateMapping; STATUS=TESTED; TEST=tests/test_sonny6294_drop_index_rules.zig; OWNER=catalog; UPDATED=2026-11-11
        // SONNY-6294: a missing index or constraint is undefined_object
        // (42704); both reached clients as 58000 (system error).
        error.IndexNotFound => .{ .code = "42002", .message = "Index does not exist" },
        error.FulltextFilesNotDeleted => .{ .code = "58030", .message = "The index is dropped, but its files could not be deleted and still hold the indexed text (the server log names it). Remove the cause, then create an index of the same name and drop it again; geode.fle.migrateEncrypt on the graph deletes them too" },
        error.ConstraintNotFound => .{ .code = "42002", .message = "Constraint does not exist in the session's graph" },
        error.FulltextIndexInDefaultGraph => .{ .code = "0A000", .message = "This fulltext index is engine-wide (written before indexes belonged to a graph) and lives in the default graph: drop it from the default graph (USE GRAPH default; DROP INDEX <name>)" },
        // SONNY-1319: the name is held in another graph by an index whose
        // runtime structure is keyed by name alone (vector and other advanced
        // indexes), so it cannot be created in this graph too.
        error.IndexNameInUseByOtherGraph => .{ .code = "42P07", .message = "Index name is in use in another graph by an index type whose runtime structure is shared by name (vector and other advanced indexes); choose another name" },
        // SONNY-2809: a second CREATE CONSTRAINT with the same name.
        error.ConstraintAlreadyExists => .{ .code = "42710", .message = "Duplicate constraint name: a constraint of this name exists in the graph (constraint names are unique per graph, across labels)" },
        // CANARY: REQ=REQ-SONNY-2846-UNIQUE-ENFORCEMENT; FEATURE="ConstraintEnforcement"; ASPECT=UniqueViolationCode; STATUS=TESTED; TEST=tests/test_sonny2846_unique_constraint_enforcement.zig; OWNER=engine; UPDATED=2026-11-11
        // SONNY-2846: a statement that would give two nodes one UNIQUE key,
        // or a CREATE CONSTRAINT over existing duplicates. 23505 is SQL's
        // unique_violation. The message names the constraint (or how many
        // duplicate groups there are), never a value.
        error.UniqueConstraintViolation => .{ .code = "23505", .message = unique_constraints.violationMessage() },
        error.UniqueConstraintCheckFailed => .{ .code = "58030", .message = "the UNIQUE constraint check could not read the store; the statement was not applied" },
        // CANARY: REQ=REQ-SONNY-6281-EXISTENCE-CONSTRAINTS; FEATURE="ConstraintEnforcement"; ASPECT=NotNullViolationCode; STATUS=TESTED; TEST=tests/test_sonny6281_existence_constraints.zig; OWNER=engine; UPDATED=2026-11-12
        // SONNY-6281: a statement that would leave a node without a property
        // a NOT NULL / EXISTS / NODE KEY constraint requires, or a CREATE
        // CONSTRAINT over nodes that lack it. 23502 is SQL's
        // not_null_violation. The message names the constraint, never a value.
        error.NotNullConstraintViolation => .{ .code = "23502", .message = unique_constraints.notNullMessage() },
        // SONNY-6281: CREATE UNIQUE INDEX built a plain index and ignored
        // UNIQUE; it is refused, and uniqueness is a constraint.
        error.FulltextPlaintextUnderTde => .{ .code = "0A000", .message = "A fulltext index is refused while GEODE_TDE_KEY is set: its write-ahead log (fts.wal) holds the indexed words in plaintext. To accept that, restart the server with GEODE_TDE_ALLOW_PLAINTEXT_FULLTEXT=1 (docs/TDE_FILE_LEVEL_ENCRYPTION.md); nothing was created" },
        error.FulltextIndexDamaged => .{ .code = "58000", .message = "FulltextIndexDamaged: a file of this fulltext index is damaged, so a search could miss matches and is refused; the graph's data is not affected. CALL geode.fts.rebuild('<index>') writes the index again from the graph" },
        error.FulltextIndexEncrypted => .{ .code = "58000", .message = "FulltextIndexEncrypted: this fulltext index is encrypted and the server runs without GEODE_TDE_KEY" },
        error.FulltextIndexKeyMismatch => .{ .code = "58000", .message = "FulltextIndexKeyMismatch: this fulltext index was written under another GEODE_TDE_KEY, or its files belong to another index. CALL geode.fts.rebuild('<index>') writes it again from the graph" },
        error.UniqueIndexNotSupported => .{ .code = "0A000", .message = "CREATE UNIQUE INDEX is not supported: declare uniqueness with CREATE CONSTRAINT <name> FOR (n:Label) REQUIRE n.prop IS UNIQUE (enforced), or create a plain index with CREATE INDEX" },
        // SONNY-2846: a bulk fast-path write that reached a graph a UNIQUE
        // constraint was just created in; a retry runs through the executor,
        // which checks it.
        error.UniqueConstraintFastPathConflict => .{ .code = "40001", .message = "UniqueConstraintFastPathConflict: a constraint (UNIQUE, NODE KEY, NOT NULL or EXISTS) now applies in this graph; the write was not applied, retry it" },
        // GAP-0959: a write that waited for the reads or writes of its graph.
        error.GraphWriteLockTimeout => .{ .code = "40001", .message = "GraphWriteLockTimeout: this write waited longer than GEODE_GRAPH_WRITE_LOCK_TIMEOUT_MS (default 120000) for the statements running on its graph and was not applied. Run it again" },
        // CANARY: REQ=REQ-SONNY-6659-SINGLE-WRITER; FEATURE="TransactionManagement"; ASPECT=WriteConflictSqlstate; STATUS=TESTED; TEST=tests/test_sonny6659_geode_single_writer.zig; OWNER=storage; UPDATED=2026-11-16
        // SONNY-6659: graph-storage (from v0.4.25) refused a write to a page
        // another open engine transaction had written: a concurrent writer
        // on the same shard. The refused transaction is aborted and the
        // statement undone; 40001 = serialization_failure, retry it. Matched
        // by name, so it compiles against engines without the error.
        error.WriteConflict => .{ .code = "40001", .message = "WriteConflict: another open transaction was writing the same storage page; the write was not applied, retry it" },
        // First writer wins (`undo_conflicts`). Any failed statement of an
        // explicit transaction rolls it back (SONNY-2799).
        error.TransactionConflict => .{ .code = "40001", .message = "TransactionConflict: another open transaction has changed the same data, and holds it until it ends. Nothing was applied: retry the statement, or, if it was in a transaction, which was rolled back, the whole transaction" },
        error.TooManyTransactionTenants => .{ .code = "54000", .message = "One transaction may change at most 64 tenants; it was rolled back" },
        error.TransactionTooLarge => .{ .code = "53200", .message = "TransactionTooLarge: the transaction has changed more data than one transaction may hold (the transaction's limit); it was rolled back. Commit in smaller transactions" },
        error.UserTransactionsTooLarge => .{ .code = "53200", .message = "UserTransactionsTooLarge: this user's open transactions together have changed more data than one user's may hold (the user's limit); this transaction was rolled back. Retry it once the user's others have ended, or in smaller transactions" },
        error.OpenTransactionsTooLarge => .{ .code = "53200", .message = "OpenTransactionsTooLarge: the open transactions together have changed more data than the server tracks (the server's limit); this transaction was rolled back. Retry it once others have ended, or in smaller transactions" },
        error.ConstraintAfterOwnChange => .{ .code = "25001", .message = "CREATE CONSTRAINT cannot follow changes of its label or properties in the same transaction: ROLLBACK would undo them, but not the constraint. Commit them first" },
        // GAP-0923: ABAC policy DDL validation (duplicate name rejected).
        error.PolicyAlreadyExists => .{ .code = "42710", .message = "Duplicate policy name" },
        error.IncompatibleIndexDataType => .{ .code = "42804", .message = "Incompatible index data type" },
        // GAP-0922: fulltext index requires a text (string) property.
        error.FulltextRequiresTextProperty => .{ .code = "42804", .message = "Fulltext index requires a text (string) property; the indexed property holds only non-string values" },
        error.InvalidIndexName => .{ .code = "22023", .message = "Invalid fulltext index name: it, or idx_<label>_<property>... for an index without one, has more than 255 bytes" },
        // GAP-0918: vector index validation.
        error.InvalidIndexDimension => .{ .code = "22023", .message = "Invalid vector index dimension: WITH (dimension = N) takes an integer from 1 to 8192, on a vector index only" },
        error.InvalidIndexMetric => .{ .code = "42704", .message = "Unknown vector distance metric (supported: l2, euclidean, cosine, dot_product, inner_product)" },
        // Spec geode-vectorization-and-reranking: knn()'s query metric did not
        // match the metric the target HNSW index was built with. 42704 =
        // undefined_object, the same class the unknown-metric refusal above
        // uses.
        // CANARY: REQ=REQ-VECTOR-KNN-METRIC-VALIDATE-001; FEATURE="VectorIndex"; ASPECT=QueryMetricMatchesIndex; STATUS=TESTED; TEST=tests/test_knn_metric_mismatch.zig; OWNER=index; UPDATED=2026-08-28
        error.VectorMetricMismatch => .{ .code = "42704", .message = "knn metric does not match the vector index metric; query with the index's metric or recreate the index" },
        // ENG-3906: a WITH parameter a vector index does not implement used to be
        // silently discarded — a correctness lie about the index that was built.
        // 42704 = undefined_object, the same family the unknown-metric refusal
        // uses. (The QUIC/gRPC front ends surface parse-stage failures as 42000;
        // this arm covers in-process callers that map the error directly.)
        // CANARY: REQ=REQ-ENG-3906-INDEX-WITH-PARAM-VALIDATION; FEATURE="VectorIndex"; ASPECT=WithParameterValidation; STATUS=TESTED; TEST=tests/test_eng3906_index_with_params.zig; OWNER=index; UPDATED=2026-08-24
        error.UnknownIndexParameter => .{ .code = "42704", .message = "Unknown index parameter in the WITH clause: a vector index accepts only 'metric' and 'dimension'; the HNSW tuning knobs m / ef_construction / ef_search are not implemented" },
        // UNSUPPORTED-AGGREGATES: an aggregate this engine recognises but does not implement
        // (percentile_cont, percentile_disc, stddev_samp, stddev_pop,
        // collect_list, stdev) used to parse and then evaluate to a silent NULL
        // inside GROUP BY. 42000 = syntax_error_or_access_rule_violation, the
        // syntax-class the front ends already use for parse-stage refusals.
        // CANARY: REQ=REQ-UNSUPPORTED-AGGREGATE-REJECTION; FEATURE="AggregateSetQuantifier"; ASPECT=SqlstateMapping; STATUS=TESTED; TEST=tests/test_unsupported_aggregates.zig; OWNER=parser; UPDATED=2026-08-25
        error.UnsupportedAggregateFunction => .{ .code = "42000", .message = "Unsupported aggregate function: this engine implements count, sum, avg, min, max and collect" },
        // RLS-POLICY-DDL: a CREATE/ALTER POLICY whose USING expression the policy
        // predicate compiler cannot compile used to be ACCEPTED and stored with
        // compiled=null, which decide() then treats as fail-closed — the policy
        // silently denied everything it was written to allow.
        // CANARY: REQ=REQ-RLS-POLICY-COMPILE-ERROR-AT-DDL; FEATURE="GPS Policy DDL"; ASPECT=SqlstateMapping; STATUS=TESTED; TEST=tests/test_rls_policy_ddl.zig; OWNER=security; UPDATED=2026-08-25
        error.UnsupportedPolicyExpression => .{ .code = "42000", .message = "Unsupported policy USING expression: the policy predicate compiler accepts only true, current_user()/current_tenant()/current_graph()/resource.label/principal.attributes.<key> compared with = to a quoted literal, a row property compared with = or <> to current_user()/current_tenant()/current_graph() (e.g. owner = current_user()), combined with AND / OR / parentheses" },
        error.RowConditionRequiresReadPolicy => .{ .code = "42000", .message = "Unsupported policy USING expression: a row condition (a row property compared with a session function, e.g. owner = current_user()) applies only to a policy FOR READ or MATCH" },
        // FTS-INDEX-OPTIONS: an OPTIONS { … } key on CREATE INDEX used to be parsed and
        // thrown away, so a user who tuned a fulltext index believed a setting
        // took effect that never existed. Same 42704 family as ENG-3906.
        // CANARY: REQ=REQ-FTS-INDEX-OPTIONS-VALIDATION; FEATURE="FulltextIndex"; ASPECT=SqlstateMapping; STATUS=TESTED; TEST=tests/test_fts_index_options.zig; OWNER=index; UPDATED=2026-08-25
        error.UnknownIndexOption => .{ .code = "42704", .message = "Unknown index OPTIONS key: CREATE INDEX implements no OPTIONS keys; the BM25 knobs k1 / b and the analyzer are fixed by the fts-storage engine and are not tunable per index" },
        // ENG-3922(a): the pin belongs to the (graph, label, property), not to
        // an index — an unindexed property enforces homogeneity too — so the
        // message no longer says "indexed".
        error.VectorDimensionMismatch => .{ .code = "22000", .message = "Vector dimension does not match the property's established dimension" },
        // SONNY-7103: no dimension can be pinned for a vector index whose
        // stored vectors disagree (CREATE INDEX over them, or a catalog row
        // written before dimensions were recorded).
        error.VectorIndexDimensionAmbiguous => .{ .code = "22000", .message = "The vector index's property holds vectors of more than one dimension, so no embedding dimension can be pinned: remove the vectors of the wrong dimension (DROP INDEX first if the index exists), then CREATE INDEX ... USING vector WITH (dimension = N)" },
        // ENG-3910: the right-hand side of IN / NOT IN was neither a LIST nor
        // NULL. It used to fail OPEN (`NOT x IN $scalar` matched every row);
        // it is now refused as a data exception (class 22) so a mis-bound
        // parameter can never silently widen a predicate.
        // CANARY: REQ=REQ-ENG-3910-IN-PREDICATE-TYPE-SAFETY; FEATURE="InOperator"; ASPECT=NonListRightHandSide; STATUS=TESTED; TEST=tests/test_eng3910_in_type_safety.zig; OWNER=eval; UPDATED=2026-08-24
        error.ValuesNotComparable => .{ .code = "22G04", .message = "values not comparable: an ordering comparison of a year-to-month duration and a day-to-second duration (1 month is not a number of days)" },
        error.InListRequiresList => .{ .code = "22000", .message = "The right-hand side of IN / NOT IN must be a list (or NULL); a scalar value is not a list. Bind a list parameter, e.g. --param p '[1,2,3]'" },
        // CANARY: REQ=REQ-SONNY-6499-GQLSTATE-RESIDUALS; FEATURE="ErrorMapping"; ASPECT=DataExceptionGqlstatusResiduals; STATUS=TESTED; TEST=tests/test_sonny6499_gqlstate_residuals.zig; OWNER=engine; UPDATED=2026-11-13
        // SONNY-6499: data errors that answered 58000 (system error), each
        // with its ISO/IEC 39075:2024 23.1 Table 8 code. (InvalidTypeConversion,
        // 22003 here, had no raise site; its arm was removed.)
        // A value of the wrong type for an operation, a function or a CAST
        // (20.8 GR 7 d ii): invalid value type. Internal failures carry
        // errors of their own (TypeMismatch is the user-data one).
        // SONNY-6738: ISO/IEC 39075:2024 13.5 GR 5, "dependent object error -
        // edges still exist" (23.1 Table 8, class G1): a DELETE of a node
        // that keeps an edge the statement does not delete. A caller's
        // statement, not a server fault; it answered the generic 58000.
        error.NodeHasEdges => .{ .code = "G1001", .message = "Dependent object error: the node still has edges (DELETE a node only when the statement deletes all its edges, or use DETACH DELETE)" },
        error.TypeMismatch => .{ .code = "22G03", .message = "Invalid value type: a value of a type the operation, function or CAST does not accept" },
        // No GQL number is NaN or infinite: numeric value out of range.
        error.FloatNaN => .{ .code = "22003", .message = "Numeric value out of range: NaN and infinite numbers are not values" },
        // A substring error (ISO/IEC 39075:2024 20.24 GR 1 d): LEFT / RIGHT of a
        // negative length (SONNY-6518), substring()'s start.
        error.IndexOutOfBounds => .{ .code = "22011", .message = "Substring error: a negative length (LEFT, RIGHT, substring) or a start position before the first character" },
        // range() past its 10,000,000-element limit: the class the other size
        // limits use (VectorTooLarge, PropertyValueTooLarge).
        error.RangeTooLarge => .{ .code = "54000", .message = "RangeTooLarge: range() would return more than 10,000,000 elements" },
        // intrange() bounds that do not form a range; no subclass names it.
        error.RangeBoundsError => .{ .code = "22000", .message = "Data exception: the range bounds are invalid (a lower bound above the upper, or bounds text other than '[]', '[)', '(]', '()')" },
        // The text of an extension-type value that does not parse: the
        // condition 20.8 GR g ii / k i name for text cast to a type.
        error.HexFormatError => .{ .code = "22018", .message = "Invalid character value for cast: not hexadecimal text" },
        error.JsonInvalid => .{ .code = "22018", .message = "Invalid character value for cast: not a JSON document" },
        error.XmlNotWellFormed => .{ .code = "22018", .message = "Invalid character value for cast: not a well-formed XML document" },
        error.UrlParseError => .{ .code = "22018", .message = "Invalid character value for cast: not a URL" },
        error.DomainSyntaxError => .{ .code = "22018", .message = "Invalid character value for cast: not a domain name" },
        error.UuidParseError => .{ .code = "22018", .message = "Invalid character value for cast: not a UUID" },
        error.BitParseError => .{ .code = "22018", .message = "Invalid character value for cast: not a bit string" },
        error.InvalidSubnet => .{ .code = "22018", .message = "Invalid character value for cast: not a subnet (CIDR)" },
        error.IdnaError => .{ .code = "22018", .message = "Invalid character value for cast: not an internationalized domain name" },
        error.EnumValueError => .{ .code = "22018", .message = "Invalid character value for cast: not a value of the enum" },
        error.EnumTypeError => .{ .code = "22G03", .message = "Invalid value type: not a value of the enum type" },
        // GAP-0905/GAP-0907: checked numeric narrowing (CAST, MakeInterval, ...)
        // surfaces as SQLSTATE 22003 numeric_value_out_of_range.
        error.IntegerOverflow => .{ .code = "22003", .message = "Integer value out of range" },
        // geode#873-B: the checked float -> DECIMAL coefficient conversion in the
        // vector scalar functions (vector_dot / vector_l2 / distance / euclidean /
        // manhattan / similarity). It used to be a bare `@intFromFloat` that
        // PANICKED the server on an out-of-range magnitude; it is now a refusal,
        // and a refusal in the same numeric_value_out_of_range class as the
        // integer narrowing above.
        // CANARY: REQ=REQ-GEODE-873-VECTOR-DECIMAL-OVERFLOW; FEATURE="VectorSimilarityFunctions"; ASPECT=CheckedFloatToDecimal; STATUS=TESTED; TEST=tests/test_vector_knn_silent_failures.zig; OWNER=eval; UPDATED=2026-08-29
        error.DecimalOverflow => .{ .code = "22003", .message = "Numeric value out of range for DECIMAL" },
        // GAP-0921: CAST semantic validation.
        error.InvalidCast => .{ .code = "22018", .message = "Invalid character value for cast" },
        // SONNY-6499: ISO/IEC 39075 20.8 GR i i 2 (numeric value out of range).
        error.NumericOutOfRange => .{ .code = "22003", .message = "Numeric value out of range: no value of the target type represents it" },
        // SONNY-6518: ISO/IEC 39075:2024 20.22 GR 9 b), 11 b) e) (Table 8).
        error.InvalidLogArgument => .{ .code = "2201E", .message = "Invalid argument for natural logarithm: the argument of LN (log) is 0 or negative" },
        error.InvalidPowerArgument => .{ .code = "2201F", .message = "Invalid argument for power function: 0 to a negative power, a negative number to a power that is not a whole number, or the square root of a negative number" },
        // CANARY: REQ=REQ-SONNY-6489-DATA-EXCEPTION-CODES; FEATURE="ErrorMapping"; ASPECT=DataExceptionGqlstatus; STATUS=TESTED; TEST=tests/test_sonny6489_data_exception_codes.zig; OWNER=engine; UPDATED=2026-11-13
        // SONNY-6489: data exceptions with an ISO/IEC 39075:2024 code (23.1,
        // Table 8, class 22); each answered 58000 (system error).
        error.TimeParse => .{ .code = "22007", .message = "invalid date, time, or datetime format: the string is not an ISO 8601 date, time or datetime" },
        error.DurationParse => .{ .code = "22G0H", .message = "invalid duration format: the string is not an ISO 8601 duration (P[n]Y[n]M[n]DT[n]H[n]M[n]S)" },
        error.DecimalDivZero => .{ .code = "22012", .message = "Division by zero" },
        error.CharLengthExceeded => .{ .code = "22001", .message = "String data right truncation: the string is longer than the fixed length" },
        error.IntervalFieldOverflow => .{ .code = "22015", .message = "interval field overflow: the duration is out of range" },
        error.DatetimeFieldOverflow => .{ .code = "22008", .message = "datetime field overflow: the datetime is out of range" },
        error.IncompatibleTemporalUnitGroups => .{ .code = "22G14", .message = "incompatible temporal instant unit groups: a year-to-month duration and a day-to-second duration cannot be added or subtracted (1 month is not a number of days)" },
        error.UnsupportedCastTarget => .{ .code = "0A000", .message = "Unsupported CAST target type" },
        // GAP-0926: out-of-range positional parameter.
        // SONNY-3247: a parameter the request does not supply, named or
        // positional (GAP-0926), refused before anything runs. 42P02 =
        // undefined_parameter (class 42, syntax error or access rule
        // violation).
        // SONNY-3367: a pattern names one variable as two kinds of element
        // (a relationship reused as a node pattern bound every node of the
        // graph). A syntax error, refused before anything runs.
        // SONNY-3245: ISO/IEC 39075:2024 16.5 <insert graph pattern>.
        error.InvalidInsertPattern => .{ .code = "42000", .message = "Invalid CREATE / INSERT pattern: a variable a MATCH bound, or one declared earlier in the pattern, takes no label or property (use SET), and an inserted relationship points left or right and has one type (ISO/IEC 39075 16.5)" },
        error.VariableNotInScope => .{ .code = "42000", .message = "Variable not in scope: a reference names a variable nothing before it binds (a MATCH, FOR, CALL ... YIELD or LET of the statement), or one a WITH (or NEXT) does not project; bind or project it, or write a parameter as $name (ISO/IEC 39075 20.12 SR 8)" },
        error.VariableKindConflict => .{ .code = "42000", .message = "Variable kind conflict: a pattern names one variable as two kinds of element (a node, a relationship, a variable-length relationship list or a path), or names a variable that holds a value (a WITH expression's alias, a FOR variable); name each element with a variable of its own" },
        // SONNY-3248 (round 4b-1 review m-2): a SKIP or LIMIT parameter that
        // is no non-negative integer read as "no window" (every row).
        error.InvalidWindowParameter => .{ .code = "22G03", .message = "Invalid SKIP or LIMIT value: a SKIP or LIMIT parameter must be a non-negative integer" },
        // SONNY-6645: a parameter the request does not supply is an invalid
        // reference (ISO/IEC 39075:2024 22.1 SR 5 d ii 1, Table 8: 42002);
        // it was the PostgreSQL 42P02. BREAKING.
        error.MissingParameter => .{ .code = "42002", .message = "Undefined parameter: the statement references a parameter ($name or $n) that the request does not supply" },
        // GAP-0926: nested aggregate (sum(avg(...))) is invalid.
        error.NestedAggregate => .{ .code = "42803", .message = "Aggregate functions cannot be nested" },
        // SONNY-2675: a HAVING over groups reads each group's keys, projected
        // columns and aggregates; any other input column has no single value
        // for the group. The same grouping_error class as a nested aggregate.
        // CANARY: REQ=REQ-SONNY-2675-GROUPED-HAVING; FEATURE="GroupedHaving"; ASPECT=SqlstateMapping; STATUS=TESTED; TEST=tests/test_sonny2675_grouped_having.zig; OWNER=engine; UPDATED=2026-09-25
        error.UngroupedHavingReference => .{ .code = "42803", .message = "Grouping error: a HAVING (or a WHERE after an aggregating RETURN) may reference only grouping keys, projected columns and aggregates" },
        error.AggregateInRowFilter => .{ .code = "42803", .message = "Aggregate functions are not allowed in a WHERE after a RETURN that does not aggregate" },
        error.UnsupportedGroupedHavingPredicate => .{ .code = "0A000", .message = "A pattern or subquery predicate is not supported in a grouped HAVING or beside an aggregate in a RETURN or WITH item" },
        // SONNY-2675: a HAVING (or WHERE after RETURN) name that is no column,
        // binding or parameter; it used to evaluate to NULL (GAP-0926).
        error.UnknownHavingReference => .{ .code = "42002", .message = "A HAVING (or a WHERE after RETURN) names something that is no column, binding or parameter" },
        // SONNY-2696: a NEXT-chained part computes only an aggregate call and
        // arithmetic over aggregates; it answered any other expression over an
        // aggregate as NULL or as one row's value.
        error.UnsupportedAggregateExpression => .{ .code = "0A000", .message = "An aggregate inside a function call, list, map, CASE or unary operator is not supported in a NEXT-chained statement part; compute the aggregate in a WITH (WITH count(*) AS c) and use its alias" },
        // SONNY-2683: the executors of these shapes ignored a GROUP BY, HAVING
        // or WHERE after RETURN; refuse it rather than return other rows.
        // CANARY: REQ=REQ-SONNY-2683-RETURN-SHAPES; FEATURE="LegacyReturnProjection"; ASPECT=SqlstateMapping; STATUS=TESTED; TEST=tests/test_sonny2683_return_shapes.zig; OWNER=engine; UPDATED=2026-09-25
        error.UnsupportedGroupedReturn => .{ .code = "0A000", .message = "GROUP BY, HAVING and a WHERE after RETURN are not supported on a RETURN after CREATE, MERGE, DELETE or a procedure CALL" },
        // SONNY-2694: a statement that deletes returns its RETURN after the
        // DELETE frees what it deleted.
        // SONNY-2707: `SET r.x` on a variable-length relationship (a list of
        // edges) or on a path variable.
        // SONNY-3248 (round-4a review M-2): one SET clause assigned one
        // property of an element twice; the second silently won.
        // SONNY-6368: 22G0M, data exception - multiple assignments to a
        // graph element property (ISO/IEC 39075:2024 13.3 General Rule 7 a).
        // It answered 22G03 (invalid value type).
        error.RepeatedSetTarget => .{ .code = "22G0M", .message = "A SET clause assigns one property of an element more than once (or `SET n = {map}` beside another assignment to n); its values are evaluated together, so there is no order to settle them. Split it into two SET clauses" },
        // SONNY-3046: a pattern naming a variable the incoming row binds where
        // the join cannot constrain it is refused, not answered by binding
        // the name again.
        error.UnsupportedBoundVariableJoin => .{ .code = "0A000", .message = "A variable bound before this MATCH (passed on by WITH or NEXT) is named in a part with an OPTIONAL MATCH, a shortest path, a variable-length relationship, or as a path where it is a node or relationship (or the reverse); joining it there is not supported. Match the pattern with a new variable and compare it in a WHERE" },
        error.UnsupportedOptionalMatchShape => .{ .code = "0A000", .message = "A path variable or an inline LET in a query part with an OPTIONAL MATCH is not supported; return the pattern's nodes and relationships, and compute the value in a WITH after it" },
        error.OptionalPathVariable => .{ .code = "0A000", .message = "A path variable on an OPTIONAL MATCH pattern after the first is not supported; return the pattern's nodes and relationships instead" },
        error.VariableLengthPathWrite => .{ .code = "0A000", .message = "A SET or REMOVE cannot target a variable-length relationship variable (the list of its edges) or a path variable; target the path's nodes" },
        // SONNY-3384: a SET or REMOVE before a DELETE in one query runs only
        // on a variable the DELETE deletes, which the RETURN does not read.
        error.UnsupportedSetBeforeDelete => .{ .code = "0A000", .message = "A SET or REMOVE before a DELETE in one statement is supported only on a variable the statement deletes, and not read by its RETURN or ORDER BY; run the SET as a statement of its own" },
        error.DeleteReturnsDeletedElement => .{ .code = "0A000", .message = "A RETURN after DELETE cannot return an element the statement deletes (a node, an edge or a path through one), or a JSONB, XML, URL, DOMAIN, bit string or extended value; return its properties or an aggregate" },
        // SONNY-3040, SONNY-3041, SONNY-3043: a write clause the statement's
        // shape does not apply is refused, before anything is written, rather
        // than dropped.
        error.WriteClauseNotApplied => .{ .code = "0A000", .message = "This statement writes in a shape that is not supported: a statement that writes is accepted only in the allowlisted shapes (CREATE/INSERT; MERGE; MATCH ... [WHERE] SET/REMOVE/DELETE/CREATE/MERGE; MATCH ... WITH ... SET/REMOVE/DELETE, or one CREATE or MERGE; each after an optional WITH of values or an UNWIND, in a FOR body, under PROFILE, or in a UNION of MATCH ... SET parts), with every variable bound, and no write inside an expression. Split the statement" },
        // SONNY-6735: the write-shape check's variable-name limit
        // (`write_shape.Names.max`), named instead of the generic 0A000.
        error.TooManyWriteVariables => .{ .code = "54000", .message = "A statement that writes may name at most 4096 distinct variables and parameters" },
        error.TooManyWriteClauses => .{ .code = "54000", .message = "A query part may carry at most 1024 SET, REMOVE, CREATE and MERGE clauses" },
        error.TooManyLetDefinitions => .{ .code = "54000", .message = "A LET whose definitions read each other or contain a subquery may hold at most 4096 definitions" },
        // SONNY-3244: the parser's limits (gql/parser.zig `max_*`).
        error.TooManyStatements => .{ .code = "54000", .message = "A request may carry at most 1024 statements" },
        error.ParseMemoryLimit => .{ .code = "54000", .message = "Parsing the request needs more than 64 MiB" },
        // SONNY-6433: ISO/IEC 39075 Feature GH02 (the parser's own message is the same).
        error.UndirectedEdgeNotSupported => .{ .code = "0A000", .message = "undirected edges are not supported: Geode stores directed edges only, so an undirected edge pattern (~[ ]~, ~, <~[ ]~, ~[ ]~>; ISO/IEC 39075 Feature GH02) can be neither matched nor inserted. Use -[ ]-> or <-[ ]- (or -[ ]- to match either direction)" },
        // SONNY-6343: the parser's message (which names the shape) is the
        // detail where the parse outcome carries it.
        error.UnsupportedQueryShape => .{ .code = "0A000", .message = "This query shape is not supported: a NEXT after a statement with no RETURN or after a UNION, INTERSECT, EXCEPT or OTHERWISE, or an inline CALL other than a statement-level CALL { } followed by WITH, WHERE or RETURN" },
        error.QueryNestingTooDeep => .{ .code = "54001", .message = "Queries may nest at most 10 deep (WITH chain parts, CALL { }, IN (subquery), FOR bodies, CTE bodies)" },
        error.StringDataRightTruncation => .{ .code = "22001", .message = "String data right truncation" },
        error.InvalidKeyProvider => .{ .code = "42704", .message = "Invalid TDE key provider" },
        error.InvalidGuardrailConfiguration => .{ .code = "42704", .message = "Invalid CDC guardrail configuration" },
        // CANARY: REQ=REQ-SONNY-6331-ONE-PASSWORD-POLICY; FEATURE="Unified Password Policy Validation"; ASPECT=SqlstateMapping; STATUS=TESTED; TEST=tests/test_sonny6331_password_policy_paths.zig; OWNER=security; UPDATED=2026-11-12
        // SONNY-6331: a password the policy refuses (CREATE USER, ALTER USER
        // SET PASSWORD, geode.auth.user_create / user_reset_password /
        // user_change_password), with the rule it broke and the configured
        // limit; never the password. It named an older 8-character rule.
        error.PasswordTooShort,
        error.PasswordTooLong,
        error.PasswordMissingUppercase,
        error.PasswordMissingLowercase,
        error.PasswordMissingDigit,
        error.PasswordContainsSpaces,
        error.PasswordNotPassphrase,
        => blk: {
            const PasswordPolicy = @import("geode_auth").PasswordPolicy;
            break :blk .{ .code = "22000", .message = PasswordPolicy.geodeSecure().message(PasswordPolicy.violationOf(err).?) };
        },
        error.PasswordReuse => .{ .code = "22000", .message = "New password must not match the current password" },
        // SONNY-6645: a procedure or function name that identifies none is an
        // invalid reference (Table 8: 42002); both were the PostgreSQL 42883
        // undefined_function. BREAKING.
        error.UnknownProcedure => .{ .code = "42002", .message = "Unknown procedure" },
        // docs/@BUGS_731.md bug 8b: an unresolved scalar function used to
        // silently evaluate to NULL; surface it with the same
        // undefined_function SQLSTATE the procedure path uses.
        error.UnknownFunction => .{ .code = "42002", .message = "Unknown function" },
        // geode#877 (c): knn()/vector_knn() named a property no row supplies.
        // Previously an empty list with SQLSTATE 00000 — indistinguishable from
        // "no neighbours". Same diagnostic posture as UnknownFunction above.
        // CANARY: REQ=REQ-GEODE-877-KNN-UNKNOWN-PROPERTY; FEATURE="VectorKnn"; ASPECT=UnknownPropertyDiagnostic; STATUS=TESTED; TEST=tests/test_vector_knn_silent_failures.zig; OWNER=eval; UPDATED=2026-08-29
        error.UnknownProperty => .{ .code = "42002", .message = "Unknown property: no row in scope supplies this property" },
        // docs/@BUGS_731.md bug 8d: a wrong-arity / wrong-value function call
        // (e.g. the docs' `knn(d.embedding, $q, 10)`, which is missing the
        // metric and passes a vector where a property NAME belongs) reached the
        // generic 58000 "internal error" fallback. It is a caller error:
        // 22023 = invalid_parameter_value.
        error.InvalidArgs => .{ .code = "22023", .message = "Invalid arguments for function (an argument value the function does not accept) or procedure (a value, or a number of arguments, it does not accept)" },
        // SONNY-6555 item 5: an operand count is decided by the program text
        // (ISO/IEC 39075:2024 4.7.3 step 4).
        error.WrongArgumentCount => .{ .code = "42000", .message = "Wrong number of arguments: the function does not take that many operands" },
        error.Unauthenticated => .{ .code = "28000", .message = "Authentication required" },
        error.SessionInvalidated => .{ .code = "28000", .message = "Session invalidated due to credential or role change; no change of the statement was kept, and an open transaction was rolled back" },
        error.CommitLockTimeout => .{ .code = "40001", .message = "COMMIT could not lock the graph in time: the transaction was rolled back and nothing of it was committed; run it again from its start" },
        error.SessionInvalidatedPartway => .{ .code = "28000", .message = "Session invalidated due to credential or role change while the program ran: what its earlier statements changed is stored, nothing of this one or a later one is; do not send the whole program again" },
        error.AccessLostPartway => .{ .code = "42501", .message = "Permission denied: access was taken away while the program ran; what its earlier statements changed is stored, nothing of this one or a later one is; do not send the whole program again" },
        error.SessionInvalidatedNotAllUndone => .{ .code = "28000", .message = "Session invalidated due to credential or role change: the changes to graph data were undone; what was changed besides them (time-series points, indexes, constraints, accounts, policies) was not undone; look before sending it again" },
        error.AccessLostNotAllUndone => .{ .code = "42501", .message = "Permission denied: access was taken away. The changes to graph data were undone; what was changed besides them (time-series points, indexes, constraints, accounts, policies) was not undone; look before sending it again" },
        error.EdgeBackfillStopped => .{ .code = "42501", .message = graph_store.backfill_done.message() },
        error.AccessNotChecked => .{ .code = "58000", .message = "It could not be checked whether the request may still make its change; no change of the statement was kept" },
        error.FleMigrationStopped => .{ .code = "42501", .message = "Access was taken away while the field was encrypted: the batches done so far are kept, the other values are still in plain text; an administrator finishes it by running the migration again" },
        error.TenantDropStopped => .{ .code = "42501", .message = "Access was taken away while the tenant was dropped: rows deleted so far stay deleted, the tenant stays marked as being dropped; an administrator finishes it with geode.tenant.drop and cascade" },
        // CANARY: REQ=REQ-SONNY-6600-AUTH-ERROR-GQLSTATUS; FEATURE="AuthOutcomeClassification"; ASPECT=ProcedureGqlstatus; STATUS=TESTED; TEST=tests/test_sonny6600_auth_outcomes.zig; OWNER=security; UPDATED=2026-11-15
        // SONNY-6600: a credential check that could not run, reaching a
        // procedure (geode.auth.user_change_password's old-password check),
        // answers what HELLO answers (SONNY-6598), not the generic 58000
        // with the error's name. AuthUnavailable is retryable (the KDF or the
        // user store could not run, e.g. out of memory under load): 53000,
        // insufficient resources, the class OutOfMemory (53200) and the MFA
        // lockout (53400) use. AuthCredentialInvalid is the account's stored
        // hash being unusable, which a retry does not cure: 58000, the class
        // of the other damaged-stored-data errors (DataCorruption, ...).
        // Neither is 28000: the credential was not checked.
        // SecurityStoreUnavailable: a read of the stored security records
        // waited too long for their graph.
        error.AuthUnavailable, error.SecurityStoreUnavailable => .{ .code = "53000", .message = auth_unavailable_message },
        error.AuthCredentialInvalid => .{ .code = "58000", .message = auth_credential_invalid_message },
        error.Unauthorized => .{ .code = "42501", .message = "Permission denied" },
        error.TransactionNotPermitted => .{ .code = "42501", .message = "Permission denied: the user may no longer change the graph this transaction changed; the transaction was rolled back" },
        // GAP-0840: strict-tenancy rejected a tenant-scoped operation with no
        // concrete tenant scope (unset/empty/"default"). Surface as a
        // permission-denied class error rather than the generic internal fallback.
        error.TenantScopeRequired => .{ .code = "42501", .message = "Tenant scope required: strict tenancy is enabled and this session has no concrete tenant scope" },
        // SONNY-2733: geode.tenant.backfill_edge_tags refusals.
        error.TenantScopedSession => .{ .code = "42501", .message = "geode.tenant.backfill_edge_tags changes every tenant's edges; run it in a session with no tenant scope" },
        error.GraphLockHeld => .{ .code = "0A000", .message = "geode.tenant.backfill_edge_tags takes each graph's lock itself; send it as the only statement in its request" },
        error.BackfillInTransaction => .{ .code = "25000", .message = "geode.tenant.backfill_edge_tags cannot run inside a transaction: ROLLBACK would not undo its re-tags (a dry run can)" },
        error.BackfillProjection => .{ .code = "0A000", .message = "geode.tenant.backfill_edge_tags takes no RETURN or ORDER BY: it runs with no statement lock, and they would read the store; YIELD its columns instead" },
        // SONNY-6700: geode.storage.scrub refusals.
        error.ScrubLockHeld => .{ .code = "0A000", .message = "geode.storage.scrub takes each graph's lock itself; send it as the only statement in its request" },
        error.ScrubInTransaction => .{ .code = "25000", .message = "geode.storage.scrub cannot run inside a transaction: ROLLBACK would not undo it" },
        error.ScrubProjection => .{ .code = "0A000", .message = "geode.storage.scrub takes no RETURN or ORDER BY: it runs with no statement lock, and they would read the store; YIELD its columns instead" },
        // SONNY-2686: a MERGE whose pattern only nodes the session's row-level
        // security hides match is refused (nothing bound, updated or created)
        // rather than binding the hidden node or creating a duplicate of it.
        // CANARY: REQ=REQ-SONNY-2686-MERGE-ROW-VISIBILITY; FEATURE="MergeRowVisibility"; ASPECT=SqlstateMapping; STATUS=TESTED; TEST=tests/test_sonny2686_merge_rls.zig; OWNER=security; UPDATED=2026-09-25
        error.MergeMatchNotVisible => .{ .code = "42501", .message = "MergeMatchNotVisible: the MERGE pattern matches an existing node that row-level security hides from this session; the statement was refused, and nothing was bound, updated or created" },
        // SONNY-2817: the per-session, per-label limit on those refusals.
        error.MergeRefusalRateLimited => .{ .code = "53400", .message = "MergeRefusalRateLimited: this session was refused too many MERGEs for rows row-level security hides on a label of this graph; every MERGE naming that label is refused for 5 minutes, and nothing was bound, updated or created" },
        // SONNY-2691 item 5: the evaluator's row visibility was never
        // installed in this process; the statement is refused rather than
        // answered without the session's RLS policies.
        error.EvaluatorNotInitialized => .{ .code = "XX000", .message = "EvaluatorNotInitialized: the query evaluator's execution layer and row-level security are not initialized in this process; the statement was refused" },
        error.SearchNotPermitted => .{ .code = "42501", .message = "Access denied: READ_PLAINTEXT privilege required for encrypted searchable field" },
        // SONNY-6499: 22P02 is PostgreSQL's; GQL's is 22018 (Table 8).
        error.InvalidIpAddress => .{ .code = "22018", .message = "Invalid character value for cast: not an IP address" },
        error.InvalidMac, error.InvalidMacFormat, error.InvalidMacTag => .{ .code = "22018", .message = "Invalid character value for cast: not a MAC address" },
        error.DivisionByZero => .{ .code = "22012", .message = "Division by zero" },
        // SONNY-6291: the geode.auth.apikey_* procedures (no server-side
        // API-key store).
        // SONNY-6292: GRANT ROLE / ALTER USER SET ROLE / user_assign_role
        // of a custom role (it answered "assigned" and conferred nothing).
        error.CustomRoleMembershipNotSupported => .{ .code = "0A000", .message = "A custom role cannot be granted to a user: custom roles carry no privileges, so the grant would confer nothing. Grant a built-in role (admin, readwrite, user, readonly) or per-graph privileges (GRANT READ | WRITE | SCHEMA | ALL ON GRAPH <g> TO <user>)" },
        // SONNY-6369: ALTER USER SET ROLE / user_assign_role of a role other
        // than admin to a superuser (it answered "assigned" and changed nothing).
        error.SuperuserRoleFixed => .{ .code = "0A000", .message = "The user is a superuser: a superuser always holds the admin role, so another role would never take effect; nothing was changed" },
        error.ApiKeysNotSupported => .{ .code = "0A000", .message = "API keys are not supported by the server: the geode.auth.apikey_* procedures create, list, check and revoke nothing, and the handshake does not authenticate by key" },
        // SONNY-6291: user_show / user_permissions (SHOW PERMISSIONS FOR) of
        // a user that does not exist, for an Admin.
        // SONNY-6645: a user, index, constraint or attribute that does not
        // exist is an invalid reference, 42002 (it was the PostgreSQL 42704
        // undefined_object). BREAKING.
        error.UserNotFound => .{ .code = "42002", .message = "User does not exist" },
        // SONNY-6369: user_remove_attribute of an attribute the user does not
        // have (it answered 00000 "attribute ... not set").
        error.UserAttributeNotSet => .{ .code = "42002", .message = "The user has no such attribute; nothing was removed" },
        // SONNY-6359: auth procedure failures that answered 00000 with a
        // status row starting "error:" or "note:".
        error.UserAlreadyExists => .{ .code = "42710", .message = "User already exists" },
        error.ReservedUsername => .{ .code = "42939", .message = "Reserved user name: geode-cluster is the federation node identity and cannot be a user" },
        error.UnknownPrivilege => .{ .code = "22023", .message = "Unknown privilege: expected READ, WRITE, SCHEMA or ALL" },
        // SONNY-6367: geode.auth.mfa_verify / mfa_enable / user_import
        // refusals that answered 00000 with a status row.
        error.InvalidMfaCode => .{ .code = "28000", .message = "invalid token: the MFA code does not verify against the user's TOTP secret" },
        error.MfaNotEnrolled => .{ .code = "55000", .message = "mfa_not_enrolled: the user has no TOTP secret; run geode.auth.mfa_setup first" },
        error.MfaRateLimited => .{ .code = "53400", .message = "Too many failed MFA verifications for the user: locked out for 5 minutes" },
        // SONNY-6608: an MFA enrollment or on/off change that could not be
        // stored in the security graph was not applied.
        error.MfaChangeNotPersisted => .{ .code = "58030", .message = "The MFA change could not be saved to the security graph; it was not applied. Retry it" },
        error.FeatureDisabled => .{ .code = "0A000", .message = "Feature disabled on this server: the operation needs a feature that is turned off (MFA: start the server with GEODE_ENABLE_MFA=1)" },
        error.FipsUnsupported => .{ .code = "0A000", .message = "Not available under FIPS mode: the operation needs a primitive that is not FIPS-approved (Argon2id, BLAKE2b)" },
        // SONNY-3135 (N7d): geode.auth.grant(..., '*') (it stored a grant on a
        // graph named '*', which no request matches).
        error.GrantWildcardNotSupported => .{ .code = "0A000", .message = "A per-graph grant needs one graph: there is no grant on every graph ('*'). Give the user a built-in role, or create an allow policy for every graph (CREATE POLICY ... ON GRAPH *); nothing was changed" },
        error.GlobalPrivilegeNotSupported => .{ .code = "0A000", .message = "GRANT / REVOKE of a privilege needs ON GRAPH <graph>: there are no global per-privilege grants (global privilege is the user's role: admin, readwrite, user, readonly); nothing was changed" },
        error.NotImplemented, error.Unsupported => .{ .code = "0A000", .message = @errorName(err) },
        // SONNY-6570: a cdc.* procedure that cannot answer truthfully while
        // change capture is not implemented (the message names it and why),
        // and start / stop / reset_guardrails with no CDC engine.
        error.CdcNotImplemented => .{ .code = "0A000", .message = storage_dispatch.cdcNotImplementedMessage() },
        error.CdcUnavailableInCluster => .{ .code = "0A000", .message = "CdcUnavailableInCluster: change data capture is not available in cluster mode: changes replicated through the Raft log are not captured, so a stream here would silently miss them. Run CDC on a standalone server" },
        error.CdcResumeGap => .{ .code = "55000", .message = "CdcResumeGap: the change stream cannot continue from this position: changes after it are no longer retained (GEODE_CDC_STREAM_RETAIN), or it is from before a server restart or a pause in capture. Re-read the data, then resume from a new CALL cdc.subscribe() token (CALL cdc.get_events(0) reads the events still retained)" },
        error.CdcNotEnabled => .{ .code = "55000", .message = "CDC is not enabled: there is no CDC engine to start, stop or reset. On a standalone server CALL cdc.enable() starts it; a cluster member has none" },
        // GAP-0856: distributed EXPLAIN/PROFILE is intentionally node-local only.
        error.DistributedExplainUnsupported => .{ .code = "0A000", .message = @import("../distributed/distributed_explain.zig").unsupported_message },
        // GAP-0871: GQL BACKUP/RESTORE statements are intentionally unsupported;
        // the engine-backed CLI (`geode backup create` / `geode restore`) is the
        // supported surface. Stable message names the CLI alternative.
        error.GqlBackupRestoreUnsupported => .{ .code = "0A000", .message = execution.gql_backup_restore_unsupported_message },
        // RC-2 ("committed write -> client Timeout -> retry double-insert",
        // 2026-06-12): a clustered write's outcome must NOT be conflated into the
        // generic 58000 system-error class. Three distinct outcomes, each
        // separately recognizable by a client, so a committed-but-unknown write is
        // never retried blindly (which is what minted the duplicate row):
        //
        //   * error.Timeout -> CONNECTION-EXCEPTION class (08). The write MIGHT
        //     have committed but this node could not confirm its local-apply
        //     outcome within budget. The outcome is UNKNOWN: a client may retry
        //     ONLY with an idempotency key (RC-3). 08006 = connection_failure;
        //     the message states the outcome is unknown. Distinct from the
        //     not-applied class (40) below, so the client can tell "retry only
        //     with idempotency" from "retry freely against the leader".
        //   * error.ClusterNotLeader / error.ClusterWriteNotReplicable ->
        //     TRANSACTION-ROLLBACK class (40). The write definitively did NOT
        //     apply here (this node is a follower, or the leader could not
        //     replicate the write shape). Nothing mutated; safe to retry against
        //     the leader. 40001 = serialization_failure, the canonical
        //     "rolled back, safe to retry" code; both errors SHARE class 40 so a
        //     client treats them identically.
        // CANARY: REQ=REQ-DIST-CLUSTER-WRITE-OUTCOME-SQLSTATE; FEATURE="DistributedCluster"; ASPECT=ClusterErrorSqlstateMapping; STATUS=TESTED; TEST=tests/test_proto_util_cluster_error_mapping.zig; OWNER=transport; UPDATED=2026-06-12
        // The error NAME is retained in each message (a stable, wire-discoverable
        // token) so clients and regression suites that key on `ClusterNotLeader` /
        // `ClusterWriteNotReplicable` / `Timeout` continue to recognize the
        // outcome — RC-2 only requires distinct, non-58000 codes and a non-empty
        // message, not the removal of the name.
        error.Timeout => .{ .code = "08006", .message = "Timeout: cluster write outcome unknown — the entry may have committed but local apply could not be confirmed in time; retry ONLY with an idempotency key" },
        error.ClusterNotLeader => .{ .code = "40001", .message = "ClusterNotLeader: cluster write not applied here — this node is not the leader; retry against the current leader" },
        error.ClusterWriteNotReplicable => .{ .code = "40001", .message = "ClusterWriteNotReplicable: cluster write not applied here — the leader could not replicate this write shape; retry against the current leader" },
        // Audit GD-2: another write changed the node's labels or protected
        // values meanwhile, or the leader's store is behind its log.
        error.ClusterFleStateNotCurrent => .{ .code = "40001", .message = "ClusterFleStateNotCurrent: cluster write not applied: the labels or FLE-encrypted values of a node it writes changed meanwhile, or this leader has not applied its log yet; retry" },
        // SONNY-3348 (round 19): the leader could not propose a statement's
        // entry (nothing was proposed; nothing applied).
        error.ClusterProposeFailed => .{ .code = "40001", .message = "ClusterProposeFailed: cluster write not applied — the leader could not propose the statement's entry; retry against the current leader" },
        // GAP (write-path OOM, 2026-07-04): the legacy write-carrying MATCH
        // executor aborted because its materialization working set crossed the
        // configured budget — a loud, clean refusal instead of the OOM killer.
        // 53200 = SQLSTATE out_of_memory (class 53, insufficient resources).
        error.WriteQueryBudgetExceeded => .{ .code = "53200", .message = "WriteQueryBudgetExceeded: this write query's working set exceeded GEODE_WRITE_EXECUTOR_BUDGET_MB (default 8192; 0 disables) and was aborted before exhausting server memory. The statement's changes were undone (its undo record counts against the same budget, and so does what the open transactions of all sessions need to undo their changes: end those you can; a transaction whose changes need no more than 1 MiB to undo is not refused for the others). Narrow the MATCH (single-node indexed-equality point writes run engine-direct) or raise the budget" },
        // GAP-ENT-0044 (T5, 2026-07-05 live OOM): the read executor's
        // materialization working set crossed the configured budget — a loud,
        // clean refusal instead of the OOM killer taking the server.
        // 53200 = SQLSTATE out_of_memory (class 53, insufficient resources).
        error.ReadQueryBudgetExceeded => .{ .code = "53200", .message = "ReadQueryBudgetExceeded: this read query's working set exceeded GEODE_READ_EXECUTOR_BUDGET_MB (default 8192; 0 disables) and was aborted before exhausting server memory. No data was modified. Narrow the query (indexed GROUP BY/DISTINCT/count shapes are served O(distinct) from the index), add a LIMIT, or raise the budget" },
        // GAP-0959: a node scan reads one version of the data, and could no
        // longer. Both are safe to run again.
        error.ReadSnapshotTooOld => .{ .code = "53200", .message = "ReadSnapshotTooOld: more data changed while this read was running than GEODE_SCAN_SNAPSHOT_MAX_BYTES (default 64 MiB per read; four times that for all reads together, where the user whose reads keep the most gives way first) keeps for it. No data was modified. Run the read again, fetch its pages sooner, narrow it, or raise the limit" },
        error.ReadSnapshotLost => .{ .code = "40001", .message = "ReadSnapshotLost: this read could not finish on one version of the data: the graph was dropped, restored or rolled back while it ran, or replicated writes kept changing it. No data was modified. Run the read again, or narrow it" },
        // 24000 = SQLSTATE invalid_cursor_state.
        error.ReadCursorExpired => .{ .code = "24000", .message = "ReadCursorExpired: the next page of this result was not fetched within GEODE_SCAN_CURSOR_IDLE_SECONDS (default 60), or its user or graph had more open results than GEODE_SCAN_CURSORS_PER_USER (default 256) or GEODE_SCAN_CURSORS_PER_GRAPH (default 1024). No data was modified. Run the read again and fetch its pages sooner, or raise the limit" },
        // SEC-011: the rows left were read under the old rights.
        error.CursorAuthorizationChanged => .{ .code = "42501", .message = "CursorAuthorizationChanged: a policy, grant or field encryption right changed while this result was being fetched, so its remaining rows are withheld. Run the statement again" },
        // GAP-ENT-0045 (T5): the client's connection closed / timed out (or the
        // stall watchdog aborted a wedged handler) while the read was running;
        // the executor stopped at the next row/batch boundary instead of
        // burning CPU+RSS for an abandoned result.
        // 57014 = SQLSTATE query_canceled (class 57, operator intervention).
        // GAP-0959: a read past its deadline (`NodeScanStream.checkStopped`,
        // `read_regime.ReadHold`).
        error.ReadQueryTimeout => .{ .code = "57014", .message = "ReadQueryTimeout: this read did not finish, its waits and pages included, within GEODE_SCAN_QUERY_TIMEOUT_MS (default 300000; 0 disables), so any rows already returned are not the whole result. No data was modified. Narrow the read, fetch its pages sooner, or raise the limit" },
        error.ReadQueryCancelled => .{ .code = "57014", .message = "ReadQueryCancelled: the client disconnected or the server canceled this read (stall watchdog); execution aborted at a row/batch boundary. No data was modified" },
        // SONNY-1841: a per-stream QUIC CANCEL (or connection close / stall
        // watchdog) reached the write executor; the write-carrying mutation
        // aborted at a candidate/apply boundary and RELEASED the per-graph write
        // lock instead of holding it to the ~120 s deadline. SONNY-3348: the
        // statement's changes are undone (its undo record), as at the budget
        // abort.
        // 57014 = SQLSTATE query_canceled (class 57, operator intervention).
        error.WriteQueryCancelled => .{ .code = "57014", .message = "WriteQueryCancelled: the client canceled this write (per-stream CANCEL, disconnect, or stall watchdog); execution aborted at a row-mutation boundary and released the per-graph write lock. The statement's changes were undone" },
        // ENG-3911: an oversized property VALUE used to reach the client as
        // `PropertyKeyTooLong` under the generic 58000 system-error class — the
        // wrong noun AND a "the server broke" class for a documented resource
        // limit the caller simply crossed. Each refusal now gets its own
        // truthful arm here.
        // 54000 = SQLSTATE program_limit_exceeded (class 54, limit exceeded).
        // NOTE: since graph-storage v0.4.0 a value that overflows the ~8142-byte
        // inline per-entry budget SPILLS to a VarStore overflow chain instead of
        // failing, so this arm now fires only above the storage sanity cap
        // `GraphConfig.max_property_value_bytes` (default 1 MiB) — and the
        // storage layer raises `PropertyValueTooLarge` itself.
        // CANARY: REQ=REQ-ENG-3911-PROPERTY-VALUE-SIZE-ERROR; FEATURE="PropertyStorage"; ASPECT=OversizedValueErrorMapping; STATUS=TESTED; TEST=tests/test_eng3911_property_value_size_error.zig; OWNER=transport; UPDATED=2026-08-25
        error.PropertyValueTooLarge => .{ .code = "54000", .message = "PropertyValueTooLarge: the encoded property value exceeds the storage sanity cap on a single value (GraphConfig.max_property_value_bytes, default 1048576 bytes / 1 MiB). Values below the cap are stored in full — larger-than-page values spill to an overflow chain — so a VECTOR<f32> fits up to 262144 dimensions and a string up to ~1 MiB. Shorten the value or raise the cap deliberately" },
        error.PropertyKeyTooLong => .{ .code = "54000", .message = "PropertyKeyTooLong: the property key exceeds the 65535-byte maximum key length" },
        // ENG-3922(b): an over-cap vector literal used to be laundered
        // (VectorTooLarge -> InvalidFormat -> TypeMismatch) and land in the
        // `else` arm below as 58000 "internal system error" — a server fault
        // class for a documented resource limit the caller simply crossed. Same
        // wrong-class bug, and the same fix shape, as the ENG-3911 arms above.
        // 54000 = SQLSTATE program_limit_exceeded (class 54, limit exceeded).
        // CANARY: REQ=REQ-ENG-3922-VECTOR-DIM-GUARD; FEATURE="VectorF32"; ASPECT=OverCapErrorMapping; STATUS=TESTED; TEST=tests/test_eng3922_dim_guard.zig; OWNER=transport; UPDATED=2026-08-29
        error.VectorTooLarge => .{ .code = "54000", .message = "VectorTooLarge: the vector dimension exceeds the maximum of 65535 elements (VectorF32.dim / VectorI32.dim are u16). Reduce the embedding dimension" },
        // SONNY-3181: an expression nested deeper than the evaluating thread's
        // stack holds (lists, calls or CASE inside one another; operator and
        // member chains are evaluated with loops). 54001 = SQLSTATE
        // statement_too_complex (class 54, program limit exceeded).
        error.ExpressionTooDeep => .{ .code = "54001", .message = "ExpressionTooDeep: the expression nests too deeply to evaluate on this server thread's stack; flatten it" },
        // REQ-GQL-028: the graph's first-touch hydration failed and it is
        // quarantined; reads and writes of it fail closed until the server
        // reopens it. A storage corruption error from the build is reported
        // as itself (58000 ChecksumMismatch / DataCorruption / InvalidData).
        error.GraphQuarantined => .{ .code = "58000", .message = "GraphQuarantined: the graph's indexes could not be loaded from storage, so it is quarantined and refuses reads and writes; see the server log, then restart the server" },
        // SONNY-6517 item 1: an allocation failure (a parse's included, which
        // was answered as a syntax error) is SQLSTATE 53200 out_of_memory
        // (class 53, insufficient resources), as the read and write budgets
        // are; it fell through to 58000.
        // SONNY-6716: no-steal keeps every page a statement dirtied in the buffer
        // pool until it ends; a statement that dirties more pages than the pool
        // holds fails (class 53) and is undone, instead of falling through to 58000.
        error.BufferPoolFull => .{ .code = "53200", .message = "BufferPoolFull: this statement changes more data than the buffer pool can hold (GEODE_BUFFER_POOL_PAGES). Nothing was applied; split the statement into smaller ones or raise GEODE_BUFFER_POOL_PAGES" },
        error.OutOfMemory => .{ .code = "53200", .message = "OutOfMemory: the server could not allocate the memory this request needs. Retry, or narrow the request" },
        // CANARY: REQ=REQ-SONNY-6528-CORRUPTION-MESSAGES; FEATURE="StorageIntegrity"; ASPECT=OperatorMessage; STATUS=TESTED; TEST=tests/test_sonny6528_corruption_messages.zig; OWNER=storage; UPDATED=2026-11-14
        // SONNY-6528 (5): the storage corruption errors (a read that found
        // the damage, every statement on a quarantined graph) said only
        // their name. 58000 still (the class GraphQuarantined uses); no path.
        // SONNY-6612 (3): the storage read / write failures SONNY-6594 and
        // SONNY-6607 surface, and the tenant lifecycle refusals.
        error.StorageReadFailed => .{ .code = "58000", .message = "StorageReadFailed: a node or edge this statement needed could not be read from storage (the cause is in the server log). The statement failed and made no change; it never answers without the rows it could not read. Retry it; if it keeps failing, check the storage and the server log" },
        error.StorageWriteFailed => .{ .code = "58000", .message = "StorageWriteFailed: the storage engine could not apply a write of this statement (the cause is in the server log). The statement failed and its changes were undone. Retry it; if it keeps failing, check the storage and the server log" },
        error.TenantDropping => .{ .code = "42501", .message = "TenantDropping: this session's tenant is being dropped (a DROP that did not finish), so its statements are refused. Finish the drop with CALL geode.tenant.drop, then connect with another tenant" },
        // SONNY-7102: tenant-binding grant arguments, and CDC refused under
        // strict tenancy (its change events carry no tenant scope).
        error.InvalidBindingScope => .{ .code = "22023", .message = "InvalidBindingScope: a tenant-binding grant names a concrete tenant id or '*' (any tenant); \"default\" and an empty or malformed id are not tenants" },
        error.InvalidUsername => .{ .code = "22023", .message = "InvalidUsername: the user name cannot hold a tenant-binding grant (empty, longer than 256 bytes, or a quote, backslash, brace, whitespace or control character)" },
        // SONNY-7111: CDC is tenant-bound; what stays refused under strict
        // tenancy is the process-wide surface, and a session with no tenant.
        error.CdcRefusedStrictTenancy => .{ .code = "42501", .message = "CdcRefusedStrictTenancy: under strict tenancy a CDC consumer must be bound to a tenant (this session has none), and the process-wide CDC control and diagnostics (every tenant's) are refused. A tenant-bound session reads its own change events with CALL cdc.subscribe() / CALL cdc.get_events() (SONNY-7111)" },
        error.CdcCrossTenant => .{ .code = "42501", .message = "CdcCrossTenant: a CDC consumer reads only its own session's tenant's change events; the call named another tenant's stream (SONNY-7111)" },
        error.UnknownRole => .{ .code = "22023", .message = "UnknownRole: no such role. The built-in roles are admin, readwrite, user and readonly" },
        error.TenantNotFound => .{ .code = "42704", .message = "TenantNotFound: no such tenant is registered. CALL geode.tenant.list() names the registered ones" },
        error.TenantNotRegistered => .{ .code = "42501", .message = "TenantNotRegistered: this session's tenant is not in the tenant registry, so its statements are refused. Register it (CALL geode.tenant.create) or connect with a registered tenant" },
        error.TenantRegistryOrphanParent => .{ .code = "58000", .message = "TenantRegistryOrphanParent: the tenant registry holds a tenant whose parent tenant is not registered, so the tenant hierarchy cannot be rebuilt and the server refuses to start. Restore the registry from a backup, or re-parent or remove the tenant; the server log names it" },
        error.DataCorruption => .{ .code = "58000", .message = "DataCorruption: the graph's stored data is damaged (records the storage engine counts are missing or inconsistent). The statement was refused and returned no partial result; a graph found damaged when it was loaded is quarantined and refuses every read and write. Restore the graph from a backup, or remove it with DROP GRAPH; the server log names the graph and the check that failed" },
        error.ChecksumMismatch => .{ .code = "58000", .message = "ChecksumMismatch: a page of the graph's stored data failed its checksum (the bytes read back are not the bytes written). The statement was refused and returned no partial result; a graph found damaged when it was loaded is quarantined and refuses every read and write. Restore the graph from a backup, or remove it with DROP GRAPH; the server log names the graph and the page" },
        error.InvalidData => .{ .code = "58000", .message = "InvalidData: a record of the graph's stored data could not be decoded (it is malformed). The statement was refused and returned no partial result; a graph found damaged when it was loaded is quarantined and refuses every read and write. Restore the graph from a backup, or remove it with DROP GRAPH; the server log names the graph and the record" },
        // SONNY-6524: graph-storage refused to open the graph because its
        // shards' label dictionaries disagree on what a label id used by
        // records means; serving it could return wrong labels.
        error.LabelDictionaryDiverged => .{ .code = "58000", .message = "LabelDictionaryDiverged: the graph's shard label dictionaries disagree, so it is not opened and refuses reads and writes; other graphs are unaffected. The server log names the graph and says whether GEODE_LABEL_DICT_ADOPT_SHARD0 can repair it or it needs a manual repair" },
        // CANARY: REQ=REQ-SONNY-6590-SIDE-FILE-REFUSAL; FEATURE="TDEFileLevelEncryption"; ASPECT=OperatorMessage; STATUS=TESTED; TEST=tests/test_sonny6590_tde_side_files.zig; OWNER=security; UPDATED=2026-11-15
        // SONNY-6590: graph-storage 0.4.17 seals the files that hold the
        // graph's label, relationship-type and property-key names under TDE
        // and refuses to open the graph when one cannot be read under the
        // configured key. No key material or file content is echoed.
        error.SideFileEncrypted => .{ .code = "58000", .message = "SideFileEncrypted: the graph's storage files are encrypted at rest (TDE) but the server has no encryption key, so the graph is not opened and refuses reads and writes; other graphs are unaffected. Restart the server with the GEODE_TDE_KEY the graph was written with. The server log names the graph" },
        error.SideFileAuthFailed => .{ .code = "58000", .message = "SideFileAuthFailed: a file of the graph's encrypted storage did not authenticate under the server's encryption key (the key is not the one the graph was written with, or the file was modified or copied from another graph), so the graph is not opened and refuses reads and writes; other graphs are unaffected. Restart with the GEODE_TDE_KEY the graph was written with, or restore the graph's directory from a backup. The server log names the graph" },
        error.SideFileNotSealed => .{ .code = "58000", .message = "SideFileNotSealed: a file of the graph's storage is in plaintext although the graph's files are encrypted at rest (it was replaced, possibly by an older geode or by hand), so the graph is not opened and refuses reads and writes; other graphs are unaffected. Restore the graph's directory from a backup. The server log names the graph" },
        // SONNY-6616: graph-storage >= 0.4.20 reports a graph whose
        // manifests or WAL do not authenticate under the key as itself (it
        // was NoManifest, which read as a missing graph).
        error.EncryptionKeyMismatch => .{ .code = "58000", .message = "EncryptionKeyMismatch: the graph's storage does not authenticate under the server's encryption key (GEODE_TDE_KEY is not the key the graph was written with, it was written without one, or its manifests or write-ahead log were modified), so the graph is not opened and refuses reads and writes; other graphs are unaffected. Restart with the GEODE_TDE_KEY the graph was written with, or restore the graph's directory from a backup. The server log names the graph" },
        // CANARY: REQ=REQ-SONNY-6642-WAL-CORRUPTED-QUARANTINE; FEATURE="StorageIntegrity"; ASPECT=OperatorMessage; STATUS=TESTED; TEST=tests/test_sonny6642_wal_corrupted_quarantine.zig; OWNER=storage; UPDATED=2026-11-15
        // SONNY-6642: graph-storage >= 0.4.20 refuses to open a graph whose
        // WAL has a damaged record followed by valid ones (not a torn tail)
        // and leaves the log untouched; it was the generic GraphQuarantined.
        error.WalCorrupted => .{ .code = "58000", .message = "WalCorrupted: a record in the middle of the graph's write-ahead log is damaged and valid records follow it, so the log cannot be replayed without losing committed writes; the graph is not opened and refuses reads and writes, and the log is left as it was. Other graphs are unaffected. Restore the graph's directory from a backup (or remove the graph with DROP GRAPH). The server log names the graph and the byte offset of the damaged record" },
        error.TimeseriesNeedsTdeKey => .{ .code = "58000", .message = "TimeseriesNeedsTdeKey: the graph's time-series data is encrypted at rest but the server runs without GEODE_TDE_KEY (or with GEODE_TS_TDE=0), so the graph is not opened and refuses reads and writes; other graphs are unaffected. Restart with the GEODE_TDE_KEY it was written with and without GEODE_TS_TDE=0. The server log names the graph" },
        error.TimeseriesNotEncrypted => .{ .code = "58000", .message = "TimeseriesNotEncrypted: the graph holds time-series data written in plaintext before TDE covered time-series, and the server will not keep plaintext data under GEODE_TDE_KEY, so the graph is not opened and refuses reads and writes; other graphs are unaffected. See docs/TDE_FILE_LEVEL_ENCRYPTION.md: start with GEODE_TS_TDE=0 to read it as plaintext, export it, and remove the graph's timeseries directory. The server log names the graph" },
        // CANARY: REQ=REQ-SONNY-6527-LABEL-ID-SPACE; FEATURE="StorageIntegrity"; ASPECT=OperatorMessage; STATUS=TESTED; TEST=tests/test_sonny6529_abort_quarantine.zig; OWNER=storage; UPDATED=2026-11-15
        // SONNY-6527: graph-storage 0.4.16 refuses a new label or
        // relationship-type name once ids 0..maxInt(u32)-1 are taken (it
        // used to wrap and reuse ids). 54000 = SQLSTATE program_limit_exceeded.
        error.LabelIdSpaceExhausted => .{ .code = "54000", .message = "LabelIdSpaceExhausted: the graph has used every label id (4,294,967,295 label and relationship-type names), so no new name can be created; statements using existing labels and types still run. Nothing was written" },
        // CANARY: REQ=REQ-SONNY-6529-ABORT-NOT-UNDONE; FEATURE="TransactionManagement"; ASPECT=OperatorMessage; STATUS=TESTED; TEST=tests/test_sonny6529_abort_quarantine.zig; OWNER=storage; UPDATED=2026-11-15
        // SONNY-6529: graph-storage could not undo an aborted transaction
        // (its writes stay in the shard's pages, which then refuse every
        // write and checkpoint), or a commit failed after the store's
        // in-memory copy took the writes. Nothing uncommitted reached disk.
        error.AbortNotUndone => .{ .code = "58000", .message = "AbortNotUndone: the storage engine could not undo a transaction that was rolled back, so the graph refuses reads and writes until it is reopened; other graphs are unaffected. Committed data on disk is intact and the rolled-back writes were not made durable: restart the server to reopen the graph at its committed state. The server log names the graph and the operation" },
        error.CommitFailed => .{ .code = "58000", .message = "CommitFailed: a transaction of the graph could not be committed to storage and was undone there, but the server's in-memory copy of the graph still held its writes, so the graph refuses reads and writes until it is reopened; other graphs are unaffected. Committed data on disk is intact: check the storage (disk full, I/O errors), then restart the server to reopen the graph at its committed state. The server log names the graph and the error" },
        else => .{ .code = "58000", .message = @errorName(err) },
    };
}

// CANARY: REQ=REQ-SONNY-6547-TRANSPORT-PARITY; FEATURE="StorageIntegrity"; ASPECT=SharedHandlerErrorAnswer; STATUS=TESTED; TEST=tests/test_sonny6547_transport_parity.zig; OWNER=transport; UPDATED=2026-11-14
/// SONNY-6547 (1): the answer to an error a request handler did not answer
/// itself, when the error is one the client must be told about as itself: a
/// limit the statement ran into (`eval.isResourceLimitError`) or the
/// storage-integrity refusal of a graph (`graph_store.GraphQuarantineError`).
/// Null for any other error. The node-scan stream's errors were answered
/// only for a limit and returned out of the handler otherwise, so a scan of
/// a damaged graph failed the gRPC call and answered QUIC with the generic
/// "Internal Server Error".
pub fn statementErrorInfo(err: anyerror) ?ErrorInfo {
    if (eval.isResourceLimitError(err)) return mapError(err);
    return switch (err) {
        error.GraphQuarantined,
        error.ChecksumMismatch,
        error.DataCorruption,
        error.InvalidData,
        error.LabelDictionaryDiverged,
        error.AbortNotUndone,
        error.CommitFailed,
        error.SideFileEncrypted,
        error.SideFileAuthFailed,
        error.SideFileNotSealed,
        error.TimeseriesNotEncrypted,
        error.TimeseriesNeedsTdeKey,
        error.EncryptionKeyMismatch,
        error.WalCorrupted,
        // SONNY-6605: a graph's hydration failed transiently (the graph is
        // built again on its next access); OutOfMemory is a limit above.
        error.SystemResources,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        error.ThreadQuotaExceeded,
        error.LockedMemoryLimitExceeded,
        error.NoSpaceLeft,
        error.DiskQuota,
        error.WouldBlock,
        error.DeviceBusy,
        // SONNY-6659: retryable (40001), not an internal error.
        error.WriteConflict,
        error.GraphWriteLockTimeout,
        // The statement's user could not be checked: retryable (53000).
        error.AuthUnavailable,
        error.SecurityStoreUnavailable,
        => mapError(err),
        else => null,
    };
}

/// SONNY-6547 (1): the answer both transports give to an error a request
/// handler failed with: `statementErrorInfo`, else the generic 58000
/// "Internal Server Error" (the error's name is logged, not sent).
pub fn unhandledErrorInfo(err: anyerror) ErrorInfo {
    return statementErrorInfo(err) orelse .{ .code = "58000", .message = "Internal Server Error" };
}

pub fn buildStatus(allocator: std.mem.Allocator, status_class: []const u8, flagger_findings: []const []const u8) !schema.Status {
    return buildStatusFull(allocator, status_class, &.{}, flagger_findings);
}

pub fn buildStatusFull(
    allocator: std.mem.Allocator,
    status_class: []const u8,
    additional_statuses: []const []const u8,
    flagger_findings: []const []const u8,
) !schema.Status {
    var flags = std.ArrayList([]const u8).initCapacity(allocator, flagger_findings.len) catch return error.OutOfMemory;
    for (flagger_findings) |flag| {
        try flags.append(allocator, try allocator.dupe(u8, flag));
    }

    var additional = std.ArrayList([]const u8).initCapacity(allocator, additional_statuses.len) catch return error.OutOfMemory;
    for (additional_statuses) |status| {
        try additional.append(allocator, try allocator.dupe(u8, status));
    }

    return .{
        .status_class = try allocator.dupe(u8, status_class),
        .status_subclass = "",
        .additional_statuses = additional,
        .flagger_findings = flags,
    };
}

pub fn buildSchemaDefinition(allocator: std.mem.Allocator, result: *const execution.ExecutionResult) !schema.SchemaDefinition {
    var cols = std.ArrayList(schema.ColumnDefinition).initCapacity(allocator, result.columns.len) catch return error.OutOfMemory;
    for (result.columns, 0..) |name, idx| {
        const type_name = inferColumnType(result.rows, idx);
        const col = schema.ColumnDefinition{
            .name = try allocator.dupe(u8, name),
            .type = try allocator.dupe(u8, type_name),
        };
        try cols.append(allocator, col);
    }
    return .{ .columns = cols };
}

pub fn buildDataPage(
    allocator: std.mem.Allocator,
    result: *const execution.ExecutionResult,
    start: usize,
    page_size: usize,
    ordered: bool,
    order_keys: []const []const u8,
) !schema.DataPage {
    const page_len = if (page_size == 0) 1000 else page_size;
    if (start >= result.rows.len) {
        return schema.DataPage{
            .rows = std.ArrayList(schema.Row).empty,
            .final = true,
            .ordered = ordered,
            .order_keys = try dupOrderKeys(allocator, order_keys),
            .update_counts = updateCountsToProto(result.update_counts), // SONNY-2822
        };
    }

    const end = @min(start + page_len, result.rows.len);
    var page = try buildDataPageFromRows(allocator, result.rows[start..end], end == result.rows.len, ordered, order_keys);
    if (page.final) page.update_counts = updateCountsToProto(result.update_counts); // SONNY-2822
    return page;
}

// CANARY: REQ=REQ-SONNY-2822-UPDATE-COUNTS; FEATURE="WireProtocol"; ASPECT=FinalPageUpdateCounts; STATUS=TESTED; TEST=tests/test_sonny2822_update_counts.zig; OWNER=transport; UPDATED=2026-11-22
/// SONNY-2822: a statement's update counts as the final DataPage carries
/// them. Every final page has them (all zeros for a read: a client can tell
/// a server that reports counts from one that predates them).
pub fn updateCountsToProto(counts: execution.UpdateCounts) schema.UpdateCounts {
    var out: schema.UpdateCounts = .{};
    inline for (@typeInfo(execution.UpdateCounts).@"struct".fields) |f| @field(out, f.name) = @field(counts, f.name);
    return out;
}

pub fn buildDataPageFromRows(
    allocator: std.mem.Allocator,
    rows_slice: []const []const value_types.Value,
    final: bool,
    ordered: bool,
    order_keys: []const []const u8,
) !schema.DataPage {
    const row_count = rows_slice.len;

    var rows = std.ArrayList(schema.Row).initCapacity(allocator, row_count) catch return error.OutOfMemory;
    try rows.resize(allocator, row_count);

    // GAP-0257 fix: Use sequential serialization for all data page sizes.
    // The old parallel serialization path caused memory corruption on large
    // result sets (1000+ rows), producing "58000: Internal Server Error".
    // Sequential serialization is safe and fast enough — per-row protobuf
    // conversion is lightweight (mostly string duplication), and the cost of
    // creating/destroying a thread pool per data page exceeds any parallelism
    // benefit for typical workloads.
    for (rows_slice, 0..) |row_values, i| {
        var values = std.ArrayList(schema.Value).initCapacity(allocator, row_values.len) catch return error.OutOfMemory;
        for (row_values) |val| {
            const proto_val = try valueToProto(allocator, val);
            try values.append(allocator, proto_val);
        }
        rows.items[i] = .{ .values = values };
    }

    return schema.DataPage{
        .rows = rows,
        .final = final,
        .ordered = ordered,
        .order_keys = try dupOrderKeys(allocator, order_keys),
        // SONNY-2822: rows with no executor result behind them (a streamed
        // read, an empty answer) changed nothing; a caller with counts sets
        // its own (`buildDataPage`, the QUIC write fast paths).
        .update_counts = if (final) .{} else null,
    };
}

fn dupOrderKeys(allocator: std.mem.Allocator, keys: []const []const u8) !std.ArrayList([]const u8) {
    var list = std.ArrayList([]const u8).initCapacity(allocator, keys.len) catch return error.OutOfMemory;
    for (keys) |key| {
        try list.append(allocator, try allocator.dupe(u8, key));
    }
    return list;
}

/// Rows the node-scan fast path builds before its schema frame
/// (`NodeScanStream.prefetchSchemaSample`, SONNY-1221). SONNY-6562: a stream
/// those rows exhaust is typed from them exactly as the executor's result
/// (`inferColumnType` reads every row); a longer one has not been read when
/// the frame is sent, so its projection columns are declared ANY.
pub const column_type_sample_rows: usize = 10;

// CANARY: REQ=REQ-SONNY-6562-DECLARED-TYPE; FEATURE="ResultMetadata"; ASPECT=ColumnTypeFromAllRows; STATUS=TESTED; TEST=tests/test_sonny6562_wire_metadata.zig; OWNER=server; UPDATED=2026-11-15
/// SONNY-6562: a column's declared type is the combination of the types of
/// all its values (ISO/IEC 39075:2024 14.2 SR for a UNION's operands, 22.18 /
/// 22.19; `type_helpers.combineTypeNames`): NULL when every value is null,
/// ANY when values of different primary base types meet. It was the type of
/// the first non-null value among the first 10 rows, so a UNION, an ORDER BY
/// or a later row could hold a value its declared type contradicts.
fn inferColumnType(rows: [][]value_types.Value, col_idx: usize) []const u8 {
    var declared: []const u8 = "NULL";
    for (rows) |row| {
        if (col_idx >= row.len) continue;
        const val = row[col_idx];
        if (val == .Null) continue;
        declared = type_helpers.combineTypeNames(declared, type_helpers.getTypeName(val));
        if (std.mem.eql(u8, declared, "ANY")) break;
    }
    return declared;
}

pub fn valueToProto(allocator: std.mem.Allocator, value: value_types.Value) !schema.Value {
    return switch (value) {
        .Null => .{ .kind = .{ .null_val = .{} } },
        .Bool => |b| .{ .kind = .{ .bool_val = b } },
        .Int => |i| .{ .kind = .{ .int_val = .{ .value = i, .kind = .INT } } },
        .SmallInt => |i| .{ .kind = .{ .int_val = .{ .value = i, .kind = .SMALLINT } } },
        .BigInt => |i| .{ .kind = .{ .int_val = .{ .value = i, .kind = .BIGINT } } },
        .Real => |f| .{ .kind = .{ .double_val = .{ .value = @floatCast(f), .kind = .REAL } } },
        .Double => |f| .{ .kind = .{ .double_val = .{ .value = f, .kind = .DOUBLE } } },
        .Str => |s| .{ .kind = .{ .string_val = .{ .value = try allocator.dupe(u8, s), .kind = .STRING } } },
        .Char => |c| .{ .kind = .{ .string_val = .{ .value = try allocator.dupe(u8, c.data), .kind = .CHAR } } },
        .Varchar => |v| .{ .kind = .{ .string_val = .{ .value = try allocator.dupe(u8, v.data), .kind = .VARCHAR } } },
        .Text => |t| .{ .kind = .{ .string_val = .{ .value = try allocator.dupe(u8, t), .kind = .TEXT } } },
        .Decimal => |d| blk: {
            const coeff_str = try std.fmt.allocPrint(allocator, "{d}", .{d.coeff});
            const orig_repr = if (d.orig_repr) |repr| try allocator.dupe(u8, repr) else if (d.scale > 0) try reconstructDecimalRepr(allocator, d.coeff, d.scale) else try allocator.dupe(u8, coeff_str);
            break :blk .{ .kind = .{ .decimal_val = .{
                .coeff = coeff_str,
                .scale = d.scale,
                .orig_scale = d.orig_scale,
                .orig_repr = orig_repr,
            } } };
        },
        .Bytea => |b| .{ .kind = .{ .bytes_val = .{ .value = try allocator.dupe(u8, b), .kind = .BYTEA } } },
        .List => |list| blk: {
            var values = std.ArrayList(schema.Value).initCapacity(allocator, list.len) catch return error.OutOfMemory;
            for (list) |item| {
                try values.append(allocator, try valueToProto(allocator, item));
            }
            break :blk .{ .kind = .{ .list_val = .{ .values = values } } };
        },
        .Map => |map| blk: {
            var entries = std.ArrayList(schema.MapEntry).initCapacity(allocator, map.count()) catch return error.OutOfMemory;
            var it = map.iterator();
            while (it.next()) |entry| {
                const key = try allocator.dupe(u8, entry.key_ptr.*);
                const val = try valueToProto(allocator, entry.value_ptr.*);
                try entries.append(allocator, .{ .key = key, .value = val });
            }
            break :blk .{ .kind = .{ .map_val = .{ .entries = entries } } };
        },
        .Node => |node| .{ .kind = .{ .node_val = try nodeToProto(allocator, node.*) } },
        .Edge => |edge| .{ .kind = .{ .edge_val = try edgeToProto(allocator, edge.*) } },
        .Path => |path| blk: {
            var nodes = std.ArrayList(schema.NodeValue).initCapacity(allocator, path.nodes.len) catch return error.OutOfMemory;
            for (path.nodes) |n| {
                try nodes.append(allocator, try nodeToProto(allocator, n.*));
            }
            var edges = std.ArrayList(schema.EdgeValue).initCapacity(allocator, path.edges.len) catch return error.OutOfMemory;
            for (path.edges) |e| {
                try edges.append(allocator, try edgeToProto(allocator, e.*));
            }
            break :blk .{ .kind = .{ .path_val = .{ .nodes = nodes, .edges = edges } } };
        },
        .ExtValue => |ext| .{ .kind = .{ .ext_val = try extValueToProto(allocator, ext) } },
        .Date => |d| .{ .kind = .{ .ext_val = try textExt(allocator, "DATE", try d.toString(allocator)) } },
        .Time => |t| .{ .kind = .{ .ext_val = try textExt(allocator, "TIME", try t.toString(allocator)) } },
        .TimeTZ => |t| .{ .kind = .{ .ext_val = try textExt(allocator, "TIMETZ", try t.toString(allocator)) } },
        .Timestamp => |t| .{ .kind = .{ .ext_val = try textExt(allocator, "TIMESTAMP", try t.toString(allocator)) } },
        .TimestampTZ => |t| .{ .kind = .{ .ext_val = try textExt(allocator, "TIMESTAMPTZ", try t.toString(allocator)) } },
        .Interval => |i| .{ .kind = .{ .ext_val = try textExt(allocator, "INTERVAL", try i.toString(allocator)) } },
        .Json => |j| .{ .kind = .{ .ext_val = try textExt(allocator, "JSON", try allocator.dupe(u8, j)) } },
        .Jsonb => |jb| .{ .kind = .{ .ext_val = try textExt(allocator, "JSONB", try allocator.dupe(u8, jb.data)) } },
        .Xml => |x| .{ .kind = .{ .ext_val = try textExt(allocator, "XML", try allocator.dupe(u8, x.data)) } },
        .Url => |u| .{ .kind = .{ .ext_val = try textExt(allocator, "URL", try u.toString(allocator)) } },
        .Domain => |d| .{ .kind = .{ .ext_val = try textExt(allocator, "DOMAIN", try d.toString(allocator)) } },
        .UUID => |u| .{ .kind = .{ .ext_val = try textExt(allocator, "UUID", try u.toStringAlloc(allocator)) } },
        .BitString => |b| .{ .kind = .{ .ext_val = try textExt(allocator, "BIT", try b.toString(allocator)) } },
        .VarBit => |b| .{ .kind = .{ .ext_val = try textExt(allocator, "VARBIT", try b.toString(allocator)) } },
        .IntRange => |r| .{ .kind = .{ .ext_val = try textExt(allocator, "INT4RANGE", try r.toString(allocator)) } },
        .Enum => |e| .{ .kind = .{ .ext_val = try textExt(allocator, "ENUM", try std.fmt.allocPrint(allocator, "{d}:{d}", .{ e.type_id, e.value_ordinal })) } },
    };
}

fn nodeToProto(allocator: std.mem.Allocator, node: graph_store.Node) !schema.NodeValue {
    var labels = std.ArrayList([]const u8).initCapacity(allocator, node.labels.len) catch return error.OutOfMemory;
    for (node.labels) |label| {
        try labels.append(allocator, try allocator.dupe(u8, label));
    }
    var props = std.ArrayList(schema.MapEntry).initCapacity(allocator, node.properties.count()) catch return error.OutOfMemory;
    var it = node.properties.iterator();
    while (it.next()) |entry| {
        const key = try allocator.dupe(u8, entry.key_ptr.*);
        // SONNY-6327: through the FLE read policy (RETURN n sent the stored
        // bytes: ciphertext, to every principal).
        const val = try entityPropertyToProto(allocator, fle_values.nodeOwner(&node), entry.key_ptr.*, entry.value_ptr.*);
        try props.append(allocator, .{ .key = key, .value = val });
    }
    return .{
        .id = node.id,
        .labels = labels,
        .properties = props,
    };
}

fn edgeToProto(allocator: std.mem.Allocator, edge: graph_store.Edge) !schema.EdgeValue {
    var props = std.ArrayList(schema.MapEntry).initCapacity(allocator, edge.properties.count()) catch return error.OutOfMemory;
    var it = edge.properties.iterator();
    while (it.next()) |entry| {
        const key = try allocator.dupe(u8, entry.key_ptr.*);
        const val = try entityPropertyToProto(allocator, fle_values.edgeOwner(&edge), entry.key_ptr.*, entry.value_ptr.*);
        try props.append(allocator, .{ .key = key, .value = val });
    }
    return .{
        .id = edge.id,
        .from_id = edge.from_id,
        .to_id = edge.to_id,
        .label = try allocator.dupe(u8, edge.label),
        .properties = props,
    };
}

// CANARY: REQ=REQ-SONNY-6327-FLE-READ-POLICY; FEATURE="FieldLevelEncryption"; ASPECT=WireEncoding; STATUS=TESTED; TEST=tests/test_sonny6327_fle_read_gaps.zig; OWNER=security; UPDATED=2026-11-11
/// SONNY-6327: a property of a whole node, edge or path on the wire, through
/// the shared FLE read policy for a whole entity (`fle_values.readForEntity`).
fn entityPropertyToProto(
    allocator: std.mem.Allocator,
    owner: fle_values.Owner,
    key: []const u8,
    value: graph_store.PropertyValue,
) !schema.Value {
    const shown = try fle_values.readForEntity(allocator, owner, key, value);
    defer shown.deinit(allocator);
    return propertyValueToProto(allocator, shown.value);
}

fn propertyValueToProto(allocator: std.mem.Allocator, value: graph_store.PropertyValue) !schema.Value {
    return switch (value) {
        .Null => .{ .kind = .{ .null_val = .{} } },
        .Bool => |b| .{ .kind = .{ .bool_val = b } },
        .Int => |i| .{ .kind = .{ .int_val = .{ .value = i, .kind = .INT } } },
        .Float => |f| .{ .kind = .{ .double_val = .{ .value = f, .kind = .DOUBLE } } },
        .String => |s| .{ .kind = .{ .string_val = .{ .value = try allocator.dupe(u8, s), .kind = .STRING } } },
        .Decimal => |d| blk: {
            const coeff_str = try std.fmt.allocPrint(allocator, "{d}", .{d.coeff});
            const repr = if (d.scale > 0) try reconstructDecimalRepr(allocator, d.coeff, d.scale) else try allocator.dupe(u8, coeff_str);
            break :blk .{ .kind = .{ .decimal_val = .{
                .coeff = coeff_str,
                .scale = d.scale,
                .orig_scale = d.scale,
                .orig_repr = repr,
            } } };
        },
        .ExtValue => |ext| .{ .kind = .{ .ext_val = try extValueToProto(allocator, ext) } },
    };
}

/// Reconstruct a decimal string from coefficient and scale.
/// e.g., coeff=1999, scale=2 → "19.99"; coeff=5, scale=2 → "0.05"
fn reconstructDecimalRepr(allocator: std.mem.Allocator, coeff: i128, scale: u8) ![]const u8 {
    const is_negative = coeff < 0;
    // SONNY-2727, SONNY-2769: `@abs` has a u128 result, so the smallest i128
    // has a magnitude too; `-coeff` overflowed for minInt(i128).
    const abs_coeff: u128 = @abs(coeff);
    const digits = try std.fmt.allocPrint(allocator, "{d}", .{abs_coeff});
    defer allocator.free(digits);

    if (scale == 0 or digits.len == 0) {
        if (is_negative) return try std.fmt.allocPrint(allocator, "-{s}", .{digits});
        return try allocator.dupe(u8, digits);
    }

    // Pre-compute exact size to avoid ArrayList capacity mismatch on free
    const neg_len: usize = if (is_negative) 1 else 0;
    const total_len = if (digits.len <= scale)
        neg_len + 2 + (scale - digits.len) + digits.len // "-" + "0." + padding zeros + digits
    else
        neg_len + digits.len + 1; // "-" + integer part + "." + fractional part

    const buf = try allocator.alloc(u8, total_len);
    var pos: usize = 0;

    if (is_negative) {
        buf[pos] = '-';
        pos += 1;
    }

    if (digits.len <= scale) {
        // e.g., coeff=5, scale=2 → "0.05"
        buf[pos] = '0';
        buf[pos + 1] = '.';
        pos += 2;
        const pad = scale - digits.len;
        @memset(buf[pos .. pos + pad], '0');
        pos += pad;
        @memcpy(buf[pos .. pos + digits.len], digits);
    } else {
        // e.g., coeff=1999, scale=2 → "19.99"
        const int_end = digits.len - scale;
        @memcpy(buf[pos .. pos + int_end], digits[0..int_end]);
        pos += int_end;
        buf[pos] = '.';
        pos += 1;
        @memcpy(buf[pos .. pos + scale], digits[int_end..]);
    }
    return buf;
}

fn extValueToProto(allocator: std.mem.Allocator, ext: eval_extended.ExtValue) !schema.ExtendedValue {
    const type_name = type_helpers.getExtTypeName(ext);
    return switch (ext) {
        .Null => .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try allocator.dupe(u8, "null") } },
        .Int => |i| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .int_val = i } },
        .Bool => |b| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .bool_val = b } },
        .SmallInt => |i| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .int_val = i } },
        .BigInt => |i| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .int_val = i } },
        .Real => |f| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .double_val = f } },
        .Double => |f| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .double_val = f } },
        .Str => |s| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try allocator.dupe(u8, s) } },
        .Text => |s| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try allocator.dupe(u8, s) } },
        .Char => |c| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try allocator.dupe(u8, c.data) } },
        .Varchar => |v| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try allocator.dupe(u8, v.data) } },
        .Decimal => |d| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = if (d.scale > 0) try reconstructDecimalRepr(allocator, d.coeff, d.scale) else try std.fmt.allocPrint(allocator, "{d}", .{d.coeff}) } },
        .Bytea => |b| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .bytes = try allocator.dupe(u8, b) } },
        .Json => |j| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try allocator.dupe(u8, j) } },
        .Jsonb => |jb| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try allocator.dupe(u8, jb.data) } },
        .Xml => |x| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try allocator.dupe(u8, x.data) } },
        .Date => |d| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try d.toString(allocator) } },
        .Time => |t| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try t.toString(allocator) } },
        .TimeTZ => |t| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try t.toString(allocator) } },
        .Timestamp => |t| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try t.toString(allocator) } },
        .TimestampTZ => |t| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try t.toString(allocator) } },
        .Interval => |i| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try i.toString(allocator) } },
        .UUID => |u| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try u.toStringAlloc(allocator) } },
        .Url => |u| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try u.toString(allocator) } },
        .Domain => |d| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try d.toString(allocator) } },
        .BitString => |b| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try b.toString(allocator) } },
        .VarBit => |b| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try b.toString(allocator) } },
        .IntRange => |r| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try r.toString(allocator) } },
        .LanguageTag => |lt| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .text = try allocator.dupe(u8, lt.tag) } },
        .Geometry => |g| .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .bytes = try allocator.dupe(u8, g.wkb) } },
        else => blk: {
            const encoded = try property_codec.encodeExtValueBinary(allocator, ext);
            break :blk .{ .type_name = try allocator.dupe(u8, type_name), .data = .{ .bytes = encoded } };
        },
    };
}

fn textExt(allocator: std.mem.Allocator, type_name: []const u8, text: []const u8) !schema.ExtendedValue {
    return .{
        .type_name = try allocator.dupe(u8, type_name),
        .data = .{ .text = text },
    };
}
