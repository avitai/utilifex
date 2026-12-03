#!/usr/bin/env python3
r"""Purpose: parse systemd-analyze output and surface slow boot units.

Tags: systemd, boot, performance, system
Deps-Required: systemd-analyze
Deps-Optional:
OS: linux
Status: released

Wraps the standard systemd-analyze trio:

  - `systemd-analyze time`          : overall boot phases.
  - `systemd-analyze blame`         : units sorted by activation time.
  - `systemd-analyze critical-chain`: time-critical chain of units.

Parses the output, identifies units that took longer than
`--slow-threshold` (seconds), logs the top-N slowest units and the
top of the critical chain, and emits a schema-v1 JSON report with
the total boot time, the unit counts and one warning per slow unit.
Slow units are warnings: the exit status stays 0.

Exits 2 if `--slow-threshold` is not a finite number (nan, inf),
systemd-analyze is missing, any of the three commands
fails (for example while boot is still in progress), `time` prints
no "Startup finished" line, `blame` lists no units or prints a line
that is not a time span followed by a unit name, or `critical-chain`
prints no unit or a line that is not a unit with its times. Each
command exiting 0 is not enough: what it printed must have the shape
systemd-analyze(1) gives it.

Important caveat: `blame` doesn't tell you what's *on the critical
path*: a unit can be slow because it waits on another. The
`critical-chain` output is what to act on.

Examples:
  boot-time-analyzer.py
  boot-time-analyzer.py --slow-threshold 1.0 --top 20 \
      --json-report=/var/log/boot-analysis.json
"""

from __future__ import annotations

import math
import re
import shutil
import subprocess
from dataclasses import dataclass, field
from typing import Annotated, Final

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
    name="boot-time-analyzer",
    category="system",
    help_text="Parse systemd-analyze output and surface slow boot units.",
)

DEFAULT_SLOW_THRESHOLD_S: Final = 2.0
DEFAULT_TOP: Final = 10

# Seconds per time-span unit, from systemd.time(7). systemd-analyze prints a span as words
# such as "1min 2.345s", "345ms" or "12us".
_SPAN_UNIT_SECONDS: Final[dict[str, float]] = {
    **dict.fromkeys(("usec", "us", "\u03bcs"), 1e-6),
    **dict.fromkeys(("msec", "ms"), 1e-3),
    **dict.fromkeys(("seconds", "second", "sec", "s"), 1.0),
    **dict.fromkeys(("minutes", "minute", "min", "m"), 60.0),
    **dict.fromkeys(("hours", "hour", "hr", "h"), 3600.0),
    **dict.fromkeys(("days", "day", "d"), 86400.0),
    **dict.fromkeys(("weeks", "week", "w"), 7 * 86400.0),
    **dict.fromkeys(("months", "month", "M"), 30.44 * 86400.0),
    **dict.fromkeys(("years", "year", "y"), 365.25 * 86400.0),
}
_SPAN_WORD = re.compile(r"(?P<num>\d+(?:\.\d+)?)(?P<unit>[^\d\s.]+)")
# `systemd-analyze time`: "Startup finished in 2.345s (kernel) + 5.678s (userspace) = 8.023s",
# or a single phase with no total: "Startup finished in 296ms (userspace)".
_STARTUP_LINE = re.compile(r"Startup finished in (?P<phases>.*?)(?:=(?P<total>[^=]*))?$")
# One line of `systemd-analyze critical-chain` (systemd 255, src/analyze/analyze-critical-chain.c):
# the tree, two characters a level ("│ " or "  ", "| " in ASCII), then "├─" or "└─" ("|-" or
# "`-"), then the unit, or "..." for one already shown, then "@SPAN +SPAN", "@SPAN", "+SPAN"
# (the top unit) or nothing. A span may be several words ("1min 2.345s").
_CHAIN_LINE = re.compile(
    r"(?:[│| ] )*(?:├─|└─|\|-|`-)?(?P<unit>\S+)(?: @(?P<at>[^@+]+?))?(?: \+(?P<took>[^@+]+))?"
)
# The two lines critical-chain prints first, explaining "@" and "+".
_CHAIN_EXPLANATION: Final = "The time "


class CommandError(Exception):
    """A systemd-analyze command could not run, exited non-zero, or printed an unknown shape."""


def _span_seconds(words: list[str]) -> float | None:
    """Seconds in a time span written as words ("1min", "2.345s"); None if one is not a span."""
    total = 0.0
    for word in words:
        m = _SPAN_WORD.fullmatch(word)
        if m is None or m.group("unit") not in _SPAN_UNIT_SECONDS:
            return None
        total += float(m.group("num")) * _SPAN_UNIT_SECONDS[m.group("unit")]
    return total if words else None


@dataclass(frozen=True, slots=True)
class BlameUnit:
    """One row of `systemd-analyze blame`."""

    name: str
    seconds: float


def _empty_units() -> list[BlameUnit]:
    """Typed factory for `Result.blame_units`."""
    return []


def _empty_str_list() -> list[str]:
    """Typed factory."""
    return []


@dataclass(slots=True)
class Result:
    """Aggregated parse result."""

    blame_units: list[BlameUnit] = field(default_factory=_empty_units)
    critical_chain_lines: list[str] = field(default_factory=_empty_str_list)
    total_seconds: float = 0.0


def _which(cmd: str) -> str | None:
    """Wrapper around shutil.which for clarity."""
    return shutil.which(cmd)


def _run(cmd: list[str]) -> str:
    """Run a command and return its stdout; raise CommandError if it fails."""
    try:
        proc = subprocess.run(  # noqa: S603 - argv list, no shell
            cmd,
            check=False,
            capture_output=True,
            text=True,
            timeout=10,
        )
    except (FileNotFoundError, subprocess.TimeoutExpired) as e:
        raise CommandError(f"{' '.join(cmd)}: {e}") from e
    if proc.returncode != 0:
        detail = proc.stderr.strip() or f"exit status {proc.returncode}"
        raise CommandError(f"{' '.join(cmd)} failed: {detail}")
    return proc.stdout


def _parse_blame(text: str) -> list[BlameUnit]:
    """Parse the lines of `systemd-analyze blame`; raise CommandError on any other line.

    systemd-analyze(1): blame "prints a list of all running units, ordered by the time they
    took to initialize". On a booted system that list holds units, so a blame that exits 0
    having listed none is output the run could not read, not "no slow unit".
    """
    out: list[BlameUnit] = []
    for raw in text.splitlines():
        if not raw.strip():
            continue
        words = raw.split()
        # The last word is the unit; every word before it is the time span.
        secs = _span_seconds(words[:-1])
        if secs is None:
            msg = f"systemd-analyze blame printed a line that is not a span and a unit: {raw!r}"
            raise CommandError(msg)
        out.append(BlameUnit(name=words[-1], seconds=secs))
    if not out:
        msg = "systemd-analyze blame exited 0 but listed no units"
        raise CommandError(msg)
    return sorted(out, key=lambda u: -u.seconds)


def _parse_time(text: str) -> float:
    """Total boot time from systemd-analyze time: the span after "=", or the only phase."""
    for line in text.splitlines():
        m = _STARTUP_LINE.search(line.strip())
        if m is None:
            continue
        span = m.group("total") if m.group("total") is not None else m.group("phases")
        # Drop the phase names, "(kernel)", "(userspace)" and so on.
        secs = _span_seconds(re.sub(r"\([^)]*\)", " ", span).split())
        if secs is not None:
            return secs
    msg = f"systemd-analyze time printed no 'Startup finished in' total: {text.strip()!r}"
    raise CommandError(msg)


def _is_chain_line(line: str) -> bool:
    """Whether `line` is a unit of the critical-chain tree, with times that are spans."""
    m = _CHAIN_LINE.fullmatch(line)
    if m is None:
        return False
    spans = [m.group(name) for name in ("at", "took") if m.group(name) is not None]
    return all(_span_seconds(span.split()) is not None for span in spans)


def _chain_lines(text: str) -> list[str]:
    """The tree of `systemd-analyze critical-chain`, without the lines explaining @ and +.

    Raises CommandError when a line is not a unit with its times, or when no unit is listed:
    critical-chain exits 0 having printed nothing, or only its explanation, when it has no
    unit times to show (verb_critical_chain ignores what list_dependencies returns).
    """
    lines = [ln for ln in text.splitlines() if ln.strip() and not ln.startswith(_CHAIN_EXPLANATION)]
    for line in lines:
        if not _is_chain_line(line):
            msg = f"systemd-analyze critical-chain printed a line that is not a unit: {line!r}"
            raise CommandError(msg)
    if not lines:
        msg = "systemd-analyze critical-chain exited 0 but listed no units"
        raise CommandError(msg)
    return lines


def _format_blame_table(units: list[BlameUnit], top: int) -> list[str]:
    """Pretty-print the top-N slow units."""
    head = units[:top]
    out: list[str] = []
    out.append(f"{'unit':<48} {'seconds':>10}")
    for u in head:
        out.append(f"{u.name[:46]:<48} {u.seconds:>9.3f}s")
    return out


def _analyze() -> Result:
    """Run the three systemd-analyze commands and parse them; raise CommandError."""
    time_text = _run(["systemd-analyze", "time"])
    blame_text = _run(["systemd-analyze", "blame"])
    chain_text = _run(["systemd-analyze", "critical-chain", "--no-pager"])
    return Result(
        blame_units=_parse_blame(blame_text),
        critical_chain_lines=_chain_lines(chain_text),
        total_seconds=_parse_time(time_text),
    )


def _log_result(result: Result, top: int) -> None:
    """Log the total, the slowest units and the top of the critical chain."""
    logger.info("total boot: %.3fs", result.total_seconds)
    for line in _format_blame_table(result.blame_units, top):
        logger.info("%s", line)
    logger.info("critical-chain (top of output):")
    for line in result.critical_chain_lines[:top]:
        logger.info("  %s", line)


def _record(report: Report, result: Result, slow_threshold: float) -> None:
    """Put the counts and one warning per slow unit in the report."""
    slow_units = [u for u in result.blame_units if u.seconds > slow_threshold]
    report.set_count("total_seconds_x1000", round(result.total_seconds * 1000))
    report.set_count("units_observed", len(result.blame_units))
    report.set_count("slow_units", len(slow_units))
    for u in slow_units:
        report.add_warning(f"slow unit: {u.name} took {u.seconds:.3f}s")


@app.callback(invoke_without_command=True)
def main(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    slow_threshold: Annotated[
        float,
        typer.Option(
            "--slow-threshold",
            help="Flag any unit that took longer than this many seconds.",
            min=0.0,
        ),
    ] = DEFAULT_SLOW_THRESHOLD_S,
    top: Annotated[
        int,
        typer.Option("--top", help="Top-N slow units to surface in the table.", min=1),
    ] = DEFAULT_TOP,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    show_version: ShowVersion = False,
) -> None:
    """Run systemd-analyze and surface slow units."""
    del show_version
    prepare_context(
        ctx,
        name="boot-time-analyzer",
        category="system",
        dry_run=dry_run,
        json_report=json_report,
        log_level=log_level,
    )
    cli = get_context(ctx)
    report = Report.start("boot-time-analyzer", "system")
    report.set_param("slow_threshold", slow_threshold)
    report.set_param("top", top)
    report.set_param("dry_run", cli.dry_run)

    if not math.isfinite(slow_threshold):
        # min=0.0 lets nan through, and no unit is ever slower than nan or inf.
        fail(
            report,
            f"--slow-threshold must be a finite number of seconds, got {slow_threshold}",
            json_report=cli.json_report,
        )
    if _which("systemd-analyze") is None:
        fail(
            report,
            "systemd-analyze not installed (need a systemd-based host)",
            json_report=cli.json_report,
        )

    if cli.dry_run:
        logger.info("DRY-RUN: would run systemd-analyze {time, blame, critical-chain}")
        finalize_report(report, "dry-run", 0, json_report=cli.json_report)
        return

    try:
        result = _analyze()
    except CommandError as e:
        fail(report, str(e), json_report=cli.json_report)
    _log_result(result, top)
    _record(report, result, slow_threshold)
    finalize_report(report, "success", 0, json_report=cli.json_report)


if __name__ == "__main__":
    app()
