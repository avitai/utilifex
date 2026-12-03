"""JSON-report builder with schema parity vs. `lib/bash/json.sh`.

Every script under `scripts/` may emit a machine-readable report at the
location given by `--json-report=PATH`. Both bash and Python helpers
produce the same shape so downstream consumers don't care which language
authored the report.

Schema v1 (see `lib/bash/json.sh` for the canonical definition):
    schema_version, name, category, version, started_at, ended_at,
    duration_seconds, exit_code, status, host, os, user, log_file,
    params, counts, errors[], warnings[].
"""

from __future__ import annotations

import getpass
import json
import os
import platform
import re
import socket
import time
from dataclasses import dataclass, field
from datetime import UTC, datetime
from pathlib import Path
from typing import ClassVar, Final, Literal, cast

from utilifex.files import replace_on_success

SCHEMA_VERSION: Final[int] = 1

Status = Literal["success", "failure", "partial", "dry-run", "running", "unknown"]

#: A count as text: a whole number in its one canonical spelling, no leading zero, no plus sign
#: and no "-0", as `report_set_count` in lib/bash/json.sh reads it.
_CANONICAL_INTEGER: Final = re.compile(r"0|-?[1-9][0-9]*")

#: The largest count either writer holds: 2^63 - 1, the largest bash integer. JSON leaves the
#: range to the reader (RFC 8259, section 6); a 64-bit bound is one both languages keep exactly.
MAX_COUNT: Final[int] = 2**63 - 1

Count = int


def _utc_now_iso() -> str:
    """Return the current UTC time as an ISO-8601 string with `Z` suffix."""
    return datetime.now(tz=UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def _short_host() -> str:
    """Best-effort short hostname (the first DNS label only)."""
    try:
        return socket.gethostname().split(".", 1)[0]
    except OSError:
        return "unknown"


def _user() -> str:
    """Resolve the current username, falling back to common env vars."""
    try:
        return getpass.getuser()
    except (KeyError, OSError):
        return os.environ.get("USER") or os.environ.get("LOGNAME") or "unknown"


def _os_kind() -> str:
    """Return a short OS-family identifier matching the bash helper."""
    sys_name = platform.system()
    if sys_name == "Linux":
        return "linux"
    if sys_name == "Darwin":
        return "darwin"
    if sys_name.endswith("BSD"):
        return "bsd"
    return sys_name.lower() or "unknown"


def _empty_param_dict() -> dict[str, str]:
    """Typed factory used as `field(default_factory=…)` for `Report.params`."""
    return {}


def _count_value(key: str, value: object) -> int:
    """`value` as a count: a whole number from -(2^63 - 1) to 2^63 - 1, as bash writes it.

    A count is an integer in both languages: an `int` (not a `bool`), or text spelling one
    canonically ("0", "42", "-5"). A float, NaN or an infinity, "1.50", "-0", "08", "+1", "1e3"
    and a number past the bound are refused, so the two writers never render one differently.

    Raises:
        ValueError: `value` is not such a count; the message names `key` and `value`.
    """
    number: int | None = None
    if isinstance(value, int) and not isinstance(value, bool):
        number = value
    elif isinstance(value, str) and _CANONICAL_INTEGER.fullmatch(value):
        number = int(value)
    if number is None or abs(number) > MAX_COUNT:
        msg = f"count {key!r}: {value!r} is not a whole number from -(2^63 - 1) to 2^63 - 1"
        raise ValueError(msg)
    return number


def _utf8_text(value: str) -> str:
    r"""`value` with what is not UTF-8 written as `\xHH`, as lib/bash/json.sh writes it.

    A string decoded from bytes with "surrogateescape" (a file name, an argument) holds each
    byte that is not UTF-8 as a lone surrogate, which UTF-8 cannot encode. Each such byte, and
    any other lone surrogate, becomes the four characters of its backslash escape: the report
    stays UTF-8 and the value stays readable.
    """
    try:
        raw = value.encode("utf-8", "surrogateescape")
    except UnicodeEncodeError:
        return value.encode("utf-8", "backslashreplace").decode("utf-8")
    return raw.decode("utf-8", "backslashreplace")


def _utf8_tree(value: object) -> object:
    """`value` with every string in it, keys included, passed through `_utf8_text`."""
    if isinstance(value, str):
        return _utf8_text(value)
    if isinstance(value, dict):
        items = cast("dict[object, object]", value).items()
        return {_utf8_text(str(k)): _utf8_tree(v) for k, v in items}
    if isinstance(value, list):
        return [_utf8_tree(v) for v in cast("list[object]", value)]
    return value


def _empty_count_dict() -> dict[str, Count]:
    """Typed factory used as `field(default_factory=…)` for `Report.counts`."""
    return {}


def _empty_str_list() -> list[str]:
    """Typed factory used as `field(default_factory=…)` for string lists."""
    return []


def _resolve_repo_version() -> str:
    """Find the nearest VERSION file walking up from the import location."""
    if v := os.environ.get("UTILIFEX_VERSION"):
        return v.strip()
    here = Path(__file__).resolve()
    for parent in [here, *here.parents]:
        candidate = parent / "VERSION"
        if candidate.is_file():
            return candidate.read_text(encoding="utf-8").strip()
    return "unknown"


@dataclass
class Report:
    """In-memory accumulator for a JSON-report.

    Constructed via `Report.start(name, category)` and finalized with
    `finalize(status, exit_code)` before `emit(path)`.
    """

    name: str
    category: str = ""
    version: str = field(default_factory=_resolve_repo_version)
    started_at: str = field(default_factory=_utc_now_iso)
    started_epoch: float = field(default_factory=time.time)
    ended_at: str = ""
    duration_seconds: int = 0
    exit_code: int = 0
    status: Status = "running"
    host: str = field(default_factory=_short_host)
    os: str = field(default_factory=_os_kind)
    user: str = field(default_factory=_user)
    log_file: str = ""
    params: dict[str, str] = field(default_factory=_empty_param_dict)
    counts: dict[str, Count] = field(default_factory=_empty_count_dict)
    errors: list[str] = field(default_factory=_empty_str_list)
    warnings: list[str] = field(default_factory=_empty_str_list)

    SCHEMA_VERSION: ClassVar[int] = SCHEMA_VERSION

    @classmethod
    def start(cls, name: str, category: str = "", *, log_file: str = "") -> Report:
        """Begin a new report with the current timestamp captured.

        The newest report started is the run's (`active_report`): the one `utilifex.cli`
        writes as a failure when the run is interrupted or ends in an internal error.
        """
        report = cls(name=name, category=category)
        report.log_file = log_file or os.environ.get("UTILIFEX_LOG_FILE", "")
        _ACTIVE[:] = [report]
        return report

    def set_param(self, key: str, value: object) -> None:
        """Record a CLI / config parameter."""
        self.params[key] = str(value)

    def set_count(self, key: str, value: int | str) -> None:
        """Record a counter, a whole number (`_count_value`).

        Raises:
            ValueError: `value` is not a whole number from -(2^63 - 1) to 2^63 - 1.
        """
        self.counts[key] = _count_value(key, value)

    def add_error(self, message: str) -> None:
        """Record a non-fatal error message."""
        self.errors.append(message)

    def add_warning(self, message: str) -> None:
        """Record a warning message."""
        self.warnings.append(message)

    def finalize(self, status: Status, exit_code: int = 0) -> None:
        """Stamp ended_at + duration + final status."""
        self.status = status
        self.exit_code = exit_code
        self.ended_at = _utc_now_iso()
        self.duration_seconds = max(0, int(time.time() - self.started_epoch))

    def to_dict(self) -> dict[str, object]:
        """Serialize to a plain dict matching the v1 schema."""
        return {
            "schema_version": self.SCHEMA_VERSION,
            "name": self.name,
            "category": self.category,
            "version": self.version,
            "started_at": self.started_at,
            "ended_at": self.ended_at,
            "duration_seconds": self.duration_seconds,
            "exit_code": self.exit_code,
            "status": self.status,
            "host": self.host,
            "os": self.os,
            "user": self.user,
            "log_file": self.log_file,
            "params": dict(self.params),
            "counts": dict(self.counts),
            "errors": list(self.errors),
            "warnings": list(self.warnings),
        }

    def to_json(self, *, indent: int = 2) -> str:
        r"""Render as a JSON string; what is not UTF-8 is written as `\xHH` (`_utf8_text`)."""
        return json.dumps(_utf8_tree(self.to_dict()), indent=indent, ensure_ascii=False)

    def emit(self, path: str | os.PathLike[str]) -> Path:
        """Write the report to `path`, whole or not at all, as `report_emit` does.

        Raises:
            OutputRefusedError: `path` is a directory or a symbolic link, or its directory
                does not exist (`utilifex.files.replace_on_success`).
            OSError: The report could not be written.
        """
        target = Path(path)
        with replace_on_success(target) as handle:
            handle.write(self.to_json())
            handle.write("\n")
        return target


#: The report `Report.start` began last, the run's own; a list so no `global` is needed.
_ACTIVE: list[Report] = []


def active_report() -> Report | None:
    """The report the run began last with `Report.start`, or `None` before it began one."""
    return _ACTIVE[0] if _ACTIVE else None
