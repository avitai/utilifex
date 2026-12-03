"""Tests for `scripts/text-processing/csv-transform.py`, through its command line."""

from __future__ import annotations

import json
import os
import stat
import subprocess
from pathlib import Path
from typing import Any

from script_runner import example_argvs, run_script, tree_snapshot

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT_PATH = REPO_ROOT / "scripts" / "text-processing" / "csv-transform.py"

PEOPLE = "id,name,age,email\n1,Alice,25,alice@example.com\n2,Bob,17,bob@internal\n3,Cy,n/a,cy@x\n"


def _run(stdin: str, *args: str) -> tuple[int, list[str], str]:
    """Run the transform on `stdin`; return its status, its output rows and its stderr."""
    result = run_script(SCRIPT_PATH, *args, stdin=stdin)
    return result.returncode, result.stdout.splitlines(), result.stderr


def _report(tmp_path: Path, stdin: str, *args: str) -> tuple[int, dict[str, Any]]:
    """Run the transform with a report; return its status and the report."""
    report = tmp_path / "r.json"
    result = run_script(SCRIPT_PATH, *args, "--json-report", str(report), stdin=stdin)
    payload: dict[str, Any] = json.loads(report.read_text(encoding="utf-8"))
    return result.returncode, payload


# Controls: the old script passed the next six too; they guard each option's basic job.


def test_help_exits_zero() -> None:
    result = run_script(SCRIPT_PATH, "--help", stdin="")
    assert result.returncode == 0
    assert "--where" in result.stdout


def test_select_keeps_columns_in_order() -> None:
    code, rows, _ = _run(PEOPLE, "--select", "name,id")
    assert code == 0
    assert rows[:2] == ["name,id", "Alice,1"]


def test_drop_removes_columns() -> None:
    code, rows, _ = _run(PEOPLE, "--drop", "age,email")
    assert code == 0
    assert rows[0] == "id,name"


def test_rename_changes_header() -> None:
    code, rows, _ = _run(PEOPLE, "--rename", "name=full_name", "--select", "id,name")
    assert code == 0
    assert rows[0] == "id,full_name"


def test_unknown_select_column_errors() -> None:
    code, _, _ = _run(PEOPLE, "--select", "id,missing")
    assert code == 2


def test_rows_in_counts_records_not_lines(tmp_path: Path) -> None:
    code, payload = _report(tmp_path, 'id,note\n1,"two\nlines"\n2,x\n')
    assert code == 0
    assert payload["counts"]["rows_in"] == 2
    assert payload["counts"]["rows_out"] == 2


def test_where_operators_each_keep_the_rows_they_name() -> None:
    cases = {
        "age=25": ["1"],
        "age!=25": ["2", "3"],
        "email=~@example\\.com$": ["1"],
        "email!~@example": ["2", "3"],
        "age>=18": ["1"],
        "age<18": ["2"],
        "age<=17": ["2"],
        "age>17": ["1"],
    }
    for clause, ids in cases.items():
        code, rows, err = _run(PEOPLE, "--where", clause, "--select", "id")
        assert code == 0, (clause, err)
        assert rows[1:] == ids, clause


def test_where_splits_at_the_first_operator() -> None:
    # The value may itself hold an operator: `name=a<b` is name equal to "a<b".
    code, rows, _ = _run("id,name\n1,a<b\n2,a\n", "--where", "name=a<b", "--select", "id")
    assert code == 0
    assert rows[1:] == ["1"]


def test_where_reads_a_column_that_select_leaves_out() -> None:
    # --where names input columns; filtering after --select dropped every row.
    code, rows, _ = _run(PEOPLE, "--select", "id", "--where", "age>=18")
    assert code == 0
    assert rows == ["id", "1"]


def test_where_on_an_unknown_column_is_a_usage_error() -> None:
    code, rows, err = _run(PEOPLE, "--where", "agee>=18")
    assert code == 2
    assert "agee" in err
    assert rows == []


def test_cast_drop_and_rename_of_an_unknown_column_are_usage_errors() -> None:
    for args in (("--cast", "agee=int"), ("--drop", "agee"), ("--rename", "agee=x")):
        code, _, err = _run(PEOPLE, *args)
        assert code == 2, args
        assert "agee" in err, args


def test_a_bad_regex_is_a_usage_error_not_a_traceback() -> None:
    code, _, err = _run(PEOPLE, "--where", "email=~[unbalanced")
    assert code == 2
    assert "Traceback" not in err
    assert "regex" in err


def test_a_numeric_comparison_with_a_value_that_is_not_a_number_is_a_usage_error() -> None:
    code, _, _ = _run(PEOPLE, "--where", "age>=eighteen")
    assert code == 2


# Control: the old script passed this too.
def test_a_where_with_no_column_name_is_a_usage_error() -> None:
    code, _, _ = _run(PEOPLE, "--where", "=x")
    assert code == 2


# Control: the old script passed this too.
def test_cast_int_float_and_bool() -> None:
    stdin = "a,b,c\n25.7,1e2,yes\n12345678901234567890,x,0\n"
    code, rows, _ = _run(stdin, "--cast", "a=int", "--cast", "b=float", "--cast", "c=bool")
    assert code == 0
    assert rows[1:] == ["25,100.0,True", "12345678901234567890,,False"]


def test_cast_failures_are_counted_and_warned(tmp_path: Path) -> None:
    # Help: "Bad values become "" (empty)." The report says how many there were.
    code, payload = _report(tmp_path, "a\ninf\n3\nabc\n", "--cast", "a=int")
    assert code == 0
    assert payload["counts"]["cast_failures"] == 2
    assert any("2 value(s)" in w for w in payload["warnings"])


def test_a_row_with_the_wrong_number_of_fields_exits_2_after_the_rest(tmp_path: Path) -> None:
    code, payload = _report(tmp_path, "id,name\n1,Alice\n2\n3,Cy\n")
    assert code == 2
    assert payload["counts"]["rows_out"] == 2
    assert any("line 3" in e for e in payload["errors"])


def test_input_without_a_header_row_exits_2() -> None:
    code, _, _ = _run("")
    assert code == 2


def test_a_header_with_a_repeated_column_exits_2() -> None:
    code, _, _ = _run("id,id\n1,2\n")
    assert code == 2


def test_a_rename_onto_another_column_exits_2() -> None:
    code, _, _ = _run(PEOPLE, "--rename", "name=id")
    assert code == 2


def test_a_missing_input_file_exits_2_without_a_traceback(tmp_path: Path) -> None:
    result = run_script(SCRIPT_PATH, "--input", str(tmp_path / "none.csv"), stdin="")
    assert result.returncode == 2
    assert "Traceback" not in result.stderr


def test_an_output_file_is_replaced_only_after_a_complete_run(tmp_path: Path) -> None:
    out = tmp_path / "out.csv"
    out.write_text("old\n", encoding="utf-8")
    bad = run_script(SCRIPT_PATH, "--output", str(out), stdin="id,name\n1,Alice\n2\n")
    assert bad.returncode == 2
    assert out.read_text(encoding="utf-8") == "old\n"
    good = run_script(SCRIPT_PATH, "--output", str(out), stdin="id,name\n1,Alice\n")
    assert good.returncode == 0
    assert out.read_text(encoding="utf-8").splitlines() == ["id,name", "1,Alice"]
    assert sorted(p.name for p in tmp_path.iterdir()) == ["out.csv"]


def test_an_output_file_gets_the_mode_the_umask_gives(tmp_path: Path) -> None:
    out = tmp_path / "out.csv"
    old_umask = os.umask(0o022)
    try:
        result = run_script(SCRIPT_PATH, "--output", str(out), stdin="id\n1\n")
    finally:
        os.umask(old_umask)
    assert result.returncode == 0
    assert stat.S_IMODE(out.stat().st_mode) == 0o644


def test_stdin_that_is_not_utf8_exits_2_in_the_c_locale() -> None:
    # Python reads standard input with surrogateescape in the C locale, so the bad byte used to
    # pass through there while the same input failed under a UTF-8 locale.
    import sys  # noqa: PLC0415

    env = {**os.environ, "LC_ALL": "C", "LANG": "C"}
    env.pop("PYTHONUTF8", None)
    result = subprocess.run(  # noqa: S603 - fixed argv
        [sys.executable, str(SCRIPT_PATH), "--select", "a"],
        input=b"a,b\ncaf\xe9,1\n",
        capture_output=True,
        check=False,
        env=env,
    )
    assert result.returncode == 2
    assert b"Traceback" not in result.stderr


def test_the_header_examples_paste_into_a_shell(tmp_path: Path) -> None:
    """bash, given the Examples as the module docstring renders them, runs three commands.

    A stand-in of the script's name, first on PATH, records the words bash passes it; each
    recorded command line then runs against the real script, on `users.csv`.
    """
    (tmp_path / "users.csv").write_text(PEOPLE, encoding="utf-8")
    argvs = example_argvs(SCRIPT_PATH, tmp_path)
    assert argvs[0] == ["--select", "id,name,age", "--where", "age>=18", "--output", "adults.csv"]
    assert len(argvs) == 3
    for argv in argvs:
        result = run_script(SCRIPT_PATH, *argv, stdin=PEOPLE, cwd=tmp_path)
        assert result.returncode == 0, result.stderr
    assert (tmp_path / "adults.csv").read_text(encoding="utf-8").splitlines() == [
        "id,name,age",
        "1,Alice,25",
    ]
    # The third keeps the addresses at example.com: its `\.` is a literal dot.
    rows = run_script(SCRIPT_PATH, *argvs[2], stdin=PEOPLE).stdout.splitlines()
    assert rows == ["id,name,age,email", "1,Alice,25,alice@example.com"]


def test_dry_run_writes_no_output_and_changes_nothing(tmp_path: Path) -> None:
    work = tmp_path / "work"
    work.mkdir()
    (work / "in.csv").write_text(PEOPLE, encoding="utf-8")
    (work / "out.csv").write_text("old\n", encoding="utf-8")
    before = tree_snapshot(work)
    done = run_script(
        SCRIPT_PATH,
        "--input",
        str(work / "in.csv"),
        "--output",
        str(work / "out.csv"),
        "--dry-run",
        cwd=work,
        env={**os.environ, "XDG_STATE_HOME": str(tmp_path / "state")},
    )
    assert done.returncode == 0, done.stderr
    assert tree_snapshot(work) == before
    assert (work / "out.csv").read_text(encoding="utf-8") == "old\n"
