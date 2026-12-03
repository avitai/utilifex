"""Admit a job only when its memory fits beside the work already running.

A job is admitted when

    request + sum(cap - resident, over the running capped work) + reserve <= available

where `available` is what the system reports as available now. Running work has already taken
its resident memory out of that figure, so only what it may still grow into is added. Which
running work is counted depends on what the system can show (`utilifex.job.claims`): on Linux,
every memory-capped unit of the user's systemd manager, whoever started it, with a job's own
scope matched to its entry so the job counts once; elsewhere, the jobs this tool started, each
capped at the memory it declared and holding the resident memory of its processes. A job that
does not fit waits and is tried again as memory moves; it is refused only when it could never
fit. Jobs are admitted in the order they arrived, so a large job is not starved by small ones
that keep fitting ahead of it. Nextflow's local executor admits the same way: a task waits while
it does not fit and is refused only above the machine's total.

The reserve keeps the rest of the machine usable. Its default is a tenth of the machine's
memory, the minimum that earlyoom keeps available by default; `UTILIFEX_JOB_RESERVE` states
another size.
"""

from __future__ import annotations

import contextlib
import fcntl
import functools
import json
import os
import sys
import time
from collections.abc import Callable, Generator, Sequence
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Final

import psutil

from utilifex.job.claims import Claim, capped_units, user_manager_cgroup
from utilifex.job.errors import JobToolError
from utilifex.job.memory import parse_memory
from utilifex.job.runner import unit_prefix

RESERVE_VARIABLE: Final = "UTILIFEX_JOB_RESERVE"
RESERVE_FRACTION: Final = 0.10
"""The share of the machine kept available by default: earlyoom's default minimum."""

_POLL_SECONDS: Final = 2.0
_GIB: Final = 2**30
_MIB: Final = 2**20


def reserve_bytes(total: int) -> int:
    """Return the memory to keep available on a machine of `total` bytes."""
    stated = os.environ.get(RESERVE_VARIABLE)
    if stated:
        return parse_memory(stated)
    return int(total * RESERVE_FRACTION)


@dataclass(frozen=True, slots=True)
class Entry:
    """A job the tool has admitted or is about to admit.

    `created` is the start time of the tool's process, so that a later process given the same
    id is not taken for it.
    """

    pid: int
    created: float
    label: str
    memory: int
    kind: str

    @classmethod
    def for_process(cls, pid: int, *, label: str, memory: int, kind: str) -> Entry:
        """Make the entry of the job the tool process `pid` runs."""
        return cls(pid, psutil.Process(pid).create_time(), label, memory, kind)

    def to_json(self) -> str:
        """Return the entry as one JSON object."""
        return json.dumps(asdict(self))

    def is_alive(self) -> bool:
        """Whether the tool process that made this entry still runs."""
        try:
            return psutil.Process(self.pid).create_time() == self.created
        except psutil.Error:
            return False


def _linux_scope_anon(pid: int) -> int | None:
    """The anonymous memory of the cgroup `pid` is in, when that cgroup is a scope."""
    try:
        membership = Path(f"/proc/{pid}/cgroup").read_text(encoding="utf-8")
        path = next(line[3:] for line in membership.splitlines() if line.startswith("0::"))
        if not path.endswith(".scope"):
            return None
        stat = (Path("/sys/fs/cgroup") / path.lstrip("/") / "memory.stat").read_text("utf-8")
        return next(int(line.split()[1]) for line in stat.splitlines() if line.startswith("anon "))
    except (OSError, StopIteration, ValueError):
        return None


def resident_bytes(pid: int) -> int:
    """Return the memory the job of the tool process `pid` holds now.

    On Linux this is the anonymous memory of the job's scope, which is what the system has
    already taken out of its available figure. Elsewhere, and before the scope exists, it is the
    sum of the resident memory of the tool's descendants.
    """
    try:
        children = psutil.Process(pid).children(recursive=True)
    except psutil.Error:
        return 0
    if sys.platform == "linux":
        for child in children:
            anon = _linux_scope_anon(child.pid)
            if anon is not None:
                return anon
    total = 0
    for child in children:
        with contextlib.suppress(psutil.Error):
            total += child.memory_info().rss
    return total


def no_capped_units() -> list[Claim]:
    """Return no units: the reading on a system without cgroups."""
    return []


@dataclass(frozen=True)
class Machine:
    """What admission reads from the machine.

    Attributes:
        total: The machine's memory.
        available: Reads the memory the system reports as available now.
        resident: Reads the memory the job of a tool process holds now.
        capped: Reads every running unit held to a memory limit, whoever started it; none on a
            system without cgroups.
    """

    total: int
    available: Callable[[], int]
    resident: Callable[[int], int]
    capped: Callable[[], list[Claim]] = no_capped_units

    @classmethod
    def this(cls) -> Machine:
        """Return the machine the tool runs on."""
        # Read on every system, so a bad setting is refused wherever it is first tried.
        root = user_manager_cgroup()
        capped: Callable[[], list[Claim]] = no_capped_units
        if sys.platform == "linux":
            capped = functools.partial(capped_units, root, unit_prefix())
        return cls(
            total=psutil.virtual_memory().total,
            available=lambda: psutil.virtual_memory().available,
            resident=resident_bytes,
            capped=capped,
        )


def running_claims(
    held: Sequence[Entry], resident: Callable[[int], int], units: Sequence[Claim]
) -> list[Claim]:
    """Return the running work that may still take memory, each piece once.

    Args:
        held: The jobs the tool admitted that still run.
        resident: Reads the memory the job of a tool process holds now.
        units: The capped units the system lists. A job whose scope is among them, or inside
            one of them, is counted by that unit; a job whose scope is not listed yet counts its
            declared memory less what its processes hold.
    """
    listed = frozenset[int]().union(*(unit.jobs for unit in units))
    entries = [
        Claim(name=entry.label, cap=entry.memory, anon=used, unclaimed=max(0, entry.memory - used))
        for entry in held
        if entry.pid not in listed
        for used in (resident(entry.pid),)
    ]
    return [*entries, *units]


def unclaimed_need(
    request: int,
    held: Sequence[Entry],
    resident: Callable[[int], int],
    units: Sequence[Claim] = (),
) -> int:
    """Return the memory a new job of `request` bytes needs beside the running work."""
    return request + sum(claim.unclaimed for claim in running_claims(held, resident, units))


def _size(amount: int) -> str:
    return f"{amount / _GIB:.1f}G" if amount >= _GIB else f"{amount // _MIB}M"


def _described(claims: Sequence[Claim]) -> str:
    """Name each piece of running work with its limit and the anonymous memory it holds."""
    named = [f"{claim.name} cap {_size(claim.cap)} anon {_size(claim.anon)}" for claim in claims]
    return ", ".join(named) or "none"


def _entries(directory: Path) -> list[Entry]:
    found: list[Entry] = []
    for path in sorted(directory.glob("*.json")):
        try:
            entry = Entry(**json.loads(path.read_text(encoding="utf-8")))
        except (OSError, ValueError, TypeError):
            continue
        if entry.is_alive():
            found.append(entry)
        else:
            # Its tool is gone without leaving: a kill, or a crash.
            path.unlink(missing_ok=True)
    return found


def running(directory: Path) -> list[Entry]:
    """Return the admitted jobs whose tool still runs, dropping what dead tools left behind."""
    return _entries(directory / "running")


def _waiting_ahead(directory: Path, ticket: Path) -> int:
    """Return how many live tickets are older than `ticket`, dropping the dead ones."""
    ahead = 0
    for other in sorted((directory / "waiting").iterdir()):
        if other.name >= ticket.name:
            break
        pid = int(other.name.rsplit("-", 1)[1])
        if psutil.pid_exists(pid):
            ahead += 1
        else:
            other.unlink(missing_ok=True)
    return ahead


@contextlib.contextmanager
def _decision(directory: Path) -> Generator[None]:
    """Hold the lock under which one job at a time decides whether it fits."""
    with (directory / "admission.lock").open("a") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        yield


def _refuse_if_never(entry: Entry, machine: Machine, reserve: int) -> None:
    if entry.memory + reserve > machine.total:
        raise JobToolError(
            f"{entry.label!r} asks for {entry.memory / _GIB:.1f} GiB, more than this machine can"
            f" give a job: {machine.total / _GIB:.1f} GiB less a reserve of"
            f" {reserve / _GIB:.1f} GiB"
        )


def enter(directory: Path, entry: Entry, machine: Machine, *, reserve: int) -> None:
    """List `entry` as running without waiting for room.

    For a measurement, which has the machine to itself, and for a job started inside a job,
    which is part of that job's work and would otherwise queue behind jobs waiting for the
    memory the outer one holds.

    Raises:
        JobToolError: If the job could never fit on this machine.
    """
    _refuse_if_never(entry, machine, reserve)
    (directory / "running").mkdir(exist_ok=True)
    (directory / "running" / f"{entry.pid}.json").write_text(entry.to_json(), encoding="utf-8")


def admit(
    directory: Path,
    entry: Entry,
    say: Callable[[str], None],
    machine: Machine,
    *,
    reserve: int,
    nap: Callable[[float], None] = time.sleep,
) -> None:
    """Wait until `entry` fits, then list it as running.

    Args:
        directory: The state directory.
        entry: The job asking to start.
        say: Called once with the reason when the job has to wait.
        machine: The readings of the machine.
        reserve: The memory to keep available.
        nap: Sleeps between tries.

    Raises:
        JobToolError: If the job could never fit on this machine.
    """
    _refuse_if_never(entry, machine, reserve)
    (directory / "running").mkdir(exist_ok=True)
    (directory / "waiting").mkdir(exist_ok=True)
    ticket = directory / "waiting" / f"{time.time_ns():018d}-{entry.pid}"
    ticket.touch()
    told = False
    try:
        while True:
            with _decision(directory):
                ahead = _waiting_ahead(directory, ticket)
                claims = running_claims(running(directory), machine.resident, machine.capped())
                need = entry.memory + sum(claim.unclaimed for claim in claims) + reserve
                available = machine.available()
                if ahead == 0 and need <= available:
                    (directory / "running" / f"{entry.pid}.json").write_text(
                        entry.to_json(), encoding="utf-8"
                    )
                    return
            if not told:
                told = True
                if ahead:
                    plural = "" if ahead == 1 else "s"
                    say(f"waiting for memory behind {ahead} job{plural} that arrived first")
                else:
                    say(
                        f"waiting for memory: needs {need / _GIB:.1f} GiB with the reserve and"
                        f" what running capped work may still take, {available / _GIB:.1f} GiB"
                        f" available (running: {_described(claims)})"
                    )
            nap(_POLL_SECONDS)
    finally:
        ticket.unlink(missing_ok=True)


def leave(directory: Path, entry: Entry) -> None:
    """Take `entry` off the list of running jobs."""
    (directory / "running" / f"{entry.pid}.json").unlink(missing_ok=True)
