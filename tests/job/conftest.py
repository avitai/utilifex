"""The fixtures every job-tool test uses.

A test sees only the capped units it makes. On Linux admission counts every memory-capped unit
of the user's systemd manager, so a test that read the real tree would wait on whatever other
work the machine runs. `UTILIFEX_JOB_CGROUP_ROOT` points the tool, in this process and in every
job the bench starts, at an empty tree of the test's own, outside the test's `tmp_path`, which
some tests require empty; `real_tree` lifts that for the tests that are about real units, which
they start and then name.
"""

from __future__ import annotations

import subprocess
from collections.abc import Iterator
from pathlib import Path

import pytest

from utilifex.job.claims import CGROUP_ROOT_VARIABLE, user_manager_cgroup

from .support import Bench


@pytest.fixture(autouse=True)
def isolated_cgroup_view(
    tmp_path_factory: pytest.TempPathFactory, monkeypatch: pytest.MonkeyPatch
) -> Path:
    """An empty cgroup tree as the view of every test: no unit of the machine is in it."""
    view = tmp_path_factory.mktemp("cgroup-view")
    monkeypatch.setenv(CGROUP_ROOT_VARIABLE, str(view))
    return view


@pytest.fixture
def real_tree(monkeypatch: pytest.MonkeyPatch) -> Path:
    """The user manager's own cgroup, for a test about units it starts there and names."""
    monkeypatch.delenv(CGROUP_ROOT_VARIABLE)
    return user_manager_cgroup()


@pytest.fixture
def bench(tmp_path: Path, isolated_cgroup_view: Path) -> Iterator[Bench]:
    made = Bench(tmp_path, isolated_cgroup_view)
    made.state.mkdir()
    yield made
    # Let every job end by itself first: a killed tool cannot stop its job's scope.
    for tag in made.tags:
        made.release(tag)
    for process in made.started:
        try:
            process.wait(timeout=20)
        except subprocess.TimeoutExpired:
            process.terminate()
            process.wait()
