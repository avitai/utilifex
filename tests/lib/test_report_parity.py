"""Schema parity test: bash `lib/bash/json.sh` vs Python `utilifex.report`.

Ensures both helpers emit JSON with the same top-level keys and the same
schema version. Both reports are emitted, parsed, and their key sets are
diffed. Any divergence fails the test, which protects the contract that
downstream consumers can read either implementation's output.
"""

from __future__ import annotations

import json
import os
import subprocess
from pathlib import Path

import pytest

from utilifex.report import SCHEMA_VERSION, Report

REPO_ROOT = Path(__file__).resolve().parents[2]
LIB_BASH = REPO_ROOT / "lib" / "bash"
EXPECTED_KEYS = frozenset(
    {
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
)
# Every test here compares a report lib/bash writes with one utilifex.report writes.
pytestmark = pytest.mark.requires("bash")


def _emit_python_report(target: Path) -> None:
    report = Report.start("parity", "lib")
    report.set_param("src", "/from")
    report.set_param("dst", "/to")
    report.set_count("files", 42)
    report.set_count("bytes", 1024)
    report.add_warning("careful")
    report.finalize("success", 0)
    report.emit(target)


def _emit_bash_report(target: Path) -> None:
    script = f"""\
set -Eeuo pipefail
. "{LIB_BASH}/portable.sh"
. "{LIB_BASH}/log.sh"
. "{LIB_BASH}/json.sh"
SCRIPT_DIR="{target.parent}"
log_init parity
report_init parity lib
report_set_param src /from
report_set_param dst /to
report_set_count files 42
report_set_count bytes 1024
report_add_warning "careful"
report_finalize success 0
report_emit "{target}"
"""
    subprocess.run(  # noqa: S603 - fixed argv, no shell injection surface
        ["bash", "-c", script],  # noqa: S607 - bash via PATH lookup is intentional
        check=True,
        capture_output=True,
        text=True,
    )


@pytest.fixture
def reports(tmp_path: Path) -> tuple[dict[str, object], dict[str, object]]:
    bash_path = tmp_path / "bash.json"
    python_path = tmp_path / "python.json"
    _emit_bash_report(bash_path)
    _emit_python_report(python_path)
    return (
        json.loads(bash_path.read_text(encoding="utf-8")),
        json.loads(python_path.read_text(encoding="utf-8")),
    )


def test_both_emit_same_top_level_keys(
    reports: tuple[dict[str, object], dict[str, object]],
) -> None:
    bash_payload, python_payload = reports
    assert set(bash_payload.keys()) == set(python_payload.keys()) == set(EXPECTED_KEYS)


def test_both_emit_schema_version_one(
    reports: tuple[dict[str, object], dict[str, object]],
) -> None:
    bash_payload, python_payload = reports
    assert bash_payload["schema_version"] == 1
    assert python_payload["schema_version"] == SCHEMA_VERSION == 1


def test_both_emit_matching_status_and_counts(
    reports: tuple[dict[str, object], dict[str, object]],
) -> None:
    bash_payload, python_payload = reports
    for field in ("name", "category", "status", "exit_code"):
        assert bash_payload[field] == python_payload[field]
    assert bash_payload["counts"] == python_payload["counts"]
    assert bash_payload["params"] == python_payload["params"]
    assert bash_payload["warnings"] == python_payload["warnings"]


def test_both_report_zero_errors_on_success(
    reports: tuple[dict[str, object], dict[str, object]],
) -> None:
    bash_payload, python_payload = reports
    assert bash_payload["errors"] == [] == python_payload["errors"]


def test_count_values_are_numeric_in_both(
    reports: tuple[dict[str, object], dict[str, object]],
) -> None:
    bash_payload, python_payload = reports
    bash_counts = bash_payload["counts"]
    python_counts = python_payload["counts"]
    assert isinstance(bash_counts, dict)
    assert isinstance(python_counts, dict)
    assert bash_counts["files"] == 42
    assert python_counts["files"] == 42
    # JSON emits ints (no quotes): `dict[str, int|float]` is preserved.
    assert isinstance(bash_counts["files"], int)
    assert isinstance(python_counts["files"], int)


def test_repo_root_resolves_correctly() -> None:
    """Sanity: REPO_ROOT must contain lib/bash/json.sh."""
    assert (LIB_BASH / "json.sh").is_file(), f"missing helper at {LIB_BASH}"
    assert os.access(LIB_BASH / "json.sh", os.R_OK)


def test_both_emit_the_mode_a_plain_redirection_gives(tmp_path: Path) -> None:
    """Under umask 022 a plain `>` writes 0644, and both writers give a report that mode."""
    previous = os.umask(0o022)
    try:
        _emit_bash_report(tmp_path / "bash.json")
        _emit_python_report(tmp_path / "python.json")
    finally:
        os.umask(previous)
    names = ("bash.json", "python.json")
    modes = {name: (tmp_path / name).stat().st_mode & 0o777 for name in names}
    assert modes == {"bash.json": 0o644, "python.json": 0o644}


# Values a report may be given that the two writers must render alike. Each is passed to both:
# to bash as the bytes of an argument, to Python as those bytes decoded the way Python decodes a
# file name or an argument (os.fsdecode: UTF-8 with surrogateescape). Bash cannot hold a NUL, so
# 0x00 is the one control character left out.
_CONTROL_CHARACTERS = [bytes([code]) for code in range(0x01, 0x20)]
_HOSTILE_VALUES: list[bytes] = [
    b'a "quoted" word',
    b"back\\slash and \\u0041",
    *[b"x" + c + b"y" for c in _CONTROL_CHARACTERS],
    b"all of them: " + b"".join(_CONTROL_CHARACTERS),
    b"del \x7f here",
    ("café " * 10000 + "end").encode(),
    b"08",
    b"-5",
    b"-0",
    b"1.50",
    b"0.5",
    b"12345678901234567890123",
    b"1e3",
    b".5",
    b"5.",
    b"+1",
    b"",
    b"caf\xe9 is latin-1",
    b"\xff\xfe",
    b"cut \xe2\x82 short",
    b"overlong \xc0\xaf slash",
    b"surrogate \xed\xa0\x80 half",
    b"\xf4\x90\x80\x80 past U+10FFFF",
    "valid € and \U0001f600".encode(),
]


def _bash_report_of(value: bytes, target: Path) -> None:
    script = f"""\
set -Eeuo pipefail
. "{LIB_BASH}/portable.sh"
. "{LIB_BASH}/log.sh"
. "{LIB_BASH}/json.sh"
report_init parity lib
report_set_param value "$1"
report_set_param "$1" key
report_add_error "$1"
report_add_warning "$1"
report_finalize success 0
report_emit "{target}"
"""
    subprocess.run(  # noqa: S603 - fixed argv, the value is an argument
        [b"bash", b"-c", script.encode(), b"parity", value],  # noqa: S607
        check=True,
        capture_output=True,
    )


def _python_report_of(value: bytes, target: Path) -> None:
    text = os.fsdecode(value)
    report = Report.start("parity", "lib")
    report.set_param("value", text)
    report.set_param(text, "key")
    report.add_error(text)
    report.add_warning(text)
    report.finalize("success", 0)
    report.emit(target)


@pytest.mark.parametrize("value", _HOSTILE_VALUES, ids=lambda v: repr(v[:24]))
def test_both_writers_render_a_hostile_value_alike(tmp_path: Path, value: bytes) -> None:
    _bash_report_of(value, tmp_path / "bash.json")
    _python_report_of(value, tmp_path / "python.json")
    bash_payload = json.loads((tmp_path / "bash.json").read_bytes())
    python_payload = json.loads((tmp_path / "python.json").read_bytes())
    for field in ("params", "errors", "warnings"):
        assert bash_payload[field] == python_payload[field], field


def _bash_count(value: bytes, target: Path) -> subprocess.CompletedProcess[bytes]:
    script = f"""\
set -Eeuo pipefail
. "{LIB_BASH}/portable.sh"
. "{LIB_BASH}/log.sh"
. "{LIB_BASH}/json.sh"
report_init parity lib
report_set_count value "$1"
report_finalize success 0
report_emit "{target}"
"""
    return subprocess.run(  # noqa: S603 - fixed argv, the value is an argument
        [b"bash", b"-c", script.encode(), b"parity", value],  # noqa: S607
        check=False,
        capture_output=True,
    )


# One canonical rule for a count in both writers: a whole number in its one spelling, within
# the 64-bit bound bash arithmetic keeps. Without it "-0", "1.50" and a 20-digit decimal would
# come out differently from the two (Python reads "1.50" as 1.5 and "-0" as 0, bash keeps the
# text).
_COUNTS_REFUSED = [
    b"-0",
    b"1.50",
    b"0.12345678901234567890",
    b"08",
    b"+1",
    b"1e3",
    b"",
    b"n/a",
    b"9223372036854775808",
    b"-9223372036854775808",
]
_COUNTS_KEPT = [(b"0", 0), (b"12", 12), (b"-5", -5), (b"9223372036854775807", 2**63 - 1)]


@pytest.mark.parametrize("value", _COUNTS_REFUSED, ids=repr)
def test_a_count_that_is_not_a_canonical_whole_number_is_refused_by_both(
    tmp_path: Path, value: bytes
) -> None:
    done = _bash_count(value, tmp_path / "bash.json")
    assert done.returncode == 2
    assert b"report_set_count value" in done.stderr
    assert not (tmp_path / "bash.json").exists()
    with pytest.raises(ValueError, match="'value'"):
        Report.start("parity", "lib").set_count("value", value.decode())


@pytest.mark.parametrize(("value", "expected"), _COUNTS_KEPT, ids=repr)
def test_a_canonical_whole_number_is_the_same_count_in_both(
    tmp_path: Path, value: bytes, expected: int
) -> None:
    done = _bash_count(value, tmp_path / "bash.json")
    assert done.returncode == 0, done.stderr
    report = Report.start("parity", "lib")
    report.set_count("value", value.decode())
    report.set_count("from_int", expected)
    bash_counts = json.loads((tmp_path / "bash.json").read_bytes())["counts"]
    assert bash_counts == {"value": expected}
    assert report.counts == {"value": expected, "from_int": expected}
    assert type(bash_counts["value"]) is int


@pytest.mark.parametrize("value", [float("nan"), float("inf"), float("-inf"), 1.5, 2.0, True])
def test_python_refuses_a_count_that_is_a_float_or_a_bool(value: float) -> None:
    with pytest.raises(ValueError, match="not a whole number"):
        Report.start("parity", "lib").set_count("value", value)  # type: ignore[arg-type]


def test_bytes_that_are_not_utf8_are_written_as_backslash_x_escapes(tmp_path: Path) -> None:
    _bash_report_of(b"caf\xe9", tmp_path / "bash.json")
    assert json.loads((tmp_path / "bash.json").read_bytes())["errors"] == ["caf\\xe9"]


def test_both_name_the_same_host_and_user(
    reports: tuple[dict[str, object], dict[str, object]],
) -> None:
    bash_payload, python_payload = reports
    assert bash_payload["host"] == python_payload["host"] != ""
    assert bash_payload["user"] == python_payload["user"]
