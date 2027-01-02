//! Audit 2026-12-22, access control, the fourth security review (I-2), against
//! real `geode serve` processes on QUIC and gRPC: a backup, an upload or a
//! restore ends when its administrator is dropped, and nothing of it is kept.
//!
//! Each asked once, at its start. The server is made to pause at the places
//! where it now asks again (`GEODE_TEST_PAUSE`, Debug builds only).
//!
//! The fifth review: backups made at once have a file each, a refused one
//! deletes no other, and the list keeps every one of them.
//!
//! The sixth: two servers that share a directory list each file once and
//! restore only what they can open, a renamed file is not listed, and a list
//! that somebody keeps locked ends a backup instead of holding it up.
//!
//! The seventh: a restore names every newer backup it did not take.
//!
//! CANARY: REQ=REQ-AUDIT-2026-12-22-ACCESS-BACKUP; FEATURE="AccessControl"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_access_backup.zig; OWNER=security; UPDATED=2026-12-23
const std = @import("std");
const builtin = @import("builtin");
const protobuf = @import("protobuf");
const kit = @import("audit_access_harness.zig");

const util = kit.util;
const schema = kit.schema;
const gq = kit.gq;
const a = kit.a;
const pw = kit.pw;
const Tally = kit.Tally;
const Server = kit.Server;
const must = kit.must;

const locked_ms = 1_200;
const written_ms = 1_200;
const chunk_ms = 300;
const chunk_bytes = 65536;
const staged_ms = 1_500;

/// Files of the server's backup directory, and directories restored beside its
/// data directory.
fn left(srv: *const Server) ![]u8 {
    var backups: usize = 0;
    var listed: usize = 0;
    var restored: usize = 0;
    const dir = try std.fs.path.join(a, &.{ srv.data_dir, "backups" });
    defer a.free(dir);
    if (std.Io.Dir.cwd().openDir(kit.io(), dir, .{ .iterate = true })) |opened| {
        var d = opened;
        defer d.close(kit.io());
        var it = d.iterate();
        while (try it.next(kit.io())) |e| backups += @intFromBool(std.mem.endsWith(u8, e.name, ".backup"));
        if (d.readFileAlloc(kit.io(), "metadata.json", a, .limited(1 << 20))) |json| {
            defer a.free(json);
            listed = std.mem.count(u8, json, "\"backup_id\"");
        } else |_| {}
    } else |_| {}
    var beside = try std.Io.Dir.cwd().openDir(kit.io(), std.fs.path.dirname(srv.data_dir).?, .{ .iterate = true });
    defer beside.close(kit.io());
    var it = beside.iterate();
    while (try it.next(kit.io())) |e| restored += @intFromBool(std.mem.startsWith(u8, e.name, "data.restored-"));
    return std.fmt.allocPrint(a, "{d} files, {d} listed, {d} restored", .{ backups, listed, restored });
}

fn Session(comptime Client: type) type {
    return struct {
        client: Client,
        sid: u31 = 0,
        /// What `restore` asks for: epoch ms, or the newest backup.
        target_time: []const u8 = "",
        const Self = @This();
        const quic = Client == util.QuicProtoClient;

        fn open(srv: *const Server, user: []const u8, password: []const u8) !Self {
            return .{ .client = if (quic) try kit.quic(srv, user, password, null) else (try kit.grpc(srv, user, password, null)).? };
        }

        fn send(self: *Self, comptime what: []const u8, comptime path: []const u8, request: anytype) !void {
            if (quic) return self.client.writeMessage(@unionInit(schema.QuicClientMessage, what, request));
            var req = request;
            req.session_id = self.client.session_id;
            const bytes = try gq.encodeMessage(a, req);
            defer a.free(bytes);
            self.sid = try self.client.stream_ids.take();
            try gq.sendRequest(a, self.client.stream, "/geode.GeodeService/" ++ path, bytes, self.sid);
        }

        /// `into` takes what it needs of the answer.
        fn answer(self: *Self, comptime what: []const u8, comptime Resp: type, into: anytype) !void {
            if (quic) {
                var pkt = try self.client.readPacketWait(a, .{ .while_server_alive_ms = 120_000 });
                defer pkt.deinit(a);
                const msg = pkt.quic orelse return error.UnexpectedReply;
                if (msg != @field(std.meta.Tag(@TypeOf(msg)), what)) return error.UnexpectedReply;
                return into.take(@field(msg, what));
            }
            const bytes = (try gq.readResponseOn(a, self.client.stream, self.sid, .{})) orelse return error.EndOfStream;
            defer a.free(bytes);
            var reader: std.Io.Reader = .fixed(bytes);
            var resp = try protobuf.decode(Resp, &reader, a);
            defer resp.deinit(a);
            return into.take(resp);
        }

        fn backup(self: *Self) !void {
            try self.send("backup", "Backup", schema.BackupRequest{ .backup_type = "full" });
        }

        fn upload(self: *Self, artifact: []const u8, checksum: []const u8) !void {
            try self.send("upload_backup", "UploadBackup", schema.UploadBackupRequest{ .size_bytes = artifact.len, .checksum = checksum, .payload = artifact });
        }

        fn restore(self: *Self, in_background: bool) !void {
            try self.send("restore", "Restore", schema.RestoreRequest{ .target_time = self.target_time, .confirm = true, .async_restore = in_background });
        }
    };
}

/// What a test wants of an answer.
const Got = struct {
    text: []u8 = &.{},
    message: []u8 = &.{},
    checksum: []u8 = &.{},
    job: []u8 = &.{},
    backup: []u8 = &.{},
    size: u64 = 0,

    fn take(self: *Got, resp: anytype) !void {
        const R = @TypeOf(resp);
        const gone = std.mem.indexOf(u8, resp.message, "SessionInvalidated") != null or std.mem.indexOf(u8, resp.message, "session invalidated") != null;
        a.free(self.text);
        a.free(self.message);
        self.message = try a.dupe(u8, resp.message);
        self.text = if (resp.success) try a.dupe(u8, "ok") else if (gone) try a.dupe(u8, "refused") else try a.dupe(u8, resp.message);
        if (@hasField(R, "checksum")) {
            a.free(self.checksum);
            self.checksum = try a.dupe(u8, resp.checksum);
            self.size = resp.size_bytes;
            a.free(self.backup);
            self.backup = try a.dupe(u8, resp.backup_id);
        }
        if (@hasField(R, "job_id")) {
            a.free(self.job);
            self.job = try a.dupe(u8, resp.job_id);
        }
    }

    fn deinit(self: *Got) void {
        a.free(self.text);
        a.free(self.message);
        a.free(self.checksum);
        a.free(self.job);
        a.free(self.backup);
    }
};

fn newOps(admin: *util.QuicProtoClient) !void {
    try must(admin, "DROP USER IF EXISTS ops");
    try must(admin, "CREATE USER ops SET PASSWORD '" ++ pw ++ "' ROLE admin");
}

/// The bytes of a backup that arrive before its stream ends, up to `len`.
fn drain(c: *util.QuicProtoClient, len: u64, stop_after_ms: i64) !u64 {
    const until = kit.nowMs() + stop_after_ms;
    var got: u64 = 0;
    var buf: [16384]u8 = undefined;
    while (got < len and kit.nowMs() < until) {
        const n = c.stream.read(buf[0..@min(buf.len, len - got)]) catch |err| {
            if (err != error.WouldBlock) return got;
            kit.sleepMs(5);
            continue;
        };
        if (n == 0) return got;
        got += n;
    }
    return got;
}

test "I-2: a dropped administrator's backup, upload and restore are ended and removed" {
    if (builtin.os.tag != .linux or builtin.mode != .Debug) return error.SkipZigTest;
    const pauses = std.fmt.comptimePrint("GEODE_TEST_PAUSE=backup-locked={d},backup-written={d},backup-chunk={d},upload-written={d},restore-staged={d}", .{ locked_ms, written_ms, chunk_ms, written_ms, staged_ms });
    var srv = try Server.start(.{ .env = &.{pauses} });
    defer srv.deinit();
    errdefer |err| if (err == error.ServerExited) srv.printLog();
    var t = Tally{};
    var admin = try kit.adminQuic(&srv);
    defer admin.deinit();
    try must(&admin, "FOR x IN range(1, 50) CREATE (:Secret {k: x})");

    inline for (.{ util.QuicProtoClient, util.GrpcProtoClient }) |Client| {
        const quic = Client == util.QuicProtoClient;
        const name = if (quic) "QUIC" else "gRPC";
        const S = Session(Client);
        if (quic or util.grpc_plaintext_served) {
            const before = try left(&srv);
            defer a.free(before);

            // While it waits, and once the file is written.
            for ([_]i64{ locked_ms / 2, locked_ms + written_ms / 2 }) |at| {
                try newOps(&admin);
                var ops = try S.open(&srv, "ops", pw);
                defer ops.client.deinit();
                try ops.backup();
                kit.sleepMs(at);
                try must(&admin, "DROP USER ops");
                var got = Got{};
                defer got.deinit();
                try ops.answer("backup", schema.BackupResponse, &got);
                t.expect(name ++ " backup", got.text, "refused");
                t.owned(name ++ " backup, what is left", try left(&srv), before);
            }

            // While its bytes are sent (gRPC sends none).
            if (quic) {
                try newOps(&admin);
                var ops = try S.open(&srv, "ops", pw);
                defer ops.client.deinit();
                try ops.backup();
                var got = Got{};
                defer got.deinit();
                try ops.answer("backup", schema.BackupResponse, &got);
                t.expect("the backup before the drop", got.text, "ok");
                kit.sleepMs(chunk_ms);
                try must(&admin, "DROP USER ops");
                const before_drop = try drain(&ops.client, got.size, chunk_ms / 3);
                const after = try drain(&ops.client, got.size - before_drop, 20_000);
                // At most the one that was asked for before the drop.
                if (before_drop + after >= got.size or after > chunk_bytes) {
                    std.debug.print("{d} bytes, then {d} after DROP USER, of {d}\n", .{ before_drop, after, got.size });
                    t.expect("the backup's bytes", "more than one chunk", "cut short");
                }
                t.owned("the backup cut short, what is left", try left(&srv), before);
            }

            // Another administrator's is whole.
            var root = try S.open(&srv, util.defaultUsername(), util.defaultPassword());
            defer root.client.deinit();
            var whole = Got{};
            defer whole.deinit();
            try root.backup();
            try root.answer("backup", schema.BackupResponse, &whole);
            t.expect(name ++ " backup of another administrator", whole.text, "ok");
            if (quic) if (try drain(&root.client, whole.size, 60_000) != whole.size) t.expect("its bytes", "some", "all");

            const artifact = try backupFile(&srv, whole.backup);
            defer a.free(artifact);
            const with_one = try left(&srv);
            defer a.free(with_one);
            {
                try newOps(&admin);
                var ops = try S.open(&srv, "ops", pw);
                defer ops.client.deinit();
                try ops.upload(artifact, whole.checksum);
                kit.sleepMs(written_ms / 2);
                try must(&admin, "DROP USER ops");
                var got = Got{};
                defer got.deinit();
                try ops.answer("upload_backup", schema.UploadBackupResponse, &got);
                t.expect(name ++ " upload", got.text, "refused");
                t.owned(name ++ " upload, what is left", try left(&srv), with_one);
            }
            for ([_]bool{ false, true }) |in_background| {
                try newOps(&admin);
                var ops = try S.open(&srv, "ops", pw);
                defer ops.client.deinit();
                try ops.restore(in_background);
                var got = Got{};
                defer got.deinit();
                if (in_background) {
                    try ops.answer("restore", schema.RestoreResponse, &got);
                    t.expect(name ++ " restore, accepted", if (got.job.len != 0) "a job" else got.text, "a job");
                }
                kit.sleepMs(300);
                try must(&admin, "DROP USER ops");
                if (in_background) {
                    const from = kit.nowMs();
                    while (kit.nowMs() - from < 60_000) {
                        try root.send("restore", "Restore", schema.RestoreRequest{ .job_id = got.job });
                        try root.answer("restore", schema.RestoreResponse, &got);
                        if (!std.mem.startsWith(u8, got.text, "Restore pending")) break;
                        kit.sleepMs(200);
                    }
                } else try ops.answer("restore", schema.RestoreResponse, &got);
                t.expect(if (in_background) name ++ " restore job" else name ++ " restore", got.text, "refused");
                t.owned(name ++ " restore, what is left", try left(&srv), with_one);
            }
        }
    }

    var root = try Session(util.QuicProtoClient).open(&srv, util.defaultUsername(), util.defaultPassword());
    defer root.client.deinit();
    var got = Got{};
    defer got.deinit();
    try root.restore(false);
    try root.answer("restore", schema.RestoreResponse, &got);
    t.expect("another administrator's restore", got.text, "ok");
    const end = try left(&srv);
    defer a.free(end);
    t.expect("its directory", if (std.mem.endsWith(u8, end, " 1 restored")) "there" else end, "there");
    try t.done();
}

fn backupFile(srv: *const Server, id: []const u8) ![]u8 {
    const path = try std.fmt.allocPrint(a, "{s}/backups/full_{s}.backup", .{ srv.data_dir, id });
    defer a.free(path);
    return std.Io.Dir.cwd().readFileAlloc(kit.io(), path, a, .limited(64 << 20));
}

/// What is wrong between the list and the files, or "ok": every whole backup
/// file is listed once, and nothing else is.
fn listMatches(srv: *const Server) ![]u8 {
    const dir = try std.fs.path.join(a, &.{ srv.data_dir, "backups" });
    defer a.free(dir);
    return listMatchesIn(dir);
}

fn listMatchesIn(dir: []const u8) ![]u8 {
    var d = try std.Io.Dir.cwd().openDir(kit.io(), dir, .{ .iterate = true });
    defer d.close(kit.io());
    const json = try d.readFileAlloc(kit.io(), "metadata.json", a, .limited(1 << 20));
    defer a.free(json);
    const Entry = struct { backup_id: u64, size_bytes: u64 };
    const parsed = try std.json.parseFromSlice([]Entry, a, json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    for (parsed.value, 0..) |e, i| {
        for (parsed.value[0..i]) |o| if (o.backup_id == e.backup_id) return std.fmt.allocPrint(a, "{x} is listed twice", .{e.backup_id});
        const name = try std.fmt.allocPrint(a, "full_{x}.backup", .{e.backup_id});
        defer a.free(name);
        const st = d.statFile(kit.io(), name, .{}) catch return std.fmt.allocPrint(a, "{s} is listed and not there", .{name});
        if (st.size != e.size_bytes) return std.fmt.allocPrint(a, "{s} has another size", .{name});
    }
    var files: usize = 0;
    var it = d.iterate();
    while (try it.next(kit.io())) |e| files += @intFromBool(std.mem.endsWith(u8, e.name, ".backup") and !std.mem.eql(u8, e.name, torn) and !std.mem.eql(u8, e.name, renamed));
    if (files != parsed.value.len) return std.fmt.allocPrint(a, "{d} files, {d} listed", .{ files, parsed.value.len });
    return a.dupe(u8, "ok");
}

const torn = "full_7e57.backup";
/// Not the name its id has.
const renamed = "full_00000000000000AB.backup";

/// The answer to a backup, and its bytes read from the stream.
fn finish(s: anytype, got: *Got) !void {
    try s.answer("backup", schema.BackupResponse, got);
    if (@TypeOf(s.*).quic and std.mem.eql(u8, got.text, "ok")) {
        if (try drain(&s.client, got.size, 60_000) != got.size) return error.BackupCutShort;
    }
}

test "fifth review: backups at once have a file each, and the list keeps them all" {
    if (builtin.os.tag != .linux or builtin.mode != .Debug) return error.SkipZigTest;
    const pauses = std.fmt.comptimePrint("GEODE_TEST_PAUSE=backup-locked={d},backup-written={d}", .{ locked_ms, written_ms });
    var srv = try Server.start(.{ .env = &.{pauses} });
    defer srv.deinit();
    errdefer |err| if (err == error.ServerExited) srv.printLog();
    var t = Tally{};
    var admin = try kit.adminQuic(&srv);
    defer admin.deinit();
    try must(&admin, "FOR x IN range(1, 50) CREATE (:Secret {k: x})");
    const S = Session(util.QuicProtoClient);
    var root = try S.open(&srv, util.defaultUsername(), util.defaultPassword());
    defer root.client.deinit();

    // Two at once, one of them refused.
    for (0..4) |_| {
        try newOps(&admin);
        var ops = try S.open(&srv, "ops", pw);
        defer ops.client.deinit();
        try ops.backup();
        try root.backup();
        kit.sleepMs(locked_ms + written_ms / 2);
        try must(&admin, "DROP USER ops");
        var refused = Got{};
        defer refused.deinit();
        try ops.answer("backup", schema.BackupResponse, &refused);
        t.expect("the dropped administrator's backup", refused.text, "refused");
        var got = Got{};
        defer got.deinit();
        try finish(&root, &got);
        t.expect("the other administrator's backup", got.text, "ok");
        const size = if (backupFile(&srv, got.backup)) |bytes| size: {
            defer a.free(bytes);
            break :size bytes.len;
        } else |_| 0;
        if (size != got.size) {
            std.debug.print("{d} of {d} bytes left\n", .{ size, got.size });
            t.expect("the other administrator's file", "gone", "there");
        }
        t.owned("the list after a refused backup", try listMatches(&srv), "ok");
    }

    // Several good ones at once.
    {
        var others: [3]S = undefined;
        for (&others) |*o| o.* = try S.open(&srv, util.defaultUsername(), util.defaultPassword());
        defer for (&others) |*o| o.client.deinit();
        for (&others) |*o| try o.backup();
        for (&others) |*o| {
            var got = Got{};
            defer got.deinit();
            try finish(o, &got);
            t.expect("one of three backups at once", got.text, "ok");
        }
        t.owned("the list after three at once", try listMatches(&srv), "ok");
    }

    // An earlier one is found by its time.
    var first = Got{};
    defer first.deinit();
    try root.backup();
    try finish(&root, &first);
    var time: [24]u8 = undefined;
    root.target_time = try std.fmt.bufPrint(&time, "{d}", .{std.Io.Clock.real.now(kit.io()).toMilliseconds()});
    kit.sleepMs(5);
    try must(&admin, "CREATE (:Later)");
    var second = Got{};
    defer second.deinit();
    try root.backup();
    try finish(&root, &second);
    {
        var got = Got{};
        defer got.deinit();
        try root.restore(false);
        try root.answer("restore", schema.RestoreResponse, &got);
        const want = try std.fmt.allocPrint(a, "Backup full_{s}.backup restored", .{first.backup});
        defer a.free(want);
        t.expect("a restore to an earlier time", if (std.mem.startsWith(u8, got.message, want)) "the earlier backup" else got.message, "the earlier backup");
    }

    // A list that cannot be read is kept, and the backups are listed again; a
    // file that is not whole is not.
    {
        const dir = try std.fs.path.join(a, &.{ srv.data_dir, "backups" });
        defer a.free(dir);
        var d = try std.Io.Dir.cwd().openDir(kit.io(), dir, .{ .iterate = true });
        defer d.close(kit.io());
        const broken = "[{\"backup_id\": 12, \"timest";
        try d.writeFile(kit.io(), .{ .sub_path = "metadata.json", .data = broken });
        const whole = try backupFile(&srv, first.backup);
        defer a.free(whole);
        try d.writeFile(kit.io(), .{ .sub_path = torn, .data = whole[0 .. whole.len / 2] });
        var got = Got{};
        defer got.deinit();
        try root.backup();
        try finish(&root, &got);
        t.expect("a backup beside a broken list", got.text, "ok");
        t.owned("the list made again", try listMatches(&srv), "ok");
        var kept = false;
        var it = d.iterate();
        while (try it.next(kit.io())) |e| {
            if (e.kind != .file or !std.mem.startsWith(u8, e.name, "metadata.json.")) continue;
            const old = try d.readFileAlloc(kit.io(), e.name, a, .limited(1 << 20));
            defer a.free(old);
            kept = kept or std.mem.eql(u8, old, broken);
        }
        t.expect("the broken list", if (kept) "kept" else "overwritten", "kept");
    }
    try t.done();
}

/// Holds the lock of a backup directory's list for `ms`, as another program.
const Holder = struct {
    file: std.Io.File,
    ms: i64,

    fn run(self: *Holder) void {
        kit.sleepMs(self.ms);
        self.file.close(kit.io());
    }

    fn take(srv: *const Server, ms: i64) !Holder {
        const path = try std.fs.path.join(a, &.{ srv.data_dir, "backups", ".metadata.lock" });
        defer a.free(path);
        return .{ .file = try std.Io.Dir.cwd().createFile(kit.io(), path, .{ .truncate = false, .lock = .exclusive }), .ms = ms };
    }
};

/// Whether the file at `path` has a line with all of `parts`, within 5 s.
fn hasLine(path: []const u8, parts: []const []const u8) ![]const u8 {
    const from = kit.nowMs();
    while (true) {
        const text = try std.Io.Dir.cwd().readFileAlloc(kit.io(), path, a, .limited(64 << 20));
        defer a.free(text);
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            for (parts) |part| {
                if (std.mem.indexOf(u8, line, part) == null) break;
            } else return "there";
        }
        if (kit.nowMs() - from > 5_000) return "not there";
        kit.sleepMs(100);
    }
}

fn nowText(buf: *[24]u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "{d}", .{std.Io.Clock.real.now(kit.io()).toMilliseconds()});
}

/// Which backup a restore took, or its message.
fn restoredFrom(s: anytype, at: []const u8, in_background: bool, got: *Got) ![]u8 {
    s.target_time = at;
    try s.restore(in_background);
    try s.answer("restore", schema.RestoreResponse, got);
    if (in_background) {
        if (got.job.len == 0) return a.dupe(u8, got.message);
        const job = try a.dupe(u8, got.job);
        defer a.free(job);
        const from = kit.nowMs();
        while (kit.nowMs() - from < 60_000) {
            try s.send("restore", "Restore", schema.RestoreRequest{ .job_id = job });
            try s.answer("restore", schema.RestoreResponse, got);
            if (!std.mem.startsWith(u8, got.text, "Restore pending")) break;
            kit.sleepMs(100);
        }
        return a.dupe(u8, got.text);
    }
    const start = "Backup full_";
    const end = std.mem.indexOf(u8, got.message, ".backup restored") orelse return a.dupe(u8, got.message);
    if (!std.mem.startsWith(u8, got.message, start)) return a.dupe(u8, got.message);
    return a.dupe(u8, got.message[start.len..end]);
}

test "sixth review: two servers share a backup directory" {
    if (builtin.os.tag != .linux or builtin.mode != .Debug) return error.SkipZigTest;
    var first = try Server.start(.{});
    defer first.deinit();
    errdefer |err| if (err == error.ServerExited) first.printLog();
    const dir = try std.fmt.allocPrint(a, "{s}-shared", .{first.data_dir});
    defer a.free(dir);
    try std.Io.Dir.cwd().createDirPath(kit.io(), dir);
    const dir_env = try std.fmt.allocPrint(a, "GEODE_BACKUP_DIR={s}", .{dir});
    defer a.free(dir_env);
    const first_env = [_][]const u8{ dir_env, "GEODE_TEST_PAUSE=backup-written=3000" };
    const second_env = [_][]const u8{dir_env};
    try first.stop();
    first.opts.env = &first_env;
    try first.startAgain();
    var second = try Server.start(.{ .env = &second_env });
    defer second.deinit();
    errdefer |err| if (err == error.ServerExited) second.printLog();

    var t = Tally{};
    var admin = try kit.adminQuic(&first);
    defer admin.deinit();
    const S = Session(util.QuicProtoClient);
    var one = try S.open(&first, util.defaultUsername(), util.defaultPassword());
    defer one.client.deinit();
    var two = try S.open(&second, util.defaultUsername(), util.defaultPassword());
    defer two.client.deinit();

    var good = Got{};
    defer good.deinit();
    try one.backup();
    try finish(&one, &good);
    t.expect("the first server's backup", good.text, "ok");

    // The second lists the file of a backup the first then refuses.
    var time: [24]u8 = undefined;
    var between: []const u8 = undefined;
    {
        try newOps(&admin);
        var ops = try S.open(&first, "ops", pw);
        defer ops.client.deinit();
        try ops.backup();
        kit.sleepMs(1_500);
        between = try nowText(&time);
        kit.sleepMs(5);
        var other = Got{};
        defer other.deinit();
        try two.backup();
        try finish(&two, &other);
        t.expect("the second server's backup", other.text, "ok");
        try must(&admin, "DROP USER ops");
        var refused = Got{};
        defer refused.deinit();
        try ops.answer("backup", schema.BackupResponse, &refused);
        t.expect("the first server's refused backup", refused.text, "refused");
    }
    var got = Got{};
    defer got.deinit();
    t.owned("a restore to when the refused one was there", try restoredFrom(&one, between, false, &got), good.backup);
    t.expect("the answer names the one that is gone", if (std.mem.indexOf(u8, got.message, ".backup (its file is missing)") != null) "yes" else got.message, "yes");
    t.owned("a restore of the newest, which is the second server's", try restoredFrom(&one, "", false, &got), good.backup);
    t.expect("the answer names what was passed over", if (std.mem.indexOf(u8, got.message, "does not open it, or it was changed or damaged") != null) "yes" else got.message, "yes");
    t.owned("the same in the background", try restoredFrom(&one, "", true, &got), "ok");
    t.expect("the job names what was passed over", if (std.mem.indexOf(u8, got.message, "does not open it, or it was changed or damaged") != null) "yes" else got.message, "yes");

    // The second lists the file of a backup the first then lists.
    {
        var mine = Got{};
        defer mine.deinit();
        var theirs = Got{};
        defer theirs.deinit();
        try one.backup();
        kit.sleepMs(1_500);
        try two.backup();
        try finish(&two, &theirs);
        try finish(&one, &mine);
        t.expect("a backup listed by the other server", mine.text, "ok");
    }
    t.owned("the list of the shared directory", try listMatchesIn(dir), "ok");
    // Nothing the second server can open is that old.
    const none = try restoredFrom(&two, between, false, &got);
    defer a.free(none);
    t.expect("a restore of what only the other can open", if (std.mem.startsWith(u8, none, "Restore failed: AuthChainVerificationFailed")) "refused" else none, "refused");
    try t.done();
}

test "sixth review: a renamed backup is not listed, and a locked list ends a backup" {
    if (builtin.os.tag != .linux or builtin.mode != .Debug) return error.SkipZigTest;
    var srv = try Server.start(.{});
    defer srv.deinit();
    errdefer |err| if (err == error.ServerExited) srv.printLog();
    var t = Tally{};
    var admin = try kit.adminQuic(&srv);
    defer admin.deinit();
    const S = Session(util.QuicProtoClient);
    var root = try S.open(&srv, util.defaultUsername(), util.defaultPassword());
    defer root.client.deinit();
    var whole = Got{};
    defer whole.deinit();
    try root.backup();
    try finish(&root, &whole);
    const bytes = try backupFile(&srv, whole.backup);
    defer a.free(bytes);
    const path = try std.fs.path.join(a, &.{ srv.data_dir, "backups", renamed });
    defer a.free(path);
    try std.Io.Dir.cwd().writeFile(kit.io(), .{ .sub_path = path, .data = bytes });
    var got = Got{};
    defer got.deinit();
    try root.backup();
    try finish(&root, &got);
    t.expect("a backup beside a renamed one", got.text, "ok");
    t.owned("the list", try listMatches(&srv), "ok");
    const before = try left(&srv);
    defer a.free(before);

    // Somebody keeps the list locked.
    {
        var holder = try Holder.take(&srv, 15_000);
        const thread = try std.Thread.spawn(.{}, Holder.run, .{&holder});
        defer thread.join();
        const from = kit.nowMs();
        try root.backup();
        try finish(&root, &got);
        const took = kit.nowMs() - from;
        t.expect("a backup whose list stays locked", if (std.mem.indexOf(u8, got.message, "BackupListBusy") != null) "gave up" else got.text, "gave up");
        if (took > 12_000) t.expect("it gave up", "late", "in time");
    }
    t.owned("what is left of it", try left(&srv), before);

    // The administrator is dropped while the backup waits for the list.
    {
        try newOps(&admin);
        var ops = try S.open(&srv, "ops", pw);
        defer ops.client.deinit();
        var holder = try Holder.take(&srv, 3_000);
        const thread = try std.Thread.spawn(.{}, Holder.run, .{&holder});
        defer thread.join();
        try ops.backup();
        kit.sleepMs(1_500);
        try must(&admin, "DROP USER ops");
        try finish(&ops, &got);
        t.expect("a backup whose user is dropped while it waits for the list", got.text, "refused");
    }
    t.owned("what is left of that", try left(&srv), before);
    try t.done();
}

test "seventh review: a restore names every newer backup it did not take" {
    if (builtin.os.tag != .linux or builtin.mode != .Debug) return error.SkipZigTest;
    var srv = try Server.start(.{});
    defer srv.deinit();
    errdefer |err| if (err == error.ServerExited) srv.printLog();
    var t = Tally{};
    var root = try Session(util.QuicProtoClient).open(&srv, util.defaultUsername(), util.defaultPassword());
    defer root.client.deinit();
    var older = Got{};
    defer older.deinit();
    try root.backup();
    try finish(&root, &older);
    kit.sleepMs(5);
    var newest = Got{};
    defer newest.deinit();
    try root.backup();
    try finish(&root, &newest);
    const dir = try std.fs.path.join(a, &.{ srv.data_dir, "backups" });
    defer a.free(dir);
    var backups = try std.Io.Dir.cwd().openDir(kit.io(), dir, .{});
    defer backups.close(kit.io());
    const older_name = try std.fmt.allocPrint(a, "full_{s}.backup", .{older.backup});
    defer a.free(older_name);
    const newest_name = try std.fmt.allocPrint(a, "full_{s}.backup", .{newest.backup});
    defer a.free(newest_name);
    try backups.deleteFile(kit.io(), newest_name);
    const missing = try std.fmt.allocPrint(a, "{s} (its file is missing)", .{newest_name});
    defer a.free(missing);

    var got = Got{};
    defer got.deinit();
    t.owned("a restore of the newest", try restoredFrom(&root, "", false, &got), older.backup);
    t.expect("its answer", if (std.mem.indexOf(u8, got.message, missing) != null) "names it" else got.message, "names it");
    t.expect("its audit record", try hasLine(srv.audit_path, &.{ "SERVER_RESTORE", older_name, missing }), "there");
    t.owned("a job", try restoredFrom(&root, "", true, &got), "ok");
    t.expect("the job's answer", if (std.mem.indexOf(u8, got.message, missing) != null) "names it" else got.message, "names it");
    t.expect("the job's audit record", try hasLine(srv.audit_path, &.{ "SERVER_RESTORE", "job ", "completed", older_name, missing }), "there");
    t.expect("the log", try hasLine(srv.handle.logPath(), &.{ "passed over", newest_name, "its file is missing" }), "there");

    // Offline.
    {
        const list = try std.fs.path.join(a, &.{ dir, "metadata.json" });
        defer a.free(list);
        const target = try std.fmt.allocPrint(a, "{s}-offline", .{srv.data_dir});
        defer a.free(target);
        const key = try std.fs.path.join(a, &.{ srv.data_dir, ".geode_hmac_key" });
        defer a.free(key);
        var time: [24]u8 = undefined;
        var threaded = std.Io.Threaded.init(a, .{});
        defer threaded.deinit();
        const r = try std.process.run(a, threaded.io(), .{
            .argv = &.{ @import("geode_test_bin").geode_exe, "restore", list, "--target-time", try nowText(&time), "--data-dir", target, "--hmac-key-file", key, "--yes" },
            .stdout_limit = .limited(1 << 20),
            .stderr_limit = .limited(1 << 20),
        });
        defer a.free(r.stdout);
        defer a.free(r.stderr);
        const ok = r.term == .exited and r.term.exited == 0;
        t.expect("an offline restore", if (ok) "ok" else r.stderr, "ok");
        const named = std.mem.indexOf(u8, r.stderr, missing) != null or std.mem.indexOf(u8, r.stdout, missing) != null;
        t.expect("its output", if (named) "names it" else r.stderr, "names it");
    }

    // With nothing left to restore, both are named.
    try backups.deleteFile(kit.io(), older_name);
    const none = try restoredFrom(&root, "", false, &got);
    defer a.free(none);
    const both = std.mem.indexOf(u8, none, older_name) != null and std.mem.indexOf(u8, none, missing) != null;
    t.expect("a restore with every file missing", if (both and std.mem.startsWith(u8, none, "Restore failed: BackupNotFound")) "refused, both named" else none, "refused, both named");
    const job = try restoredFrom(&root, "", true, &got);
    defer a.free(job);
    t.expect("a job with every file missing", if (std.mem.startsWith(u8, job, "Restore failed: BackupNotFound") and std.mem.indexOf(u8, job, missing) != null) "refused and named" else job, "refused and named");
    try t.done();
}
