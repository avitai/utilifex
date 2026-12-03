# ADR 0001: Python package lives at `src/utilifex/`, not `lib/python/utilifex/`

- **Status:** Accepted
- **Date:** 2026-04-27

## Context

The first layout placed both helper libraries under `lib/`:

```text
lib/
├── bash/      # sourced helpers
└── python/    # importable Python package
```

The motivation was symmetry: both helper trees in one place, and
keeping `lib/` the obvious answer to *"where do the shared helpers live?"*

Three hatchling mappings in `pyproject.toml` were tried:

1. **`packages = ["lib/python/utilifex"]`** with no `sources` rewrite.
   Hatchling silently produced an empty wheel (only the `.dist-info`
   was installed).
2. **`force-include = { "lib/python/utilifex" = "utilifex" }`**. This
   produced a wheel with the package contents, BUT `force-include`
   *copies* files at build time. An editable install (`uv pip install
   -e .`) ended up pointing at the copy under
   `.venv/lib/python3.12/site-packages/utilifex/`, not the source, so
   any edit required a reinstall to take effect.
3. **`sources = ["lib/python"]` + `packages = ["lib/python/utilifex"]`**.
   Hatchling silently produced an empty wheel, same as (1).

None of these gave a working editable install rooted under `lib/python/`.

## Decision

Move the Python package to `src/utilifex/` (PEP 517 src-layout).
Hatchling supports this with a single line:

```toml
[tool.hatch.build.targets.wheel]
packages = ["src/utilifex"]
```

`uv pip install -e .` produces a real editable install that points at
`src/utilifex/`; changes are picked up immediately. Pyright resolves the
package via `extraPaths = ["src"]` plus `venvPath = "."` / `venv = ".venv"`.

`lib/bash/` keeps its place under `lib/`, and `lib/README.md` describes
both helper trees together.

## Consequences

### Positive

- `uv pip install -e .` works without ceremony.
- The src layout is a widely used Python convention, so contributors
  meet nothing specific to this project.
- Pyright finds the package with `extraPaths = ["src"]` and no other
  setting.

### Negative

- Loss of symmetry: shell helpers under `lib/`, the Python package under
  `src/`. `lib/README.md` describes both trees together and points
  readers at this ADR.
- A helper library in a further language would face the same choice of
  location.

### Neutral

- No change at run time. The package's import path stays `utilifex`;
  only the location of its source moved.

## References

- [hatchling build configuration](https://hatch.pypa.io/latest/config/build/#packages)
- [src layout and flat layout](https://packaging.python.org/en/latest/discussions/src-layout-vs-flat-layout/)
