"""Tests for `scripts/performance/bench-regression-check.py`, through its command line.

The input is the file `hyperfine --export-json` writes. hyperfine(1), v1.19.0: "Export the
timing summary statistics and timings of individual runs as JSON to the given FILE. The output
time unit is always seconds." Each entry of its `results` list is a `BenchmarkResult`
(src/benchmark/benchmark_result.rs): `command`, `mean`, `stddev` (absent with one run, so
`null`), `median`, `user`, `system`, `min`, `max`, `times`, `exit_codes`.
"""

from __future__ import annotations

import json
from pathlib import Path
from typing import Any

import pytest

from script_runner import example_argvs, run_script

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT_PATH = REPO_ROOT / "scripts" / "performance" / "bench-regression-check.py"


def _entry(command: str, mean: object) -> dict[str, Any]:
    """One hyperfine result entry with every field v1.19.0 writes."""
    return {
        "command": command,
        "mean": mean,
        "stddev": None,
        "median": mean,
        "user": 0.0,
        "system": 0.0,
        "min": mean,
        "max": mean,
        "times": [mean],
        "exit_codes": [0],
    }


def _write(path: Path, *pairs: tuple[str, object]) -> Path:
    """Write a hyperfine export holding one entry per (command, mean) pair."""
    path.write_text(json.dumps({"results": [_entry(c, m) for c, m in pairs]}), encoding="utf-8")
    return path


def _run(tmp_path: Path, base: Path, cur: Path, *extra: str) -> tuple[int, dict[str, Any]]:
    """Run the check with a report and return its exit status and the report."""
    report = tmp_path / "r.json"
    result = run_script(
        SCRIPT_PATH,
        "--baseline",
        str(base),
        "--current",
        str(cur),
        *extra,
        "--json-report",
        str(report),
    )
    payload: dict[str, Any] = json.loads(report.read_text(encoding="utf-8"))
    return result.returncode, payload


def test_help_exits_zero() -> None:
    result = run_script(SCRIPT_PATH, "--help")
    assert result.returncode == 0
    assert "--baseline" in result.stdout


def test_a_missing_baseline_file_exits_2(tmp_path: Path) -> None:
    cur = _write(tmp_path / "c.json", ("foo", 0.1))
    code, payload = _run(tmp_path, tmp_path / "missing.json", cur)
    assert code == 2
    assert payload["status"] == "failure"


def test_a_change_under_max_pct_exits_0(tmp_path: Path) -> None:
    base = _write(tmp_path / "b.json", ("foo", 0.100))
    cur = _write(tmp_path / "c.json", ("foo", 0.101))
    code, payload = _run(tmp_path, base, cur, "--max-pct", "10")
    assert code == 0
    assert payload["counts"]["commands_compared"] == 1
    assert payload["counts"]["regressions"] == 0


def test_a_slowdown_over_max_pct_exits_1_and_names_the_command(tmp_path: Path) -> None:
    base = _write(tmp_path / "b.json", ("foo", 0.100))
    cur = _write(tmp_path / "c.json", ("foo", 0.500))
    code, payload = _run(tmp_path, base, cur, "--max-pct", "10")
    assert code == 1
    assert payload["counts"]["regressions"] == 1
    assert any("'foo'" in e and "+400.0%" in e for e in payload["errors"])


def test_a_slowdown_under_the_absolute_noise_floor_is_not_a_regression(tmp_path: Path) -> None:
    # +8% is over --max-pct 5, but 0.4 ms is under the 5 ms --noise-threshold-s.
    base = _write(tmp_path / "b.json", ("foo", 0.005))
    cur = _write(tmp_path / "c.json", ("foo", 0.0054))
    code, payload = _run(tmp_path, base, cur, "--max-pct", "5")
    assert code == 0
    assert payload["counts"]["regressions"] == 0


def test_a_baseline_mean_of_zero_is_refused_not_dropped(tmp_path: Path) -> None:
    # A change from 0 s to 5 s has no percentage; leaving the command out would pass the gate.
    base = _write(tmp_path / "b.json", ("foo", 0.0))
    cur = _write(tmp_path / "c.json", ("foo", 5.0))
    code, payload = _run(tmp_path, base, cur)
    assert code == 2
    assert any("'foo'" in e and "positive" in e for e in payload["errors"])


def test_a_benchmark_missing_from_the_current_run_exits_2(tmp_path: Path) -> None:
    base = _write(tmp_path / "b.json", ("foo", 0.1), ("bar", 0.1))
    cur = _write(tmp_path / "c.json", ("foo", 0.1))
    code, payload = _run(tmp_path, base, cur)
    assert code == 2
    assert payload["counts"]["missing_current"] == 1
    assert any("'bar'" in e and "current" in e for e in payload["errors"])


def test_a_benchmark_missing_from_the_current_run_exits_2_under_strict(tmp_path: Path) -> None:
    base = _write(tmp_path / "b.json", ("foo", 0.1), ("bar", 0.1))
    cur = _write(tmp_path / "c.json", ("foo", 0.1))
    code, _ = _run(tmp_path, base, cur, "--strict")
    assert code == 2


def test_a_new_command_is_a_warning_without_strict(tmp_path: Path) -> None:
    base = _write(tmp_path / "b.json", ("known", 0.100))
    cur = _write(tmp_path / "c.json", ("known", 0.101), ("brand-new", 0.050))
    code, payload = _run(tmp_path, base, cur)
    assert code == 0
    assert payload["counts"]["missing_baseline"] == 1
    assert any("'brand-new'" in w for w in payload["warnings"])


def test_strict_refuses_a_new_command_with_exit_2(tmp_path: Path) -> None:
    # A command with no baseline could not be compared: the run is incomplete, not a finding.
    base = _write(tmp_path / "b.json", ("known", 0.100))
    cur = _write(tmp_path / "c.json", ("known", 0.101), ("brand-new", 0.050))
    code, payload = _run(tmp_path, base, cur, "--strict")
    assert code == 2
    assert any("'brand-new'" in e for e in payload["errors"])


def test_a_regression_and_an_incomplete_comparison_exit_2(tmp_path: Path) -> None:
    base = _write(tmp_path / "b.json", ("foo", 0.1), ("bar", 0.1))
    cur = _write(tmp_path / "c.json", ("foo", 1.0))
    code, payload = _run(tmp_path, base, cur)
    assert code == 2
    assert payload["counts"]["regressions"] == 1


def test_an_entry_without_a_mean_is_refused_not_skipped(tmp_path: Path) -> None:
    base = tmp_path / "b.json"
    base.write_text(
        json.dumps({"results": [_entry("foo", 0.1), {"command": "bar"}]}), encoding="utf-8"
    )
    cur = _write(tmp_path / "c.json", ("foo", 0.1))
    code, payload = _run(tmp_path, base, cur)
    assert code == 2
    assert any("mean" in e for e in payload["errors"])


def test_a_mean_that_is_not_a_finite_number_is_refused(tmp_path: Path) -> None:
    # Python's json module reads the NaN token, which JSON itself does not allow.
    base = tmp_path / "b.json"
    base.write_text('{"results": [{"command": "foo", "mean": NaN}]}', encoding="utf-8")
    cur = _write(tmp_path / "c.json", ("foo", 0.1))
    code, _ = _run(tmp_path, base, cur)
    assert code == 2


def test_a_boolean_mean_is_refused(tmp_path: Path) -> None:
    base = _write(tmp_path / "b.json", ("foo", True))
    cur = _write(tmp_path / "c.json", ("foo", 0.1))
    code, _ = _run(tmp_path, base, cur)
    assert code == 2


def test_a_command_listed_twice_is_refused(tmp_path: Path) -> None:
    base = _write(tmp_path / "b.json", ("foo", 0.1), ("foo", 0.2))
    cur = _write(tmp_path / "c.json", ("foo", 0.1))
    code, payload = _run(tmp_path, base, cur)
    assert code == 2
    assert any("twice" in e for e in payload["errors"])


def test_a_file_that_is_not_a_hyperfine_export_exits_2(tmp_path: Path) -> None:
    base = tmp_path / "b.json"
    base.write_text("[]", encoding="utf-8")
    cur = _write(tmp_path / "c.json", ("foo", 0.1))
    code, _ = _run(tmp_path, base, cur)
    assert code == 2


def test_a_negative_max_pct_is_a_usage_error(tmp_path: Path) -> None:
    base = _write(tmp_path / "b.json", ("foo", 0.1))
    cur = _write(tmp_path / "c.json", ("foo", 0.1))
    result = run_script(
        SCRIPT_PATH, "--baseline", str(base), "--current", str(cur), "--max-pct", "-1"
    )
    assert result.returncode == 2


def test_a_nan_threshold_is_a_usage_error(tmp_path: Path) -> None:
    base = _write(tmp_path / "b.json", ("foo", 0.1))
    cur = _write(tmp_path / "c.json", ("foo", 0.1))
    result = run_script(
        SCRIPT_PATH, "--baseline", str(base), "--current", str(cur), "--max-pct", "nan"
    )
    assert result.returncode == 2


def test_the_header_examples_paste_into_a_shell(tmp_path: Path) -> None:
    """bash, given the Examples as the module docstring renders them, runs two commands.

    A stand-in of the script's name, first on PATH, records the words bash passes it; each
    recorded command line then runs against the real script, with base.json and cur.json in
    its working directory and the report under tmp_path.
    """
    argvs = example_argvs(SCRIPT_PATH, tmp_path)
    pair = ["--baseline", "base.json", "--current", "cur.json"]
    assert argvs == [
        pair,
        [*pair, "--max-pct", "10", "--strict", "--json-report=/tmp/regress.json"],
    ]
    _write(tmp_path / "base.json", ("sleep 0.1", 0.1))
    _write(tmp_path / "cur.json", ("sleep 0.1", 0.1))
    for recorded in argvs:
        argv = [arg.replace("=/tmp/", f"={tmp_path}/") for arg in recorded]
        result = run_script(SCRIPT_PATH, *argv, cwd=tmp_path)
        assert result.returncode == 0, result.stderr
    assert json.loads((tmp_path / "regress.json").read_text(encoding="utf-8"))["exit_code"] == 0


# hyperfine's BenchmarkResult (src/benchmark/benchmark_result.rs, v1.19.0): "/// Exit codes of
# all command invocations", `pub exit_codes: Vec<Option<i32>>`, always written (no
# skip_serializing_if), null for a run a signal ended. A run of a command that failed (with
# --ignore-failure, say) times the failure, not the command, so its mean is not compared: a
# command that failed fast would read as a speed-up.
@pytest.mark.parametrize(
    "exit_codes",
    [[0, 1], [2], [0, None], [], None, "0", [True], [0.0]],
    ids=["one-failed", "all-failed", "killed", "empty", "null", "a-string", "a-bool", "a-float"],
)
@pytest.mark.parametrize("which", ["baseline", "current"])
def test_a_run_whose_command_did_not_exit_0_is_not_compared_and_exits_2(
    tmp_path: Path, exit_codes: object, which: str
) -> None:
    failed = _entry("foo", 0.010)
    failed["exit_codes"] = exit_codes
    good = _entry("foo", 0.100)
    base_entry, cur_entry = (failed, good) if which == "baseline" else (good, failed)
    base = tmp_path / "b.json"
    cur = tmp_path / "c.json"
    base.write_text(json.dumps({"results": [base_entry]}), encoding="utf-8")
    cur.write_text(json.dumps({"results": [cur_entry]}), encoding="utf-8")
    code, payload = _run(tmp_path, base, cur)
    assert code == 2
    assert payload["status"] == "failure"
    assert any("'foo'" in e and "exit_codes" in e for e in payload["errors"])


def test_an_entry_without_exit_codes_is_refused(tmp_path: Path) -> None:
    entry = _entry("foo", 0.100)
    del entry["exit_codes"]
    base = tmp_path / "b.json"
    base.write_text(json.dumps({"results": [entry]}), encoding="utf-8")
    cur = _write(tmp_path / "c.json", ("foo", 0.100))
    code, payload = _run(tmp_path, base, cur)
    assert code == 2
    assert any("exit_codes" in e for e in payload["errors"])


def test_runs_that_all_exited_0_are_compared(tmp_path: Path) -> None:
    # Control: several runs, every one 0.
    entry = _entry("foo", 0.100)
    entry["exit_codes"] = [0, 0, 0]
    base = tmp_path / "b.json"
    base.write_text(json.dumps({"results": [entry]}), encoding="utf-8")
    cur = _write(tmp_path / "c.json", ("foo", 0.100))
    code, payload = _run(tmp_path, base, cur)
    assert code == 0
    assert payload["counts"]["commands_compared"] == 1
