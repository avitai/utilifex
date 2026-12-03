# Maintainers' runbook

Operational notes for whoever triages issues and keeps the dependencies
current.

## Releases

A release is an annotated tag `vX.Y.Z` on `main` with a dated section in
`CHANGELOG.md`, a GitHub Release for that tag, and the package `utilifex`
on PyPI. The package holds the Python support library and the
`utilifex-job` command; the scripts and the shell library are installed
from a clone (see the README). `.github/workflows/publish.yml` publishes
it: no commit or tag push releases anything by itself. Every publish runs
the whole of CI (`ci.yml`) on the released commit first, then uploads the
distributions CI's gates built and checked, the artifact
`python-package-distributions`; the publish workflow builds nothing
itself. It authenticates to PyPI by trusted publishing, so no token is
stored anywhere. The version is stated twice, in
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

3. Run the checks, and build the distributions and check them as CI's
   build job does:

   ```bash
   make lint
   make typecheck
   make test
   make gen-index-check
   make docs-build
   uv run --no-sync bin/threat-model-check
   dist=$(mktemp -d)
   uv build -o "$dist"
   uvx --from twine==7.0.0 twine check --strict "$dist"/*
   ```

4. Commit the version and changelog on a branch and open a pull request:

   ```bash
   gh pr create --base main --fill
   ```

5. Run the macOS workflow on the branch and wait for it to pass. No push
   or pull request runs on macOS, so this is the release's macOS check:

   ```bash
   gh workflow run macos.yml --ref <branch>
   gh run watch "$(gh run list --workflow macos.yml --limit 1 --json databaseId --jq '.[0].databaseId')"
   ```

6. Merge the pull request once its `required` check and the macOS run
   have passed.

7. Tag the release commit `main` holds, and push only the tag: `main`
   itself changes only through pull requests.

   ```bash
   git switch main
   git pull --ff-only
   git tag -a vX.Y.Z -m "utilifex X.Y.Z"
   git push origin vX.Y.Z
   ```

8. Publish a GitHub Release for the tag. Publishing it runs
   `publish.yml`, which runs CI on the tagged commit, checks that the
   version of the distributions CI built is the tag's (the run's ref must
   be `refs/tags/vX.Y.Z`), and uploads them to PyPI:

   ```bash
   gh release create vX.Y.Z --verify-tag --generate-notes
   ```

   The same release can be made from the workflow instead, which creates
   the GitHub Release with generated notes and then publishes:

   ```bash
   gh workflow run publish.yml --ref vX.Y.Z -f target=github-release -f version_tag=vX.Y.Z
   ```

   A run from the tag with `target=pypi` publishes an existing release
   that did not reach PyPI, after the same check. If the publish job
   stops for its environment's approval (below), approve it in the run.

9. Verify the release: the project page
   <https://pypi.org/project/utilifex/> shows `X.Y.Z`, and the package
   installs and runs from a clean directory, outside any clone:

   ```bash
   cd "$(mktemp -d)"
   uv tool install utilifex==X.Y.Z
   utilifex-job --version      # utilifex-job X.Y.Z
   uv tool uninstall utilifex
   ```

### TestPyPI

To try the trusted-publishing setup before a real release, run the
workflow with `target=testpypi` from any branch. It runs CI and uploads
its distributions to <https://test.pypi.org/project/utilifex/>, skipping
a version already there:

```bash
gh workflow run publish.yml --ref <branch> -f target=testpypi
```

### One-time setup

Done once, before the first release, by an owner of the PyPI project and
an administrator of the repository.

1. On PyPI, add a trusted publisher to the project `utilifex` (for a
   project that does not exist yet, a "pending publisher" under the
   account's publishing settings), of kind GitHub, with:

   - Owner: `avitai`
   - Repository: `utilifex`
   - Workflow: `publish.yml`
   - Environment: `pypi`

2. On TestPyPI, add the same publisher with the environment `testpypi`.
3. In the repository's settings, create the environments `pypi` and
   `testpypi`. Limit `pypi` to the tags `v*` (deployment branches and
   tags), and give it required reviewers if a person should approve every
   upload.

If PyPI refuses an upload with `invalid-publisher`, check the trusted
publisher's four fields against the list above before looking for a
token: no token is used. The identity the workflow presents is
`repo:avitai/utilifex:environment:pypi` (`testpypi` for TestPyPI).

### Interrupted release

If the workflow stops before it created the GitHub Release, create it
from the tagged commit; publishing it runs the upload:

```bash
gh release create vX.Y.Z --verify-tag --generate-notes
```

A version is uploaded to PyPI once: a release that reached PyPI with a
fault is fixed by a new version, never by uploading the same one again.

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
  Remove the trusted publishers on PyPI and TestPyPI until the workflows
  are trusted again.
- **A faulty release on PyPI.** Yank the version on PyPI, which keeps it
  installable only by its exact version, and release a fixed one.
