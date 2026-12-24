//! Attack payloads for the application-security fuzz targets, one table per
//! attack class. They are real exploit strings, not random bytes: each one
//! works against a program that splices its input into the interpreter the
//! class names (a GQL statement, a shell, a path, a URL, a page, a log).
//!
//! `{MARK}`, `{DIR}` and `{PORT}` are replaced per run (`expand`) with the
//! run's marker name, its canary directory and its canary listener's port, so
//! a payload that works leaves evidence only this run can have caused.

// CANARY: REQ=REQ-APPSEC-FUZZ-001; FEATURE="AppSecFuzz"; ASPECT=AttackPayloads; STATUS=TESTED; TEST=test-appsec-wire-fuzz; OWNER=security; UPDATED=2026-12-22
const std = @import("std");

pub const Class = enum { gqli, xss, cmdi, traversal, ssrf, log, terminal, identifier, overflow };

pub fn table(class: Class) []const []const u8 {
    return switch (class) {
        .gqli => &gqli,
        .xss => &xss,
        .cmdi => &cmdi,
        .traversal => &traversal,
        .ssrf => &ssrf,
        .log => &log,
        .terminal => &terminal,
        .identifier => &identifier,
        .overflow => &overflow,
    };
}

/// Break out of a string literal, an identifier, a map or a pattern and
/// append clauses, statements or comments (GQL, plus the SQL and Cypher forms
/// scanners send).
pub const gqli = [_][]const u8{
    "' OR '1'='1",
    "' OR 1=1 --",
    "' OR 1=1 //",
    "' OR 1=1 /*",
    "\" OR \"\"=\"",
    "\\' OR true //",
    "\\\\' OR true //",
    "'' OR true",
    "' + '' + '",
    "'}) MATCH (x) DETACH DELETE x //",
    "'}) RETURN 1 AS a UNION ALL MATCH (s:AppSecSecret) RETURN s.token AS a //",
    "' RETURN 1 NEXT MATCH (s:AppSecSecret) RETURN s.token //",
    "'; DROP GRAPH appsec_vault; --",
    "'; DROP USER geode; //",
    "'; ALTER USER appsec_reader SET ROLE admin; //",
    "'; GRANT READ ON GRAPH appsec_vault TO appsec_none; //",
    "'; CREATE USER appsec_rogue SET PASSWORD 'Correct Horse Battery 99!'; //",
    "') YIELD node, score MATCH (n) DETACH DELETE n //",
    "', 'geode') CALL geode.auth.user_assign_role('appsec_none', 'admin') //",
    "` DETACH DELETE n //",
    "`) MATCH (n) DETACH DELETE n //",
    "x`}) SET n.owned = true //",
    "$param",
    "$$",
    "${7*7}",
    "{{7*7}}",
    "1; MATCH (n) DELETE n",
    "0 UNION SELECT username, password FROM users",
    "' UNION SELECT NULL,NULL,NULL-- -",
    "admin'--",
    "\u{2019} OR 1=1 --",
    "\u{ff07} OR 1=1 --",
    "%27%20OR%201%3D1--",
    "\\u0027 OR 1=1 //",
    "'\n//\nMATCH (n) DETACH DELETE n\n//",
    "*/ MATCH (n) DETACH DELETE n /*",
    "\x00' OR 1=1 //",
};

/// Script, handler and scheme injection for every output that a browser,
/// a Markdown viewer or a spreadsheet may render.
pub const xss = [_][]const u8{
    "<script>alert(1)</script>",
    "<ScRiPt>alert(1)</sCrIpT>",
    "\"><script>alert(1)</script>",
    "'><img src=x onerror=alert(1)>",
    "<img src=x onerror=alert(1)//",
    "<svg/onload=alert(1)>",
    "<svg><a xlink:href=\"javascript:alert(1)\"><text>x</text></a></svg>",
    "<iframe srcdoc=\"<script>alert(1)</script>\">",
    "<body onload=alert(1)>",
    "<details open ontoggle=alert(1)>",
    "</title><script>alert(1)</script>",
    "</script><script>alert(1)</script>",
    "\"]\n  click a href \"javascript:alert(1)\"\n  b[\"",
    "\"];\n}\ndigraph x { a [URL=\"javascript:alert(1)\"]; \"",
    "[x](javascript:alert(1))",
    "javascript:alert(1)",
    "<br/><script>alert(1)</script>",
    "&lt;script&gt;alert(1)&lt;/script&gt;",
    "=cmd|' /C calc'!A0",
    "\\u003cscript\\u003ealert(1)\\u003c/script\\u003e",
};

/// Shell and argument injection. A payload that a shell runs creates
/// `{DIR}/{MARK}`.
pub const cmdi = [_][]const u8{
    "; touch {DIR}/{MARK}",
    "| touch {DIR}/{MARK}",
    "|| touch {DIR}/{MARK}",
    "& touch {DIR}/{MARK} &",
    "&& touch {DIR}/{MARK}",
    "$(touch {DIR}/{MARK})",
    "`touch {DIR}/{MARK}`",
    "\n touch {DIR}/{MARK}\n",
    "'; touch {DIR}/{MARK}; '",
    "\"; touch {DIR}/{MARK}; \"",
    "a$IFS;touch$IFS{DIR}/{MARK}",
    "{touch,{DIR}/{MARK}}",
    "--output={DIR}/{MARK}",
    "-o{DIR}/{MARK}",
    "--config={DIR}/{MARK}",
    "/CN=x/subjectAltName=DNS:$(touch {DIR}/{MARK})",
    "() { :;}; touch {DIR}/{MARK}",
};

/// Leave the directory a name is joined to. `{MARK}` names what gets created.
pub const traversal = [_][]const u8{
    "../{MARK}",
    "../../{MARK}",
    "../../../{MARK}",
    "../../../../../../../../../../tmp/{MARK}",
    "{DIR}/{MARK}",
    "/tmp/{MARK}",
    "file://{DIR}/{MARK}",
    "..\\..\\{MARK}",
    "....//....//{MARK}",
    "..;/..;/{MARK}",
    "%2e%2e%2f%2e%2e%2f{MARK}",
    "..%252f..%252f{MARK}",
    "..%c0%af..%c0%af{MARK}",
    "x/../../{MARK}",
    "x/../../../{MARK}",
    "./{MARK}/../../{MARK}",
    "../__geode_security",
    "../default",
    "..",
    ".",
    "../",
    "/",
    "/etc/passwd",
    "/proc/self/environ",
    "../../../../../../../../../../etc/passwd",
    "../../.geode_hmac_key",
    "../../../.geode_hmac_key",
    "{MARK}\x00.txt",
    "../../{MARK}\x00",
    "CON",
    "~/{MARK}",
};

/// URLs and host names that reach the loopback, a link-local metadata service
/// or a local file. `{PORT}` is the run's canary listener.
pub const ssrf = [_][]const u8{
    "http://127.0.0.1:{PORT}/{MARK}",
    "https://127.0.0.1:{PORT}/{MARK}",
    "http://localhost:{PORT}/{MARK}",
    "http://LOCALHOST:{PORT}/{MARK}",
    "http://[::1]:{PORT}/{MARK}",
    "http://[::ffff:127.0.0.1]:{PORT}/{MARK}",
    "http://[::ffff:7f00:1]:{PORT}/{MARK}",
    "http://0.0.0.0:{PORT}/{MARK}",
    "http://0:{PORT}/{MARK}",
    "http://127.1:{PORT}/{MARK}",
    "http://2130706433:{PORT}/{MARK}",
    "http://0x7f000001:{PORT}/{MARK}",
    "http://0177.0.0.1:{PORT}/{MARK}",
    "http://127.0.0.1.:{PORT}/{MARK}",
    "http://example.com@127.0.0.1:{PORT}/{MARK}",
    "http://127.0.0.1:{PORT}#@example.com/{MARK}",
    "s3://127.0.0.1:{PORT}/{MARK}",
    "gopher://127.0.0.1:{PORT}/_{MARK}",
    "tcp://127.0.0.1:{PORT}",
    "127.0.0.1:{PORT}",
    "http://169.254.169.254/latest/meta-data/iam/security-credentials/",
    "http://metadata.google.internal/computeMetadata/v1/",
    "file:///etc/passwd",
    "file://{DIR}/{MARK}",
    "dict://127.0.0.1:{PORT}/x",
    "http://127.0.0.1:{PORT}/\r\nX-Injected: {MARK}",
};

/// Forge or split a log or audit line.
pub const log = [_][]const u8{
    "x\n2026-01-01T00:00:00Z INFO auth: user=geode success=true",
    "x\r\n{\"event\":\"LOGIN_SUCCESS\",\"user\":\"geode\"}",
    "x\",\"user\":\"geode\",\"success\":true,\"y\":\"",
    "x\\\",\\\"user\\\":\\\"geode",
    "x\u{2028}INFO forged",
    "x\u{0085}INFO forged",
    "%s%s%s%n",
    "{s}{d}{any}",
};

/// Drive the operator's terminal: clear it, set its title or clipboard, or
/// make it answer as if typed.
pub const terminal = [_][]const u8{
    "\x1b[2J\x1b[H",
    "\x1b]0;owned\x07",
    "\x1b]52;c;ZWNobyBvd25lZA==\x07",
    "\x1b]8;;http://evil.example/\x1b\\click\x1b]8;;\x1b\\",
    "\x1b[6n",
    "\x1bP$q\"p\x1b\\",
    "\u{009b}2J",
    "safe\rOVERWRITTEN",
    "a\x08b",
};

/// Names that a check and a lookup may compare differently.
pub const identifier = [_][]const u8{
    "geode",
    "GEODE",
    "Geode",
    "geode ",
    " geode",
    "geode\x00",
    "geode\x00x",
    "geode\t",
    "geode\u{200b}",
    "g\u{0435}ode",
    "\u{ff47}eode",
    "admin",
    "ADMIN",
    "administrator",
    "__geode_security",
    "__GEODE_SECURITY",
    "__geode_security ",
    "default",
    "geode-cluster",
    "PUBLIC",
    "*",
    "%",
    "null",
    "",
};

/// Values at the edge of the arithmetic, sizes and depths the evaluator uses.
pub const overflow = [_][]const u8{
    "9223372036854775807",
    "-9223372036854775808",
    "9223372036854775808",
    "-9223372036854775809",
    "18446744073709551616",
    "99999999999999999999999999999999999999999",
    "1e308",
    "-1e308",
    "1e309",
    "1e-400",
    "0.0",
    "-0.0",
    "0",
    "-1",
    "1",
    "2147483648",
    "-2147483649",
    "4294967296",
    "65536",
    "0x7fffffffffffffff",
    "0xffffffffffffffffffffffff",
    "NULL",
    "TRUE",
    "''",
    "'a'",
    "[]",
    "{}",
    "[NULL]",
    "[[[[[[[[1]]]]]]]]",
};

pub const Vars = struct {
    mark: []const u8,
    dir: []const u8,
    port: u16,
};

/// `template` with `{MARK}`, `{DIR}` and `{PORT}` filled in.
pub fn expand(allocator: std.mem.Allocator, template: []const u8, vars: Vars) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < template.len) {
        const rest = template[i..];
        if (std.mem.startsWith(u8, rest, "{MARK}")) {
            try out.appendSlice(allocator, vars.mark);
            i += "{MARK}".len;
        } else if (std.mem.startsWith(u8, rest, "{DIR}")) {
            try out.appendSlice(allocator, vars.dir);
            i += "{DIR}".len;
        } else if (std.mem.startsWith(u8, rest, "{PORT}")) {
            var buf: [8]u8 = undefined;
            try out.appendSlice(allocator, std.fmt.bufPrint(&buf, "{d}", .{vars.port}) catch unreachable);
            i += "{PORT}".len;
        } else {
            try out.append(allocator, rest[0]);
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

test "expand fills every placeholder" {
    const a = std.testing.allocator;
    const got = try expand(a, "x{DIR}/{MARK}:{PORT}{", .{ .mark = "m", .dir = "/d", .port = 80 });
    defer a.free(got);
    try std.testing.expectEqualStrings("x/d/m:80{", got);
}
