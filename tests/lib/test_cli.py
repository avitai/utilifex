"""Tests for `utilifex.cli`, the Typer-based CLI base."""

from __future__ import annotations

import json
import logging
import os
import subprocess
from pathlib import Path

import click
import pytest
import typer
import typer.core
from typer.testing import CliRunner

from script_runner import run_script
from utilifex import __version__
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
    record_error,
)
from utilifex.proc import is_dry_run
from utilifex.report import Report

runner = CliRunner()


def _make_dummy_app() -> typer.Typer:
    """Build an app exercising the universal-flag annotations."""
    app = build_app(name="demo", category="lib", help_text="a demo")

    @app.callback(invoke_without_command=True)
    def main(  # pyright: ignore[reportUnusedFunction]
        ctx: typer.Context,
        message: str = typer.Option("hi", "--message"),
        dry_run: DryRun = False,
        json_report: JsonReport = None,
        log_level: LogLevel = "INFO",
        version: ShowVersion = False,
    ) -> None:
        del version  # eager callback
        prepare_context(
            ctx,
            name="demo",
            category="lib",
            dry_run=dry_run,
            json_report=json_report,
            log_level=log_level,
        )
        cli = get_context(ctx)
        typer.echo(f"dry_run={cli.dry_run} message={message}")

    return app


def test_version_flag_prints_version() -> None:
    app = _make_dummy_app()
    result = runner.invoke(app, ["--version"])
    assert result.exit_code == 0
    assert __version__ in result.stdout


def test_help_flag_renders_universal_flags() -> None:
    app = _make_dummy_app()
    result = runner.invoke(app, ["--help"])
    assert result.exit_code == 0
    assert "demo" in result.stdout
    assert "--dry-run" in result.stdout
    assert "--json-report" in result.stdout
    assert "--log-level" in result.stdout


def test_dry_run_flag_propagates_to_context() -> None:
    app = _make_dummy_app()
    result = runner.invoke(app, ["--dry-run"])
    assert result.exit_code == 0
    assert "dry_run=True" in result.stdout


def test_typer_builds_on_the_click_the_package_imports() -> None:
    # utilifex.cli reads a parameter's source with click's ParameterSource and extends typer's
    # group, and utilifex.job.cli catches click's exceptions: true only of a typer built on
    # click itself. typer 0.26 carries its own copy, and --dry-run goes unseen under it
    # (pyproject.toml bounds typer below 0.26).
    assert issubclass(typer.core.TyperGroup, click.Group)
    assert issubclass(typer.Context, click.Context)
    assert typer.Exit is click.exceptions.Exit


def test_the_usage_line_of_an_app_without_subcommands_names_no_command() -> None:
    # Click's group usage ends "COMMAND [ARGS]...", which a script without subcommands takes not.
    result = runner.invoke(_make_operand_app(), ["--help"])

    assert result.exit_code == 0
    usage = next(line for line in result.stdout.splitlines() if "Usage:" in line)
    assert "COMMAND" not in usage
    assert "[OPTIONS] PATH" in usage


def test_default_invocation_runs_without_subcommand() -> None:
    app = _make_dummy_app()
    result = runner.invoke(app, ["--message", "hello"])
    assert result.exit_code == 0
    assert "message=hello" in result.stdout


def _make_operand_app() -> typer.Typer:
    """The pattern docs/style.md shows: a positional argument, then the universal flags."""
    app = build_app(name="demo", category="lib")

    @app.callback(invoke_without_command=True)
    def main(  # pyright: ignore[reportUnusedFunction]
        path: str = typer.Argument(...),
        keep: str = typer.Option("1", "--keep"),
        dry_run: DryRun = False,
    ) -> None:
        typer.echo(f"path={path} keep={keep} dry_run={dry_run}")

    return app


# docs/style.md, "Universal CLI flags", the rule the shell scripts keep: getopt(3)'s "getopt()
# permutes the contents of argv as it scans, so that eventually all the nonoptions are at the
# end". An option stands before or after an operand; an option's value is never read as an
# option; after `--` every word is an operand.
@pytest.mark.parametrize(
    ("args", "expected"),
    [
        (["--dry-run", "x"], "path=x keep=1 dry_run=True"),
        (["x", "--dry-run"], "path=x keep=1 dry_run=True"),
        (["x", "--keep", "3", "-n"], "path=x keep=3 dry_run=True"),
        (["--keep", "-n", "x"], "path=x keep=-n dry_run=False"),
        (["--", "--dry-run"], "path=--dry-run keep=1 dry_run=False"),
    ],
)
def test_an_option_is_read_before_or_after_an_operand(args: list[str], expected: str) -> None:
    result = runner.invoke(_make_operand_app(), args)
    assert result.exit_code == 0, result.output
    assert result.stdout.strip() == expected


def test_finalize_report_writes_to_path(tmp_path: Path) -> None:
    target = tmp_path / "out.json"
    report = Report.start("demo", "lib")
    report.set_count("ok", 1)
    finalize_report(report, "success", 0, json_report=target)
    payload = json.loads(target.read_text(encoding="utf-8"))
    assert payload["status"] == "success"
    assert payload["counts"] == {"ok": 1}


def test_finalize_report_no_op_without_path() -> None:
    report = Report.start("demo", "lib")
    finalize_report(report, "success", 0, json_report=None)
    assert report.status == "success"


def test_get_context_raises_when_uninitialized() -> None:
    """If a script forgets to call prepare_context(), get_context() fails loudly."""

    app = build_app(name="x", category="y")

    captured: list[Exception] = []

    @app.callback(invoke_without_command=True)
    def main(ctx: typer.Context) -> None:  # pyright: ignore[reportUnusedFunction]
        try:
            get_context(ctx)
        except RuntimeError as e:
            captured.append(e)

    result = runner.invoke(app, [])
    assert result.exit_code == 0
    assert len(captured) == 1
    assert "not initialized" in str(captured[0])


def test_fail_raises_exit_2_by_default() -> None:
    report = Report.start("demo", "lib")
    with pytest.raises(typer.Exit) as excinfo:
        fail(report, "spec file not found: x.toml", json_report=None)
    assert excinfo.value.exit_code == 2


def test_fail_raises_exit_with_the_code_given() -> None:
    report = Report.start("demo", "lib")
    with pytest.raises(typer.Exit) as excinfo:
        fail(report, "a finding", json_report=None, exit_code=1)
    assert excinfo.value.exit_code == 1


def test_fail_finalizes_the_report_as_a_failure_with_the_message() -> None:
    report = Report.start("demo", "lib")
    with pytest.raises(typer.Exit):
        fail(report, "could not parse spec", json_report=None, exit_code=3)
    assert report.status == "failure"
    assert report.exit_code == 3
    assert report.errors == ["could not parse spec"]


def test_fail_writes_the_report_when_asked(tmp_path: Path) -> None:
    target = tmp_path / "out.json"
    report = Report.start("demo", "lib")
    with pytest.raises(typer.Exit):
        fail(report, "inventory not found", json_report=target)
    payload = json.loads(target.read_text(encoding="utf-8"))
    assert payload["status"] == "failure"
    assert payload["exit_code"] == 2
    assert payload["errors"] == ["inventory not found"]


def test_fail_writes_nothing_without_a_report_path(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.chdir(tmp_path)
    report = Report.start("demo", "lib")
    with pytest.raises(typer.Exit):
        fail(report, "boom", json_report=None)
    assert list(tmp_path.iterdir()) == []


def test_fail_logs_the_message_as_an_error(caplog: pytest.LogCaptureFixture) -> None:
    report = Report.start("demo", "lib")
    with caplog.at_level(logging.ERROR), pytest.raises(typer.Exit):
        fail(report, "journalctl exited 1", json_report=None)
    assert [(r.levelno, r.getMessage()) for r in caplog.records] == [
        (logging.ERROR, "journalctl exited 1")
    ]


def test_record_error_logs_and_adds_the_message_and_carries_on(
    caplog: pytest.LogCaptureFixture,
) -> None:
    report = Report.start("t", "lib")
    with caplog.at_level(logging.ERROR):
        record_error(report, "could not read a.sql")
        record_error(report, "could not read b.sql")
    assert report.errors == ["could not read a.sql", "could not read b.sql"]
    assert [r.getMessage() for r in caplog.records] == report.errors
    assert report.status == "running"


@pytest.mark.parametrize("where", ["directory", "missing parent"])
def test_finalize_report_that_cannot_be_written_exits_2_naming_it(
    tmp_path: Path, where: str, caplog: pytest.LogCaptureFixture
) -> None:
    target = tmp_path if where == "directory" else tmp_path / "absent" / "r.json"
    report = Report.start("demo", "lib")
    with pytest.raises(typer.Exit) as exited:
        finalize_report(report, "success", 0, json_report=target)
    assert exited.value.exit_code == 2
    assert str(target) in caplog.text


@pytest.mark.parametrize("args", [["--log-level=BOGUS"], ["--log-level", "loud"], ["--log-level="]])
def test_an_unknown_log_level_is_refused_with_exit_2(args: list[str]) -> None:
    # As args_parse_common in lib/bash/args.sh: an unknown level is refused, not read as INFO.
    result = CliRunner().invoke(_make_dummy_app(), args)
    assert result.exit_code == 2
    assert "--log-level" in result.output


def test_an_unknown_log_level_in_the_environment_is_refused_with_exit_2() -> None:
    result = CliRunner().invoke(_make_dummy_app(), [], env={"UTILIFEX_LOG_LEVEL": "LOUD"})
    assert result.exit_code == 2


@pytest.mark.parametrize("level", ["DEBUG", "info", "Warn", "WARNING", "error", "ERR"])
def test_every_log_level_is_accepted_in_any_case(level: str) -> None:
    result = CliRunner().invoke(_make_dummy_app(), ["--log-level", level])
    assert result.exit_code == 0, result.output


@pytest.mark.parametrize("value", ["true", "yes", "on", "TRUE", "2", " 1", "false", "no"])
def test_a_dry_run_value_in_the_environment_that_is_not_0_or_1_is_refused(value: str) -> None:
    # lib/bash/dryrun.sh refuses the same values; Click alone would read "true" as a dry run
    # where bash would run for real.
    result = CliRunner().invoke(_make_dummy_app(), [], env={"DRY_RUN": value})
    assert result.exit_code == 2
    assert "DRY_RUN" in result.output
    assert "dry_run=" not in result.output


@pytest.mark.parametrize(
    ("value", "args", "expected"),
    [
        ("1", [], "dry_run=True"),
        ("0", [], "dry_run=False"),
        ("", [], "dry_run=False"),
        ("0", ["--dry-run"], "dry_run=True"),
        ("1", ["--no-dry-run"], "dry_run=False"),
    ],
)
def test_the_command_line_wins_over_dry_run_in_the_environment(
    value: str, args: list[str], expected: str
) -> None:
    result = CliRunner().invoke(_make_dummy_app(), args, env={"DRY_RUN": value})
    assert result.exit_code == 0, result.output
    assert expected in result.output


def test_a_real_run_tells_utilifex_proc_it_is_real(monkeypatch: pytest.MonkeyPatch) -> None:
    # --no-dry-run over DRY_RUN=1: utilifex.proc.run reads DRY_RUN, so it must read "0".
    monkeypatch.setenv("DRY_RUN", "1")
    result = CliRunner().invoke(_make_dummy_app(), ["--no-dry-run"])
    assert result.exit_code == 0
    assert is_dry_run() is False


# How a run ends besides its own `typer.Exit`, checked on a script run as a child process: the
# guard sits in the app's `__call__`, which CliRunner does not go through.
_ENDINGS_SCRIPT = """
import os, signal, sys, tempfile
from pathlib import Path
import typer
from utilifex.cli import DryRun, JsonReport, LogLevel, build_app, get_context, prepare_context
from utilifex.report import Report

app = build_app(name="demo", category="lib")


@app.callback(invoke_without_command=True)
def main(
    ctx: typer.Context,
    action: str = typer.Option("ok", "--action"),
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
) -> None:
    prepare_context(ctx, name="demo", category="lib", dry_run=dry_run,
                    json_report=json_report, log_level=log_level)
    get_context(ctx)
    Report.start("demo", "lib")
    with tempfile.TemporaryDirectory(dir=os.environ["WORK"]) as tmp:
        (Path(tmp) / "secret").write_text("x")
        if action == "raise":
            raise RuntimeError("boom")
        if action.startswith("SIG"):
            os.kill(os.getpid(), getattr(signal, action))
            signal.pause()


if __name__ == "__main__":
    app()
"""


def _run_ending(tmp_path: Path, *args: str) -> subprocess.CompletedProcess[str]:
    script = tmp_path / "demo.py"
    script.write_text(_ENDINGS_SCRIPT, encoding="utf-8")
    work = tmp_path / "work"
    work.mkdir(exist_ok=True)
    env = {**os.environ, "WORK": str(work), "XDG_STATE_HOME": str(tmp_path / "state")}
    env.pop("DRY_RUN", None)
    return run_script(script, *args, env=env, timeout=60)


def test_an_exception_that_escapes_a_script_is_an_internal_error_exit_2(tmp_path: Path) -> None:
    done = _run_ending(tmp_path, "--action", "raise", "--json-report", str(tmp_path / "r.json"))
    assert done.returncode == 2
    assert "internal error: RuntimeError: boom" in done.stderr
    assert "Traceback" not in done.stderr
    payload = json.loads((tmp_path / "r.json").read_text(encoding="utf-8"))
    assert payload["status"] == "failure"
    assert payload["exit_code"] == 2
    assert payload["errors"] == ["internal error: RuntimeError: boom"]
    assert list((tmp_path / "work").iterdir()) == []


def test_the_traceback_of_an_internal_error_is_shown_at_debug(tmp_path: Path) -> None:
    done = _run_ending(tmp_path, "--action", "raise", "--log-level", "DEBUG")
    assert done.returncode == 2
    assert "Traceback" in done.stderr
    assert 'raise RuntimeError("boom")' in done.stderr


@pytest.mark.parametrize("name", ["SIGTERM", "SIGHUP", "SIGINT"])
def test_hup_int_and_term_unwind_the_run_and_end_it_with_130(tmp_path: Path, name: str) -> None:
    # Python's default for SIGTERM and SIGHUP ends the process without unwinding: the
    # temporary directory would stay behind, and no report would say why the run ended.
    done = _run_ending(tmp_path, "--action", name, "--json-report", str(tmp_path / "r.json"))
    assert done.returncode == 130, done.stderr
    payload = json.loads((tmp_path / "r.json").read_text(encoding="utf-8"))
    assert payload["status"] == "failure"
    assert payload["exit_code"] == 130
    assert payload["errors"] == [f"interrupted by {name}"]
    assert list((tmp_path / "work").iterdir()) == []


# A held script (docs/style.md, "Required header": `Status: held` and a `Held-Reason:`) says so
# on the first line of its --help, a subcommand's included, and once, at WARN, on every run; then
# it runs. utilifex.cli reads the header of the script being run, sys.argv[0].
_HELD_SCRIPT = '''#!/usr/bin/env python3
"""Purpose: a demo.

Tags: demo
OS: both
{status}
"""
import typer
from utilifex.cli import DryRun, JsonReport, LogLevel, build_app, prepare_context

app = build_app(name="demo", category="lib", subcommands=True)


@app.callback()
def main(dry_run: DryRun = False) -> None:
    """A demo."""


sub = typer.Typer(help="A subcommand.")
app.add_typer(sub, name="sub")


@sub.callback(invoke_without_command=True)
def sub_main(
    ctx: typer.Context, dry_run: DryRun = False, json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
) -> None:
    prepare_context(
        ctx, name="demo", category="lib", dry_run=dry_run, json_report=json_report,
        log_level=log_level,
    )
    typer.echo("ran")


if __name__ == "__main__":
    app()
'''
_HELD = "Status: held\nHeld-Reason: new: not yet reviewed"


def _held(tmp_path: Path, status: str, *args: str) -> subprocess.CompletedProcess[str]:
    script = tmp_path / "demo.py"
    script.write_text(_HELD_SCRIPT.format(status=status), encoding="utf-8")
    return run_script(script, *args, env={**os.environ, "XDG_STATE_HOME": str(tmp_path)})


@pytest.mark.parametrize("args", [["--help"], ["sub", "--help"]], ids=["app", "subcommand"])
def test_a_held_scripts_help_says_so_on_its_first_line(tmp_path: Path, args: list[str]) -> None:
    done = _held(tmp_path, _HELD, *args)
    assert done.returncode == 0, done.stderr
    assert done.stdout.splitlines()[0] == "HELD, not yet released: new: not yet reviewed"


def test_a_held_script_warns_once_that_it_is_held_and_then_runs(tmp_path: Path) -> None:
    done = _held(tmp_path, _HELD, "sub", "--dry-run")
    assert done.returncode == 0, done.stderr
    assert done.stdout == "ran\n"
    warnings = [line for line in done.stderr.splitlines() if "held" in line]
    assert len(warnings) == 1, done.stderr
    # The level as lib/bash/log.sh writes it, "[WARN]", never Python's own name for it.
    assert warnings[0].endswith("[WARN] held, not yet released: new: not yet reviewed")


@pytest.mark.parametrize("status", ["Status: relesed", "Status:", "Stat: held"])
@pytest.mark.parametrize("args", [["sub"], ["--help"], ["sub", "--help"]])
def test_a_misspelt_or_missing_status_exits_2_naming_the_file(
    tmp_path: Path, status: str, args: list[str]
) -> None:
    """Neither state: not run as released, not called held (header_status in bash, too)."""
    done = _held(tmp_path, status, *args)
    assert done.returncode == 2, done.stdout + done.stderr
    assert str(tmp_path / "demo.py") in done.stderr
    assert "Status" in done.stderr
    assert "ran" not in done.stdout
    assert "HELD" not in done.stdout


def test_a_released_script_says_nothing_of_its_status(tmp_path: Path) -> None:
    helped = _held(tmp_path, "Status: released", "--help")
    ran = _held(tmp_path, "Status: released", "sub")
    assert "HELD" not in helped.stdout
    assert ran.returncode == 0
    assert "held" not in ran.stderr
