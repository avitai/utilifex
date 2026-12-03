"""The memory a job is given when it does not state one: sized from the ledger."""

from __future__ import annotations

import json
import math
from typing import Any

import pytest

from utilifex.job.sizing import AFTER_KILL, MARGIN, sized_memory

from .support import Bench

MIB = 2**20
GIB = 2**30


def _whole_mib(size: float) -> int:
    return math.ceil(size / MIB) * MIB


def _record(**fields: Any) -> dict[str, Any]:
    base: dict[str, Any] = {
        "label": "repo",
        "memory": 4 * GIB,
        "peak_bytes": GIB,
        "peak_kind": "kernel",
        "events": {"max": 0, "oom_kill": 0},
        "status": 0,
    }
    return {**base, **fields}


def test_the_published_margins_are_the_constants() -> None:
    # Autopilot and the Vertical Pod Autoscaler add 15% over peak usage; the autoscaler raises
    # a limit by 20% after an out-of-memory kill.
    assert MARGIN == 1.15
    assert AFTER_KILL == 1.2


def test_no_record_for_the_label_gives_no_size() -> None:
    assert sized_memory("repo", []) is None
    assert sized_memory("repo", [_record(label="other")]) is None


def test_one_clean_record_gives_its_peak_with_the_margin() -> None:
    assert sized_memory("repo", [_record(peak_bytes=1000 * MIB)]) == 1150 * MIB


def test_the_largest_of_several_peaks_decides() -> None:
    records = [_record(peak_bytes=size * MIB) for size in (800, 2000, 1200)]

    assert sized_memory("repo", records) == 2300 * MIB


def test_the_size_is_rounded_up_to_a_whole_mebibyte() -> None:
    assert sized_memory("repo", [_record(peak_bytes=100 * MIB + 1)]) == 116 * MIB


@pytest.mark.parametrize(
    "killed",
    [
        {"status": 137},
        {"events": {"max": 0, "oom_kill": 2}},
        # Held at its limit without a kill: the peak is censored, a lower bound.
        {"events": {"max": 4293, "oom_kill": 0}},
        {"peak_bytes": 2 * GIB},
    ],
)
def test_a_job_that_met_its_limit_is_sized_from_the_limit(killed: dict[str, Any]) -> None:
    record = _record(**{"memory": 2 * GIB, "peak_bytes": 2 * GIB - 4096, **killed})

    assert sized_memory("repo", [record]) == _whole_mib(2 * GIB * 1.2)


def test_a_later_clean_run_under_a_larger_limit_outranks_an_old_kill() -> None:
    records = [
        _record(memory=64 * MIB, peak_bytes=64 * MIB, status=137),
        _record(memory=GIB, peak_bytes=300 * MIB),
    ]

    assert sized_memory("repo", records) == 345 * MIB


def test_a_sampled_peak_above_what_was_declared_sizes_the_next_run() -> None:
    # Where nothing enforces the limit a job can overrun it; the sample is then the evidence.
    record = _record(memory=GIB, peak_bytes=2 * GIB, peak_kind="sampled", events=None)

    assert sized_memory("repo", [record]) == _whole_mib(2 * GIB * 1.15)


def test_a_record_with_no_peak_and_no_limit_says_nothing() -> None:
    assert sized_memory("repo", [_record(memory=None, peak_bytes=None, events=None)]) is None


def test_a_job_without_memory_and_without_a_record_is_refused(bench: Bench) -> None:
    done = bench.run("run", "fresh", "--", "true", memory=None)

    assert done.returncode == 125
    assert "no record" in done.stderr
    assert "--memory" in done.stderr


def test_a_job_without_memory_is_given_the_size_its_record_supports(bench: Bench) -> None:
    program = "x = b'x' * (100 * 2**20); import time; time.sleep(0.6)"
    bench.run("run", "--memory", "1G", "repo", "--", "python3", "-c", program)

    sized = bench.run("run", "repo", "--", "true", memory=None)

    first, second = (
        json.loads(line) for line in (bench.state / "jobs.jsonl").read_text().splitlines()
    )
    assert sized.returncode == 0
    assert "sized from 1 record" in sized.stderr
    assert second["memory"] is not None
    assert first["peak_bytes"] * 1.15 <= second["memory"] < first["peak_bytes"] * 1.15 + MIB
