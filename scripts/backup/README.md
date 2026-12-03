# `backup`: guide

> Backups you have never restored are wishes, not backups.

This category packages a small set of tools that turn a backup pipeline
from "backups exist, *probably*" into "backups exist, *and get
verified weekly*". The four scripts compose:

```text
# preflight.sh, snapshot.sh and offsite-sync.sh are held, not yet released
preflight.sh    →    snapshot.sh    →    offsite-sync.sh
                                                │
                                                ▼
                                       restore-drill.py
                                       (separately scheduled)
```

## What's in here

| Script | When to run | What it does |
|---|---|---|
| [`preflight.sh`](preflight.sh) (held) | Before every snapshot | Destination present (never created) and writable? With `--marker`, the disk's marker file there? Free space sufficient? Password material set? Repo not locked? Exit 1 when a check finds a problem, 2 when one could not run. |
| [`snapshot.sh`](snapshot.sh) (held) | Hourly / daily / on demand | Tool-agnostic snapshot wrapper for `restic` and `borg` with unified retention flags. Retention needs `--tag` and touches only that backup set: restic `forget --tag --host --path`, borg `prune --glob-archives TAG-<timestamp>`. |
| [`offsite-sync.sh`](offsite-sync.sh) (held) | After each successful snapshot | Mirror the on-host repo to an encrypted off-site (rclone crypt or `restic copy`). Refuses a missing source or one holding no file, empty directories alone counting as empty (`--allow-empty-source` overrides) and a destination that is not a crypt remote, passes rclone `--max-delete` (default 500) and, when asked, `--max-delete-size` (rclone 1.62.0 or later, checked first), and with `--marker` requires a marker file in the source. |
| [`restore-drill.py`](restore-drill.py) | Weekly (cron / systemd timer) | **Flagship.** Restore K random files from each of N random snapshots to a tmpdir, checksum every restored file, compare to a manifest. Fails loudly if anything mismatches, a sampled file is not restored or a snapshot holds no file; `--record-manifest` never rewrites the manifest after such a run. |

All four emit the schema-v1 JSON report described in
[`docs/architecture.md`](../../docs/architecture.md), so dashboards and
alerting are drop-in.

## Threat model

These scripts protect against the **boring** failure modes, the ones
that quietly degrade backups long before you would notice in a real
disaster:

- **Forgotten dependencies**: `restic` upgraded out from under cron;
  password file rotated but the timer wasn't updated.
- **Storage drift**: the disk you're backing up to is full or
  read-only: caught by `preflight.sh` (held).
- **Bit-rot** on the backup repo itself: caught by `restore-drill.py`
  via end-to-end sha256 across snapshots.
- **Mutation under your nose**: a re-encrypted file's snapshot would
  match its own historical checksum but not the previous-snapshot
  manifest: `restore-drill.py` flags this.

What they do NOT protect against:

- **Compromised secrets.** If `RESTIC_PASSWORD` is leaked, `utilifex`
  does not detect or rotate. Pair with `age` / `sops` and a vault.
- **Adversarial deletion of the repo itself.** Use append-only / WORM
  storage at the off-site (S3 Object Lock, Backblaze B2 Object Lock,
  rclone-crypt over a versioned bucket).
- **Bad actors that watch for backups.** Use protected backup
  endpoints (separate credentials, separate network).

## Recommended schedule

A starting point: adjust to your RPO/RTO. RPO = "how much data can
the service afford to lose"; RTO = "how long can it be down for".

| Cadence | Script | Why |
|---|---|---|
| Every snapshot | `preflight.sh` (held) (called via `snapshot.sh --preflight` (held)) | Catch boring failures before they waste time |
| Hourly or daily | `snapshot.sh` (held) | Granularity = your RPO |
| After each snapshot | `offsite-sync.sh` (held) | Local-only backup is one hardware failure away from gone |
| **Weekly** | `restore-drill.py` | **Non-negotiable.** A backup you have never restored is a wish |
| Monthly | Full `restore-drill.py` with `-K 0` (every file) | End-to-end integrity sweep |

End-to-end walkthroughs for common scenarios live in
[`recipes/`](recipes/).

## Decision: which tool?

[`decision-matrix.md`](decision-matrix.md) compares **restic**,
**borg**, **kopia**, **rsync**, and **duplicacy** across the axes that
matter (encryption, dedup, retention, OS support, restore speed,
daemonless, memory footprint). Short version: **restic** is the safe
default; **borg** wins on dedup; **kopia** wins on cloud parallelism
with a UI.

## Recipes

- [`recipes/home-laptop.md`](recipes/home-laptop.md): laptop, restic
  to a USB drive plus rclone-crypt off-site to S3.
- [`recipes/linux-server.md`](recipes/linux-server.md): single Linux
  host, borg to a NAS plus a restic snapshot of the latest borg
  archive to a remote rest-server.
- [`recipes/db-aware.md`](recipes/db-aware.md): quiescing PostgreSQL /
  MySQL before a snapshot so the backup is consistent.

## Universal flags

Every script supports `--help`, `--version`, `--dry-run`,
`--json-report=PATH`, and `--log-level=LEVEL`. See
[`docs/style.md`](../../docs/style.md#universal-cli-flags) for the
contract.

## Testing

Bats + pytest tests live under `tests/scripts/backup/`. They drive
stand-in `restic`, `borg` and `rclone` commands placed first on `PATH`,
which record their arguments. Two restore-drill tests also initialise a
tiny restic repo, snapshot a fixture and run the drill against it (they
skip where `restic` is not installed; CI installs it). CI runs them on Ubuntu for every pull request and on macOS
nightly: see `.github/workflows/ci.yml` and `.github/workflows/macos.yml`.

## Sources

- [Linux Backup Strategies: rsync, Borg, restic](https://dasroot.net/posts/2026/02/linux-backup-strategies-rsync-borg-restic/)
- [Ransomware Resistant Backups with Borg and Restic](https://marcusb.org/posts/2024/07/ransomware-resistant-backups-with-borg-and-restic/)
- [restic documentation](https://restic.readthedocs.io/)
- [borgbackup documentation](https://borgbackup.readthedocs.io/)
- [kopia documentation](https://kopia.io/docs/)
