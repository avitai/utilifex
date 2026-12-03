"""Structured logging matching the bash helper API.

Mirrors `lib/bash/log.sh`: levels DEBUG/INFO/WARN/ERROR; UTC ISO-8601
timestamps; an optional log file, `$UTILIFEX_LOG_FILE` when set, else under `$LOG_DIR`, by
default `$XDG_STATE_HOME/utilifex/logs` (`$HOME/.local/state/utilifex/logs` when
XDG_STATE_HOME is unset, empty or not absolute, as the XDG Base Directory Specification says).
A log file that cannot be created leaves logging on stderr, with one warning saying so.

Never uses `print()` for diagnostics (Rule 12). Callers should use
`get_logger(__name__)` and the level-named methods on the returned logger.
"""

from __future__ import annotations

import logging
import os
import sys
import time
from datetime import UTC, datetime
from pathlib import Path
from typing import Final

_LEVEL_MAP: Final[dict[str, int]] = {
    "DEBUG": logging.DEBUG,
    "INFO": logging.INFO,
    "WARN": logging.WARNING,
    "WARNING": logging.WARNING,
    "ERROR": logging.ERROR,
    "ERR": logging.ERROR,
}

_DEFAULT_FORMAT: Final[str] = "%(asctime)s [%(levelname)s] %(message)s"
_DEFAULT_DATEFMT: Final[str] = "%Y-%m-%dT%H:%M:%SZ"


def _utc_converter(ts: float | None) -> time.struct_time:
    """Convert an epoch timestamp to a UTC `struct_time` for log formatters."""
    return datetime.fromtimestamp(ts or 0.0, tz=UTC).timetuple()


#: The level names a line shows that differ from `logging`'s: lib/bash/log.sh writes "[WARN]".
_SHOWN_LEVEL_NAMES: Final[dict[str, str]] = {"WARNING": "WARN"}


class _UtcFormatter(logging.Formatter):
    """Logging formatter that always uses UTC for `asctime`, and names levels as log.sh does."""

    converter = staticmethod(_utc_converter)

    def format(self, record: logging.LogRecord) -> str:
        """Format `record` with its level named as lib/bash/log.sh names it ("WARN")."""
        shown = _SHOWN_LEVEL_NAMES.get(record.levelname)
        if shown is None:
            return super().format(record)
        # A copy: the record is shared with every other handler that formats it.
        renamed = logging.makeLogRecord(record.__dict__)
        renamed.levelname = shown
        return super().format(renamed)


def _resolve_level(name: str | None) -> int:
    """Resolve a level name (or `$UTILIFEX_LOG_LEVEL`) to a `logging` constant."""
    if not name:
        name = os.environ.get("UTILIFEX_LOG_LEVEL", "INFO")
    return _LEVEL_MAP.get(name.upper(), logging.INFO)


def _state_dir() -> Path | None:
    """The base directory for state: `$XDG_STATE_HOME` when absolute, else `$HOME/.local/state`.

    The XDG Base Directory Specification: a relative path in its variables "should be
    considered invalid and ignored". `None` when neither gives an absolute directory.
    """
    xdg = os.environ.get("XDG_STATE_HOME", "")
    if os.path.isabs(xdg):
        return Path(xdg)
    home = os.environ.get("HOME", "")
    if os.path.isabs(home):
        return Path(home) / ".local" / "state"
    return None


def _resolve_log_file(name: str, log_dir: Path | None) -> Path | None:
    """Pick a log path as `log_init` in lib/bash/log.sh does; `None` when there is none.

    A relative `$LOG_DIR` is ignored, with one warning, by the XDG Base Directory
    Specification's rule for its own variables: it would put the log wherever the run started.
    """
    if env_path := os.environ.get("UTILIFEX_LOG_FILE"):
        return Path(env_path)
    if log_dir is None and (env_dir := os.environ.get("LOG_DIR")):
        if os.path.isabs(env_dir):
            log_dir = Path(env_dir)
        else:
            logging.getLogger(__name__).warning(
                'LOG_DIR "%s" is not an absolute path and was ignored', env_dir
            )
    if log_dir is None:
        state = _state_dir()
        if state is None:
            return None
        log_dir = state / "utilifex" / "logs"
    ts = datetime.now(tz=UTC).strftime("%Y%m%d_%H%M%S")
    return log_dir / f"{name}_{ts}.log"


def _open_log_file(path: Path | None) -> logging.FileHandler | str:
    """A handler writing to `path`, its directory created; else why it could not be."""
    if path is None:
        return "neither XDG_STATE_HOME nor HOME names an absolute directory"
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        return logging.FileHandler(path, encoding="utf-8")
    except OSError as e:
        return str(e)


def configure(
    name: str = "utilifex",
    *,
    level: str | None = None,
    log_dir: Path | None = None,
    add_file_handler: bool = True,
) -> Path | None:
    """Configure root-style logging for a script.

    Args:
        name: Script name; used as the log-file stem.
        level: Override `$UTILIFEX_LOG_LEVEL`.
        log_dir: Override `$LOG_DIR`.
        add_file_handler: When `True`, also write to a timestamped file.

    Returns:
        The path to the log file when one was created, otherwise `None`. A file that cannot
        be created is not an error: one warning says so and logging stays on stderr.
    """
    root = logging.getLogger()
    root.setLevel(_resolve_level(level))

    fmt = _UtcFormatter(_DEFAULT_FORMAT, datefmt=_DEFAULT_DATEFMT)

    stream = logging.StreamHandler(sys.stderr)
    stream.setFormatter(fmt)
    root.addHandler(stream)

    if not add_file_handler:
        return None
    log_path = _resolve_log_file(name, log_dir)
    opened = _open_log_file(log_path)
    if isinstance(opened, str):
        where = log_path.parent if log_path is not None else "a state directory"
        logging.getLogger(__name__).warning(
            "cannot write a log file under %s (%s); logging to stderr only", where, opened
        )
        return None
    opened.setFormatter(fmt)
    root.addHandler(opened)
    return log_path


def get_logger(name: str) -> logging.Logger:
    """Return the named logger.

    Configuration is the caller's responsibility: call `configure()` once
    at script entry, then use this from any module.
    """
    return logging.getLogger(name)
