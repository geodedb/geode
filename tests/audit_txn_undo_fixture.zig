// Shared by the audit 2026-12-22 transaction tests: result rows over the real
// gRPC handlers, the durable undo log with a real ENOSPC, a restart, and
// savepoints.

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const schema = @import("schema");
const grpc = @import("grpc_impl").impl;
const fx = @import("sonny738_r12_grpc_fixture.zig");

const graph_store = geode.graph_store;
const durable = geode.txn_durable_undo;
const statement_undo = geode.statement_undo;
const txn_undo_log = geode.txn_undo_log;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// The rows of `query`, `a|b;c|d`, integers, strings and nulls only.
pub fn rows(ga: std.mem.Allocator, session: []const u8, query: []const u8) ![]const u8 {
    try fx.expectRuns(ga, session, query);
    var out: std.ArrayList(u8) = .empty;
    const req = try fx.encodeProto(ga, schema.PullRequest{ .session_id = session, .page_size = 1000 });
    const pull = try fx.decodeProto(schema.PullResponse, ga, try grpc.handlePull(req, ga));
    const resp = pull.response orelse return error.MissingPayload;
    const page = switch (resp.payload orelse return error.MissingPayload) {
        .page => |p| p,
        else => return error.UnexpectedPayload,
    };
    for (page.rows.items, 0..) |row, i| {
        if (i > 0) try out.append(ga, ';');
        for (row.values.items, 0..) |v, j| {
            if (j > 0) try out.append(ga, '|');
            const kind = v.kind orelse {
                try out.appendSlice(ga, "null");
                continue;
            };
            switch (kind) {
                .int_val => |n| try out.print(ga, "{d}", .{n.value}),
                .string_val => |s| try out.appendSlice(ga, s.value),
                .null_val => try out.appendSlice(ga, "null"),
                else => try out.appendSlice(ga, @tagName(kind)),
            }
        }
    }
    return out.items;
}

pub fn expectRows(ga: std.mem.Allocator, session: []const u8, query: []const u8, want: []const u8) !void {
    const got = try rows(ga, session, query);
    if (!std.mem.eql(u8, got, want)) {
        std.debug.print("{s}: got {s}, want {s}\n", .{ query, got, want });
        return error.WrongRows;
    }
}

/// The installed undo log, whose file a test swaps for /dev/full.
pub const UndoLog = struct {
    l: *durable.Log,
    real: std.Io.File,
    full: ?std.Io.File = null,

    pub fn install(data_dir: []const u8) !UndoLog {
        const l = try durable.Log.open(testing.allocator, data_dir, null);
        durable.install(l);
        return .{ .l = l, .real = l.file };
    }

    /// Every append to the log now fails with ENOSPC.
    pub fn breakWrites(self: *UndoLog) !void {
        self.full = try std.Io.Dir.openFileAbsolute(io(), "/dev/full", .{ .mode = .read_write });
        self.l.file = self.full.?;
    }

    pub fn repairWrites(self: *UndoLog) void {
        self.l.file = self.real;
        if (self.full) |f| f.close(io());
        self.full = null;
    }

    pub fn uninstall(self: *UndoLog) void {
        self.repairWrites();
        _ = durable.uninstall();
        self.l.close();
    }
};

/// A restart: the store closed and reopened from its files, then the undo log
/// recovered, as `geode serve` starts. The log is as a kill would have left
/// it. Answers a session of the reopened store.
pub fn restart(f: *fx.Fixture, log: *UndoLog, name: []const u8) ![]const u8 {
    const report = try restartReport(f, log);
    try testing.expectEqual(@as(usize, 0), report.failed_entries);
    return f.session(name);
}

/// `restart`, answering what recovery reported.
pub fn restartReport(f: *fx.Fixture, log: *UndoLog) !durable.RecoveryReport {
    const data_dir = try f.ga().dupe(u8, graph_store.getGlobalAdapter().?.data_dir);
    log.uninstall();
    // The open transactions go with the process.
    var it = f.sessions.sessions.valueIterator();
    while (it.next()) |e| e.*.state.endTransaction();
    txn_undo_log.getGlobalUndoLog(testing.allocator).clear();
    txn_undo_log.getGlobalUndoLog(testing.allocator).clearSavepoints();
    geode.execution.cleanupCatalogInstance();
    geode.index_manager.cleanupGlobalIndexManager();
    graph_store.deinitGlobalStore();
    f.st = graph_store.getGlobalStore(testing.allocator);
    // It went with the store; its next user would create it in a request's arena.
    _ = txn_undo_log.getGlobalUndoLog(testing.allocator);
    _ = try geode.index_manager.ensureGlobalIndexManager(testing.allocator);
    // As `openTxnUndoLog`: recovered before it is installed.
    const l = try durable.Log.open(testing.allocator, data_dir, null);
    log.* = .{ .l = l, .real = l.file };
    defer durable.install(l);
    return durable.recoverAtStartup(l, f.st);
}

/// What a recovery killed after `n` entries has done; the caller restarts.
/// True when there were no more than `n`.
pub fn undoSomeOfTheLog(f: *fx.Fixture, log: *UndoLog, n: usize) !bool {
    const a = testing.allocator;
    const lock = graph_store.acquireGraphWriteLock("default");
    defer graph_store.releaseGraphLock(lock);
    const raw = try log.l.readAll();
    defer a.free(raw);
    var parsed = try durable.parse(a, null, raw);
    defer parsed.deinit(a);
    const order = try durable.losersNewestFirst(a, &parsed);
    defer a.free(order);
    statement_undo.suspendCapture();
    defer statement_undo.resumeCapture();
    for (order[0..@min(n, order.len)]) |i| try txn_undo_log.undoEntryLogged(f.st, parsed.records.items[i].entry.?, null);
    return n >= order.len;
}

/// The session's transaction on this thread, under its graph's write lock, as
/// the savepoint handlers hold it.
fn inTxn(f: *fx.Fixture, session: []const u8, name: []const u8, back: bool) !void {
    const entry = f.sessions.acquire(session) orelse return error.NoSession;
    defer f.sessions.release(entry);
    const state = entry.state;
    const scope = state.enterSessionTxn();
    defer state.leaveSessionTxn(scope);
    const lock = graph_store.acquireGraphWriteLock(state.txnLockGraph(state.sessionGraph()));
    defer graph_store.releaseGraphLock(lock);
    const log = txn_undo_log.getGlobalUndoLog(testing.allocator);
    if (back) try log.rollbackToSavepoint(name, graph_store.getGlobalStore(testing.allocator)) else try log.createSavepoint(name);
}

pub fn savepoint(f: *fx.Fixture, session: []const u8, name: []const u8) !void {
    return inTxn(f, session, name, false);
}

pub fn rollbackTo(f: *fx.Fixture, session: []const u8, name: []const u8) !void {
    return inTxn(f, session, name, true);
}

/// The first node, or relationship, the open transactions deleted.
pub fn deletedNode() ?@FieldType(txn_undo_log.UndoEntry, "DeleteNode") {
    for (txn_undo_log.getGlobalUndoLog(testing.allocator).entries.items) |e| if (e == .DeleteNode) return e.DeleteNode;
    return null;
}

pub fn deletedEdge() ?@FieldType(txn_undo_log.UndoEntry, "DeleteEdge") {
    for (txn_undo_log.getGlobalUndoLog(testing.allocator).entries.items) |e| if (e == .DeleteEdge) return e.DeleteEdge;
    return null;
}
