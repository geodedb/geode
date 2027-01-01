// A stored value is whatever some other user wrote. Printed as it is, its
// escape sequences were the terminal's instructions, its line breaks added
// rows to a table or statements to a diagram, and its quotes and commas fields
// to a CSV record. The client's writers run here on such a value; no server.
//
// CANARY: REQ=REQ-APPSEC-OUTPUT; FEATURE="AppSecFuzz"; ASPECT=Regression; STATUS=TESTED; TEST=tests/test_appsec_output.zig; OWNER=security; UPDATED=2026-12-29
const std = @import("std");
const geode = @import("geode");
const transport_response = geode.cli_transport_response;

const testing = std.testing;
const gpa = testing.allocator;

/// ESC, BEL, DEL, C1 CSI as UTF-8 and as a bare byte, a line break, the CSV
/// characters.
const hostile = "a\x1b]0;t\x07\x7f\u{9b}2J\x9bK\nb,\"c\"";
const csv_field = "\"a\x1b]0;t\x07\x7f\u{9b}2J\x9bK\nb,\"\"c\"\"\"";

/// What the shell writes to: a file's two ways to write, in memory.
const Sink = struct {
    out: *std.Io.Writer.Allocating,

    pub fn writeStreamingAll(self: Sink, _: std.Io, bytes: []const u8) !void {
        try self.out.writer.writeAll(bytes);
    }
    pub fn writeAll(self: Sink, bytes: []const u8) !void {
        try self.out.writer.writeAll(bytes);
    }
};

fn expectClean(what: []const u8, text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) {
        const n = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        const c = text[i];
        const ok = n > 0 and i + n <= text.len and std.unicode.utf8ValidateSlice(text[i..][0..n]) and
            (c >= 0x20 or c == '\r' or c == '\n') and c != 0x7f and !(c == 0xc2 and text[i + 1] < 0xa0);
        if (!ok) {
            std.debug.print("{s} sends the terminal byte {x} at {d}: {f}\n", .{ what, c, i, std.ascii.hexEscape(text, .lower) });
            return error.ControlCharacterPrinted;
        }
        i += n;
    }
}

fn view(columns: []const transport_response.ColumnInfo, message: []const u8) transport_response.TransportResponseView {
    return .{
        .columns = columns,
        .ordered = false,
        .order_keys = &.{},
        .status_class = "00000",
        .status_subclass = "",
        .additional_statuses = &.{},
        .flagger_findings = &.{},
        .has_error = message.len > 0,
        .error_message = message,
        .error_status = "",
        .result_kind = .rows,
        .result_payload = null,
    };
}

test "appsec: geode query prints no control character of a value" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var cells: std.ArrayList([]const u8) = .empty;
    try cells.append(a, hostile);
    var rows: std.ArrayList(std.ArrayList([]const u8)) = .empty;
    try rows.append(a, cells);
    const columns = [_]transport_response.ColumnInfo{.{ .name = "n\x1b[1m", .type = "STRING" }};

    var out: std.Io.Writer.Allocating = .init(a);
    try transport_response.renderTransportResponse(a, &out.writer, "table", &rows, null, view(&columns, ""));
    try expectClean("the table", out.written());
    // Three rules, the header and one row.
    try testing.expectEqual(5, std.mem.count(u8, std.mem.sliceTo(out.written(), '('), "\n"));

    out.clearRetainingCapacity();
    try transport_response.renderTransportResponse(a, &out.writer, "table", &rows, null, view(&columns, "no label " ++ hostile));
    try expectClean("an error", out.written());

    out.clearRetainingCapacity();
    var json_cells: std.ArrayList(std.json.Value) = .empty;
    try json_cells.append(a, .{ .string = "\x1b[2J\x7f\u{9b}2J" });
    var json_rows: std.ArrayList(std.ArrayList(std.json.Value)) = .empty;
    try json_rows.append(a, json_cells);
    try transport_response.renderTransportResponse(a, &out.writer, "json", null, &json_rows, view(&columns, ""));
    try expectClean("the JSON", out.written());
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, out.written(), .{});
    try testing.expectEqualStrings("\x1b[2J\x7f\u{9b}2J", parsed.object.get("rows").?.array.items[0].object.values()[0].string);

    out.clearRetainingCapacity();
    const named = [_]transport_response.ColumnInfo{.{ .name = "x,y", .type = "STRING" }};
    try transport_response.renderTransportResponse(a, &out.writer, "csv", &rows, null, view(&named, ""));
    try testing.expectEqualStrings("\"x,y\"\n" ++ csv_field ++ "\n", out.written());
}

test "appsec: geode shell prints no control character of a value" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const value = "a\x1b]0;t\x07\x7f\u{9b}2J\nb,\"c\"";
    const Column = struct { name: []const u8, type: []const u8 };
    const Row = struct { @"x,y": []const u8 };
    const response = try std.json.Stringify.valueAlloc(a, .{ .status_class = "00000", .columns = &[_]Column{.{ .name = "x,y", .type = "STRING" }}, .rows = &[_]Row{.{ .@"x,y" = value }} }, .{});
    const failed = try std.json.Stringify.valueAlloc(a, .{ .@"error" = value }, .{});
    const plan = try std.json.Stringify.valueAlloc(a, .{ .explain = .{ .label = value } }, .{});

    var out: std.Io.Writer.Allocating = .init(a);
    var err: std.Io.Writer.Allocating = .init(a);
    const show = geode.repl.repl_dispatch.extractAndDisplayResult;
    const Format = enum { table, csv, json };
    try testing.expect(!try show(a, response, Sink{ .out = &out }, Sink{ .out = &err }, Format.table));
    try expectClean("the shell's table", out.written());
    out.clearRetainingCapacity();
    try testing.expect(!try show(a, response, Sink{ .out = &out }, Sink{ .out = &err }, Format.json));
    try expectClean("the shell's JSON", out.written());
    out.clearRetainingCapacity();
    try testing.expect(!try show(a, plan, Sink{ .out = &out }, Sink{ .out = &err }, Format.table));
    try expectClean("the shell's EXPLAIN", out.written());
    out.clearRetainingCapacity();
    try testing.expect(!try show(a, "not JSON \x1b[2J", Sink{ .out = &out }, Sink{ .out = &err }, Format.table));
    try expectClean("an answer that is no JSON", out.written());
    try testing.expect(try show(a, failed, Sink{ .out = &out }, Sink{ .out = &err }, Format.table));
    try expectClean("the shell's error", err.written());
    out.clearRetainingCapacity();
    try testing.expect(!try show(a, response, Sink{ .out = &out }, Sink{ .out = &err }, Format.csv));
    try testing.expectEqualStrings("\"x,y\"\r\n\"a\x1b]0;t\x07\x7f\u{9b}2J\nb,\"\"c\"\"\"\r\n(1 row)\r\n", out.written());
}

test "appsec: a value ends no statement of a diagram" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const Node = struct { id: u64, labels: []const []const u8, properties: struct { name: []const u8 } };
    const name = "x\x1b[2J\u{9b}K\n  evil --> y#quot;\"]; é";
    const node = try std.json.Stringify.valueAlloc(a, Node{ .id = 7, .labels = &.{"P"}, .properties = .{ .name = name } }, .{});
    var cells: std.ArrayList([]const u8) = .empty;
    try cells.append(a, node);
    var rows: std.ArrayList(std.ArrayList([]const u8)) = .empty;
    try rows.append(a, cells);

    var out: std.Io.Writer.Allocating = .init(a);
    try geode.query_result_accumulator.outputDotFormatFromRows(a, rows.items, &out.writer);
    try expectClean("DOT", out.written());
    try testing.expect(std.mem.indexOf(u8, out.written(), "\\\"]; é") != null);
    out.clearRetainingCapacity();
    try geode.query_result_accumulator.outputMermaidFormatFromRows(a, rows.items, &out.writer);
    try expectClean("Mermaid", out.written());
    try testing.expectEqualStrings("flowchart LR\n  n7[\"P<br/>x\u{fffd}[2J\u{fffd}K<br/>  evil --&gt; y#35;quot;&quot;]; é\"]\n", out.written());
}

test "appsec: a value's doubled quote stays doubled in JSON" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try geode.execution.writeValue(gpa, &out.writer, .{ .Str = "a''b" });
    try testing.expectEqualStrings("\"a''b\"", out.written());
}
