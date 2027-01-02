#!/usr/bin/env python3
"""Test CREATE SCHEMA against a throwaway server"""

import os
import subprocess
import sys

# Queries go to a server of this script's own, through `gq`.
if "TS_PORT" not in os.environ:
    _wrapper = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib", "with_throwaway_server.sh")
    os.chdir(os.path.join(os.path.dirname(_wrapper), "..", ".."))
    os.execvp("bash", ["bash", _wrapper, sys.executable, os.path.abspath(__file__), *sys.argv[1:]])


def test_create_schema():
    # Test CREATE SCHEMA against a throwaway server
    cmd = [
        "gq",
        "CREATE SCHEMA test_schema",
    ]

    print(f"Running: {' '.join(cmd)}")

    result = subprocess.run(cmd, capture_output=True, text=True, timeout=10)

    print(f"Exit code: {result.returncode}")
    print(f"STDOUT:\n{result.stdout}")
    print(f"STDERR:\n{result.stderr}")

    # Check for success
    if result.returncode == 0 and "Schema test_schema created successfully" in result.stdout:
        print("✓ CREATE SCHEMA test passed!")
        return True
    else:
        print("✗ CREATE SCHEMA test failed!")
        return False


if __name__ == "__main__":
    success = test_create_schema()
    sys.exit(0 if success else 1)
