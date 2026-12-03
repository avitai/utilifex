"""Run a Python tool under bin/ with the clone's own interpreter, as the launchers do.

`bin/find-script` and the other Python tools import `utilifex` and its dependencies, which live in
the environment `uv sync --locked` makes at `.venv` in the clone. A launcher bin/install.sh writes
names that interpreter; a tool started from the clone (`bin/find-script --status held`) is started
by whatever `python3` is first on PATH, so it starts itself again under `.venv/bin/python` before
it imports anything else. Python puts the tool's own directory first on `sys.path`, so a tool
imports this module by its name.

This module runs before anything outside the standard library can be imported, so it uses only
the standard library and nothing newer than the oldest `python3` a PATH may hold could read.
"""

import os
import sys
from importlib.util import find_spec
from pathlib import Path


def use_clone_interpreter() -> None:
    """Start the running tool again under the clone's `.venv/bin/python`, when that is not it.

    Returns when the tool already runs under that environment's interpreter, or when there is no
    such interpreter and `utilifex` imports all the same (an environment made elsewhere, such as
    a test's). With neither, exits 2 saying how to make the environment.
    """
    venv = Path(__file__).resolve().parent.parent / ".venv"
    python = venv / "bin" / "python"
    if Path(sys.prefix).resolve() == venv.resolve():
        return
    if python.is_file() and os.access(python, os.X_OK):
        argv = [str(python), sys.argv[0], *sys.argv[1:]]
        os.execv(str(python), argv)  # noqa: S606 - an argv list, run without a shell
    if find_spec("utilifex") is not None:
        return
    tool = Path(sys.argv[0]).name
    sys.stderr.write(
        f"[ERROR] {tool} runs in the clone's environment, {python}, which is missing: make it"
        f" with `uv sync --locked` in {venv.parent}\n"
    )
    sys.exit(2)
