//! Runs an application-security fuzz target.
//!
//! A target is one function from a `Source` (a stream of choices) to pass or
//! fail. `run` calls it three ways:
//!
//!   * `zig build <step> -Doptimize=ReleaseSafe --fuzz[=limit]`: Zig's coverage-guided fuzzer picks
//!     the bytes behind the choices;
//!   * `zig build <step>` (and the aggregate `zig build test`): a fixed number
//!     of pseudo-random inputs from a fixed seed, so CI is repeatable;
//!   * GEODE_FUZZ_ITERS / GEODE_FUZZ_SEED: a longer or different run of the
//!     same thing. GEODE_FUZZ_SEED=random draws one and prints it.
//!
//! A failure prints the seed and the iteration; GEODE_FUZZ_SEED=<seed> with
//! GEODE_FUZZ_ONLY=<iteration> runs that one input again.

// CANARY: REQ=REQ-APPSEC-FUZZ-002; FEATURE="AppSecFuzz"; ASPECT=Driver; STATUS=TESTED; TEST=test-appsec-fuzz; OWNER=security; UPDATED=2026-12-22
const std = @import("std");
const builtin = @import("builtin");
const payloads = @import("payloads.zig");

pub const default_seed: u64 = 0x6765_6f64_6500_0001;
const max_input = 4096;

/// A stream of choices read from the fuzz input. Past the end every choice is
/// the first one, so any input, of any length, is a valid case.
pub const Source = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn byte(self: *Source) u8 {
        if (self.pos >= self.bytes.len) return 0;
        defer self.pos += 1;
        return self.bytes[self.pos];
    }

    pub fn int(self: *Source, comptime T: type) T {
        var buf: [@divExact(@bitSizeOf(T), 8)]u8 = undefined;
        for (&buf) |*b| b.* = self.byte();
        return std.mem.readInt(T, &buf, .little);
    }

    /// A value in [0, n).
    pub fn below(self: *Source, n: usize) usize {
        std.debug.assert(n > 0);
        return if (n <= 256) self.byte() % n else self.int(u32) % n;
    }

    pub fn oneIn(self: *Source, n: usize) bool {
        return self.below(n) == n - 1;
    }

    pub fn pick(self: *Source, comptime T: type, items: []const T) T {
        return items[self.below(items.len)];
    }

    pub fn pickClass(self: *Source) payloads.Class {
        return self.pick(payloads.Class, std.enums.values(payloads.Class));
    }

    /// A payload of `class`: as written most of the time, else mutated or
    /// joined to another class's payload.
    pub fn payload(self: *Source, a: std.mem.Allocator, class: payloads.Class, vars: payloads.Vars) ![]u8 {
        var s = try payloads.expand(a, self.pick([]const u8, payloads.table(class)), vars);
        var n = self.below(4);
        while (n > 1) : (n -= 1) {
            const next = try self.mutate(a, s, vars);
            a.free(s);
            s = next;
        }
        return s;
    }

    fn mutate(self: *Source, a: std.mem.Allocator, s: []const u8, vars: payloads.Vars) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        switch (self.below(9)) {
            // Prefix or suffix with a delimiter that ends the enclosing token.
            0 => {
                try out.appendSlice(a, self.pick([]const u8, &delimiters));
                try out.appendSlice(a, s);
            },
            1 => {
                try out.appendSlice(a, s);
                try out.appendSlice(a, self.pick([]const u8, &delimiters));
            },
            // Insert a delimiter somewhere.
            2 => {
                const at = self.below(s.len + 1);
                try out.appendSlice(a, s[0..at]);
                try out.appendSlice(a, self.pick([]const u8, &delimiters));
                try out.appendSlice(a, s[at..]);
            },
            // Drop a byte.
            3 => if (s.len > 0) {
                const at = self.below(s.len);
                try out.appendSlice(a, s[0..at]);
                try out.appendSlice(a, s[at + 1 ..]);
            },
            // Replace a byte.
            4 => {
                try out.appendSlice(a, s);
                if (s.len > 0) out.items[self.below(s.len)] = self.byte();
            },
            // Random letter case.
            5 => for (s) |c| try out.append(a, if (self.byte() & 1 == 0) std.ascii.toUpper(c) else std.ascii.toLower(c)),
            // Double every quote and backslash: right for one escaping
            // convention, a break-out under the other.
            6 => for (s) |c| {
                if (c == '\'' or c == '"' or c == '\\' or c == '`') try out.append(a, c);
                try out.append(a, c);
            },
            // Percent-encode the punctuation.
            7 => for (s) |c| {
                if (std.ascii.isAlphanumeric(c)) try out.append(a, c) else try out.print(a, "%{X:0>2}", .{c});
            },
            // Join another class's payload.
            else => {
                const other = try payloads.expand(a, self.pick([]const u8, payloads.table(self.pickClass())), vars);
                defer a.free(other);
                try out.appendSlice(a, s);
                try out.appendSlice(a, other);
            },
        }
        return out.toOwnedSlice(a);
    }
};

const delimiters = [_][]const u8{
    "'", "\"", "`", "\\", ")", "}", "]", ";", "//", "--", "/*", "*/", "\n", "\r\n", "\x00", "\t", " ", "$", "/", "..", "\u{2019}", "\u{ff07}", "\xff", "\xc0\xa7",
};

fn env(name: [:0]const u8) ?[]const u8 {
    return std.mem.span(std.c.getenv(name) orelse return null);
}

fn envInt(name: [:0]const u8) ?u64 {
    return std.fmt.parseInt(u64, env(name) orelse return null, 0) catch
        std.debug.panic("{s} is not a number", .{name});
}

/// The seed and the number of inputs a run without `--fuzz` uses.
pub const Plan = struct {
    seed: u64,
    iterations: u64,
    only: ?u64,

    pub fn init(default_iterations: u64) Plan {
        const seed = if (env("GEODE_FUZZ_SEED")) |s|
            (if (std.mem.eql(u8, s, "random")) randomSeed() else envInt("GEODE_FUZZ_SEED").?)
        else
            default_seed;
        return .{
            .seed = seed,
            .iterations = envInt("GEODE_FUZZ_ITERS") orelse default_iterations,
            .only = envInt("GEODE_FUZZ_ONLY"),
        };
    }

    fn randomSeed() u64 {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
        const seed = std.hash.int(@as(u64, @truncate(@as(u96, @bitCast(@as(i96, ts.sec) * std.time.ns_per_s + ts.nsec)))));
        std.debug.print("GEODE_FUZZ_SEED={d}\n", .{seed});
        return seed;
    }

    /// The input of iteration `i`: independent of every other iteration.
    pub fn input(self: Plan, i: u64, buf: *[max_input]u8) []const u8 {
        var prng = std.Random.DefaultPrng.init(self.seed +% i *% 0x9e37_79b9_7f4a_7c15);
        prng.random().bytes(buf);
        return buf;
    }

    pub fn wants(self: Plan, i: u64) bool {
        return if (self.only) |o| o == i else true;
    }
};

/// The statement (or other input) under test, for the report of a crash: a
/// safety panic in the code under test ends this process before `run` can say
/// which input did it.
var current_case: [2048]u8 = undefined;
var current_len: usize = 0;
var current_seed: u64 = 0;
var current_iteration: u64 = 0;

/// Record what is about to run; printed if the process aborts on it.
pub fn note(case: []const u8) void {
    current_len = @min(case.len, current_case.len);
    @memcpy(current_case[0..current_len], case[0..current_len]);
}

fn onAbort(_: std.posix.SIG) callconv(.c) void {
    var buf: [256]u8 = undefined;
    const head = std.fmt.bufPrint(&buf, "\nfuzz input crashed the process. Again: GEODE_FUZZ_SEED={d} GEODE_FUZZ_ONLY={d} GEODE_FUZZ_ITERS={d}\ninput: ", .{ current_seed, current_iteration, current_iteration + 1 }) catch "\nfuzz input crashed the process: ";
    _ = std.c.write(2, head.ptr, head.len);
    _ = std.c.write(2, &current_case, current_len);
    _ = std.c.write(2, "\n", 1);
    if (on_crash) |cleanUp| cleanUp();
}

/// Run in the abort handler: what a target must not leave behind (a server
/// process). Async-signal-safe calls only.
pub var on_crash: ?*const fn () void = null;

fn reportCrashes() void {
    const act = std.posix.Sigaction{
        .handler = .{ .handler = onAbort },
        .mask = std.posix.sigemptyset(),
        // One report, then the default action: abort() raises again.
        .flags = std.posix.SA.RESETHAND,
    };
    std.posix.sigaction(.ABRT, &act, null);
}

pub fn run(
    comptime Context: type,
    context: Context,
    comptime testOne: fn (context: Context, src: *Source) anyerror!void,
    default_iterations: u64,
) !void {
    const Smithed = struct {
        fn one(ctx: Context, smith: *std.testing.Smith) anyerror!void {
            @disableInstrumentation();
            var buf: [max_input]u8 = undefined;
            const len = smith.slice(&buf);
            var src = Source{ .bytes = buf[0..len] };
            try testOne(ctx, &src);
        }
    };
    reportCrashes();
    if (!builtin.fuzz) {
        const plan = Plan.init(default_iterations);
        var buf: [max_input]u8 = undefined;
        var i: u64 = 0;
        while (i < plan.iterations) : (i += 1) {
            if (!plan.wants(i)) continue;
            var src = Source{ .bytes = plan.input(i, &buf) };
            current_seed = plan.seed;
            current_iteration = i;
            testOne(context, &src) catch |err| {
                std.debug.print("fuzz input failed: {s}. Again: GEODE_FUZZ_SEED={d} GEODE_FUZZ_ITERS={d} GEODE_FUZZ_ONLY={d}\n", .{ @errorName(err), plan.seed, i + 1, i });
                return err;
            };
        }
    }
    // Registers the test with the coverage-guided fuzzer (and runs the empty
    // input otherwise).
    try std.testing.fuzz(context, Smithed.one, .{});
}
