"""Tests for `scripts/text-processing/json-flatten.py`, through its command line.

The output follows gron (https://github.com/tomnomnom/gron): one `PATH = VALUE` line per leaf,
the value as JSON.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

from script_runner import run_script, tree_snapshot

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT_PATH = REPO_ROOT / "scripts" / "text-processing" / "json-flatten.py"


def _flatten(value: object) -> list[str]:
    """Flatten `value` through the command line."""
    result = run_script(SCRIPT_PATH, stdin=json.dumps(value))
    assert result.returncode == 0, result.stderr
    return result.stdout.splitlines()


def _round_trip(value: object) -> object:
    """Flatten then unflatten `value` through the command line."""
    flat = run_script(SCRIPT_PATH, stdin=json.dumps(value))
    assert flat.returncode == 0, flat.stderr
    back = run_script(SCRIPT_PATH, "--unflatten", stdin=flat.stdout)
    assert back.returncode == 0, back.stderr
    return json.loads(back.stdout)


# Controls: the old script passed the next five too; they guard both directions.


def test_help_exits_zero() -> None:
    result = run_script(SCRIPT_PATH, "--help", stdin="")
    assert result.returncode == 0
    assert "--unflatten" in result.stdout


def test_flatten_writes_one_line_per_leaf() -> None:
    lines = _flatten({"a": {"b": [1, 2]}, "c": "hi", "a b": None, "e": [], "f": {}})
    assert lines == [
        ".a.b[0] = 1",
        ".a.b[1] = 2",
        '.c = "hi"',
        '["a b"] = null',
        ".e = []",
        ".f = {}",
    ]


def test_flatten_of_a_scalar_root() -> None:
    assert _flatten(42) == [" = 42"]


def test_round_trips() -> None:
    values: tuple[object, ...] = (
        {"a": {"b": [1, 2]}, "c": "hi", "d": None},
        [1, "two", {"three": 3}],
        {"key with space": "value", "a = b": 1, "c": "x = y"},
        42,
        "hi",
        None,
        {},
        [],
    )
    for value in values:
        assert _round_trip(value) == value


def test_unflatten_counts_input_lines(tmp_path: Path) -> None:
    report = tmp_path / "r.json"
    # Two lines, the last without a newline.
    result = run_script(
        SCRIPT_PATH, "--unflatten", "--json-report", str(report), stdin=".a = 1\n.b = 2"
    )
    assert result.returncode == 0, result.stderr
    assert json.loads(report.read_text(encoding="utf-8"))["counts"]["lines_in"] == 2


def test_invalid_json_exits_2() -> None:
    # Control: the old script refused this too.
    assert run_script(SCRIPT_PATH, stdin="not-json").returncode == 2


def test_nan_in_the_input_is_refused_as_not_json() -> None:
    # RFC 8259 has no NaN; Python's json module reads it and would write it back out.
    result = run_script(SCRIPT_PATH, stdin='{"a": NaN}')
    assert result.returncode == 2
    assert "NaN" in result.stderr


def test_a_key_given_twice_is_refused_rather_than_one_lost() -> None:
    result = run_script(SCRIPT_PATH, stdin='{"a": 1, "a": 2}')
    assert result.returncode == 2
    assert "'a'" in result.stderr


def test_input_nested_too_deeply_exits_2_without_a_traceback() -> None:
    result = run_script(SCRIPT_PATH, stdin="[" * 100000 + "]" * 100000)
    assert result.returncode == 2
    assert "Traceback" not in result.stderr


@pytest.mark.parametrize("locale", ["C", "C.UTF-8"])
def test_input_that_is_not_utf8_exits_2_without_a_traceback(locale: str) -> None:
    # In the C locale Python reads standard input with surrogateescape, so the script must
    # decode it as UTF-8 itself: this test passed on one machine and failed on another.
    env = {**os.environ, "LC_ALL": locale, "LANG": locale}
    env.pop("PYTHONUTF8", None)
    result = subprocess.run(  # noqa: S603 - fixed argv list
        [sys.executable, str(SCRIPT_PATH)],
        check=False,
        capture_output=True,
        input=b'{"a": "caf\xe9"}',
        env=env,
    )
    assert result.returncode == 2
    assert b"Traceback" not in result.stderr


def test_a_missing_input_file_exits_2_without_a_traceback(tmp_path: Path) -> None:
    result = run_script(SCRIPT_PATH, "--input", str(tmp_path / "none.json"), stdin="")
    assert result.returncode == 2
    assert "Traceback" not in result.stderr


def test_a_failed_run_leaves_the_output_file_as_it_was(tmp_path: Path) -> None:
    out = tmp_path / "out.txt"
    out.write_text("old\n", encoding="utf-8")
    result = run_script(SCRIPT_PATH, "--output", str(out), stdin="not-json")
    assert result.returncode == 2
    assert out.read_text(encoding="utf-8") == "old\n"


def test_unflatten_builds_children_into_an_empty_root_container() -> None:
    result = run_script(SCRIPT_PATH, "--unflatten", stdin=" = {}\n.a = 1\n")
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout) == {"a": 1}


def test_unflatten_refuses_a_scalar_root_with_other_lines() -> None:
    result = run_script(SCRIPT_PATH, "--unflatten", stdin=" = 42\n.a = 1\n")
    assert result.returncode == 2


def test_unflatten_refuses_a_path_through_a_scalar() -> None:
    # Control: the old script refused this too.
    result = run_script(SCRIPT_PATH, "--unflatten", stdin=".a = 1\n.a.b = 2\n")
    assert result.returncode == 2


@pytest.mark.parametrize("where", ["a directory", "a missing directory"])
def test_a_report_or_output_path_that_cannot_be_written_exits_2_naming_it(
    tmp_path: Path, where: str
) -> None:
    # A directory raised IsADirectoryError, a traceback with exit 1; a missing directory was
    # created for the report.
    target = tmp_path if where == "a directory" else tmp_path / "absent" / "x.json"
    for option in ("--json-report", "--output"):
        result = run_script(SCRIPT_PATH, option, str(target), stdin='{"a": 1}')
        assert result.returncode == 2, (option, result.stderr)
        assert "Traceback" not in result.stderr
        assert str(target) in result.stderr
    assert not (tmp_path / "absent").exists()


def test_dry_run_writes_no_output_and_changes_nothing(tmp_path: Path) -> None:
    work = tmp_path / "work"
    work.mkdir()
    (work / "in.json").write_text('{"a": {"b": 1}}', encoding="utf-8")
    (work / "out.json").write_text("old\n", encoding="utf-8")
    before = tree_snapshot(work)
    done = run_script(
        SCRIPT_PATH,
        "--input",
        str(work / "in.json"),
        "--output",
        str(work / "out.json"),
        "--dry-run",
        cwd=work,
        env={**os.environ, "XDG_STATE_HOME": str(tmp_path / "state")},
    )
    assert done.returncode == 0, done.stderr
    assert tree_snapshot(work) == before


# Numbers at the edges of what a float holds. Python's json module reads each as a float or
# an int, so 1e400 became Infinity (which --unflatten then refused), 0.10000000000000000001
# became 0.1, and -0 became 0. Each number is kept as the input spells it, both ways.
_EDGE_NUMBERS = [
    "1e400",
    "-1e400",
    "1e-400",
    "0.10000000000000000001",
    "-0",
    "-0.0",
    "1E2",
    "1e+2",
    "2.5e-3",
    "123456789012345678901234567890",
    "-123456789012345678901234567890",
    "5e-324",
    "1.7976931348623157e308",
    "0",
    "1.50",
]


@pytest.mark.parametrize("number", _EDGE_NUMBERS)
def test_a_number_flattens_and_unflattens_as_the_input_spells_it(number: str) -> None:
    flat = run_script(SCRIPT_PATH, stdin=f'{{"n": [{number}]}}')
    assert flat.returncode == 0, flat.stderr
    assert flat.stdout == f".n[0] = {number}\n"
    back = run_script(SCRIPT_PATH, "--unflatten", stdin=flat.stdout)
    assert back.returncode == 0, back.stderr
    assert back.stdout == f'{{\n  "n": [\n    {number}\n  ]\n}}\n'
    again = run_script(SCRIPT_PATH, stdin=back.stdout)
    assert again.stdout == flat.stdout


def test_unflatten_writes_what_json_dumps_writes_for_every_other_value() -> None:
    # The number-preserving writer must not change the output for values with no number in
    # question: the same text json.dumps(..., indent=2) gives.
    nested: dict[str, object] = {"b": [1, 2, {}], "c": []}
    value: dict[str, object] = {"a": nested, "s": 'café "q"\n', "t": True, "n": None}
    flat = run_script(SCRIPT_PATH, stdin=json.dumps(value))
    back = run_script(SCRIPT_PATH, "--unflatten", stdin=flat.stdout)
    assert back.returncode == 0, back.stderr
    assert back.stdout == json.dumps(value, indent=2) + "\n"


@pytest.mark.parametrize("value", ["Infinity", "-Infinity", "NaN"])
def test_unflatten_refuses_a_value_that_is_not_a_json_number(value: str) -> None:
    result = run_script(SCRIPT_PATH, "--unflatten", stdin=f".n = {value}\n")
    assert result.returncode == 2
    assert value in result.stderr
