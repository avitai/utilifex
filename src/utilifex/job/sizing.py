"""Size the memory a job is given from what its earlier runs needed.

The figures are the Kubernetes Vertical Pod Autoscaler recommender's defaults
(vertical-pod-autoscaler/docs/flags.md): `recommendation-margin-fraction` 0.15, "Fraction of usage
added as the safety margin to the recommended request", and `oom-bump-up-ratio` 1.2, "Default
memory bump up ratio when OOM occurs". HTCondor's guidance is to state "the single worst-case
value", so every record of the label counts, not the latest.
"""

from __future__ import annotations

import math
from collections.abc import Iterable, Mapping
from typing import Final, cast

from utilifex.job.errors import OOM_KILLED

MARGIN: Final = 1.15
"""A measured peak is given this much room."""

AFTER_KILL: Final = 1.2
"""A limit the job met is raised by this much."""

_MIB: Final = 2**20


def _whole(value: object) -> int | None:
    """Return `value` if it is a whole number, else None."""
    return value if isinstance(value, int) and not isinstance(value, bool) else None


def _event(record: Mapping[str, object], name: str) -> int:
    events = record.get("events")
    if not isinstance(events, Mapping):
        return 0
    return _whole(cast("Mapping[str, object]", events).get(name)) or 0


def _met_its_limit(record: Mapping[str, object]) -> bool:
    """Whether the job was held at its limit, so that its peak is only a lower bound."""
    memory, peak = _whole(record.get("memory")), _whole(record.get("peak_bytes"))
    at_limit = (
        record.get("peak_kind") == "kernel"
        and memory is not None
        and peak is not None
        and peak >= memory
    )
    return (
        record.get("status") == OOM_KILLED
        or _event(record, "oom_kill") > 0
        or _event(record, "max") > 0
        or at_limit
    )


def _need(record: Mapping[str, object]) -> float | None:
    """What this run says the job needs, or None when it says nothing."""
    memory, peak = _whole(record.get("memory")), _whole(record.get("peak_bytes"))
    if memory is not None and _met_its_limit(record):
        return memory * AFTER_KILL
    if peak is not None:
        return peak * MARGIN
    return None


def sized_memory(label: str, records: Iterable[Mapping[str, object]]) -> int | None:
    """Return the memory to give `label`, in bytes, or None when no record supports a size.

    Args:
        label: The job's label.
        records: The ledger's records, any labels.

    Returns:
        The largest need among the label's records, rounded up to a whole mebibyte.
    """
    needs = [need for record in records if record.get("label") == label if (need := _need(record))]
    if not needs:
        return None
    return math.ceil(max(needs) / _MIB) * _MIB


def supporting_records(label: str, records: Iterable[Mapping[str, object]]) -> int:
    """Return how many of `records` say something about what `label` needs."""
    return sum(1 for record in records if record.get("label") == label and _need(record))
