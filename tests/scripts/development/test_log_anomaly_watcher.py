"""Tests for `scripts/development/log-anomaly-watcher.py`, run from its command line.

journalctl is replaced by a stand-in first on PATH that prints lines and exits with a given
status. `journalctl --follow` "continuously print[s] new entries as they are appended to the
journal" (man journalctl, -f): it does not end by itself, so a follow stream that ends is a
journal that stopped being read.
"""

from __future__ import annotations

import json
import os
from datetime import timedelta
from pathlib import Path

import pytest

from script_runner import example_argvs, run_script, stand_in
from utilifex.cli import MAX_DAYS_AGO

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT_PATH = REPO_ROOT / "scripts" / "development" / "log-anomaly-watcher.py"


def _journalctl(tmp_path: Path, lines: str, status: int, stderr: str = "") -> dict[str, str]:
    """A journalctl stand-in that prints LINES (and STDERR to stderr), then exits STATUS."""
    bin_dir = tmp_path / "bin"
    (tmp_path / "journal.out").write_text(lines, encoding="utf-8")
    stand_in(
        bin_dir,
        "journalctl",
        f'printf "%s\\n" "$*" > "{tmp_path / "journal.args"}"\n'
        f'cat "{tmp_path / "journal.out"}"\n'
        f"printf '%s' '{stderr}' >&2\n"
        f"exit {status}\n",
        interpreter="/bin/sh",
    )
    return {**os.environ, "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}"}


def _run(
    tmp_path: Path, *args: str, env: dict[str, str] | None = None
) -> tuple[int, dict[str, object], str, str]:
    report = tmp_path / "r.json"
    result = run_script(SCRIPT_PATH, *args, "--json-report", str(report), env=env, timeout=60)
    payload: dict[str, object] = json.loads(report.read_text(encoding="utf-8"))
    return result.returncode, payload, result.stdout, result.stderr


def _log(tmp_path: Path, text: str) -> str:
    path = tmp_path / "x.log"
    path.write_text(text, encoding="utf-8")
    return str(path)


def test_help_exits_zero() -> None:
    result = run_script(SCRIPT_PATH, "--help")
    assert result.returncode == 0
    assert "--pattern" in result.stdout


def test_requires_source(tmp_path: Path) -> None:
    rc, _, _, _ = _run(tmp_path, "--pattern", "x=foo")
    assert rc == 2


def test_requires_pattern(tmp_path: Path) -> None:
    rc, _, _, _ = _run(tmp_path, "--file", _log(tmp_path, "hi\n"))
    assert rc == 2


def test_once_counts_every_match_in_the_input(tmp_path: Path) -> None:
    log = _log(tmp_path, "ERROR a\nINFO ok\nERROR b\nERROR c\n")
    rc, payload, stdout, _ = _run(tmp_path, "--file", log, "--once", "--pattern", "err=ERROR:3")
    assert rc == 1
    assert payload["counts"] == {"hits_err": 3, "alerts": 1}
    alert = json.loads(stdout.splitlines()[0])
    assert alert["pattern"] == "err"
    assert alert["hits"] == 3


def test_once_below_the_threshold_exits_0(tmp_path: Path) -> None:
    log = _log(tmp_path, "ERROR a\nERROR b\n")
    rc, payload, _, _ = _run(tmp_path, "--file", log, "--once", "--pattern", "err=ERROR:3")
    assert rc == 0
    assert payload["counts"] == {"hits_err": 2, "alerts": 0}


def test_window_with_once_is_refused(tmp_path: Path) -> None:
    """--once reads its input in one go, so a time window would mean nothing."""
    log = _log(tmp_path, "ERROR a\n")
    rc, payload, _, stderr = _run(
        tmp_path, "--file", log, "--once", "--window", "30", "--pattern", "err=ERROR"
    )
    assert rc == 2
    assert "--window" in stderr
    assert payload["status"] == "failure"


def test_a_regex_ending_in_digits_takes_an_explicit_threshold(tmp_path: Path) -> None:
    log = _log(tmp_path, "connect to port:443 refused\n")
    rc, payload, _, _ = _run(tmp_path, "--file", log, "--pattern", "p=port:443:1")
    assert rc == 1
    assert payload["counts"] == {"hits_p": 1, "alerts": 1}


@pytest.mark.parametrize("bad", ["no-equals", "=ERROR", "x=ERROR:0", "x=(unclosed"])
def test_a_bad_pattern_exits_2(tmp_path: Path, bad: str) -> None:
    rc, _, _, _ = _run(tmp_path, "--file", _log(tmp_path, "x\n"), "--pattern", bad)
    assert rc == 2


def test_a_missing_file_exits_2(tmp_path: Path) -> None:
    rc, payload, _, _ = _run(tmp_path, "--file", str(tmp_path / "nope.log"), "--pattern", "x=y")
    assert rc == 2
    assert payload["status"] == "failure"


def test_an_unreadable_file_exits_2(tmp_path: Path) -> None:
    """The --file option itself refuses a path it cannot read (click.Path, readable=True)."""
    log = Path(_log(tmp_path, "ERROR\n"))
    log.chmod(0)
    try:
        result = run_script(SCRIPT_PATH, "--file", str(log), "--pattern", "x=ERROR")
    finally:
        log.chmod(0o600)
    assert result.returncode == 2
    assert "not readable" in result.stderr


def test_once_reports_a_failed_journalctl_and_shows_its_message(tmp_path: Path) -> None:
    env = _journalctl(tmp_path, "", 1, stderr="Failed to parse timestamp: garbage")
    rc, payload, _, stderr = _run(
        tmp_path,
        "--journalctl",
        "nginx",
        "--once",
        "--since",
        "garbage",
        "--pattern",
        "oom=Out of memory:1",
        env=env,
    )
    assert rc == 2
    assert payload["status"] == "failure"
    assert "Failed to parse timestamp" in stderr
    assert "--since garbage" in (tmp_path / "journal.args").read_text(encoding="utf-8")


def test_once_reads_journalctl_lines(tmp_path: Path) -> None:
    env = _journalctl(tmp_path, "kernel: Out of memory: kill\n", 0)
    rc, payload, _, _ = _run(
        tmp_path, "--journalctl", "", "--once", "--pattern", "oom=Out of memory", env=env
    )
    assert rc == 1
    assert payload["counts"] == {"hits_oom": 1, "alerts": 1}


def test_follow_reports_a_failing_journalctl(tmp_path: Path) -> None:
    env = _journalctl(tmp_path, "INFO ok\n", 1, stderr="No journal files were found.")
    rc, payload, _, _ = _run(
        tmp_path, "--journalctl", "nginx", "--follow", "--pattern", "oom=Out of memory", env=env
    )
    assert rc == 2
    assert payload["status"] == "failure"


def test_follow_reports_a_journal_stream_that_ended(tmp_path: Path) -> None:
    env = _journalctl(tmp_path, "INFO ok\n", 0)
    rc, payload, _, _ = _run(
        tmp_path, "--journalctl", "nginx", "--follow", "--pattern", "oom=Out of memory", env=env
    )
    assert rc == 2
    errors = payload["errors"]
    assert isinstance(errors, list)
    assert "ended" in json.dumps(errors)


def test_dry_run_reads_nothing(tmp_path: Path) -> None:
    env = _journalctl(tmp_path, "", 1)
    rc, payload, _, _ = _run(
        tmp_path, "--journalctl", "nginx", "--pattern", "x=y", "--dry-run", env=env
    )
    assert rc == 0
    assert payload["status"] == "dry-run"
    assert not (tmp_path / "journal.args").exists()


def test_the_header_examples_paste_into_a_shell(tmp_path: Path) -> None:
    """bash, given the Examples as the module docstring renders them, runs two commands.

    A stand-in of the script's name, first on PATH, records the words bash passes it. Each
    recorded command line then runs against the real script: the first on a syslog under
    tmp_path, the second on a journalctl stand-in printing ten `[error]` lines.
    """
    argvs = example_argvs(SCRIPT_PATH, tmp_path)
    assert argvs == [
        [
            "--file",
            "/var/log/syslog",
            "--once",
            "--pattern",
            "oom=Out of memory:1",
            "--pattern",
            "segv=SIGSEGV|segfault:1",
        ],
        [
            "--journalctl",
            "nginx",
            "--follow",
            "--window",
            "30",
            "--pattern",
            "errors=\\[error\\]:10",
        ],
    ]
    syslog = _log(tmp_path, "kernel: Out of memory: kill\napp[7]: segfault at 0\n")
    first = [syslog if arg == "/var/log/syslog" else arg for arg in argvs[0]]
    rc, payload, _, _ = _run(tmp_path, *first)
    assert rc == 1
    assert payload["counts"] == {"hits_oom": 1, "hits_segv": 1, "alerts": 2}
    # --follow ends only when the journal stream does, which is exit 2 after the alert.
    rc, _, stdout, _ = _run(tmp_path, *argvs[1], env=_journalctl(tmp_path, "[error] x\n" * 10, 0))
    assert rc == 2
    assert json.loads(stdout)["hits"] == 10


# The window reaches back from now in float seconds (`now - window`), as far as the library's
# MAX_DAYS_AGO, back to 0001-01-01; a longer one would end the run in an OverflowError traceback.
MAX_WINDOW_S = int(timedelta(days=MAX_DAYS_AGO).total_seconds())


@pytest.mark.parametrize(
    "value",
    [str(2**63), str(2**64), "1" + "0" * 309, "-1", "0"],
    ids=["2^63", "2^64", "10^309", "-1", "0"],
)
def test_a_window_out_of_range_exits_2_naming_it(tmp_path: Path, value: str) -> None:
    env = _journalctl(tmp_path, "ERROR a\n", 0)
    result = run_script(
        SCRIPT_PATH,
        "--journalctl",
        "",
        "--follow",
        "--window",
        value,
        "--pattern",
        "e=ERROR",
        env=env,
        timeout=60,
    )
    assert result.returncode == 2
    assert "--window" in result.stderr
    assert "Traceback" not in result.stderr
    assert not (tmp_path / "journal.args").exists()


@pytest.mark.parametrize("value", [2**31, MAX_WINDOW_S])
def test_a_long_window_is_used(tmp_path: Path, value: int) -> None:
    env = _journalctl(tmp_path, "ERROR a\n", 0)
    rc, _, stdout, stderr = _run(
        tmp_path,
        "--journalctl",
        "",
        "--follow",
        "--window",
        str(value),
        "--pattern",
        "e=ERROR",
        env=env,
    )
    assert rc == 2  # the journal stream ended
    assert "Traceback" not in stderr
    assert json.loads(stdout)["window_seconds"] == value


def test_once_alerts_only_for_the_patterns_that_reach_their_threshold(tmp_path: Path) -> None:
    """One JSON line per alerting pattern, its first matching line as the sample; a warning."""
    log = _log(tmp_path, "INFO start\nERROR first\nWARN w\nERROR second\n")
    rc, payload, stdout, stderr = _run(
        tmp_path, "--file", log, "--once", "--pattern", "err=ERROR:2", "--pattern", "warn=WARN:2"
    )
    assert rc == 1
    assert payload["counts"] == {"hits_err": 2, "hits_warn": 1, "alerts": 1}
    assert [json.loads(line) for line in stdout.splitlines()] == [
        {"pattern": "err", "threshold": 2, "hits": 2, "sample_line": "ERROR first"}
    ]
    assert "ALERT: err 2>=2" in stderr
    assert "ALERT: warn" not in stderr


def test_follow_alerts_once_per_cooldown_with_its_window(tmp_path: Path) -> None:
    """Help: at most one alert per pattern per 60 seconds; the alert names its window."""
    env = _journalctl(tmp_path, "ERROR x\n" * 5, 0)
    rc, _, stdout, stderr = _run(
        tmp_path, "--journalctl", "", "--follow", "--pattern", "err=ERROR:2", env=env
    )
    assert rc == 2  # the journal stream ended
    [alert] = [json.loads(line) for line in stdout.splitlines()]
    assert alert["pattern"] == "err"
    assert alert["hits"] == 2
    assert alert["window_seconds"] == 60
    assert "ALERT: err 2>=2 within 60s" in stderr


def test_journalctl_is_read_without_a_pager_as_bare_messages(tmp_path: Path) -> None:
    env = _journalctl(tmp_path, "", 0)
    _run(tmp_path, "--journalctl", "nginx", "--pattern", "x=y", env=env)
    args = (tmp_path / "journal.args").read_text(encoding="utf-8")
    assert args == "--no-pager --output=cat --unit nginx\n"


def test_an_empty_unit_reads_every_unit_and_follow_follows(tmp_path: Path) -> None:
    env = _journalctl(tmp_path, "", 0)
    _run(tmp_path, "--journalctl", "", "--follow", "--pattern", "x=y", env=env)
    args = (tmp_path / "journal.args").read_text(encoding="utf-8")
    assert args == "--no-pager --output=cat --follow\n"


def test_both_sources_are_refused(tmp_path: Path) -> None:
    env = _journalctl(tmp_path, "ERROR\n", 0)
    rc, payload, _, stderr = _run(
        tmp_path,
        "--journalctl",
        "",
        "--file",
        _log(tmp_path, "ERROR\n"),
        "--pattern",
        "e=ERROR",
        env=env,
    )
    assert rc == 2
    assert "exactly one of --journalctl or --file" in stderr
    assert payload["status"] == "failure"
    assert not (tmp_path / "journal.args").exists()


def test_a_missing_journalctl_exits_2_naming_it(tmp_path: Path) -> None:
    empty_bin = tmp_path / "empty-bin"
    empty_bin.mkdir()
    env = {**os.environ, "PATH": str(empty_bin)}
    rc, payload, _, stderr = _run(tmp_path, "--journalctl", "", "--pattern", "x=y", env=env)
    assert rc == 2
    assert "journalctl is not installed" in stderr
    assert payload["status"] == "failure"


def test_a_pattern_name_given_twice_is_refused(tmp_path: Path) -> None:
    """Each name keys one count in the report, so a second rule of one name would be lost."""
    log = _log(tmp_path, "ERROR a\nWARN b\n")
    rc, payload, _, stderr = _run(
        tmp_path, "--file", log, "--pattern", "e=ERROR", "--pattern", "e=WARN"
    )
    assert rc == 2
    assert "--pattern e" in stderr
    assert payload["status"] == "failure"


def test_since_with_a_file_is_refused(tmp_path: Path) -> None:
    """--since narrows journalctl; a file has no such filter, so it would be ignored."""
    log = _log(tmp_path, "ERROR a\n")
    rc, payload, _, stderr = _run(
        tmp_path, "--file", log, "--since", "yesterday", "--pattern", "e=ERROR"
    )
    assert rc == 2
    assert "--since" in stderr
    assert payload["status"] == "failure"


@pytest.mark.parametrize("threshold", [2**31, 2**63, 2**64])
def test_a_threshold_past_every_match_counts_without_alerting(
    tmp_path: Path, threshold: int
) -> None:
    """A threshold is compared as a whole number only, so any size of it is a threshold."""
    log = _log(tmp_path, "ERROR a\n")
    rc, payload, stdout, stderr = _run(tmp_path, "--file", log, "--pattern", f"e=ERROR:{threshold}")
    assert rc == 0, stderr
    assert payload["counts"] == {"hits_e": 1, "alerts": 0}
    assert stdout == ""
