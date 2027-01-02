// Audit 2026-12-22: no text a logged-in LSP user opens may end the server.
//
// `geode serve` runs its LSP sessions in its own process, so an index past
// the end or an underflow there is a panic that takes every session of every
// transport with it. Two ordinary texts did that: a query whose recommendation
// is about a delimited name with a blank (read past the end), and any token
// after a string that spans two lines (its column is left of the string's).
//
// Drives a real `geode serve` over its LSP port, a new server for each text.
//
// CANARY: REQ=REQ-AUDIT-LSP-NO-PANIC; FEATURE="Embedded LSP"; ASPECT=TextCannotEndServer; STATUS=TESTED; TEST=tests/test_audit_lsp_panic.zig; OWNER=lsp; UPDATED=2026-12-24
const std = @import("std");
const builtin = @import("builtin");
const geode_test_bin = @import("geode_test_bin");
const util = @import("proto_test_util.zig");
const test_ports = @import("test_ports.zig");
const scratch = @import("test_scratch.zig");

const testing = std.testing;

fn dial(port: u16) !std.c.fd_t {
    for (0..600) |_| {
        const fd = std.c.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
        if (fd < 0) return error.SocketFailed;
        const peer = std.posix.sockaddr.in{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        if (std.c.connect(fd, @ptrCast(&peer), @sizeOf(std.posix.sockaddr.in)) == 0) return fd;
        _ = std.c.close(fd);
        std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(50), .awake) catch {};
    }
    return error.LspNotListening;
}

fn send(a: std.mem.Allocator, fd: std.c.fd_t, body: []const u8) !void {
    const frame = try std.fmt.allocPrint(a, "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
    var off: usize = 0;
    while (off < frame.len) {
        const n = std.c.send(fd, frame[off..].ptr, frame.len - off, std.posix.MSG.NOSIGNAL);
        if (n <= 0) return error.SendFailed;
        off += @intCast(n);
    }
}

/// Reads until the answer to request `id` has begun; the session is closed
/// or silent for 60 s otherwise.
fn answered(a: std.mem.Allocator, fd: std.c.fd_t, id: u32) !void {
    const wanted = try std.fmt.allocPrint(a, "\"id\":{d}", .{id});
    var seen: std.ArrayList(u8) = .empty;
    while (std.mem.indexOf(u8, seen.items, wanted) == null) {
        var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&pfd, 60_000) == 0) return error.NoAnswer;
        var buf: [8192]u8 = undefined;
        const n = std.c.read(fd, &buf, buf.len);
        if (n <= 0) return error.SessionClosed;
        try seen.appendSlice(a, buf[0..@intCast(n)]);
    }
}

fn logIn(a: std.mem.Allocator, port: u16) !std.c.fd_t {
    const fd = try dial(port);
    errdefer _ = std.c.close(fd);
    try send(a, fd, try std.fmt.allocPrint(a,
        \\{{"jsonrpc":"2.0","id":1,"method":"initialize","params":{{"processId":null,"rootUri":null,"capabilities":{{}},"initializationOptions":{{"geode":{{"username":"{s}","password":"{s}","graph":"default"}}}}}}}}
    , .{ util.defaultUsername(), util.defaultPassword() }));
    try answered(a, fd, 1);
    try send(a, fd, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    return fd;
}

/// Opens `text` and asks for everything an editor asks for at `position`.
fn useText(a: std.mem.Allocator, fd: std.c.fd_t, text: []const u8) !void {
    const quoted = try std.json.Stringify.valueAlloc(a, text, .{});
    const doc = "\"textDocument\":{\"uri\":\"file:///panic.gql\"}";
    try send(a, fd, try std.fmt.allocPrint(a,
        \\{{"jsonrpc":"2.0","method":"textDocument/didOpen","params":{{"textDocument":{{"uri":"file:///panic.gql","languageId":"gql","version":1,"text":{s}}}}}}}
    , .{quoted}));
    var id: u32 = 2;
    for ([_][]const u8{ "documentSymbol", "semanticTokens/full", "formatting", "hover", "definition", "completion", "signatureHelp", "references" }) |method| {
        try send(a, fd, try std.fmt.allocPrint(a,
            \\{{"jsonrpc":"2.0","id":{d},"method":"textDocument/{s}","params":{{{s},"position":{{"line":0,"character":10}},"options":{{"tabSize":4,"insertSpaces":true}},"context":{{"includeDeclaration":true}}}}}}
        , .{ id, method, doc }));
        try answered(a, fd, id);
        id += 1;
    }
    // The diagnostics are sent once the text has been left alone for a while.
    std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(1500), .awake) catch {};
    try send(a, fd, try std.fmt.allocPrint(a,
        \\{{"jsonrpc":"2.0","id":{d},"method":"textDocument/hover","params":{{{s},"position":{{"line":0,"character":1}}}}}}
    , .{ id, doc }));
    try answered(a, fd, id);
}

test "audit: no text an LSP user opens ends the server" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var ended: usize = 0;
    for ([_][]const u8{
        "MATCH (n:P) RETURN n ORDER BY n.\"created at\" LIMIT 5",
        "RETURN 'two\nlines' AS x",
        "MATCH (n:P {a: \"one\r\ntwo\"}) RETURN n",
    }) |text| {
        var dir = try scratch.ScratchDir.create("audit-lsp-panic");
        defer dir.remove();
        const lsp_port = try test_ports.freeTcpPort();
        const addr = try util.formatAddr(a, try test_ports.freeUdpPortExcept(&.{lsp_port}));
        var server = try util.spawnServer(testing.allocator, &.{ geode_test_bin.geode_exe, "serve", "--listen", addr, "--data-dir", dir.path() }, &.{try std.fmt.allocPrint(a, "GEODE_LSP_PORT={d}", .{lsp_port})});
        defer server.deinit();
        try util.waitForServerReady(testing.allocator, addr, 60_000);

        const fd = try logIn(a, lsp_port);
        defer _ = std.c.close(fd);
        const used = useText(a, fd, text);
        // A panic closes the session first; the process is gone a little later.
        var alive = true;
        if (used) |_| {} else |_| for (0..100) |_| {
            alive = util.processAlive(server.child.id.?);
            if (!alive) break;
            std.Io.Threaded.global_single_threaded.io().sleep(.fromMilliseconds(100), .awake) catch {};
        }
        std.debug.print("{f}: session {any}, server {s}\n", .{ std.json.fmt(text, .{}), used, if (alive) "alive" else "ENDED" });
        if (!alive) {
            ended += 1;
            continue;
        }
        try used;
        // And the next user gets in.
        _ = std.c.close(try logIn(a, lsp_port));
    }
    try testing.expectEqual(0, ended);
}
