// GAP-0977 row 48 (audit 2026-12-22): the cluster token's rotation without an
// outage was tested on the comparing function alone. Here three `geode serve`
// processes go through the procedure of src/distributed/README.md, one node
// restarted at a time, and after every restart each node is part of the
// cluster: it reads a row written after it came back. A node that still has
// only the old token is then out: it never sees a later write, while the two
// others go on, and it is back with the new token.
//
// The fixture is that of test-sonny6636-cluster-snapshot, on 127.0.0.201-203,
// which no other test uses. Skips when not on linux, without openssl or with
// GEODE_SKIP_SUBPROC_CLUSTER.
//
// CANARY: REQ=REQ-AUDIT-GAP0977-TOKEN-ROTATION; FEATURE="ClusterTokenRotation"; ASPECT=RollingRestart; STATUS=TESTED; TEST=tests/test_audit_cluster_token_rotation.zig; OWNER=security; UPDATED=2026-12-23

const std = @import("std");
const geode_test_bin = @import("geode_test_bin");
const test_ports = @import("test_ports.zig");
const builtin = @import("builtin");

const BINARY_PATH = geode_test_bin.geode_exe;
const NODE_IPS = [_][]const u8{ "127.0.0.201", "127.0.0.202", "127.0.0.203" };
const STARTUP_DEADLINE_MS: i64 = 45_000;
/// For one row, elections included. A try may end up to 65 s later: a leader is
/// waited for, then a query, each with its own limit.
const WRITE_DEADLINE_MS: i64 = 180_000;
const ADMIN_PW = "Cluster Rotation Admin Passphrase 977";
const HMAC = "6c3a" ** 16;
var client_port: u16 = 0;
var cluster_port: u16 = 0;

fn posixGetenv(name: [*:0]const u8) ?[:0]const u8 {
    return if (std.c.getenv(name)) |p| std.mem.span(p) else null;
}

fn nowMillis() i64 {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    if (std.os.linux.clock_gettime(.REALTIME, &ts) != 0) return 0;
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn sleepMs(ms: u64) void {
    std.Io.Threaded.global_single_threaded.io().sleep(.fromNanoseconds(ms * std.time.ns_per_ms), .awake) catch {};
}

fn setNonBlocking(file: std.Io.File) !void {
    const fd = file.handle;
    const flags = std.os.linux.fcntl(fd, std.posix.F.GETFL, 0);
    if (@as(isize, @bitCast(flags)) < 0) return error.FcntlGetFailed;
    const new_flags = flags | @as(u32, @bitCast(std.posix.O{ .NONBLOCK = true }));
    const rc = std.os.linux.fcntl(fd, std.posix.F.SETFL, new_flags);
    if (@as(isize, @bitCast(rc)) < 0) return error.FcntlSetFailed;
}

fn runOpenssl(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) !void {
    const result = try std.process.run(gpa, io, .{ .argv = argv });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) return error.OpensslFailed;
}

const Certs = struct { dir: []const u8, ca: []const u8, leaf: []const u8, key: []const u8 };

fn makeCerts(aa: std.mem.Allocator, io: std.Io) !Certs {
    const spawn_gpa = std.heap.smp_allocator;
    var threaded = std.Io.Threaded.init(spawn_gpa, .{});
    defer threaded.deinit();
    const sio = threaded.io();
    runOpenssl(spawn_gpa, sio, &.{ "openssl", "version" }) catch return error.SkipZigTest;
    const dir = try std.fmt.allocPrint(aa, "/tmp/geode-gap0977-rot-{d}-{d}", .{ std.os.linux.getpid(), nowMillis() });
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
    try runOpenssl(spawn_gpa, sio, &.{ "openssl", "req", "-sha256", "-x509", "-new", "-key", ca_key, "-days", "1", "-subj", "/CN=geode-gap0977-ca", "-addext", "basicConstraints=critical,CA:TRUE", "-out", ca });
    try runOpenssl(spawn_gpa, sio, &.{ "openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", leaf_key });
    try runOpenssl(spawn_gpa, sio, &.{ "openssl", "req", "-sha256", "-new", "-key", leaf_key, "-subj", "/CN=geode-node", "-out", leaf_csr });
    try runOpenssl(spawn_gpa, sio, &.{ "openssl", "x509", "-sha256", "-req", "-in", leaf_csr, "-CA", ca, "-CAkey", ca_key, "-CAcreateserial", "-days", "1", "-extfile", ext, "-out", leaf });
    return .{ .dir = dir, .ca = ca, .leaf = leaf, .key = leaf_key };
}

const Capture = struct {
    buf: std.ArrayList(u8) = .empty,
    fn drain(self: *Capture, gpa: std.mem.Allocator, io: std.Io, file: std.Io.File) void {
        var tmp: [8192]u8 = undefined;
        while (true) {
            const n = file.readStreaming(io, &.{&tmp}) catch return;
            if (n == 0) return;
            self.buf.appendSlice(gpa, tmp[0..n]) catch return;
        }
    }
};

fn lastRole(buf: []const u8, id: usize) ?[]const u8 {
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

fn tryReap(pid: i32, flags: u32) bool {
    var status: u32 = undefined;
    const rc = std.os.linux.waitpid(pid, &status, flags);
    return @as(isize, @bitCast(rc)) > 0;
}

const Cluster = struct {
    children: [3]?std.process.Child = .{ null, null, null },
    captures: [3]Capture = .{ .{}, .{}, .{} },
    /// Where the log of each node's present process begins.
    begins: [3]usize = @splat(0),
    certs: Certs,
    peers: []const u8,
    cluster_port_str: []const u8,
    gpa: std.mem.Allocator,
    aa: std.mem.Allocator,
    io: std.Io,

    fn dataDir(self: *Cluster, i: usize) ![]const u8 {
        return std.fmt.allocPrint(self.aa, "{s}/data{d}", .{ self.certs.dir, i + 1 });
    }

    fn spawn(self: *Cluster, i: usize, token: []const u8, previous: ?[]const u8) !void {
        const aa = self.aa;
        const data_dir = try self.dataDir(i);
        std.Io.Dir.cwd().createDirPath(self.io, data_dir) catch {};
        const listen = try std.fmt.allocPrint(aa, "{s}:{d}", .{ NODE_IPS[i], client_port });
        const node_id = try std.fmt.allocPrint(aa, "{d}", .{i + 1});
        const args = [_][]const u8{
            BINARY_PATH,      "serve",               "--listen",    listen,
            "--cluster-port", self.cluster_port_str, "--peers",     self.peers,
            "--data-dir",     data_dir,              "--cert",      self.certs.leaf,
            "--key",          self.certs.key,        "--log-level", "info",
        };
        const env = try aa.create(std.process.Environ.Map);
        env.* = std.process.Environ.Map.init(aa);
        try env.put("GEODE_CLUSTER_TOKEN", token);
        if (previous) |p| try env.put("GEODE_CLUSTER_TOKEN_PREVIOUS", p);
        try env.put("GEODE_AUTH_HMAC_KEY", HMAC);
        try env.put("GEODE_NODE_ID", node_id);
        try env.put("GEODE_PEERS", self.peers);
        try env.put("GEODE_CLUSTER_PORT", self.cluster_port_str);
        try env.put("GEODE_CLUSTER_LISTEN_ADDRESS", NODE_IPS[i]);
        try env.put("GEODE_CLUSTER_CA_CERT", self.certs.ca);
        try env.put("GEODE_ADMIN_PASSWORD", ADMIN_PW);
        if (posixGetenv("PATH")) |p| try env.put("PATH", p);
        if (posixGetenv("HOME")) |p| try env.put("HOME", p);
        if (posixGetenv("LD_LIBRARY_PATH")) |p| try env.put("LD_LIBRARY_PATH", p);
        const child = std.process.spawn(self.io, .{ .argv = &args, .environ_map = env, .stdout = .pipe, .stderr = .pipe }) catch |err| {
            std.debug.print("spawn node {d} failed: {s}\n", .{ i + 1, @errorName(err) });
            return err;
        };
        self.children[i] = child;
        self.begins[i] = self.captures[i].buf.items.len;
        try setNonBlocking(child.stdout.?);
        try setNonBlocking(child.stderr.?);
    }

    fn drain(self: *Cluster) void {
        for (&self.children, 0..) |*maybe, i| {
            const ch = &(maybe.* orelse continue);
            if (ch.stdout) |f| self.captures[i].drain(self.gpa, self.io, f);
            if (ch.stderr) |f| self.captures[i].drain(self.gpa, self.io, f);
        }
    }

    fn closePipes(self: *Cluster, ch: *std.process.Child) void {
        if (ch.stdout) |f| f.close(self.io);
        if (ch.stderr) |f| f.close(self.io);
        if (ch.stdin) |f| f.close(self.io);
        ch.stdout = null;
        ch.stderr = null;
        ch.stdin = null;
    }

    /// Stops node `i` as an operator does (SIGTERM; SIGKILL after a minute) and
    /// reaps it.
    fn stop(self: *Cluster, i: usize) void {
        self.drain();
        const ch = &(self.children[i] orelse return);
        if (ch.id) |pid| {
            std.posix.kill(pid, std.posix.SIG.TERM) catch {};
            const deadline = nowMillis() + 60_000;
            while (!tryReap(pid, std.os.linux.W.NOHANG)) : (sleepMs(50)) {
                self.drain();
                if (nowMillis() < deadline) continue;
                std.posix.kill(pid, std.posix.SIG.KILL) catch {};
                _ = tryReap(pid, 0);
                break;
            }
        }
        self.closePipes(ch);
        self.children[i] = null;
    }

    fn deinit(self: *Cluster) void {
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
        for (&self.captures) |*c| c.buf.deinit(self.gpa);
        std.Io.Dir.cwd().deleteTree(self.io, self.certs.dir) catch {};
    }

    fn leader(self: *Cluster) ?usize {
        self.drain();
        var idx: ?usize = null;
        for (0..3) |i| {
            if (self.children[i] == null) continue;
            if (lastRole(self.captures[i].buf.items[self.begins[i]..], i + 1)) |r| if (std.mem.eql(u8, r, "leader")) {
                idx = i;
            };
        }
        return idx;
    }

    fn waitLeader(self: *Cluster) !usize {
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

    fn query(self: *Cluster, i: usize, q: []const u8) ![]u8 {
        const server = try std.fmt.allocPrint(self.aa, "{s}:{d}", .{ NODE_IPS[i], client_port });
        const argv = [_][]const u8{ BINARY_PATH, "query", "--server", server, "--ca-cert", self.certs.ca, "-U", "geode", "-P", ADMIN_PW, q };
        const res = try std.process.run(self.gpa, self.io, .{
            .argv = &argv,
            .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromNanoseconds(20 * std.time.ns_per_s), .clock = .awake } },
        });
        defer self.gpa.free(res.stderr);
        if (res.term != .exited or res.term.exited != 0) {
            std.debug.print("[GAP-0977] query on node {d} exited {any}: {s}\n", .{ i + 1, res.term, res.stderr[0..@min(res.stderr.len, 400)] });
        }
        return res.stdout;
    }

    /// Writes row `k` through a node that takes it. MERGE on the key: a try
    /// whose answer was lost does not add a second row.
    fn write(self: *Cluster, k: usize) !void {
        const q = try std.fmt.allocPrint(self.aa, "MERGE (:Rot0977 {{k: {d}}})", .{k});
        const seen = try std.fmt.allocPrint(self.aa, "MATCH (n:Rot0977 {{k: {d}}}) RETURN count(n) AS c", .{k});
        const deadline = nowMillis() + WRITE_DEADLINE_MS;
        while (nowMillis() < deadline) {
            const l = try self.waitLeader();
            if (self.query(l, q)) |out| self.gpa.free(out) else |_| {}
            for (0..5) |_| {
                if (nowMillis() >= deadline) break;
                const out = self.query(l, seen) catch break;
                defer self.gpa.free(out);
                if (std.mem.indexOf(u8, out, "\"c\":1") != null) return;
                sleepMs(200);
            }
        }
        for (0..3) |i| {
            const buf = self.captures[i].buf.items;
            std.debug.print("\n--- node {d} log tail (row {d} not written) ---\n{s}\n", .{ i + 1, k, buf[buf.len -| 2000..] });
        }
        return error.NotWritten;
    }

    /// Does node `i` read row `k` within `seconds`?
    fn sees(self: *Cluster, i: usize, k: usize, seconds: i64) !bool {
        const q = try std.fmt.allocPrint(self.aa, "MATCH (n:Rot0977 {{k: {d}}}) RETURN count(n) AS c", .{k});
        const deadline = nowMillis() + seconds * 1000;
        while (nowMillis() < deadline) {
            self.drain();
            if (self.query(i, q)) |out| {
                defer self.gpa.free(out);
                if (std.mem.indexOf(u8, out, "\"c\":1") != null) return true;
            } else |_| {}
            sleepMs(500);
        }
        return false;
    }
};

test "GAP-0977 row 48: three nodes change their cluster token one at a time, and the old one is then refused" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (posixGetenv("GEODE_SKIP_SUBPROC_CLUSTER") != null) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const aa = arena.allocator();
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const certs = try makeCerts(aa, io);
    client_port = try test_ports.freeUdpPort();
    cluster_port = try test_ports.freeUdpPortExcept(&.{client_port});
    var cluster: Cluster = .{
        .certs = certs,
        .peers = try std.fmt.allocPrint(aa, "{s}:{d},{s}:{d},{s}:{d}", .{ NODE_IPS[0], cluster_port, NODE_IPS[1], cluster_port, NODE_IPS[2], cluster_port }),
        .cluster_port_str = try std.fmt.allocPrint(aa, "{d}", .{cluster_port}),
        .gpa = gpa,
        .aa = aa,
        .io = io,
    };
    defer cluster.deinit();

    const old = "gap0977-old-cluster-token-0123456789";
    const new = "gap0977-new-cluster-token-9876543210";
    for (0..3) |i| try cluster.spawn(i, old, null);
    var k: usize = 0;
    try cluster.write(k);

    const Step = struct { token: []const u8, previous: ?[]const u8 };
    for ([_]Step{
        .{ .token = old, .previous = new },
        .{ .token = new, .previous = old },
        .{ .token = new, .previous = null },
    }, 1..) |step, n| for (0..3) |i| {
        const t = nowMillis();
        cluster.stop(i);
        try cluster.spawn(i, step.token, step.previous);
        k += 1;
        try cluster.write(k);
        for (0..3) |j| if (!try cluster.sees(j, k, 150)) {
            const buf = cluster.captures[j].buf.items;
            std.debug.print("step {d}, node {d} restarted: node {d} never read row {d}\n{s}\n", .{ n, i + 1, j + 1, k, buf[buf.len -| 2500..] });
            return error.OutOfTheCluster;
        };
        std.debug.print("step {d}, node {d}: all three read the next row {d} ms after its stop\n", .{ n, i + 1, nowMillis() - t });
    };

    // A node that knows only the old token.
    const out: usize = 2;
    cluster.stop(out);
    try cluster.spawn(out, old, null);
    k += 1;
    // Its own votes and campaigns do not count either: the others write on.
    try cluster.write(k);
    for (0..2) |j| try std.testing.expect(try cluster.sees(j, k, 150));
    if (try cluster.sees(out, k, 90)) return error.OldTokenAccepted;
    // It was up, and its silence was the token's.
    if (cluster.query(out, "RETURN 1 AS up")) |r| {
        defer gpa.free(r);
        try std.testing.expect(std.mem.indexOf(u8, r, "\"up\":1") != null);
    } else |err| return err;
    cluster.stop(out);
    try cluster.spawn(out, new, null);
    try std.testing.expect(try cluster.sees(out, k, 150));
}
