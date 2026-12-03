# Recipe: wire `deploy-preflight.sh` (held) into a real deploy gate

**Uses held scripts.** This recipe uses `deploy-preflight.sh` (held), which is held because `cmd NAME` passes for a file on PATH that is not executable.
`bin/install.sh` installs a held script only when given `--include-held`.

> **Outcome:** every deploy aborts at a known good state if the
> target host is missing capacity, missing dependencies, or in a
> half-broken state. The preflight is quick, reusable across staging
> and prod, and codified in your repository so the "checks that
> should have run last time" don't get re-forgotten.

## Why bother?

Many deploy outages aren't caused by bad code. They're caused by:

- Disk full, build cache crashed mid-write, the host went read-only.
- A service the app needs on the same host (Postgres, Redis) is not
  listening.
- The previous deploy left half-cleared `node_modules` / `__pycache__`
  blocking the new install.
- A dependency *assumed* to be installed got purged in a base-image
  rebuild.

Codifying these checks in a `preflight.spec` makes them part of the
deploy contract. If the spec passes, the deploy is *expected* to
succeed; if it fails, you get one `FAIL` line per failed check
before you've changed anything.

## Prerequisites

- A target host you can SSH into (or run on directly via CI), with
  utilifex cloned and installed there (`bin/install.sh --include-held`).
- A repository where you can commit `deploy/preflight.spec`.

## Steps

### 1. Author the spec

Start with the smallest set of checks that would have caught your
most recent outage. Build up incrementally; don't try to write the
"perfect spec" up front.

```text
# deploy/preflight.spec
# Capacity
disk    /var/lib/myapp        2048
disk    /tmp                  500
mem                            1024

# Required tooling on the target host
cmd     docker
cmd     systemctl
cmd     curl

# Required directories
dir     /var/lib/myapp        writable
dir     /var/log/myapp        writable

# Local services that must be listening (postgres, redis)
port    open                  5432
port    open                  6379
# postfix should NOT be listening here
port    closed                25
```

Comment lines and blank lines are fine, but a comment must sit on its
own line: the parser takes everything after the second field as the
value, so a trailing `# ...` breaks the check. Each check is one line;
the script reads top-to-bottom and reports each independently. A
`port` check looks for a TCP listener on this host (`ss -ltn`, or
`netstat -ltn`); it does not test a connection to another host.

### 2. Run it locally

```bash
# deploy-preflight.sh is held, not yet released (its --help says why)
utilifex-automation-deploy-preflight \
    --spec deploy/preflight.spec \
    --json-report=/tmp/preflight.json
```

Sample output:

```text
PASS disk: /var/lib/myapp has 18234MB free (>= 2048MB required)
PASS disk: /tmp has 1023MB free (>= 500MB required)
PASS mem: 14082MB free (>= 1024MB required)
PASS cmd: 'docker' is on $PATH
FAIL cmd: 'systemctl' not found on $PATH
PASS cmd: 'curl' is on $PATH
PASS dir: '/var/lib/myapp' is writable
FAIL dir: '/var/log/myapp' does not exist or is not a directory
PASS port: 5432/tcp is listening as required
FAIL port: 6379/tcp expected listening, but is closed
PASS port: 25/tcp is closed as required
summary: 8 passed, 3 failed
```

### 3. Wire it into the deploy script

Whatever runs your deploy (Makefile, `just`, a shell script in CI),
make the preflight the first step. A deploy script often runs in a
non-interactive shell (over `ssh`, or under CI) whose `PATH` may not
include `~/.local/bin`, so the scripts below name the launcher by its
full path:

```bash
#!/usr/bin/env bash
# deploy-preflight.sh is held, not yet released (its --help says why)
set -Eeuo pipefail

# 1. Preflight: abort if not green.
"$HOME/.local/bin/utilifex-automation-deploy-preflight" --spec deploy/preflight.spec
# 2. Pull the new image.
docker pull "$IMAGE_TAG"
# 3. Apply.
systemctl restart myapp.service
```

`set -e` makes the deploy abort on the first non-zero exit. The
preflight returns 1 on any failure, so you're guaranteed not to
proceed.

### 4. Run on the target host, not the runner

If you deploy via `ssh prod-01 'bash -s' < deploy.sh`, run the
preflight on the **target host**, not the CI runner. The script loads
the shared `lib/bash/` files from its clone, so a lone copy of
`deploy-preflight.sh` (held) does not run: install utilifex on the target
host (`bin/install.sh --include-held --only=automation`) and copy only the spec:

```yaml
# deploy-preflight.sh is held, not yet released (its --help says why)
# .github/workflows/deploy.yml
- name: deploy
  run: |
    scp deploy/preflight.spec deploy@${{ secrets.HOST }}:/tmp/
    ssh deploy@${{ secrets.HOST }} \
        '~/.local/bin/utilifex-automation-deploy-preflight --spec /tmp/preflight.spec'
    ssh deploy@${{ secrets.HOST }} \
        'cd /opt/myapp && ./deploy.sh "${{ github.sha }}"'
```

The CI runner's free disk and your prod host's free disk are
different numbers: the only one that matters is the latter.

### 5. Add per-environment specs

Different environments have different fitness criteria:

```text
deploy/
├── preflight.staging.spec     # 1 GB disk, 256 MB RAM
├── preflight.prod.spec        # 8 GB disk, 4 GB RAM, redis required
└── preflight.canary.spec      # prod-like minus the load-balancer port check
```

Pass the right spec from the deploy script:

```bash
# deploy-preflight.sh is held, not yet released (its --help says why)
"$HOME/.local/bin/utilifex-automation-deploy-preflight" --spec "deploy/preflight.${ENV}.spec"
```

### 6. Track failure trends

Pipe the JSON report into your observability stack:

```bash
# deploy-preflight.sh is held, not yet released (its --help says why)
"$HOME/.local/bin/utilifex-automation-deploy-preflight" \
    --spec deploy/preflight.prod.spec \
    --json-report=/tmp/preflight.json
curl -X POST -H 'Content-Type: application/json' \
     --data @/tmp/preflight.json \
     https://internal.observe/preflight
```

A weekly view of `failed > 0` events tells you which checks are
chronically yellow (memory pressure trending up; disk filling) and
need an SRE conversation.

## Verification

- A clean target host: preflight returns 0, deploy proceeds.
- A target with low disk: preflight returns 1, the deploy aborts
  before the `docker pull` runs.
- The JSON report contains `counts.passed`, `counts.failed`, and
  per-failure messages in `errors[]`.

## Rollback

Preflight has no side effects (only reads). Disable by removing the
preflight invocation from the deploy script. No cleanup needed.

## Anti-patterns

- **Spec lives in `~/scripts/` instead of the repo.** The whole
  point is reproducibility: version-control the spec next to the
  code it gates.
- **Spec checks the runner, not the target.** The runner has 32
  GB; prod has 4. Always run preflight on the host that will be
  receiving the deploy.
- **Preflight catches a regression and you skip it.**
  If a deploy is too urgent for preflight, it's *exactly* the deploy
  most likely to fail. Either fix the spec (it's wrong) or fix the
  host (it's broken).
- **Spec grows to 200 lines of checks.** Keep it tight; check the
  things that have actually broken before. Long specs become
  copy-paste templates that nobody updates.
