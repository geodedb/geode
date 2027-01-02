// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros
//
// CANARY: REQ=REQ-AUDIT-I2-SKIP-ENTRY; FEATURE="Raft Consensus Apply"; ASPECT=OperatorSkipsPausedEntry; STATUS=TESTED; TEST=tests/test_audit_raft_skip.zig; OWNER=distributed; UPDATED=2026-12-22
//! I2: the committed entries an operator told this node to skip
//! (`GEODE_RAFT_SKIP_INDEX`), the way past an entry that pauses every node.
//! A skipped entry is recorded in `<raft dir>/skipped_entries` before it is
//! skipped: a restarted node replays its log and must skip it again, also
//! where its apply would succeed by then.

const std = @import("std");
const Allocator = std.mem.Allocator;
const syncDir = @import("../storage/graph_restore_intent.zig").syncDir;

pub const env_name = "GEODE_RAFT_SKIP_INDEX";
pub const file_name = "skipped_entries";
const header = "geode-raft-skipped-entries 1";
const max_file_bytes = 1 << 20;

pub const Entry = struct { index: u64, term: u64 };

pub const SkippedEntries = struct {
    allocator: Allocator,
    /// The Raft directory; null for in-memory Raft storage.
    dir: ?[]u8,
    entries: std.ArrayList(Entry) = .empty,
    /// The index the operator named, until it is used or refused.
    requested: ?u64 = null,
    /// `entries.items.len`, for a reader without the node's lock.
    count: std.atomic.Value(u64) = .init(0),

    /// Refuses a record it cannot read (`RaftSkipRecordDamaged`): replaying
    /// an entry this node had skipped would part it from the others.
    pub fn load(allocator: Allocator, dir: ?[]const u8) !SkippedEntries {
        var self: SkippedEntries = .{ .allocator = allocator, .dir = null };
        errdefer self.deinit();
        const d = dir orelse return self;
        self.dir = try allocator.dupe(u8, d);
        const io = std.Io.Threaded.global_single_threaded.io();
        const path = try std.fs.path.join(allocator, &.{ d, file_name });
        defer allocator.free(path);
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_file_bytes)) catch |err| switch (err) {
            error.FileNotFound => return self,
            else => return err,
        };
        defer allocator.free(text);
        try self.parse(text);
        self.count.store(self.entries.items.len, .monotonic);
        return self;
    }

    pub fn deinit(self: *SkippedEntries) void {
        self.entries.deinit(self.allocator);
        if (self.dir) |d| self.allocator.free(d);
        self.* = undefined;
    }

    /// Whether this very entry was skipped: another term's entry at the same
    /// index (a record that came with another node's files) was not.
    pub fn contains(self: *const SkippedEntries, index: u64, term: u64) bool {
        for (self.entries.items) |e| if (e.index == index and e.term == term) return true;
        return false;
    }

    /// Record `entry` durably. On error nothing is recorded.
    pub fn record(self: *SkippedEntries, entry: Entry) !void {
        const d = self.dir orelse return error.RaftSkipNeedsDurableStorage;
        try self.entries.ensureUnusedCapacity(self.allocator, 1);
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        try text.appendSlice(self.allocator, header ++ "\n");
        for (self.entries.items) |e| try text.print(self.allocator, "{d} {d}\n", .{ e.index, e.term });
        try text.print(self.allocator, "{d} {d}\n", .{ entry.index, entry.term });
        try text.print(self.allocator, "crc {x:0>8}\n", .{std.hash.Crc32.hash(text.items)});
        try writeDurable(d, file_name, text.items);
        self.entries.appendAssumeCapacity(entry);
        self.count.store(self.entries.items.len, .monotonic);
    }

    fn parse(self: *SkippedEntries, text: []const u8) !void {
        const crc_at = std.mem.lastIndexOf(u8, text, "crc ") orelse return error.RaftSkipRecordDamaged;
        const crc = std.fmt.parseInt(u32, std.mem.trimEnd(u8, text[crc_at + 4 ..], "\n"), 16) catch return error.RaftSkipRecordDamaged;
        if (crc != std.hash.Crc32.hash(text[0..crc_at])) return error.RaftSkipRecordDamaged;
        var lines = std.mem.tokenizeScalar(u8, text[0..crc_at], '\n');
        if (!std.mem.eql(u8, lines.next() orelse "", header)) return error.RaftSkipRecordDamaged;
        while (lines.next()) |line| {
            var fields = std.mem.tokenizeScalar(u8, line, ' ');
            const index = std.fmt.parseInt(u64, fields.next() orelse "", 10) catch return error.RaftSkipRecordDamaged;
            const term = std.fmt.parseInt(u64, fields.next() orelse "", 10) catch return error.RaftSkipRecordDamaged;
            try self.entries.append(self.allocator, .{ .index = index, .term = term });
        }
    }
};

/// Replace `name` in `dir_path` by `text`, synced.
pub fn writeDurable(dir_path: []const u8, comptime name: []const u8, text: []const u8) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);
    const tmp = name ++ ".tmp";
    {
        var file = try dir.createFile(io, tmp, .{ .permissions = std.Io.File.Permissions.fromMode(0o600) });
        defer file.close(io);
        try file.writeStreamingAll(io, text);
        try file.sync(io);
    }
    try dir.rename(tmp, dir, name, io);
    try syncDir(dir_path);
}

/// `GEODE_RAFT_SKIP_INDEX`'s value: one Raft index. Anything else refuses the
/// start: a mistyped index must not pass for no setting.
pub fn parseIndex(raw: []const u8) error{RaftSkipIndexInvalid}!?u64 {
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len == 0) return null;
    const index = std.fmt.parseInt(u64, text, 10) catch return error.RaftSkipIndexInvalid;
    return if (index == 0) error.RaftSkipIndexInvalid else index;
}
