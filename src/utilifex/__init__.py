"""`utilifex`: helpers for the scripts of the utilifex toolkit.

The Python helpers under `utilifex.*` mirror the bash helpers under
`lib/bash/`. The JSON report of `utilifex.report` has the fields of the one
`lib/bash/json.sh` writes (see `tests/lib/test_report_parity.py`).
"""

from importlib import metadata

try:
    __version__: str = metadata.version("utilifex")
except metadata.PackageNotFoundError:  # editable install / source checkout
    __version__ = "0.0.0+local"

__all__ = ["__version__"]
