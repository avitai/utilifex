"""Read the header every script carries: its purpose, tags, commands, systems and status.

One reader for every tool that needs a script's header (`find-script`, `gen-index`,
`threat-model-check`, `check-deps`), so that they cannot disagree about what a header says.

A shell script carries the fields as comments, a Python script as the first lines of its
docstring, which may open with a prefix such as `r`.

The status says whether a script is ready to rely on (docs/style.md, "Required header"):
`Status: released`, or `Status: held` with a one-line `Held-Reason:` saying why. A held script
stays in the repository and is marked as held wherever it is offered.
"""

from __future__ import annotations

import re
from dataclasses import dataclass
from pathlib import Path
from typing import Final

FIELDS: Final = (
    "Purpose",
    "Tags",
    "Deps-Required",
    "Deps-Optional",
    "Python-Environment",
    "OS",
    "Status",
    "Held-Reason",
)
RELEASED: Final = "released"
HELD: Final = "held"
STATUSES: Final = (RELEASED, HELD)
_FIELD_LINE: Final = re.compile(r"^\s*(?:#|[rRbBuU]{0,2}\"\"\")?\s*([A-Z][A-Za-z-]+):\s*(.*?)\s*$")
_HEADER_LINES: Final = 60
_SUFFIXES: Final = (".sh", ".py")


def parse_header(path: Path) -> dict[str, str]:
    """Return the header fields of the script at `path`; none if it cannot be read.

    Only the first lines are read, and the first value of a field stands, so prose further down
    that happens to start with a field's name does not replace it.
    """
    try:
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()[:_HEADER_LINES]
    except OSError:
        return {}
    fields: dict[str, str] = {}
    for line in lines:
        match = _FIELD_LINE.match(line)
        if match and match.group(1) in FIELDS:
            fields.setdefault(match.group(1), match.group(2))
    return fields


def status_problems(fields: dict[str, str]) -> list[str]:
    """What is wrong with the status of a header's `fields`; empty when nothing is.

    A missing or empty `Status`, a value other than `released` or `held`, and `held` without a
    `Held-Reason` are each a problem: a script whose status cannot be read is never taken for a
    released one.
    """
    status = fields.get("Status", "")
    if not status:
        return ["missing header field: Status"]
    if status not in STATUSES:
        return [f'Status is "{status}"; it must be {RELEASED} or {HELD}']
    if status == HELD and not fields.get("Held-Reason"):
        return ["Status: held needs a Held-Reason: line saying why"]
    return []


class StatusError(ValueError):
    """A header whose `Status` is missing or is neither `released` nor `held`."""


def release_status(path: Path) -> tuple[str, str] | None:
    """The release status of the script at `path`, as `header_status` in lib/bash/headers.sh.

    The one reader the runtimes use, by the rule of `status_problems`: `("released", "")`, or
    `("held", REASON)` with the Held-Reason ("no reason given" without one: threat-model-check
    reports that header, and the script is still held). None for a file with no header field at
    all, or that cannot be read: no script (a test runner's argv[0]).

    Raises:
        StatusError: The header's `Status` is missing or is neither value; the message names
            `path`. Such a header is never read as either state.
    """
    fields = parse_header(path)
    if not fields:
        return None
    status = fields.get("Status", "")
    if status == RELEASED:
        return RELEASED, ""
    if status == HELD:
        return HELD, fields.get("Held-Reason") or "no reason given"
    problem = (
        f'Status is "{status}"; it must be {RELEASED} or {HELD}'
        if status
        else "missing header field: Status"
    )
    msg = f"{path}: {problem}; its header must say Status: {RELEASED} or Status: {HELD}"
    raise StatusError(msg)


def _words(value: str) -> tuple[str, ...]:
    return tuple(word for word in re.split(r"[,\s]+", value) if word)


@dataclass(frozen=True, slots=True)
class Script:
    """A script and what its header says."""

    path: Path
    category: str
    purpose: str
    os: str
    tags: tuple[str, ...]
    deps_required: tuple[str, ...]
    deps_optional: tuple[str, ...]
    status: str
    held_reason: str

    @property
    def is_held(self) -> bool:
        """Whether the script is held: anything but `released`, so a bad status is not offered."""
        return self.status != RELEASED


def read_script(path: Path) -> Script | None:
    """Return the script at `path`, or None when it has no header."""
    fields = parse_header(path)
    if not fields:
        return None
    return Script(
        path=path,
        category=path.parent.name,
        purpose=fields.get("Purpose", ""),
        os=fields.get("OS", ""),
        tags=_words(fields.get("Tags", "")),
        deps_required=_words(fields.get("Deps-Required", "")),
        deps_optional=_words(fields.get("Deps-Optional", "")),
        status=fields.get("Status", ""),
        held_reason=fields.get("Held-Reason", ""),
    )


def scripts(root: Path) -> list[Script]:
    """Return every script under `root/scripts/<category>/`, ordered by path."""
    found: list[Script] = []
    for path in sorted((root / "scripts").glob("*/*")):
        if path.is_file() and path.suffix in _SUFFIXES and (script := read_script(path)):
            found.append(script)
    return found
