# Recipe: migrate from Docker Engine to Podman without breaking the build

**Uses held scripts.** This recipe uses `compose-lint.sh` (held), which is held because files are found by a few fixed names, so others such as `Dockerfile.prod` and `docker-compose.override.yml` are not checked.
This recipe uses `image-size-auditor.py` (held), which is held because common forms of the package commands it seeks, such as `npm ci`, are missed.
`bin/install.sh` installs a held script only when given `--include-held`.

> **Outcome:** your build/CI host stops running a root-owned Docker
> daemon and starts running rootless containers via Podman. The
> existing `docker build`/`docker run` muscle memory continues to
> work because Podman accepts the same commands and a `docker`
> symlink points at it.

## Why bother?

The Docker Engine daemon runs as root. Anything that gets a hold of
`/var/run/docker.sock` is effectively root on the host (it can mount
`/` into a container). On a single-user laptop this is acceptable; on a
shared CI runner or a multi-tenant build server, it's a giant
blast-radius problem.

Podman addresses this by:

- **Daemonless**: containers are just child processes of the user's
  shell session. No persistent root daemon.
- **Rootless by default**: each user gets their own UID-namespaced
  storage at `~/.local/share/containers/`.
- **Drop-in CLI**: `podman build`, `podman run`, `podman ps` accept
  the same flags you already know.

## Prerequisites

- Linux with kernel ≥ 4.18.
- `newuidmap`/`newgidmap` (`apt install uidmap` on Debian; usually
  already installed via `shadow` on Fedora / RHEL).
- `slirp4netns` for network namespaces in rootless mode (`apt
  install slirp4netns`).

## Steps

### 1. Install Podman

```bash
# Debian/Ubuntu
sudo apt-get install -y podman uidmap slirp4netns
# Fedora/RHEL
sudo dnf install -y podman
# Alpine
sudo apk add podman
# macOS (uses a tiny Linux VM under the hood)
brew install podman
podman machine init && podman machine start
```

### 2. Set up a `docker` shim

Podman ships a `docker` CLI emulator. Symlink or alias:

```bash
sudo ln -sf "$(command -v podman)" /usr/local/bin/docker
# or, in your shell rc:
alias docker='podman'
```

Scripts see only the symlink: a shell alias does not apply to them.
Check that the four `utilifex` docker scripts still start
(`--dry-run` executes nothing; drop it for a real run):

```bash
# compose-lint.sh is held, not yet released (its --help says why)
# image-size-auditor.py is held, not yet released (its --help says why)
utilifex-docker-compose-lint --help
utilifex-docker-image-vuln-scan nginx:1.25 --scanner trivy --dry-run
# image-size-auditor reads `docker history`, which the symlink sends to podman:
utilifex-docker-image-size-auditor --image nginx:1.25 --dry-run
# registry-cleanup only talks HTTP to the registry:
utilifex-docker-registry-cleanup --registry https://reg.internal --dry-run
```

### 3. Migrate volumes (if any)

Existing Docker named volumes live under `/var/lib/docker/volumes/`.
Podman puts them under `~/.local/share/containers/storage/volumes/`
(rootless) or `/var/lib/containers/storage/volumes/` (root). Migrate
with `tar`:

```bash
docker volume ls --format '{{.Name}}' | while read -r v; do
    docker run --rm -v "$v":/data -v /tmp:/backup busybox \
        tar cf /backup/"$v".tar -C /data .
done

# After podman is in place:
for tar in /tmp/*.tar; do
    name="$(basename "$tar" .tar)"
    podman volume create "$name"
    podman run --rm -v "$name":/data -v /tmp:/backup busybox \
        tar xf /backup/"$name".tar -C /data
done
```

### 4. Rewrite systemd units

Docker units typically reference `/var/run/docker.sock`. Podman
generates user-scoped units via:

```bash
podman generate systemd --new --name myservice > ~/.config/systemd/user/myservice.service
systemctl --user enable --now myservice.service
loginctl enable-linger "$USER"   # so the unit survives logout
```

The `--new` flag emits idempotent units that re-create the container
at start; `--files --name` emits side-by-side files instead. Newer
Podman releases deprecate `podman generate systemd` in favour of
Quadlet `.container` files.

### 5. Compose

`podman compose` (a wrapper that runs an external compose provider,
`docker-compose` or `podman-compose`) is best-effort. For nontrivial compose files, prefer:

- **`podman-compose`** (the upstream Python implementation).
- **`docker-compose`** with `DOCKER_HOST=unix:///run/user/$UID/podman/podman.sock`.

Verify with `utilifex-docker-compose-lint --skip-dockerfile` (held) to
validate the compose file under whichever backend you choose.

### 6. CI runners

GitHub Actions: the `ubuntu-latest` runner image ships Podman (its
published software list names the version), so replace
`docker build` with `podman build` in the workflow. On a runner
image without Podman, install it in an earlier step.

```yaml
- run: podman build -t myorg/api:${{ github.sha }} .
- run: podman push --creds=user:${{ secrets.REG_PASS }} \
       myorg/api:${{ github.sha }} reg.internal/api:latest
```

## Verification

```bash
# compose-lint.sh is held, not yet released (its --help says why)
# image-size-auditor.py is held, not yet released (its --help says why)
# Confirm rootless mode:
podman info | grep -E 'runRoot|rootless'
# runRoot: /run/user/1000/containers
# rootless: true

# Confirm no docker daemon running:
systemctl status docker.service     # inactive (or removed)
ss -tlnp | grep 2375                # nothing listening

# Confirm the four utilifex scripts:
utilifex-docker-compose-lint --path .
utilifex-docker-image-vuln-scan some/image:tag --dry-run
utilifex-docker-image-size-auditor --image some/image:tag --dry-run
utilifex-docker-registry-cleanup --registry https://reg.internal --dry-run
```

## Rollback

Podman and Docker can co-exist. Keep both installed during the
migration; revert the `docker → podman` symlink and restart
`docker.service` to fall back. Volumes migrated via `tar` are still
in `/var/lib/docker/volumes/` because they were copied (not moved).

## Anti-patterns

- **Running Podman as root for "compatibility".** Defeats the entire
  point. Use rootless unless a specific workload needs CAP_NET_ADMIN
  or similar; in that case, scope the capability with
  `--cap-add` rather than running everything as root.
- **Mixing rootless and rootful storage.** Containers built rootful
  aren't visible from a rootless `podman ps`. Pick one mode per host.
- **Forgetting `loginctl enable-linger`.** User systemd units default
  to stopping at logout. Without linger, your "always-on" service
  isn't.
- **Hard-coding `/var/run/docker.sock` in compose files.** Use
  `DOCKER_HOST` so the same compose file works against either
  backend.
