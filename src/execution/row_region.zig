// CANARY: REQ=REQ-AUDIT-ROW-REGION; FEATURE="ReadExecutorBudget"; ASPECT=FreedPerIncomingRow; STATUS=TESTED; TEST=tests/test_audit_unwind_removed.zig; OWNER=engine; UPDATED=2026-12-23
//! What a statement part takes to run for one incoming row, freed when the
//! row is done.
//!
//! A statement with more than one part has a region of its own around those of
//! its rows (`overStatement`), so what the statement keeps is charged too.
//!
//! A part after a FOR (or a WITH, a MATCH) is read once per incoming row. What
//! that read computed was on the statement's scratch arena, and the nodes it
//! looked at were boxes in the store, both kept until the statement (or the
//! graph's next checkpoint) ended and neither charged to a budget: 2 million
//! rows held 12 GB under a budget of 8. Inside a region the scratch arena is
//! the row's own, on the statement's metered allocator, and the boxes are the
//! region's. `leave` copies what the row's result holds out to the enclosing
//! scratch, charged to the statement, and frees the rest.

const std = @import("std");
const execution = @import("../execution.zig");
const ast = @import("../gql/ast.zig");
const eval = @import("../eval.zig");
const graph_store = @import("../graph_store.zig");
const query_arena = @import("../server/query_arena.zig");
const read_budget = @import("../read_budget.zig");
const write_budget = @import("../write_budget.zig");
const property_codec = @import("../property_value_codec.zig");
const value_utilities = @import("value_utilities.zig");

const ExecutionResult = execution.ExecutionResult;
const Value = @import("../value_types.zig").Value;

/// Kept between rows, so that a small row does not go back to the allocator.
const retained_bytes = 64 * 1024;

threadlocal var t_region: ?*RowRegion = null;

pub const RowRegion = struct {
    allocator: std.mem.Allocator,
    store: *graph_store.GraphStore,
    arena: std.heap.ArenaAllocator,
    boxes: graph_store.ScanRegion,
    /// The scratch the row's results are copied to.
    outer: ?std.mem.Allocator = null,
    parent: ?*RowRegion = null,
    /// The box kept for a node an earlier row held. Nothing is written while
    /// the region's rows are read, so one box serves them all.
    kept: std.AutoHashMapUnmanaged(u64, *graph_store.Node) = .empty,
    /// The boxes of this row, and whether each is kept.
    mine: std.AutoHashMapUnmanaged(usize, bool) = .empty,
    entered: bool = false,
    /// The region of a whole statement (`overStatement`): its result leaves
    /// the budget with it, and rows may hold a node as it was at two times.
    whole: bool = false,

    /// Must not move after `enter`.
    pub fn init(allocator: std.mem.Allocator) RowRegion {
        const store = graph_store.getGlobalStore(allocator);
        return .{
            .allocator = allocator,
            .store = store,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .boxes = .{ .store = store },
        };
    }

    pub fn deinit(self: *RowRegion) void {
        if (self.entered) self.abandon();
        self.arena.deinit();
        self.kept.deinit(self.allocator);
        self.mine.deinit(self.allocator);
        self.boxes.deinit();
    }

    pub fn enter(self: *RowRegion) void {
        // Without a scratch arena the results own or borrow from the caller's
        // allocator: nothing is the row's alone.
        self.outer = query_arena.currentScratchAllocator() orelse return;
        _ = query_arena.pushScratchAllocator(self.arena.allocator());
        self.boxes.prev = graph_store.pushScanRegion(&self.boxes);
        self.parent = t_region;
        t_region = self;
        self.entered = true;
    }

    /// The row failed: nothing of it is kept.
    pub fn abandon(self: *RowRegion) void {
        if (!self.entered) return;
        self.pop();
        self.boxes.release(null);
        _ = self.arena.reset(.{ .retain_with_limit = retained_bytes });
    }

    fn pop(self: *RowRegion) void {
        t_region = self.parent;
        graph_store.popScanRegion(self.boxes.prev);
        query_arena.popScratchAllocator(self.outer);
        self.entered = false;
    }

    /// The row is done: `result` holds nothing of the region's after. On an
    /// error it is the caller's to free, and nothing of the row is kept.
    pub fn leave(self: *RowRegion, result: *ExecutionResult) !void {
        if (!self.entered) return;
        errdefer self.abandon();
        const out = self.outer.?;
        self.mine.clearRetainingCapacity();
        try self.mine.ensureTotalCapacity(self.allocator, @intCast(self.boxes.nodes.items.len));
        for (self.boxes.nodes.items) |box| self.mine.putAssumeCapacity(@intFromPtr(box), false);

        const entities = try execution.OwnedGraphEntities.init(self.allocator);
        entities.destroy_node = value_utilities.destroyOwnedNode;
        entities.destroy_edge = value_utilities.destroyOwnedEdge;
        var copier = value_utilities.EntityCopier{ .allocator = self.allocator, .entities = entities, .region = self };
        defer copier.nodes.deinit(self.allocator);
        defer copier.edges.deinit(self.allocator);
        errdefer entities.deinit();

        var cells: usize = 0;
        for (result.rows) |row| cells += row.len;
        // A statement's on its scratch arena: an entry point that opened that
        // arena copies the result out of one that was used, and so makes the
        // nodes the result's own (`detachFromStatementScratch`).
        const copies = try (if (self.whole) out else self.arena.allocator()).alloc(Value, cells);
        var bytes: u64 = 0;
        var at: usize = 0;
        for (result.rows) |row| for (row) |cell| {
            copies[at] = try copyOut(out, cell, &bytes);
            try copier.own(&copies[at]);
            at += 1;
        };
        // An enclosing region's arena is metered already.
        if (self.parent == null and !self.whole) {
            read_budget.charge(bytes);
            write_budget.charge(bytes);
        }

        // Nothing below fails.
        at = 0;
        const free_value = result.free_value orelse &value_utilities.freeValue;
        for (result.rows) |row| for (row) |*cell| {
            if (result.owns_value_memory) free_value(self.allocator, cell.*);
            cell.* = copies[at];
            at += 1;
        };
        result.owns_value_memory = false;
        result.free_value = null;
        if (result.owned_graph_entities) |old| old.deinit();
        result.owned_graph_entities = null;
        if (entities.nodes.items.len + entities.edges.items.len == 0) {
            entities.deinit();
        } else result.owned_graph_entities = entities;

        self.pop();
        self.boxes.release(&self.mine);
        _ = self.arena.reset(.{ .retain_with_limit = retained_bytes });
    }

    /// The node a kept row holds in place of `node`: itself when it outlives
    /// the region, the one box kept for its id when it is the region's; null
    /// when it is no box and is copied.
    pub fn keepNode(self: *RowRegion, node: *const graph_store.Node) !?*const graph_store.Node {
        const is_kept = self.mine.getPtr(@intFromPtr(node)) orelse
            return if (self.store.isScanBox(node)) node else null;
        if (self.whole) {
            is_kept.* = true;
            return node;
        }
        const gop = try self.kept.getOrPut(self.allocator, node.id);
        if (!gop.found_existing) {
            gop.value_ptr.* = @constCast(node);
            is_kept.* = true;
        }
        return gop.value_ptr.*;
    }
};

/// `run(allocator, args...)`, a statement or a query of several parts, on a
/// region of its own unless one is open: all its scratch memory is metered.
pub fn overStatement(allocator: std.mem.Allocator, comptime run: anytype, args: anytype) anyerror!ExecutionResult {
    if (active()) return @call(.auto, run, .{allocator} ++ args);
    var region = RowRegion.init(allocator);
    region.whole = true;
    defer region.deinit();
    region.enter();
    var result: ExecutionResult = try @call(.auto, run, .{allocator} ++ args);
    errdefer result.deinit(allocator);
    try region.leave(&result);
    return result;
}

/// Outside every region while it is open: for a result the whole statement
/// reads (an uncorrelated subquery's, run once), computed while a row is.
pub const Outside = struct {
    region: ?*RowRegion,
    scratch: ?std.mem.Allocator = null,
    boxes: ?*graph_store.ScanRegion = null,

    pub fn open() Outside {
        const region = t_region orelse return .{ .region = null };
        var outermost = region;
        while (outermost.parent) |p| outermost = p;
        const scratch = query_arena.pushScratchAllocator(outermost.outer.?);
        t_region = null;
        return .{ .region = region, .scratch = scratch, .boxes = graph_store.pushScanRegion(null) };
    }

    pub fn close(self: Outside) void {
        const region = self.region orelse return;
        t_region = region;
        graph_store.popScanRegion(self.boxes);
        query_arena.popScratchAllocator(self.scratch);
    }
};

/// Whether `condition` is True. What it computed is freed.
pub fn holds(allocator: std.mem.Allocator, condition: ast.Expr, env: eval.Env) !bool {
    var region = RowRegion.init(allocator);
    defer region.deinit();
    region.enter();
    const verdict = try eval.evalExpr(value_utilities.lentAllocator(allocator), condition, env);
    return verdict == .Bool and verdict.Bool;
}

/// Whether the scratch arena is a region's, which the budget meters.
pub fn active() bool {
    return t_region != null;
}

/// A copy of `value` on `out` that holds nothing of the original but the
/// nodes and relationships; `bytes` grows by what it took.
fn copyOut(out: std.mem.Allocator, value: Value, bytes: *u64) !Value {
    switch (value) {
        .Null, .Int, .Bool, .Node, .Edge => return value,
        .Str => |s| {
            bytes.* += s.len;
            return .{ .Str = try out.dupe(u8, s) };
        },
        .Decimal => |d| {
            var copy = d;
            if (d.orig_repr) |s| {
                bytes.* += s.len;
                copy.orig_repr = try out.dupe(u8, s);
            }
            return .{ .Decimal = copy };
        },
        .List => |items| {
            const copy = try out.alloc(Value, items.len);
            bytes.* += items.len * @sizeOf(Value);
            for (items, copy) |item, *c| c.* = try copyOut(out, item, bytes);
            return .{ .List = copy };
        },
        .Map => |map| {
            var copy = std.StringHashMap(Value).init(out);
            try copy.ensureTotalCapacity(map.count());
            var it = map.iterator();
            while (it.next()) |entry| {
                bytes.* += entry.key_ptr.len + 2 * (@sizeOf(Value) + @sizeOf([]const u8));
                copy.putAssumeCapacity(try out.dupe(u8, entry.key_ptr.*), try copyOut(out, entry.value_ptr.*, bytes));
            }
            return .{ .Map = copy };
        },
        .Path => |path| {
            bytes.* += (path.nodes.len + path.edges.len) * @sizeOf(usize);
            return .{ .Path = .{
                .nodes = try out.dupe(*const graph_store.Node, path.nodes),
                .edges = try out.dupe(*const graph_store.Edge, path.edges),
            } };
        },
        .ExtValue => |ext| {
            bytes.* += extBytes(ext);
            return .{ .ExtValue = try property_codec.cloneExtValue(out, ext) };
        },
        else => {
            const ext = try property_codec.valueToExtValue(out, value);
            bytes.* += extBytes(ext);
            return property_codec.extValueToValue(ext);
        },
    }
}

/// The large payloads only: a tripwire, not a ledger.
fn extBytes(ext: @FieldType(Value, "ExtValue")) u64 {
    return switch (ext) {
        .Str, .Text, .Bytea, .Json => |s| s.len,
        .Jsonb => |doc| doc.data.len,
        .Xml => |doc| doc.data.len,
        .VectorF32 => |v| v.data.len * @sizeOf(f32),
        .VectorI32 => |v| v.data.len * @sizeOf(i32),
        else => 32,
    };
}
