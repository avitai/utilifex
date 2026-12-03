"""`utilifex-job status`: what runs, what waits and why, read without a lock and without a write.

The report is built from the tool's records under the state directory and from readings of the
machine. The readings are injected here (`status.Readings`), so the arithmetic, the reasons and
the JSON are tested on any system, the path of a system without cgroups included. The command
itself is tested against jobs the bench starts.
"""

from __future__ import annotations

import fcntl
import json
import os
import subprocess
import sys
from collections.abc import Callable, Iterator, Sequence
from pathlib import Path
from typing import Any

import pytest

from utilifex.job import display, status, why
from utilifex.job.admission import Entry, Machine, Usage, enter, take_ticket
from utilifex.job.claims import Claim
from utilifex.job.errors import LockWaitExpiredError
from utilifex.job.holders import PlaceRecord, standings
from utilifex.job.locks import Place

from .support import UNIT_PREFIX, Bench, cgroup_node, linux_only, wait_until

GIB = 2**30
MIB = 2**20
TOTAL = 64 * GIB
RESERVE = GIB
DEAD_PID = 2**22 + 12345

TOP_KEYS = {
    "schema_version",
    "generated_at",
    "state_directory",
    "quiet",
    "admissible_bytes",
    "limits_enforced",
    "enforcement",
    "memory",
    "running",
    "waiting",
    "locks",
    "units",
    "stray_scopes",
}
MEMORY_KEYS = {"total_bytes", "available_bytes", "reserve_bytes", "unclaimed_bytes"}
RUNNING_KEYS = {
    "pid",
    "label",
    "kind",
    "memory_bytes",
    "age_seconds",
    "anon_bytes",
    "anon_kind",
    "unit",
}
WAITING_KEYS = {
    "pid",
    "label",
    "kind",
    "memory_bytes",
    "waited_seconds",
    "waits_for",
    "reason",
    "need_bytes",
    "available_bytes",
    "shortfall_bytes",
    "ahead",
    "lock",
    "mode",
    "held_by",
}
PARTY_KEYS = {"pid", "label", "kind", "memory_bytes", "mode", "age_seconds"}
UNIT_KEYS = {"unit", "cap_bytes", "anon_bytes", "unclaimed_bytes"}


@pytest.fixture
def live() -> Iterator[Callable[[], int]]:
    """Start processes that stay alive through the test: the tool processes records name."""
    started: list[subprocess.Popen[bytes]] = []

    def start() -> int:
        process = subprocess.Popen(["sleep", "300"])  # noqa: S607
        started.append(process)
        return process.pid

    yield start
    for process in started:
        process.kill()
        process.wait()


def _readings(
    *,
    now: float,
    available: int = 40 * GIB,
    units: Sequence[Claim] = (),
    scopes: list[str] | None = None,
    enforcement: status.Enforcement = status.ENFORCED,
    anon: Usage | None = None,
) -> status.Readings:
    held = anon or Usage(amount=100 * MIB, kind="kernel")
    return status.Readings(
        machine=Machine(
            total=TOTAL,
            available=lambda: available,
            resident=lambda _pid: held.amount,
            capped=lambda: list(units),
        ),
        usage=lambda _pid: held,
        scopes=scopes,
        enforcement=enforcement,
        reserve=RESERVE,
        now=now,
    )


def _entry(pid: int, label: str, memory: int, kind: str = "run") -> Entry:
    return Entry.for_process(pid, label=label, memory=memory, kind=kind)


def _running(directory: Path, entry: Entry, *, since: float) -> None:
    """List `entry` as admitted and holding the machine lock as its kind holds it."""
    if entry.kind == "run":
        enter(directory, entry, Machine(TOTAL, lambda: 0, lambda _pid: 0), reserve=RESERVE)
    mode = "shared" if entry.kind == "run" else "exclusive"
    PlaceRecord(directory, entry).mark([Place(lock="machine", mode=mode, held=True, since=since)])


def _tree(directory: Path) -> list[tuple[str, bytes, int]]:
    """Every file under `directory` with its contents and modification time."""
    return sorted(
        (str(path.relative_to(directory)), path.read_bytes(), path.stat().st_mtime_ns)
        for path in directory.rglob("*")
        if path.is_file()
    )


def test_an_empty_machine_is_quiet_and_admits_all_it_has_beyond_the_reserve(
    tmp_path: Path,
) -> None:
    snap = status.snapshot(tmp_path, _readings(now=1.8e9))

    assert snap.quiet
    assert snap.admissible == 40 * GIB - RESERVE
    assert (snap.running, snap.waiting, snap.units) == ((), (), ())
    table = display.as_table(snap)
    assert "quiet: yes, a measurement would start now" in table
    assert "admits now: up to 39.0G for a new run" in table
    assert "limits enforced: yes (cgroup v2, systemd user manager)" in table


def test_a_missing_state_directory_is_read_as_empty_and_not_made(tmp_path: Path) -> None:
    absent = tmp_path / "absent"

    snap = status.snapshot(absent, _readings(now=1.8e9))

    assert snap.quiet
    assert not absent.exists()
    assert f"state directory: {absent} (absent: no job has run here)" in display.as_table(snap)


def test_a_running_job_is_a_row_with_its_memory_age_and_unit(
    tmp_path: Path, live: Callable[[], int]
) -> None:
    entry = _entry(live(), "myrepo", 6 * GIB)
    _running(tmp_path, entry, since=entry.created + 5)
    unit = f"{UNIT_PREFIX}-myrepo-20261203T120000-{entry.pid}.scope"

    snap = status.snapshot(tmp_path, _readings(now=entry.created + 125, scopes=[unit]))

    (row,) = snap.running
    assert (row.label, row.kind, row.memory, row.age, row.unit) == (
        "myrepo",
        "run",
        6 * GIB,
        120,
        unit,
    )
    assert (row.anon, row.anon_kind) == (100 * MIB, "kernel")
    assert not snap.quiet
    assert snap.stray_scopes == ()
    # The job may still grow by 6 GiB less the 100 MiB it holds.
    assert snap.unclaimed == 6 * GIB - 100 * MIB
    assert snap.admissible == 40 * GIB - RESERVE - (6 * GIB - 100 * MIB)
    table = display.as_table(snap)
    assert "quiet: no, the machine lock is held by 1 job" in table
    assert unit in table
    assert "0:02:00" in table


def test_waiting_jobs_are_listed_in_arrival_order_each_with_its_reason(
    tmp_path: Path, live: Callable[[], int]
) -> None:
    first = _entry(live(), "big", 30 * GIB)
    second = _entry(live(), "small", GIB)
    take_ticket(tmp_path, first)
    take_ticket(tmp_path, second)
    units = [Claim(name="svc.service", cap=4 * GIB, anon=GIB, unclaimed=3 * GIB)]

    snap = status.snapshot(
        tmp_path, _readings(now=second.created + 60, available=20 * GIB, units=units)
    )

    assert [row.label for row in snap.waiting] == ["big", "small"]
    big, small = snap.waiting
    # Slurm's two pending reasons: no room (Resources), and others ahead (Priority).
    assert (big.waits_for, big.need, big.available, big.shortfall) == (
        "memory",
        30 * GIB + 3 * GIB + RESERVE,
        20 * GIB,
        14 * GIB,
    )
    assert "needs 34.0G, 20.0G available, 14.0G short" in big.reason
    assert (small.waits_for, small.ahead) == ("earlier_jobs", 1)
    assert "1 job arrived first: big" in small.reason
    # A new run would queue behind both, whatever room there is.
    assert snap.admissible == 0
    assert snap.quiet
    table = display.as_table(snap)
    assert "admits now: nothing until 2 waiting jobs start" in table
    assert table.index("big") < table.index("small")


def test_a_held_lock_names_its_holder_in_each_mode_and_who_waits(
    tmp_path: Path, live: Callable[[], int]
) -> None:
    heavy = _entry(live(), "gate", 6 * GIB)
    window = _entry(live(), "bench", 2 * GIB, kind="measure")
    _running(tmp_path, heavy, since=heavy.created)
    PlaceRecord(tmp_path, window).mark(
        [
            Place(lock="intent", mode="exclusive", held=True, since=window.created),
            Place(lock="machine", mode="exclusive", held=False, since=window.created),
        ]
    )

    snap = status.snapshot(tmp_path, _readings(now=window.created + 30))

    intent, machine = snap.locks["intent"], snap.locks["machine"]
    assert [(party.label, party.mode) for party in intent.held] == [("bench", "exclusive")]
    assert [(party.label, party.mode) for party in machine.held] == [("gate", "shared")]
    assert [(party.label, party.mode) for party in machine.waiting] == [("bench", "exclusive")]
    assert intent.waiting == ()
    (waits,) = snap.waiting
    assert (waits.label, waits.waits_for, waits.lock, waits.mode) == (
        "bench",
        "lock",
        "machine",
        "exclusive",
    )
    assert [party.label for party in waits.held_by] == ["gate"]
    assert [row.label for row in snap.running] == ["gate"]
    assert not snap.quiet
    table = display.as_table(snap)
    assert "intent   held     exclusive  bench" in table
    assert "machine  held     shared     gate" in table
    assert "machine  waiting  exclusive  bench" in table


def test_records_of_dead_processes_are_ignored_and_left_where_they_are(tmp_path: Path) -> None:
    dead = Entry(pid=DEAD_PID, created=0.0, label="dead", memory=50 * GIB, kind="run")
    for name in ("running", "holders", "waiting"):
        (tmp_path / name).mkdir()
    (tmp_path / "running" / f"{DEAD_PID}.json").write_text(dead.to_json())
    places = [{"lock": "machine", "mode": "shared", "held": True, "since": 0.0}]
    (tmp_path / "holders" / f"{DEAD_PID}.json").write_text(
        json.dumps({**json.loads(dead.to_json()), "places": places})
    )
    (tmp_path / "waiting" / f"{1:018d}-{DEAD_PID}").write_text(dead.to_json())
    before = _tree(tmp_path)

    snap = status.snapshot(tmp_path, _readings(now=1.8e9))

    assert (snap.running, snap.waiting) == ((), ())
    assert snap.locks["machine"].held == ()
    assert snap.quiet
    assert snap.admissible == 40 * GIB - RESERVE
    assert _tree(tmp_path) == before


def test_a_capped_unit_the_tool_did_not_start_is_listed_and_counted(
    tmp_path: Path, live: Callable[[], int]
) -> None:
    entry = _entry(live(), "myrepo", GIB)
    _running(tmp_path, entry, since=entry.created)
    scope = f"{UNIT_PREFIX}-myrepo-20261203T120000-{entry.pid}.scope"
    units = [
        Claim(name="svc.service", cap=4 * GIB, anon=GIB, unclaimed=3 * GIB),
        Claim(
            name=scope,
            cap=GIB,
            anon=100 * MIB,
            unclaimed=GIB - 100 * MIB,
            jobs=frozenset({entry.pid}),
        ),
    ]

    snap = status.snapshot(tmp_path, _readings(now=entry.created, units=units, scopes=[scope]))

    assert snap.units is not None
    assert [(unit.name, unit.cap, unit.anon, unit.unclaimed) for unit in snap.units] == [
        ("svc.service", 4 * GIB, GIB, 3 * GIB)
    ]
    # The job counts once, by its scope, beside the foreign unit.
    assert snap.unclaimed == 3 * GIB + GIB - 100 * MIB
    assert snap.admissible == 40 * GIB - RESERVE - snap.unclaimed
    # A foreign unit holds no lock: it does not keep a measurement out.
    assert snap.locks["intent"].held == ()
    table = display.as_table(snap)
    assert "CAPPED UNITS THE TOOL DID NOT START" in table
    assert "svc.service" in table


def test_a_listed_job_scope_with_no_live_job_is_stray_and_breaks_the_quiet(tmp_path: Path) -> None:
    stray = f"{UNIT_PREFIX}-gone-20261203T120000-{DEAD_PID}.scope"

    snap = status.snapshot(tmp_path, _readings(now=1.8e9, scopes=[stray]))

    assert snap.stray_scopes == (stray,)
    assert not snap.quiet
    assert "quiet: no, stray job scopes are listed" in display.as_table(snap)


def test_the_json_document_has_stable_keys_and_exact_bytes(
    tmp_path: Path, live: Callable[[], int]
) -> None:
    heavy = _entry(live(), "gate", 6 * GIB)
    queued = _entry(live(), "late", 30 * GIB)
    _running(tmp_path, heavy, since=heavy.created + 2)
    take_ticket(tmp_path, queued)
    scope = f"{UNIT_PREFIX}-gate-20261203T120000-{heavy.pid}.scope"
    units = [Claim(name="svc.service", cap=4 * GIB, anon=GIB, unclaimed=3 * GIB)]
    now = queued.created + 7
    readings = _readings(now=now, available=20 * GIB, units=units, scopes=[scope])

    document: dict[str, Any] = json.loads(display.as_json(status.snapshot(tmp_path, readings)))

    assert set(document) == TOP_KEYS
    assert document["schema_version"] == 1
    assert document["state_directory"] == str(tmp_path)
    assert document["limits_enforced"] is True
    assert document["enforcement"] == "cgroup v2, systemd user manager"
    assert document["quiet"] is False
    assert document["admissible_bytes"] == 0
    unclaimed = 3 * GIB + 6 * GIB - 100 * MIB
    assert document["memory"] == {
        "total_bytes": 64 * GIB,
        "available_bytes": 20 * GIB,
        "reserve_bytes": GIB,
        "unclaimed_bytes": unclaimed,
    }
    (running,) = document["running"]
    assert set(running) == RUNNING_KEYS
    assert running == {
        "pid": heavy.pid,
        "label": "gate",
        "kind": "run",
        "memory_bytes": 6 * GIB,
        "age_seconds": int(now - heavy.created - 2),
        "anon_bytes": 100 * MIB,
        "anon_kind": "kernel",
        "unit": scope,
    }
    (waiting,) = document["waiting"]
    assert set(waiting) == WAITING_KEYS
    assert {key: waiting[key] for key in WAITING_KEYS - {"reason"}} == {
        "pid": queued.pid,
        "label": "late",
        "kind": "run",
        "memory_bytes": 30 * GIB,
        "waited_seconds": 7,
        "waits_for": "memory",
        "need_bytes": 30 * GIB + unclaimed + GIB,
        "available_bytes": 20 * GIB,
        "shortfall_bytes": 30 * GIB + unclaimed + GIB - 20 * GIB,
        "ahead": 0,
        "lock": None,
        "mode": None,
        "held_by": [],
    }
    assert set(document["locks"]) == {"intent", "machine"}
    assert document["locks"]["intent"] == {"held": [], "waiting": []}
    (holder,) = document["locks"]["machine"]["held"]
    assert set(holder) == PARTY_KEYS
    assert (holder["label"], holder["mode"], holder["memory_bytes"]) == ("gate", "shared", 6 * GIB)
    (unit,) = document["units"]
    assert set(unit) == UNIT_KEYS
    assert unit == {
        "unit": "svc.service",
        "cap_bytes": 4 * GIB,
        "anon_bytes": GIB,
        "unclaimed_bytes": 3 * GIB,
    }
    assert document["stray_scopes"] == []


def test_a_snapshot_takes_no_lock_and_writes_nothing(
    tmp_path: Path, live: Callable[[], int], monkeypatch: pytest.MonkeyPatch
) -> None:
    entry = _entry(live(), "myrepo", GIB)
    _running(tmp_path, entry, since=entry.created)
    take_ticket(tmp_path, _entry(live(), "next", GIB))
    (tmp_path / "running" / f"{DEAD_PID}.json").write_text(
        Entry(pid=DEAD_PID, created=0.0, label="dead", memory=GIB, kind="run").to_json()
    )
    before = _tree(tmp_path)
    taken: list[object] = []

    def refuse(*arguments: object) -> None:
        taken.append(arguments)
        raise AssertionError("status took a lock")

    monkeypatch.setattr(fcntl, "flock", refuse)
    monkeypatch.setattr(fcntl, "lockf", refuse)

    snap = status.snapshot(tmp_path, _readings(now=entry.created))

    assert taken == []
    assert [row.label for row in snap.running] == ["myrepo"]
    assert _tree(tmp_path) == before


def test_off_linux_memory_is_sampled_units_are_not_read_and_limits_are_a_request(
    tmp_path: Path, live: Callable[[], int]
) -> None:
    entry = _entry(live(), "myrepo", GIB)
    _running(tmp_path, entry, since=entry.created)

    # The readings macOS gives, taken on this system: the path of a system without cgroups.
    readings = status.Readings.this(platform="darwin")
    snap = status.snapshot(tmp_path, readings)

    assert readings.enforcement == status.REQUEST_ONLY
    assert readings.scopes is None
    assert readings.machine.capped() == []
    (row,) = snap.running
    assert (row.anon_kind, row.unit) == ("sampled", None)
    assert snap.units is None
    assert snap.stray_scopes is None
    table = display.as_table(snap)
    assert (
        "limits enforced: no (this system has no kernel-enforced limit for a process tree;"
        " declared memory is a request)"
    ) in table
    assert "* sampled" in table
    assert "CAPPED UNITS" not in table
    document = json.loads(display.as_json(snap))
    assert (document["units"], document["stray_scopes"]) == (None, None)
    assert document["limits_enforced"] is False


def test_the_table_fits_in_100_columns_for_ordinary_labels(
    tmp_path: Path, live: Callable[[], int]
) -> None:
    entry = _entry(live(), "my-repository", 12 * GIB)
    _running(tmp_path, entry, since=entry.created)
    window = _entry(live(), "benchmarks", 2 * GIB, kind="measure")
    PlaceRecord(tmp_path, window).mark(
        [
            Place(lock="intent", mode="exclusive", held=True, since=window.created),
            Place(lock="machine", mode="exclusive", held=False, since=window.created),
        ]
    )
    take_ticket(tmp_path, _entry(live(), "another-repository", 40 * GIB))
    take_ticket(tmp_path, _entry(live(), "third-repository", 8 * GIB))
    scope = f"{UNIT_PREFIX}-my-repository-20261203T120000-{entry.pid}.scope"
    stray = f"{UNIT_PREFIX}-gone-repository-20261203T120000-{DEAD_PID}.scope"
    units = [Claim(name="app-something.service", cap=4 * GIB, anon=GIB, unclaimed=3 * GIB)]
    readings = _readings(now=entry.created, units=units, scopes=[scope, stray])

    table = display.as_table(status.snapshot(tmp_path, readings))

    assert "quiet: no, the machine lock is held by 1 job; a measurement waits ahead;" in table
    lines = table.splitlines()
    assert len(lines) > 30
    # The state directory's line is as long as its path, which the table cannot shorten.
    assert lines[1] == f"state directory: {tmp_path}"
    assert [line for line in lines[2:] if len(line) > 100] == []


# The command, against jobs the bench starts.


def _status(bench: Bench, **extra: str) -> dict[str, Any]:
    done = bench.run("status", "--json", memory=None, env=bench.env(**extra))
    assert done.returncode == 0, done.stderr
    document: dict[str, Any] = json.loads(done.stdout)
    return document


def test_the_command_on_an_empty_machine_prints_the_table_and_exits_0(bench: Bench) -> None:
    done = bench.run("status", memory=None)

    assert done.returncode == 0, done.stderr
    assert "quiet: yes, a measurement would start now" in done.stdout
    assert "admits now: up to" in done.stdout
    # The bench's view of the user manager's cgroup is empty: it names no memory controller.
    assert "limits enforced: no (" in done.stdout
    if sys.platform != "linux":
        assert (
            "limits enforced: no (this system has no kernel-enforced limit for a process tree;"
            " declared memory is a request)"
        ) in done.stdout


def test_the_command_reads_the_view_given_for_the_user_managers_cgroup(bench: Bench) -> None:
    (bench.cgroup / "cgroup.controllers").write_text("cpu memory pids\n", encoding="utf-8")

    document = _status(bench)

    linux = sys.platform == "linux"
    assert document["limits_enforced"] is linux
    assert document["running"] == []
    assert document["quiet"] is True


def test_the_command_does_not_make_a_missing_state_directory(bench: Bench) -> None:
    absent = bench.root / "never-made"

    document = _status(bench, UTILIFEX_JOB_STATE_DIR=str(absent))

    assert document["state_directory"] == str(absent)
    assert not absent.exists()


def test_the_command_lists_a_running_job_and_its_shared_hold(bench: Bench) -> None:
    tool = bench.start("run", "--memory", "300M", "listed", "--", *bench.hold("a"))
    wait_until(lambda: bench.has("start a"), "the job starts")

    document = _status(bench)
    bench.release("a")

    assert tool.wait() == 0
    (row,) = document["running"]
    assert (row["label"], row["kind"], row["memory_bytes"]) == ("listed", "run", 300 * MIB)
    assert row["age_seconds"] >= 0
    if sys.platform == "linux":
        assert row["unit"].startswith(f"{UNIT_PREFIX}-listed-")
        assert row["anon_kind"] == "kernel"
    else:
        assert (row["unit"], row["anon_kind"]) == (None, "sampled")
    (holder,) = document["locks"]["machine"]["held"]
    assert (holder["label"], holder["mode"]) == ("listed", "shared")
    assert document["quiet"] is False


def test_the_command_neither_waits_on_nor_changes_a_measurements_hold(bench: Bench) -> None:
    window = bench.start("measure", "--wait", "5", "bench", "--", *bench.hold("w"))
    wait_until(lambda: bench.has("start w"), "the measurement starts")
    before = _tree(bench.state)

    document = _status(bench)

    after = _tree(bench.state)
    still_held = not bench.lock_is_free("machine", fcntl.LOCK_SH)
    bench.release("w")
    assert window.wait() == 0
    assert still_held
    assert after == before
    (holder,) = document["locks"]["machine"]["held"]
    assert (holder["label"], holder["kind"], holder["mode"]) == ("bench", "measure", "exclusive")
    assert document["quiet"] is False


def test_a_run_queued_behind_a_measurement_shows_the_lock_it_waits_for(bench: Bench) -> None:
    window = bench.start("measure", "--wait", "5", "bench", "--", *bench.hold("w"))
    wait_until(lambda: bench.has("start w"), "the measurement starts")
    late = bench.start("run", "late", "--", *bench.hold("late"))
    wait_until(
        lambda: "waiting for a quiet window to end" in bench.stderr_of(late),
        "the late job says it waits for the window to end",
    )

    document = _status(bench)
    said = bench.stderr_of(late)
    bench.release("w")
    bench.release("late")

    assert (window.wait(), late.wait()) == (0, 0)
    (waits,) = document["waiting"]
    assert (waits["label"], waits["waits_for"], waits["lock"], waits["mode"]) == (
        "late",
        "lock",
        "machine",
        "shared",
    )
    assert [party["label"] for party in waits["held_by"]] == ["bench"]
    assert "the measurement bench holds the machine lock" in said
    assert "see `utilifex-job status`" in said


@linux_only
def test_a_job_waiting_for_memory_shows_its_shortfall_and_the_unit_it_waits_on(
    bench: Bench,
) -> None:
    cgroup_node(bench.cgroup, delegates=True)
    cgroup_node(bench.cgroup / "app.slice", delegates=True)
    cgroup_node(bench.cgroup / "app.slice" / "huge.service", limit=str(2**40))
    held = bench.start("run", "probe", "--", "true")
    wait_until(lambda: "waiting for memory" in bench.stderr_of(held), "the job waits for memory")

    document = _status(bench)
    said = bench.stderr_of(held)
    held.terminate()

    assert held.wait() != 0
    (waits,) = document["waiting"]
    assert (waits["label"], waits["waits_for"], waits["ahead"]) == ("probe", "memory", 0)
    assert waits["shortfall_bytes"] == waits["need_bytes"] - waits["available_bytes"] > 0
    assert [unit["unit"] for unit in document["units"]] == ["huge.service"]
    assert "short (running: huge.service cap 1024.0G anon 0M)" in said
    assert said.count("waiting for memory") == 1
    assert "see `utilifex-job status`" in said


# What a waiting or refused job says, from the same snapshot.


def _expired(lock: str) -> LockWaitExpiredError:
    return LockWaitExpiredError(lock, wait_seconds=60, waited_seconds=60.4)


def _mark(directory: Path, entry: Entry, *places: tuple[str, str, bool]) -> None:
    PlaceRecord(directory, entry).mark(
        [Place(lock=lock, mode=mode, held=held, since=entry.created) for lock, mode, held in places]
    )


def test_a_refusal_at_the_machine_lock_names_the_running_work_and_the_foreign_units(
    tmp_path: Path, live: Callable[[], int]
) -> None:
    heavy = _entry(live(), "gate", 6 * GIB)
    _running(tmp_path, heavy, since=heavy.created)
    units = [Claim(name="svc.service", cap=4 * GIB, anon=GIB, unclaimed=3 * GIB)]
    snap = status.snapshot(tmp_path, _readings(now=heavy.created + 250, units=units))

    said = why.refusal(_expired("machine"), snap, self_pid=os.getpid()).splitlines()

    first_line = (
        "the machine lock was still held after 60 s of waiting, by running work, 1 job of this"
        " tool:"
    )
    unit_line = (
        "  svc.service: a capped unit the tool did not start, cap 4.0G, anon 1.0G; it holds no"
        " lock and keeps no measurement out"
    )
    assert said == [
        first_line,
        "  gate: run, 6.0G declared, shared hold for 0:04:10",
        unit_line,
        "see `utilifex-job status`",
    ]


def test_a_refusal_at_the_machine_lock_names_the_measurement_that_holds_it(
    tmp_path: Path, live: Callable[[], int]
) -> None:
    window = _entry(live(), "bench", GIB, kind="measure")
    _mark(tmp_path, window, ("machine", "exclusive", True))
    snap = status.snapshot(tmp_path, _readings(now=window.created + 5))

    said = why.refusal(_expired("machine"), snap, self_pid=os.getpid()).splitlines()

    assert said[0].endswith("of waiting, by the measurement bench:")
    assert said[1] == "  bench: measure, 1.0G declared, exclusive hold for 0:00:05"


def test_a_refusal_at_the_intent_lock_tells_a_measurement_ahead_from_queued_heavy_work(
    tmp_path: Path, live: Callable[[], int]
) -> None:
    ahead = tmp_path / "ahead"
    queued = tmp_path / "queued"
    ahead.mkdir()
    queued.mkdir()
    first = _entry(live(), "first", GIB, kind="measure")
    _mark(ahead, first, ("intent", "exclusive", True), ("machine", "exclusive", False))
    window = _entry(live(), "window", GIB, kind="measure")
    late = _entry(live(), "late", 2 * GIB)
    _mark(queued, window, ("machine", "exclusive", True))
    _mark(queued, late, ("intent", "shared", True), ("machine", "shared", False))

    behind_one = why.refusal(
        _expired("intent"), status.snapshot(ahead, _readings(now=first.created)), os.getpid()
    ).splitlines()
    behind_queue = why.refusal(
        _expired("intent"), status.snapshot(queued, _readings(now=late.created)), os.getpid()
    ).splitlines()

    assert behind_one[0] == (
        "the intent lock was held for the whole 60 s, by the measurement first, which waits"
        " ahead of this one for the machine:"
    )
    assert behind_queue[0] == (
        "the intent lock was held for the whole 60 s, by heavy work queued behind the running"
        " measurement window, which has not started:"
    )
    assert [line.split(":")[0] for line in behind_queue[1:3]] == ["  late", "  window"]


def test_a_refusal_with_no_recorded_holder_says_the_lock_passed_between_short_jobs(
    tmp_path: Path,
) -> None:
    snap = status.snapshot(tmp_path, _readings(now=1.8e9))

    for lock in ("intent", "machine"):
        said = why.refusal(_expired(lock), snap, self_pid=os.getpid()).splitlines()

        assert said[0].endswith(
            "; no job of this tool held it when the wait ran out: it passed between short jobs"
            " throughout the wait, or a process the tool did not start holds it"
        )
        assert said[1:] == ["see `utilifex-job status`"]


def test_a_heavy_job_waiting_at_a_lock_names_who_holds_it(
    tmp_path: Path, live: Callable[[], int]
) -> None:
    window = _entry(live(), "bench", GIB, kind="measure")
    _mark(tmp_path, window, ("intent", "exclusive", True), ("machine", "exclusive", False))
    stands = standings(tmp_path)

    assert why.lock_wait("intent", stands, self_pid=os.getpid()) == (
        "waiting behind a quiet window: the measurement bench holds the intent lock;"
        " see `utilifex-job status`"
    )
    assert why.lock_wait("machine", stands, self_pid=os.getpid()) == (
        "waiting for a quiet window to end: no job of this tool holds the machine lock;"
        " see `utilifex-job status`"
    )
