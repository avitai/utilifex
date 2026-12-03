"""Every tool and script answers `--version` one way: `<name> <version>`, exit 0.

The name is the file's name without its extension, as a shell script prints it
(`args_print_version` in lib/bash/args.sh, `${0##*/}` without `.sh`), and the version is the
toolkit's (VERSION; the package's version in Python).
"""

from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
VERSION = (REPO_ROOT / "VERSION").read_text(encoding="utf-8").strip()
PYTHON_TOOLS = ("check-deps", "find-script", "gen-index", "job", "threat-model-check")
SHELL_TOOLS = ("install.sh", "new-script")


def _version(*argv: str) -> subprocess.CompletedProcess[str]:
    environment = {**os.environ, "UTILIFEX_LOG_LEVEL": "ERROR"}
    return subprocess.run(  # noqa: S603 - fixed argv list, no shell
        [*argv, "--version"],
        capture_output=True,
        text=True,
        check=False,
        env=environment,
        cwd=REPO_ROOT,
    )


@pytest.mark.parametrize("tool", PYTHON_TOOLS)
def test_a_python_tool_under_bin_prints_its_name_and_version(tool: str) -> None:
    done = _version(sys.executable, str(REPO_ROOT / "bin" / tool))

    assert done.returncode == 0, done.stderr
    assert done.stdout == f"{tool} {VERSION}\n"


@pytest.mark.parametrize("tool", SHELL_TOOLS)
def test_a_shell_tool_under_bin_prints_its_name_and_version(tool: str) -> None:
    done = _version(str(REPO_ROOT / "bin" / tool))

    assert done.returncode == 0, done.stderr
    assert done.stdout == f"{Path(tool).stem} {VERSION}\n"


def test_a_python_script_prints_its_name_as_a_shell_script_does() -> None:
    python = _version(sys.executable, str(REPO_ROOT / "scripts/docker/registry-cleanup.py"))
    shell = _version(str(REPO_ROOT / "scripts/docker/image-vuln-scan.sh"))

    assert python.returncode == 0, python.stderr
    assert shell.returncode == 0, shell.stderr
    assert python.stdout == f"registry-cleanup {VERSION}\n"
    assert shell.stdout == f"image-vuln-scan {VERSION}\n"


def test_a_python_script_with_subcommands_answers_version_as_one_without() -> None:
    done = _version(sys.executable, str(REPO_ROOT / "scripts/monitoring/alertmanager-silence.py"))

    assert done.returncode == 0, done.stderr
    assert done.stdout == f"alertmanager-silence {VERSION}\n"


def test_a_module_run_with_python_m_prints_its_app_name() -> None:
    # Click names a `python -m` program by that whole command line; the app's own name stands.
    done = _version(sys.executable, "-m", "utilifex.job.cli")

    assert done.returncode == 0, done.stderr
    assert done.stdout == f"utilifex-job {VERSION}\n"
