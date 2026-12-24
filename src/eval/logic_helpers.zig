// CANARY: REQ=REQ-REFACTOR-EVAL-001; FEATURE="EvalRefactoring"; ASPECT=LogicHelpers; STATUS=TESTED; OWNER=refactor; UPDATED=2026-01-30
/// Logic and regex helper functions extracted from eval.zig
/// Contains three-valued logic, regex matching, and pattern helpers
const std = @import("std");
const value_types = @import("../value_types.zig");
const Value = value_types.Value;
const EvalError = value_types.EvalError;
const read_budget = @import("../read_budget.zig");

// ============================================================================
// Three-valued Logic Functions
// ============================================================================

pub fn and3(a: Value, b: Value) Value {
    // Three-valued logic for AND: true ∧ x = x; false ∧ x = false; null ∧ true = null; null ∧ false = false; null ∧ null = null
    if (a == .Bool and !a.Bool) return .{ .Bool = false };
    if (b == .Bool and !b.Bool) return .{ .Bool = false };
    if (a == .Bool and a.Bool and b == .Bool) return .{ .Bool = b.Bool };
    if (b == .Bool and b.Bool and a == .Bool) return .{ .Bool = a.Bool };
    if (a == .Null or b == .Null) return Value{ .Null = {} };
    // Non-bool values treated as false for now
    return .{ .Bool = false };
}

pub fn or3(a: Value, b: Value) Value {
    // Three-valued logic for OR: true ∨ x = true; false ∨ x = x; null ∨ true = true; null ∨ false = null; null ∨ null = null
    if (a == .Bool and a.Bool) return .{ .Bool = true };
    if (b == .Bool and b.Bool) return .{ .Bool = true };
    if (a == .Bool and !a.Bool and b == .Bool) return .{ .Bool = b.Bool };
    if (b == .Bool and !b.Bool and a == .Bool) return .{ .Bool = a.Bool };
    if (a == .Null or b == .Null) return Value{ .Null = {} };
    return .{ .Bool = false };
}

pub fn xor3(a: Value, b: Value) Value {
    // Three-valued logic for XOR: returns true when exactly one operand is true
    // null XOR anything = null
    if (a == .Null or b == .Null) return Value{ .Null = {} };

    // Both must be Bool for XOR to work
    if (a == .Bool and b == .Bool) {
        return .{ .Bool = a.Bool != b.Bool };
    }

    // Non-bool values treated as false
    return .{ .Bool = false };
}

// ============================================================================
// Regex Helper Functions
// ============================================================================

pub fn regexEatEsc(pat: []const u8, idx: *usize) ?u8 {
    if (idx.* >= pat.len) return null;
    const c = pat[idx.*];
    idx.* += 1;
    return c;
}

pub fn regexMatchClass(ch: u8, pat: []const u8, idx: *usize) bool {
    var i = idx.*;
    var neg = false;
    if (i < pat.len and pat[i] == '^') {
        neg = true;
        i += 1;
    }
    var hit = false;
    while (i < pat.len and pat[i] != ']') : (i += 1) {
        if (i + 2 < pat.len and pat[i + 1] == '-') {
            const start = pat[i];
            const endc = pat[i + 2];
            if (start <= ch and ch <= endc) hit = true;
            i += 2;
            continue;
        }
        if (pat[i] == ch) hit = true;
    }
    idx.* = i; // now at closing ']' (or end)
    return if (neg) !hit else hit;
}

// CANARY: REQ=REQ-APPSEC-REGEX-LINEAR; FEATURE="RegexMatching"; ASPECT=NoBacktracking; STATUS=TESTED; TEST=tests/test_appsec_hostile_values.zig; OWNER=security; UPDATED=2026-12-22
/// The longest pattern `=~` takes.
pub const max_pattern_len = 4096;

/// Whether `s` matches the pattern: ^, $, ., .*, [..], [..]*, [..]+, \\
/// escapes, and ? after any one of those that reads one byte (no
/// alternation; a * or + after a plain byte is that byte).
///
/// The matcher keeps the set of places in `s` the pattern read so far can end
/// at, so its work is the length of the pattern times that of the string. The
/// matcher before it recursed: a pattern of `.*` runs took exponential time,
/// and a long one overflowed the stack and aborted the server.
pub fn matchSimplePattern(allocator: std.mem.Allocator, s: []const u8, pattern: []const u8) EvalError!bool {
    if (pattern.len > max_pattern_len) return EvalError.InvalidArgs;
    if (pattern.len == 0) return s.len == 0; // empty pattern matches empty string only
    var p = pattern;
    const anchor_start = p[0] == '^';
    if (anchor_start) p = p[1..];
    const anchor_end = p.len > 0 and p[p.len - 1] == '$';
    if (anchor_end) p = p[0 .. p.len - 1];

    // at[i]: the pattern so far matches some text that ends before s[i].
    const at = try allocator.alloc(bool, s.len + 1);
    defer allocator.free(at);
    @memset(at, !anchor_start);
    at[0] = true;

    var i: usize = 0;
    while (i < p.len) {
        try read_budget.check();
        var one: ByteSet = .initEmpty();
        var repeats = false; // the item may be followed by * or +
        switch (p[i]) {
            '.' => {
                one = .initFull();
                i += 1;
                repeats = i < p.len and p[i] == '*';
            },
            '[' => {
                const close = std.mem.indexOfScalarPos(u8, p, i + 1, ']') orelse return false;
                for (0..256) |c| {
                    var idx = i + 1;
                    one.setValue(c, regexMatchClass(@intCast(c), p, &idx));
                }
                i = close + 1;
                repeats = i < p.len and (p[i] == '*' or p[i] == '+');
            },
            '\\' => {
                i += 1;
                one.set(regexEatEsc(p, &i) orelse return false);
            },
            '?' => return false,
            else => |c| {
                one.set(c);
                i += 1;
            },
        }
        if (repeats) {
            if (p[i] == '+') step(at, s, one, false);
            for (s, 0..) |c, k| {
                if (at[k] and one.isSet(c)) at[k + 1] = true;
            }
            i += 1;
        } else if (i < p.len and p[i] == '?') {
            step(at, s, one, true);
            i += 1;
        } else step(at, s, one, false);
    }
    if (anchor_end) return at[s.len];
    return std.mem.indexOfScalar(bool, at, true) != null;
}

const ByteSet = std.StaticBitSet(256);

/// Read one byte of `one`, or, when it is `optional`, none.
fn step(at: []bool, s: []const u8, one: ByteSet, optional: bool) void {
    var k = s.len;
    while (k > 0) : (k -= 1) at[k] = (at[k - 1] and one.isSet(s[k - 1])) or (optional and at[k]);
    at[0] = optional and at[0];
}
