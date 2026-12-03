"""A job for the tests: log its start, wait to be released, log its end.

usage: hold.py LOG TAG RELEASE_FILE
"""

from __future__ import annotations

import sys
import time
from pathlib import Path


def main() -> None:
    log, tag, release = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3])
    with log.open("a") as out:
        out.write(f"start {tag}\n")
    while not release.exists():
        time.sleep(0.02)
    with log.open("a") as out:
        out.write(f"end {tag}\n")


if __name__ == "__main__":
    main()
