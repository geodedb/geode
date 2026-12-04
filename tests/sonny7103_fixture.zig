// SONNY-7103: helpers the SONNY-7103 regressions share. The in-process gRPC
// fixture (`sonny738_r12_grpc_fixture.zig`: real handlers, a persisted store
// with graphs g1 and g2), a restart of that process state against the same
// data directory, and a reader of a result's first column.

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const schema = @import("schema");
const grpc = @import("grpc_impl").impl;
pub const fx = @import("sonny738_r12_grpc_fixture.zig");

const graph_store = geode.graph_store;
const execution = geode.execution;
const index_manager = geode.index_manager;

/// Tear the process-global engine state down (sessions, catalog, index
/// manager, store and its storage adapter, fulltext engines included) and
/// bring it back up against the SAME data directory, as a restart does: the
/// catalog is read again from `geode_catalog.dat`, the graphs and their
/// fulltext engines are reopened from disk, and every in-memory index and
/// registry starts empty. The sessions are gone; make new ones.
pub fn restart(f: *fx.Fixture) !void {
    grpc.setSessionStore(null);
    f.sessions.deinit();
    execution.cleanupCatalogInstance();
    index_manager.cleanupGlobalIndexManager();
    graph_store.deinitGlobalStore();

    f.st = graph_store.getGlobalStore(testing.allocator);
    if (graph_store.getGlobalAdapter() == null) return error.ExpectedPersistedAdapter;
    _ = geode.txn_undo_log.getGlobalUndoLog(testing.allocator);
    _ = try index_manager.ensureGlobalIndexManager(testing.allocator);
    f.h.ctx.catalog = try execution.ensureCatalogInstance(testing.allocator);
    f.sessions = grpc.SessionStore.init(f.arena.allocator(), .{});
    grpc.setSessionStore(&f.sessions);
}

/// The outcome of `query`: the first column of every row (an INT or null
/// per row), or the refusal's SQLSTATE.
pub const Outcome = struct {
    code: ?[]const u8 = null,
    message: []const u8 = "",
    ints: []?i64 = &.{},
};

pub fn run(ga: std.mem.Allocator, session: []const u8, query: []const u8) !Outcome {
    const resp = try fx.execute(ga, session, query);
    switch (resp.payload orelse return error.MissingPayload) {
        .@"error" => |e| return .{ .code = e.code, .message = e.message },
        .schema => {},
        else => return .{},
    }
    var out: std.ArrayList(?i64) = .empty;
    while (true) {
        const req = try fx.encodeProto(ga, schema.PullRequest{ .session_id = session, .page_size = 256 });
        const pull = try fx.decodeProto(schema.PullResponse, ga, try grpc.handlePull(req, ga));
        const presp = pull.response orelse return error.MissingPayload;
        switch (presp.payload orelse return error.MissingPayload) {
            .page => |p| {
                for (p.rows.items) |row| {
                    if (row.values.items.len == 0) {
                        try out.append(ga, null);
                        continue;
                    }
                    const k = row.values.items[0].kind orelse {
                        try out.append(ga, null);
                        continue;
                    };
                    try out.append(ga, switch (k) {
                        .int_val => |x| x.value,
                        else => null,
                    });
                }
                if (p.final or p.rows.items.len == 0) break;
            },
            .@"error" => |e| return .{ .code = e.code, .message = e.message },
            else => return error.UnexpectedPayload,
        }
    }
    return .{ .ints = try out.toOwnedSlice(ga) };
}

/// The first column of every row `query` answers; it must run.
pub fn ints(ga: std.mem.Allocator, session: []const u8, query: []const u8) ![]?i64 {
    const o = try run(ga, session, query);
    if (o.code) |c| {
        std.debug.print("{s}: refused {s} {s}\n", .{ query, c, o.message });
        return error.QueryFailed;
    }
    return o.ints;
}

/// The number of rows `query` answers; it must run.
pub fn rows(ga: std.mem.Allocator, session: []const u8, query: []const u8) !usize {
    return (try ints(ga, session, query)).len;
}

/// `query` must run.
pub fn runs(ga: std.mem.Allocator, session: []const u8, query: []const u8) !void {
    _ = try ints(ga, session, query);
}

/// `query` must be refused, with `code` when one is given.
pub fn refused(ga: std.mem.Allocator, session: []const u8, query: []const u8, code: ?[]const u8) !void {
    const o = try run(ga, session, query);
    const got = o.code orelse {
        std.debug.print("{s}: ran ({d} rows); expected a refusal\n", .{ query, o.ints.len });
        return error.ExpectedRefusal;
    };
    if (code) |want| {
        if (!std.mem.eql(u8, got, want)) {
            std.debug.print("{s}: refused {s} {s}; expected {s}\n", .{ query, got, o.message, want });
            return error.WrongRefusal;
        }
    }
}

pub fn expectRows(ga: std.mem.Allocator, session: []const u8, what: []const u8, query: []const u8, want: usize) !void {
    const got = try rows(ga, session, query);
    if (got != want) std.debug.print("{s}: '{s}' answers {d} rows; expected {d}\n", .{ what, query, got, want });
    try testing.expectEqual(want, got);
}

/// The ids of the nodes of `label` in `graph`.
pub fn nodesOf(graph: []const u8, label: []const u8) []const u64 {
    const st = graph_store.getGlobalStore(graph_store.global_allocator());
    return st.getNodesByLabel(graph, label) orelse &.{};
}

/// Does `got` hold `id`?
pub fn holds(got: []const ?i64, id: u64) bool {
    for (got) |g| if (g) |v| if (v == @as(i64, @intCast(id))) return true;
    return false;
}
