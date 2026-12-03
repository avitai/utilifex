# `docker`: third-party tools decision matrix

> The four scripts in this category complement, not replace, the
> modern container ecosystem. This matrix is for choosing which
> external tools to install alongside them.

## Quick verdict

- **Install [`hadolint`](https://github.com/hadolint/hadolint) first.**
  It's a static linter for Dockerfiles, ships as a single binary, and
  catches the bugs you'd otherwise discover only at runtime
  (un-pinned base images, `apt-get install` without `--no-install-recommends`,
  inefficient COPY ordering).
- **Install [`trivy`](https://aquasecurity.github.io/trivy/) over
  `grype` if you only pick one.** Trivy covers OS packages,
  application dependencies, IaC, and SBOMs in one binary, and has
  integrations for GitHub Actions, GitLab CI and Kubernetes.
  `image-vuln-scan.sh` uses trivy when both are installed; grype is
  the fallback.
- **Switch to [Podman](https://podman.io/) on multi-tenant servers.**
  Rootless by design, daemonless, drop-in `docker` CLI replacement.
  The migration cost is low; the security upside is large. **Recipe**:
  [`rootless-migration.md`](recipes/rootless-migration.md).
- **Install [`dive`](https://github.com/wagoodman/dive)** when you're
  about to dig into a fat image and want an interactive layer viewer.
  `image-size-auditor.py` (held) is faster for CI, but `dive` is the right
  tool for human investigation.
- **Install [`syft`](https://github.com/anchore/syft)** if you ship
  software that needs SBOMs (NTIA-compliant, FedRAMP, EU CRA). It's
  the standard producer for SPDX/CycloneDX. Pair with `grype` for
  scan-with-context-aware-SBOM workflows.
- **Install [`k9s`](https://k9scli.io/)** the moment you have more
  than ~5 pods to manage. It's a Kubernetes TUI; pretend `kubectl`
  doesn't exist after you've used it for an hour.
- **Try [`nerdctl`](https://github.com/containerd/nerdctl)** if you're
  on containerd directly (no Docker Engine). It's `docker`-CLI-compatible
  and gives you BuildKit + lazy pulling without the Docker daemon.
- **`Buildah`** when you're building images in a CI runner that can't
  run a privileged daemon and you need scriptable image construction
  outside Dockerfile semantics. Otherwise stick with `docker build`
  or `podman build`.

## Comparison

| Tool | Replaces | Strengths | Weaknesses |
|---|---|---|---|
| **`hadolint`** | manual Dockerfile review | Single Haskell binary; editor integrations | Style-heavy by default; needs `.hadolint.yaml` to tune |
| **`trivy`** | none (greenfield in most stacks) | OS + app + IaC + SBOM in one binary; aqua-maintained DB; Kubernetes operator | Downloads its vulnerability DB on first run |
| **`grype`** | partial overlap with trivy | Lightweight; pairs with syft for SBOM-aware scans | Smaller DB than trivy; OS-package-focused |
| **`Podman`** | docker daemon for many use cases | Rootless; daemonless; pod primitive; systemd-friendly | Slightly different CLI corners (e.g., `podman compose` is best-effort) |
| **`Buildah`** | `docker build` in CI | Daemonless; scriptable beyond Dockerfile; multi-arch friendly | Not a daily driver: most users want `podman build` |
| **`dive`** | `docker history` + manual layer inspection | Interactive TUI; per-layer file diff; "wasted bytes" report | Local-only; not CI-friendly (use `image-size-auditor.py` (held) instead) |
| **`syft`** | hand-rolled SBOM generation | SPDX, CycloneDX, GitHub-format; reads images, dirs, archives, k8s manifests | SBOMs are only as useful as the consumer; adoption still uneven |
| **`nerdctl`** | `docker` CLI on containerd hosts | BuildKit + lazy pulling; rootless; same flags as docker | containerd-only; doesn't replace the toolchain on Docker hosts |
| **`k9s`** | most uses of `kubectl` | TUI for pods/deployments/logs; pluggable | k8s-only; doesn't help with raw docker |

## When does a toolkit script overlap with the third-party tool?

| Toolkit script | Overlaps with | Difference |
|---|---|---|
| `compose-lint.sh` (held) | `hadolint` directly | Adds compose-file validation and a single failure threshold per repo. |
| `image-vuln-scan.sh` | `trivy image …` directly | Normalizes the JSON output into the schema-v1 report so trends-over-time work in any consumer. |
| `image-size-auditor.py` (held) | `dive`, `docker history` | Adds **suspect-pattern detection** in build commands (apt cache, pip cache, chmod -R, secret-shaped strings). Dive is for interactive investigation; this script is for CI gating. |
| `registry-cleanup.py` | `regctl tag rm`, `gcrane`, `crane`, vendor consoles | Uses the **vanilla v2 HTTP API** (`_catalog`, tags, manifests), so it works against any registry that serves those endpoints, such as `distribution/distribution`. No vendor lock-in. |

## What this toolkit does not replace

- **`docker compose up`**: there is no script for orchestration. Use
  compose, Kubernetes, or Nomad as fits your scale.
- **`docker buildx bake`**: multi-arch builds are a build-system
  concern; the `utilifex` scripts assume the image already exists.
- **`docker login`**: credentials management is environment-specific.
  `registry-cleanup.py` takes `--user user:pass`, or reads
  `REGISTRY_AUTH=user:pass` or a bearer token in `REGISTRY_TOKEN`
  from the environment.

## Migration triggers

| If you're using… | …and you hit this pain | …switch to | Recipe |
|---|---|---|---|
| Docker Engine on a shared VM | Root-required UID; CVE blast radius | Podman | [`rootless-migration.md`](recipes/rootless-migration.md) |
| `docker history \| less` | "Why is this image 1.4 GB?" | `dive` (interactive) or `image-size-auditor.py` (held) (CI) | - |
| Vendor console for tag cleanup | "This can't be scripted" | `registry-cleanup.py` | [`registry-hygiene.md`](recipes/registry-hygiene.md) |
| `manual Dockerfile review` | "Dumb mistakes keep getting merged" | `hadolint` via `compose-lint.sh` (held) | [`ci-image-pipeline.md`](recipes/ci-image-pipeline.md) |
