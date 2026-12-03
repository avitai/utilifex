"""Tests for src/utilifex/config_check.py, the parser behind config-validator.sh.

What valid means follows RFC 8259 (JSON: section 6 refuses NaN and Infinity, section 4 says
names "SHOULD be unique"), the YAML 1.2.2 specification (a mapping's keys are unique; a merge key
is not one of them) and TOML 1.0 (a key defined twice is an error).
"""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

import pytest

from utilifex import config_check
from utilifex.config_check import INVALID, NO_PARSER, NOT_CHECKED, VALID, main

MODULE = Path(config_check.__file__)


def _check(
    tmp_path: Path, capsys: pytest.CaptureFixture[str], name: str, text: bytes
) -> tuple[int, str]:
    path = tmp_path / name
    path.write_bytes(text)
    status = main([name.rsplit(".", 1)[1], str(path)])
    return status, capsys.readouterr().err.strip()


@pytest.mark.parametrize(
    ("name", "text"),
    [
        ("a.json", b'{"a": 1, "b": [1, 2]}'),
        ("a.yaml", b"a: 1\n---\nb: 2\n"),
        ("a.yaml", b"base: &b {a: 1, b: 2}\nderived:\n  <<: *b\n  a: 3\n"),
        ("a.toml", b"[server]\nport = 8080\n"),
    ],
)
def test_a_valid_file_is_status_0_with_nothing_said(
    tmp_path: Path, capsys: pytest.CaptureFixture[str], name: str, text: bytes
) -> None:
    assert _check(tmp_path, capsys, name, text) == (VALID, "")


@pytest.mark.parametrize(
    ("name", "text", "reason"),
    [
        ("a.json", b'{"a": NaN}', "ValueError: NaN is not a JSON number (RFC 8259 section 6)"),
        ("a.json", b'{"a": {"b": 1, "b": 2}}', "ValueError: duplicate name 'b' in an object"),
        ("a.json", b'{"a": 1,}', "JSONDecodeError: "),
        ("a.toml", b"a = 1\na = 2\n", "TOMLDecodeError: "),
        (
            "a.yaml",
            b"a: 1\na: 2\n",
            "ConstructorError: found duplicate key 'a' at line 2, column 1"
            " (while constructing a mapping at line 1, column 1)",
        ),
        ("a.yaml", b"ok: 1\n---\nc: 1\nc: 2\n", "ConstructorError: found duplicate key 'c'"),
        ("a.yaml", b"a: [1\n", "ParserError: "),
        ("a.yaml", b"a: \xff\n", "UnicodeDecodeError: "),
    ],
)
def test_an_invalid_file_is_status_4_with_its_reason_first(
    tmp_path: Path, capsys: pytest.CaptureFixture[str], name: str, text: bytes, reason: str
) -> None:
    status, said = _check(tmp_path, capsys, name, text)

    assert status == INVALID
    assert said.startswith(reason)
    # The file's name is the caller's to give: a long path never pushes the reason out of view.
    assert str(tmp_path) not in said


def test_a_missing_parser_is_status_3_naming_it(
    tmp_path: Path, capsys: pytest.CaptureFixture[str], monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setitem(sys.modules, "yaml", None)

    status, said = _check(tmp_path, capsys, "a.yaml", b"a: 1\n")

    assert status == NO_PARSER
    assert said.startswith("no yaml parser: ")
    assert "yaml" in said.removeprefix("no yaml parser: ")


def test_a_file_that_cannot_be_read_or_a_bad_call_is_status_2(
    tmp_path: Path, capsys: pytest.CaptureFixture[str]
) -> None:
    assert main(["json", str(tmp_path / "absent.json")]) == NOT_CHECKED
    assert capsys.readouterr().err.startswith("cannot be read: ")
    for argv in ([], ["xml", "a.xml"], ["json"], ["json", "a", "b"]):
        assert main(argv) == NOT_CHECKED
        assert capsys.readouterr().err.startswith("usage: config_check.py {json,yaml,toml} FILE")


def test_a_reason_without_a_problem_is_the_error_itself() -> None:
    class Bare(Exception):
        problem = None

    assert config_check.yaml_reason(Bare("plain")) == "plain"  # pyright: ignore[reportArgumentType] - a stand-in for a YAMLError


def test_it_runs_by_its_path_isolated_and_ignores_a_yaml_py_beside_the_caller(
    tmp_path: Path,
) -> None:
    # config-validator.sh runs `python -I config_check.py`: -I keeps the current directory and
    # PYTHONPATH off the module path, so a yaml.py in the tree being checked is never imported.
    marker = tmp_path / "imported"
    (tmp_path / "yaml.py").write_text(f"open({str(marker)!r}, 'w').close()\n", encoding="utf-8")
    (tmp_path / "a.yaml").write_text("a: 1\na: 2\n", encoding="utf-8")

    done = subprocess.run(  # noqa: S603 - argv list, no shell
        [sys.executable, "-I", str(MODULE), "yaml", "a.yaml"],
        cwd=tmp_path,
        env={"PYTHONPATH": str(tmp_path)},
        capture_output=True,
        text=True,
        check=False,
    )

    assert done.returncode == INVALID
    assert done.stderr.startswith("ConstructorError: found duplicate key 'a'")
    assert not marker.exists()
