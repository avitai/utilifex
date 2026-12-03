# `docker`: guide

> Container-image hygiene helpers. The four scripts answer the four
> questions you repeat every release cycle:
>
> *Are the Dockerfiles + compose specs syntactically clean?*
> *Does this image have known CVEs?*
> *Why is this image so fat?*
> *What's still sitting in the registry from last year?*

## What's in here

| Script | What it does |
|---|---|
| [`compose-lint.sh`](compose-lint.sh) (held) | Walk a directory, run `hadolint` on every Dockerfile and `docker compose config` on every compose file. hadolint must print its JSON array and `docker compose` the rendered file as JSON: empty or other output is "could not check". Aggregates findings by severity; exits 1 at the `--fail-on` level (`error`, `warning`, `info` or `style`), and 2 when something could not be checked (an unreadable directory, no `hadolint` for the Dockerfiles found, no `docker compose` for the compose files found). Needs `jq`. |
| [`image-vuln-scan.sh`](image-vuln-scan.sh) | Wrap `trivy` (preferred, vulnerabilities only) or `grype` against an image or a directory, read the JSON with `jq`, count each finding once by severity, exit 1 at the `--fail-on` level (`critical`, `high`, `medium`, `low`, `negligible` or `unknown`) and 2 when the scan did not complete, empty or non-JSON scanner output included. `--timeout` uses `timeout`, or `gtimeout` on macOS. CI-friendly. |
| [`image-size-auditor.py`](image-size-auditor.py) (held) | Read `docker history`, list the top-N largest layers, and flag well-known waste patterns in each layer's build command (apt cache not cleaned, pip without `--no-cache-dir`, secret-shaped strings, `chmod -R`, a COPY or ADD of `.cache`, `__pycache__` or `.git`). |
| [`registry-cleanup.py`](registry-cleanup.py) | Talk to a Docker Registry v2 / OCI registry over the HTTP API; list repositories and every page of tags; delete the manifest of tags whose image was created more than `--age` days ago, never one a kept tag (or a kept multi-platform index) points to. Dry-run by default; respects `--keep <regex>` and `--keep-last N`; deletes nothing in a repository it could not read in full, and exits 2 for it. Credentials follow a redirect only within the same origin; a redirected DELETE is never followed. |

Every script supports `--help`, `--version`, `--dry-run`,
`--json-report=PATH`, `--log-level=LEVEL`. See
[`docs/style.md`](../../docs/style.md#universal-cli-flags).

## Why these four (and not all the obvious tools)?

Left out on purpose: `dive`, `syft`, `nerdctl`, `k9s`, `Buildah`. The reasons:

- `nerdctl` and `k9s` are runtime and cluster managers, which belong
  alongside other system-management tooling, not hygiene checks.
- `dive` is an interactive viewer, and `syft` and `Buildah` produce
  artifacts (SBOMs, images) rather than a pass/fail verdict.

The four shipped here need only Bash or Python plus the tool they
wrap, fail closed for security and hygiene checks, and write the same
schema-v1 JSON report.

## Recommended adoption sequence

Commands on this page use the names `bin/install.sh` gives the
scripts, `utilifex-docker-<name>`.

1. **First: `compose-lint.sh` (held) as a pre-commit hook.** Catches
   unpinned base images, other `hadolint` findings, and broken compose
   YAML before the diff lands. It needs `jq`, and `hadolint` and
   `docker compose` for the files it finds (it exits 2 rather than pass
   files it could not check; `--skip-dockerfile` or `--skip-compose`
   leave a kind out on purpose). Wire into `.pre-commit-config.yaml`:

   ```yaml
   # compose-lint.sh is held, not yet released (its --help says why)
   - repo: local
     hooks:
       - id: compose-lint
         name: lint Dockerfiles + compose
         language: system
         entry: utilifex-docker-compose-lint
         pass_filenames: false
   ```

2. **Next: `image-vuln-scan.sh` in the build pipeline.** Run after
   `docker build`, before `docker push`. Emit JSON to `artifacts/`
   so the CI dashboard has trend data. Start with `--fail-on
   critical`; tighten to `high` once the fleet is clean.

3. **Then: `image-size-auditor.py` (held) on every promoted image.**
   The "suspect patterns" check is fast and catches common
   regressions (someone adds `RUN apt-get install foo` without the
   cache clean; a build command carries an `AWS_SECRET...` value or a
   private key). Wire into the same JSON pipeline.

4. **Later: `registry-cleanup.py` on a weekly cron.** Self-hosted
   registries only: Docker Hub, GHCR, ECR have their own retention
   knobs. Always dry-run first; review the plan before flipping
   `--apply` on. Pair with the registry's
   `garbage-collect` command to actually free disk.

## Universal flags & contracts

- `--json-report=PATH` writes a schema-v1 JSON report. Same shape as
  every other category's scripts.
- `--dry-run` (or `-n`) prints what would be done without touching
  the registry / running the scanner / deleting tags.
- `--log-level=LEVEL` sets the log verbosity (`DEBUG`, `INFO`, `WARN`
  or `ERROR`).

## Universal escape hatches

- `utilifex-docker-compose-lint` (held) skips Dockerfile or compose passes via
  `--skip-dockerfile` / `--skip-compose`.
- `utilifex-docker-image-vuln-scan` lets you pin a specific scanner via
  `--scanner trivy|grype` if `auto` picked the wrong one.
- `utilifex-docker-image-size-auditor --fail-on never` (held) reports findings without
  failing the run: useful for advisory-only CI jobs.
- `utilifex-docker-registry-cleanup --keep '^(latest|stable|v\d+\.\d+\.\d+)$'`
  protects release tags regardless of age.

## See also

- [`decision-matrix.md`](decision-matrix.md): when to install Podman,
  Buildah, dive, syft + grype, hadolint, nerdctl, k9s, etc.
- [`recipes/ci-image-pipeline.md`](recipes/ci-image-pipeline.md): wire
  all four scripts into a release pipeline.
- [`recipes/registry-hygiene.md`](recipes/registry-hygiene.md): keep a
  self-hosted registry from drowning in stale tags.
- [`recipes/rootless-migration.md`](recipes/rootless-migration.md):
  switch from Docker Engine to Podman without breaking the build.
