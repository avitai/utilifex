"""Tests for `scripts/system/boot-time-analyzer.py`, through its command line.

A stand-in `systemd-analyze` first on PATH prints fixture text for each subcommand. The
shapes come from systemd-analyze(1) and from systemd 255 on a real host:

- `time`: "Startup finished in 2.584s (kernel) + 19.176s (initrd) + 47.847s (userspace) =
  1min 9.608s", and in a container a single phase with no "=": "Startup finished in 296ms
  (userspace)".
- `blame`: one unit per line, the time span first ("32.875s pmlogger.service", "23ms
  sysroot.mount"); a span may be several words ("1min 2.345s").
- `critical-chain` first prints two lines explaining "@" and "+", then a blank line.
- EXIT STATUS: "On success, 0 is returned, a non-zero failure code otherwise."
"""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any

import pytest

from script_runner import example_argvs, run_script, stand_in

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT_PATH = REPO_ROOT / "scripts" / "system" / "boot-time-analyzer.py"

TIME = "Startup finished in 1.000s (kernel) + 3.000s (userspace) = 4.000s\n"
CHAIN = (
    'The time when unit became active or started is printed after the "@" character.\n'
    'The time the unit took to start is printed after the "+" character.\n'
    "\n"
    "graphical.target @28.437s\n"
    "└─multi-user.target @28.437s\n"
)

# Prints $FIXTURES/<subcommand>; exits with $FIXTURES/<subcommand>.rc when that exists.
STAND_IN = """printf '%s\\n' "$*" >> "$FIXTURES/calls"
[ -f "$FIXTURES/$1" ] && cat "$FIXTURES/$1"
[ -f "$FIXTURES/$1.err" ] && cat "$FIXTURES/$1.err" >&2
[ -f "$FIXTURES/$1.rc" ] && exit "$(cat "$FIXTURES/$1.rc")"
exit 0
"""


def _stand_in(tmp_path: Path, *, time: str = TIME, blame: str = "", chain: str = CHAIN) -> Path:
    """Install the stand-in with these outputs; return the fixtures directory."""
    fixtures = tmp_path / "fixtures"
    fixtures.mkdir()
    for name, text in (("time", time), ("blame", blame), ("critical-chain", chain)):
        (fixtures / name).write_text(text, encoding="utf-8")
    bin_dir = tmp_path / "bin"
    stand_in(bin_dir, "systemd-analyze", STAND_IN, interpreter="/bin/sh")
    return fixtures


def _env(tmp_path: Path) -> dict[str, str]:
    """The environment that puts the stand-in first on PATH."""
    return {
        **os.environ,
        "PATH": f"{tmp_path / 'bin'}{os.pathsep}{os.environ['PATH']}",
        "FIXTURES": str(tmp_path / "fixtures"),
    }


def _run(tmp_path: Path, *args: str) -> tuple[int, dict[str, Any], str]:
    """Run the analyzer with a report; return its status, the report and its stderr."""
    report = tmp_path / "r.json"
    result = run_script(SCRIPT_PATH, *args, "--json-report", str(report), env=_env(tmp_path))
    payload: dict[str, Any] = json.loads(report.read_text(encoding="utf-8"))
    return result.returncode, payload, result.stdout + result.stderr


# Control: the old script passed this too.
def test_help_exits_zero() -> None:
    result = run_script(SCRIPT_PATH, "--help")
    assert result.returncode == 0
    assert "systemd-analyze" in result.stdout.lower()


# Control: the old script passed this too.
def test_dry_run_runs_no_subcommand(tmp_path: Path) -> None:
    fixtures = _stand_in(tmp_path, blame="1.000s a.service\n")
    code, payload, _ = _run(tmp_path, "--dry-run")
    assert code == 0
    assert payload["status"] == "dry-run"
    assert not (fixtures / "calls").exists()


# Control: the old script passed this too.
def test_a_missing_systemd_analyze_exits_2(tmp_path: Path) -> None:
    (tmp_path / "bin").mkdir()
    (tmp_path / "fixtures").mkdir()
    env = {**os.environ, "PATH": str(tmp_path / "bin")}
    report = tmp_path / "r.json"
    result = run_script(SCRIPT_PATH, "--json-report", str(report), env=env)
    assert result.returncode == 2
    assert any("systemd-analyze" in e for e in json.loads(report.read_text())["errors"])


# Control: the old script passed this too.
def test_a_failing_systemd_analyze_is_reported_as_failure(tmp_path: Path) -> None:
    fixtures = _stand_in(tmp_path)
    (fixtures / "time.err").write_text("Bootup is not yet finished.\n", encoding="utf-8")
    (fixtures / "time.rc").write_text("1", encoding="utf-8")
    code, payload, _ = _run(tmp_path)
    assert code == 2
    assert payload["status"] == "failure"
    assert any("Bootup is not yet finished" in e for e in payload["errors"])


def test_slow_units_are_those_longer_than_the_threshold(tmp_path: Path) -> None:
    # Control: the old script passed this too.
    _stand_in(tmp_path, blame="2.001s over.service\n2.000s equal.service\n")
    code, payload, _ = _run(tmp_path, "--slow-threshold", "2.0")
    assert code == 0
    assert payload["counts"]["slow_units"] == 1
    assert payload["warnings"] == ["slow unit: over.service took 2.001s"]


def test_blame_spans_of_several_words_and_units_are_read(tmp_path: Path) -> None:
    # Control: the old script read these too; the test now goes through the command line.
    blame = "  1h 2min 3.5s long.service\n       2min whole.service\n     345ms fast.service\n"
    blame += "      12us tiny.mount\n"
    _stand_in(tmp_path, blame=blame)
    code, payload, _ = _run(tmp_path, "--slow-threshold", "0")
    assert code == 0
    assert payload["counts"]["units_observed"] == 4
    assert payload["warnings"] == [
        "slow unit: long.service took 3723.500s",
        "slow unit: whole.service took 120.000s",
        "slow unit: fast.service took 0.345s",
        "slow unit: tiny.mount took 0.000s",
    ]


# Control: the old script passed this too.
def test_the_total_after_the_equals_sign_is_the_boot_time(tmp_path: Path) -> None:
    time = "Startup finished in 2.584s (kernel) + 19.176s (initrd) + 47.847s (userspace)"
    _stand_in(tmp_path, time=time + " = 1min 9.608s \n", blame="1.000s a.service\n")
    code, payload, _ = _run(tmp_path)
    assert code == 0
    assert payload["counts"]["total_seconds_x1000"] == 69608


# Control: the old script passed this too.
def test_a_single_phase_without_a_total_is_the_boot_time(tmp_path: Path) -> None:
    _stand_in(tmp_path, time="Startup finished in 296ms (userspace)\n", blame="1.000s a.service\n")
    code, payload, _ = _run(tmp_path)
    assert code == 0
    assert payload["counts"]["total_seconds_x1000"] == 296


def test_time_output_without_a_startup_line_exits_2_not_a_zero_boot(tmp_path: Path) -> None:
    _stand_in(tmp_path, time="nothing here\n", blame="1.000s a.service\n")
    code, payload, _ = _run(tmp_path)
    assert code == 2
    assert "total_seconds_x1000" not in payload["counts"]


def test_a_blame_line_that_cannot_be_read_exits_2_not_skipped(tmp_path: Path) -> None:
    _stand_in(tmp_path, blame="1.000s a.service\nheader line\n")
    code, payload, _ = _run(tmp_path)
    assert code == 2
    assert any("header line" in e for e in payload["errors"])


# systemd-analyze(1): blame "prints a list of all running units, ordered by the time they
# took to initialize"; on a booted system the list always holds units. A blame that exits 0
# having listed none was read as "0 slow units" and the run reported success.
@pytest.mark.parametrize("blame", ["", "\n", "   \n\n"], ids=["nothing", "a-blank-line", "blanks"])
def test_a_blame_listing_no_units_exits_2_not_zero_slow_units(tmp_path: Path, blame: str) -> None:
    _stand_in(tmp_path, blame=blame)
    code, payload, _ = _run(tmp_path)
    assert code == 2
    assert payload["status"] == "failure"
    assert any("systemd-analyze blame" in e and "no units" in e for e in payload["errors"])
    assert "slow_units" not in payload["counts"]


@pytest.mark.parametrize("time", ["", "\n"], ids=["nothing", "a-blank-line"])
def test_a_time_printing_nothing_exits_2(tmp_path: Path, time: str) -> None:
    _stand_in(tmp_path, time=time, blame="1.000s a.service\n")
    code, payload, _ = _run(tmp_path)
    assert code == 2
    assert any("systemd-analyze time" in e for e in payload["errors"])
    assert "total_seconds_x1000" not in payload["counts"]


# critical-chain prints the explanation, then one unit per line under a tree drawn with
# "└─"/"├─"/"│", each unit followed by "@SPAN" and "+SPAN", "@SPAN" alone, or nothing
# (systemd 255, src/analyze/analyze-critical-chain.c, list_dependencies_print).
@pytest.mark.parametrize(
    "chain",
    [
        pytest.param("", id="nothing"),
        pytest.param(
            'The time when unit became active or started is printed after the "@" character.\n'
            'The time the unit took to start is printed after the "+" character.\n\n',
            id="the-explanation-alone",
        ),
        pytest.param(CHAIN + "this is not a unit line\n", id="a-line-that-is-not-a-unit"),
        pytest.param(CHAIN + "  └─a.service @soon\n", id="a-time-that-is-not-a-span"),
        pytest.param("Bootup is not yet finished.\n", id="a-message"),
    ],
)
def test_a_critical_chain_that_is_not_a_chain_of_units_exits_2(tmp_path: Path, chain: str) -> None:
    _stand_in(tmp_path, blame="1.000s a.service\n", chain=chain)
    code, payload, _ = _run(tmp_path)
    assert code == 2
    assert payload["status"] == "failure"
    assert any("systemd-analyze critical-chain" in e for e in payload["errors"])


def test_a_critical_chain_with_long_spans_and_bare_units_is_read(tmp_path: Path) -> None:
    chain = CHAIN + "  ├─a.service @1min 2.345s +3ms\n  │ └─b.target\n    └─-.slice @1.247s\n"
    _stand_in(tmp_path, blame="1.000s a.service\n", chain=chain)
    code, payload, output = _run(tmp_path, "--log-level", "INFO")
    assert code == 0, output
    assert payload["status"] == "success"
    assert "a.service @1min 2.345s +3ms" in output


def test_the_critical_chain_explanation_is_not_logged_as_part_of_the_chain(tmp_path: Path) -> None:
    _stand_in(tmp_path, blame="1.000s a.service\n")
    code, _, output = _run(tmp_path, "--log-level", "INFO")
    assert code == 0
    assert "graphical.target @28.437s" in output
    assert "printed after the" not in output


def test_the_total_in_milliseconds_is_rounded_not_truncated(tmp_path: Path) -> None:
    # 1.001 * 1000 is 1000.999... in binary floating point; truncating it reported 1000.
    _stand_in(tmp_path, time="Startup finished in 1.001s (userspace)\n", blame="1.000s a.service\n")
    code, payload, _ = _run(tmp_path)
    assert code == 0
    assert payload["counts"]["total_seconds_x1000"] == 1001


def test_the_header_examples_paste_into_a_shell(tmp_path: Path) -> None:
    """bash, given the Examples as the module docstring renders them, runs two commands.

    A stand-in of the script's name, first on PATH, records the words bash passes it; each
    recorded command line then runs against the real script and the systemd-analyze
    stand-in, with the report under tmp_path instead of /var/log.
    """
    argvs = example_argvs(SCRIPT_PATH, tmp_path)
    report = "--json-report=/var/log/boot-analysis.json"
    assert argvs == [[], ["--slow-threshold", "1.0", "--top", "20", report]]
    _stand_in(tmp_path, blame="2.500s a.service\n")
    for recorded in argvs:
        argv = [arg.replace("/var/log/", f"{tmp_path}/") for arg in recorded]
        result = run_script(SCRIPT_PATH, *argv, env=_env(tmp_path))
        assert result.returncode == 0, result.stderr
    analysis = json.loads((tmp_path / "boot-analysis.json").read_text(encoding="utf-8"))
    assert analysis["counts"]["slow_units"] == 1


# --top only cuts a list (`units[:top]`), so any count of 1 or more is a top-N: one past every
# unit shows every unit.
@pytest.mark.parametrize("value", [2**31, 2**63, 2**64])
def test_a_top_past_every_unit_shows_every_unit(tmp_path: Path, value: int) -> None:
    _stand_in(tmp_path, blame="2.500s a.service\n1.000s b.service\n")
    rc, payload, out = _run(tmp_path, "--top", str(value))
    assert rc == 0, out
    assert "Traceback" not in out
    assert "a.service" in out
    assert "b.service" in out
    assert payload["params"]["top"] == str(value)


@pytest.mark.parametrize("value", ["-1", "0"])
def test_a_top_below_one_exits_2_naming_it(tmp_path: Path, value: str) -> None:
    _stand_in(tmp_path)
    result = run_script(SCRIPT_PATH, "--top", value, env=_env(tmp_path))
    assert result.returncode == 2
    assert "--top" in result.stderr
    assert not (tmp_path / "fixtures" / "calls").exists()


# float("nan") passes `min=0.0` (every comparison with it is false), and then no unit is ever
# slower than it: the run would report "no slow unit" from a threshold that is not a number.
@pytest.mark.parametrize("value", ["nan", "inf", "1e400"])
def test_a_slow_threshold_that_is_not_a_finite_number_exits_2(tmp_path: Path, value: str) -> None:
    _stand_in(tmp_path, blame="2.500s a.service\n")
    rc, payload, out = _run(tmp_path, "--slow-threshold", value)
    assert rc == 2
    assert "--slow-threshold" in out
    assert payload["status"] == "failure"
    assert not (tmp_path / "fixtures" / "calls").exists()
