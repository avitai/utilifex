"""OS detection, command discovery, and small portability helpers.

Mirrors `lib/bash/portable.sh`. Use `Path` for everything filesystem-y
(Rule 13).
"""

from __future__ import annotations

import platform
import re
import shutil
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path
from typing import Final, Literal

OsKind = Literal["linux", "darwin", "bsd", "windows", "unknown"]


def have(command: str) -> bool:
    """Return True if `command` is present on `$PATH`."""
    return shutil.which(command) is not None


def require(command: str, hint: str = "") -> Path:
    """Resolve `command` on `$PATH` or raise `FileNotFoundError`."""
    located = shutil.which(command)
    if located is not None:
        return Path(located)
    detail = f": {hint}" if hint else ""
    raise FileNotFoundError(f"required command {command!r} not found{detail}")


def now_iso() -> str:
    """UTC ISO-8601 timestamp with `Z` suffix (parity with `now_iso` in bash)."""
    return datetime.now(tz=UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def now_epoch() -> int:
    """Seconds since the Unix epoch."""
    return int(datetime.now(tz=UTC).timestamp())


def os_kind() -> OsKind:
    """Return a short OS-family identifier matching the bash helper."""
    name = platform.system()
    if name == "Linux":
        return "linux"
    if name == "Darwin":
        return "darwin"
    if name == "Windows":
        return "windows"
    if name.endswith("BSD"):
        return "bsd"
    return "unknown"


def is_local(path: str | Path) -> bool:
    """Whether `path` is local as rsync and rclone read it, as `is_local` in lib/bash/portable.sh.

    rsync(1), GENERAL: the remote-shell transport "is used whenever the source or destination
    path contains a single colon (:) separator after a host specification"; rclone(1), "Syntax
    of remote paths" and "Valid remote names": a remote name holds no "/". So a "/" before the
    first colon makes `path` local (`./a:b`, `/abs/a:b`), and a colon with no "/" before it
    makes it remote (`host:x`, `user@host:x`, `remote:x`).
    """
    text = str(path)
    head, colon, _ = text.partition(":")
    return not colon or "/" in head


def either_is_remote(a: str | Path, b: str | Path) -> bool:
    """True when at least one argument is remote (`is_local`)."""
    return not (is_local(a) and is_local(b))


#: The rule a host is held to, as `_UTILIFEX_HOST_NAME` and `_UTILIFEX_HOST_V6` in
#: lib/bash/targets.sh and `parse_host_port` there.
_HOST_NAME: Final = re.compile(r"[A-Za-z0-9._-]+")
_HOST_V6: Final = re.compile(r"[A-Fa-f0-9:.]+(%[A-Za-z0-9._-]+)?")
#: A name that may be an rclone remote: the host rule, with spaces allowed inside it
#: (`_UTILIFEX_REMOTE_NAME` in lib/bash/targets.sh).
_REMOTE_NAME: Final = re.compile(r"[A-Za-z0-9._-]+( +[A-Za-z0-9._-]+)*")
_BRACKETED: Final = re.compile(r"([^@\[]*@)?\[([^\]]*)\]")


@dataclass(frozen=True, slots=True)
class _UserHost:
    """The user and host of `[user@]host[:rest]` or `[user@][v6addr][:rest]`."""

    user: str | None
    host: str
    v6: bool


def _user_host(head: str) -> _UserHost:
    """Split `head` as `_targets_user_host` in lib/bash/targets.sh does."""
    match = _BRACKETED.match(head)
    if match:
        user = match.group(1)
        return _UserHost(user[:-1] if user else None, match.group(2), True)
    head = head.split(":", 1)[0]
    if "@" in head:
        user, _, host = head.rpartition("@")
        return _UserHost(user, host, False)
    return _UserHost(None, head, False)


def _name_refusal(
    what: str, name: str, spec: str, *, v6: bool = False, rclone: bool = False
) -> str | None:
    """Why `name`, the `what` of `spec`, may not be handed on; None when it may.

    `rclone` marks a name that may be an rclone remote, which may hold a space inside it.
    """
    if not name:
        return f"the remote path {spec} names no {what}"
    if name.startswith("-"):
        return (
            f'the {what} "{name}" in {spec} begins with "-", which ssh and the tools that call it'
            " read as an option"
        )
    allowed = _HOST_V6 if v6 else _REMOTE_NAME if rclone else _HOST_NAME
    if not allowed.fullmatch(name):
        also = ", or a space other than inside it" if rclone else ""
        return (
            f'the {what} "{name}" in {spec} holds a character other than letters, digits, ".",'
            f' "-" and "_"{also}'
        )
    return None


def remote_refusal(spec: str, shown: str | None = None) -> str | None:
    """Why a remote `spec` may not be handed to ssh, rsync, rclone, restic or borg; None if it may.

    As `remote_refusal` in lib/bash/targets.sh, with the same words: the host, user or remote
    name of `[user@]host:path`, `[user@][v6]:path`, `host::module`, an `ssh://`, `sftp://` or
    `rsync://` URL, restic's `sftp:[user@]host:path` and `rclone:REMOTE:path`, and rclone's
    `remote:path`, `remote,option=value:path` and `:backend:path` is refused when it is empty,
    begins with "-" (rsync hands the host to ssh as its first argument, where ssh reads it as an
    option) or holds a character `parse_host_port` refuses, except a space inside a name that
    may be an rclone remote (`remote:path`, `remote,option=value:path`: no user, no brackets),
    which rclone allows ("Valid remote names": "May not start with - or space", "May not end
    with space"). A local `spec` is never refused.
    """
    shown = spec if shown is None else shown
    if is_local(spec):
        return None
    rclone = False
    if spec.startswith(("ssh://", "sftp://", "rsync://")):
        parts = _user_host(spec.split("://", 1)[1].split("/", 1)[0])
    elif spec.startswith("sftp:"):
        parts = _user_host(spec.removeprefix("sftp:"))
    elif spec.startswith("rclone:"):
        return remote_refusal(spec.removeprefix("rclone:"), shown)
    elif spec.startswith(":"):
        name = spec[1:].split(":", 1)[0].split(",", 1)[0]
        return _name_refusal("backend name", name, shown)
    else:
        head = spec.split(":", 1)[0]
        if spec.startswith("[") or re.match(r"[^:]*@\[", spec):
            head = spec
        if "@" not in head and not head.startswith("["):
            head = head.split(",", 1)[0]
        parts = _user_host(head)
        rclone = parts.user is None and not parts.v6
    if parts.user is not None and (refused := _name_refusal("user", parts.user, shown)):
        return refused
    return _name_refusal("host or remote name", parts.host, shown, v6=parts.v6, rclone=rclone)


def script_dir(start: Path | None = None) -> Path:
    """Walk up from `start` (or the caller's cwd) and return the repo root.

    A directory is recognized as the repo root if it contains BOTH `lib/bash`
    and `src/utilifex`: a marker specific enough to avoid matching system
    paths like `/lib`. Raises `FileNotFoundError` if no such directory is
    found on the way up.
    """
    here = (start or Path.cwd()).resolve()
    for parent in [here, *here.parents]:
        if (parent / "lib" / "bash").is_dir() and (parent / "src" / "utilifex").is_dir():
            return parent
    raise FileNotFoundError(f"could not locate repo root above {here}")
