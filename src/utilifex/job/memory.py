"""Read and write sizes of memory as a job declares them."""

from __future__ import annotations

import re
from typing import Final

from utilifex.job.errors import JobToolError

_UNITS: Final = {"": 1, "K": 2**10, "M": 2**20, "G": 2**30, "T": 2**40}
_GIB: Final = 2**30
_MIB: Final = 2**20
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


def format_memory(amount: int) -> str:
    """Return `amount` bytes as a person reads it, in the units `parse_memory` takes.

    Gibibytes to one decimal from 1G up (`6.0G`), whole mebibytes below (`256M`).
    """
    return f"{amount / _GIB:.1f}G" if amount >= _GIB else f"{amount // _MIB}M"
