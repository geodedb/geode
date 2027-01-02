#!/usr/bin/env python3
"""Stop new places that drop an error without a reason (docs/ERROR_HANDLING_POLICY.md).

Counted in src/, outside `test` blocks: a `catch` or an `else |err|` that does
nothing: its block is empty, holds only comments, other such blocks, a `break`
out of itself or an `if` without effect, or only discards the error (`_ = err;`, `_ = err == error.X;`,
`ignore(err)` where `ignore` has an empty body).
Counted apart: a `catch` or an `else |err|` that puts `null`, `false` or `0` in
the place of a failure, which its reader then takes for an answer.
Each needs its own comment, in its statement or right above it:

    // error-policy: A — why the failure is harmless

A is "safe to ignore", D "cannot happen"; a B is logged and a C returned, so an
empty block is neither. `A (3 places) — why` covers three statements that follow
each other, and claims no more than there are. The places older than this check are counted, and an area must have
exactly as many of them as its ceiling below: when you explain or fix some, lower
the ceiling to what is left. Never raise it.

    python3 tools/error_swallow_check.py            # check
    python3 tools/error_swallow_check.py --list     # every one left, file:line
"""

import argparse
import re
import sys
from collections import Counter
from pathlib import Path

# Area (first directory under src/; "." for files directly in it) -> ceiling.
# An area that is not named has none to spare.
CEILINGS: dict[str, int] = {
    ".": 32,
    "bench": 1,
    "cli": 84,
    "client": 76,
    "distributed": 16,
    "eval": 1,
    "execution": 24,
    "gpu": 4,
    "gql": 23,
    "index": 1,
    "logging": 2,
    "mcp": 3,
    "migration": 6,
    "monitoring": 7,
    "parallel": 2,
    "performance": 3,
    "schema": 2,
    "security": 22,
    "server": 60,
    "storage": 44,
    "streaming": 10,
    "temporal": 1,
    "tools": 2,
    "transactions": 5,
    "transport": 36,
    "types": 4,
}

# The same for `catch null`, `catch false` and `catch 0`.
VALUE_CEILINGS: dict[str, int] = {
    ".": 19,
    "cli": 16,
    "client": 28,
    "distributed": 3,
    "eval": 5,
    "execution": 17,
    "gpu": 3,
    "gql": 2,
    "index": 15,
    "monitoring": 4,
    "schema": 3,
    "security": 13,
    "server": 31,
    "storage": 10,
    "timeseries": 1,
    "transport": 5,
    "types": 4,
    "unicode": 2,
    "utils": 1,
}

# Where an error can end up in nothing: up to the handler.
HANDLER = re.compile(r"\bcatch\b\s*(?:\|[^|]*\|\s*)?|\belse\s*\|[^|]*\|\s*")
# `_ = err;`, `_ = err == error.X;`, `_ = @errorName(err);`: no call that could do something.
DISCARD = re.compile(r"_\s*=\s*(?:@errorName\(|@intFromError\(|[\s.&=!)]|\w(?!\w*\()|(?<!\w)\()+;")
LABEL = re.compile(r"(\w+)\s*:\s*(?=\{)")
BREAK = re.compile(r"break\s*:\s*(\w+)(?=\s*;)")
CONDITION = re.compile(r"if\s*(?=\()")
CAPTURE = re.compile(r"\s*\|[^|]*\|\s*")
ELSE = re.compile(r"\s*else\b\s*(?:\|[^|]*\|\s*)?")
CALL = re.compile(r"(?:\w+\.)*(\w+)\(\s*(?:@errorName\(\s*\w+\s*\)|&?\w+)\s*\)")
# A function that takes an error; it is a helper to ignore it when its body does nothing.
HELPER = re.compile(r"\bfn\s+(\w+)\s*\([^(){}]*\b(?:anyerror|anytype)\b[^(){}]*\)[^;{}()]*(?=\{)")
# Multiline strings, strings, characters and comments: no code.
NO_CODE = re.compile(r"""(?m)^[ \t]*\\\\.*$|"(?:\\.|[^"\\\n])*"|'(?:\\[^'\n]*'|[^'\\\n]+')|//.*$""")
REASON = re.compile(r"error-policy:\s*[AD]\s*(?:\((\d+) places\))?\s*(?:—|–|--?|:)\s*(.*)")
WORD = re.compile(r"[^\W\d_]{2,}")
MIN_WORDS = 3
VALUE = re.compile(r"\(?\s*(?:null|false|0)\b(?![.\w])")
# A statement ends above a line that ends in one of these.
BOUNDARY = (";", "{", "}", ",")


def code_of(text: str) -> str:
    """The text with strings, characters and comments blanked, line for line."""

    def blank(match: re.Match) -> str:
        found = match.group()
        return " " * len(found) if found.lstrip().startswith(("//", "\\\\")) else "'" * len(found)

    return NO_CODE.sub(blank, text)


def skip_space(code: str, at: int) -> int:
    while at < len(code) and code[at].isspace():
        at += 1
    return at


def closing(code: str, at: int) -> int | None:
    """The place after the parenthesis that closes the one at `at`."""
    depth = 0
    for i in range(at, len(code)):
        depth += (code[i] == "(") - (code[i] == ")")
        if depth == 0:
            return i + 1
    return None


def nothing(code: str, at: int, helpers: frozenset[str], labels: frozenset[str] = frozenset()) -> int | None:
    """The end of the block or expression at `at` when it does nothing, else None.
    `labels`: of the blocks around it that do nothing so far, which it may leave."""
    if label := LABEL.match(code, at):
        labels |= {label.group(1)}
        at = label.end()
    if leaves := BREAK.match(code, at):
        return leaves.end() if leaves.group(1) in labels else None
    if call := CALL.match(code, at):
        return call.end() if call.group(1) in helpers else None
    if condition := CONDITION.match(code, at):
        end = closing(code, condition.end())
        if end is None:
            return None
        capture = CAPTURE.match(code, end)
        end = nothing(code, capture.end() if capture else skip_space(code, end), helpers, labels)
        if end is not None and (other := ELSE.match(code, end)):
            return nothing(code, other.end(), helpers, labels)
        return end
    if code.startswith("(", at):
        end = nothing(code, skip_space(code, at + 1), helpers, labels)
        end = end and skip_space(code, end)
        return end + 1 if end and code.startswith(")", end) else None
    if not code.startswith("{", at):
        return None
    at = skip_space(code, at + 1)
    while not code.startswith("}", at):
        discard = DISCARD.match(code, at)
        end = discard.end() if discard else nothing(code, at, helpers, labels)
        if end is None:
            return None
        at = skip_space(code, end)
        if code.startswith(";", at):
            at = skip_space(code, at + 1)
    return at + 1


def helpers_in(code: str) -> frozenset[str]:
    return frozenset(m.group(1) for m in HELPER.finditer(code) if nothing(code, m.end(), frozenset()))


def places_covered(lines: list[str], i: int) -> int:
    """How many places the reason in line `i` covers; 0 when it is none."""
    found = REASON.search(lines[i])
    if not found:
        return 0
    why = [found.group(2)]
    if lines[i].lstrip().startswith("//"):
        for line in lines[i + 1 :]:
            if not line.lstrip().startswith("//") or "error-policy:" in line:
                break
            why.append(line)
    if len({word.lower() for word in WORD.findall(" ".join(why))}) < MIN_WORDS:
        return 0
    return int(found.group(1) or 1)


def test_lines(lines: list[str]) -> set[int]:
    inside = set()
    in_test = None
    for i, line in enumerate(lines):
        indent = len(line) - len(line.lstrip())
        if in_test is None and re.match(r"\s*test\b.*\{\s*$", line):
            in_test = indent
        if in_test is not None:
            inside.add(i)
            if line.strip() == "}" and indent == in_test:
                in_test = None
    return inside


def unexplained(text: str) -> list[int]:
    return examine(text, helpers_in(code_of(text)))[0]


def examine(text: str, helpers: frozenset[str], values: list[int] | None = None) -> tuple[list[int], list[int]]:
    """1-based lines outside tests: of the places that give no reason, and of
    the reasons that claim more places than follow them. `values` gets the lines
    of those that go on with a value."""
    lines = text.split("\n")
    code = code_of(text)
    code_lines = [line.rstrip() for line in code.split("\n")]
    tests = test_lines(lines)
    used: Counter[int] = Counter()
    swallowing: set[int] = set()
    found = []
    for match in HANDLER.finditer(code):
        end = nothing(code, match.end(), helpers)
        value = VALUE.match(code, match.end()) if end is None else None
        if value:
            end = value.end()
        if end is None:
            continue
        first = code.count("\n", 0, match.start())
        last = code.count("\n", 0, end)
        # Up through the statement's own earlier lines ...
        top = first
        while top > 0 and code_lines[top - 1].strip() and not code_lines[top - 1].endswith(BOUNDARY):
            top -= 1
        candidates = list(range(top, last + 1))
        # ... and the comments right above it, or above the run of such
        # statements it is in, as far as the reason there covers them.
        j = top - 1
        while j >= 0 and (lines[j].lstrip().startswith("//") or j in swallowing):
            candidates.append(j)
            j -= 1
        swallowing.update(range(top, last + 1))
        if first in tests:
            continue
        reason = next((i for i in candidates if "error-policy:" in lines[i]), None)
        if reason is not None and used[reason] < places_covered(lines, reason):
            used[reason] += 1
        elif value is None:
            found.append(first + 1)
        elif values is not None:
            values.append(first + 1)
    overstated = [
        i + 1
        for i in range(len(lines))
        if i not in tests and (covers := places_covered(lines, i)) > 1 and covers > used[i]
    ]
    return found, overstated


def scan(repo: Path) -> tuple[dict[str, list[str]], list[str], dict[str, list[str]]]:
    sites: dict[str, list[str]] = {}
    with_value: dict[str, list[str]] = {}
    overstated: list[str] = []
    src = repo / "src"
    texts = {path: path.read_text(encoding="utf-8") for path in sorted(src.rglob("*.zig"))}
    helpers = frozenset().union(*(helpers_in(code_of(text)) for text in texts.values()))
    for path, text in texts.items():
        rel = path.relative_to(src)
        area = rel.parts[0] if len(rel.parts) > 1 else "."
        values: list[int] = []
        found, too_many = examine(text, helpers, values)
        with_value.setdefault(area, []).extend(f"src/{rel.as_posix()}:{n}" for n in values)
        sites.setdefault(area, []).extend(f"src/{rel.as_posix()}:{n}" for n in found)
        overstated.extend(f"src/{rel.as_posix()}:{n}" for n in too_many)
    return (
        {area: found for area, found in sites.items() if found},
        overstated,
        {area: found for area, found in with_value.items() if found},
    )


def check(sites: dict[str, list[str]], ceilings: dict[str, int], do: str = "drop an error") -> list[str]:
    problems = []
    for area in sorted(sites.keys() | ceilings.keys()):
        count = len(sites.get(area, []))
        ceiling = ceilings.get(area, 0)
        name = f"src/{'' if area == '.' else area}"
        if count > ceiling:
            problems.append(f"{name}: {count} places {do} without a reason, at most {ceiling}")
        elif count < ceiling:
            problems.append(
                f"{name}: {count} places {do} without a reason; lower its ceiling from {ceiling} to {count}"
            )
    return problems


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--repo", default=".", type=Path)
    parser.add_argument("--list", action="store_true", help="print every one left")
    args = parser.parse_args()
    sites, overstated, with_value = scan(args.repo)
    if args.list:
        for title, places in (("Dropped:", sites), ("A value in place of the error:", with_value)):
            print(title)
            for area in sorted(places):
                print("\n".join(places[area]))
            print({area: len(places[area]) for area in sorted(places)})
        return 0
    problems = check(sites, CEILINGS)
    problems += check(with_value, VALUE_CEILINGS, "put null, false or 0 in the place of an error")
    problems += [f"{at}: the reason claims more places than follow it" for at in overstated]
    if problems:
        print("\n".join(problems), file=sys.stderr)
        print(
            "Handle an error, or say why it may be ignored: `// error-policy: A — reason`"
            " (CEILINGS in tools/error_swallow_check.py, docs/ERROR_HANDLING_POLICY.md). `--list` shows them.",
            file=sys.stderr,
        )
        return 1
    print(
        f"error-swallow check passed ({sum(map(len, sites.values()))} old ones left, {sum(map(len, with_value.values()))} with a value)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
