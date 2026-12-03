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
