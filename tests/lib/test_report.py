"""Tests for `utilifex.report`, the JSON-report builder."""

from __future__ import annotations

import json
from pathlib import Path

import pytest

from utilifex.files import OutputRefusedError
from utilifex.report import SCHEMA_VERSION, Report


def test_schema_version_constant_is_one() -> None:
    assert SCHEMA_VERSION == 1
    assert Report.SCHEMA_VERSION == 1


def test_to_dict_contains_all_v1_fields() -> None:
    report = Report.start("demo", "lib")
    report.set_param("src", "/from")
    report.set_count("files", 7)
    report.add_warning("careful")
    report.finalize("success", 0)
    payload = report.to_dict()
    expected_fields = {
        "schema_version",
        "name",
        "category",
        "version",
        "started_at",
        "ended_at",
        "duration_seconds",
        "exit_code",
        "status",
        "host",
        "os",
        "user",
        "log_file",
        "params",
        "counts",
        "errors",
        "warnings",
    }
    assert expected_fields.issubset(payload.keys())


def test_to_dict_param_value_is_str() -> None:
    report = Report.start("demo", "lib")
    report.set_param("count", 42)  # int input → str output for params
    report.finalize("success", 0)
    payload = report.to_dict()
    assert payload["params"] == {"count": "42"}


def test_count_value_remains_numeric() -> None:
    # A count is a whole number (docs/style.md); a ratio is refused (test_report_parity.py).
    report = Report.start("demo", "lib")
    report.set_count("files", 7)
    report.set_count("delta", -3)
    report.finalize("success", 0)
    payload = report.to_dict()
    counts = payload["counts"]
    assert counts == {"files": 7, "delta": -3}


def test_emit_writes_atomically(tmp_path: Path) -> None:
    target = tmp_path / "out.json"
    report = Report.start("demo", "lib")
    report.set_count("ok", 1)
    report.finalize("success", 0)
    report.emit(target)
    assert target.is_file()
    payload = json.loads(target.read_text(encoding="utf-8"))
    assert payload["schema_version"] == 1
    assert payload["status"] == "success"
    assert payload["counts"] == {"ok": 1}


def test_finalize_sets_status_and_exit_code() -> None:
    report = Report.start("demo", "lib")
    report.finalize("failure", 2)
    payload = report.to_dict()
    assert payload["status"] == "failure"
    assert payload["exit_code"] == 2


def test_add_error_and_warning_accumulate() -> None:
    report = Report.start("demo", "lib")
    report.add_error("boom-1")
    report.add_error("boom-2")
    report.add_warning("warn-1")
    report.finalize("partial", 1)
    payload = report.to_dict()
    assert payload["errors"] == ["boom-1", "boom-2"]
    assert payload["warnings"] == ["warn-1"]


def test_emit_refuses_a_report_path_whose_directory_does_not_exist(tmp_path: Path) -> None:
    # As report_emit in lib/bash/json.sh: a missing directory is refused, not created.
    report = Report.start("demo", "lib")
    with pytest.raises(OutputRefusedError, match="does not exist"):
        report.emit(tmp_path / "absent" / "r.json")
    assert not (tmp_path / "absent").exists()


def test_emit_refuses_a_report_path_that_is_a_directory(tmp_path: Path) -> None:
    report = Report.start("demo", "lib")
    with pytest.raises(OutputRefusedError, match="is a directory"):
        report.emit(tmp_path)
