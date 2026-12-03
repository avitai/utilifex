"""Exit statuses the tool reserves, and the errors that carry them."""

from __future__ import annotations

from typing import Final

NOT_QUIET: Final = 75
"""A measurement could not get the machine to itself within its wait."""

TOOL_FAILED: Final = 125
"""The tool itself failed. Reserved so it is never read as a job's status: pytest uses 1 to 5."""

OOM_KILLED: Final = 137
"""The kernel killed a process of the job at its memory limit."""


class JobToolError(Exception):
    """The tool failed before or around the job; exits with `TOOL_FAILED`."""


class NotQuietError(Exception):
    """A measurement was refused; exits with `NOT_QUIET`."""


class LockWaitExpiredError(NotQuietError):
    """A measurement's wait ran out at one of the two locks.

    Attributes:
        lock: The lock still held when the wait ran out, `intent` or `machine`.
        waited_seconds: How long the call waited in all.
    """

    def __init__(self, lock: str, *, wait_seconds: float, waited_seconds: float) -> None:
        """Say which lock was held and for how long the call waited."""
        if lock == "intent":
            message = f"the intent lock was held for the whole {wait_seconds:g} s"
        else:
            message = f"the machine lock was still held after {waited_seconds:.0f} s of waiting"
        super().__init__(message)
        self.lock = lock
        self.waited_seconds = waited_seconds
