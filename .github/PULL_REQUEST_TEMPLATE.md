<!--
  Use a Conventional Commits title:
      feat(<scope>): …
      fix(<scope>): …
      docs: …    test: …    chore: …    refactor: …    perf: …    ci: …
  See: https://www.conventionalcommits.org/
-->

## Summary

<!-- One or two sentences. WHY this change, not WHAT (the diff already shows what). -->

## Linked issue

Closes #

## Type of change

- [ ] New script (under `scripts/<category>/`)
- [ ] Helper change (under `lib/bash/` or `src/utilifex/`)
- [ ] Bug fix
- [ ] Documentation update
- [ ] Tooling / CI change
- [ ] Refactor (no behavior change)

## Checklist

- [ ] PR title follows [Conventional Commits](https://www.conventionalcommits.org/)
- [ ] `make lint` passes
- [ ] `make test` passes
- [ ] `make typecheck` passes (Python changes)
- [ ] Tests added or updated for the change
- [ ] Docstring / README / category guide updated
- [ ] `CHANGELOG.md` entry added under `[Unreleased]` (required for changes to `scripts/`, `lib/`, `bin/` or `src/utilifex/`)
- [ ] Any new Python dependency is in `pyproject.toml` and `uv.lock`; any new system command is named in the script's `Deps-Required` or `Deps-Optional` header
- [ ] `make gen-index-check` passes (script header changes)

## How was this tested?

<!-- Commands run, OS(es) tested, fixtures used. CI alone is not enough for new scripts. -->

## Notes for the reviewer

<!-- Anything they should look at first, surprising trade-offs, follow-ups deferred. -->
