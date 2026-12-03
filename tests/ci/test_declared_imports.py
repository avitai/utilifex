"""Every module a test or a tool under bin/ imports is declared where that file runs.

deptry (the commit hook, configured in pyproject.toml) holds src/ and scripts/ to the runtime
dependencies. It reads only files named *.py and has no notion of a test's own scope, so this
file holds the rest to the same rule: a tool under bin/ runs in the environment `uv sync --locked`
builds, which holds the runtime dependencies alone; a test runs in the development environment,
which adds the `dev` extra. A module that arrives only through another package (`click` through
`typer`) is not declared: a newer release of that package can drop it.
"""

from __future__ import annotations

import ast
import re
import subprocess
import sys
import tomllib
from functools import cache
from importlib.metadata import packages_distributions
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
pytestmark = pytest.mark.requires("git")


def _name(requirement: str) -> str:
    """The normalised distribution name of a requirement such as `pyyaml>=6.0`."""
    match = re.match(r"[A-Za-z0-9][A-Za-z0-9._-]*", requirement)
    assert match is not None, requirement
    return re.sub(r"[-_.]+", "-", match.group(0)).lower()


def _declared(*extras: str) -> set[str]:
    project = tomllib.loads((ROOT / "pyproject.toml").read_text(encoding="utf-8"))["project"]
    names = {_name(r) for r in project["dependencies"]}
    for extra in extras:
        names |= {_name(r) for r in project["optional-dependencies"][extra]}
    return names


def _imported_roots(source: str) -> set[str]:
    roots: set[str] = set()
    for node in ast.walk(ast.parse(source)):
        if isinstance(node, ast.Import):
            roots.update(alias.name.split(".")[0] for alias in node.names)
        elif isinstance(node, ast.ImportFrom) and node.level == 0 and node.module:
            roots.add(node.module.split(".")[0])
    return roots


@cache
def _providers() -> dict[str, list[str]]:
    """Each importable top-level module, with the distributions that provide it."""
    return dict(packages_distributions())


def undeclared(source: str, declared: set[str], local: set[str]) -> set[str]:
    """The modules `source` imports that are neither the standard library, this package, a
    module in `local`, nor provided by a distribution in `declared`."""
    providers = _providers()
    found: set[str] = set()
    for root in _imported_roots(source):
        if root in sys.stdlib_module_names or root == "utilifex" or root in local:
            continue
        distributions = {_name(d) for d in providers.get(root, [])}
        if not distributions & declared:
            found.add(root)
    return found


def _tracked(*pathspecs: str) -> list[Path]:
    listed = subprocess.run(  # noqa: S603 - argv list, no shell
        ["git", "-C", str(ROOT), "ls-files", "--", *pathspecs],  # noqa: S607 - git from PATH
        check=True,
        capture_output=True,
        text=True,
    )
    return [ROOT / name for name in listed.stdout.splitlines()]


def _python_tools() -> list[Path]:
    return [
        path
        for path in _tracked("bin")
        if path.read_text(encoding="utf-8").startswith("#!/usr/bin/env python3")
    ]


def test_a_transitive_import_is_found() -> None:
    # Positive control: pluggy is installed, through pytest, and declared nowhere.
    found = undeclared("import pluggy\nimport typer\nimport json\n", _declared("dev"), set())

    assert found == {"pluggy"}


def test_the_tools_under_bin_import_only_runtime_dependencies() -> None:
    tools = _python_tools()
    # Modules beside the tools, which Python finds first on sys.path (bin/_clone_interpreter.py).
    local = {path.stem for path in _tracked("bin") if path.suffix == ".py"}
    found = {
        path.relative_to(ROOT).as_posix(): sorted(missing)
        for path in tools
        if (missing := undeclared(path.read_text(encoding="utf-8"), _declared(), local))
    }

    # check-deps, find-script, gen-index, job and threat-model-check: a sweep over nothing passes.
    assert len(tools) == 5
    assert found == {}


def test_the_tests_import_only_runtime_and_dev_dependencies() -> None:
    tests = [path for path in _tracked("tests") if path.suffix == ".py"]
    # Modules the tests import from one another, by their file or directory names.
    local = {path.stem for path in tests} | {path.parent.name for path in tests}
    found = {
        path.relative_to(ROOT).as_posix(): sorted(missing)
        for path in tests
        if (missing := undeclared(path.read_text(encoding="utf-8"), _declared("dev"), local))
    }

    assert len(tests) > 50
    assert found == {}
