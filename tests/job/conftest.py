"""The fixture every job-tool test uses."""

from __future__ import annotations

import subprocess
from collections.abc import Iterator
from pathlib import Path

import pytest

from .support import Bench


@pytest.fixture
def bench(tmp_path: Path) -> Iterator[Bench]:
    made = Bench(tmp_path)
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
