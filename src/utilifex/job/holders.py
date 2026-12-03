"""Who holds the two locks and who waits for them, as the jobs themselves record it.

`flock(2)` grants and releases a lock without saying who holds it, so each tool process records
where it stands: `holders/PID.json` under the state directory, its entry (label, kind, declared
memory, and its start time, which tells it from a later process given the same id) and its
places at the locks (`utilifex.job.locks.Place`). The record is replaced at every step and
removed after the hold is released. A process killed outright leaves its record behind; a
reader takes a record as true only while its process runs with the recorded start time, as
admission does for its own entries, and removes nothing.

A lock held by a process the tool did not start has no record: such a holder is not seen.
"""

from __future__ import annotations

import json
from collections.abc import Sequence
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any, Final, cast

from utilifex.job.admission import Entry
from utilifex.job.locks import LOCK_NAMES, Place
from utilifex.job.records import read_object, write_atomically

DIRECTORY: Final = "holders"
_MODES: Final = ("shared", "exclusive")


class PlaceRecord:
    """The record of where one tool process stands at the locks: a `locks.Marker`."""

    def __init__(self, directory: Path, entry: Entry) -> None:
        """Keep the record of `entry`'s process under the state directory `directory`."""
        self._entry = entry
        self._path = directory / DIRECTORY / f"{entry.pid}.json"

    def mark(self, places: Sequence[Place]) -> None:
        """Record that the process stands at `places` now."""
        self._path.parent.mkdir(exist_ok=True)
        record = {**asdict(self._entry), "places": [asdict(place) for place in places]}
        write_atomically(self._path, json.dumps(record))

    def clear(self) -> None:
        """Record that the process stands at no lock."""
        self._path.unlink(missing_ok=True)


@dataclass(frozen=True, slots=True)
class Standing:
    """A live tool process and where it stands at the locks."""

    entry: Entry
    places: tuple[Place, ...]

    def holds(self, lock: str) -> bool:
        """Whether the process holds `lock`."""
        return any(place.lock == lock and place.held for place in self.places)

    def waits(self) -> Place | None:
        """The lock the process waits for, if it waits for one."""
        return next((place for place in self.places if not place.held), None)


def _place(data: object) -> Place | None:
    if not isinstance(data, dict):
        return None
    item = cast("dict[str, Any]", data)
    lock, mode, held, since = (
        item.get("lock"),
        item.get("mode"),
        item.get("held"),
        item.get("since"),
    )
    if lock not in LOCK_NAMES or mode not in _MODES or not isinstance(held, bool):
        return None
    if not isinstance(since, int | float):
        return None
    return Place(lock=str(lock), mode=str(mode), held=held, since=float(since))


def _standing(path: Path) -> Standing | None:
    data = read_object(path)
    if data is None:
        return None
    entry = Entry.from_mapping(data)
    listed = data.get("places")
    if entry is None or not isinstance(listed, list):
        return None
    places = [_place(item) for item in cast("list[object]", listed)]
    if any(place is None for place in places):
        return None
    return Standing(entry, tuple(place for place in places if place is not None))


def standings(directory: Path) -> list[Standing]:
    """Return where each live tool process stands, ordered by when it started. Writes nothing."""
    found = [
        standing
        for path in sorted(directory.joinpath(DIRECTORY).glob("*.json"))
        if (standing := _standing(path)) is not None and standing.entry.is_alive()
    ]
    return sorted(found, key=lambda standing: (standing.entry.created, standing.entry.pid))
