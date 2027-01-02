// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros
//
// CANARY: REQ=REQ-AUDIT-I1-PAUSE-VISIBLE; FEATURE="Raft Consensus Apply"; ASPECT=PauseMetrics; STATUS=TESTED; TEST=tests/test_audit_raft_cluster.zig; OWNER=distributed; UPDATED=2026-12-22
//! I1: this node's Raft pause and apply counters as runtime gauges
//! (`/metrics`, and `geode.runtime.*` over OTel).

const RaftNode = @import("raft_consensus.zig").RaftNode;

const Gauge = struct { name: []const u8, read: *const fn (ctx: *anyopaque) u64 };

const gauges = [_]Gauge{
    .{ .name = "cluster_raft_paused", .read = paused },
    .{ .name = "cluster_raft_paused_entry_index", .read = pausedIndex },
    .{ .name = "cluster_raft_applied_index", .read = appliedIndex },
    .{ .name = "cluster_raft_apply_errors_total", .read = applyErrors },
    .{ .name = "cluster_raft_apply_retries_total", .read = applyRetries },
    .{ .name = "cluster_raft_decode_errors_total", .read = decodeErrors },
    .{ .name = "cluster_raft_skipped_entries_total", .read = skippedEntries },
};

/// `node` must outlive `registry`.
pub fn registerAll(registry: anytype, node: *RaftNode) !void {
    for (gauges) |g| try registry.registerGauge(g.name, g.read, node);
}

fn nodeOf(ctx: *anyopaque) *RaftNode {
    return @ptrCast(@alignCast(ctx));
}

fn paused(ctx: *anyopaque) u64 {
    return @intFromBool(nodeOf(ctx).pausedAt() != null);
}

/// 0 while not paused, or paused at no entry.
fn pausedIndex(ctx: *anyopaque) u64 {
    const at = nodeOf(ctx).pausedAt() orelse return 0;
    return at.entry_index orelse 0;
}

fn appliedIndex(ctx: *anyopaque) u64 {
    return nodeOf(ctx).appliedIndex();
}

fn applyErrors(ctx: *anyopaque) u64 {
    return nodeOf(ctx).applyErrors();
}

fn applyRetries(ctx: *anyopaque) u64 {
    return nodeOf(ctx).applyRetries();
}

fn decodeErrors(ctx: *anyopaque) u64 {
    return nodeOf(ctx).decodeErrors();
}

/// I2: the entries skipped because an operator said so, restarts included.
fn skippedEntries(ctx: *anyopaque) u64 {
    return nodeOf(ctx).skips.count.load(.monotonic);
}
