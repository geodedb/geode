//! A page-encrypted store as graph_storage <= 0.4.11 wrote it.
const std = @import("std");
const testing = std.testing;
const gs = @import("graph_storage");

const page_size: u32 = 8192;

fn fsIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// The store files a page-encrypting pager writes.
const paged_files = [_]gs.FileId{ .nodes, .adj_out, .adj_in, .props, .var_store, .in_idx, .in_dir };

/// Rewrite every written page of every store file under `data_dir` in the
/// pre-0.4.12 envelope, as a graph_storage 0.4.11 pager would have flushed
/// the same frame: the tag over the last 16 body bytes.
pub fn rewrite(data_dir: []const u8, key: [32]u8) !usize {
    const allocator = testing.allocator;
    var dir = try std.Io.Dir.cwd().openDir(fsIo(), data_dir, .{ .iterate = true });
    defer dir.close(fsIo());
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    var shard_dirs: std.ArrayList([]u8) = .empty;
    defer {
        for (shard_dirs.items) |d| allocator.free(d);
        shard_dirs.deinit(allocator);
    }
    while (try walker.next(fsIo())) |entry| {
        if (entry.kind != .file or !std.mem.eql(u8, entry.basename, "nodes.store")) continue;
        const parent = std.fs.path.dirname(entry.path) orelse continue;
        try shard_dirs.append(allocator, try std.fmt.allocPrint(allocator, "{s}/{s}", .{ data_dir, parent }));
    }
    var rewritten: usize = 0;
    const enc = gs.encryption.PageEncryption.init(key);
    for (shard_dirs.items) |shard_dir| {
        for (paged_files) |fid| {
            const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ shard_dir, gs.file_manager.FILE_NAMES[@intFromEnum(fid)] });
            defer allocator.free(path);
            const file = std.Io.Dir.cwd().openFile(fsIo(), path, .{ .mode = .read_write }) catch |e| switch (e) {
                error.FileNotFound => continue,
                else => return e,
            };
            defer file.close(fsIo());
            var pager = gs.pager.Pager.init(file, page_size);
            pager.encryption = enc;
            pager.file_id = fid;
            const pages = (try file.stat(fsIo())).size / page_size;
            var raw: [page_size]u8 = undefined;
            var frame: [page_size]u8 = undefined;
            var pid: u64 = 0;
            while (pid < pages) : (pid += 1) {
                _ = try file.readPositionalAll(fsIo(), &raw, pid * page_size);
                if (std.mem.allEqual(u8, &raw, 0)) continue;
                try pager.readPage(pid, &frame);
                const wc = gs.page.readWriteCount(&frame) + 1;
                gs.page.writeWriteCount(&frame, wc);
                enc.encryptPage(&frame, pid, @intFromEnum(fid), wc);
                try file.writePositionalAll(fsIo(), &frame, pid * page_size);
                rewritten += 1;
            }
        }
    }
    return rewritten;
}
