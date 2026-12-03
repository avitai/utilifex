"""What a waiting or refused job says about why, in the terms `utilifex-job status` uses.

A heavy job waiting at a lock names the jobs that hold it. A refused measurement (exit 75) names
what held the machine when its wait ran out, telling apart the cases a person otherwise works
out by hand from the lock holders and the unit list:

- the machine lock held by running work, each job by label, kind, declared memory and how long
  it has held the lock, or by another measurement;
- the intent lock held by a measurement that waits ahead of this one for the machine;
- the intent lock held only by heavy work queued behind a running measurement, which has not
  started and will once that measurement ends;
- no job of the tool holding the lock when the wait ran out: it passed between short jobs for
  the whole wait, or a process the tool did not start holds it.

Each ends by pointing at `utilifex-job status`.
"""

from __future__ import annotations

from collections.abc import Sequence
from typing import Final

from utilifex.job.admission import STATUS_POINTER
from utilifex.job.display import duration
from utilifex.job.errors import LockWaitExpiredError
from utilifex.job.holders import Standing
from utilifex.job.memory import format_memory
from utilifex.job.status import Party, Snapshot

NO_RECORDED_HOLDER: Final = (
    "no job of this tool held it when the wait ran out: it passed between short jobs throughout"
    " the wait, or a process the tool did not start holds it"
)
_STABLE: Final = {
    "intent": "waiting behind a quiet window",
    "machine": "waiting for a quiet window to end",
}


def _who(kind: str, label: str) -> str:
    return f"the measurement {label}" if kind == "measure" else f"the job {label}"


def lock_wait(lock: str, stands: Sequence[Standing], self_pid: int) -> str:
    """Say why a heavy job waits at `lock`: who holds it, from the records in `stands`."""
    holders = [
        _who(stand.entry.kind, stand.entry.label)
        for stand in stands
        if stand.entry.pid != self_pid and stand.holds(lock)
    ]
    if not holders:
        return f"{_STABLE[lock]}: no job of this tool holds the {lock} lock; {STATUS_POINTER}"
    verb = "holds" if len(holders) == 1 else "hold"
    return f"{_STABLE[lock]}: {', '.join(holders)} {verb} the {lock} lock; {STATUS_POINTER}"


def _party_line(party: Party) -> str:
    return (
        f"  {party.label}: {party.kind}, {format_memory(party.memory)} declared,"
        f" {party.mode} hold for {duration(party.age)}"
    )


def _machine_cause(held: Sequence[Party]) -> str:
    window = next((party for party in held if party.mode == "exclusive"), None)
    if window is not None:
        return f", by the measurement {window.label}:"
    plural = "" if len(held) == 1 else "s"
    return f", by running work, {len(held)} job{plural} of this tool:"


def _intent_cause(held: Sequence[Party], running: Sequence[Party]) -> str:
    ahead = next((party for party in held if party.mode == "exclusive"), None)
    if ahead is not None:
        return f", by the measurement {ahead.label}, which waits ahead of this one for the machine:"
    if running:
        return (
            f", by heavy work queued behind the running measurement {running[0].label}, which"
            " has not started:"
        )
    return ", by heavy work taking the machine lock:"


def refusal(error: LockWaitExpiredError, snap: Snapshot, self_pid: int) -> str:
    """Return the lines a measurement refused at a lock prints, the first naming the cause."""
    held = [party for party in snap.locks[error.lock].held if party.pid != self_pid]
    named = list(held)
    if not held:
        cause = f"; {NO_RECORDED_HOLDER}"
    elif error.lock == "machine":
        cause = _machine_cause(held)
    else:
        windows = [p for p in snap.locks["machine"].held if p.mode == "exclusive"]
        cause = _intent_cause(held, windows)
        if not any(party.mode == "exclusive" for party in held):
            named.extend(windows)
    lines = [f"{error}{cause}", *(_party_line(party) for party in named)]
    lines.extend(
        f"  {unit.name}: a capped unit the tool did not start, cap {format_memory(unit.cap)},"
        f" anon {format_memory(unit.anon)}; it holds no lock and keeps no measurement out"
        for unit in snap.units or ()
    )
    lines.append(STATUS_POINTER)
    return "\n".join(lines)
