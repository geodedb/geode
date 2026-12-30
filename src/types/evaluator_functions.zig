const std = @import("std");
const decimal_text = @import("decimal_text.zig");

const builtin = @import("builtin");
const heap = @import("../storage/heap.zig");
const Value = heap.Value;
const decimal128 = @import("decimal128.zig");
const narrowing = @import("narrowing.zig");
const datetime = @import("datetime.zig");
const jsonb = @import("jsonb.zig");
const xml = @import("xml.zig");
const url = @import("url.zig");
const uuid = @import("uuid");
const arrays = @import("arrays.zig");
const bitstring = @import("bitstring.zig");
const range = @import("range.zig");
const network = @import("network.zig");
const vector = @import("vector.zig");
const geographic = @import("geographic.zig");
const cryptographic = @import("cryptographic.zig");

// Zig 0.16 removed std.posix.getrandom. Use Linux syscall or libc fallback.
fn getRandomBytes(buf: []u8) void {
    if (comptime builtin.os.tag == .linux) {
        var filled: usize = 0;
        while (filled < buf.len) {
            const rc = std.os.linux.getrandom(buf[filled..].ptr, buf.len - filled, 0);
            if (@as(isize, @bitCast(rc)) < 0) {
                @memset(buf[filled..], 0);
                return;
            }
            filled += rc;
        }
    } else {
        // macOS / BSD: arc4random_buf is always available and returns void.
        std.c.arc4random_buf(buf.ptr, buf.len);
    }
}

// Zig 0.16 removed std.time clock wrappers.
// These helpers use clock_gettime via the Linux vDSO or libc fallback.
fn clockGetRealtimeSpec() std.posix.timespec {
    var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
    if (comptime builtin.os.tag == .linux) {
        const rc = std.os.linux.clock_gettime(.REALTIME, &ts);
        if (rc != 0) return .{ .sec = 0, .nsec = 0 };
    } else {
        const rc = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
        if (rc != 0) return .{ .sec = 0, .nsec = 0 };
    }
    return ts;
}

fn timestampSeconds() i64 {
    return @as(i64, clockGetRealtimeSpec().sec);
}

fn microTimestamp() i64 {
    const ts = clockGetRealtimeSpec();
    return @as(i64, ts.sec) * 1_000_000 + @divTrunc(@as(i64, ts.nsec), 1_000);
}

pub const EvaluatorError = error{
    TypeMismatch,
    DivisionByZero,
    Overflow,
    InvalidFormat,
    InvalidInput,
    OutOfMemory,
    CharLengthExceeded,
    HexFormatError,
    JsonInvalid,
    XmlNotWellFormed,
    UrlParseError,
    DomainSyntaxError,
    UuidParseError,
    EnumTypeError,
    EnumValueError,
    IndexOutOfBounds,
    BitParseError,
    RangeBoundsError,
    FloatNaN,
    TimeParse,
    DecimalOverflow,
    DecimalDivZero,
    IdnaError,
    // CANARY: REQ=REQ-ENG-3922-VECTOR-DIM-GUARD; FEATURE="VectorF32"; ASPECT=OverCapErrorIdentity; STATUS=TESTED; TEST=tests/test_eng3922_dim_guard.zig; OWNER=eval; UPDATED=2026-08-29
    // ENG-3922(b): more than 65535 elements — the u16 `dim` cap. A documented
    // resource limit, NOT a malformed literal, and it needs its own identity all
    // the way to the wire (SQLSTATE 54000 program_limit_exceeded).
    VectorTooLarge,
};

// First-class type constructors
pub fn IpAddr(allocator: std.mem.Allocator, text: []const u8) EvaluatorError!Value {
    _ = allocator;
    const ip = network.IpAddr.parse(text) catch return EvaluatorError.InvalidFormat;
    const heap_ip: heap.IpAddr = switch (ip) {
        .v4 => |v4| .{ .v4 = v4.octets },
        .v6 => |v6| .{ .v6 = v6.octets },
    };
    return Value{ .IpAddr = heap_ip };
}

pub fn Subnet(allocator: std.mem.Allocator, text: []const u8) EvaluatorError!Value {
    _ = allocator;
    const subnet = network.Subnet.parse(text) catch return EvaluatorError.InvalidFormat;
    const heap_addr: heap.IpAddr = switch (subnet.network) {
        .v4 => |v4| .{ .v4 = v4.octets },
        .v6 => |v6| .{ .v6 = v6.octets },
    };
    return Value{ .Subnet = .{ .addr = heap_addr, .prefix_len = subnet.prefix_len } };
}

pub fn Mac(allocator: std.mem.Allocator, text: []const u8) EvaluatorError!Value {
    _ = allocator;
    const mac = network.Mac.parse(text) catch return EvaluatorError.InvalidFormat;
    return Value{ .Mac = .{ .bytes = mac.octets } };
}

pub fn Hash(allocator: std.mem.Allocator, alg: []const u8, hex: []const u8) EvaluatorError!Value {
    const alg_enum = if (std.mem.eql(u8, alg, "SHA3-256"))
        heap.HashAlg.SHA3_256
    else if (std.mem.eql(u8, alg, "SHA3-512"))
        heap.HashAlg.SHA3_512
    else if (std.mem.eql(u8, alg, "BLAKE3"))
        heap.HashAlg.BLAKE3
    else if (std.mem.eql(u8, alg, "BLAKE2b-256"))
        heap.HashAlg.BLAKE2B_256
    else if (std.mem.eql(u8, alg, "BLAKE2b-512"))
        heap.HashAlg.BLAKE2B_512
    else if (std.mem.eql(u8, alg, "BLAKE2s-256"))
        heap.HashAlg.BLAKE2S_256
    else if (std.mem.eql(u8, alg, "Argon2id"))
        heap.HashAlg.ARGON2ID
    else
        return EvaluatorError.InvalidFormat;

    const expected_len: usize = switch (alg_enum) {
        .SHA3_256 => 32,
        .SHA3_512 => 64,
        .BLAKE3 => 32,
        .BLAKE2B_256 => 32,
        .BLAKE2B_512 => 64,
        .BLAKE2S_256 => 32,
        .ARGON2ID => 32,
    };

    if (hex.len != expected_len * 2) return EvaluatorError.InvalidFormat;

    const digest = try allocator.alloc(u8, expected_len);
    for (0..expected_len) |i| {
        const hi = std.fmt.charToDigit(hex[i * 2], 16) catch return EvaluatorError.HexFormatError;
        const lo = std.fmt.charToDigit(hex[i * 2 + 1], 16) catch return EvaluatorError.HexFormatError;
        digest[i] = (hi << 4) | lo;
    }

    return Value{ .Hash = .{ .alg = alg_enum, .digest = digest } };
}

pub fn Currency(text: []const u8) EvaluatorError!Value {
    if (text.len != 3) return EvaluatorError.InvalidFormat;
    var code: [3]u8 = undefined;
    for (text, 0..) |c, i| {
        code[i] = std.ascii.toUpper(c);
    }
    return Value{ .Currency = .{ .code = code } };
}

pub fn LanguageTag(allocator: std.mem.Allocator, text: []const u8) EvaluatorError!Value {
    // Simple canonicalization: language lowercase, region uppercase
    var canonical = try allocator.alloc(u8, text.len);
    var i: usize = 0;
    var in_region = false;
    for (text) |c| {
        if (c == '-' or c == '_') {
            canonical[i] = '-';
            in_region = true;
        } else if (in_region) {
            canonical[i] = std.ascii.toUpper(c);
        } else {
            canonical[i] = std.ascii.toLower(c);
        }
        i += 1;
    }
    return Value{ .LanguageTag = .{ .tag = canonical } };
}

pub fn LatLon(lat: f64, lon: f64) EvaluatorError!Value {
    if (std.math.isNan(lat) or std.math.isNan(lon)) return EvaluatorError.FloatNaN;
    if (std.math.isInf(lat) or std.math.isInf(lon)) return EvaluatorError.FloatNaN;
    return Value{ .LatLon = .{ .lat = lat, .lon = lon } };
}

pub fn LatLonAlt(lat: f64, lon: f64, alt: f64, ref: []const u8) EvaluatorError!Value {
    if (std.math.isNan(lat) or std.math.isNan(lon) or std.math.isNan(alt)) return EvaluatorError.FloatNaN;
    if (std.math.isInf(lat) or std.math.isInf(lon) or std.math.isInf(alt)) return EvaluatorError.FloatNaN;
    const alt_ref = if (std.mem.eql(u8, ref, "ellipsoid"))
        heap.AltRef.ellipsoid
    else if (std.mem.eql(u8, ref, "geoid"))
        heap.AltRef.geoid
    else
        return EvaluatorError.InvalidFormat;
    return Value{ .LatLonAlt = .{ .lat = lat, .lon = lon, .alt = alt, .ref = alt_ref } };
}

// CANARY: REQ=REQ-GQL-SPATIAL-002; FEATURE="WktToWkb"; ASPECT=Constructor; STATUS=TESTED; TEST=tests/test_gap0877_advanced_types.zig; OWNER=types; UPDATED=2026-06-11
// GAP-0877: previously stored the raw WKT bytes as a "WKB placeholder", which
// broke every WKB consumer (st_contains/st_intersects/st_aswkt, R-tree
// geometry indexing). Now parses WKT into real WKB; unparseable WKT is a
// stable InvalidFormat error, never silently-wrong bytes.
pub fn GeometryFromText(allocator: std.mem.Allocator, wkt_text: []const u8) EvaluatorError!Value {
    const wkt = @import("wkt.zig");
    const wkb = wkt.parseWktToWkb(allocator, wkt_text) catch |err| switch (err) {
        error.OutOfMemory => return EvaluatorError.OutOfMemory,
        else => return EvaluatorError.InvalidFormat,
    };
    return Value{ .Geometry = .{ .wkb = wkb } };
}

pub fn Temperature(value: f64, unit: []const u8) EvaluatorError!Value {
    if (std.math.isNan(value) or std.math.isInf(value)) return EvaluatorError.FloatNaN;
    const unit_enum = if (std.mem.eql(u8, unit, "K"))
        heap.TempUnit.K
    else if (std.mem.eql(u8, unit, "C"))
        heap.TempUnit.C
    else if (std.mem.eql(u8, unit, "F"))
        heap.TempUnit.F
    else
        return EvaluatorError.InvalidFormat;

    // Convert to Kelvin for canonical storage
    const value_K = switch (unit_enum) {
        .K => value,
        .C => value + 273.15,
        .F => (value - 32.0) * 5.0 / 9.0 + 273.15,
    };

    return Value{ .Temperature = .{ .value_K = value_K, .unit_in = unit_enum } };
}

pub fn Pressure(value: f64, unit: []const u8) EvaluatorError!Value {
    if (std.math.isNan(value) or std.math.isInf(value)) return EvaluatorError.FloatNaN;
    const unit_enum = if (std.mem.eql(u8, unit, "Pa"))
        heap.PressureUnit.Pa
    else if (std.mem.eql(u8, unit, "kPa"))
        heap.PressureUnit.kPa
    else if (std.mem.eql(u8, unit, "bar"))
        heap.PressureUnit.bar
    else if (std.mem.eql(u8, unit, "atm"))
        heap.PressureUnit.atm
    else
        return EvaluatorError.InvalidFormat;

    // Convert to Pascals for canonical storage
    const value_Pa = switch (unit_enum) {
        .Pa => value,
        .kPa => value * 1000.0,
        .bar => value * 100000.0,
        .atm => value * 101325.0,
    };

    return Value{ .Pressure = .{ .value_Pa = value_Pa, .unit_in = unit_enum } };
}

pub fn Vector(allocator: std.mem.Allocator, values: []const f32) EvaluatorError!Value {
    // ENG-3922(c) P0: `dim` is a u16 — an unchecked `@intCast(values.len)` is an
    // integer-overflow panic above 65535, not an error.
    if (values.len > std.math.maxInt(u16)) return EvaluatorError.VectorTooLarge;
    for (values) |v| {
        if (std.math.isNan(v) or std.math.isInf(v)) return EvaluatorError.FloatNaN;
    }
    const data = try allocator.dupe(f32, values);
    return Value{ .VectorF32 = .{ .dim = @intCast(values.len), .data = data } };
}

// Advanced Type Constructors
// CANARY: REQ=REQ-ENG-3922-VECTOR-DIM-GUARD; FEATURE="VectorF32"; ASPECT=OverCapErrorIdentity; STATUS=TESTED; TEST=tests/test_eng3922_dim_guard.zig; OWNER=eval; UPDATED=2026-08-29
// ENG-3922(b): `vector.VectorF32.fromString` raises a perfectly good
// `error.VectorTooLarge` (src/types/vector.zig:53, :354). Collapsing it into
// `InvalidFormat` here was the first of two launderings that ended with the
// client being told 58000 "internal system error" for a limit they crossed.
pub fn VectorF32(allocator: std.mem.Allocator, text: []const u8) EvaluatorError!Value {
    const vec = vector.VectorF32.fromString(text, allocator) catch |err| switch (err) {
        error.VectorTooLarge => return EvaluatorError.VectorTooLarge,
        else => return EvaluatorError.InvalidFormat,
    };
    return Value{ .VectorF32 = .{ .dim = vec.dim, .data = vec.data } };
}

pub fn VectorI32(allocator: std.mem.Allocator, text: []const u8) EvaluatorError!Value {
    const vec = vector.VectorI32.fromString(text, allocator) catch |err| switch (err) {
        error.VectorTooLarge => return EvaluatorError.VectorTooLarge,
        else => return EvaluatorError.InvalidFormat,
    };
    return Value{ .VectorI32 = .{ .dim = vec.dim, .data = vec.data } };
}

pub fn LatLonFromString(allocator: std.mem.Allocator, text: []const u8) EvaluatorError!Value {
    _ = allocator;
    const coord = geographic.latLonFromString(text) catch return EvaluatorError.InvalidFormat;
    return Value{ .LatLon = .{ .lat = coord.lat, .lon = coord.lon } };
}

pub fn LatLonAltFromString(allocator: std.mem.Allocator, text: []const u8) EvaluatorError!Value {
    _ = allocator;
    const coord = geographic.latLonAltFromString(text) catch return EvaluatorError.InvalidFormat;
    return Value{ .LatLonAlt = .{ .lat = coord.lat, .lon = coord.lon, .alt = coord.alt, .ref = .ellipsoid } };
}

pub fn GeoPoint(allocator: std.mem.Allocator, text: []const u8) EvaluatorError!Value {
    _ = allocator;
    const point = geographic.GeoPoint.parse(text) catch return EvaluatorError.InvalidFormat;
    return Value{ .GeoPoint = point };
}

pub fn Signature(allocator: std.mem.Allocator, text: []const u8) EvaluatorError!Value {
    const sig = cryptographic.Signature.fromString(text, allocator) catch return EvaluatorError.InvalidFormat;
    return Value{ .Signature = sig };
}

// Additional data type constructors
pub fn SmallInt(val: Value) EvaluatorError!Value {
    return switch (val) {
        .Int => |i| {
            if (i < std.math.minInt(i16) or i > std.math.maxInt(i16)) return EvaluatorError.Overflow;
            return Value{ .SmallInt = @intCast(i) };
        },
        .SmallInt => val,
        else => EvaluatorError.TypeMismatch,
    };
}

pub fn BigInt(val: Value) EvaluatorError!Value {
    return switch (val) {
        .Int => |i| Value{ .BigInt = i },
        .SmallInt => |i| Value{ .BigInt = i },
        .BigInt => val,
        else => EvaluatorError.TypeMismatch,
    };
}

pub fn Real(val: Value) EvaluatorError!Value {
    return switch (val) {
        .Int => |i| Value{ .Real = @floatFromInt(i) },
        .SmallInt => |i| Value{ .Real = @floatFromInt(i) },
        .BigInt => |i| Value{ .Real = @floatFromInt(i) },
        .Real => val,
        .Double => |d| {
            if (d > std.math.floatMax(f32) or d < -std.math.floatMax(f32)) return EvaluatorError.Overflow;
            return Value{ .Real = @floatCast(d) };
        },
        else => EvaluatorError.TypeMismatch,
    };
}

pub fn Double(val: Value) EvaluatorError!Value {
    return switch (val) {
        .Int => |i| Value{ .Double = @floatFromInt(i) },
        .SmallInt => |i| Value{ .Double = @floatFromInt(i) },
        .BigInt => |i| Value{ .Double = @floatFromInt(i) },
        .Real => |f| Value{ .Double = f },
        .Double => val,
        else => EvaluatorError.TypeMismatch,
    };
}

pub fn Decimal(allocator: std.mem.Allocator, value_str: []const u8, scale_val: ?i16) EvaluatorError!Value {
    _ = allocator;
    const dec = decimal128.Decimal128.fromStr(value_str) catch |err| return switch (err) {
        error.Overflow => EvaluatorError.DecimalOverflow,
        else => EvaluatorError.InvalidFormat,
    };
    const final_scale = scale_val orelse dec.scale;
    // SONNY-2769: a query's decimal has a scale of 0..255; a negative or
    // larger one aborted the server when the value was converted (`@intCast`
    // to u8).
    if (final_scale < 0 or final_scale > std.math.maxInt(u8)) return EvaluatorError.DecimalOverflow;
    const rounded = dec.roundHalfEven(final_scale) catch return EvaluatorError.DecimalOverflow;
    return Value{ .Decimal128 = rounded };
}

pub fn Char(allocator: std.mem.Allocator, text: []const u8, n: u16) EvaluatorError!Value {
    _ = allocator;
    if ((std.unicode.utf8CountCodepoints(text) catch return EvaluatorError.InvalidFormat) > n) {
        return EvaluatorError.CharLengthExceeded;
    }
    return Value{ .Char = .{ .data = text, .n = n } };
}

pub fn Varchar(allocator: std.mem.Allocator, text: []const u8, n: u16) EvaluatorError!Value {
    _ = allocator;
    if ((std.unicode.utf8CountCodepoints(text) catch return EvaluatorError.InvalidFormat) > n) {
        return EvaluatorError.CharLengthExceeded;
    }
    return Value{ .Varchar = .{ .data = text, .n = n } };
}

pub fn Text(text: []const u8) Value {
    return Value{ .Text = text };
}

pub fn Date(date_str: []const u8) EvaluatorError!Value {
    const d = datetime.Date.fromStr(date_str) catch return EvaluatorError.TimeParse;
    return Value{ .Date = d };
}

pub fn Timestamp(ts_str: []const u8) EvaluatorError!Value {
    const ts = datetime.Timestamp.fromStr(ts_str) catch return EvaluatorError.TimeParse;
    return Value{ .Timestamp = ts };
}

pub fn TimestampTZ(ts_str: []const u8) EvaluatorError!Value {
    const tsz = datetime.TimestampTZ.fromStr(ts_str) catch return EvaluatorError.TimeParse;
    return Value{ .TimestampTZ = tsz };
}

// CANARY: REQ=REQ-SONNY-6730-TYPE-FUNCTIONS; FEATURE="BuiltinFunctions"; ASPECT=ByteaHexForms; STATUS=TESTED; TEST=tests/test_sonny6730_type_function_constructors.zig; OWNER=eval; UPDATED=2026-11-17
/// `Bytea(hex_string)` / `from_hex(str)` (docs/TYPES_AND_FUNCTIONS.md): the
/// hex digits of the value, in either case, with or without the `\x` of the
/// bytea I/O form (`\xDEADBEEF`). SONNY-6730: only the prefixed form was read,
/// so `Bytea('deadbeef')` and `from_hex('de')` were 22018. Anything else (an
/// odd digit count, a non-hex character, `0x12`) is still HexFormatError.
pub fn Bytea(allocator: std.mem.Allocator, hex_str: []const u8) EvaluatorError!Value {
    const hex_data = if (std.mem.startsWith(u8, hex_str, "\\x")) hex_str[2..] else hex_str;

    if (hex_data.len % 2 != 0) return EvaluatorError.HexFormatError;

    const bytes = try allocator.alloc(u8, hex_data.len / 2);
    errdefer allocator.free(bytes);

    for (0..bytes.len) |i| {
        const hi = std.fmt.charToDigit(hex_data[i * 2], 16) catch return EvaluatorError.HexFormatError;
        const lo = std.fmt.charToDigit(hex_data[i * 2 + 1], 16) catch return EvaluatorError.HexFormatError;
        bytes[i] = (hi << 4) | lo;
    }

    return Value{ .Bytea = bytes };
}

/// P2-3: Now accepts allocator parameter for JSON parsing
pub fn Json(allocator: std.mem.Allocator, json_str: []const u8) EvaluatorError!Value {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch return EvaluatorError.JsonInvalid;
    defer parsed.deinit();
    return Value{ .Json = json_str };
}

pub fn Jsonb(allocator: std.mem.Allocator, json_str: []const u8) EvaluatorError!Value {
    const doc = jsonb.JsonbDocument.fromString(allocator, json_str) catch return EvaluatorError.JsonInvalid;
    return Value{ .Jsonb = doc };
}

/// P2-3: Now accepts allocator parameter for XML validation
pub fn Xml(allocator: std.mem.Allocator, xml_str: []const u8) EvaluatorError!Value {
    const doc = xml.XmlDocument.fromString(allocator, xml_str) catch return EvaluatorError.XmlNotWellFormed;
    return Value{ .Xml = doc };
}

pub fn Url(allocator: std.mem.Allocator, url_str: []const u8) EvaluatorError!Value {
    const parsed_url = url.Url.fromString(allocator, url_str) catch return EvaluatorError.UrlParseError;
    return Value{ .Url = parsed_url };
}

pub fn Domain(allocator: std.mem.Allocator, domain_str: []const u8) EvaluatorError!Value {
    const domain = url.Domain.fromString(allocator, domain_str) catch return EvaluatorError.DomainSyntaxError;
    return Value{ .Domain = domain };
}

pub fn UUID(uuid_str: []const u8) EvaluatorError!Value {
    const parsed_uuid = uuid.UUID.fromString(uuid_str) catch return EvaluatorError.UuidParseError;
    return Value{ .UUID = parsed_uuid };
}

pub fn Array(allocator: std.mem.Allocator, elements: []const Value) EvaluatorError!Value {
    if (elements.len == 0) return Value{ .Array = arrays.DynamicArray{ .elem_type = .int, .data = &.{}, .allocator = allocator } };

    const first_type = elements[0];
    switch (first_type) {
        .Int, .SmallInt, .BigInt => {
            var int_vals = std.ArrayList(i64).empty;
            defer int_vals.deinit(allocator);

            for (elements) |elem| {
                const int_val = switch (elem) {
                    .Int => |i| i,
                    .SmallInt => |i| @as(i64, i),
                    .BigInt => |i| i,
                    else => return EvaluatorError.TypeMismatch,
                };
                try int_vals.append(allocator, int_val);
            }

            const array = try arrays.DynamicArray.fromInts(allocator, int_vals.items);
            return Value{ .Array = array };
        },
        else => return EvaluatorError.TypeMismatch,
    }
}

pub fn VarBit(allocator: std.mem.Allocator, bit_str: []const u8) EvaluatorError!Value {
    const bs = bitstring.BitString.fromString(allocator, bit_str) catch return EvaluatorError.BitParseError;
    return Value{ .VarBit = bs };
}

pub fn RangeValue(allocator: std.mem.Allocator, base_type: []const u8, lower_arg: ?Value, upper_arg: ?Value, bounds_str: []const u8) EvaluatorError!Value {
    _ = allocator;
    _ = base_type;

    const bounds = range.IntRange.Bounds.fromString(bounds_str) orelse return EvaluatorError.RangeBoundsError;

    // SONNY-2769: an int4 range bound past i32 is Overflow (22003); the cast
    // aborted the server.
    const lower_val = if (lower_arg) |l| switch (l) {
        .Int => |i| std.math.cast(i32, i) orelse return EvaluatorError.Overflow,
        .SmallInt => |i| @as(i32, i),
        else => return EvaluatorError.TypeMismatch,
    } else null;

    const upper_val = if (upper_arg) |u| switch (u) {
        .Int => |i| std.math.cast(i32, i) orelse return EvaluatorError.Overflow,
        .SmallInt => |i| @as(i32, i),
        else => return EvaluatorError.TypeMismatch,
    } else null;

    const r = range.IntRange.init(lower_val, upper_val, bounds) catch return EvaluatorError.RangeBoundsError;
    return Value{ .IntRange = r };
}

// Built-in functions
pub fn decimal_add(a: Value, b: Value) EvaluatorError!Value {
    const da = switch (a) {
        .Decimal128 => |d| d,
        .Int => |i| decimal128.Decimal128{ .coeff = i, .scale = 0 },
        else => return EvaluatorError.TypeMismatch,
    };
    const db = switch (b) {
        .Decimal128 => |d| d,
        .Int => |i| decimal128.Decimal128{ .coeff = i, .scale = 0 },
        else => return EvaluatorError.TypeMismatch,
    };

    const result = da.add(db) catch return EvaluatorError.DecimalOverflow;
    return Value{ .Decimal128 = result };
}

pub fn decimal_sub(a: Value, b: Value) EvaluatorError!Value {
    const da = switch (a) {
        .Decimal128 => |d| d,
        .Int => |i| decimal128.Decimal128{ .coeff = i, .scale = 0 },
        else => return EvaluatorError.TypeMismatch,
    };
    const db = switch (b) {
        .Decimal128 => |d| d,
        .Int => |i| decimal128.Decimal128{ .coeff = i, .scale = 0 },
        else => return EvaluatorError.TypeMismatch,
    };

    const result = da.sub(db) catch return EvaluatorError.DecimalOverflow;
    return Value{ .Decimal128 = result };
}

pub fn decimal_mul(a: Value, b: Value) EvaluatorError!Value {
    const da = switch (a) {
        .Decimal128 => |d| d,
        .Int => |i| decimal128.Decimal128{ .coeff = i, .scale = 0 },
        else => return EvaluatorError.TypeMismatch,
    };
    const db = switch (b) {
        .Decimal128 => |d| d,
        .Int => |i| decimal128.Decimal128{ .coeff = i, .scale = 0 },
        else => return EvaluatorError.TypeMismatch,
    };

    const result = da.mul(db) catch return EvaluatorError.DecimalOverflow;
    return Value{ .Decimal128 = result };
}

pub fn decimal_div(a: Value, b: Value) EvaluatorError!Value {
    const da = switch (a) {
        .Decimal128 => |d| d,
        .Int => |i| decimal128.Decimal128{ .coeff = i, .scale = 0 },
        else => return EvaluatorError.TypeMismatch,
    };
    const db = switch (b) {
        .Decimal128 => |d| d,
        .Int => |i| decimal128.Decimal128{ .coeff = i, .scale = 0 },
        else => return EvaluatorError.TypeMismatch,
    };

    const result = da.div(db) catch |err| switch (err) {
        decimal128.Decimal128.Error.DivisionByZero => return EvaluatorError.DecimalDivZero,
        else => return EvaluatorError.DecimalOverflow,
    };
    return Value{ .Decimal128 = result };
}

pub fn length_chars(val: Value) EvaluatorError!Value {
    const text = switch (val) {
        .Str => |s| s,
        .Text => |s| s,
        .Char => |c| c.data,
        .Varchar => |v| v.data,
        else => return EvaluatorError.TypeMismatch,
    };

    const count = std.unicode.utf8CountCodepoints(text) catch return EvaluatorError.InvalidFormat;
    return Value{ .Int = @intCast(count) };
}

pub fn trim(allocator: std.mem.Allocator, val: Value) EvaluatorError!Value {
    const text = switch (val) {
        .Str => |s| s,
        .Text => |s| s,
        .Char => |c| c.data,
        .Varchar => |v| v.data,
        else => return EvaluatorError.TypeMismatch,
    };

    const trimmed = std.mem.trim(u8, text, " ");
    const result = try allocator.dupe(u8, trimmed);
    return Value{ .Text = result };
}

pub fn lower(allocator: std.mem.Allocator, val: Value) EvaluatorError!Value {
    const text = switch (val) {
        .Str => |s| s,
        .Text => |s| s,
        .Char => |c| c.data,
        .Varchar => |v| v.data,
        else => return EvaluatorError.TypeMismatch,
    };

    const result = @import("../unicode/case_mapping.zig").convert(allocator, text, .lower) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return EvaluatorError.InvalidFormat,
    };
    return Value{ .Text = result };
}

pub fn upper(allocator: std.mem.Allocator, val: Value) EvaluatorError!Value {
    const text = switch (val) {
        .Str => |s| s,
        .Text => |s| s,
        .Char => |c| c.data,
        .Varchar => |v| v.data,
        else => return EvaluatorError.TypeMismatch,
    };

    const result = @import("../unicode/case_mapping.zig").convert(allocator, text, .upper) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return EvaluatorError.InvalidFormat,
    };
    return Value{ .Text = result };
}

pub fn now() Value {
    const ts = microTimestamp();
    return Value{ .TimestampTZ = datetime.TimestampTZ{ .micros_since_epoch_utc = ts } };
}

pub fn current_date() Value {
    const ts = timestampSeconds();
    const days = @divFloor(ts, 24 * 3600);
    return Value{ .Date = datetime.Date{ .days_since_epoch = @intCast(days) } };
}

pub fn current_time() Value {
    const ts = microTimestamp();
    const time_of_day = @rem(ts, 24 * 3600 * 1_000_000);
    return Value{ .Time = datetime.Time{ .micros_since_midnight = time_of_day } };
}

pub fn current_timestamp() Value {
    const ts = microTimestamp();
    return Value{ .TimestampTZ = datetime.TimestampTZ{ .micros_since_epoch_utc = ts } };
}

pub fn to_hex(allocator: std.mem.Allocator, val: Value) EvaluatorError!Value {
    const bytes = switch (val) {
        .Bytea => |b| b,
        else => return EvaluatorError.TypeMismatch,
    };

    const hex_str = try allocator.alloc(u8, bytes.len * 2 + 2);
    hex_str[0] = '\\';
    hex_str[1] = 'x';

    for (bytes, 0..) |byte, i| {
        const hex_chars = "0123456789ABCDEF";
        hex_str[i * 2 + 2] = hex_chars[byte >> 4];
        hex_str[i * 2 + 3] = hex_chars[byte & 0xF];
    }

    return Value{ .Text = hex_str };
}

pub fn from_hex(allocator: std.mem.Allocator, val: Value) EvaluatorError!Value {
    const text = switch (val) {
        .Str => |s| s,
        .Text => |s| s,
        else => return EvaluatorError.TypeMismatch,
    };

    return Bytea(allocator, text);
}

// CANARY: REQ=REQ-SONNY-6730-TYPE-FUNCTIONS; FEATURE="BuiltinFunctions"; ASPECT=JsonbGetTypeof; STATUS=TESTED; TEST=tests/test_sonny6730_type_function_constructors.zig; OWNER=eval; UPDATED=2026-11-17
/// `jsonb_get(obj, path)`: the value at `path` (`$.a.b.0`): a number is a
/// DOUBLE, a string TEXT, a boolean BOOL, an object or array a JSONB, and
/// JSON null or no such value NULL. SONNY-6733: a string was returned as a
/// slice of the parse `JsonbDocument.get` frees, and an object or array was
/// NULL.
pub fn jsonb_get(allocator: std.mem.Allocator, val: Value, path: []const u8) EvaluatorError!Value {
    const doc = switch (val) {
        .Jsonb => |j| j,
        else => return EvaluatorError.TypeMismatch,
    };

    const text = doc.getText(allocator, path) orelse return Value{ .Null = {} };
    defer allocator.free(text);

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch return EvaluatorError.InvalidInput;
    defer parsed.deinit();
    return switch (parsed.value) {
        .null => Value{ .Null = {} },
        .bool => |b| Value{ .Bool = b },
        .integer => |i| Value{ .Double = @floatFromInt(i) },
        .float => |f| Value{ .Double = f },
        .number_string => |ns| Value{ .Double = std.fmt.parseFloat(f64, ns) catch return EvaluatorError.InvalidInput },
        .string => |str| Value{ .Text = try allocator.dupe(u8, str) },
        .array, .object => Value{ .Jsonb = jsonb.JsonbDocument.fromString(allocator, text) catch return EvaluatorError.JsonInvalid },
    };
}

/// `jsonb_typeof(x)`: the JSON type name of a JSONB value (`object`, `array`,
/// `string`, `number`, `boolean`, `null`; docs/TYPES_AND_FUNCTIONS.md). A
/// JSON value `jsonb_get` extracted as a SQL value (a number, text, boolean)
/// is typed by what it is. The name is a new allocation.
pub fn jsonb_typeof(allocator: std.mem.Allocator, val: Value) EvaluatorError!Value {
    const name: []const u8 = switch (val) {
        .Jsonb => |j| jsonTextTypeName(j.data),
        .Json => |j| jsonTextTypeName(j),
        .Int, .SmallInt, .BigInt, .Real, .Double, .Decimal128 => "number",
        .Str, .Text => "string",
        .Bool => "boolean",
        else => return EvaluatorError.TypeMismatch,
    };
    return Value{ .Text = try allocator.dupe(u8, name) };
}

/// The type of the JSON text (valid, as a JSONB document is canonical): by
/// its first character.
fn jsonTextTypeName(text: []const u8) []const u8 {
    const t = std.mem.trimStart(u8, text, " \t\r\n");
    if (t.len == 0) return "null";
    return switch (t[0]) {
        '{' => "object",
        '[' => "array",
        '"' => "string",
        't', 'f' => "boolean",
        'n' => "null",
        else => "number",
    };
}

pub fn jsonb_exists(val: Value, key: []const u8) EvaluatorError!Value {
    const doc = switch (val) {
        .Jsonb => |j| j,
        else => return EvaluatorError.TypeMismatch,
    };

    return Value{ .Bool = doc.exists(key) };
}

pub fn xml_is_well_formed(val: Value) Value {
    const text = switch (val) {
        .Str => |s| s,
        .Text => |s| s,
        else => return Value{ .Bool = false },
    };

    return Value{ .Bool = xml.XmlDocument.isWellFormed(std.heap.smp_allocator, text) };
}

pub fn url_host(val: Value) EvaluatorError!Value {
    const parsed_url = switch (val) {
        .Url => |u| u,
        else => return EvaluatorError.TypeMismatch,
    };

    return Value{ .Text = parsed_url.getHost() };
}

pub fn url_scheme(val: Value) EvaluatorError!Value {
    const parsed_url = switch (val) {
        .Url => |u| u,
        else => return EvaluatorError.TypeMismatch,
    };

    return Value{ .Text = parsed_url.getScheme() };
}

pub fn url_path(val: Value) EvaluatorError!Value {
    const parsed_url = switch (val) {
        .Url => |u| u,
        else => return EvaluatorError.TypeMismatch,
    };

    return Value{ .Text = parsed_url.getPath() };
}

/// P2-3: Now accepts allocator parameter for array allocation
pub fn domain_labels(allocator: std.mem.Allocator, val: Value) EvaluatorError!Value {
    const domain = switch (val) {
        .Domain => |d| d,
        else => return EvaluatorError.TypeMismatch,
    };

    // P2-3: Use provided allocator instead of page_allocator
    var elements = std.ArrayList(Value).empty;
    defer elements.deinit(allocator);

    for (domain.getLabels()) |label| {
        try elements.append(allocator, Value{ .Text = label });
    }

    const array_data = try allocator.alloc(u8, elements.items.len * 32);
    const array = arrays.DynamicArray{ .elem_type = .text, .data = array_data, .allocator = allocator };
    return Value{ .Array = array };
}

pub fn uuid_v4() Value {
    return Value{ .UUID = uuid.newV4() catch unreachable };
}

/// Milliseconds since the Unix epoch, portable across Linux and Darwin
/// (native + cross-compiled). See graph_store.realtimeMillis for the linux
/// (std.os.linux) vs. c-namespaced split rationale. Used to feed an explicit
/// timestamp to uuid.newV7AtTime so the uuid dependency's Linux-only default
/// clock (raw clock_gettime → SIGSYS on macOS) is never invoked.
fn nowMillisI64() i64 {
    if (comptime @import("builtin").os.tag == .linux) {
        var ts: std.posix.timespec = .{ .sec = 0, .nsec = 0 };
        if (std.os.linux.clock_gettime(.REALTIME, &ts) != 0) return 0;
        const sec: i64 = if (ts.sec < 0) 0 else @intCast(ts.sec);
        const nsec: i64 = if (ts.nsec < 0) 0 else @intCast(ts.nsec);
        return sec * 1000 + @divTrunc(nsec, std.time.ns_per_ms);
    } else {
        var ts: std.c.timespec = .{ .sec = 0, .nsec = 0 };
        if (std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts) != 0) return 0;
        const sec: i64 = if (ts.sec < 0) 0 else @intCast(ts.sec);
        const nsec: i64 = if (ts.nsec < 0) 0 else @intCast(ts.nsec);
        return sec * 1000 + @divTrunc(nsec, std.time.ns_per_ms);
    }
}

pub fn uuid_v7() Value {
    // Explicit portable timestamp: uuid.newV7()'s default clock uses a raw
    // Linux-only clock_gettime syscall that faults (SIGSYS) on macOS. See
    // graph_store.generatePersistentUuid for the full rationale.
    return Value{ .UUID = uuid.newV7AtTime(nowMillisI64()) catch unreachable };
}

pub fn uuid_equal(a: Value, b: Value) EvaluatorError!Value {
    const uuid_a = switch (a) {
        .UUID => |u| u,
        else => return EvaluatorError.TypeMismatch,
    };
    const uuid_b = switch (b) {
        .UUID => |u| u,
        else => return EvaluatorError.TypeMismatch,
    };

    return Value{ .Bool = uuid_a.eql(uuid_b) };
}

pub fn array_length(val: Value) EvaluatorError!Value {
    const array = switch (val) {
        .Array => |a| a,
        else => return EvaluatorError.TypeMismatch,
    };

    return Value{ .Int = @intCast(array.length()) };
}

pub fn array_contains(val: Value, element: Value) EvaluatorError!Value {
    const array = switch (val) {
        .Array => |a| a,
        else => return EvaluatorError.TypeMismatch,
    };

    return switch (element) {
        .Int => |i| Value{ .Bool = array.contains(i) },
        else => Value{ .Bool = false },
    };
}

pub fn bit_and(allocator: std.mem.Allocator, a: Value, b: Value) EvaluatorError!Value {
    const bs_a = switch (a) {
        .BitString => |bs| bs,
        .VarBit => |bs| bs,
        else => return EvaluatorError.TypeMismatch,
    };
    const bs_b = switch (b) {
        .BitString => |bs| bs,
        .VarBit => |bs| bs,
        else => return EvaluatorError.TypeMismatch,
    };

    const result = bs_a.bitwiseAnd(allocator, bs_b) catch return EvaluatorError.OutOfMemory;
    return Value{ .BitString = result };
}

pub fn bit_count(val: Value) EvaluatorError!Value {
    const bs = switch (val) {
        .BitString => |b| b,
        .VarBit => |b| b,
        else => return EvaluatorError.TypeMismatch,
    };

    return Value{ .Int = @intCast(bs.popCount()) };
}

pub fn range_contains(range_val: Value, element: Value) EvaluatorError!Value {
    const r = switch (range_val) {
        .IntRange => |range_v| range_v,
        else => return EvaluatorError.TypeMismatch,
    };

    // SONNY-2769: an int4 range holds no value past i32 (the cast aborted).
    const val = switch (element) {
        .Int => |i| std.math.cast(i32, i) orelse return Value{ .Bool = false },
        .SmallInt => |i| @as(i32, i),
        else => return EvaluatorError.TypeMismatch,
    };

    return Value{ .Bool = r.contains(val) };
}

pub fn range_overlaps(a: Value, b: Value) EvaluatorError!Value {
    const range_a = switch (a) {
        .IntRange => |r| r,
        else => return EvaluatorError.TypeMismatch,
    };
    const range_b = switch (b) {
        .IntRange => |r| r,
        else => return EvaluatorError.TypeMismatch,
    };

    return Value{ .Bool = range_a.overlaps(range_b) };
}

pub fn domain_suffix_match(domain_val: Value, suffix_str: []const u8) EvaluatorError!Value {
    const domain = switch (domain_val) {
        .Domain => |d| d,
        else => return EvaluatorError.TypeMismatch,
    };

    // Parse the suffix string into labels for comparison
    // suffix "google.com" → ["google", "com"]
    var suffix_count: usize = 0;
    var suffix_labels: [64][]const u8 = undefined;
    var start: usize = 0;
    for (suffix_str, 0..) |c, i| {
        if (c == '.') {
            if (i > start and suffix_count < 64) {
                suffix_labels[suffix_count] = suffix_str[start..i];
                suffix_count += 1;
            }
            start = i + 1;
        }
    }
    if (start < suffix_str.len and suffix_count < 64) {
        suffix_labels[suffix_count] = suffix_str[start..];
        suffix_count += 1;
    }

    if (suffix_count == 0) return Value{ .Bool = false };
    if (domain.labels.len < suffix_count) return Value{ .Bool = false };

    // Compare from the end (TLD first)
    const labels = domain.labels;
    var i: usize = 0;
    while (i < suffix_count) : (i += 1) {
        if (!std.ascii.eqlIgnoreCase(labels[labels.len - suffix_count + i], suffix_labels[i])) {
            return Value{ .Bool = false };
        }
    }
    return Value{ .Bool = true };
}

// String functions
pub fn substring(allocator: std.mem.Allocator, text: Value, start: Value, length: ?Value) EvaluatorError!Value {
    const text_str = switch (text) {
        .Str => |s| s,
        .Text => |s| s,
        .Char => |c| c.data,
        .Varchar => |v| v.data,
        else => return EvaluatorError.TypeMismatch,
    };

    const start_pos = switch (start) {
        .Int => |i| if (i < 1) return EvaluatorError.IndexOutOfBounds else @as(usize, @intCast(i - 1)),
        .SmallInt => |i| if (i < 1) return EvaluatorError.IndexOutOfBounds else @as(usize, @intCast(i - 1)),
        else => return EvaluatorError.TypeMismatch,
    };

    if (start_pos >= text_str.len) {
        const empty_result = try allocator.alloc(u8, 0);
        return Value{ .Text = empty_result };
    }

    const end_pos = if (length) |len_val| blk: {
        const len_int = switch (len_val) {
            .Int => |i| if (i < 0) return EvaluatorError.IndexOutOfBounds else @as(usize, @intCast(i)),
            .SmallInt => |i| if (i < 0) return EvaluatorError.IndexOutOfBounds else @as(usize, @intCast(i)),
            else => return EvaluatorError.TypeMismatch,
        };
        break :blk @min(start_pos + len_int, text_str.len);
    } else text_str.len;

    const result_slice = text_str[start_pos..end_pos];
    const result = try allocator.dupe(u8, result_slice);
    return Value{ .Text = result };
}

pub fn replace(allocator: std.mem.Allocator, text: Value, search: Value, replacement: Value) EvaluatorError!Value {
    const text_str = switch (text) {
        .Str => |s| s,
        .Text => |s| s,
        .Char => |c| c.data,
        .Varchar => |v| v.data,
        else => return EvaluatorError.TypeMismatch,
    };

    const search_str = switch (search) {
        .Str => |s| s,
        .Text => |s| s,
        .Char => |c| c.data,
        .Varchar => |v| v.data,
        else => return EvaluatorError.TypeMismatch,
    };

    const replacement_str = switch (replacement) {
        .Str => |s| s,
        .Text => |s| s,
        .Char => |c| c.data,
        .Varchar => |v| v.data,
        else => return EvaluatorError.TypeMismatch,
    };

    if (search_str.len == 0) {
        const result = try allocator.dupe(u8, text_str);
        return Value{ .Text = result };
    }

    const result = try std.mem.replaceOwned(u8, allocator, text_str, search_str, replacement_str);
    return Value{ .Text = result };
}

// Math functions
pub fn abs_val(val: Value) EvaluatorError!Value {
    return switch (val) {
        .Null => Value{ .Null = {} },
        // SONNY-2769: abs(minInt) does not fit its type; the cast aborted.
        .Int => |i| Value{ .Int = std.math.cast(i64, @abs(i)) orelse return EvaluatorError.Overflow },
        .SmallInt => |i| Value{ .SmallInt = std.math.cast(i16, @abs(i)) orelse return EvaluatorError.Overflow },
        .BigInt => |i| Value{ .BigInt = std.math.cast(i64, @abs(i)) orelse return EvaluatorError.Overflow },
        .Real => |f| Value{ .Real = @abs(f) },
        .Double => |d| Value{ .Double = @abs(d) },
        .Decimal128 => |d| Value{ .Decimal128 = .{ .coeff = std.math.cast(i128, @abs(d.coeff)) orelse return EvaluatorError.Overflow, .scale = d.scale } },
        else => EvaluatorError.TypeMismatch,
    };
}

pub fn pow_val(allocator: std.mem.Allocator, base: Value, exp: Value) EvaluatorError!Value {
    _ = allocator;
    const base_f = switch (base) {
        .Int => |i| @as(f64, @floatFromInt(i)),
        .SmallInt => |i| @as(f64, @floatFromInt(i)),
        .BigInt => |i| @as(f64, @floatFromInt(i)),
        .Real => |f| @as(f64, f),
        .Double => |d| d,
        .Decimal128 => |d| @as(f64, @floatFromInt(d.coeff)) / std.math.pow(f64, 10, @as(f64, @floatFromInt(d.scale))),
        else => return EvaluatorError.TypeMismatch,
    };

    const exp_f = switch (exp) {
        .Int => |i| @as(f64, @floatFromInt(i)),
        .SmallInt => |i| @as(f64, @floatFromInt(i)),
        .BigInt => |i| @as(f64, @floatFromInt(i)),
        .Real => |f| @as(f64, f),
        .Double => |d| d,
        .Decimal128 => |d| @as(f64, @floatFromInt(d.coeff)) / std.math.pow(f64, 10, @as(f64, @floatFromInt(d.scale))),
        else => return EvaluatorError.TypeMismatch,
    };

    const result = std.math.pow(f64, base_f, exp_f);
    if (std.math.isNan(result)) return EvaluatorError.FloatNaN;
    if (std.math.isInf(result)) return EvaluatorError.Overflow;

    return Value{ .Double = result };
}

pub fn sin_val(val: Value) EvaluatorError!Value {
    const f = switch (val) {
        .Int => |i| @as(f64, @floatFromInt(i)),
        .SmallInt => |i| @as(f64, @floatFromInt(i)),
        .BigInt => |i| @as(f64, @floatFromInt(i)),
        .Real => |f| @as(f64, f),
        .Double => |d| d,
        .Decimal128 => |d| @as(f64, @floatFromInt(d.coeff)) / std.math.pow(f64, 10, @as(f64, @floatFromInt(d.scale))),
        else => return EvaluatorError.TypeMismatch,
    };
    return Value{ .Double = std.math.sin(f) };
}

pub fn cos_val(val: Value) EvaluatorError!Value {
    const f = switch (val) {
        .Int => |i| @as(f64, @floatFromInt(i)),
        .SmallInt => |i| @as(f64, @floatFromInt(i)),
        .BigInt => |i| @as(f64, @floatFromInt(i)),
        .Real => |f| @as(f64, f),
        .Double => |d| d,
        .Decimal128 => |d| @as(f64, @floatFromInt(d.coeff)) / std.math.pow(f64, 10, @as(f64, @floatFromInt(d.scale))),
        else => return EvaluatorError.TypeMismatch,
    };
    return Value{ .Double = std.math.cos(f) };
}

pub fn tan_val(val: Value) EvaluatorError!Value {
    const f = switch (val) {
        .Int => |i| @as(f64, @floatFromInt(i)),
        .SmallInt => |i| @as(f64, @floatFromInt(i)),
        .BigInt => |i| @as(f64, @floatFromInt(i)),
        .Real => |f| @as(f64, f),
        .Double => |d| d,
        .Decimal128 => |d| @as(f64, @floatFromInt(d.coeff)) / std.math.pow(f64, 10, @as(f64, @floatFromInt(d.scale))),
        else => return EvaluatorError.TypeMismatch,
    };
    const result = std.math.tan(f);
    if (std.math.isNan(result)) return EvaluatorError.FloatNaN;
    if (std.math.isInf(result)) return EvaluatorError.Overflow;
    return Value{ .Double = result };
}

pub fn asin_val(val: Value) EvaluatorError!Value {
    const f = switch (val) {
        .Int => |i| @as(f64, @floatFromInt(i)),
        .SmallInt => |i| @as(f64, @floatFromInt(i)),
        .BigInt => |i| @as(f64, @floatFromInt(i)),
        .Real => |f| @as(f64, f),
        .Double => |d| d,
        .Decimal128 => |d| @as(f64, @floatFromInt(d.coeff)) / std.math.pow(f64, 10, @as(f64, @floatFromInt(d.scale))),
        else => return EvaluatorError.TypeMismatch,
    };
    // asin domain is [-1, 1]
    if (f < -1.0 or f > 1.0) return EvaluatorError.InvalidInput;
    const result = std.math.asin(f);
    if (std.math.isNan(result)) return EvaluatorError.InvalidInput;
    return Value{ .Double = result };
}

pub fn acos_val(val: Value) EvaluatorError!Value {
    const f = switch (val) {
        .Int => |i| @as(f64, @floatFromInt(i)),
        .SmallInt => |i| @as(f64, @floatFromInt(i)),
        .BigInt => |i| @as(f64, @floatFromInt(i)),
        .Real => |f| @as(f64, f),
        .Double => |d| d,
        .Decimal128 => |d| @as(f64, @floatFromInt(d.coeff)) / std.math.pow(f64, 10, @as(f64, @floatFromInt(d.scale))),
        else => return EvaluatorError.TypeMismatch,
    };
    // acos domain is [-1, 1]
    if (f < -1.0 or f > 1.0) return EvaluatorError.InvalidInput;
    const result = std.math.acos(f);
    if (std.math.isNan(result)) return EvaluatorError.InvalidInput;
    return Value{ .Double = result };
}

pub fn log_val(val: Value) EvaluatorError!Value {
    const f = switch (val) {
        .Int => |i| blk: {
            if (i <= 0) return EvaluatorError.InvalidInput;
            break :blk @as(f64, @floatFromInt(i));
        },
        .SmallInt => |i| blk: {
            if (i <= 0) return EvaluatorError.InvalidInput;
            break :blk @as(f64, @floatFromInt(i));
        },
        .BigInt => |i| blk: {
            if (i <= 0) return EvaluatorError.InvalidInput;
            break :blk @as(f64, @floatFromInt(i));
        },
        .Real => |rf| blk: {
            if (rf <= 0) return EvaluatorError.InvalidInput;
            break :blk @as(f64, rf);
        },
        .Double => |d| blk: {
            if (d <= 0) return EvaluatorError.InvalidInput;
            break :blk d;
        },
        .Decimal128 => |d| blk: {
            if (d.coeff <= 0) return EvaluatorError.InvalidInput;
            break :blk @as(f64, @floatFromInt(d.coeff)) / std.math.pow(f64, 10, @as(f64, @floatFromInt(d.scale)));
        },
        else => return EvaluatorError.TypeMismatch,
    };
    return Value{ .Double = std.math.log(f64, std.math.e, f) };
}

pub fn exp_val(val: Value) EvaluatorError!Value {
    const f = switch (val) {
        .Int => |i| @as(f64, @floatFromInt(i)),
        .SmallInt => |i| @as(f64, @floatFromInt(i)),
        .BigInt => |i| @as(f64, @floatFromInt(i)),
        .Real => |f| @as(f64, f),
        .Double => |d| d,
        .Decimal128 => |d| @as(f64, @floatFromInt(d.coeff)) / std.math.pow(f64, 10, @as(f64, @floatFromInt(d.scale))),
        else => return EvaluatorError.TypeMismatch,
    };
    const result = std.math.exp(f);
    if (std.math.isInf(result)) return EvaluatorError.Overflow;
    return Value{ .Double = result };
}

// GAP-0494: Use CSPRNG for random() GQL function — timestamp LCG was predictable
pub fn random_val(allocator: std.mem.Allocator) EvaluatorError!Value {
    _ = allocator;
    var seed: [32]u8 = undefined;
    // fips-exempt: non-security query-eval PRNG seed (GQL random() function)
    getRandomBytes(&seed);
    var rng = std.Random.DefaultCsprng.init(seed);
    return Value{ .Double = rng.random().float(f64) };
}

pub fn sqrt_val(val: Value) EvaluatorError!Value {
    return switch (val) {
        .Int => |i| {
            if (i < 0) return EvaluatorError.InvalidInput;
            return Value{ .Double = @sqrt(@as(f64, @floatFromInt(i))) };
        },
        .SmallInt => |i| {
            if (i < 0) return EvaluatorError.InvalidInput;
            return Value{ .Double = @sqrt(@as(f64, @floatFromInt(i))) };
        },
        .BigInt => |i| {
            if (i < 0) return EvaluatorError.InvalidInput;
            return Value{ .Double = @sqrt(@as(f64, @floatFromInt(i))) };
        },
        .Real => |f| {
            if (f < 0) return EvaluatorError.InvalidInput;
            return Value{ .Real = @sqrt(f) };
        },
        .Double => |d| {
            if (d < 0) return EvaluatorError.InvalidInput;
            return Value{ .Double = @sqrt(d) };
        },
        .Decimal128 => |d| {
            if (d.coeff < 0) return EvaluatorError.InvalidInput;
            const float_val = @as(f64, @floatFromInt(d.coeff)) / std.math.pow(f64, 10, @as(f64, @floatFromInt(d.scale)));
            return Value{ .Double = @sqrt(float_val) };
        },
        else => EvaluatorError.TypeMismatch,
    };
}

// CANARY: REQ=REQ-SONNY-2739-CHECKED-NARROWING; FEATURE="NumericNarrowing"; ASPECT=HeapRounding; STATUS=TESTED; TEST=tests/test_sonny2739_float_narrowing.zig; OWNER=types; UPDATED=2026-09-25
/// A Decimal128 rounded to an i64, exactly (a negative scale is a power-of-ten
/// multiplier), or Overflow. SONNY-2739: ceil, floor and toInteger went
/// through f64 and a bare or wrongly guarded `@intFromFloat`, which aborts the
/// process past i64.
fn decimal128ToInt(dec: decimal128.Decimal128, mode: narrowing.Rounding) EvaluatorError!i64 {
    if (dec.scale < 0) {
        const factor = narrowing.pow10(@intCast(-@as(i32, dec.scale))) orelse return EvaluatorError.Overflow;
        const v = std.math.mul(i128, dec.coeff, factor) catch return EvaluatorError.Overflow;
        return std.math.cast(i64, v) orelse EvaluatorError.Overflow;
    }
    return narrowing.decimalToInt(dec.coeff, @intCast(dec.scale), mode) catch EvaluatorError.Overflow;
}

pub fn ceil_val(val: Value) EvaluatorError!Value {
    return switch (val) {
        .Int => val,
        .SmallInt => val,
        .BigInt => val,
        .Real => |f| Value{ .Real = @ceil(f) },
        .Double => |d| Value{ .Double = @ceil(d) },
        .Decimal128 => |dec| Value{ .Int = try decimal128ToInt(dec, .ceil) },
        else => EvaluatorError.TypeMismatch,
    };
}

pub fn floor_val(val: Value) EvaluatorError!Value {
    return switch (val) {
        .Int => val,
        .SmallInt => val,
        .BigInt => val,
        .Real => |f| Value{ .Real = @floor(f) },
        .Double => |d| Value{ .Double = @floor(d) },
        .Decimal128 => |dec| Value{ .Int = try decimal128ToInt(dec, .floor) },
        else => EvaluatorError.TypeMismatch,
    };
}

// Type inspection and conversion functions
pub fn type_val(val: Value) EvaluatorError!Value {
    const type_name = switch (val) {
        .Null => "NULL",
        .Bool => "BOOLEAN",
        .Int => "INTEGER",
        .SmallInt => "INTEGER",
        .BigInt => "INTEGER",
        .Real => "REAL",
        .Double => "DOUBLE",
        .Char => "CHARACTER",
        .Varchar => "VARCHAR",
        .Str => "STRING",
        .Text => "STRING",
        .Decimal128 => "DECIMAL",
        .Date => "DATE",
        .Time => "TIME",
        .TimeTZ => "TIME WITH TIME ZONE",
        .Timestamp => "TIMESTAMP",
        .TimestampTZ => "TIMESTAMP WITH TIME ZONE",
        .Bytea => "BINARY",
        .VarBit => "VARBINARY",
        .Jsonb => "JSON",
        .Xml => "XML",
        .Url => "URL",
        .UUID => "UUID",
        .Array => "ARRAY",
        .BitString => "BIT STRING",
        .IntRange => "RANGE",
        .IpAddr => "IP_ADDRESS",
        .Subnet => "SUBNET",
        .Mac => "MAC_ADDRESS",
        .VectorF32 => "VECTOR_F32",
        .LatLon => "LAT_LON",
        .LatLonAlt => "LAT_LON_ALT",
        .Hash => "HASH",
        .Currency => "CURRENCY",
        .LanguageTag => "LANGUAGE_TAG",
        .Temperature => "TEMPERATURE",
        .Pressure => "PRESSURE",
        else => "UNKNOWN",
    };
    return Value{ .Text = type_name };
}

// CANARY: REQ=REQ-ENG-3916-TOSTRING-NULL-PROPAGATION; FEATURE="StringFunctions"; ASPECT=ToStringNullPropagation; STATUS=TESTED; TEST=tests/test_eng3916_edge_id_projection.zig; OWNER=types; UPDATED=2026-08-25
/// ENG-3916(b): `toString(NULL)` returns NULL, not the four-character STRING
/// "null". ISO/IEC 39075 propagates the null value through a scalar function
/// whose argument is null; producing a non-null string made a missing value
/// indistinguishable from a value that literally spells "null", silently broke
/// `toString(x) IS NULL`, and made a NULL survive a comparison against the
/// string 'null' as TRUE.
pub fn toString_val(allocator: std.mem.Allocator, val: Value) EvaluatorError!Value {
    if (val == .Null) return Value{ .Null = {} };
    const str = switch (val) {
        .Null => unreachable,
        .Bool => |b| if (b) "true" else "false",
        .Int => |i| blk: {
            const result = std.fmt.allocPrint(allocator, "{d}", .{i}) catch return EvaluatorError.OutOfMemory;
            break :blk result;
        },
        .SmallInt => |i| blk: {
            const result = std.fmt.allocPrint(allocator, "{d}", .{i}) catch return EvaluatorError.OutOfMemory;
            break :blk result;
        },
        .BigInt => |i| blk: {
            const result = std.fmt.allocPrint(allocator, "{d}", .{i}) catch return EvaluatorError.OutOfMemory;
            break :blk result;
        },
        .Real => |f| blk: {
            const result = std.fmt.allocPrint(allocator, "{d}", .{f}) catch return EvaluatorError.OutOfMemory;
            break :blk result;
        },
        .Double => |d| blk: {
            const result = std.fmt.allocPrint(allocator, "{d}", .{d}) catch return EvaluatorError.OutOfMemory;
            break :blk result;
        },
        // SONNY-2769 (round 6): exact (through f64 the text lost every digit
        // past the 17th). A negative scale multiplies by 10^-scale.
        .Decimal128 => |dec| blk: {
            if (dec.scale >= 0) break :blk decimal_text.alloc(allocator, dec.coeff, @intCast(dec.scale)) catch return EvaluatorError.OutOfMemory;
            if (dec.coeff == 0) break :blk "0";
            var aw: std.Io.Writer.Allocating = .init(allocator);
            errdefer aw.deinit();
            aw.writer.print("{d}", .{dec.coeff}) catch return EvaluatorError.OutOfMemory;
            aw.writer.splatByteAll('0', @intCast(-@as(i32, dec.scale))) catch return EvaluatorError.OutOfMemory;
            break :blk aw.toOwnedSlice() catch return EvaluatorError.OutOfMemory;
        },
        .Str => |s| s,
        .Text => |s| s,
        .Char => |c| c.data,
        .Varchar => |v| v.data,
        else => return EvaluatorError.TypeMismatch,
    };
    return Value{ .Text = str };
}

pub fn toInteger_val(val: Value) EvaluatorError!Value {
    return switch (val) {
        .Int => val,
        .SmallInt => |i| Value{ .Int = i },
        .BigInt => |i| {
            if (i > std.math.maxInt(i64) or i < std.math.minInt(i64)) return EvaluatorError.Overflow;
            return Value{ .Int = @intCast(i) };
        },
        // SONNY-2739: the guards compared with 9.223372036854775807e18, which
        // is 2^63 as a float, so 2^63 and NaN got through to `@intFromFloat`.
        .Real => |f| Value{ .Int = narrowing.floatToInt(i64, f) catch return EvaluatorError.Overflow },
        .Double => |d| Value{ .Int = narrowing.floatToInt(i64, d) catch return EvaluatorError.Overflow },
        .Decimal128 => |dec| Value{ .Int = try decimal128ToInt(dec, .trunc) },
        .Bool => |b| Value{ .Int = if (b) 1 else 0 },
        .Str => |s| blk: {
            const result = std.fmt.parseInt(i64, s, 10) catch return EvaluatorError.InvalidFormat;
            break :blk Value{ .Int = result };
        },
        .Text => |s| blk: {
            const result = std.fmt.parseInt(i64, s, 10) catch return EvaluatorError.InvalidFormat;
            break :blk Value{ .Int = result };
        },
        else => EvaluatorError.TypeMismatch,
    };
}

pub fn toReal_val(val: Value) EvaluatorError!Value {
    return switch (val) {
        .Real => val,
        .Double => |d| {
            if (d > std.math.floatMax(f32) or d < -std.math.floatMax(f32)) return EvaluatorError.Overflow;
            return Value{ .Real = @floatCast(d) };
        },
        .Int => |i| Value{ .Real = @floatFromInt(i) },
        .SmallInt => |i| Value{ .Real = @floatFromInt(i) },
        .BigInt => |i| Value{ .Real = @floatFromInt(i) },
        .Str => |s| blk: {
            const result = std.fmt.parseFloat(f32, s) catch return EvaluatorError.InvalidFormat;
            break :blk Value{ .Real = result };
        },
        .Text => |s| blk: {
            const result = std.fmt.parseFloat(f32, s) catch return EvaluatorError.InvalidFormat;
            break :blk Value{ .Real = result };
        },
        else => EvaluatorError.TypeMismatch,
    };
}
