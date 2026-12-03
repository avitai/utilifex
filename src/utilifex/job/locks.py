"""The two advisory locks every job takes, and the order it takes them in.

MACHINE: heavy work holds it shared for its whole life; a measurement holds it exclusively.
INTENT: a turnstile. `flock` gives a waiting exclusive request no priority over new shared ones,
so back-to-back heavy jobs would starve a waiting measurement. A measurement holds INTENT
exclusively while it waits for MACHINE, and a heavy job holds INTENT shared while it acquires
MACHINE, so new heavy jobs queue behind a waiting measurement and jobs already running finish.
Each releases INTENT as soon as it holds MACHINE. This is the turnstile of a readers-writer lock
with writer priority.

The locks are `flock(2)` locks on files under the state directory. A lock dies with the process
that holds it, and Python opens the files non-inheritable, so no job inherits one.

`flock(2)` does not say who holds a lock. So each call marks where its process stands, through a
`Marker`, at every step: waiting for a lock or holding it, and in which mode. The mark is
cleared when the hold is released. `utilifex.job.holders` keeps the marks where
`utilifex-job status` and a refused measurement read them.
"""

from __future__ import annotations

import fcntl
import os
import time
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from pathlib import Path
from typing import IO, Final, Protocol

from utilifex.job.errors import JobToolError, LockWaitExpiredError

STATE_DIR_VARIABLE: Final = "UTILIFEX_JOB_STATE_DIR"
LOCK_NAMES: Final = ("intent", "machine")
_POLL_SECONDS: Final = 0.05


@dataclass(frozen=True, slots=True, kw_only=True)
class Place:
    """Where one process stands at one lock.

    Attributes:
        lock: `intent` or `machine`.
        mode: `shared` or `exclusive`.
        held: True when the process holds the lock, False while it waits for it.
        since: When the process came to stand there, in seconds since the epoch.
    """

    lock: str
    mode: str
    held: bool
    since: float


class Marker(Protocol):
    """Records where the calling process stands at the locks."""

    def mark(self, places: Sequence[Place]) -> None:
        """Record that the process stands at `places` now, replacing what was recorded."""
        ...

    def clear(self) -> None:
        """Record that the process stands at no lock."""
        ...


def _located() -> tuple[Path, str]:
    override = os.environ.get(STATE_DIR_VARIABLE)
    if override:
        return Path(override), STATE_DIR_VARIABLE
    base = os.environ.get("XDG_STATE_HOME") or str(Path.home() / ".local" / "state")
    return Path(
        base
    ) / "utilifex" / "job", f"XDG_STATE_HOME, or {STATE_DIR_VARIABLE} to choose another"


def state_path() -> Path:
    """Return the directory that holds the locks and the records, without creating it.

    `UTILIFEX_JOB_STATE_DIR` overrides it; otherwise `$XDG_STATE_HOME/utilifex/job`, with
    `~/.local/state` standing in for an unset `XDG_STATE_HOME`. The path is an ordinary one under
    the home directory on Linux and on macOS.
    """
    return _located()[0]


def state_dir() -> Path:
    """Return the directory `state_path` names, creating it.

    Raises:
        JobToolError: The directory could not be created (its parent is a file, it cannot be
            written, its name is too long): the tool's own failure, exit 125.
    """
    directory, source = _located()
    try:
        directory.mkdir(parents=True, exist_ok=True)
    except OSError as error:
        msg = f"cannot create the state directory {directory} ({source}): {error.strerror or error}"
        raise JobToolError(msg) from error
    return directory


def _open(path: Path) -> IO[str]:
    try:
        return path.open("a")
    except OSError as error:
        raise JobToolError(f"cannot open {path}: {error}") from error


def _try_lock(handle: IO[str], operation: int) -> bool:
    try:
        fcntl.flock(handle, operation | fcntl.LOCK_NB)
    except BlockingIOError:
        return False
    return True


def _lock_within(handle: IO[str], operation: int, seconds: float) -> bool:
    """Take the lock, polling until `seconds` have passed. Returns whether it was taken."""
    deadline = time.monotonic() + seconds
    while not _try_lock(handle, operation):
        if time.monotonic() >= deadline:
            return False
        time.sleep(_POLL_SECONDS)
    return True


def _place(lock: str, mode: str, *, held: bool) -> Place:
    return Place(lock=lock, mode=mode, held=held, since=time.time())


@dataclass(frozen=True)
class Hold:
    """A held MACHINE lock. Releasing it closes the file and clears the process's mark."""

    handle: IO[str]
    waited_seconds: float
    marker: Marker

    def release(self) -> None:
        """Release the lock, then clear the mark, so a mark never hides a holder."""
        self.handle.close()
        self.marker.clear()


def hold_shared(directory: Path, marker: Marker, waiting: Callable[[str], None]) -> Hold:
    """Take MACHINE shared, through the turnstile. Waits without a bound.

    Args:
        directory: The state directory.
        marker: Records where this process stands at each step.
        waiting: Called with the name of the lock, after the mark, when the call has to wait.
    """
    started = time.monotonic()
    machine = _open(directory / "machine.lock")
    try:
        with _open(directory / "intent.lock") as intent:
            if not _try_lock(intent, fcntl.LOCK_SH):
                marker.mark([_place("intent", "shared", held=False)])
                waiting("intent")
                fcntl.flock(intent, fcntl.LOCK_SH)
            if not _try_lock(machine, fcntl.LOCK_SH):
                turnstile = _place("intent", "shared", held=True)
                marker.mark([turnstile, _place("machine", "shared", held=False)])
                waiting("machine")
                fcntl.flock(machine, fcntl.LOCK_SH)
            marker.mark([_place("machine", "shared", held=True)])
    except BaseException:
        machine.close()
        marker.clear()
        raise
    return Hold(machine, time.monotonic() - started, marker)


def hold_shared_nested(directory: Path, marker: Marker) -> Hold:
    """Take MACHINE shared from inside a running job, skipping the turnstile.

    The outer job's shared hold covers this one, and waiting at INTENT would hold the outer job,
    and a waiting measurement with it, until the measurement's wait ran out.

    Raises:
        JobToolError: If MACHINE is held exclusively, so this call runs inside a measurement.
    """
    machine = _open(directory / "machine.lock")
    if not _try_lock(machine, fcntl.LOCK_SH):
        machine.close()
        raise JobToolError(
            "heavy work cannot start inside a measurement: the machine lock is held exclusively"
            " by the call this one runs inside"
        )
    marker.mark([_place("machine", "shared", held=True)])
    return Hold(machine, 0.0, marker)


def hold_exclusive(directory: Path, wait_seconds: float, marker: Marker) -> Hold:
    """Take MACHINE exclusively, through the turnstile, within `wait_seconds` in total.

    Raises:
        LockWaitExpiredError: If either lock was still held when the wait ran out; the mark is
            cleared first.
    """
    started = time.monotonic()
    machine = _open(directory / "machine.lock")
    try:
        with _open(directory / "intent.lock") as intent:
            marker.mark([_place("intent", "exclusive", held=False)])
            if not _lock_within(intent, fcntl.LOCK_EX, wait_seconds):
                raise LockWaitExpiredError(
                    "intent", wait_seconds=wait_seconds, waited_seconds=time.monotonic() - started
                )
            turnstile = _place("intent", "exclusive", held=True)
            marker.mark([turnstile, _place("machine", "exclusive", held=False)])
            remaining = max(0.0, wait_seconds - (time.monotonic() - started))
            if not _lock_within(machine, fcntl.LOCK_EX, remaining):
                raise LockWaitExpiredError(
                    "machine", wait_seconds=wait_seconds, waited_seconds=time.monotonic() - started
                )
            marker.mark([_place("machine", "exclusive", held=True)])
    except BaseException:
        machine.close()
        marker.clear()
        raise
    return Hold(machine, time.monotonic() - started, marker)
