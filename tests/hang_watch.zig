// Runs a command and tells a slow one from one that hangs: when it writes no
// output for `idle_limit_ms`, the state of each of its threads is printed
// before it is killed. Linux only.

const std = @import("std");
const linux = std.os.linux;
const util = @import("proto_test_util.zig");

const clock = std.Io.Threaded.global_single_threaded.io();

pub const Ran = struct { code: ?u8, text: []u8, ms: u64 };

/// `code` is null when a signal ended the command. Its output goes to
/// `out_path`. Everything returned belongs to `t`, an arena.
pub fn run(t: std.mem.Allocator, argv: []const []const u8, env: *const std.process.Environ.Map, out_path: []const u8, idle_limit_ms: u64) !Ran {
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const out = try std.Io.Dir.cwd().createFile(io, out_path, .{});
    defer out.close(io);
    const started = std.Io.Timestamp.now(clock, .awake);
    var child = try std.process.spawn(io, .{ .argv = argv, .environ_map = env, .stdin = .ignore, .stdout = .{ .file = out }, .stderr = .{ .file = out } });
    const pid = child.id.?;
    var size: u64 = 0;
    var idle_ms: u64 = 0;
    while (util.processAlive(pid)) {
        std.Io.sleep(clock, .fromMilliseconds(5), .awake) catch {}; // error-policy: test poll — a cut nap polls sooner
        const now = (try out.stat(io)).size;
        idle_ms = if (now == size) idle_ms + 5 else 0;
        size = now;
        if (idle_ms < idle_limit_ms) continue;
        std.debug.print("HANGS: no output for {d} s: ", .{idle_limit_ms / 1000});
        for (argv[1..]) |arg| std.debug.print("{s} ", .{arg});
        std.debug.print("\n", .{});
        threadStates(t, io, pid);
        child.kill(io);
        const text = std.Io.Dir.cwd().readFileAlloc(io, out_path, t, .limited(1 << 22)) catch "";
        std.debug.print("its output:\n{s}\n", .{text});
        return error.CommandHangs;
    }
    const term = try child.wait(io);
    return .{
        .code = switch (term) {
            .exited => |c| c,
            else => null,
        },
        .text = try std.Io.Dir.cwd().readFileAlloc(io, out_path, t, .limited(1 << 22)),
        .ms = @intCast(started.untilNow(clock, .awake).toMilliseconds()),
    };
}

/// Each thread's name, state, kernel wait and system call; the backtraces
/// when gdb may attach; else the first thread's own (the Debug build's
/// SIGSEGV handler writes it to the command's output).
fn threadStates(t: std.mem.Allocator, io: std.Io, pid: linux.pid_t) void {
    const tasks = std.fmt.allocPrint(t, "/proc/{d}/task", .{pid}) catch return;
    var dir = std.Io.Dir.cwd().openDir(io, tasks, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        std.debug.print("thread {s}:", .{entry.name});
        for ([_][]const u8{ "comm", "wchan", "syscall", "stat", "stack" }) |what| {
            var path_buf: [128]u8 = undefined;
            var buf: [2048]u8 = undefined;
            const path = std.fmt.bufPrint(&path_buf, "{s}/{s}/{s}", .{ tasks, entry.name, what }) catch continue;
            const n = readProc(path, &buf) orelse continue;
            std.debug.print(" {s}={s}", .{ what, std.mem.trimEnd(u8, buf[0..n], "\n") });
        }
        std.debug.print("\n", .{});
    }
    var pid_buf: [16]u8 = undefined;
    const pid_text = std.fmt.bufPrint(&pid_buf, "{d}", .{pid}) catch unreachable;
    if (std.process.run(t, io, .{
        .argv = &.{ "gdb", "-batch", "-nx", "-p", pid_text, "-ex", "thread apply all bt" },
        .timeout = .{ .duration = .{ .raw = .fromSeconds(120), .clock = .awake } },
    })) |r| {
        std.debug.print("gdb:\n{s}\n{s}\n", .{ r.stdout, r.stderr });
        if (std.mem.indexOf(u8, r.stdout, "#1 ") != null) return;
    } else |err| std.debug.print("gdb: {t}\n", .{err});
    _ = linux.tgkill(pid, pid, .SEGV);
    var waited: usize = 0;
    while (util.processAlive(pid) and waited < 20_000) : (waited += 20) std.Io.sleep(clock, .fromMilliseconds(20), .awake) catch {}; // error-policy: test poll — a cut nap polls sooner
}

/// /proc files have no size to read by.
fn readProc(path: []const u8, buf: []u8) ?usize {
    var z: [160]u8 = undefined;
    const p = std.fmt.bufPrintZ(&z, "{s}", .{path}) catch return null;
    const fd = linux.open(p, .{ .ACCMODE = .RDONLY }, 0);
    if (linux.errno(fd) != .SUCCESS) return null;
    defer _ = linux.close(@intCast(fd));
    const n = linux.read(@intCast(fd), buf.ptr, buf.len);
    return if (linux.errno(n) == .SUCCESS) n else null;
}
