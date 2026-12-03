# Maintainers' runbook

Operational notes for whoever triages issues and keeps the dependencies
current.

## Releases

A release is an annotated tag on `main` with a dated section in
`CHANGELOG.md`. Nothing is published to PyPI: CI builds the package and
checks that it installs, but no workflow uploads it, and the toolkit is
installed from a clone (see the README). The version is stated twice, in
`VERSION`, which the shell scripts print for `--version` and every JSON
report records, and in `pyproject.toml`, which the Python scripts and the
tools under `bin/` print; `tests/bin/test_versions.py` holds the two
together.

`CHANGELOG.md` follows the spirit of
[Keep a Changelog](https://keepachangelog.com/): every change a user can
see goes under `## [Unreleased]` in the pull request that makes it (the
`changelog-required` check asks for it), and a release moves those entries
under its version and date. Until 0.1.0 is tagged, `[Unreleased]` holds the
description of that first release, and a change before then edits that
description rather than adding a "Fixed" or "Changed" entry for something
no release has shipped.

To cut release `X.Y.Z`:

1. Set the version in `VERSION` and in `pyproject.toml`, then update the
   lock and the installed package, so `--version` prints it:

   ```bash
   uv lock
   uv sync --locked --inexact --extra dev --extra docs --reinstall-package utilifex
   ```

2. In `CHANGELOG.md`, add the heading `## [X.Y.Z] - YYYY-MM-DD` (the day
   of the release) directly under `## [Unreleased]`, so the entries that
   were unreleased become the release's and `[Unreleased]` is empty. Then
   update the links at the end of the file: `[Unreleased]` compares the new
   tag with `HEAD`, and a new `[X.Y.Z]` link compares the previous tag with
   the new one. For 0.1.0, which has no previous tag, the links become:

   ```text
   [Unreleased]: https://github.com/avitai/utilifex/compare/v0.1.0...HEAD
   [0.1.0]: https://github.com/avitai/utilifex/releases/tag/v0.1.0
   ```

3. Run the checks:

   ```bash
   make lint
   make typecheck
   make test
   make gen-index-check
   make docs-build
   ```

4. Commit the version and changelog on a branch, open a pull request and
   merge it once its checks have passed:

   ```bash
   gh pr create --base main --fill
   ```

5. Run the macOS workflow on the merged commit and wait for it to pass. No
   push or pull request runs on macOS, so this is the release's macOS check:

   ```bash
   gh workflow run macos.yml --ref main
   ```

6. Tag the release commit `main` holds, and push only the tag:

   ```bash
   git switch main
   git pull --ff-only
   git tag -a vX.Y.Z -m "utilifex X.Y.Z"
   git push origin vX.Y.Z
   ```

7. Optionally give the tag a release page on GitHub:

   ```bash
   gh release create vX.Y.Z --verify-tag --generate-notes
   ```

## Issue triage

Labels in use:

| Label | When |
|---|---|
| `bug` | Something broke. Applied by the bug-report template. |
| `enhancement` | A new script or option. Applied by the script-request template. |
| `documentation` | Documentation only. Applied by the documentation template. |
| `good first issue` | Small, well scoped, no design question open. |
| `help wanted` | Larger, but the design is already agreed. |

Triage weekly: go through the issues no maintainer has commented on, apply
the right label and leave at least one comment.

## Compatibility: what a user can rely on before 1.0

Until 1.0, any release may change a script's options, output, exit
statuses, JSON report fields or installed command name. What a user can
rely on is that no such change is silent: each one is listed in
`CHANGELOG.md` under the release that makes it, marked **Breaking**, and
the [JSON report](architecture.md#json-report-schema-v1)'s
`schema_version` is raised when its fields change.

A breaking change moves every use in the repository in the same change:
scripts, tests, documentation and recipes. It carries no deprecation
period, alias or migration section: the toolkit keeps no compatibility
names.

## Dependency hygiene

Dependency updates arrive through pull requests a maintainer opens; no
bot opens one or pushes to `main`. No update bot is configured, and a
commit hook refuses a Dependabot configuration, so that every update is
a change a maintainer has read and tested like any other. The scheduled
run of `ci.yml` audits the lock for known vulnerabilities every day.

- Python dependencies: `uv lock --upgrade-package <name>`, committed with
  the change that needs it.
- Commit hook revisions: `pre-commit autoupdate`, reviewed like any other
  change.
- GitHub Actions versions and the tools pinned in workflow files: edited
  by hand in a pull request.

## Quarterly review

Once a quarter, check that each category's decision matrix is still
current:

- Has any listed tool been deprecated or archived upstream?
- Has a new tool become good enough to add to a matrix?

Update the matrices, open an issue for each category that needs new
scripts, and land the changes.

## When something goes wrong

- **CI compromised.** Every action is pinned to a commit. Audit the
  workflow logs and the pins, and rotate any credential a job could read.
