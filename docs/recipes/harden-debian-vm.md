# Harden a fresh Debian / Ubuntu VM

**Uses held scripts.** This recipe uses `firewall-auditor.sh` (held), which is held because the iptables reader misreads options that take two values, such as `--tcp-flags`, and can report agreement that is not there.
This recipe uses `cert-expiry-monitor.sh` (held), which is held because a certificate inside a PKCS#7 block is not judged when the bundle also holds a plain certificate.
This recipe uses `cron-doctor.sh` (held), which is held because only the first word of a command is judged, so a missing or world-writable script run through an interpreter passes.
`bin/install.sh` installs a held script only when given `--include-held`.

> **Outcome:** a Debian 13 ("trixie") or Ubuntu 24.04 LTS VM with
> CIS-Level-1-flavored hardening, automated security patches, SSH
> hardening verified by audit, an nftables baseline, fail2ban,
> daily cert-expiry monitoring (held), weekly cron-doctor (held) /
> firewall-auditor (held) / permission-auditor sweeps, and a journal-rotation
> policy that keeps `/var/log` from filling up.
>
> **Time:** 30 minutes for the first VM (manual). After that,
> Ansible / cloud-init / Nix can replay the same steps in seconds.

This recipe composes scripts from [`security/`](https://github.com/avitai/utilifex/tree/main/scripts/security),
[`system/`](https://github.com/avitai/utilifex/tree/main/scripts/system),
[`automation/`](https://github.com/avitai/utilifex/tree/main/scripts/automation),
and [`networking/`](https://github.com/avitai/utilifex/tree/main/scripts/networking). Each step links to
the per-category recipe that goes deeper.

## Why this baseline

Per the **CIS Debian / Ubuntu Linux Benchmarks**, Level-1 Server
hits the sweet spot: meaningful security gain, low operational
friction, no breaking changes for typical workloads. The baseline
below is opinionated about *defaults that are wrong on a fresh
distro install*: places where a checkbox change pays for itself
in the first incident it prevents.

Out of scope: FIPS modules, mandatory access control (AppArmor /
SELinux profile authoring), STIG compliance. Cover those in a
separate recipe when the org actually needs them.

## Prerequisites

- Fresh Debian 13 or Ubuntu 24.04 LTS install with sudo.
- A root-owned install of utilifex, because every utilifex command
  in this recipe runs as root, and root must never run a clone,
  `.venv` or launcher that an ordinary user can write. Set it up
  once. Root needs `uv` on its `PATH` for this (`sudo uv --version`
  must work):

  ```bash
  sudo git clone https://github.com/avitai/utilifex.git /opt/utilifex
  cd /opt/utilifex && sudo uv sync --locked && sudo bin/install.sh --include-held --prefix /usr/local/bin
  ```

  The clone is root-owned and lives in `/opt/utilifex`; the launchers
  this writes into `/usr/local/bin` name that clone and its `.venv`.

  `bin/install.sh` writes one launcher per script, named
  `utilifex-<category>-<name>`, into `/usr/local/bin`; the `sudo`
  commands and timer specs below call those launchers by full path.
- Outbound HTTPS (apt + Let's Encrypt + monitoring agent uploads).
- Console / serial / cloud serial-console access in case sshd
  hardening locks you out.
- One day of soak time before promoting the same baseline to the
  rest of the fleet.

## Steps

### 1. Patch baseline

```bash
sudo apt-get update
sudo apt-get -y full-upgrade
sudo apt-get -y install \
    nftables fail2ban unattended-upgrades \
    apt-listchanges needrestart \
    libpam-tmpdir auditd \
    bind9-dnsutils openssl
```

`unattended-upgrades` does the security-only auto-patching.
`fail2ban` covers SSH/web brute-force. `nftables` is the modern
firewall; the `iptables` command on these distros uses the
nftables backend (`iptables-nft`) by default.

Configure unattended-upgrades:

```bash
sudo dpkg-reconfigure -plow unattended-upgrades   # answer "Yes"
```

Verify it ran:

```bash
sudo unattended-upgrade --dry-run --debug | tail -20
```

### 2. nftables baseline

`/etc/nftables.conf`:

```nft
#!/usr/sbin/nft -f
flush ruleset
table inet filter {
    chain input {
        type filter hook input priority 0; policy drop;
        ct state established,related accept
        iif lo accept
        ip protocol icmp accept
        ip6 nexthdr icmpv6 accept
        tcp dport 22 accept
    }
    chain forward { type filter hook forward priority 0; policy drop; }
    chain output  { type filter hook output  priority 0; policy accept; }
}
```

```bash
sudo systemctl enable --now nftables
```

Verify against your policy file with the firewall auditor (covered
in [`networking/recipes/nftables-policy-gate.md`](https://github.com/avitai/utilifex/blob/main/scripts/networking/recipes/nftables-policy-gate.md)):

```bash
# firewall-auditor.sh is held, not yet released (its --help says why)
sudo tee /etc/firewall.policy >/dev/null <<'EOF'
tcp 22  ssh
EOF
sudo /usr/local/bin/utilifex-networking-firewall-auditor \
    --policy /etc/firewall.policy \
    --json-report=/var/log/firewall-audit.json
```

### 3. SSH hardening

Run the per-category recipe:
[`security/recipes/ssh-hardening.md`](https://github.com/avitai/utilifex/blob/main/scripts/security/recipes/ssh-hardening.md).

Drop that recipe's cipher/MAC/kex allow-list into
`/etc/ssh/sshd_config.d/00-utilifex-hardening.conf`, validate, reload.

Verify. Give the auditor the main file: it asks `sshd -G` for the
settings in force, the drop-in included, so no dump of the effective
configuration is needed:

```bash
sudo /usr/local/bin/utilifex-security-sshd-config-auditor \
    --config /etc/ssh/sshd_config \
    --json-report=/var/log/sshd-audit.json
sudo jq '.counts' /var/log/sshd-audit.json
# "errors" (weak settings) and "unjudged" must both be 0
```

The auditor checks `KbdInteractiveAuthentication`, whose deprecated
alias is `ChallengeResponseAuthentication`, so either spelling in the
drop-in is judged.

**Test from another host before logging out.** A locked-out VM is
the classic SSH-hardening footgun.

### 4. fail2ban for SSH

`/etc/fail2ban/jail.local`:

```ini
[sshd]
enabled  = true
port     = ssh
filter   = sshd
backend  = systemd
maxretry = 3
findtime = 10m
bantime  = 1h
```

```bash
sudo systemctl enable --now fail2ban
sudo fail2ban-client status sshd
```

Note: now that you set `PasswordAuthentication no` in step 3, brute-
force attempts no longer succeed regardless. fail2ban still pays for
itself by **dropping repeat offenders early**: less log noise and
fewer kernel-level connection-tracking entries.

### 5. Permission audit

```bash
sudo /usr/local/bin/utilifex-security-permission-auditor \
    --path /home --max-depth 3 \
    --json-report=/var/log/perm-audit.json
sudo /usr/local/bin/utilifex-security-permission-auditor \
    --path /opt \
    --json-report=/var/log/perm-opt.json
```

Pre-existing world-writable / suid issues on a fresh distro are
rare; this baseline check makes future drift obvious.

### 6. Journal & disk-hygiene policy

Run the per-category recipe:
[`system/recipes/journal-rotation-policy.md`](https://github.com/avitai/utilifex/blob/main/scripts/system/recipes/journal-rotation-policy.md).

Land `/etc/systemd/journald.conf.d/limits.conf`:

```ini
[Journal]
SystemMaxUse=2G
SystemKeepFree=1G
MaxRetentionSec=30day
```

```bash
sudo systemctl restart systemd-journald
```

### 7. Cert-expiry monitoring (daily)

If this host serves TLS, list its endpoints in
`/etc/cert-targets.txt`, one `HOST:PORT` per line. Then set up the
daily timer per
[`security/recipes/cert-renewal-runbook.md`](https://github.com/avitai/utilifex/blob/main/scripts/security/recipes/cert-renewal-runbook.md).
Create the spec directory first (`sudo install -d /etc/utilifex-timers`).
The timer builder reads TOML, where a long `exec` value must be a
`"""` string to continue across lines:

```toml
# cert-expiry-monitor.sh is held, not yet released (its --help says why)
# /etc/utilifex-timers/cert-expiry.toml
name        = "cert-expiry-monitor"
description = "Daily TLS cert expiry probe"
exec        = """/usr/local/bin/utilifex-security-cert-expiry-monitor \
              --targets-file /etc/cert-targets.txt \
              --warn-days 30 \
              --json-report=/var/log/cert-expiry.json"""
on_calendar = "*-*-* 06:00:00"
persistent  = true
randomized_delay_sec = 1800
```

```bash
sudo /usr/local/bin/utilifex-automation-systemd-timer-builder \
    --spec /etc/utilifex-timers/cert-expiry.toml \
    --output /etc/systemd/system/ \
    --enable --system
```

(Publicly trusted certificates have short lifetimes, so daily
monitoring is the floor, not the ceiling.)

### 8. Weekly self-audit timers

Same pattern, three timers:

```bash
# cron-doctor.sh is held, not yet released (its --help says why)
# firewall-auditor.sh is held, not yet released (its --help says why)
# weekly cron-doctor
sudo tee /etc/utilifex-timers/cron-doctor.toml >/dev/null <<'EOF'
name        = "cron-doctor"
description = "Weekly cron audit"
exec        = """/usr/local/bin/utilifex-automation-cron-doctor \
              --json-report=/var/log/cron-doctor.json"""
on_calendar = "Sun *-*-* 03:00:00"
persistent  = true
EOF

# weekly firewall-auditor
sudo tee /etc/utilifex-timers/firewall-audit.toml >/dev/null <<'EOF'
name        = "firewall-audit"
description = "Weekly nftables drift audit"
exec        = """/usr/local/bin/utilifex-networking-firewall-auditor \
              --policy /etc/firewall.policy \
              --json-report=/var/log/firewall-audit.json"""
on_calendar = "Sun *-*-* 03:30:00"
persistent  = true
EOF

# weekly sshd-config-auditor
sudo tee /etc/utilifex-timers/sshd-audit.toml >/dev/null <<'EOF'
name        = "sshd-audit"
description = "Weekly sshd_config drift"
exec        = "/usr/local/bin/utilifex-security-sshd-config-auditor --config /etc/ssh/sshd_config --json-report=/var/log/sshd-audit.json"
on_calendar = "Sun *-*-* 04:00:00"
persistent  = true
EOF
```

Generate a timer for every spec in the directory:

```bash
for f in /etc/utilifex-timers/*.toml; do
  sudo /usr/local/bin/utilifex-automation-systemd-timer-builder \
      --spec "$f" \
      --output /etc/systemd/system/ \
      --enable --system
done
```

### 9. Optional: backup hooks

If this host has data worth backing up, layer in
[`backup/recipes/linux-server.md`](https://github.com/avitai/utilifex/blob/main/scripts/backup/recipes/linux-server.md):
restic snapshots plus a weekly `restore-drill.py` run. The
quarterly drill in
[`docs/recipes/disaster-recovery-drill.md`](disaster-recovery-drill.md)
then proves the host can be rebuilt from those backups.

### 10. Optional: deeper compliance

When you outgrow Level-1:

- **Lynis** for an exhaustive snapshot: `sudo lynis audit system`.
- **OpenSCAP** for CIS-Level-2 scoring; publishes a HTML report
  good for compliance audits.
- **AIDE** for filesystem-integrity baselining (initial baseline +
  scheduled comparison; pairs with the permission-auditor as a
  before/after diff source).

## Verification

After step 8, check the timers and the reports they write. A
report exists only after its service has run once; start any that
have not fired yet with `sudo systemctl start <name>.service`
(for example `cron-doctor.service`, whose script, `cron-doctor.sh`, is
held).

```bash
# cron-doctor.sh, cert-expiry-monitor.sh and firewall-auditor.sh are held
sudo systemctl list-timers --all | grep -E 'cert-expiry|cron-doctor|firewall-audit|sshd-audit'
sudo cat /var/log/cert-expiry.json | jq '{status, counts}'
sudo cat /var/log/cron-doctor.json | jq '{status, counts}'
sudo cat /var/log/sshd-audit.json | jq '{status, counts}'
sudo cat /var/log/firewall-audit.json | jq '{status, counts}'
```

Each `status` should be `success`. The sshd audit exits 1 for a weak
setting and 2 for one it could not judge (see step 3).

After 24 hours, confirm:

- `journalctl --disk-usage` is below the 2G cap.
- `fail2ban-client status sshd` shows banned IPs (it will: the
  internet is loud).
- `unattended-upgrade --dry-run` shows zero pending security
  upgrades (the timer ran).

## Rollback

Each step is independently reversible. Highest-risk to lowest:

1. **SSH hardening lockout**: recover via console; remove the
   drop-in; reload sshd. `sshd -t` validates the config before
   reload, so a typo aborts cleanly rather than killing access.
2. **nftables drop policy**: `sudo nft flush ruleset` restores
   default-allow. Have a console session before applying step 2.
3. **Everything else**: read-only audits + scheduled timers; no
   blast radius if disabled.

## Anti-patterns

- **Skipping step 3's "test from another host".** Nothing else
  in the recipe carries the same lockout risk.
- **Setting `bantime` to "permanent" in fail2ban** without an
  unban procedure documented. NAT'd users / shared IP pools get
  tagged eventually.
- **Running step 6 with `SystemMaxUse=` smaller than the journal
  daemon's flush rate**, causing the journal to circular-buffer
  out an incident's logs in seconds. 2G is a reasonable size for
  a typical app server.
- **Naming the drop-in so it sorts after
  `/etc/ssh/sshd_config.d/50-cloud-init.conf`.** Cloud images ship
  that file, sometimes with `PasswordAuthentication yes`. sshd
  keeps the *first* value it reads for each keyword and reads the
  drop-ins in lexical order, so the `00-` prefix wins; a `99-`
  file would lose to cloud-init. Alternatively, remove the
  cloud-init drop-in.
- **Treating CIS Level-1 as a one-time setup.** The weekly timers
  in step 8 are the *point*: drift is the security incident
  waiting to happen.

## See also

- [`security/recipes/ssh-hardening.md`](https://github.com/avitai/utilifex/blob/main/scripts/security/recipes/ssh-hardening.md)
- [`security/recipes/cert-renewal-runbook.md`](https://github.com/avitai/utilifex/blob/main/scripts/security/recipes/cert-renewal-runbook.md)
- [`networking/recipes/nftables-policy-gate.md`](https://github.com/avitai/utilifex/blob/main/scripts/networking/recipes/nftables-policy-gate.md)
- [`system/recipes/journal-rotation-policy.md`](https://github.com/avitai/utilifex/blob/main/scripts/system/recipes/journal-rotation-policy.md)
- [`docs/recipes/disaster-recovery-drill.md`](disaster-recovery-drill.md)
- [CIS Debian Linux Benchmarks](https://www.cisecurity.org/benchmark/debian_linux)
- [CIS Ubuntu Linux Benchmarks](https://www.cisecurity.org/benchmark/ubuntu_linux)
