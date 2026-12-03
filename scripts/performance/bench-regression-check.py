#!/usr/bin/env python3
r"""Purpose: gate CI on hyperfine benchmark regressions vs a baseline.

Tags: benchmark, hyperfine, regression, ci, performance
Deps-Required:
Deps-Optional:
OS: both
Status: released

Compares two files written by `hyperfine --export-json` (a frozen
baseline and a current run) command by command, on each command's
mean time, and exits 1 if any command got slower by more than
--max-pct.

Hyperfine JSON shape (the part read here; times are in seconds):

    {
      "results": [
        {"command": "rg foo", "mean": 0.123, "exit_codes": [0, 0], ...},
        {"command": "grep -r foo", "mean": 0.456, ...}
      ]
    }

Commands are matched on the literal `command` string. Every entry
must have a string `command`, listed once, a `mean` that is a
positive finite number, and `exit_codes` (which hyperfine writes for
every result) holding a 0 for each run: a mean timed over runs that
failed is the failure's time, not the command's. Anything else means
the file cannot be compared, and the run exits 2.

The baseline is the list of what is gated. A baseline command that
is missing from the current run could not be checked, so the run
exits 2; remove it from the baseline to stop gating it. A current
command with no baseline is reported as a warning, or with --strict
is refused (exit 2).

A slowdown counts as a regression only when it is above --max-pct,
above --noise-threshold-pct and longer than --noise-threshold-s, so
the measurement noise of a command of a few milliseconds cannot trip
the gate on its own.

Exit status: 0 no regression; 1 one or more regressions; 2 the files
could not be read or compared in full (with a regression as well,
the status is still 2).

Examples:
  bench-regression-check.py --baseline base.json --current cur.json
  bench-regression-check.py --baseline base.json --current cur.json \
      --max-pct 10 --strict --json-report=/tmp/regress.json
"""

from __future__ import annotations

import json
import math
from dataclasses import dataclass, field
from pathlib import Path
from typing import Annotated, Any, Final, cast

import typer

from utilifex.cli import (
    DryRun,
    JsonReport,
    LogLevel,
    ShowVersion,
    build_app,
    fail,
    finalize_report,
    get_context,
    prepare_context,
)
from utilifex.log import get_logger
from utilifex.report import Report

logger = get_logger(__name__)

app = build_app(
    name="bench-regression-check",
    category="performance",
    help_text="Compare two hyperfine JSON files; fail on regression.",
)

DEFAULT_MAX_PCT: Final = 10.0
DEFAULT_NOISE_PCT: Final = 5.0
DEFAULT_NOISE_ABS_S: Final = 0.005


@dataclass(frozen=True, slots=True)
class Thresholds:
    """The three limits a slowdown must pass to count as a regression."""

    max_pct: float
    noise_pct: float
    noise_abs_s: float


@dataclass(frozen=True, slots=True)
class Comparison:
    """One paired comparison of baseline vs current."""

    command: str
    baseline_s: float
    current_s: float
    delta_s: float
    delta_pct: float
    is_regression: bool


def _empty_comparisons() -> list[Comparison]:
    """Typed factory for `Result.comparisons`."""
    return []


def _empty_str_list() -> list[str]:
    """Typed factory for `Result.missing_baseline` / `missing_current`."""
    return []


@dataclass(slots=True)
class Result:
    """Aggregate report."""

    comparisons: list[Comparison] = field(default_factory=_empty_comparisons)
    missing_baseline: list[str] = field(default_factory=_empty_str_list)
    missing_current: list[str] = field(default_factory=_empty_str_list)


def _check_exit_codes(path: Path, command: str, exit_codes: object) -> None:
    """Raise ValueError unless every timed run of `command` exited 0.

    hyperfine's BenchmarkResult (src/benchmark/benchmark_result.rs, v1.19.0) writes
    `exit_codes`, "Exit codes of all command invocations", in every result, null for a run a
    signal ended. A run that failed (kept with --ignore-failure) timed the failure, not the
    command, so a mean that holds one is not compared: a command failing fast read as faster.
    """
    if not isinstance(exit_codes, list) or not exit_codes:
        msg = f"{path}: {command!r} has no list of exit_codes: no run is known to have succeeded"
        raise ValueError(msg)
    codes = cast("list[object]", exit_codes)
    if any(isinstance(code, bool) or code != 0 or not isinstance(code, int) for code in codes):
        msg = f"{path}: {command!r} has runs that did not exit 0 (exit_codes {codes!r})"
        raise ValueError(msg)


def _entry_mean(path: Path, index: int, entry: object) -> tuple[str, float]:
    """Return `(command, mean)` of one `results` entry, or raise ValueError naming it."""
    if not isinstance(entry, dict):
        msg = f"{path}: results[{index}] is not an object"
        raise ValueError(msg)
    entry_dict = cast("dict[str, Any]", entry)
    command = entry_dict.get("command")
    if not isinstance(command, str):
        msg = f"{path}: results[{index}] has no string 'command'"
        raise ValueError(msg)
    mean = entry_dict.get("mean")
    # bool is an int subclass; hyperfine never writes one as a time.
    if isinstance(mean, bool) or not isinstance(mean, int | float):
        msg = f"{path}: {command!r} has no numeric 'mean'"
        raise ValueError(msg)
    if not math.isfinite(mean) or mean <= 0:
        msg = f"{path}: {command!r} mean {mean!r} is not a positive number of seconds"
        raise ValueError(msg)
    _check_exit_codes(path, command, entry_dict.get("exit_codes"))
    return command, float(mean)


def _load_hyperfine_json(path: Path) -> dict[str, float]:
    """Return {command: mean_seconds}, or raise ValueError for anything not comparable."""
    raw = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(raw, dict):
        msg = f"{path}: expected hyperfine JSON object at top level"
        raise ValueError(msg)
    results_raw = cast("dict[str, Any]", raw).get("results")
    if not isinstance(results_raw, list) or not results_raw:
        msg = f"{path}: missing, empty or non-list 'results'"
        raise ValueError(msg)
    out: dict[str, float] = {}
    for index, entry in enumerate(cast("list[Any]", results_raw)):
        command, mean = _entry_mean(path, index, entry)
        if command in out:
            msg = f"{path}: {command!r} is listed twice, so it cannot be matched"
            raise ValueError(msg)
        out[command] = mean
    return out


def _compare(baseline: dict[str, float], current: dict[str, float], limits: Thresholds) -> Result:
    """Compare every command both files hold; list the ones only one file holds."""
    out = Result()
    for cmd, cur in current.items():
        if cmd not in baseline:
            out.missing_baseline.append(cmd)
            continue
        base = baseline[cmd]
        delta = cur - base
        pct = (delta / base) * 100.0
        is_regress = pct > limits.max_pct and pct > limits.noise_pct and delta > limits.noise_abs_s
        out.comparisons.append(Comparison(cmd, base, cur, delta, pct, is_regress))
    out.missing_current = [cmd for cmd in baseline if cmd not in current]
    return out


def _format_table(result: Result) -> list[str]:
    """Produce a human-readable summary."""
    lines: list[str] = [f"{'command':<60} {'baseline':>10} {'current':>10} {'delta':>10}"]
    for c in sorted(result.comparisons, key=lambda x: -x.delta_pct):
        marker = "!" if c.is_regression else " "
        lines.append(
            f"{marker} {c.command[:58]:<58} {c.baseline_s * 1000:>9.2f}ms "
            f"{c.current_s * 1000:>9.2f}ms {c.delta_pct:>9.2f}%",
        )
    return lines


def _check_thresholds(report: Report, limits: Thresholds, json_report: Path | None) -> None:
    """Exit 2 unless every threshold is a finite number of zero or more."""
    for name, value in (
        ("--max-pct", limits.max_pct),
        ("--noise-threshold-pct", limits.noise_pct),
        ("--noise-threshold-s", limits.noise_abs_s),
    ):
        if not math.isfinite(value) or value < 0:
            fail(
                report,
                f"{name} must be a number of 0 or more, got {value}",
                json_report=json_report,
            )


def _load_both(
    report: Report, baseline: Path, current: Path, json_report: Path | None
) -> tuple[dict[str, float], dict[str, float]]:
    """Read both files, or exit 2 naming the one that could not be read."""
    try:
        return _load_hyperfine_json(baseline), _load_hyperfine_json(current)
    except (ValueError, OSError) as e:
        # json.JSONDecodeError and UnicodeDecodeError are ValueErrors.
        fail(report, f"could not read hyperfine JSON: {e}", json_report=json_report)


def _record(report: Report, result: Result, *, strict: bool) -> int:
    """Put the result in the report and return the exit status it calls for."""
    regressions = [c for c in result.comparisons if c.is_regression]
    report.set_count("commands_compared", len(result.comparisons))
    report.set_count("regressions", len(regressions))
    report.set_count("missing_baseline", len(result.missing_baseline))
    report.set_count("missing_current", len(result.missing_current))
    for r in regressions:
        report.add_error(
            f"regression {r.command!r}: {r.baseline_s * 1000:.1f}ms -> "
            f"{r.current_s * 1000:.1f}ms ({r.delta_pct:+.1f}%)",
        )
    incomplete = [
        f"{cmd!r} is in the baseline but not the current run" for cmd in result.missing_current
    ]
    for cmd in result.missing_baseline:
        message = f"{cmd!r} is in the current run but not the baseline"
        if strict:
            incomplete.append(f"--strict: {message}")
        else:
            report.add_warning(message)
            logger.warning("%s", message)
    for message in incomplete:
        report.add_error(message)
        logger.error("%s", message)
    if incomplete:
        return 2
    return 1 if regressions else 0


@app.callback(invoke_without_command=True)
def main(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    baseline: Annotated[
        Path,
        typer.Option("--baseline", "-b", help="Frozen-good hyperfine JSON."),
    ] = Path("baseline.json"),
    current: Annotated[
        Path,
        typer.Option("--current", "-c", help="Current run's hyperfine JSON."),
    ] = Path("current.json"),
    max_pct: Annotated[
        float,
        typer.Option("--max-pct", help="Fail if any command got slower by more than this percent."),
    ] = DEFAULT_MAX_PCT,
    noise_pct: Annotated[
        float,
        typer.Option(
            "--noise-threshold-pct",
            help="A slowdown of this percent or less is noise (default: 5).",
        ),
    ] = DEFAULT_NOISE_PCT,
    noise_abs_s: Annotated[
        float,
        typer.Option(
            "--noise-threshold-s",
            help="A slowdown of this many seconds or less is noise (default: 0.005).",
        ),
    ] = DEFAULT_NOISE_ABS_S,
    strict: Annotated[
        bool,
        typer.Option(
            "--strict/--no-strict",
            help="Refuse (exit 2) a current command with no baseline counterpart.",
        ),
    ] = False,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    show_version: ShowVersion = False,
) -> None:
    """Compare two hyperfine JSON files; fail on regression."""
    del show_version
    prepare_context(
        ctx,
        name="bench-regression-check",
        category="performance",
        dry_run=dry_run,
        json_report=json_report,
        log_level=log_level,
    )
    cli = get_context(ctx)
    report = Report.start("bench-regression-check", "performance")
    limits = Thresholds(max_pct, noise_pct, noise_abs_s)
    for key, value in (
        ("baseline", baseline),
        ("current", current),
        ("max_pct", max_pct),
        ("noise_pct", noise_pct),
        ("noise_abs_s", noise_abs_s),
        ("strict", strict),
        ("dry_run", cli.dry_run),
    ):
        report.set_param(key, value)
    _check_thresholds(report, limits, cli.json_report)
    base_map, cur_map = _load_both(report, baseline, current, cli.json_report)

    if cli.dry_run:
        logger.info(
            "DRY-RUN: would compare %d baseline command(s) vs %d current command(s)",
            len(base_map),
            len(cur_map),
        )
        finalize_report(report, "dry-run", 0, json_report=cli.json_report)
        return

    result = _compare(base_map, cur_map, limits)
    for line in _format_table(result):
        logger.info("%s", line)
    rc = _record(report, result, strict=strict)
    if rc == 1:
        logger.error("regression(s) above %.1f%%", max_pct)
    finalize_report(report, "success" if rc == 0 else "failure", rc, json_report=cli.json_report)
    if rc != 0:
        raise typer.Exit(code=rc)


if __name__ == "__main__":
    app()
