"""`utilifex.headers`: the one reader of a script's header, for every tool that needs it."""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

from utilifex.headers import (
    StatusError,
    parse_header,
    read_script,
    release_status,
    scripts,
    status_problems,
)
from utilifex.portable import script_dir

SHELL = """#!/usr/bin/env bash
#
# Purpose: delete merged branches safely.
# Tags: git, cleanup
# Deps-Required: git
# Deps-Optional: fzf gh
# OS: both
"""

PYTHON = '''#!/usr/bin/env python3
r"""Purpose: flatten nested JSON to dotted-path lines.

Tags: json, flatten
Deps-Required:
Deps-Optional: jq
OS: linux

Purpose: this later line is prose and must not replace the first.
"""
'''


def _write(root: Path, name: str, text: str) -> Path:
    path = root / "scripts" / "demo" / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    return path


def test_a_shell_header_is_read(tmp_path: Path) -> None:
    script = read_script(_write(tmp_path, "tidy.sh", SHELL))

    assert script is not None
    assert script.category == "demo"
    assert script.purpose == "delete merged branches safely."
    assert script.tags == ("git", "cleanup")
    assert script.deps_required == ("git",)
    assert script.deps_optional == ("fzf", "gh")
    assert script.os == "both"


def test_a_python_header_that_opens_a_raw_docstring_keeps_its_purpose(tmp_path: Path) -> None:
    script = read_script(_write(tmp_path, "flat.py", PYTHON))

    assert script is not None
    assert script.purpose == "flatten nested JSON to dotted-path lines."
    assert script.deps_required == ()
    assert script.deps_optional == ("jq",)


def test_a_file_without_a_header_or_that_cannot_be_read_is_no_script(tmp_path: Path) -> None:
    assert read_script(_write(tmp_path, "bare.sh", "#!/bin/sh\necho hi\n")) is None
    assert read_script(tmp_path / "absent.sh") is None
    assert parse_header(tmp_path / "absent.sh") == {}


def test_scripts_lists_every_script_under_scripts_in_order(tmp_path: Path) -> None:
    _write(tmp_path, "tidy.sh", SHELL)
    _write(tmp_path, "flat.py", PYTHON)
    _write(tmp_path, "notes.md", "Purpose: not a script.\n")

    assert [script.path.name for script in scripts(tmp_path)] == ["flat.py", "tidy.sh"]


def test_every_script_in_the_repository_has_a_purpose() -> None:
    found = scripts(script_dir())

    # Fifty scripts; a sweep over nothing would pass.
    assert len(found) >= 50
    assert [script.path.name for script in found if not script.purpose] == []


# The release status (docs/style.md, "Required header"): `Status: released`, or `Status: held`
# with a one-line `Held-Reason:`. Anything else is a header the check reports.
HELD = SHELL + "# Status: held\n# Held-Reason: new: not yet reviewed\n"


def test_the_status_and_the_held_reason_are_read(tmp_path: Path) -> None:
    held = read_script(_write(tmp_path, "held.sh", HELD))
    released = read_script(_write(tmp_path, "out.sh", SHELL + "# Status: released\n"))
    python = read_script(
        _write(tmp_path, "p.py", PYTHON.replace("OS: linux\n", "OS: linux\nStatus: held\n"))
    )

    assert held is not None
    assert (held.status, held.held_reason, held.is_held) == ("held", "new: not yet reviewed", True)
    assert released is not None
    assert (released.status, released.held_reason, released.is_held) == ("released", "", False)
    assert python is not None
    assert python.status == "held"


@pytest.mark.parametrize(
    ("lines", "problem"),
    [
        ("", "missing header field: Status"),
        ("# Status:\n", "missing header field: Status"),
        ("# Status: Released\n", 'Status is "Released"; it must be released or held'),
        ("# Status: draft\n", 'Status is "draft"; it must be released or held'),
        ("# Status: held\n", "Status: held needs a Held-Reason: line saying why"),
        ("# Status: held\n# Held-Reason:\n", "Status: held needs a Held-Reason: line saying why"),
    ],
)
def test_a_status_that_is_missing_unknown_or_held_without_a_reason_is_a_problem(
    tmp_path: Path, lines: str, problem: str
) -> None:
    assert status_problems(parse_header(_write(tmp_path, "x.sh", SHELL + lines))) == [problem]


def test_a_released_or_a_held_script_with_its_reason_has_no_status_problem(tmp_path: Path) -> None:
    assert status_problems(parse_header(_write(tmp_path, "h.sh", HELD))) == []
    released = _write(tmp_path, "r.sh", SHELL + "# Status: released\n")
    assert status_problems(parse_header(released)) == []


def test_every_script_in_the_repository_has_a_status_without_a_problem() -> None:
    found = scripts(script_dir())

    assert len(found) >= 50
    assert [
        f"{s.path.name}: {problem}"
        for s in found
        for problem in status_problems(parse_header(s.path))
    ] == []


@pytest.mark.requires("bash")
def test_the_shell_reader_reads_every_status_as_the_python_one_does() -> None:
    # lib/bash/headers.sh and this module read a header by one rule (docs/style.md).
    found = scripts(script_dir())
    # One script, run with the library's directory and then the files as its arguments.
    read_fields = (
        '. "$1/lib/bash/headers.sh"; shift; for f; do '
        'header_field s "$f" Status || s=-; header_field r "$f" Held-Reason || r=-; '
        'printf "%s|%s\\n" "$s" "$r"; done'
    )
    shell = subprocess.run(  # noqa: S603 - a fixed argv and the repository's own paths
        [  # noqa: S607 - the bash on PATH, as every shell test runs it
            "bash",
            "-c",
            read_fields,
            "_",
            str(script_dir()),
            *(str(script.path) for script in found),
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    python = [f"{s.status or '-'}|{s.held_reason or '-'}" for s in found]

    assert len(found) >= 50
    assert shell.stdout.splitlines() == python


# The runtimes and bin/install.sh read the status through one rule: `release_status` here and
# `header_status` in lib/bash/headers.sh. A Status that is missing or neither value is an error
# naming the file, never read as released or as held.
STATUS_CASES = [
    ("# Status: released\n", "released|"),
    ("# Status: held\n# Held-Reason: new: not yet reviewed\n", "held|new: not yet reviewed"),
    ("# Status: held\n", "held|no reason given"),
    ("# Status: relesed\n", 'error|Status is "relesed"; it must be released or held'),
    ("# Status: Released\n", 'error|Status is "Released"; it must be released or held'),
    ("# Status:\n", "error|missing header field: Status"),
    ("", "error|missing header field: Status"),
]


def _python_status(path: Path) -> str:
    """`release_status`'s answer as one line; an error's message must name `path`."""
    try:
        status = release_status(path)
    except StatusError as e:
        message = str(e)
    else:
        return "none|" if status is None else "|".join(status)
    if not message.startswith(f"{path}: "):
        return f"error not naming the file: {message}"
    return "error|" + message.removeprefix(f"{path}: ").split("; its header", 1)[0]


@pytest.mark.parametrize(("lines", "expected"), STATUS_CASES)
def test_release_status_reads_a_status_or_refuses_it_naming_the_file(
    tmp_path: Path, lines: str, expected: str
) -> None:
    assert _python_status(_write(tmp_path, "x.sh", SHELL + lines)) == expected


def test_release_status_is_none_for_a_file_with_no_header(tmp_path: Path) -> None:
    assert release_status(_write(tmp_path, "bare.sh", "#!/bin/sh\necho hi\n")) is None
    assert release_status(tmp_path / "absent.sh") is None


@pytest.mark.requires("bash")
def test_the_shell_status_reader_gives_what_release_status_gives(tmp_path: Path) -> None:
    paths = [
        _write(tmp_path, f"s{i}.sh", SHELL + lines) for i, (lines, _) in enumerate(STATUS_CASES)
    ]
    paths.append(_write(tmp_path, "bare.sh", "#!/bin/sh\necho hi\n"))
    held_python = PYTHON.replace("OS: linux\n", "OS: linux\nStatus: held\n")
    paths.append(_write(tmp_path, "p.py", held_python))
    # One script, run with the library's directory and then the files as its arguments.
    read_statuses = (
        '. "$1/lib/bash/headers.sh"; shift; for f; do rc=0; header_status s r "$f" || rc=$?; '
        'case $rc in 0) printf "%s|%s\\n" "$s" "$r" ;; '
        '1) printf "error|%s\\n" "$HEADER_PROBLEM" ;; *) printf "none|\\n" ;; esac; done'
    )
    shell = subprocess.run(  # noqa: S603 - a fixed argv and the test's own paths
        [  # noqa: S607 - the bash on PATH, as every shell test runs it
            "bash",
            "-c",
            read_statuses,
            "_",
            str(script_dir()),
            *(str(path) for path in paths),
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    assert shell.stdout.splitlines() == [_python_status(path) for path in paths]
    assert shell.stdout.splitlines()[: len(STATUS_CASES)] == [e for _, e in STATUS_CASES]
