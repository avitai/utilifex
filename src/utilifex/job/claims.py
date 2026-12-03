"""What running work held to a memory limit may still take: on Linux, read from the cgroup tree.

Admission (`utilifex.job.admission`) adds, for each piece of running work held to a limit, what
that work may still grow into. On Linux the work is every unit of the user's systemd manager
that has a memory limit, whoever started it: a job of this tool, a service a job started for
itself with `systemd-run --user -p MemoryMax=...`, or a unit of any other tool. `capped_units`
reads them from the cgroup filesystem. Elsewhere no such tree exists, and the jobs this tool
started are the only running work admission knows of.

How a cgroup is read, from the kernel's cgroup v2 documentation
(Documentation/admin-guide/cgroup-v2.rst) and systemd's own reading of the same files:

- Its limit is the lower of `memory.max` ("Memory usage hard limit") and `memory.high`
  ("Memory usage throttle limit. If a cgroup's usage goes over the high boundary, the processes
  of the cgroup are throttled and put under heavy reclaim pressure"). systemd reads a unit's
  room the same way: `unit_get_memory_available` in src/core/cgroup.c considers "both
  MemoryHigh and MemoryMax, and also any slice the unit might be nested below". A cgroup whose
  two files both say `max` has no limit and is not counted: nothing bounds it, and what it
  holds is already out of the memory the system reports as available.
- What it may still take is its limit less its `anon` in `memory.stat`, the anonymous memory it
  holds now. Its page cache is not subtracted: the system counts reclaimable cache as
  available, and the cgroup may displace it with anonymous memory. Swap does not change the sum:
  `memory.swap.max` bounds swap, not memory, so a cgroup that swaps still holds at most its
  limit in memory.
- `memory.stat` is hierarchical: a cgroup's `anon` holds its descendants' (the kernel prints
  `memcg_page_state`, the "Aggregated (CPU and subtree) state", mm/memcontrol.c). The limit of a
  subtree is the lowest along its path, so a capped cgroup nested in another is counted once,
  inside its outermost capped ancestor, which may still take the less of its own limit less its
  `anon` and the sum of what its children may still take. That sum is a bound only when every
  child is capped: a child without a limit may grow to the ancestor's.
- A cgroup's children have memory files only when `memory` is in its `cgroup.subtree_control`.
  Such a cgroup holds no processes of its own ("only domain cgroups which don't contain any
  processes can have domain controllers enabled in their cgroup.subtree_control files", No
  Internal Process Constraint), so what it may take is what its children may take.
- A cgroup removed while it is read is skipped: the kernel answers `ENOENT` for a file that is
  gone and `ENODEV` for one removed while open (fs/kernfs/file.c). systemd-cgtop skips a
  cgroup that answers `ENOENT` (src/cgtop/cgtop.c), and systemd-oomd one that answers either
  (src/oom/oomd-util.c).

No maintained library was found that walks the user manager's units with their limits:
`psutil` reads no cgroup files, `python-systemd` covers the journal, daemon notification and
logins, and `pystemd` and `dasbus` would ask systemd over D-Bus for each unit's properties,
which needs a library compiled against libsystemd, or the bus, for what the files under
`/sys/fs/cgroup` give directly. systemd-cgtop and systemd-oomd read those files the same way.
"""

from __future__ import annotations

import errno
import os
import re
from collections.abc import Iterable
from dataclasses import dataclass
from pathlib import Path
from typing import Final

from utilifex.job.errors import JobToolError

CGROUP_MOUNT: Final = Path("/sys/fs/cgroup")
CGROUP_ROOT_VARIABLE: Final = "UTILIFEX_JOB_CGROUP_ROOT"
_GONE: Final = frozenset({errno.ENOENT, errno.ENODEV})
_BYTES: Final = re.compile(r"\d+")


@dataclass(frozen=True, slots=True, kw_only=True)
class Claim:
    """Running work held to a memory limit, and what it may still take.

    Attributes:
        name: The unit's name, or the label of a job whose unit is not read.
        cap: The limit the work is held to, in bytes.
        anon: The anonymous memory the work holds now; for a job whose unit is not read, what
            `utilifex.job.admission.resident_bytes` reads for it.
        unclaimed: What the work may still take: at most `cap - anon`, less where every part of
            it has a lower limit of its own.
        jobs: The tool processes whose job scopes this unit is or contains.
    """

    name: str
    cap: int
    anon: int
    unclaimed: int
    jobs: frozenset[int] = frozenset()


class _GoneError(Exception):
    """The cgroup was removed while it was read."""


def user_manager_cgroup() -> Path:
    """Return the cgroup whose capped units admission counts: the user's systemd manager's.

    `UTILIFEX_JOB_CGROUP_ROOT` names another directory: the manager's cgroup on a machine that
    mounts the cgroup filesystem elsewhere, or a tree a test lays out so that only the units it
    makes are seen. Otherwise the path is the one user@.service(5) gives: "Both user@UID.service
    and the scope units are collected under the user-UID.slice", and "Individual user-UID.slice
    slices are collected under user.slice".

    Raises:
        JobToolError: If `UTILIFEX_JOB_CGROUP_ROOT` is set and is not a directory: a root that
            is not there would read as a machine with no capped units.
    """
    stated = os.environ.get(CGROUP_ROOT_VARIABLE)
    if stated:
        root = Path(stated)
        if not root.is_dir():
            raise JobToolError(f"{CGROUP_ROOT_VARIABLE} is not a directory: {stated}")
        return root
    uid = os.getuid()
    return CGROUP_MOUNT / "user.slice" / f"user-{uid}.slice" / f"user@{uid}.service"


def _text(path: Path) -> str:
    """Return the contents of a cgroup file.

    Raises:
        _GoneError: If the cgroup is gone.
        JobToolError: If the file cannot be read for another reason.
    """
    try:
        return path.read_text(encoding="utf-8")
    except OSError as error:
        if error.errno in _GONE:
            raise _GoneError from error
        raise JobToolError(f"cannot read {path}: {error.strerror or error}") from error


def _bytes(path: Path, text: str) -> int:
    if not _BYTES.fullmatch(text):
        raise JobToolError(f"cannot parse {path}: {text!r} is not a number of bytes")
    return int(text)


def _limit(directory: Path) -> int | None:
    """Return the lower of the cgroup's `memory.max` and `memory.high`, or None for neither."""
    limits: list[int] = []
    for name in ("memory.max", "memory.high"):
        path = directory / name
        text = _text(path).strip()
        if text != "max":
            limits.append(_bytes(path, text))
    return min(limits, default=None)


def _anon(directory: Path) -> int:
    path = directory / "memory.stat"
    for line in _text(path).splitlines():
        key, _, value = line.partition(" ")
        if key == "anon":
            return _bytes(path, value.strip())
    raise JobToolError(f"cannot parse {path}: it has no anon line")


def _children(directory: Path) -> list[Path]:
    """Return the cgroup's children when it hands them the memory controller, else none."""
    if "memory" not in _text(directory / "cgroup.subtree_control").split():
        return []
    try:
        return sorted(child for child in directory.iterdir() if child.is_dir())
    except OSError as error:
        if error.errno in _GONE:
            raise _GoneError from error
        raise JobToolError(f"cannot list {directory}: {error.strerror or error}") from error


@dataclass(frozen=True, slots=True)
class _Subtree:
    """What a cgroup and its descendants may still take.

    Attributes:
        claims: The outermost capped cgroups in the subtree, each counted once.
        bound: What the whole subtree may still take, or None where part of it has no limit.
        jobs: The tool processes whose job scopes are in the subtree.
    """

    claims: list[Claim]
    bound: int | None
    jobs: frozenset[int]


def _job_of(name: str, prefix: str) -> frozenset[int]:
    """The tool process whose job scope `name` is: the runner ends its scope's name with it."""
    match = re.fullmatch(rf"{re.escape(prefix)}-.+-(\d+)\.scope", name)
    return frozenset({int(match.group(1))}) if match else frozenset()


def _sum_bounds(subtrees: Iterable[_Subtree]) -> int | None:
    total = 0
    for subtree in subtrees:
        if subtree.bound is None:
            return None
        total += subtree.bound
    return total


def _subtree(directory: Path, prefix: str) -> _Subtree | None:
    """Read the cgroup at `directory` and its descendants; None if it is gone."""
    try:
        limit = _limit(directory)
        anon = _anon(directory) if limit is not None else 0
        children = _children(directory)
    except _GoneError:
        return None
    read = [found for child in children if (found := _subtree(child, prefix)) is not None]
    jobs = _job_of(directory.name, prefix).union(*(found.jobs for found in read))
    # A cgroup that hands its children the memory controller holds no processes of its own.
    inner = _sum_bounds(read) if children else None
    if limit is None:
        return _Subtree([claim for found in read for claim in found.claims], inner, jobs)
    own = max(0, limit - anon)
    unclaimed = own if inner is None else min(own, inner)
    claim = Claim(name=directory.name, cap=limit, anon=anon, unclaimed=unclaimed, jobs=jobs)
    return _Subtree([claim], unclaimed, jobs)


def capped_units(root: Path, prefix: str) -> list[Claim]:
    """Return every capped cgroup under `root`, the outermost of each nested set once.

    Args:
        root: The cgroup of the user's manager (`user_manager_cgroup()`); its own limits, and
            those of the cgroups above it, bound all of the user's work and are not read.
        prefix: The prefix of the job units' names, by which a job's scope is matched to the
            tool process that runs it.

    Returns:
        One claim per outermost capped cgroup, in path order; none when `root` is gone.

    Raises:
        JobToolError: If a cgroup file cannot be read or parsed.
    """
    try:
        children = _children(root)
    except _GoneError:
        return []
    return [
        claim
        for child in children
        if (found := _subtree(child, prefix)) is not None
        for claim in found.claims
    ]
