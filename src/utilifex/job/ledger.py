"""The record of every job: one JSON line each, appended to `jobs.jsonl`."""

from __future__ import annotations

import datetime
import fcntl
import json
from collections.abc import Sequence
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any


def now() -> str:
    """Return the present moment in UTC, as ISO 8601 to the second."""
    return datetime.datetime.now(datetime.UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


@dataclass(frozen=True, slots=True, kw_only=True)
class Record:
    """What one job was, and how it ended.

    Attributes:
        label: The name the caller gave the job.
        kind: `run` or `measure`.
        command: The command and its arguments.
        memory: The memory the job declared, in bytes, or None.
        enforced: Whether the kernel held the job to that memory.
        peak_bytes: The most memory the job held, or None where nothing measured it.
        peak_kind: `kernel` for the cgroup's own figure for the whole job; `sampled` for the
            largest sum over the job's processes that sampling saw, a lower bound.
        events: The cgroup's `memory.events` counts, or None.
        status: The status the tool exited with.
        started: When the job started, UTC.
        ended: When it ended, UTC.
    """

    label: str
    kind: str
    command: Sequence[str]
    memory: int | None
    enforced: bool
    peak_bytes: int | None
    peak_kind: str | None
    events: dict[str, int] | None
    status: int
    started: str
    ended: str


def append(directory: Path, record: Record) -> None:
    """Append `record` to the ledger under `directory`.

    The line is written in one call under an exclusive lock, so two jobs ending together cannot
    interleave their lines.
    """
    line = json.dumps(asdict(record), separators=(",", ":")) + "\n"
    with (directory / "jobs.jsonl").open("a", encoding="utf-8") as ledger:
        fcntl.flock(ledger, fcntl.LOCK_EX)
        ledger.write(line)


def read(directory: Path) -> list[dict[str, Any]]:
    """Return every record in the ledger under `directory`, oldest first.

    A line that is not a JSON object is skipped: a ledger cut short by a full disk must not stop
    every later job.
    """
    try:
        lines = (directory / "jobs.jsonl").read_text(encoding="utf-8").splitlines()
    except FileNotFoundError:
        return []
    records: list[dict[str, Any]] = []
    for line in lines:
        try:
            parsed = json.loads(line)
        except ValueError:
            continue
        if isinstance(parsed, dict):
            records.append(parsed)  # pyright: ignore[reportUnknownArgumentType] -- JSON, checked a dict
    return records
