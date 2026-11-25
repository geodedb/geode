// CANARY: REQ=REQ-SONNY-6331; FEATURE="Unified server password policy"; ASPECT=TransportRegression; STATUS=IMPL; TEST=tests/test_sonny6331_password_transport.zig; OWNER=security; UPDATED=2026-11-11
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const credentials = @import("dsn_credentials");

test "SONNY-6331 DSN passphrases decode into owned storage without form decoding" {
    const source = try testing.allocator.dupe(u8, "Aa+Word%20More%20Words%25%40%3A");
    const decoded = credentials.decode(testing.allocator, source) catch |err| {
        testing.allocator.free(source);
        return err;
    };
    defer testing.allocator.free(decoded);
    testing.allocator.free(source);
    try testing.expectEqualStrings("Aa+Word More Words%@:", decoded);
    for ([_][]const u8{ "%", "%2", "%zz", "%+1", "%_a", "%00", "a\x00b" }) |invalid| {
        try testing.expectError(error.InvalidDsnCredential, credentials.decode(testing.allocator, invalid));
    }
}

test "SONNY-6331 actual policy diagnostics and generated credentials across CLI and wire" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var threaded = std.Io.Threaded.init(testing.allocator, .{});
    defer threaded.deinit();
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    inline for (.{ "PATH", "TMPDIR" }) |name| {
        if (std.c.getenv(name)) |value| try env.put(name, std.mem.span(value));
    }
    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "python3", "tests/qualify_password_policy.py", "--binary", "./zig-out/bin/geode" });
    // Match the existing real-server graph-gate tests: the gRPC CLI's plaintext
    // lane is accepted only by Debug servers. ReleaseSafe still tests verified
    // QUIC, offline CLI and encoded DSN authentication without a TLS bypass.
    if (builtin.mode == .Debug) try argv.append(testing.allocator, "--grpc-plaintext");
    const result = try std.process.run(testing.allocator, threaded.io(), .{
        .argv = argv.items,
        .environ_map = &env,
        .stdout_limit = .limited(1 << 20),
        .stderr_limit = .limited(1 << 20),
        .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromSeconds(240), .clock = .awake } },
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    const passed = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!passed) std.debug.print("password policy transport qualification:\n{s}\n{s}\n", .{ result.stdout, result.stderr });
    try testing.expect(passed);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "quic-encoded-dsn-login") != null);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "offline-generate-strong") != null);
}
