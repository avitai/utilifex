"""Run a job's command inside its scope and report what the scope's cgroup measured.

A scope's cgroup is removed when its last process exits, so nothing outside the scope can read
its figures afterwards. This program is what the scope runs: it starts the command, waits for
it, then writes the cgroup's `memory.peak` and `memory.events` to a file for the tool. HTCondor
reads the same files for the same purpose.

usage: python -m utilifex.job.supervise RESULT_FILE COMMAND...
"""

from __future__ import annotations

import json
import signal
import subprocess
import sys
from pathlib import Path
from typing import NoReturn


def own_cgroup(membership: Path = Path("/proc/self/cgroup")) -> Path | None:
    """Return the directory of this process's cgroup, or None where there is none to read.

    Args:
        membership: The file that names the cgroup; `/proc/self/cgroup` on Linux.
    """
    try:
        lines = membership.read_text(encoding="utf-8").splitlines()
    except OSError:
        return None
    for line in lines:
        if line.startswith("0::"):
            return Path("/sys/fs/cgroup") / line[3:].lstrip("/")
    return None


def measured(cgroup: Path | None) -> dict[str, object]:
    """Return the peak and the events of `cgroup`; whatever cannot be read is None."""
    peak: int | None = None
    events: dict[str, int] | None = None
    if cgroup is not None:
        try:
            peak = int((cgroup / "memory.peak").read_text(encoding="utf-8"))
        except (OSError, ValueError):
            peak = None
        try:
            text = (cgroup / "memory.events").read_text(encoding="utf-8")
            events = {
                name: int(count) for name, count in (line.split() for line in text.splitlines())
            }
        except (OSError, ValueError):
            events = None
    return {"peak_bytes": peak, "events": events}


def _noted(_number: int, _frame: object) -> None:
    """Outlive the signal that stops the scope, so the figures are still written."""


def main() -> NoReturn:
    """Run the command, write the cgroup's figures, exit with the command's status."""
    result, command = Path(sys.argv[1]), sys.argv[2:]
    # Handlers, not SIG_IGN: an ignored signal would stay ignored in the command after exec.
    for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(number, _noted)
    try:
        process = subprocess.Popen(command)  # noqa: S603 - the job's own argv list, no shell
    except OSError as error:
        print(f"utilifex-job: cannot start {command[0]}: {error}", file=sys.stderr)
        sys.exit(127)
    status = process.wait()
    try:
        result.write_text(json.dumps(measured(own_cgroup())), encoding="utf-8")
    except OSError as error:
        print(f"utilifex-job: cannot record the job's memory: {error}", file=sys.stderr)
    sys.exit(128 - status if status < 0 else status)


if __name__ == "__main__":
    main()
