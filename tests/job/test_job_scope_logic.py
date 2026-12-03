"""The scope runner's own logic, with stand-ins for systemd's two commands.

What the kernel and systemd do is tested where they exist (`linux_only` tests). What the runner
does with their answers is tested here, on every system.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

from utilifex.job.errors import JobToolError
from utilifex.job.runner import ScopeRunner
from utilifex.job.supervise import measured, own_cgroup

SYSTEMD_RUN = """#!/bin/sh
# Stand-in: note the arguments, then run what follows `--`.
echo "$@" >> "$STUB_LOG"
while [ "$1" != "--" ]; do shift; done
shift
exec "$@"
"""

SYSTEMCTL = """#!/bin/sh
# Stand-in: note the arguments and answer as $STUB_SCOPE says.
echo "systemctl $*" >> "$STUB_LOG"
case "$2" in
  show) [ "$STUB_SCOPE" = unreadable ] && { echo "bus gone" >&2; exit 1; }
        set -- $STUB_SCOPE; echo "ActiveState=$1"; echo "Result=$2" ;;
  reset-failed) [ "$STUB_RESET" = refused ] && exit 1 ;;
  list-units) [ "$STUB_UNITS" = unlistable ] && { echo "no bus" >&2; exit 1; }
              printf '%s' "$STUB_UNITS" ;;
esac
exit 0
"""


@pytest.fixture
def stubs(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    """Put the stand-ins first on PATH; returns the file they note their arguments in."""
    directory = tmp_path / "stubs"
    directory.mkdir()
    for name, text in (("systemd-run", SYSTEMD_RUN), ("systemctl", SYSTEMCTL)):
        (directory / name).write_text(text)
        (directory / name).chmod(0o755)
    log = tmp_path / "stub.log"
    log.touch()
    monkeypatch.setenv("PATH", f"{directory}{os.pathsep}{os.environ['PATH']}")
    monkeypatch.setenv("STUB_LOG", str(log))
    monkeypatch.setenv("STUB_SCOPE", "inactive success")
    monkeypatch.setenv("STUB_UNITS", "")
    return log


def test_the_scope_is_named_limited_and_stopped(stubs: Path) -> None:
    outcome = ScopeRunner("pre").run("my repo", ["sh", "-c", "exit 6"], 2**30, "run")

    started, *rest = stubs.read_text().splitlines()
    assert outcome.status == 6
    assert "--user --scope" in started
    assert "--unit=pre-my_repo-" in started
    assert f"-p MemoryMax={2**30} -p MemorySwapMax=0" in started
    assert any(line.startswith("systemctl --user stop pre-my_repo-") for line in rest)


def test_without_declared_memory_the_scope_has_no_limit(stubs: Path) -> None:
    ScopeRunner("pre").run("label", ["true"], None, "run")

    assert "MemoryMax" not in stubs.read_text()


def test_a_scope_that_ended_killed_at_its_limit_exits_137_and_is_reset(
    stubs: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("STUB_SCOPE", "failed oom-kill")

    outcome = ScopeRunner("pre").run("label", ["sh", "-c", "exit 143"], 2**20, "run")

    assert outcome.status == 137
    assert any("killed at its memory limit" in note for note in outcome.notes)
    assert "reset-failed" in stubs.read_text()


def test_a_failed_scope_that_cannot_be_reset_fails_a_job_that_succeeded(
    stubs: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    del stubs
    monkeypatch.setenv("STUB_SCOPE", "failed signal")
    monkeypatch.setenv("STUB_RESET", "refused")

    outcome = ScopeRunner("pre").run("label", ["true"], None, "run")

    assert outcome.status == 125
    assert any("stays listed" in note for note in outcome.notes)


@pytest.mark.parametrize(
    ("scope", "note"),
    [
        ("unreadable", "cannot read the state"),
        ("deactivating success", "is deactivating after stop"),
    ],
)
def test_a_scope_of_unknown_or_live_state_fails_a_job_that_succeeded(
    stubs: Path, monkeypatch: pytest.MonkeyPatch, scope: str, note: str
) -> None:
    del stubs
    monkeypatch.setenv("STUB_SCOPE", scope)

    succeeded = ScopeRunner("pre").run("label", ["true"], None, "run")
    failed = ScopeRunner("pre").run("label", ["sh", "-c", "exit 3"], None, "run")

    assert succeeded.status == 125
    assert any(note in line for line in succeeded.notes)
    # A failing job keeps its own status.
    assert failed.status == 3


def test_the_listed_jobs_are_the_units_with_the_prefix(
    stubs: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv(
        "STUB_UNITS",
        "pre-a-1.scope loaded active running x\npre-b-2.scope loaded failed failed y\n",
    )

    assert ScopeRunner("pre").listed_jobs() == ["pre-a-1.scope", "pre-b-2.scope"]
    assert "list-units --no-legend --plain pre-*.scope" in stubs.read_text()


def test_scopes_that_cannot_be_listed_are_the_tools_failure(
    stubs: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    del stubs
    monkeypatch.setenv("STUB_UNITS", "unlistable")

    with pytest.raises(JobToolError, match="cannot list"):
        ScopeRunner("pre").listed_jobs()


def test_the_cgroup_is_read_from_the_membership_file(tmp_path: Path) -> None:
    membership = tmp_path / "cgroup"
    membership.write_text("0::/user.slice/user-1000.slice/job.scope\n")

    assert own_cgroup(membership) == Path("/sys/fs/cgroup/user.slice/user-1000.slice/job.scope")
    assert own_cgroup(tmp_path / "absent") is None
    membership.write_text("1:name=systemd:/\n")
    assert own_cgroup(membership) is None


def test_a_cgroups_figures_are_read_and_a_missing_one_is_none(tmp_path: Path) -> None:
    (tmp_path / "memory.peak").write_text("225042432\n")
    (tmp_path / "memory.events").write_text("low 0\nhigh 0\nmax 3\noom 1\noom_kill 1\n")

    assert measured(tmp_path) == {
        "peak_bytes": 225042432,
        "events": {"low": 0, "high": 0, "max": 3, "oom": 1, "oom_kill": 1},
    }
    assert measured(tmp_path / "absent") == {"peak_bytes": None, "events": None}
    assert measured(None) == {"peak_bytes": None, "events": None}


def test_the_supervisor_runs_the_command_and_writes_what_it_could_measure(tmp_path: Path) -> None:
    figures = tmp_path / "figures.json"
    supervisor = [sys.executable, "-m", "utilifex.job.supervise", str(figures)]

    done = subprocess.run([*supervisor, "sh", "-c", "exit 9"], check=False)  # noqa: S603
    killed = subprocess.run([*supervisor, "sh", "-c", "kill -KILL $$"], check=False)  # noqa: S603
    missing = subprocess.run(  # noqa: S603
        [*supervisor, "/nonexistent/program"], check=False, capture_output=True, text=True
    )

    assert done.returncode == 9
    assert set(json.loads(figures.read_text())) == {"peak_bytes", "events"}
    assert killed.returncode == 137
    assert missing.returncode == 127
    assert "cannot start" in missing.stderr
