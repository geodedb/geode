// The real `geode serve` processes of the audit's Raft tests: one standalone
// server, or a cluster of three on 127.0.0.201 to 203 with a private CA.
//
// CANARY: REQ=REQ-AUDIT-CL1-REPLAY-DUPLICATES; FEATURE="StorageIntegrity"; ASPECT=ClusterFixture; STATUS=TESTED; TEST=tests/test_audit_replay_duplicates.zig; OWNER=storage; UPDATED=2026-12-22

const std = @import("std");
const geode_test_bin = @import("geode_test_bin");
const test_ports = @import("test_ports.zig");
const builtin = @import("builtin");

pub const BINARY_PATH = geode_test_bin.geode_exe;
pub const NODE_IPS = [_][]const u8{ "127.0.0.201", "127.0.0.202", "127.0.0.203" };
const STARTUP_DEADLINE_MS: i64 = 45_000;
pub const ADMIN_PW = "Replay Duplicates Admin Passphrase 1";
const TOKEN = "audit-cl1-replay-duplicates-token";
const HMAC = "6c3a" ** 16;

var client_port: u16 = 0;
var cluster_port: u16 = 0;

pub fn posixGetenv(name: [*:0]const u8) ?[:0]const u8 {
    return if (std.c.getenv(name)) |p| std.mem.span(p) else null;
}

pub fn nowMillis() i64 {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    if (std.os.linux.clock_gettime(.REALTIME, &ts) != 0) return 0;
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

pub fn sleepMs(ms: u64) void {
    std.Io.Threaded.global_single_threaded.io().sleep(.fromNanoseconds(ms * std.time.ns_per_ms), .awake) catch {};
}

pub fn setNonBlocking(file: std.Io.File) !void {
    const fd = file.handle;
    const flags = std.os.linux.fcntl(fd, std.posix.F.GETFL, 0);
    if (@as(isize, @bitCast(flags)) < 0) return error.FcntlGetFailed;
    const new_flags = flags | @as(u32, @bitCast(std.posix.O{ .NONBLOCK = true }));
    const rc = std.os.linux.fcntl(fd, std.posix.F.SETFL, new_flags);
    if (@as(isize, @bitCast(rc)) < 0) return error.FcntlSetFailed;
}

pub fn binaryPresent() bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.Dir.cwd().access(io, BINARY_PATH, .{}) catch return false;
    return true;
}

pub fn runOpenssl(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    const result = try std.process.run(gpa, io, .{ .argv = argv });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) return error.OpensslFailed;
}

pub const Certs = struct { dir: []const u8, ca: []const u8, leaf: []const u8, key: []const u8 };

pub fn makeCerts(aa: std.mem.Allocator, io: std.Io) !Certs {
    const spawn_gpa = std.heap.smp_allocator;
    var threaded = std.Io.Threaded.init(spawn_gpa, .{});
    defer threaded.deinit();
    const sio = threaded.io();
    runOpenssl(spawn_gpa, sio, &.{ "openssl", "version" }) catch return error.SkipZigTest;
    const dir = try std.fmt.allocPrint(aa, "/tmp/geode-audit-{d}-{d}", .{ std.os.linux.getpid(), nowMillis() });
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    errdefer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const ca_key = try std.fmt.allocPrint(aa, "{s}/ca.key", .{dir});
    const ca = try std.fmt.allocPrint(aa, "{s}/ca.crt", .{dir});
    const leaf_key = try std.fmt.allocPrint(aa, "{s}/leaf.key", .{dir});
    const leaf_csr = try std.fmt.allocPrint(aa, "{s}/leaf.csr", .{dir});
    const leaf = try std.fmt.allocPrint(aa, "{s}/leaf.crt", .{dir});
    const ext = try std.fmt.allocPrint(aa, "{s}/leaf.ext", .{dir});
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = ext,
        .data = "subjectAltName=IP:127.0.0.201,IP:127.0.0.202,IP:127.0.0.203,DNS:localhost\nextendedKeyUsage=serverAuth,clientAuth\n",
    });
    try runOpenssl(spawn_gpa, sio, &.{ "openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", ca_key });
    try runOpenssl(spawn_gpa, sio, &.{ "openssl", "req", "-sha256", "-x509", "-new", "-key", ca_key, "-days", "1", "-subj", "/CN=geode-audit-ca", "-addext", "basicConstraints=critical,CA:TRUE", "-out", ca });
    try runOpenssl(spawn_gpa, sio, &.{ "openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", leaf_key });
    try runOpenssl(spawn_gpa, sio, &.{ "openssl", "req", "-sha256", "-new", "-key", leaf_key, "-subj", "/CN=geode-node", "-out", leaf_csr });
    try runOpenssl(spawn_gpa, sio, &.{ "openssl", "x509", "-sha256", "-req", "-in", leaf_csr, "-CA", ca, "-CAkey", ca_key, "-CAcreateserial", "-days", "1", "-extfile", ext, "-out", leaf });
    return .{ .dir = dir, .ca = ca, .leaf = leaf, .key = leaf_key };
}

const Capture = struct {
    buf: std.ArrayList(u8) = .empty,
    pub fn drain(self: *Capture, gpa: std.mem.Allocator, io: std.Io, file: std.Io.File) void {
        var tmp: [8192]u8 = undefined;
        while (true) {
            const n = file.readStreaming(io, &.{&tmp}) catch return;
            if (n == 0) return;
            self.buf.appendSlice(gpa, tmp[0..n]) catch return;
        }
    }
};

pub fn lastRole(buf: []const u8, id: usize) ?[]const u8 {
    var prefix_buf: [48]u8 = undefined;
    const prefix = std.fmt.bufPrint(&prefix_buf, "node {d} state=", .{id}) catch return null;
    var role: ?[]const u8 = null;
    var search: usize = 0;
    while (std.mem.indexOfPos(u8, buf, search, prefix)) |pos| {
        const after = pos + prefix.len;
        var e = after;
        while (e < buf.len and buf[e] != ' ') e += 1;
        role = buf[after..e];
        search = after;
    }
    return role;
}

pub fn tryReap(pid: i32, flags: u32) bool {
    var status: u32 = undefined;
    const rc = std.os.linux.waitpid(pid, &status, flags);
    return @as(isize, @bitCast(rc)) > 0;
}

pub const Cluster = struct {
    children: [3]?std.process.Child = .{ null, null, null },
    failures: usize = 0,
    captures: [3]Capture = .{ .{}, .{}, .{} },
    /// Off: node 0 alone, no cluster.
    clustered: bool = true,
    /// GEODE_RAFT_SNAPSHOT_ENTRIES of the nodes spawned next.
    snapshot_entries: []const u8 = "100000",
    /// What each node runs.
    binaries: [3][]const u8 = .{BINARY_PATH} ** 3,
    /// GEODE_TDE_KEY of the nodes spawned next.
    tde_key: ?[]const u8 = null,
    certs: Certs,
    peers: []const u8,
    cluster_port_str: []const u8,
    gpa: std.mem.Allocator,
    aa: std.mem.Allocator,
    io: std.Io,

    pub fn dataDir(self: *Cluster, i: usize) ![]const u8 {
        return std.fmt.allocPrint(self.aa, "{s}/data{d}", .{ self.certs.dir, i + 1 });
    }

    pub fn spawn(self: *Cluster, i: usize) !void {
        const aa = self.aa;
        const data_dir = try self.dataDir(i);
        std.Io.Dir.cwd().createDirPath(self.io, data_dir) catch {};
        const listen = try std.fmt.allocPrint(aa, "{s}:{d}", .{ NODE_IPS[i], client_port });
        const node_id = try std.fmt.allocPrint(aa, "{d}", .{i + 1});
        const args = [_][]const u8{
            self.binaries[i], "serve",               "--listen",    listen,
            "--cluster-port", self.cluster_port_str, "--peers",     self.peers,
            "--data-dir",     data_dir,              "--cert",      self.certs.leaf,
            "--key",          self.certs.key,        "--log-level", "info",
        };
        const alone = [_][]const u8{
            self.binaries[i], "serve", "--listen", listen, "--data-dir", data_dir, "--cert", self.certs.leaf, "--key", self.certs.key, "--log-level", "info",
        };
        const env = try aa.create(std.process.Environ.Map);
        env.* = std.process.Environ.Map.init(aa);
        try env.put("GEODE_AUTH_HMAC_KEY", HMAC);
        if (self.tde_key) |k| try env.put("GEODE_TDE_KEY", k);
        if (self.clustered) {
            try env.put("GEODE_CLUSTER_TOKEN", TOKEN);
            try env.put("GEODE_NODE_ID", node_id);
            try env.put("GEODE_PEERS", self.peers);
            try env.put("GEODE_CLUSTER_PORT", self.cluster_port_str);
            try env.put("GEODE_CLUSTER_LISTEN_ADDRESS", NODE_IPS[i]);
            try env.put("GEODE_CLUSTER_CA_CERT", self.certs.ca);
            try env.put("GEODE_RAFT_SNAPSHOT_ENTRIES", self.snapshot_entries);
        }
        try env.put("GEODE_ADMIN_PASSWORD", ADMIN_PW);
        if (posixGetenv("PATH")) |p| try env.put("PATH", p);
        if (posixGetenv("HOME")) |p| try env.put("HOME", p);
        if (posixGetenv("LD_LIBRARY_PATH")) |p| try env.put("LD_LIBRARY_PATH", p);
        const child = std.process.spawn(self.io, .{ .argv = if (self.clustered) &args else &alone, .environ_map = env, .stdout = .pipe, .stderr = .pipe }) catch |err| {
            std.debug.print("spawn node {d} failed: {s}\n", .{ i + 1, @errorName(err) });
            return error.SkipZigTest;
        };
        self.children[i] = child;
        try setNonBlocking(child.stdout.?);
        try setNonBlocking(child.stderr.?);
    }

    /// Where node `i` serves QUIC clients.
    pub fn clientAddr(self: *Cluster, i: usize) ![]const u8 {
        return std.fmt.allocPrint(self.aa, "{s}:{d}", .{ NODE_IPS[i], client_port });
    }

    pub fn drain(self: *Cluster) void {
        for (&self.children, 0..) |*maybe, i| {
            const ch = &(maybe.* orelse continue);
            if (ch.stdout) |f| self.captures[i].drain(self.gpa, self.io, f);
            if (ch.stderr) |f| self.captures[i].drain(self.gpa, self.io, f);
        }
    }

    pub fn closePipes(self: *Cluster, ch: *std.process.Child) void {
        if (ch.stdout) |f| f.close(self.io);
        if (ch.stderr) |f| f.close(self.io);
        if (ch.stdin) |f| f.close(self.io);
        ch.stdout = null;
        ch.stderr = null;
        ch.stdin = null;
    }

    /// SIGKILL node `i` and reap it.
    pub fn kill(self: *Cluster, i: usize) void {
        self.drain();
        const ch = &(self.children[i] orelse return);
        if (ch.id) |pid| {
            std.posix.kill(pid, std.posix.SIG.KILL) catch {};
            _ = tryReap(pid, 0);
        }
        self.closePipes(ch);
        self.children[i] = null;
    }

    /// With GEODE_TEST_LOG_DIR set, every node's captured log is written
    /// there (node<N>.log) when the cluster is torn down.
    pub fn keepLogs(self: *Cluster) void {
        const dir = posixGetenv("GEODE_TEST_LOG_DIR") orelse return;
        std.Io.Dir.cwd().createDirPath(self.io, dir) catch return;
        for (0..3) |i| {
            const path = std.fmt.allocPrint(self.aa, "{s}/node{d}.log", .{ dir, i + 1 }) catch return;
            std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = self.captures[i].buf.items }) catch {};
        }
    }

    pub fn deinit(self: *Cluster) void {
        self.drain();
        for (&self.children) |*maybe| {
            const ch = &(maybe.* orelse continue);
            if (ch.id) |pid| std.posix.kill(pid, std.posix.SIG.TERM) catch {};
        }
        const deadline = nowMillis() + 5_000;
        while (nowMillis() < deadline) {
            var all_gone = true;
            for (&self.children) |*maybe| {
                const ch = &(maybe.* orelse continue);
                if (ch.id) |pid| {
                    if (tryReap(pid, std.os.linux.W.NOHANG)) ch.id = null else all_gone = false;
                }
            }
            if (all_gone) break;
            sleepMs(100);
        }
        for (&self.children) |*maybe| {
            const ch = &(maybe.* orelse continue);
            if (ch.id) |pid| {
                std.posix.kill(pid, std.posix.SIG.KILL) catch {};
                _ = tryReap(pid, 0);
            }
            self.closePipes(ch);
            maybe.* = null;
        }
        self.drain();
        self.keepLogs();
        for (&self.captures) |*c| c.buf.deinit(self.gpa);
        std.Io.Dir.cwd().deleteTree(self.io, self.certs.dir) catch {};
    }

    pub fn leader(self: *Cluster) ?usize {
        self.drain();
        var idx: ?usize = null;
        for (0..3) |i| {
            if (self.children[i] == null) continue;
            if (lastRole(self.captures[i].buf.items, i + 1)) |r| if (std.mem.eql(u8, r, "leader")) {
                idx = i;
            };
        }
        return idx;
    }

    pub fn waitLeader(self: *Cluster) !usize {
        const deadline = nowMillis() + STARTUP_DEADLINE_MS;
        while (nowMillis() < deadline) {
            if (self.leader()) |l| return l;
            sleepMs(250);
        }
        for (0..3) |i| {
            const buf = self.captures[i].buf.items;
            std.debug.print("\n--- node {d} log tail (no leader) ---\n{s}\n", .{ i + 1, buf[buf.len -| 2000..] });
        }
        return error.NoLeaderElected;
    }

    pub fn query(self: *Cluster, i: usize, q: []const u8) ![]u8 {
        const server = try std.fmt.allocPrint(self.aa, "{s}:{d}", .{ NODE_IPS[i], client_port });
        const argv = [_][]const u8{ BINARY_PATH, "query", "--server", server, "--ca-cert", self.certs.ca, "-U", "geode", "-P", ADMIN_PW, q };
        const res = try std.process.run(self.gpa, self.io, .{
            .argv = &argv,
            .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromNanoseconds(20 * std.time.ns_per_s), .clock = .awake } },
        });
        defer self.gpa.free(res.stderr);
        if (res.term != .exited or res.term.exited != 0) {
            std.debug.print("[cluster] query on node {d} exited {any}: {s}\n", .{ i + 1, res.term, res.stderr[0..@min(res.stderr.len, 400)] });
        }
        return res.stdout;
    }

    /// Node `i` refuses `q` naming `why`. False (printed) otherwise.
    pub fn refuses(self: *Cluster, i: usize, q: []const u8, why: []const u8) !bool {
        const server = try std.fmt.allocPrint(self.aa, "{s}:{d}", .{ NODE_IPS[i], client_port });
        const argv = [_][]const u8{ BINARY_PATH, "query", "--server", server, "--ca-cert", self.certs.ca, "-U", "geode", "-P", ADMIN_PW, q };
        const res = try std.process.run(self.gpa, self.io, .{
            .argv = &argv,
            .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromNanoseconds(20 * std.time.ns_per_s), .clock = .awake } },
        });
        defer self.gpa.free(res.stdout);
        defer self.gpa.free(res.stderr);
        if (std.mem.indexOf(u8, res.stdout, why) != null or std.mem.indexOf(u8, res.stderr, why) != null) return true;
        std.debug.print("[cluster] node {d}: want {s} from {s}; got {s} {s}\n", .{
            i + 1,                                    why,
            q[0..@min(q.len, 120)],                   res.stdout[0..@min(res.stdout.len, 200)],
            res.stderr[0..@min(res.stderr.len, 200)],
        });
        return false;
    }

    /// SIGTERM node `i` and wait for it to end.
    pub fn stopClean(self: *Cluster, i: usize) !void {
        const ch = &(self.children[i] orelse return);
        if (ch.id) |pid| try std.posix.kill(pid, std.posix.SIG.TERM);
        const deadline = nowMillis() + 60_000;
        while (nowMillis() < deadline) : (sleepMs(100)) {
            self.drain();
            const pid = ch.id orelse break;
            if (tryReap(pid, std.os.linux.W.NOHANG)) ch.id = null;
        }
        if (ch.id != null) return error.NotStopped;
        self.closePipes(ch);
        self.children[i] = null;
    }

    /// Wait until node `i` answers a query.
    pub fn waitUp(self: *Cluster, i: usize) !void {
        const deadline = nowMillis() + STARTUP_DEADLINE_MS;
        while (nowMillis() < deadline) : (sleepMs(300)) {
            self.drain();
            const out = self.query(i, "RETURN 41 + 1 AS up") catch continue;
            defer self.gpa.free(out);
            if (std.mem.indexOf(u8, out, "42") != null) return;
        }
        self.drain();
        const log = self.captures[i].buf.items;
        std.debug.print("[cluster] node {d} is not up; its log ends:\n{s}\n", .{ i + 1, log[log.len -| 6000..] });
        return error.NotUp;
    }

    /// One statement, on node 0 alone or on the leader; must succeed.
    pub fn run(self: *Cluster, comptime fmt: []const u8, args: anytype) !void {
        const q = try std.fmt.allocPrint(self.aa, fmt, args);
        const at = if (self.clustered) try self.waitLeader() else 0;
        const out = try self.query(at, q);
        defer self.gpa.free(out);
        if (std.mem.indexOf(u8, out, "rror") != null or out.len == 0) {
            std.debug.print("[cluster] {s}: {s}\n", .{ q, out[0..@min(out.len, 400)] });
            return error.StatementFailed;
        }
    }

    /// The checks node `i` does not answer as wanted now.
    pub fn wrong(self: *Cluster, i: usize, checks: []const Check, print: ?[]const u8) !usize {
        var bad: usize = 0;
        for (checks) |c| {
            self.drain();
            const out = self.query(i, c.q) catch |err| try self.gpa.dupe(u8, @errorName(err));
            defer self.gpa.free(out);
            const want = try std.fmt.allocPrint(self.aa, "\"c\":{d}", .{c.want});
            const at = std.mem.indexOf(u8, out, want);
            // not a prefix of a longer number
            if (at) |p| if (p + want.len == out.len or !std.ascii.isDigit(out[p + want.len])) continue;
            bad += 1;
            if (print) |when| std.debug.print("[cluster] {s}, node {d}: want {s} from {s}; got {s}\n", .{ when, i + 1, want, c.q, out[0..@min(out.len, 160)] });
        }
        return bad;
    }

    /// Node `i` gives every wanted answer within 40 s (it may still replay).
    pub fn expect(self: *Cluster, i: usize, when: []const u8, checks: []const Check) !void {
        const deadline = nowMillis() + 40_000;
        while (nowMillis() < deadline) : (sleepMs(1000)) {
            if (try self.wrong(i, checks, null) == 0) return;
        }
        self.failures += try self.wrong(i, checks, when);
    }
};

/// Column `name` of node `of`'s row, as node `i` reports it.
pub fn statusInt(c: *Cluster, i: usize, of: usize, name: []const u8) !?i64 {
    const out = try c.query(i, "SHOW CLUSTER STATUS");
    defer c.gpa.free(out);
    const parsed = std.json.parseFromSlice(std.json.Value, c.gpa, std.mem.trim(u8, out, " \r\n"), .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const rows = parsed.value.object.get("rows") orelse return null;
    for (rows.array.items) |row| {
        const id = row.object.get("node_id") orelse continue;
        if (id != .integer or id.integer != of + 1) continue;
        const v = row.object.get(name) orelse return null;
        return if (v == .integer) v.integer else null;
    }
    return null;
}

pub fn statusText(c: *Cluster, i: usize, want: []const u8) !bool {
    const out = try c.query(i, "SHOW CLUSTER STATUS");
    defer c.gpa.free(out);
    return std.mem.indexOf(u8, out, want) != null;
}

/// `c.run`, again when the leader changed since it was looked up: a node
/// that joins may cause an election, and a statement refused with
/// ClusterNotLeader proposed nothing.
pub fn lead(c: *Cluster, comptime fmt: []const u8, args: anytype) !void {
    const q = try std.fmt.allocPrint(c.aa, fmt, args);
    const deadline = nowMillis() + 30_000;
    while (true) : (sleepMs(300)) {
        c.drain();
        const out = try c.query(try c.waitLeader(), q);
        defer c.gpa.free(out);
        if (out.len > 0 and std.mem.indexOf(u8, out, "rror") == null) return;
        if (std.mem.indexOf(u8, out, "ClusterNotLeader") != null and nowMillis() < deadline) continue;
        std.debug.print("{s}: {s}\n", .{ q, out[0..@min(out.len, 400)] });
        return error.StatementFailed;
    }
}

pub fn sh(c: *Cluster, argv: []const []const u8) !void {
    const r = try std.process.run(std.heap.smp_allocator, c.io, .{ .argv = argv });
    defer std.heap.smp_allocator.free(r.stdout);
    defer std.heap.smp_allocator.free(r.stderr);
    if (r.term != .exited or r.term.exited != 0) {
        std.debug.print("{s}: {s}\n", .{ argv[0], r.stderr });
        return error.CommandFailed;
    }
}

/// `q` returns one row, column c.
pub const Check = struct { q: []const u8, want: i64 };

pub fn setup(aa: std.mem.Allocator, io: std.Io, clustered: bool) !Cluster {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (posixGetenv("GEODE_SKIP_SUBPROC_CLUSTER") != null) return error.SkipZigTest;
    if (!binaryPresent()) return error.SkipZigTest;
    client_port = try test_ports.freeUdpPort();
    cluster_port = try test_ports.freeUdpPortExcept(&.{client_port});
    return .{
        .clustered = clustered,
        .certs = try makeCerts(aa, io),
        .peers = try std.fmt.allocPrint(aa, "{s}:{d},{s}:{d},{s}:{d}", .{ NODE_IPS[0], cluster_port, NODE_IPS[1], cluster_port, NODE_IPS[2], cluster_port }),
        .cluster_port_str = try std.fmt.allocPrint(aa, "{d}", .{cluster_port}),
        .gpa = std.testing.allocator,
        .aa = aa,
        .io = io,
    };
}
