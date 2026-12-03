"""Typer-based CLI base: gives every Python script the universal flags.

Single-script utilities under `scripts/` use the `@app.callback` pattern,
not subcommands. Pattern:

    from utilifex.cli import build_app, finalize_report, get_context, prepare_context
    from utilifex.cli import DryRun, JsonReport, LogLevel, ShowVersion
    from utilifex.report import Report

    app = build_app(name="my-tool", category="git")

    @app.callback(invoke_without_command=True)
    def main(
        ctx: typer.Context,
        # script-specific flags first:
        path: str = typer.Argument(..., help="Target path."),
        # universal flags last:
        dry_run: DryRun = False,
        json_report: JsonReport = None,
        log_level: LogLevel = "INFO",
        version: ShowVersion = False,
    ) -> None:
        prepare_context(
            ctx, name="my-tool", category="git",
            dry_run=dry_run, json_report=json_report, log_level=log_level,
        )
        cli = get_context(ctx)
        report = Report.start("my-tool", "git")
        # ... work ...
        finalize_report(report, "success", 0, json_report=cli.json_report)

    if __name__ == "__main__":
        app()

The `DryRun`/`JsonReport`/`LogLevel`/`ShowVersion` annotated types pre-define
the universal flags so each script repeats the same surface without
copy-pasted Typer Option calls.
"""

from __future__ import annotations

import contextlib
import os
import signal
import sys
import threading
from collections.abc import Generator
from dataclasses import dataclass
from datetime import date
from pathlib import Path
from types import FrameType
from typing import Annotated, Any, Final, NoReturn

import click
import typer
from click.core import ParameterSource
from typer.core import TyperGroup

from utilifex import __version__
from utilifex.files import INTERRUPTED_STATUS, OutputRefusedError, check_destination
from utilifex.headers import HELD, StatusError, release_status
from utilifex.log import configure as configure_logging
from utilifex.log import get_logger
from utilifex.proc import dry_run_value

logger = get_logger(__name__)

# Bounds for integer options whose value reaches C. A Python int has no bound, so an option
# without one lets a value through that ends the run in an OverflowError traceback, exit 1;
# `typer.Option(..., max=...)` refuses it with exit 2 and a message naming the option.

#: The longest timeout, in seconds, a script passes to `subprocess.run(..., timeout=)`. With its
#: output captured, subprocess waits in poll(2), whose timeout is an `int` of milliseconds
#: (man 2 poll), so `(2**31 - 1) // 1000` seconds, about 24 days, is the longest it accepts.
MAX_TIMEOUT_SECONDS: Final[int] = (2**31 - 1) // 1000

#: The most days an age option may go back: the days from 0001-01-01, the earliest
#: `datetime`, to the Unix epoch. A cutoff that far before any present date stays inside
#: `datetime`'s range, and is older than anything a script is asked about.
MAX_DAYS_AGO: Final[int] = (date(1970, 1, 1) - date.min).days


@dataclass(frozen=True, slots=True)
class CliContext:
    """Shared CLI state populated by the universal flags."""

    name: str
    category: str
    dry_run: bool
    json_report: Path | None
    log_level: str


def _version_callback(ctx: typer.Context, value: bool) -> None:
    """Eager Typer callback for `--version`: print `<name> <version>` and exit 0.

    The name is the one the program was started by without its `.py`, as `args_print_version`
    in lib/bash/args.sh prints a shell script's (`${0##*/}` without `.sh`): `registry-cleanup`
    for `scripts/docker/registry-cleanup.py`, `find-script` for `bin/find-script`.
    """
    if value:
        root = ctx.find_root()
        name = root.info_name or ""
        # Run as `python -m PACKAGE`, Click names the program by that whole command line.
        if not name or " " in name:
            name = root.command.name or "utilifex"
        name = name.removesuffix(".py")
        typer.echo(f"{name} {__version__}")
        raise typer.Exit(code=0)


def _dry_run(ctx: typer.Context, value: bool) -> bool:
    """Typer callback for `--dry-run`: the command line wins, else `$DRY_RUN`, read strictly.

    `$DRY_RUN` is read as `dry_run_validate` in lib/bash/dryrun.sh reads it
    (`utilifex.proc.dry_run_value`): a value other than 0, 1 or empty is a usage error, exit 2,
    even beside `--dry-run`, so a mistyped environment is never silently overridden.
    """
    try:
        from_environment = dry_run_value(os.environ.get("DRY_RUN"))
    except ValueError as e:
        raise typer.BadParameter(str(e)) from e
    if ctx.get_parameter_source("dry_run") is ParameterSource.COMMANDLINE:
        return value
    return from_environment


# Pre-typed annotations that scripts drop into their main function signature.
# The values they default to live on the function (e.g. `dry_run: DryRun = False`).
DryRun = Annotated[
    bool,
    typer.Option(
        "--dry-run/--no-dry-run",
        "-n",
        callback=_dry_run,
        help="Print what would run; do not change anything. DRY_RUN=1 in the environment "
        "does the same; DRY_RUN may be only 0, 1 or empty.",
    ),
]
JsonReport = Annotated[
    Path | None,
    typer.Option(
        "--json-report",
        metavar="PATH",
        help="Emit a machine-readable JSON report to PATH.",
    ),
]
#: The levels `--log-level` takes, any case, as `log_level_known` in lib/bash/log.sh: another
#: value, on the command line or in UTILIFEX_LOG_LEVEL, is refused with exit 2.
LOG_LEVELS: Final[tuple[str, ...]] = ("DEBUG", "INFO", "WARN", "WARNING", "ERROR", "ERR")


def _known_log_level(value: str) -> str:
    """Typer callback for `--log-level`: `value` when it is a level, else a usage error."""
    if value.upper() not in LOG_LEVELS:
        msg = f"{value!r} is not one of DEBUG, INFO, WARN, ERROR"
        raise typer.BadParameter(msg)
    return value


LogLevel = Annotated[
    str,
    typer.Option(
        "--log-level",
        envvar="UTILIFEX_LOG_LEVEL",
        callback=_known_log_level,
        help="DEBUG | INFO (default) | WARN | ERROR.",
    ),
]
ShowVersion = Annotated[
    bool,
    typer.Option(
        "--version",
        callback=_version_callback,
        is_eager=True,
        help="Print version and exit.",
    ),
]


#: The signals that end a run as interrupted: docs/style.md, "130 Interrupted", the status
#: lib/bash/traps.sh gives HUP, INT and TERM.
_INTERRUPTING: Final = (signal.SIGHUP, signal.SIGINT, signal.SIGTERM)

#: The context `prepare_context` set up for this run, read when the run ends early.
_RUN: list[CliContext] = []


class Interrupted(BaseException):
    """A run ended by SIGHUP, SIGINT or SIGTERM, raised where the main thread is.

    Raised, not handled in place, so every `finally` block and context manager between the
    signal and the app runs, a temporary file or directory is removed and the report is
    written. A `BaseException`, as `KeyboardInterrupt` is, so `except Exception` does not
    swallow it; not a `KeyboardInterrupt`, which Click turns into "Aborted!" and exit 1.
    """

    def __init__(self, signum: int) -> None:
        """Record the signal that ended the run."""
        self.signal_name = signal.Signals(signum).name
        super().__init__(self.signal_name)


def _raise_interrupted(signum: int, frame: FrameType | None) -> NoReturn:
    """Signal handler: raise `Interrupted` in the main thread."""
    del frame
    raise Interrupted(signum)


@contextlib.contextmanager
def _interruptions_raise() -> Generator[None]:
    """For the block, make SIGHUP, SIGINT and SIGTERM raise `Interrupted`.

    Python's default ends the process at once on SIGTERM and SIGHUP, without unwinding.
    Left alone outside the main thread, where no handler can be set.
    """
    if threading.current_thread() is not threading.main_thread():
        yield
        return
    previous = {number: signal.signal(number, _raise_interrupted) for number in _INTERRUPTING}
    try:
        yield
    finally:
        for number, handler in previous.items():
            signal.signal(number, handler)


def _write_failure(message: str, exit_code: int) -> None:
    """Write the run's report as a failure with `message`, when the run asked for one."""
    if not _RUN:
        return
    run = _RUN[0]
    report = active_report() or Report.start(run.name, run.category)
    report.add_error(message)
    report.finalize("failure", exit_code)
    if run.json_report is not None:
        try:
            report.emit(run.json_report)
        except OSError as e:
            logger.error("could not write the report %s: %s", run.json_report, e)


def held_reason() -> str | None:
    """The Held-Reason of the script being run (`sys.argv[0]`) when its header says it is held.

    None for a released script, or for a program whose first argument is no script with a header
    (a test runner). A held header without a reason reads as "no reason given":
    threat-model-check reports that header, and the script is still said to be held. Read by
    `utilifex.headers.release_status`, as `_args_release_status` in lib/bash/args.sh reads it
    with `header_status`.

    Raises:
        typer.Exit: Code 2, the error logged naming the file, when the header's Status is
            missing or is neither released nor held: such a script is neither state.
    """
    try:
        status = release_status(Path(sys.argv[0])) if sys.argv else None
    except StatusError as e:
        logger.error("%s", e)
        raise typer.Exit(code=2) from e
    if status is None or status[0] != HELD:
        return None
    return status[1]


class _ScriptGroup(TyperGroup):
    """The Click group of a script and its subcommands: a held script's help says so first."""

    def format_help(self, ctx: click.Context, formatter: click.HelpFormatter) -> None:
        """Print "HELD, not yet released: REASON" before the help of a held script.

        Written straight out, before the help: Typer prints its rich help itself, not through the
        formatter, so a line added to the formatter would come after it.
        """
        reason = held_reason()
        if reason is not None:
            click.echo(f"HELD, not yet released: {reason}")
        super().format_help(ctx, formatter)

    def collect_usage_pieces(self, ctx: click.Context) -> list[str]:
        """The usage line after the program's name: a group's own, or a command's without any.

        Click's group ends it with "COMMAND [ARGS]...", which a script without subcommands (the
        single-callback pattern) does not take: its usage line is its options and operands only.
        """
        if self.commands:
            return super().collect_usage_pieces(ctx)
        return click.Command.collect_usage_pieces(self, ctx)


class ScriptApp(typer.Typer):
    """The Typer app of a script: every way a run ends is one docs/style.md names.

    SIGHUP, SIGINT and SIGTERM unwind the run (`Interrupted`) and end it with 130, the report
    written as a failure naming the signal. An exception that escapes the script is a bug: it
    is logged at ERROR as "internal error: TYPE: MESSAGE", the report is written as a failure,
    and the run exits 2; the traceback is logged at DEBUG only (`--log-level=DEBUG`).
    """

    def add_typer(self, typer_instance: typer.Typer, **kwargs: Any) -> None:
        """Add a subcommand whose help, too, says first that a held script is held."""
        kwargs.setdefault("cls", _ScriptGroup)
        super().add_typer(typer_instance, **kwargs)

    def __call__(self, *args: Any, **kwargs: Any) -> Any:
        """Run the app under the signal handlers and the guard above."""
        with _interruptions_raise():
            try:
                return super().__call__(*args, **kwargs)
            except Interrupted as e:
                message = f"interrupted by {e.signal_name}"
                logger.warning("%s", message)
                _write_failure(message, INTERRUPTED_STATUS)
                sys.exit(INTERRUPTED_STATUS)
            # The one place every exception a script lets escape is reported, whatever it is.
            except Exception as e:  # noqa: BLE001
                message = f"internal error: {type(e).__name__}: {e}"
                logger.error("%s", message)
                logger.debug("traceback of the internal error", exc_info=e)
                _write_failure(message, 2)
                sys.exit(2)


def build_app(
    *,
    name: str,
    category: str,
    help_text: str | None = None,
    subcommands: bool = False,
) -> typer.Typer:
    """Construct a Typer app primed for the single-callback pattern (a `ScriptApp`).

    An option is read before or after an operand, as getopt(3) reads it ("getopt() permutes
    the contents of argv as it scans") and as `args_parse_common` reads a shell script's
    (docs/style.md, "Universal CLI flags"). Click stops a group's options at its first operand,
    since that operand names a subcommand, so a script whose callback takes operands would refuse
    `PATH --dry-run`; it lets them stand anywhere with `allow_interspersed_args`. An app with
    subcommands (`subcommands=True`) keeps Click's rule: each subcommand reads its own options,
    after its name, and the universal ones are declared at both levels.
    """
    settings: dict[str, Any] = {"help_option_names": ["-h", "--help"]}
    if not subcommands:
        settings["allow_interspersed_args"] = True
    return ScriptApp(
        cls=_ScriptGroup,
        name=name,
        help=help_text or f"{name}: utilifex/{category}",
        add_completion=False,
        no_args_is_help=False,
        pretty_exceptions_show_locals=False,
        context_settings=settings,
    )


def prepare_context(
    ctx: typer.Context,
    *,
    name: str,
    category: str,
    dry_run: bool,
    json_report: Path | None,
    log_level: str,
) -> None:
    """Populate `ctx.obj` and propagate dry-run / log-level side effects.

    A held script (its header's `Status: held`) is said to be held, once, at WARN, before any
    work, as `args_parse_common` says it of a shell script.

    A `--json-report` path the run could not write at its end is refused here, before any
    work, with exit 2 (`utilifex.files.check_destination`): a run never does its work and then
    fails to deliver its result.
    """
    # utilifex.proc.run reads DRY_RUN: it must read what the command line decided.
    os.environ["DRY_RUN"] = "1" if dry_run else "0"
    configure_logging(name=name, level=log_level)
    reason = held_reason()
    if reason is not None:
        logger.warning("held, not yet released: %s", reason)
    if json_report is not None:
        try:
            check_destination(json_report)
        except OutputRefusedError as e:
            logger.error("--json-report: %s", e)
            raise typer.Exit(code=2) from e
    ctx.obj = CliContext(
        name=name,
        category=category,
        dry_run=dry_run,
        json_report=json_report,
        log_level=log_level,
    )
    _RUN[:] = [ctx.obj]


def get_context(ctx: typer.Context) -> CliContext:
    """Type-safe accessor for the `CliContext` populated by `prepare_context`."""
    obj = ctx.obj
    if not isinstance(obj, CliContext):
        raise RuntimeError("CLI context is not initialized; call prepare_context() first")
    return obj


# Imported here, after the definitions above, as it was before: report.py needs none of them.
from utilifex.report import Report, Status, active_report  # noqa: E402 - imported after them


def finalize_report(
    report: Report,
    status: Status,
    exit_code: int = 0,
    *,
    json_report: Path | None = None,
) -> None:
    """Stamp the report and emit it if `--json-report` was set.

    A report that cannot be written (a directory, a symbolic link or a missing directory at
    `json_report`, or a failed write) is logged as an error naming the path and ends the run
    with `typer.Exit(2)`: the run's result could not be delivered.
    """
    report.finalize(status, exit_code)
    if json_report is not None:
        try:
            report.emit(json_report)
        except OSError as e:
            logger.error("could not write the report %s: %s", json_report, e)
            raise typer.Exit(code=2) from e


def fail(
    report: Report,
    message: str,
    *,
    json_report: Path | None,
    exit_code: int = 2,
) -> NoReturn:
    """End a run that could not do its job, as `fail` in `lib/bash/log.sh` does.

    Logs `message` as an error, adds it to the report's errors, finalizes the
    report as `failure` with `exit_code`, writes it when `json_report` is set,
    and raises `typer.Exit(exit_code)`. Called inside an `except` block, the
    exception being handled stays attached as the exit's context.
    """
    logger.error("%s", message)
    report.add_error(message)
    finalize_report(report, "failure", exit_code, json_report=json_report)
    raise typer.Exit(code=exit_code)


def record_error(report: Report, message: str) -> None:
    """Note one item that could not be read or done, and carry on, as `record_error` in bash.

    Logs `message` as an error and adds it to the report's errors. The run goes on; the
    caller finishes the rest and ends with exit status 2, through `fail` or
    `finalize_report`.
    """
    logger.error("%s", message)
    report.add_error(message)
