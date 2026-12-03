# `security`: third-party tools decision matrix

> Defensive-security tooling. The four scripts in this category
> are read-only auditors; this matrix picks the larger pieces of
> the security ecosystem alongside them.

## Quick verdict

- **Use [gitleaks](https://github.com/gitleaks/gitleaks) for
  pre-commit secret scanning.** Sub-second; MIT-licensed; sane
  default rule set. Pair with **[trufflehog](https://github.com/trufflesecurity/trufflehog)**
  in CI for the *credential verification* feature (it tests
  whether detected credentials are still active, slashing
  false-positive triage).
- **Use [age](https://github.com/FiloSottile/age) over GPG**
  for new SOPS deployments. X25519 keys, no keyring management,
  much simpler model. Stay on GPG only if you have existing
  enterprise PGP infrastructure.
- **Use [SOPS](https://github.com/getsops/sops) as the secrets-
  in-git layer**, regardless of the underlying crypto (age, GPG,
  cloud KMS). It's the de facto standard for Flux / Argo / GitOps
  workflows.
- **Use [Semgrep](https://semgrep.dev/) for policy-as-code SAST**
  with low false-positive rates. Has a free tier; paid tiers add
  the rule registry. Pairs with `--baseline-commit` for diff-only
  CI gating.
- **Use [Trivy](https://aquasecurity.github.io/trivy/) for
  container/IaC vulnerability scanning** (already covered in the
  [docker/](../docker/) category via `image-vuln-scan.sh`).
  [grype](https://github.com/anchore/grype) is the alternative,
  smaller footprint.
- **Use [Falco](https://falco.org/)** for runtime threat detection
  on Linux/containers (eBPF-based; CNCF graduated). Operationally
  heavier than the static auditors here.
- **Use [Tracee](https://github.com/aquasecurity/tracee)** as a
  Falco alternative if you want Aqua's ecosystem; comparable
  capability.
- **Use [osquery](https://osquery.io/)** for SQL queries over OS
  state: file integrity, process listings, package inventory.
  The right tool when you need *fleet-wide* compliance reporting.
- **Use [Lynis](https://cisofy.com/lynis/)** for an exhaustive
  one-shot host audit. CISOfy's open-source auditor; wraps a large
  set of checks into one report. Slower than the targeted
  scripts here; complementary, not replacement.
- **Use [AIDE](https://aide.github.io/)** for filesystem
  integrity (initial baseline + scheduled comparison). The
  classical Tripwire replacement.
- **Use [fail2ban](https://github.com/fail2ban/fail2ban)** for
  log-based intrusion prevention (auto-bans IPs after N failed
  auth attempts). Pairs with `sshd-config-auditor.sh`'s
  recommendations.
- **Use [age + sops + git](https://getsops.io/)** + a private
  Git repo for secrets-as-code when you do not run Vault.
- **Use HashiCorp Vault / Bitwarden / 1Password Secrets
  Automation** when you outgrow the SOPS model (rotation,
  least-privilege via short-lived tokens, audit log).

## Comparison

### Secret scanning

| Tool | Best for | Strengths | Weaknesses |
|---|---|---|---|
| **gitleaks** | pre-commit + CI | Fast; MIT-licensed | No verification; pattern-only |
| **trufflehog** | CI / batch | Verifies credentials are live; scans S3, Docker, Slack beyond git | Slower; verify mode hits provider APIs |
| **detect-secrets** (Yelp) | pre-commit baseline | Maintains a baseline file; great for legacy repos | Less active development |
| **GitGuardian** | enterprise | Large detector library; commercial UI | Hosted; cost |
| **`secret-scan-pre-commit.sh`** (this) | wrapping the above | Sane defaults + JSON-report contract | Just glue: picks gitleaks/trufflehog |

### Encryption / secrets-as-code

| Tool | Replaces | Strengths | Weaknesses |
|---|---|---|---|
| **age** | gpg for SOPS | Tiny X25519 keys; no keyring; modern | No PGP-style web of trust |
| **SOPS** | hand-rolled secret-encrypt scripts | Format-aware (YAML/JSON/INI); supports age, gpg, KMS | Single-file granularity |
| **GPG** | n/a (the legacy) | Universal; PGP web of trust | Keyring footguns |
| **Vault** | secrets in git | Dynamic credentials; audit log; least-privilege | Heavier ops; commercial tier |
| **Bitwarden Secrets Manager** | env-var dumps | Hosted; SDKs in major langs | SaaS |

### Static analysis (SAST)

| Tool | Languages | Strengths | Weaknesses |
|---|---|---|---|
| **Semgrep** | Many | Policy-as-code; large community rule registry; low FP | Free-tier UI is limited |
| **CodeQL** | Several | Deep semantic analysis; GitHub-integrated | GitHub-hosted; smaller community ruleset |
| **Bandit** (Python only) | Python | Default-safe; ships in lots of CI templates | Python-only |
| **gosec** (Go only) | Go | Default-safe for Go | Go-only |

### Vulnerability scanning

| Tool | Use for | Notes |
|---|---|---|
| **Trivy** | container images, IaC, fs, sboms | Aqua-maintained; broad coverage (covered in [docker/](../docker/)) |
| **grype** | container images, fs | Anchore; pairs with syft for SBOM-aware scans |
| **OWASP ZAP** | dynamic web app | Spider + active scan; non-trivial setup |
| **Nuclei** | template-driven web scans | YAML rules; pairs with discovery scanners |

### Runtime / fleet observability

| Tool | Best for | Notes |
|---|---|---|
| **Falco** | runtime threat detection | eBPF-based; CNCF graduated |
| **Tracee** | runtime forensic capture | Aqua's; comparable to Falco |
| **osquery** | fleet SQL queries | Cross-platform; SOC-friendly |
| **Wazuh** | SIEM-shaped agent | Includes osquery + log shipping + dashboards |

### Host hardening / file integrity

| Tool | Use for | Notes |
|---|---|---|
| **Lynis** | one-shot host audit | CISOfy open-source; broad check set |
| **AIDE** | filesystem integrity | Tripwire replacement; baseline + check |
| **rkhunter / chkrootkit** | rootkit hunting | Old; signature-based; complement to AIDE |
| **OpenSCAP** | compliance scoring | DISA STIG / CIS profiles; dense |
| **fail2ban** | IPS for ssh / web | Log-based ban; widespread default |

## When does a toolkit script overlap with the third-party tool?

| Toolkit script | Overlaps with | Difference |
|---|---|---|
| `cert-expiry-monitor.sh` (held) | `openssl x509 -checkend` in a shell loop; cert-manager / certbot health-check | One-shot cron; no daemon; covers both endpoints AND local files. |
| `sshd-config-auditor.sh` | `ssh-audit`; manual review | Encodes the allow-list **inline in shell**; suitable for CI without a Python dep. |
| `secret-scan-pre-commit.sh` | running gitleaks / trufflehog directly | Picks the right tool; emits the schema-v1 JSON contract; auto-fallback if one is missing. |
| `permission-auditor.sh` | `find -perm -o+w` etc. by hand; Lynis | Targeted (3 classes only); fast; CI-friendly JSON. Lynis covers more but is heavier. |

## What this toolkit does not replace

- **A WAF / IDS / IPS.** Use Falco / Cilium / fail2ban for that.
- **A SIEM.** Use Wazuh / Elastic Security / vendor SIEMs.
- **A compliance tool.** OpenSCAP, Lynis, osquery cover those.
- **The encryption layer.** Use age + SOPS, or Vault, or HSM.

## Migration triggers

| If you're using… | …and you hit this pain | …switch to | Recipe |
|---|---|---|---|
| Manual `openssl x509 -checkend` | "Too many endpoints" | `cert-expiry-monitor.sh` (held) | [`cert-renewal-runbook.md`](recipes/cert-renewal-runbook.md) |
| Default sshd_config | "An audit finding just landed" | `sshd-config-auditor.sh` + drop-in | [`ssh-hardening.md`](recipes/ssh-hardening.md) |
| `git secrets` (old AWS tool) | "Creds got committed by accident" | gitleaks pre-commit | [`secret-scanning-pipeline.md`](recipes/secret-scanning-pipeline.md) |
| Manual `find -perm` audits | "Nobody ever gets to running them" | `permission-auditor.sh` weekly cron | - |
| GPG keyring for secrets | "Onboarding pain" | age + SOPS | - |
