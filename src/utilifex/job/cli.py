"""The `utilifex-job` command."""

from __future__ import annotations

import os
import sys
from pathlib import Path
from typing import Annotated, NoReturn

import click
import typer

from utilifex.cli import ShowVersion
from utilifex.job import admission, display, holders, ledger, locks, why
from utilifex.job.errors import (
    NOT_QUIET,
    TOOL_FAILED,
    JobToolError,
    LockWaitExpiredError,
    NotQuietError,
)
from utilifex.job.memory import parse_memory
from utilifex.job.runner import Outcome, Runner, inside, select_runner
from utilifex.job.sizing import sized_memory, supporting_records
from utilifex.job.status import Readings, snapshot

app = typer.Typer(
    name="utilifex-job",
    help="Run a job on a machine several independent processes share.",
    add_completion=False,
    no_args_is_help=True,
)

_SETTINGS = {"allow_interspersed_args": False}
Label = Annotated[str, typer.Argument(help="What the job is, for example the repository.")]
Command = Annotated[list[str], typer.Argument(help="The command and its arguments.")]
Memory = Annotated[
    str | None,
    typer.Option(
        "--memory",
        help="The memory the job declares, such as 6G or 512M. Left out, it is sized from the"
        " label's earlier runs.",
    ),
]


@app.callback()
def options(version: ShowVersion = False) -> None:
    """Run a job on a machine several independent processes share."""
    del version  # read by its eager callback, which prints the version and exits


def _say(line: str) -> None:
    print(f"utilifex-job: {line}", file=sys.stderr, flush=True)


def _finish(outcome: Outcome) -> NoReturn:
    for note in outcome.notes:
        _say(note)
    if outcome.status != 0:
        # A job may itself exit 75 or 125, so say whose status this is.
        _say(f"job exited {outcome.status}")
    raise typer.Exit(outcome.status)


def _run_recorded(runner: Runner, label: str, command: list[str], limit: int, kind: str) -> Outcome:
    """Run the job and append its record to the ledger, whatever its end."""
    started = ledger.now()
    outcome = runner.run(label, command, limit, kind)
    ledger.append(
        locks.state_dir(),
        ledger.Record(
            label=label,
            kind=kind,
            command=command,
            memory=limit,
            enforced=runner.enforces_memory,
            peak_bytes=outcome.peak_bytes,
            peak_kind=outcome.peak_kind,
            events=outcome.events,
            status=outcome.status,
            started=started,
            ended=ledger.now(),
        ),
    )
    return outcome


def _declared(label: str, memory: str | None) -> int:
    """Return the job's memory: what the caller stated, or the size its record supports."""
    if memory is not None:
        return parse_memory(memory)
    records = ledger.read(locks.state_dir())
    sized = sized_memory(label, records)
    if sized is None:
        raise JobToolError(
            f"no record of {label!r} supports a size; state --memory for this run, and later"
            " runs are sized from what it used"
        )
    count = supporting_records(label, records)
    plural = "" if count == 1 else "s"
    _say(f"memory {sized // 2**20}M, sized from {count} record{plural} of {label!r}")
    return sized


def _prepare(label: str, command: list[str], memory: str | None) -> tuple[Runner, int]:
    # With interspersed options off, the parser hands the `--` separator on as an argument.
    if command and command[0] == "--":
        del command[0]
    if not command:
        raise JobToolError("a command is required after the label")
    limit = _declared(label, memory)
    runner = select_runner()
    if not runner.enforces_memory:
        _say(
            "the declared memory is not enforced on this system, which offers no limit for a"
            " process tree; the job is admitted and recorded against it"
        )
    return runner, limit


@app.command(context_settings=_SETTINGS)
def run(label: Label, command: Command, memory: Memory = None) -> None:
    """Run heavy work. It shares the machine with other heavy work, never with a measurement."""
    outer = inside()
    if outer == "measure":
        raise JobToolError(
            "heavy work cannot start inside a measurement: it could only wait on the outer hold"
        )
    runner, limit = _prepare(label, command, memory)
    directory = locks.state_dir()
    entry = admission.Entry.for_process(os.getpid(), label=label, memory=limit, kind="run")
    machine = admission.Machine.this()
    reserve = admission.reserve_bytes(machine.total)
    # Memory first, then the locks: a job waiting for memory must not hold the machine lock,
    # which would keep a measurement out for a job that is not running.
    if outer:
        admission.enter(directory, entry, machine, reserve=reserve)
    else:
        admission.admit(directory, entry, _say, machine, reserve=reserve)
    marker = holders.PlaceRecord(directory, entry)
    try:
        if outer:
            hold = locks.hold_shared_nested(directory, marker)
        else:
            hold = locks.hold_shared(directory, marker, lambda lock: _waiting_at(directory, lock))
        try:
            outcome = _run_recorded(runner, label, command, limit, "run")
        finally:
            hold.release()
    finally:
        admission.leave(directory, entry)
    _finish(outcome)


def _waiting_at(directory: Path, lock: str) -> None:
    """Say who holds the lock a heavy job waits at."""
    _say(why.lock_wait(lock, holders.standings(directory), os.getpid()))


def _refused(directory: Path, expired: LockWaitExpiredError) -> NotQuietError:
    """The refusal of a measurement whose wait ran out, naming what held the machine."""
    try:
        explained = why.refusal(expired, snapshot(directory, Readings.this()), os.getpid())
    except JobToolError as error:
        # Exit 75 stands: the machine was not quiet whether or not the rest could be read.
        explained = (
            f"{expired}; what held it could not be read: {error}\n{admission.STATUS_POINTER}"
        )
    return NotQuietError(explained)


@app.command(context_settings=_SETTINGS)
def measure(
    label: Label,
    command: Command,
    wait: Annotated[
        int,
        typer.Option("--wait", min=0, help="Whole seconds to wait for the machine, at most."),
    ],
    memory: Memory = None,
) -> None:
    """Run a measurement with the machine to itself, after waiting at most --wait seconds."""
    if inside() is not None:
        raise JobToolError(
            "a measurement cannot start inside a job: it would wait on the outer hold until"
            " --wait ran out"
        )
    runner, limit = _prepare(label, command, memory)
    directory = locks.state_dir()
    entry = admission.Entry.for_process(os.getpid(), label=label, memory=limit, kind="measure")
    machine = admission.Machine.this()
    try:
        hold = locks.hold_exclusive(directory, wait, holders.PlaceRecord(directory, entry))
    except LockWaitExpiredError as expired:
        raise _refused(directory, expired) from expired
    try:
        admission.enter(directory, entry, machine, reserve=admission.reserve_bytes(machine.total))
        listed = runner.listed_jobs()
        if listed:
            raise NotQuietError(
                "job scopes are listed while the lock is free (a job that skipped the tool, or"
                f" one whose tool was killed): {' '.join(listed)}\n{admission.STATUS_POINTER}"
            )
        _say(f"quiet window held after {hold.waited_seconds:.0f} s of waiting")
        outcome = _run_recorded(runner, label, command, limit, "measure")
    finally:
        admission.leave(directory, entry)
        hold.release()
    _finish(outcome)


@app.command(name="status")
def status(
    json_output: Annotated[
        bool,
        typer.Option("--json", help="Print one JSON document with exact byte counts."),
    ] = False,
) -> None:
    """Show what runs, what waits and why. Takes no lock and changes nothing."""
    report = snapshot(locks.state_path(), Readings.this())
    print(display.as_json(report) if json_output else display.as_table(report))


def main() -> NoReturn:
    """Run the command line, mapping every failure of the tool itself to its reserved status."""
    try:
        # Outside standalone mode a `typer.Exit` comes back as the returned status.
        status = app(standalone_mode=False)
    except NotQuietError as error:
        first, *rest = str(error).splitlines() or [""]
        _say(f"not quiet: {first}")
        for line in rest:
            _say(line)
        sys.exit(NOT_QUIET)
    except JobToolError as error:
        _say(str(error))
        sys.exit(TOOL_FAILED)
    except click.exceptions.Exit as done:
        sys.exit(done.exit_code)
    except click.ClickException as error:
        _say(error.format_message())
        sys.exit(TOOL_FAILED)
    except click.Abort:
        sys.exit(130)
    sys.exit(status or 0)


if __name__ == "__main__":
    main()
