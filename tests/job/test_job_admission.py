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
    take_ticket,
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


def test_a_waiting_job_says_why_again_only_when_its_reason_changes(tmp_path: Path) -> None:
    said: list[str] = []
    naps: list[float] = []
    one = Claim(name="one.service", cap=4 * GIB, anon=GIB, unclaimed=3 * GIB)
    two = Claim(name="two.service", cap=2 * GIB, anon=0, unclaimed=2 * GIB)
    # Polls 1 and 2 wait on one unit as memory moves, 3 and 4 on two units, then it fits.
    readings = iter([[one], [one], [one, two], [one, two], []])
    available = iter([12 * GIB, 11 * GIB, 12 * GIB, 13 * GIB, 40 * GIB])
    machine = Machine(
        total=64 * GIB,
        available=lambda: next(available),
        resident=lambda _pid: 0,
        capped=lambda: next(readings),
    )

    admit(
        tmp_path, _entry("waits", 6 * GIB), said.append, machine, reserve=8 * GIB, nap=naps.append
    )

    assert len(naps) == 4
    assert len(said) == 2
    first, second = said
    # The same facts `utilifex-job status` prints: need, available, shortfall, the units.
    assert "needs 17.0G" in first
    assert "12.0G available, 5.0G short" in first
    assert "one.service cap 4.0G anon 1.0G" in first
    assert "two.service" not in first
    assert "needs 19.0G" in second
    assert "two.service cap 2.0G anon 0M" in second
    assert all("see `utilifex-job status`" in line for line in said)


def test_a_job_behind_earlier_ones_names_them_and_says_so_again_as_they_start(
    tmp_path: Path,
) -> None:
    earlier = [
        Entry.for_process(os.getpid(), label=label, memory=GIB, kind="run")
        for label in ("first", "second")
    ]
    tickets = [take_ticket(tmp_path, entry) for entry in earlier]
    naps: list[float] = []

    def nap(seconds: float) -> None:
        naps.append(seconds)
        # Each earlier job starts after two polls.
        if len(naps) % 2 == 0:
            tickets.pop(0).unlink()

    said: list[str] = []
    admit(tmp_path, _entry("later", GIB), said.append, _machine([40 * GIB]), reserve=GIB, nap=nap)

    assert len(naps) == 4
    behind_two = (
        "waiting for memory behind 2 jobs that arrived first: first, second;"
        " see `utilifex-job status`"
    )
    behind_one = (
        "waiting for memory behind 1 job that arrived first: second; see `utilifex-job status`"
    )
    assert said == [behind_two, behind_one]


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


def test_a_ticket_whose_process_id_was_reused_does_not_hold_a_job_back(tmp_path: Path) -> None:
    # The id is this live process's, the start time is not: the ticket's tool is gone.
    stale = Entry(pid=os.getpid(), created=0.0, label="gone", memory=GIB, kind="run")
    (tmp_path / "waiting").mkdir()
    ticket = tmp_path / "waiting" / f"000000000000000001-{os.getpid()}"
    ticket.write_text(stale.to_json())
    said: list[str] = []

    admit(tmp_path, _entry("now", GIB), said.append, _machine([40 * GIB]), reserve=GIB)

    assert said == []
    assert not ticket.exists()


def test_a_later_job_waits_behind_an_earlier_one_even_if_it_would_fit(tmp_path: Path) -> None:
    # An earlier job is waiting: its ticket is older and its tool (this process) is alive.
    (tmp_path / "waiting").mkdir()
    (tmp_path / "waiting" / f"000000000000000001-{os.getpid()}").write_text(
        _entry("earlier", GIB).to_json()
    )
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
