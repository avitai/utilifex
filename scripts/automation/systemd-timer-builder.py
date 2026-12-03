#!/usr/bin/env python3
r"""Purpose: generate a systemd .service + .timer pair from a TOML spec.

Tags: systemd, timer, automation, scheduling
Deps-Required:
Deps-Optional: systemctl systemd-analyze
OS: linux
Status: released

Reads a TOML spec describing one scheduled job and emits two systemd
unit files into `--output`. Optionally enables them via
`systemctl --user daemon-reload && systemctl --user enable --now NAME.timer`.

Spec format (`backup.toml`):

    # snapshot.sh is held, not yet released: its --help says why.
    name        = "nightly-backup"
    description = "Nightly home-laptop backup"
    exec        = "/opt/utilifex/snapshot.sh --tool restic --repo /srv/restic --source /home"
    user        = "alice"          # optional; system mode only
    on_calendar = "*-*-* 03:00:00"
    persistent  = true
    randomized_delay_sec = 600

    [environment]
    RESTIC_PASSWORD_FILE = "/etc/restic/password"
    UTILIFEX_LOG_LEVEL   = "INFO"

The timer fires at the wall-clock time in `on_calendar` (systemd
syntax), with optional `randomized_delay_sec` jitter and `persistent`
(catch up missed runs after a reboot).

Values are written so systemd reads them back unchanged: `%` is doubled
everywhere (systemd.unit: "%%" is a single percent sign; specifiers are not
supported), and each Environment= assignment is double-quoted with `\`
and `"` escaped. `exec` is an ExecStart= command line, so its own quoting
and `$VAR` expansion follow systemd.service. A newline in any value, an
unknown key or a value of the wrong type is refused, and so is a value
ending in an odd number of backslashes, which systemd would join to the
next line (systemd.syntax: "Lines ending in a backslash are concatenated
with the following line"). `on_calendar` is
checked with `systemd-analyze calendar` when systemd-analyze is installed;
without it the expression is written unchecked and the report says so.
Existing unit files are not replaced unless --overwrite is given. Both
destinations are checked before either is written, and the two are
written together: a run that cannot write one writes neither.

Exit 0 when the units were written (and enabled, with --enable); 2 when
the spec is invalid, a unit exists, a file cannot be written, or systemctl
fails.

Examples:
  systemd-timer-builder.py --spec backup.toml --output ~/.config/systemd/user/
  systemd-timer-builder.py --spec backup.toml --output /etc/systemd/system/ \
      --system --enable
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import tomllib
from dataclasses import dataclass
from pathlib import Path
from typing import Annotated, Final, cast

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
from utilifex.files import check_destination, input_problem, replace_on_success
from utilifex.log import get_logger
from utilifex.report import Report

logger = get_logger(__name__)

app = build_app(
    name="systemd-timer-builder",
    category="automation",
    help_text="Generate a systemd .service + .timer pair from a TOML spec.",
)

DEFAULT_DELAY: Final = 0
_UNIT_NAME: Final = re.compile(r"[A-Za-z0-9_.:\\-]+")
_ENV_NAME: Final = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")
#: A C0 control character or DEL: never written into a unit file (`_refuse_control`).
_CONTROL: Final = re.compile(r"[\x00-\x1f\x7f]")
_STRING_KEYS: Final = ("name", "description", "exec", "on_calendar", "user", "working_directory")
_KNOWN_KEYS: Final = frozenset({*_STRING_KEYS, "persistent", "randomized_delay_sec", "environment"})


@dataclass(frozen=True, slots=True)
class TimerSpec:
    """One scheduled job."""

    name: str
    description: str
    exec_start: str
    on_calendar: str
    user: str | None
    persistent: bool
    randomized_delay_sec: int
    working_directory: str | None
    environment: dict[str, str]


def _string(raw: dict[str, object], key: str, *, required: bool) -> str | None:
    value = raw.get(key)
    if value is None:
        if required:
            raise ValueError(f"spec must include a non-empty '{key}' field")
        return None
    if not isinstance(value, str) or (required and not value):
        raise ValueError(f"'{key}' must be a non-empty string")
    _refuse_control(key, value)
    _refuse_continuation(key, value)
    return value


def _refuse_continuation(key: str, value: str) -> None:
    r"""Refuse a value that would end its line in an unescaped backslash.

    systemd.syntax(7): "Lines ending in a backslash are concatenated with the following line";
    systemd's config_parse (src/shared/conf-parser.c) toggles `escaped` at each backslash, so an
    odd number of them at the end joins the next directive to this one (`ExecStart=/bin/true \`
    swallowing `User=alice`), and an even number is escaped backslashes.

    Raises:
        ValueError: `value` ends in an odd number of backslashes, naming `key`.
    """
    trailing = len(value) - len(value.rstrip("\\"))
    if trailing % 2:
        raise ValueError(
            f"'{key}' may not end in an odd number of backslashes: systemd would join the next"
            " line to it"
        )


def _refuse_control(key: str, value: str) -> None:
    """Refuse a value holding a control character, before it is written into a unit file.

    systemd.syntax(7) reads a unit file line by line, a line ending in a backslash joined to
    the next: a newline in a value would start a directive of its own (`ExecStartPre=`), and no
    other control character has a meaning a value can rely on. Each is refused, naming `key`.

    Raises:
        ValueError: `value` holds a C0 control character (U+0000 to U+001F) or DEL (U+007F).
    """
    if _CONTROL.search(value):
        raise ValueError(f"'{key}' may not contain a control character (a newline included)")


def _environment(raw: dict[str, object]) -> dict[str, str]:
    table = raw.get("environment", {})
    if not isinstance(table, dict):
        raise ValueError("'environment' must be a TOML table of string=string pairs")
    env: dict[str, str] = {}
    for key, value in cast("dict[str, object]", table).items():
        if not _ENV_NAME.fullmatch(key) or not isinstance(value, str):
            raise ValueError(f"environment: {key!r} must be a variable name with a string value")
        _refuse_control(key, value)
        env[key] = value
    return env


def _parse_spec(path: Path) -> TimerSpec:
    """Parse and validate a TOML spec. Raises ValueError naming what is wrong."""
    raw = cast("dict[str, object]", tomllib.loads(path.read_text(encoding="utf-8")))
    unknown = sorted(set(raw) - _KNOWN_KEYS)
    if unknown:
        raise ValueError(f"unknown key(s): {', '.join(unknown)}")
    strings = {
        k: _string(raw, k, required=k in ("name", "exec", "on_calendar")) for k in _STRING_KEYS
    }
    name = cast("str", strings["name"])
    if not _UNIT_NAME.fullmatch(name) or name.startswith("-"):
        raise ValueError(f"name must be a simple unit basename, got: {name!r}")
    persistent = raw.get("persistent", True)
    if not isinstance(persistent, bool):
        raise ValueError(f"'persistent' must be true or false, got: {persistent!r}")
    delay = raw.get("randomized_delay_sec", DEFAULT_DELAY)
    if isinstance(delay, bool) or not isinstance(delay, int) or delay < 0:
        raise ValueError(
            f"'randomized_delay_sec' must be a whole number of seconds, got: {delay!r}"
        )
    return TimerSpec(
        name=name,
        description=strings["description"] or name,
        exec_start=cast("str", strings["exec"]),
        on_calendar=cast("str", strings["on_calendar"]),
        user=strings["user"],
        persistent=persistent,
        randomized_delay_sec=delay,
        working_directory=strings["working_directory"],
        environment=_environment(raw),
    )


def _literal(value: str) -> str:
    """A value with `%` doubled, so systemd's specifier expansion leaves it as written."""
    return value.replace("%", "%%")


def _env_assignment(key: str, value: str) -> str:
    """One double-quoted Environment= assignment (systemd.syntax quoting, C escapes)."""
    escaped = value.replace("\\", "\\\\").replace('"', '\\"').replace("\t", "\\t")
    return f'Environment="{key}={_literal(escaped)}"'


def _render_service(spec: TimerSpec) -> str:
    """Emit the .service unit body."""
    lines: list[str] = [
        "[Unit]",
        f"Description={_literal(spec.description)}",
        "",
        "[Service]",
        "Type=oneshot",
        f"ExecStart={_literal(spec.exec_start)}",
    ]
    if spec.user:
        lines.append(f"User={_literal(spec.user)}")
    if spec.working_directory:
        lines.append(f"WorkingDirectory={_literal(spec.working_directory)}")
    lines.extend(_env_assignment(k, v) for k, v in sorted(spec.environment.items()))
    lines.append("")
    return "\n".join(lines)


def _render_timer(spec: TimerSpec) -> str:
    """Emit the .timer unit body."""
    lines: list[str] = [
        "[Unit]",
        f"Description={_literal(spec.description)} (timer)",
        "",
        "[Timer]",
        f"OnCalendar={spec.on_calendar}",
        f"Persistent={'true' if spec.persistent else 'false'}",
    ]
    if spec.randomized_delay_sec > 0:
        lines.append(f"RandomizedDelaySec={spec.randomized_delay_sec}")
    lines.extend([f"Unit={spec.name}.service", "", "[Install]", "WantedBy=timers.target", ""])
    return "\n".join(lines)


def _check_calendar(expression: str) -> str | None:
    """Why systemd-analyze rejects the OnCalendar expression; None when it accepts it.

    Raises:
        FileNotFoundError: when systemd-analyze is not installed.
    """
    analyze = shutil.which("systemd-analyze")
    if analyze is None:
        raise FileNotFoundError("systemd-analyze")
    proc = subprocess.run(  # noqa: S603 - argv list, no shell
        [analyze, "calendar", "--", expression], check=False, capture_output=True, text=True
    )
    if proc.returncode == 0:
        return None
    return proc.stderr.strip()[:200] or f"systemd-analyze exited {proc.returncode}"


def _enable_via_systemctl(name: str, system_mode: bool) -> str | None:
    """Run daemon-reload + enable --now; return why it failed, or None."""
    if shutil.which("systemctl") is None:
        return "systemctl not installed"
    scope = [] if system_mode else ["--user"]
    for cmd in (
        ["systemctl", *scope, "daemon-reload"],
        ["systemctl", *scope, "enable", "--now", "--", f"{name}.timer"],
    ):
        proc = subprocess.run(cmd, check=False, capture_output=True, text=True)  # noqa: S603 - argv list, no shell
        if proc.returncode != 0:
            return f"{' '.join(cmd)}: exit {proc.returncode}: {proc.stderr.strip()[:200]}"
    return None


def _write_units(
    service: Path, service_body: str, timer: Path, timer_body: str, *, overwrite: bool
) -> None:
    """Write both units, or neither.

    Both destinations are checked before either is written: first anything `check_destination`
    refuses whatever --overwrite says (a symbolic link, a dangling one included, a directory, an
    unwritable directory), then an existing unit without overwrite. Both are then written to
    temporary files that replace the units only when both were written.

    Raises:
        FileExistsError: a unit exists and overwrite is off.
        OSError: a destination is refused, or a file could not be written.
    """
    for path in (service, timer):
        path.parent.mkdir(parents=True, exist_ok=True)
        check_destination(path)
    # lexists: an entry of any kind, which Path.exists would miss for a dangling link.
    existing = [str(p) for p in (service, timer) if os.path.lexists(p)]
    if existing and not overwrite:
        raise FileExistsError(
            f"already exists (pass --overwrite to replace): {', '.join(existing)}"
        )
    with replace_on_success(service) as service_file, replace_on_success(timer) as timer_file:
        service_file.write(service_body)
        timer_file.write(timer_body)
    logger.info("wrote %s and %s", service, timer)


def _validate_calendar(report: Report, spec: TimerSpec, json_report: Path | None) -> None:
    try:
        rejected = _check_calendar(spec.on_calendar)
    except FileNotFoundError:
        message = "systemd-analyze not installed: on_calendar written without being checked"
        logger.warning("%s", message)
        report.add_warning(message)
        return
    if rejected:
        fail(
            report,
            f"on_calendar {spec.on_calendar!r} rejected: {rejected}",
            json_report=json_report,
        )


@app.callback(invoke_without_command=True)
def main(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    spec: Annotated[
        Path,
        typer.Option("--spec", "-s", help="Path to the TOML spec file."),
    ] = Path("timer.toml"),
    output: Annotated[
        Path,
        typer.Option("--output", "-o", help="Directory to write the .service / .timer files into."),
    ] = Path("."),
    overwrite: Annotated[
        bool,
        typer.Option("--overwrite", help="Replace unit files that already exist."),
    ] = False,
    enable: Annotated[
        bool,
        typer.Option(
            "--enable/--no-enable", help="systemctl daemon-reload + enable --now after writing."
        ),
    ] = False,
    system_mode: Annotated[
        bool,
        typer.Option(
            "--system/--user", help="Use systemctl in --system mode (root-only) instead of --user."
        ),
    ] = False,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    show_version: ShowVersion = False,
) -> None:
    """Generate a systemd .service + .timer pair from a TOML spec.

    Exit 0 when written (and enabled), 2 when the spec is invalid or a step fails.
    """
    del show_version
    prepare_context(
        ctx,
        name="systemd-timer-builder",
        category="automation",
        dry_run=dry_run,
        json_report=json_report,
        log_level=log_level,
    )
    cli = get_context(ctx)
    report = Report.start("systemd-timer-builder", "automation")
    for key, value in (
        ("spec", str(spec)),
        ("output", str(output)),
        ("enable", enable),
        ("system_mode", system_mode),
        ("dry_run", cli.dry_run),
    ):
        report.set_param(key, value)
    if (problem := input_problem(spec)) is not None:
        fail(report, f"spec file {spec}: {problem}", json_report=cli.json_report)
    try:
        parsed = _parse_spec(spec)
    except (tomllib.TOMLDecodeError, ValueError, OSError) as e:
        fail(report, f"could not parse spec: {e}", json_report=cli.json_report)
    report.set_param("name", parsed.name)
    report.set_param("on_calendar", parsed.on_calendar)
    _validate_calendar(report, parsed, cli.json_report)

    service = output / f"{parsed.name}.service"
    timer = output / f"{parsed.name}.timer"
    if cli.dry_run:
        for path in (service, timer):
            logger.info("DRY-RUN: would write %s", path)
        if enable:
            logger.info(
                "DRY-RUN: would run systemctl daemon-reload and enable --now %s.timer", parsed.name
            )
        finalize_report(report, "dry-run", 0, json_report=cli.json_report)
        return
    try:
        _write_units(
            service, _render_service(parsed), timer, _render_timer(parsed), overwrite=overwrite
        )
    except OSError as e:
        fail(report, f"units not written: {e}", json_report=cli.json_report)
    report.set_count("files_written", 2)
    if enable:
        failure = _enable_via_systemctl(parsed.name, system_mode)
        if failure:
            fail(report, f"systemctl: {failure}", json_report=cli.json_report)
        logger.info("systemctl: enabled %s.timer", parsed.name)
        report.set_count("enabled", 1)
    finalize_report(report, "success", 0, json_report=cli.json_report)


if __name__ == "__main__":
    app()
