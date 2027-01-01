// SONNY-6518 item 1: a built-in function raises the standard's exception
// for a bad argument; only a NULL argument gives NULL.
//
// ISO/IEC 39075:2024 19.1 GR 1: an exception raised while a value
// expression is evaluated is the statement's. 20.22 <numeric value
// function> and 20.24 <character string function>: a null argument gives
// the null value (GR "If ... is the null value, then the result is the null
// value"); a value outside a function's domain raises its data exception:
// ACOS / ASIN of a value outside [-1, 1] and an EXP or POWER result no
// number represents are 22003, LN of a value <= 0 is 2201E, LOG (and LOG10,
// 20.22 SR 12) of one is 22003, POWER of 0 to a negative power or of a
// negative base to a power that is not whole (SQRT, SR 13) is 2201F, MOD by
// 0 is 22012, LEFT / RIGHT of a negative length is 22011. A value of a type
// the function does not take is 22G03 (invalid value type) and a wrong
// number of arguments 42000 (SONNY-6555 item 5: the operand count is the
// program text's, ISO/IEC 39075:2024 4.7.3 step 4; it was 22023 here).
// Each of these answered NULL (or, through the basic dispatch, "unknown
// function", 42883), so `WHERE sqrt(n.x) > 1` silently dropped the rows
// with a negative x.
//
// CANARY: REQ=REQ-SONNY-6518-BUILTIN-ERRORS; FEATURE="BuiltinFunctions"; ASPECT=ArgumentErrors; STATUS=TESTED; TEST=tests/test_sonny6518_builtin_errors.zig; OWNER=eval; UPDATED=2026-11-13

const std = @import("std");
const vs = @import("value_semantics_harness.zig");

const Session = vs.Session;
const Failures = vs.Failures;
const expectValue = vs.expectValue;
const expectFail = vs.expectFail;

fn checkNullInNullOut(s: *Session, f: *Failures) !void {
    const nulls = [_][]const u8{
        "abs(NULL)",               "sqrt(NULL)",              "pow(NULL, 2)",       "pow(2, NULL)",
        "sin(NULL)",               "cos(NULL)",               "tan(NULL)",          "atan(NULL)",
        "asin(NULL)",              "acos(NULL)",              "log(NULL)",          "exp(NULL)",
        "ceil(NULL)",              "floor(NULL)",             "round(NULL)",        "round(1.5, NULL)",
        "mod(NULL, 2)",            "mod(2, NULL)",            "sign(NULL)",         "degrees(NULL)",
        "upper(NULL)",             "lower(NULL)",             "trim(NULL)",         "ltrim(NULL)",
        "rtrim(NULL)",             "left(NULL, 1)",           "left('abc', NULL)",  "right(NULL, 1)",
        "replace(NULL, 'a', 'b')", "replace('a', NULL, 'b')", "substring(NULL, 1)", "split(NULL, ',')",
        "date(NULL)",              "duration(NULL)",
    };
    for (nulls) |call| {
        var buf: [96]u8 = undefined;
        try expectValue(s, f, try std.fmt.bufPrint(&buf, "RETURN {s} AS x", .{call}), &.{}, "null");
    }
}

fn checkWrongType(s: *Session, f: *Failures) !void {
    const wrong = [_][]const u8{
        "sqrt('x')",         "pow('x', 2)",           "pow(2, true)",
        "sin(true)",         "asin('x')",             "log('x')",
        "exp('x')",          "ceil('1')",             "floor('1')",
        "round('x')",        "round(1.5, 'x')",       "mod('a', 2)",
        "mod(5, 1.5)",       "sign('x')",             "radians('x')",
        "upper(1)",          "lower(1)",              "trim(1)",
        "ltrim(1)",          "rtrim(1)",              "left(1, 1)",
        "left('abc', 'x')",  "right(1, 1)",           "replace(1, 'a', 'b')",
        "substring(1, 1)",   "substring('abc', 'x')", "split(1, ',')",
        "icontains(1, 'a')", "date(1)",               "duration(1)",
    };
    for (wrong) |call| {
        var buf: [96]u8 = undefined;
        try expectFail(s, f, try std.fmt.bufPrint(&buf, "RETURN {s} AS x", .{call}), &.{}, error.TypeMismatch);
    }
}

// (ABS is parsed as <absolute value expression>: `abs('x')` and `abs(1, 2)`
// are refused by the parser, 42000.)
fn checkArity(s: *Session, f: *Failures) !void {
    const bad = [_][]const u8{ "sqrt()", "upper('a', 'b')", "pi(1)", "mod(1)", "left('a')", "round(1, 2, 3)", "substring('a')" };
    for (bad) |call| {
        var buf: [96]u8 = undefined;
        // SONNY-6555 item 5: WrongArgumentCount (42000), was InvalidArgs (22023).
        try expectFail(s, f, try std.fmt.bufPrint(&buf, "RETURN {s} AS x", .{call}), &.{}, error.WrongArgumentCount);
    }
}

fn checkDomain(s: *Session, f: *Failures) !void {
    // 2201F: POWER (and SQRT, 20.22 SR 13).
    try expectFail(s, f, "RETURN sqrt(-1) AS x", &.{}, error.InvalidPowerArgument);
    try expectFail(s, f, "RETURN sqrt(-0.5) AS x", &.{}, error.InvalidPowerArgument);
    try expectFail(s, f, "RETURN pow(0, -1) AS x", &.{}, error.InvalidPowerArgument);
    try expectFail(s, f, "RETURN pow(-8, 0.5) AS x", &.{}, error.InvalidPowerArgument);
    try expectValue(s, f, "RETURN pow(-2, 3) AS x", &.{}, "-8d");
    try expectValue(s, f, "RETURN POWER(2, 3) AS x", &.{}, "8d");
    try expectValue(s, f, "RETURN pow(0, 0) AS x", &.{}, "1d");
    // SONNY-6538: approximate numeric results, including values beyond the
    // former scale-six DECIMAL range. These run against both storage modes.
    try expectValue(s, f, "RETURN sin(0) AS x", &.{}, "0d");
    try expectValue(s, f, "RETURN cos(0) AS x", &.{}, "1d");
    try expectValue(s, f, "RETURN tan(0) AS x", &.{}, "0d");
    try expectValue(s, f, "RETURN asin(0) AS x", &.{}, "0d");
    try expectValue(s, f, "RETURN acos(1) AS x", &.{}, "0d");
    try expectValue(s, f, "RETURN atan(0) AS x", &.{}, "0d");
    try expectValue(s, f, "RETURN degrees(0) AS x", &.{}, "0d");
    try expectValue(s, f, "RETURN radians(0) AS x", &.{}, "0d");
    try expectValue(s, f, "RETURN degrees(1e30) > 1e30 AS x", &.{}, "true");
    try expectValue(s, f, "RETURN radians(1e30) > 1e27 AS x", &.{}, "true");
    try expectValue(s, f, "RETURN log(1) AS x", &.{}, "0d");
    try expectValue(s, f, "RETURN log10(100) AS x", &.{}, "2d");
    try expectValue(s, f, "RETURN log10(100.0) AS x", &.{}, "2d");
    try expectValue(s, f, "RETURN log10(CAST(100 AS FLOAT)) AS x", &.{}, "2d");
    try expectValue(s, f, "RETURN exp(0) AS x", &.{}, "1d");
    try expectValue(s, f, "RETURN atan2(0, 1) AS x", &.{}, "0d");
    try expectValue(s, f, "RETURN atan2(0.0, 1.0) AS x", &.{}, "0d");
    try expectValue(s, f, "RETURN atan2(CAST(0 AS FLOAT), CAST(1 AS FLOAT)) AS x", &.{}, "0d");
    try expectValue(s, f, "RETURN atan2(1, 1) > 0.78539816 AND atan2(1, 1) < 0.78539817 AS x", &.{}, "true");
    try expectValue(s, f, "RETURN atan2(NULL, 1) AS x", &.{}, "null");
    try expectValue(s, f, "RETURN atan2(1, NULL) AS x", &.{}, "null");
    try expectFail(s, f, "RETURN atan2('wrong', 1) AS x", &.{}, error.TypeMismatch);
    try expectValue(s, f, "RETURN exp(100) > 2.68811714e43 AND exp(100) < 2.68811715e43 AS x", &.{}, "true");
    try expectValue(s, f, "RETURN exp(100) - exp(100) AS x", &.{}, "0d");
    try expectValue(s, f, "RETURN exp(-20) > 2.06115362e-9 AND exp(-20) < 2.06115363e-9 AS x", &.{}, "true");
    try expectValue(s, f, "RETURN degrees(radians(CAST(180 AS FLOAT))) AS x", &.{}, "180d");
    try expectValue(s, f, "RETURN pow(10, 40) > 1e39 AS x", &.{}, "true");
    try expectValue(s, f, "RETURN sqrt(2) > 1.4142135 AS x", &.{}, "true");
    // 22003: ACOS / ASIN outside [-1, 1]; an EXP no number represents.
    try expectFail(s, f, "RETURN asin(2) AS x", &.{}, error.NumericOutOfRange);
    try expectFail(s, f, "RETURN acos(-1.5) AS x", &.{}, error.NumericOutOfRange);
    try expectFail(s, f, "RETURN exp(1000) AS x", &.{}, error.NumericOutOfRange);
    // 2201E: LN (Geode's one-argument log) of a value <= 0.
    try expectFail(s, f, "RETURN log(0) AS x", &.{}, error.InvalidLogArgument);
    try expectFail(s, f, "RETURN log(-1) AS x", &.{}, error.InvalidLogArgument);
    // 22003: LOG10 is LOG(10, x) (20.22 SR 12, GR 8 b).
    try expectFail(s, f, "RETURN log10(0) AS x", &.{}, error.NumericOutOfRange);
    try expectFail(s, f, "RETURN log10(-2.5) AS x", &.{}, error.NumericOutOfRange);
    try expectValue(s, f, "RETURN log10(NULL) AS x", &.{}, "null");
    // 22012: MOD by 0 (20.22 GR 6 b).
    try expectFail(s, f, "RETURN mod(5, 0) AS x", &.{}, error.DivisionByZero);
    // 22011: LEFT / RIGHT of a negative length (20.24 GR 1 d).
    try expectFail(s, f, "RETURN left('abc', -1) AS x", &.{}, error.IndexOutOfBounds);
    try expectFail(s, f, "RETURN right('abc', -1) AS x", &.{}, error.IndexOutOfBounds);
    try expectValue(s, f, "RETURN left('abc', 0) AS x", &.{}, "''");
    // SONNY-6539 / ISO20.24: only U+0020 is trimmed by default.
    try expectValue(s, f, "RETURN trim('  x  ') = 'x' AS x", &.{}, "true");
    try expectValue(s, f, "RETURN trim(' \t x \t ') = '\t x \t' AS x", &.{}, "true");
    try expectValue(s, f, "RETURN ltrim(' \t x ') = '\t x ' AS x", &.{}, "true");
    try expectValue(s, f, "RETURN rtrim(' x \t ') = ' x \t' AS x", &.{}, "true");
    try expectValue(s, f, "RETURN trim(' x ') = ' x ' AS x", &.{}, "true");
    try expectValue(s, f, "RETURN trim(' \r\nx\r\n ') = '\r\nx\r\n' AS x", &.{}, "true");
    try expectValue(s, f, "RETURN upper('Straße ﬃ') = 'STRASSE FFI' AS x", &.{}, "true");
    try expectValue(s, f, "RETURN lower('İ ΟΣ ΟΣΑ Σ') AS x", &.{}, "'i̇ ος οσα σ'");
    try expectValue(s, f, "RETURN lower('ΟΣ’Α') AS x", &.{}, "'οσ’α'");
    try expectValue(s, f, "RETURN lower('ΟΣ\u{301}Α') AS x", &.{}, "'οσ\u{301}α'");
    for ([_][]const u8{ "\xff", "\xc0\xaf", "\xed\xa0\x80", "\xf4\x90\x80\x80", "\xe2\x82" }) |invalid| {
        const params = [_]vs.Param{.{ .name = "text", .value = .{ .Text = invalid } }};
        try expectFail(s, f, "RETURN upper($text) AS x", &params, error.TypeMismatch);
        try expectFail(s, f, "RETURN lower($text) AS x", &params, error.TypeMismatch);
    }
    try expectValue(s, f, "RETURN lower('𐐀') = '𐐨' AS x", &.{}, "true");
    try expectValue(s, f, "RETURN upper('α\u{345}\u{301}') = 'ΆΙ' AS x", &.{}, "true");
    try expectValue(s, f, "RETURN upper('e\u{301}') AS x", &.{}, "'É'");
    // 22007: a date string that is not a date.
    try expectFail(s, f, "RETURN date('garbage') AS x", &.{}, error.TimeParse);
}

fn checkApproximate(s: *Session, f: *Failures) !void {
    try expectValue(s, f, "RETURN pi() AS x", &.{}, "3.141592653589793d");
    try expectValue(s, f, "RETURN e() AS x", &.{}, "2.718281828459045d");
    try expectValue(s, f, "RETURN random() * 0 AS x", &.{}, "0d");
    try expectValue(s, f, "RETURN rand() * 0 AS x", &.{}, "0d");
    // POWER accepts every numeric operand type, on either side.
    for ([_][]const u8{ "BIGINT", "REAL", "FLOAT" }) |numeric_type| {
        var buf: [128]u8 = undefined;
        try expectValue(s, f, try std.fmt.bufPrint(&buf, "RETURN power(CAST(2 AS {s}), 2) AS x", .{numeric_type}), &.{}, "4d");
        try expectValue(s, f, try std.fmt.bufPrint(&buf, "RETURN pow(2, CAST(2 AS {s})) AS x", .{numeric_type}), &.{}, "4d");
    }
    const typed_numbers = [_]vs.Value{ .{ .SmallInt = 2 }, .{ .BigInt = 2 }, .{ .Real = 2 } };
    for (typed_numbers) |number| {
        const params = [_]vs.Param{.{ .name = "n", .value = number }};
        try expectValue(s, f, "RETURN power($n, 2) AS x", &params, "4d");
        try expectValue(s, f, "RETURN pow(2, $n) AS x", &params, "4d");
        try expectValue(s, f, "RETURN sqrt($n * $n) AS x", &params, "2d");
        try expectValue(s, f, "RETURN sqrt($n) = sqrt(2) AS x", &params, "true");
        inline for (.{ "sin", "cos", "tan", "atan", "degrees", "radians", "log", "exp", "log10" }) |name| {
            try expectValue(s, f, "RETURN " ++ name ++ "($n) = " ++ name ++ "(2) AS x", &params, "true");
        }
        try expectValue(s, f, "RETURN atan2($n, 2) = atan2(2, 2) AS x", &params, "true");
        try expectValue(s, f, "RETURN atan2(2, $n) = atan2(2, 2) AS x", &params, "true");
        try expectFail(s, f, "RETURN asin($n) AS x", &params, error.NumericOutOfRange);
        try expectFail(s, f, "RETURN acos($n) AS x", &params, error.NumericOutOfRange);
    }
    for ([_]vs.Value{ .{ .SmallInt = 0 }, .{ .BigInt = 0 }, .{ .Real = 0 } }) |number| {
        const params = [_]vs.Param{.{ .name = "n", .value = number }};
        try expectValue(s, f, "RETURN asin($n) AS x", &params, "0d");
        try expectValue(s, f, "RETURN acos($n) = acos(0) AS x", &params, "true");
    }
    const overflow_params = [_]vs.Param{.{ .name = "n", .value = .{ .BigInt = std.math.maxInt(i64) } }};
    try expectFail(s, f, "RETURN $n * $n AS x", &overflow_params, error.IntegerOverflow);
    // A DOUBLE argument (CAST(... AS FLOAT) gives one) is a number: it read
    // as NULL.
    try expectValue(s, f, "RETURN abs(CAST(-1.5 AS FLOAT)) AS x", &.{}, "1.5d");
    try expectValue(s, f, "RETURN ceil(CAST(1.2 AS FLOAT)) AS x", &.{}, "2d");
    try expectValue(s, f, "RETURN floor(CAST(-1.2 AS FLOAT)) AS x", &.{}, "-2d");
    try expectValue(s, f, "RETURN sign(CAST(-0.5 AS FLOAT)) AS x", &.{}, "-1");
    try expectValue(s, f, "RETURN sqrt(CAST(4 AS FLOAT)) AS x", &.{}, "2d");
    try expectFail(s, f, "RETURN sqrt(CAST(-4 AS FLOAT)) AS x", &.{}, error.InvalidPowerArgument);
}

fn checkDispatch(s: *Session, f: *Failures) !void {
    // An extension constructor's own error was NULL.
    try expectFail(s, f, "RETURN currency('XX') AS x", &.{}, error.InvalidArgs);
    // A failing argument of an extension function is the statement's.
    try expectFail(s, f, "RETURN currency(toString(1 / 0)) AS x", &.{}, error.DivisionByZero);
    // interval_overlaps of a non-interval was NULL.
    try expectFail(s, f, "RETURN interval_overlaps(1, 2) AS x", &.{}, error.TypeMismatch);
    // A failing predicate argument fails the statement (it dropped the row).
    try s.exec("INSERT (:B6518 {x: -4}), (:B6518 {x: 9})", &.{});
    try expectFail(s, f, "MATCH (n:B6518) WHERE sqrt(n.x) > 1 RETURN n.x AS x", &.{}, error.InvalidPowerArgument);
}

fn checkAll(s: *Session, f: *Failures) !void {
    try checkNullInNullOut(s, f);
    try checkWrongType(s, f);
    try checkArity(s, f);
    try checkDomain(s, f);
    try checkApproximate(s, f);
    try checkDispatch(s, f);
}

test "SONNY-6539: public helpers use Unicode casing and space-only trim" {
    const allocator = @import("std").testing.allocator;
    const funcs = @import("geode").types.evaluator_functions;
    const trimmed = try funcs.trim(allocator, .{ .Text = " \t x \n " });
    defer allocator.free(trimmed.Text);
    try @import("std").testing.expectEqualStrings("\t x \n", trimmed.Text);
    const upper_text = try funcs.upper(allocator, .{ .Text = "Straße" });
    defer allocator.free(upper_text.Text);
    try @import("std").testing.expectEqualStrings("STRASSE", upper_text.Text);
    const lower_text = try funcs.lower(allocator, .{ .Text = "ÉCOLE" });
    defer allocator.free(lower_text.Text);
    try @import("std").testing.expectEqualStrings("école", lower_text.Text);
}

test "SONNY-6518: built-in functions raise their argument errors; NULL in is NULL out" {
    try vs.inModes("builtin-errors", &vs.eval_modes, checkAll);
}
