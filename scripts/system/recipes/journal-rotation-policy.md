# Recipe: design a journal-vacuum policy that matches your storage budget

> **Outcome:** the journal partition stays under a known size cap.
> No more mystery "disk full" alerts at 03:00 because of a runaway
> chatty service.

## Why bother?

The systemd journal is on by default on systemd distributions,
and its disk cap is relative: journald's `SystemMaxUse=` defaults
to 10% of the filesystem the journal lives on, capped at 4G (see
`man journald.conf`). The same default means 4G on a large disk
and 2G on a 20G `/var` volume, and neither number came from your
storage budget.

Two layers of policy:

1. **Permanent:** edit `/etc/systemd/journald.conf.d/*.conf` to
   enforce caps the journal daemon respects automatically.
2. **Reactive:** run `journal-vacuum.sh` weekly as a backstop
   that trims archived journals to an age and size you choose
   and records how much it freed.

## Prerequisites

- systemd-based host with `journalctl --disk-usage` working.
- Permission to write under `/etc/systemd/journald.conf.d/`.
- A root-owned install of utilifex for the vacuum unit in step 3,
  which runs as root: root must never run a clone, `.venv` or
  launcher that an ordinary user can write. Set it up once. Root
  needs `uv` on its `PATH` for this (`sudo uv --version` must work):

  ```bash
  sudo git clone https://github.com/avitai/utilifex.git /opt/utilifex
  cd /opt/utilifex && sudo uv sync --locked && sudo bin/install.sh --prefix /usr/local/bin
  ```

  The clone is root-owned and lives in `/opt/utilifex`; the launchers
  this writes into `/usr/local/bin` name that clone and its `.venv`.

## Steps

### 1. See what you're working with

```bash
journalctl --disk-usage
df -h /var/log/journal
ls -lh /var/log/journal/
```

If `/var/log/journal/` doesn't exist, your distro is using
volatile (RAM-only) journals; to make them persistent, run
`sudo mkdir -p /var/log/journal && sudo systemctl restart systemd-journald`.

### 2. Set permanent caps via drop-in

```bash
sudo mkdir -p /etc/systemd/journald.conf.d
sudo tee /etc/systemd/journald.conf.d/limits.conf <<EOF
[Journal]
SystemMaxUse=2G
SystemKeepFree=1G
SystemMaxFileSize=128M
MaxRetentionSec=30day
EOF
sudo systemctl restart systemd-journald
```

What each one does (defaults vary by distro):

- `SystemMaxUse=2G`: the journal will never use more than this.
- `SystemKeepFree=1G`: leave at least this much free on the
  partition.
- `SystemMaxFileSize=128M`: rotate individual journal files at
  this size; vacuuming removes whole files, so smaller files
  give finer-grained cleanup.
- `MaxRetentionSec=30day`: discard entries older than this on
  rotation.

### 3. Add the reactive vacuum on a schedule

A weekly systemd timer or cron, owned by root. The unit runs the
launcher that the root-owned install wrote, by its full path:

```bash
sudo tee /etc/systemd/system/journal-vacuum.service <<EOF
[Unit]
Description=Vacuum systemd journal

[Service]
Type=oneshot
ExecStart=/usr/local/bin/utilifex-system-journal-vacuum \
    --keep-time 30d \
    --keep-size 2G \
    --apply \
    --json-report=/var/log/journal-vacuum.json
EOF

sudo tee /etc/systemd/system/journal-vacuum.timer <<EOF
[Unit]
Description=Weekly journal vacuum

[Timer]
OnCalendar=Sun *-*-* 04:00:00
Persistent=true
RandomizedDelaySec=600

[Install]
WantedBy=timers.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now journal-vacuum.timer
```

(Or generate them with [`systemd-timer-builder.py`](../../automation/systemd-timer-builder.py).)

### 4. Verify the policy

A week after enabling:

```bash
journalctl --disk-usage           # should be stable
jq .counts /var/log/journal-vacuum.json  # bytes_freed > 0 if there was anything to clean
```

### 5. Tune for your workload

- **Chatty service flooding you?** Reduce `MaxRetentionSec=` to
  7d and run vacuum daily.
- **Compliance requires 90 days?** Bump `SystemMaxUse=` and
  `MaxRetentionSec=` accordingly. If 90 days × 2GB/day exceeds
  partition size, ship logs off-host (Loki / VictoriaLogs / S3)
  before vacuuming.
- **Server has too little disk for any retention?** Set
  `Storage=volatile` to keep journals in /run/ (RAM only). Lose
  history at reboot, but the disk stays healthy.

## Verification

- `journalctl --disk-usage` returns a number ≤ `SystemMaxUse`.
- `counts.bytes_freed` in `journal-vacuum.json` is small or 0 on
  most runs once journald's own caps hold (each run overwrites
  the report).
- `df /var/log/journal` shows free space stable, not declining.

## Rollback

```bash
sudo rm /etc/systemd/journald.conf.d/limits.conf
sudo systemctl restart systemd-journald
sudo systemctl disable --now journal-vacuum.timer
sudo rm /etc/systemd/system/journal-vacuum.{service,timer}
sudo systemctl daemon-reload
```

The journal itself stays untouched.

## Anti-patterns

- **`Storage=none`** to "fix" disk usage. You lose `journalctl`
  entirely; logs are dropped unless journald forwards them
  elsewhere (to syslog, for example).
- **`SystemMaxUse=100M`** on a busy server. The journal becomes
  a circular buffer that loses an incident's worth of context
  in seconds.
- **`--refuse-below-free-mb 0`** in `journal-vacuum.sh`. The check
  (default 200 MB) stops the script, without vacuuming, on a
  partition with less free space than that: a nearly full disk is
  looked into first, and the journal may record what filled it.
- **Per-host config drift.** Land the drop-in in your
  config-management repo (Ansible, NixOS, Salt) so reboots /
  reprovisions don't lose it.
