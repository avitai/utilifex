"""What running work may still claim: on Linux, every memory-capped unit of the user's manager.

The reader takes the root of the tree it walks, so its logic is tested here on a tree of plain
files laid out as the kernel lays out a cgroup tree. What the kernel and systemd do is tested
where they exist (`linux_only` tests), against the user manager's own cgroup: only those tests
take the `real_tree` fixture, and each reads the units it starts by name, with admission given
a fixed amount of available memory, so no other work on the machine changes the result.
"""

from __future__ import annotations

import errno
import os
import re
import subprocess
import sys
from collections.abc import Iterator
from pathlib import Path

import pytest

from utilifex.job.admission import (
    Entry,
    Machine,
    admit,
    leave,
    running,
    running_claims,
    unclaimed_need,
)
from utilifex.job.claims import CGROUP_ROOT_VARIABLE, Claim, capped_units, user_manager_cgroup
from utilifex.job.errors import JobToolError

from .support import UNIT_PREFIX, Bench, linux_only, systemctl, wait_until

GIB = 2**30
MIB = 2**20
JOB_SCOPE = "pre-my_repo-20261203T120000-4242.scope"
# Holds a few MiB of touched memory until it is stopped.
HOLD_MEMORY = "x = b'x' * (8 * 2**20); import signal; signal.pause()"


def _node(
    directory: Path,
    *,
    limit: str = "max",
    high: str = "max",
    anon: int = 0,
    delegates: bool = False,
) -> Path:
    """Make one cgroup directory with the files the reader reads."""
    directory.mkdir(parents=True, exist_ok=True)
    files = {
        "memory.max": f"{limit}\n",
        "memory.high": f"{high}\n",
        "memory.stat": f"anon {anon}\nfile 1048576\nkernel 4096\n",
        "cgroup.subtree_control": "cpu memory pids\n" if delegates else "\n",
    }
    for name, text in files.items():
        (directory / name).write_text(text, encoding="utf-8")
    return directory


@pytest.fixture
def root(tmp_path: Path) -> Path:
    """A user manager's cgroup with the three slices systemd.special(7) names for it."""
    manager = _node(tmp_path / "user@1000.service", delegates=True)
    for name in ("app.slice", "background.slice", "session.slice"):
        _node(manager / name, delegates=True)
    return manager


def _seen(units: list[Claim]) -> list[tuple[str, int, int, int]]:
    return [(unit.name, unit.cap, unit.anon, unit.unclaimed) for unit in units]


def test_a_capped_scope_may_still_claim_its_limit_less_its_anonymous_memory(root: Path) -> None:
    _node(root / "app.slice" / "a.scope", limit=str(GIB), anon=256 * MIB)

    assert _seen(capped_units(root, "pre")) == [("a.scope", GIB, 256 * MIB, 768 * MIB)]


def test_a_unit_without_a_limit_is_not_counted(root: Path) -> None:
    _node(root / "app.slice" / "b.scope", anon=GIB)

    assert capped_units(root, "pre") == []


def test_a_capped_unit_in_any_slice_of_the_manager_is_counted(root: Path) -> None:
    _node(root / "app.slice" / "x.service", limit=str(512 * MIB))
    _node(root / "background.slice" / "y.service", limit=str(256 * MIB))
    # A slice of the user's own, beside the three systemd names.
    _node(root / "agent.slice", delegates=True)
    _node(root / "agent.slice" / "z.scope", limit=str(GIB), anon=100 * MIB)

    units = {unit.name: unit.unclaimed for unit in capped_units(root, "pre")}

    assert units == {"x.service": 512 * MIB, "y.service": 256 * MIB, "z.scope": 924 * MIB}


def test_memory_high_is_a_limit_and_the_lower_of_the_two_decides(root: Path) -> None:
    _node(root / "app.slice" / "h.service", high=str(GIB))
    _node(root / "app.slice" / "m.service", limit=str(2 * GIB), high=str(GIB), anon=MIB)

    assert _seen(capped_units(root, "pre")) == [
        ("h.service", GIB, 0, GIB),
        ("m.service", GIB, MIB, GIB - MIB),
    ]


def test_capped_units_inside_a_capped_slice_count_once_within_the_slice(root: Path) -> None:
    # The slice's anon is hierarchical: it holds its children's.
    work = _node(
        root / "app.slice" / "work.slice", limit=str(4 * GIB), anon=300 * MIB, delegates=True
    )
    _node(work / "c1.scope", limit=str(GIB), anon=200 * MIB)
    _node(work / "c2.scope", limit=str(512 * MIB), anon=100 * MIB)

    # The children can take 824 + 412 MiB, less than the slice's 4 GiB less 300 MiB.
    assert _seen(capped_units(root, "pre")) == [("work.slice", 4 * GIB, 300 * MIB, 1236 * MIB)]


def test_a_slice_whose_limit_is_lower_than_its_childrens_bounds_them(root: Path) -> None:
    work = _node(root / "app.slice" / "work.slice", limit=str(GIB), anon=200 * MIB, delegates=True)
    _node(work / "c1.scope", limit=str(GIB), anon=100 * MIB)
    _node(work / "c2.scope", limit=str(GIB), anon=100 * MIB)

    assert _seen(capped_units(root, "pre")) == [("work.slice", GIB, 200 * MIB, 824 * MIB)]


def test_an_unlimited_unit_inside_a_capped_slice_leaves_the_slice_as_the_bound(root: Path) -> None:
    work = _node(
        root / "app.slice" / "work.slice", limit=str(2 * GIB), anon=500 * MIB, delegates=True
    )
    _node(work / "c1.scope", limit=str(GIB), anon=100 * MIB)
    _node(work / "c2.scope", anon=400 * MIB)

    assert _seen(capped_units(root, "pre")) == [
        ("work.slice", 2 * GIB, 500 * MIB, 2 * GIB - 500 * MIB)
    ]


def test_a_capped_unit_inside_an_unlimited_slice_is_counted_on_its_own(root: Path) -> None:
    group = _node(root / "app.slice" / "app-foo.slice", delegates=True)
    _node(group / "v.scope", limit=str(GIB))
    _node(group / "w.scope", anon=GIB)

    assert _seen(capped_units(root, "pre")) == [("v.scope", GIB, 0, GIB)]


def test_the_children_of_a_cgroup_that_keeps_the_memory_controller_are_not_read(
    root: Path,
) -> None:
    # Without "memory" in cgroup.subtree_control a child has no memory files of its own: its
    # memory is the parent's, and only the parent is read.
    unit = _node(root / "app.slice" / "d.service", limit=str(GIB), anon=10 * MIB)
    (unit / "inner").mkdir()

    assert _seen(capped_units(root, "pre")) == [("d.service", GIB, 10 * MIB, GIB - 10 * MIB)]


def test_a_unit_that_disappears_while_it_is_read_is_skipped(
    root: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _node(root / "app.slice" / "kept.scope", limit=str(GIB))
    # Listed, then removed before its files were read: the kernel answers ENOENT.
    (root / "app.slice" / "gone.scope").mkdir()
    half = _node(root / "app.slice" / "half.scope", limit=str(GIB))
    (half / "memory.stat").unlink()
    # Removed while its file was open: kernfs answers ENODEV.
    removed = _node(root / "app.slice" / "removed.scope", limit=str(GIB)) / "memory.max"
    read_text = Path.read_text

    def read(path: Path, *args: str, **kwargs: str) -> str:
        if path == removed:
            raise OSError(errno.ENODEV, os.strerror(errno.ENODEV), str(path))
        return read_text(path, *args, **kwargs)

    monkeypatch.setattr(Path, "read_text", read)

    assert [unit.name for unit in capped_units(root, "pre")] == ["kept.scope"]


def test_a_manager_without_a_cgroup_has_no_units(tmp_path: Path) -> None:
    assert capped_units(tmp_path / "absent", "pre") == []


@pytest.mark.parametrize(
    ("file", "text"),
    [
        ("memory.max", "lots\n"),
        ("memory.max", "-1\n"),
        ("memory.high", "\n"),
        ("memory.stat", "file 4096\n"),
        ("memory.stat", "anon many\n"),
    ],
)
def test_a_cgroup_file_that_cannot_be_parsed_is_an_error_naming_it(
    root: Path, file: str, text: str
) -> None:
    unit = _node(root / "app.slice" / "bad.service", limit=str(GIB))
    (unit / file).write_text(text, encoding="utf-8")

    with pytest.raises(JobToolError, match=re.escape(str(unit / file))):
        capped_units(root, "pre")


def test_a_cgroup_file_that_cannot_be_read_is_an_error_naming_it(
    root: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    refused = _node(root / "app.slice" / "locked.service", limit=str(GIB)) / "memory.max"
    read_text = Path.read_text

    def read(path: Path, *args: str, **kwargs: str) -> str:
        if path == refused:
            raise PermissionError(errno.EACCES, os.strerror(errno.EACCES), str(path))
        return read_text(path, *args, **kwargs)

    monkeypatch.setattr(Path, "read_text", read)

    with pytest.raises(JobToolError, match=re.escape(str(refused))):
        capped_units(root, "pre")


def test_a_job_scope_is_marked_with_the_tool_process_that_runs_it(root: Path) -> None:
    _node(root / "app.slice" / JOB_SCOPE, limit=str(GIB))
    _node(root / "app.slice" / "other-my_repo-20261203T120000-4343.scope", limit=str(GIB))
    _node(root / "app.slice" / "pre-my_repo-20261203T120000-4444.service", limit=str(GIB))

    jobs = {unit.name: unit.jobs for unit in capped_units(root, "pre")}

    # Only a scope with the tool's prefix is a job's: another prefix or a service is not.
    assert jobs[JOB_SCOPE] == frozenset({4242})
    assert jobs["other-my_repo-20261203T120000-4343.scope"] == frozenset()
    assert jobs["pre-my_repo-20261203T120000-4444.service"] == frozenset()


def test_a_jobs_own_scope_is_not_counted_twice_with_its_entry(root: Path) -> None:
    _node(root / "app.slice" / JOB_SCOPE, limit=str(GIB), anon=300 * MIB)
    units = capped_units(root, "pre")
    started = Entry(pid=4242, created=0.0, label="my repo", memory=GIB, kind="run")
    # Admitted, its scope not yet made: only the entry says what it may take.
    starting = Entry(pid=4343, created=0.0, label="next", memory=2 * GIB, kind="run")

    claims = running_claims([started, starting], lambda _pid: 300 * MIB, units)

    assert sorted(_seen(claims)) == [
        ("next", 2 * GIB, 300 * MIB, 2 * GIB - 300 * MIB),
        (JOB_SCOPE, GIB, 300 * MIB, 724 * MIB),
    ]
    assert unclaimed_need(GIB, [started], lambda _pid: 0, units) == GIB + 724 * MIB


def test_a_job_scope_inside_a_capped_slice_is_counted_once_with_the_slice(root: Path) -> None:
    work = _node(root / "app.slice" / "work.slice", limit=str(4 * GIB), anon=0, delegates=True)
    _node(work / JOB_SCOPE, limit=str(GIB))
    entry = Entry(pid=4242, created=0.0, label="my repo", memory=GIB, kind="run")

    claims = running_claims([entry], lambda _pid: 0, capped_units(root, "pre"))

    assert _seen(claims) == [("work.slice", 4 * GIB, 0, GIB)]
    assert claims[0].jobs == frozenset({4242})


def test_a_stated_root_is_the_tree_read_and_otherwise_the_managers_is(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv(CGROUP_ROOT_VARIABLE, str(tmp_path))
    stated = user_manager_cgroup()
    monkeypatch.delenv(CGROUP_ROOT_VARIABLE)
    uid = os.getuid()

    assert stated == tmp_path
    assert user_manager_cgroup() == Path(
        f"/sys/fs/cgroup/user.slice/user-{uid}.slice/user@{uid}.service"
    )


def test_a_stated_root_that_is_not_a_directory_fails_the_job_with_125(bench: Bench) -> None:
    marker = bench.root / "ran"
    plain = bench.root / "plain-file"
    plain.write_text("x", encoding="utf-8")

    for stated in (bench.root / "absent", plain):
        done = bench.run(
            "run",
            "t40",
            "--",
            "touch",
            str(marker),
            env=bench.env(UTILIFEX_JOB_CGROUP_ROOT=str(stated)),
        )

        assert done.returncode == 125, done.stderr
        assert f"UTILIFEX_JOB_CGROUP_ROOT is not a directory: {stated}" in done.stderr
    assert not marker.exists()


@linux_only
def test_a_job_test_sees_only_its_own_view_and_a_large_unit_in_a_view_holds_a_job_back(
    bench: Bench,
) -> None:
    loaded = _node(bench.root / "loaded", delegates=True)
    _node(loaded / "app.slice", delegates=True)
    _node(loaded / "app.slice" / "huge.service", limit=str(2**40))

    # The bench's own view: nothing but what the test makes, so the job starts at once.
    isolated = bench.run("run", "probe", "--", "true")
    # The control: the same job with the 1 TiB unit in its view waits, naming it.
    held = bench.start(
        "run", "probe", "--", "true", env=bench.env(UTILIFEX_JOB_CGROUP_ROOT=str(loaded))
    )
    wait_until(lambda: "waiting for memory" in bench.stderr_of(held), "the job waits for memory")
    said = bench.stderr_of(held)
    held.terminate()

    assert isolated.returncode == 0, isolated.stderr
    assert "waiting" not in isolated.stderr
    assert "huge.service cap 1024.0G anon 0M" in said
    assert held.wait() != 0


@linux_only
def test_the_user_managers_cgroup_is_where_systemd_says_it_is(real_tree: Path) -> None:
    shown = systemctl("show", "-p", "ControlGroup", "--value")

    assert shown.returncode == 0, shown.stderr
    assert real_tree == Path("/sys/fs/cgroup") / shown.stdout.strip().lstrip("/")
    assert real_tree.is_dir()


def _cgroup_of(unit: str) -> Path:
    shown = systemctl("show", "-p", "ControlGroup", "--value", unit)
    assert shown.returncode == 0, shown.stderr
    return Path("/sys/fs/cgroup") / shown.stdout.strip().lstrip("/")


def _anon_of(unit: str) -> int:
    try:
        stat = (_cgroup_of(unit) / "memory.stat").read_text(encoding="utf-8")
    except FileNotFoundError:
        return 0
    return next(int(line.split()[1]) for line in stat.splitlines() if line.startswith("anon "))


def _start_service(unit: str, memory: str) -> None:
    started = subprocess.run(  # noqa: S603
        [  # noqa: S607
            "systemd-run", "--user", "--quiet", f"--unit={unit}",
            "-p", f"MemoryMax={memory}", "-p", "MemorySwapMax=0",
            "--", sys.executable, "-c", HOLD_MEMORY,
        ],
        check=False,
        capture_output=True,
        text=True,
    )  # fmt: skip
    assert started.returncode == 0, started.stderr


@pytest.fixture
def service() -> Iterator[str]:
    """The name of a test service, stopped and reset whatever the test's end."""
    unit = f"{UNIT_PREFIX}-held-{os.getpid()}.service"
    yield unit
    systemctl("stop", unit)
    systemctl("reset-failed", unit)


class _WaitedError(Exception):
    """Admission had to wait."""


def _give_up(_seconds: float) -> None:
    raise _WaitedError


def _decision(directory: Path, units: list[Claim], room: int) -> list[str]:
    """Ask to admit a 1 GiB job beside a 1 GiB reserve, `units` and `room` bytes available.

    The machine's own free memory takes no part: `room` is fixed and `units` is one reading,
    so the answer depends on the units the test names alone. Returns what admission said:
    nothing when the job was admitted at once.
    """
    said: list[str] = []
    machine = Machine(
        total=64 * GIB, available=lambda: room, resident=lambda _pid: 0, capped=lambda: units
    )
    entry = Entry.for_process(os.getpid(), label="probe", memory=GIB, kind="run")
    try:
        admit(directory, entry, said.append, machine, reserve=GIB, nap=_give_up)
    except _WaitedError:
        return said
    leave(directory, entry)
    return said


@linux_only
def test_a_capped_service_of_any_owner_is_in_admissions_arithmetic(
    real_tree: Path, service: str, tmp_path: Path
) -> None:
    _start_service(service, "64M")
    wait_until(lambda: _anon_of(service) >= 8 * MIB, "the service holds its memory")

    # One reading of the real tree, kept to the unit this test started.
    (held,) = [unit for unit in capped_units(real_tree, UNIT_PREFIX) if unit.name == service]
    room = 2 * GIB + held.unclaimed

    assert held.cap == 64 * MIB
    assert held.anon >= 8 * MIB
    assert held.unclaimed == held.cap - held.anon
    # A byte less than the job, the reserve and what the service may still take: it waits.
    assert _decision(tmp_path, [held], room) == []
    (waited,) = _decision(tmp_path, [held], room - 1)
    assert f"{service} cap 64M anon " in waited
    assert _decision(tmp_path, [], room - 1) == []


@linux_only
def test_a_capped_service_a_job_starts_for_itself_holds_back_the_next_job(
    real_tree: Path, bench: Bench, service: str
) -> None:
    start_then_hold = (
        'systemd-run --user --quiet --unit="$1" -p MemoryMax=48M -p MemorySwapMax=0'
        ' -- "$2" -c "$3" || exit 9; shift 3; exec "$@"'
    )
    outer = bench.start(
        "run", "--memory", "64M", "outer", "--", "sh", "-c", start_then_hold, "sh",
        service, sys.executable, HOLD_MEMORY, *bench.hold("outer"),
    )  # fmt: skip
    wait_until(lambda: bench.has("start outer"), "the outer job starts its service and runs")
    (entry,) = running(bench.state)
    # One reading of the real tree, kept to the outer job's scope and the service it started.
    units = [
        unit
        for unit in capped_units(real_tree, UNIT_PREFIX)
        if unit.name == service or entry.pid in unit.jobs
    ]

    claims = running_claims([entry], lambda _pid: 0, units)
    inner = next(claim for claim in claims if claim.name == service)
    (scope,) = [claim for claim in claims if entry.pid in claim.jobs]
    room = 2 * GIB + scope.unclaimed + inner.unclaimed
    decided = _decision(bench.state, units, room)
    (waited,) = _decision(bench.state, units, room - 1)
    without = _decision(bench.state, [scope], room - inner.unclaimed)
    bench.release("outer")

    assert inner.cap == 48 * MIB
    # The outer job counts once, by its scope; its entry is not added beside it.
    assert scope.name.startswith(f"{UNIT_PREFIX}-outer-")
    assert scope.cap == 64 * MIB
    assert len(claims) == 2
    assert decided == []
    assert f"{service} cap 48M anon " in waited
    assert without == []
    assert outer.wait() == 0
