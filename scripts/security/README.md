# `security`: guide

> Read-only defensive auditors for TLS, SSH, secrets, and
> filesystem permissions. The four shipped here answer:
>
> *Are any of the certs about to expire?*
> *Does sshd_config use only allow-listed algorithms and safe login settings?*
> *Does this checkout leak secrets?*
> *Are there world-writable files / suspicious suid binaries on
> this host?*

## What's in here

| Script | What it does |
|---|---|
| [`cert-expiry-monitor.sh`](cert-expiry-monitor.sh) (held) | Probe TLS endpoints (`host[:port]`, port 443 by default, `[IPv6]:port`) and/or local PEM cert files and report days to expiry. Every certificate a server sends (`-showcerts`: the leaf and each intermediate) and every one a file holds is judged and named. Exits 1 when a cert has expired, is not yet valid or is inside `--warn-days` (default 30), or an endpoint does not answer, 2 when a target is invalid or a file, probe or date could not be read. |
| [`sshd-config-auditor.sh`](sshd-config-auditor.sh) | Read-only audit of an `sshd_config` (default `/etc/ssh/sshd_config`) against an allow-list: post-quantum kex (`sntrup761x25519-sha512`), modern ciphers (`chacha20-poly1305`, `aes256-gcm`), ETM MACs (`hmac-sha2-256-etm`), no `PermitRootLogin yes` / `PasswordAuthentication yes` / SSHv1. Where `sshd` is installed every value it judges is one sshd prints: `sshd -G` for the global settings, compiled-in defaults included, and `sshd -T -C` for a connection each Match block matches (a block naming a group or a pattern is not judged, exit 2, unless `--connection` names a connection). Otherwise (or with `--no-sshd`) its own reader reads the file and says so; a line it cannot read with certainty (a quoted keyword, a trailing backslash, an unknown keyword) is not judged (exit 2). |
| [`secret-scan-pre-commit.sh`](secret-scan-pre-commit.sh) | Wrap [gitleaks](https://github.com/gitleaks/gitleaks) (preferred for pre-commit, fast) or [trufflehog](https://github.com/trufflesecurity/trufflehog) (for CI; it checks whether credentials are still active, and `--verified-only` keeps the results that check confirmed or could not settle). Prints findings redacted. Schema-v1 JSON; exit 1 on findings, 2 on a scan that did not finish. |
| [`permission-auditor.sh`](permission-auditor.sh) | Read-only filesystem walk. Reports three classes: world-writable files, suid/sgid binaries outside trusted prefixes (`/usr`, `/bin`, `/sbin`), files owned by removed users / groups. Exits 1 on any finding, 2 when part of the tree could not be read (the rest is still reported). |

Every script supports `--help`, `--version`, `--dry-run`,
`--json-report=PATH`, `--log-level=LEVEL`. **All four are
read-only by design**: they never `chmod`, `chown`, modify
sshd_config, or rotate certs. The output is what to investigate,
not what to change.

## Why these four (and not all the obvious tools)?

Left out on purpose: `aide-baseline`, `falco-rule-deployer`, `osquery-compliance-checker`, `semgrep-baseline`, `lynis-runner`, `age-key-rotator`. The reasons:

- **`aide-baseline`** is heavy + root-only; needs an initial
  baseline + regular re-init. Belongs as a recipe (with the
  systemd timer that re-runs it weekly).
- **`falco-rule-deployer`** needs eBPF + kernel-level setup;
  CI can't test it. Recipe-grade.
- **`osquery-compliance-checker`** would just re-wrap osquery's
  SQL surface; no value-add over `osqueryi --json`.
- **`semgrep-baseline`** duplicates `semgrep --baseline-commit`.
- **`lynis-runner`** would re-wrap `lynis audit system`.
- **`age-key-rotator`** is a workflow, better captured as a
  recipe (rotate keys quarterly, re-encrypt, archive old key).

The four shipped here are **defensive, read-only, CI-applicable**
and address the four questions a security team asks first when
auditing a fresh host.

> :warning: Run `cert-expiry-monitor.sh` (held) **at least daily** on a
> cron job or systemd timer. Public certificates are short-lived,
> and a renewal that silently stopped working is only caught by a
> regular probe.

## Recommended adoption sequence

1. **First: `secret-scan-pre-commit.sh` as a pre-commit hook.**
   gitleaks runs in milliseconds; it catches the bulk of accidental
   commits *before* they reach `main`. Recipe:
   [`secret-scanning-pipeline.md`](recipes/secret-scanning-pipeline.md).
2. **Next: `cert-expiry-monitor.sh` (held) on a daily cron.** Wire to
   your alert pipeline. Recipe:
   [`cert-renewal-runbook.md`](recipes/cert-renewal-runbook.md).
3. **Then: `sshd-config-auditor.sh` on every prod host.**
   First-time output usually surfaces several findings (older
   distributions lag the allow-list); fix them via drop-ins and
   land the policy. Recipe:
   [`ssh-hardening.md`](recipes/ssh-hardening.md).
4. **Later: `permission-auditor.sh` on `/home`, `/opt`,
   `/var`** as a weekly scheduled audit. Most findings are
   benign; flag review every quarter for drift.

## Universal flags & contracts

- `--json-report=PATH` writes a schema-v1 JSON report. Same shape
  as every other category.
- `--dry-run` lists what would be probed/scanned without doing it.

## Universal escape hatches

- `cert-expiry-monitor.sh --warn-days N` (held) to move the warning
  threshold (default 30 days).
- `sshd-config-auditor.sh --config /path/to/test_sshd_config`
  to lint a candidate config before deploying it.
- `secret-scan-pre-commit.sh --tool trufflehog --verified-only` to
  report only what trufflehog's *credential verification* confirmed
  or could not settle (`--results=verified,unknown`).
- `permission-auditor.sh --max-depth 3` to limit how deep the walk
  goes on large filesystems.

## A word on permissions

- `cert-expiry-monitor.sh` (held): read-only network probes + file
  reads; no root needed.
- `sshd-config-auditor.sh`: needs read access to the file it
  audits and the files it includes. It asks `sshd -G` for the
  effective settings, which needs no host key. For Match blocks it
  asks `sshd -T -C`, which loads host keys: it hands sshd a
  throwaway key made with `ssh-keygen`, so no root is needed (an
  older sshd without `-G` is asked with `sshd -T` the same way).
- `secret-scan-pre-commit.sh`: read-only filesystem walk; no
  privileges.
- `permission-auditor.sh`: needs read access to whatever you
  scan. For full-host scans you need root; for `/home/$USER` your
  own UID is sufficient.

## See also

- [`decision-matrix.md`](decision-matrix.md): gitleaks vs
  trufflehog vs detect-secrets; age vs sops vs gpg; Semgrep vs
  CodeQL; Trivy vs grype; Falco vs Tracee; osquery; Lynis;
  AIDE; fail2ban; OWASP ZAP.
- [`recipes/cert-renewal-runbook.md`](recipes/cert-renewal-runbook.md):
  full daily-cron + ACME-renewal + verify pipeline.
- [`recipes/ssh-hardening.md`](recipes/ssh-hardening.md):
  lay down a hardened `sshd_config` drop-in and verify it with
  the auditor.
- [`recipes/secret-scanning-pipeline.md`](recipes/secret-scanning-pipeline.md):
  gitleaks pre-commit + trufflehog CI; what to do when a
  finding is real.
