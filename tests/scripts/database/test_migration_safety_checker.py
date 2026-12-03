"""Tests for `scripts/database/migration-safety-checker.py`."""

from __future__ import annotations

import importlib.util
import json
import os
import sys
from pathlib import Path
from typing import cast

import pytest

from script_runner import run_script

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT_PATH = REPO_ROOT / "scripts" / "database" / "migration-safety-checker.py"


def _load_script_module():  # type: ignore[no-untyped-def]
    if "migration_safety_checker" in sys.modules:
        return sys.modules["migration_safety_checker"]
    spec = importlib.util.spec_from_file_location("migration_safety_checker", SCRIPT_PATH)
    assert spec is not None
    assert spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules["migration_safety_checker"] = module
    spec.loader.exec_module(module)
    return module


def _scan(tmp_path: Path, sql: str) -> object:
    mod = _load_script_module()
    p = tmp_path / "m.sql"
    p.write_text(sql, encoding="utf-8")
    return mod._scan_file(p)


def test_create_index_without_concurrently_is_page(tmp_path: Path) -> None:
    result = _scan(tmp_path, "CREATE INDEX idx_x ON t (col);\n")
    codes = {f.rule for f in result.findings}  # type: ignore[attr-defined]
    assert "PG-INDEX-NOCONCURRENT" in codes


def test_create_index_concurrently_is_clean(tmp_path: Path) -> None:
    result = _scan(
        tmp_path,
        "SET lock_timeout = '5s';\nCREATE INDEX CONCURRENTLY idx_x ON t (col);\n",
    )
    codes = {f.rule for f in result.findings}  # type: ignore[attr-defined]
    # Should NOT trip the index rule (or the lock_timeout rule).
    assert "PG-INDEX-NOCONCURRENT" not in codes
    assert "PG-MISSING-LOCKTIMEOUT" not in codes


def test_drop_index_without_concurrently_is_page(tmp_path: Path) -> None:
    result = _scan(tmp_path, "SET lock_timeout = '5s';\nDROP INDEX old_idx;\n")
    codes = {f.rule for f in result.findings}  # type: ignore[attr-defined]
    assert "PG-INDEX-DROPNOCONCURR" in codes


def test_not_null_with_volatile_default_is_page(tmp_path: Path) -> None:
    # clock_timestamp() is the volatile example in ALTER TABLE's documentation. now() is
    # not volatile (pg_proc.dat: provolatile 's'), so it is not a rewrite on PG >= 11.
    result = _scan(
        tmp_path,
        "SET lock_timeout = '5s';\n"
        "ALTER TABLE t ADD COLUMN created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp();\n",
    )
    codes = {f.rule for f in result.findings}  # type: ignore[attr-defined]
    assert "PG-NOTNULL-DEFAULT" in codes


def test_unique_constraint_is_page(tmp_path: Path) -> None:
    result = _scan(
        tmp_path,
        "SET lock_timeout = '5s';\nALTER TABLE accounts ADD CONSTRAINT uq_email UNIQUE (email);\n",
    )
    codes = {f.rule for f in result.findings}  # type: ignore[attr-defined]
    assert "PG-UNIQUE-CONSTRAINT" in codes


def test_drop_column_is_ticket(tmp_path: Path) -> None:
    result = _scan(
        tmp_path,
        "SET lock_timeout = '5s';\nALTER TABLE legacy DROP COLUMN deprecated;\n",
    )
    severities = {f.severity for f in result.findings}  # type: ignore[attr-defined]
    codes = {f.rule for f in result.findings}  # type: ignore[attr-defined]
    assert "PG-DROP-COLUMN" in codes
    assert "ticket" in severities


def test_alter_column_type_is_ticket(tmp_path: Path) -> None:
    result = _scan(
        tmp_path,
        "SET lock_timeout = '5s';\nALTER TABLE t ALTER COLUMN id SET DATA TYPE bigint;\n",
    )
    codes = {f.rule for f in result.findings}  # type: ignore[attr-defined]
    assert "PG-COLUMN-RETYPE" in codes


def test_rename_column_is_ticket(tmp_path: Path) -> None:
    result = _scan(
        tmp_path,
        "SET lock_timeout = '5s';\nALTER TABLE t RENAME COLUMN old_name TO new_name;\n",
    )
    codes = {f.rule for f in result.findings}  # type: ignore[attr-defined]
    assert "PG-RENAME-COLUMN" in codes


def test_missing_lock_timeout_is_info(tmp_path: Path) -> None:
    result = _scan(
        tmp_path,
        "CREATE INDEX CONCURRENTLY idx_x ON t (col);\n",
    )
    codes = {f.rule for f in result.findings}  # type: ignore[attr-defined]
    assert "PG-MISSING-LOCKTIMEOUT" in codes


def test_unbounded_update_is_info(tmp_path: Path) -> None:
    result = _scan(
        tmp_path,
        "SET lock_timeout = '5s';\nUPDATE settings SET feature = 'on';\n",
    )
    codes = {f.rule for f in result.findings}  # type: ignore[attr-defined]
    assert "PG-UNBOUNDED-UPDATE" in codes


def test_clean_migration_has_no_findings(tmp_path: Path) -> None:
    result = _scan(
        tmp_path,
        "SET lock_timeout = '5s';\n"
        "CREATE INDEX CONCURRENTLY idx_x ON t (col);\n"
        "ALTER TABLE t ADD COLUMN tracking_id TEXT;\n",
    )
    assert result.findings == []  # type: ignore[attr-defined]


def test_strip_comments_removes_block_and_line() -> None:
    mod = _load_script_module()
    text = (
        "/* danger CREATE INDEX without concurrently */\n"
        "-- another comment with CREATE INDEX\n"
        "SELECT 1;\n"
    )
    out = mod._strip_comments(text)
    assert "CREATE INDEX" not in out
    assert "SELECT 1" in out


def test_help_exits_zero() -> None:
    result = run_script(SCRIPT_PATH, "--help")
    assert result.returncode == 0
    assert "migration" in result.stdout.lower()


def test_missing_path_errors(tmp_path: Path) -> None:
    result = run_script(SCRIPT_PATH, "--path", str(tmp_path / "missing"))
    assert result.returncode == 2


def test_clean_dir_passes(tmp_path: Path) -> None:
    p = tmp_path / "V001.sql"
    p.write_text(
        "SET lock_timeout = '5s';\nCREATE INDEX CONCURRENTLY idx ON t (c);\n",
        encoding="utf-8",
    )
    report = tmp_path / "r.json"
    result = run_script(SCRIPT_PATH, "--path", str(tmp_path), "--json-report", str(report))
    assert result.returncode == 0, result.stderr
    payload = json.loads(report.read_text(encoding="utf-8"))
    assert payload["counts"]["findings_page"] == 0


def test_dangerous_dir_fails(tmp_path: Path) -> None:
    p = tmp_path / "V001.sql"
    p.write_text("CREATE INDEX idx ON t (c);\n", encoding="utf-8")
    report = tmp_path / "r.json"
    result = run_script(
        SCRIPT_PATH, "--path", str(tmp_path), "--fail-on", "page", "--json-report", str(report)
    )
    assert result.returncode == 1
    payload = json.loads(report.read_text(encoding="utf-8"))
    assert payload["counts"]["findings_page"] >= 1


def _codes(tmp_path: Path, sql: str) -> set[str]:
    return {f.rule for f in _scan(tmp_path, sql).findings}  # type: ignore[attr-defined]


def test_unique_constraint_using_an_existing_index_is_clean(tmp_path: Path) -> None:
    """ALTER TABLE's docs: adding UNIQUE USING INDEX is "a fast operation", and it is the
    remedy the PG-UNIQUE-CONSTRAINT rule itself recommends."""
    sql = "SET lock_timeout = '5s';\nALTER TABLE a ADD CONSTRAINT uq UNIQUE USING INDEX a_idx;\n"
    assert "PG-UNIQUE-CONSTRAINT" not in _codes(tmp_path, sql)


def test_volatile_default_is_page_in_any_clause_order(tmp_path: Path) -> None:
    sql = (
        "SET lock_timeout = '5s';\n"
        "ALTER TABLE t ADD COLUMN id uuid DEFAULT gen_random_uuid() NOT NULL;\n"
    )
    assert "PG-NOTNULL-DEFAULT" in _codes(tmp_path, sql)


def test_volatile_default_without_not_null_is_page(tmp_path: Path) -> None:
    """ALTER TABLE's docs: a volatile DEFAULT rewrites the table, NOT NULL or not."""
    sql = "SET lock_timeout = '5s';\nALTER TABLE t ADD COLUMN r float8 DEFAULT random();\n"
    assert "PG-NOTNULL-DEFAULT" in _codes(tmp_path, sql)


def test_stable_now_default_is_not_a_rewrite(tmp_path: Path) -> None:
    sql = (
        "SET lock_timeout = '5s';\n"
        "ALTER TABLE t ADD COLUMN c timestamptz NOT NULL DEFAULT now();\n"
        "ALTER TABLE t ADD COLUMN d timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP;\n"
    )
    assert "PG-NOTNULL-DEFAULT" not in _codes(tmp_path, sql)


def test_multi_line_update_without_where_is_info(tmp_path: Path) -> None:
    sql = "SET lock_timeout = '5s';\nUPDATE t SET\n  a = 1,\n  b = 2;\n"
    assert "PG-UNBOUNDED-UPDATE" in _codes(tmp_path, sql)


def test_multi_line_update_with_where_is_clean(tmp_path: Path) -> None:
    """Control: the WHERE on a later line of the statement keeps it bounded. This passed before
    the comment scanner was rewritten as well; it guards the rule's statement span."""
    sql = "SET lock_timeout = '5s';\nUPDATE t SET\n  a = 1\nWHERE id = 5;\n"
    assert "PG-UNBOUNDED-UPDATE" not in _codes(tmp_path, sql)


def test_quoted_identifiers_are_checked(tmp_path: Path) -> None:
    sql = (
        "SET lock_timeout = '5s';\n"
        'ALTER TABLE t ALTER COLUMN "createdAt" TYPE timestamptz;\n'
        'UPDATE "Users" SET active = true;\n'
    )
    codes = _codes(tmp_path, sql)
    assert "PG-COLUMN-RETYPE" in codes
    assert "PG-UNBOUNDED-UPDATE" in codes


def test_set_local_lock_timeout_counts(tmp_path: Path) -> None:
    """SET's synopsis: SET [ SESSION | LOCAL ] configuration_parameter."""
    sql = "SET LOCAL lock_timeout = '5s';\nSELECT 1;\n"
    assert "PG-MISSING-LOCKTIMEOUT" not in _codes(tmp_path, sql)


def test_docstring_carries_no_dated_claim_about_other_projects() -> None:
    mod = _load_script_module()
    doc = mod.__doc__ or ""
    assert "paywalled" not in doc
    assert "2025" not in doc


def _run_cli(tmp_path: Path, *files: tuple[str, str]) -> tuple[int, dict[str, object], str]:
    migrations = tmp_path / "migrations"
    migrations.mkdir()
    for name, sql in files:
        (migrations / name).write_text(sql, encoding="utf-8")
    report = tmp_path / "r.json"
    result = run_script(SCRIPT_PATH, "--path", str(migrations), "--json-report", str(report))
    payload: dict[str, object] = json.loads(report.read_text(encoding="utf-8"))
    return result.returncode, payload, result.stdout + result.stderr


def test_comment_markers_inside_string_literals_are_text(tmp_path: Path) -> None:
    """A `/*` inside a quoted string starts no comment: read as one, it hid the CREATE INDEX
    between it and the `*/` of a later string."""
    sql = "SET lock_timeout = '5s';\nSELECT '/*';\nCREATE INDEX i ON t (c);\nSELECT '*/';\n"
    rc, payload, _ = _run_cli(tmp_path, ("V001.sql", sql))
    assert rc == 1
    assert payload["counts"]["findings_page"] == 1  # type: ignore[index]


def test_a_finding_after_a_block_comment_has_its_own_line_number(tmp_path: Path) -> None:
    sql = "SET lock_timeout = '5s';\n/* one\ntwo\nthree */\nCREATE INDEX i ON t (c);\n"
    rc, _, output = _run_cli(tmp_path, ("V001.sql", sql))
    assert rc == 1
    assert "V001.sql:5 [page] PG-INDEX-NOCONCURRENT" in output


def test_a_directory_with_no_sql_files_is_status_two(tmp_path: Path) -> None:
    """Nothing was checked, so the run cannot report a clean result."""
    rc, payload, _ = _run_cli(tmp_path, ("README.md", "notes"))
    assert rc == 2
    assert payload["status"] == "failure"


def test_an_unreadable_file_is_status_two_after_the_others(tmp_path: Path) -> None:
    migrations = tmp_path / "migrations"
    migrations.mkdir()
    (migrations / "V001.sql").write_text("CREATE INDEX i ON t (c);\n", encoding="utf-8")
    locked = migrations / "V002.sql"
    locked.write_text("SELECT 1;\n", encoding="utf-8")
    locked.chmod(0)
    report = tmp_path / "r.json"
    result = run_script(SCRIPT_PATH, "--path", str(migrations), "--json-report", str(report))
    locked.chmod(0o644)
    payload = json.loads(report.read_text(encoding="utf-8"))
    assert result.returncode == 2
    assert payload["counts"]["findings_page"] == 1
    assert any("V002.sql" in e for e in payload["errors"])


def test_dollar_quoted_bodies_are_text(tmp_path: Path) -> None:
    """A quote inside a dollar-quoted body opens no string. The old comment stripper tracked no
    quotes at all and passed this too; it guards the scanner's dollar-quote handling, without
    which the stray quote would swallow the rest of the file."""
    sql = (
        "SET lock_timeout = '5s';\n"
        "CREATE FUNCTION f() RETURNS text AS $body$ SELECT 'don''t' || $body$ LANGUAGE sql;\n"
        "CREATE FUNCTION g() RETURNS text AS $$ it's $$ LANGUAGE sql;\n"
        "CREATE INDEX i ON t (c);\n"
    )
    rc, _, output = _run_cli(tmp_path, ("V001.sql", sql))
    assert rc == 1
    assert "V001.sql:4 [page] PG-INDEX-NOCONCURRENT" in output


# What --help and the header promise at the command line, as a user runs it.

_TICKET_ONLY = "SET lock_timeout = '5s';\nALTER TABLE legacy DROP COLUMN deprecated;\n"
_INFO_ONLY = "CREATE INDEX CONCURRENTLY idx ON t (c);\n"


def _cli(tmp_path: Path, *args: str) -> tuple[int, dict[str, object], str]:
    report = tmp_path / "r.json"
    result = run_script(SCRIPT_PATH, *args, "--json-report", str(report))
    payload: dict[str, object] = json.loads(report.read_text(encoding="utf-8"))
    return result.returncode, payload, result.stdout + result.stderr


def _counts_of(payload: dict[str, object]) -> dict[str, object]:
    counts = payload["counts"]
    assert isinstance(counts, dict)
    return counts  # type: ignore[return-value]


def test_a_ticket_finding_fails_fail_on_ticket_and_passes_the_default_page(tmp_path: Path) -> None:
    (tmp_path / "V001.sql").write_text(_TICKET_ONLY, encoding="utf-8")
    rc, payload, _ = _cli(tmp_path, "--path", str(tmp_path))
    assert rc == 0
    assert _counts_of(payload)["findings_ticket"] == 1
    rc, payload, _ = _cli(tmp_path, "--path", str(tmp_path), "--fail-on", "ticket")
    assert rc == 1
    assert payload["status"] == "failure"


def test_an_info_finding_fails_only_fail_on_info(tmp_path: Path) -> None:
    (tmp_path / "V001.sql").write_text(_INFO_ONLY, encoding="utf-8")
    rc, payload, _ = _cli(tmp_path, "--path", str(tmp_path), "--fail-on", "ticket")
    assert rc == 0
    assert _counts_of(payload)["findings_info"] == 1
    rc, _, _ = _cli(tmp_path, "--path", str(tmp_path), "--fail-on", "info")
    assert rc == 1


def test_an_unknown_fail_on_is_a_usage_error(tmp_path: Path) -> None:
    (tmp_path / "V001.sql").write_text(_TICKET_ONLY, encoding="utf-8")
    result = run_script(SCRIPT_PATH, "--path", str(tmp_path), "--fail-on", "warning")
    assert result.returncode == 2


def test_a_single_file_path_is_scanned_and_its_line_is_named(tmp_path: Path) -> None:
    migration = tmp_path / "V002.sql"
    migration.write_text("SET lock_timeout = '5s';\n\nCREATE INDEX idx ON t (c);\n", "utf-8")
    rc, payload, output = _cli(tmp_path, "--path", str(migration))
    assert rc == 1
    assert _counts_of(payload)["files_scanned"] == 1
    assert f"{migration}:3 [page] PG-INDEX-NOCONCURRENT" in output


def test_only_sql_files_are_scanned_any_case_of_the_suffix(tmp_path: Path) -> None:
    (tmp_path / "notes.txt").write_text("CREATE INDEX idx ON t (c);\n", encoding="utf-8")
    (tmp_path / "sub").mkdir()
    (tmp_path / "sub" / "V003.SQL").write_text(_TICKET_ONLY, encoding="utf-8")
    rc, payload, _ = _cli(tmp_path, "--path", str(tmp_path))
    assert rc == 0
    assert _counts_of(payload)["files_scanned"] == 1
    assert _counts_of(payload)["findings_page"] == 0
    assert _counts_of(payload)["findings_ticket"] == 1


def test_dry_run_scans_nothing_and_reports_dry_run(tmp_path: Path) -> None:
    (tmp_path / "V001.sql").write_text("CREATE INDEX idx ON t (c);\n", encoding="utf-8")
    rc, payload, output = _cli(tmp_path, "--path", str(tmp_path), "--dry-run")
    assert rc == 0
    assert payload["status"] == "dry-run"
    assert "would scan" in output
    assert "PG-INDEX-NOCONCURRENT" not in output


def test_page_findings_are_report_errors_and_ticket_findings_warnings(tmp_path: Path) -> None:
    (tmp_path / "V001.sql").write_text(
        "SET lock_timeout = '5s';\nCREATE INDEX idx ON t (c);\nALTER TABLE t DROP COLUMN x;\n",
        encoding="utf-8",
    )
    _, payload, _ = _cli(tmp_path, "--path", str(tmp_path))
    errors = " ".join(str(e) for e in cast("list[object]", payload["errors"]))
    warnings = " ".join(str(w) for w in cast("list[object]", payload["warnings"]))
    assert "PG-INDEX-NOCONCURRENT" in errors
    assert "PG-DROP-COLUMN" in warnings
    assert "PG-DROP-COLUMN" not in errors


@pytest.mark.parametrize(
    "args",
    [
        ["--path", "{long}"],
    ],
    ids=["path"],
)
def test_a_path_too_long_for_the_system_is_named_not_a_traceback(
    tmp_path: Path, args: list[str]
) -> None:
    # stat(2) fails with ENAMETOOLONG past NAME_MAX; Path.is_file() raises it rather than
    # answering False, and the run ended in a traceback.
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
