//! Whether the HNSW graph of a vector index answers well enough to be used.
//!
//! The library links a node to its nearest neighbours only and drops the
//! farthest links. Beside a dense group of almost equal vectors a search then
//! fills its beam with the group and misses what lies around it, though every
//! node can be reached. So the graph is judged by searching it: stored vectors
//! are looked up as a query looks them up, and the answers compared with the
//! exact ones. A sample proves nothing about the queries it does not hold.

const std = @import("std");
const hnsw = @import("hnsw_lib");
const VectorIndexWrapper = @import("advanced_types_index.zig").VectorIndexWrapper;

// CANARY: REQ=REQ-AUDIT-I1-GRAPH-RECALL; FEATURE="VectorIndex"; ASPECT=SampledRecall; STATUS=TESTED; TEST=tests/test_audit_vector_overwrite.zig; OWNER=index; UPDATED=2026-12-23

/// The graph is used while each part of the sample finds at least this share,
/// in percent, of its `sample_k` nearest vectors.
pub const min_recall_percent = 95;
pub const sample_k = 10;
/// And while at least this share of each part finds its own vector, or one as
/// near.
pub const min_own_percent = 99;
/// Queries of each part. A part that finds 95% of its own vectors passes, with
/// 3 misses in 300 allowed, with a probability of 0.00016.
pub const own_queries = 300;
/// The first of them are also compared with the exact answer, which takes a
/// pass over the vectors.
pub const recall_queries = 100;
/// The densest places looked at, and how many of a part's queries are vectors
/// of the place itself; the others lie around it.
const places = 3;
const inside_queries = 60;
/// The beams tried, in turn. A wider one than the first only while it looks at
/// no more vectors than there are (up to 32 for each it holds).
pub const beams = [_]u16{ 200, 400, 800, 1600, 3200 };
/// The vectors around a place are taken from this many ranks past its edge,
/// half of them from the first quarter.
const around_ranks = 512;
/// One node in this many is looked at for the densest places, but at least
/// `min_spacing_nodes`.
const spacing_stride = 8;
const min_spacing_nodes = 16 * 1024;
/// Queries compared in one pass over the vectors.
const batch = 16;
/// Distances computed in one hold of the index's locks.
const chunk = 1024;
/// The nodes a graph does not lead to are compared by each query, unless they
/// are more than one in this many, or than `compare_all_max`.
const max_lost_share = 4;

pub const Verdict = struct {
    /// How many nodes the graph had. A query compares the later ones.
    checked: usize = 0,
    /// The positions, ascending, of those its bottom layer does not lead to
    /// from the entry point, unless too many. A query compares them too.
    lost: []u32 = &.{},
    /// How wide a search's beam is.
    beam: u16 = beams[0],
    /// The graph's answers were good enough. Until then every vector is
    /// compared.
    use: bool = false,
    /// A place is dense when its links are shorter than this (`spacing`).
    dense: f32 = 0,
    /// Distances computed, the searches' own not counted.
    compared: u64 = 0,
    /// The lowest recall of a part, and share of own vectors found, in percent,
    /// with `beam`; a beam that fails is given up early.
    worst: f32 = 100,
    worst_own: f32 = 100,
};

/// The median distance to the nodes linked with node `at` at the bottom layer:
/// how far apart the vectors lie there. The caller keeps writers out.
pub fn spacing(w: *const VectorIndexWrapper, nodes: []const hnsw.hnsw.Node, at: usize) f32 {
    var d: [40]f32 = undefined;
    const links = nodes[at].connections[0].items;
    const n = @min(links.len, d.len);
    if (n == 0) return std.math.inf(f32);
    // The dot product is no distance.
    const metric: hnsw.DistanceMetric = if (w.metric == .cosine) .cosine else .euclidean;
    for (d[0..n], links[0..n]) |*x, to| x.* = hnsw.distance.compute(metric, nodes[at].vector, nodes[to].vector);
    std.mem.sortUnstable(f32, d[0..n], {}, std.sort.asc(f32));
    return d[n / 2];
}

/// Test-only: runs before each chunk, with no lock held.
pub var test_before_chunk: ?*const fn (w: *VectorIndexWrapper) void = null;
/// Test-only: told whether each vector looked up is live.
pub var test_on_query: ?*const fn (live: bool) void = null;

const Check = struct {
    w: *VectorIndexWrapper,
    a: std.mem.Allocator,
    stop: *const std.atomic.Value(bool),
    v: *Verdict,

    /// Keep writers out of `chunk` distances' worth of work.
    fn lock(self: *Check) !void {
        if (comptime @import("builtin").is_test) {
            if (test_before_chunk) |hook| hook(self.w);
        }
        if (self.stop.load(.acquire)) return error.Stopped;
        self.w.map_lock.lockSharedUncancelable(io());
        self.w.hnsw_index.?.rw_lock.lockSharedUncancelable(io());
    }
    fn unlock(self: *Check) void {
        self.w.hnsw_index.?.rw_lock.unlockShared(io());
        self.w.map_lock.unlockShared(io());
    }
    fn nodes(self: *Check) []const hnsw.hnsw.Node {
        return self.w.hnsw_index.?.nodes.items[0..self.v.checked];
    }

    /// The nodes the bottom layer does not lead to, for `Verdict.lost`. When
    /// they are too many to compare, the sample tells whether they are missed.
    fn walk(self: *Check) !void {
        const n = self.v.checked;
        const queue = try self.a.alloc(u32, n);
        defer self.a.free(queue);
        var seen = try std.DynamicBitSetUnmanaged.initEmpty(self.a, n);
        defer seen.deinit(self.a);
        var head: usize = 0;
        var tail: usize = 0;
        while (head < tail or head == 0) {
            try self.lock();
            defer self.unlock();
            if (head == 0) {
                const entry = self.w.hnsw_index.?.entry_point.?;
                // Newer than the nodes looked at: any of them will do.
                queue[0] = if (entry < n) entry else 0;
                seen.set(queue[0]);
                tail = 1;
            }
            const until = @min(tail, head + chunk);
            while (head < until) : (head += 1) {
                for (self.nodes()[queue[head]].connections[0].items) |next| {
                    if (next >= n or seen.isSet(next)) continue;
                    seen.set(next);
                    queue[tail] = next;
                    tail += 1;
                }
            }
        }
        if (n - tail > @min(n / max_lost_share, VectorIndexWrapper.compare_all_max)) return;
        const lost = try self.a.alloc(u32, n - tail);
        var it = seen.iterator(.{ .kind = .unset });
        for (lost) |*l| l.* = @intCast(it.next().?);
        self.v.lost = lost;
    }

    const At = struct { d: f32, at: u32 };
    fn nearer(_: void, a: At, b: At) bool {
        return a.d < b.d;
    }

    /// Nodes with their spacing, the densest first.
    fn densest(self: *Check) ![]At {
        const n = self.v.checked;
        const stride = @max(1, @min(spacing_stride, n / min_spacing_nodes));
        const list = try self.a.alloc(At, n / stride);
        errdefer self.a.free(list);
        var i: usize = 0;
        while (i < list.len) {
            try self.lock();
            defer self.unlock();
            const until = @min(list.len, i + chunk / 32);
            // All of them: an older node may link to one newer than the check.
            const all = self.w.hnsw_index.?.nodes.items;
            while (i < until) : (i += 1) list[i] = .{ .at = @intCast(i * stride), .d = spacing(self.w, all, i * stride) };
            self.v.compared += chunk;
        }
        std.mem.sortUnstable(At, list, {}, nearer);
        return list;
    }

    /// Every node with its distance to node `from`, the nearest first. Retired
    /// ones hide others too.
    fn ranked(self: *Check, from: u32, into: []At) ![]At {
        var at: usize = 0;
        while (at < self.v.checked) {
            try self.lock();
            defer self.unlock();
            const all = self.nodes();
            const until = @min(all.len, at + chunk);
            while (at < until) : (at += 1) {
                into[at] = .{ .at = @intCast(at), .d = self.w.distanceTo(all[from].vector, all[at]) };
            }
        }
        self.v.compared += self.v.checked;
        std.mem.sortUnstable(At, into, {}, nearer);
        return into;
    }

    /// The first `max` of `list` that are live, moved to its front.
    fn onlyLive(self: *Check, list: []At, max: usize) ![]At {
        var kept: usize = 0;
        var i: usize = 0;
        while (i < list.len and kept < max) {
            try self.lock();
            defer self.unlock();
            const until = @min(list.len, i + chunk);
            while (i < until and kept < max) : (i += 1) {
                if (!self.w.isLive(self.nodes()[list[i].at].id)) continue;
                std.mem.swap(At, &list[kept], &list[i]);
                kept += 1;
            }
        }
        return list[0..kept];
    }

    const Part = struct {
        queries: [own_queries]u32,
        len: usize,
        /// Of the first `ranked_len`, how far the farthest of the `sample_k`
        /// nearest is.
        kth: [recall_queries]f32 = undefined,
        ranked_len: usize = 0,
        each: usize = 0,
    };

    fn percent(some: usize, of: usize) f32 {
        return 100 * @as(f32, @floatFromInt(some)) / @as(f32, @floatFromInt(@max(1, of)));
    }

    /// The nearest entities to node `q` by the graph, and how far `q` is from
    /// itself, null when it was retired meanwhile. A node keeps its vector.
    fn search(self: *Check, q: u32) !struct { []hnsw.SearchResult, ?f32 } {
        if (self.stop.load(.acquire)) return error.Stopped;
        const query, const own = blk: {
            try self.lock();
            defer self.unlock();
            const node = self.nodes()[q];
            if (comptime @import("builtin").is_test) {
                if (test_on_query) |hook| hook(self.w.isLive(node.id));
            }
            break :blk .{ node.vector, if (self.w.isLive(node.id)) self.w.distanceTo(node.vector, node) else null };
        };
        return .{ try self.w.graphNeighbours(query, sample_k, self.v.*) orelse return error.GraphBroken, own };
    }

    /// Whether the part's queries find their own vectors.
    fn findsOwn(self: *Check, part: *const Part) !bool {
        if (part.len == 0) return true;
        var asked = part.len;
        var missed: usize = 0;
        for (part.queries[0..part.len]) |q| {
            const found, const own = try self.search(q);
            defer self.w.allocator.free(found);
            // The nearest comes first.
            if (own) |d| missed += @intFromBool(found.len == 0 or found[0].distance > d) else asked -= 1;
            if (missed * 100 > part.len * (100 - min_own_percent)) break;
        }
        self.v.worst_own = @min(self.v.worst_own, percent(asked - missed, asked));
        return missed * 100 <= asked * (100 - min_own_percent);
    }

    /// Whether they find enough of the nearest.
    fn findsNearest(self: *Check, part: *Part) !bool {
        if (part.len == 0) return true;
        const len = @min(part.len, recall_queries);
        var missed: usize = 0;
        var at: usize = 0;
        while (at < len) : (at += 1) {
            if (at == part.ranked_len) {
                const until = @min(len, at + batch);
                part.each = try self.exact(part.queries[at..until], part.kth[at..until]);
                part.ranked_len = until;
            }
            const found, _ = try self.search(part.queries[at]);
            defer self.w.allocator.free(found);
            var good: usize = 0;
            for (found) |r| good += @intFromBool(r.distance <= part.kth[at]);
            missed += part.each -| good;
            // Not even a perfect rest would do.
            if (missed * 100 > len * part.each * (100 - min_recall_percent)) break;
        }
        const wanted = len * part.each;
        self.v.worst = @min(self.v.worst, percent(wanted - missed, wanted));
        return missed * 100 <= wanted * (100 - min_recall_percent);
    }

    /// `kth`: how far the farthest of the `sample_k` nearest live nodes is
    /// from each query. Returns how many nearest there are.
    fn exact(self: *Check, queries: []const u32, kth: []f32) !usize {
        var near: [batch][sample_k]f32 = @splat(@splat(std.math.inf(f32)));
        var live: usize = 0;
        var at: usize = 0;
        while (true) {
            try self.lock();
            defer self.unlock();
            const all = self.w.hnsw_index.?.nodes.items;
            const until = @min(all.len, at + @max(1, chunk / queries.len));
            while (at < until) : (at += 1) {
                if (!self.w.isLive(all[at].id)) continue;
                live += 1;
                for (queries, near[0..queries.len]) |q, *n| {
                    const d = self.w.distanceTo(all[q].vector, all[at]);
                    if (d >= n[sample_k - 1]) continue;
                    var i: usize = sample_k - 1;
                    while (i > 0 and n[i - 1] > d) : (i -= 1) n[i] = n[i - 1];
                    n[i] = d;
                }
            }
            if (at == all.len) break;
        }
        self.v.compared += at * queries.len;
        const each = @min(live, sample_k);
        for (kth[0..queries.len], near[0..queries.len]) |*k, n| k.* = if (each == 0) 0 else n[each - 1];
        return each;
    }

    fn run(self: *Check) !void {
        const n = self.v.checked;
        try self.walk();
        // fips-exempt: non-security sampling
        var prng = std.Random.DefaultPrng.init(n);
        const random = prng.random();

        const by_spacing = try self.densest();
        defer self.a.free(by_spacing);
        self.v.dense = by_spacing[by_spacing.len / 2].d / 4;
        const ranks = try self.a.alloc(At, n);
        defer self.a.free(ranks);
        var covered = try std.DynamicBitSetUnmanaged.initEmpty(self.a, n);
        defer covered.deinit(self.a);
        var parts: [places + 1]Part = undefined;
        var count: usize = 0;
        for (by_spacing) |p| {
            if (count == places) break;
            if (covered.isSet(p.at)) continue;
            const near = try self.ranked(p.at, ranks);
            const edge = edgeOf(near);
            for (near[0..edge]) |x| covered.set(x.at);
            const inside = try self.onlyLive(near[0..edge], edge);
            const around = try self.onlyLive(near[edge..], around_ranks);
            const close = around[0 .. around.len / 4];
            const part = &parts[count];
            part.* = .{ .queries = undefined, .len = 0 };
            draw(part, random, close, (own_queries - inside_queries) / 2);
            draw(part, random, around[close.len..], (own_queries - inside_queries) / 2);
            draw(part, random, inside, inside_queries);
            count += 1;
        }
        parts[count] = .{ .queries = undefined, .len = 0 };
        // Densest first: the random part is drawn from all of them.
        const all_live = try self.onlyLive(by_spacing, by_spacing.len);
        if (all_live.len < 4 * sample_k) return error.GraphBroken;
        draw(&parts[count], random, all_live, own_queries);
        count += 1;
        for (parts[0..count]) |*part| random.shuffle(u32, part.queries[0..part.len]);

        for (beams, 0..) |beam, i| {
            if (i > 0 and @as(usize, beam) * 32 > n) break;
            self.v.beam = beam;
            self.v.worst = 100;
            self.v.worst_own = 100;
            // The cheaper question first, of every part.
            for (parts[0..count]) |*part| {
                if (!try self.findsOwn(part)) break;
            } else for (parts[0..count]) |*part| {
                if (!try self.findsNearest(part)) break;
            } else return;
        }
        return error.GraphBroken;
    }

    /// Add up to `count` different ones of `from`, which is reordered.
    fn draw(part: *Part, random: std.Random, from: []At, count: usize) void {
        const n = @min(count, from.len);
        for (0..n) |i| {
            std.mem.swap(At, &from[i], &from[random.intRangeLessThan(usize, i, from.len)]);
            part.queries[part.len] = from[i].at;
            part.len += 1;
        }
    }

    /// How many of `near` belong to the group its first is in: up to where
    /// the distance grows the most from one rank to the next.
    fn edgeOf(near: []const At) usize {
        const least = near[0].d;
        var edge: usize = sample_k;
        var steepest: f32 = 0;
        for (near[sample_k .. near.len / 2 + 1], sample_k..) |x, r| {
            const before = near[r - 1].d - least;
            const step = (x.d - least + std.math.floatMin(f32)) / (before + std.math.floatMin(f32));
            if (step > steepest) {
                steepest = step;
                edge = r;
            }
        }
        return edge;
    }

    fn io() std.Io {
        return std.Io.Threaded.global_single_threaded.io();
    }
};

/// Judge the graph of `w` as it is now. No lock is held for more than `chunk`
/// distances or one search, and `stop` ends it. The caller keeps `w` alive,
/// and frees `lost` with its allocator.
pub fn judge(w: *VectorIndexWrapper, stop: *const std.atomic.Value(bool)) error{ Stopped, OutOfMemory }!Verdict {
    var v: Verdict = .{};
    errdefer w.allocator.free(v.lost);
    var check: Check = .{ .w = w, .a = w.allocator, .stop = stop, .v = &v };
    {
        try check.lock();
        defer check.unlock();
        v.checked = w.hnsw_index.?.nodes.items.len;
    }
    check.run() catch |err| switch (err) {
        error.GraphBroken => return v,
        error.Stopped, error.OutOfMemory => |e| return e,
        // The search was refused or failed: the graph is not used.
        else => return v,
    };
    v.use = true;
    return v;
}
