"""Tests for `scripts/database/replication-lag-monitor.py`.

`psql` and `mysql` are stand-ins first on PATH: each records its arguments and prints the
output, stderr and exit status a test gives it, so no test needs a database server.
"""

from __future__ import annotations

import json
import os
from pathlib import Path

from script_runner import run_script, stand_in

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT_PATH = REPO_ROOT / "scripts" / "database" / "replication-lag-monitor.py"
SEP = "\x1f"
GIB = 1024**3

_FAKE = r"""
import json, os, sys, time
args = sys.argv[1:]
with open(os.environ["ARGV_LOG"], "a") as log:
    log.write(json.dumps(args) + "\n")
time.sleep(float(os.environ.get("FAKE_SLEEP", "0")))
query = args[-1]
if "SLAVE" in query and "FAKE_LEGACY_OUT" in os.environ:
    sys.stdout.write(os.environ["FAKE_LEGACY_OUT"])
    sys.exit(0)
sys.stdout.write(os.environ.get("FAKE_OUT", ""))
sys.stderr.write(os.environ.get("FAKE_ERR", ""))
sys.exit(int(os.environ.get("FAKE_RC", "0")))
"""


def _run(tmp_path: Path, *args: str, **fake: str) -> tuple[int, dict[str, object], str]:
    bin_dir = tmp_path / "bin"
    for name in ("psql", "mysql"):
        stand_in(bin_dir, name, _FAKE)
    env = {
        **os.environ,
        "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
        "ARGV_LOG": str(tmp_path / "argv.log"),
        **fake,
    }
    report = tmp_path / "r.json"
    result = run_script(SCRIPT_PATH, *args, "--json-report", str(report), env=env)
    payload: dict[str, object] = json.loads(report.read_text(encoding="utf-8"))
    return result.returncode, payload, result.stdout + result.stderr


def _pg_row(name: str, lag: str, behind: str, state: str = "streaming") -> str:
    return SEP.join([name, "10.0.0.5", lag, behind, state]) + "\n"


def _calls(tmp_path: Path) -> list[list[str]]:
    lines = (tmp_path / "argv.log").read_text(encoding="utf-8").splitlines()
    return [json.loads(line) for line in lines]


def _counts(payload: dict[str, object]) -> dict[str, object]:
    counts = payload["counts"]
    assert isinstance(counts, dict)
    return counts  # type: ignore[return-value]


def _mysql(io: str, sql: str, seconds: str, channel: str = "", row: int = 1) -> str:
    return (
        f"*************************** {row}. row ***************************\n"
        f"             Replica_IO_Running: {io}\n"
        f"            Replica_SQL_Running: {sql}\n"
        f"          Seconds_Behind_Source: {seconds}\n"
        f"                    Source_Host: db1\n"
        f"                  Last_IO_Error: {'' if io == 'Yes' else 'error connecting'}\n"
        f"                 Last_SQL_Error: \n"
        f"                   Channel_Name: {channel}\n"
    )


# -------------------- arguments --------------------


def test_help_exits_zero() -> None:
    result = run_script(SCRIPT_PATH, "--help")
    assert result.returncode == 0
    assert "replication" in result.stdout.lower()


def test_invalid_kind_errors(tmp_path: Path) -> None:
    result = run_script(SCRIPT_PATH, "--kind", "sqlite", "--json-report", str(tmp_path / "r.json"))
    assert result.returncode == 2


def test_dry_run_skips_psql(tmp_path: Path) -> None:
    rc, payload, _ = _run(tmp_path, "--kind", "postgres", "--max-lag-sec", "60", "--dry-run")
    assert rc == 0
    assert payload["status"] == "dry-run"
    params = payload["params"]
    assert isinstance(params, dict)
    assert params["kind"] == "postgres"
    assert params["max_lag_sec"] == "60"
    assert not (tmp_path / "argv.log").exists()


# -------------------- postgres --------------------


def test_postgres_query_measures_replay_lag_and_bytes_from_the_current_wal(
    tmp_path: Path,
) -> None:
    """pg_stat_replication.replay_lag is the delay until the standby applied recent WAL;
    bytes behind are counted from pg_current_wal_lsn(), which a standby refuses to run."""
    rc, _, _ = _run(tmp_path, FAKE_OUT=_pg_row("replica-1", "7", "4096"))
    assert rc == 0
    query = _calls(tmp_path)[0][-1]
    assert "replay_lag" in query
    assert "reply_time" not in query
    assert "pg_current_wal_lsn()" in query
    assert "ON_ERROR_STOP=1" in _calls(tmp_path)[0]


def test_a_replica_within_both_limits_passes(tmp_path: Path) -> None:
    rc, payload, _ = _run(tmp_path, FAKE_OUT=_pg_row("replica-1", "7", "4096"))
    assert rc == 0
    assert _counts(payload)["max_lag_ms"] == 7000


def test_null_lag_on_a_caught_up_idle_standby_passes(tmp_path: Path) -> None:
    """PostgreSQL: "If the standby server has entirely caught up with the sending server and
    there is no more WAL activity, the most recently measured lag times will continue to be
    displayed for a short time and then show NULL." That state is NULL lag and 0 bytes."""
    rc, _, output = _run(tmp_path, FAKE_OUT=_pg_row("replica-1", "NULL", "0"))
    assert rc == 0
    assert "caught up" in output


def test_null_lag_with_bytes_behind_is_not_a_pass(tmp_path: Path) -> None:
    rc, payload, _ = _run(tmp_path, FAKE_OUT=_pg_row("replica-1", "NULL", "100"))
    assert rc == 2
    assert payload["status"] == "failure"


def test_bytes_behind_over_the_limit_is_a_finding(tmp_path: Path) -> None:
    rc, payload, _ = _run(tmp_path, FAKE_OUT=_pg_row("replica-1", "2", str(5 * GIB)))
    assert rc == 1
    assert _counts(payload)["over_threshold"] == 1
    rc, _, _ = _run(
        tmp_path, "--max-bytes-behind", str(6 * GIB), FAKE_OUT=_pg_row("r", "2", str(5 * GIB))
    )
    assert rc == 0


def test_lag_over_the_limit_is_a_finding(tmp_path: Path) -> None:
    rc, _, _ = _run(tmp_path, "--max-lag-sec", "60", FAKE_OUT=_pg_row("replica-1", "61.5", "0"))
    assert rc == 1


def test_a_standby_not_streaming_is_a_finding(tmp_path: Path) -> None:
    rc, _, output = _run(tmp_path, FAKE_OUT=_pg_row("replica-1", "1", "0", "catchup"))
    assert rc == 1
    assert "catchup" in output


def test_a_primary_with_no_standby_is_a_finding(tmp_path: Path) -> None:
    rc, payload, _ = _run(tmp_path, FAKE_OUT="")
    assert rc == 1
    assert payload["status"] == "failure"
    rc, _, _ = _run(tmp_path, FAKE_OUT=_pg_row("pg_basebackup", "NULL", "NULL", "backup"))
    assert rc == 1


def test_psql_exit_statuses_are_mapped_by_name(tmp_path: Path) -> None:
    """psql: "2 if the connection to the server went bad": the server did not answer, a
    finding. 1 (its own fatal error) and 3 (the query failed) mean nothing was measured."""
    rc, _, _ = _run(tmp_path, FAKE_RC="2", FAKE_ERR="could not connect")
    assert rc == 1
    rc, _, _ = _run(tmp_path, FAKE_RC="3", FAKE_ERR="recovery is in progress")
    assert rc == 2
    rc, _, _ = _run(tmp_path, FAKE_RC="1")
    assert rc == 2


def test_an_unreadable_row_is_status_two(tmp_path: Path) -> None:
    rc, _, _ = _run(tmp_path, FAKE_OUT="replica-1|7|4096\n")
    assert rc == 2
    rc, _, _ = _run(tmp_path, FAKE_OUT=_pg_row("replica-1", "seven", "4096"))
    assert rc == 2


def test_a_query_that_times_out_is_a_finding(tmp_path: Path) -> None:
    rc, _, output = _run(tmp_path, "--timeout-sec", "1", FAKE_SLEEP="5")
    assert rc == 1
    assert "timed out" in output


# -------------------- mysql --------------------


def test_mysql_a_running_replica_within_the_limit_passes(tmp_path: Path) -> None:
    rc, payload, _ = _run(tmp_path, "--kind", "mysql", FAKE_OUT=_mysql("Yes", "Yes", "3"))
    assert rc == 0
    assert _counts(payload)["replicas"] == 1


def test_mysql_a_stopped_thread_is_a_finding_whatever_the_lag(tmp_path: Path) -> None:
    """MySQL: Seconds_Behind_Source "is NULL (undefined or unknown) if the replication applier
    thread is not running"; the thread states are the finding."""
    rc, payload, _ = _run(tmp_path, "--kind", "mysql", FAKE_OUT=_mysql("No", "Yes", "NULL"))
    assert rc == 1
    assert any("error connecting" in str(e) for e in payload["errors"])  # type: ignore[union-attr]
    rc, _, _ = _run(tmp_path, "--kind", "mysql", FAKE_OUT=_mysql("Connecting", "Yes", "0"))
    assert rc == 1


def test_mysql_null_lag_with_both_threads_running_is_status_two(tmp_path: Path) -> None:
    rc, _, _ = _run(tmp_path, "--kind", "mysql", FAKE_OUT=_mysql("Yes", "Yes", "NULL"))
    assert rc == 2


def test_mysql_each_channel_is_judged(tmp_path: Path) -> None:
    out = _mysql("Yes", "Yes", "1", "a") + _mysql("Yes", "No", "NULL", "b", row=2)
    rc, payload, _ = _run(tmp_path, "--kind", "mysql", FAKE_OUT=out)
    assert rc == 1
    assert _counts(payload)["replicas"] == 2


def test_mysql_a_server_with_no_replication_is_a_finding(tmp_path: Path) -> None:
    rc, _, _ = _run(tmp_path, "--kind", "mysql", FAKE_OUT="")
    assert rc == 1


def test_mysql_connection_errors_are_findings_other_errors_status_two(tmp_path: Path) -> None:
    err = "ERROR 2003 (HY000): Can't connect to MySQL server on 'db1:3306' (111)\n"
    rc, _, _ = _run(tmp_path, "--kind", "mysql", FAKE_RC="1", FAKE_ERR=err)
    assert rc == 1
    err = "ERROR 1227 (42000): Access denied; you need the REPLICATION CLIENT privilege\n"
    rc, _, _ = _run(tmp_path, "--kind", "mysql", FAKE_RC="1", FAKE_ERR=err)
    assert rc == 2


def test_mysql_before_8_0_22_falls_back_to_show_slave_status(tmp_path: Path) -> None:
    legacy = (
        "*************************** 1. row ***************************\n"
        "               Slave_IO_Running: Yes\n"
        "              Slave_SQL_Running: Yes\n"
        "          Seconds_Behind_Master: 4\n"
    )
    rc, payload, _ = _run(
        tmp_path,
        "--kind",
        "mysql",
        FAKE_RC="1",
        FAKE_ERR="ERROR 1064 (42000): You have an error in your SQL syntax\n",
        FAKE_LEGACY_OUT=legacy,
    )
    assert rc == 0
    assert _counts(payload)["max_lag_ms"] == 4000


def test_a_timeout_too_large_to_wait_for_is_a_usage_error(tmp_path: Path) -> None:
    # 2^63 overflows subprocess's wait (OverflowError): it must be refused as a usage error.
    result = run_script(
        SCRIPT_PATH, "--kind", "postgres", "--timeout-sec", str(2**63), cwd=tmp_path
    )

    assert result.returncode == 2
    assert "--timeout-sec" in result.stderr
    assert "Traceback" not in result.stderr


def test_header_examples_paste_into_a_shell() -> None:
    """A continued example line ends in one backslash, as a shell reads it, not two."""
    lines = SCRIPT_PATH.read_text(encoding="utf-8").splitlines()
    assert [line for line in lines if line.endswith("\\\\")] == []
