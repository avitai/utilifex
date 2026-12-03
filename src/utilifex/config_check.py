"""Validate one JSON, YAML or TOML file: the parser behind config-validator.sh.

`scripts/text-processing/config-validator.sh` runs this file by its path, under the clone's
interpreter, the one `bin/install.sh` binds a Python script's launcher to, so the YAML parser it
needs is the one the lock provides (PyYAML, a runtime dependency in `pyproject.toml`):

    .venv/bin/python -I src/utilifex/config_check.py KIND FILE

KIND is `json`, `yaml` or `toml`. The status is `VALID` (0), `INVALID` (4) with the reason on
stderr, the fact first and with no file name, `NO_PARSER` (3) naming the module that could not be
imported, or `NOT_CHECKED` (2) for a usage error or a file that could not be read. Any other
status is a crash, which the script reports as a file it could not check. `-I` keeps the current
directory and `PYTHONPATH` off the module path, so a `yaml.py` in the tree being checked is never
imported. Only the standard library and PyYAML are imported, so the file runs by its path.

What valid means:

- JSON: RFC 8259 section 6, "Numeric values that cannot be represented in the grammar below
  (such as Infinity and NaN) are not permitted", which `json.load` reads unless
  `parse_constant` refuses them; section 4, "The names within an object SHOULD be unique",
  refused as well, since "the behavior of software that receives such an object is
  unpredictable".
- YAML: the YAML 1.2.2 specification, "Nodes": a mapping is "an unordered set of key/value node
  pairs, with the restriction that each of the keys is unique"; PyYAML's safe loader keeps the
  last value of a repeated key, so a loader that refuses one is used. A merge key (`<<`) is not a
  key of the mapping, and the keys it brings in may be overridden. Every document of a file is
  read.
- TOML: `tomllib` refuses a key defined twice, as the TOML 1.0 specification requires.
"""

from __future__ import annotations

import json
import sys
from collections.abc import Callable, Hashable
from pathlib import Path
from typing import TYPE_CHECKING, Any, Final, NoReturn

if TYPE_CHECKING:
    import yaml

VALID: Final = 0
NOT_CHECKED: Final = 2
NO_PARSER: Final = 3
INVALID: Final = 4
_MERGE_TAG: Final = "tag:yaml.org,2002:merge"


class Invalid(ValueError):
    """A file that is not valid, with the reason as it is reported: its kind first."""


def _unique_pairs(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    names: set[str] = set()
    for name, _ in pairs:
        if name in names:
            msg = f"duplicate name {name!r} in an object"
            raise ValueError(msg)
        names.add(name)
    return dict(pairs)


def _refuse_constant(name: str) -> NoReturn:
    msg = f"{name} is not a JSON number (RFC 8259 section 6)"
    raise ValueError(msg)


def check_json(path: Path) -> None:
    """Raise ValueError when the JSON file at `path` is not valid."""
    with path.open(encoding="utf-8") as handle:
        json.load(handle, parse_constant=_refuse_constant, object_pairs_hook=_unique_pairs)


def check_toml(path: Path) -> None:
    """Raise ValueError when the TOML file at `path` is not valid."""
    import tomllib  # noqa: PLC0415 - here, so a missing parser is status 3 and not a crash

    with path.open("rb") as handle:
        tomllib.load(handle)


def _unique_key_loader() -> type[yaml.SafeLoader]:
    """PyYAML's safe loader, refusing a key repeated within one mapping."""
    import yaml  # noqa: PLC0415 - here, so a missing parser is status 3 and not a crash

    class UniqueKeyLoader(yaml.SafeLoader):
        def construct_mapping(
            self, node: yaml.MappingNode, deep: bool = False
        ) -> dict[Hashable, Any]:
            seen: set[tuple[type, object]] = set()
            for key_node, _ in node.value:
                if key_node.tag == _MERGE_TAG:
                    continue
                # typeshed leaves construct_object's node and result unannotated.
                construct: Callable[..., object] = self.construct_object  # pyright: ignore[reportUnknownMemberType, reportUnknownVariableType]
                key = construct(key_node, deep=deep)
                try:
                    marker = (type(key), key)
                    duplicate = marker in seen
                except TypeError:
                    continue  # the safe loader refuses an unhashable key itself
                if duplicate:
                    raise yaml.constructor.ConstructorError(
                        "while constructing a mapping",
                        node.start_mark,
                        f"found duplicate key {key!r}",
                        key_node.start_mark,
                    )
                seen.add(marker)
            return super().construct_mapping(node, deep=deep)

    return UniqueKeyLoader


def _at(mark: yaml.Mark) -> str:
    """Where a PyYAML mark points, counted from 1, without the file's name."""
    return f"at line {mark.line + 1}, column {mark.column + 1}"


def yaml_reason(error: yaml.YAMLError) -> str:
    """PyYAML's reason, the problem first: its own message starts with the file's name, twice."""
    if not isinstance(error, _marked_error()) or not error.problem:
        return str(error)
    reason = error.problem
    if error.problem_mark is not None:
        reason += f" {_at(error.problem_mark)}"
    if error.context:
        where = f" {_at(error.context_mark)}" if error.context_mark is not None else ""
        reason += f" ({error.context}{where})"
    return reason


def _marked_error() -> type[yaml.MarkedYAMLError]:
    import yaml  # noqa: PLC0415 - here, so a missing parser is status 3 and not a crash

    return yaml.MarkedYAMLError


def check_yaml(path: Path) -> None:
    """Raise ValueError when the YAML file at `path` is not valid, in any of its documents."""
    import yaml  # noqa: PLC0415 - here, so a missing parser is status 3 and not a crash

    loader = _unique_key_loader()
    try:
        with path.open(encoding="utf-8") as handle:
            for _ in yaml.load_all(handle, Loader=loader):  # noqa: S506 - the loader is a SafeLoader subclass
                pass
    except yaml.YAMLError as error:
        raise Invalid(f"{type(error).__name__}: {yaml_reason(error)}") from error


CHECKS: Final[dict[str, Callable[[Path], None]]] = {
    "json": check_json,
    "yaml": check_yaml,
    "toml": check_toml,
}


def _say(message: str) -> None:
    print(message, file=sys.stderr)


def main(argv: list[str]) -> int:
    """Check FILE as KIND, for argv `KIND FILE`; return the status the module docstring gives."""
    if len(argv) != len(("KIND", "FILE")) or argv[0] not in CHECKS:
        _say(f"usage: config_check.py {{{','.join(CHECKS)}}} FILE")
        return NOT_CHECKED
    kind, path = argv[0], Path(argv[1])
    try:
        CHECKS[kind](path)
    except ImportError as error:
        _say(f"no {kind} parser: {error}")
        return NO_PARSER
    except OSError as error:
        _say(f"cannot be read: {error.strerror or error}")
        return NOT_CHECKED
    except ValueError as error:
        _say(str(error) if isinstance(error, Invalid) else f"{type(error).__name__}: {error}")
        return INVALID
    return VALID


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
