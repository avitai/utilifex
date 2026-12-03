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
"""

from __future__ import annotations

import fcntl
import os
import time
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import IO, Final

from utilifex.job.errors import JobToolError, NotQuietError

STATE_DIR_VARIABLE: Final = "UTILIFEX_JOB_STATE_DIR"
_POLL_SECONDS: Final = 0.05


def state_dir() -> Path:
    """Return the directory that holds the locks, creating it.

    `UTILIFEX_JOB_STATE_DIR` overrides it; otherwise `$XDG_STATE_HOME/utilifex/job`, with
    `~/.local/state` standing in for an unset `XDG_STATE_HOME`. The path is an ordinary one under
    the home directory on Linux and on macOS.

    Raises:
        JobToolError: The directory could not be created (its parent is a file, it cannot be
            written, its name is too long): the tool's own failure, exit 125.
    """
    override = os.environ.get(STATE_DIR_VARIABLE)
    if override:
        directory = Path(override)
        source = STATE_DIR_VARIABLE
    else:
        base = os.environ.get("XDG_STATE_HOME") or str(Path.home() / ".local" / "state")
        directory = Path(base) / "utilifex" / "job"
        source = f"XDG_STATE_HOME, or {STATE_DIR_VARIABLE} to choose another"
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


@dataclass(frozen=True)
class Hold:
    """A held MACHINE lock. Closing the file releases it."""

    handle: IO[str]
    waited_seconds: float

    def release(self) -> None:
        """Release the lock."""
        self.handle.close()


def hold_shared(directory: Path, say: Callable[[str], None]) -> Hold:
    """Take MACHINE shared, through the turnstile. Waits without a bound.

    Args:
        directory: The state directory.
        say: Called with a line when the call has to wait.
    """
    started = time.monotonic()
    machine = _open(directory / "machine.lock")
    with _open(directory / "intent.lock") as intent:
        if not _try_lock(intent, fcntl.LOCK_SH):
            say("waiting behind a quiet window")
            fcntl.flock(intent, fcntl.LOCK_SH)
        if not _try_lock(machine, fcntl.LOCK_SH):
            say("waiting for a quiet window to end")
            fcntl.flock(machine, fcntl.LOCK_SH)
    return Hold(machine, time.monotonic() - started)


def hold_shared_nested(directory: Path) -> Hold:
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
    return Hold(machine, 0.0)


def hold_exclusive(directory: Path, wait_seconds: float) -> Hold:
    """Take MACHINE exclusively, through the turnstile, within `wait_seconds` in total.

    Raises:
        NotQuietError: If either lock was still held when the wait ran out.
    """
    started = time.monotonic()
    machine = _open(directory / "machine.lock")
    with _open(directory / "intent.lock") as intent:
        if not _lock_within(intent, fcntl.LOCK_EX, wait_seconds):
            machine.close()
            raise NotQuietError(
                f"the intent lock was held for the whole {wait_seconds:g} s (a measurement"
                " waiting ahead of this one, or heavy work queued behind a running measurement)"
            )
        remaining = max(0.0, wait_seconds - (time.monotonic() - started))
        if not _lock_within(machine, fcntl.LOCK_EX, remaining):
            machine.close()
            waited = time.monotonic() - started
            raise NotQuietError(
                f"the machine lock was still held after {waited:.0f} s of waiting (heavy work,"
                " or another measurement)"
            )
    return Hold(machine, time.monotonic() - started)
