"""Which commands each script needs, which a developer's machine needs, and what is installed.

The commands a script needs are read from its own header (`Deps-Required`, `Deps-Optional`), so
there is no second list to keep in step. What a developer's machine needs to run the tests is
the one list `DEVELOPMENT_PREREQUISITES` below: `make setup-check` (`bin/check-deps --setup`)
checks all of it, a test run checks what its tests drive before the first one runs
(tests/prerequisites.py for pytest, tests/setup_suite.bash for bats), CI's install steps name
its packages, and the contributing guide points at it.
"""

from __future__ import annotations

import platform as _platform
import re
import shutil
import subprocess
from collections.abc import Iterable, Iterator
from dataclasses import dataclass, field
from pathlib import Path
from typing import Final

from utilifex.headers import scripts
from utilifex.portable import have, script_dir


@dataclass(frozen=True, slots=True)
class DepEntry:
    """One command a script names in its header."""

    script: str
    dep: str
    requirement: str


@dataclass(frozen=True, slots=True)
class DepStatus:
    """A command, and whether it is on PATH."""

    entry: DepEntry
    installed: bool


def entries(root: Path | None = None) -> list[DepEntry]:
    """Return the commands every script under `root` names; the repository by default."""
    found: list[DepEntry] = []
    for script in scripts(root or script_dir()):
        name = f"{script.category}/{script.path.name}"
        found.extend(DepEntry(name, dep, "required") for dep in script.deps_required)
        found.extend(DepEntry(name, dep, "optional") for dep in script.deps_optional)
    return found


def check_deps(
    rows: Iterable[DepEntry], *, script_filter: str | None = None
) -> Iterator[DepStatus]:
    """Yield each command with whether it is installed, for one script or for all."""
    for entry in rows:
        if script_filter is None or entry.script == script_filter:
            yield DepStatus(entry, have(entry.dep))


def missing_required(
    rows: Iterable[DepEntry], *, script_filter: str | None = None
) -> list[DepEntry]:
    """Return the required commands that are not installed."""
    return [
        status.entry
        for status in check_deps(rows, script_filter=script_filter)
        if status.entry.requirement == "required" and not status.installed
    ]


#: The platforms whose package manager CI already uses: apt on Debian and Ubuntu, Homebrew on
#: macOS, apk on Alpine; "linux" is any other Linux, told the Debian package's name.
PLATFORMS: Final = ("debian", "macos", "alpine", "linux")
_EVERYWHERE: Final = frozenset(PLATFORMS)
# The tools CI installs for the whole suite on Ubuntu only: the tests that drive them run there.
_LINUX_SUITE: Final = frozenset({"debian", "linux"})
# The tools CI installs for the whole suite on both Ubuntu and macOS.
_SUITE: Final = frozenset({"debian", "linux", "macos"})

#: The test suites, each with its own runner and its own CI jobs: "pytest" (the shared gates'
#: test job and test-python-tools in .github/workflows/ci.yml) and "bats" (test-bash).
SUITES: Final = ("pytest", "bats")
_PYTEST: Final = frozenset({"pytest"})
_BATS: Final = frozenset({"bats"})
_BOTH: Final = frozenset(SUITES)


@dataclass(frozen=True, slots=True, kw_only=True)
class Prerequisite:
    """A tool the development workflow needs, and how each platform installs it.

    Attributes:
        name: What the report calls it.
        commands: The commands that provide it; any one on PATH will do.
        why: What needs it.
        apt: The Debian and Ubuntu package, or None.
        brew: The Homebrew formula, or None.
        apk: The Alpine package, or None.
        other: How to get it where no package is named (an installer), or None.
        needed_on: The platforms that need it: where CI installs it for the tests.
        suites: The test suites (`SUITES`) whose tests drive it, so the CI jobs of each install
            it; empty for a tool of the workflow itself (make, uv), which no test drives.
        minimum: The oldest version that will do, or None for any.
        probe: The command line that prints the version, or, without a minimum, succeeds only
            where the tool is the right one; None to look on PATH only.
    """

    name: str
    commands: tuple[str, ...]
    why: str
    apt: str | None = None
    brew: str | None = None
    apk: str | None = None
    other: str | None = None
    needed_on: frozenset[str] = field(default=_EVERYWHERE)
    suites: frozenset[str] = field(default=frozenset[str]())
    minimum: tuple[int, ...] | None = None
    probe: tuple[str, ...] | None = None


#: The one list of development prerequisites: what the tests need that the Python lock does not
#: provide (`uv sync --locked --extra dev` provides the rest). The install steps and the
#: `apt-packages` and `brew-packages` of `.github/workflows/ci.yml` name exactly the packages this
#: list gives each suite on each platform, which tests/lib/test_deps.py holds them to.
DEVELOPMENT_PREREQUISITES: Final[tuple[Prerequisite, ...]] = (
    Prerequisite(
        name="bash",
        commands=("bash",),
        why="lib/bash refuses a bash older than 4.3 (docs/dependencies.md)",
        apt="bash",
        brew="bash",
        apk="bash",
        minimum=(4, 3),
        probe=("bash", "-c", 'printf "%s.%s" "${BASH_VERSINFO[0]}" "${BASH_VERSINFO[1]}"'),
        suites=_BOTH,
    ),
    Prerequisite(
        name="bats",
        commands=("bats",),
        why="runs the shell tests; BATS_TEST_TIMEOUT, which ends a hung test, came in 1.8.0",
        apt="bats",
        brew="bats-core",
        apk="bats",
        minimum=(1, 8, 0),
        probe=("bats", "--version"),
        suites=_BATS,
    ),
    Prerequisite(
        name="ps or pkill",
        commands=("ps", "pkill"),
        why="bats needs one of them to end a test that outlives BATS_TEST_TIMEOUT",
        apt="procps",
        apk="procps",
        other="macOS ships ps",
        suites=_BATS,
    ),
    Prerequisite(
        name="jq",
        commands=("jq",),
        why="the tests read JSON reports with it",
        apt="jq",
        brew="jq",
        apk="jq",
        suites=_BATS,
    ),
    Prerequisite(
        name="git",
        commands=("git",),
        why="the git scripts' tests, and the tests that list the tracked files",
        apt="git",
        brew="git",
        apk="git",
        suites=_BOTH,
    ),
    Prerequisite(
        name="make",
        commands=("make",),
        why="runs the targets in the Makefile",
        apt="make",
        apk="make",
        other="xcode-select --install",
    ),
    Prerequisite(
        name="uv",
        commands=("uv",),
        why="builds the Python environment from the lock",
        brew="uv",
        other="curl -LsSf https://astral.sh/uv/install.sh | sh",
    ),
    Prerequisite(
        name="GNU coreutils and findutils",
        commands=("find",),
        why="BusyBox's find and sort lack options lib/bash uses",
        apk="coreutils findutils",
        needed_on=frozenset({"alpine"}),
        probe=("find", "--version"),
        suites=_BATS,
    ),
    # A tool below is a prerequisite only where a test runs the real one, because a stand-in
    # cannot show what the test is about. gdb, openssl, ninja, GNU parallel and hyperfine are
    # not: every test of theirs drives a stand-in (checked by running those test files with each
    # tool shadowed by a command that exits 97 and records its call: none was called).
    Prerequisite(
        name="strace",
        commands=("strace",),
        why="strace-summary.sh's real run on ls: the table `strace -c` prints, which the other "
        "tests give a stand-in, is read from the real tool once",
        apt="strace",
        needed_on=_LINUX_SUITE,
        suites=_BATS,
    ),
    Prerequisite(
        name="rclone",
        commands=("rclone",),
        why="ultra-copy.sh's tests copy real files with it: how rclone writes through a link at "
        "the destination is measured, not assumed",
        apt="rclone",
        brew="rclone",
        needed_on=_SUITE,
        suites=_BATS,
    ),
    Prerequisite(
        name="restic",
        commands=("restic",),
        why="restore-drill.py's tests",
        apt="restic",
        brew="restic",
        needed_on=_SUITE,
        suites=_PYTEST,
    ),
    Prerequisite(
        name="rsync",
        commands=("rsync",),
        why="rsync-resumable.sh's tests copy real files with it, and it needs 3.1; macOS ships an "
        "older one",
        apt="rsync",
        brew="rsync",
        needed_on=_SUITE,
        minimum=(3, 1),
        probe=("rsync", "--version"),
        suites=_BATS,
    ),
)

_INSTALL: Final = {
    "debian": ("apt", "sudo apt-get install -y"),
    "linux": ("apt", "sudo apt-get install -y"),
    "macos": ("brew", "brew install"),
    "alpine": ("apk", "apk add"),
}


@dataclass(frozen=True, slots=True)
class SetupStatus:
    """A prerequisite on this machine: whether it will do, and what was found."""

    prerequisite: Prerequisite
    ok: bool
    found: str


def detect_platform() -> str:
    """Return the platform this runs on, one of `PLATFORMS`."""
    if _platform.system() == "Darwin":
        return "macos"
    if Path("/etc/alpine-release").exists():
        return "alpine"
    if Path("/etc/debian_version").exists():
        return "debian"
    return "linux"


def install_command(prerequisite: Prerequisite, platform: str) -> str:
    """How `platform` installs `prerequisite`: its package manager's command, else `other`."""
    attribute, command = _INSTALL[platform]
    package: str | None = getattr(prerequisite, attribute)
    if package is not None:
        return f"{command} {package}"
    return prerequisite.other or f"install {prerequisite.name} with the system's package manager"


def _version(text: str) -> tuple[int, ...] | None:
    match = re.search(r"(\d+)\.(\d+)(?:\.(\d+))?", text)
    if match is None:
        return None
    return tuple(int(part) for part in match.groups() if part is not None)


def _shown(version: tuple[int, ...]) -> str:
    return ".".join(str(part) for part in version)


def _probe(prerequisite: Prerequisite, probe: tuple[str, ...]) -> SetupStatus:
    """Run `probe` and judge what it printed against the prerequisite's minimum."""
    try:
        done = subprocess.run(  # noqa: S603 - a fixed argv from the list above
            list(probe), capture_output=True, text=True, check=False, timeout=30
        )
    except (OSError, subprocess.TimeoutExpired) as e:
        return SetupStatus(prerequisite, False, f"could not run {probe[0]}: {e}")
    if prerequisite.minimum is None:
        return SetupStatus(prerequisite, done.returncode == 0, f"`{' '.join(probe)}` failed")
    version = _version(done.stdout + done.stderr)
    if version is None:
        return SetupStatus(prerequisite, False, "could not read its version")
    return SetupStatus(prerequisite, version >= prerequisite.minimum, _shown(version))


def check_prerequisite(prerequisite: Prerequisite) -> SetupStatus:
    """Whether `prerequisite` is on PATH and, where it has a probe, the right one."""
    if not any(shutil.which(command) for command in prerequisite.commands):
        return SetupStatus(prerequisite, False, "not found")
    if prerequisite.probe is None:
        return SetupStatus(prerequisite, True, "")
    return _probe(prerequisite, prerequisite.probe)


def setup_check(platform: str, suite: str | None = None) -> list[SetupStatus]:
    """Every prerequisite `platform` needs, or those of them `suite`'s tests drive, checked here."""
    return [
        check_prerequisite(prerequisite)
        for prerequisite in DEVELOPMENT_PREREQUISITES
        if platform in prerequisite.needed_on and (suite is None or suite in prerequisite.suites)
    ]


def prerequisites_for(names: Iterable[str], suite: str) -> list[Prerequisite]:
    """The prerequisites named, in the list's order, each one that `suite`'s tests drive.

    Raises:
        ValueError: A name is not that of a prerequisite `suite`'s tests drive; the message
            names each such name, so a misspelt one does not check nothing.
    """
    wanted = list(dict.fromkeys(names))
    known = {p.name for p in DEVELOPMENT_PREREQUISITES if suite in p.suites}
    unknown = [name for name in wanted if name not in known]
    if unknown:
        listed = ", ".join(repr(name) for name in unknown)
        msg = f"no prerequisite the {suite} tests drive (src/utilifex/deps.py) is named {listed}"
        raise ValueError(msg)
    return [p for p in DEVELOPMENT_PREREQUISITES if p.name in wanted]


def missing(prerequisites: Iterable[Prerequisite], platform: str) -> list[SetupStatus]:
    """Those of `prerequisites` that `platform` needs and this machine lacks, as `setup_check`."""
    statuses = (check_prerequisite(p) for p in prerequisites if platform in p.needed_on)
    return [status for status in statuses if not status.ok]


#: The last line of a report that names a missing prerequisite.
REMEDY: Final = (
    "Install each one missing with the command shown; `make setup-check` checks them all again."
)


def describe(status: SetupStatus) -> str:
    """One report line: `ok  NAME VERSION (FLOOR)` or `MISSING  NAME: what was wrong`."""
    prerequisite = status.prerequisite
    floor = f"{_shown(prerequisite.minimum)} or later" if prerequisite.minimum else ""
    if status.ok:
        shown = " ".join(part for part in (prerequisite.name, status.found) if part)
        return f"ok       {shown}{f' ({floor})' if floor else ''}"
    if status.found and status.found[0].isdigit():
        return f"MISSING  {prerequisite.name}: found {status.found}, needs {floor}"
    return f"MISSING  {prerequisite.name}: {status.found}"


def report(status: SetupStatus, platform: str) -> list[str]:
    """`describe`'s line and, for one missing, what needs it and how `platform` installs it."""
    if status.ok:
        return [describe(status)]
    return [
        describe(status),
        f"         needed for: {status.prerequisite.why}",
        f"         install: {install_command(status.prerequisite, platform)}",
    ]
