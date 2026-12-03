"""Tests for `scripts/database/slow-query-extractor.py`.

`psql` is a stand-in first on PATH that records each call and answers the capture query and
the reset query each as a test asks, so no test needs a database server.
"""

from __future__ import annotations

import importlib.util
import json
import os
import sys
from pathlib import Path
from types import ModuleType

from script_runner import run_script, stand_in

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT_PATH = REPO_ROOT / "scripts" / "database" / "slow-query-extractor.py"
SEP = "\x1f"

_FAKE_PSQL = r"""
import json, os, sys
args = sys.argv[1:]
with open(os.environ["ARGV_LOG"], "a") as log:
    log.write(json.dumps(args) + "\n")
which = "RESET" if "pg_stat_statements_reset" in args[-1] else "CAPTURE"
sys.stdout.write(os.environ.get("FAKE_" + which + "_OUT", ""))
sys.stderr.write(os.environ.get("FAKE_" + which + "_ERR", ""))
sys.exit(int(os.environ.get("FAKE_" + which + "_RC", "0")))
"""


def _load_script_module() -> ModuleType:
    if "slow_query_extractor" in sys.modules:
        return sys.modules["slow_query_extractor"]
    spec = importlib.util.spec_from_file_location("slow_query_extractor", SCRIPT_PATH)
    assert spec is not None
    assert spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules["slow_query_extractor"] = module
    spec.loader.exec_module(module)
    return module


def _row(calls: str, total: str, mean: str, stddev: str, rows: str, query: str) -> str:
    return SEP.join([calls, total, mean, stddev, rows, query]) + "\n"


def _run(tmp_path: Path, *args: str, **fake: str) -> tuple[int, dict[str, object], str]:
    bin_dir = tmp_path / "bin"
    stand_in(bin_dir, "psql", _FAKE_PSQL)
    env = {
        **os.environ,
        "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
        "ARGV_LOG": str(tmp_path / "argv.log"),
        **fake,
    }
    report = tmp_path / "r.json"
    result = run_script(SCRIPT_PATH, *args, "--json-report", str(report), env=env)
    payload: dict[str, object] = json.loads(report.read_text(encoding="utf-8"))
    return result.returncode, payload, result.stdout + result.stderr


def _queries(tmp_path: Path) -> list[str]:
    lines = (tmp_path / "argv.log").read_text(encoding="utf-8").splitlines()
    return [json.loads(line)[-1] for line in lines]


def _counts(payload: dict[str, object]) -> dict[str, object]:
    counts = payload["counts"]
    assert isinstance(counts, dict)
    return counts  # type: ignore[return-value]


def test_normalize_collapses_whitespace_and_truncates() -> None:
    mod = _load_script_module()
    assert mod._normalize("SELECT\n\tid,\n  name\nFROM\n   users") == "SELECT id, name FROM users"
    out = mod._normalize("SELECT " + "x, " * 200 + "1")
    assert len(out) <= 240
    assert out.endswith("...")


def test_help_exits_zero() -> None:
    result = run_script(SCRIPT_PATH, "--help")
    assert result.returncode == 0
    assert "pg_stat_statements" in result.stdout.lower()


def test_invalid_order_errors(tmp_path: Path) -> None:
    result = run_script(SCRIPT_PATH, "--order", "weird", "--json-report", str(tmp_path / "r.json"))
    assert result.returncode == 2


def test_dry_run_skips_psql(tmp_path: Path) -> None:
    rc, payload, _ = _run(tmp_path, "--dry-run")
    assert rc == 0
    assert payload["status"] == "dry-run"
    assert not (tmp_path / "argv.log").exists()


def test_rows_are_captured_in_the_order_asked(tmp_path: Path) -> None:
    out = _row("100", "1500.5", "15.0", "2.0", "10000", "SELECT id FROM users WHERE x | 1 = 1")
    out += _row("10", "800.2", "80.0", "10.0", "10", "SELECT * FROM orders")
    rc, payload, output = _run(tmp_path, "--top", "5", "--order", "calls", FAKE_CAPTURE_OUT=out)
    assert rc == 0
    assert _counts(payload)["rows"] == 2
    assert "x | 1 = 1" in output
    query = _queries(tmp_path)[0]
    assert "ORDER BY calls DESC LIMIT 5" in query


def test_an_unreadable_row_is_status_two(tmp_path: Path) -> None:
    rc, payload, _ = _run(tmp_path, FAKE_CAPTURE_OUT=_row("many", "1", "1", "1", "1", "SELECT 1"))
    assert rc == 2
    assert payload["status"] == "failure"


def test_a_failed_capture_is_status_two(tmp_path: Path) -> None:
    rc, _, _ = _run(tmp_path, FAKE_CAPTURE_RC="3", FAKE_CAPTURE_ERR="relation does not exist")
    assert rc == 2


def test_a_failed_reset_is_status_two_not_success(tmp_path: Path) -> None:
    """--reset asks for pg_stat_statements_reset(), which by default "can only be executed by
    superusers": a refused reset leaves the statistics in place, and the run did not do it."""
    out = _row("1", "1.0", "1.0", "0.0", "1", "SELECT 1")
    rc, payload, _ = _run(
        tmp_path, "--reset", FAKE_CAPTURE_OUT=out, FAKE_RESET_RC="3", FAKE_RESET_ERR="denied"
    )
    assert rc == 2
    assert payload["status"] == "failure"


def test_reset_runs_when_asked_even_with_no_rows(tmp_path: Path) -> None:
    rc, payload, _ = _run(tmp_path, "--reset")
    assert rc == 0
    assert any("pg_stat_statements_reset" in q for q in _queries(tmp_path))
    assert _counts(payload)["reset_called"] == 1


def test_docstring_states_the_privilege_pg_read_all_stats_grants() -> None:
    """pg_stat_statements grants SELECT on the view to PUBLIC; pg_read_all_stats is what
    shows other users' query text (pgstatstatements.sgml, "For security reasons")."""
    mod = _load_script_module()
    doc = " ".join((mod.__doc__ or "").split())
    assert "SELECT on the view (default for `pg_read_all_stats`)" not in doc
    assert "query text of other users" in doc


def test_a_top_past_postgres_bigint_is_a_usage_error_and_psql_never_runs(tmp_path: Path) -> None:
    """PostgreSQL's LIMIT takes a bigint, at most 2^63 - 1 ("SELECT ... LIMIT 2^63" is "bigint out
    of range"); a larger --top is refused before psql runs, not reported as a failed capture."""
    bin_dir = tmp_path / "bin"
    stand_in(bin_dir, "psql", _FAKE_PSQL)
    env = {
        **os.environ,
        "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
        "ARGV_LOG": str(tmp_path / "argv.log"),
    }
    for top in ("9223372036854775808", "18446744073709551616"):
        result = run_script(SCRIPT_PATH, "--top", top, env=env)
        assert result.returncode == 2
        assert "--top" in result.stdout + result.stderr
        assert "Traceback" not in result.stderr
        assert not (tmp_path / "argv.log").exists()
    rc, _, _ = _run(tmp_path, "--top", "9223372036854775807")
    assert rc == 0
    assert _queries(tmp_path)[-1].endswith("LIMIT 9223372036854775807")


def test_header_examples_paste_into_a_shell() -> None:
    """A continued example line ends in one backslash, as a shell reads it, not two."""
    lines = SCRIPT_PATH.read_text(encoding="utf-8").splitlines()
    assert [line for line in lines if line.endswith("\\\\")] == []
