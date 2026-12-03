"""Every job leaves one line in the ledger, with the most memory it held."""

from __future__ import annotations

import json
import signal
import sys
from typing import Any

from utilifex.job.runner import GroupRunner

from .support import Bench, linux_only, wait_until

MIB = 2**20
# A program that holds about 100 MiB of touched memory for long enough to be sampled.
HOLD_100_MIB = "x = b'x' * (100 * 2**20); import time; time.sleep(0.6)"


def _records(bench: Bench) -> list[dict[str, Any]]:
    ledger = bench.state / "jobs.jsonl"
    if not ledger.exists():
        return []
    return [json.loads(line) for line in ledger.read_text().splitlines()]


def test_a_finished_job_is_recorded_with_what_it_declared(bench: Bench) -> None:
    done = bench.run("run", "--memory", "500M", "myrepo", "--", "sh", "-c", "exit 4")

    (record,) = _records(bench)
    assert done.returncode == 4
    assert record["label"] == "myrepo"
    assert record["kind"] == "run"
    assert record["command"] == ["sh", "-c", "exit 4"]
    assert record["memory"] == 500 * MIB
    assert record["status"] == 4
    assert record["enforced"] == (sys.platform == "linux")
    assert record["started"] <= record["ended"]


def test_each_job_adds_a_line_and_a_measurement_is_marked(bench: Bench) -> None:
    bench.run("run", "one", "--", "true")
    bench.run("measure", "--wait", "5", "two", "--", "true")

    kinds = [(record["label"], record["kind"], record["memory"]) for record in _records(bench)]
    assert kinds == [("one", "run", 256 * MIB), ("two", "measure", 256 * MIB)]


def test_a_job_stopped_by_a_signal_to_the_tool_is_recorded(bench: Bench) -> None:
    tool = bench.start("run", "stopped", "--", *bench.hold("a"))
    wait_until(lambda: bench.has("start a"), "the job starts")

    tool.send_signal(signal.SIGTERM)

    assert tool.wait() == 143
    (record,) = _records(bench)
    assert record["status"] == 143


@linux_only
def test_on_linux_the_peak_is_the_kernels_figure_for_the_whole_job(bench: Bench) -> None:
    # The memory is held by a child of the command, as a test worker holds it.
    program = f'{sys.executable} -c "{HOLD_100_MIB}"'
    bench.run("run", "--memory", "1G", "peak", "--", "sh", "-c", program)

    (record,) = _records(bench)
    assert record["peak_kind"] == "kernel"
    assert 100 * MIB <= record["peak_bytes"] < 400 * MIB
    assert record["events"]["oom_kill"] == 0
    assert record["events"]["max"] == 0


@linux_only
def test_a_job_killed_at_its_limit_is_recorded_as_killed(bench: Bench) -> None:
    program = "python3 -c \"x = b'x' * (256 * 1024 * 1024)\"; sleep 30"
    done = bench.run("run", "--memory", "64M", "oom", "--", "bash", "-c", program)

    (record,) = _records(bench)
    assert done.returncode == 137
    assert record["status"] == 137
    assert record["events"]["oom_kill"] >= 1
    assert record["peak_bytes"] >= 48 * MIB


def test_without_a_kernel_figure_the_peak_is_the_largest_sample() -> None:
    runner = GroupRunner(sample_seconds=0.02)

    outcome = runner.run("label", [sys.executable, "-c", HOLD_100_MIB], None, "run")

    assert outcome.status == 0
    assert outcome.peak_kind == "sampled"
    assert outcome.peak_bytes is not None
    assert outcome.peak_bytes >= 100 * MIB
