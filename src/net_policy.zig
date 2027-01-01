//! Shared network bind-policy helpers (std-only, no geode dependencies).
//!
//! LSP-SEC-008: loopback classification is a security control — the LSP
//! standalone listener (src/cli/lsp/server.zig) and the MCP HTTP transport
//! (src/mcp/server.zig) both refuse unauthenticated non-loopback binds based
//! on this predicate. It lives here as the single implementation so the two
//! enforcement sites cannot drift; both re-export it under their historical
//! names (`isLoopbackHost` / `isLoopbackBind`).

const std = @import("std");

/// LSP-SEC-008: classify a bind host string as loopback. Accepts the
/// IPv4 loopback block (127.0.0.0/8), IPv6 `::1` (bracketed or bare), and
/// the literal `localhost`. Anything else — including the wildcard binds
/// `0.0.0.0` / `::` and any routable address — is non-loopback.
pub fn isLoopbackHost(host: []const u8) bool {
    if (std.mem.eql(u8, host, "localhost")) return true;
    if (std.mem.eql(u8, host, "::1") or std.mem.eql(u8, host, "[::1]")) return true;
    // A whole IPv4 address, not text that starts like one: "127.evil.example",
    // "127.0.0.256" and "127..1" are names for a resolver to answer.
    const v4 = std.Io.net.Ip4Address.parse(host, 0) catch return false;
    return v4.bytes[0] == 127;
}

// CANARY: REQ=REQ-APPSEC-SSRF-HOST; FEATURE="NetworkPolicy"; ASPECT=OutboundHostClassification; STATUS=TESTED; TEST=tests/test_gap0855_webhook_sink.zig; OWNER=security; UPDATED=2026-12-22
/// Whether an outbound request may go to `host` (the host of a URL): a public
/// IP address, or a name that is not one of the machine's or the cloud's own.
/// An address in a form only a resolver reads ("127.1", "0x7f000001",
/// "2130706433") is refused, because the connection would go to what it means.
pub fn isPublicHost(host: []const u8) bool {
    var h = host;
    if (h.len >= 2 and h[0] == '[' and h[h.len - 1] == ']') h = h[1 .. h.len - 1];
    if (std.mem.endsWith(u8, h, ".")) h = h[0 .. h.len - 1];
    if (h.len == 0) return false;
    if (std.Io.net.Ip4Address.parse(h, 0)) |v4| return isPublicIp4(v4.bytes) else |_| {} // error-policy: A — not an IPv4 literal; the checks below decide
    if (std.mem.indexOfScalar(u8, h, ':') != null) {
        // A zone index ("fe80::1%eth0") only goes with a link-local address.
        const v6 = std.Io.net.Ip6Address.parse(h, 0) catch return false;
        return isPublicIp6(v6.bytes);
    }
    // The last label of a name is never a number; an address's always is.
    const last = h[if (std.mem.lastIndexOfScalar(u8, h, '.')) |dot| dot + 1 else 0..];
    if (last.len == 0 or std.ascii.isDigit(last[0])) return false;
    for ([_][]const u8{ "localhost", "localdomain", "local", "internal" }) |own| {
        if (std.ascii.eqlIgnoreCase(last, own)) return false;
    }
    return true;
}

/// `isPublicHost` for the address a name resolved to.
pub fn isPublicAddress(address: std.Io.net.IpAddress) bool {
    return switch (address) {
        .ip4 => |v4| isPublicIp4(v4.bytes),
        .ip6 => |v6| isPublicIp6(v6.bytes),
    };
}

fn isPublicIp6(b: [16]u8) bool {
    // IPv4-mapped, NAT64 and 6to4 addresses carry the IPv4 one they reach.
    if (std.mem.allEqual(u8, b[0..10], 0) and b[10] == 0xff and b[11] == 0xff) return isPublicIp4(b[12..16].*);
    if (std.mem.eql(u8, b[0..12], "\x00\x64\xff\x9b" ++ "\x00" ** 8)) return isPublicIp4(b[12..16].*);
    if (b[0] == 0x20 and b[1] == 0x02) return isPublicIp4(b[2..6].*);
    // Global unicast is 2000::/3; loopback, unique local, link-local and
    // multicast are all outside it.
    return b[0] & 0xe0 == 0x20;
}

fn isPublicIp4(b: [4]u8) bool {
    return switch (b[0]) {
        0, 10, 127 => false,
        100 => b[1] & 0xc0 != 64, // carrier-grade NAT
        169 => b[1] != 254, // link-local, the metadata services
        172 => b[1] & 0xf0 != 16,
        192 => b[1] != 168 and !(b[1] == 0 and b[2] == 0),
        198 => b[1] & 0xfe != 18, // benchmarking
        else => b[0] < 224, // multicast, reserved, broadcast
    };
}

test "isPublicHost classification" {
    for ([_][]const u8{ "example.com", "example.com.", "10.example.com", "8.8.8.8", "172.15.0.1", "172.32.0.1", "[2606:4700::1111]", "[::ffff:8.8.8.8]", "a1.b2" }) |h|
        try std.testing.expect(isPublicHost(h));
    for ([_][]const u8{
        "",                "localhost",          "LOCALHOST",      "a.localhost",      "localhost.",      "127.0.0.1",                "127.0.0.2",  "127.1",
        "0",               "0.0.0.0",            "0x7f000001",     "2130706433",       "0177.0.0.1",      "10.0.0.1",                 "172.16.0.1", "172.31.255.1",
        "192.168.1.1",     "169.254.169.254",    "169.254.1.1",    "100.64.0.1",       "[::1]",           "::1",                      "[::]",       "[fe80::1]",
        "[fd00:ec2::254]", "[::ffff:127.0.0.1]", "[::ffff:a00:1]", "[64:ff9b::a00:1]", "[2002:7f00:1::]", "metadata.google.internal", "x.internal", "255.255.255.255",
        "224.0.0.1",       "printer.local",
    }) |h| {
        if (isPublicHost(h)) {
            std.debug.print("{s} passes for public\n", .{h});
            return error.PrivateHostAllowed;
        }
    }
}

test "isLoopbackHost classification" {
    try std.testing.expect(isLoopbackHost("127.0.0.1"));
    try std.testing.expect(isLoopbackHost("127.9.8.7"));
    try std.testing.expect(isLoopbackHost("127.255.0.42"));
    try std.testing.expect(isLoopbackHost("::1"));
    try std.testing.expect(isLoopbackHost("[::1]"));
    try std.testing.expect(isLoopbackHost("localhost"));
    try std.testing.expect(!isLoopbackHost("0.0.0.0"));
    try std.testing.expect(!isLoopbackHost("::"));
    try std.testing.expect(!isLoopbackHost("192.168.1.5"));
    try std.testing.expect(!isLoopbackHost("10.0.0.7"));
    try std.testing.expect(!isLoopbackHost("example.com"));
    try std.testing.expect(!isLoopbackHost("1270.0.0.1"));
    try std.testing.expect(!isLoopbackHost("127.evil.example"));
    try std.testing.expect(!isLoopbackHost("127."));
    try std.testing.expect(!isLoopbackHost("127.0.0.256"));
    try std.testing.expect(!isLoopbackHost("127..1"));
    try std.testing.expect(!isLoopbackHost("127.0.0.1["));
}
