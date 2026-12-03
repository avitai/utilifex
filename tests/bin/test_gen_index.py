"""`bin/gen-index`: the per-category pages, with held scripts apart from the released ones."""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

from script_runner import repository_with_a_held_script as _root

REPO_ROOT = Path(__file__).resolve().parents[2]
GEN_INDEX = REPO_ROOT / "bin" / "gen-index"


def _generate(root: Path, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(  # noqa: S603 - fixed argv
        [sys.executable, str(GEN_INDEX), "--output", str(root / "out"), *args],
        cwd=root,
        capture_output=True,
        text=True,
        check=False,
    )


def test_a_held_script_is_listed_under_its_own_heading_with_its_reason(tmp_path: Path) -> None:
    root = _root(tmp_path)
    done = _generate(root)
    page = (root / "out" / "git.md").read_text(encoding="utf-8")

    assert done.returncode == 0, done.stderr
    released, held = page.split("\n## Held, not yet released\n")
    assert "out.sh" in released
    assert "wip.sh" not in released
    assert "### [`wip.sh`]" in held
    assert "(held)" in held
    assert "- **Held:** new: not yet reviewed" in held
    assert "out.sh" not in held


def _field_lines(section: str) -> list[str]:
    """The lines of `section` that carry a `**Field:**` label, bulleted or not."""
    return [line for line in section.splitlines() if "**" in line and ":**" in line]


def test_each_field_of_a_script_is_its_own_list_item(tmp_path: Path) -> None:
    # Consecutive `**Field:** value` lines with no break render as one paragraph, the fields
    # run together; one list item per field renders each on a line of its own.
    root = _root(tmp_path)
    done = _generate(root)
    page = (root / "out" / "git.md").read_text(encoding="utf-8")

    assert done.returncode == 0, done.stderr
    released, held = page.split("\n## Held, not yet released\n")
    assert _field_lines(released) == [
        "- **Purpose:** a released one",
        "- **Tags:** git",
        "- **OS:** both",
    ]
    assert _field_lines(held) == [
        "- **Held:** new: not yet reviewed",
        "- **Purpose:** a held one",
        "- **Tags:** git",
        "- **OS:** both",
    ]


def test_a_category_with_no_held_script_has_no_held_heading(tmp_path: Path) -> None:
    root = _root(tmp_path)
    (root / "scripts" / "git" / "wip.sh").unlink()
    _generate(root)
    page = (root / "out" / "git.md").read_text(encoding="utf-8")

    assert "## Held" not in page
    # The page's opening says what a held script is, held ones or not.
    assert "--include-held" in page


def test_the_check_finds_a_page_that_no_longer_matches_the_headers(tmp_path: Path) -> None:
    root = _root(tmp_path)
    _generate(root)
    assert _generate(root, "--check").returncode == 0
    wip = root / "scripts" / "git" / "wip.sh"
    wip.write_text(wip.read_text(encoding="utf-8").replace("not yet reviewed", "reviewed"))
    assert _generate(root, "--check").returncode == 1
