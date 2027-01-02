#!/usr/bin/env python3
"""The throwaway server library refuses to run or remove outside its own directory."""

import os
import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
LIBRARY = ROOT / "scripts/lib/throwaway_server.sh"


def bash(script, **env):
    return subprocess.run(
        ["bash", "-c", f'source "{LIBRARY}"\n{script}'],
        capture_output=True,
        text=True,
        timeout=60,
        env={**os.environ, **env},
    )


class ThrowawayLibraryTests(unittest.TestCase):
    def test_stops_when_no_temporary_directory(self):
        run = bash("start_throwaway_server; echo STARTED", TMPDIR="/nonexistent/x")
        self.assertNotEqual(0, run.returncode)
        self.assertNotIn("STARTED", run.stdout)

    def test_removes_only_a_directory_it_made(self):
        with tempfile.TemporaryDirectory() as tmp:
            keep = pathlib.Path(tmp) / "keep"
            keep.mkdir()
            bash("TS_DIR=$KEEP; stop_throwaway_server", KEEP=str(keep))
            self.assertTrue(keep.is_dir())

    def test_gq_refuses_another_target(self):
        for option in ("--dsn=x", "--server", "--host", "--port"):
            with self.subTest(option), tempfile.TemporaryDirectory() as tmp:
                run = bash('TS_DIR=$D; write_gq; gq "RETURN 1" ' + option, D=tmp)
                self.assertEqual(2, run.returncode, run.stderr)
                self.assertIn("refused", run.stderr)


if __name__ == "__main__":
    unittest.main()
