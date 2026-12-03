"""Tests for `scripts/text-processing/structured-log-grep.py`, through its command line.

logfmt as https://brandur.org/logfmt describes it: `key=value` pairs separated by spaces, a
value quoted with `"` when it holds a space.
"""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path
from typing import Any

from script_runner import example_argvs, run_script, stand_in

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT_PATH = REPO_ROOT / "scripts" / "text-processing" / "structured-log-grep.py"

LOG = (
    '{"level":"info","msg":"started","code":""}\n'
    '{"level":"error","msg":"connect timeout","code":"504"}\n'
    '{"level":"warn","msg":"retry","code":"0"}\n'
)


def _grep(stdin: str, *args: str) -> tuple[int, list[str], str]:
    """Run the filter on `stdin`; return its status, its output lines and its stderr."""
    result = run_script(SCRIPT_PATH, *args, stdin=stdin)
    return result.returncode, result.stdout.splitlines(), result.stderr


def _report(tmp_path: Path, stdin: str, *args: str) -> tuple[int, dict[str, Any]]:
    """Run the filter with a report; return its status and the report."""
    report = tmp_path / "r.json"
    result = run_script(SCRIPT_PATH, *args, "--json-report", str(report), stdin=stdin)
    payload: dict[str, Any] = json.loads(report.read_text(encoding="utf-8"))
    return result.returncode, payload


def _msgs(lines: list[str]) -> list[str]:
    """The msg field of each NDJSON line."""
    return [json.loads(line)["msg"] for line in lines]


# Controls: the old script passed the next five too; they guard the filter's basic job.


def test_help_exits_zero() -> None:
    result = run_script(SCRIPT_PATH, "--help", stdin="")
    assert result.returncode == 0
    assert "--field" in result.stdout


def test_each_operator_keeps_the_lines_it_names() -> None:
    cases = {
        "level=error": ["connect timeout"],
        "level!=error": ["started", "retry"],
        "msg=~time": ["connect timeout"],
        "msg!~^re": ["started", "connect timeout"],
        "code~": ["connect timeout", "retry"],
    }
    for clause, msgs in cases.items():
        code, lines, err = _grep(LOG, "--field", clause)
        assert code == 0, (clause, err)
        assert _msgs(lines) == msgs, clause


def test_logfmt_lines_are_filtered_by_field() -> None:
    log = 'level=info msg=started\nlevel=error msg="connection timeout"\n'
    code, lines, _ = _grep(log, "--field", "level=error")
    assert code == 0
    assert lines == ['level=error msg="connection timeout"']


def test_count_summarizes_by_field() -> None:
    log = '{"level":"info"}\n{"level":"error"}\n{"level":"info"}\n{"other":1}\n'
    code, lines, _ = _grep(log, "--count", "level")
    assert code == 0
    assert lines == ["2\tinfo", "1\terror", "1\t(missing)"]


def test_json_out_keeps_json_types_and_decodes_logfmt_quotes() -> None:
    log = '{"level":"error","retries":3,"ok":false,"a":null}\nlevel=error msg="café \\"q\\""\n'
    code, lines, _ = _grep(log, "--field", "level=error", "--json-out")
    assert code == 0
    assert [json.loads(line) for line in lines] == [
        {"level": "error", "retries": 3, "ok": False, "a": None},
        {"level": "error", "msg": 'café "q"'},
    ]


def test_the_name_ends_at_the_first_operator() -> None:
    # Control: the old script split this way too. `url=a=~b` is url equal to "a=~b".
    log = '{"url":"a=~b"}\n{"url":"a"}\n'
    code, lines, _ = _grep(log, "--field", "url=a=~b")
    assert code == 0
    assert lines == ['{"url":"a=~b"}']


def test_truthy_takes_no_value() -> None:
    # Control: the old script refused this too.
    code, _, err = _grep(LOG, "--field", "msg~foo")
    assert code == 2
    assert "Traceback" not in err


def test_an_invalid_regex_is_a_usage_error() -> None:
    # Control: the old script refused this too.
    code, _, err = _grep(LOG, "--field", "msg=~[unbalanced")
    assert code == 2
    assert "regex" in err


def test_a_clause_with_no_name_is_a_usage_error() -> None:
    # Control: the old script refused this too.
    code, _, _ = _grep(LOG, "--field", "=x")
    assert code == 2


def test_an_unparseable_line_exits_2_after_the_rest_are_filtered(tmp_path: Path) -> None:
    # A line that could not be parsed might have matched: the result is incomplete.
    log = LOG + "{not json\n"
    code, payload = _report(tmp_path, log, "--field", "level=error")
    assert code == 2
    assert payload["counts"]["lines_matched"] == 1
    assert payload["counts"]["lines_unparseable"] == 1
    assert any("line 4" in e for e in payload["errors"])


def test_a_plain_text_line_with_no_field_is_unparseable() -> None:
    code, lines, _ = _grep("just some words\n" + LOG, "--field", "level=error")
    assert code == 2
    assert _msgs(lines) == ["connect timeout"]


def test_count_and_json_out_together_are_a_usage_error() -> None:
    code, _, _ = _grep(LOG, "--count", "level", "--json-out")
    assert code == 2


def test_a_missing_input_file_exits_2_without_a_traceback(tmp_path: Path) -> None:
    result = run_script(SCRIPT_PATH, "--input", str(tmp_path / "none.log"), stdin="")
    assert result.returncode == 2
    assert "Traceback" not in result.stderr


def test_bytes_that_are_not_utf8_pass_through_unchanged() -> None:
    raw = b"level=error msg=caf\xe9\nlevel=info msg=ok\n"
    result = subprocess.run(  # noqa: S603 - fixed argv list
        [sys.executable, str(SCRIPT_PATH), "--field", "level=error"],
        check=False,
        capture_output=True,
        input=raw,
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout == b"level=error msg=caf\xe9\n"


def test_the_header_examples_paste_into_a_shell(tmp_path: Path) -> None:
    """bash, given the Examples as the module docstring renders them, runs three commands.

    Stand-ins of the script's name and of journalctl, first on PATH, record the words bash
    passes; each recorded command line then runs against the real script with --dry-run.
    """
    stand_in(tmp_path / "bin", "journalctl", "", interpreter="/bin/sh")
    (tmp_path / "app.log").write_text("", encoding="utf-8")
    argvs = example_argvs(SCRIPT_PATH, tmp_path)
    assert argvs[2] == ["--field", "PRIORITY=3", "--json-out"]
    assert len(argvs) == 3
    for argv in argvs:
        result = run_script(SCRIPT_PATH, *argv, "--dry-run", stdin="")
        assert result.returncode == 0, result.stderr
