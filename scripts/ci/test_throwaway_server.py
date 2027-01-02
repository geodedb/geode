#!/usr/bin/env python3
"""A safety net, not a guarantee, against scripts that reach a server they did not start.

It reads text, so a command built at run time, a wrapper under another name or a
client this file does not know gets past it. Zig sources are not read.

A line is flagged when it runs `geode query|shell|restore|user`, uses a geode
client library, or kills processes by name. In Markdown only code blocks are
read. A file that uses scripts/lib/throwaway_server.sh queries through `gq`, so
a direct call there is flagged like any other.

A flagged file must be listed in reviewed_client_calls.txt with a hash: of the
whole file, or for Markdown of its flagged lines. Changing them drops the entry
until somebody looks at the file again and records the new hash.
"""

import hashlib
import pathlib
import re
import subprocess
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
REVIEWED = ROOT / "scripts/ci/reviewed_client_calls.txt"
# These two hold the probes.
OWN = {"scripts/ci/test_throwaway_server.py", "scripts/ci/test_throwaway_library.py"}

CODE = re.compile(
    r"\.(sh|bash|zsh|fish|py|go|js|mjs|cjs|ts|rb|yml|yaml|mk|toml|json|envrc)$|(^|/)(Makefile|Dockerfile|justfile)[^/]*$"
)
SUB = r"(?:query|shell|restore|user)\b"
OPTIONS = r"""(?:\s+--?[\w-]+(?:[= ](?!""" + SUB + r""")[^\s-]\S*)?)*"""
CALL = re.compile(
    # geode query, /path/geode" query, image geode:latest query, $BIN query, $(GEODE_CLI) query
    r"""(?:\bgeodec?(?::[\w.-]+)?|\$[({]?\w+[)}]?)["']?"""
    + OPTIONS
    + r"\s+"
    + SUB
    + r"""|\b(?:zig build run\b.*--|cargo run\b.*--)\s+"""
    + SUB
)
# Argument lists, [binary, "query", ...]; only in files that mention geode.
ARGUMENTS = re.compile(r"""(?:[\w)\]"']\s*,|\[)\s*["'](?:query|shell|restore)["']\s*[,\])]""")
LIBRARY_CLIENT = re.compile(
    r"\bgeode_client\b|\bGeodeClient\b|geode-client-(?:go|python|js|rust)|@geodedb/"
    r"""|sql\.Open\(\s*["']geode|\bquic\.Dial|\bDialAddr\b|\bgeode\.(?:connect|Client)\b|quic://"""
)
KILL = re.compile(
    r"\bpkill\b|\bkillall\b|\bkill\b[^|;&]*(?:\$\(|`)\s*(?:pgrep|pidof)\b|\b(?:pgrep|pidof)\b.*\|\s*xargs\b.*\bkill\b"
)
COMMENT = re.compile(r"^\s*(#(?!!)|//|--\s)")


def flagged(name, text):
    """The lines of a file that need a review."""
    if name.endswith(".md"):
        text = "\n".join(re.findall(r"^[ \t]*(?:```|~~~)[^\n]*\n(.*?)^[ \t]*(?:```|~~~)", text, re.M | re.S))
    elif not (CODE.search(name) or text.startswith("#!")):
        return []
    lines = re.sub(r"\\\n\s*", " ", text).splitlines()
    mentions_geode = "geode" in text.lower() or "geode" in name
    return [
        line.strip()
        for line in lines
        if not COMMENT.match(line)
        and (
            KILL.search(line)
            or LIBRARY_CLIENT.search(line)
            or CALL.search(line)
            or (mentions_geode and ARGUMENTS.search(line))
        )
    ]


def pin(name, text):
    content = "\n".join(flagged(name, text)) if name.endswith(".md") else text
    return hashlib.sha256(content.encode()).hexdigest()[:16]


def reviewed():
    entries = {}
    for line in REVIEWED.read_text().splitlines():
        if line and not line.startswith("#"):
            digest, name = line.split()[:2]
            entries[name] = digest
    return entries


def problems(files, entries):
    """`hash path` for each flagged file whose current content nobody recorded."""
    return [f"{pin(n, t)} {n}" for n, t in files if flagged(n, t) and entries.get(n) != pin(n, t)]


def tracked():
    names = subprocess.check_output(["git", "-C", str(ROOT), "ls-files", "-co", "--exclude-standard", "-z"], text=True)
    for name in filter(None, names.split("\0")):
        path = ROOT / name
        if name in OWN or name.endswith(".zig") or path.is_symlink() or not path.is_file():
            continue
        data = path.read_bytes()
        if b"\0" not in data[:4096]:
            yield name, data.decode(errors="replace")


# (file name, content): each reaches a server or kills by name.
PROBES = [
    ("a.sh", 'geode query "MATCH (n) DETACH DELETE n"'),
    ("a.sh", './zig-out/bin/geode query "CREATE (:A)" --server "$HOST:$PORT"'),
    ("a.sh", '"$BIN" query --dsn "$DSN" "INSERT (:A)"'),
    ("a.sh", "$G query - < seed.gql"),
    ("a.sh", "geode --log-level debug query 'RETURN 1'"),
    ("a.sh", "geode query \\\n  'MATCH (n) DELETE n'"),
    ("a.sh", "geode shell < seed.gql"),
    ("a.sh", "geode restore backup.gbk --server host:1"),
    ("a.sh", "geode user delete admin"),
    ("a.sh", "docker run geode:latest query 'RETURN 1'"),
    ("a.sh", "zig build run -- query 'RETURN 1'"),
    ("run", '#!/bin/sh\ngeode query "RETURN 1"'),
    ("Makefile", "seed:\n\techo x | $(GEODE_CLI) query"),
    ("x.mk", "seed:\n\t${GEODE} shell < a.gql"),
    ("a.py", 'subprocess.run(["geode", "query", "MATCH (n) DELETE n"])'),
    ("a.py", 'subprocess.run([self.geode, "query", q])'),
    ("a.py", "from geode_client import Client"),
    ("a.go", 'db, _ := sql.Open("geode", dsn)'),
    ("a.go", 'conn, _ := quic.DialAddr(ctx, "host:3141", tls, nil) // geode'),
    ("a.js", 'spawnSync("geode", ["query", q])'),
    ("a.ts", 'import { Client } from "@geodedb/client"'),
    ("a.md", '```bash\ngeode query "MATCH (n) DETACH DELETE n"\n```'),
    ("a.md", "~~~\npkill -9 geode\n~~~"),
    ("a.sh", "pkill -9 geode"),
    ("a.sh", "killall geode"),
    ("a.sh", "kill $(pgrep -f geode)"),
    ("a.sh", "pgrep geode | xargs kill"),
    ("a.yml", "script:\n  - geode query 'CREATE (:A)'"),
    ("a.sh", 'source scripts/lib/throwaway_server.sh\nstart_throwaway_server\ngeode query "CREATE (:A)"'),
]


class ThrowawayServerTests(unittest.TestCase):
    def test_every_flagged_file_is_reviewed_as_it_is_now(self):
        self.assertEqual([], problems(tracked(), reviewed()), f"read each file, then record `hash path` in {REVIEWED}")

    def test_no_entry_is_left_over(self):
        current = {n for n, t in tracked() if flagged(n, t)}
        self.assertEqual([], sorted(set(reviewed()) - current))

    def test_probes_are_flagged(self):
        for name, text in PROBES:
            with self.subTest(name=name, text=text):
                self.assertTrue(flagged(name, text))

    def test_queries_through_gq_are_not_flagged(self):
        self.assertEqual([], flagged("a.sh", "start_throwaway_server\ngq 'MATCH (n) DELETE n'\nkill \"$PID\""))

    def test_an_edit_drops_the_review(self):
        old = 'geode query "RETURN 1"\n'
        self.assertTrue(problems([("a.sh", old + "rm x\n")], {"a.sh": pin("a.sh", old)}))
        doc = "```\n" + old + "```\n"
        self.assertFalse(problems([("a.md", "new prose\n" + doc)], {"a.md": pin("a.md", doc)}))
        self.assertTrue(problems([("a.md", doc.replace("RETURN 1", "DELETE n"))], {"a.md": pin("a.md", doc)}))


if __name__ == "__main__":
    unittest.main()
