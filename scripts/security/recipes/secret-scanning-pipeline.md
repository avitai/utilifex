# Recipe: gitleaks pre-commit + trufflehog CI pipeline

> **Outcome:** secrets never reach `main`. gitleaks blocks a
> local commit before it is created; CI runs trufflehog with
> verification to catch the long-tail of weird patterns and
> confirm whether each finding is *actually* exploitable.

## Why bother?

The two tools are complementary, not competitive:

- **gitleaks** uses regex patterns. Fast enough for a
  pre-commit hook that the developer doesn't notice the latency.
- **trufflehog** verifies findings: it tries the credential
  against the live API to confirm it's still active. Slower
  (network calls per finding), but it cuts most of the
  false-positive triage burden.

Recommended pattern: gitleaks pre-commit, trufflehog in CI on a
schedule (or on `main` only).

## Prerequisites

- gitleaks installed locally
  (`brew install gitleaks` / `apt install gitleaks` /
  `go install github.com/gitleaks/gitleaks/v8@latest`).
- utilifex installed with `bin/install.sh`, which writes the
  `utilifex-security-secret-scan-pre-commit` launcher into
  `~/.local/bin` (on your `PATH`).
- trufflehog installable in CI (single binary release).
- A pre-commit framework; the steps below use
  [pre-commit](https://pre-commit.com/).

## Steps

### 1. Local pre-commit hook

`.pre-commit-config.yaml`:

```yaml
- repo: local
  hooks:
    - id: gitleaks
      name: gitleaks (block secrets in commits)
      language: system
      entry: utilifex-security-secret-scan-pre-commit
      args: ['--path', '.', '--tool', 'gitleaks']
      pass_filenames: false
```

(Why `--tool gitleaks` explicitly: in `auto` mode the script
falls through to trufflehog if gitleaks is missing, and you
don't want a slow commit hook.)

Install:

```bash
pre-commit install
pre-commit run gitleaks --all-files
```

### 2. CI: trufflehog with verification

The workflow pins its clone to a commit: replace `<commit>` with the full hash of a utilifex commit
you have reviewed.

`.github/workflows/security.yml`:

```yaml
on:
  pull_request:
  push:
    branches: [main]

jobs:
  secrets:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with: { fetch-depth: 0 }
      - name: install trufflehog
        run: |
          curl -sSfL \
            https://raw.githubusercontent.com/trufflesecurity/trufflehog/main/scripts/install.sh \
            | sh -s -- -b /usr/local/bin
      - name: install gitleaks
        run: |
          curl -sL -o gitleaks.tar.gz \
            https://github.com/gitleaks/gitleaks/releases/download/v8.21.0/gitleaks_8.21.0_linux_x64.tar.gz
          tar xzf gitleaks.tar.gz
          sudo install gitleaks /usr/local/bin/
      - name: fetch utilifex
        run: |
          git clone https://github.com/avitai/utilifex.git "$RUNNER_TEMP/utilifex"
          git -C "$RUNNER_TEMP/utilifex" checkout <commit>
      - name: gitleaks (fast pass)
        run: |
          "$RUNNER_TEMP/utilifex/scripts/security/secret-scan-pre-commit.sh" \
              --path . --tool gitleaks \
              --json-report=gitleaks.json
      - name: trufflehog (verified)
        run: |
          "$RUNNER_TEMP/utilifex/scripts/security/secret-scan-pre-commit.sh" \
              --path . --tool trufflehog --verified-only \
              --json-report=trufflehog.json
      - uses: actions/upload-artifact@v4
        if: always()
        with:
          name: secret-scan
          path: '*.json'
```

(A shell script runs straight from a clone, so CI needs no
install step.)

The two passes serve different purposes:

- **gitleaks** is the fast first pass. PR fails fast.
- **trufflehog --verified-only** keeps only results trufflehog
  reports as verified or unknown (`--results=verified,unknown`). A
  verified result means the credential worked against the
  provider when it was scanned: that's the line item that needs
  immediate rotation.

The JSON reports carry the finding count (`counts.findings`) and
one `errors` line per finding: the rule or detector, the file and
the line, never the secret (gitleaks runs with `--redact=100`). A
scan that stops early (both tools exit 1 on an error, even after
writing findings) exits 2, with the findings found so far in
`counts.partial_findings`; so does a scanner that did not run at all
(not found, not executable, killed by a signal) and a gitleaks run
that left no report or an empty one. The wrapper scans the files under
`--path` (`gitleaks dir`, `trufflehog filesystem`), not git
history: see step 5 for history.

### 3. What to do when a finding is real

**Treat any verified finding as a security incident.**

1. Rotate the credential immediately (don't wait for the PR
   author).
2. Audit the credential's usage logs (CloudTrail / GitHub audit
   log / equivalent) for unauthorized use.
3. Force-push a history rewrite IF the secret hasn't been
   pushed yet; once on `main`, assume it's exposed forever and
   rotate is the only fix.
4. Open a postmortem.

A finding from gitleaks that *trufflehog* couldn't verify is
still worth investigating: the credential may be live but
non-rotatable (an SSH key, a private cert), or the verifier may
not support that credential type. **Treat unverified ≠ false
positive.**

### 4. False-positive management

When a "secret" is genuinely a fixture or test value:

```toml
# .gitleaks.toml: ignore specific paths
[allowlist]
paths = [
  '''testdata/.*''',
  '''tests/fixtures/.*''',
]
# Or specific commits if a key is already burnt and rotated:
commits = [
  "deadbeefcafef00d...",
]
```

Pass via `--gitleaks-config .gitleaks.toml`.

When running trufflehog directly, its `--exclude-paths` option
takes a file of path patterns to skip; the wrapper has no option
for it.
**Do not** broaden the allow-list to silence the finding:
audit one-by-one.

### 5. Schedule full-history sweeps

Pre-commit catches new commits; trufflehog should periodically
sweep the *full history* in case a secret was committed before
the hook was installed:

```yaml
- name: trufflehog full-history
  run: |
    trufflehog git --json --no-update file://. \
        --since-commit=$(git rev-list --max-parents=0 HEAD) \
        > history.json
```

Run this monthly; alert on verified findings.

## Verification

- Pre-commit hook fires: `git commit` with a synthetic
  `AKIA...`-style fake fails before the commit is created.
- CI fires: a PR adding the same token red-bars the secret-scan
  job.
- A real (test/sandboxed) AWS key gets `verified: true` from
  trufflehog and triggers an alert.

## Rollback

Removing the hook:

```bash
pre-commit uninstall
```

Or remove the `secrets:` job from CI. The script changes
nothing in the scanned tree.

## Anti-patterns

- **`--tool auto` in pre-commit.** If gitleaks is missing,
  the script falls back to trufflehog, which is much slower.
  Pre-commit must be fast; pin the tool explicitly.
- **Trusting `--verified-only` for everything.** trufflehog can verify
  AWS, GitHub, Slack tokens, but not your custom internal API
  secrets. A non-verified finding still needs human review.
- **Adding the secret to `.gitleaks.toml` allowlist instead of
  rotating.** That's hiding the alert; the secret is still
  burned.
- **`git commit --no-verify`** to bypass the hook. The hook is
  the gate; if it's wrong, fix the hook (or the false-positive
  rule), don't bypass it.
- **One-time scan instead of recurring.** New patterns drop;
  rotate to a monthly full-history scan to catch them on the
  current ruleset.
