#!/usr/bin/env python3
"""Execute the configured hook with fake compiler processes, never fake a DB."""

import importlib.util
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("shard_budget", ROOT / "scripts/pre_push_shard_budget.py")
BUDGET = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(BUDGET)

FAKE_ZIG = r"""#!/usr/bin/env python3
import fcntl,json,os,pathlib,sys,time
args=sys.argv[1:]
assert args[:2]==['build','test']
assert '-Dtest-shard-total=4' in args
assert args[args.index('--summary')+1]=='failures'
assert os.environ['CI']=='1' and os.environ['GEODE_SKIP_SUBPROC_CLUSTER']=='1'
index=int(next(x.split('=',1)[1]for x in args if x.startswith('-Dtest-shard-index=')))
cache=args[args.index('--cache-dir')+1]
assert cache==str(pathlib.Path.cwd()/'.zig-cache'/f'shard-{index}')
job_args=[x for x in args if x.startswith('-j')]
jobs=int(job_args[0][2:]) if job_args else len(os.sched_getaffinity(0))
path=pathlib.Path(os.environ['SHARD_TEST_STATE'])
def update(start):
    with path.open('r+') as state:
        fcntl.flock(state,fcntl.LOCK_EX)
        data=json.load(state)
        data['active']+=jobs if start else -jobs
        data['peak']=max(data['peak'],data['active'])
        if start:data['calls'].append({'index':index,'jobs':jobs,'explicit':bool(job_args),'affinity':sorted(os.sched_getaffinity(0))})
        state.seek(0);state.truncate();json.dump(data,state)
update(True)
try:
    print(f'preserved shard {index} diagnostic',flush=True)
    time.sleep(0.08)
finally:update(False)
sys.exit(int(os.environ['SHARD_TEST_EXIT']) if index==int(os.environ['SHARD_TEST_FAIL_INDEX']) else 0)
"""


class ShardBudgetTests(unittest.TestCase):
    def test_all_positive_budgets_cover_four_shards_without_oversubscription(self):
        for cpus in range(1, 257):
            width, jobs = BUDGET.shard_budget(cpus)
            self.assertGreaterEqual(jobs, 1)
            self.assertLessEqual(width * jobs, cpus)
            indexes = [index for start in range(0, 4, width) for index in range(start, min(4, start + width))]
            self.assertEqual(indexes, [0, 1, 2, 3])
        for cpus in (0, -1):
            with self.assertRaises(ValueError):
                BUDGET.shard_budget(cpus)

    def test_affinity_discovery_is_conservative(self):
        with mock.patch.object(BUDGET.os, "sched_getaffinity", return_value={2, 7, 19}, create=True):
            self.assertEqual(BUDGET.allocated_cpus(), 3)
        with mock.patch.object(BUDGET.os, "sched_getaffinity", side_effect=OSError("unavailable"), create=True):
            self.assertEqual(BUDGET.allocated_cpus(), 1)
        with (
            mock.patch.object(BUDGET.os, "sched_getaffinity", None, create=True),
            mock.patch.object(BUDGET.os, "process_cpu_count", return_value=None, create=True),
        ):
            self.assertEqual(BUDGET.allocated_cpus(), 1)

    def run_hook(self, affinity, fail_index=-1, exit_code=0, missing_budget=False):
        self.assertTrue(hasattr(os, "sched_getaffinity"), "Linux affinity is required for executable hook controls")
        with tempfile.TemporaryDirectory(prefix="geode-shard-budget-") as temporary:
            directory = Path(temporary)
            (directory / "scripts").mkdir()
            shutil.copy(ROOT / "scripts/hook-env.sh", directory / "scripts/hook-env.sh")
            if not missing_budget:
                shutil.copy(ROOT / "scripts/pre_push_shard_budget.py", directory / "scripts/pre_push_shard_budget.py")
            binary = directory / "bin"
            binary.mkdir()
            fake = binary / "zig"
            fake.write_text(FAKE_ZIG)
            fake.chmod(0o700)
            state = directory / "state.json"
            state.write_text(json.dumps({"active": 0, "peak": 0, "calls": []}))
            config = (ROOT / ".pre-commit-config.yaml").read_text()
            block = config.split("  - id: zig-test\n", 1)[1].split("\n  - id:", 1)[0]
            entry = re.search(r"(?m)^    entry: (.+)$", block)
            body = re.search(r"(?ms)^    - -c\n    - \|\n(.*?)\n    language:", block)
            self.assertIsNotNone(entry)
            self.assertIsNotNone(body)
            command = textwrap.dedent(body[1])
            # Retain the actual hard timeout and isolated cache/log contract.
            self.assertIn("timeout --signal=TERM --kill-after=60 40m", command)
            env = dict(os.environ)
            env.update(
                PATH=str(binary) + os.pathsep + env.get("PATH", ""),
                SHARD_TEST_STATE=str(state),
                SHARD_TEST_FAIL_INDEX=str(fail_index),
                SHARD_TEST_EXIT=str(exit_code),
            )
            launcher = "import os,sys; os.sched_setaffinity(0,set(map(int,sys.argv[1].split(',')))); os.execvpe(sys.argv[2],sys.argv[2:],os.environ)"
            result = subprocess.run(
                [sys.executable, "-c", launcher, ",".join(map(str, affinity)), *shlex.split(entry[1]), "-c", command],
                cwd=directory,
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                timeout=20,
                check=False,
            )
            data = json.loads(state.read_text())
            logs = {path.name: path.read_text() for path in (directory / ".zig-cache").glob("pre-push-shard-*.log")}
            return result, data, logs

    def assert_complete(self, result, data, logs, affinity):
        self.assertEqual(sorted(row["index"] for row in data["calls"]), [0, 1, 2, 3], result.stdout)
        self.assertLessEqual(data["peak"], len(affinity), result.stdout)
        self.assertTrue(
            all(row["explicit"] for row in data["calls"]), "every actual Zig invocation needs an explicit -j budget"
        )
        self.assertEqual(data["active"], 0)
        self.assertEqual(len(logs), 4)
        for index in range(4):
            self.assertIn(f"preserved shard {index} diagnostic", logs[f"pre-push-shard-{index}.log"])
        for row in data["calls"]:
            self.assertEqual(row["affinity"], sorted(affinity))

    @unittest.skipUnless(
        hasattr(os, "sched_getaffinity"), "Executable affinity controls require Linux; CI runs them on Linux"
    )
    def test_actual_hook_covers_small_and_noncontiguous_affinities(self):
        available = sorted(os.sched_getaffinity(0))
        selections = [available[:count] for count in (1, 2, 3, 4, 5, 12) if count <= len(available)]
        if len(available) >= 4:
            selections.append([available[0], available[2], available[-1]])
        for affinity in selections:
            with self.subTest(affinity=affinity):
                result, data, logs = self.run_hook(affinity)
                self.assertEqual(result.returncode, 0, result.stdout)
                self.assert_complete(result, data, logs, affinity)

    @unittest.skipUnless(
        hasattr(os, "sched_getaffinity"), "Executable affinity controls require Linux; CI runs them on Linux"
    )
    def test_failure_keeps_later_waves_and_every_log(self):
        affinity = [min(os.sched_getaffinity(0))]
        result, data, logs = self.run_hook(affinity, fail_index=1, exit_code=19)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("shard 1 FAILED (rc=19)", result.stdout)
        self.assert_complete(result, data, logs, affinity)

    @unittest.skipUnless(
        hasattr(os, "sched_getaffinity"), "Executable affinity controls require Linux; CI runs them on Linux"
    )
    def test_timeout_status_is_not_masked(self):
        affinity = sorted(os.sched_getaffinity(0))[:2]
        result, data, logs = self.run_hook(affinity, fail_index=2, exit_code=124)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("shard 2 TIMED OUT after 40m", result.stdout)
        self.assert_complete(result, data, logs, affinity)

    @unittest.skipUnless(
        hasattr(os, "sched_getaffinity"), "Executable affinity controls require Linux; CI runs them on Linux"
    )
    def test_missing_budget_helper_fails_before_any_test(self):
        result, data, logs = self.run_hook([min(os.sched_getaffinity(0))], missing_budget=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(data["calls"], [])
        self.assertEqual(logs, {})


if __name__ == "__main__":
    unittest.main()
