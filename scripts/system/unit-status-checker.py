#!/usr/bin/env python3
r"""Purpose: verify systemd units are in the expected state; exit 1 if not.

Tags: systemd, healthcheck, monitoring, system, post-deploy
Deps-Required: systemctl
Deps-Optional:
OS: linux
Status: released

Takes a list of unit names (CLI repeatable `--unit`, or one per
line via `--units-file`) and runs `systemctl show` against each
to capture the canonical state fields:

  - ActiveState (active / inactive / failed / activating / ...)
  - SubState   (running / dead / exited / waiting / failed / ...)
  - LoadState  (loaded / not-found / masked / error / ...)
  - Result     (success / exit-code / signal / oom-kill / ...)
  - ExecMainStatus  (last exec exit code; services only)

A unit fails the check when its `ActiveState` is not
`--expected-state` (default: 'active') or its `LoadState` is not
`loaded`: a unit that is not loaded is not the unit asked about.
`--expected-state` must be one of the active states this host's
systemctl lists under `systemctl --state=help`.

A unit name is checked as written, so it may not be empty or hold a
pattern character (`*`, `?`, `[`): `systemctl show` takes a pattern
and would answer for every unit it matches.

Exit status: 0 every unit is in the expected state; 1 one or more
units are not; 2 the arguments are invalid, or a unit could not be
checked (`systemctl show` failed, for example with no user bus for
`--user`, or printed no state). Every unit is checked before the run
exits 2.

Examples:
  unit-status-checker.py --unit nginx.service --unit redis.service
  unit-status-checker.py --units-file /etc/health/units.txt \
      --expected-state active --json-report=/var/log/health.json
  unit-status-checker.py --unit my-timer.timer --expected-state active \
      --user
"""

from __future__ import annotations

import shutil
import subprocess
from dataclasses import dataclass
from pathlib import Path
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
    name="unit-status-checker",
    category="system",
    help_text="Verify systemd units are in the expected state.",
)

CHECK_FIELDS: Final[tuple[str, ...]] = (
    "ActiveState",
    "SubState",
    "LoadState",
    "Result",
    "ExecMainStatus",
)
# Every unit has these three (org.freedesktop.systemd1(5), the Unit interface); Result and
# ExecMainStatus belong to some unit types only and are absent from the others' output.
REQUIRED_FIELDS: Final[tuple[str, ...]] = ("ActiveState", "SubState", "LoadState")
PATTERN_CHARACTERS: Final = "*?["
ACTIVE_STATES_HEADING: Final = "Available unit active states:"
SYSTEMCTL_TIMEOUT_S: Final = 15


class UnitCheckError(Exception):
    """`systemctl` could not answer for a unit, or answered something unusable."""


@dataclass(frozen=True, slots=True)
class UnitStatus:
    """One unit's resolved state; `result` and `exec_main_status` are None where not shown."""

    name: str
    active_state: str
    sub_state: str
    load_state: str
    result: str | None
    exec_main_status: str | None
    is_ok: bool


def _parse_show(text: str) -> dict[str, str]:
    """Parse `systemctl show` KEY=VALUE output."""
    out: dict[str, str] = {}
    for raw in text.splitlines():
        key, sep, value = raw.partition("=")
        if sep:
            out[key] = value
    return out


def _run_systemctl(argv: list[str]) -> subprocess.CompletedProcess[str]:
    """Run systemctl; raise UnitCheckError when it cannot run or exits non-zero."""
    try:
        proc = subprocess.run(  # noqa: S603 - argv list, no shell
            argv,
            check=False,
            capture_output=True,
            text=True,
            timeout=SYSTEMCTL_TIMEOUT_S,
        )
    except (OSError, subprocess.TimeoutExpired) as e:
        raise UnitCheckError(f"{' '.join(argv)}: {e}") from e
    if proc.returncode != 0:
        # systemctl(1), EXIT STATUS: "On success, 0 is returned, a non-zero failure code
        # otherwise." For `show` every non-zero status means no answer.
        detail = proc.stderr.strip() or f"exit status {proc.returncode}"
        raise UnitCheckError(f"{' '.join(argv)} failed: {detail}")
    return proc


def _active_states(systemctl: str) -> list[str]:
    """The active states `systemctl --state=help` lists on this host."""
    lines = _run_systemctl([systemctl, "--state=help"]).stdout.splitlines()
    if ACTIVE_STATES_HEADING not in lines:
        msg = f"systemctl --state=help printed no {ACTIVE_STATES_HEADING!r} section"
        raise UnitCheckError(msg)
    states: list[str] = []
    for line in lines[lines.index(ACTIVE_STATES_HEADING) + 1 :]:
        if not line.strip():
            break
        states.append(line.strip())
    return states


def _check_unit(
    systemctl: str, name: str, expected: str, *, user_mode: bool
) -> tuple[UnitStatus, str]:
    """Resolve one unit's state; return it and anything systemctl wrote to stderr."""
    argv = [systemctl, *(["--user"] if user_mode else []), "show", "-p", ",".join(CHECK_FIELDS)]
    proc = _run_systemctl([*argv, "--", name])
    fields = _parse_show(proc.stdout)
    missing = [f for f in REQUIRED_FIELDS if f not in fields]
    if missing:
        msg = f"systemctl show printed no {', '.join(missing)} for {name}"
        raise UnitCheckError(msg)
    active, load = fields["ActiveState"], fields["LoadState"]
    status = UnitStatus(
        name=name,
        active_state=active,
        sub_state=fields["SubState"],
        load_state=load,
        result=fields.get("Result"),
        exec_main_status=fields.get("ExecMainStatus"),
        is_ok=active == expected and load == "loaded",
    )
    return status, proc.stderr.strip()


def _read_units_file(path: Path) -> list[str]:
    """One unit per line; '#' comments and blanks ignored."""
    out: list[str] = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if line and not line.startswith("#"):
            out.append(line)
    return out


def _collect_units(
    report: Report, unit: list[str], units_file: Path | None, json_report: Path | None
) -> list[str]:
    """Every unit named, once each, in order; exit 2 on a bad name or an unreadable file."""
    units = list(unit)
    if units_file is not None:
        try:
            units.extend(_read_units_file(units_file))
        except (OSError, UnicodeDecodeError) as e:
            fail(report, f"could not read units file: {e}", json_report=json_report)
    units = list(dict.fromkeys(units))
    if not units:
        fail(report, "no units to check (pass --unit or --units-file)", json_report=json_report)
    for name in units:
        if not name.strip() or any(c in name for c in PATTERN_CHARACTERS):
            fail(
                report,
                f"not a unit name: {name!r} (empty, or holds * ? or [)",
                json_report=json_report,
            )
    return units


def _check_expected_state(
    report: Report, systemctl: str, expected: str, json_report: Path | None
) -> None:
    """Exit 2 unless `expected` is an active state this systemctl knows."""
    try:
        states = _active_states(systemctl)
    except UnitCheckError as e:
        fail(report, str(e), json_report=json_report)
    if expected not in states:
        fail(
            report,
            f"--expected-state {expected!r} is not one of: {', '.join(states)}",
            json_report=json_report,
        )


def _log_status(s: UnitStatus) -> None:
    """One line per checked unit."""
    logger.info(
        "%s %-40s active=%-10s sub=%-10s load=%-10s result=%s",
        "OK" if s.is_ok else "FAIL",
        s.name[:38],
        s.active_state,
        s.sub_state,
        s.load_state,
        s.result if s.result is not None else "-",
    )


def _check_all(
    report: Report, systemctl: str, units: list[str], expected: str, *, user_mode: bool
) -> int:
    """Check every unit, recording each in the report; return the exit status."""
    failed = unchecked = 0
    for name in units:
        try:
            status, stderr = _check_unit(systemctl, name, expected, user_mode=user_mode)
        except UnitCheckError as e:
            unchecked += 1
            logger.error("%s", e)
            report.add_error(f"{name}: could not check: {e}")
            continue
        if stderr:
            logger.warning("%s: systemctl said: %s", name, stderr)
            report.add_warning(f"{name}: systemctl said: {stderr}")
        _log_status(status)
        if not status.is_ok:
            failed += 1
            report.add_error(
                f"{name}: ActiveState={status.active_state} (expected {expected}); "
                f"LoadState={status.load_state} Result={status.result or '-'}"
            )
    report.set_count("units", len(units))
    report.set_count("failed", failed)
    report.set_count("unchecked", unchecked)
    if unchecked:
        return 2
    return 1 if failed else 0


@app.callback(invoke_without_command=True)
def main(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    unit: Annotated[
        list[str],
        typer.Option(
            "--unit",
            help="Repeatable. One systemd unit name to check.",
        ),
    ] = [],  # noqa: B006 - typer treats this as the option default; never mutated
    units_file: Annotated[
        Path | None,
        typer.Option(
            "--units-file",
            help="Path to a file with one unit name per line.",
        ),
    ] = None,
    expected_state: Annotated[
        str,
        typer.Option(
            "--expected-state",
            help="Required ActiveState (default: 'active').",
        ),
    ] = "active",
    user_mode: Annotated[
        bool,
        typer.Option(
            "--user/--system",
            help="Use 'systemctl --user' instead of 'systemctl' (default: --system).",
        ),
    ] = False,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    show_version: ShowVersion = False,
) -> None:
    """Verify systemd units are in the expected state."""
    del show_version
    prepare_context(
        ctx,
        name="unit-status-checker",
        category="system",
        dry_run=dry_run,
        json_report=json_report,
        log_level=log_level,
    )
    cli = get_context(ctx)
    report = Report.start("unit-status-checker", "system")
    report.set_param("expected_state", expected_state)
    report.set_param("user_mode", user_mode)
    report.set_param("dry_run", cli.dry_run)

    units = _collect_units(report, unit, units_file, cli.json_report)
    report.set_param("unit_count", str(len(units)))

    if cli.dry_run:
        for u in units:
            logger.info("DRY-RUN: would check %s (expected ActiveState=%s)", u, expected_state)
        finalize_report(report, "dry-run", 0, json_report=cli.json_report)
        return

    systemctl = shutil.which("systemctl")
    if systemctl is None:
        fail(
            report,
            "systemctl not installed (need a systemd-based host)",
            json_report=cli.json_report,
        )
    _check_expected_state(report, systemctl, expected_state, cli.json_report)

    rc = _check_all(report, systemctl, units, expected_state, user_mode=user_mode)
    finalize_report(report, "success" if rc == 0 else "failure", rc, json_report=cli.json_report)
    if rc != 0:
        raise typer.Exit(code=rc)


if __name__ == "__main__":
    app()
