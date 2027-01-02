// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros
//
// CANARY: REQ=REQ-AUDIT-I7-RAFT-LOG-CHECK; FEATURE="Storage CLI"; ASPECT=ReportsRewrittenRaftEntries; STATUS=TESTED; TEST=tests/test_audit_raft_skip.zig; OWNER=distributed; UPDATED=2026-12-22
//! I7: `geode storage verify --check raft-log`: the entries of a stopped
//! node's Raft log that this build would not apply. A build before
//! 2026-12-22 logged an entry it could not decode as a `write` command
//! (first byte 01) holding the bytes; nothing proposes `write` commands, so
//! an entry of that kind marks a node whose log differs from the leader's.
//! Entries a snapshot has replaced are gone and cannot be checked.

const std = @import("std");
const Allocator = std.mem.Allocator;
const raft_consensus = @import("raft_consensus.zig");
const raft_lib = @import("raft");
const raft_membership = @import("raft_membership.zig");

const max_listed = 100;

pub const Report = struct {
    entries: u64 = 0,
    first_index: u64 = 0,
    last_index: u64 = 0,
    last_term: u64 = 0,
    // CANARY: REQ=REQ-AUDIT-R5-NEVER-FORMED; FEATURE="Storage CLI"; ASPECT=LogHoldsNoData; STATUS=TESTED; TEST=tests/test_audit_raft_skip.zig; OWNER=distributed; UPDATED=2026-12-23
    /// The log is there from its first entry and holds nothing but leaders'
    /// no-ops, cluster ids and admissions: no write ever reached this node.
    only_cluster_entries: bool = false,
    rewritten: Found = .{},
    undecodable: Found = .{},
    newer_version: Found = .{},

    pub const Found = struct {
        count: u64 = 0,
        listed: [max_listed]u64 = undefined,

        fn add(self: *Found, index: u64) void {
            if (self.count < max_listed) self.listed[@intCast(self.count)] = index;
            self.count += 1;
        }

        pub fn indexes(self: *const Found) []const u64 {
            return self.listed[0..@intCast(@min(self.count, max_listed))];
        }

        fn writeJson(self: *const Found, w: *std.Io.Writer, name: []const u8) !void {
            try w.print(",\"{s}\":{d},\"{s}_indexes\":[", .{ name, self.count, name });
            for (self.indexes(), 0..) |index, i| try w.print("{s}{d}", .{ if (i == 0) "" else ",", index });
            try w.writeByte(']');
        }
    };

    pub fn ok(self: *const Report) bool {
        return self.rewritten.count == 0 and self.undecodable.count == 0 and self.newer_version.count == 0;
    }

    pub fn writeJson(self: *const Report, w: *std.Io.Writer) !void {
        try w.print("{{\"check\":\"raft-log\",\"raft_log_ok\":{},\"entries\":{d},\"first_index\":{d},\"last_index\":{d},\"last_term\":{d},\"only_cluster_entries\":{}", .{ self.ok(), self.entries, self.first_index, self.last_index, self.last_term, self.only_cluster_entries });
        try self.rewritten.writeJson(w, "rewritten");
        try self.undecodable.writeJson(w, "undecodable");
        try self.newer_version.writeJson(w, "newer_version");
        try w.writeAll("}\n");
    }
};

/// Read the Raft log in `raft_dir` (`<data dir>/raft`) of a stopped node; a
/// directory that does not exist is an empty log (not a cluster member).
pub fn scan(allocator: Allocator, raft_dir: []const u8) !Report {
    var report: Report = .{};
    std.Io.Dir.cwd().access(std.Io.Threaded.global_single_threaded.io(), raft_dir, .{}) catch |err| switch (err) {
        error.FileNotFound => return report,
        else => return err,
    };
    var no_peers = [_]raft_consensus.Peer{};
    const node = try raft_consensus.RaftNode.initReader(allocator, 1, &no_peers, raft_dir);
    defer {
        node.deinit();
        allocator.destroy(node);
    }
    report.first_index = node.inner.log.snapshot_index + 1;
    report.last_index = node.inner.log.lastIndex();
    report.last_term = node.inner.log.lastTerm();
    report.only_cluster_entries = report.first_index == 1 and report.last_index > 0;
    var next = report.first_index;
    while (next <= report.last_index) {
        const hi = @min(report.last_index + 1, next + 256);
        const entries = try node.inner.log.slice(next, hi);
        defer raft_lib.freeEntries(allocator, entries);
        for (entries) |e| {
            report.entries += 1;
            if (e.kind != .normal or e.data.len == 0 or raft_membership.decode(e.data) != null) continue;
            report.only_cluster_entries = false;
            classify(&report, e.index, e.data);
        }
        next = hi;
    }
    return report;
}

fn classify(report: *Report, index: u64, data: []const u8) void {
    if (raft_consensus.commandVersion(data) > raft_consensus.COMMAND_VERSION) return report.newer_version.add(index);
    const command = raft_consensus.deserializeCommand(data) catch return report.undecodable.add(index);
    if (command == .write and command.write.len > 0) report.rewritten.add(index);
}
