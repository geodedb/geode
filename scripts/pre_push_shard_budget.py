#!/usr/bin/env python3
"""Divide the allocated CPU affinity across the four pre-push Zig schedulers.

This bounds build jobs, not threads created inside an individual test. Small
affinities run all four shards in waves. No test, timeout or runtime deadline
is changed. Affinity discovery failure conservatively schedules one job.
"""

import os


def allocated_cpus():
    affinity = getattr(os, "sched_getaffinity", None)
    if affinity is not None:
        try:
            return max(1, len(affinity(0)))
        except OSError:
            return 1
    process_count = getattr(os, "process_cpu_count", os.cpu_count)
    return max(1, process_count() or 1)


def shard_budget(cpus):
    if cpus < 1:
        raise ValueError("CPU budget must be positive")
    parallel_shards = min(4, cpus)
    return parallel_shards, cpus // parallel_shards


if __name__ == "__main__":
    print(*shard_budget(allocated_cpus()))
