"""Parse the memory a job declares."""

from __future__ import annotations

import re
from typing import Final

from utilifex.job.errors import JobToolError

_UNITS: Final = {"": 1, "K": 2**10, "M": 2**20, "G": 2**30, "T": 2**40}
_SIZE: Final = re.compile(r"^(\d+)([KMGT]?)$")


def parse_memory(text: str) -> int:
    """Return the bytes `text` names.

    Args:
        text: A whole number with an optional binary suffix, as systemd reads it: `6G` is
            6 * 2**30 bytes, `512M`, `1048576`.

    Returns:
        The number of bytes.

    Raises:
        JobToolError: If `text` is not such a size, or is zero.
    """
    match = _SIZE.match(text.strip().upper())
    if match is None:
        raise JobToolError(f"--memory needs a size such as 6G or 512M, not {text!r}")
    size = int(match.group(1)) * _UNITS[match.group(2)]
    if size == 0:
        raise JobToolError("--memory must be more than zero")
    return size
