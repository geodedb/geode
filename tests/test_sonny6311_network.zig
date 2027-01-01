//! SONNY-6311: measure the same codecs exposed by geode.types, not the wire.
const std = @import("std");
const types = @import("geode").types;
const net = types.network;
const gate = @import("perf_gate");

fn measure(name: []const u8, ctx: anytype, comptime op: anytype) !void {
    // Calibrate each operation separately so a very short L2 batch does
    // not sample a fraction of a scheduler timeslice on a shared runner.
    var batch: usize = 8192;
    if (@import("builtin").mode == .ReleaseFast) {
        while (batch < 1 << 24) : (batch *= 2) {
            const ns = try gate.timeBatch(ctx, op, batch);
            if (ns * @as(f64, @floatFromInt(batch)) >= 20 * std.time.ns_per_ms) break;
        }
    }
    _ = try gate.timeBatch(ctx, op, batch);
    var samples: [31]f64 = undefined;
    // Interleave rounds across the samples rather than letting a short
    // burst of competing work dominate consecutive samples. Keep all runs.
    const rounds = if (@import("builtin").mode == .ReleaseFast) 8 else 1;
    @memset(&samples, 0);
    for (0..rounds) |_| {
        for (&samples) |*sample| sample.* += try gate.timeBatch(ctx, op, batch);
    }
    for (&samples) |*sample| sample.* /= rounds;
    const r = gate.robust(&samples);
    try std.testing.expect(r.median > 0);
    std.debug.print("\n{s}: median {d:.2} ns/op, relative IQR {d:.3}, p95/median {d:.3}\n", .{ name, r.median, r.rel_iqr, r.p95_over_median });
    try gate.robustEnvelope(name, r, 0.20, 1.50);
}

fn codec(comptime label: []const u8, comptime T: type, valid: [2][]const u8, invalid: [2][]const u8, long: [2][]const u8) !void {
    const Pair = struct {
        text: [2][]const u8,
        values: [2]T,
        index: u1 = 0,
        buf: [80]u8 = undefined,

        noinline fn parse(self: *@This()) !T {
            self.index +%= 1;
            return T.parse(self.text[self.index]);
        }

        noinline fn reject(self: *@This()) !usize {
            if (self.parse()) |_| return error.AcceptedInvalidInput else |err| return @intFromError(err);
        }

        noinline fn render(self: *@This()) ![]const u8 {
            self.index +%= 1;
            var writer = std.Io.Writer.fixed(&self.buf);
            try self.values[self.index].format(&writer);
            return writer.buffered();
        }
    };
    var pair = Pair{ .text = valid, .values = .{ try T.parse(valid[0]), try T.parse(valid[1]) } };
    for (0..2) |_| {
        const encoded = try pair.render();
        try std.testing.expectEqualDeep(pair.values[pair.index], try T.parse(encoded));
    }
    try measure(label ++ " parse", &pair, Pair.parse);
    try measure(label ++ " format", &pair, Pair.render);
    pair.text = invalid;
    try measure(label ++ " invalid", &pair, Pair.reject);
    pair.text = long;
    try measure(label ++ " long", &pair, Pair.reject);
}

// CANARY: REQ=REQ-GQL-TYPES; FEATURE="NetworkTypes"; ASPECT=Performance; STATUS=BENCHED; TEST=test_sonny6311_network; BENCH=test_sonny6311_network; OWNER=types-team; UPDATED=2027-01-01
test "test_sonny6311_network" {
    const digits = "9" ** 4096;
    try codec("IPv4", net.IpAddr, .{ "192.0.2.17", "198.51.100.254" }, .{ "256.0.0.1", "192.0.2." }, .{ digits ++ ".0.0.1", "192.0.2." ++ digits });
    try codec("IPv6", net.IpAddr, .{ "2001:db8::1", "2001:db8:1:2:3:4:5:6" }, .{ "2001::db8::1", "::gg" }, .{ digits ++ "::1", "::" ++ digits });
    try codec("CIDR", net.Subnet, .{ "192.0.2.0/24", "2001:db8::/32" }, .{ "192.0.2.0/33", "::/129" }, .{ "192.0.2.0/" ++ digits, "::/" ++ digits });
    try codec("MAC", net.Mac, .{ "02:00:5E:10:00:00", "ff:ff:ff:ff:ff:ff" }, .{ "aa:bb:cc:dd:ee", "02:00:5E:10:00:zz" }, .{ digits, "aa:" ** 1024 });
}

test "test_sonny6311_l2" {
    const Inputs = struct {
        a: [8]f32 = .{ 1, 2, 3, 4, 5, 6, 7, 8 },
        b: [8]f32 = .{ 4, 2, 3, 4, 5, 6, 7, 4 },

        noinline fn distance(self: *@This()) !f32 {
            const V = types.vector.VectorF32;
            return V.fromSlice(&self.a).distance(V.fromSlice(&self.b));
        }
    };
    var inputs: Inputs = .{};
    try std.testing.expectEqual(@as(f32, 5), try inputs.distance());
    try measure("L2 8D", &inputs, Inputs.distance);
}
