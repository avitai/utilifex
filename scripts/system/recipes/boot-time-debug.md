# Recipe: triage a slow boot from `systemd-analyze` to a fix

> **Outcome:** you take a host where boot went from "30s" to "90s",
> identify the regression in `systemd-analyze critical-chain`, and
> ship a fix (a unit re-ordering, a `Wants=`-instead-of-`Requires=`,
> or a network-wait timeout cut).

## Why bother?

Boot time is silent until someone reboots a year later. By then
the regression is buried in a kernel upgrade that landed nine
months ago, plus a dozen other changes. Tracking
`boot-time-analyzer.py`'s JSON over time turns this from
archaeology into a normal alert.

## Prerequisites

- A systemd-based host with `systemd-analyze` (every modern
  distro ships it).
- Read access to `journalctl -b` (typically the
  `systemd-journal` group).
- utilifex installed with `bin/install.sh` as your user, which
  writes the `utilifex-system-boot-time-analyzer` launcher into
  `~/.local/bin` (on your `PATH`). Steps 1 and 5 run it as you.
- For the daily trend job in step 6, which runs as root, a
  root-owned install: root must never run a clone, `.venv` or
  launcher that an ordinary user can write. Set it up once. Root
  needs `uv` on its `PATH` for this (`sudo uv --version` must work):

  ```bash
  sudo git clone https://github.com/avitai/utilifex.git /opt/utilifex
  cd /opt/utilifex && sudo uv sync --locked && sudo bin/install.sh --prefix /usr/local/bin
  ```

  The clone is root-owned and lives in `/opt/utilifex`; the launchers
  this writes into `/usr/local/bin` name that clone and its `.venv`.

## Steps

### 1. Get the baseline numbers

```bash
utilifex-system-boot-time-analyzer \
    --slow-threshold 1.0 \
    --top 20 \
    --json-report="$HOME/boot-analysis.json"
```

`--slow-threshold 1.0` flags any unit that took ≥ 1s. On a
laptop or modest VM 0.5-2s units are typical; servers should
target sub-1s for everything except network waits.

The report's `total_seconds_x1000` is the headline number.

### 2. Read `critical-chain` first

`systemd-analyze blame` lists units by *activation time*, but a
unit can be slow because it waits on another. **The
critical-chain output is what to act on.** Look for the chain
that ends with `multi-user.target` or `graphical.target`.

A common pattern looks like:

```text
graphical.target @9.598s
└─multi-user.target @9.598s
  └─smbd.service @7.662s +62ms
    └─nmbd.service @7.581s +54ms
      └─network-online.target @7.553s
        └─NetworkManager-wait-online.service @3.471s +4.081s
```

The 4-second `+4.081s` is the smoking gun:
`NetworkManager-wait-online.service` waiting on DHCP / link-up.
Fix candidates:

- Disable `NetworkManager-wait-online.service` if no service
  actually needs it before login (most desktops don't).
- Reduce its timeout via `Environment=NM_ONLINE_TIMEOUT=10` in
  a drop-in.
- Change `Wants=network-online.target` to `Wants=network.target`
  on whatever pulls it in.

### 3. Inspect a slow unit

For each unit above the threshold, look at its journal:

```bash
journalctl -u NetworkManager-wait-online.service -b
```

Look for timeouts and failed DHCP or connectivity messages: they
name what the unit was waiting for.

### 4. Author the fix

Drop-in directories beat editing the upstream unit file:

```bash
sudo mkdir -p /etc/systemd/system/NetworkManager-wait-online.service.d/
sudo tee /etc/systemd/system/NetworkManager-wait-online.service.d/timeout.conf <<EOF
[Service]
Environment=NM_ONLINE_TIMEOUT=10
EOF
sudo systemctl daemon-reload
```

For "this unit shouldn't pull network-online":

```bash
# Find what pulls it in:
systemctl list-dependencies --reverse network-online.target
# Edit the offending unit's Wants= or Requires= via a drop-in.
```

### 5. Verify after a reboot

```bash
sudo reboot
# After login:
utilifex-system-boot-time-analyzer \
    --slow-threshold 1.0 \
    --json-report="$HOME/boot-analysis-after.json"
diff <(jq .counts "$HOME/boot-analysis.json") \
     <(jq .counts "$HOME/boot-analysis-after.json")
```

Look for `total_seconds_x1000` going down and the slow-unit
count dropping.

### 6. Trend over time

Land the JSON output as a CI / cron artifact and chart it:

```bash
#!/bin/sh
# /etc/cron.daily/boot-time-trend (runs as root, so it calls the
# root-owned install by its full path)
mkdir -p /var/log/boot-trend
/usr/local/bin/utilifex-system-boot-time-analyzer \
    --slow-threshold 1.0 \
    --json-report=/var/log/boot-trend/$(date +%Y%m%d).json
```

Then a once-a-week graph of `total_seconds_x1000` shows
regressions on the day they land, not the day someone reboots.
The job uses the same `--slow-threshold 1.0` as steps 1 and 5, so
its `counts.slow_units` compares with theirs (the default is 2.0).

## Verification

- `total_seconds_x1000` after the fix is meaningfully smaller.
- The unit no longer appears in the report's `warnings[]`
  (`slow unit: NAME took N.NNNs`), and `counts.slow_units` drops.
- `journalctl -u <unit> -b` is clean.

## Rollback

Drop-ins are removable:

```bash
sudo rm -rf /etc/systemd/system/NetworkManager-wait-online.service.d/
sudo systemctl daemon-reload
```

## Anti-patterns

- **Acting on `blame` alone.** A unit that took 6s waiting on its
  prerequisite isn't the problem; the prerequisite is. Use
  `critical-chain`.
- **`systemctl mask` to hide a slow unit.** That breaks the
  units that actually need it. Fix the cause, not the symptom.
- **Aggressive `--slow-threshold 0.1`** on a desktop. You'll see
  ten "warnings" that are all normal cold-cache I/O.
- **Disabling `NetworkManager-wait-online`** on a server that
  actually needs DNS to boot. Check which units declare
  `Wants=network-online.target` first; some services genuinely
  require it.
- **Editing upstream unit files**. Drop-ins survive package
  upgrades; edits to `/lib/systemd/system/foo.service` don't.
