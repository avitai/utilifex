"""The development prerequisites a test run drives, checked before its first test runs.

A test that drives a development prerequisite (`DEVELOPMENT_PREREQUISITES` in
src/utilifex/deps.py) names it: `@pytest.mark.requires("restic")`, or a module's `pytestmark`.
Once the run's tests are selected, the prerequisites they name are checked by the code `make
setup-check` runs, for this platform only (a prerequisite another platform needs alone is not
asked for), and a run whose tests drive one this machine lacks stops before any test with one
message: each one missing, what needs it, the command that installs it, and `make setup-check`.
A run of tests that drive nothing runs anywhere. tests/conftest.py takes these hooks in.
"""

from __future__ import annotations

import pytest

from utilifex import deps

MARKER = "requires"


def pytest_configure(config: pytest.Config) -> None:
    """Declare the marker, so `--strict-markers` accepts it."""
    config.addinivalue_line(
        "markers",
        f"{MARKER}(name, ...): development prerequisites the test drives (utilifex.deps); "
        "the run stops before any test when this machine lacks one",
    )


def pytest_collection_finish(session: pytest.Session) -> None:
    """Stop the run before its first test when its tests drive a prerequisite this machine lacks.

    Raises:
        pytest.UsageError: A prerequisite is missing, or a marker names none the pytest tests
            drive; pytest prints the message and exits 4.
    """
    if session.config.option.collectonly:
        return
    names = [
        str(name)
        for item in session.items
        for marker in item.iter_markers(MARKER)
        for name in marker.args
    ]
    try:
        prerequisites = deps.prerequisites_for(names, "pytest")
    except ValueError as e:
        raise pytest.UsageError(f"@pytest.mark.{MARKER}: {e}") from e
    platform = deps.detect_platform()
    missing = deps.missing(prerequisites, platform)
    if missing:
        lines = [line for status in missing for line in deps.report(status, platform)]
        heading = (
            f"The tests selected drive development prerequisites this machine lacks ({platform}):"
        )
        raise pytest.UsageError("\n".join([heading, *lines, deps.REMEDY]))
