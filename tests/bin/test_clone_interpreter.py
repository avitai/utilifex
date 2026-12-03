"""A Python tool under bin/ runs from the clone under the clone's interpreter, as a launcher does.

Started by a `python3` that is not the environment's (`bin/find-script` from a shell where the
first `python3` on PATH is the system's), it starts itself again under `.venv/bin/python`
(bin/_clone_interpreter.py); with no such environment it says how to make one and exits 2.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
PYTHON_TOOLS = ("check-deps", "find-script", "gen-index", "job", "threat-model-check")
# The interpreter this environment was made from, which has none of its packages.
BASE_PYTHON = Path(sys.base_prefix) / "bin" / "python3"


def _bare(*argv: str, cwd: Path) -> subprocess.CompletedProcess[str]:
    environment = {"PATH": os.defpath, "HOME": os.environ.get("HOME", "/")}
    return subprocess.run(  # noqa: S603 - fixed argv list, no shell
        list(argv), capture_output=True, text=True, check=False, env=environment, cwd=cwd
    )


def test_the_base_interpreter_cannot_import_the_package() -> None:
    # The control: run by it, a tool can only work by starting itself again under .venv.
    done = _bare(str(BASE_PYTHON), "-c", "import utilifex", cwd=REPO_ROOT)

    assert done.returncode != 0
    assert "ModuleNotFoundError" in done.stderr


@pytest.mark.parametrize("tool", PYTHON_TOOLS)
def test_a_tool_started_by_another_python_runs_under_the_clone_environment(tool: str) -> None:
    done = _bare(str(BASE_PYTHON), str(REPO_ROOT / "bin" / tool), "--version", cwd=REPO_ROOT)

    assert done.returncode == 0, done.stderr
    assert done.stdout.startswith(f"{tool} ")


def test_a_tool_in_a_clone_with_no_environment_says_how_to_make_it(tmp_path: Path) -> None:
    (tmp_path / "bin").mkdir()
    for name in ("_clone_interpreter.py", "find-script"):
        shutil.copy2(REPO_ROOT / "bin" / name, tmp_path / "bin" / name)

    done = _bare(str(BASE_PYTHON), str(tmp_path / "bin" / "find-script"), cwd=tmp_path)

    assert done.returncode == 2
    assert "uv sync --locked" in done.stderr
    assert str(tmp_path / ".venv" / "bin" / "python") in done.stderr
