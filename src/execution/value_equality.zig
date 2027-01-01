// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2024-2025 CodePros

//! Whether two values are equal, as the executor compares them
//! (`execution.valuesEqual`; MERGE and an inline property map among others).
//!
//! SONNY-2806 (round 8): moved out of execution.zig, unchanged, so the
//! storage adapter (its multi-property MERGE compares stored values this way)
//! and `stored_property_equality` no longer import the executor for it.
//! It needs only the value types and value_order.

const std = @import("std");
const value_types = @import("../value_types.zig");
const value_order = @import("value_order.zig");
const property_codec = @import("../property_value_codec.zig");
const ExtValue = @import("../eval_extended.zig").ExtValue;
const canonical_string = @import("../unicode/canonical_string.zig");

const Value = value_types.Value;

pub fn valuesEqual(a: Value, b: Value) bool {
    // Handle nulls
    if (a == .Null and b == .Null) return true;
    if (a == .Null or b == .Null) return false;

    // Compare same types
    if (a == .Int and b == .Int) return a.Int == b.Int;
    if (a == .Bool and b == .Bool) return a.Bool == b.Bool;
    // SONNY-3055: strings by their NFC forms, as `=` compares them.
    if (a == .Str and b == .Str) return canonical_string.eqlNoAlloc(a.Str, b.Str);

    // SONNY-2769 (round 5): two numbers are equal when their exact values
    // are (value_order, the identity GROUP BY and DISTINCT key them by): 1.5
    // equals 1.50, and 1 equals 1.0. The decimal arm aligned the scales in
    // i128 (`multiplier *= 10`, `coeff * multiplier`), which overflowed and
    // aborted the server past 10^38: an inline property map
    // (`MATCH (n:T {x: <a scale-40 decimal>})`) and MERGE reached it.
    if (value_order.numberOf(a)) |na| {
        if (value_order.numberOf(b)) |nb| return value_order.compareNumbers(na, nb) == 0;
    }

    // Node and Edge comparison by pointer
    if (a == .Node and b == .Node) return a.Node == b.Node;
    if (a == .Edge and b == .Edge) return a.Edge == b.Edge;

    // List comparison (element by element)
    if (a == .List and b == .List) {
        if (a.List.len != b.List.len) return false;
        for (a.List, b.List) |av, bv| {
            if (!valuesEqual(av, bv)) return false;
        }
        return true;
    }

    // CANARY: REQ=REQ-SONNY-6433-MERGE-KEYS; FEATURE="MergeStatement"; ASPECT=ListKeyByValue; STATUS=TESTED; TEST=tests/test_sonny6433_merge_keys.zig; OWNER=engine; UPDATED=2026-11-12
    // SONNY-6433: a stored list reads back as an extended list
    // (`ExtValue.List`), while a list literal or parameter is a `Value.List`;
    // the two never compared equal, so `MERGE (n:L {k: [1, 2]})` created a
    // duplicate on every run and an inline `{k: [1, 2]}` matched nothing.
    // Lists are equal when their elements are, in order (ISO/IEC 39075:2024
    // 19.3 <comparison predicate>, list value equality).
    if (a == .List and b == .ExtValue and b.ExtValue == .List) return listEqualsExtList(a.List, b.ExtValue.List);
    if (b == .List and a == .ExtValue and a.ExtValue == .List) return listEqualsExtList(b.List, a.ExtValue.List);

    // String types
    if (a == .Char and b == .Char) return canonical_string.eqlNoAlloc(a.Char.data, b.Char.data);
    if (a == .Varchar and b == .Varchar) return canonical_string.eqlNoAlloc(a.Varchar.data, b.Varchar.data);
    if (a == .Text and b == .Text) return canonical_string.eqlNoAlloc(a.Text, b.Text);
    if (a == .Bytea and b == .Bytea) return std.mem.eql(u8, a.Bytea, b.Bytea);
    if (a == .Json and b == .Json) return std.mem.eql(u8, a.Json, b.Json);
    if (a == .Jsonb and b == .Jsonb) return std.mem.eql(u8, a.Jsonb.data, b.Jsonb.data);
    if (a == .Xml and b == .Xml) return std.mem.eql(u8, a.Xml.data, b.Xml.data);

    // Temporal and identifier types
    if (a == .Date and b == .Date) return std.meta.eql(a.Date, b.Date);
    if (a == .Time and b == .Time) return std.meta.eql(a.Time, b.Time);
    // SONNY-2675 (round 6): a zoned time by its UTC time of day and a
    // duration by its months and day-to-second length, as `=` and GROUP BY
    // compare them (`{v: duration('PT24H')}` missed a stored P1D, and MERGE
    // duplicated it). A zoned datetime is its UTC instant already.
    if (a == .TimeTZ and b == .TimeTZ) return a.TimeTZ.utcMicros() == b.TimeTZ.utcMicros();
    if (a == .Timestamp and b == .Timestamp) return std.meta.eql(a.Timestamp, b.Timestamp);
    if (a == .TimestampTZ and b == .TimestampTZ) return std.meta.eql(a.TimestampTZ, b.TimestampTZ);
    if (a == .Interval and b == .Interval) return a.Interval.eql(b.Interval);
    if (a == .UUID and b == .UUID) return std.meta.eql(a.UUID, b.UUID);
    if (a == .Enum and b == .Enum) return std.meta.eql(a.Enum, b.Enum);
    if (a == .IntRange and b == .IntRange) return std.meta.eql(a.IntRange, b.IntRange);

    if (a == .BitString and b == .BitString) {
        return a.BitString.bit_length == b.BitString.bit_length and
            std.mem.eql(u8, a.BitString.bytes, b.BitString.bytes);
    }
    if (a == .VarBit and b == .VarBit) {
        return a.VarBit.bit_length == b.VarBit.bit_length and
            std.mem.eql(u8, a.VarBit.bytes, b.VarBit.bytes);
    }

    if (a == .Url and b == .Url) {
        return std.mem.eql(u8, a.Url.scheme, b.Url.scheme) and
            std.mem.eql(u8, a.Url.host, b.Url.host) and
            a.Url.port == b.Url.port and
            std.mem.eql(u8, a.Url.path, b.Url.path) and
            ((a.Url.query == null and b.Url.query == null) or
                (a.Url.query != null and b.Url.query != null and std.mem.eql(u8, a.Url.query.?, b.Url.query.?))) and
            ((a.Url.fragment == null and b.Url.fragment == null) or
                (a.Url.fragment != null and b.Url.fragment != null and std.mem.eql(u8, a.Url.fragment.?, b.Url.fragment.?)));
    }

    if (a == .Domain and b == .Domain) {
        if (a.Domain.labels.len != b.Domain.labels.len) return false;
        for (a.Domain.labels, b.Domain.labels) |lhs, rhs| {
            if (!std.mem.eql(u8, lhs, rhs)) return false;
        }
        return true;
    }

    if (a == .ExtValue and b == .ExtValue) return value_types.eqExtValues(a.ExtValue, b.ExtValue);

    // For other types, default to false (different types or unsupported comparison)
    return false;
}

fn listEqualsExtList(values: []const Value, ext: []const ExtValue) bool {
    if (values.len != ext.len) return false;
    for (values, ext) |v, e| {
        if (!valuesEqual(v, property_codec.extValueToValue(e))) return false;
    }
    return true;
}

// CANARY: REQ=REQ-AUDIT-QR3-KEY-HASH; FEATURE="ConstraintEnforcement"; ASPECT=EqualValuesHashAlike; STATUS=TESTED; TEST=tests/test_audit_txn_claims.zig; OWNER=engine; UPDATED=2026-12-22
/// Adds `v` to `h`. Values `valuesEqual` calls equal add the same; a type with
/// a rule of its own there needs it here too. Text is hashed where it is,
/// however long; one that is not in NFC allocates its canonical form.
pub fn hashValue(h: *std.hash.Wyhash, v: Value) error{OutOfMemory}!void {
    return hashIn(h, v, false);
}

fn hashIn(h: *std.hash.Wyhash, v: Value, in_list: bool) error{OutOfMemory}!void {
    if (value_order.numberOf(v)) |n| return hashNumber(h, n);
    switch (v) {
        // Every string type, and each type below, tells itself apart.
        .Str => |s| return hashText(h, s),
        .Text => |s| return hashText(h, s),
        .Char => |c| return hashText(h, c.data),
        .Varchar => |c| return hashText(h, c.data),
        .List => |items| {
            hashTag(h, .List, items.len);
            for (items) |x| try hashIn(h, x, true);
            return;
        },
        .ExtValue => |e| return hashExt(h, e),
        else => std.hash.autoHash(h, std.meta.activeTag(v)),
    }
    switch (v) {
        .Null, .Path, .Map => {},
        .Node => |n| std.hash.autoHash(h, n.id),
        .Edge => |e| std.hash.autoHash(h, e.id),
        .Bool => |b| std.hash.autoHash(h, b),
        .Bytea, .Json => |b| hashBytes(h, b),
        .Jsonb => |j| hashBytes(h, j.data),
        .Xml => |x| hashBytes(h, x.data),
        .Date => |d| std.hash.autoHash(h, d.days_since_epoch),
        .Time => |t| std.hash.autoHash(h, t.micros_since_midnight),
        .TimeTZ => |t| std.hash.autoHash(h, t.utcMicros()),
        .Timestamp => |t| std.hash.autoHash(h, t.micros_since_epoch),
        .TimestampTZ => |t| std.hash.autoHash(h, t.micros_since_epoch_utc),
        .Interval => |i| {
            std.hash.autoHash(h, i.months);
            std.hash.autoHash(h, i.dayTimeMicros());
        },
        .UUID => |u| h.update(&u.bytes),
        .Enum => |e| std.hash.autoHash(h, .{ e.type_id, e.value_ordinal }),
        .IntRange => |r| std.hash.autoHash(h, .{ r.lower, r.upper, r.bounds }),
        .BitString, .VarBit => |b| {
            std.hash.autoHash(h, b.bit_length);
            hashBytes(h, b.bytes);
        },
        .Url => |u| {
            hashBytes(h, u.scheme);
            hashBytes(h, u.host);
            std.hash.autoHash(h, u.port);
            // `eqExtValues`, which compares list elements, stops here.
            if (in_list) return;
            hashBytes(h, u.path);
            for ([_]?[]const u8{ u.query, u.fragment }) |part| {
                std.hash.autoHash(h, part != null);
                if (part) |b| hashBytes(h, b);
            }
        },
        .Domain => |d| {
            std.hash.autoHash(h, d.labels.len);
            for (d.labels) |l| hashBytes(h, l);
        },
        .Str, .Text, .Char, .Varchar, .List, .ExtValue => unreachable,
        .Int, .SmallInt, .BigInt, .Real, .Double, .Decimal => unreachable,
    }
}

/// As `value_types.eqExtValues` compares them.
fn hashExt(h: *std.hash.Wyhash, e: ExtValue) error{OutOfMemory}!void {
    switch (e) {
        .List => |items| {
            hashTag(h, .List, items.len);
            for (items) |x| try hashIn(h, property_codec.extValueToValue(x), true);
            return;
        },
        else => std.hash.autoHash(h, std.meta.activeTag(e)),
    }
    switch (e) {
        .IpAddr => |a| hashAddr(h, a),
        .Subnet => |s| {
            std.hash.autoHash(h, s.prefix_len);
            hashAddr(h, s.addr);
        },
        .Mac => |m| h.update(&m.bytes),
        .Hash => |x| {
            std.hash.autoHash(h, x.alg);
            hashBytes(h, x.digest);
        },
        .Currency => |c| h.update(&c.code),
        .LanguageTag => |t| hashBytes(h, t.tag),
        .LatLon => |l| hashFloats(h, &.{ l.lat, l.lon }),
        .LatLonAlt => |l| hashFloats(h, &.{ l.lat, l.lon, l.alt }),
        .Geometry => |g| hashBytes(h, g.wkb),
        .Temperature => |t| hashFloats(h, &.{t.value_K}),
        .Pressure => |p| hashFloats(h, &.{p.value_Pa}),
        .VectorF32 => |x| {
            std.hash.autoHash(h, x.data.len);
            for (x.data) |f| hashFloats(h, &.{f});
        },
        .VectorI32 => |x| hashBytes(h, std.mem.sliceAsBytes(x.data)),
        .Array => |a| {
            std.hash.autoHash(h, a.elem_type);
            hashBytes(h, a.data);
        },
        // `extValueToValue` made a `Value` of any other.
        else => {},
    }
}

fn hashTag(h: *std.hash.Wyhash, tag: std.meta.Tag(Value), len: usize) void {
    std.hash.autoHash(h, tag);
    std.hash.autoHash(h, len);
}

fn hashBytes(h: *std.hash.Wyhash, b: []const u8) void {
    std.hash.autoHash(h, b.len);
    h.update(b);
}

fn hashText(h: *std.hash.Wyhash, s: []const u8) error{OutOfMemory}!void {
    const c = try canonical_string.canonical(std.heap.smp_allocator, s);
    defer c.deinit(std.heap.smp_allocator);
    std.hash.autoHash(h, std.meta.Tag(Value).Str);
    hashBytes(h, c.bytes);
}

fn hashNumber(h: *std.hash.Wyhash, n: value_order.Number) void {
    var buf: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    value_order.writeNumberKey(&w, n) catch unreachable;
    h.update(w.buffered());
}

fn hashFloats(h: *std.hash.Wyhash, floats: []const f64) void {
    for (floats) |f| hashNumber(h, .{ .float = f });
}

fn hashAddr(h: *std.hash.Wyhash, addr: anytype) void {
    switch (addr) {
        inline else => |a| hashBytes(h, &a),
    }
}
