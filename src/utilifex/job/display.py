"""How `utilifex-job status` prints a snapshot: a table for a person, a JSON document for a script.

The table puts the headline a person reads first at the top (whether a measurement would start
now, what a new `run` would be admitted with, whether limits are enforced), then the running and
the waiting jobs, the locks and the capped units the tool did not start, with binary units
(`6.0G`, `256M`) as `systemd-cgtop` prints them, and durations as `[D-]H:MM:SS`, as Slurm's
`squeue` prints a job's time. A unit name and a waiting job's reason are long, so each sits on
its own line below its row, which keeps a row within 100 columns.

The JSON document holds the same facts with exact byte counts and whole seconds, under
`snake_case` keys with the unit in the name (`memory_bytes`, `age_seconds`), as the scripts'
`--json-report` and `bin/find-script --json` write theirs. Every object has all of its keys; a
key that does not apply is null. `schema_version` changes when a key changes meaning or goes.
"""

from __future__ import annotations

import json
from collections.abc import Sequence
from typing import Final

from utilifex.job.claims import Claim
from utilifex.job.locks import LOCK_NAMES
from utilifex.job.memory import format_memory
from utilifex.job.status import JobRow, LockState, Party, Snapshot, Waiter

SCHEMA_VERSION: Final = 1
_SAMPLED_NOTE: Final = (
    "* sampled: the summed resident memory of the job's processes, which counts a shared page\n"
    "  once per process that maps it"
)
_RECORDS_NOTE: Final = (
    "Lock holders are what the tool's own jobs record:\n"
    "a lock file taken by any other process is not shown."
)


def duration(seconds: int | None) -> str:
    """Return `seconds` as `[D-]H:MM:SS`, or `-` when unknown."""
    if seconds is None:
        return "-"
    days, rest = divmod(seconds, 86400)
    hours, rest = divmod(rest, 3600)
    minutes, secs = divmod(rest, 60)
    clock = f"{hours}:{minutes:02d}:{secs:02d}"
    return f"{days}-{hours:02d}:{minutes:02d}:{secs:02d}" if days else clock


def _columns(header: Sequence[str], rows: Sequence[Sequence[str]], right: set[int]) -> list[str]:
    """Align `rows` under `header`, right-aligning the columns in `right` (the figures)."""
    widths = [max([len(title), *(len(row[i]) for row in rows)]) for i, title in enumerate(header)]

    def line(cells: Sequence[str]) -> str:
        padded = [
            cell.rjust(width) if index in right else cell.ljust(width)
            for index, (cell, width) in enumerate(zip(cells, widths, strict=True))
        ]
        return "  ".join(padded).rstrip()

    return [line(header), *(line(row) for row in rows)]


def _admits(snap: Snapshot) -> str:
    if snap.queue_length:
        jobs = "job starts" if snap.queue_length == 1 else "jobs start"
        return f"nothing until {snap.queue_length} waiting {jobs}"
    if snap.admissible == 0:
        return "nothing: the reserve and what running capped work may still take leave no room"
    return f"up to {format_memory(snap.admissible)} for a new run"


def _headline(snap: Snapshot) -> list[str]:
    absent = "" if snap.state_exists else " (absent: no job has run here)"
    quiet = "yes, a measurement would start now" if snap.quiet else f"no, {snap.quiet_reason}"
    enforced = "yes" if snap.enforcement.enforced else "no"
    return [
        f"utilifex-job status at {snap.generated_at}",
        f"state directory: {snap.state_directory}{absent}",
        f"quiet: {quiet}",
        f"admits now: {_admits(snap)}",
        f"limits enforced: {enforced} ({snap.enforcement.how})",
        f"memory: {format_memory(snap.total)} total, {format_memory(snap.available)} available,"
        f" {format_memory(snap.reserve)} reserve, {format_memory(snap.unclaimed)} unclaimed by"
        " running capped work",
    ]


def _anon(row: JobRow) -> str:
    return format_memory(row.anon) + ("*" if row.anon_kind == "sampled" else "")


def _running(rows: Sequence[JobRow]) -> list[str]:
    if not rows:
        return ["RUNNING: none"]
    header = ("LABEL", "KIND", "PID", "DECLARED", "AGE", "ANON")
    cells = [
        (
            row.label,
            row.kind,
            str(row.pid),
            format_memory(row.memory),
            duration(row.age),
            _anon(row),
        )
        for row in rows
    ]
    table = _columns(header, cells, right={2, 3, 4, 5})
    lines = ["RUNNING", table[0]]
    for row, text in zip(rows, table[1:], strict=True):
        lines.append(text)
        if row.unit:
            lines.append(f"  unit: {row.unit}")
    return lines


def _waiting(rows: Sequence[Waiter]) -> list[str]:
    if not rows:
        return ["WAITING: none"]
    header = ("LABEL", "KIND", "PID", "DECLARED", "WAITED")
    cells = [
        (row.label, row.kind, str(row.pid), format_memory(row.memory), duration(row.waited))
        for row in rows
    ]
    table = _columns(header, cells, right={2, 3, 4})
    lines = ["WAITING, in arrival order", table[0]]
    for row, text in zip(rows, table[1:], strict=True):
        lines.extend([text, f"  for {row.reason}"])
    return lines


def _locks(locks: dict[str, LockState]) -> list[str]:
    cells = [
        (
            name,
            state,
            party.mode,
            f"{party.label} ({party.kind}, pid {party.pid}, {duration(party.age)})",
        )
        for name in LOCK_NAMES
        for state, parties in (("held", locks[name].held), ("waiting", locks[name].waiting))
        for party in parties
    ]
    if not cells:
        return ["LOCKS: no job of the tool holds or waits for either lock"]
    return ["LOCKS", *_columns(("LOCK", "STATE", "MODE", "JOB"), cells, right=set())]


def _units(units: Sequence[Claim]) -> list[str]:
    title = "CAPPED UNITS THE TOOL DID NOT START"
    if not units:
        return [f"{title}: none"]
    header = ("UNIT", "CAP", "ANON", "UNCLAIMED")
    cells = [
        (
            unit.name,
            format_memory(unit.cap),
            format_memory(unit.anon),
            format_memory(unit.unclaimed),
        )
        for unit in units
    ]
    return [title, *_columns(header, cells, right={1, 2, 3})]


def _notes(snap: Snapshot) -> list[str]:
    lines: list[str] = []
    if snap.stray_scopes:
        lines.append(
            "STRAY JOB SCOPES (no live job of the tool owns them: a killed tool, or a job"
            " started around it)"
        )
        lines.extend(f"  {scope}" for scope in snap.stray_scopes)
        lines.append("")
    if any(row.anon_kind == "sampled" for row in snap.running):
        lines.append(_SAMPLED_NOTE)
    lines.append(_RECORDS_NOTE)
    return lines


def as_table(snap: Snapshot) -> str:
    """Return the snapshot as the table a person reads."""
    sections = [_headline(snap), _running(snap.running), _waiting(snap.waiting), _locks(snap.locks)]
    if snap.units is not None:
        sections.append(_units(snap.units))
    sections.append(_notes(snap))
    return "\n\n".join("\n".join(section) for section in sections)


def _party(party: Party) -> dict[str, object]:
    return {
        "pid": party.pid,
        "label": party.label,
        "kind": party.kind,
        "memory_bytes": party.memory,
        "mode": party.mode,
        "age_seconds": party.age,
    }


def _running_item(row: JobRow) -> dict[str, object]:
    return {
        "pid": row.pid,
        "label": row.label,
        "kind": row.kind,
        "memory_bytes": row.memory,
        "age_seconds": row.age,
        "anon_bytes": row.anon,
        "anon_kind": row.anon_kind,
        "unit": row.unit,
    }


def _waiting_item(row: Waiter) -> dict[str, object]:
    return {
        "pid": row.pid,
        "label": row.label,
        "kind": row.kind,
        "memory_bytes": row.memory,
        "waited_seconds": row.waited,
        "waits_for": row.waits_for,
        "reason": row.reason,
        "need_bytes": row.need,
        "available_bytes": row.available,
        "shortfall_bytes": row.shortfall,
        "ahead": row.ahead,
        "lock": row.lock,
        "mode": row.mode,
        "held_by": [_party(party) for party in row.held_by],
    }


def _unit_item(unit: Claim) -> dict[str, object]:
    return {
        "unit": unit.name,
        "cap_bytes": unit.cap,
        "anon_bytes": unit.anon,
        "unclaimed_bytes": unit.unclaimed,
    }


def as_json(snap: Snapshot) -> str:
    """Return the snapshot as one JSON document, with exact byte counts."""
    document = {
        "schema_version": SCHEMA_VERSION,
        "generated_at": snap.generated_at,
        "state_directory": str(snap.state_directory),
        "quiet": snap.quiet,
        "admissible_bytes": snap.admissible,
        "limits_enforced": snap.enforcement.enforced,
        "enforcement": snap.enforcement.how,
        "memory": {
            "total_bytes": snap.total,
            "available_bytes": snap.available,
            "reserve_bytes": snap.reserve,
            "unclaimed_bytes": snap.unclaimed,
        },
        "running": [_running_item(row) for row in snap.running],
        "waiting": [_waiting_item(row) for row in snap.waiting],
        "locks": {
            name: {
                "held": [_party(party) for party in snap.locks[name].held],
                "waiting": [_party(party) for party in snap.locks[name].waiting],
            }
            for name in LOCK_NAMES
        },
        "units": None if snap.units is None else [_unit_item(unit) for unit in snap.units],
        "stray_scopes": None if snap.stray_scopes is None else list(snap.stray_scopes),
    }
    return json.dumps(document, indent=2)
