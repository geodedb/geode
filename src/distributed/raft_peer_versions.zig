// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros
//
// CANARY: REQ=REQ-AUDIT-R2-PEER-VERSIONS; FEATURE="DistributedCluster"; ASPECT=PeerVersionsPersisted; STATUS=TESTED; TEST=tests/test_audit_raft_version_gate.zig; OWNER=distributed; UPDATED=2026-12-22
//! ST-1c: the command version each peer last advertised, kept in
//! `<raft dir>/peer_versions` across restarts, so that one peer that is down
//! when this node restarts does not hold the cluster at the oldest version.
//! Keyed by peer id and endpoint. The newest frame wins, a lower version too.

const std = @import("std");
const Allocator = std.mem.Allocator;
const raft_skip = @import("raft_skip.zig");
const Peer = @import("raft_consensus.zig").Peer;
const logging = @import("logging");
const Attr = logging.Attr;
const log = logging.scoped("raft_peer_versions");

pub const file_name = "peer_versions";
const header = "geode-raft-peer-versions 1";
const max_file_bytes = 1 << 20;
const retry_ms = 1000;

pub const PeerVersions = struct {
    allocator: Allocator,
    /// The Raft directory; null for in-memory Raft storage.
    dir: ?[]u8 = null,
    /// A leaf: held around one save, and nothing else is acquired under it.
    mutex: std.Io.Mutex = .init,
    /// What the file does not hold yet, and when a failed save is tried again.
    dirty: bool = false,
    retry_at_ms: i64 = 0,

    /// Gives each of `peers` its saved version. A file that cannot be read
    /// counts for nothing: the peers are unheard, which is the safe side.
    pub fn load(allocator: Allocator, dir: ?[]const u8, peers: []Peer) !PeerVersions {
        var self: PeerVersions = .{ .allocator = allocator };
        const d = dir orelse return self;
        self.dir = try allocator.dupe(u8, d);
        errdefer allocator.free(self.dir.?);
        const path = try std.fs.path.join(allocator, &.{ d, file_name });
        defer allocator.free(path);
        const io = std.Io.Threaded.global_single_threaded.io();
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_file_bytes)) catch |err| switch (err) {
            error.FileNotFound => return self,
            error.OutOfMemory => return err,
            else => {
                log.warn("raft: the saved versions of the peers cannot be read; each counts as the oldest until it is heard", &.{Attr.string("error", @errorName(err))});
                return self;
            },
        };
        defer allocator.free(text);
        parse(text, peers) catch {
            for (peers) |*p| p.command_version = 0;
            log.warn("raft: the saved versions of the peers are damaged; each counts as the oldest until it is heard", &.{});
        };
        return self;
    }

    pub fn deinit(self: *PeerVersions) void {
        if (self.dir) |d| self.allocator.free(d);
        self.* = undefined;
    }

    /// `peers[from]` advertised `version` at `now_ms`.
    pub fn note(self: *PeerVersions, peers: []Peer, from: u64, version: u32, now_ms: i64) void {
        const peer = for (peers) |*p| {
            if (p.id == from) break p;
        } else return;
        if (@atomicLoad(u32, &peer.command_version, .acquire) == version and !@atomicLoad(bool, &self.dirty, .acquire)) return;
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const changed = @atomicRmw(u32, &peer.command_version, .Xchg, version, .acq_rel) != version;
        if (self.dir == null or !(changed or self.dirty)) return;
        @atomicStore(bool, &self.dirty, true, .release);
        if (!changed and now_ms < self.retry_at_ms) return;
        self.save(peers) catch |err| {
            self.retry_at_ms = now_ms + retry_ms;
            log.err("raft: a peer's command version could not be saved; tried again with its next frame", &.{
                Attr.uint("peer", from),
                Attr.string("error", @errorName(err)),
            });
            return;
        };
        @atomicStore(bool, &self.dirty, false, .release);
    }

    fn save(self: *PeerVersions, peers: []const Peer) !void {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        try text.appendSlice(self.allocator, header ++ "\n");
        for (peers) |*p| try text.print(self.allocator, "{d} {d} {d} {s}\n", .{ p.id, @atomicLoad(u32, &p.command_version, .acquire), p.port, p.endpoint });
        try text.print(self.allocator, "crc {x:0>8}\n", .{std.hash.Crc32.hash(text.items)});
        try raft_skip.writeDurable(self.dir.?, file_name, text.items);
    }
};

fn parse(text: []const u8, peers: []Peer) !void {
    const crc_at = std.mem.lastIndexOf(u8, text, "crc ") orelse return error.Damaged;
    if (try std.fmt.parseInt(u32, std.mem.trimEnd(u8, text[crc_at + 4 ..], "\n"), 16) != std.hash.Crc32.hash(text[0..crc_at])) return error.Damaged;
    var lines = std.mem.tokenizeScalar(u8, text[0..crc_at], '\n');
    if (!std.mem.eql(u8, lines.next() orelse "", header)) return error.Damaged;
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ' ');
        const id = try std.fmt.parseInt(u64, fields.next() orelse "", 10);
        const version = try std.fmt.parseInt(u32, fields.next() orelse "", 10);
        const port = try std.fmt.parseInt(u16, fields.next() orelse "", 10);
        const endpoint = fields.rest();
        for (peers) |*p| {
            if (p.id == id and p.port == port and std.mem.eql(u8, p.endpoint, endpoint)) p.command_version = version;
        }
    }
}
