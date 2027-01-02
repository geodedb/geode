#!/usr/bin/env python3
"""Tests of error_swallow_check.py (docs/ERROR_HANDLING_POLICY.md)."""

import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from error_swallow_check import check, examine, scan, unexplained


class Unexplained(unittest.TestCase):
    def test_without_a_reason(self):
        self.assertEqual(unexplained("fn f() void {\n    g() catch {};\n    h() catch |_| { };\n}"), [2, 3])

    def test_an_ordinary_comment_is_no_reason(self):
        self.assertEqual(unexplained("    // best effort\n    g() catch {}; // really"), [2])

    def test_reason_on_the_line_or_above(self):
        self.assertEqual(unexplained("    g() catch {}; // error-policy: A - it is our own copy"), [])
        self.assertEqual(
            unexplained("    // error-policy: A - it is our own copy\n    // and more\n    g() catch {};"), []
        )

    def test_reason_above_a_statement_of_several_lines(self):
        self.assertEqual(
            unexplained("    // error-policy: A - it is our own copy\n    g(\n        1\n    ) catch {};"), []
        )

    def test_a_reason_covers_its_statement_or_as_many_as_it_says(self):
        text = "    // error-policy: A - it is our own copy\n    a() catch {};\n    b() catch {};\n    c() catch {}; d() catch {};"
        self.assertEqual(unexplained(text), [3, 4, 4])
        one_line = "    a() catch {}; b() catch {}; // error-policy: A - it is our own copy"
        self.assertEqual(unexplained(one_line), [1])
        below = "    a() catch {}; // error-policy: A - it is our own copy\n    b() catch {};"
        self.assertEqual(unexplained(below), [2])

    def test_a_counted_block(self):
        text = "    // error-policy: A (2 places) - they are our own copies\n    a() catch {};\n    // of b\n    b() catch {};\n    c() catch {};\n    e();\n    d() catch {};"
        self.assertEqual(unexplained(text), [5, 7])

    def test_what_is_no_reason(self):
        for reason in (
            "",
            " ",
            "x",
            "A",
            "A -",
            "A - x",
            "A - why",
            "A — ...",
            "A it is our own copy",
            "B - it is our own copy",
            "C - it is our own copy",
            "X - it is our own copy",
        ):
            self.assertEqual(unexplained(f"    // error-policy: {reason}\n    g() catch {{}};"), [2], reason)
        for reason in (
            "A — it is our own copy",
            "D - sixteen bytes always fit",
            "A: it is our own copy",
            "A - it\n    // is our own copy",
        ):
            self.assertEqual(unexplained(f"    // error-policy: {reason}\n    g() catch {{}};")[:1], [], reason)

    def test_blocks_that_do_nothing(self):
        for block in (
            "catch {\n    }",
            "catch {\n        // never mind\n    }",
            "catch |err| { _ = err; }",
            "catch |_| {\n    }",
            "catch |err| {\n        _ = &err; // so\n    }",
            "catch |err| { _ = err == error.Gone; }",
            "catch |err| { _ = (err != error.Gone); }",
            "catch |err| { _ = @errorName(err); }",
            "catch {{}}",
            "catch { {} {} }",
            "catch ({})",
            "catch blk: {}",
            "catch blk: { break :blk; }",
            "catch |err| blk: {\n        if (err == error.Gone) break :blk;\n    }",
            "catch |err| if (err == error.Gone) {} else {}",
            "catch |err| { if (err == error.Gone) { _ = err; } }",
        ):
            self.assertEqual(unexplained(f"    g() {block};"), [1], block)
        for block in ("else |_| {}", "else |err| {\n        _ = err;\n    }", "else |_| {\n        // no\n    }"):
            self.assertEqual(unexplained(f"    if (g()) |x| {{\n        h(x);\n    }} {block}"), [3], block)
        self.assertEqual(unexplained("    g() catch {\n        // error-policy: A - it is our own copy\n    };"), [])
        self.assertEqual(unexplained("    if (g()) |x| h(x) else |e| log(e);\n    if (o) |x| h(x) else {}"), [])

    def test_a_helper_that_ignores(self):
        helper = "fn ignore(err: anyerror) void {\n    _ = @errorName(err);\n}\n"
        for use in ("catch |e| ignore(e)", "catch |e| { ignore(e); }", "catch |e| self.ignore(@errorName(e))"):
            self.assertEqual(unexplained(f"{helper}    g() {use};"), [4], use)
        self.assertEqual(unexplained("fn note(err: anyerror) void {\n    log(err);\n}\n    g() catch |e| note(e);"), [])

    def test_a_reason_claims_no_more_than_there_is(self):
        text = "    // error-policy: A (3 places) - they are our own copies\n    a() catch {};\n    b() catch {};\n"
        self.assertEqual(examine(text, frozenset()), ([], [1]))
        self.assertEqual(examine(text.replace("3", "2"), frozenset()), ([], []))

    def test_a_reason_is_more_than_one_word_again(self):
        self.assertEqual(unexplained("    // error-policy: A - because because Because\n    g() catch {};"), [2])

    def test_a_value_in_place_of_an_error(self):
        for use in (
            "g() catch null",
            "g() catch |_| false",
            "(g() catch 0)",
            "g() catch (null)",
            "if (g()) |x| x else |_| 0",
        ):
            values: list[int] = []
            self.assertEqual(examine(f"    k();\n    y = {use};", frozenset(), values), ([], []))
            self.assertEqual(values, [2], use)
            examine(f"    // error-policy: A - an absent name is no name\n    y = {use};", frozenset(), values)
            self.assertEqual(values, [2], use)
        for use in ("g() catch 0.5", "g() catch 0x10", "g() catch nullify()", "g() catch return null", "o orelse null"):
            values = []
            examine(f"    y = {use};", frozenset(), values)
            self.assertEqual(values, [], use)

    def test_quotes_in_characters_and_comments(self):
        self.assertEqual(
            unexplained("    if (c == '\"') g() catch {}; // it's \"so\"\n    // don't\n    h() catch {};"), [1, 3]
        )

    def test_reason_of_another_statement_does_not_count(self):
        self.assertEqual(unexplained("    // error-policy: A - it is our own copy\n    g();\n    h() catch {};"), [3])

    def test_tests_comments_and_strings_are_not_counted(self):
        text = 'test "x" {\n    g() catch {};\n}\n// g() catch {};\nconst s = "catch {}";\n    \\\\ catch {}\n    h() catch {};'
        self.assertEqual(unexplained(text), [7])

    def test_a_handled_error_is_not_counted(self):
        self.assertEqual(unexplained("    g() catch |err| log(err);\n    h() catch {\n        return;\n    };"), [])
        for handler in (
            "|err| { _ = log(err); }",
            "|err| { _ = err; n += 1; }",
            "|err| if (err == error.Gone) {} else return err",
            "|err| { if (err != error.Gone) return err; }",
            "{ break :outer; }",
            "blk: { break :blk 0; }",
            ".{}",
        ):
            self.assertEqual(unexplained(f"    g() catch {handler};"), [], handler)


class Ceilings(unittest.TestCase):
    def test_one_more_than_the_ceiling_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "src/net").mkdir(parents=True)
            (Path(tmp) / "src/net/a.zig").write_text("    g() catch {};\n    k();\n    h() catch {};\n")
            (Path(tmp) / "src/b.zig").write_text(
                "pub fn drop(_: anyerror) void {}\n// error-policy: A (2 places) - it is our own copy\nconst x = 1;\n"
            )
            (Path(tmp) / "src/net/b.zig").write_text("    g() catch |e| b.drop(e);\n")
            (Path(tmp) / "src/net/c.zig").write_text("    x = g() catch null;\n")
            sites, overstated, with_value = scan(Path(tmp))
        self.assertEqual(with_value, {"net": ["src/net/c.zig:1"]})
        self.assertEqual(overstated, ["src/b.zig:2"])
        self.assertEqual(sites["net"].pop(), "src/net/b.zig:1")
        self.assertEqual(sites, {"net": ["src/net/a.zig:1", "src/net/a.zig:3"]})
        self.assertEqual(check(sites, {"net": 2}), [])
        self.assertIn("lower its ceiling from 3 to 2", check(sites, {"net": 3})[0])
        self.assertIn("lower its ceiling from 1 to 0", check(sites, {"net": 2, "gone": 1})[0])
        self.assertEqual(len(check(sites, {"net": 1})), 1)
        self.assertEqual(len(check(sites, {})), 1)


if __name__ == "__main__":
    unittest.main()
