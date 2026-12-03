"""Shared pieces for the job tool's tests.

The tests never read a clock. A job under test logs its start, then waits for a file the test
creates, so the test decides the order of events and asserts on that order.
"""

from __future__ import annotations

import fcntl
import os
import subprocess
import sys
import time
from collections.abc import Callable
from dataclasses import dataclass, field
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
JOB = REPO_ROOT / "bin" / "job"
HOLD = Path(__file__).with_name("hold.py")
UNIT_PREFIX = "utilifexjobtest"
_WAIT_STEPS = 400
_WAIT_STEP_SECONDS = 0.05

linux_only = pytest.mark.skipif(sys.platform != "linux", reason="Linux only")


DEFAULT_MEMORY = "256M"


def _with_memory(args: tuple[str, ...], memory: str | None) -> tuple[str, ...]:
    """Add `--memory` after the subcommand, unless it is there or `memory` is None."""
    if memory is None or "--memory" in args or not args:
        return args
    return (args[0], "--memory", memory, *args[1:])


def systemctl(*arguments: str) -> subprocess.CompletedProcess[str]:
    """Run `systemctl --user` with `arguments` and return what it printed."""
    return subprocess.run(  # noqa: S603
        ["systemctl", "--user", *arguments],  # noqa: S607
        check=False,
        capture_output=True,
        text=True,
    )


def scopes(pattern: str) -> list[str]:
    """The units `pattern` matches, in any state."""
    listed = systemctl("list-units", "--no-legend", "--plain", pattern)
    assert listed.returncode == 0, listed.stderr
    return [line.split()[0] for line in listed.stdout.splitlines() if line.strip()]


def cgroup_node(
    directory: Path,
    *,
    limit: str = "max",
    high: str = "max",
    anon: int = 0,
    delegates: bool = False,
) -> Path:
    """Make one cgroup directory with the files the tool reads, as the kernel lays them out."""
    directory.mkdir(parents=True, exist_ok=True)
    files = {
        "memory.max": f"{limit}\n",
        "memory.high": f"{high}\n",
        "memory.stat": f"anon {anon}\nfile 1048576\nkernel 4096\n",
        "cgroup.subtree_control": "cpu memory pids\n" if delegates else "\n",
    }
    for name, text in files.items():
        (directory / name).write_text(text, encoding="utf-8")
    return directory


def refusal_lines(stderr: str) -> list[str]:
    """The lines of a refused measurement, from the one that says the machine is not quiet.

    A notice may come first: where the system enforces no limit, the tool says so before it waits.
    """
    lines = stderr.splitlines()
    starts = [index for index, line in enumerate(lines) if "not quiet:" in line]
    assert starts, stderr
    return lines[starts[0] :]


def wait_until(condition: Callable[[], bool], what: str) -> None:
    """Poll `condition` a bounded number of times; fail naming `what` if it never holds."""
    for _ in range(_WAIT_STEPS):
        if condition():
            return
        time.sleep(_WAIT_STEP_SECONDS)
    pytest.fail(f"never happened: {what}")


@dataclass
class Bench:
    """One test's private state directory, event log, cgroup view and running jobs.

    `cgroup` is the tree the tool reads capped units from (`UTILIFEX_JOB_CGROUP_ROOT`): the
    test's own, so its jobs' admission sees only the units the test makes.
    """

    root: Path
    cgroup: Path
    started: list[subprocess.Popen[str]] = field(default_factory=list[subprocess.Popen[str]])
    tags: list[str] = field(default_factory=list[str])

    @property
    def state(self) -> Path:
        return self.root / "state"

    @property
    def log(self) -> Path:
        return self.root / "events.log"

    def env(self, **extra: str) -> dict[str, str]:
        base = {k: v for k, v in os.environ.items() if not k.startswith("UTILIFEX_JOB")}
        return {
            **base,
            "UTILIFEX_JOB_STATE_DIR": str(self.state),
            "UTILIFEX_JOB_UNIT_PREFIX": UNIT_PREFIX,
            "UTILIFEX_JOB_CGROUP_ROOT": str(self.cgroup),
            # A test's jobs declare a few hundred MiB: the default reserve, a tenth of the
            # machine, would make whether they start depend on what else the machine runs.
            "UTILIFEX_JOB_RESERVE": "1M",
            **extra,
        }

    def run(self, *args: str, **kwargs: object) -> subprocess.CompletedProcess[str]:
        """Run the tool to its end, declaring `memory` unless the arguments do."""
        env = kwargs.pop("env", None) or self.env()
        args = _with_memory(args, kwargs.pop("memory", DEFAULT_MEMORY))  # type: ignore[arg-type]
        return subprocess.run(  # noqa: S603
            [sys.executable, str(JOB), *args],
            check=False,
            capture_output=True,
            text=True,
            env=env,  # type: ignore[arg-type]
            **kwargs,  # type: ignore[arg-type]
        )

    def start(self, *args: str, env: dict[str, str] | None = None) -> subprocess.Popen[str]:
        """Start the tool and return at once."""
        process = subprocess.Popen(  # noqa: S603
            [sys.executable, str(JOB), *_with_memory(args, DEFAULT_MEMORY)],
            stdout=subprocess.PIPE,
            stderr=(self.root / f"stderr-{len(self.started)}.txt").open("w"),
            text=True,
            env=env or self.env(),
        )
        self.started.append(process)
        return process

    def stderr_of(self, process: subprocess.Popen[str]) -> str:
        return (self.root / f"stderr-{self.started.index(process)}.txt").read_text()

    def hold(self, tag: str) -> list[str]:
        """The command of a job that logs `tag`, then waits for `release(tag)`."""
        self.tags.append(tag)
        return [sys.executable, str(HOLD), str(self.log), tag, str(self.root / f"release-{tag}")]

    def release(self, tag: str) -> None:
        (self.root / f"release-{tag}").touch()

    def events(self) -> list[str]:
        return self.log.read_text().splitlines() if self.log.exists() else []

    def has(self, event: str) -> bool:
        return event in self.events()

    def lock_is_free(self, name: str, operation: int = fcntl.LOCK_EX) -> bool:
        """Whether a non-blocking request for the named lock would be granted now."""
        with (self.state / f"{name}.lock").open("a") as handle:
            try:
                fcntl.flock(handle, operation | fcntl.LOCK_NB)
            except BlockingIOError:
                return False
            return True
