# Recipe: wire all four docker scripts into a CI image pipeline

**Uses held scripts.** This recipe uses `compose-lint.sh` (held), which is held because files are found by a few fixed names, so others such as `Dockerfile.prod` and `docker-compose.override.yml` are not checked.
This recipe uses `image-size-auditor.py` (held), which is held because common forms of the package commands it seeks, such as `npm ci`, are missed.
`bin/install.sh` installs a held script only when given `--include-held`.

> **Outcome:** every Dockerfile change in your repository is statically
> linted, every built image is CVE-scanned and size-audited, and old
> tags get cleaned up weekly. All four scripts plug into a single
> JSON-report artifact stream that downstream dashboards can consume.

## Problem

You ship containers. You want CI to:

1. Reject a PR with a regressed Dockerfile (un-pinned base, other
   `hadolint` findings, broken compose YAML).
2. Reject a build that introduces a CRITICAL CVE.
3. Warn, not reject, when an image layer shows a known waste pattern.
4. Periodically prune old tags from your self-hosted registry so it
   doesn't fill the disk.

## Prerequisites

- A CI runner (GitHub Actions, GitLab, Buildkite, or similar) that
  can run bash + Python 3.11+, with `utilifex` installed by
  `bin/install.sh --include-held` (the workflows below do this) so the
  `utilifex-docker-*` commands are on `PATH`.
- `docker` available; `hadolint`, `trivy` installed (or `grype`
  fallback).
- For the registry step: HTTP access to a self-hosted v2 registry,
  with `REGISTRY_AUTH` set as a CI secret.

## Steps

### 1. Pre-commit gate (local + CI both run it)

Add to `.pre-commit-config.yaml`:

```yaml
# compose-lint.sh is held, not yet released (its --help says why)
- repo: local
  hooks:
    - id: compose-lint
      name: lint dockerfiles + compose
      language: system
      entry: utilifex-docker-compose-lint
      pass_filenames: false
      always_run: true
```

Optionally tune severity:

```bash
# compose-lint.sh is held, not yet released (its --help says why)
utilifex-docker-compose-lint --fail-on warning \
    --hadolint-config .hadolint.yaml
```

### 2. CI: lint, build, scan, audit

GitHub Actions example (`.github/workflows/image.yml`). Each workflow
in this recipe pins its clone to a commit: replace `<commit>` with the full hash of a utilifex commit
you have reviewed.

```yaml
# compose-lint.sh is held, not yet released (its --help says why)
# image-size-auditor.py is held, not yet released (its --help says why)
jobs:
  image:
    runs-on: ubuntu-latest
    permissions: { packages: write, contents: read }
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-python@v5
        with: { python-version: "3.12" }
      - name: install utilifex
        run: |
          python -m pip install uv
          git clone https://github.com/avitai/utilifex.git "$RUNNER_TEMP/utilifex"
          git -C "$RUNNER_TEMP/utilifex" checkout <commit>
          "$RUNNER_TEMP/utilifex/bin/install.sh" --only=docker --include-held
          echo "$HOME/.local/bin" >> "$GITHUB_PATH"
          mkdir -p artifacts
      - name: install hadolint, trivy
        run: |
          curl -sSL -o /usr/local/bin/hadolint \
            https://github.com/hadolint/hadolint/releases/latest/download/hadolint-Linux-x86_64
          chmod +x /usr/local/bin/hadolint
          curl -sfL https://raw.githubusercontent.com/aquasecurity/trivy/main/contrib/install.sh \
            | sh -s -- -b /usr/local/bin
      - name: lint
        run: utilifex-docker-compose-lint --fail-on warning \
             --json-report=artifacts/compose-lint.json
      - name: build
        run: docker build -t myorg/api:${{ github.sha }} .
      - name: vuln-scan
        run: utilifex-docker-image-vuln-scan myorg/api:${{ github.sha }} \
             --fail-on critical \
             --json-report=artifacts/vuln-scan.json
      - name: size-audit
        run: utilifex-docker-image-size-auditor \
             --image myorg/api:${{ github.sha }} --top 5 \
             --fail-on never \
             --json-report=artifacts/size-audit.json
      - uses: actions/upload-artifact@v4
        if: always()
        with:
          name: image-reports
          path: artifacts/*.json
```

The `--fail-on never` on size-auditor downgrades it to advisory:
findings are recorded in the JSON, but don't fail the build. Flip to
`suspect` once the team has cleared the existing offenders.

### 3. Weekly registry cleanup (separate workflow)

`.github/workflows/registry-cleanup.yml`:

```yaml
on:
  schedule:
    - cron: "0 6 * * SUN"   # Sundays 06:00 UTC
  workflow_dispatch:

jobs:
  cleanup:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: actions/setup-python@v5
        with: { python-version: "3.12" }
      - name: install utilifex
        run: |
          python -m pip install uv
          git clone https://github.com/avitai/utilifex.git "$RUNNER_TEMP/utilifex"
          git -C "$RUNNER_TEMP/utilifex" checkout <commit>
          "$RUNNER_TEMP/utilifex/bin/install.sh" --only=docker --include-held
          echo "$HOME/.local/bin" >> "$GITHUB_PATH"
      - name: dry-run
        env:
          REGISTRY_AUTH: ${{ secrets.REGISTRY_AUTH }}
        run: utilifex-docker-registry-cleanup \
             --registry https://reg.internal \
             --age 60 --keep '^v\d+\.\d+\.\d+$' --keep-last 5 \
             --json-report=artifacts/registry-dry.json
      - name: review (uploads dry-run plan)
        uses: actions/upload-artifact@v4
        with: { name: registry-dry-run, path: artifacts/registry-dry.json }
```

The plan itself is the `WOULD-DELETE <repo>:<tags> (<digest>)` lines in the job
log; the JSON report holds the counts. After confirming the plan looks
reasonable, add a second job
guarded by `workflow_dispatch:` with `--apply` to actually delete.
**Never** put `--apply` on a `schedule:` trigger without a manual
approval gate: registries do not have an undo button.

After deletes, run the registry's own `garbage-collect` to actually
reclaim disk. For `distribution/distribution`:

```bash
docker exec registry registry garbage-collect /etc/docker/registry/config.yml
```

## Verification

- PR with an invalid Dockerfile → step 1 fails, no build artifact.
- PR with a CRITICAL CVE introduced → vuln-scan fails; the JSON
  reports are still uploaded (`if: always()`) for triage.
- Image layer matches a waste pattern → size-audit succeeds
  (advisory) but the JSON report's `warnings` name the suspect layer.
- Weekly cron → produces a dry-run JSON; no tags actually removed.

## Rollback

- Disable a job in CI: comment out the step.
- Soften severity: `--fail-on high` → `--fail-on critical` → remove
  the step.
- Revert a deletion: re-push the image if you still have it locally or
  in another registry. Once garbage collection has run, the deleted
  blobs are gone: that's why the cleanup dry-runs first.

## Anti-patterns

- **Don't `--fail-on critical` from day one if you have a backlog**:
  the first build will fail and block all merges. `image-vuln-scan.sh`
  has no advisory level, so land the vuln-scan step with
  `continue-on-error: true` first, fix what's surfaced, then remove it.
- **Don't put `utilifex-docker-registry-cleanup --apply` on cron without a manual
  approval gate.** A misconfigured `--keep` regex deletes your release
  tags. Always dry-run, review, then apply.
- **Don't combine vuln-scan with `--ignore-unfixed` and `--fail-on
  critical`**: you'll silently ship known-exploitable CVEs because
  there's no upstream fix yet. Use `--ignore-unfixed` only at higher
  severity thresholds, and document the exception.
