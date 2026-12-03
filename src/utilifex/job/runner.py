"""Run a command as one job and stop everything it started.

Two runners, chosen by what the system offers:

- `ScopeRunner` (Linux with a systemd user manager): the job runs in its own scope, a cgroup.
  The declared memory is the scope's `MemoryMax`, enforced by the kernel, and stopping the scope
  kills every process of the job, one that left its session included. The scope is also the
  registry of running jobs.
- `GroupRunner` (elsewhere): the job runs in its own process group, which is signalled to stop
  it. No memory limit is enforced, because the system offers none for a process tree, and a
  process that leaves the group survives.
"""

from __future__ import annotations

import datetime
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import threading
from collections.abc import Sequence
from dataclasses import dataclass, replace
from pathlib import Path
from typing import Final, Protocol

import psutil

from utilifex.job.errors import OOM_KILLED, TOOL_FAILED, JobToolError

INSIDE_VARIABLE: Final = "UTILIFEX_JOB_INSIDE"
PREFIX_VARIABLE: Final = "UTILIFEX_JOB_UNIT_PREFIX"
DEFAULT_PREFIX: Final = "utilifexjob"
_STOP_GRACE_SECONDS: Final = 10
_SAMPLE_SECONDS: Final = 1.0


def unit_prefix() -> str:
    """Return the prefix of the job units' names.

    Raises:
        JobToolError: If `UTILIFEX_JOB_UNIT_PREFIX` is not letters and digits: it is used in a
            pattern.
    """
    prefix = os.environ.get(PREFIX_VARIABLE, DEFAULT_PREFIX)
    if not re.fullmatch(r"[A-Za-z0-9]+", prefix):
        raise JobToolError(f"{PREFIX_VARIABLE} must be letters and digits, not {prefix!r}")
    return prefix


def inside() -> str | None:
    """Return the kind of job this process runs inside, `run` or `measure`, or None.

    The tool marks a job's environment, which its descendants inherit. On Linux the job's cgroup
    is read as well, since a descendant can drop a variable and cannot leave the scope.
    """
    marked = os.environ.get(INSIDE_VARIABLE)
    if marked in ("run", "measure"):
        return marked
    if sys.platform == "linux":
        try:
            with open("/proc/self/cgroup", encoding="utf-8") as handle:
                cgroup = handle.read()
        except OSError as error:
            raise JobToolError(f"cannot read /proc/self/cgroup: {error}") from error
        if re.search(rf"/{unit_prefix()}-[^/]*\.scope(/|$)", cgroup, re.MULTILINE):
            return "run"
    return None


@dataclass(frozen=True)
class Outcome:
    """How a job ended."""

    status: int
    notes: tuple[str, ...] = ()
    peak_bytes: int | None = None
    peak_kind: str | None = None
    events: dict[str, int] | None = None


class Runner(Protocol):
    """Runs one job and stops everything it started."""

    enforces_memory: bool

    def run(self, label: str, command: Sequence[str], memory: int | None, kind: str) -> Outcome:
        """Run `command` to its end, or until this process is signalled."""
        ...

    def listed_jobs(self) -> list[str]:
        """Return the jobs the system lists as running, by name."""
        ...


class _Signalled(Exception):
    def __init__(self, number: int) -> None:
        super().__init__(number)
        self.number = number


def _raise_signalled(number: int, _frame: object) -> None:
    raise _Signalled(number)


def _job_environment(kind: str) -> dict[str, str]:
    return {**os.environ, INSIDE_VARIABLE: kind}


def _wait_with_signals(process: subprocess.Popen[bytes]) -> int:
    """Wait for the job; a TERM, INT or HUP sent to the tool raises `_Signalled`."""
    watched = (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)
    previous = {number: signal.signal(number, _raise_signalled) for number in watched}
    try:
        return process.wait()
    finally:
        for number, handler in previous.items():
            signal.signal(number, handler)


def _status_of(returncode: int) -> int:
    """A shell's status for a wait result: 128 plus the signal for a signalled process."""
    return 128 - returncode if returncode < 0 else returncode


class _TreeSampler:
    """Samples the resident memory of a process and its descendants, keeping the largest sum.

    No kernel figure exists for a process tree outside a cgroup, so this is what Snakemake and
    HTCondor do there. The sum is a lower bound on the true peak: a spike between two samples is
    missed. It counts shared pages once for each process that maps them.
    """

    def __init__(self, pid: int, seconds: float) -> None:
        self._pid = pid
        self._seconds = seconds
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._watch, daemon=True)
        self.peak_bytes = 0

    def _sample(self) -> int:
        try:
            root = psutil.Process(self._pid)
            processes = [root, *root.children(recursive=True)]
        except psutil.Error:
            return 0
        total = 0
        for process in processes:
            try:
                total += process.memory_info().rss
            except psutil.Error:
                continue
        return total

    def _watch(self) -> None:
        while True:
            self.peak_bytes = max(self.peak_bytes, self._sample())
            if self._stop.wait(self._seconds):
                return

    def __enter__(self) -> _TreeSampler:
        self._thread.start()
        return self

    def __exit__(self, *_exc: object) -> None:
        self._stop.set()
        self._thread.join()


class GroupRunner:
    """Runs the job in its own process group. Enforces no memory limit."""

    enforces_memory = False

    def __init__(self, sample_seconds: float = _SAMPLE_SECONDS) -> None:
        """Remember how often to sample the job's memory."""
        self._sample_seconds = sample_seconds

    def run(self, label: str, command: Sequence[str], memory: int | None, kind: str) -> Outcome:
        """Run `command` in a new process group and signal the group when it must stop."""
        del label, memory
        try:
            process = subprocess.Popen(  # noqa: S603 - the job's own argv list, no shell
                list(command), env=_job_environment(kind), process_group=0
            )
        except OSError as error:
            raise JobToolError(f"cannot start {command[0]}: {error}") from error
        with _TreeSampler(process.pid, self._sample_seconds) as sampler:
            try:
                status = _status_of(_wait_with_signals(process))
            except _Signalled as signalled:
                status = 128 + signalled.number
        self._stop(process)
        return Outcome(status, peak_bytes=sampler.peak_bytes or None, peak_kind="sampled")

    @staticmethod
    def _stop(process: subprocess.Popen[bytes]) -> None:
        for number in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.killpg(process.pid, number)
            except (ProcessLookupError, PermissionError):
                # No such group, or none of it that this user may signal: macOS answers "not
                # permitted" for a group holding only exited processes not yet reaped. Either
                # way nothing is left to stop.
                break
            try:
                process.wait(timeout=_STOP_GRACE_SECONDS)
            except subprocess.TimeoutExpired:
                continue
        process.wait()

    def listed_jobs(self) -> list[str]:
        """Return nothing: this system keeps no registry of jobs."""
        return []


class ScopeRunner:
    """Runs the job in a systemd user scope, with the declared memory as its hard limit."""

    enforces_memory = True

    def __init__(self, prefix: str) -> None:
        """Remember the unit prefix."""
        self._prefix = prefix

    def run(self, label: str, command: Sequence[str], memory: int | None, kind: str) -> Outcome:
        """Run `command` in a fresh scope and stop the scope before returning."""
        # Local time on purpose: the unit name is read by the person on this machine.
        stamp = datetime.datetime.now().strftime("%Y%m%dT%H%M%S")  # noqa: DTZ005
        safe = re.sub(r"[^A-Za-z0-9_.]", "_", label)
        unit = f"{self._prefix}-{safe}-{stamp}-{os.getpid()}"
        properties: list[str] = []
        if memory is not None:
            # No swap for the job: a limit that swap can stand in for limits nothing.
            properties = ["-p", f"MemoryMax={memory}", "-p", "MemorySwapMax=0"]
        argv = ["systemd-run", "--user", "--scope", "--quiet", f"--unit={unit}", *properties, "--"]
        with tempfile.TemporaryDirectory(prefix="utilifex-job-") as scratch:
            figures = Path(scratch) / "figures.json"
            # The scope runs the supervisor, which runs the command and reads the cgroup after it.
            supervised = [sys.executable, "-m", "utilifex.job.supervise", str(figures), *command]
            outcome = self._run_scope(unit, [*argv, *supervised], kind)
            return replace(outcome, **self._figures(figures))

    @staticmethod
    def _figures(path: Path) -> dict[str, object]:
        """Return what the supervisor measured, or nothing if it could not write it."""
        try:
            read = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return {}
        peak = read.get("peak_bytes")
        return {
            "peak_bytes": peak,
            "peak_kind": "kernel" if peak is not None else None,
            "events": read.get("events"),
        }

    def _run_scope(self, unit: str, argv: Sequence[str], kind: str) -> Outcome:
        try:
            process = subprocess.Popen(list(argv), env=_job_environment(kind))  # noqa: S603 - argv list, no shell
        except OSError as error:
            raise JobToolError(f"cannot start systemd-run: {error}") from error
        signalled: int | None = None
        try:
            status = _status_of(_wait_with_signals(process))
        except _Signalled as caught:
            signalled = caught.number
            status = 128 + caught.number
        notes: list[str] = []
        stopped, result = self._stop(unit, notes)
        process.wait()
        if signalled is not None:
            return Outcome(status, tuple(notes))
        if result == "oom-kill":
            notes.append(f"{unit}.scope was killed at its memory limit (job status {status})")
            return Outcome(OOM_KILLED, tuple(notes))
        if not stopped and status == 0:
            return Outcome(TOOL_FAILED, tuple(notes))
        return Outcome(status, tuple(notes))

    @staticmethod
    def _systemctl(*arguments: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(  # noqa: S603 - a fixed argv list, no shell
            ["systemctl", "--user", *arguments],  # noqa: S607 - systemctl as PATH finds it
            check=False,
            capture_output=True,
            text=True,
        )

    def _stop(self, unit: str, notes: list[str]) -> tuple[bool, str]:
        """Stop the scope. Returns whether it is gone, and its `Result`.

        A scope whose processes have all exited unloads by itself, so "not loaded" from `stop` is
        the normal race. The state is read as a value: `is-active` exits 1 for an unreachable
        bus too, which would read as "stopped".
        """
        scope = f"{unit}.scope"
        stop = self._systemctl("stop", scope)
        shown = self._systemctl("show", "-p", "ActiveState", "-p", "Result", scope)
        if shown.returncode != 0:
            notes.append(f"cannot read the state of {scope}: {shown.stderr.strip()}")
            return False, ""
        values = dict(line.split("=", 1) for line in shown.stdout.splitlines() if "=" in line)
        state, result = values.get("ActiveState", ""), values.get("Result", "")
        if state == "inactive":
            return True, result
        if state == "failed":
            reset = self._systemctl("reset-failed", scope)
            if reset.returncode != 0:
                notes.append(f"{scope} ended failed ({result}) and stays listed")
                return False, result
            return True, result
        notes.append(f"{scope} is {state or 'unknown'} after stop: {stop.stderr.strip()}")
        return False, result

    def listed_jobs(self) -> list[str]:
        """Return every scope with the job prefix, in any state.

        Raises:
            JobToolError: If the scopes cannot be listed.
        """
        listed = self._systemctl("list-units", "--no-legend", "--plain", f"{self._prefix}-*.scope")
        if listed.returncode != 0:
            raise JobToolError(f"cannot list the job scopes: {listed.stderr.strip()}")
        return [line.split()[0] for line in listed.stdout.splitlines() if line.strip()]


def select_runner() -> Runner:
    """Return the runner for this system.

    On Linux the job must run in a scope: a job on a shared Linux machine never runs without its
    limit, so a missing user manager is the caller's error to fix, not a reason to run bare.
    """
    # Read on every system, so a bad setting is refused wherever it is first tried.
    prefix = unit_prefix()
    if sys.platform == "linux":
        return ScopeRunner(prefix)
    return GroupRunner()
