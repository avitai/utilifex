#!/usr/bin/env python3
r"""Purpose: count error-pattern matches in journalctl or a log file and alert on a threshold.

Tags: logs, monitoring, journalctl
Deps-Required:
Deps-Optional: journalctl
OS: linux
Status: released

Reads a log source (journalctl or a regular file), counts the lines that match each
user-supplied regex, and emits an alert (a JSON line on stdout, a warning on stderr)
for a pattern whose count reaches its threshold.

Two modes:

  --once          read what the source holds now, count every match in it, and alert
                  for each pattern whose total reaches its threshold; exit 1 if any
                  did. There is no time window: lines are not timed by their own
                  timestamps, so narrow the input instead (journalctl --since, or a
                  file that holds the period you mean). Designed for cron polling.
  --follow        keep reading new lines and alert when a pattern's matches within the
                  last --window seconds (default 60), timed as they arrive, reach its
                  threshold; at most one alert per pattern per 60 seconds. Runs until
                  interrupted. A file is read from its end; a rotated or truncated
                  file is not reopened (use --journalctl, or `tail -F` into a file).

Source can be either:

  --journalctl [UNIT]    `journalctl --no-pager --output=cat` (--unit UNIT narrows to one
                         systemd unit; an empty UNIT reads every unit). Linux only.
  --file PATH            a regular log file (--since is for --journalctl only).

Patterns: `--pattern NAME=REGEX[:THRESHOLD]`, repeated, each NAME once. THRESHOLD is a
whole number of 1 or more (default 1). The last `:DIGITS` is read as the threshold, so a
regex that itself ends in `:DIGITS` needs an explicit threshold: `port=port:443:1`.
--window is at most 62135596800 seconds, the time from 0001-01-01 to 1970-01-01.

Exit status: 0 no alert; 1 an alert; 2 the source could not be read in full (a missing
or unreadable file, a journalctl that failed, a --follow journal stream that ended) or
an argument is wrong; 130 interrupted.

Examples:
  log-anomaly-watcher.py --file /var/log/syslog --once \
      --pattern oom='Out of memory':1 \
      --pattern segv='SIGSEGV|segfault':1
  log-anomaly-watcher.py --journalctl nginx --follow --window 30 \
      --pattern errors='\[error\]':10
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import time
from collections import deque
from collections.abc import Callable, Iterable, Iterator
from dataclasses import dataclass, field
from datetime import timedelta
from pathlib import Path
from typing import Annotated, Final

import typer

from utilifex.cli import (
    MAX_DAYS_AGO,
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
    name="log-anomaly-watcher",
    category="development",
    help_text="Count error-pattern matches in a log and alert on a threshold.",
)

DEFAULT_WINDOW_S: Final = 60
# The window reaches back from now in float seconds (`now - window`): as far back as the
# library lets an age option go. Past float range the subtraction raised OverflowError.
MAX_WINDOW_S: Final = int(timedelta(days=MAX_DAYS_AGO).total_seconds())
DEFAULT_THRESHOLD: Final = 1
ALERT_COOLDOWN_S: Final = 60
THRESHOLD_RE: Final = re.compile(r"^(?P<regex>.*):(?P<threshold>[0-9]+)$", re.DOTALL)


class SourceError(Exception):
    """The log source could not be read in full."""


@dataclass(frozen=True, slots=True)
class PatternSpec:
    """One alert rule."""

    name: str
    regex: re.Pattern[str]
    threshold: int


def _empty_float_deque() -> deque[float]:
    """Typed factory for `PatternState.hits`."""
    return deque()


@dataclass(slots=True)
class PatternState:
    """A pattern's matches: times of the recent ones (--follow), the total, the first line."""

    spec: PatternSpec
    hits: deque[float] = field(default_factory=_empty_float_deque)
    total_seen: int = 0
    last_alert_at: float | None = None
    sample: str = ""


def _parse_pattern_arg(raw: str) -> PatternSpec:
    """Parse `name=regex[:threshold]` into a `PatternSpec`; ValueError names what is wrong."""
    name, sep, rest = raw.partition("=")
    name = name.strip()
    if not sep or not name:
        raise ValueError(f"--pattern must be 'name=regex[:threshold]', got: {raw!r}")
    regex_str, threshold = rest, DEFAULT_THRESHOLD
    match = THRESHOLD_RE.match(rest)
    if match:
        regex_str, threshold = match["regex"], int(match["threshold"])
    if threshold < 1:
        raise ValueError(f"--pattern {name}: the threshold must be 1 or more, got {threshold}")
    try:
        compiled = re.compile(regex_str)
    except re.error as e:
        raise ValueError(f"--pattern {name}: invalid regex: {e}") from e
    return PatternSpec(name=name, regex=compiled, threshold=threshold)


def _emit_alert(state: PatternState, hits: int, line: str, window_s: int | None) -> None:
    """Write one alert as a JSON line on stdout and a warning on the log."""
    alert: dict[str, object] = {
        "pattern": state.spec.name,
        "threshold": state.spec.threshold,
        "hits": hits,
        "sample_line": line[:512],
    }
    if window_s is not None:
        alert["window_seconds"] = window_s
        alert["ts"] = time.time()
    within = f" within {window_s}s" if window_s is not None else ""
    logger.warning("ALERT: %s %d>=%d%s", state.spec.name, hits, state.spec.threshold, within)
    sys.stdout.write(json.dumps(alert, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def _count_once(lines: Iterable[str], states: dict[str, PatternState]) -> int:
    """Count every match in `lines`; alert once per pattern whose total reaches its threshold."""
    for line in lines:
        for st in states.values():
            if st.spec.regex.search(line):
                st.total_seen += 1
                st.sample = st.sample or line
    alerts = 0
    for st in states.values():
        if st.total_seen >= st.spec.threshold:
            _emit_alert(st, st.total_seen, st.sample, None)
            alerts += 1
    return alerts


def _watch(lines: Iterable[str], states: dict[str, PatternState], window_s: int) -> int:
    """Alert when a pattern's matches within the last `window_s` seconds reach its threshold."""
    alerts = 0
    for line in lines:
        now = time.time()
        for st in states.values():
            if not st.spec.regex.search(line):
                continue
            st.hits.append(now)
            st.total_seen += 1
            while st.hits and st.hits[0] < now - window_s:
                st.hits.popleft()
            cooled = st.last_alert_at is None or now - st.last_alert_at >= ALERT_COOLDOWN_S
            if len(st.hits) >= st.spec.threshold and cooled:
                _emit_alert(st, len(st.hits), line, window_s)
                st.last_alert_at = now
                alerts += 1
    return alerts


def _read_journal(
    unit: str | None, follow: bool, since: str | None, consume: Callable[[Iterable[str]], int]
) -> int:
    """Feed journalctl's lines to `consume`; SourceError when journalctl fails or stops."""
    if shutil.which("journalctl") is None:
        raise SourceError("journalctl is not installed")
    cmd = ["journalctl", "--no-pager", "--output=cat"]
    if follow:
        cmd.append("--follow")
    if since:
        cmd.extend(["--since", since])
    if unit:
        cmd.extend(["--unit", unit])
    # journalctl's own messages (a bad --since, a journal it may not read) reach stderr as they are.
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, text=True, errors="replace")  # noqa: S603 - argv list, no shell
    if proc.stdout is None:  # pragma: no cover - stdout=PIPE always gives a pipe
        raise SourceError("journalctl gave no output pipe")
    try:
        alerts = consume(line.rstrip("\n") for line in proc.stdout)
    finally:
        if proc.poll() is None:
            proc.terminate()
    rc = proc.wait()
    if rc != 0:
        raise SourceError(f"journalctl exited {rc}")
    if follow:
        raise SourceError("the journalctl --follow stream ended; the journal is no longer read")
    return alerts


def _file_lines(path: Path, follow: bool) -> Iterator[str]:
    """The file's lines; with `follow`, the lines appended from now on, forever."""
    with path.open("r", encoding="utf-8", errors="replace") as fh:
        if not follow:
            for line in fh:
                yield line.rstrip("\n")
            return
        fh.seek(0, os.SEEK_END)
        while True:
            line = fh.readline()
            if not line:
                time.sleep(0.5)
                continue
            yield line.rstrip("\n")


def _read_file(path: Path, consume: Callable[[Iterable[str]], int], follow: bool) -> int:
    """Feed the file's lines to `consume`; SourceError when it cannot be read."""
    if not path.is_file():
        raise SourceError(f"file does not exist: {path}")
    try:
        return consume(_file_lines(path, follow))
    except OSError as e:
        raise SourceError(f"cannot read {path}: {e.strerror or e}") from e


@dataclass(frozen=True, slots=True)
class Options:
    """The validated command line."""

    journal_unit: str | None
    file: Path | None
    follow: bool
    window_s: int
    since: str | None


def _validate(
    journalctl: str | None,
    file: Path | None,
    pattern: list[str],
    window: int | None,
    once: bool,
    since: str | None,
) -> list[PatternSpec]:
    """Check the arguments; ValueError names the first wrong one."""
    if (journalctl is None) == (file is None):
        raise ValueError("exactly one of --journalctl or --file is required")
    if not pattern:
        raise ValueError("at least one --pattern is required")
    if once and window is not None:
        raise ValueError("--window applies to --follow; --once counts the whole input")
    if since is not None and journalctl is None:
        raise ValueError("--since applies to --journalctl; narrow a --file to the period instead")
    specs = [_parse_pattern_arg(p) for p in pattern]
    names = [s.name for s in specs]
    for name in names:
        if names.count(name) > 1:
            raise ValueError(f"--pattern {name} is given twice; each name keys its own count")
    return specs


def _run_source(opts: Options, states: dict[str, PatternState]) -> int:
    """Read the source in the chosen mode; return the number of alerts."""

    def consume(lines: Iterable[str]) -> int:
        if opts.follow:
            return _watch(lines, states, opts.window_s)
        return _count_once(lines, states)

    if opts.file is not None:
        return _read_file(opts.file, consume, opts.follow)
    return _read_journal(opts.journal_unit or None, opts.follow, opts.since, consume)


@app.callback(invoke_without_command=True)
def main(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    journalctl: Annotated[
        str | None,
        typer.Option(
            "--journalctl",
            help="Use journalctl as the source; a unit name narrows it, '' reads every unit.",
            metavar="UNIT",
        ),
    ] = None,
    file: Annotated[
        Path | None,
        typer.Option("--file", help="Read a regular log file."),
    ] = None,
    pattern: Annotated[
        list[str] | None,
        typer.Option(
            "--pattern",
            help="Alert rule: name=regex[:threshold]. Pass repeatedly.",
        ),
    ] = None,
    window: Annotated[
        int | None,
        typer.Option(
            "--window",
            help=f"--follow only: window in seconds (default {DEFAULT_WINDOW_S}).",
            min=1,
            max=MAX_WINDOW_S,
        ),
    ] = None,
    once: Annotated[
        bool,
        typer.Option(
            "--once/--follow",
            help="Count every match in the input now, or keep reading and alert on a rate.",
        ),
    ] = True,
    since: Annotated[
        str | None,
        typer.Option("--since", help="journalctl --since: only entries after this time."),
    ] = None,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    show_version: ShowVersion = False,
) -> None:
    """Count error-pattern matches in a log and alert on a threshold."""
    del show_version
    prepare_context(
        ctx,
        name="log-anomaly-watcher",
        category="development",
        dry_run=dry_run,
        json_report=json_report,
        log_level=log_level,
    )
    cli = get_context(ctx)
    report = Report.start("log-anomaly-watcher", "development")
    patterns = pattern or []
    report.set_param("source_journalctl", journalctl or "")
    report.set_param("source_file", str(file) if file else "")
    report.set_param("once", once)
    report.set_param("window_seconds", window or "")
    report.set_param("pattern_count", len(patterns))
    try:
        specs = _validate(journalctl, file, patterns, window, once, since)
    except ValueError as e:
        fail(report, str(e), json_report=cli.json_report)
    opts = Options(journalctl, file, not once, window or DEFAULT_WINDOW_S, since)
    if cli.dry_run:
        source = "journalctl" if file is None else str(file)
        logger.info("DRY-RUN: would read %s with %d patterns", source, len(specs))
        finalize_report(report, "dry-run", 0, json_report=cli.json_report)
        return
    states = {s.name: PatternState(spec=s) for s in specs}
    try:
        alerts = _run_source(opts, states)
    except SourceError as e:
        fail(report, str(e), json_report=cli.json_report)
    for st in states.values():
        report.set_count(f"hits_{st.spec.name}", st.total_seen)
    report.set_count("alerts", alerts)
    logger.info("summary: %d alerts across %d pattern(s)", alerts, len(specs))
    if alerts:
        finalize_report(report, "failure", 1, json_report=cli.json_report)
        raise typer.Exit(code=1)
    finalize_report(report, "success", 0, json_report=cli.json_report)


if __name__ == "__main__":
    app()
