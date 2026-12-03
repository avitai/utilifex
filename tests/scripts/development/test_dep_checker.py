"""Tests for `scripts/development/dep-checker.py`, run from its command line.

Each test writes a spec and, where a version matters, a stand-in command first on PATH that
prints a version line the way the real tool does.
"""

from __future__ import annotations

import json
import os
from pathlib import Path

import pytest

from script_runner import run_script, stand_in
from utilifex import __version__

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT_PATH = REPO_ROOT / "scripts" / "development" / "dep-checker.py"


def _tool(tmp_path: Path, name: str, output: str, status: int = 0) -> dict[str, str]:
    """A stand-in NAME that prints OUTPUT and exits STATUS; returns the environment."""
    bin_dir = tmp_path / "bin"
    stand_in(bin_dir, name, f"printf '%s\\n' '{output}'\nexit {status}\n", interpreter="/bin/sh")
    return {**os.environ, "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}"}


def _check(
    tmp_path: Path, spec_text: str, *args: str, env: dict[str, str] | None = None
) -> tuple[int, dict[str, object], str]:
    spec = tmp_path / "deps.toml"
    spec.write_text(spec_text, encoding="utf-8")
    report = tmp_path / "r.json"
    result = run_script(
        SCRIPT_PATH, "--spec", str(spec), *args, "--json-report", str(report), env=env
    )
    payload: dict[str, object] = (
        json.loads(report.read_text(encoding="utf-8")) if report.exists() else {}
    )
    return result.returncode, payload, result.stdout + result.stderr


def test_help_exits_zero() -> None:
    result = run_script(SCRIPT_PATH, "--help")
    assert result.returncode == 0
    assert "--spec" in result.stdout


def test_missing_spec_file_exits_two(tmp_path: Path) -> None:
    result = run_script(SCRIPT_PATH, "--spec", str(tmp_path / "nope.toml"))
    assert result.returncode == 2


@pytest.mark.parametrize(
    ("found", "minimum", "rc"),
    [
        ("3.0.1", "3.0", 0),
        ("20.10", "20.10", 0),
        ("3.0", "3.0.0", 0),
        ("v1.2", "1.2", 0),
        ("20.10.21+1", "20.10.21", 0),
        ("2.34.1", "2.38", 1),
        ("3.0", "3.0.1", 1),
    ],
)
def test_minimum_versions(tmp_path: Path, found: str, minimum: str, rc: int) -> None:
    env = _tool(tmp_path, "faketool", f"faketool version {found}")
    code, payload, out = _check(tmp_path, f'[requires.faketool]\nmin = "{minimum}"\n', env=env)
    assert code == rc, out
    assert payload["counts"]["required_failing"] == rc  # pyright: ignore[reportIndexIssue]


def test_passes_when_required_dep_is_present(tmp_path: Path) -> None:
    rc, _, _ = _check(tmp_path, "[requires.bash]\n")
    assert rc == 0


def test_fails_when_required_dep_is_missing(tmp_path: Path) -> None:
    rc, payload, _ = _check(tmp_path, "[requires.absolutely_does_not_exist_xyz]\n")
    assert rc == 1
    assert payload["status"] == "failure"


def test_optional_missing_does_not_fail(tmp_path: Path) -> None:
    rc, payload, _ = _check(tmp_path, "[optional.absolutely_does_not_exist_xyz]\n")
    assert rc == 0
    assert payload["counts"]["optional_missing"] == 1  # pyright: ignore[reportIndexIssue]


def test_fail_on_optional_makes_missing_optional_fatal(tmp_path: Path) -> None:
    rc, _, _ = _check(tmp_path, "[optional.absolutely_does_not_exist_xyz]\n", "--fail-on-optional")
    assert rc == 1


def test_a_version_that_cannot_be_read_exits_2(tmp_path: Path) -> None:
    """A minimum that could not be checked is not a finding about the tool."""
    env = _tool(tmp_path, "faketool", "no digits here")
    rc, payload, _ = _check(tmp_path, '[requires.faketool]\nmin = "1.0"\n', env=env)
    assert rc == 2
    assert payload["status"] == "failure"


def test_a_version_command_that_fails_exits_2(tmp_path: Path) -> None:
    env = _tool(tmp_path, "faketool", "faketool: unknown option --version", status=64)
    rc, _, out = _check(tmp_path, '[requires.faketool]\nmin = "1.0"\n', env=env)
    assert rc == 2
    assert "64" in out


def test_version_arg_and_version_re_are_used(tmp_path: Path) -> None:
    bin_dir = tmp_path / "bin"
    stand_in(
        bin_dir,
        "faketool",
        '[ "$1" = -V ] && echo "build 7 release 4.5.6" && exit 0\nexit 1\n',
        interpreter="/bin/sh",
    )
    env = {**os.environ, "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}"}
    spec = '[requires.faketool]\nmin = "4.5"\nversion_arg = "-V"\nversion_re = \'release (\\S+)\'\n'
    rc, _, out = _check(tmp_path, spec, env=env)
    assert rc == 0, out
    assert "4.5.6" in out


@pytest.mark.parametrize(
    "spec_text",
    [
        "[require.bash]\n",  # a misspelled section checks nothing
        "",  # an empty spec checks nothing
        "[requires]\nbash = '1.0'\n",  # an entry that is not a table
        "[requires.bash]\nminimum = '1.0'\n",  # an unknown key
        "[requires.bash]\nmin = 'latest'\n",  # a minimum that is not a version
        "[requires.bash]\nmin = '1.0'\nversion_re = '('\n",  # a regex that does not compile
        "[requires.bash\n",  # not TOML
    ],
)
def test_a_bad_spec_exits_2(tmp_path: Path, spec_text: str) -> None:
    rc, payload, _ = _check(tmp_path, spec_text)
    assert rc == 2
    assert payload["status"] == "failure"


def test_json_report_v1_shape(tmp_path: Path) -> None:
    rc, payload, _ = _check(tmp_path, "[requires.bash]\n[optional.absolutely_not_here_xyz]\n")
    assert rc == 0
    assert payload["schema_version"] == 1
    assert payload["name"] == "dep-checker"
    assert payload["counts"]["total"] == 2  # pyright: ignore[reportIndexIssue]


def test_only_filter(tmp_path: Path) -> None:
    rc, _, _ = _check(
        tmp_path, "[requires.bash]\n[requires.absolutely_does_not_exist_xyz]\n", "--only", "bash"
    )
    assert rc == 0


def test_only_naming_nothing_in_the_spec_exits_2(tmp_path: Path) -> None:
    rc, _, _ = _check(tmp_path, "[requires.bash]\n", "--only", "zsh")
    assert rc == 2


def test_documented_rsync_spec_reads_the_rsync_version(tmp_path: Path) -> None:
    """The `[requires.rsync]` example in the help text works as written."""
    help_text = run_script(SCRIPT_PATH, "--help").stdout
    doc = SCRIPT_PATH.read_text(encoding="utf-8")
    assert "deps.toml" in help_text
    example = doc[doc.index("[requires.rsync]") : doc.index("[requires.docker]")]
    # The first line `rsync --version` prints (rsync 3.2.8).
    env = _tool(tmp_path, "rsync", "rsync  version 3.2.8  protocol version 31")
    rc, _, out = _check(tmp_path, example, env=env)
    assert rc == 0, out
    assert "ok (3.2.8 >= 3.0.0)" in out


def _recording_tool(tmp_path: Path, name: str, script: str) -> dict[str, str]:
    """A stand-in NAME that appends its arguments to tmp_path/calls, then runs SCRIPT."""
    bin_dir = tmp_path / "bin"
    calls = tmp_path / "calls"
    stand_in(bin_dir, name, f'printf "%s\\n" "$*" >> "{calls}"\n{script}', interpreter="/bin/sh")
    return {**os.environ, "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}"}


def test_dry_run_runs_no_version_command(tmp_path: Path) -> None:
    """Help: --dry-run prints what would run; the deps, a missing one included, are not checked."""
    env = _recording_tool(tmp_path, "faketool", "echo faketool 1.0\n")
    spec = '[requires.faketool]\nmin = "9.0"\n[requires.absolutely_does_not_exist_xyz]\n'
    rc, payload, out = _check(tmp_path, spec, "--dry-run", env=env)
    assert rc == 0, out
    assert payload["status"] == "dry-run"
    assert "would check 2 deps" in out
    assert not (tmp_path / "calls").exists()


def test_the_version_command_runs_only_for_an_entry_with_a_min(tmp_path: Path) -> None:
    env = _recording_tool(tmp_path, "faketool", "exit 64\n")
    rc, _, out = _check(tmp_path, "[requires.faketool]\n", env=env)
    assert rc == 0, out
    assert "ok (no version constraint)" in out
    assert not (tmp_path / "calls").exists()


def test_the_default_version_arg_is_dash_dash_version(tmp_path: Path) -> None:
    env = _recording_tool(tmp_path, "faketool", "echo faketool 1.4.2\n")
    rc, _, out = _check(tmp_path, '[requires.faketool]\nmin = "1.4"\n', env=env)
    assert rc == 0, out
    assert (tmp_path / "calls").read_text(encoding="utf-8") == "--version\n"


def test_a_version_re_without_a_group_takes_the_whole_match(tmp_path: Path) -> None:
    env = _tool(tmp_path, "faketool", "faketool build 9 release 2.5")
    spec = "[requires.faketool]\nmin = \"2.4\"\nversion_re = '\\d+\\.\\d+'\n"
    rc, _, out = _check(tmp_path, spec, env=env)
    assert rc == 0, out
    assert "ok (2.5 >= 2.4)" in out


def test_a_version_printed_on_stderr_is_read(tmp_path: Path) -> None:
    """Some tools (java -version, older ssh -V) print their version on stderr."""
    env = _recording_tool(tmp_path, "faketool", "echo 'faketool 3.1' >&2\n")
    rc, _, out = _check(tmp_path, '[requires.faketool]\nmin = "3.0"\n', env=env)
    assert rc == 0, out
    assert "ok (3.1 >= 3.0)" in out


def test_a_version_command_that_does_not_end_exits_2(tmp_path: Path) -> None:
    env = _recording_tool(tmp_path, "faketool", "exec sleep 60\n")
    rc, payload, out = _check(tmp_path, '[requires.faketool]\nmin = "1.0"\n', env=env)
    assert rc == 2, out
    assert "timed out" in out
    assert payload["counts"]["unchecked"] == 1  # pyright: ignore[reportIndexIssue]


def test_a_dep_that_could_not_be_checked_does_not_stop_the_others(tmp_path: Path) -> None:
    """Finish, then fail: every entry is checked, and an unchecked one makes the run exit 2."""
    env = _tool(tmp_path, "faketool", "no digits here")
    spec = (
        '[requires.faketool]\nmin = "1.0"\n'
        "[requires.absolutely_does_not_exist_xyz]\n"
        "[optional.also_not_here_xyz]\n"
        "[requires.sh]\n"
    )
    rc, payload, out = _check(tmp_path, spec, env=env)
    assert rc == 2, out
    assert payload["counts"] == {
        "total": 4,
        "required_failing": 1,
        "optional_missing": 1,
        "unchecked": 1,
    }
    errors = json.dumps(payload["errors"])
    assert '"absolutely_does_not_exist_xyz: not installed"' in errors
    assert '"could not check faketool: ' in errors
    assert payload["warnings"] == ["also_not_here_xyz: not installed"]


def test_a_too_old_version_names_what_was_found_and_what_is_needed(tmp_path: Path) -> None:
    env = _tool(tmp_path, "faketool", "faketool version 2.34.1")
    rc, payload, out = _check(tmp_path, '[requires.faketool]\nmin = "2.38"\n', env=env)
    assert rc == 1
    assert "too old: have 2.34.1, need >= 2.38" in out
    assert payload["errors"] == ["faketool: too old: have 2.34.1, need >= 2.38"]


def test_the_spec_defaults_to_deps_toml_in_the_working_directory(tmp_path: Path) -> None:
    (tmp_path / "deps.toml").write_text("[requires.absolutely_does_not_exist_xyz]\n", "utf-8")
    result = run_script(SCRIPT_PATH, cwd=tmp_path)
    assert result.returncode == 1
    assert "absolutely_does_not_exist_xyz" in result.stderr


def test_version_flag_prints_the_script_name_and_version() -> None:
    # docs/style.md, "Universal CLI flags": `<name> <version>`, as a shell script prints it.
    result = run_script(SCRIPT_PATH, "--version")
    assert result.returncode == 0
    assert result.stdout.strip() == f"dep-checker {__version__}"


@pytest.mark.parametrize(
    "args",
    [
        ["--spec", "{long}"],
    ],
    ids=["spec"],
)
def test_a_path_too_long_for_the_system_is_named_not_a_traceback(
    tmp_path: Path, args: list[str]
) -> None:
    # stat(2) fails with ENAMETOOLONG past NAME_MAX; Path.is_file() raises it rather than
    # answering False, so the run must catch it rather than end in a traceback.
    inventory = tmp_path / "hosts.ini"
    inventory.write_text("[all]\nlocalhost\n", encoding="utf-8")
    long = str(tmp_path / ("a" * 5000))
    argv = [arg.format(long=long, inv=inventory) for arg in args]
    env = {**os.environ, "XDG_STATE_HOME": str(tmp_path / "state")}
    done = run_script(SCRIPT_PATH, *argv, env=env)
    assert done.returncode == 2, done.stderr
    assert "File name too long" in done.stderr
    assert "internal error" not in done.stderr
    assert "Traceback" not in done.stderr
