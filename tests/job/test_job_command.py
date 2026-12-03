"""`utilifex-job` as a command: the one the package installs and the one bin/install.sh writes.

`pip install utilifex` installs the console script `utilifex-job`, which [project.scripts] in
pyproject.toml declares; bin/install.sh writes a launcher of the same name for bin/job in a clone.
Both run `utilifex.job.cli.main`. The wheel itself is not built here: building it needs the
build backend from the network, and uv, which no test drives (`DEVELOPMENT_PREREQUISITES` in
src/utilifex/deps.py), so the declaration is read from pyproject.toml and from the metadata of the
installed package, which `uv sync` writes from it; CI's build job builds and installs the wheel.
"""

from __future__ import annotations

import os
import subprocess
import sys
import sysconfig
import tomllib
from importlib import metadata
from pathlib import Path

import pytest

from utilifex.job import cli

REPO_ROOT = Path(__file__).resolve().parents[2]
VERSION = (REPO_ROOT / "VERSION").read_text(encoding="utf-8").strip()
COMMAND = "utilifex-job"
ENTRY = "utilifex.job.cli:main"


def _declared_scripts() -> dict[str, str]:
    project = tomllib.loads((REPO_ROOT / "pyproject.toml").read_text(encoding="utf-8"))["project"]
    return dict(project.get("scripts", {}))


def _installed_command() -> Path:
    return Path(sysconfig.get_path("scripts")) / COMMAND


def _run(*argv: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(  # noqa: S603 - fixed argv list, no shell
        list(argv),
        capture_output=True,
        text=True,
        check=False,
        env={**os.environ, "UTILIFEX_LOG_LEVEL": "ERROR"},
        cwd=REPO_ROOT,
    )


def test_the_package_declares_the_job_command_and_only_it() -> None:
    assert _declared_scripts() == {COMMAND: ENTRY}


def test_the_installed_package_declares_the_entry_pyproject_gives() -> None:
    # The metadata `uv sync` installed from pyproject.toml: a stale environment fails here.
    scripts = metadata.distribution("utilifex").entry_points.select(group="console_scripts")

    assert {entry.name: entry.value for entry in scripts} == {COMMAND: ENTRY}
    loaded = next(iter(scripts)).load()
    assert loaded is cli.main
    assert callable(loaded)


def test_the_installed_command_prints_its_name_and_the_version() -> None:
    done = _run(str(_installed_command()), "--version")

    assert done.returncode == 0, done.stderr
    assert done.stdout == f"{COMMAND} {VERSION}\n"


def test_the_installed_command_and_bin_job_give_the_same_help() -> None:
    installed = _run(str(_installed_command()), "--help")
    clone = _run(sys.executable, str(REPO_ROOT / "bin" / "job"), "--help")

    assert installed.returncode == 0, installed.stderr
    assert clone.returncode == 0, clone.stderr
    words, clone_words = installed.stdout.split(), clone.stdout.split()
    assert words[:2] == ["Usage:", COMMAND]
    assert clone_words[:2] == ["Usage:", "job"]
    # Each names itself by the name it was started by (tests/bin/test_versions.py), in a usage
    # line padded to one width; the rest is one text, from one Typer application.
    assert words[2:] == clone_words[2:]
    assert {"run", "measure", "status", "--version"} <= set(words)


@pytest.mark.requires("bash")
def test_the_installer_writes_its_launcher_for_bin_job_under_the_same_name(
    tmp_path: Path,
) -> None:
    # --list prints the plan and changes nothing: no launcher, no environment, no log.
    done = _run(str(REPO_ROOT / "bin" / "install.sh"), "--list", "--prefix", str(tmp_path))
    plan = done.stdout.splitlines()

    assert done.returncode == 0, done.stderr
    assert f"{tmp_path}/{COMMAND} -> {REPO_ROOT}/bin/job" in plan
    assert list(tmp_path.iterdir()) == []
