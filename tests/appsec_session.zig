//! A logged-in QUIC session for the application-security regressions: it runs a
//! statement and compares the answer, written as `cell,cell;` rows or as
//! `!SQLSTATE`. A wrong answer is printed and counted, so one run shows all.
const std = @import("std");
const schema = @import("schema");
const util = @import("proto_test_util.zig");

const gpa = std.testing.allocator;

pub const Session = struct {
    client: util.QuicProtoClient,
    who: []const u8,
    failures: *usize,

    pub fn open(addr: []const u8, who: []const u8, pw: []const u8, graph: ?[]const u8, failures: *usize) !Session {
        var client = try util.QuicProtoClient.connectWithHandshakeTimeout(gpa, addr, 60);
        errdefer client.deinit();
        var h = try client.helloWithGraph(gpa, who, pw, graph);
        defer h.deinit(gpa);
        if (!h.success) {
            std.debug.print("{s} could not log in: {s}\n", .{ who, h.error_message });
            return error.LoginFailed;
        }
        return .{ .client = client, .who = who, .failures = failures };
    }

    pub fn close(self: *Session) void {
        self.client.deinit();
    }

    /// The rows as `cell,cell;`, or `!SQLSTATE`.
    pub fn answer(self: *Session, q: []const u8, buf: []u8) ![]const u8 {
        return self.answerWith(q, util.emptyParams(), buf);
    }

    /// A hard deadline: a statement that hangs the server fails the test.
    pub fn answerWith(self: *Session, q: []const u8, params: std.ArrayList(schema.Param), buf: []u8) ![]const u8 {
        var r = try self.client.executeAndCollectWithTimeout(gpa, q, params, 1000, 30);
        defer r.deinit(gpa);
        var w = std.Io.Writer.fixed(buf);
        if (r.error_code) |code| {
            try w.print("!{s}", .{code});
            return w.buffered();
        }
        for (r.rows) |row| {
            for (row, 0..) |cell, i| {
                if (i > 0) try w.writeAll(",");
                switch (cell) {
                    .string => |s| try w.writeAll(s),
                    .bool => |b| try w.print("{}", .{b}),
                    .double => |d| try w.print("{d}", .{d}),
                    .int => |n| try w.print("{d}", .{n}),
                    .null => try w.writeAll("null"),
                    else => try w.writeAll("?"),
                }
            }
            try w.writeAll(";");
        }
        return w.buffered();
    }

    pub fn is(self: *Session, q: []const u8, want: []const u8) !void {
        var buf: [16384]u8 = undefined;
        const got = try self.answer(q, &buf);
        if (std.mem.eql(u8, got, want)) return;
        std.debug.print("{s}: {s}\n  answers  {s}\n  expected {s}\n", .{ self.who, q, got, want });
        self.failures.* += 1;
    }

    pub fn mentions(self: *Session, q: []const u8, needle: []const u8, want: bool) !void {
        var buf: [16384]u8 = undefined;
        const got = try self.answer(q, &buf);
        if (got.len > 0 and got[0] != '!' and (std.mem.indexOf(u8, got, needle) != null) == want) return;
        std.debug.print("{s}: {s}\n  answers {s}\n  which should{s} name {s}\n", .{ self.who, q, got, if (want) "" else " not", needle });
        self.failures.* += 1;
    }

    pub fn does(self: *Session, q: []const u8) !void {
        var buf: [16384]u8 = undefined;
        const got = try self.answer(q, &buf);
        if (got.len == 0 or got[0] != '!') return;
        std.debug.print("{s}: setup {s}: {s}\n", .{ self.who, q, got });
        return error.SetupFailed;
    }
};
