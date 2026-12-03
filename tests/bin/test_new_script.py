"""`bin/new-script`: what it generates runs, and follows the conventions it is meant to seed.

Prerequisites: bash 4.3 or later, which the generator and the scripts it writes need (lib/bash
refuses an older one; `brew install bash` on macOS), shellcheck and ruff from the development
lock. The module requires bash (`pytest.mark.requires`), so a run that selects it on a machine
with an older bash stops before its first test, naming the remedy (tests/prerequisites.py). The
development prerequisites are one list, `DEVELOPMENT_PREREQUISITES` in src/utilifex/deps.py:
run `make setup-check` first; it reports what a machine lacks and how to get it.
"""

from __future__ import annotations

import os
import shutil
import stat
import subprocess
import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
NEW_SCRIPT = REPO_ROOT / "bin" / "new-script"

# bin/new-script sources lib/bash, and so does the shell script it generates.
pytestmark = pytest.mark.requires("bash")
CHECK = REPO_ROOT / "bin" / "threat-model-check"


def _run(*argv: str, **env: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(  # noqa: S603
        list(argv), check=False, capture_output=True, text=True, env={**os.environ, **env}
    )


@pytest.mark.parametrize(("flag", "suffix"), [("--bash", ".sh"), ("--python", ".py")])
def test_a_generated_script_answers_help_and_passes_the_conventions_check(
    tmp_path: Path, flag: str, suffix: str
) -> None:
    made = _run(
        str(NEW_SCRIPT), "git", "demo-tool", flag, "--purpose", "try the scaffold",
        "--root", str(tmp_path),
    )  # fmt: skip
    script = tmp_path / "scripts" / "git" / f"demo-tool{suffix}"

    assert made.returncode == 0, made.stderr
    assert script.is_file()
    assert os.access(script, os.X_OK)
    runner = [sys.executable] if suffix == ".py" else []
    lib = str(REPO_ROOT / "lib" / "bash")
    helped = _run(*runner, str(script), "--help", UTILIFEX_LIB_BASH=lib)
    ran = _run(*runner, str(script), "--dry-run", UTILIFEX_LIB_BASH=lib)
    checked = _run(sys.executable, str(CHECK), "--paths", str(script))

    assert helped.returncode == 0, helped.stderr
    assert "--json-report" in helped.stdout
    assert ran.returncode == 0, ran.stderr
    assert checked.returncode == 0, checked.stdout + checked.stderr


def test_a_script_is_generated_with_a_chmod_that_reads_its_arguments_as_macos_does(
    tmp_path: Path,
) -> None:
    # macOS CI: "chmod: --: No such file or directory" from `chmod +x -- FILE`. The stand-in is
    # tests/_helpers.bash's stand_in_bsd_chmod, which says why BSD chmod reads it so.
    helpers = REPO_ROOT / "tests" / "_helpers.bash"
    made_stand_in = _run(
        "bash", "-c", '. "$1"; stand_in_bsd_chmod', "_", str(helpers), TEST_TMPDIR=str(tmp_path)
    )
    assert made_stand_in.returncode == 0, made_stand_in.stderr
    path = f"{tmp_path / 'bin'}{os.pathsep}{os.environ['PATH']}"

    made = _run(str(NEW_SCRIPT), "git", "demo-tool", "--root", str(tmp_path), PATH=path)

    assert made.returncode == 0, made.stderr
    assert os.access(tmp_path / "scripts" / "git" / "demo-tool.sh", os.X_OK)


@pytest.mark.parametrize(("flag", "suffix"), [("--bash", ".sh"), ("--python", ".py")])
def test_a_generated_script_starts_held_and_its_help_says_so_first(
    tmp_path: Path, flag: str, suffix: str
) -> None:
    # A new script has not passed review (docs/development/contributing.md, "From held to
    # released"), so it starts held, with the reason the generator writes.
    _run(str(NEW_SCRIPT), "git", "demo-tool", flag, "--root", str(tmp_path))
    script = tmp_path / "scripts" / "git" / f"demo-tool{suffix}"
    runner = [sys.executable] if suffix == ".py" else []

    helped = _run(*runner, str(script), "--help", UTILIFEX_LIB_BASH=str(REPO_ROOT / "lib" / "bash"))

    text = script.read_text(encoding="utf-8")
    assert "Status: held\n" in text
    assert "Held-Reason: new: not yet reviewed\n" in text
    assert helped.returncode == 0, helped.stderr
    assert helped.stdout.splitlines()[0] == "HELD, not yet released: new: not yet reviewed"


def test_the_repository_is_not_written_to_when_a_root_is_given(tmp_path: Path) -> None:
    _run(str(NEW_SCRIPT), "git", "demo-tool", "--root", str(tmp_path))

    assert not (REPO_ROOT / "scripts" / "git" / "demo-tool.sh").exists()


def test_a_generated_bash_script_refuses_an_unknown_argument_by_name(tmp_path: Path) -> None:
    _run(str(NEW_SCRIPT), "git", "demo-tool", "--bash", "--root", str(tmp_path))
    script = tmp_path / "scripts" / "git" / "demo-tool.sh"
    lib = str(REPO_ROOT / "lib" / "bash")

    refused = _run(str(script), "--bogus", UTILIFEX_LIB_BASH=lib)

    assert refused.returncode == 2
    assert refused.stderr.rstrip().endswith("unknown argument: --bogus")


# The strict lint docs/style.md asks of lib/bash/: every note-level check, and the two
# optional checks for a status that `set -e` would not see.
STRICT_SHELLCHECK = (
    "-x",
    "-e",
    "SC1091",
    "--severity=style",
    "-o",
    "check-extra-masked-returns",
    "-o",
    "check-set-e-suppressed",
)


def test_a_generated_bash_script_passes_the_strict_lint_with_no_disable(tmp_path: Path) -> None:
    # shellcheck-py, a development dependency, puts the binary beside the interpreter.
    shellcheck = shutil.which("shellcheck", path=str(Path(sys.executable).parent))
    assert shellcheck is not None, "shellcheck-py is a development dependency: uv sync --extra dev"
    _run(str(NEW_SCRIPT), "git", "demo-tool", "--bash", "--root", str(tmp_path))
    script = tmp_path / "scripts" / "git" / "demo-tool.sh"

    linted = _run(shellcheck, *STRICT_SHELLCHECK, str(script))

    assert linted.returncode == 0, linted.stdout
    assert "shellcheck disable" not in script.read_text(encoding="utf-8")


def test_a_generated_python_script_passes_ruff(tmp_path: Path) -> None:
    _run(str(NEW_SCRIPT), "git", "demo-tool", "--python", "--root", str(tmp_path))
    script = tmp_path / "scripts" / "git" / "demo-tool.py"

    linted = _run(
        sys.executable, "-m", "ruff", "check", "--config", str(REPO_ROOT / "pyproject.toml"),
        str(script),
    )  # fmt: skip

    assert linted.returncode == 0, linted.stdout


def _new(
    tmp_path: Path, *argv: str, env: dict[str, str] | None = None
) -> subprocess.CompletedProcess[str]:
    """Run new-script with --root under `tmp_path`, never raising on its status."""
    return subprocess.run(  # noqa: S603 - fixed argv
        [str(NEW_SCRIPT), *argv, "--root", str(tmp_path / "root")],
        capture_output=True,
        text=True,
        check=False,
        env={**os.environ, "XDG_STATE_HOME": str(tmp_path / "state"), **(env or {})},
    )


def _tree(directory: Path) -> list[str]:
    return sorted(str(p.relative_to(directory)) for p in directory.rglob("*"))


@pytest.mark.parametrize(
    ("category", "name"),
    [
        ("git", "../escape"),
        ("git", "a/b"),
        ("git", "Bad_Name"),
        ("git", "-x"),
        ("git", ".."),
        ("../git", "demo"),
        ("git/..", "demo"),
    ],
)
def test_a_name_or_category_that_is_not_one_word_of_kebab_case_writes_nothing(
    tmp_path: Path, category: str, name: str
) -> None:
    # The help promises "kebab-case basename"; "../escape" would write outside --root.
    (tmp_path / "root").mkdir()
    # "--" ends the options, so a name beginning with "-" reaches the name check.
    separator = ["--"] if name.startswith("-") else []
    done = _new(tmp_path, *separator, category, name)
    assert done.returncode == 2, done.stderr
    assert _tree(tmp_path / "root") == []
    assert sorted(p.name for p in tmp_path.iterdir()) in (["root"], ["root", "state"])


@pytest.mark.parametrize("force", [[], ["--force"]])
def test_a_target_that_is_a_symbolic_link_is_refused_and_its_target_left_alone(
    tmp_path: Path, force: list[str]
) -> None:
    directory = tmp_path / "root" / "scripts" / "git"
    directory.mkdir(parents=True)
    victim = tmp_path / "victim"
    (directory / "demo.sh").symlink_to(victim)  # dangling
    done = _new(tmp_path, "git", "demo", *force)
    assert done.returncode == 2, done.stderr
    assert "symbolic link" in done.stderr
    assert not victim.exists()
    victim.write_text("keep\n", encoding="utf-8")
    victim.chmod(0o600)
    done = _new(tmp_path, "git", "demo", *force)
    assert done.returncode == 2
    assert victim.read_text(encoding="utf-8") == "keep\n"
    assert stat.S_IMODE(victim.stat().st_mode) == 0o600


def test_dry_run_writes_nothing_and_names_the_file(tmp_path: Path) -> None:
    (tmp_path / "root").mkdir()
    done = _new(tmp_path, "git", "demo", "--dry-run")
    assert done.returncode == 0, done.stderr
    assert "demo.sh" in done.stdout + done.stderr
    assert _tree(tmp_path / "root") == []


@pytest.mark.parametrize("value", ["true", "yes"])
def test_a_dry_run_value_in_the_environment_that_is_not_0_or_1_is_refused(
    tmp_path: Path, value: str
) -> None:
    (tmp_path / "root").mkdir()
    done = _new(tmp_path, "git", "demo", env={"DRY_RUN": value})
    assert done.returncode == 2
    assert "DRY_RUN" in done.stderr
    assert _tree(tmp_path / "root") == []


@pytest.mark.parametrize("purpose", ['say "hi"', "run $(id)", "back`tick`", "two\nlines"])
def test_a_purpose_that_would_be_code_in_the_generated_script_is_refused(
    tmp_path: Path, purpose: str
) -> None:
    # The purpose lands in the generated script's usage heredoc and its Python string.
    (tmp_path / "root").mkdir()
    done = _new(tmp_path, "git", "demo", "--python", "--purpose", purpose)
    assert done.returncode == 2
    assert _tree(tmp_path / "root") == []


def test_an_option_without_its_value_is_refused_by_name(tmp_path: Path) -> None:
    done = subprocess.run(  # noqa: S603 - fixed argv
        [str(NEW_SCRIPT), "git", "demo", "--purpose"],
        capture_output=True,
        text=True,
        check=False,
    )
    assert done.returncode == 2
    assert "--purpose" in done.stderr
