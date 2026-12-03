"""What the machine runs, what waits and why: the facts `utilifex-job status` reports.

A snapshot is read from the tool's records under the state directory (the admitted jobs in
`running/`, the queue for admission in `waiting/`, the places at the locks in `holders/`) and
from readings of the machine. Reading takes no lock and writes nothing: a record of a process
that is gone is skipped, never removed, and a missing state directory is read as empty and left
missing. So `status` is safe to run while a measurement holds the machine.

What it reports follows the schedulers that answer the same question:

- Slurm's `squeue` gives each pending job one reason code (`Resources`: "The job is waiting for
  resources to become available"; `Priority`: "One or more higher priority jobs exist"). Here a
  waiting job waits for `memory`, for `earlier_jobs`, or for a `lock`, with the figures behind
  the reason: what it needs, what is available and the shortfall, the jobs ahead of it, or who
  holds the lock.
- HTCondor's `condor_q -better-analyze` shows "the values of relevant job ClassAd attributes"
  beside the reason a job does not run; `condor_status` ends with totals. Here the headline
  gives the totals a caller decides on: whether a measurement would start now, the largest
  memory a new `run` would be admitted with, and whether memory limits are enforced.
- `systemd-cgtop` names a unit's memory in one column with binary units and prints raw byte
  counts with `--raw`; `squeue --json` and `condor_q -json` give the same facts to a script.
  Here the table carries units and the JSON document exact bytes.
"""

from __future__ import annotations

import datetime
import functools
import re
import sys
import time
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from pathlib import Path
from typing import Final

from utilifex.job.admission import (
    Entry,
    Machine,
    Usage,
    fit,
    job_usage,
    queued,
    reserve_bytes,
    room,
    running,
    running_claims,
)
from utilifex.job.claims import Claim, user_manager_cgroup
from utilifex.job.errors import JobToolError
from utilifex.job.holders import Standing, standings
from utilifex.job.locks import LOCK_NAMES, Place
from utilifex.job.memory import format_memory
from utilifex.job.runner import ScopeRunner, unit_prefix

_SCOPE_PID: Final = re.compile(r"-(\d+)\.scope$")


@dataclass(frozen=True, slots=True)
class Enforcement:
    """Whether the kernel holds a job to the memory it declares, and why or why not."""

    enforced: bool
    how: str


ENFORCED: Final = Enforcement(True, "cgroup v2, systemd user manager")
REQUEST_ONLY: Final = Enforcement(
    False,
    "this system has no kernel-enforced limit for a process tree; declared memory is a request",
)


def _linux_enforcement(root: Path) -> Enforcement:
    """Whether the user manager's cgroup has the memory controller, which applies `MemoryMax`."""
    path = root / "cgroup.controllers"
    try:
        controllers = path.read_text(encoding="utf-8").split()
    except OSError as error:
        return Enforcement(
            False, f"cannot read {path} ({error.strerror or error}), so a job's limit is not known"
        )
    if "memory" in controllers:
        return ENFORCED
    return Enforcement(
        False, f"{root} does not have the memory controller, so a scope's limit does not apply"
    )


@dataclass(frozen=True)
class Readings:
    """What a snapshot reads from the machine, apart from the tool's records.

    Attributes:
        machine: Total and available memory, and the capped units.
        usage: Reads the memory the job of a tool process holds now.
        scopes: The job scopes the system lists; None where no registry of units exists.
        enforcement: Whether declared memory is a limit here.
        reserve: The memory admission keeps available.
        now: The time of the reading, in seconds since the epoch.
        reads_units: Whether this system has capped units to read (Linux).
    """

    machine: Machine
    usage: Callable[[int], Usage]
    scopes: list[str] | None
    enforcement: Enforcement
    reserve: int
    now: float
    reads_units: bool = True

    @classmethod
    def this(cls, platform: str = sys.platform) -> Readings:
        """Read this machine, as the tool reads it on `platform`."""
        machine = Machine.this(platform)
        usage = functools.partial(job_usage, platform=platform)
        reserve = reserve_bytes(machine.total)
        if platform != "linux":
            return cls(machine, usage, None, REQUEST_ONLY, reserve, time.time(), reads_units=False)
        try:
            listed = ScopeRunner(unit_prefix()).listed_jobs()
        except JobToolError as error:
            absent = Enforcement(
                False, f"no systemd user manager answers here ({error}); `run` cannot start a job"
            )
            return cls(machine, usage, None, absent, reserve, time.time())
        enforcement = _linux_enforcement(user_manager_cgroup())
        return cls(machine, usage, listed, enforcement, reserve, time.time())


@dataclass(frozen=True, slots=True, kw_only=True)
class Party:
    """A job at a lock: holding it or waiting for it, in a mode, for `age` seconds."""

    pid: int
    label: str
    kind: str
    memory: int
    mode: str
    age: int


@dataclass(frozen=True, slots=True)
class LockState:
    """Who holds a lock and who waits for it, as the tool's records say."""

    held: tuple[Party, ...]
    waiting: tuple[Party, ...]


@dataclass(frozen=True, slots=True, kw_only=True)
class JobRow:
    """A running job: what it declared, how long it has run, what it holds now, its unit."""

    pid: int
    label: str
    kind: str
    memory: int
    age: int | None
    anon: int
    anon_kind: str
    unit: str | None


@dataclass(frozen=True, slots=True, kw_only=True)
class Waiter:
    """A waiting job and what it waits for.

    `waits_for` is `memory` (first in line, and it does not fit: `need`, `available`,
    `shortfall`), `earlier_jobs` (`ahead` jobs arrived first) or `lock` (`lock` in `mode`,
    held by `held_by`). The fields of the other reasons are None.
    """

    pid: int
    label: str
    kind: str
    memory: int
    waited: int
    waits_for: str
    reason: str
    need: int | None = None
    available: int | None = None
    shortfall: int | None = None
    ahead: int | None = None
    lock: str | None = None
    mode: str | None = None
    held_by: tuple[Party, ...] = ()


@dataclass(frozen=True, slots=True, kw_only=True)
class Snapshot:
    """Everything `utilifex-job status` reports, read at one moment."""

    generated_at: str
    state_directory: Path
    state_exists: bool
    quiet: bool
    quiet_reason: str
    admissible: int
    queue_length: int
    enforcement: Enforcement
    total: int
    available: int
    reserve: int
    unclaimed: int
    running: tuple[JobRow, ...]
    waiting: tuple[Waiter, ...]
    locks: dict[str, LockState]
    units: tuple[Claim, ...] | None
    stray_scopes: tuple[str, ...] | None


def _age(now: float, since: float) -> int:
    return max(0, int(now - since))


def _party(entry: Entry, place: Place, now: float) -> Party:
    return Party(
        pid=entry.pid,
        label=entry.label,
        kind=entry.kind,
        memory=entry.memory,
        mode=place.mode,
        age=_age(now, place.since),
    )


def _locks(stands: Sequence[Standing], now: float) -> dict[str, LockState]:
    states: dict[str, LockState] = {}
    for name in LOCK_NAMES:
        at = [
            (stand.entry, place) for stand in stands for place in stand.places if place.lock == name
        ]
        states[name] = LockState(
            held=tuple(_party(entry, place, now) for entry, place in at if place.held),
            waiting=tuple(_party(entry, place, now) for entry, place in at if not place.held),
        )
    return states


def _units_by_pid(scopes: Sequence[str] | None) -> dict[int, str]:
    """The listed job scopes by the tool process whose job each is: the name ends with its id."""
    found: dict[int, str] = {}
    for scope in scopes or ():
        match = _SCOPE_PID.search(scope)
        if match:
            found[int(match.group(1))] = scope
    return found


def _machine_since(stand: Standing | None) -> float | None:
    if stand is None:
        return None
    return next((p.since for p in stand.places if p.lock == "machine" and p.held), None)


def _running_rows(
    admitted: Sequence[Entry], stands: Sequence[Standing], readings: Readings
) -> tuple[JobRow, ...]:
    """The admitted jobs and the holders of the machine lock that wait for nothing."""
    by_pid = {stand.entry.pid: stand for stand in stands}
    entries = {entry.pid: entry for entry in admitted}
    for stand in stands:
        if stand.holds("machine"):
            entries.setdefault(stand.entry.pid, stand.entry)
    units = _units_by_pid(readings.scopes)
    rows: list[JobRow] = []
    for pid, entry in sorted(entries.items(), key=lambda item: (item[1].created, item[0])):
        stand = by_pid.get(pid)
        if stand is not None and stand.waits() is not None:
            continue
        since = _machine_since(stand)
        usage = readings.usage(pid)
        rows.append(
            JobRow(
                pid=pid,
                label=entry.label,
                kind=entry.kind,
                memory=entry.memory,
                age=None if since is None else _age(readings.now, since),
                anon=usage.amount,
                anon_kind=usage.kind,
                unit=units.get(pid),
            )
        )
    return tuple(rows)


# A waiting job and when it arrived: the start of its tool, which orders the waiting jobs.
_Arrival = tuple[float, Waiter]


def _behind(entry: Entry, earlier: Sequence[Entry], now: float) -> Waiter:
    plural = "" if len(earlier) == 1 else "s"
    names = ", ".join(job.label for job in earlier)
    return Waiter(
        pid=entry.pid,
        label=entry.label,
        kind=entry.kind,
        memory=entry.memory,
        waited=_age(now, entry.created),
        waits_for="earlier_jobs",
        reason=f"its turn: {len(earlier)} job{plural} arrived first: {names}",
        ahead=len(earlier),
    )


def _short(entry: Entry, claims: Sequence[Claim], available: int, readings: Readings) -> Waiter:
    found = fit(entry.memory, claims, available, readings.reserve)
    return Waiter(
        pid=entry.pid,
        label=entry.label,
        kind=entry.kind,
        memory=entry.memory,
        waited=_age(readings.now, entry.created),
        waits_for="memory",
        reason=(
            f"memory: needs {format_memory(found.need)}, {format_memory(found.available)}"
            f" available, {format_memory(found.shortfall)} short"
        ),
        need=found.need,
        available=found.available,
        shortfall=found.shortfall,
        ahead=0,
    )


def _queue_rows(
    queue: Sequence[Entry], claims: Sequence[Claim], available: int, readings: Readings
) -> list[_Arrival]:
    """The jobs waiting for admission: the first for memory, the rest for the ones ahead."""
    return [
        (
            entry.created,
            _behind(entry, queue[:index], readings.now)
            if index
            else _short(entry, claims, available, readings),
        )
        for index, entry in enumerate(queue)
    ]


def holders_text(parties: Sequence[Party]) -> str:
    """Name each party at a lock with its kind and mode."""
    return ", ".join(f"{party.label} ({party.kind}, {party.mode})" for party in parties)


def _lock_rows(
    stands: Sequence[Standing], locks: dict[str, LockState], now: float
) -> list[_Arrival]:
    rows: list[_Arrival] = []
    for stand in stands:
        place = stand.waits()
        if place is None:
            continue
        held_by = tuple(p for p in locks[place.lock].held if p.pid != stand.entry.pid)
        who = holders_text(held_by) or "no job of this tool"
        rows.append(
            (
                stand.entry.created,
                Waiter(
                    pid=stand.entry.pid,
                    label=stand.entry.label,
                    kind=stand.entry.kind,
                    memory=stand.entry.memory,
                    waited=_age(now, stand.entry.created),
                    waits_for="lock",
                    reason=f"the {place.lock} lock, {place.mode}: held by {who}",
                    lock=place.lock,
                    mode=place.mode,
                    held_by=held_by,
                ),
            )
        )
    return rows


def _quiet(locks: dict[str, LockState], stray: Sequence[str] | None) -> tuple[bool, str]:
    """Whether a measurement would start now, and what keeps one out."""
    reasons: list[str] = []
    held = len(locks["machine"].held)
    if held:
        plural = "" if held == 1 else "s"
        reasons.append(f"the machine lock is held by {held} job{plural}")
    intent = locks["intent"]
    if any(party.mode == "exclusive" for party in (*intent.held, *intent.waiting)):
        reasons.append("a measurement waits ahead")
    elif intent.held:
        reasons.append("heavy work holds the intent lock")
    if stray:
        reasons.append("stray job scopes are listed")
    return not reasons, "; ".join(reasons)


def _stray(scopes: Sequence[str] | None, known: set[int]) -> tuple[str, ...] | None:
    """The listed job scopes that no live job of the tool owns; None where none are listed."""
    if scopes is None:
        return None
    owners = {scope: pid for pid, scope in _units_by_pid(scopes).items()}
    return tuple(scope for scope in scopes if owners.get(scope) not in known)


def snapshot(directory: Path, readings: Readings) -> Snapshot:
    """Read what runs and what waits, taking no lock and writing nothing."""
    admitted = running(directory, prune=False)
    stands = standings(directory)
    queue = queued(directory)
    units = readings.machine.capped()
    claims = running_claims(admitted, readings.machine.resident, units)
    available = readings.machine.available()
    locks = _locks(stands, readings.now)
    stray = _stray(readings.scopes, {e.pid for e in admitted} | {s.entry.pid for s in stands})
    arrivals = [
        *_queue_rows(queue, claims, available, readings),
        *_lock_rows(stands, locks, readings.now),
    ]
    quiet, quiet_reason = _quiet(locks, stray)
    stamp = datetime.datetime.fromtimestamp(readings.now, datetime.UTC)
    admissible = room(claims, available, readings.reserve, readings.machine.total)
    return Snapshot(
        generated_at=stamp.strftime("%Y-%m-%dT%H:%M:%SZ"),
        state_directory=directory,
        state_exists=directory.is_dir(),
        quiet=quiet,
        quiet_reason=quiet_reason,
        admissible=0 if queue else admissible,
        queue_length=len(queue),
        enforcement=readings.enforcement,
        total=readings.machine.total,
        available=available,
        reserve=readings.reserve,
        unclaimed=sum(claim.unclaimed for claim in claims),
        running=_running_rows(admitted, stands, readings),
        waiting=tuple(row for _arrived, row in sorted(arrivals, key=lambda a: (a[0], a[1].pid))),
        locks=locks,
        units=tuple(unit for unit in units if not unit.jobs) if readings.reads_units else None,
        stray_scopes=stray,
    )
