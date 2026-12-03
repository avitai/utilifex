"""Run a Python script under `scripts/` the way its tests do: as a child process.

A test module under `tests/` imports this as `from script_runner import run_script`:
pytest puts `tests/` on `sys.path` for the `conftest.py` there, which is in no package.
`stand_in` writes a command a test puts first on PATH in place of a real tool, as
`stand_in` in `tests/_helpers.bash` does for the bats tests.
"""

from __future__ import annotations

import ast
import json
import os
import subprocess
import sys
from collections.abc import Mapping
from pathlib import Path


def run_script(
    script: Path,
    *args: str,
    env: Mapping[str, str] | None = None,
    stdin: str | None = None,
    cwd: Path | None = None,
    timeout: float | None = None,
) -> subprocess.CompletedProcess[str]:
    """Run `script` with `args` under the interpreter running pytest, and capture its output.

    Args:
        script: The script to run.
        *args: Its command-line arguments.
        env: The child's whole environment; `None` inherits this process's.
        stdin: Text for its standard input; `None` leaves it this process's.
        cwd: Its working directory; `None` keeps this process's.
        timeout: Seconds before `subprocess.TimeoutExpired`; `None` waits.

    Returns:
        The finished process, with `stdout` and `stderr` as text. A non-zero
        exit status is returned, not raised: the tests assert on it.
    """
    return subprocess.run(  # noqa: S603 - fixed argv list, no shell
        [sys.executable, str(script), *args],
        check=False,
        capture_output=True,
        text=True,
        input=stdin,
        env=dict(env) if env is not None else None,
        cwd=cwd,
        timeout=timeout,
    )


def stand_in(directory: Path, name: str, body: str, *, interpreter: str = sys.executable) -> Path:
    """Write an executable `directory/name` whose script is `body`, run by `interpreter`.

    The stand-in never runs or needs the real tool, so a test means the same on a
    machine that lacks it.

    Args:
        directory: Where to write it; created when absent. Put it first on PATH.
        name: The command it stands in for.
        body: Its script, without the `#!` line.
        interpreter: The absolute path that runs `body`; the interpreter running
            pytest by default, so `body` is Python unless another is named.

    Returns:
        The stand-in's path.
    """
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / name
    path.write_text(f"#!{interpreter}\n{body}", encoding="utf-8")
    path.chmod(0o755)
    return path


def example_argvs(script: Path, tmp_path: Path) -> list[list[str]]:
    """The argument lists bash passes `script` when it runs the Examples its docstring shows.

    The Examples section of the module docstring, up to its first blank line, runs under
    `bash -c` in `tmp_path`, with a stand-in of the script's name first on PATH that records
    the words it is given. Each recorded list can then be run against the real script, so a
    test proves the examples paste into a shell as written. Stand-ins a test writes into
    `tmp_path / "bin"` beforehand (a `journalctl` an example pipes from) are on PATH too.

    Args:
        script: The Python script whose docstring holds an "Examples:" section.
        tmp_path: The test's directory: the working directory, and where the record goes.

    Returns:
        One list of arguments per command line the examples ran, in order.
    """
    doc = ast.get_docstring(ast.parse(script.read_text(encoding="utf-8"))) or ""
    examples = doc.split("Examples:\n", 1)[1].split("\n\n", 1)[0]
    record = tmp_path / "argv.jsonl"
    bin_dir = tmp_path / "bin"
    stand_in(
        bin_dir,
        script.name,
        f"import json, sys\nwith open({str(record)!r}, 'a', encoding='utf-8') as f:\n"
        "    f.write(json.dumps(sys.argv[1:]) + '\\n')\n",
    )
    env = {**os.environ, "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}"}
    subprocess.run(["bash", "-c", examples], cwd=tmp_path, env=env, check=False)  # noqa: S603, S607
    if not record.exists():
        return []
    return [json.loads(line) for line in record.read_text(encoding="utf-8").splitlines()]


def tree_snapshot(directory: Path) -> list[str]:
    """One line per entry under `directory`, sorted, as `tree_snapshot` in tests/_helpers.bash.

    The path relative to `directory`, its type, and for a regular file its size and mode, for a
    directory its mode, for a symbolic link its target. No times: a test never reads a clock.
    Two snapshots taken around a run are equal when the run created, removed, resized,
    re-moded and re-linked nothing under `directory`.
    """
    lines: list[str] = []
    for path in sorted([directory, *directory.rglob("*")]):
        relative = repr(str(path.relative_to(directory)))
        info = path.lstat()
        if path.is_symlink():
            lines.append(f"{relative} link {os.readlink(path)}")
        elif path.is_dir():
            lines.append(f"{relative} dir {oct(info.st_mode & 0o7777)}")
        elif path.is_file():
            lines.append(f"{relative} file {info.st_size} {oct(info.st_mode & 0o7777)}")
        else:
            lines.append(f"{relative} other")
    return lines


_FIXTURE_HEADER = (
    "#!/usr/bin/env bash\n# Purpose: {purpose}\n# Tags: git\n# OS: both\n{status}\nset -e\n"
)


def repository_with_a_held_script(root: Path) -> Path:
    """Make `root` a repository as the bin/ tools find one, with a released and a held script.

    `lib/bash` and `src/utilifex` (what `utilifex.portable.script_dir` looks for), and under
    `scripts/git/` the released `out.sh` and `wip.sh`, held with the reason "new: not yet
    reviewed". The repository's own held scripts change as they pass review; this fixture is
    the held state the tests use.

    Returns:
        `root`.
    """
    (root / "lib" / "bash").mkdir(parents=True)
    (root / "src" / "utilifex").mkdir(parents=True)
    scripts = root / "scripts" / "git"
    scripts.mkdir(parents=True)
    (scripts / "out.sh").write_text(
        _FIXTURE_HEADER.format(purpose="a released one", status="# Status: released"),
        encoding="utf-8",
    )
    (scripts / "wip.sh").write_text(
        _FIXTURE_HEADER.format(
            purpose="a held one", status="# Status: held\n# Held-Reason: new: not yet reviewed"
        ),
        encoding="utf-8",
    )
    return root
