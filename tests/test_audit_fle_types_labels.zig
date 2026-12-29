// Audit 2026-12-22 GS-1 and GS-2: a value written to a property configured for
// field-level encryption is never stored in plaintext, whatever its type
// (GS-1: only strings were sealed) and whatever the position or arrival time
// of the protected label (GS-2: only the node's first label was looked at).
//
//   (1) in process, through the executor and the persisted store: every
//       property type, on nodes and edges, through CREATE, SET, SET = and
//       MERGE: sealed as stored, absent from the data directory, returned
//       with its type to a role that may read it and "[REDACTED]" to any
//       other; labels in any order, added later, removed again, rolled back,
//       and two labels that both configure the field; migrateEncrypt converts
//       both kinds of old plaintext;
//   (2) a real `geode serve` over QUIC (with its write fast paths), a user
//       without the FLE role, SIGKILL (the WAL as it is) and SIGTERM;
//   (3) a real one-node cluster, whose Raft log is searched (GD-2).
//
// Real executor, real store, real binary. No mocks.
//
// CANARY: REQ=REQ-AUDIT-GS1-GS2-FLE-TYPES-LABELS; FEATURE="FieldLevelEncryption"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_fle_types_labels.zig; OWNER=security; UPDATED=2026-12-22

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const fx = @import("sonny738_r12_grpc_fixture.zig");
const util = @import("proto_test_util.zig");

const execution = geode.execution;
const graph_store = geode.graph_store;
const fle_integration = geode.fle_integration;
const fle_catalog = fle_integration.catalog_mod;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const fixture = @import("audit_fle_server_fixture.zig");
const master_key = fixture.master_key;
const redacted = fixture.redacted;
const secret_int = fixture.secret_int;
const secret_int_text = fixture.secret_int_text;
const secret_int_bytes = fixture.secret_int_bytes;
const Server = fixture.Server;
const dirContains = fixture.dirContains;
const quicOk = fixture.quicOk;
const quicAll = fixture.quicAll;
const quicRefused = fixture.quicRefused;
const expectNoneOnDisk = fixture.expectNoneOnDisk;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// The persisted in-process store, authentication off (the FLE role list
/// decides), an FLE master key.
const Env = struct {
    f: fx.Fixture,
    session: execution.SessionState,
    in_txn: bool = false,
    arena: std.heap.ArenaAllocator,

    fn init(self: *Env) !void {
        self.in_txn = false;
        try self.f.init();
        errdefer self.f.deinit();
        _ = setenv("GEODE_MASTER_KEY", master_key, 1);
        fle_integration.resetGlobalKeyStateForTesting();
        fle_catalog.resetGlobalCatalog(testing.allocator);
        fle_integration.setHasEncryptedFields(false);
        self.session = execution.SessionState.init(testing.allocator);
        self.arena = std.heap.ArenaAllocator.init(testing.allocator);
    }

    fn deinit(self: *Env) void {
        fle_integration.clearCurrentThreadState();
        self.arena.deinit();
        self.session.deinit();
        fle_catalog.resetGlobalCatalog(testing.allocator);
        fle_integration.setHasEncryptedFields(false);
        fle_integration.resetGlobalKeyStateForTesting();
        _ = unsetenv("GEODE_MASTER_KEY");
        self.f.deinit();
    }

    fn exec(self: *Env, fle_role: ?[]const u8, query: []const u8) !execution.ExecutionResult {
        const catalog = try execution.ensureCatalogInstance(testing.allocator);
        const ctx = execution.ExecutionContext{ .catalog = catalog, .session_state = &self.session, .fle_role = fle_role, .transaction_state = if (self.in_txn) .Active else .None };
        var parsed = try geode.parseGqlOptions(query, self.arena.allocator(), .{});
        defer parsed.deinit();
        return execution.executeStatementWithContext(self.arena.allocator(), parsed.program.statements[0], ctx) catch |err| {
            std.debug.print("{s}: {s}\n", .{ query, @errorName(err) });
            return err;
        };
    }

    fn run(self: *Env, query: []const u8) !void {
        _ = try self.exec("pii", query);
    }

    fn begin(self: *Env) !void {
        try self.run("START TRANSACTION");
        self.in_txn = true;
    }

    fn rollback(self: *Env) !void {
        try self.run("ROLLBACK");
        self.in_txn = false;
        geode.txn_undo_log.setThreadTxnId(0); // as the transport does after a request
    }

    /// The one cell the query returns.
    fn cell(self: *Env, role: ?[]const u8, query: []const u8) !geode.value_types.Value {
        const res = try self.exec(role, query);
        if (res.rows.len != 1) {
            std.debug.print("{s}: {d} rows\n", .{ query, res.rows.len });
            return error.UnexpectedRows;
        }
        return res.rows[0][0];
    }

    fn expectStr(self: *Env, role: ?[]const u8, want: []const u8, query: []const u8) !void {
        const v = try self.cell(role, query);
        if (v != .Str or !std.mem.eql(u8, v.Str, want)) {
            std.debug.print("{s} as {?s}: {any}; expected '{s}'\n", .{ query, role, v, want });
            return error.UnexpectedValue;
        }
    }

    fn expectTrue(self: *Env, role: ?[]const u8, query: []const u8) !void {
        const v = try self.cell(role, query);
        if (v != .Bool or !v.Bool) {
            std.debug.print("{s} as {?s}: {any}; expected true\n", .{ query, role, v });
            return error.UnexpectedValue;
        }
    }

    fn id(self: *Env, query: []const u8) !u64 {
        const v = try self.cell("pii", query);
        return switch (v) {
            .Node => |n| n.id,
            .Edge => |e| e.id,
            else => error.UnexpectedValue,
        };
    }

    /// The bytes the store holds for a node's property are an envelope:
    /// a string, and not one of the plaintexts.
    fn expectSealed(self: *Env, query: []const u8, field: []const u8) !void {
        const v = try self.cell("pii", query);
        const stored: graph_store.PropertyValue = switch (v) {
            .Node => |n| (try self.f.st.getNodePropertyOrError(n.id, field)) orelse return error.NoProperty,
            .Edge => |e| ((try self.f.st.getEdgePtrHydratedChecked(e.id)) orelse return error.NoEdge).properties.get(field) orelse return error.NoProperty,
            else => return error.UnexpectedValue,
        };
        if (stored != .String or stored.String.len < 35 or std.mem.indexOf(u8, stored.String, "SECRET") != null) {
            std.debug.print("{s}: '{s}' is stored in plaintext: {any}\n", .{ query, field, stored });
            return error.StoredInPlaintext;
        }
    }

    fn encryptFor(self: *Env, type_name: []const u8, field: []const u8, role: []const u8) !void {
        _ = self;
        const catalog = try fle_catalog.globalCatalog(testing.allocator);
        var roles = [_][]const u8{role};
        try catalog.configureField(type_name, .{ .field_name = field, .encryption = .{ .enabled = true }, .visibility = .{ .to_roles = &roles } });
        fle_integration.setHasEncryptedFields(true);
    }

    fn encrypt(self: *Env, type_name: []const u8, field: []const u8) !void {
        return self.encryptFor(type_name, field, "pii");
    }

    fn checkpoint(self: *Env) !void {
        _ = self;
        try graph_store.getGlobalAdapter().?.checkpointAll();
    }

    fn onDisk(self: *Env, needle: []const u8) !bool {
        return dirContains(self.f.h.data_dir, needle);
    }

    fn expectNotOnDisk(self: *Env, needles: []const []const u8) !void {
        // The WAL as written, then the store files after a checkpoint.
        for (0..2) |_| {
            for (needles) |n| if (try self.onDisk(n)) {
                std.debug.print("'{x}' ({s}) is in the data directory\n", .{ n, n });
                return error.PlaintextAtRest;
            };
            try self.checkpoint();
        }
    }

    fn migrate(self: *Env, call: []const u8) !Counts {
        const res = try self.exec("pii", call);
        if (res.rows.len != 1) return error.UnexpectedRows;
        var c: Counts = .{};
        for (res.columns, res.rows[0]) |name, v| {
            const n: i64 = switch (v) {
                .Int => |i| i,
                .Bool => |b| @intFromBool(b),
                else => continue,
            };
            if (std.mem.eql(u8, name, "scanned")) c.scanned = n;
            if (std.mem.eql(u8, name, "encrypted")) c.encrypted = n;
            if (std.mem.eql(u8, name, "already_encrypted")) c.already = n;
            if (std.mem.eql(u8, name, "repaired")) c.repaired = n;
            if (std.mem.eql(u8, name, "too_large")) c.too_large = n;
            if (std.mem.eql(u8, name, "values_left")) c.values_left = n;
            if (std.mem.eql(u8, name, "complete")) c.complete = n == 1;
        }
        return c;
    }
};

const Counts = struct { scanned: i64 = -1, encrypted: i64 = -1, already: i64 = -1, repaired: i64 = -1, too_large: i64 = -1, values_left: i64 = -1, complete: bool = false };

const datetime_literal = "datetime('1987-06-05T04:03:02Z')";

/// Every property type a GQL literal or constructor gives, as (name, literal).
const literals = [_][2][]const u8{
    .{ "int", secret_int_text },
    .{ "negative", "-42" },
    .{ "float", "1234.5678e10" },
    .{ "decimal", "99887766.5544" },
    .{ "bool", "true" },
    .{ "string", "'SECRET-STRING'" },
    .{ "empty", "''" },
    .{ "strings", "['SECRET-LIST', 'SECRET-LIST-2']" },
    .{ "ints", "[" ++ secret_int_text ++ ", 2, 3]" },
    .{ "nested", "[['SECRET-NESTED', 1], [true]]" },
    .{ "date", "date('1987-06-05')" },
    .{ "datetime", datetime_literal },
    .{ "duration", "duration('P1DT2H')" },
    .{ "vector", "vector([0.125, 0.25, 0.5])" },
};

const list_secrets = [_][]const u8{ "SECRET-", &secret_int_bytes, secret_int_text };

test "GS-1: every property type of an encrypted field is sealed at rest, returned with its type to the permitted role and redacted for any other (nodes)" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try e.encrypt("TGs1", "ssn");
    try e.run("CREATE (:FreeGs1 {v: " ++ datetime_literal ++ "})");
    var failed = false;
    inline for (literals, 0..) |lit, i| {
        const k = std.fmt.comptimePrint("{d}", .{i});
        const match = "MATCH (n:TGs1 {k: " ++ k ++ "}) ";
        try e.run("CREATE (:TGs1 {k: " ++ k ++ ", ssn: " ++ lit[1] ++ "})");
        checkOne(&e, lit[0], lit[1], match) catch |err| {
            std.debug.print("GS-1 {s} ({s}): {s}\n", .{ lit[0], lit[1], @errorName(err) });
            failed = true;
        };
    }
    try testing.expect(!failed);
    try e.expectNotOnDisk(&list_secrets);
}

fn checkOne(e: *Env, comptime name: []const u8, comptime literal: []const u8, comptime match: []const u8) !void {
    try e.expectSealed(match ++ "RETURN n", "ssn");
    try e.expectStr("other", redacted, match ++ "RETURN n.ssn");
    try e.expectStr(null, redacted, match ++ "RETURN n.ssn");
    try e.expectStr("other", redacted, match ++ "RETURN properties(n).ssn");
    const got = try e.cell("pii", match ++ "RETURN n.ssn");
    const want = try e.cell("pii", "RETURN " ++ literal);
    try expectSameType(want, got);
    if (comptime std.mem.eql(u8, name, "datetime")) {
        // A datetime compares as the same one stored unprotected does.
        const equal = try e.cell("pii", match ++ "RETURN n.ssn = " ++ literal);
        const reference = try e.cell("pii", "MATCH (f:FreeGs1) RETURN f.v = " ++ literal);
        try testing.expectEqual(reference.Bool, equal.Bool);
    } else try e.expectTrue("pii", match ++ "RETURN n.ssn = " ++ literal);
    const whole = try e.cell("pii", match ++ "RETURN properties(n).ssn");
    try expectSameType(want, whole);
}

fn expectSameType(want: geode.value_types.Value, got: geode.value_types.Value) !void {
    const w = typeName(want);
    const g = typeName(got);
    if (!std.mem.eql(u8, w, g)) {
        std.debug.print("type {s}, expected {s}\n", .{ g, w });
        return error.TypeLost;
    }
}

fn typeName(v: geode.value_types.Value) []const u8 {
    return switch (v) {
        .ExtValue => |x| @tagName(x),
        else => @tagName(v),
    };
}

test "GS-1: SET, a list of SET items, SET =, MERGE and an edge's properties are sealed whatever their type" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try e.encrypt("TGs1", "ssn");
    try e.encrypt("RGs1", "note");
    try e.run("CREATE (:TGs1 {k: 1}), (:TGs1 {k: 2}), (:TGs1 {k: 3})");
    try e.run("MATCH (n:TGs1 {k: 1}) SET n.ssn = " ++ secret_int_text);
    try e.run("MATCH (n:TGs1 {k: 2}) SET n.z = 1, n.ssn = ['SECRET-LIST']");
    try e.run("MATCH (n:TGs1 {k: 3}) SET n = {k: 3, ssn: " ++ secret_int_text ++ "}");
    try e.run("MERGE (n:TGs1 {k: 4}) ON CREATE SET n.ssn = ['SECRET-LIST']");
    try e.run("MATCH (a:TGs1 {k: 1}), (b:TGs1 {k: 2}) CREATE (a)-[:RGs1 {k: 1, note: " ++ secret_int_text ++ "}]->(b)");
    try e.run("MATCH (a:TGs1 {k: 2}), (b:TGs1 {k: 3}) CREATE (a)-[:RGs1 {k: 2}]->(b)");
    try e.run("MATCH ()-[r:RGs1 {k: 2}]->() SET r.note = ['SECRET-LIST']");
    inline for (.{ "1", "2", "3", "4" }) |k| {
        try e.expectSealed("MATCH (n:TGs1 {k: " ++ k ++ "}) RETURN n", "ssn");
        try e.expectStr("other", redacted, "MATCH (n:TGs1 {k: " ++ k ++ "}) RETURN n.ssn");
    }
    inline for (.{ "1", "2" }) |k| {
        try e.expectSealed("MATCH ()-[r:RGs1 {k: " ++ k ++ "}]->() RETURN r", "note");
        try e.expectStr("other", redacted, "MATCH ()-[r:RGs1 {k: " ++ k ++ "}]->() RETURN r.note");
        try e.expectStr("other", redacted, "MATCH ()-[r:RGs1 {k: " ++ k ++ "}]->() RETURN properties(r).note");
    }
    try e.expectTrue("pii", "MATCH (n:TGs1 {k: 1}) RETURN n.ssn = " ++ secret_int_text);
    try e.expectTrue("pii", "MATCH (n:TGs1 {k: 2}) RETURN n.ssn = ['SECRET-LIST']");
    try e.expectTrue("pii", "MATCH ()-[r:RGs1 {k: 1}]->() RETURN r.note = " ++ secret_int_text);
    try e.expectTrue("pii", "MATCH ()-[r:RGs1 {k: 2}]->() RETURN r.note = ['SECRET-LIST']");
    // An aggregate and a predicate read what the role may.
    try e.expectTrue("pii", "MATCH (n:TGs1) WHERE n.ssn = " ++ secret_int_text ++ " RETURN count(n) = 2");
    try e.expectTrue("other", "MATCH (n:TGs1) WHERE n.ssn = " ++ secret_int_text ++ " RETURN count(n) = 0");
    try e.expectNotOnDisk(&list_secrets);
}

test "GS-1: an aggregate over matched nodes reads a protected field as the role may" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try e.encrypt("TGs1", "ssn");
    try e.run("CREATE (:TGs1 {k: 1, ssn: 40}), (:TGs1 {k: 2, ssn: 2})");
    // SET with an aggregate takes the path that reads the nodes itself.
    const sum = "MATCH (n:TGs1) SET n.z = 1 RETURN sum(n.ssn)";
    try testing.expectEqual(@as(i64, 42), (try e.cell("pii", sum)).Int);
    // "[REDACTED]" is no number.
    try testing.expectError(error.TypeMismatch, e.exec("other", sum));
    const listed = try e.cell("other", "MATCH (n:TGs1) SET n.z = 2 RETURN collect(n.ssn)");
    try testing.expectEqual(@as(usize, 2), listed.List.len);
    for (listed.List) |v| try testing.expectEqualStrings(redacted, v.Str);
}

test "GS-2: the protected label seals the field at any position, and a label added later seals the value already there" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try e.encrypt("PGs2", "ssn");
    try e.run("CREATE (:AuditGs2:PGs2 {k: 1, ssn: 'SECRET-SECOND-LABEL'})");
    try e.run("CREATE (:PGs2:AuditGs2 {k: 2, ssn: 'SECRET-FIRST-LABEL'})");
    try e.run("CREATE (:AuditGs2:ZGs2:PGs2 {k: 3})");
    try e.run("MATCH (n:PGs2 {k: 3}) SET n.ssn = " ++ secret_int_text);
    inline for (.{ "1", "2", "3" }) |k| {
        try e.expectSealed("MATCH (n:AuditGs2 {k: " ++ k ++ "}) RETURN n", "ssn");
        try e.expectStr("other", redacted, "MATCH (n:AuditGs2 {k: " ++ k ++ "}) RETURN n.ssn");
    }
    try e.expectStr("pii", "SECRET-SECOND-LABEL", "MATCH (n:AuditGs2 {k: 1}) RETURN n.ssn");
    try e.expectStr("pii", "SECRET-FIRST-LABEL", "MATCH (n:AuditGs2 {k: 2}) RETURN n.ssn");
    try e.expectTrue("pii", "MATCH (n:AuditGs2 {k: 3}) RETURN n.ssn = " ++ secret_int_text);
    try e.expectNotOnDisk(&list_secrets);

    // The label arrives after the value: sealed before the label is there,
    // and the old bytes are gone from the files at the next checkpoint.
    try e.run("CREATE (:OGs2 {k: 4, ssn: 'SECRET-LATER'}), (:OGs2 {k: 5, ssn: " ++ secret_int_text ++ "})");
    try testing.expect(try e.onDisk("SECRET-LATER"));
    try e.expectStr("other", "SECRET-LATER", "MATCH (n:OGs2 {k: 4}) RETURN n.ssn");
    try e.run("MATCH (n:OGs2) SET n:PGs2");
    inline for (.{ "4", "5" }) |k| {
        try e.expectSealed("MATCH (n:OGs2 {k: " ++ k ++ "}) RETURN n", "ssn");
        try e.expectStr("other", redacted, "MATCH (n:OGs2 {k: " ++ k ++ "}) RETURN n.ssn");
    }
    try e.expectStr("pii", "SECRET-LATER", "MATCH (n:OGs2 {k: 4}) RETURN n.ssn");
    try e.expectTrue("pii", "MATCH (n:OGs2 {k: 5}) RETURN n.ssn = " ++ secret_int_text);
    try e.checkpoint();
    try e.expectNotOnDisk(&list_secrets);
}

test "GS-2: removing the protected label neither exposes a sealed value nor makes it unreadable; a rolled-back label change leaves the value as it was" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try e.encrypt("PGs2", "ssn");
    try e.run("CREATE (:PGs2:OGs2 {k: 1, ssn: 'SECRET-KEPT'}), (:PGs2:OGs2 {k: 2, ssn: " ++ secret_int_text ++ "})");
    try e.run("MATCH (n:OGs2) REMOVE n:PGs2");
    inline for (.{ "1", "2" }) |k| {
        try e.expectSealed("MATCH (n:OGs2 {k: " ++ k ++ "}) RETURN n", "ssn");
        try e.expectStr("other", redacted, "MATCH (n:OGs2 {k: " ++ k ++ "}) RETURN n.ssn");
        try e.expectStr("other", redacted, "MATCH (n:OGs2 {k: " ++ k ++ "}) RETURN properties(n).ssn");
    }
    try e.expectStr("pii", "SECRET-KEPT", "MATCH (n:OGs2 {k: 1}) RETURN n.ssn");
    try e.expectTrue("pii", "MATCH (n:OGs2 {k: 2}) RETURN n.ssn = " ++ secret_int_text);

    // Rolled back: an unprotected value is the unprotected value again.
    try e.run("CREATE (:QGs2 {k: 1, ssn: 'open value'})");
    try e.begin();
    try e.run("MATCH (n:QGs2) SET n:PGs2");
    try e.expectStr("other", redacted, "MATCH (n:QGs2) RETURN n.ssn");
    try e.rollback();
    try e.expectStr("other", "open value", "MATCH (n:QGs2) RETURN n.ssn");
    // And a rolled-back removal of the label keeps the sealed value sealed.
    try e.run("CREATE (:PGs2:SGs2 {k: 9, ssn: 'SECRET-ROLLBACK'})");
    try e.begin();
    try e.run("MATCH (n:SGs2) REMOVE n:PGs2");
    try e.run("MATCH (n:SGs2) SET n.ssn = 7");
    try e.rollback();
    try e.expectSealed("MATCH (n:SGs2) RETURN n", "ssn");
    try e.expectStr("pii", "SECRET-ROLLBACK", "MATCH (n:SGs2) RETURN n.ssn");
    try e.expectStr("other", redacted, "MATCH (n:SGs2) RETURN n.ssn");
}

test "GS-2: with two labels that both configure the field the bytewise-smallest governs, whatever their order, and keeps governing the value" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try e.encryptFor("AGs2", "ssn", "role_a");
    try e.encryptFor("BGs2", "ssn", "role_b");
    try e.run("CREATE (:AGs2:BGs2 {k: 1, ssn: 'SECRET-AB'}), (:BGs2:AGs2 {k: 2, ssn: 'SECRET-BA'}), (:BGs2:TwoGs2 {k: 3, ssn: 'SECRET-B'})");
    try e.expectStr("role_a", "SECRET-AB", "MATCH (n:BGs2 {k: 1}) RETURN n.ssn");
    try e.expectStr("role_a", "SECRET-BA", "MATCH (n:BGs2 {k: 2}) RETURN n.ssn");
    try e.expectStr("role_b", redacted, "MATCH (n:BGs2 {k: 1}) RETURN n.ssn");
    try e.expectStr("role_b", redacted, "MATCH (n:BGs2 {k: 2}) RETURN n.ssn");
    // The value sealed under B stays B's when A arrives, and when B goes.
    try e.run("MATCH (n:TwoGs2) SET n:AGs2");
    try e.expectStr("role_b", "SECRET-B", "MATCH (n:TwoGs2) RETURN n.ssn");
    try e.expectStr("role_a", redacted, "MATCH (n:TwoGs2) RETURN n.ssn");
    _ = try e.exec("role_b", "MATCH (n:TwoGs2) REMOVE n:BGs2"); // the label governs: its readers' to remove
    try e.expectStr("role_b", "SECRET-B", "MATCH (n:TwoGs2) RETURN n.ssn");
    try e.expectStr("role_a", redacted, "MATCH (n:TwoGs2) RETURN n.ssn");
}

test "GS-2: a value stays governed by the label it was sealed under, also when it is rewritten, while the node has that label; a label added later moves no value to its readers" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    // Written before either field was configured.
    try e.run("CREATE (:PSt:OldSt {k: 7, ssn: 'SECRET-OLD'}), (:PlainSt {k: 8, ssn: 'SECRET-PLAIN'})");
    try e.encryptFor("PSt", "ssn", "pii");
    try e.encryptFor("ASt", "ssn", "support"); // sorts before PSt
    try e.run("CREATE (:PSt {k: 1, ssn: 'SECRET-1'}), (:PSt {k: 2, ssn: " ++ secret_int_text ++ "}), (:PSt {k: 3, ssn: 'SECRET-3'}), (:PSt {k: 4, ssn: 'SECRET-4'}), (:PSt {k: 5})");
    try e.run("MATCH (n:PSt) SET n:ASt");
    try e.run("MATCH (n:PSt {k: 1}) SET n.ssn = 'SECRET-1B'");
    try e.run("MATCH (n:PSt {k: 2}) SET n.ssn = 'SECRET-2B'");
    try e.run("MATCH (n:PSt {k: 3}) SET n = {k: 3, ssn: 'SECRET-3B'}");
    try e.run("MERGE (n:PSt {k: 4}) ON MATCH SET n.ssn = 'SECRET-4B'");
    inline for (.{ .{ "1", "SECRET-1B" }, .{ "2", "SECRET-2B" }, .{ "3", "SECRET-3B" }, .{ "4", "SECRET-4B" }, .{ "7", "SECRET-OLD" } }) |c| {
        try e.expectStr("pii", c[1], "MATCH (n:PSt {k: " ++ c[0] ++ "}) RETURN n.ssn");
        try e.expectStr("support", redacted, "MATCH (n:PSt {k: " ++ c[0] ++ "}) RETURN n.ssn");
        try e.expectSealed("MATCH (n:PSt {k: " ++ c[0] ++ "}) RETURN n", "ssn");
    }
    // The first write of a value: the bytewise-smallest label.
    try e.run("MATCH (n:PSt {k: 5}) SET n.ssn = 'SECRET-5'");
    try e.expectStr("support", "SECRET-5", "MATCH (n:PSt {k: 5}) RETURN n.ssn");
    try e.expectStr("pii", redacted, "MATCH (n:PSt {k: 5}) RETURN n.ssn");
    // No configured label before: the arriving one.
    try e.run("MATCH (n:PlainSt) SET n:ASt");
    try e.expectStr("support", "SECRET-PLAIN", "MATCH (n:PlainSt) RETURN n.ssn");
    try e.expectStr("pii", redacted, "MATCH (n:PlainSt) RETURN n.ssn");
    // The governing label goes: the stored value keeps its readers, the next
    // one written is governed by a label the node still has.
    try e.run("MATCH (n:PSt {k: 1}) REMOVE n:PSt");
    try e.expectStr("pii", "SECRET-1B", "MATCH (n:ASt {k: 1}) RETURN n.ssn");
    try e.expectStr("support", redacted, "MATCH (n:ASt {k: 1}) RETURN n.ssn");
    try e.run("MATCH (n:ASt {k: 1}) SET n.ssn = 'SECRET-1C'");
    try e.expectStr("support", "SECRET-1C", "MATCH (n:ASt {k: 1}) RETURN n.ssn");
    try e.expectStr("pii", redacted, "MATCH (n:ASt {k: 1}) RETURN n.ssn");
}

test "migrateEncrypt repairs a value an older build sealed twice, and says so" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try e.encrypt("Dbl", "ssn");
    try e.run("CREATE (:Dbl {k: 1, ssn: " ++ secret_int_text ++ "}), (:Dbl {k: 2, ssn: 'SECRET-ONCE'})");
    // What the older build's migrateEncrypt stores: the envelope of a typed
    // value, which it does not know, sealed again as a string.
    const id = try e.id("MATCH (n:Dbl {k: 1}) RETURN n");
    const inner = (try e.f.st.getNodePropertyOrError(id, "ssn")).?.String;
    const outer = try fle_integration.encryptStoredString(testing.allocator, .node, "Dbl", "ssn", inner, id, "default");
    defer testing.allocator.free(outer);
    try e.f.st.setNodeProperty(id, "ssn", .{ .String = outer });

    // The repair by hand: a role that may read it writes it back.
    try e.run("MATCH (n:Dbl {k: 1}) SET n.ssn = n.ssn");
    try e.expectTrue("pii", "MATCH (n:Dbl {k: 1}) RETURN n.ssn = " ++ secret_int_text);
    try e.f.st.setNodeProperty(id, "ssn", .{ .String = outer });

    const c = try e.migrate("CALL geode.fle.migrateEncrypt('Dbl', 'ssn')");
    try testing.expectEqual(@as(i64, 1), c.repaired);
    try testing.expectEqual(@as(i64, 1), c.already);
    try testing.expectEqual(@as(i64, 0), c.encrypted);
    try testing.expect(c.complete);
    try e.expectTrue("pii", "MATCH (n:Dbl {k: 1}) RETURN n.ssn = " ++ secret_int_text);
    try e.expectStr("other", redacted, "MATCH (n:Dbl {k: 1}) RETURN n.ssn");
    const again = try e.migrate("CALL geode.fle.migrateEncrypt('Dbl', 'ssn')");
    try testing.expectEqual(@as(i64, 2), again.already);
    try testing.expectEqual(@as(i64, 0), again.repaired);
}

test "GS-1, GS-2: migrateEncrypt converts old plaintext of every type and label position, and reports complete only then; until then no role without access reads it" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try e.run("CREATE (:MGs {k: 1, ssn: 'SECRET-OLD'}), (:MGs {k: 2, ssn: " ++ secret_int_text ++ "}), (:MGs {k: 3, ssn: ['SECRET-LIST']}), (:AuditGs:MGs {k: 4, ssn: 'SECRET-SECOND'}), (:MGs {k: 5, ssn: true})");
    try e.run("MATCH (a:MGs {k: 1}), (b:MGs {k: 2}) CREATE (a)-[:RMGs {note: " ++ secret_int_text ++ "}]->(b)");
    try e.checkpoint();
    // The search finds what is there in plaintext.
    try testing.expect(try e.onDisk("SECRET-LIST"));
    try testing.expect(try e.onDisk(&secret_int_bytes));
    try e.encrypt("MGs", "ssn");
    try e.encrypt("RMGs", "note");
    inline for (.{ "1", "2", "3", "4", "5" }) |k| try e.expectStr("other", redacted, "MATCH (n:MGs {k: " ++ k ++ "}) RETURN n.ssn");
    try e.expectTrue("pii", "MATCH (n:MGs {k: 2}) RETURN n.ssn = " ++ secret_int_text);

    const nodes = try e.migrate("CALL geode.fle.migrateEncrypt('MGs', 'ssn', 2)");
    try testing.expectEqual(@as(i64, 5), nodes.scanned);
    try testing.expectEqual(@as(i64, 5), nodes.encrypted);
    try testing.expect(nodes.complete);
    const edges = try e.migrate("CALL geode.fle.migrateEncrypt('RMGs', 'note')");
    try testing.expectEqual(@as(i64, 1), edges.encrypted);
    try testing.expect(edges.complete);
    try e.expectNotOnDisk(&list_secrets);
    inline for (.{ "1", "2", "3", "4", "5" }) |k| {
        try e.expectSealed("MATCH (n:MGs {k: " ++ k ++ "}) RETURN n", "ssn");
        try e.expectStr("other", redacted, "MATCH (n:MGs {k: " ++ k ++ "}) RETURN n.ssn");
    }
    try e.expectStr("pii", "SECRET-SECOND", "MATCH (n:MGs {k: 4}) RETURN n.ssn");
    try e.expectTrue("pii", "MATCH (n:MGs {k: 2}) RETURN n.ssn = " ++ secret_int_text);
    try e.expectTrue("pii", "MATCH (n:MGs {k: 3}) RETURN n.ssn = ['SECRET-LIST']");
    try e.expectTrue("pii", "MATCH (n:MGs {k: 5}) RETURN n.ssn = true");
    try e.expectTrue("pii", "MATCH ()-[r:RMGs]->() RETURN r.note = " ++ secret_int_text);
    const again = try e.migrate("CALL geode.fle.migrateEncrypt('MGs', 'ssn')");
    try testing.expectEqual(@as(i64, 0), again.encrypted);
    try testing.expectEqual(@as(i64, 5), again.already);
}

// CANARY: REQ=REQ-AUDIT-FLE-VALUE-TOO-LARGE; FEATURE="FieldLevelEncryption"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_fle_types_labels.zig; OWNER=security; UPDATED=2026-12-22
test "audit second review 3: a value too large to seal does not keep migrateEncrypt from the others; it is counted, and complete is false" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const big = "x" ** (64 * 1024 + 1);
    try e.run("CREATE (:Lg {k: 1, ssn: 'SECRET-FIRST'}), (:Lg {k: 2, ssn: '" ++ big ++ "'}), (:Lg {k: 3, ssn: 'SECRET-LAST'})");
    try e.encrypt("Lg", "ssn");
    const c = try e.migrate("CALL geode.fle.migrateEncrypt('Lg', 'ssn')");
    try testing.expectEqual(@as(i64, 3), c.scanned);
    try testing.expectEqual(@as(i64, 2), c.encrypted);
    try testing.expectEqual(@as(i64, 1), c.too_large);
    try testing.expectEqual(@as(i64, 1), c.values_left);
    try testing.expect(!c.complete);
    inline for (.{ "1", "3" }) |k| try e.expectSealed("MATCH (n:Lg {k: " ++ k ++ "}) RETURN n", "ssn");
    try e.expectStr("other", redacted, "MATCH (n:Lg {k: 2}) RETURN n.ssn");
    // A write of one is refused; the largest that fits is sealed.
    try testing.expectError(error.FleValueTooLarge, e.exec("pii", "MATCH (n:Lg {k: 1}) SET n.ssn = '" ++ big ++ "'"));
    try e.expectStr("pii", "SECRET-FIRST", "MATCH (n:Lg {k: 1}) RETURN n.ssn");
    try e.run("MATCH (n:Lg {k: 2}) SET n.ssn = '" ++ big[1..] ++ "'");
    try e.expectSealed("MATCH (n:Lg {k: 2}) RETURN n", "ssn");
    try e.expectStr("pii", big[1..], "MATCH (n:Lg {k: 2}) RETURN n.ssn");
    try testing.expect((try e.migrate("CALL geode.fle.migrateEncrypt('Lg', 'ssn')")).complete);
}

test "GS-1: an integer or a list written before the field was protected leaves a full-text index and a vector write sealed" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try e.run("CREATE INDEX gs_fts FOR (n:FGs) ON (n.ssn) USING fulltext");
    try e.encrypt("PGs", "ssn");
    try e.run("CREATE (:FGs {k: 1, ssn: 'secretword later'})");
    const before = try e.exec("other", "CALL geode.fts.search('gs_fts', 'secretword')");
    try testing.expectEqual(@as(usize, 1), before.rows.len);
    // Sealed values never reach the index, and the one there leaves it.
    try e.run("MATCH (n:FGs) SET n:PGs");
    try e.run("CREATE (:FGs:PGs {k: 2, ssn: 'secretword direct'})");
    const after = try e.exec("other", "CALL geode.fts.search('gs_fts', 'secretword')");
    try testing.expectEqual(@as(usize, 0), after.rows.len);
}

test "GS-2: no index or UNIQUE constraint on another label of the node holds a protected value" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const vec = [_]f32{ 0.61, 0.62, 0.63 };
    const vec_bytes = std.mem.asBytes(&vec);
    try e.run("CREATE INDEX gs_ix ON OIx (ssn)");
    try e.run("CREATE INDEX gs_vec ON OIx (emb) USING vector WITH (metric = 'l2')");
    try e.run("CREATE CONSTRAINT gs_u FOR (n:UIx) REQUIRE n.ssn IS UNIQUE");
    try e.run("CREATE (:OIx {k: 1, ssn: 'SECRET-LATER', emb: vector([0.61, 0.62, 0.63])})");
    try e.run("CREATE (:UIx {k: 1, ssn: 'open'})");
    try e.encrypt("PIx", "ssn");
    try e.encrypt("PIx", "emb");
    try e.run("CREATE (:OIx:PIx {k: 2, ssn: 'SECRET-INDEXED', emb: vector([0.61, 0.62, 0.63])})");
    try e.run("MATCH (n:OIx {k: 1}) SET n:PIx");
    try e.checkpoint();
    try e.expectNotOnDisk(&.{ "SECRET-", vec_bytes });
    // The equality through the index finds nothing, whoever asks.
    try testing.expectEqual(@as(usize, 0), (try e.exec("other", "MATCH (n:OIx {ssn: 'SECRET-INDEXED'}) RETURN n.k")).rows.len);

    // Ciphertext cannot be held unique: refused, not kept unchecked.
    const refused = error.IndexOnEncryptedField;
    try testing.expectError(refused, e.exec("pii", "CREATE (:UIx:PIx {k: 2, ssn: 'SECRET-UNIQUE'})"));
    try testing.expectError(refused, e.exec("pii", "MATCH (n:UIx {k: 1}) SET n:PIx"));
    try e.expectStr("other", "open", "MATCH (n:UIx) RETURN n.ssn");
    try e.run("CREATE (:UIx:PIx {k: 3})");
    try e.run("MATCH (n:UIx {k: 3}) SET n.k = 4");
    try e.run("CREATE (:WIx:PIx {ssn: 'SECRET-UNIQUE'})");
    try testing.expectError(refused, e.exec("pii", "CREATE CONSTRAINT gs_w FOR (n:WIx) REQUIRE n.ssn IS UNIQUE"));
}

/// How many entities the vector index `key` holds.
fn vectorsIn(key: []const u8) !usize {
    const m = geode.index_manager.getGlobalIndexManager().?;
    m.rebuild_mutex.lockUncancelable(io());
    defer m.rebuild_mutex.unlock(io());
    return (m.advanced_vector_indexes.get(key) orelse return error.NoIndex).ids.count();
}

// CANARY: REQ=REQ-AUDIT-I1-PROTECTED-NOT-INDEXED; FEATURE="FieldLevelEncryption"; ASPECT=EveryIndexBuild; STATUS=TESTED; TEST=tests/test_audit_fle_types_labels.zig; OWNER=security; UPDATED=2026-12-24
test "GS-2: no way to build an index takes a value another label protects, resident or not" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const key = "default\x1fbv";
    // Written before the field was protected: plaintext, as migrateEncrypt has
    // not run.
    try e.run("CREATE (:BIx:PBx {k: 1, emb: vectorf32([0.5, 0.25]), body: 'protectedword'})");
    try e.run("CREATE (:BIx {k: 2, emb: vectorf32([0.25, 0.5]), body: 'openword'})");
    try e.run("CREATE INDEX bv ON BIx (emb) USING vector WITH (metric = 'l2')");
    try e.run("CREATE INDEX bt FOR (n:BIx) ON (n.body) USING fulltext");
    try testing.expectEqual(@as(usize, 2), try vectorsIn(key));
    const protected = try e.id("MATCH (n:BIx {k: 1}) RETURN n");
    const search = "CALL geode.fts.search('bt', 'protectedword')";
    try testing.expectEqual(@as(usize, 1), (try e.exec("other", search)).rows.len);
    try e.encrypt("PBx", "emb");
    try e.encrypt("PBx", "body");

    const m = geode.index_manager.getGlobalIndexManager().?;
    const st = graph_store.getGlobalStore(testing.allocator);
    st.installNodeCacheHydrate();
    for ([_]bool{ true, false }) |resident| {
        const evict = struct {
            fn go(s: *graph_store.GraphStore, id: u64, stays: bool) void {
                if (!stays) s.nodes.remove(id);
            }
        }.go;
        // From a snapshot.
        evict(st, protected, resident);
        try testing.expectEqual(@as(usize, 1), try m.rebuildAdvancedVectorIndexNonBlocking(testing.allocator, "default", key));
        try testing.expectEqual(@as(usize, 1), try vectorsIn(key));
        // In place, under the graph's write lock.
        {
            const lock = graph_store.acquireGraphWriteLock("default");
            defer graph_store.releaseGraphLock(lock);
            evict(st, protected, resident);
            try m.rebuildAdvancedIndex(st, key);
        }
        try testing.expectEqual(@as(usize, 1), try vectorsIn(key));
        // One entity, as a fast path or a rebuild's last writes.
        evict(st, protected, resident);
        _ = m.refreshCommittedPropertyInGraph(testing.allocator, "default", "BIx", "emb", protected);
        try testing.expectEqual(@as(usize, 1), try vectorsIn(key));
        // Full text: one node, then all.
        evict(st, protected, resident);
        try execution.fts_index_ops.maintainFulltextOnWrite(testing.allocator, "default", protected, &.{ "BIx", "PBx" }, .update);
        try testing.expectEqual(@as(usize, 0), (try e.exec("other", search)).rows.len);
        evict(st, protected, resident);
        _ = try e.exec("other", "CALL geode.fts.rebuild('bt')");
        try testing.expectEqual(@as(usize, 0), (try e.exec("other", search)).rows.len);
        try testing.expectEqual(@as(usize, 1), (try e.exec("other", "CALL geode.fts.search('bt', 'openword')")).rows.len);
    }
}

// ---------------------------------------------------------------------------
// (2) a real server
// ---------------------------------------------------------------------------

test "GS-1, GS-2: a real server stores no plaintext of a protected field in the WAL or the store, and a user without the FLE role reads none, over QUIC, across SIGKILL and SIGTERM" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir_buf: [64]u8 = undefined;
    const data_dir = try std.fmt.bufPrint(&dir_buf, "/tmp/geode-gs12-{d}", .{std.os.linux.getpid()});
    std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io(), data_dir);
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    const reader = "gs12reader";
    const reader_password = "Reader Gs12 Passphrase 1";

    {
        var server = try Server.start(data_dir);
        defer server.stop(); // SIGKILL
        var a = try server.admin("pii");
        defer a.deinit();
        try quicOk(&a, "CREATE USER " ++ reader ++ " SET PASSWORD '" ++ reader_password ++ "' ROLE readonly");
        try quicOk(&a, "CALL geode.fle.configureField('SGs', 'ssn', {visibility: ['pii']})");
        try quicOk(&a, "CALL geode.fle.grantRole('geode', 'pii')");
        try quicOk(&a, "CREATE (:SGs {k: 1, ssn: " ++ secret_int_text ++ "})");
        try quicOk(&a, "CREATE (:SGs {k: 2, ssn: ['SECRET-LIST']})");
        try quicOk(&a, "CREATE (:AuditSGs:SGs {k: 3, ssn: 'SECRET-SECOND-LABEL'})");
        try quicOk(&a, "MERGE (n:SGs {k: 4}) SET n.ssn = " ++ secret_int_text);
        try quicOk(&a, "/*+BATCH*/ MERGE (n:SGs {k: 5}) SET n.ssn = " ++ secret_int_text);
        // GD-1: a label removed, and one whose removal was rolled back.
        try quicOk(&a, "CREATE (:SGs:KeepGs {k: 7, ssn: 'SECRET-REMOVED'}), (:SGs:BackGs {k: 8, ssn: 'SECRET-BACK'})");
        try quicOk(&a, "MATCH (n:KeepGs) REMOVE n:SGs");
        try quicOk(&a, "START TRANSACTION");
        try quicOk(&a, "MATCH (n:BackGs) REMOVE n:SGs");
        try quicOk(&a, "ROLLBACK");
        try quicAll(&a, "MATCH (n:KeepGs) RETURN n.ssn", 1, "SECRET-REMOVED");
        try quicAll(&a, "MATCH (n:BackGs) RETURN n.ssn", 1, "SECRET-BACK");
        // The client is told the limit, not that the keys are unavailable.
        var big = try a.executeAndCollect(testing.allocator, "MATCH (n:SGs {k: 2}) SET n.ssn = '" ++ "x" ** (64 * 1024 + 1) ++ "'", util.emptyParams(), 1);
        defer big.deinit(testing.allocator);
        try testing.expectEqualStrings("22001", big.error_code orelse "accepted");
        try testing.expect(std.mem.indexOf(u8, big.error_message orelse "", "64 KiB") != null);
        try expectNoneOnDisk(data_dir, "while the server runs");
        var r = try server.as(reader, reader_password);
        defer r.deinit();
        try quicAll(&r, "MATCH (n:SGs) RETURN n.ssn", 6, redacted);
    }
    try expectNoneOnDisk(data_dir, "after SIGKILL");
    {
        var server = try Server.start(data_dir);
        var stopped = false;
        defer if (!stopped) server.stop();
        {
            var r = try server.as(reader, reader_password);
            defer r.deinit();
            try quicAll(&r, "MATCH (n:SGs) RETURN n.ssn", 6, redacted);
            var a = try server.admin("pii");
            defer a.deinit();
            try quicOk(&a, "CREATE (:LateGs {k: 6, ssn: 'SECRET-LATER'})");
            try quicOk(&a, "MATCH (n:LateGs) SET n:SGs");
            try quicAll(&r, "MATCH (n:LateGs) RETURN n.ssn", 1, redacted);
            try quicAll(&a, "MATCH (n:LateGs) RETURN n.ssn", 1, "SECRET-LATER");
            try quicAll(&a, "MATCH (n:KeepGs) RETURN n.ssn", 1, "SECRET-REMOVED");
            try quicAll(&a, "MATCH (n:BackGs) RETURN n.ssn", 1, "SECRET-BACK");
            try quicAll(&r, "MATCH (n:KeepGs) RETURN n.ssn", 1, redacted);
            try quicAll(&a, "MATCH (n:SGs {k: 3}) RETURN n.ssn", 1, "SECRET-SECOND-LABEL");
            var n = try a.executeAndCollect(testing.allocator, "MATCH (n:SGs {k: 1}) RETURN n.ssn", util.emptyParams(), 100);
            defer n.deinit(testing.allocator);
            try testing.expectEqual(@as(usize, 1), n.rows.len);
            try testing.expect(n.rows[0][0] == .int);
            try testing.expectEqual(secret_int, n.rows[0][0].int);
        }
        stopped = true;
        try server.stopClean();
    }
    try expectNoneOnDisk(data_dir, "after SIGTERM");
}

test "GD-2: the Raft log of a cluster holds no plaintext of a protected field" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir_buf: [64]u8 = undefined;
    const data_dir = try std.fmt.bufPrint(&dir_buf, "/tmp/geode-gd2-{d}", .{std.os.linux.getpid()});
    std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io(), data_dir);
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    {
        // The FLE procedures are refused in cluster mode.
        var server = try Server.start(data_dir);
        var stopped = false;
        defer if (!stopped) server.stop();
        {
            var a = try server.admin("pii");
            defer a.deinit();
            try quicOk(&a, "CALL geode.fle.configureField('SGd', 'ssn', {visibility: ['pii']})");
            try quicOk(&a, "CALL geode.fle.configureField('RGd', 'note', {visibility: ['pii']})");
            try quicOk(&a, "CALL geode.fle.grantRole('geode', 'pii')");
        }
        stopped = true;
        try server.stopClean();
    }
    var server = try Server.startCluster(data_dir, &.{});
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    try fixture.firstClusterWrite(&a, "CREATE (:SGd:ZGd {k: 1})");
    try quicOk(&a, "CREATE (:LateGd {k: 2})");
    // A set on a node that exists is sealed before it is proposed.
    try quicOk(&a, "MATCH (n:SGd {k: 1}) SET n.ssn = 'SECRET-SET'");
    try quicOk(&a, "MATCH (n:LateGd {k: 2}) SET n:SGd, n.ssn = 'SECRET-LABEL'");
    try quicOk(&a, "MERGE (n:SGd {k: 1}) ON MATCH SET n.ssn = " ++ secret_int_text);
    try expectNoneOnDisk(data_dir, "of a cluster node (raft/entries.wal)");
    var n = try a.executeAndCollect(testing.allocator, "MATCH (n:ZGd) RETURN n.ssn", util.emptyParams(), 100);
    defer n.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), n.rows.len);
    try testing.expect(n.rows[0][0] == .int);
    try testing.expectEqual(secret_int, n.rows[0][0].int);
    try quicAll(&a, "MATCH (n:LateGd) RETURN n.ssn", 1, "SECRET-LABEL");
    // A created record has no id to seal for: refused, nothing written.
    try quicRefused(&a, "CREATE (:AuditGd:SGd {k: 3, ssn: 'SECRET-CREATE'})", "0A000");
    try quicRefused(&a, "CREATE (:AGd)-[:RGd {note: 'SECRET-EDGE'}]->(:BGd)", "0A000");
    try quicRefused(&a, "MATCH (x:SGd {k: 1}), (y:LateGd {k: 2}) CREATE (x)-[:RGd {note: 'SECRET-EDGE'}]->(y)", "0A000");
    try quicRefused(&a, "MERGE (n:SGd {k: 4}) ON CREATE SET n.ssn = 'SECRET-MERGE'", "0A000");
    try quicOk(&a, "CREATE (:FreeGd {k: 5, ssn: 'open'})");
    try expectNoneOnDisk(data_dir, "after refused creates");
}

// ---------------------------------------------------------------------------
// (4) SR-2: the hydration snapshot holds property values too
// ---------------------------------------------------------------------------

/// The path (relative to `data_dir`; the caller frees it) of the merge-index
/// snapshot that holds `needle`, or null.
fn mergeSnapshotWith(data_dir: []const u8, needle: []const u8) !?[]u8 {
    const allocator = testing.allocator;
    var dir = try std.Io.Dir.cwd().openDir(io(), data_dir, .{ .iterate = true });
    defer dir.close(io());
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io())) |entry| {
        if (entry.kind != .file or !std.mem.eql(u8, entry.basename, "hydration_merge.snap")) continue;
        const data = try dir.readFileAlloc(io(), entry.path, allocator, .limited(1 << 30));
        defer allocator.free(data);
        if (std.mem.indexOf(u8, data, needle) != null) return try allocator.dupe(u8, entry.path);
    }
    return null;
}

fn expectSnapshotHolds(data_dir: []const u8, needle: []const u8) !void {
    const path = (try mergeSnapshotWith(data_dir, needle)) orelse {
        std.debug.print("no hydration_merge.snap holds '{x}': the test proves nothing\n", .{needle});
        return error.NoSnapshot;
    };
    testing.allocator.free(path);
}

// CANARY: REQ=REQ-AUDIT-SR2-VALUE-SNAPSHOTS; FEATURE="FieldLevelEncryption"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_fle_types_labels.zig; OWNER=security; UPDATED=2026-12-22
test "SR-2: migrateEncrypt on a restarted server leaves no plaintext in the hydration snapshot, nor does the snapshot the clean stop after it writes; the values read after the next start" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var dir_buf: [64]u8 = undefined;
    const data_dir = try std.fmt.bufPrint(&dir_buf, "/tmp/geode-sr2-{d}", .{std.os.linux.getpid()});
    std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io(), data_dir);
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    {
        var server = try Server.start(data_dir);
        var stopped = false;
        defer if (!stopped) server.stop();
        {
            var a = try server.admin("pii");
            defer a.deinit();
            // Two nodes with one value: the index entry outlives both.
            try quicOk(&a, "CREATE (:Sr2 {k: 1, ssn: 'SECRET-DUP'}), (:Sr2 {k: 2, ssn: 'SECRET-DUP'}), (:Sr2 {k: 3, ssn: 'SECRET-ONE'}), (:Sr2 {k: 4, ssn: " ++ secret_int_text ++ "})");
            try quicOk(&a, "CREATE (:OtherSr2:Sr2 {k: 5, ssn: 'SECRET-SECOND'})");
        }
        stopped = true;
        try server.stopClean();
    }
    for ([_][]const u8{ "SECRET-DUP", "SECRET-ONE", "SECRET-SECOND", &secret_int_bytes }) |s| try expectSnapshotHolds(data_dir, s);
    {
        var server = try Server.start(data_dir);
        var stopped = false;
        defer if (!stopped) server.stop();
        {
            var a = try server.admin("pii");
            defer a.deinit();
            try quicOk(&a, "CALL geode.fle.configureField('Sr2', 'ssn', {visibility: ['pii']})");
            try quicOk(&a, "CALL geode.fle.grantRole('geode', 'pii')");
            try quicOk(&a, "CALL geode.fle.migrateEncrypt('Sr2', 'ssn')");
            try expectNoneOnDisk(data_dir, "when migrateEncrypt has returned");
        }
        stopped = true;
        try server.stopClean();
    }
    try expectNoneOnDisk(data_dir, "after the clean stop of the run that migrated");
    var server = try Server.start(data_dir);
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    try quicAll(&a, "MATCH (n:Sr2 {k: 1}) RETURN n.ssn", 1, "SECRET-DUP");
    try quicAll(&a, "MATCH (n:Sr2 {k: 5}) RETURN n.ssn", 1, "SECRET-SECOND");
}

test "SR-2: geode.storage.scrub removes the hydration snapshot holding superseded values and none written later brings them back; one that cannot be removed fails the scrub and migrateEncrypt" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const data_dir = e.f.h.data_dir;
    try e.run("CREATE (:ScrubSr2 {k: 1, v: 'SECRET-DUP'}), (:ScrubSr2 {k: 2, v: 'SECRET-DUP'}), (:ScrubSr2 {k: 3, v: " ++ secret_int_text ++ "})");
    try e.f.st.saveToFileEx(false);
    const snapshot = (try mergeSnapshotWith(data_dir, "SECRET-DUP")) orelse return error.NoSnapshot;
    defer testing.allocator.free(snapshot);
    try expectSnapshotHolds(data_dir, &secret_int_bytes);
    try e.run("MATCH (n:ScrubSr2) SET n.v = 'kept'");
    try expectScrub(&e, true);
    try expectNoneOnDisk(data_dir, "when geode.storage.scrub has returned");
    try e.f.st.saveToFileEx(false);
    try expectNoneOnDisk(data_dir, "after a full checkpoint later in the run");
    try e.expectStr("pii", "kept", "MATCH (n:ScrubSr2 {k: 1}) RETURN n.v");

    // A snapshot of the same graph that cannot be removed: a directory with a
    // file in it.
    var root = try std.Io.Dir.cwd().openDir(io(), data_dir, .{});
    defer root.close(io());
    const blocked = try std.fs.path.join(testing.allocator, &.{ snapshot, "in-the-way" });
    defer testing.allocator.free(blocked);
    try root.createDirPath(io(), blocked);
    try expectScrub(&e, false);
    try e.run("CREATE (:FailSr2 {k: 1, ssn: 'SECRET-X'})");
    try e.encrypt("FailSr2", "ssn");
    if (e.migrate("CALL geode.fle.migrateEncrypt('FailSr2', 'ssn')")) |c| {
        std.debug.print("migrateEncrypt answered complete={} though a snapshot could not be removed\n", .{c.complete});
        return error.ExpectedRefusal;
    } else |_| {}
}

/// `CALL geode.storage.scrub()`: every graph was scrubbed, or one failed.
fn expectScrub(e: *Env, all_scrubbed: bool) !void {
    const res = try e.exec("pii", "CALL geode.storage.scrub()");
    var failed: usize = 0;
    for (res.rows) |row| if (row[5] != .Null) {
        failed += 1;
    };
    try testing.expectEqual(all_scrubbed, failed == 0);
}
