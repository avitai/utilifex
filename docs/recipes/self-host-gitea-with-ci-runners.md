# Self-host Gitea + Actions-compatible CI runners on one host

**Uses held scripts.** This recipe uses `compose-lint.sh` (held), which is held because files are found by a few fixed names, so others such as `Dockerfile.prod` and `docker-compose.override.yml` are not checked.
This recipe uses `config-validator.sh` (held), which is held because duplicate keys in a mapping reached only through a YAML merge pass, and a symlinked file is skipped without a word.
This recipe uses `signed-commit-verifier.sh` (held), which is held because `--since` stops at the first older commit, so a commit behind a backdated one is not checked.
This recipe uses `deploy-preflight.sh` (held), which is held because `cmd NAME` passes for a file on PATH that is not executable.
`bin/install.sh` installs a held script only when given `--include-held`.

> **Outcome:** a single VM running Gitea (Git host + PR / issue
> tracker) and 2-4 Actions-compatible runners, with secret
> scanning, signed-commit verification, image-vuln-scan, deploy
> preflight, and weekly restore drills all wired in. Total footprint
> ~3 GB RAM at idle.
>
> **Time:** 90 minutes for the first time.

This recipe pulls scripts from
[`git/`](https://github.com/avitai/utilifex/tree/main/scripts/git),
[`docker/`](https://github.com/avitai/utilifex/tree/main/scripts/docker),
[`monitoring/`](https://github.com/avitai/utilifex/tree/main/scripts/monitoring),
[`security/`](https://github.com/avitai/utilifex/tree/main/scripts/security),
[`text-processing/`](https://github.com/avitai/utilifex/tree/main/scripts/text-processing),
[`automation/`](https://github.com/avitai/utilifex/tree/main/scripts/automation),
[`backup/`](https://github.com/avitai/utilifex/tree/main/scripts/backup),
and [`system/`](https://github.com/avitai/utilifex/tree/main/scripts/system).
Commands named `utilifex-<category>-<name>` are the launchers that
utilifex's `bin/install.sh --include-held` writes into `~/.local/bin`; `scripts/...`
paths run from the root of a utilifex clone.

## Why Gitea (not GitLab, not GitHub)

[Gitea](https://gitea.com/) hits the right sweet spot for a
small team that wants to control the substrate:

- One ~50 MB Go binary; ~250 MB image. Runs on cheap VMs.
- Sub-100 ms page loads at any scale that fits on one host.
- **Gitea Actions** ships with the binary as of 1.19;
  workflow YAML is GitHub-Actions-compatible (most actions
  work unchanged).
- Self-hostable runner: `act_runner` (the upstream binary) or
  `actions-runner-controller` for k8s.

**When NOT to pick Gitea**: if you need GitHub-grade
SAML/SCIM/audit features or expect >50 active developers, look at
GitLab or pay for GitHub.

## Prerequisites

- A 4 GB / 50 GB Linux VM, hardened per
  [`docs/recipes/harden-debian-vm.md`](harden-debian-vm.md).
- Docker / Podman + Compose.
- Public DNS + the
  [cert-renewal-runbook](https://github.com/avitai/utilifex/blob/main/scripts/security/recipes/cert-renewal-runbook.md)
  for TLS (or run behind a reverse proxy that handles certs).
- A reverse proxy in front (Caddy is easiest).

## Steps

### 1. Drop the compose file

`/srv/gitea/docker-compose.yml`:

```yaml
services:
  gitea:
    image: gitea/gitea:latest-rootless
    restart: unless-stopped
    environment:
      - USER_UID=1000
      - USER_GID=1000
      - GITEA__database__DB_TYPE=postgres
      - GITEA__database__HOST=db:5432
      - GITEA__database__NAME=gitea
      - GITEA__database__USER=gitea
      - GITEA__database__PASSWD__FILE=/run/secrets/db_password
      - GITEA__server__DOMAIN=gitea.example.com
      - GITEA__server__ROOT_URL=https://gitea.example.com
      - GITEA__server__SSH_DOMAIN=gitea.example.com
      - GITEA__service__DISABLE_REGISTRATION=true
    volumes:
      - gitea-data:/var/lib/gitea
      - ./gitea-config:/etc/gitea
    ports: ["127.0.0.1:3000:3000", "2222:2222"]
    secrets: [db_password]
    depends_on: [db]
    mem_limit: 1g

  db:
    image: postgres:16
    restart: unless-stopped
    environment:
      - POSTGRES_USER=gitea
      - POSTGRES_PASSWORD_FILE=/run/secrets/db_password
      - POSTGRES_DB=gitea
    volumes:
      - db-data:/var/lib/postgresql/data
    secrets: [db_password]
    mem_limit: 512m

  runner-1:
    image: gitea/act_runner:latest
    restart: unless-stopped
    environment:
      - GITEA_INSTANCE_URL=http://gitea:3000
      - GITEA_RUNNER_REGISTRATION_TOKEN_FILE=/run/secrets/runner_token
      - GITEA_RUNNER_NAME=runner-1
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      - runner-1-data:/data
    secrets: [runner_token]
    depends_on: [gitea]
    mem_limit: 1g

  runner-2:
    image: gitea/act_runner:latest
    restart: unless-stopped
    environment:
      - GITEA_INSTANCE_URL=http://gitea:3000
      - GITEA_RUNNER_REGISTRATION_TOKEN_FILE=/run/secrets/runner_token
      - GITEA_RUNNER_NAME=runner-2
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      - runner-2-data:/data
    secrets: [runner_token]
    depends_on: [gitea]
    mem_limit: 1g

secrets:
  db_password:
    file: ./db_password
  runner_token:
    file: ./runner_token

volumes:
  gitea-data: {}
  db-data: {}
  runner-1-data: {}
  runner-2-data: {}
```

### 2. Lint the compose file before standing it up

```bash
# compose-lint.sh is held, not yet released (its --help says why)
scripts/docker/compose-lint.sh \
    --path /srv/gitea \
    --json-report=/tmp/compose-lint.json
```

It runs `docker compose config -q` on every compose file under
`--path` (and hadolint on any Dockerfile), so YAML errors and
references to undefined volumes or secrets fail here instead of
at `docker compose up`.

### 3. Vuln-scan the images

```bash
for img in gitea/gitea:latest-rootless postgres:16 gitea/act_runner:latest; do
  scripts/docker/image-vuln-scan.sh "$img" \
      --fail-on critical \
      --json-report="/tmp/vuln-${img##*/}.json"
done
```

If any returns CRITICAL findings, pin to the prior minor /
verify the issue against the project's security advisories
before pulling.

### 4. Stand up Gitea (without runners yet)

```bash
cd /srv/gitea
echo "$(openssl rand -hex 32)" > db_password   && chmod 600 db_password
touch runner_token; chmod 600 runner_token
docker compose up -d gitea db
```

Wait ~30s; visit `https://gitea.example.com` (your reverse-proxy
should be in front of `127.0.0.1:3000`). On first start Gitea
shows its installation page; create the administrator account
there. Public sign-up stays off because the compose file sets
`GITEA__service__DISABLE_REGISTRATION=true`.

### 5. Register a runner

In the Gitea UI: **Site Administration → Actions → Runners → Create new Runner**.
Copy the registration token into `runner_token`:

```bash
echo "REGISTRATION_TOKEN_HERE" > /srv/gitea/runner_token
docker compose up -d runner-1 runner-2
docker compose logs runner-1 | grep "registered"
```

Two runners on one host gives you concurrency for parallel jobs
without spinning up a second machine.

### 6. Wire pre-commit hooks for every repo

Author a `.pre-commit-config.yaml` template in your "starter
repo". The hooks call the installed launchers, so every developer
machine needs utilifex installed (`bin/install.sh --include-held`) with
`~/.local/bin` on its `PATH`:

```yaml
# config-validator.sh is held, not yet released (its --help says why)
# Land this in every new repo's pre-commit config.
repos:
  - repo: local
    hooks:
      - id: secret-scan
        name: gitleaks
        language: system
        entry: utilifex-security-secret-scan-pre-commit
        args: ['--path', '.', '--tool', 'gitleaks']
        pass_filenames: false

  - repo: local
    hooks:
      - id: config-validator
        name: validate JSON / YAML / TOML / XML
        language: system
        entry: utilifex-text-processing-config-validator
        args: ['--path', '.']
        pass_filenames: false
        files: '\.(json|ya?ml|toml|xml)$'
```

The first hook (recipe:
[`security/recipes/secret-scanning-pipeline.md`](https://github.com/avitai/utilifex/blob/main/scripts/security/recipes/secret-scanning-pipeline.md))
catches secrets at commit time. The second
([`text-processing/recipes/pre-commit-config-lint.md`](https://github.com/avitai/utilifex/blob/main/scripts/text-processing/recipes/pre-commit-config-lint.md))
catches broken config files.

### 7. Wire signed-commit verification on protected branches

For repos that need supply-chain protection, run
`signed-commit-verifier.sh` (held) as a CI check on every pull request into
`main`. The job pins the clone to a commit: replace `<commit>` with the full hash of a utilifex commit
you have reviewed.

`.gitea/workflows/signed-commits.yml`:

```yaml
# signed-commit-verifier.sh is held, not yet released (its --help says why)
on:
  pull_request:
    branches: [main]

jobs:
  verify-signatures:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
          ref: ${{ github.event.pull_request.head.sha }}
      - name: fetch utilifex
        run: |
          git clone https://github.com/avitai/utilifex /tmp/utilifex
          git -C /tmp/utilifex checkout <commit>
      - name: verify signed commits
        run: |
          git fetch origin +refs/heads/main:refs/remotes/origin/main
          /tmp/utilifex/scripts/git/signed-commit-verifier.sh \
              --range origin/main..HEAD
```

The checkout puts the pull request's own head commit at `HEAD`, so
`origin/main..HEAD` is exactly the commits the pull request adds. By
default the verifier fails on unsigned commits and on signatures from
unknown signers; `--allow-untrusted` and `--tolerate-unsigned` relax
those two rules. What the runner can check depends on the kind of
signature:

- **GPG:** a signature whose public key the runner has not imported
  is git's `E` (cannot be checked). The verifier reports such a commit
  as one whose signature it could not check and exits 2, even with
  `--allow-untrusted`: the run could not do its job, which is not the
  same as finding a bad signature (exit 1). Import the team's public
  keys (`gpg --import`) in an earlier step.
- **SSH:** git checks it only against the allowed-signers file named
  by `gpg.ssh.allowedSignersFile`. Without that setting git reports
  `N`, so the commit counts as unsigned; with it set but the signer's
  key absent from the file, git reports `U`, untrusted. Set it in an
  earlier step to an allowed-signers file kept in the repository.

Block merging via Gitea's branch protection rules until the
workflow is green.

### 8. Wire CI image scanning

For repos that publish container images, the
[`docker/recipes/ci-image-pipeline.md`](https://github.com/avitai/utilifex/blob/main/scripts/docker/recipes/ci-image-pipeline.md)
runbook applies here too: Gitea Actions reads the same workflow
syntax, so its `image-vuln-scan.sh` step runs on these runners.

### 9. Deploy preflight via the runner

For repos that deploy from CI, the deploy job's first step should
be the preflight (recipe:
[`automation/recipes/zero-downtime-deploy.md`](https://github.com/avitai/utilifex/blob/main/scripts/automation/recipes/zero-downtime-deploy.md)):

```yaml
# deploy-preflight.sh is held, not yet released (its --help says why)
- name: deploy preflight
  run: |
    ssh deploy@"$DEPLOY_HOST" \
        '/home/deploy/.local/bin/utilifex-automation-deploy-preflight --spec /etc/deploy/preflight.spec'
```

The preflight checks the machine it runs on (free disk, RAM,
commands, writable directories, local ports), so run it on the
deploy target, here over `ssh` with utilifex installed for the
`deploy` user, not inside the runner container.

### 10. Silence-during-deploy

Follow the
[on-call silence runbook](https://github.com/avitai/utilifex/blob/main/scripts/monitoring/recipes/on-call-silence-runbook.md):
wire `utilifex-monitoring-alertmanager-silence add ... --apply`
into the deploy job, with an EXIT trap to expire it.

### 11. Resource ceilings via cgroups

After two weeks of real traffic, sample each service's cgroup
to set right-sized limits (recipe:
[`system/recipes/cgroup-resource-isolation.md`](https://github.com/avitai/utilifex/blob/main/scripts/system/recipes/cgroup-resource-isolation.md)).
With Docker's systemd cgroup driver on a cgroup v2 host, each
container's cgroup is `system.slice/docker-<container-id>.scope`:

```bash
for svc in gitea db runner-1 runner-2; do
  cid=$(docker inspect -f '{{.Id}}' \
      "$(docker compose -f /srv/gitea/docker-compose.yml ps -q "$svc")")
  scripts/system/cgroup-snapshot.sh \
      --cgroup "system.slice/docker-${cid}.scope" \
      --duration 600 --interval 5 \
      --json-report="/tmp/cg-${svc}.json"
done
```

Use the report's `counts.mem_max_bytes` + ~30% headroom as the
new `mem_limit:` in the compose file.

### 12. Backups

Per
[`backup/recipes/db-aware.md`](https://github.com/avitai/utilifex/blob/main/scripts/backup/recipes/db-aware.md):

- Daily `pg_dump` of the Gitea database (push to off-site
  storage).
- Daily restic snapshot of the `gitea-data` volume and of the
  directory the dump lands in. The volumes are Docker named
  volumes, not directories under `/srv/gitea`;
  `docker volume inspect -f '{{.Mountpoint}}' gitea_gitea-data`
  prints where one lives. Leave the live `db-data` volume out:
  the dump is the consistent copy.

Wire a weekly `utilifex-backup-restore-drill` run against the
restic repo. The moment you stop verifying, this stops being a
backup.

## Verification

- Push a commit, observe a workflow run on a runner.
- A test commit containing an `AKIA…`-shaped fake AWS access
  key triggers the pre-commit hook locally. `--no-verify` skips
  the hook, so add the same scan as a CI job if you need a
  server-side check.
- `docker compose ps` shows all four services up (Gitea, db,
  2× runner).
- If you enable Gitea's metrics endpoint (it is off by default;
  set `GITEA__metrics__ENABLED=true`),
  `https://gitea.example.com/metrics` returns Prometheus-format
  text.
- A pull request into `main` with an unsigned commit fails the
  workflow (per step 7), and branch protection blocks its merge.

## Rollback

`docker compose down` stops everything. Volumes survive, the
data is intact. To wipe-and-restart, `docker compose down -v`
(only after you've verified backups).

For step 7's branch protection: Gitea UI → repo settings →
revert. The workflow itself stays in `.gitea/workflows/`.

## Anti-patterns

- **One runner per host.** Single-runner = serial CI = slow.
  Two minimum; four if the host has the cores.
- **Runners with `--privileged`** for "convenience". Anything that
  builds Docker images can use Podman or `docker:dind` instead;
  privileged containers are a sandbox hole the size of a barn.
- **Public registration on Gitea.** Step 4's
  `DISABLE_REGISTRATION` is mandatory; otherwise spammers find
  you within hours.
- **Forgetting the SSH port.** The rootless image runs Gitea's
  SSH server on port 2222 inside the container; publishing it on
  host port 22 conflicts with the host's sshd. Use a non-22 host
  port (2222 here) and tell `git` via `~/.ssh/config`:

  ```text
  Host gitea.example.com
      Port 2222
  ```

- **Skipping step 12.** A self-hosted Git server's PR comments,
  issues, and CI history are gone if the host dies. Backups +
  weekly restore drills are mandatory.

## See also

- [`git/recipes/team-workflow.md`](https://github.com/avitai/utilifex/blob/main/scripts/git/recipes/team-workflow.md)
- [`docker/recipes/ci-image-pipeline.md`](https://github.com/avitai/utilifex/blob/main/scripts/docker/recipes/ci-image-pipeline.md)
- [`security/recipes/secret-scanning-pipeline.md`](https://github.com/avitai/utilifex/blob/main/scripts/security/recipes/secret-scanning-pipeline.md)
- [`monitoring/recipes/on-call-silence-runbook.md`](https://github.com/avitai/utilifex/blob/main/scripts/monitoring/recipes/on-call-silence-runbook.md)
- [`automation/recipes/zero-downtime-deploy.md`](https://github.com/avitai/utilifex/blob/main/scripts/automation/recipes/zero-downtime-deploy.md)
- [`docs/recipes/single-host-observability-stack.md`](single-host-observability-stack.md)
- [Gitea Docs: Self-hosted Actions](https://docs.gitea.com/usage/actions/overview)
- [act_runner installation guide](https://docs.gitea.com/usage/actions/act-runner)
