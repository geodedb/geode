// SONNY-6688: migrate the values a field held before it was configured as
// FLE-encrypted.
//
// `geode.fle.configureField` encrypts the values written after it; nothing
// encrypted the ones already stored (`geode fle migrate-encrypt` refused as
// unsupported after SONNY-6321: no build set the storage it migrated
// through). `CALL geode.fle.migrateEncrypt(type, field [, batch_size [,
// tenant [, graph]]])` and `geode fle migrate-encrypt` now write every
// plaintext value of the field back through the graph store, which seals it
// under the one FLE record identity:
//
//   (1) in process, through the executor: the values are encrypted at rest
//       afterwards (no file of the data directory holds them), readable in
//       plaintext by a role the field is visible to and "[REDACTED]" for any
//       other; edges too; a second run changes nothing; a run stopped after
//       a batch (as a crash would) is finished by running it again; records
//       of another tenant are left alone; a field not configured as
//       encrypted, a bad batch size, a foreign tenant and an explicit
//       transaction are refused; it is audited;
//   (2) a real `geode serve`: `geode fle migrate-encrypt` against it, then
//       the values read back through QUIC for the permitted role, and none
//       is in the data directory after the server stops.
//
// Real executor, real store, real binary. No mocks.
//
// CANARY: REQ=REQ-SONNY-6688-FLE-MIGRATE-ENCRYPT; FEATURE="FieldLevelEncryption"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_sonny6688_fle_migrate_encrypt.zig; OWNER=security; UPDATED=2026-11-16

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const geode_test_bin = @import("geode_test_bin");
const fx = @import("sonny738_r12_grpc_fixture.zig");
const util = @import("proto_test_util.zig");

const execution = geode.execution;
const fle_integration = geode.fle_integration;
const fle_catalog = fle_integration.catalog_mod;
const proto_util = geode.proto_util;
const index_manager = geode.index_manager;

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

const master_key = "6688a6688a6688a6688a6688a6688a6688a6688a6688a6688a6688a6688a6688";
const secrets = [_][]const u8{ "SSN-6688-SECRET-ONE", "SSN-6688-SECRET-TWO", "SSN-6688-SECRET-THREE" };
const edge_secret = "NOTE-6688-SECRET-EDGE";

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn expectSqlstate(err: anyerror, code: []const u8) !void {
    const info = proto_util.mapError(err);
    if (!std.mem.eql(u8, info.code, code)) {
        std.debug.print("{s} maps to {s}; expected {s}\n", .{ @errorName(err), info.code, code });
        return error.WrongSqlstate;
    }
}

/// Does any file under `dir_path` contain `needle`?
fn dirContains(allocator: std.mem.Allocator, dir_path: []const u8, needle: []const u8) !bool {
    var dir = try std.Io.Dir.cwd().openDir(io(), dir_path, .{ .iterate = true });
    defer dir.close(io());
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io())) |entry| {
        if (entry.kind != .file) continue;
        const data = dir.readFileAlloc(io(), entry.path, allocator, .limited(1 << 30)) catch continue;
        defer allocator.free(data);
        if (std.mem.indexOf(u8, data, needle) != null) {
            std.debug.print("'{s}' is in {s}\n", .{ needle, entry.path });
            return true;
        }
    }
    return false;
}

/// The persisted in-process store, authentication off (the FLE role list
/// decides), an FLE master key.
const Env = struct {
    f: fx.Fixture,
    session: execution.SessionState,
    arena: std.heap.ArenaAllocator,

    fn init(self: *Env) !void {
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

    fn exec(self: *Env, fle_role: ?[]const u8, tenant: ?[]const u8, query: []const u8) !execution.ExecutionResult {
        const catalog = try execution.ensureCatalogInstance(testing.allocator);
        const ctx = execution.ExecutionContext{
            .catalog = catalog,
            .session_state = &self.session,
            .fle_role = fle_role,
            .tenant_id = tenant,
        };
        var parsed = try geode.parseGqlOptions(query, self.arena.allocator(), .{});
        defer parsed.deinit();
        return execution.executeStatementWithContext(self.arena.allocator(), parsed.program.statements[0], ctx);
    }

    fn run(self: *Env, query: []const u8) !void {
        _ = self.exec("pii", null, query) catch |err| {
            std.debug.print("{s}: {s}\n", .{ query, @errorName(err) });
            return err;
        };
    }

    fn refused(self: *Env, tenant: ?[]const u8, query: []const u8) anyerror {
        if (self.exec("pii", tenant, query)) |_| {
            std.debug.print("{s}: ran; expected a refusal\n", .{query});
            return error.ExpectedRefusal;
        } else |err| return err;
    }

    /// The first column of every row, as strings, sorted.
    fn strs(self: *Env, fle_role: ?[]const u8, query: []const u8) ![]const []const u8 {
        const res = self.exec(fle_role, null, query) catch |err| {
            std.debug.print("{s}: {s}\n", .{ query, @errorName(err) });
            return err;
        };
        const out = try self.arena.allocator().alloc([]const u8, res.rows.len);
        for (res.rows, 0..) |row, i| out[i] = switch (row[0]) {
            .Str => |s| s,
            else => return error.UnexpectedValue,
        };
        std.mem.sort([]const u8, out, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        return out;
    }

    /// `CALL geode.fle.migrateEncrypt(...)`: the (column, value) pairs of
    /// its one row.
    fn migrate(self: *Env, tenant: ?[]const u8, call: []const u8) !Counts {
        const res = self.exec("pii", tenant, call) catch |err| {
            std.debug.print("{s}: {s}\n", .{ call, @errorName(err) });
            return err;
        };
        if (res.rows.len != 1) return error.UnexpectedRows;
        var c: Counts = .{};
        for (res.columns, res.rows[0]) |name, v| {
            const n: i64 = switch (v) {
                .Int => |i| i,
                .Bool => |b| @intFromBool(b),
                else => continue,
            };
            if (std.mem.eql(u8, name, "encrypted")) c.encrypted = n;
            if (std.mem.eql(u8, name, "already_encrypted")) c.already = n;
            if (std.mem.eql(u8, name, "skipped_tenant")) c.skipped_tenant = n;
            if (std.mem.eql(u8, name, "batches")) c.batches = n;
            if (std.mem.eql(u8, name, "complete")) c.complete = n == 1;
        }
        return c;
    }

    fn encrypt(self: *Env, type_name: []const u8, field: []const u8) !void {
        _ = self;
        const catalog = try fle_catalog.globalCatalog(testing.allocator);
        var roles = [_][]const u8{"pii"};
        try catalog.configureField(type_name, .{ .field_name = field, .encryption = .{ .enabled = true }, .visibility = .{ .to_roles = &roles } });
        fle_integration.setHasEncryptedFields(true);
    }

    fn checkpoint(self: *Env) !void {
        _ = self;
        try geode.graph_store.getGlobalAdapter().?.checkpointAll();
    }

    fn anyOnDisk(self: *Env, needles: []const []const u8) !bool {
        try self.checkpoint();
        for (needles) |n| if (try dirContains(testing.allocator, self.f.h.data_dir, n)) return true;
        return false;
    }
};

/// The test hook the interruption case uses (`fle_migration`, SONNY-6688).
const has_migration = @hasDecl(geode, "fle_migration");

fn stopAfterBatches(n: u64) void {
    if (comptime has_migration) geode.fle_migration.stop_after_batches_for_testing.store(n, .release);
}

const Counts = struct { encrypted: i64 = -1, already: i64 = -1, skipped_tenant: i64 = -1, batches: i64 = -1, complete: bool = false };

/// Three people and a relationship whose secret fields were written in
/// plaintext, before the fields were configured as encrypted.
fn seedPlaintext(e: *Env) !void {
    try e.run("CREATE (:P6688 {k: 1, ssn: '" ++ secrets[0] ++ "'})-[:R6688 {note: '" ++ edge_secret ++ "'}]->(:P6688 {k: 2, ssn: '" ++ secrets[1] ++ "'})");
    try e.run("CREATE (:P6688 {k: 3, ssn: '" ++ secrets[2] ++ "'})");
}

const all_secrets = secrets ++ [_][]const u8{edge_secret};

test "SONNY-6688 (1): migrateEncrypt encrypts a field's existing plaintext at rest; the permitted role reads it, others read [REDACTED]; a second run changes nothing; audited" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try seedPlaintext(&e);
    try testing.expect(try e.anyOnDisk(&all_secrets));
    try e.encrypt("P6688", "ssn");
    try e.encrypt("R6688", "note");

    const first = e.migrate(null, "CALL geode.fle.migrateEncrypt('P6688', 'ssn', 2)") catch |err| {
        std.debug.print("SONNY-6688: migrateEncrypt failed: {s} (before the fix the procedure did not exist)\n", .{@errorName(err)});
        return err;
    };
    try testing.expectEqual(@as(i64, 3), first.encrypted);
    try testing.expectEqual(@as(i64, 0), first.already);
    try testing.expectEqual(@as(i64, 2), first.batches);
    try testing.expect(first.complete);
    const edges = try e.migrate(null, "CALL geode.fle.migrateEncrypt('R6688', 'note')");
    try testing.expectEqual(@as(i64, 1), edges.encrypted);

    if (try e.anyOnDisk(&all_secrets)) {
        std.debug.print("SONNY-6688: a migrated value is still on disk in plaintext\n", .{});
        return error.PlaintextAtRest;
    }
    // Read back as before for the permitted role; redacted for another.
    const plain = try e.strs("pii", "MATCH (n:P6688) RETURN n.ssn");
    try testing.expectEqual(@as(usize, 3), plain.len);
    for (plain, [_][]const u8{ secrets[0], secrets[2], secrets[1] }) |got, want| try testing.expectEqualStrings(want, got);
    for (try e.strs("other", "MATCH (n:P6688) RETURN n.ssn")) |got| try testing.expectEqualStrings("[REDACTED]", got);
    const note = try e.strs("pii", "MATCH ()-[r:R6688]->() RETURN r.note");
    try testing.expectEqualStrings(edge_secret, note[0]);

    // Idempotent.
    const again = try e.migrate(null, "CALL geode.fle.migrateEncrypt('P6688', 'ssn')");
    try testing.expectEqual(@as(i64, 0), again.encrypted);
    try testing.expectEqual(@as(i64, 3), again.already);
}

test "SONNY-6688 (1): a migration stopped after a batch, as a crash would stop it, is finished by running it again" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try seedPlaintext(&e);
    try e.encrypt("P6688", "ssn");
    if (!has_migration) {
        std.debug.print("SONNY-6688: there is no migration to stop (geode.fle_migration)\n", .{});
        return error.FleMigrationMissing;
    }
    stopAfterBatches(1);
    defer stopAfterBatches(0);
    const stopped = e.refused(null, "CALL geode.fle.migrateEncrypt('P6688', 'ssn', 1)");
    try testing.expectEqualStrings("MigrationInterrupted", @errorName(stopped));
    stopAfterBatches(0);
    // One value is sealed and on disk sealed; the others are not yet.
    const rest = try e.migrate(null, "CALL geode.fle.migrateEncrypt('P6688', 'ssn', 1)");
    try testing.expectEqual(@as(i64, 2), rest.encrypted);
    try testing.expectEqual(@as(i64, 1), rest.already);
    try testing.expect(!try e.anyOnDisk(&secrets));
    try testing.expectEqual(@as(usize, 3), (try e.strs("pii", "MATCH (n:P6688) RETURN n.ssn")).len);
}

test "audit 2026-12-22: a canceled migration stops after its batch with 57014, loses nothing and is finished by running it again" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try seedPlaintext(&e);
    try e.encrypt("P6688", "ssn");
    {
        // As the QUIC CANCEL of the statement sets it.
        var flag = std.atomic.Value(bool).init(true);
        geode.read_budget.setWatchdogCancelSource(&flag);
        defer geode.read_budget.setWatchdogCancelSource(null);
        const stopped = e.refused(null, "CALL geode.fle.migrateEncrypt('P6688', 'ssn', 1)");
        try testing.expectEqualStrings("MigrationCancelled", @errorName(stopped));
        try expectSqlstate(stopped, "57014");
    }
    try testing.expectEqual(@as(usize, 3), (try e.strs("pii", "MATCH (n:P6688) WHERE n.ssn IS NOT NULL RETURN n.ssn")).len);
    const rest = try e.migrate(null, "CALL geode.fle.migrateEncrypt('P6688', 'ssn')");
    try testing.expectEqual(Counts{ .encrypted = 2, .already = 1, .skipped_tenant = 0, .batches = 1, .complete = true }, rest);
    try testing.expect(!try e.anyOnDisk(&secrets));
    const got = try e.strs("pii", "MATCH (n:P6688) RETURN n.ssn");
    try testing.expectEqual(@as(usize, 3), got.len);
    for (got, [_][]const u8{ secrets[0], secrets[2], secrets[1] }) |g, want| try testing.expectEqualStrings(want, g);
}

// ---------------------------------------------------------------------------
// The journal of versions up to 0.8.27
// ---------------------------------------------------------------------------

const Item = struct { edge: bool = false, id: u64, envelope: []const u8 };

/// `fle_migration.journal` as 0.8.27 wrote it (`writeJournal`, format GFLEMJ1).
fn writeOldJournal(data_dir: []const u8, field: []const u8, items: []const Item) !void {
    const gpa = testing.allocator;
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(gpa);
    var w8: [8]u8 = undefined;
    try buf.appendSlice(gpa, "GFLEMJ1\n");
    std.mem.writeInt(u16, w8[0..2], @intCast(field.len), .little);
    try buf.appendSlice(gpa, w8[0..2]);
    try buf.appendSlice(gpa, field);
    std.mem.writeInt(u32, w8[0..4], @intCast(items.len), .little);
    try buf.appendSlice(gpa, w8[0..4]);
    for (items) |p| {
        try buf.append(gpa, if (p.edge) 2 else 1);
        std.mem.writeInt(u64, &w8, p.id, .little);
        try buf.appendSlice(gpa, &w8);
        std.mem.writeInt(u32, w8[0..4], @intCast(p.envelope.len), .little);
        try buf.appendSlice(gpa, w8[0..4]);
        try buf.appendSlice(gpa, p.envelope);
    }
    std.mem.writeInt(u32, w8[0..4], std.hash.Crc32.hash(buf.items), .little);
    try buf.appendSlice(gpa, w8[0..4]);
    const path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ data_dir, geode.fle_migration.journal_file_name });
    defer gpa.free(path);
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = path, .data = buf.items });
}

fn journalThere(e: *Env) !bool {
    return journalIn(e.f.h.data_dir);
}

fn journalIn(data_dir: []const u8) !bool {
    const journal = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ data_dir, geode.fle_migration.journal_file_name });
    defer testing.allocator.free(journal);
    std.Io.Dir.cwd().access(io(), journal, .{}) catch return false;
    return true;
}

/// The store and the journal as 0.8.27 leaves them when a batch over the
/// P6688 nodes stops between the removal of value number `window` and its
/// write: those before it are sealed, those after it still plaintext.
fn interruptOld(e: *Env, window: usize) !void {
    const aa = e.arena.allocator();
    const st = geode.graph_store.getGlobalStore(testing.allocator);
    const ids = try aa.dupe(u64, st.getNodesByLabel("default", "P6688") orelse return error.NoNodes);
    const items = try aa.alloc(Item, ids.len);
    for (ids, items) |id, *item| {
        const node = (try st.getNodePtrHydratedChecked(id)) orelse return error.NoNode;
        const sealed = try geode.fle_values.seal(aa, geode.fle_values.nodeOwner(node), "ssn", node.properties.get("ssn").?);
        item.* = .{ .id = id, .envelope = sealed.owned orelse return error.NotSealed };
    }
    try writeOldJournal(e.f.h.data_dir, "ssn", items);
    for (items[0..window]) |item| try st.setNodeProperty(item.id, "ssn", .{ .String = item.envelope });
    st.removeNodeProperty(ids[window], "ssn");
}

/// What the server does at its start.
fn recover() !void {
    return geode.fle_migration.recoverAtStartup(testing.allocator, geode.graph_store.getGlobalStore(testing.allocator));
}

const present = "MATCH (n:P6688) WHERE n.ssn IS NOT NULL RETURN n.ssn";

test "SONNY-6688 (1): a value 0.8.27 had removed and not yet written is written back from its journal" {
    // SONNY-6770: raw Linux syscalls (SIGSYS on macOS).
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for (0..3) |window| {
        var e: Env = undefined;
        try e.init();
        defer e.deinit();
        try seedPlaintext(&e);
        try e.encrypt("P6688", "ssn");
        try interruptOld(&e, window);
        try testing.expectEqual(@as(usize, 2), (try e.strs("pii", present)).len);
        try testing.expectEqual(3 - window, try geode.fle_migration.recoverJournal(testing.allocator, e.f.st));
        try testing.expect(!try journalThere(&e));
        const plain = try e.strs("pii", "MATCH (n:P6688) RETURN n.ssn");
        try testing.expectEqual(@as(usize, 3), plain.len);
        for (plain, [_][]const u8{ secrets[0], secrets[2], secrets[1] }) |got, want| try testing.expectEqualStrings(want, got);
        const again = try e.migrate(null, "CALL geode.fle.migrateEncrypt('P6688', 'ssn')");
        try testing.expectEqual(@as(i64, 0), again.encrypted);
        try testing.expectEqual(@as(i64, 3), again.already);
        try testing.expect(again.complete);
        try testing.expect(!try e.anyOnDisk(&secrets));
    }
}

test "audit 2026-12-22: finishing an old batch keeps a value written since it stopped" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try seedPlaintext(&e);
    try e.encrypt("P6688", "ssn");
    try interruptOld(&e, 0);
    try e.run("MATCH (n:P6688) SET n.ssn = 'NEWER-6688'");
    try recover();
    try testing.expect(!try journalThere(&e));
    const got = try e.strs("pii", "MATCH (n:P6688) RETURN n.ssn");
    try testing.expectEqual(@as(usize, 3), got.len);
    for (got) |v| try testing.expectEqualStrings("NEWER-6688", v);
}

test "audit 2026-12-22: finishing an old batch does not bring back a value the user removed, done or not reached yet" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    for ([_][]const u8{ "'V-0'", "'V-1'", "'V-2'", "'V-3'", "'V-4'" }, 0..) |v, k| try e.run(try std.fmt.allocPrint(e.arena.allocator(), "CREATE (:P6688 {{k: {d}, ssn: {s}}})", .{ k, v }));
    try e.encrypt("P6688", "ssn");
    try interruptOld(&e, 2);
    try e.run("MATCH (n:P6688 {k: 0}) REMOVE n.ssn"); // the batch was done with it
    try e.run("MATCH (n:P6688 {k: 4}) REMOVE n.ssn"); // and never came to this one
    try recover();
    try testing.expect(!try journalThere(&e));
    const got = try e.strs("pii", present);
    try testing.expectEqual(@as(usize, 3), got.len);
    for (got, [_][]const u8{ "V-1", "V-2", "V-3" }) |v, want| try testing.expectEqualStrings(want, v);
}

test "audit 2026-12-22: a journaled value that cannot be opened keeps the journal and refuses the start; with the right key it is written" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try seedPlaintext(&e);
    try e.encrypt("P6688", "ssn");
    try interruptOld(&e, 0);
    _ = setenv("GEODE_MASTER_KEY", "77" ** 32, 1);
    fle_integration.resetGlobalKeyStateForTesting();
    try testing.expectError(error.FleMigrationJournalUndecided, recover());
    try testing.expect(try journalThere(&e));
    _ = setenv("GEODE_MASTER_KEY", master_key, 1);
    fle_integration.resetGlobalKeyStateForTesting();
    try recover();
    try testing.expect(!try journalThere(&e));
    try testing.expectEqual(@as(usize, 3), (try e.strs("pii", present)).len);
}

test "audit 2026-12-22: finishing an old batch skips deleted nodes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try seedPlaintext(&e);
    try e.encrypt("P6688", "ssn");
    try interruptOld(&e, 0);
    try e.run("MATCH (n:P6688) DETACH DELETE n");
    try recover();
    try testing.expect(!try journalThere(&e));
}

test "audit 2026-12-22: a failed batch leaves no journal, no missing value and nothing that brings back a value removed since; another graph's migration runs" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try seedPlaintext(&e);
    try e.run("CREATE GRAPH g6688");
    try e.run("USE GRAPH g6688");
    try e.run("CREATE (:P6688 {k: 9, ssn: 'in g6688'})");
    try e.run("USE GRAPH default");
    try e.encrypt("P6688", "ssn");
    stopAfterBatches(1);
    defer stopAfterBatches(0);
    try testing.expectEqualStrings("MigrationInterrupted", @errorName(e.refused(null, "CALL geode.fle.migrateEncrypt('P6688', 'ssn', 2)")));
    stopAfterBatches(0);
    try testing.expect(!try journalThere(&e));
    try testing.expectEqual(@as(usize, 3), (try e.strs("pii", present)).len);
    try e.run("MATCH (n:P6688) REMOVE n.ssn");
    try e.run("USE GRAPH g6688");
    try testing.expectEqual(@as(i64, 1), (try e.migrate(null, "CALL geode.fle.migrateEncrypt('P6688', 'ssn', 10, null, 'g6688')")).encrypted);
    try e.run("USE GRAPH default");
    try recover();
    try testing.expect((try e.migrate(null, "CALL geode.fle.migrateEncrypt('P6688', 'ssn')")).complete);
    try testing.expectEqual(@as(usize, 0), (try e.strs("pii", present)).len);
    try testing.expect(!try e.anyOnDisk(&secrets));
}

/// Counts the bytes in use and their maximum.
const Meter = struct {
    child: std.mem.Allocator = testing.allocator,
    now: usize = 0,
    peak: usize = 0,

    fn allocator(self: *Meter) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn moved(self: *Meter, from: usize, to: usize) void {
        self.now = self.now - from + to;
        self.peak = @max(self.peak, self.now);
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Meter = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(len, a, ra) orelse return null;
        self.moved(0, len);
        return p;
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, len: usize, ra: usize) bool {
        const self: *Meter = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(m, a, len, ra)) return false;
        self.moved(m.len, len);
        return true;
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *Meter = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(m, a, len, ra) orelse return null;
        self.moved(m.len, len);
        return p;
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *Meter = @ptrCast(@alignCast(ctx));
        self.child.rawFree(m, a, ra);
        self.moved(m.len, 0);
    }
};

test "audit 2026-12-22: migrateEncrypt keeps no batch's values once the batch is written" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    const each = 16 * 1024;
    const count = 400;
    const text = "x" ** each;
    for (0..count) |_| {
        var one = std.heap.ArenaAllocator.init(testing.allocator);
        defer one.deinit();
        std.mem.swap(std.heap.ArenaAllocator, &one, &e.arena);
        defer std.mem.swap(std.heap.ArenaAllocator, &one, &e.arena);
        try e.run("CREATE (:Big6688 {ssn: '" ++ text ++ "'})");
    }
    try e.encrypt("Big6688", "ssn");
    for ([_]i64{ count, 0 }) |encrypted| { // the second run only recognizes them
        // The request's memory, whose allocator frees nothing before its end.
        const before = e.arena.queryCapacity();
        const c = c: {
            if (encrypted == 0) break :c try e.migrate(null, "CALL geode.fle.migrateEncrypt('Big6688', 'ssn', 10)");
            // The allocator the batches are kept in.
            var meter: Meter = .{};
            const r = try geode.fle_migration.migrateField(meter.allocator(), geode.graph_store.getGlobalStore(testing.allocator), .{ .type_name = "Big6688", .field_name = "ssn", .batch_size = 10 });
            std.debug.print("at most {d} bytes in use for {d} bytes of values, 10 per batch\n", .{ meter.peak, count * each });
            try testing.expect(meter.peak >= 10 * each); // it is the one
            try testing.expect(meter.peak < count * each / 4);
            try testing.expectEqual(@as(usize, 0), meter.now);
            break :c Counts{ .encrypted = @intCast(r.encrypted) };
        };
        try testing.expectEqual(encrypted, c.encrypted);
        const grown = e.arena.queryCapacity() - before;
        if (grown > count * each / 4) {
            std.debug.print("the run kept {d} bytes for {d} bytes of values, 10 per batch\n", .{ grown, count * each });
            return error.BatchesNotFreed;
        }
    }
}

test "SONNY-6688 (1): only the tenant's own records are migrated, and the arguments are checked" {
    var e: Env = undefined;
    try e.init();
    defer e.deinit();
    try seedPlaintext(&e); // tenant "default"
    try e.encrypt("P6688", "ssn");

    // Another tenant's run (an unscoped session naming it) touches none of
    // default's records.
    const other = try e.migrate(null, "CALL geode.fle.migrateEncrypt('P6688', 'ssn', 10, 'acme6688')");
    try testing.expectEqual(@as(i64, 0), other.encrypted);
    try testing.expectEqual(@as(i64, 3), other.skipped_tenant);
    try testing.expect(try e.anyOnDisk(&secrets));
    // A session of tenant acme may not name another tenant.
    try expectSqlstate(e.refused("acme6688", "CALL geode.fle.migrateEncrypt('P6688', 'ssn', 10, 'default')"), "42501");

    try expectSqlstate(e.refused(null, "CALL geode.fle.migrateEncrypt('P6688', 'k')"), "22023");
    try expectSqlstate(e.refused(null, "CALL geode.fle.migrateEncrypt('P6688', 'ssn', 0)"), "22023");
    try expectSqlstate(e.refused(null, "CALL geode.fle.migrateEncrypt('P6688')"), "22023");
    try expectSqlstate(e.refused(null, "CALL geode.fle.migrateEncrypt('P6688', 'ssn', 10, null, '__geode_security')"), "42501");
    _ = try e.exec("pii", null, "START TRANSACTION");
    try expectSqlstate(e.refused(null, "CALL geode.fle.migrateEncrypt('P6688', 'ssn')"), "25000");
    _ = try e.exec("pii", null, "ROLLBACK");
    geode.txn_undo_log.setThreadTxnId(0); // as the transport does after a request

    // The default tenant's own run.
    const own = try e.migrate(null, "CALL geode.fle.migrateEncrypt('P6688', 'ssn', 10, 'default')");
    try testing.expectEqual(@as(i64, 3), own.encrypted);
    try testing.expect(!try e.anyOnDisk(&secrets));
}

// ---------------------------------------------------------------------------
// (2) a real server and the CLI
// ---------------------------------------------------------------------------

fn quicOk(client: *util.QuicProtoClient, query: []const u8) !void {
    var r = try client.executeAndCollect(testing.allocator, query, util.emptyParams(), 100);
    defer r.deinit(testing.allocator);
    if (r.error_code) |c| {
        std.debug.print("{s}: {s} {?s}\n", .{ query, c, r.error_message });
        return error.UnexpectedStatus;
    }
}

/// The first column of every row as strings, sorted (the caller frees with
/// the arena).
fn quicStrs(aa: std.mem.Allocator, client: *util.QuicProtoClient, query: []const u8) ![]const []const u8 {
    var r = try client.executeAndCollect(testing.allocator, query, util.emptyParams(), 100);
    defer r.deinit(testing.allocator);
    if (r.error_code) |c| {
        std.debug.print("{s}: {s} {?s}\n", .{ query, c, r.error_message });
        return error.UnexpectedStatus;
    }
    var out: std.ArrayList([]const u8) = .empty;
    for (r.rows) |row| try out.append(aa, switch (row[0]) {
        .string => |s| try aa.dupe(u8, s),
        else => "",
    });
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return out.items;
}

const Server = struct {
    handle: util.ServerHandle,
    addr: []u8,

    fn start(data_dir: []const u8) !Server {
        const allocator = testing.allocator;
        const port = try util.getRandomPort();
        const addr = try util.formatAddr(allocator, port);
        errdefer allocator.free(addr);
        var handle = try util.spawnServer(allocator, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", data_dir }, &.{"GEODE_MASTER_KEY=" ++ master_key});
        errdefer handle.deinit();
        try util.waitForServerReady(allocator, addr, 30000);
        return .{ .handle = handle, .addr = addr };
    }

    fn stop(self: *Server) void {
        self.handle.deinit();
        testing.allocator.free(self.addr);
    }

    /// SIGTERM: the server's own shutdown, whose checkpoint writes the
    /// pages and truncates the WAL.
    fn stopClean(self: *Server) !void {
        const outcome = self.handle.stopGracefully(60_000);
        testing.allocator.free(self.addr);
        if (outcome != .exited) return error.ServerDidNotStopCleanly;
    }

    fn admin(self: *Server, fle_role: []const u8) !util.QuicProtoClient {
        var c = try util.QuicProtoClient.connect(testing.allocator, self.addr);
        errdefer c.deinit();
        var h = try c.helloAs(testing.allocator, util.defaultUsername(), util.defaultPassword(), fle_role);
        defer h.deinit(testing.allocator);
        if (!h.success) return error.HelloRefused;
        return c;
    }
};

test "SONNY-6688 (2): geode fle migrate-encrypt against a real server encrypts the stored values; the permitted role reads them over QUIC, and none is on disk after the server stops" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    var dir_buf: [64]u8 = undefined;
    const data_dir = try std.fmt.bufPrint(&dir_buf, "/tmp/geode-6688-{d}", .{std.os.linux.getpid()});
    std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io(), data_dir);
    defer std.Io.Dir.cwd().deleteTree(io(), data_dir) catch {};

    {
        var server = try Server.start(data_dir);
        var stopped = false;
        defer if (!stopped) server.stop();
        var a = try server.admin("admin");
        var a_open = true;
        defer if (a_open) a.deinit();
        try quicOk(&a, "CREATE (:Person6688 {k: 1, ssn: '" ++ secrets[0] ++ "'}), (:Person6688 {k: 2, ssn: '" ++ secrets[1] ++ "'})");
        try quicOk(&a, "CALL geode.fle.configureField('Person6688', 'ssn', { algorithm: 'AES-256-GCM', visibility: ['admin'] })");
        try quicOk(&a, "CALL geode.fle.grantRole('geode', 'admin')");

        {
            var threaded = std.Io.Threaded.init(testing.allocator, .{});
            defer threaded.deinit();
            // SONNY-6782: a release build refuses --insecure without GEODE_ALLOW_INSECURE_TLS=1.
            var env = try std.Io.Threaded.global_single_threaded.environ.process_environ.createMap(testing.allocator);
            defer env.deinit();
            try env.put("GEODE_ALLOW_INSECURE_TLS", "1");
            const res = try std.process.run(testing.allocator, threaded.io(), .{
                .environ_map = &env,
                .argv = &.{ geode_test_bin.geode_exe, "fle", "migrate-encrypt", "default", "Person6688", "ssn", "1", "--server", server.addr, "--insecure", "--user", util.defaultUsername(), "--password", util.defaultPassword() },
                .stdout_limit = .limited(1 << 20),
                .stderr_limit = .limited(1 << 20),
            });
            defer testing.allocator.free(res.stdout);
            defer testing.allocator.free(res.stderr);
            const ok = switch (res.term) {
                .exited => |c| c == 0,
                else => false,
            };
            if (!ok) {
                std.debug.print("SONNY-6688 (2): geode fle migrate-encrypt: {any}\nstdout: {s}\nstderr: {s}\n", .{ res.term, res.stdout, res.stderr });
                return error.CliFailed;
            }
        }
        const plain = try quicStrs(aa, &a, "MATCH (n:Person6688) RETURN n.ssn");
        try testing.expectEqual(@as(usize, 2), plain.len);
        try testing.expectEqualStrings(secrets[0], plain[0]);
        try testing.expectEqualStrings(secrets[1], plain[1]);
        {
            var o = try server.admin("other6688");
            defer o.deinit();
            for (try quicStrs(aa, &o, "MATCH (n:Person6688) RETURN n.ssn")) |got| try testing.expectEqualStrings("[REDACTED]", got);
        }
        a_open = false;
        a.deinit();
        stopped = true;
        try server.stopClean();
    }
    // The server stopped (and checkpointed): no file holds a migrated value.
    for (secrets[0..2]) |s| {
        if (try dirContains(testing.allocator, data_dir, s)) {
            std.debug.print("SONNY-6688 (2): '{s}' is in the data directory after the migration\n", .{s});
            return error.PlaintextAtRest;
        }
    }
    // A restarted server reads them back.
    var server = try Server.start(data_dir);
    defer server.stop();
    var a = try server.admin("admin");
    defer a.deinit();
    try testing.expectEqual(@as(usize, 2), (try quicStrs(aa, &a, "MATCH (n:Person6688) RETURN n.ssn")).len);
}

// ---------------------------------------------------------------------------
// (3) a real server and the journal of 0.8.27
// ---------------------------------------------------------------------------

fn quicInt(client: *util.QuicProtoClient, query: []const u8) !u64 {
    var r = try client.executeAndCollect(testing.allocator, query, util.emptyParams(), 10);
    defer r.deinit(testing.allocator);
    if (r.error_code != null or r.rows.len != 1 or r.rows[0][0] != .int) {
        std.debug.print("{s}: {?s} {?s}\n", .{ query, r.error_code, r.error_message });
        return error.UnexpectedAnswer;
    }
    return @intCast(r.rows[0][0].int);
}

/// A directory as 0.8.27 leaves it when it is killed between the removal of
/// a value and its write: four people, the ssn of k = 1 gone, and a
/// relationship. `sealed` gets the journal entries of the nodes and, last, of
/// the relationship.
const OldDir = struct {
    path_buf: [64]u8 = undefined,
    path: []const u8 = "",
    arena: std.heap.ArenaAllocator,
    items: [5]Item = undefined,

    fn init(self: *OldDir, comptime name: []const u8) !void {
        self.* = .{ .arena = std.heap.ArenaAllocator.init(testing.allocator) };
        self.path = try std.fmt.bufPrint(&self.path_buf, "/tmp/geode-6688-" ++ name ++ "-{d}", .{std.os.linux.getpid()});
        std.Io.Dir.cwd().deleteTree(io(), self.path) catch {};
        try std.Io.Dir.cwd().createDirPath(io(), self.path);
        errdefer self.deinit();
        var server = try Server.start(self.path);
        defer server.stop(); // SIGKILL
        var a = try server.admin("pii");
        defer a.deinit();
        try quicOk(&a, "CREATE (:Old {k: 1, ssn: 'OLD-SECRET-1'}), (:Old {k: 2, ssn: 'OLD-SECRET-2'}), (:Old {k: 3, ssn: 'OLD-SECRET-3'})-[:OldR {ssn: 'OLD-SECRET-R'}]->(:Old {k: 4, ssn: 'OLD-SECRET-4'})");
        try quicOk(&a, "CREATE GRAPH g6688");
        try quicOk(&a, "USE GRAPH g6688");
        for (0..30) |_| try quicOk(&a, "CREATE (:Q {body: 'unrelated6688'})");
        try quicOk(&a, "USE GRAPH default");
        try quicOk(&a, "CALL geode.fle.configureField('Old', 'ssn', {visibility: ['pii']})");
        try quicOk(&a, "CALL geode.fle.configureField('OldR', 'ssn', {visibility: ['pii']})");
        try quicOk(&a, "CALL geode.fle.grantRole('geode', 'pii')");

        _ = setenv("GEODE_MASTER_KEY", master_key, 1);
        fle_integration.resetGlobalKeyStateForTesting();
        fle_catalog.resetGlobalCatalog(testing.allocator);
        defer {
            fle_catalog.resetGlobalCatalog(testing.allocator);
            fle_integration.setHasEncryptedFields(false);
            fle_integration.resetGlobalKeyStateForTesting();
            _ = unsetenv("GEODE_MASTER_KEY");
        }
        const catalog = try fle_catalog.globalCatalog(testing.allocator);
        var roles = [_][]const u8{"pii"};
        for ([_][]const u8{ "Old", "OldR" }) |t| try catalog.configureField(t, .{ .field_name = "ssn", .encryption = .{ .enabled = true }, .visibility = .{ .to_roles = &roles } });
        fle_integration.setHasEncryptedFields(true);
        const aa = self.arena.allocator();
        for (&self.items, 1..) |*item, k| {
            const edge = k == 5;
            const id = try quicInt(&a, if (edge) "MATCH ()-[r:OldR]->() RETURN id(r)" else try std.fmt.allocPrint(aa, "MATCH (n:Old {{k: {d}}}) RETURN id(n)", .{k}));
            const text = if (edge) "OLD-SECRET-R" else try std.fmt.allocPrint(aa, "OLD-SECRET-{d}", .{k});
            const labels: []const []const u8 = if (edge) &.{"OldR"} else &.{"Old"};
            const sealed = try geode.fle_values.seal(aa, .{ .kind = if (edge) .edge else .node, .labels = labels, .id = id, .tenant = "default" }, "ssn", .{ .String = text });
            item.* = .{ .edge = edge, .id = id, .envelope = sealed.owned orelse return error.NotSealed };
        }
        try quicOk(&a, "MATCH (n:Old {k: 1}) REMOVE n.ssn");
        try quicOk(&a, "MATCH ()-[r:OldR]->() REMOVE r.ssn");
    }

    fn deinit(self: *OldDir) void {
        std.Io.Dir.cwd().deleteTree(io(), self.path) catch {};
        self.arena.deinit();
    }

    /// The start is refused, and says what to do; its output's end.
    fn refusedStart(self: *OldDir) !void {
        const addr = try util.formatAddr(testing.allocator, try util.getRandomPort());
        defer testing.allocator.free(addr);
        var h = try util.spawnServer(testing.allocator, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", self.path }, &.{"GEODE_MASTER_KEY=" ++ master_key});
        defer h.deinit();
        const exited = for (0..600) |_| {
            if (!util.processAlive(h.child.id.?)) break true;
            std.Io.sleep(io(), .{ .nanoseconds = 100 * std.time.ns_per_ms }, .awake) catch {};
        } else false;
        const log = try h.readLogTail(testing.allocator, 1 << 20);
        defer testing.allocator.free(log);
        for ([_][]const u8{ "Refusing to start", "A journal that cannot be finished", "FIELD_LEVEL_ENCRYPTION.md" }) |want| {
            if (std.mem.indexOf(u8, log, want) == null) {
                std.debug.print("the refusal does not say '{s}':\n{s}\n", .{ want, log[log.len -| 4000..] });
                return error.NoWayOutGiven;
            }
        }
        if (!exited) return error.Started;
        try testing.expect(try journalIn(self.path));
    }

    fn shell(self: *OldDir, comptime script: []const u8) !void {
        var threaded = std.Io.Threaded.init(testing.allocator, .{});
        defer threaded.deinit();
        const res = try std.process.run(testing.allocator, threaded.io(), .{ .argv = &.{ "sh", "-ec", script, "sh", self.path }, .stdout_limit = .limited(1 << 16), .stderr_limit = .limited(1 << 16) });
        defer testing.allocator.free(res.stdout);
        defer testing.allocator.free(res.stderr);
        if (res.term != .exited or res.term.exited != 0) {
            std.debug.print("{s}: {any}\n{s}\n", .{ script, res.term, res.stderr });
            return error.ShellFailed;
        }
    }
};

test "audit 2026-12-22: the start after a killed 0.8.27 writes the removed value back, a node's and a relationship's" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var d: OldDir = undefined;
    try d.init("old");
    defer d.deinit();
    try writeOldJournal(d.path, "ssn", d.items[0..4]);
    {
        var server = try Server.start(d.path);
        defer server.stop(); // SIGKILL
        try testing.expect(!try journalIn(d.path));
        var a = try server.admin("pii");
        defer a.deinit();
        const got = try quicStrs(d.arena.allocator(), &a, "MATCH (n:Old) WHERE n.ssn IS NOT NULL RETURN n.ssn");
        try testing.expectEqual(@as(usize, 4), got.len);
        try testing.expectEqualStrings("OLD-SECRET-1", got[0]);
    }
    try writeOldJournal(d.path, "ssn", d.items[4..]);
    var server = try Server.start(d.path);
    defer server.stop();
    try testing.expect(!try journalIn(d.path));
    var a = try server.admin("pii");
    defer a.deinit();
    const note = try quicStrs(d.arena.allocator(), &a, "MATCH ()-[r:OldR]->() WHERE r.ssn IS NOT NULL RETURN r.ssn");
    try testing.expectEqual(@as(usize, 1), note.len);
    try testing.expectEqualStrings("OLD-SECRET-R", note[0]);
    try testing.expectEqual(@as(usize, 4), (try quicStrs(d.arena.allocator(), &a, "MATCH (n:Old) WHERE n.ssn IS NOT NULL RETURN n.ssn")).len);
}

test "audit 2026-12-22: a damaged journal refuses the start, and the way out in FIELD_LEVEL_ENCRYPTION.md works as written" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var d: OldDir = undefined;
    try d.init("damaged");
    defer d.deinit();
    try writeOldJournal(d.path, "ssn", d.items[0..4]);
    defer d.shell("rm -rf \"$1-copy\" \"$1-kept.journal\"") catch {};
    // One bit in the middle.
    const journal = try std.fmt.allocPrint(d.arena.allocator(), "{s}/{s}", .{ d.path, geode.fle_migration.journal_file_name });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io(), journal, d.arena.allocator(), .limited(1 << 20));
    bytes[bytes.len / 2] ^= 1;
    try std.Io.Dir.cwd().writeFile(io(), .{ .sub_path = journal, .data = bytes });
    try d.refusedStart();
    try d.refusedStart();
    // The documented steps.
    try d.shell("cp -a \"$1\" \"$1-copy\"");
    try d.shell("mv \"$1/fle_migration.journal\" \"$1-kept.journal\"");
    var server = try Server.start(d.path);
    defer server.stop();
    var a = try server.admin("pii");
    defer a.deinit();
    try testing.expectEqual(d.items[0].id, try quicInt(&a, "MATCH (n:Old) WHERE n.ssn IS NULL RETURN id(n)"));
    try testing.expectEqual(d.items[4].id, try quicInt(&a, "MATCH ()-[r:OldR]->() WHERE r.ssn IS NULL RETURN id(r)"));
    try quicOk(&a, "MATCH (n:Old {k: 1}) SET n.ssn = 'OLD-SECRET-1'"); // from a backup
    try quicOk(&a, "CALL geode.fle.migrateEncrypt('Old', 'ssn')");
    try testing.expectEqual(@as(usize, 4), (try quicStrs(d.arena.allocator(), &a, "MATCH (n:Old) WHERE n.ssn IS NOT NULL RETURN n.ssn")).len);
}

/// Overwrite with zeros every used page of the node store of each graph under
/// `data_dir` that holds `marker`, and drop what it could be read from instead.
fn damageGraph(data_dir: []const u8, marker: []const u8) !usize {
    const gpa = testing.allocator;
    const page_size = 8192;
    var zeroed: usize = 0;
    var root = try std.Io.Dir.cwd().openDir(io(), data_dir, .{ .iterate = true });
    defer root.close(io());
    var dirs = try root.walk(gpa);
    defer dirs.deinit();
    while (try dirs.next(io())) |entry| {
        if (entry.kind != .directory) continue;
        const path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ data_dir, entry.path });
        defer gpa.free(path);
        // A graph's own directory holds its shards or stores directly.
        if (std.mem.indexOfScalar(u8, entry.path, '/') != null and !std.mem.startsWith(u8, entry.path, "graphs/")) continue;
        if (std.mem.eql(u8, entry.path, "graphs")) continue;
        if (std.mem.count(u8, entry.path, "/") > 1) continue;
        if (!try dirContains(gpa, path, marker)) continue;
        var dir = try std.Io.Dir.cwd().openDir(io(), path, .{ .iterate = true });
        defer dir.close(io());
        var files = try dir.walk(gpa);
        defer files.deinit();
        while (try files.next(io())) |f| {
            if (f.kind != .file) continue;
            if (std.mem.eql(u8, f.basename, "labels.idx") or (std.mem.startsWith(u8, f.basename, "hydration_") and std.mem.endsWith(u8, f.basename, ".snap"))) {
                try f.dir.writeFile(io(), .{ .sub_path = f.basename, .data = "" });
                continue;
            }
            if (!std.mem.eql(u8, f.basename, "nodes.store")) continue;
            var file = try f.dir.openFile(io(), f.basename, .{ .mode = .read_write });
            defer file.close(io());
            const len = try file.length(io());
            var page: u64 = 0;
            while ((page + 1) * page_size <= len) : (page += 1) {
                var head: [32]u8 = undefined;
                _ = try file.readPositionalAll(io(), &head, page * page_size);
                if (std.mem.allEqual(u8, &head, 0)) continue;
                try file.writePositionalAll(io(), &([_]u8{0} ** page_size), page * page_size);
                zeroed += 1;
            }
        }
    }
    return zeroed;
}

test "audit 2026-12-22: damage in another graph does not keep an old journal from being finished, deleted records included; only when all its records are gone does it refuse the start" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var d: OldDir = undefined;
    try d.init("othergraph");
    defer d.deinit();
    {
        var server = try Server.start(d.path);
        var a = try server.admin("pii");
        try quicOk(&a, "MATCH (n:Old {k: 2}) DELETE n");
        a.deinit();
        try server.stopClean();
    }
    try testing.expect(try damageGraph(d.path, "unrelated6688") > 0);
    try writeOldJournal(d.path, "ssn", d.items[0..4]);
    {
        var server = try Server.start(d.path);
        defer server.stop();
        try testing.expect(!try journalIn(d.path));
        var a = try server.admin("pii");
        defer a.deinit();
        try testing.expectEqual(@as(usize, 3), (try quicStrs(d.arena.allocator(), &a, "MATCH (n:Old) WHERE n.ssn IS NOT NULL RETURN n.ssn")).len);
    }
    // The record may be the damaged graph's.
    try writeOldJournal(d.path, "ssn", d.items[1..2]);
    try d.refusedStart();
}
