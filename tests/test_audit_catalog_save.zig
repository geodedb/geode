// Audit 2026-12-22, round 4, minor 2 and 3: a save of the schema catalog that
// fails leaves the file it had (it was truncated first, so a full disk took
// every index and constraint definition), and each row that is changed to
// follow the graph registry is named in the log.
//
// CANARY: REQ=REQ-AUDIT-M3-CATALOG-SAVE; FEATURE="SchemaCatalog"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_audit_catalog_save.zig; OWNER=catalog; UPDATED=2026-12-23

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const geode = @import("geode");
const test_scratch = @import("test_scratch.zig");
const graph_store = geode.graph_store;
const Catalog = geode.catalog.Catalog;

fn withFullDisk(catalog: *Catalog) !void {
    // A write past the limit must fail, not end the process.
    const ignore: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.XFSZ, &ignore, null);
    const before = try std.posix.getrlimit(.FSIZE);
    try std.posix.setrlimit(.FSIZE, .{ .cur = 8, .max = before.max });
    defer std.posix.setrlimit(.FSIZE, before) catch {};
    return catalog.addSchema("second");
}

test "minor 3: a catalog save on a full disk leaves the saved catalog as it was" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("audit-catalog-save");
    defer scratch.remove();
    {
        const catalog = try Catalog.init(a, scratch.path());
        defer {
            catalog.deinit();
            a.destroy(catalog);
        }
        try catalog.addSchema("first");
        try testing.expect(std.meta.isError(withFullDisk(catalog)));
    }
    const catalog = try Catalog.init(a, scratch.path());
    defer {
        catalog.deinit();
        a.destroy(catalog);
    }
    try testing.expect(catalog.hasSchema("first"));
    try testing.expect(!catalog.hasSchema("second"));
    // Nothing else stays behind.
    const io = std.Io.Threaded.global_single_threaded.io();
    var dir = try std.Io.Dir.cwd().openDir(io, scratch.path(), .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| try testing.expect(std.mem.indexOf(u8, e.name, ".tmp") == null);
}

/// What `f` writes to the standard error.
fn stderrOf(a: std.mem.Allocator, path: []const u8, catalog: *Catalog) ![]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const linux = std.os.linux;
    {
        const file = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);
        const kept: i32 = @intCast(linux.dup(2));
        defer _ = linux.close(kept);
        _ = linux.dup2(file.handle, 2);
        defer _ = linux.dup2(kept, 2);
        try catalog.followGraphRegistry(a);
    }
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
}

test "minor 2: a catalog row changed or deleted to follow the graph registry is named in the log" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const a = testing.allocator;
    var scratch = try test_scratch.ScratchDir.create("audit-catalog-rows");
    defer scratch.remove();
    const captured = try std.fmt.allocPrint(a, "{s}/stderr", .{scratch.path()});
    defer a.free(captured);
    const dir = try std.fmt.allocPrint(a, "{s}/data", .{scratch.path()});
    defer a.free(dir);
    defer graph_store.setDataDirOverride(a, null);
    // The test above opened one without a directory.
    graph_store.deinitGlobalStore();
    const store = try graph_store.initGlobalStore(a, dir);
    defer graph_store.deinitGlobalStore();
    try store.createGraph("other_g");
    const catalog = try Catalog.init(a, dir);
    defer {
        catalog.deinit();
        a.destroy(catalog);
    }
    try catalog.addGraphWithUuid("gone_g", @splat(0x11));
    try catalog.addGraphWithUuid("other_g", @splat(0x22));
    const text = try stderrOf(a, captured, catalog);
    defer a.free(text);
    try testing.expect(!catalog.hasGraph("gone_g"));
    try testing.expect(catalog.hasGraph("other_g"));
    var named = [2]bool{ false, false };
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "schema catalog:") == null) continue;
        if (std.mem.indexOf(u8, line, "gone_g") != null and std.mem.indexOf(u8, line, "11" ** 16) != null) named[0] = true;
        if (std.mem.indexOf(u8, line, "other_g") != null and std.mem.indexOf(u8, line, "22" ** 16) != null) named[1] = true;
    }
    try testing.expectEqual([2]bool{ true, true }, named);
    // The second time there is nothing to say.
    const again = try stderrOf(a, captured, catalog);
    defer a.free(again);
    try testing.expect(std.mem.indexOf(u8, again, "schema catalog:") == null);
}
