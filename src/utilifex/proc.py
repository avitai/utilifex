"""Subprocess wrappers with structured logging and dry-run support.

Mirrors `lib/bash/dryrun.sh`. Use `run()` instead of `subprocess.run()` so
that `--dry-run` is honored consistently across all `utilifex` Python scripts.
Specific exception types are raised on failure (Rule 6: no bare `except`,
no swallowed errors).
"""

from __future__ import annotations

import os
import shlex
import subprocess  # noqa: S404 - wrappers documented; callers pass safe input
from collections.abc import Mapping, Sequence
from pathlib import Path

from utilifex.log import get_logger

logger = get_logger(__name__)


class ProcessError(RuntimeError):
    """Raised when a wrapped subprocess exits non-zero."""

    def __init__(self, cmd: Sequence[str], returncode: int, stderr: str = "") -> None:
        """Build a process error referencing the command and exit code."""
        self.cmd = list(cmd)
        self.returncode = returncode
        self.stderr = stderr
        super().__init__(
            f"command {shlex.join(self.cmd)!r} exited {returncode}"
            + (f": {stderr.strip()}" if stderr else "")
        )


def dry_run_value(value: str | None) -> bool:
    """Read a `DRY_RUN` value as `dry_run_validate` in lib/bash/dryrun.sh does.

    "1" is a dry run; "0", an empty value and no value at all are a real one.

    Raises:
        ValueError: Any other value, named in the message. Both languages refuse it rather than
            guess: Click alone reads "true" as a dry run, where bash ran for real.
    """
    if value in (None, "", "0"):
        return False
    if value == "1":
        return True
    msg = f'DRY_RUN: invalid value "{value}" (1 for a dry run; 0, empty or unset for a real one)'
    raise ValueError(msg)


def is_dry_run() -> bool:
    """Whether `$DRY_RUN` asks for a dry run, the variable the bash helpers read.

    Raises:
        ValueError: `$DRY_RUN` is not 0, 1, empty or unset (`dry_run_value`).
    """
    return dry_run_value(os.environ.get("DRY_RUN"))


def run(
    cmd: Sequence[str],
    *,
    cwd: Path | None = None,
    env: Mapping[str, str] | None = None,
    check: bool = True,
    capture: bool = False,
    timeout: float | None = None,
) -> subprocess.CompletedProcess[str]:
    """Run a command, honoring `$DRY_RUN`.

    Args:
        cmd: Argv list (NEVER a shell string: passing a string would invite
            command injection; use `shlex.split` if you have a string).
        cwd: Working directory.
        env: Environment overrides (full env if provided, like
            `subprocess.run`'s `env=` parameter).
        check: Raise `ProcessError` if exit code is non-zero.
        capture: Capture stdout/stderr as text.
        timeout: Seconds before raising `subprocess.TimeoutExpired`.

    Returns:
        The `CompletedProcess`. In dry-run mode, returns a synthetic
        `CompletedProcess(returncode=0, stdout="", stderr="")`.

    Raises:
        ProcessError: If `check=True` and the command exited non-zero.
    """
    if not cmd:
        raise ValueError("run() requires a non-empty argv")
    rendered = shlex.join(cmd)
    if is_dry_run():
        logger.info("DRY-RUN $ %s", rendered)
        return subprocess.CompletedProcess(args=list(cmd), returncode=0, stdout="", stderr="")
    logger.debug("$ %s", rendered)
    try:
        result = subprocess.run(  # noqa: S603 - argv list, no shell=True
            list(cmd),
            cwd=cwd,
            env=dict(env) if env is not None else None,
            check=False,
            text=True,
            capture_output=capture,
            timeout=timeout,
        )
    except FileNotFoundError as e:
        raise ProcessError(cmd, returncode=127, stderr=str(e)) from e
    if check and result.returncode != 0:
        raise ProcessError(cmd, returncode=result.returncode, stderr=result.stderr or "")
    return result
