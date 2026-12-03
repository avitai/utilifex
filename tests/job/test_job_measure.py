"""`utilifex-job measure`: one job with the machine to itself, and the turnstile."""

from __future__ import annotations

import fcntl
import subprocess
import sys

from .support import (
    JOB,
    UNIT_PREFIX,
    Bench,
    cgroup_node,
    linux_only,
    refusal_lines,
    scopes,
    systemctl,
    wait_until,
)


def test_a_measurement_holds_the_machine_lock_exclusively(bench: Bench) -> None:
    tool = bench.start("measure", "--wait", "5", "t16", "--", *bench.hold("a"))
    wait_until(lambda: bench.has("start a"), "the measurement starts")

    assert not bench.lock_is_free("machine", fcntl.LOCK_SH)
    assert bench.lock_is_free("intent")
    bench.release("a")
    assert tool.wait() == 0


def test_a_measurement_is_refused_while_heavy_work_runs(bench: Bench) -> None:
    heavy = bench.start("run", "t17", "--", *bench.hold("heavy"))
    wait_until(lambda: bench.has("start heavy"), "the heavy job starts")
    marker = bench.root / "ran"

    refused = bench.run("measure", "--wait", "1", "t17x", "--", "touch", str(marker))

    # It returned while the heavy job still ran, so its wait was the one it was given.
    assert not bench.has("end heavy")
    assert refused.returncode == 75
    lines = refusal_lines(refused.stderr)
    assert lines[0].startswith(
        "utilifex-job: not quiet: the machine lock was still held after 1 s of waiting,"
        " by running work, 1 job of this tool:"
    )
    assert "utilifex-job:   t17: run, 256M declared, shared hold for " in refused.stderr
    assert lines[-1] == "utilifex-job: see `utilifex-job status`"
    assert not marker.exists()
    bench.release("heavy")
    assert heavy.wait() == 0


def test_a_measurement_refused_behind_one_waiting_ahead_names_it(bench: Bench) -> None:
    heavy = bench.start("run", "gate", "--", *bench.hold("heavy"))
    wait_until(lambda: bench.has("start heavy"), "the heavy job starts")
    ahead = bench.start("measure", "--wait", "60", "first", "--", *bench.hold("first"))
    wait_until(lambda: not bench.lock_is_free("intent"), "the first measurement waits")

    refused = bench.run("measure", "--wait", "1", "second", "--", "true")

    bench.release("heavy")
    bench.release("first")
    assert (heavy.wait(), ahead.wait()) == (0, 0)
    assert refused.returncode == 75
    first_line = refusal_lines(refused.stderr)[0]
    assert first_line.startswith(
        "utilifex-job: not quiet: the intent lock was held for the whole 1 s"
    )
    assert "by the measurement first, which waits ahead of this one for the machine" in first_line
    assert "utilifex-job:   first: measure, 256M declared, exclusive hold for " in refused.stderr
    assert "see `utilifex-job status`" in refused.stderr


def test_a_measurement_refused_behind_work_queued_after_a_running_one_says_so(
    bench: Bench,
) -> None:
    running = bench.start("measure", "--wait", "5", "window", "--", *bench.hold("window"))
    wait_until(lambda: bench.has("start window"), "the running measurement starts")
    queued = bench.start("run", "queued", "--", *bench.hold("queued"))
    wait_until(
        lambda: "waiting for a quiet window to end" in bench.stderr_of(queued),
        "the heavy job queues behind the measurement",
    )

    refused = bench.run("measure", "--wait", "1", "second", "--", "true")

    bench.release("window")
    bench.release("queued")
    assert (running.wait(), queued.wait()) == (0, 0)
    assert refused.returncode == 75
    first_line = refusal_lines(refused.stderr)[0]
    assert "the intent lock was held for the whole 1 s" in first_line
    assert "by heavy work queued behind the running measurement window" in first_line
    assert "utilifex-job:   queued: run, 256M declared, shared hold for " in refused.stderr
    assert "utilifex-job:   window: measure, 256M declared, exclusive hold for " in refused.stderr


def test_a_measurement_refused_while_no_job_of_the_tool_holds_the_lock_says_so(
    bench: Bench,
) -> None:
    # A hold the tool has no record of: what a hand-rolled flock, or a lock passed between
    # short jobs, looks like when the wait runs out.
    with (bench.state / "machine.lock").open("a") as raw:
        fcntl.flock(raw, fcntl.LOCK_SH)
        refused = bench.run("measure", "--wait", "1", "t18n", "--", "true")

    assert refused.returncode == 75
    first_line = refusal_lines(refused.stderr)[0]
    assert "the machine lock was still held after 1 s of waiting" in first_line
    assert (
        "no job of this tool held it when the wait ran out: it passed between short jobs"
        " throughout the wait, or a process the tool did not start holds it"
    ) in first_line
    assert "see `utilifex-job status`" in refused.stderr


def test_heavy_work_that_arrives_behind_a_waiting_measurement_runs_after_it(
    bench: Bench,
) -> None:
    first = bench.start("run", "t19a", "--", *bench.hold("first"))
    wait_until(lambda: bench.has("start first"), "the first heavy job starts")
    window = bench.start("measure", "--wait", "60", "t19x", "--", *bench.hold("window"))
    wait_until(lambda: not bench.lock_is_free("intent"), "the measurement waits at the turnstile")
    late = bench.start("run", "t19b", "--", *bench.hold("late"))
    wait_until(
        lambda: "waiting behind a quiet window" in bench.stderr_of(late),
        "the late job says it is waiting behind the window",
    )

    bench.release("first")
    wait_until(lambda: bench.has("start window"), "the measurement starts")
    assert not bench.has("start late")
    bench.release("window")
    bench.release("late")

    assert (first.wait(), window.wait(), late.wait()) == (0, 0, 0)
    order = [event for event in bench.events() if event.startswith("start")]
    assert order == ["start first", "start window", "start late"]
    assert bench.lock_is_free("intent")


def test_control_an_exclusive_request_that_skips_the_turnstile_is_starved(
    bench: Bench,
) -> None:
    first = bench.start("run", "t19c", "--", *bench.hold("first"))
    wait_until(lambda: bench.has("start first"), "the first heavy job starts")
    with (bench.state / "machine.lock").open("a") as raw:
        # A waiting exclusive request, here only attempted: flock gives it no priority.
        try:
            fcntl.flock(raw, fcntl.LOCK_EX | fcntl.LOCK_NB)
            granted = True
        except BlockingIOError:
            granted = False
        late = bench.start("run", "t19d", "--", *bench.hold("late"))
        wait_until(lambda: bench.has("start late"), "the late job starts beside the first")

    assert not granted
    assert not bench.has("end first")
    bench.release("first")
    bench.release("late")
    assert (first.wait(), late.wait()) == (0, 0)


def test_heavy_work_inside_a_measurement_is_refused_at_once(bench: Bench) -> None:
    inner = [sys.executable, str(JOB), "run", "t21in", "--", "true"]

    done = bench.run("measure", "--wait", "5", "t21", "--", *inner)

    assert done.returncode == 125
    assert "cannot start inside a measurement" in done.stderr


def test_a_measurement_inside_a_job_is_refused_at_once(bench: Bench) -> None:
    inner = [sys.executable, str(JOB), "measure", "--wait", "5", "t22in", "--", "true"]

    done = bench.run("run", "t22", "--", *inner)

    assert done.returncode == 125
    assert "cannot start inside a job" in done.stderr


def test_a_measurement_must_bound_its_wait_in_whole_seconds(bench: Bench) -> None:
    assert bench.run("measure", "t23", "--", "true").returncode == 125
    assert bench.run("measure", "--wait", "soon", "t23", "--", "true").returncode == 125
    assert bench.run("run", "--wait", "3", "t23", "--", "true").returncode == 125


@linux_only
def test_a_refusal_names_a_capped_unit_the_tool_did_not_start_and_does_not_wait_on_it(
    bench: Bench,
) -> None:
    cgroup_node(bench.cgroup, delegates=True)
    cgroup_node(bench.cgroup / "app.slice", delegates=True)
    cgroup_node(bench.cgroup / "app.slice" / "svc.service", limit=str(2**30), anon=2**20)
    heavy = bench.start("run", "t18u", "--", *bench.hold("heavy"))
    wait_until(lambda: bench.has("start heavy"), "the heavy job starts")

    refused = bench.run("measure", "--wait", "1", "t18v", "--", "true")
    bench.release("heavy")
    assert heavy.wait() == 0
    # The same unit alone does not keep a measurement out.
    alone = bench.run("measure", "--wait", "1", "t18w", "--", "true")

    assert refused.returncode == 75
    assert (
        "utilifex-job:   svc.service: a capped unit the tool did not start, cap 1.0G, anon 1M;"
        " it holds no lock and keeps no measurement out"
    ) in refused.stderr
    assert alone.returncode == 0, alone.stderr


@linux_only
def test_a_measurement_is_refused_while_an_unenrolled_scope_is_listed(bench: Bench) -> None:
    unit = f"{UNIT_PREFIX}-stray"
    stray = subprocess.Popen(  # noqa: S603
        ["systemd-run", "--user", "--scope", "--quiet", f"--unit={unit}", "sleep", "30"]  # noqa: S607
    )
    try:
        wait_until(lambda: scopes(f"{unit}.scope") != [], "the stray scope is listed")
        marker = bench.root / "ran"

        refused = bench.run("measure", "--wait", "1", "t18x", "--", "touch", str(marker))

        assert refused.returncode == 75
        assert "scopes are listed" in refused.stderr
        assert unit in refused.stderr
        assert "see `utilifex-job status`" in refused.stderr
        assert not marker.exists()
    finally:
        systemctl("stop", f"{unit}.scope")
        stray.wait()
