// Audit 2026-12-22, QR-3 round 3: random transactions of three sessions, with
// savepoints, relationships, deletes, a UNIQUE and an IS NOT NULL constraint
// and a crash at any step, against a model that shares nothing with the
// server's undo or claims: the expected graph is every change not undone,
// applied in order, and the expected refusals compare each change with every
// change of the other open transactions. Bounded in time; a failure prints
// its seed and the steps, and GEODE_TXN_MODEL_SEED repeats it.

const std = @import("std");
const testing = std.testing;
const geode = @import("geode");
const fx = @import("sonny738_r12_grpc_fixture.zig");
const undo = @import("audit_txn_undo_fixture.zig");

/// False judges only what holds whatever happens to an overlapping change
/// (`Run.invariants`): how the code before claims was tested.
const strict = true;

const Effect = union(enum) {
    node_new: struct { i: u32, x: u32, u: ?u32 },
    node_del: struct { i: u32 },
    set_x: struct { i: u32, v: ?u32 },
    /// `same`: the node has that value, or has or lacks the label, already.
    set_u: struct { i: u32, v: ?u32, same: bool },
    label_u: struct { i: u32, on: bool, same: bool },
    link_new: struct { w: u32, a: u32, b: u32, v: u32 },
    link_del: struct { w: u32, a: u32, b: u32 },
    set_v: struct { w: u32, v: u32 },
    /// Node `i` no longer holds UNIQUE key `u`, or might not.
    gave_up: struct { i: u32, u: u32 },

    fn uses(self: Effect, i: u32) bool {
        return switch (self) {
            .link_new => |l| l.a == i or l.b == i,
            .link_del, .set_v, .gave_up => false,
            inline else => |n| n.i == i,
        };
    }

    /// Must this change be refused while `held` is another transaction's?
    fn overlaps(self: Effect, held: Effect) bool {
        return switch (held) {
            .node_new => |n| self.uses(n.i),
            .node_del => |n| self.uses(n.i),
            .set_x => |n| switch (self) {
                .node_del => |s| s.i == n.i,
                .set_x => |s| s.i == n.i,
                else => false,
            },
            // The constraint is on both, so a change of either meets both.
            .set_u => |n| self == .set_u and self.set_u.i == n.i or !n.same and self.changesKeyOf(n.i) or self.deletes(n.i),
            .label_u => |n| self == .label_u and self.label_u.i == n.i or !n.same and self.changesKeyOf(n.i) or self.deletes(n.i),
            .link_new => |l| self.changesLink(l.w),
            .set_v => |l| self.changesLink(l.w),
            .link_del => |l| switch (self) {
                .node_del => |s| s.i == l.a or s.i == l.b,
                else => false,
            },
            .gave_up => false,
        };
    }

    fn changesKeyOf(self: Effect, i: u32) bool {
        return switch (self) {
            .set_u => |s| s.i == i and !s.same,
            .label_u => |s| s.i == i and !s.same,
            else => false,
        };
    }

    fn deletes(self: Effect, i: u32) bool {
        return self == .node_del and self.node_del.i == i;
    }

    fn changesLink(self: Effect, w: u32) bool {
        return switch (self) {
            .link_del => |l| l.w == w,
            .set_v => |l| l.w == w,
            else => false,
        };
    }
};

const Change = struct {
    txn: u32,
    effect: Effect,
    undone: bool = false,
};

const Node = struct { x: ?u32, u: ?u32, unique: bool };
const Link = struct { a: u32, b: u32, v: u32 };

const State = struct {
    nodes: std.AutoArrayHashMapUnmanaged(u32, Node) = .empty,
    links: std.AutoArrayHashMapUnmanaged(u32, Link) = .empty,

    fn apply(s: *State, a: std.mem.Allocator, e: Effect) !void {
        switch (e) {
            .node_new => |n| try s.nodes.put(a, n.i, .{ .x = n.x, .u = n.u, .unique = n.u != null }),
            .node_del => |n| _ = s.nodes.orderedRemove(n.i),
            .set_x => |n| if (s.nodes.getPtr(n.i)) |p| {
                p.x = n.v;
            },
            .set_u => |n| if (s.nodes.getPtr(n.i)) |p| {
                p.u = n.v;
            },
            .label_u => |n| if (s.nodes.getPtr(n.i)) |p| {
                p.unique = n.on;
            },
            .link_new => |l| try s.links.put(a, l.w, .{ .a = l.a, .b = l.b, .v = l.v }),
            .link_del => |l| _ = s.links.orderedRemove(l.w),
            .set_v => |l| if (s.links.getPtr(l.w)) |p| {
                p.v = l.v;
            },
            .gave_up => {},
        }
    }

    fn key(s: *const State, i: u32) ?u32 {
        const n = s.nodes.get(i) orelse return null;
        return if (n.unique) n.u else null;
    }
};

const Session = struct {
    name: []const u8,
    txn: ?u32 = null,
    /// The change its savepoint is before.
    savepoint: ?usize = null,
    /// A statement of its transaction failed: that undid the transaction, and
    /// the session answers nothing until it ends it.
    aborted: bool = false,
};

const Run = struct {
    f: *fx.Fixture,
    log: *undo.UndoLog,
    /// Of the round.
    a: std.mem.Allocator,
    rng: std.Random,
    sessions: [3]Session = undefined,
    /// Never in a transaction: what the others left.
    reader: []const u8 = "",
    changes: std.ArrayList(Change) = .empty,
    steps: std.ArrayList([]const u8) = .empty,
    next_txn: u32 = 1,
    next: u32 = 1,
    logins: *u32,
    ran: usize = 0,
    refused: usize = 0,
    crashes: usize = 0,

    fn fail(_: *Run, comptime fmt: []const u8, args: anytype) error{ModelDiffers} {
        std.debug.print(fmt ++ "\n", args);
        return error.ModelDiffers;
    }

    fn step(r: *Run, comptime fmt: []const u8, args: anytype) !void {
        try r.steps.append(r.a, try std.fmt.allocPrint(r.a, fmt, args));
    }

    fn unique(r: *Run) u32 {
        defer r.next += 1;
        return r.next;
    }

    fn login(r: *Run) !void {
        r.logins.* += 1;
        r.reader = try r.f.session(try std.fmt.allocPrint(r.f.ga(), "model{d}", .{r.logins.*}));
        for (&r.sessions) |*s| {
            r.logins.* += 1;
            s.* = .{ .name = try r.f.session(try std.fmt.allocPrint(r.f.ga(), "model{d}", .{r.logins.*})) };
        }
    }

    fn state(r: *Run) !State {
        var s: State = .{};
        for (r.changes.items) |c| if (!c.undone) try s.apply(r.a, c.effect);
        return s;
    }

    fn isOpen(r: *const Run, txn: u32) bool {
        for (r.sessions) |s| if (s.txn == txn) return true;
        return false;
    }

    fn undoFrom(r: *Run, txn: u32, from: usize) void {
        for (r.changes.items[from..]) |*c| if (c.txn == txn) {
            c.undone = true;
        };
    }

    const Verdict = enum { runs, conflicts, duplicate };

    /// What a statement that makes `effects` as transaction `txn` answers.
    fn judge(r: *Run, txn: u32, before: *const State, effects: []const Effect) !Verdict {
        for (r.changes.items) |held| {
            if (held.txn == txn or !r.isOpen(held.txn)) continue;
            for (effects) |e| if (e.overlaps(held.effect)) {
                return .conflicts;
            };
        }
        // The keys it takes.
        var after = before.*;
        after.nodes = try before.nodes.clone(r.a);
        after.links = try before.links.clone(r.a);
        for (effects) |e| try after.apply(r.a, e);
        var duplicate = false;
        for (effects) |e| {
            const i = switch (e) {
                .node_new => |n| n.i,
                inline .set_u, .label_u => |n| if (n.same) continue else n.i,
                else => continue,
            };
            const k = after.key(i) orelse continue;
            for (r.changes.items) |held| {
                if (held.txn == txn or !r.isOpen(held.txn)) continue;
                const theirs = switch (held.effect) {
                    .gave_up => |g| g.u == k,
                    .node_new => |n| n.i != i and after.key(n.i) == k,
                    .set_u => |n| !n.same and n.i != i and after.key(n.i) == k,
                    .label_u => |n| n.i != i and after.key(n.i) == k,
                    else => false,
                };
                if (theirs) return .conflicts;
            }
            for (after.nodes.keys()) |j| if (j != i and after.key(j) == k) {
                duplicate = true;
            };
        }
        return if (duplicate) .duplicate else .runs;
    }

    fn execute(r: *Run, s: *Session, effects: []const Effect, query: []const u8) !void {
        const txn = s.txn orelse blk: {
            defer r.next_txn += 1;
            break :blk r.next_txn;
        };
        const before = try r.state();
        const want = try r.judge(txn, &before, effects);
        const code = try fx.outcome(r.f.ga(), s.name, query);
        try r.step("{s}: {s} -> {s}", .{ s.name, query, code orelse "ran" });
        r.ran += 1;
        if (code) |c| {
            const conflict = std.mem.eql(u8, c, "40001");
            if (conflict) r.refused += 1;
            if (!conflict and !std.mem.eql(u8, c, "23505")) return r.fail("unexpected {s}", .{c});
            if (strict and !(if (conflict) want == .conflicts else want == .duplicate))
                return r.fail("refused with {s}, want {s}", .{ c, @tagName(want) });
            if (s.txn) |own| {
                r.undoFrom(own, 0);
                s.* = .{ .name = s.name, .aborted = true };
            }
            return;
        } else if (strict and want != .runs) return r.fail("ran, want {s}", .{@tagName(want)});
        // What it gives up is held too.
        for (effects) |e| {
            const i = switch (e) {
                .node_del => |n| n.i,
                inline .set_u, .label_u => |n| if (n.same) continue else n.i,
                else => continue,
            };
            if (before.key(i)) |k| try r.changes.append(r.a, .{ .txn = txn, .effect = .{ .gave_up = .{ .i = i, .u = k } } });
        }
        for (effects) |e| try r.changes.append(r.a, .{ .txn = txn, .effect = e });
    }

    fn anyNode(r: *Run, s: *const State) ?u32 {
        const n = s.nodes.count();
        // Mostly the same few, so that the sessions meet.
        return if (n == 0) null else s.nodes.keys()[r.rng.uintLessThan(usize, if (r.rng.uintLessThan(u32, 4) > 0) @min(n, 2) else n)];
    }

    fn anyLink(r: *Run, s: *const State) ?u32 {
        const n = s.links.count();
        return if (n == 0) null else s.links.keys()[r.rng.uintLessThan(usize, n)];
    }

    fn act(r: *Run) !void {
        const s = &r.sessions[r.rng.uintLessThan(usize, 3)];
        const ga = r.f.ga();
        const now = try r.state();
        const p = r.a;
        if (s.aborted and r.rng.boolean()) return r.end(s, r.rng.boolean());
        if (s.aborted) return;
        switch (r.rng.uintLessThan(u32, 100)) {
            0...11 => if (s.txn == null) {
                try fx.begin(ga, s.name);
                s.txn = r.next_txn;
                r.next_txn += 1;
                try r.step("{s}: BEGIN", .{s.name});
            },
            12...17 => try r.end(s, true),
            18...23 => try r.end(s, false),
            24...28 => if (s.txn != null) {
                try undo.savepoint(r.f, s.name, "sp");
                s.savepoint = r.changes.items.len;
                try r.step("{s}: SAVEPOINT", .{s.name});
            },
            29...34 => if (s.savepoint) |from| {
                undo.rollbackTo(r.f, s.name, "sp") catch |err| return r.fail("{s}: ROLLBACK TO: {s}", .{ s.name, @errorName(err) });
                r.undoFrom(s.txn.?, from);
                try r.step("{s}: ROLLBACK TO", .{s.name});
            },
            35...36 => try r.crash(),
            37...51 => {
                const i = r.unique();
                const x = r.unique();
                const u: ?u32 = if (r.rng.boolean()) r.rng.uintLessThan(u32, 3) else null;
                const q = if (u) |k| try std.fmt.allocPrint(p, "CREATE (:M:U {{i: {d}, x: {d}, u: {d}}})", .{ i, x, k }) else try std.fmt.allocPrint(p, "CREATE (:M {{i: {d}, x: {d}}})", .{ i, x });
                try r.execute(s, &.{.{ .node_new = .{ .i = i, .x = x, .u = u } }}, q);
            },
            52...59 => {
                const i = r.anyNode(&now) orelse return;
                const x = r.unique();
                try r.execute(s, &.{.{ .set_x = .{ .i = i, .v = x } }}, try std.fmt.allocPrint(p, "MATCH (n:M {{i: {d}}}) SET n.x = {d}", .{ i, x }));
            },
            60...62 => {
                const i = r.anyNode(&now) orelse return;
                const x = r.unique();
                try r.execute(s, &.{.{ .set_x = .{ .i = i, .v = x } }}, try std.fmt.allocPrint(p, "MERGE (n:M {{i: {d}}}) SET n.x = {d}", .{ i, x }));
            },
            63...65 => {
                const i = r.anyNode(&now) orelse return;
                try r.execute(s, &.{.{ .set_x = .{ .i = i, .v = null } }}, try std.fmt.allocPrint(p, "MATCH (n:M {{i: {d}}}) REMOVE n.x", .{i}));
            },
            66...71 => {
                const i = r.anyNode(&now) orelse return;
                const k = r.rng.uintLessThan(u32, 3);
                try r.execute(s, &.{.{ .set_u = .{ .i = i, .v = k, .same = now.nodes.get(i).?.u == k } }}, try std.fmt.allocPrint(p, "MATCH (n:M {{i: {d}}}) SET n.u = {d}", .{ i, k }));
            },
            72...75 => {
                const i = r.anyNode(&now) orelse return;
                const on = r.rng.boolean();
                try r.execute(s, &.{.{ .label_u = .{ .i = i, .on = on, .same = now.nodes.get(i).?.unique == on } }}, try std.fmt.allocPrint(p, "MATCH (n:M {{i: {d}}}) {s} n:U", .{ i, if (on) "SET" else "REMOVE" }));
            },
            76...82 => {
                const i = r.anyNode(&now) orelse return;
                var effects: std.ArrayList(Effect) = .empty;
                for (now.links.keys(), now.links.values()) |w, l| if (l.a == i or l.b == i) try effects.append(p, .{ .link_del = .{ .w = w, .a = l.a, .b = l.b } });
                try effects.append(p, .{ .node_del = .{ .i = i } });
                try r.execute(s, effects.items, try std.fmt.allocPrint(p, "MATCH (n:M {{i: {d}}}) DETACH DELETE n", .{i}));
            },
            83...91 => {
                const a = r.anyNode(&now) orelse return;
                const b = r.anyNode(&now) orelse return;
                if (a == b) return;
                const w = r.unique();
                const v = r.unique();
                try r.execute(s, &.{.{ .link_new = .{ .w = w, .a = a, .b = b, .v = v } }}, try std.fmt.allocPrint(p, "MATCH (a:M {{i: {d}}}), (b:M {{i: {d}}}) CREATE (a)-[:L {{w: {d}, v: {d}}}]->(b)", .{ a, b, w, v }));
            },
            92...95 => {
                const w = r.anyLink(&now) orelse return;
                const l = now.links.get(w).?;
                try r.execute(s, &.{.{ .link_del = .{ .w = w, .a = l.a, .b = l.b } }}, try std.fmt.allocPrint(p, "MATCH ()-[r:L {{w: {d}}}]->() DELETE r", .{w}));
            },
            else => {
                const w = r.anyLink(&now) orelse return;
                const v = r.unique();
                try r.execute(s, &.{.{ .set_v = .{ .w = w, .v = v } }}, try std.fmt.allocPrint(p, "MATCH ()-[r:L {{w: {d}}}]->() SET r.v = {d}", .{ w, v }));
            },
        }
    }

    fn end(r: *Run, s: *Session, commits: bool) !void {
        if (s.txn == null and !s.aborted) return;
        const ok = if (commits) try fx.commit(r.f.ga(), s.name) else try fx.rollback(r.f.ga(), s.name);
        try r.step("{s}: {s}", .{ s.name, if (commits) "COMMIT" else "ROLLBACK" });
        if (ok == (commits and s.aborted)) return r.fail("{s}: its transaction's end answered {}", .{ s.name, ok });
        if (!commits) if (s.txn) |txn| r.undoFrom(txn, 0);
        s.* = .{ .name = s.name };
    }

    fn crash(r: *Run) !void {
        try r.step("KILL", .{});
        r.crashes += 1;
        for (r.sessions) |s| if (s.txn) |txn| r.undoFrom(txn, 0);
        // One in three is killed again, somewhere in its recovery.
        if (r.rng.uintLessThan(u32, 3) == 0) {
            const n = r.rng.uintLessThan(usize, 12);
            try r.step("KILL after {d} undone", .{n});
            if (strict) _ = try undo.undoSomeOfTheLog(r.f, r.log, n);
        }
        const report = try undo.restartReport(r.f, r.log);
        if (report.failed_entries != 0) return r.fail("recovery could not undo {d} entries", .{report.failed_entries});
        try r.login();
    }

    /// The graph is the model's.
    fn compare(r: *Run) !void {
        const s = try r.state();
        var nodes: std.ArrayList(u8) = .empty;
        var labelled: std.ArrayList(u8) = .empty;
        var links: std.ArrayList(u8) = .empty;
        // Ids are given in order, but undone deletes are put back in place.
        const ids = try r.a.dupe(u32, s.nodes.keys());
        std.mem.sort(u32, ids, {}, std.sort.asc(u32));
        for (ids) |i| {
            const n = s.nodes.get(i).?;
            try nodes.print(r.a, "{s}{d}|{s}|{s}", .{ if (nodes.items.len > 0) ";" else "", i, try r.text(n.x), try r.text(n.u) });
            if (n.unique) try labelled.print(r.a, "{s}{d}", .{ if (labelled.items.len > 0) ";" else "", i });
        }
        const ws = try r.a.dupe(u32, s.links.keys());
        std.mem.sort(u32, ws, {}, std.sort.asc(u32));
        for (ws) |w| {
            const l = s.links.get(w).?;
            try links.print(r.a, "{s}{d}|{d}|{d}|{d}", .{ if (links.items.len > 0) ";" else "", w, l.v, l.a, l.b });
        }
        for ([_][2][]const u8{
            .{ "MATCH (n:M) RETURN n.i, n.x, n.u ORDER BY n.i", nodes.items },
            .{ "MATCH (n:U) RETURN n.i ORDER BY n.i", labelled.items },
            .{ "MATCH (a:M)-[r:L]->(b:M) RETURN r.w, r.v, a.i, b.i ORDER BY r.w", links.items },
        }) |q| {
            const got = try r.rows(q[0]);
            if (!std.mem.eql(u8, got, q[1])) return r.fail("{s}\n  got  {s}\n  want {s}", .{ q[0], got, q[1] });
        }
    }

    fn text(r: *Run, v: ?u32) ![]const u8 {
        return if (v) |n| std.fmt.allocPrint(r.a, "{d}", .{n}) else "null";
    }

    fn rows(r: *Run, query: []const u8) ![]const u8 {
        return undo.rows(r.f.ga(), r.reader, query) catch |err| return r.fail("{s}: {s}", .{ query, @errorName(err) });
    }

    /// Every transaction is over: what must hold whatever the rule for
    /// overlapping changes is. No value, relationship or node of a change
    /// that was undone is left, every relationship has its ends, the
    /// constraints hold, and the graph can be emptied.
    fn invariants(r: *Run) !void {
        for (r.changes.items) |c| {
            if (!c.undone) continue;
            const q = switch (c.effect) {
                .node_new => |n| try std.fmt.allocPrint(r.a, "MATCH (n:M {{i: {d}}}) RETURN count(n)", .{n.i}),
                .set_x => |n| try std.fmt.allocPrint(r.a, "MATCH (n:M {{x: {d}}}) RETURN count(n)", .{n.v orelse continue}),
                .link_new => |l| try std.fmt.allocPrint(r.a, "MATCH ()-[r:L {{w: {d}}}]->() RETURN count(r)", .{l.w}),
                .set_v => |l| try std.fmt.allocPrint(r.a, "MATCH ()-[r:L {{v: {d}}}]->() RETURN count(r)", .{l.v}),
                else => continue,
            };
            if (!std.mem.eql(u8, try r.rows(q), "0")) return r.fail("an undone change is left: {s}", .{q});
        }
        for ([_][]const u8{
            "MATCH (n) WHERE n.i IS NULL RETURN count(n)",
            "MATCH (a:U), (b:U) WHERE a.i < b.i AND a.u = b.u RETURN count(a)",
        }) |q| if (!std.mem.eql(u8, try r.rows(q), "0")) return r.fail("not 0: {s}", .{q});
        const all = try r.rows("MATCH ()-[r]->() RETURN count(r)");
        const whole = try r.rows("MATCH (a:M)-[r:L]->(b:M) WHERE a.i IS NOT NULL AND b.i IS NOT NULL RETURN count(r)");
        if (!std.mem.eql(u8, all, whole)) return r.fail("{s} relationships, {s} with both ends", .{ all, whole });
        if (try fx.outcome(r.f.ga(), r.reader, "MATCH (n) DETACH DELETE n")) |code| return r.fail("the graph cannot be emptied: {s}", .{code});
        const left = try r.rows("MATCH (n) OPTIONAL MATCH (n)-[r]->() RETURN count(n), count(r)");
        if (!std.mem.eql(u8, left, "0|0")) return r.fail("left after emptying the graph: {s}", .{left});
    }
};

fn envInt(name: [*:0]const u8, default: u64) u64 {
    const v = std.c.getenv(name) orelse return default;
    return std.fmt.parseInt(u64, std.mem.span(v), 0) catch default;
}

fn nowMs() i64 {
    return std.Io.Clock.awake.now(std.Io.Threaded.global_single_threaded.io()).toMilliseconds();
}

/// Rounds for GEODE_TXN_MODEL_SECONDS (40), each from a seed of its own.
pub fn run() !void {
    const only = envInt("GEODE_TXN_MODEL_SEED", 0);
    const deadline = nowMs() + @as(i64, @intCast(envInt("GEODE_TXN_MODEL_SECONDS", 40) * 1000));
    var seed = if (only != 0) only else testing.random_seed | (@as(u64, 1) << 32);
    var rounds: usize = 0;
    var total: [3]usize = .{ 0, 0, 0 };
    var logins: u32 = 0;
    while (rounds == 0 or (only == 0 and nowMs() < deadline)) {
        // The requests' arena goes with the fixture.
        var f: fx.Fixture = undefined;
        try f.init();
        defer f.deinit();
        var log = try undo.UndoLog.install(geode.graph_store.getGlobalAdapter().?.data_dir);
        defer log.uninstall();
        const setup = try f.session("model");
        try fx.expectRuns(f.ga(), setup, "CREATE CONSTRAINT model_u FOR (n:U) REQUIRE n.u IS UNIQUE");
        try fx.expectRuns(f.ga(), setup, "CREATE CONSTRAINT model_i FOR (n:M) REQUIRE n.i IS NOT NULL");
        for (0..10) |_| {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            var prng = std.Random.DefaultPrng.init(seed);
            var r: Run = .{ .f = &f, .log = &log, .a = arena.allocator(), .rng = prng.random(), .logins = &logins };
            round(&r) catch |err| {
                std.debug.print("\nround of GEODE_TXN_MODEL_SEED={d} failed: {s}; its steps:\n", .{ seed, @errorName(err) });
                for (r.steps.items) |s| std.debug.print("  {s}\n", .{s});
                return err;
            };
            total[0] += r.ran;
            total[1] += r.refused;
            total[2] += r.crashes;
            rounds += 1;
            seed += 1;
            if (only != 0 or nowMs() >= deadline) break;
        }
    }
    if (std.c.getenv("GEODE_TXN_MODEL_SECONDS") != null) std.debug.print("model: {d} rounds, {d} statements, {d} refused, {d} crashes\n", .{ rounds, total[0], total[1], total[2] });
    if (only == 0 and strict and rounds > 20) // else there was too little time
        try testing.expect(total[1] > 0 and total[2] > 0);
}

fn round(r: *Run) !void {
    try r.login();
    for (0..r.rng.intRangeAtMost(usize, 10, 60)) |_| {
        try r.act();
        if (strict) try r.compare();
    }
    if (r.rng.boolean()) try r.crash();
    for (&r.sessions) |*s| try r.end(s, r.rng.boolean());
    if (strict) try r.compare();
    try r.invariants();
    if (geode.undo_conflicts.live.openTxns() != 0) return r.fail("a claim is left", .{});
}
