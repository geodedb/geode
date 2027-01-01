//! GAP-0959: before-images kept for running node scans.
//!
//! A long node scan (`server/node_scan_stream.zig`) releases the graph and
//! shard locks between batches and pages, so that writers go on. To still
//! read one version of the data it registers a `Snapshot` with its graph's
//! `Registry`; the storage adapter copies a node (an `Image`) before a change
//! to it, and the scan reads that copy instead of the changed node.
//!
//! Scans share the images: `Registry.epoch` counts them, a scan notes it as
//! its `start`, and an image serves every scan that began before it, but not
//! before the node's previous image, and has the node still to serve. So a write copies a node once at most,
//! however many scans run, and not at all when none began since the node's
//! last image. The last scan to need an image frees it.
//!
//! Memory is bounded: a snapshot keeps images only of nodes its scan has yet
//! to serve, up to `perScanLimit()` bytes, and all snapshots of the process
//! together keep up to `global_factor` times that, a shared image counted
//! once. A scan that needs more than its own bound fails
//! (`ReadSnapshotTooOld`). When all together pass theirs, the user with the
//! largest share pays, an idle cursor before a running scan and the largest
//! first (`makeRoom`), so nobody's idle cursors end another's scan. The share
//! of an image is its size divided by the scans that need it, at most twice
//! as many as do now (`Registry.reshare`). A cursor nobody has fetched from
//! for `idleLimitNs()` ends too (`ReadCursorExpired`), and so does the one
//! that waited longest when a user or a graph has too many (`limitCursors`),
//! since the first change of a node looks at each of them. A scan never waits
//! for a writer to finish and never makes one wait.
//!
//! Locks: `Registry.lock` guards a graph's snapshots and images, for moments
//! only: a writer reads the node without it. `g_live_lock`, over the list of
//! all snapshots, comes before it. No other lock is acquired while either is
//! held.

// CANARY: REQ=REQ-GAP-0959-SCAN-SNAPSHOT; FEATURE="NodeScanStream"; ASPECT=BeforeImages; STATUS=TESTED; TEST=tests/test_audit_read_snapshot.zig; OWNER=storage; UPDATED=2026-12-22
// CANARY: REQ=REQ-GAP-0959-SHARED-IMAGES; FEATURE="NodeScanStream"; ASPECT=OneCopyPerChange; STATUS=TESTED; TEST=tests/test_audit_scan_images.zig; OWNER=storage; UPDATED=2026-12-23

const std = @import("std");
const builtin = @import("builtin");
const gs = @import("graph_storage");

const Allocator = std.mem.Allocator;

pub const Error = error{ ReadSnapshotTooOld, ReadSnapshotLost, ReadCursorExpired };

const default_scan_limit: usize = 64 * 1024 * 1024;
const global_factor: usize = 4;
const default_idle_seconds: i64 = 60;
const default_user_cursors: usize = 256;
const default_graph_cursors: usize = 1024;

var g_scan_limit: std.atomic.Value(usize) = .init(0);
var g_total_bytes: std.atomic.Value(usize) = .init(0);
var g_idle_limit_ns: std.atomic.Value(i64) = .init(0);
var g_user_cursors: std.atomic.Value(usize) = .init(0);
var g_graph_cursors: std.atomic.Value(usize) = .init(0);

/// Every snapshot of the process, so that one graph's writer can end a
/// cursor on another's.
var g_live_lock: std.Io.Mutex = .init;
var g_live: std.DoublyLinkedList = .{};

fn lockIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Bytes of images one scan may keep: `GEODE_SCAN_SNAPSHOT_MAX_BYTES`, read
/// once.
fn perScanLimit() usize {
    return setting(&g_scan_limit, "GEODE_SCAN_SNAPSHOT_MAX_BYTES", default_scan_limit);
}

fn setting(cached: *std.atomic.Value(usize), name: [*:0]const u8, default: usize) usize {
    const known = cached.load(.monotonic);
    if (known != 0) return known;
    var limit = default;
    if (std.c.getenv(name)) |raw| {
        // error-policy: A — the server refuses such a value at its start; the default holds elsewhere.
        const parsed = std.fmt.parseInt(usize, std.mem.span(raw), 10) catch 0;
        if (parsed > 0) limit = parsed;
    }
    cached.store(limit, .monotonic);
    return limit;
}

/// How long a cursor may wait for its next page:
/// `GEODE_SCAN_CURSOR_IDLE_SECONDS`, read once.
fn idleLimitNs() i64 {
    const known = g_idle_limit_ns.load(.monotonic);
    if (known != 0) return known;
    var seconds = default_idle_seconds;
    if (std.c.getenv("GEODE_SCAN_CURSOR_IDLE_SECONDS")) |raw| {
        // error-policy: A — as in `setting`.
        const parsed = std.fmt.parseInt(i64, std.mem.span(raw), 10) catch 0;
        if (parsed > 0) seconds = parsed;
    }
    const limit = seconds *| std.time.ns_per_s;
    g_idle_limit_ns.store(limit, .monotonic);
    return limit;
}

/// Test seam: the idle limit, or 0 to read the environment again.
pub fn setIdleLimitForTest(limit_ns: i64) void {
    g_idle_limit_ns.store(limit_ns, .monotonic);
}

fn nowNs() i64 {
    return @intCast(std.Io.Clock.awake.now(lockIo()).nanoseconds);
}

/// All snapshots together keep more than they may: end some until they do
/// not. The caller holds no registry's lock.
fn makeRoom() void {
    const limit = perScanLimit() *| global_factor;
    if (g_total_bytes.load(.monotonic) <= limit) return;
    g_live_lock.lockUncancelable(lockIo());
    defer g_live_lock.unlock(lockIo());
    while (g_total_bytes.load(.monotonic) > limit) {
        const victim = pickVictim() orelse return;
        victim.fail(.too_large);
    }
}

/// Of the user with the largest share: the largest idle snapshot, or else the
/// largest.
fn pickVictim() ?*Snapshot {
    var heaviest: ?*Snapshot = null;
    var node = g_live.first;
    while (node) |n| : (node = n.next) {
        const s: *Snapshot = @fieldParentPtr("live_node", n);
        s.owner_bytes = 0;
        // The first snapshot of each user holds the user's sum.
        var first = g_live.first;
        while (first) |f| : (first = f.next) {
            const of: *Snapshot = @fieldParentPtr("live_node", f);
            if (of.owner != s.owner) continue;
            of.owner_bytes += s.share.load(.monotonic);
            if (heaviest == null or of.owner_bytes > heaviest.?.owner_bytes) heaviest = of;
            break;
        }
    }
    const owner = (heaviest orelse return null).owner;
    var victim: ?*Snapshot = null;
    node = g_live.first;
    while (node) |n| : (node = n.next) {
        const s: *Snapshot = @fieldParentPtr("live_node", n);
        const bytes = s.share.load(.monotonic);
        if (s.owner != owner or bytes == 0) continue;
        const best = victim orelse {
            victim = s;
            continue;
        };
        const idle = s.idle_since_ns.load(.monotonic) != 0;
        const best_idle = best.idle_since_ns.load(.monotonic) != 0;
        if (if (idle == best_idle) bytes > best.share.load(.monotonic) else idle) victim = s;
    }
    return victim;
}

/// Test seam: the cursor limits, or 0 to read the environment again.
pub fn setCursorLimitsForTest(per_user: usize, per_graph: usize) void {
    g_user_cursors.store(per_user, .monotonic);
    g_graph_cursors.store(per_graph, .monotonic);
}

// CANARY: REQ=REQ-GAP-0959-CURSOR-LIMITS; FEATURE="NodeScanStream"; ASPECT=OpenCursors; STATUS=TESTED; TEST=tests/test_audit_read_holds.zig; OWNER=storage; UPDATED=2026-12-22
/// `cursor` has just begun to wait for a fetch. When its user now has more
/// than `GEODE_SCAN_CURSORS_PER_USER` waiting, end the user's oldest; when its
/// graph has more than `GEODE_SCAN_CURSORS_PER_GRAPH`, the oldest there of
/// the user who has the most there. Running scans do not count.
fn limitCursors(cursor: *const Snapshot) void {
    const per_user = setting(&g_user_cursors, "GEODE_SCAN_CURSORS_PER_USER", default_user_cursors);
    const per_graph = setting(&g_graph_cursors, "GEODE_SCAN_CURSORS_PER_GRAPH", default_graph_cursors);
    const of_user = &cursor.of_user.waiting;
    const on_graph = &cursor.registry.waiting;
    // Under the limits, as nearly always, no list is walked and no lock taken.
    if (of_user.load(.seq_cst) <= per_user and on_graph.load(.seq_cst) <= per_graph) return;
    g_live_lock.lockUncancelable(lockIo());
    defer g_live_lock.unlock(lockIo());
    if (of_user.load(.seq_cst) > per_user) endOldest(cursor.of_user, null);
    if (on_graph.load(.seq_cst) > per_graph) endOldest(null, cursor.registry);
}

/// End the cursor of `user`, or else on `registry` of the user with the most
/// there, that has waited longest. One walk of the list.
fn endOldest(user: ?*const Waiting, registry: ?*const Registry) void {
    var victim: ?*Snapshot = null;
    var most: usize = 0;
    var node = g_live.first;
    while (node) |n| : (node = n.next) {
        if (comptime builtin.is_test) test_visits += 1;
        const s: *Snapshot = @fieldParentPtr("live_node", n);
        if (!s.isWaiting()) continue;
        if (user) |u| if (s.of_user != u) continue;
        if (registry) |r| if (s.registry != r) continue;
        const has = if (user == null) s.of_user_here.waiting.load(.seq_cst) else 0;
        const oldest = victim orelse {
            victim = s;
            most = has;
            continue;
        };
        const older = s.idle_since_ns.load(.monotonic) < oldest.idle_since_ns.load(.monotonic);
        if (has > most or (has == most and older)) {
            victim = s;
            most = has;
        }
    }
    if (victim) |s| s.fail(.expired);
}

/// Test builds only: the snapshots `endOldest` looked at.
pub var test_visits: usize = 0;

/// The cursors of one user, on all graphs or on one, that wait for a fetch.
/// Shared by the user's snapshots; `refs` changes under `g_live_lock`.
const Waiting = struct {
    refs: usize = 1,
    waiting: std.atomic.Value(usize) = .init(0),

    /// The count of `owner`'s live snapshots, on `registry` when given.
    fn of(owner: u64, registry: ?*const Registry) !*Waiting {
        var node = g_live.first;
        while (node) |n| : (node = n.next) {
            const s: *Snapshot = @fieldParentPtr("live_node", n);
            if (s.owner != owner) continue;
            if (registry) |r| if (s.registry != r) continue;
            const known = if (registry == null) s.of_user else s.of_user_here;
            known.refs += 1;
            return known;
        }
        const new = try std.heap.smp_allocator.create(Waiting);
        new.* = .{};
        return new;
    }

    fn unref(self: *Waiting) void {
        self.refs -= 1;
        if (self.refs == 0) std.heap.smp_allocator.destroy(self);
    }
};

fn expireIdle() void {
    g_live_lock.lockUncancelable(lockIo());
    defer g_live_lock.unlock(lockIo());
    const now = nowNs();
    var node = g_live.first;
    while (node) |n| : (node = n.next) {
        const s: *Snapshot = @fieldParentPtr("live_node", n);
        if (s.idleTooLong(now)) s.fail(.expired);
    }
}

/// Bytes all running scans keep now.
pub fn totalBytes() usize {
    return g_total_bytes.load(.monotonic);
}

/// Test seam: the per-scan limit, or 0 to read the environment again.
pub fn setPerScanLimitForTest(limit: usize) void {
    g_scan_limit.store(limit, .monotonic);
}

/// A node as the engine has it now, on an arena of the capture.
pub const NodeState = struct {
    /// False: there is no such node (it is being created).
    present: bool = false,
    public_id: ?u64 = null,
    labels: []const []const u8 = &.{},
    props: std.StringHashMapUnmanaged(gs.PropertyValue) = .empty,
};

/// A node as it was before a change, in one allocation of just the size it
/// needs: this, the properties, the labels, their text. (An arena for each
/// took 2 KB for a node of two integers.)
pub const Image = struct {
    present: bool,
    has_public_id: bool,
    public_id: u64,
    prop_count: u32,
    label_count: u32,
    size: usize,

    // Under `Registry.lock`, all of these.
    slot: u64 = 0,
    /// `Registry.epoch` with it.
    epoch: u64 = 0,
    /// The scans that need it, and whether one is reading it.
    refs: u32 = 0,
    pins: u32 = 0,
    /// Each scan is charged for one part in so many.
    sharers: u32 = 0,
    /// The node's previous image, while a scan needs one.
    older: ?*Image = null,

    pub const Property = struct { key: []const u8, value: gs.PropertyValue };

    comptime {
        // It is there once for each changed node.
        std.debug.assert(@sizeOf(Image) <= 64);
    }

    const alignment: std.mem.Alignment = .max(.of(Image), .of(Property));

    const props_at = std.mem.alignForward(usize, @sizeOf(Image), @alignOf(Property));

    fn labelsAt(prop_count: usize) usize {
        return std.mem.alignForward(usize, props_at + prop_count * @sizeOf(Property), @alignOf([]const u8));
    }

    pub fn publicId(self: *const Image) ?u64 {
        return if (self.has_public_id) self.public_id else null;
    }

    pub fn props(self: *const Image) []const Property {
        const block: [*]const u8 = @ptrCast(self);
        return @as([*]const Property, @ptrCast(@alignCast(block + props_at)))[0..self.prop_count];
    }

    pub fn labels(self: *const Image) []const []const u8 {
        const block: [*]const u8 = @ptrCast(self);
        return @as([*]const []const u8, @ptrCast(@alignCast(block + labelsAt(self.prop_count))))[0..self.label_count];
    }

    pub fn get(self: *const Image, key: []const u8) ?gs.PropertyValue {
        for (self.props()) |p| {
            if (std.mem.eql(u8, p.key, key)) return p.value;
        }
        return null;
    }

    fn create(allocator: Allocator, node: *const NodeState) !*Image {
        const labels_at = labelsAt(node.props.count());
        const text_at = labels_at + node.labels.len * @sizeOf([]const u8);
        var size = text_at;
        for (node.labels) |l| size += l.len;
        var it = node.props.iterator();
        while (it.next()) |e| size += e.key_ptr.len + textOf(e.value_ptr.*).len;

        const block = try allocator.alignedAlloc(u8, alignment, size);
        const image: *Image = @ptrCast(block.ptr);
        const own_props = @as([*]Property, @ptrCast(@alignCast(block.ptr + props_at)))[0..node.props.count()];
        const own_labels = @as([*][]const u8, @ptrCast(@alignCast(block.ptr + labels_at)))[0..node.labels.len];
        var text: Text = .{ .free = block[text_at..] };
        for (own_labels, node.labels) |*to, l| to.* = text.keep(l);
        it = node.props.iterator();
        for (own_props) |*to| {
            const e = it.next().?;
            to.* = .{ .key = text.keep(e.key_ptr.*), .value = switch (e.value_ptr.*) {
                .string => |s| .{ .string = text.keep(s) },
                .ext => |x| .{ .ext = .{ .type_tag = x.type_tag, .data = text.keep(x.data) } },
                else => |v| v,
            } };
        }
        image.* = .{ .present = node.present, .has_public_id = node.public_id != null, .public_id = node.public_id orelse 0, .prop_count = @intCast(own_props.len), .label_count = @intCast(own_labels.len), .size = size };
        return image;
    }

    const Text = struct {
        free: []u8,

        fn keep(self: *Text, text: []const u8) []const u8 {
            const out = self.free[0..text.len];
            @memcpy(out, text);
            self.free = self.free[text.len..];
            return out;
        }
    };

    fn textOf(value: gs.PropertyValue) []const u8 {
        return switch (value) {
            .string => |s| s,
            .ext => |x| x.data,
            else => "",
        };
    }

    fn destroy(self: *Image, allocator: Allocator) void {
        const block: [*]align(alignment.toByteUnits()) u8 = @ptrCast(@alignCast(self));
        allocator.free(block[0..self.size]);
    }

    /// With its entry in `Registry.newest`.
    fn cost(self: *const Image) usize {
        return self.size + 32;
    }

    fn share(self: *const Image) usize {
        return std.math.divCeil(usize, self.cost(), self.sharers) catch unreachable;
    }
};

const State = enum(u8) { live, too_large, lost, expired };

pub const Snapshot = struct {
    allocator: Allocator,
    registry: *Registry,
    /// `Registry.epoch` when it began.
    start: u64,
    state: std.atomic.Value(State) = .init(.live),
    /// Set with the first image: until then a reader takes no lock.
    touched: std.atomic.Value(bool) = .init(false),
    /// How many images it needs.
    held: usize = 0,
    /// The image `lockImage` returned.
    pinned: ?*Image = null,
    /// The images it needs in full, and `pending`. This and `share`, its part
    /// of them, change under `Registry.lock`.
    bytes: std.atomic.Value(usize) = .init(0),
    share: std.atomic.Value(usize) = .init(0),
    /// Whose scan it is (a hash of the user name; 0: nobody's).
    owner: u64,
    /// Since when its cursor waits for the next fetch; 0 while the scan runs.
    idle_since_ns: std.atomic.Value(i64) = .init(0),
    /// How many of the user's cursors wait, everywhere and on this graph; with
    /// `registry.waiting`, this one is in them while `counted`.
    of_user: *Waiting,
    of_user_here: *Waiting,
    counted: std.atomic.Value(bool) = .init(false),
    /// In `g_live`; with `owner_bytes`, under `g_live_lock`.
    live_node: std.DoublyLinkedList.Node = .{},
    owner_bytes: usize = 0,
    /// Until the scan has its slots, every changed node is kept.
    collecting: bool = true,
    pending: Pending = .none,

    /// The slots the scan has yet to serve.
    const Pending = union(enum) {
        none,
        sparse: std.AutoHashMapUnmanaged(u64, void),
        dense: std.DynamicBitSetUnmanaged,

        fn init(allocator: Allocator, slots: []const u64) !Pending {
            var max: u64 = 0;
            for (slots) |s| max = @max(max, s);
            // One bit per slot id while that is no more than the slot list.
            if (max / 64 <= slots.len) {
                var bits = try std.DynamicBitSetUnmanaged.initEmpty(allocator, @intCast(max + 1));
                for (slots) |s| bits.set(@intCast(s));
                return .{ .dense = bits };
            }
            var map: std.AutoHashMapUnmanaged(u64, void) = .empty;
            errdefer map.deinit(allocator);
            try map.ensureTotalCapacity(allocator, @intCast(slots.len));
            for (slots) |s| map.putAssumeCapacity(s, {});
            return .{ .sparse = map };
        }

        fn cost(self: *const Pending) usize {
            return switch (self.*) {
                .none => 0,
                .sparse => |*m| m.capacity() * (@sizeOf(u64) + 1),
                .dense => |*b| b.capacity() / 8,
            };
        }

        fn contains(self: *const Pending, slot: u64) bool {
            return switch (self.*) {
                .none => false,
                .sparse => |*m| m.contains(slot),
                .dense => |*b| slot < b.capacity() and b.isSet(@intCast(slot)),
            };
        }

        fn remove(self: *Pending, slot: u64) void {
            switch (self.*) {
                .none => {},
                .sparse => |*m| _ = m.remove(slot),
                .dense => |*b| if (slot < b.capacity()) b.unset(@intCast(slot)),
            }
        }

        fn deinit(self: *Pending, allocator: Allocator) void {
            switch (self.*) {
                .none => {},
                .sparse => |*m| m.deinit(allocator),
                .dense => |*b| b.deinit(allocator),
            }
            self.* = .none;
        }
    };

    /// Unregister and free.
    pub fn end(self: *Snapshot) void {
        const registry = self.registry;
        {
            g_live_lock.lockUncancelable(lockIo());
            defer g_live_lock.unlock(lockIo());
            g_live.remove(&self.live_node);
        }
        registry.unregister(self);
        self.uncount();
        {
            g_live_lock.lockUncancelable(lockIo());
            defer g_live_lock.unlock(lockIo());
            self.of_user.unref();
            self.of_user_here.unref();
        }
        self.allocator.destroy(self);
        registry.unref();
    }

    /// Fails once the snapshot can no longer answer for every node.
    pub fn check(self: *const Snapshot) Error!void {
        return switch (self.state.load(.seq_cst)) {
            .live => {},
            .too_large => error.ReadSnapshotTooOld,
            .lost => error.ReadSnapshotLost,
            .expired => error.ReadCursorExpired,
        };
    }

    /// The scan waits for its next page to be fetched.
    pub fn pause(self: *Snapshot) void {
        self.idle_since_ns.store(@max(nowNs(), 1), .monotonic);
        if (!self.counted.load(.seq_cst)) {
            for (self.counts()) |c| _ = c.fetchAdd(1, .seq_cst);
            self.counted.store(true, .seq_cst);
            // One that failed meanwhile saw nothing to take back.
            if (self.state.load(.seq_cst) != .live) self.uncount();
        }
        limitCursors(self);
    }

    fn counts(self: *const Snapshot) [3]*std.atomic.Value(usize) {
        return .{ &self.of_user.waiting, &self.of_user_here.waiting, &self.registry.waiting };
    }

    /// It waits no longer: it goes on, failed or ends.
    fn uncount(self: *Snapshot) void {
        if (!self.counted.swap(false, .seq_cst)) return;
        for (self.counts()) |c| _ = c.fetchSub(1, .seq_cst);
    }

    fn isWaiting(self: *const Snapshot) bool {
        return self.idle_since_ns.load(.monotonic) != 0 and self.state.load(.seq_cst) == .live;
    }

    /// The next page is fetched: fails when that took too long.
    pub fn unpause(self: *Snapshot) Error!void {
        if (self.idleTooLong(nowNs())) self.fail(.expired);
        self.idle_since_ns.store(0, .monotonic);
        self.uncount();
        try self.check();
    }

    fn idleTooLong(self: *const Snapshot, now: i64) bool {
        const since = self.idle_since_ns.load(.monotonic);
        return since != 0 and now - since > idleLimitNs();
    }

    /// The image of `slot`, or null when the node is unchanged. Call it AFTER
    /// the engine read it may replace: a write is captured before it starts,
    /// so a read that saw any of it finds the image here. An image stays
    /// until `unlockImage`, also when the snapshot fails meanwhile.
    pub fn lockImage(self: *Snapshot, slot: u64) Error!?*const Image {
        if (!self.touched.load(.seq_cst)) {
            try self.check();
            return null;
        }
        self.registry.lock.lockUncancelable(lockIo());
        defer self.registry.lock.unlock(lockIo());
        try self.check();
        const image = self.find(slot) orelse return null;
        std.debug.assert(self.pinned == null);
        image.pins += 1;
        self.pinned = image;
        return image;
    }

    pub fn unlockImage(self: *Snapshot) void {
        const registry = self.registry;
        registry.lock.lockUncancelable(lockIo());
        defer registry.lock.unlock(lockIo());
        const image = self.pinned.?;
        self.pinned = null;
        image.pins -= 1;
        registry.freeUnused(image);
    }

    pub fn isTouched(self: *const Snapshot) bool {
        return self.touched.load(.seq_cst);
    }

    /// How many images it needs now.
    pub fn imageCount(self: *Snapshot) usize {
        self.registry.lock.lockUncancelable(lockIo());
        defer self.registry.lock.unlock(lockIo());
        return self.held;
    }

    /// The slots kept so far whose node the snapshot has.
    pub fn changedSlots(self: *Snapshot, allocator: Allocator) ![]u64 {
        self.registry.lock.lockUncancelable(lockIo());
        defer self.registry.lock.unlock(lockIo());
        var out = std.ArrayList(u64).empty;
        errdefer out.deinit(allocator);
        var images = self.needed();
        while (images.next()) |image| {
            if (image.present) try out.append(allocator, image.slot);
        }
        return out.toOwnedSlice(allocator);
    }

    /// The scan will read `slots` and nothing else: from now on only these
    /// are kept, and images of other nodes go.
    pub fn finishCollecting(self: *Snapshot, slots: []const u64) !void {
        var pending = try Pending.init(self.allocator, slots);
        defer makeRoom();
        self.registry.lock.lockUncancelable(lockIo());
        defer self.registry.lock.unlock(lockIo());
        if (self.state.load(.monotonic) != .live) return pending.deinit(self.allocator);
        var images = self.needed();
        while (images.next()) |image| {
            if (!pending.contains(image.slot)) self.drop(image);
        }
        self.pending = pending;
        self.collecting = false;
        const cost = pending.cost();
        self.charge(cost, cost);
        _ = g_total_bytes.fetchAdd(cost, .monotonic);
        if (self.bytes.load(.monotonic) > perScanLimit()) self.failLocked(.too_large);
    }

    /// The scan is done with these slots. After `finishCollecting`.
    pub fn release(self: *Snapshot, slots: []const u64) void {
        self.registry.lock.lockUncancelable(lockIo());
        defer self.registry.lock.unlock(lockIo());
        std.debug.assert(!self.collecting);
        for (slots) |slot| {
            if (self.find(slot)) |image| self.drop(image);
            self.pending.remove(slot);
        }
    }

    // What follows is called under `Registry.lock`.

    fn serves(self: *const Snapshot, slot: u64) bool {
        return self.collecting or self.pending.contains(slot);
    }

    fn needs(self: *const Snapshot, image: *const Image) bool {
        if (self.start >= image.epoch or !self.serves(image.slot)) return false;
        // The scans that needed one freed since no longer serve the node.
        return if (image.older) |older| older.epoch <= self.start else true;
    }

    fn find(self: *const Snapshot, slot: u64) ?*Image {
        var next = self.registry.newest.get(slot);
        while (next) |image| : (next = image.older) {
            if (self.needs(image)) return image;
        }
        return null;
    }

    /// The images it needs, which may be dropped on the way.
    fn needed(self: *const Snapshot) Needed {
        return .{ .snapshot = self, .left = self.registry.newest.count() };
    }

    const Needed = struct {
        snapshot: *const Snapshot,
        left: usize,

        /// From the last slot to the first: a drop moves the last one into
        /// the place of a slot that has no image any more.
        fn next(self: *Needed) ?*Image {
            while (self.left > 0 and self.snapshot.held > 0) {
                self.left -= 1;
                if (self.snapshot.find(self.snapshot.registry.newest.keys()[self.left])) |image| return image;
            }
            return null;
        }
    };

    fn take(self: *Snapshot, image: *const Image) void {
        self.held += 1;
        self.charge(image.cost(), image.share());
        self.touched.store(true, .seq_cst);
    }

    fn drop(self: *Snapshot, image: *Image) void {
        self.held -= 1;
        _ = self.bytes.fetchSub(image.cost(), .monotonic);
        _ = self.share.fetchSub(image.share(), .monotonic);
        image.refs -= 1;
        if (image.refs == 0) return self.registry.forget(image);
        if (image.refs <= image.sharers / 2) self.registry.reshare(image, self);
    }

    fn dropAll(self: *Snapshot) void {
        var images = self.needed();
        while (images.next()) |image| self.drop(image);
        std.debug.assert(self.held == 0);
        _ = g_total_bytes.fetchSub(self.pending.cost(), .monotonic);
        self.pending.deinit(self.allocator);
        self.collecting = false;
        self.bytes.store(0, .monotonic);
        self.share.store(0, .monotonic);
    }

    fn charge(self: *Snapshot, bytes: usize, share: usize) void {
        _ = self.bytes.fetchAdd(bytes, .monotonic);
        _ = self.share.fetchAdd(share, .monotonic);
    }

    fn failLocked(self: *Snapshot, state: State) void {
        if (self.state.load(.monotonic) != .live) return;
        self.state.store(state, .seq_cst);
        self.uncount();
        self.dropAll();
    }

    // Without it.
    fn fail(self: *Snapshot, state: State) void {
        self.registry.lock.lockUncancelable(lockIo());
        defer self.registry.lock.unlock(lockIo());
        self.failLocked(state);
    }
};

/// The running scans of one graph and their images. Shared by the graph and
/// its snapshots, so a snapshot outlives a graph dropped under it (and
/// answers `ReadSnapshotLost`).
pub const Registry = struct {
    allocator: Allocator,
    refs: std.atomic.Value(u32) = .init(1),
    active: std.atomic.Value(u32) = .init(0),
    /// Its cursors that wait for a fetch.
    waiting: std.atomic.Value(usize) = .init(0),
    lock: std.Io.Mutex = .init,
    /// By `start`.
    snapshots: std.ArrayList(*Snapshot) = .empty,
    /// How many images were made.
    epoch: u64 = 0,
    /// The newest image of each slot that has one. An array hash map: it lives
    /// as long as the graph, and the other kind gets slower with each removal.
    newest: std.AutoArrayHashMapUnmanaged(u64, *Image) = .empty,

    pub fn create(allocator: Allocator) !*Registry {
        const self = try allocator.create(Registry);
        self.* = .{ .allocator = allocator };
        return self;
    }

    pub fn ref(self: *Registry) *Registry {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn unref(self: *Registry) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        std.debug.assert(self.newest.count() == 0);
        self.newest.deinit(self.allocator);
        self.snapshots.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Register a new snapshot. The caller holds off every writer of the
    /// graph while it does (`StorageAdapter.beginScanSnapshot`).
    pub fn begin(self: *Registry, owner: u64) !*Snapshot {
        expireIdle();
        const snapshot = try self.allocator.create(Snapshot);
        errdefer self.allocator.destroy(snapshot);
        g_live_lock.lockUncancelable(lockIo());
        defer g_live_lock.unlock(lockIo());
        const of_user = try Waiting.of(owner, null);
        errdefer of_user.unref();
        const of_user_here = try Waiting.of(owner, self);
        errdefer of_user_here.unref();
        {
            self.lock.lockUncancelable(lockIo());
            defer self.lock.unlock(lockIo());
            snapshot.* = .{ .allocator = self.allocator, .registry = self, .owner = owner, .start = self.epoch, .of_user = of_user, .of_user_here = of_user_here };
            try self.snapshots.append(self.allocator, snapshot);
            _ = self.refs.fetchAdd(1, .monotonic);
            _ = self.active.fetchAdd(1, .seq_cst);
        }
        g_live.append(&snapshot.live_node);
        return snapshot;
    }

    fn unregister(self: *Registry, snapshot: *Snapshot) void {
        self.lock.lockUncancelable(lockIo());
        defer self.lock.unlock(lockIo());
        const at = std.mem.indexOfScalar(*Snapshot, self.snapshots.items, snapshot).?;
        _ = self.snapshots.orderedRemove(at);
        _ = self.active.fetchSub(1, .seq_cst);
        snapshot.dropAll();
        if (self.snapshots.items.len == 0) self.newest.clearAndFree(self.allocator);
    }

    /// No scan is running: a writer has nothing to keep.
    pub inline fn idle(self: *const Registry) bool {
        return self.active.load(.seq_cst) == 0;
    }

    /// Keep node `slot` for the scans that may still read it. Called before
    /// each change of the node, by one writer at a time.
    /// `source.read(slot, node, arena)` fills in the node as it is now. It
    /// cannot fail the write: the scans whose image cannot be made fail
    /// instead.
    pub fn capture(self: *Registry, slot: u64, source: anytype) void {
        {
            self.lock.lockUncancelable(lockIo());
            defer self.lock.unlock(lockIo());
            var scans = self.wanting(slot);
            if (scans.next() == null) return;
        }
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var node: NodeState = .{};
        source.read(slot, &node, arena.allocator()) catch |err|
            return self.failWanting(slot, if (err == error.OutOfMemory) .too_large else .lost);
        const image = Image.create(self.allocator, &node) catch return self.failWanting(slot, .too_large);
        defer makeRoom();
        self.lock.lockUncancelable(lockIo());
        defer self.lock.unlock(lockIo());
        self.add(slot, image);
    }

    fn failWanting(self: *Registry, slot: u64, state: State) void {
        self.lock.lockUncancelable(lockIo());
        defer self.lock.unlock(lockIo());
        var scans = self.wanting(slot);
        while (scans.next()) |snapshot| snapshot.failLocked(state);
    }

    /// The graph's stored state was replaced, dropped or rolled back in a way
    /// no image covers.
    pub fn loseAll(self: *Registry) void {
        if (self.idle()) return;
        self.lock.lockUncancelable(lockIo());
        defer self.lock.unlock(lockIo());
        for (self.snapshots.items) |snapshot| snapshot.failLocked(.lost);
    }

    // What follows is called under `lock`.

    /// The scans that need node `slot` as it is now: those that began since
    /// its newest image and have it still to serve. Ends idle ones it meets.
    fn wanting(self: *Registry, slot: u64) Wanting {
        return .{ .registry = self, .slot = slot, .after = if (self.newest.get(slot)) |image| image.epoch else 0, .left = self.snapshots.items.len, .now = nowNs() };
    }

    const Wanting = struct {
        registry: *Registry,
        slot: u64,
        after: u64,
        left: usize,
        now: i64,

        fn next(self: *Wanting) ?*Snapshot {
            while (self.left > 0) {
                const snapshot = self.registry.snapshots.items[self.left - 1];
                if (snapshot.start < self.after) return null;
                self.left -= 1;
                if (snapshot.idleTooLong(self.now)) snapshot.failLocked(.expired);
                if (snapshot.state.load(.monotonic) == .live and snapshot.serves(self.slot)) return snapshot;
            }
            return null;
        }
    };

    /// Takes `image`.
    fn add(self: *Registry, slot: u64, image: *Image) void {
        const cost = image.cost();
        // error-policy: A — the scans that need the image fail for it.
        const room = if (self.newest.ensureUnusedCapacity(self.allocator, 1)) |_| true else |_| false;
        var scans = self.wanting(slot);
        while (scans.next()) |snapshot| {
            if (room and snapshot.bytes.load(.monotonic) + cost <= perScanLimit()) {
                image.refs += 1;
            } else snapshot.failLocked(.too_large);
        }
        if (image.refs == 0) return image.destroy(self.allocator);
        self.epoch += 1;
        image.slot = slot;
        image.epoch = self.epoch;
        image.sharers = image.refs;
        image.older = self.newest.get(slot);
        self.newest.putAssumeCapacity(slot, image);
        _ = g_total_bytes.fetchAdd(cost, .monotonic);
        var takers: u32 = 0;
        for (self.snapshots.items) |snapshot| {
            if (snapshot.state.load(.monotonic) != .live or !snapshot.needs(image)) continue;
            snapshot.take(image);
            takers += 1;
        }
        std.debug.assert(takers == image.refs);
    }

    /// No scan needs `image` any more.
    fn forget(self: *Registry, image: *Image) void {
        const newest = self.newest.getPtr(image.slot).?;
        if (newest.* == image) {
            if (image.older) |older| newest.* = older else _ = self.newest.swapRemove(image.slot);
        } else {
            var newer = newest.*;
            while (newer.older.? != image) newer = newer.older.?;
            newer.older = image.older;
        }
        self.freeUnused(image);
    }

    fn freeUnused(self: *Registry, image: *Image) void {
        if (image.refs > 0 or image.pins > 0) return;
        _ = g_total_bytes.fetchSub(image.cost(), .monotonic);
        image.destroy(self.allocator);
    }

    /// Half of the scans that shared `image` are done with it, `leaving` the
    /// last: the others take over their part. So a scan's share is at least
    /// half of what it would be exactly, and each image is gone through a few
    /// times only.
    fn reshare(self: *Registry, image: *Image, leaving: *const Snapshot) void {
        const before = image.share();
        image.sharers = image.refs;
        for (self.snapshots.items) |snapshot| {
            if (snapshot == leaving or !snapshot.needs(image)) continue;
            _ = snapshot.share.fetchAdd(image.share() - before, .monotonic);
        }
    }
};
