"""Admission: a job waits until its memory fits beside the running jobs, in arrival order."""

from __future__ import annotations

import os
from dataclasses import replace
from pathlib import Path

import pytest

from utilifex.job.admission import (
    RESERVE_FRACTION,
    Entry,
    Machine,
    admit,
    leave,
    reserve_bytes,
    running,
    unclaimed_need,
)
from utilifex.job.claims import Claim
from utilifex.job.errors import JobToolError

from .support import Bench, wait_until

GIB = 2**30


def _machine(available: list[int], total: int = 64 * GIB, resident: int = 0) -> Machine:
    """A machine whose available memory reads the next value of `available`, then the last."""
    readings = iter(available)
    last = [available[-1]]

    def read() -> int:
        last[0] = next(readings, last[0])
        return last[0]

    return Machine(total=total, available=read, resident=lambda _pid: resident)


def _entry(label: str, memory: int, pid: int | None = None) -> Entry:
    return Entry.for_process(pid or os.getpid(), label=label, memory=memory, kind="run")


def test_the_default_reserve_is_earlyooms_tenth_of_the_machine(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.delenv("UTILIFEX_JOB_RESERVE", raising=False)

    assert RESERVE_FRACTION == 0.10
    assert reserve_bytes(60 * GIB) == 6 * GIB


def test_a_stated_reserve_replaces_the_default(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("UTILIFEX_JOB_RESERVE", "8G")

    assert reserve_bytes(60 * GIB) == 8 * GIB


def test_a_running_job_claims_what_it_has_not_yet_used() -> None:
    held = [_entry("a", 14 * GIB), _entry("b", 4 * GIB)]

    # Each job may still grow to its request; what it already holds is no longer available.
    assert unclaimed_need(6 * GIB, held, resident=lambda _pid: 5 * GIB) == (6 + 9 + 0) * GIB
    assert unclaimed_need(6 * GIB, [], resident=lambda _pid: 0) == 6 * GIB


def test_a_job_that_fits_is_admitted_at_once_and_listed_as_running(tmp_path: Path) -> None:
    said: list[str] = []

    admit(tmp_path, _entry("fits", 6 * GIB), said.append, _machine([40 * GIB]), reserve=8 * GIB)

    assert said == []
    assert [entry.label for entry in running(tmp_path)] == ["fits"]


def test_a_job_that_does_not_fit_waits_until_it_does_and_says_why(tmp_path: Path) -> None:
    said: list[str] = []
    naps: list[float] = []
    machine = _machine([10 * GIB, 10 * GIB, 20 * GIB])

    admit(
        tmp_path, _entry("waits", 6 * GIB), said.append, machine, reserve=8 * GIB, nap=naps.append
    )

    assert len(naps) == 2
    assert len(said) == 1
    assert "waiting for memory" in said[0]
    assert [entry.label for entry in running(tmp_path)] == ["waits"]


def test_a_job_waits_while_capped_units_may_still_claim_what_it_needs(tmp_path: Path) -> None:
    said: list[str] = []
    naps: list[float] = []
    # A unit some other tool started: it may still grow by 3 GiB.
    units = [Claim(name="svc.service", cap=4 * GIB, anon=GIB, unclaimed=3 * GIB)]
    machine = replace(_machine([16 * GIB, 16 * GIB, 20 * GIB]), capped=lambda: units)

    # 6 GiB fits beside the reserve in 16 GiB, and not beside the unit's 3 GiB as well.
    admit(
        tmp_path, _entry("waits", 6 * GIB), said.append, machine, reserve=8 * GIB, nap=naps.append
    )

    assert len(naps) == 2
    assert "svc.service cap 4.0G anon 1.0G" in said[0]


def test_a_job_larger_than_the_machine_is_refused(tmp_path: Path) -> None:
    machine = _machine([60 * GIB], total=64 * GIB)

    with pytest.raises(JobToolError, match="more than this machine"):
        admit(tmp_path, _entry("huge", 60 * GIB), lambda _line: None, machine, reserve=8 * GIB)

    assert running(tmp_path) == []
    assert list(tmp_path.glob("waiting/*")) == []


def test_leaving_removes_the_job_from_the_running_list(tmp_path: Path) -> None:
    entry = _entry("done", GIB)
    admit(tmp_path, entry, lambda _line: None, _machine([40 * GIB]), reserve=GIB)

    leave(tmp_path, entry)

    assert running(tmp_path) == []


def test_a_job_whose_tool_died_no_longer_counts(tmp_path: Path) -> None:
    # No process has this id: the entry is what a killed tool leaves behind.
    dead = Entry(pid=2**22 + 12345, created=0.0, label="dead", memory=50 * GIB, kind="run")
    (tmp_path / "running").mkdir()
    (tmp_path / "running" / f"{dead.pid}.json").write_text(dead.to_json())

    admit(
        tmp_path, _entry("live", 6 * GIB), lambda _line: None, _machine([20 * GIB]), reserve=8 * GIB
    )

    assert [entry.label for entry in running(tmp_path)] == ["live"]


def test_a_later_job_waits_behind_an_earlier_one_even_if_it_would_fit(tmp_path: Path) -> None:
    # An earlier job is waiting: its ticket is older and its tool (this process) is alive.
    (tmp_path / "waiting").mkdir()
    (tmp_path / "waiting" / f"000000000000000001-{os.getpid()}").touch()
    naps: list[float] = []

    def nap(seconds: float) -> None:
        naps.append(seconds)
        if len(naps) == 2:
            (tmp_path / "waiting" / f"000000000000000001-{os.getpid()}").unlink()

    said: list[str] = []
    admit(tmp_path, _entry("later", GIB), said.append, _machine([40 * GIB]), reserve=GIB, nap=nap)

    assert len(naps) == 2
    assert "behind" in said[0]


def test_a_running_job_is_listed_while_it_runs_and_not_after(bench: Bench) -> None:
    tool = bench.start("run", "--memory", "300M", "listed", "--", *bench.hold("a"))
    wait_until(lambda: bench.has("start a"), "the job starts")

    during = [(entry.label, entry.memory, entry.kind) for entry in running(bench.state)]
    bench.release("a")

    assert tool.wait() == 0
    assert during == [("listed", 300 * 2**20, "run")]
    assert running(bench.state) == []


def test_a_job_larger_than_the_machine_never_starts(bench: Bench) -> None:
    marker = bench.root / "ran"

    done = bench.run("run", "--memory", "100000G", "huge", "--", "touch", str(marker))

    assert done.returncode == 125
    assert "more than this machine" in done.stderr
    assert not marker.exists()
