"""The small files the tool keeps under its state directory, one per job, and how they are written.

Each record is one JSON object in a file of its own, under a directory of the state directory
(`running/`, `waiting/`, `holders/`). Readers list those directories while jobs write them, so a
record is written whole or not at all: to a temporary file in the state directory itself, which
no reader lists, then renamed over its name, which `rename(2)` does atomically within one file
system.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any, cast


def write_atomically(path: Path, text: str) -> None:
    """Write `text` to `path`, a file one directory below the state directory, whole.

    The temporary file sits in the state directory beside the record's own directory, so a
    reader that lists that directory never sees it. Its name carries the record's, which names
    the job that writes it, so two jobs never share one.
    """
    temporary = path.parent.parent / f".{path.parent.name}-{path.name}.tmp"
    temporary.write_text(text, encoding="utf-8")
    os.replace(temporary, path)


def read_object(path: Path) -> dict[str, Any] | None:
    """Return the JSON object in `path`, or None when it is gone or holds no object.

    A record removed between listing and reading is the normal race of a job that ended.
    """
    try:
        parsed = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(parsed, dict):
        return None
    return cast("dict[str, Any]", parsed)
