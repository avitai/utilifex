"""`utilifex.deps`: which commands each script needs, read from its header."""

from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path
from typing import cast

import pytest
import yaml

from script_runner import stand_in
from utilifex import deps
from utilifex.portable import script_dir

HEADER = """#!/usr/bin/env bash
# Purpose: demo.
# Tags: demo
# Deps-Required: sh definitely-not-a-command-xyz
# Deps-Optional: also-not-a-command-xyz
# OS: both
"""


def _repo(tmp_path: Path) -> Path:
    for category, name in (("alpha", "one.sh"), ("beta", "two.sh")):
        path = tmp_path / "scripts" / category / name
        path.parent.mkdir(parents=True)
        path.write_text(HEADER)
    return tmp_path


def test_entries_come_from_the_headers(tmp_path: Path) -> None:
    rows = deps.entries(_repo(tmp_path))

    assert [
        (row.script, row.dep, row.requirement) for row in rows if row.script == "alpha/one.sh"
    ] == [
        ("alpha/one.sh", "sh", "required"),
        ("alpha/one.sh", "definitely-not-a-command-xyz", "required"),
        ("alpha/one.sh", "also-not-a-command-xyz", "optional"),
    ]


def test_check_reports_whether_each_command_is_installed(tmp_path: Path) -> None:
    statuses = {
        status.entry.dep: status.installed
        for status in deps.check_deps(deps.entries(_repo(tmp_path)))
    }

    assert statuses == {
        "sh": True,
        "definitely-not-a-command-xyz": False,
        "also-not-a-command-xyz": False,
    }


def test_only_missing_required_commands_are_reported_missing(tmp_path: Path) -> None:
    missing = deps.missing_required(deps.entries(_repo(tmp_path)))

    assert {entry.dep for entry in missing} == {"definitely-not-a-command-xyz"}


def test_a_filter_keeps_one_script(tmp_path: Path) -> None:
    kept = list(deps.check_deps(deps.entries(_repo(tmp_path)), script_filter="beta/two.sh"))

    assert {status.entry.script for status in kept} == {"beta/two.sh"}


def test_every_script_in_the_repository_is_covered() -> None:
    covered = {row.script for row in deps.entries(script_dir())}

    # Scripts that name at least one command: the table is read from every script, not kept by
    # hand.
    assert len(covered) >= 30


# `make setup-check` (bin/check-deps --setup): the development prerequisites, one list in
# utilifex.deps, each reported with the command that installs it on the platform. A machine
# that lacks one is a PATH of stand-ins without it (script_runner.stand_in), so the test means
# the same on any machine.
CHECK_DEPS = Path(__file__).resolve().parents[2] / "bin" / "check-deps"

# What each stand-in prints, whatever it is asked: a version for the three whose version counts.
_VERSIONS = {"bash": "5.2", "bats": "Bats 1.10.0", "rsync": "rsync  version 3.2.7  protocol 31"}


def _machine(
    tmp_path: Path, *, without: tuple[str, ...] = (), versions: dict[str, str] | None = None
) -> Path:
    """A directory of stand-ins for every prerequisite's commands but those `without`."""
    directory = tmp_path / "bin"
    for prerequisite in deps.DEVELOPMENT_PREREQUISITES:
        for command in prerequisite.commands:
            if command not in without:
                printed = (versions or {}).get(command, _VERSIONS.get(command, "ok"))
                stand_in(directory, command, f"print({printed!r})\n")
    directory.mkdir(exist_ok=True)
    return directory


def _setup_check(machine: Path, platform: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(  # noqa: S603 - fixed argv
        [sys.executable, str(CHECK_DEPS), "--setup", "--platform", platform],
        env={**os.environ, "PATH": str(machine)},
        capture_output=True,
        text=True,
        check=False,
    )


def test_a_machine_with_every_prerequisite_passes(tmp_path: Path) -> None:
    done = _setup_check(_machine(tmp_path), "debian")
    assert done.returncode == 0, done.stdout + done.stderr
    assert "MISSING" not in done.stdout
    assert "ok       bash 5.2 (4.3 or later)" in done.stdout


@pytest.mark.parametrize(
    "prerequisite", [p for p in deps.DEVELOPMENT_PREREQUISITES if p.apt], ids=lambda p: p.name
)
def test_each_missing_prerequisite_is_named_with_its_apt_command(
    tmp_path: Path, prerequisite: deps.Prerequisite
) -> None:
    done = _setup_check(_machine(tmp_path, without=prerequisite.commands), "debian")
    assert done.returncode == 1
    assert f"MISSING  {prerequisite.name}" in done.stdout
    assert f"install: sudo apt-get install -y {prerequisite.apt}" in done.stdout


@pytest.mark.parametrize(
    ("platform", "command", "install"),
    [
        ("macos", "bats", "install: brew install bats-core"),
        ("macos", "rsync", "install: brew install rsync"),
        ("alpine", "jq", "install: apk add jq"),
        ("debian", "uv", "install: curl -LsSf https://astral.sh/uv/install.sh | sh"),
    ],
)
def test_the_install_command_is_the_platforms(
    tmp_path: Path, platform: str, command: str, install: str
) -> None:
    done = _setup_check(_machine(tmp_path, without=(command,)), platform)
    assert done.returncode == 1
    assert install in done.stdout


@pytest.mark.parametrize(
    ("command", "version", "message"),
    [
        ("bash", "3.2", "bash: found 3.2, needs 4.3 or later"),
        ("bats", "Bats 1.7.0", "bats: found 1.7.0, needs 1.8.0 or later"),
        ("rsync", "openrsync: protocol version 29", "rsync: could not read its version"),
    ],
)
def test_a_version_below_the_floor_is_missing(
    tmp_path: Path, command: str, version: str, message: str
) -> None:
    done = _setup_check(_machine(tmp_path, versions={command: version}), "debian")
    assert done.returncode == 1
    assert f"MISSING  {message}" in done.stdout


def test_ps_or_pkill_is_enough_and_a_linux_tool_is_not_asked_of_macos(tmp_path: Path) -> None:
    assert _setup_check(_machine(tmp_path, without=("ps",)), "debian").returncode == 0
    machine = _machine(tmp_path / "mac", without=("strace",))
    assert _setup_check(machine, "macos").returncode == 0
    neither = _setup_check(_machine(tmp_path / "none", without=("ps", "pkill")), "debian")
    assert "MISSING  ps or pkill" in neither.stdout
    assert "install: sudo apt-get install -y procps" in neither.stdout


def test_the_platform_is_read_from_the_system() -> None:
    assert deps.detect_platform() in {"debian", "macos", "alpine", "linux"}


# What CI installs is what the list gives each suite on each platform, so the two cannot drift:
# the shared gates' `apt-packages` and `brew-packages` and the test-python-tools job install what
# the pytest tests drive, the test-bash job what the bats tests drive. The container jobs run a
# part of the bats suite (tests/lib) and are left out.
WORKFLOW = Path(__file__).resolve().parents[2] / ".github" / "workflows" / "ci.yml"
_MANAGERS = {
    "apt": ("debian", "apt-get install -y", "Linux"),
    "brew": ("macos", "brew install", "macOS"),
}


def _packages(suite: str, manager: str) -> list[str]:
    """The packages of `manager` (apt or brew) that the list gives `suite` on its platform."""
    platform = _MANAGERS[manager][0]
    return sorted(
        word
        for prerequisite in deps.DEVELOPMENT_PREREQUISITES
        if suite in prerequisite.suites and platform in prerequisite.needed_on
        for word in (getattr(prerequisite, manager) or "").split()
    )


def _step_packages(job: dict[str, object], manager: str) -> list[str]:
    """The packages the job's step for `manager`'s runner installs with it."""
    _, command, runner = _MANAGERS[manager]
    steps = cast("list[dict[str, str]]", job["steps"])
    runs = [step.get("run", "") for step in steps if step.get("if") == f"runner.os == '{runner}'"]
    lines = [line for run in runs for line in run.replace("\\\n", " ").splitlines()]
    return sorted(
        word for line in lines if command in line for word in line.split(command)[1].split()
    )


def _drift(workflow: dict[str, object]) -> list[str]:
    """Each place the workflow installs other packages than the list gives the suite there."""
    jobs = cast("dict[str, dict[str, object]]", workflow["jobs"])
    gates = cast("dict[str, str]", jobs["gates"]["with"])
    installed = {
        ("gates", "apt"): sorted(gates.get("apt-packages", "").split()),
        ("gates", "brew"): sorted(gates.get("brew-packages", "").split()),
    }
    for job in ("test-python-tools", "test-bash"):
        for manager in _MANAGERS:
            installed[job, manager] = _step_packages(jobs[job], manager)
    suites = {"gates": "pytest", "test-python-tools": "pytest", "test-bash": "bats"}
    return [
        f"{job} ({manager}): installs {packages}, the list gives {_packages(suites[job], manager)}"
        for (job, manager), packages in installed.items()
        if packages != _packages(suites[job], manager)
    ]


def test_ci_installs_what_the_list_gives_each_suite() -> None:
    workflow = cast("dict[str, object]", yaml.safe_load(WORKFLOW.read_text(encoding="utf-8")))
    assert "restic" in _packages("pytest", "apt")
    assert "strace" in _packages("bats", "apt")
    assert _drift(workflow) == []


def test_the_drift_check_finds_a_package_left_out_or_added() -> None:
    workflow = cast("dict[str, object]", yaml.safe_load(WORKFLOW.read_text(encoding="utf-8")))
    jobs = cast("dict[str, dict[str, object]]", workflow["jobs"])
    gates = cast("dict[str, str]", jobs["gates"]["with"])
    gates["brew-packages"] = " ".join(_packages("pytest", "brew") + ["extra"])
    gates["apt-packages"] = " ".join(p for p in _packages("pytest", "apt") if p != "restic")
    found = _drift(workflow)
    assert [line.split(":")[0] for line in found] == ["gates (apt)", "gates (brew)"]


# The check a test run makes before any test runs (tests/prerequisites.py): the prerequisites
# the selected tests name with `pytest.mark.requires`, checked by the code `make setup-check`
# uses. A machine that lacks one is a PATH of stand-ins, as above.
_RESTIC = next(p for p in deps.DEVELOPMENT_PREREQUISITES if p.name == "restic")
_BASH = next(p for p in deps.DEVELOPMENT_PREREQUISITES if p.name == "bash")


@pytest.mark.parametrize(
    ("platform", "install"),
    [("debian", "sudo apt-get install -y restic"), ("macos", "brew install restic")],
)
def test_a_missing_prerequisite_is_reported_with_the_platforms_install_command(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, platform: str, install: str
) -> None:
    monkeypatch.setenv("PATH", str(_machine(tmp_path, without=("restic",))))
    missing = deps.missing(deps.prerequisites_for(["restic", "bash"], "pytest"), platform)
    lines = [line for status in missing for line in deps.report(status, platform)]
    assert lines == [
        "MISSING  restic: not found",
        "         needed for: restore-drill.py's tests",
        f"         install: {install}",
    ]


def test_a_bash_older_than_the_floor_is_missing(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("PATH", str(_machine(tmp_path, versions={"bash": "3.2"})))
    missing = deps.missing([_BASH, _RESTIC], "macos")
    assert [deps.report(status, "macos")[0] for status in missing] == [
        "MISSING  bash: found 3.2, needs 4.3 or later"
    ]
    assert "         install: brew install bash" in deps.report(missing[0], "macos")


def test_a_prerequisite_the_platform_does_not_need_is_not_reported(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    # restic is installed for the tests on Ubuntu and macOS only (needed_on).
    monkeypatch.setenv("PATH", str(_machine(tmp_path, without=("restic",))))
    assert deps.missing([_RESTIC], "alpine") == []
    assert [status.prerequisite.name for status in deps.missing([_RESTIC], "debian")] == ["restic"]


def test_a_name_that_is_no_prerequisite_of_the_suite_is_refused() -> None:
    assert [p.name for p in deps.prerequisites_for(["bash", "restic"], "pytest")] == [
        "bash",
        "restic",
    ]
    with pytest.raises(ValueError, match="'resticc', 'jq'"):
        deps.prerequisites_for(["resticc", "bash", "jq"], "pytest")


# The run itself: a run whose tests drive what the machine lacks stops before any test, with
# one message; a run of tests that drive nothing runs on the same machine.
TESTS = Path(__file__).resolve().parents[1]
_DRIVING = (
    "import pytest\n\n\n"
    '@pytest.mark.requires("bash")\ndef test_bash() -> None:\n    assert True\n\n\n'
    '@pytest.mark.requires("restic")\ndef test_restic() -> None:\n    assert True\n'
)


def _pytest_run(tmp_path: Path, machine: Path, *args: str) -> subprocess.CompletedProcess[str]:
    suite = tmp_path / "suite"
    suite.mkdir(exist_ok=True)
    # The same line as tests/conftest.py's.
    (suite / "conftest.py").write_text(
        "from prerequisites import pytest_collection_finish, pytest_configure\n",
        encoding="utf-8",
    )
    (suite / "test_driving.py").write_text(_DRIVING, encoding="utf-8")
    (suite / "test_plain.py").write_text("def test_plain() -> None:\n    assert True\n", "utf-8")
    python_path = os.pathsep.join([str(TESTS), os.environ.get("PYTHONPATH", "")])
    return subprocess.run(  # noqa: S603 - fixed argv
        [sys.executable, "-m", "pytest", "-p", "no:cacheprovider", "-q", *args],
        cwd=suite,
        env={**os.environ, "PATH": str(machine), "PYTHONPATH": python_path},
        capture_output=True,
        text=True,
        check=False,
        timeout=100,
    )


def test_a_run_whose_tests_drive_a_missing_prerequisite_stops_before_any_test(
    tmp_path: Path,
) -> None:
    machine = _machine(tmp_path, without=("restic",), versions={"bash": "3.2"})
    done = _pytest_run(tmp_path, machine)
    platform = deps.detect_platform()
    assert done.returncode == 4, done.stdout + done.stderr
    output = done.stdout + done.stderr
    assert "MISSING  bash: found 3.2, needs 4.3 or later" in output
    assert "MISSING  restic: not found" in output
    assert f"install: {deps.install_command(_RESTIC, platform)}" in output
    assert "make setup-check" in output
    assert "passed" not in output


def test_a_run_of_tests_that_drive_nothing_runs_on_that_machine(tmp_path: Path) -> None:
    machine = _machine(tmp_path, without=("restic",), versions={"bash": "3.2"})
    assert _pytest_run(tmp_path, machine, "test_plain.py").returncode == 0
    deselected = _pytest_run(tmp_path, machine, "-k", "plain")
    assert deselected.returncode == 0, deselected.stdout + deselected.stderr


def test_a_requires_name_the_list_does_not_hold_stops_the_run(tmp_path: Path) -> None:
    done = _pytest_run(tmp_path, _machine(tmp_path))
    assert done.returncode == 0, done.stdout + done.stderr
    (tmp_path / "suite" / "test_typo.py").write_text(
        'import pytest\n\n\n@pytest.mark.requires("resticc")\ndef test_t() -> None:\n'
        "    assert True\n",
        encoding="utf-8",
    )
    done = _pytest_run(tmp_path, _machine(tmp_path))
    assert done.returncode == 4
    assert "'resticc'" in done.stdout + done.stderr


def test_setup_check_for_one_suite_asks_only_what_its_tests_drive(tmp_path: Path) -> None:
    def suite_check(machine: Path, suite: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(  # noqa: S603 - fixed argv
            [sys.executable, str(CHECK_DEPS), "--setup", "--platform", "debian", "--suite", suite],
            env={**os.environ, "PATH": str(machine)},
            capture_output=True,
            text=True,
            check=False,
        )

    no_jq = _machine(tmp_path / "a", without=("jq",))
    assert suite_check(no_jq, "pytest").returncode == 0
    refused = suite_check(no_jq, "bats")
    assert refused.returncode == 1
    assert "MISSING  jq: not found" in refused.stdout
    assert "make setup-check" in refused.stdout
    no_restic = _machine(tmp_path / "b", without=("restic",))
    assert suite_check(no_restic, "bats").returncode == 0
    assert "MISSING  restic" in suite_check(no_restic, "pytest").stdout
