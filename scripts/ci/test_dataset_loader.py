#!/usr/bin/env python3
"""The dataset loader fails, naming the files, when its migrations are absent."""

import pathlib
import subprocess
import tempfile
import unittest

LOADER = pathlib.Path(__file__).resolve().parents[1] / "load_example_dataset.sh"


class DatasetLoaderTests(unittest.TestCase):
    def test_missing_migrations_are_an_error(self):
        with tempfile.TemporaryDirectory() as tmp:
            (pathlib.Path(tmp) / "migrations").mkdir()
            run = subprocess.run(["bash", str(LOADER)], cwd=tmp, capture_output=True, text=True, timeout=60)
        self.assertNotEqual(0, run.returncode)
        for name in ("001_social_network_schema.gql", "004_social_network_events_products.gql"):
            self.assertIn(f"migrations/{name}", run.stdout + run.stderr)


if __name__ == "__main__":
    unittest.main()
