//! Notices a QUIC peer that updates the connection's keys far more often than
//! any client needs to (RFC 9001 section 6): each update costs the server a key
//! derivation for a packet of a few bytes.

const std = @import("std");

pub const window_ms: i64 = 10_000;
/// Updates in a window that need no reason.
pub const free_updates: u64 = 100;
/// More need this many packets each. Clients update after about 512.
pub const packets_per_update: u64 = 64;
/// No reason is enough for more: a peer may skip packet numbers.
pub const max_updates: u64 = 20_000;

/// One connection's window.
pub const Window = struct {
    began_ms: i64 = 0,
    updates: u64 = 0,
    packet: u64 = 0,

    /// The peer has updated its keys `updates` times, last with packet number
    /// `packet`. True: it floods.
    pub fn floods(self: *Window, now_ms: i64, updates: u64, packet: u64) bool {
        const new = updates -| self.updates;
        const packets = packet -| self.packet;
        if (new > max_updates or (new > free_updates and packets / new < packets_per_update)) return true;
        if (now_ms - self.began_ms >= window_ms) self.* = .{ .began_ms = now_ms, .updates = updates, .packet = packet };
        return false;
    }
};

const testing = std.testing;

test "an update with every packet is a flood, one with every 512 is not" {
    var flood = Window{};
    var busy = Window{};
    var flooded_at: ?usize = null;
    for (1..3600) |second| {
        const now: i64 = @intCast(second * 1000);
        // 100 updates a second with a packet each.
        if (flooded_at == null and flood.floods(now, second * 100, second * 100)) flooded_at = second;
        // 800,000 packets a second.
        try testing.expect(!busy.floods(now, second * 1562, second * 800_000));
    }
    try testing.expectEqual(@as(?usize, 2), flooded_at);
}

test "a peer that skips packet numbers is bounded too" {
    var w = Window{};
    try testing.expect(!w.floods(1000, 10_000, 1 << 40));
    try testing.expect(w.floods(2000, 20_001, 1 << 41));
}

test "a slow client may update when it likes" {
    var w = Window{};
    for (1..1000) |second| try testing.expect(!w.floods(@intCast(second * 1000), second * 5, second * 5));
}
