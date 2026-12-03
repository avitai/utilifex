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
import re
import sys
import time
from collections.abc import Callable, Generator, Mapping, Sequence
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any, Final

import psutil

from utilifex.job.claims import Claim, capped_units, user_manager_cgroup
from utilifex.job.errors import JobToolError
from utilifex.job.memory import format_memory, parse_memory
from utilifex.job.records import read_object, write_atomically
from utilifex.job.runner import unit_prefix

RESERVE_VARIABLE: Final = "UTILIFEX_JOB_RESERVE"
RESERVE_FRACTION: Final = 0.10
"""The share of the machine kept available by default: earlyoom's default minimum."""

_POLL_SECONDS: Final = 2.0
_GIB: Final = 2**30
_TICKET: Final = re.compile(r"\d+-\d+")
STATUS_POINTER: Final = "see `utilifex-job status`"
"""The clause every waiting or refused job ends its reason with."""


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

    @classmethod
    def from_mapping(cls, data: Mapping[str, Any]) -> Entry | None:
        """Return the entry a record holds, or None when the record is not one."""
        pid, created = data.get("pid"), data.get("created")
        label, memory, kind = data.get("label"), data.get("memory"), data.get("kind")
        if not (
            isinstance(pid, int)
            and isinstance(created, int | float)
            and isinstance(label, str)
            and isinstance(memory, int)
            and isinstance(kind, str)
        ):
            return None
        return cls(pid, float(created), label, memory, kind)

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


@dataclass(frozen=True, slots=True)
class Usage:
    """The memory a job holds now, and how it was read.

    Attributes:
        amount: Bytes.
        kind: `kernel` for the anonymous memory of the job's scope, the kernel's own figure for
            the whole job; `sampled` for the sum of the resident memory of the tool's
            descendants, which counts a shared page once for each process that maps it.
    """

    amount: int
    kind: str


def job_usage(pid: int, platform: str = sys.platform) -> Usage:
    """Return the memory the job of the tool process `pid` holds now.

    On Linux this is the anonymous memory of the job's scope, which is what the system has
    already taken out of its available figure. Elsewhere, and before the scope exists, it is the
    sum of the resident memory of the tool's descendants.
    """
    try:
        children = psutil.Process(pid).children(recursive=True)
    except psutil.Error:
        return Usage(0, "sampled")
    if platform == "linux":
        for child in children:
            anon = _linux_scope_anon(child.pid)
            if anon is not None:
                return Usage(anon, "kernel")
    total = 0
    for child in children:
        with contextlib.suppress(psutil.Error):
            total += child.memory_info().rss
    return Usage(total, "sampled")


def resident_bytes(pid: int) -> int:
    """Return the bytes `job_usage` reads for the job of the tool process `pid`."""
    return job_usage(pid).amount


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
    def this(cls, platform: str = sys.platform) -> Machine:
        """Return the machine the tool runs on, read as on `platform`."""
        # Read on every system, so a bad setting is refused wherever it is first tried.
        root = user_manager_cgroup()
        capped: Callable[[], list[Claim]] = no_capped_units
        if platform == "linux":
            capped = functools.partial(capped_units, root, unit_prefix())
        return cls(
            total=psutil.virtual_memory().total,
            available=lambda: psutil.virtual_memory().available,
            resident=lambda pid: job_usage(pid, platform).amount,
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


@dataclass(frozen=True, slots=True)
class Fit:
    """Whether a job fits now, with the figures that decide it.

    Attributes:
        need: The job's memory, plus what the running capped work may still take, plus the
            reserve.
        available: The memory the system reports as available.
        claims: The running capped work counted in `need`.
    """

    need: int
    available: int
    claims: tuple[Claim, ...]

    @property
    def shortfall(self) -> int:
        """How much more memory the job needs than is available; 0 when it fits."""
        return max(0, self.need - self.available)


def fit(memory: int, claims: Sequence[Claim], available: int, reserve: int) -> Fit:
    """Return whether a job of `memory` bytes fits beside `claims` and the reserve."""
    return Fit(
        memory + sum(claim.unclaimed for claim in claims) + reserve, available, tuple(claims)
    )


def room(claims: Sequence[Claim], available: int, reserve: int, total: int) -> int:
    """Return the most memory a new job is admitted with now, when no job waits ahead of it."""
    return max(
        0, min(available - reserve - sum(claim.unclaimed for claim in claims), total - reserve)
    )


def described(claims: Sequence[Claim]) -> str:
    """Name each piece of running work with its limit and the anonymous memory it holds."""
    named = [
        f"{claim.name} cap {format_memory(claim.cap)} anon {format_memory(claim.anon)}"
        for claim in claims
    ]
    return ", ".join(named) or "none"


def _entries(directory: Path, *, prune: bool) -> list[Entry]:
    found: list[Entry] = []
    for path in sorted(directory.glob("*.json")):
        data = read_object(path)
        entry = None if data is None else Entry.from_mapping(data)
        if entry is None:
            continue
        if entry.is_alive():
            found.append(entry)
        elif prune:
            # Its tool is gone without leaving: a kill, or a crash.
            path.unlink(missing_ok=True)
    return found


def running(directory: Path, *, prune: bool = True) -> list[Entry]:
    """Return the admitted jobs whose tool still runs.

    Args:
        directory: The state directory.
        prune: Remove what dead tools left behind; a reader that must write nothing passes
            False and skips them.
    """
    return _entries(directory / "running", prune=prune)


def take_ticket(directory: Path, entry: Entry) -> Path:
    """Queue `entry` for admission: its ticket's name orders it, and holds its tool's id."""
    (directory / "waiting").mkdir(exist_ok=True)
    ticket = directory / "waiting" / f"{time.time_ns():018d}-{entry.pid}"
    write_atomically(ticket, entry.to_json())
    return ticket


def _tickets(directory: Path) -> list[tuple[Path, Entry | None]]:
    """Every ticket in arrival order, with the entry it holds; None for one that holds none."""
    try:
        paths = sorted(directory.joinpath("waiting").iterdir())
    except FileNotFoundError:
        return []
    found: list[tuple[Path, Entry | None]] = []
    for path in paths:
        if _TICKET.fullmatch(path.name):
            data = read_object(path)
            found.append((path, None if data is None else Entry.from_mapping(data)))
    return found


def queued(directory: Path) -> list[Entry]:
    """Return the jobs waiting for admission whose tool still runs, in arrival order.

    Writes nothing: a ticket a dead tool left is skipped, and the next admission removes it.
    """
    return [entry for _path, entry in _tickets(directory) if entry is not None and entry.is_alive()]


def _waiting_ahead(directory: Path, ticket: Path) -> list[Entry]:
    """Return the live jobs whose tickets are older than `ticket`, dropping the dead ones."""
    ahead: list[Entry] = []
    for other, entry in _tickets(directory):
        if other.name >= ticket.name:
            break
        if entry is not None and entry.is_alive():
            ahead.append(entry)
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
    _list_running(directory, entry)


def _list_running(directory: Path, entry: Entry) -> None:
    (directory / "running").mkdir(exist_ok=True)
    write_atomically(directory / "running" / f"{entry.pid}.json", entry.to_json())


def waiting_reason(ahead: Sequence[Entry], found: Fit) -> str:
    """Say why a job waits for admission, in the terms `utilifex-job status` uses."""
    if ahead:
        plural = "" if len(ahead) == 1 else "s"
        names = ", ".join(entry.label for entry in ahead)
        return f"waiting for memory behind {len(ahead)} job{plural} that arrived first: {names}"
    return (
        f"waiting for memory: needs {format_memory(found.need)} with the reserve and what running"
        f" capped work may still take, {format_memory(found.available)} available,"
        f" {format_memory(found.shortfall)} short (running: {described(found.claims)})"
    )


def _reason_key(ahead: Sequence[Entry], found: Fit) -> tuple[str, tuple[object, ...]]:
    """What a waiting job's reason is about: it is said again only when this changes."""
    if ahead:
        return "arrival", tuple(entry.pid for entry in ahead)
    return "memory", tuple(claim.name for claim in found.claims)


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
        say: Called with the reason when the job has to wait, and again each time the reason
            changes: other jobs ahead, or other running work it waits on.
        machine: The readings of the machine.
        reserve: The memory to keep available.
        nap: Sleeps between tries.

    Raises:
        JobToolError: If the job could never fit on this machine.
    """
    _refuse_if_never(entry, machine, reserve)
    ticket = take_ticket(directory, entry)
    told: tuple[str, tuple[object, ...]] | None = None
    try:
        while True:
            with _decision(directory):
                ahead = _waiting_ahead(directory, ticket)
                claims = running_claims(running(directory), machine.resident, machine.capped())
                found = fit(entry.memory, claims, machine.available(), reserve)
                if not ahead and found.shortfall == 0:
                    _list_running(directory, entry)
                    return
            if _reason_key(ahead, found) != told:
                told = _reason_key(ahead, found)
                say(f"{waiting_reason(ahead, found)}; {STATUS_POINTER}")
            nap(_POLL_SECONDS)
    finally:
        ticket.unlink(missing_ok=True)


def leave(directory: Path, entry: Entry) -> None:
    """Take `entry` off the list of running jobs."""
    (directory / "running" / f"{entry.pid}.json").unlink(missing_ok=True)
