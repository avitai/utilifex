# `backup`: decision matrix

> Pick a single tool. Mixing two backup tools doubles the operational
> surface and halves the chance you actually run restore drills.

## Quick verdict

- **Default to [restic](https://restic.net/).** It's actively
  maintained, encrypts client-side, supports cloud backends (S3, B2,
  Azure, GCS, rest-server), and has the best balance of memory use vs
  speed for most workloads.
- **Pick [borg](https://www.borgbackup.org/) if** you backup mostly to
  a local NAS / external drive and care about deduplication ratio more
  than anything else, or you need FUSE-mount of arbitrary archives.
- **Pick [kopia](https://kopia.io/) if** your primary destination is
  cloud and you want a web UI, parallel upload, or scheduled
  maintenance baked into the tool.
- **Don't pick rsync as your only backup.** It's a sync tool, not a
  versioned-snapshot tool. Useful for staging or one-direction
  mirroring, not as a primary.
- **Don't pick duplicacy** unless you've already invested in it. It's
  fine but the lock-free design is unique enough that surrounding
  tooling is thin.

## Comparison

| Axis | restic | borg | kopia | rsync | duplicacy |
|---|---|---|---|---|---|
| **Encryption (at rest, client-side)** | AES-256-CTR + Poly1305 | AES-256-CTR + HMAC-SHA256 | AES-256-GCM | None (sync only) | AES-256 |
| **Deduplication** | content-defined chunking | content-defined chunking; strongest in benchmarks | content-defined chunking | none (file-level only) | content-defined chunking |
| **Compression** | zstd (default), zlib | lz4, zstd, zlib, none | zstd (default), various | gz/zstd via `--compress` | lz4, zstd |
| **Retention policy** | `--keep-{daily,weekly,monthly,yearly,within,...}` | `--keep-{daily,weekly,monthly,yearly,...}` | richer; keeps + min/max counts | none built-in | `--keep` policy |
| **Cloud-native (S3/B2/Azure/GCS)** | yes: first-class via rclone or native | via `rclone` only (community) | yes, first-class | no | yes, primary design |
| **Self-hosted server** | rest-server | borg-serve over SSH | kopia-server (HTTPS) | rsync-over-SSH | minio / disk |
| **OS support** | Linux, macOS, Windows, BSD | Linux, macOS; Windows via WSL | Linux, macOS, Windows | universal | Linux, macOS, Windows |
| **Daemonless** | yes | yes | yes (CLI) / no (server mode) | yes | yes |
| **Memory footprint (typical)** | ~80-200 MB | ~50-100 MB (best) | ~150-300 MB | minimal | ~80-150 MB |
| **Restore speed (small-files corpus)** | fast | medium | very fast (parallel) | n/a | medium |
| **FUSE mount of an archive** | yes (`restic mount`) | yes (`borg mount`) | yes | n/a | no |
| **Concurrent backups to same repo** | yes (non-exclusive lock) | one writer at a time | yes (lock-free) | n/a | yes (lock-free, signature) |
| **Append-only mode** (ransomware mitigation) | yes (rest-server `--append-only`) | yes (`borg serve --append-only`) | yes (`--retention-policy`) | n/a | yes |
| **Web UI** | community (e.g., resticUI, autorestic) | none | first-class | none | first-class (paid) |
| **Active maintenance** | yes: frequent releases | yes, but slower cadence | yes, fastest cadence | yes (rsync 3.x) | yes, closed-source paid model |
| **License** | BSD-2-Clause | BSD-3-Clause | Apache-2.0 | GPLv3 | Free for personal; paid for commercial |
| **`utilifex` scripts support** | first-class | first-class | none | not as a primary | none |

## Sub-axis cheat sheet

### Best deduplication ratio

borg.

### A repository on S3, B2 or GCS

restic or kopia. restic is the safer default; kopia is markedly faster
for parallel uploads of many small files.

### A web UI to monitor backups

kopia. Or wire `--json-report=` from `utilifex`'s scripts into Grafana.

### One tool for laptops *and* servers

restic. Cross-platform, simple deploy, the same CLI everywhere.

### Ransomware that would destroy the repository

Use either restic with rest-server in `--append-only` mode, OR borg
with `borg serve --append-only`, OR kopia with retention policies. Pair
with WORM storage at the off-site.

### A small VPS with 256 MB of RAM

borg. It has the smallest memory footprint of the three.

## What this directory ships first

`utilifex` ships first-class wrappers for **restic** and **borg** because
those two cover most practical needs and have stable, scriptable
CLIs. **kopia** is not supported.

If you need **rsync** as a transport (not as your snapshot store), use
[`scripts/file-transfer/rsync-resumable.sh`](../file-transfer/rsync-resumable.sh)
or [`scripts/file-transfer/ultra-copy.sh`](../file-transfer/ultra-copy.sh)
under your snapshot tool.

## Sources

- [Borg vs Kopia vs Restic comparison (patpro, 2024)](https://www.patpro.net/blog/index.php/2024/03/07/3590-borg-kopia-restic-a-comparison/)
- [Restic vs Borg vs Kopia 2025 (Onidel)](https://onidel.com/blog/restic-vs-borgbackup-vs-kopia-2025)
- [Linux Backup Strategies (dasroot, Feb 2026)](https://dasroot.net/posts/2026/02/linux-backup-strategies-rsync-borg-restic/)
- [Ransomware Resistant Backups with Borg and Restic (Marcus B., 2024)](https://marcusb.org/posts/2024/07/ransomware-resistant-backups-with-borg-and-restic/)
