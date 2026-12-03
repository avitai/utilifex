"""`bin/find-script`: it shows each script's release status and can filter on it."""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

from script_runner import repository_with_a_held_script as _root

REPO_ROOT = Path(__file__).resolve().parents[2]
FIND_SCRIPT = REPO_ROOT / "bin" / "find-script"


def _find(root: Path, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(  # noqa: S603 - fixed argv
        [sys.executable, str(FIND_SCRIPT), *args],
        cwd=root,
        capture_output=True,
        text=True,
        check=False,
    )


def test_each_script_is_shown_with_its_status(tmp_path: Path) -> None:
    done = _find(_root(tmp_path), "--category", "git")
    assert done.returncode == 0, done.stderr
    assert "    status:  released" in done.stdout
    assert "    status:  held (new: not yet reviewed)" in done.stdout


def test_status_filters_the_released_or_the_held_scripts(tmp_path: Path) -> None:
    root = _root(tmp_path)
    held = _find(root, "--status", "held", "--json")
    released = _find(root, "--status", "released", "--json")
    assert [(e["path"], e["status"]) for e in json.loads(held.stdout)] == [
        ("scripts/git/wip.sh", "held")
    ]
    assert json.loads(held.stdout)[0]["held_reason"] == "new: not yet reviewed"
    assert [e["path"] for e in json.loads(released.stdout)] == ["scripts/git/out.sh"]


def test_an_unknown_status_is_refused_with_exit_2(tmp_path: Path) -> None:
    done = _find(_root(tmp_path), "--status", "draft")
    assert done.returncode == 2
    assert "--status" in done.stderr
