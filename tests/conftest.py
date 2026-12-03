"""Shared pytest fixtures and helpers."""

from __future__ import annotations

import logging
import os
from collections.abc import Iterator
from pathlib import Path

import pytest

# A run whose tests drive a development prerequisite this machine lacks stops before its first
# test, naming each one and the command that installs it (tests/prerequisites.py).
from prerequisites import pytest_collection_finish, pytest_configure

__all__ = ["pytest_collection_finish", "pytest_configure"]

# typer decides at import whether to force terminal styling, and does so on a CI runner
# (GITHUB_ACTIONS) or under FORCE_COLOR; styled help splits a flag such as `--dry-run` across
# escape codes. This is the switch typer reads for plain output; it is set before any test
# module imports typer.
os.environ["_TYPER_FORCE_DISABLE_TERMINAL"] = "1"

REPO_ROOT = Path(__file__).resolve().parent.parent
LIB_BASH = REPO_ROOT / "lib" / "bash"


@pytest.fixture
def tmp_repo(tmp_path: Path) -> Path:
    """A throwaway directory representing an isolated repo root."""
    (tmp_path / "lib").mkdir()
    return tmp_path


@pytest.fixture
def _isolated_env(  # pyright: ignore[reportUnusedFunction] -- opt-in test fixture
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Strip UTILIFEX_* env so each test starts from a clean slate."""
    for key in [k for k in os.environ if k.startswith("UTILIFEX_") or k == "DRY_RUN"]:
        monkeypatch.delenv(key, raising=False)


@pytest.fixture
def lib_bash_dir() -> Path:
    """Path to the bash helper library."""
    return LIB_BASH


@pytest.fixture(autouse=True)
def _scrub_utilifex_env() -> Iterator[None]:  # pyright: ignore[reportUnusedFunction]
    """Clear UTILIFEX_*/DRY_RUN env vars at the end of every test.

    `utilifex.cli.prepare_context` writes `DRY_RUN=1` into `os.environ` so
    subprocess children see it. If a test exercises that path, the env
    var leaks into later tests and silently breaks subprocess-based
    assertions in unrelated test files. This fixture cleans up the only
    env vars the package writes.
    """
    yield
    for key in [k for k in list(os.environ) if k.startswith("UTILIFEX_") or k == "DRY_RUN"]:
        os.environ.pop(key, None)


@pytest.fixture(autouse=True)
def _logs_in_tmp(  # pyright: ignore[reportUnusedFunction] -- autouse fixture
    tmp_path_factory: pytest.TempPathFactory, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Send the logs of every test, and of the scripts it runs, to a directory of its own.

    `utilifex.log` and `lib/bash/log.sh` log under `$XDG_STATE_HOME`, which would otherwise be
    the home directory of whoever runs the tests.
    """
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path_factory.mktemp("state")))
    monkeypatch.delenv("LOG_DIR", raising=False)


@pytest.fixture(autouse=True)
def _restore_root_logging() -> Iterator[None]:  # pyright: ignore[reportUnusedFunction]
    """Take back the root-logger handlers and level a test left behind.

    `utilifex.log.configure` is called once per script and attaches handlers to
    the root logger; tests call it, and `utilifex.cli.prepare_context` which
    calls it, many times in one process. A handler left behind holds the
    `sys.stderr` pytest captured for that test, which pytest closes when the
    test ends, so a later test that flushes the root handlers fails with
    "I/O operation on closed file". pytest attaches handlers of its own to the
    root logger around each phase; those are left alone.
    """
    root = logging.getLogger()
    before = list(root.handlers)
    level = root.level
    yield
    for handler in list(root.handlers):
        if handler in before or type(handler).__module__.startswith("_pytest"):
            continue
        root.removeHandler(handler)
        handler.close()
    root.setLevel(level)
