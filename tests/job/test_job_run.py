"""`utilifex-job run`: heavy work under the shared machine lock."""

from __future__ import annotations

import os
import signal
import sys

from .support import UNIT_PREFIX, Bench, linux_only, scopes, systemctl, wait_until


def _alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def test_the_jobs_exit_status_passes_through(bench: Bench) -> None:
    done = bench.run("run", "t1", "--", "sh", "-c", "exit 3")

    assert done.returncode == 3
    assert "job exited 3" in done.stderr


def test_the_machine_lock_is_held_shared_while_the_job_runs(bench: Bench) -> None:
    tool = bench.start("run", "t2", "--", *bench.hold("a"))
    wait_until(lambda: bench.has("start a"), "the job starts")

    assert not bench.lock_is_free("machine")
    bench.release("a")
    assert tool.wait() == 0
    assert bench.lock_is_free("machine")


def test_a_job_does_not_inherit_the_intent_lock(bench: Bench) -> None:
    tool = bench.start("run", "t16d", "--", *bench.hold("a"))
    wait_until(lambda: bench.has("start a"), "the job starts")

    assert bench.lock_is_free("intent")
    bench.release("a")
    assert tool.wait() == 0


def test_the_environment_and_standard_input_reach_the_job(bench: Bench) -> None:
    seen = bench.run("run", "t6", "--", "sh", "-c", "echo $FOO", env=bench.env(FOO="bar"))
    piped = bench.run("run", "t7", "--", "cat", input="hello\n")

    assert seen.stdout.strip() == "bar"
    assert piped.stdout.strip() == "hello"


def test_the_job_keeps_default_interrupt_and_quit_handling(bench: Bench) -> None:
    program = (
        "import signal; print(signal.getsignal(signal.SIGINT) is signal.default_int_handler,"
        " signal.getsignal(signal.SIGQUIT) == signal.SIG_DFL)"
    )
    done = bench.run("run", "t12", "--", sys.executable, "-c", program)

    assert done.stdout.strip() == "True True"


def test_a_terminated_tool_stops_its_job_and_exits_143(bench: Bench) -> None:
    tool = bench.start("run", "t5", "--", *bench.hold("a"))
    wait_until(lambda: bench.has("start a"), "the job starts")

    tool.send_signal(signal.SIGTERM)

    assert tool.wait() == 143
    assert not bench.has("end a")
    assert bench.lock_is_free("machine")


def test_a_hung_up_tool_stops_its_job_and_exits_129(bench: Bench) -> None:
    tool = bench.start("run", "t11", "--", *bench.hold("a"))
    wait_until(lambda: bench.has("start a"), "the job starts")

    tool.send_signal(signal.SIGHUP)

    assert tool.wait() == 129
    assert not bench.has("end a")


def test_too_few_arguments_and_a_bad_size_exit_125(bench: Bench) -> None:
    assert bench.run("run", "t14").returncode == 125
    assert bench.run("run").returncode == 125
    assert bench.run("run", "--memory", "lots", "t14", "--", "true").returncode == 125


def test_a_jobs_own_75_is_marked_as_the_jobs(bench: Bench) -> None:
    done = bench.run("measure", "--wait", "3", "t26", "--", "sh", "-c", "exit 75")

    assert done.returncode == 75
    assert "job exited 75" in done.stderr
    assert "not quiet" not in done.stderr


def test_a_unit_prefix_that_is_not_letters_and_digits_exits_125(bench: Bench) -> None:
    done = bench.run("run", "t26b", "--", "true", env=bench.env(UTILIFEX_JOB_UNIT_PREFIX="a.b"))

    assert done.returncode == 125


def test_a_job_started_inside_a_job_shares_the_outer_hold(bench: Bench) -> None:
    outer = bench.start("run", "t20", "--", *bench.hold("gate"))
    wait_until(lambda: bench.has("start gate"), "the outer job starts")
    window = bench.start("measure", "--wait", "60", "t20x", "--", *bench.hold("window"))
    wait_until(lambda: not bench.lock_is_free("intent"), "the measurement waits at the turnstile")

    # A call made from inside the outer job carries its mark.
    nested = bench.run("run", "probe", "--", "true", env=bench.env(UTILIFEX_JOB_INSIDE="run"))

    assert nested.returncode == 0
    assert not bench.has("start window")
    bench.release("gate")
    assert outer.wait() == 0
    wait_until(lambda: bench.has("start window"), "the measurement starts once the job ends")
    bench.release("window")
    assert window.wait() == 0


def test_off_linux_the_tool_says_the_memory_is_not_enforced(bench: Bench) -> None:
    done = bench.run("run", "--memory", "1G", "tmem", "--", "true")

    assert done.returncode == 0
    assert ("not enforced" in done.stderr) == (sys.platform != "linux")


@linux_only
def test_the_job_runs_in_a_listed_scope_that_is_gone_afterwards(bench: Bench) -> None:
    tool = bench.start("run", "t3", "--", *bench.hold("a"))
    wait_until(lambda: bench.has("start a"), "the job starts")

    assert len(scopes(f"{UNIT_PREFIX}-t3-*.scope")) == 1
    assert scopes("utilifex-job-t3-*.scope") == []
    bench.release("a")
    assert tool.wait() == 0
    assert scopes(f"{UNIT_PREFIX}-t3-*.scope") == []


@linux_only
def test_the_declared_memory_is_the_scopes_limit(bench: Bench) -> None:
    tool = bench.start("run", "--memory", "1G", "t9", "--", *bench.hold("a"))
    wait_until(lambda: bench.has("start a"), "the job starts")

    (unit,) = scopes(f"{UNIT_PREFIX}-t9-*.scope")
    shown = systemctl("show", "-p", "MemoryMax", "--value", unit)
    bench.release("a")

    assert shown.stdout.strip() == str(2**30)
    assert tool.wait() == 0


@linux_only
def test_a_child_that_left_the_session_dies_with_the_job(bench: Bench) -> None:
    pid_file = bench.root / "orphan.pid"
    program = (
        "import subprocess, sys; p = subprocess.Popen(['sleep', '60'], start_new_session=True);"
        f" open({str(pid_file)!r}, 'w').write(str(p.pid))"
    )
    done = bench.run("run", "t4", "--", sys.executable, "-c", program)
    orphan = int(pid_file.read_text())

    assert done.returncode == 0
    wait_until(lambda: not _alive(orphan), "the orphan dies")
    assert scopes(f"{UNIT_PREFIX}-t4-*.scope") == []


@linux_only
def test_a_job_killed_at_its_memory_limit_exits_137_and_says_so(bench: Bench) -> None:
    # The killed process is a child, as a test worker is: the command itself then gets SIGTERM.
    program = "python3 -c \"x = b'x' * (256 * 1024 * 1024)\"; sleep 30"
    done = bench.run("run", "--memory", "64M", "t13", "--", "bash", "-c", program)

    assert done.returncode == 137
    assert "killed at its memory limit" in done.stderr
    assert scopes(f"{UNIT_PREFIX}-t13-*.scope") == []


@linux_only
def test_without_a_user_manager_the_job_fails_and_never_runs(bench: Bench) -> None:
    marker = bench.root / "ran"
    env = bench.env(XDG_RUNTIME_DIR="/nonexistent")
    env.pop("DBUS_SESSION_BUS_ADDRESS", None)

    done = bench.run("run", "t8", "--", "touch", str(marker), env=env)

    assert done.returncode != 0
    assert not marker.exists()


@linux_only
def test_an_unreadable_scope_state_fails_the_job_with_125(bench: Bench) -> None:
    stub = bench.root / "stubbin"
    stub.mkdir()
    (stub / "systemctl").write_text(
        '#!/bin/sh\n[ "$2" = show ] && { echo "stub: bus gone" >&2; exit 1; }\n'
        'exec /usr/bin/systemctl "$@"\n'
    )
    (stub / "systemctl").chmod(0o755)

    done = bench.run("run", "t10", "--", "true", env=bench.env(PATH=f"{stub}:{os.environ['PATH']}"))

    assert done.returncode == 125


def test_a_state_directory_that_cannot_be_made_exits_125_naming_it(bench: Bench) -> None:
    # 125 is the tool's own failure (utilifex.job.errors.TOOL_FAILED), never a traceback.
    blocker = bench.root / "a-file"
    blocker.write_text("x", encoding="utf-8")
    for state in (blocker / "state", bench.root / ("a" * 5000)):
        done = bench.run(
            "run", "t30", "--", "true", env=bench.env(UTILIFEX_JOB_STATE_DIR=str(state))
        )

        assert done.returncode == 125, done.stderr
        assert "UTILIFEX_JOB_STATE_DIR" in done.stderr
        assert "Traceback" not in done.stderr
