"""The job tool's parts, called in this process."""

from __future__ import annotations

import os
import sys
from pathlib import Path

import pytest

from utilifex.job.errors import JobToolError
from utilifex.job.memory import parse_memory
from utilifex.job.runner import INSIDE_VARIABLE, GroupRunner

from .support import wait_until


@pytest.mark.parametrize(
    ("text", "size"),
    [("6G", 6 * 2**30), ("512M", 512 * 2**20), ("64k", 64 * 2**10), ("1048576", 2**20)],
)
def test_a_size_reads_as_systemd_reads_it(text: str, size: int) -> None:
    assert parse_memory(text) == size


@pytest.mark.parametrize("text", ["", "lots", "6GB", "-1G", "1.5G", "0", "0M"])
def test_a_size_that_names_no_memory_is_refused(text: str) -> None:
    with pytest.raises(JobToolError):
        parse_memory(text)


def test_the_group_runner_passes_the_status_through_and_marks_the_job(tmp_path: Path) -> None:
    seen = tmp_path / "seen"
    program = f"import os; open({str(seen)!r}, 'w').write(os.environ[{INSIDE_VARIABLE!r}])"

    outcome = GroupRunner().run("label", [sys.executable, "-c", program], None, "measure")
    failed = GroupRunner().run("label", ["sh", "-c", "exit 7"], None, "run")

    assert outcome.status == 0
    assert seen.read_text() == "measure"
    assert failed.status == 7


def test_the_group_runner_stops_what_the_job_left_in_its_group(tmp_path: Path) -> None:
    pid_file = tmp_path / "child.pid"
    program = f"sleep 60 & echo $! > {pid_file}"

    outcome = GroupRunner().run("label", ["sh", "-c", program], None, "run")
    child = int(pid_file.read_text())

    def gone() -> bool:
        try:
            os.kill(child, 0)
        except ProcessLookupError:
            return True
        return False

    assert outcome.status == 0
    wait_until(gone, "the background child of the job dies")


def test_the_group_runner_lists_no_jobs_and_enforces_no_memory() -> None:
    runner = GroupRunner()

    assert runner.listed_jobs() == []
    assert runner.enforces_memory is False


def test_a_command_that_cannot_start_is_the_tools_failure() -> None:
    with pytest.raises(JobToolError, match="cannot start"):
        GroupRunner().run("label", ["/nonexistent/program"], None, "run")


def test_a_group_the_system_will_not_let_us_signal_does_not_fail_the_job(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # macOS answers "not permitted" for a group that holds only processes that have exited
    # and are not yet reaped. There is then nothing left to stop.
    def refuse(_group: int, _signal: int) -> None:
        raise PermissionError(1, "Operation not permitted")

    monkeypatch.setattr(os, "killpg", refuse)

    outcome = GroupRunner().run("label", ["sh", "-c", "exit 5"], None, "run")

    assert outcome.status == 5
