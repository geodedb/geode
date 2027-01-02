//! Open connections per peer address, for a listener whose total is capped:
//! one host must not be able to hold every slot. An IPv6 host has at least a
//! /64 of addresses, which count as one.

const std = @import("std");
const posix = std.posix;

/// An IPv4 address (in its IPv4-mapped form) or an IPv6 address.
pub const PeerKey = [16]u8;

/// The peer address of the connected socket `fd`; null for a socket that is
/// not an IP one.
pub fn peerKey(fd: posix.socket_t) !?PeerKey {
    var addr: posix.sockaddr.storage = undefined;
    var len: posix.socklen_t = @sizeOf(posix.sockaddr.storage);
    try posix.getpeername(fd, @ptrCast(&addr), &len);
    switch (addr.family) {
        posix.AF.INET => {
            const in4: *const posix.sockaddr.in = @ptrCast(@alignCast(&addr));
            const v4: [4]u8 = @bitCast(in4.addr);
            return [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff } ++ v4;
        },
        posix.AF.INET6 => {
            const in6: *const posix.sockaddr.in6 = @ptrCast(@alignCast(&addr));
            return in6.addr;
        },
        else => return null,
    }
}

// CANARY: REQ=REQ-AUDIT-R4-M3-IPV6-PREFIX; FEATURE="ConnectionLimits"; ASPECT=OnePeerPerPrefix; STATUS=TESTED; TEST=tests/test_audit_transport.zig; OWNER=transport; UPDATED=2026-12-23
/// What `key` counts as: an IPv4 address itself, an IPv6 address its /64,
/// except where a /64 holds many hosts.
fn counted(key: PeerKey) PeerKey {
    const by_address = [_][]const u8{
        &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff }, // IPv4-mapped
        &.{ 0xfe, 0x80, 0, 0, 0, 0, 0, 0 }, // fe80::/64, every host on the link
        &.{ 0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0 }, // 64:ff9b::/96, every IPv4 host behind NAT64
    };
    for (by_address) |net| if (std.mem.startsWith(u8, &key, net)) return key;
    return key[0..8].* ++ [_]u8{0} ** 8;
}

pub const PeerConnLimit = struct {
    allocator: std.mem.Allocator,
    /// Leaf: nothing else is acquired while it is held.
    mutex: std.Io.Mutex = .init,
    peers: std.AutoHashMapUnmanaged(PeerKey, Peer) = .empty,

    const Peer = struct { open: usize, refusal_logged: bool = false };

    pub const Admission = enum {
        admitted,
        refused,
        /// Refused, and the first refusal since the address last had no
        /// connection open: the one to log.
        refused_first,
    };

    /// Count one more connection of `key`, unless it has `max` open. An
    /// admitted one is given back with `release`.
    pub fn acquire(self: *PeerConnLimit, key: PeerKey, max: usize) !Admission {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const entry = try self.peers.getOrPut(self.allocator, counted(key));
        if (!entry.found_existing) entry.value_ptr.* = .{ .open = 0 };
        const peer = entry.value_ptr;
        if (peer.open >= max) {
            defer peer.refusal_logged = true;
            return if (peer.refusal_logged) .refused else .refused_first;
        }
        peer.open += 1;
        return .admitted;
    }

    pub fn release(self: *PeerConnLimit, key: PeerKey) void {
        const io = std.Io.Threaded.global_single_threaded.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const peer = self.peers.getPtr(counted(key)) orelse return;
        peer.open -= 1;
        if (peer.open == 0) _ = self.peers.remove(counted(key));
    }
};

test "a peer is refused at its ceiling, others are not, and a release readmits it" {
    var limit = PeerConnLimit{ .allocator = std.testing.allocator };
    defer limit.peers.deinit(std.testing.allocator);
    const a = [_]u8{0} ** 10 ++ [_]u8{ 0xff, 0xff, 10, 0, 0, 1 };
    const b = [_]u8{0} ** 10 ++ [_]u8{ 0xff, 0xff, 10, 0, 0, 2 };
    try std.testing.expectEqual(.admitted, try limit.acquire(a, 2));
    try std.testing.expectEqual(.admitted, try limit.acquire(a, 2));
    try std.testing.expectEqual(.refused_first, try limit.acquire(a, 2));
    try std.testing.expectEqual(.refused, try limit.acquire(a, 2));
    try std.testing.expectEqual(.admitted, try limit.acquire(b, 2));
    limit.release(a);
    try std.testing.expectEqual(.admitted, try limit.acquire(a, 2));
    limit.release(a);
    limit.release(a);
    limit.release(b);
    try std.testing.expectEqual(@as(u32, 0), limit.peers.count());
}

test "the addresses of an IPv6 /64 are one peer, those of another are not" {
    var limit = PeerConnLimit{ .allocator = std.testing.allocator };
    defer limit.peers.deinit(std.testing.allocator);
    const net = [_]u8{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 1 };
    const other = [_]u8{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 2 };
    for (0..3) |i| {
        const host = net ++ [_]u8{0} ** 7 ++ [_]u8{@intCast(i)};
        try std.testing.expectEqual(if (i < 2) PeerConnLimit.Admission.admitted else .refused_first, try limit.acquire(host, 2));
    }
    try std.testing.expectEqual(.admitted, try limit.acquire(other ++ [_]u8{0} ** 8, 2));
    limit.release(net ++ [_]u8{9} ** 8);
    try std.testing.expectEqual(.admitted, try limit.acquire(net ++ [_]u8{7} ** 8, 2));
}

test "link-local and NAT64 peers count by their whole address" {
    var limit = PeerConnLimit{ .allocator = std.testing.allocator };
    defer limit.peers.deinit(std.testing.allocator);
    for ([_][12]u8{
        .{ 0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
        .{ 0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0 },
    }) |net| {
        const one = net ++ [_]u8{ 192, 0, 2, 1 };
        const two = net ++ [_]u8{ 192, 0, 2, 2 };
        try std.testing.expectEqual(.admitted, try limit.acquire(one, 1));
        try std.testing.expectEqual(.admitted, try limit.acquire(two, 1));
        try std.testing.expectEqual(.refused_first, try limit.acquire(one, 1));
        limit.release(one);
        limit.release(two);
    }
    try std.testing.expectEqual(@as(u32, 0), limit.peers.count());
}
